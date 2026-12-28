#!/usr/bin/env bash
# =============================================================================
# NFTBan - PortScan Classic realtime detection classifies on EVENT time (v1.233.1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_classic_event_time_v1233_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-09-24"
# meta:description="BUG-PORTSCAN-CLASSIC-REALTIME-RECORDS-SCAN-TIME-STROBE-ALWAYS-RAPID. Drives the REAL classic processing path (nftban_portscan_classic_run / process_logs over a fixture kernel log, file and journald sources) with only side effects stubbed (ban -> witness file; journalctl/nft/logger shims; clock frozen) under set -Eeuo pipefail and the strict.sh IFS. Proves each connection is recorded at its own event time; strobe uses the min/max event span; block/vertical/horizontal/generic are bounded by PORTSCAN_CLASSIC_TIME_WINDOW of event time; stale (resumed/bootstrap), future-dated and malformed-time evidence is excluded (and reported); mid-ingest cleanup keeps still-eligible evidence and expires stale evidence; the Go-shadow request carries the real event times; delivery freshness D (= 2 x Go PortscanCheckInterval, drift-guarded against internal/constants/timeouts.go) is separate from the scan span W, so a skipped daemon tick does not drop fresh evidence; year-less syslog stamps infer the most recent year <= now (Dec 31 read on Jan 1 is current). NFTBAN_TEST_SUBJECT_MODULE selects another module file for inversion runs."
# meta:input="cli/lib/nftban/core/nftban_portscan_classic.sh,cli/lib/nftban/lib/strict.sh,etc/nftban/conf.d/portscan/classic.conf,internal/constants/timeouts.go"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,date,grep,sort,mktemp,tail,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,date,grep,sort,mktemp,tail,sed"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_MODULE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_classic_event_time_v1233_1_test"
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
# Every arm runs in a FRESH bash process that sources the subject module and
# calls the product entry point. Nothing in the classifier, recorder, cleanup
# or reader is replaced; the classifier and cleanup are only WRAPPED
# (call-through) to record what they saw. The shipped classic.conf is copied
# verbatim; only paths (and MAX_TRACKED_IPS for the pressure arm) are overridden
# through the product's own classic.conf.local mechanism.
#
# Clock: nftban_timestamp_unix (the module's time authority) is frozen. The
# first call of a cycle returns NOW (cycle start); later calls return
# NOW + READ_SECS, modelling a read that took READ_SECS seconds.
#
# INVERSION: NFTBAN_TEST_SUBJECT_MODULE=<path to another module file> runs the
# same arms against it (e.g. `git show v1.233.0:<module>` saved to a file).
# =============================================================================

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIB_DIR="$REPO_ROOT/cli/lib/nftban"
STRICT="$LIB_DIR/lib/strict.sh"
SHIPPED_CONF="$REPO_ROOT/etc/nftban/conf.d/portscan/classic.conf"
SUBJECT="${NFTBAN_TEST_SUBJECT_MODULE:-$LIB_DIR/core/nftban_portscan_classic.sh}"

PASS=0; FAIL=0; FAILED=()
ok() { PASS=$((PASS+1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL+1)); FAILED+=("$1"); echo "  [FAIL] $1${2:+ — $2}"; }

# The product's IFS, taken from strict.sh itself (not restated here).
STRICT_IFS_LINE=$(grep -m1 -E '^IFS=' "$STRICT") || STRICT_IFS_LINE=""
if [[ "$STRICT_IFS_LINE" == "IFS=\$'\\n\\t'" ]]; then
    eval "$STRICT_IFS_LINE"
else
    echo "PRECONDITION FAILED: strict.sh IFS line not found/changed: '$STRICT_IFS_LINE'"; exit 2
fi
[[ -f "$SUBJECT" ]] || { echo "PRECONDITION FAILED: subject module missing: $SUBJECT"; exit 2; }
[[ -f "$SHIPPED_CONF" ]] || { echo "PRECONDITION FAILED: shipped classic.conf missing"; exit 2; }

# ---------------------------------------------------------------------------
# D DRIFT GUARD — the module's delivery-freshness constant D must equal
# 2 x the Go daemon cadence (internal/constants/timeouts.go
# PortscanCheckInterval). A cadence change without updating D fails here.
# ---------------------------------------------------------------------------
echo; echo "[D-DRIFT] accepted-age policy D == 2 x PortscanCheckInterval (tolerates one missed cycle; NOT a proven scheduler maximum)"
TIMEOUTS_GO="$REPO_ROOT/internal/constants/timeouts.go"
# go_interval_sec "<go source line>" -> seconds (Second/Minute units), rc 1 if unparseable
go_interval_sec() {
    local re='PortscanCheckInterval[[:space:]]*=[[:space:]]*([0-9]+)[[:space:]]*\*[[:space:]]*time\.(Second|Minute)'
    [[ "$1" =~ $re ]] || return 1
    if [[ "${BASH_REMATCH[2]}" == "Minute" ]]; then echo $(( BASH_REMATCH[1] * 60 )); else echo "${BASH_REMATCH[1]}"; fi
}
go_line=$(grep -m1 -E '^[[:space:]]*PortscanCheckInterval[[:space:]]*=' "$TIMEOUTS_GO" 2>/dev/null) || go_line=""
go_sec=$(go_interval_sec "$go_line") || go_sec=""
d_line=$(grep -m1 -E '^declare -g _PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S=[0-9]+$' "$SUBJECT" 2>/dev/null) || d_line=""
d_sec="${d_line##*=}"
if [[ -z "$go_sec" ]]; then
    no "D-DRIFT: PortscanCheckInterval not parseable from timeouts.go" "line='$go_line'"
elif [[ ! "$d_sec" =~ ^[0-9]+$ ]]; then
    no "D-DRIFT: module has no _PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S constant" "$SUBJECT"
elif (( d_sec == 2 * go_sec )); then
    ok "D-DRIFT: D=${d_sec}s == 2 x PortscanCheckInterval (${go_sec}s)"
else
    no "D-DRIFT: D=${d_sec}s != 2 x PortscanCheckInterval (${go_sec}s)" "update the module constant and its derivation comment"
