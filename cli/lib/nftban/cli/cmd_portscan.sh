#!/usr/bin/env bash
# =============================================================================
# NFTBan - Port Scan CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="cmd_portscan"
# meta:type="cli"
# meta:header="Port Scan CLI"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI handler for port scan detection commands"
# meta:inventory.files=""
# meta:inventory.binaries="nft"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/portscan/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2026-02-02"
# =============================================================================

set -Eeuo pipefail

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
fi

# Load prerequisite checker
# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_prereq.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_prereq.sh" || return 1
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# Load JSON helper for --json support
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi
# =============================================================================



# =============================================================================

# CONFIGURATION
# =============================================================================

# =============================================================================

# HELP TEXT
# =============================================================================


_nftban_portscan_help() {
    # Load output module for standard banner
    source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1

    # Show standard banner
    nftban_banner

    cat <<HELP

USAGE:
    nftban portscan <command> [options]

COMMANDS:
    enable              Enable port scan detection
    disable             Disable port scan detection
    status              Show detection status and configuration, with the
                        SYN log coverage (kernel counters; --json: log_coverage)
    check [--ban]       Report the port scans in the recent log lines; nothing is
                        banned or changed. --ban runs the detector once: it acts
                        as configured (PORTSCAN_CLASSIC_ACTION)
    history             Show detected scans (last 24 hours)
    stats               Show port scan statistics
    sync                Sync port scan logs from the journal
    test                Test port scan detection rules
    mode                Show or set detection mode (auto|classic|suricata|hybrid)
    config              Show current configuration settings
    reload              Reload detection (disable + re-enable with fresh config)
    help                Show this help message

DESCRIPTION:
    The port scan detection module identifies IP addresses that access
    multiple ports within a time window and automatically bans them
    to prevent reconnaissance attacks.

HOW IT WORKS:

    1. Detection: Monitors nftables logs for connection attempts
    2. Tracking: Records which ports each IP accesses
    3. Threshold: Flags IPs accessing N ports in M seconds
    4. Action: PORTSCAN_CLASSIC_ACTION decides what happens to a detected scanner

DETECTION PARAMETERS (classic mode, conf.d/portscan/classic.conf):

    PORTSCAN_CLASSIC_MIN_PORTS="5"       # Different ports that trigger detection
    PORTSCAN_CLASSIC_TIME_WINDOW="60"    # Time window in seconds

    In Suricata mode the Suricata rules detect scans; an address is banned at
    alert score PORTSCAN_SURICATA_THRESHOLD_BLOCK_SHORT (conf.d/portscan/suricata.conf).

BAN SETTINGS (classic mode, conf.d/portscan/classic.conf):

    PORTSCAN_CLASSIC_ACTION="block"      # block | block_and_alert | log | alert
    PORTSCAN_CLASSIC_BAN_BLOCK="7200"    # Ban duration for a block scan (seconds)
    PORTSCAN_CLASSIC_BAN_DEFAULT="1800"  # Ban duration for other scan types

    Repeat scans (PORTSCAN_CLASSIC_PROGRESSIVE_BAN="true"): the scan type's duration x
    PORTSCAN_CLASSIC_PROGRESSIVE_MULTIPLIER x earlier bans, capped at
    PORTSCAN_CLASSIC_PROGRESSIVE_MAX. A scanner is detected again once its
    ban expires or is removed (nftban unban); while the ban is in force the
    address is not banned twice.

    Monitoring mode (detect, no bans):
      PORTSCAN_CLASSIC_ACTION="alert"    # or "log"

    PORTSCAN_AUTO_BAN is not applied: no detection path reads it.
    Use PORTSCAN_CLASSIC_ACTION instead.

CONFIGURATION:
    Port scan detection is configured in:
      /etc/nftban/conf.d/portscan/main.conf      (enable, mode)
      /etc/nftban/conf.d/portscan/classic.conf   (classic detector)
      /etc/nftban/conf.d/portscan/suricata.conf  (Suricata detector)

    User overrides go in the matching .local file, for example:
      /etc/nftban/conf.d/portscan/classic.conf.local

    Example override:
      PORTSCAN_CLASSIC_MIN_PORTS="3"     # Lower threshold (aggressive)
      PORTSCAN_CLASSIC_ACTION="alert"    # Monitoring mode (no bans)

WIZARD:
    nftban wizard turns the module on or off. It does not set thresholds,
    actions or ban durations; set those in classic.conf.local.

EXAMPLES:
    # Enable port scan detection
    nftban portscan enable

    # Disable port scan detection
    nftban portscan disable

    # Show detection status
    nftban portscan status

    # Report the port scans in the recent log lines (no ban)
    nftban portscan check

    # Show detected scans
    nftban portscan history

    # Test detection rules
    nftban portscan test

WHITELIST:
    Port scan detection uses the NFTBan whitelist. Store a monitoring or
    security tool, one address or network per command:
      nftban whitelist add --static 203.0.113.10
      nftban whitelist add --static 203.0.113.0/24

LOG FILES:
    Detection logs: ${NFTBAN_LOG_DIR}/portscan.log
    Statistics: nftban portscan stats (reads ${NFTBAN_LOG_DIR}/bans.log)
    Tracking database: /var/lib/nftban/portscan/tracker.db

REQUIREMENTS:
    • A root shell for enable and disable (membership of the nftban group is not enough)
    • nftables >= 0.9.0
    • Kernel logging enabled

HELP
}

