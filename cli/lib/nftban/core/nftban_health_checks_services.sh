#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic config paths, cannot follow
# shellcheck disable=SC2034  # NFTBAN_HEALTH_* arrays used by parent module that sources this
# =============================================================================
# NFTBan - Health Check Services Functions
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Service-related health check functions (daemon, suricata, timers)
#
# meta:name="nftban_health_checks_services"
# meta:type="lib"
# meta:header="Health Check Services Functions"
# meta:version="1.45.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Service health check functions for system verification"
# meta:depends="nftban_health.sh,nftban_health_checks_core.sh"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# meta:created_date="2026-02-04"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_HEALTH_CHECKS_SERVICES_LOADED:-}" ]] && return 0
_NFTBAN_HEALTH_CHECKS_SERVICES_LOADED=1

# =============================================================================
# SHARED LIBRARY DEPENDENCIES
# =============================================================================

# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_service_control.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_distro_config.sh" 2>/dev/null || true
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/log_append.sh" || true

# =============================================================================
# SERVICE CHECKS
# =============================================================================

nftban_health_check_services() {
    # Check systemd services status
    # Returns: 0=OK, 1=Warning, 2=Error (warnings only, no errors for disabled services)

    local status=$HEALTH_OK
    local service_issues=()

    # Optional services (only check if they exist)
    # v1.23.0 (EVAL-5): Removed nftban-login-monitor.service (deprecated since v1.21.3)
    local optional_services=(
        "${NFTBAN_SERVICE_SURICATA:-nftban-suricata.service}"
        "suricata.service"
    )

    for service in "${optional_services[@]}"; do
        if systemctl list-unit-files "$service" >/dev/null 2>&1; then
            if systemctl is-enabled "$service" >/dev/null 2>&1; then
                if ! systemctl is-active "$service" >/dev/null 2>&1; then
                    service_issues+=("$service is enabled but not running")
                    status=$HEALTH_WARNING
                fi
            fi
        fi
    done

    # Store results
    if [[ ${#service_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["services"]="${service_issues[*]}"
        NFTBAN_HEALTH_WARNINGS+=("Service issues: ${service_issues[*]}")
    fi

    NFTBAN_HEALTH_RESULTS["services"]=$status
    return $status
}

nftban_health_check_daemon() {
    # Check nftband daemon status (CRITICAL for feeds and bans)
    # Returns: 0=OK, 1=Warning (auto-fixed), 2=Error (couldn't fix)
    # Args: $1 = auto_heal (0=check only, 1=auto-fix)

    local auto_heal="${1:-0}"
    local status=$HEALTH_OK
    local daemon_issues=()

    # Check nftband.socket (socket activation)
    if _health_service_exists "nftband.socket"; then
        if _health_service_active "nftband.socket"; then
            daemon_issues+=("✓ nftband.socket: Active")
        else
            daemon_issues+=("nftband.socket not active")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING

            # Auto-heal: Start socket (clear start-limit-hit first)
            if [[ $auto_heal -eq 1 ]] || [[ "${NFTBAN_HEALTH_AUTO_HEAL:-false}" == "true" ]]; then
                nftban_service_clear_failed "nftband.socket" 2>/dev/null || true
                if systemctl start nftband.socket 2>/dev/null; then
                    daemon_issues+=("AUTO-FIXED: Started nftband.socket")
                else
                    daemon_issues+=("FAILED to start nftband.socket")
                    status=$HEALTH_ERROR
                fi
            else
                # v1.241 UX-13c: nftband.socket is not in the nftban polkit unit
                # allowlist (10-nftban-systemd.rules), so this needs root.
                daemon_issues+=("FIX (as root): systemctl start nftband.socket")
            fi
        fi
    else
        daemon_issues+=("ℹ️ nftband.socket: Not installed (optional)")
    fi

    # Check nftband.service (main daemon - CRITICAL)
    if _health_service_exists "nftband.service"; then
        if _health_service_active "nftband.service"; then
            daemon_issues+=("✓ nftband.service: Running")
        else
            daemon_issues+=("CRITICAL: nftband daemon not running - feeds and bans will not work!")
            status=$HEALTH_ERROR

            # Auto-heal: Start daemon (clear start-limit-hit first)
            if [[ $auto_heal -eq 1 ]] || [[ "${NFTBAN_HEALTH_AUTO_HEAL:-false}" == "true" ]]; then
                nftban_service_clear_failed "nftband.service" 2>/dev/null || true
                if systemctl start nftband.service 2>/dev/null; then
                    sleep 2
                    if _health_service_active "nftband.service"; then
                        daemon_issues+=("AUTO-FIXED: Started nftband daemon")
                        status=$HEALTH_WARNING  # Downgrade from error since we fixed it
                    else
                        daemon_issues+=("FAILED: nftband daemon won't start - check: journalctl -u nftband.service")
                    fi
                else
                    daemon_issues+=("FAILED to start nftband daemon")
                fi
            else
                # v1.241 UX-13c: polkit allows `start` of nftband.service for the nftban group.
                daemon_issues+=("FIX: systemctl start nftband.service (allowed for the nftban group)")
            fi
        fi

        # Check if daemon is enabled
        if ! _health_service_enabled "nftband.service"; then
            daemon_issues+=("⚠ nftband.service not enabled (won't start on boot)")
            [[ $status -eq $HEALTH_OK ]] && status=$HEALTH_WARNING
            # v1.241 UX-13c: `systemctl enable` asks polkit for manage-unit-files with no
            # unit details, so the nftban allowlist does not match: enabling needs root.
            daemon_issues+=("FIX (as root): systemctl enable nftband.service")
        fi

        # Check for stale PID file (case study: lab1 missing metrics due to stale PID)
        # Detection only — fix is in nftban_health_fixes.sh (called by `nftban health fix`)
        local pid_file="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftband.pid"
        if [[ -f "$pid_file" ]] && _health_service_active "nftband.service"; then
            local stored_pid actual_pid
            stored_pid=$(cat "$pid_file" 2>/dev/null | awk '{print $1}')
            actual_pid=$(pgrep -f "/usr/lib/nftban/bin/nftband" | head -1)

            if [[ -n "$stored_pid" ]] && [[ -n "$actual_pid" ]]; then
                if [[ "$stored_pid" != "$actual_pid" ]]; then
                    daemon_issues+=("⚠ Stale PID file: stored=$stored_pid, actual=$actual_pid (metrics affected)")
                    [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
                    daemon_issues+=("FIX (as root): nftban health fix services (rewrites the PID file; also starts enabled NFTBan units that are stopped)")
                elif [[ ! -d "/proc/$stored_pid" ]]; then
                    daemon_issues+=("⚠ PID file points to non-existent process: $stored_pid")
                    [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
                    daemon_issues+=("FIX (as root): nftban health fix services (rewrites the PID file; also starts enabled NFTBan units that are stopped)")
                else
                    daemon_issues+=("✓ PID file valid: $stored_pid")
                fi
            fi
        fi
    else
        daemon_issues+=("ERROR: nftband.service not installed - daemon functionality unavailable")
        status=$HEALTH_ERROR
    fi

    # Store results
    if [[ ${#daemon_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["daemon"]="${daemon_issues[*]}"
        if [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("Daemon issues: ${daemon_issues[*]}")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Daemon issues: ${daemon_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["daemon"]=$status
    return $status
}

nftban_health_check_suricata() {
    # Comprehensive Suricata IDS health check
    # Returns: 0=OK, 1=Warning, 2=Error
    # NOTE: Supports Suricata 7.x threaded logging (eve-alerts.1.json, eve-alerts.2.json, etc.)

    local status=$HEALTH_OK
    local suricata_issues=()

    # 1. Check if Suricata is installed
    if ! command -v suricata >/dev/null 2>&1; then
        # Suricata is optional, not an error if missing
        NFTBAN_HEALTH_RESULTS["suricata"]=$HEALTH_OK
        return $HEALTH_OK
    fi

    # 2. Check if Suricata service is active (if enabled)
    if systemctl list-unit-files 2>/dev/null | grep -q "^suricata.service"; then
        if systemctl is-enabled --quiet suricata.service 2>/dev/null; then
            if ! systemctl is-active --quiet suricata.service; then
                suricata_issues+=("Suricata service enabled but not running")
                status=$HEALTH_ERROR
            fi
        fi
    fi

    # 3. Check eve-alerts*.json log files exist and have recent activity
    # Support Suricata 7.x threaded logging (eve-alerts.1.json, eve-alerts.2.json, etc.)
    local eve_dir="${NFTBAN_LOG_DIR:-/var/log/nftban}/suricata"
    local eve_log="${NFTBAN_SURICATA_EVE_LOG:-${eve_dir}/eve-alerts.json}"

    # Helper: Find freshest mtime across all eve-alerts*.json files
    local freshest_mtime=0
    local freshest_file=""
    local total_size=0

    shopt -s nullglob
    for f in "$eve_dir"/eve-alerts*.json; do
        [[ -f "$f" ]] || continue
        local m s
        m=$(stat -L -c %Y -- "$f" 2>/dev/null) || continue
        s=$(stat -c %s -- "$f" 2>/dev/null) || s=0
        [[ "$m" =~ ^[0-9]+$ ]] || continue
        total_size=$((total_size + s))
        if (( m > freshest_mtime )); then
            freshest_mtime=$m
            freshest_file="$f"
        fi
    done
    shopt -u nullglob

    if [[ $freshest_mtime -gt 0 ]]; then
        # Check if freshest file has been modified in last 10 minutes (600s)
        local current_time age
        current_time=$(date +%s)
        age=$((current_time - freshest_mtime))

        if [[ $age -gt 600 ]]; then
            if [[ "$freshest_file" != "$eve_log" ]]; then
                suricata_issues+=("EVE logs not updated in 10+ minutes (threaded: $freshest_file is ${age}s old)")
            else
                suricata_issues+=("eve-alerts.json not updated in 10+ minutes (may be stalled)")
            fi
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi

        # Check total file size (warn if > 1GB across all EVE files)
        if [[ $total_size -gt 1073741824 ]]; then
            suricata_issues+=("EVE logs large ($(numfmt --to=iec "$total_size" 2>/dev/null || echo "${total_size}B")), consider log rotation")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    elif systemctl is-active --quiet suricata.service 2>/dev/null; then
        # Service running but no log files found
        suricata_issues+=("Suricata running but no eve-alerts*.json found in $eve_dir")
        status=$HEALTH_ERROR
    fi

    # 4. CRITICAL: Check if rules are actually loaded (rules_loaded > 0)
    if systemctl is-active --quiet suricata.service 2>/dev/null; then
        # v1.242 (UPDATE-10): the newest value from the last 4 MiB of each file, the same reader
        # as nftban status. The whole file was read before (minutes on a file of several GB).
        # Empty = unknown (no value in the window), "0" = Suricata itself reports 0.
        local rules_loaded=""
        local -a _eve_files=()
        shopt -s nullglob
        _eve_files=("$eve_log" "$eve_dir"/eve-alerts.*.json)
        shopt -u nullglob
        rules_loaded=$(_status_eve_rules_loaded "${_eve_files[@]}") || rules_loaded=""

        # Fallback when Suricata's own value is not known: count the rules in suricata.rules
        if [[ -z "$rules_loaded" ]]; then
            local rules_file="${DISTRO_PATHS[suricata_rules_dir]:-/var/lib/suricata/rules}/suricata.rules"
            if [[ -f "$rules_file" && -r "$rules_file" ]]; then
                rules_loaded=$(grep -c "^alert" "$rules_file" 2>/dev/null || true)
            fi
        fi

        if [[ -z "$rules_loaded" ]]; then
            suricata_issues+=("UNKNOWN: number of loaded rules not known (no value in the recent EVE data, no readable suricata.rules)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        elif [[ "$rules_loaded" -eq 0 ]]; then
            suricata_issues+=("CRITICAL: Suricata running with 0 rules loaded - NO PROTECTION!")
            suricata_issues+=("FIX: suricata-update && systemctl restart suricata")
            status=$HEALTH_ERROR
        fi
    fi

    # 5. Check Suricata memory usage (if running)
    if systemctl is-active --quiet suricata.service 2>/dev/null; then
        local suricata_pid
        suricata_pid=$(systemctl show -p MainPID --value suricata.service 2>/dev/null)
        if [[ -n "$suricata_pid" && "$suricata_pid" != "0" ]]; then
            local mem_mb
            mem_mb=$(ps -p "$suricata_pid" -o rss= 2>/dev/null | awk '{print int($1/1024)}')
            if [[ -n "$mem_mb" && $mem_mb -gt 1024 ]]; then
                suricata_issues+=("Suricata memory usage high (${mem_mb}MB, expected 300-600MB)")
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            fi
        fi
    fi

    # 5. Check sysctl network buffer tuning
    if [[ -f /etc/sysctl.d/90-suricata.conf ]]; then
        local rmem_max
        rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
        if [[ $rmem_max -lt 67108864 ]]; then
            suricata_issues+=("Network buffer not optimized (rmem_max: $rmem_max, expected: 67108864)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    elif systemctl is-active --quiet suricata.service 2>/dev/null; then
        suricata_issues+=("Sysctl tuning not applied (/etc/sysctl.d/90-suricata.conf missing)")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
    fi

    # Store results
    if [[ ${#suricata_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["suricata"]="${suricata_issues[*]}"
        if [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Suricata: ${suricata_issues[*]}")
        elif [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("Suricata: ${suricata_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["suricata"]=$status
    return $status
}

nftban_health_check_suricata_capture() {
    # Check Suricata packet capture health (v1.12.0)
    # Uses Suricata stats (capture.kernel_packets) for verification
    # Returns: 0=OK, 1=Warning, 2=Error

    local status=$HEALTH_OK
    local capture_issues=()

    # Only check if Suricata is running
    if ! systemctl is-active --quiet suricata.service 2>/dev/null; then
        NFTBAN_HEALTH_RESULTS["suricata_capture"]=$HEALTH_OK
        return $HEALTH_OK
    fi

    # Load interface configuration
    # Every shipped etc/nftban/distros/*.conf names this same path; it is sourced, so it
    # is spelled as a root-owned path (fhs-spec NO_SOURCE_NONROOT_PATH, gate R-7).
    local iface_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/suricata/interfaces.conf"
    local configured_ifaces=""
    local iface_mode="auto"

    if [[ -f "$iface_config" ]]; then
        # shellcheck source=/dev/null
        source "$iface_config" 2>/dev/null || true
        iface_mode="${SURICATA_IFACE_MODE:-auto}"
        configured_ifaces="${SURICATA_IFACES:-}"
    fi

    # Get stats log path
    local stats_log="${DISTRO_PATHS[suricata_stats_log]:-/var/log/suricata/stats.log}"
    local eve_log="${NFTBAN_SURICATA_EVE_LOG:-/var/log/nftban/suricata/eve-alerts.json}"

    # 1. Check configured interface(s) exist and are UP
    if [[ "$iface_mode" == "manual" ]] && [[ -n "$configured_ifaces" ]]; then
        IFS=',' read -ra iface_array <<< "$configured_ifaces"
        for iface in "${iface_array[@]}"; do
            iface=$(echo "$iface" | xargs)
            [[ -z "$iface" ]] && continue

            if [[ ! -d "/sys/class/net/$iface" ]]; then
                capture_issues+=("CRITICAL: Configured interface '$iface' does not exist")
                # v1.241 UX-13d: `nftban suricata` has only status/help (Suricata is dormant since v1.228.2).
                capture_issues+=("FIX: set an existing interface in the Suricata capture configuration (list them: ip -br link)")
                status=$HEALTH_ERROR
            elif [[ "$(cat /sys/class/net/$iface/operstate 2>/dev/null)" != "up" ]]; then
                capture_issues+=("ERROR: Configured interface '$iface' is DOWN")
                capture_issues+=("FIX: ip link set $iface up")
                status=$HEALTH_ERROR
            fi
        done
    fi

    # 2. Check Suricata stats for packet capture (if stats.log exists)
    if [[ -f "$stats_log" ]]; then
        local last_stats
        last_stats=$(tail -50 "$stats_log" 2>/dev/null | grep "capture.kernel_packets" | tail -1)

        if [[ -n "$last_stats" ]]; then
            local kernel_packets
            kernel_packets=$(echo "$last_stats" | grep -oP 'capture\.kernel_packets\s*\|\s*\K[0-9]+' || echo "0")

            if [[ "${kernel_packets:-0}" -eq 0 ]]; then
                # Check if file was recently modified (within 5 min)
                local stats_age
                stats_age=$(( $(date +%s) - $(stat -c %Y "$stats_log" 2>/dev/null || echo 0) ))

                if [[ $stats_age -lt 300 ]]; then
                    capture_issues+=("CRITICAL: Zero packets captured (kernel_packets=0)")
                    capture_issues+=("FIX: check that the Suricata capture interface carries traffic (list them: ip -br link)")
                    status=$HEALTH_ERROR
                fi
            fi

            # Check for high drops
            local kernel_drops
            kernel_drops=$(echo "$last_stats" | grep -oP 'capture\.kernel_drops\s*\|\s*\K[0-9]+' || echo "0")

            if [[ "${kernel_drops:-0}" -gt 1000 ]]; then
                capture_issues+=("WARNING: High packet drops (kernel_drops=${kernel_drops})")
                capture_issues+=("FIX: Tune the ring buffer size in suricata.yaml")
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            fi
        fi
    fi

    # 3. Alternative: Check EVE stats if stats.log not available
    if [[ ${#capture_issues[@]} -eq 0 ]] && [[ -f "$eve_log" ]]; then
        # Look for stats events in EVE JSON (if stats output enabled)
        local last_capture_stats
        last_capture_stats=$(tail -500 "$eve_log" 2>/dev/null | grep -o '"capture":{"kernel_packets":[0-9]*' | tail -1)

        if [[ -n "$last_capture_stats" ]]; then
            local eve_kernel_packets
            eve_kernel_packets=$(echo "$last_capture_stats" | grep -oP '"kernel_packets":\K[0-9]+' || echo "0")

            if [[ "${eve_kernel_packets:-0}" -eq 0 ]]; then
                capture_issues+=("WARNING: EVE stats show zero kernel_packets")
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            fi
        fi
    fi

    # Store results
    if [[ ${#capture_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["suricata_capture"]="${capture_issues[*]}"
        if [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Suricata Capture: ${capture_issues[*]}")
        elif [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("Suricata Capture: ${capture_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["suricata_capture"]=$status
    return $status
}

# =============================================================================
# TIMER CHECKS
# =============================================================================

nftban_health_check_timers() {
    # Check all NFTBan systemd timers (v0.7.3)
    # Returns: 0=OK, 1=WARNING, 2=ERROR, 3=CRITICAL
    # Args: $1 = auto_heal (0=check only, 1=auto-fix)

    local auto_heal="${1:-0}"
    local status=$HEALTH_OK
    local timer_issues=()

    # Core NFTBan timers (REQUIRED - always enabled)
    local -a timers=(
        "nftban-maintenance.timer"      # CRITICAL: SSH/IP protection, auto-heal
        "nftban-health.timer"           # Health checks
        "nftban-queue.timer"            # Ban queue processing
    )

    # Conditionally add feature-specific timers (only if feature is enabled)
    if [[ "${NFTBAN_FEEDS_ENABLED:-false}" == "true" ]]; then
        timers+=("nftban-core-feeds.timer")   # Threat feeds sync
    fi
    if [[ "${NFTBAN_GEOIP_ENABLED:-false}" == "true" ]]; then
        timers+=("nftban-core-geoip.timer")   # GeoIP updates
    fi

    # reserved for future optional timer checks
    # shellcheck disable=SC2034
    local -a optional_timers=(
        "nftban-watchdog.timer"         # System resource monitoring
        "nftban-unified-exporter.timer" # Unified export
        "nftban-suricata-update.timer"  # Suricata rules
        "nftban-snapshot.timer"         # Firewall snapshots
    )

    local -A timer_desc=(
        ["nftban-maintenance.timer"]="CRITICAL: SSH/IP lockout prevention, auto-heal"
        ["nftban-health.timer"]="Health checks and auto-heal"
        ["nftban-core-feeds.timer"]="Threat feeds sync (if NFTBAN_FEEDS_ENABLED=true)"
        ["nftban-core-geoip.timer"]="GeoIP database updates"
        ["nftban-queue.timer"]="Ban queue processing"
        ["nftban-watchdog.timer"]="System resource monitoring"
        ["nftban-unified-exporter.timer"]="Unified export (Prometheus+Zabbix+Connectors)"
        ["nftban-suricata-update.timer"]="Suricata rules update (optional)"
        ["nftban-snapshot.timer"]="Firewall snapshot creation (optional)"
    )

    local total=0
    local enabled=0
    local active=0
    local missing=0
    local disabled=0

    # Check each timer
    for timer in "${timers[@]}"; do
        total=$((total + 1))

        # Check if timer unit file exists
        if ! systemctl list-unit-files "$timer" --no-legend 2>/dev/null | grep -q "^$timer"; then
            timer_issues+=("⚠ $timer not installed - ${timer_desc[$timer]}")
            missing=$((missing + 1))
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING

            # v1.241 (owner D24): the unit file is a package file under /usr/lib/systemd/system;
            # health never copies it there. Reported with the reinstall command.
            # One reinstall-command authority: nftban_health_fixes.sh (sourced with this file
            # by nftban_health.sh).
            local _reinst="reinstall the nftban-core package"
            declare -F _nftban_hf_reinstall_cmd >/dev/null 2>&1 && _reinst="$(_nftban_hf_reinstall_cmd)"
            timer_issues+=("package file modified: /usr/lib/systemd/system/$timer — run: $_reinst")
            continue
        fi

        # HLT-05: the .timer may be enabled+active while its backing .service
        # has failed on its last run (a silently-broken job). Check is-failed on
        # the backing <stem>.service and surface it as an ERROR with a hint.
        local backing_service="${timer%.timer}.service"
        if systemctl is-failed --quiet "$backing_service" 2>/dev/null; then
            timer_issues+=("✖ $backing_service - FAILED (last run of ${timer} job failed)")
            timer_issues+=("FIX (as root): systemctl status $backing_service; systemctl reset-failed $backing_service")
            [[ $status -lt $HEALTH_ERROR ]] && status=$HEALTH_ERROR
        fi

        # Check if enabled
        if systemctl is-enabled --quiet "$timer" 2>/dev/null; then
            enabled=$((enabled + 1))

            # Check if active
            if systemctl is-active --quiet "$timer" 2>/dev/null; then
                active=$((active + 1))
                timer_issues+=("✓ $timer - Active")
            else
                timer_issues+=("⚠ $timer - Enabled but not active")
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING

                # Auto-heal: Start timer
                if [[ $auto_heal -eq 1 ]]; then
                    echo "  🔧 Auto-heal: Starting $timer..."
                    if systemctl start "$timer" 2>/dev/null; then
                        timer_issues+=("✓ Started $timer")
                    else
                        timer_issues+=("❌ Failed to start $timer")
                    fi
                fi
            fi
        else
            disabled=$((disabled + 1))
            timer_issues+=("⚠ $timer - Disabled (${timer_desc[$timer]})")
            # v1.241 UX-13c: enabling a unit needs root (see the nftband.service enable line).
            timer_issues+=("FIX (as root): systemctl enable --now $timer")
            [[ $status -lt $HEALTH_ERROR ]] && status=$HEALTH_ERROR

            # Auto-heal: Enable and start timer
            if [[ $auto_heal -eq 1 ]]; then
                echo "  🔧 Auto-heal: Enabling $timer..."
                if systemctl enable --now "$timer" 2>/dev/null; then
                    timer_issues+=("✓ Enabled and started $timer")
                    enabled=$((enabled + 1))
                    active=$((active + 1))
                    disabled=$((disabled - 1))
                else
                    timer_issues+=("❌ Failed to enable $timer")
                fi
            fi
        fi
    done

    # Summary
    if [[ $active -eq $total ]]; then
        timer_issues=("✓ All timers active ($active/$total)" "${timer_issues[@]}")
    elif [[ $enabled -eq $total ]]; then
        timer_issues=("⚠ All timers enabled but some not active ($active/$total active)" "${timer_issues[@]}")
    elif [[ $disabled -gt 0 ]]; then
        timer_issues=("⚠ $disabled/$total timers disabled" "${timer_issues[@]}")
    fi

    if [[ $missing -gt 0 ]]; then
        timer_issues+=("⚠ $missing/$total timers not installed")
        timer_issues+=("FIX: reinstall the nftban package from a root shell (it ships the timers)")
    fi

    # Store results
    # associative array consumed by parent health module
    # shellcheck disable=SC2034
    NFTBAN_HEALTH_RESULTS["timers"]=$status
    # associative array consumed by parent health module
    # shellcheck disable=SC2034
    NFTBAN_HEALTH_ISSUES["timers"]="${timer_issues[*]}"

    return $status
}

# =============================================================================
# MAINTENANCE LOCK CHECK (Bug #23: Stale locks block maintenance)
# =============================================================================

nftban_health_check_maintenance_lock() {
    # v1.238 (SEC-WRITE-BOUNDARY-LEGACY-ROOT-LOCKS-IN-NFTBAN-OWNED-RUN-DIR, owner 2026-11-23):
    # maintenance is reported from systemd, never from the lock file. The lock is a kernel
    # flock held by the unit's flock(1) wrapper (released when it exits), so a "stale lock" cannot
    # exist; the old check read a PID from the file and, with auto-heal, deleted it, which this
    # check runs as the nftban service account (nftban-health.service) — removing a root lock is
    # exactly what splits two holders onto different inodes. The lock also now lives in the
    # root-only /run/nftban-writers, which this account cannot read.
    # Returns: 0=OK, 1=Warning, 6=UNKNOWN. Args: $1 = auto_heal (ignored: nothing here is auto-fixed).
    local status=$HEALTH_OK
    local lock_issues=()
    local unit="nftban-maintenance.service" state result since now age

    if command -v systemctl >/dev/null 2>&1; then
        state=$(systemctl show "$unit" -p ActiveState --value 2>/dev/null) || state=""
        result=$(systemctl show "$unit" -p Result --value 2>/dev/null) || result=""
        if [[ "$state" == "active" || "$state" == "activating" ]]; then
            # v1.242: a oneshot unit has no ActiveEnterTimestamp while it runs; its start is
            # InactiveExitTimestamp. UTC: date does not know every local time zone.
            since=$(LC_ALL=C TZ=UTC systemctl show "$unit" -p InactiveExitTimestamp --value 2>/dev/null) || since=""
            now=$(date +%s)
            if [[ "$since" == *[0-9]* ]] && since=$(LC_ALL=C TZ=UTC date -d "$since" +%s 2>/dev/null) && (( now >= since )); then
                age=$(( now - since ))
                if (( age > 1800 )); then
                    lock_issues+=("Maintenance running for ${age}s (${unit}); check: journalctl -u ${unit}")
                    status=$HEALTH_WARNING
                    NFTBAN_HEALTH_WARNINGS+=("Maintenance run longer than 30 min")
                fi
            else
                lock_issues+=("Maintenance is running, for how long is UNKNOWN (${unit}: start time not readable)")
                status=${HEALTH_UNKNOWN:-6}
                NFTBAN_HEALTH_UNKNOWN_EXPECTED="${NFTBAN_HEALTH_UNKNOWN_EXPECTED:-} maintenance_lock"
            fi
        elif [[ "$state" == "failed" || ( -n "$result" && "$result" != "success" ) ]]; then
            lock_issues+=("Last maintenance run did not succeed (${unit}: ${state:-unknown}/${result:-unknown}); check: journalctl -u ${unit}")
            status=$HEALTH_WARNING
            NFTBAN_HEALTH_WARNINGS+=("Last scheduled maintenance did not succeed")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["maintenance_lock"]=$status
    [[ ${#lock_issues[@]} -gt 0 ]] && NFTBAN_HEALTH_ISSUES["maintenance_lock"]="${lock_issues[*]}"
    return $status
}

# =============================================================================
# LOGIN MONITOR IPC CHECK (Bug #22: Login monitor can't communicate with daemon)
# =============================================================================

nftban_health_check_login_monitor_ipc() {
    # Check if login monitor can communicate with nftband daemon
    # Bug found: Error message "nftban command not found" is misleading - actual issue is IPC
    # Returns: 0=OK, 2=Error (IPC broken)

    # ⛔ v1.231.0 (P1S-D). This check ONLY reports OK when the IPC probe below
    #    actually ran and found nothing wrong. Every path that does not reach
    #    the probe is reported as NOT EVALUATED with a stated reason.
    #
    #    Pre-v1.231.0 `status` was initialised to HEALTH_OK and the probe was
    #    skipped unless a grep matched, so "config unreadable", "key absent",
    #    "module disabled" and "IPC proven healthy" ALL rendered as
    #    `Login Monitor IPC .......... OK`.
    #
    #    That grep could also essentially never match, because it read the
    #    WRONG KEY FROM THE WRONG FILE:
    #      - it grepped NFTBAN_LOGIN_MONITOR_ENABLED in conf.d/login/main.conf,
    #        which ships LOGIN_ENABLED and has never defined that key;
    #      - NFTBAN_LOGIN_MONITOR_ENABLED is declared in the central
    #        install/config/nftban.conf -> /etc/nftban/nftban.conf, and is read
    #        by the Go loader (internal/nftbanconf/loader.go) into
    #        cfg.LoginMonitorEnabled.
    #    The two are DELIBERATELY distinct facts, not aliases (loader.go:342,
    #    "Login is intentionally NOT aliased here"), so reading one for the
    #    other is a category error, not a spelling slip. The identical grep was
    #    already corrected in cli/sbin/nftban (V127 UX-1), which records that it
    #    produced "Login Mon: Disabled" while `nftban health` showed loginmon
    #    running; this health check was simply never migrated with it.
    #
    #    Net effect: the probe that exists to detect "LoginMon cannot ban IPs"
    #    never ran, and reported OK while doing so.
    #
    # ⛔ AUTHORITY: the subject here is the GO LoginMon that runs inside
    #    nftband.service and bans over nftband.sock — NOT the shell-classic
    #    login monitor (cli/lib/nftban/core/nftban_login_classic.sh), which is
    #    cursor-driven, has no IPC socket, and is gated by LOGIN_ENABLED in
    #    conf.d/login/main.conf. Same feature name, different runtime authority.
    #    Do not "simplify" this back to the conf.d/login gate.
    local status=$HEALTH_OK
    local ipc_issues=()
    local socket="${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock"

    # Resolve the Go LoginMon gate to one of: true | false | undetermined.
    # `undetermined` is a THIRD state on purpose — an unreadable config is not
    # a disabled module, and must not be answered with OK.
    _lm_gate() {
        local base="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf"
        local f v
        for f in "${base}.local" "$base"; do
            [[ -f "$f" ]] || continue
            [[ -r "$f" ]] || { echo "undetermined"; return; }
            v=$(grep -m1 -E '^[[:space:]]*NFTBAN_LOGIN_MONITOR_ENABLED=' "$f" 2>/dev/null) || continue
            [[ -n "$v" ]] || continue
            v="${v#*=}"; v="${v%%#*}"                 # strip key and trailing comment
            v="${v//\"/}"; v="${v//\'/}"              # strip quotes — the old
            # `cut -d'"' -f2` printed the WHOLE LINE for an unquoted value, so a
            # legitimately-enabled module read as "not true".
            v="${v//[[:space:]]/}"
            case "$v" in true|1|yes|on) echo "true"; return ;; esac
            case "$v" in false|0|no|off) echo "false"; return ;; esac
            echo "undetermined"; return
        done
        echo "undetermined"
    }

    # v1.52.0: Login monitor runs inside nftband (not standalone service since v1.23.0)
    local _lm_active=false _skip_reason=""
    if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
        # The daemon check owns this verdict; do not double-report it as an IPC
        # fault, and do not report OK either — nothing was measured here.
        _skip_reason="not evaluated: nftband.service is not active (see the Daemon check)"
    else
        case "$(_lm_gate)" in
            true)  _lm_active=true ;;
            false) _skip_reason="not evaluated: NFTBAN_LOGIN_MONITOR_ENABLED is false in ${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" ;;
            *)     _skip_reason="UNDETERMINED: could not read NFTBAN_LOGIN_MONITOR_ENABLED from ${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf — IPC health was NOT verified" ;;
        esac
    fi
    unset -f _lm_gate

    if [[ "$_lm_active" == "true" ]]; then
        # Check if daemon socket exists
        if [[ ! -S "$socket" ]]; then
            ipc_issues+=("Login monitor running but IPC socket missing: $socket")
            # v1.241 UX-13c: this branch runs only while nftband.service is ACTIVE, so
            # `start nftband.service` did nothing. The socket path belongs to nftband.socket
            # (ListenStream); a daemon restart reuses the fd it was passed and does not
            # recreate the path. nftband.socket is not in the nftban polkit allowlist.
            ipc_issues+=("FIX (as root): systemctl restart nftband.socket nftband.service (the socket file belongs to nftband.socket; the daemon is already running)")
            status=$HEALTH_ERROR
            NFTBAN_HEALTH_ERRORS+=("Login monitor cannot ban IPs - daemon socket missing")
        else
            # Check socket permissions (should be 0660 root:nftban)
            local sock_perms sock_group
            sock_perms=$(stat -c %a "$socket" 2>/dev/null || echo "000")
            sock_group=$(stat -c %G "$socket" 2>/dev/null || echo "unknown")

            if [[ "$sock_group" != "nftban" ]]; then
                ipc_issues+=("IPC socket wrong group: $sock_group (expected nftban)")
                status=$HEALTH_WARNING
            fi

            # Warn if socket permissions too open (should be 660)
            if [[ "$sock_perms" != "660" && "$sock_perms" != "770" ]]; then
                ipc_issues+=("IPC socket permissions: $sock_perms (expected 660 or 770)")
            fi
        fi
    else
        # The probe did not run. Say so, with the reason, instead of reporting
        # a clean bill of health for something that was never inspected.
        ipc_issues+=("$_skip_reason")
        case "$_skip_reason" in
            UNDETERMINED:*)
                # Could not establish the gate. This is a real gap in coverage,
                # not a benign "off", so it must be visible.
                status=$HEALTH_WARNING ;;
            *)
                status=$HEALTH_DISABLED ;;
        esac
    fi

    NFTBAN_HEALTH_RESULTS["login_monitor_ipc"]=$status
    [[ ${#ipc_issues[@]} -gt 0 ]] && NFTBAN_HEALTH_ISSUES["login_monitor_ipc"]="${ipc_issues[*]}"

    # v1.239: mail coverage of the SAME LoginMon, only when it runs. Its own row
    # (loginmon_mail_journal) so it never changes this IPC verdict or its return code.
    if [[ "$_lm_active" == "true" ]] && declare -F nftban_health_check_loginmon_mail_journal >/dev/null; then
        nftban_health_check_loginmon_mail_journal || true
    fi
    return $status
}

# =============================================================================
# LOGINMON MAIL JOURNAL VISIBILITY (v1.239, owner 2026-12-02)
# =============================================================================
# Since v1.239 (#1597) the Go LoginMon reads postfix and dovecot ONLY from the
# systemd journal (SYSLOG_FACILITY 2,4,10,11 — internal/loginmon/module.go
# journalAuthFacilities); the shared maillog/mail.log is NOT_USED. A host whose
# mail daemons do not reach the journal (journald Storage=none, dovecot log_path
# to its own file, ...) loses mail login detection silently. This row makes that
# loss visible. It is read-only, every external call is bounded by `timeout`.
#
# Called only from nftban_health_check_login_monitor_ipc when nftband is active
# and NFTBAN_LOGIN_MONITOR_ENABLED is true. Sets NFTBAN_HEALTH_RESULTS
# [loginmon_mail_journal] only when an active postfix/dovecot unit exists:
#   OK       every active mail service has >=1 entry LoginMon can read (24h)
#   WARNING  an active service has none (coverage lost) — never ERROR/CRITICAL
#   UNKNOWN  (6) the journal could not be read, or this account cannot see
#            system entries — not OK, and not counted as a warning
# Window = 24h: an internet-facing postfix/dovecot logs every connection (and
# its own start), so a full day without one entry means the logs go elsewhere;
# a shorter window would warn on quiet hosts, a longer one would hide a recent
# log_path change for days.
# exim is NOT probed: LoginMon reads exim from its own mainlog file unless that
# path is a shared syslog file, and that resolution lives in the Go module only.
nftban_health_check_loginmon_mail_journal() {
    # cmd_health.sh sets IFS=$'\n\t'. Under it `read -r u _` took the whole
    # space-separated systemctl line, no unit matched and the row never appeared
    # (v1.239.0 RC R5); "${x[*]}" also joined with newlines. The read sets its own
    # field separator and the joins use an explicit one, so the result is the same
    # under the CLI's IFS and the default IFS (the shell's IFS is not changed).
    local key="loginmon_mail_journal" since="-24h" t=10
    local status=$HEALTH_OK
    local -a issues=()
    local -a fac=(SYSLOG_FACILITY=2 SYSLOG_FACILITY=4 SYSLOG_FACILITY=10 SYSLOG_FACILITY=11)
    local units rc out

    units=$(timeout "$t" systemctl list-units --type=service --state=active --plain --no-legend \
                'postfix.service' 'postfix@*.service' 'dovecot.service' 2>/dev/null); rc=$?
    if [[ $rc -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: could not list the active mail services (systemctl rc=$rc), so LoginMon mail visibility was NOT checked. Check: systemctl status postfix dovecot"
        return 0
    fi
    local -a postfix_units=() dovecot_units=()
    local u
    while IFS=$' \t' read -r u _; do
        case "$u" in
            postfix.service|postfix@*.service) postfix_units+=("$u") ;;
            dovecot.service)                   dovecot_units+=("$u") ;;
        esac
    done <<< "$units"

    # postfix with its own maillog_file (postlogd) is read from that FILE by
    # LoginMon (module.go: source=postfix_file), not from the journal.
    if [[ ${#postfix_units[@]} -gt 0 ]] && command -v postconf >/dev/null 2>&1; then
        local mf
        mf=$(timeout "$t" postconf -h maillog_file 2>/dev/null) || mf=""
        case "$mf" in
            ""|/var/log/mail|/var/log/maillog|/var/log/mail.log|/var/log/mail.err|/var/log/mail.warn|/var/log/mail.info|/var/log/messages|/var/log/syslog) ;;
            *) [[ -f "$mf" ]] && postfix_units=() ;;
        esac
    fi
    [[ ${#postfix_units[@]} -eq 0 && ${#dovecot_units[@]} -eq 0 ]] && return 0

    # Can this account read the system journal at all? PID 1 logs every day
    # (timers, sessions), so an empty answer means no access or nothing stored.
    out=$(timeout "$t" journalctl -q --no-pager -o short-unix -n 1 --since="$since" _PID=1 2>/dev/null); rc=$?
    if [[ $rc -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the journal could not be read (journalctl rc=$rc), so LoginMon mail visibility was NOT checked. Check: journalctl -n 5 _PID=1"
        return 0
    fi
    if [[ -z "$out" && "${EUID:-$(id -u)}" -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: this account sees no system entries in the journal (last 24h), so LoginMon mail visibility was NOT checked. Check: journalctl -n 5 _PID=1"
        return 0
    fi

    local svc unknown=false
    local -a su
    for svc in postfix dovecot; do
        if [[ "$svc" == postfix ]]; then su=("${postfix_units[@]+"${postfix_units[@]}"}")
        else su=("${dovecot_units[@]+"${dovecot_units[@]}"}"); fi
        [[ ${#su[@]} -gt 0 ]] || continue
        local -a m=()
        local uargs=""
        for u in "${su[@]}"; do m+=("_SYSTEMD_UNIT=$u"); uargs+=" -u $u"; done
        out=$(timeout "$t" journalctl -q --no-pager -o short-unix -n 1 --since="$since" "${m[@]}" "${fac[@]}" 2>/dev/null); rc=$?
        if [[ $rc -ne 0 ]]; then
            issues+=("UNKNOWN: the journal query for $svc failed (exit code $rc); $svc visibility NOT checked.")
            unknown=true
        elif [[ -z "$out" ]]; then
            local su_list=""
            printf -v su_list '%s ' "${su[@]}"; su_list="${su_list% }"
            issues+=("LoginMon cannot see $svc in the journal — mail login failures are not detected (check journald storage / $svc log_path). $svc (${su_list}) is active but wrote no journal entry LoginMon reads in the last 24h. Check: journalctl${uargs} --since -24h -n 5")
            status=$HEALTH_WARNING
        fi
    done

    if [[ $status -eq $HEALTH_OK && "$unknown" == "true" ]]; then
        status=${HEALTH_UNKNOWN:-6}
    fi
    NFTBAN_HEALTH_RESULTS[$key]=$status
    if [[ ${#issues[@]} -gt 0 ]]; then
        local issues_text=""
        printf -v issues_text '%s ' "${issues[@]}"; issues_text="${issues_text% }"
        NFTBAN_HEALTH_ISSUES[$key]="$issues_text"
        [[ $status -eq $HEALTH_WARNING ]] && NFTBAN_HEALTH_WARNINGS+=("LoginMon mail journal: $issues_text")
    fi
    return 0
}

# =============================================================================
# HUNG PROCESS CHECK (v1.44.0 BUG-009: ban confirmation prompt can hang)
# =============================================================================
# Detects and auto-heals hung nftban CLI processes (e.g. stuck on read/IPC).
# Logs all incidents to /var/log/nftban/health-incidents.log for quality tracking.
# Args: $1 = auto_heal (0=check only, 1=auto-fix by killing hung processes)

nftban_health_check_hung_processes() {
    local auto_heal="${1:-0}"
    local status=$HEALTH_OK
    local hung_issues=()
    local hung_count=0
    local killed_count=0
    local max_age=300  # 5 minutes — CLI commands should never take this long
    local incident_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/health-incidents.log"

    # Find nftban CLI processes (not daemon, not this health check)
    local line
    while IFS= read -r line; do
        local pid elapsed cmd
        local -a words=()
        IFS=$' \t' read -r -a words <<< "$line"
        pid="${words[0]:-}"
        elapsed="${words[1]:-}"
        printf -v cmd '%s ' "${words[@]:2}"
        cmd="${cmd% }"

        # Skip long-running services and internal mechanisms
        [[ "$cmd" == *nftband* ]] && continue            # Go daemon (always running)
        [[ "$cmd" == *exporter* ]] && continue           # Prometheus exporter
        [[ "$cmd" == *health* ]] && continue             # This health check itself
        [[ "$cmd" == *"login-monitor"* ]] && continue    # Login monitor daemon
        [[ "$cmd" == *"maintenance"* ]] && continue      # Maintenance cron (has own flock)
        [[ "$cmd" == *"watchdog"* ]] && continue         # Watchdog timer
        [[ "$cmd" == *"task_queue"* ]] && continue       # Queue processor (has own 20min recovery)
        # Skip non-nftban processes that happen to have "nftban" in args
        # (e.g. postgres connections to nftban_portal database)
        [[ "$cmd" != *"bash"* && "$cmd" != *"/usr/sbin/nftban"* && "$cmd" != *"/usr/lib/nftban"* ]] && continue

        if [[ "$elapsed" -gt "$max_age" ]]; then
            hung_issues+=("Hung PID $pid (${elapsed}s): $cmd")
            ((hung_count++)) || true

            # Diagnose root cause from /proc (best-effort)
            local root_cause="unknown"
            local wchan=""
            wchan=$(cat "/proc/$pid/wchan" 2>/dev/null || echo "")
            local fd_count=0
            # wrap ls (rc!=0 when the pid is gone) so wc emits one count, never "0\n0".
            fd_count=$({ ls "/proc/$pid/fd" 2>/dev/null || true; } | wc -l)
            fd_count=${fd_count//[^0-9]/}; fd_count=${fd_count:-0}
            if [[ "$wchan" == *"wait_woken"* ]] || [[ "$wchan" == *"pipe_read"* ]]; then
                root_cause="blocked_on_read(likely_stdin_prompt)"
            elif [[ "$wchan" == *"poll"* ]] || [[ "$wchan" == *"select"* ]]; then
                root_cause="blocked_on_io(likely_ipc_socket)"
            elif [[ "$wchan" == *"futex"* ]]; then
                root_cause="blocked_on_lock"
            fi

            # Log incident for quality tracking (always, regardless of auto_heal)
            local timestamp
            timestamp=$(date '+%Y-%m-%d %H:%M:%S')
            mkdir -p "$(dirname "$incident_log")" 2>/dev/null || true
            nftban_log_line "$incident_log" "[$timestamp] [HUNG_PROCESS] pid=$pid elapsed=${elapsed}s cause=$root_cause wchan=$wchan fds=$fd_count cmd=\"$cmd\"" || true

            # Syslog for centralized monitoring
            logger -t nftban-health -p user.warning \
                "Hung process detected: pid=$pid elapsed=${elapsed}s cause=$root_cause cmd=$cmd" 2>/dev/null || true

            # Auto-heal: SIGTERM first, SIGKILL if still alive after 3s
            if [[ $auto_heal -eq 1 ]] || [[ "${NFTBAN_HEALTH_AUTO_HEAL:-false}" == "true" ]]; then
                if kill -TERM "$pid" 2>/dev/null; then
                    sleep 3
                    if kill -0 "$pid" 2>/dev/null; then
                        # Still alive — force kill
                        kill -KILL "$pid" 2>/dev/null || true
                        hung_issues+=("AUTO-FIXED: Force-killed PID $pid (SIGKILL)")
                        nftban_log_line "$incident_log" "[$timestamp] [AUTO-HEAL] action=SIGKILL pid=$pid cmd=\"$cmd\"" || true
                    else
                        hung_issues+=("AUTO-FIXED: Terminated PID $pid (SIGTERM)")
                        nftban_log_line "$incident_log" "[$timestamp] [AUTO-HEAL] action=SIGTERM pid=$pid cmd=\"$cmd\"" || true
                    fi
                    ((killed_count++)) || true
                    logger -t nftban-health -p user.notice \
                        "Auto-healed hung process: pid=$pid killed" 2>/dev/null || true
                fi
            fi
        fi
    done < <(ps -eo pid,etimes,args 2>/dev/null | grep '[n]ftban' | grep -v grep || true)

    if [[ $hung_count -gt 0 ]]; then
        if [[ $killed_count -eq $hung_count ]]; then
            # All hung processes were killed — downgrade to warning
            status=$HEALTH_WARNING
            NFTBAN_HEALTH_WARNINGS+=("AUTO-FIXED: Killed $killed_count hung nftban process(es)")
        elif [[ $killed_count -gt 0 ]]; then
            status=$HEALTH_WARNING
            NFTBAN_HEALTH_WARNINGS+=("Partially fixed: killed $killed_count/$hung_count hung process(es)")
        else
            status=$HEALTH_WARNING
            NFTBAN_HEALTH_WARNINGS+=("$hung_count hung nftban process(es) detected (>${max_age}s)")
            for issue in "${hung_issues[@]}"; do
                NFTBAN_HEALTH_WARNINGS+=("$issue")
            done
            NFTBAN_HEALTH_WARNINGS+=("FIX: kill <PIDs above> (TERM first; 'nftban health fix' does not handle hung processes)")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["hung_processes"]=$status
    [[ ${#hung_issues[@]} -gt 0 ]] && NFTBAN_HEALTH_ISSUES["hung_processes"]="${hung_issues[*]}"
    return $status
}

# Export functions
export -f nftban_health_check_services nftban_health_check_daemon
export -f nftban_health_check_suricata nftban_health_check_suricata_capture
export -f nftban_health_check_timers
export -f nftban_health_check_maintenance_lock nftban_health_check_login_monitor_ipc nftban_health_check_loginmon_mail_journal
export -f nftban_health_check_hung_processes
