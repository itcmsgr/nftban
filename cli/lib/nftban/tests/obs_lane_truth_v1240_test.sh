#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 lane obs: Zabbix / connectors / metrics reporting truth (one section per defect)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="obs_lane_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="v1.240 lane obs. Z1 BUG-ZABBIX-CONFIG-SHOW-READS-WRONG-FILE: the REAL `zabbix config show` prints the effective value from conf.d/zabbix.conf.local. Z2 BUG-ZABBIX-TARGETS-REMOVE-NOT-IMPLEMENTED-RC0: `zabbix targets remove` deletes the stored keys, keeps the slots contiguous, and fails (rc 1) for an unknown name. Z3 BUG-ZABBIX-EXTRA-TARGETS-STORED-NEVER-SENT: `targets list/add` say additional targets are stored, not sent. Z4 BUG-ZABBIX-REGISTRY-TEMPLATE-MISMATCH: commands.registry.yml lists `discover` (the dispatched verb), `zabbix template` with no options prints the shipped 7.x template, 6.0 fails clearly. Z5 BUG-ZABBIX-TEMPLATE-ITEMS-FED-BY-NOTHING: the REAL export_zabbix (fake ncat captures the trapper packet) sends the keys the 7.x template declares for RSS, goroutines, nft rules and conntrack. C6 BUG-CONNECTOR-KAFKA-CHECKS-KAFKACAT-ONLY: export_connectors sends with kcat. C7 BUG-CONNECTOR-LIST-ENABLED-WITHOUT-EXPORT-SWITCH: `connector list` (text and --json) shows the NFTBAN_EXPORT_CONNECTORS state, central override last. C8 BUG-CONNECTOR-TEST-RUNS-AS-ROOT-NOT-EXPORTER: `connector test` of a file connector fails when the exporter account cannot write the path (runuser stub as root; mode 0555 dir as non-root). H9 BUG-HEALTH-CONNECTORS-CHECK-READS-UNUSED-KEYS: nftban_health_check_connectors and the status Connectors line read the switch and connectors/*.conf. M10 BUG-METRICS-STATUS-LAST-RUN-AND-JSON: Last run = exporter service exit time + result, not the timer trigger; status --json fails instead of printing text. M11 BUG-METRICS-STATUS-SHOWS-PROM-PATH-WHILE-OFF. M12 BUG-METRICS-PROM-TEXTFILE-CLAIMS-OPENMETRICS-COMPLIANCE. M13 BUG-METRICS-USER-FACING-REFS-WITHOUT-PRODUCER (Grafana pressure panels, validators). M14 BUG-METRICS-REGISTRY-SINGLE-SOURCE-DRIFTED (claim + source paths). P17 BUG-COMMUNITY-V3-PAYLOAD-HEREDOC-UNESCAPED-JSON: a backslash in a value still gives valid JSON. Sandbox only; stubs for systemctl/ncat/kcat/runuser/id; no network, no firewall change; .invalid host names only."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,awk,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_zabbix.sh,cli/lib/nftban/cli/cmd_connector.sh,cli/lib/nftban/cli/cmd_metrics.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh,cli/lib/nftban/exporters/nftban_unified_exporter_export.sh,cli/lib/nftban/lib/nftban_pro.sh,commands.registry.yml,share/templates/zabbix/nftban_template_7x.yaml,share/dashboards/grafana/nftban-overview.json,cli/lib/nftban/data/metrics-registry.json"
# meta:inventory.binaries="bash,jq,awk,grep"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR,NFTBAN_SHARE_DIR,NFTBAN_RUN_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="obs_lane_truth_v1240_test"
# meta:ta.owner="core"
# meta:ta.module="reporting"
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

W=$(mktemp -d); trap 'chmod 755 "$W/ro" 2>/dev/null; rm -rf "$W"' EXIT
export W LIB ROOT
fresh(){ rm -rf "${W:?}/etc";mkdir -p "$W/etc/conf.d" "$W/etc/connectors"; }
mkdir -p "$W/bin" "$W/run" "$W/log"

