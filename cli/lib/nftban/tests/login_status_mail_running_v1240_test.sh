#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban login status`: per mail service, running state + what nftband reads (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_status_mail_running_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="v1.240 mail coverage (owner GO 2026-12-05, clarification (a); design V1240_MAIL_COVERAGE_DESIGN rows 1-3, 7, 8, 10; BUG-LOGINMON-SERVICE-DETECTED-MEANS-INSTALLED-NOT-RUNNING, UX-LOGINMON-MAIL-SOURCE-ACCOUNTING-NOT-UNIFORM, FEAT-LOGINMON-SENDMAIL-SMTP-AUTH-NOT-MONITORED). Runs the REAL CLI entry (cli/sbin/nftban login status) with a fake socat answering the modules IPC with LoginMon extra.mail_sources as nftband emits it (internal/loginmon mailsources.go). Asserts: running + journal -> 'Dovecot is running.' + 'reads its login failures from the system journal.'; running + dedicated file -> the file named; stopped -> 'installed but not running' and nothing else, no problem line; unknown -> 'running state unknown (systemctl did not answer)'; NOT_READ shared_file / stderr / syslog_facility -> a Problem line naming the destination plus the PAM-only note for Dovecot; Sendmail NOT_MONITORED -> the v1.241 line, absent otherwise; no Problem line for a normal source; Dovecot settings unreadable (config_unreadable:<kind>) -> how doveconf failed, PAM-only counting and, until a summary is received, that its receipt is unknown (v1.240 mail3); with summary_received -> counted once from Dovecot's summary, no PAM-only claim. Hermetic: no root, no daemon, no mail server."
# meta:input="cli/sbin/nftban,cli/lib/nftban/cli/cmd_login.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,python3"
# meta:ta.id="login_status_mail_running_v1240_test"
# meta:ta.owner="loginmon"
# meta:ta.module="login-status-mail-sources"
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
PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s%s\n' "$1" "${2:+ — $2}"; FAIL=$((FAIL+1)); }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CLI="$ROOT/cli/sbin/nftban"
for t in jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "  FATAL: $t needed"; exit 2; }; done
[[ -f "$CLI" ]] || { echo "  FATAL: $CLI missing"; exit 2; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d" "$W/bin" "$W/log" "$W/run" "$W/cache" "$W/data"
printf 'NFTBAN_LOGIN_ALERT_ENABLED=true\n' > "$W/etc/conf.d/login_alert.conf"
: > "$W/etc/nftban.conf"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$W/run/nftband.sock"

cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active) for a in "$@"; do [[ "$a" == nftband* ]] && exit 0; done; exit 3 ;;
  show) u="${2%.service}"; for x in ${FAKE_UNITS:-}; do [[ "$x" == "$u" ]] && { echo "LoadState=loaded"; exit 0; }; done; echo "LoadState=not-found"; exit 0 ;;
  list-units) exit 0 ;;
