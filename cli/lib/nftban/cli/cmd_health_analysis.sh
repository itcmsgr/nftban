#!/usr/bin/env bash
# =============================================================================
# NFTBan - Health Check CLI Command - Analysis Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Analysis health checks: conflicts, config, rbl, posture
#
# meta:name="cmd_health_analysis"
# meta:type="cli"
# meta:header="Health Check Analysis Module"
# meta:version="1.48.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Analysis health checks: conflicts, config, rbl, posture"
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
[[ -n "${_CMD_HEALTH_ANALYSIS_LOADED:-}" ]] && return 0
_CMD_HEALTH_ANALYSIS_LOADED="true"

# v1.239.1 PERF: bounded non-whitespace predicate (loader pair, lib/shell_predicates.sh
# convention: soft source + byte-identical `declare -F` fallback).
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }

# =============================================================================
# COMMAND: conflicts
# =============================================================================

# _nftban_health_conflicts_scan — print the ACTIVE CONFLICTS and GHOST NFT TABLES boxes and set
# the verdict globals. v1.241 Y1-e: a function so that `--fix` can re-run the SAME scan after the
# fix (output suppressed) and return the post-fix verdict.
#   _HC_HAS_CONFLICTS   true|false  a competing firewall service is active/enabled
#   _HC_ACTIVE_NAMES    text        the running ones, by name: what --fix disables (v1.241 UX-13d)
#   _HC_GHOST_FOUND     true|false  an unattributed foreign table exists
#   _HC_GHOST_COUNT     n
#   _HC_DOCKER_COUNT    n           foreign tables attributed to a container runtime (extfw.Detect,
#                                   through nftban_table_docker_managed)
#   _HC_NETAVARK_COUNT  n           foreign tables attributed to Podman/netavark (v1.241 F3,
#                                   nftban_table_netavark_associated)
#   _HC_TABLES_READABLE true|false  false = the live table list could not be read, or a table could
#                                   not be classified (UNKNOWN)
_nftban_health_conflicts_scan() {
    _NFTBAN_DETECT_JSON=""   # v1.241 C2: classify the live state of THIS scan (--fix re-runs it)
    _HC_HAS_CONFLICTS=false
    _HC_ACTIVE_NAMES=""
    _HC_GHOST_FOUND=false
    _HC_GHOST_COUNT=0
    _HC_DOCKER_COUNT=0
    _HC_NETAVARK_COUNT=0
    _HC_TABLES_READABLE=true

    # Show DETECTED CONFLICTS (what's ACTUALLY active)
    echo "┌────────────────────────────────────────────────────────────┐"
    echo "│ ACTIVE CONFLICTS (detected on this system)                 │"
    echo "├────────────────────────────────────────────────────────────┤"

    local has_conflicts=false

    # Check each potential conflict and show status
    # fail2ban
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        echo "│  ✗ fail2ban      ACTIVE (running)                         │"
        _HC_ACTIVE_NAMES+=", fail2ban"
        has_conflicts=true
    elif systemctl is-enabled --quiet fail2ban 2>/dev/null; then
        echo "│  ⚠ fail2ban      ENABLED (not running)                    │"
        has_conflicts=true
    else
        echo "│  ✓ fail2ban      not installed/disabled                   │"
    fi

    # firewalld
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "│  ✗ firewalld     ACTIVE (running)                         │"
        _HC_ACTIVE_NAMES+=", firewalld"
        has_conflicts=true
    elif systemctl is-enabled --quiet firewalld 2>/dev/null; then
        echo "│  ⚠ firewalld     ENABLED (not running)                    │"
        has_conflicts=true
    else
        echo "│  ✓ firewalld     not installed/disabled                   │"
    fi

    # ufw
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "^Status: active"; then
        echo "│  ✗ ufw           ACTIVE (enabled)                         │"
        _HC_ACTIVE_NAMES+=", ufw"
        has_conflicts=true
    elif command -v ufw &>/dev/null; then
        echo "│  ✓ ufw           installed but inactive                   │"
    else
        echo "│  ✓ ufw           not installed                            │"
    fi

    # CSF — v1.229.0 R0 SITE 2. Observation must not execute vendor binaries.
    # REMOVED the `csf -s ... | grep -q` probe: `csf -s` STARTS CSF (measured
    # 0 -> 129 kernel rules). CORRECTED the activity test to csf.service OR
    # lfd.service — `lfd` alone reported an enforcing CSF as "disabled".
    # _nftban_csf_activity is defined in nftban_firewall_conflicts.sh, which
    # this command sources above before any conflict rendering.
    local csf_activity
    csf_activity="$(_nftban_csf_activity)"

    if [[ ! -f /etc/csf/csf.conf ]] && ! command -v csf &>/dev/null; then
        echo "│  ✓ CSF           not installed                            │"
    elif [[ "$csf_activity" == "cannot-verify" ]]; then
        # Neither ACTIVE nor DISABLED may be asserted. has_conflicts is left
        # unchanged — this line IS the signal; it must not manufacture a clean
        # verdict, nor a conflict that was never observed.
        echo "│  ⚠ CSF           cannot-verify (systemd unavailable)      │"
    elif [[ "$csf_activity" == "active" ]] && [[ -f /etc/csf/csf.conf ]]; then
        if grep -q "^TESTING = \"0\"" /etc/csf/csf.conf 2>/dev/null; then
            echo "│  ✗ CSF           ACTIVE (production mode)                 │"
        else
            echo "│  ✗ CSF           ACTIVE (testing mode)                    │"
        fi
        _HC_ACTIVE_NAMES+=", CSF"
        has_conflicts=true
    elif [[ -f /etc/csf/csf.conf ]]; then
        echo "│  ✓ CSF           disabled (no conflict)                   │"
    else
        echo "│  ✓ CSF           not installed                            │"
    fi

    # iptables service
    if systemctl is-active --quiet iptables 2>/dev/null || systemctl is-active --quiet ip6tables 2>/dev/null; then
        echo "│  ✗ iptables      ACTIVE (service running)                 │"
        _HC_ACTIVE_NAMES+=", iptables"
        has_conflicts=true
    elif systemctl is-enabled --quiet iptables 2>/dev/null; then
        echo "│  ⚠ iptables      ENABLED (not running)                    │"
        has_conflicts=true
    else
        echo "│  ✓ iptables      service not active                       │"
    fi

    echo "└────────────────────────────────────────────────────────────┘"
    echo ""

    # v1.48.0: Ghost table detection (live nft state)
    local ghost_found=false docker_count=0 netavark_count=0
    if command -v nft &>/dev/null; then
        # `|| true` swallowed the read failure and left live_tables empty, and
        # an empty list walks straight into the "sole authority" branch below.
        # The strongest claim this section can make was therefore produced by
        # the case where nothing was read at all. Track readability explicitly.
        local live_tables tables_readable=true
        live_tables=$(nft list tables 2>/dev/null) || tables_readable=false
        # rc=0 with no output is not an empty table list: nft lists what it can
        # see, and this host is running NFTBan's own tables.
        nftban_has_non_whitespace "$live_tables" || tables_readable=false
        _HC_TABLES_READABLE="$tables_readable"
        echo "┌────────────────────────────────────────────────────────────┐"
        echo "│ GHOST NFT TABLES (live state)                              │"
        echo "├────────────────────────────────────────────────────────────┤"
        local ghost_count=0
        while IFS= read -r tline; do
            [[ -z "$tline" ]] && continue
            local tspec="${tline#table }"
            # Skip NFTBan-owned tables (nftban + SYNPROXY raw tables)
            case "$tspec" in
                "ip nftban"|"ip6 nftban"|"ip raw"|"ip6 raw") continue ;;
            esac
            # v1.241 F3: rootful Podman's `inet netavark` table, recognised by content (the Y1-e
            # pattern). Reported, never counted in the verdict, never touched here. A netavark-named
            # table with any other INPUT rule, chain, set or map stays unattributed below.
            # Checked before the extfw class, which names `inet netavark` runtime:podman by name.
            if declare -F nftban_table_netavark_associated >/dev/null 2>&1 \
                && nftban_table_netavark_associated "${tspec%% *}" "${tspec#* }"; then
                printf "│  ● %-56s│\n" "$tspec"
                printf "│    %-56s│\n" "Podman/Netavark-associated table (preserved)"
                ((netavark_count++)) || true
                continue
            fi
            # v1.241 Y1-e: Docker's iptables-nft tables are Docker-managed, not an unresolved
            # ghost. They are reported, never counted in the verdict, and never touched here
            # (owner: Docker NAT rules are not an authority to remove).
            # v1.241 C2: the class comes from extfw.Detect (the installer's classifier).
            # `inet netavark` is attributed by content above only (F3), never by name here.
            local _dm=1
            if [[ "$tspec" != "inet netavark" ]] && declare -F nftban_table_docker_managed >/dev/null 2>&1; then
                nftban_table_docker_managed "${tspec%% *}" "${tspec#* }" && _dm=0 || _dm=$?
            fi
            if [[ $_dm -eq 0 ]]; then
                printf "│  ● %-56s│\n" "$tspec: container-runtime-managed (preserved)"
                ((docker_count++)) || true
                continue
            fi
            if [[ $_dm -eq 2 ]]; then
                printf "│  ? %-56s│\n" "$tspec: UNKNOWN (not classified)"
                [[ -n "${_NFTBAN_DETECT_ERR:-}" ]] && printf "│    %-56s│\n" "${_NFTBAN_DETECT_ERR:0:56}"
                tables_readable=false
                _HC_TABLES_READABLE=false
                continue
            fi
            printf "│  ✗ %-56s│\n" "$tspec"
            ghost_found=true
            ((ghost_count++)) || true
        done < <(printf '%s\n' "$live_tables" 2>/dev/null)
        if [[ "$tables_readable" != "true" ]] && nftban_has_non_whitespace "$live_tables"; then
            printf "│  %-58s│\n" "? A table could not be classified — verdict UNKNOWN"
        elif [[ "$tables_readable" != "true" ]]; then
            printf "│  %-58s│\n" "? Cannot read live nft tables — ghost tables NOT checked"
            printf "│  %-58s│\n" "  (this is not evidence of sole authority)"
        elif [[ "$ghost_found" == "false" && "$docker_count" -gt 0 && "$netavark_count" -gt 0 ]]; then
            printf "│  ✓ %-56s│\n" "No ghost tables (Docker/Podman tables: not a conflict)"
        elif [[ "$ghost_found" == "false" && "$docker_count" -gt 0 ]]; then
            printf "│  ✓ %-56s│\n" "No ghost tables (Docker tables are not a conflict)"
        elif [[ "$ghost_found" == "false" && "$netavark_count" -gt 0 ]]; then
            printf "│  ✓ %-56s│\n" "No ghost tables (Podman tables are not a conflict)"
        elif [[ "$ghost_found" == "false" ]]; then
            echo "│  ✓ No ghost tables — NFTBan has sole authority             │"
        fi
        echo "└────────────────────────────────────────────────────────────┘"
        echo ""
        _HC_GHOST_COUNT="$ghost_count"
    fi
    _HC_HAS_CONFLICTS="$has_conflicts"
    _HC_ACTIVE_NAMES="${_HC_ACTIVE_NAMES#, }"
    _HC_GHOST_FOUND="$ghost_found"
    _HC_DOCKER_COUNT="$docker_count"
    _HC_NETAVARK_COUNT="$netavark_count"
    return 0
}