fi
# Falsifiability of the guard: a changed cadence must be detected as drift.
fake=$(go_interval_sec "	PortscanCheckInterval = 90 * time.Second") || fake=""
if [[ "$fake" == "90" && "$d_sec" =~ ^[0-9]+$ ]] && (( d_sec != 2 * fake )); then
    ok "D-DRIFT guard is falsifiable (a 90 s cadence would be flagged)"
else
    no "D-DRIFT guard vacuous" "fake=$fake d=$d_sec"
fi
[[ "$(go_interval_sec "PortscanCheckInterval = 1 * time.Minute" || true)" == "60" ]] && ok "D-DRIFT parser handles time.Minute" || no "D-DRIFT parser: time.Minute"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ps-evtime.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

NOW=$(date +%s)
SRC_DST="198.51.100.10"

echo "================================================================="
echo "PortScan Classic event-time classification (v1.233.1)"
echo "subject: $SUBJECT"
echo "================================================================="

# ---------------------------------------------------------------------------
# Fixture helpers. syslog / journalctl -k "short" stamp, event time NOW+offset.
# ---------------------------------------------------------------------------
stamp() { LC_ALL=C date -d "@$1" "+%b %d %H:%M:%S"; }
# kline <offset> <port> <src> [dst]
kline() {
    local t=$((NOW + $1))
    printf '%s lab kernel: NFTBAN_PORTSCAN: IN=eth0 OUT= MAC=00:11:22:33:44:55 SRC=%s DST=%s LEN=44 TOS=0x00 PREC=0x00 TTL=50 ID=1 PROTO=TCP SPT=40000 DPT=%s WINDOW=1024 RES=0x00 SYN URGP=0\n' \
        "$(stamp "$t")" "$3" "${4:-$SRC_DST}" "$2"
}
# rawline <leading-text> <port> <src> [dst]  (for malformed stamps)
rawline() {
    printf '%slab kernel: NFTBAN_PORTSCAN: IN=eth0 OUT= SRC=%s DST=%s LEN=44 PROTO=TCP SPT=40000 DPT=%s SYN URGP=0\n' \
        "$1" "$3" "${4:-$SRC_DST}" "$2"
}

# The driver executed by every arm (fresh process). Quoted heredoc: nothing
# expands at generation time.
DRIVER="$WORK/driver.sh"
cat > "$DRIVER" <<'DRV'
set -Eeuo pipefail
eval "$STRICT_IFS_LINE"
# shellcheck source=/dev/null
source "$SUBJECT"
if [[ "${ENTRY:-run}" == check* ]]; then
    # The `nftban portscan check <file>` entry point (cmd_portscan.sh ->
    # nftban_portscan_check). The subject is already loaded, so the dispatcher
    # reuses it instead of sourcing the installed module.
    # shellcheck source=/dev/null
    source "$NFTBAN_LIB_DIR/core/nftban_portscan.sh"
fi
nftban_ban()  { local IFS=' '; echo "BAN $*" >> "$S/ban.witness"; }
nft_ipc_ban() { local IFS=' '; echo "IPCBAN $*" >> "$S/ban.witness"; }
nftban_timestamp_unix() {
    local b; b=$(<"$S/clock_base")
    if [[ -e "$S/clock.started" ]]; then echo $((b + READ_SECS)); else : > "$S/clock.started"; echo "$b"; fi
}
_f=$(declare -f nftban_portscan_classic_detect_scan_type)
eval "_ps_real_detect${_f#nftban_portscan_classic_detect_scan_type}"
nftban_portscan_classic_detect_scan_type() {
    local r="" rc=0
    r=$(_ps_real_detect "$@") || rc=$?
    echo "ip=$1 -> ${r:-none}" >> "$S/classify.txt"
    [[ -n "$r" ]] && echo "$r"
    return "$rc"
}
_f=$(declare -f nftban_portscan_classic_cleanup_old_entries)
eval "_ps_real_cleanup${_f#nftban_portscan_classic_cleanup_old_entries}"
nftban_portscan_classic_cleanup_old_entries() {
    local mid=0; [[ -z "${_PORTSCAN_CLASSIC_EVIDENCE_NOW:-}" ]] && mid=1
    echo "cleanup tracked=${#_PORTSCAN_CLASSIC_IP_PORTS[@]} mid=$mid" >> "$S/cleanup.calls"
    _ps_real_cleanup "$@"
}
nftban_portscan_classic_load_config
nftban_portscan_classic_init_state
if [[ "${ENTRY:-run}" == "check-ban" ]]; then
    nftban_portscan_check --ban "$S/kern.log" > "$S/check.out"
elif [[ "${ENTRY:-run}" == "check" ]]; then
    nftban_portscan_check "$S/kern.log" > "$S/check.out"
else
    nftban_portscan_classic_run
fi
declare -p _PORTSCAN_CLASSIC_IP_PORTS > "$S/state1.dump" 2>/dev/null || true
if [[ -f "$S/cycle2.lines" ]]; then
    cat "$S/cycle2.lines" >> "$S/kern.log"
    echo "$CYCLE2_BASE" > "$S/clock_base"
    rm -f "$S/clock.started"
    nftban_portscan_classic_process_logs
    declare -p _PORTSCAN_CLASSIC_IP_PORTS > "$S/state2.dump" 2>/dev/null || true
fi
echo COMPLETE > "$S/marker"
DRV

