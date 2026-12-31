#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban login status`: a web log nftband cannot open is named (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_status_web_sources_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-09"
# meta:description="BUG-LOGINMON-HTTP401-CHALLENGE-SCORED part 3 (owner spec 2026-12-08): on Rocky 9 Enforcing nftband could not open /var/log/httpd (SELinux) and status did not say so. Runs the REAL CLI entry (cli/sbin/nftban login status) with a fake socat answering the modules IPC with LoginMon extra.web_sources as nftband emits it (internal/loginmon/webdiscovery.go). Asserts: not_read entry -> 'LoginMon does not monitor this log: <path> (nftband cannot open it: permission denied ...)' and 'not counted'; read files -> 'nftband reads <file>.' / count; no web_sources -> no web block; the ban rule names HTTP 401 with a user 8 and the no-user 401 0. Hermetic: no root, no daemon, no web server."
# meta:input="cli/sbin/nftban,cli/lib/nftban/cli/cmd_login.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,python3"
# meta:ta.id="login_status_web_sources_v1240_test"
# meta:ta.owner="loginmon"
# meta:ta.module="login-status-web-sources"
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
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_UNITS="" FAKE_IPC="$ipc" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" login status 2>&1
}
block() { sed -n '/^Web logins/,/^LoginMon input sources/p' <<<"$1"; }
has() { grep -qF -- "$1" <<<"$2"; }

# W1 SELinux case measured on Rocky 9: the directory cannot be searched, nothing read
out=$(status '{"mode":"classic","web_sources":{"not_read":[{"path":"/var/log/httpd/access_log","reason":"permission_denied"}]}}')
blk=$(block "$out")
if has "Web logins (HTTP Basic auth 401 with a user name, WordPress wp-login):" "$blk"; then ok "S0 subject executed: web block printed"
else no "S0 web block not reached" "$(head -c 400 <<<"$out")"; fi
has "LoginMon does not monitor this log: /var/log/httpd/access_log (nftband cannot open it: permission denied (SELinux or AppArmor policy, or file permissions))." "$blk" \
  && has "HTTP login failures written there are not counted." "$blk" \
  && ok "W1 unreadable web log named: LoginMon does not monitor this log + not counted" || no "W1" "$blk"
has "nftband reads" "$blk" && no "W1b a read line printed with nothing read" "$blk" || ok "W1b no 'reads' line when nothing is read"

# W2 one file read, one location not read
out=$(status '{"mode":"classic","web_sources":{"read":["/var/log/nginx/access.log"],"not_read":[{"path":"/var/log/httpd","reason":"permission_denied"}]}}')
blk=$(block "$out")
has "nftband reads /var/log/nginx/access.log." "$blk" && has "LoginMon does not monitor this log: /var/log/httpd (" "$blk" \
  && ok "W2 read file and unreadable location both stated" || no "W2" "$blk"

# W3 several files read, none denied
out=$(status '{"mode":"classic","web_sources":{"read":["/var/log/httpd/access_log","/var/log/nginx/access.log"]}}')
blk=$(block "$out")
has "nftband reads 2 web access logs (e.g. /var/log/httpd/access_log)." "$blk" && ! has "does not monitor" "$blk" \
  && ok "W3 two logs read, no problem line" || no "W3" "$blk"

# W4 no web_sources (no web server): no web block
out=$(status '{"mode":"classic"}')
has "Web logins (" "$out" && no "W4 web block printed without web_sources" "$(block "$out")" || ok "W4 no web block without web_sources"

# W6 v1.243: logs over the limit are counted in the text; none over the limit = no line
out=$(status '{"mode":"classic","web_sources":{"read":["/a.log","/b.log"],"over_limit":26,"limit":2}}')
blk=$(block "$out")
has "2 of 28 web access logs are watched (limit 2). 26 are not watched." "$blk" && ok "W6 the logs over the limit are stated" || no "W6" "$blk"
out=$(status '{"mode":"classic","web_sources":{"read":["/a.log","/b.log"],"limit":64}}')
has "are not watched" "$out" && no "W6b a limit line without logs over the limit" "$out" || ok "W6b no limit line when all are watched"

# W7 v1.243: activity per source
out=$(status '{"mode":"classic","source_activity":{"web_access":{"lines":12,"events":0,"rejected":0,"last_line":1798620000},"roundcube_errors":{"lines":3,"events":1,"rejected":2,"last_line":1798620000,"last_event":1798620000}}}')
has "web_access: 12 lines, 0 login events, no login event yet" "$out" && has "roundcube_errors: 3 lines, 1 login events, last login event 2026-" "$out" \
  && has "2 login lines without a usable address" "$out" && ok "W7 activity per source stated" || no "W7" "$(grep -A4 'Read since' <<<"$out")"
out=$(status '{"mode":"classic"}')
has "Read since nftband started" "$out" && no "W7b activity printed without data" "" || ok "W7b no activity block without data"