# _nftban_health_conflicts_rc — the verdict as an exit code, from the scan globals.
# 1 = a conflict or an unattributed ghost table remains, or the live tables could not be read
# (an unread table list is never a clean verdict); 0 = clean.
_nftban_health_conflicts_rc() {
    if [[ "$_HC_HAS_CONFLICTS" == true || "$_HC_GHOST_FOUND" == true || "$_HC_TABLES_READABLE" != true ]]; then
        return 1
    fi
    return 0
}

# _nftban_health_conflicts_verdict_box — the human verdict box, from the scan globals.
_nftban_health_conflicts_verdict_box() {
    if [[ "$_HC_HAS_CONFLICTS" == true ]] || [[ "$_HC_GHOST_FOUND" == true ]]; then
        echo "  ┌──────────────────────────────────────────────────────────┐"
        echo "  │  CONFLICTS DETECTED                                      │"
        echo "  │                                                          │"
        if [[ "$_HC_HAS_CONFLICTS" == true ]]; then
            echo "  │  Conflicting firewalls may interfere with NFTBan.        │"
        fi
        if [[ "$_HC_GHOST_FOUND" == true ]]; then
            echo "  │  Unattributed foreign nft tables found.                  │"
        fi
        echo "  │  Run: nftban health conflicts --fix                      │"
        # v1.241 UX-13d: name what the command disables where it is offered.
        if [[ -n "${_HC_ACTIVE_NAMES:-}" ]]; then
            printf "  │  %-56s│\n" "It backs up, asks, then DISABLES what is running:"
            printf "  │  %-56s│\n" "  ${_HC_ACTIVE_NAMES}"
            if [[ "$_HC_ACTIVE_NAMES" == *CSF* ]]; then
                printf "  │  %-56s│\n" "CSF on a control panel host is not disabled by it."
            fi
        elif [[ "$_HC_HAS_CONFLICTS" == true ]]; then
            printf "  │  %-56s│\n" "It disables only a running one; ENABLED is not changed."
        fi
        echo "  └──────────────────────────────────────────────────────────┘"
    elif [[ "$_HC_TABLES_READABLE" != true ]]; then
        echo "  ┌──────────────────────────────────────────────────────────┐"
        echo "  │  CONFLICT CHECK INCOMPLETE                               │"
        echo "  │                                                          │"
        echo "  │  Live nft tables could not be read or classified:        │"
        echo "  │  verdict UNKNOWN.                                        │"
        echo "  └──────────────────────────────────────────────────────────┘"
    else
        echo "  ┌──────────────────────────────────────────────────────────┐"
        echo "  │  NO CONFLICTS DETECTED                                   │"
        echo "  │                                                          │"
        echo "  │  System is clean. NFTBan can operate without conflicts.  │"
        if [[ "$_HC_DOCKER_COUNT" -gt 0 ]]; then
            printf "  │  %-56s│\n" "Docker-managed tables: ${_HC_DOCKER_COUNT} (preserved, not a conflict)"
        fi
        if [[ "$_HC_NETAVARK_COUNT" -gt 0 ]]; then
            printf "  │  %-56s│\n" "Podman/Netavark-associated tables: ${_HC_NETAVARK_COUNT} (preserved)"
        fi
        echo "  └──────────────────────────────────────────────────────────┘"
    fi
    echo ""
}

