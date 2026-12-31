#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="service_control" meta:type="lib" meta:version="1.48.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Centralized service control for enable/disable NFTBan and subsystems"
# meta:inventory.files=""
# meta:inventory.binaries="systemctl,nftban,nftban-core,awk"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units="nftables.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"

set -Eeuo pipefail

# Guard against multiple sourcing (C4 fix: unique guard name to avoid collision with nftban_service_control.sh)
# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${_NFTBAN_SVC_CONTROL_LOADED:-}" ]] \
    && declare -F nftban_activation_steps >/dev/null && return 0
[[ -n "${_NFTBAN_SVC_CONTROL_LOADED:-}" ]] || readonly _NFTBAN_SVC_CONTROL_LOADED=1

# v1.236: direct nft writes go through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/nft_writers.sh"

# =============================================================================
# CONFIGURATION
# =============================================================================

# Bootstrap config path (nftban.conf will make it readonly)
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"

# Load main configuration (sets readonly paths, service names)
source "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || true
NFTBAN_SERVICES_CONF="${NFTBAN_CONFIG_DIR}/conf.d/services.conf"
NFTBAN_SERVICES_LOCAL="${NFTBAN_CONFIG_DIR}/conf.d/services.conf.local"

# v1.229.13 Lane 2B-1a: bounded non-whitespace predicate.
# Loaded soft, matching this file's existing tolerance for an absent lib file
# (every source here is already wrapped in a presence test). The fallback body is
# BYTE-IDENTICAL to the canonical definition in lib/shell_predicates.sh, so an
# absent helper degrades to nothing at all. Without the fallback an absent helper
# would return 127, and a readable ruleset would be silently reported UNKNOWN --
# the exact false-negative class this file exists to prevent.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }


# Load services config
_nftban_load_services_config() {
    # Load base config
    if [[ -f "$NFTBAN_SERVICES_CONF" ]]; then
        # shellcheck source=/dev/null
        source "$NFTBAN_SERVICES_CONF" || true
    fi

    # Load local overrides
    if [[ -f "$NFTBAN_SERVICES_LOCAL" ]]; then
        # shellcheck source=/dev/null
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "$NFTBAN_SERVICES_LOCAL"
    fi
}

# =============================================================================
# MASTER SWITCH FUNCTIONS
# =============================================================================

# v1.235 R-DEC (owner 2026-10-06): the kernel parameter nftban=disabled is a REAL
# per-boot emergency bypass. It never changes NFTBAN_ENABLED and never touches
# foreign rules; no NFTBan loader, daemon, timer or recovery path may override it.
# Boot side: nftban-boot-bypass.service (bind-mounts the inert projection before
# nftables.service) + ConditionKernelCommandLine=!nftban=disabled on every NFTBan
# unit. CLI side: this function, called by every rule-loading verb.
# Exact word match: the command line is split on spaces (IFS is pinned because
# callers run under IFS=$'\n\t', which would not split it).
nftban_emergency_bypass_active() {
    local -a _w=()
    local _x
    IFS=' ' read -r -a _w < /proc/cmdline 2>/dev/null || return 1
    for _x in "${_w[@]}"; do
        [[ "$_x" == "nftban=disabled" ]] && return 0
    done
    return 1
}

# nftban_refuse_under_bypass <action>: rc 1 + message when the bypass is active.
nftban_refuse_under_bypass() {
    nftban_emergency_bypass_active || return 0
    echo "REFUSED: $1 — EMERGENCY BYPASS ACTIVE for this boot (kernel parameter nftban=disabled)." >&2
    echo "  NFTBan loads no rules during this boot. The stored choice is unchanged;" >&2
    echo "  reboot without nftban=disabled to return to it." >&2
    return 1
}

# >>> NFTBAN_ENABLED reader (v1.235 K2, owner 2026-10-08) >>>
# The ONE meaning of NFTBAN_ENABLED, POSIX sh so the SAME text also runs in the DEB preinst / RPM
# %pre. ONE SOURCE: this block in lib/nftban_immutable_owned.sh (inlined into the package
# scripts); build/generate-immutable-owned-blocks.sh writes it into lib/service_control.sh and
# helpers/nftban-boot-early.sh and its --check (CI) fails on any divergence. The Go twin is
# configloader.ParseSwitch / MasterSwitch. Cases: scripts/ci/data/master-switch-cases.tsv.
_nftban_switch_word() {  # <declared value> -> on | off | invalid
    _nsw_v=$1
    _nsw_v=${_nsw_v#"${_nsw_v%%[![:space:]]*}"}; _nsw_v=${_nsw_v%"${_nsw_v##*[![:space:]]}"}
    case $_nsw_v in
        \"*|\'*)
            _nsw_q=${_nsw_v%"${_nsw_v#?}"}; _nsw_v=${_nsw_v#?}
            case $_nsw_v in *"$_nsw_q"*) _nsw_v=${_nsw_v%%"$_nsw_q"*} ;; *) echo invalid; return 0 ;; esac ;;
        *[[:space:]]*)
            # an unquoted value ends at whitespace followed by "#" (a trailing comment)
            _nsw_t=${_nsw_v%%[[:space:]]*}; _nsw_r=${_nsw_v#"$_nsw_t"}
            _nsw_r=${_nsw_r#"${_nsw_r%%[![:space:]]*}"}
            case $_nsw_r in \#*) _nsw_v=$_nsw_t ;; esac ;;
    esac
    _nsw_v=${_nsw_v#"${_nsw_v%%[![:space:]]*}"}; _nsw_v=${_nsw_v%"${_nsw_v##*[![:space:]]}"}
    case $_nsw_v in
        [Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|1|[Oo][Nn]) echo on ;;
        [Ff][Aa][Ll][Ss][Ee]|[Nn][Oo]|0|[Oo][Ff][Ff]) echo off ;;
        *) echo invalid ;;
    esac
}
# _nftban_switch_state_files <file>... : the STORED choice from these files (last declaration
# wins; absent key = the documented default, on). Prints "on", "off",
# "invalid<TAB><value><TAB><file>" or "unknown<TAB><TAB><file>" (K2-c: a file that EXISTS but is
# not a regular file, or whose READ fails, is UNKNOWN and wins: the choice was not read). The
# read itself is the authority (owner 2026-10-08): a permission bit or test -r does not prove
# that this process (root included) can read the file; cat's exit status does.
_nftban_switch_state_files() {
    _nss_st=on; _nss_raw=; _nss_file=; _nss_unread=
    for _nss_f in "$@"; do
        [ -e "$_nss_f" ] || [ -L "$_nss_f" ] || continue
        if [ ! -f "$_nss_f" ]; then _nss_unread=$_nss_f; continue; fi
        if ! _nss_c=$(cat -- "$_nss_f" 2>/dev/null); then _nss_unread=$_nss_f; continue; fi
        while IFS= read -r _nss_l || [ -n "$_nss_l" ]; do
            _nss_l=${_nss_l#"${_nss_l%%[![:space:]]*}"}
            case $_nss_l in
                NFTBAN_ENABLED=*) _nss_raw=${_nss_l#NFTBAN_ENABLED=}; _nss_file=$_nss_f
                                  _nss_st=$(_nftban_switch_word "$_nss_raw") ;;
            esac
        done <<_NFTBAN_SWITCH_EOF_
$_nss_c
_NFTBAN_SWITCH_EOF_
    done
    if [ -n "$_nss_unread" ]; then printf 'unknown\t\t%s\n' "$_nss_unread"
    elif [ "$_nss_st" = invalid ]; then printf 'invalid\t%s\t%s\n' "$_nss_raw" "$_nss_file"
    else printf '%s\n' "$_nss_st"; fi
}
# <<< NFTBAN_ENABLED reader <<<

# nftban_master_switch_state: the STORED choice only (no kernel parameter). Reads NFTBAN_ENABLED
# from services.conf then services.conf.local (last declaration wins); an ABSENT key keeps the
# documented default (on). Prints "on", "off", "invalid<TAB><value><TAB><file>", or
# "unknown<TAB><TAB><file>" (K2-c, owner 2026-10-08): a file that EXISTS but cannot be read (or
# is not a regular file) is UNKNOWN, never "absent = on": the choice was not read, so nothing
# that depends on it may change. UNKNOWN wins over every declaration.
nftban_master_switch_state() {
    _nftban_switch_state_files "$NFTBAN_SERVICES_CONF" "$NFTBAN_SERVICES_LOCAL"
}

# The STORED choice only: rc 0 on, 1 off, 2 INVALID or UNKNOWN (never read as on or off).
nftban_master_switch_on() {
    case "$(nftban_master_switch_state)" in on) return 0 ;; off) return 1 ;; *) return 2 ;; esac
}

# nftban_master_switch_invalid_text: what is wrong with a choice that is neither on nor off,
# with its fix: "INVALID (NFTBAN_ENABLED=<value> in <file>: set it to true or false)" or
# "UNKNOWN (<file> exists but could not be read: make it a readable file)".
nftban_master_switch_invalid_text() {
    # Split on the TABs by expansion: `read` with IFS=$'\t' merges adjacent tabs (tab is IFS
    # whitespace), which loses an EMPTY value field ("invalid<TAB><TAB><file>", "unknown...").
    local s st raw file
    s="$(nftban_master_switch_state)"
    st="${s%%$'\t'*}"; s="${s#*$'\t'}"; raw="${s%%$'\t'*}"; file="${s#*$'\t'}"
    case "$st" in
        invalid) printf 'INVALID (NFTBAN_ENABLED=%s in %s: set it to true or false)\n' "$raw" "$file" ;;
        unknown) printf 'UNKNOWN (%s exists but could not be read: make it a readable file)\n' "$file" ;;
    esac
}

# Check if NFTBan is globally enabled
# Returns: 0 enabled, 1 disabled (stored choice off, or the per-boot bypass), 2 INVALID stored value
nftban_is_enabled() {
    nftban_emergency_bypass_active && return 1
    nftban_master_switch_on
}

# =============================================================================
# FIREWALL AUTHORITY (v1.235, owner 2026-10-10)
# =============================================================================
# May NFTBan write firewall rules on this host right now? The shell twin of the Go
# state.FirewallAuthority; both are held to scripts/ci/data/firewall-authority-cases.tsv.
# Order: bypass, master switch, install_state (absent/unreadable), UNINSTALL_*/RESTORE_*,
# FAILED_AUTHORITY_ABORT, live installer transaction, completed authorized transaction,
# interrupted transaction, FAILED_*/REBUILD_*, anything else. A recorded AUTHORITY counts
# only with a completed state or while the installer still holds its lock, so an abandoned
# or failed transaction never becomes a standing permission. Kernel lock table path:
NFTBAN_PROC_LOCKS="${NFTBAN_PROC_LOCKS:-/proc/locks}"

# _nftban_installer_lock_held <state dir>: the kernel lock table holds a FLOCK on
# installer.lock by the PID the file names. Never takes the lock (a probe would make a
# concurrent installer fail); a PID file alone is not a held lock.
_nftban_installer_lock_held() {
    local lf="$1/installer.lock" ino pid
    [[ -f "$lf" ]] || return 1
    ino=$(stat -c %i -- "$lf" 2>/dev/null) || return 1
    pid=$(cat -- "$lf" 2>/dev/null) || return 1
    [[ "$pid" =~ ^[[:space:]]*([0-9]+)[[:space:]]*$ ]] || return 1
    pid="${BASH_REMATCH[1]}"
    [[ -r "$NFTBAN_PROC_LOCKS" ]] || return 1
    # One awk pass (v1.240 BUG-SEARCH-BOTGUARD-EXPLAIN-EXCEEDS-2S-TIMEOUT): the bash loop with
    # a here-string per line cost ~50 us per lock (1 s at 20k locks on lab4), and installer.lock
    # stays on disk after every install, so every IPC request paid it on a host with many
    # locks. Same match, compared as strings: field 2 FLOCK, field 5 the PID, inode after the
    # last ':' of field 6.
    awk -v pid="$pid" -v ino="$ino" '
        NF >= 6 && $2 == "FLOCK" && ($5 "") == (pid "") {
            i = $6; sub(/.*:/, "", i)
            if ((i "") == (ino "")) { found = 1; exit }
        }
        END { exit !found }' "$NFTBAN_PROC_LOCKS" 2>/dev/null
}

