#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - health/status advice: no false all-clear, no broad repair, effects named (UX-13)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_status_advice_truth_ux13_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241 UX-13b P7/P8 and the UX-13d parts in the status and health files. N arms run the real nftban_health_render_terminal with one SECURITY warning and no error: the NOTE does not say FULLY FUNCTIONAL, does not call every warning optional and does not name a help topic that does not exist; the QUICK COMMANDS footer offers no bare 'nftban health fix' (target all). R arm: the readiness pointer that offers firewall rebuild names what the rebuild removes. I arm: the installation-incomplete advice names a target per kind, and each target exists. C arms run the real verdict box of 'nftban health conflicts': it names the running firewalls that --fix disables, says that an enabled but stopped service is not changed, and prints nothing of this on a clean host; the usage and the help name them too. Hermetic: no root, no system change, no traffic."
#
# meta:input="result arrays and verdict globals set by the test"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,awk,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_render.sh,cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/cli/cmd_health_analysis.sh"
# meta:inventory.binaries="bash,awk,grep,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_status_advice_truth_ux13_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-render"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
L="$(cd "$TEST_DIR/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
has() { [[ "$1" == *"$2"* ]]; }
SB="$(mktemp -d "${TMPDIR:-/tmp}/ux13_advice.XXXXXX")"; trap 'rm -rf "$SB"' EXIT

