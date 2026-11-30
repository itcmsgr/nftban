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
# meta:description="v1.239 PortScan classic L1 input integrity. Drives the REAL classic cycle (nftban_portscan_classic_run over a fixture kernel log; file and journald sources) in fresh bash processes under set -Eeuo pipefail and the strict.sh IFS; only side effects are stubbed (ban -> witness file, journalctl honouring --after-cursor, nft/logger shims). H1 BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING: a cycle aborted during the analysis does not advance the read position (file offset or journal cursor), the next cycle replays the batch and bans, a replay after a partly completed batch does not ban an already-banned address twice, and a later cycle with no new records reads nothing. H2 BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN: a refused ban does not abort the cycle, the other detection in the same batch is still banned, the refusal is logged (PORTSCAN_BAN_FAILED) and not recorded as blocked, and nftban_portscan_run still runs every source and returns rc 1. H3 BUG-PORTSCAN-CLASSIC-INPUT-WINDOW-COUNTS-FOREIGN-LINES: PortScan lines followed by 6000 foreign kernel lines are all processed (the bound counts matching lines), and a batch over the matching-line bound reports PORTSCAN_INPUT_SKIPPED with the count. In-memory unit test with reserved documentation IPs only; no traffic, no firewall change."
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
nftban_portscan_classic_run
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
        echo "PORTSCAN_CLASSIC_LOG_FILE=\"$S/kern.log\""
        echo "PORTSCAN_CLASSIC_LOG_FILE_ALT=\"$S/none1,$S/none2\""
        if [[ "$2" == "journal" ]]; then echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="true"'
        else echo 'PORTSCAN_CLASSIC_USE_JOURNALCTL="false"'; fi
        echo "PORTSCAN_CLASSIC_STATE_FILE=\"$S/data/portscan-state.db\""
        echo "PORTSCAN_CLASSIC_MODULE_LOG=\"$S/log/portscan-classic.log\""
    } > "$S/cfg/conf.d/portscan/classic.conf.local"
    : > "$S/kern.log"
    printf '#!/bin/sh\nexit 0\n' > "$S/bin/logger"
    printf '#!/bin/sh\nexit 0\n' > "$S/bin/nft"
    # journalctl -k stub over the fixture file; cursor "n=<lines consumed>"; honours --after-cursor.
    cat > "$S/bin/journalctl" <<STUB
#!/usr/bin/env bash
start=0
for a in "\$@"; do case "\$a" in --after-cursor=n=*) start="\${a#--after-cursor=n=}" ;; esac; done
echo "\$*" >> "$S/journalctl.args"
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
        S="$S" SUBJECT="$SUBJECT" STRICT_IFS_LINE="$STRICT_IFS_LINE" BAN_MODE="${2:-ok}" \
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
    first=$(sed -n 's/^BAN \([^ ]*\) .*/\1/p' "$WORK/$B/ban.witness" 2>/dev/null | head -1)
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
    refused=$(sed -n 's/^REFUSED \([^ ]*\)$/\1/p' "$WORK/$C/ban.witness" 2>/dev/null | head -1)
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
    [[ "$rc" == 1 ]] && ok "the cycle result is rc 1 (nftband records it as the module error)" \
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

echo
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
