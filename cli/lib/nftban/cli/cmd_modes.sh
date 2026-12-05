#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.7.0 - Detection Modes Overview CLI Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Unified overview of detection modes across all protection modules
#
# meta:name="cmd_modes"
# meta:type="cli"
# meta:header="Detection Modes Overview"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Display unified overview of detection modes for all protection modules"
# meta:input="None (reads configuration files)"
# meta:output="Formatted table showing configured vs effective modes"
#
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/portscan/main.conf,/etc/nftban/conf.d/ddos/main.conf,/etc/nftban/conf.d/login/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# meta:created_date="2026-02-02"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${NFTBAN_CMD_MODES_LOADED:-}" ]] && return 0
NFTBAN_CMD_MODES_LOADED="true"

# =============================================================================
# CONFIGURATION
# =============================================================================

: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"

# EVE file path (shared across modules)
: "${SURICATA_EVE_FILE:=${NFTBAN_LOG_DIR:-/var/log/nftban}/suricata/eve-alerts.json}"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Check if Suricata service is running
_modes_suricata_is_running() {
    systemctl is-active --quiet suricata.service 2>/dev/null || \
    systemctl is-active --quiet nftban-suricata.service 2>/dev/null
}

# Check EVE file freshness, returns seconds since last modification
# Returns empty string if file doesn't exist
_modes_eve_freshness() {
    local eve_file="${SURICATA_EVE_FILE}"
    
    # Check module-specific EVE paths first
    for module_eve in \
        "${PORTSCAN_SURICATA_EVE_FILE:-}" \
        "${DDOS_SURICATA_EVE_FILE:-}" \
        "${LOGIN_SURICATA_EVE_FILE:-}"; do
        if [[ -n "$module_eve" && -f "$module_eve" ]]; then
            eve_file="$module_eve"
            break
        fi
    done
    
    # Fallback to default
    if [[ ! -f "$eve_file" ]]; then
        eve_file="${NFTBAN_LOG_DIR:-/var/log/nftban}/suricata/eve-alerts.json"
    fi
    
    if [[ ! -f "$eve_file" ]]; then
        echo ""
        return 1
    fi
    
    local mtime now age
    # Use -L to follow symlinks (eve-alerts.json -> eve.json)
    mtime=$(stat -L -c %Y "$eve_file" 2>/dev/null) || return 1
    now=$(date +%s)
    age=$((now - mtime))
    echo "$age"
}

# Format age in human-readable format
_modes_format_age() {
    local seconds="$1"
    
    if [[ -z "$seconds" || "$seconds" -lt 0 ]]; then
        echo "N/A"
        return
    fi
    
    if [[ $seconds -lt 60 ]]; then
        echo "${seconds}s ago"
    elif [[ $seconds -lt 3600 ]]; then
        local mins=$((seconds / 60))
        echo "${mins}m ago"
    elif [[ $seconds -lt 86400 ]]; then
        local hours=$((seconds / 3600))
        echo "${hours}h ago"
    else
        local days=$((seconds / 86400))
        echo "${days}d ago"
    fi
}

# Read mode from config file
# Args: $1 = variable name, $2 = config file path
_modes_read_config() {
    local var_name="$1"
    local config_file="$2"
    local value=""
    
    if [[ -f "$config_file" ]]; then
        # Read from config file, handling .local override
        value=$(grep -E "^${var_name}=" "$config_file" 2>/dev/null | tail -1 | cut -d'"' -f2)
        
        # Check for .local override
        local local_file="${config_file}.local"
        if [[ -f "$local_file" ]]; then
            local local_value
            local_value=$(grep -E "^${var_name}=" "$local_file" 2>/dev/null | tail -1 | cut -d'"' -f2)
            [[ -n "$local_value" ]] && value="$local_value" || true
        fi
    fi
    
    echo "${value:-auto}"
}

# _modes_login_config — configured LOGIN_MODE through THE shared reader (v1.239.1 §3d(d)):
# lib/module_authority.sh nftban_login_mode_resolve reads the files nftband's LoginMon reads, in
# its order, central nftban.conf.local last. Before v1.239.1 this surface read
# conf.d/login/main.conf(.local) only and kept showing the old mode after
# `nftban config set login LOGIN_MODE=…` (which writes nftban.conf.local).
_modes_login_config() {
    local r mode=""
    if declare -F nftban_login_mode_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1; then
        r="$(nftban_login_mode_resolve)" || r=""
        mode="${r%%$'\t'*}"
    fi
    echo "${mode:-unknown}"
}

