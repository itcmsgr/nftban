#!/usr/bin/env bash
# =============================================================================
# NFTBan - Statistics CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI interface for statistics and metrics
#
# meta:name="cmd_stats"
# meta:type="cli"
# meta:header="Statistics CLI Handler"
# meta:version="1.43.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for statistics and metrics collection and display"
# meta:inventory.files=""
# meta:inventory.binaries="nft,curl,jq"
# meta:inventory.env_vars="NFTBAN_API_URL"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network="localhost:8080"
# meta:inventory.privileges="none"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# =============================================================================

# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_STATS_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_STATS_LOADED=1

# =============================================================================
# LOAD DEPENDENCIES
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

# Load JSON helper for --json support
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
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# Load stats core module
if ! declare -f nftban_stats_generate_dashboard >/dev/null 2>&1; then
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_stats.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_stats.sh" || {
            echo "ERROR: Failed to load stats core module" >&2
            return 1
        }
    else
        echo "ERROR: Stats module not found: ${NFTBAN_LIB_DIR}/core/nftban_stats.sh" >&2
        return 1
    fi
fi

# Load path security module
if ! declare -f nftban_path_get_safe_output >/dev/null 2>&1; then
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_path_security.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_path_security.sh" || {
            echo "ERROR: Failed to load path security module" >&2
            return 1
        }
    fi
fi

# =============================================================================
# STATS DATA SOURCE — nft/CLI path (v1.150 HLT-02-shell)
# =============================================================================
# v1.150 HLT-02-shell: the former API-first short-circuit (a GET to
# /api/v1/basic-stats) was dead — that endpoint is unregistered in the daemon
# mux, so the request always 404'd and silently fell back to the nft/CLI path.
# The dead fast-path (nftban_stats_get_basic_from_api +
# nftban_stats_get_counts_optimized) is removed; stats now always reads counts
# from nft_schema.sh (the single source of truth) via the CLI path below.
# =============================================================================

# =============================================================================
# SUBCOMMAND: BRIEF (v1.37.1)
# =============================================================================

# v1.238 (BUG-STATS-JSON-TEMPORARY-COUNTS-PERMANENT): "<ipv4> <ipv6> <total>" temporary bans = elements
# WITH a timeout in the blacklist and manual sets of each family — the quantity Prometheus publishes as
# nftban_blacklist_temp. Unknown -> null (never 0).
_nftban_stats_temporary_counts() {
    local v4=UNKNOWN v6=UNKNOWN t=null
    if declare -f nftban_nft_count_set_with_timeout >/dev/null 2>&1 && declare -f nftban_count_sum >/dev/null 2>&1; then
        v4=$(nftban_count_sum \
            "$(nftban_nft_count_set_with_timeout ip nftban blacklist_ipv4 2>/dev/null || echo UNKNOWN)" \
            "$(nftban_nft_count_set_with_timeout ip nftban blacklist_manual_ipv4 2>/dev/null || echo UNKNOWN)")
        v6=$(nftban_count_sum \
            "$(nftban_nft_count_set_with_timeout ip6 nftban blacklist_ipv6 2>/dev/null || echo UNKNOWN)" \
            "$(nftban_nft_count_set_with_timeout ip6 nftban blacklist_manual_ipv6 2>/dev/null || echo UNKNOWN)")
    fi
    if [[ "$v4" =~ ^[0-9]+$ && "$v6" =~ ^[0-9]+$ ]]; then t=$((v4 + v6)); fi
    [[ "$v4" =~ ^[0-9]+$ ]] || v4=null
    [[ "$v6" =~ ^[0-9]+$ ]] || v6=null
    echo "$v4 $v6 $t"
}

# _nftban_stats_json_sum COUNT...: the sum as a JSON value; null when one of the counts is not known.
_nftban_stats_json_sum() {
    local t=0 v
    for v in "$@"; do
        [[ "$v" =~ ^[0-9]+$ ]] || { echo null; return 0; }
        t=$((t + v))
    done
    echo "$t"
}

nftban_stats_cmd_comms() {
    # A2b: central-comms counters from A2a-produced mail.prom (read-only; no new source).
    local prom="${NFTBAN_MAIL_METRICS_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/metrics/mail.prom}"
    echo "Communication (central-comms) counters:"

    # New-user remediation UX: always show recipient/transport state so the no-metrics path is
    # not a dead end. Resolve via the central authority (no recipient VALUE is printed). Each
    # resolution runs in an ISOLATED subshell so sourcing the mail lib (which enables
    # `set -Eeuo pipefail`) cannot contaminate this function's shell or leak a non-zero exit.
    local _mail_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh"
    local _recipient _transport
    _recipient=$(
        set +e +o pipefail
        declare -F nftban_mail_resolve_recipient >/dev/null 2>&1 || \
            { [[ -r "$_mail_lib" ]] && { # shellcheck source=/dev/null
                source "$_mail_lib" >/dev/null 2>&1; }; }
        set +e +o pipefail
        declare -F nftban_mail_resolve_recipient >/dev/null 2>&1 && nftban_mail_resolve_recipient "" 2>/dev/null || true
    )
    _transport=$(
        set +e +o pipefail
        declare -F nftban_mail_detect_mta >/dev/null 2>&1 || \
            { [[ -r "$_mail_lib" ]] && { # shellcheck source=/dev/null
                source "$_mail_lib" >/dev/null 2>&1; }; }
        set +e +o pipefail
        declare -F nftban_mail_detect_mta >/dev/null 2>&1 && nftban_mail_detect_mta --passive 2>/dev/null || true
    )
    [[ -z "$_transport" ]] && _transport="none"
    if [[ -n "$_recipient" ]]; then
        echo "  Recipient: configured"
    else
        echo "  Recipient: not configured"
        echo "  Fix:       nftban mail setup <your-email>"
        echo "  Verify:    nftban mail test   then   nftban health"
    fi
    echo "  Transport: ${_transport}"

    if [[ ! -f "$prom" ]]; then
        echo "  (no delivery metrics yet — ${prom} not found; counters appear after the first send attempt)"
        return 0
    fi
    local m
    for m in nftban_mail_send_success_total nftban_mail_send_failures_total \
             nftban_mail_spool_depth nftban_mail_spool_oldest_age_seconds \
             nftban_mail_last_failure_timestamp nftban_mail_transport_selected; do
        grep -E "^${m}([{ ])" "$prom" 2>/dev/null | sed 's/^/  /' || true
    done
    return 0
}

