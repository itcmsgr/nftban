#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: the printed advice names a real, scoped command (UX-13, UX-13b, UX-13d)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="operator_advice_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="Recovered from lanes v1241-ux13b-health-advice (e166b41d1), v1241-ux13-advice-truth (c611309ac) and v1241-ux13d-cli-advice. Source checks on printed advice, each paired with a check that the advised command exists in its dispatcher: a stale nftband PID file advises health fix services, never the bare command (= all, which disables other firewalls); hung processes advise kill; the update notice names nftban update and no remote script; GeoBan names geoban ban; missing timers name the package, not install.sh, which no package ships. Read-only, no traffic, no firewall change."
# meta:input="health checks, health render, cmd_version.sh, cmd_status.sh, cmd_geoban.sh, cmd_health_core.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_services.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh,cli/lib/nftban/core/nftban_health_render.sh,cli/lib/nftban/cli/cmd_version.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/cli/cmd_geoban.sh,cli/lib/nftban/cli/cmd_health_core.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_LIB"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="operator_advice_truth_v1241_test"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${NFTBAN_TEST_SUBJECT_LIB:-$(cd "$HERE/.." && pwd)}"
SVC="$LIB/core/nftban_health_checks_services.sh"; INT="$LIB/core/nftban_health_checks_integrations.sh"
RND="$LIB/core/nftban_health_render.sh"; CORE="$LIB/cli/cmd_health_core.sh"; FIX="$LIB/core/nftban_health_fixes.sh"
VER="$LIB/cli/cmd_version.sh"; STA="$LIB/cli/cmd_status.sh"; GEO="$LIB/cli/cmd_geoban.sh"
for f in "$SVC" "$INT" "$RND" "$CORE" "$FIX" "$VER" "$STA" "$GEO"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
count() { local n; n=$(grep -cF -- "$1" "$2" 2>/dev/null) || true; echo "${n:-0}"; }  # fixed string, file
is() { if [[ "$2" -eq "$3" ]]; then ok "$1"; else no "$1 (count $2, want $3)"; fi; }

echo "PID file, hung processes, quick command (UX-13b)"
is "A1 no bare health fix for the PID file" "$(count 'FIX: nftban health fix")' "$SVC")" 0
is "A2 both PID-file cases advise health fix services" "$(count 'FIX (as root): nftban health fix services (rewrites the PID file' "$SVC")" 2
arm=$(grep -A2 -E '^[[:space:]]+services\)' "$CORE")
body=$(awk '/^nftban_health_fix_services\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$FIX")
if [[ "$arm" == *nftban_health_fix_services* && "$body" == *_nftban_health_fix_stale_pid_file* ]]; then
    ok "A3 health fix services exists and rewrites the PID file"
else no "A3 health fix services does not reach the PID rewrite"; fi
is "A4 hung processes do not advise health fix" "$(count 'nftban health fix  OR  kill' "$SVC")" 0
is "A5 no bare health fix quick command" "$(count 'nftban health fix        Auto-fix' "$RND")" 0

echo "Update notice (UX-13d)"
is "V1 no remote script piped to a shell" "$(grep -cE 'get\.nftban\.com|curl[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba)?sh' "$VER")" 0
is "V2 names nftban update" "$(count 'nftban update   (from a root shell)' "$VER")" 1

echo "GeoBan (UX-13)"
is "G1 no geoban add" "$(count 'nftban geoban add' "$STA")" 0
is "G2 names geoban ban <CC>" "$(count 'nftban geoban ban <CC>' "$STA")" 1
if grep -qE '^[[:space:]]+ban\|' "$GEO" && ! grep -qE '^[[:space:]]+([a-z]+\|)*add[|)]' "$GEO"; then ok "G3 geoban accepts ban and not add"; else no "G3 geoban dispatcher"; fi

echo "Missing timers (UX-13b, UX-13c)"
is "S1 no install.sh advice for timers" "$(( $(grep -cE 'FIX:.*install\.sh' "$SVC") + $(grep -cE 'FIX:.*install\.sh' "$INT") ))" 0
is "S2 names the package" "$(( $(count 'FIX: reinstall the nftban package from a root shell' "$SVC") + $(count 'FIX: reinstall the nftban package from a root shell' "$INT") ))" 3

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
