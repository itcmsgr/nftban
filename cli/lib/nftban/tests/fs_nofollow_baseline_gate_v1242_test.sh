#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the file-safety gate blocks new faults against its counted baseline
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="fs_nofollow_baseline_gate_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="D14-GATE. Runs the real check-artifact-class-authority.sh --fs-nofollow in a copy of the tracked files: P1 the current tree passes; F1 an old fault replaced by a new one in the same file, the total unchanged, fails with NEW and STALE; F2 a baseline row that matches nothing and a TOTAL that does not add up fail; R1 the workflow runs the gate without report mode. Not executed without go."
# meta:inventory.files="fs_nofollow_baseline_gate_v1242_test.sh"
# meta:inventory.binaries="bash,git,tar,grep,sed,python3,go"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="fs_nofollow_baseline_gate_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="fs-security"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:ta.timeout="300"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
not_executed(){ echo "  NOT_EXECUTED: $1"; echo "RESULT: NOT_EXECUTED"; exit 3; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v go >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || not_executed "go or python3 missing"
# sandbox: $W/tree = a copy of the tracked files, in its own git repository
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || not_executed "not a git checkout"
mkdir "$W/tree"
git -C "$REPO" ls-files -z | tar -C "$REPO" --null -T - -cf - | tar -C "$W/tree" -xf -
cd "$W/tree"
git init -q . && git add -A >/dev/null 2>&1
# expect <label> <rc> <text or ""> : run the gate, compare the exit code and one line of output
expect(){
    local rc=0; gate > "$W/out" 2>&1 || rc=$?
    if [[ "$rc" -eq "$2" ]] && { [[ -z "$3" ]] || grep -F -- "$3" "$W/out" >/dev/null; }; then ok "$1"
    else no "$1" "rc=$rc $(grep -E 'FAIL|BASELINE|FINDING' "$W/out" | tail -4 | tr '\n' ' ')"; fi
}
gate(){ ./scripts/ci/check-artifact-class-authority.sh --fs-nofollow; }
B=scripts/ci/data/fs-nofollow-baseline.tsv; known="$(sed -n 's/^# TOTAL=//p' "$B")"

expect "P1 the current tree passes" 0 "BASELINE known=$known found=$known new=0 stale=0 wrong=0"

sed -i 's|^\( *\)touch "$trace_log"$|\1printf x > "$trace_log"|' cli/lib/nftban/cli/cmd_debug.sh
expect "F1 one old fault replaced by a new one: fails, the total alone would pass" 1 "BASELINE known=$known found=$known new=1 stale=1 wrong=0"
if grep '\[FAIL\] NEW write cli/lib/nftban/cli/cmd_debug.sh' "$W/out" >/dev/null; then ok "F1 the new line is named"; else no "F1 the new line is not named"; fi
git checkout -q -- cli/lib/nftban/cli/cmd_debug.sh

printf '1\twrite\tcli/lib/nftban/cli/cmd_debug.sh\ttouch -> /var/log/nftban/zz | touch /var/log/nftban/zz\n' >> "$B"
expect "F2 a stale row and a wrong TOTAL fail" 1 "new=0 stale=1 wrong=1"

if grep -E 'FS_NOFOLLOW_MODE' .github/workflows/*.yml >/dev/null; then no "R1 a workflow sets the mode"; else ok "R1 no workflow switches the gate to report mode"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
