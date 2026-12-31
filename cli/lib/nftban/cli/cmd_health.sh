#!/usr/bin/env bash
# =============================================================================
# NFTBan - Health Check CLI Handler (Loader)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI interface for system health checks and diagnostics
#
# meta:name="cmd_health"
# meta:type="cli"
# meta:header="Health Check CLI Handler"
# meta:version="1.43.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="CLI commands for health checks including registry validation"
# meta:created_date="2025-11-05"
# meta:updated_date="2026-01-13"
#
# meta:inventory.files=""
# meta:inventory.binaries="python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="conditional"
#
# =============================================================================
# MODULE LOADER
# =============================================================================
# Health CLI functions are split into separate files for maintainability:
#
# cmd_health_core.sh       - check, summary, json, report, fix
# cmd_health_components.sh - services, modules, binaries, permissions, geoip, pro, install, registries
# cmd_health_analysis.sh   - conflicts, config, rbl, posture
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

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

# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_HEALTH_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_HEALTH_LOADED=1

# =============================================================================
# MODULE LOADER
# =============================================================================

# Get the directory where this script is located
_cmd_health_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_cmd_health_modules=(
    "cmd_health_core.sh"
    "cmd_health_components.sh"
    "cmd_health_analysis.sh"
)

for _module in "${_cmd_health_modules[@]}"; do
    _module_path="${_cmd_health_dir}/${_module}"
    if [[ -f "$_module_path" ]]; then
        # shellcheck source=/dev/null
        source "$_module_path" || {
            echo "ERROR: Failed to load health module: $_module" >&2
            return 1
        }
    else
        echo "ERROR: Health module not found: $_module_path" >&2
        return 1
    fi
done

# Cleanup temporary variables
unset _cmd_health_modules _module _module_path _cmd_health_dir

# =============================================================================
# MAIN CLI HANDLER
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_health="conflicts fhs install verify"

