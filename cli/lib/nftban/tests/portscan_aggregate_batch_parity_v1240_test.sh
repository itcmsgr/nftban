#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: the stealth aggregate checks the whitelist once per address and
#          converts event times in one pass, with the same result
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_aggregate_batch_parity_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.240 (PERF-PORTSCAN-AGGREGATE-PER-EVENT-WHITELIST-AND-DATE). The maintenance step [7/10] runs nftban_portscan_aggregate --since 24h --ban every 15 min; per EVENT it ran the whitelist check (nft get element + grep) and a date -d conversion: 32.7 s + 14.2 s at the 10000-event cap. Runs the REAL aggregate entry as maintenance.sh calls it (set -Eeuo pipefail, inside if, 2>/dev/null) in a fresh bash with the REAL nftban_is_whitelisted (lib/nft_schema.sh), a FAKE nft first on PATH (no real nft reachable) and a 10000-line file source (documentation IPs only: IPv4 + IPv6 scanners, repeated addresses, addresses whitelisted by whitelist.d and by the nft set, unreadable times, records older than 24 h, lines without src, single-event noise). Asserts by construction: the banned set, the skip counts in the log line, no whitelisted address banned, whitelist reads once per distinct address, a time bound with >=5x headroom (PORTSCAN_AGG_TIME_BUDGET_MS). Batch time reader == per-record reader on every distinct record time. Whitelist read failure (fake nft always fails): the same fail behaviour (set members are not whitelisted, whitelist.d still is). With PORTSCAN_AGG_REF_SRC=<previous nftban_portscan_classic.sh> it also runs that file on the same input and requires identical bans, return code and log lines. PORTSCAN_AGG_SUBJECT_SRC overrides the file under test. Sandbox only; no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan_classic.sh, cli/lib/nftban/lib/nft_schema.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,date,awk,sort,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_portscan_classic.sh,cli/lib/nftban/lib/nft_schema.sh"
# meta:inventory.binaries="bash,mktemp,date,awk,sort,grep"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,PORTSCAN_AGG_TIME_BUDGET_MS,PORTSCAN_AGG_REF_SRC,PORTSCAN_AGG_SUBJECT_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_aggregate_batch_parity_v1240_test"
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
set -uo pipefail
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${PORTSCAN_AGG_SUBJECT_SRC:-$LIBDIR/core/nftban_portscan_classic.sh}"
REF="${PORTSCAN_AGG_REF_SRC:-}"
# Measured on lab4 (10000 events, fake nft = bash script): fixed code 6.3 s; per-event code 170 s.
# Budget = 5x the fixed time; the per-event code is still 5x over it.
BUDGET_MS="${PORTSCAN_AGG_TIME_BUDGET_MS:-32000}"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/etc/whitelist.d" "$W/bin"
# PATH = links to the tools only + a fake nft; no journalctl (file source, as on EL enforcing).
for b in bash date awk sort tr grep wc cat mkdir dirname tail head sed cut stat dd; do
    p=$(command -v "$b") && ln -s "$p" "$W/bin/$b"
done
cat > "$W/bin/nft" <<'FAKE'
#!/bin/bash
# fake nft: "get element -- <family> nftban <set> { <ip> }" -> member of $NFT_WL; logs each call
printf '%s\n' "$*" >> "$NFT_CALLS"
[[ "${NFT_FAIL:-0}" == "1" ]] && { echo "Error: fake read failure" >&2; exit 1; }
a="${*: -1}"; a="${a#\{ }"; a="${a% \}}"
grep -qxF -- "$a" "$NFT_WL" && exit 0
exit 1
FAKE
chmod 0755 "$W/bin/nft"
printf '%s\n' 203.0.113.11 203.0.113.12 2001:db8::3:1 > "$W/nftwl"
printf '%s\n' 203.0.113.1 203.0.113.2 203.0.113.3 203.0.113.4 203.0.113.5/32 > "$W/etc/whitelist.d/test.conf"

