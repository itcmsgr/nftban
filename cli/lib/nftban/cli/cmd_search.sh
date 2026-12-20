#!/usr/bin/env bash
# shellcheck disable=SC1083  # Braces in nftables syntax are literal, not bash
# =============================================================================
# NFTBan - Search CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Search for IP/Port across all ban lists, feeds, filters, and whitelists
#
# meta:name="cmd_search"
# meta:type="cli"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-11-05"
#
# meta:description="Search for IP in all nftables sets and threat feeds with GeoIP country lookup and GeoBan status"
# meta:input="IP address or CIDR"
# meta:output="Search results with GeoIP country and GeoBan status"
# meta:depends="bash,nft"
#
# meta:inventory.files=""
# meta:inventory.binaries="nft,nftban-core"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/geoban.d/*.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nft read access"
# =============================================================================


# =============================================================================
# CONFIGURATION
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    # Fallback to manual strict mode
    set -Eeuo pipefail
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi
readonly NFTBAN_FEEDS_DIR="${NFTBAN_FEEDS_DIR:-/var/lib/nftban/feeds}"

# Load JSON helper for --json support
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# Load NFT schema (single source of truth for table/set names)
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" || return 1
fi

# Load required core modules
if [[ ! $(type -t nftban_render_banner) == "function" ]]; then
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
    fi
fi

# =============================================================================
# GEOIP FUNCTIONS
# =============================================================================

# GeoIP lookup for an IP address
# Returns: "CC|Country Name" or empty if lookup fails
_geoip_lookup() {
    local ip="$1"
    local result=""

    # Use nftban-core geoip lookup command (JSON format for parsing)
    local nftban_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR}/bin/nftban-core}"

    # Fallback: try to find nftban-core in PATH
    if [[ ! -x "$nftban_core_bin" ]]; then
        nftban_core_bin=$(command -v nftban-core 2>/dev/null || echo "")
    fi

    if [[ -z "$nftban_core_bin" || ! -x "$nftban_core_bin" ]]; then
        # GeoIP binary not available
        echo ""
        return 1
    fi

    # Get JSON output and parse country code and name
    local json_output
    json_output=$("$nftban_core_bin" geoip lookup "$ip" --json 2>/dev/null) || {
        echo ""
        return 1
    }

    # Parse JSON to extract country_code and country_name
    if command -v jq &>/dev/null; then
        local cc cn
        cc=$(echo "$json_output" | jq -r '.country_code // ""' 2>/dev/null)
        cn=$(echo "$json_output" | jq -r '.country_name // ""' 2>/dev/null)
        if [[ -n "$cc" && "$cc" != "Unknown" && "$cc" != "null" ]]; then
            echo "${cc}|${cn}"
            return 0
        fi
    else
        # Fallback: basic parsing without jq
        # JSON format: {"ip":"...","country_code":"DE","country_name":"Germany",...}
        local cc cn
        cc=$(echo "$json_output" | grep -oP '"country_code"\s*:\s*"\K[^"]+' | head -1)
        cn=$(echo "$json_output" | grep -oP '"country_name"\s*:\s*"\K[^"]+' | head -1)
        if [[ -n "$cc" && "$cc" != "Unknown" ]]; then
            echo "${cc}|${cn}"
            return 0
        fi
    fi

    echo ""
    return 1
}

# Check if a country is banned via geoban
# Returns: 0 if banned, 1 if not banned
_is_country_banned() {
    local country_code="$1"
    local geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d"

    # Check for 50-ban-<CC>.conf file
    local ban_file="${geoban_dir}/50-ban-${country_code}.conf"

    if [[ -f "$ban_file" ]]; then
        return 0  # Country is banned
    fi

    return 1  # Country is not banned
}

# Check if GeoIP database is available
_geoip_available() {
    local nftban_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR}/bin/nftban-core}"

    # Fallback: try to find nftban-core in PATH
    if [[ ! -x "$nftban_core_bin" ]]; then
        nftban_core_bin=$(command -v nftban-core 2>/dev/null || echo "")
    fi

    if [[ -z "$nftban_core_bin" || ! -x "$nftban_core_bin" ]]; then
        return 1
    fi

    # Quick test with a known IP (Google DNS)
    "$nftban_core_bin" geoip lookup 8.8.8.8 --json &>/dev/null
    return $?
}

# =============================================================================
# SEARCH FUNCTIONS
# =============================================================================

