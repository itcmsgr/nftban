#!/usr/bin/env bash
# =============================================================================
# NFTBan - Health Check CLI Command - Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Core health check commands: check, summary, json, report, fix
#
# meta:name="cmd_health_core"
# meta:type="cli"
# meta:header="Health Check Core Module"
# meta:version="1.48.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Core health check commands: check, summary, json, report, fix"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="conditional"
#
# Loaded by: cmd_health.sh (inherits strict mode)
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_CMD_HEALTH_CORE_LOADED:-}" ]] && return 0
_CMD_HEALTH_CORE_LOADED="true"

# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_put_line nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

# =============================================================================
# COMMAND: check
# =============================================================================

# Banner health cache, read by cmd_status.sh and the banner:
# ${NFTBAN_CACHE_DIR}/health/health_status.cache. Arg: verdict 0=OK, 1=WARNING, 2=ERROR,
# anything else=UNKNOWN. Used by `health diagnostics --cache-status` and, since v1.238, by
# `health check --cache-status` (the nftban-health.service call, which before wrote nothing).
nftban_health_write_status_cache() {
    local result="${1:-}"
    local cache_dir="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/health"
    local _hc_val
    case "$result" in
        0) _hc_val="PROTECTED" ;;
        1) _hc_val="WARNING" ;;
        2) _hc_val="ERROR" ;;
        *) _hc_val="UNKNOWN" ;;
    esac
    nftban_make_dir "$cache_dir" || true
    nftban_put_line "${cache_dir}/health_status.cache" "$_hc_val" 022 || true
}

nftban_health_cmd_check() {
    # Run comprehensive health check
    # Args: [--auto-heal] [--quiet] [--cache-status] [--strict]

    local auto_heal=0
    local quiet=0
    local cache_status=0
    local strict_mode=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto-heal)
                auto_heal=1
                shift
                ;;
            --quiet)
                quiet=1
                shift
                ;;
            --cache-status)
                # Write health status to cache for banner health indicator
                cache_status=1
                shift
                ;;
            --strict)
                # v1.39.0: Treat warnings as failures (for CI pipelines)
                strict_mode=1
                shift
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                echo "Usage: nftban health diagnostics [--auto-heal] [--quiet] [--cache-status] [--strict]" >&2
                return 1
                ;;
        esac
    done

    # Load health module if not already loaded
    if ! declare -f nftban_health_check_all >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || {
            echo "ERROR: Failed to load health check module" >&2
            return 1
        }
    fi

    # v1.235 (owner 2026-10-10): auto-heal starts units and rebuilds the firewall; it never
    # grants itself authority. Without it the check still runs, read-only. Fail closed.
    if [[ $auto_heal -eq 1 || "${NFTBAN_HEALTH_AUTO_HEAL:-false}" == "true" ]]; then
        local _hc_auth="DENIED check-unavailable lib/service_control.sh"
        if ! declare -F nftban_firewall_authority >/dev/null 2>&1; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
        fi
        if declare -F nftban_firewall_authority >/dev/null 2>&1; then
            _hc_auth="$(nftban_firewall_authority)" || true
        fi
        if [[ "$_hc_auth" != GRANTED* ]]; then
            auto_heal=0
            NFTBAN_HEALTH_AUTO_HEAL=false   # the services check also honours this switch
            echo "Auto-heal: DISABLED for this run — NFTBan has no firewall authority on this host (${_hc_auth#DENIED })" >&2
        fi
    fi

    if [[ $quiet -eq 0 ]]; then
        # Show unified banner with health indicator
        if type -t nftban_banner >/dev/null 2>&1; then
            nftban_banner "health"
        fi
        echo "Running NFTBan system health check..."
        [[ $auto_heal -eq 1 ]] && echo "Auto-heal: ENABLED"
        echo ""
    fi

    # Run all checks (capture result immediately to avoid strict mode issues)
    local result=0
    nftban_health_check_all "$auto_heal" || result=$?

    # v1.24.1: Use exported scalar counts from check_all() (ground truth)
    # check_all() now derives counts from NFTBAN_HEALTH_RESULTS[] associative
    # array and exports them as scalars. This avoids the bash +x test bug with
    # associative arrays and the divergence between ERRORS[]/WARNINGS[] arrays
    # and RESULTS[] values.
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    local warning_count="${NFTBAN_HEALTH_WARNING_COUNT:-0}"

    # Diagnostics exit codes: 0=OK, 1=WARNING(strict), 2=ERROR
    # v1.37.1: Warnings about OPTIONAL features (metrics, etc.)
    # must NOT cause non-zero exit. Only real errors (broken firewall,
    # missing binaries, failed checks) should fail.
    # v1.39.0: --strict mode makes warnings return exit 1 (for CI pipelines)
    if [[ $error_count -gt 0 ]]; then
        result=2
    elif [[ $strict_mode -eq 1 && $warning_count -gt 0 ]]; then
        result=1
    else
        result=0
    fi

    # Write health status to cache file (for banner display)
    if [[ $cache_status -eq 1 ]]; then
        # v1.242: clean, but a protection in use was not checked: UNKNOWN, not PROTECTED.
        if [[ $result -eq 0 && ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -gt 0 ]]; then
            nftban_health_write_status_cache unknown
        else
            # (nftban_health_cache_write never existed; the direct write was always the path taken.)
            nftban_health_write_status_cache "$result"
        fi
    fi

    # Render results (unless quiet)
    if [[ $quiet -eq 0 ]]; then
        nftban_health_render_terminal
    else
        # In quiet mode, only show summary if there are issues
        if [[ $result -gt 0 ]]; then
            nftban_health_render_summary
        fi
    fi

    return $result
}

