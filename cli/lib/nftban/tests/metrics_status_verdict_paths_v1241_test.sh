#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - metrics status verdict counts the export paths in use
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="metrics_status_verdict_paths_v1241_test"
# meta:type="test"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 UX-METRICS-STATUS-VERDICT-IGNORES-ZABBIX-PATH-SAYS-SOME-SERVICES-STOPPED. Sources the REAL cli/cmd_metrics.sh and runs nftban_metrics_status over fixture conf.d files (metrics.conf, zabbix.conf, zabbix.conf.local), a fixture textfile directory and a systemctl stub. Asserts: the Zabbix switch is read from conf.d like the exporter reads it (it was read from the caller's environment, so 'Remote' always said None); a Zabbix-only host with Prometheus and node_exporter stopped is 'Metrics export running', not 'Some services stopped', and is not told to run 'nftban metrics enable'; Prometheus/node_exporter are 'Not used on this host' when the textfile path is off; a host with no export path says so. Planted failures still fail: exporter timer stopped, textfile never written or older than 5 minutes, remote shipper (vmagent) without node_exporter, Zabbix enabled without a server. G3 (row 1327): node_exporter running while :9100 serves 0 nftban_ lines (the Debian distro unit reads its own textfile directory) is 'Running, NOT EXPORTING NFTBan series' naming the directory it reads, the verdict is a problem and 'nftban metrics enable' is not offered as its fix (v1.241 symlink revoked, print-only); no answer on :9100 is NOT EXPORTING too; served lines are counted (curl stub). In-memory/hermetic: documentation IPs only, stubs only, no traffic, no firewall change."
#
# meta:input="conf.d fixtures, a textfile fixture and a systemctl stub in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,touch,stat,date"
# meta:inventory.files="cli/lib/nftban/cli/cmd_metrics.sh"
# meta:inventory.binaries="bash,touch,stat,date"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="metrics_status_verdict_paths_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="metrics"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$LIB/cli/cmd_metrics.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/metrics_verdict.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/conf/conf.d" "$T/tf"
# systemctl stub: is-active <unit> succeeds when the unit is listed in $MT/active.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active) grep -qxF -- "$2" "$MT/active" 2>/dev/null; exit $? ;;
  show) printf 'ExecMainExitTimestamp=n/a\nResult=success\n'; exit 0 ;;
esac
exit 1
EOF
chmod +x "$T/bin/systemctl"
# curl stub (v1.241 G3): the node_exporter scrape is $MT/scrape; absent file = no answer.
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
[[ -f "$MT/scrape" ]] || exit 7
cat "$MT/scrape"
EOF
chmod +x "$T/bin/curl"

# setup <prom on|off> <zabbix value|-> <server> <active units...>
setup() {
    local prom="$1" zbx="$2" srv="$3"; shift 3
    rm -f "$T/conf/conf.d/"* "$T/tf/"*
    printf 'NFTBAN_EXPORT_PROMETHEUS="%s"\nNFTBAN_PROMETHEUS_TEXTFILE_DIR="%s"\n' "$prom" "$T/tf" > "$T/conf/conf.d/metrics.conf"
    printf 'NFTBAN_ZABBIX_ENABLED="false"\nNFTBAN_ZABBIX_SERVER=""\n' > "$T/conf/conf.d/zabbix.conf"
    [[ "$zbx" != "-" ]] && printf 'NFTBAN_ZABBIX_ENABLED="%s"\nNFTBAN_ZABBIX_SERVER="%s"\n' "$zbx" "$srv" > "$T/conf/conf.d/zabbix.conf.local"
    printf '%s\n' "$@" > "$T/active"
    printf 'nftban_daemon_up 1\nnode_textfile_mtime_seconds{file="%s/nftban.prom"} 1\n' "$T/tf" > "$T/scrape"
}
run() {
    env PATH="$T/bin:$PATH" MT="$T" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" bash -c '
        source "$1" >/dev/null 2>&1 || exit 90
        nftban_metrics_status' _ "$SRC" 2>&1
}
has() { grep -qF -- "$2" <<<"$1"; }

echo "=== 1. no export path configured (lab2 shape) ==="
setup false - - nftban-unified-exporter.timer node_exporter
out=$(run)
has "$out" "No metrics export path is configured" && ok "1a says no path is configured" || bad "1a: $(tail -8 <<<"$out")"
has "$out" "Prometheus:        Not used on this host" && ok "1b Prometheus not used on this host" || bad "1b: $(grep Prometheus: <<<"$out")"
has "$out" "Some services stopped" && bad "1c old wording" || ok "1c no 'Some services stopped'"