nftban_health_cmd_conflicts() {
    # Detect and optionally remove conflicting firewalls
    # Usage: nftban health conflicts [--fix] [--yes]
    # Args: --fix = remove conflicts, --yes = auto-confirm

    local fix_mode=false
    local auto_yes=false

    for arg in "$@"; do
        case "$arg" in
            --fix|--remove) fix_mode=true ;;
            --yes|-y) auto_yes=true ;;
            --help|-h)
                echo "Usage: nftban health conflicts [--fix] [--yes]"
                echo ""
                echo "Detect conflicting firewalls and, with --fix, disable them."
                echo ""
                echo "Options:"
                echo "  --fix, --remove    Back up their state, then disable the running ones:"
                echo "                     fail2ban, ufw, firewalld, CSF, iptables service (packages stay"
                echo "                     installed; CSF on a control panel host is not changed)"
                echo "  --yes, -y          Do not ask before disabling them"
                echo ""
                echo "Detects: fail2ban, ufw, firewalld, CSF, iptables"
                echo "Panel-aware: Uses correct conflicts per panel+distro"
                return 0
                ;;
            --verbose|-v) ;;   # accepted, no effect here ('nftban health' strips it)
            *)
                # v1.241: '--fix --dry-run' dropped the --dry-run and removed the conflicts.
                nftban_refuse_extra_args "health conflicts" \
                    "Without --fix nothing is changed: nftban health conflicts. To back up and disable the running conflicting firewalls: nftban health conflicts --fix [--yes]" "$arg" || return 1
                ;;
        esac
    done

    # Load firewall conflicts module
    if ! declare -f nftban_detect_all_conflicts >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_firewall_conflicts.sh" ]]; then
            source "${NFTBAN_LIB_DIR}/core/nftban_firewall_conflicts.sh" || return 1
        else
            echo "ERROR: Firewall conflicts module not found" >&2
            return 1
        fi
    fi

    # Detect panel and distro
    local panel distro
    panel=$(nftban_detect_panel)
    distro=$(nftban_detect_distro)

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan Firewall Conflict Detection"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  System:  $panel on $distro"
    echo ""

    # Run detection FIRST (returns severity as exit code, don't let set -e kill us)
    nftban_detect_all_conflicts || true

    _nftban_health_conflicts_scan
    _nftban_health_conflicts_verdict_box

    # Show registry info as reference (smaller, informational)
    local expected_conflicts
    expected_conflicts=$(nftban_get_panel_conflicts "$panel" "$distro")
    echo "  Registry (known conflicts for $panel on $distro):"
    echo "    $expected_conflicts"
    echo ""

    if [[ "$fix_mode" != true ]]; then
        _nftban_health_conflicts_rc
        return $?
    fi

    # Fix requested.
    # v1.241 Y1-e (BUG-HEALTH-CONFLICTS-FIX-EXIT-1-AFTER-SUCCESSFUL-FIX-DOCKER-TABLES-COUNT-AS-GHOST):
    # the exit code is the POST-FIX verdict (a fresh scan after the fix), not the pre-fix one,
    # and the fix's own failure (rc 2: backup failed, nothing disabled) is propagated.
    # nftban_remove_conflicts contract: 0 = done (or aborted at the prompt), 1 = nothing to
    # remove, 2 = failed.
    echo ""
    local fix_rc=0
    NFTBAN_CONFLICTS_GHOST_PASS_DONE=0
    if [[ "$auto_yes" == true ]]; then
        nftban_remove_conflicts --yes --panel "$panel" || fix_rc=$?
    else
        nftban_remove_conflicts --panel "$panel" || fix_rc=$?
    fi
    # v1.48.0: Always run ghost cleanup on --fix (idempotent). v1.241 Y1-e: ONE pass —
    # nftban_remove_conflicts already ran it when it disabled something; the same tables are
    # removed either way (removal stays gated by nftban_table_content_class).
    if [[ "${NFTBAN_CONFLICTS_GHOST_PASS_DONE:-0}" != 1 ]] && declare -f nftban_cleanup_ghost_tables &>/dev/null; then
        echo ""
        echo "Cleaning ghost nftables tables..."
        nftban_cleanup_ghost_tables
        echo ""
        echo "Validating hook authority..."
        nftban_validate_hook_authority || true
    fi

    # Post-fix verdict: the same scan, output suppressed (the globals are set in this shell).
    _nftban_health_conflicts_scan >/dev/null 2>&1
    echo ""
    echo "Post-fix check:"
    if [[ "$_HC_HAS_CONFLICTS" == true ]]; then
        echo "  Conflicting firewalls: STILL PRESENT (see: nftban health conflicts)"
    else
        echo "  Conflicting firewalls: none active"
    fi
    if [[ "$_HC_TABLES_READABLE" != true ]]; then
        echo "  Foreign nft tables: UNKNOWN (live tables could not be read)"
    elif [[ "$_HC_GHOST_FOUND" == true ]]; then
        echo "  Foreign nft tables: ${_HC_GHOST_COUNT} unresolved (not removed: populated or unreadable, not attributable)"
    else
        echo "  Foreign nft tables: none unresolved"
    fi
    if [[ "$_HC_DOCKER_COUNT" -gt 0 ]]; then
        echo "  Docker-managed tables: ${_HC_DOCKER_COUNT} (Docker's own NAT/filter rules; preserved, not a conflict)"
    fi
    if [[ "$_HC_NETAVARK_COUNT" -gt 0 ]]; then
        echo "  Podman/Netavark-associated tables: ${_HC_NETAVARK_COUNT} (netavark's own NAT/filter rules; preserved, not a conflict)"
    fi
    if [[ $fix_rc -eq 2 ]]; then
        echo "  Result: FIX FAILED (see the reason above); exit 2"
        return 2
    fi
    if _nftban_health_conflicts_rc; then
        echo "  Result: RESOLVED; exit 0"
        return 0
    fi
    echo "  Result: NOT RESOLVED; exit 1"
    return 1
}

# =============================================================================
# COMMAND: config
# =============================================================================

nftban_health_cmd_config() {
    # Show enabled modules and their config status
    # Usage: nftban health config [--verbose]
    # Shows: Module enabled/disabled, config files, reload needed

    local verbose=false
    for arg in "$@"; do
        [[ "$arg" == "--verbose" || "$arg" == "-v" ]] && verbose=true || true
    done

    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local track_dir="${NFTBAN_CONFIG_TRACK_DIR:-/run/nftban/config-loaded}"

    echo ""
    echo "┌────────────────────────────────────────────────────────────┐"
    echo "│           NFTBan Configuration Status                     │"
    echo "└────────────────────────────────────────────────────────────┘"
    echo ""

    # Protection modules and their status
    # shellcheck disable=SC2034  # modules used for reference/future expansion
    declare -A modules=(
        ["portscan"]="Port Scan Detection"
        ["ddos"]="DDoS Protection"
        ["login"]="Login Monitor"
        ["geoban"]="GeoIP Blocking"
        ["feeds"]="Threat Feeds"
        ["suricata"]="Suricata IDS"
    )

    declare -A module_services=(
        ["portscan"]="nftband"
        ["ddos"]="nftband"
        ["login"]="nftband"  # v1.52.0: loginmon runs inside nftband (nftban-login-monitor is retired)
        ["geoban"]="nftband"
        ["feeds"]="timer"
        ["suricata"]="nftban-suricata"
    )

    local needs_reload=false
    local _hc_running=0 _hc_untracked=0

    # v1.241 UX-07 (BUG-HEALTH-CONFIG-TABLE-CONTRADICTS-STATUS-AND-VALIDATOR): ON/OFF comes from
    # the readers `nftban status` uses for the same lines:
    #   portscan, ddos: the validator document (nftban_validator_json_routed), .modules.<m>.config
    #   geoban:         the validator document, .modules.blacklist.geoban.state
    #   login:          _status_loginmon_config_enabled (cmd_status.sh; LOGIN_ENABLED, absent = enabled)
    #   feeds:          nftban-core feeds status --json, .master
    # This grepped main.conf for any *ENABLED=true key (DDOS_ICMP_ENABLED etc. counted), and called
    # a module ON when its file merely existed. With no validator document (or an unreadable one)
    # portscan, ddos and geoban show UNKNOWN, and feeds shows UNKNOWN without a boolean master:
    # never ON or OFF without evidence. suricata is unchanged.
    local _hc_vdoc="" _hc_master=""
    if ! declare -F nftban_validator_json_routed >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_service_control.sh" 2>/dev/null || true
    fi
    if ! declare -F _status_loginmon_config_enabled >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_status.sh" 2>/dev/null || true
    fi
    if command -v jq >/dev/null 2>&1; then
        if declare -F nftban_validator_json_routed >/dev/null 2>&1; then
            _hc_vdoc=$(nftban_validator_json_routed 2>/dev/null) || true
            jq -e '.modules' >/dev/null 2>&1 <<<"$_hc_vdoc" || _hc_vdoc=""
        fi
        local _hc_core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" _hc_fs=""
        if [[ -x "$_hc_core" ]] && _hc_fs=$("$_hc_core" feeds status --json 2>/dev/null); then
            _hc_master=$(jq -r 'if (.master|type) == "boolean" then (.master|tostring) else "" end' <<<"$_hc_fs" 2>/dev/null) || _hc_master=""
        fi
    fi

    # v1.241 UX-07: CONFIGURED (switched on or off) is separate from SERVICE (the unit is
    # running). The icon is outside the padded field (multibyte), CONFIGURED is wide enough
    # for "ON (degraded)" / "UNKNOWN".
    printf "%-12s %-17s %-18s %-20s\n" "MODULE" "CONFIGURED" "SERVICE" "CONFIG"
    echo "─────────────────────────────────────────────────────────────────────"

    for module in portscan ddos login geoban feeds suricata; do
        local enabled="OFF"
        local service="${module_services[$module]}"
        local config_status="-"
        local conf_file=""

        # Check if module is enabled
        # Look for ENABLED=true in module config or check service status
        # (v1.241 UX-07: kept for suricata only; the others are replaced below)
        if [[ -f "$config_dir/conf.d/$module/main.conf" ]]; then
            conf_file="$config_dir/conf.d/$module/main.conf"
            if grep -qE "^[A-Z_]*ENABLED.*=.*[\"']?true" "$conf_file" 2>/dev/null || \
               grep -qE "^[A-Z_]*ENABLED.*=.*[\"']?YES" "$conf_file" 2>/dev/null; then
                enabled="ON"
            fi
        elif [[ -f "$config_dir/conf.d/${module}.conf" ]]; then
            conf_file="$config_dir/conf.d/${module}.conf"
            enabled="ON"  # Presence means enabled for simple configs
        fi

        # v1.241 UX-07: enabled state from the status authorities (see above).
        local _hc_v=""
        case "$module" in
            portscan|ddos)
                if [[ -n "$_hc_vdoc" ]]; then
                    _hc_v=$(jq -r --arg m "$module" '.modules[$m].config // ""' <<<"$_hc_vdoc" 2>/dev/null) || _hc_v=""
                fi
                case "$_hc_v" in enabled) enabled="ON" ;; disabled) enabled="OFF" ;; *) enabled="UNKNOWN" ;; esac ;;
            login)
                if ! declare -F _status_loginmon_config_enabled >/dev/null 2>&1; then
                    enabled="UNKNOWN"
                elif _status_loginmon_config_enabled; then
                    enabled="ON"
                else
                    enabled="OFF"
                fi ;;
            geoban)
                if [[ -n "$_hc_vdoc" ]]; then
                    _hc_v=$(jq -r '.modules.blacklist.geoban.state // ""' <<<"$_hc_vdoc" 2>/dev/null) || _hc_v=""
                fi
                case "$_hc_v" in
                    enforcing)    enabled="ON" ;;
                    disabled|off) enabled="OFF" ;;
                    ""|unknown)   enabled="UNKNOWN" ;;
                    *[!a-z_-]*)   enabled="UNKNOWN" ;;
                    *)            enabled="ON ($_hc_v)" ;;  # e.g. idle: switched on, nothing selected to block
                esac ;;
            feeds)
                case "$_hc_master" in true) enabled="ON" ;; false) enabled="OFF" ;; *) enabled="UNKNOWN" ;; esac ;;
        esac

        # Check local override
        local local_conf="${conf_file}.local"
        [[ -f "$config_dir/conf.d/$module/main.conf.local" ]] && local_conf="$config_dir/conf.d/$module/main.conf.local"

        # Service status
        local svc_status="stopped"
        if [[ "$service" == "timer" ]]; then
            svc_status="timer"
        elif systemctl is-active "${service}.service" &>/dev/null; then
            svc_status="running"
        fi

        # Config status (only if service running)
        if [[ "$svc_status" == "running" && -f "$track_dir/.timestamp" ]]; then
            # Check if local config changed since load
            if [[ -f "$local_conf" ]]; then
                local curr_hash loaded_hash hash_file
                curr_hash=$(sha256sum "$local_conf" 2>/dev/null | cut -d' ' -f1)
                hash_file="$track_dir/$(basename "$local_conf").sha256"
                loaded_hash=$(cat "$hash_file" 2>/dev/null || echo "none")
                if [[ "$loaded_hash" == "none" || -z "$curr_hash" ]]; then
                    config_status="not tracked"   # no record of this file at the last load
                elif [[ "$curr_hash" != "$loaded_hash" ]]; then
                    config_status="CHANGED"
                    needs_reload=true
                else
                    config_status="current"
                fi
            else
                config_status="default"
            fi
        elif [[ "$svc_status" == "running" ]]; then
            config_status="not tracked"
        fi
        if [[ "$svc_status" == "running" ]]; then
            _hc_running=$((_hc_running + 1))
            [[ "$config_status" == "not tracked" ]] && _hc_untracked=$((_hc_untracked + 1))
        fi

        # Format output
        local status_icon="○"
        case "$enabled" in ON*) status_icon="●" ;; UNKNOWN) status_icon="?" ;; esac

        printf "%-12s %s %-15s %-18s %-20s\n" "$module" "$status_icon" "$enabled" "$svc_status" "$config_status"

        # Verbose: show config files
        if [[ "$verbose" == true && -n "$conf_file" ]]; then
            echo "             └─ $conf_file"
            [[ -f "$local_conf" ]] && echo "             └─ $local_conf (override)" || true
        fi
    done

    echo ""

    # Show last reload time
    if [[ -f "$track_dir/.timestamp" ]]; then
        local ts
        ts=$(cat "$track_dir/.timestamp" 2>/dev/null)
        echo "Last config reload: $(date -d "@$ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown")"
    else
        echo "Last config reload: Never (using startup config)"
    fi

    echo ""

    # Show reload hint if needed
    if [[ "$needs_reload" == true ]]; then
        echo "┌────────────────────────────────────────────────────────────┐"
        echo "│  ⚠️  Config changed on disk. Run: nftban config reload     │"
        echo "└────────────────────────────────────────────────────────────┘"
    elif (( _hc_running == 0 )); then
        echo "? No service in this table is running: whether the config is current is not known"
    elif (( _hc_untracked > 0 )); then
        echo "? Not known whether the running services use the current config (\"not tracked\": no load record)"
    else
        echo "✓ All running services have current config"
    fi
    echo ""
}

