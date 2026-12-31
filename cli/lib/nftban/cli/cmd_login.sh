#!/usr/bin/env bash
# =============================================================================

# Load JSON helper for --json support
[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"
[[ -z "${NFTBAN_CONFIG_DIR:-}" ]] && readonly NFTBAN_CONFIG_DIR="/etc/nftban"
[[ -z "${NFTBAN_DATA_DIR:-}" ]] && readonly NFTBAN_DATA_DIR="/var/lib/nftban"

# Load main configuration (service names, paths)
if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
    source "${NFTBAN_CONFIG_DIR}/nftban.conf" || true
fi

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    # Fallback to manual strict mode
    set -Eeuo pipefail
fi

# Load prerequisite checker
# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_prereq.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_prereq.sh" || return 1
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# Load distro config for dynamic paths (DISTRO_PATHS[systemd_system])
# shellcheck source=/dev/null
if [[ -z "${NFTBAN_DISTRO_CONFIG_LOADED:-}" ]] && [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_distro_config.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_distro_config.sh" || return 1
fi
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# v1.230.0 PR-5c-B3: split runtime authority guard. MANDATORY, not best-effort —
# a missing guard must never silently re-open the mutation path, so this command
# module refuses to load without it (fail closed).
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_config_split_authority.sh" || return 1
# NFTBan - Login Alert CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Provides CLI interface for login monitoring and alerting
#
# meta:name="cmd_login"
# meta:type="cli"
# meta:header="Login Alert CLI Handler"
# meta:version="1.48.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI commands for login monitoring and alerting"
# meta:input="CLI arguments"
# meta:output="Status messages and service control"
# meta:depends="nftban_login_alert.sh,systemctl"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2026-01-15"
#
# meta:inventory.files="nftban_login_alert.sh,json_output.sh"
# meta:inventory.binaries="systemctl,journalctl"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_SERVICE_LOGIN_MONITOR"
# meta:inventory.config_files="/etc/nftban/conf.d/login_alert.conf,/etc/nftban/conf.d/login_alert.conf.local"
# meta:inventory.systemd_units="nftban-login-monitor.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================


# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_LOGIN_CLI_LOADED:-}" ]] && return 0
readonly NFTBAN_LOGIN_CLI_LOADED=1

# =============================================================================

# DEPENDENCIES
# =============================================================================


# Load login alert module (for alert functions)
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" || return 1
else
    echo "ERROR: Login alert module not found at ${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" >&2
    return 1
fi

# Load main login module (for multi-service detection: SSH, Dovecot, Postfix, Exim)
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_login.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_login.sh" || return 1
fi

# =============================================================================

# CLI COMMANDS
# =============================================================================


nftban_login_cmd_status() {
    # Show login monitoring status
    # Show unified banner
    if type -t nftban_banner >/dev/null 2>&1; then
        nftban_banner "login"
        echo ""
    fi
    echo "NFTBan Login Alert Status"
    echo "========================="
    echo ""

    # Check configuration
    local config_file="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf"
    local config_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"

    if [[ -f "$config_file" ]] || [[ -f "$config_local" ]]; then
        if [[ -f "$config_local" ]]; then
            echo "✅ Configuration: $config_local (user overrides)"
        else
            echo "✅ Configuration: $config_file"
        fi
    else
        echo "❌ Configuration: NOT CONFIGURED"
        echo ""
        echo "Login alert monitoring is not set up yet."
        echo ""
        echo "📋 Quick Setup:"
        echo ""
        echo "    nftban login enable"
        echo ""
        echo "This will install and start login monitoring with SSH alerts."
        echo ""
        return 0
    fi

    # Check module
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" ]]; then
        echo "✅ Core Module: Installed"
    else
        echo "❌ Core Module: NOT FOUND"
        return 1
    fi

    # v1.48.0: Check nftband daemon (loginmon module), not removed bash service
    if systemctl is-active --quiet nftband.service 2>/dev/null; then
        case "$(_nftban_loginmon_module_state)" in
            active)   echo "✅ Daemon: nftband running (loginmon module active)" ;;
            disabled) echo "⚪ Daemon: nftband running — LoginMon is disabled (LOGIN_ENABLED=false). Enable: nftban login enable" ;;
            *)        echo "⚠️  Daemon: nftband running — LoginMon state unknown (nftband did not answer the modules query)" ;;
        esac
    else
        echo "⚠️  Daemon: nftband not running (login monitoring inactive)"
        echo "   Start with: $(nftban_daemon_start_hint 2>/dev/null || echo 'systemctl start nftband')"
    fi

    echo ""
    echo "Configuration:"
    echo "  Enabled: ${NFTBAN_LOGIN_ALERT_ENABLED:-false}"
    echo "  Email: ${NFTBAN_MAIL_RECIPIENT:-(not set)}"
    echo "  Format: ${NFTBAN_LOGIN_ALERT_FORMAT:-text}"
    echo "  Mode: ${NFTBAN_LOGIN_ALERT_MODE:-realtime}"
    echo "  GeoIP: ${NFTBAN_LOGIN_ALERT_GEOIP:-false}"
    echo ""
    echo "Monitoring:"
    echo "  SSH: ${NFTBAN_LOGIN_ALERT_SSH:-false}"
    echo "  SU: ${NFTBAN_LOGIN_ALERT_SU:-false}"
    echo "  SUDO: ${NFTBAN_LOGIN_ALERT_SUDO:-false}"
    echo "  Console: ${NFTBAN_LOGIN_ALERT_CONSOLE:-false}"

    # Show detected mail services (if main login module loaded)
    if declare -f nftban_login_init &>/dev/null; then
        nftban_login_init 2>/dev/null || true
        echo ""
        echo "Mail Services (auto-detected):"
        # v1.239.1 D3 (owner 2026-12-02 decision 3): say what LoginMon READS for each mail
        # service, from nftband's own answer (status extra.mail_sources). Since v1.239 a
        # shared mail log is not read; postfix/dovecot come from the journal only.
        # v1.240 (owner 2026-12-05 clarification (a)): two answers per service, both from
        # nftband: does it run (running/stopped/unknown), and does nftband read its failures.
        local _lm_extra=""
        _lm_extra=$(_loginmon_ipc_call 2>/dev/null | _loginmon_extract_extra 2>/dev/null) || _lm_extra=""
        for svc in dovecot postfix exim; do
            _nftban_login_mail_service_lines "$svc" "$_lm_extra"
        done
        _nftban_login_sendmail_line "$_lm_extra"
        _nftban_login_web_lines "$_lm_extra"
        echo ""
        # v1.241 row 1127 (owner 2026-12-20, LOGIN_MODE deprecated): nftband runs the same
        # journal watcher and file watchers for every LOGIN_MODE (internal/loginmon/module.go
        # Start), so this shows the input sources nftband reports (status extra.input_sources),
        # not a mode. No answer from nftband = UNKNOWN; the CLI never recomputes them.
        _nftban_login_input_sources_lines
        _nftban_login_activity_lines "$_lm_extra"
        _nftban_login_life_lines "$_lm_extra"
        _nftban_login_coverage_lines "$_lm_extra"
        _nftban_login_roundcube_block "$_lm_extra"
        # v1.241 (owner GO 2026-12-20): LOGIN_ACTION_MODE as nftband read it (extra.action_mode).
        local _lm_act=""
        [[ -n "$_lm_extra" ]] && command -v jq >/dev/null 2>&1 \
            && { _lm_act=$(jq -r '.action_mode // empty' <<<"$_lm_extra" 2>/dev/null) || _lm_act=""; }
        case "$_lm_act" in
            alert)
                echo "  ⚠️  LOGIN_ACTION_MODE=alert: nftband detects login failures and reports them (login_alert events) but does NOT ban." ;;
            ""|ban|both) ;;
            *)
                # Owner 2026-12-20: an invalid value is information, never an implicit ban.
                echo "  ⚠️  LOGIN_ACTION_MODE=\"$_lm_act\" is invalid (valid: alert, ban, both): nftband runs alert-only (reports, does NOT ban)." ;;
        esac
    fi

    echo ""
    _nftban_login_ban_rule_lines
    echo ""
    # v1.239.2: these two keys are read only by the legacy shell monitor (`nftban login run`,
    # core/nftban_login_alert.sh nftban_login_track_failed); nftband does not read them.
    echo "Email alert threshold (legacy shell monitor 'nftban login run' only; nftband does not use it):"
    echo "  Alert on Failed: ${NFTBAN_LOGIN_ALERT_FAILED:-false}"
    echo "  ${NFTBAN_LOGIN_FAILED_THRESHOLD:-10} attempts in ${NFTBAN_LOGIN_FAILED_WINDOW:-300} seconds"
    echo ""

    # Check log file
    local log_file="${NFTBAN_LOGIN_ALERT_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/login_alerts.log}"
    if [[ -f "$log_file" ]]; then
        local lines
        lines=$(wc -l < "$log_file")
        echo "Log File: $log_file ($lines lines)"
    else
        echo "Log File: $log_file (not created yet)"
    fi
}

# v1.239.2 (owner 2026-12-05: "after how many failures, in how much time, is an IP banned?"):
# the rule nftband's LoginMon applies, from the files it reads (lib/module_authority.sh
# nftban_login_key_resolve; nftband defaults when unset: internal/loginmon/types.go
# DefaultConfig). Points per failure are fixed in the detectors (scorer.conf PER-SERVICE notes,
# e.g. internal/loginmon/detector/ssh.go "Failed password" = 10); decay runs every 5 minutes.
# Configured values: nftband applies a change after a restart.
_nftban_login_ban_rule_lines() {
    local thr="" dur="" dec="" rc=0
    declare -F nftban_login_key_resolve >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
    if declare -F nftban_login_key_resolve >/dev/null 2>&1; then
        thr="$(nftban_login_key_resolve THRESHOLD_TEMP_BAN)" || rc=$?
        dur="$(nftban_login_key_resolve TEMP_BAN_DURATION)" || rc=$?
        dec="$(nftban_login_key_resolve SCORE_DECAY_AMOUNT)" || rc=$?
    else
        rc=1
    fi
    echo "Configured ban rule (nftband LoginMon):"
    if [[ $rc -ne 0 ]]; then
        echo "  unknown — the LoginMon configuration files cannot be read by this user"
        return 0
    fi
    thr="${thr:-70}"; dur="${dur:-15m}"; dec="${dec:-5}"
    echo "  An IP is banned when its score reaches ${thr} points (THRESHOLD_TEMP_BAN); first ban: ${dur}."
    echo "  Each failure adds fixed points: SSH wrong password 10, SSH unknown user 15,"
    # Points: internal/loginmon/detector (mail.go, webauth.go, panel.go). v1.243 (owner 2026-12-31):
    # threshold 70, so mail logins get 8 attempts and WordPress 6 before the first ban.
    echo "  mail login failure 9, HTTP 401 naming the user tried 8 (a 401 with no user, the"
    echo "  browser's first request, adds 0); the score drops by ${dec} points every 5 minutes."
    # v1.240 mail-auth cap (owner GO 2026-12-08): constants in internal/escalation/mail_auth.go.
    echo "  A wrong WordPress password adds 12, a wrong panel password 14."
    echo "  Repeated mail login bans: 20 bans of one IP within 24 h → one 24 h ban (all ports,"
    echo "  then it expires). Mail login bans never make a ban permanent."
    # v1.242 (QA3-077): measured, SSH counts log lines, not attempts. The points are not changed.
    echo "  One wrong SSH password counts more than once, because each log line counts:"
    echo "  one wrong password in a connection 30, three in one connection 50, one with an"
    echo "  unknown user when the client closes the connection itself 50."
    if [[ "$thr" =~ ^[0-9]+$ && "$thr" -gt 0 ]]; then
        [[ "$thr" -gt 50 ]] || echo "  So the first SSH ban can come at the first or second connection, also after one single attempt."
        echo "  Example: $(( (thr + 8) / 9 )) wrong mail passwords (IMAP, POP3, SMTP login) from one IP within a few minutes → ban."
        echo "  Example: $(( (thr + 11) / 12 )) wrong WordPress passwords from one IP within a few minutes → ban."
    fi
    echo "  Details: /etc/nftban/conf.d/login/scorer.conf"
    return 0
}

