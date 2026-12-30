#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic config paths, cannot follow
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
    # v1.230.0 PR-5c-A: single set-or-append authority
    source "${NFTBAN_LIB_DIR}/lib/nftban_config_kv.sh" || return 1
fi
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi
# NFTBan - Report Generation & Scheduling CLI Handler
# =============================================================================

# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI interface for report generation and automated scheduling
#
# meta:name="cmd_report"
# meta:type="cli"
# meta:header="Report Generation CLI Handler"
# meta:version="1.41.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for report generation and automated scheduling"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# =============================================================================


# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_REPORT_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_REPORT_LOADED=1

# =============================================================================

# LOAD DEPENDENCIES
# =============================================================================


# Load stats core module
if ! declare -f nftban_stats_generate_dashboard >/dev/null 2>&1; then
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_stats.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_stats.sh" || {
            echo "ERROR: Failed to load stats core module" >&2
            return 1
        }
    fi
fi

# Load mail module if available
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" 2>/dev/null || true
fi

# Load panel common module for admin email detection
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_panel_common.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_panel_common.sh" 2>/dev/null || true
fi

# Load path security module
if ! declare -f nftban_path_get_safe_output >/dev/null 2>&1; then
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_path_security.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_path_security.sh" || {
            echo "ERROR: Failed to load path security module" >&2
            return 1
        }
    fi
fi

# Load distro config for distribution-specific paths
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_distro_config.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/lib/nftban_distro_config.sh" || return 1
fi

# =============================================================================

# CONFIGURATION
# =============================================================================


readonly NFTBAN_CRON_FILE="${DISTRO_PATHS[cron_d]:-/etc/cron.d}/nftban-stats"
readonly NFTBAN_REPORTS_DIR="${STATS_REPORTS_DIR:-${NFTBAN_LOG_DIR:-/var/log/nftban}/reports}"

# =============================================================================

# MAIN CLI HANDLER
# =============================================================================


nftban_cmd_report() {
    # Main report command handler
    # Usage: nftban report [subcommand] [options]

    local subcommand="${1:-help}"

    # Show banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        if [[ $(type -t nftban_banner) == "function" ]]; then
            nftban_banner
        fi
    fi
    echo ""

    case "$subcommand" in
        help|-h|--help)
            nftban_report_cmd_help
            return 0
            ;;
        generate)
            shift
            nftban_report_cmd_generate "$@"
            ;;
        email)
            shift
            nftban_report_cmd_email "$@"
            ;;
        email-setup)
            shift
            nftban_report_cmd_email_setup "$@"
            ;;
        schedule)
            shift
            nftban_report_cmd_schedule "$@"
            ;;
        run)
            shift
            nftban_report_cmd_run "$@"
            ;;
        list)
            shift || true
            nftban_report_cmd_list "$@"
            ;;
        status)
            shift || true
            nftban_report_cmd_status "$@"
            ;;
        *)
            echo "ERROR: Unknown report command: $subcommand" >&2
            echo "Run 'nftban report help' for usage information" >&2
            return 1
            ;;
    esac
}

# =============================================================================

# SUBCOMMAND: GENERATE
# =============================================================================


nftban_report_cmd_generate() {
    # Generate report
    # Usage: nftban report generate [--format FORMAT] [--output NAME] [OPTIONS]

    local format="${REPORTS_DEFAULT_FORMAT:-html}"
    local output=""
    local since
    since="$(date -d '7 days ago' +%Y-%m-%d)"
    local until
    until="$(date +%Y-%m-%d)"
    local theme="${REPORTS_THEME:-dark}"

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --format)
                format="$2"
                shift 2
                ;;
            --output)
                output="$2"
                shift 2
                ;;
            --unsafe-allow-tmp)
                echo "ERROR: --unsafe-allow-tmp was removed in v1.241: exports are written only to the approved directory. Nothing was written." >&2
                return 1
                ;;
            --since)
                since="$2"
                shift 2
                ;;
            --until)
                until="$2"
                shift 2
                ;;
            --last)
                local period="$2"
                case "$period" in
                    *d) since="$(date -d "${period%d} days ago" +%Y-%m-%d)" ;;
                    *h) since="$(date -d "${period%h} hours ago" +%Y-%m-%d)" ;;
                esac
                shift 2
                ;;
            --theme)
                theme="$2"
                shift 2
                ;;
            *)
                echo "WARNING: Unknown option: $1" >&2
                shift
                ;;
        esac
    done

    # Generate based on format. v1.241 D18: files go only directly into NFTBAN_REPORTS_DIR; a bad or
    # existing name is rejected (nftban_path_get_safe_output).
    case "$format" in
        json|csv)
            local safe_output
            safe_output=$(nftban_path_get_safe_output "$output" "${NFTBAN_REPORTS_DIR}" ".$format") || return 1
            _nftban_cmd_report_publish "$safe_output" "_nftban_report_build_$format" "$since" "$until" || return 1
            echo "[SUCCESS] Report: $safe_output"
            echo "$safe_output"
            ;;
        html)
            local safe_output
            safe_output=$(nftban_path_get_safe_output "$output" "${NFTBAN_REPORTS_DIR}" ".html") || return 1
            # v1.228.5 WRITER-TRUTH: propagate generation failure to the caller's exit code.
            nftban_report_generate_html "$safe_output" "$since" "$until" "$theme" || return 1
            ;;
        all)
            if [[ -n "$output" ]]; then
                echo "ERROR: --output names one file; --format all writes three with generated names. Nothing was written." >&2
                return 1
            fi
            local fmt all_rc=0
            for fmt in json csv html; do
                nftban_report_cmd_generate --format "$fmt" --since "$since" --until "$until" --theme "$theme" || all_rc=1
            done
            return "$all_rc"
            ;;
        *)
            echo "ERROR: Unknown format: $format" >&2
            echo "Valid formats: json, csv, html, all" >&2
            return 1
            ;;
    esac
}

# =============================================================================

# SUBCOMMAND: EMAIL
# =============================================================================


