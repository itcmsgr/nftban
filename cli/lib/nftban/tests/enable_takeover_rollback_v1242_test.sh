#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 firewall takeover: approval, real check, and the way back
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="enable_takeover_rollback_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="v1.242 ENABLE-OTHER-FIREWALL. Runs the real nftban_enable_all from a private copy with the root gate opened, and the real commit-confirm engine; firewalls, systemctl, nft and nftban are stubs with state in a temp dir. T: without a terminal enable refuses before any change unless NFTBAN_TAKEOVER=1; the end of the input is never a yes; a firewall that stays active after stop stops enable with an error; the earlier state (name, enabled, active) reaches the rebuild. R: the record of the apply holds that state; the automatic rollback, a rollback by hand and the boot rollback start the firewall again; restored is said only with active state and rules in the kernel; a service that was disabled before is not enabled; a record of an older version and a confirmed apply start nothing; a changed or untrusted value is refused. No unit, firewall or network is touched."
# meta:input="cli/lib/nftban/lib/service_control.sh, cli/lib/nftban/lib/commit_confirm.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,jq,mktemp,cp,flock,join,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,jq,mktemp,cp,flock,join,sha256sum"
# meta:inventory.env_vars="NFTBAN_TAKEOVER,NFTBAN_PREVIOUS_FIREWALLS"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="enable_takeover_rollback_v1242_test"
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
umask 022
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; OUT=""; RC=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1 rc=$RC — $(tr '\n' '|' <<<"$OUT" | tail -c 500)"; }
for c in jq flock join sha256sum; do command -v "$c" >/dev/null || { echo "NOT_EXECUTED: $c missing" >&2; exit 2; }; done
T=$(mktemp -d) || exit 2; trap 'rm -rf -- "$T"' EXIT
cp -r "$SRC" "$T/lib"; mkdir -p "$T/bin" "$T/st"
sed -i -E 's/\[\[ \$EUID -ne 0 \]\]/[[ 1 -eq 0 ]]/' "$T/lib/lib/service_control.sh"
# st/NAME: active. st/NAME.en: enabled. st/stuck: stop does nothing. st/broken: start does nothing.
# st/norules: active without rules in the kernel.
cat > "$T/bin/ufw" <<'EOF'
#!/bin/bash
echo "ufw $*" >> "$T/calls"
case "$*" in
    status*) if [[ -e "$T/st/ufw" ]]; then echo "Status: active"; else echo "Status: inactive"; fi ;;
    disable) [[ -e "$T/st/stuck" ]] || rm -f "$T/st/ufw" ;;
    "--force enable") [[ -e "$T/st/broken" ]] || touch "$T/st/ufw" ;;
esac
EOF
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$T/calls"
v="$1"; u="${*: -1}"; u="${u%.service}"
case "$v" in
    is-active) if [[ -e "$T/st/$u" ]]; then echo active; else echo inactive; exit 3; fi ;;
    is-enabled) if [[ -e "$T/st/$u.en" ]]; then echo enabled; else echo disabled; exit 1; fi ;;
    stop) [[ -e "$T/st/stuck" ]] || rm -f "$T/st/$u" ;;
    disable) rm -f "$T/st/$u.en" ;;
    enable) touch "$T/st/$u.en" ;;
    start) [[ -e "$T/st/broken" ]] || touch "$T/st/$u" ;;