# v1.239.1 D3 / v1.240 (owner 2026-12-05, design V1240_MAIL_COVERAGE_DESIGN §3): the lines
# for one mail service, from nftband's answer (status extra.mail_sources, internal/loginmon
# mailsources.go): first whether it runs, then where nftband reads its login failures.
# $1 service, $2 LoginMon status extra JSON from nftband (may be empty). Facts only; a
# "Problem:" line only where failures are written somewhere nftband does not read. A quiet
# log is never a problem.
_nftban_login_mail_service_lines() {
    local svc="$1" extra="${2:-}" has="" src="" file="" state="" running="" reason="" summary_received="" name=""
    case "$svc" in
        dovecot) name="Dovecot" ;; postfix) name="Postfix" ;; exim) name="Exim" ;; *) name="$svc" ;;
    esac
    if [[ -z "$extra" ]] || ! command -v jq >/dev/null 2>&1; then
        if nftban_login_service_detected "$svc" 2>/dev/null; then
            echo "  $svc: ✅ detected"
            echo "     LoginMon source: unknown (nftband did not answer)"
        else
            echo "  $svc: ⚪ not installed"
        fi
        return 0
    fi
    # '|' (not tab): IFS whitespace would merge an empty field into the next one.
    IFS='|' read -r has src file state running reason summary_received < <(jq -r --arg s "$svc" \
        'if ((.mail_sources // {}) | has($s)) then .mail_sources[$s] | ["1", (.source // ""), (.file // ""), (.state // ""), (.running // ""), (.reason // ""), ((.summary_received // false) | tostring)] else ["0"] end | join("|")' \
        <<<"$extra" 2>/dev/null) || true
    if [[ "$has" != 1 ]]; then
        if nftban_login_service_detected "$svc" 2>/dev/null; then
            echo "  $svc: ✅ detected"
            echo "     nftband has not reported $svc yet (it re-checks mail services every minute)."
        else
            echo "  $svc: ⚪ not installed"
        fi
        return 0
    fi
    case "$running" in
        running) echo "  $name is running." ;;
        stopped) echo "  $name is installed but not running."; return 0 ;;
        *)       echo "  $name: running state unknown (systemctl did not answer)." ;;
    esac
    local pam_note=false
    case "$state" in
        ACTIVE)
            if [[ "$src" == file ]]; then
                echo "     nftband reads its login failures from $file."
            else
                echo "     nftband reads its login failures from the system journal."
            fi
            if [[ "$reason" == config_unreadable* ]]; then
                # v1.240 mail2: the reason carries how doveconf failed (config_unreadable:<kind>).
                local how="failed" kind="${reason#config_unreadable}"
                case "${kind#:}" in
                    timeout)   how="timed out" ;;
                    denied)    how="permission denied" ;;
                    not_found) how="not found" ;;
                    exit_*)    how="exit code ${kind#:exit_}" ;;
                esac
                echo "     ⚠️  Problem: $name settings could not be read (doveconf: $how)."
                # v1.240 mail3 (owner option (b)): what nftband received decides, not a
                # quiet period. summary_received = a Dovecot summary with journald-verified
                # provenance and a valid peer reached nftband (internal/loginmon/detector
                # mail.go DovecotCountOnce).
                if [[ "$summary_received" == true ]]; then
                    echo "     nftband has received Dovecot's own login-failure summary (provenance verified by journald), so it counts each Dovecot login failure once from it, for every password database."
                else
                    pam_note=unknown
                fi
            fi ;;
        NOT_USED)
            echo "     nftband reads its login failures from the system journal ($file is a shared log file and is not read)." ;;
        NOT_READ)
            pam_note=true
            case "$reason" in
                shared_file)     echo "     ⚠️  Problem: $name writes its login failures straight into $file, a shared file nftband does not read." ;;
                stderr)          echo "     ⚠️  Problem: $name writes its log to $file (log_path), which nftband does not read (journal facility daemon)." ;;
                syslog_facility) echo "     ⚠️  Problem: $name logs to syslog with $file, a facility nftband does not read (it reads mail, auth, authpriv)." ;;
                unreadable)      echo "     ⚠️  Problem: nftband cannot open the $name log file $file." ;;
                *)               echo "     ⚠️  Problem: $name logs to $file, which nftband does not read." ;;
            esac ;;
        MISSING)
            if [[ -n "$file" ]]; then
                pam_note=true
                echo "     $name's log file $file does not exist yet; nftband reads it from the first check after it appears (every minute)."
            else
                echo "     nftband reads nothing: no $svc log file was found."
            fi ;;
        DISABLED)
            echo "     nftband reads nothing: the distro configuration marks this log source as not applicable." ;;
        *)
            echo "     nftband reads nothing for $svc (state ${state:-none})." ;;
    esac
    # Dovecot: without its own summary line, only the PAM line counts. nftband does not know
    # Dovecot's passdb, so it names what is not counted instead of claiming passdb pam
    # (v1.240 mail2, measured: with passdb pam + passwd-file, pam_unix logs the failure of a
    # passwd-file user too; with passwd-file or SQL alone there is no PAM line).
    if [[ "$svc" == dovecot && "$pam_note" == true ]]; then
        echo "     nftband counts a Dovecot login failure only when PAM logs it (pam_unix dovecot:auth), one per failure."
        echo "     Failures PAM does not log are NOT counted on this host: users in passwd-file or SQL when Dovecot has no passdb pam."
    elif [[ "$svc" == dovecot && "$pam_note" == unknown ]]; then
        echo "     nftband counts a Dovecot login failure only when PAM logs it (pam_unix dovecot:auth), one per failure."
        echo "     Unknown: whether Dovecot's own login-failure summary reaches nftband. None has been received yet."
        echo "     Until one is received, failures PAM does not log are NOT counted (users in passwd-file or SQL when Dovecot has no passdb pam); from the first one, every failure is counted once from it."
    fi
    return 0
}

# v1.240 (FEAT-LOGINMON-SENDMAIL-SMTP-AUTH-NOT-MONITORED, status line only): nftband names
# Sendmail only when sendmail.service runs AND /usr/sbin/sendmail is Sendmail itself.
_nftban_login_sendmail_line() {
    local extra="${1:-}" st=""
    [[ -n "$extra" ]] && command -v jq >/dev/null 2>&1 || return 0
    st=$(jq -r '.mail_sources.sendmail.state // ""' <<<"$extra" 2>/dev/null) || st=""
    [[ "$st" == NOT_MONITORED ]] \
        && echo "  Sendmail is running. LoginMon does not monitor Sendmail SMTP AUTH (planned for v1.241)."
    return 0
}

# v1.240 (owner spec 2026-12-08, BUG-LOGINMON-HTTP401-CHALLENGE-SCORED part 3): web access
# logs, from nftband's answer (status extra.web_sources, internal/loginmon/webdiscovery.go
# splitWebLogsByAccess). A web log nftband cannot open is named: LoginMon does not monitor it,
# so no HTTP login failure in it is counted (never shown as watched with 0 failures).
_nftban_login_web_lines() {
    local extra="${1:-}" n_read=0 first="" p="" r=""
    [[ -n "$extra" ]] && command -v jq >/dev/null 2>&1 || return 0
    jq -e '.web_sources' <<<"$extra" >/dev/null 2>&1 || return 0
    echo ""
    echo "Web logins (HTTP Basic auth 401 with a user name, WordPress wp-login):"
    n_read=$(jq -r '(.web_sources.read // []) | length' <<<"$extra" 2>/dev/null) || n_read=0
    if [[ "$n_read" =~ ^[0-9]+$ && "$n_read" -gt 0 ]]; then
        first=$(jq -r '.web_sources.read[0]' <<<"$extra" 2>/dev/null) || first=""
        if [[ "$n_read" -eq 1 ]]; then
            echo "  nftband reads $first."
        else
            echo "  nftband reads $n_read web access logs (e.g. $first)."
        fi
    fi
    # v1.243: logs over the limit of nftband are not watched; the number is stated.
    local n_over="" n_limit=""
    n_over=$(jq -r '.web_sources.over_limit // 0' <<<"$extra" 2>/dev/null) || n_over=0
    n_limit=$(jq -r '.web_sources.limit // 0' <<<"$extra" 2>/dev/null) || n_limit=0
    if [[ "$n_over" =~ ^[0-9]+$ && "$n_limit" =~ ^[0-9]+$ && "$n_over" -gt 0 ]]; then
        echo "  ⚠️  $n_read of $((n_read + n_over)) web access logs are watched (limit $n_limit). $n_over are not watched."
        echo "     HTTP login failures written to those $n_over logs are not counted."
    fi
    while IFS='|' read -r p r; do
        [[ -n "$p" ]] || continue
        case "$r" in
            permission_denied) r="nftband cannot open it: permission denied (SELinux or AppArmor policy, or file permissions)" ;;
            *)                 r="nftband cannot open it (${r:-unknown reason})" ;;
        esac
        echo "  ⚠️  LoginMon does not monitor this log: $p ($r)."
        echo "     HTTP login failures written there are not counted."
    done < <(jq -r '(.web_sources.not_read // [])[] | [.path, (.reason // "")] | join("|")' <<<"$extra" 2>/dev/null)
    return 0
}

# v1.243: is each login service of this server watched (status extra.coverage)? A service that is
# not here is not listed. This is information; it changes no health state.
_nftban_login_coverage_lines() {
    local extra="${1:-}" name="" res="" why="" alert="" o="" m="" n="" word=""
    local day="" since="" reason="" before="" now="" base=""
    [[ -n "$extra" ]] && command -v jq >/dev/null 2>&1 || return 0
    IFS='|' read -r o m n < <(jq -r '.coverage // empty | [.overall, .monitored, .relevant] | map(tostring) | join("|")' <<<"$extra" 2>/dev/null) || true
    [[ -n "$o" ]] || return 0
    echo ""
    echo "Login services on this server: $o ($m of $n fully watched)"
    while IFS='|' read -r name res alert why day since reason before now; do
        [[ -n "$name" ]] || continue
        case "$res" in
            MONITORED)     word="watched" ;;
            PARTIAL)       word="watched in part" ;;
            NOT_MONITORED) word="NOT watched" ;;
            NOT_SUPPORTED) word="NOT watched: NFTBan has no detector for it" ;;
            STOPPED)       word="stopped, nothing to watch" ;;
            *)             word="not verified" ;;
        esac
        [[ "$alert" == "yes" && ( "$res" == "MONITORED" || "$res" == "PARTIAL" ) ]] && word+=", alert only"
        echo "  $name: $word${why:+ ($(_nftban_login_reason_words "$why"))}"
        # v1.243: it was confirmed before and is not any more (coveragebaseline.go).
        if [[ -n "$since" ]]; then
            echo "     ⚠️  COVERAGE LOST: watched until $day, not as before since $(_nftban_login_when "$since"). Reason: $(_nftban_login_reason_words "$reason")."
            [[ -z "$before" || "$before" == "$now" ]] || echo "        NFTBan was updated in between: $before to $now."
        fi
    done < <(jq -r '.coverage.services[]? | select(.result != "NOT_INSTALLED" and .installed == "yes") | [.name, .result, .alert_only, (.reason // ""), (.last_confirmed // ""), (.lost.since // ""), (.lost.reason // ""), (.lost.version_before // ""), (.lost.version // "")] | map(tostring | gsub("[[:cntrl:]|]"; " ")) | join("|")' <<<"$extra" 2>/dev/null)
    base=$(jq -r '.coverage.baseline // ""' <<<"$extra" 2>/dev/null) || base=""
    case "$base" in
        damaged)    echo "  The record of earlier coverage was damaged and starts again: a loss before today cannot be named." ;;
        unreadable) echo "  The record of earlier coverage cannot be read: a loss of coverage cannot be named." ;;
    esac
    return 0
}