nftban_report_cmd_email() {
    # Email report to recipient
    # Usage: nftban report email <RECIPIENT> [OPTIONS]

    local recipient="${1:-}"

    if [[ -z "$recipient" ]]; then
        echo "ERROR: Recipient email required" >&2
        echo "Usage: nftban report email <recipient@example.com>" >&2
        return 1
    fi

    shift

    local format="${STATS_EMAIL_FORMAT:-html}"
    local attach_csv="${STATS_EMAIL_ATTACH_CSV:-false}"
    local since
    since="$(date -d '7 days ago' +%Y-%m-%d)"
    local until
    until="$(date +%Y-%m-%d)"

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --format)
                format="$2"
                shift 2
                ;;
            --attach-csv)
                attach_csv=true
                shift
                ;;
            --since)
                since="$2"
                shift 2
                ;;
            --until)
                until="$2"
                shift 2
                ;;
            --last)
                local period="$2"
                case "$period" in
                    *d) since="$(date -d "${period%d} days ago" +%Y-%m-%d)" ;;
                esac
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "info" "Preparing report email for ${recipient}..."
    else
        echo "[INFO] Preparing email..."
    fi

    # Generate reports
    local temp_dir
    temp_dir=$(nftban_mktemp_dir)
    local report_json="${temp_dir}/report.json"
    local report_csv="${temp_dir}/report.csv"
    # shellcheck disable=SC2034  # Reserved for HTML reports
    local report_html="${temp_dir}/report.html"

    nftban_stats_export_json "$report_json" "$since" "$until" &>/dev/null

    if [[ "${attach_csv,,}" =~ ^(yes|true|1|on)$ ]]; then
        nftban_stats_export_csv "$report_csv" "$since" "$until" &>/dev/null
    fi

    # Send email with full HTML report

    # Load report email generator if not already loaded
    if ! declare -f nftban_report_email_generate >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_report_email.sh" ]]; then
            source "${NFTBAN_LIB_DIR}/core/nftban_report_email.sh" 2>/dev/null || true
        fi
    fi

    # Try to use the full HTML report generator
    if declare -f nftban_report_email_generate >/dev/null 2>&1; then
        # ⛔ THREE-VALUED VERDICT (defect B). The generator now distinguishes
        # SENT-AND-COMPLETE (0) from SENT-BUT-INCOMPLETE (2) from NOT-SENT (1).
        # Previously any non-zero was a send failure and everything else was an
        # unqualified SUCCESS, so a report that lost a section to a parse failure
        # was announced as success. ⛔ The rc MUST be captured explicitly: `if !`
        # and `||` both DISARM errexit for the whole call tree, so the generator's
        # own `set -Eeuo pipefail` cannot be relied on to stop it mid-report —
        # measured on lab2 at v1.231.0, bare call aborts, `if !` call continues.
        local _gen_rc=0
        nftban_report_email_generate "$recipient" || _gen_rc=$?

        if (( _gen_rc == 1 )); then
            echo "ERROR: Failed to send email" >&2
            rm -rf "$temp_dir"
            return 1
        fi

        if (( _gen_rc == 2 )); then
            local _degraded="${NFTBAN_REPORT_DEGRADED_SECTIONS:-unknown}"
            if type -t nftban_print_status >/dev/null 2>&1; then
                nftban_print_status "warn" "Report emailed to ${recipient} but INCOMPLETE — unparseable section(s): ${_degraded}"
            else
                echo "[PARTIAL] Report submitted to ${recipient} (delivery not confirmed) — INCOMPLETE: could not parse section(s): ${_degraded}"
            fi
            echo "          Those section(s) were delivered EMPTY, not as zero values." >&2
            rm -rf "$temp_dir"
            return 2
        fi

        if type -t nftban_print_status >/dev/null 2>&1; then
            nftban_print_status "success" "Report emailed to ${recipient}"
        else
            echo "[SUCCESS] Email submitted to ${recipient} (delivery not confirmed)"
        fi
    elif declare -f nftban_mail_send >/dev/null 2>&1; then
        # Fallback: Use mail module with basic content
        local body
        body=$(cat <<EOF
<h2>NFTBan Statistics Report</h2>

<p><strong>Period:</strong> ${since} to ${until}</p>
<p><strong>Generated:</strong> $(date)</p>
<p><strong>Hostname:</strong> $(hostname)</p>

<p>See attached files for detailed statistics.</p>

<hr>
<p><small>Automated by NFTBan v${NFTBAN_VERSION:-unknown}</small></p>
EOF
)

        # nftban_mail_send signature: content, recipient (optional)
        if ! NFTBAN_MAIL_SUBJECT_OVERRIDE="NFTBan Statistics Report" nftban_mail_send "$body" "$recipient"; then
            echo "ERROR: Failed to send email" >&2
            rm -rf "$temp_dir"
            return 1
        fi

        if type -t nftban_print_status >/dev/null 2>&1; then
            nftban_print_status "success" "Report emailed to ${recipient}"
        else
            echo "[SUCCESS] Email submitted to ${recipient} (delivery not confirmed)"
        fi
    else
        echo ""
        echo "❌ Email not configured"
        echo ""
        echo "To enable email reports, you have two options:"
        echo ""
        echo "Option 1: Interactive Setup (Recommended)"
        echo "  └─ Run: nftban report email-setup"
        echo ""
        echo "Option 2: Manual Configuration"
        echo "  1. Edit: /etc/nftban/conf.d/mail.conf.local"
        echo "  2. Set: NFTBAN_MAIL_ENABLED=\"YES\""
        echo "  3. Set: NFTBAN_MAIL_RECIPIENT=\"admin@example.com\""
        echo "  4. Configure SMTP settings (or use sendmail)"
        echo "  5. Test: nftban mail test"
        echo ""
        echo "Documentation: nftban help mail"
        echo ""
        rm -rf "$temp_dir"
        return 1
    fi

    # Cleanup
    rm -rf "$temp_dir"
}

nftban_report_cmd_email_setup() {
    # Interactive email configuration setup
    # Usage: nftban report email-setup

    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  NFTBan Email Configuration Setup"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""

    local mail_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf"
    local mail_conf_local="${mail_conf}.local"   # v1.230.0 PR-5c-B2: the writable operator surface

    # Check if mail.conf exists
    if [[ ! -f "$mail_conf" ]]; then
        echo "⚠️  Mail configuration file not found: $mail_conf"
        echo ""
        read -p "Create configuration file? (y/n): " create_conf
        if [[ "${create_conf,,}" != "y" ]]; then
            echo "Setup cancelled."
            return 1
        fi
        mkdir -p "$(dirname "$mail_conf")" || return 1
        touch "$mail_conf"
        chmod 640 "$mail_conf"
        chown root:nftban "$mail_conf"
        echo "✓ Created $mail_conf"
        echo ""
    fi

    # Prompt for email address (with auto-detection from panel)
    echo "Email Configuration"
    echo "───────────────────────────────────────────────────────────────"

    # Try to auto-detect email from panel
    local detected_email=""
    local detected_panel=""
    if declare -f nftban_panel_get_admin_email &>/dev/null; then
        detected_email=$(nftban_panel_get_admin_email 2>/dev/null) || true
        detected_panel=$(nftban_panel_detect 2>/dev/null) || true
    fi

    if [[ -n "$detected_email" ]]; then
        echo "✓ Detected admin email from ${detected_panel}: ${detected_email}"
        read -p "Use this email? (Y/n): " use_detected
        if [[ "${use_detected,,}" != "n" ]]; then
            user_email="$detected_email"
        else
            read -p "Enter your email address: " user_email
        fi
    else
        read -p "Enter your email address: " user_email
    fi

    if [[ -z "$user_email" ]]; then
        echo "❌ Email address is required"
        return 1
    fi

    # Prompt for mail method
    echo ""
    echo "Mail Method:"
    echo "  1) sendmail (recommended if available)"
    echo "  2) SMTP server (requires configuration)"
    read -p "Select method (1 or 2): " mail_method

    # Update configuration
    echo ""
    echo "Updating configuration..."

    # Backup existing config
    if [[ -f "$mail_conf" ]] && [[ -s "$mail_conf" ]]; then
        cp "$mail_conf" "${mail_conf}.backup.$(date +%Y%m%d-%H%M%S)"
        echo "✓ Backed up existing configuration"
    fi

    # v1.230.0 PR-5c-B2: the operator surface is the .local override, NEVER the packaged base.
    # conf.d/mail.conf is a dpkg-tracked conffile — packaging/build_nftban.sh:2310-2347
    # GENERATES the conffiles list from the staged tree, enrolling every *.conf under
    # /etc/nftban and explicitly EXCLUDING *.local with the comment "operator override
    # files, dpkg must never touch". RPM protects the same set with %config(noreplace).
    # Writing the base made the shipped file diverge from its packaged checksum, which is
    # the documented trigger for the dpkg conffile prompt on the next upgrade.
    #
    # ⛔ The previous code ALSO had a full-regeneration branch that rewrote the entire file
    #    from a heredoc whenever it judged the existing content "old format or empty". That
    #    branch is REMOVED, not retargeted: regenerating an operator surface from a wizard
    #    discards any hand edit wherever it points.
    #
    # Both keys now go through the single set-or-append authority (PR-5c-A1), which appends
    # when the key is absent, refuses ambiguous cardinality, and re-reads to verify
    # REQUESTED == EFFECTIVE before reporting success.
    local _mail_system="smtp"
    [[ "$mail_method" == "1" ]] && _mail_system="sendmail"
    mkdir -p "$(dirname "$mail_conf_local")" 2>/dev/null || true
    [[ -f "$mail_conf_local" ]] || : > "$mail_conf_local"
    if ! nftban_config_kv_set "$mail_conf_local" NFTBAN_MAIL_RECIPIENT "$user_email"; then
        echo "✗ Recipient NOT configured — $mail_conf_local was not updated"
        return 1
    fi
    if ! nftban_config_kv_set "$mail_conf_local" NFTBAN_MAIL_SYSTEM "$_mail_system"; then
        echo "✗ Mail system NOT configured — $mail_conf_local was not updated"
        return 1
    fi

    chmod 640 "$mail_conf_local"
    chown root:nftban "$mail_conf_local" 2>/dev/null || true

    echo "✓ Configuration saved to $mail_conf_local"
    echo ""

    if [[ "$mail_method" == "2" ]]; then
        echo "⚠️  SMTP configuration incomplete!"
        echo ""
        echo "Next steps:"
        echo "  1. Edit $mail_conf_local"
        echo "  2. Update SMTP settings (host, port, username, password)"
        echo "  3. Test: nftban mail test"
        echo ""
    else
        echo "Testing email configuration..."
        echo ""
        if command -v sendmail >/dev/null 2>&1; then
            echo "✓ sendmail found"
            echo ""
            read -p "Send test email to $user_email? (y/n): " send_test
            if [[ "${send_test,,}" == "y" ]]; then
                # v1.242: the test mail of 'nftban mail test'. The old call gave the address as
                # the text and "NFTBan Test Email" as the address, so it always failed.
                if declare -f nftban_mail_send_test >/dev/null 2>&1; then
                    nftban_mail_send_test "$user_email" || {
                        echo "❌ Test email failed"
                        echo "   See the log of your mail server (/var/log/maillog or /var/log/mail.log)"
                    }
                else
                    echo "ℹ️  Mail module not loaded, skipping test"
                    echo "   Run: nftban mail test"
                fi
            fi
        else
            echo "⚠️  sendmail not found"
            echo ""
            echo "Install sendmail or postfix:"
            echo "  Fedora/RHEL: dnf install postfix"
            echo "  Debian/Ubuntu: apt install postfix"
            echo "  openSUSE/SLES: zypper install postfix"
            echo ""
        fi
    fi

    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  Email Configuration Complete"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    echo "Test email:    nftban mail test"
    echo "Send report:   nftban report email $user_email"
    echo "View config:   cat $mail_conf"
    echo ""
}