# run_arm <name> <file|journal> <fixture-file> [read_secs] [extra .local lines]
run_arm() {
    local name="$1" kind="$2" fixture="$3" read_secs="${4:-0}" extra="${5:-}"
    local S="$WORK/$name"
    mkdir -p "$S/cfg/conf.d/portscan" "$S/log" "$S/data" "$S/bin"
    cp "$SHIPPED_CONF" "$S/cfg/conf.d/portscan/classic.conf"
    {
        echo "PORTSCAN_CLASSIC_LOG_FILE=\"$S/kern.log\""
        echo "PORTSCAN_CLASSIC_LOG_FILE_ALT=\"$S/none1,$S/none2\""
        if [[ "$kind" == "journal" ]]; then echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="true"'
        else echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="false"'; fi
        echo "PORTSCAN_CLASSIC_STATE_FILE=\"$S/data/portscan-state.db\""
        echo "PORTSCAN_CLASSIC_MODULE_LOG=\"$S/log/portscan-classic.log\""
        [[ -n "$extra" ]] && printf '%s\n' "$extra"
    } > "$S/cfg/conf.d/portscan/classic.conf.local"
    cp "$fixture" "$S/kern.log"
    echo "${ARM_NOW:-$NOW}" > "$S/clock_base"
    printf '#!/bin/sh\necho "logger $*" >> "%s/logger.calls"\n' "$S" > "$S/bin/logger"
    printf '#!/bin/sh\necho "nft $*" >> "%s/nft.calls"\nexit 0\n' "$S" > "$S/bin/nft"
    printf '#!/bin/sh\necho "$@" >> "%s/journalctl.args"\ncat "%s/kern.log"\necho "-- cursor: s=fixture;i=2"\n' "$S" "$S" > "$S/bin/journalctl"
    printf '#!/bin/sh\ncat >> "%s/go.req"\necho >> "%s/go.req"\necho %s\n' "$S" "$S" \
        "'{\"scan_type\":\"\",\"action\":\"allow\",\"known_open_count\":0,\"unexpected_count\":0}'" > "$S/bin/nftban-core-stub"
    chmod +x "$S/bin/"*
    local core_bin="$S/bin/absent-nftban-core"
    [[ -f "$S/use_core_stub" ]] && core_bin="$S/bin/nftban-core-stub"
    local rc=0
    env PATH="$S/bin:$PATH" NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_CONFIG_DIR="$S/cfg" \
        NFTBAN_LOG_DIR="$S/log" NFTBAN_DATA_DIR="$S/data" NFTBAN_CORE_BIN="$core_bin" TMPDIR="$S" \
        PORTSCAN_CLASSIC_CURSOR_DIR="$S/data/portscan/log-cursors" \
        S="$S" SUBJECT="$SUBJECT" STRICT_IFS_LINE="$STRICT_IFS_LINE" READ_SECS="$read_secs" \
        CYCLE2_BASE="${CYCLE2_BASE:-0}" ENTRY="${ENTRY:-run}" \
        bash "$DRIVER" > "$S/stdout" 2> "$S/stderr" || rc=$?
    echo "$rc" > "$S/rc"
}

# Arm completion: the subject provably executed to the end.
arm_complete() {
    local S="$WORK/$1" m=""
    [[ -f "$S/marker" ]] && m=$(<"$S/marker")
    if [[ "$m" == "COMPLETE" && "$(<"$S/rc")" == "0" ]]; then
        ok "$1: completed (marker + rc=0)"; return 0
    fi
    no "$1: did NOT complete — result NOT_EXECUTED" "rc=$(<"$S/rc") stderr=$(tail -n 3 "$S/stderr" 2>/dev/null || true)"
    return 1
}
witness() { local f="$WORK/$1/ban.witness"; if [[ -f "$f" ]]; then cat "$f"; fi; }
classify_of() { local f="$WORK/$1/classify.txt" l; [[ -f "$f" ]] || return 0; while IFS= read -r l; do [[ "$l" == "ip=$2 -> "* ]] && echo "${l#ip=$2 -> }"; done < "$f"; }
banned_as() {  # banned_as <arm> <ip> <type>
    local w; w=$(witness "$1")
    [[ "$w" == *"BAN $2 --timeout "*"--reason portscan:$3 "* ]]
}
not_banned() { local w; w=$(witness "$1"); [[ "$w" != *"BAN $2 "* ]]; }
modlog_has() { local f="$WORK/$1/log/portscan-classic.log"; [[ -f "$f" ]] && grep -F -m1 -- "$2" "$f" >/dev/null; }

FX="$WORK/fixtures"; mkdir -p "$FX"

# ---------------------------------------------------------------------------
# SLOW-STROBE — 5 ports over 120 s: NOT strobe, NOT banned (file + journald)
# ---------------------------------------------------------------------------
echo; echo "[SLOW-STROBE] 5 ports over 120 s"
IP=203.0.113.11
{ kline -120 22 $IP; kline -90 80 $IP; kline -60 443 $IP; kline -30 3306 $IP; kline 0 8080 $IP; } > "$FX/slow"
run_arm SLOW_STROBE file "$FX/slow"
run_arm SLOW_STROBE_J journal "$FX/slow"
for a in SLOW_STROBE SLOW_STROBE_J; do
    if arm_complete "$a"; then
        not_banned "$a" $IP && ok "$a: not banned" || no "$a: FALSE BAN" "$(witness "$a")"
        [[ "$(classify_of "$a" $IP)" != *strobe* ]] && ok "$a: not classified strobe" || no "$a: classified strobe" "$(classify_of "$a" $IP)"
        [[ "$(classify_of "$a" $IP)" == "none" ]] && ok "$a: all 5 events eligible (age <= D) but <= 3 ports per W window -> no class" \
            || no "$a: expected no class" "$(classify_of "$a" $IP)"
    fi
done

# ---------------------------------------------------------------------------
# STEADY-50S — 6 ports over 50 s (10 s apart): not strobe
# ---------------------------------------------------------------------------
echo; echo "[STEADY-50S] 6 ports, one every 10 s"
IP=203.0.113.12
{ kline -50 21 $IP; kline -40 22 $IP; kline -30 25 $IP; kline -20 80 $IP; kline -10 110 $IP; kline 0 443 $IP; } > "$FX/steady"
run_arm STEADY_50S file "$FX/steady"
if arm_complete STEADY_50S; then
    not_banned STEADY_50S $IP && ok "STEADY_50S: not banned" || no "STEADY_50S: FALSE BAN" "$(witness STEADY_50S)"
    [[ "$(classify_of STEADY_50S $IP)" == "generic-observe" ]] && ok "STEADY_50S: generic-observe (v1.149 gate reached, not strobe)" \
        || no "STEADY_50S: expected generic-observe" "$(classify_of STEADY_50S $IP)"
fi

