#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic config paths, cannot follow
# =============================================================================
# NFTBan - Health Check System
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: System health checks and diagnostics
#
# meta:name="nftban_health"
# meta:type="core"
# meta:header="Health Check System"
# meta:version="1.50.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# **Description & Purpose**
# meta:description="Comprehensive system health verification and auto-fix capabilities"
# meta:input="System state and configuration files"
# meta:output="Health status reports and automated fixes"
#
# **Inventory & Requirements**
# meta:depends="nftban_fhs_spec.sh,nft,systemctl"
# meta:inventory.files=""
# meta:inventory.binaries="nft,systemctl"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# =============================================================================

set -Eeuo pipefail

# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_HEALTH_LOADED:-}" ]] && return 0
readonly NFTBAN_HEALTH_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================

# Health check results storage
declare -A NFTBAN_HEALTH_RESULTS
declare -A NFTBAN_HEALTH_ISSUES
declare -a NFTBAN_HEALTH_WARNINGS
declare -a NFTBAN_HEALTH_ERRORS

# Health status codes (exported for callers)
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_OK=0
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_WARNING=1
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_ERROR=2
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_CRITICAL=3
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_NOT_INSTALLED=4
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_DISABLED=5
# v1.239: UNKNOWN = the subject could not be measured. Rendered UNKNOWN, never OK,
# and not counted as a warning or an error (_nftban_health_derive_counts).
# shellcheck disable=SC2034  # Constants exported for external use
readonly HEALTH_UNKNOWN=6

# Load main configuration (service names, paths)
# shellcheck source=/etc/nftban/nftban.conf
if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" ]]; then
    source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" || true
fi