# =============================================================================

# SUBCOMMAND: SCHEDULE
# =============================================================================


nftban_report_cmd_schedule() {
    # Manage scheduled reports
    # Usage: nftban report schedule <enable|disable|status|daily|weekly|monthly|list|remove> [OPTIONS]

    local action="${1:-list}"

    case "$action" in
        enable)
            # v1.41.0: Enable systemd timer for report schedule
            shift
            nftban_report_schedule_timer_enable "${1:-daily}"
            ;;
        disable)
            # v1.41.0: Disable systemd timer
            shift
            nftban_report_schedule_timer_disable "${1:-daily}"
            ;;
        status)
            # v1.41.0: Show timer state
            nftban_report_schedule_timer_status
            ;;
        daily|weekly|monthly)
            shift
            nftban_report_schedule_add "$action" "$@"
            ;;
        list)
            nftban_report_schedule_list
            ;;
        remove)
            shift
            nftban_report_schedule_remove "$@"
            ;;
        *)
            echo "ERROR: Unknown schedule action: $action" >&2
            echo "Valid actions: enable, disable, status, daily, weekly, monthly, list, remove" >&2
            return 1
            ;;
    esac
}

# v1.41.0: Systemd timer management for scheduled reports

nftban_report_schedule_timer_enable() {
    local frequency="${1:-daily}"

    local timer_unit="nftban-report-${frequency}.timer"

    if ! systemctl list-unit-files "$timer_unit" &>/dev/null; then
        echo "ERROR: Timer unit $timer_unit not found" >&2
        echo "Only 'daily' timer is available in v1.41.0" >&2
        return 1
    fi

    echo "Enabling $timer_unit..."
    systemctl enable --now "$timer_unit" 2>/dev/null || {
        echo "ERROR: Failed to enable $timer_unit" >&2
        return 1
    }

    echo "Timer enabled. Next run:"
    systemctl list-timers "$timer_unit" --no-pager 2>/dev/null || true
    return 0
}

nftban_report_schedule_timer_disable() {
    local frequency="${1:-daily}"

    local timer_unit="nftban-report-${frequency}.timer"

    echo "Disabling $timer_unit..."
    systemctl disable --now "$timer_unit" 2>/dev/null || {
        echo "WARNING: Timer $timer_unit may not exist or already disabled" >&2
        return 0
    }

    echo "Timer disabled."
    return 0
}

nftban_report_schedule_timer_status() {
    echo "Report Timer Status:"
    echo "===================="

    local has_timer=false
    for freq in daily weekly monthly; do
        local timer_unit="nftban-report-${freq}.timer"
        if systemctl list-unit-files "$timer_unit" &>/dev/null 2>&1; then
            local state
            state=$(systemctl is-enabled "$timer_unit" 2>/dev/null || echo "not-found")
            local active
            active=$(systemctl is-active "$timer_unit" 2>/dev/null || echo "inactive")
            printf "  %-12s enabled=%-8s active=%s\n" "$freq:" "$state" "$active"
            has_timer=true
        fi
    done

    if ! $has_timer; then
        echo "  No report timers installed."
        echo "  Install timer units and run: nftban report schedule enable daily"
    fi

    echo ""
    echo "Active Timers:"
    systemctl list-timers "nftban-report-*" --no-pager 2>/dev/null || echo "  (none)"
    return 0
}