nftban_cmd_health() {
    # Main health command handler
    # Args: subcommand [options]

    # V129 PR-C D4: if the first argument is a global flag (not a subcommand),
    # default subcommand to "check" and leave the flag in $@ so the args loop
    # below can parse it. Without this, `nftban health --verbose` mis-sets
    # subcommand="--verbose" and the case below emits "Unknown health command".
    local subcommand
    case "${1:-}" in
        --verbose|-v|--json)
            subcommand="check"
            ;;
        *)
            subcommand="${1:-check}"
            shift || true
            ;;
    esac

    # v1.83 F2 fix: scan for --json AFTER shift, so subcommand position
    # is excluded. Then build a clean args array without --json so it
    # is never leaked to downstream functions (F1 fix).
    #
    # V127 UX-1 item 1.2: also parse --verbose / -v. INFO-severity findings
    # are filtered from default `nftban health` output (alarm-reduction;
    # makes the command usable as a fleet-wide signal). Operators who want
    # INFO details pass --verbose. Like --json, the flag is stripped from
    # clean_args so it never leaks to downstream subcommand handlers.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.2)
    local json_mode=false
    local verbose_mode=false
    local -a clean_args=()
    for arg in "$@"; do
        if [[ "$arg" == "--json" ]]; then
            json_mode=true
        elif [[ "$arg" == "--verbose" || "$arg" == "-v" ]]; then
            verbose_mode=true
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
        # =================================================================
        # v1.83: TRUTH PATH (default) — Go validator backed, read-only
        # =================================================================
        check|""|truth|axes)
            # v1.83: Default is Go-backed protection truth (4-axis table).
            # This is the primary operator health surface — fast, read-only,
            # deterministic. No side effects, no environment scanning.
            #
            # SF-1 (v1.100.2): the truth path returns 2 on a released/no-tables
            # host (validator exits 2, function returns 2 after rendering a
            # DOWN table). The `|| return $?` idiom keeps that exit code as
            # the dispatcher's exit while suppressing the ERR trap that would
            # otherwise print "ERROR: Script failed" on top of the table.
            #
            # v1.238 (owner 2026-11-25): `check` stays read-only. --cache-status writes the
            # verdict for the banner (nftban-health.service passes it; before v1.238 this
            # path wrote nothing). --auto-heal never repaired here and is still ignored:
            # repair is an explicit opt-in (`nftban health fix`, `health diagnostics --auto-heal`).
            local _hc_cache=0 _hc_arg _hc_rc=0
            for _hc_arg in "${clean_args[@]+"${clean_args[@]}"}"; do
                [[ "$_hc_arg" == "--cache-status" ]] && _hc_cache=1
            done
            nftban_health_cmd_truth "$json_mode" "$verbose_mode" || _hc_rc=$?
            if (( _hc_cache )); then
                # v1.241 UX-12: a clean validator verdict beside a BotScan that needs attention is
                # recorded as WARNING, so 'nftban status' does not show health as protected.
                local _hc_rec="$_hc_rc"
                if [[ "$_hc_rc" == 0 ]] && (( ${_NFTBAN_HEALTH_MODULE_ATTENTION:-0} >= 1 )); then _hc_rec=1; fi
                # v1.242: the same for a finding of the validator. 'health' said "Action needed: WARN"
                # and status "Modules: DEGRADED" while the recorded result said PROTECTED. A module
                # state that nobody could read is recorded as UNKNOWN. The exit code is unchanged.
                case "$_hc_rc:${_NFTBAN_HEALTH_FINDING_LEVEL:-none}" in
                    0:unknown) _hc_rec=unknown ;;
                    0:warn)    _hc_rec=1 ;;
                esac
                nftban_health_write_status_cache "$_hc_rec"
            fi
            return "$_hc_rc"
            ;;

        # =================================================================
        # v1.83: DIAGNOSTICS PATH — shell environment checks
        # =================================================================
        diagnostics|detailed)
            # v1.84: Extended environment/UX diagnostic checks.
            # These are NOT protection truth — they check packaging,
            # permissions, integrations, and optional features.
            # --auto-heal: trigger fixes for detected issues (requires elevated privileges)
            # --quiet: minimal output (for cron/timer use)
            if [[ "$json_mode" == "true" ]]; then
                nftban_health_cmd_json "${clean_args[@]}"
            else
                nftban_health_cmd_check "${clean_args[@]}"
            fi
            ;;
        --auto-heal)
            # Shorthand: nftban health --auto-heal → diagnostics --auto-heal
            nftban_health_cmd_check "--auto-heal" "${clean_args[@]}"
            ;;
        --quiet)
            # Shorthand: nftban health --quiet → diagnostics --quiet
            nftban_health_cmd_check "--quiet" "${clean_args[@]}"
            ;;

        # =================================================================
        # FIX PATH — side effects (auto-heal)
        # =================================================================
        fix|enforce|--fix)
            nftban_health_cmd_fix "${clean_args[@]}"
            ;;

        # =================================================================
        # MONITORING INTEGRATIONS
        # =================================================================
        --brief|brief)
            nftban_health_cmd_brief "${clean_args[@]}"
            ;;
        --nagios|nagios)
            nftban_health_cmd_nagios "${clean_args[@]}"
            ;;
        summary)
            nftban_health_cmd_summary "${clean_args[@]}"
            ;;
        json|--json)
            # v1.84: "nftban health json" outputs Go validator truth JSON.
            # For diagnostics JSON, use: nftban health diagnostics --json
            # SF-1 (v1.100.2): see check/truth/axes branch above.
            # V127 UX-1 item 1.2: JSON mode is unaffected by the verbose filter
            # — JSON consumers get the full findings array regardless of severity.
            nftban_health_cmd_truth "true" "true" || return $?
            ;;

        # =================================================================
        # DIAGNOSTIC SUBCOMMANDS (environment checks, not truth)
        # =================================================================
        binaries)
            nftban_health_cmd_binaries "${clean_args[@]}"
            ;;
        geoip)
            nftban_health_cmd_geoip "${clean_args[@]}"
            ;;
        pro)
            nftban_health_cmd_pro "${clean_args[@]}"
            ;;
        registries|registry)
            nftban_health_cmd_registries "${clean_args[@]}"
            ;;
        install|verify)
            nftban_health_cmd_install "${clean_args[@]}"
            ;;
        conflicts)
            nftban_health_cmd_conflicts "${clean_args[@]}"
            ;;
        config)
            nftban_health_cmd_config "${clean_args[@]}"
            ;;
        resources)
            # v1.222.1 Lane 3: READ-ONLY resource diagnostics. Delegates to the
            # canonical Go renderer (nftban-core resources) — the shell performs NO
            # RAM/tier/memory-policy calculation. Shows detected hardware, the
            # calculated health-service policy, effective systemd limits, runtime
            # peak/headroom, and the protection verdict. --json flows through.
            local _hr_core
            _hr_core="$(cmd_get_core_binary)"
            if [[ ! -x "$_hr_core" ]]; then
                echo "nftban health resources: core binary not found ($_hr_core)" >&2
                return 1
            fi
            local _hr_args=("${clean_args[@]}")
            if [[ "$json_mode" == "true" ]]; then
                _hr_args+=(--json)
            fi
            "$_hr_core" resources "${_hr_args[@]}"
            return $?
            ;;
        rbl)
            nftban_health_cmd_rbl "${clean_args[@]}"
            ;;
        botscan)
            nftban_health_cmd_botscan "${clean_args[@]}"
            ;;
        botguard)
            nftban_health_cmd_botguard "${clean_args[@]}"
            ;;
        fhs)
            if [[ -f "${NFTBAN_LIB_DIR}/cli/cmd_fhs.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/cli/cmd_fhs.sh"
                nftban_cmd_fhs "${clean_args[@]}"
            else
                echo "ERROR: cmd_fhs.sh not found" >&2
                return 1
            fi
            ;;
        posture|security)
            nftban_health_cmd_posture "${clean_args[@]}"
            ;;

        # =================================================================
        # REMOVED / REDIRECTED
        # =================================================================
        report)
            echo "REMOVED: 'nftban health report' was removed in v1.39.0" >&2
            echo "Use: nftban health json" >&2
            return 1
            ;;
        services)
            echo "REMOVED: 'nftban health services' was removed in v1.39.0" >&2
            echo "Use: nftban services" >&2
            return 1
            ;;
        modules)
            echo "REMOVED: 'nftban health modules' was removed in v1.39.0" >&2
            echo "Use: nftban module list" >&2
            return 1
            ;;
        permissions)
            echo "REMOVED: 'nftban health permissions' was removed in v1.39.0" >&2
            echo "Use: nftban fhs" >&2
            return 1
            ;;

        help|-h|--help)
            nftban_health_cmd_help
            ;;
        *)
            echo "ERROR: Unknown health command: $subcommand" >&2
            echo "Run 'nftban health help' for usage information" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# HELP
# =============================================================================

