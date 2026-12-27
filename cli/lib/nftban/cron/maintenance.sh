#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan - Maintenance Script (Always Active)
# =============================================================================
# meta:name="maintenance"
# meta:type="script"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Runs critical safety checks (SSH monitoring, autoheal, IP changes)"
# meta:inventory.files=""
# meta:inventory.binaries="systemctl,nft"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units="nftban-maintenance.timer"
# meta:inventory.network=""
# meta:inventory.privileges="nft read/write via IPC"
# =============================================================================

set -Eeuo pipefail

# =============================================================================
# IPC CLIENT (Single-Writer Architecture)
# =============================================================================
# All nft WRITE operations go through daemon via IPC
# See: ARCHITECTURE-NFT-POLICY.md

# Source IPC client library
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/nft_ipc.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" || return 1
else
    echo "FATAL: nft_ipc.sh not found - cannot perform firewall operations" >&2
    exit 1
fi

# Source timestamp library (graceful fallback)
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_timestamp.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_timestamp.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_timestamp.sh" || return 1
fi

# Source file utilities library (graceful fallback)
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_file_utils.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh" || return 1
fi
IFS=$'\n\t'
umask 027

# v1.228.4 PR-3 typed nft probe authority. Sourced early so every probe on this
# path is typed. NOTE: the script-scope IFS above is exactly why the old unquoted
# "$NFTBAN_TABLE_IPV4" expansions reached nft as one fused argv element.
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh"
_MAINT_PROBE_UNREADABLE=0
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/log_append.sh" || true
# Without it (an update that is only half unpacked) the work goes on; only the log lines are missing.
declare -F nftban_log_append >/dev/null || nftban_log_append() { cat >/dev/null; }

# =============================================================================
# CONFIGURATION
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true
# v1.19.0: Source .local override (user customizations survive package updates)
# IMPL-1: ensure _source_local helper is defined (env.sh is idempotent)
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
_source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"

# NFTables table names (must match nft_schema.sh)
: "${NFTBAN_TABLE_IPV4:=ip nftban}"
: "${NFTBAN_TABLE_IPV6:=ip6 nftban}"

LOGFILE="${NFTBAN_LOG_DIR}/maintenance.log"

# =============================================================================
# LOGGING
# =============================================================================

log() {
    local level="$1"
    shift
    # BUG-L65 FIX: Strip ANSI escape codes before writing to log file
    # Terminal output keeps colors, file output is clean
    local msg
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
    echo "$msg"
    nftban_log_line "$LOGFILE" "$(sed -r 's/\x1B\[[0-9;]*[A-Za-z]//g' <<<"$msg")" || true
}

# v1.193.0 PR-B (table-absent maintenance-log noise): a single 'no-table' sample
# from nftban_ssh_apply_state can be a TRANSIENT firewall transition window
# (a rebuild/reload re-applying the schema) rather than a genuine absence. Before
# emitting the noisy "table absent" WARN, re-probe the LIVE nftban table a few
# times over a short bounded grace. If it reappears → transient → caller logs a
# quiet INFO instead. If still absent across the grace → GENUINE table-absent
# (e.g. while install_state COMMITTED) → caller logs the WARN (real failure kept).
# This ONLY changes the maintenance LOG path; it does not touch the FW-transition
# harm counter (table_absent_while_committed_count), firewall load/rebuild
# semantics, install_state, or any set. Returns 0 = genuinely absent, 1 = transient.
# A1 central-comms: emit a system IP-change notice through the CENTRAL mail authority
# instead of a direct root mailer (which silently failed on daemonless/minimal hosts and
# hardcoded the root recipient). INFO-severity operational notice; recipient terminates at
# NFTBAN_MAIL_RECIPIENT. No direct transport, no hardcoded recipient.
_maint_mail_ready() {   # v1.242: this script reads only nftban.conf; load the mail library and its settings
    if ! declare -F nftban_mail_alert >/dev/null 2>&1 && [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh" 2>/dev/null || true
    fi
    declare -F nftban_mail_load_config >/dev/null 2>&1 && nftban_mail_load_config
    return 0
}
_maint_ipchange_alert() {
    local family="$1" ip="$2"
    _maint_mail_ready
    if ! declare -F nftban_mail_alert >/dev/null 2>&1; then
        log "WARN" "central mail authority unavailable — ${family} change notice not sent (no direct fallback)"
        return 0
    fi
    local host; host=$(hostname 2>/dev/null)
    nftban_mail_alert \
        "[NFTBan] ${family} Address Auto-Updated on ${host}" \
        "NFTBan info (INFO/operational): system ${family} changed to ${ip}, auto-whitelisted and firewall reloaded on ${host} at $(date)." \
        "" || true
}

# v1.228.4 PR-3: TYPED re-check. Returns 0 only for a table that is VERIFIABLY
# absent across the whole grace window. A window in which the ruleset could not be
# READ returns 2 — neither "absent" nor "present", so the caller cannot collapse it.
#
# The old form expanded $_tbl UNQUOTED under the script-scope IFS=$'\n\t' set at
# line 48, so "ip nftban" did NOT word-split and reached nft as ONE argv element.
# The typed probe takes family and table as separate parameters, making that class
# of defect unrepresentable.
_maint_table_absent_confirmed() {
    local _fam="${1:-ip}" _tab="${2:-nftban}" _i
    for _i in 1 2 3; do
        sleep "${_MAINT_TABLE_RECHECK_SLEEP:-0.4}"
        nftban_nft_probe_table "$_fam" "$_tab" maintenance || true
        case "$NFTBAN_NFT_PROBE_VERDICT" in
            PRESENT)     return 1 ;;   # reappeared → transient transition window
            CANNOT_READ) return 2 ;;   # unreadable → absence is NOT established
        esac
    done
    return 0   # ABSENT across the whole grace window → genuine
}

# =============================================================================
# LOCKING (Prevent concurrent runs)
# =============================================================================
# NOTE: Locking is handled by systemd via flock (see nftban-maintenance.service)
# The flock command wraps this script: flock -n /run/nftban-writers/maintenance.lock
# (v1.238; v1.239: the only maintenance lock, the old /run/nftban copy is no longer taken).
# This means systemd creates the lock file BEFORE the script runs.
# DO NOT add internal lock checks here - they conflict with flock and cause
# "Maintenance already running (lock exists)" false positives.
# =============================================================================

acquire_lock() {
    # v1.238: the lock is held by the unit's flock(1) wrapper. This script never writes into
    # or removes the lock file: it used to write its PID there and rm -f it on exit while the
    # wrapper still held it, so a run starting in that window locked a NEW inode (two runs).
    # The unit's state (systemctl) is what nftban health reports.
    :
}

release_lock() {
    # The flock is released by the kernel when the wrapper exits; nothing to clean up.
    :
}

trap release_lock EXIT

# =============================================================================
# MAIN MAINTENANCE TASKS
# =============================================================================

# v1.235 (BUG-PORTSCAN-CLASSIC-CURSOR-SHARED-BY-DAEMON-AND-MAINTENANCE-PLANES): what the
# daemon itself reports about its portscan plane, from its EXISTING `modules` IPC method
# (the same read cmd_login.sh uses). Prints ACTIVE only when the reply lists portscan
# running in classic mode; NOT_REPORTED, NOT_CLASSIC_RUNNING (<running> <mode>) or UNKNOWN
# otherwise. Only ACTIVE lets maintenance step 7 skip ingestion.
_maint_portscan_daemon_plane() {
    local sock="${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock" resp="" rm=""
    if [[ -S "$sock" ]] && command -v socat >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
       && resp="$(echo '{"method":"modules","params":{}}' | timeout 5 socat -t 5 - "UNIX-CONNECT:${sock}" 2>/dev/null)" \
       && rm="$(jq -r '[.data[]? | select(.name == "portscan") | "\(.running) \(.extra.mode // "")"][0] // "absent"' <<<"$resp" 2>/dev/null)" \
       && [[ -n "$rm" ]]; then
        case "$rm" in
            "true classic") echo "ACTIVE" ;;
            absent)         echo "NOT_REPORTED" ;;
            *)              echo "NOT_CLASSIC_RUNNING (${rm})" ;;
        esac
    else
        echo "UNKNOWN"
    fi
    return 0
}