# W8 v1.243: coverage of the login services
out=$(status '{"mode":"classic","coverage":{"overall":"PARTIAL","monitored":1,"relevant":3,"services":[{"name":"SSH","result":"MONITORED","installed":"yes","alert_only":"no"},{"name":"Web","result":"PARTIAL","installed":"yes","alert_only":"no","reason":"64 of 90 logs read"},{"name":"phpMyAdmin","result":"NOT_SUPPORTED","installed":"yes","alert_only":"no"},{"name":"Exim","result":"NOT_INSTALLED","installed":"no","alert_only":"no"}]}}')
has "Login services on this server: PARTIAL (1 of 3 fully watched)" "$out" && has "  SSH: watched" "$out" && has "  Web: watched in part (64 of 90 logs read)" "$out" \
  && has "  phpMyAdmin: NOT watched: NFTBan has no detector for it" "$out" && ! has "  Exim:" "$out" && ok "W8 coverage stated per service" || no "W8" "$(grep -A6 'Login services on' <<<"$out")"

# W9 v1.243: Roundcube block: every state, and the text says what the JSON says
rc() { status "{\"mode\":\"classic\",\"roundcube\":$1}" | sed -n '/^Roundcube webmail/,/^$/p'; }
base='"installed":true,"enforcement":"alert_only","last_checked":1798646400,"since":1798640000'
out=$(rc "{$base,\"install_path\":\"/usr/share/psa-roundcube\",\"panel\":\"plesk\",\"state\":\"active\",\"sources\":[{\"path\":\"/var/log/plesk-roundcube/errors\",\"kind\":\"errors\",\"readable\":true,\"empty\":false}],\"failures\":101,\"accounts\":4,\"last_failure\":1798646000}")
has "Installation:      found (/usr/share/psa-roundcube)" "$out" && has "Hosting panel:     Plesk" "$out" && has "Monitoring:        ACTIVE" "$out" \
  && has "Log:               /var/log/plesk-roundcube/errors" "$out" && has "Failed logins:     101, distinct accounts 4 (since 20" "$out" && has "Last failure:      20" "$out" \
  && has "Automatic bans:    OFF (alert only" "$out" && has "Action needed:     none" "$out" && ok "W9a active: all questions answered" || no "W9a" "$out"
out=$(rc "{$base,\"panel\":\"plesk\",\"state\":\"source_empty\",\"failures\":6,\"accounts\":1,\"sources\":[{\"path\":\"/etc/passwd\",\"readable\":true,\"empty\":true}]}")
has "Monitoring:        ACTIVE" "$out" && ! has "empty" "$out" && ! has "No failed webmail login" "$out" && has "Failed logins:     6" "$out" \
  && ok "W9f 'empty' of an earlier look never stands beside counted failures" || no "W9f" "$out"
out=$(rc "{$base,\"panel\":\"plesk\",\"state\":\"source_empty\",\"sources\":[{\"path\":\"/var/log/plesk-roundcube/errors\",\"readable\":true,\"empty\":true}]}")
has "ACTIVE, the log is empty" "$out" && has "errors (empty)" "$out" && has "This is not a fault." "$out" && has "Action needed:     none" "$out" && ok "W9b empty log: no fault, no action" || no "W9b" "$out"
for s in source_missing source_unreadable unsupported_format new_word; do
  out=$(rc "{$base,\"panel\":\"none\",\"state\":\"$s\",\"action\":\"do this\"}")
  has "Monitoring:        ACTIVE" "$out" && no "W9c $s must not read as active" "$out" || { has "Action needed:     do this" "$out" && ok "W9c $s: not active, with the action" || no "W9c $s" "$out"; }
done
out=$(rc '{"installed":false,"state":"not_installed"}')
has "not found on this server" "$out" && ! has "Monitoring:" "$out" && ok "W9d not installed: one line" || no "W9d" "$out"
out=$(status '{"mode":"classic"}')
has "Roundcube webmail" "$out" && no "W9e block without data" "" || ok "W9e older nftband: no block"

