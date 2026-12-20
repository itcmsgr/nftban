#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - a mode-projection purge never verifies against an unread table
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="projection_purge_unread_table_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="Row 1289 A2/A3 (v1.241). _nftban_ddos_purge_projection and _nftban_portscan_purge_projection delete the other mode's objects, then VERIFY by listing table nftban again. _nftban_*_live_objects listed nothing when that read FAILED, so the verify pass saw no residue and returned 0 (mode-exclusive projection established) from an unknown state. Drives the REAL purge + live_objects functions (extracted by name) against a stub nft and stub typed probe. Arms per module: P1 readable table, objects deleted -> rc 0; P2 read fails, table PRESENT -> rc 1; P3 read fails, probe CANNOT_READ -> rc 1; P4 read fails, table positively ABSENT -> rc 0; P5 residue survives -> rc 1 (control). Set PURGE_SUBJECT_ROOT to an older tree: P2 and P3 must FAIL there."
# meta:inventory.files="projection_purge_unread_table_v1241_test.sh"
# meta:inventory.binaries="bash,awk,mktemp"
# meta:inventory.env_vars="PURGE_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="projection_purge_unread_table_v1241_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
ROOT="${PURGE_SUBJECT_ROOT:-$REPO}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

# Stubs. MOCK_LIST_RC: rc of `nft list table`; MOCK_PROBE: PRESENT | ABSENT | CANNOT_READ;
# MOCK_DELETE_WORKS=1 empties the live table on delete. No nft is executed.
MOCK_LIST_RC=0; MOCK_PROBE=PRESENT; MOCK_DELETE_WORKS=1; MOCK_LIVE=""
nft() { [[ "$1 $2" == "list table" ]] || return 99; [[ "$MOCK_LIST_RC" == 0 ]] || return "$MOCK_LIST_RC"; printf '%s\n' "table $3 nftban {" "$MOCK_LIVE" "}"; }
nft_fragment_delete_object() { [[ "$MOCK_DELETE_WORKS" == 1 ]] && MOCK_LIVE=""; return 0; }
# shellcheck disable=SC2034  # read by the sourced live_objects
NFTBAN_NFT_PROBE_ABSENT="ABSENT" NFTBAN_NFT_PROBE_VERDICT=""
# shellcheck disable=SC2034
nftban_nft_probe_table() { NFTBAN_NFT_PROBE_VERDICT="$MOCK_PROBE"; [[ "$MOCK_PROBE" != CANNOT_READ ]]; }
_nftban_ddos_log() { :; }; _nftban_portscan_log() { :; }

run_module() { # module file
    local mod="$1" src="$ROOT/cli/lib/nftban/core/$2"
    echo "=== $mod ==="
    [[ -f "$src" ]] || { no "$src missing"; return; }
    awk -v a="^_nftban_${mod}_purge_projection\\\\(\\\\) *\\\\{" -v b="^_nftban_${mod}_live_objects\\\\(\\\\) *\\\\{" \
        '$0 ~ a || $0 ~ b {f=1} f{print} f && /^}/{f=0}' "$src" > "$W/$mod.sh"
    grep -E "^_NFTBAN_${mod^^}_SHARED_SETS=" "$src" >> "$W/$mod.sh" || true
    grep -q "_nftban_${mod}_live_objects()" "$W/$mod.sh" && grep -q "_nftban_${mod}_purge_projection()" "$W/$mod.sh" \
        && grep -q "_SHARED_SETS=" "$W/$mod.sh" \
        || { no "$mod: functions not extracted"; return; }
    # shellcheck source=/dev/null
    source "$W/$mod.sh"
    local fn="_nftban_${mod}_purge_projection" obj="	chain ${mod}_tier2 {" rc
    case_run() { MOCK_LIST_RC="$1" MOCK_PROBE="$2" MOCK_DELETE_WORKS="$3"; MOCK_LIVE="$obj"; rc=0; "$fn" classic >/dev/null 2>"$W/err" || rc=$?; }
    case_run 0 PRESENT 1;     [[ $rc == 0 ]] && ok "$mod P1 readable table, objects deleted -> rc 0" || no "$mod P1 rc=$rc" "$(head -1 "$W/err")"
    case_run 1 PRESENT 1;     [[ $rc != 0 ]] && ok "$mod P2 read fails, table PRESENT -> refused (rc $rc)" || no "$mod P2 failed read claimed exclusivity (rc 0)"
    case_run 1 CANNOT_READ 1; [[ $rc != 0 ]] && ok "$mod P3 read fails, probe CANNOT_READ -> refused (rc $rc)" || no "$mod P3 failed read claimed exclusivity (rc 0)"
    case_run 1 ABSENT 1;      [[ $rc == 0 ]] && ok "$mod P4 table positively ABSENT -> nothing to remove, rc 0" || no "$mod P4 rc=$rc" "$(head -1 "$W/err")"
    case_run 0 PRESENT 0;     [[ $rc != 0 ]] && grep -q "still present" "$W/err" && ok "$mod P5 control: surviving object -> residue, rc $rc" || no "$mod P5 residue not reported (rc $rc)"
}
run_module ddos nftban_ddos.sh
run_module portscan nftban_portscan.sh

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