# Resolve effective mode based on config and Suricata availability
# Args: $1 = configured mode, $2 = suricata_running (true/false)
# v1.229.7 PR-5C — ddos/portscan rows CONSUME the published plan.
# ⛔ `_modes_resolve_effective` resolves `auto` itself (and even accepts
# `hybrid`, which v1.229.7 treats as unrenderable). On a read surface that let
# `nftban modes` report an effective mode the system never decided, and disagree
# with `nftban health` about whether a configured state is valid at all.
#   READ / REPORT MUST CONSUME THE EXISTING PLAN, NEVER RESOLVE.
# ⛔ SCOPE: ddos + portscan only. The Login row keeps the legacy path -- its mode
# provenance is unevaluated and imposing .7 semantics would change its behaviour.
_modes_effective_for() {   # <module> <configured> <suricata_running>
    local mod="$1"
    case "$mod" in
        ddos|portscan)
            if declare -F nftban_module_report_modes >/dev/null 2>&1; then
                local out eff
                out="$(nftban_module_report_modes "$mod" 2>/dev/null)" || out=""
                eff="$(sed -n 's/^NFTBAN_REPORT_EFFECTIVE_MODE=//p' <<<"$out")"
                [[ -n "$eff" ]] && { printf '%s' "$eff"; return 0; }
            fi
            # Plan unavailable is a legitimate answer on a read surface.
            printf 'unknown'; return 0 ;;
    esac
    _modes_resolve_effective "$2" "$3"
}

# _modes_login_effective <configured> — the mode nftband's LoginMon is RUNNING, from the daemon's
# own answer (lib/module_authority.sh nftban_login_daemon_mode, existing `modules` IPC); never the
# .7 module plan and never a CLI recomputation. "unavailable" when nftband gives no answer.
# v1.239.2 (v1.239.1 RC O3): the row recomputed auto as root (nftban_login_detect_mode) and said
# hybrid on Rocky 9.9 / 10.3 Enforcing while the confined daemon resolved classic. The configured
# value (<configured>, unused here) is shown in its own column.
# Always called inside $(...): sourcing the lib stays in the subshell.
_modes_login_effective() {
    declare -F nftban_login_daemon_mode >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
    local dm=""
    if declare -F nftban_login_daemon_mode >/dev/null 2>&1; then
        dm="$(nftban_login_daemon_mode 2>/dev/null)" || dm=""
    fi
    printf '%s' "${dm:-unavailable}"
}

# _modes_login_reason <configured> <effective> — where the Login row's effective mode comes from.
_modes_login_reason() {
    if [[ "$2" == unavailable ]]; then
        echo "nftband did not answer"
    elif [[ "$1" == unknown ]]; then
        echo "Config not readable; reported by nftband"
    elif [[ "$1" == auto ]]; then
        echo "Auto, resolved by nftband"
    elif [[ "$1" == "$2" ]]; then
        echo "Manually configured"
    else
        echo "nftband runs a different mode"
    fi
}

_modes_resolve_effective() {
    local config_mode="$1"
    local suricata_running="$2"
    
    case "$config_mode" in
        auto)
            if [[ "$suricata_running" == "true" ]]; then
                echo "suricata"
            else
                echo "classic"
            fi
            ;;
        classic|suricata|hybrid)
            echo "$config_mode"
            ;;
        unknown)
            # v1.239.1: the configured mode could not be read (see _modes_login_config).
            echo "unknown"
            ;;
        *)
            echo "classic"
            ;;
    esac
}

# Get reason for effective mode
# Args: $1 = configured mode, $2 = effective mode, $3 = suricata_running
#
# V127 UX-4: reason strings de-surfaced per Option A. Pre-V127 the auto
# branch emitted operator-facing "Suricata detected" / "No Suricata config"
# text in the default modes display. Replaced with neutral wording that
# still distinguishes the two auto-resolution outcomes (advanced vs
# classic effective mode) without naming the upstream tool. The third
# parameter is retained so callers in this file (and any external caller)
# need no signature update; it just no longer drives operator-facing text.
# (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-4)
_modes_get_reason() {
    local config_mode="$1"
    local effective_mode="$2"
    local suricata_running="$3"

    if [[ "$config_mode" == "unknown" ]]; then
        echo "Config not readable"
    elif [[ "$config_mode" == "auto" ]]; then
        if [[ "$suricata_running" == "true" ]]; then
            echo "Auto-resolved (advanced)"
        else
            echo "Auto-resolved (classic)"
        fi
    elif [[ "$config_mode" == "$effective_mode" ]]; then
        echo "Manually configured"
    else
        echo "Forced mode"
    fi
}

