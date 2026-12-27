#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - a number that is read from a file is checked before it is used
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="file_numbers_checked_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="Numbers read from state and cache files. U1-U3 nftban_uint_vars / nftban_dec_vars (lib/nft_writers.sh): digits stay, leading zeros are base 10, everything else becomes 0, no subprocess. P01-P19: the real functions of health, mail, tunnel, statistics, watchdog, exporters, BotScan, schema compare, the PortScan state files and the old login readers run on a file whose number field holds text: the text is not evaluated (a marker file must not appear), the function ends normally, the result is defined; and a normal number gives the expected result. Set FILENUM_SUBJECT_ROOT to an older tree (e.g. v1.241.1): the text arms must FAIL there."
# meta:inventory.files="file_numbers_checked_v1242_test.sh"
# meta:inventory.binaries="bash,jq,sed,mktemp,date"
# meta:inventory.env_vars="FILENUM_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="file_numbers_checked_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="core"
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
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${FILENUM_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
echo "=== v1.242: a number that is read from a file is checked before it is used ==="
command -v jq >/dev/null 2>&1 || { echo "  NOT_EXECUTED: jq missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
[[ -f "$LIB/core/nftban_tunnel.sh" ]] || { echo "  NOT_EXECUTED: subject missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
MARK="$W/mark"; TXT="PATH[\$(>$MARK)]"; NOW="$(date +%s)"
mkdir -p "$W/bin"; printf '#!/bin/sh\nexit 1\n' > "$W/bin/nft"; chmod +x "$W/bin/nft"
fn(){ sed -n "/^$2()/,/^}/p" "$LIB/$1"; }   # fn <file> <function>: the real function text
# run <code>: fresh shell, strict mode as in the product, helper library of the tested tree
# shellcheck disable=SC2097,SC2098  # the values are for the new shell
run(){ rm -f "$MARK"; RC=0; OUT="$(LIB="$LIB" W="$W" TXT="$TXT" NOW="$NOW" PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$LIB" bash -c '
    set -Eeuo pipefail; source "$LIB/lib/nft_writers.sh"
    '"$1" 2>"$W/err")" || RC=$?; }
# text <name> <expected output (regex)>: after run with text in the file
text(){ if [[ ! -e "$MARK" && "$RC" -eq 0 && "$OUT" =~ $2 ]]; then ok "$1: text is not evaluated, result defined"
        else no "$1: text in the file" "evaluated=$([[ -e "$MARK" ]] && echo yes || echo no) rc=$RC out=$(tr '\n' ' ' <<<"${OUT:0:160}") err=$(tr '\n' ' ' <"$W/err" | cut -c1-160)"; fi; }
num(){ if [[ "$RC" -eq 0 && "$OUT" =~ $2 ]]; then ok "$1: a normal number as before"
       else no "$1: normal number" "rc=$RC out=$(tr '\n' ' ' <<<"${OUT:0:160}") err=$(tr '\n' ' ' <"$W/err" | cut -c1-160)"; fi; }

# --- U: the shared functions
run 'a=42 b=0099 c="$TXT" d="" e=-5 f=1234567890123456789 g=1.5 h="7 "; nftban_uint_vars a b c d e f g h; echo "$a|$b|$c|$d|$e|$f|$g|$h"'
[[ ! -e "$MARK" && "$RC" -eq 0 && "$OUT" == "42|99|0|0|0|0|0|0" ]] && ok "U1 whole numbers: digits only, base 10, else 0" || no "U1 nftban_uint_vars" "rc=$RC out=$OUT"
run 'a=3.5 b=12 c="$TXT" d=.5 e=1.2.3 f=""; nftban_dec_vars a b c d e f; echo "$a|$b|$c|$d|$e|$f"'
[[ ! -e "$MARK" && "$RC" -eq 0 && "$OUT" == "3.5|12|0|0|0|0" ]] && ok "U2 numbers with decimals" || no "U2 nftban_dec_vars" "rc=$RC out=$OUT"
run 'declare -f nftban_uint_vars nftban_dec_vars'
[[ "$RC" -eq 0 && "$OUT" != *"\$("[!\(]* && "$OUT" != *"|"[!\|]*"awk"* ]] && ok "U3 no subprocess" || no "U3 subprocess in the shared functions" "rc=$RC"

# --- P01 health: times of the last mail
mkdir -p "$W/d/metrics/counters"
HEALTH="$(fn core/nftban_health_checks_modules.sh nftban_health_check_communication | sed -n '/local counters=/,/^    fi$/p')"
P01='status=0; HEALTH_WARNING=1; lastfail_warn_age=86400; issues=(); NFTBAN_DATA_DIR="$W/d"; f(){ '"$HEALTH"'
    echo "status=$status n=${#issues[@]}"; }; f'
printf '%s\n' "$TXT" > "$W/d/metrics/counters/mail_last_failure_ts"; echo 5 > "$W/d/metrics/counters/mail_last_success_ts"
run "$P01"; text "P01 health, mail times" '^status=0 n=0$'
echo "$((NOW-60))" > "$W/d/metrics/counters/mail_last_failure_ts"; run "$P01"; num "P01 health, mail times" '^status=1 n=2$'

# --- P02 mail counter
P02='MAIL_COUNTERS_DIR="$W/mc"; '"$(fn core/nftban_mail.sh _mail_counter_inc)"'; _mail_counter_inc attempts sendmail >/dev/null; cat "$W"/mc/mail_attempts_* | grep -v "^$"'
mkdir -p "$W/mc"; printf '%s\n' "$TXT" > "$W/mc/mail_attempts_sendmail"
run "$P02"; text "P02 mail counter" '^1$'
echo 41 > "$W/mc/mail_attempts_sendmail"; run "$P02"; num "P02 mail counter" '^42$'

# --- P03-P05 tunnel state
mkdir -p "$W/t"; S="$W/t/192.0.2.9.state"
T='nftban_tunnel_state_dir(){ echo "$W/t"; }; '"$(fn core/nftban_tunnel.sh nftban_tunnel_load_scores)
$(fn core/nftban_tunnel.sh nftban_tunnel_cleanup_state)
$(fn core/nftban_tunnel.sh _tunnel_maybe_alert)"'
'
echo "$TXT|50|MEDIUM|3.1:0.2:5:10:0.1" > "$S"; run "$T nftban_tunnel_load_scores; echo end"; text "P03 tunnel scores, time" '^end$'
echo "$NOW|77|HIGH|3.1:0.2:5:10:0.1" > "$S"; run "$T nftban_tunnel_load_scores"; num "P03 tunnel scores" "^192.0.2.9\|77\|HIGH\|3.1:0.2:5:10:0.1\|$NOW\$"
echo "$TXT|50|MEDIUM|x" > "$S"; run "$T nftban_tunnel_cleanup_state; echo end"; text "P04 tunnel cleanup" '^end$'
echo "$NOW|77|HIGH|x" > "$S"; run "$T nftban_tunnel_cleanup_state; ls \"\$W/t\""; num "P04 tunnel cleanup" '192\.0\.2\.9\.state'
P05='nftban_mail_submit(){ :; }; NFTBAN_TUNNEL_ALERT_COOLDOWN=3600; ( _tunnel_maybe_alert 1 "$NOW" >/dev/null 2>&1 ) || true; cat "$W/t/.last_alert"'
printf '%s\n' "$TXT" > "$W/t/.last_alert"; run "$T $P05"; text "P05 tunnel alert time" "^$NOW\$"
echo "$((NOW-10))" > "$W/t/.last_alert"; run "$T $P05"; num "P05 tunnel alert time" "^$((NOW-10))\$"

# --- P06 tunnel views
V='nftban_tunnel_state_dir(){ echo "$W/t"; }; '"$(sed -n '/^_tunnel_cmd_explain()/,/^# ====/p' "$LIB/cli/cmd_tunnel.sh")"'
'
echo "$NOW|$TXT|HIGH|$TXT:$TXT:$TXT:$TXT:$TXT" > "$S"
run "$V _tunnel_cmd_explain 192.0.2.9"; text "P06 tunnel explain" 'Composite Score: +0 / 100'
run "$V _tunnel_cmd_explain 192.0.2.9 --json | jq -r .score"; text "P06 tunnel explain --json" '^0$'
echo "$NOW|77|HIGH|3.9:0.2:5:10:0.1" > "$S"; run "$V _tunnel_cmd_explain 192.0.2.9"; num "P06 tunnel explain" '77 / 100.*entropy \(3\.9\) exceeds.*depth \(5\) exceeds'
TOP="$(sed -n "/while IFS='|' read -r ip score level signals ts; do/,/^    done/p" "$LIB/cli/cmd_tunnel.sh" | sed -n '/^    while/,/^    done/p')"
run 'limit=5; f(){ local count=0 scores="192.0.2.9|77|HIGH|x|$TXT"
'"$TOP"'
}; f'; text "P06 tunnel top" '77 +192\.0\.2\.9'

# --- P07 statistics cache: the one reader of all counts
G='NFTBAN_UNIFIED_CACHE="$W/s.json"; nftban_stats_load_unified_cache(){ _UNIFIED_CACHE_DATA="$(cat "$W/s.json")"; }; '"$(fn core/nftban_stats.sh nftban_stats_get_unified)"'
'
jq -n --arg t "$TXT" '{schema_version:2,geoban:{countries_blocked:$t},bans_by_source:{login:$t,portscan:3},feeds:{ips_total:$t}}' > "$W/s.json"
run "$G"' v=$(nftban_stats_get_unified .geoban.countries_blocked 0) || true; [[ $v -gt 0 ]] && echo more || echo "v=$v"'; text "P07 statistics cache" '^v=0$'
run "$G"' v=$(nftban_stats_get_unified .bans_by_source.portscan 0); echo "$((v+1))"'; num "P07 statistics cache" '^4$'
SUM="$(sed -n '/login_bans=$(echo "$sources"/,/^        echo "  By source/p' "$LIB/core/nftban_stats_format.sh" | sed '$d')"
run 'f(){ local sources login_bans portscan_bans ddos_bans manual feeds suricata_bans botscan_bans; sources="$(jq -nc --arg t "$TXT" "{login:\$t,portscan:3}")"
'"$SUM"'
echo "$(( login_bans + portscan_bans + ddos_bans + manual + suricata_bans + botscan_bans ))"; }; f'; text "P07 statistics by source" '^3$'

# --- P08 watchdog: share per module
WD="$(fn core/nftban_watchdog.sh nftban_watchdog_collect_module_resources | sed -n '/if \[\[ -f "$stats_cache" \]\]/,/^    fi$/p')"
P08='stats_cache="$W/s.json"; NFTBAN_DATA_DIR="$W/d"; mkdir -p "$W/d/geoban"; : > "$W/d/geoban/enabled"; f(){ local src_portscan=0 src_ddos=0 src_geoban=0 src_total=0
'"$WD"'
echo "$src_portscan $src_ddos $src_geoban $src_total"; }; f'
jq -n --arg t "$TXT" '{bans_by_source:{portscan:$t,ddos:2},geoban:{countries_blocked:$t}}' > "$W/s.json"; run "$P08"; text "P08 watchdog" '^0 2 0 2$'
jq -n '{bans_by_source:{portscan:5,ddos:2},geoban:{countries_blocked:3}}' > "$W/s.json"; run "$P08"; num "P08 watchdog" '^5 2 1 7$'

# --- P09 exporter: run counter and bandwidth peaks
E="RUN_COUNT_FILE=\"\$W/rc\"; BANDWIDTH_PEAKS=\"\$W/bp\"; PEAK_WINDOW=300; $(fn exporters/nftban_unified_exporter_helpers.sh get_run_count)
$(fn exporters/nftban_unified_exporter_helpers.sh increment_run_count)
$(fn exporters/nftban_unified_exporter_helpers.sh update_bandwidth_peaks)
"
printf '%s\n' "$TXT" > "$W/rc"; run "$E increment_run_count"; text "P09 exporter run counter" '^1$'
echo 59 > "$W/rc"; run "$E increment_run_count"; num "P09 exporter run counter" '^60$'
echo "1 1 $TXT" > "$W/bp"; run "$E update_bandwidth_peaks 2.5 3.5 $NOW"; text "P09 exporter peaks" '^2\.5 3\.5$'
echo "9.5 8.5 $NOW" > "$W/bp"; run "$E update_bandwidth_peaks 2.5 3.5 $NOW"; num "P09 exporter peaks" '^9\.5 8\.5$'

# --- P10 exporter: values of the last run and event counters
C="$LIB/exporters/nftban_unified_exporter_collect.sh"
SN="$(sed -n '/IFS=.* read -r prev_drops prev_ts/,/local time_delta=/p' "$C")"
run 'softnet_state="$W/sn"; echo "$TXT $TXT" > "$W/sn"; timestamp=$NOW; softnet_drops_total=7; f(){ local prev_drops prev_ts
'"$SN"'
echo "$drops_delta"; }; f'; text "P10 exporter softnet" '^7$'
BW="$(sed -n '/read -r _ prev_rx prev_tx prev_ts/,/local time_delta=/p' "$C")"
run 'timestamp=$NOW; rx_bytes=100; tx_bytes=50; f(){ local prev_rx prev_tx prev_ts prev_data="eth0 $1 $2 $3"
'"$BW"'
echo "$rx_delta $tx_delta"; }; f "$TXT" "$TXT" "$TXT"; f 40 20 $((NOW-60))'; text "P10 exporter bandwidth" $'^100 50\n60 30$'
EV="$(sed -n '/eventbus_events_total=$(jq/,/^        else$/p' "$C" | sed '$d')"
jq -n --arg t "$TXT" '{events_total:$t,queue_size:4}' > "$W/ev.json"
run 'eventbus_stats="$W/ev.json"
'"$EV"'
echo "$eventbus_events_total $eventbus_queue_size"'; text "P10 exporter event counters" '^0 4$'

