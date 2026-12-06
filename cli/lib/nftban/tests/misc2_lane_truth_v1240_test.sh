#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 lane misc2: repair callers, GeoBan health data access, metrics/Zabbix truth
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="misc2_lane_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 lane misc2. A BUG-HEALTH-AUTOHEAL-CALLERS-REPAIR-NOTHING: the REAL setup wizard (--auto, fake nftban on PATH records the calls) runs 'health fix directories' and, when 'health check' exits non-zero, 'health diagnostics --auto-heal', and reports exit codes instead of 'All directories created' / 'Auto-fix complete!'; no product shell passes --auto-heal to 'health check'; menu, enable, update and autoheal name what they ran (autoheal no longer matches 'Overall Status:'). G BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES: the REAL shell diagnostics geoban check reads geoban.d/50-ban-<CC>.conf (an empty file names CC + IPv4; a valid one is OK); FHS spec + generated packaging lists declare /etc/nftban/geoban.d root:nftban 0750; perms_enforce_etc_files and the country-file writer give files root:nftban 0640. M #1637 remainder: the REAL nftban_validate_metrics_endpoint no longer counts a fresh watchdog.prom as metrics export; metrics-registry.json has no watchdog names without a producer and marks the watchdog.prom names as a local file; Zabbix secondary keys and extra targets are not presented as sent. Temp dirs only; fake nftban; no network, no firewall change."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,awk,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_setup.sh,cli/lib/nftban/cli/cmd_menu.sh,cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/helpers/autoheal.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/core/nftban_geoban.sh,build/fhs-spec.yaml,cli/lib/nftban/lib/nftban_pipeline_validation.sh,cli/lib/nftban/data/metrics-registry.json,cli/lib/nftban/data/config-schema.json,commands.registry.yml,cli/lib/nftban/cli/cmd_zabbix.sh"
# meta:inventory.binaries="bash,jq,awk,grep"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="misc2_lane_truth_v1240_test"
# meta:ta.owner="core"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$TEST_DIR/.." && pwd)"
ROOT="$(cd "$LIB/../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export W LIB ROOT
code(){ grep -vE '^[[:space:]]*#' "$1"; }   # source lines without full-line comments

# ---------------------------------------------------------------------------- A: repair callers
echo "=== A: repair choices call the existing repair; diagnostics name what they checked ==="
mkdir -p "$W/bin"
cat > "$W/bin/nftban" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$W/calls"
case "$*" in
  "health check"*) exit "${FAKE_HC_RC:-0}" ;;
esac
exit 0
EOF
chmod 755 "$W/bin/nftban"

setup_run(){ # setup_run <health-check-rc>
    : > "$W/calls"
    FAKE_HC_RC="$1" PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" \
        bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_setup.sh" >/dev/null 2>&1; set +e; nftban_cmd_setup --auto </dev/null; echo "RC=$?"' 2>&1
}
out=$(setup_run 2)
if grep -qx 'health fix directories' "$W/calls"; then
    ok "setup step 2 runs 'nftban health fix directories' (was: read-only 'health check --auto-heal')"
else no "setup step 2 repair" "$(tr '\n' ';' < "$W/calls")"; fi
if grep -qx 'health diagnostics --auto-heal' "$W/calls"; then
    ok "setup choice A (health check exit 2) runs 'nftban health diagnostics --auto-heal'"
else no "setup choice A repair" "$(tr '\n' ';' < "$W/calls")"; fi
if grep -q -- 'health check --auto-heal' "$W/calls"; then
    no "setup still calls 'health check --auto-heal'"
else ok "setup never calls 'health check --auto-heal'"; fi
if [[ "$out" == *"health check: exit 2"* && "$out" != *"All directories created"* && "$out" != *"Auto-fix complete"* && "$out" != *"SSH port protected: Yes"* ]]; then
    ok "setup reports the health check exit code, no unconditional success lines"
else no "setup wording" "$(grep -nE 'exit 2|All directories|Auto-fix complete|SSH port protected' <<<"$out")"; fi
setup_run 0 >/dev/null
if grep -qx 'health diagnostics --auto-heal' "$W/calls"; then
    no "setup repairs although 'health check' exited 0"
