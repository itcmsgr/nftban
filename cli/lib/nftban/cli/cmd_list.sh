#!/usr/bin/env bash
# =============================================================================
# NFTBan - List Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: List banned IPs, whitelisted IPs, and other nftables sets
#
# meta:name="cmd_list"
# meta:type="cli"
# meta:header="List Command"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="List banned IPs, whitelist, and other nftables sets"
# meta:input="Optional: set type (banned, whitelist, all)"
# meta:output="List of IPs with metadata"
# meta:depends="bash,nft"
# meta:created_date="2025-11-24"
#
# meta:inventory.files=""
# meta:inventory.binaries="nft"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    set -Eeuo pipefail
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# Load NFT schema (single source of truth for table/set names)
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" || return 1
fi

# Load JSON helper
# shellcheck source=/usr/lib/nftban/helpers/json_output.sh
if [[ -f "${NFTBAN_LIB_DIR}/helpers/json_output.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/helpers/json_output.sh" || return 1
fi

# Prevent double-loading
[[ -n "${CMD_LIST_LOADED:-}" ]] && return 0
readonly CMD_LIST_LOADED=1

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

parse_nft_set() {
    # Parse nft set output and extract IPs (IP only, no metadata)
    # Args: $1 = nft output, $2 = set name
    local output="$1"
    local set_name="$2"

    # Extract elements from the set (multi-line format)
    # Format spans multiple lines:
    #   elements = { 1.2.3.4 timeout 1d expires 19h, 5.6.7.8,
    #                9.10.11.12 }
    #
    # Strategy:
    # 1. Join all lines into one
    # 2. Extract content between "elements = {" and "}"
    # 3. Split by comma and clean up
    # 4. Extract just the IP (first word before any timeout/expires/comment)
    # Note: grep/sed may return exit 1 with no matches, so use || true
    echo "$output" | \
        tr '\n' ' ' | \
        sed -n 's/.*elements = { *\([^}]*\).*/\1/p' | \
        tr ',' '\n' | \
        sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | \
        grep -v '^$' | \
        while IFS= read -r entry; do
            # v1.24.0: Extract just the IP (first word)
            echo "${entry%% *}"
        done || true
}

# =============================================================================
# BAN EXPIRY for the per-IP ban sets (blacklist_manual_ipv4/ipv6) (v1.239)
# =============================================================================
# Read ONLY from the kernel element: `nft -j list set` gives a timed element as
# {"elem": {"val": IP, "timeout": S, "expires": S}} and a permanent one as the bare "IP"
# string (the shape cmd_search.sh reads too). The interval sets (feeds/geoban) carry no
# per-IP time and are listed without one.

# The formatters below set a variable instead of printing, so the per-row table/JSON loop
# runs without a subshell per address.

# _list_fmt_duration <seconds> -> _LIST_DUR = "1h", "59m59s", "2d3h" (the nft style).
_list_fmt_duration() {
    local s="$1"
    _LIST_DUR=""
    [[ "$s" =~ ^[0-9]+$ ]] || { _LIST_DUR="?"; return 0; }
    if (( s >= 86400 )); then _LIST_DUR+="$((s / 86400))d"; s=$((s % 86400)); fi
    if (( s >= 3600 )); then _LIST_DUR+="$((s / 3600))h"; s=$((s % 3600)); fi
    if (( s >= 60 )); then _LIST_DUR+="$((s / 60))m"; s=$((s % 60)); fi
    if (( s > 0 )) || [[ -z "$_LIST_DUR" ]]; then _LIST_DUR+="${s}s"; fi
    return 0
}

# _list_add_ban_set <table> <set> <ipv4|ipv6> <now>
# Adds the set's addresses to the caller's all_ips and their ban window to ban_win:
#   "permanent" | "timed|TIMEOUT|EXPIRES_IN|EXPIRES_AT_UTC_ISO" | "unknown" (jq missing or
#   the JSON not parseable: the addresses come from the text form, the window is not
#   known). An unreadable set adds nothing (as before).
_list_add_ban_set() {
    local table="$1" set="$2" ver="$3" now="$4" js rows ip tmo exp iso
    js=$(timeout 10s nft -j list set "$table" "$set" 2>/dev/null) || { unread="${unread:-} $set"; return 0; }
    if command -v jq >/dev/null 2>&1 && rows=$(jq -r --argjson now "$now" '
            .nftables[]? | (.set? // empty) | .elem[]?
            | if type == "string" then {v: ., t: "", e: ""}
              elif (.elem.val? | type) == "string" then {v: .elem.val, t: (.elem.timeout // ""), e: (.elem.expires // "")}
              else empty end
            | [.v, (.t | tostring), (.e | tostring), (if (.e | type) == "number" then ($now + .e | todate) else "" end)]
            | @tsv' < <(printf '%s\n' "$js" 2>/dev/null) 2>/dev/null); then
        while IFS=$'\t' read -r ip tmo exp iso; do
            [[ -n "$ip" ]] || continue
            all_ips["$ip"]="blacklist:$ver"
            if [[ "$tmo" =~ ^[0-9]+$ ]] && (( tmo > 0 )); then
                ban_win["$ip"]="timed|${tmo}|${exp}|${iso}"
            else
                ban_win["$ip"]="permanent"
            fi
        done <<< "$rows"
        return 0
    fi
    while IFS= read -r ip; do
        [[ -n "$ip" ]] || continue
        all_ips["$ip"]="blacklist:$ver"; ban_win["$ip"]="unknown"
    done < <(parse_nft_set "$(timeout 10s nft list set "$table" "$set" 2>/dev/null)" "$set")
    return 0
}

# _list_expiry_text <window> <now> -> _LIST_EXP = the Expires column of the text table.
_list_expiry_text() {
    local w="$1" now="$2" tmo exp at
    case "$w" in
        permanent) _LIST_EXP="never" ;;
        timed\|*)
            IFS='|' read -r _ tmo exp _ <<< "$w"
            if [[ "$exp" =~ ^[0-9]+$ ]]; then
                printf -v at '%(%Y-%m-%d %H:%M:%S %Z)T' "$((now + exp))"
                _list_fmt_duration "$exp"
                _LIST_EXP="$at (in $_LIST_DUR)"
            else
                _list_fmt_duration "$tmo"
                _LIST_EXP="unknown (timeout $_LIST_DUR)"
            fi
            ;;
        unknown) _LIST_EXP="unknown" ;;
        *) _LIST_EXP="-" ;;
    esac
    return 0
}

# _list_expiry_json <window> -> _LIST_EXPJ = the expiry fields of one --json entry
# (null = not known, or not a per-IP ban set entry; expires_at null with permanent true =
# the ban never expires).
_list_expiry_json() {
    local w="$1" tmo exp iso
    case "$w" in
        permanent) _LIST_EXPJ='"permanent": true, "expires_at": null, "expires_in_seconds": null, "timeout_seconds": null' ;;
        timed\|*)
            IFS='|' read -r _ tmo exp iso <<< "$w"
            [[ "$exp" =~ ^[0-9]+$ ]] || exp="null"
            if [[ -n "$iso" ]]; then iso="\"$iso\""; else iso="null"; fi
            _LIST_EXPJ="\"permanent\": false, \"expires_at\": $iso, \"expires_in_seconds\": $exp, \"timeout_seconds\": $tmo"
            ;;
        *) _LIST_EXPJ='"permanent": null, "expires_at": null, "expires_in_seconds": null, "timeout_seconds": null' ;;
    esac
    return 0
}