# Search in nftables sets
# Output (stdout), first line is the verdict:
#   FOUND + one "nftban:<set>[:manual]" line per set     -> return 0
#   NOT_FOUND (every set was read; the address is absent) -> return 1
#   UNAVAILABLE + one cause line (a set could not be read) -> return 2
# v1.240 (CLI audit 2026-12-06): `nft get element` returns 1 both for an absent element and
# for an unreadable set (no nft, no privilege, no table), so its exit status alone said
# "NOT BANNED" for an address whose sets were never read. Each set is first read with
# `nft -t list set` (terse: no elements); only after that read succeeds does a get-element
# "No such file or directory" mean "absent". Shapes read on nftables 1.0.9: absent element
# and missing set both give ENOENT, non-root gives "Operation not permitted", a prefix
# against a hash set gives "You must add 'flags interval'" (the set cannot hold a prefix).
_search_nftables() {
    local ip="$1"
    local found_in=()

    if ! command -v nft >/dev/null 2>&1; then
        printf 'UNAVAILABLE\n%s\n' "could not read kernel sets: nft command not found"
        return 2
    fi

    # Determine IP version and table family
    local table_family
    local ip_suffix
    if [[ "$ip" == *:* ]]; then
        table_family="ip6"
        ip_suffix="ipv6"
    else
        table_family="ip"
        ip_suffix="ipv4"
    fi

    # Search in ip/ip6 nftban tables
    # v1.33.0: Check hash set (manual O(1)) first, then interval set (feeds)
    local all_sets=("whitelist_${ip_suffix}" "blacklist_manual_${ip_suffix}" "blacklist_${ip_suffix}")
    for set in "${all_sets[@]}"; do
        local err="" rc=0
        # 1. The set must be readable, or no verdict can be given.
        if err=$(timeout 10 nft -t list set "${table_family}" nftban "$set" 2>&1 >/dev/null); then
            rc=0
        else
            rc=$?
        fi
        if [[ $rc -ne 0 ]]; then
            [[ $rc -eq 124 ]] && err="timed out after 10 s"
            err="${err%%$'\n'*}"
            printf 'UNAVAILABLE\n%s\n' "could not read kernel set ${table_family} nftban ${set}: ${err:-nft exit ${rc}}"
            return 2
        fi
        # 2. The set was read: look the address up.
        if err=$(timeout 10 nft get element "${table_family}" nftban "$set" "{ $ip }" 2>&1 >/dev/null); then
            rc=0
        else
            rc=$?
        fi
        if [[ $rc -ne 0 ]]; then
            if [[ "$err" == *"No such file or directory"* || "$err" == *"flags interval"* ]]; then
                continue   # absent from a set that was read
            fi
            [[ $rc -eq 124 ]] && err="timed out after 10 s"
            err="${err%%$'\n'*}"
            printf 'UNAVAILABLE\n%s\n' "could not look up ${ip} in kernel set ${table_family} nftban ${set}: ${err:-nft exit ${rc}}"
            return 2
        fi

        if [[ $rc -eq 0 ]]; then
            # Normalize set names for display (remove _ipv4/_ipv6 suffix)
            local display_set="${set//_ipv4/}"
            display_set="${display_set//_ipv6/}"
            # v1.33.0: blacklist_manual → blacklist (manual)
            if [[ "$display_set" == "blacklist_manual" ]]; then
                display_set="blacklist"
                found_in+=("nftban:${display_set}:manual")
            else
                found_in+=("nftban:${display_set}")
            fi
        fi
    done

    if [[ ${#found_in[@]} -gt 0 ]]; then
        echo "FOUND"
        printf '%s\n' "${found_in[@]}"
        return 0
    else
        echo "NOT_FOUND"
        return 1
    fi
}

# =============================================================================
# BAN WINDOW: when was the address banned, when does the ban end (v1.239)
# =============================================================================
# Expiry comes ONLY from the kernel element: `nft -j list set` gives a timed element as
# {"elem": {"val": IP, "timeout": S, "expires": S}} and a permanent one as the bare "IP"
# string (shape read on nftables 1.0.9). `nft get element` is not used for this: it ignores
# -j and, for an interval set, returns the covering range without its timeout.
# Ban start: for a timed element the kernel gives it (now - (timeout - expires)); for a
# permanent element the only record is bans.log, the ban ledger written by
# internal/banlog/banlog.go (DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS,
# local time). An expiry is never inferred from an element that is no longer there.

# _search_fmt_duration <seconds> -> "1h", "59m59s", "2d3h" (the nft style).
_search_fmt_duration() {
    local s="$1" out=""
    [[ "$s" =~ ^[0-9]+$ ]] || { echo "?"; return 0; }
    if (( s >= 86400 )); then out+="$((s / 86400))d"; s=$((s % 86400)); fi
    if (( s >= 3600 )); then out+="$((s / 3600))h"; s=$((s % 3600)); fi
    if (( s >= 60 )); then out+="$((s / 60))m"; s=$((s % 60)); fi
    if (( s > 0 )) || [[ -z "$out" ]]; then out+="${s}s"; fi
    echo "$out"
}

# The rotation-set reader (nftban_banlog_history_cat) lives in lib/nftban_banlog_history.sh
# (also loaded by lib/cmd_common.sh, which the dispatcher loads); load it here too when this
# file is sourced on its own.
if ! declare -F nftban_banlog_history_cat >/dev/null 2>&1; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_banlog_history.sh
    source "${NFTBAN_LIB_DIR}/lib/nftban_banlog_history.sh" 2>/dev/null || true
fi

# _search_banlog_last <ip> -> "DATE TIME|TIMEOUT|SOURCE" of the last BANNED line for the
# address that no later UNBANNED line cancels, or empty. Reads the whole rotation set the host
# has, oldest first: bans.log.N or bans.log-YYYYMMDD, compressed or not, then bans.log
# (v1.240 BUG-SEARCH-MISSES-DATE-NAMED-ROTATED-BANS-LOG: only bans.log.1 + bans.log were read,
# so a dateext host showed no ban older than the last rotation). grep -F keeps awk's input to
# this address's lines.
_search_banlog_last() {
    local ip="$1" dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
    declare -F nftban_banlog_history_cat >/dev/null 2>&1 || return 0
    nftban_banlog_history_cat "$dir/bans.log" \
        | grep -aF -- "|${ip}|" \
        | awk -F'|' -v ip="$ip" '
        $4 == ip && $6 == "BANNED"   { r = $1 " " $2 "|" ($9 == "" ? 0 : $9) "|" $3 }
        $4 == ip && $6 == "UNBANNED" { r = "" }
        END { print r }' 2>/dev/null || true
}

# _search_banlog_last_reason <ip> -> REASON of the address's newest BANNED line (empty after an
# UNBANNED line, or when there is none). v1.240 mail-auth cap: the text view names a mail-auth
# 24 h ban and that it covers all ports (owner GO 2026-12-08).
_search_banlog_last_reason() {
    local ip="$1" dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
    declare -F nftban_banlog_history_cat >/dev/null 2>&1 || return 0
    nftban_banlog_history_cat "$dir/bans.log" \
        | grep -aF -- "|${ip}|" \
        | awk -F'|' -v ip="$ip" '
        $4 == ip && $6 == "BANNED"   { r = $7 }
        $4 == ip && $6 == "UNBANNED" { r = "" }
        END { print r }' 2>/dev/null || true
}

# _search_banlog_temp_history <ip> -> "COUNT|LAST DATE TIME|SOURCE" of the timed BANNED lines
# for the address since its last UNBANNED line, or empty (v1.240, srv4 CLI review F7).
_search_banlog_temp_history() {
    local ip="$1" dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
    declare -F nftban_banlog_history_cat >/dev/null 2>&1 || return 0
    nftban_banlog_history_cat "$dir/bans.log" \
        | grep -aF -- "|${ip}|" \
        | awk -F'|' -v ip="$ip" '
        $4 == ip && $6 == "BANNED" && ($9 + 0) > 0 { n++; last = $1 " " $2; src = $3 }
        $4 == ip && $6 == "UNBANNED"               { n = 0; last = ""; src = "" }
        END { if (n > 0) print n "|" last "|" src }' 2>/dev/null || true
}

# _search_permanent_record <ip> -> "ADDED_AT_EPOCH|SOURCE|AGE_SOURCE" from the daemon's
# permanent-ban tracking state (state/permanent_bans.json, root:nftban 0640), or empty.
_search_permanent_record() {
    local ip="$1" f="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/permanent_bans.json"
    [[ -r "$f" ]] && command -v jq >/dev/null 2>&1 || return 0
    local rec added src age at=""
    rec=$(jq -r --arg ip "$ip" '.bans[$ip] // empty
        | "\(.added_at // "")|\((.source // "") | gsub("[|\n]"; " "))|\(.age_source // "")"' "$f" 2>/dev/null) || rec=""
    [[ -n "$rec" ]] || return 0
    IFS='|' read -r added src age <<< "$rec"
    [[ -n "$added" ]] && at=$(date -d "$added" +%s 2>/dev/null) || at=""
    printf '%s|%s|%s\n' "$at" "$src" "$age"
}

# _search_ban_window <ip> <family> <set>
# -> KIND|BANNED_AT|EXPIRES_AT|TIMEOUT|SOURCE (epoch seconds; an empty field = not known)
#    KIND: timed | permanent | range (only a range entry covers the address: no per-address
#    expiry) | unknown (the set could not be read)
_search_ban_window() {
    local ip="$1" family="$2" set="$3" now elem
    now=$(date +%s)
    command -v jq >/dev/null 2>&1 || { echo "unknown||||"; return 0; }
    elem=$(timeout 10s nft -j list set "$family" nftban "$set" 2>/dev/null | jq -r --arg ip "$ip" '
        [ .nftables[]? | (.set? // empty) | .elem[]?
          | if type == "string" then {val: .}
            elif (.elem.val? | type) == "string" then .elem
            else empty end
          | select(.val == $ip) ] | first
        | if . == null then "absent" else "\(.timeout // 0)|\(.expires // "")" end' 2>/dev/null) || elem=""
    case "$elem" in
        "") echo "unknown||||"; return 0 ;;
        absent) echo "range||||"; return 0 ;;
    esac

    local kind tmo="${elem%%|*}" exp="${elem#*|}" banned_at="" expires_at="" src=""
    if [[ "$tmo" =~ ^[0-9]+$ ]] && (( tmo > 0 )); then
        kind="timed"
        if [[ "$exp" =~ ^[0-9]+$ ]]; then
            expires_at=$((now + exp))
            banned_at=$((now - (tmo - exp)))
        fi
    else
        kind="permanent"; tmo=""
    fi

    local rec rec_at="" rec_tmo="" rec_src=""
    rec=$(_search_banlog_last "$ip")
    if [[ -n "$rec" ]]; then
        rec_at=$(date -d "${rec%%|*}" +%s 2>/dev/null) || rec_at=""
        rec_tmo="${rec#*|}"; rec_tmo="${rec_tmo%%|*}"
        rec_src="${rec##*|}"
    fi
    if [[ -n "$rec_at" ]]; then
        if [[ "$kind" == "permanent" ]]; then
            # The ledger line must be a permanent ban too, or it describes an older ban.
            if [[ "$rec_tmo" == "0" ]]; then banned_at="$rec_at"; src="$rec_src"; fi
        elif [[ -n "$banned_at" ]] && (( rec_at >= banned_at - 120 )); then
            # Logged at (or after) the moment the kernel element was added: same ban.
            src="$rec_src"
        fi
    fi

    # v1.240 mail-auth cap: a timed ban whose newest ledger line is the mail-auth 24 h ban
    # (internal/escalation MailAuthEscalationReasonPrefix) says so, and that it covers all ports.
    local note=""
    if [[ "$kind" == "timed" ]]; then
        local last_reason
        last_reason=$(_search_banlog_last_reason "$ip")
        if [[ "$last_reason" == "mail-auth repeat offender"* ]]; then
            note="${last_reason} (mail-auth repeat offender: 24 h, then it expires; never permanent; the ban drops ALL traffic from this address, not only the mail ports)"
        fi
    fi

    # v1.240 (srv4 CLI review F7): a permanent element with no permanent ledger line. Repeat
    # offenders are escalated to permanent by the daemon, and that step is not written to
    # bans.log (daemon fix: go-daemon lane), so the time is taken from the permanent-ban
    # tracking state when it is a real ban time, and the escalation is named from the timed
    # ledger lines. The kernel element alone decides "permanent".
    if [[ "$kind" == "permanent" && -z "$banned_at" ]]; then
        local th="" th_n="" th_last="" th_src="" pr="" pr_at="" pr_src="" pr_age=""
        th=$(_search_banlog_temp_history "$ip")
        [[ -n "$th" ]] && IFS='|' read -r th_n th_last th_src <<< "$th"
        pr=$(_search_permanent_record "$ip")
        [[ -n "$pr" ]] && IFS='|' read -r pr_at pr_src pr_age <<< "$pr"
        if [[ -n "$pr_at" && "$pr_age" == "ban-time-v1237" ]]; then
            banned_at="$pr_at"; src="${pr_src:-$th_src}"
        fi
        if [[ -n "$th_n" ]]; then
            note="escalated to permanent after ${th_n} temporary ban(s), last ${th_last}${th_src:+ (source: ${th_src})}; the escalation itself is not in bans.log"
        elif [[ -n "$pr" ]]; then
            note="tracked in permanent_bans.json${pr_src:+ (source: ${pr_src})}; no ban record in bans.log"
        fi
        if [[ -n "$pr_at" && "$pr_age" != "ban-time-v1237" ]]; then
            note="${note:+$note; }permanent_bans.json tracks it since $(date -d "@$pr_at" '+%Y-%m-%d %H:%M:%S %Z') (a pre-v1.237 record: not the ban time)"
        fi
    fi
    echo "${kind}|${banned_at}|${expires_at}|${tmo}|${src}|${note//|/ }"
}

# _search_ban_window_lines <window> -> the "Banned:" / "Expires:" lines for the text view.
_search_ban_window_lines() {
    local w="$1" kind banned_at expires_at tmo src note now
    IFS='|' read -r kind banned_at expires_at tmo src note <<< "$w"
    now=$(date +%s)
    local src_txt=""
    [[ -n "$src" ]] && src_txt=" (source: $src)"
    case "$kind" in
        timed)
            echo "    → Type: Temporary ban (timeout $(_search_fmt_duration "$tmo"))"
            if [[ -n "$banned_at" ]]; then
                echo "    → Banned:  $(date -d "@$banned_at" '+%Y-%m-%d %H:%M:%S %Z')${src_txt}"
                local left=$(( expires_at - now ))
                if (( left < 0 )); then left=0; fi
                echo "    → Expires: $(date -d "@$expires_at" '+%Y-%m-%d %H:%M:%S %Z') (in $(_search_fmt_duration "$left"))"
            else
                echo "    → Expires: unknown (the kernel did not report the time left)"
            fi
            [[ -n "$note" ]] && echo "    → Reason: ${note}"
            ;;
        permanent)
            if [[ "$note" == escalated* ]]; then
                echo "    → Type: Permanent ban (escalated)"
            else
                echo "    → Type: Permanent ban"
            fi
            if [[ -n "$banned_at" ]]; then
                echo "    → Banned:  $(date -d "@$banned_at" '+%Y-%m-%d %H:%M:%S %Z')${src_txt}"
            elif [[ -n "$note" ]]; then
                echo "    → Banned:  time not recorded"
            else
                echo "    → Banned:  unknown (no matching ban record in bans.log or its rotated copies)"
            fi
            [[ -n "$note" ]] && echo "    → History: ${note}"
            echo "    → Expires: never (permanent)"
            ;;
        range)
            echo "    → Covered by a range entry: no per-address ban time or expiry"
            ;;
        *)
            echo "    → Ban time and expiry: unknown (could not read the set)"
            ;;
    esac
}

