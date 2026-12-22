#!/usr/bin/env bash
# =============================================================================
# NFTBan - CIDR merge: a missing merge tool does not end the caller (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cidr_merge_rc2_errexit_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-CIDR-MERGE-RC2-KILLS-CALLER-UNDER-ERREXIT-WITHOUT-AGGREGATE6: nftban_cidr_merge called its method functions bare; they return 2 for 'not installed here', so a caller under set -Eeuo pipefail (the CLI's mode) ended at the first missing tool (aggregate6 is not installed by default on EL), before netmask or the bash merge was tried. Runs the REAL nftban_dataset_cidr.sh under set -Eeuo pipefail with a PATH that has no aggregate6 and no netmask: T1 the caller continues, the bash merge produces the merged list (overlaps removed) and one INFO line names the missing tools; T2 the same with an empty input (returns 0, empty output); T3 a failing merge (rc 1) is returned to the caller, which handles it with `if !`, and the shell continues; T4 the real feeds loader caller handles a merge failure with `|| { log; empty file; }` (structural). Reserved documentation prefixes only; in-memory temp files, no network, no nft."
# meta:input="cli/lib/nftban/lib/nftban_dataset_cidr.sh, cli/lib/nftban/core/nftban_feeds.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,ln,grep,rm"
# meta:inventory.files="cli/lib/nftban/lib/nftban_dataset_cidr.sh,cli/lib/nftban/core/nftban_feeds.sh"
# meta:inventory.binaries="bash,mktemp,ln,grep,rm"
# meta:inventory.env_vars="PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cidr_merge_rc2_errexit_v1241_test"
# meta:ta.owner="feeds"
# meta:ta.module="feeds"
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# A PATH with the tools the merge uses but WITHOUT aggregate6 and netmask.
mkdir -p "$T/bin"
for tool in sort cut grep sed wc mktemp cat rm mv head tail tr awk date logger dirname basename; do
    p=$(command -v "$tool" 2>/dev/null) && ln -s "$p" "$T/bin/$tool"
done

# run_caller INPUT-FILE -> runs a caller under the CLI's errexit mode; prints its output
run_caller() {
    PATH="$T/bin" NFTBAN_LIB_DIR="$LIB" IN="$1" OUT="$T/out" /bin/bash -c '
        set -Eeuo pipefail
        source "$NFTBAN_LIB_DIR/lib/nftban_dataset_cidr.sh"
        command -v aggregate6 >/dev/null && { echo "FIXTURE: aggregate6 visible"; exit 9; }
        command -v netmask >/dev/null && { echo "FIXTURE: netmask visible"; exit 9; }
        nftban_cidr_merge "$IN" "$OUT" 4
        echo "CALLER_CONTINUED rc=$?"
    ' 2>&1
}

echo "T1: no aggregate6, no netmask, set -Eeuo pipefail"
printf '%s\n' 192.0.2.0/24 192.0.2.128/25 198.51.100.7 203.0.113.0/26 > "$T/in"
out=$(run_caller "$T/in"); rc=$?
if [[ "$out" == *CALLER_CONTINUED* ]]; then ok "T1 caller continued (rc=$rc)"; else no "T1 caller ended: rc=$rc out=[$out]"; fi
if [[ -s "$T/out" ]] && ! grep -qx '192.0.2.128/25' "$T/out" && grep -qx '192.0.2.0/24' "$T/out"; then
    ok "T1 bash merge produced the merged list ($(wc -l < "$T/out") lines, contained /25 removed)"
else no "T1 merged list wrong: $(tr '\n' ' ' < "$T/out" 2>/dev/null)"; fi
if [[ "$out" == *"aggregate6, netmask not available on this host; using the bash merge"* ]]; then
    ok "T1 the missing tools are named once"
else no "T1 no honest line for the missing tools: [$out]"; fi

echo "T2: empty input"
: > "$T/empty"; rm -f "$T/out"
out=$(run_caller "$T/empty")
if [[ "$out" == *"CALLER_CONTINUED rc=0"* && ! -s "$T/out" ]]; then ok "T2 empty input: rc 0, empty output"; else no "T2: [$out]"; fi

echo "T3: a failing merge is returned, and an 'if !' caller continues"
out=$(PATH="$T/bin" NFTBAN_LIB_DIR="$LIB" /bin/bash -c '
    set -Eeuo pipefail
    source "$NFTBAN_LIB_DIR/lib/nftban_dataset_cidr.sh"
    _nftban_cidr_merge_bash() { return 1; }     # every method fails
    printf "192.0.2.0/24\n" > "'"$T"'/in3"
    if ! nftban_cidr_merge "'"$T"'/in3" "'"$T"'/out3" 4; then echo "MERGE_FAILED_HANDLED"; fi
    echo "CALLER_CONTINUED"
' 2>&1)
if [[ "$out" == *MERGE_FAILED_HANDLED*CALLER_CONTINUED* ]]; then ok "T3 rc 1 returned and handled"; else no "T3: [$out]"; fi

echo "T4: the feeds loader handles a merge failure"
F="$LIB/core/nftban_feeds.sh"
for fam in 4 6; do
    if grep -qF "_feeds_merge_cidrs \"\$ipv${fam}_list\" \"\$ipv${fam}_merged\" ${fam} || { nftban_feeds_log ERROR" "$F"; then
        ok "T4 IPv${fam} merge call is guarded"
    else no "T4 IPv${fam} merge call in nftban_feeds.sh is bare"; fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