# =============================================================================
# COMMAND: rbl
# =============================================================================

nftban_health_cmd_rbl() {
    # Check RBL (Real-time Blocklist) system health
    # Args: none
    # Checks: enabled status, timer, last check, cache directory

    # v1.206 (TODO-1): the AUTHORITATIVE RBL state store is the cache dir written
    # by nftban_rbl_update_state (/var/cache/nftban/rbl), NOT /var/log. The old
    # /var/log path was a key/state-path drift → health read a non-existent store
    # and could report PROTECTED while the writer recorded degraded/listed.
    local rbl_cache_dir="${NFTBAN_RBL_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}"
    local last_check_file="$rbl_cache_dir/last_check"
    local rbl_state_file="$rbl_cache_dir/state.dat"

    # Status tracking
    local overall_status="PROTECTED"
    local status_color="\033[32m"  # Green

    # Check results
    local rbl_enabled="NO"
    local timer_active="NO"
    local last_check_status="N/A"
    local last_check_time=""
    local cache_dir_status="missing"

    echo ""
    echo "RBL Health Check"
    echo "─────────────────────────────────────────"

    # 1. RBL enabled: the shared module rule (module_authority.sh) — main.conf < main.conf.local <
    #    nftban.conf.local, nftban_bool_is_true. v1.239: this grepped ^RBL_ENABLED, a key that does
    #    not exist (the key is NFTBAN_RBL_ENABLED), so health always read NO and never warned.
    #    Unresolved (config absent/unreadable, authority not loadable) = UNKNOWN, never PROTECTED.
    local _rbl_rc=3
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    case "$_rbl_rc" in 0) rbl_enabled="YES" ;; 1) rbl_enabled="NO" ;; *) rbl_enabled="UNKNOWN" ;; esac

    # 2. Check timer status
    if systemctl is-active --quiet nftban-rbl-check.timer 2>/dev/null; then
        timer_active="YES"
    elif systemctl is-enabled --quiet nftban-rbl-check.timer 2>/dev/null; then
        timer_active="ENABLED (not running)"
        if [[ "$overall_status" == "PROTECTED" ]]; then
            overall_status="WARNING"
            status_color="\033[33m"  # Yellow
        fi
    else
        timer_active="NO"
        if [[ "$rbl_enabled" == "YES" ]]; then
            # RBL enabled but timer not active = warning
            if [[ "$overall_status" == "PROTECTED" ]]; then
                overall_status="WARNING"
                status_color="\033[33m"  # Yellow
            fi
        fi
    fi

    # 3. Check last check timestamp
    if [[ -f "$last_check_file" ]]; then
        local last_ts current_ts age_seconds age_hours
        last_ts=$(cat "$last_check_file" 2>/dev/null | head -1)

        # Handle both epoch timestamp and ISO date formats
        if [[ "$last_ts" =~ ^[0-9]+$ ]]; then
            # Epoch timestamp
            current_ts=$(date +%s)
            age_seconds=$((current_ts - last_ts))
        else
            # Try to parse as date string
            last_ts=$(date -d "$last_ts" +%s 2>/dev/null || echo "0")
            current_ts=$(date +%s)
            age_seconds=$((current_ts - last_ts))
        fi

        age_hours=$((age_seconds / 3600))

        if [[ $age_hours -lt 1 ]]; then
            local age_minutes=$((age_seconds / 60))
            last_check_time="${age_minutes} minutes ago"
        elif [[ $age_hours -lt 24 ]]; then
            last_check_time="${age_hours} hours ago"
        else
            local age_days=$((age_hours / 24))
            last_check_time="${age_days} days ago"
        fi

        # Check if within 48 hours (172800 seconds)
        if [[ $age_seconds -le 172800 ]]; then
            last_check_status="$last_check_time (OK)"
        else
            last_check_status="$last_check_time (STALE)"
            if [[ "$rbl_enabled" == "YES" ]]; then
                overall_status="WARNING"
                status_color="\033[33m"  # Yellow
            fi
        fi
    else
        last_check_status="Never"
        if [[ "$rbl_enabled" == "YES" ]]; then
            overall_status="WARNING"
            status_color="\033[33m"  # Yellow
        fi
    fi

    # 4. Check cache directory
    if [[ -d "$rbl_cache_dir" ]]; then
        if [[ -w "$rbl_cache_dir" ]]; then
            cache_dir_status="$rbl_cache_dir (writable)"
        else
            cache_dir_status="$rbl_cache_dir (not writable)"
            overall_status="ERROR"
            status_color="\033[31m"  # Red
        fi
    else
        cache_dir_status="$rbl_cache_dir (missing)"
        if [[ "$rbl_enabled" == "YES" ]]; then
            overall_status="ERROR"
            status_color="\033[31m"  # Red
        fi
    fi

    # 5. v1.206 (TODO-1): read the AUTHORITATIVE state store and surface degraded/
    # blind RBL results. A degraded entry (resolver-blocked/timeout/error/skipped/
    # unsupported) means reputation is UNKNOWN — posture must NOT read "fully
    # protected" while RBL is blind.
    local rbl_degraded_ips=0 rbl_listed_ips=0
    if [[ -f "$rbl_state_file" ]]; then
        # `grep -c` PRINTS "0" and EXITS 1 on no-match, so `|| echo 0` appended a
        # SECOND zero and the value became $'0\n0'. That reached `[[ ... -gt 0 ]]`
        # below as an arithmetic syntax error, and the operator line rendered
        # across two lines. `|| true` keeps grep's own "0" and suppresses only the
        # exit status; an unreadable file yields empty, absorbed by ${...:-0}.
        rbl_degraded_ips=$(grep -c '=degraded|' "$rbl_state_file" 2>/dev/null || true)
        rbl_listed_ips=$(grep -c '=listed|' "$rbl_state_file" 2>/dev/null || true)
    fi
    if [[ "$rbl_enabled" == "YES" ]] && [[ "${rbl_degraded_ips:-0}" -gt 0 ]] \
       && [[ "$overall_status" == "PROTECTED" ]]; then
        overall_status="DEGRADED"
        status_color="\033[33m"  # Yellow — RBL blind, reputation not fully verified
    fi

    # If RBL is disabled, overall status should still be OK unless there's an error
    if [[ "$rbl_enabled" == "NO" && "$overall_status" == "WARNING" ]]; then
        # Reset to OK if RBL is disabled - warnings only matter when enabled
        overall_status="PROTECTED"
        status_color="\033[32m"  # Green
    fi
    # v1.239: an unresolved enable state is never shown as PROTECTED (ERROR stays ERROR).
    if [[ "$rbl_enabled" == "UNKNOWN" && "$overall_status" != "ERROR" ]]; then
        overall_status="UNKNOWN"
        status_color="\033[33m"  # Yellow
    fi

    # Display results
    if [[ "$rbl_enabled" == "UNKNOWN" ]]; then
        printf "  RBL Enabled:     %s\n" "UNKNOWN (conf.d/rbl/main.conf missing or a config file unreadable)"
    else
        printf "  RBL Enabled:     %s\n" "$rbl_enabled"
    fi
    printf "  Timer Active:    %s\n" "$timer_active"
    printf "  Last Check:      %s\n" "$last_check_status"
    printf "  Cache Dir:       %s\n" "$cache_dir_status"
    printf "  RBL State:       %s degraded / %s listed (authoritative: %s)\n" \
        "${rbl_degraded_ips:-0}" "${rbl_listed_ips:-0}" "$rbl_state_file"
    [[ "${rbl_degraded_ips:-0}" -gt 0 ]] && \
        printf "  Note: RBL coverage DEGRADED — reputation not fully verified for %s IP(s); not 'fully protected'.\n" "${rbl_degraded_ips:-0}"
    echo ""
    printf "  Status: %b%s%b\n" "$status_color" "$overall_status" "\033[0m"
    echo ""

    # Return appropriate exit code
    case "$overall_status" in
        OK|PROTECTED) return 0 ;;
        DEGRADED|WARNING) return 1 ;;
        ERROR) return 2 ;;
        *) return 1 ;;
    esac
}

