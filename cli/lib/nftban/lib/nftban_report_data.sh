#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_report_data" meta:type="lib" meta:version="1.48.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Centralized data collection using nft_schema.sh SSOT"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"

set -Eeuo pipefail

# Module guard
[[ -n "${NFTBAN_REPORT_DATA_LOADED:-}" ]] && return 0
readonly NFTBAN_REPORT_DATA_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================
readonly REPORT_CACHE_DIR="${NFTBAN_CACHE_DIR:-/var/cache/nftban}"
# shellcheck disable=SC2034  # Reserved for future caching implementation
readonly REPORT_CACHE_FILE="${REPORT_CACHE_DIR}/report_data.json"
# shellcheck disable=SC2034  # Reserved for future caching implementation
readonly REPORT_CACHE_TTL=5  # seconds

# =============================================================================
# CONFIG MERGED-READ HELPER
# =============================================================================

# Read a single KEY from a base .conf and its sibling .conf.local.
# Base is read first, then .conf.local override. .conf.local wins if it
# defines the key, even if the value is empty. Pure shell; does not source
# either file (so malformed .local cannot crash the report layer); does not
# require jq.
# Args: $1 = base .conf path; $2 = key name (e.g. DDOS_ENABLED)
# Output: the value (without surrounding quotes), or empty if undefined.
_read_conf_key() {
    local base="$1"
    local key="$2"
    local local_file="${base%.conf}.conf.local"
    local line=""
    local val=""

    if [[ -f "$base" ]]; then
        line=$(grep -E "^${key}=" "$base" 2>/dev/null | tail -1 || true)
        if [[ -n "$line" ]]; then
            val=$(printf '%s\n' "$line" | cut -d'"' -f2)
        fi
    fi

    if [[ -f "$local_file" ]]; then
        line=$(grep -E "^${key}=" "$local_file" 2>/dev/null | tail -1 || true)
        if [[ -n "$line" ]]; then
            val=$(printf '%s\n' "$line" | cut -d'"' -f2)
        fi
    fi

    printf '%s' "$val"
}

# =============================================================================
# CORE DATA COLLECTION (uses nft_schema.sh SSOT)
# =============================================================================

# Collect all report data in one call (cached)
# Returns: associative array via nameref
nftban_report_collect_all() {
    local -n _data="$1"

    # Get counts from nft_schema.sh (SINGLE SOURCE OF TRUTH)
    local counts_json
    if declare -f nftban_nft_count_all_sets &>/dev/null; then
        counts_json=$(nftban_nft_count_all_sets 2>/dev/null || echo '{}')
    else
        counts_json='{}'
    fi

    # Parse ban counts
    if command -v jq &>/dev/null && [[ -n "$counts_json" ]]; then
        # ⛔ `// 0` IS LAUNDERING ON A COUNT FIELD. nftban_count_json emits null for
        # "could not read the kernel"; `// 0` turns that into "measured zero" — the
        # ORIGINAL P1S-C defect one layer downstream. jq treats only null/false as
        # falsy, so a REAL 0 still survives `// "UNKNOWN"`, while an unknown stays
        # distinguishable. Only counts_json-derived fields are converted here: load,
        # memory, disk and latency come from other producers and are NOT unknown-capable.
        _data[BANS_IPV4]=$(echo "$counts_json" | jq -r '.blacklist.ipv4 // "UNKNOWN"')
        _data[BANS_IPV6]=$(echo "$counts_json" | jq -r '.blacklist.ipv6 // "UNKNOWN"')
        _data[ACTIVE_BANS]=$(echo "$counts_json" | jq -r '.blacklist.total // "UNKNOWN"')
        _data[BANS_TEMP]=$(echo "$counts_json" | jq -r '.temporary.total // "UNKNOWN"')
        _data[BANS_PERM]=$(echo "$counts_json" | jq -r '.permanent.total // "UNKNOWN"')
        _data[WHITELIST_COUNT]=$(echo "$counts_json" | jq -r '.whitelist.total // "UNKNOWN"')
    else
        # v1.241 (RAT-046 / CI-A008 follow-up): without jq nothing was read, so
        # every count is UNKNOWN. These were hard-coded 0 ("nothing banned,
        # nothing whitelisted") for a host that was never measured.
        _data[BANS_IPV4]=UNKNOWN
        _data[BANS_IPV6]=UNKNOWN
        _data[ACTIVE_BANS]=UNKNOWN
        _data[BANS_TEMP]=UNKNOWN
        _data[BANS_PERM]=UNKNOWN
        _data[WHITELIST_COUNT]=UNKNOWN
    fi

    # v1.241 RAT-046: ban figures from the reader `nftban status` uses (feed +
    # local ban set + campaign /24 set per family). .blacklist.* above is the
    # feed set only, so a host whose bans are all local reported 0 active bans.
    if declare -f nftban_nft_ban_entries >/dev/null 2>&1; then
        local _e4 _e6
        _e4=$(nftban_nft_ban_entries ipv4); _e6=$(nftban_nft_ban_entries ipv6)
        _data[BANS_IPV4]="${_e4##* }"
        _data[BANS_IPV6]="${_e6##* }"
        _data[ACTIVE_BANS]=$(nftban_count_sum "${_e4##* }" "${_e6##* }")
    fi

    # Basic system info
    _data[HOSTNAME]=$(timeout 2 hostname -f 2>/dev/null || hostname)
    _data[SERVER_IP]=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "unknown")
    _data[DATE]=$(date '+%Y-%m-%d')
    _data[TIME]=$(date '+%H:%M:%S')
    _data[NFTBAN_VERSION]="${NFTBAN_VERSION:-unknown}"
    _data[REPORT_PERIOD]="Daily"

    # 24h activity (from logs)
    _data[BANS_24H]=$(_count_bans_24h)
    _data[UNBANS_24H]=$(_count_unbans_24h)
    _data[UNIQUE_IPS_24H]=$(_count_unique_ips_24h)

    # Health status
    local health_status
    health_status=$(_get_health_status)
    _data[HEALTH_STATUS]="$health_status"
    _data[HEALTH_STATUS_CLASS]=$(_health_to_class "$health_status")

    # Module statuses
    _collect_module_status _data

    # Feeds info
    _collect_feeds_info _data

    # RBL info
    _collect_rbl_info _data

    # Security posture (low noise)
    _collect_posture_info _data

    # System resources (from shared checks)
    _collect_system_resources _data

    # Suricata status (from shared checks)
    _collect_suricata_status _data

    # DNS status (from shared checks)
    _collect_dns_status _data
}

# =============================================================================
# 24H ACTIVITY COUNTERS
# =============================================================================

_count_bans_24h() {
    local ban_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log"
    local since
    since=$(date -d '24 hours ago' '+%Y-%m-%d' 2>/dev/null || date '+%Y-%m-%d')

    if [[ -f "$ban_log" ]]; then
        grep -c "^${since}" "$ban_log" 2>/dev/null || true
    else
        echo 0
    fi
}

