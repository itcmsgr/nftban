#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 the hold after a failed rollback and its way out
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rollback_hold_abandon_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="The hold after a failed rollback: its kinds, what 'firewall rollback --abandon' removes and refuses, and who names it. Sandbox, stubs for systemctl, logger and nftban; no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,flock,python3,sed,stat"
# meta:inventory.files=""
# meta:inventory.binaries="bash,flock,python3,sed,stat"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rollback_hold_abandon_v1242_test"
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
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'chmod -R u+w "$W"; rm -rf -- "$W"' EXIT
umask 022
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '${2:0:300}', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:400})"; fi; }
hasno(){ if [[ "$2" != *"$3"* ]]; then ok "$1"; else no "$1 ('$3' in: ${2:0:400})"; fi; }
S="$W/data/state"; M="$S/commit-confirm.rollback-failed"; REC="$S/commit-confirm.state"
mkdir -p "$W/bin" "$W/etc"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"
# list-units: the waiting timers of this test; SYSTEMCTL_RC: systemd does not answer
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$TW/systemctl.log"
[ "$1" = list-units ] || exit 0
[ ! -e "$TW/systemctl.rc" ] || exit 1
cat "$TW/timers" 2>/dev/null
exit 0
EOF
# the firewall is not confirmed as active
printf '#!/bin/sh\necho "DOWN:D-UNVERIFIED | v1 | 0 banned"\nexit 2\n' > "$W/bin/nftban"
chmod 755 "$W/bin"/*
fresh(){ chmod -R u+w "$W/data" 2>/dev/null; rm -rf -- "$W/data" "$W/journal" "$W/systemctl.log" "$W/systemctl.rc" "$W/timers"; mkdir -p "$S"; }
rec(){ printf 'apply_id=A1\nstatus=%s\nerror=why\n' "$1" > "$REC"; }
e(){ # CODE: with the real library
    env -i PATH="$W/bin:/usr/bin:/bin" TW="$W" NFTBAN_BIN="$W/bin/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$S" \
        NFTBAN_LIB_DIR="$L" NFTBAN_WRITERS_DIR="$W/run" CC_TRUST_UID="${TUID-$(id -u)}" \
        bash -c 'set -Eeuo pipefail; IFS=$'"'\\n\\t'"'; source "$NFTBAN_LIB_DIR/lib/commit_confirm.sh"; '"$1" 2>&1; }
there(){ if [[ -e "$M" || -L "$M" ]]; then echo hold; else echo gone; fi; }

echo "== 1. what the hold is"
kind(){ e 'nftban_cc_hold_kind "$NFTBAN_DATA_DIR/state"'; }
fresh; is "no hold" "$(kind)" none
: > "$M"; is "no record, no trace" "$(kind)" no-record
for p in rollback-failed:failed pending:pending confirmed:stale rolled-back:stale abandoned:stale strange:unknown :unknown; do rec "${p%%:*}"; is "record '${p%%:*}'" "$(kind)" "${p##*:}"; done
: > "$REC"; is "empty record" "$(kind)" unknown
rm "$REC"; ln -s "$W/nothing" "$REC"; is "record is a link" "$(kind)" unreadable
rm "$REC"; mkdir "$REC"; is "record is no file" "$(kind)" unreadable; rmdir "$REC"
mkdir "$S/commit-confirm"; is "folder of an apply" "$(kind)" traces; rmdir "$S/commit-confirm"
echo 'nftban-commit-rollback-A1.timer loaded active waiting x' > "$W/timers"; is "a waiting timer" "$(kind)" traces; rm "$W/timers"
: > "$W/systemctl.rc"; is "timers cannot be listed: not 'none'" "$(kind)" traces; rm "$W/systemctl.rc"
rm "$M"; ln -s "$W/nothing" "$M"; is "the hold is a broken link" "$(kind)" no-record

echo "== 2. --abandon: hold without a record"
fresh; : > "$M"; chmod 640 "$M"; o="$(e 'cc_abandon')"; is "ends with 0, the hold is gone" "$? $(there)" "0 gone"
has "owner, mode, size and time on the screen" "$o" "mode 640, 0 bytes, changed 20"
has "and in the journal, as a warning" "$(cat "$W/journal")" "-p auth.warning NFTBan rollback hold without a record removed by the operator"
has "the journal has the facts" "$(cat "$W/journal")" "mode 640, 0 bytes, changed 20"
has "state before" "$o" "Firewall before: DOWN:D-UNVERIFIED"; has "state afterwards, read again" "$o" "Firewall now: DOWN:D-UNVERIFIED"
hasno "nothing is called protected" "$o" "PROTECTED |"
is "no record is made" "$(ls "$S")" "commit-confirm.lock"
is "no unit is touched" "$(grep -vc '^list-units' "$W/systemctl.log")" 0
fresh; echo keep > "$W/target"; ln -s "$W/target" "$M"; e 'cc_abandon' >/dev/null; is "a link: only the name goes" "$(there) $(cat "$W/target")" "gone keep"
fresh; mkdir "$M"; o="$(e 'cc_abandon')"; is "it cannot be removed: exit 1, it stays" "$? $(there)" "1 hold"; has "and it says so" "$o" "could not be removed"; hasno "no success" "$o" "Removed."
fresh; : > "$M"; o="$(e 'cc_abandon A1')"; is "with an ID: refused" "$? $(there)" "1 hold"; has "the right command" "$o" "nftban firewall rollback --abandon"
fresh; : > "$M"; o="$(TUID=$(( $(id -u) + 1 )) e 'cc_abandon')"; is "not root: refused" "$? $(there)" "1 hold"; has "not root: says so" "$o" "works only as root"

echo "== 3. --abandon: refused"
way="1. nftban disable all"
fresh; : > "$M"; mkdir "$S/commit-confirm"; echo 'nftban-commit-rollback-A1.timer loaded active waiting x' > "$W/timers"
o="$(e 'cc_abandon')"; is "traces: exit 1, all stays" "$? $(there) $(ls -d "$S/commit-confirm" | wc -l)" "1 hold 1"
has "names the folder" "$o" "Found: folder $S/commit-confirm"; has "names the timer" "$o" "Found: unit nftban-commit-rollback-A1.timer"
has "the way out" "$o" "$way"; has "the rules stay loaded there" "$o" "Without --flush-rules: the loaded rules stay"; has "exit code 1 is expected there" "$o" "exit code 1 and a warning"; has "the confirm" "$o" "Without that the rules are rolled back"
has "no restart in between" "$o" "Do not restart the server between these steps"; hasno "not 'later'" "$o" "later"
fresh; : > "$M"; : > "$W/systemctl.rc"; o="$(e 'cc_abandon')"; is "timers not readable: exit 1" "$? $(there)" "1 hold"; has "and named" "$o" "could not be listed"
for p in pending strange; do fresh; : > "$M"; rec $p; c="$(cat "$REC")"; o="$(e 'cc_abandon')"; is "record $p: exit 1, hold and record stay" "$? $(there) $(cat "$REC")" "1 hold $c"
    [[ $p == pending ]] && has "pending: the rollback of this apply" "$o" "nftban firewall rollback A1" || has "unknown: the way out" "$o" "$way"; done
fresh; : > "$M"; : > "$REC"; e 'cc_abandon' >/dev/null; is "empty record: exit 1" "$? $(there)" "1 hold"
fresh; : > "$M"; mkdir "$REC"; e 'cc_abandon' >/dev/null; is "record that cannot be read: exit 1" "$? $(there)" "1 hold"
fresh; : > "$M"; o="$(e 'unset -f nftban_cc_hold_kind; cc_abandon')"; is "library not complete: refused" "$? $(there)" "1 hold"

echo "== 4. as before"
fresh; : > "$M"; rec rollback-failed; e 'cc_abandon A2' >/dev/null; is "failed, other ID: exit 1" "$? $(there)" "1 hold"
o="$(e 'cc_abandon')"; is "failed: the hold is gone" "$? $(there) $(sed -n 's/^status=//p' "$REC")" "0 gone abandoned"
for p in confirmed rolled-back abandoned; do fresh; : > "$M"; rec $p; o="$(e 'cc_abandon')"; is "left over ($p): the hold is gone, the record stays" "$? $(there) $(sed -n 's/^status=//p' "$REC")" "0 gone $p"; done
fresh; o="$(e 'cc_abandon')"; is "nothing there: exit 1" "$?" 1; has "nothing there: text" "$o" "Nothing to abandon"

echo "== 5. who names the hold"
ref(){ e 'cc_refuse_if_rollback_failed "firewall rebuild"'; }
fresh; is "no hold: nothing is refused" "$(ref; echo $?)" 0
: > "$M"; o="$(ref)"; is "no record: refused" "$?" 1; has "cause unknown" "$o" "without a record is set, cause unknown"; hasno "it does not say FAILED" "$o" "FAILED"; has "the step" "$o" "nftban firewall rollback --abandon"
rec rollback-failed; o="$(ref)"; is "failed: refused" "$?" 1; has "failed: says so" "$o" "ROLLBACK FAILED (apply A1)"
note(){ e 'nftban_lifecycle_collect >/dev/null 2>&1 || true; printf "%s\n" "${LF_NOTES[@]}"; nftban_lifecycle_json | python3 -c "import json,sys; print(\"json\", sum(\"HOLD\" in n or \"ROLLBACK FAILED\" in n for n in json.load(sys.stdin)[\"notes\"]))"'; }
o="$(note)"; has "status and health: failed" "$o" "ROLLBACK FAILED (D10 hold)"; has "JSON: one note" "$o" "json 1"
rm "$REC"; o="$(note)"; has "status and health: no record" "$o" "HOLD: a rollback hold without a record is set, cause unknown"; has "JSON: one note" "$o" "json 1"
for p in pending confirmed strange; do rec $p; has "status and health: record $p" "$(note)" "DIVERGENCE: HOLD: "; done
rm "$REC" "$M"; hasno "no hold: no note" "$(note)" "HOLD"

b(){ # STATE: status --brief and --json words with the real code, the firewall in STATE
    env -i PATH="$W/bin:/usr/bin:/bin" TW="$W" ST="$1" NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$S" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1 bash -c '
        set +e; source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" 2>/dev/null; trap - ERR; set +eE
        _nftban_protection_state(){ echo "$ST"; }; _status_package_consistency(){ echo "CONSISTENT|x"; }
        nftban_stats_count_active_bans(){ echo 0; }; nftban_stats_count_whitelist(){ echo 0; }
        output_brief; echo "rc=$?"' 2>/dev/null; }
o="$(b PROTECTED)"; hasno "brief: no hold, no field" "$o" "HOLD"; has "brief: PROTECTED, 0" "$o" "rc=0"
: > "$M"
for p in "PROTECTED DEGRADED:D-HOLD-NO-RECORD 1" "DEGRADED:D-X DEGRADED:D-X 1" "DOWN:D-X DOWN:D-X 2" "UNKNOWN:D-X UNKNOWN:D-X 2"; do
    IFS=' ' read -r i w c <<<"$p"; o="$(b "$i")"; is "brief: $i names the hold" "${o%% *} ${o##*rc=}" "$w $c"; has "  its text" "$o" "HOLD: a rollback hold without a record is set, cause unknown"; done
for p in rollback-failed pending confirmed strange; do rec $p; has "brief: record $p is not PROTECTED" "$(b PROTECTED)" "DEGRADED:D-ROLLBACK-FAILED"; done
rm "$REC" "$M"
en(){ # SWITCH: the hold part of nftban enable, the real function up to that point
    env -i PATH="$W/bin:/usr/bin:/bin" TW="$W" SW="$1" NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$S" bash -c '
        source "$NFTBAN_LIB_DIR/lib/service_control.sh"
        eval "$(declare -f nftban_enable_all | sed "s/\\\$EUID -ne 0/1 -eq 0/")"
        nftban_refuse_under_bypass(){ return 0; }; nftban_activation_steps(){ return 0; }; _nftban_enable_refuse_beside_firewall(){ return 0; }; _nftban_enable_refuse_foreign_rules(){ return 0; }
        nftban_master_switch_on(){ [[ $SW == on ]]; }; nftban_master_switch_state(){ echo "$SW"; }
        nft(){ return 1; }; nftban_enable_all' 2>&1; }
: > "$M"; o="$(en on)"; is "enable, switched on, no record: refused, the hold stays" "$? $(there)" "1 hold"; has "  cause unknown" "$o" "cause unknown"; hasno "  not FAILED" "$o" "FAILED"
rec rollback-failed; o="$(en on)"; is "enable, switched on, failed: as before" "$? $(there)" "1 hold"; has "  its text" "$o" "a commit-confirm ROLLBACK FAILED and NFTBan is still enabled"
rm "$REC"; o="$(en off)"; is "enable, switched off: the hold goes, as before" "$(there)" gone; has "  its text" "$o" "Clearing the hold (a rollback hold without a record is set, cause unknown)"
fresh

echo "== 6. only by hand"
calls="$(grep -rnE '(^|[^#]*[[:space:];(])(nftban[^#"]*rollback[^#"]* --abandon|cc_abandon)' "$R/install" "$R/packaging" "$R/internal" "$R/cmd" "$L/cron" "$L/helpers" "$L/core" "$L/setup" "$L/cli" "$L/lib" "$R/cli/sbin" 2>/dev/null | grep -vE '_test\.(go|sh):|echo |printf |^[^:]*:[0-9]+:[[:space:]]*(#|//)|cc_abandon\(\)' | sed "s|^$R/||")"
is "one caller: the command itself" "$(wc -l <<<"$calls") ${calls%%:*}" "1 cli/lib/nftban/cli/cmd_firewall.sh"

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