# =============================================================================
# MAIN COMMAND
# =============================================================================

nftban_cmd_modes() {
    local subcmd="${1:-}"
    
    case "$subcmd" in
        help|--help|-h)
            _modes_help
            return 0
            ;;
        --json)
            _modes_json
            return $?
            ;;
        "")
            _modes_overview
            return $?
            ;;
        *)
            echo "ERROR: Unknown subcommand '$subcmd'" >&2
            echo "Run 'nftban modes help' for usage" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# COMMAND: overview (default)
# =============================================================================

_modes_overview() {
    # Check Suricata status
    local suricata_running="false"
    if _modes_suricata_is_running; then
        suricata_running="true"
    fi
    
    # V127 UX-4: Suricata status string + "Suricata: RUNNING | EVE: ..."
    # display line removed from default overview per Option A full de-surface.
    # The suricata_running variable above is retained for _modes_resolve_effective
    # and _modes_get_reason (internal auto-mode resolution logic), and the
    # --json output below still emits the suricata.running + eve.* keys
    # unchanged so machine consumers see no wire-format regression.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-4)

    # Read module configurations
    local portscan_config ddos_config login_config
    portscan_config=$(_modes_read_config "PORTSCAN_MODE" "${NFTBAN_CONFIG_DIR}/conf.d/portscan/main.conf")
    ddos_config=$(_modes_read_config "DDOS_MODE" "${NFTBAN_CONFIG_DIR}/conf.d/ddos/main.conf")
    login_config=$(_modes_login_config)
    
    # Calculate effective modes
    local portscan_effective ddos_effective login_effective
    portscan_effective=$(_modes_effective_for portscan "$portscan_config" "$suricata_running")
    ddos_effective=$(_modes_effective_for ddos "$ddos_config" "$suricata_running")
    login_effective=$(_modes_login_effective "$login_config")
    
    # Get reasons
    local portscan_reason ddos_reason login_reason
    portscan_reason=$(_modes_get_reason "$portscan_config" "$portscan_effective" "$suricata_running")
    ddos_reason=$(_modes_get_reason "$ddos_config" "$ddos_effective" "$suricata_running")
    login_reason=$(_modes_login_reason "$login_config" "$login_effective")
    
    # Print formatted output
    echo ""
    echo "NFTBan Detection Modes Overview"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    printf "%-11s  %-8s  %-10s  %-20s\n" "Module" "Config" "Effective" "Reason"
    echo "──────────  ────────  ──────────  ────────────────────"
    printf "%-11s  %-8s  %-10s  %-20s\n" "Portscan" "$portscan_config" "$portscan_effective" "$portscan_reason"
    printf "%-11s  %-8s  %-10s  %-20s\n" "DDoS" "$ddos_config" "$ddos_effective" "$ddos_reason"
    local login_effective_text="$login_effective"
    [[ "$login_effective" == unavailable ]] && login_effective_text="Unavailable"
    printf "%-11s  %-8s  %-10s  %-20s\n" "Login" "$login_config" "$login_effective_text" "$login_reason"
    echo ""
    echo "To change modes:"
    echo "  nftban portscan mode set <auto|classic|suricata|hybrid>"
    echo "  nftban ddos mode set <auto|classic|suricata|hybrid>"
    echo ""
}

# =============================================================================
# COMMAND: --json
# =============================================================================

