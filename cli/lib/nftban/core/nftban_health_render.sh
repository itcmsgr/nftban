#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic config paths, cannot follow
# =============================================================================
# NFTBan - Health Render Functions Library
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Output rendering functions (terminal, JSON, summary)
#
# meta:name="nftban_health_render"
# meta:type="library"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-01-09"
# meta:description="Render health check results in various formats"
# meta:input="Health check results arrays"
# meta:output="Formatted output (terminal, JSON)"
# meta:depends="nftban_health.sh"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_HEALTH_RENDER_LOADED:-}" ]] && return 0
_NFTBAN_HEALTH_RENDER_LOADED=1

# REPORTING
# =============================================================================

nftban_health_render_terminal() {
    # Render health check results to terminal - Clean v1.0 layout

    # Helper function to create dot-padded labels (20 char width)
    # Usage: pad_with_dots "Label" -> "Label..............."
    pad_with_dots() {
        local label="$1"
        local width=20
        local len=${#label}
        local dots_needed
        dots_needed=$((width - len))
        if [[ $dots_needed -gt 0 ]]; then
            local dots=""
            for ((i=0; i<dots_needed; i++)); do dots+="."; done
            echo "${label}${dots}"
        else
            echo "$label"
        fi
    }

    # v1.241 UX-13c: indent the continuation lines of a multi-line issue.
    # Several checks join their issue array with "${arr[*]}", which joins with the
    # first character of IFS; under the CLI's IFS that is a newline, so lines 2..n
    # were printed flush-left and read as unrelated output. Lines that already
    # start with whitespace (checks that pre-format with "\n     ") are kept.
    # Usage: _health_render_cont <text> <pad>
    _health_render_cont() {
        local _text="$1" _pad="$2" _line _out="" _first=1
        while IFS= read -r _line || [[ -n "$_line" ]]; do
            if (( _first )); then
                _out="$_line"; _first=0
            elif [[ -z "$_line" || "$_line" == [[:space:]]* ]]; then
                _out+=$'\n'"$_line"
            else
                _out+=$'\n'"${_pad}${_line}"
            fi
        done <<< "$_text"
        printf '%s\n' "$_out"
    }

    # Labels for each check type
    local -A check_labels=(
        [binaries]="Binaries"
        [binary_integrity]="Bin Integrity"
        [paths]="Paths"
        [permissions]="Permissions"
        [auditor_acls]="Auditor ACLs"
        [services]="Services"
        [daemon]="Daemon"
        [modules]="Modules"
        [geoip]="GeoIP"
        [geoban]="GeoBan"
        [databases]="Databases"
        [polkit]="Polkit"
        [bash_completion]="Bash Completion"
        [config]="Configuration"
        [metrics]="Metrics"
        [nftables_security]="NFT Security"
        [nft_schema]="NFT Schema"
        [conflicting_firewalls]="Firewall Conflicts"
        [suricata]="Suricata"
        [suricata_capture]="Suricata Capture"
        [resources]="Resources"
        [registry]="Registry"
        [systemd_hardening]="Systemd Hardening"
        [memory_protection]="Memory Protection"
        [ssh_port]="SSH Port"
        [boot_safety]="Boot Safety"
        [limiter_capacity]="Limiter Capacity"
        [cli_errors]="CLI Errors"
        [rbl]="RBL"
        [botscan]="BotScan"
        [communication]="Communication"
        [timers]="Timers"
        [fhs]="FHS Layout"
        [nftban_bin]="NFTBan Binary"
        [queue_processor]="Queue Processor"
        [protection]="Protection"
        [maintenance_lock]="Maintenance Lock"
        [login_monitor_ipc]="Login Monitor IPC"
        [loginmon_mail_journal]="Login Mail Journal"
        [portscan_prefix]="Portscan Prefix"
        [v030_helpers]="CLI Helpers"
        [pro]="Pro Features"
        [zabbix]="Zabbix"
        [connectors]="Connectors"
        [watchdog]="Watchdog"
        [firewall_transition]="FW Transition"
        [forward_egress]="Forward Egress"
        [forward_route_subnet]="Forward Route Subnets"
        [forward_wan_internal]="Forward WAN Ban Scope"
        [forward_hostzone_whitelist]="Forward Host Zones"
    )

    # v1.24.1: Use exported scalar counts from check_all() (ground truth)
    # The ${NFTBAN_HEALTH_RESULTS+x} test is unreliable for associative arrays
    # declared via dynamic sourcing (bash quirk). Use exported scalars instead.
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    local warning_count="${NFTBAN_HEALTH_WARNING_COUNT:-0}"

    # Header
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan System Health Check"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # SYSTEM CHECKS section
    echo "SYSTEM CHECKS"
    echo "───────────────────────────────────────────────────────────"

    for check in binaries binary_integrity paths permissions auditor_acls services daemon timers modules config geoip geoban rbl botscan databases nftables_security nft_schema conflicting_firewalls resources fhs nftban_bin queue_processor protection maintenance_lock login_monitor_ipc loginmon_mail_journal suricata suricata_capture registry cli_errors ssh_port boot_safety limiter_capacity firewall_transition forward_egress forward_route_subnet forward_wan_internal forward_hostzone_whitelist; do
        if [[ -n "${NFTBAN_HEALTH_RESULTS[$check]:-}" ]]; then
            local status=${NFTBAN_HEALTH_RESULTS[$check]}
            local status_text

            # v1.231.0: this loop knew only 0/1/2 and rendered everything else
            # as UNKNOWN, so a check that deliberately reported NOT EVALUATED
            # was indistinguishable from one that returned a code nobody
            # recognised. The vocabulary below is the same one the module loop
            # already uses, so the two surfaces agree.
            case $status in
                0) status_text="OK" ;;
                1) status_text="WARNING" ;;
                2) status_text="ERROR" ;;
                3) status_text="CRITICAL" ;;
                4) status_text="NOT INSTALLED" ;;
                5) status_text="DISABLED" ;;
                *) status_text="UNKNOWN" ;;
            esac

            local label="${check_labels[$check]:-$check}"
            local padded_label
            padded_label=$(pad_with_dots "$label")

            # v1.28.0: Add context note for config when using built-in defaults
            local context_note=""
            if [[ "$check" == "config" && $status -eq 0 ]]; then
                if [[ ! -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local" ]]; then
                    context_note=" (using defaults)"
                fi
            fi

            printf "  %s %s%s\n" "$padded_label" "$status_text" "$context_note"

            if [[ -n "${NFTBAN_HEALTH_ISSUES[$check]:-}" && $status -gt 0 ]]; then
                if [[ "$check" == "botscan" && $status -eq 6 ]]; then
                    _health_render_cont "    Note: ${NFTBAN_HEALTH_ISSUES[$check]}" "          "
                else
                    _health_render_cont "    Issue: ${NFTBAN_HEALTH_ISSUES[$check]}" "           "
                fi
            fi
            if [[ "$check" == "limiter_capacity" ]]; then
                local _lf _ln _lc _lz _lp
                while IFS=' ' read -r _lf _ln _lc _lz _lp; do
                    [[ -z "$_lp" ]] || printf '    %-4s %-24s %s of %s entries (%s%%)\n' "$_lf" "$_ln" "$_lc" "$_lz" "$_lp"
                done <<< "${NFTBAN_HEALTH_LIMITER_USAGE:-}"
            fi
        fi
    done
    echo ""

    # OPTIONAL FEATURES section
    echo "OPTIONAL FEATURES"
    echo "───────────────────────────────────────────────────────────"

    for check in systemd_hardening memory_protection metrics zabbix connectors watchdog communication gui polkit bash_completion portscan_prefix v030_helpers pro; do
        if [[ -n "${NFTBAN_HEALTH_RESULTS[$check]:-}" ]]; then
            local status=${NFTBAN_HEALTH_RESULTS[$check]}
            local status_text

            case $status in
                0) status_text="OK" ;;
                1) status_text="WARNING" ;;
                2) status_text="ERROR" ;;
                3) status_text="CRITICAL" ;;
                4) status_text="NOT INSTALLED" ;;
                5) status_text="DISABLED" ;;
                *) status_text="UNKNOWN" ;;
            esac

            local label="${check_labels[$check]:-$check}"
            local padded_label
            padded_label=$(pad_with_dots "$label")

            printf "  %s %s\n" "$padded_label" "$status_text"
        fi
    done
    echo ""

    # SUMMARY section
    echo "SUMMARY"
    echo "───────────────────────────────────────────────────────────"

    printf "  %s %d\n" "$(pad_with_dots "Errors")" "$error_count"
    printf "  %s %d\n" "$(pad_with_dots "Warnings")" "$warning_count"

    if [[ $error_count -eq 0 && $warning_count -eq 0 && ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -gt 0 ]]; then
        printf "  %s UNKNOWN (not checked: %s)\n" "$(pad_with_dots "Overall")" "${NFTBAN_HEALTH_NOTCHECKED_NAMES// /, }"
    elif [[ $error_count -eq 0 && $warning_count -eq 0 && "${NFTBAN_HEALTH_SWITCHED_OFF:-0}" == 1 ]]; then
        printf "  %s NOT ACTIVE — %s\n" "$(pad_with_dots "Overall")" "${NFTBAN_OFF_TEXT:-NFTBan is switched off}"
    elif [[ $error_count -eq 0 && $warning_count -eq 0 ]]; then
        printf "  %s OK\n" "$(pad_with_dots "Overall")"
    elif [[ $error_count -eq 0 ]]; then
        printf "  %s WARNING\n" "$(pad_with_dots "Overall")"
    else
        printf "  %s ERROR\n" "$(pad_with_dots "Overall")"
    fi
    echo ""

    # ERRORS section (only if errors exist)
    if [[ $error_count -gt 0 ]]; then
        echo "ERRORS"
        echo "───────────────────────────────────────────────────────────"
        # Show explicit error messages first
        for error in "${NFTBAN_HEALTH_ERRORS[@]}"; do
            _health_render_cont "  - $error" "    "
        done
        # Also show issues from checks that have ERROR/CRITICAL status but no explicit ERRORS entry
        # v1.50.1: Only show ERROR (2) and CRITICAL (3) — not DISABLED (5) or NOT_INSTALLED (4)
        for _ek in "${!NFTBAN_HEALTH_RESULTS[@]}"; do
            if [[ "${NFTBAN_HEALTH_RESULTS[$_ek]}" -eq 2 || "${NFTBAN_HEALTH_RESULTS[$_ek]}" -eq 3 ]] && [[ -n "${NFTBAN_HEALTH_ISSUES[$_ek]:-}" ]]; then
                # Check if this issue is already covered in NFTBAN_HEALTH_ERRORS
                local _already_shown=false
                # v1.241 UX-13c: a check that adds "<Label>: <issues>" to
                # NFTBAN_HEALTH_ERRORS (anchor_integrity adds "Anchor integrity: …")
                # never contains its own KEY, so the key-only match missed it and the
                # same finding was printed twice. Also match the issue text itself.
                for _existing in "${NFTBAN_HEALTH_ERRORS[@]}"; do
                    if [[ "$_existing" == *"${_ek}"* || "$_existing" == *"${NFTBAN_HEALTH_ISSUES[$_ek]}"* ]]; then
                        _already_shown=true
                        break
                    fi
                done
                if [[ "$_already_shown" == "false" ]]; then
                    local _label="${check_labels[$_ek]:-$_ek}"
                    _health_render_cont "  - ${_label}: ${NFTBAN_HEALTH_ISSUES[$_ek]}" "    "
                fi
            fi
        done
        echo ""
    fi

    # WARNINGS section (only if warnings exist)
    if [[ $warning_count -gt 0 ]]; then
        echo "WARNINGS"
        echo "───────────────────────────────────────────────────────────"
        for warning in "${NFTBAN_HEALTH_WARNINGS[@]}"; do
            _health_render_cont "  - $warning" "    "
        done
        echo ""

        # v1.241 UX-13: the old NOTE called every warning an optional feature and declared the
        # firewall fully working, also beside SECURITY warnings (ruleset fingerprint mismatch),
        # and pointed to a help topic that does not exist.
        if [[ $error_count -eq 0 ]]; then
            echo "NOTE"
            echo "───────────────────────────────────────────────────────────"
            echo "  No errors. Read each warning above: some are optional features,"
            echo "  some (SECURITY:) need a look. Firewall verdict: nftban health"
            echo ""
        fi
    fi

    # QUICK COMMANDS section
    echo "QUICK COMMANDS"
    echo "───────────────────────────────────────────────────────────"
    echo "  nftban health fix <target>  Repair one area (targets: nftban health --help)"
    echo "  nftban health summary    One-line status"
    echo "  nftban health --json     JSON output for scripts"
    echo ""
}

