#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 The logs and states of the modules are written in the entered folder
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="module_logs_states_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. The logs and states of the modules are written in the entered folder. The REAL log functions of audit, DDoS, PortScan, trust, tunnel and watchdog and the REAL state functions (PortScan read positions, tunnel scores, watchdog trend) run on a temp tree. Each writes its normal line; with a link in place of the file, of its old temp name or of the folder, what the link points to stays as it was, and the module goes on. A PortScan event that cannot be written is said in the journal and on stderr, a read position that cannot be written is said in the log. Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="module_logs_states_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="logging"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"

N="$W/t/nftban"; O="$W/out"
new(){ rm -rf "$W/t" "$O"; mkdir -p "$N/log" "$N/lib" "$O/dir"; echo marker > "$O/marker"; : > "$W/journal"; }
LIBS="source '$L/lib/nft_writers.sh'; [[ ! -r '$L/lib/log_append.sh' ]] || source '$L/lib/log_append.sh'; set -Eeuo pipefail; IFS=$'\n\t'"
ENVS="export NFTBAN_LIB_DIR='$L' NFTBAN_LOG_DIR='$N/log' NFTBAN_DATA_DIR='$N/lib'"
run(){ timeout 15 bash -c "$LIBS; $ENVS; $1" 2>"$W/err"; }
# logc NAME FILE TEXT CODE: the normal line, then a link, a FIFO and a linked folder
logc(){
    local f="$N/log/$2" rc
    new; run "$4" >/dev/null; is "$1: ends well" "$?" 0; has "$1: writes its line" "$(cat "$f" 2>/dev/null)" "$3"
    new; ln -s "$O/marker" "$f"; run "$4" >/dev/null; rc=$?; is "$1, link: goes on, the target is unchanged" "$rc $(cat "$O/marker")" "0 marker"
    is "$1, link: the target keeps its mode" "$(stat -c %a "$O/marker")" "$(stat -c %a "$W/ref")"
    is "$1, link: one journal line" "$(sort -u "$W/journal" | grep -c "$f (is a link)")" 1
    new; mkfifo "$f"; run "$4" >/dev/null; is "$1, FIFO: no waiting" "$?" 0
}
echo marker > "$W/ref"
echo "== 1. logs"
A="$L/helpers/nftban_audit.sh"
logc audit nftban-actions.log '"action":"BAN"' "NFTBAN_AUDIT_LOG='$N/log/nftban-actions.log'; NFTBAN_AUDIT_ENABLED=true; source '$A'; $(grep -nE '^nftban_audit(_log|_action|_write)?\(\)' "$A" | head -n 1 | sed 's/.*://; s/().*//') BAN 192.0.2.1 test"
logc ddos ddos.log "[DDOS] [INFO] one line" "$(fn "$L/core/nftban_ddos.sh" _nftban_ddos_log); NFTBAN_DDOS_LOG_FILE='$N/log/ddos.log'; _nftban_ddos_log INFO 'one line'"
logc "ddos classic" ddos-classic.log "[CLASSIC] [INFO] one line" "$(fn "$L/core/nftban_ddos_classic.sh" _nftban_ddos_classic_log); DDOS_CLASSIC_LOG_FILE='$N/log/ddos-classic.log'; _nftban_ddos_classic_log INFO 'one line'"
logc "ddos suricata" ddos-suricata.log "[SURICATA] [INFO] one line" "$(fn "$L/core/nftban_ddos_suricata.sh" _nftban_ddos_suricata_log); _nftban_ddos_suricata_log INFO 'one line'"
logc portscan portscan.log "[PORTSCAN] [INFO] one line" "$(fn "$L/core/nftban_portscan.sh" _nftban_portscan_log); NFTBAN_PORTSCAN_LOG_FILE='$N/log/portscan.log'; _nftban_portscan_log INFO 'one line'"
logc "portscan suricata" portscan-suricata.log "[SURICATA] [INFO] one line" "$(fn "$L/core/nftban_portscan_suricata.sh" _nftban_portscan_suricata_log); _nftban_portscan_suricata_log INFO 'one line'"
PC="$L/core/nftban_portscan_classic.sh"
logc "portscan classic" portscan-classic.log "[CLASSIC] [INFO] one line" "$(fn "$PC" _nftban_portscan_classic_log); _nftban_portscan_classic_log INFO 'one line'"
EV="$(fn "$PC" _nftban_portscan_emit_event); _nftban_portscan_emit_event 192.0.2.1 192.0.2.2 22 TCP SYN 2026-12-27T10:00:00"
logc "portscan event" portscan-events.log "ts=2026-12-27T10:00:00 src=192.0.2.1 dst=192.0.2.2 proto=TCP dpt=22 flags=SYN" "$EV"
new; ln -s "$O/marker" "$N/log/portscan-events.log"; run "$EV" >/dev/null; has "portscan event, link: the warning of the cycle is on stderr" "$(cat "$W/err")" "event record not written"
logc "portscan sync" portscan.log "NFTBAN_PORTSCAN: x" "$(fn "$L/core/nftban_portscan.sh" nftban_portscan_sync_logs); journalctl(){ echo 'k NFTBAN_PORTSCAN: x'; echo other; }; nftban_portscan_sync_logs 24h"
is "portscan sync: other lines are not taken" "$(new; run "$(fn "$L/core/nftban_portscan.sh" nftban_portscan_sync_logs); journalctl(){ echo other; }; nftban_portscan_sync_logs" >/dev/null; echo "$? $(grep -c . "$N/log/portscan.log" 2>/dev/null)")" "0 0"
logc trust trust.log "[INFO] one line" "$(fn "$L/core/nftban_trust.sh" _trust_log); TRUST_LOG='$N/log/trust.log'; _trust_log INFO 'one line'"
echo "== 2. states"
TD="$N/lib/tunnel"; TS="$(fn "$L/core/nftban_tunnel.sh" nftban_tunnel_state_dir); $(fn "$L/core/nftban_tunnel.sh" nftban_tunnel_save_score); NFTBAN_TUNNEL_STATE_DIR='$TD'; nftban_tunnel_save_score 2001:db8::1 40 a=1 MEDIUM 100"
new; run "$TS"; is "tunnel score: written" "$(cat "$TD/2001_db8__1.state")" "100|40|MEDIUM|a=1"; is "tunnel score: only the record is there" "$(ls -A "$TD" | wc -l)" 1
new; mkdir "$TD"; ln -s "$O/marker" "$TD/2001_db8__1.state.tmp"; run "$TS"; is "tunnel score, link at the old temp name: the target is unchanged" "$(cat "$O/marker")" marker
new; ln -s "$O/dir" "$TD"; run "$TS"; is "tunnel score, linked folder: nothing arrives outside" "$(find "$O/dir" | wc -l)" 1
CD="$N/lib/portscan/log-cursors"
PF="$(for f in _nftban_portscan_classic_journal_commit _nftban_portscan_classic_file_commit _nftban_portscan_classic_report_source; do fn "$PC" $f; done); _nftban_portscan_classic_log(){ echo \"\$*\" >> '$W/plog'; }; PORTSCAN_CLASSIC_CURSOR_DIR='$CD'"
new; : > "$W/plog"; run "$PF; _nftban_portscan_classic_journal_commit s=1; _nftban_portscan_classic_report_source journalctl"
is "portscan: read position and source are written" "$(cat "$CD/journal.cursor" "$CD/source.effective" | tr '\n' ' ')" "s=1 journalctl "
printf '%s\t%s\n' "$CD/key" 12:34 > "$CD/file.pending"; run "$PF; _nftban_portscan_classic_file_commit"; is "portscan: the staged position is taken over" "$(cat "$CD/key") $(test -e "$CD/file.pending" && echo left)" "12:34 "
for l in journal.cursor journal.cursor.tmp source.effective key.tmp; do new; mkdir -p "$CD"; ln -s "$O/marker" "$CD/$l"; printf '%s\t%s\n' "$CD/key" 12:34 > "$CD/file.pending"
    run "$PF; _nftban_portscan_classic_journal_commit s=1; _nftban_portscan_classic_report_source journalctl; _nftban_portscan_classic_file_commit"; is "portscan, link at $l: the target is unchanged" "$(cat "$O/marker")" marker; done