# nftban_firewall_authority: prints "GRANTED|DENIED <reason> <detail>"; rc 0 granted, 1 denied.
nftban_firewall_authority() {
    local sd="${NFTBAN_STATE_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/state}" sw content line st="" auth="" detail ok=0
    if nftban_emergency_bypass_active; then
        echo "DENIED emergency-bypass kernel parameter nftban=disabled"; return 1
    fi
    sw="$(nftban_master_switch_state)"
    case "${sw%%$'\t'*}" in
        on) ;;
        off) echo "DENIED disabled NFTBAN_ENABLED=false"; return 1 ;;
        *) echo "DENIED switch-unusable $(nftban_master_switch_invalid_text)"; return 1 ;;
    esac
    if [[ ! -e "$sd/install_state" && ! -L "$sd/install_state" ]]; then
        echo "DENIED no-install-state $sd/install_state"; return 1
    fi
    if ! content=$(cat -- "$sd/install_state" 2>/dev/null); then
        echo "DENIED install-state-unreadable $sd/install_state"; return 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
        case "$line" in
            INSTALL_STATE=*) st="${line#INSTALL_STATE=}" ;;
            AUTHORITY=*)     auth="${line#AUTHORITY=}" ;;
        esac
    done <<< "$content"
    detail="INSTALL_STATE=$st AUTHORITY=$auth"
    # The installer's own "proceed" decisions; only ABORT refuses. AMBIGUOUS = NFTBan artifacts
    # in a partial state (an interrupted upgrade): its repair must not be refused.
    case "$auth" in FRESH|TAKEOVER|UPDATE|AMBIGUOUS) ok=1 ;; esac
    case "$st" in
        UNINSTALL_*|RESTORE_*)  echo "DENIED released $detail"; return 1 ;;
        FAILED_AUTHORITY_ABORT) echo "DENIED refused $detail"; return 1 ;;
    esac
    if _nftban_installer_lock_held "$sd"; then
        if [[ $ok -eq 1 ]]; then echo "GRANTED transaction $detail"; return 0; fi
        echo "DENIED no-authority-grant $detail"; return 1
    fi
    case "$st" in
        COMMITTED|APPLIED_UNVERIFIED|DEGRADED)
            if [[ $ok -eq 1 ]]; then echo "GRANTED authorized $detail"; return 0; fi
            echo "DENIED no-authority-grant $detail"; return 1 ;;
        FILES_INSTALLED|DETECT_COMPLETE|PREPARE_COMPLETE|SWITCH_COMPLETE|SERVICES_COMPLETE)
            echo "DENIED transaction-interrupted $detail"; return 1 ;;
        FAILED_*|REBUILD_*) echo "DENIED needs-repair $detail"; return 1 ;;
    esac
    echo "DENIED unknown-state $detail"; return 1
}

# nftban_new_bans_refused (v1.242, QA3-083): rc 0 and the reason when it is established that NFTBan may not
# write firewall rules here, so every new ban is refused. rc 1 when it may, and also when this account could
# not read the record or the switch: that is "not known", not a refusal.
nftban_new_bans_refused() {
    local a r sd="${NFTBAN_STATE_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/state}"
    a="$(nftban_firewall_authority)" && return 1
    r="${a#DENIED }"; r="${r%% *}"
    case "$r" in
        "$a"|install-state-unreadable) return 1 ;;
        switch-unusable)  [[ "$a" != "DENIED switch-unusable UNKNOWN "* ]] || return 1 ;;
        no-install-state) [[ $EUID -eq 0 || -x "$sd" ]] || return 1 ;;
    esac
    printf '%s' "$r"
}

# nftban_is_switched_off (v1.242): rc 0 when the administrator's choice is off (NFTBAN_ENABLED=false) and
# nftband does not run. No rules, no daemon and no timers are then the expected state, not a fault. A choice
# that is invalid or cannot be read is not "off".
nftban_is_switched_off() {
    [[ "$(nftban_master_switch_state)" == off* ]] || return 1
    ! systemctl is-active --quiet nftband.service >/dev/null 2>&1
}

# _nftban_authority_if_on: the authority as if the stored choice were on: enable switches it on.
_nftban_authority_if_on() {
    ( nftban_master_switch_state() { printf 'on\t\n'; }; nftban_firewall_authority ) || true
}

# nftban_activation_steps: prints the command(s) that activate NFTBan from the recorded state, one
# per line; rc 1 when 'nftban enable' cannot work yet, because the firewall rebuild it needs is refused
# in this state (v1.241: enable disabled the other firewall, failed, and named no way out).
# v1.242 (owner 2026-12-29): an installation that was refused beside another firewall needs only
# 'nftban enable', which has the authority recorded again. After a restore or an uninstall no command
# is known to be right, so none is printed (rc 1).
nftban_activation_steps() {
    local ins=/usr/lib/nftban/bin/nftban-installer cmd
    case "$(_nftban_authority_if_on)" in
        "DENIED needs-repair "*|"DENIED transaction-interrupted "*) cmd="$ins --repair" ;;
        "DENIED released "*) return 1 ;;
        *) echo "nftban enable"; return 0 ;;
    esac
    echo "$cmd"
    nftban_master_switch_on || echo "nftban enable"
    return 1
}

# nftban_released_text <detail>: what a RESTORE_* or UNINSTALL_* record means. The record is not reset.
nftban_released_text() {
    case "$1" in
        INSTALL_STATE=UNINSTALL_*) echo "  An uninstall of NFTBan was started or finished on this host ($1)." ;;
        "INSTALL_STATE=RESTORE_REFUSED "*|"INSTALL_STATE=RESTORE_INTENT_REQUIRED "*|"INSTALL_STATE=RESTORE_FAILED_EXECUTION "*)
            # Verified on v1.241.1 and v1.242: --repair ends COMMITTED; with NFTBan switched off it
            # says so, and 'nftban enable' is then the last step.
            echo "  A firewall restore was asked for on this host and did not run to its end ($1)."
            echo "  To let NFTBan manage the firewall again, from a root shell: /usr/lib/nftban/bin/nftban-installer --repair"
            nftban_master_switch_on || echo "  NFTBan is switched off, so after it: nftban enable"
            return 0 ;;
        *)  # Verified on DEB (v1.242) for RESTORE_EXECUTED, RESTORE_DEGRADED and RESTORE_FAILED_VERIFICATION:
            # the package step records "installed, not active"; then one 'nftban enable' activates NFTBan.
            echo "  A firewall restore was carried out on this host, and NFTBan gave up the firewall ($1)."
            echo "  The next update of the NFTBan package, or a reinstallation of the same version, records NFTBan as"
            echo "  installed and not active. After it, when no other firewall is active, as root: nftban enable" ;;
    esac
    echo "  'nftban enable' does not reset this record. What was done: /var/log/nftban/installer.log"
}

# nftban_refuse_without_authority <action>: rc 0 when authority is granted; otherwise rc 1
# and ONE operator message naming the state and the only way forward. Nothing is changed.
nftban_refuse_without_authority() {
    local out reason detail
    out="$(nftban_firewall_authority)" && return 0
    out="${out#DENIED }"; reason="${out%% *}"; detail="${out#* }"
    echo "REFUSED: $1 — NFTBan has no firewall authority on this host ($reason: $detail)." >&2
    case "$reason" in
        emergency-bypass)
            echo "  Emergency bypass for this boot; reboot without nftban=disabled to return to the stored choice." >&2 ;;
        disabled)
            echo "  NFTBan is DISABLED by the operator. Run 'nftban enable' to let NFTBan manage the firewall again." >&2 ;;
        switch-unusable)
            echo "  Fix NFTBAN_ENABLED in conf.d/services.conf(.local) first; nothing is changed until then." >&2 ;;
        refused)
            echo "  The installation was REFUSED firewall authority (another firewall was active)." >&2
            echo "  NFTBan does not change another firewall. See: nftban health conflicts. After you solved the conflict, as root: nftban enable" >&2 ;;
        no-authority-grant)
            echo "  This installation has no permission to manage the firewall yet. See: nftban health conflicts. Then, as root: nftban enable" >&2 ;;
        released)
            nftban_released_text "$detail" >&2 ;;
        transaction-interrupted|needs-repair)
            echo "  The last install/upgrade did not complete. Rules already in the kernel are kept; NFTBan makes" >&2
            echo "  no further changes until it is finished:" >&2
            echo "  $(if declare -F nftban_authority_way_out >/dev/null 2>&1; then nftban_authority_way_out; else echo "as root: /usr/lib/nftban/bin/nftban-installer --repair"; fi)" >&2 ;;
        *)
            echo "  No completed, authorized NFTBan installation is recorded. To repair it, as root: /usr/lib/nftban/bin/nftban-installer --repair" >&2 ;;
    esac
    return 1
}

# =============================================================================
# SERVICE-SPECIFIC CHECKS
# =============================================================================

# Check if a specific service is enabled in config
# Usage: nftban_service_is_enabled "nftables"
# Returns: 0 if enabled, 1 if disabled
nftban_service_is_enabled() {
    local service="$1"
    _nftban_load_services_config

    # Master switch overrides everything
    if ! nftban_is_enabled; then
        return 1
    fi

    case "$service" in
        nftables)
            [[ "${NFTABLES_ENABLED:-true}" == "true" ]]
            ;;
        suricata)
            [[ "${SURICATA_ENABLED:-true}" == "true" ]]
            ;;
        login|login_monitor)
            # Login uses its own config file
            local login_conf="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf"
            local login_local="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"

            # Default to true, check configs
            local enabled="true"
            if [[ -f "$login_conf" ]]; then
                # shellcheck source=/dev/null
                source "$login_conf" || true
                enabled="${NFTBAN_LOGIN_ALERT_ENABLED:-true}"
            fi
            if [[ -f "$login_local" ]]; then
                # shellcheck source=/dev/null
                _source_local "$login_local"
                enabled="${NFTBAN_LOGIN_ALERT_ENABLED:-$enabled}"
            fi
            [[ "$enabled" == "true" ]]
            ;;
        *)
            # Unknown service - assume enabled
            return 0
            ;;
    esac
}

# =============================================================================
# FIREWALL CONFLICT RESOLUTION
# =============================================================================

# Earlier firewalls (v1.241 row 1208, v1.242). An entry is "name:enabled|disabled:active", the state
# before this run; the list goes into the commit-confirm record, so that every rollback starts the
# same firewalls again. A bare name means enabled and active.
_NFTBAN_FW_DISABLED=()
_nftban_fw_start_command() { if [[ "$1" == ufw ]]; then echo "ufw enable"; else echo "systemctl enable --now $1"; fi; }