esac
exit 0
EOF
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
[[ "$*" == "list tables" && -e "$T/st/firewalld" && ! -e "$T/st/norules" ]] && echo "table inet firewalld"
exit 0
EOF
cat > "$T/bin/iptables" <<'EOF'
#!/bin/bash
[[ -e "$T/st/ufw" && ! -e "$T/st/norules" ]] && echo "-A INPUT -j ufw-before-input"
exit 0
EOF
cat > "$T/bin/nftban" <<'EOF'
#!/bin/bash
[[ "$*" == "firewall rebuild --confirm" ]] || exit 0
echo "record=${NFTBAN_PREVIOUS_FIREWALLS:-}" >> "$T/calls"
exit 1
EOF
printf '#!/bin/bash\nexit 0\n' | tee "$T/bin/firewall-cmd" "$T/bin/iptables-save" "$T/bin/ip6tables-save" "$T/bin/ip6tables" "$T/bin/logger" >/dev/null
printf '#!/bin/bash\necho "systemd-run $*" >> "$T/calls"\n[[ ! -e "$T/slow" ]] || sleep 8\n' > "$T/bin/systemd-run"
printf '#!/bin/bash\necho "{\\"verdict\\":\\"empty\\"}"\n' > "$T/bin/installer"
chmod 755 "$T"/bin/*
says() { [[ "$OUT" == *"$1"* ]]; }
called() { grep -qxF -- "$1" "$T/calls"; }
state() { rm -rf "${T:?}/st" "${T:?}/etc" "${T:?}/data"; mkdir -p "$T/st" "$T/etc/conf.d" "$T/etc/generated" "$T/data/state"; : > "$T/calls"; local f; for f in "$@"; do touch "$T/st/$f"; done; }
child() { env -i PATH="$T/bin:/usr/bin:/bin" T="$T" HOME="$T" NFTBAN_INSTALLER_BIN="$T/bin/installer" NFTBAN_LIB_DIR="$T/lib" \
    NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/data" NFTBAN_RUN_DIR="$T/run" NFTBAN_WRITERS_DIR="$T/run" \
    CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$T" timeout 90 "$@"; }
enable() { # enable <NFTBAN_TAKEOVER value>; the input comes from the caller
    OUT="$(child env NFTBAN_TAKEOVER="$1" bash -c '
        source "$NFTBAN_LIB_DIR/lib/service_control.sh" || exit 99
        nftban_refuse_under_bypass() { return 0; }
        nftban_master_switch_on() { return 1; }
        nftban_master_switch_state() { echo off; }
        cc_record_applied_baseline() { return 0; }
        nftban_enable_all' 2>&1)"; RC=$?
}

echo "=== T. approval and the check after the stop ==="
for fw in ufw firewalld iptables ip6tables; do
    state "$fw" "$fw.en"; enable "" < /dev/null
    if [[ $RC -eq 1 && -e "$T/st/$fw" && -e "$T/st/$fw.en" && ! -d "$T/data/backups" ]] && says "Nothing was changed" && says "NFTBAN_TAKEOVER=1 nftban enable"; then ok "T1 $fw, no terminal: refused before any change"; else no "T1 $fw, no terminal"; fi
done
state ufw; enable "" <<<y
if [[ $RC -eq 1 && -e "$T/st/ufw" ]] && says "Nothing was changed"; then ok "T2 a y from a pipe is no approval"; else no "T2 y from a pipe"; fi
state ufw; enable yes < /dev/null
if [[ $RC -eq 1 && -e "$T/st/ufw" ]]; then ok "T3 only the exact value 1 approves"; else no "T3 other value"; fi
for a in "" y n eof; do
    OUT="$(if [[ $a == eof ]]; then exec < /dev/null; else exec <<<"$a"; fi; child bash -c 'source "$NFTBAN_LIB_DIR/lib/service_control.sh"; _nftban_takeover_ask q' 2>&1)"; RC=$?
    want=0; [[ $a == n || $a == eof ]] && want=1
    if [[ $RC -eq $want ]]; then ok "T4 answer '${a:-Enter}' gives $want"; else no "T4 answer '${a:-Enter}'"; fi
done
state firewalld firewalld.en stuck; enable 1 < /dev/null
if [[ $RC -eq 1 ]] && says "firewalld could not be switched off" && ! called "record=firewalld:enabled:active"; then ok "T5 firewalld is still active after the stop: error, no activation"; else no "T5 firewalld still active"; fi
state ufw stuck; enable 1 < /dev/null
if [[ $RC -eq 1 ]] && says "ufw could not be switched off" && ! says "ufw stopped and disabled"; then ok "T6 ufw is still active after the stop: error"; else no "T6 ufw still active"; fi
state firewalld firewalld.en; enable 1 < /dev/null
if called "record=firewalld:enabled:active" && says "firewalld stopped and disabled (checked)"; then ok "T7 the earlier state reaches the rebuild"; else no "T7 state for the record"; fi
if [[ $RC -eq 1 && -e "$T/st/firewalld" && -e "$T/st/firewalld.en" ]] && says "Previous firewall restored: firewalld (active, its rules are in the kernel)"; then ok "T8 a failed activation starts firewalld again"; else no "T8 failed activation"; fi
state firewalld ufw; enable 1 < /dev/null
if called "record=firewalld:disabled:active,ufw:enabled:active" && [[ -e "$T/st/firewalld" && ! -e "$T/st/firewalld.en" && -e "$T/st/ufw" ]]; then ok "T9 two firewalls; the one that was not enabled comes back the same way"; else no "T9 two firewalls"; fi

echo "=== R. the record and the rollback ==="
REC="$T/data/state/commit-confirm.state"
rec() { sed -n "s/^$1=//p" "$REC" 2>/dev/null; }
cc() { OUT="$(child env NFTBAN_PREVIOUS_FIREWALLS="${PREV:-}" bash -c 'set -Eeuo pipefail; source "$NFTBAN_LIB_DIR/lib/commit_confirm.sh"
    _firewall_publish_conf() { mv -f "$1" "$2"; }; eval "$1"' _ "$1" 2>&1)"; RC=$?; }
pending() { # pending <recorded state>: an apply as rebuild --confirm leaves it, the firewall is off
    state; echo 'NFTBAN_ENABLED="true"' > "$T/etc/conf.d/services.conf"; echo old > "$T/etc/generated/nftban-boot.nft"; echo base > "$T/loaded.nft"
    PREV=""; cc 'cc_record_applied_baseline "'"$T"'/loaded.nft"'
    PREV="$1"; cc 'cc_apply_begin 120'; ID="$(rec apply_id)"; PREV=""
}
pending "firewalld:enabled:active,ufw:enabled:active"
if [[ "$(rec previous_firewalls)" == "firewalld:enabled:active,ufw:enabled:active" ]]; then ok "R1 the record names the earlier firewalls and their state"; else no "R1 record"; fi
cc "cc_rollback $ID"
if [[ $RC -eq 0 && -e "$T/st/firewalld" && -e "$T/st/ufw" ]]; then ok "R1b both firewalls are active again"; else no "R1b two firewalls"; fi
for m in "" --auto --boot; do
    pending "firewalld:enabled:active"; cc "cc_rollback $ID $m"
    if [[ -n $m ]]; then
        # systemd runs the second step; the rollback program itself starts nothing.
        [[ -e "$T/st/firewalld" ]] && no "R2 the confined program started firewalld"
        a="$ID"; [[ $m == --boot ]] && a=--boot
        cc "cc_previous_firewalls_after $a"
    fi
    if [[ $RC -eq 0 && -e "$T/st/firewalld" && -e "$T/st/firewalld.en" && "$(rec status)" == rolled-back ]]; then ok "R2 rollback ${m:-by hand}: firewalld is active and enabled"; else no "R2 rollback ${m:-by hand}"; fi
    if [[ $m == --boot ]]; then
        if called "systemctl start --no-block firewalld" && ! says "restored: firewalld"; then ok "R3 at boot the start is requested, not called restored"; else no "R3 boot text"; fi
    elif says "Previous firewall restored: firewalld (active, its rules are in the kernel)"; then ok "R3 rollback ${m:-by hand}: restored with evidence"; else no "R3 text ${m:-by hand}"; fi
done
pending "ufw:enabled:active"; cc "cc_rollback $ID --auto; cc_previous_firewalls_after $ID"
if [[ $RC -eq 0 && -e "$T/st/ufw" ]] && says "Previous firewall restored: ufw"; then ok "R4 ufw is active again"; else no "R4 ufw"; fi
pending "firewalld:disabled:active"; cc "cc_rollback $ID"
if [[ -e "$T/st/firewalld" && ! -e "$T/st/firewalld.en" ]]; then ok "R5 not enabled before: started, not enabled"; else no "R5 not enabled before"; fi
pending "ufw:enabled:active"; touch "$T/st/broken"; cc "cc_rollback $ID"
if [[ $RC -ne 0 ]] && says "NOT restored: ufw. This host has no active firewall now. Start it: ufw enable" && ! says "Previous firewall restored"; then ok "R6 it does not start: no firewall is said, with the command"; else no "R6 does not start"; fi
pending "firewalld:enabled:active"; touch "$T/st/norules"; cc "cc_rollback $ID"
if [[ $RC -ne 0 ]] && says "NOT verified: firewalld" && ! says "Previous firewall restored"; then ok "R7 active without rules is not called restored"; else no "R7 active without rules"; fi
pending ""; sed -i '/^previous_firewalls=/d' "$REC"; cc "cc_rollback $ID"
if [[ $RC -eq 0 ]] && ! says "previous firewall" && ! grep -q "ufw\|start firewalld" "$T/calls"; then ok "R8 a record of an older version: rollback as before"; else no "R8 older record"; fi
pending "ufw:enabled:active"; sed -i 's/^status=.*/status=confirmed/' "$REC"; cc "cc_rollback $ID"
if [[ ! -e "$T/st/ufw" ]] && says "already confirmed"; then ok "R9 a confirmed apply starts nothing"; else no "R9 confirmed"; fi
pending "ufw:enabled:active"; sed -i 's/^previous_firewalls=.*/previous_firewalls=nginx:enabled:active/' "$REC"; cc "cc_rollback $ID"
if [[ $RC -ne 0 && ! -e "$T/st/nginx" ]] && says "not a valid"; then ok "R10 a changed value in the record is not used"; else no "R10 changed value"; fi
pending 'nginx:enabled:active'
if [[ $RC -ne 0 && ! -e "$REC" ]] && says "could not be recorded"; then ok "R11 an unknown name is refused before the apply"; else no "R11 unknown name"; fi
pending "ufw:enabled:active"; chmod 666 "$REC"; cc "cc_rollback $ID"
if [[ $RC -ne 0 && ! -e "$T/st/ufw" ]] && says "not trusted"; then ok "R12 a record that others can write is not used"; else no "R12 untrusted record"; fi

