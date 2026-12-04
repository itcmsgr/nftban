#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239.1 - BotScan endpoint flood survives the collector delay (3d-b)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_endpoint_collector_delay_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-04"
#
# meta:description="BUG-BOTSCAN-ENDPOINT-FLOOD-WINDOW-SHORTER-THAN-COLLECTOR-PERIOD (v1.239.0 RC R1 #1591 arm + §3d(b), EL9: 40 POST /xmlrpc.php in ~3 s, 0 bans; the 404 burst sent in the same second was banned). Since v1.239 D8 the endpoint window is measured from the collector batch time (#NFTBAN-BATCH ts=), and only requests with request_ts >= batch_ts - BOTSCAN_ENDPOINT_FLOOD_WINDOW (60 s) were counted, while the collector runs every 5 min (_BS_COLLECTOR_PERIOD_MAX=390): a burst collected more than 60 s after it happened was never counted (the 404 window is 300 s, so the 404 burst survived the same delay). Contract (§15 C3, nftban_botscan.sh): a burst is actionable iff its span <= W and batch_ts - its last request <= the collector period. Arms (spool objects with the collector marker, processor now = batch time and +600 s): B0 control, the same EL9 lines collected 10 s later qualify (format/status/endpoint are not the cause); B1 the EL9 shape (EL9 httpd combined-log line, status 404, curl UA) collected 150 s later qualifies; B2 collected 380 s later qualifies; B3 40 POSTs at 3 s spacing (at most 21 in any 60 s) does not qualify; B4 a 35-POST/5 s burst with one POST 100 s before and one 190 s after qualifies (N in ANY W-second span, not first..last of the cycle); B5 a burst older than one collector period at collection (backlog) does not qualify. Hermetic fixtures, documentation IPs, in-memory verdict via the batch-signal file."
#
# meta:inventory.files="botscan_endpoint_collector_delay_v1239_1_test.sh"
# meta:inventory.binaries="bash,date,touch,grep,tail,stat"
# meta:inventory.env_vars="NFTBAN_DATA_DIR,BOTSCAN_SPOOL_DIR,BOTSCAN_BATCH_SIGNAL_FILE,BOTSCAN_BATCH_SIGNAL_MODE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="botscan_endpoint_collector_delay_v1239_1_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-404-tail"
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
export BOTSCAN_SHIPPED_PATTERNS_DIR=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NFTBAN_LIB_DIR="${BEC_SUBJECT_LIB:-$(cd "$SCRIPT_DIR/.." && pwd)}"; export NFTBAN_LIB_DIR
fail() { echo "FAIL: $*" >&2; FAILS=$(( FAILS + 1 )); }
FAILS=0
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp:?}"' EXIT
# In-memory unit test: reserved documentation IPs, no traffic, no firewall change.
export NFTBAN_DATA_DIR="$tmp/data" BOTSCAN_PATTERNS_DIR="$tmp/patterns" \
       BOTSCAN_STATE_FILE="$tmp/s.db" BOTSCAN_LOG_FILE="$tmp/b.log" \
       BOTSCAN_BATCH_SIGNAL_FILE="$tmp/sig.jsonl" BOTSCAN_BATCH_SIGNAL_MODE=true \
       NFTBAN_CONFIG_DIR="$tmp/noetc" BOTSCAN_SPOOL_DIR="$tmp/spool" \
       BOTSCAN_ENABLED=true BOTSCAN_404_TRACKING=false BOTSCAN_VERIFY_CRAWLERS=false \
       BOTSCAN_ENDPOINT_FLOOD_ENABLED=true
mkdir -p "$NFTBAN_DATA_DIR/botscan" "$BOTSCAN_PATTERNS_DIR" "$BOTSCAN_SPOOL_DIR"
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/core/nftban_botscan.sh"; nftban_botscan_load_config
[[ "$BOTSCAN_ENDPOINT_FLOOD_THRESHOLD" == 30 && "$BOTSCAN_ENDPOINT_FLOOD_WINDOW" == 60 ]] \
    || { echo "NOT_EXECUTED: shipped defaults changed (threshold=$BOTSCAN_ENDPOINT_FLOOD_THRESHOLD window=$BOTSCAN_ENDPOINT_FLOOD_WINDOW)" >&2; exit 2; }

T=1796333865          # collector batch time (03/Dec/2026:21:37:45 +0000)
PROC_NOW="$T"
nftban_timestamp_unix() { echo "$PROC_NOW"; }
MARK='#NFTBAN-BATCH ts='

