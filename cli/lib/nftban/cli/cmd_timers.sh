#!/usr/bin/env bash
# =============================================================================
# NFTBan - Timers Management CLI Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cmd_timers"
# meta:type="cli"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-10-26"
# meta:description="Manage systemd timers for automated tasks"
# meta:input="Subcommand (status, enable, disable)"
# meta:output="Timer status and management results"
# meta:depends="systemd"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-*.timer"
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${NFTBAN_CMD_TIMERS_LOADED:-}" ]] && return 0
NFTBAN_CMD_TIMERS_LOADED="true"

# Load required modules
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/service_control.sh" || return 1
# v1.19.20 FIX (B2, B4): Load nftban_service_control.sh for nftban_timer_is_active()
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_service_control.sh" || return 1

# =============================================================================
# CONFIGURATION
# =============================================================================

# All NFTBan timers (in priority order)
readonly NFTBAN_TIMERS=(
    "nftban-health.timer"
    "nftban-maintenance.timer"
    "nftban-unified-exporter.timer"
    "nftban-core-geoip.timer"
    "nftban-core-feeds.timer"
    "nftban-queue.timer"
    # v1.241 row 510: nftban-suricata-update.timer is not listed. It was retired in v1.228.2
    # (build/deprecated-units.yaml, stop_disable_remove) and is not shipped, so it always read
    # "NOT INSTALLED" and was counted as missing.
    "nftban-snapshot.timer"
    "nftban-update-check.timer"
    "nftban-update-apply.timer"
    "nftban-watchdog.timer"
    "nftban-rbl-check.timer"
    "nftban-pro-license.timer"
    "nftban-pro-inventory.timer"
    "nftban-pro-health.timer"
    # TMR-02: previously-omitted shipped timers (install/systemd/*.timer)
    "nftban-botscan.timer"
    "nftban-community-stats.timer"
    "nftban-rebuild-recovery.timer"
    "nftban-report-daily.timer"
    "nftban-soak.timer"
    "nftban-tunnel.timer"
    # v1.241 R2 (BUG-CMD-TIMERS-STATUS-OMITS-BOTSCAN-COLLECTOR-AND-GEOBAN-REFRESH): shipped but unlisted
    "nftban-botscan-collector.timer"
    "nftban-geoban-refresh.timer"
)

# Timer descriptions
declare -gA TIMER_DESC=(
    ["nftban-health.timer"]="System health checks and auto-heal"
    ["nftban-maintenance.timer"]="SSH/IP monitoring, trend data (every 15m)"
    ["nftban-unified-exporter.timer"]="Unified metrics collection and export"
    ["nftban-core-geoip.timer"]="GeoIP database updates"
    ["nftban-core-feeds.timer"]="Threat feed synchronization"
    ["nftban-queue.timer"]="Ban queue processing (every 5m)"
    ["nftban-snapshot.timer"]="Config/state snapshot creation"
    ["nftban-update-check.timer"]="Daily update check (03:30 AM)"
    ["nftban-update-apply.timer"]="Weekly auto-update apply (Sunday 4:00 AM)"
    ["nftban-watchdog.timer"]="System watchdog (every 120s)"
    ["nftban-rbl-check.timer"]="RBL check (every 12h)"
    ["nftban-pro-license.timer"]="Pro license validation (every 6h)"
    ["nftban-pro-inventory.timer"]="Pro daily inventory (04:00)"
    ["nftban-pro-health.timer"]="Pro health report (every 5m)"
    ["nftban-botscan.timer"]="Bot scanner sweep"
    ["nftban-community-stats.timer"]="Anonymous community stats submission"
    ["nftban-rebuild-recovery.timer"]="Deferred firewall rebuild recovery"
    ["nftban-report-daily.timer"]="Daily report generation"
    ["nftban-soak.timer"]="Soak validation run"
    ["nftban-tunnel.timer"]="Tunnel suspicion scan"
    ["nftban-botscan-collector.timer"]="BotScan read-authority collector (every 5m)"
    ["nftban-geoban-refresh.timer"]="GeoBan country CIDR refresh (weekly, Mon 03:30)"
)