# Load metrics configuration (defaults then user overrides)
# shellcheck source=/dev/null
[[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/metrics.conf" ]] && source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/metrics.conf" 2>/dev/null || true
# shellcheck source=/dev/null
# IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
_source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/metrics.conf.local"
# v1.237 (CONFIG-SHELL-CENTRAL-OVERRIDE-OVERWRITTEN-BY-LATE-BASE): the base file above re-assigned keys
# the operator set centrally in nftban.conf.local; apply the central overlay last, as the governed
# consumers do.
declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
    && nftban_config_apply_final_operator_overlay

# Metrics endpoint defaults (fallbacks if not set in config)
: "${NFTBAN_METRICS_PROMETHEUS_ADDR:=localhost:9090}"
: "${NFTBAN_METRICS_NODE_EXPORTER_ADDR:=localhost:9100}"
: "${NFTBAN_METRICS_VICTORIA_ADDR:=localhost:8428}"
: "${NFTBAN_TIMEOUT_FAST:=5}"

# Load NFT schema (single source of truth for table/set names)
# NFTBAN_LIB_DIR is set by the calling script (cmd_health.sh, etc.)
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" || return 1
fi

# =============================================================================
# INITIALIZATION & DEPENDENCIES
# =============================================================================

nftban_health_init() {
    # Initialize health check system and load report modules

    # Clear previous results (MUST be associative arrays)
    # shellcheck disable=SC2034  # Arrays used by render functions
    declare -gA NFTBAN_HEALTH_RESULTS=()
    # shellcheck disable=SC2034  # Arrays used by render functions
    declare -gA NFTBAN_HEALTH_ISSUES=()
    # shellcheck disable=SC2034  # Arrays used by render functions
    declare -ga NFTBAN_HEALTH_WARNINGS=()
    # shellcheck disable=SC2034  # Arrays used by render functions
    declare -ga NFTBAN_HEALTH_ERRORS=()
    # v1.242: checks whose HEALTH_UNKNOWN is expected on a healthy host (space-separated names).
    # The check that returns it adds its own name; every other unknown is "not checked".
    NFTBAN_HEALTH_UNKNOWN_EXPECTED=""

    # Load report modules (orchestrate, don't duplicate!)
    local lib_dir="${NFTBAN_LIB_DIR}"

    # Load module report
    if ! declare -f nftban_module_report_summary >/dev/null 2>&1; then
        if [[ -f "${lib_dir}/core/nftban_report_module.sh" ]]; then
            source "${lib_dir}/core/nftban_report_module.sh" 2>/dev/null || true
        fi
    fi

    # Load FHS report
    if ! declare -f nftban_fhs_report_summary >/dev/null 2>&1; then
        if [[ -f "${lib_dir}/core/nftban_report_fhs.sh" ]]; then
            source "${lib_dir}/core/nftban_report_fhs.sh" 2>/dev/null || true
        fi
    fi

    # Load distro config module for cross-distro compatibility
    if ! declare -f nftban_distro_get_service >/dev/null 2>&1; then
        if [[ -f "${lib_dir}/lib/nftban_distro_config.sh" ]]; then
            source "${lib_dir}/lib/nftban_distro_config.sh" 2>/dev/null || true
        fi
    fi

    # Load services report
    if ! declare -f nftban_services_report_summary >/dev/null 2>&1; then
        if [[ -f "${lib_dir}/core/nftban_report_services.sh" ]]; then
            source "${lib_dir}/core/nftban_report_services.sh" 2>/dev/null || true
        fi
    fi

    return 0
}

# =============================================================================
# LOAD HEALTH CHECK LIBRARIES
# =============================================================================

# Load health check functions
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks.sh" || return 1
fi

# Load health fix functions
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_fixes.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_fixes.sh" || return 1
fi

# Load health render functions
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_render.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_render.sh" || return 1
fi

# =============================================================================
# INSTALLATION VERIFICATION
# =============================================================================

# _nftban_health_fmt_age <seconds> — "3d 4h", "2h 5min", "7min", "40s".
_nftban_health_fmt_age() {
    local s="${1:-0}"
    if (( s >= 86400 )); then printf '%dd %dh' $((s / 86400)) $((s % 86400 / 3600))
    elif (( s >= 3600 )); then printf '%dh %dmin' $((s / 3600)) $((s % 3600 / 60))
    elif (( s >= 60 )); then printf '%dmin' $((s / 60))
    else printf '%ds' "$s"
    fi
}

nftban_health_verify_installation() {
    # Comprehensive installation verification
    # Returns: 0=COMPLETE, 1=INCOMPLETE (warnings), 2=BROKEN (errors)
    # Args: $1 = verbose (0=summary, 1=detailed)

    local verbose="${1:-0}"
    local status=0
    local missing_required=()
    local missing_optional=()

    echo ""
    echo "NFTBan Installation Verification"
    echo "════════════════════════════════════════════════════════════════"
    echo ""

    # ─────────────────────────────────────────────────────────────────────
    # 1. REQUIRED TIMERS
    # ─────────────────────────────────────────────────────────────────────
    echo "REQUIRED TIMERS"
    echo "───────────────────────────────────────────────────────────────"

    local -a required_timers=(
        "nftban-maintenance.timer"      # CRITICAL: SSH/IP lockout prevention
        "nftban-health.timer"           # Health checks
        "nftban-core-feeds.timer"       # Threat feeds
        "nftban-core-geoip.timer"       # GeoIP updates
        "nftban-queue.timer"            # Ban queue
        "nftban-watchdog.timer"         # System monitoring
        "nftban-unified-exporter.timer" # Unified metrics export
    )

    local -A timer_desc=(
        ["nftban-maintenance.timer"]="SSH/IP lockout prevention (CRITICAL)"
        ["nftban-health.timer"]="Health checks and auto-heal"
        ["nftban-core-feeds.timer"]="Threat feeds sync"
        ["nftban-core-geoip.timer"]="GeoIP database updates"
        ["nftban-queue.timer"]="Ban queue processing"
        ["nftban-watchdog.timer"]="System resource monitoring"
        ["nftban-unified-exporter.timer"]="Unified metrics export"
    )

    local timer_ok=0
    local timer_missing=0
    # v1.239 BUG-HEALTH-REQUIRED-TIMERS-CHECKS-UNIT-STATE-ONLY: an active timer
    # proves nothing about its work. For each timer counted OK below, the
    # service it triggers (the timer's own Unit=) is read once: last result and
    # last start. Stale bound = 3x the timer's own interval (OnUnitActiveSec /
    # OnUnitInactiveSec, or next elapse - last trigger for OnCalendar timers).
    # Unreadable state is UNKNOWN, never OK. Findings go to work_warnings (rc 1).
    local -a work_warnings=()
    local timer_counted=0 t_show="" s_show="" line="" t_unit="" t_span="" t_next="" t_last=""
    local s_load="" s_active="" s_result="" s_status="" s_start="" s_since=""
    local every_s="" now_s="" start_s="" age_s="" next_s="" last_s=""
    local re_span='OnUnit(Active|Inactive)USec=([^;]+);'

    for timer in "${required_timers[@]}"; do
        timer_counted=0
        if systemctl list-unit-files "$timer" --no-legend 2>/dev/null | grep -q "^$timer"; then
            # HLT-04: a failed-but-enabled unit must NOT pass as OK. Check
            # is-failed FIRST so a failed timer is recorded as broken (status=2),
            # not swallowed by the "ENABLED (stopped)" branch below.
            if systemctl is-failed --quiet "$timer" 2>/dev/null; then
                printf "  ✖ %-30s FAILED\n" "$timer"
                missing_required+=("Timer: $timer FAILED (${timer_desc[$timer]})")
                timer_missing=$((timer_missing + 1))
            elif systemctl is-active --quiet "$timer" 2>/dev/null; then
                printf "  ✔ %-30s ACTIVE\n" "$timer"
                timer_ok=$((timer_ok + 1))
                timer_counted=1
            elif systemctl is-enabled --quiet "$timer" 2>/dev/null; then
                printf "  ⚠ %-30s ENABLED (stopped)\n" "$timer"
                timer_ok=$((timer_ok + 1))
                timer_counted=1
            else
                printf "  ✖ %-30s DISABLED\n" "$timer"
                missing_required+=("Timer: $timer (${timer_desc[$timer]})")
                timer_missing=$((timer_missing + 1))
            fi
        else
            printf "  ✖ %-30s NOT INSTALLED\n" "$timer"
            missing_required+=("Timer: $timer (${timer_desc[$timer]})")
            timer_missing=$((timer_missing + 1))
        fi
        [[ $timer_counted -eq 1 ]] || continue

        # ── The work behind the timer (one show per unit) ──
        t_unit="" t_span="" t_next="" t_last="" s_load="" s_active="" s_result="" s_status="" s_start="" s_since=""
        t_show=$(LC_ALL=C TZ=UTC systemctl show "$timer" -p Unit -p TimersMonotonic \
            -p NextElapseUSecRealtime -p LastTriggerUSec 2>/dev/null) || t_show=""
        while IFS= read -r line; do
            case "$line" in
                Unit=*) t_unit="${line#Unit=}" ;;
                NextElapseUSecRealtime=*) t_next="${line#NextElapseUSecRealtime=}" ;;
                LastTriggerUSec=*) t_last="${line#LastTriggerUSec=}" ;;
                TimersMonotonic=*)
                    if [[ "$line" =~ $re_span ]]; then
                        t_span="${BASH_REMATCH[2]}"
                    fi ;;
            esac
        done <<< "$t_show"
        if [[ -n "$t_unit" ]]; then
            s_show=$(LC_ALL=C TZ=UTC systemctl show "$t_unit" -p LoadState -p ActiveState \
                -p Result -p ExecMainStatus -p ExecMainStartTimestamp -p InactiveExitTimestamp 2>/dev/null) || s_show=""
            while IFS= read -r line; do
                case "$line" in
                    LoadState=*) s_load="${line#LoadState=}" ;;
                    ActiveState=*) s_active="${line#ActiveState=}" ;;
                    Result=*) s_result="${line#Result=}" ;;
                    ExecMainStatus=*) s_status="${line#ExecMainStatus=}" ;;
                    ExecMainStartTimestamp=*) s_start="${line#ExecMainStartTimestamp=}" ;;
                    InactiveExitTimestamp=*) s_since="${line#InactiveExitTimestamp=}" ;;
                esac
            done <<< "$s_show"
        fi
        if [[ -z "$t_unit" || "$s_load" != "loaded" || -z "$s_result" ]]; then
            printf "      ? %s last run: UNKNOWN (cannot read its state)\n" "${t_unit:-${timer%.timer}.service}"
            printf "        Check: systemctl status %s\n" "${t_unit:-${timer%.timer}.service}"
            work_warnings+=("${t_unit:-${timer%.timer}.service}: last run UNKNOWN")
            continue
        fi
        case "$s_active" in
            activating|active|reloading)
                now_s=$(date +%s)
                if [[ "$s_since" == *[0-9]* ]] && start_s=$(LC_ALL=C TZ=UTC date -d "$s_since" +%s 2>/dev/null) && (( now_s >= start_s )); then
                    printf "      ✔ %s is running now, for %s\n" "$t_unit" "$(_nftban_health_fmt_age $((now_s - start_s)))"
                else
                    printf "      ? %s is running now, for how long is UNKNOWN\n" "$t_unit"
                fi
                continue ;;
        esac
        if [[ "$s_result" != "success" ]]; then
            printf "      ⚠ %s last run FAILED (result %s, exit status %s)\n" "$t_unit" "$s_result" "${s_status:-?}"
            printf "        Check: journalctl -u %s -n 20\n" "$t_unit"
            work_warnings+=("$t_unit: last run FAILED ($s_result)")
            continue
        fi
        if [[ -z "$s_start" || "$s_start" == "n/a" ]]; then
            printf "      ○ %s not run yet\n" "$t_unit"
            continue
        fi
        # Interval from the timer itself: the recurring monotonic span, else the
        # calendar distance between its last and its next elapse.
        every_s=""
        if [[ -n "$t_span" ]]; then
            every_s=$(awk '{ n = 0
                for (i = 1; i <= NF; i++) {
                    if (!match($i, /^[0-9.]+/)) { print ""; exit }
                    v = substr($i, 1, RLENGTH); u = substr($i, RLENGTH + 1)
                    m = -1
                    if (u == "us") m = 0.000001; if (u == "ms") m = 0.001; if (u == "s") m = 1
                    if (u == "min") m = 60; if (u == "h") m = 3600; if (u == "d") m = 86400
                    if (u == "w") m = 604800; if (u == "month") m = 2629800; if (u == "y") m = 31557600
                    if (m < 0) { print ""; exit }
                    n += v * m }
                printf "%d\n", n }' <<< "$t_span")
        elif [[ -n "$t_next" && "$t_next" != "n/a" && -n "$t_last" && "$t_last" != "n/a" ]]; then
            next_s=$(LC_ALL=C date -d "$t_next" +%s 2>/dev/null) || next_s=""
            last_s=$(LC_ALL=C date -d "$t_last" +%s 2>/dev/null) || last_s=""
            if [[ -n "$next_s" && -n "$last_s" ]]; then every_s=$((next_s - last_s)); fi
        fi
        now_s=$(date +%s)
        start_s=$(LC_ALL=C date -d "$s_start" +%s 2>/dev/null) || start_s=""
        if [[ -z "$start_s" || ! "$every_s" =~ ^[0-9]+$ ]] || (( every_s <= 0 )); then
            printf "      ? %s last ran at %s; age check UNKNOWN (cannot read the timer interval)\n" "$t_unit" "$s_start"
            printf "        Check: systemctl list-timers %s\n" "$timer"
            work_warnings+=("$t_unit: age UNKNOWN")
            continue
        fi
        age_s=$((now_s - start_s))
        if (( age_s < 0 )); then age_s=0; fi
        if (( age_s > 3 * every_s )); then
            printf "      ⚠ %s last ran %s ago (runs every %s)\n" "$t_unit" \
                "$(_nftban_health_fmt_age "$age_s")" "$(_nftban_health_fmt_age "$every_s")"
            printf "        Check: journalctl -u %s -n 20\n" "$t_unit"
            work_warnings+=("$t_unit: last ran $(_nftban_health_fmt_age "$age_s") ago")
        else
            printf "      ✔ %s last run OK, %s ago\n" "$t_unit" "$(_nftban_health_fmt_age "$age_s")"
        fi
    done

    echo ""
    printf "  Summary: %d/%d timers OK\n" "$timer_ok" "${#required_timers[@]}"
    if [[ ${#work_warnings[@]} -gt 0 ]]; then
        printf "  Timer work: %d warning(s)\n" "${#work_warnings[@]}"
    fi
    echo ""

    # ─────────────────────────────────────────────────────────────────────
    # 2. REQUIRED SERVICES
    # ─────────────────────────────────────────────────────────────────────
    echo "REQUIRED SERVICES"
    echo "───────────────────────────────────────────────────────────────"

    local -a required_services=(
        "nftables.service"
        "nftband.service"
    )

    local -a optional_services=(
        "nftban-login-monitor.service"
        "nftban-suricata.service"
    )

    local -a optional_binaries=()

    local svc_ok=0
    local svc_missing=0

    for svc in "${required_services[@]}"; do
        if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "^$svc"; then
            # HLT-04: a failed-but-enabled service must NOT pass as OK. Check
            # is-failed FIRST so a failed service is recorded as broken
            # (status=2), not swallowed by the "ENABLED (stopped)" branch below.
            if systemctl is-failed --quiet "$svc" 2>/dev/null; then
                printf "  ✖ %-30s FAILED\n" "$svc"
                missing_required+=("Service: $svc FAILED")
                svc_missing=$((svc_missing + 1))
            elif systemctl is-active --quiet "$svc" 2>/dev/null; then
                printf "  ✔ %-30s ACTIVE\n" "$svc"
                svc_ok=$((svc_ok + 1))
            elif systemctl is-enabled --quiet "$svc" 2>/dev/null; then
                printf "  ⚠ %-30s ENABLED (stopped)\n" "$svc"
                svc_ok=$((svc_ok + 1))
            else
                printf "  ✖ %-30s DISABLED\n" "$svc"
                missing_required+=("Service: $svc")
                svc_missing=$((svc_missing + 1))
            fi
        else
            printf "  ✖ %-30s NOT INSTALLED\n" "$svc"
            missing_required+=("Service: $svc")
            svc_missing=$((svc_missing + 1))
        fi
    done

    echo ""
    printf "  Summary: %d/%d services OK\n" "$svc_ok" "${#required_services[@]}"
    echo ""

    # ─────────────────────────────────────────────────────────────────────
    # 3. REQUIRED BINARIES (using distro config paths)
    # ─────────────────────────────────────────────────────────────────────
    echo "REQUIRED BINARIES"
    echo "───────────────────────────────────────────────────────────────"

    # Load distro config for correct paths
    if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_distro_config.sh" ]]; then
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_distro_config.sh" 2>/dev/null || true
        nftban_distro_load 2>/dev/null || true
    fi

    # Required binaries - check using command -v for distro independence
    local -a required_bins=(
        "nftban"
        "nft"
        "jq"
        "curl"
        "systemctl"
    # Optional binaries - reserved for future validation
    # required_bins consumed in loop below
    # shellcheck disable=SC2034
    )

    # shellcheck disable=SC2034  # Reserved for optional binary checks
    local -a optional_bins=(
        "nftban-core"
        "suricata"
    )

    local bin_ok=0
    local bin_missing=0
    local total_required=${#required_bins[@]}

    for name in "${required_bins[@]}"; do
        local bin_path=""

        # Try distro config path first
        if [[ -n "${DISTRO_PATHS[$name]:-}" ]] && [[ -x "${DISTRO_PATHS[$name]}" ]]; then
            bin_path="${DISTRO_PATHS[$name]}"
            printf "  ✔ %-15s OK (%s)\n" "$name" "$bin_path"
            bin_ok=$((bin_ok + 1))
        elif command -v "$name" &>/dev/null; then
            bin_path=$(command -v "$name")
            printf "  ✔ %-15s OK (%s)\n" "$name" "$bin_path"
            bin_ok=$((bin_ok + 1))
        else
            printf "  ✖ %-15s MISSING\n" "$name"
            missing_required+=("Binary: $name")
            bin_missing=$((bin_missing + 1))
        fi
    done

    echo ""
    printf "  Summary: %d/%d binaries OK\n" "$bin_ok" "$total_required"
    echo ""

    # ─────────────────────────────────────────────────────────────────────
    # 4. REQUIRED DIRECTORIES
    # ─────────────────────────────────────────────────────────────────────
    echo "REQUIRED DIRECTORIES"
    echo "───────────────────────────────────────────────────────────────"

    local -a required_dirs=(
        "${NFTBAN_CONFIG_DIR:-/etc/nftban}"
        "${NFTBAN_LIB_DIR:-/usr/lib/nftban}"
        "${NFTBAN_DATA_DIR:-/var/lib/nftban}"
        "${NFTBAN_LOG_DIR:-/var/log/nftban}"
        "${NFTBAN_RUN_DIR:-/run/nftban}"
    )

    local dir_ok=0
    local dir_missing=0

    for dir in "${required_dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            printf "  ✔ %-30s OK\n" "$dir"
            dir_ok=$((dir_ok + 1))
        else
            printf "  ✖ %-30s MISSING\n" "$dir"
            missing_required+=("Directory: $dir")
            dir_missing=$((dir_missing + 1))
        fi
    done

    echo ""
    printf "  Summary: %d/%d directories OK\n" "$dir_ok" "${#required_dirs[@]}"
    echo ""

    # ─────────────────────────────────────────────────────────────────────
    # 5. REQUIRED CONFIG FILES
    # ─────────────────────────────────────────────────────────────────────
    echo "REQUIRED CONFIG FILES"
    echo "───────────────────────────────────────────────────────────────"

    local -a required_configs=(
        "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf"
        "${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d/00-system.conf"
        "${NFTBAN_CONFIG_DIR:-/etc/nftban}/ports.d/00-ssh.conf"
    )

    local cfg_ok=0
    local cfg_missing=0

    for cfg in "${required_configs[@]}"; do
        if [[ -f "$cfg" ]]; then
            printf "  ✔ %-40s OK\n" "$cfg"
            cfg_ok=$((cfg_ok + 1))
        else
            printf "  ✖ %-40s MISSING\n" "$cfg"
            missing_required+=("Config: $cfg")
            cfg_missing=$((cfg_missing + 1))
        fi
    done

    echo ""
    printf "  Summary: %d/%d config files OK\n" "$cfg_ok" "${#required_configs[@]}"
    echo ""

    # ─────────────────────────────────────────────────────────────────────
    # 6. OPTIONAL COMPONENTS
    # ─────────────────────────────────────────────────────────────────────
    if [[ $verbose -eq 1 ]]; then
        echo "OPTIONAL COMPONENTS"
        echo "───────────────────────────────────────────────────────────────"

        for svc in "${optional_services[@]}"; do
            if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "^$svc"; then
                if systemctl is-active --quiet "$svc" 2>/dev/null; then
                    printf "  ✔ %-30s ACTIVE\n" "$svc"
                else
                    printf "  ○ %-30s INSTALLED (inactive)\n" "$svc"
                fi
            else
                printf "  ○ %-30s NOT INSTALLED\n" "$svc"
                missing_optional+=("$svc")
            fi
        done

        for bin in "${optional_binaries[@]}"; do
            if [[ -x "$bin" ]]; then
                printf "  ✔ %-30s OK\n" "$bin"
            else
                printf "  ○ %-30s NOT INSTALLED\n" "$bin"
                missing_optional+=("$bin")
            fi
        done
        echo ""
    fi

    # ─────────────────────────────────────────────────────────────────────
    # SUMMARY
    # ─────────────────────────────────────────────────────────────────────
    echo "════════════════════════════════════════════════════════════════"

    if [[ ${#missing_required[@]} -eq 0 ]]; then
        echo "✔ INSTALLATION COMPLETE"
        echo ""
        echo "All required components are installed and configured."
        status=0
    else
        echo "✖ INSTALLATION INCOMPLETE"
        echo ""
        echo "Missing required components (${#missing_required[@]}):"
        for item in "${missing_required[@]}"; do
            echo "  - $item"
        done
        echo ""
        # v1.241 UX-13d: name the narrow repair per kind instead of a bare 'health fix'
        # (target 'all' also disables other firewalls and changes many areas).
        echo "To fix, by kind:"
        echo "  Service/Timer (stopped):  nftban health fix services"
        echo "  Directory:                nftban health fix directories"
        echo "  Binary/Config/not installed: reinstall the nftban package (as root)"
        status=2
    fi

    if [[ ${#work_warnings[@]} -gt 0 ]]; then
        echo ""
        echo "⚠ Timer work warnings (${#work_warnings[@]}); see the REQUIRED TIMERS lines above:"
        for item in "${work_warnings[@]}"; do
            echo "  - $item"
        done
        [[ $status -eq 0 ]] && status=1
    fi

    if [[ ${#missing_optional[@]} -gt 0 && $verbose -eq 1 ]]; then
        echo ""
        echo "Optional components not installed (${#missing_optional[@]}):"
        for item in "${missing_optional[@]}"; do
            echo "  - $item"
        done
    fi

    echo "════════════════════════════════════════════════════════════════"
    echo ""

    return $status
}

# =============================================================================
# MAIN HEALTH CHECK FUNCTION
# =============================================================================

# _nftban_health_derive_counts — v1.235: the counts and the NAMES of the checks
# behind them, derived from NFTBAN_HEALTH_RESULTS[] (ground truth, v1.24.1: many
# checks return 0 while recording a WARNING/ERROR in the array). Exports
# NFTBAN_HEALTH_{ERROR,WARNING}_COUNT, NFTBAN_HEALTH_TOTAL_CHECKS and
# NFTBAN_HEALTH_{WARNING,ERROR}_NAMES (sorted, space-separated) for the one-line
# renderers (brief), which used to guess a cause instead.
# v1.242: also NFTBAN_HEALTH_UNKNOWN_COUNT (all checks without a result),
# NFTBAN_HEALTH_NOTCHECKED_COUNT and _NAMES (those that are not expected: a protection that is in
# use was not checked; a check of a disabled one returns OK or DISABLED, never UNKNOWN).
_nftban_health_derive_counts() {
    local derived_errors=0 derived_warnings=0 derived_total=0 derived_unknown=0 _rk
    local -a _warn_names=() _err_names=() _nc_names=()
    for _rk in "${!NFTBAN_HEALTH_RESULTS[@]}"; do
        derived_total=$((derived_total + 1))
        case "${NFTBAN_HEALTH_RESULTS[$_rk]}" in
            2|3) derived_errors=$((derived_errors + 1)); _err_names+=("$_rk") ;;
            1)   derived_warnings=$((derived_warnings + 1)); _warn_names+=("$_rk") ;;
            6)   derived_unknown=$((derived_unknown + 1))
                 [[ " ${NFTBAN_HEALTH_UNKNOWN_EXPECTED:-} " == *" $_rk "* ]] || _nc_names+=("$_rk") ;;
        esac
    done
    local _w _e
    _w="$(printf '%s\n' "${_warn_names[@]+"${_warn_names[@]}"}" | sort | tr '\n' ' ')"
    _e="$(printf '%s\n' "${_err_names[@]+"${_err_names[@]}"}" | sort | tr '\n' ' ')"
    export NFTBAN_HEALTH_ERROR_COUNT=$derived_errors
    export NFTBAN_HEALTH_WARNING_COUNT=$derived_warnings
    export NFTBAN_HEALTH_TOTAL_CHECKS=$derived_total
    _w="${_w# }"; _e="${_e# }"
    export NFTBAN_HEALTH_WARNING_NAMES="${_w% }"
    export NFTBAN_HEALTH_ERROR_NAMES="${_e% }"
    export NFTBAN_HEALTH_UNKNOWN_COUNT=$derived_unknown
    export NFTBAN_HEALTH_NOTCHECKED_COUNT=${#_nc_names[@]}
    _e="$(printf '%s\n' "${_nc_names[@]+"${_nc_names[@]}"}" | sort | tr '\n' ' ')"; _e="${_e# }"
    export NFTBAN_HEALTH_NOTCHECKED_NAMES="${_e% }"
}

# v1.242: rc 0 when an nftban table is loaded, and also when the tables cannot be listed.
_nftban_health_table_loaded() {
    local t
    t=$(nft list tables 2>/dev/null) || return 0
    [[ $'\n'"$t"$'\n' == *" nftban"$'\n'* ]]
}

# _nftban_health_run_if_on NAME [ARGS] (v1.242): runs nftban_health_check_NAME. While NFTBan is switched
# off its rules, daemon and timers are absent by choice: the check is DISABLED, with that reason. It is
# never OK, and it is no error.
_nftban_health_run_if_on() {
    local name="$1"; shift
    if [[ "${_NFTBAN_HEALTH_OFF:-0}" == 1 ]]; then
        NFTBAN_HEALTH_RESULTS["$name"]=$HEALTH_DISABLED
        NFTBAN_HEALTH_ISSUES["$name"]="not evaluated: NFTBan is switched off"
        return 0
    fi
    "nftban_health_check_$name" "$@"
}

nftban_health_check_all() {
    # Run all health checks and collect results
    # Args: $1 = auto_heal (1 to auto-fix, 0 to just report)
    # Returns: 0=OK, 1=warnings, 2=errors

    local auto_heal="${1:-0}"
    local result=0
    local errors=0
    local warnings=0

    # Initialize health state
    nftban_health_init

    # v1.19.20 FIX: Added || true to all ((var++)) to prevent set -e failures
    # v1.242: these checks read the rules, the daemon and the timers of a running NFTBan.
    local _NFTBAN_HEALTH_OFF=0
    if declare -F nftban_switched_off >/dev/null 2>&1 && nftban_switched_off && ! _nftban_health_table_loaded; then
        _NFTBAN_HEALTH_OFF=1
    fi
    # Read by the renderers: nothing wrong was found, but nothing protects either.
    export NFTBAN_HEALTH_SWITCHED_OFF=$_NFTBAN_HEALTH_OFF

    # The one long part of health brief, summary, diagnostics, nagios and status --json.
    local _progress=0
    if declare -F nftban_progress_start >/dev/null 2>&1; then nftban_progress_start "health checks" && _progress=1; fi

    # Run core checks
    nftban_health_check_binaries || { ((errors++)) || true; }
    nftban_health_check_binary_integrity || { ((errors++)) || true; }
    nftban_health_check_paths || { ((errors++)) || true; }
    nftban_health_check_permissions || { ((warnings++)) || true; }
    nftban_health_check_auditor_acls "$auto_heal" || { ((warnings++)) || true; }
    nftban_health_check_config || { ((warnings++)) || true; }
    nftban_health_check_nftban_bin || { ((errors++)) || true; }
    nftban_health_check_queue_processor "$auto_heal" || { ((errors++)) || true; }
    nftban_health_check_resources || { ((warnings++)) || true; }

    # Run security checks
    _nftban_health_run_if_on nftables_security || { ((warnings++)) || true; }
    _nftban_health_run_if_on set_sizes || { ((warnings++)) || true; }
    _nftban_health_run_if_on limiter_capacity || { [[ $? -eq 6 ]] || ((warnings++)) || true; }   # 6 = UNKNOWN
    _nftban_health_run_if_on conflicting_firewalls || { ((warnings++)) || true; }
    _nftban_health_run_if_on ruleset_fingerprint || { ((warnings++)) || true; }
    nftban_health_check_immutable_flags || { ((warnings++)) || true; }
    nftban_health_check_ssh_port "$auto_heal" || { ((warnings++)) || true; }
    nftban_health_check_systemd_hardening || { ((warnings++)) || true; }
    nftban_health_check_memory_protection || { ((warnings++)) || true; }
    nftban_health_check_boot_safety || { [[ $? -eq 6 ]] || ((errors++)) || true; }   # 6 = UNKNOWN
    _nftban_health_run_if_on portscan_placement || { ((warnings++)) || true; }
    _nftban_health_run_if_on module_jump_placement || { ((errors++)) || true; }
    # v1.240: HEALTH_DISABLED (5) = penalty ladder not deployed; not a warning.
    _nftban_health_run_if_on ddos_penalty_ladder || {
        [[ $? -eq 5 ]] || { ((warnings++)) || true; }
    }
    _nftban_health_run_if_on anchor_integrity || { ((errors++)) || true; }
    _nftban_health_run_if_on kernel_parity || { ((errors++)) || true; }
    _nftban_health_run_if_on firewall_transition || { ((errors++)) || true; }
    _nftban_health_run_if_on forward_egress || { ((warnings++)) || true; }
    _nftban_health_run_if_on forward_route_subnet || { ((warnings++)) || true; }
    _nftban_health_run_if_on forward_wan_internal || { ((warnings++)) || true; }
    _nftban_health_run_if_on forward_hostzone_whitelist || { ((warnings++)) || true; }

    # Run service checks
    nftban_health_check_services || { ((warnings++)) || true; }
    _nftban_health_run_if_on daemon "$auto_heal" || { ((errors++)) || true; }
    _nftban_health_run_if_on timers "$auto_heal" || { ((warnings++)) || true; }
    nftban_health_check_protection || { [[ $? -eq 6 ]] || ((warnings++)) || true; }   # 6 = UNKNOWN
    nftban_health_check_maintenance_lock "$auto_heal" || { [[ $? -eq 6 ]] || ((warnings++)) || true; }   # 6 = UNKNOWN
    # v1.231.0 (P1S-D): the check now returns HEALTH_DISABLED (5) for "not
    # evaluated" — daemon inactive, or the Go LoginMon gate is off. That is not
    # an IPC error and must not be counted as one; a genuinely unreadable gate
    # returns HEALTH_WARNING (1) instead, which still lands in this branch.
    _nftban_health_run_if_on login_monitor_ipc || {
        [[ $? -eq 5 ]] || { ((errors++)) || true; }
    }
    nftban_health_check_hung_processes "$auto_heal" || { ((warnings++)) || true; }
    nftban_health_check_suricata 2>/dev/null || { ((warnings++)) || true; }
    nftban_health_check_suricata_capture 2>/dev/null || { ((warnings++)) || true; }

    # Run structure validation checks
    nftban_health_check_fhs || { ((warnings++)) || true; }
    _nftban_health_run_if_on nft_schema || { ((errors++)) || true; }
    nftban_health_check_polkit "$auto_heal" || { ((warnings++)) || true; }
    nftban_health_check_registry || { ((warnings++)) || true; }
    nftban_health_check_cli_errors || { ((warnings++)) || true; }

    # Run optional feature checks (don't count as errors)
    nftban_health_check_modules 2>/dev/null || true
    _nftban_health_run_if_on geoip 2>/dev/null || true
    nftban_health_check_geoban 2>/dev/null || true
    nftban_health_check_rbl 2>/dev/null || true
    nftban_health_check_communication 2>/dev/null || true
    nftban_health_check_botguard 2>/dev/null || true
    # v1.241 UX-12: the BotScan check had no caller, so diagnostics, brief, summary, nagios and
    # status --json never saw a malfunctioning BotScan. Disabled is OK.
    # HEALTH_UNKNOWN (no web server, first scan pending) is not a warning.
    nftban_health_check_botscan 2>/dev/null || [[ $? -eq 6 ]] \
        || NFTBAN_HEALTH_WARNINGS+=("BotScan: ${NFTBAN_HEALTH_ISSUES[botscan]:-state could not be evaluated}")
    nftban_health_check_tunnel 2>/dev/null || true
    nftban_health_check_databases 2>/dev/null || true
    _nftban_health_run_if_on metrics 2>/dev/null || true
    nftban_health_check_zabbix 2>/dev/null || true
    nftban_health_check_connectors 2>/dev/null || true
    _nftban_health_run_if_on watchdog 2>/dev/null || true
    # v1.19.20 FIX
    nftban_health_check_portscan_prefix 2>/dev/null || { ((warnings++)) || true; }
    nftban_health_check_v030_helpers 2>/dev/null || true
    nftban_health_check_bash_completion 2>/dev/null || true
    nftban_health_check_pro 2>/dev/null || true

    (( _progress == 0 )) || nftban_progress_end

    # Auto-heal if requested
    if [[ "$auto_heal" == "1" ]] && [[ $errors -gt 0 || $warnings -gt 0 ]]; then
        echo ""
        echo "Running auto-fix..."
        nftban_health_fix_permissions 2>/dev/null || true
        nftban_health_fix_directories 2>/dev/null || true
        nftban_health_fix_services 2>/dev/null || true
        nftban_health_fix_nftables 2>/dev/null || true
        nftban_health_fix_polkit 2>/dev/null || true
        nftban_health_fix_geoip 2>/dev/null || true
        nftban_health_fix_whitelist 2>/dev/null || true
        nftban_health_fix_metrics 2>/dev/null || true
    fi

    # Set return value
    if [[ $errors -gt 0 ]]; then
        result=2
    elif [[ $warnings -gt 0 ]]; then
        result=1
    fi

    # v1.24.1 / v1.235: counts AND names derived from NFTBAN_HEALTH_RESULTS[]
    # (ground truth); see _nftban_health_derive_counts.
    _nftban_health_derive_counts
    if [[ $NFTBAN_HEALTH_ERROR_COUNT -gt 0 ]]; then
        result=2
    elif [[ $NFTBAN_HEALTH_WARNING_COUNT -gt 0 ]]; then
        result=1
    else
        result=0
    fi

    return $result
}

# =============================================================================
# EXPORTS
# =============================================================================

# Export main functions
export -f nftban_health_init
export -f nftban_health_check_all _nftban_health_derive_counts

# Export check functions (from nftban_health_checks.sh)
export -f nftban_health_check_nftables_security
export -f nftban_health_check_conflicting_firewalls
export -f nftban_health_check_ruleset_fingerprint
export -f nftban_health_check_binaries
export -f nftban_health_check_binary_integrity
export -f nftban_health_check_paths
export -f nftban_health_check_permissions
export -f nftban_health_check_auditor_acls
export -f nftban_health_check_services
export -f nftban_health_check_daemon
export -f nftban_health_check_protection
export -f nftban_health_check_modules
export -f nftban_health_check_geoip
export -f nftban_health_check_geoban
export -f nftban_health_check_databases
export -f nftban_health_check_config
export -f nftban_health_check_registry
export -f nftban_health_check_metrics
export -f nftban_health_check_zabbix
export -f nftban_health_check_connectors
export -f nftban_health_check_pro
export -f nftban_health_check_rbl
export -f nftban_health_check_botguard
export -f nftban_health_check_tunnel
export -f nftban_health_check_timers
export -f nftban_health_check_fhs
export -f nftban_health_check_nft_schema
export -f nftban_health_check_polkit
export -f nftban_health_check_boot_safety
export -f nftban_health_should_alert

# Export fix functions (from nftban_health_fixes.sh)
export -f nftban_health_fix_permissions
export -f nftban_health_fix_directories
export -f nftban_health_fix_services
export -f _nftban_health_fix_stale_pid_file
export -f nftban_health_fix_geoip
export -f nftban_health_fix_whitelist
export -f nftban_health_fix_metrics
export -f nftban_health_fix_nftables
export -f nftban_health_fix_polkit
export -f nftban_health_fix_registry

# Export render functions (from nftban_health_render.sh)
export -f nftban_health_render_terminal
export -f nftban_health_render_summary
export -f nftban_health_render_json

# Export installation verification
export -f nftban_health_verify_installation