_count_unbans_24h() {
    # v1.150 (LOG-06): unbans are NOT TRACKED. The previous source,
    # ${NFTBAN_LOG_DIR}/unbans.log, has no writer anywhere in the codebase, so
    # this count was always 0 while falsely implying a real source. Report a
    # truthful, hard-coded 0 rather than reading a phantom log file. (If an
    # unban-event writer is added later, restore the date-scan here.)
    echo 0
}

_count_unique_ips_24h() {
    local ban_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log"
    local since
    since=$(date -d '24 hours ago' '+%Y-%m-%d' 2>/dev/null || date '+%Y-%m-%d')

    if [[ -f "$ban_log" ]]; then
        # pipefail-safe single-emit: wrap zero-match grep so wc emits exactly one count,
        # never "0\n0" (grep-fail + trailing `|| echo 0`) which crashed the caller's arith.
        # v1.230.0 P1-1: -a — this grep EMITS to stdout (unlike the `grep -c` at :149,
        # which is NUL-safe). Without -a a NUL run from an unclean shutdown truncates
        # the stream and undercounts unique IPs while still exiting 0.
        { grep -a "^${since}" "$ban_log" 2>/dev/null || true; } | cut -d'|' -f4 | sort -u | wc -l
    else
        echo 0
    fi
}

# =============================================================================
# HEALTH STATUS
# =============================================================================

_get_health_status() {
    # Check cached health status first
    local health_cache="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/health/status.json"

    if [[ -f "$health_cache" ]]; then
        local status
        status=$(jq -r '.overall // "unknown"' "$health_cache" 2>/dev/null || echo "unknown")
        case "$status" in
            ok|healthy) echo "OK" ;;
            degraded|warning) echo "Degraded" ;;
            critical|error) echo "Critical" ;;
            *) echo "Unknown" ;;
        esac
    else
        # Fallback: check if critical services are running
        if systemctl is-active nftables &>/dev/null; then
            echo "OK"
        else
            echo "Critical"
        fi
    fi
}

_health_to_class() {
    local status="$1"
    case "$status" in
        OK|ok|healthy) echo "ok" ;;
        Degraded|degraded|warning) echo "degraded" ;;
        Critical|critical|error) echo "critical" ;;
        *) echo "degraded" ;;
    esac
}

# =============================================================================
# MODULE STATUS COLLECTION
# =============================================================================

_collect_module_status() {
    local -n _mdata="$1"

    # DDoS Module
    local ddos_enabled
    ddos_enabled=$(_read_conf_key "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/main.conf" DDOS_ENABLED)
    [[ -z "$ddos_enabled" ]] && ddos_enabled="false"

    if [[ "$ddos_enabled" == "true" ]]; then
        _mdata[MODULE_DDOS_STATUS]="Active"
        _mdata[MODULE_DDOS_STATUS_CLASS]="status-active"
        _mdata[MODULE_DDOS_CLASS]="active"
        _mdata[MODULE_DDOS_ACTIVITY]=$(_get_module_activity "ddos")
    else
        _mdata[MODULE_DDOS_STATUS]="Disabled"
        _mdata[MODULE_DDOS_STATUS_CLASS]="status-inactive"
        _mdata[MODULE_DDOS_CLASS]="inactive"
        _mdata[MODULE_DDOS_ACTIVITY]="-"
    fi

    # Portscan Module
    local portscan_enabled
    portscan_enabled=$(_read_conf_key "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf" PORTSCAN_ENABLED)
    [[ -z "$portscan_enabled" ]] && portscan_enabled="false"

    if [[ "$portscan_enabled" == "true" ]]; then
        _mdata[MODULE_PORTSCAN_STATUS]="Active"
        _mdata[MODULE_PORTSCAN_STATUS_CLASS]="status-active"
        _mdata[MODULE_PORTSCAN_CLASS]="active"
        _mdata[MODULE_PORTSCAN_ACTIVITY]=$(_get_module_activity "portscan")
    else
        _mdata[MODULE_PORTSCAN_STATUS]="Disabled"
        _mdata[MODULE_PORTSCAN_STATUS_CLASS]="status-inactive"
        _mdata[MODULE_PORTSCAN_CLASS]="inactive"
        _mdata[MODULE_PORTSCAN_ACTIVITY]="-"
    fi

    # Login Monitor (v1.48.0: loginmon module runs inside nftband daemon)
    if systemctl is-active nftband.service &>/dev/null; then
        _mdata[MODULE_LOGIN_STATUS]="Active"
        _mdata[MODULE_LOGIN_STATUS_CLASS]="status-active"
        _mdata[MODULE_LOGIN_CLASS]="active"
        _mdata[MODULE_LOGIN_ACTIVITY]=$(_get_module_activity "login")
    else
        _mdata[MODULE_LOGIN_STATUS]="Disabled"
        _mdata[MODULE_LOGIN_STATUS_CLASS]="status-inactive"
        _mdata[MODULE_LOGIN_CLASS]="inactive"
        _mdata[MODULE_LOGIN_ACTIVITY]="-"
    fi

    # Threat Feeds
    local feeds_count
    feeds_count=$(_count_enabled_feeds)
    if [[ "$feeds_count" -gt 0 ]]; then
        _mdata[MODULE_FEEDS_STATUS]="Active"
        _mdata[MODULE_FEEDS_STATUS_CLASS]="status-active"
        _mdata[MODULE_FEEDS_CLASS]="active"
    else
        _mdata[MODULE_FEEDS_STATUS]="Disabled"
        _mdata[MODULE_FEEDS_STATUS_CLASS]="status-inactive"
        _mdata[MODULE_FEEDS_CLASS]="inactive"
    fi
    _mdata[FEEDS_COUNT]="$feeds_count"

    # GeoBan
    local geoban_enabled
    geoban_enabled=$(_read_conf_key "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/geoban/main.conf" GEOBAN_ENABLED)
    [[ -z "$geoban_enabled" ]] && geoban_enabled="false"

    if [[ "$geoban_enabled" == "true" ]]; then
        _mdata[MODULE_GEOBAN_STATUS]="Active"
        _mdata[MODULE_GEOBAN_STATUS_CLASS]="status-active"
        _mdata[MODULE_GEOBAN_CLASS]="active"
        _mdata[MODULE_GEOBAN_ACTIVITY]=$(_get_geoban_countries)
    else
        _mdata[MODULE_GEOBAN_STATUS]="Disabled"
        _mdata[MODULE_GEOBAN_STATUS_CLASS]="status-inactive"
        _mdata[MODULE_GEOBAN_CLASS]="inactive"
        _mdata[MODULE_GEOBAN_ACTIVITY]="-"
    fi
}

_get_module_activity() {
    local module="$1"
    local action_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/nftban-actions.log"
    local since
    since=$(date -d '24 hours ago' '+%Y-%m-%d' 2>/dev/null || date '+%Y-%m-%d')

    if [[ -f "$action_log" ]]; then
        local count
        count=$(grep "$module" "$action_log" 2>/dev/null | grep -c "^${since}" || true)
        count=${count:-0}
        echo "${count} events"
    else
        echo "0 events"
    fi
}