# ---------------------------------------------------------------------------
# FRESH-STROBE — 5 ports in 2 s: strobe, banned (positive control)
# ---------------------------------------------------------------------------
echo; echo "[FRESH-STROBE] 5 ports in 2 s (positive control)"
IP=203.0.113.13
{ kline -2 22 $IP; kline -1 80 $IP; kline -1 443 $IP; kline 0 3306 $IP; kline 0 8080 $IP; } > "$FX/fresh"
run_arm FRESH_STROBE file "$FX/fresh"
run_arm FRESH_STROBE_J journal "$FX/fresh"
for a in FRESH_STROBE FRESH_STROBE_J; do
    if arm_complete "$a"; then
        banned_as "$a" $IP strobe && ok "$a: banned as strobe" || no "$a: strobe NOT banned" "$(witness "$a")"
    fi
done

# ---------------------------------------------------------------------------
# SUB-THRESHOLD — 4 ports fast: no ban
# ---------------------------------------------------------------------------
echo; echo "[SUB-THRESHOLD] 4 ports in 2 s"
IP=203.0.113.14
{ kline -2 22 $IP; kline -1 80 $IP; kline -1 443 $IP; kline 0 3306 $IP; } > "$FX/sub"
run_arm SUB_THRESHOLD file "$FX/sub"
if arm_complete SUB_THRESHOLD; then
    not_banned SUB_THRESHOLD $IP && ok "SUB_THRESHOLD: not banned" || no "SUB_THRESHOLD: FALSE BAN" "$(witness SUB_THRESHOLD)"
fi

# ---------------------------------------------------------------------------
# RESUME/BACKLOG — journald --after-cursor resume; one batch carries hours of
# backlog. Backlog spread must not become one vertical/block scan; a fresh
# burst inside the same batch is still detected (as what it is: strobe).
# ---------------------------------------------------------------------------
echo; echo "[RESUME/BACKLOG] resumed batch: hours of backlog + fresh burst"
IP=203.0.113.15; IP2=203.0.113.16
{
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do kline $(( -14400 + i * 1000 )) $((1000 + i)) $IP; done
    for i in $(seq 1 25); do kline $(( -7200 + i * 60 )) $((2000 + i)) $IP2; done
    kline -3 22 $IP; kline -2 80 $IP; kline -2 443 $IP; kline -1 3306 $IP; kline -1 8080 $IP
} > "$FX/resume"
mkdir -p "$WORK/RESUME/data/portscan/log-cursors"
echo "s=previous;i=1" > "$WORK/RESUME/data/portscan/log-cursors/journal.cursor"
run_arm RESUME journal "$FX/resume"
if arm_complete RESUME; then
    jargs=""; [[ -f "$WORK/RESUME/journalctl.args" ]] && jargs=$(<"$WORK/RESUME/journalctl.args")
    [[ "$jargs" == *"--after-cursor=s=previous;i=1"* ]] && ok "RESUME: precondition — resumed via --after-cursor" \
        || no "RESUME: precondition — resume path NOT exercised" "$jargs"
    banned_as RESUME $IP strobe && ok "RESUME: fresh burst banned as strobe" || no "RESUME: fresh burst not banned as strobe" "$(witness RESUME)"
    w=$(witness RESUME)
    [[ "$w" != *"portscan:vertical"* && "$w" != *"portscan:block"* ]] && ok "RESUME: backlog NOT classified vertical/block" \
        || no "RESUME: backlog produced vertical/block" "$w"
    not_banned RESUME $IP2 && ok "RESUME: backlog-only source not banned" || no "RESUME: backlog-only source banned" "$w"
    modlog_has RESUME "stale=37" && ok "RESUME: stale exclusion visible (stale=37)" \
        || no "RESUME: stale exclusion not reported" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/RESUME/log/portscan-classic.log" 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# EVENT-TIME BOUNDARY for TIME_WINDOW (shipped 60). 10 ports, one target, no
# 10 s window with >= 2 ports. span == 60 -> vertical; span == 61 -> not.
# READ_SECS=5: the last event of the 61 s arm arrived during the read.
# ---------------------------------------------------------------------------
echo; echo "[BOUNDARY] TIME_WINDOW span = window counts; window + 1 does not"
IP=203.0.113.17
offs_eq=(-60 -53 -46 -39 -32 -25 -18 -11 -4 0)
offs_p1=(-60 -53 -46 -39 -32 -25 -18 -11 -4 1)
: > "$FX/beq"; : > "$FX/bp1"
for i in "${!offs_eq[@]}"; do kline "${offs_eq[$i]}" $((100 + i)) $IP >> "$FX/beq"; kline "${offs_p1[$i]}" $((100 + i)) $IP >> "$FX/bp1"; done
offs_p1b=(-61 -54 -47 -40 -33 -26 -19 -12 -5 0)
: > "$FX/bp1b"
for i in "${!offs_p1b[@]}"; do kline "${offs_p1b[$i]}" $((100 + i)) $IP >> "$FX/bp1b"; done
run_arm BOUNDARY_EQ file "$FX/beq" 5
run_arm BOUNDARY_P1 file "$FX/bp1" 5
run_arm BOUNDARY_P1B file "$FX/bp1b" 0
if arm_complete BOUNDARY_EQ; then
    banned_as BOUNDARY_EQ $IP vertical && ok "BOUNDARY_EQ: span 60 = window -> vertical ban" || no "BOUNDARY_EQ: expected vertical" "$(witness BOUNDARY_EQ)"
fi
if arm_complete BOUNDARY_P1; then
    not_banned BOUNDARY_P1 $IP && ok "BOUNDARY_P1: span 61 = window+1 -> not banned" || no "BOUNDARY_P1: FALSE BAN" "$(witness BOUNDARY_P1)"
    [[ "$(classify_of BOUNDARY_P1 $IP)" == "generic-observe" ]] && ok "BOUNDARY_P1: 9 ports per window -> generic-observe" \
        || no "BOUNDARY_P1: expected generic-observe" "$(classify_of BOUNDARY_P1 $IP)"
fi
if arm_complete BOUNDARY_P1B; then
    not_banned BOUNDARY_P1B $IP && ok "BOUNDARY_P1B: span 61 (all past, all within D) -> not banned" || no "BOUNDARY_P1B: FALSE BAN" "$(witness BOUNDARY_P1B)"
    [[ "$(classify_of BOUNDARY_P1B $IP)" == "generic-observe" ]] && ok "BOUNDARY_P1B: W bounds the class, not freshness" \
        || no "BOUNDARY_P1B: expected generic-observe" "$(classify_of BOUNDARY_P1B $IP)"
