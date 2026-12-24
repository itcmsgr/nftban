#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: metrics enable exports, metrics disable leaves the services of others alone
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="metrics_enable_disable_origin_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="metrics_enable_disable_origin_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="metrics"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-METRICS-ENABLE-NEVER-SETS-EXPORT-PROMETHEUS, BUG-METRICS-PROMETHEUS-TEXTFILE-AUTO-ENABLE-DEFEATED-BY-SHIPPED-FALSE, BUG-METRICS-DISABLE-STOPS-SHARED-PROMETHEUS-NODE-EXPORTER. Runs the REAL nftban_metrics_enable and nftban_metrics_disable with the shipped metrics.conf and a systemctl stub that keeps unit states and writes nftban.prom only when the export is on, as the exporter does. E: enable switches the export on, proves the written file, also where an earlier enable left the services running with the export off; no file = exit 1. S: a running Prometheus or Node Exporter is not restarted. D: disable stops a unit with the exact text that NFTBan writes, and names and leaves every other one. Sandbox only; no service, traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_metrics.sh,cli/lib/nftban/lib/nftban_metrics.sh,etc/nftban/conf.d/metrics.conf"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
ROOT="$(cd "$LIB/../../.." && pwd)"
mkdir -p "$W/bin" "$W/etc/conf.d" "$W/tf" "$W/units"
# Unit states: $W/active, $W/enabled (one name per line); unit files: $W/units/NAME.service; every change in $W/calls.
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
a="$1"; shift; u="${*: -1}"; u="${u%.service}"
has() { grep -qxF -- "$u" "$W/$1" 2>/dev/null; }
del() { { grep -vxF -- "$u" "$W/$1" || true; } > "$W/$1.n"; mv "$W/$1.n" "$W/$1"; }
exists() { [[ "$u" == nftban-unified-exporter* || -f "$W/units/$u.service" ]]; }
case "$a" in
  is-active) has active ;;
  is-enabled) has enabled ;;
  cat|list-unit-files) exists ;;
  show) [[ "$*" == *FragmentPath* ]] && echo "$W/units/$u.service"; exit 0 ;;
  start|restart) exists || exit 5; echo "$a $u" >> "$W/calls"
      if [[ "$u" == nftban-unified-exporter ]]; then
          on=$(cat "$W/etc/conf.d/metrics.conf" "$W/etc/nftban.conf.local" 2>/dev/null | sed -n 's/^NFTBAN_EXPORT_PROMETHEUS="\(.*\)"$/\1/p' | tail -1)
          [[ "$on" != true || -e "$W/readonly" ]] || echo 'nftban_active_count 1' > "$W/tf/nftban.prom"
      else has active || echo "$u" >> "$W/active"; fi ;;
  stop) echo "stop $u" >> "$W/calls"; del active ;;
  enable) echo "enable $u" >> "$W/calls"; has enabled || echo "$u" >> "$W/enabled" ;;
  disable) echo "disable $u" >> "$W/calls"; del enabled ;;
esac
EOF
printf '#!/bin/sh\nexit 7\n' > "$W/bin/curl"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/prometheus"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/sleep"
chmod 755 "$W/bin/"*
# The unit files that every version since v1.39 writes with the binary installation.
unit() { sed -n "/<< '$1'$/,/^$1$/p" "$LIB/lib/nftban_metrics.sh" | sed '1d;$d'; }
# Args: active units. A host with the shipped metrics.conf; distribution units.
host() {
    rm -f "$W/etc/nftban.conf.local" "$W/tf/"* "$W/calls" "$W/readonly" "$W/units/"*
    sed "s|^NFTBAN_PROMETHEUS_TEXTFILE_DIR=.*|NFTBAN_PROMETHEUS_TEXTFILE_DIR=\"$W/tf\"|" "$ROOT/etc/nftban/conf.d/metrics.conf" > "$W/etc/conf.d/metrics.conf"
    printf '[Service]\nExecStart=/usr/bin/x\n' | tee "$W/units/prometheus.service" > "$W/units/prometheus-node-exporter.service"
    : > "$W/calls"; printf '%s\n' "$@" > "$W/active"; cp "$W/active" "$W/enabled"
}
m() { # Args: enable|disable [options]. Sets OUT, RC.
    OUT="$(env PATH="$W/bin:$PATH" W="$W" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_PRO_VMAGENT_CONFIG="$W/none" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_metrics.sh" >/dev/null 2>&1 || exit 90
        a="$1"; shift; "nftban_metrics_$a" "$@"' _ "$@" 2>&1 </dev/null)"; RC=$?
}
on() { grep -qx 'NFTBAN_EXPORT_PROMETHEUS="true"' "$W/etc/nftban.conf.local" 2>/dev/null; }
has() { grep -qxF -- "$2" "$W/$1"; }
T=nftban-unified-exporter.timer