# _search_first_ban_window <ip> <nft_result> -> "SET|<window>" for the first ban set the
# address was found in (manual hash set before the interval set), or empty when not banned.
_search_first_ban_window() {
    local ip="$1" nft_result="$2" family="ip" sfx="ipv4" loc
    [[ "$ip" == *:* ]] && { family="ip6"; sfx="ipv6"; }
    while IFS= read -r loc; do
        case "$loc" in
            nftban:blacklist:manual) echo "blacklist_manual_${sfx}|$(_search_ban_window "$ip" "$family" "blacklist_manual_${sfx}")"; return 0 ;;
            nftban:blacklist) echo "blacklist_${sfx}|$(_search_ban_window "$ip" "$family" "blacklist_${sfx}")"; return 0 ;;
        esac
    done <<< "$nft_result"
    return 0
}

# Search in feed files (exact match)
_search_feeds() {
    local ip="$1"
    local found_feeds=()

    if [[ ! -d "$NFTBAN_FEEDS_DIR" ]]; then
        return 1
    fi

    for feed_file in "$NFTBAN_FEEDS_DIR"/*.txt; do
        if [[ ! -f "$feed_file" ]]; then
            continue
        fi

        if grep -q "^${ip}$" "$feed_file" 2>/dev/null; then
            local feed_name
            feed_name=$(basename "$feed_file" .txt)
            found_feeds+=("$feed_name")
        fi
    done

    if [[ ${#found_feeds[@]} -gt 0 ]]; then
        printf '%s\n' "${found_feeds[@]}"
        return 0
    else
        return 1
    fi
}

# =============================================================================
# CIDR CONTAINMENT FUNCTIONS
# =============================================================================

# Convert IPv4 address to integer for comparison
# Args: $1 = IP address (e.g., "192.168.1.1")
# Returns: Integer representation via echo
_ipv4_to_int() {
    local ip="$1"
    local a b c d
    IFS='.' read -r a b c d <<< "$ip"
    echo $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

# Check if an IPv4 address is contained within a CIDR
# Args: $1 = IP to check, $2 = CIDR (e.g., "10.0.0.0/8")
# Returns: 0 if IP is in CIDR, 1 otherwise
_ipv4_in_cidr() {
    local ip="$1"
    local cidr="$2"

    # Extract network and prefix length
    local network="${cidr%/*}"
    local prefix="${cidr#*/}"

    # Validate prefix
    if [[ ! "$prefix" =~ ^[0-9]+$ ]] || [[ "$prefix" -lt 0 ]] || [[ "$prefix" -gt 32 ]]; then
        return 1
    fi

    # Convert to integers
    local ip_int network_int mask
    ip_int=$(_ipv4_to_int "$ip")
    network_int=$(_ipv4_to_int "$network")

    # Calculate mask (all 1s for prefix bits, then 0s)
    if [[ "$prefix" -eq 0 ]]; then
        mask=0
    else
        mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    fi

    # Check if IP is in network range
    if [[ $(( ip_int & mask )) -eq $(( network_int & mask )) ]]; then
        return 0
    fi
    return 1
}