fi

# ---------------------------------------------------------------------------
# SKIPPED-TICK — the Go ticker dropped a tick: the cycle starts ~120 s after
# the last read. Events aged 61..119 s at cycle start form a real strobe and a
# real vertical inside W; they are fresh deliveries and must still be detected.
# ---------------------------------------------------------------------------
echo; echo "[SKIPPED-TICK] fresh deliveries aged 61..119 s (one dropped tick)"
ST=203.0.113.70; SV=203.0.113.71
{
    kline -100 22 $ST; kline -99 80 $ST; kline -99 443 $ST; kline -98 3306 $ST; kline -98 8080 $ST
    for i in 0 1 2 3 4 5 6 7 8 9; do kline $(( -119 + i * 6 )) $((200 + i)) $SV; done
} > "$FX/skipped"
run_arm SKIPPED_TICK file "$FX/skipped"
if arm_complete SKIPPED_TICK; then
    banned_as SKIPPED_TICK $ST strobe && ok "SKIPPED_TICK: strobe aged ~100 s detected" || no "SKIPPED_TICK: strobe dropped as stale" "$(witness SKIPPED_TICK)"
    banned_as SKIPPED_TICK $SV vertical && ok "SKIPPED_TICK: vertical aged 65..119 s (span 54 <= W) detected" || no "SKIPPED_TICK: vertical dropped" "$(witness SKIPPED_TICK)"
fi

# ---------------------------------------------------------------------------
# D-BOUNDARY — age == D (120 s) eligible; age == D + 1 stale.
# ---------------------------------------------------------------------------
echo; echo "[D-BOUNDARY] age = D eligible, D + 1 stale"
DB=203.0.113.72
{ kline -120 22 $DB; kline -119 80 $DB; kline -119 443 $DB; kline -118 3306 $DB; kline -118 8080 $DB; } > "$FX/deq"
{ kline -121 22 $DB; kline -120 80 $DB; kline -120 443 $DB; kline -119 3306 $DB; kline -119 8080 $DB; } > "$FX/dp1"
run_arm D_EQ file "$FX/deq"
run_arm D_P1 file "$FX/dp1"
if arm_complete D_EQ; then
    banned_as D_EQ $DB strobe && ok "D_EQ: oldest event age = D -> eligible, strobe" || no "D_EQ: age = D excluded" "$(witness D_EQ)"
fi
if arm_complete D_P1; then
    not_banned D_P1 $DB && ok "D_P1: oldest event age = D+1 -> stale, 4 ports left, no ban" || no "D_P1: stale event counted" "$(witness D_P1)"
    modlog_has D_P1 "stale=1" && ok "D_P1: stale exclusion visible (stale=1)" \
        || no "D_P1: exclusion not reported" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/D_P1/log/portscan-classic.log" 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# CLEANUP-PRESSURE — MAX_TRACKED_IPS=2. Cycle 1: a strobe 55 s old (valid,
# older than processing time) is ingested while mid-ingest cleanup runs
# (READ_SECS=10: a cutoff taken from processing time would evict it), mixed
# with genuinely stale lines. Cycle 2 (same process, clock +120 s): the
# cycle-1 evidence is now stale and must expire under pressure; fresh stays.
# ---------------------------------------------------------------------------
echo; echo "[CLEANUP-PRESSURE] MAX_TRACKED_IPS=2, valid-old vs stale, two cycles"
A=203.0.113.20; B=203.0.113.21; C=203.0.113.22; D=203.0.113.23; SX=203.0.113.24; E=203.0.113.25
{
    kline -5 22 $B; kline -5 22 $C
    for i in $(seq 1 25); do kline -3600 $((3000 + i)) $SX; done
    kline -55 22 $A; kline -4 23 $D; kline -54 80 $A; kline -54 443 $A; kline -53 3306 $A; kline -53 8080 $A
} > "$FX/pressure"
mkdir -p "$WORK/CLEANUP"
{ kline 115 22 $E; kline 116 23 $E; kline 117 25 $E; kline 118 22 203.0.113.26; kline 118 22 203.0.113.27; } > "$WORK/CLEANUP/cycle2.lines"
CYCLE2_BASE=$((NOW + 120)) run_arm CLEANUP file "$FX/pressure" 10 'PORTSCAN_CLASSIC_MAX_TRACKED_IPS="2"'
if arm_complete CLEANUP; then
    ncl=0; [[ -f "$WORK/CLEANUP/cleanup.calls" ]] && ncl=$(grep -c ' mid=1$' "$WORK/CLEANUP/cleanup.calls" || true)
    (( ncl >= 2 )) && ok "CLEANUP: precondition — mid-ingest pressure cleanup ran in both cycles ($ncl calls)" || no "CLEANUP: pressure cleanup did not run mid-ingest" "calls=$ncl"
    banned_as CLEANUP $A strobe && ok "CLEANUP half 1: still-eligible (55 s old) evidence survived -> strobe ban" \
        || no "CLEANUP half 1: eligible evidence lost" "$(witness CLEANUP) / $(classify_of CLEANUP $A)"
    not_banned CLEANUP $SX && ok "CLEANUP: stale source (25 ports, 1 h old) not banned" || no "CLEANUP: stale source banned" "$(witness CLEANUP)"
    s1=""; [[ -f "$WORK/CLEANUP/state1.dump" ]] && s1=$(<"$WORK/CLEANUP/state1.dump")
    [[ "$s1" != *"[$SX]"* ]] && ok "CLEANUP: stale source not tracked after cycle 1" || no "CLEANUP: stale source still tracked" "$s1"
    s2=""; [[ -f "$WORK/CLEANUP/state2.dump" ]] && s2=$(<"$WORK/CLEANUP/state2.dump")
    if [[ -n "$s2" ]]; then
        [[ "$s2" != *"[$A]"* ]] && ok "CLEANUP half 2: cycle-1 evidence expired once stale (cycle 2)" || no "CLEANUP half 2: stale evidence survived" "$s2"
        [[ "$s2" == *"[$E]"* ]] && ok "CLEANUP half 2: fresh cycle-2 evidence kept" || no "CLEANUP half 2: fresh evidence lost" "$s2"
    else
        no "CLEANUP: cycle 2 state dump missing — NOT_EXECUTED"
    fi