# v1.243: the reason codes of sourcelife.go in plain words; every other reason stays as it is.
_nftban_login_reason_words() {
    local -A words=(
        [watcher_down]='the reader has ended'
        [no_lines_delivered]='the log grows, but no line reaches NFTBan'
        [old_file_still_written]='the program still writes to the old file'
        [settings_name_other]='the program writes to another place'
        [unreadable]='NFTBan cannot open the log'
        [unknown_form]='the log has a form that NFTBan does not know'
        [no_log_found]='no log was found'
        [no_detector]='this NFTBan has no detector for it'
    )
    [[ -z "$1" ]] || printf '%s' "${words[$1]:-$1}"
}

# v1.243 (owner GO 2026-12-30): Roundcube in one block (status extra.roundcube, computed by nftband;
# nothing is computed here). It answers: installed, watched, which log, last check, bans, action.
# Without the object (older nftband) nothing is printed; without Roundcube one line.
_nftban_login_roundcube_block() {
    local extra="${1:-}" rows="" k="" v="" word="" note="" t=""
    local -A f=()
    [[ -n "$extra" ]] && command -v jq >/dev/null 2>&1 || return 0
    rows=$(jq -r '.roundcube // empty | [
        ["installed", .installed], ["path", .install_path], ["panel", .panel], ["state", .state],
        ["checked", .last_checked], ["failures", .failures], ["accounts", .accounts], ["since", .since],
        ["last", .last_failure], ["enforcement", .enforcement], ["action", .action],
        ["sources", ([.sources[]? | .path + (if .readable == false then " (NOT readable)" elif .empty == true then " (empty)" else "" end)] | join(", "))]
        ] | .[] | "\(.[0])|\(.[1] // "" | tostring | gsub("[\n|]"; " "))"' <<<"$extra" 2>/dev/null) || return 0
    [[ -n "$rows" ]] || return 0
    while IFS='|' read -r k v; do f["$k"]="$v"; done <<<"$rows"
    # The "empty" of nftband is from its last look, minutes ago. A failure counted since then, or a
    # file that has content now, wins: "empty" and "Failed logins: 6" were on one screen.
    if [[ "${f[sources]:-}" == *" (empty)"* ]]; then
        while IFS= read -r v; do
            [[ -n "$v" && -s "$v" ]] && f[sources]="${f[sources]//"$v (empty)"/"$v"}"
        done < <(jq -r '.roundcube.sources[]? | select(.empty == true) | .path' <<<"$extra" 2>/dev/null)
    fi
    if [[ "${f[state]:-}" == source_empty ]] && { [[ "${f[sources]:-}" != *" (empty)"* ]] || [[ "${f[failures]:-0}" =~ ^[1-9] ]]; }; then f[state]=active; fi
    echo ""
    echo "Roundcube webmail"
    if [[ "${f[state]:-}" == not_installed ]]; then
        echo "  Installation:      not found on this server"
        return 0
    fi
    case "${f[panel]:-}" in
        directadmin) v="DirectAdmin" ;; plesk) v="Plesk" ;; cpanel) v="cPanel" ;; none) v="none" ;; *) v="not known" ;;
    esac
    echo "  Installation:      found${f[path]:+ (${f[path]})}"
    echo "  Hosting panel:     $v"
    case "${f[state]:-}" in
        active)             word="ACTIVE" ;;
        source_empty)       word="ACTIVE, the log is empty"; note="No failed webmail login has been written to the log. This is not a fault." ;;
        source_missing)     word="NOT ACTIVE, no log was found"; note="Failed webmail logins are not detected." ;;
        source_unreadable)  word="NOT ACTIVE, the log cannot be read"; note="Failed webmail logins are not detected." ;;
        unsupported_format) word="NOT RELIABLE, the log has a form NFTBan does not know"; note="Failed webmail logins can be missed." ;;
        *)                  word="NOT KNOWN" ; note="nftband gave no result that this version knows." ;;
    esac
    echo "  Monitoring:        $word"
    echo "  Log:               ${f[sources]:-none}"
    echo "  Last checked:      $(_nftban_login_when "${f[checked]:-}")"
    if [[ "${f[state]:-}" == @(active|source_empty|unsupported_format) ]]; then
        echo "  Failed logins:     ${f[failures]:-0}, distinct accounts ${f[accounts]:-0} (since $(_nftban_login_when "${f[since]:-}"), when nftband started)"
        t="${f[last]:-0}"
        [[ ! "$t" =~ ^[1-9][0-9]*$ ]] || echo "  Last failure:      $(_nftban_login_when "$t")"
    fi
    if [[ "${f[enforcement]:-}" == alert_only ]]; then
        echo "  Automatic bans:    OFF (alert only: the address in this log can be forged)"
    else
        echo "  Automatic bans:    not known"
    fi
    echo "  Action needed:     ${f[action]:-none}"
    [[ -z "$note" ]] || echo "  $note"
    return 0
}

# Unix seconds as local time; anything else is "not known".
_nftban_login_when() {
    if [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]; then printf '%(%Y-%m-%d %H:%M)T' "$1"; else printf 'not known'; fi
}

# v1.243: what each source gave since nftband started (status extra.source_activity). "No login
# events" with lines read is a quiet source or a log form nftband does not know; it is stated,
# not judged.
_nftban_login_activity_lines() {
    local extra="${1:-}" s="" n="" e="" rej="" last="" when=""
    [[ -n "$extra" ]] && command -v jq >/dev/null 2>&1 || return 0
    jq -e '.source_activity' <<<"$extra" >/dev/null 2>&1 || return 0
    echo "  Read since nftband started:"
    while IFS='|' read -r s n e rej last; do
        [[ -n "$s" ]] || continue
        when="no login event yet"
        if [[ "$last" =~ ^[0-9]+$ && "$last" -gt 0 ]]; then
            when="last login event $(date -d "@$last" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "at $last")"
        fi
        [[ "$rej" =~ ^[0-9]+$ && "$rej" -gt 0 ]] && when+=", $rej login lines without a usable address"
        echo "    $s: $n lines, $e login events, $when"
    done < <(jq -r '.source_activity | to_entries | sort_by(.key)[] | [.key, .value.lines, .value.events, .value.rejected, (.value.last_event // 0)] | map(tostring) | join("|")' <<<"$extra" 2>/dev/null)
    return 0
}