# v1.241 (row 511): timer class. Source: the installer's classification,
# internal/installer/services/timers.go:
#   core    = coreTimers     (the installer enables them; one that is off is a problem)
#   panel   = optionalTimers (BotScan; enabled by the installer when installed)
#   opt-in  = never enabled by the installer; on only by the operator's choice
#   other   = shipped, enabled by its own module or by the operator
# Parity with the Go lists: internal/installer/services/timers_class_parity_v1241_test.go.
# -g: this file is also sourced on demand from inside functions (cmd_status, cmd_system);
# a plain `declare -A` there would make the map local to the caller.
declare -gA TIMER_CLASS=(
    ["nftban-maintenance.timer"]="core"
    ["nftban-health.timer"]="core"
    ["nftban-unified-exporter.timer"]="core"
    ["nftban-core-geoip.timer"]="core"
    ["nftban-core-feeds.timer"]="core"
    ["nftban-watchdog.timer"]="core"
    ["nftban-queue.timer"]="core"
    ["nftban-geoban-refresh.timer"]="core"
    ["nftban-botscan.timer"]="panel"
    ["nftban-botscan-collector.timer"]="panel"
    ["nftban-update-check.timer"]="opt-in"
    ["nftban-update-apply.timer"]="opt-in"
    ["nftban-community-stats.timer"]="opt-in"
    ["nftban-pro-inventory.timer"]="opt-in"
    ["nftban-pro-health.timer"]="opt-in"
    ["nftban-pro-license.timer"]="opt-in"
    ["nftban-soak.timer"]="opt-in"
    ["nftban-rbl-check.timer"]="other"
    ["nftban-rebuild-recovery.timer"]="other"
    ["nftban-report-daily.timer"]="other"
    ["nftban-snapshot.timer"]="other"
    ["nftban-tunnel.timer"]="other"
)

# nftban_timer_class <timer>: core | panel | opt-in | other
nftban_timer_class() {
    printf '%s' "${TIMER_CLASS[$1]:-other}"
}

# The timer list grouped by class, for `timers enable|disable` without a timer.
_timers_list_by_class() {
    local cls label t
    for cls in core panel opt-in other; do
        case "$cls" in
            core)   label="Core (enabled by the installer)" ;;
            panel)  label="Panel-dependent (BotScan)" ;;
            opt-in) label="Opt-in (off unless you enable it)" ;;
            other)  label="Other" ;;
        esac
        echo "  ${label}:"
        for t in "${NFTBAN_TIMERS[@]}"; do
            [[ "$(nftban_timer_class "$t")" == "$cls" ]] || continue
            printf '    %-32s %s\n' "$t" "${TIMER_DESC[$t]:-}"
        done
    done
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Check if timer exists
timer_exists() {
    local timer="$1"
    systemctl list-unit-files "$timer" --no-legend 2>/dev/null | grep -q "^$timer"
}

# v1.241 (row 1276): enabling or disabling a unit needs root. The polkit rules let an operator
# start and stop the listed units, but systemd does not name the unit when it asks for an
# enable, so the per-unit list cannot allow it. Say so instead of only "Failed".
_timer_unit_file_change_hint() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        echo "   Permission: your account may start and stop this timer, not enable or disable it. From a root shell: nftban timers $1 $2"
    else
        echo "   Check: systemctl status $2"
    fi
    return 0
}

# v1.241: a timer's systemd enablement. nftban_service_is_enabled is the MODULE switch
# reader: for any name it does not know (every timer) it returns 0, so `timers status`
# reported every timer as enabled and `timers enable <timer>` answered "already enabled"
# without enabling it (seen on an installed v1.240.0: soak/update-apply disabled in systemd,
# "enabled": true in `timers status --json`).
_timer_is_enabled() {
    systemctl is-enabled --quiet "$1" 2>/dev/null
}

# Note: Timer status functions are provided by nftban_service_control.sh:
#   - nftban_timer_is_active(timer) - check if timer is active
#   - nftban_timer_next_run(timer) - get next scheduled run

# Get timer last trigger time.
# v1.237 (BUG-CMD-TIMERS-LAST-RUN-SHOWS-NEXT-RUN): this used fields 3-4 of `systemctl list-timers`,
# which are the NEXT run's time and zone, so "Last run" repeated the next run. It now reads systemd's
# LastTriggerUSec. "never" when systemd records no trigger; "UNKNOWN" when the query itself fails
# (an unread value is not "never").
timer_last_trigger() {
    local timer="$1" last
    if ! last=$(systemctl show -p LastTriggerUSec --value "$timer" 2>/dev/null); then
        echo "UNKNOWN"
        return 0
    fi
    if [[ -z "$last" || "$last" == "n/a" || "$last" == "0" ]]; then
        echo "never"
    else
        echo "$last"
    fi
}

# =============================================================================
# COMMAND: STATUS
# =============================================================================