# ---------------------------------------------------------------------------- Zabbix
zbx(){ # run one zabbix CLI function against the sandbox config
    NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_SHARE_DIR="$ROOT/share" \
    bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_zabbix.sh" >/dev/null 2>&1; set +e; "$@"; echo "RC=$?"' _ "$@" 2>&1
}

echo "=== Z1: zabbix config show ==="
fresh
printf 'NFTBAN_ZABBIX_SERVER="zbx-base.example.invalid"\n' > "$W/etc/conf.d/zabbix.conf"
printf 'NFTBAN_ZABBIX_SERVER="zbx-local.example.invalid"\n' > "$W/etc/conf.d/zabbix.conf.local"
out=$(zbx _cmd_zabbix_config show)
[[ "$out" == *'NFTBAN_ZABBIX_SERVER="zbx-local.example.invalid"'* && "$out" != *"No Zabbix configuration found"* ]] \
    && ok "effective value from zabbix.conf.local shown (was: always 'No Zabbix configuration found')" || no "config show" "$out"

echo "=== Z2/Z3: zabbix targets ==="
fresh
{ for n in 1:alpha 2:bravo 3:charlie; do i=${n%%:*}; t=${n#*:}
    printf 'NFTBAN_ZABBIX_TARGET_%s_NAME="%s"\nNFTBAN_ZABBIX_TARGET_%s_SERVER="%s.example.invalid"\nNFTBAN_ZABBIX_TARGET_%s_PORT="10051"\nNFTBAN_ZABBIX_TARGET_%s_ENABLED="true"\nNFTBAN_ZABBIX_TARGET_%s_FILTER="all"\n' \
        "$i" "$t" "$i" "$t" "$i" "$i" "$i"; done; } > "$W/etc/conf.d/zabbix.conf.local"
out=$(zbx _cmd_zabbix_targets list)
[[ "$out" == *"stored-on"* && "$out" == *"NOT sent"* ]] && ok "list marks additional targets stored-on and NOT sent (was: 'enabled')" || no "targets list" "$out"
out=$(zbx _cmd_zabbix_targets remove bravo)
f="$W/etc/conf.d/zabbix.conf.local"
if [[ "$out" == *"RC=0"* && "$out" == *"Removed target: bravo"* ]] \
   && grep -q '^NFTBAN_ZABBIX_TARGET_1_NAME="alpha"' "$f" && grep -q '^NFTBAN_ZABBIX_TARGET_2_NAME="charlie"' "$f" \
   && grep -q '^NFTBAN_ZABBIX_TARGET_2_SERVER="charlie.example.invalid"' "$f" && ! grep -q '^NFTBAN_ZABBIX_TARGET_3_' "$f" \
   && ! grep -q 'bravo' "$f"; then
    ok "remove deletes the target and moves the later one down (was: 'not yet implemented', rc 0)"
else no "targets remove" "$out | $(tr '\n' ' ' < "$f")"; fi
out=$(zbx _cmd_zabbix_targets remove nosuch)
[[ "$out" == *"Target not found: nosuch"* && "$out" == *"RC=1"* ]] && ok "unknown target: rc 1" || no "remove unknown" "$out"
out=$(zbx _cmd_zabbix_targets add delta --server delta.example.invalid)
[[ "$out" == *"Stored only"* ]] && ok "add says the target is stored only" || no "targets add" "$out"

echo "=== Z4: registry verb and template default ==="
zblock=$(awk '/^zabbix:/{f=1;print;next} f && /^[a-z]/{f=0} f' "$ROOT/commands.registry.yml")
if [[ "$zblock" == *$'\n    discover:'* && "$zblock" != *$'\n    discovery:'* && "$zblock" != *'zabbix discovery'* ]] \
   && grep -qE '^ +discover\) +_cmd_zabbix_discover' "$LIB/cli/cmd_zabbix.sh"; then
    ok "registry lists 'discover', the verb the CLI dispatches (was: 'discovery' -> Unknown command)"
else no "registry discover" "$(grep -n 'discover' <<<"$zblock")"; fi
out=$(zbx _cmd_zabbix_template)
[[ "$out" == *"zabbix_export"* && "$out" == *"RC=0"* ]] && ok "template with no options prints the shipped 7.x template (was: 5.0 default, file missing)" || no "template default" "$(sed -n '1,4p' <<<"$out")"
out=$(zbx _cmd_zabbix_template --version 6.0)
[[ "$out" == *"No template is shipped for Zabbix 6.0"* && "$out" == *"RC=1"* && "$out" != *"HELPER-1"* ]] && ok "6.0 fails with a clear message" || no "template 6.0" "$out"

echo "=== Z5: template keys are sent by the exporter ==="
cat > "$W/bin/ncat" <<'EOF'
#!/usr/bin/env bash
cat > "$W/zbx.pkt"
printf '{"response":"success","info":"processed: 4; failed: 0; total: 4"}'
EOF
chmod 755 "$W/bin/ncat"
printf 'nftban_proc_rss_bytes 1\nnftban_runtime_goroutines 2\nnftban_nft_rules_total 3\nnftban_conntrack_used 4\n' > "$W/z.cache"
PATH="$W/bin:$PATH" METRICS_CACHE="$W/z.cache" NFTBAN_ZABBIX_ENABLED=true NFTBAN_ZABBIX_SERVER=zbx.example.invalid NFTBAN_ZABBIX_HOSTNAME=h1 \
    bash -c 'log_info(){ :; }; log_warn(){ echo "WARN $*"; }; log_debug(){ :; }; source "$LIB/exporters/nftban_unified_exporter_export.sh"; export_zabbix' >/dev/null 2>&1 || true
sent=$(tail -c +14 "$W/zbx.pkt" 2>/dev/null | jq -r '.data[].key' 2>/dev/null || true)
for item in 'NFTBan: Memory RSS' 'NFTBan: Goroutines' 'NFTBan: nftables rules' 'NFTBan: Conntrack entries'; do
    key=$(awk -v n="          name: '$item'" '$0==n{f=1;next} f && /^ +key: /{print $2; exit}' "$ROOT/share/templates/zabbix/nftban_template_7x.yaml")
    if [[ -n "$key" ]] && grep -qxF "$key" <<<"$sent"; then ok "template item '$item' ($key) is fed by the exporter"
    else no "template item '$item' key '$key' not sent" "$(tr '\n' ' ' <<<"$sent")"; fi
done

# ---------------------------------------------------------------------------- Connectors
echo "=== C6: Kafka via kcat ==="
fresh
cat > "$W/bin/kcat" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$W/kcat.args"; cat > "$W/kcat.in"
EOF
chmod 755 "$W/bin/kcat"
printf 'CONNECTOR_NAME="k1"\nCONNECTOR_TYPE="kafka"\nCONNECTOR_ENABLED="true"\nCONNECTOR_KAFKA_BROKERS="kafka.example.invalid:9092"\n' > "$W/etc/connectors/k1.conf"
printf 'nftban_test_metric 7\n' > "$W/c.cache"
out=$(PATH="$W/bin:/usr/bin:/bin" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_RUN_DIR="$W/run" METRICS_CACHE="$W/c.cache" \
      bash -c 'log_info(){ :; }; log_warn(){ echo "WARN $*"; }; log_debug(){ :; }; source "$LIB/exporters/nftban_unified_exporter_export.sh"; set +e; export_connectors; echo "RC=$? R ${EXPORT_SUCCESSES[kafka]:-0}/${EXPORT_FAILURES[kafka]:-0}"' 2>&1)
[[ "$out" == *"R 1/0"* ]] && grep -q 'nftban_test_metric' "$W/kcat.in" 2>/dev/null && grep -q -- '-b kafka.example.invalid:9092' "$W/kcat.args" \
    && ok "kcat used for the Kafka connector (was: kafkacat only -> kafkacat_missing)" || no "kafka kcat" "$out"

con(){ # run one connector CLI function against the sandbox config
    NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$W/log" PATH="$W/bin:$PATH" \
    bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_connector.sh" >/dev/null 2>&1; set +e; "$@"; echo "RC=$?"' _ "$@" 2>&1
}

echo "=== C7: connector list shows the export switch ==="
fresh
printf 'CONNECTOR_NAME="es1"\nCONNECTOR_TYPE="elasticsearch"\nCONNECTOR_ENABLED="true"\nCONNECTOR_ES_URL="http://es.example.invalid:9200"\n' > "$W/etc/connectors/es1.conf"
printf 'NFTBAN_EXPORT_CONNECTORS="false"\n' > "$W/etc/conf.d/metrics.conf"
out=$(con _cmd_connector_list)
[[ "$out" == *"not sent"* && "$out" == *"Periodic export: OFF"* ]] && ok "switch off: enabled connector shown as 'not sent' (was: 'enabled')" || no "list off" "$out"
js=$(con _cmd_connector_list --json); js=${js%RC=*}
[[ "$(jq -r '.periodic_export' <<<"$js" 2>/dev/null)" == "false" && "$(jq -r '.connectors[0].enabled' <<<"$js" 2>/dev/null)" == "true" ]] \
    && ok "--json carries periodic_export=false" || no "list --json" "$js"
printf 'NFTBAN_EXPORT_CONNECTORS="true"\n' > "$W/etc/nftban.conf.local"
out=$(con _cmd_connector_list)
[[ "$out" == *"Periodic export: ON"* && "$out" != *"not sent"* ]] && ok "central nftban.conf.local turns it on (read last, as the exporter)" || no "list on" "$out"

echo "=== C8: connector test checks as the exporter account ==="
fresh
cat > "$W/bin/id" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "-u nftban" ]] && { echo 990; exit 0; }
exec /usr/bin/id "$@"
EOF
cat > "$W/bin/runuser" <<'EOF'
#!/usr/bin/env bash
# runuser -u nftban -- test OP PATH ; the exporter account cannot write under $W/ro
shift 3
[[ "$1" == test && "$2" == -w && "$3" == "$W/ro"* ]] && exit 1
exec "$@"
EOF
chmod 755 "$W/bin/id" "$W/bin/runuser"
mkdir -p "$W/ro" "$W/rw"; chmod 555 "$W/ro"
printf 'CONNECTOR_NAME="f1"\nCONNECTOR_TYPE="file"\nCONNECTOR_ENABLED="true"\nCONNECTOR_FILE_PATH="%s/ro/out.json"\n' "$W" > "$W/etc/connectors/f1.conf"
printf 'CONNECTOR_NAME="f2"\nCONNECTOR_TYPE="file"\nCONNECTOR_ENABLED="true"\nCONNECTOR_FILE_PATH="%s/rw/out.json"\n' "$W" > "$W/etc/connectors/f2.conf"
out=$(con _cmd_connector_test f1)
[[ "$out" == *"cannot write"* && "$out" == *"RC=1"* ]] && ok "unwritable path for the exporter fails the test (was: passed as root)" || no "connector test f1" "$out"
out=$(con _cmd_connector_test f2)
[[ "$out" == *"File connector test passed"* && "$out" == *"RC=0"* ]] && ok "writable path passes" || no "connector test f2" "$out"
chmod 755 "$W/ro"