# =============================================================================

# PORT SCAN STATISTICS
# =============================================================================
# v1.239 BUG-PORTSCAN-STATS-FALSE-ZEROS-AND-UNBOUNDED-HANG. Before: 'All Time' read
# portscan/stats.json (no writer anywhere -> always 0); '24h' matched ^YYYY-MM-DD against
# portscan.log, whose lines start with '[' and carry module messages, not detections
# (-> always 0); and an echo|grep|head + date fork per line over the whole log hung on busy
# hosts. Now:
#   - the only PortScan count shown comes from bans.log (internal/banlog/banlog.go:
#     DATE|TIME|SOURCE|IP|COUNTRY|STATUS|..., one line per ban; source "portscan", status
#     BANNED), plus the uncompressed previous rotation bans.log.1;
#   - the read is bounded: at most _NFTBAN_PS_STATS_MAX_LINES (+1) lines per file, one awk
#     process for all lines (no per-line fork), under a time limit when `timeout` exists;
#   - the 24-hour count is given only when the read reaches back past the 24-hour cutoff
#     (complete read; 0 then means 0). Otherwise the count for the OBSERVED interval is
#     shown with its start and end, and the 24-hour total is "unavailable" (null + reason
#     in --json) — never a 0 that looks measured. Detections and all-time totals have no
#     complete source, so they are always unavailable.
_NFTBAN_PS_STATS_MAX_LINES=200000
_NFTBAN_PS_STATS_TIME_LIMIT=15