new; mkdir -p "$N/lib/portscan"; ln -s "$O/dir" "$CD"; : > "$W/plog"; run "$PF; _nftban_portscan_classic_journal_commit s=1"; is "portscan, linked folder: nothing arrives outside" "$(find "$O/dir" | wc -l)" 1
has "portscan, linked folder: it is said" "$(cat "$W/plog")" "cursor NOT advanced"
WD="$N/log/watchdog"; WF="$(fn "$L/core/nftban_watchdog.sh" _watchdog_append_trend); watchdog_log(){ :; }; declare -A WATCHDOG_RESULTS=(); WATCHDOG_ALERTS=(); NFTBAN_WATCHDOG_TRENDS_JSONL='$WD/trends.jsonl'; NFTBAN_WATCHDOG_TRENDS_MAX_LINES=5; NFTBAN_WATCHDOG_TRENDS_KEEP_LINES=3"
new; run "$WF; _watchdog_append_trend; _watchdog_append_trend"; is "watchdog trend: two lines" "$(grep -c '"mode":"normal"' "$WD/trends.jsonl")" 2
run "$WF; for i in 1 2 3 4; do _watchdog_append_trend; done"; is "watchdog trend: shortened to 3 when over 5" "$(grep -c . "$WD/trends.jsonl")" 3
new; ln -s "$O/dir" "$WD"; run "$WF; _watchdog_append_trend || true; echo goes on" >/dev/null; is "watchdog trend, linked folder: goes on, nothing arrives outside" "$? $(find "$O/dir" | wc -l)" "0 1"
new; mkdir "$WD"; ln -s "$O/marker" "$WD/trends.jsonl"; run "$WF; _watchdog_append_trend || true"; is "watchdog trend, link: the target is unchanged, mode too" "$(cat "$O/marker") $(stat -c %a "$O/marker")" "marker $(stat -c %a "$W/ref")"

