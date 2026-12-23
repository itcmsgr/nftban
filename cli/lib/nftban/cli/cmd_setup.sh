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
# NFTBan - Setup Wizard CLI Handler
# =============================================================================

# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Interactive setup wizard for first-time installation
#
# meta:name="cmd_setup"
# meta:type="cli"
# meta:header="Setup Wizard CLI Handler"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Interactive setup wizard for first-time installation"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-06"
# meta:updated_date="2025-11-24"
# =============================================================================


# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_SETUP_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_SETUP_LOADED=1

# =============================================================================

# MAIN CLI HANDLER
# =============================================================================


nftban_cmd_setup() {
    # Interactive setup wizard for first-time installation
    # Args: [--auto] for non-interactive mode

    # CLI-004 fix: Handle --help before interactive mode
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || "${1:-}" == "help" ]]; then
        echo "Usage: nftban setup [--auto]"
        echo ""
        echo "Interactive setup wizard for first-time NFTBan installation."
        echo ""
        echo "Options:"
        echo "  --auto    Non-interactive mode (answers every question with the default, incl. the repair)"
        echo "  --help    Show this help message"
        echo ""
        echo "The wizard will:"
        echo "  1. Fix all permissions (nftban permissions enforce)"
        echo "  2. Create missing directories (nftban health fix directories)"
        echo "  3. Run health check (nftban health check); on a non-zero exit, offer"
        echo "     the repair (nftban health diagnostics --auto-heal)"
        echo "  4. Enable NFTBan services (optional)"
        return 0
    fi

    local AUTO_MODE=false
    if [[ "${1:-}" == "--auto" ]]; then
        AUTO_MODE=true
    fi

    # Show banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        if [[ $(type -t nftban_banner) == "function" ]]; then
            nftban_banner
        fi
    fi
    echo ""

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "🚀 NFTBan First-Time Setup Wizard"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "This wizard will:"
    echo "  ✓ Fix all permissions"
    echo "  ✓ Create missing directories"
    echo "  ✓ Verify system configuration"
    echo "  ✓ Enable NFTBan (optional)"
    echo ""

    if [[ "$AUTO_MODE" == false ]]; then
        read -p "Continue? (y/n) [y]: " CONTINUE
        CONTINUE=${CONTINUE:-y}
        if [[ "$CONTINUE" != "y" && "$CONTINUE" != "Y" ]]; then
            echo "Setup cancelled."
            return 0
        fi
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Step 1/4: Fixing Permissions"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if nftban permissions enforce; then
        echo "  ✅ Permissions fixed"
    else
        echo "  ⚠️  Permission fix had warnings (may be OK)"
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Step 2/4: Creating Missing Directories"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # v1.240 (BUG-HEALTH-AUTOHEAL-CALLERS-REPAIR-NOTHING): this step used to run
    # `nftban health check --auto-heal`, the read-only truth check that ignores --auto-heal,
    # and then printed "All directories created". It now runs the existing directory repair
    # (FHS spec directories) and reports its exit code.
    local _setup_rc=0
    nftban health fix directories || _setup_rc=$?
    if [[ $_setup_rc -eq 0 ]]; then
        echo "  ✅ Directory repair ran (nftban health fix directories, exit 0; see the lines above)"
    else
        echo "  ⚠️  nftban health fix directories exit ${_setup_rc} (see the lines above)"
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Step 3/4: Running Health Check"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # v1.240: the verdict is the exit code of `nftban health check` (protection truth:
    # 0 = protected, idle or converging; 1 = degraded; 2 = down or not collected).
    # The old text matched "Overall Status:" lines that this command never prints, so it
    # fell through to guesses about GeoIP/mail and claimed "SSH port protected: Yes".
    local _setup_hc_rc=0
    HEALTH_OUTPUT=$(nftban health check 2>&1) || _setup_hc_rc=$?

    if [[ $_setup_hc_rc -eq 0 ]]; then
        echo "  ✅ nftban health check: exit 0 (protected, idle or converging)"
        HEALTH_OK=true
    else
        case "$_setup_hc_rc" in
            1) echo "  ⚠️  nftban health check: exit 1 (degraded)" ;;
            2) echo "  ⚠️  nftban health check: exit 2 (down, or the truth could not be collected)"
               echo "     Before Step 4 this is expected when NFTBan is not enabled yet." ;;
            *) echo "  ⚠️  nftban health check: exit ${_setup_hc_rc}" ;;
        esac
        echo ""

        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "What do you want to do?"
        echo ""
        echo "  A) Repair now: nftban health diagnostics --auto-heal"
        echo "  B) Continue without repair"
        echo "  C) Show the health check output"
        echo ""

        if [[ "$AUTO_MODE" == true ]]; then
            CHOICE="A"
            echo "Auto mode: Choosing A (repair)"
        else
            read -p "Choose A, B, or C [A]: " CHOICE
            CHOICE=${CHOICE:-A}
        fi

        case "$CHOICE" in
            A|a)
                echo ""
                echo "Running: nftban health diagnostics --auto-heal"
                # The existing repair entry: the extended checks plus their fixes. Without
                # firewall authority it prints "Auto-heal: DISABLED for this run" and only checks.
                _setup_rc=0
                nftban health diagnostics --auto-heal || _setup_rc=$?
                if [[ $_setup_rc -eq 0 ]]; then
                    echo "  ✅ Repair ran (nftban health diagnostics --auto-heal, exit 0)"
                else
                    echo "  ⚠️  nftban health diagnostics --auto-heal exit ${_setup_rc}: errors remain (see above)"
                fi
                HEALTH_OK=true
                ;;
            C|c)
                echo ""
                echo "Here are the details:"
                echo ""
                echo "$HEALTH_OUTPUT"
                echo ""
                read -p "Press ENTER to continue setup..."
                HEALTH_OK=true
                ;;
            B|b|*)
                echo ""
                echo "  ⊘ OK, continuing without repair..."
                HEALTH_OK=true
                ;;
        esac
    fi

    # Always show "what to do next" after health check
    if [[ "$HEALTH_OK" == true ]]; then
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "What to do next:"
        echo "  👉 Continue to Step 4 to ENABLE your firewall"
        echo "  👉 Then check the result: nftban health"
        echo ""
        if [[ "$AUTO_MODE" == false ]]; then
            read -p "Press ENTER to continue to Step 4..."
        fi
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Step 4/4: Enable NFTBan Firewall"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if [[ "$AUTO_MODE" == true ]]; then
        ENABLE_NOW="n"
    else
        echo "Enable NFTBan firewall now?"
        echo ""
        echo "  • yes - Enable and start firewall (recommended for new servers)"
        echo "  • no  - Skip for now (configure manually later)"
        echo ""
        read -p "Enable now? (y/n) [n]: " ENABLE_NOW
        ENABLE_NOW=${ENABLE_NOW:-n}
    fi

    local _setup_enabled=skipped
    if [[ "$ENABLE_NOW" == "y" || "$ENABLE_NOW" == "Y" ]]; then
        echo ""
        if nftban enable; then
            _setup_enabled=yes
            echo ""
            echo "  ✅ nftban enable: exit 0"
        else
            _setup_enabled=failed
            echo ""
            echo "  ⚠️  Enable had issues - check output above"
        fi
    else
        echo "  ⊘ Skipped (you can enable later with: nftban enable)"
    fi

    # =============================================================================
    # Summary
    # =============================================================================
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Setup finished"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if [[ "$_setup_enabled" == yes ]]; then
        # v1.241 UX-13d: facts only. This screen measures nothing; the state comes from the
        # commands it names. It used to promise safety, also after a failed enable, and to
        # recommend 'nftban profile enable <name>', which does not exist.
        echo "NFTBan is enabled. To see what is in force now:"
        echo "  • nftban status    (firewall state and the state of each module)"
        echo "  • nftban health    (kernel and daemon checks)"
        echo ""
        echo "Before you close this session, test a NEW SSH login to this server."
        echo "If the output above says PENDING CONFIRM, run the 'nftban firewall confirm' command it"
        echo "printed; without it the change is rolled back automatically."
        echo ""
        echo "What NFTBan can block, each only while its module is switched on:"
        echo "  • repeated failed logins    (nftban login status)"
        echo "  • port scans                (nftban portscan status)"
        echo "  • addresses in threat feeds (nftban feeds status)"
        echo ""
        echo "Next steps (optional, from a root shell):"
        echo "  • Choose modules by answering 3 questions: nftban wizard"
        echo "    (saves the answers in /etc/nftban/nftban.conf.local, then switches on the login monitor"
        echo "    and the modules you chose; it does not open ports)"
        echo "  • Open a port for everyone:       nftban port add 80 tcp in"
        echo "  • Open a port for one address:    nftban port allow add 3306 from <IP>"
        echo "  • Block a country:                nftban geoban ban <CC>   (example: CN)"
        echo ""
        echo "Current settings (read-only): nftban profile show"
    elif [[ "$_setup_enabled" == failed ]]; then
        echo "'nftban enable' did not finish. Do not assume that the server is protected."
        echo "  1. Read the lines above for the reason"
        echo "  2. Check the state: nftban status"
        echo "  3. Try again: nftban enable"
    else
        echo "NFTBan is installed but this setup did not enable it."
        echo ""
        echo "To enable manually:"
        echo "  1. Review config: /etc/nftban/nftban.conf"
        echo "  2. Enable firewall: nftban enable"
        echo "  3. Check status: nftban status"
    fi

    echo ""
    echo "📖 Documentation: https://github.com/itcmsgr/nftban/wiki"
    echo "🆘 Help: nftban help"
    echo "🩺 Health check: nftban health check"
    echo ""

    return 0
}

# =============================================================================

# HELP
# =============================================================================


nftban_setup_help() {
    cat <<'EOF'
🐧🛡️ NFTBan v1.0.0 - Setup Wizard
ban · unban · protect

Usage:
  nftban setup              # Interactive setup wizard
  nftban setup --auto       # Non-interactive mode
  nftban setup help         # Show this help

Description:
  First-time setup wizard that automatically:
    • Fixes all permission issues
    • Creates missing directories
    • Verifies system health
    • Optionally enables NFTBan

  Perfect for first-time installation or after upgrades.

Examples:
  nftban setup              # Run interactive setup
  nftban setup --auto       # Run without prompts

When to use:
  • Right after fresh installation
  • After upgrading NFTBan
  • When health check shows errors
  • If "nftban enable" fails

What it does:
  1. Runs: nftban permissions enforce
  2. Runs: nftban health fix directories
  3. Runs: nftban health check (read-only); if it does not exit 0, offers the repair
     nftban health diagnostics --auto-heal (--auto chooses it)
  4. Asks if you want to enable NFTBan

EOF
}

# Handle help
if [[ "${1:-}" == "help" || "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    nftban_setup_help
    return 0
fi

# Export the main function
export -f nftban_cmd_setup
