#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 commit-confirm: automatic rollback retries a busy lock
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="commit_confirm_lock_busy_retry_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BEHAVIORAL regression for BUG-COMMIT-CONFIRM-LOCK-BUSY-LEAVES-PENDING-WITHOUT-HOLD-OR-ALARM. Drives the REAL lib/commit_confirm.sh in a sandbox with stubbed nft, systemd-run, systemctl, logger and a flock wrapper that makes the commit-confirm lock (fd 9) busy on demand. Owner acceptance rule 2026-11-30: each retry belongs to the apply ID it was armed for. Asserts: (R0, v1.239.1) the apply arms the deadline rollback and retries 1..5 for the SAME apply ID (grace + k x 120 s) before any change; (R1) the deadline rollback (--auto) finding the lock busy leaves the apply to the next armed retry, arms nothing from the unit and changes nothing (status pending, no nft write, config unchanged); (R2) the armed retry, lock free, rolls that apply back exactly once and clears its pending state, and a later stale retry changes nothing; (R3) a retry for apply A while a NEWER apply B is pending leaves everything alone (rc 0, record byte-identical, no re-arm, no nft write), lock busy or free; (R4) a retry after the operator confirmed A leaves everything alone; (R5) retries exhausted with A still pending -> D10 hold (status rollback-failed, marker, reason) + auth.crit alarm, kernel and config unchanged; (R5b, v1.239.1) a retry that cannot be armed -> the apply is REFUSED before any change with systemd-run's error text, armed timers stopped; (R7) a stale hold (marker present, record confirmed by a confirm that finished after the lock-free hold) is cleared by abandon (rc 0, auth.warning), the record stays confirmed; (R6, control) a manual rollback with the lock busy keeps its pre-v1.239 behaviour (error, rc 1, no re-arm, no hold)."
# meta:input="None (self-contained sandbox; stubbed system tools)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,tar,sha256sum,flock,join,mktemp,cmp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,grep,sed,tar,sha256sum,flock,join,mktemp,cmp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR,CC_TRUST_UID,CC_TRUST_TOP,_NFTBAN_CC_ROLLBACK_ATTEMPT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="commit_confirm_lock_busy_retry_v1239_test"
# meta:ta.owner="firewall"
# meta:ta.module="lifecycle"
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

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIBDIR="$REPO_ROOT/cli/lib/nftban"
CC="$LIBDIR/lib/commit_confirm.sh"

pass=0; fail=0
ok(){ echo "  [PASS] $1"; pass=$((pass+1)); }
ko(){ echo "  [FAIL] $1"; fail=$((fail+1)); }
has(){ grep -qF -- "$2" "$1" 2>/dev/null; }
has_line(){ grep -qxF -- "$2" "$1" 2>/dev/null; }
count(){ grep -cF -- "$2" "$1" 2>/dev/null || true; }

echo "==============================================="
echo "v1.239 commit-confirm: automatic rollback retries a busy lock"
echo "==============================================="
if [[ ! -f "$CC" ]]; then
    echo "  [FAIL] R0 commit-confirm engine (FAIL-BY-ABSENCE: cli/lib/nftban/lib/commit_confirm.sh missing)"
    echo "TOTAL: pass=0 fail=1"; exit 1
fi
for t in flock join tar sha256sum cmp; do
    command -v "$t" >/dev/null 2>&1 || { echo "  NOT_EXECUTED: $t not installed"; echo "TOTAL: pass=0 fail=1"; exit 1; }
done
REAL_FLOCK=$(command -v flock)

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
# Trust boundary seams as in commit_confirm_v1235_test.sh: the sandbox (0700, umask 022) is the top of
# the ownership walk (CC_TRUST_TOP) and owned by this uid (CC_TRUST_UID). Production checks unchanged.
umask 022
STUB="$SB/bin"; mkdir -p "$STUB"
printf '%s' "$REAL_FLOCK" > "$SB/real_flock"
cat > "$STUB/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "$SBX/calls.log"
case "$*" in
    "list tables") printf 'table ip nftban\ntable ip6 nftban\n' ;;
    "list table ip nftban")  printf 'table ip nftban {\n\tset s { type ipv4_addr; }\n}\n' ;;
    "list table ip6 nftban") printf 'table ip6 nftban {\n}\n' ;;
    "-f "*) exit 0 ;;
