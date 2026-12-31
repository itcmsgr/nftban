#!/usr/bin/env bash
# =============================================================================
# NFTBan - Mail CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Handle mail-related CLI commands
#
# meta:name="cmd_mail"
# meta:type="cli"
# meta:header="Mail CLI Command"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for mail module commands"
# meta:input="Command line arguments for mail operations"
# meta:output="Mail command results"
# meta:depends="bash,nftban_mail.sh"
# meta:created_date="2025-11-05"
#
# meta:inventory.files="nftban_mail.sh,nftban_output.sh,strict.sh,version.sh,json_output.sh"
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================

# Load dependencies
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

# Load JSON helper for --json support
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# Strict mode settings
IFS=$'\n\t'
umask 027

# Load dependencies
SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
LIB_DIR="$(dirname "$SCRIPT_DIR")"

# Load mail core module if not already loaded
if [[ ! $(type -t nftban_mail_check_status) == "function" ]]; then
    if [[ -f "${LIB_DIR}/core/nftban_mail.sh" ]]; then
        # shellcheck source=/dev/null
        source "${LIB_DIR}/core/nftban_mail.sh" || return 1
    else
        echo "ERROR: nftban_mail.sh not found at ${LIB_DIR}/core" >&2
        return 1
    fi
fi

# Load panel common module for admin email detection
if [[ -f "${LIB_DIR}/lib/nftban_panel_common.sh" ]]; then
    # shellcheck source=/dev/null
    source "${LIB_DIR}/lib/nftban_panel_common.sh" 2>/dev/null || true
fi

# =============================================================================
# MAIL COMMAND HANDLER
# =============================================================================

cmd_mail_help() {
    echo "Usage: nftban mail <subcommand>"
    echo ""
    echo "Subcommands:"
    echo "  setup <email> [options]  Quick email configuration"
    echo "  status                   Check mail system status"
    echo "  port-status              Check mail ports in firewall"
    echo "  test [email]             Send test email"
    echo "  spool                    Mail spool management"
    echo "  {content} {email}        Send a text (in quotes) or a file to an email address"
    echo "  help                     Show this help"
    echo ""
    echo "Setup Options:"
    echo "  --all       Also switch on the daily report email (timer nftban-report-daily.timer)"
    echo "  --test      Send test email after setup"
    echo "  --dry-run   Show what would be written (no changes)"
    echo "  --show      Show current email configuration"
    echo ""
    echo "Examples:"
    echo "  nftban mail setup admin@example.com --all --test"
    echo "  nftban mail setup --show"
    echo "  nftban mail 'Server restarted' admin@example.com"
    echo "  nftban mail test"
    echo "  nftban mail test --dry-run   # validate mail config (recipient + transport) without sending"
}

# =============================================================================
# SETUP HELPER
# =============================================================================