# ---- 10000 events, deterministic, shuffled (documentation IPs only) ---------------------------
now=$(date +%s)
awk -v now="$now" 'BEGIN {
    srand(42)
    # kind: R = readable time, B1 = no readable ts= (empty), B2 = ts= present but not a date, O = 2 days old
    for (i = 1; i <= 40; i++) for (k = 0; k < 180; k++) ev("198.51.100." i, 30000 + k % 60, "R")
    for (i = 1; i <= 10; i++) for (k = 0; k < 150; k++) ev("2001:db8::1:" i, 31000 + k % 50, "R")
    for (i = 1; i <= 5; i++)  for (k = 0; k < 60; k++)  ev("203.0.113." i, 32000 + k % 40, (k < 4 ? "B2" : "R"))
    for (i = 11; i <= 12; i++) for (k = 0; k < 60; k++) ev("203.0.113." i, 33000 + k % 40, "R")
    for (k = 0; k < 60; k++) ev("2001:db8::3:1", 33500 + k % 40, "R")
    for (k = 0; k < 50; k++) ev("192.0.2.50", 34000 + k, "B1")
    for (k = 0; k < 50; k++) ev("192.0.2.51", 34100 + k, "B2")
    for (k = 0; k < 60; k++) ev("192.0.2.52", 34200 + k, (k % 2 ? "B2" : "R"))
    for (k = 0; k < 60; k++) ev("192.0.2.60", 34300 + k, "O")
    for (k = 0; k < 50; k++) ev("", 34400 + k, "R")
    n = 0
    while (cnt < 10000) { n++; ip = (n % 2 ? "192.0.2." (100 + n % 100) : "2001:db8::2:" (n % 120)); ev(ip, 35000 + n % 7, "R") }
}
function ev(ip, port, kind,   t, ts) {
    cnt++
    if (kind == "O") t = now - 2 * 86400 - int(rand() * 3600)
    else t = now - 600 - int(rand() * 72000)
    printf "%.9f\t%s\t%s\t%s\t%s\n", rand(), ip, port, kind, t
}' | sort -k1,1 > "$W/plan"
# one date pass makes the times; awk writes the records
cut -f5 "$W/plan" | sed 's/^/@/' | date -u -f - +%Y-%m-%dT%H:%M:%S+00:00 > "$W/times"
awk -F'\t' 'NR == FNR { t[FNR] = $0; next } {
    ts = ($4 == "B1") ? "ts=notatime" : ($4 == "B2") ? "ts=2026-99-99T99:99:99+00:00" : "ts=" t[FNR]
    src = ($2 == "") ? "" : " src=" $2
    printf "%s%s dst=192.0.2.1 proto=TCP dpt=%s flags=SYN\n", ts, src, $3
}' "$W/times" "$W/plan" > "$W/events"
lines=$(wc -l < "$W/events"); distinct=$(grep -o 'src=[0-9a-fA-F.:]*' "$W/events" | sort -u | wc -l)
echo "input: $lines events, $distinct distinct sources"

# ---- one maintenance-style run of <file>; out in $W/run.<tag>/ ---------------------------------
run_arm() { local file="$1" tag="$2" fail="$3" d="$W/run.$2" t0 t1
    rm -rf "${d:?}"; mkdir -p "$d/log"
    cp "$W/events" "$d/log/portscan-events.log"; : > "$d/log/bans.log"; : > "$d/act"; : > "$d/nftcalls"
    t0=$(date +%s%N)
    env -i PATH="$W/bin" HOME="$W" NFTBAN_LOG_DIR="$d/log" NFTBAN_LIB_DIR="$LIBDIR" \
        NFTBAN_CONFIG_DIR="$W/etc" D="$d" NFT_FAIL="$fail" NFT_CALLS="$d/nftcalls" NFT_WL="$W/nftwl" \
        bash -c '
        set -Eeuo pipefail
        source "$2/lib/nft_schema.sh" >/dev/null 2>&1 || true
        source "$1" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
        declare -f nftban_is_whitelisted >/dev/null || { echo NO_WHITELIST_READER; exit 9; }
        nftban_ban() { echo "$1" >> "$D/act"
            printf "%s|%s|portscan|%s|ZZ|BANNED|portscan:stealth|t\n" "$(date +%Y-%m-%d)" "$(date +%H:%M:%S)" "$1" >> "$NFTBAN_LOG_DIR/bans.log"; }
        if nftban_portscan_aggregate --since 24h --ban 2>/dev/null; then echo RC_OK; else echo RC_FAIL; fi
        ' _ "$file" "$LIBDIR" > "$d/rc" 2>&1
    t1=$(date +%s%N)
    echo $(( (t1 - t0) / 1000000 )) > "$d/ms"
    sort "$d/act" > "$d/bans"
    # log lines without the wall-clock prefix; the coverage line carries "now" (minute) -> times masked
    sed -E 's/^\[[^]]*\] //; /aggregate coverage:/ s/[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}|[0-9]{2}:[0-9]{2}|\([0-9]+ min/T/g' \
        "$d/log/portscan-classic.log" > "$d/lines"
}

# ---- expected by construction -------------------------------------------------------------------
exp_bans() { { for i in $(seq 1 40); do echo "198.51.100.$i"; done
               for i in $(seq 1 10); do echo "2001:db8::1:$i"; done
               echo 192.0.2.52
               [[ "$1" == "1" ]] && printf '%s\n' 203.0.113.11 203.0.113.12 2001:db8::3:1; } | sort; }
# unreadable, not whitelisted: 192.0.2.50 (50) + 192.0.2.51 (50) + 192.0.2.52 (30); whitelisted ones never count
skip_line="aggregate: skipped 60 event(s) outside the 24 h window and 130 with an unreadable time"

