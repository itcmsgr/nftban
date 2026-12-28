#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - BotScan: a quiet scan is not a blind scan
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_quiet_cycle_truth_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-BOTSCAN-QUIET-CYCLE-REPORTED-AS-INPUT-BLIND-COVERAGE-DEGRADED. Runs the REAL collector and the REAL scanner script as child processes on sandbox logs and checks the recorded state and the text of the readers: no new lines, only harmless lines, findings, configured log missing, log not readable, log in a foreign format, scan stopped at its time limit. The first three are not degraded; each of the others is, with cause, effect and next action. Lines read, left after the prefilter and examined are three numbers. A block of only harmless lines must not end the read of a log. A run-state of an older version is never shown as healthy. Alert mode writes no ban signal."
#
# meta:inventory.files="cli/sbin/nftban-botscan-collector,cli/sbin/nftban-botscan-processor,cli/lib/nftban/core/nftban_botscan.sh,cli/lib/nftban/core/nftban_botscan_adaptive.sh"
# meta:inventory.binaries="bash,jq,grep,awk,stat"
# meta:inventory.env_vars="NFTBAN_DATA_DIR,BOTSCAN_SPOOL_DIR,NFTBAN_BOTSCAN_COLLECTOR_ALLOW_ROOTS,HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_quiet_cycle_truth_v1242_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-reporting"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq missing" >&2; exit 2; }
[[ "$(id -u)" -ne 0 ]] || { echo "NOT_EXECUTED: file modes do not stop root; run as a normal user" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ -- $2}"; }
eq(){ if [[ "$1" == "$2" ]]; then ok "$3"; else no "$3" "want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then ok "$3"; else no "$3" "'$2' not in: $1"; fi; }
W=$(mktemp -d); trap 'chmod -R u+rwX "${W:?}" 2>/dev/null; rm -rf "${W:?}"' EXIT

# A private copy of the subject whose fixed web log paths point into the sandbox: the web log of this host
# (the CI image has one) is never read next to the test logs. Nothing else differs from the subject.
mkdir -p "$W/repo"; cp -r "$REPO/cli" "$W/repo/cli"; REPO="$W/repo"; LIB="$REPO/cli/lib/nftban"
sed -i "s#'/var/log/\(nginx\|httpd\|apache2\)/#'$W/hostlogs/\1/#g" "$LIB/lib/nftban_http_logs.sh"
if grep -qE "'/var/log/(nginx|httpd|apache2)/" "$LIB/lib/nftban_http_logs.sh" || ! grep -q "'$W/hostlogs/nginx/" "$LIB/lib/nftban_http_logs.sh"; then
    echo "NOT_EXECUTED: the web log paths of the copy were not redirected" >&2; exit 2
fi

# In-memory unit test: reserved documentation IPs, no traffic, no firewall change.
mkdir -p "$W/bin"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/systemctl"
# The Go prefilter helper is not built in every test job. Same contract: --check, --filter FILE.
cat > "$W/bin/nftban-botscan-matcher" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    --check) echo "matcher: test stand-in" ;;
    --filter)
        [[ -n "${STUB_SLEEP:-}" ]] && sleep "$STUB_SLEEP"
        if [[ ! -s "$2.good" ]]; then
            while IFS= read -r p; do
                rc=0; grep -E -e "$p" </dev/null >/dev/null 2>&1 || rc=$?
                [[ "$rc" -le 1 ]] && printf '%s\n' "$p"
            done < "$2" > "$2.good"
        fi
        LC_ALL=C grep -aE -f "$2.good" || true ;;
esac
STUB
chmod 0755 "$W/bin/systemctl" "$W/bin/nftban-botscan-matcher"