main() {
    acquire_lock

    log "INFO" "NFTBan Maintenance Starting"

    # v1.235 (owner 2026-10-10): maintenance reloads, edits rules and runs autoheal. Without
    # firewall authority (refused / interrupted / failed install, disabled, bypass) it changes
    # nothing — "lockout prevention" never grants itself authority. The unit's ExecCondition
    # normally skips the run earlier; this is the same decision for a manual run.
    local _maint_auth
    if ! _maint_auth="$(_nft_ipc_authority)"; then
        log "WARN" "SKIPPED: NFTBan has no firewall authority on this host (${_maint_auth#DENIED }) — no reload, no rule change, no repair"
        return 0
    fi

    # v1.32.0: Cache table existence check (avoids 4 redundant kernel calls)
    # v1.228.4 PR-3: typed. "not available" now distinguishes ABSENT from
    # CANNOT_READ; the latter marks the whole run as failed rather than silently
    # gating features off as though the firewall were simply not there.
    local _nft_table_available=false
    nftban_nft_probe_table ip nftban maintenance || true
    case "$NFTBAN_NFT_PROBE_VERDICT" in
        PRESENT)
            _nft_table_available=true ;;
        CANNOT_READ)
            _MAINT_PROBE_UNREADABLE=1
            log "ERROR" "Cannot read the nftables ruleset — firewall state is UNKNOWN, not absent."
            log "ERROR" "$(nftban_nft_probe_diagnostic)"
            ;;
    esac

    # ==========================================================================
    # 1. SSH Port Monitoring (CRITICAL - Lockout Prevention)
    # ==========================================================================
    log "INFO" "[1/10] Checking SSH port configuration..."

    # Auto-detect current SSH port(s). v1.145 PR-B: use the union detector
    # (ListenAddress-aware, multi-port) instead of scalar `head -1` sshd_config
    # parsing. SSH_PORTS = full union for firewall ENFORCEMENT (every real
    # listener port protected, lockout-safe); SSH_PORT = primary for the
    # single-value whitelist/state/alert logic below (display/back-compat).
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_port_detect.sh" 2>/dev/null || true
    SSH_PORTS=()
    if declare -f nftban_detect_ssh_ports >/dev/null 2>&1; then
        mapfile -t SSH_PORTS < <(nftban_detect_ssh_ports || true)
    fi
    [[ ${#SSH_PORTS[@]} -eq 0 ]] && SSH_PORTS=(22)
    SSH_PORT="${SSH_PORTS[0]}"

    # Check if SSH port is whitelisted
    SSH_WHITELIST="${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf"
    SSH_PORT_STATE="${NFTBAN_DATA_DIR}/state/ssh_port_alert.state"
    # Track the currently active SSH port (for cleanup when port changes back)
    SSH_PORT_ACTIVE="${NFTBAN_DATA_DIR}/state/ssh_port_active.state"

    if [[ -f "$SSH_WHITELIST" ]]; then
        # Check if current SSH port is in whitelist (format: PORT/PROTOCOL)
        if grep -qE "^${SSH_PORT}/(T|tcp)" "$SSH_WHITELIST" 2>/dev/null; then
            log "INFO" "SSH port check: config OK (port $SSH_PORT whitelisted)"

            # v1.145 PR-C2: re-probe the LIVE kernel (NEVER the once-cached
            # _nft_table_available) immediately before applying. A table absent
            # at timer-start but present now must not be skipped; conversely
            # state must not advance when the kernel is not actually ready.
            # Ensure EVERY detected SSH port is in BOTH tcp_ports_in AND
            # ssh_ports (additive, idempotent). Removal stays conservative.
            local _apply_state _sp _set
            _apply_state=$(nftban_ssh_apply_state "${NFTBAN_TABLE_IPV4}" 2>/dev/null || echo no-table)
            case "$_apply_state" in
                ready)
                    for _sp in "${SSH_PORTS[@]}"; do
                        for _set in tcp_ports_in ssh_ports; do
                            if ! nft list set ${NFTBAN_TABLE_IPV4} "$_set" 2>/dev/null | grep -qw "$_sp"; then
                                log "WARN" "SSH port $_sp missing from $_set - auto-fixing (both-set parity)..."
                                nft_ipc_add_element "${NFTBAN_TABLE_IPV4}" "$_set" "$_sp" 2>/dev/null || true
                                nft_ipc_add_element "${NFTBAN_TABLE_IPV6}" "$_set" "$_sp" 2>/dev/null || true
                            fi
                        done
                    done
                    # Clear alert state + refresh active-port marker ONLY when the
                    # kernel is verified ready (PR-C2: never claim success blind).
                    rm -f "$SSH_PORT_STATE" 2>/dev/null || true
                    mkdir -p "${NFTBAN_DATA_DIR}/state" || return 1
                    echo "$SSH_PORT" > "${SSH_PORT_ACTIVE}.tmp" && mv -f "${SSH_PORT_ACTIVE}.tmp" "$SSH_PORT_ACTIVE"
                    ;;
                no-table)
                    # v1.193.0 PR-B: suppress transient transition-window noise.
                    # v1.228.4 PR-3: three outcomes, not two. The message that ran
                    # ~927 times per host claimed ABSENCE when the real condition was
                    # UNREADABILITY — the ruleset was present and fine.
                    _maint_table_absent_confirmed ip nftban
                    case $? in
                        0)  log "WARN" "nftban firewall table VERIFIED ABSENT — SSH-port enforcement skipped this run (state NOT advanced). Run: nftban firewall reload" ;;
                        1)  log "INFO" "nftban table briefly unavailable during a firewall transition (re-sample shows it present) — SSH-port enforcement deferred to next run; no action needed." ;;
                        2)  _MAINT_PROBE_UNREADABLE=1
                            log "ERROR" "Cannot read the nftables ruleset — firewall presence is UNKNOWN, NOT absent. SSH-port enforcement skipped."
                            log "ERROR" "$(nftban_nft_probe_diagnostic)"
                            log "ERROR" "No remediation is suggested from an unknown cause — diagnose the unit sandbox first." ;;
                    esac
                    ;;
                cannot-read)
                    # v1.228.4 PR-3: the read FAILED. Existence is unknown, so no
                    # claim of absence and no remediation advice is emitted.
                    _MAINT_PROBE_UNREADABLE=1
                    log "ERROR" "Cannot read the nftables ruleset — firewall presence is UNKNOWN, NOT absent. SSH-port enforcement skipped."
                    log "ERROR" "$(nftban_nft_probe_diagnostic)"
                    log "ERROR" "No remediation is suggested from an unknown cause — diagnose the unit sandbox first."
                    ;;
                no-sets)
                    log "WARN" "nftban set-driven schema (tcp_ports_in/ssh_ports) not loaded — SSH-port enforcement skipped (state NOT advanced). Run: nftban firewall reload"
                    ;;
            esac
        else
            # Check if we already alerted about this port change
            if [[ -f "$SSH_PORT_STATE" ]]; then
                LAST_ALERT_PORT=$(cat "$SSH_PORT_STATE" 2>/dev/null || echo "")
                if [[ "$LAST_ALERT_PORT" == "$SSH_PORT" ]]; then
                    # Already alerted about this port, skip alert (no spam)
                    # C10 fix: use 'true' instead of 'return 0' to continue remaining maintenance tasks
                    log "INFO" "SSH port $SSH_PORT already updated (waiting for firewall reload)"
                    true
                fi
            fi

            # SSH port changed but not whitelisted - AUTO-FIX
            log "WARN" "SSH port changed to $SSH_PORT but not whitelisted!"
            log "INFO" "Auto-updating SSH port whitelist (lockout prevention)..."

            # Get the OLD SSH port that was auto-added (for cleanup)
            OLD_SSH_PORT=""
            if [[ -f "$SSH_PORT_ACTIVE" ]]; then
                OLD_SSH_PORT=$(cat "$SSH_PORT_ACTIVE" 2>/dev/null || echo "")
                # Validate it's a number and different from current
                if [[ -n "$OLD_SSH_PORT" ]] && [[ "$OLD_SSH_PORT" =~ ^[0-9]+$ ]] && [[ "$OLD_SSH_PORT" != "$SSH_PORT" ]]; then
                    log "INFO" "Detected old SSH port $OLD_SSH_PORT (will be removed from firewall)"
                else
                    OLD_SSH_PORT=""
                fi
            fi

            # Backup old whitelist (use library timestamp with fallback)
            local backup_timestamp
            if declare -f nftban_timestamp_file >/dev/null 2>&1; then
                backup_timestamp=$(nftban_timestamp_file)
            else
                backup_timestamp=$(date +%Y%m%d_%H%M%S)
            fi
            cp "$SSH_WHITELIST" "${SSH_WHITELIST}.backup.${backup_timestamp}"

            # Update whitelist with new SSH port (format: PORT/PROTOCOL)
            # v1.59.1 TOCTOU: Atomic write — temp+chmod+mv (prevents window with wrong perms)
            cat > "${SSH_WHITELIST}.tmp" <<EOF