# v1.243: is each log source alive (status extra.source_life, decided by nftband; nothing is decided
# here)? Quiet, broken, moved and changed format have their own text; what the facts do not decide is
# "not verified". Only a fault has a warning sign. Web logs with the same answer are one line.
_nftban_login_life_lines() {
    local extra="${1:-}" n="" name="" st="" why="" last="" since="" other="" oread="" k="" sign="" text=""
    [[ -n "$extra" ]] && command -v jq >/dev/null 2>&1 || return 0
    jq -e '.source_life' <<<"$extra" >/dev/null 2>&1 || return 0
    echo "  Is each log source alive?"
    while IFS='|' read -r n name st why last since other oread k; do
        [[ -n "$name" ]] || continue
        [[ "$name" == journal ]] && name="system journal"
        [[ "$n" =~ ^[0-9]+$ && "$n" -gt 1 ]] && name="$n web access logs (e.g. $name)"
        [[ "$other" == journal ]] && other="the system journal"
        last=$(_nftban_login_when "$last"); since=$(_nftban_login_when "$since"); sign=""
        case "$st:$why" in
            ACTIVE:*)                       text="read, last line $last." ;;
            QUIET:service_stopped)          text="quiet. The service is stopped, so nothing is written. This is not a fault." ;;
            QUIET:rotated)                  text="quiet. The log was rotated and nothing was written since. This is not a fault." ;;
            QUIET:*)                        text="quiet. NFTBan reads it; nothing was written since $last. This is not a fault." ;;
            BROKEN:reader_ended)            sign=1; text="BROKEN. The reader of NFTBan has ended and is started again. Until then login failures are not counted. See: journalctl -u nftband -n 50" ;;
            BROKEN:no_lines_delivered)      sign=1; text="BROKEN. The log grows, but no line reaches NFTBan since $since. Login failures are not counted. See: journalctl -u nftband -n 50" ;;
            BROKEN:*)                       sign=1; text="BROKEN. NFTBan cannot open it: check its permissions and SELinux or AppArmor. Login failures are not counted." ;;
            MOVED:old_file_still_written)   sign=1; text="MOVED. The log was replaced, but the program still writes to the old file $other. Reload or restart the program. Until then login failures are not counted." ;;
            MOVED:*)
                text="MOVED. The settings of the program now name $other."
                if [[ "$oread" == true ]]; then text+=" NFTBan reads it there."
                else sign=1; text+=" NFTBan does not read it there: login failures are not counted."; fi ;;
            FORMAT_CHANGED:*)               sign=1; text="CHANGED FORMAT. $k login lines have a form that NFTBan does not know, and none was understood since. They are not counted. Please report the program and its version to NFTBan." ;;
            UNVERIFIED:file_gone)           text="not verified. The file does not exist any more. Either the program creates it with its next line, or it writes to another place." ;;
            UNVERIFIED:no_growth)           text="not verified. Nothing was written since $last. Either nothing happened, or the program writes to another place." ;;
            UNVERIFIED:address_not_found)   text="not verified. $k login lines had no usable address, and none was understood since. Either the format changed, or a client sent such user names." ;;
            UNVERIFIED:settings_name_other) text="not verified. The settings of the program name $other, but nothing newer was written there. Perhaps the program was not reloaded." ;;
            UNVERIFIED:no_line_yet)         text="not verified. No line has arrived since nftband started." ;;
            UNVERIFIED:not_checked_yet)     text="not verified yet. NFTBan has just started to read it; the next check is within 5 minutes." ;;
            *)                              text="not verified." ;;
        esac
        echo "    ${sign:+⚠️  }$name: $text"
    done < <(jq -r 'def clean: tostring | gsub("[[:cntrl:]|]"; " ");
        [.source_life[]? | . + {name: (.path // .source)}]
        | group_by(if .service == "http-auth" and .state != "MOVED" then [.source, .state, (.reason // "")] else [.source, .name] end)[]
        | [length, .[0].name, .[0].state, (.[0].reason // ""), ([.[].last_line // 0] | max), ([.[].since // 0] | max), (.[0].other // ""), (.[0].other_read // false), (.[0].unknown // 0)]
        | map(clean) | join("|")' <<<"$extra" 2>/dev/null)
    return 0
}

# v1.241 row 1127: the LoginMon input sources nftband reports (lib/module_authority.sh
# nftban_login_daemon_sources, existing modules IPC). Replaces the Configured / Active Mode
# lines: LOGIN_MODE is deprecated and changes no source. Suricata EVE feeds no LoginMon
# detection (no EVE watcher since v1.239, #1597/#1599).
_nftban_login_input_sources_lines() {
    local lines="" rc=0 s st
    declare -F nftban_login_daemon_sources >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
    echo "LoginMon input sources (reported by nftband):"
    if declare -F nftban_login_daemon_sources >/dev/null 2>&1; then
        lines="$(nftban_login_daemon_sources 2>/dev/null)" || rc=$?
    else
        rc=1
    fi
    if [[ $rc -ne 0 ]]; then
        echo "  UNKNOWN (nftband did not answer)"
    elif [[ -z "$lines" ]]; then
        echo "  none reported yet"
    else
        while IFS=$'\t' read -r s st; do
            [[ -n "$s" ]] && echo "  $s: $st"
        done <<<"$lines"
    fi
    echo "  Suricata EVE alerts: not read by LoginMon (no login detection uses them)."
    echo "  LOGIN_MODE is deprecated (v1.241): nftband reads the same sources for every value."
    return 0
}

# JSON-aware status function
# v1.238 (module verification batch 1, BUG-LOGIN-STATUS-REPORTS-ACTIVE-AFTER-DISABLE): `login status`
# said "loginmon module active" / service_status "running" from the systemd unit alone, also after a
# verified disable. The module state now comes from nftband's own `modules` answer:
# active | disabled | unknown (no answer) | not_running (nftband down). Used by text and --json.
_nftban_loginmon_module_state() {
    systemctl is-active --quiet nftband.service 2>/dev/null || { echo not_running; return 0; }
    local raw="" st=""
    if raw=$(_loginmon_ipc_call 2>/dev/null) && command -v jq >/dev/null 2>&1; then
        st=$(jq -r '.data[]? | select(.name=="loginmon") | "\(.enabled) \(.running)"' <<<"$raw" 2>/dev/null) || st=""
    fi
    case "$st" in
        "true true") echo active ;;
        "false "*)   echo disabled ;;
        *)           echo unknown ;;
    esac
}

_nftban_login_cmd_status_json() {
    local json_mode="${1:-false}"

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local config_file="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf"
        local config_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"
        local config_exists="false"
        local module_exists="false"
        local service_status="not_installed"
        local log_lines=0

        [[ -f "$config_file" ]] || [[ -f "$config_local" ]] && config_exists="true"
        [[ -f "${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" ]] && module_exists="true"

        # v1.48.0: Check nftband daemon, not removed bash service
        if systemctl is-active --quiet nftband.service 2>/dev/null; then
            service_status="running"
        fi
        local loginmon_module
        loginmon_module=$(_nftban_loginmon_module_state)

        if [[ -f "$NFTBAN_LOGIN_ALERT_LOG" ]]; then
            log_lines=$(wc -l < "$NFTBAN_LOGIN_ALERT_LOG" 2>/dev/null || echo "0")
        fi

        local data
        if command -v jq &>/dev/null; then
            # Use default values for config variables if they're not set
            data=$(jq -n \
                --arg config_exists "$config_exists" \
                --arg module_exists "$module_exists" \
                --arg service_status "$service_status" \
                --arg loginmon_module "$loginmon_module" \
                --arg enabled "${NFTBAN_LOGIN_ALERT_ENABLED:-false}" \
                --arg email "${NFTBAN_LOGIN_ALERT_EMAIL:-}" \
                --arg format "${NFTBAN_LOGIN_ALERT_FORMAT:-text}" \
                --arg geoip "${NFTBAN_LOGIN_ALERT_GEOIP:-false}" \
                --arg ssh "${NFTBAN_LOGIN_ALERT_SSH:-false}" \
                --arg su "${NFTBAN_LOGIN_ALERT_SU:-false}" \
                --arg sudo "${NFTBAN_LOGIN_ALERT_SUDO:-false}" \
                --arg console "${NFTBAN_LOGIN_ALERT_CONSOLE:-false}" \
                --arg alert_failed "${NFTBAN_LOGIN_ALERT_FAILED:-false}" \
                --arg threshold "${NFTBAN_LOGIN_FAILED_THRESHOLD:-5}" \
                --arg window "${NFTBAN_LOGIN_FAILED_WINDOW:-300}" \
                --arg log_lines "$log_lines" \
                '{
                    config_exists: ($config_exists == "true"),
                    module_exists: ($module_exists == "true"),
                    service_status: $service_status,
                    loginmon_module: $loginmon_module,
                    config: {
                        enabled: ($enabled == "true"),
                        email: $email,
                        format: $format,
                        geoip: ($geoip == "true")
                    },
                    monitoring: {
                        ssh: ($ssh == "true"),
                        su: ($su == "true"),
                        sudo: ($sudo == "true"),
                        console: ($console == "true")
                    },
                    failed_attempts: {
                        alert_on_failed: ($alert_failed == "true"),
                        threshold: ($threshold | tonumber),
                        window_seconds: ($window | tonumber)
                    },
                    log_lines: ($log_lines | tonumber)
                }')
        else
            # Fallback for systems without jq - use default values
            local enabled="${NFTBAN_LOGIN_ALERT_ENABLED:-false}"
            local threshold="${NFTBAN_LOGIN_FAILED_THRESHOLD:-5}"
            data="{\"config_exists\":$config_exists,\"module_exists\":$module_exists,\"service_status\":\"$service_status\",\"loginmon_module\":\"$loginmon_module\",\"enabled\":$enabled,\"log_lines\":$log_lines,\"threshold\":$threshold}"
        fi

        json_output "true" "$data"
        return 0
    fi

    nftban_login_cmd_status
}

nftban_login_cmd_install() {
    # v1.48.0: Login monitoring is handled by the Go daemon (nftband) loginmon module
    # The standalone nftban-login-monitor.service was removed in v1.23.0

    echo "NFTBan Login Monitor"
    echo "===================="
    echo ""
    echo "Login monitoring is built into the nftband daemon (loginmon module)."
    echo "No separate service installation is needed."
    echo ""

    # Check if daemon is running
    if systemctl is-active --quiet nftband.service 2>/dev/null; then
        echo "✅ nftband daemon is running (loginmon module active)"
    else
        echo "⚠️  nftband daemon is not running"
        echo "   Start it with: $(nftban_daemon_start_hint 2>/dev/null || echo 'systemctl start nftband')"
    fi

    echo ""
    echo "To configure login monitoring:"
    echo "  nftban login enable       Enable login alerts"
    echo "  nftban login status       Check monitoring status"
    echo ""
    echo "Configuration: /etc/nftban/conf.d/login/main.conf"
}

# v1.238 (BUG-LOGIN-DISABLE-REPORTS-SUCCESS-WITHOUT-LOCAL-FILE, BUG-LOGIN-RELOAD-HINT-DOES-NOT-APPLY-
# MODULE-CHANGES; owner GO 2026-11-23). Path: command -> LOGIN_ENABLED in conf.d/login/main.conf.local
# -> nftband loginmon reads it at daemon START (internal/loginmon/module.go loadConfig; Start() gate),
# SIGHUP does not reconfigure running modules -> applied only by an nftband restart -> verified by the
# daemon's own `modules` IPC (loginmon .enabled / .running). Success is reported only when verified.
#
# _nftban_login_effective_enabled — LOGIN_ENABLED as nftband resolves it: main.conf, then
# main.conf.local, then the central nftban.conf.local (last wins; scorer*.conf never carry it).
# Sets _NFTBAN_LOGIN_EFFECTIVE_VAL and _NFTBAN_LOGIN_EFFECTIVE_SRC (call it directly, not in $()).
_nftban_login_effective_enabled() {
    local cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}" f line val=""
    _NFTBAN_LOGIN_EFFECTIVE_SRC=""
    for f in "$cfg/conf.d/login/main.conf" "$cfg/conf.d/login/main.conf.local" "$cfg/nftban.conf.local"; do
        [[ -r "$f" ]] || continue
        line=$(grep -E '^[[:space:]]*LOGIN_ENABLED=' "$f" 2>/dev/null | tail -n 1) || line=""
        [[ -n "$line" ]] || continue
        line="${line#*=}"; line="${line%%#*}"; line="${line//\"/}"; line="${line//\'/}"
        val="${line//[[:space:]]/}"
        _NFTBAN_LOGIN_EFFECTIVE_SRC="$f"
    done
    _NFTBAN_LOGIN_EFFECTIVE_VAL="$val"
}

# _nftban_login_apply_daemon_state <true|false> — set, apply and verify LoginMon's daemon state.
# rc 0 only when nftband reports the module in the wanted state (or, for "false", nftband is not
# running at all, so nothing is detecting); rc 1 with the observed state otherwise.
_nftban_login_apply_daemon_state() {
    local want="$1" cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}" main_local eff
    main_local="$cfg/conf.d/login/main.conf.local"
    if [[ ! -f "$main_local" ]]; then
        mkdir -p "$(dirname "$main_local")" || return 1
        echo "# NFTBan Login Monitor - User Overrides" > "$main_local" || return 1
        chmod 640 "$main_local"
        chown root:nftban "$main_local" 2>/dev/null || true
    fi
    _nftban_login_set_config "LOGIN_ENABLED" "$want" "$main_local" || {
        echo "ERROR: could not write LOGIN_ENABLED to $main_local — nothing changed in nftband" >&2
        return 1
    }
    _nftban_login_effective_enabled
    eff="$_NFTBAN_LOGIN_EFFECTIVE_VAL"
    if [[ "$eff" != "$want" ]]; then
        echo "ERROR: LOGIN_ENABLED=\"$eff\" in ${_NFTBAN_LOGIN_EFFECTIVE_SRC:-a later config file} overrides $main_local;" >&2
        echo "       login monitoring is NOT $([[ "$want" == true ]] && echo enabled || echo disabled). Change it there." >&2
        return 1
    fi
    if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
        if [[ "$want" == "false" ]]; then
            echo "✅ Login monitoring disabled (saved; nftband is not running, so nothing is detecting)"
            return 0
        fi
        echo "ERROR: saved LOGIN_ENABLED=\"true\", but nftband is not running — login monitoring is NOT active." >&2
        echo "       Start it: $(nftban_daemon_start_hint 2>/dev/null || echo 'systemctl start nftband')" >&2
        return 1
    fi
    local i raw st=""
    # v1.240 (BUG-INSTALLER-LOGIN-ENABLE-EXIT-MINUS1-DURING-UPGRADE-WARNING): when the running
    # nftband already reports loginmon in the wanted state, nothing is left to apply: no restart.
    # The installer calls `login enable` right after it (re)started nftband; the extra restart
    # plus this wait exceeded the installer's 30 s command timeout (exit -1 warning).
    if raw=$(_loginmon_ipc_call 2>/dev/null) && command -v jq >/dev/null 2>&1; then
        st=$(jq -r '.data[]? | select(.name=="loginmon") | "\(.enabled) \(.running)"' <<<"$raw" 2>/dev/null) || st=""
        if [[ "$st" == "$want $want" ]]; then
            echo "✅ Login monitoring $([[ "$want" == true ]] && echo enabled || echo disabled) — verified: nftband already reports loginmon enabled=$want running=$want (no restart needed)"
            return 0
        fi
    fi
    st=""
    # nftband reads LOGIN_ENABLED only at start (a reload does not reconfigure running modules).
    echo "  Restarting nftband to apply (existing bans stay in the kernel sets)..."
    if declare -F nftban_daemon_restart >/dev/null 2>&1; then
        nftban_daemon_restart || { echo "ERROR: nftband restart failed — state not applied" >&2; return 1; }
    else
        systemctl restart nftband.service || { echo "ERROR: nftband restart failed — state not applied" >&2; return 1; }
    fi
    for (( i = 0; i < 30; i++ )); do
        if raw=$(_loginmon_ipc_call 2>/dev/null) && command -v jq >/dev/null 2>&1; then
            st=$(jq -r '.data[]? | select(.name=="loginmon") | "\(.enabled) \(.running)"' <<<"$raw" 2>/dev/null) || st=""
            [[ "$st" == "$want $want" ]] && break
        fi
        sleep 1
    done
    if [[ "$st" == "$want $want" ]]; then
        echo "✅ Login monitoring $([[ "$want" == true ]] && echo enabled || echo disabled) — verified: nftband reports loginmon enabled=$want running=$want"
        return 0
    fi
    echo "ERROR: nftband did not confirm the change (loginmon enabled/running: ${st:-no answer}) — check: journalctl -u nftband -n 50" >&2
    return 1
}

nftban_login_cmd_enable() {
    # Enable monitoring for specific type or service
    # Usage: nftban login enable [ssh|su|sudo|console|service|all]

    # v1.230.0 PR-5c-B3 — FAIL CLOSED BEFORE ANY STATE CHANGE.
    # This must stay the FIRST executable statement: the split is refused before the
    # .local override files are created and before any key is written, so a refusal
    # leaves the whole /etc/nftban tree byte-identical.
    nftban_config_split_guard login || return $?

    local target="${1:-}"

    # v1.241: words after the target were dropped and the target was switched.
    (( $# < 2 )) || nftban_refuse_extra_args "login enable ${target}" \
        "Usage: nftban login enable [ssh|su|sudo|console|service|all]. There is no dry run." "${@:2}" || return 1

    local config_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
        return 1
    fi

    # Check mail prerequisites (non-blocking — alerts still log without MTA)
    if declare -F nftban_prereq_check_mail >/dev/null 2>&1; then
        nftban_prereq_check_mail
        if ! nftban_prereq_satisfied; then
            echo "  [INFO] Email alerts require a mail transport agent"
            nftban_prereq_report || true
            echo "  Continuing — login monitoring will log events even without email."
            echo ""
        fi
    fi

    # Ensure local config exists
    if [[ ! -f "$config_local" ]]; then
        mkdir -p "$(dirname "$config_local")" || return 1
        echo "# NFTBan Login Alert - User Overrides" > "$config_local"
        echo "# This file overrides defaults from login_alert.conf" >> "$config_local"
        chmod 640 "$config_local"
        chown root:nftban "$config_local" 2>/dev/null || true
    fi

    case "$target" in
        ssh)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SSH" "true" "$config_local"
            echo "✅ Saved: SSH login alerts enabled (nftband's detection and bans are not changed; for those: nftban login enable)"
            ;;
        su)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SU" "true" "$config_local"
            echo "✅ Saved: SU login alerts enabled (nftband's detection and bans are not changed; for those: nftban login enable)"
            ;;
        sudo)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SUDO" "true" "$config_local"
            echo "✅ Saved: SUDO alerts enabled (nftband's detection and bans are not changed; for those: nftban login enable)"
            ;;
        console)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_CONSOLE" "true" "$config_local"
            echo "✅ Saved: console login alerts enabled (nftband's detection and bans are not changed; for those: nftban login enable)"
            ;;
        all)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_ENABLED" "true" "$config_local"
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SSH" "true" "$config_local"
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SU" "true" "$config_local"
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SUDO" "true" "$config_local"
            # v1.150 (MOD-06): also flip LOGIN_ENABLED=true for the Go daemon
            # loginmon module (mirrors the service/default branch). Previously
            # `enable all` set only the alert keys, so detection stayed at the
            # daemon default — `login enable all` over-claimed.
            _nftban_login_apply_daemon_state true || return 1
            echo "✅ Login alerts enabled (ssh, su, sudo)"
            ;;
        service|"")
            # v1.48.0: Login monitoring handled by nftband daemon loginmon module
            # Enable config + ensure daemon is running (no separate service needed)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_ENABLED" "true" "$config_local"
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SSH" "true" "$config_local"

            # v1.238: apply to the nftband loginmon module and verify it (restart, modules IPC).
            _nftban_login_apply_daemon_state true || return 1
            echo ""
            echo "  Detected services are monitored automatically:"
            echo "  - SSH (journalctl)"
            echo "  - DirectAdmin, cPanel, Plesk (file watchers)"
            echo "  - Dovecot, Postfix, Exim (journal or their own log file)"
            echo "  What is really read on this server: nftban login status"
            ;;
        *)
            echo "ERROR: Unknown target: $target" >&2
            echo "Usage: nftban login enable [ssh|su|sudo|console|service|all]" >&2
            return 1
            ;;
    esac
}

