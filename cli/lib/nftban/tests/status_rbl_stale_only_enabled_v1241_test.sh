#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 U18: status says STALE for RBL only when RBL is enabled
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status-rbl-stale-only-enabled-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_rbl_stale_only_enabled_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="DOC-RBL-HELP-DAILY-VS-12H-TIMER remainder (U18). Up to v1.240 the status RBL row appended ', STALE — result Unavailable' to a last check older than 48 h even when RBL was DISABLED, where no check is expected. Runs the REAL RBL block of cmd_status.sh (extracted from '# RBL Monitoring' to its echo) with a sandbox config dir, a last_check 5 days old and the shared enable rule stubbed: DISABLED shows the age without STALE; ENABLED with the same age still says STALE; ENABLED and recent has no STALE. NFTBAN_TEST_SUBJECT can point at another copy of cmd_status.sh (BEFORE run). Hermetic."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_status.sh}"
awk '/^    # RBL Monitoring$/{f=1} f{print} f&&/^    echo ""$/{exit}' "$SUBJECT" > "$W/block.sh"
[[ -s "$W/block.sh" ]] || { echo "NOT_EXECUTED: RBL block not found in $SUBJECT"; exit 1; }
mkdir -p "$W/etc" "$W/cache"
run_block() {  # $1 = enable rc (0 enabled, 1 disabled), $2 = last_check age in seconds
    printf '%s\n' "$(( $(date +%s) - $2 ))" > "$W/cache/last_check"
    ( export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_RBL_CACHE_DIR="$W/cache" NFTBAN_LIB_DIR="$W/none"
      _rc="$1"
      nftban_module_effective_enabled() { return "$_rc"; }
      _source_local() { :; }
      eval "rbl_row() { $(cat "$W/block.sh")
      }"
      rbl_row ) 2>&1
}
echo "=== status RBL row: STALE only when enabled ==="
out=$(run_block 1 432000)
grep -q 'RBL Monitoring.* DISABLED (last: 5 days ago)$' <<<"$out" && ok "D1 disabled, 5 days: age shown, no STALE" || bad "D1: $out"
out=$(run_block 0 432000)
grep -q 'ENABLED (last: 5 days ago, STALE — result Unavailable)' <<<"$out" && ok "E1 enabled, 5 days: STALE kept" || bad "E1: $out"
out=$(run_block 0 600)
grep -q 'ENABLED (last: 10 min ago)$' <<<"$out" && ok "E2 enabled, 10 min: no STALE" || bad "E2: $out"
echo "=== status_rbl_stale_only_enabled: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