# Check if an IPv6 address is contained within a CIDR
# This is a simplified check - for full IPv6 support, use nftban-core
# Args: $1 = IP to check, $2 = CIDR
# Returns: 0 if IP is in CIDR, 1 otherwise
_ipv6_in_cidr() {
    local ip="$1"
    local cidr="$2"
    local result

    # For IPv6, we rely on nftban-core or Python if available
    # Bash integer arithmetic can't handle 128-bit addresses

    # Try Python (commonly available)
    if command -v python3 &>/dev/null; then
        # Use python3 to check CIDR containment
        # Output "1" for match, "0" for no match (avoids exit code issues with strict mode)
        result=$(python3 -c "
import ipaddress
try:
    ip = ipaddress.ip_address('$ip')
    net = ipaddress.ip_network('$cidr', strict=False)
    print('1' if ip in net else '0')
except:
    print('0')
" 2>/dev/null) || result="0"

        if [[ "$result" == "1" ]]; then
            return 0
        fi
        return 1
    fi

    # Fallback: no IPv6 CIDR support without python/nftban-core
    return 1
}

# Check if an IP is contained within a CIDR (auto-detects IPv4/IPv6)
# Args: $1 = IP to check, $2 = CIDR
# Returns: 0 if IP is in CIDR, 1 otherwise
_ip_in_cidr() {
    local ip="$1"
    local cidr="$2"

    # Detect IP version
    if [[ "$ip" == *:* ]]; then
        # IPv6
        _ipv6_in_cidr "$ip" "$cidr"
    else
        # IPv4
        _ipv4_in_cidr "$ip" "$cidr"
    fi
}

# Search feeds for CIDR containment (IP within a CIDR range in feeds)
# Args: $1 = IP address to search for
# Output: Feed names and matching CIDRs (one per line: "feed_name:cidr")
# Returns: 0 if found in any feed CIDR, 1 otherwise
# Uses nftban-core for fast CIDR matching (Go binary) instead of slow bash loop
_search_feeds_cidr() {
    local ip="$1"

    if [[ ! -d "$NFTBAN_FEEDS_DIR" ]]; then
        return 1
    fi

    # Use nftban-core check for fast CIDR matching (Go binary with efficient IP library)
    local nftban_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR}/bin/nftban-core}"
    if [[ ! -x "$nftban_core_bin" ]]; then
        nftban_core_bin=$(command -v nftban-core 2>/dev/null || echo "")
    fi

    if [[ -x "$nftban_core_bin" ]]; then
        # nftban-core check returns feed info if IP is in a CIDR
        local check_output
        check_output=$("$nftban_core_bin" check "$ip" 2>/dev/null) || true

        # Parse output for feed matches
        if echo "$check_output" | grep -q "Found in feeds\|🔴.*feeds"; then
            # Extract feed name from output if available
            local feed_match
            feed_match=$(echo "$check_output" | grep -oP '(?<=feed: )\S+|(?<=Feed: )\S+' | head -1)
            if [[ -n "$feed_match" ]]; then
                echo "${feed_match}:CIDR"
            else
                echo "feeds:CIDR"
            fi
            return 0
        fi
        return 1
    fi

    # Fallback: No nftban-core available, skip slow CIDR scan
    # (this avoids 30+ second delays on large feed files)
    return 1
}