# v1.242 (BUG-MAIL-SETUP-NOTIFICATION-TRIGGERS-HAVE-NO-READER): the real state of the daily report
# email: the timer that makes the report and the two settings 'nftban report run' reads.
_mail_daily_report_state() {
    local rcpt t
    rcpt="$(_mail_daily_report_setting STATS_EMAIL_RECIPIENTS)"
    t="$(systemctl is-active nftban-report-daily.timer 2>/dev/null)" || true
    if [[ ! "$(_mail_daily_report_setting STATS_EMAIL_ENABLED)" =~ ^([Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1|[Oo][Nn])$ || -z "$rcpt" ]]; then
        echo "off (switch on: nftban mail setup <email> --all)"
    elif [[ "$t" != active ]]; then
        echo "off: set for ${rcpt}, but the timer is not active (nftban timers enable nftban-report-daily.timer)"
    else
        echo "on, every day about 06:00, to ${rcpt}"
    fi
}

# One effective setting: stats.conf < stats.conf.local < nftban.conf.local
_mail_daily_report_setting() (
    d="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d"
    # shellcheck source=/dev/null
    [[ ! -r "$d/stats.conf" ]] || source "$d/stats.conf" 2>/dev/null || true
    declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
    if declare -F _source_local >/dev/null 2>&1; then
        _source_local "$d/stats.conf.local"; nftban_config_apply_final_operator_overlay
    fi
    printf '%s' "${!1:-}"
)

# Switch on the daily report email: its settings (stats.conf.local) and its timer.
# A recipient that the operator already set for reports stays.
_mail_daily_report_enable() {
    local email="$1" f="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/stats.conf.local" t=nftban-report-daily.timer
    # shellcheck source=/usr/lib/nftban/lib/nftban_config_kv.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh" || return 1
    if [[ ! -f "$f" ]]; then
        echo "# Overrides of stats.conf" > "$f" || return 1
        chmod 640 "$f" 2>/dev/null || true
        chown root:nftban "$f" 2>/dev/null || true
    fi
    nftban_config_kv_set "$f" STATS_EMAIL_ENABLED true || return 1
    [[ -n "$(_mail_daily_report_setting STATS_EMAIL_RECIPIENTS)" ]] || nftban_config_kv_set "$f" STATS_EMAIL_RECIPIENTS "$email" || return 1
    systemctl is-active --quiet "$t" 2>/dev/null || systemctl enable --now "$t" >/dev/null 2>&1
}

_mail_setup_show() {
    # Show effective email configuration
    # Sources config files to get current values

    local mail_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf"
    local mail_conf_local="${mail_conf}.local"

    # Source configs to get current values
    # shellcheck source=/dev/null
    [[ -f "$mail_conf" ]] && source "$mail_conf" 2>/dev/null || true
    # shellcheck source=/dev/null
    # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
    declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
    _source_local "$mail_conf_local"

    echo "Email Configuration Status"
    echo "=========================="
    echo ""
    echo "Global Settings:"
    echo "  Enabled:   ${NFTBAN_MAIL_ENABLED:-NO}"
    echo "  Recipient: ${NFTBAN_MAIL_RECIPIENT:-(not set)}"
    echo "  Method:    ${NFTBAN_MAIL_METHOD:-auto-detect}"
    echo "  Sender:    ${NFTBAN_SENDER:-nftban@$(timeout 2 hostname -f 2>/dev/null || hostname)}"
    echo ""
    echo "Automatic Email:"
    echo "  Daily report: $(_mail_daily_report_state)"
    echo "  No email is sent for a critical health result, for a ban or for a login; see: nftban health, nftban stats"
    if grep -qsE '^[[:space:]]*NFTBAN_MAIL_(ON_HEALTH_CRITICAL|DAILY_REPORT|ON_BAN|ON_LOGIN_ALERT)="?(YES|yes|true|1|on)' "$mail_conf_local"; then
        echo "  Not applied:  the NFTBAN_MAIL_ON_* and NFTBAN_MAIL_DAILY_REPORT lines in $mail_conf_local (nothing reads them)"
    fi
    echo ""
    echo "Per-Module Overrides (empty = uses global NFTBAN_MAIL_RECIPIENT):"
    echo "  Portscan:    ${PORTSCAN_NOTIFY_EMAIL_TO:-(global)}"
    echo "  RBL:         ${NFTBAN_RBL_ALERT_EMAIL:-(global)}"
    echo "  Updates:     ${NFTBAN_UPDATE_NOTIFY_EMAIL:-(global)}"
    echo "  Reports:     ${STATS_EMAIL_RECIPIENTS:-(global)}"
    echo "  CLI Reports: ${NFTBAN_MAIL_REPORT_RECIPIENT:-(global)}"
    echo ""
    echo "Config Files:"
    echo "  Main:  $mail_conf"
    echo "  Local: $mail_conf_local $([[ -f "$mail_conf_local" ]] && echo "(exists)" || echo "(not created)")"
}

nftban_cmd_mail() {
    # Handle mail subcommands
    # Args: $@ = mail subcommand and arguments

    # CLI-002 fix: Handle --help before any MTA checks
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        cmd_mail_help
        return 0
    fi

    local subcmd="${1:-help}"
    shift || true

    # Load output module for banner (used in help)
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
    fi

    case "$subcmd" in
        status)
            # Check mail system status
            nftban_mail_check_status
            return $?
            ;;

        port-status)
            # Check mail ports in firewall
            nftban_mail_check_ports
            return $?
            ;;

        test)
            # Send (or --dry-run validate) a test email
            local recipient="" dry_run=false _a
            local -a _extra=()
            for _a in "$@"; do
                case "$_a" in
                    --dry-run) dry_run=true ;;
                    -*) _extra+=("$_a") ;;
                    *) if [[ -z "$recipient" ]]; then recipient="$_a"; else _extra+=("$_a"); fi ;;
                esac
            done
            # v1.241: an unknown flag or a second address was dropped and the mail was sent.
            (( ${#_extra[@]} == 0 )) || nftban_refuse_extra_args "mail test" \
                "Usage: nftban mail test [email] [--dry-run]" "${_extra[@]}" || return 1
            # Auto-detect from panel ONLY when neither a CLI arg NOR the configured
            # global recipient is set. Precedence MUST be: CLI arg > NFTBAN_MAIL_RECIPIENT
            # > panel admin. (Bug fix: the panel admin email previously overrode a
            # configured NFTBAN_MAIL_RECIPIENT, so `mail test` silently misrouted every
            # test to the panel admin on cPanel/Plesk/DirectAdmin hosts.)
            if [[ -z "$recipient" && -z "${NFTBAN_MAIL_RECIPIENT:-}" ]] && declare -f nftban_panel_get_admin_email &>/dev/null; then
                recipient=$(nftban_panel_get_admin_email 2>/dev/null) || true
                if [[ -n "$recipient" && "$dry_run" == false ]]; then
                    echo "[INFO] Using panel admin email: $recipient"
                fi
            fi
            # A1b: --dry-run validates config only (never sends, never records).
            if [[ "$dry_run" == true ]]; then
                nftban_mail_test_dryrun "$recipient"
                return $?
            fi
            nftban_mail_send_test "$recipient"
            return $?
            ;;

        setup)
            # Quick email setup - writes to mail.conf.local only
            local email=""
            local enable_all=false
            local do_test=false
            local dry_run=false
            local show_only=false

            # Parse arguments
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --all) enable_all=true ;;
                    --test) do_test=true ;;
                    --dry-run) dry_run=true ;;
                    --show) show_only=true ;;
                    --help|-h) cmd_mail_help; return 0 ;;
                    -*)
                        echo "Unknown option: $1" >&2
                        echo "Usage: nftban mail setup <email> [--all] [--test] [--dry-run] [--show]" >&2
                        return 1
                        ;;
                    *)
                        # First non-flag argument is the email
                        [[ -z "$email" ]] && email="$1"
                        ;;
                esac
                shift
            done

            # Show current config
            if [[ "$show_only" == "true" ]]; then
                _mail_setup_show
                return 0
            fi

            # Validate email is provided
            if [[ -z "$email" ]]; then
                echo "Usage: nftban mail setup <email> [--all] [--test] [--dry-run]" >&2
                echo "       nftban mail setup --show" >&2
                echo ""
                echo "Examples:" >&2
                echo "  nftban mail setup admin@example.com --all --test" >&2
                echo "  nftban mail setup admin@example.com" >&2
                return 1
            fi

            # Validate email format
            if ! nftban_mail_validate_address "$email"; then
                echo "ERROR: Invalid email address: $email" >&2
                return 1
            fi

            local conf_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf.local"

            # v1.242: only these two keys are written; every other line of the file stays.
            # Dry run - just show what would be written
            if [[ "$dry_run" == "true" ]]; then
                echo "Dry run - would write to: $conf_local"
                echo "---"
                echo "NFTBAN_MAIL_ENABLED=\"YES\""
                echo "NFTBAN_MAIL_RECIPIENT=\"${email}\""
                echo "---"
                [[ ! -f "$conf_local" ]] || echo "Every other line of the file is kept."
                [[ "$enable_all" != "true" ]] || echo "Dry run - would switch on the daily report email to $(_r="$(_mail_daily_report_setting STATS_EMAIL_RECIPIENTS)"; echo "${_r:-$email}") (stats.conf.local, nftban-report-daily.timer)"
                return 0
            fi

            # Ensure config directory exists
            local conf_dir
            conf_dir=$(dirname "$conf_local")
            mkdir -p "$conf_dir" || return 1

            # shellcheck source=/usr/lib/nftban/lib/nftban_config_kv.sh
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh" || return 1
            if [[ ! -f "$conf_local" ]]; then
                printf '%s\n' "# NFTBan Mail Configuration" "# Created by: nftban mail setup" "#" \
                    "# This file overrides settings in mail.conf" \
                    "# Per-module overrides can still be set in module config files" "" > "$conf_local" || return 1
            fi
            if ! nftban_config_kv_set "$conf_local" NFTBAN_MAIL_ENABLED "YES" every \
                || ! nftban_config_kv_set "$conf_local" NFTBAN_MAIL_RECIPIENT "$email" every; then
                echo "ERROR: the email settings were not saved in $conf_local" >&2
                return 1
            fi
            chmod 640 "$conf_local" 2>/dev/null || true
            chown root:nftban "$conf_local" 2>/dev/null || true

            echo "Email configured successfully"
            echo ""
            echo "  Recipient: $email"
            echo "  Config:    $conf_local"
            if [[ "$enable_all" == "true" ]]; then
                _mail_daily_report_enable "$email" || echo "  WARNING: the daily report email could not be switched on" >&2
                echo "  Daily report: $(_mail_daily_report_state)"
                echo "  No email is sent for a critical health result, for a ban or for a login."
            fi
            echo ""
            echo "All modules will now use this email unless overridden."

            # Test if requested
            if [[ "$do_test" == "true" ]]; then
                echo ""
                echo "Sending test email..."
                # Re-source config to pick up new settings
                # shellcheck source=/dev/null
                _source_local "$conf_local"
                nftban_mail_send_test "$email"
            fi

            return 0
            ;;

        spool)
            # Mail spool management
            local spool_cmd="${1:-status}"
            shift || true
            case "$spool_cmd" in
                status|list)
                    nftban_mail_spool_status
                    ;;
                help)
                    echo "Usage: nftban mail spool <command>"
                    echo ""
                    echo "Commands:"
                    echo "  status    Show spooled mail status (default)"
                    echo "  list      Alias for status"
                    echo ""
                    echo "Spooled mails are automatically retried by the queue processor."
                    echo "To view queue status: nftban queue status"
                    ;;
                *)
                    echo "Unknown spool command: $spool_cmd" >&2
                    echo "Usage: nftban mail spool {status|list|help}" >&2
                    return 1
                    ;;
            esac
            return $?
            ;;

        help|--help|-h)
            # Show help
            nftban_mail_show_help
            return 0
            ;;

        *)
            # Send email: nftban mail {content} {email}
            # Args: $subcmd = content (text or file), one argument with an @ = recipient.
            # v1.241: without a recipient this is an unknown subcommand. It used to be sent as text
            # to the configured recipient ('nftban mail config' mailed the word "config").
            local content="$subcmd" recipient="" _ma
            local -a _extra=()
            for _ma in "$@"; do
                case "$_ma" in
                    --json|--plain|--quiet) ;;
                    -*)  _extra+=("$_ma") ;;
                    *@*) if [[ -z "$recipient" ]]; then recipient="$_ma"; else _extra+=("$_ma"); fi ;;
                    *)   _extra+=("$_ma") ;;
                esac
            done

            if [[ -z "$content" || "$content" == -* || -z "$recipient" ]]; then
                {
                    echo "ERROR: Unknown mail command '${content//[^[:print:]]/?}'."
                    echo "Nothing was sent. No changes were made."
                    echo ""
                    echo "Commands: setup, status, port-status, test, spool, help"
                    echo "To send a text or a file: nftban mail {content} {email}"
                } >&2
                return 1
            fi
            (( ${#_extra[@]} == 0 )) || nftban_refuse_extra_args "mail" \
                "To send a text or a file: nftban mail {content} {email}. Put the text in quotes." "${_extra[@]}" || return 1

            NFTBAN_MAIL_SUBJECT_OVERRIDE="NFTBan Notification" nftban_mail_send "$content" "$recipient"
            return $?
            ;;
    esac
}

# Export function for auto-loading
export -f nftban_cmd_mail
