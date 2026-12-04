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
# meta:description="BUG-BOTSCAN-ENDPOINT-FLOOD-WINDOW-SHORTER-THAN-COLLECTOR-PERIOD (v1.239.0 RC R1 #1591 arm + §3d(b), EL9: 40 POST /xmlrpc.php in ~3 s, no ban). Since v1.239 D8 a spool batch is read back only WINDOW seconds from its collector batch time (endpoint 60 s, 404 300 s) while the collector delivers up to one period (390 s) late: v1.239.0 could miss bursts that the collector delivered late. Fix: lookback = WINDOW + 2 x _BS_COLLECTOR_PERIOD_MAX for lines under a collector batch marker (objects without markers and direct logs keep WINDOW); counting stays the rule's sliding WINDOW on request timestamps (thresholds/windows unchanged, asserted). Per rule (endpoint 30/60 s, 404 50/300 s), spool objects with the collector marker, EL9 httpd combined lines: A late genuine burst, same verdict collected +10 s and +380 s; B spread traffic that reaches the threshold only in a wider window -> no ban (prompt and late); C a burst split across two consecutive batches -> exactly one signal, and the next cycle re-reading the same object -> none (D8 judged once); E edges: THRESHOLD-1 requests -> no ban, THRESHOLD over WINDOW+1 s -> no ban, THRESHOLD over exactly WINDOW -> ban (main's inclusive rule); L legit: 25 POSTs/60 s for 3 h, a crawler at 40 404s/300 s for 3 h, 150 distinct IPs each one below both thresholds -> no ban; K backlog older than the lookback -> no ban. Non-vacuity: BEC_SUBJECT_LIB=<origin/main lib> fails A(late) and C for both rules. Hermetic fixtures, documentation IPs, in-memory verdict via the batch-signal file; no traffic, no firewall change."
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
FAILS=0; fail() { echo "FAIL: $*"; FAILS=$(( FAILS + 1 )); }; pass() { echo "PASS $*"; }
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp:?}"' EXIT
# In-memory unit test: reserved documentation IPs, no traffic, no firewall change.
export NFTBAN_DATA_DIR="$tmp/data" BOTSCAN_PATTERNS_DIR="$tmp/patterns" \
       BOTSCAN_STATE_FILE="$tmp/s.db" BOTSCAN_LOG_FILE="$tmp/b.log" \
       BOTSCAN_BATCH_SIGNAL_FILE="$tmp/sig.jsonl" BOTSCAN_BATCH_SIGNAL_MODE=true \
       NFTBAN_CONFIG_DIR="$tmp/noetc" BOTSCAN_SPOOL_DIR="$tmp/spool" \
       BOTSCAN_ENABLED=true BOTSCAN_404_TRACKING=true BOTSCAN_VERIFY_CRAWLERS=false \
       BOTSCAN_ENDPOINT_FLOOD_ENABLED=true
mkdir -p "$NFTBAN_DATA_DIR/botscan" "$BOTSCAN_PATTERNS_DIR" "$BOTSCAN_SPOOL_DIR"
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/core/nftban_botscan.sh"; nftban_botscan_load_config
# Thresholds and windows are the shipped ones (byte-identical to v1.239.0).
[[ "$BOTSCAN_ENDPOINT_FLOOD_THRESHOLD/$BOTSCAN_ENDPOINT_FLOOD_WINDOW/$BOTSCAN_404_THRESHOLD/$BOTSCAN_404_WINDOW" == 30/60/50/300 ]] \
    || { echo "NOT_EXECUTED: shipped defaults changed: $BOTSCAN_ENDPOINT_FLOOD_THRESHOLD/$BOTSCAN_ENDPOINT_FLOOD_WINDOW/$BOTSCAN_404_THRESHOLD/$BOTSCAN_404_WINDOW" >&2; exit 2; }

T=1796333865          # a collector batch time (03/Dec/2026:21:37:45 +0000)
PROC_NOW="$T"
nftban_timestamp_unix() { echo "$PROC_NOW"; }
MARK='#NFTBAN-BATCH ts='
OBJ="$BOTSCAN_SPOOL_DIR/_var_log_httpd_access_log"