fi

# ---------------------------------------------------------------------------
# UNORDERED-EVENT-TIME — out-of-order lines: min/max, never first/last.
# ---------------------------------------------------------------------------
echo; echo "[UNORDERED] out-of-order event times"
IP=203.0.113.30; IPB=203.0.113.31
{
    kline -1 22 $IP; kline -40 80 $IP; kline -2 443 $IP; kline -3 3306 $IP; kline 0 8080 $IP
    kline 0 22 $IPB; kline -3 80 $IPB; kline -1 443 $IPB; kline -2 3306 $IPB; kline -3 8080 $IPB
} > "$FX/unordered"
run_arm UNORDERED file "$FX/unordered"
if arm_complete UNORDERED; then
    not_banned UNORDERED $IP && ok "UNORDERED: first/last span 1 s but min/max span 40 s -> not strobe, not banned" \
        || no "UNORDERED: array-order span used (FALSE strobe)" "$(witness UNORDERED)"
    banned_as UNORDERED $IPB strobe && ok "UNORDERED: out-of-order burst within 3 s -> strobe" || no "UNORDERED: burst missed" "$(witness UNORDERED)"
fi

# ---------------------------------------------------------------------------
# SHADOW-PARITY — the Go request carries the real, eligible event times.
# ---------------------------------------------------------------------------
echo; echo "[SHADOW-PARITY] Go classifier request carries event times"
IP=203.0.113.40
{ kline -3600 9999 $IP; kline -40 22 $IP; kline -30 80 $IP; kline -20 443 $IP; kline -10 3306 $IP; kline 0 8080 $IP; } > "$FX/shadow"
mkdir -p "$WORK/SHADOW"; : > "$WORK/SHADOW/use_core_stub"
run_arm SHADOW file "$FX/shadow"
if arm_complete SHADOW; then
    req=""; [[ -f "$WORK/SHADOW/go.req" ]] && req=$(<"$WORK/SHADOW/go.req")
    if [[ "$req" == *"\"ip\":\"$IP\""* ]]; then
        ok "SHADOW: precondition — Go request captured for $IP"
        got=$({ grep -oE '"ts":[0-9]+' <<< "$req" || true; } | sed 's/"ts"://' | sort -n | tr '\n' ' ')
        want=$(printf '%s\n' $((NOW-40)) $((NOW-30)) $((NOW-20)) $((NOW-10)) "$NOW" | sort -n | tr '\n' ' ')
        [[ "$got" == "$want" ]] && ok "SHADOW: request ts == fixture event times (stale excluded)" || no "SHADOW: request ts wrong" "got=[$got] want=[$want]"
    else
        no "SHADOW: Go request not captured — NOT_EXECUTED" "$req"
    fi
fi

# ---------------------------------------------------------------------------
# MALFORMED-TIME — no parseable event time: excluded (never re-stamped with
# now), enough lines to cross block/vertical/strobe and horizontal thresholds.
# ---------------------------------------------------------------------------
echo; echo "[MALFORMED-TIME] unparseable event time is excluded, never 'now'"
M1=203.0.113.50; M2=203.0.113.51
{
    for i in $(seq 1 13); do rawline "Sep 99 10:00:00 " $((4000 + i)) $M1; done
    for i in $(seq 14 25); do rawline "" $((4000 + i)) $M1; done
    for t in 11 12 13 14 15 16; do rawline "" 22 $M2 "198.51.100.$t"; done
} > "$FX/malformed"
run_arm MALFORMED file "$FX/malformed"
if arm_complete MALFORMED; then
    not_banned MALFORMED $M1 && ok "MALFORMED: 25 ports without event time -> no block/vertical/strobe ban" || no "MALFORMED: banned on processing time" "$(witness MALFORMED)"
    not_banned MALFORMED $M2 && ok "MALFORMED: 6 targets without event time -> no horizontal ban" || no "MALFORMED: horizontal ban on processing time" "$(witness MALFORMED)"
    modlog_has MALFORMED "malformed=31" && ok "MALFORMED: exclusion visible (malformed=31)" \
        || no "MALFORMED: exclusion not reported" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/MALFORMED/log/portscan-classic.log" 2>/dev/null || true)"
    ev=0; [[ -f "$WORK/MALFORMED/log/portscan-events.log" ]] && ev=$(grep -c 'src=' "$WORK/MALFORMED/log/portscan-events.log" || true)
    [[ "$ev" == "31" ]] && ok "MALFORMED: micro-events still emitted (31) — aggregation input unchanged" || no "MALFORMED: micro-event emission changed" "ev=$ev"
fi

# ---------------------------------------------------------------------------
# FUTURE-TIME — event time > processing now is excluded; ts == now counts.
# ---------------------------------------------------------------------------
echo; echo "[FUTURE-TIME] +1 s future excluded; == now eligible"
# Year-bearing (ISO) stamps: strict future exclusion.
isostamp() { date -d "@$1" "+%Y-%m-%dT%H:%M:%S"; }
kline_iso() { rawline "$(isostamp $((NOW + $1))) " "$2" "$3"; }
F1=203.0.113.60; F0=203.0.113.61
{
    kline_iso 1 22 $F1; kline_iso 1 80 $F1; kline_iso 2 443 $F1; kline_iso 2 3306 $F1; kline_iso 3 8080 $F1
    kline_iso 0 22 $F0; kline_iso 0 80 $F0; kline_iso 0 443 $F0; kline_iso 0 3306 $F0; kline_iso 0 8080 $F0
} > "$FX/future"
run_arm FUTURE file "$FX/future"
if arm_complete FUTURE; then
    not_banned FUTURE $F1 && ok "FUTURE: future-dated strobe (+1..+3 s) not banned" || no "FUTURE: future evidence enforced" "$(witness FUTURE)"
    banned_as FUTURE $F0 strobe && ok "FUTURE: boundary ts == now eligible -> strobe" || no "FUTURE: ts == now excluded" "$(witness FUTURE)"
    modlog_has FUTURE "future=5" && ok "FUTURE: exclusion visible (future=5)" \
        || no "FUTURE: exclusion not reported" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/FUTURE/log/portscan-classic.log" 2>/dev/null || true)"
