#!/usr/bin/env bash
# =============================================================================
# NFTBan - PortScan classic L1 input integrity (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_l1_input_integrity_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 PortScan classic L1 input integrity. Drives the REAL classic cycle (nftban_portscan_classic_run over a fixture kernel log; file and journald sources) in fresh bash processes under set -Eeuo pipefail and the strict.sh IFS; only side effects are stubbed (ban -> witness file, journalctl honouring --after-cursor, nft/logger shims). H1 BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING: a cycle aborted during the analysis does not advance the read position (file offset or journal cursor), the next cycle replays the batch and bans, a replay after a partly completed batch does not ban an already-banned address twice, and a later cycle with no new records reads nothing. H2 BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN: a refused ban does not abort the cycle, the other detection in the same batch is still banned, the refusal is logged (PORTSCAN_BAN_FAILED) and not recorded as blocked, and nftban_portscan_run still runs every source and returns rc 80 (v1.242: refused bans only). H3 BUG-PORTSCAN-CLASSIC-INPUT-WINDOW-COUNTS-FOREIGN-LINES: PortScan lines followed by 6000 foreign kernel lines are all processed (the bound counts matching lines), and a batch over the matching-line bound reports PORTSCAN_INPUT_SKIPPED with the count. H4a BUG-PORTSCAN-CLASSIC-PREFERS-RSYSLOG-FILE-OVER-JOURNAL: USE_JOURNALCTL=auto with the shipped LOG_FILE reads the kernel journal, the effective source is reported once (PORTSCAN_INPUT_SOURCE), an operator-named LOG_FILE and USE_JOURNALCTL=false are honoured. H4b BUG-PORTSCAN-AGGREGATE-JOURNAL-FIRST-IGNORES-FILE-WHEN-PARTIAL: the stealth aggregate merges journal and file records (per record the higher count), so a partly filled journal does not hide file records, overlap is not counted twice, identical records from distinct packets are kept, and per-source counts are logged. H4c (v1.242) journal records of the aggregate count only when root wrote them. H4d (v1.242) a line of a log file is an entry only in the form of a kernel line. H5 P12-W01 (PortScan file input): a half-written last line is not emitted and arrives whole on the next read. In-memory unit test with reserved documentation IPs only; no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan_classic.sh,cli/lib/nftban/lib/nftban_http_logs.sh,cli/lib/nftban/lib/strict.sh,etc/nftban/conf.d/portscan/classic.conf"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,date,grep,mktemp,tail,sed,wc"
# meta:inventory.files=""
# meta:inventory.binaries="bash,date,grep,mktemp,tail,sed,wc"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_l1_input_integrity_v1239_test"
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
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIB_DIR="$REPO_ROOT/cli/lib/nftban"
STRICT="$LIB_DIR/lib/strict.sh"
SHIPPED_CONF="$REPO_ROOT/etc/nftban/conf.d/portscan/classic.conf"
SUBJECT="$LIB_DIR/core/nftban_portscan_classic.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

