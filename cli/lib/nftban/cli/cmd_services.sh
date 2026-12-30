#!/usr/bin/env bash

# =============================================================================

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
# NFTBan - Services CLI Handler
# =============================================================================

# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Handle services status CLI commands
#
# meta:name="cmd_services"
# meta:type="cli"
# meta:header="Services CLI Command"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for system services status reporting"
# meta:inventory.files=""
# meta:inventory.binaries="systemctl"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# =============================================================================


# Strict mode
IFS=$'\n\t'
umask 027

# Load dependencies
SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
LIB_DIR="$(dirname "$SCRIPT_DIR")"

# Load services report core module if not already loaded
if [[ ! $(type -t nftban_report_services) == "function" ]]; then
    if [[ -f "${LIB_DIR}/core/nftban_report_services.sh" ]]; then
        # shellcheck source=/dev/null
        source "${LIB_DIR}/core/nftban_report_services.sh" || return 1
    else
        echo "ERROR: nftban_report_services.sh not found at ${LIB_DIR}/core" >&2
        return 1
    fi
fi

# Load output module for rendering
if [[ ! $(type -t nftban_render_banner) == "function" ]]; then
    if [[ -f "${LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${LIB_DIR}/core/nftban_output.sh" || return 1
    fi
fi

# =============================================================================

# SERVICES COMMAND HANDLER
# =============================================================================


nftban_cmd_services() {
    # Handle services subcommands
    # Args: $@ = services subcommand and arguments

    local subcmd="${1:-status}"
    local json_mode=false

    # Check for --json flag in arguments
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode=true && break || true
    done

    shift || true

    case "$subcmd" in
        status|list|detailed|"")
            # Show services status (terminal output - default detailed)
            # "list" is backwards compatible alias for "status"

            if [[ "$json_mode" == "true" ]]; then
                nftban_report_services "json"
            else
                # Show standard banner
                nftban_banner
                nftban_report_services "table"
            fi
            return $?
            ;;

        summary)
            # Show one-line summary
            nftban_report_services "summary"
            return $?
            ;;

        json|--json)
            # Show JSON output (backward compatibility)
            nftban_report_services "json"
            return $?
            ;;

        compact)
            # DEPRECATED: Use 'summary' instead
            nftban_report_services "summary"
            return $?
            ;;

        fix|start)
            # Auto-start stopped services
            nftban_services_fix
            return $?
            ;;

        check)
            # Check services and return exit code
            nftban_services_check_health
            return $?
            ;;

        help|--help|-h)
            nftban_services_show_help
            return 0
            ;;

        *)
            echo "ERROR: Unknown services subcommand: $subcmd" >&2
            echo "Run 'nftban services help' for usage information" >&2
            return 1
            ;;
    esac
}

# =============================================================================

# SERVICE MANAGEMENT FUNCTIONS
# =============================================================================


#
# nftban_services_fix - Auto-start stopped services
#
nftban_services_fix() {
    echo "════════════════════════════════════════════════════════════"
    echo "  Auto-Starting Services"
    echo "════════════════════════════════════════════════════════════"
    echo ""

    # Scan services first
    nftban_services_scan

    local fixed=0
    local failed=0

    # Try to start nftables
    if [[ -n "${NFTBAN_SERVICE_STATUS[nftables]:-}" ]]; then
        local info="${NFTBAN_SERVICE_STATUS[nftables]}"
        local status="${info%%|*}"

        if [[ "$status" != "RUNNING" ]]; then
            echo "Starting nftables service..."
            # v1.243: on SUSE a start would stop firewalld; the function refuses then and says why.
            # shellcheck source=/dev/null
            declare -F nftban_nftables_start >/dev/null || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh"
            if nftban_nftables_start; then
                if [[ -n "$(nftban_nftables_conflict_units)" ]] && ! systemctl is-active --quiet nftables.service 2>/dev/null; then
                    : # SUSE with loaded rules: said why, nothing to repair
                else
                    echo "  ✅ nftables started successfully"
                    fixed=$((fixed + 1))
                fi
            else
                echo "  ❌ Failed to start nftables"
                failed=$((failed + 1))
            fi
        else
            echo "✅ nftables already running"
        fi
    fi

    # v2.1: fail2ban removed - use native login monitoring instead
    # NFTBan now handles intrusion prevention directly

    echo ""
    echo "Summary: ${fixed} started, ${failed} failed"
    echo ""

    # v1.241: a service that did not start is a failure of the command (it exited 0).
    [[ $failed -eq 0 ]]
}

#
# nftban_services_check_health - Check services health (return code)
#
nftban_services_check_health() {
    # Scan services
    nftban_services_scan

    local issues=0

    # Check critical services. v1.241 (BUG-SERVICES-OMITS-NFTBAND-AND-SAYS-ALL-OPERATIONAL):
    # nftband is checked too; an unreadable state is reported as UNKNOWN and is an issue.
    local svc info status
    for svc in nftables nftband; do
        info="${NFTBAN_SERVICE_STATUS[$svc]:-}"
        status="${info%%|*}"
        case "$status" in
            RUNNING) ;;
            NOT_FOUND|"") echo "❌ $svc not found" >&2; issues=$((issues + 1)) ;;
            UNKNOWN) echo "? $svc state could not be read (UNKNOWN)" >&2; issues=$((issues + 1)) ;;
            *) echo "⚠ $svc is not running" >&2; issues=$((issues + 1)) ;;
        esac
    done

    if [[ $issues -eq 0 ]]; then
        echo "✅ All critical services are running"
        return 0
    else
        echo "❌ $issues service issues detected"
        return 1
    fi
}

#
# nftban_services_show_help - Show help message
#
nftban_services_show_help() {
    nftban_banner
    echo ""
    echo "USAGE:"
    echo "    nftban services <command>"
    echo ""
    echo "COMMANDS:"
    echo "    [detailed]          Show all services status (default, FHS-style table)"
    echo "    summary             Show one-line summary"
    echo "    json                Show JSON output"
    echo "    fix                 Auto-start stopped services"
    echo "    check               Check services health (returns exit code)"
    echo "    help                Show this help message"
    echo ""
    echo "EXAMPLES:"
    echo "    nftban services                     # Show services status (FHS-style table)"
    echo "    nftban services summary             # Output: 'Services: 2/2 running, 4/4 tools'"
    echo "    nftban services json | jq .         # JSON output for parsing"
    echo "    nftban services fix                 # Start stopped services"
    echo "    nftban services check && echo OK    # Health check with exit code"
    echo ""
    echo "SERVICES MONITORED:"
    echo "    • nftables         Netfilter firewall (required)"
    echo "    • nftband          NFTBan daemon (required)"
    echo "    • golang           GeoIP features (optional)"
    echo "    • mailx            Email notifications (optional)"
    echo "    • curl             Feed downloads (required)"
    echo "    • jq               JSON processing (optional)"
    echo ""
    echo "NOTE: NFTBan does not use fail2ban — it provides native login monitoring instead"
    echo ""
}

# Export main function
export -f nftban_cmd_services
