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

    # v1.241: a switched-off GeoBan blocks no country, whatever files exist.
    # shellcheck source=/usr/lib/nftban/lib/module_authority.sh
    declare -F nftban_geoban_switched_off >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
    declare -F nftban_geoban_switched_off >/dev/null 2>&1 && nftban_geoban_switched_off && return 1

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

# v1.241 F1 (FEAT-FORENSIC-INDEPENDENT-READ-ONLY-MODULE): the per-IP readers (_search_nftables,
# _search_banlog_last*, _search_permanent_record, _search_ban_window, _search_first_ban_window,
# _search_feeds, _ip_in_cidr, _search_feeds_cidr) live in lib/nftban_ip_evidence.sh, shared with
# nftban forensic.
# Sourced ONCE here at load time (include guard), never inside nftban_cmd_search.
# shellcheck source=/usr/lib/nftban/lib/nftban_ip_evidence.sh
source "${NFTBAN_LIB_DIR}/lib/nftban_ip_evidence.sh" || return 1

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

# _search_http_campaign <ip>: is an IPv4 address inside a BotScan campaign range? That set has its
# own rule and drops HTTP/HTTPS only. Prints true, false (also when the host has no such set) or
# unknown (the set could not be read).
_search_http_campaign() {
    local err=""
    [[ "$1" == *:* ]] && { echo false; return 0; }
    if err=$(timeout 10 nft get element ip nftban campaign_prefix_ipv4 "{ $1 }" 2>&1 >/dev/null); then
        echo true
    elif [[ "$err" == *"No such file or directory"* ]]; then
        echo false
    else
        echo unknown
    fi
}

_display_results() {
    local ip="$1"
    local nft_result="$2"
    local feeds_result="$3"
    local geoip_result="${4:-}"
    local country_banned="${5:-false}"
    local cidr_result="${6:-}"
    local http_campaign="${7:-false}"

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
        if [[ "$http_campaign" == "true" ]]; then
            echo "✗ STATUS: BLOCKED on HTTP/HTTPS ports only (BotScan campaign range)"
            echo "  Other ports are not blocked. The range is in campaign_prefix_ipv4 and expires on its own."
        elif [[ "$http_campaign" == "unknown" ]]; then
            echo "? STATUS: in no ban set; HTTP/HTTPS campaign ranges could not be read"
        else
            echo "✓ STATUS: NOT BANNED"
        fi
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
        echo "  Move to whitelist (permanent, from a root shell):"
        echo "    nftban whitelist add --static $ip"
        echo "  Only until the next sync or rebuild:"
        echo "    nftban whitelist add $ip"
    else
        echo "  Ban temporarily (1 hour):"
        echo "    nftban ban $ip --timeout 3600"
        echo ""
        echo "  Ban permanently:"
        echo "    nftban ban $ip"
        echo ""
        echo "  Add to whitelist (permanent, from a root shell):"
        echo "    nftban whitelist add --static $ip"
        echo "  Only until the next sync or rebuild:"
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
    - An IPv4 address inside a BotScan campaign range is blocked on
      HTTP/HTTPS ports only (--json: ban_status not_banned,
      http_campaign_block true; null when that set cannot be read)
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
            echo "  nftban port add $query tcp in   # incoming TCP"
            echo "  nftban port add $query udp in   # incoming UDP"
            echo "  nftban port add $query both in  # both"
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
    local ban_status="unavailable" ban_status_cause="" http_campaign="false"
    case "$nft_result" in
        FOUND*)
            ban_status="whitelisted"
            local _bs_loc
            while IFS= read -r _bs_loc; do
                [[ -n "$_bs_loc" && "${_bs_loc##*:}" != "whitelist" ]] && ban_status="banned"
            done <<< "$(printf '%s\n' "$nft_result" | tail -n +2)"
            ;;
        NOT_FOUND*)
            ban_status="not_banned"
            http_campaign=$(_search_http_campaign "$ip")
            ;;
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

        if [[ "$http_campaign" == "true" ]]; then
            found="true"
            locations+=("nftban:campaign_prefix")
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
                --arg http_campaign "$http_campaign" \
                'def iso: if . == "" then null else (tonumber | todate) end;
                 {ip: $ip, found: ($found == "true"), ban_status: $ban_status, ban_status_cause: (if $ban_status_cause == "" then null else $ban_status_cause end), locations: $locations, count: ($locations | length), geoip: {country_code: $country_code, country_name: $country_name, country_banned: ($country_banned == "true")},
                  ban_set: (if $bw_set == "" then null else $bw_set end),
                  banned_at: ($bw_banned | iso),
                  expires_at: ($bw_expires | iso),
                  expires_in_seconds: (if $bw_expires == "" then null else ([($bw_expires | tonumber) - ($now | tonumber), 0] | max) end),
                  timeout_seconds: (if $bw_tmo == "" then null else ($bw_tmo | tonumber) end),
                  permanent: (if $bw_kind == "permanent" then true elif $bw_kind == "timed" then false else null end),
                  source: (if $bw_src == "" then null else $bw_src end),
                  ban_note: (if $bw_note == "" then null else $bw_note end)}
                 + (if $http_campaign == "true" then {http_campaign_block: true} elif $http_campaign == "unknown" then {http_campaign_block: null} else {} end)')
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
            local hc_json=""
            [[ "$http_campaign" == "true" ]] && hc_json=',"http_campaign_block":true'
            [[ "$http_campaign" == "unknown" ]] && hc_json=',"http_campaign_block":null'
            data="{\"ip\":\"$ip\",\"found\":$found_bool,\"ban_status\":\"$ban_status\",\"ban_status_cause\":$bsc_json,\"locations\":$locations_json,\"count\":${#locations[@]},\"geoip\":{\"country_code\":\"$geoip_cc\",\"country_name\":\"$geoip_cn\",\"country_banned\":$banned_bool},\"ban_set\":null,\"banned_at\":null,\"expires_at\":null,\"expires_in_seconds\":null,\"timeout_seconds\":null,\"permanent\":null,\"source\":null,\"ban_note\":null$hc_json}"
        fi
        json_output "true" "$data"
        return "$search_rc"
    fi

    # Display results (human-readable)
    _display_results "$ip" "$nft_result" "$feeds_result" "$geoip_result" "$country_banned" "$cidr_result" "$http_campaign"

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
