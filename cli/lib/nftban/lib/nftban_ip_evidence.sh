#!/usr/bin/env bash
# =============================================================================
# NFTBan - per-IP evidence readers (shared by nftban search and nftban forensic)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_ip_evidence"
# meta:type="lib"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="Read-only per-IP readers: kernel set membership and ban window, bans.log history across rotation, the permanent-ban record, feed exact match and CIDR containment. Moved unchanged from cli/cmd_search.sh (v1.241 F1, FEAT-FORENSIC-INDEPENDENT-READ-ONLY-MODULE) so that search and forensic use one engine."
# meta:inventory.files="/usr/lib/nftban/lib/nftban_ip_evidence.sh"
# meta:inventory.binaries="nft,jq,gzip,nftban-core,python3"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,NFTBAN_FEEDS_DIR,NFTBAN_CORE_BIN"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nft read access"
#
# v1.241 F1: the function names are unchanged (tests call and replace them by name). This file
# sets no shell option and has no top-level side effect: it only defines functions (and loads
# lib/nftban_banlog_history.sh, which also only defines functions). NFTBAN_FEEDS_DIR is READ
# here; cmd_search.sh keeps its readonly definition.
# =============================================================================

# Include guard: loaded once (cmd_search.sh sources it at load time, never inside a function,
# so a reader replaced by a test after sourcing stays replaced).
[[ -n "${_NFTBAN_IP_EVIDENCE_LOADED:-}" ]] && return 0
_NFTBAN_IP_EVIDENCE_LOADED=1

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

# The rotation-set reader (nftban_banlog_history_cat) lives in lib/nftban_banlog_history.sh
# (also loaded by lib/cmd_common.sh, which the dispatcher loads); load it here too when this
# file is sourced on its own.
if ! declare -F nftban_banlog_history_cat >/dev/null 2>&1; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_banlog_history.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_banlog_history.sh" 2>/dev/null || true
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

    if [[ ! -d "${NFTBAN_FEEDS_DIR:-/var/lib/nftban/feeds}" ]]; then
        return 1
    fi

    for feed_file in "${NFTBAN_FEEDS_DIR:-/var/lib/nftban/feeds}"/*.txt; do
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

    if [[ ! -d "${NFTBAN_FEEDS_DIR:-/var/lib/nftban/feeds}" ]]; then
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
        if echo "$check_output" | grep >/dev/null "Found in feeds\|🔴.*feeds"; then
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