esac
exit 0
EOF
cat > "$W/bin/socat" <<'EOF'
#!/bin/bash
cat >/dev/null
[[ -n "${FAKE_IPC:-}" ]] || exit 1
printf '%s\n' "$FAKE_IPC"
EOF
chmod 0755 "$W/bin"/*

status() {  # $1 = loginmon extra JSON
  local ipc
  ipc=$(jq -cn --argjson e "$1" '{ok:true,data:[{name:"loginmon",enabled:true,running:true,extra:$e}]}')
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_UNITS="dovecot postfix exim" FAKE_IPC="$ipc" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" login status 2>&1
}
block() { sed -n '/^Mail Services/,/^LoginMon input sources/p' <<<"$1"; }
has() { grep -qF -- "$1" <<<"$2"; }

# R1 journal / R2 dedicated file / R7 stopped / R8 unknown
out=$(status '{"mode":"classic","mail_sources":{
  "dovecot":{"source":"file","file":"/var/log/dovecot.log","state":"ACTIVE","running":"running"},
  "postfix":{"source":"journal","state":"ACTIVE","running":"running"},
  "exim":{"source":"file","file":"/var/log/exim/mainlog","state":"ACTIVE","running":"stopped"}}}')
blk=$(block "$out")
if has "Dovecot is running." "$blk"; then ok "S0 subject executed: the mail block printed the running line"
else no "S0 mail block not reached" "$(head -c 400 <<<"$out")"; fi
has "nftband reads its login failures from /var/log/dovecot.log." "$blk" \
  && ok "R2 Dovecot dedicated file: 'Dovecot is running.' + the file named" || no "R2" "$blk"
pf=$(grep -A1 -F 'Postfix is running.' <<<"$blk")
has "nftband reads its login failures from the system journal." "$pf" \
  && ok "R1/R5 Postfix running, journal" || no "R1/R5" "$blk"
ex=$(grep -A1 -F 'Exim is installed but not running.' <<<"$blk")
if [[ -n "$ex" && "$ex" != *"reads"* ]]; then ok "R7 Exim stopped: 'installed but not running', no source line"
else no "R7" "$blk"; fi
grep -qiE 'problem|⚠' <<<"$blk" && no "R11 a Problem line appeared for normal sources" "$blk" || ok "R11 no Problem line for normal sources (quiet is not a problem)"

out=$(status '{"mode":"classic","mail_sources":{"dovecot":{"source":"journal","state":"ACTIVE","running":"unknown"}}}')
blk=$(block "$out")
has "Dovecot: running state unknown (systemctl did not answer)." "$blk" \
  && has "nftband reads its login failures from the system journal." "$blk" \
  && ok "R8 running state unknown, source still stated from config" || no "R8" "$blk"

# Lead decision 2026-12-06: Dovecot settings unreadable -> the selection reason is stated.
# v1.240 mail2 (lead 2026-12-06): the reason names how doveconf failed, and status says what
# is really counted. nftband does not know Dovecot's passdb: "passdb pam" is never claimed.
PAMLINE="nftband counts a Dovecot login failure only when PAM logs it (pam_unix dovecot:auth), one per failure."
NOTCOUNTED="Failures PAM does not log are NOT counted on this host: users in passwd-file or SQL when Dovecot has no passdb pam."
# v1.240 mail3: settings unreadable and no summary received yet -> what is unknown is stated.
UNKNOWN="Unknown: whether Dovecot's own login-failure summary reaches nftband. None has been received yet."
UNTIL="Until one is received, failures PAM does not log are NOT counted (users in passwd-file or SQL when Dovecot has no passdb pam); from the first one, every failure is counted once from it."
RECEIVED="nftband has received Dovecot's own login-failure summary (provenance verified by journald), so it counts each Dovecot login failure once from it, for every password database."
for c in "config_unreadable:timeout|doveconf: timed out" "config_unreadable:denied|doveconf: permission denied" \
         "config_unreadable:exit_89|doveconf: exit code 89" "config_unreadable:not_found|doveconf: not found" \
         "config_unreadable:failed|doveconf: failed" "config_unreadable|doveconf: failed"; do
  IFS='|' read -r reason how <<<"$c"
  out=$(status "{\"mode\":\"classic\",\"mail_sources\":{\"dovecot\":{\"source\":\"journal\",\"state\":\"ACTIVE\",\"running\":\"running\",\"reason\":\"$reason\"}}}")
  blk=$(block "$out")
  if has "Problem: Dovecot settings could not be read ($how)." "$blk" && has "$PAMLINE" "$blk" && has "$UNKNOWN" "$blk" \
     && has "$UNTIL" "$blk" && ! has "(passdb pam), one per failure" "$blk" && ! has "$RECEIVED" "$blk"; then
    ok "R12 $reason: '$how' + only PAM-logged failures counted + summary receipt stated as unknown, no passdb pam claim"
  else no "R12 $reason" "$blk"; fi
done

# R13 v1.240 mail3 (owner option (b)): a Dovecot summary with journald-verified provenance was
# received (summary_received, filled by nftband Status from the detector) -> status says so
# and no longer claims that only PAM-logged failures count.
for reason in config_unreadable:timeout config_unreadable:denied; do
  out=$(status "{\"mode\":\"classic\",\"mail_sources\":{\"dovecot\":{\"source\":\"journal\",\"state\":\"ACTIVE\",\"running\":\"running\",\"reason\":\"$reason\",\"summary_received\":true}}}")
  blk=$(block "$out")
  if has "Problem: Dovecot settings could not be read (doveconf:" "$blk" && has "$RECEIVED" "$blk" \
     && ! has "$PAMLINE" "$blk" && ! has "$UNKNOWN" "$blk" && ! has "NOT counted" "$blk"; then
    ok "R13 $reason + summary_received: counted once from Dovecot's summary, no PAM-only claim"
  else no "R13 $reason summary_received" "$blk"; fi
done

# R3 shared file / R4 stderr / facility: Problem line + PAM-only note
for c in "shared_file|/var/log/maillog|Problem: Dovecot writes its login failures straight into /var/log/maillog, a shared file nftband does not read." \
         "stderr|/dev/stderr|Problem: Dovecot writes its log to /dev/stderr (log_path), which nftband does not read" \
         "syslog_facility|syslog_facility=local0|Problem: Dovecot logs to syslog with syslog_facility=local0, a facility nftband does not read"; do
  IFS='|' read -r reason file want <<<"$c"
  out=$(status "{\"mode\":\"classic\",\"mail_sources\":{\"dovecot\":{\"source\":\"\",\"file\":\"$file\",\"state\":\"NOT_READ\",\"reason\":\"$reason\",\"running\":\"running\"}}}")
  blk=$(block "$out")
  has "$want" "$blk" && has "$PAMLINE" "$blk" && has "$NOTCOUNTED" "$blk" && ! has "(passdb pam), one per failure" "$blk" \
    && ok "R3/R4 $reason: Problem line names $file + PAM-only note" || no "R3/R4 $reason" "$blk"
done

# R10 Sendmail line only when nftband reports a real Sendmail
out=$(status '{"mode":"classic","mail_sources":{"sendmail":{"source":"","state":"NOT_MONITORED","running":"running"}}}')
has "Sendmail is running. LoginMon does not monitor Sendmail SMTP AUTH (planned for v1.241)." "$(block "$out")" \
  && ok "R10 Sendmail NOT_MONITORED → the v1.241 line" || no "R10" "$(block "$out")"
out=$(status '{"mode":"classic","mail_sources":{"postfix":{"source":"journal","state":"ACTIVE","running":"running"}}}')
has "Sendmail" "$(block "$out")" && no "R10b Sendmail named without a real Sendmail" "$(block "$out")" \
  || ok "R10b no Sendmail line when nftband does not report one"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