# EL9 httpd (Rocky 9, LogFormat "combined") lines. ep: the RC arm's request
# (curl -X POST /xmlrpc.php on a host without xmlrpc.php -> 404); 404: a GET to a missing page.
fmt() { LC_ALL=C date -u -d "@$1" '+%d/%b/%Y:%H:%M:%S +0000'; }
ln_ep()  { printf '%s - - [%s] "POST /xmlrpc.php HTTP/1.1" %s 196 "-" "curl/7.76.1"\n' "$2" "$(fmt "$1")" "${EPST:-404}"; }
ln_404() { printf '%s - - [%s] "GET /nf%s.php HTTP/1.1" 404 196 "-" "curl/7.76.1"\n' "$2" "$(fmt "$1")" "$1$RANDOM"; }
# times <start> <n> <span>: n request times spread evenly over span seconds (integer)
times() { local s="$1" n="$2" span="$3" i; for (( i=0; i<n; i++ )); do echo $(( s + (n > 1 ? i * span / (n - 1) : 0) )); done; }

# signals <ip> <processor-now> [keep-runstate]: one processor cycle over $OBJ -> number of signals for <ip>
signals() {
    PROC_NOW="$2"
    rm -f "$NFTBAN_DATA_DIR/botscan/404-rotate"
    [[ "${3:-}" == keep ]] || rm -f "$NFTBAN_DATA_DIR/botscan/runstate.json"
    : > "$BOTSCAN_BATCH_SIGNAL_FILE"; : > "$BOTSCAN_LOG_FILE"
    nftban_botscan_init_state
    nftban_botscan_count_404_tail 0 0 "$OBJ"
    nftban_botscan_analyze >/dev/null 2>&1 || true
    grep -c "\"ip\":\"$1\"" "$BOTSCAN_BATCH_SIGNAL_FILE" 2>/dev/null || true
}
all_signals() { grep -c '"ip":' "$BOTSCAN_BATCH_SIGNAL_FILE" 2>/dev/null || true; }
# one_batch <kind> <ip> <batch-ts> <epoch>...: $OBJ = one collector batch
one_batch() { local k="$1" ip="$2" b="$3" e; shift 3
    { printf '%s%s\n' "$MARK" "$b"; for e in "$@"; do "ln_$k" "$e" "$ip"; done; } > "$OBJ"; touch -d "@$b" "$OBJ"; }
expect() { # <name> <want> <got>
    if [[ "$2" == "$3" ]]; then pass "$1: $3"; else fail "$1: expected $2, got $3"; fi; }

for R in ep 404; do
    if [[ $R == ep ]]; then N=30; W=60; lbl="endpoint POST /xmlrpc.php (30/60 s)"; else N=50; W=300; lbl="404 (50/300 s)"; fi
    echo "=== rule: $lbl ==="
    if [[ $R == ep ]]; then ip=198.51.100.30; else ip=198.51.100.40; fi
    # A — late genuine burst (N+10 requests in N/10 s): same verdict collected +10 s and +380 s.
    for d in 10 380; do
        mapfile -t ev < <(times $(( T - d - N / 10 )) $(( N + 10 )) $(( N / 10 ))); one_batch "$R" "$ip" "$T" "${ev[@]}"
        expect "$R A burst collected +${d}s (processor +0 s)" 1 "$(signals "$ip" "$T")"
        expect "$R A burst collected +${d}s (processor +600 s)" 1 "$(signals "$ip" $(( T + 600 )))"
    done
    # B — spread: reaches N only in a window wider than W (no W-second span holds N). Prompt + late.
    if [[ $R == ep ]]; then sp=(40 117); else sp=(55 340); fi   # max in any W: ep 21 (<30), 404 48 (<50)
    for d in 0 380; do
        mapfile -t ev < <(times $(( T - d - sp[1] )) "${sp[0]}" "${sp[1]}"); one_batch "$R" "$ip" "$T" "${ev[@]}"
        expect "$R B ${sp[0]} spread over ${sp[1]}s, collected +${d}s" 0 "$(signals "$ip" "$T")"
    done
    # C — burst across the boundary of two consecutive batches in one object (T1, T2 = T1 + 300):
    # half before T1 (batch 1), half after T1 (batch 2); together N+10 in N/10 s.
    T1=$(( T - 300 )); h=$(( (N + 10) / 2 ))
    { printf '%s%s\n' "$MARK" "$T1"; for e in $(times $(( T1 - N / 20 )) "$h" $(( N / 20 ))); do "ln_$R" "$e" "$ip"; done
      printf '%s%s\n' "$MARK" "$T";  for e in $(times $(( T1 + 1 )) "$h" $(( N / 20 ))); do "ln_$R" "$e" "$ip"; done; } > "$OBJ"
    touch -d "@$T" "$OBJ"
    rm -f "$NFTBAN_DATA_DIR/botscan/runstate.json"
    c1="$(signals "$ip" $(( T + 600 )) keep)"
    nftban_botscan_record_runstate ts="$(( T + 600 ))" dur=5 health_state=OK_SCANNED_NO_BOTS >/dev/null 2>&1
    c2="$(signals "$ip" $(( T + 1200 )) keep)"; rm -f "$NFTBAN_DATA_DIR/botscan/runstate.json"
    expect "$R C split burst: cycle 1 signals" 1 "$c1"
    expect "$R C same object re-read by the next cycle (judged once): signals" 0 "$c2"
    # E — edges, collected late (+200 s): N-1 in 1 s; N over W+1 s; N over exactly W.
    mapfile -t ev < <(times $(( T - 201 )) $(( N - 1 )) 1);  one_batch "$R" "$ip" "$T" "${ev[@]}"
    expect "$R E $(( N - 1 )) requests (one below threshold) in 1 s" 0 "$(signals "$ip" "$T")"
    mapfile -t ev < <(times $(( T - 200 - W - 1 )) "$N" $(( W + 1 )) | sort -n | uniq); one_batch "$R" "$ip" "$T" "${ev[@]}"
    expect "$R E $N requests over $(( W + 1 )) s" 0 "$(signals "$ip" "$T")"
    mapfile -t ev < <(echo $(( T - 200 - W )); times $(( T - 200 - W + 1 )) $(( N - 2 )) $(( W - 2 )); echo $(( T - 200 ))); one_batch "$R" "$ip" "$T" "${ev[@]}"
    expect "$R E $N requests over exactly $W s (main's inclusive rule)" 1 "$(signals "$ip" "$T")"
    # K — backlog older than the lookback (W + 2 x 390 s): no ban.
    mapfile -t ev < <(times $(( T - W - 800 - N / 10 )) $(( N + 10 )) $(( N / 10 ))); one_batch "$R" "$ip" "$T" "${ev[@]}"
    expect "$R K burst $(( W + 800 )) s before the batch (beyond the lookback)" 0 "$(signals "$ip" "$T")"