STRICT_IFS_LINE=$(grep -m1 -E '^IFS=' "$STRICT") || STRICT_IFS_LINE=""
[[ "$STRICT_IFS_LINE" == "IFS=\$'\\n\\t'" ]] || { echo "PRECONDITION FAILED: strict.sh IFS line: '$STRICT_IFS_LINE'"; exit 2; }
[[ -f "$SUBJECT" && -f "$SHIPPED_CONF" ]] || { echo "PRECONDITION FAILED: subject or shipped classic.conf missing"; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ps-l1.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------
# Driver: ONE daemon cycle in a fresh process (as nftband runs it). Only the
# ban side effect is replaced; BAN_MODE injects an abort or a refused ban at
# the Nth ban call (the counter survives across cycles of one arm).
# ---------------------------------------------------------------------------
DRIVER="$WORK/driver.sh"
cat > "$DRIVER" <<'DRV'
set -Eeuo pipefail
eval "$STRICT_IFS_LINE"
# shellcheck source=/dev/null
source "$SUBJECT"
nftban_ban() {
    local IFS=' ' n=0
    if [[ -f "$S/ban.count" ]]; then n=$(<"$S/ban.count"); fi
    n=$((n + 1)); echo "$n" > "$S/ban.count"
    if [[ "${BAN_MODE:-ok}" == "abort_at_$n" ]]; then exit 137; fi
    if [[ "${BAN_MODE:-ok}" == "refuse_at_$n" ]]; then echo "REFUSED $1" >> "$S/ban.witness"; return 1; fi
    echo "BAN $*" >> "$S/ban.witness"
}
nftban_portscan_classic_load_config
nftban_portscan_classic_init_state
if [[ "${ENTRY:-run}" == "aggregate" ]]; then
    nftban_portscan_aggregate --since 24h
else
    nftban_portscan_classic_run
fi
echo COMPLETE >> "$S/marker"
DRV

NOW=$(date +%s)
stamp() { LC_ALL=C date -d "@$1" "+%b %d %H:%M:%S"; }
# kline <age_s> <src> <dport>
kline() {
    printf '%s lab kernel: NFTBAN_PORTSCAN: IN=eth0 OUT= MAC=00:11:22:33:44:55 SRC=%s DST=198.51.100.10 LEN=44 TOS=0x00 PREC=0x00 TTL=50 ID=1 PROTO=TCP SPT=40000 DPT=%s WINDOW=1024 RES=0x00 SYN URGP=0\n' \
        "$(stamp $((NOW - $1)))" "$2" "$3"
}
# two vertical scanners, 12 ports each, interleaved, 1 s apart
two_scanners() {
    local i
    NOW=$(date +%s)
    for i in $(seq 1 12); do
        kline $((40 - i)) 203.0.113.21 $((1000 + i))
        kline $((40 - i)) 203.0.113.22 $((2000 + i))
    done
}

# setup_arm <name> <file|journal>
setup_arm() {
    local S="$WORK/$1"
    mkdir -p "$S/cfg/conf.d/portscan" "$S/log" "$S/data" "$S/bin" "$S/run"
    cp "$SHIPPED_CONF" "$S/cfg/conf.d/portscan/classic.conf"
    {
        # auto: the SHIPPED LOG_FILE default and USE_JOURNALCTL=auto (H4);
        # autofile: auto with an operator-named file
        [[ "$2" == "auto" ]] || echo "PORTSCAN_CLASSIC_LOG_FILE=\"$S/kern.log\""
        echo "PORTSCAN_CLASSIC_LOG_FILE_ALT=\"$S/none1,$S/none2\""
        case "$2" in
            journal)       echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="true"' ;;
            auto|autofile) echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="auto"' ;;
            *)             echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="false"' ;;
        esac
        echo "PORTSCAN_CLASSIC_STATE_FILE=\"$S/data/portscan-state.db\""
        echo "PORTSCAN_CLASSIC_MODULE_LOG=\"$S/log/portscan-classic.log\""
    } > "$S/cfg/conf.d/portscan/classic.conf.local"
    : > "$S/kern.log"
    printf '#!/bin/sh\nexit 0\n' > "$S/bin/logger"
    printf '#!/bin/sh\nexit 0\n' > "$S/bin/nft"
    # journalctl -k stub over the fixture file; cursor "n=<lines consumed>"; honours --after-cursor.
    cat > "$S/bin/journalctl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$S/journalctl.args"
# the PortScan event records (journalctl -t nftban-portscan-event): a separate fixture
# (jevents: written by root; jevents_other: the same tag from another account, left out by _UID=0)
case " \$* " in *" nftban-portscan-event "*) cat "$S/jevents" 2>/dev/null
    case " \$* " in *" _UID=0 "*) ;; *) cat "$S/jevents_other" 2>/dev/null ;; esac; exit 0 ;; esac
start=0
for a in "\$@"; do case "\$a" in --after-cursor=n=*) start="\${a#--after-cursor=n=}" ;; esac; done
total=\$(wc -l < "$S/kern.log")
tail -n +\$((start + 1)) "$S/kern.log"
echo "-- cursor: n=\$total"
STUB
    chmod +x "$S/bin/"*
}

