#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.96 - Deferred Rebuild Recovery
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_rebuild_recovery"
# meta:type="script"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-04-17"
# meta:description="Deferred rebuild recovery — reads marker, attempts one rebuild, updates state. v1.241 (BOOT-RULESET-LOAD-FAILURE stage d): for BOOT_LOAD_FAILED / SYNC_INFRA_MISSING the attempt is counted in the marker BEFORE the rebuild (a crash or a daemon restart mid-run cannot repeat it); after the rebuild nftban-validate must report the ruleset out of EMERGENCY/DOWN (protected, idle, converging or degraded) before the marker is cleared; otherwise, or when the rebuild fails, the marker keeps its class and is exhausted (no further attempt until a new boot writes a new marker or an operator rebuild clears it). The marker must be root-controlled (regular file, root-owned, no group/other write, in a root-owned closed directory) and one run holds a lock at a time."
# meta:inventory.files="cli/lib/nftban/core/nftban_rebuild_recovery.sh"
# meta:inventory.binaries="/usr/sbin/nftban"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-rebuild-recovery.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:called_by="nftban-rebuild-recovery.service (systemd oneshot)"
# meta:triggered_by="nftban-rebuild-recovery.timer (60s after boot, once); nftban-rebuild-recovery.path (v1.241: when the marker is written, PathChanged)"
#
# Contract: V196_REBUILD_RECOVERY_CONTRACT.md §10 PR-04
# INV-RR-006: Retry is bounded — this script respects max retries
#
# Behavior:
#   1. Read recovery marker
#   2. If absent → exit 0 (nothing to do)
#   3. If exhausted → exit 0 (no more retries)
#   4. If failure class not retryable → exit 0
#   5. Increment retry count
#   6. Run rebuild
#   7. If success → clear marker, exit 0
#   8. If failure → update marker, exit 1
# =============================================================================

set -Eeuo pipefail

readonly MARKER_PATH="${NFTBAN_RECOVERY_MARKER:-/var/lib/nftban/state/rebuild_recovery.json}"
readonly NFTBAN_CLI="${NFTBAN_CLI_PATH:-/usr/sbin/nftban}"
readonly NFTBAN_VALIDATE="${NFTBAN_VALIDATE:-/usr/lib/nftban/bin/nftban-validate}"
readonly LOG_TAG="nftban-rebuild-recovery"
# v1.241: one recovery run at a time (timer, path unit, manual start), test seams for the lock and
# for the trusted owner of the marker (production: uid 0).
# v1.241 FS-RUN-ROOT: in the root-only /run/nftban-writers (tmpfiles `f` 0600 root:root), not in
# /run/nftban, which the nftban service account owns (it could plant a symlink there, or hold a
# readable lock and block every recovery run).
readonly RECOVERY_LOCK="${NFTBAN_RECOVERY_LOCK:-/run/nftban-writers/rebuild-recovery.lock}"
readonly MARKER_TRUST_UID="${NFTBAN_RECOVERY_TRUST_UID:-0}"

log_info()  { echo "[INFO]  $*"; logger -t "$LOG_TAG" -p daemon.info "$*" 2>/dev/null || true; }
log_warn()  { echo "[WARN]  $*" >&2; logger -t "$LOG_TAG" -p daemon.warning "$*" 2>/dev/null || true; }
log_error() { echo "[ERROR] $*" >&2; logger -t "$LOG_TAG" -p daemon.err "$*" 2>/dev/null || true; }

# ─────────────────────────────────────────────────────────────────────────────
# Step 1: Check marker exists
# ─────────────────────────────────────────────────────────────────────────────
if [[ ! -f "$MARKER_PATH" ]]; then
    log_info "No recovery marker found — nothing to do"
    exit 0
fi