echo "=== H9: health and status read the switch and connectors/*.conf ==="
health(){
    NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" bash -c '
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_NOT_INSTALLED=4; HEALTH_DISABLED=5
        declare -gA NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
        source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1 || true
        source "$NFTBAN_LIB_DIR/core/nftban_health_checks_integrations.sh" >/dev/null 2>&1 || true
        nftban_timer_is_active(){ return 0; }; nftban_service_exists(){ return 0; }
        set +e; nftban_health_check_connectors; echo "RC=$?"; echo "${NFTBAN_HEALTH_ISSUES[connectors]:-}"' 2>&1
}
fresh
printf 'NFTBAN_EXPORT_CONNECTORS="false"\n' > "$W/etc/conf.d/metrics.conf"
printf 'NFTBAN_CONNECTORS_INTERVAL="60"\n' > "$W/etc/conf.d/connectors.conf"
printf 'CONNECTOR_NAME="o1"\nCONNECTOR_TYPE="file"\nCONNECTOR_ENABLED="true"\nCONNECTOR_FILE_PATH="%s/rw/out.json"\n' "$W" > "$W/etc/connectors/o1.conf"
out=$(health)
[[ "$out" == *"RC=5"* && "$out" == *"NFTBAN_EXPORT_CONNECTORS=false"* && "$out" == *"1 enabled connector(s) are not sent"* ]] \
    && ok "switch off: disabled, names the real switch and the unsent connector (was: NFTBAN_CONNECTOR_ENABLED)" || no "health off" "$out"
