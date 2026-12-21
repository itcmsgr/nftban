#!/usr/bin/env bash
# =============================================================================
# NFTBan - module enable/disable: the lock refusal names its real cause (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="module_txn_lock_reason_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 row 1006 RC1: a non-root operator's `nftban ddos enable` was REFUSED with 'the convergence lock is held by another nft operation' when the real cause was that the root-only writers lock could not be opened. Part 1 drives the REAL _nftban_plan_lock_acquire: an unopenable lock path returns 2, a lock held by another process returns 1. Part 2 drives the REAL nftban_module_txn with the lock primitive stubbed to each rc: rc 1 keeps the busy wording; rc 2 says 'not permitted for the nftban operator role as of v1.241' for a non-root caller (the root branch says the lock file could not be opened) and never says 'held by another'. Both refusals keep rc 7. Sandbox paths only; no kernel, daemon or unit is touched."
# meta:ta.id="module_txn_lock_reason_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="daemon-runtime-authority"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="120"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/lib/module_txn.sh,cli/lib/nftban/lib/nft_writers.sh"
# meta:inventory.binaries="bash,flock"
# meta:inventory.env_vars="NFTBAN_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================

set -Eeuo pipefail

ROOT="${NFTBAN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
LIB="$ROOT/cli/lib/nftban/lib"
FAILURES=0; CHECKS=0
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL  $1"; }
ok()   { CHECKS=$((CHECKS + 1)); echo "  ok    $1"; }

for f in "$LIB/module_authority.sh" "$LIB/module_txn.sh" "$LIB/nft_writers.sh"; do
    [[ -f "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }
done
command -v flock >/dev/null 2>&1 || { echo "::error::NOT_EXECUTED: flock missing (precondition, not a verdict)"; exit 2; }

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
export NFTBAN_CONFIG_DIR="$TMPD/etc" NFTBAN_DATA_DIR="$TMPD/data" NFTBAN_LOG_DIR="$TMPD/log" \
       NFTBAN_RUN_DIR="$TMPD/run" NFTBAN_STATE_DIR="$TMPD/data/state" NFTBAN_PLAN_RECORD_DIR="$TMPD/run"
mkdir -p "$NFTBAN_CONFIG_DIR" "$NFTBAN_STATE_DIR" "$NFTBAN_LOG_DIR" "$NFTBAN_RUN_DIR"

echo "=== module txn lock refusal reason (v1.241) — euid $EUID ==="

# ---- Part 1: the REAL lock primitive --------------------------------------------------------
part1() {
    # shellcheck source=/dev/null
    source "$LIB/module_authority.sh" >/dev/null 2>&1 || true
    declare -F _nftban_plan_lock_acquire >/dev/null || { echo "::error::_nftban_plan_lock_acquire not defined"; exit 1; }
    unset NFTBAN_NFTLOCK_HELD NFTBAN_PLAN_LOCK_WAIT
    local rc

    export NFTBAN_WRITERS_DIR="$TMPD/w-unopenable"
    mkdir -p "$NFTBAN_WRITERS_DIR/nft_operations.lock"     # a directory: never openable for append
    rc=0; ( _nftban_plan_lock_acquire ) 2>/dev/null || rc=$?
    [[ "$rc" == "2" ]] && ok "P1a unopenable lock path -> rc 2" || fail "P1a unopenable lock path: rc=$rc, want 2"

    export NFTBAN_WRITERS_DIR="$TMPD/w-busy"
    mkdir -p "$NFTBAN_WRITERS_DIR"; : > "$NFTBAN_WRITERS_DIR/nft_operations.lock"
    flock "$NFTBAN_WRITERS_DIR/nft_operations.lock" sleep 30 &
    local holder=$!
    for _ in $(seq 1 50); do
        flock -n "$NFTBAN_WRITERS_DIR/nft_operations.lock" true 2>/dev/null || break
        sleep 0.1
    done
    rc=0; ( _nftban_plan_lock_acquire ) 2>/dev/null || rc=$?
    kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
    [[ "$rc" == "1" ]] && ok "P1b lock held by another process -> rc 1" || fail "P1b busy lock: rc=$rc, want 1"
}
# Part 1 sources the library in a subshell (it must not leak into part 2); its verdict lines are
# counted here because the subshell's counters do not propagate.
p1="$( ( part1 ) 2>&1 )" || { echo "$p1"; fail "P1 subshell exited non-zero"; }
echo "$p1" | grep -E '^  (ok|FAIL) ' || true
CHECKS=$((CHECKS + $(grep -c '^  ok ' <<<"$p1" || true)))
FAILURES=$((FAILURES + $(grep -c '^  FAIL ' <<<"$p1" || true)))
[[ "$(grep -c '^  ok ' <<<"$p1" || true)" == "2" ]] || fail "P1 did not report both arms"

# ---- Part 2: the REAL transaction with the lock primitive stubbed ----------------------------
part2() {
    local want_rc_lock="$1" out rc
    (
        # shellcheck source=/dev/null
        source "$LIB/module_txn.sh"
        for fn in nftban_module_set_enabled nftban_module_effective_enabled \
                  nftban_module_report_modes nftban_plan_generation_current \
                  nftban_plan_record_path _nftban_plan_lock_release _nftban_module_enable_var \
                  nftban_ddos_reconcile _nftban_ddos_txn_prepare _nftban_ddos_kernel_observe \
                  _nftban_ddos_expected_kclass _nftban_ddos_txn_record_write; do
            eval "$fn() { return 0; }"
        done
        eval "_nftban_plan_lock_acquire() { return $want_rc_lock; }"
        unset NFTBAN_PLAN_TARGET_GENERATION
        nftban_module_txn ddos enable
    )
}

out=""; rc=0; out="$(part2 1 2>&1)" || rc=$?
if [[ "$rc" == "7" && "$out" == *"held by another nft operation"* ]]; then ok "P2a busy lock -> REFUSED rc 7, busy wording"
else fail "P2a busy lock: rc=$rc out=$(tail -2 <<<"$out")"; fi

out=""; rc=0; out="$(part2 2 2>&1)" || rc=$?
if [[ "$out" == *"held by another"* ]]; then
    fail "P2b unopenable lock still says 'held by another': $(tail -1 <<<"$out")"
elif (( EUID != 0 )); then
    [[ "$rc" == "7" && "$out" == *"not permitted for the nftban operator role as of v1.241"* && "$out" != *"needs root"* ]] \
        && ok "P2b non-root unopenable lock -> 'not permitted for the nftban operator role as of v1.241', rc 7" \
        || fail "P2b non-root: rc=$rc out=$(tail -1 <<<"$out")"
else
    [[ "$rc" == "7" && "$out" == *"could not be opened"* ]] && ok "P2b root unopenable lock -> 'could not be opened', rc 7" \
        || fail "P2b root: rc=$rc out=$(tail -1 <<<"$out")"
fi

echo "checks ok: $CHECKS · failures: $FAILURES"
(( FAILURES == 0 )) || exit 1
echo "PASS"