nftban_report_schedule_add() {
    # Add scheduled report
    local frequency="$1"
    shift

    local time="08:00"
    local day=""
    local email="${STATS_EMAIL_RECIPIENTS:-${NFTBAN_MAIL_RECIPIENT:-}}"

    # Fallback to panel admin email if not configured
    if [[ -z "$email" ]] && declare -f nftban_panel_get_admin_email &>/dev/null; then
        email=$(nftban_panel_get_admin_email 2>/dev/null) || true
    fi

    # Parse options
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --time)
                time="$2"
                shift 2
                ;;
            --day)
                day="$2"
                shift 2
                ;;
            --email)
                # shellcheck disable=SC2034  # Reserved for email delivery
                email="$2"
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "info" "Creating ${frequency} scheduled report..."
    else
        echo "[INFO] Creating schedule..."
    fi

    # Create cron file
    mkdir -p "$(dirname "$NFTBAN_CRON_FILE")" || return 1

    # Parse time (HH:MM)
    local hour="${time%:*}"
    local minute="${time#*:}"

    # Build cron entry
    local cron_entry=""
    case "$frequency" in
        daily)
            cron_entry="${minute} ${hour} * * * root /usr/sbin/nftban report run daily"
            ;;
        weekly)
            local dow=1  # Monday
            case "${day,,}" in
                monday) dow=1 ;;
                tuesday) dow=2 ;;
                wednesday) dow=3 ;;
                thursday) dow=4 ;;
                friday) dow=5 ;;
                saturday) dow=6 ;;
                sunday) dow=0 ;;
            esac
            cron_entry="${minute} ${hour} * * ${dow} root /usr/sbin/nftban report run weekly"
            ;;
        monthly)
            local dom="${day:-1}"
            cron_entry="${minute} ${hour} ${dom} * * root /usr/sbin/nftban report run monthly"
            ;;
    esac

    # Create/update cron file
    {
        echo "# NFTBan Statistics Reports - Automated Scheduling"
        echo "# Generated: $(date)"
        echo "SHELL=/bin/bash"
        echo "PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin"
        echo ""

        # Add entry
        echo "# ${frequency^} report"
        echo "${cron_entry}"
        echo ""

        # Add other standard entries
        echo "# Hourly snapshot"
        echo "0 * * * * root ${NFTBAN_BIN:-/usr/sbin/nftban} stats snapshot >> ${NFTBAN_LOG_DIR:-/var/log/nftban}/cron.log 2>&1"
        echo ""
        echo "# Daily cleanup"
        echo "0 3 * * * root ${NFTBAN_BIN:-/usr/sbin/nftban} stats cleanup >> ${NFTBAN_LOG_DIR:-/var/log/nftban}/cron.log 2>&1"
    } > "$NFTBAN_CRON_FILE"

    chmod 644 "$NFTBAN_CRON_FILE"

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "success" "${frequency^} report scheduled at ${time}"
    else
        echo "[SUCCESS] Schedule created: ${time}"
    fi
}

nftban_report_schedule_list() {
    # List scheduled reports
    if [[ ! -f "$NFTBAN_CRON_FILE" ]]; then
        echo "No scheduled reports configured"
        echo "Use: nftban report schedule daily --time \"08:00\""
        return 0
    fi

    echo "Scheduled Reports:"
    echo ""
    grep -E "^[0-9]" "$NFTBAN_CRON_FILE" | grep -v "^#" || echo "  (none configured)"
    echo ""
}

nftban_report_schedule_remove() {
    # Remove scheduled report
    local frequency="${1:-}"

    if [[ -z "$frequency" ]]; then
        echo "ERROR: Specify frequency to remove (daily, weekly, monthly, or all)" >&2
        return 1
    fi

    if [[ ! -f "$NFTBAN_CRON_FILE" ]]; then
        echo "No scheduled reports configured"
        return 0
    fi

    if [[ "$frequency" == "all" ]]; then
        rm -f "$NFTBAN_CRON_FILE"
        echo "All scheduled reports removed"
    else
        # Selective removal - remove only the specified frequency
        local pattern=""
        case "$frequency" in
            daily)
                pattern="nftban report run daily"
                ;;
            weekly)
                pattern="nftban report run weekly"
                ;;
            monthly)
                pattern="nftban report run monthly"
                ;;
            *)
                echo "ERROR: Invalid frequency: $frequency" >&2
                echo "Valid options: daily, weekly, monthly, all" >&2
                return 1
                ;;
        esac

        # Create temp file without the matching entries
        local temp_file
        temp_file=$(nftban_mktemp)
        # Ensure cleanup on exit/error
        trap 'rm -f "$temp_file" 2>/dev/null' EXIT

        # Remove matching cron entry and its comment line
        local skip_next=false
        while IFS= read -r line; do
            # Skip comment line for this frequency
            if [[ "$line" =~ ^#.*${frequency^}.*report ]]; then
                skip_next=true
                continue
            fi

            # Skip the actual cron entry
            if [[ "$line" == *"$pattern"* ]]; then
                skip_next=false
                continue
            fi

            # Skip blank line after removed entry
            if $skip_next && [[ -z "$line" ]]; then
                skip_next=false
                continue
            fi

            skip_next=false
            echo "$line"
        done < "$NFTBAN_CRON_FILE" > "$temp_file"

        # Check if anything remains besides headers
        local remaining_entries
        remaining_entries=$(grep -cE "^[0-9].*nftban report run" "$temp_file" 2>/dev/null || true)
        remaining_entries=${remaining_entries:-0}

        if [[ "$remaining_entries" -eq 0 ]]; then
            # No report entries left, but keep snapshot/cleanup
            local has_other
            has_other=$(grep -cE "^[0-9]" "$temp_file" 2>/dev/null || true)
            has_other=${has_other:-0}
            if [[ "$has_other" -eq 0 ]]; then
                rm -f "$NFTBAN_CRON_FILE" "$temp_file"
                echo "${frequency^} report removed (cron file cleaned up - no entries remaining)"
                return 0
            fi
        fi

        mv "$temp_file" "$NFTBAN_CRON_FILE"
        chmod 644 "$NFTBAN_CRON_FILE"
        echo "${frequency^} report schedule removed"
    fi
}

# =============================================================================

# SUBCOMMAND: RUN
# =============================================================================


nftban_report_cmd_run() {
    # Manually trigger scheduled report
    # Usage: nftban report run <daily|weekly|monthly>

    local frequency="${1:-daily}"

    local since until
    case "$frequency" in
        daily)
            since="$(date -d '1 day ago' +%Y-%m-%d)"
            until="$(date +%Y-%m-%d)"
            ;;
        weekly)
            since="$(date -d '7 days ago' +%Y-%m-%d)"
            until="$(date +%Y-%m-%d)"
            ;;
        monthly)
            since="$(date -d '30 days ago' +%Y-%m-%d)"
            until="$(date +%Y-%m-%d)"
            ;;
        *)
            echo "ERROR: Unknown frequency: $frequency" >&2
            return 1
            ;;
    esac

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "info" "Generating ${frequency} report..."
    else
        echo "[INFO] Generating ${frequency} report..."
    fi

    # Generate report
    local output_dir="${NFTBAN_REPORTS_DIR}/${frequency}"

    local output_file
    output_file="${output_dir}/report-$(date +%Y%m%d).html"
    # v1.228.5 WRITER-TRUTH: this return code was DISCARDED. Combined with
    # SuccessExitStatus=0 1 on nftban-report-daily.service it produced the release-blocking
    # failure mode: SELinux denied the write, the report was 0 bytes, and systemd still
    # reported success. Report generation is the entire purpose of this command — if it
    # fails, the command fails, and the unit fails with it.
    if ! nftban_report_generate_html "$output_file" "$since" "$until" "${REPORTS_THEME:-dark}"; then
        echo "ERROR: ${frequency} report generation failed: $output_file" >&2
        return 1
    fi

    # Email if configured
    if [[ "${STATS_EMAIL_ENABLED,,}" =~ ^(yes|true|1|on)$ ]] && [[ -n "${STATS_EMAIL_RECIPIENTS:-}" ]]; then
        nftban_report_cmd_email "${STATS_EMAIL_RECIPIENTS}" --format html --since "$since" --until "$until"
    fi

    # Send login digest if mode is digest or both (only for daily reports)
    if [[ "$frequency" == "daily" ]]; then
        # Load login alert config
        local login_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/login_alert.conf"
        local login_config_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/login_alert.conf.local"
        source "$login_config" 2>/dev/null || true
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "$login_config_local"

        local alert_mode="${NFTBAN_LOGIN_ALERT_MODE:-realtime}"
        if [[ "$alert_mode" == "digest" ]] || [[ "$alert_mode" == "both" ]]; then
            # Load and call digest send function
            local login_alert_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_login_alert.sh"
            if [[ -f "$login_alert_lib" ]]; then
                source "$login_alert_lib" || return 1
                if type -t nftban_login_digest_send >/dev/null 2>&1; then
                    echo "[INFO] Sending login digest..."
                    nftban_login_digest_send
                fi
            fi
        fi
    fi
}