# cycle <name> [ban_mode] -> rc in $S/rc.last
cycle() {
    local S="$WORK/$1" rc=0
    env PATH="$S/bin:$PATH" NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_CONFIG_DIR="$S/cfg" \
        NFTBAN_LOG_DIR="$S/log" NFTBAN_DATA_DIR="$S/data" NFTBAN_CORE_BIN="$S/bin/absent-nftban-core" \
        NFTBAN_PROBE_TMPDIR="$S/run" TMPDIR="$S/run" \
        PORTSCAN_CLASSIC_CURSOR_DIR="$S/data/portscan/log-cursors" \
        S="$S" SUBJECT="$SUBJECT" STRICT_IFS_LINE="$STRICT_IFS_LINE" BAN_MODE="${2:-ok}" ENTRY="${ENTRY:-run}" \
        bash "$DRIVER" >> "$S/stdout" 2>> "$S/stderr" || rc=$?
    echo "$rc" > "$S/rc.last"
}
rc_of()    { cat "$WORK/$1/rc.last"; }
bans_of()  { local n; n=$(grep -c "^BAN $2 " "$WORK/$1/ban.witness" 2>/dev/null) || n=0; echo "$n"; }
events_of() { local n; n=$(grep -c . "$WORK/$1/log/portscan-events.log" 2>/dev/null) || n=0; echo "$n"; }

echo "================================================================="
echo "PortScan classic L1 input integrity (v1.239)"
echo "subject: $SUBJECT"
echo "================================================================="

# ---------------------------------------------------------------------------
# H1  BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING
# ---------------------------------------------------------------------------
for kind in file journal; do
    echo; echo "[H1/$kind] abort during the analysis: the batch is replayed, not lost"
    A="H1_ABORT_$kind"; setup_arm "$A" "$kind"; two_scanners > "$WORK/$A/kern.log"
    cycle "$A" abort_at_1
    [[ "$(rc_of "$A")" == "137" ]] && ok "cycle 1 aborted at the first ban (rc 137, injected)" || no "abort not injected" "rc=$(rc_of "$A")"
    cycle "$A" ok
    [[ "$(rc_of "$A")" == "0" ]] && ok "cycle 2 completed" || no "cycle 2 failed" "rc=$(rc_of "$A") $(tail -n 2 "$WORK/$A/stderr")"
    if [[ "$(bans_of "$A" 203.0.113.21)" == 1 && "$(bans_of "$A" 203.0.113.22)" == 1 ]]; then
        ok "cycle 2 re-read the aborted batch and banned both scanners once"
    else
        no "the aborted batch was LOST (read position committed before processing)" \
           "bans .21=$(bans_of "$A" 203.0.113.21) .22=$(bans_of "$A" 203.0.113.22)"
    fi

    echo; echo "[H1/$kind] abort after one ban: the replay bans the rest, never the same address twice"
    B="H1_PARTIAL_$kind"; setup_arm "$B" "$kind"; two_scanners > "$WORK/$B/kern.log"
    cycle "$B" abort_at_2
    [[ "$(rc_of "$B")" == "137" ]] && ok "cycle 1 banned one scanner, then aborted (rc 137, injected)" || no "abort not injected" "rc=$(rc_of "$B")"
    first=$(awk '$1 == "BAN" { print $2; exit }' "$WORK/$B/ban.witness" 2>/dev/null) || first=""
    cycle "$B" ok
    b21=$(bans_of "$B" 203.0.113.21); b22=$(bans_of "$B" 203.0.113.22)
    if [[ "$b21" == 1 && "$b22" == 1 ]]; then
        ok "after the replay each scanner is banned exactly once (first: ${first:-none})"
    else
        no "partial batch not recovered exactly once" "bans .21=$b21 .22=$b22 (first: ${first:-none})"
    fi

    echo; echo "[H1/$kind] a further cycle with no new records reads nothing"
    ev_before=$(events_of "$B")
    w_before=$(grep -c . "$WORK/$B/ban.witness" 2>/dev/null) || w_before=0
    cycle "$B" ok
    [[ "$(rc_of "$B")" == "0" ]] && ok "cycle 3 completed" || no "cycle 3 failed" "rc=$(rc_of "$B")"
    [[ "$(events_of "$B")" == "$ev_before" ]] && ok "no record re-emitted (events $ev_before -> $(events_of "$B"))" \
        || no "records replayed although the batch was committed" "events $ev_before -> $(events_of "$B")"
    w_after=$(grep -c . "$WORK/$B/ban.witness" 2>/dev/null) || w_after=0
    [[ "$w_after" == "$w_before" ]] && ok "no ban action in a cycle without new records" \
        || no "ban action in a cycle without new records" "$(cat "$WORK/$B/ban.witness")"