nftban_stats_cmd_brief() {
    # v1.37.1: One-line stats output for scripts/monitoring
    # Output: "75 banned | 9 whitelisted | 40 dropped | 1463 bans today"
    local banned=0 whitelisted=0 dropped=0 bans_today=0

    # Use nftban_nft_count_all_sets (same source as full dashboard)
    if declare -f nftban_nft_count_all_sets >/dev/null 2>&1; then
        local json
        json=$(nftban_nft_count_all_sets 2>/dev/null || echo '{}')
        # v1.150 13.1-shell: include blacklist_manual (manual + auto-detect
        # bans, disjoint hash set) so the headline matches `nftban status`.
        # ⛔ `// 0` IS LAUNDERING ON A COUNT FIELD. nftban_count_json emits null for
        # "could not read the kernel"; `// 0` turns that into "measured zero" — the
        # ORIGINAL P1S-C defect one layer downstream. jq treats only null/false as
        # falsy, so a REAL 0 still survives `// "UNKNOWN"`, while an unknown stays
        # distinguishable. Only fields that come FROM counts_json are converted here: load,
        # memory, disk and latency come from other producers and are NOT unknown-capable.
        # UNKNOWN IS ABSORBING IN AN AGGREGATE. `("UNKNOWN") + 3` is a jq type
        # error, and `// 0` on either operand would fabricate a total that omits
        # an unreadable component — a fabricated total, not a partial one. Branch
        # on type: any non-number makes the whole sum UNKNOWN. A real 0 + 0 is 0.
        banned=$(echo "$json" | jq -r 'if (.blacklist.total|type)!="number" or (.blacklist_manual.total|type)!="number" then "UNKNOWN" else (.blacklist.total + .blacklist_manual.total) end' 2>/dev/null || echo UNKNOWN)
        whitelisted=$(echo "$json" | jq -r '.whitelist.total // "UNKNOWN"' 2>/dev/null || echo UNKNOWN)
    else
        # Fallback: count from cache or nft directly
        local cache_file="/var/cache/nftban/set_counts.json"
        if [[ -f "$cache_file" ]]; then
            banned=$(jq -r '.total_banned // 0' "$cache_file" 2>/dev/null || echo 0)
            whitelisted=$(jq -r '.total_whitelisted // 0' "$cache_file" 2>/dev/null || echo 0)
        fi
    fi

    # Dropped packets from counters
    # v1.87.2: Use global JSON `nft -j list counters` + jq filter.
    # The filtered form `nft list counters table <family> <table>` is broken on v1.0.x-v1.1.x.
    # Only sum drop/block counters — not accepts, loopbacks, or anchors.
    dropped=$(nft -j list counters 2>/dev/null | jq '[.nftables[] | select(.counter) | select(.counter.table == "nftban") | select(.counter.name | test("_drop$|_exceeded$")) | .counter.packets] | add // 0' 2>/dev/null || echo 0)

    # Today's bans from log
    local today
    today=$(date +%Y-%m-%d)
    # v1.150 LOG-03: the real writer is bans.log (plural); the singular
    # ban.log default never matched, so "bans today" was always 0 when
    # NFTBAN_BAN_LOG was unset.
    local ban_log="${NFTBAN_BAN_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log}"
    if [[ -f "$ban_log" ]]; then
        bans_today=$(grep -c "$today" "$ban_log" 2>/dev/null || true)
        bans_today=${bans_today:-0}
    fi

    echo "${banned} banned | ${whitelisted} whitelisted | ${dropped} dropped | ${bans_today} bans today"
}

# =============================================================================
# MAIN CLI HANDLER
# =============================================================================

nftban_cmd_stats() {
    # Main stats command handler
    # Usage: nftban stats [subcommand] [options]

    local subcommand="${1:-dashboard}"

    # If no args or help requested, show dashboard
    case "$subcommand" in
        help|-h|--help)
            nftban_stats_cmd_help
            return 0
            ;;
        --brief|-b)
            nftban_stats_cmd_brief
            return $?
            ;;
        comms)
            nftban_stats_cmd_comms
            return $?
            ;;
        dashboard|summary|"")
            shift || true
            nftban_stats_cmd_dashboard "$@"
            ;;
        top)
            shift
            nftban_stats_cmd_top "$@"
            ;;
        ip)
            shift
            nftban_stats_cmd_ip "$@"
            ;;
        recent)
            shift
            nftban_stats_cmd_recent "$@"
            ;;
        monitor)
            shift || true
            nftban_stats_cmd_monitor "$@"
            ;;
        export)
            shift
            nftban_stats_cmd_export "$@"
            ;;
        snapshot)
            shift || true
            nftban_stats_cmd_snapshot "$@"
            ;;
        cleanup)
            shift || true
            nftban_stats_cmd_cleanup "$@"
            ;;
        clear-cache)
            shift || true
            nftban_stats_clear_cache
            ;;
        check-alerts)
            shift || true
            nftban_stats_cmd_check_alerts "$@"
            ;;
        trend)
            shift || true
            nftban_stats_cmd_trend "$@"
            ;;
        attackers)
            # v1.43.0 UX-3: Alias for 'stats top ips'
            shift
            nftban_stats_cmd_top "ips" "$@"
            ;;
        --today)
            # Show stats for today only
            local today_start
            today_start=$(date +%Y-%m-%d)
            shift
            nftban_stats_cmd_dashboard --since "$today_start" "$@"
            ;;
        --week)
            # Show stats for last 7 days
            local week_start
            week_start=$(date -d "7 days ago" +%Y-%m-%d)
            shift
            nftban_stats_cmd_dashboard --since "$week_start" "$@"
            ;;
        *)
            # If it looks like an option, pass to dashboard
            if [[ "$subcommand" =~ ^-- ]]; then
                nftban_stats_cmd_dashboard "$@"
            else
                echo "ERROR: Unknown stats command: $subcommand" >&2
                echo "Run 'nftban stats help' for usage information" >&2
                return 1
            fi
            ;;
    esac
}

# =============================================================================
# SUBCOMMAND: DASHBOARD
# =============================================================================