# v1.241: the marker is root-controlled. It is acted on only when it is a regular file (not a
# symlink) owned by root and closed to group/other writes, in a directory that is root-owned and
# closed to group/other writes too: a marker planted or redirected by anyone else never starts a
# rebuild. Refused = logged, nothing changed.
_rr_owned_closed() {  # path: owner = trusted uid, no group/other write
    local o m
    o="$(stat -c %u -- "$1" 2>/dev/null)" || return 1
    m="$(stat -c %a -- "$1" 2>/dev/null)" || return 1
    [[ "$o" == "$MARKER_TRUST_UID" ]] && (( (8#$m & 8#022) == 0 ))
}
if [[ -L "$MARKER_PATH" ]] || ! _rr_owned_closed "$MARKER_PATH" || ! _rr_owned_closed "$(dirname -- "$MARKER_PATH")"; then
    log_error "REFUSED: recovery marker $MARKER_PATH is not root-controlled (symlink, owner or group/other write on it or its directory); nothing done"
    exit 1
fi

# v1.241: one run at a time. A second trigger while a run holds the lock changes nothing.
[[ -d "$(dirname -- "$RECOVERY_LOCK")" ]] || mkdir -m 0700 -- "$(dirname -- "$RECOVERY_LOCK")" 2>/dev/null || true
_rr_um="$(umask)"; umask 077
if ! exec 8>>"$RECOVERY_LOCK" || ! flock -n 8; then
    umask "$_rr_um"
    log_info "Another recovery run holds $RECOVERY_LOCK — nothing done by this one"
    exit 0
fi
umask "$_rr_um"

# v1.235 (owner 2026-10-10): recovery starts the daemon and rebuilds; it never grants itself
# authority. The marker is kept for the run after authority is restored. Fail closed.
_rr_auth="DENIED check-unavailable lib/service_control.sh"
# shellcheck source=/dev/null
if source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null \
        && declare -F nftban_firewall_authority >/dev/null 2>&1; then
    _rr_auth="$(nftban_firewall_authority)" || true
fi
if [[ "$_rr_auth" != GRANTED* ]]; then
    log_warn "SKIPPED: NFTBan has no firewall authority on this host (${_rr_auth#DENIED }) — no daemon start, no rebuild"
    exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
# Step 2: Read marker
# ─────────────────────────────────────────────────────────────────────────────
if ! command -v jq &>/dev/null; then
    log_error "jq not available — cannot read recovery marker"
    exit 1
fi

failure_class=$(jq -r '.failure_class // ""' "$MARKER_PATH" 2>/dev/null || echo "")
retry_count=$(jq -r '.retry_count // 0' "$MARKER_PATH" 2>/dev/null || echo "0")
max_retries=$(jq -r '.max_retries // 3' "$MARKER_PATH" 2>/dev/null || echo "3")
exhausted=$(jq -r '.exhausted // false' "$MARKER_PATH" 2>/dev/null || echo "false")
deferred_pending=$(jq -r '.deferred_retry_pending // false' "$MARKER_PATH" 2>/dev/null || echo "false")

log_info "Recovery marker found: class=$failure_class, retries=$retry_count/$max_retries, exhausted=$exhausted, deferred=$deferred_pending"

# ─────────────────────────────────────────────────────────────────────────────
# Step 3: Check if we should proceed
# ─────────────────────────────────────────────────────────────────────────────

# Already exhausted
if [[ "$exhausted" == "true" ]]; then
    log_info "Recovery exhausted (retries=$retry_count/$max_retries) — no further action"
    exit 0
fi

# Deferred retry not requested
if [[ "$deferred_pending" != "true" ]]; then
    log_info "No deferred retry pending — nothing to do"
    exit 0
fi

# v1.241 (owner Option 2): the default-on recovery (nftban-rebuild-recovery.path) acts on the two
# infrastructure classes. Every other class keeps its previous policy: acted on only when the
# operator opted in to the deferred-retry timer (it is not enabled by the installer). Decided by
# the CLASS IN THE MARKER, never by which unit triggered the run: systemd 252 kept TRIGGER_UNIT
# from an earlier path activation for a later manual start (EL9, 2026-12-15).
case "$failure_class" in
    BOOT_LOAD_FAILED|SYNC_INFRA_MISSING) : ;;
    *)
        if ! systemctl is-enabled --quiet nftban-rebuild-recovery.timer 2>/dev/null; then
            log_info "Marker class $failure_class: deferred retry not opted in (nftban-rebuild-recovery.timer disabled) — left for 'nftban firewall rebuild'"
            exit 0
        fi ;;
esac

# Non-retryable failure classes (INV-RR-005)
case "$failure_class" in
    PREVALIDATION_FAILED|SNAPSHOT_FAILED|POSTVALIDATION_HARD_FAIL|ROLLBACK_FAILED|AUTHORITY_CONFLICT|BACKUP_MISSING|RETRY_EXHAUSTED)
        log_info "Failure class $failure_class is non-retryable — clearing deferred flag"
        # Clear the deferred flag so we don't check again
        tmp="${MARKER_PATH}.tmp"
        jq '.deferred_retry_pending = false' "$MARKER_PATH" > "$tmp" 2>/dev/null && mv -f "$tmp" "$MARKER_PATH" || rm -f "$tmp"
        exit 0
        ;;
