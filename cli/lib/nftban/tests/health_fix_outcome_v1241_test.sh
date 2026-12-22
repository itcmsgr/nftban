#!/usr/bin/env bash
# =============================================================================
# NFTBan - health fix reports what its steps returned (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_fix_outcome_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="health fix printed 'Fix complete!' and returned 0 in every case, also when the permission repair was refused (measured on EL9 and EL10 through nftban-health-fix.service). The REAL functions are cut from cli/cmd_health_core.sh and core/nftban_health_fixes.sh (NFTBAN_TEST_SUBJECT_LIB can name another tree for the BEFORE run) and run with stubs. O1 one target, step ok: rc 0, 'Fix finished'. O2 one target, step fails: rc 1, 'Fix FAILED: permissions'. O3 all, one step fails: rc 1, 'Fix INCOMPLETE' names it, the later steps still run. O4 all, every step ok: rc 0. P1/P2 the real permissions step returns the result of the enforcement module. S1/S2 the real services step: a unit that does not start is not printed as restarted, rc 1; one that starts is, rc 0. C1 the real system configuration step: a file that cannot be written is not printed as updated, rc 1. Stubs and temp dirs only; nothing on the host is called."
# meta:input="cli/lib/nftban/cli/cmd_health_core.sh, cli/lib/nftban/core/nftban_health_fixes.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,mktemp,mkdir,chmod,grep,rm"
# meta:inventory.files="cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/core/nftban_health_fixes.sh"
# meta:inventory.binaries="bash,awk,mktemp,mkdir,chmod,grep,rm"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_TEST_SUBJECT_LIB,PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_fix_outcome_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-fix"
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
SUBJ="${NFTBAN_TEST_SUBJECT_LIB:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
cut_fn() { awk -v n="$1" 'index($0, n "() {")==1 {p=1} p {print} p && /^}/ {exit}' "$2"; }  # name file

T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/lib/core"
{ cut_fn _nftban_hf_step "$SUBJ/cli/cmd_health_core.sh"; cut_fn nftban_health_cmd_fix "$SUBJ/cli/cmd_health_core.sh"; } > "$T/cmd.sh"
cut_fn nftban_health_fix_permissions "$SUBJ/core/nftban_health_fixes.sh" > "$T/perms.sh"
cut_fn nftban_health_fix_services "$SUBJ/core/nftban_health_fixes.sh" > "$T/services.sh"
cut_fn nftban_health_fix_system_config "$SUBJ/core/nftban_health_fixes.sh" > "$T/sysconf.sh"
for f in cmd perms services sysconf; do
    grep -q '^nftban_health_' "$T/$f.sh" || { echo "PRECONDITION_MISSING: function for $f not found in $SUBJ" >&2; exit 1; }
done
# Host commands that health fix calls: stubs only. systemctl: UNIT_RC decides restart/start.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
    list-unit-files|is-enabled) exit 0 ;;
    restart|start) exit "${UNIT_RC:-0}" ;;
    is-active) case "$2" in nftband.service|nftban-health.timer) exit 3 ;; esac; exit 0 ;;
esac
exit 1
EOF
printf '#!/bin/sh\nexit 0\n' > "$T/bin/nftban"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"
chmod +x "$T/bin/systemctl" "$T/bin/nftban" "$T/bin/logger"

# run_fix <failing step or none> <target>: the real command function, every repair step a stub that
# records its name; the named step returns 1.
run_fix() {
    PATH="$T/bin:$PATH" FAILING="$1" CALLS="$T/calls" bash -c '
        : > "$CALLS"
        for s in permissions directories services system_config polkit nftables daemon_memory whitelist displaced; do
            eval "nftban_health_fix_$s() { echo $s >> \"\$CALLS\"; [ \"\$FAILING\" != $s ]; }"
        done
        nftban_refuse_without_authority() { return 0; }
        nftban_detect_panel() { echo none; }
        _nftban_csf_activity() { echo not-active; }
        nftban_cleanup_ghost_tables() { :; }
        nftban_health_check_ssh_port() { :; }
        nftban_health_check_queue_processor() { :; }
        nftban_health_check_maintenance_lock() { :; }
        source "$1"; nftban_health_cmd_fix "$2" --yes; echo "RC=$?"' _ "$T/cmd.sh" "$2" </dev/null 2>&1
}

o=$(run_fix none permissions)
if grep -qx 'RC=0' <<<"$o" && grep -q 'Fix finished: no repair step reported a failure' <<<"$o"; then ok "O1 step ok: rc 0, Fix finished"; else no "O1 $(tail -n 5 <<<"$o")"; fi