echo "=== S. the step that systemd runs after the rollback program ==="
pending "ufw:enabled:active"
if [[ "$(grep -c "^systemd-run .*ExecStopPost=/bin/bash -c .*cc_previous_firewalls_after $ID" "$T/calls")" -ge 2 ]]; then ok "S1 the deadline unit and its retries carry the step"; else no "S1 step in the units"; fi
cc "cc_previous_firewalls_after $ID"
if [[ $RC -eq 0 && ! -e "$T/st/ufw" ]]; then ok "S2 still pending: nothing is started"; else no "S2 pending"; fi
sed -i 's/true/false/' "$T/etc/conf.d/services.conf"; cc "cc_rollback $ID --auto; cc_previous_firewalls_after $ID"
if [[ ! -e "$T/st/ufw" && "$(rec status)" == pending ]]; then ok "S3 a deferred decision starts nothing"; else no "S3 deferred"; fi
pending "ufw:enabled:active"; sed -i 's/^status=.*/status=confirmed/' "$REC"; cc "cc_rollback $ID --auto; cc_previous_firewalls_after $ID"
if [[ ! -e "$T/st/ufw" ]]; then ok "S4 after a confirm nothing is started"; else no "S4 confirmed"; fi
pending "ufw:enabled:active"; chmod 666 "$REC"; cc "cc_rollback $ID --auto || true; cc_previous_firewalls_after $ID"
if [[ ! -e "$T/st/ufw" ]]; then ok "S5 a refused rollback starts nothing"; else no "S5 refused"; fi
pending "ufw:enabled:active"; cc "cc_rollback $ID --auto; cc_previous_firewalls_after other-id"
if [[ ! -e "$T/st/ufw" && "$(rec previous_firewall_due)" == "$ID" ]]; then ok "S6 the unit of another apply starts nothing"; else no "S6 other apply"; fi
facts() { OUT="$(child env NFTBAN_STATE_DIR="$T/data/state" bash -c 'source "$NFTBAN_LIB_DIR/lib/lifecycle_facts.sh"; nftban_lifecycle_collect >/dev/null 2>&1; echo "$LF_CC"' 2>&1)"; }
facts; if says "NOT confirmed as active yet"; then ok "S7 the status facts say that it is not started yet"; else no "S7 status, due"; fi
cc "cc_previous_firewalls_after $ID"; [[ "$(rec previous_firewall_result)" == *"Previous firewall restored: ufw"* && -z "$(rec previous_firewall_due)" ]] && ok "S8 the checked result is in the record" || no "S8 result in the record"
facts; if says "Previous firewall restored: ufw"; then ok "S9 the status facts show the result"; else no "S9 status, result"; fi
pending "firewalld:enabled:active"; touch "$T/slow"; t0=$SECONDS; cc "cc_rollback $ID --boot; cc_previous_firewalls_after --boot"
if (( SECONDS - t0 < 7 )); then ok "S9a the boot step does not wait for systemd-run: the timer can start only after this step"; else no "S9a the boot waits"; fi
rm -f "$T/slow"; sleep 1
if [[ "$(rec previous_firewall_due)" == "$ID" ]] && grep -q "^systemd-run .*--on-active=60s .*cc_previous_firewalls_after $ID" "$T/calls"; then ok "S9b at boot the check is planned and the record stays open"; else no "S9b boot check"; fi
cc "cc_previous_firewalls_after $ID"
if [[ "$(rec previous_firewall_result)" == *"Previous firewall restored: firewalld"* && -z "$(rec previous_firewall_due)" ]]; then ok "S9c the later check writes the result"; else no "S9c later check"; fi
: > "$T/calls"; cc "cc_previous_firewalls_after $ID; cc_previous_firewalls_after --boot"
if ! grep -q "force enable\|start" "$T/calls"; then ok "S10 a second run does nothing"; else no "S10 second run"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