_get_geoban_countries() {
    local base="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/geoban/main.conf"
    local local_file="${base%.conf}.conf.local"
    # Preserve "-" sentinel: only when neither base nor .local exists
    if [[ ! -f "$base" && ! -f "$local_file" ]]; then
        echo "-"
        return
    fi
    local countries
    countries=$(_read_conf_key "$base" GEOBAN_COUNTRIES)
    # grep -c . emits "0" + exits 1 on empty input; swallow exit, count is already correct
    local count
    count=$(printf '%s' "$countries" | tr ',' '\n' | grep -c . || true)
    [[ -z "$count" ]] && count=0
    echo "${count} countries"
}

# =============================================================================
# FEEDS DATA COLLECTION
# =============================================================================

_count_enabled_feeds() {
    local feeds_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/feeds.conf"
    if [[ -f "$feeds_conf" ]]; then
        grep -cE "^FEED_.*_ENABLED=\"true\"" "$feeds_conf" 2>/dev/null || true
    else
        echo 0
    fi
}

_collect_feeds_info() {
    local -n _fdata="$1"
    local feeds_cache="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/feeds"
    local total_ips=0
    local feeds_html=""

    if [[ -d "$feeds_cache" ]]; then
        for feed_file in "$feeds_cache"/*.txt; do
            [[ -f "$feed_file" ]] || continue
            local feed_name
            feed_name=$(basename "$feed_file" .txt)
            local ip_count
            ip_count=$(wc -l < "$feed_file" 2>/dev/null || echo 0)
            total_ips=$((total_ips + ip_count))

            # Get last update time
            local last_update
            last_update=$(stat -c %Y "$feed_file" 2>/dev/null || echo 0)
            local now
            now=$(date +%s)
            local age_hours=$(( (now - last_update) / 3600 ))

            local status_class="feed-status-current"
            local status_text="Current"
            if [[ $age_hours -gt 24 ]]; then
                status_class="feed-status-stale"
                status_text="Stale"
            fi

            local age_display
            if [[ $age_hours -lt 1 ]]; then
                age_display="< 1h ago"
            else
                age_display="${age_hours}h ago"
            fi

            feeds_html+="<tr>"
            feeds_html+="<td>${feed_name}</td>"
            feeds_html+="<td>${ip_count}</td>"
            feeds_html+="<td>${age_display}</td>"
            feeds_html+="<td class=\"${status_class}\">${status_text}</td>"
            feeds_html+="</tr>"
        done
    fi

    [[ -z "$feeds_html" ]] && feeds_html="<tr><td colspan=\"4\" style=\"text-align:center;color:#64748b;\">No feeds configured</td></tr>"

    _fdata[FEEDS_TOTAL_IPS]="$total_ips"
    _fdata[FEEDS_TABLE_HTML]="$feeds_html"
}

# =============================================================================
# TOP LISTS (IPs, Countries, Sources)
# =============================================================================

nftban_report_top_ips() {
    local limit="${1:-5}"
    local ban_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log"
    local html=""

    if [[ -f "$ban_log" ]]; then
        while IFS='|' read -r count ip; do
            [[ -z "$ip" ]] && continue
            local country
            country=$(_lookup_country "$ip")
            html+="<li><span class=\"ip-code\">${ip}</span> <span class=\"country-flag\">${country}</span> <span class=\"badge\">${count}</span></li>"
        done < <(cut -d'|' -f4 "$ban_log" 2>/dev/null | sort | uniq -c | sort -rn | head -"$limit" | awk '{print $1"|"$2}')
    fi

    [[ -z "$html" ]] && html="<li style=\"color:#64748b;\">No data available</li>"
    echo "$html"
}

nftban_report_top_countries() {
    local limit="${1:-5}"
    local ban_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log"
    local html=""

    if [[ -f "$ban_log" ]]; then
        while IFS='|' read -r count country; do
            [[ -z "$country" || "$country" == "-" ]] && continue
            html+="<li><span>${country}</span> <span class=\"badge\">${count}</span></li>"
        done < <(cut -d'|' -f5 "$ban_log" 2>/dev/null | sort | uniq -c | sort -rn | head -"$limit" | awk '{print $1"|"$2}')
    fi

    [[ -z "$html" ]] && html="<li style=\"color:#64748b;\">No data available</li>"
    echo "$html"
}

nftban_report_top_sources() {
    local limit="${1:-5}"
    local ban_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log"
    local html=""

    if [[ -f "$ban_log" ]]; then
        while IFS='|' read -r count source; do
            [[ -z "$source" ]] && continue
            html+="<li><span>${source}</span> <span class=\"badge\">${count}</span></li>"
        done < <(cut -d'|' -f3 "$ban_log" 2>/dev/null | sort | uniq -c | sort -rn | head -"$limit" | awk '{print $1"|"$2}')
    fi

    [[ -z "$html" ]] && html="<li style=\"color:#64748b;\">No data available</li>"
    echo "$html"
}

_lookup_country() {
    local ip="$1"
    # Try GeoIP lookup if available
    if command -v geoiplookup &>/dev/null; then
        geoiplookup "$ip" 2>/dev/null | grep -oP 'GeoIP Country Edition: \K[A-Z]{2}' || echo "??"
    elif command -v mmdbinspect &>/dev/null && [[ -f "/var/lib/nftban/geoip/GeoLite2-Country.mmdb" ]]; then
        mmdbinspect -db "/var/lib/nftban/geoip/GeoLite2-Country.mmdb" "$ip" 2>/dev/null | jq -r '.[0].Records[0].Record.country.iso_code // "??"' || echo "??"
    else
        echo "??"
    fi
}

# =============================================================================
# RECOMMENDATIONS GENERATOR
# =============================================================================

nftban_report_recommendations() {
    local -n _rdata="$1"
    local recommendations=""

    # Check if feeds are enabled
    if [[ "${_rdata[FEEDS_COUNT]:-0}" -eq 0 ]]; then
        recommendations+="<li>Enable threat feeds for automatic IP blocking: <code>nftban feeds enable</code></li>"
    fi

    # Check if GeoBan is enabled for high-volume countries
    if [[ "${_rdata[MODULE_GEOBAN_STATUS]:-Disabled}" == "Disabled" ]]; then
        recommendations+="<li>Consider enabling GeoBan for countries with frequent attacks</li>"
    fi

    # Check health status
    if [[ "${_rdata[HEALTH_STATUS]:-OK}" != "OK" ]]; then
        recommendations+="<li>System health is degraded - run <code>nftban health</code> for details</li>"
    fi

    # High ban rate warning
    if [[ "${_rdata[BANS_24H]:-0}" -gt 100 ]]; then
        recommendations+="<li>High ban rate detected (${_rdata[BANS_24H]} in 24h) - review security measures</li>"
    fi

    [[ -z "$recommendations" ]] && recommendations="<li>All systems operating normally. No recommendations at this time.</li>"

    echo "$recommendations"
}

# =============================================================================
# TEMPLATE VARIABLE SUBSTITUTION
# =============================================================================

# Replace all template variables in content
# Usage: nftban_report_substitute "template_content"
nftban_report_substitute() {
    local content="$1"

    # Collect all data
    declare -A data
    nftban_report_collect_all data

    # Generate dynamic content
    data[TOP_IPS_HTML]=$(nftban_report_top_ips 5)
    data[TOP_COUNTRIES_HTML]=$(nftban_report_top_countries 5)
    data[TOP_SOURCES_HTML]=$(nftban_report_top_sources 5)
    data[RECOMMENDATIONS_HTML]=$(nftban_report_recommendations data)

    # Substitute all variables
    for key in "${!data[@]}"; do
        content="${content//\{$key\}/${data[$key]}}"
    done

    echo "$content"
}

# =============================================================================
# RBL DATA COLLECTION
# =============================================================================

_collect_rbl_info() {
    local -n _rdata="$1"
    local rbl_enabled="UNKNOWN" _rbl_rc=3

    # Check if RBL is enabled — v1.239: the shared module rule (module_authority.sh: main.conf <
    # main.conf.local < nftban.conf.local, nftban_bool_is_true); was main.conf only, exact "YES".
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    case "$_rbl_rc" in 0) rbl_enabled="YES" ;; 1) rbl_enabled="NO" ;; esac

    if [[ "$rbl_enabled" == "YES" ]]; then
        _rdata[MODULE_RBL_STATUS]="Active"
        _rdata[MODULE_RBL_STATUS_CLASS]="status-active"
        _rdata[MODULE_RBL_CLASS]="active"

        # Get RBL state data
        # v1.240 (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR): state.dat and
        # last_check are written to NFTBAN_RBL_CACHE_DIR (default /var/cache/nftban/rbl,
        # core/nftban_rbl.sh), not to /var/log/nftban/rbl.
        local rbl_dir="${NFTBAN_RBL_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}"
        local state_file="$rbl_dir/state.dat"
        local listed_count=0
        local clean_count=0
        local degraded_count=0
        local watched_count=0

        if [[ -f "$state_file" ]]; then
            listed_count=$(grep -c "=listed|" "$state_file" 2>/dev/null || true)
            listed_count=${listed_count:-0}
            clean_count=$(grep -c "=clean|" "$state_file" 2>/dev/null || true)
            clean_count=${clean_count:-0}
            degraded_count=$(grep -c "=degraded|" "$state_file" 2>/dev/null || true)
            degraded_count=${degraded_count:-0}
        fi

        # Count watchlist entries
        local watchlist_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/watchlist.conf"
        if [[ -f "$watchlist_file" ]]; then
            watched_count=$(grep -v "^#" "$watchlist_file" 2>/dev/null | grep -c '|' || true)
            watched_count=${watched_count:-0}
        fi

        _rdata[RBL_LISTED_COUNT]="$listed_count"
        _rdata[RBL_CLEAN_COUNT]="$clean_count"
        _rdata[RBL_WATCHED_COUNT]="$watched_count"

        # Get last check time
        local last_check_file="$rbl_dir/last_check"
        if [[ -f "$last_check_file" ]]; then
            _rdata[RBL_LAST_CHECK]=$(cat "$last_check_file" 2>/dev/null || echo "Unknown")
        else
            _rdata[RBL_LAST_CHECK]="Never"
        fi

        # Activity summary — RBL is advisory reputation monitoring (observe-only), NOT blocking.
        # v1.240: no recorded result, or only degraded ones, is never reported as clean.
        if [[ $listed_count -gt 0 ]]; then
            _rdata[MODULE_RBL_ACTIVITY]="${listed_count} IP(s) listed on reputation lists (advisory — not blocked)"
        elif [[ $degraded_count -gt 0 ]]; then
            _rdata[MODULE_RBL_ACTIVITY]="${degraded_count} IP(s) not fully verified (degraded), ${clean_count} clean (advisory reputation monitoring)"
        elif [[ ! -f "$last_check_file" || $clean_count -eq 0 ]]; then
            _rdata[MODULE_RBL_ACTIVITY]="Unavailable — no RBL result recorded (advisory reputation monitoring)"
        else
            _rdata[MODULE_RBL_ACTIVITY]="${clean_count} IPs clean (advisory reputation monitoring)"
        fi
    else
        _rdata[MODULE_RBL_STATUS]="Disabled"
        _rdata[MODULE_RBL_STATUS_CLASS]="status-inactive"
        _rdata[MODULE_RBL_CLASS]="inactive"
        _rdata[MODULE_RBL_ACTIVITY]="-"
        _rdata[RBL_LISTED_COUNT]="0"
        _rdata[RBL_CLEAN_COUNT]="0"
        _rdata[RBL_WATCHED_COUNT]="0"
        _rdata[RBL_LAST_CHECK]="N/A"
        # Unresolved enable state is reported as such, never as a measured "Disabled".
        if [[ "$rbl_enabled" == "UNKNOWN" ]]; then
            _rdata[MODULE_RBL_STATUS]="Unknown"
            _rdata[MODULE_RBL_ACTIVITY]="enabled state unknown (rbl config missing or unreadable)"
        fi
    fi
}

# Get RBL table HTML for reports
nftban_report_rbl_table() {
    # v1.240 (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR): the writer's state file.
    local state_file="${NFTBAN_RBL_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}/state.dat"
    local html=""

    if [[ -f "$state_file" ]]; then
        while IFS='=' read -r ip data; do
            [[ -z "$ip" ]] && continue
            [[ "$ip" =~ ^# ]] && continue

            local status timestamp
            status=$(echo "$data" | cut -d'|' -f1)
            timestamp=$(echo "$data" | cut -d'|' -f2)

            local status_class="feed-status-current"
            local status_text="Clean"
            if [[ "$status" == "listed" ]]; then
                status_class="feed-status-error"
                status_text="LISTED"
            elif [[ "$status" != "clean" ]]; then
                # v1.240: a degraded (or unknown) result is not clean.
                status_class="feed-status-error"
                status_text="Not verified"
            fi

            html+="<tr>"
            html+="<td><code>${ip}</code></td>"
            html+="<td class=\"${status_class}\">${status_text}</td>"
            html+="<td>${timestamp:-Unknown}</td>"
            html+="</tr>"
        done < "$state_file"
    fi

    [[ -z "$html" ]] && html="<tr><td colspan=\"3\" style=\"text-align:center;color:#64748b;\">No RBL checks recorded</td></tr>"
    echo "$html"
}

# =============================================================================
# SECURITY POSTURE DATA (low noise, smart limited scope)
# =============================================================================

# Collect security posture data - NOT audit-level, just essential hardening status
# _ssh_effective_directive <directive-lowercase> <main-config-path>
# Returns the EFFECTIVE value of an sshd directive, accounting for
# /etc/ssh/sshd_config.d/*.conf drop-in overrides (v1.150 / 15.5).
#
# Resolution order:
#   1. `sshd -T` — authoritative merged config (only when runnable as root).
#   2. Manual merge of the main file + drop-ins (lexical order; last wins).
# Directive matching is case-insensitive, matching sshd's own behaviour.
# Echoes "yes" when nothing is found, preserving the prior conservative default
# (treat an unspecified PasswordAuthentication/PermitRootLogin as risky).
_ssh_effective_directive() {
    local directive="$1" main_config="$2"
    local value=""

    # 1. Authoritative: sshd -T emits the fully-merged effective config with
    #    lowercased directive names. Only attempt when we can actually run it.
    if [[ "${EUID:-$(id -u)}" -eq 0 ]] && command -v sshd >/dev/null 2>&1; then
        local teff
        teff=$(sshd -T 2>/dev/null | awk -v d="$directive" 'tolower($1)==d {print $2; exit}')
        if [[ -n "$teff" ]]; then
            echo "$teff"
            return 0
        fi
    fi

    # 2. Fallback: scan the main file then the drop-in dir. sshd reads the main
    #    file's Include lines (conventionally sshd_config.d/*.conf) in lexical
    #    order; later occurrences override earlier ones, so the LAST match wins.
    local f match
    for f in "$main_config" /etc/ssh/sshd_config.d/*.conf; do
        [[ -f "$f" ]] || continue
        match=$(grep -iE "^[[:space:]]*${directive}[[:space:]]" "$f" 2>/dev/null | awk '{print $2}' | tail -n1)
        [[ -n "$match" ]] && value="$match"
    done

    if [[ -n "$value" ]]; then
        echo "$value"
    else
        echo "yes"
    fi
}

# -----------------------------------------------------------------------------
# MAC posture detection (v1.158) — AppArmor + SELinux, read-only, non-root-safe.
#
# Reports whether NFTBan's OWN MAC profile/module is loaded and enforcing:
#   - AppArmor profile name : nftband   (install/apparmor/usr.lib.nftban.bin.nftband)
#   - SELinux module  name  : nftban    (semodule -i nftban.pp; lists as "nftban")
#
# Distro-aware: it does NOT WARN about a MAC system the host does not run
# (no AppArmor WARN on SELinux/RPM hosts; no SELinux WARN on Debian/Ubuntu).
#
# Echoes one pipe-delimited line, then sub-results:
#   SYSTEM|VERDICT|MODE|SUMMARY|DETAIL
# where
#   SYSTEM  = apparmor | selinux | none
#   VERDICT = PASS | WARN | INFO
#   MODE    = enforcing | complain | permissive | disabled | n/a | unknown
#   SUMMARY = short compact phrase (e.g. "AppArmor enforcing")
#   DETAIL  = longer human sentence for the detailed view / remediation
#
# All command lookups are guarded; missing tooling degrades to INFO, never WARN,
# never crash, no noisy stderr.
# -----------------------------------------------------------------------------
_nftban_mac_posture() {
    # Run with relaxed errexit/pipefail: this function intentionally probes
    # commands that may be absent and runs greps that legitimately find no match.
    # A non-zero from any of those must NOT abort the function before it echoes
    # its result line. Callers guard the call too (`... || fallback`), but make
    # the function self-contained so it is safe under any caller's `set -e`.
    local _saved_opts
    _saved_opts=$(set +o)
    set +eo pipefail

    local aa_profile="nftband"      # AppArmor profile name (the daemon)
    local se_module="nftban"        # SELinux module name
    local _result=""

    # Single exit point: restore the caller's shell options, emit, return.
    _mac_emit() { _result="$1"; }

    # --- AppArmor -------------------------------------------------------------
    # Prefer aa-status; fall back to the securityfs profiles list if readable.
    local aa_present="no" aa_enabled="no" aa_profile_state=""
    if command -v aa-status >/dev/null 2>&1; then
        aa_present="yes"
        local aa_out
        # aa-status exits non-zero when AppArmor is not enabled; tolerate it.
        aa_out=$(aa-status 2>/dev/null) || true
        if [[ -n "$aa_out" ]]; then
            aa_enabled="yes"
            # Look for the nftband profile and its mode. aa-status prints e.g.
            # "   /usr/lib/nftban/bin/nftband (enforce)" or "(complain)".
            local aa_line
            aa_line=$(printf '%s\n' "$aa_out" | grep -E "(^|[/ ])${aa_profile}( |\()|/nftband( |\()" 2>/dev/null | head -n1)
            if [[ -n "$aa_line" ]]; then
                if printf '%s' "$aa_line" | grep -i >/dev/null 'enforce'; then
                    aa_profile_state="enforce"
                elif printf '%s' "$aa_line" | grep -i >/dev/null 'complain'; then
                    aa_profile_state="complain"
                else
                    aa_profile_state="loaded"
                fi
            fi
        fi
    elif [[ -r "${NFTBAN_AA_PROFILES_FILE:-/sys/kernel/security/apparmor/profiles}" ]]; then
        aa_present="yes"
        aa_enabled="yes"
        local aa_line
        aa_line=$(grep -E "(^|/)${aa_profile} " "${NFTBAN_AA_PROFILES_FILE:-/sys/kernel/security/apparmor/profiles}" 2>/dev/null | head -n1)
        if [[ -n "$aa_line" ]]; then
            # Format: "<profile name> (enforce)" / "(complain)"
            if printf '%s' "$aa_line" | grep -i >/dev/null 'enforce'; then
                aa_profile_state="enforce"
            elif printf '%s' "$aa_line" | grep -i >/dev/null 'complain'; then
                aa_profile_state="complain"
            else
                aa_profile_state="loaded"
            fi
        fi
    fi

    if [[ "$aa_enabled" == "yes" ]]; then
        case "$aa_profile_state" in
            enforce)
                _mac_emit "apparmor|PASS|enforcing|AppArmor enforcing|AppArmor profile '${aa_profile}' is loaded and enforcing." ;;
            complain)
                _mac_emit "apparmor|WARN|complain|AppArmor complain-only|AppArmor profile '${aa_profile}' is loaded in complain mode (it only logs). This is the shipped state. Leave it so: enforce mode is not tested, and new bans can fail." ;;
            loaded)
                _mac_emit "apparmor|PASS|enforcing|AppArmor loaded|AppArmor profile '${aa_profile}' is loaded." ;;
            *)
                _mac_emit "apparmor|WARN|unknown|AppArmor profile missing|AppArmor is enabled but the NFTBan profile '${aa_profile}' is not loaded. Load with: apparmor_parser -r /etc/apparmor.d/usr.lib.nftban.bin.nftband" ;;
        esac
    fi

    # --- SELinux --------------------------------------------------------------
    # Prefer getenforce; sestatus is a secondary signal. Module via semodule -l.
    # Skipped when AppArmor already produced a verdict (a host runs one primary
    # MAC system; AppArmor-on-Debian/Ubuntu takes precedence here).
    local se_mode="" se_present="no"
    if [[ -z "$_result" ]]; then
        if command -v getenforce >/dev/null 2>&1; then
            se_present="yes"
            se_mode=$(getenforce 2>/dev/null | tr '[:upper:]' '[:lower:]') || se_mode=""
        elif command -v sestatus >/dev/null 2>&1; then
            se_present="yes"
            # "Current mode:                   enforcing"
            se_mode=$(sestatus 2>/dev/null | awk -F: '/Current mode/{gsub(/^[ \t]+/,"",$2); print tolower($2); exit}') || se_mode=""
        fi
    fi

    if [[ -z "$_result" && "$se_present" == "yes" && -n "$se_mode" && "$se_mode" != "disabled" ]]; then
        # SELinux is active (enforcing or permissive). Is the NFTBan module loaded?
        local se_module_loaded="no"
        if command -v semodule >/dev/null 2>&1; then
            if semodule -l 2>/dev/null | grep -qiE "(^|[[:space:]])${se_module}([[:space:]]|$)"; then
                se_module_loaded="yes"
            fi
        else
            se_module_loaded="unknown"
        fi

        if [[ "$se_mode" == "enforcing" ]]; then
            if [[ "$se_module_loaded" == "yes" ]]; then
                _mac_emit "selinux|PASS|enforcing|SELinux enforcing|SELinux is Enforcing and the NFTBan module '${se_module}' is loaded."
            elif [[ "$se_module_loaded" == "unknown" ]]; then
                _mac_emit "selinux|INFO|enforcing|SELinux enforcing|SELinux is Enforcing; cannot confirm the NFTBan module (semodule unavailable)."
            else
                _mac_emit "selinux|WARN|enforcing|SELinux module missing|SELinux is Enforcing but the NFTBan module '${se_module}' is not loaded. Load with: semodule -i /usr/share/nftban/selinux/nftban.pp"
            fi
        else
            # permissive (active but not enforcing)
            if [[ "$se_module_loaded" == "yes" ]]; then
                _mac_emit "selinux|WARN|permissive|SELinux permissive|SELinux is Permissive (not enforcing); the NFTBan module '${se_module}' is loaded but not enforced. Set Enforcing for confinement."
            else
                _mac_emit "selinux|WARN|permissive|SELinux permissive|SELinux is Permissive and the NFTBan module '${se_module}' is not loaded."
            fi
        fi
    fi

    # --- Neither MAC system active -------------------------------------------
    # Distinguish "tooling present but disabled" from "no MAC system at all".
    if [[ -z "$_result" ]]; then
        if [[ "$aa_present" == "yes" || "$se_present" == "yes" ]]; then
            _mac_emit "none|INFO|disabled|MAC not enabled|A MAC system is present but not enabled (AppArmor/SELinux disabled). Not applicable."
        else
            _mac_emit "none|INFO|n/a|MAC not applicable|No AppArmor/SELinux tooling detected on this host. Not applicable."
        fi
    fi

    unset -f _mac_emit
    # Restore the caller's original shell options before returning.
    eval "$_saved_opts" 2>/dev/null || true
    printf '%s\n' "$_result"
    return 0
}

# Time synchronization posture (v1.239, owner 2026-11-30 "add ntp to checks").
# Read-only: never starts/restarts a service, never changes the clock. Every
# external call is bounded by `timeout 2s`.
# Output: one line "sync|service|unit|ntp|offset"
#   sync    yes | no | unknown  (timedatectl NTPSynchronized; unknown = no
#           timedatectl, timeout, non-systemd, unparseable answer)
#   service chrony | timesyncd | ntpd | ntpsec | none | unknown
#           (first ACTIVE unit; none = systemctl answered and no unit active;
#           unknown = systemctl not available)
#   unit    the systemd unit that answered active (for the next-step hint)
#   ntp     yes | no | unknown  (timedatectl NTP = sync enabled)
#   offset  seconds (signed, + = fast) from `chronyc tracking` "System time"
#           when chrony is the active service; empty when not measured
_nftban_time_posture() {
    local sync="unknown" service="unknown" unit="" ntp="unknown" offset="" v
    if command -v timedatectl >/dev/null 2>&1; then
        v=$(timeout 2s timedatectl show -p NTPSynchronized --value 2>/dev/null) || v=""
        case "$v" in yes) sync="yes" ;; no) sync="no" ;; esac
        v=$(timeout 2s timedatectl show -p NTP --value 2>/dev/null) || v=""
        case "$v" in yes) ntp="yes" ;; no) ntp="no" ;; esac
    fi
    if command -v systemctl >/dev/null 2>&1; then
        service="none"
        local pair
        for pair in chronyd:chrony chrony:chrony systemd-timesyncd:timesyncd ntpd:ntpd ntpsec:ntpsec ntp:ntpd; do
            if timeout 2s systemctl is-active --quiet "${pair%%:*}" 2>/dev/null; then
                unit="${pair%%:*}"
                service="${pair##*:}"
                break
            fi
        done
    fi
    if [[ "$service" == "chrony" ]] && command -v chronyc >/dev/null 2>&1; then
        local out="" line num dir _rest
        out=$(timeout 2s chronyc tracking 2>/dev/null) || out=""
        # "System time     : 0.000012345 seconds slow of NTP time"
        while IFS= read -r line; do
            [[ "$line" == "System time"* ]] || continue
            # " 0.000012345 seconds slow of NTP time" is space-separated; the CLI runs with IFS=$'\n\t'.
            IFS=$' \t\n' read -r num _rest dir _rest <<<"${line#*:}"
            if [[ "$num" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
                case "$dir" in
                    fast) offset="+${num}" ;;
                    slow) offset="-${num}" ;;
                esac
            fi
            break
        done <<<"$out"
    fi
    printf '%s|%s|%s|%s|%s\n' "$sync" "$service" "$unit" "$ntp" "$offset"
}

# Next-step command for an unsynchronized clock: one command, no sudo.
_nftban_time_hint() {
    if [[ -n "${1:-}" ]]; then
        printf 'systemctl status %s\n' "$1"
    else
        printf 'timedatectl status\n'
    fi
}

_collect_posture_info() {
    local -n _pdata="$1"
    local issues=0
    local warnings=0
    local posture_details=""

    # 1. SSH hardening basics (most impactful)
    # v1.150 (15.5): resolve the EFFECTIVE sshd posture, not just the main file.
    # Modern sshd splits config across /etc/ssh/sshd_config.d/*.conf drop-ins,
    # which can override the main file. Prefer `sshd -T` (the authoritative
    # effective config) when available; otherwise fall back to scanning the main
    # file plus the drop-in directory (last matching value wins, mirroring how
    # sshd merges Include'd files in lexical order).
    local ssh_config="/etc/ssh/sshd_config"
    if [[ -f "$ssh_config" ]]; then
        local pass_auth root_login
        pass_auth=$(_ssh_effective_directive "passwordauthentication" "$ssh_config")
        root_login=$(_ssh_effective_directive "permitrootlogin" "$ssh_config")

        # PasswordAuthentication (should be "no" for key-only)
        if [[ "$pass_auth" == "yes" ]]; then
            # v1.19.20 FIX
            ((warnings++)) || true
            posture_details+="SSH: PasswordAuth=yes; "
        fi

        # PermitRootLogin (should be "no" or "prohibit-password")
        if [[ "$root_login" == "yes" ]]; then
            # v1.19.20 FIX
            ((warnings++)) || true
            posture_details+="SSH: RootLogin=yes; "
        fi
    fi

    # 2. Sudoers NOPASSWD check (only flag if risky patterns)
    local sudoers_dir="/etc/sudoers.d"
    if [[ -d "$sudoers_dir" ]]; then
        # Count files with ALL NOPASSWD (excluding nftban-specific)
        local risky_nopasswd=0
        for sfile in "$sudoers_dir"/*; do
            [[ -f "$sfile" ]] || continue
            [[ "${sfile##*/}" == "nftban" ]] && continue  # Skip NFTBan's own
            if grep -qE "NOPASSWD:\s*ALL" "$sfile" 2>/dev/null; then
                # v1.19.20 FIX
                ((risky_nopasswd++)) || true
            fi
        done
        if [[ $risky_nopasswd -gt 0 ]]; then
            # v1.19.20 FIX
            ((warnings++)) || true
            posture_details+="Sudo: ${risky_nopasswd} ALL NOPASSWD file(s); "
        fi
    fi

    # 3. NFTBan systemd hardening (NoNewPrivileges)
    # Deduplicate across unit dirs — same basename may exist in /etc and /lib
    local systemd_hardened=0
    local systemd_total=0
    local -a _unit_files=()
    declare -A _seen_units
    for unit_dir in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
        [[ -d "$unit_dir" ]] || continue
        for svc in "$unit_dir"/nftban*.service; do
            [[ -f "$svc" ]] || continue
            local _unit_name="${svc##*/}"
            # Skip duplicates (same unit in multiple dirs)
            [[ -n "${_seen_units[$_unit_name]:-}" ]] && continue
            _seen_units[$_unit_name]=1
            # Skip template units (e.g. nftban-alert@.service)
            [[ "$_unit_name" == *@.service ]] && continue
            ((systemd_total++)) || true
            _unit_files+=("$svc")
        done
    done
    unset _seen_units
    # systemd accepts both "true" and "yes" for boolean directives. One grep names the files that match.
    if [[ $systemd_total -gt 0 ]]; then
        while IFS= read -r svc; do
            ((systemd_hardened++)) || true
        done < <(grep -lE "^NoNewPrivileges\s*=\s*(true|yes)" "${_unit_files[@]}" 2>/dev/null || true)
    fi
    if [[ $systemd_total -gt 0 && $systemd_hardened -lt $systemd_total ]]; then
        ((warnings++)) || true
        posture_details+="Systemd: ${systemd_hardened}/${systemd_total} hardened; "
    fi

    # 4. Config file integrity (basic check - config modified since install?)
    local conf_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local integrity_file="${conf_dir}/.config_checksums"
    if [[ -f "$integrity_file" ]]; then
        # Check if any core configs have changed (drift detection)
        local drift_count=0
        while IFS=' ' read -r stored_hash fpath; do
            [[ -z "$fpath" ]] && continue
            [[ -f "$fpath" ]] || continue
            local current_hash
            current_hash=$(sha256sum "$fpath" 2>/dev/null | cut -d' ' -f1 || echo "")
            if [[ -n "$current_hash" && "$current_hash" != "$stored_hash" ]]; then
                # v1.19.20 FIX
                ((drift_count++)) || true
            fi
        done < "$integrity_file"
        if [[ $drift_count -gt 0 ]]; then
            # v1.19.20 FIX
            ((warnings++)) || true
            posture_details+="Config: ${drift_count} file(s) modified; "
        fi
    fi

    # 5. MAC posture (v1.158) — AppArmor / SELinux for NFTBan's own profile.
    # Read-only, non-root-graceful, distro-aware (no WARN on a host that does not
    # run that MAC system). Only an actual WARN contributes to the advisory count
    # and the compact details; PASS/INFO are recorded for callers but stay quiet
    # in the compact line so a healthy/N-A host shows no MAC noise.
    local mac_line mac_system mac_verdict mac_mode mac_summary mac_detail
    mac_line=$(_nftban_mac_posture 2>/dev/null) || mac_line="none|INFO|n/a|MAC not applicable|"
    IFS='|' read -r mac_system mac_verdict mac_mode mac_summary mac_detail <<<"$mac_line"
    _pdata[POSTURE_MAC_SYSTEM]="${mac_system:-none}"
    _pdata[POSTURE_MAC_VERDICT]="${mac_verdict:-INFO}"
    _pdata[POSTURE_MAC_MODE]="${mac_mode:-n/a}"
    _pdata[POSTURE_MAC_SUMMARY]="${mac_summary:-}"
    _pdata[POSTURE_MAC_DETAIL]="${mac_detail:-}"
    if [[ "$mac_verdict" == "WARN" ]]; then
        ((warnings++)) || true
        posture_details+="MAC: ${mac_summary}; "
    fi

    # 6. Time synchronization (v1.239). synchronized=no is an advisory;
    # unreadable is UNKNOWN (never OK, never counted as an advisory).
    local t_line t_sync t_service t_unit t_ntp t_offset
    t_line=$(_nftban_time_posture 2>/dev/null) || t_line="unknown|unknown|||"
    IFS='|' read -r t_sync t_service t_unit t_ntp t_offset <<<"$t_line"
    _pdata[POSTURE_TIME_SYNC]="${t_sync:-unknown}"
    _pdata[POSTURE_TIME_SERVICE]="${t_service:-unknown}"
    _pdata[POSTURE_TIME_NTP]="${t_ntp:-unknown}"
    [[ -n "${t_offset:-}" ]] && _pdata[POSTURE_TIME_OFFSET_SEC]="$t_offset"
    case "${t_sync:-unknown}" in
        yes)
            if [[ "$t_service" == "none" || "$t_service" == "unknown" ]]; then
                _pdata[POSTURE_TIME_SUMMARY]="Time: synchronized"
            else
                _pdata[POSTURE_TIME_SUMMARY]="Time: synchronized (${t_service})"
            fi
            ;;
        no)
            _pdata[POSTURE_TIME_SUMMARY]="Time: NOT synchronized (service: ${t_service})"
            _pdata[POSTURE_TIME_HINT]="$(_nftban_time_hint "${t_unit:-}")"
            ((warnings++)) || true
            posture_details+="${_pdata[POSTURE_TIME_SUMMARY]}; "
            ;;
        *)
            _pdata[POSTURE_TIME_SUMMARY]="Time: UNKNOWN (sync state not readable)"
            ;;
    esac

    # Determine overall posture status
    local posture_status="PROTECTED"
    local posture_class="ok"
    if [[ $warnings -gt 0 ]]; then
        posture_status="${warnings} advisory"
        posture_class="degraded"
    fi
    if [[ $issues -gt 0 ]]; then
        posture_status="${issues} issue(s)"
        posture_class="critical"
    fi

    # Set output variables
    _pdata[POSTURE_STATUS]="$posture_status"
    _pdata[POSTURE_STATUS_CLASS]="$posture_class"
    _pdata[POSTURE_WARNINGS]="$warnings"
    _pdata[POSTURE_ISSUES]="$issues"
    _pdata[POSTURE_DETAILS]="${posture_details%%; }"  # Remove trailing separator
}