esac

# Retry cap check
if [[ $retry_count -ge $max_retries ]]; then
    log_warn "Retry cap reached ($retry_count/$max_retries) — marking exhausted"
    tmp="${MARKER_PATH}.tmp"
    jq '.exhausted = true | .deferred_retry_pending = false' "$MARKER_PATH" > "$tmp" 2>/dev/null && mv -f "$tmp" "$MARKER_PATH" || rm -f "$tmp"
    exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
# Step 4: Check daemon is available (module restore needs it)
# ─────────────────────────────────────────────────────────────────────────────
if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
    log_warn "Daemon not running — attempting start before recovery"
    systemctl reset-failed nftband.service 2>/dev/null || true
    systemctl reset-failed nftband.socket 2>/dev/null || true
    systemctl start nftband.service 2>/dev/null || true
    sleep 3
    if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
        log_error "Daemon still not running — deferring recovery to next boot"
        exit 1
    fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# Step 4b (v1.241): the ruleset-missing classes count the attempt BEFORE the rebuild
# ─────────────────────────────────────────────────────────────────────────────
infra_class=false
case "$failure_class" in BOOT_LOAD_FAILED|SYNC_INFRA_MISSING) infra_class=true ;; esac
_rr_marker_set() {  # jq filter: atomic rewrite of the marker
    local tmp="${MARKER_PATH}.tmp"
    jq "$1" "$MARKER_PATH" > "$tmp" 2>/dev/null && mv -f "$tmp" "$MARKER_PATH" || { rm -f "$tmp"; return 1; }
}
# validator_status: the Go validator's status word (protected, idle, converging, degraded,
# down, emergency, unknown), or "unreadable".
validator_status() {
    local out
    out="$("$NFTBAN_VALIDATE" --json 2>/dev/null 8>&-)" || true
    out="$(jq -r '.status // empty' <<<"$out" 2>/dev/null)" || true
    printf '%s' "${out:-unreadable}"
}
infra_marker=""
if [[ "$infra_class" == "true" ]]; then
    _now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if ! _rr_marker_set ".retry_count = $((retry_count + 1)) | .last_failure_at = \"$_now\""; then
        log_error "could not record the attempt in the marker — no rebuild (an uncounted attempt could repeat)"
        exit 1
    fi
    infra_marker="$(cat "$MARKER_PATH")"