fi

# Year-less (syslog) stamps ahead of now: the most recent year <= now is the
# previous one, so the record is ~1 year old -> stale, never enforced.
echo; echo "[YEARLESS-FUTURE] year-less stamp ahead of now -> previous year -> stale"
YF=203.0.113.62
{ kline 1 22 $YF; kline 1 80 $YF; kline 2 443 $YF; kline 2 3306 $YF; kline 3 8080 $YF; } > "$FX/ylfuture"
run_arm YEARLESS_FUTURE file "$FX/ylfuture"
if arm_complete YEARLESS_FUTURE; then
    not_banned YEARLESS_FUTURE $YF && ok "YEARLESS_FUTURE: not enforced" || no "YEARLESS_FUTURE: enforced" "$(witness YEARLESS_FUTURE)"
    modlog_has YEARLESS_FUTURE "stale=5" && ok "YEARLESS_FUTURE: excluded as stale (previous year), visible" \
        || no "YEARLESS_FUTURE: exclusion not reported as stale" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/YEARLESS_FUTURE/log/portscan-classic.log" 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# YEAR-ROLLOVER — "Dec 31 23:59:50" read at Jan 1 00:00:30 (current year) is
# 40 s old and eligible, not ~1 year in the future.
# ---------------------------------------------------------------------------
echo; echo "[YEAR-ROLLOVER] Dec 31 23:59:50 read at Jan 1 00:00:30"
RY=$(date +%Y)
ROLL_NOW=$(date -d "${RY}-01-01 00:00:30" +%s)
YR=203.0.113.63
{
    rawline "Dec 31 23:59:50 " 22 $YR; rawline "Dec 31 23:59:50 " 80 $YR; rawline "Dec 31 23:59:51 " 443 $YR
    rawline "Dec 31 23:59:51 " 3306 $YR; rawline "Dec 31 23:59:52 " 8080 $YR
} > "$FX/rollover"
ARM_NOW="$ROLL_NOW" run_arm YEAR_ROLLOVER file "$FX/rollover"
if arm_complete YEAR_ROLLOVER; then
    banned_as YEAR_ROLLOVER $YR strobe && ok "YEAR_ROLLOVER: Dec 31 burst (age 38..40 s) eligible -> strobe" \
        || no "YEAR_ROLLOVER: rollover burst lost" "$(witness YEAR_ROLLOVER) / $(grep -F PORTSCAN_EVENT_TIME "$WORK/YEAR_ROLLOVER/log/portscan-classic.log" 2>/dev/null || true)"
    if modlog_has YEAR_ROLLOVER "PORTSCAN_EVENT_TIME"; then
        no "YEAR_ROLLOVER: events excluded" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/YEAR_ROLLOVER/log/portscan-classic.log")"
    else
        ok "YEAR_ROLLOVER: no event excluded (neither future nor stale)"
    fi
fi

# ---------------------------------------------------------------------------
# YEAR-LESS contract: most recent NON-FUTURE occurrence (deterministic clocks).
# ---------------------------------------------------------------------------
burst() {  # burst <stamp-prefix> <src>  -> 5 ports, same stamp text
    local p; for p in 22 80 443 3306 8080; do rawline "$1 " "$p" "$2"; done
}
echo; echo "[YEAR-JAN1-ON-DEC31] 'Jan 01 00:00:10' read at Dec 31 23:59:30 -> current year's Jan 1 -> stale"
YJ=203.0.113.64
burst "Jan 01 00:00:10" $YJ > "$FX/jan1"
ARM_NOW=$(date -d "$(date +%Y)-12-31 23:59:30" +%s) run_arm YEAR_JAN1_ON_DEC31 file "$FX/jan1"
if arm_complete YEAR_JAN1_ON_DEC31; then
    not_banned YEAR_JAN1_ON_DEC31 $YJ && ok "YEAR_JAN1_ON_DEC31: ~1 year old -> not enforced" || no "YEAR_JAN1_ON_DEC31: enforced" "$(witness YEAR_JAN1_ON_DEC31)"
    modlog_has YEAR_JAN1_ON_DEC31 "stale=5" && ok "YEAR_JAN1_ON_DEC31: counted stale=5" \
        || no "YEAR_JAN1_ON_DEC31: not reported stale" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/YEAR_JAN1_ON_DEC31/log/portscan-classic.log" 2>/dev/null || true)"
fi

echo; echo "[LEAP-SAME-YEAR] 'Feb 29 23:59:50' read at 2028-03-01 00:00:30 -> 2028, age 40 s"
YL=203.0.113.65
burst "Feb 29 23:59:50" $YL > "$FX/leap"
ARM_NOW=$(date -d "2028-03-01 00:00:30" +%s) run_arm LEAP_SAME_YEAR file "$FX/leap"
if arm_complete LEAP_SAME_YEAR; then
    banned_as LEAP_SAME_YEAR $YL strobe && ok "LEAP_SAME_YEAR: resolved to Feb 29 2028 (eligible) -> strobe" \
        || no "LEAP_SAME_YEAR: not eligible" "$(witness LEAP_SAME_YEAR) / $(grep -F PORTSCAN_EVENT_TIME "$WORK/LEAP_SAME_YEAR/log/portscan-classic.log" 2>/dev/null || true)"
fi

echo; echo "[LEAP-NONLEAP] 'Feb 29 23:59:50' read at 2027-03-01 00:00:30 -> 2024 (most recent leap year) -> stale"
burst "Feb 29 23:59:50" $YL > "$FX/leapn"
ARM_NOW=$(date -d "2027-03-01 00:00:30" +%s) run_arm LEAP_NONLEAP file "$FX/leapn"
if arm_complete LEAP_NONLEAP; then
    not_banned LEAP_NONLEAP $YL && ok "LEAP_NONLEAP: not enforced" || no "LEAP_NONLEAP: enforced" "$(witness LEAP_NONLEAP)"
    modlog_has LEAP_NONLEAP "malformed=0 stale=5" && ok "LEAP_NONLEAP: resolved (not malformed) and counted stale=5" \
        || no "LEAP_NONLEAP: wrong disposition" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/LEAP_NONLEAP/log/portscan-classic.log" 2>/dev/null || true)"