nftban_stats_cmd_dashboard() {
    # Show statistics dashboard
    # Usage: nftban stats [dashboard] [--since DATE] [--until DATE] [--last PERIOD] [--json]

    local since=""
    local until=""
    local detailed=false
    local json_mode=false

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j)
                json_mode=true
                shift
                ;;
            --since)
                since="$2"
                shift 2
                ;;
            --until)
                until="$2"
                shift 2
                ;;
            --last)
                # Parse period: 24h, 7d, 30d
                local period="$2"
                case "$period" in
                    *h)
                        local hours="${period%h}"
                        since="$(date -d "${hours} hours ago" +%Y-%m-%d)"
                        ;;
                    *d)
                        local days="${period%d}"
                        since="$(date -d "${days} days ago" +%Y-%m-%d)"
                        ;;
                    *)
                        if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
                            json_output "false" '{}' "Invalid period format. Use: 24h, 7d, 30d, etc."
                        else
                            echo "ERROR: Invalid period format. Use: 24h, 7d, 30d, etc." >&2
                        fi
                        return 1
                        ;;
                esac
                shift 2
                ;;
            --detailed)
                detailed=true
                shift
                ;;
            *)
                if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
                    json_output "false" '{}' "Unknown option: $1"
                else
                    echo "ERROR: Unknown option: $1" >&2
                fi
                return 1
                ;;
        esac
    done

    # Set defaults if not specified
    [[ -z "$since" ]] && since="$(date -d '24 hours ago' +%Y-%m-%d)"
    [[ -z "$until" ]] && until="$(date +%Y-%m-%d)"

    # JSON output mode
    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        # Get raw statistics data
        local total_bans=0
        local active_bans=0
        local total_countries=0

        # Count total bans from log
        # v1.150 LOG-03: real writer is bans.log (plural).
        if [[ -f "${NFTBAN_BAN_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log}" ]]; then
            total_bans=$(grep -c "^" "${NFTBAN_BAN_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log}" 2>/dev/null || true)
        fi

        # Count active bans via nft/CLI path (single source of truth).
        # v1.150 HLT-02-shell: the API-first short-circuit was deleted (dead
        # 404 endpoint); counts now always come from nft_schema.sh.
        # v1.150 13.1-shell: temp_v4/temp_v6 read the producer's REAL
        # `.blacklist_manual` keys (manual + auto-detect bans, hash set). The
        # old `.temporary` keys never existed in nft_schema.sh output, so the
        # manual/auto-detect bans always rendered as 0.
        local temp_v4=0 temp_v6=0 black_v4=0 black_v6=0 feed_v4=0 feed_v6=0
        local whitelist_v4=0 whitelist_v6=0 geoban_v4=0 geoban_v6=0
        local feeds_active=0 feeds_ips=0 rules_total=0

        # Use centralized nft_schema.sh functions (SINGLE SOURCE OF TRUTH)
        if declare -f nftban_nft_count_all_sets >/dev/null 2>&1; then
            # Use centralized JSON-based counting (fast O(1) via nft JSON API)
            local counts_json
            counts_json=$(nftban_nft_count_all_sets 2>/dev/null || echo '{}')

            if command -v jq &>/dev/null && [[ -n "$counts_json" ]]; then
                black_v4=$(echo "$counts_json" | jq -r '.blacklist.ipv4 // "UNKNOWN"')
                black_v6=$(echo "$counts_json" | jq -r '.blacklist.ipv6 // "UNKNOWN"')
                # v1.150 13.1-shell: manual + auto-detect bans (blacklist_manual).
                temp_v4=$(echo "$counts_json" | jq -r '.blacklist_manual.ipv4 // "UNKNOWN"')
                temp_v6=$(echo "$counts_json" | jq -r '.blacklist_manual.ipv6 // "UNKNOWN"')

                # Whitelist from centralized function
                local wl_counts
                wl_counts=$(nftban_nft_count_whitelist 2>/dev/null || echo "UNKNOWN UNKNOWN UNKNOWN")
                whitelist_v4=$(echo "$wl_counts" | cut -d' ' -f1)
                whitelist_v6=$(echo "$wl_counts" | cut -d' ' -f2)
            else
                # jq not available - use line-based centralized functions
                local bl_counts wl_counts
                bl_counts=$(nftban_nft_count_blacklist 2>/dev/null || echo "UNKNOWN UNKNOWN UNKNOWN")
                wl_counts=$(nftban_nft_count_whitelist 2>/dev/null || echo "UNKNOWN UNKNOWN UNKNOWN")
                black_v4=$(echo "$bl_counts" | cut -d' ' -f1)
                black_v6=$(echo "$bl_counts" | cut -d' ' -f2)
                whitelist_v4=$(echo "$wl_counts" | cut -d' ' -f1)
                whitelist_v6=$(echo "$wl_counts" | cut -d' ' -f2)
                temp_v4=UNKNOWN   # this path does not read the manual sets
                temp_v6=UNKNOWN
            fi

            # Note: In v1.0, feeds/geoban are consolidated into blacklist by nftban-core
            # Set to 0 as they're no longer separate sets
            feed_v4=0
            feed_v6=0
            geoban_v4=0
            geoban_v6=0
        else
            # Fallback: centralized nftban_stats.sh functions (uses nft_schema.sh internally)
            black_v4=0
            black_v6=0
            whitelist_v4=0
            whitelist_v6=0

            if declare -f nftban_stats_count_active_bans >/dev/null 2>&1; then
                local total_active   # total_bans is the number of log lines
                total_active=$(nftban_stats_count_active_bans 2>/dev/null || echo UNKNOWN)
                # Cannot break down without JSON - use total for v4
                black_v4="$total_active"
            fi

            if declare -f nftban_stats_count_whitelist >/dev/null 2>&1; then
                local total_wl
                total_wl=$(nftban_stats_count_whitelist 2>/dev/null || echo UNKNOWN)
                whitelist_v4="$total_wl"
            fi

            # Note: In v1.0, feeds/geoban are consolidated into blacklist by nftban-core
            temp_v4=0
            temp_v6=0
            feed_v4=0
            feed_v6=0
            geoban_v4=0
            geoban_v6=0
        fi

        # v1.150 13.2: geoban has NO separate kernel IP set — its CIDRs are
        # loaded into the blacklist_* sets (already counted in black_v4/v6), so
        # geoban_v4/v6 (IP counts) stay 0 to avoid double-counting. The
        # meaningful geoban metric is the number of blocked COUNTRIES, read from
        # the real config dir /etc/nftban/geoban.d/50-ban-*.conf (mirrors the
        # exporter at exporters/nftban_unified_exporter_collect.sh).
        local geoban_countries=0
        local _geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d"
        if [[ -d "$_geoban_dir" ]]; then
            geoban_countries=$(find "$_geoban_dir" -maxdepth 1 -name '50-ban-*.conf' -type f 2>/dev/null | wc -l)
            geoban_countries=${geoban_countries//[^0-9]/}
            geoban_countries=${geoban_countries:-0}
        fi
        # v1.241: a switched-off GeoBan blocks no country, whatever files exist.
        # shellcheck source=/usr/lib/nftban/lib/module_authority.sh
        declare -F nftban_geoban_switched_off >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
        if declare -F nftban_geoban_switched_off >/dev/null 2>&1 && nftban_geoban_switched_off; then geoban_countries=0; fi

        # v1.238 (BUG-STATS-JSON-TEMPORARY-COUNTS-PERMANENT, VM pass 2026-11-23): temp_v4/temp_v6 held
        # the whole manual set (permanent + temporary), so breakdown.temporary counted permanent bans.
        # The manual-set count stays in the active-bans sum (set elements); breakdown.temporary now uses
        # the same quantity as Prometheus nftban_blacklist_temp: elements WITH a timeout in the
        # blacklist and manual sets of each family (nftban_nft_count_set_with_timeout). Unknown -> null.
        local manual_v4="$temp_v4" manual_v6="$temp_v6" total_temp
        # v1.241 IFS sweep: the producer prints "<v4> <v6> <total>"; split on spaces here (strict IFS has none).
        IFS=$' \t\n' read -r temp_v4 temp_v6 total_temp <<<"$(_nftban_stats_temporary_counts)"

        # Calculate totals. v1.242: a count that could not be read is null in the JSON, and so is every
        # sum with it. The arithmetic here took the word UNKNOWN for a variable name, and the command failed.
        local total_black total_feed total_geoban total_whitelist
        total_black=$(_nftban_stats_json_sum "$black_v4" "$black_v6")
        total_feed=$(_nftban_stats_json_sum "$feed_v4" "$feed_v6")
        total_geoban=$(_nftban_stats_json_sum "$geoban_v4" "$geoban_v6")
        total_whitelist=$(_nftban_stats_json_sum "$whitelist_v4" "$whitelist_v6")
        active_bans=$(_nftban_stats_json_sum "$manual_v4" "$manual_v6" "$total_black" "$total_feed" "$total_geoban")
        black_v4=$(_nftban_stats_json_sum "$black_v4"); black_v6=$(_nftban_stats_json_sum "$black_v6")
        whitelist_v4=$(_nftban_stats_json_sum "$whitelist_v4"); whitelist_v6=$(_nftban_stats_json_sum "$whitelist_v6")

        # Get top data
        local top_ips="[]"
        local top_countries="[]"
        local top_filters="[]"

        if declare -f nftban_stats_top_ips >/dev/null 2>&1; then
            top_ips=$(nftban_stats_top_ips 10 "$since" "$until" 2>/dev/null || echo "[]")
        fi

        if declare -f nftban_stats_top_countries >/dev/null 2>&1; then
            top_countries=$(nftban_stats_top_countries 10 "$since" "$until" 2>/dev/null || echo "[]")
            total_countries=$(echo "$top_countries" | jq '. | length' 2>/dev/null | head -1 || true)
            total_countries=${total_countries//[^0-9]/}; total_countries=${total_countries:-0}
        fi

        # C5: "filters" (ban-source breakdown) replaces the old fail2ban-era
        # "jails" concept; backed by the real nftban_stats_top_sources.
        if declare -f nftban_stats_top_sources >/dev/null 2>&1; then
            top_filters=$(nftban_stats_top_sources 10 "$since" "$until" 2>/dev/null || echo "[]")
        fi

        # Get portscan statistics from nftban-actions.log
        local portscan_blocked_24h=0
        local portscan_blocked_total=0
        local portscan_monitored_ports=0
        local portscan_enabled="false"

        local actions_log="${NFTBAN_ACTIONS_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/nftban-actions.log}"
        if [[ -f "$actions_log" ]]; then
            # Count portscan bans in last 24 hours
            local yesterday_ts
            yesterday_ts=$(date -d '24 hours ago' +%s)
            portscan_blocked_24h=$(jq -r --arg ts "$yesterday_ts" 'select(.source == "portscan" and .event == "ban") | select((.ts | fromdateiso8601) >= ($ts | tonumber))' "$actions_log" 2>/dev/null | jq -s '. | length' 2>/dev/null) || portscan_blocked_24h=0

            # Count total portscan bans
            portscan_blocked_total=$(jq -r 'select(.source == "portscan" and .event == "ban")' "$actions_log" 2>/dev/null | jq -s '. | length' 2>/dev/null) || portscan_blocked_total=0
        fi

        # Get monitored ports count and enabled status from portscan config
        local portscan_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf"
        if [[ -f "$portscan_conf" ]]; then
            # Check if enabled
            local enabled_line
            enabled_line=$(grep "^PORTSCAN_ENABLED=" "$portscan_conf" 2>/dev/null) || true
            if [[ -n "$enabled_line" ]]; then
                local enabled_value
                enabled_value=$(echo "$enabled_line" | cut -d= -f2 | tr -d '"' | tr -d "'" | tr -d ' ') || true
                if [[ "$enabled_value" == "true" ]]; then
                    portscan_enabled="true"
                fi
            fi

            # Get monitored ports
            local ports_line
            ports_line=$(grep "^PORTSCAN_MONITOR_PORTS=" "$portscan_conf" 2>/dev/null) || true
            if [[ -n "$ports_line" ]]; then
                # Extract value: PORTSCAN_MONITOR_PORTS="value"
                local ports_value
                ports_value=$(echo "$ports_line" | cut -d= -f2 | tr -d '"' | tr -d "'") || true

                # Handle special values
                if [[ "$ports_value" == "closed" ]] || [[ "$ports_value" == "all" ]]; then
                    portscan_monitored_ports=1
                elif [[ -n "$ports_value" ]]; then
                    portscan_monitored_ports=$(echo "$ports_value" | grep -oE '[0-9]+' | wc -l) || portscan_monitored_ports=0
                fi
            fi
        fi

        # Get DDoS statistics from config and nftables counters
        local ddos_enabled="false"
        local ddos_packets_dropped=0
        local ddos_bytes_dropped=0
        local ddos_blocked_24h=0
        local ddos_blocked_total=0

        local ddos_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/main.conf"
        if [[ -f "$ddos_conf" ]]; then
            # Check if enabled
            local ddos_enabled_line
            ddos_enabled_line=$(grep "^DDOS_ENABLED=" "$ddos_conf" 2>/dev/null) || true
            if [[ -n "$ddos_enabled_line" ]]; then
                local ddos_enabled_value
                ddos_enabled_value=$(echo "$ddos_enabled_line" | cut -d= -f2 | tr -d '"' | tr -d "'" | tr -d ' ') || true
                if [[ "$ddos_enabled_value" == "true" ]]; then
                    ddos_enabled="true"
                fi
            fi
        fi

        # Get DDoS counters from nftables if available
        if [[ "$ddos_enabled" == "true" ]]; then
            # Try to get counters from ddos chain
            local ddos_counter_output
            ddos_counter_output=$(nft list chain "${NFTBAN_TABLE_IPV4}" ddos_protection 2>/dev/null || nft list chain "${NFTBAN_TABLE_IPV6}" ddos_protection 2>/dev/null || true)
            if [[ -n "$ddos_counter_output" ]]; then
                # Extract packets and bytes from counter output
                ddos_packets_dropped=$(echo "$ddos_counter_output" | grep -oP 'packets \K[0-9]+' | head -1) || ddos_packets_dropped=0
                ddos_bytes_dropped=$(echo "$ddos_counter_output" | grep -oP 'bytes \K[0-9]+' | head -1) || ddos_bytes_dropped=0
            fi

            # Get DDoS bans from actions log
            if [[ -f "$actions_log" ]]; then
                ddos_blocked_24h=$(jq -r --arg ts "$yesterday_ts" 'select(.source == "ddos" and .event == "ban") | select((.ts | fromdateiso8601) >= ($ts | tonumber))' "$actions_log" 2>/dev/null | jq -s '. | length' 2>/dev/null) || ddos_blocked_24h=0
                ddos_blocked_total=$(jq -r 'select(.source == "ddos" and .event == "ban")' "$actions_log" 2>/dev/null | jq -s '. | length' 2>/dev/null) || ddos_blocked_total=0
            fi
        fi

        # Build JSON response with detailed breakdown
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg since "$since" \
                --arg until "$until" \
                --arg total_bans "$total_bans" \
                --arg active_bans "$active_bans" \
                --arg total_countries "$total_countries" \
                --arg temp_v4 "$temp_v4" \
                --arg temp_v6 "$temp_v6" \
                --arg black_v4 "$black_v4" \
                --arg black_v6 "$black_v6" \
                --arg feed_v4 "$feed_v4" \
                --arg feed_v6 "$feed_v6" \
                --arg geoban_v4 "$geoban_v4" \
                --arg geoban_v6 "$geoban_v6" \
                --arg geoban_countries "$geoban_countries" \
                --arg whitelist_v4 "$whitelist_v4" \
                --arg whitelist_v6 "$whitelist_v6" \
                --arg total_temp "$total_temp" \
                --arg total_black "$total_black" \
                --arg total_feed "$total_feed" \
                --arg total_geoban "$total_geoban" \
                --arg total_whitelist "$total_whitelist" \
                --arg portscan_blocked_24h "$portscan_blocked_24h" \
                --arg portscan_blocked_total "$portscan_blocked_total" \
                --arg portscan_monitored_ports "$portscan_monitored_ports" \
                --arg portscan_enabled "$portscan_enabled" \
                --arg ddos_enabled "$ddos_enabled" \
                --arg ddos_packets_dropped "$ddos_packets_dropped" \
                --arg ddos_bytes_dropped "$ddos_bytes_dropped" \
                --arg ddos_blocked_24h "$ddos_blocked_24h" \
                --arg ddos_blocked_total "$ddos_blocked_total" \
                --arg feeds_active "$feeds_active" \
                --arg feeds_ips "$feeds_ips" \
                --arg rules_total "$rules_total" \
                --argjson top_ips "$top_ips" \
                --argjson top_countries "$top_countries" \
                --argjson top_filters "$top_filters" \
                '{
                    period: {since: $since, until: $until},
                    summary: {
                        total_bans: ($total_bans | tonumber),
                        active_bans: ($active_bans | tonumber? // null),
                        total_countries: ($total_countries | tonumber)
                    },
                    breakdown: {
                        temporary: {
                            total: ($total_temp | tonumber? // null),
                            ipv4: ($temp_v4 | tonumber? // null),
                            ipv6: ($temp_v6 | tonumber? // null)
                        },
                        blacklist: {
                            total: ($total_black | tonumber? // null),
                            ipv4: ($black_v4 | tonumber? // null),
                            ipv6: ($black_v6 | tonumber? // null)
                        },
                        feeds: {
                            total: ($total_feed | tonumber),
                            ipv4: ($feed_v4 | tonumber),
                            ipv6: ($feed_v6 | tonumber)
                        },
                        geoban: {
                            total: ($total_geoban | tonumber),
                            ipv4: ($geoban_v4 | tonumber),
                            ipv6: ($geoban_v6 | tonumber),
                            countries_blocked: ($geoban_countries | tonumber)
                        },
                        whitelist: {
                            total: ($total_whitelist | tonumber? // null),
                            ipv4: ($whitelist_v4 | tonumber? // null),
                            ipv6: ($whitelist_v6 | tonumber? // null)
                        }
                    },
                    portscan: {
                        monitored_ports: ($portscan_monitored_ports | tonumber),
                        blocked_24h: ($portscan_blocked_24h | tonumber),
                        blocked_total: ($portscan_blocked_total | tonumber),
                        enabled: ($portscan_enabled == "true")
                    },
                    ddos: {
                        packets_dropped: ($ddos_packets_dropped | tonumber),
                        bytes_dropped: ($ddos_bytes_dropped | tonumber),
                        blocked_24h: ($ddos_blocked_24h | tonumber),
                        blocked_total: ($ddos_blocked_total | tonumber),
                        enabled: ($ddos_enabled == "true")
                    },
                    shared_state: {
                        feeds_active: ($feeds_active | tonumber),
                        feeds_ips: ($feeds_ips | tonumber),
                        rules_total: ($rules_total | tonumber)
                    },
                    top_ips: $top_ips,
                    top_countries: $top_countries,
                    top_filters: $top_filters
                }')
        else
            # Fallback without jq
            local portscan_enabled_json="false"
            [[ "$portscan_enabled" == "true" ]] && portscan_enabled_json="true"
            local ddos_enabled_json="false"
            [[ "$ddos_enabled" == "true" ]] && ddos_enabled_json="true"
            data="{\"period\":{\"since\":\"$since\",\"until\":\"$until\"},\"summary\":{\"total_bans\":$total_bans,\"active_bans\":$active_bans,\"total_countries\":$total_countries},\"breakdown\":{\"temporary\":{\"total\":$total_temp,\"ipv4\":$temp_v4,\"ipv6\":$temp_v6},\"blacklist\":{\"total\":$total_black,\"ipv4\":$black_v4,\"ipv6\":$black_v6},\"feeds\":{\"total\":$total_feed,\"ipv4\":$feed_v4,\"ipv6\":$feed_v6},\"whitelist\":{\"total\":$total_whitelist,\"ipv4\":$whitelist_v4,\"ipv6\":$whitelist_v6}},\"portscan\":{\"monitored_ports\":$portscan_monitored_ports,\"blocked_24h\":$portscan_blocked_24h,\"blocked_total\":$portscan_blocked_total,\"enabled\":$portscan_enabled_json},\"ddos\":{\"packets_dropped\":$ddos_packets_dropped,\"bytes_dropped\":$ddos_bytes_dropped,\"blocked_24h\":$ddos_blocked_24h,\"blocked_total\":$ddos_blocked_total,\"enabled\":$ddos_enabled_json},\"shared_state\":{\"feeds_active\":$feeds_active,\"feeds_ips\":$feeds_ips,\"rules_total\":$rules_total},\"top_ips\":$top_ips,\"top_countries\":$top_countries,\"top_filters\":$top_filters}"
        fi

        json_output "true" "$data"
        return 0
    fi

    # Human-readable output mode
    # Show unified banner with health indicator
    set +e
    if [[ ! $(type -t nftban_banner_unified) == "function" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
            source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" 2>/dev/null || true
        fi
    fi
    if type -t nftban_banner_unified >/dev/null 2>&1; then
        nftban_banner_unified "stats" 2>/dev/null || true
    elif type -t nftban_banner >/dev/null 2>&1; then
        nftban_banner 2>/dev/null || true
        echo ""
    fi
    set -e

    # Generate dashboard
    nftban_stats_generate_dashboard "$since" "$until"
}

# =============================================================================
# SUBCOMMAND: TOP
# =============================================================================

nftban_stats_cmd_top() {
    # Show top lists (IPs, countries, filters)
    # Usage: nftban stats top [ips|countries|filters] [LIMIT] [--json]

    local type="${1:-ips}"
    local limit="${2:-${STATS_TOP_N:-10}}"
    local since
    since="$(date -d '30 days ago' +%Y-%m-%d)"
    local until
    until="$(date +%Y-%m-%d)"
    local json_mode=false

    # Parse additional options
    shift 2 2>/dev/null || shift $# 2>/dev/null || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j)
                json_mode=true
                shift
                ;;
            --since)
                since="$2"
                shift 2
                ;;
            --until)
                until="$2"
                shift 2
                ;;
            --last)
                local period="$2"
                case "$period" in
                    *h)
                        since="$(date -d "${period%h} hours ago" +%Y-%m-%d)"
                        ;;
                    *d)
                        since="$(date -d "${period%d} days ago" +%Y-%m-%d)"
                        ;;
                esac
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    # JSON output mode
    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local result_data="[]"

        case "$type" in
            ips|ip)
                if declare -f nftban_stats_top_ips >/dev/null 2>&1; then
                    result_data=$(nftban_stats_top_ips "$limit" "$since" "$until" 2>/dev/null || echo "[]")
                fi
                ;;
            countries|country)
                if declare -f nftban_stats_top_countries >/dev/null 2>&1; then
                    result_data=$(nftban_stats_top_countries "$limit" "$since" "$until" 2>/dev/null || echo "[]")
                fi
                ;;
            filters|filter)
                if declare -f nftban_stats_top_sources >/dev/null 2>&1; then
                    result_data=$(nftban_stats_top_sources "$limit" "$since" "$until" 2>/dev/null || echo "[]")
                fi
                ;;
            *)
                json_output "false" '{}' "Unknown top type: $type. Valid types: ips, countries, filters"
                return 1
                ;;
        esac

        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg type "$type" \
                --arg limit "$limit" \
                --arg since "$since" \
                --arg until "$until" \
                --argjson items "$result_data" \
                '{
                    type: $type,
                    limit: ($limit | tonumber),
                    period: {since: $since, until: $until},
                    items: $items,
                    count: ($items | length)
                }')
        else
            # Fallback without jq
            local count
            count=$(echo "$result_data" | { grep -o "}" || true; } | wc -l)
            data="{\"type\":\"$type\",\"limit\":$limit,\"period\":{\"since\":\"$since\",\"until\":\"$until\"},\"items\":$result_data,\"count\":$count}"
        fi

        json_output "true" "$data"
        return 0
    fi

    # Human-readable output mode
    echo ""
    if type -t nftban_render_separator >/dev/null 2>&1; then
        nftban_render_separator "─"
    else
        echo "───────────────────────────────────────────────────────────────"
    fi

    case "$type" in
        ips|ip)
            echo "Top ${limit} Banned IPs (${since} to ${until})"
            if type -t nftban_render_separator >/dev/null 2>&1; then
                nftban_render_separator "─"
            else
                echo "───────────────────────────────────────────────────────────────"
            fi
            echo ""
            if command -v jq &>/dev/null; then
                nftban_stats_top_ips "$limit" "$since" "$until" | \
                    jq -r '.[] | "\(.ip) (\(.country)): \(.count) bans"'
            else
                echo "ERROR: jq is required for formatted output" >&2
                return 1
            fi
            ;;
        countries|country)
            echo "Top ${limit} Countries (${since} to ${until})"
            if type -t nftban_render_separator >/dev/null 2>&1; then
                nftban_render_separator "─"
            else
                echo "───────────────────────────────────────────────────────────────"
            fi
            echo ""
            if command -v jq &>/dev/null; then
                nftban_stats_top_countries "$limit" "$since" "$until" | \
                    jq -r '.[] | "\(.country): \(.count) bans"'
            else
                echo "ERROR: jq is required for formatted output" >&2
                return 1
            fi
            ;;
        filters|filter)
            echo "Top ${limit} Filters (${since} to ${until})"
            if type -t nftban_render_separator >/dev/null 2>&1; then
                nftban_render_separator "─"
            else
                echo "───────────────────────────────────────────────────────────────"
            fi
            echo ""
            if command -v jq &>/dev/null; then
                nftban_stats_top_sources "$limit" "$since" "$until" | \
                    jq -r '.[] | "\(.name): \(.count) bans"'
            else
                echo "ERROR: jq is required for formatted output" >&2
                return 1
            fi
            ;;
        *)
            echo "ERROR: Unknown top type: $type" >&2
            echo "Valid types: ips, countries, filters" >&2
            return 1
            ;;
    esac

    echo ""
}