# Get posture one-liner for status command
nftban_posture_oneline() {
    declare -A posture_data
    _collect_posture_info posture_data
    echo "${posture_data[POSTURE_STATUS]}"
}

# =============================================================================
# SYSTEM RESOURCES DATA (from shared checks)
# =============================================================================

_collect_system_resources() {
    # shellcheck disable=SC2178  # nameref is intentional
    local -n _rdata="$1"

    # Load shared checks library if needed
    local checks_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_checks.sh"
    if ! declare -f nftban_check_system_resources &>/dev/null; then
        if [[ -f "$checks_lib" ]]; then
            # shellcheck source=/dev/null
            source "$checks_lib" 2>/dev/null || true
        fi
    fi

    # Get system resources
    if declare -f nftban_check_system_resources &>/dev/null; then
        local resources_json
        resources_json=$(nftban_check_system_resources 2>/dev/null)
        if command -v jq &>/dev/null && [[ -n "$resources_json" ]]; then
            local data
            data=$(echo "$resources_json" | jq -r '.data // {}')
            _rdata[LOAD_1M]=$(echo "$data" | jq -r '.load["1m"] // 0')
            _rdata[LOAD_5M]=$(echo "$data" | jq -r '.load["5m"] // 0')
            _rdata[LOAD_15M]=$(echo "$data" | jq -r '.load["15m"] // 0')
            _rdata[CPU_COUNT]=$(echo "$data" | jq -r '.load.cpus // 1')
            _rdata[MEM_USED_PERCENT]=$(echo "$data" | jq -r '.memory.used_percent // 0')
            _rdata[MEM_TOTAL_MB]=$(echo "$data" | jq -r '.memory.total_mb // 0')
            _rdata[DISK_PATH]=$(echo "$data" | jq -r '.disk.path // "/var/log"')
            _rdata[DISK_USED_PERCENT]=$(echo "$data" | jq -r '.disk.used_percent // 0')
            _rdata[RESOURCES_STATUS]=$(echo "$data" | jq -r '.status // "unknown"')
        fi
    else
        # Fallback: get basic info directly
        if [[ -r /proc/loadavg ]]; then
            # shellcheck disable=SC2313  # array indices are string keys
            read -r "_rdata[LOAD_1M]" "_rdata[LOAD_5M]" "_rdata[LOAD_15M]" _ < /proc/loadavg
        fi
        _rdata[CPU_COUNT]=$(nproc 2>/dev/null || echo 1)
        _rdata[RESOURCES_STATUS]="unknown"
    fi
}