# _nftban_fw_active NAME: active | inactive | unknown. ufw translates its answer, hence LC_ALL=C.
_nftban_fw_active() {
    local st
    if [[ "$1" == ufw ]]; then
        st="$(LC_ALL=C ufw status 2>/dev/null)" || st=""
        case "$st" in *"Status: active"*) echo active ;; *"Status: inactive"*) echo inactive ;; *) echo unknown ;; esac
        return 0
    fi
    st="$(systemctl is-active "$1" 2>/dev/null)" || true
    case "$st" in active|activating|reloading|deactivating) echo active ;; inactive|failed) echo inactive ;; *) echo unknown ;; esac
}
_nftban_fw_enabled() {
    if [[ "$1" == ufw ]]; then [[ "$(_nftban_fw_active ufw)" == active ]]; return; fi
    [[ "$(systemctl is-enabled "$1" 2>/dev/null)" == enabled* ]]
}
# _nftban_fw_rules_loaded NAME: 0 when rules of this firewall are in the kernel.
_nftban_fw_rules_loaded() {
    local out
    case "$1" in
        firewalld) out="$(nft list tables 2>/dev/null)" || out=""
                   [[ $'\n'"$out"$'\n' == *$'\ntable inet firewalld\n'* ]] && return 0
                   out="$(iptables -S 2>/dev/null)" || out=""; [[ "$out" == *"-N IN_"* ]] ;;
        ufw)       out="$(iptables -S 2>/dev/null)" || out=""; [[ "$out" == *"-A INPUT -j ufw-"* ]] ;;
        ip6tables) out="$(ip6tables -S 2>/dev/null)" || out=""; [[ "$out" == *"-A "* ]] ;;
        *)         out="$(iptables -S 2>/dev/null)" || out=""; [[ "$out" == *"-A "* ]] ;;
    esac
}
_nftban_pending_firewall_advice() {
    local e
    echo "   If you do not confirm, the rollback removes the NFTBan rules and starts the earlier firewall again."
    echo "      Check it then. If it is not active, start it yourself:"
    for e in "${_NFTBAN_FW_DISABLED[@]}"; do echo "        $(_nftban_fw_start_command "${e%%:*}")"; done
}
# _nftban_restore_firewalls [--boot]: starts again every firewall in _NFTBAN_FW_DISABLED. "Restored" is
# said only when it is active and its rules are in the kernel. Returns 1 otherwise. --boot: the unit
# runs before the services of this boot, so the start is only requested there.
# shellcheck disable=SC2120  # commit_confirm.sh passes --boot (another file)
_nftban_restore_firewalls() {
    local e fw st rc=0 boot="${1:-}" tables
    for e in "${_NFTBAN_FW_DISABLED[@]}"; do
        fw="${e%%:*}"
        echo "  Starting the previous firewall again ($fw)..."
        if [[ "$fw" == ufw ]]; then
            LC_ALL=C ufw --force enable >/dev/null 2>&1 || true
        else
            [[ "$e" == *:disabled:* ]] || systemctl enable "$fw" >/dev/null 2>&1 || true
            if [[ "$boot" == --boot ]]; then
                if systemctl start --no-block "$fw" >/dev/null 2>&1; then
                    echo "  Start of $fw requested for this boot. Check: systemctl status $fw"
                else
                    echo "  ❌ Previous firewall NOT started: $fw. This host has no active firewall now. Start it: $(_nftban_fw_start_command "$fw")" >&2
                    rc=1
                fi
                continue
            fi
            systemctl start "$fw" >/dev/null 2>&1 || true
        fi
        st="$(_nftban_fw_active "$fw")"
        if [[ "$st" == active ]] && _nftban_fw_rules_loaded "$fw"; then
            echo "  ✅ Previous firewall restored: $fw (active, its rules are in the kernel)"
        elif [[ "$st" == active ]]; then
            echo "  ❌ Previous firewall NOT verified: $fw is active, but its rules were not found in the kernel. Check it before you rely on it." >&2
            rc=1
        else
            st="This host has no active firewall now."
            if ! tables="$(nft list tables 2>/dev/null)"; then st="The loaded rules could not be read, so this host may have no firewall."
            elif [[ $'\n'"$tables"$'\n' == *$'\ntable ip nftban\n'* ]]; then st="NFTBan rules are still loaded."; fi
            echo "  ❌ Previous firewall NOT restored: $fw. $st Start it: $(_nftban_fw_start_command "$fw")" >&2
            rc=1
        fi
    done
    _NFTBAN_FW_DISABLED=()
    return "$rc"
}

# _nftban_enable_refuse_beside_firewall: v1.242 (owner 2026-12-29): NFTBan never stops, disables,
# masks or changes another firewall or fail2ban. rc 20 with the backup and the full guidance when one
# runs or starts at boot; rc 1 when that could not be checked; rc 0 when there is none.
# _nftban_enable_refuse_foreign_rules: the same when loaded iptables rules belong to another
# authority. Both are called before enable changes anything.
_nftban_enable_refuse_beside_firewall() {
    local found bk
    if ! declare -F nftban_fw_conflicts >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/firewall_conflict_guide.sh" 2>/dev/null || true
    fi
    if ! declare -F nftban_fw_conflicts >/dev/null 2>&1 || ! found="$(nftban_fw_conflicts)"; then
        echo "REFUSED: nftban enable: the check for other firewalls could not be run; nothing was changed." >&2
        return 1
    fi
    [[ -n "$found" ]] || return 0
    bk="$(mktemp "${NFTBAN_DATA_DIR:-/var/lib/nftban}/.conflict-guide.XXXXXX" 2>/dev/null)" || bk=""
    if [[ -n "$bk" ]]; then nftban_fw_conflict_backup > "$bk" || true; fi
    # The path is given only when the lines of the backup could be kept.
    nftban_fw_conflict_guide enable ${bk:+"$bk"} >&2 || {
        echo "REFUSED: nftban enable: another firewall or fail2ban runs or starts at boot: $(nftban_fw_conflict_names)" >&2
        echo "  Nothing was changed. See: nftban health conflicts" >&2
    }
    [[ -z "$bk" ]] || rm -f -- "$bk"
    return 20
}

# _nftban_enable_keep_choice / _nftban_enable_choice_back: the file with the stored choice as it was
# before 'nftban enable', put back byte for byte when nothing was activated (v1.242: a failed enable
# left NFTBAN_ENABLED=false on a host that was on, and the next boot loaded no rules).
_nftban_enable_keep_choice() {
    _NFTBAN_EN_CHOICE=""
    [[ ! -e "$NFTBAN_SERVICES_LOCAL" ]] || _NFTBAN_EN_CHOICE="$(cat -- "$NFTBAN_SERVICES_LOCAL" && echo x)"
}
_nftban_enable_choice_back() {
    if [[ -z "$_NFTBAN_EN_CHOICE" ]]; then rm -f -- "$NFTBAN_SERVICES_LOCAL"
    else printf '%s' "${_NFTBAN_EN_CHOICE%x}" > "$NFTBAN_SERVICES_LOCAL"; fi && return 0
    echo "  ❌ NFTBAN_ENABLED could not be put back in $NFTBAN_SERVICES_LOCAL" >&2
    return 1
}

# _nftban_enable_renew_authority: an installation that was refused beside another firewall has
# AUTHORITY=ABORT in its record, and every rebuild is refused. The installer is the only writer of that
# record, so it looks again and records what is true now. NFTBan is switched off for that step: the
# installer then loads no rule and starts no service, and the activation stays the one below, with its
# confirmation. rc 1: not possible; the switch is as before.
_nftban_enable_renew_authority() {
    local ins="${NFTBAN_INSTALLER_BIN:-/usr/lib/nftban/bin/nftban-installer}" auth rc=0
    local -a how=(--mode=install)
    auth="$(_nftban_authority_if_on)"
    case "$auth" in "DENIED refused "*|"DENIED no-authority-grant "*) ;; *) return 0 ;; esac
    echo "This installation has no permission to manage the firewall yet. No other firewall is active now."
    echo "Recording the permission..."
    if nftban_master_switch_on; then _nftban_set_config NFTBAN_ENABLED false; fi
    # The word for the update history: which package system installed NFTBan.
    if dpkg-query -W nftban-core >/dev/null 2>&1; then how+=(--deb); elif rpm -q nftban-core >/dev/null 2>&1; then how+=(--rpm); fi
    "$ins" "${how[@]}" >/dev/null 2>&1 || rc=$?
    auth="$(_nftban_authority_if_on)"
    if [[ $rc -eq 0 && "$auth" == GRANTED\ * ]]; then
        echo "  ✅ Recorded (${auth#GRANTED * })"
        return 0
    fi
    _nftban_enable_choice_back || true
    echo "REFUSED: nftban enable: the installer did not record the permission (exit $rc; $auth). NFTBan was not activated." >&2
    echo "  See: /var/log/nftban/installer.log" >&2
    return 1
}
_nftban_enable_refuse_foreign_rules() {
    # v1.241 C2 (owner GO 2026-12-16): iptables RULES, classified by extfw.Detect (the installer's
    # own classifier, read through `nftban-installer --detect-external`). A container runtime's
    # own tables are coexistence; no rules or no iptables at all is empty; both proceed. Rules of
    # another authority (CONFLICT) or a table that cannot be classified (UNKNOWN) refuse.
    if ! declare -F _nftban_detect_external_load >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_conflicts.sh" 2>/dev/null || true
    fi
    local _dx_verdict="" _dx_tables=""
    _NFTBAN_DETECT_JSON=""   # classify the state as it is now
    if declare -F _nftban_detect_external_load >/dev/null 2>&1 && _nftban_detect_external_load; then
        _dx_verdict="$(jq -r '.verdict' <<<"$_NFTBAN_DETECT_JSON" 2>/dev/null)" || _dx_verdict=""
        _dx_tables="$(jq -r '(.conflict_tables // []) | join(", ")' <<<"$_NFTBAN_DETECT_JSON" 2>/dev/null)" || _dx_tables=""
    fi
    case "$_dx_verdict" in
        empty|coexistence) ;;
        conflict)
            echo ""
            echo "[!] CONFLICT: iptables rules of another firewall authority are loaded${_dx_tables:+: $_dx_tables}"
            echo "    NFTBan is not activated beside them. Nothing was changed."
            echo "    Review: nftban health conflicts   (then remove those rules yourself)"
            return 20
            ;;
        unknown)
            echo ""
            echo "[!] UNKNOWN: a firewall table could not be classified${_dx_tables:+: $_dx_tables}"
            echo "    NFTBan is not activated while the existing firewall state is unknown. Nothing was changed."
            echo "    Review: nftban health conflicts"
            return 1
            ;;
        *)
            echo ""
            echo "[!] UNKNOWN: the firewall classification is unavailable (${_NFTBAN_DETECT_ERR:-no verdict})"
            echo "    NFTBan is not activated while the existing firewall state is unknown. Nothing was changed."
            echo "    Check the package: /usr/lib/nftban/bin/nftban-installer --detect-external --json"
            return 1
            ;;
    esac

    echo "[✓] No firewall conflicts${_dx_verdict:+ (iptables: $_dx_verdict)}"
    return 0
}

# =============================================================================
# SERVICE CONTROL FUNCTIONS
# =============================================================================

