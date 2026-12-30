#!/usr/bin/env bash
# =============================================================================
# NFTBan - System Enable/Disable CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Enable/disable NFTBan system (nftables + suricata + login monitor)
#
# meta:name="cmd_system"
# meta:type="cli"
# meta:header="System Enable/Disable CLI"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Enable or disable NFTBan system with comprehensive config validation"
# meta:input="enable|disable|restart|status command with safety checks"
# meta:output="System status, validation results, and service management"
# meta:depends="bash,systemctl,nft,service_control.sh,nftban_health.sh,nftban_firewall.sh"
#
# meta:inventory.files="service_control.sh,nftban_health.sh,nftban_firewall.sh"
# meta:inventory.binaries="systemctl,nft"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files="nftban.conf"
# meta:inventory.systemd_units="nftband.service,nftables.service,suricata.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2026-01-18"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# =============================================================================
# DEPENDENCIES
# =============================================================================

# Bootstrap paths (nftban.conf will make them readonly)
: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"

# Load main configuration (sets readonly paths, service names)
source "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || true

# Load service control library
if [[ -f "${NFTBAN_LIB_DIR}/lib/service_control.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/lib/service_control.sh" || return 1
fi

# v1.240 (BUG-CLI-ENABLE-DISABLE-LOGIN-IS-NOOP): `nftban enable|disable login` delegates to
# the login module, which this module never sourced, so both were no-ops that returned 0.
# Loads cli/cmd_login.sh on demand; returns 1 (with the reason) when it cannot be loaded.
_nftban_system_load_login() {
    if ! declare -f nftban_login_cmd_enable >/dev/null 2>&1 || ! declare -f nftban_login_cmd_disable >/dev/null 2>&1; then
        local _lf="${NFTBAN_LIB_DIR}/cli/cmd_login.sh"
        if [[ -f "$_lf" ]]; then
            # shellcheck source=/dev/null
            source "$_lf" || true
        fi
    fi
    if declare -f nftban_login_cmd_enable >/dev/null 2>&1 && declare -f nftban_login_cmd_disable >/dev/null 2>&1; then
        return 0
    fi
    echo "ERROR: the login module could not be loaded (${NFTBAN_LIB_DIR}/cli/cmd_login.sh); nothing was changed" >&2
    return 1
}

# =============================================================================
# SYSTEM ENABLE - Check config and enable services
# =============================================================================

nftban_system_enable() {
    local target="${1:-all}"

    # v1.241: words after the target were dropped and the target was enabled.
    (( $# < 2 )) || nftban_refuse_extra_args "enable ${target}" \
        "Usage: nftban enable [all|nftables|suricata|login|timers]. One timer: nftban timers enable <timer>" "${@:2}" || return 1

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan System Enable"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    case "$target" in
        all)
            # Single source of truth: nftban_enable_all (v1.22.0)
            # v1.241 C4 (row 1287): its exit status is the command's (a failed enable exited 0).
            nftban_enable_all || return $?
            ;;
        nftables)
            local _start_rc=0
            echo "Enabling nftables management..."
            # SUSE: the start would stop a running firewalld. Said before the setting is written.
            if declare -F nftban_nftables_leave_alone >/dev/null; then
                local _why _why_rc=0
                _why=$(nftban_nftables_leave_alone) || _why_rc=$?
                if [[ $_why_rc -eq 1 ]]; then
                    echo "ERROR: nothing was changed: $_why" >&2
                    return 1
                fi
            fi
            if declare -f _nftban_set_config &>/dev/null; then
                _nftban_set_config "NFTABLES_ENABLED" "true"
            fi
            if declare -f nftban_service_start &>/dev/null; then
                nftban_service_start "nftables" || _start_rc=1
            else
                systemctl enable nftables.service 2>/dev/null || true
                systemctl start nftables.service 2>/dev/null || _start_rc=1
            fi
            if [[ $_start_rc -ne 0 ]]; then
                echo "ERROR: nftables.service was not started. See: systemctl status nftables.service" >&2
                return 1
            fi
            echo "  nftables management enabled"
            ;;
        suricata)
            echo "Enabling Suricata IDS..."
            # v1.243: checked first. The setting was written as "true" and the exit code was 0 without Suricata.
            if ! command -v suricata &>/dev/null; then
                echo "ERROR: Suricata is not installed; nothing was changed." >&2
                echo "  Install the package suricata, then run: nftban enable suricata" >&2
                echo "  openSUSE Leap 16.1: it is not in the main repository, only in server:monitoring." >&2
                return 1
            fi
            if declare -f _nftban_set_config &>/dev/null; then
                _nftban_set_config "SURICATA_ENABLED" "true"
            fi
            systemctl enable suricata.service 2>/dev/null || true
            if ! systemctl start suricata.service 2>/dev/null; then
                echo "ERROR: suricata.service was not started. See: systemctl status suricata.service" >&2
                return 1
            fi
            echo "  Suricata management enabled"
            ;;
        login)
            echo "Enabling login monitoring..."
            # v1.52.0: Delegate to login module (runs inside nftband, not standalone service)
            # v1.240 (BUG-CLI-ENABLE-DISABLE-LOGIN-IS-NOOP): this module never sourced the
            # login module, so this printed a hint and returned 0 without doing anything.
            _nftban_system_load_login || return 1
            nftban_login_cmd_enable "service" || return $?
            ;;
        timers)
            # v1.241 (row 511, owner): timers are enabled one at a time. This looped over every
            # timer, opt-in ones included (update-apply, update-check, community stats, PRO).
            _nftban_system_load_timers || return 1
            cmd_timers_enable
            return $?
            ;;
        help|--help|-h)
            echo "Usage: nftban enable [TARGET]"
            echo ""
            echo "Targets:"
            echo "  all       - Enable all NFTBan services (default)"
            echo "  nftables  - Enable nftables firewall management"
            echo "  suricata  - Enable Suricata IDS"
            echo "  login     - Enable login monitoring"
            echo "  timers    - List timers by class (enable one: nftban timers enable <timer>)"
            echo ""
            echo "Exit codes of 'nftban enable':"
            echo "  0   Activated. It is rolled back unless you confirm it with the command shown"
            echo "  20  Another firewall or fail2ban runs or starts at boot. Nothing was changed."
            echo "      See: nftban health conflicts"
            echo "  1   Any other reason; the text names it"
            return 0
            ;;
        *)
            echo "ERROR: Unknown target: $target" >&2
            echo "" >&2
            echo "Usage: nftban enable [TARGET]" >&2
            echo "" >&2
            echo "Targets:" >&2
            echo "  all       - Enable all NFTBan services (default)" >&2
            echo "  nftables  - Enable nftables firewall management" >&2
            echo "  suricata  - Enable Suricata IDS" >&2
            echo "  login     - Enable login monitoring" >&2
            echo "  timers    - List timers by class (enable one: nftban timers enable <timer>)" >&2
            return 1
            ;;
    esac

    echo ""
    echo "Run 'nftban services status' to verify"
    return 0
}