esac
exit 0
EOF
cat > "$STUB/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$SBX/calls.log"
# v1.239.1: sdrun_retry_err makes only the RETRY arming fail, with that text on stderr.
if [[ -s "$SBX/sdrun_retry_err" && "$*" == *"-retry"* ]]; then cat "$SBX/sdrun_retry_err" >&2; exit 1; fi
exit "$(cat "$SBX/sdrun_rc" 2>/dev/null || echo 0)"
EOF
cat > "$STUB/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SBX/calls.log"
exit 0
EOF
cat > "$STUB/systemd-detect-virt" <<'EOF'
#!/usr/bin/env bash
[[ -e "$SBX/container" ]]
EOF
cat > "$STUB/logger" <<'EOF'
#!/usr/bin/env bash
echo "logger $*" >> "$SBX/calls.log"
EOF
# The commit-confirm lock is fd 9 taken with `flock -w 60 9` (cc_lock). While $SBX/lock_busy exists that
# acquisition fails at once, as a timeout would; every other flock call (unlock, writers lock) is real.
cat > "$STUB/flock" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "-w 60 9" ]]; then
    echo "flock $*" >> "$SBX/calls.log"
    [[ -e "$SBX/lock_busy" ]] && exit 1
fi
exec "$(cat "$SBX/real_flock")" "$@"
EOF
chmod +x "$STUB"/*

fresh(){
    rm -rf "${SB:?}/etc" "${SB:?}/data" "${SB:?}"/calls.log "${SB:?}"/sdrun_rc "${SB:?}"/sdrun_retry_err "${SB:?}"/lock_busy
    mkdir -p "$SB/etc/conf.d" "$SB/etc/generated" "$SB/data/state"
    : > "$SB/calls.log"
    echo 'A=1' > "$SB/etc/conf.d/a.conf"
    echo 'old-projection' > "$SB/etc/generated/nftban-boot.nft"
    echo 'baseline-ruleset' > "$SB/loaded.nft"
}
ATTEMPT=""   # _NFTBAN_CC_ROLLBACK_ATTEMPT for the next cc call (as systemd-run --setenv would set it)
cc(){  # snippet with the REAL engine loaded
    local rc=0
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
        CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" ${ATTEMPT:+_NFTBAN_CC_ROLLBACK_ATTEMPT="$ATTEMPT"} \
        bash -c 'set -Eeuo pipefail; source "$1"; shift
            _firewall_publish_conf(){ echo "publish $2" >> "$SBX/calls.log"; mv -f "$1" "$2"; }
            eval "$1"' _ "$CC" "$1" > "$SB/cc.out" 2>&1 || rc=$?
    return "$rc"
}
REC="$SB/data/state/commit-confirm.state"
MARK="$SB/data/state/commit-confirm.rollback-failed"
get(){ sed -n "s/^$1=//p" "$REC" 2>/dev/null; }
stage_pending(){  # a pending apply exactly as `rebuild --confirm` leaves it after the load
    cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || return 1
    echo 'A=2' > "$SB/etc/conf.d/a.conf"
    cc 'cc_apply_begin 120' || return 1
    echo 'candidate-projection' > "$SB/data/state/commit-confirm/candidate-projection.nft"
    echo 'candidate-ruleset' > "$SB/data/state/commit-confirm/candidate-ruleset.nft"
    local sha; sha=$(sha256sum "$SB/data/state/commit-confirm/candidate-projection.nft" | awk '{print $1}')
    sed -i "s/^candidate_projection_sha=.*/candidate_projection_sha=$sha/" "$REC"
    : > "$SB/calls.log"
}
nothing_applied(){  # no nft write, config still the candidate's, no hold
    ! has "$SB/calls.log" "nft -f" && has_line "$SB/etc/conf.d/a.conf" "A=2" && [[ ! -e "$MARK" ]]
}