nftban_login_cmd_disable() {
    # Disable monitoring for specific type or service
    # Usage: nftban login disable [ssh|su|sudo|console|service|all]

    # v1.230.0 PR-5c-B3 — FAIL CLOSED BEFORE ANY STATE CHANGE (see cmd_enable).
    nftban_config_split_guard login || return $?

    local target="${1:-}"

    # v1.241: words after the target were dropped and the target was switched.
    (( $# < 2 )) || nftban_refuse_extra_args "login disable ${target}" \
        "Usage: nftban login disable [ssh|su|sudo|console|service|all]. There is no dry run." "${@:2}" || return 1

    local config_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
        return 1
    fi

    # Ensure local config exists
    if [[ ! -f "$config_local" ]]; then
        mkdir -p "$(dirname "$config_local")" || return 1
        echo "# NFTBan Login Alert - User Overrides" > "$config_local"
        chmod 640 "$config_local"
        chown root:nftban "$config_local" 2>/dev/null || true
    fi

    case "$target" in
        ssh)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SSH" "false" "$config_local"
            echo "✅ Saved: SSH login alerts disabled (nftband's detection and bans are not changed; for those: nftban login disable)"
            ;;
        su)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SU" "false" "$config_local"
            echo "✅ Saved: SU login alerts disabled (nftband's detection and bans are not changed; for those: nftban login disable)"
            ;;
        sudo)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SUDO" "false" "$config_local"
            echo "✅ Saved: SUDO alerts disabled (nftband's detection and bans are not changed; for those: nftban login disable)"
            ;;
        console)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_CONSOLE" "false" "$config_local"
            echo "✅ Saved: console login alerts disabled (nftband's detection and bans are not changed; for those: nftban login disable)"
            ;;
        all)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_ENABLED" "false" "$config_local"
            # v1.150 (MOD-06): mirror the enable-all LOGIN_ENABLED write — flip
            # the Go daemon loginmon switch off too (only if the override file
            # exists; no need to create it just to disable).
            # v1.238: always applied and verified (was skipped when main.conf.local was absent).
            _nftban_login_apply_daemon_state false || return 1
            ;;
        service|"")
            # v1.48.0: Disable login alerts in config (the daemon module is applied below)
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_ENABLED" "false" "$config_local"
            _nftban_login_set_config "NFTBAN_LOGIN_ALERT_SSH" "false" "$config_local"

            # v1.238: apply to the nftband loginmon module and verify (was skipped when
            # main.conf.local was absent, and never applied without a restart).
            _nftban_login_apply_daemon_state false || return 1

            # Clean up legacy service if still present
            local service_name="${NFTBAN_SERVICE_LOGIN_MONITOR:-nftban-login-monitor.service}"
            systemctl stop "${service_name}" 2>/dev/null || true
            systemctl disable "${service_name}" 2>/dev/null || true
            ;;
        *)
            echo "ERROR: Unknown target: $target" >&2
            echo "Usage: nftban login disable [ssh|su|sudo|console|service|all]" >&2
            return 1
            ;;
    esac
}

_nftban_login_set_config() {
    # Helper: Set config value in local override file
    local key="$1"
    local value="$2"
    local file="$3"

    # Ensure file exists and has correct permissions
    if [[ ! -f "$file" ]]; then
        mkdir -p "$(dirname "$file")" || return 1
        touch "$file"
        chmod 640 "$file"
        chown root:nftban "$file" 2>/dev/null || true
    fi

    # Write with quotes for consistency with base config
    if grep -q "^${key}=" "$file" 2>/dev/null; then
        # Written in place: sed -i replaces the file and leaves it root:root (v1.241).
        local _new
        _new=$(sed "s|^${key}=.*|${key}=\"${value}\"|" "$file") || return 1
        printf '%s\n' "$_new" > "$file"
    else
        echo "${key}=\"${value}\"" >> "$file"
    fi
}

nftban_login_cmd_logs() {
    # Show login alert logs
    local lines="${1:-50}"

    echo "NFTBan Login Alert Logs (last $lines lines)"
    echo "==========================================="
    echo ""

    if [[ -f "$NFTBAN_LOGIN_ALERT_LOG" ]]; then
        tail -n "$lines" "$NFTBAN_LOGIN_ALERT_LOG"
    else
        echo "No log file found at: $NFTBAN_LOGIN_ALERT_LOG"
    fi

    echo ""
    echo "Daemon logs (last $lines lines):"
    echo "================================="
    journalctl -u nftband.service -n "$lines" --no-pager 2>/dev/null || echo "Daemon not running"
}

nftban_login_cmd_test() {
    # Test login alert system
    nftban_login_test
}

nftban_login_cmd_run() {
    # Run login monitoring (for service)
    # Uses consolidated login module for multi-service detection
    # v1.241 (owner GO 2026-12-23): alert-only; this monitor never bans.
    cat >&2 <<'WARN'
WARNING: Legacy login monitor

This command is deprecated and operates in alert-only mode.
Automatic IP blocking is disabled for this legacy monitor.

Use the supported LoginMon service for active protection.
See: nftban login status

WARN

    # Normalize boolean value (accepts true/TRUE/yes/YES/1/on/ON)
    local alert_enabled
    if declare -f nftban_normalize_boolean >/dev/null 2>&1; then
        alert_enabled="$(nftban_normalize_boolean "$NFTBAN_LOGIN_ALERT_ENABLED")"
    else
        # Local fallback normalization
        local val="${NFTBAN_LOGIN_ALERT_ENABLED,,}"  # lowercase
        case "$val" in
            true|yes|1|on) alert_enabled="true" ;;
            *) alert_enabled="false" ;;
        esac
    fi

    if [[ "$alert_enabled" != "true" ]]; then
        echo "ERROR: Login alerts are disabled in configuration" >&2
        return 1
    fi

    # Use consolidated login module (SSH + mail services)
    if declare -f nftban_login_start &>/dev/null; then
        # Initialize and detect services
        nftban_login_init || {
            echo "ERROR: Failed to initialize login module" >&2
            return 1
        }

        # Build detected services list for banner
        local detected_services=""
        local all_services="ssh dovecot exim postfix apache nginx pureftpd vsftpd proftpd directadmin cpanel plesk"
        # IFS-independent split: the CLI runs under IFS=$'\n\t' (v1.186.1 class)
        local -a _all_svcs=()
        IFS=' ' read -ra _all_svcs <<< "$all_services"
        for svc in "${_all_svcs[@]}"; do
            if nftban_login_service_detected "$svc" 2>/dev/null; then
                [[ -n "$detected_services" ]] && detected_services+=" "
                detected_services+="$svc"
            fi
        done
        [[ -z "$detected_services" ]] && detected_services="ssh"

        # Startup banner for debugging
        local timestamp
        timestamp=$(date '+%Y-%m-%d %H:%M:%S')
        echo "[$timestamp] NFTBan Login Monitor starting"
        echo "[$timestamp] Mode: ${_LOGIN_ACTIVE_MODE:-classic}"
        echo "[$timestamp] Services detected: $detected_services"
        logger -t nftban-login-monitor "Started: mode=${_LOGIN_ACTIVE_MODE:-classic} detected=$detected_services" 2>/dev/null || true

        # Start consolidated monitoring (SSH + Dovecot + Postfix + Exim)
        nftban_login_start
    else
        # Fallback to alert-only mode if main module not loaded
        echo "WARNING: Main login module not loaded, using alert-only mode (SSH only)" >&2
        logger -t nftban-login-monitor "Started: mode=alert-only (SSH only)" 2>/dev/null || true
        nftban_login_monitor_all
    fi
}

# v1.116 Cand1: Fetch raw `modules` IPC response from nftband daemon.
# Emits the JSON response on stdout, returns non-zero if daemon/socket/socat
# unavailable. Mirrors the proven pattern in cmd_watchdog.sh:_watchdog_ipc_call
# (read-only IPC call to an already-existing daemon method; no new method).
_loginmon_ipc_call() {
    local socket_path="${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock"
    [[ -S "$socket_path" ]] || return 1
    command -v socat >/dev/null 2>&1 || return 1
    local resp=""
    resp=$(echo '{"method":"modules","params":{}}' | \
        timeout 5 socat -t 5 - "UNIX-CONNECT:$socket_path" 2>/dev/null) || return 1
    [[ -n "$resp" ]] || return 1
    printf '%s' "$resp"
}