# W10 v1.243: quiet, broken, moved and changed format are four different texts; only a fault has a
# sign. One status call with one row per case (each call runs the whole command).
rows=""
row() { printf -v r '{"source":"vsftpd_file","service":"vsftpd","path":"/%s.log","last_line":1798620000,"since":1798620000,"state":"%s","reason":"%s"%s}' "$1" "$2" "$3" "${4:-}"; rows+="${rows:+,}$r"; }
row quiet QUIET ""; row broken BROKEN no_lines_delivered; row moved MOVED old_file_still_written ',"other":"/moved.log.1"'
row form FORMAT_CHANGED unknown_form ',"unknown":4'
for r in file_gone no_growth address_not_found settings_name_other no_line_yet not_checked_yet new_word; do row "u_$r" UNVERIFIED "$r" ',"other":"/n","unknown":12'; done
row u_state NEW_STATE x
row followed MOVED settings_name_other ',"other":"journal","other_read":true'; row lost MOVED settings_name_other ',"other":"/n"'
w='"source":"web_access","service":"http-auth","last_line":1798620000'
rows+=",{$w,\"path\":\"/a.log\",\"state\":\"QUIET\"},{$w,\"path\":\"/b.log\",\"state\":\"QUIET\"},{$w,\"path\":\"/c|\\n\\tx.log\",\"state\":\"BROKEN\",\"reason\":\"unreadable\"}"
rows+=',{"source":"journal","service":"","state":"ACTIVE","last_line":1798620000}'
all=$(status "{\"mode\":\"classic\",\"source_life\":[$rows]}" | sed -n '/Is each log source alive/,/^[^ ]/p' | grep -E '^    ')
of() { grep -F "$1.log: " <<<"$all"; }
o=$(of /quiet); has "/quiet.log: quiet. NFTBan reads it; nothing was written since 2026-" "$o" && has "This is not a fault." "$o" && ! has "⚠️" "$o" && ok "W10a quiet" || no "W10a" "$all"
o=$(of /broken); has "⚠️  /broken.log: BROKEN. The log grows, but no line reaches NFTBan since 2026-" "$o" && ok "W10b broken" || no "W10b" "$o"
o=$(of /moved); has "⚠️  /moved.log: MOVED." "$o" && has "still writes to the old file /moved.log.1." "$o" && ok "W10c moved" || no "W10c" "$o"
o=$(of /form); has "⚠️  /form.log: CHANGED FORMAT. 4 login lines have a form that NFTBan does not know" "$o" && ok "W10d changed format" || no "W10d" "$o"
o=$(grep -F "/u_" <<<"$all"); [[ $(grep -c ': not verified' <<<"$o") -eq 8 && $(wc -l <<<"$o") -eq 8 ]] && ! has "⚠️" "$o" \
  && [[ $(sed 's/^[^:]*: //' <<<"$o" | sort -u | wc -l) -eq 7 ]] && ok "W10e what is not decided says so and why, without a warning sign" || no "W10e" "$o"
o=$(of /followed); has "now name the system journal. NFTBan reads it there." "$o" && ! has "⚠️" "$o" && ok "W10f moved and followed: no warning" || no "W10f" "$o"
o=$(of /lost); has "⚠️" "$o" && has "NFTBan does not read it there" "$o" && ok "W10g moved and not followed: warning" || no "W10g" "$o"
has "2 web access logs (e.g. /a.log): quiet." "$all" && has "/c   x.log: BROKEN. NFTBan cannot open it" "$all" && has "system journal: read, last line 2026-" "$all" && [[ $(wc -l <<<"$all") -eq 17 ]] \
  && ok "W10h web logs with one answer are one line; a hostile file name stays in its line" || no "W10h" "$all"
out=$(status '{"mode":"classic"}'); has "Is each log source alive" "$out" && no "W10i block without data" "" || ok "W10i older nftband: no block"

# W11 v1.243: coverage that was there and is lost
svc='"name":"Exim","result":"NOT_MONITORED","installed":"yes","alert_only":"no","reason":"no_lines_delivered","last_confirmed":"2026-12-30"'
cov='"overall":"NONE","monitored":0,"relevant":1'
lost='"lost":{"since":1798620000,"reason":"no_lines_delivered","last_confirmed":"2026-12-30","version_before":"1.242.1","version":"1.243.0"}'
out=$(status "{\"mode\":\"classic\",\"coverage\":{$cov,\"lost\":1,\"baseline\":\"ok\",\"services\":[{$svc,$lost}]}}")
has "Exim: NOT watched (the log grows, but no line reaches NFTBan)" "$out" && has "COVERAGE LOST: watched until 2026-12-30, not as before since 2026-" "$out" && has "Reason: the log grows" "$out" \
  && has "NFTBan was updated in between: 1.242.1 to 1.243.0." "$out" && ok "W11a a loss has its day, reason and update" || no "W11a" "$(grep -A4 'Login services on' <<<"$out")"
out=$(status "{\"mode\":\"classic\",\"coverage\":{$cov,\"baseline\":\"damaged\",\"services\":[{$svc}]}}")
has "COVERAGE LOST" "$out" && no "W11b a loss without evidence" "" || { has "was damaged and starts again" "$out" && ok "W11b damaged record: said, and no loss" || no "W11b" "$out"; }

# W5 the ban rule states the 401 points
has "HTTP 401 naming the user tried 8 (a 401 with no user, the" "$out" && has "browser's first request, adds 0)" "$out" \
  && ok "W5 ban rule: HTTP 401 with a user 8, without a user 0" || no "W5" "$(grep -A2 -m1 'Each failure adds' <<<"$out")"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