# JSON output for timer status
cmd_timers_status_json() {
    local timers_json="["
    local first=true

    for timer in "${NFTBAN_TIMERS[@]}"; do
        local exists="false"
        local enabled="false"
        local active="false"
        local next_run=""
        local description="${TIMER_DESC[$timer]:-}"

        if timer_exists "$timer"; then
            exists="true"
            _timer_is_enabled "$timer" && enabled="true"
            nftban_timer_is_active "$timer" && active="true"
            next_run=$(nftban_timer_next_run "$timer" 2>/dev/null || echo "")
        fi

        [[ "$first" == "true" ]] && first=false || timers_json+=","
        timers_json+="{\"name\":\"$timer\",\"description\":\"$description\",\"exists\":$exists,\"enabled\":$enabled,\"active\":$active,\"next_run\":\"$next_run\"}"
    done

    timers_json+="]"
    echo "{\"timers\":$timers_json,\"timestamp\":\"$(date -Iseconds)\"}"
}

cmd_timers_status() {
    local json_mode=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j) json_mode=1; shift ;;
            *) shift ;;
        esac
    done

    # JSON output mode
    if [[ $json_mode -eq 1 ]]; then
        cmd_timers_status_json
        return $?
    fi

    nftban_banner

    echo "🕐 SYSTEMD TIMERS STATUS"
    echo "════════════════════════════════════════════════════════════════"
    echo ""

    local total=0
    local enabled=0
    local active=0
    local missing=0
    local -a core_off=()

    for timer in "${NFTBAN_TIMERS[@]}"; do
        total=$((total + 1))
        local cls
        cls="$(nftban_timer_class "$timer")"

        if ! timer_exists "$timer"; then
            echo "  ❌ $timer"
            echo "     Description: ${TIMER_DESC[$timer]}"
            echo "     Status:      NOT INSTALLED"
            echo ""
            missing=$((missing + 1))
            continue
        fi

        local status_icon="⚪"
        local status_text="Inactive"

        if _timer_is_enabled "$timer"; then
            enabled=$((enabled + 1))
            status_icon="✅"
            status_text="Enabled"

            if nftban_timer_is_active "$timer"; then
                active=$((active + 1))
                status_text="Enabled & Active"
            fi
        elif [[ "$cls" == "opt-in" ]]; then
            # v1.241 (row 511): an opt-in timer that is off is the default, not a problem.
            status_icon="⚪"
            status_text="off (opt-in)"
        else
            status_icon="⚠️"
            status_text="Disabled"
            [[ "$cls" == "core" ]] && core_off+=("$timer")
        fi

        echo "  $status_icon $timer"
        echo "     Description: ${TIMER_DESC[$timer]}"
        echo "     Status:      $status_text"

        if nftban_timer_is_active "$timer"; then
            local next_run
            next_run=$(nftban_timer_next_run "$timer")
            local last_trigger
            last_trigger=$(timer_last_trigger "$timer")
            echo "     Next run:    $next_run"
            echo "     Last run:    $last_trigger"
        fi

        echo ""
    done

    echo "────────────────────────────────────────────────────────────────"
    echo "Summary:"
    echo "  Total timers:   $total"
    echo "  Enabled:        $enabled/$total"
    echo "  Active:         $active/$total"
    [[ $missing -gt 0 ]] && echo "  Missing:        $missing/$total"
    echo ""

    # v1.241 (row 511): name the core timers that are off; never "enable all" (that would turn
    # on opt-in timers such as update-apply, community stats and PRO).
    if [[ ${#core_off[@]} -gt 0 ]]; then
        echo "💡 Core timer(s) off:"
        local t
        for t in "${core_off[@]}"; do
            echo "   nftban timers enable $t"
        done
        echo ""
    fi

    return 0
}

# =============================================================================
# COMMAND: ENABLE
# =============================================================================

cmd_timers_enable() {
    local timer_name="${1:-}"

    nftban_banner

    echo "🔧 ENABLE SYSTEMD TIMERS"
    echo "════════════════════════════════════════════════════════════════"
    echo ""

    # Enable specific timer
    if [[ -n "$timer_name" ]]; then
        if ! timer_exists "$timer_name"; then
            echo "❌ Error: Timer '$timer_name' not found"
            echo ""
            echo "Available timers:"
            for t in "${NFTBAN_TIMERS[@]}"; do
                timer_exists "$t" && echo "  - $t"
            done
            return 1
        fi

        if _timer_is_enabled "$timer_name"; then
            echo "✅ $timer_name is already enabled"
            return 0
        fi

        echo "Enabling $timer_name..."
        if systemctl enable --now "$timer_name" 2>/dev/null; then
            echo "✅ Successfully enabled $timer_name"
        else
            echo "❌ Failed to enable $timer_name"
            _timer_unit_file_change_hint enable "$timer_name"
            return 1
        fi

        return 0
    fi

    # v1.241 (row 511): no timer named = no action. "Enable all" also turned on opt-in timers
    # (update-apply, community stats, PRO, soak).
    echo "Name the timer to enable:  nftban timers enable <timer>"
    echo ""
    _timers_list_by_class
    echo ""
    return 1
}

# =============================================================================
# COMMAND: DISABLE
# =============================================================================

cmd_timers_disable() {
    local timer_name="${1:-}"

    nftban_banner

    echo "🔧 DISABLE SYSTEMD TIMERS"
    echo "════════════════════════════════════════════════════════════════"
    echo ""

    # Disable specific timer
    if [[ -n "$timer_name" ]]; then
        if ! timer_exists "$timer_name"; then
            echo "❌ Error: Timer '$timer_name' not found"
            return 1
        fi

        if ! _timer_is_enabled "$timer_name"; then
            echo "✅ $timer_name is already disabled"
            return 0
        fi

        echo "⚠️  WARNING: Disabling $timer_name"
        echo "   This will stop automated: ${TIMER_DESC[$timer_name]}"
        echo ""
        read -p "Continue? [y/N] " -n 1 -r
        echo

        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "Cancelled"
            return 0
        fi

        echo "Disabling $timer_name..."
        if systemctl disable --now "$timer_name" 2>/dev/null; then
            echo "✅ Successfully disabled $timer_name"
        else
            echo "❌ Failed to disable $timer_name"
            _timer_unit_file_change_hint disable "$timer_name"
            return 1
        fi

        return 0
    fi

    # v1.241 (row 511): no timer named = no action (no "disable all").
    echo "Name the timer to disable:  nftban timers disable <timer>"
    echo ""
    _timers_list_by_class
    echo ""
    return 1
}

# =============================================================================
# COMMAND: MAIN ROUTER
# =============================================================================

nftban_cmd_timers() {
    local subcommand="${1:-status}"
    shift || true

    case "$subcommand" in
        status)
            cmd_timers_status "$@"
            ;;
        enable)
            cmd_timers_enable "$@"
            ;;
        disable)
            cmd_timers_disable "$@"
            ;;
        help|--help|-h)
            cat << 'EOF'