# =============================================================================
# SUBCOMMAND: IP HISTORY
# =============================================================================

nftban_stats_cmd_ip() {
    # Show ban history for specific IP
    # Usage: nftban stats ip <IP> [--detailed] [--json]

    local ip="${1:-}"
    local json_mode=false

    if [[ -z "$ip" ]]; then
        if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
            json_output "false" '{}' "IP address required"
        else
            echo "ERROR: IP address required" >&2
            echo "Usage: nftban stats ip <IP>" >&2
        fi
        return 1
    fi

    shift
    local detailed=false

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j)
                json_mode=true
                shift
                ;;
            --detailed)
                # shellcheck disable=SC2034  # Reserved for detailed mode
                detailed=true
                shift
                ;;
            *)
                shift
                ;;
        esac
    done

    # Get history
    local history
    if declare -f nftban_stats_ip_history >/dev/null 2>&1; then
        history=$(nftban_stats_ip_history "$ip" 2>/dev/null || echo "[]")
    else
        history="[]"
    fi

    # JSON output mode
    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            local total
            # head -1 + strip/default: the weak `|| total=0` only caught a failed $() —
            # a multi-value `$history` makes `jq length` emit one number per value, so
            # collapse to a single integer before it feeds `--arg total`.
            total=$(echo "$history" | jq '. | length' 2>/dev/null | head -1 || true)
            total=${total//[^0-9]/}; total=${total:-0}
            data=$(jq -n \
                --arg ip "$ip" \
                --arg total "$total" \
                --argjson history "$history" \
                '{
                    ip: $ip,
                    total_events: ($total | tonumber),
                    history: $history
                }')
        else
            data="{\"ip\":\"$ip\",\"total_events\":0,\"history\":$history}"
        fi

        json_output "true" "$data"
        return 0
    fi

    # Human-readable output mode
    echo ""
    if type -t nftban_render_separator >/dev/null 2>&1; then
        nftban_render_separator "═"
    else
        echo "═══════════════════════════════════════════════════════════════"
    fi
    echo "Ban History for ${ip}"
    if type -t nftban_render_separator >/dev/null 2>&1; then
        nftban_render_separator "═"
    else
        echo "═══════════════════════════════════════════════════════════════"
    fi
    echo ""

    if command -v jq &>/dev/null; then
        local total
        # v1.170: defensive — coerce to a single integer. The producer is now
        # single-emit, but this guarantees the arithmetic test below can never
        # crash on a multi-line/garbage value (the pre-v1.170 "0\n0" syntax error).
        total=$(echo "$history" | jq '. | length' 2>/dev/null | head -1)
        total=${total//[^0-9]/}
        total=${total:-0}

        if [[ "$total" -eq 0 ]]; then
            echo "No ban records found for ${ip}"
            echo ""
            return 0
        fi

        echo "Total events: ${total}"
        echo ""

        # Display events
        echo "$history" | jq -r '.[] | "[\(.action)] \(.timestamp)\n  Source: \(.jail)\n  Reason: \(.reason)\n"'
    else
        echo "ERROR: jq is required for formatted output" >&2
        return 1
    fi

    echo ""
}

# =============================================================================
# SUBCOMMAND: RECENT ACTIVITY
# =============================================================================

nftban_stats_cmd_recent() {
    # Show recent ban activity
    # Usage: nftban stats recent [LIMIT] [--follow] [--json]

    local limit="${1:-20}"
    local follow=false
    local json_mode=false

    shift || true

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j)
                json_mode=true
                shift
                ;;
            --follow)
                follow=true
                shift
                ;;
            *)
                shift
                ;;
        esac
    done

    # JSON mode doesn't support --follow
    if [[ "$follow" == "true" ]] && [[ "$json_mode" == "true" ]]; then
        if declare -f json_output >/dev/null 2>&1; then
            json_output "false" '{}' "JSON mode does not support --follow. Use --json without --follow."
        else
            echo "ERROR: JSON mode does not support --follow" >&2
        fi
        return 1
    fi

    if [[ "$follow" == "true" ]]; then
        # Tail mode
        echo "Following ban log (Ctrl+C to exit)..."
        echo ""
        # v1.150 LOG-03: default to bans.log (plural — the real writer).
        # v1.150 LOG-04: bans.log schema is DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON
        # (not the 7-field Fail2Ban shape). Map the read fields to that schema.
        # shellcheck disable=SC2034  # Structured log parsing - only some fields used
        # Gate B: bans.log rotates via rename+create — follow by NAME (tail -F) so
        # the live view re-opens the freshly-created file instead of clinging to the
        # rotated-away inode and going silent after a rotation.
        tail -F "${NFTBAN_BAN_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log}" | while IFS='|' read -r ban_date ban_time source ip country status reason; do
            printf "[%s] %s %s | %-16s | %-12s | %s\n" \
                "$(date +%H:%M:%S)" "$ban_date" "$ban_time" "$ip" "$status" "$source"
        done
    else
        # JSON output mode
        if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
            local activity_data="[]"

            if declare -f nftban_stats_recent_activity >/dev/null 2>&1; then
                activity_data=$(nftban_stats_recent_activity "$limit" 2>/dev/null || echo "[]")
            fi

            local data
            if command -v jq &>/dev/null; then
                data=$(jq -n \
                    --arg limit "$limit" \
                    --argjson items "$activity_data" \
                    '{
                        limit: ($limit | tonumber),
                        items: $items,
                        count: ($items | length)
                    }')
            else
                local count
                count=$(echo "$activity_data" | { grep -o "}" || true; } | wc -l)
                data="{\"limit\":$limit,\"items\":$activity_data,\"count\":$count}"
            fi

            json_output "true" "$data"
            return 0
        fi

        # Human-readable output
        nftban_stats_recent_activity "$limit"
    fi
}