# =============================================================================

# SUBCOMMAND: LIST
# =============================================================================


nftban_report_cmd_list() {
    # List generated reports
    if [[ ! -d "$NFTBAN_REPORTS_DIR" ]]; then
        echo "No reports directory found"
        return 0
    fi

    echo "Generated Reports:"
    echo ""

    find "$NFTBAN_REPORTS_DIR" -type f -name "*.html" -o -name "*.json" -o -name "*.csv" | \
    sort -r | head -20 | \
    while read -r file; do
        local size
        size=$(du -h "$file" | cut -f1)
        local date
        date=$(stat -c %y "$file" | cut -d' ' -f1)
        printf "  [%s] %10s  %s\n" "$date" "$size" "$(basename "$file")"
    done

    echo ""
}

# =============================================================================

# SUBCOMMAND: STATUS
# =============================================================================

nftban_report_cmd_status() {
    # Show comprehensive report configuration status
    # Usage: nftban report status [--json]

    local json_mode=0
    [[ "${1:-}" == "--json" ]] && json_mode=1

    # Source mail config if available
    local mail_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf"
    local mail_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf.local"
    [[ -f "$mail_conf" ]] && source "$mail_conf" 2>/dev/null || true
    _source_local "$mail_local"

    # Source stats config if available
    local stats_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/stats.conf"
    local stats_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/stats.conf.local"
    [[ -f "$stats_conf" ]] && source "$stats_conf" 2>/dev/null || true
    _source_local "$stats_local"
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay

    if [[ $json_mode -eq 1 ]]; then
        _report_status_json
        return 0
    fi

    echo "=============================================================="
    echo "  NFTBan Report Configuration Status"
    echo "=============================================================="
    echo ""

    # ─────────────────────────────────────────────────────────────────
    # EMAIL DELIVERY
    # ─────────────────────────────────────────────────────────────────
    echo "EMAIL DELIVERY"
    echo "--------------------------------------------------------------"

    local mail_enabled="${MAIL_ENABLED:-${NFTBAN_MAIL_ENABLED:-false}}"
    local mail_recipients="${STATS_EMAIL_RECIPIENTS:-${NFTBAN_MAIL_RECIPIENT:-}}"
    local mail_from="${MAIL_FROM:-${NFTBAN_MAIL_FROM:-nftban@$(timeout 2 hostname -f 2>/dev/null || hostname)}}"
    local mail_cmd=""

    # Detect mail command
    if command -v msmtp &>/dev/null; then
        mail_cmd="msmtp"
    elif command -v sendmail &>/dev/null; then
        mail_cmd="sendmail"
    elif command -v mailx &>/dev/null; then
        mail_cmd="mailx"
    elif command -v mail &>/dev/null; then
        mail_cmd="mail"
    else
        mail_cmd="NOT FOUND"
    fi

    if [[ "${mail_enabled,,}" =~ ^(yes|true|1|on)$ ]]; then
        printf "  %-20s %s\n" "Status.............." "ENABLED"
    else
        printf "  %-20s %s\n" "Status.............." "DISABLED"
    fi

    if [[ -n "$mail_recipients" ]]; then
        printf "  %-20s %s\n" "Recipients.........." "$mail_recipients"
    else
        # Try to detect from panel
        local panel_email=""
        if declare -f nftban_panel_get_admin_email &>/dev/null; then
            panel_email=$(nftban_panel_get_admin_email 2>/dev/null) || true
        fi
        if [[ -n "$panel_email" ]]; then
            printf "  %-20s %s\n" "Recipients.........." "(not configured)"
            printf "  %-20s %s\n" "Panel Admin Email..." "$panel_email (auto-detected)"
        else
            printf "  %-20s %s\n" "Recipients.........." "(not configured)"
        fi
    fi

    printf "  %-20s %s\n" "From Address........" "$mail_from"
    printf "  %-20s %s\n" "Mail Command........" "$mail_cmd"
    echo ""

    # ─────────────────────────────────────────────────────────────────
    # SCHEDULED REPORTS
    # ─────────────────────────────────────────────────────────────────
    echo "SCHEDULED REPORTS"
    echo "--------------------------------------------------------------"

    local cron_file="${NFTBAN_CRON_FILE:-/etc/cron.d/nftban-stats}"
    local has_schedules=0

    if [[ -f "$cron_file" ]]; then
        # Parse cron entries
        local daily_time="" weekly_time="" monthly_time=""

        while IFS= read -r line; do
            [[ "$line" =~ ^# ]] && continue
            [[ -z "$line" ]] && continue

            if [[ "$line" =~ nftban.*report.*run.*daily ]]; then
                local min hour
                min=$(echo "$line" | awk '{print $1}')
                hour=$(echo "$line" | awk '{print $2}')
                # Use 10# to force decimal interpretation (avoid octal issues with 08, 09)
                daily_time=$(printf "%02d:%02d" "$((10#$hour))" "$((10#$min))")
                has_schedules=1
            elif [[ "$line" =~ nftban.*report.*run.*weekly ]]; then
                local min hour dow
                min=$(echo "$line" | awk '{print $1}')
                hour=$(echo "$line" | awk '{print $2}')
                dow=$(echo "$line" | awk '{print $5}')
                weekly_time=$(printf "%02d:%02d (day %s)" "$((10#$hour))" "$((10#$min))" "$dow")
                has_schedules=1
            elif [[ "$line" =~ nftban.*report.*run.*monthly ]]; then
                local min hour dom
                min=$(echo "$line" | awk '{print $1}')
                hour=$(echo "$line" | awk '{print $2}')
                dom=$(echo "$line" | awk '{print $3}')
                monthly_time=$(printf "%02d:%02d (day %s)" "$((10#$hour))" "$((10#$min))" "$dom")
                # shellcheck disable=SC2034  # Reserved for schedule validation
                has_schedules=1
            fi
        done < "$cron_file"

        if [[ -n "$daily_time" ]]; then
            printf "  %-20s %s\n" "Daily..............." "$daily_time"
        else
            printf "  %-20s %s\n" "Daily..............." "Not configured"
        fi

        if [[ -n "$weekly_time" ]]; then
            printf "  %-20s %s\n" "Weekly.............." "$weekly_time"
        else
            printf "  %-20s %s\n" "Weekly.............." "Not configured"
        fi

        if [[ -n "$monthly_time" ]]; then
            printf "  %-20s %s\n" "Monthly............." "$monthly_time"
        else
            printf "  %-20s %s\n" "Monthly............." "Not configured"
        fi
    else
        printf "  %-20s %s\n" "Daily..............." "Not configured"
        printf "  %-20s %s\n" "Weekly.............." "Not configured"
        printf "  %-20s %s\n" "Monthly............." "Not configured"
    fi
    echo ""

    # ─────────────────────────────────────────────────────────────────
    # STORAGE
    # ─────────────────────────────────────────────────────────────────
    echo "STORAGE"
    echo "--------------------------------------------------------------"

    local reports_dir="${NFTBAN_REPORTS_DIR:-${NFTBAN_LOG_DIR:-/var/log/nftban}/reports}"
    printf "  %-20s %s\n" "Reports Directory..." "$reports_dir"

    if [[ -d "$reports_dir" ]]; then
        local report_count
        report_count=$(find "$reports_dir" -type f \( -name "*.html" -o -name "*.json" -o -name "*.csv" \) 2>/dev/null | wc -l)
        local total_size
        total_size=$(du -sh "$reports_dir" 2>/dev/null | awk '{print $1}' || echo "0")
        local last_report=""
        last_report=$(find "$reports_dir" -type f \( -name "*.html" -o -name "*.json" \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | awk '{print $2}')

        printf "  %-20s %s\n" "Report Count........" "$report_count files"
        printf "  %-20s %s\n" "Total Size.........." "$total_size"

        if [[ -n "$last_report" ]]; then
            local last_date
            last_date=$(stat -c %y "$last_report" 2>/dev/null | cut -d' ' -f1)
            printf "  %-20s %s\n" "Last Report........." "$last_date ($(basename "$last_report"))"
        else
            printf "  %-20s %s\n" "Last Report........." "(none)"
        fi
    else
        printf "  %-20s %s\n" "Report Count........" "(directory not found)"
    fi
    echo ""

    # ─────────────────────────────────────────────────────────────────
    # QUICK COMMANDS
    # ─────────────────────────────────────────────────────────────────
    echo "=============================================================="
    echo "QUICK COMMANDS"
    echo "  nftban report generate            Generate report now"
    echo "  nftban report schedule daily      Set up daily schedule"
    echo "  nftban report email test          Send test email"
    echo "  nftban report list                List generated reports"
    echo "=============================================================="

    return 0
}

_report_status_json() {
    # JSON output for report status
    local mail_enabled_raw="${MAIL_ENABLED:-${NFTBAN_MAIL_ENABLED:-false}}"
    local mail_enabled=false
    [[ "${mail_enabled_raw,,}" =~ ^(yes|true|1|on)$ ]] && mail_enabled=true
    local mail_recipients="${STATS_EMAIL_RECIPIENTS:-${NFTBAN_MAIL_RECIPIENT:-}}"
    local reports_dir="${NFTBAN_REPORTS_DIR:-${NFTBAN_LOG_DIR:-/var/log/nftban}/reports}"
    local cron_file="${NFTBAN_CRON_FILE:-/etc/cron.d/nftban-stats}"

    local report_count=0
    [[ -d "$reports_dir" ]] && report_count=$(find "$reports_dir" -type f \( -name "*.html" -o -name "*.json" \) 2>/dev/null | wc -l)

    local has_daily=false has_weekly=false has_monthly=false
    if [[ -f "$cron_file" ]]; then
        grep -q "report.*run.*daily" "$cron_file" 2>/dev/null && has_daily=true
        grep -q "report.*run.*weekly" "$cron_file" 2>/dev/null && has_weekly=true
        grep -q "report.*run.*monthly" "$cron_file" 2>/dev/null && has_monthly=true
    fi

    cat <<EOF
{
  "email": {
    "enabled": $mail_enabled,
    "recipients": "$mail_recipients"
  },
  "schedules": {
    "daily": $has_daily,
    "weekly": $has_weekly,
    "monthly": $has_monthly
  },
  "storage": {
    "directory": "$reports_dir",
    "report_count": $report_count
  }
}
EOF
}

# =============================================================================

# HTML REPORT GENERATION (PLACEHOLDER)
# =============================================================================

# Enter DIR without following a link that another account could have planted. The part up to
# NFTBAN_LOG_DIR is chosen by root; below it the service account owns directories, so every
# component is entered only when it is a real directory and is still the same one after cd. A link
# is accepted only where nobody but root (or this account) can create one. Missing: created 0750.
_nftban_report_enter() {
    local dir="$1" base="${NFTBAN_LOG_DIR:-/var/log/nftban}" part id own mode
    local -a parts=()
    [[ "$dir" == /* ]] || return 1
    if [[ "$dir" == "$base" || "$dir" == "$base"/* ]]; then dir="${dir#"$base"}"; else base="/"; fi
    cd -P -- "$base" || return 1
    IFS=/ read -r -a parts <<< "${dir#/}"
    for part in "${parts[@]}"; do
        [[ -n "$part" && "$part" != "." ]] || continue
        [[ "$part" != ".." ]] || return 1
        [[ -e "./$part" || -L "./$part" ]] || mkdir -- "./$part" || return 1
        # LC_ALL=C: %F is translated
        id=$(LC_ALL=C stat -c '%F %d:%i' -- "./$part") || return 1
        if [[ "$id" == "symbolic link "* ]]; then
            own=$(stat -c '%u' .) || return 1
            mode=$(stat -c '%a' .) || return 1
            [[ "$own" == 0 || "$own" == "$EUID" ]] || return 1
            (( (8#$mode & 8#022) == 0 )) || return 1
            cd -P -- "./$part" || return 1
            continue
        fi
        cd -P -- "./$part" || return 1
        [[ "$(LC_ALL=C stat -c '%F %d:%i' .)" == "$id" ]] || return 1
    done
}

# Create a new file in the current directory and keep it open (noclobber: O_EXCL for a new name). The
# name must then be the regular file behind the descriptor, not a link or a device planted there.
# Sets _NFTBAN_RT_NAME and _NFTBAN_RT_FD.
_nftban_report_open_tmp() {
    local rc=0
    _NFTBAN_RT_NAME=$(mktemp -u "./.nftban-report-$1.XXXXXXXXXX") || return 1
    set -o noclobber
    { exec {_NFTBAN_RT_FD}>"$_NFTBAN_RT_NAME"; } 2>/dev/null || rc=1
    set +o noclobber
    (( rc == 0 )) || return 1
    [[ "$(LC_ALL=C stat -c '%F %d:%i' -- "$_NFTBAN_RT_NAME" 2>/dev/null)" == "regular empty file $(stat -L -c '%d:%i' "/proc/self/fd/$_NFTBAN_RT_FD")" ]]
}

# Publish one report (v1.241 D18). (nftban_report_fhs/module/port.sh define their own
# _nftban_report_publish with other arguments, hence this name.) /var/log/nftban belongs to the service account, so nothing here
# trusts a path twice: the reports directory is entered once and every name below is relative to
# it; the content goes to the open descriptor (/proc/self/fd/N); publication is a rename in the
# same directory, so a reader sees the previous report or the complete new one, and a failure
# leaves the previous report intact. The temporary has no .html/.json/.csv suffix, so neither
# `report list` nor logrotate adopts it. No /tmp: the unit has PrivateTmp, and rename(2) is atomic
# only within one filesystem. Mode 0640 comes from the umask.
_nftban_cmd_report_publish() {
    # Usage: _nftban_cmd_report_publish OUTPUT BUILDER [ARGS...]; BUILDER writes to its first argument
    local output="$1" builder="$2"
    shift 2
    (
        umask 027
        if ! _nftban_report_enter "$(dirname -- "$output")"; then
            echo "ERROR: Report directory is missing or not safe to write to: $(dirname -- "$output")" >&2
            exit 1
        fi
        if ! _nftban_report_open_tmp out; then
            echo "ERROR: Cannot create a temporary file in: $(dirname -- "$output")" >&2
            exit 1
        fi
        tmp="$_NFTBAN_RT_NAME"; path="/proc/self/fd/$_NFTBAN_RT_FD"
        if ! "$builder" "$path" "$@" || [[ ! -s "$path" ]]; then
            echo "ERROR: Report not written: $output" >&2
            rm -f -- "$tmp"
            exit 1
        fi
        if [[ "$(stat -L -c '%d:%i' "$path")" != "$(stat -c '%d:%i' -- "$tmp" 2>/dev/null)" ]] \
            || ! mv -fT -- "$tmp" "./${output##*/}"; then
            echo "ERROR: Failed to publish report to: $output" >&2
            rm -f -- "$tmp"
            exit 1
        fi
    )
}

_nftban_report_build_json() { nftban_stats_export_json "$1" "$2" "$3" >/dev/null || true; }
_nftban_report_build_csv() { nftban_stats_export_csv "$1" "$2" "$3" >/dev/null || true; }

_nftban_report_build_html() {
    # Generate HTML report using template with Chart.js
    local output="$1"
    local since="$2"
    local until="$3"
    local theme="${4:-dark}"

    # Default template ships under /usr/share; NFTBAN_REPORT_TEMPLATE overrides it for
    # testability (production default unchanged).
    local template="${NFTBAN_REPORT_TEMPLATE:-/usr/share/nftban/templates/reports/stats_dashboard.html}"

    if [[ ! -f "$template" ]]; then
        echo "ERROR: HTML template not found: $template" >&2
        return 1
    fi

    # Runs in the reports directory (_nftban_cmd_report_publish); $output is the open temporary. The
    # JSON temporary is unlinked at once and used through its descriptor.
    local temp_json temp_html="$output"
    if ! _nftban_report_open_tmp json; then
        echo "ERROR: Cannot create temporary JSON file" >&2
        return 1
    fi
    temp_json="/proc/self/fd/$_NFTBAN_RT_FD"
    rm -f -- "$_NFTBAN_RT_NAME"

    # Generate JSON data.
    # nftban_stats_export_json ends with `echo "$output_file"`, so its RETURN CODE reports
    # the echo, not the write — it cannot be trusted to detect a failed heredoc. The
    # produced artifact is therefore validated directly below.
    nftban_stats_export_json "$temp_json" "$since" "$until" &>/dev/null

    if [[ ! -s "$temp_json" ]]; then
        echo "ERROR: Statistics export produced no data: $temp_json" >&2
        return 1
    fi
    # Structural check when jq is available: a truncated write can still be non-empty.
    if command -v jq >/dev/null 2>&1 && ! jq -e . "$temp_json" >/dev/null 2>&1; then
        echo "ERROR: Statistics export is not valid JSON: $temp_json" >&2
        return 1
    fi

    # Read JSON data, COMPACTED to a single line.
    #
    # nftban_stats_export_json emits a pretty-printed heredoc, so the payload spanned many
    # lines once injected. That is why the v1.227 escaping comment below speaks of "compact
    # JSON" while production never produced any — and why a post-injection parse check that
    # reads the assignment line saw only `{`. Compacting here makes the injected object ONE
    # line, which is what makes the substitution independently verifiable afterwards.
    # Without jq the raw document is used and the strict post-injection parse is skipped;
    # the pre-injection non-empty check still applies.
    local json_data
    if command -v jq >/dev/null 2>&1; then
        if ! json_data=$(jq -c . "$temp_json" 2>/dev/null); then
            echo "ERROR: Cannot compact generated statistics: $temp_json" >&2
            return 1
        fi
    elif ! json_data=$(cat "$temp_json"); then
        echo "ERROR: Cannot read generated statistics: $temp_json" >&2
        return 1
    fi

    # v1.227 MAIL-F4: this JSON is injected into a <script> block. jq escapes quotes for JSON
    # validity but does NOT neutralize characters the HTML parser acts on — a data value
    # containing </script> (or <!--, ]]>, U+2028/U+2029) breaks out of the <script> element
    # regardless of JS-string context, because the HTML tokenizer closes the tag on the literal
    # </script>. \u-escape the HTML-significant characters INSIDE the compact JSON: they only
    # occur inside string values, so this stays valid JSON and the browser decodes them back to
    # the same text (identical render). This is NOT HTML-entity escaping (&lt; etc. would corrupt
    # the JS). The replacement strings contain no <, >, or &, so escape order is immaterial.
    json_data="${json_data//&/\\u0026}"
    json_data="${json_data//</\\u003c}"
    json_data="${json_data//>/\\u003e}"
    json_data="${json_data//$'\u2028'/\\u2028}"
    json_data="${json_data//$'\u2029'/\\u2029}"

    # Inject data into template (replace the placeholder line).
    # v1.227 MAIL-F4: the prior `${html_content//… = {  …  }/… = ${json_data}}` form was fragile —
    # the literal `}` inside the substitution PATTERN prematurely closed bash's ${…} parse, so the
    # data was mis-injected and the document was malformed (delimiter/replacement text leaked). Use
    # awk keyed on the unique placeholder comment, with the (already \u-escaped) JSON passed via the
    # ENVIRONMENT so neither the shell nor awk performs escape processing on the \uXXXX sequences and
    # the JSON braces cannot perturb any brace parser.
    # v1.228.5 WRITER-TRUTH: awk writes STRAIGHT to the temporary file. The prior form
    # captured the whole document into a variable and then `echo "$html_content" > "$output"`
    # with no check at all — the defect this change closes. Redirecting here means the
    # shell's open(2)/write(2) failures land in awk's exit status, which IS checked.
    # v1.228.5 INJECTION-TRUTH: the previous pattern required `window.__NFTBAN_DATA__ = {`
    # and `Placeholder - will be replaced` on the SAME line. The SHIPPED template spreads
    # them over three lines:
    #       window.__NFTBAN_DATA__ = {
    #           // Placeholder - will be replaced
    #       };
    # so the pattern could NEVER match and the data was NEVER injected. MEASURED on EL9
    # against the real installed template: awk matches = 0, and every generated report was a
    # well-formed 18379-byte document whose data object was literally empty. It passed a
    # size check, a </html> check and a marker-presence check, and the unit reported success.
    # The regression escaped because the unit test's stub template used the one-line form —
    # a fixture that did not match the artifact actually shipped.
    #
    # Match on the ASSIGNMENT OPENING only, then consume through the closing `};`. Both
    # layouts are handled: if the opening line also closes the object it is replaced alone.
    # `injected` stops at the first assignment, so later reads such as
    # `const data = window.__NFTBAN_DATA__;` are never rewritten.
    if ! NFTBAN_REPORT_JSON="$json_data" \
         NFTBAN_REPORT_VERSION="${NFTBAN_VERSION:-unknown}" awk '
        !injected && /window\.__NFTBAN_DATA__[[:space:]]*=[[:space:]]*\{/ {
            # Preserve the source indentation rather than imposing one, so the rendered
            # document keeps the layout the template defines.
            match($0, /^[[:space:]]*/); indent = substr($0, 1, RLENGTH)
            injected = 1
            if ($0 ~ /\}/ && $0 !~ /\{[[:space:]]*$/) {
                # Single-line form: the object opens and closes on this line, so replace it
                # in place and add NO terminator the original did not have.
                print indent "window.__NFTBAN_DATA__ = " ENVIRON["NFTBAN_REPORT_JSON"]
                next
            }
            # Block form (the shipped template): the `};` terminator lives on a later line
            # and is consumed below, so it must be re-emitted here.
            print indent "window.__NFTBAN_DATA__ = " ENVIRON["NFTBAN_REPORT_JSON"] ";"
            skip = 1
            next
        }
        skip && /^[[:space:]]*\}[[:space:]]*;?[[:space:]]*$/ { skip = 0; next }
        skip { next }
        # v1.228.5: {NFTBAN_VERSION} was a DEAD token — nothing ever substituted it, so every
        # published report rendered the literal string "NFTBan v{NFTBAN_VERSION}" in its
        # footer. Found by observing that the delivered report was byte-identical to the
        # shipped template. Substituted here so the artifact states a real version.
        { gsub(/\{NFTBAN_VERSION\}/, ENVIRON["NFTBAN_REPORT_VERSION"]); print }
    ' "$template" > "$temp_html"; then
        echo "ERROR: Failed to render HTML report to: $temp_html" >&2
        return 1
    fi


    # v1.228.5 WRITER-TRUTH: validate the ARTIFACT before publishing it. A zero-byte or
    # truncated document must never reach the destination — that is precisely what shipped
    # under Enforcing while the unit reported success. Three independent assertions:
    #   -s                     the write produced bytes at all (ENOSPC/EACCES/EROFS)
    #   __NFTBAN_DATA__        the data injection actually ran (not a bare template copy)
    #   </html>                the document is complete, not cut off mid-write
    if [[ ! -s "$temp_html" ]]; then
        echo "ERROR: Generated report is empty: $temp_html" >&2
        return 1
    fi
    # v1.228.5 INJECTION-TRUTH: marker PRESENCE is not evidence of injection — the template's
    # own placeholder block contains the marker, so a completely un-injected document passes
    # a `grep -q window.__NFTBAN_DATA__` check. MEASURED: that is exactly what shipped.
    # Assert the placeholder is GONE and the payload is real, parseable data.
    # TEMPLATE-COPY REJECTION. The strongest single assertion available: if the rendered
    # document is byte-identical to its own template then NOTHING was substituted. MEASURED
    # on both el9-clean and deb-clean — daily, weekly and the shipped template all carried
    # the same sha256 while the unit reported success.
    if command -v sha256sum >/dev/null 2>&1; then
        local _tpl_sha _out_sha
        _tpl_sha="$(sha256sum < "$template" | cut -d" " -f1)"
        _out_sha="$(sha256sum < "$temp_html" | cut -d" " -f1)"
        if [[ "$_tpl_sha" == "$_out_sha" ]]; then
            echo "ERROR: Generated report is a byte-identical copy of the template — no data was substituted" >&2
            return 1
        fi
    fi
    if grep -q 'Placeholder - will be replaced' "$temp_html"; then
        echo "ERROR: Generated report still contains the template placeholder — data was not injected" >&2
        return 1
    fi

    local injected_payload
    # The terminator is OPTIONAL: the block form re-emits `;`, the single-line form does not.
    # Anchoring on a required `;` rejected a perfectly good single-line document.
    # `^[[:space:]]*window\.` also keeps later READS such as
    # `const data = window.__NFTBAN_DATA__;` out of the match.
    injected_payload="$(sed -n 's/^[[:space:]]*window\.__NFTBAN_DATA__[[:space:]]*=[[:space:]]*//p' \
                        "$temp_html" | head -1 | sed 's/[[:space:]]*;[[:space:]]*$//')"
    if [[ -z "$injected_payload" ]]; then
        echo "ERROR: Generated report has no data assignment" >&2
        return 1
    fi
    if command -v jq >/dev/null 2>&1; then
        if ! jq -e . <<<"$injected_payload" >/dev/null 2>&1; then
            echo "ERROR: Injected report data is not valid JSON" >&2
            return 1
        fi
        # The hostname rendered empty for the entire time /usr/bin/hostname was unexecutable
        # in nftband_t. An empty identity makes a fleet report unattributable, so it is a
        # generation failure, not a cosmetic one.
        if [[ -z "$(jq -r '.report.hostname // empty' <<<"$injected_payload" 2>/dev/null)" ]]; then
            echo "ERROR: Injected report data has an empty hostname" >&2
            return 1
        fi
    fi
    # GENERIC unresolved-token check. Checking only {NFTBAN_VERSION} would let the next
    # dead token escape exactly as that one did — nothing substituted it for its whole life
    # and every report rendered the literal string.
    if grep -qE '\{NFTBAN_[A-Z0-9_]+\}' "$temp_html"; then
        echo "ERROR: Generated report contains unsubstituted template tokens:" >&2
        grep -oE '\{NFTBAN_[A-Z0-9_]+\}' "$temp_html" | sort -u | head -5 >&2
        return 1
    fi

    if ! grep -qi '</html>' "$temp_html"; then
        echo "ERROR: Generated report is truncated (no closing </html>)" >&2
        return 1
    fi
}

nftban_report_generate_html() {
    # Usage: nftban_report_generate_html OUTPUT SINCE UNTIL [THEME]
    local output="$1"
    _nftban_cmd_report_publish "$output" _nftban_report_build_html "${@:2}" || return 1

    if type -t nftban_print_status >/dev/null 2>&1; then
        nftban_print_status "success" "HTML report generated: $output"
    else
        echo "[SUCCESS] Report: $output"
    fi

    echo "$output"
}

# =============================================================================

# HELP TEXT
# =============================================================================


nftban_report_cmd_help() {
    cat <<'EOF'
NFTBan Report Generation & Scheduling

USAGE:
    nftban report [COMMAND] [OPTIONS]

COMMANDS:
    status                 Show report configuration status (email, schedules, storage)
    generate               Generate report
    email <RECIPIENT>      Email report to recipient
    email-setup            Interactive email configuration wizard
    schedule               Manage scheduled reports (cron)
    run <FREQ>             Manually trigger scheduled report
    list                   List generated reports
    help                   Show this help message

GENERATE OPTIONS:
    --format FORMAT        Report format (html, json, csv, all)
    --output NAME          File name, written to the reports directory (.html, .json or .csv, as
                           the format); a bad or existing name is rejected. Not with --format all
    --since DATE           Start date (YYYY-MM-DD)
    --until DATE           End date (YYYY-MM-DD)
    --last PERIOD          Time window (7d, 30d)
    --theme THEME          HTML theme (dark, light)

EMAIL OPTIONS:
    --format FORMAT        Email format (html, text)
    --attach-csv           Attach CSV data
    --since DATE           Start date
    --until DATE           End date

SCHEDULE OPTIONS:
    daily --time HH:MM     Schedule daily report
    weekly --day DAY       Schedule weekly report
    monthly --day N        Schedule monthly report (day of month)
    list                   List scheduled reports
    remove <FREQ>          Remove scheduled report
    enable|disable [FREQ]  Turn the systemd report timer on or off (default: daily)
    status                 Show the timer state

EXAMPLES:
    # Check report configuration status
    nftban report status

    # Setup email configuration (interactive)
    nftban report email-setup

    # Generate HTML report (last 7 days)
    nftban report generate --format html

    # Generate all formats (last 30 days)
    nftban report generate --format all --last 30d

    # Email report
    nftban report email admin@example.com --attach-csv

    # Schedule daily report at 8 AM
    nftban report schedule daily --time "08:00"

    # Schedule weekly report (Monday 9 AM)
    nftban report schedule weekly --day Monday --time "09:00"

    # Schedule monthly report (1st of month, 10 AM)
    nftban report schedule monthly --day 1 --time "10:00"

    # List scheduled reports
    nftban report schedule list

    # Manually run daily report
    nftban report run daily

    # List generated reports
    nftban report list

CRON AUTOMATION:
    Report schedules are stored in: /etc/cron.d/nftban-stats
    Reports are saved to: /var/log/nftban/reports/ (STATS_REPORTS_DIR overrides it)

CONFIGURATION:
    /etc/nftban/conf.d/stats.conf      Statistics configuration
    /etc/nftban/conf.d/mail.conf       Email configuration

For real-time statistics, see: nftban stats help
EOF
}

# =============================================================================

# EXPORTS
# =============================================================================


export -f nftban_cmd_report
export -f nftban_report_cmd_email_setup

# =============================================================================

# MODULE INITIALIZATION
# =============================================================================


# CLI module loaded
if type -t nftban_print_status >/dev/null 2>&1; then
    nftban_print_status "debug" "Report CLI loaded"
fi