# --- P11 legacy JSON: run counter
JC="$(fn exporters/nftban_exporter_json_compat.sh export_legacy_json | sed -n '/local run_count=0/,/if \[\[ $((run_count/p')"
P11='run_count_file="$W/rc"; inventory_mult=60; inventory_file="$W/rc"; f(){
'"$JC"' echo inventory; else echo "n=$run_count"; fi; }; f'
printf '%s\n' "$TXT" > "$W/rc"; run "$P11"; text "P11 legacy JSON" '^inventory$'
echo 7 > "$W/rc"; run "$P11"; num "P11 legacy JSON" '^n=7$'

# --- P12 set counts of the daemon, BotScan run state
SC='_NFTBAN_SET_COUNTS_CACHE="$W/sc.json"; nftban_nft_count_all_sets(){ echo kernel; }; '"$(fn lib/nft_schema.sh nftban_nft_count_all_sets_cached)"'
'
jq -n --arg t "$TXT" '{daemon_pid:$t}' > "$W/sc.json"; run "$SC nftban_nft_count_all_sets_cached"; text "P12 set counts" '^kernel$'
jq -nc --argjson p "$$" '{daemon_pid:$p}' > "$W/sc.json"; run "$SC nftban_nft_count_all_sets_cached"; num "P12 set counts" "daemon_pid\":$$"
B='NFTBAN_DATA_DIR="$W/b"; mkdir -p "$W/b/botscan"; source "$LIB/core/nftban_botscan_adaptive.sh"; nftban_botscan_record_runstate ts=$NOW lines_seen=5 bans=1 lines_read=9; jq -c "[.lines_seen_total,.bans_emitted_total,.lines_read_total]" "$W/b/botscan/runstate.json"'
mkdir -p "$W/b/botscan"; jq -n --arg t "$TXT" '{lines_seen_total:$t,bans_emitted_total:$t,lines_read_total:$t}' > "$W/b/botscan/runstate.json"
run "$B"; text "P12 BotScan run state" '^\[5,1,9\]$'
jq -n '{lines_seen_total:10,bans_emitted_total:2,lines_read_total:100}' > "$W/b/botscan/runstate.json"; run "$B"; num "P12 BotScan run state" '^\[15,3,(109|null)\]$'