# =============================================================================
# SUBCOMMAND: MONITOR
# =============================================================================

nftban_stats_cmd_monitor() {
    # Real-time monitoring mode with auto-refresh
    # Usage: nftban stats monitor [--interval SECONDS]

    local interval="${STATS_MONITOR_REFRESH:-5}"

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --interval)
                interval="$2"
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    echo "Starting real-time monitor (refresh every ${interval}s, Ctrl+C to exit)..."
    sleep 2

    while true; do
        clear
        nftban_stats_generate_dashboard "$(date -d '24 hours ago' +%Y-%m-%d)" "$(date +%Y-%m-%d)"
        echo ""
        echo "Auto-refreshing every ${interval} seconds... (Ctrl+C to exit)"
        sleep "$interval"
    done
}

# =============================================================================
# SUBCOMMAND: EXPORT
# =============================================================================

nftban_stats_cmd_export() {
    # Export statistics
    # Usage: nftban stats export [--format json|csv] [--output NAME]

    local format="json"
    local output=""
    local since
    since="$(date -d '30 days ago' +%Y-%m-%d)"
    local until
    until="$(date +%Y-%m-%d)"

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --format)
                format="$2"
                shift 2
                ;;
            --output)
                output="$2"
                shift 2
                ;;
            --unsafe-allow-tmp)
                echo "ERROR: --unsafe-allow-tmp was removed in v1.241: exports are written only to the approved directory. Nothing was written." >&2
                return 1
                ;;
            --since)
                since="$2"
                shift 2
                ;;
            --until)
                until="$2"
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    case "$format" in
        json|csv) ;;
        *)
            echo "ERROR: Unknown export format: $format" >&2
            echo "Valid formats: json, csv" >&2
            return 1
            ;;
    esac

    # v1.241 D18: one approved directory, root:nftban 2750 (fhs-spec). The statistics are built in a
    # private temp file, then published by nftban_atomic_write (never through a link).
    local exports_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/exports"
    local safe_output tmp
    safe_output=$(nftban_path_get_safe_output "$output" "$exports_dir" ".$format") || return 1
    if [[ ! -d "$exports_dir" || ! -w "$exports_dir" ]]; then
        echo "ERROR: cannot write to $exports_dir: it is missing, or this account may not write there. Nothing was written." >&2
        return 1
    fi
    if ! declare -F nftban_atomic_write >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_file_ops.sh" || return 1
    fi

    tmp=$(nftban_mktemp nftban-export) || return 1
    "nftban_stats_export_${format}" "$tmp" "$since" "$until" >/dev/null || true
    if [[ ! -s "$tmp" ]]; then
        echo "ERROR: no statistics to export (no ban log yet, or it cannot be read). Nothing was written." >&2
        rm -f -- "$tmp"
        return 1
    fi
    if ! nftban_atomic_write "$safe_output" "$EUID:$(stat -c '%g' -- "$exports_dir")" 0640 < "$tmp"; then
        echo "ERROR: export not written: $safe_output" >&2
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"
    echo "[SUCCESS] Exported to: $safe_output"
    echo "$safe_output"
}

