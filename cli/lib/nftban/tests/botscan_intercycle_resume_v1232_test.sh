#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# meta:name="botscan_intercycle_resume_v1232_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="v1.235 arm 7: the pin attempt budget is per object (same object continues its count, a different object starts at 1). v1.232 continuation of the large-spool convergence blocker. Depth-first WITHIN a cycle landed in 83a09a02, but BETWEEN cycles the rotation advanced past a half-drained object, which then waited a full rotation (~40 cycles on srv3). The first completion-priority attempt used a binary in-progress/fresh predicate that has NO discriminatory power on a real backlog, where every object is already in-progress. Asserts the pin contract: a mid-object stop pins that object, the next cycle resumes IT, it runs to EOF and retires, and only then does rotation advance - with explicit bounded escapes so a bad object can never deadlock the queue, and with a fresh arrival unable to steal priority from a pinned object."
# meta:ta.id="botscan_intercycle_resume_v1232_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-intercycle-resume"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/core/nftban_botscan.sh"
# meta:inventory.binaries="bash,stat,find"
# meta:inventory.env_vars="NFTBAN_DATA_DIR,BOTSCAN_SPOOL_DIR,NFTBAN_HTTP_LOG_OFFSET_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
PASS=0; FAIL=0; NOT_EXECUTED=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
no(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
ne(){ echo "  [NOT_EXECUTED] $1"; NOT_EXECUTED=$((NOT_EXECUTED+1)); }
fin(){ echo; echo "=== PASS=$PASS FAIL=$FAIL NOT_EXECUTED=$NOT_EXECUTED ==="; [[ "$FAIL" -eq 0 ]] && { echo "RESULT: PASS"; exit 0; }; echo "RESULT: FAIL"; exit 1; }

SD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE="$SD/../core/nftban_botscan.sh"; HTTP="$SD/../lib/nftban_http_logs.sh"
[[ -f "$CORE" && -f "$HTTP" ]] || { ne "subject absent"; fin; }
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
export NFTBAN_DATA_DIR="$SB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$SD/.."
mkdir -p "$SB/etc" "$SB/botscan/spool" "$SB/botscan/proc-offsets"
SPOOL="$SB/botscan/spool"; OFF="$SB/botscan/proc-offsets"; PIN="$SB/botscan/scan-pin"
export BOTSCAN_SPOOL_DIR="$SPOOL" NFTBAN_HTTP_LOG_OFFSET_DIR="$OFF"
export BOTSCAN_BATCH_SIGNAL_MODE=true NFTBAN_HTTP_LOG_READ_FORWARD=true BOTSCAN_ENABLED=true
CAP=4096
# shellcheck source=/dev/null
source "$HTTP" >/dev/null 2>&1 || { ne "cannot source http_logs"; fin; }
# shellcheck source=/dev/null
source "$CORE" >/dev/null 2>&1 || true
set +e   # the module arms errexit at file scope; observe, do not die
declare -F nftban_botscan_process_logs >/dev/null || { ne "process_logs undefined"; fin; }
# ⛔ SIMULATED SCAN CLOCK — the budget is spent by WORK, never by the runner's wall clock
# (TEST-BOTSCAN-INTERCYCLE-RESUME-PART3-TIMING-DEPENDENT). The scan deadline is
# `$(( SECONDS - start_secs )) -ge BOTSCAN_SCAN_BUDGET_SECS`, checked after every pass
# (nftban_botscan.sh process_logs). With bash's real SECONDS, WHERE cycle 1 stopped depended
# on runner speed: when the 2 s budget ran out while the last chunk of _var_log_o01.log was
# being read, cycle 1 ended exactly at that object's EOF, correctly wrote NO pin, and cycle 2
# correctly started at o02 — a disjoint set, so case 3 failed on a correct product (CI, 4x).
# Unsetting SECONDS drops its special (wall-clock) property; it is then a plain variable that
# only the stub below advances: 1 simulated second per SIM_ENTRIES_PER_SEC processed entries.
# A 2 s budget therefore always stops after ~200 entries (~5 chunks at CAP), on any host and
# under any load: mid-object in every case below, never at an object boundary.
unset SECONDS; SECONDS=0
SIM_ENTRIES_PER_SEC=100; _sim_entries=0
nftban_botscan_process_entry(){
    _sim_entries=$(( _sim_entries + 1 ))
    if (( _sim_entries % SIM_ENTRIES_PER_SEC == 0 )); then SECONDS=$(( SECONDS + 1 )); fi
    return 0
}

L='1.2.3.4 - - [18/Sep/2026:10:00:00 +0000] "GET /wp-login.php HTTP/1.1" 404 12 "-" "curl/8"'
LLEN=$(( ${#L} + 1 ))
# ⛔ FIXTURE GENERATION MUST BE O(FILES), NOT O(LINES). A first version appended
# line-by-line with `printf >>` inside a `stat` loop: 42 objects x ~1700 lines is
# ~71,000 appends plus 71,000 stat calls, and the test TIMED OUT in CI against the
# 120s per-test budget. A timeout is its own verdict class — it is neither PASS nor
# FAIL — so a slow fixture does not merely waste time, it destroys the result.
# Build each distinct size ONCE with `yes | head -n`, then copy.
proto(){ local out="$1" bytes="$2"; [[ -s "$out" ]] && return 0
         yes "$L" 2>/dev/null | head -n "$(( bytes / LLEN ))" > "$out"; }
mk(){ local tgt="$1" bytes="$2"; local pr="$SB/.proto_$bytes"   # separate local: $bytes is not in scope within its own declaration
     proto "$pr" "$bytes"; cp -f "$pr" "$tgt"; }
offof(){ local c="$OFF/_botscan_spool_$1"; [[ -f "$c" ]] || { echo 0; return; }; local v; v=$(cat "$c" 2>/dev/null); echo "${v#*:}"; }
seed(){ local f="$1"; printf '%s:%s\n' "$(stat -c%i "$f")" "$2" > "$OFF/_botscan_spool_$(basename "$f")"; }
snap(){ local f b; for f in "$SPOOL"/*; do [[ -f "$f" ]] || continue; b=$(basename "$f"); echo "$b=$(offof "$b")"; done | sort; }
moved(){ join -t'=' -j1 <(printf '%s\n' "$1") <(printf '%s\n' "$2") 2>/dev/null | awk -F'=' '{if ($3+0 > $2+0) print $1}' | sort; }
cycle(){ export BOTSCAN_SCAN_MAX_BYTES_PER_FILE="$CAP" NFTBAN_HTTP_LOG_MAX_BYTES="$CAP"; nftban_botscan_process_logs "" 60 >/dev/null 2>&1; }
reset(){ rm -f "$SPOOL"/* "$OFF"/* "$PIN" 2>/dev/null; }

echo "=== 1/2 — the discriminating fixture: many objects, ALL in-progress, none completable in one cycle ==="
export BOTSCAN_SPOOL_REAP=false BOTSCAN_SCAN_BUDGET_SECS=2
for i in $(seq 1 42); do f="$SPOOL/_var_log_o$(printf '%02d' "$i").log"; mk "$f" $(( CAP*40 )); seed "$f" "$CAP"; done
nz=0; for f in "$SPOOL"/*; do [[ "$(offof "$(basename "$f")")" -gt 0 ]] && nz=$((nz+1)); done
[[ "$nz" -eq 42 ]] && ok "1 all 42 objects carry a NON-ZERO cursor (binary in-progress predicate cannot discriminate here)" || no "1 only $nz of 42 seeded"
[[ $(( CAP*40 )) -gt $(( CAP*4 )) ]] && ok "2 each object needs 40 reads — cannot finish in one bounded cycle" || no "2 fixture too small to discriminate"

echo "=== 3 — cycle N+1 must RESUME the object cycle N left unfinished ==="
S0=$(snap); cycle; S1=$(snap); cycle; S2=$(snap)
M1=$(moved "$S0" "$S1"); M2=$(moved "$S1" "$S2")
n1=$(printf '%s\n' "$M1"|grep -c .); res=$(comm -12 <(printf '%s\n' "$M1") <(printf '%s\n' "$M2")|grep -c .)
if [[ "$n1" -eq 0 ]]; then ne "3 cycle 1 advanced nothing — no conclusion"
elif [[ "$res" -gt 0 ]]; then ok "3 RESUMED: $(printf '%s' "$M1"|tr '\n' ' ')advanced in both cycles"
else no "3 NOT RESUMED: cycle2 advanced a disjoint set ($(printf '%s' "$M2"|tr '\n' ' ')) — rotation abandoned the pinned object"; fi
# 3b — the pin contract, independent of runner speed (TEST-BOTSCAN-INTERCYCLE-RESUME-3B-FAILS-ON-
# CI-RUNNER-TIMING): the scanner pins ONLY when the cycle stopped mid-object, and clears the pin
# when the object it was on reached EOF. Under a wall-clock budget a runner could finish an
# object exactly at the 2 s budget; then "no pin" is the correct outcome (kept as a fallback). So: a pin, or else every object cycle 2 advanced
# must be at EOF. An object left part-read with no pin is the real failure.
if [[ -f "$PIN" ]]; then
    ok "3b a pin record exists while the object is unfinished"
else
    _3b_open=""
    while IFS= read -r _3b_o; do
        [[ -n "$_3b_o" ]] || continue
        _3b_sz=$(stat -c%s "$SPOOL/$_3b_o" 2>/dev/null || echo 0)
        [[ "$(offof "$_3b_o")" -lt "$_3b_sz" ]] && _3b_open+="$_3b_o "
    done <<<"$M2"
    if [[ -z "$_3b_open" && -n "$M2" ]]; then
        ok "3b no pin, correctly: cycle 2 ended at the EOF of the object it was on ($(printf '%s' "$M2"|tr '\n' ' '))"
    else
        no "3b no pin record written although cycle 2 left an object unfinished (${_3b_open:-nothing advanced})"
    fi
fi

echo "=== NEGATIVE — a FRESH object must not steal priority from a pinned one ==="
fresh="$SPOOL/_var_log_zfresh.log"; mk "$fresh" $(( CAP*2 ))   # brand new, no cursor
cycle   # one cycle with the fresh object present and another object pinned
[[ "$(offof "$(basename "$fresh")")" -eq 0 ]] && ok "NEG fresh arrival did NOT advance while another object is pinned" \
  || no "NEG fresh object stole priority from the pinned object"
rm -f "$fresh"

echo "=== 4/5 — run to EOF, retire, and only THEN advance rotation ==="
reset; export BOTSCAN_SPOOL_REAP=true BOTSCAN_SCAN_BUDGET_SECS=2
# ⛔ THE FIXTURE MUST LEAVE WORK BEHIND AFTER THE FIRST RETIREMENT. An earlier
# version used three small objects; ALL of them drained and retired inside cycle 1,
# so arm 5 saw "nothing advanced" and reported a STALL when the truth was "nothing
# was left". That is a fixture-power failure reported as a product defect.
# One SMALL object (sorts first, so rotation reaches it first and it completes),
# plus large ones that CANNOT complete and must therefore still be there afterwards.
small="$SPOOL/_var_log_a_small.log"; mk "$small" $(( CAP*2 )); seed "$small" 0
for i in 1 2 3; do f="$SPOOL/_var_log_b_big$i.log"; mk "$f" $(( CAP*40 )); seed "$f" "$CAP"; done
k=0; retired=0
# v1.236 F4: the bound was set when this ran on a 2 s WALL-CLOCK budget (<= 15 cycles on lab
# hosts, 20-30 on a 2-vCPU Rocky 10 guest). The budget is now the simulated clock above, so
# the count no longer depends on host speed; 60 still fails an object that never retires.
while (( k < 60 )); do
  cycle; k=$((k+1))
  [[ -f "$small" ]] || { retired=1; break; }
done
left=$(find "$SPOOL" -type f | wc -l)
[[ "$retired" -eq 1 ]] && ok "4 the object reached EOF and RETIRED after $k cycle(s) (_var_log_a_small.log)"                        || no "4 the small object never retired in $k cycles"
[[ "$left" -gt 0 ]] && ok "4b work REMAINS after that retirement ($left objects) — arm 5 can discriminate"                     || ne "4b nothing left after retirement — arm 5 would be vacuous"
if [[ "$retired" -eq 1 && "$left" -gt 0 ]]; then
  B=$(snap); cycle; A=$(snap); nxt=$(moved "$B" "$A")
  [[ -n "$nxt" ]] && ok "5 rotation advanced to another object after retirement ($(printf '%s' "$nxt"|tr '\n' ' '))"                   || no "5 nothing advanced although $left object(s) remain — queue stalled"
else ne "5 not evaluated: preconditions unmet (retired=$retired left=$left)"; fi

echo "=== 6 — an unreadable/stale pinned object must NOT deadlock the queue ==="
reset; export BOTSCAN_SPOOL_REAP=false BOTSCAN_SCAN_BUDGET_SECS=2
for i in 1 2 3; do f="$SPOOL/_var_log_g$i.log"; mk "$f" $(( CAP*6 )); seed "$f" "$CAP"; done
printf '%s|%s\n' "_var_log_GHOST.log" "1" > "$PIN"      # pin an object that does not exist
B=$(snap); cycle; A=$(snap); adv=$(moved "$B" "$A")
[[ -n "$adv" ]] && ok "6 a pin naming a non-existent object was released and work continued ($(printf '%s' "$adv"|tr '\n' ' '))" \
  || no "6 QUEUE DEADLOCKED behind an unresolvable pin"
[[ ! -f "$PIN" || "$(cut -d'|' -f1 "$PIN" 2>/dev/null)" != "_var_log_GHOST.log" ]] && ok "6b the stale pin record was cleared" || no "6b stale pin still held"
echo "=== 6c — a pin must also expire on a bounded attempt budget ==="
grep -q 'BOTSCAN_SCAN_PIN_MAX_CYCLES' "$CORE" && ok "6c a bounded pin budget exists (cannot pin forever)" || no "6c no bounded escape — a pin could be permanent"
grep -q 'releasing pinned object' "$CORE" && ok "6d pin releases are logged with a reason" || no "6d pin release is silent"

echo "=== 7 — the pin attempt budget is PER OBJECT (v1.235, OPEN-BOTSCAN-SCAN-PIN-RETRY-BUDGET-IS-GLOBAL-NOT-PER-OBJECT) ==="
# 7a control: the SAME object stays pinned -> its own counter continues (5 -> 6).
reset; export BOTSCAN_SPOOL_REAP=false BOTSCAN_SCAN_BUDGET_SECS=2
f="$SPOOL/_var_log_pA.log"; mk "$f" $(( CAP*400 )); seed "$f" "$CAP"
printf '%s|%s\n' "_var_log_pA.log" "5" > "$PIN"
cycle; p7a="$(cat "$PIN" 2>/dev/null)"
if [[ "$p7a" == "_var_log_pA.log|6" ]]; then ok "7a same pinned object, unfinished -> its count continues (pin=$p7a)"
elif [[ -z "$p7a" || "$p7a" != _var_log_pA.log* ]]; then ne "7a precondition: the object was not left unfinished/pinned (pin='${p7a:-<none>}')"
else no "7a same object count did not continue (pin=$p7a, want _var_log_pA.log|6)"; fi
# 7b: object A has burned most of its budget (60 of 64) and finishes this cycle; the cycle
#     moves on to B and stops mid-B. B must start its OWN budget (1), not inherit A's (61).
reset; export BOTSCAN_SPOOL_REAP=false BOTSCAN_SCAN_BUDGET_SECS=2
fa="$SPOOL/_var_log_pA.log"; mk "$fa" $(( CAP*41 )); seed "$fa" $(( CAP*40 ))   # one chunk left
fb="$SPOOL/_var_log_pB.log"; mk "$fb" $(( CAP*400 )); seed "$fb" "$CAP"        # cannot finish in one cycle
printf '%s|%s\n' "_var_log_pA.log" "60" > "$PIN"
cycle; p7b="$(cat "$PIN" 2>/dev/null)"
if [[ "$p7b" == "_var_log_pB.log|1" ]]; then ok "7b pin moved A -> B: B starts its own budget (pin=$p7b), A's 60 tries are not inherited"
elif [[ "$p7b" != _var_log_pB.log* ]]; then ne "7b precondition: the pin did not move to B (pin='${p7b:-<none>}')"
else no "7b B INHERITED A's count (pin=$p7b, want _var_log_pB.log|1): the budget is global, not per object"; fi
fin
