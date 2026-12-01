#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239 - `nftban portscan stats`: bounded read, real source, no false zeros
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_stats_truth_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-PORTSCAN-STATS-FALSE-ZEROS-AND-UNBOUNDED-HANG: `nftban portscan stats` read portscan/stats.json (no writer -> All Time always 0), matched ^YYYY-MM-DD against portscan.log ('[date]' module messages -> 24h always 0) and forked echo|grep|head per line (hang on a busy host). The REAL cli/cmd_portscan.sh is driven with a stub core module in a temp sandbox (in-memory files only, documentation IPs, no traffic/firewall change). S1 200k-line logs -> returns within 20 s; S2 no stats.json -> all-time and detections 'unavailable', never 0; S3 complete 24 h read with no PortScan bans -> '0 ... (complete read)', JSON last_24h 0; S4 complete 24 h with bans (incl. bans.log.1) -> the count from bans.log source portscan status BANNED only, JSON last_24h; S5 only part of the day observed -> observed count + interval, 24 h total unavailable, JSON last_24h null + observed_count/from/to + reason; S6 no bans.log -> unavailable, JSON null + reason."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,mktemp,awk,date,timeout"
# meta:inventory.files="cli/lib/nftban/cli/cmd_portscan.sh"
# meta:inventory.binaries="bash,mktemp,awk,date,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,TZ"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_stats_truth_v1239_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan"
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
SUBJECT="$SCRIPT_DIR/../cli/cmd_portscan.sh"
FAIL=0
pass(){ echo "  PASS  $1"; }
fail(){ echo "  FAIL  $1"; FAIL=1; }
export TZ=UTC

echo "=== portscan stats truth (v1.239) ==="
[[ -f "$SUBJECT" ]] || { echo "  SUBJECT_NOT_FOUND: $SUBJECT"; exit 1; }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/lib/core"
: > "$SB/lib/core/nftban_portscan.sh"   # stub core module: stats needs nothing from it
NOW=$(date +%s)
ts(){ date -d "@$((NOW - $1))" '+%Y-%m-%d|%H:%M:%S'; }   # <seconds ago> -> DATE|TIME
# banline <seconds ago> <source> <ip> <status>  (internal/banlog format, 10 fields)
banline(){ printf '%s|%s|%s|UNK|%s|reason|id|3600|temp\n' "$(ts "$1")" "$2" "$3" "$4"; }

# run <logdir> [--json]: the REAL command, called in an || context like the router.
run() {
    local logdir="$1"; shift
    NFTBAN_LIB_DIR="$SB/lib" NFTBAN_LOG_DIR="$logdir" NFTBAN_DATA_DIR="$SB/data" \
        timeout 20 bash -c '
        source "$1" >/dev/null 2>&1 || { echo "SOURCE_FAILED"; exit 99; }
        shift; rc=0; nftban_cmd_portscan stats "$@" || rc=$?
        echo "RC=$rc"' _ "$SUBJECT" "$@" 2>&1
    echo "EXIT=$?"
}
flat(){ printf '%s' "${1//$'\n'/ | }"; }

# --- S1: production-sized logs (200k lines each) -> bounded, returns in time ---------------
L1="$SB/s1"; mkdir -p "$L1"
awk -v n=200000 'BEGIN { for (i = 0; i < n; i++) printf "2026-11-30 10:00:00 [PORTSCAN] [INFO] detected banned line %d\n", i }' > "$L1/portscan.log"
{ banline 172800 login 192.0.2.1 BANNED
  awk -v n=200000 -v d="$(ts 3600)" 'BEGIN { for (i = 0; i < n; i++) printf "%s|login|198.51.100.%d|UNK|BANNED|r|id|3600|temp\n", d, i % 250 }'
  banline 60 portscan 203.0.113.7 BANNED; } > "$L1/bans.log"
t0=$(date +%s); out="$(run "$L1")"; t1=$(date +%s)
if [[ "$out" == *"EXIT=0"* && "$out" == *"RC=0"* && $((t1 - t0)) -le 15 ]]; then
    pass "S1 200k-line logs: stats returned in $((t1 - t0)) s"
else
    fail "S1 200k-line logs: $((t1 - t0)) s, '$(flat "${out: -300}")'"
fi
# 200001 lines of bans.log read; the cut leaves the 2-day-old line out -> the read starts 1 h ago
[[ "$out" == *"PortScan bans observed:      1 since"* && "$out" == *"24 h total:   unavailable (only"* ]] \
    && pass "S1 capped read reported as a partial interval (observed 1), 24 h total unavailable" \
    || fail "S1 capped read: '$(flat "$out")'"

