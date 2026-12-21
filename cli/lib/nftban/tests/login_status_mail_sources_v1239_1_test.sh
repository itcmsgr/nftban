#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban login status` states what LoginMon reads for each mail service (v1.239.1 D3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_status_mail_sources_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 D3 (owner 2026-12-02 decision 3: since v1.239 postfix/dovecot are read from the systemd journal only; when the source is not read the existing status must say so plainly, a journald NOT_USED line does not help; a quiet log alone must not warn). Runs the REAL CLI entry (cli/sbin/nftban login status, its own set -Eeuo pipefail) with fake systemctl (units loaded, nftband active), a socket file and a fake socat answering the modules IPC with a LoginMon extra.mail_sources payload as nftband emits it (internal/loginmon Status). Asserts per detected service: journal + NOT_USED names the shared file that is NOT read and the coverage limit; own file ACTIVE names the file; MISSING says nothing is read; daemon not answering says unknown; no warning line. Hermetic: no root, no daemon, no mail server. The real host check (Plesk/EL with dovecot+postfix) is an RC row."
# meta:input="cli/sbin/nftban,cli/lib/nftban/cli/cmd_login.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,python3"
# meta:ta.id="login_status_mail_sources_v1239_1_test"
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

# fake systemctl: units in $FAKE_UNITS are "loaded"; nftband active; everything else unknown.
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active) for a in "$@"; do [[ "$a" == nftband* ]] && exit 0; done; exit 3 ;;
  show) u="${2%.service}"; for x in ${FAKE_UNITS:-}; do [[ "$x" == "$u" ]] && { echo "LoadState=loaded"; exit 0; }; done; echo "LoadState=not-found"; exit 0 ;;
  list-units) exit 0 ;;
esac
exit 0
EOF
# fake socat: answers the modules IPC with $FAKE_IPC (empty = daemon gives no answer)
cat > "$W/bin/socat" <<'EOF'
#!/bin/bash
cat >/dev/null
[[ -n "${FAKE_IPC:-}" ]] || exit 1
printf '%s\n' "$FAKE_IPC"
EOF
chmod 0755 "$W/bin"/*

status() {  # $1 = loginmon extra JSON ("" = no answer)
  local ipc=""
  [[ -n "$1" ]] && ipc=$(jq -cn --argjson e "$1" '{ok:true,data:[{name:"loginmon",enabled:true,running:true,extra:$e}]}')
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_UNITS="dovecot postfix exim" FAKE_IPC="$ipc" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" login status 2>&1
}

EXTRA='{"mode":"classic","mail_sources":{
  "dovecot":{"source":"journal","file":"/var/log/maillog","state":"NOT_USED"},
  "postfix":{"source":"file","file":"/var/log/postfix.log","state":"ACTIVE"},
  "exim":{"source":"","state":"MISSING"}}}'
out=$(status "$EXTRA")
blk=$(sed -n '/^Mail Services/,/^LoginMon input sources/p' <<<"$out")
# v1.240: the payload carries no running field here → "running state unknown" per service.
if [[ "$blk" == *"Dovecot: running state unknown (systemctl did not answer)."* ]]; then ok "S0 subject executed: login status listed the reported mail services"
else no "S0 login status did not reach the mail block" "$(head -c 400 <<<"$out")"; fi
grep -qF 'nftband reads its login failures from the system journal (/var/log/maillog is a shared log file and is not read).' <<<"$blk" \
  && ok "S1 dovecot: journal, names the shared file that is not read" || no "S1 dovecot line" "$blk"
grep -qF 'nftband reads its login failures from /var/log/postfix.log.' <<<"$blk" && ok "S2 postfix: own log file named" || no "S2 postfix line" "$blk"
grep -qF 'nftband reads nothing: no exim log file was found.' <<<"$blk" && ok "S3 exim MISSING: nothing read, said plainly" || no "S3 exim line" "$blk"
grep -qiE 'warn|⚠' <<<"$blk" && no "S4 a warning appeared in the mail block" "$blk" || ok "S4 no warning in the mail block (facts only)"

out=$(status "")
blk=$(sed -n '/^Mail Services/,/^LoginMon input sources/p' <<<"$out")
[[ $(grep -c 'LoginMon source: unknown (nftband did not answer)' <<<"$blk") -eq 3 ]] \
  && ok "S5 daemon gives no answer → 'unknown' for each service, never a guess" || no "S5 no-answer case" "$blk"

out=$(status '{"mode":"classic","mail_sources":{"dovecot":{"source":"journal","state":"ACTIVE"}}}')
blk=$(sed -n '/^Mail Services/,/^LoginMon input sources/p' <<<"$out")
dov=$(grep -A1 -F 'Dovecot: running state unknown' <<<"$blk")   # captured first: no grep -q downstream of a pipe (EPIPE gate)
grep -qF 'nftband has not reported postfix yet (it re-checks mail services every minute).' <<<"$blk" \
  && grep -qF 'nftband reads its login failures from the system journal.' <<<"$dov" \
  && ok "S6 journal ACTIVE without a file; a service nftband does not report yet is said so (v1.240)" || no "S6" "$blk"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