done

# ---------------------------------------------------------------------------
# H2  BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN
# ---------------------------------------------------------------------------
for kind in file journal; do
    echo; echo "[H2/$kind] the first ban is refused: the other detection is still acted on, the failure is visible"
    C="H2_REFUSE_$kind"; setup_arm "$C" "$kind"; two_scanners > "$WORK/$C/kern.log"
    cycle "$C" refuse_at_1
    [[ "$(rc_of "$C")" == "0" ]] && ok "the classic run completed (rc 0)" \
        || no "the cycle ABORTED on the refused ban" "rc=$(rc_of "$C")"
    refused=$(awk '$1 == "REFUSED" { print $2; exit }' "$WORK/$C/ban.witness" 2>/dev/null) || refused=""
    other=203.0.113.22; [[ "$refused" == "$other" ]] && other=203.0.113.21
    [[ -n "$refused" ]] && ok "one ban was refused (injected: $refused)" || no "no refusal injected" "$(cat "$WORK/$C/ban.witness" 2>/dev/null)"
    [[ "$(bans_of "$C" "$other")" == 1 ]] && ok "the other scanner ($other) was still banned in the same cycle" \
        || no "the remaining detection was DISCARDED after the refused ban" "witness: $(cat "$WORK/$C/ban.witness" 2>/dev/null)"
    grep -q "PORTSCAN_BAN_FAILED ip=${refused} " "$WORK/$C/log/portscan-classic.log" 2>/dev/null \
        && ok "the refused ban is logged (PORTSCAN_BAN_FAILED ip=$refused)" \
        || no "the refused ban is not visible in portscan-classic.log" ""
    if grep -q "^BLOCKED|${refused}|" "$WORK/$C/data/portscan-state.db" 2>/dev/null; then
        no "the refused address was recorded as BLOCKED" "it would never be retried"
    else
        ok "the refused address is not recorded as blocked (retried on new evidence)"
    fi
done

echo; echo "[H2] the cycle result carries the failure after every source has run"
R="$WORK/H2_RUN"; mkdir -p "$R"
run_fn=$(awk '/^nftban_portscan_run\(\) \{/,/^}/' "$LIB_DIR/core/nftban_portscan.sh")
if [[ -z "$run_fn" ]]; then
    no "nftban_portscan_run not found in nftban_portscan.sh" ""
else
    rc=0
    R="$R" RUN_FN="$run_fn" bash -c '
        set -Eeuo pipefail
        eval "$RUN_FN"
        PORTSCAN_ENABLED=true; _PORTSCAN_INITIALIZED=1; _PORTSCAN_ACTIVE_MODE=hybrid
        nftban_portscan_classic_run()  { _PORTSCAN_CLASSIC_BAN_FAILURES=1; echo classic >> "$R/ran"; }
        nftban_portscan_suricata_run() { echo suricata >> "$R/ran"; }
        nftban_portscan_run' 2> "$R/stderr" || rc=$?
    [[ "$(cat "$R/ran" 2>/dev/null | tr '\n' ' ')" == "classic suricata " ]] \
        && ok "hybrid: Suricata still ran after a classic ban failure" || no "sources after the failure did not run" "$(cat "$R/ran" 2>/dev/null)"
    [[ "$rc" == 80 ]] && ok "the cycle result is rc 80 (nftband records it as the module error, apart from failed runs)" \
        || no "a cycle with a refused ban reports success" "rc=$rc"
fi