# =============================================================================
# SUBCOMMAND: SNAPSHOT
# =============================================================================

nftban_stats_cmd_snapshot() {
    # Create hourly snapshot
    # Usage: nftban stats snapshot

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "info" "Creating statistics snapshot..."
    else
        echo "[INFO] Creating snapshot..."
    fi

    local snapshot_file
    snapshot_file=$(nftban_stats_create_snapshot)

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "success" "Snapshot created: ${snapshot_file}"
    else
        echo "[SUCCESS] Snapshot: ${snapshot_file}"
    fi
}

# =============================================================================
# SUBCOMMAND: CLEANUP
# =============================================================================

nftban_stats_cmd_cleanup() {
    # Cleanup old logs and snapshots
    # Usage: nftban stats cleanup [--days N]

    local days="${STATS_RETENTION_DAYS:-90}"

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --days)
                days="${2:-}"
                if [[ ! "$days" =~ ^[1-9][0-9]{0,4}$ ]]; then
                    echo "ERROR: --days takes a number of days from 1. No changes were made." >&2
                    return 1
                fi
                shift 2
                ;;
            *)  # v1.241: --dry-run was dropped and the old logs were deleted.
                nftban_refuse_extra_args "stats cleanup" "Usage: nftban stats cleanup [--days N]. There is no dry run." "$1" || return 1
                shift
                ;;
        esac
    done

    nftban_stats_cleanup_logs "$days"
}

