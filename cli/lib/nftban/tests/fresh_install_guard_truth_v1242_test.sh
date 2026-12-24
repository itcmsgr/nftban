#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the fresh-install guard says EXECUTED or NOT TESTED
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="fresh_install_guard_truth_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="CI-FRESH-INSTALL-SKIP-REPORTS-SUCCESS-001. Runs the real scripts/ci/fresh-install-guard-result.sh with the step outcomes of the workflow: P1 installed and passed; F1 no package is NOT TESTED and fails; F2 failed assertions; F3 a cancelled guard step is NOT TESTED; S1-S4 the summary passes only when every platform of the workflow matrix is EXECUTED - PASS. W1 every matrix platform has its job output, and the workflow has no skip step that ends with success. No installation is done here."
# meta:inventory.files="fresh_install_guard_truth_v1242_test.sh"
# meta:inventory.binaries="bash,grep,sed,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="fresh_install_guard_truth_v1242_test"
# meta:ta.owner="test-infra"
# meta:ta.module="ci-fresh-install"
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
command -v jq >/dev/null 2>&1 || not_executed "jq missing"
R="$REPO/scripts/ci/fresh-install-guard-result.sh"
Y="$REPO/.github/workflows/ci-fresh-install-namespace-guard.yml"
export UPSTREAM_RUN=42 GITHUB_STEP_SUMMARY="$W/page" GITHUB_OUTPUT="$W/output"
# platform <label> <download outcome> <guard outcome> <rc> <result>
platform(){
    local rc=0; : > "$W/output"
    DISTRO=ubuntu22.04 ARTIFACT=deb-ubuntu22.04 DOWNLOAD="$2" GUARD="$3" bash "$R" platform > "$W/out" 2>&1 || rc=$?
    if [[ "$rc" -eq "$4" && "$(cat "$W/output")" == "ubuntu2204=$5" ]]; then ok "$1"; else no "$1" "rc=$rc $(cat "$W/output" "$W/out" | tr '\n' ' ')"; fi
}
# summary <label> <json> <rc> <line>
summary(){
    local rc=0; RESULTS="$2" bash "$R" summary > "$W/out" 2>&1 || rc=$?
    if [[ "$rc" -eq "$3" ]] && grep -xF -- "$4" "$W/out" >/dev/null; then ok "$1"; else no "$1" "rc=$rc $(tr '\n' ' ' < "$W/out")"; fi
}
platform "P1 installed, assertions passed: EXECUTED - PASS" success success 0 "EXECUTED - PASS"
platform "F1 no package: NOT TESTED, the job fails" failure skipped 1 "NOT TESTED"
platform "F2 assertions failed: EXECUTED - FAIL (its own step already failed the job)" success failure 0 "EXECUTED - FAIL"
platform "F3 the guard step was cancelled: NOT TESTED, the job fails" success cancelled 1 "NOT TESTED"

mapfile -t distros < <(sed -n 's/^ *- distro: *//p' "$Y"); n=${#distros[@]}
all="{"; for d in "${distros[@]}"; do all+="\"${d//./}\":\"EXECUTED - PASS\","; done; all="${all%,}}"
summary "S1 every platform executed and passed: exit 0" "$all" 0 "$n of $n platforms: installation executed and passed"
summary "S2 one platform not tested: exit 1, named" "$(jq -c '.debian12="NOT TESTED"' <<< "$all")" 1 "| debian12 | NOT TESTED |"
summary "S3 a platform without any result counts as NOT TESTED" "$(jq -c 'del(.ubuntu2604)' <<< "$all")" 1 "| ubuntu26.04 | NOT TESTED |"
summary "S4 no results at all: exit 1" "null" 1 "0 of $n platforms: installation executed and passed"

miss=""; for d in "${distros[@]}"; do grep -F "      ${d//./}: \${{ steps.result.outputs.${d//./} }}" "$Y" >/dev/null || miss+="$d "; done
if [[ "$n" -ge 9 && -z "$miss" ]]; then ok "W1 all $n platforms of the matrix have their output"; else no "W1 platforms without output" "$n: $miss"; fi
if grep -E '^ *exit 0' "$Y" >/dev/null; then no "W2 a step ends with exit 0"; else ok "W2 no step of the workflow ends early with success"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