nftban_health_cmd_help() {
    # Show help text

    nftban_banner "health"
    echo ""

    cat << 'EOF'
nftban health - Protection truth and system diagnostics

USAGE:
    nftban health [command] [options]

PROTECTION TRUTH (default):
    (no args), check, truth [--json] [--cache-status]
                            Show protection state from Go validator (default)
                            Four separate answers: firewall protection, monitoring coverage,
                            configuration integrity, verification freshness (--json: dimensions)
                            Four-axis truth table: config, structural, runtime, effective
                            Read-only: never repairs anything
                            --json: output frozen schema JSON
                            --cache-status: also store the verdict for the banner
                            (--auto-heal is accepted for compatibility and ignored here;
                            to repair, use 'health fix' or 'health diagnostics --auto-heal')

DIAGNOSTICS:
    diagnostics [--auto-heal] [--quiet]
                            Run extended environment checks (shell-based)
                            Checks packaging, permissions, integrations, optional features
                            --auto-heal: Automatically fix detected issues (requires elevated privileges)
                            --quiet: Minimal output (for cron/timer use)

    fix, enforce [target]   Auto-fix common issues (requires elevated privileges)
                            Targets: permissions, directories, services, config, polkit,
                            nftables, whitelist, daemon, displaced, all
                            displaced: restore blacklist entries / archive .rpmsave, .rpmorig, .dpkg-old copies
                            --dry-run: with 'displaced' only: report, change nothing.
                            Any other target with --dry-run is refused (exit 1, no changes)
                            Exit 1 when a repair step did not finish; the last lines name it

    binaries                Check required binaries
    geoip                   Check GeoIP system status
    pro                     Check NFTBan Pro subscription status
    registries              Check registry files validity
    install, verify         Verify installation completeness
    conflicts [--fix]       Detect conflicting firewalls; NFTBan never changes another firewall
                            and never fail2ban. --fix: removes empty left-over nftables
                            tables, only when no other firewall is active
    config [--verbose]      Show module and config status
    resources [--json]      Show detected hardware and effective NFTBan resource limits
                            Compares calculated health-service policy with effective
                            systemd limits, runtime peak, headroom, and protection state
                            Read-only; does not regenerate or change resource settings
    posture, security       Check security posture (low noise)
    botguard                Check BotGuard module status
    rbl                     Check RBL (DNS blocklist) health
    fhs                     Check FHS compliance (delegates to 'nftban fhs')

MONITORING:
    summary                 One-line health summary
    brief                   One-line output for CI/fleet
    nagios                  Nagios/monitoring plugin format
    json                    Full JSON health output

    help                    Show this help message

EXAMPLES:
    # Full system health check
    nftban health check
    nftban health              # Same as 'check'

    # Quick summary for scripts
    nftban health summary      # Output: "Health: WARNING (2 warnings)"

    # JSON for dashboards
    nftban health json | jq .

    # Check specific component
    nftban health geoip
    nftban health binaries
    nftban health botguard     # HTTP Bot Guard health
    nftban health pro          # Pro subscription status

    # Extended diagnostics, then repair what they find (explicit opt-in)
    nftban health diagnostics --auto-heal

    # What the periodic nftban-health.service runs (read-only + banner cache)
    nftban health check --cache-status

    # Manual fix (traditional approach)
    nftban health fix all

    # Or use 'enforce' (alias for 'fix')
    nftban health enforce all

    # Verify installation completeness
    nftban health install
    nftban health install --verbose  # Include optional components

    # Check config and module status
    nftban health config             # Show enabled modules + config status
    nftban health config --verbose   # Include config file paths

    # Security posture (low noise check)
    nftban health posture            # SSH, sudo, systemd, MAC (AppArmor/SELinux), time sync
    # Posture is advisory (never changes exit code). Compact summary also shows in
    # 'nftban status'. Posture output is text-only; --json is accepted but the
    # posture subcommand does not serialize posture fields as JSON
    # (see docs/security/MAC_PROFILES_SELINUX_APPARMOR.md §12).

HEALTH STATUS CODES:
    ✅ OK       - All checks passed
    ⚠️  WARNING - Non-critical issues found
    ❌ ERROR    - Critical issues found

EXIT CODES (check / default call):
    0  protected, idle or converging
    1  degraded, or NFTBan may not write firewall rules (new bans are not applied)
    2  down (or the truth could not be collected)

EXIT CODES (fix):
    0  no repair step reported a failure (a harmless difference left as it is prints a warning)
    1  refused, or at least one repair step did not finish (named in the last lines)

AUTO-FIX CAPABILITIES:
    - Create missing directories
    - Fix file ownership (nftban:nftban)
    - Fix file permissions (755, 750, 644, 640)
    - Restart failed services
    - Fix executable permissions

NOTES:
    - Read-only commands: root or a member of the nftban group
    - 'fix' needs a root shell for a full repair; another account can fix only the files it owns
    - Run 'check' after 'fix' to verify repairs
    - 'check' and the default call never change anything; only 'fix'/'enforce',
      'diagnostics --auto-heal' and 'conflicts --fix' change state
EOF
}

# =============================================================================
# EXPORTS
# =============================================================================

# Export main handler
# =============================================================================
# v1.82: Four-axis health truth table (M81-4 implementation)
# =============================================================================
# Reads the Go validator's frozen schema output and renders a per-module
# health table using vocabulary-approved terms only. CLI is presentation
# layer only — it MUST NOT compute health states independently.
# =============================================================================

# v1.241 (GAP-HEALTH-DOES-NOT-REPORT-BLACKLISTD-UNSAFE-PERMS): the ban-persistence writers
# (internal/persistence, through internal/safety) REFUSE a blacklist.d/whitelist.d/geoban.d whose
# mode or owner is not the spec's; the ban then lands in the kernel but not on disk. Until now only
# `nftban fhs check` showed it. This reuses the EXISTING fhs check (nftban_report_fhs.sh:
# nftban_fhs_define_directories + nftban_fhs_check_directory); no new check logic. Read-only:
# health never repairs (owner rule B); the operator runs the printed fix command.
# Runs in a subshell: the fhs library sets -Eeuo pipefail and umask 027 when sourced.
# Output: one "FAIL ..." block per bad directory. Return: 1 when any directory fails, else 0.
_nftban_health_ban_persistence_dirs() {
    local _fhs_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_report_fhs.sh"
    [[ -r "$_fhs_lib" ]] || return 0
    (
        # shellcheck source=/dev/null
        source "$_fhs_lib" >/dev/null 2>&1 || exit 0
        set +eu
        nftban_fhs_define_directories >/dev/null 2>&1 || exit 0
        _rc=0
        _cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
        for _d in "$_cfg/blacklist.d" "$_cfg/whitelist.d" "$_cfg/geoban.d"; do
            [[ -n "${NFTBAN_FHS_DIRECTORIES[$_d]:-}" ]] || continue
            nftban_fhs_check_directory "$_d" >/dev/null 2>&1
            _st="${NFTBAN_FHS_STATUS[$_d]:-}"
            # MISSING is not a refusal: the writer creates the directory with the spec mode.
            case "$_st" in OK|MISSING|"") continue ;; esac
            IFS='|' read -r _ep _eo _eg _ <<< "${NFTBAN_FHS_DIRECTORIES[$_d]}"
            IFS='|' read -r _ap _ao _ag <<< "${NFTBAN_FHS_ACTUAL[$_d]:-}"
            echo "    [FAIL] ${_d}: ${_st#ERROR:} (is ${_ap:-?} ${_ao:-?}:${_ag:-?}, expected ${_ep} ${_eo}:${_eg})"
            echo "           bans are enforced but NOT saved to disk (the writer refuses this directory)"
            _rc=1
        done
        if (( _rc )); then
            echo "           FIX: nftban permissions enforce   (details: nftban fhs check)"
        fi
        exit "$_rc"
    )
}