# --- P13 schema compare
FW="$(sed -n '/b_count=$(jq -r/,/^            fi$/p' "$LIB/cli/cmd_firewall.sh")"
P13='baseline_file="$W/base.json"; current_file="$W/cur.json"; jq_key=t; table_key=t; set_name=s; f(){ local changes=0 b_count c_count
'"$FW"'
echo "changes=$changes"; }; f'
jq -n '{schema:{sets:{t:{s:{elements:7}}}}}' > "$W/cur.json"
jq -n --arg t "$TXT" '{schema:{sets:{t:{s:{elements:$t}}}}}' > "$W/base.json"; run "$P13"; text "P13 schema compare" '0 -> 7 \(\+7\)'
jq -n '{schema:{sets:{t:{s:{elements:9}}}}}' > "$W/base.json"; run "$P13"; num "P13 schema compare" '9 -> 7 \(-2\)'

# --- P14 old login readers: an address that becomes an index
A5='declare -A _LOGIN_SURICATA_ALERT_COUNT=() _LOGIN_SURICATA_ALERT_FIRST=() _LOGIN_SURICATA_SCORES=() _LOGIN_CLASSIC_VELOCITY_FIRST=() _LOGIN_CLASSIC_VELOCITY_COUNT=() _LOGIN_CLASSIC_FAIL_FIRST=() _LOGIN_CLASSIC_FAIL_COUNT=() _LOGIN_CLASSIC_USERS_PER_IP=() _LOGIN_CLASSIC_USER_IPS=() _LOGIN_CLASSIC_LAST_SERVICE=()
nftban_login_log(){ :; }; _nftban_login_suricata_calculate_score(){ echo 1; }; _nftban_login_suricata_check_threshold(){ :; }; _nftban_login_classic_is_whitelisted(){ return 1; }; _nftban_login_classic_apply_decay(){ :; }; _nftban_login_classic_calculate_score(){ echo 1; }; _nftban_login_classic_check_threshold(){ :; }
'"$(fn core/nftban_login_suricata.sh _nftban_login_suricata_process_alert)
$(fn core/nftban_login_suricata.sh _nftban_login_suricata_process_anomaly)
$(fn core/nftban_login_classic.sh _nftban_login_classic_process_event)"'
three(){ ( set +e; _nftban_login_suricata_process_alert "$1" sig 1 2; _nftban_login_suricata_process_alert "$1" sig 1 2; _nftban_login_suricata_process_anomaly "$1" t
    _nftban_login_classic_process_event "$1" u sshd fail; _nftban_login_classic_process_event "$1" u sshd fail
    echo "n=${#_LOGIN_SURICATA_ALERT_COUNT[@]} s=${_LOGIN_SURICATA_ALERT_COUNT[$1]:-0} c=${_LOGIN_CLASSIC_FAIL_COUNT[sshd:$1]:-0}" ) 2>/dev/null; }