# ---- R0 (v1.239.1): the retries are armed WITH the apply, for the SAME apply ID, attempt k at
# grace + k x 120 s (the v1.239.0 chain armed them from the failed attempt, inside the confined
# rollback unit, which EL9 refuses: "Failed to start transient timer unit: Access denied").
# v1.242: seconds from now to the --on-boot time of a unit, on the clock of the engine (_cc_timer_in).
due_in(){  # unit
    local b now
    b=$(sed -n "s/^systemd-run .*--unit=$1 .*--on-boot=\([0-9]*\)s .*/\1/p" "$SB/calls.log" | tail -n 1)
    now=$(awk '/^now at [0-9]+ nsecs/ { printf "%d", $3 / 1000000000; exit }' /proc/timer_list 2>/dev/null) || now=""
    [[ -n "$now" ]] || now=$(awk '{ printf "%d", $1; exit }' /proc/uptime)
    [[ -n "$b" ]] && echo $(( b - now )) || echo none
}
about(){ [[ "$1" =~ ^[0-9]+$ ]] && (( $1 <= $2 + 1 && $1 >= $2 - 15 )); }  # value expected (the test is read some seconds later)
fresh; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true; echo 'A=2' > "$SB/etc/conf.d/a.conf"; : > "$SB/calls.log"
rc=0; cc 'cc_apply_begin 120' || rc=$?; ID=$(get apply_id); r0=y
for k in 1 2 3 4 5; do
    about "$(due_in "nftban-commit-rollback-${ID}-retry${k}")" $(( 120 + k * 120 )) || r0=n
    awk -v u="--unit=nftban-commit-rollback-${ID}-retry${k} " \
        -v e="--setenv=_NFTBAN_CC_ROLLBACK_ATTEMPT=${k}" -v r="firewall rollback $ID --auto" \
        'index($0, u) && !index($0, "--on-active") && index($0, e) && index($0, r) { f = 1 } END { exit !f }' "$SB/calls.log" || r0=n
done
if [[ $rc -eq 0 && $r0 == y && "$(get status)" == "pending" ]] && ! has "$SB/calls.log" "nft -f"; then
    ok "R0 apply arms the deadline rollback AND retries 1..5 for the same apply ID (grace + k x 120 s), before any change"
else
    ko "R0 retries armed with the apply (rc=$rc r0=$r0)"; sed 's/^/      calls| /' "$SB/calls.log"
fi

# ---- R1: deadline rollback, lock busy -> left to the next (already armed) retry, nothing changed, nothing armed here
fresh; stage_pending; ID=$(get apply_id); : > "$SB/lock_busy"
ATTEMPT=""; rc=0; cc "cc_rollback $ID --auto" || rc=$?
r1a=n
if [[ $rc -eq 0 && "$(get status)" == "pending" ]] && nothing_applied && ! has "$SB/calls.log" "systemd-run" \
   && has "$SB/cc.out" "retry 1/5 is armed"; then r1a=y; fi
: > "$SB/calls.log"
ATTEMPT=2; rc2=0; cc "cc_rollback $ID --auto" || rc2=$?
if [[ $r1a == y && $rc2 -eq 0 && "$(get status)" == "pending" ]] && nothing_applied && ! has "$SB/calls.log" "systemd-run" \
   && has "$SB/cc.out" "retry 3/5 is armed"; then
    ok "R1 lock busy -> left to the next armed retry of the same apply (1, then 2->3); still pending, nothing applied, no systemd-run from the unit (rc=$rc/$rc2)"
else
    ko "R1 lock-busy (rc=$rc/$rc2 first=$r1a status=$(get status))"; sed 's/^/      calls| /' "$SB/calls.log"; sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# ---- R2: the re-armed retry runs with the lock free -> that apply rolled back ONCE, pending cleared
fresh; stage_pending; ID=$(get apply_id); : > "$SB/lock_busy"
ATTEMPT=""; cc "cc_rollback $ID --auto" || true
armed=n; has "$SB/cc.out" "retry 1/5 is armed" && armed=y
rm -f "$SB/lock_busy"; : > "$SB/calls.log"
ATTEMPT=1; rc=0; cc "cc_rollback $ID --auto" || rc=$?
st1=$(get status); n1=$(count "$SB/calls.log" "nft -f")
ATTEMPT=2; rc2=0; cc "cc_rollback $ID --auto" || rc2=$?     # a later stale retry of the same apply
n2=$(count "$SB/calls.log" "nft -f")
if [[ $armed == y && $rc -eq 0 && $rc2 -eq 0 && "$st1" == "rolled-back" && "$(get status)" == "rolled-back" ]] \
   && [[ "$n1" -eq 1 && "$n2" -eq 1 ]] && has_line "$SB/etc/conf.d/a.conf" "A=1" && [[ ! -e "$MARK" ]]; then
    ok "R2 re-armed retry with the lock free -> apply rolled back exactly once, pending cleared; a later retry changes nothing"
