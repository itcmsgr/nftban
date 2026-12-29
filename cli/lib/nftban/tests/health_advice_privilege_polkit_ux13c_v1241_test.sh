#!/usr/bin/env bash
# =============================================================================
# NFTBan - health FIX lines state the real privilege (polkit, not sudo)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health-advice-privilege-polkit-ux13c-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_advice_privilege_polkit_ux13c_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="v1.241 UX-13c. The NFTBan privilege model is polkit: the nftban group is the operator and may start/stop/restart allowlisted units (packaging/polkit-1/rules.d/10-nftban-systemd.rules); nftban-auditor is read-only. Health FIX lines told the operator to use sudo. Each line was classified on a lab host by real execution as a non-root nftban-group member: (a) `systemctl start nftband.service` and `start nftban-unified-exporter.timer` are authorized, so the line names the command with no privilege prefix; (b) `systemctl enable` is NOT authorized (systemd asks polkit for manage-unit-files with no unit details, so the allowlist cannot match), nftband.socket / vmagent / the Pro timers are not in the allowlist, and chmod/chown of root-owned files need root, so these say 'FIX (as root):'; (c) wrong commands: './install.sh systemd' and 'cp install/bash-completion/...' name files that the package does not ship (reinstall the package instead), and the LoginMon IPC 'socket missing' line said `start nftband.service` in a branch that runs only while that service is active (the socket path belongs to nftband.socket). Drives the real check functions with stubbed systemd state and asserts the wording; static arms forbid sudo in any advice line of the five health-check files (modules excluded); contract arms pin the polkit allowlist facts the wording depends on."
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_core.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh,cli/lib/nftban/core/nftban_health_checks_services.sh,cli/lib/nftban/core/nftban_health_checks_config.sh,cli/lib/nftban/core/nftban_health_checks_security.sh,packaging/polkit-1/rules.d/10-nftban-systemd.rules"
# meta:inventory.binaries="bash,awk,grep,sed"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
has(){ grep -F -- "$2" <<<"$1" >/dev/null; }
echo "=== health_advice_privilege_polkit_ux13c_v1241 ==="