new(){ # <name>: a fresh host
    SB="$W/$1"; LOGS="$SB/logs"; RS="$SB/data/botscan/runstate.json"; PATHS="$LOGS/*.log"
    mkdir -p "$LOGS" "$SB/etc/conf.d/botscan" "$SB/data/botscan/spool" "$SB/data/state" "$SB/log" "$SB/tmp"
    CONF=""; conf
}
conf(){ printf 'BOTSCAN_ENABLED="true"\nBOTSCAN_ACTION_MODE="alert"\nBOTSCAN_VERIFY_CRAWLERS="false"\nBOTSCAN_LOG_PATHS="%s"\n%s\n' "$PATHS" "$CONF" > "$SB/etc/conf.d/botscan/main.conf"; }
env_run(){
    env NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LOG_DIR="$SB/log" TMPDIR="$SB/tmp" \
        BOTSCAN_SPOOL_DIR="$SB/data/botscan/spool" BOTSCAN_SPOOL_STATUS_FILE="$SB/data/botscan/spool.status" \
        BOTSCAN_SCAN_LOCK_FILE="$SB/lock" NFTBAN_BOTSCAN_COLLECTOR_OFFSET_DIR="$SB/data/collector" \
        NFTBAN_BOTSCAN_COLLECTOR_ALLOW_ROOTS="$LOGS" BOTSCAN_BATCH_SIGNAL_FILE="$SB/data/signals.jsonl" \
        BOTSCAN_LOG_NGINX="$SB/none" BOTSCAN_LOG_APACHE="$SB/none" BOTSCAN_LOG_APACHE_ALT="$SB/none" \
        PATH="$W/bin:$PATH" "$@"
}
collect(){ env_run BOTSCAN_LOG_PATHS="$PATHS" timeout 120 bash "$REPO/cli/sbin/nftban-botscan-collector" > "$SB/collect.out" 2>&1; }
scan(){ OUT="$(env_run "$@" timeout 170 bash "$REPO/cli/sbin/nftban-botscan-processor" 2>&1)"; printf '%s\n' "$OUT" > "$SB/scan.out"; }
# As on most servers: only the collector may read the logs. Case 10 is a server where the scanner
# account can read them too.
cycle(){ local f; collect; for f in "$LOGS"/*.log; do chmod 000 "$f"; done; scan "$@"; for f in "$LOGS"/*.log; do [[ "$f" == "${LOCKED:-}" ]] || chmod 644 "$f"; done; }
ts(){ LC_ALL=C date -u '+%d/%b/%Y:%H:%M:%S +0000'; }
harmless(){ local t; t="$(ts)"; awk -v n="$2" -v t="$t" 'BEGIN{for(i=1;i<=n;i++) printf "192.0.2.%d - - [%s] \"GET /page/%05d/ HTTP/1.1\" 200 512 \"-\" \"Mozilla/5.0 (X11; Linux x86_64) Chrome/131.0\"\n", 1+i%250, t, i}' >> "$1"; }
probes(){ local t i; t="$(ts)"; for ((i=1;i<=$2;i++)); do printf '198.51.100.7 - - [%s] "GET /.env?n=%d HTTP/1.1" 404 10 "-" "curl/8"\n' "$t" "$i" >> "$1"; done; }
rsv(){ jq -r "$1" "$RS" 2>/dev/null || echo "NO-RUNSTATE"; }
src(){ jq -r --arg n "$1" '[.sources[]? | select(.name | endswith($n)) | .state] | join(",")' "$RS" 2>/dev/null; }
status_text(){ env_run timeout 60 bash -c 'source "$1/core/nftban_botscan.sh" >/dev/null 2>&1; set +e; nftban_botscan_last_scan_text' _ "$LIB" 2>&1; }

# shellcheck source=cli/lib/nftban/tests/health_strict_harness.sh
source "$TEST_DIR/health_strict_harness.sh"
hs_init "$W" || { echo "NOT_EXECUTED: health harness: subject files missing" >&2; exit 2; }
health(){ NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" BOTSCAN_SPOOL_DIR="$SB/data/botscan/spool" HS_TIMER=active hs_call _hs_check_botscan 2>&1; }

locales=(C); while IFS= read -r l; do case "${l,,}" in el_gr.utf*|zh_cn.utf*|en_us.utf*) locales+=("$l") ;; esac; done < <(locale -a 2>/dev/null)
for loc in "${locales[@]}"; do
    export LC_ALL="$loc"
    echo "=== locale $loc: harmless, quiet, findings ==="
    new "a_$loc"; harmless "$LOGS/a.log" 20; harmless "$LOGS/b.log" 3; cycle
    eq "$(rsv .health_state)" OK_NEW_LINES_HARMLESS "$loc 1 new lines, all harmless: OK_NEW_LINES_HARMLESS"
    eq "$(rsv '"\(.lines_read_last) \(.lines_after_prefilter_last) \(.lines_examined_last)"')" "23 0 0" "$loc 1 read 23, after the prefilter 0, examined 0"
    eq "$(src a.log) $(src b.log)" "HARMLESS_ONLY HARMLESS_ONLY" "$loc 1 each source: HARMLESS_ONLY"
    h="$(health)"; eq "${h%%|*}" 0 "$loc 1 health check: OK"
    cycle
    eq "$(rsv .health_state)" OK_NO_NEW_INPUT "$loc 2 nothing new: OK_NO_NEW_INPUT"
    eq "$(src a.log) $(src b.log)" "NO_NEW_LINES NO_NEW_LINES" "$loc 2 each source: NO_NEW_LINES"
    eq "$(rsv .lines_read_last)" 0 "$loc 2 lines read: 0"
    harmless "$LOGS/a.log" 5; probes "$LOGS/a.log" 12; cycle
    eq "$(rsv .health_state)" OK_SCANNED_BOTS_FOUND "$loc 3 findings: OK_SCANNED_BOTS_FOUND"
    eq "$(src a.log) $(src b.log)" "FINDINGS NO_NEW_LINES" "$loc 3 a.log FINDINGS, b.log NO_NEW_LINES"
    eq "$(rsv '"\(.lines_read_last) \(.lines_after_prefilter_last) \(.lines_examined_last)"')" "17 12 12" "$loc 3 read 17, after the prefilter 12, examined 12"
    eq "$(rsv '"\(.lines_read_total) \(.lines_scanned_total) \(.lines_seen_total) \(.lines_prefiltered_total) \(.lines_prefiltered_status)"')" "40 12 12 28 MEASURED" "$loc 3 totals: read 40, scanned/seen keep their meaning (12), prefiltered 28"
    if [[ ! -s "$SB/data/signals.jsonl" ]]; then ok "$loc 3 alert mode: no ban signal written"; else no "$loc 3 alert mode wrote a ban signal"; fi
    has "$(status_text)" "read 17, left after the prefilter 12, examined 12" "$loc 3 botscan status names the three numbers"
done
export LC_ALL=C

echo "=== a block of only harmless lines does not end the read ==="
new block; CONF='BOTSCAN_SCAN_MAX_BYTES_PER_FILE="16384"'; conf
harmless "$LOGS/a.log" 1200; probes "$LOGS/a.log" 12; collect
SP="$(ls "$SB"/data/botscan/spool/*a.log)"; size=$(stat -c %s "$SP")
scan BOTSCAN_SPOOL_REAP=false
cur="$(cat "$SB"/data/botscan/proc-offsets/*a.log 2>/dev/null)"
eq "${cur#*:}" "$size" "4 one scan reads the log to its end ($size bytes, blocks of 16384 or less)"
eq "$(rsv .lines_examined_last)" 12 "4 the 12 probes behind the harmless lines are examined in the same scan"
eq "$(rsv .health_state)" OK_SCANNED_BOTS_FOUND "4 state: findings, not a growing backlog"

echo "=== configured log missing ==="
new missing; harmless "$LOGS/a.log" 3; PATHS="$LOGS/*.log $LOGS/gone/access.log"; conf; cycle
eq "$(rsv .health_state)" DEGRADED_SOURCE_MISSING "5 state"
eq "$(src gone/access.log) $(src a.log)" "MISSING HARMLESS_ONLY" "5 per source"
h="$(health)"; eq "${h%%|*}" 1 "5 health check: WARNING"
has "$h" "configured log not found: $LOGS/gone/access.log" "5 health names the cause"
has "$h" "requests to that site are not checked" "5 health names the effect"
has "$h" "correct BOTSCAN_LOG_PATHS" "5 health names the next action"
t="$(status_text)"; has "$t" "Next:" "5 botscan status: next action"; has "$t" "MISSING: $LOGS/gone/access.log" "5 botscan status: names the source"
rm "$LOGS/a.log"; PATHS="$LOGS/gone/access.log"; conf; rm -f "$SB/data/botscan/spool.status"; scan
eq "$(src gone/access.log)" MISSING "5b no collector record: still MISSING"
case "$(rsv .health_state)" in DEGRADED_*) ok "5b state is degraded" ;; *) no "5b state" "$(rsv .health_state)" ;; esac

echo "=== log not readable ==="
new unreadable; harmless "$LOGS/a.log" 3; harmless "$LOGS/b.log" 3; LOCKED="$LOGS/b.log"; chmod 000 "$LOCKED"; cycle
eq "$(rsv .health_state)" DEGRADED_SOURCE_UNREADABLE "6 state"
eq "$(src a.log) $(src b.log)" "HARMLESS_ONLY UNREADABLE" "6 per source"
cycle
eq "$(rsv .health_state)" DEGRADED_SOURCE_UNREADABLE "6 next scan, empty spool: not reported as recovered"
h="$(health)"; eq "${h%%|*}" 1 "6 health check: WARNING"; has "$h" "log not readable: $LOGS/b.log" "6 health names the log"
t="$(env_run timeout 60 bash -c 'source "$1/lib/env.sh"; source "$1/cli/cmd_botscan.sh"; set +e; _nftban_botscan_cmd_logs' _ "$LIB" 2>/dev/null)"
has "$t" "Verdict: DEGRADED: nftban-botscan-collector.service cannot read 1 of 2 log(s)" "6 botscan logs: verdict is not OK via the collector"
LOCKED=""; chmod 644 "$LOGS/b.log"; cycle
eq "$(rsv .health_state) $(src b.log)" "OK_NEW_LINES_HARMLESS HARMLESS_ONLY" "6 readable again and read: recovered"

echo "=== log in a foreign format ==="
new json
for i in 1 2 3; do printf '{"time":"2026-12-24T10:00:0%s","request":"GET /%s HTTP/1.1","status":200}\n' "$i" "$i" >> "$LOGS/j.log"; done; cycle
eq "$(rsv .health_state)" DEGRADED_INPUT_BLIND "7 lines read, none understood: DEGRADED_INPUT_BLIND"
has "$(health)" "log lines not understood" "7 health names the cause"

echo "=== lines with a date, fields in another order ==="
other(){ local t i; t="$(ts)"; for ((i=1;i<=$2;i++)); do printf '192.0.2.%d - - [%s] www.example.org "GET /.env?n=%d HTTP/1.1" 404 10 "-" "curl/8"\n' "$i" "$t" "$i" >> "$1"; done; }
new order; other "$LOGS/o.log" 6; harmless "$LOGS/a.log" 3; cycle
eq "$(rsv .health_state)" DEGRADED_INPUT_BLIND "7b none of its lines understood: DEGRADED_INPUT_BLIND"
eq "$(src o.log) $(src a.log)" "UNREADABLE HARMLESS_ONLY" "7b per source"
has "$OUT" "BOTSCAN_PARSE lines_not_understood=6" "7b the scan reports the number"
has "$(health)" "log lines not understood: $LOGS/o.log" "7b health names the log"
new onebad; harmless "$LOGS/a.log" 20; other "$LOGS/a.log" 1; cycle
eq "$(rsv .health_state) $(src a.log)" "OK_NEW_LINES_HARMLESS HARMLESS_ONLY" "7c one damaged line in a good log: not degraded"
has "$OUT" "BOTSCAN_PARSE lines_not_understood=1" "7c the line is reported"
new broken; t="$(ts)"; for i in 1 2 3; do printf '192.0.2.%d - - [%s] "" 400 0 "-" "-"\n' "$i" "$t" >> "$LOGS/a.log"; done; cycle
case "$(rsv .health_state)" in OK_*) ok "7d only empty requests: not degraded" ;; *) no "7d only empty requests" "$(rsv .health_state)" ;; esac

echo "=== scan stopped at its time limit ==="
new limit; harmless "$LOGS/a.log" 3; harmless "$LOGS/b.log" 3; cycle STUB_SLEEP=2 BOTSCAN_SCAN_BUDGET_SECS=1
eq "$(rsv .health_state)" DEGRADED_BUDGET_HIT "8 state"
eq "$(rsv '[.sources[].state] | sort | join(",")')" "STOPPED_EARLY,STOPPED_EARLY" "8 per source"
has "$(health)" "reached its time limit" "8 health names the cause"

echo "=== run-state written by an older version ==="
new old
printf '{"enabled":true,"last_run_ts":%s,"health_state":"DEGRADED_INPUT_BLIND","lines_scanned_total":5,"bans_emitted_total":0}\n' "$(date +%s)" > "$RS"
h="$(health)"; eq "${h%%|*}" 1 "9 not healthy before the next scan"; has "$h" "recorded by an older version" "9 health says why"
harmless "$LOGS/a.log" 2; cycle
eq "$(rsv '"\(.health_state) \(.lines_scanned_total)"')" "OK_NEW_LINES_HARMLESS 5" "9 the next scan records the real state and keeps the totals"
if [[ "$(rsv .lines_counted_since_ts)" =~ ^[1-9][0-9]+$ ]]; then ok "9 the start of the new counters is recorded"; else no "9 lines_counted_since_ts" "$(rsv .lines_counted_since_ts)"; fi

echo "=== the scanner account can read the log itself (nginx package of Enterprise Linux) ==="
new open; probes "$LOGS/a.log" 4; collect; scan
eq "$(rsv '"\(.health_state) \(.lines_read_last)"')" "OK_SCANNED_BOTS_FOUND 4" "10 the first scan reads the 4 lines from the spool"
collect; scan
eq "$(rsv '"\(.health_state) \(.lines_read_last) \(.lines_read_total)"')" "OK_NO_NEW_INPUT 0 4" "10 nothing new: no line is read a second time"
probes "$LOGS/a.log" 2; collect; scan
eq "$(rsv '"\(.lines_read_last) \(.lines_read_total)"')" "2 6" "10 the next new lines are read once"
rm -f "$SB/data/botscan/spool.status"; scan
eq "$(rsv '.lines_read_last')" 6 "10 without a collector record the scanner reads the log itself"

echo; echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