# =============================================================================
# SUBCOMMAND: CHECK ALERTS
# =============================================================================

nftban_stats_cmd_check_alerts() {
    # Check for alerts and report
    # Usage: nftban stats check-alerts

    local alerts_triggered=false

    # Check high ban rate
    if nftban_stats_check_high_ban_rate; then
        alerts_triggered=true
    fi

    # Check repeat offenders
    local offenders
    offenders=$(nftban_stats_find_repeat_offenders)

    if command -v jq &>/dev/null; then
        local count
        # 2>/dev/null + strip/default so an empty/invalid `$offenders` (jq error → empty
        # count) can't crash the `[[ $count -gt 0 ]]` arith below.
        count=$(echo "$offenders" | jq '. | length' 2>/dev/null || true)
        count=${count//[^0-9]/}; count=${count:-0}

        if [[ $count -gt 0 ]]; then
            echo ""
            echo "Repeat Offenders Detected (${count}):"
            echo "$offenders" | jq -r '.[] | "  \(.ip): \(.count) bans"'
            alerts_triggered=true
        fi
    fi

    if [[ "$alerts_triggered" == "false" ]]; then
        if type -t nftban_print_status >/dev/null 2>&1; then
            nftban_print_status "success" "No alerts triggered"
        else
            echo "[OK] No alerts"
        fi
    fi
}

# =============================================================================
# SUBCOMMAND: TREND
# =============================================================================

nftban_stats_cmd_trend() {
    # Display ban statistics trends (7-day rolling history)
    # Usage: nftban stats trend [--json] [thresholds]

    local json_mode=0
    local show_thresholds_only=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j)
                json_mode=1
                shift
                ;;
            thresholds)
                show_thresholds_only=1
                shift
                ;;
            *)
                shift
                ;;
        esac
    done

    # Ensure trend functions are available
    if ! declare -f nftban_stats_trend_display >/dev/null 2>&1; then
        echo "ERROR: Trend functions not loaded" >&2
        return 1
    fi

    if [[ $show_thresholds_only -eq 1 ]]; then
        local thresholds
        thresholds=$(nftban_stats_trend_thresholds)

        if [[ $json_mode -eq 1 ]]; then
            echo "$thresholds"
        else
            echo ""
            echo "SUGGESTED THRESHOLDS (based on historical data)"
            echo "══════════════════════════════════════════════════════════════"
            echo ""
            local warn crit samples
            warn=$(echo "$thresholds" | jq -r '.warning')
            crit=$(echo "$thresholds" | jq -r '.critical')
            samples=$(echo "$thresholds" | jq -r '.based_on_samples')
            printf "  %-20s %s bans/hour\n" "Warning threshold..." "$warn"
            printf "  %-20s %s bans/hour\n" "Critical threshold.." "$crit"
            printf "  %-20s %s hours\n" "Based on samples...." "$samples"
            echo ""
        fi
        return 0
    fi

    # Full trend display
    if [[ $json_mode -eq 1 ]]; then
        nftban_stats_trend_display --json
    else
        nftban_stats_trend_display
    fi
}

