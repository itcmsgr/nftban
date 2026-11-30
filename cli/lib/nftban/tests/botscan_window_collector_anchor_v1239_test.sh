#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239 - BotScan 404/endpoint window anchored at the collector batch time
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_window_collector_anchor_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BOTSCAN-404-ENDPOINT-TAIL-ANCHORED-AT-PROCESSOR-NOW (owner D8): a spool object's 404 (300 s) and endpoint (60 s) windows are measured from the collector batch time (the #NFTBAN-BATCH ts= marker the collector writes before each batch; object mtime for an object without markers), not the processor run time. Delayed delivery (processor runs 600 s after the collector batch) preserves the verdict, for objects with and without markers: A1/A3 a genuine burst still qualifies; A2/A4 requests spread too far apart still do not qualify (no widening); A5 a burst in the OLDER of two batches in one object qualifies; A6 a batch already judged by the previous cycle (run-state last_run_ts - last_duration_sec) is not judged again when an unreaped object is re-read. Hermetic fixtures, documentation IPs, in-memory verdict via the batch-signal file."
#
# meta:inventory.files="botscan_window_collector_anchor_v1239_test.sh"
# meta:inventory.binaries="bash,date,touch,grep,tail,stat,jq"
# meta:inventory.env_vars="NFTBAN_DATA_DIR,BOTSCAN_SPOOL_DIR,BOTSCAN_BATCH_SIGNAL_FILE,BOTSCAN_BATCH_SIGNAL_MODE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="botscan_window_collector_anchor_v1239_test"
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
NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"; export NFTBAN_LIB_DIR
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# In-memory unit test: reserved documentation IPs, no traffic, no firewall change.
export NFTBAN_DATA_DIR="$tmp/data" BOTSCAN_PATTERNS_DIR="$tmp/patterns" \
       BOTSCAN_STATE_FILE="$tmp/s.db" BOTSCAN_LOG_FILE="$tmp/b.log" \
       BOTSCAN_BATCH_SIGNAL_FILE="$tmp/sig.jsonl" BOTSCAN_BATCH_SIGNAL_MODE=true \
       NFTBAN_CONFIG_DIR="$tmp/noetc" BOTSCAN_SPOOL_DIR="$tmp/spool" \
       BOTSCAN_ENABLED=true BOTSCAN_404_TRACKING=true BOTSCAN_VERIFY_CRAWLERS=false \
       BOTSCAN_404_THRESHOLD=50 BOTSCAN_404_WINDOW=300 \
       BOTSCAN_ENDPOINT_FLOOD_ENABLED=true BOTSCAN_ENDPOINT_FLOOD_THRESHOLD=30 \
       BOTSCAN_ENDPOINT_FLOOD_WINDOW=60
mkdir -p "$NFTBAN_DATA_DIR/botscan" "$BOTSCAN_PATTERNS_DIR" "$BOTSCAN_SPOOL_DIR"
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/core/nftban_botscan.sh"; nftban_botscan_load_config

T=1781431200          # collector batch time = 14/Jun/2026:10:00:00 +0000 (spool object mtime)
DELAY=600             # processor runs 10 min later: larger than both windows (300 s, 60 s)
PROC_NOW="$T"
nftban_timestamp_unix() { echo "$PROC_NOW"; }

# line <epoch> <ip> <method> <url> <status> — one combined-log line at its own request time
line() { printf '%s - - [%s] "%s %s HTTP/1.1" %s 350 "-" "Mozilla/5.0"\n' \
    "$2" "$(LC_ALL=C date -u -d "@$1" '+%d/%b/%Y:%H:%M:%S +0000')" "$3" "$4" "$5"; }

# verdict <spool-object> <ip> <processor-now> -> prints "qualifies" or "not-qualifying"
verdict() {
    PROC_NOW="$3"
    rm -f "$NFTBAN_DATA_DIR/botscan/404-rotate"; : > "$BOTSCAN_BATCH_SIGNAL_FILE"; : > "$BOTSCAN_LOG_FILE"
    nftban_botscan_init_state
    nftban_botscan_count_404_tail 0 0 "$1"
    nftban_botscan_analyze >/dev/null 2>&1 || true
    if grep -q "\"ip\":\"$2\"" "$BOTSCAN_BATCH_SIGNAL_FILE" 2>/dev/null; then echo qualifies; else echo not-qualifying; fi
}

MARK='#NFTBAN-BATCH ts='   # collector batch marker (cli/sbin/nftban-botscan-collector, v1.239)

# arm <name> <object> <ip> <expected> — same object, no delay vs delayed delivery, in both
# forms: with the collector's batch marker (current collector) and without it (an object
# written by an older collector: mtime fallback).
arm() {
    local form obj v0 vd
    for form in marker no-marker; do
        obj="$2.$form"
        if [[ "$form" == marker ]]; then { printf '%s%s\n' "$MARK" "$T"; cat "$2"; } > "$obj"; else cp "$2" "$obj"; fi
        touch -d "@$T" "$obj"
        v0="$(verdict "$obj" "$3" "$T")"
        vd="$(verdict "$obj" "$3" "$(( T + DELAY ))")"
        [[ "$v0" == "$4" ]] || fail "$1 [$form]: no-delay verdict '$v0' != expected '$4' (fixture wrong)"
        [[ "$vd" == "$v0" ]] || fail "$1 [$form]: delayed delivery (+${DELAY}s) changed the verdict: '$v0' -> '$vd'"
        echo "PASS $1 [$form]: no-delay=$v0 delayed(+${DELAY}s)=$vd"
    done
    rm -f "$2"
}