else
    ko "R2 retry completes (armed=$armed rc=$rc/$rc2 status=$st1/$(get status) nft_f=$n1/$n2)"; sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# ---- R3: retry for apply A while a NEWER apply B is pending -> nothing touched (lock busy, then free)
fresh; stage_pending; A_ID=$(get apply_id); B_ID="20991231T000000Z-4242"
sed -i "s/^apply_id=.*/apply_id=$B_ID/" "$REC"; cp -p "$REC" "$SB/rec.before"
: > "$SB/lock_busy"; ATTEMPT=1; rc=0; cc "cc_rollback $A_ID --auto" || rc=$?
r3busy=n
if [[ $rc -eq 0 ]] && cmp -s "$REC" "$SB/rec.before" && nothing_applied && ! has "$SB/calls.log" "systemd-run" \
   && ! has "$SB/calls.log" "auth.crit" && has "$SB/cc.out" "not the pending change"; then r3busy=y; fi
rm -f "$SB/lock_busy"; ATTEMPT=2; rc2=0; cc "cc_rollback $A_ID --auto" || rc2=$?
if [[ $r3busy == y && $rc2 -eq 0 ]] && cmp -s "$REC" "$SB/rec.before" && nothing_applied && ! has "$SB/calls.log" "systemd-run"; then
    ok "R3 retry for apply A while a newer apply B is pending -> B untouched (rc 0, record identical, no re-arm, no nft write)"
else
    ko "R3 stale retry vs newer apply (busy=$r3busy rc=$rc/$rc2 status=$(get status) id=$(get apply_id))"; sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# ---- R4: retry after the operator confirmed A -> nothing touched
fresh; stage_pending; ID=$(get apply_id)
ATTEMPT=""; cc "cc_confirm $ID" || true
c_st=$(get status); cp -p "$REC" "$SB/rec.before"; : > "$SB/calls.log"
: > "$SB/lock_busy"; ATTEMPT=1; rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ "$c_st" == "confirmed" && $rc -eq 0 ]] && cmp -s "$REC" "$SB/rec.before" && nothing_applied \
   && ! has "$SB/calls.log" "systemd-run" && ! has "$SB/calls.log" "auth.crit"; then
    ok "R4 retry after the operator confirmed the apply -> nothing touched (rc 0, record identical, no re-arm)"
else
    ko "R4 retry after confirm (confirm=$c_st rc=$rc status=$(get status))"; sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# ---- R5: retries exhausted while the ORIGINAL apply is still pending -> D10 hold + auth.crit
fresh; stage_pending; ID=$(get apply_id); : > "$SB/lock_busy"
ATTEMPT=5; rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && -e "$MARK" && "$(get error)" == *"lock busy"* ]] \
   && [[ "$(get kernel)" == *"candidate still active"* ]] && has "$SB/calls.log" "logger -t nftban -p auth.crit" \
   && ! has "$SB/calls.log" "systemd-run" && ! has "$SB/calls.log" "nft -f" && has_line "$SB/etc/conf.d/a.conf" "A=2" \
   && [[ "$(get apply_id)" == "$ID" ]]; then
    ok "R5 retries exhausted, apply still pending -> D10 hold (rollback-failed, marker, reason) + auth.crit; kernel/config unchanged"
else
    ko "R5 exhausted retries (rc=$rc status=$(get status) marker=$([[ -e "$MARK" ]] && echo y || echo n) error=$(get error))"; sed 's/^/      calls| /' "$SB/calls.log"
fi
# The hold is the existing one: an apply is refused while it stands, and the operator can abandon it
# (the lock holder has gone away by then).
rm -f "$SB/lock_busy"
ATTEMPT=""; rc=0; cc 'cc_apply_begin 120' || rc=$?
rc_ab=0; cc "cc_abandon $ID" || rc_ab=$?
if [[ $rc -ne 0 && $rc_ab -eq 0 && ! -e "$MARK" && "$(get status)" == "abandoned" ]]; then
    ok "R5c the hold is the existing D10 hold: a new apply is refused, abandon clears it"