Usage: nftban timers <subcommand> [options]

Manage systemd timers for automated NFTBan tasks.

SUBCOMMANDS:
  status [--json]     Show status of all timers (default)
  enable TIMER        Enable one timer (without TIMER: list timers by class)
  disable TIMER       Disable one timer (without TIMER: list timers by class)
  help                Show this help message

OPTIONS:
  --json, -j          Output in JSON format (for status command)

Timer classes: core (enabled by the installer), panel-dependent (BotScan),
opt-in (off unless you enable it: update-check, update-apply, community-stats,
pro-inventory, pro-health, pro-license, soak), other. `nftban timers status` shows an
opt-in timer that is off as "off (opt-in)".

TIMERS:
  nftban-health.timer              System health checks and auto-heal
  nftban-maintenance.timer         SSH/IP monitoring, trend data (every 15m)
  nftban-unified-exporter.timer    Unified metrics collection and export
  nftban-core-geoip.timer          GeoIP database updates
  nftban-core-feeds.timer          Threat feed synchronization
  nftban-queue.timer               Ban queue processing
  nftban-snapshot.timer            Config/state snapshot creation
  nftban-update-check.timer        Daily update check (03:30 AM)
  nftban-update-apply.timer        Weekly auto-update apply (Sunday 4:00 AM)
  nftban-watchdog.timer            System watchdog (every 120s)
  nftban-rbl-check.timer           RBL check (every 12h)
  nftban-pro-license.timer         Pro license validation (every 6h)
  nftban-pro-inventory.timer       Pro daily inventory (04:00)
  nftban-pro-health.timer          Pro health report (every 5m)
  nftban-botscan.timer             Bot scanner sweep
  nftban-community-stats.timer     Anonymous community stats submission
  nftban-rebuild-recovery.timer    Deferred firewall rebuild recovery
  nftban-report-daily.timer        Daily report generation
  nftban-soak.timer                Soak validation run
  nftban-tunnel.timer              Tunnel suspicion scan
  nftban-botscan-collector.timer   BotScan read-authority collector (every 5m)
  nftban-geoban-refresh.timer      GeoBan country CIDR refresh (weekly, Mon 03:30)

EXAMPLES:
  nftban timers                         # Show status
  nftban timers status                  # Show status (explicit)
  nftban timers enable                  # List timers by class (changes nothing)
  nftban timers enable nftban-health.timer    # Enable specific timer
  nftban timers disable nftban-queue.timer    # Disable specific timer

EOF
            ;;
        *)
            echo "ERROR: Unknown subcommand '$subcommand'" >&2
            echo "Run 'nftban timers help' for usage" >&2
            return 1
            ;;
    esac
}

# Backwards compatibility alias
cmd_timers() {
    nftban_cmd_timers "$@"
}

# Export functions
export -f nftban_cmd_timers
export -f cmd_timers

return 0 2>/dev/null || :