echo "=== E: enable exports ==="
host; m enable
[[ $RC -eq 0 && -s "$W/tf/nftban.prom" ]] && on && ok "E1 new host: the file is written, the export is on" || bad "E1 rc=$RC $(tail -5 <<<"$OUT")"
[[ "$OUT" == *"The exporter wrote $W/tf/nftban.prom"* ]] && ok "E2 enable names the file that it checked" || bad "E2 $(tail -5 <<<"$OUT")"
grep -qx 'NFTBAN_METRICS_ENABLED="true"' "$W/etc/nftban.conf.local" && ok "E3 the metrics master switch is on" || bad "E3 $(cat "$W/etc/nftban.conf.local")"
host prometheus prometheus-node-exporter $T; printf 'NFTBAN_METRICS_BACKEND="prometheus"\nNFTBAN_METRICS_ENABLED="false"\n' > "$W/etc/nftban.conf.local"; m enable
[[ $RC -eq 0 && -s "$W/tf/nftban.prom" ]] && on && ok "E4 a host where an earlier enable left the export off is repaired" || bad "E4 rc=$RC $(tail -5 <<<"$OUT")"
host; touch "$W/readonly"; m enable
[[ $RC -ne 0 && "$OUT" == *"did not write $W/tf/nftban.prom"* ]] && ok "E5 the file is not written: exit $RC and the reason" || bad "E5 rc=$RC $(tail -5 <<<"$OUT")"

echo "=== S: running services of another application ==="
host prometheus prometheus-node-exporter; echo x > "$W/tf/other.prom"; m enable --force
grep -qE '^(restart|start|stop|enable) prometheus' "$W/calls" && bad "S1 $(tr '\n' ';' < "$W/calls")" || ok "S1 not restarted, not changed"
[[ $RC -eq 0 && -s "$W/tf/nftban.prom" ]] && ok "S2 the export works beside them" || bad "S2 rc=$RC"

echo "=== D: disable ==="
m disable
[[ $RC -eq 0 ]] && has active prometheus && has active prometheus-node-exporter && has enabled prometheus && has enabled prometheus-node-exporter && ok "D1 Prometheus and Node Exporter go on running, still enabled" || bad "D1 rc=$RC $(tr '\n' ';' < "$W/calls")"
[[ "$OUT" == *"Prometheus (prometheus): left as it is."* && "$OUT" == *"Node Exporter (prometheus-node-exporter): left as it is."* && "$OUT" == *"systemctl disable --now prometheus-node-exporter"* ]] && ok "D2 disable names what it leaves and how to stop it" || bad "D2 $OUT"
! on && has active $T && [[ ! -e "$W/tf/nftban.prom" && -e "$W/tf/other.prom" ]] && ok "D3 the export is off and only its own file is removed; the exporter timer of the installation stays" || bad "D3 $(cat "$W/etc/nftban.conf.local"); $(ls "$W/tf")"
host prometheus node_exporter $T; rm -f "$W/units/"*
unit PROMSERVICE > "$W/units/prometheus.service"; unit NODESERVICE > "$W/units/node_exporter.service"
[[ -s "$W/units/prometheus.service" && -s "$W/units/node_exporter.service" ]] || bad "D4 unit texts not found"
m disable
[[ $RC -eq 0 && "$(cat "$W/active")" == "$T" && "$OUT" == *"Prometheus stopped"* && "$OUT" == *"Node Exporter stopped"* ]] && ok "D4 units that NFTBan installed (also by an earlier version) are stopped" || bad "D4 rc=$RC active=$(tr '\n' ';' < "$W/active")"
host prometheus node_exporter $T; rm -f "$W/units/"*
unit PROMSERVICE | sed 's/0.0.0.0/127.0.0.1/' > "$W/units/prometheus.service"; unit NODESERVICE > "$W/units/node_exporter.service"
m disable
has active prometheus && ! has active node_exporter && ok "D5 a unit changed by the administrator is left, the unchanged one stopped" || bad "D5 active=$(tr '\n' ';' < "$W/active")"
host; m disable
[[ $RC -eq 0 && "$OUT" == *"nothing else to stop"* && ! -s "$W/calls" ]] && ok "D6 nothing on: nothing done" || bad "D6 rc=$RC $OUT"

echo "=== metrics_enable_disable_origin_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