# v1.116 Cand1: Extract the LoginMon module's `.extra` object from the raw
# `modules` IPC response. Emits the extra object (JSON) on stdout, empty
# string on miss. jq required; absent jq → empty (caller falls back).
_loginmon_extract_extra() {
    command -v jq >/dev/null 2>&1 || return 1
    local extra=""
    extra=$(jq -c '.data[]? | select(.name=="loginmon") | .extra // empty' 2>/dev/null) || return 1
    [[ -n "$extra" ]] || return 1
    printf '%s' "$extra"
}

nftban_login_cmd_stats() {
    # v1.116 Cand1: daemon-first formatter consuming LoginMon Module Status Extra.
    # Falls back to file-log-only behavior if daemon/socket/socat/jq absent.
    local module_extra=""
    local ipc_raw=""
    if ipc_raw=$(_loginmon_ipc_call 2>/dev/null); then
        module_extra=$(printf '%s' "$ipc_raw" | _loginmon_extract_extra 2>/dev/null) || module_extra=""
    fi

    echo "NFTBan Login Statistics"
    echo "======================="
    echo ""

    if [[ -n "$module_extra" ]] && command -v jq >/dev/null 2>&1; then
        # Tier 1 — module status header
        local sources suricata tracked
        # v1.241 row 1127: the input sources nftband reports, not the deprecated LOGIN_MODE label.
        sources=$(printf '%s' "$module_extra" | jq -r '(.input_sources // {}) | to_entries | sort_by(.key) | map("\(.key) \(.value)") | join(", ") | if . == "" then "none reported yet" else . end' 2>/dev/null || echo "unknown")
        suricata=$(printf '%s' "$module_extra" | jq -r '.suricata_available // false' 2>/dev/null || echo "false")
        tracked=$(printf '%s' "$module_extra" | jq -r '.tracked_ips // 0' 2>/dev/null || echo "0")
        echo "Module Status (from daemon):"
        printf "  %-20s %s\n" "Input sources:" "$sources"
        if [[ "$suricata" == "true" ]]; then
            printf "  %-20s %s\n" "Suricata:" "available"
        else
            printf "  %-20s %s\n" "Suricata:" "unavailable"
        fi
        printf "  %-20s %s\n" "Tracked IPs:" "$tracked"
        echo ""

        # Tier 1 + 2 — totals
        local d_total d_v4 d_v6 b_total b_v4 b_v6 esc perm uniq
        d_total=$(printf '%s' "$module_extra" | jq -r '.total_detections // 0' 2>/dev/null || echo "0")
        d_v4=$(printf '%s' "$module_extra" | jq -r '.detections_ipv4 // 0' 2>/dev/null || echo "0")
        d_v6=$(printf '%s' "$module_extra" | jq -r '.detections_ipv6 // 0' 2>/dev/null || echo "0")
        b_total=$(printf '%s' "$module_extra" | jq -r '.total_bans // 0' 2>/dev/null || echo "0")
        b_v4=$(printf '%s' "$module_extra" | jq -r '.bans_ipv4 // 0' 2>/dev/null || echo "0")
        b_v6=$(printf '%s' "$module_extra" | jq -r '.bans_ipv6 // 0' 2>/dev/null || echo "0")
        esc=$(printf '%s' "$module_extra" | jq -r '.total_escalations // 0' 2>/dev/null || echo "0")
        perm=$(printf '%s' "$module_extra" | jq -r '.total_permanent // 0' 2>/dev/null || echo "0")
        uniq=$(printf '%s' "$module_extra" | jq -r '.unique_ips // 0' 2>/dev/null || echo "0")
        echo "Totals:"
        printf "  %-20s %s (IPv4: %s / IPv6: %s)\n" "Detections:" "$d_total" "$d_v4" "$d_v6"
        printf "  %-20s %s (IPv4: %s / IPv6: %s)\n" "Bans:" "$b_total" "$b_v4" "$b_v6"
        printf "  %-20s %s\n" "Escalations:" "$esc"
        printf "  %-20s %s\n" "Permanent Bans:" "$perm"
        printf "  %-20s %s\n" "Unique Offenders:" "$uniq"
        echo ""

        # Tier 3 — Top services by detections
        local top_dbs
        top_dbs=$(printf '%s' "$module_extra" | jq -r '
            (.detections_by_service // {}) | to_entries
            | sort_by(-.value) | .[:5]
            | map("  \(.key)\t\(.value)") | .[]' 2>/dev/null || true)
        if [[ -n "$top_dbs" ]]; then
            echo "Top Services (by detections):"
            printf '%s\n' "$top_dbs"
            echo ""
        fi

        # Tier 3 — Top reasons by bans
        local top_rbs
        top_rbs=$(printf '%s' "$module_extra" | jq -r '
            (.bans_by_reason // {}) | to_entries
            | sort_by(-.value) | .[:5]
            | map("  \(.key)\t\(.value)") | .[]' 2>/dev/null || true)
        if [[ -n "$top_rbs" ]]; then
            echo "Top Reasons (by bans):"
            printf '%s\n' "$top_rbs"
            echo ""
        fi

        # Tier 4 — Subnet aggregation (v1.113). Section omitted when all zero.
        local sub_p sub_b sub_w sub_nonzero
        sub_p=$(printf '%s' "$module_extra" | jq -r '.subnet_pressure_count // 0' 2>/dev/null || echo "0")
        sub_b=$(printf '%s' "$module_extra" | jq -r '.subnet_bans_total // 0' 2>/dev/null || echo "0")
        sub_w=$(printf '%s' "$module_extra" | jq -r '.subnet_watch_active // 0' 2>/dev/null || echo "0")
        sub_nonzero="false"
        if [[ "$sub_p" != "0" || "$sub_b" != "0" || "$sub_w" != "0" ]]; then
            sub_nonzero="true"
        fi
        if [[ "$sub_nonzero" == "true" ]]; then
            echo "Subnet Aggregation (v1.113):"
            printf "  %-20s %s (observe-mode counter)\n" "Pressure events:" "$sub_p"
            printf "  %-20s %s (enforce-mode counter)\n" "CIDR bans:" "$sub_b"
            printf "  %-20s %s (gauge)\n" "Watched prefixes:" "$sub_w"
            echo ""
        fi
    else
        echo "Module Status: (daemon unreachable — file-log fallback only)"
        echo ""
    fi

    # File-log section (preserved from pre-v1.116 behavior).
    local log_file="$NFTBAN_LOGIN_ALERT_LOG"
    local total_events=0
    local failed_events=0
    local today_events=0
    local today
    today=$(date '+%Y-%m-%d')

    if [[ -f "$log_file" ]]; then
        total_events=$(wc -l < "$log_file" 2>/dev/null)
        total_events=${total_events:-0}
        failed_events=$(grep -c "FAILED" "$log_file" 2>/dev/null) || failed_events=0
        today_events=$(grep -c "\[$today" "$log_file" 2>/dev/null) || today_events=0
    fi

    echo "Today's logged events (file: $log_file):"
    echo "  Total:                $total_events"
    # v1.240 (BUG-LOGIN-STATS-SUCCESSFUL-READS-RETIRED-LOGIN-ALERT-LOG): successful logins were counted
    # from login_alert.log, written only by the shell login monitor, which has had no unit since
    # v1.55.0. A 0 there was not a measurement.
    echo "  Successful:           Not recorded by NFTBan"
    echo "  Failed:               $failed_events"
    echo "  Today:                $today_events"
    echo ""

    # Daemon uptime (v1.48.0: use nftband, not removed service)
    if systemctl is-active --quiet nftband.service 2>/dev/null; then
        local uptime
        uptime=$(systemctl show nftband.service --property=ActiveEnterTimestamp --value 2>/dev/null || echo "unknown")
        echo "Daemon Started: $uptime"
    fi
}

# JSON-aware stats function
_nftban_login_cmd_stats_json() {
    local json_mode="${1:-false}"

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local log_file="$NFTBAN_LOGIN_ALERT_LOG"
        local total_events=0
        local failed_events=0
        local today_events=0
        local today
        today=$(date '+%Y-%m-%d')
        local service_running="false"
        # v1.240 (BUG-LOGIN-STATS-SUCCESSFUL-READS-RETIRED-LOGIN-ALERT-LOG): success = null + reason.
        local success_reason="not recorded by NFTBan: the shell login monitor that wrote login_alert.log has had no unit since v1.55.0"
        local service_uptime=""

        if [[ -f "$log_file" ]]; then
            total_events=$(wc -l < "$log_file" 2>/dev/null)
            total_events=${total_events:-0}
            failed_events=$(grep -c "FAILED" "$log_file" 2>/dev/null) || failed_events=0
            today_events=$(grep -c "\[$today" "$log_file" 2>/dev/null) || today_events=0
        fi

        # v1.48.0: Check nftband daemon, not removed service
        if systemctl is-active --quiet nftband.service 2>/dev/null; then
            service_running="true"
            service_uptime=$(systemctl show nftband.service --property=ActiveEnterTimestamp --value 2>/dev/null) || service_uptime=""
        fi

        # v1.116 Cand1: fetch module status from daemon. Omit .module key
        # entirely when unavailable to keep wire format compatible.
        local module_extra=""
        local ipc_raw=""
        if ipc_raw=$(_loginmon_ipc_call 2>/dev/null); then
            module_extra=$(printf '%s' "$ipc_raw" | _loginmon_extract_extra 2>/dev/null) || module_extra=""
        fi

        local data
        if command -v jq &>/dev/null; then
            if [[ -n "$module_extra" ]]; then
                data=$(jq -n \
                    --arg total "$total_events" \
                    --arg success_reason "$success_reason" \
                    --arg failed "$failed_events" \
                    --arg today "$today_events" \
                    --arg running "$service_running" \
                    --arg uptime "$service_uptime" \
                    --argjson module "$module_extra" \
                    '{
                        events: {
                            total: ($total | tonumber),
                            success: null,
                            success_reason: $success_reason,
                            failed: ($failed | tonumber),
                            today: ($today | tonumber)
                        },
                        service: {
                            running: ($running == "true"),
                            uptime: $uptime
                        },
                        module: $module
                    }')
            else
                data=$(jq -n \
                    --arg total "$total_events" \
                    --arg success_reason "$success_reason" \
                    --arg failed "$failed_events" \
                    --arg today "$today_events" \
                    --arg running "$service_running" \
                    --arg uptime "$service_uptime" \
                    '{
                        events: {
                            total: ($total | tonumber),
                            success: null,
                            success_reason: $success_reason,
                            failed: ($failed | tonumber),
                            today: ($today | tonumber)
                        },
                        service: {
                            running: ($running == "true"),
                            uptime: $uptime
                        }
                    }')
            fi
        else
            data="{\"total\":$total_events,\"success\":null,\"failed\":$failed_events,\"today\":$today_events,\"service_running\":$service_running}"
        fi

        json_output "true" "$data"
        return 0
    fi

    nftban_login_cmd_stats
}

nftban_login_cmd_health_fix() {
    # Check and auto-fix login monitor issues

    echo "NFTBan Login Monitor Health Check"
    echo "=================================="
    echo ""

    local issues_found=0
    local issues_fixed=0

    # 1. Check config file exists
    local config_file="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf"
    if [[ ! -f "$config_file" ]]; then
        echo "❌ Configuration file missing: $config_file"
        # v1.19.20 FIX
        ((issues_found++)) || true

        if [[ $EUID -eq 0 ]]; then
            echo "   Creating default configuration..."
            mkdir -p "$(dirname "$config_file")" || return 1
            cat > "$config_file" <<'CONF'
# NFTBan Login Alert Configuration
# =============================================================================
# NOTE: Email recipient is configured globally in /etc/nftban/conf.d/mail.conf
#       using NFTBAN_MAIL_RECIPIENT - no need to configure email here!
#
# To override any setting, create /etc/nftban/conf.d/login_alert.conf.local
# and set your custom values there (they will override these defaults).
# =============================================================================

# Enable/disable login monitoring (master switch)
NFTBAN_LOGIN_ALERT_ENABLED=false

# What to monitor (all disabled by default - enable via CLI)
# Use: nftban login enable ssh|su|sudo|console
NFTBAN_LOGIN_ALERT_SSH=false
NFTBAN_LOGIN_ALERT_SU=false
NFTBAN_LOGIN_ALERT_SUDO=false
NFTBAN_LOGIN_ALERT_CONSOLE=false

# GeoIP enrichment (adds location info to alerts)
NFTBAN_LOGIN_ALERT_GEOIP=true

# Alert format: html or text
NFTBAN_LOGIN_ALERT_FORMAT=html

# Log file location
NFTBAN_LOGIN_ALERT_LOG=${NFTBAN_LOG_DIR:-/var/log/nftban}/login_alert.log

# Monitor interval (seconds)
NFTBAN_LOGIN_MONITOR_INTERVAL=5

# IP whitelist (space-separated, these IPs won't trigger alerts)
NFTBAN_LOGIN_WHITELIST=

# Failed login tracking
NFTBAN_LOGIN_ALERT_FAILED=true
NFTBAN_LOGIN_FAILED_THRESHOLD=9
NFTBAN_LOGIN_FAILED_WINDOW=300
CONF
            chmod 640 "$config_file"
            chown root:nftban "$config_file" 2>/dev/null || true
            echo "   ✅ Created default configuration"
            # v1.19.20 FIX
            ((issues_fixed++)) || true
        fi
    else
        echo "✅ Configuration file exists"
    fi

    # 2. Check log directory (atomic creation avoids TOCTOU race)
    local log_dir
    log_dir=$(dirname "$NFTBAN_LOGIN_ALERT_LOG")
    if [[ $EUID -eq 0 ]]; then
        # Try atomic creation - if it already exists, mkdir -p succeeds silently
        if mkdir -p "$log_dir" 2>/dev/null; then
            chown nftban:nftban "$log_dir" 2>/dev/null || true
            chmod 750 "$log_dir" 2>/dev/null || true
        fi
    fi
    if [[ ! -d "$log_dir" ]]; then
        echo "X Log directory missing: $log_dir"
        # v1.19.20 FIX
        ((issues_found++)) || true
    else
        echo "✅ Log directory exists"
    fi

    # 3. Check nftband daemon (loginmon module) — replaces removed bash service
    if systemctl is-active --quiet nftband.service 2>/dev/null; then
        echo "✅ nftband daemon running (loginmon module active)"
    else
        echo "❌ nftband daemon not running (login monitoring inactive)"
        ((issues_found++)) || true

        if [[ $EUID -eq 0 ]]; then
            echo "   Attempting to start nftband..."
            # v1.242: 'systemctl start' also returns 0 when the unit refuses to run (no firewall authority).
            if systemctl start nftband.service 2>/dev/null && systemctl is-active --quiet nftband.service; then
                echo "   ✅ nftband started"
                ((issues_fixed++)) || true
            else
                echo "   ❌ Failed to start nftband"
            fi
        fi
    fi

    # Clean up legacy bash service if still lingering
    if systemctl is-enabled --quiet nftban-login-monitor.service 2>/dev/null; then
        echo "⚠️  Legacy nftban-login-monitor.service still enabled (removed in v1.23.0)"
        if [[ $EUID -eq 0 ]]; then
            systemctl disable --now nftban-login-monitor.service 2>/dev/null || true
            echo "   ✅ Legacy service disabled"
        fi
    fi

    # 5. Check core module
    if [[ ! -f "${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" ]]; then
        echo "❌ Core module not installed"
        # v1.19.20 FIX
        ((issues_found++)) || true
    else
        echo "✅ Core module installed"
    fi

    echo ""
    echo "────────────────────────────────────────────────────────────"
    echo "Issues found:  $issues_found"
    echo "Issues fixed:  $issues_fixed"

    if [[ $issues_found -gt $issues_fixed ]]; then
        echo ""
        echo "Some issues require manual attention or a root shell."
        return 1
    elif [[ $issues_found -eq 0 ]]; then
        echo ""
        echo "✅ Login monitor: OK (no issues)"
    fi

    return 0
}

nftban_login_cmd_restart() {
    # v1.48.0: Restart nftband daemon (loginmon module), not removed bash service

    # v1.241: extra words were dropped and the daemon was restarted.
    (( $# == 0 )) || nftban_refuse_extra_args "login restart" \
        "Usage: nftban login restart. It restarts the nftband daemon; there is no dry run." "$@" || return 1

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: Service management — PolicyKit/polkit authorization failed or insufficient privileges" >&2
        return 1
    fi

    echo "Restarting NFTBan Login Monitor (nftband daemon)"
    echo "================================================="
    echo ""

    if declare -F nftban_switched_off >/dev/null 2>&1 && nftban_switched_off; then
        echo "ERROR: nftband was not restarted: ${NFTBAN_OFF_TEXT:-NFTBan is switched off}" >&2
        return 1
    fi
    if ! systemctl is-active --quiet nftband.service 2>/dev/null && \
       ! systemctl is-enabled --quiet nftband.service 2>/dev/null; then
        echo "ERROR: nftband daemon not installed." >&2
        echo "Login monitoring requires the nftband daemon." >&2
        return 1
    fi

    echo "Restarting nftband daemon..."
    systemctl restart nftband.service
    echo "✅ nftband restarted (loginmon module will reinitialize)"
    echo ""

    systemctl status nftband.service --no-pager -l 2>/dev/null | head -20
}

nftban_login_cmd_mode() {
    # Set login alert email mode: realtime, digest, or both
    # Usage: nftban login mode <realtime|digest|both>

    local mode="${1:-}"

    if [[ -z "$mode" ]]; then
        # Show current mode
        local current_mode="${NFTBAN_LOGIN_ALERT_MODE:-realtime}"
        local digest_time="${NFTBAN_LOGIN_DIGEST_TIME:-08:00}"
        local digest_file="${NFTBAN_LOGIN_DIGEST_FILE:-${NFTBAN_DATA_DIR}/login_digest.json}"
        local digest_count=0

        if [[ -f "$digest_file" ]] && command -v jq &>/dev/null; then
            # `jq -s 'add // [] | length'` yields one integer for a single array AND for
            # accidentally-appended arrays; strip/default guards the later display/arith.
            digest_count=$(jq -s 'add // [] | length' "$digest_file" 2>/dev/null || true)
            digest_count=${digest_count//[^0-9]/}; digest_count=${digest_count:-0}
        fi

        echo "Login Alert Email Mode"
        echo "======================"
        echo ""
        echo "Current Mode: $current_mode"
        echo ""
        echo "Modes:"
        echo "  realtime  - Send email immediately on each trigger"
        echo "  digest    - Collect alerts and send daily summary only"
        echo "  both      - Send realtime alerts AND include in daily digest"
        echo ""
        echo "NFTBan starts no service that sends these emails. The mode is used only while"
        echo "'nftban login run' runs. Detection and bans: nftban login status"
        echo ""
        echo "Digest Settings:"
        echo "  Schedule: Daily at $digest_time (with daily report)"
        echo "  File: $digest_file"
        echo "  Pending alerts: $digest_count"
        echo ""
        echo "Usage: nftban login alert-mode [realtime|digest|both]   (old name: nftban login mode)"
        return 0
    fi

    # Validate mode
    case "$mode" in
        realtime|digest|both)
            ;;
        *)
            echo "ERROR: Invalid mode: $mode" >&2
            echo "Valid modes: realtime, digest, both" >&2
            return 1
            ;;
    esac

    # Set the mode in local config file
    local config_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"
    _nftban_login_set_config "NFTBAN_LOGIN_ALERT_MODE" "$mode" "$config_local"

    echo "✅ Login alert mode set to: $mode"
    echo ""

    echo "NFTBan starts no service that sends these emails. The mode is used only while"
    echo "'nftban login run' runs."

    # Restart daemon if running (to pick up config change)
    if systemctl is-active --quiet nftband.service 2>/dev/null; then
        echo ""
        echo "Restarting nftband daemon..."
        systemctl restart nftband.service 2>/dev/null || true
        echo "✅ Daemon restarted"
    fi
}

nftban_login_cmd_digest() {
    # Manage login digest
    # Usage: nftban login digest <status|send|clear>

    local action="${1:-status}"

    case "$action" in
        status)
            local digest_file="${NFTBAN_LOGIN_DIGEST_FILE:-${NFTBAN_DATA_DIR}/login_digest.json}"
            local count=0

            if [[ -f "$digest_file" ]] && command -v jq &>/dev/null; then
                # single integer for single/appended arrays; guards the `[[ -gt 0 ]]` below.
                count=$(jq -s 'add // [] | length' "$digest_file" 2>/dev/null || true)
                count=${count//[^0-9]/}; count=${count:-0}
            fi

            echo "Login Digest Status"
            echo "==================="
            echo ""
            echo "File: $digest_file"
            echo "Pending alerts: $count"
            echo ""

            if [[ "$count" -gt 0 ]] && command -v jq &>/dev/null; then
                echo "Recent alerts:"
                jq -r '.[-5:] | .[] | "  [\(.timestamp)] \(.user)@\(.ip) - \(.status)"' "$digest_file" 2>/dev/null || true
            fi
            ;;
        send)
            echo "Sending login digest..."
            if type -t nftban_login_digest_send >/dev/null 2>&1; then
                nftban_login_digest_send
            else
                echo "ERROR: Digest send function not available" >&2
                return 1
            fi
            ;;
        clear)
            echo "Clearing login digest..."
            if type -t nftban_login_digest_clear >/dev/null 2>&1; then
                nftban_login_digest_clear
                echo "✅ Digest cleared"
            else
                local digest_file="${NFTBAN_LOGIN_DIGEST_FILE:-${NFTBAN_DATA_DIR}/login_digest.json}"
                echo "[]" > "$digest_file"
                echo "✅ Digest cleared"
            fi
            ;;
        *)
            echo "ERROR: Unknown action: $action" >&2
            echo "Usage: nftban login digest <status|send|clear>" >&2
            return 1
            ;;
    esac
}

nftban_login_cmd_config() {
    # Show login module configuration
    local json_mode="${1:-false}"
    local config_file="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf"
    local config_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local active_file="$config_file"
        [[ -f "$config_local" ]] && active_file="$config_local"

        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg config_file "$config_file" \
                --arg config_local "$config_local" \
                --arg active_file "$active_file" \
                --arg local_exists "$([[ -f "$config_local" ]] && echo "true" || echo "false")" \
                --arg enabled "${NFTBAN_LOGIN_ALERT_ENABLED:-false}" \
                --arg email "${NFTBAN_MAIL_RECIPIENT:-}" \
                --arg format "${NFTBAN_LOGIN_ALERT_FORMAT:-text}" \
                --arg mode "${NFTBAN_LOGIN_ALERT_MODE:-realtime}" \
                --arg geoip "${NFTBAN_LOGIN_ALERT_GEOIP:-false}" \
                --arg ssh "${NFTBAN_LOGIN_ALERT_SSH:-false}" \
                --arg threshold "${NFTBAN_LOGIN_FAILED_THRESHOLD:-5}" \
                '{
                    config_file: $config_file,
                    config_local: $config_local,
                    active_file: $active_file,
                    local_exists: ($local_exists == "true"),
                    settings: {
                        enabled: ($enabled == "true"),
                        email: $email,
                        format: $format,
                        mode: $mode,
                        geoip: ($geoip == "true"),
                        ssh: ($ssh == "true"),
                        threshold: ($threshold | tonumber)
                    }
                }')
        else
            data="{\"config_file\":\"$config_file\",\"enabled\":${NFTBAN_LOGIN_ALERT_ENABLED:-false}}"
        fi
        json_output "true" "$data"
        return 0
    fi

    # Human-readable output
    echo "Login Alert Configuration"
    echo "========================="
    echo ""
    echo "  Config File:    $config_file"
    echo "  Override File:  $config_local"
    if [[ -f "$config_local" ]]; then
        echo "  Status:         [Override Active]"
    else
        echo "  Status:         [Using defaults]"
    fi
    echo ""
    echo "Current Settings:"
    echo "  Enabled:        ${NFTBAN_LOGIN_ALERT_ENABLED:-false}"
    echo "  Email:          ${NFTBAN_MAIL_RECIPIENT:-(not set)}"
    echo "  Format:         ${NFTBAN_LOGIN_ALERT_FORMAT:-text}"
    echo "  Mode:           ${NFTBAN_LOGIN_ALERT_MODE:-realtime}"
    echo "  GeoIP:          ${NFTBAN_LOGIN_ALERT_GEOIP:-false}"
    echo ""
    echo "Monitoring:"
    echo "  SSH:            ${NFTBAN_LOGIN_ALERT_SSH:-false}"
    echo "  SU:             ${NFTBAN_LOGIN_ALERT_SU:-false}"
    echo "  SUDO:           ${NFTBAN_LOGIN_ALERT_SUDO:-false}"
    echo "  Console:        ${NFTBAN_LOGIN_ALERT_CONSOLE:-false}"
    echo ""
    echo "Email alert threshold (legacy shell monitor 'nftban login run' only; nftband does not use it):"
    echo "  ${NFTBAN_LOGIN_FAILED_THRESHOLD:-10} attempts in ${NFTBAN_LOGIN_FAILED_WINDOW:-300}s"
    echo "  The ban rule nftband applies: nftban login status (Ban rule)"
    echo ""
    echo "To override settings, create/edit: $config_local"
}

nftban_login_cmd_help() {
    # Show help
    nftban_banner "login"
    echo ""

    cat <<EOF
NFTBan LoginMon — authentication monitoring and email alerts

USAGE:
    nftban login <command> [options]

COMMANDS:
    status [--json]     Show daemon status, input sources nftband reads and configured ban rule
    stats [--json]      Show login statistics (for Prometheus/metrics)
    enable              Switch login monitoring on (nftband's LoginMon)
    disable             Switch login monitoring off
    enable|disable all  The same, with the alert settings of ssh, su and sudo
    enable|disable ssh|su|sudo|console
                        Change only one saved alert setting, not the monitoring
                        (legacy shell monitor — not started by any service)
    restart             Restart login monitoring service
    logs [N]            Show last N lines of logs (default: 50)
    test                Send a test alert email
                        (legacy shell monitor — not started by any service)
    run                 DEPRECATED (v1.241): run the legacy shell login monitor in
                        the foreground; no unit, timer or cron job starts it;
                        ALERT ONLY: it reports and never bans.
                        The only reader of LOGIN_MODE.
                        (legacy shell monitor — not started by any service)
                        nftband's LoginMon does the detection and bans.
    alert-mode [MODE]   Show email delivery mode or set realtime, digest or both
                        (legacy shell monitor — not started by any service)
    mode [MODE]         Old name of alert-mode (email delivery only).
                        (legacy shell monitor — not started by any service)
                        For LoginMon detection and bans, see: nftban login status
    digest [ACTION]     Manage daily digest (status|send|clear)
                        (legacy shell monitor — not started by any service)
    config [--json]     Show login monitoring configuration
    install [TARGET]    Install/provision login monitoring
    help                Show this help message

NOTE: Login health is part of 'nftban health check' (read-only); repairs: 'nftban health fix <target>'

MONITORED SERVICES (auto-detected):
    System:
      • SSH (sshd)        - Failed/successful logins
      • SU                - Switch user attempts
      • SUDO              - Privilege escalation

    Email:
      • Postfix           - SMTP authentication failures
      • Exim              - SMTP authentication failures
      • Dovecot           - IMAP/POP3 login failures

    Web/CMS:
      • WordPress         - wp-login failed credentials = LoginMon (auth_failure).
                            xmlrpc.php / wp-login POST-volume floods (incl. HTTP 200) =
                            BotScan endpoint-flood detector (requires BotScan enabled).
                            BotGuard handles HTTP burst/concurrency (L3/L4) only — it does
                            NOT detect low-and-slow L7 floods.
      • Roundcube         - ALERT ONLY (v1.241): webmail login failures are monitored, reported and counted, but never ban (the address in the Roundcube logs can be influenced by the client and cannot be trusted for enforcement). Read: errors.log (Roundcube writes it by default) and userlogins.log (only with log_logins on)

    FTP:
      • Pure-FTPd         - FTP login failures
      • vsftpd            - FTP login failures
      • ProFTPD           - FTP login failures

    Panel:
      • DirectAdmin, cPanel, Plesk - Control panel login failures
        Other panels: NFTBan manages their ports, it does not read their logins

BAN THRESHOLDS:
    The loginmon module in nftband bans by SCORE, not by a per-service
    attempt count. Each detected failure adds a fixed number of points to
    the source IP; the score decays over time. Settings are read from
    /etc/nftban/conf.d/login/scorer.conf (override in scorer.conf.local):
      THRESHOLD_TEMP_BAN=70       # score for a temporary ban
      THRESHOLD_ESCALATE=100      # score for escalated bans (by ban count:
                                  #   2nd ban 4h, 3rd 12h, later 24h)
      THRESHOLD_PERMANENT=150     # score for a permanent ban
      TEMP_BAN_DURATION=15m       # length of the temporary ban
      SCORE_DECAY_INTERVAL=5m     # parsed but NOT applied: decay runs every 5m
      SCORE_DECAY_AMOUNT=5        # points removed per decay step
      IP_RETENTION_DURATION=24h   # how long an idle IP is remembered
    Example: a failed wp-login.php POST adds 12 points, so 6 failures
    before decay (72 points) reach THRESHOLD_TEMP_BAN.
    SSH: each log line counts, so one attempt counts more than once. One wrong
    password in a connection gives 30 points, three in one connection 50, and
    one with an unknown user 50 when the client closes the connection itself.
    The first SSH ban can come at the second connection. Whitelist
    your own address first: nftban whitelist add --static <address>
    Only login attempts count: lost-password, reset and register requests
    to wp-login.php do not. A confirmed successful login (WordPress, SSH,
    DirectAdmin, Roundcube, Dovecot) clears that IP's score, at most once
    per TEMP_BAN_DURATION; it never lifts an existing ban.
    The per-signal *_SCORE keys in scorer.conf are parsed but not applied;
    the detectors use fixed scores (see the comments in scorer.conf).

    The LOGIN_SERVICE_*_FAIL_THRESHOLD / _FAIL_WINDOW / _BAN_* keys in
    /etc/nftban/conf.d/login/services.conf are NOT read by nftband. Some
    are read only by the legacy shell monitor ('nftban login run', run in
    the foreground; its systemd service was retired in v1.23.0).
    LOGIN_ACTION_MODE in /etc/nftban/conf.d/login/main.conf decides what
    nftband does with a failure (applied as of v1.241): alert reports and never
    bans; ban and both ban. An invalid value means alert only.
    'nftban login run' never bans, whatever LOGIN_ACTION_MODE says.
    LOGIN_BAN_COMMAND and LOGIN_BAN_REASON_PREFIX are not applied (v1.241).
    LOGIN_MODE is deprecated (v1.241): nftband reads the same authentication
    sources for every value (SSH from the systemd journal, plus the log files
    it discovers) and does not consume Suricata EVE alerts. An existing
    LOGIN_MODE line still loads; only 'nftban login run' reads it.
    Login status lists the input sources nftband reports; UNKNOWN means
    nftband did not answer.

TARGETS:
    ssh                 SSH login monitoring
    su                  SU command monitoring
    sudo                SUDO command monitoring
    console             Console/TTY login monitoring
    service             Systemd service (default)
    all                 All monitoring types

EXAMPLES:
    # Quick setup (one command - enables all monitoring)
    nftban login enable

    # Which sources are monitored, and what score triggers a ban?
    nftban login status

    # Enable all monitoring types
    nftban login enable all

    # Disable login monitoring
    nftban login disable

    # Check email delivery mode
    nftban login alert-mode

    # Send test alert
    nftban login test

    # View recent logs
    nftban login logs 100

CONFIGURATION:
    /etc/nftban/conf.d/login_alert.conf

    Key settings:
    - NFTBAN_LOGIN_ALERT_ENABLED: Enable/disable alerts
    - NFTBAN_LOGIN_ALERT_EMAIL: Destination email address
    - NFTBAN_LOGIN_ALERT_GEOIP: Include GeoIP information
    - NFTBAN_LOGIN_ALERT_FORMAT: html or text

    Ban scoring (nftband loginmon): /etc/nftban/conf.d/login/scorer.conf

DAEMON (loginmon module):
    Service: nftband.service (built-in loginmon module)
    Status:  systemctl status nftband
    Logs:    journalctl -u nftband -f

For more information: https://github.com/itcmsgr/nftban/wiki/CLI-Commands-Reference
EOF
}

# =============================================================================

# MAIN ENTRY POINT
# =============================================================================


nftban_cmd_login() {
    # Main login CLI handler
    local subcommand="${1:-status}"
    shift || true

    # v1.83 F3 fix: scan for --json and build clean args array.
    # --json is consumed by the dispatcher and must not leak to
    # downstream functions that don't understand it.
    local json_mode=false
    local -a clean_args=()
    for arg in "$@"; do
        if [[ "$arg" == "--json" ]]; then
            json_mode=true
        else
            clean_args+=("$arg")
        fi
    done

    # Load output module (for help banner)
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
    fi

    case "$subcommand" in
        status)
            _nftban_login_cmd_status_json "$json_mode"
            ;;
        stats)
            _nftban_login_cmd_stats_json "$json_mode"
            ;;
        config)
            nftban_login_cmd_config "$json_mode"
            ;;
        install)
            nftban_login_cmd_install "${clean_args[@]}"
            ;;
        enable)
            nftban_login_cmd_enable "${clean_args[@]}"
            ;;
        disable)
            nftban_login_cmd_disable "${clean_args[@]}"
            ;;
        restart)
            nftban_login_cmd_restart "${clean_args[@]}"
            ;;
        health-fix)
            echo "NOTE: Login health checks are now part of the main autoheal system."
            echo ""
            echo "Use: nftban health check (read-only) — repairs: nftban health fix <target>"
            echo ""
            ;;
        logs)
            nftban_login_cmd_logs "${clean_args[@]}"
            ;;
        test)
            nftban_login_cmd_test "${clean_args[@]}"
            ;;
        run)
            nftban_login_cmd_run "${clean_args[@]}"
            ;;
        alert-mode|mode)
            nftban_login_cmd_mode "${clean_args[@]}"
            ;;
        digest)
            nftban_login_cmd_digest "${clean_args[@]}"
            ;;
        help|--help|-h)
            nftban_login_cmd_help
            ;;
        *)
            nftban_banner
            echo "ERROR: Unknown command: $subcommand" >&2
            echo "Run 'nftban login help' for usage information" >&2
            return 1
            ;;
    esac
}

# =============================================================================

# EXPORTS
# =============================================================================


export -f nftban_cmd_login
export -f nftban_login_cmd_status
export -f _nftban_login_cmd_status_json
export -f nftban_login_cmd_stats
export -f _nftban_login_cmd_stats_json
export -f _loginmon_ipc_call
export -f _loginmon_extract_extra
export -f nftban_login_cmd_config
export -f nftban_login_cmd_install
export -f nftban_login_cmd_enable
export -f nftban_login_cmd_disable
export -f _nftban_login_set_config
export -f nftban_login_cmd_restart
export -f nftban_login_cmd_logs
export -f nftban_login_cmd_test
export -f nftban_login_cmd_run
export -f nftban_login_cmd_mode
export -f nftban_login_cmd_digest
export -f nftban_login_cmd_help