'
run "$A5"' three "$TXT"'; text "P14 old login readers" '^n=0 '
run "$A5"' three 192.0.2.9; three 2001:db8::9'; num "P14 old login readers" $'^n=1 s=3 c=2\nn=1 s=3 c=2$'

# --- P15 exporter: counters of the export targets
X='log_debug(){ :; }; declare -A EXPORT_ATTEMPTS EXPORT_SUCCESSES EXPORT_FAILURES EXPORT_DURATIONS EXPORT_LAST_SUCCESS; NFTBAN_CACHE_DIR="$W/x"; '"$(fn exporters/nftban_unified_exporter_export.sh _init_export_tracking)
$(fn exporters/nftban_unified_exporter_export.sh record_export_start)
$(fn exporters/nftban_unified_exporter_export.sh record_export_result)
$(fn exporters/nftban_unified_exporter_export.sh write_reconciliation_metrics)"'
_init_export_tracking; for t in portal zabbix; do record_export_start "$t"; done; record_export_result portal true; record_export_result zabbix false why; METRICS_CACHE="$W/x/m"; : > "$W/x/m"; write_reconciliation_metrics
echo "${EXPORT_ATTEMPTS[portal]} ${EXPORT_SUCCESSES[portal]} ${EXPORT_FAILURES[zabbix]}"'
mkdir -p "$W/x/stats"; printf '%s\n' "attempts_portal=$TXT" "success_portal=$TXT" "failures_zabbix=$TXT" "attempts_kafka=$TXT" > "$W/x/stats/export_tracking.dat"
run "$X"; text "P15 export counters" '^1 1 1$'
printf '%s\n' "attempts_portal=41" "success_portal=30" "failures_zabbix=8" > "$W/x/stats/export_tracking.dat"
run "$X"; num "P15 export counters" '^42 31 9$'