# =============================================================================
# AUTO-WHITELIST HELPERS
# =============================================================================

# Auto-whitelist system's primary IP address
_nftban_auto_whitelist_system_ip() {
    local whitelist_dir="${NFTBAN_CONFIG_DIR}/whitelist.d"
    local whitelist_file="${whitelist_dir}/00-system-ip.conf"

    # Get primary IP (non-loopback)
    local system_ip
    system_ip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1)

    if [[ -z "$system_ip" ]]; then
        # Fallback: get first non-loopback IP
        system_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    fi

    if [[ -n "$system_ip" ]]; then
        mkdir -p "$whitelist_dir" || return 1
        if [[ ! -f "$whitelist_file" ]] || ! grep -q "$system_ip" "$whitelist_file" 2>/dev/null; then
            cat > "$whitelist_file" << EOF
# Auto-generated system IP whitelist
# Created by: nftban system enable
# Date: $(date -Iseconds)
$system_ip
EOF
            chmod 644 "$whitelist_file"
            echo "  ✅ System IP whitelisted: $system_ip"
        else
            echo "  ✅ System IP already whitelisted: $system_ip"
        fi
    else
        echo "  ⚠️  Could not detect system IP"
    fi
}

# Auto-detect SSH port from sshd_config and whitelist it
_nftban_auto_whitelist_ssh_port() {
    local ports_dir="${NFTBAN_CONFIG_DIR}/ports.d"
    local ssh_conf="${ports_dir}/00-ssh.conf"
    local sshd_config="/etc/ssh/sshd_config"
    # v1.145 PR-B: detect the full SSH-port union (ListenAddress-aware,
    # multi-port; ss listeners + sshd_config Port + ListenAddress) instead of
    # scalar head -1 + ss head -1. Every detected port is whitelisted in
    # ports.d so all real listeners survive a reload (handles Ubuntu socket
    # activation and multi-port hosts). ssh_port = primary for display only.
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_port_detect.sh" 2>/dev/null || true
    local ssh_ports_union=()
    if declare -f nftban_detect_ssh_ports >/dev/null 2>&1; then
        mapfile -t ssh_ports_union < <(nftban_detect_ssh_ports 2>/dev/null || true)
    fi
    [[ ${#ssh_ports_union[@]} -eq 0 ]] && ssh_ports_union=(22)

    mkdir -p "$ports_dir" || return 1

    # Create or update SSH port config (Go PORT/PROTOCOL/DIRECTION). v1.145
    # PR-B: write EVERY detected SSH port so multi-port / ListenAddress hosts
    # keep all listeners whitelisted (lockout-safe).
    local _missing=0 _p
    for _p in "${ssh_ports_union[@]}"; do
        if [[ ! -f "$ssh_conf" ]] || ! grep -q "^${_p}/" "$ssh_conf" 2>/dev/null; then
            _missing=1
        fi
    done
    if [[ "$_missing" -eq 1 ]]; then
        {
            echo "# Auto-generated SSH port whitelist"
            echo "# Created by: nftban system enable"
            echo "# Date: $(date -Iseconds)"
            echo "# Detected from: $sshd_config + ss listeners (union)"
            echo "# Format: PORT/PROTOCOL/DIRECTION (T=TCP, I=Input)"
            for _p in "${ssh_ports_union[@]}"; do echo "${_p}/T/I"; done
        } > "$ssh_conf"
        chmod 644 "$ssh_conf"
        echo "  ✅ SSH port(s) whitelisted: ${ssh_ports_union[*]}/tcp"
    else
        echo "  ✅ SSH port(s) already whitelisted: ${ssh_ports_union[*]}/tcp"
    fi
}

# =============================================================================
# SYSTEM DISABLE - Stop and disable services (EMERGENCY)
# =============================================================================

nftban_system_disable() {
    local target="${1:-}"

    # v1.241: words after the target were dropped and the target was disabled.
    local _da
    local -a _extra=()
    for _da in "${@:2}"; do
        [[ "$target" == "all" && "$_da" == "--flush-rules" ]] || _extra+=("$_da")
    done
    (( ${#_extra[@]} == 0 )) || nftban_refuse_extra_args "disable ${target}" \
        "Usage: nftban disable <all|nftables|suricata|login|timers>. Only 'all' takes options: --flush-rules, --yes. One timer: nftban timers disable <timer>" "${_extra[@]}" || return 1

    # Require explicit target for safety
    if [[ -z "$target" ]]; then
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "NFTBan System Disable"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "Usage: nftban disable <TARGET> [OPTIONS]"
        echo ""
        echo "Targets:"
        echo "  all       - EMERGENCY: Disable all NFTBan services"
        echo "  nftables  - Disable nftables management only"
        echo "  suricata  - Disable Suricata management only"
        echo "  login     - Disable login monitoring only"
        echo "  timers    - List timers by class (disable one: nftban timers disable <timer>)"
        echo ""
        echo "Options:"
        echo "  --flush-rules  Also flush nft firewall rules from kernel (with 'all' only)"
        echo "  --yes          Do not ask (with 'all' only); needed when there is no terminal"
        echo ""
        echo "WARNING: 'nftban disable all' is for emergencies only!"
        echo "         Your server will be UNPROTECTED!"
        echo ""
        return 1
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan System Disable"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # v1.38.0: Collect extra flags (e.g., --flush-rules) for pass-through
    shift || true
    local extra_flags=("$@")

    case "$target" in
        all)
            local has_flush=false _eff
            for _f in "${extra_flags[@]}"; do [[ "$_f" == "--flush-rules" ]] && has_flush=true; done
            if [[ "$has_flush" == "true" ]]; then
                _eff="ALL NFTBan services stop, and the NFTBan firewall rules are removed from the kernel now."
            else
                _eff="ALL NFTBan services stop. The rules stay loaded, unmanaged, until the next reboot (--flush-rules removes them now)."
            fi
            nftban_confirm_protection_end "disable all$([[ "$has_flush" == "true" ]] && echo " --flush-rules")" "$_eff" "nftban enable" "${extra_flags[@]}" || return 1

            # Single source of truth: nftban_disable_all (v1.22.0)
            nftban_disable_all "${extra_flags[@]}" || return $?
            ;;
        nftables)
            echo "Disabling nftables management..."
            if declare -f _nftban_set_config &>/dev/null; then
                _nftban_set_config "NFTABLES_ENABLED" "false"
            fi
            echo "  nftables management disabled"
            echo "  Note: nftables service still running, just not managed by NFTBan"
            ;;
        suricata)
            echo "Disabling Suricata management..."
            if declare -f _nftban_set_config &>/dev/null; then
                _nftban_set_config "SURICATA_ENABLED" "false"
            fi
            systemctl stop suricata.service 2>/dev/null || true
            echo "  Suricata management disabled"
            ;;
        login)
            echo "Disabling login monitoring..."
            # v1.52.0: Delegate to login module (runs inside nftband, not standalone service)
            # v1.240 (BUG-CLI-ENABLE-DISABLE-LOGIN-IS-NOOP): load it; fail when nothing was done.
            _nftban_system_load_login || return 1
            nftban_login_cmd_disable "service" || return $?
            ;;
        timers)
            # v1.241 (row 511, owner): timers are disabled one at a time.
            _nftban_system_load_timers || return 1
            cmd_timers_disable
            return $?
            ;;
        help|--help|-h)
            echo "Usage: nftban disable [TARGET]"
            echo ""
            echo "Targets:"
            echo "  all       - Disable all NFTBan services"
            echo "  nftables  - Disable nftables firewall management"
            echo "  suricata  - Disable Suricata IDS"
            echo "  login     - Disable login monitoring"
            echo "  timers    - List timers by class (disable one: nftban timers disable <timer>)"
            return 0
            ;;
        *)
            echo "ERROR: Unknown target: $target" >&2
            echo "Use 'nftban disable help' for usage" >&2
            return 1
            ;;
    esac

    echo ""
    return 0
}