printf 'NFTBAN_EXPORT_CONNECTORS="true"\n' > "$W/etc/nftban.conf.local"
out=$(health)
[[ "$out" == *"RC=0"* && "$out" == *"o1 (file): enabled"* && "$out" == *"Output directory: Writable ($W/rw)"* ]] \
    && ok "switch on: OK, lists the connector file and checks its directory" || no "health on" "$out"
blk=$(awk '/# Generic Connectors \(v1.3.0\)/{f=1} f{print} f && /"Connectors\.\.\.\.\.\.\.\.\.\."/{exit}' "$LIB/cli/cmd_status.sh")
out=$(NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" bash -c '
    source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1 || true
    _unit_is_active(){ return 0; }
    eval "_blk(){ $1
    }"; _blk' _ "$blk" 2>&1) || true
[[ "$out" == *"ACTIVE (1 connectors)"* ]] && ok "status Connectors line counts connectors/*.conf under the switch (was: unused keys)" || no "status connectors" "$out"

# ---------------------------------------------------------------------------- Metrics
echo "=== M10/M11/M12: metrics status ==="
cat > "$W/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  is-active) [[ "$*" == *nftban-unified-exporter.timer* ]] && exit 0; exit 3 ;;
  show)
    if [[ "$2" == nftban-unified-exporter.timer ]]; then echo "Fri 2026-12-04 11:11:11 UTC"; exit 0; fi
    printf 'Result=success\nExecMainExitTimestamp=Thu 2026-12-03 10:00:00 UTC\n' ;;
