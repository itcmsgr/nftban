#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the IFS scan blocks
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ifs_split_gate_blocking_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="IFS-GATE. The CLI runs with IFS=newline+tab, so 'read -r a b' on a line with spaces puts everything into a. Runs the real check-pipefail-epipe-shortcircuit.sh --ifs-split in a copy of the tracked files: P1 the current tree passes with 0 findings; F1 a planted read fails; P2 the same read with its own IFS passes; R1 the workflow does not set report mode; B1 the repaired PRO health read gets owner and time as two values under the CLI IFS."
# meta:inventory.files="ifs_split_gate_blocking_v1242_test.sh"
# meta:inventory.binaries="bash,git,tar,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="ifs_split_gate_blocking_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-ifs"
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
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
not_executed(){ echo "  NOT_EXECUTED: $1"; echo "RESULT: NOT_EXECUTED"; exit 3; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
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
gate(){ ./scripts/ci/check-pipefail-epipe-shortcircuit.sh --ifs-split; }
S=cli/lib/nftban/cli/cmd_debug.sh

expect "P1 the current tree passes with no finding" 0 "findings=0 mode=blocking"

printf '\nzz_plant(){ local a b; read -r a b < <(stat -c "%%U %%Y" /etc/hostname); echo "$a $b"; }\n' >> "$S"
expect "F1 a read that the CLI IFS does not split fails" 1 "$S"

git checkout -q -- "$S"
printf '\nzz_plant(){ local a b; IFS=" " read -r a b < <(stat -c "%%U %%Y" /etc/hostname); echo "$a $b"; }\n' >> "$S"
expect "P2 the same read with its own IFS passes" 0 "findings=0"

if grep -E 'IFS_SPLIT_MODE' .github/workflows/*.yml >/dev/null; then no "R1 a workflow sets the mode"; else ok "R1 no workflow switches the scan to report mode"; fi

# the repaired line itself, run under the CLI IFS of this test
line="$(grep -m1 -F "read -r owner mtime < <(stat" "$REPO/cli/lib/nftban/lib/nftban_pro.sh" || true)"
got="$(f="$REPO/VERSION" bash -c 'IFS=$'"'\\n\\t'"'; r(){ local owner="" mtime=""; '"$line"'
    echo "$owner/$mtime"; }; r' 2>&1 || true)"
want="$(stat -c '%u/%Y' "$REPO/VERSION")"
if [[ -n "$line" && "$got" == "$want" ]]; then ok "B1 the PRO health read gets owner and time as two values under the CLI IFS"; else no "B1 the PRO health read" "got '$got', want '$want'"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