# =============================================================================
# HELP TEXT
# =============================================================================

nftban_stats_cmd_help() {
    cat <<EOF
NFTBan Statistics & Metrics

USAGE:
    nftban stats [COMMAND] [OPTIONS]

COMMANDS:
    dashboard | summary    Show comprehensive statistics dashboard (default)
    trend                  Show 7-day trend analysis with averages
    comms                  Show central-comms delivery counters (read-only)
    top <type> [N]         Show top lists (ips, countries, filters)
    ip <IP>                Show ban history for specific IP
    recent [N]             Show recent ban activity
    monitor                Real-time monitoring with auto-refresh
    export                 Export statistics to file
    snapshot               Create hourly snapshot
    cleanup                Cleanup old logs and snapshots
    clear-cache            Clear statistics cache
    check-alerts           Check for threshold alerts
    help                   Show this help message

DASHBOARD OPTIONS:
    --since DATE           Start date (YYYY-MM-DD)
    --until DATE           End date (YYYY-MM-DD)
    --last PERIOD          Time window (24h, 7d, 30d)
    --detailed             Show detailed metrics

TOP COMMAND:
    nftban stats top ips 20            Top 20 banned IPs
    nftban stats top countries 10      Top 10 countries
    nftban stats top filters 5         Top 5 ban filters (sources)

EXPORT OPTIONS:
    --format FORMAT        Export format (json, csv)
    --output NAME          File name, written to /var/lib/nftban/exports (.json or .csv, as the
                           format); a bad or existing name is rejected
    --last PERIOD          Time window (24h, 7d, 30d)
    --since DATE           Start date (absolute)
    --until DATE           End date (absolute)

MONITOR OPTIONS:
    --interval SECONDS     Refresh interval (default: 5)

CLEANUP OPTIONS:
    --days N               Retention period (default: 90)

TREND COMMAND:
    nftban stats trend               Show 7-day trend analysis
    nftban stats trend --json        JSON output for scripts
    nftban stats trend thresholds    Show suggested thresholds only

EXAMPLES:
    # Show dashboard for last 24 hours
    nftban stats
    nftban stats summary  # Alias for dashboard

    # Show dashboard for last 7 days
    nftban stats --last 7d

    # Top 20 banned IPs
    nftban stats top ips 20

    # IP ban history
    nftban stats ip 192.0.2.100

    # Recent activity (last 50)
    nftban stats recent 50

    # Follow ban log in real-time
    nftban stats recent --follow

    # Real-time monitoring
    nftban stats monitor

    # Export to JSON
    nftban stats export --format json --output stats.json

    # Export to CSV (last 30 days)
    nftban stats export --format csv --last 30d

    # Create snapshot
    nftban stats snapshot

    # Cleanup logs older than 90 days
    nftban stats cleanup --days 90

    # Check for alerts
    nftban stats check-alerts

CONFIGURATION:
    /etc/nftban/conf.d/stats.conf      Statistics configuration
    /var/lib/nftban/metrics/           Metrics database
    /var/lib/nftban/snapshots/         Hourly snapshots
    ${NFTBAN_LOG_DIR}/bans.log           Primary data source

For automated reports, see: nftban report help
EOF
}

# =============================================================================
# EXPORTS
# =============================================================================

# Exit marker for testing validation
command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "stats"

export -f nftban_cmd_stats

# =============================================================================
# MODULE INITIALIZATION
# =============================================================================

# CLI module loaded
if type -t nftban_print_status >/dev/null 2>&1; then
    nftban_print_status "debug" "Stats CLI loaded"
fi
