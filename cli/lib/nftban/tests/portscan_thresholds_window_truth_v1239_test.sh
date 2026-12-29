#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: PortScan status shows the detector's real thresholds; the
#          stealth aggregate reports the interval it really covered
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_thresholds_window_truth_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 (owner 2026-11-28: show the thresholds the running detector uses and the interval the aggregator actually covered). A BUG-PORTSCAN-STATUS-SHOWS-UNREAD-THRESHOLD-KEYS: the REAL nftban_portscan_status, classic mode, with classic.conf MIN_PORTS=7 / TIME_WINDOW=45, prints 7 ports / 45 seconds (read by the classic detector's own reader), not the unread 10/300, and no 'closed port' mode text. B BUG-PORTSCAN-AGGREGATE-24H-WINDOW-CAPPED-AT-10000-LINES: the REAL nftban_portscan_aggregate --json over a file of 10050 in-window records reports capped=true, a covered_from inside the 24 h window, events_observed=10000 and events_24h=null, and logs the covered interval. C: a file fully inside the window reports capped=false and events_24h = the record count. Fresh bash per run; file source only (no journalctl on PATH); ban stubbed. In-memory unit test with reserved documentation IPs only; no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan.sh,cli/lib/nftban/core/nftban_portscan_classic.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,date,awk,grep,tail,wc"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,date,awk,grep,tail,wc"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_thresholds_window_truth_v1239_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan-classic"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAIN="$LIBDIR/core/nftban_portscan.sh"
CLASSIC="$LIBDIR/core/nftban_portscan_classic.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/log" "$W/etc/conf.d/portscan" "$W/bin" "$W/data" "$W/cache"
# PATH without journalctl / systemctl / nft: file source only, nothing live.
for b in bash date awk sort tr grep wc cat mkdir dirname tail head sed cut stat dd; do
    p=$(command -v "$b") && ln -s "$p" "$W/bin/$b"
done

echo "=== A. status shows the classic detector's own values ==="
printf 'PORTSCAN_ENABLED="true"\nPORTSCAN_MODE="classic"\n' > "$W/etc/conf.d/portscan/main.conf"
printf 'PORTSCAN_CLASSIC_MIN_PORTS="7"\nPORTSCAN_CLASSIC_TIME_WINDOW="45"\n' > "$W/etc/conf.d/portscan/classic.conf"
out=$(env -i PATH="$W/bin" HOME="$W" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" \
      NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" bash -c '
    source "$1" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
    nftban_module_report_modes() { echo "NFTBAN_REPORT_EFFECTIVE_MODE=classic"; }
    _nftban_portscan_suricata_is_available() { return 1; }
    nftban_portscan_status 2>&1' _ "$MAIN")
if grep -q 'Detects at:  7 different ports from one address within 45 seconds' <<< "$out"; then
    ok "status: 7 ports within 45 seconds (classic.conf, detector reader)"
else
    no "status does not show the detector's values" "$(grep -E 'Threshold|Time Window|Detects at' <<< "$out" | tr '\n' '|')"
fi
if grep -qE 'Threshold: +10 |Time Window: +300 ' <<< "$out"; then no "status still prints the unread 10/300"; else ok "status: no unread 10/300"; fi
if grep -qE 'Monitoring closed port|logging of closed port attempts' <<< "$out"; then no "mode text still says closed ports only"; elif grep -q 'open and closed ports' <<< "$out"; then ok "mode text: open and closed ports"; else no "mode text missing"; fi

# one aggregate run in a fresh shell; prints the --json line (empty on the old code)
agg() {
    env -i PATH="$W/bin" HOME="$W" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" bash -c '
        source "$1" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
        nftban_ban() { return 0; }
        nftban_portscan_aggregate --since 24h --json 2>/dev/null | grep "^{" || true' _ "$CLASSIC"
}
# <count> records, one per second, the last one 60 s ago; one source, one port (never qualifies)
records() ( export TZ=UTC; local n=$1 i e now; now=$(date +%s)
    for (( i = n; i >= 1; i-- )); do
        e=$(( now - 60 - i ))
        printf 'ts=%(%Y-%m-%dT%H:%M:%S+00:00)T src=203.0.113.5 dst=192.0.2.1 proto=TCP dpt=80 flags=SYN\n' "$e"
    done > "$W/log/portscan-events.log"
)
field() { local k="$1" j="$2"; [[ "$j" =~ \"$k\":(\"[^\"]*\"|[a-z0-9]+) ]] && printf '%s' "${BASH_REMATCH[1]}"; }

echo "=== B. over the 10000-line cap: covered interval, capped, 24 h total unavailable ==="
records 10050; : > "$W/log/portscan-classic.log"
j=$(agg)
cf=$(field covered_from "$j"); cfe=""; [[ "$cf" =~ ^\"(.+)\"$ ]] && cfe=$(date -d "${BASH_REMATCH[1]}" +%s 2>/dev/null)
if [[ "$(field capped "$j")" == "true" && "$(field events_24h "$j")" == "null" && "$(field events_observed "$j")" == "10000" ]]; then
    ok "json: capped=true events_observed=10000 events_24h=null"
else
    no "capped run" "[$j]"
fi
if [[ "$cfe" =~ ^[0-9]+$ ]] && (( cfe > $(date +%s) - 86400 )); then
    ok "json: covered_from $cf is inside the 24 h window"
else
    no "covered_from" "[$cf]"
fi
if grep -q 'aggregate coverage: covered .* min of the requested 24 h; capped at 10000 lines' "$W/log/portscan-classic.log"; then
    ok "log: covered interval with the cap"
else
    no "log line" "$(grep -c 'aggregate coverage' "$W/log/portscan-classic.log")"
fi

echo "=== C. fully inside the window: complete, counts are 24 h totals ==="
records 30; : > "$W/log/portscan-classic.log"
j=$(agg)
if [[ "$(field capped "$j")" == "false" && "$(field events_24h "$j")" == "30" && "$(field events_observed "$j")" == "30" ]]; then
    ok "json: capped=false events_24h=30"
else
    no "complete run" "[$j]"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
