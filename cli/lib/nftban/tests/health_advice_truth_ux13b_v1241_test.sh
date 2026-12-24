#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 UX-13b: the health-check advice names a real, scoped command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_advice_truth_ux13b_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="UX-13 recovery-advice inventory, P3-P6. Source checks on the health-check advice strings, each paired with a check that the advised command exists in its dispatcher. P3: a stale or dead nftband PID file advises 'nftban health fix services' (the target that rewrites the PID file), not bare 'nftban health fix' (= all: also disables other firewalls). P4: hung processes advise kill, not 'nftban health fix' (no fix target kills hung processes). P5: no 'nftban suricata iface list' (suricata has only status and help). P6: no 'sudo ./install.sh systemd' (install.sh is not shipped in the package). P7 and P8 (nftban_health_render.sh) are not covered here. Read-only, no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_health_checks_services.sh, cli/lib/nftban/core/nftban_health_checks_integrations.sh, cli/lib/nftban/cli/cmd_health_core.sh, cli/lib/nftban/cli/cmd_suricata.sh, cli/sbin/nftban (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_services.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/cli/cmd_suricata.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="ADVICE_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_advice_truth_ux13b_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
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
REPO="${ADVICE_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
SVC="$LIB/core/nftban_health_checks_services.sh"
INT="$LIB/core/nftban_health_checks_integrations.sh"
CORE="$LIB/cli/cmd_health_core.sh"
SUR="$LIB/cli/cmd_suricata.sh"
for f in "$SVC" "$INT" "$CORE" "$SUR"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }
# count <fixed string> <file>
count(){ local n; n=$(grep -cF -- "$1" "$2" 2>/dev/null) || true; echo "${n:-0}"; }

echo "=== P3: stale/dead PID file -> the targeted fix ==="
n=$(count 'daemon_issues+=("FIX: nftban health fix")' "$SVC")
[[ "$n" -eq 0 ]] && ok "P3 no bare 'nftban health fix' for the PID file" || no "P3 bare 'nftban health fix' still advised" "$n line(s)"
n=$(count 'daemon_issues+=("FIX (as root): nftban health fix services (rewrites the PID file' "$SVC")
[[ "$n" -eq 2 ]] && ok "P3 both PID-file cases advise 'nftban health fix services'" || no "P3 targeted advice" "count=$n, want 2"
grep -qE '^[[:space:]]+services\)' "$CORE" && grep -A2 -E '^[[:space:]]+services\)' "$CORE" | grep 'nftban_health_fix_services' >/dev/null \
    && ok "P3 'health fix services' dispatches to nftban_health_fix_services" || no "P3 'services' target missing in cmd_health_core.sh"
grep -q 'Fix stale PID file' "$LIB/core/nftban_health_fixes.sh" && ok "P3 nftban_health_fix_services rewrites the PID file" || no "P3 PID rewrite not in nftban_health_fix_services"

echo "=== P4: hung processes -> kill, not health fix ==="
n=$(count 'FIX: nftban health fix  OR  kill <PIDs>' "$SVC")
[[ "$n" -eq 0 ]] && ok "P4 'nftban health fix' no longer offered for hung processes" || no "P4 old hung-process advice present"
[[ $(count "FIX: kill <PIDs above> (TERM first; 'nftban health fix' does not handle hung processes)" "$SVC") -eq 1 ]] \
    && ok "P4 kill advice present" || no "P4 kill advice missing"

echo "=== P5: no nonexistent 'suricata iface' ==="
n=$(count 'nftban suricata iface list' "$SVC")
[[ "$n" -eq 0 ]] && ok "P5 no 'nftban suricata iface list' advice" || no "P5 'suricata iface list' advised" "$n line(s)"
grep -qE '^[[:space:]]+iface[)|]' "$SUR" && no "P5 precondition: suricata now has iface (re-check the advice)" || ok "P5 suricata dispatcher has no 'iface' (advice would fail)"
n=$(count 'ip -br link' "$SVC")
[[ "$n" -eq 2 ]] && ok "P5 both capture cases point to ip -br link" || no "P5 replacement advice" "count=$n, want 2"

echo "=== P6: no unshipped install.sh ==="
n=$(count 'FIX: sudo ./install.sh systemd' "$INT")
[[ "$n" -eq 0 ]] && ok "P6 no './install.sh systemd' advice" || no "P6 install.sh advice present"
[[ $(count 'FIX: reinstall the nftban package from a root shell (it ships nftban-unified-exporter.timer)' "$INT") -eq 2 ]] \
    && ok "P6 reinstall advice present" || no "P6 reinstall advice missing"
[[ -r "$REPO/install/systemd/nftban-unified-exporter.timer" ]] && ok "P6 the timer ships with the package sources" \
    || echo "  skip P6 timer source check (install/ not in subject)"

echo ""
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