esac
EOF
chmod 755 "$W/bin/systemctl"
fn=$(awk '/^_metrics_export_config\(\) \(/{g=1} g{print} g && /^\)/{g=0} /^nftban_metrics_status\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$LIB/cli/cmd_metrics.sh")
ms(){ TZ=UTC PATH="$W/bin:$PATH" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" bash -c '
        nftban_distro_get_service(){ echo prometheus; }
        eval "$1"; shift; set +e; nftban_metrics_status "$@"; echo "RC=$?"' _ "$fn" "$@" 2>"$W/ms.err"; }
fresh
printf 'NFTBAN_EXPORT_PROMETHEUS="false"\n' > "$W/etc/conf.d/metrics.conf"
out=$(ms)
[[ "$out" == *"Last run:          2026-12-03 10:00:00 (result: success)"* && "$out" != *"2026-12-04 11:11:11"* ]] \
    && ok "Last run = exporter service exit time and result (was: timer trigger)" || no "last run" "$(grep 'Last run' <<<"$out")"
[[ "$out" != *"nftban.prom"* && "$out" == *"NFTBAN_EXPORT_PROMETHEUS=false"* ]] \
    && ok "export off: no textfile path shown (was: path printed while off)" || no "prom path while off" "$(grep -E 'Output|Local' <<<"$out")"
[[ "$out" != *"OpenMetrics"* ]] && ok "no OpenMetrics claim in status" || no "OpenMetrics claim" "$(grep OpenMetrics <<<"$out")"
out=$(ms --json)
[[ "$out" == "RC=2" ]] && grep -q 'no JSON output' "$W/ms.err" && ok "status --json: rc 2 and nothing on stdout (was: text report, rc 0)" || no "status --json" "$(sed -n '1,3p' <<<"$out")"
mkdir -p "$W/tf"; : > "$W/tf/nftban.prom"
printf 'NFTBAN_EXPORT_PROMETHEUS="true"\nNFTBAN_PROMETHEUS_TEXTFILE_DIR="%s/tf"\n' "$W" > "$W/etc/nftban.conf.local"
out=$(ms)
[[ "$out" == *"Output:            $W/tf/nftban.prom (updated "* ]] && ok "export on (central override): configured path with its update time" || no "prom path on" "$(grep Output <<<"$out")"
for f in exporters/nftban_unified_exporter_export.sh cli/cmd_metrics.sh; do
    grep -qiE 'OpenMetrics (compliance|format)' "$LIB/$f" && no "OpenMetrics claim left in $f" || ok "no OpenMetrics compliance/format claim in $f"
done
[[ "$(jq -r '.external_interface.format' "$LIB/data/metrics-registry.json")" != OpenMetrics* ]] && ok "registry format is not claimed as OpenMetrics" || no "registry format claim"

echo "=== M13: dashboard and validators reference produced names ==="
exprs=$(jq -r '.. | .expr? // empty' "$ROOT/share/dashboards/grafana/nftban-overview.json")
if ! grep -qE 'nftban_watchdog_(cpu|mem|io)_score' <<<"$exprs" && [[ "$exprs" == *'nftban_pressure_score{dim="io"'* ]] \
   && grep -qF 'nftban_pressure_score{dim=\"io\"}' "$LIB/exporters/nftban_unified_exporter_collect.sh" \
   && grep -q 'Name:      "pressure_score"' "$ROOT/internal/watchdog/metrics.go"; then
    ok "pressure panels read nftban_pressure_score{dim} (produced by exporter and daemon), not nftban_watchdog_*_score"
else no "dashboard pressure panels" "$(grep -E 'score' <<<"$exprs")"; fi
for f in setup/validate_node_exporter.sh setup/validate_prometheus.sh; do
    grep -q '"nftban_last_update_timestamp"' "$LIB/$f" && no "$f expects nftban_last_update_timestamp (no producer)" || ok "$f does not expect the unproduced nftban_last_update_timestamp"
done

echo "=== M14: metrics registry claim and source paths ==="
reg="$LIB/data/metrics-registry.json"
[[ "$(jq -r '.description' "$reg")" != *"Single source of truth"* ]] && ok "registry no longer claims to be the single source of truth" || no "registry claim"
missing=$(jq -r '.sources[].file' "$reg" | while read -r p; do [[ -f "$ROOT/$p" ]] || echo "$p"; done)
[[ -z "$missing" ]] && ok "every registry source file exists (was: pkg/metrics/*, nftban_zabbix_exporter.sh)" || no "registry source paths" "$missing"

echo "=== P17: community v3 payload escaping ==="
printf 'COMMUNITY_STATS_ID="ab\\cd-01"\n' > "$W/community.conf"
pl=$(NFTBAN_CONFIG_DIR="$W/etc" bash -c 'source "$LIB/lib/nftban_pro.sh" >/dev/null 2>&1; NFTBAN_COMMUNITY_CONF="$W/community.conf"; nftban_community_build_payload_v3' 2>/dev/null || true)
if jq -e . >/dev/null 2>&1 <<<"$pl" && [[ "$(jq -r '.anonymous_install_id' <<<"$pl")" == 'ab\cd-01' ]] \
   && [[ "$(jq -r '.payload_hash | length' <<<"$pl")" == 64 ]]; then
    ok "backslash in a value: payload is valid JSON with the value intact (was: invalid JSON)"
else no "community v3 escaping" "$(grep -n install_id <<<"$pl")"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