# Note: fail2ban search removed in v1.0 (replaced by Suricata IDS and built-in login monitoring)

# Get ban details (source, time, etc.)
_get_ban_details() {
    local ip="$1"
    local table="$2"
    local set="$3"

    # Try to get element with timeout info
    timeout 10s nft list set "$table" "$set" | grep "$ip" || echo "No details available"
}

# Search for port in nftables and config files
_search_port() {
    local port="$1"
    local found_in=()

    # Search in nftables tcp_ports_in/tcp_ports_out sets (v2.1 directional schema)
    # Note: Both IPv4 and IPv6 tables have directional port sets, check both
    if timeout 10s nft list set ${NFTBAN_TABLE_IPV4} tcp_ports_in 2>/dev/null | grep -qw "$port" || \
       timeout 10s nft list set ${NFTBAN_TABLE_IPV6} tcp_ports_in 2>/dev/null | grep -qw "$port"; then
        found_in+=("nftables:tcp_ports_in")
    fi
    if timeout 10s nft list set ${NFTBAN_TABLE_IPV4} tcp_ports_out 2>/dev/null | grep -qw "$port" || \
       timeout 10s nft list set ${NFTBAN_TABLE_IPV6} tcp_ports_out 2>/dev/null | grep -qw "$port"; then
        found_in+=("nftables:tcp_ports_out")
    fi

    # Search in nftables udp_ports_in/udp_ports_out sets (v2.1 directional schema)
    if timeout 10s nft list set ${NFTBAN_TABLE_IPV4} udp_ports_in 2>/dev/null | grep -qw "$port" || \
       timeout 10s nft list set ${NFTBAN_TABLE_IPV6} udp_ports_in 2>/dev/null | grep -qw "$port"; then
        found_in+=("nftables:udp_ports_in")
    fi
    if timeout 10s nft list set ${NFTBAN_TABLE_IPV4} udp_ports_out 2>/dev/null | grep -qw "$port" || \
       timeout 10s nft list set ${NFTBAN_TABLE_IPV6} udp_ports_out 2>/dev/null | grep -qw "$port"; then
        found_in+=("nftables:udp_ports_out")
    fi

    # Search in config files
    if [[ -d "${NFTBAN_CONFIG_DIR}/ports.d" ]]; then
        while IFS= read -r file; do
            if grep -qE "^${port}\|" "$file" 2>/dev/null; then
                local proto
                proto=$(grep -E "^${port}\|" "$file" | cut -d'|' -f2 | head -1)
                local proto_name="unknown"
                case "$proto" in
                    T) proto_name="TCP" ;;
                    U) proto_name="UDP" ;;
                    B) proto_name="TCP+UDP" ;;
                esac
                found_in+=("config:$(basename "$file"):$proto_name")
            fi
        done < <(find "${NFTBAN_CONFIG_DIR}/ports.d" -type f -name "*.conf" 2>/dev/null)
    fi

    if [[ ${#found_in[@]} -gt 0 ]]; then
        echo "FOUND"
        printf '%s\n' "${found_in[@]}"
        return 0
    else
        echo "NOT_FOUND"
        return 1
    fi
}

# =============================================================================
# DISPLAY FUNCTIONS
# =============================================================================

_display_results() {
    local ip="$1"
    local nft_result="$2"
    local feeds_result="$3"
    local geoip_result="${4:-}"
    local country_banned="${5:-false}"
    local cidr_result="${6:-}"

    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  IP Search Results: $ip"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""

    # Display GeoIP information if available
    if [[ -n "$geoip_result" ]]; then
        local country_code="${geoip_result%%|*}"
        local country_name="${geoip_result#*|}"

        echo "GeoIP Information:"
        echo "───────────────────────────────────────────────────────────────"
        echo "  Country: $country_code ($country_name)"
        if [[ "$country_banned" == "true" ]]; then
            echo "  ⚠ GEOBAN: Country $country_code is BANNED"
        fi
        echo ""
    fi

    # Parse nftables results
    if [[ "$nft_result" == "FOUND"* ]]; then
        # Skip first line (FOUND) to get set locations
        local found_sets
        found_sets=$(echo "$nft_result" | tail -n +2)

        # Determine if IP is only in whitelist (not banned)
        local is_whitelisted_only="true"
        while IFS= read -r loc; do
            local loc_set="${loc##*:}"
            [[ "$loc_set" != "whitelist" ]] && is_whitelisted_only="false"
        done <<< "$found_sets"

        # v1.59.1 BUG-7: Guard display echo against SIGPIPE/broken pipe under set -e
        if [[ "$is_whitelisted_only" == "true" ]]; then
            echo "✓ STATUS: WHITELISTED" || true
        else
            echo "✗ STATUS: BANNED" || true
        fi
        echo ""
        echo "Found in nftables sets:"
        echo "───────────────────────────────────────────────────────────────"

        # v1.236: the set is everything after the FIRST colon ("nftban:blacklist:manual" ->
        # "blacklist:manual"). `##*:` kept only "manual", so no branch matched and a banned
        # address printed an empty list (dns4, v1.234.0). The family follows the address.
        local family="ip"
        [[ "$ip" == *:* ]] && family="ip6"
        while IFS= read -r location; do
            local table="${location%%:*}"
            local set="${location#*:}"

            case "$set" in
                whitelist)
                    echo "  ✓ WHITELISTED in $table"
                    echo "    → Exempt: the ban paths skip it; host input is accepted before any ban,"
                    echo "      rate limit or port rule; forwarded traffic: exempt from bans only"
                    ;;
                temp_ban)
                    echo "  ✓ TEMP BAN in $table"
                    echo "    → Auto-expires (timeout active)"
                    echo "    → Details: No details available"
                    ;;
                blacklist:manual)
                    echo "  ✓ BLACKLISTED in $table (hash set — manual/auto-detect)"
                    # v1.239: the address's own element gives the ban window (the old text
                    # grep took the first "timeout" on the set's line, which could belong to
                    # another address).
                    local manual_set_name="blacklist_manual_ipv4"
                    [[ "$ip" == *:* ]] && manual_set_name="blacklist_manual_ipv6"
                    _search_ban_window_lines "$(_search_ban_window "$ip" "$family" "$manual_set_name")"
                    ;;
                blacklist)
                    echo "  ✓ BLACKLISTED in $table (interval set — feeds/geoban)"
                    local set_name="blacklist_ipv4"
                    [[ "$ip" == *:* ]] && set_name="blacklist_ipv6"
                    _search_ban_window_lines "$(_search_ban_window "$ip" "$family" "$set_name")"
                    ;;
                user_blacklist)
                    echo "  ✓ USER BLACKLIST in $table"
                    echo "    → Type: Manual permanent ban"
                    ;;
                system_blacklist)
                    echo "  ✓ SYSTEM BLACKLIST in $table"
                    echo "    → Type: Automatic permanent ban"
                    ;;
                feeds)
                    echo "  ✓ THREAT FEEDS in $table"
                    echo "    → Source: Threat intelligence"
                    ;;
            esac
        done <<< "$found_sets"

        echo ""
    elif [[ "$nft_result" == "NOT_FOUND"* ]]; then
        # v1.240: only after every set below was read (see _search_nftables).
        local sfx="ipv4"
        [[ "$ip" == *:* ]] && sfx="ipv6"
        echo "✓ STATUS: NOT BANNED"
        echo ""
        echo "Absent from nftables sets:"
        echo "───────────────────────────────────────────────────────────────"
        echo "  ✗ whitelist_${sfx}         (read from the kernel)"
        echo "  ✗ blacklist_manual_${sfx}  (read from the kernel)"
        echo "  ✗ blacklist_${sfx}         (read from the kernel)"
        echo ""
    else
        # v1.240: no successful kernel read, no ban verdict (CLI audit 2026-12-06).
        local cause
        cause=$(printf '%s\n' "$nft_result" | sed -n '2p')
        echo "? Current ban status: unavailable — ${cause:-could not read kernel sets}"
        echo "  No ban verdict is given: the kernel sets were not read."
        echo "  The sections below (feeds, cache) are not the ban status."
        echo ""
    fi

    # Show feed matches (exact IP match)
    if [[ -n "$feeds_result" ]]; then
        echo "Found in threat feeds (exact match):"
        echo "───────────────────────────────────────────────────────────────"
        while IFS= read -r feed; do
            echo "  ✓ $feed"
        done <<< "$feeds_result"
        echo ""
    fi

    # Show CIDR containment matches
    if [[ -n "$cidr_result" ]]; then
        echo "Found in threat feed CIDR ranges (containment match):"
        echo "───────────────────────────────────────────────────────────────"
        while IFS= read -r match; do
            local feed_name="${match%%:*}"
            local cidr="${match#*:}"
            echo "  ✓ $feed_name → $cidr (IP $ip is within this range)"
        done <<< "$cidr_result"
        echo ""
    fi

    # v1.191 8B inc6B1 — read-only BotGuard TEMPORARY decision-cache section. The durable
    # nft/kernel state above remains the source of truth; this block is clearly separated and
    # labeled TEMPORARY, is non-mutating, and degrades to "unavailable" (never implies safe).
    if ! declare -f nftban_botguard_explain_render >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
        # shellcheck source=/dev/null
        [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" 2>/dev/null || true
    fi
    if declare -f nftban_botguard_explain_render >/dev/null 2>&1; then
        echo ""
        nftban_botguard_explain_render "$ip"
        echo ""
    fi

    echo "═══════════════════════════════════════════════════════════════"
}