# SSH port auto-updated by maintenance: $(date '+%Y-%m-%d %H:%M:%S')
# DO NOT DELETE - LOCKOUT RISK!
# Port format: PORT/PROTOCOL where PROTOCOL = T/tcp, U/udp, or B/both
${SSH_PORT}/T
EOF
            chmod 644 "${SSH_WHITELIST}.tmp"
            mv -f "${SSH_WHITELIST}.tmp" "$SSH_WHITELIST"

            log "INFO" "SSH port $SSH_PORT added to whitelist"

            # Firewall update for the changed SSH port. v1.145 PR-C2: re-probe
            # the LIVE kernel (never the once-cached _nft_table_available);
            # add-before-delete; VERIFY both sets carry the new port; advance the
            # active-port state ONLY on verified kernel success.
            log "INFO" "Applying SSH-port change to firewall (verified)..."
            local _kernel_applied=false _old_port_note="was not removed"   # v1.242 (B1-100): what the mail says
            local _autofix_state
            _autofix_state=$(nftban_ssh_apply_state "${NFTBAN_TABLE_IPV4}" 2>/dev/null || echo no-table)
            if [[ "$_autofix_state" == "ready" ]]; then
                # FIRST: add the NEW port to BOTH sets (IPv4+IPv6) before removing old.
                nft_ipc_add_element "${NFTBAN_TABLE_IPV4}" tcp_ports_in "$SSH_PORT" 2>/dev/null || true
                nft_ipc_add_element "${NFTBAN_TABLE_IPV6}" tcp_ports_in "$SSH_PORT" 2>/dev/null || true
                nft_ipc_add_element "${NFTBAN_TABLE_IPV4}" ssh_ports "$SSH_PORT" 2>/dev/null || true
                nft_ipc_add_element "${NFTBAN_TABLE_IPV6}" ssh_ports "$SSH_PORT" 2>/dev/null || true

                # VERIFY the kernel actually carries the new port in BOTH sets.
                if nftban_ssh_port_in_both_sets "${NFTBAN_TABLE_IPV4}" "$SSH_PORT"; then
                    _kernel_applied=true
                    log "INFO" "SSH port $SSH_PORT verified in tcp_ports_in + ssh_ports (kernel applied)"
                    # THEN: conservatively remove the OLD port from BOTH sets,
                    # only if it is no longer a listener and not the active session.
                    if [[ -n "$OLD_SSH_PORT" ]]; then
                        local _active_ssh_port="${SSH_CLIENT:-}"; _active_ssh_port="${_active_ssh_port##* }"; local _old_still_listener=0 _u
                        for _u in "${SSH_PORTS[@]}"; do
                            if [[ "$_u" == "$OLD_SSH_PORT" ]]; then _old_still_listener=1; break; fi
                        done
                        if [[ "$_old_still_listener" -eq 0 && "$OLD_SSH_PORT" != "${_active_ssh_port:-}" ]]; then
                            log "INFO" "Removing stale old SSH port $OLD_SSH_PORT from firewall (both sets)..."
                            local _dset
                            _old_port_note="removed"
                            for _dset in tcp_ports_in ssh_ports; do
                                nft_ipc_delete_element "${NFTBAN_TABLE_IPV4}" "$_dset" "$OLD_SSH_PORT" 2>/dev/null || _old_port_note="was not removed everywhere"
                                nft_ipc_delete_element "${NFTBAN_TABLE_IPV6}" "$_dset" "$OLD_SSH_PORT" 2>/dev/null || _old_port_note="was not removed everywhere"
                            done
                        else
                            _old_port_note="is still open"
                            log "INFO" "Keeping old SSH port $OLD_SSH_PORT (still a listener or active session)"
                        fi
                    fi
                else
                    log "WARN" "SSH port $SSH_PORT NOT confirmed in kernel sets after add — apply incomplete, active state NOT advanced. Run: nftban firewall reload"
                fi
            elif [[ "$_autofix_state" == "no-sets" ]]; then
                log "WARN" "nftban set-driven schema not loaded (tcp_ports_in/ssh_ports missing) — SSH port whitelisted in config but NOT applied. Run: nftban firewall reload"
            else
                # v1.193.0 PR-B: suppress transient transition-window noise; keep genuine absence.
                if _maint_table_absent_confirmed "${NFTBAN_TABLE_IPV4}"; then
                    log "WARN" "nftban firewall table absent — SSH port whitelisted in config but NOT applied. Run: nftban firewall reload"
                else
                    log "INFO" "nftban table briefly unavailable during a firewall transition (re-sample shows it present) — SSH-port apply deferred to next run; no action needed."
                fi
            fi

            # Alert-dedup marker (independent of apply outcome — prevents spam).
            mkdir -p "${NFTBAN_DATA_DIR}/state" || return 1
            echo "$SSH_PORT" > "${SSH_PORT_STATE}.tmp" && mv -f "${SSH_PORT_STATE}.tmp" "$SSH_PORT_STATE"
            # v1.145 PR-C2: advance the ACTIVE-port marker ONLY on verified kernel
            # success — never record success when the kernel did not change.
            if [[ "$_kernel_applied" == "true" ]]; then
                echo "$SSH_PORT" > "${SSH_PORT_ACTIVE}.tmp" && mv -f "${SSH_PORT_ACTIVE}.tmp" "$SSH_PORT_ACTIVE"
            else
                log "WARN" "Active SSH-port state NOT advanced to $SSH_PORT (kernel apply unverified) — prevents a false 'applied' record."
            fi

            # Send alert via NFTBan unified mail mechanism (ONLY ONCE)
            if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/mail.conf" ]]; then
                local alert_msg="NFTBan Security Alert: SSH port changed to $SSH_PORT"
                [[ -n "$OLD_SSH_PORT" ]] && alert_msg+=", old port $OLD_SSH_PORT $_old_port_note"
                alert_msg+=", auto-whitelisted on $(hostname) at $(date) (kernel applied=$_kernel_applied)"
                _maint_mail_ready
                nftban_mail_send "$alert_msg" >/dev/null 2>&1 || log "WARN" "SSH port change: the mail notice was not sent"
            fi
        fi
    else
        # SSH whitelist missing - create it
        log "WARN" "SSH whitelist missing - creating..."
        mkdir -p "${NFTBAN_CONFIG_DIR}/ports.d" || return 1
        # v1.59.1 TOCTOU: Atomic write — temp+chmod+mv (prevents window with wrong perms)
        cat > "${SSH_WHITELIST}.tmp" <<EOF