# ---------------------------------------------------------------------------
# H3  BUG-PORTSCAN-CLASSIC-INPUT-WINDOW-COUNTS-FOREIGN-LINES
# ---------------------------------------------------------------------------
# foreign <count>: other kernel lines (base drop log), newer than the scan lines
foreign() {
    local i st; st=$(stamp $((NOW - 5)))
    for (( i = 0; i < $1; i++ )); do
        printf '%s lab kernel: nftban: drop: IN=eth0 OUT= SRC=192.0.2.9 DST=198.51.100.10 PROTO=UDP DPT=389\n' "$st"
    done
}
for kind in file journal; do
    echo; echo "[H3/$kind] 24 PortScan lines followed by 6000 foreign kernel lines in one batch"
    E="H3_FOREIGN_$kind"; setup_arm "$E" "$kind"
    { two_scanners; foreign 6000; } > "$WORK/$E/kern.log"
    cycle "$E" ok
    [[ "$(rc_of "$E")" == "0" ]] && ok "cycle completed" || no "cycle failed" "rc=$(rc_of "$E")"
    if [[ "$(bans_of "$E" 203.0.113.21)" == 1 && "$(bans_of "$E" 203.0.113.22)" == 1 ]]; then
        ok "both scanners banned: foreign lines do not consume the input bound"
    else
        no "PortScan lines dropped behind foreign lines (raw-line bound before the prefix filter)" \
           "bans .21=$(bans_of "$E" 203.0.113.21) .22=$(bans_of "$E" 203.0.113.22)"
    fi
    grep -q "PORTSCAN_INPUT_SKIPPED" "$WORK/$E/log/portscan-classic.log" 2>/dev/null \
        && no "a skip was reported although no matching line was dropped" "" || ok "no skip reported (none happened)"

    echo; echo "[H3/$kind] 1200 matching lines in one batch: the bound skips 200 and says so"
    F="H3_OVERCAP_$kind"; setup_arm "$F" "$kind"
    NOW=$(date +%s)
    for (( i = 0; i < 1200; i++ )); do kline 30 203.0.113.30 $(( 3000 + i )); done > "$WORK/$F/kern.log"
    cycle "$F" ok
    [[ "$(rc_of "$F")" == "0" ]] && ok "cycle completed" || no "cycle failed" "rc=$(rc_of "$F")"
    if grep -q "PORTSCAN_INPUT_SKIPPED matching_lines=200 cap=1000 source=$kind" "$WORK/$F/log/portscan-classic.log" 2>/dev/null; then
        ok "skipped input is visible (PORTSCAN_INPUT_SKIPPED matching_lines=200 cap=1000 source=$kind)"
    else
        no "the bound dropped matching lines silently" "$(grep -m1 SKIPPED "$WORK/$F/log/portscan-classic.log" 2>/dev/null || echo 'no report')"
    fi
    n=$(events_of "$F")
    [[ "$n" == 1000 ]] && ok "exactly the newest 1000 matching lines were processed" || no "processed $n lines, want 1000" ""
done

# ---------------------------------------------------------------------------
# H4a BUG-PORTSCAN-CLASSIC-PREFERS-RSYSLOG-FILE-OVER-JOURNAL
# ---------------------------------------------------------------------------
echo; echo "[H4a] USE_JOURNALCTL=auto with the shipped LOG_FILE: the journal is read, and the source is reported"
G="H4_AUTO"; setup_arm "$G" auto; two_scanners > "$WORK/$G/kern.log"
cycle "$G" ok
[[ "$(rc_of "$G")" == "0" ]] && ok "cycle completed" || no "cycle failed" "rc=$(rc_of "$G")"
if [[ "$(bans_of "$G" 203.0.113.21)" == 1 && "$(bans_of "$G" 203.0.113.22)" == 1 ]]; then
    ok "auto read the kernel journal (both scanners banned)"
else
    no "auto did not read the journal (the rsyslog file copy was preferred)" \
       "bans .21=$(bans_of "$G" 203.0.113.21) .22=$(bans_of "$G" 203.0.113.22)"