# _nftban_portscan_stats_jstr <text> -> JSON string literal, or null for empty text.
_nftban_portscan_stats_jstr() {
    local s="$1"
    if [[ -z "$s" ]]; then printf 'null'; return 0; fi
    s=${s//\\/\\\\}; s=${s//\"/\\\"}
    s=${s//$'\n'/ }; s=${s//$'\t'/ }
    printf '"%s"' "$s"
}

_nftban_portscan_stats_json() {
    local json_mode="${1:-false}"
    local ban_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log"
    local max_lines="${_NFTBAN_PS_STATS_MAX_LINES:-200000}" time_limit="${_NFTBAN_PS_STATS_TIME_LIMIT:-15}"
    local src_desc="bans.log (+ the previous rotation, bans.log.1 or bans.log-YYYYMMDD): lines with source portscan and status BANNED"
    local detected_why="no detection counter exists: NFTBan records bans (bans.log), not every detection"
    local total_why="no all-time PortScan counter exists; older ban logs are rotated and compressed, not read here"

    # Results. last_24h is set only for a complete read; otherwise reason says why.
    local last_24h="" obs_count="" obs_from="" obs_to="" obs_hours="" reason=""
    local last_ban="" last_ban_why=""

    local now_epoch cutoff="" now_ts=""
    now_epoch=$(date +%s)
    cutoff=$(date -d "@$((now_epoch - 86400))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || cutoff=""
    now_ts=$(date -d "@$now_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || now_ts=""

    local -a files=()
    if [[ ! -e "$ban_log" ]]; then
        reason="ban log not found: $ban_log"
    elif [[ ! -r "$ban_log" ]]; then
        reason="ban log not readable: $ban_log (read access requires nftban group membership)"
    elif [[ -z "$cutoff" ]]; then
        reason="cannot compute the 24-hour cutoff (date -d not supported)"
    else
        # v1.240 BUG-SEARCH-MISSES-DATE-NAMED-ROTATED-BANS-LOG (same class): the previous
        # rotation is bans.log.1 on a numbered host and bans.log-YYYYMMDD on a dateext host
        # (delaycompress keeps it plain); only bans.log.1 was read. A compressed newest copy
        # is not read here (the read is a bounded tail).
        local prev=""
        if declare -F nftban_banlog_rotated_files >/dev/null 2>&1; then
            prev=$(nftban_banlog_rotated_files "$ban_log" 1)
        elif [[ -r "${ban_log}.1" ]]; then
            prev="${ban_log}.1"
        fi
        [[ -n "$prev" && "$prev" != *.gz ]] && files+=("$prev")
        files+=("$ban_log")
    fi

    local out="" rc=0
    if [[ -z "$reason" ]]; then
        local -a runner=()
        local f
        command -v timeout >/dev/null 2>&1 && runner=(timeout "$time_limit")
        # One awk over the bounded tails (awk reads to EOF: no early pipe close): oldest
        # dated line read, PortScan bans at/after the cutoff, newest PortScan ban.
        out=$(for f in "${files[@]}"; do tail -n "$((max_lines + 1))" -- "$f" 2>/dev/null || true; done \
            | "${runner[@]}" awk -F'|' -v cutoff="$cutoff" '
            $1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ && $2 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ {
                ts = $1 " " $2
                if (oldest == "" || ts < oldest) oldest = ts
                if ($3 ~ /^portscan/ && $6 == "BANNED") {
                    if (ts >= cutoff) d24++
                    if (ts > last) last = ts
                }
            }
            END { printf "%d|%s|%s\n", d24 + 0, oldest, last }' 2>/dev/null) || rc=$?
        if (( rc == 124 )); then
            reason="reading the ban log took longer than ${time_limit}s"
        elif (( rc != 0 )) || [[ -z "$out" ]]; then
            reason="ban log could not be parsed (awk rc=$rc)"
        fi
    fi

    if [[ -n "$reason" ]]; then
        last_ban_why="$reason"
    else
        local n_24h oldest last
        IFS='|' read -r n_24h oldest last <<<"$out"
        if [[ -z "$oldest" ]]; then
            reason="no dated lines in the ban log read; no interval observed"
            last_ban_why="$reason"
        else
            obs_count="$n_24h"; obs_to="$now_ts"
            if [[ "$oldest" < "$cutoff" ]]; then
                # The read reaches back past the cutoff: the 24-hour count is complete.
                last_24h="$n_24h"; obs_from="$cutoff"
            else
                obs_from="$oldest"
                local oldest_epoch mins
                oldest_epoch=$(date -d "$oldest" +%s 2>/dev/null) || oldest_epoch="$now_epoch"
                mins=$(( (now_epoch - oldest_epoch) / 60 ))
                (( mins < 0 )) && mins=0
                obs_hours="$(( mins / 60 )).$(( (mins % 60) / 6 ))"
                reason="only ${obs_hours} h observed: the ban log read (previous rotation + bans.log, last ${max_lines} lines each) starts at ${oldest}"
            fi
            if [[ -n "$last" ]]; then
                last_ban="$last"
            else
                last_ban_why="no PortScan ban in the ban log read (since $oldest)"
            fi
        fi
    fi

    if [[ "$json_mode" == "true" ]]; then
        local data
        data="{\"stats\":{"
        data+="\"last_24h\":${last_24h:-null},"
        data+="\"observed_count\":${obs_count:-null},"
        data+="\"observed_from\":$(_nftban_portscan_stats_jstr "$obs_from"),"
        data+="\"observed_to\":$(_nftban_portscan_stats_jstr "$obs_to"),"
        data+="\"reason\":$(_nftban_portscan_stats_jstr "$reason"),"
        data+="\"source\":$(_nftban_portscan_stats_jstr "$src_desc"),"
        data+="\"blocked_24h\":${last_24h:-null},"
        data+="\"blocked_total\":null,\"detected_24h\":null,\"detected_total\":null,"
        data+="\"last_detection\":null,\"last_block\":$(_nftban_portscan_stats_jstr "$last_ban"),"
        data+="\"unavailable\":{"
        data+="\"blocked_24h\":$(_nftban_portscan_stats_jstr "$reason"),"
        data+="\"blocked_total\":$(_nftban_portscan_stats_jstr "$total_why"),"
        data+="\"detected_24h\":$(_nftban_portscan_stats_jstr "$detected_why"),"
        data+="\"detected_total\":$(_nftban_portscan_stats_jstr "$detected_why"),"
        data+="\"last_detection\":$(_nftban_portscan_stats_jstr "$detected_why"),"
        data+="\"last_block\":$(_nftban_portscan_stats_jstr "$last_ban_why")"
        data+="}}}"
        if declare -f json_output >/dev/null 2>&1; then
            json_output "true" "$data"
        else
            printf '{"success":true,"data":%s}\n' "$data"
        fi
        return 0
    fi

    # Human-readable output: one line per number; "unavailable (reason)" when not measurable.
    echo "Port Scan Statistics"
    echo "===================="
    echo "  Source: $src_desc"
    echo ""
    if [[ -n "$last_24h" ]]; then
        echo "  PortScan bans, last 24 h:    $last_24h in the last 24 h (complete read)"
    elif [[ -n "$obs_count" ]]; then
        echo "  PortScan bans observed:      $obs_count since $obs_from (partial: ${obs_hours} h observed, until $obs_to)"
        echo "  PortScan bans, 24 h total:   unavailable (only ${obs_hours} h observed)"
    else
        echo "  PortScan bans, last 24 h:    unavailable ($reason)"
    fi
    if [[ -n "$last_ban" ]]; then
        echo "  Last PortScan ban:           $last_ban"
    else
        echo "  Last PortScan ban:           unavailable ($last_ban_why)"
    fi
    echo "  Scans detected:              unavailable ($detected_why)"
    echo "  All-time totals:             unavailable ($total_why)"
    echo ""
}

# =============================================================================
# CONFIG COMMAND: Show portscan configuration
# =============================================================================

_nftban_portscan_config() {
    local json_mode="${1:-false}"
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf"
    local config_local="${config_file}.local"

    # v1.240 (BUG-PORTSCAN-AUTO-BAN-KEY-UNREAD-HELP-SAYS-MONITORING-MODE, CONFIG-DEAD-KEYS-001):
    # config printed PORTSCAN_AUTO_BAN / PORTSCAN_THRESHOLD / PORTSCAN_TIME_WINDOW /
    # PORTSCAN_DIVERSITY / PORTSCAN_BAN_TYPE / PORTSCAN_BAN_TIME. No detection path reads them, and
    # an operator who set PORTSCAN_AUTO_BAN=false was still banned. Same readers as status now:
    # the detector's own config (_nftban_portscan_detector_settings / _nftban_portscan_autoban).
    declare -F nftban_portscan_load_config >/dev/null 2>&1 && nftban_portscan_load_config
    local active_mode="" ab_state="" ab_detail="" ps_min="" ps_win="" auto_ban=null
    if declare -F nftban_module_report_modes >/dev/null 2>&1; then
        eval "$(nftban_module_report_modes portscan)"
        active_mode="${_PORTSCAN_ACTIVE_MODE:-${NFTBAN_REPORT_EFFECTIVE_MODE:-}}"
    fi
    if declare -F _nftban_portscan_autoban >/dev/null 2>&1; then
        IFS=' ' read -r ab_state ab_detail <<< "$(_nftban_portscan_autoban "$active_mode")" || true
    fi
    case "$ab_state" in yes) auto_ban=true ;; no) auto_ban=false ;; esac
    if [[ "$active_mode" == "classic" ]] && declare -F _nftban_portscan_detector_settings >/dev/null 2>&1; then
        IFS=' ' read -r ps_min ps_win <<< "$(_nftban_portscan_detector_settings classic)" || true
    fi

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg config_file "$config_file" \
                --arg config_local "$config_local" \
                --arg local_exists "$([[ -f "$config_local" ]] && echo "true" || echo "false")" \
                --arg enabled "${PORTSCAN_ENABLED:-false}" \
                --arg mode "${PORTSCAN_MODE:-auto}" \
                --arg active_mode "$active_mode" \
                --arg threshold "$ps_min" \
                --arg time_window "$ps_win" \
                --argjson auto_ban "$auto_ban" \
                --arg action "$ab_detail" \
                '{
                    config_file: $config_file,
                    config_local: $config_local,
                    local_exists: ($local_exists == "true"),
                    settings: {
                        enabled: ($enabled == "true"),
                        mode: $mode,
                        active_mode: (if $active_mode == "" then null else $active_mode end),
                        threshold: (if $threshold == "" then null else ($threshold | tonumber) end),
                        time_window: (if $time_window == "" then null else ($time_window | tonumber) end),
                        auto_ban: $auto_ban,
                        action: (if $action == "" then null else $action end)
                    },
                    not_applied: ["PORTSCAN_AUTO_BAN", "PORTSCAN_THRESHOLD", "PORTSCAN_TIME_WINDOW",
                                  "PORTSCAN_DIVERSITY", "PORTSCAN_BAN_TYPE", "PORTSCAN_BAN_TIME"]
                }')
        else
            data="{\"config_file\":\"$config_file\",\"enabled\":${PORTSCAN_ENABLED:-false}}"
        fi
        json_output "true" "$data"
        return 0
    fi

    # Human-readable output
    echo "Port Scan Detection Configuration"
    echo "=================================="
    echo ""
    echo "  Config File:    $config_file"
    echo "  Override File:  $config_local"
    if [[ -f "$config_local" ]]; then
        echo "  Status:         [Override Active]"
    else
        echo "  Status:         [Using defaults]"
    fi
    echo ""
    echo "Detection Settings:"
    echo "  Enabled:        ${PORTSCAN_ENABLED:-false}"
    echo "  Mode:           ${PORTSCAN_MODE:-auto} (active: ${active_mode:-unknown})"
    if [[ -n "$ps_min" && -n "$ps_win" ]]; then
        echo "  Detects at:     ${ps_min} ports within ${ps_win} seconds (classic.conf PORTSCAN_CLASSIC_MIN_PORTS, PORTSCAN_CLASSIC_TIME_WINDOW)"
    elif [[ "$active_mode" == "suricata" ]]; then
        echo "  Detects at:     set by the Suricata rules"
    else
        echo "  Detects at:     unknown (classic detector settings not read)"
    fi
    echo ""
    echo "Ban Settings:"
    case "$ab_state" in
        yes) if [[ "$active_mode" == "suricata" ]]; then
                 echo "  Auto-Ban:       ON (alert score ${ab_detail} or higher, suricata.conf)"
             else
                 echo "  Auto-Ban:       ON (PORTSCAN_CLASSIC_ACTION=${ab_detail}, classic.conf)"
             fi ;;
        no)  echo "  Auto-Ban:       OFF, monitoring only (PORTSCAN_CLASSIC_ACTION=${ab_detail}, classic.conf)" ;;
        *)   echo "  Auto-Ban:       unknown (the detector's action could not be read)" ;;
    esac
    echo "  Ban durations:  classic.conf PORTSCAN_CLASSIC_BAN_* (per scan type)"
    echo ""
    echo "  Not applied (no detection path reads them): PORTSCAN_AUTO_BAN, PORTSCAN_THRESHOLD,"
    echo "  PORTSCAN_TIME_WINDOW, PORTSCAN_DIVERSITY, PORTSCAN_BAN_TYPE, PORTSCAN_BAN_TIME"
    echo "  Monitoring mode (no bans): PORTSCAN_CLASSIC_ACTION=\"alert\" in classic.conf.local"
    echo ""
    echo "To override settings, create/edit: $config_local (enable, mode) or classic.conf.local (detector)"
}