# nftban_rules_boot_loader [disabled] : which enabled unit starts nftables.service, and with it the
# NFTBan rules, at boot. Prints one of
#   nftables.service  enabled itself (skipped with the argument "disabled": the answer after a disable)
#   nftband.service   nftables.service is not enabled, but the enabled nftband.service wants it
#   nftban-boot-content.service  SUSE: this NFTBan unit starts it, or loads the rules itself when
#                     another firewall is enabled
#   none              masked, or no enabled unit starts it
#   unknown           systemd did not answer
# Whether the rules file is there and included is a separate fact (lib/lifecycle_facts.sh).
# shellcheck disable=SC2120  # cmd_nftables.sh passes the argument
nftban_rules_boot_loader() {
    local en den deps
    en=$(systemctl is-enabled nftables.service 2>/dev/null) || true
    case "$en" in
        "")          echo unknown; return 0 ;;
        masked*|not-found) echo none; return 0 ;;
        enabled)     [[ "${1:-}" == disabled ]] || { echo nftables.service; return 0; } ;;
    esac
    # SUSE (nftables.service has Conflicts=firewalld.service): helpers/nftban-boot-early.sh content.
    local -a others=()
    mapfile -t others < <(nftban_nftables_conflict_units)
    if [[ ${#others[@]} -gt 0 && "$(systemctl is-enabled nftban-boot-content.service 2>/dev/null)" == enabled ]]; then
        echo nftban-boot-content.service; return 0
    fi
    den=$(systemctl is-enabled nftband.service 2>/dev/null) || true
    [[ -n "$den" ]] || { echo unknown; return 0; }
    [[ "$den" == enabled ]] || { echo none; return 0; }
    deps=$(systemctl show nftband.service -p Wants -p Requires 2>/dev/null) || deps=""
    [[ -n "$deps" ]] || { echo unknown; return 0; }
    if [[ " ${deps//[=$'\n']/ } " == *" nftables.service "* ]]; then echo nftband.service; else echo none; fi
}

# Enable all NFTBan services — SINGLE SOURCE OF TRUTH (v1.22.0)
# Implements Minimum Safe State: either PROTECTED or explicit FAIL.
# No partial success. No false "ACTIVE" state.
# Exit: 0 activated (pending until 'nftban firewall confirm'), 20 another firewall or fail2ban is in
# conflict (the code of 'nftban firewall validate' for it), 1 anything else.
# Usage: nftban_enable_all
# v1.242: on a host with bridges (Docker, VMs) 'nftban enable' names what the forward policy drops,
# in the time in which the administrator can still let the change roll back. Read-only.
_nftban_enable_forward_note() {
    local br recs
    [[ "$(cat "${NFTBAN_IP_FORWARD_FILE:-/proc/sys/net/ipv4/ip_forward}" 2>/dev/null)" == 1 ]] || return 0
    br=$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{sub(/@.*/, "", $2); print $2}' | paste -sd' ' -) || br=""
    [[ -n "$br" ]] || return 0
    recs=$(grep -cE '^(egress|publish|route)\|' "${NFTBAN_CONFIG_DIR:-/etc/nftban}/forward.d/forward.conf" 2>/dev/null) || recs=0
    echo "  ⚠️  This host forwards traffic for containers or virtual machines (bridges: $br)."
    if [[ "$recs" -eq 0 ]]; then
        echo "     NFTBan drops forwarded traffic, and nothing is allowed yet: published ports do not answer"
        echo "     and containers have no outside connection."
    else
        echo "     NFTBan drops forwarded traffic that is not allowed ($recs allow row(s) are stored)."
    fi
    echo "     See what is dropped and the command to allow it: nftban firewall forward status"
    return 0
}

nftban_enable_all() {
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (enable services)" >&2
        return 1
    fi
    # v1.235 R-DEC: never enable during the per-boot emergency bypass.
    nftban_refuse_under_bypass "nftban enable" || return 1
    # v1.235 K2/K2-c: an INVALID or UNKNOWN stored choice is not read as on or off; nothing changes.
    if ! nftban_master_switch_on && [[ "$(nftban_master_switch_state)" != off ]]; then
        echo "REFUSED: nftban enable: NFTBan master switch is $(nftban_master_switch_invalid_text); nothing was changed." >&2
        echo "  Fix it, then retry. Emergency (this boot only): kernel parameter nftban=disabled." >&2
        return 1
    fi
    local _en_steps _en_prev_fw=""
    _nftban_enable_refuse_beside_firewall || return $?
    # v1.241: the rebuild below is refused in this state, so nothing is started.
    if ! _en_steps="$(nftban_activation_steps)"; then
        if [[ -z "$_en_steps" ]]; then
            _en_steps="$(_nftban_authority_if_on)"
            echo "REFUSED: nftban enable: NFTBan does not manage the firewall of this host any more. Nothing was changed." >&2
            nftban_released_text "${_en_steps#DENIED released }" >&2
            return 1
        fi
        echo "REFUSED: nftban enable: the last installation or update was not finished. Nothing was changed." >&2
        echo "  To activate NFTBan, run from a root shell:" >&2
        printf '%s\n' "$_en_steps" | sed 's/^/    /' >&2
        return 1
    fi
    _nftban_enable_refuse_foreign_rules || return $?
    # v1.235 D10: a FAILED commit-confirm rollback keeps the kernel state for recovery.
    # While the stored choice is ON, enable refuses (retry or abandon the rollback first).
    # After the operator recovered with `disable all --flush-rules` (stored choice OFF),
    # a successful enable is the documented way out: it clears the failed-rollback state.
    local _cc_failed="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/commit-confirm.rollback-failed"
    if [[ -e "$_cc_failed" || -L "$_cc_failed" ]]; then
        # shellcheck source=/dev/null
        if nftban_master_switch_on && source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null \
           && declare -F _cc_hold_kind >/dev/null && [[ "$(_cc_hold_kind)" != failed ]]; then
            cc_refuse_if_rollback_failed "nftban enable" || true
            return 1
        fi
        if nftban_master_switch_on; then
            echo "REFUSED: nftban enable: a commit-confirm ROLLBACK FAILED and NFTBan is still enabled." >&2
            echo "  Retry: nftban firewall rollback   |   after recovery: nftban firewall rollback --abandon" >&2
            echo "  or remove NFTBan enforcement from the console: nftban disable all --flush-rules" >&2
            return 1
        fi
        local _cc_what="the failed commit-confirm rollback state"
        # shellcheck source=/dev/null
        if source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null && declare -F _cc_hold_kind >/dev/null; then
            case "$(_cc_hold_kind)" in failed) ;; *) _cc_what="the hold ($(_cc_hold_say text "$(_cc_hold_kind)"))" ;; esac
        fi
        rm -f "$_cc_failed"
        # shellcheck source=/dev/null
        if source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null; then
            cc_set status abandoned 2>/dev/null || true
            cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 2>/dev/null || true
        fi
        echo "  Clearing ${_cc_what} (NFTBan was disabled for recovery)."
    fi
    # v1.241 GAP-1 (owner 2026-12-15): an apply left PENDING while NFTBan was disabled (the boot unit,
    # the rollback timers and a manual retry defer while the stored choice is not ON) is decided HERE,
    # before enable renders or loads anything: past its commit point it is confirmed, otherwise its
    # configuration change set is rolled back to the applied baseline (no kernel transaction; enable
    # loads the result). If that decision fails, nothing is enabled (D10 hold + alarm, as any rollback).
    # Only when the stored choice is not ON: an enable re-run while enabled never touches an apply that
    # is still inside its grace window.
    if ! nftban_master_switch_on \
       && [[ -r "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/commit-confirm.state" ]]; then
        # shellcheck source=/dev/null
        if ! source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null; then
            echo "REFUSED: nftban enable: a commit-confirm record exists but the engine could not be loaded; nothing was changed." >&2
            return 1
        fi
        if [[ "$(cc_status)" == "pending" ]]; then
            echo "  Deciding apply $(cc_get apply_id), left pending while NFTBan was disabled..."
            # The firewall which that apply had switched off stays part of the way back.
            _en_prev_fw="$(cc_get previous_firewalls)"
            if ! cc_rollback "$(cc_get apply_id)" --enable; then
                echo "REFUSED: nftban enable: the pending apply $(cc_get apply_id) could not be decided; nothing was enabled." >&2
                echo "  See: nftban firewall rollback (retry) or nftban firewall rollback --abandon." >&2
                return 1
            fi
        fi
    fi

    # v1.241 C4 (row 1287): the state a failed activation must return to, recorded before
    # anything changes: whether NFTBan tables were loaded, and each core unit's enablement
    # and activity.
    local _pre_tables=0 _pre_u _en_apply="" _pre_list _en_fw_record
    local -A _pre_en=() _pre_act=()
    # An unreadable table list is UNKNOWN, never "no NFTBan tables" (a failed activation would
    # then delete tables that were there): refuse before anything changes.
    if ! _pre_list=$(nft list tables 2>/dev/null); then
        echo "REFUSED: nftban enable: the loaded nftables tables cannot be read (state UNKNOWN); nothing was changed." >&2
        return 1
    fi
    grep -qxE 'table (ip|ip6) nftban' < <(printf '%s\n' "$_pre_list" 2>/dev/null) && _pre_tables=1
    for _pre_u in nftband.socket nftband.service \
                  "${NFTBAN_TIMER_HEALTH:-nftban-health.timer}" \
                  "${NFTBAN_TIMER_MAINTENANCE:-nftban-maintenance.timer}" \
                  "${NFTBAN_TIMER_WATCHDOG:-nftban-watchdog.timer}"; do
        _pre_en[$_pre_u]=$(systemctl is-enabled "$_pre_u" 2>/dev/null) || true
        systemctl is-active --quiet "$_pre_u" 2>/dev/null && _pre_act[$_pre_u]=1
    done
    if ! _nftban_enable_keep_choice; then
        echo "REFUSED: nftban enable: $NFTBAN_SERVICES_LOCAL cannot be read; nothing was changed." >&2
        return 1
    fi
    _nftban_enable_renew_authority || return 1
    # Once more, immediately before the activation: the steps above take time.
    local _en_rc=0
    _nftban_enable_refuse_beside_firewall || _en_rc=$?
    if [[ $_en_rc -ne 0 ]]; then _nftban_enable_choice_back || true; return "$_en_rc"; fi
    # v1.241 C3: with no NFTBan table loaded, the running state is "no NFTBan rules" produced by
    # the configuration as it is NOW (stored choice off). Record that as the applied baseline
    # before this run changes anything, so the commit-confirm activation below can roll back to
    # it (an older baseline from an earlier active period would restore a stale configuration).
    if [[ $_pre_tables -eq 0 ]]; then
        # shellcheck source=/dev/null
        if ! { declare -F cc_record_applied_baseline >/dev/null 2>&1 \
               || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null; } \
           || ! cc_record_applied_baseline /dev/null; then
            _nftban_enable_choice_back || true
            echo "REFUSED: nftban enable: the pre-activation state could not be recorded for commit-confirm; NFTBan was not activated." >&2
            return 1
        fi
    fi

    local _en_ifs="$IFS"
    # The firewall of an earlier apply that was never confirmed stays part of the way back.
    if [[ -n "$_en_prev_fw" && ${#_NFTBAN_FW_DISABLED[@]} -eq 0 ]]; then
        IFS=,
        # shellcheck disable=SC2206  # closed word list from the trusted record
        _NFTBAN_FW_DISABLED=($_en_prev_fw)
        IFS="$_en_ifs"
    fi

    echo ""
    echo "Enabling all NFTBan services..."
    echo ""

    # =========================================================================
    # [1/10] Fix permissions and create directories
    # =========================================================================
    echo "[1/10] Fixing permissions and creating directories..."
    # v1.240 (BUG-HEALTH-AUTOHEAL-CALLERS-REPAIR-NOTHING): directories are created by the existing
    # repair `health fix directories` (FHS spec); `health check --auto-heal`, called here before,
    # is read-only and created nothing. The result line reports both exit codes.
    local _en_perm_rc=0 _en_dir_rc=0
    if command -v nftban &>/dev/null; then
        nftban permissions enforce >/dev/null 2>&1 || _en_perm_rc=$?
        nftban health fix directories >/dev/null 2>&1 || _en_dir_rc=$?
        if [[ $_en_perm_rc -eq 0 && $_en_dir_rc -eq 0 ]]; then
            echo "  ✅ Permissions and directories (permissions enforce, health fix directories: exit 0)"
        else
            echo "  ⚠️  permissions enforce exit ${_en_perm_rc}, health fix directories exit ${_en_dir_rc} (details: nftban health fix directories)"
        fi
    else
        echo "  ⚠️  nftban CLI not in PATH: permissions and directories not checked"
    fi
    echo ""

    # =========================================================================
    # [2/10] Auto-whitelist system IP (write config file for lockout prevention)
    # =========================================================================
    echo "[2/10] Auto-whitelisting system IP..."
    if declare -f _nftban_auto_whitelist_system_ip &>/dev/null; then
        _nftban_auto_whitelist_system_ip
    fi

    # Keep the administrator's SSH address for 30 minutes through the session whitelist (v1.242;
    # it was written as a permanent line in 00-system.conf). No reload here: the rebuild in step 4
    # loads the whitelist files.
    # shellcheck source=/dev/null
    ( source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_firewall.sh" >/dev/null 2>&1; set +e
      declare -F _whitelist_session_protect_admin >/dev/null 2>&1 || { echo "  ⚠️  Your SSH address was not kept. To keep it: nftban whitelist add --static <IP>" >&2; exit 1; }
      _whitelist_session_protect_admin nftban-enable --no-reload ) || true
    echo ""

    # =========================================================================
    # [3/10] Auto-detect and whitelist SSH port + panel ports + essential ports
    # =========================================================================
    echo "[3/10] Auto-detecting ports (SSH, panel, essential services)..."

    # SSH port (primary lockout prevention)
    # Source cmd_system.sh if SSH port function not already available
    if ! declare -f _nftban_auto_whitelist_ssh_port &>/dev/null; then
        local _sys_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_system.sh"
        # shellcheck source=/dev/null
        [[ -f "$_sys_lib" ]] && source "$_sys_lib" 2>/dev/null || true
    fi
    if declare -f _nftban_auto_whitelist_ssh_port &>/dev/null; then
        _nftban_auto_whitelist_ssh_port
    fi

    # Panel port detection (Plesk, cPanel, DirectAdmin, etc.)
    # Source panel library if not already loaded
    local _panel_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_panel_common.sh"
    if ! declare -f nftban_panel_detect &>/dev/null && [[ -f "$_panel_lib" ]]; then
        # shellcheck source=/dev/null
        source "$_panel_lib" 2>/dev/null || true
    fi
    local detected_panel="none"
    if declare -f nftban_panel_detect &>/dev/null; then
        detected_panel=$(nftban_panel_detect 2>/dev/null) || detected_panel="none"
    fi
    if [[ "$detected_panel" != "none" ]]; then
        local panel_ports=""
        local panel_name=""
        if declare -f _get_panel_info &>/dev/null; then
            panel_ports=$(_get_panel_info "$detected_panel" "ports" 2>/dev/null) || panel_ports=""
            panel_name=$(_get_panel_info "$detected_panel" "name" 2>/dev/null) || panel_name="$detected_panel"
        fi
        if [[ -n "$panel_ports" ]]; then
            local panel_port_file="${NFTBAN_CONFIG_DIR}/ports.d/01-panel.conf"
            if [[ ! -f "$panel_port_file" ]]; then
                mkdir -p "${NFTBAN_CONFIG_DIR}/ports.d" 2>/dev/null || true
                {
                    echo "# Auto-detected panel ports"
                    echo "# Panel: $panel_name"
                    echo "# Date: $(date -Iseconds)"
                    echo "# Format: PORT/PROTOCOL/DIRECTION (T=TCP, I=Input)"
                    echo "$panel_ports" | tr ',' '\n' | while read -r port; do
                        echo "${port}/T/I"
                    done
                } > "$panel_port_file"
                chmod 644 "$panel_port_file"
                echo "  ✅ Panel ports whitelisted ($panel_name): $panel_ports"
            else
                echo "  ✅ Panel ports already configured ($panel_name)"
            fi
        fi
    fi

    # Essential service port detection (HTTP, HTTPS, mail, DNS)
    local essential_port_file="${NFTBAN_CONFIG_DIR}/ports.d/02-essential.conf"
    if [[ ! -f "$essential_port_file" ]]; then
        mkdir -p "${NFTBAN_CONFIG_DIR}/ports.d" 2>/dev/null || true
        # Detect listening TCP ports for well-known services
        local listening_ports
        listening_ports=$(ss -tlnH 2>/dev/null | awk '{print $4}' | grep -oP ':\K\d+$' | sort -un || true)
        local -a detected_essential=()
        for p in $listening_ports; do
            case "$p" in
                80|443)    detected_essential+=("$p") ;;  # HTTP/HTTPS
                25|465|587) detected_essential+=("$p") ;; # SMTP
                110|995)   detected_essential+=("$p") ;;  # POP3
                143|993)   detected_essential+=("$p") ;;  # IMAP
                53)        detected_essential+=("$p") ;;  # DNS
            esac
        done
        if [[ ${#detected_essential[@]} -gt 0 ]]; then
            {
                echo "# Auto-detected essential service ports"
                echo "# Created by: nftban enable"
                echo "# Date: $(date -Iseconds)"
                echo "# Format: PORT/PROTOCOL/DIRECTION (T=TCP, I=Input)"
                for p in "${detected_essential[@]}"; do
                    echo "${p}/T/I"
                done
                # DNS also needs UDP
                if printf '%s\n' "${detected_essential[@]}" | grep >/dev/null '^53$'; then
                    echo "53/U/I"
                fi
            } > "$essential_port_file"
            chmod 644 "$essential_port_file"
            local ports_list
            ports_list=$(printf '%s,' "${detected_essential[@]}")
            echo "  ✅ Essential ports whitelisted: ${ports_list%,}"
        else
            echo "  ℹ️  No additional essential service ports detected"
        fi
    else
        echo "  ✅ Essential ports already configured"
    fi
    echo ""

    # =========================================================================
    # [4/10] Initialize firewall (with rollback on failure)
    # =========================================================================
    # v1.235 row 486: the stored choice is switched ON *before* the rebuild, so the
    # rebuild republishes the ACTIVE boot projection (while disabled it stays inert).
    # The rebuild ALWAYS runs: after a plain disable the old tables are still loaded,
    # and skipping it would leave the inert projection in place (NFTBan would not load
    # at the next boot even though it is enabled).
    _nftban_set_config "NFTBAN_ENABLED" "true"
    # v1.235 (VM pass 3, f2-p8-u2604): after `disable all` the rebuild below cannot succeed:
    # its whitelist projection needs the daemon (socket stopped by disable: "whitelist did not
    # converge"), and its post-validation needs active NFTBan timers (VAL-TIMER-001). Restore
    # the daemon socket/service and the core timers first (per the unit record, as below); a
    # failed enable stops again only those this run started.
    # v1.242: not the maintenance timer. After a pause systemd runs a missed maintenance at once, and its
    # 'nftban firewall reload' loads the NFTBan rules: the rebuild below was then refused (lock), or it
    # recorded those rules as the state before, so its rollback did not return to the inactive state.
    # Step 7 starts this timer, when the rollback is armed. Health and watchdog do not change the firewall.
    # SUSE: nftables.service names firewalld in Conflicts=, so NFTBan does not enable it and nftband.service
    # does not want it there (nftban_nftables_leave_alone). Its start clears the ruleset: only here, before
    # the rebuild, and only while no table is loaded.
    if [[ -n "$(nftban_nftables_conflict_units)" ]]; then nftban_nftables_start || true; fi
    for _pre_u in "${!_pre_en[@]}"; do
        [[ -n "${_pre_act[$_pre_u]:-}" || "$_pre_u" == "${NFTBAN_TIMER_MAINTENANCE:-nftban-maintenance.timer}" ]] && continue
        _nftban_restore_unit "$_pre_u" core
    done
    echo "[4/10] Initializing firewall..."
    if true; then
        echo "  Rebuilding the firewall from the saved configuration..."
        if command -v nftban &>/dev/null; then
            # v1.228.5: rebuild returns non-zero with the CAUSE on stderr. Discarding
            # it left this branch — which rolls the previous firewall back and returns
            # 1 — with no evidence at all. Capture it; report a BOUNDED excerpt.
            # Pass/fail semantics and the rollback below are unchanged.
            # v1.241 C3 (33_ §0.5): the activation is a commit-confirm apply. It is rolled
            # back automatically (kernel, the changed configuration including the switch, at a
            # reboot before confirm too) unless the admin confirms it.
            local _fw_rc=0 _fw_out="" _fw_line
            _en_apply=""
            # The earlier firewalls go into the commit-confirm record (cc_apply_begin).
            _en_fw_record="$(IFS=,; echo "${_NFTBAN_FW_DISABLED[*]}")"
            _fw_out="$(NFTBAN_PREVIOUS_FIREWALLS="$_en_fw_record" nftban firewall rebuild --confirm 2>&1)" || _fw_rc=$?
            _en_apply=$(printf '%s\n' "$_fw_out" | awk '!a { for (i = 1; i + 3 <= NF; i++) if ($i == "nftban" && $(i+1) == "firewall" && $(i+2) == "confirm") { a = $(i+3); break } } END { print a }') || _en_apply=""
            if [[ $_fw_rc -eq 0 ]]; then
                echo "  ✅ Firewall activated as a PENDING change${_en_apply:+ (apply $_en_apply)}"
                _nftban_enable_forward_note
            else
                echo "  ❌ ERROR: Failed to initialize firewall (exit $_fw_rc)" >&2
                if [[ -n "$_fw_out" ]]; then
                    while IFS= read -r _fw_line; do
                        if [[ -n "$_fw_line" ]]; then
                            echo "     rebuild: $_fw_line" >&2
                        fi
                    # v1.241: one pass. The first 5 cause lines, or the last 5 lines when none
                    # matches; was both, so a short output printed the same lines twice.
                    done <<< "$(printf '%s\n' "$_fw_out" | awk '/REFUSED|refused|invalid|ERROR/ && m < 5 { c[++m] = $0 } { t[NR % 5] = $0 }
                        END { if (m) { for (i = 1; i <= m; i++) print c[i] } else { for (i = (NR > 5 ? NR - 4 : 1); i <= NR; i++) print t[i % 5] } }')"
                fi
                # ROLLBACK: Restore previous firewall if we disabled one
                _nftban_restore_firewalls || true
                # v1.235: a failed enable leaves NFTBan in its previous state (v1.242: also when that was on).
                # v1.241 C4 (row 1287): exactly the recorded state: each core unit back to its
                # enablement and activity before this run, and when no NFTBan table was loaded
                # before, none is left (foreign tables are never touched).
                local _undo_rc=0
                _nftban_enable_choice_back || _undo_rc=1
                for _pre_u in nftband.socket "${!_pre_en[@]}"; do
                    [[ -n "${_pre_act[$_pre_u]:-}" ]] || systemctl stop "$_pre_u" >/dev/null 2>&1 || true
                done
                for _pre_u in "${!_pre_en[@]}"; do
                    [[ "${_pre_en[$_pre_u]}" == enabled ]] && continue
                    [[ "$(systemctl is-enabled "$_pre_u" 2>/dev/null)" == enabled ]] || continue
                    systemctl disable "$_pre_u" >/dev/null 2>&1 || { echo "  ❌ could not disable $_pre_u again" >&2; _undo_rc=1; }
                done
                if [[ $_pre_tables -eq 0 ]]; then
                    local _fam
                    for _fam in ip ip6; do nftban_nft_write delete table "$_fam" nftban 2>/dev/null || true; done
                    local _post_list
                    if ! _post_list=$(nft list tables 2>/dev/null); then
                        echo "  ❌ the tables could not be read after the failed activation: removal NOT verified" >&2; _undo_rc=1
                    elif grep -qxE 'table (ip|ip6) nftban' < <(printf '%s\n' "$_post_list" 2>/dev/null); then
                        echo "  ❌ NFTBan tables are STILL in the kernel after the failed activation" >&2; _undo_rc=1
                    fi
                fi
                if [[ $_undo_rc -eq 0 ]]; then
                    echo "  ❌ Activation failed — previous state restored (NFTBAN_ENABLED and units as before, no partial NFTBan tables)" >&2
                    echo "     If the cause above is another operation in progress, wait until it has ended, then run again: nftban enable" >&2
                else
                    echo "  ❌ Activation failed — previous state NOT fully restored (see above)" >&2
                fi
                return 1
            fi
        fi
    fi
    echo ""

    # =========================================================================
    # [5/10] Validate configuration
    # =========================================================================
    echo "[5/10] Validating configuration..."
    local config_errors=0
    [[ ! -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]] && config_errors=$((config_errors + 1))
    [[ ! -f "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" ]] && echo "  ⚠️  WARNING: SSH port config missing" && config_errors=$((config_errors + 1))
    if [[ $config_errors -gt 0 ]]; then
        echo "  ⚠️  WARNING: $config_errors config issues detected"
    else
        echo "  ✅ Configuration valid"
    fi
    echo ""

    # =========================================================================
    # [6/10] Enable core services (names from central config, not hardcoded)
    # =========================================================================
    echo "[6/10] Enabling core services..."
    # v1.235 row 486 (D4): nftables.service and suricata.service belong to other
    # managers. enable never enables, starts or unmasks them; it reports what that means.
    local svc_daemon="${NFTBAN_SERVICE_DAEMON:-nftband.service}"
    # Daemon + socket: core units, restored per the unit record (D5).
    _nftban_restore_unit "nftband.socket" core
    _nftban_restore_unit "$svc_daemon" core
    # After the daemon: nftband.service also starts nftables.service at boot.
    case "$(nftban_rules_boot_loader)" in
        nftables.service)
            echo "  ✅ nftables.service enabled: it loads the NFTBan boot projection at boot" ;;
        nftband.service)
            echo "  ✅ NFTBan rules load at boot: nftables.service is not enabled itself, nftband.service starts it" ;;
        nftban-boot-content.service)
            echo "  ✅ NFTBan rules load at boot: nftables.service is not enabled itself, nftban-boot-content.service loads them" ;;
        none)
            echo "  ⚠️  nftables.service is not started at boot: NFTBan rules will NOT load at boot."
            echo "     NFTBan does not change another manager's service. To load NFTBan at boot:"
            if [[ -n "$(nftban_nftables_conflict_units)" ]]; then # SUSE: an enabled nftables.service blocks firewalld
                echo "       systemctl enable nftban-boot-content.service   (if nftables.service is masked: systemctl unmask nftables.service)"
            else
                echo "       systemctl enable nftables.service   (a masked service first: systemctl unmask nftables.service)"
            fi ;;
        *)
            echo "  ⚠️  UNKNOWN whether NFTBan rules load at boot (the state of nftables.service could not be read)."
            echo "     Check: systemctl is-enabled nftables.service" ;;
    esac
    # v1.241 stage d (owner Option 2): the marker-triggered rebuild recovery, a core unit like
    # the daemon (per the unit record; "core" = on when there is no record).
    _nftban_restore_unit "nftban-rebuild-recovery.path" core

    # Sync whitelist into running daemon (must happen AFTER nftband starts)
    if command -v nftban &>/dev/null; then
        nftban whitelist-system sync 2>/dev/null || echo "  ⚠️  Whitelist sync deferred (daemon initializing)"
    fi
    echo ""

    # =========================================================================
    # [7/10] Enable timers (names from central config, not hardcoded)
    # =========================================================================
    echo "[7/10] Enabling timers..."

    # Timer names from nftban.conf (per-distro safe)
    local tmr_health="${NFTBAN_TIMER_HEALTH:-nftban-health.timer}"
    local tmr_maintenance="${NFTBAN_TIMER_MAINTENANCE:-nftban-maintenance.timer}"
    local tmr_watchdog="${NFTBAN_TIMER_WATCHDOG:-nftban-watchdog.timer}"
    local tmr_geoip="${NFTBAN_TIMER_GEOIP:-nftban-core-geoip.timer}"
    local tmr_metrics="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    local tmr_feeds="${NFTBAN_TIMER_FEEDS:-nftban-core-feeds.timer}"
    # NFTBAN_TIMER_SURICATA_UPDATE is no longer read here: the timer it named
    # was retired in v1.228.2 (owner ruling D2). The key survives in
    # nftban.conf conffile space and is reported as a known stale key.
    # TMR-01: the snapshot timer is NOT auto-enabled and is omitted from the core
    # timers below. (v1.235: the legacy nftban-rollback.timer/.service pair is
    # retired; commit-confirm arms a transient per-apply rollback unit instead.)

    # v1.235 row 486 (D5): no forced settings. Core timers follow the unit record;
    # module-tied timers follow the module switch AS IT IS NOW; every other NFTBan
    # unit that was enabled before `disable all` comes back exactly as recorded.
    local -A _done=()
    local timer
    for timer in "$tmr_health" "$tmr_maintenance" "$tmr_watchdog"; do
        _nftban_restore_unit "$timer" core; _done[$timer]=1
    done
    local _cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    # v1.241: yes, 1 and on switch GeoIP on, as "true" does; an unknown value stays off here.
    local _geo_sw; _geo_sw="$(_nftban_switch_word "${NFTBAN_GEOIP_ENABLED:-true}")"; [[ "$_geo_sw" == "on" ]] || _geo_sw="off"
    _nftban_restore_unit "$tmr_geoip"   "module:$_geo_sw";    _done[$tmr_geoip]=1
    _nftban_restore_unit "$tmr_metrics" "module:$( [[ "${NFTBAN_METRICS_ENABLED:-false}" == "true" ]] && echo on || echo off)"; _done[$tmr_metrics]=1
    _nftban_restore_unit "$tmr_feeds"   "module:$( [[ "${NFTBAN_FEEDS_ENABLED:-false}" == "true" ]] && echo on || echo off)";   _done[$tmr_feeds]=1
    local _bs; _bs=$(_nftban_switch_on "$_cfg/conf.d/botscan/main.conf" BOTSCAN_ENABLED false)
    for timer in nftban-botscan.timer nftban-botscan-collector.timer; do
        _nftban_restore_unit "$timer" "module:$_bs"; _done[$timer]=1
    done
    _done[nftband.service]=1; _done[nftband.socket]=1; _done["$svc_daemon"]=1; _done[nftban-rebuild-recovery.path]=1
    if [[ -f "$NFTBAN_DISABLE_RECORD" ]]; then
        local _u _st _ac
        while IFS=$'\t' read -r _u _st _ac; do
            [[ -z "$_u" || "$_u" == \#* || -n "${_done[$_u]:-}" ]] && continue
            [[ "$_st" == "enabled" ]] && _nftban_restore_unit "$_u" core
        done < "$NFTBAN_DISABLE_RECORD"
    else
        echo "  ℹ️  No unit record (disabled by an older version): previous unit state UNKNOWN;"
        echo "     units restored from configuration only (core timers + configured modules)."
    fi

    # v1.228.2: the NFTBAN_SURICATA_ENABLED-gated enable of
    # nftban-suricata-update.timer is REMOVED. Suricata is retired from the
    # active product surface (owner ruling D2); the timer is no longer shipped
    # and package convergence removes it from hosts that have it. Enabling a
    # unit that does not exist can only ever fail, and leaving the branch in
    # place would keep a stale conffile key (NFTBAN_SURICATA_ENABLED) wired to
    # an operational effect that no longer exists.
    echo ""

    # =========================================================================
    # [8/10] Enable login monitor
    # =========================================================================
    echo "[8/10] Login monitor..."
    # v1.235 row 486 (D5): `nftban login enable` REWRITES the login-alert settings
    # (NFTBAN_LOGIN_ALERT_*=true), so calling it here silently overrode the operator's
    # choices. The login monitor runs inside nftband from its own configuration; enable
    # only reports it.
    local _la; _la=$(_nftban_switch_on "$_cfg/conf.d/login_alert.conf" NFTBAN_LOGIN_ALERT_ENABLED true)
    if [[ "$_la" == "on" ]]; then
        echo "  ✅ Login monitoring: enabled in your configuration (runs inside nftband)"
    else
        echo "  ⏸  Login monitoring: disabled in your configuration (left as you set it)"
    fi
    echo ""

    # =========================================================================
    # [9/10] GeoIP provisioning (default-on, immediate download if missing)
    # =========================================================================
    echo "[9/10] GeoIP database..."
    # v1.235 row 486 (D5): no longer forces NFTBAN_GEOIP_ENABLED=true.
    local geoip_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/geoip"
    local geoip_found=0
    # Check for any supported GeoIP database
    for db_name in "dbip-country-lite.mmdb" "GeoLite2-Country.mmdb" "GeoLite2-City.mmdb"; do
        if [[ -f "${geoip_dir}/${db_name}" ]]; then
            geoip_found=1
            echo "  ✅ GeoIP database present: ${db_name}"
            break
        fi
    done
    if [[ "$_geo_sw" != "on" ]]; then
        echo "  ⏸  GeoIP disabled in your configuration (left as you set it)"
    elif [[ $geoip_found -eq 0 ]]; then
        echo "  GeoIP database missing, downloading now..."
        if declare -f nftban_geoip_download &>/dev/null; then
            if nftban_geoip_download 2>/dev/null; then
                echo "  ✅ GeoIP database installed"
            else
                echo "  ⚠️  GeoIP download failed (will retry via timer)"
            fi
        elif command -v nftban &>/dev/null; then
            # v1.241: 'geoip download' never existed; 'geoip update' downloads and verifies the
            # database and exits non-zero on failure. Its error text stays visible.
            if nftban geoip update; then
                echo "  ✅ GeoIP database installed"
            else
                echo "  ⚠️  GeoIP download failed (will retry via timer)"
            fi
        else
            echo "  ⚠️  GeoIP provisioning unavailable"
        fi
    fi
    echo ""

    # =========================================================================
    # [10/10] POST-ENABLE VALIDATION GATE
    # =========================================================================
    # No false ACTIVE state. Either PROTECTED or NOT PROTECTED.
    echo "[10/10] Verifying protection state..."
    echo ""

    # Sync via Go daemon first
    if command -v nftban-core &>/dev/null; then
        nftban-core sync 2>/dev/null || true
    fi

    local validation_failures=()

    # Check 1: nft rules loaded > 0
    local rules_count _ruleset_raw
    if _ruleset_raw=$(nft list ruleset 2>/dev/null) && nftban_has_non_whitespace "$_ruleset_raw"; then
        rules_count=$(printf '%s' "$_ruleset_raw" | grep -cE '^\s+(type|chain|rule|set)' || true)
        rules_count=${rules_count:-0}
        if [[ "$rules_count" -eq 0 ]]; then
            validation_failures+=("nft rules: 0 (no firewall rules loaded)")
        fi
    else
        # A ruleset that could not be read is not a ruleset with no rules. Both
        # are failures here, but only one of them is a statement about the
        # firewall — the other is a statement about our own visibility.
        validation_failures+=("nft rules: UNKNOWN (ruleset could not be read; rule count NOT established)")
    fi

    # Check 2: nftband active (using config var)
    local nftband_state
    nftband_state=$(systemctl is-active "${svc_daemon}" 2>/dev/null || echo "inactive")
    if [[ "$nftband_state" != "active" ]]; then
        validation_failures+=("${svc_daemon%.service}: $nftband_state")
    fi

    # Check 3: login monitoring active
    # v1.23.0: login-monitor.service removed; loginmon now runs via nftband daemon
    # Check the daemon's PID file instead of a systemd service. v1.242: nftband writes only nftband.pid
    # (cmd/nftband/daemon_types.go daemonPidFile); nothing writes a loginmon.pid any more.
    if [[ ! -f "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftband.pid" ]]; then
        # Not critical if daemon is active (loginmon starts with daemon)
        if [[ "$nftband_state" != "active" ]]; then
            validation_failures+=("loginmon: not running (no PID file)")
        fi
    fi

    # Check 4: core timers active (at least 1)
    local timers_active=0
    # wrap systemctl (rc!=0 path) so wc emits one count, never "0\n0" into the `[[ -eq 0 ]]`.
    timers_active=$({ systemctl list-timers 'nftban-*' --no-legend 2>/dev/null || true; } | wc -l)
    timers_active=${timers_active//[^0-9]/}; timers_active=${timers_active:-0}
    if [[ "$timers_active" -eq 0 ]]; then
        validation_failures+=("timers: 0 active")
    fi

    # Check 5: SSH port preserved
    local ssh_conf="${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf"
    if [[ ! -f "$ssh_conf" ]]; then
        validation_failures+=("SSH port config: missing")
    fi

    # Check 6: GeoIP database present
    local geoip_present=0
    for db_name in "dbip-country-lite.mmdb" "GeoLite2-Country.mmdb" "GeoLite2-City.mmdb"; do
        if [[ -f "${geoip_dir}/${db_name}" ]]; then
            geoip_present=1
            break
        fi
    done
    if [[ $geoip_present -eq 0 && "$_geo_sw" == "on" ]]; then
        validation_failures+=("GeoIP database: missing (DEGRADED)")
    fi

    # Check 7: another firewall or fail2ban that started in the meantime.
    local _en_fw
    if ! _en_fw="$(nftban_fw_conflict_names 2>/dev/null)"; then
        _en_fw=""
        echo "WARNING: not checked at the end whether another firewall or fail2ban runs. See: nftban health conflicts"
    fi
    [[ -z "$_en_fw" ]] || validation_failures+=("firewall conflict: $_en_fw (details: nftban health conflicts)")

    # v1.241 C3: the activation stays pending until the admin confirms it.
    if [[ -n "$_en_apply" ]]; then
        echo "⏳ PENDING CONFIRM (apply $_en_apply): test NEW connections now (SSH, published ports, container traffic)."
        echo "   Keep it:  nftban firewall confirm $_en_apply"
        local _en_dl=""
        declare -F cc_get >/dev/null 2>&1 && _en_dl="$(cc_get deadline_epoch)"
        if [[ "$_en_dl" =~ ^[0-9]+$ ]]; then echo "   Without a confirm it is rolled back automatically at $(date -u -d "@$_en_dl" '+%Y-%m-%d %H:%M:%S UTC'), or at a reboot."
        else echo "   Without a confirm it is rolled back automatically, also at a reboot. Deadline: nftban firewall rollback --help"; fi
        # v1.241 row 1208: the rollback restores NFTBan's own state, not another firewall.
        if [[ ${#_NFTBAN_FW_DISABLED[@]} -gt 0 ]]; then
            _nftban_pending_firewall_advice
        fi
        echo ""
    fi

    # Final verdict
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    if [[ ${#validation_failures[@]} -eq 0 ]]; then
        echo "✅ PROTECTED"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "  Rules: $rules_count | nftband: $nftband_state | Timers: $timers_active"
        echo "  Run 'nftban status' for full details"
        rm -f "$NFTBAN_DISABLE_RECORD" 2>/dev/null || true   # v1.235: record cleared only after a successful enable
        return 0
    else
        # Check if it's just GeoIP (DEGRADED) or something critical (NOT PROTECTED)
        local critical_failures=0
        for failure in "${validation_failures[@]}"; do
            [[ "$failure" != *"DEGRADED"* ]] && critical_failures=$((critical_failures + 1))
        done

        if [[ $critical_failures -eq 0 ]]; then
            echo "⚠️  DEGRADED (non-critical components missing)"
        else
            echo "❌ NOT PROTECTED"
        fi
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        for failure in "${validation_failures[@]}"; do
            echo "  ❌ $failure"
        done
        echo ""
        # v1.241 UX-13d: no bare 'health fix' (target 'all' also disables other firewalls).
        echo "  Repair the part named above: daemon/loginmon/timers: nftban health fix services;"
        echo "  GeoIP: nftban geoip update; rules: see 'nftban health' before any rebuild"

        # Return failure only for critical issues
        if [[ $critical_failures -gt 0 ]]; then
            return 1
        fi
        rm -f "$NFTBAN_DISABLE_RECORD" 2>/dev/null || true   # DEGRADED (non-critical) still counts as enabled
        return 0
    fi
}

# =============================================================================
# v1.235 row 486: disable / enable contract
# (NFTBAN_ROADMAP/CLI_AUDIT_V1235/ROW486_BEHAVIOUR_CONTRACT_V1235.md §2, owner decisions final)
#   D4 never stop/disable/enable/mask another manager's service (nftables.service,
#      suricata.service); D5 no re-setup: a unit record preserves per-unit choices;
#   U1 disable persists across reboot: the NFTBan-owned boot projection is INERT
#      while disabled; without --flush-rules the kernel rules stay until the reboot;
#   D2 --flush-rules removes ONLY NFTBan-owned enforcement: delete (never flush-only)
#      ip/ip6 nftban, plus NFTBan's own SYNPROXY rules in the foreign raw tables.
# =============================================================================
NFTBAN_DISABLE_RECORD="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/disable-units.state"

# NFTBan units that disable/enable manage. Excluded on purpose: the early-boot safety
# units (they must stay armed while disabled), the commit-confirm boot unit, transient
# commit-confirm rollback units, and template units.
_nftban_managed_units() {
    { systemctl list-unit-files --no-legend --plain 'nftban*' 'nftband*' 2>/dev/null || true; } \
      | awk '{print $1}' \
      | awk '!/^nftban-boot-(bypass|bypass-guard|normal)\.service$/ \
             && !/^nftban-commit-confirm-boot\.service$/ \
             && !/^nftban-commit-rollback/ && !/@\./ && NF'
}

# Write the unit record ONCE (a repeated disable never overwrites the original state).
_nftban_record_units() {
    local rec="$NFTBAN_DISABLE_RECORD" tmp u en ac
    if [[ -f "$rec" ]]; then
        echo "  Unit record kept ($(sed -n 's/^# recorded_at=//p' "$rec")): a repeated disable never overwrites it."
        return 0
    fi
    mkdir -p "$(dirname "$rec")" || return 1
    tmp=$(mktemp "${rec}.XXXXXX") || return 1
    {
        echo "# NFTBan unit record: written by 'nftban disable all', read by 'nftban enable'"
        echo "# recorded_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        while IFS= read -r u; do
            [[ -n "$u" ]] || continue
            en=$(systemctl is-enabled "$u" 2>/dev/null) || true
            ac=$(systemctl is-active "$u" 2>/dev/null) || true
            printf '%s\t%s\t%s\n' "$u" "${en:-unknown}" "${ac:-unknown}"
        done < <(_nftban_managed_units)
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$rec" || { rm -f "$tmp"; return 1; }
    echo "  Unit record written: $rec"
}


# _nftban_restore_unit <unit> <core|module:on|module:off>
# Decide one unit on `nftban enable` (contract §2.1): a unit the operator masked stays
# masked; a module-tied unit follows the module switch AS IT IS NOW (a setting changed
# while disabled wins); a core unit follows the unit record (absent record or absent
# entry = enable). Prints exactly what it did and why.
_nftban_restore_unit() {
    local u="$1" class="$2" want="on" en="" recst=""
    [[ -n "$(systemctl list-unit-files --no-legend "$u" 2>/dev/null || true)" ]] || return 0   # unit not installed
    en=$(systemctl is-enabled "$u" 2>/dev/null) || true
    case "$en" in
        masked) echo "  ⏸  left masked (operator choice): $u"; return 0 ;;
        static) return 0 ;;
    esac
    case "$class" in
        module:on)  want="on" ;;
        module:off) want="off" ;;
        core)
            if [[ -f "$NFTBAN_DISABLE_RECORD" ]]; then
                # v1.241: a record with the daemon itself disabled was written before NFTBan was ever active
                # (refused installation, then 'disable all'). It holds no choice to keep, and following it
                # leaves the rebuild without the daemon it needs: enable could never succeed.
                recst=$(awk -F'\t' -v u="$u" '$1==u{r=$2} $1=="nftband.socket"||$1=="nftband.service"{if($2=="disabled")d=1;else a=1}
                    END{if(a||!d)print r}' "$NFTBAN_DISABLE_RECORD")
                [[ -n "$recst" && "$recst" != "enabled" ]] && want="off"
            fi ;;
    esac
    if [[ "$want" == "off" ]]; then
        echo "  ⏸  left disabled ($([[ -n "$recst" ]] && echo "recorded as $recst before disable" || echo "module switched off")): $u"
        return 0
    fi
    if systemctl enable "$u" >/dev/null 2>&1 && systemctl start "$u" >/dev/null 2>&1; then
        echo "  ✅ Enabled & started: $u"
    else
        echo "  ❌ Could not enable/start: $u" >&2
    fi
}

# _nftban_switch_on <file-without-.local> <KEY> <default true|false> -> on|off (.local wins)
_nftban_switch_on() {
    local v="$3" f line
    for f in "$1" "$1.local"; do
        [[ -r "$f" ]] || continue
        while IFS= read -r line; do
            case "$line" in "$2"=*) v="${line#"$2"=}"; v="${v//\"/}"; v="${v//\'/}" ;; esac
        done < "$f"
    done
    [[ "$v" == "true" ]] && echo on || echo off
}

# Disable all NFTBan services (emergency mode)
# Usage: nftban_disable_all [--flush-rules]
nftban_disable_all() {
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (disable services)" >&2
        return 1
    fi
    local flush_rules=false arg rc=0
    for arg in "$@"; do
        case "$arg" in --flush-rules) flush_rules=true ;; esac
    done
    # v1.235 K2/K2-c: an INVALID or UNKNOWN stored choice is not read as on or off; nothing changes.
    if ! nftban_master_switch_on && [[ "$(nftban_master_switch_state)" != off ]]; then
        echo "REFUSED: nftban disable: NFTBan master switch is $(nftban_master_switch_invalid_text); nothing was changed." >&2
        echo "  Fix it, then retry. Emergency (this boot only): kernel parameter nftban=disabled." >&2
        return 1
    fi

    echo "EMERGENCY: Disabling all NFTBan services..."

    # 1. Record the current unit state (once), BEFORE changing anything.
    if ! _nftban_record_units; then
        echo "  WARNING: unit record could not be written: 'nftban enable' will restore units from configuration" >&2
    fi

    # 2. Stop and disable NFTBan units only. nftables.service and suricata.service are
    #    other managers' services and are never touched (D4). Masked units stay masked.
    local u en
    while IFS= read -r u; do
        [[ -n "$u" ]] || continue
        en=$(systemctl is-enabled "$u" 2>/dev/null) || true
        # v1.235 audit H5 (owner U1): a plain disable keeps the rules until reboot. Up to v1.241 a
        # stop of nftban-firewall-init.service deleted ip/ip6 nftban (ExecStop, removed in v1.242;
        # an operator's copy in /etc/systemd can still have it), so it is only disabled here (not
        # started at the next boot); --flush-rules removes the NFTBan tables in its own step below.
        [[ "$u" == "nftban-firewall-init.service" ]] || systemctl stop "$u" 2>/dev/null || true
        if [[ "$en" == "enabled" ]]; then
            systemctl disable "$u" 2>/dev/null || true
        fi
    done < <(_nftban_managed_units)
    echo "  NFTBan daemon, socket, exporter, monitors and timers stopped and disabled."

    # 3. Stored choice off.
    _nftban_set_config "NFTBAN_ENABLED" "false"

    # 4. Disabled persists across reboot (U1): publish the INERT boot projection through
    #    the single publication authority. The early-boot guard (nftban-boot-normal)
    #    re-applies this before nftables.service if this step fails.
    local _inert_err=""
    if _inert_err=$(nftban firewall render-boot --inert --quiet 2>&1 >/dev/null); then
        echo "  Boot projection set INERT: no NFTBan rule will load at the next boot."
    else
        # v1.235 audit K5: say WHY (e.g. refused under a D10 hold); it used to be discarded.
        echo "  WARNING: inert boot projection could NOT be published now; the early-boot guard enforces it at the next boot" >&2
        [[ -n "$_inert_err" ]] && printf '    cause: %s\n' "${_inert_err//$'\n'/ | }" >&2
        rc=1
    fi

    # 5. --flush-rules: remove NFTBan-owned enforcement only (D2), verified from the kernel.
    if [[ "$flush_rules" == "true" ]]; then
        echo "  Removing NFTBan-owned firewall rules (foreign tables and rules are not touched)..."
        if command -v nft >/dev/null 2>&1; then
            local fam
            for fam in ip ip6; do
                nftban_nft_write delete table "$fam" nftban 2>/dev/null || true
            done
            if ! declare -F _nft_cleanup_synproxy_raw >/dev/null 2>&1; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_fragment.sh" 2>/dev/null || true
            fi
            if declare -F _nft_cleanup_synproxy_raw >/dev/null 2>&1; then
                _nft_cleanup_synproxy_raw >/dev/null 2>&1 || echo "  WARNING: NFTBan SYNPROXY raw rules could not be fully removed (see: nft -a list chain ip raw prerouting)" >&2
            fi
            local tables
            if tables=$(nft list tables 2>&1); then
                if grep -qxE 'table (ip|ip6) nftban' < <(printf '%s\n' "$tables" 2>/dev/null); then
                    echo "  ERROR: NFTBan tables are STILL present in the kernel:" >&2
                    grep -xE 'table (ip|ip6) nftban' < <(printf '%s\n' "$tables" 2>/dev/null) | sed 's/^/    /' >&2
                    rc=1
                else
                    echo "  Verified: no NFTBan table in the kernel (foreign tables untouched)."
                fi
            else
                echo "  WARNING: kernel tables could not be read; removal NOT verified: $tables" >&2
                rc=1
            fi
        else
            echo "  ERROR: nft not available; NFTBan rules NOT removed" >&2
            rc=1
        fi
    fi

    echo ""
    echo "All NFTBan services stopped and disabled. Your settings and module choices are kept."
    if [[ "$flush_rules" == "false" ]]; then
        echo "  NFTBan firewall rules remain active in the kernel UNTIL THE NEXT REBOOT (unmanaged);"
        echo "  after a reboot no NFTBan rule loads. Foreign rules are not affected."
        echo "  To remove NFTBan's rules now: nftban disable all --flush-rules"
    fi
    echo ""
    echo "To re-enable: nftban enable"
    return "$rc"
}

# Clear systemd start-limit-hit state before starting a service.
# When a service crashes repeatedly, systemd stops retrying and marks
# it as failed with 'start-limit-hit'. A subsequent 'systemctl start'
# will fail silently. This function clears that state first.
# v1.242: also for an inactive unit. A start that ExecCondition skips counts for the
# limit too, but leaves the unit inactive and not failed.
# Usage: nftban_service_clear_failed "nftband.service"
nftban_service_clear_failed() {
    local unit="$1"
    local state
    state=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null) || return 0
    if [[ "$state" == "failed" || "$state" == "inactive" ]]; then
        systemctl reset-failed "$unit" 2>/dev/null || true
    fi
}

# Safe daemon restart: clear start-limit-hit then restart.
# This is the ONLY correct way to restart nftband after a crash loop.
# Usage: nftban_daemon_restart
nftban_daemon_restart() {
    nftban_service_clear_failed "nftband.service"
    nftban_service_clear_failed "nftband.socket"
    systemctl restart nftband.service
}

# Safe daemon start: clear start-limit-hit then start.
# Usage: nftban_daemon_start
nftban_daemon_start() {
    nftban_service_clear_failed "nftband.service"
    nftban_service_clear_failed "nftband.socket"
    systemctl start nftband.service && return 0
    # v1.242 (BUG-REBUILD-STEP8-DAEMON-RESTART-DENIED-IN-NFTBAND-T-EL9): inside a service on
    # Enterprise Linux with SELinux the CLI may not start units. nftband.socket starts the
    # daemon on the first request, which needs no such permission.
    declare -F nft_ipc_is_daemon_running >/dev/null 2>&1 && nft_ipc_is_daemon_running
}

# nftban_nftables_conflict_units: the services nftables.service names in Conflicts=, one per line.
# SUSE: firewalld.service. Enterprise Linux and Debian: none.
nftban_nftables_conflict_units() {
    local u
    local -a units=()
    # The CLI runs with an IFS without the space, so the list is split here explicitly.
    IFS=' ' read -ra units <<< "$(systemctl show -p Conflicts --value nftables.service 2>/dev/null)" || true
    for u in "${units[@]}"; do [[ "$u" != *.service ]] || echo "$u"; done
}

# nftban_nftables_leave_alone: may NFTBan start nftables.service now? Prints why not.
#   rc 0  yes: start it (always on Enterprise Linux and Debian)
#   rc 1  no: systemd would stop another running firewall, which NFTBan never changes
#   rc 2  no: SUSE's unit runs "flush ruleset" first, and rules are loaded (NFTBan's own, Docker's, ...).
#         The NFTBan rules do not need the unit now; nftban-boot-content.service starts it at boot.
nftban_nftables_leave_alone() {
    local u tables units
    units=$(nftban_nftables_conflict_units)
    [[ -n "$units" ]] || return 0
    ! systemctl is-active --quiet nftables.service 2>/dev/null || { echo "it runs already"; return 2; }
    while IFS= read -r u; do
        systemctl is-active --quiet "$u" 2>/dev/null || continue
        echo "systemd would stop $u, which NFTBan never changes. See: nftban health conflicts"; return 1
    done <<< "$units"
    if ! tables=$(nft list tables 2>/dev/null) || [[ -n "$tables" ]]; then
        echo "on this system it clears all loaded rules when it starts, also those of other programs. It starts at the next boot"; return 2
    fi
    return 0
}

# Start nftables.service where that does no harm (above). rc 1 = not started, with the reason.
nftban_nftables_start() {
    local why rc=0
    why=$(nftban_nftables_leave_alone) || rc=$?
    case $rc in
        0) systemctl start nftables.service ;;
        2) echo "  nftables.service was not started: $why." ;;
        *) echo "ERROR: nftables.service was not started: $why" >&2; return 1 ;;
    esac
}