# --- P16 bans by country: the count behind an address of the ban log
Y1='STATS_TOP_N=5; STATS_GEOIP_ENABLED=true; NFTBAN_BAN_LOG="$W/bans.log"; nftban-core(){ echo "GR/Greece"; }; '"$(fn core/nftban_stats_collect.sh nftban_stats_top_countries)"'
nftban_stats_top_countries 5 2026-01-01 2026-12-31'
printf '%s\n' "2026-12-01|x|login|192.0.2.9|r|BANNED" "2026-12-01|x|login|192.0.2.8 $TXT|r|BANNED" > "$W/bans.log"
run "$Y1"; text "P16 bans by country" '^\[\{"country":"GR","count":1\}\]$'
printf '%s\n' "2026-12-01|x|login|192.0.2.9|r|BANNED" "2026-12-02|x|login|192.0.2.9|r|BANNED" "2026-12-02|x|login|2001:db8::9|r|BANNED" > "$W/bans.log"
run "$Y1"; num "P16 bans by country" '^\[\{"country":"GR","count":3\}\]$'

# --- P17 PortScan state files: every record is checked where it is loaded
A6=2001:db8::9
run 'for a in 192.0.2.9 255.255.255.255 0.0.0.0 2001:db8::9 ::1 fe80::1 2001:DB8:0:0:0:0:0:11 ::ffff:192.0.2.9; do nftban_addr_ok "$a" || echo "refused $a"; done
     for a in "" 256.1.1.1 1.2.3 1.2.3.4.5 192.0.2.0/24 "$TXT" "192.0.2.9 x" "::1[\$(id)]" host.example.org abcd 1:2 fe80::1%eth0; do ! nftban_addr_ok "$a" || echo "accepted $a"; done; echo end'