# =============================================================================
# SURICATA STATUS DATA (from shared checks)
# =============================================================================

_collect_suricata_status() {
    local -n _sdata="$1"

    # Load shared checks library if needed
    local checks_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_checks.sh"
    if ! declare -f nftban_check_suricata_status &>/dev/null; then
        if [[ -f "$checks_lib" ]]; then
            # shellcheck source=/dev/null
            source "$checks_lib" 2>/dev/null || true
        fi
    fi

    # Default values
    _sdata[SURICATA_INSTALLED]="false"
    _sdata[SURICATA_ACTIVE]="false"
    _sdata[SURICATA_EVE_FRESH]="false"
    _sdata[SURICATA_RULES]="0"
    _sdata[SURICATA_STATUS]="not_installed"
    _sdata[SURICATA_STATUS_CLASS]="inactive"

    # Get Suricata status
    if declare -f nftban_check_suricata_status &>/dev/null; then
        local suricata_json
        suricata_json=$(nftban_check_suricata_status 2>/dev/null)
        if command -v jq &>/dev/null && [[ -n "$suricata_json" ]]; then
            local data
            data=$(echo "$suricata_json" | jq -r '.data // {}')
            _sdata[SURICATA_INSTALLED]=$(echo "$data" | jq -r '.installed // false')
            _sdata[SURICATA_ACTIVE]=$(echo "$data" | jq -r '.service_active // false')
            _sdata[SURICATA_EVE_FRESH]=$(echo "$data" | jq -r '.eve_fresh // false')
            _sdata[SURICATA_RULES]=$(echo "$data" | jq -r '.rules_loaded // 0')
            _sdata[SURICATA_STATUS]=$(echo "$data" | jq -r '.status // "unknown"')

            # Set status class
            case "${_sdata[SURICATA_STATUS]}" in
                active|ok) _sdata[SURICATA_STATUS_CLASS]="active" ;;
                degraded|stale_eve) _sdata[SURICATA_STATUS_CLASS]="warning" ;;
                not_installed|stopped|inactive) _sdata[SURICATA_STATUS_CLASS]="inactive" ;;
                *) _sdata[SURICATA_STATUS_CLASS]="unknown" ;;
            esac
        fi
    fi
}