_modes_json() {
    # Check Suricata status
    local suricata_running="false"
    if _modes_suricata_is_running; then
        suricata_running="true"
    fi
    
    # Check EVE file
    local eve_age eve_status eve_ok="false"
    eve_age=$(_modes_eve_freshness) || true
    if [[ -n "$eve_age" ]]; then
        if [[ $eve_age -lt 60 ]]; then
            eve_status="ok"
            eve_ok="true"
        elif [[ $eve_age -lt 300 ]]; then
            eve_status="stale"
        else
            eve_status="old"
        fi
    else
        eve_status="not_found"
        eve_age="null"
    fi
    
    # Read module configurations
    local portscan_config ddos_config login_config
    portscan_config=$(_modes_read_config "PORTSCAN_MODE" "${NFTBAN_CONFIG_DIR}/conf.d/portscan/main.conf")
    ddos_config=$(_modes_read_config "DDOS_MODE" "${NFTBAN_CONFIG_DIR}/conf.d/ddos/main.conf")
    login_config=$(_modes_login_config)
    
    # Calculate effective modes
    local portscan_effective ddos_effective login_effective
    portscan_effective=$(_modes_effective_for portscan "$portscan_config" "$suricata_running")
    ddos_effective=$(_modes_effective_for ddos "$ddos_config" "$suricata_running")
    login_effective=$(_modes_login_effective "$login_config")
    
    # Get reasons
    local portscan_reason ddos_reason login_reason
    portscan_reason=$(_modes_get_reason "$portscan_config" "$portscan_effective" "$suricata_running")
    ddos_reason=$(_modes_get_reason "$ddos_config" "$ddos_effective" "$suricata_running")
    login_reason=$(_modes_login_reason "$login_config" "$login_effective")
    
    # Output JSON
    printf '{\n'
    printf '  "modules": {\n'
    printf '    "portscan": {\n'
    printf '      "config": "%s",\n' "$portscan_config"
    printf '      "effective": "%s",\n' "$portscan_effective"
    printf '      "reason": "%s"\n' "$portscan_reason"
    printf '    },\n'
    printf '    "ddos": {\n'
    printf '      "config": "%s",\n' "$ddos_config"
    printf '      "effective": "%s",\n' "$ddos_effective"
    printf '      "reason": "%s"\n' "$ddos_reason"
    printf '    },\n'
    printf '    "login": {\n'
    printf '      "config": "%s",\n' "$login_config"
    printf '      "effective": "%s",\n' "$login_effective"
    printf '      "reason": "%s"\n' "$login_reason"
    printf '    }\n'
    printf '  },\n'
    printf '  "suricata": {\n'
    printf '    "running": %s,\n' "$suricata_running"
    printf '    "eve": {\n'
    printf '      "status": "%s",\n' "$eve_status"
    printf '      "age_seconds": %s,\n' "$eve_age"
    printf '      "ok": %s\n' "$eve_ok"
    printf '    }\n'
    printf '  }\n'
    printf '}\n'
}

# =============================================================================
# COMMAND: help
# =============================================================================

_modes_help() {
    echo ""
    echo "NFTBan Detection Modes Overview"
    echo ""
    echo "USAGE:"
    echo "    nftban modes [options]"
    echo ""
    echo "OPTIONS:"
    echo "    --json      Output in JSON format (for scripts/API)"
    echo "    help        Show this help message"
    echo ""
    echo "DESCRIPTION:"
    echo "    Shows a unified view of detection modes across all protection modules"
    echo "    (Portscan, DDoS, Login). Each module can operate in different modes:"
    echo ""
    # V127 UX-4: Mode descriptions de-surfaced from Suricata-specific wording
    # per Option A. Mode names remain as the literal valid config values
    # (auto/classic/hybrid) so operators who need to set a non-default mode
    # via conf.d/<module>/main.conf still see the canonical enum. The
    # advanced/IDS-backed mode is documented as "advanced" without naming
    # the upstream tool; setting it explicitly still requires the literal
    # underlying mode value documented in the module's own config file.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-4)
    echo "    auto      - Automatically choose the available detection mode"
    echo "    classic   - Traditional log-based detection"
    echo "    hybrid    - Use classic and advanced detection together"
    echo ""
    echo "    The \"Effective\" column shows what mode is actually being used after"
    echo "    auto-detection resolves. The \"Reason\" column explains why."
    echo ""
    echo "OUTPUT COLUMNS:"
    echo "    Module      Protection module name"
    echo "    Config      Configured mode (from conf.d/<module>/main.conf)"
    echo "    Effective   Actual mode in use after auto-detection"
    echo "    Reason      Why this effective mode was chosen"
    echo "    Login: Effective is the mode nftband reports it is running;"
    echo "    Unavailable when nftband does not answer."
    echo ""
    echo "EXAMPLES:"
    echo "    nftban modes              # Show detection modes overview"
    echo "    nftban modes --json       # JSON output for scripts"
    echo ""
    echo "SEE ALSO:"
    echo "    nftban portscan status    # Detailed portscan module status"
    echo "    nftban ddos status        # Detailed DDoS module status"
    echo "    nftban login status       # Detailed login monitor status"
    echo ""
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_modes
export -f _modes_help

# =============================================================================
# AUTO-EXECUTE
# =============================================================================

# If script is sourced, export the main function
# If executed directly, run with args
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_modes "$@"
fi