# =============================================================================
# ACTION SUGGESTIONS (replaced interactive menu in v1.0.18)
# =============================================================================

_suggest_actions() {
    # Suggest commands instead of interactive menu
    # This is simpler, faster, and follows Unix philosophy
    local ip="$1"
    local is_banned="$2"

    # V127 UX-2 item 3.2: if the searched IP is well-known public infrastructure
    # (Cloudflare/Google/Quad9/OpenDNS DNS resolver), prepend an advisory note to
    # the Quick Actions block so the operator sees the same warning here as they
    # would on `nftban ban` (cmd_ban.sh UX-2 item 1.7). The advisory is purely
    # informational on this surface — `nftban search` does not mutate anything.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-2 item 3.2)
    local _wk_search_descr=""
    if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_well_known.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/lib/nftban_well_known.sh" 2>/dev/null || true
        if declare -f nftban_is_well_known_infra_ip >/dev/null 2>&1; then
            _wk_search_descr=$(nftban_is_well_known_infra_ip "$ip" 2>/dev/null) || _wk_search_descr=""
        fi
    fi

    echo ""
    if [[ -n "$_wk_search_descr" ]]; then
        echo "⚠️  Advisory: ${ip} is well-known public infrastructure"
        echo "───────────────────────────────────────────────────────────────"
        echo "  ${_wk_search_descr}"
        echo ""
        echo "  Banning this address typically disrupts legitimate traffic for"
        echo "  the protected network without providing a security benefit."
        echo "  If you intend to ban it anyway, nftban ban will require an"
        echo "  explicit --yes override:"
        echo "    nftban ban ${ip} --yes"
        echo ""
    fi
    echo "💡 Quick Actions:"
    echo "───────────────────────────────────────────────────────────────"

    if [[ "$is_banned" == "true" ]]; then
        echo "  Remove ban:"
        echo "    nftban unban $ip"
        echo ""
        echo "  Move to whitelist (permanent protection):"
        echo "    nftban whitelist add $ip"
    else
        echo "  Ban temporarily (1 hour):"
        echo "    nftban ban $ip --timeout 3600"
        echo ""
        echo "  Ban permanently:"
        echo "    nftban ban $ip"
        echo ""
        echo "  Add to whitelist (permanent protection):"
        echo "    nftban whitelist add $ip"
    fi

    echo ""
}

# =============================================================================
# HELP TEXT
# =============================================================================