[[ ! -e "$MARK" && "$RC" -eq 0 && "$OUT" == end ]] && ok "U4 nftban_addr_ok: plain addresses only" || no "U4 nftban_addr_ok" "rc=$RC out=$OUT"
C1='declare -A _PORTSCAN_CLASSIC_IP_BLOCKED=() _PORTSCAN_CLASSIC_IP_BAN_COUNT=(); PORTSCAN_CLASSIC_STATE_FILE="$W/pc.db"; _nftban_portscan_classic_log(){ echo "$2" | cut -d" " -f1,2; }
nft_ipc_ban(){ echo "BAN $1 $2" > "$W/ban"; }; nftban_portscan_classic_save_state(){ :; }
'"$(fn core/nftban_portscan_classic.sh _nftban_portscan_classic_block_active)
$(fn core/nftban_portscan_classic.sh nftban_portscan_classic_load_state)
$(fn core/nftban_portscan_classic.sh nftban_portscan_classic_block_ip)"'
nftban_portscan_classic_load_state
'
printf '%s\n' "BAN_COUNT|192.0.2.9|$TXT" "BAN_COUNT|$TXT|1" "BLOCKED|$TXT|$NOW:600" "BLOCKED|192.0.2.8|$TXT:600" > "$W/pc.db"
run "$C1"'echo "n=${#_PORTSCAN_CLASSIC_IP_BLOCKED[@]}"; nftban_portscan_classic_block_ip 192.0.2.9 strobe >/dev/null; cat "$W/ban"'
text "P17 PortScan classic state" '^PORTSCAN_STATE_RECORDS_DROPPED records=4
n=0
BAN 192.0.2.9 600$'
printf '%s\n' "# head" "BLOCKED|192.0.2.8|$NOW:600" "BLOCKED|$A6|$NOW" "BAN_COUNT|192.0.2.9|2" "BAN_COUNT|$A6|1" > "$W/pc.db"
run "$C1"'echo "n=${#_PORTSCAN_CLASSIC_IP_BLOCKED[@]} ${_PORTSCAN_CLASSIC_IP_BLOCKED[2001:db8::9]} ${_PORTSCAN_CLASSIC_IP_BAN_COUNT[2001:db8::9]}"; nftban_portscan_classic_block_ip 192.0.2.9 strobe >/dev/null; cat "$W/ban"'
num "P17 PortScan classic state" "^n=2 $NOW 1
BAN 192.0.2.9 2400\$"
S1='declare -A _PORTSCAN_SURICATA_IP_SCORES=() _PORTSCAN_SURICATA_IP_BLOCKED=(); _PORTSCAN_SURICATA_EVE_OFFSET=0; PORTSCAN_SURICATA_STATE_FILE="$W/ps.db"; _nftban_portscan_suricata_log(){ echo "$2" | cut -d" " -f1,2; }
'"$(fn core/nftban_portscan_suricata.sh nftban_portscan_suricata_load_state)"'
nftban_portscan_suricata_load_state
for k in "${!_PORTSCAN_SURICATA_IP_SCORES[@]}"; do echo "S $k ${_PORTSCAN_SURICATA_IP_SCORES[$k]}"; done | sort
for k in "${!_PORTSCAN_SURICATA_IP_BLOCKED[@]}"; do echo "B $k ${_PORTSCAN_SURICATA_IP_BLOCKED[$k]}"; done | sort
echo "o=$_PORTSCAN_SURICATA_EVE_OFFSET"'
printf '%s\n' "EVE_OFFSET|0|77" "SCORE|$TXT|.5" "SCORE|192.0.2.9|$TXT" "BLOCKED|$TXT|$NOW" "BLOCKED|192.0.2.9|$TXT" > "$W/ps.db"
run "$S1"; text "P17 PortScan Suricata state" '^PORTSCAN_STATE_RECORDS_DROPPED records=4
o=77$'
printf '%s\n' "EVE_READER|0|v2" "EVE_OFFSET|0|77" "SCORE|192.0.2.9|.7500" "SCORE|$A6|1.0" "BLOCKED|192.0.2.9|$NOW" "BLOCKED|$A6|$NOW" > "$W/ps.db"
run "$S1"; num "P17 PortScan Suricata state" "^S 192.0.2.9 .7500
S 2001:db8::9 1.0
B 192.0.2.9 $NOW
B 2001:db8::9 $NOW
o=77\$"