# v1.241 UX-L1 U1: the whitelist.d file a live whitelist element comes from. Fills the
# caller's wl_src (element -> file stem: 00-system, 00-session, 30-trust-*, 99-manual,
# 99-management, ...; the first file in load order wins) and sets _LIST_WL_DIR_STATE =
# read | absent | unreadable. Exact match only (a host /32 or /128 is written bare, as nft
# prints it): an element that matches no line is a runtime-only add or entries nft merged
# into one range, and is shown as "unmatched", never as a file.
_list_wl_sources() {
    local d="${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d" f line ip stem
    _LIST_WL_DIR_STATE="read"
    if [[ ! -e "$d" && ! -L "$d" ]]; then _LIST_WL_DIR_STATE="absent"; return 0; fi
    if [[ ! -d "$d" || ! -r "$d" || ! -x "$d" ]]; then _LIST_WL_DIR_STATE="unreadable"; return 0; fi
    for f in "$d"/*.conf; do
        [[ -e "$f" ]] || continue
        if [[ ! -r "$f" ]]; then _LIST_WL_DIR_STATE="unreadable"; continue; fi
        stem="${f##*/}"; stem="${stem%.conf}"
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"
            ip="${line#"${line%%[![:space:]]*}"}"; ip="${ip%%[[:space:]]*}"
            [[ -n "$ip" ]] || continue
            ip="${ip,,}"
            if [[ "$ip" == *:* ]]; then ip="${ip%/128}"; else ip="${ip%/32}"; fi
            [[ -n "${wl_src[$ip]+x}" ]] || wl_src["$ip"]="$stem"
        done < "$f"
    done
    return 0
}