# =============================================================================
# MODE COMMAND: Thin wrapper using shared helper
# =============================================================================

# Mode subcommand handler - delegates to shared helper
_nftban_portscan_mode() {
    local subcommand="${1:-show}"
    local json_mode="${2:-false}"
    local mode_arg="${3:-}"

    # Load shared mode helper
    local mode_helper="${NFTBAN_LIB_DIR}/helpers/nftban_mode.sh"
    if [[ -f "$mode_helper" ]]; then
        # shellcheck source=/dev/null
        source "$mode_helper" || return 1
    else
        echo "ERROR: Mode helper not found: $mode_helper" >&2
        return 1
    fi

    # Delegate to shared handler
    _nftban_mode_handler "portscan" "PORTSCAN_MODE" \
        "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf" \
        "Port Scan Detection" \
        "$subcommand" "$json_mode" "$mode_arg"
}

# =============================================================================

# MAIN COMMAND HANDLER
# =============================================================================


nftban_cmd_portscan() {
    local action="${1:-status}"
    local json_mode=false

    # Check for --json flag
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode=true && break || true
    done
    shift || true

    # Load core port scan module (lazy loading for performance)
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_portscan.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_portscan.sh" || return 1
    else
        echo "ERROR: Port scan detection module not found" >&2
        echo "Expected: ${NFTBAN_LIB_DIR}/core/nftban_portscan.sh"
        return 1
    fi

    # NOTE: Root check removed - nftables operations require CAP_NET_ADMIN
    # which can be granted via capabilities, not just EUID==0.
    # Let the actual nft commands fail with proper error if privileges missing.

    # Handle commands
    case "$action" in
        # v1.233.1: the transaction's exit code IS the verdict. The router calls
        # this function in an `||` context, which suspends errexit for the whole
        # call tree — a bare call here let a failed enable/disable fall through
        # to the `return 0` below.
        enable)
            # v1.241: a name after it was dropped and the WHOLE module was switched. 'all' says the same.
            [[ "${1:-}" != "all" ]] || shift
            (( $# == 0 )) || nftban_refuse_extra_args "portscan enable" \
                "Usage: nftban portscan enable. It switches the whole module. There is no dry run." "$@" || return 1
            nftban_portscan_enable || return $?
            ;;

        disable)
            # v1.241: a name after it was dropped and the WHOLE module was switched. 'all' says the same.
            [[ "${1:-}" != "all" ]] || shift
            (( $# == 0 )) || nftban_refuse_extra_args "portscan disable" \
                "Usage: nftban portscan disable. It switches the whole module. There is no dry run." "$@" || return 1
            nftban_portscan_disable || return $?
            ;;

        status)
            # v1.141 PR-B (J-PORT): pass json_mode so the core function
            # short-circuits to a JSON payload instead of decorative chrome
            # on `nftban portscan status --json` (cruel-judge §3 E_J7).
            # v1.238 D1/D2 option A: plus configuration / daemon / kernel (and .enable_state in JSON)
            declare -F nftban_module_status_with_state >/dev/null 2>&1 \
                || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null || true
            if declare -F nftban_module_status_with_state >/dev/null 2>&1; then
                nftban_module_status_with_state portscan "$json_mode" nftban_portscan_status
            else
                nftban_portscan_status "$json_mode"
            fi
            ;;

        stats)
            # JSON stats for scripts/API - output portscan statistics
            _nftban_portscan_stats_json "$json_mode"
            ;;

        config)
            # Show portscan configuration
            _nftban_portscan_config "$json_mode"
            ;;

        check)
            local check_ban="" check_arg
            for check_arg in "$@"; do
                case "$check_arg" in
                    --ban)  check_ban="--ban" ;;
                    --json) ;;
                    *)
                        nftban_refuse_extra_args "portscan check" \
                            "Usage: nftban portscan check [--ban]. Without --ban it only reports." "$check_arg" || return 1 ;;
                esac
            done
            nftban_portscan_banner
            echo ""
            if [[ -n "$check_ban" ]]; then
                echo "🔍 Running the port scan detector once (it can ban)..."
            else
                echo "🔍 Looking for port scans in the recent log lines (report only, no ban)..."
            fi
            echo ""

            # Detect log source - support both traditional files and journalctl
            local log_source=""
            local use_journalctl=false

            # Check traditional log files first
            if [[ -f "/var/log/kern.log" ]]; then
                log_source="/var/log/kern.log"
            elif [[ -f "/var/log/messages" ]]; then
                log_source="/var/log/messages"
            elif [[ -f "/var/log/syslog" ]]; then
                log_source="/var/log/syslog"
            elif command -v journalctl &>/dev/null; then
                # Use journalctl on systemd systems without traditional log files
                log_source="journalctl"
                use_journalctl=true
            fi

            if [[ -z "$log_source" ]]; then
                echo "❌ No suitable log source found"
                echo "   Tried: /var/log/kern.log, /var/log/messages, /var/log/syslog, journalctl"
                return 1
            fi

            if [[ "$use_journalctl" == "true" ]]; then
                echo "Using log source: journalctl -k (systemd kernel journal)"
            else
                echo "Parsing log file: $log_source"
            fi
            echo ""

            nftban_portscan_check ${check_ban:+"$check_ban"} "$log_source" || return $?

            echo ""
            echo "✅ Port scan check complete"
            echo "   Detections of the last 24 hours: nftban portscan history"
            [[ -n "$check_ban" ]] || echo "   To act on what is found now:     nftban portscan check --ban"
            ;;

        history)
            nftban_portscan_banner
            echo ""
            echo "📜 Recent Port Scan Detections (last 24 hours)"
            echo ""

            local log_file="${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log"
            if [[ ! -f "$log_file" ]]; then
                echo "  (no detections yet)"
            else
                # Show last 24 hours of detections
                local cutoff_time
                cutoff_time=$(date -d "24 hours ago" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || date -v-24H "+%Y-%m-%d %H:%M:%S")

                grep "Port scanner detected" "$log_file" 2>/dev/null | \
                    awk -v cutoff="$cutoff_time" '$0 >= cutoff' | \
                    tail -n 50 | \
                    sed 's/^/  /' || echo "  (no recent detections)"
            fi
            echo ""
            ;;

        test)
            nftban_portscan_banner
            echo ""
            echo "🧪 Testing Port Scan Detection Rules"
            echo ""
            echo "Checking nftables chains..."
            echo ""

            # Check for portscan chain
            if nft list chain "${NFTBAN_TABLE_IPV4}" portscan_detection &>/dev/null; then
                echo "  ✅ Port scan detection chain exists (IPv4)"

                # Count rules
                local rule_count
                rule_count=$(nft list chain "${NFTBAN_TABLE_IPV4}" portscan_detection 2>/dev/null | grep -c "log prefix" || true)
                rule_count=${rule_count:-0}
                echo "     Rules: $rule_count logging rules"
            else
                echo "  ❌ Port scan detection chain not found (IPv4)"
                echo "     Run 'nftban portscan enable' to create"
            fi

            if nft list chain "${NFTBAN_TABLE_IPV6}" portscan_detection &>/dev/null; then
                echo "  ✅ Port scan detection chain exists (IPv6)"
            else
                echo "  ❌ Port scan detection chain not found (IPv6)"
            fi

            echo ""
            echo "Checking log file..."
            if [[ -f "${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log" ]]; then
                local log_size
                log_size=$(stat -f%z "${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log" 2>/dev/null || stat -c%s "${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log")
                echo "  ✅ Log file exists: ${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log"
                echo "     Size: $log_size bytes"
            else
                echo "  ⚠️  Log file not found (will be created on first detection)"
            fi

            echo ""
            echo "Test complete. Run 'nftban portscan status' for detailed configuration."
            ;;

        sync)
            nftban_portscan_banner
            echo ""
            echo "🔄 Syncing port scan logs from journalctl..."
            echo ""

            nftban_portscan_sync_logs

            local portscan_log="${NFTBAN_PORTSCAN_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log}"
            local line_count
            line_count=$(wc -l < "$portscan_log" 2>/dev/null || echo "0")

            echo "✅ Log sync complete"
            echo "   File: $portscan_log"
            echo "   Entries: $line_count"
            ;;

        mode)
            # Handle mode subcommand (show/set)
            local mode_subcmd="${1:-show}"
            shift || true
            local mode_arg="${1:-}"
            shift || true
            # v1.241: words after the mode were dropped and the mode was changed.
            [[ "$mode_subcmd" != "set" ]] || (( $# == 0 )) || nftban_refuse_extra_args "portscan mode set" \
                "Usage: nftban portscan mode set <mode>. Show the modes: nftban portscan mode. There is no dry run." "$@" || return 1
            _nftban_portscan_mode "$mode_subcmd" "$json_mode" "$mode_arg"
            ;;

        reload|restart)
            echo "Reloading port scan detection..."
            echo ""
            # Disable + re-enable to re-read config and rebuild nft chains
            # v1.40.0: Also fixes wrong jump rule position
            # v1.229.7 PR-2a: RELOAD != CONFIG MUTATION -- neutral halves only.
            # v1.229.7 PR-3A wired the firewall lane here too (cmd_firewall.sh
            # reload/rebuild/reset previously called `portscan enable`, which
            # rewrites durable intent from a convergence path).
            # v1.235.1: the reconcile exit code IS the verdict (same rule as enable/disable
            # above: errexit is suspended here, so a bare call reported success and rc 0
            # after the classic rules were refused).
            local _reload_rc=0
            nftban_portscan_reconcile || _reload_rc=$?
            echo ""
            if (( _reload_rc != 0 )); then
                echo "ERROR: port scan detection reload FAILED (rc=${_reload_rc}): portscan rules for mode '${NFTBAN_PLAN_EFFECTIVE_MODE:-unknown}' were NOT applied." >&2
                echo "       See ${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan.log and portscan-classic.log" >&2
                return "$_reload_rc"
            fi
            echo "Port scan detection reloaded successfully"
            ;;

        help|--help|-h)
            _nftban_portscan_help
            ;;

        *)
            echo "ERROR: Unknown command: $action" >&2
            echo ""
            echo "Available commands: enable, disable, status, check, history, test, mode, sync, config, reload, restart, help"
            echo "Run 'nftban portscan help' for detailed usage information"
            return 1
            ;;
    esac


    # Exit marker for testing validation
    command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "portscan"
    return 0
}

# =============================================================================

# EXPORT FOR MAIN CLI
# =============================================================================

export -f nftban_cmd_portscan
export -f _nftban_portscan_help
export -f _nftban_portscan_stats_json
export -f _nftban_portscan_stats_jstr
export -f _nftban_portscan_mode
export -f _nftban_portscan_config

# Execute if called directly (shouldn't happen, but handle gracefully)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_portscan "$@"
fi