# =============================================================================
# SYSTEM RESTART - Restart services
# =============================================================================

# _nftban_restart_unit <unit> <switch rc: 1 = switched off in the configuration>
# v1.241: restarts one unit and says what happened. A stopped unit that the administrator
# switched off is not started. rc 0 = restarted, 1 = failed, 2 = left as it is.
_nftban_restart_unit() {
    local unit="$1" sw="$2" en
    if [[ "$(systemctl show -p LoadState --value "$unit" 2>/dev/null)" == "not-found" ]]; then
        echo "    (not running: $unit is not installed)"
        return 2
    fi
    if ! systemctl is-active --quiet "$unit" 2>/dev/null; then
        en="$(systemctl is-enabled "$unit" 2>/dev/null)" || true
        if [[ "$sw" -eq 1 || "$en" == "disabled" || "$en" == masked* ]]; then
            echo "    (not running: $unit is switched off; left as it is)"
            return 2
        fi
    fi
    if systemctl restart "$unit" 2>/dev/null; then
        echo "    ✅ $unit restarted"
        return 0
    fi
    echo "    ❌ $unit was not restarted. See: systemctl status $unit" >&2
    return 1
}

nftban_system_restart() {
    local target="${1:-all}"

    # v1.241: words after the target were dropped and the target was restarted.
    (( $# < 2 )) || nftban_refuse_extra_args "restart ${target}" \
        "Usage: nftban restart [all|nftables|suricata|login|timers]" "${@:2}" || return 1

    # v1.238: help needs no privileges (the help arm below only prints).
    if [[ $EUID -ne 0 && "$target" != "help" && "$target" != "--help" && "$target" != "-h" ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (restart services)" >&2
        return 1
    fi

    local _rc _sw=0 _restarted=0
    local -a _failed=()
    nftban_is_enabled || _sw=$?

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan System Restart"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    case "$target" in
        all)
            echo "Restarting all NFTBan services..."
            echo ""

            # Core NFTBan daemon
            echo "  Restarting nftband.service..."
            _rc=0; _nftban_restart_unit nftband.service "$_sw" || _rc=$?
            case $_rc in 0) _restarted=1 ;; 1) _failed+=("nftband.service") ;; esac

            # nftables — v1.234 R-11: NOT `systemctl restart nftables.service`, which
            # re-loads the boot projection and drops live bans/ports/whitelist. The
            # supported path converges through the atomic rebuild (after the daemon
            # restart above, so the rebuild's reconcile can reach it).
            echo "  Converging nftables (nftban nftables restart)..."
            if [[ $_sw -eq 1 ]]; then
                echo "    (NFTBan is switched off; the firewall rules are left as they are)"
            elif "${NFTBAN_BIN:-/usr/sbin/nftban}" nftables restart; then
                _restarted=1
            else
                echo "    ⚠ nftables convergence FAILED — see above; run: nftban firewall rebuild"
                _failed+=("nftables")
            fi

            # Suricata (if enabled)
            if declare -f nftban_service_is_enabled &>/dev/null && nftban_service_is_enabled "suricata"; then
                echo "  Restarting suricata.service..."
                _rc=0; _nftban_restart_unit suricata.service 0 || _rc=$?
                case $_rc in 0) _restarted=1 ;; 1) _failed+=("suricata.service") ;; esac
            elif command -v suricata &>/dev/null; then
                echo "  Suricata: disabled in config (skipping)"
            fi

            # v1.52.0: Login monitor runs inside nftband — restarting daemon covers it
            echo "  Login monitor: handled by nftband restart above"
            ;;
        nftables)
            # v1.234 R-11: the supported path (atomic rebuild, state preserved).
            "${NFTBAN_BIN:-/usr/sbin/nftban}" nftables restart || return $?
            _restarted=1
            ;;
        suricata)
            echo "Restarting Suricata..."
            _sw=0; nftban_service_is_enabled "suricata" || _sw=1
            _rc=0; _nftban_restart_unit suricata.service "$_sw" || _rc=$?
            case $_rc in 0) _restarted=1 ;; 1) _failed+=("suricata.service") ;; esac
            ;;
        login)
            # v1.52.0: Login monitor runs inside nftband — restart daemon
            echo "Restarting nftband (includes login monitor)..."
            _rc=0; _nftban_restart_unit nftband.service "$_sw" || _rc=$?
            case $_rc in 0) _restarted=1 ;; 1) _failed+=("nftband.service") ;; esac
            ;;
        timers)
            echo "Restarting the enabled NFTBan timers..."
            _nftban_timers_control "restart" || _failed+=("timers (named above)")
            _restarted=1   # every timer was handled; a disabled one is left as it is
            ;;
        help|--help|-h)
            echo "Usage: nftban restart [TARGET]"
            echo ""
            echo "Targets:"
            echo "  all       - Restart all NFTBan services (default)"
            echo "  nftables  - Rebuild the NFTBan ruleset atomically (state preserved)"
            echo "  suricata  - Restart Suricata IDS"
            echo "  login     - Restart login monitoring"
            echo "  timers    - Restart the timers that are enabled (never starts a disabled one)"
            return 0
            ;;
        *)
            echo "ERROR: Unknown target: $target" >&2
            echo "Use 'nftban restart help' for usage" >&2
            return 1
            ;;
    esac

    echo ""
    # v1.241: failures were printed and the command still said "Done." with exit 0.
    if (( ${#_failed[@]} > 0 )); then
        local IFS=' '
        echo "FAILED, not restarted: ${_failed[*]}" >&2
        return 1
    fi
    if [[ $_restarted -eq 0 ]]; then
        echo "Nothing was restarted." >&2
        return 1
    fi
    echo "Done."
    return 0
}

# =============================================================================
# SERVICE STATUS - Show status of all services
# =============================================================================

nftban_system_status() {
    local json_mode="${1:-}"

    # Check for NFTBAN_JSON env var (set by cmd entry point)
    if [[ "${NFTBAN_JSON:-}" == "true" ]]; then
        json_mode="--json"
    fi

    # Use centralized status if available
    if declare -f nftban_services_status &>/dev/null; then
        nftban_services_status "$json_mode"
        return $?
    fi

    # Check kernel kill-switch
    local kernel_disabled="false"
    if grep -q 'nftban=disabled' /proc/cmdline 2>/dev/null; then
        kernel_disabled="true"
    fi

    # Collect service statuses
    local nft_status
    nft_status=$(systemctl is-active nftables.service 2>/dev/null || echo "inactive")

    local nftban_status
    nftban_status=$(systemctl is-active nftband.service 2>/dev/null || echo "inactive")

    local suri_status="not_installed"
    local suri_installed="false"
    if command -v suricata &>/dev/null; then
        suri_installed="true"
        suri_status=$(systemctl is-active suricata.service 2>/dev/null || echo "inactive")
    fi

    # v1.52.0: Login monitor runs inside nftband — check config + daemon
    local login_status="inactive"
    if systemctl is-active nftband >/dev/null 2>&1; then
        local _lm_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/login/main.conf"
        local _lm_en="false"
        [[ -f "${_lm_conf}.local" ]] && _lm_en=$(grep -m1 '^NFTBAN_LOGIN_MONITOR_ENABLED=' "${_lm_conf}.local" 2>/dev/null | cut -d'"' -f2 || echo "false")
        [[ "$_lm_en" != "true" ]] && [[ -f "$_lm_conf" ]] && _lm_en=$(grep -m1 '^NFTBAN_LOGIN_MONITOR_ENABLED=' "$_lm_conf" 2>/dev/null | cut -d'"' -f2 || echo "false")
        [[ "$_lm_en" == "true" ]] && login_status="active" || true
    fi

    # JSON output mode
    if [[ "$json_mode" == "--json" || "$json_mode" == "-j" ]]; then
        # Collect timer statuses for JSON
        local timers_json="["
        local first_timer="true"
        local timers=(
            "nftban-maintenance.timer"
            "nftban-health.timer"
            "nftban-core-feeds.timer"
            "nftban-core-geoip.timer"
            "nftban-unified-exporter.timer"
            "nftban-watchdog.timer"
            "nftban-queue.timer"
            "nftban-rbl-check.timer"
            "nftban-suricata-update.timer"
            "nftban-snapshot.timer"
            "nftban-pro-inventory.timer"
            "nftban-pro-health.timer"
            "nftban-pro-license.timer"
            "nftban-update-check.timer"
        "nftban-update-apply.timer"
        )
        for timer in "${timers[@]}"; do
            if systemctl list-unit-files "$timer" &>/dev/null 2>&1; then
                local t_status t_enabled
                t_status=$(systemctl is-active "$timer" 2>/dev/null || echo "inactive")
                t_enabled=$(systemctl is-enabled "$timer" 2>/dev/null || echo "disabled")
                [[ "$first_timer" == "true" ]] || timers_json+=","
                first_timer="false"
                timers_json+="{\"name\":\"$timer\",\"status\":\"$t_status\",\"enabled\":\"$t_enabled\"}"
            fi
        done
        timers_json+="]"

        cat <<EOF
{"kernel_disabled":$kernel_disabled,"services":{"nftables":"$nft_status","nftband":"$nftban_status","suricata":"$suri_status","suricata_installed":$suri_installed,"login_monitor":"$login_status"},"timers":$timers_json}
EOF
        return 0
    fi

    # Human-readable output
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan Service Status"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if [[ "$kernel_disabled" == "true" ]]; then
        echo "KERNEL: nftban=disabled (emergency kill-switch active)"
        echo ""
    fi

    echo "Services:"
    echo "  nftables:         $nft_status"
    echo "  nftband:          $nftban_status"
    if [[ "$suri_installed" == "true" ]]; then
        echo "  suricata:         $suri_status"
    else
        echo "  suricata:         not installed"
    fi
    echo "  login-monitor:    $login_status"

    echo ""
    echo "Timers:"
    _nftban_timers_status

    echo ""
}

# =============================================================================
# TIMER CONTROL HELPER
# =============================================================================

# Loads cli/cmd_timers.sh on demand (the per-timer enable/disable owner).
_nftban_system_load_timers() {
    if ! declare -F cmd_timers_enable >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/cli/cmd_timers.sh" || true
    fi
    declare -F cmd_timers_enable >/dev/null 2>&1 && return 0
    echo "ERROR: the timers module could not be loaded (${NFTBAN_LIB_DIR}/cli/cmd_timers.sh); nothing was changed" >&2
    return 1
}

# v1.241 (row 511, owner): restart only. Enable/disable go through `nftban timers` one timer at a
# time; a restart never starts a disabled timer (a disabled opt-in timer such as update-apply or
# PRO would otherwise run until the next reboot).
_nftban_timers_control() {
    local action="$1"

    local timers=(
        "nftban-maintenance.timer"
        "nftban-health.timer"
        "nftban-core-feeds.timer"
        "nftban-core-geoip.timer"
        "nftban-unified-exporter.timer"
        "nftban-watchdog.timer"
        "nftban-queue.timer"
        "nftban-rbl-check.timer"
        "nftban-suricata-update.timer"
        "nftban-snapshot.timer"
        "nftban-pro-inventory.timer"
        "nftban-pro-health.timer"
        "nftban-pro-license.timer"
        "nftban-update-check.timer"
        "nftban-update-apply.timer"
    )

    local timer failed=0
    for timer in "${timers[@]}"; do
        if systemctl list-unit-files "$timer" &>/dev/null 2>&1; then
            case "$action" in
                restart)
                    if systemctl is-enabled --quiet "$timer" 2>/dev/null; then
                        if systemctl restart "$timer" 2>/dev/null; then
                            echo "  Restarted: $timer"
                        else
                            echo "  ❌ Not restarted: $timer. See: systemctl status $timer" >&2
                            failed=1
                        fi
                    else
                        echo "  Not enabled (left as is): $timer"
                    fi
                    ;;
            esac
        fi
    done
    [[ $failed -eq 0 ]]
}

_nftban_timers_status() {
    local timers=(
        "nftban-maintenance.timer"
        "nftban-health.timer"
        "nftban-core-feeds.timer"
        "nftban-core-geoip.timer"
        "nftban-unified-exporter.timer"
        "nftban-watchdog.timer"
        "nftban-queue.timer"
        "nftban-rbl-check.timer"
        "nftban-suricata-update.timer"
        "nftban-snapshot.timer"
        "nftban-pro-inventory.timer"
        "nftban-pro-health.timer"
        "nftban-pro-license.timer"
        "nftban-update-check.timer"
        "nftban-update-apply.timer"
    )

    for timer in "${timers[@]}"; do
        if systemctl list-unit-files "$timer" &>/dev/null 2>&1; then
            local status
            status=$(systemctl is-active "$timer" 2>/dev/null || echo "inactive")
            local enabled
            enabled=$(systemctl is-enabled "$timer" 2>/dev/null || echo "disabled")
            printf "  %-30s %s (%s)\n" "$timer" "$status" "$enabled"
        fi
    done
}

# =============================================================================
# COMMAND HANDLER
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_system="enable disable restart"

nftban_cmd_system() {
    local action="${1:-}"

    # Check for --json flag and export for submodules
    for arg in "$@"; do
        if [[ "$arg" == "--json" || "$arg" == "-j" ]]; then
            export NFTBAN_JSON="true"
        fi
    done

    # Show banner if available (skip in JSON mode)
    if [[ "${NFTBAN_JSON:-}" != "true" ]] && [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        if declare -f nftban_banner &>/dev/null; then
            nftban_banner 2>/dev/null || true
        fi
    fi

    case "$action" in
        enable)
            shift
            nftban_system_enable "$@"
            ;;
        disable)
            shift
            nftban_system_disable "$@"
            ;;
        restart)
            shift
            nftban_system_restart "$@"
            ;;
        status|services)
            shift
            nftban_system_status "$@"
            ;;
        help|--help|-h)
            _nftban_system_help
            ;;
        "")
            # v1.241 UX-4 (UX-SYSTEM-COMMAND-SHOWS-OTHER-COMMANDS-HELP-NO-OWN-ACTION): bare
            # `nftban system` answers "what is running?" (read-only, same as
            # `nftban services status`) and names the next command, instead of
            # printing the help of other verbs. Full help: nftban system --help.
            nftban_system_status || return $?
            echo ""
            echo "Next: nftban system --help   (enable, disable, restart, kernel emergency bypass)"
            ;;
        *)
            _nftban_system_help
            return 1
            ;;
    esac
}

