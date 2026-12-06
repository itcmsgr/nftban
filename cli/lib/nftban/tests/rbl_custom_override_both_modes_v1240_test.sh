#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 RBL custom.conf overrides apply in BOTH projection modes
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rbl_custom_override_both_modes_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 lane rbl3. conf.d/rbl/custom.conf (disablerbl:/enablerbl:) had a reader only in the LEGACY loader (nftban_rbl_load_providers); in the default REGISTRY projection a disabled zone was still queried and an enabled zone was never queried. Proves, for REGISTRY and LEGACY, that the effective set and the zones the sequential and the parallel check actually query: never contain a disabled zone (also when disabled by the configured name of a corrected zone, and when the same zone is also enabled), contain an enabled zone once, ignore an invalid entry (stderr); that nftban rbl list prints the mode, exactly the zones the check queries (same function) and every skipped zone with its reason (disabled in custom.conf / retired, excluded, conditional or informational in registry / invalid entry), and that in LEGACY mode a registry-retired zone is queried; and that with no custom.conf the REGISTRY set is the unchanged 4 voting zones. Also proves the removed zones (SORBS x2, WPBL) are absent from the shipped rbls.conf and registry.conf. In-memory unit test: the DNS lookup and the public-address check are stubbed; test IPs are reserved documentation addresses; no DNS traffic, no firewall change."
# meta:input="Repo nftban_rbl.sh + nftban_rbl_registry.sh + shipped rbls.conf/registry.conf; a temporary custom.conf"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sort,mktemp"
# meta:inventory.files="cli/lib/nftban/core/nftban_rbl_registry.sh,cli/lib/nftban/core/nftban_rbl.sh,etc/nftban/conf.d/rbl/rbls.conf,etc/nftban/conf.d/rbl/registry.conf"
# meta:inventory.binaries="bash,awk,grep,sort,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_RBL_PROVIDERS_FILE,NFTBAN_RBL_CUSTOM_FILE,NFTBAN_RBL_REGISTRY_FILE,RBL_PROJECTION_AUTHORITY"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rbl_custom_override_both_modes_v1240_test"
# meta:ta.owner="rbl"
# meta:ta.module="rbl-provider-registry"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# The harness shadows leaf functions (DNS lookup, public-address check) that the
# sourced module calls by name; shellcheck cannot see those calls.
# shellcheck disable=SC2329,SC2317
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [[ -f "$SCRIPT_DIR/../core/nftban_rbl_registry.sh" ]]; then
    LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
else
    LIB="$(cd "$SCRIPT_DIR/../../../.." && pwd)/cli/lib/nftban"
fi
REPO_ROOT="$(cd "$LIB/../../.." && pwd)"
RBLS="$REPO_ROOT/etc/nftban/conf.d/rbl/rbls.conf"
REG="$REPO_ROOT/etc/nftban/conf.d/rbl/registry.conf"
[[ -r "$LIB/core/nftban_rbl.sh" && -r "$RBLS" && -r "$REG" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }

W="$(mktemp -d)"
trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/etc" "$W/log" "$W/cache"

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); FAILED+=("$1"); }
eq(){ if [[ "$1" == "$2" ]]; then ok "$3"; else no "$3 (expected '$2', got '$1')"; fi; }

CUSTOM="$W/custom.conf"
# Reserved .test names for the added zones.
printf '%s\n' \
    '# test overrides' \
    'disablerbl:psbl.surriel.com' \
    'disablerbl:dnsbl-1.dronebl.org' \
    'enablerbl:rbl.example.test:https://example.test/info' \
    'enablerbl:bl.spamcop.net' \
    'disablerbl:both.example.test' \
    'enablerbl:both.example.test' \
    'enablerbl:bad_zone!' > "$CUSTOM"