fi
cycle "$G" ok
n=$(grep -c "PORTSCAN_INPUT_SOURCE source=journalctl" "$WORK/$G/log/portscan-classic.log" 2>/dev/null) || n=0
[[ "$n" == 1 ]] && ok "effective source reported once over two cycles (PORTSCAN_INPUT_SOURCE source=journalctl)" \
    || no "effective source not reported exactly once" "count=$n"

echo; echo "[H4a] explicit choices are preserved"
H="H4_AUTOFILE"; setup_arm "$H" autofile; two_scanners > "$WORK/$H/kern.log"
cycle "$H" ok
grep -q -- "--after-cursor\|--since" "$WORK/$H/journalctl.args" 2>/dev/null \
    && no "auto with an operator-named LOG_FILE read the journal" "" \
    || ok "auto + operator-named LOG_FILE: that file is read, not the journal"
[[ "$(bans_of "$H" 203.0.113.21)" == 1 ]] && ok "the named file's scanner was banned" || no "named file not processed" ""
I="H4_FALSE"; setup_arm "$I" file; two_scanners > "$WORK/$I/kern.log"
cycle "$I" ok
grep -q -- "-k" "$WORK/$I/journalctl.args" 2>/dev/null \
    && no "USE_JOURNALCTL=false still queried the kernel journal" "$(cat "$WORK/$I/journalctl.args")" \
    || ok "USE_JOURNALCTL=false: the kernel journal is not touched"

# ---------------------------------------------------------------------------
# H4b BUG-PORTSCAN-AGGREGATE-JOURNAL-FIRST-IGNORES-FILE-WHEN-PARTIAL
# ---------------------------------------------------------------------------
# rec <i>: one event record, 30 distinct ports over the last hour
rec() { printf 'ts=%s src=203.0.113.40 dst=198.51.100.10 proto=TCP dpt=%s flags=SYN\n' \
            "$(date -d "@$(( NOW - 3600 + $1 * 60 ))" -Iseconds)" "$(( 4000 + $1 ))"; }
jhdr() { printf '%s lab nftban-portscan-event[99]: ' "$(stamp $((NOW - 60)))"; }
echo; echo "[H4b] the journal holds 10 of the 30 records the file holds: the aggregate uses all 30"
K="H4_AGG_PARTIAL"; setup_arm "$K" file; NOW=$(date +%s)
for i in $(seq 1 30); do rec "$i"; done > "$WORK/$K/log/portscan-events.log"
for i in $(seq 1 10); do jhdr; rec "$i"; done > "$WORK/$K/jevents"
ENTRY=aggregate cycle "$K" ok
[[ "$(rc_of "$K")" == "0" ]] && ok "aggregate completed" || no "aggregate failed" "rc=$(rc_of "$K")"
grep -q "Stealth scan detected: 203.0.113.40" "$WORK/$K/log/portscan-classic.log" 2>/dev/null \
    && ok "detected from the merged input (file records not ignored)" \
    || no "the file records were IGNORED because the journal was partly filled" "$(grep -m1 'aggregate' "$WORK/$K/log/portscan-classic.log" 2>/dev/null)"
grep -q "aggregate input: journal=10 file=30 merged=30" "$WORK/$K/log/portscan-classic.log" 2>/dev/null \
    && ok "per-source counts are visible (journal=10 file=30 merged=30)" || no "per-source counts not reported" ""

echo; echo "[H4b] both sources hold the same 30 records: merged once, not twice"
L="H4_AGG_OVERLAP"; setup_arm "$L" file; NOW=$(date +%s)
for i in $(seq 1 30); do rec "$i"; done > "$WORK/$L/log/portscan-events.log"
for i in $(seq 1 30); do jhdr; rec "$i"; done > "$WORK/$L/jevents"
ENTRY=aggregate cycle "$L" ok
grep -q "aggregate input: journal=30 file=30 merged=30" "$WORK/$L/log/portscan-classic.log" 2>/dev/null \
    && ok "overlapping records deduplicated (merged=30)" \
    || no "overlap not deduplicated" "$(grep -m1 'aggregate input' "$WORK/$L/log/portscan-classic.log" 2>/dev/null || echo 'no count line')"