# SSH port auto-added during maintenance: $(date '+%Y-%m-%d %H:%M:%S')
# DO NOT DELETE - LOCKOUT RISK!
# Port format: PORT/PROTOCOL where PROTOCOL = T/tcp, U/udp, or B/both
${SSH_PORT}/T
EOF
        chmod 644 "${SSH_WHITELIST}.tmp"
        mv -f "${SSH_WHITELIST}.tmp" "$SSH_WHITELIST"
        # Track this as the active SSH port (atomic write)
        mkdir -p "${NFTBAN_DATA_DIR}/state" || return 1
        echo "$SSH_PORT" > "${SSH_PORT_ACTIVE}.tmp" && mv -f "${SSH_PORT_ACTIVE}.tmp" "$SSH_PORT_ACTIVE"
        log "INFO" "Created SSH whitelist with port $SSH_PORT"
    fi

    # ==========================================================================
    # 1b. SYNPROXY Jump Order Check (CRITICAL - SSH Lockout Prevention)
    # ==========================================================================
    # v1.33.0: If DDoS SYNPROXY is enabled, its jump in the input chain MUST be
    # BEFORE 'ct state established,related accept'. Otherwise, notracked packets
    # (from SYNPROXY raw rules) never match conntrack and get dropped by policy,
    # causing SSH lockout for non-whitelisted IPs.
    if [[ "$_nft_table_available" == "true" ]]; then
        local family
        for family in ip ip6; do
            local table_fam="${family} nftban"
            # Check if SYNPROXY jump exists in the chain
            local synproxy_handle established_handle
            # v1.236: the handle reads and the move run in ONE write-boundary section, so a
            # replacement cannot renumber the handles in between.
            if ! nftban_writers_acquire; then
                log "WARN" "SYNPROXY order check skipped in ${family}: nft writes busy"
                continue
            fi
            synproxy_handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
                | grep 'jump ddos_synproxy' | grep -oP 'handle \K\d+' | head -1 || true)
            established_handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
                | grep 'ct state established,related accept' | grep -oP 'handle \K\d+' | head -1 || true)

            if [[ -n "$synproxy_handle" ]] && [[ -n "$established_handle" ]]; then
                # Both exist — check ordering (lower handle = earlier in chain)
                if [[ "$synproxy_handle" -gt "$established_handle" ]]; then
                    log "WARN" "SYNPROXY jump is AFTER established rule in ${family} — SSH lockout risk!"
                    log "INFO" "Auto-fixing: moving SYNPROXY jump before established rule..."
                    # Remove the misplaced jump
                    nft delete rule ${table_fam} input handle "$synproxy_handle" 2>/dev/null || true # nftban:held
                    # Re-insert before established,related  (nftban:held)
                    nft insert rule ${table_fam} input position "$established_handle" \
                        jump ddos_synproxy comment "\"SYNPROXY protection\"" 2>/dev/null || {
                        log "WARN" "Failed to reposition SYNPROXY jump in ${family}"
                    }
                    log "INFO" "SYNPROXY jump repositioned in ${family} input chain"
                fi
            fi
            nftban_writers_release
        done
    fi

    # ==========================================================================
    # 1c. SYNPROXY vs SSH Port Correlation (CRITICAL - SSH Lockout Prevention)
    # ==========================================================================
    # v1.33.0: SYNPROXY notrack on the SSH port breaks conntrack-based whitelist/
    # blacklist. The DDoS module doesn't know which port SSH uses, so if the SSH
    # port is in the SYNPROXY notrack rules (from old defaults or user config),
    # non-whitelisted IPs get locked out of SSH.
    #
    # This check: if SSH port appears in raw prerouting notrack → remove it and
    # rebuild the raw rules without the SSH port.
    if [[ "$_nft_table_available" == "true" ]] && [[ -n "$SSH_PORT" ]]; then
        local family
        for family in ip ip6; do
            # Check if raw prerouting has a notrack rule that includes the SSH port
            local raw_rule
            # v1.236: read, delete and re-add in ONE write-boundary section (handles).
            if ! nftban_writers_acquire; then
                log "WARN" "SYNPROXY/SSH correlation check skipped in ${family}: nft writes busy"
                continue
            fi
            raw_rule=$(nft -a list chain ${family} raw prerouting 2>/dev/null \
                | grep -i 'SYNPROXY.*notrack' || true)

            if [[ -n "$raw_rule" ]]; then
                # Check if SSH port is in the port list of this rule
                # The rule looks like: tcp dport { 22, 80, 443, ... } ... notrack
                if echo "$raw_rule" | grep -qwE "(dport ${SSH_PORT}[^0-9]|[{,] *${SSH_PORT}[},[:space:]])"; then
                    log "WARN" "SSH port ${SSH_PORT} found in SYNPROXY notrack rules (${family}) — lockout risk!"
                    log "INFO" "Removing SYNPROXY raw rule containing SSH port..."

                    # Remove the offending rule by handle
                    local raw_handle
                    raw_handle=$(echo "$raw_rule" | grep -oP 'handle \K\d+' | head -1 || true)
                    if [[ -n "$raw_handle" ]]; then
                        # (nftban:held)
                        nft delete rule ${family} raw prerouting handle "$raw_handle" 2>/dev/null && {
                            log "INFO" "Removed SYNPROXY notrack rule (handle ${raw_handle}) from ${family} raw"

                            # Rebuild the rule WITHOUT the SSH port
                            local old_ports new_ports
                            # Extract port list from the removed rule
                            old_ports=$(echo "$raw_rule" | grep -oP '\{ *\K[^}]+' | tr -d ' ')
                            # Remove SSH port from the list
                            new_ports=$(echo "$old_ports" | tr ',' '\n' | grep -vxF "$SSH_PORT" | tr '\n' ',' | sed 's/,$//')

                            if [[ -n "$new_ports" ]]; then
                                # (nftban:held)
                                nft add rule ${family} raw prerouting \
                                    tcp dport "{ ${new_ports} }" tcp flags syn / "syn,ack,fin,rst" \
                                    notrack comment "\"SYNPROXY: notrack SYN\"" 2>/dev/null && {
                                    log "INFO" "Rebuilt SYNPROXY notrack in ${family} without SSH port (ports: ${new_ports})"
                                } || {
                                    log "WARN" "Failed to rebuild SYNPROXY notrack in ${family}"
                                }
                            else
                                log "INFO" "No ports remaining for SYNPROXY notrack in ${family} — rule removed"
                            fi
                        } || {
                            log "WARN" "Failed to remove SYNPROXY notrack rule from ${family} raw"
                        }
                    fi
                fi
            fi
            nftban_writers_release
        done
    fi

    # ==========================================================================
    # 2. System IP Monitoring (Lockout Prevention)
    # ==========================================================================
    log "INFO" "[2/10] Checking system IP addresses..."

    IP_ALERT_STATE="${NFTBAN_DATA_DIR}/state/ip_change_alert.state"

    # Create system whitelist if missing (CRITICAL FOR LOCKOUT PREVENTION)
    # v1.59.0 SEC-2: Atomic write via temp file to prevent TOCTOU race
    if [[ ! -f "${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf" ]]; then
        log "WARN" "System whitelist missing - creating now (lockout prevention)..."
        mkdir -p "${NFTBAN_CONFIG_DIR}/whitelist.d" || return 1
        local _wl_tmp
        _wl_tmp="${NFTBAN_CONFIG_DIR}/whitelist.d/.00-system.conf.tmp.$$"
        cat > "$_wl_tmp" <<EOF