else ok "setup does not offer the repair when 'health check' exits 0"; fi

bad=$(grep -rnE 'health check[^#]*--auto-heal' "$LIB" --include='*.sh' | grep -v '/tests/' | grep -vE ':[[:space:]]*#' || true)
[[ -z "$bad" ]] && ok "no product shell passes --auto-heal to the read-only 'health check'" || no "inert --auto-heal callers" "$bad"
menu_src=$(code "$LIB/cli/cmd_menu.sh")
[[ "$menu_src" == *'health_fix) require_root && run_cmd "Health Auto-Heal" nftban health diagnostics --auto-heal'* ]] \
    && ok "menu Auto-heal item runs 'health diagnostics --auto-heal'" || no "menu Auto-heal item"
en=$(awk '/^nftban_enable_all\(\)/{f=1} f&&/^}/{exit} f' "$LIB/lib/service_control.sh")
[[ "$en" == *'nftban health fix directories'* && "$en" != *'echo "  ✅ Permissions fixed"'* ]] \
    && ok "enable [1/10] runs 'health fix directories' and reports exit codes" || no "enable [1/10]"
ah_src=$(code "$LIB/helpers/autoheal.sh")
[[ "$ah_src" == *'Overall Status'* ]] \
    && no "autoheal still parses 'Overall Status:' (never printed by health check)" \
    || ok "autoheal verdict comes from the health check exit code"
grep -q 'AH_HEALTH_RC=\$?' "$LIB/helpers/autoheal.sh" && grep -q 'Health: degraded (nftban health check: exit 1)' "$LIB/helpers/autoheal.sh" \
    && ok "autoheal final line names the health check exit" || no "autoheal final line"
up=$(code "$LIB/cli/cmd_update.sh")
[[ "$up" == *'nftban health check --cache-status'* && "$up" != *'Health check passed'* ]] \
    && ok "update phase 4 / VF3 name the read-only check and its exit" || no "update health wording"

# ---------------------------------------------------------------------------- G: GeoBan country data
echo "=== G: GeoBan health reads the country files; FHS gives the health account read access ==="
geo_diag(){ # geo_diag -> prints "<rc>|<issues>"
    NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" bash -c '
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_NOT_INSTALLED=4
        declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
        NFTBAN_HEALTH_WARNINGS=(); NFTBAN_HEALTH_ERRORS=()
        source "$NFTBAN_LIB_DIR/core/nftban_health_checks_modules.sh" >/dev/null 2>&1
        set +e; nftban_health_check_geoban >/dev/null 2>&1; rc=$?
        echo "$rc|${NFTBAN_HEALTH_ISSUES[geoban]:-}"' 2>&1
}
mkdir -p "$W/etc/geoban.d" "$W/data"
printf '# NFTBan GeoBan - Country: CN\n#\n' > "$W/etc/geoban.d/50-ban-CN.conf"
r=$(geo_diag)
[[ "${r%%|*}" == 1 && "$r" == *"CN IPv4"* ]] && ok "diagnostics: an empty selected country file is a warning naming CN IPv4 (was: not seen)" || no "diagnostics empty country file" "$r"
printf '# NFTBan GeoBan - Country: CN\n192.0.2.0/24\n198.51.100.0/24\n' > "$W/etc/geoban.d/50-ban-CN.conf"
r=$(geo_diag)
[[ "${r%%|*}" == 0 && "${r#*|}" == "" ]] && ok "diagnostics: a valid country file is OK, no GeoIP-database coupling" || no "diagnostics valid country file" "$r"

spec=$(awk '/- path: \/etc\/nftban\/geoban.d$/{f=1} f{print} f&&/created_by:/{exit}' "$ROOT/build/fhs-spec.yaml")
[[ "$spec" == *'mode: "0750"'* && "$spec" == *'owner: root'* && "$spec" == *'group: nftban'* ]] \
    && ok "fhs-spec declares /etc/nftban/geoban.d root:nftban 0750" || no "fhs-spec geoban.d" "$spec"