# --- P18 an alert line whose source is text; the clean-up of the tracking tables
A1='for t in SCORES ALERTS FIRST_SEEN LAST_SEEN SCAN_TYPES BLOCKED; do declare -A "_PORTSCAN_SURICATA_IP_$t=()"; done
_PORTSCAN_SURICATA_EVE_OFFSET=0; _PORTSCAN_SURICATA_EVE_READER_V2=1; PORTSCAN_SURICATA_EVE_FILE="$W/eve.json"; PORTSCAN_SURICATA_BATCH_SIZE=100; PORTSCAN_SURICATA_SIG_PATTERNS=scan; PORTSCAN_SURICATA_ALERT_WINDOW=5; PORTSCAN_SURICATA_MAX_TRACKED_IPS=0
PORTSCAN_SURICATA_SCORE_DECAY=300; _nftban_portscan_suricata_log(){ echo "$2" | cut -d" " -f1,2; }; nftban_portscan_suricata_is_whitelisted(){ return 1; }; nftban_portscan_suricata_check_thresholds(){ return 0; }
'"$(for f in process_alert process_alert_regex record_alert detect_scan_type calculate_score; do fn core/nftban_portscan_suricata.sh nftban_portscan_suricata_$f; done)
$(fn core/nftban_portscan_suricata.sh nftban_portscan_suricata_read_eve)
$(fn core/nftban_portscan_suricata.sh nftban_portscan_suricata_cleanup)"'
nftban_portscan_suricata_read_eve || true
for i in "${!_PORTSCAN_SURICATA_IP_LAST_SEEN[@]}"; do _PORTSCAN_SURICATA_IP_LAST_SEEN["$i"]=1; done
echo "n=${#_PORTSCAN_SURICATA_IP_ALERTS[@]}"; nftban_portscan_suricata_cleanup; echo "after=${#_PORTSCAN_SURICATA_IP_ALERTS[@]}"'
eve(){ jq -cn --arg a "$1" '{event_type:"alert",src_ip:$a,alert:{severity:2,signature:"ET SCAN portscan",category:"scan"}}'; }
{ eve "$TXT"; eve "a[\$(>$MARK)]"; } > "$W/eve.json"
run "$A1"; text "P18 alert line" '^PORTSCAN_ALERTS_DROPPED alerts=2:?
n=0
after=0$'
{ eve 192.0.2.9; eve "$A6"; eve 2001:0db8:0000:0000:0000:0000:0000:0011; } > "$W/eve.json"
run "$A1"; num "P18 alert line" '^n=3
after=0$'