# _list_wl_source <element> -> _LIST_SRC = file stem | "unmatched" | "unknown" (whitelist.d
# could not be read).
_list_wl_source() {
    _LIST_SRC="${wl_src[${1,,}]:-}"
    if [[ -z "$_LIST_SRC" ]]; then
        if [[ "$_LIST_WL_DIR_STATE" == unreadable ]]; then _LIST_SRC="unknown"; else _LIST_SRC="unmatched"; fi
    fi
    return 0
}

# =============================================================================
# COMMAND HANDLER
# =============================================================================

nftban_cmd_list() {
    # List IPs from nftables sets
    # Usage: nftban list [banned|whitelist|all] [--json]

    local list_type="banned"  # Default to banned IPs
    local json_output=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            banned|ban)
                list_type="banned"
                shift
                ;;
            whitelist|white)
                list_type="whitelist"
                shift
                ;;
            all)
                list_type="all"
                shift
                ;;
            --json|-j)
                json_output=true
                shift
                ;;
            help|-h|--help)
                nftban_cmd_list_usage
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                nftban_cmd_list_usage >&2
                return 1
                ;;
        esac
    done

    # Show banner (skip for JSON output)
    if [[ "$json_output" != "true" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
            nftban_banner
        fi
        echo ""
    fi

    # Collect IPs from sets
    declare -A all_ips=()
    local unread=""   # v1.241: sets nft could not read; "0 entries" is said only for a set that was read
    # v1.239: ban window per address of the per-IP ban sets (see _list_add_ban_set)
    declare -A ban_win=()
    # shellcheck disable=SC2034  # Reserved for pagination
    local ip_count=0
    local now
    now=$(date +%s)

    if [[ "$list_type" == "banned" || "$list_type" == "all" ]]; then
        # v1.33.0: Hash sets first (manual/auto-detect, O(1)); v1.239: read as JSON so
        # each address keeps its own timeout/expires.
        _list_add_ban_set "${NFTBAN_TABLE_IPV4}" blacklist_manual_ipv4 ipv4 "$now"
        _list_add_ban_set "${NFTBAN_TABLE_IPV6}" blacklist_manual_ipv6 ipv6 "$now"

        # Interval sets (feeds/geoban, CIDR aggregation)
        if timeout 10s nft list set "${NFTBAN_TABLE_IPV4}" blacklist_ipv4 &>/dev/null; then
            while IFS= read -r ip; do
                [[ -n "$ip" && -z "${all_ips[$ip]+x}" ]] && all_ips["$ip"]="blacklist:ipv4"
            done < <(parse_nft_set "$(timeout 10s nft list set "${NFTBAN_TABLE_IPV4}" blacklist_ipv4 2>/dev/null)" "blacklist_ipv4")
        else
            unread+=" blacklist_ipv4"
        fi
        if timeout 10s nft list set "${NFTBAN_TABLE_IPV6}" blacklist_ipv6 &>/dev/null; then
            while IFS= read -r ip; do
                [[ -n "$ip" && -z "${all_ips[$ip]+x}" ]] && all_ips["$ip"]="blacklist:ipv6"
            done < <(parse_nft_set "$(timeout 10s nft list set "${NFTBAN_TABLE_IPV6}" blacklist_ipv6 2>/dev/null)" "blacklist_ipv6")
        else
            unread+=" blacklist_ipv6"
        fi
    fi

    # v1.241 U1: whitelist element -> whitelist.d file (see _list_wl_sources)
    declare -A wl_src=()
    _LIST_WL_DIR_STATE="read"
    local wl_unmatched=0
    if [[ "$list_type" == "whitelist" || "$list_type" == "all" ]]; then
        _list_wl_sources
        # v0.7.3: Get whitelist_ipv4
        if timeout 10s nft list set "${NFTBAN_TABLE_IPV4}" whitelist_ipv4 &>/dev/null; then
            while IFS= read -r ip; do
                [[ -n "$ip" ]] && all_ips["$ip"]="whitelist:ipv4"
            done < <(parse_nft_set "$(timeout 10s nft list set "${NFTBAN_TABLE_IPV4}" whitelist_ipv4 2>/dev/null)" "whitelist_ipv4")
        else
            unread+=" whitelist_ipv4"
        fi

        # Get whitelist_ipv6
        if timeout 10s nft list set "${NFTBAN_TABLE_IPV6}" whitelist_ipv6 &>/dev/null; then
            while IFS= read -r ip; do
                [[ -n "$ip" ]] && all_ips["$ip"]="whitelist:ipv6"
            done < <(parse_nft_set "$(timeout 10s nft list set "${NFTBAN_TABLE_IPV6}" whitelist_ipv6 2>/dev/null)" "whitelist_ipv6")
        else
            unread+=" whitelist_ipv6"
        fi
    fi

    # Output results
    if [[ "$json_output" == "true" ]]; then
        # JSON output
        echo "{"
        echo "  \"success\": true,"
        echo "  \"type\": \"$list_type\","
        echo "  \"total\": ${#all_ips[*]},"
        echo "  \"ips\": ["

        # Safe array iteration compatible with set -u
        if [[ ${#all_ips[@]} -gt 0 ]]; then
            local first=true
            for ip in "${!all_ips[@]}"; do
                local meta="${all_ips[$ip]}"
                local set_name="${meta%:*}"
                local ip_version="${meta#*:}"

                if [[ "$first" == "true" ]]; then
                    first=false
                else
                    echo ","
                fi

                # v1.239: expiry of a per-IP ban set entry (null fields otherwise)
                local win=""
                [[ "$set_name" == "blacklist" ]] && win="${ban_win[$ip]:-}"

                # v1.24.0: Output structured IP field (ip only, no embedded metadata)
                _list_expiry_json "$win"
                # v1.241 U1 (additive): whitelist.d source of a whitelist entry, null otherwise
                local srcj="null"
                if [[ "$set_name" == "whitelist" ]]; then _list_wl_source "$ip"; srcj="\"$_LIST_SRC\""; fi
                echo -n "    {\"ip\": \"$ip\", \"set\": \"$set_name\", \"version\": \"$ip_version\", $_LIST_EXPJ, \"source\": $srcj}"
            done
        fi

        echo ""
        echo "  ]"
        echo "}"
    else
        # Text output with clear descriptions
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        case "$list_type" in
            banned)
                echo "📋 NFTBan List - BANNED IPs"
                echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
                echo ""
                echo "These IPs are currently BLOCKED by the firewall."
                echo "They cannot access any services on this server."
                ;;
            whitelist)
                echo "📋 NFTBan List - WHITELISTED IPs"
                echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
                echo ""
                echo "Exempt entries: the ban paths skip them. Host input: NFTBan accepts them"
                echo "before any ban, rate limit or port rule. Forwarded traffic: exempt from bans"
                echo "only; forward port/route rows still apply."
                ;;
            all)
                echo "📋 NFTBan List - ALL IPs"
                echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
                echo ""
                echo "Combined view of both banned and whitelisted IPs."
                ;;
        esac
        echo ""

        # Count by type
        local banned_count=0
        local whitelist_count=0
        local ipv4_count=0
        local ipv6_count=0

        if [[ ${#all_ips[@]} -gt 0 ]]; then
            for ip in "${!all_ips[@]}"; do
                local meta="${all_ips[$ip]}"
                local set_name="${meta%:*}"
                local ip_version="${meta#*:}"

                [[ "$set_name" == "blacklist" ]] && banned_count=$((banned_count + 1))
                [[ "$set_name" == "whitelist" ]] && whitelist_count=$((whitelist_count + 1))
                [[ "$ip_version" == "ipv4" ]] && ipv4_count=$((ipv4_count + 1))
                [[ "$ip_version" == "ipv6" ]] && ipv6_count=$((ipv6_count + 1)) || true
            done
        fi

        echo "📊 Summary:"
        # v1.241 CI-A008: these are set entries; a prefix or range counts once.
        if [[ -n "$unread" ]]; then
            echo "   Entries: UNKNOWN. Not readable:$unread"
            if [[ $EUID -ne 0 ]]; then echo "   These sets can be read only from a root shell. One address: nftban search <IP>"
            else echo "   Is the firewall loaded? Check: nftban status"; fi
            echo "   Read so far: ${#all_ips[*]}"
        else
            echo "   Entries: ${#all_ips[*]} (a prefix or range counts once)"
        fi
        if [[ "$list_type" == "all" ]]; then
            echo "   ├── Banned:     $banned_count"
            echo "   └── Whitelisted: $whitelist_count"
        fi
        echo "   IPv4: $ipv4_count | IPv6: $ipv6_count"
        echo ""
        echo "────────────────────────────────────────────────────────────────────"
        printf "  %-42s %-12s %-8s %-16s %s\n" "IP Address" "Type" "Version" "Source" "Expires"
        echo "────────────────────────────────────────────────────────────────────"

        # Safe array iteration compatible with set -u
        if [[ ${#all_ips[@]} -gt 0 ]]; then
            # Create sorted array of keys first
            local sorted_keys=()
            while IFS= read -r key; do
                sorted_keys+=("$key")
            done < <(printf '%s\n' "${!all_ips[@]}" | sort)

            # v1.153 UX-A4: clamp the IP column in the HUMAN table so a long
            # IPv6 CIDR (e.g. 2400:cb00:…:ffff/128, up to 51 chars) cannot push
            # the Type/Version columns out of alignment. The clamp affects the
            # human view ONLY — the --json path above emits the full, unclamped
            # IP value. Width 40 matches the "%-40s" column header above.
            local _ipcol_w=40
            wl_unmatched=0
            for ip in "${sorted_keys[@]}"; do
                local meta="${all_ips[$ip]}"
                local set_name="${meta%:*}"
                local ip_version="${meta#*:}"
                local icon=""
                [[ "$set_name" == "blacklist" ]] && icon="🚫"
                [[ "$set_name" == "whitelist" ]] && icon="✅"
                # Display value: clamp to the column width with an ASCII '...'
                # marker so the table stays aligned (ASCII keeps printf's byte
                # padding == visual padding). Full value remains in --json.
                local ip_disp="$ip"
                if (( ${#ip_disp} > _ipcol_w )); then
                    ip_disp="${ip_disp:0:_ipcol_w-3}..."
                fi
                # v1.239: Expires = "never" (permanent), local time + time left (timed),
                # "-" for an entry with no per-IP time (feed/geoban range, whitelist).
                local win=""
                [[ "$set_name" == "blacklist" ]] && win="${ban_win[$ip]:-}"
                _list_expiry_text "$win" "$now"
                local src="-"
                if [[ "$set_name" == "whitelist" ]]; then
                    _list_wl_source "$ip"; src="$_LIST_SRC"
                    [[ "$src" == unmatched ]] && wl_unmatched=$((wl_unmatched + 1))
                fi
                printf "  %s %-40s %-12s %-8s %-16s %s\n" "$icon" "$ip_disp" "$set_name" "$ip_version" "${src:0:16}" "$_LIST_EXP"
            done
        else
            echo ""
            if [[ -n "$unread" ]]; then echo "  (UNKNOWN: the sets could not be read)"; else echo "  (No IPs found)"; fi
        fi

        echo "────────────────────────────────────────────────────────────────────"

        # v1.241 U1: what the Source column can and cannot say
        if [[ "$list_type" != "banned" ]]; then
            echo "Source = the whitelist.d file holding this exact entry (00-system, 00-session,"
            echo "         30-trust-*, 99-manual, 99-management)."
            if (( wl_unmatched > 0 )); then
                echo "         unmatched ($wl_unmatched): no whitelist.d line has this exact entry: a runtime-only"
                echo "         add (not persistent: the next sync or rebuild drops it) or entries nft merged"
                echo "         into one range. Check: nftban whitelist verify"
            fi
            if [[ "$_LIST_WL_DIR_STATE" == unreadable ]]; then
                echo "         unknown: whitelist.d (or a file in it) could not be read."
            fi
        fi

        # Check if there are ranges (entries with '-') and explain
        local has_ranges=false
        if [[ ${#all_ips[@]} -gt 0 ]]; then
            for ip in "${!all_ips[@]}"; do
                if [[ "$ip" == *"-"* ]]; then
                    has_ranges=true
                    break
                fi
            done
        fi

        if [[ "$has_ranges" == "true" ]]; then
            echo ""
            echo "ℹ️  Note: Entries with '-' are IP RANGES (e.g., 192.0.2.4-192.0.2.10)"
            echo "   nftables auto-merges adjacent IPs for efficiency."
            echo "   Use 'nftban search <IP>' to check if a specific IP is banned."
        fi

        echo ""
        echo "💡 Commands:"
        case "$list_type" in
            banned)
                echo "   nftban search <IP>       - Check if specific IP is banned"
                echo "   nftban unban <IP>        - Remove IP from blacklist"
                ;;
            whitelist)
                echo "   nftban whitelist add --static <IP> - Add permanently (root shell)"
                echo "   nftban whitelist add <IP>          - Add until the next sync or rebuild"
                echo "   nftban whitelist remove <IP>       - Remove from the live whitelist"
                ;;
            all)
                echo "   nftban list banned       - Show only banned IPs"
                echo "   nftban list whitelist    - Show only whitelisted IPs"
                echo "   nftban list all --json   - Export as JSON"
                ;;
        esac
        echo ""
    fi

    return 0
}

nftban_cmd_list_usage() {
    cat <<EOF
Usage: nftban list [TYPE] [OPTIONS]

List IPs from nftables sets (active firewall rules).

TYPES:
  banned        List banned IPs (temp_ban + blacklist) [default]
  whitelist     List whitelisted IPs (from firewall)
  all           List all IPs (banned + whitelist)

OPTIONS:
  --json, -j    Output in JSON format
  --help, -h    Show this help message

EXPIRES (banned IPs of the manual/auto-detect sets, read from the kernel):
  never                          Permanent ban
  <local time> (in <time left>)  Timed ban: when it ends
  -                              Feed/geoban range or whitelist: no per-IP time
  --json adds per IP: permanent, expires_at (UTC, null when permanent),
  expires_in_seconds, timeout_seconds. 'nftban search <IP>' also shows
  when the ban started and its source.

EXAMPLES:
  nftban list                    # List all banned IPs
  nftban list banned --json      # List banned IPs in JSON
  nftban list whitelist          # List whitelisted IPs from firewall
  nftban list all --json         # List all IPs in JSON

WHITELIST COMMANDS COMPARISON:
  nftban list whitelist          # Shows IPs loaded in nftables (active now)
  nftban whitelist list          # Shows the live whitelist and the server's own addresses
  nftban whitelist-system show   # Shows only system auto-detected IPs

TIP: Use 'nftban list whitelist' to see what's currently in the whitelist.
     The Source column names the whitelist.d file that stores an entry.

EOF
}

# Export functions
export -f nftban_cmd_list
export -f nftban_cmd_list_usage

# =============================================================================
# EXECUTE IF RUN DIRECTLY
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_list "$@"
fi