grep -q "Stealth scan detected: 203.0.113.40 - stealth_scan: events=30 " "$WORK/$L/log/portscan-classic.log" 2>/dev/null \
    && ok "scored on 30 events, not 60" || no "overlap inflated the score" "$(grep -m1 'Stealth' "$WORK/$L/log/portscan-classic.log" 2>/dev/null)"

echo; echo "[H4c] v1.242: only journal records of root are counted"
O="H4_AGG_SENDER"; setup_arm "$O" file; NOW=$(date +%s); : > "$WORK/$O/log/portscan-events.log"
for i in $(seq 1 30); do jhdr; rec "$i"; done > "$WORK/$O/jevents"
for i in $(seq 1 30); do jhdr; rec "$i"; done | sed 's/203\.0\.113\.40/203.0.113.41/g' > "$WORK/$O/jevents_other"
ENTRY=aggregate cycle "$O" ok
grep -q "Stealth scan detected: 203.0.113.40" "$WORK/$O/log/portscan-classic.log" 2>/dev/null \
    && ok "records of root are counted" || no "records of root were not counted" "$(grep -m1 'aggregate input' "$WORK/$O/log/portscan-classic.log" 2>/dev/null)"
grep -q "aggregate input: journal=30 file=0 merged=30" "$WORK/$O/log/portscan-classic.log" 2>/dev/null \
    && ! grep -q "203.0.113.41" "$WORK/$O/log/portscan-classic.log" \
    && ok "records of another account are not counted" || no "records of another account were counted" "$(grep -m1 'aggregate input' "$WORK/$O/log/portscan-classic.log" 2>/dev/null)"