# v1.242 HEALTH-FORWARD-CHECKS: the four forward checks of core/nftban_health_checks_security.sh as
# findings (a JSON array), so that plain health shows what `nftban health diagnostics` shows. In a
# subshell: their result arrays stay out of this command. A check without a result is UNKNOWN.
_nftban_health_forward_findings() {
    (
        declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
        declare -a NFTBAN_HEALTH_WARNINGS=()
        : "${HEALTH_OK:=0}" "${HEALTH_WARNING:=1}" "${HEALTH_UNKNOWN:=6}"
        declare -F nftban_health_check_forward_egress >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_security.sh" >/dev/null 2>&1 || true
        _c="" _w="" _code=""
        for _c in forward_egress forward_route_subnet forward_wan_internal forward_hostzone_whitelist; do
            "nftban_health_check_$_c" >/dev/null 2>&1 || true
            case "${NFTBAN_HEALTH_RESULTS[$_c]:-}" in
                "$HEALTH_OK"|"$HEALTH_WARNING") ;;
                *) _w="${NFTBAN_HEALTH_ISSUES[$_c]:-UNKNOWN: the check $_c gave no result. Check: nftban firewall forward status}"
                   NFTBAN_HEALTH_WARNINGS+=("FWD-CHECK-UNKNOWN: $_w") ;;
            esac
        done
        for _w in "${NFTBAN_HEALTH_WARNINGS[@]}"; do
            _code="${_w%%: *}"
            jq -cn --arg c "$_code" --arg m "${_w#*: }" '{code: $c, severity: "warn", component: "forward", message: $m}'
        done
    ) | jq -cs . 2>/dev/null || printf '[]'
}

# v1.243: the four dimensions, from the one function that nftban status uses (cli/cmd_status.sh). Arg: the
# validator document. In a subshell: nothing of cmd_status.sh stays in this command. No output = not known.
_nftban_health_dimensions() (
    set +eE; trap - ERR
    declare -F _status_dimensions_from_validator >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_status.sh" >/dev/null 2>&1 || exit 1
    set +eE; trap - ERR
    ! declare -F nftban_progress_start >/dev/null 2>&1 || nftban_progress_start "coverage and settings checks" || true
    d=$(_status_dimensions_from_validator "$1") || d=""
    ! declare -F nftban_progress_end >/dev/null 2>&1 || nftban_progress_end
    if [[ "${2:-}" == text ]]; then _status_dimensions_text "$d"
    elif [[ -n "$d" ]]; then printf '%s\n' "$d"
    else exit 1; fi
)

