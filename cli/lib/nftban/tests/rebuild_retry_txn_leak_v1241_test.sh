#!/usr/bin/env bash
# =============================================================================
# NFTBan - a failed rebuild attempt never leaves its convergence transaction open (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="rebuild_retry_txn_leak_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="Row 1281 (v1.241): the rebuild recovery failed on EL9 with exit 7 because the first attempt's POSTVALIDATION_REGRESSION branch rolled back and returned 2 with its convergence transaction still open, so the immediate retry in the same shell refused with 'nftban_plan_txn_begin: a transaction is already open'. (1) _firewall_rebuild_serialized aborts a transaction the attempt left open (core stub returns 2 with NFTBAN_PLAN_TARGET_GENERATION set): abort called once, variable unset, rc kept; a second attempt in the same shell opens its transaction (real nftban_plan_txn_begin guard: target unset). (2) a clean attempt (no open transaction) calls no abort. (3) static: the REGRESSION rollback branch and the FATAL rollback-failed branch of _firewall_rebuild_core abort before they return. Hermetic: sandbox lock dir, stubbed core/abort, no nft, no systemd."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:inventory.binaries="bash,flock"
# meta:inventory.env_vars="NFTBAN_WRITERS_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="rebuild_retry_txn_leak_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="rebuild"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CMD="$ROOT/cli/lib/nftban/cli/cmd_firewall.sh"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }

SB=$(mktemp -d) || exit 1
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/writers" "$SB/empty-lib"
export NFTBAN_WRITERS_DIR="$SB/writers" NFTBAN_LIB_DIR="$SB/empty-lib"

echo "=== rebuild retry: no leaked convergence transaction (row 1281) ==="
# (3) static first: it needs no sourcing.
reg="$(awk '/Rollback successful — firewall restored to pre-rebuild state/{f=1} f&&/return 2  # FAILED \(rolled back\)/{print; exit} f' "$CMD")"
fat="$(awk '/FATAL: Rollback FAILED/{f=1} f&&/return 3  # FATAL \(rollback failed\)/{print; exit} f' "$CMD")"
grep -q 'nftban_plan_txn_abort' <<<"$reg" && ok "3a REGRESSION rollback branch aborts its transaction before return 2" || bad "3a no abort on the REGRESSION branch"
grep -q 'nftban_plan_txn_abort' <<<"$fat" && ok "3b FATAL rollback-failed branch aborts its transaction before return 3" || bad "3b no abort on the FATAL branch"

# shellcheck source=/dev/null
source "$CMD" 2>/dev/null
set +Eeu   # cmd_firewall.sh enables errexit at top level
declare -F _firewall_rebuild_serialized >/dev/null || { bad "subject _firewall_rebuild_serialized not defined"; echo "=== FAILS=$FAILS ==="; exit 1; }

# Stubs: lock helpers to the sandbox, the core, the abort and the lifecycle helpers.
nftban_root_lock_path() { printf '%s/%s' "$SB/writers" "$1"; }
nftban_root_lock_dir_ready() { return 0; }
_rebuild_is_update_lifecycle() { return 1; }
_rebuild_prune_parent_check() { return 0; }
_rebuild_publish_refusal() { return 0; }
_rebuild_optval() { return 1; }
ABORTS=0; CORE_SAW_OPEN=""
nftban_plan_txn_abort() { ABORTS=$((ABORTS+1)); unset NFTBAN_PLAN_TARGET_GENERATION NFTBAN_PLAN_TXN_RERESOLVE NFTBAN_PLAN_TXN_LOCKFD; return 0; }
core_leaks() {  # stand-in for _firewall_rebuild_core: opens a txn and returns 2 without abort
    CORE_SAW_OPEN="${NFTBAN_PLAN_TARGET_GENERATION:-}"
    export NFTBAN_PLAN_TARGET_GENERATION=4
    return 2
}
core_clean() { CORE_SAW_OPEN="${NFTBAN_PLAN_TARGET_GENERATION:-}"; return 0; }

# (1) leaked transaction -> aborted; rc kept; the retry starts with no open transaction
_firewall_rebuild_core() { core_leaks; }
unset NFTBAN_PLAN_TARGET_GENERATION
_firewall_rebuild_serialized > "$SB/1.out" 2>&1; rc=$?
if [[ $rc -eq 2 && $ABORTS -eq 1 && -z "${NFTBAN_PLAN_TARGET_GENERATION:-}" ]] && grep -q 'transaction 4 open: aborted' "$SB/1.out"; then
    ok "1a failed attempt with an open transaction -> aborted once, rc 2 kept, reported"
else bad "1a rc=$rc aborts=$ABORTS target='${NFTBAN_PLAN_TARGET_GENERATION:-}' out=$(head -c 200 "$SB/1.out")"; fi
_firewall_rebuild_serialized > "$SB/2.out" 2>&1
[[ -z "$CORE_SAW_OPEN" ]] && ok "1b the retry in the same shell starts with no open transaction" || bad "1b retry saw open transaction $CORE_SAW_OPEN"

# (2) clean attempt -> no abort
ABORTS=0; _firewall_rebuild_core() { core_clean; }
_firewall_rebuild_serialized > "$SB/3.out" 2>&1; rc=$?
[[ $rc -eq 0 && $ABORTS -eq 0 ]] && ok "2 attempt without an open transaction -> no abort" || bad "2 rc=$rc aborts=$ABORTS"

echo "=== rebuild_retry_txn_leak: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
