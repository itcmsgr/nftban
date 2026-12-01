#!/usr/bin/env bash
# =============================================================================
# NFTBan - exporter must not publish event-bus counters that have no producer
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="exporter_eventbus_no_false_zero_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 B14 G2: nothing in nftband publishes eventbus.EventDDoSDetected or eventbus.EventPortscan, so nftban_eventbus_events_by_type{type=ddos_detected|portscan_detected} and the JSON twins were always 0 (a false 'no attacks'). Runs the real exporter event-bus block (Prometheus lines + stats.json eventbus object) and the real legacy dynamic.json builder against fake inputs: the two types are absent, the other types keep their values, and the legacy TSV field positions after the removed fields still line up. Hermetic: temp dirs only, fake nft, no daemon/IPC/firewall."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,awk"
# meta:inventory.files="cli/lib/nftban/exporters/nftban_unified_exporter_collect.sh,cli/lib/nftban/exporters/nftban_exporter_json_compat.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="exporter_eventbus_no_false_zero_v1239_test"
# meta:ta.owner="metrics"
# meta:ta.module="exporter-eventbus"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$TEST_DIR/.." && pwd)"
COLLECT="$LIB/exporters/nftban_unified_exporter_collect.sh"
COMPAT="$LIB/exporters/nftban_exporter_json_compat.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/run" "$W/bin" "$W/etc" "$W/data" "$W/cache" "$W/log"
printf '#!/bin/sh\nexit 1\n' > "$W/bin/nft"; chmod 755 "$W/bin/nft"

# Event-bus stats carrying EVERY type with a distinct non-zero value: if the
# exporter still printed ddos/portscan it would print 4/5 here, so absence is
# the code's decision, not the input's.
cat > "$W/run/eventbus.stats" <<'EOF'
{"events_total":99,"events_by_type":{"ban":1,"unban":2,"login_fail":3,"ddos_detected":4,"portscan_detected":5,"suricata_alert":6,"feed_sync":7},"events_dropped_total":8,"queue_size":9,"handlers_total":10}
EOF

# The real event-bus block of collect_all_metrics (start/end markers in source).
block=$(awk '/# --- Event Bus Metrics \(Phase 3\) ---/{f=1} /# --- nftables Performance Metrics/{f=0} f' "$COLLECT")
[[ "$block" == *'nftban_eventbus_events_by_type'* ]] || { echo "FATAL: event-bus block not found in $COLLECT" >&2; exit 2; }
# The real eventbus object of the stats.json heredoc.
json_obj=$(awk '/^  "eventbus": \{$/{f=1} f{print} f && /^  \}$/{exit}' "$COLLECT")
[[ "$json_obj" == *'"events_by_type"'* ]] || { echo "FATAL: stats.json eventbus object not found in $COLLECT" >&2; exit 2; }

echo "=== A: Prometheus lines from the exporter event-bus block ==="
prom=$(NFTBAN_RUN_DIR="$W/run" bash -c '
  eval "run_block(){ local metrics=\"\" bans_log=/nonexistent; $1
    printf \"%b\" \"\$metrics\"
    cat <<JSON_EOF
{
$2
}
JSON_EOF
  }"; run_block' _ "$block" "$json_obj" 2>&1)
prom_lines=$(grep '^nftban_eventbus' <<<"$prom" || true)
json_part=$(awk '/^\{$/{f=1} f' <<<"$prom")
if grep -qE 'type="(ddos_detected|portscan_detected)"' <<<"$prom_lines"; then
    no "ddos_detected/portscan_detected still exported (no producer -> false zero)" "$(grep -E 'ddos|portscan' <<<"$prom_lines" | tr '\n' '|')"
else
    ok "no ddos_detected / portscan_detected series"
fi
want='nftban_eventbus_events_by_type{type="ban"} 1
nftban_eventbus_events_by_type{type="unban"} 2
nftban_eventbus_events_by_type{type="login_fail"} 3
nftban_eventbus_events_by_type{type="suricata_alert"} 6
nftban_eventbus_events_by_type{type="feed_sync"} 7'
got=$(grep 'events_by_type' <<<"$prom_lines" || true)
[[ "$got" == "$want" ]] && ok "other five types kept with their values" || no "other types changed" "$(tr '\n' '|' <<<"$got")"

echo "=== B: stats.json eventbus object (JSON twin) ==="
if jq -e . <<<"$json_part" >/dev/null 2>&1; then
    keys=$(jq -c '.eventbus.events_by_type | keys' <<<"$json_part")
    [[ "$keys" == '["ban","feed_sync","login_fail","suricata_alert","unban"]' ]] \
        && ok "events_by_type has no ddos_detected/portscan_detected; others kept" || no "events_by_type keys" "$keys"
    [[ "$(jq -r '.eventbus.events_by_type.feed_sync' <<<"$json_part")" == 7 ]] && ok "values carried (feed_sync=7)" || no "feed_sync value"
else
    no "stats.json eventbus object is not valid JSON" "$(head -c 300 <<<"$json_part")"
fi

echo "=== C: legacy dynamic.json (json_compat) ==="
stats='{"eventbus":{"events_total":99,"events_by_type":{"ban":1,"unban":2,"login_fail":3,"ddos_detected":4,"portscan_detected":5,"suricata_alert":6,"feed_sync":7},"events_dropped_total":8,"queue_size":9,"handlers_total":10},"firewall":{"sets_total":21,"elements_total":22},"bans_by_source":{"manual":23},"server":{"nftban_version":"9.9.9"},"feed_health":{"sync_errors_total":24,"stale_count":25}}'
dyn=$(PATH="$W/bin:$PATH" NFTBAN_RUN_DIR="$W/run" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
      NFTBAN_CACHE_DIR="$W/cache" NFTBAN_LOG_DIR="$W/log" \
      bash -c 'log_debug(){ :; }; log_info(){ :; }; log_warn(){ :; }; log_error(){ echo "ERR $*" >&2; }
               source "$1"; _build_legacy_dynamic "$2" 1700000000' _ "$COMPAT" "$stats" 2>"$W/dyn.err") || true
if jq -e . <<<"$dyn" >/dev/null 2>&1; then
    keys=$(jq -c '.eventbus.events_by_type | keys' <<<"$dyn")
    [[ "$keys" == '["ban","feed_sync","login_fail","suricata_alert","unban"]' ]] \
        && ok "dynamic.json events_by_type has no ddos_detected/portscan_detected" || no "dynamic.json keys" "$keys"
    al=$(jq -r '[.eventbus.events_by_type.feed_sync, .eventbus.events_dropped, .eventbus.handlers_total, .nftables_perf.sets_total, .ban_details.bans_by_source.manual, .daemon.version] | map(tostring) | join(",")' <<<"$dyn")
    [[ "$al" == "7,8,10,21,23,9.9.9" ]] && ok "TSV fields after the removed ones still line up ($al)" || no "TSV misalignment" "$al"
else
    no "dynamic.json is not valid JSON" "$(head -c 300 <<<"$dyn") $(head -c 300 "$W/dyn.err")"
fi

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
