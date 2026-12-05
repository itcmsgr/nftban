#!/usr/bin/env bash
# =============================================================================
# NFTBan - health warns when LoginMon cannot see postfix/dovecot in the journal
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health-loginmon-mail-journal-v1239-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_loginmon_mail_journal_v1239_test"
# meta:ta.owner="health"
# meta:ta.module="login-monitor"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="v1.239 (owner 2026-12-02). Since #1597 the Go LoginMon reads postfix and dovecot ONLY from the systemd journal (SYSLOG_FACILITY 2,4,10,11); the shared maillog is NOT_USED, so a host whose mail daemons do not reach the journal loses mail login detection silently. nftban_health_check_login_monitor_ipc now carries a second row, loginmon_mail_journal, that makes the loss visible. Drives the REAL check functions (extracted by name from core/nftban_health_checks_services.sh) with fake systemctl/journalctl/postconf executables on PATH (in-memory, no journal or firewall change). Arms: M1 active+entries -> OK; M2 postfix active+0 entries -> WARNING with the owner text; M3 no active mail unit -> no row; M4 journal unreadable -> UNKNOWN (6), never OK/WARNING; M5 LoginMon disabled -> no row; M6 per-service verdict; M7 account that sees no system entries -> UNKNOWN; M8 postfix with its own maillog_file is not reported; M9 the probe asks for the facilities LoginMon reads; R1-R3 rendering/counting. On a tree without the row (origin/main c2419622) M1/M2/M4/M6/M7 FAIL."
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_services.sh,cli/lib/nftban/core/nftban_health_render.sh,cli/lib/nftban/core/nftban_health.sh"
# meta:inventory.binaries="bash,awk,timeout"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${MAILJ_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
echo "=== health_loginmon_mail_journal_v1239 ==="

HS="$ROOT/cli/lib/nftban/core/nftban_health_checks_services.sh"
HR="$ROOT/cli/lib/nftban/core/nftban_health_render.sh"
HC="$ROOT/cli/lib/nftban/core/nftban_health.sh"
for f in "$HS" "$HR" "$HC"; do [[ -f "$f" ]] || { echo "  FATAL: $f missing"; exit 2; }; done
command -v timeout >/dev/null 2>&1 || { echo "  FATAL: timeout (coreutils) needed"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

fn(){ awk -v f="$2" '$0 ~ "^[[:space:]]*"f"\\(\\)[[:space:]]*\\{"{d=1}
      d{print; n=gsub(/\{/,"{"); m=gsub(/\}/,"}"); depth+=n-m; if(depth<=0&&NR>1)exit}' "$1"; }

# SUBJECT-EXECUTION GUARD: the LoginMon check must extract; a subject that never
# ran prints the same empty row as one that found nothing.
if fn "$HS" nftban_health_check_login_monitor_ipc | grep -F 'NFTBAN_HEALTH_RESULTS' >/dev/null; then
    ok "subject nftban_health_check_login_monitor_ipc extracted"
else
    echo "  FATAL: could not extract nftban_health_check_login_monitor_ipc"; exit 2
fi

# Fake executables. Inputs come from env:
#   FAKE_UNITS   lines printed by `systemctl list-units` ("postfix.service loaded active running x")
#   FAKE_MAIL    space list of _SYSTEMD_UNIT values that HAVE journal entries
#   FAKE_PID1    "yes" = journal shows PID 1 entries; anything else = none
#   FAKE_JRC     journalctl exit code (default 0)
#   FAKE_MAILLOG postconf -h maillog_file answer
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active) exit 0 ;;
  list-units) [[ -n "${FAKE_UNITS:-}" ]] && printf '%s\n' "$FAKE_UNITS"; exit 0 ;;