# NFTBan System IP Whitelist (Auto-Generated)
# This file contains server IPs for lockout prevention
# DO NOT EDIT - Automatically managed by maintenance script
# Generated: $(date)

# Server IPs (from interfaces)
EOF

        # Add all server IPs from interfaces
        ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | grep -v '^127\.' | while read -r ip; do
            echo "$ip  # Server IPv4 (auto-detected)" >> "$_wl_tmp"
            log "INFO" "Added server IPv4 to whitelist: $ip"
        done || true

        ip -6 addr show | grep -oP '(?<=inet6\s)[0-9a-f:]+' | grep -v '^::1$' | grep -v '^fe80:' | while read -r ip; do
            echo "$ip  # Server IPv6 (auto-detected)" >> "$_wl_tmp"
            log "INFO" "Added server IPv6 to whitelist: $ip"
        done || true

        # Atomic: set permissions on temp file, then move into place
        chmod 640 "$_wl_tmp"
        chown root:nftban "$_wl_tmp" 2>/dev/null || true
        mv -f "$_wl_tmp" "${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf"
        log "INFO" "System whitelist created with all server IPs"

        # v1.242: run by hand over SSH, the administrator's address is kept for 30 minutes (session
        # whitelist), not as a permanent line. The timer has no SSH session: nothing is added.
        local _wl_admin
        # shellcheck source=/dev/null
        _wl_admin="$( source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_firewall.sh" >/dev/null 2>&1; set +e
            _whitelist_session_protect_admin nftban-maintenance --no-reload 2>&1 )" && log "INFO" "${_wl_admin#"${_wl_admin%%[![:space:]]*}"}"

        # Reload firewall to apply whitelist
        if nftban firewall reload >/dev/null 2>&1; then
            log "INFO" "✅ Firewall reloaded - system IPs now protected"
        else
            log "WARN" "Firewall reload failed - whitelist created but not yet active"
        fi
    fi

    # Check if system IPs have changed
    if [[ -f "${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf" ]]; then
        # Get current public IPs
        current_ipv4=$(curl -s -4 --max-time 5 ifconfig.me 2>/dev/null || echo "")
        current_ipv6=$(curl -s -6 --max-time 5 ifconfig.me 2>/dev/null || echo "")

        # Validate IPv4 format - reject HTTP error messages and non-IP responses
        # Must match exact IPv4 pattern: 1-3 digits, dot, 1-3 digits, dot, 1-3 digits, dot, 1-3 digits
        if [[ -n "$current_ipv4" ]] && ! [[ "$current_ipv4" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            log "WARN" "Invalid IPv4 response from ifconfig.me (got: ${current_ipv4:0:50}...)"
            current_ipv4=""
        fi

        # v1.59.1: Validate IPv6 format — reject HTTP error messages and non-IP responses
        # Must match hex digits and colons, optional CIDR suffix
        if [[ -n "$current_ipv6" ]] && ! [[ "$current_ipv6" =~ ^[0-9a-fA-F:]+$ ]]; then
            log "WARN" "Invalid IPv6 response from ifconfig.me (got: ${current_ipv6:0:50}...)"
            current_ipv6=""
        fi

        local _wl_file="${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf"

        # Check if IPv4 changed
        if [[ -n "$current_ipv4" ]] && ! grep -q "$current_ipv4" "$_wl_file" 2>/dev/null; then
            # Check if we already alerted about this IP
            if [[ -f "$IP_ALERT_STATE" ]] && grep -q "$current_ipv4" "$IP_ALERT_STATE" 2>/dev/null; then
                # Already alerted about this IP, skip alert (no spam)
                log "INFO" "IPv4 $current_ipv4 already in pending whitelist"
            else
                log "WARN" "System IPv4 changed: $current_ipv4 (not in whitelist)"
                log "INFO" "Auto-adding to whitelist (lockout prevention)..."

                # v1.59.1 TOCTOU: Atomic append — copy+append+chmod+mv
                cp "$_wl_file" "${_wl_file}.tmp"
                echo "# Auto-added by maintenance: $(date)" >> "${_wl_file}.tmp"
                echo "$current_ipv4" >> "${_wl_file}.tmp"
                chmod 644 "${_wl_file}.tmp"
                mv -f "${_wl_file}.tmp" "$_wl_file"
                log "INFO" "✅ Added $current_ipv4 to whitelist"

                # v1.238.2 (SEC-WHITELIST-SELF-ADDRESSES-…): the host's own public address is recorded for
                # SELF-BAN PROTECTION (the file line above; the ban guards read the files). Ownership
                # grants no INPUT accept, so it is NOT added to the kernel whitelist set.
                log "INFO" "IPv4 $current_ipv4 recorded for self-ban protection (no INPUT accept)"

                # Save alert state to prevent spam (only alert once per IP)
                mkdir -p "${NFTBAN_DATA_DIR}/state" || return 1
                echo "$current_ipv4 $(date)" >> "$IP_ALERT_STATE"

                # Send IP-change notice via the central mail authority (ONLY ONCE)
                _maint_ipchange_alert "IPv4" "$current_ipv4"
            fi
        fi

        # v1.59.1: IPv6 parity — auto-add IPv6 when public address changes (lockout prevention)
        if [[ -n "$current_ipv6" ]] && ! grep -q "$current_ipv6" "$_wl_file" 2>/dev/null; then
            if [[ -f "$IP_ALERT_STATE" ]] && grep -q "$current_ipv6" "$IP_ALERT_STATE" 2>/dev/null; then
                log "INFO" "IPv6 $current_ipv6 already in pending whitelist"
            else
                log "WARN" "System IPv6 changed: $current_ipv6 (not in whitelist)"
                log "INFO" "Auto-adding IPv6 to whitelist (lockout prevention)..."

                # Atomic append — copy+append+chmod+mv
                cp "$_wl_file" "${_wl_file}.tmp"
                echo "# Auto-added IPv6 by maintenance: $(date)" >> "${_wl_file}.tmp"
                echo "$current_ipv6" >> "${_wl_file}.tmp"
                chmod 644 "${_wl_file}.tmp"
                mv -f "${_wl_file}.tmp" "$_wl_file"
                log "INFO" "✅ Added $current_ipv6 to whitelist"

                # v1.238.2: same as IPv4 — self-ban protection only, not added to the kernel set.
                log "INFO" "IPv6 $current_ipv6 recorded for self-ban protection (no INPUT accept)"

                # Save alert state
                mkdir -p "${NFTBAN_DATA_DIR}/state" || return 1
                echo "$current_ipv6 $(date)" >> "$IP_ALERT_STATE"

                # Send IPv6-change notice via the central mail authority (ONLY ONCE)
                _maint_ipchange_alert "IPv6" "$current_ipv6"
            fi
        fi

        # v1.19.5: Ensure ALL IPs in 00-system.conf are loaded into nftables sets
        # After reboot, nftables sets are recreated empty — re-sync from file
        # v1.238.2: EXCEPT lines recorded only because the host owns the address
        # (nftban_whitelist_line_is_ownership_only, lib/nft_ipc.sh; same rule as the Go loader).
        # Without this, every maintenance run would put them back into the accept set.
        local _wl_prev=""
        while IFS= read -r line; do
            local _wl_p="$_wl_prev"; _wl_prev="$line"
            if declare -F nftban_whitelist_line_is_ownership_only >/dev/null 2>&1 \
               && nftban_whitelist_line_is_ownership_only "00-system.conf" "$line" "$_wl_p"; then
                continue
            fi
            # Strip comments and whitespace
            local entry="${line%%#*}"
            entry="${entry%% *}"
            entry="${entry%%	*}"
            [[ -z "$entry" ]] && continue

            # v1.19.27 SECURITY: Strict IP validation before nft command (defense-in-depth)
            # Prevents command injection if whitelist file is compromised
            if [[ "$entry" == *:* ]]; then
                # IPv6: Only allow hex digits and colons
                if [[ ! "$entry" =~ ^[0-9a-fA-F:]+(/[0-9]+)?$ ]]; then
                    log "WARN" "Skipping invalid IPv6 entry in whitelist: $entry"
                    continue
                fi
                if ! nft get element ip6 nftban whitelist_ipv6 "{ $entry }" &>/dev/null; then
                    # v1.32.0: Route writes through daemon IPC (lock + OpQueue)
                    if nft_ipc_add_element "ip6 nftban" whitelist_ipv6 "$entry" 2>/dev/null; then
                        log "INFO" "Re-synced IPv6 to nftables whitelist: $entry"
                    fi
                fi
            elif [[ "$entry" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(/[0-9]+)?$ ]]; then
                # IPv4: Strict format check (4 octets, optional CIDR)
                if ! nft get element ip nftban whitelist_ipv4 "{ $entry }" &>/dev/null; then
                    # v1.32.0: Route writes through daemon IPC (lock + OpQueue)
                    if nft_ipc_add_element "ip nftban" whitelist_ipv4 "$entry" 2>/dev/null; then
                        log "INFO" "Re-synced IPv4 to nftables whitelist: $entry"
                    fi
                fi
            else
                log "WARN" "Skipping invalid entry in whitelist: $entry"
            fi
        done < "${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf"

        log "INFO" "System IP check: OK"
    else
        log "WARN" "System whitelist not found: ${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf"
    fi

    # ==========================================================================
    # (v1.235) The former step 3, "Protecting active SSH sessions", is REMOVED.
    # It wrote active SSH peers to temp_whitelist_ipv4/6, a set the template never
    # declares and the daemon rejects (not in knownNFTBanSets); the error went to
    # /dev/null and the step still logged "protection: OK". Fleet logs on the
    # examined versions/hosts: 0 "Auto-whitelisted" lines vs 515-3294 "OK" lines.
    # Owner 2026-10-06: remove the step and its false claim; an actual
    # active-session allow mechanism is a separate backlog feature
    # (BUG-MAINTENANCE-ACTIVE-SSH-AUTO-WHITELIST-IS-DEAD-AND-CLAIMS-OK).

    # ==========================================================================
    # 3. Per-IP port grants (v1.235 PORT-ALLOW-NOT-REPLAYED-AFTER-REBUILD)
    # ==========================================================================
    # Every load of nftables.conf (rebuild, reset, reload, boot) re-creates the
    # port_allow_* sets EMPTY. This is the self-heal plane: re-apply each live
    # grant from access.d/port_allow.conf with its REMAINING lifetime (expired
    # grants are skipped). Re-adding a present element is an upsert in the daemon.
    log "INFO" "[3/10] Re-applying per-IP port grants..."
    if declare -F nftban_port_allow_replay >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_port_allow.sh" 2>/dev/null; then
        local _pa_out="" _pa_rc=0
        _pa_out=$(nftban_port_allow_replay 2>&1) || _pa_rc=$?
        case $_pa_rc in
            0) log "INFO" "${_pa_out}" ;;
            2) log "WARN" "${_pa_out}" ;;
            *) log "ERROR" "${_pa_out} — some per-IP port grants are NOT in the kernel" ;;
        esac
    else
        log "ERROR" "port-allow replay library missing — per-IP port grants NOT re-applied"
    fi

    # ==========================================================================
    # 3b. Owed full sync (v1.235, owner 2026-10-08)
    # ==========================================================================
    # nft_ipc_sync leaves ${NFTBAN_RUN_DIR}/.sync_last.pending when a full sync was
    # requested but did not run (all IPC attempts failed, or it was coalesced). Feeds,
    # geoban and trust write their durable source BEFORE requesting the sync, so the
    # sync is still owed; the legacy additive apply fallback is retired (P1S-A). This
    # step is the backstop the marker always promised (nothing read it before): it
    # re-requests the sync each cycle until one succeeds (success removes the marker).
    if [[ -f "${NFTBAN_RUN_DIR:-/run/nftban}/.sync_last.pending" ]]; then
        if [[ "$_nft_table_available" == "true" ]]; then
            local _os_out="" _os_rc=0
            _os_out=$(nft_ipc_sync 1 2>&1) || _os_rc=$?
            if [[ $_os_rc -eq 0 ]]; then
                log "INFO" "[3b/10] owed full sync completed${_os_out:+: ${_os_out}}"
            else
                log "ERROR" "[3b/10] owed full sync FAILED (rc=${_os_rc}) — feeds/geoban/trust changes are NOT in the kernel yet; retried next cycle"
            fi
        else
            log "WARN" "[3b/10] a full sync is owed but the NFTBan table is not readable/present — retried next cycle"
        fi
    fi

    # ==========================================================================
    # 4. Auto-Heal (Fix Permissions, Directories)
    # ==========================================================================
    log "INFO" "[4/10] Running auto-heal..."

    if [[ -f "${NFTBAN_LIB_DIR}/helpers/autoheal.sh" ]]; then
        # pipefail: the result is that of autoheal
        if "${NFTBAN_LIB_DIR}/helpers/autoheal.sh" 2>&1 | nftban_log_append "$LOGFILE"; then
            log "INFO" "Auto-heal: OK"
        else
            log "WARN" "Auto-heal reported issues (check log)"
        fi
    else
        log "ERROR" "Autoheal script not found: ${NFTBAN_LIB_DIR}/helpers/autoheal.sh"
    fi

    # ==========================================================================
    # 5. Trend Data Collection — REMOVED in v1.46.0
    # ==========================================================================
    # Trend collection + cleanup now handled exclusively by:
    #   - nftban-watchdog.timer (every 2min) — trend collection + cleanup
    #   - Go daemon (stats.CleanupHistory, stats.CleanupProfiles, Recorder.Cleanup)
    # Removed from maintenance to eliminate duplicate execution (L1 audit finding).
    log "INFO" "[5/10] Trend collection: Handled by watchdog timer (skipped)"

    # ==========================================================================
    # 6. Configuration Validation (Critical Files)
    # ==========================================================================
    log "INFO" "[6/10] Validating critical configuration..."

    local config_ok=true

    # Check SSH port whitelist
    if [[ ! -f "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" ]]; then
        log "ERROR" "SSH port whitelist missing: ${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf"
        config_ok=false
    fi

    # Check system whitelist
    if [[ ! -f "${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf" ]]; then
        log "WARN" "System whitelist missing: ${NFTBAN_CONFIG_DIR}/whitelist.d/00-system.conf"
        config_ok=false
    fi

    # Check main config
    if [[ ! -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
        log "ERROR" "Main config missing: ${NFTBAN_CONFIG_DIR}/nftban.conf"
        config_ok=false
    fi

    if $config_ok; then
        log "INFO" "Configuration validation: OK"
    else
        log "WARN" "Configuration validation: Issues found"
    fi

    # ==========================================================================
    # 7. Portscan Stealth Aggregation (Every 15 min)
    # ==========================================================================
    log "INFO" "[7/10] Running portscan stealth aggregation..."

    # BUGFIX v1.78.1: Check if portscan module is enabled before running aggregation
    # Load portscan config to check enabled status (main.conf.local overrides main.conf)
    local _ps_enabled="false"
    # shellcheck source=/dev/null
    [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf" ]] && \
        source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf" 2>/dev/null || true
    # shellcheck source=/dev/null
    [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf.local" ]] && \
        _source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/main.conf.local"
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
    _ps_enabled="${PORTSCAN_ENABLED:-false}"

    if [[ "$_ps_enabled" != "true" ]]; then
        log "INFO" "Portscan aggregation: Skipped (PORTSCAN_ENABLED=${_ps_enabled})"
    elif [[ -f "${NFTBAN_LIB_DIR}/core/nftban_portscan_classic.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_portscan_classic.sh" 2>/dev/null || true

        # Process kernel logs → emit micro-events for aggregation
        # Without this step, aggregate() finds no events to analyze
        # v1.235 (BUG-PORTSCAN-CLASSIC-CURSOR-SHARED-BY-DAEMON-AND-MAINTENANCE-PLANES): the
        # daemon's 60 s plane (internal/portscan/module.go runCycle -> nftban_portscan_run)
        # reads the SAME journal cursor and file offsets with no lock, so running both read the
        # same batch twice (duplicate micro-events). The daemon owns ingestion WHEN IT SAYS SO:
        # skip here only if its existing `modules` IPC reply reports portscan running in
        # classic mode. Daemon down, socket/socat/jq absent, no portscan entry, not running,
        # another mode or an unreadable reply -> ingest here as before (never silently stop).
        local _ps_plane
        _ps_plane="$(_maint_portscan_daemon_plane)"
        if [[ "$_ps_plane" == ACTIVE ]]; then
            log "INFO" "Portscan ingestion: skipped here, the daemon plane reports portscan classic running (it owns the journal cursor)"
        else
            log "INFO" "Portscan ingestion: daemon plane state ${_ps_plane}: maintenance ingests"
            if declare -f nftban_portscan_classic_process_logs >/dev/null 2>&1; then
                nftban_portscan_classic_process_logs 2>/dev/null || true
            fi
        fi

        # Run aggregation if function exists
        if declare -f nftban_portscan_aggregate >/dev/null 2>&1; then
            if nftban_portscan_aggregate --since 24h --ban 2>/dev/null; then
                log "INFO" "Portscan aggregation: OK"
            else
                log "WARN" "Portscan aggregation: Issues found"
            fi
        else
            log "INFO" "Portscan aggregation: Skipped (function not available)"
        fi
    else
        log "INFO" "Portscan aggregation: Skipped (module not loaded)"
    fi

    # ==========================================================================
    # 8. Firewall Conflict Drift Detection (Every 15 min)
    # ==========================================================================
    log "INFO" "[8/10] Checking for firewall conflicts (drift guard)..."

    # Load conflict detection library
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_firewall_conflicts.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_firewall_conflicts.sh" 2>/dev/null || true

        # Reset conflict state (these are populated by nftban_detect_all_conflicts)
        NFTBAN_FIREWALL_CONFLICTS=()
        # shellcheck disable=SC2034  # Used by conflict detection library
        NFTBAN_FIREWALL_FIXES=()
        NFTBAN_FIREWALL_SEVERITY=${CONFLICT_NONE:-0}

        # Run all conflict detectors
        if declare -f nftban_detect_all_conflicts >/dev/null 2>&1; then
            nftban_detect_all_conflicts 2>/dev/null || true

            # Check severity (CONFLICT_CRITICAL=3)
            if [[ ${NFTBAN_FIREWALL_SEVERITY:-0} -ge 3 ]]; then
                log "CRITICAL" "Firewall conflicts detected!"
                for conflict in "${NFTBAN_FIREWALL_CONFLICTS[@]}"; do
                    log "WARN" "  $conflict"
                done

                # Read policy from config (default: alert)
                local drift_policy="${NFTBAN_DRIFT_POLICY:-alert}"

                case "$drift_policy" in
                    auto)
                        log "INFO" "DRIFT_POLICY=auto - Auto-disabling conflicts..."
                        # Use existing removal functions
                        for conflict in "${NFTBAN_FIREWALL_CONFLICTS[@]}"; do
                            case "$conflict" in
                                *CSF*|*LFD*)
                                    # v1.241 row 1248 (owner 2026-12-20): never on a control-panel
                                    # host (or when the panel cannot be read): CSF goes only through
                                    # the reversible, panel-aware `nftban firewall takeover`.
                                    local _drift_panel="unknown"
                                    declare -f nftban_detect_panel >/dev/null 2>&1 && _drift_panel="$(nftban_detect_panel 2>/dev/null)"
                                    if [[ "$_drift_panel" == none ]]; then
                                        declare -f nftban_remove_csf >/dev/null 2>&1 && nftban_remove_csf 2>/dev/null || true
                                    else
                                        log "WARN" "CSF not auto-disabled (control panel: ${_drift_panel:-unknown}). Run: nftban firewall takeover --panel-auto-takeover"
                                    fi
                                    ;;
                                *UFW*)
                                    declare -f nftban_remove_ufw >/dev/null 2>&1 && nftban_remove_ufw 2>/dev/null || true
                                    ;;
                                *firewalld*|*FIREWALLD*)
                                    declare -f nftban_remove_firewalld >/dev/null 2>&1 && nftban_remove_firewalld 2>/dev/null || true
                                    ;;
                                *fail2ban*|*FAIL2BAN*)
                                    declare -f nftban_remove_fail2ban >/dev/null 2>&1 && nftban_remove_fail2ban 2>/dev/null || true
                                    ;;
                            esac
                        done
                        log "INFO" "Conflicts auto-disabled"
                        ;;
                    alert)
                        log "WARN" "DRIFT_POLICY=alert - Admin action required!"
                        log "WARN" "Run: nftban health conflicts --fix (backs up, then disables the running ones: fail2ban, ufw, firewalld, CSF, iptables service; asks first)"
                        # Send alert if mail configured
                        if declare -f nftban_mail_send >/dev/null 2>&1; then
                            nftban_mail_send "NFTBan DRIFT ALERT: Firewall conflicts detected on $(hostname). Run: nftban health conflicts --fix (backs up, then disables the running ones: fail2ban, ufw, firewalld, CSF, iptables service; asks first)" 2>/dev/null || true
                        fi
                        ;;
                    quarantine)
                        log "CRITICAL" "DRIFT_POLICY=quarantine - Stopping NFTBan to prevent firewall fight!"
                        systemctl stop nftban 2>/dev/null || true
                        ;;
                    *)
                        log "INFO" "DRIFT_POLICY=$drift_policy - No action taken"
                        ;;
                esac
            else
                log "INFO" "Firewall conflict check: OK (no conflicts)"
            fi
        else
            log "WARN" "Conflict detection function not available"
        fi
    else
        log "INFO" "Conflict detection: Skipped (library not found)"
    fi

    # ==========================================================================
    # 9. DDoS Penalty Ladder Scan (v1.60.2)
    # ==========================================================================
    log "INFO" "[9/10] DDoS penalty ladder scan..."

    # Source DDoS classic module for penalty scan function
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_ddos_classic.sh" ]]; then
        # Only source if not already loaded
        if ! declare -f nftban_ddos_penalty_scan >/dev/null 2>&1; then
            source "${NFTBAN_LIB_DIR}/core/nftban_ddos_classic.sh" 2>/dev/null || true
        fi

        if declare -f nftban_ddos_penalty_scan >/dev/null 2>&1; then
            # v1.240: the scan's result decides the line. This said "OK"
            # unconditionally, also while the scan could not read its input and
            # had applied no strikes (BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-
            # METER-NEVER-PENALISES). Called in a conditional, NOT a subshell, so
            # the STATE/REASON variables it sets are visible here.
            local _pscan_rc=0
            nftban_ddos_penalty_scan 2>/dev/null || _pscan_rc=$?
            case "$_pscan_rc:${NFTBAN_DDOS_PENALTY_SCAN_STATE:-}" in
                0:NOT_DEPLOYED) log "INFO" "DDoS penalty scan: Skipped (penalty ladder not deployed)" ;;
                0:*)            log "INFO" "DDoS penalty scan: OK" ;;
                1:*)            log "WARN" "DDoS penalty scan: DEGRADED — ${NFTBAN_DDOS_PENALTY_SCAN_REASON:-reason not reported} (rc=1)" ;;
                *)              log "WARN" "DDoS penalty scan: NOT WORKING — ${NFTBAN_DDOS_PENALTY_SCAN_REASON:-reason not reported} (rc=${_pscan_rc})" ;;
            esac
        else
            log "INFO" "DDoS penalty scan: Skipped (function not available)"
        fi
    else
        log "INFO" "DDoS penalty scan: Skipped (module not found)"
    fi

    # ==========================================================================
    # 9b. Log-retention effective-policy regeneration (v1.222.0 R2)
    # ==========================================================================
    # Picks up filesystem-capacity changes and operator conf.d/logs.conf edits by
    # regenerating /etc/logrotate.d/nftban. Deterministic + fail-safe: identical
    # inputs render byte-identically (idempotent no-op), and any failure preserves
    # the previous valid policy. This is the standing regeneration path (config
    # changes are reflected within one maintenance cycle).
    local _lr_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
    if [[ -x "$_lr_core_bin" ]]; then
        # Z1: FIRST complete/undo any activation interrupted by a crash, so the
        # on-disk policy set is uniform before the system logrotate timer can
        # consume it and before we (possibly) skip regeneration for unchanged
        # inputs. Deterministic + idempotent (no-op when nothing is pending).
        if "$_lr_core_bin" logretention recover >/dev/null 2>&1; then
            :
        fi
        if "$_lr_core_bin" logretention generate timer >/dev/null 2>&1; then
            log "INFO" "Log-retention policy: regenerated (OK)"
        else
            log "INFO" "Log-retention policy: regeneration skipped (previous policy retained)"
        fi
    fi

    # ==========================================================================
    # 9c. Legacy rebuild_* backup migration (v1.229.3 0C; lock scope v1.234.0 R2)
    # ==========================================================================
    # Resolves the pre-0B recovery population that carries no transaction terminal
    # discriminator and is therefore permanently non-prunable under 0B's
    # fail-closed rule. Runs inside the EXISTING maintenance authority -- no new
    # service, timer or cleaner.
    #
    # ⛔ v1.234.0 R2: it classifies WITHOUT the canonical nft_operations.lock and takes
    # it ONLY for one bounded batch of already-decided deletions (zero candidates =
    # zero acquisitions). Holding the lock across the whole scan cost ~8 min per
    # cycle on srv3 and starved security updates into REBUILD_REFUSED_BUSY. An
    # observation cache lets an unchanged population skip re-classification; it is
    # not a completion marker and asserts no historical fact.
    #
    # ⛔ Every result is logged, INCLUDING removed=0: that silent arm is how an
    # ~8-minute critical section went undiagnosed through a whole rollout.
    if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_legacy_backup_migration.sh" ]]; then
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_legacy_backup_migration.sh" 2>/dev/null || true
        if declare -f nftban_legacy_backup_migrate &>/dev/null; then
            local _lbm_out
            _lbm_out=$(nftban_legacy_backup_migrate 2>/dev/null) || true
            case "$_lbm_out" in
                *"LBM_RESULT=OK "*)  log "INFO" "Legacy backup migration: ${_lbm_out}" ;;
                *"LBM_RESULT="*)     log "INFO" "Legacy backup migration: deferred (${_lbm_out})" ;;
                *)                   log "WARN" "Legacy backup migration: produced no result line (${_lbm_out:-empty}) — outcome UNKNOWN" ;;
            esac
        fi
    fi

    # ==========================================================================
    # 9d. Stats/snapshot retention (v1.229.3 P1-6A)
    # ==========================================================================
    # nftban_stats_cleanup_logs existed with a real policy (STATS_RETENTION_DAYS,
    # default 90) and a MANUAL caller only (`nftban stats cleanup`) — no timer, no
    # service, no maintenance call. Snapshots are written HOURLY, so in practice
    # the population grew unpruned (4,216 files measured on monitor).
    #
    #   MANUAL_CLEANUP_REACHABLE != MAINTENANCE_REACHABLE
    #
    # This wires the EXISTING implementation into the EXISTING maintenance
    # authority. No new engine, no new retention value: the function's own
    # STATS_RETENTION_DAYS default governs.
    if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_stats_format.sh" ]]; then
        # ⛔ LOAD THE CANONICAL DEPENDENCY BEFORE ITS CONSUMER.
        # nftban_stats_cleanup_logs lives in nftban_stats_format.sh, which is
        # documented as "extracted from nftban_stats.sh" and does NOT define the
        # configuration it reads. NFTBAN_BAN_LOG and NFTBAN_STATS_SNAPSHOTS_DIR are
        # established at file scope in nftban_stats.sh (:59,:61) via lib/env.sh.
        # This block sourced the CONSUMER without its dependency, so both were unset
        # and the first dereference terminated the whole run:
        #
        #   set -Eeuo pipefail  ->  unbound variable  ->  shell EXITS 1
        #   step 10 never ran   ->  systemd Restart=  ->  permanent restart loop
        #
        # ⛔ AN `if` CONDITION SUPPRESSES `set -e`. IT DOES NOT MAKE AN UNBOUND
        #    VARIABLE SAFE UNDER `set -u`.
        # That is why the failure looked impossible: the call is guarded by `if`
        # and redirected to /dev/null, yet it still killed the process.
        #
        # The loader is the same one the normal stats path uses (cmd_stats.sh:69),
        # is idempotent (NFTBAN_STATS_LOADED guard at nftban_stats.sh:40), and only
        # materializes effective config plus its own directories -- it does not
        # mutate durable configuration.
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_stats.sh" 2>/dev/null || true
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_stats_format.sh" 2>/dev/null || true
        if declare -f nftban_stats_cleanup_logs &>/dev/null; then
            # ⛔ REQUIRED CONFIG PRECONDITION MUST BE ESTABLISHED BEFORE THE CALL.
            #   UNSET REQUIRED CONFIG != EMPTY/DEFAULT VALUE != SUCCESSFUL CLEANUP
            # Reported, never defaulted: inventing a path here would hide exactly
            # the orchestration defect this block just fixed, and would point a
            # delete-by-age sweep at a directory nobody configured.
            if [[ -z "${NFTBAN_BAN_LOG:-}" || -z "${NFTBAN_STATS_SNAPSHOTS_DIR:-}" ]]; then
                log "ERROR" "Stats/snapshot retention: required configuration not established (NFTBAN_BAN_LOG / NFTBAN_STATS_SNAPSHOTS_DIR) — retention SKIPPED, not performed"
            elif nftban_stats_cleanup_logs >/dev/null 2>&1; then
                log "INFO" "Stats/snapshot retention: OK"
            else
                log "INFO" "Stats/snapshot retention: skipped (non-fatal)"
            fi
        fi
    fi

    # ==========================================================================
    # 10. Complete
    # ==========================================================================
    # v1.228.4 PR-3: VERDICT HONESTY.
    # A run in which the nftables ruleset could not be read has NOT completed its
    # work. Previously such a run still logged "Complete" and returned 0, so systemd
    # recorded Result=success — which is why a 100%-failure path went unnoticed on
    # 11/11 hosts for 9.7+ days. No systemd-based monitor could ever have caught it.
    # The monotonic latch is authoritative: any CANNOT_READ anywhere in this run
    # degrades the whole run, regardless of what a later probe returned.
    if [[ "${_MAINT_PROBE_UNREADABLE:-0}" -ne 0 ]] || nftban_nft_probe_session_degraded; then
        log "ERROR" "[10/10] NFTBan Maintenance INCOMPLETE — the nftables ruleset could not be read."
        log "ERROR" "Firewall state is UNKNOWN. Maintenance work depending on it was SKIPPED."
        return 1
    fi

    log "INFO" "[10/10] NFTBan Maintenance Complete"

    return 0
}

# =============================================================================
# RUN
# =============================================================================

# Run when EXECUTED (nftban-maintenance.service ExecStart); sourcing only defines the
# functions (v1.235: lets a test drive _maint_portscan_daemon_plane in isolation).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