_nftban_search_help() {
    nftban_banner "search"

    cat <<HELP

USAGE:
    nftban search <ip|port> [--no-interactive]

DESCRIPTION:
    Search for an IP address or port number across all NFTBan components:

    IP Search:
    - GeoIP country lookup (shows country code and name)
    - GeoBan status (shows if country is banned)
    - nftables sets (whitelist, temp_ban, user_blacklist, system_blacklist, feeds)
    - Threat intelligence feeds (exact IP match)
    - CIDR containment (checks if IP falls within any CIDR range in feeds)

    Port Search:
    - nftables port sets (tcp_ports_in/out, udp_ports_in/out, ssh_ports)
    - Port configuration files (${NFTBAN_CONFIG_DIR}/ports.d/*.conf)

    If IP/port is found, shows location and details.
    If the address is not banned, suggests the ban/whitelist commands.
    If the kernel sets cannot be read, the ban status is "unavailable" (exit 3).

OPTIONS:
    --no-interactive    Show results only, no suggested commands
    --json              Output in JSON format (includes GeoIP data)
    -h, --help          Show this help

EXAMPLES:
    # Search for IP (shows country + ban status)
    nftban search 192.0.2.100

    # Search IPv6
    nftban search 2001:db8::1

    # Search CIDR (checks if any IP in range is banned)
    nftban search 192.0.2.0/24

    # Search for port
    nftban search 8080

    # Non-interactive (scripts)
    nftban search 192.0.2.100 --no-interactive

    # JSON output (includes GeoIP data)
    nftban search 192.0.2.100 --json

OUTPUT:
    IP: 203.0.113.1
    Country: DE (Germany)
    Status: FOUND IN FEEDS
    Feeds: tor-exit-nodes, firehol_level1

NOTES:
    - GeoIP lookup shows country code and name for single IPs
    - GeoBan check shows if the IP's country is banned
    - Searches all nftables sets (whitelist, blacklist)
    - Searches downloaded threat feeds for exact IP matches
    - Performs CIDR containment check (e.g., 0.0.0.0 found in 0.0.0.0/8)
    - Searches port whitelist sets and config files
    - Shows ban priority and type
    - Shows when a banned IP was banned (and by which source) and when
      the ban ends: a date for a timed ban, "never" for a permanent one
      (--json: banned_at, expires_at, permanent, source; ban_note for a
      permanent ban escalated from temporary bans; ban_status:
      banned | whitelisted | not_banned | unavailable)
    - GeoIP requires nftban-core binary and GeoIP database
    - CIDR containment: IPv4 is native bash; IPv6 requires python3

HELP
}

# =============================================================================
# MAIN COMMAND
# =============================================================================

nftban_cmd_search() {
    local query=""
    local interactive=true
    local json_mode=false

    # Parse all arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json)
                json_mode=true
                interactive=false
                shift
                ;;
            --no-interactive)
                interactive=false
                shift
                ;;
            help|--help|-h)
                _nftban_search_help
                return 0
                ;;
            *)
                if [[ -z "$query" ]]; then
                    query="$1"
                fi
                shift
                ;;
        esac
    done

    # Check if query is empty
    if [[ -z "$query" ]]; then
        _nftban_search_help
        return 0
    fi

    # Show banner (skip for JSON output)
    if [[ "$json_mode" != "true" ]]; then
        if [[ $(type -t nftban_banner) == "function" ]]; then
            nftban_banner
        fi
        echo ""
    fi

    # Detect if query is port number or IP address
    if [[ "$query" =~ ^[0-9]+$ ]] && [[ "$query" -ge 1 ]] && [[ "$query" -le 65535 ]]; then
        # It's a port number
        echo ""
        echo "═══════════════════════════════════════════════════════════════"
        echo "  Port Search Results: $query"
        echo "═══════════════════════════════════════════════════════════════"
        echo ""

        local port_result
        port_result=$(_search_port "$query")

        if [[ "$port_result" == "FOUND"* ]]; then
            echo "✓ STATUS: WHITELISTED (port is allowed)"
            echo ""
            echo "Found in:"
            echo "───────────────────────────────────────────────────────────────"

            # Skip first line (FOUND)
            local found_locations
            found_locations=$(echo "$port_result" | tail -n +2)

            while IFS= read -r location; do
                if [[ "$location" == nftables:* ]]; then
                    local set="${location##*:}"
                    echo "  ✓ nftables set: $set (active in firewall)"
                elif [[ "$location" == config:* ]]; then
                    local file
                    file=$(echo "$location" | cut -d':' -f2)
                    local proto
                    proto=$(echo "$location" | cut -d':' -f3)
                    echo "  ✓ config file: $file (protocol: $proto)"
                fi
            done <<< "$found_locations"

            echo ""
            echo "═══════════════════════════════════════════════════════════════"
        else
            echo "X STATUS: NOT WHITELISTED (port is blocked by default)"
            echo ""
            echo "Absent from:"
            echo "-------------------------------------------------------------------"
            echo "  X nftables tcp_ports_in/tcp_ports_out sets"
            echo "  X nftables udp_ports_in/udp_ports_out sets"
            echo "  X nftables ssh_ports set (SSH brute-force rate-limit)"
            echo "  X ${NFTBAN_CONFIG_DIR}/ports.d/*.conf"
            echo ""
            echo "To whitelist this port, use:"
            echo "  nftban port add $query tcp     # For TCP"
            echo "  nftban port add $query udp     # For UDP"
            echo "  nftban port add $query both    # For both"
            echo ""
            echo "═══════════════════════════════════════════════════════════════"
        fi

        return 0
    fi

    # It's an IP address - continue with IP search
    local ip="$query"

    # Validate IP (basic check)
    if [[ ! "$ip" =~ ^[0-9a-fA-F:.\/]+$ ]]; then
        echo "ERROR: Invalid IP address or port: $ip" >&2
        return 1
    fi

    # Perform searches (these functions return 1 when IP not found, which is expected)
    local nft_result=""
    nft_result=$(_search_nftables "$ip" 2>/dev/null) || true
    # v1.240: banned | whitelisted | not_banned | unavailable (unavailable = the kernel sets
    # were not read; exit 3, never "not banned").
    local ban_status="unavailable" ban_status_cause=""
    case "$nft_result" in
        FOUND*)
            ban_status="whitelisted"
            local _bs_loc
            while IFS= read -r _bs_loc; do
                [[ -n "$_bs_loc" && "${_bs_loc##*:}" != "whitelist" ]] && ban_status="banned"
            done <<< "$(printf '%s\n' "$nft_result" | tail -n +2)"
            ;;
        NOT_FOUND*) ban_status="not_banned" ;;
        *)
            ban_status_cause=$(printf '%s\n' "$nft_result" | sed -n '2p')
            [[ -n "$ban_status_cause" ]] || ban_status_cause="could not read kernel sets"
            nft_result=$'UNAVAILABLE\n'"$ban_status_cause"
            ;;
    esac
    local search_rc=0
    [[ "$ban_status" == "unavailable" ]] && search_rc=3
    local feeds_result=""
    feeds_result=$(_search_feeds "$ip" 2>/dev/null) || true

    # CIDR containment search (only for single IPs, not CIDRs)
    local cidr_result=""
    if [[ "$ip" != */* ]]; then
        cidr_result=$(_search_feeds_cidr "$ip" 2>/dev/null) || true
    fi

    # Perform GeoIP lookup (handle case where database is not installed)
    local geoip_result=""
    local country_banned="false"
    local country_code=""

    # Only do GeoIP lookup for single IPs, not CIDRs
    if [[ "$ip" != *"/"* ]]; then
        geoip_result=$(_geoip_lookup "$ip" 2>/dev/null) || true

        # If we got a country code, check if it's banned
        if [[ -n "$geoip_result" ]]; then
            country_code="${geoip_result%%|*}"
            if [[ -n "$country_code" ]] && _is_country_banned "$country_code"; then
                country_banned="true"
            fi
        fi
    fi

    # JSON output mode
    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local found="false"
        local -a locations=()

        # Parse nftables results
        if [[ "$nft_result" == "FOUND"* ]]; then
            found="true"
            while IFS= read -r location; do
                [[ -z "$location" ]] && continue
                locations+=("$location")
            done <<< "$(echo "$nft_result" | tail -n +2)"
        fi

        # Parse feeds results (exact match)
        if [[ -n "$feeds_result" ]]; then
            found="true"
            while IFS= read -r feed; do
                [[ -z "$feed" ]] && continue
                locations+=("feed:$feed")
            done <<< "$feeds_result"
        fi

        # Parse CIDR containment results
        if [[ -n "$cidr_result" ]]; then
            found="true"
            while IFS= read -r match; do
                [[ -z "$match" ]] && continue
                locations+=("cidr:$match")
            done <<< "$cidr_result"
        fi

        # Build locations JSON array
        local locations_json="["
        local first=true
        for loc in "${locations[@]}"; do
            [[ "$first" == "false" ]] && locations_json+=","
            locations_json+="\"$loc\""
            first=false
        done
        locations_json+="]"

        # Build GeoIP JSON fields
        local geoip_cc=""
        local geoip_cn=""
        local geoip_banned="false"
        if [[ -n "$geoip_result" ]]; then
            geoip_cc="${geoip_result%%|*}"
            geoip_cn="${geoip_result#*|}"
            geoip_banned="$country_banned"
        fi

        local data
        if command -v jq &>/dev/null; then
            # v1.239: ban window of the first ban set (see _search_ban_window). Epochs become
            # UTC ISO-8601; null = not known, except expires_at null with permanent=true.
            local bw_set="" bw_kind="" bw_banned="" bw_expires="" bw_tmo="" bw_src="" bw_note="" bw
            bw=$(_search_first_ban_window "$ip" "$nft_result")
            if [[ -n "$bw" ]]; then
                IFS='|' read -r bw_set bw_kind bw_banned bw_expires bw_tmo bw_src bw_note <<< "$bw"
            fi
            data=$(jq -n \
                --arg ip "$ip" \
                --arg found "$found" \
                --argjson locations "$locations_json" \
                --arg country_code "$geoip_cc" \
                --arg country_name "$geoip_cn" \
                --arg country_banned "$geoip_banned" \
                --arg bw_set "$bw_set" --arg bw_kind "$bw_kind" --arg bw_banned "$bw_banned" \
                --arg bw_expires "$bw_expires" --arg bw_tmo "$bw_tmo" --arg bw_src "$bw_src" --arg bw_note "$bw_note" \
                --arg now "$(date +%s)" \
                --arg ban_status "$ban_status" --arg ban_status_cause "$ban_status_cause" \
                'def iso: if . == "" then null else (tonumber | todate) end;
                 {ip: $ip, found: ($found == "true"), ban_status: $ban_status, ban_status_cause: (if $ban_status_cause == "" then null else $ban_status_cause end), locations: $locations, count: ($locations | length), geoip: {country_code: $country_code, country_name: $country_name, country_banned: ($country_banned == "true")},
                  ban_set: (if $bw_set == "" then null else $bw_set end),
                  banned_at: ($bw_banned | iso),
                  expires_at: ($bw_expires | iso),
                  expires_in_seconds: (if $bw_expires == "" then null else ([($bw_expires | tonumber) - ($now | tonumber), 0] | max) end),
                  timeout_seconds: (if $bw_tmo == "" then null else ($bw_tmo | tonumber) end),
                  permanent: (if $bw_kind == "permanent" then true elif $bw_kind == "timed" then false else null end),
                  source: (if $bw_src == "" then null else $bw_src end),
                  ban_note: (if $bw_note == "" then null else $bw_note end)}')
        else
            local found_bool="false"
            [[ "$found" == "true" ]] && found_bool="true"
            local banned_bool="false"
            [[ "$geoip_banned" == "true" ]] && banned_bool="true"
            # Without jq the kernel element cannot be read: the ban window is not known (null).
            local bsc_json="null"
            if [[ -n "$ban_status_cause" ]]; then
                local _dq='"' _bs='\\'
                local _bsc="${ban_status_cause//$_bs/}"
                bsc_json="\"${_bsc//$_dq/}\""
            fi
            data="{\"ip\":\"$ip\",\"found\":$found_bool,\"ban_status\":\"$ban_status\",\"ban_status_cause\":$bsc_json,\"locations\":$locations_json,\"count\":${#locations[@]},\"geoip\":{\"country_code\":\"$geoip_cc\",\"country_name\":\"$geoip_cn\",\"country_banned\":$banned_bool},\"ban_set\":null,\"banned_at\":null,\"expires_at\":null,\"expires_in_seconds\":null,\"timeout_seconds\":null,\"permanent\":null,\"source\":null,\"ban_note\":null}"
        fi
        json_output "true" "$data"
        return "$search_rc"
    fi

    # Display results (human-readable)
    _display_results "$ip" "$nft_result" "$feeds_result" "$geoip_result" "$country_banned" "$cidr_result"

    # Show suggested actions (unless --no-interactive flag used)
    if [[ "$interactive" == "true" ]]; then
        local is_banned="false"
        if [[ "$nft_result" == "FOUND"* ]]; then
            # Check if found in non-whitelist sets (actual ban)
            local _found_sets_check
            _found_sets_check=$(echo "$nft_result" | tail -n +2)
            while IFS= read -r _loc; do
                local _loc_set="${_loc##*:}"
                [[ "$_loc_set" != "whitelist" ]] && is_banned="true"
            done <<< "$_found_sets_check"
        fi

        # No quick actions without a ban verdict (v1.240).
        [[ "$ban_status" == "unavailable" ]] || _suggest_actions "$ip" "$is_banned"
    fi

    # Exit marker for testing validation
    command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "search"

    return "$search_rc"
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_search

# =============================================================================
# DIRECT EXECUTION SUPPORT
# =============================================================================

# If sourced directly (not via main CLI), run command
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_search "$@"
fi