# run <mode> <custom file> <script>  — sourced module, stubbed lookup, no host config
run(){
    env -u RBL_PROJECTION_AUTHORITY NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$W/log" \
        NFTBAN_CACHE_DIR="$W/cache" NFTBAN_RBL_CACHE_DIR="$W/cache/rbl" \
        NFTBAN_RBL_PROVIDERS_FILE="$RBLS" NFTBAN_RBL_REGISTRY_FILE="$REG" NFTBAN_RBL_CUSTOM_FILE="$2" \
        _MODE="$1" QLOG="$W/qlog" timeout 120 bash -c "
        [[ \"\$_MODE\" == LEGACY ]] && export RBL_PROJECTION_AUTHORITY=LEGACY
        source '$LIB/core/nftban_rbl.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        nftban_hostaddr_is_public(){ return 0; }
        nftban_rbl_dns_lookup(){ printf '%s\n' \"\$2\" >> \"\$QLOG\"; echo CLEAN; }
        $3" 2>"$W/stderr"
}
zones(){ cut -d: -f1 | sort; }
csv(){ paste -sd, -; }

for mode in REGISTRY LEGACY; do
    echo "[$mode] effective set and the zones the check queries"
    src=$(run "$mode" "$CUSTOM" 'nftban_rbl_projection_source 2>/dev/null')
    eq "$src" "$mode" "${mode:0:1}0 projection source is $mode"
    eff=$(run "$mode" "$CUSTOM" 'nftban_rbl_effective_providers')
    err=$(cat "$W/stderr")
    effz=$(zones <<<"$eff")
    for z in psbl.surriel.com dnsbl.dronebl.org dnsbl-1.dronebl.org both.example.test; do
        ! grep -qx "$z" <<<"$effz" && ok "${mode:0:1}1 disabled zone $z not in the effective set" || no "${mode:0:1}1 disabled zone $z in the effective set"
    done
    eq "$(grep -cx 'rbl.example.test' <<<"$effz")" "1" "${mode:0:1}2 enabled zone rbl.example.test in the effective set once"
    eq "$(grep -cx 'bl.spamcop.net' <<<"$effz")" "1" "${mode:0:1}3 a zone both shipped and enabled is queried once"
    grep -qx 'rbl.example.test:https://example.test/info' <<<"$eff" && ok "${mode:0:1}4 enabled entry keeps its info URL" || no "${mode:0:1}4 enabled entry URL ($(grep rbl.example.test <<<"$eff"))"
    [[ "$err" == *'invalid enablerbl entry "bad_zone!"'* ]] && ok "${mode:0:1}5 invalid entry ignored with a stderr report" || no "${mode:0:1}5 invalid entry (stderr: $err)"
    ! grep -q 'bad_zone' <<<"$eff" && ok "${mode:0:1}6 invalid entry not queried" || no "${mode:0:1}6 invalid entry in the effective set"

    for path in sequential parallel; do
        : > "$W/qlog"
        if [[ $path == sequential ]]; then fn=nftban_rbl_check_ip; else fn=nftban_rbl_check_ip_parallel; fi
        run "$mode" "$CUSTOM" "$fn 203.0.113.10 text >/dev/null" >/dev/null
        q=$(sort "$W/qlog")
        eq "$(csv <<<"$q")" "$(csv <<<"$effz")" "${mode:0:1}7 $path check queries exactly the effective set"
        bad=0
        for z in psbl.surriel.com dnsbl.dronebl.org dnsbl-1.dronebl.org both.example.test; do
            grep -qx "$z" <<<"$q" && bad=$((bad+1))
        done
        eq "$bad" "0" "${mode:0:1}8 $path check queried no disabled zone"
    done
done

echo "[LIST] nftban rbl list prints the final queried list, the mode and every skip reason"
# list <mode> -> rbl list output, then '#EFF' and the effective set (the function the check reads)
list(){ run "$1" "$CUSTOM" "source '$LIB/cli/cmd_rbl.sh' >/dev/null 2>&1; set +e +u +o pipefail; trap - ERR
        nftban_cmd_rbl_list; echo '#EFF'; nftban_rbl_effective_providers 2>/dev/null"; }
queried(){ sed -n '1,/^#EFF/ s/^  [0-9][0-9]*\. \([^ ]*\)$/\1/p' <<<"$1" | sort | csv; }
effof(){ sed -n '/^#EFF/,$p' <<<"$1" | sed '1d' | zones | csv; }
skip(){ grep -E "^  $(sed 's/\./\\./g' <<<"$2")[[:space:]]+" <<<"$1" | sed -E 's/^  [^ ]+ +//' || true; }
o=$(list REGISTRY)
grep -qx 'Mode: REGISTRY' <<<"$o" && ok "LR1 REGISTRY: list shows 'Mode: REGISTRY'" || no "LR1 mode line ($(grep -m1 '^Mode' <<<"$o" || true))"
eq "$(queried "$o")" "$(effof "$o")" "LR2 REGISTRY: queried list == nftban_rbl_effective_providers"
eq "$(queried "$o")" "bl.spamcop.net,dnsbl-1.uceprotect.net,rbl.example.test" "LR3 REGISTRY: queried = voting minus disabled plus enabled"
eq "$(skip "$o" psbl.surriel.com)" "disabled in custom.conf" "LR4 REGISTRY: psbl.surriel.com skipped: disabled in custom.conf"
eq "$(skip "$o" dnsbl.dronebl.org)" "disabled in custom.conf (as dnsbl-1.dronebl.org)" "LR5 REGISTRY: corrected zone disabled by its configured name"
eq "$(skip "$o" drone.abuse.ch)" "retired in registry" "LR6 REGISTRY: drone.abuse.ch skipped: retired in registry"
eq "$(skip "$o" zen.spamhaus.org)" "conditional in registry (off by default)" "LR7 REGISTRY: zen skipped: conditional in registry"
eq "$(skip "$o" both.example.test)" "disabled in custom.conf" "LR8 REGISTRY: zone both enabled and disabled: disabled in custom.conf"
grep -q 'invalid entry: enablerbl entry "bad_zone!"' <<<"$o" && ok "LR9 REGISTRY: invalid custom.conf entry listed as invalid" || no "LR9 invalid entry not listed"
grep -q '^Total: 3 RBL providers queried' <<<"$o" && ok "LR10 REGISTRY: total = 3 queried" || no "LR10 total ($(grep -m1 '^Total' <<<"$o" || true))"
o=$(list LEGACY)
grep -qx 'Mode: LEGACY (RBL_PROJECTION_AUTHORITY=LEGACY)' <<<"$o" && ok "LL1 LEGACY: list shows the LEGACY mode and why" || no "LL1 mode line ($(grep -m1 '^Mode' <<<"$o" || true))"
eq "$(queried "$o")" "$(effof "$o")" "LL2 LEGACY: queried list == nftban_rbl_effective_providers"
eq "$(queried "$o" | tr ',' '\n' | grep -c .)" "19" "LL3 LEGACY: 19 queried (20 rbls.conf - 2 disabled + 1 enabled)"
eq "$(skip "$o" psbl.surriel.com)" "disabled in custom.conf" "LL4 LEGACY: psbl.surriel.com skipped: disabled in custom.conf"
eq "$(skip "$o" dnsbl-1.dronebl.org)" "disabled in custom.conf" "LL5 LEGACY: dnsbl-1.dronebl.org skipped: disabled in custom.conf"
grep -qx '  [0-9]*\. drone.abuse.ch' <<<"$o" && ok "LL6 LEGACY: a registry-retired zone IS queried (the fallback reads rbls.conf)" || no "LL6 drone.abuse.ch not in the LEGACY queried list"

echo "[N] no custom.conf: the REGISTRY set is unchanged"
eff=$(run REGISTRY "$W/absent.conf" 'nftban_rbl_effective_providers' | zones | csv)
eq "$eff" "bl.spamcop.net,dnsbl-1.uceprotect.net,dnsbl.dronebl.org,psbl.surriel.com" "N1 REGISTRY without custom.conf = the 4 voting zones"
n=$(run LEGACY "$W/absent.conf" 'nftban_rbl_effective_providers' | grep -c .)
eq "$n" "20" "N2 LEGACY without custom.conf = the 20 rbls.conf zones"

echo "[S] operator-shut zones removed from the shipped lists"
for z in dnsbl.sorbs.net dul.dnsbl.sorbs.net db.wpbl.info; do
    ! grep -q "^${z}:" "$RBLS" && ok "S1 $z not in rbls.conf" || no "S1 $z still in rbls.conf"
    ! grep -qE "^zone[[:space:]]*=[[:space:]]*${z}\$" "$REG" && ok "S2 $z has no registry.conf record" || no "S2 $z still in registry.conf"
done

echo
echo "=== RESULTS: $PASS passed, $FAIL failed ==="
if [[ $FAIL -gt 0 ]]; then printf 'FAILED: %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