echo; echo "[H4d] v1.242: only a line of the kernel is a PortScan entry"
pline(){ NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_LOG_DIR="$WORK/pline-log" SUBJECT="$SUBJECT" L="$1" bash -c '
    source "$SUBJECT" >/dev/null 2>&1 || exit 9; set +e; nftban_portscan_classic_parse_line "$L"' 2>/dev/null || true; }
F1='SYN IN=eth0 OUT= SRC=203.0.113.40 DST=192.0.2.1 LEN=44 PROTO=TCP SPT=4000 DPT=22 SYN'; W1='203.0.113.40|192.0.2.1|22|TCP'
while IFS='~' read -r name l; do
    [[ "$(pline "$l")" == "$W1" ]] && ok "read: $name" || no "kernel line lost: $name" "$(pline "$l")"
done <<KLINES
syslog time~Dec 27 10:00:00 web1 kernel: NFTBAN_PORTSCAN:$F1
syslog time, one-digit day~Dec  7 10:00:00 web1 kernel: NFTBAN_PORTSCAN: $F1
with the uptime in brackets~Dec 27 10:00:00 web1 kernel: [12345.678901] NFTBAN_PORTSCAN:$F1
uptime with spaces~Dec 27 10:00:00 web1 kernel: [  123.456789] NFTBAN_PORTSCAN:$F1
ISO time with zone~2026-12-27T10:00:00.123456+02:00 web1.example.org kernel: NFTBAN_PORTSCAN:$F1
ISO time, UTC~2026-12-27T10:00:00Z web1 kernel: [1.5] [T12] NFTBAN_PORTSCAN:$F1
damaged time~Sep 99 10:00:00 web1 kernel: NFTBAN_PORTSCAN:$F1
no time~web1 kernel: NFTBAN_PORTSCAN:$F1
older prefix~Dec 27 10:00:00 web1 kernel: nftban: portscan: $F1
KLINES
while IFS='~' read -r name l; do
    [[ -z "$(pline "$l")" ]] && ok "not an entry: $name" || no "taken as an entry: $name" "$(pline "$l")"
done <<OLINES
message of another program~Dec 27 10:00:00 web1 ftpd[812]: login failed for NFTBAN_PORTSCAN:$F1
other program, text looks like a kernel line~Dec 27 10:00:00 web1 ftpd[812]: user web1 kernel: NFTBAN_PORTSCAN:$F1
ISO time, other program~2026-12-27T10:00:00+02:00 web1 app: NFTBAN_PORTSCAN:$F1
other kernel text before the prefix~Dec 27 10:00:00 web1 kernel: usb text NFTBAN_PORTSCAN:$F1
no program name~NFTBAN_PORTSCAN:$F1
OLINES

Q="H4_NOT_KERNEL"; setup_arm "$Q" file; two_scanners > "$WORK/$Q/kern.log"
sed -n '1,5{s/^/<4>/; s/ kernel: / myapp: /; p}' "$WORK/$Q/kern.log" > "$WORK/$Q/other"; cat "$WORK/$Q/other" >> "$WORK/$Q/kern.log"
cycle "$Q" ok
n=$(grep -c "PORTSCAN_LINES_NOT_READ lines=5:.*If 'journalctl -q -k -n 1' shows a kernel line, .*USE_JOURNALCTL=\"true\"" "$WORK/$Q/log/portscan-classic.log" 2>/dev/null) || n=0
[[ "$n" == 1 && "$(bans_of "$Q" 203.0.113.21)" == 1 ]] && ok "5 refused lines are reported once, the others are read" || no "refused lines are not reported" "lines=$n $(tail -n 2 "$WORK/$Q/stderr")"
cycle "$Q" ok
n=$(grep -c "PORTSCAN_LINES_NOT_READ" "$WORK/$Q/log/portscan-classic.log" 2>/dev/null) || n=0
[[ "$n" == 1 ]] && ok "no report in a cycle without refused lines" || no "report repeated" "$n"

echo; echo "[H4b] identical records from distinct packets survive the merge"
r=$(rec 1)
m=$(NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_LOG_DIR="$WORK/agg-merge-log" SUBJECT="$SUBJECT" J="$(jhdr)$r"$'\n'"$(jhdr)$r" F="$r"$'\n'"$r"$'\n'"$r" bash -c '
    source "$SUBJECT" >/dev/null 2>&1 || exit 9
    declare -F _nftban_portscan_agg_merge >/dev/null || exit 8
    _nftban_portscan_agg_merge "$J" "$F"' 2>/dev/null | grep -c 'ts=') || m=0
[[ "$m" == 3 ]] && ok "journal x2 + file x3 of one record -> 3 (the higher count), not 1 and not 5" \
    || no "multiset merge wrong" "got $m"

# ---------------------------------------------------------------------------
# H5  P12-W01 (shared reader partial lines), PortScan file input
# ---------------------------------------------------------------------------
echo; echo "[H5] a half-written last line is not handed over; it is read whole next cycle"
P="$WORK/H5"; mkdir -p "$P/cur"
NOW=$(date +%s)
full=$(kline 5 203.0.113.50 443)
{ kline 6 203.0.113.50 21; kline 6 203.0.113.50 22; printf '%s' "${full%%DPT=443*}DPT=4"; } > "$P/kern.log"
rd() {
    NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_LOG_DIR="$P" PORTSCAN_CLASSIC_CURSOR_DIR="$P/cur" SUBJECT="$SUBJECT" F="$P/kern.log" bash -c '
        source "$SUBJECT" >/dev/null 2>&1 || exit 9
        _nftban_portscan_classic_read_file_source "$F"
        if declare -F _nftban_portscan_classic_file_commit >/dev/null; then _nftban_portscan_classic_file_commit; fi' 2>/dev/null
}
out1=$(rd)
[[ "$out1" != *"DPT=4" && "$out1" != *"DPT=4"$'\n'* ]] && ok "read 1: the partial line (DPT=4…) is not emitted" \
    || no "read 1 handed over a half-written line" "${out1##*$'\n'}"
printf '%s\n' "${full#*DPT=4}" >> "$P/kern.log"     # the writer completes the line: "43 WINDOW=…"
out2=$(rd)
n443=$(printf '%s\n' "$out2" | grep -c 'DPT=443 ') || n443=0
frag=$(printf '%s\n' "$out2" | grep -c '^43 ') || frag=0
[[ "$n443" == 1 && "$frag" == 0 ]] && ok "read 2: the completed line arrives whole (DPT=443), no fragment" \
    || no "the line was split across reads" "whole=$n443 fragment=$frag"

echo
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