nftban_health_render_summary() {
    # Render one-line summary of health status
    # Output: "Health: WARNING (2 warnings, 0 errors)"
    # Returns: 0=OK/WARNING, 2=ERROR
    # v1.37.1: Warnings exit 0 (optional features are not errors)

    # v1.24.1: Use exported scalar counts from check_all() (ground truth)
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    local warning_count="${NFTBAN_HEALTH_WARNING_COUNT:-0}"

    # Output summary based on status
    if [[ $error_count -eq 0 && $warning_count -eq 0 && ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -gt 0 ]]; then
        # v1.242: not OK, and not a warning either: the exit code stays 0.
        echo "Health: UNKNOWN (${NFTBAN_HEALTH_NOTCHECKED_COUNT} not checked: ${NFTBAN_HEALTH_NOTCHECKED_NAMES// /, })"
        return 0
    elif [[ $error_count -eq 0 && $warning_count -eq 0 ]]; then
        echo "Health: OK"
        return 0
    elif [[ $error_count -eq 0 ]]; then
        echo "Health: WARNING ($warning_count warnings)"
        return 0
    else
        echo "Health: ERROR ($error_count errors, $warning_count warnings)"
        return 2
    fi
}

nftban_health_render_json() {
    # Render health check results as JSON
    # Output: Complete JSON object with all health data

    # v1.25: Use shared json_escape() from json_output.sh (dedup)
    # Loaded by cmd_health.sh or main dispatcher; guard for safety
    if ! declare -f json_escape &>/dev/null; then
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/helpers/json_output.sh" 2>/dev/null || true
    fi

    # v1.24.1: Use exported scalar counts from check_all() (ground truth)
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    local warning_count="${NFTBAN_HEALTH_WARNING_COUNT:-0}"

    # Determine overall status
    # v1.37.1: Warnings exit 0 (optional features are not errors)
    local overall_status="ok"
    local exit_code=0
    if [[ $error_count -gt 0 ]]; then
        overall_status="error"
        exit_code=2
    elif [[ $warning_count -gt 0 ]]; then
        overall_status="warning"
        exit_code=0
    elif [[ ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -gt 0 ]]; then
        # v1.242 (BUG-HEALTH-JSON-OVERALL-OK-WHILE-CHECKS-ARE-UNKNOWN): a protection in use was
        # not checked. Expected unknowns (first BotScan run pending, no web server) stay "ok".
        overall_status="unknown"
    elif [[ "${NFTBAN_HEALTH_SWITCHED_OFF:-0}" == 1 ]]; then
        overall_status="disabled"   # v1.242: switched off by the administrator; never "ok"
    fi
    local _nc_json=""
    [[ -z "${NFTBAN_HEALTH_NOTCHECKED_NAMES:-}" ]] || _nc_json="\"${NFTBAN_HEALTH_NOTCHECKED_NAMES// /\", \"}\""

    # v1.78.0: Read NFTBan version
    local nftban_version
    nftban_version=$(cat "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION" 2>/dev/null || echo "unknown")

    echo "{"
    echo "  \"schema_version\": \"1.0.0\","
    echo "  \"timestamp\": \"$(date --iso-8601=seconds)\","
    echo "  \"nftban_version\": \"$nftban_version\","
    echo "  \"overall_status\": \"$overall_status\","
    echo "  \"exit_code\": $exit_code,"
    echo "  \"summary\": {"
    echo "    \"errors\": $error_count,"
    echo "    \"warnings\": $warning_count,"
    echo "    \"unknown\": ${NFTBAN_HEALTH_UNKNOWN_COUNT:-0},"
    echo "    \"unknown_expected\": $(( ${NFTBAN_HEALTH_UNKNOWN_COUNT:-0} - ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} )),"
    echo "    \"not_checked\": [${_nc_json}]"
    echo "  },"

    # v1.78.0: Kernel validation data from Go validator
    # v1.83 Win-3: Reuse cached validator JSON if available.
    local _kernel_json="${_NFTBAN_VALIDATOR_CACHE:-}"
    if [[ -z "$_kernel_json" ]]; then
        local _validator_bin="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"
        if [[ -x "$_validator_bin" ]]; then
            _kernel_json=$("$_validator_bin" --json 2>/dev/null || echo '{}')
        fi
    fi
    if [[ -n "$_kernel_json" ]]; then
        echo "  \"kernel\": $_kernel_json,"
    else
        echo "  \"kernel\": {\"status\": \"unavailable\", \"reason\": \"validator binary not found\"},"
    fi

    # v1.78.0: Services status from systemd
    # Use subshell with || true to prevent pipefail from killing the script
    local _nftband_status _nftables_status _queue_status
    _nftband_status=$(systemctl is-active nftband.service 2>/dev/null || true)
    _nftband_status="${_nftband_status%%$'\n'*}"  # Strip everything after first newline
    [[ -z "$_nftband_status" ]] && _nftband_status="unknown"
    _nftables_status=$(systemctl is-active nftables.service 2>/dev/null || true)
    _nftables_status="${_nftables_status%%$'\n'*}"
    [[ -z "$_nftables_status" ]] && _nftables_status="unknown"
    _queue_status=$(systemctl is-active nftban-queue.service 2>/dev/null || true)
    _queue_status="${_queue_status%%$'\n'*}"
    [[ -z "$_queue_status" ]] && _queue_status="unknown"
    echo "  \"services\": {"
    echo "    \"nftband\": \"$_nftband_status\","
    echo "    \"nftables\": \"$_nftables_status\","
    echo "    \"queue\": \"$_queue_status\""
    echo "  },"

    # v1.78.0: Lifecycle data (last rebuild, rollback available)
    local _last_rebuild="null"
    local _rollback_available="false"
    local _backup_dir="/var/lib/nftban/backup"
    if [[ -d "$_backup_dir" ]]; then
        local _latest_snapshot
        _latest_snapshot=$(ls -1dt "$_backup_dir"/rebuild_* 2>/dev/null | head -1)
        if [[ -n "$_latest_snapshot" && -f "$_latest_snapshot/ruleset.nft" ]]; then
            _last_rebuild="\"$(basename "$_latest_snapshot" | sed 's/rebuild_//')\""
            _rollback_available="true"
        fi
    fi
    echo "  \"lifecycle\": {"
    echo "    \"last_rebuild\": $_last_rebuild,"
    echo "    \"rollback_available\": $_rollback_available"
    echo "  },"

    echo "  \"checks\": {"

    # Output ALL check results (iterate over all keys in results array)
    local first=true
    for check in "${!NFTBAN_HEALTH_RESULTS[@]}"; do
        if [[ -n "${NFTBAN_HEALTH_RESULTS[$check]:-}" ]]; then
            [[ "$first" == "false" ]] && echo ","
            first=false

            local status="${NFTBAN_HEALTH_RESULTS[$check]}"
            local status_name="ok"
            [[ $status -eq 1 ]] && status_name="warning"
            [[ $status -eq 2 || $status -eq 3 ]] && status_name="error"   # v1.242: 3 (CRITICAL) said "ok"
            # v1.239: an unmeasured subject (6) must not be reported as "ok".
            [[ $status -eq 6 ]] && status_name="unknown"
            # shellcheck disable=SC2178  # Intentional string from array
            local issues="${NFTBAN_HEALTH_ISSUES[$check]:-}"

            # shellcheck disable=SC2128  # First element extraction
            local escaped_issues
            # shellcheck disable=SC2128  # First element extraction (issues is string not array here)
            escaped_issues="$(json_escape "$issues")"

            # v1.242: how full each limiter is (additive; empty when nothing was measured)
            local extra=""
            if [[ "$check" == "limiter_capacity" ]]; then
                local _lf _ln _lc _lz _lp
                while IFS=' ' read -r _lf _ln _lc _lz _lp; do
                    [[ -z "$_lp" ]] || extra+="${extra:+, }{\"family\": \"$_lf\", \"set\": \"$_ln\", \"entries\": $_lc, \"size\": $_lz, \"percent\": $_lp}"
                done <<< "${NFTBAN_HEALTH_LIMITER_USAGE:-}"
                extra=", \"limiters\": [$extra]"
            fi

            echo -n "    \"$check\": {\"status\": \"$status_name\", \"exit_code\": $status, \"message\": \"$escaped_issues\"$extra}"
        fi
    done

    echo ""
    echo "  },"
    echo "  \"errors\": ["

    # Output errors array
    if [[ $error_count -gt 0 ]]; then
        local first_error=true
        for error in "${NFTBAN_HEALTH_ERRORS[@]}"; do
            [[ "$first_error" == "false" ]] && echo ","
            first_error=false
            local escaped_error
            escaped_error="$(json_escape "$error")"
            echo -n "    \"$escaped_error\""
        done
        echo ""
    fi

    echo "  ],"
    echo "  \"warnings\": ["

    # Output warnings array
    if [[ $warning_count -gt 0 ]]; then
        local first_warn=true
        for warning in "${NFTBAN_HEALTH_WARNINGS[@]}"; do
            [[ "$first_warn" == "false" ]] && echo ","
            first_warn=false
            local escaped_warning
            escaped_warning="$(json_escape "$warning")"
            echo -n "    \"$escaped_warning\""
        done
        echo ""
    fi

    echo "  ],"

    # ==========================================================================
    # EXTENDED DATA (from shared check functions)
    # ==========================================================================
    # Load shared checks library if available
    local checks_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_checks.sh"
    if [[ -f "$checks_lib" ]] && ! declare -f nftban_check_system_resources &>/dev/null; then
        # shellcheck source=/dev/null
        source "$checks_lib" 2>/dev/null || true
    fi

    echo "  \"extended\": {"

    # System resources (load, memory, disk)
    if declare -f nftban_check_system_resources &>/dev/null; then
        local resources_json
        resources_json=$(nftban_check_system_resources 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        echo "    \"resources\": $resources_json,"
    else
        echo "    \"resources\": {},"
    fi

    # Suricata status
    if declare -f nftban_check_suricata_status &>/dev/null; then
        local suricata_json
        suricata_json=$(nftban_check_suricata_status 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        echo "    \"suricata\": $suricata_json,"
    else
        echo "    \"suricata\": {},"
    fi

    # DNS status
    if declare -f nftban_check_dns &>/dev/null; then
        local dns_json
        dns_json=$(nftban_check_dns 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        echo "    \"dns\": $dns_json,"
    else
        echo "    \"dns\": {},"
    fi

    # Firewall conflicts
    if declare -f nftban_check_firewall_conflict &>/dev/null; then
        # Check each firewall
        local csf_json fw_json ufw_json ipt_json
        csf_json=$(nftban_check_firewall_conflict csf 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        fw_json=$(nftban_check_firewall_conflict firewalld 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        ufw_json=$(nftban_check_firewall_conflict ufw 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        ipt_json=$(nftban_check_firewall_conflict iptables 2>/dev/null | jq -c '.data // {}' 2>/dev/null || echo '{}')
        echo "    \"firewall_conflicts\": {\"csf\":$csf_json,\"firewalld\":$fw_json,\"ufw\":$ufw_json,\"iptables\":$ipt_json}"
    else
        echo "    \"firewall_conflicts\": {}"
    fi

    echo "  }"
    echo "}"

    return $exit_code
}

# =============================================================================
# INSTALLATION VERIFICATION
# =============================================================================