# =============================================================================
# COMMAND: brief (v1.24.0)
# =============================================================================

nftban_health_cmd_brief() {
    # v1.24.0: One-line diagnostics output for CI/fleet/monitoring
    # Output: OK | 26 checks passed | 4 info
    # Returns: 0=OK (including warnings), 1=warning(strict), 2=errors
    # v1.39.0: Supports --strict flag (warnings → exit 1)

    local strict_mode=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --strict) strict_mode=1; shift ;;
            *) shift ;;
        esac
    done

    # Load health module if not already loaded
    if ! declare -f nftban_health_check_all >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || {
            echo "ERROR: Failed to load health check module" >&2
            return 1
        }
    fi

    # Run all checks silently
    nftban_health_check_all >/dev/null 2>&1 || true

    # v1.24.1: Use exported scalar counts (reliable across all bash scoping)
    # NFTBAN_HEALTH_RESULTS+x test is broken for associative arrays declared
    # via dynamic sourcing (bash quirk). Use exported scalars from check_all().
    local total_checks="${NFTBAN_HEALTH_TOTAL_CHECKS:-0}"
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    local warning_count="${NFTBAN_HEALTH_WARNING_COUNT:-0}"
    # v1.242: a check without a result has not passed.
    local unknown_count="${NFTBAN_HEALTH_UNKNOWN_COUNT:-0}" _unk=""
    local not_checked="${NFTBAN_HEALTH_NOTCHECKED_NAMES:-}"
    local ok_count=$((total_checks - error_count - warning_count - unknown_count))
    [[ $ok_count -lt 0 ]] && ok_count=0
    [[ $unknown_count -gt 0 ]] && _unk=", ${unknown_count} without a result"

    # v1.242: a protection in use that was not checked: the word is UNKNOWN; exit codes unchanged.
    [[ -z "$not_checked" ]] || _unk=", not checked: ${not_checked// /, }"

    local info_count=$((warning_count + error_count)) _nb=""
    # v1.242 (QA3-083): a host that refuses every new ban is not OK.
    if [[ $error_count -eq 0 ]] && _nb=$(nftban_no_new_bans_reason); then
        echo "WARNING | ${ok_count} checks passed | ${warning_count} warnings${_unk} | NEW BANS ARE NOT APPLIED (${_nb}), see nftban status"
        return 1
    elif [[ $error_count -gt 0 ]]; then
        echo "ERROR | ${ok_count} checks passed | ${error_count} errors, ${warning_count} warnings${_unk}"
        return 2
    elif [[ $warning_count -gt 0 ]]; then
        # v1.235 (BUG-HEALTH-BRIEF-NAMES-METRICS-INACTIVE-FROM-A-RETIRED-UNIT): the
        # reason used to be "metrics-inactive" whenever
        # nftban-prometheus-exporter.timer was not active. That unit is no longer
        # shipped (replaced by nftban-unified-exporter.timer), so EVERY brief with
        # warnings blamed metrics, whatever had actually warned (measured: lab3,
        # 4 warnings from auditor ACLs / CLI errors / limiter capacity reported as
        # "metrics-inactive"). The reason is now the names of the checks that
        # warned, as recorded by nftban_health_check_all.
        local reasons="${NFTBAN_HEALTH_WARNING_NAMES:-}"
        reasons="${reasons// /, }"
        [[ -n "$reasons" ]] || reasons="unnamed"
        if [[ -n "$not_checked" ]]; then echo "UNKNOWN | ${ok_count} checks passed | ${info_count} info (${reasons})${_unk}"
        else echo "OK | ${ok_count} checks passed | ${info_count} info (${reasons})${_unk}"; fi
        # v1.39.0: --strict makes warnings fail
        [[ $strict_mode -eq 1 ]] && return 1
        return 0
    else
        if [[ -n "$not_checked" ]]; then echo "UNKNOWN | ${ok_count} checks passed | 0 info${_unk}"
        else echo "OK | ${ok_count} checks passed | 0 info${_unk}"; fi
        return 0
    fi
}