# --- S2: no stats.json -> all-time / detections are unavailable, never 0 ----------------
L2="$SB/s2"; mkdir -p "$L2"
{ banline 172800 login 192.0.2.2 BANNED; banline 600 portscan 203.0.113.8 BANNED; } > "$L2/bans.log"
out="$(run "$L2")"
if [[ "$out" == *"All-time totals:             unavailable ("* && "$out" == *"Scans detected:              unavailable ("* \
      && "$out" != *"(Total): 0"* ]]; then
    pass "S2 no stats.json: all-time totals and detections 'unavailable', no 0"
else
    fail "S2 no stats.json: '$(flat "$out")'"
fi

# --- S3: complete 24 h read with no PortScan bans -> 0 (complete read) -------------------
L3="$SB/s3"; mkdir -p "$L3"
{ banline 172800 portscan 192.0.2.3 BANNED      # older than 24 h: proves the window is covered
  banline 7200 login 198.51.100.3 BANNED
  banline 3600 portscan 203.0.113.3 UNBANNED; } > "$L3/bans.log"
out="$(run "$L3")"
[[ "$out" == *"PortScan bans, last 24 h:    0 in the last 24 h (complete read)"* ]] \
    && pass "S3 complete 24 h, no PortScan bans -> '0 in the last 24 h (complete read)'" \
    || fail "S3 text: '$(flat "$out")'"
out="$(run "$L3" --json)"
[[ "$out" == *'"last_24h":0,'* && "$out" == *'"reason":null'* ]] \
    && pass "S3 --json: last_24h 0, reason null" || fail "S3 --json: '$(flat "$out")'"

# --- S4: complete 24 h with PortScan bans (one in bans.log.1) -> the count ---------------
L4="$SB/s4"; mkdir -p "$L4"
{ banline 172800 portscan 192.0.2.4 BANNED      # older than 24 h: not counted
  banline 50000 portscan 203.0.113.41 BANNED; } > "$L4/bans.log.1"
{ banline 7200 portscan 203.0.113.42 BANNED
  banline 3600 portscan 2001:db8::43 BANNED
  banline 3000 portscan 203.0.113.42 UNBANNED   # not a ban
  banline 1800 login 198.51.100.44 BANNED       # other source
  banline 900 ddos 198.51.100.45 BANNED; } > "$L4/bans.log"
out="$(run "$L4")"
[[ "$out" == *"PortScan bans, last 24 h:    3 in the last 24 h (complete read)"* && "$out" == *"Last PortScan ban:           $(ts 3600 | tr '|' ' ')"* ]] \
    && pass "S4 complete 24 h: 3 PortScan bans from bans.log(.1), last ban time shown" \
    || fail "S4 text: '$(flat "$out")'"
out="$(run "$L4" --json)"
[[ "$out" == *'"last_24h":3,'* && "$out" == *'"observed_count":3,'* ]] \
    && pass "S4 --json: last_24h 3" || fail "S4 --json: '$(flat "$out")'"

# --- S5: only part of the day observed -> observed count + interval; 24 h unavailable ----
L5="$SB/s5"; mkdir -p "$L5"
{ banline 7200 portscan 203.0.113.51 BANNED      # the log starts 2 h ago (rotated / new host)
  banline 3600 portscan 203.0.113.52 BANNED
  banline 600 login 198.51.100.53 BANNED; } > "$L5/bans.log"
from="$(ts 7200 | tr '|' ' ')"
out="$(run "$L5")"
if [[ "$out" == *"PortScan bans observed:      2 since $from (partial: 2.0 h observed"* \
      && "$out" == *"PortScan bans, 24 h total:   unavailable (only 2.0 h observed)"* \
      && "$out" != *"last 24 h:    "* ]]; then
    pass "S5 partial day: '2 since $from (partial: 2.0 h observed)' + 24 h total unavailable"
else
    fail "S5 text: '$(flat "$out")'"
fi
out="$(run "$L5" --json)"
if [[ "$out" == *'"last_24h":null,'* && "$out" == *'"observed_count":2,'* \
      && "$out" == *"\"observed_from\":\"$from\","* && "$out" == *'"observed_to":"'* \
      && "$out" == *'"reason":"only 2.0 h observed'* ]]; then
    pass "S5 --json: last_24h null + observed_count/from/to + reason"
else
    fail "S5 --json: '$(flat "$out")'"
fi

# --- S6: no bans.log -> unavailable, JSON null + reason -----------------------------------
L6="$SB/s6"; mkdir -p "$L6"
out="$(run "$L6")"
[[ "$out" == *"PortScan bans, last 24 h:    unavailable (ban log not found"* ]] \
    && pass "S6 no bans.log: 'unavailable (ban log not found ...)'" || fail "S6 text: '$(flat "$out")'"
out="$(run "$L6" --json)"
[[ "$out" == *'"last_24h":null,'* && "$out" == *'"reason":"ban log not found'* && "$out" == *'"blocked_total":null'* ]] \
    && pass "S6 --json: last_24h null + reason, blocked_total null" || fail "S6 --json: '$(flat "$out")'"

echo ""
if (( FAIL )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