nftban_health_cmd_truth() {
    # V127 UX-1 item 1.2: 2nd arg is verbose_mode (default false). When false (default),
    # INFO-severity findings are filtered from the rendered text output to avoid the
    # "Findings (1): [INFO] VAL-LOGINMON-001" alarming-but-useless display on healthy
    # idle hosts. JSON mode ignores the filter — JSON consumers get all findings.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.2)
    local json_mode="${1:-false}"
    local verbose_mode="${2:-false}"
    local validator_bin="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"

    if [[ ! -x "$validator_bin" ]]; then
        # v1.83: Warn and fall back to diagnostics if Go binary missing.
        # Target: remove fallback in v1.84.
        echo "WARNING: Go validator not found at $validator_bin — falling back to diagnostics (deprecated, removal in v1.84)" >&2
        if [[ "$json_mode" == "true" ]]; then
            nftban_health_cmd_json
        else
            nftban_health_cmd_check
        fi
        return
    fi

    # R-2 (issue #470): capture validator exit code without triggering the
    # ERR trap under `set -Eeuo pipefail`. A bare `output=$(...)` assignment
    # propagates the command's non-zero exit to the trap, which kills the
    # health CLI at the exact moment an operator needs it.
    #
    # BASH GOTCHA: `if ! var=$(cmd); then rc=$?; fi` captures $?=0 because
    # the assignment's own exit code is 0 (assignment succeeded), not cmd's.
    # The `cmd || rc=$?` idiom below correctly captures cmd's exit code
    # without firing the ERR trap (|| suppresses trap on left operand).
    local output=""
    local validator_rc=0
    local validator_err_file
    validator_err_file="$(nftban_mktemp)"
    output="$("$validator_bin" --json 2>"$validator_err_file")" || validator_rc=$?
    # v1.242 HEALTH-NO-ROOT-READINESS: an account that may not read the kernel gets "unknown". Then
    # the same route as `nftban status`: an operator (nftban group) gets the validate unit's result.
    if [[ $EUID -ne 0 && "$(jq -r '.status // empty' <<<"$output" 2>/dev/null)" == "unknown" ]]; then
        declare -F nftban_validator_json_routed >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_service_control.sh" >/dev/null 2>&1 || true
        if declare -F nftban_validator_json_routed >/dev/null 2>&1; then
            local _r_out="" _r_rc=0
            _r_out="$(nftban_validator_json_routed 2>/dev/null)" || _r_rc=$?
            if jq -e '.status' >/dev/null 2>&1 <<<"$_r_out"; then output="$_r_out"; validator_rc=$_r_rc; fi
        fi
    fi
    local validator_err=""
    [[ -s "$validator_err_file" ]] && validator_err="$(cat "$validator_err_file")"
    rm -f "$validator_err_file"

    # v1.235 (BUG-HEALTH-TREATS-VALIDATOR-DEGRADED-VERDICT-AS-TRUTH-FAILED): the
    # validator's exit code is a VERDICT for 0/1/2 (internal/validator/cli.go
    # ExitCode: 0 protected/idle/converging, 1 degraded, 2 down) and an execution
    # error only for 3 (cmd/nftban-validate/main.go). Any non-zero rc used to land
    # here: a DEGRADED host was reported "Overall: DOWN / Truth: FAILED" and its
    # report, with the findings, was discarded (measured lab3 v1.234.0, ddos mode
    # auto -> VAL-CONS-002). Only an execution error, or no valid JSON document,
    # is a failed truth collection.
    local _validator_doc_ok=0
    [[ -n "$output" ]] && jq -e . >/dev/null 2>&1 <<<"$output" && _validator_doc_ok=1
    if (( validator_rc >= 3 || _validator_doc_ok == 0 )); then
        local summary_err="${validator_err:0:500}" _dims=""
        if [[ "$json_mode" == "true" ]]; then
            _dims=$(_nftban_health_dimensions "") || _dims=""
            jq -n --argjson dims "${_dims:-null}" \
                --arg bin "$validator_bin" \
                --argjson rc "$validator_rc" \
                --arg err "$summary_err" \
                '{
                    schema_version: "1.85.0",
                    status: "down",
                    truth: "failed",
                    validator: { binary: $bin, exit_code: $rc, stderr: $err },
                    dimensions: $dims
                }'
        else
            echo ""
            echo "NFTBan Health — result of this check"
            echo "═══════════════════════════════════════════════════════════════"
            echo ""
            printf "  %-14s %s\n" "Overall:" "DOWN"
            printf "  %-14s %s\n" "Truth:" "FAILED (validator exit $validator_rc)"
            printf "  %-14s %s\n" "Validator:" "$validator_bin"
            if [[ -n "$summary_err" ]]; then
                echo ""
                echo "  Validator stderr:"
                # bounded, indented excerpt
                printf '%s\n' "$summary_err" | sed 's/^/    /'
            fi
            echo ""
            _nftban_health_dimensions "" text || true
        fi
        return 2
    fi

    # v1.83: Schema version guard
    local _schema_version
    _schema_version=$(echo "$output" | jq -r '.schema_version // empty' 2>/dev/null)
    local _expected_schema="1.84.0"
    if [[ -n "$_schema_version" && "$_schema_version" != "$_expected_schema" ]]; then
        echo "WARNING: validator schema $_schema_version does not match expected $_expected_schema" >&2
    fi

    local _validator_doc="$output"   # for the four dimensions: without what the next lines add

    # v1.242: the forward checks join the validator findings (text and JSON; the verdict and the exit
    # code stay the validator's; the block below is the one exception).
    local _fwd_f _fwd_o
    _fwd_f=$(_nftban_health_forward_findings) || _fwd_f="[]"
    if [[ -n "$_fwd_f" && "$_fwd_f" != "[]" ]]; then
        _fwd_o=$(jq --argjson f "$_fwd_f" '.findings = ((.findings // []) + $f)' <<<"$output" 2>/dev/null) && output="$_fwd_o"
    fi

    # v1.242 (QA3-083): the validator does not ask whether NFTBan may write. When it may not (for example after
    # a refused update), the loaded rules stay and every new ban is refused: DEGRADED and exit 1, never 0 and
    # never 2 for this reason. "Not known" (a record that this account cannot read) changes nothing.
    local _nb_reason=""
    if jq -e '.status | IN("protected","idle","converging","degraded")' >/dev/null 2>&1 <<<"$output" \
       && declare -F nftban_no_new_bans_reason >/dev/null 2>&1 && _nb_reason=$(nftban_no_new_bans_reason); then
        _fwd_o=$(jq --arg m "the loaded rules are kept, NEW BANS ARE NOT APPLIED: NFTBan has no firewall authority ($_nb_reason). Next: $(nftban_authority_way_out "$_nb_reason")" \
            '.status = "degraded" | .findings = ([{code: "FW-NO-AUTHORITY", severity: "error", component: "authority", message: $m}] + (.findings // []))' \
            <<<"$output" 2>/dev/null) && output="$_fwd_o"
        (( validator_rc != 0 )) || validator_rc=1
    fi

    # Read by the caller for the recorded health result (--cache-status): unknown | warn | none.
    _NFTBAN_HEALTH_FINDING_LEVEL=$(echo "$output" | jq -r '[.findings[]? | select(.severity == "warn")] as $w
        | if any($w[]; .code == "VAL-LOGINMON-003" or .code == "VAL-BOTGUARD-002" or .code == "VAL-PORTSCAN-003" or .code == "FWD-CHECK-UNKNOWN") then "unknown"
          elif ($w | length) > 0 then "warn" else "none" end' 2>/dev/null) || _NFTBAN_HEALTH_FINDING_LEVEL="none"

    if [[ "$json_mode" == "true" ]]; then
        # JSON mode: pass through the frozen schema directly.
        # v1.84 (v1.190.0): include the counters-contract surface — counters_phase is
        # ALWAYS present (the anti-false-zero gate); counters/nft are added only when
        # present so the contract-phase "absent ≠ zero" rule is preserved. Without this
        # the view would advertise schema_version 1.84.0 while hiding its new fields.
        # v1.239.1 O1 (v1.239.0 RC R1): `findings` was not projected, so `health json` showed
        # status "degraded" with no reason (e.g. VAL-FEEDS-001, empty feed sets). Additive key;
        # the validator always emits it (an array, possibly empty).
        # v1.243: "dimensions" is new, so this document is 1.85.0; the validator document stays 1.84.0.
        local _json_rc=0 _dims=""
        _dims=$(_nftban_health_dimensions "$_validator_doc") || _dims=""
        echo "$output" | jq '{schema_version, status, service_state, modules, consistency, counters_phase, findings}
            + ({counters, nft} | with_entries(select(.value != null))) + {dimensions: $dims}
            | if .schema_version == "1.84.0" then .schema_version = "1.85.0" else . end' --argjson dims "${_dims:-null}" 2>/dev/null || _json_rc=$?
        (( _json_rc != 0 )) && return "$_json_rc"
        # The verdict is the exit code (0/1/2), as on the text path below.
        return "$validator_rc"
    fi

    # Text mode: render four-axis table
    # Used by the coverage lines and by the table below: resolved once.
    [[ "$output" != *'"observing"'* ]] || _NFTBAN_PORTSCAN_WORDS="$(nftban_module_words portscan observing)" || _NFTBAN_PORTSCAN_WORDS=""
    local status
    status=$(echo "$output" | jq -r '.status' 2>/dev/null)
    local nftband_state
    nftband_state=$(echo "$output" | jq -r '.service_state.nftband' 2>/dev/null)
    local consistency
    consistency=$(echo "$output" | jq -r '.consistency.kernel_vs_validator' 2>/dev/null)
    # v1.240 (CLI audit 2026-12-06): the validator stops before the daemon check when it
    # cannot read the kernel ruleset, so service_state.nftband is empty and the Daemon line
    # was blank. Say it was not measured and why (the first critical finding).
    if [[ -z "$nftband_state" || "$nftband_state" == "null" ]]; then
        local _dm_cause
        _dm_cause=$(echo "$output" | jq -r '[.findings[]? | select(.severity == "critical") | .message][0] // empty' 2>/dev/null) || _dm_cause=""
        nftband_state="unavailable — not checked: ${_dm_cause:-the validator did not report the daemon state}"
    fi
    # Without root a refused read is not a fault of the host: the finding is shown as UNKNOWN.
    if [[ "$status" == "unknown" && $EUID -ne 0 ]]; then
        output=$(jq '(.findings[]? | select(.code == "VAL-SYSTEM-001") | .severity) = "unknown"' <<<"$output" 2>/dev/null) || true
    fi

    echo ""
    echo "NFTBan Health — result of this check"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    # v1.242: switched off by the administrator (validator finding VAL-INACTIVE-001), not broken.
    local _off=0 _overall
    _overall="$(echo "$status" | tr '[:lower:]' '[:upper:]')"
    if [[ "$output" == *'"VAL-INACTIVE-001"'* ]]; then
        _off=1
        _overall="NOT ACTIVE — ${NFTBAN_OFF_TEXT:-NFTBan is switched off}"
    fi
    printf "  %-14s %s\n" "Overall:" "$_overall"
    printf "  %-14s %s\n" "Daemon:" "$nftband_state"
    printf "  %-14s %s\n" "Consistency:" "$consistency"
    if nftban_fw_guide_load && [[ -n "$(nftban_fw_conflict_names 2>/dev/null)" ]]; then
        printf "  %-14s %s\n" "Conflict:" "$(nftban_fw_conflict_summary 2>/dev/null)"
    fi
    printf '\n%s\n' "$(_nftban_health_dimensions "$_validator_doc" text)"

    # v1.198.2 PR-B (BUG-HEALTH-VERDICT-IGNORES-FW-TRANSITION-CRITICAL): compute
    # firewall-transition health ONCE here, BEFORE the readiness verdict, so an
    # unresolved CRITICAL/ERROR transition alarm flags operator readiness (no
    # green/clean headline beside a CRITICAL transition line). Reused by the
    # "Firewall Transition" detail block below (single probe).
    local _fth_code=0 _fth_reason=""
    local _fth_helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_transition_health.sh"
    if [[ -r "$_fth_helper" ]]; then
        # shellcheck source=/dev/null
        source "$_fth_helper" 2>/dev/null || true
        if declare -f fth_eval_health >/dev/null 2>&1; then
            local _fth_res; _fth_res=$(fth_eval_health 2>/dev/null || echo "0|")
            _fth_code="${_fth_res%%|*}"; _fth_reason="${_fth_res#*|}"
            [[ "$_fth_code" =~ ^[0-9]+$ ]] || _fth_code=0
        fi
    fi

    # v1.198 R1b-2 / v1.198.2 PR-B: top-level operator-readiness verdict
    # (Operational / Upgrade readiness / Action needed + IDLE explanation),
    # computed shell-side from the validator JSON + rc, now FW-transition-aware
    # (4th arg = fth severity code). Shell-only; daemon byte-identical; --json
    # path unaffected (returned above).
    # v1.218.1: evaluate the central-comms component (A2b shell check) so it surfaces as a
    # NAMED component in this live four-axis output AND folds into the readiness verdict
    # (5th arg, raise-only). The validator JSON does not carry comms; this is shell-side.
    local _comms_code=0 _comms_line="" _comms_reason=""
    if ! declare -F _health_eval_communication_component >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" ]] && \
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" 2>/dev/null || true
    fi
    if declare -F _health_eval_communication_component >/dev/null 2>&1; then
        _health_eval_communication_component _comms_code _comms_line _comms_reason
    fi
    # v1.230.0 P0-D1/D3/D4 (RELEASE BLOCKER): argument 2 used to be the empty
    # string — this command NEVER told the readiness verdict anything about the
    # install transaction, so a host whose last upgrade did not commit still read
    # "Upgrade readiness: PASS / Action needed: NONE". Pass the CLASS TOKEN from
    # the single shared authority (a positive assertion on COMMITTED), so an
    # unreadable state file reaches INDETERMINATE and any non-COMMITTED literal —
    # including one no build recognises yet — reaches FAIL.
    local _istate_file="${NFTBAN_STATE_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/state}/install_state"
    # Fail-closed default: if the classifier is somehow absent (it lives in the
    # same core/nftban_output.sh that defines the renderer called below, so this
    # is unreachable on any load path that gets here), the outcome is UNKNOWN —
    # which is INDETERMINATE, never PASS.
    local _istate_class="INDETERMINATE"
    if declare -F nftban_install_state_classify >/dev/null 2>&1; then
        _istate_class=$(nftban_install_state_classify "$_istate_file")
    fi
    # v1.241 (GAP-HEALTH-DOES-NOT-REPORT-BLACKLISTD-UNSAFE-PERMS): a ban-persistence directory that
    # the writer refuses is a FAIL: readiness gets rc 2 (forces FAIL), the exit code is at least 1.
    local _bp_out="" _bp_fail=0 _ready_rc="$validator_rc"
    _bp_out=$(_nftban_health_ban_persistence_dirs) || _bp_fail=1
    if (( _bp_fail )); then
        [[ "$_ready_rc" =~ ^[0-9]+$ ]] && (( _ready_rc < 2 )) && _ready_rc=2
        [[ "$validator_rc" =~ ^[0-9]+$ ]] && (( validator_rc < 1 )) && validator_rc=1
        # v1.242: a switched-off NFTBan has rc 2 anyway; 3 keeps this fault visible there.
        (( _off == 0 )) || _ready_rc=3
    fi
    # v1.241 UX-12: BotScan is not in the validator JSON, so its verdict never reached the
    # readiness lines: a host with BotScan DEGRADED_INPUT_BLIND printed "Action needed: NONE"
    # above the BotScan block that said COVERAGE DEGRADED. Reuse the shell BotScan check and fold
    # its code into the readiness verdict raise-only (6th arg), like comms. It runs in a subshell
    # so its result arrays stay out of this command, and prints "<code>|<the check's issue text>"
    # (the text feeds the Findings line below). A failed evaluation is not clean (1).
    local _mod_code=0 _mod_out="" _mod_issue=""
    if declare -F nftban_health_check_botscan >/dev/null 2>&1; then
        _mod_out=$(
            # shellcheck disable=SC2034  # written by nftban_health_check_botscan below
            declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
            : "${HEALTH_OK:=0}" "${HEALTH_WARNING:=1}"
            _bs_rc=0
            nftban_health_check_botscan >/dev/null 2>&1 || _bs_rc=$?
            printf '%s|%s' "$_bs_rc" "${NFTBAN_HEALTH_ISSUES[botscan]:-}"
        ) || _mod_out="1|"
        _mod_code="${_mod_out%%|*}"; _mod_issue="${_mod_out#*|}"
        [[ "$_mod_code" =~ ^[0-9]+$ ]] || _mod_code=1
        # HEALTH_UNKNOWN: no web server, or the first scan is pending. The BotScan block says it.
        [[ "$_mod_code" == 6 ]] && _mod_code=0
        _mod_issue="${_mod_issue//$'\n'/ }"
    fi
    # Read by the caller for the recorded health result (--cache-status); the exit code is unchanged.
    _NFTBAN_HEALTH_MODULE_ATTENTION="$_mod_code"
    nftban_render_operator_readiness "$output" "$_istate_class" "$_ready_rc" "$_fth_code" "$_comms_code" \
        "$_mod_code" "BotScan (HTTP Exploit Scanner)" "nftban botscan status"
    if [[ -n "$_bp_out" ]]; then
        echo ""
        echo "  Ban persistence directories (FAIL):"
        printf '%s\n' "$_bp_out"
    fi

    # v1.230.0 P0-D4: when the transaction is not committed, the verdict lines
    # above are followed by the state, when it was recorded, ENFORCEMENT truth
    # stated separately from TRANSACTION truth, the cause, the exact recovery
    # command, and the reboot warning. Silent on a committed transaction.
    if declare -F nftban_render_install_transaction_truth >/dev/null 2>&1; then
        nftban_render_install_transaction_truth "$_istate_file" \
            "the four-axis table above is the enforcement truth for this host — it is NOT evidence that the last install/upgrade completed" || true
    fi

    echo ""
    echo "  Module       Config     Structure  Runtime    Now"
    echo "  ───────────  ─────────  ─────────  ─────────  ─────────"

    # Render each standard module
    for mod in botguard ddos portscan loginmon; do
        local config structural runtime effective
        config=$(echo "$output" | jq -r ".modules.${mod}.config // \"-\"" 2>/dev/null)
        structural=$(echo "$output" | jq -r ".modules.${mod}.structural // \"-\"" 2>/dev/null)
        runtime=$(echo "$output" | jq -r ".modules.${mod}.runtime // \"-\"" 2>/dev/null)
        effective=$(echo "$output" | jq -r ".modules.${mod}.effective // \"-\"" 2>/dev/null)

        # Fix null rendering
        [[ "$config" == "null" ]] && config="-"
        [[ "$structural" == "null" ]] && structural="-"
        [[ "$runtime" == "null" ]] && runtime="-"
        [[ "$effective" == "null" ]] && effective="-"

        printf "  %-11s  %-9s  %-9s  %-9s  %s\n" "$mod" "$config" "$structural" "$runtime" "$(nftban_module_words "$mod" "$effective")"
    done

    # v1.219.0 — HTTP Exploit Scanner (BotScan) health block. Shell-side, CHEAP-READ ONLY
    # (config + timer + spool stat + runstate.json). NEVER scans access-log content — see the
    # log-read-at-init blow-up history (v1.187.1 cycle-timeout, v1.209.3 spool-OOM). BotScan can
    # ban via blacklist_manual_* independently of BotGuard, so it is surfaced as first-class here.
    # The Go four-axis module (frozen ModulesJSON) is deferred to v1.220+; handoff-error truth via botscan_consumer_status.json (PR-B).
    _nftban_health_render_botscan

    # Render blacklist (composite)
    echo ""
    echo "  Blacklist    State      Entries"
    echo "  ───────────  ─────────  ───────"
    for sub in manual feeds geoban; do
        local state entries
        state=$(echo "$output" | jq -r ".modules.blacklist.${sub}.state // \"-\"" 2>/dev/null)
        # v1.235 (BUG-STATS-COUNTERS-MIXED-BASES): an ABSENT entries field is NOT
        # zero. The validator never counts feeds/geoban per source — both load into
        # the shared blacklist_ipv4/_ipv6 interval set (internal/validator/
        # module_health.go, "Feeds share blacklist_ipv4 with geoban") — and the
        # field is `omitempty`, so `// 0` rendered "feeds loaded 0" next to a
        # stats page reporting 1,396 feed entries. Only manual idle is a true 0.
        entries=$(echo "$output" | jq -r ".modules.blacklist.${sub}.entries // \"\"" 2>/dev/null) || entries=""
        [[ "$state" == "null" ]] && state="-"
        [[ "$entries" == "null" ]] && entries=""
        if [[ -z "$entries" ]]; then
            case "$sub" in
                manual) [[ "$state" == "idle" ]] && entries="0" || entries="n/a" ;;
                *)      entries="n/a (shared blacklist set; not counted per source — see nftban stats)" ;;
            esac
        fi
        # v1.238 part B3 (owner 2026-11-21): the validator's feeds "loaded"/"stale" come from
        # snapshot FILE AGE (any enabled feed newer than 7 days), which proves a snapshot is
        # available, not that it is loaded in the kernel. Wording only: the JSON state and the
        # verdict are unchanged; the per-feed state is `nftban feeds status`.
        if [[ "$sub" == "feeds" ]]; then
            case "$state" in
                loaded) state="available"; entries="a recent snapshot is on disk (< 7 days); kernel loading not checked here (nftban feeds status)" ;;
                stale)  entries="no enabled feed has a snapshot newer than 7 days (nftban feeds status)" ;;
                # v1.241: the master switch is off (the feed authority's "master") or no feed is selected
                disabled) entries="feeds disabled: master switch off or no feed selected (nftban feeds status)" ;;
                # v1.240: the daemon's last full-sync record for the feed sets
                refused) entries="last sync refused: over the feed limit (total 500,000 or the resource-profile cap); previous IPv4+IPv6 lists still active (nftban feeds status)" ;;
                partial) entries="last sync did not apply the feed sets in full; previous lists still active (nftban feeds status)" ;;
            esac
        fi
        # v1.240 (BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES): the geoban state comes
        # from the country files in geoban.d and the daemon's full-sync record, not from the
        # GeoIP lookup database (that one has its own finding, VAL-GEOBAN-001).
        if [[ "$sub" == "geoban" ]]; then
            case "$state" in
                disabled) entries="switched off, no country is blocked (nftban geoban enable)" ;;
                idle)     entries="no country selected (geoban.d has no 50-ban-<CC>.conf)" ;;
                primed)   entries="country data on disk; no full sync recorded since it changed (VAL-GEOBAN-003)" ;;
                loaded)   entries="country data applied by the last full sync (daemon record)" ;;
                degraded) entries="country data not usable or not readable (VAL-GEOBAN-002)" ;;
            esac
        fi
        # Without the tables there is nothing to read.
        if [[ "$_off" == 1 && "$state" != disabled && "$state" != idle ]]; then
            state="off"; entries="not loaded (NFTBan is switched off)"
        fi
        printf "  %-11s  %-9s  %s\n" "$sub" "$state" "$entries"
    done

    # Render findings via the shared helper (v1.198 R1b-1). Behavior is
    # unchanged from the inline V127 UX-1 item 1.2 block: default hides INFO
    # (footer with hidden count + "--verbose to show"), --verbose shows all,
    # zero-visible prints "Findings: none". Extracted to
    # core/nftban_output.sh::nftban_render_findings so the classification is
    # single-sourced and the R1b-2 operator-readiness summary can reuse it.
    # (JSON mode returns above — this is the text path only.)
    #
    # v1.241 UX-12 (owner rule: never "Findings: none" while an actionable fault exists): the
    # validator findings do not contain BotScan. When its severity is >= 1 it is added as one
    # finding line, same name and detail command as the readiness pointer.
    if (( _mod_code >= 1 )); then
        local _fr _fr_line _fr_n
        local _mod_finding="    [WARN] MODULE-BOTSCAN: BotScan (HTTP Exploit Scanner) needs attention: ${_mod_issue:-state could not be evaluated} (details: nftban botscan status)"
        _fr=$(nftban_render_findings "$output" "$verbose_mode")
        while IFS= read -r _fr_line; do
            if [[ "$_fr_line" == "  Findings: none"* ]]; then
                echo "  Findings (1):"
                echo "$_mod_finding"
                if [[ "$_fr_line" == *"INFO finding(s) hidden"* ]]; then echo "    (${_fr_line#*\(}"; fi
            elif [[ "$_fr_line" =~ ^\ \ Findings\ \(([0-9]+)\):$ ]]; then
                _fr_n="${BASH_REMATCH[1]}"
                echo "  Findings ($((_fr_n + 1))):"
                echo "$_mod_finding"
            else
                printf '%s\n' "$_fr_line"
            fi
        done <<< "$_fr"
    else
        nftban_render_findings "$output" "$verbose_mode"
    fi

    # v1.218.1: named Communication component line (shell A2b check; not in the validator
    # JSON four-axis). CLEAN/WARN/ERROR/UNKNOWN + COMMUNICATION_* reason; no secrets/recipient.
    if [[ -n "$_comms_line" ]]; then
        echo ""
        echo "  Communication (central-comms)"
        echo "  ─────────────────────────────────────────"
        printf '%s\n' "$_comms_line"
    fi

    # v1.192.1 PR-B: harm-keyed firewall transition health detail (text mode
    # only; JSON returned above). v1.198.2: reuse the single fth eval computed
    # above the readiness verdict (no second live probe). Prints ONLY when
    # anomalous (code>=2) — a healthy transition emits nothing.
    if [[ "$_fth_code" =~ ^[0-9]+$ ]] && (( _fth_code >= 2 )); then
        local _fth_sev; if (( _fth_code >= 3 )); then _fth_sev="CRITICAL"; else _fth_sev="WARN"; fi
        echo ""
        echo "  Firewall Transition ($_fth_sev):"
        echo "    [$_fth_sev] FW-TRANSITION-HEALTH: ${_fth_reason}"
    fi

    # v1.235 (row 486 contract D8): the lifecycle facts, after the protection truth.
    if [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh"
        nftban_lifecycle_collect && nftban_lifecycle_render
    fi
    # v1.239 (BUG-ETC-TMPFILES-NFTBAN-CONF-MASKS-PACKAGED-FHS-SPEC): an /etc/tmpfiles.d/nftban.conf
    # that replaces the packaged directory rules. Read-only here (auto-heal acts); prints only for
    # a verified obsolete NFTBan copy or a concrete conflict. The verdict (exit code) is unchanged.
    if [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/tmpfiles_override.sh" ]]; then
        local _tmpf_out=""
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/tmpfiles_override.sh" \
            && _tmpf_out=$(nftban_tmpfiles_override_check report) || true
        if [[ -n "$_tmpf_out" ]]; then
            echo ""
            echo "  Packaged directory rules (tmpfiles.d)"
            echo "  ─────────────────────────────────────────"
            printf '%s\n' "$_tmpf_out"
        fi
    fi
    echo ""
    # v1.235: return the validator verdict (0/1/2). SF-1's contract (2 after a
    # DOWN table) is kept; a DEGRADED table now returns 1 instead of the old
    # "truth failed" 2. Callers use `|| return $?`, so no ERR banner.
    return "$validator_rc"
}

export -f _nftban_health_ban_persistence_dirs
export -f _nftban_health_forward_findings
export -f _nftban_health_dimensions
export -f nftban_health_cmd_truth
export -f nftban_cmd_health

# Export subcommand functions (loaded from modules)
export -f nftban_health_cmd_check
export -f nftban_health_cmd_brief
export -f nftban_health_cmd_summary
export -f nftban_health_cmd_json
export -f nftban_health_cmd_fix
export -f nftban_health_cmd_binaries
export -f nftban_health_cmd_geoip
export -f nftban_health_cmd_pro
export -f nftban_health_cmd_registries
export -f nftban_health_cmd_rbl
export -f nftban_health_cmd_botguard
export -f nftban_health_cmd_posture
export -f nftban_health_cmd_conflicts
export -f nftban_health_cmd_config
export -f nftban_health_cmd_install
export -f nftban_health_cmd_help