# el9 <epoch> <ip> — one EL9 httpd (Rocky 9, LogFormat "combined") line for the RC arm's request:
# curl -X POST -d '<methodCall/>' http://host/xmlrpc.php against a host with no xmlrpc.php (404).
el9() { printf '%s - - [%s] "POST /xmlrpc.php HTTP/1.1" 404 196 "-" "curl/7.76.1"\n' \
    "$2" "$(LC_ALL=C date -u -d "@$1" '+%d/%b/%Y:%H:%M:%S +0000')"; }

verdict() {   # <object> <ip> <processor-now> -> qualifies | not-qualifying
    PROC_NOW="$3"
    rm -f "$NFTBAN_DATA_DIR/botscan/404-rotate" "$NFTBAN_DATA_DIR/botscan/runstate.json"
    : > "$BOTSCAN_BATCH_SIGNAL_FILE"; : > "$BOTSCAN_LOG_FILE"
    nftban_botscan_init_state
    nftban_botscan_count_404_tail 0 0 "$1"
    nftban_botscan_analyze >/dev/null 2>&1 || true
    if grep -q "\"ip\":\"$2\"" "$BOTSCAN_BATCH_SIGNAL_FILE" 2>/dev/null; then echo qualifies; else echo not-qualifying; fi
}

# arm <name> <ip> <expected> <epoch>... : one spool object (marker T, mtime T) holding one EL9
# line per epoch; judged with the processor at the batch time and 600 s later (D8 unchanged).
arm() {
    local name="$1" ip="$2" want="$3" e v0 vd obj="$BOTSCAN_SPOOL_DIR/_var_log_httpd_access_log.$1"; shift 3
    { printf '%s%s\n' "$MARK" "$T"; for e in "$@"; do el9 "$e" "$ip"; done; } > "$obj"
    touch -d "@$T" "$obj"
    v0="$(verdict "$obj" "$ip" "$T")"; vd="$(verdict "$obj" "$ip" "$(( T + 600 ))")"
    if [[ "$v0" == "$want" && "$vd" == "$want" ]]; then echo "PASS $name: $v0 (processor +0 s) / $vd (+600 s)"
    else fail "$name: expected $want, got $v0 (processor +0 s) / $vd (+600 s)"; fi
    rm -f "$obj"
}
burst() { local s="$1" n="$2" span="$3" i; for (( i=0; i<n; i++ )); do echo $(( s + i * span / (n - 1) )); done; }

# B0 — control: the same EL9 lines collected 10 s after the burst qualify (also on v1.239.0):
# the EL9 log format, the 404 status and the endpoint match are not the cause.
mapfile -t ev < <(burst $(( T - 13 )) 40 3); arm B0_el9_rc_shape_collected_10s_later 198.51.100.30 qualifies "${ev[@]}"
# B1 — the RC arm: 40 POSTs in 3 s, collected 150 s after the last one.
mapfile -t ev < <(burst $(( T - 153 )) 40 3); arm B1_el9_rc_shape_collected_150s_later 198.51.100.31 qualifies "${ev[@]}"
# B2 — collected 380 s later (inside one collector period, _BS_COLLECTOR_PERIOD_MAX=390).
mapfile -t ev < <(burst $(( T - 383 )) 40 3); arm B2_collected_380s_later 198.51.100.32 qualifies "${ev[@]}"
# B3 — spread: 40 POSTs at 3 s spacing (117 s span), at most 21 in any 60 s window.
mapfile -t ev < <(burst $(( T - 200 )) 40 117); arm B3_spread_3s_spacing 198.51.100.33 not-qualifying "${ev[@]}"
# B4 — burst with stragglers: 1 POST at T-300, 35 POSTs in 5 s at T-200, 1 POST at T-10.
mapfile -t ev < <(echo $(( T - 300 )); burst $(( T - 200 )) 35 5; echo $(( T - 10 )))
arm B4_burst_with_stragglers 198.51.100.34 qualifies "${ev[@]}"
# B5 — backlog: the burst ended 1000 s before the batch (older than one collector period).
mapfile -t ev < <(burst $(( T - 1003 )) 40 3); arm B5_backlog_older_than_collector_period 198.51.100.35 not-qualifying "${ev[@]}"

[[ $FAILS -eq 0 ]] || { echo "FAILED: $FAILS arm(s)"; exit 1; }
echo "ALL PASS"