# v1.207 — BotScan health (reads the adaptive run-state; never reports 0-clean when
# input was not scanned). rc: 0=OK/DISABLED, 1=WARN/DEGRADED, 2=ERROR.
nftban_health_cmd_botscan() {
    # v1.208 — `nftban health botscan --history` summarizes the durable trend.
    case "${1:-}" in
        --history)
            if ! declare -F nftban_botscan_history >/dev/null 2>&1; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_botscan_adaptive.sh" 2>/dev/null || true
            fi
            if declare -F nftban_botscan_history >/dev/null 2>&1; then
                echo ""; nftban_botscan_history; return 0
            fi
            echo "BotScan history unavailable (adaptive module not loaded)."; return 1
            ;;
    esac
    local rs="${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json"
    echo ""
    echo "BotScan Health"
    echo "─────────────────────────────────────────"
    if [[ ! -f "$rs" ]]; then
        # No run-state: either never enabled+run (recording-discipline), or first boot.
        local en="${BOTSCAN_ENABLED:-true}"
        if [[ "$en" != "true" ]]; then
            printf "  %-16s %s\n" "State:" "DISABLED_BY_CONFIG (not scanning; not 'clean')"
            return 0
        fi
        printf "  %-16s %s\n" "State:" "NO_RUN_YET (enabled; awaiting first scan)"
        return 1
    fi
    if ! command -v jq &>/dev/null; then printf "  %-16s %s\n" "State:" "(jq unavailable)"; return 1; fi
    local hs mode pr bl scan bans dur bh
    IFS=' ' read -r hs mode pr bl scan bans dur bh < <(jq -r '"\(.health_state//"?") \(.scan_mode//"?") \(.pressure_state//"?") \(.backlog_state//"?") \(.lines_scanned_total//0) \(.bans_emitted_total//0) \(.last_duration_sec//0) \(.last_budget_hit//0)"' "$rs" 2>/dev/null)
    printf "  %-16s %s\n" "Health:" "$hs"
    if [[ "$hs" == DEGRADED_* ]] && declare -F _nftban_health_botscan_cause >/dev/null 2>&1; then
        printf "  %-16s %s\n" "Cause:" "$(_nftban_health_botscan_cause "$hs")"
    fi
    printf "  %-16s %s\n" "Scan mode:" "$mode"
    printf "  %-16s %s\n" "Host pressure:" "$pr"
    printf "  %-16s %s\n" "Backlog:" "$bl"
    printf "  %-16s scanned=%s bans=%s last=%ss budget_hit=%s\n" "Counters:" "$scan" "$bans" "$dur" "$bh"
    # v1.242: three different numbers of the last scan. "?" = recorded by an older version.
    local _lr _lp _le
    IFS=' ' read -r _lr _lp _le < <(jq -r '"\(.lines_read_last//"?") \(.lines_after_prefilter_last//"?") \(.lines_examined_last//"?")"' "$rs" 2>/dev/null) || true
    printf "  %-16s read=%s after_prefilter=%s examined=%s\n" "Lines last scan:" "${_lr:-?}" "${_lp:-?}" "${_le:-?}"
    # v1.209.3 — disk-backed spool pressure (written by the collector each cycle).
    # backpressure=1 means the collector is throttling on the total-dir cap; surface
    # it and escalate to a non-clean return even when the scan health itself is OK.
    local _spool_degraded=0 _ss="${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool.status"
    if [[ -r "$_ss" ]]; then
        local _sk _sv _sb=0 _scnt=0 _sbp=0 _spct=0 _sage=0
        while IFS='=' read -r _sk _sv; do case "$_sk" in
            total_bytes) _sb="$_sv" ;; file_count) _scnt="$_sv" ;;
            backpressure) _sbp="$_sv" ;; cap_pct) _spct="$_sv" ;; oldest_age_sec) _sage="$_sv" ;;
        esac; done < "$_ss"
        if [[ "${_sbp:-0}" == "1" ]]; then
            printf "  %-16s %s bytes / %s files / %s%% of cap  ⚠ BACKPRESSURE (collector throttled)\n" "Spool:" "${_sb:-0}" "${_scnt:-0}" "${_spct:-0}"
            _spool_degraded=1
        else
            printf "  %-16s %s bytes / %s files / %s%% of cap (oldest %ss)\n" "Spool:" "${_sb:-0}" "${_scnt:-0}" "${_spct:-0}" "${_sage:-0}"
        fi
    fi
    if declare -F nftban_botscan_advisory >/dev/null 2>&1; then echo ""; echo "  $(nftban_botscan_advisory)"; fi
    case "$hs" in
        OK_*|DISABLED_BY_CONFIG) [[ "$_spool_degraded" == "1" ]] && return 1; return 0 ;;
        ERROR_*) return 2 ;;
        *) return 1 ;;   # WARN_*/DEGRADED_* are visible non-clean states
    esac
}

# =============================================================================
# COMMAND: posture
# =============================================================================