else ko "R5c D10 hold semantics (apply rc=$rc abandon rc=$rc_ab status=$(get status))"; fi

# ---- R5b (v1.239.1): a retry that cannot be armed fails the APPLY before any change (no silent
# pending): REFUSED with systemd-run's own error, no record, every timer already armed is stopped.
fresh; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true; echo 'A=2' > "$SB/etc/conf.d/a.conf"; : > "$SB/calls.log"
echo 'Failed to start transient timer unit: Access denied' > "$SB/sdrun_retry_err"
rc=0; cc 'cc_apply_begin 120' || rc=$?
if [[ $rc -ne 0 && ! -e "$REC" && ! -e "$MARK" ]] && has "$SB/cc.out" "could not be armed" \
   && has "$SB/cc.out" "Failed to start transient timer unit: Access denied" \
   && grep -q "^systemctl stop nftban-commit-rollback-.*\.timer .*-retry1\.timer" "$SB/calls.log" && ! has "$SB/calls.log" "nft -f"; then
    ok "R5b retry cannot be armed -> apply REFUSED before any change, systemd-run's error shown, armed timers stopped"
else ko "R5b arm failure (rc=$rc rec=$([[ -e "$REC" ]] && echo y || echo n))"; sed 's/^/      cc.out| /' "$SB/cc.out"; fi

# ---- R7: the lock-busy hold is written without the lock; a confirm that held the lock finishes after it,
# leaving the record confirmed with the marker present (the race outcome, staged directly). Abandon must
# clear that stale hold (rc 0, one clear line, auth.warning), not refuse it; the record stays confirmed.
fresh; stage_pending; ID=$(get apply_id)
ATTEMPT=""; cc "cc_confirm $ID" || true
: > "$MARK"; c_st=$(get status); : > "$SB/calls.log"
rc=0; cc "cc_abandon" || rc=$?
if [[ "$c_st" == "confirmed" && $rc -eq 0 && ! -e "$MARK" && "$(get status)" == "confirmed" ]] \
   && has "$SB/cc.out" "Cleared a stale rollback-failed hold for apply $ID: the record shows confirmed" \
   && has "$SB/calls.log" "auth.warning"; then
    ok "R7 stale hold (record confirmed, marker present) -> abandon clears the marker, rc 0, auth.warning; record stays confirmed"
else
    ko "R7 stale hold (confirm=$c_st rc=$rc status=$(get status) marker=$([[ -e "$MARK" ]] && echo y || echo n))"; sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# ---- R7b: a marker beside a STILL-PENDING record (hold interrupted before its record writes) is NOT stale:
# the change is live and unreverted, so abandon must not clear it (it refuses; the marker stays).
fresh; stage_pending; ID=$(get apply_id)
: > "$MARK"; : > "$SB/calls.log"
rc=0; cc "cc_abandon" || rc=$?
if [[ $rc -ne 0 && -e "$MARK" && "$(get status)" == "pending" ]] && ! has "$SB/cc.out" "Cleared a stale"; then
    ok "R7b marker beside a pending record -> abandon refuses; the hold (marker) stays"
else
    ko "R7b pending + marker (rc=$rc status=$(get status) marker=$([[ -e "$MARK" ]] && echo y || echo n))"; sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# ---- R6 (control, unchanged behaviour): a MANUAL rollback with the lock busy errors out, no re-arm, no hold
fresh; stage_pending; ID=$(get apply_id); : > "$SB/lock_busy"; cp -p "$REC" "$SB/rec.before"
ATTEMPT=""; rc=0; cc "cc_rollback $ID" || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/cc.out" "lock busy" && cmp -s "$REC" "$SB/rec.before" && nothing_applied \
   && ! has "$SB/calls.log" "systemd-run"; then
    ok "R6 control: manual rollback with the lock busy keeps its behaviour (error, rc 1, no re-arm, no hold)"
else ko "R6 manual lock busy (rc=$rc status=$(get status))"; fi

echo ""
echo "TOTAL: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