# Start a specific service if enabled
# Usage: nftban_service_start "suricata"
nftban_service_start() {
    local service="$1"

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (start services)" >&2
        return 1
    fi

    # Check if enabled first
    if ! nftban_service_is_enabled "$service"; then
        echo "Service '$service' is disabled in configuration" >&2
        return 1
    fi

    case "$service" in
        nftables)
            nftban_nftables_start
            ;;
        suricata)
            systemctl start suricata.service
            ;;
        login|login_monitor)
            # v1.48.0: Login monitoring handled by nftband daemon loginmon module
            echo "Login monitoring is part of the nftband daemon (loginmon module)"
            echo "Starting nftband daemon..."
            nftban_daemon_start
            ;;
        nftban|nftband)
            nftban_daemon_start
            ;;
        *)
            echo "Unknown service: $service" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# STATUS FUNCTIONS
# =============================================================================

# Get status of all services
# Usage: nftban_services_status [--json]
nftban_services_status() {
    local json_mode="${1:-}"
    _nftban_load_services_config

    if [[ "$json_mode" == "--json" ]]; then
        _nftban_services_status_json
        return
    fi

    echo "NFTBan Service Status"
    echo "====================="
    echo ""

    # Master switch
    local _ms_rc=0
    nftban_is_enabled || _ms_rc=$?
    if [[ $_ms_rc -eq 2 ]]; then
        echo "Master Switch: $(nftban_master_switch_invalid_text) — not read as enabled or disabled"
    elif [[ $_ms_rc -eq 0 ]]; then
        echo "Master Switch: ENABLED"
    else
        echo "Master Switch: DISABLED"
        if grep -q 'nftban=disabled' /proc/cmdline 2>/dev/null; then
            echo "  (Disabled via kernel parameter)"
        fi
    fi
    echo ""

    # Individual services
    echo "Services:"

    # NFTables
    local nft_enabled="disabled"
    nftban_service_is_enabled "nftables" && nft_enabled="enabled"
    local nft_status
    nft_status=$(systemctl is-active nftables.service 2>/dev/null || echo "inactive")
    echo "  nftables:  config=$nft_enabled, systemd=$nft_status"

    # Suricata
    if command -v suricata &>/dev/null; then
        local suri_enabled="disabled"
        nftban_service_is_enabled "suricata" && suri_enabled="enabled"
        local suri_status
        suri_status=$(systemctl is-active suricata.service 2>/dev/null || echo "inactive")
        echo "  suricata:  config=$suri_enabled, systemd=$suri_status"
    else
        echo "  suricata:  not installed"
    fi

    # Login Monitor
    local login_enabled="disabled"
    nftban_service_is_enabled "login" && login_enabled="enabled"
    local login_status
    local login_svc="${NFTBAN_SERVICE_LOGIN_MONITOR:-nftban-login-monitor.service}"
    login_status=$(systemctl is-active "$login_svc" 2>/dev/null || echo "inactive")
    echo "  login:     config=$login_enabled, systemd=$login_status"

    echo ""
}