# --- P19 old state file of the login readers: not evaluated, same output with and without it
for m in classic suricata; do
    L1='LOGIN_CLASSIC_STATE_FILE="$W/l.db"; LOGIN_SURICATA_STATE_FILE="$W/l.db"; nftban_login_log(){ :; }
'"$(grep -E "^declare -g[A ]" "$LIB/core/nftban_login_$m.sh" | grep -v CURSOR)
$(fn core/nftban_login_$m.sh nftban_login_${m}_init)
$(fn core/nftban_login_$m.sh nftban_login_${m}_status)
nftban_login_${m}_init; nftban_login_${m}_status"
    rm -f "$W/l.db"; run "$L1"; none="$OUT"; [[ -n "$none" ]] || none="no status output"
    V=_LOGIN_CLASSIC_FAIL_COUNT; [[ "$m" == classic ]] || V=_LOGIN_SURICATA_ALERT_COUNT
    printf '%s\n' "${V}[\$(>$MARK)]=1" "${V}[192.0.2.9]=7" > "$W/l.db"; run "$L1"
    if [[ ! -e "$MARK" && "$RC" -eq 0 && "$OUT" == "$none" && -s "$W/l.db" ]]; then ok "P19 login $m: old state file has no effect and stays"
    else no "P19 login $m state file" "evaluated=$([[ -e "$MARK" ]] && echo yes || echo no) rc=$RC out=${OUT:0:100} err=$(tr '\n' ' ' <"$W/err" | cut -c1-120)"; fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