# =============================================================================
# DNS STATUS DATA (from shared checks)
# =============================================================================

_collect_dns_status() {
    local -n _ddata="$1"

    # Load shared checks library if needed
    local checks_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_checks.sh"
    if ! declare -f nftban_check_dns &>/dev/null; then
        if [[ -f "$checks_lib" ]]; then
            # shellcheck source=/dev/null
            source "$checks_lib" 2>/dev/null || true
        fi
    fi

    # Default values
    _ddata[DNS_WORKING]="false"
    _ddata[DNS_RESOLVER]="unknown"
    _ddata[DNS_LATENCY]="0"
    _ddata[DNS_STATUS]="unknown"

    # Get DNS status
    if declare -f nftban_check_dns &>/dev/null; then
        local dns_json
        dns_json=$(nftban_check_dns 2>/dev/null)
        if command -v jq &>/dev/null && [[ -n "$dns_json" ]]; then
            local data
            data=$(echo "$dns_json" | jq -r '.data // {}')
            _ddata[DNS_WORKING]=$(echo "$data" | jq -r '.working // false')
            _ddata[DNS_RESOLVER]=$(echo "$data" | jq -r '.resolver // "unknown"')
            _ddata[DNS_LATENCY]=$(echo "$data" | jq -r '.latency_ms // 0')
            _ddata[DNS_STATUS]=$(echo "$data" | jq -r '.status // "unknown"')
        fi
    fi
}

# =============================================================================
# EXPORT FUNCTIONS
# =============================================================================
export -f nftban_report_collect_all
export -f nftban_report_top_ips
export -f nftban_report_top_countries
export -f nftban_report_top_sources
export -f nftban_report_recommendations
export -f nftban_report_substitute
export -f nftban_report_rbl_table
export -f nftban_posture_oneline

# =============================================================================
# END OF MODULE
# =============================================================================