o=$(run_fix permissions permissions)
if grep -qx 'RC=1' <<<"$o" && grep -q 'Fix FAILED: permissions' <<<"$o" && ! grep -qE 'Fix (complete|finished)' <<<"$o"; then
    ok "O2 step fails: rc 1, Fix FAILED names it, no success line"
else no "O2 $(tail -n 5 <<<"$o")"; fi

o=$(run_fix permissions all)
if grep -qx 'RC=1' <<<"$o" && grep -qE 'Fix INCOMPLETE: 1 of [0-9]+ repair steps did not finish: permissions$' <<<"$o" \
   && ! grep -qE 'Fix (complete|finished)' <<<"$o" && grep -qx displaced "$T/calls" && grep -qx nftables "$T/calls"; then
    ok "O3 all, one step fails: rc 1, INCOMPLETE names it, the later steps still ran"
else no "O3 $(tail -n 5 <<<"$o")"; fi

o=$(run_fix none all)
if grep -qx 'RC=0' <<<"$o" && grep -q 'Fix finished' <<<"$o" && ! grep -qE 'INCOMPLETE|FAILED' <<<"$o"; then ok "O4 all, every step ok: rc 0"; else no "O4 $(tail -n 5 <<<"$o")"; fi

# The real permissions step with a stub enforcement module (the runtime directory block needs root).
run_perms() {
    printf 'nftban_permissions_enforce_all() { return %s; }\n' "$1" > "$T/lib/core/nftban_permissions.sh"
    NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/none" NFTBAN_LOG_DIR="$T/none" bash -c '
        nftban_health_fix_auditor_acls() { :; }; _nftban_hf_usr_check() { return 0; }
        source "$1"; nftban_health_fix_permissions; echo "RC=$?"' _ "$T/perms.sh" 2>&1
}
if [[ $(id -u) -ne 0 ]]; then
    o=$(run_perms 1); if grep -qx 'RC=1' <<<"$o"; then ok "P1 enforcement failed: the step returns 1"; else no "P1 $(tail -n 2 <<<"$o")"; fi
    o=$(run_perms 0); if grep -qx 'RC=0' <<<"$o"; then ok "P2 enforcement ok: the step returns 0"; else no "P2 $(tail -n 2 <<<"$o")"; fi
else
    echo "  [SKIP] P1/P2 as root (the step would write to the real /run/nftban)"
fi

run_services() {
    PATH="$T/bin:$PATH" UNIT_RC="$1" NFTBAN_LIB_DIR="$T/lib" bash -c '
        _nftban_health_fix_stale_pid_file() { return 1; }; _nftban_hf_usr_drift() { :; }
        source "$1"; nftban_health_fix_services; echo "RC=$?"' _ "$T/services.sh" 2>&1
}
o=$(run_services 1)
if grep -qx 'RC=1' <<<"$o" && grep -q 'nftband.service did not start' <<<"$o" && ! grep -qE 'Restarted nftband|Started nftban-health' <<<"$o"; then
    ok "S1 a unit that does not start: named, not printed as restarted, rc 1"
else no "S1 $(tail -n 4 <<<"$o")"; fi
o=$(run_services 0)
if grep -qx 'RC=0' <<<"$o" && grep -q 'Restarted nftband.service' <<<"$o" && grep -q 'Started nftban-health.timer' <<<"$o"; then
    ok "S2 units that start: reported as restarted, rc 0"
else no "S2 $(tail -n 4 <<<"$o")"; fi

# system.conf is a directory here, so the write fails for every user. The lib dir has no logrotate
# template, so nothing is written under /etc.
mkdir -p "$T/data/config/system.conf"
o=$(NFTBAN_LIB_DIR="$T/lib" NFTBAN_DATA_DIR="$T/data" bash -c '
    id() { echo 990; }; getent() { echo "nftban-auditor:x:991:"; }; chown() { :; }; chmod() { :; }
    source "$1"; nftban_health_fix_system_config; echo "RC=$?"' _ "$T/sysconf.sh" 2>&1)
if grep -qx 'RC=1' <<<"$o" && grep -q 'Cannot write' <<<"$o" && ! grep -q 'Updated' <<<"$o"; then
    ok "C1 system.conf cannot be written: named, not printed as updated, rc 1"
else no "C1 $(tail -n 4 <<<"$o")"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