fi
# exhaust_infra <cause> <health>: keep the class, stop further attempts.
exhaust_infra() {
    local tmp="${MARKER_PATH}.tmp"
    if jq --arg c "$1" --arg h "$2" '.exhausted = true | .deferred_retry_pending = false | .recovery_result = $c | .last_health_state = $h' \
            <<<"$infra_marker" > "$tmp" 2>/dev/null && mv -f "$tmp" "$MARKER_PATH"; then
        return 0
    fi
    rm -f "$tmp"; log_error "could not write the exhausted marker"; return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# Step 5: Attempt rebuild recovery
# ─────────────────────────────────────────────────────────────────────────────
log_info "Attempting deferred rebuild recovery (attempt $((retry_count + 1))/$max_retries)..."

rebuild_exit=0
if [[ -x "$NFTBAN_CLI" ]]; then
    # v1.228.5: rebuild returns non-zero with the CAUSE on stderr. The previous form
    # let that text pass through to the caller's stdout unretained, so the recovery
    # log recorded only "failed (exit N)". Capture it and log a BOUNDED excerpt.
    # rebuild_exit semantics are unchanged.
    rebuild_output=""
    # 8>&-: the run lock stays with this process; children (nft runs as iptables_t) must not
    # inherit it (Rocky 9 Enforcing: avc denied { append } comm="nft" path=".../rebuild-recovery.lock").
    rebuild_output="$("$NFTBAN_CLI" firewall rebuild --quiet 2>&1 8>&-)" || rebuild_exit=$?
    if [[ $rebuild_exit -ne 0 && -n "$rebuild_output" ]]; then
        log_warn "Rebuild reported the following (last 5 line(s)):"
        while IFS= read -r _rr_line; do
            if [[ -n "$_rr_line" ]]; then
                log_warn "  rebuild: $_rr_line"
            fi
        done <<< "$(printf '%s\n' "$rebuild_output" | tail -n 5)"
    fi
else
    log_error "nftban CLI not found at $NFTBAN_CLI"
    rebuild_exit=1
fi

# ─────────────────────────────────────────────────────────────────────────────
# Step 6: Process result
# ─────────────────────────────────────────────────────────────────────────────
if [[ $rebuild_exit -eq 0 && "$infra_class" == "true" ]]; then
    # T6/T7: the rebuild's exit status alone does not prove enforcement.
    vstatus="$(validator_status)"
    case "$vstatus" in
        protected|idle|converging|degraded)
            log_info "Deferred rebuild recovery SUCCEEDED ($failure_class; validator: $vstatus) — clearing marker"
            rm -f "$MARKER_PATH" 2>/dev/null || true
            exit 0 ;;
    esac
    exhaust_infra "rebuild returned 0 but the validator reports ${vstatus}" "$vstatus" || true
    log_error "RECOVERY FAILED ($failure_class): rebuild returned 0 but the validator reports ${vstatus}; no further attempt this boot. Run: nftban firewall rebuild"
    exit 1
fi
if [[ $rebuild_exit -eq 0 ]]; then
    log_info "Deferred rebuild recovery SUCCEEDED — clearing marker"
    rm -f "$MARKER_PATH" 2>/dev/null || true
    exit 0
fi

if [[ "$infra_class" == "true" ]]; then
    # The rebuild may have written its own marker (its class, its own bounds): the
    # ruleset-missing class and its bound of one attempt are kept instead.
    vstatus="$(validator_status)"
    exhaust_infra "rebuild failed (exit $rebuild_exit)" "$vstatus" || true
    log_error "RECOVERY FAILED ($failure_class): rebuild failed (exit $rebuild_exit), validator: ${vstatus}; no further attempt this boot. Run: nftban firewall rebuild"
    exit 1
fi

# Rebuild still failed
log_warn "Deferred rebuild recovery failed (exit $rebuild_exit)"

# The rebuild itself already updated the marker via _rebuild_marker_write.
# We just need to check if it's now exhausted.
if [[ -f "$MARKER_PATH" ]]; then
    new_exhausted=$(jq -r '.exhausted // false' "$MARKER_PATH" 2>/dev/null || echo "false")
    new_count=$(jq -r '.retry_count // 0' "$MARKER_PATH" 2>/dev/null || echo "0")
    if [[ "$new_exhausted" == "true" ]]; then
        log_warn "Recovery exhausted after $new_count attempts — operator intervention required"
        log_warn "Run: nftban firewall rebuild"
    else
        log_info "Retry count: $new_count/$max_retries — will try again on next trigger"
    fi
fi

exit 1