echo "=== N: health diagnostics NOTE and QUICK COMMANDS beside a SECURITY warning ==="
out=$(env -i PATH=/usr/bin:/bin HOME="$SB" NFTBAN_CONFIG_DIR="$SB" bash -c '
    declare -gA NFTBAN_HEALTH_RESULTS=([ruleset_fingerprint]=1) NFTBAN_HEALTH_ISSUES=()
    declare -ga NFTBAN_HEALTH_ERRORS=() NFTBAN_HEALTH_WARNINGS=("SECURITY: nftban ruleset fingerprint MISMATCH")
    NFTBAN_HEALTH_ERROR_COUNT=0; NFTBAN_HEALTH_WARNING_COUNT=1
    source "$1" && nftban_health_render_terminal' _ "$L/core/nftban_health_render.sh" 2>&1)
has "$out" "SECURITY: nftban ruleset fingerprint MISMATCH" && has "$out" "QUICK COMMANDS" \
    && ok "N0 the real render printed the warning and the footer" || bad "N0 render: $out"
for s in "FULLY FUNCTIONAL" "OPTIONAL features, not problems" "nftban help optional"; do
    has "$out" "$s" && bad "N1 the NOTE still says '$s'" || ok "N1 the NOTE does not say '$s'"
done
has "$out" "Firewall verdict: nftban health" && ok "N2 the NOTE names the command with the firewall verdict" || bad "N2 NOTE: $out"
if grep -qE 'nftban health fix([[:space:]]{2,}|$)' <<<"$out" || grep -qi 'auto-fix' <<<"$out"; then
    bad "N3 a bare 'nftban health fix' is offered"
else ok "N3 no bare 'nftban health fix'"; fi
has "$out" "nftban health fix <target>" && ok "N4 the footer offers the targeted form" || bad "N4 targeted form missing"

echo "=== R: the readiness pointer names what a rebuild removes ==="
out=$(env -i PATH=/usr/bin:/bin NFTBAN_LIB_DIR="$L" bash -c '
    source "$1" >/dev/null 2>&1; set +e +u; trap - ERR
    nftban_render_operator_readiness "{\"status\":\"protected\",\"findings\":[]}" COMMITTED 0 3 0' _ "$L/core/nftban_output.sh" 2>&1)
has "$out" "clear: nftban firewall rebuild — recreates the nftban tables; rules added to them outside NFTBan are removed" \
    && ok "R1 the rebuild pointer names its effect" || bad "R1: $out"

echo "=== I: installation incomplete, advice per kind ==="
body=$(awk '/INSTALLATION INCOMPLETE/{p=1} p{print} p && /status=2/{exit}' "$L/core/nftban_health.sh")
[[ -n "$body" ]] || bad "I0 the INSTALLATION INCOMPLETE block was not found"
grep -qE 'echo "[^"]*nftban health fix"' <<<"$body" && bad "I1 bare 'nftban health fix' advised" || ok "I1 no bare 'nftban health fix'"
for t in services directories; do
    if grep -q "nftban health fix $t" <<<"$body" && grep -qE "^[[:space:]]+$t\)" "$L/cli/cmd_health_core.sh"; then
        ok "I2 'health fix $t' is advised and is a real target"
    else bad "I2 target $t"; fi
done

echo "=== C: health conflicts --fix names what it disables ==="
# box <has_conflicts> <ghost> <active names>: the real verdict box.
box() {
    env -i PATH=/usr/bin:/bin NFTBAN_LIB_DIR="$L" FX_A="$3" bash -c '
        eval "$(awk "/^_nftban_health_conflicts_verdict_box\\(\\)/{p=1} p{print} p&&/^}/{exit}" "$1")"
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        _HC_HAS_CONFLICTS="$2" _HC_GHOST_FOUND="$3" _HC_TABLES_READABLE=true _HC_DOCKER_COUNT=0 _HC_NETAVARK_COUNT=0
        _HC_ACTIVE_NAMES="$FX_A"
        _nftban_health_conflicts_verdict_box' _ "$L/cli/cmd_health_analysis.sh" "$1" "$2" 2>&1
}
out=$(box true false "fail2ban, firewalld")
has "$out" "Run: nftban health conflicts --fix" && has "$out" "Active: fail2ban, firewalld " && has "$out" "NFTBan never changes another firewall." \
    && ok "C1 the box names what is running and what --fix is for" || bad "C1: $out"
out=$(box true false "CSF")
has "$out" "Active: CSF " && has "$out" "resolve the conflict manually" && ! has "$out" "--fix" && ok "C2 CSF alone: named, --fix is not offered" || bad "C2: $out"
out=$(box true false "")
has "$out" "resolve the conflict manually" && ! has "$out" "Active:" && ! has "$out" "--fix" \
    && ok "C3 enabled but stopped: to be resolved by hand" || bad "C3: $out"
out=$(box false true "")
has "$out" "Unattributed foreign nft tables found." && ! has "$out" "DISABLES" && ok "C4 only foreign tables: no firewall is named" || bad "C4: $out"
out=$(box false false "")
has "$out" "NO CONFLICTS DETECTED" && ! has "$out" "--fix" && ok "C5 clean host unchanged" || bad "C5: $out"
w=$(box true true "fail2ban, firewalld, ufw, CSF, iptables" | awk '/│/{print length($0)}' | sort -u | wc -l)
[[ "$w" -eq 1 ]] && ok "C6 every box line has the same width" || bad "C6 box widths differ: $w"
# The scan that fills the names: systemctl stub with fail2ban and firewalld running.
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in fail2ban|firewalld) [ "$1" = is-active ] && exit 0 ;; esac; done\nexit 1\n' > "$SB/systemctl"
chmod 0755 "$SB/systemctl"
out=$(env -i PATH="$SB:/usr/bin:/bin" bash -c '
    eval "$(awk "/^_nftban_health_conflicts_scan\\(\\)/{p=1} p{print} p&&/^}/{exit}" "$1")"
    nft() { return 1; }; ufw() { return 1; }; _nftban_csf_activity() { echo inactive; }; nftban_has_non_whitespace() { [[ "$1" == *[![:space:]]* ]]; }
    _nftban_health_conflicts_scan >/dev/null 2>&1; echo "$_HC_ACTIVE_NAMES"' _ "$L/cli/cmd_health_analysis.sh" 2>&1)
[[ "$out" == "fail2ban, firewalld" ]] && ok "C7 the scan records the running firewalls" || bad "C7 names: '$out'"
usage=$(awk '/^nftban_health_cmd_conflicts\(\)/{p=1} p{print} p&&/return 0/{exit}' "$L/cli/cmd_health_analysis.sh")
has "$usage" "NFTBan never stops, disables or changes another firewall" && has "$usage" "fail2ban and disable it" && ! has "$usage" 'Remove detected conflicts"' \
    && ok "C8 'health conflicts --help' names what --fix disables" || bad "C8 usage"
help=$(awk '/^    conflicts \[--fix\]/{p=1} p{print; if (++n==3) exit}' "$L/cli/cmd_health.sh")
has "$help" "disables" && has "$help" "fail2ban" && ok "C9 'health --help' names what --fix disables" || bad "C9 help: $help"

n=$(grep -c 'Please resolve the conflict manually (NFTBan never changes another firewall)' "$L/cron/maintenance.sh")
[[ "$n" -eq 2 ]] && ! grep -q 'conflicts --fix' "$L/cron/maintenance.sh" && ok "C10 the drift alert (log and mail) sends the reader to the manual way" || bad "C10 $n lines"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