fi

echo; echo "[IMPOSSIBLE-DATE] Feb 30 / Apr 31 / hour 25 -> malformed, excluded, never now"
YI=203.0.113.66
{
    rawline "Feb 30 10:00:00 " 22 $YI; rawline "Apr 31 10:00:01 " 80 $YI; rawline "Mar 10 25:00:00 " 443 $YI
    rawline "Feb 30 10:00:02 " 3306 $YI; rawline "Apr 31 10:00:03 " 8080 $YI; rawline "Mar 10 25:00:04 " 8443 $YI
} > "$FX/impossible"
ARM_NOW=$(date -d "2027-06-01 12:00:00" +%s) run_arm IMPOSSIBLE_DATE file "$FX/impossible"
if arm_complete IMPOSSIBLE_DATE; then
    not_banned IMPOSSIBLE_DATE $YI && ok "IMPOSSIBLE_DATE: no ban" || no "IMPOSSIBLE_DATE: banned (re-stamped?)" "$(witness IMPOSSIBLE_DATE)"
    modlog_has IMPOSSIBLE_DATE "malformed=6" && ok "IMPOSSIBLE_DATE: counted malformed=6 (UNMEASURED, excluded)" \
        || no "IMPOSSIBLE_DATE: not reported malformed" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/IMPOSSIBLE_DATE/log/portscan-classic.log" 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# OFFLINE `nftban portscan check --ban` with a file (nftban_portscan_check --ban ->
# process_logs, which can ban; without --ban see REPORT-ONLY below). Intended safety semantic: offline historical input is not
# automatically current enforcement evidence; the analysis/report is still
# produced. A recent valid scan in the file is enforced per normal policy.
# ---------------------------------------------------------------------------
echo; echo "[OFFLINE-STALE-FILE] historical threshold-crossing scan -> report, no current ban"
OS=203.0.113.80
: > "$FX/offline_stale"
for i in $(seq 1 25); do kline $(( -172800 + i / 5 )) $((5000 + i)) $OS >> "$FX/offline_stale"; done
ENTRY=check-ban run_arm OFFLINE_STALE file "$FX/offline_stale"
if arm_complete OFFLINE_STALE; then
    co=""; [[ -f "$WORK/OFFLINE_STALE/check.out" ]] && co=$(<"$WORK/OFFLINE_STALE/check.out")
    [[ "$co" == *"Processing log file: $WORK/OFFLINE_STALE/kern.log"* ]] && ok "OFFLINE_STALE: precondition — check entry point processed the file" \
        || no "OFFLINE_STALE: check entry point not exercised" "$co"
    not_banned OFFLINE_STALE $OS && ok "OFFLINE_STALE: 25-port scan from 2 days ago -> NO current ban" || no "OFFLINE_STALE: historical file banned now" "$(witness OFFLINE_STALE)"
    modlog_has OFFLINE_STALE "stale=25" && ok "OFFLINE_STALE: analysis reported (stale=25)" \
        || no "OFFLINE_STALE: exclusion not reported" "$(grep -F PORTSCAN_EVENT_TIME "$WORK/OFFLINE_STALE/log/portscan-classic.log" 2>/dev/null || true)"
    ev=0; [[ -f "$WORK/OFFLINE_STALE/log/portscan-events.log" ]] && ev=$(grep -c 'src=' "$WORK/OFFLINE_STALE/log/portscan-events.log" || true)
    [[ "$ev" == "25" ]] && ok "OFFLINE_STALE: all 25 lines still emitted as micro-events" || no "OFFLINE_STALE: emission changed" "ev=$ev"
fi
echo; echo "[OFFLINE-FRESH-FILE] recent valid scan in the file -> enforced per policy"
OF=203.0.113.81
{ kline -2 22 $OF; kline -1 80 $OF; kline -1 443 $OF; kline 0 3306 $OF; kline 0 8080 $OF; } > "$FX/offline_fresh"
ENTRY=check-ban run_arm OFFLINE_FRESH file "$FX/offline_fresh"
if arm_complete OFFLINE_FRESH; then
    co=""; [[ -f "$WORK/OFFLINE_FRESH/check.out" ]] && co=$(<"$WORK/OFFLINE_FRESH/check.out")
    [[ "$co" == *"Processing log file: $WORK/OFFLINE_FRESH/kern.log"* ]] && ok "OFFLINE_FRESH: precondition — check entry point processed the file" \
        || no "OFFLINE_FRESH: check entry point not exercised" "$co"
    banned_as OFFLINE_FRESH $OF strobe && ok "OFFLINE_FRESH: recent strobe enforced" || no "OFFLINE_FRESH: recent scan not enforced" "$(witness OFFLINE_FRESH)"
fi
echo; echo "[REPORT-ONLY] the same recent scan without --ban -> named, nothing banned, nothing written"
for a in REPORT_ONLY REPORT_ONLY_J; do
    src="file"; [[ "$a" == *_J ]] && src=journal
    ENTRY=check run_arm "$a" "$src" "$FX/offline_fresh"
    arm_complete "$a" || continue
    co=""; [[ -f "$WORK/$a/check.out" ]] && co=$(<"$WORK/$a/check.out")
    [[ "$co" == *"Found: $OF, strobe scan"* && "$co" == *"nothing was banned"* ]] && ok "$a: the scan is named" || no "$a: scan not reported" "$co"
    not_banned "$a" $OF && ok "$a: no ban" || no "$a: a report banned" "$(witness "$a")"
    left=$(find "$WORK/$a/data" "$WORK/$a/log" -type f ! -name portscan-classic.log 2>/dev/null) || left=""
    [[ -z "$left" ]] && ok "$a: no event, state or read position is written" || no "$a: written" "$left"
done

echo; echo "================================================================="
echo "Results: PASS=$PASS  FAIL=$FAIL"
if (( FAIL > 0 )); then
    echo "Failed:"; for t in "${FAILED[@]}"; do echo "  - $t"; done
    exit 1
fi
echo "All tests passed."
exit 0