HCORE="$ROOT/cli/lib/nftban/core/nftban_health_checks_core.sh"
HINT="$ROOT/cli/lib/nftban/core/nftban_health_checks_integrations.sh"
HSVC="$ROOT/cli/lib/nftban/core/nftban_health_checks_services.sh"
HCFG="$ROOT/cli/lib/nftban/core/nftban_health_checks_config.sh"
HSEC="$ROOT/cli/lib/nftban/core/nftban_health_checks_security.sh"
POLKIT="$ROOT/packaging/polkit-1/rules.d/10-nftban-systemd.rules"
for f in "$HCORE" "$HINT" "$HSVC" "$HCFG" "$HSEC" "$POLKIT"; do [[ -f "$f" ]] || { echo "  FATAL: $f missing"; exit 2; }; done
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# Extract one function body from a file (brace-depth walk).
fn(){ awk -v f="$2" '$0 ~ "^[[:space:]]*"f"\\(\\)[[:space:]]*\\{"{d=1}
      d{print; n=gsub(/\{/,"{"); m=gsub(/\}/,"}"); depth+=n-m; if(depth<=0&&NR>1)exit}' "$1"; }

# ⛔ SUBJECT-EXECUTION GUARD: a function that failed to extract prints nothing,
#    and "no sudo in the output" would then pass vacuously.
for pair in "$HCORE:nftban_health_check_queue_processor" "$HSVC:nftban_health_check_daemon" \
            "$HSVC:nftban_health_check_timers" "$HSVC:nftban_health_check_login_monitor_ipc" \
            "$HINT:nftban_health_check_metrics" "$HINT:nftban_health_check_pro"; do
    if fn "${pair%%:*}" "${pair#*:}" | grep -F 'NFTBAN_HEALTH_RESULTS' >/dev/null; then :; else
        echo "  FATAL: could not extract ${pair#*:} — refusing to report on a subject that never executed"; exit 2
    fi
done
ok "V0 every driven check function extracted from source (arms below are not vacuous)"

# run <stub-block> <file:function ...> <call>  → prints every issue/warning/error line
run(){
    local stubs="$1" call="$2"; shift 2
    local w; w="$(mktemp -d "$WORK/case.XXXXXX")"
    {
        echo 'HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_NOT_INSTALLED=4; HEALTH_DISABLED=5'
        echo 'declare -A NFTBAN_HEALTH_RESULTS; declare -A NFTBAN_HEALTH_ISSUES'
        echo 'NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()'
        echo "W='$w'; NFTBAN_LIB_DIR='$w/lib'; NFTBAN_CONFIG_DIR='$w/etc'; NFTBAN_RUN_DIR='$w/run'"
        echo 'mkdir -p "$W/lib/sbin" "$W/lib/exporters" "$W/etc" "$W/run"'
        printf '%s\n' "$stubs"
        local p; for p in "$@"; do fn "${p%%:*}" "${p#*:}"; done
        echo "$call"
        echo 'for k in "${!NFTBAN_HEALTH_ISSUES[@]}"; do printf "%s\n" "${NFTBAN_HEALTH_ISSUES[$k]}"; done'
        echo 'printf "%s\n" "${NFTBAN_HEALTH_WARNINGS[@]}" "${NFTBAN_HEALTH_ERRORS[@]}"'
    } > "$w/h.sh"
    bash "$w/h.sh" 2>/dev/null
}

echo "--- Q. queue processor not executable (root-owned file: needs root) ---"
out=$(run 'printf "#!/bin/sh\n" > "$W/lib/sbin/nftban-queue-processor"; chmod 644 "$W/lib/sbin/nftban-queue-processor"' \
      'nftban_health_check_queue_processor 0' "$HCORE:nftban_health_check_queue_processor")
has "$out" "FIX (as root): chmod 755 " && ok "Q1 chmod advice says 'as root'" || no "Q1 chmod advice lacks 'FIX (as root):'" "$out"
has "$out" "sudo" && no "Q2 queue-processor advice still says sudo" "$out" || ok "Q2 no sudo"

echo "--- D. daemon: socket down, service down, service not enabled ---"
DSTUB='_health_service_exists(){ return 0; }; _health_service_active(){ return 1; }; _health_service_enabled(){ return 1; }'
out=$(run "$DSTUB" 'nftban_health_check_daemon 0' "$HSVC:nftban_health_check_daemon")
has "$out" "FIX (as root): systemctl start nftband.socket" && ok "D1 nftband.socket (not allowlisted) → as root" || no "D1 socket advice wrong" "$out"
if has "$out" "FIX: systemctl start nftband.service (allowed for the nftban group)"; then
    ok "D2 start nftband.service → operator command, no root/sudo prefix (polkit allows it)"
else
    no "D2 start nftband.service advice is not the operator form" "$out"
fi
has "$out" "FIX (as root): systemctl enable nftband.service" && ok "D3 enable (manage-unit-files) → as root" || no "D3 enable advice wrong" "$out"
has "$out" "sudo" && no "D4 daemon advice still says sudo" "$out" || ok "D4 no sudo"

echo "--- T. timers: disabled core timer; timers missing ---"
TSTUB='systemctl(){ case "$1" in list-unit-files) printf "%s enabled\n" "$2";; is-failed) return 1;; is-enabled) return 1;; is-active) return 3;; *) return 1;; esac; }'
out=$(run "$TSTUB" 'nftban_health_check_timers 0' "$HSVC:nftban_health_check_timers")
has "$out" "FIX (as root): systemctl enable --now nftban-maintenance.timer" && ok "T1 disabled timer → enable --now as root" || no "T1 disabled-timer advice wrong" "$out"
has "$out" "sudo" && no "T2 timer advice still says sudo" "$out" || ok "T2 no sudo"
TSTUB2='systemctl(){ case "$1" in list-unit-files) return 0;; *) return 1;; esac; }'   # empty listing = not installed
out=$(run "$TSTUB2" 'nftban_health_check_timers 0' "$HSVC:nftban_health_check_timers")
if has "$out" "reinstall the nftban package" && ! has "$out" "install.sh"; then
    ok "T3 missing timers → reinstall the package (install.sh is not shipped)"
else
    no "T3 missing-timer advice still points to install.sh" "$out"
fi

echo "--- M. metrics: exporter not executable; timer enabled-but-stopped / disabled / missing ---"
MBASE='NFTBAN_METRICS_ENABLED=true; printf "#!/bin/sh\n" > "$W/lib/exporters/nftban_unified_exporter.sh"; chmod 644 "$W/lib/exporters/nftban_unified_exporter.sh"; nftban_timer_is_active(){ return 1; }'
MFN=("$HINT:_health_exporter_timer_fix" "$HINT:nftban_health_check_metrics")
out=$(run "$MBASE; nftban_service_exists(){ return 0; }; systemctl(){ [[ \$1 == is-enabled ]] && return 0; return 1; }" 'nftban_health_check_metrics' "${MFN[@]}")
if has "$out" "package file modified: " && has "$out" "reinstall the nftban-core package" && ! has "$out" "sudo"; then
    ok "M1 exporter not executable → reinstall the package (owner D24: package files are not chmodded)"
else
    no "M1 exporter advice wrong" "$out"
fi
if has "$out" "FIX: systemctl start nftban-unified-exporter.timer (allowed for the nftban group)" \
   && ! has "$out" "enable --now nftban-unified-exporter.timer"; then
    ok "M2 enabled-but-stopped timer → operator 'systemctl start' only (polkit allows it)"
else
    no "M2 enabled-but-stopped timer advice is not the narrow operator start" "$out"
fi
out=$(run "$MBASE; nftban_service_exists(){ return 0; }; systemctl(){ return 1; }" 'nftban_health_check_metrics' "${MFN[@]}")
has "$out" "FIX (as root): systemctl enable --now nftban-unified-exporter.timer" && ok "M3 disabled timer → enable --now as root" || no "M3 disabled-timer advice wrong" "$out"
out=$(run "$MBASE; nftban_service_exists(){ return 1; }; systemctl(){ return 1; }" 'nftban_health_check_metrics' "${MFN[@]}")
if has "$out" "FIX: reinstall the nftban package from a root shell (it ships nftban-unified-exporter.timer)" && ! has "$out" "install.sh"; then
    ok "M4 timer not installed → reinstall the package"
else
    no "M4 missing exporter timer still points to install.sh" "$out"
fi
has "$out" "sudo" && no "M5 metrics advice still says sudo" "$out" || ok "M5 no sudo"

echo "--- P. Pro: token mode, vmagent, Pro timers (not in the polkit allowlist) ---"
PSTUB='NFTBAN_PRO_ENABLED=true; NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token"; printf x > "$NFTBAN_PRO_TOKEN_FILE"; chmod 644 "$NFTBAN_PRO_TOKEN_FILE"; NFTBAN_PRO_SERVER_ID_FILE="$W/etc/server_id"; nftban_service_is_active(){ return 1; }; nftban_service_exists(){ return 0; }; nftban_timer_is_active(){ return 1; }'
out=$(run "$PSTUB" 'nftban_health_check_pro' "$HINT:nftban_health_check_pro")
has "$out" "FIX (as root): chmod 600 " && ok "P1 token chmod → as root" || no "P1 token chmod advice wrong" "$out"
has "$out" "FIX (as root): systemctl enable --now vmagent" && ok "P2 vmagent → as root" || no "P2 vmagent advice wrong" "$out"
has "$out" "FIX (as root): systemctl enable --now nftban-pro-license.timer" && ok "P3 Pro timer → as root" || no "P3 Pro timer advice wrong" "$out"
has "$out" "sudo" && no "P4 Pro advice still says sudo" "$out" || ok "P4 no sudo"

echo "--- R. actions of the advised command that need root ---"
for pair in "$HSVC|FIX (as root): nftban health fix services (rewrites the PID file" \
            "$HSVC|FIX (as root): systemctl status \$backing_service; systemctl reset-failed" \
            "$HCORE|FIX (as root): nftban permissions enforce" "$HCORE|FIX (as root): chmod 755 \$config_bin" \
            "$HSEC|FIX (as root): systemctl start \$polkit_service"; do
    has "$(cat "${pair%%|*}")" "${pair#*|}" && ok "R1 '${pair#*|}'" || no "R1 root not stated" "${pair#*|}"
done

echo "--- L. LoginMon IPC socket missing while nftband.service is active ---"
LSTUB='systemctl(){ return 0; }; printf "NFTBAN_LOGIN_MONITOR_ENABLED=\"true\"\n" > "$NFTBAN_CONFIG_DIR/nftban.conf"'
out=$(run "$LSTUB" 'nftban_health_check_login_monitor_ipc' "$HSVC:nftban_health_check_login_monitor_ipc")
has "$out" "FIX (as root): systemctl restart nftband.socket nftband.service" && ok "L1 socket owner (nftband.socket) is restarted" || no "L1 IPC socket advice wrong" "$out"
has "$out" "systemctl start nftband.service" && no "L2 advice still starts an already-active service (no-op)" "$out" || ok "L2 no no-op start of the active daemon"

echo "--- A. auditor ACL advice names the command that sets ACLs ---"
out=$(run 'NFTBAN_LOG_DIR="$W"; getfacl(){ printf "# file: x\ngroup::r-x\n"; }; getent(){ return 0; }' \
      'nftban_health_check_auditor_acls 0' "$HCORE:nftban_health_check_auditor_acls")
has "$out" "FIX (as root): nftban health fix permissions" && ok "A1 names 'nftban health fix permissions', as root" || no "A1 ACL FIX line wrong" "$out"
has "$out" "permissions enforce" && no "A2 still offers 'permissions enforce' (sets no auditor ACL)" "$out" || ok "A2 'permissions enforce' is not offered"
if fn "$ROOT/cli/lib/nftban/core/nftban_health_fixes.sh" nftban_health_fix_permissions | grep -F 'nftban_health_fix_auditor_acls' >/dev/null \
   && ! grep -E 'setfacl.*nftban-auditor' "$ROOT/cli/lib/nftban/core/nftban_permissions.sh" >/dev/null; then
    ok "A3 contract: health fix permissions sets the auditor ACLs; permissions enforce does not"
else
    no "A3 the ACL authority moved: re-check the FIX wording"
fi

echo "--- S. static: no FIX/advice line in the owned health-check files says sudo or install.sh ---"
# Executable lines only: comments may name the old wording to explain the change.
bad_lines=""
for f in "$HCORE" "$HINT" "$HSVC" "$HCFG" "$HSEC"; do
    hits=$(sed 's/^[[:space:]]*#.*$//' "$f" | grep -n -E '\+=\(".*\bsudo\b' || true)
    [[ -n "$hits" ]] && bad_lines+="${f##*/}: ${hits//$'\n'/ | } ; "
done
[[ -z "$bad_lines" ]] && ok "S1 no executable advice line says sudo" || no "S1 sudo advice remains" "$bad_lines"
bad_lines=""
for f in "$HCORE" "$HINT" "$HSVC" "$HCFG" "$HSEC"; do
    hits=$(sed 's/^[[:space:]]*#.*$//' "$f" | grep -n -E '\+=\(".*(install\.sh|cp install/)' || true)
    [[ -n "$hits" ]] && bad_lines+="${f##*/}: ${hits//$'\n'/ | } ; "
done
[[ -z "$bad_lines" ]] && ok "S2 no advice line points to unshipped source-tree files" || no "S2 source-tree advice remains" "$bad_lines"

echo "--- C. contract: the polkit facts this wording depends on ---"
ALLOW="$(awk '/var allowedUnits/,/\];/' "$POLKIT")"
has "$ALLOW" '"nftband.service"' && ok "C1 nftband.service is allowlisted (operator start is valid)" || no "C1 nftband.service left the allowlist: D2 wording is now wrong"
has "$ALLOW" '"nftban-unified-exporter.timer"' && ok "C2 nftban-unified-exporter.timer is allowlisted (M2 wording valid)" || no "C2 exporter timer left the allowlist: M2 wording is now wrong"
for u in nftband.socket vmagent.service nftban-pro-license.timer nftban-pro-inventory.timer nftban-pro-health.timer; do
    has "$ALLOW" "\"$u\"" && no "C3 $u is now allowlisted: drop its 'as root' prefix" || ok "C3 $u not allowlisted (as root is correct)"
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