# =============================================================================
# COMMAND: summary
# =============================================================================

nftban_health_cmd_summary() {
    # Run health check and show one-line summary
    # Args: none

    # Load health module if not already loaded
    if ! declare -f nftban_health_check_all >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || {
            echo "ERROR: Failed to load health check module" >&2
            return 1
        }
    fi

    # Run all checks (capture result)
    local result=0
    nftban_health_check_all >/dev/null 2>&1 || result=$?

    # v1.242 (QA3-083): a host that refuses every new ban is not OK.
    local _nb=""
    if [[ ${NFTBAN_HEALTH_ERROR_COUNT:-0} -eq 0 ]] && _nb=$(nftban_no_new_bans_reason); then
        echo "Health: WARNING (NEW BANS ARE NOT APPLIED: ${_nb}; ${NFTBAN_HEALTH_WARNING_COUNT:-0} warnings), see nftban status"
        return 1
    fi

    # v1.37.1: render_summary now returns 0=OK/WARNING, 2=ERROR
    nftban_health_render_summary
    return $?
}

# =============================================================================
# COMMAND: json
# =============================================================================

nftban_health_cmd_json() {
    # Run health check and output JSON
    # Args: none

    # Load health module if not already loaded
    if ! declare -f nftban_health_check_all >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || {
            echo "ERROR: Failed to load health check module" >&2
            return 1
        }
    fi

    # Run all checks (capture result)
    local result=0
    nftban_health_check_all >/dev/null 2>&1 || result=$?

    # Render JSON (uses exported scalar counts for summary)
    nftban_health_render_json

    # v1.37.1: Warnings exit 0 (optional features are not errors)
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    if [[ $error_count -gt 0 ]]; then
        return 2
    fi
    return 0
}

# v1.83 DEAD-1: nftban_health_cmd_report() removed — unreachable since v1.39.0.
# The CLI dispatcher in cmd_health.sh returns an error for "nftban health report"
# with a message directing users to "nftban health json".

# =============================================================================
# COMMAND: fix
# =============================================================================

# v1.240 (P12-E01, owner 2026-12-06): repair displaced package-manager config through the
# shared check (lib/displaced_config.sh, also run by the package scriptlets and the maintenance
# autoheal): missing blacklist entries are re-banned through `nftban ban` (refusals logged, never
# forced), other displaced copies are archived to /var/lib/nftban/backups/displaced, displaced
# whitelist entries are only reported (needs review). --dry-run reports without changing anything.
nftban_health_fix_displaced() {
    local lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/displaced_config.sh" out rc=0 mode=heal
    if ! declare -F nftban_displaced_config_check >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "$lib" 2>/dev/null || { echo "  ⚠ $lib not found"; return 1; }
    fi
    [[ "${NFTBAN_FIX_DRY_RUN:-0}" == "1" ]] && mode=report
    out=$(nftban_displaced_config_check "$mode") || rc=$?
    if [[ -z "$out" ]]; then
        echo "  ✓ No displaced package-manager config files"
    else
        printf '  %s\n' "${out//$'\n'/$'\n'  }"
    fi
    return "$rc"
}

# v1.241: one repair step of health fix. Counts it and keeps the name of a step that reports it
# did not finish; returns its rc, so the caller decides whether to continue.
# rc 0 = done or nothing to do; 3 = something harmless was left as it is (a warning); other = failed.
_nftban_hf_step() {  # label command [args]
    local label="$1" rc=0; shift
    _HF_STEPS=$((_HF_STEPS + 1))
    "$@" || rc=$?
    case $rc in
        0) ;;
        3) _HF_WARNED+=("$label"); rc=0 ;;
        *) _HF_NOT_DONE+=("$label") ;;
    esac
    return "$rc"
}