_nftban_system_help() {
    cat <<EOF
NFTBan Service Control

USAGE:
    nftban enable [TARGET]         Enable NFTBan services
    nftban disable [TARGET]        Disable NFTBan services
    nftban restart [TARGET]        Restart NFTBan services
    nftban services status [--json] Show service status

OPTIONS:
    --json, -j    Output in JSON format (machine-readable)

TARGETS:
    all       - All NFTBan services (default for enable/restart)
    nftables  - nftables firewall management
    suricata  - Suricata IDS
    login     - Login monitoring
    timers    - Maintenance timers (enable/disable: one at a time, see nftban timers)

EXAMPLES:
    # Enable everything
    nftban enable

    # Disable Suricata only
    nftban disable suricata

    # Restart all services
    nftban restart

    # Check status
    nftban services status

    # Check status (JSON for scripts/automation)
    nftban services status --json

    # EMERGENCY: Disable all NFTBan (asks for 'yes', --yes without a terminal; the rules stay loaded, unmanaged)
    nftban disable all

    # EMERGENCY: also remove the NFTBan rules from the kernel now
    nftban disable all --flush-rules

CONFIGURATION:
    ${NFTBAN_CONFIG_DIR}/conf.d/services.conf        - Service settings
    ${NFTBAN_CONFIG_DIR}/conf.d/services.conf.local  - User overrides

    Edit services.conf.local instead of services.conf to preserve
    settings across package updates.

KERNEL EMERGENCY BYPASS (v1.235):
    Add 'nftban=disabled' to the kernel command line for ONE boot: no NFTBan
    rule is loaded during that boot (the NFTBan boot projection is made inert
    before nftables.service runs) and no NFTBan daemon, timer or recovery path
    starts. Foreign firewall rules still load. Your stored choice
    (NFTBAN_ENABLED) is NOT changed: the next normal boot returns to it.
    'nftban status' shows whether the bypass held ("guarantee met") or had to
    remove NFTBan rules late ("late recovery", a divergence).
    Note: NFTBAN_STARTUP_DELAY does NOT delay rule loading; it is not a
    recovery window.

    At GRUB menu:
    1. Press 'e' to edit boot entry
    2. Add 'nftban=disabled' to kernel line
    3. Press Ctrl+X to boot

See also: nftban services status
EOF
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_system
export -f nftban_system_enable
export -f nftban_system_disable
export -f nftban_system_restart
export -f nftban_system_status

# =============================================================================
# LICENSE
# =============================================================================
# Mozilla Public License 2.0 (MPL-2.0)
# Copyright (c) 2024-2026 Antonios Voulvoulis
# Contact: contact@nftban.com | Website: https://nftban.com
# =============================================================================