done

echo "=== legit traffic (no ban, batches every 300 s, each collected up to 380 s late) ==="
# L1 — steady heavy xmlrpc (Jetpack-like): 25 POSTs per 60 s for 3 h. L2 — a crawler: 40 404s
# per 300 s for 3 h. Batches every 300 s; the processor judges the whole object. Legit xmlrpc
# answers 200 (a 404 POST would also count toward the 404 rule).
EPST=200
L0=$(( T - 10800 ))
{ for (( b = L0 + 300; b <= T; b += 300 )); do
      printf '%s%s\n' "$MARK" $(( b + 80 < T ? b + 80 : T ))
      for (( s = b - 300; s < b; s += 60 )); do for e in $(times "$s" 25 57); do ln_ep "$e" 198.51.100.50; done; done
      for e in $(times $(( b - 300 )) 40 292); do ln_404 "$e" 198.51.100.51; done
  done; } > "$OBJ"
touch -d "@$T" "$OBJ"
signals 198.51.100.50 "$T" >/dev/null
# Non-vacuity: the legit lines were parsed and counted (they reached the rules, and stayed below).
(( ${_BOTSCAN_IP_ENDPOINT_COUNT[198.51.100.50|xmlrpc.php]:-0} >= 25 && ${_BOTSCAN_IP_404_COUNT[198.51.100.51]:-0} >= 40 )) \
    && pass "L1/L2 lines counted (endpoint ${_BOTSCAN_IP_ENDPOINT_COUNT[198.51.100.50|xmlrpc.php]}, 404 ${_BOTSCAN_IP_404_COUNT[198.51.100.51]})" \
    || fail "L1/L2 lines not counted (vacuous)"
expect "L1 25 POST/60 s for 3 h + L2 crawler 40 404/300 s for 3 h: signals" 0 "$(all_signals)"
# L3 — 150 distinct IPs, each N-1 of both kinds within its window, collected 200 s late.
{ printf '%s%s\n' "$MARK" "$T"
  for i in $(seq 1 150); do a="203.0.113.$i"
      for e in $(times $(( T - 230 )) 29 10); do ln_ep "$e" "$a"; done
      for e in $(times $(( T - 260 )) 49 40); do ln_404 "$e" "$a"; done
  done; } > "$OBJ"
touch -d "@$T" "$OBJ"
signals 203.0.113.1 "$T" >/dev/null
expect "L3 150 IPs each one below both thresholds: signals" 0 "$(all_signals)"

[[ $FAILS -eq 0 ]] || { echo "FAILED: $FAILS check(s)"; exit 1; }
echo "ALL PASS"