# v1.241 (owner 2026-12-22): the administrator's choice decides. Login monitoring that is switched off
# stays off; switched on and running is left alone; switched on and stopped is repaired; a state that
# cannot be read changes nothing. It used to run 'nftban login enable' on every health fix.
_nftban_hf_login_monitor() {
    local out="" want="" state=""
    out=$( { source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_login.sh" && _nftban_login_effective_enabled; } >/dev/null 2>&1 \
           && printf '%s|%s' "${_NFTBAN_LOGIN_EFFECTIVE_VAL,,}" "$(_nftban_loginmon_module_state 2>/dev/null)" ) || out=""
    want="${out%%|*}"; state="${out#*|}"
    case "$want" in
        false|no|0|off) echo "  Login monitor: switched off in the configuration, left off"; return 0 ;;
        true|yes|1|on) ;;
        *) echo "  Login monitor: the configured state could not be read, nothing changed"; return 3 ;;
    esac
    case "$state" in
        active) echo "  Login monitor: running" ;;
        disabled|not_running)
            echo "  Login monitor: switched on, but not running. Starting it..."
            nftban login enable || return 1 ;;
        *) echo "  Login monitor: nftband did not report its state, nothing changed"; return 3 ;;
    esac
}

nftban_health_cmd_fix() {
    # Auto-fix common issues
    # Returns: 0 = every step finished, 1 = at least one step did not (named on the last lines)
    # Args: $1 = what to fix (optional: permissions|directories|services|all)
    # Flags: --dry-run (displaced only), --skip-downloads, --yes

    local what="${1:-all}"
    local dry_run=0
    local skip_downloads=0
    local auto_yes=0

    # v1.43.0 P3-27: Parse flags
    local args=()
    for arg in "$@"; do
        case "$arg" in
            --dry-run) dry_run=1 ;;
            --skip-downloads) skip_downloads=1 ;;
            --yes|-y) auto_yes=1 ;;
            -*)
                # v1.241: an unknown option was ignored, so a mistyped --dry-run repaired for real.
                echo "ERROR: Unknown option for 'health fix': $arg" >&2
                echo "No changes were made. Valid targets: permissions, directories, services, config, polkit, nftables, whitelist, daemon, displaced, all" >&2
                return 1
                ;;
            *) args+=("$arg") ;;
        esac
    done
    [[ ${#args[@]} -gt 0 ]] && what="${args[0]}"

    # v1.241: only 'displaced' has a dry run. Every other target ignored the flag and repaired for
    # real after printing "no changes will be made". The whole request is checked here, before any
    # module is loaded, and a dry run never reaches the repair code below.
    if [[ $dry_run -eq 1 ]]; then
        if [[ ${#args[@]} -ne 1 || "$what" != "displaced" ]]; then
            [[ ${#args[@]} -gt 0 ]] || args=(all)
            echo "ERROR: Dry-run is not supported for target '${args[*]}'." >&2
            echo "No changes were made." >&2
            echo "Supported dry-run target: displaced" >&2
            echo "Valid targets without a dry run: permissions, directories, services, config, polkit, nftables, whitelist, daemon, all" >&2
            return 1
        fi
        echo "NFTBan Health Fix"
        echo "================="
        echo ""
        echo "MODE: DRY-RUN (no changes will be made)"
        echo ""
        echo "=== DISPLACED PACKAGE-MANAGER CONFIG ==="
        # rc 1 = findings to report, or the check could not be loaded (told apart below)
        NFTBAN_FIX_DRY_RUN=1 nftban_health_fix_displaced || true
        declare -F nftban_displaced_config_check >/dev/null 2>&1 || return 1
        echo ""
        echo "Dry run finished. No changes were made."
        return 0
    fi

    # Export flags for sub-functions
    export NFTBAN_FIX_DRY_RUN="$dry_run"
    export NFTBAN_FIX_SKIP_DOWNLOADS="$skip_downloads"
    export NFTBAN_FIX_AUTO_YES="$auto_yes"

    # Load health module
    if ! declare -f nftban_health_fix_permissions >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || {
            echo "ERROR: Failed to load health check module" >&2
            return 1
        }
    fi

    echo "NFTBan Health Fix"
    echo "================="
    echo ""

    if [[ $skip_downloads -eq 1 ]]; then
        echo "NOTE: Downloads will be skipped (--skip-downloads)"
        echo ""
    fi

    # Show privilege level
    if [[ $EUID -eq 0 ]]; then
        echo "Running as: root (can fix everything)"
    else
        echo "Running as: $(whoami) (can fix owned files, will report what requires elevated privileges)"
    fi
    echo ""

    # v1.235 (owner 2026-10-10): the firewall-layer fixes (remove conflicting firewalls, build
    # nftables, start the daemon, sync the whitelist into the kernel) need firewall authority;
    # a repair never grants it to itself. File-level fixes (permissions, directories, config,
    # polkit) stay available.
    case "$what" in
        services|nftables|daemon|memory|whitelist|displaced|all)
            if ! declare -F nftban_refuse_without_authority >/dev/null 2>&1; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
            fi
            if ! declare -F nftban_refuse_without_authority >/dev/null 2>&1; then
                echo "REFUSED: health fix $what — the firewall-authority check could not be loaded (lib/service_control.sh)" >&2
                return 1
            fi
            nftban_refuse_without_authority "health fix $what" || return 1
            ;;
    esac

    # Confirmation prompt (unless --yes)
    if [[ "$what" == "all" && $auto_yes -eq 0 && -t 0 ]]; then
        printf "This will attempt to fix all detected issues. Continue? [y/N] "
        local reply
        read -r reply
        case "$reply" in
            [yY]|[yY][eE][sS]) ;;
            *)
                echo "Aborted."
                return 1
                ;;
        esac
    fi

    local _HF_STEPS=0
    local -a _HF_NOT_DONE=() _HF_WARNED=()

    case "$what" in
        permissions)
            _nftban_hf_step "permissions" nftban_health_fix_permissions || true
            ;;
        directories)
            _nftban_hf_step "directories" nftban_health_fix_directories || true
            ;;
        services)
            _nftban_hf_step "services" nftban_health_fix_services || true
            ;;
        config|system)
            _nftban_hf_step "system configuration" nftban_health_fix_system_config || true
            ;;
        polkit)
            _nftban_hf_step "polkit rules" nftban_health_fix_polkit || true
            ;;
        nftables)
            # CRITICAL: Always sync whitelist BEFORE fixing nftables
            # ROOT CAUSE: nftables fix creates chains with DROP policy
            # Without whitelist sync first, SSH gets blocked = lockout
            echo "=== WHITELIST SYNC (lockout prevention) ==="
            nftban_health_fix_whitelist || {
                echo "  ⚠ Whitelist sync failed - aborting nftables fix"
                echo "  Manual fix: nftban whitelist sync && nftban health fix nftables"
                return 1
            }
            echo ""
            _nftban_hf_step "nftables structure" nftban_health_fix_nftables || true
            ;;
        daemon|memory)
            _nftban_hf_step "daemon memory" nftban_health_fix_daemon_memory || true
            ;;
        whitelist)
            # Sync server IPs to whitelist (lockout prevention)
            echo "=== WHITELIST SYNC ==="
            _nftban_hf_step "whitelist sync" nftban_health_fix_whitelist || true
            ;;
        displaced)
            echo "=== DISPLACED PACKAGE-MANAGER CONFIG ==="
            _nftban_hf_step "displaced configuration files" nftban_health_fix_displaced || true
            ;;
        all)
            # =================================================================
            # FIX ORDER IS CRITICAL TO PREVENT SSH LOCKOUT
            # =================================================================
            # ROOT CAUSE (v1.16.0 bug): nftban_health_fix_nftables() creates
            # chains with "policy drop" which blocks all traffic including SSH.
            # If whitelist is not synced FIRST, the admin gets locked out.
            #
            # CORRECT ORDER:
            # 1. Conflicting firewalls: disable firewalld/fail2ban; report UFW and CSF with the takeover command; no package removal (v1.241 row 1248)
            # 2. Fix directories (needed for whitelist sync)
            # 3. Fix permissions (needed for nftables access)
            # 4. Fix whitelist (MUST be BEFORE nftables creates DROP chains)
            # 5. Fix nftables (safe now - whitelist has SSH IPs)
            # 6. Auto-detect and enable services (v1.18.7)
            # 7. Fix everything else
            # =================================================================

            # v1.48.0: conflicting firewalls. v1.241 row 1248: UFW is reported, never removed.
            echo "[1/9] Conflicting firewalls (no package is removed)..."
            if command -v apt-get &>/dev/null; then
                # Debian/Ubuntu. v1.241 row 1248 (owner 2026-12-20): health fix never removes
                # UFW or any other package (it ran `apt-get remove -y ufw`). It reports the
                # conflict and names the explicit takeover, which backs up and asks first.
                if command -v ufw &>/dev/null; then
                    if systemctl is-active --quiet ufw 2>/dev/null; then
                        echo "  ⚠ UFW is active: its rules are applied in addition to NFTBan's (a packet dropped by either is dropped)"
                        echo "    Not changed here. To hand the firewall over to NFTBan (backs up, asks, then disables UFW and any other running conflicting firewall):"
                        echo "    nftban health conflicts --fix"
                    else
                        echo "  ✓ UFW is installed but not active: no conflict (left as is)"
                    fi
                fi
            elif command -v dnf &>/dev/null; then
                # RHEL/Fedora
                systemctl disable --now firewalld 2>/dev/null && echo "  ✓ Disabled firewalld" || true
            fi
            systemctl disable --now fail2ban 2>/dev/null && echo "  ✓ Disabled fail2ban" || true
            # v1.241 row 1248 (owner 2026-12-20): CSF/LFD is NOT disabled here any more. The old
            # `csf -x` + systemctl stop/disable wrote no restore record, and on DirectAdmin
            # custombuild can re-arm CSF. The existing reversible path is `nftban firewall takeover`
            # (installer switchop: DirectAdmin `build set csf no`, csf -> csf.disabled, restore
            # record). Report the state (no vendor binary is run) and print that command.
            if command -v csf &>/dev/null || [[ -f /etc/csf/csf.conf ]]; then
                if ! declare -F _nftban_csf_activity >/dev/null 2>&1 || ! declare -F nftban_detect_panel >/dev/null 2>&1; then
                    # shellcheck source=/dev/null
                    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_conflicts.sh" 2>/dev/null || true
                fi
                local _csf_state="cannot-verify" _csf_panel="none"
                declare -F _nftban_csf_activity >/dev/null 2>&1 && _csf_state="$(_nftban_csf_activity)"
                declare -F nftban_detect_panel >/dev/null 2>&1 && _csf_panel="$(nftban_detect_panel 2>/dev/null)"
                case "$_csf_state" in
                    not-active) echo "  ✓ CSF is installed but not active: no conflict (left as is)" ;;
                    *)
                        if [[ "$_csf_state" == active ]]; then
                            echo "  ⚠ CSF is active (csf/lfd): its rules are applied in addition to NFTBan's"
                        else
                            echo "  ? CSF is installed; its state cannot be verified (systemd did not answer)"
                        fi
                        echo "    Not changed here. To hand it over (backup first, CSF binary renamed, config kept;"
                        echo "    undo by hand, see the RESTORE file in the backup that the takeover prints):"
                        if [[ -n "$_csf_panel" && "$_csf_panel" != none ]]; then
                            echo "    nftban firewall takeover --panel-auto-takeover   (control panel: $_csf_panel)"
                        else
                            echo "    nftban firewall takeover"
                        fi
                        ;;
                esac
            fi

            echo ""
            echo "[2/9] Fixing directories..."
            _nftban_hf_step "directories" nftban_health_fix_directories || true

            echo ""
            echo "[3/9] Fixing permissions..."
            _nftban_hf_step "permissions" nftban_health_fix_permissions || true
            _nftban_hf_step "system configuration" nftban_health_fix_system_config || true
            _nftban_hf_step "services" nftban_health_fix_services || true

            # CRITICAL: Sync whitelist BEFORE creating DROP policy chains
            # This ensures SSH and server IPs are whitelisted first
            echo ""
            echo "[4/9] WHITELIST SYNC (lockout prevention)..."
            _nftban_hf_step "whitelist sync" nftban_health_fix_whitelist || {
                echo "  ⚠ Whitelist sync failed - proceeding with caution"
            }

            # v1.48.0: Centralized ghost table cleanup (replaces hardcoded list)
            echo ""
            echo "[5/9] Cleaning ghost nftables tables..."
            if declare -f nftban_cleanup_ghost_tables &>/dev/null; then
                nftban_cleanup_ghost_tables
            else
                # Fallback if function not loaded
                # v1.228.11: this fallback was a SIXTH independent ghost list AND an
                # unconditional delete — it is the site that still destroyed populated
                # foreign tables via `nftban health --fix` after the other four were
                # gated. Now derives from the canonical identity list and uses the
                # gated helper. NOTE: inet nftban_install_emergency is deliberately
                # NOT in the canonical list (it protects SSH during postinst).
                for rogue_table in "${_NFTBAN_GHOST_TABLE_IDENTITIES[@]}"; do
                    if nft list table $rogue_table &>/dev/null; then
                        echo "  Removing: $rogue_table"
                        nftban_delete_ghost_table_if_empty "${rogue_table%% *}" "${rogue_table#* }" || true
                    fi
                done
            fi

            echo ""
            echo "[6/9] Fixing nftables structure..."
            # Now safe to create/fix nftables structure
            _nftban_hf_step "nftables structure" nftban_health_fix_nftables || true

            # v1.236 D3: the SSH-port fix (00-ssh.conf + both sets) runs HERE and in
            # `health diagnostics --auto-heal` (nftban_health_cmd_check), never in a read-only check. This path is
            # already authority-gated above; the check re-checks before writing.
            if declare -f nftban_health_check_ssh_port >/dev/null 2>&1; then
                echo "  Checking SSH port..."
                nftban_health_check_ssh_port 1 || true
            fi

            # v1.48.0: Sync ports to nft sets (catches SSH port changes)
            # The SSH-port fix above updates 00-ssh.conf; a sync applies the port
            # config to the nft sets.
            if command -v nftban &>/dev/null; then
                echo "  Syncing ports to firewall..."
                # v1.228.5: `sync --quick` reaches the daemon over
                # /run/nftban/nftband.sock and exits non-zero when it is unreachable.
                # Swallowing that with `|| true` let `health --fix` print "Syncing
                # ports to firewall..." and move on having synced nothing — a fix path
                # claiming work it did not do. Report the failure instead of hiding it.
                _hc_sync_out="$(nftban sync --quick 2>&1)"; _hc_sync_rc=$?
                _nftban_hf_step "port sync" test "$_hc_sync_rc" -eq 0 || true
                if [[ $_hc_sync_rc -eq 0 ]]; then
                    echo "  ✅ Ports synced to firewall"
                else
                    echo "  ⚠ Port sync FAILED (rc=$_hc_sync_rc) — firewall may not reflect config" >&2
                    if [[ -n "$_hc_sync_out" ]]; then
                        printf '%s\n' "$_hc_sync_out" | tail -3 | while IFS= read -r _hc_l; do
                            [[ -n "$_hc_l" ]] && echo "    sync: $_hc_l" >&2
                        done
                    fi
                fi
                unset _hc_sync_out _hc_sync_rc _hc_l
            fi

            # v1.18.7: Download GeoIP database if missing
            echo ""
            echo "[7/9] Updating GeoIP database..."
            # v1.241: every off value counts (no, 0, off, disabled), as in the switch reader of
            # lib/service_control.sh. Only "false" was read, so GEOIP="off" was downloaded again.
            local _geo_sw="${NFTBAN_GEOIP_ENABLED:-true}"
            [[ "${_geo_sw,,}" == "disabled" ]] || _geo_sw="$(_nftban_switch_word "$_geo_sw")"
            if [[ "${_geo_sw,,}" == "off" || "${_geo_sw,,}" == "disabled" ]]; then
                echo "  GeoIP: switched off in the configuration, left off"
            elif command -v nftban &>/dev/null; then
                nftban geoip update 2>/dev/null || echo "  ⚠ GeoIP update failed (non-critical)"
            fi

            # v1.18.7: Auto-detect and enable services/panels
            echo ""
            echo "[8/9] Auto-detecting services and panels..."
            # v1.241 row 1248(d): `nftban panel detect` is not a panel verb (cmd_panel.sh takes
            # <panel> <action>): it printed the banner and "Unknown panel: detect", and that text
            # became the "panel" passed to `nftban panel <text> enable`, which always failed. The
            # panel comes from the conflicts module's detector (as in step 1). Nothing is enabled
            # here that was not enabled before; the panel integration command is printed.
            local detected_panel="none"
            if ! declare -F nftban_detect_panel >/dev/null 2>&1; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_conflicts.sh" 2>/dev/null || true
            fi
            declare -F nftban_detect_panel >/dev/null 2>&1 && detected_panel="$(nftban_detect_panel 2>/dev/null)"
            if [[ -n "$detected_panel" && "$detected_panel" != "none" ]]; then
                echo "  Detected panel: $detected_panel (integration: nftban panel $detected_panel status)"
            else
                echo "  Detected panel: none"
            fi
            _nftban_hf_step "login monitor" _nftban_hf_login_monitor || true

            echo ""
            echo "[9/9] Fixing remaining components..."
            # v1.241 (D4): rc 1 = a reported package drift; the remaining fixes still run.
            _nftban_hf_step "polkit rules" nftban_health_fix_polkit || true
            _nftban_hf_step "daemon memory" nftban_health_fix_daemon_memory || true
            _nftban_hf_step "displaced configuration files" nftban_health_fix_displaced || true
            # Run inline auto-heal checks (from log analysis bugs)
            echo "Fixing detected issues (queue, locks, ipc)..."
            nftban_health_check_queue_processor 1 2>/dev/null || true
            nftban_health_check_maintenance_lock 1 2>/dev/null || true
            ;;
        *)
            echo "ERROR: Invalid fix target: $what" >&2
            echo "Valid targets: permissions, directories, services, config, polkit, nftables, whitelist, daemon, displaced, all" >&2
            return 1
            ;;
    esac

    # v1.241: the last lines state what the steps returned (they said "Fix complete!" in every case).
    local _hf_final=0 _hf_names
    echo ""
    if [[ ${#_HF_WARNED[@]} -gt 0 ]]; then
        printf -v _hf_names '%s, ' "${_HF_WARNED[@]}"
        echo "⚠ Not changed: ${_hf_names%, } (the reason is in the lines of that step, above)"
    fi
    if [[ ${#_HF_NOT_DONE[@]} -eq 0 ]]; then
        echo "✓ Fix finished: no repair step reported a failure"
    else
        _hf_final=1
        printf -v _hf_names '%s, ' "${_HF_NOT_DONE[@]}"
        if [[ ${#_HF_NOT_DONE[@]} -lt $_HF_STEPS ]]; then
            echo "⚠ Fix INCOMPLETE: ${#_HF_NOT_DONE[@]} of $_HF_STEPS repair steps did not finish: ${_hf_names%, }"
        else
            echo "✖ Fix FAILED: ${_hf_names%, }"
        fi
        echo "  The reason is in the lines of that step, above."
    fi
    echo ""
    echo "Run 'nftban health check' to verify"

    # Exit marker for testing validation
    command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "health"
    return "$_hf_final"
}

# =============================================================================
# COMMAND: nagios (v1.43.0 P3-29)
# =============================================================================

nftban_health_cmd_nagios() {
    # v1.43.0 P3-29: Nagios/Icinga/monitoring plugin compatible output
    # Output format: STATUS - summary | perfdata
    # Exit codes: 0=OK, 1=WARNING, 2=CRITICAL, 3=UNKNOWN

    # Load health module if not already loaded
    if ! declare -f nftban_health_check_all >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || {
            echo "UNKNOWN - Failed to load health check module"
            return 3
        }
    fi

    # Run all checks silently
    nftban_health_check_all >/dev/null 2>&1 || true

    local total_checks="${NFTBAN_HEALTH_TOTAL_CHECKS:-0}"
    local error_count="${NFTBAN_HEALTH_ERROR_COUNT:-0}"
    local warning_count="${NFTBAN_HEALTH_WARNING_COUNT:-0}"
    # v1.241 UX-12: a check without a result (HEALTH_UNKNOWN) is not a problem and has not passed.
    local unknown_count="${NFTBAN_HEALTH_UNKNOWN_COUNT:-0}" _unk=""
    [[ $unknown_count -gt 0 ]] && _unk=", ${unknown_count} without a result"
    local ok_count=$((total_checks - error_count - warning_count - unknown_count))
    [[ $ok_count -lt 0 ]] && ok_count=0

    # Get ban count for perfdata
    # v1.241 RAT-046 part 3: the stats library is not loaded on this path, so
    # bans= was always the initial 0. Read the ban sets with the reader `nftban
    # status` uses; a count that could not be read is "U" (Nagios perfdata for
    # unknown), not the word UNKNOWN and not 0.
    local ban_count=U _e4 _e6
    if declare -f nftban_stats_count_active_bans >/dev/null 2>&1; then
        ban_count=$(nftban_stats_count_active_bans 2>/dev/null || echo U)
    elif declare -f nftban_nft_ban_entries >/dev/null 2>&1; then
        _e4=$(nftban_nft_ban_entries ipv4); _e6=$(nftban_nft_ban_entries ipv6)
        ban_count=$(nftban_count_sum "${_e4##* }" "${_e6##* }")
    fi
    [[ "$ban_count" =~ ^[0-9]+$ ]] || ban_count=U
    local _nb=""

    # Perfdata format: label=value[;warn;crit;min;max]
    local perfdata="checks=${total_checks} ok=${ok_count} warnings=${warning_count} errors=${error_count} bans=${ban_count}"

    if [[ $error_count -gt 0 ]]; then
        echo "CRITICAL - NFTBan: ${error_count} errors, ${warning_count} warnings of ${total_checks} checks | ${perfdata}"
        return 2
    elif _nb=$(nftban_no_new_bans_reason); then
        # v1.242 (QA3-083): a host that refuses every new ban is not OK.
        echo "WARNING - NFTBan: NEW BANS ARE NOT APPLIED (${_nb}), ${warning_count} warnings of ${total_checks} checks | ${perfdata}"
        return 1
    elif [[ $warning_count -gt 0 ]]; then
        echo "WARNING - NFTBan: ${warning_count} warnings of ${total_checks} checks | ${perfdata}"
        return 1
    elif [[ ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -gt 0 ]]; then
        # v1.242: the word is UNKNOWN; the exit code stays 0, as before.
        echo "UNKNOWN - NFTBan: ${ok_count} checks passed, not checked: ${NFTBAN_HEALTH_NOTCHECKED_NAMES// /, } | ${perfdata}"
        return 0
    else
        echo "OK - NFTBan: $((total_checks - unknown_count)) checks passed${_unk} | ${perfdata}"
        return 0
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_health_cmd_check
export -f nftban_health_cmd_brief
export -f nftban_health_cmd_summary
export -f nftban_health_cmd_json
# v1.83: export removed — function deleted (DEAD-1)
export -f _nftban_hf_step _nftban_hf_login_monitor
export -f nftban_health_cmd_fix
export -f nftban_health_cmd_nagios
