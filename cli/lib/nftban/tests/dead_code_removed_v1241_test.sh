#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 R5/R8: verified dead code stays removed, live paths unchanged
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="dead-code-removed-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="dead_code_removed_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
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
# meta:description="RAT-V1241-VERIFIED-DEAD-CODE (RAT-001, RAT-002, RAT-005, RAT-017, RAT-048). Each removed item had zero callers at dbdaf0d3 (caller graph in the commit). Asserts the removed names are not defined anywhere under cli/ (a re-added copy fails), the nftban-core fallback arm lists only the 4 tokens without a cli/cmd_<token>.sh module, every token dropped from that arm still has a module that defines its entrypoint (so dispatch is unchanged), verify/explain still route to emulate, health services/modules/permissions still return their REMOVED message, and the stale packaging/systemd copy of nftban-firewall-init.service is gone while the packaged install/systemd unit keeps its v1.235 guards. Run against the v1.240 tree the removal checks FAIL (negative control). Static, hermetic."
# meta:inventory.files="cli/sbin/nftban,cli/lib/nftban/cli/cmd_emulate.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/cli/cmd_health_components.sh,cli/lib/nftban/lib/nftban_service_control.sh,cli/lib/nftban/lib/service_control.sh,install/systemd/nftban-firewall-init.service"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
ROUTER="$ROOT/cli/sbin/nftban"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

echo "[1] removed functions are not defined anywhere under cli/"
defs=$(grep -rnE '^[[:space:]]*(nftban_cmd_simulate|nftban_cmd_explain|nftban_health_cmd_(services|modules|permissions)|nftban_systemd_(is_active|is_enabled|status|start|stop|restart)|nftban_check_enabled|nftban_service_auto_start|nftban_service_stop)[[:space:]]*\(\)' "$ROOT/cli" 2>/dev/null)
if [[ -z "$defs" ]]; then ok "none of the 14 removed names is defined"; else bad "still defined:"; printf '        %s\n' "$defs"; fi
# positive control: the predicate does see a live neighbour in the same files
grep -qE '^nftban_systemd_exists\(\)' "$LIB_DIR/lib/nftban_service_control.sh" \
    && grep -qE '^nftban_service_start\(\)' "$LIB_DIR/lib/service_control.sh" \
    && grep -qE '^nftban_health_cmd_binaries\(\)' "$LIB_DIR/cli/cmd_health_components.sh" \
    && ok "live neighbours still defined (systemd_exists, service_start, health_cmd_binaries)" \
    || bad "a live neighbour function was removed"

echo "[2] RAT-001: nftban-core fallback arm"
arm=$(awk '/List of known nftban-core commands|Tokens served by nftban-core only/{f=1} f && /^[[:space:]]*[a-z|-]+\)[[:space:]]*$/{gsub(/[[:space:])]/,""); print; exit}' "$ROUTER")
[[ "$arm" == "init|ports|analytics|profile-sync" ]] && ok "arm lists only init|ports|analytics|profile-sync" || bad "arm is '$arm'"
for t in sync check feeds trust country geoip suricata; do
    m="$LIB_DIR/cli/cmd_${t}.sh"
    if [[ -f "$m" ]] && grep -qE "^nftban_cmd_${t}\(\)" "$m"; then ok "$t: module defines nftban_cmd_${t} (loader takes it first)"; else bad "$t lost its module entrypoint: dropping it from the arm changed dispatch"; fi
done
for t in init ports analytics profile-sync; do
    [[ ! -f "$LIB_DIR/cli/cmd_${t//-/_}.sh" ]] && ok "$t: no module, still forwarded to nftban-core" || bad "$t now has a module"
done

echo "[3] RAT-002: verify/explain still route to emulate"
grep -qE '^[[:space:]]*verify\|explain\)' "$ROUTER" && grep -q '_nftban_dispatch_module emulate' "$ROUTER" \
    && ok "dispatcher maps verify|explain to emulate" || bad "verify|explain routing changed"
grep -qE '^nftban_cmd_emulate\(\)' "$LIB_DIR/cli/cmd_emulate.sh" && ok "nftban_cmd_emulate defined" || bad "nftban_cmd_emulate missing"

echo "[4] RAT-005: health services/modules/permissions still answer REMOVED"
for s in services modules permissions; do
    grep -q "REMOVED: 'nftban health $s' was removed in v1.39.0" "$LIB_DIR/cli/cmd_health.sh" && ok "health $s -> REMOVED message" || bad "health $s message changed"
done

echo "[5] RAT-017: one firewall-init unit, the packaged one"
[[ ! -e "$ROOT/packaging/systemd/nftban-firewall-init.service" ]] && ok "stale packaging/systemd copy removed" || bad "stale packaging/systemd/nftban-firewall-init.service still present"
u="$ROOT/install/systemd/nftban-firewall-init.service"
grep -q '^ConditionKernelCommandLine=!nftban=disabled' "$u" && grep -q '^OnFailure=' "$u" && grep -q 'authority-check' "$u" \
    && ok "install/systemd unit keeps the v1.235 guards" || bad "install/systemd unit lost a guard"
grep -qxF 'nftban-firewall-init.service' "$ROOT/install/packaging/systemd/nftban-systemd-install.list" \
    && ok "packaged list still ships nftban-firewall-init.service" || bad "unit missing from the install list"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