echo "== 3. reader of growing logs (PortScan file mode, as root)"
HL="source '$L/lib/nftban_http_logs.sh'; _nftban_http_is_root(){ :; }; export NFTBAN_WRITERS_DIR='$W/root' TMPDIR='$W/root' NFTBAN_HTTP_LOG_OFFSET_DIR='$N/lib/cur' NFTBAN_HTTP_LOG_MAX_BYTES=200"
rnew(){ new; rm -rf "$W/root"; mkdir -m 700 "$W/root"; mkdir "$N/lib/cur"; printf 'line %s\n' 1 2 3 > "$W/src.log"; K="$(run "$HL; nftban_http_cursor_key '$W/src.log'")"; K="$N/lib/cur/$K"; }
rnew; o="$(run "$HL; nftban_http_read_incremental '$W/src.log'; echo line 4 >> '$W/src.log'; echo --; nftban_http_read_incremental '$W/src.log'")"
is "reader: old lines, then only the new line" "$(tr '\n' ' ' <<< "$o")" "line 1 line 2 line 3 -- line 4 "
is "reader: only the read position stays, no scratch file" "$(find "$N/lib/cur" "$W/root" -type f | wc -l)" 1
for l in rd tmp skip; do for m in "" "export NFTBAN_HTTP_COMPLETE_RECORDS_ONLY=true;"; do rnew; ln -s "$O/marker" "$K.$l"; { printf 'x%.0s' {1..500}; echo; echo last; } >> "$W/src.log"
    o="$(run "$HL; $m nftban_http_read_incremental '$W/src.log'")"; is "reader, link at .$l ${m:+(whole lines) }: the target is unchanged" "$(cat "$O/marker")" marker; done
    has "reader, link at .$l: the lines arrive" "$o" "last"; done
rnew; { printf 'x%.0s' {1..500}; echo; } >> "$W/src.log"; run "$HL; fds(){ local f n=0; for f in /proc/\$BASHPID/fd/*; do [[ \"\$(readlink \"\$f\")\" != *http-read* ]] || n=\$((n+1)); done; echo \$n; }; head(){ ls -A '$W/root' '$N/lib/cur' >> '$W/seen'; fds >> '$W/fds'; command head \"\$@\"; }; nftban_http_read_incremental '$W/src.log'; fds > '$W/fdend'" >/dev/null
is "reader: while it reads, its scratch file has no name (nothing is left when it is stopped)" "$(grep -c http-read "$W/seen") $([[ $(sort -n "$W/fds" | head -n 1) -ge 1 ]] && echo open)" "0 open"
is "reader: afterwards the scratch file is closed" "$(cat "$W/fdend")" 0
rnew; rmdir "$N/lib/cur"; ln -s "$O/dir" "$N/lib/cur"; o="$(run "$HL; nftban_http_read_incremental '$W/src.log'")"
is "reader, linked folder: the lines arrive, nothing arrives outside" "$(tail -n 1 <<< "$o") $(find "$O/dir" | wc -l)" "line 3 1"
rnew; o="$(run "$HL; _nftban_http_is_root(){ return 1; }; nftban_mktemp(){ echo used >> '$W/mk'; return 1; }; nftban_http_read_incremental '$W/src.log'")"
is "reader as the service account: works in its own folder" "$(tail -n 1 <<< "$o") $(test -e "$W/mk" && echo root-folder)" "line 3 "
# A child process gets only the exported functions of its parent.
o="$(run "source '$L/lib/nft_writers.sh'; bash -c 'source \"$L/lib/nftban_http_logs.sh\"; declare -F nftban_mktemp'")"; is "reader in a child process: loads what the parent does not export" "$o" "nftban_mktemp"
o="$(grep -rlE '^[^#]*nftban_mktemp' "$L" --include='*.sh' | grep -v '/tests/' | while IFS= read -r f; do g="$(grep -E '^declare -F .*nft_writers\.sh' "$f")" && [[ "$g" != *nftban_mktemp* ]] && ! grep -qE '^source .*nft_writers\.sh' "$f" && echo "$f"; done)"
is "every file that makes a scratch file asks for nftban_mktemp before it skips the library" "$o" ""
has "tunnel: a score that is not saved is logged and the scan goes on" "$(sed -n '/nftban_tunnel_save_score "$ip"/,/scored=/p' "$L/core/nftban_tunnel.sh")" '|| nftban_log_line "$log_file"'

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