echo "=== 2. Zabbix-only host (the monitor case) ==="
setup false true 192.0.2.50 nftban-unified-exporter.timer
out=$(run)
has "$out" "Remote: Zabbix trapper (192.0.2.50)" && ok "2a Zabbix read from conf.d (zabbix.conf.local)" || bad "2a: $(grep Remote: <<<"$out")"
has "$out" "Metrics export running" && has "$out" "OK: Zabbix trapper to 192.0.2.50" && ok "2b verdict: running, Zabbix path listed" || bad "2b: $(tail -6 <<<"$out")"
has "$out" "Some services stopped" && bad "2c false 'Some services stopped'" || ok "2c no 'Some services stopped'"
has "$out" "nftban metrics enable" && bad "2d told to run 'nftban metrics enable'" || ok "2d not told to enable Prometheus metrics"
has "$out" "Node Exporter:     Not used on this host" && ok "2e node_exporter: not used on this host" || bad "2e: $(grep 'Node Exporter:' <<<"$out")"
setup false yes 192.0.2.50 nftban-unified-exporter.timer
out=$(run)
has "$out" "Remote: Zabbix trapper (192.0.2.50)" && ok "2f 'yes' counts as on (same rule as nftban status)" || bad "2f"

echo "=== 3. planted failures still fail ==="
setup false true 192.0.2.50
out=$(run)
has "$out" "NFTBan exporter stopped: no metrics are produced" && ok "3a exporter timer stopped" || bad "3a: $(tail -6 <<<"$out")"
setup false true "" nftban-unified-exporter.timer
out=$(run)
has "$out" "Zabbix trapper: enabled but no server is configured" && has "$out" "Next: nftban zabbix status" && ok "3b Zabbix without a server" || bad "3b: $(tail -6 <<<"$out")"
setup true - - nftban-unified-exporter.timer node_exporter
out=$(run)
has "$out" "has not been written" && has "$out" "Next: nftban metrics pipeline" && ok "3c textfile never written" || bad "3c: $(tail -6 <<<"$out")"
setup true - - nftban-unified-exporter.timer node_exporter
touch -d '-10 minutes' "$T/tf/nftban.prom"
out=$(run)
has "$out" "not updated for" && ok "3d textfile older than 5 minutes" || bad "3d: $(tail -6 <<<"$out")"
setup true - - nftban-unified-exporter.timer vmagent
touch "$T/tf/nftban.prom"
out=$(run)
has "$out" "the remote shipper (vmagent) scrapes node_exporter, which is not running" && ok "3e vmagent without node_exporter" || bad "3e: $(tail -6 <<<"$out")"

echo "=== 4. textfile path working; optional consumers off are not a stopped subsystem ==="
setup true - - nftban-unified-exporter.timer
touch "$T/tf/nftban.prom"
out=$(run)
has "$out" "Metrics export running" && has "$out" "OK: Prometheus textfile (updated" && ok "4a fresh textfile, no Prometheus/node_exporter: running" || bad "4a: $(tail -6 <<<"$out")"
has "$out" "Prometheus:        Stopped (optional" && ok "4b local Prometheus shown as optional" || bad "4b: $(grep Prometheus: <<<"$out")"
setup true true 192.0.2.50 nftban-unified-exporter.timer node_exporter
touch "$T/tf/nftban.prom"
out=$(run)
has "$out" "OK: Prometheus textfile" && has "$out" "OK: Zabbix trapper to 192.0.2.50" && ok "4c both paths counted" || bad "4c: $(tail -6 <<<"$out")"

echo "=== 5. v1.241 G3: node_exporter running is not proof it serves NFTBan's file ==="
# Debian 13 shape (measured 2026-12-21): the distro unit reads /var/lib/prometheus/node-exporter;
# :9100 serves apt/nvme files and 0 nftban_ lines while the textfile is fresh.
setup true - - nftban-unified-exporter.timer prometheus-node-exporter
touch "$T/tf/nftban.prom"
printf 'node_textfile_mtime_seconds{file="/var/lib/prometheus/node-exporter/apt.prom"} 1\nnode_textfile_mtime_seconds{file="/var/lib/prometheus/node-exporter/nvme.prom"} 1\nnode_textfile_scrape_error 0\n' > "$T/scrape"
out=$(run)
has "$out" "Node Exporter:     Running, NOT EXPORTING NFTBan series (it reads /var/lib/prometheus/node-exporter, not $T/tf" && ok "5a 0 nftban_ lines: NOT EXPORTING + the directory it reads" || bad "5a: $(grep 'Node Exporter:' <<<"$out")"
# v1.241 (owner 2026-12-22, symlink revoked): enable no longer changes what the exporter reads, so
# it is not offered as the fix; the probe line says what the operator can do (print only).
has "$out" "Metrics export problem" && ! has "$out" "Next: nftban metrics enable" && ok "5b verdict: problem, not told that 'nftban metrics enable' fixes it" || bad "5b: $(tail -6 <<<"$out")"
has "$out" "Metrics export running" && bad "5c still says running" || ok "5c not 'Metrics export running'"
rm -f "$T/scrape"
out=$(run)
has "$out" "NOT EXPORTING NFTBan series (http://" && ok "5d no answer on :9100: NOT EXPORTING, says it did not answer" || bad "5d: $(grep 'Node Exporter:' <<<"$out")"
setup true - - nftban-unified-exporter.timer prometheus-node-exporter
touch "$T/tf/nftban.prom"
out=$(run)
has "$out" "Node Exporter:     Running (1 nftban_ lines served)" && has "$out" "Metrics export running" && ok "5e nftban_ lines served: Running + count" || bad "5e: $(grep -E 'Node Exporter:|Metrics export' <<<"$out")"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