check_arm() { local tag="$1" fail="$2" d="$W/run.$1" ms calls
    ms=$(cat "$d/ms"); calls=$(wc -l < "$d/nftcalls")
    echo "  [$tag] ${ms} ms, nft whitelist reads=$calls, rc=$(cat "$d/rc")"
    [[ "$(cat "$d/rc")" == "RC_OK" ]] && ok "[$tag] maintenance-style call returns 0" || no "[$tag] rc" "$(cat "$d/rc")"
    diff <(exp_bans "$fail") "$d/bans" >/dev/null && ok "[$tag] banned set = expected ($(wc -l < "$d/bans") addresses)" \
        || no "[$tag] banned set differs" "$(diff <(exp_bans "$fail") "$d/bans" | sed -n "1,5p" | tr '\n' ' ')"
    grep -qxF "[CLASSIC] [INFO] $skip_line" "$d/lines" && ok "[$tag] skip counts: 60 old, 130 unreadable (whitelisted unreadable not counted)" \
        || no "[$tag] skip line" "$(grep 'aggregate: skipped' "$d/lines")"
    grep -qE '203\.0\.113\.[1-5]$' "$d/bans" && no "[$tag] a whitelist.d address was banned" || ok "[$tag] whitelist.d addresses never banned"
    grep -qxF "[CLASSIC] [INFO] Aggregation complete: detected=$(wc -l < "$d/bans") banned=$(wc -l < "$d/bans") already_acted=0" "$d/lines" \
        && ok "[$tag] completion line matches the bans" || no "[$tag] completion line" "$(grep 'Aggregation complete' "$d/lines")"
}

echo "=== 1. subject on 10000 events (whitelist reads succeed) ==="
run_arm "$SRC" subject 0
check_arm subject 0
calls=$(wc -l < "$W/run.subject/nftcalls")
(( calls == distinct )) && ok "whitelist read once per distinct address ($calls reads, $distinct addresses; per event = $((lines - 50)))" \
    || no "whitelist reads per run" "$calls reads for $distinct addresses"
ms=$(cat "$W/run.subject/ms")
(( ms <= BUDGET_MS )) && ok "time bound: ${ms} ms <= ${BUDGET_MS} ms" || no "time bound" "${ms} ms > ${BUDGET_MS} ms"

echo "=== 2. whitelist reads fail (fake nft always errors) -> same fail behaviour ==="
run_arm "$SRC" subject_fail 1
check_arm subject_fail 1

echo "=== 3. batch time reader == per-record reader on every distinct record time ==="
if env -i PATH="$W/bin" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_LOG_DIR="$W" bash -c '
    source "$1" >/dev/null 2>&1 || exit 9
    declare -f _nftban_portscan_agg_ts_epochs >/dev/null || exit 8
    mapfile -t ts < <(grep -oE "ts=[0-9T:+-]+" "$2" | cut -c4- | sort -u; printf "%s\n" "" 0 1 1970-01-01T00:00:00+00:00 1969-12-31T23:59:59+00:00 2026 + - T 12:00 2026-12-03 9999-99-99)
    _nftban_portscan_agg_ts_epochs "${ts[@]}"
    (( ${#_PS_AGG_EPOCHS[@]} == ${#ts[@]} )) || { echo "count ${#_PS_AGG_EPOCHS[@]} != ${#ts[@]}"; exit 1; }
    for i in "${!ts[@]}"; do
        _nftban_portscan_agg_ts_epoch "${ts[i]}"
        [[ "$_PS_AGG_EPOCH" == "${_PS_AGG_EPOCHS[i]}" ]] || { echo "differs at [${ts[i]}]: ${_PS_AGG_EPOCHS[i]} vs $_PS_AGG_EPOCH"; exit 1; }
    done
    echo "${#ts[@]}"' _ "$SRC" "$W/events" > "$W/tsparity" 2>&1; then
    ok "identical for $(cat "$W/tsparity") distinct values (incl. empty, epoch 0, pre-1970, partial dates)"
else
    rc=$?; [[ $rc -eq 8 ]] && no "batch time reader absent in subject" || no "batch vs per-record" "$(cat "$W/tsparity")"
fi

if [[ -n "$REF" ]]; then
    echo "=== 4. parity with the reference file ($REF) ==="
    for f in 0 1; do
        tag=ref$f; s=subject; [[ $f == 1 ]] && s=subject_fail
        run_arm "$REF" "$tag" "$f"
        echo "  [$tag] (NFT_FAIL=$f) $(cat "$W/run.$tag/ms") ms, nft whitelist reads=$(wc -l < "$W/run.$tag/nftcalls")"
        cmp -s "$W/run.$tag/rc" "$W/run.$s/rc" && ok "[$tag] same return" || no "[$tag] return differs"
        cmp -s "$W/run.$tag/bans" "$W/run.$s/bans" && ok "[$tag] same banned addresses ($(wc -l < "$W/run.$tag/bans"))" \
            || no "[$tag] banned addresses differ" "$(diff "$W/run.$tag/bans" "$W/run.$s/bans" | sed -n "1,5p" | tr '\n' ' ')"
        cmp -s "$W/run.$tag/lines" "$W/run.$s/lines" && ok "[$tag] same log lines ($(wc -l < "$W/run.$tag/lines"), order included)" \
            || no "[$tag] log lines differ" "$(diff "$W/run.$tag/lines" "$W/run.$s/lines" | sed -n "1,6p" | tr '\n' ' ')"
    done
fi

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