esac
exit 0
EOF
cat > "$BIN/journalctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
rc="${FAKE_JRC:-0}"; [[ "$rc" -ne 0 ]] && exit "$rc"
want_fac=0; unit_hit=0; pid1=0
for a in "$@"; do
  case "$a" in
    _PID=1) pid1=1 ;;
    SYSLOG_FACILITY=2) want_fac=1 ;;
    _SYSTEMD_UNIT=*) for u in ${FAKE_MAIL:-}; do [[ "${a#_SYSTEMD_UNIT=}" == "$u" ]] && unit_hit=1; done ;;
  esac
done
if [[ $pid1 -eq 1 ]]; then [[ "${FAKE_PID1:-yes}" == yes ]] && echo "1764700000.000000 host systemd[1]: Started x."; exit 0; fi
# Entries are only "visible" to a query that asks for a facility LoginMon reads.
[[ $unit_hit -eq 1 && $want_fac -eq 1 ]] && echo "1764700000.000000 host postfix/smtpd[9]: connect from x"
exit 0
EOF
cat > "$BIN/postconf" <<'EOF'
#!/bin/bash
printf '%s\n' "${FAKE_MAILLOG:-}"
EOF
chmod 0755 "$BIN"/*

GO_ON='NFTBAN_LOGIN_MONITOR_ENABLED="true"'
GO_OFF='NFTBAN_LOGIN_MONITOR_ENABLED="false"'
PF='postfix.service loaded active running Postfix'
DV='dovecot.service loaded active running Dovecot'

# drive <nftban.conf body> ; env FAKE_* set by the caller. Emits "result|issues|warnings"
drive(){
    local w; w="$(mktemp -d "$WORK/case.XXXXXX")"
    mkdir -p "$w/etc" "$w/run"
    printf '%s\n' "$1" > "$w/etc/nftban.conf"
    {
        echo 'set -uo pipefail'
        # CLI_IFS=1: the IFS the real CLI runs under (cmd_health.sh: IFS=$'\n\t').
        [[ "${CLI_IFS:-0}" == 1 ]] && echo "IFS=\$'\\n\\t'"
        echo 'HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_DISABLED=5; HEALTH_UNKNOWN=6'
        echo 'declare -A NFTBAN_HEALTH_RESULTS; declare -A NFTBAN_HEALTH_ISSUES'
        echo 'NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()'
        echo "NFTBAN_CONFIG_DIR='$w/etc'"
        echo "NFTBAN_RUN_DIR='$w/run'"
        fn "$HS" nftban_health_check_login_monitor_ipc
        fn "$HS" nftban_health_check_loginmon_mail_journal
        cat <<'DRV'
nftban_health_check_login_monitor_ipc >/dev/null 2>&1
printf '%s|%s|%s\n' "${NFTBAN_HEALTH_RESULTS[loginmon_mail_journal]:-NONE}" \
    "${NFTBAN_HEALTH_ISSUES[loginmon_mail_journal]:-}" "${NFTBAN_HEALTH_WARNINGS[*]:-}"
DRV
    } > "$w/h.sh"
    PATH="$BIN:$PATH" FAKE_LOG="$w/journal.args" bash "$w/h.sh" 2>/dev/null | tail -1
    cp "$w/journal.args" "$WORK/last.args" 2>/dev/null || : > "$WORK/last.args"
}
reset(){ unset FAKE_UNITS FAKE_MAIL FAKE_PID1 FAKE_JRC FAKE_MAILLOG; }
res(){ echo "${1%%|*}"; }
WTEXT='LoginMon cannot see postfix in the journal — mail login failures are not detected (check journald storage / postfix log_path)'

echo "--- M. verdicts ---"
reset; export FAKE_UNITS="$PF"$'\n'"$DV" FAKE_MAIL="postfix.service dovecot.service"
r=$(drive "$GO_ON")
[[ "$(res "$r")" == "0" && "$r" != *"cannot see"* ]] && ok "M1 active + entries -> OK, no warning" || no "M1 active+entries" "$r"

reset; export FAKE_UNITS="$PF" FAKE_MAIL=""
r=$(drive "$GO_ON")
if [[ "$(res "$r")" == "1" && "$r" == *"$WTEXT"* && "$r" == *"Check: journalctl -u postfix.service --since -24h -n 5"* ]]; then
    ok "M2 postfix active + 0 entries -> WARNING with the owner text and the next command"
else no "M2 active+0 entries" "$r"; fi
[[ "$r" != *sudo* ]] && ok "M2b no sudo hint (polkit model)" || no "M2b sudo hint present" "$r"

reset; export FAKE_UNITS="" FAKE_MAIL=""
r=$(drive "$GO_ON")
[[ "$(res "$r")" == "NONE" ]] && ok "M3 no active mail unit -> no row" || no "M3 inactive produced a row" "$r"

reset; export FAKE_UNITS="$PF" FAKE_MAIL="postfix.service" FAKE_JRC=1
r=$(drive "$GO_ON")
if [[ "$(res "$r")" == "6" && "$r" == *UNKNOWN* && "$r" != *"cannot see"* ]]; then
    ok "M4 journal unreadable -> UNKNOWN (6), not OK, not WARNING"
else no "M4 journal unreadable" "$r"; fi

reset; export FAKE_UNITS="$PF" FAKE_MAIL=""
r=$(drive "$GO_OFF")
[[ "$(res "$r")" == "NONE" ]] && ok "M5 LoginMon disabled -> no row" || no "M5 disabled produced a row" "$r"

reset; export FAKE_UNITS="$PF"$'\n'"$DV" FAKE_MAIL="postfix.service"
r=$(drive "$GO_ON")
if [[ "$(res "$r")" == "1" && "$r" == *"cannot see dovecot"* && "$r" != *"cannot see postfix"* ]]; then
    ok "M6 only the blind service (dovecot) is named"
else no "M6 per-service verdict" "$r"; fi

reset; export FAKE_UNITS="$PF" FAKE_MAIL="" FAKE_PID1=no
r=$(drive "$GO_ON")
if [[ $EUID -ne 0 ]]; then
    [[ "$(res "$r")" == "6" && "$r" != *"cannot see"* ]] && ok "M7 account sees no system entries -> UNKNOWN, not a false WARNING" \
        || no "M7 invisible journal reported as coverage loss" "$r"
else
    [[ "$(res "$r")" == "1" ]] && ok "M7 (root) journal stores no system entries -> WARNING" || no "M7 root empty journal" "$r"
fi

reset; touch "$WORK/postfix.log"; export FAKE_UNITS="$PF" FAKE_MAIL="" FAKE_MAILLOG="$WORK/postfix.log"
r=$(drive "$GO_ON")
[[ "$(res "$r")" == "NONE" ]] && ok "M8 postfix maillog_file (read from its file by LoginMon) -> not reported" || no "M8 postfix own file" "$r"

reset; export FAKE_UNITS="postfix.service loaded active exited x"$'\n'"postfix@-.service loaded active running x" FAKE_MAIL="postfix@-.service"
r=$(drive "$GO_ON")
args="$(grep -F '_SYSTEMD_UNIT=' "$WORK/last.args" || true)"
if [[ "$(res "$r")" == "0" && "$args" == *"SYSLOG_FACILITY=2 SYSLOG_FACILITY=4 SYSLOG_FACILITY=10 SYSLOG_FACILITY=11"* \
      && "$args" == *"--since=-24h"* && "$args" == *"-n 1"* ]]; then
    ok "M9 Debian postfix@-.service matched; query bounded to 24h and LoginMon's facilities 2,4,10,11"
else no "M9 query shape" "res=$(res "$r") args=$args"; fi

echo "--- C. under the CLI's IFS (cmd_health.sh: IFS=\$'\\n\\t'; v1.239.0 RC R5: row never appeared) ---"
grep -qxF "IFS=\$'\\n\\t'" "$ROOT/cli/lib/nftban/cli/cmd_health.sh" \
    && ok "C0 cmd_health.sh still sets IFS=\$'\\n\\t' (this section mirrors it)" || no "C0 cmd_health.sh IFS changed: update this section"
reset; export FAKE_UNITS="$PF"$'\n'"$DV" FAKE_MAIL="postfix.service"
r=$(CLI_IFS=1 drive "$GO_ON")
if [[ "$(res "$r")" == "1" && "$r" == *"cannot see dovecot"* && "$r" != *"cannot see postfix"* ]]; then
    ok "C1 CLI IFS: the blind service (dovecot) is still found and named"
else no "C1 CLI IFS: row missing or wrong" "$r"; fi
[[ "$r" == *"dovecot (dovecot.service) is active"* && "$(wc -l <<<"$r")" -eq 1 ]] \
    && ok "C2 CLI IFS: message on one line, units joined with spaces" || no "C2 CLI IFS: message split" "$r"
reset; export FAKE_UNITS="$PF"$'\n'"$DV" FAKE_MAIL="postfix.service dovecot.service"
r=$(CLI_IFS=1 drive "$GO_ON")
[[ "$(res "$r")" == "0" ]] && ok "C3 CLI IFS: both visible -> OK row present" || no "C3 CLI IFS: OK row missing" "$r"

# L: the REAL command (owner 2026-12-03). cli/sbin/nftban with its own set -Eeuo pipefail and
# IFS; `health diagnostics` is the command that runs and renders the shell SYSTEM CHECKS (plain
# `nftban health` is the Go-validator truth path). Fake systemctl/journalctl first on PATH
# (nftband "active"), a temp NFTBAN_CONFIG_DIR with LoginMon enabled; nothing else is faked.
echo "--- L. real command: nftban health diagnostics ---"
LCFG="$WORK/lcfg"; mkdir -p "$LCFG"; printf 'NFTBAN_LOGIN_MONITOR_ENABLED="true"\n' > "$LCFG/nftban.conf"
real_health(){ env PATH="$BIN:$PATH" NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$LCFG" \
    FAKE_LOG="$WORK/l.args" timeout 300 bash "$ROOT/cli/sbin/nftban" health diagnostics 2>&1; }
reset; export FAKE_UNITS="$PF"$'\n'"$DV" FAKE_MAIL="postfix.service"
out="$(real_health)"; row="$(grep -m1 'Login Mail Journal' <<<"$out")"
[[ "$row" == *WARNING* ]] && ok "L1 nftban health diagnostics: 'Login Mail Journal' row = WARNING (dovecot blind)" \
    || no "L1 real command, WARNING case" "row='${row:-<absent>}'"
reset; export FAKE_UNITS="$PF"$'\n'"$DV" FAKE_MAIL="postfix.service dovecot.service"
out="$(real_health)"; row="$(grep -m1 'Login Mail Journal' <<<"$out")"
[[ "$row" == *OK* && "$row" != *WARNING* ]] && ok "L2 nftban health diagnostics: 'Login Mail Journal' row = OK (both visible)" \
    || no "L2 real command, OK case" "row='${row:-<absent>}'"
reset

echo "--- R. rendering and counting ---"
if awk '/for check in binaries/,/esac/' "$HR" | grep -F 'loginmon_mail_journal' >/dev/null; then
    ok "R1 the SYSTEM CHECKS loop renders loginmon_mail_journal"
else no "R1 row not rendered in SYSTEM CHECKS"; fi
if grep -F 'status -eq 6 ]] && status_name="unknown"' "$HR" >/dev/null; then
    ok "R2 JSON maps 6 to \"unknown\" (was \"ok\")"
else no "R2 JSON would report UNKNOWN as ok"; fi
cnt=$( { fn "$HC" _nftban_health_derive_counts
         echo 'declare -A NFTBAN_HEALTH_RESULTS=([a]=6 [b]=1)'; echo '_nftban_health_derive_counts'
         echo 'echo "$NFTBAN_HEALTH_WARNING_COUNT/$NFTBAN_HEALTH_ERROR_COUNT"'; } | bash 2>/dev/null)
[[ "$cnt" == "1/0" ]] && ok "R3 UNKNOWN (6) is neither a warning nor an error; WARNING (1) counts" || no "R3 counting" "$cnt"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