_nftban_services_status_json() {
    # v1.235 K2: INVALID is reported as such, never as true/false (master_enabled = null).
    local master_enabled="false" _ms_rc=0
    nftban_is_enabled || _ms_rc=$?
    case "$_ms_rc" in 0) master_enabled="true" ;; 2) master_enabled="null" ;; esac

    local nft_config="false"
    nftban_service_is_enabled "nftables" && nft_config="true"
    local nft_status
    nft_status=$(systemctl is-active nftables.service 2>/dev/null || echo "inactive")

    local suri_config="false"
    nftban_service_is_enabled "suricata" && suri_config="true"
    local suri_status
    suri_status=$(systemctl is-active suricata.service 2>/dev/null || echo "inactive")

    local login_config="false"
    nftban_service_is_enabled "login" && login_config="true"
    local login_status
    local login_svc="${NFTBAN_SERVICE_LOGIN_MONITOR:-nftban-login-monitor.service}"
    login_status=$(systemctl is-active "$login_svc" 2>/dev/null || echo "inactive")

    cat <<EOF
{
  "master_enabled": $master_enabled,
  "services": {
    "nftables": {"config_enabled": $nft_config, "status": "$nft_status"},
    "suricata": {"config_enabled": $suri_config, "status": "$suri_status"},
    "login_monitor": {"config_enabled": $login_config, "status": "$login_status"}
  }
}
EOF
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Set a config value in the local override file
_nftban_set_config() {
    local key="$1"
    local value="$2"
    local file="${NFTBAN_SERVICES_LOCAL}"

    # Create local file if doesn't exist
    if [[ ! -f "$file" ]]; then
        mkdir -p "$(dirname "$file")" || return 1
        cat > "$file" <<'EOF'
# NFTBan Services - Local Overrides
# This file overrides settings from services.conf
EOF
        chmod 640 "$file"
        chown root:nftban "$file" 2>/dev/null || true
    fi

    # Update or add the key
    if grep -q "^${key}=" "$file" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=\"${value}\"|" "$file"
    else
        echo "${key}=\"${value}\"" >> "$file"
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_is_enabled
export -f nftban_service_is_enabled
export -f nftban_enable_all
export -f nftban_disable_all
export -f nftban_service_clear_failed
export -f nftban_daemon_restart
export -f nftban_daemon_start
export -f nftban_service_start
export -f nftban_nftables_start
export -f nftban_nftables_leave_alone
export -f nftban_nftables_conflict_units
export -f nftban_services_status

# =============================================================================
# LICENSE
# =============================================================================
# Mozilla Public License 2.0 (MPL-2.0)
# Copyright (c) 2024-2026 Antonios Voulvoulis
# Contact: contact@nftban.com | Website: https://nftban.com
# =============================================================================