nftban_health_cmd_posture() {
    # Check security posture (low noise, limited scope - NOT audit replacement)
    # Args: none
    # Checks: SSH config, sudoers basics, systemd hardening, config integrity,
    #         MAC, time synchronization (v1.239)

    echo ""
    echo "Security Posture Check"
    echo "─────────────────────────────────────────"
    echo "  (Low noise, limited scope - not an audit replacement)"
    echo ""

    local warnings=0
    # ⛔ UNKNOWN IS A WARNING, NEVER OK. Same rule as the existing security checks
    # (nftban_health_checks_security.sh:1190-1191): an unmeasured control is not a
    # passing control. `unknowns` makes unreadable sources visible in the summary
    # instead of silently inflating "checks passed".
    local unknowns=0
    local _POSTURE_UNKNOWN="__NFTBAN_UNKNOWN__"
    local total_checks=0

    # Load posture collection if available
    if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_report_data.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/lib/nftban_report_data.sh" 2>/dev/null || true
    fi

    # ───────────────────────────────────────────────────────────────────────
    # 1. SSH CONFIGURATION BASICS
    # ───────────────────────────────────────────────────────────────────────
    echo "SSH Configuration"
    echo "  ─────────────────────────────────────"

    # v1.150 (15.5): resolve the EFFECTIVE sshd posture. Drop-in overrides live
    # in /etc/ssh/sshd_config.d/*.conf and can flip the main file's values.
    # Prefer `sshd -T` (authoritative merged config, root-only); otherwise merge
    # the main file with the drop-ins (last matching value wins, lexical order).
    # Case-insensitive directive match, matching sshd.
    #
    # ⛔ READ FAILURE != DIRECTIVE ABSENT. When a config source IS readable and the
    # directive simply is not present, sshd's own default applies and "yes" is a
    # TRUE answer. When NO source could be read at all, the value is not known and
    # this returns the UNKNOWN sentinel. Printing "yes" for an unread file states a
    # fact the system does not have.
    # Renders one posture row whose source could not be read. Counts as a warning
    # AND as an unknown, so the summary can never call it a pass.
    _posture_unknown_row() {
        printf "  %-28s ❔ UNKNOWN: %s\n" "$1" "$2"
        ((unknowns++)) || true
        ((warnings++)) || true
    }

    _ssh_effective_directive() {
        local directive="$1" main_config="$2" value="" _read_any=false
        if [[ "${EUID:-$(id -u)}" -eq 0 ]] && command -v sshd >/dev/null 2>&1; then
            local teff
            teff=$(sshd -T 2>/dev/null | awk -v d="$directive" 'tolower($1)==d {print $2; exit}')
            if [[ -n "$teff" ]]; then
                echo "$teff"
                return 0
            fi
        fi
        local f match
        # Drop-in directory is overridable ONLY so this resolver can be exercised
        # hermetically; production default is unchanged. A root test cannot prove
        # unreadability with chmod (DAC_OVERRIDE), so the test supplies a directory
        # that contains no readable source instead.
        for f in "$main_config" "${NFTBAN_SSHD_CONFIG_D:-/etc/ssh/sshd_config.d}"/*.conf; do
            [[ -f "$f" ]] || continue
            # readability is the discriminator, not existence
            [[ -r "$f" ]] || continue
            _read_any=true
            match=$(grep -iE "^[[:space:]]*${directive}[[:space:]]" "$f" 2>/dev/null | awk '{print $2}' | tail -n1)
            [[ -n "$match" ]] && value="$match"
        done
        if [[ -n "$value" ]]; then
            echo "$value"
        elif [[ "$_read_any" == true ]]; then
            echo "yes"          # read succeeded, directive absent -> sshd default
        else
            echo "$_POSTURE_UNKNOWN"
        fi
    }

    local ssh_config="/etc/ssh/sshd_config"
    if [[ -f "$ssh_config" ]]; then
        # v1.19.20 FIX
        ((total_checks++)) || true
        # PasswordAuthentication
        local pass_auth
        pass_auth=$(_ssh_effective_directive "passwordauthentication" "$ssh_config")
        if [[ "$pass_auth" == "$_POSTURE_UNKNOWN" ]]; then
            _posture_unknown_row "PasswordAuthentication" "no readable sshd config source"
        elif [[ "$pass_auth" == "no" ]]; then
            printf "  %-28s ✅ Disabled (key-only)\n" "PasswordAuthentication"
        else
            printf "  %-28s ⚠️  Enabled (consider disabling)\n" "PasswordAuthentication"
            # v1.19.20 FIX
            ((warnings++)) || true
        fi

        # v1.19.20 FIX
        ((total_checks++)) || true
        # PermitRootLogin
        local root_login
        root_login=$(_ssh_effective_directive "permitrootlogin" "$ssh_config")
        if [[ "$root_login" == "$_POSTURE_UNKNOWN" ]]; then
            _posture_unknown_row "PermitRootLogin" "no readable sshd config source"
        elif [[ "$root_login" == "no" || "$root_login" == "prohibit-password" ]]; then
            printf "  %-28s ✅ %s\n" "PermitRootLogin" "$root_login"
        else
            printf "  %-28s ⚠️  %s (consider 'no' or 'prohibit-password')\n" "PermitRootLogin" "$root_login"
            # v1.19.20 FIX
            ((warnings++)) || true
        fi

        # v1.19.20 FIX
        ((total_checks++)) || true
        # X11Forwarding
        local x11_fwd
        x11_fwd=$(_ssh_effective_directive "x11forwarding" "$ssh_config")
        if [[ "$x11_fwd" == "$_POSTURE_UNKNOWN" ]]; then
            _posture_unknown_row "X11Forwarding" "no readable sshd config source"
        elif [[ "$x11_fwd" == "no" ]]; then
            printf "  %-28s ✅ Disabled\n" "X11Forwarding"
        else
            printf "  %-28s ℹ️  Enabled (minor risk)\n" "X11Forwarding"
        fi
    else
        printf "  %-28s ⚠️  Config not found\n" "sshd_config"
        # v1.19.20 FIX
        ((warnings++)) || true
    fi
    echo ""

    # ───────────────────────────────────────────────────────────────────────
    # 2. SUDOERS BASICS
    # ───────────────────────────────────────────────────────────────────────
    echo "Sudoers Configuration"
    echo "  ─────────────────────────────────────"

    local sudoers_dir="${NFTBAN_POSTURE_SUDOERS_DIR:-/etc/sudoers.d}"
    # ⛔ v1.229.3 P0-1 CORRECTION — PROVEN ON THE INSTALLED DEB RUNTIME.
    #
    #   DIRECTORY EXISTS + CANNOT ENUMERATE/SEARCH  =  OBSERVATION_FAILED  =  UNKNOWN
    #
    # The per-file readability guard below CANNOT RUN when directory enumeration itself
    # is unavailable: the glob expands to nothing, the loop body never executes, the
    # unreadable counter stays 0, and the block fell through to "No risky NOPASSWD
    # patterns" — a clean verdict derived from a directory that was never read.
    #
    # Witnessed on lab2 as the nftban service identity (/etc/sudoers.d is 0750 root:root):
    #     test -d -> TRUE · test -r -> FALSE · glob -> 0 entries · rendered ✅ clean
    #
    # ⛔ GLOB RETURNED ZERO FILES != ZERO RISKY SUDOERS FILES.
    #
    # Both -r AND -x are required: read grants enumeration, search grants stat/inspection
    # of the entries. Missing either makes the directory unobservable.
    # ⛔ Absent-directory semantics are deliberately UNCHANGED — the reproduced defect is
    # specifically EXISTS + UNOBSERVABLE, and widening it here would be scope creep.
    if [[ -d "$sudoers_dir" ]] && { [[ ! -r "$sudoers_dir" ]] || [[ ! -x "$sudoers_dir" ]]; }; then
        ((total_checks++)) || true
        _posture_unknown_row "Sudoers" "$sudoers_dir exists but is not enumerable — NOPASSWD not verified"
    elif [[ -d "$sudoers_dir" ]]; then
        # v1.19.20 FIX
        ((total_checks++)) || true
        local risky_count=0
        local sudoers_unreadable=0
        local nftban_sudoers_ok=false

        for sfile in "$sudoers_dir"/*; do
            [[ -f "$sfile" ]] || continue
            local sname
            sname=$(basename "$sfile")

            # NFTBan's own sudoers file is expected
            if [[ "$sname" == "nftban" ]]; then
                nftban_sudoers_ok=true
                continue
            fi

            # Skip backup files
            [[ "$sname" == *~ ]] && continue
            [[ "$sname" == *.bak ]] && continue

            # ⛔ UNREADABLE != CLEAN. Without this, a non-root run cannot read the
            # sudoers drop-ins, grep fails silently, risky_count stays 0 and the row
            # prints "No risky NOPASSWD patterns" — a definite negative from a read
            # that never happened. This is the worst of the seven sites because the
            # non-root path is the DEFAULT invocation.
            if [[ ! -r "$sfile" ]]; then
                ((sudoers_unreadable++)) || true
                continue
            fi
            # Flag ALL NOPASSWD (risky)
            if grep -qE "NOPASSWD:\s*ALL" "$sfile" 2>/dev/null; then
                printf "  %-28s ⚠️  %s has ALL NOPASSWD\n" "Sudoers" "$sname"
                # v1.19.20 FIX
                ((risky_count++)) || true
            fi
        done

        if [[ ${sudoers_unreadable:-0} -gt 0 ]]; then
            _posture_unknown_row "Sudoers" "${sudoers_unreadable} file(s) unreadable — NOPASSWD not verified"
        elif [[ $risky_count -eq 0 ]]; then
            printf "  %-28s ✅ No risky NOPASSWD patterns\n" "Sudoers"
        else
            ((warnings += risky_count))
        fi

        if [[ "$nftban_sudoers_ok" == true ]]; then
            printf "  %-28s ✅ Present (scoped)\n" "NFTBan sudoers"
        fi
    else
        printf "  %-28s ℹ️  /etc/sudoers.d not found\n" "Sudoers"
    fi
    echo ""

    # ───────────────────────────────────────────────────────────────────────
    # 3. SYSTEMD SERVICE HARDENING
    # ───────────────────────────────────────────────────────────────────────
    echo "Systemd Service Hardening"
    echo "  ─────────────────────────────────────"

    local hardening_checks=("NoNewPrivileges" "PrivateTmp" "ProtectSystem")
    local systemd_found=false

    for unit_dir in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
        [[ -d "$unit_dir" ]] || continue
        for svc in "$unit_dir"/nftban*.service; do
            [[ -f "$svc" ]] || continue
            systemd_found=true
            local svc_name
            svc_name=$(basename "$svc" .service)
            local hardened=0
            local total=${#hardening_checks[@]}

            for check in "${hardening_checks[@]}"; do
                if grep -qE "^${check}=(true|yes|strict|full)" "$svc" 2>/dev/null; then
                    # v1.19.20 FIX
                    ((hardened++)) || true
                fi
            done

            # v1.19.20 FIX
            ((total_checks++)) || true
            if [[ $hardened -eq $total ]]; then
                printf "  %-28s ✅ %d/%d hardening options\n" "$svc_name" "$hardened" "$total"
            elif [[ $hardened -gt 0 ]]; then
                printf "  %-28s ℹ️  %d/%d hardening options\n" "$svc_name" "$hardened" "$total"
            else
                printf "  %-28s ⚠️  No hardening options\n" "$svc_name"
                # v1.19.20 FIX
                ((warnings++)) || true
            fi
        done
        [[ "$systemd_found" == true ]] && break || true
    done

    [[ "$systemd_found" != true ]] && printf "  %-28s ℹ️  No NFTBan services found\n" "Services"
    echo ""

    # ───────────────────────────────────────────────────────────────────────
    # 4. CONFIG INTEGRITY
    # ───────────────────────────────────────────────────────────────────────
    echo "Config Integrity"
    echo "  ─────────────────────────────────────"

    local conf_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local integrity_file="${conf_dir}/.config_checksums"

    # v1.19.20 FIX
    ((total_checks++)) || true
    if [[ -f "$integrity_file" ]]; then
        local drift_count=0
        local checked_count=0

        while IFS=' ' read -r stored_hash fpath; do
            [[ -z "$fpath" ]] && continue
            [[ "$fpath" == "#"* ]] && continue
            [[ -f "$fpath" ]] || continue
            # v1.19.20 FIX
            ((checked_count++)) || true
            local current_hash
            current_hash=$(sha256sum "$fpath" 2>/dev/null | cut -d' ' -f1 || echo "")
            if [[ -n "$current_hash" && "$current_hash" != "$stored_hash" ]]; then
                # v1.19.20 FIX
                ((drift_count++)) || true
            fi
        done < "$integrity_file"

        if [[ $checked_count -eq 0 ]]; then
            # ⛔ ZERO VERIFIED != VERIFIED ZERO DRIFT. An unreadable or empty manifest
            # produced "✅ 0 files verified" — a green row proving nothing was checked.
            _posture_unknown_row "Config integrity" "manifest yielded no readable files — integrity NOT verified"
        elif [[ $drift_count -eq 0 ]]; then
            printf "  %-28s ✅ %d files verified\n" "Config integrity" "$checked_count"
        else
            printf "  %-28s ⚠️  %d file(s) modified since install\n" "Config integrity" "$drift_count"
            # v1.19.20 FIX
            ((warnings++)) || true
        fi
    else
        printf "  %-28s ℹ️  Checksums not available\n" "Config integrity"
    fi
    echo ""

    # ───────────────────────────────────────────────────────────────────────
    # 5. MAC POSTURE (AppArmor / SELinux) — v1.158
    # ───────────────────────────────────────────────────────────────────────
    # Read-only, non-root-graceful, distro-aware. WARN is advisory only (feeds
    # `warnings`, never `issues`) so health does not fail solely because a MAC
    # profile is missing/not-enforcing. The detection helper lives in
    # nftban_report_data.sh (sourced above when available).
    echo "Mandatory Access Control (MAC)"
    echo "  ─────────────────────────────────────"
    if declare -f _nftban_mac_posture >/dev/null 2>&1; then
        ((total_checks++)) || true
        local _mac_line _mac_system _mac_verdict _mac_mode _mac_summary _mac_detail
        # ⛔ HELPER FAILURE != MAC NOT APPLICABLE. The old fallback turned an error
        # (including the non-root case) into a silent informational "not applicable".
        if ! _mac_line=$(_nftban_mac_posture 2>/dev/null); then
            _mac_line="none|UNKNOWN|n/a|MAC posture could not be determined|"
        fi
        IFS='|' read -r _mac_system _mac_verdict _mac_mode _mac_summary _mac_detail <<<"$_mac_line"
        case "$_mac_verdict" in
            PASS)
                printf "  %-28s ✅ %s\n" "MAC profile" "$_mac_summary"
                [[ -n "$_mac_detail" ]] && printf "      %s\n" "$_mac_detail"
                ;;
            WARN)
                printf "  %-28s ⚠️  %s\n" "MAC profile" "$_mac_summary"
                [[ -n "$_mac_detail" ]] && printf "      FIX: %s\n" "$_mac_detail"
                ((warnings++)) || true
                ;;
            UNKNOWN)
                _posture_unknown_row "MAC profile" "$_mac_summary"
                ;;
            *)  # INFO / N/A — not applicable on this host; never a warning
                printf "  %-28s ℹ️  %s\n" "MAC profile" "$_mac_summary"
                [[ -n "$_mac_detail" ]] && printf "      %s\n" "$_mac_detail"
                ;;
        esac
    else
        printf "  %-28s ℹ️  %s\n" "MAC profile" "MAC detection unavailable"
    fi
    echo ""

    # ───────────────────────────────────────────────────────────────────────
    # 6. TIME SYNCHRONIZATION — v1.239
    # ───────────────────────────────────────────────────────────────────────
    # Read-only (timedatectl / systemctl is-active / chronyc tracking, each
    # bounded). NOT synchronized = advisory; unreadable = UNKNOWN row.
    echo "Time Synchronization"
    echo "  ─────────────────────────────────────"
    if declare -f _nftban_time_posture >/dev/null 2>&1; then
        local _t_line _t_sync _t_service _t_unit _t_ntp _t_offset
        _t_line=$(_nftban_time_posture 2>/dev/null) || _t_line="unknown|unknown|||"
        IFS='|' read -r _t_sync _t_service _t_unit _t_ntp _t_offset <<<"$_t_line"
        case "$_t_sync" in
            yes)
                ((total_checks++)) || true
                printf "  %-28s ✅ synchronized (service: %s)\n" "Clock sync" "$_t_service"
                [[ -n "$_t_offset" ]] && printf "      Offset: %s s (chronyc tracking)\n" "$_t_offset"
                ;;
            no)
                ((total_checks++)) || true
                printf "  %-28s ⚠️  NOT synchronized (service: %s, NTP enabled: %s)\n" "Clock sync" "$_t_service" "$_t_ntp"
                printf "      Next: %s\n" "$(_nftban_time_hint "$_t_unit")"
                ((warnings++)) || true
                ;;
            *)
                # Not via _posture_unknown_row: that helper counts a warning and
                # triggers the "re-run with privileges" note, which does not
                # apply here (timedatectl needs no privileges). UNKNOWN is shown,
                # never OK, and not counted, the same as the status line.
                printf "  %-28s ❔ UNKNOWN: %s\n" "Clock sync" "sync state not readable (timedatectl unavailable or no answer)"
                printf "      Next: %s\n" "timedatectl status"
                ;;
        esac
    else
        printf "  %-28s ℹ️  %s\n" "Clock sync" "time sync detection unavailable"
    fi
    echo ""

    # ───────────────────────────────────────────────────────────────────────
    # SUMMARY
    # ───────────────────────────────────────────────────────────────────────
    echo "─────────────────────────────────────────"
    # ⛔ "$total_checks checks passed" was a COUNT OF CHECKS RUN, not of checks that
    # passed, so an unreadable source inflated the pass count. The summary now
    # reports observed vs unknown separately and can never describe an unmeasured
    # control as passing.
    #
    # The former `issues`/`return 2` branch was DEAD: `issues` is declared in this
    # function and never incremented (the increments elsewhere in this file belong
    # to a different function). It has been removed rather than left as an
    # unreachable severity tier implying an escalation path that does not exist.
    local _observed=$(( total_checks - unknowns ))
    if [[ $warnings -eq 0 ]]; then
        echo "  Status: ✅ OK ($_observed of $total_checks checks observed and passed)"
        echo ""
        echo "  Note: This is a basic posture check, not a security audit."
        echo "  For comprehensive auditing, use dedicated tools like:"
        echo "    - lynis audit system"
        echo "    - oscap xccdf eval"
        return 0
    fi
    if [[ $unknowns -gt 0 ]]; then
        echo "  Status: ⚠️  $warnings advisory finding(s), including $unknowns UNKNOWN"
        echo ""
        echo "  ❔ UNKNOWN means the source could not be read, NOT that the control"
        echo "     is absent and NOT that it is fine. Re-run with sufficient"
        echo "     privileges to resolve these rows."
    else
        echo "  Status: ⚠️  $warnings advisory finding(s)"
        echo ""
        echo "  These are recommendations, not critical issues."
        echo "  Review and address as appropriate for your environment."
    fi
    return 1
}

# =============================================================================
# HTTP BOT GUARD HEALTH CHECK (v1.21.0)
# =============================================================================

nftban_health_cmd_botguard() {
    # Standalone botguard health check (nftban health botguard)
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local botguard_conf="$config_dir/conf.d/botguard/main.conf"
    local allowed_conf="$config_dir/conf.d/botguard/allowed_crawlers.conf"
    local denied_conf="$config_dir/conf.d/botguard/denied_crawlers.conf"
    local botguard_data="${NFTBAN_DATA_DIR:-/var/lib/nftban}/botguard"
    local botguard_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/botguard"

    local issues=0
    local warnings=0

    echo "=== HTTP Bot Guard Health Check ==="
    echo ""

    # Config file
    if [[ -f "$botguard_conf" ]]; then
        echo "  Config:              ✅ $botguard_conf"
    else
        echo "  Config:              ❌ Missing: $botguard_conf"
        ((issues++)) || true
    fi

    # Allowed crawlers
    if [[ -f "$allowed_conf" ]]; then
        local count
        count=$(grep -c -v '^#\|^$' "$allowed_conf" 2>/dev/null || true)
        count=${count:-0}
        echo "  Allowed crawlers:    ✅ $allowed_conf ($count entries)"
    else
        echo "  Allowed crawlers:    ⚠️  Missing: $allowed_conf"
        ((warnings++)) || true
    fi

    # Denied crawlers
    if [[ -f "$denied_conf" ]]; then
        local count
        count=$(grep -c -v '^#\|^$' "$denied_conf" 2>/dev/null || true)
        count=${count:-0}
        echo "  Denied crawlers:     ✅ $denied_conf ($count entries)"
    else
        echo "  Denied crawlers:     ⚠️  Missing: $denied_conf"
        ((warnings++)) || true
    fi

    # Data directory
    if [[ -d "$botguard_data" ]]; then
        local owner
        owner=$(stat -c '%U:%G' "$botguard_data" 2>/dev/null || echo "unknown")
        local mode
        mode=$(stat -c '%a' "$botguard_data" 2>/dev/null || echo "unknown")
        if [[ "$owner" == "nftban:nftban" && "$mode" == "750" ]]; then
            echo "  Data dir:            ✅ $botguard_data ($owner $mode)"
        else
            echo "  Data dir:            ⚠️  $botguard_data (owner=$owner mode=$mode, expected nftban:nftban 750)"
            echo "                       FIX: chown nftban:nftban $botguard_data && chmod 750 $botguard_data"
            ((warnings++)) || true
        fi
    else
        echo "  Data dir:            ❌ Missing: $botguard_data"
        echo "                       FIX: mkdir -p $botguard_data && chown nftban:nftban $botguard_data && chmod 750 $botguard_data"
        ((issues++)) || true
    fi

    # Log directory
    if [[ -d "$botguard_log" ]]; then
        local owner
        owner=$(stat -c '%U:%G' "$botguard_log" 2>/dev/null || echo "unknown")
        local mode
        mode=$(stat -c '%a' "$botguard_log" 2>/dev/null || echo "unknown")
        if [[ "$owner" == "nftban:nftban" && "$mode" == "750" ]]; then
            echo "  Log dir:             ✅ $botguard_log ($owner $mode)"
        else
            echo "  Log dir:             ⚠️  $botguard_log (owner=$owner mode=$mode, expected nftban:nftban 750)"
            echo "                       FIX: chown nftban:nftban $botguard_log && chmod 750 $botguard_log"
            ((warnings++)) || true
        fi
    else
        echo "  Log dir:             ❌ Missing: $botguard_log"
        echo "                       FIX: mkdir -p $botguard_log && chown nftban:nftban $botguard_log && chmod 750 $botguard_log"
        ((issues++)) || true
    fi

    # Log files
    if [[ -f "$botguard_log/botguard.log" ]]; then
        echo "  Log file:            ✅ $botguard_log/botguard.log"
    else
        echo "  Log file:            ⚠️  Not yet created (starts on first daemon run)"
        ((warnings++)) || true
    fi

    echo ""

    # Enabled status
    local enabled="false"
    # v1.238 D1/D2: the shared module rule (module_authority.sh) — was first-line, "true" only, no central.
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        nftban_module_effective_enabled botguard >/dev/null 2>&1 && enabled="true"
    fi

    if [[ "$enabled" == "true" ]]; then
        echo "  Module status:       ✅ ENABLED"

        # Check nft sets when enabled
        if nft list set ip nftban http_bot_suspect &>/dev/null 2>&1; then
            echo "  IPv4 suspect set:    ✅ Present"
        else
            echo "  IPv4 suspect set:    ❌ Not found in nftables"
            echo "                       FIX: systemctl restart nftband"
            ((issues++)) || true
        fi

        if nft list set ip6 nftban http_bot_suspect6 &>/dev/null 2>&1; then
            echo "  IPv6 suspect set:    ✅ Present"
        else
            echo "  IPv6 suspect set:    ❌ Not found in nftables"
            echo "                       FIX: systemctl restart nftband"
            ((issues++)) || true
        fi

        # Check daemon running
        if systemctl is-active nftband &>/dev/null; then
            echo "  Daemon:              ✅ Running"
        else
            echo "  Daemon:              ❌ Not running"
            echo "                       FIX: systemctl start nftband"
            ((issues++)) || true
        fi
    else
        echo "  Module status:       ⚠️  DISABLED"
        echo "                       Enable: nftban botguard enable"
    fi

    # v1.191 8B inc6B2 — bounded TEMPORARY decision-cache diagnostic (read-only, aggregate, no
    # per-IP, no schema/install_state/counter impact). WARN only when ENABLED and the explain
    # path is unavailable/degraded; omitted entirely when DISABLED (never WARN while disabled).
    # An EMPTY temporary cache is NOT a warning (the probe still reports available). Durable
    # nft-set checks remain the authority — this never implies unprotected.
    if ! declare -f nftban_botguard_health_cache_diag >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
        # shellcheck source=/dev/null
        [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" 2>/dev/null || true
    fi
    if declare -f nftban_botguard_health_cache_diag >/dev/null 2>&1; then
        local _bg_diag
        _bg_diag=$(nftban_botguard_health_cache_diag "$enabled" 2>/dev/null || true)
        if [[ -n "$_bg_diag" ]]; then
            if [[ "$_bg_diag" == WARN:* ]]; then
                echo "  Temp cache diag:     ⚠️  ${_bg_diag#WARN: }"
                ((warnings++)) || true
            else
                echo "  Temp cache diag:     ✅ ${_bg_diag#INFO: }"
            fi
        fi
    fi

    echo ""

    # Summary
    if [[ $issues -gt 0 ]]; then
        echo "  Result: ❌ $issues error(s), $warnings warning(s)"
        return 2
    elif [[ $warnings -gt 0 ]]; then
        echo "  Result: ⚠️  $warnings warning(s)"
        return 1
    else
        echo "  Result: ✅ OK"
        return 0
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f _nftban_health_conflicts_scan _nftban_health_conflicts_rc _nftban_health_conflicts_verdict_box
export -f nftban_health_cmd_conflicts
export -f nftban_health_cmd_config
export -f nftban_health_cmd_rbl
export -f nftban_health_cmd_botscan
export -f nftban_health_cmd_botguard
export -f nftban_health_cmd_posture