grep -qx '/etc/nftban/geoban.d|0750|root|nftban' "$ROOT/install/packaging/deb/nftban-dir-attrs.list" \
    && grep -qx '/etc/nftban/geoban.d' "$ROOT/install/packaging/deb/nftban.dirs" \
    && grep -q '%dir %attr(0750,root,nftban) /etc/nftban/geoban.d$' "$ROOT/install/packaging/rpm/nftban-files.inc" \
    && ok "generated DEB/RPM directory lists carry geoban.d root:nftban 0750" || no "generated packaging lists"
grep -qE '^[[:space:]]*for subdir in .*\bgeoban\.d\b' "$LIB/core/nftban_permissions.sh" \
    && ok "perms_enforce_etc_files gives geoban.d files root:nftban 0640" || no "permissions loop geoban.d"
fb=$(awk '/^nftban_geoban_fetch_bash\(\)/{f=1} f&&/^}/{exit} f' "$LIB/core/nftban_geoban.sh")
[[ "$fb" == *'chown root:nftban "$output_file"'* && "$fb" == *'chmod 0640 "$output_file"'* ]] \
    && ok "country-file writer sets root:nftban 0640" || no "country-file writer mode"

# ---------------------------------------------------------------------------- M: metrics / Zabbix truth
echo "=== M: watchdog.prom and stored Zabbix targets are not presented as exported ==="
: > "$W/watchdog.prom"
r=$(NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_METRICS_PROM_FILE="$W/absent.prom" \
    NFTBAN_METRICS_WATCHDOG_FILE="$W/watchdog.prom" bash -c '
    source "$NFTBAN_LIB_DIR/lib/nftban_pipeline_validation.sh" >/dev/null 2>&1
    set +e; nftban_validate_metrics_endpoint true; echo "RC=$?"' 2>&1)
[[ "$r" == *"RC=1"* && "$r" != *"Watchdog metrics: OK"* ]] \
    && ok "a fresh watchdog.prom is not metrics-export evidence (was: '[A] Watchdog metrics: OK')" || no "pipeline [A] watchdog fallback" "$r"

reg="$LIB/data/metrics-registry.json"
gone=$(jq -r '.metrics // . | keys[]?' "$reg" 2>/dev/null | grep -xE 'nftban_watchdog_(info|pressure_score|mem_score|io_score|net_score|actions_taken|mode_changes|last_action|mode_transitions_total|status)' || true)
gone+=$(grep -oE '"nftban_watchdog_(info|pressure_score|mem_score|io_score|net_score|actions_taken|mode_changes|last_action|mode_transitions_total|status)"' "$reg" || true)
[[ -z "$gone" ]] && ok "registry lists no watchdog name without a producer" || no "registry unproduced watchdog names" "$gone"
wrong=$(grep -B4 '"source": "shell_prometheus"' "$reg" | grep -oE '"nftban_watchdog_[a-z_]+": \{' || true)
[[ -z "$wrong" && "$(jq -r '.sources.shell_watchdog_file.output' "$reg")" == "/var/lib/nftban/metrics/watchdog.prom" ]] \
    && ok "watchdog.prom names have source shell_watchdog_file (local file, not collected)" || no "registry watchdog source" "$wrong"
zw=$(jq -r '.zabbix_mapping.mappings | keys[]' "$reg" | grep -E '^nftban_watchdog_' | grep -vx 'nftban_watchdog_up' || true)
[[ -z "$zw" ]] && ok "zabbix_mapping lists no watchdog value that no sender produces" || no "zabbix_mapping watchdog" "$zw"

schema="$LIB/data/config-schema.json"
sec=$(jq -r '.properties // . | to_entries[] | select(.key|test("^NFTBAN_ZABBIX_SECONDARY_")) | .value.description' "$schema" 2>/dev/null || true)
[[ -n "$sec" ]] && ! grep -qv 'NOT applied' <<<"$sec" \
    && ok "schema: Zabbix secondary keys say NOT applied (no reader)" || no "schema secondary keys" "$sec"
zb=$(awk '/^zabbix:/{f=1;print;next} f && /^[a-z]/{f=0} f' "$ROOT/commands.registry.yml")
[[ "$zb" != *"multi-target support"* ]] && ! grep -q 'Manage multiple Zabbix targets' "$LIB/cli/cmd_zabbix.sh" \
    && ok "registry and zabbix help no longer claim multi-target sending" || no "multi-target claim"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