# A1 — 404 GENUINE burst: 55 x 404 over 54 s (<= 300 s, >= 50), ending 10 s before the batch.
f="$BOTSCAN_SPOOL_DIR/_var_log_a1.log"
for i in $(seq 0 54); do line $(( T - 64 + i )) 198.51.100.21 GET "/m$i.php" 404; done > "$f"
arm "A1 404 burst" "$f" 198.51.100.21 qualifies

# A2 — 404 SPREAD: 55 x 404 at 10 s spacing (540 s span) -> at most 31 inside any 300 s window (< 50).
f="$BOTSCAN_SPOOL_DIR/_var_log_a2.log"
for i in $(seq 0 54); do line $(( T - 540 + i * 10 )) 198.51.100.22 GET "/m$i.php" 404; done > "$f"
arm "A2 404 spread" "$f" 198.51.100.22 not-qualifying

# A3 — endpoint GENUINE burst: 40 x POST /xmlrpc.php over 39 s (<= 60 s, >= 30).
f="$BOTSCAN_SPOOL_DIR/_var_log_a3.log"
for i in $(seq 0 39); do line $(( T - 45 + i )) 198.51.100.23 POST /xmlrpc.php 200; done > "$f"
arm "A3 endpoint burst" "$f" 198.51.100.23 qualifies

# A4 — endpoint SPREAD: 40 x POST at 3 s spacing (117 s span) -> at most 21 inside any 60 s window (< 30).
f="$BOTSCAN_SPOOL_DIR/_var_log_a4.log"
for i in $(seq 0 39); do line $(( T - 117 + i * 3 )) 198.51.100.24 POST /xmlrpc.php 200; done > "$f"
arm "A4 endpoint spread" "$f" 198.51.100.24 not-qualifying

# A5 — TWO batches in one object (collector every 5 min, processor every 10 min): batch 1 at
# T1 carries a genuine 404 burst, batch 2 at T2 = T1 + 300 carries ordinary 200 lines; the
# object's mtime is T2. Processor at T2 + 600: the burst in the OLDER batch is measured from
# T1 and qualifies (with an mtime-only anchor it is measured from T2 and is classified old).
T1=$T T2=$(( T + 300 ))
f="$BOTSCAN_SPOOL_DIR/_var_log_a5.log"
{ printf '%s%s\n' "$MARK" "$T1"
  for i in $(seq 0 54); do line $(( T1 - 64 + i )) 198.51.100.25 GET "/m$i.php" 404; done
  printf '%s%s\n' "$MARK" "$T2"
  for i in $(seq 0 4); do line $(( T2 - 30 + i )) 203.0.113.50 GET /index.html 200; done
} > "$f"
touch -d "@$T2" "$f"
v0="$(verdict "$f" 198.51.100.25 "$T2")"
vd="$(verdict "$f" 198.51.100.25 "$(( T2 + DELAY ))")"
[[ "$v0" == qualifies ]] || fail "A5: processor at T2 (next batch, no extra delay): older-batch burst '$v0'"
[[ "$vd" == qualifies ]] || fail "A5: burst in the older batch lost under delayed delivery ('$vd')"
echo "PASS A5 two batches: older-batch burst no-delay=$v0 delayed(+${DELAY}s)=$vd"

# A6 — JUDGED ONCE: an object that is NOT reaped is re-read by the tail next cycle. Cycle 1
# (processor at T + 600, no previous cycle) qualifies the burst; the cycle is recorded through
# the real run-state writer; cycle 2 (T + 1200) re-reads the same object and must NOT qualify
# the same batch again (its marker ts T <= the previous cycle's start).
command -v jq >/dev/null 2>&1 || fail "A6 needs jq (the run-state reader)"
f="$BOTSCAN_SPOOL_DIR/_var_log_a6.log"
{ printf '%s%s\n' "$MARK" "$T"
  for i in $(seq 0 54); do line $(( T - 64 + i )) 198.51.100.26 GET "/m$i.php" 404; done; } > "$f"
touch -d "@$T" "$f"
rs="$NFTBAN_DATA_DIR/botscan/runstate.json"; rm -f "$rs"
v1="$(verdict "$f" 198.51.100.26 "$(( T + DELAY ))")"
nftban_botscan_record_runstate ts="$(( T + DELAY ))" dur=5 health_state=OK_SCANNED_NO_BOTS >/dev/null 2>&1
[[ -s "$rs" ]] || fail "A6: run-state writer did not record cycle 1"
v2="$(verdict "$f" 198.51.100.26 "$(( T + 2 * DELAY ))")"
rm -f "$rs"
[[ "$v1" == qualifies ]] || fail "A6: cycle 1 must qualify the burst (got '$v1')"
[[ "$v2" == not-qualifying ]] || fail "A6: cycle 2 re-judged an already-judged batch (duplicate: '$v2')"
echo "PASS A6 judged once: cycle1=$v1 cycle2(same unreaped object)=$v2"

# Scope: a DIRECT (non-spool) log keeps the processor run time as its reference, even if it
# contains a marker-shaped line.
mkdir -p "$tmp/direct"
{ printf '%s%s\n' "$MARK" "$T"; for i in $(seq 0 54); do line $(( T - 64 + i )) 198.51.100.21 GET "/m$i.php" 404; done; } > "$tmp/direct/access.log"
touch -d "@$T" "$tmp/direct/access.log"
v="$(verdict "$tmp/direct/access.log" 198.51.100.21 "$(( T + DELAY ))")"
[[ "$v" == "not-qualifying" ]] || fail "scope: direct log must stay anchored at processor now (got '$v')"
echo "PASS scope: direct (non-spool) log still measured from the processor run time"

echo "ALL PASS: botscan windows anchored at the collector batch time (owner D8)"
