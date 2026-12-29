#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: PRO health report (profile 2, sender, answers, consent)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_health_report_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="v1.242 PRO step 1. Runs the REAL nftban pro health show|run|submit, pro status, pro enroll and pro disable with the real curl against a fake receiver on 127.0.0.1. C: consent missing, off, untrusted, withdrawn before and during a repeat, no token: no request. B: exactly 22 fields, no hostname, null stays null, 0 stays the string 0, sent bytes = show --json. A: every answer class of contract section 7 (delivered only for 200 with stored or duplicate true; repeats with the same bytes only for 429, 5xx and no answer; Retry-After). N: timeout, no server, wrong certificate, unknown name, plain http refused. T: token not in a command line or in output. P: two sends at the same time give one request. V: no usable firewall state gives no request. E: enroll starts the timer, disable stops it. The sleep between repeats is replaced by a recorder. False ids, loopback only, no firewall change, no real systemd."
# meta:input="cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/exporters/nftban_export_profile_pro.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,curl,python3,flock"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,curl,python3,flock"
# meta:inventory.env_vars="NFTBAN_PRO_HEALTH_URL,NFTBAN_PRO_CONSENT_FILE,NFTBAN_PRO_DATA_DIR,NFTBAN_PRO_TOKEN_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="loopback only"
# meta:inventory.privileges="none (the consent-file, enroll and disable arms run only as root)"
# meta:ta.id="pro_health_report_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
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
SUBJ="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0; SKIP=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1${2:+ -- $2}"; FAIL=$((FAIL + 1)); }
sk() { echo "  [SKIP] $1"; SKIP=$((SKIP + 1)); }
for b in jq curl python3 flock; do command -v "$b" >/dev/null || { echo "NOT_EXECUTED: $b missing"; exit 2; }; done
ROOT=false; [[ $EUID -eq 0 ]] && ROOT=true
TOKEN="F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000"
SID="00000000-0000-4000-8000-000000000001"

W="$(mktemp -d)"; SRV=""; SRVT=""
cleanup() { [[ -n "$SRV" ]] && kill "$SRV" 2>/dev/null; [[ -n "$SRVT" ]] && kill "$SRVT" 2>/dev/null; rm -rf "${W:?}"; }
trap cleanup EXIT
chmod 755 "$W"
mkdir -p "$W/bin" "$W/libdir/bin" "$W/req" "$W/run"
for d in lib core cli exporters; do ln -s "$SUBJ/$d" "$W/libdir/$d"; done
echo "1.242.0-test" > "$W/libdir/VERSION"
printf '#!/bin/bash\ncat "%s/doc.json"\n' "$W" > "$W/libdir/bin/nftban-validate"
cat > "$W/doc.good" <<'EOF'
{"schema_version":"1.84.0","timestamp":"2026-12-24T18:35:35Z","status":"protected","hostname":"secret-host.example",
 "consistency":{"kernel_vs_validator":"ok"},"service_state":{"nftband":"RUNNING"},
 "modules":{"ddos":{"config":"disabled"},"portscan":{"config":"disabled","structural":""},
  "loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},
  "botguard":{"config":"enabled"},
  "blacklist":{"manual":{"state":"idle","entries":0},"feeds":{"state":"disabled"},"geoban":{"state":"idle"}}}}
EOF
# The pause between repeats is recorded, not waited. An optional hook runs during the pause.
printf '#!/bin/bash\necho "$1" >> "%s/sleeps"\n[[ -x "%s/hook" ]] && "%s/hook"\nexit 0\n' "$W" "$W" "$W" > "$W/bin/sleep"
cat > "$W/bin/systemctl" <<EOF
#!/bin/bash
echo "\$*" >> "$W/systemctl.log"
case "\$1" in
  enable) [[ "\$2" == --now ]] && touch "$W/act.\$3" ;;
  stop|disable) shift; for u in "\$@"; do rm -f "$W/act.\$u"; done ;;
  is-active) shift; [[ "\$1" == --quiet ]] && shift; [[ -e "$W/act.\$1" ]] || exit 3 ;;
esac
exit 0
EOF
chmod 755 "$W/bin/"* "$W/libdir/bin/nftban-validate"

cat > "$W/server.py" <<'EOF'
import http.server, os, ssl, sys, time
W, name, cert = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, body, hdr=()):
        self.send_response(code)
        for k, v in hdr: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        try: self.wfile.write(body)
        except OSError: pass
    def do_GET(self):
        self.out(200, b'{"status":"active","plan":"test","expires_at":"2099-01-01"}')
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        n = len([f for f in os.listdir(W + "/req") if f.endswith(".body")]) + 1
        open(f"{W}/req/{n}.hdr", "w").write(f"PATH {self.path}\n" + "".join(f"{k}: {v}\n" for k, v in self.headers.items()))
        open(f"{W}/req/{n}.body", "wb").write(body)
        code, delay, retry, text = open(W + "/mode").read().rstrip("\n").split("|", 3)
        time.sleep(float(delay))
        self.out(int(code), text.encode(), [("Retry-After", retry)] if retry else [])
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
s.daemon_threads = True
if cert != "-":
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(cert); s.socket = c.wrap_socket(s.socket, server_side=True)
open(f"{W}/{name}.tmp", "w").write(str(s.server_port)); os.rename(f"{W}/{name}.tmp", f"{W}/{name}")
s.serve_forever()
EOF
# start <port file> <cert|->: sets the global PID
start() {
    python3 "$W/server.py" "$W" "$1" "$2" >/dev/null 2>&1 & PID=$!
    local i; for i in $(seq 100); do [[ -s "$W/$1" ]] && return 0; sleep 0.1; done
    echo "NOT_EXECUTED: the fake receiver did not start"; exit 2
}
start port -; SRV=$PID
BASE="http://127.0.0.1:$(cat "$W/port")"

# reset: a fresh sandbox with token, id, consent=on and the good validator document
reset() {
    rm -rf "${W:?}/etc" "$W/pro" "$W/req" "$W/hook" "$W/sleeps" "$W"/act.* "$W/systemctl.log"
    mkdir -p "$W/etc" "$W/pro/license" "$W/req"; chmod 755 "$W/etc" "$W/pro" "$W/pro/license"
    $ROOT && chown nobody "$W/pro/license"
    printf '%s\n' "$TOKEN" > "$W/etc/pro.token"; chmod 640 "$W/etc/pro.token"
    printf '%s\n' "$SID" > "$W/etc/server_id"
    printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 644 "$W/etc/pro.consent"
    cp "$W/doc.good" "$W/doc.json"
    mode 200 0 "" '{"schema_version":1,"stored":true,"duplicate":false}'
}
mode() { printf '%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" > "$W/mode"; }
# pro <args>: the real command. A non-root caller cannot own a trusted consent record, so there the
# two root checks answer from the sandbox (file content); everything else is the real code.
pro() {
    env -i PATH="$W/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$W" LC_ALL="${TLOC:-C}" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_LIB_DIR="$W/libdir" NFTBAN_NO_BANNER=1 NFTBAN_RUN_DIR="$W/run" NFTBAN_WRITERS_DIR="$W/run" \
        NFTBAN_PRO_DATA_DIR="$W/pro" NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token" NFTBAN_PRO_SERVER_ID_FILE="$W/etc/server_id" \
        NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent" NFTBAN_PRO_VMAGENT_CONFIG="$W/none.yml" NFTBAN_PRO_TIMEOUT="${TMO:-5}" \
        NFTBAN_PRO_STATUS_URL="$BASE/api/v1/enroll/status" NFTBAN_PRO_HEALTH_URL="${URL:-$BASE/api/v1/health}" ISROOT="$ROOT" \
        bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" || exit 99
            if [[ $ISROOT == false ]]; then
                _nftban_pro_health_snapshot() { cat "${NFTBAN_LIB_DIR%/*}/doc.json"; }
                nftban_pro_consent_state() { [[ -f "$NFTBAN_PRO_CONSENT_FILE" && ! -L "$NFTBAN_PRO_CONSENT_FILE" ]] || { echo missing; return 0; }
                    sed -n "s/^consent=//p" "$NFTBAN_PRO_CONSENT_FILE"; }
            fi
            nftban_cmd_pro "$@"' _ "$@" 2>&1
}
reqs() { find "$W/req" -name '*.body' | wc -l; }
rec() { jq -r ".$1" "$W/pro/license/health_last.json" 2>/dev/null; }
quiet_case() { # quiet_case <label> <text that must be printed>
    local out rc=0; out=$(pro health run) || rc=$?
    local o2 r2=0; o2=$(pro health submit) || r2=$?
    if [[ $(reqs) -eq 0 && $rc -eq 0 && $r2 -ne 0 && "$out" == *"$2"* && "$o2" == *"$2"* ]]; then
        ok "$1: no request; run rc 0, submit rc $r2, reason printed"
    else no "$1" "requests=$(reqs) run=$rc submit=$r2 out=$out"; fi
}

echo "=== C. consent and token ==="
reset; rm "$W/etc/pro.consent"; quiet_case "C1 consent missing" "consent not recorded"
reset; echo consent=off > "$W/etc/pro.consent"; quiet_case "C2 consent off" "PRO disabled by the operator"
reset; echo '{"reason": "user_disabled"}' > "$W/pro/status.json"; quiet_case "C3 old opt-out mark wins over consent=on" "PRO disabled by the operator"
reset; rm "$W/etc/pro.token"; quiet_case "C4 no token" "no readable token"
reset; : > "$W/etc/pro.token"; quiet_case "C5 empty token" "empty or not valid"
if $ROOT; then
    reset; mv "$W/etc/pro.consent" "$W/etc/real"; ln -s real "$W/etc/pro.consent"; quiet_case "C6 consent is a symlink" "not trusted"
    reset; chmod 666 "$W/etc/pro.consent"; quiet_case "C7 consent is world-writable" "not trusted"
    reset; chown nobody "$W/etc/pro.consent"; quiet_case "C8 consent is owned by another account" "not trusted"
else sk "C6-C8 need root"; fi
reset; mode 503 0 "" '{"error":"temporarily_unavailable"}'
printf '#!/bin/bash\necho consent=off > "%s/etc/pro.consent"\n' "$W" > "$W/hook"; chmod 755 "$W/hook"
out=$(pro health run)
[[ $(reqs) -eq 1 && "$out" == *"PRO disabled by the operator"* ]] && ok "C9 consent withdrawn during the pause: the repeat is not sent" || no "C9" "requests=$(reqs) $out"

echo "=== B. body and headers ==="
reset; show=$(pro health show --json); [[ $(reqs) -eq 0 ]] && ok "B1 show sends nothing" || no "B1 show sent a request"
out=$(pro health submit); rc=$?; b="$W/req/1.body"; h="$W/req/1.hdr"
[[ $rc -eq 0 && "$out" == "OK: PRO health report of 2026-12-24T18:35:35Z: accepted by the portal" ]] && ok "B2 accepted: $out" || no "B2" "rc=$rc $out"
[[ "$(cat "$b" 2>/dev/null)" == "$show" && -n "$show" ]] && ok "B3 sent bytes = show --json" || no "B3" "$show"
[[ "$(jq length "$b")" == 22 ]] && ! grep -qi 'hostname\|secret-host' "$b" && ok "B4 22 fields, no hostname" || no "B4" "$(cat "$b")"
jq -e '.module_ddos_effective == null and has("module_ddos_effective") and .module_portscan_structural == null and .blacklist_manual_entries == "0"' "$b" >/dev/null \
    && ok "B5 not established = null (also for an empty text); a real zero = the string 0" || no "B5" "$(cat "$b")"
jq -e 'all(.[]; . == null or type == "string")' "$b" >/dev/null && ok "B6 every value is a string or null" || no "B6"
miss=""; for l in "PATH /api/v1/health" "Authorization: Bearer $TOKEN" "Content-Type: application/json" "X-NFTBan-Server-Id: $SID" \
    "X-NFTBan-Profile-Version: 2" "X-NFTBan-Sender: nftban-pro-sender/1.242.0-test"; do grep -qxF -- "$l" "$h" || miss+="[$l]"; done
[[ -z "$miss" ]] && ! grep -qi '^content-encoding' "$h" && ok "B7 path and headers of the contract, body not compressed" || no "B7" "$miss"
out=$(pro health show); [[ "$out" == *"nothing was sent"* && "$out" == *"$show"* && "$out" != *"$TOKEN"* ]] && ok "B8 show prints the body and hides the token" || no "B8" "$out"
if $ROOT; then st=$(stat -c '%U %a' "$W/pro/license/health_last.json"); [[ "$st" == "nobody 640" ]] && ok "B9 root does not own the result file ($st)" || no "B9" "$st"; fi
LOCS=" $(locale -a 2>/dev/null | tr 'A-Z\n' 'a-z ' | tr -d '-') "
for TLOC in en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do
    tl="${TLOC,,}"; [[ "$LOCS" == *" ${tl//-/} "* ]] || { sk "B10 $TLOC is not installed here"; continue; }
    reset; out=$(pro health submit); [[ "$out" == OK:* && "$(cat "$W/req/1.body")" == "$show" ]] && ok "B10 same bytes and result in $TLOC" || no "B10 $TLOC" "$out"
done; TLOC=C

echo "=== A. answers (contract section 7) ==="
# answer <label> <code> <retry-after> <body> <requests expected from run> <result> <rc>
answer() {
    reset; mode "$2" 0 "$3" "$4"; local out rc=0 n same=yes i
    out=$(pro health run) || rc=$?; n=$(reqs)
    for ((i = 2; i <= n; i++)); do cmp -s "$W/req/1.body" "$W/req/$i.body" || same=no; done
    local okword=true; [[ "$7" != 0 && "$out" == *OK:* ]] && okword=false
    if [[ $n -eq $5 && "$(rec result)" == "$6" && $rc -eq $7 && $same == yes && $okword == true && "$out" != *"$TOKEN"* ]]; then
        ok "$1: HTTP $2, $n request(s), result $6, rc $rc"
    else no "$1" "HTTP $2 requests=$n result=$(rec result) rc=$rc same=$same out=$out"; fi
}
answer "stored"                200 "" '{"stored":true,"duplicate":false}' 1 accepted 0
answer "stored, history only"  200 "" '{"stored":true,"current":false}' 1 accepted 0
answer "duplicate"             200 "" '{"stored":false,"duplicate":true}' 1 duplicate 0
answer "200 stored:false"      200 "" '{"stored":false,"duplicate":false}' 1 unconfirmed 1
answer "200 stored as text"    200 "" '{"stored":"true"}' 1 unconfirmed 1
answer "200 HTML"              200 "" '<html>ok</html>' 1 unconfirmed 1
answer "200 empty"             200 "" '' 1 unconfirmed 1
answer "204"                   204 "" '' 1 refused 1
answer "redirect"              302 "" '' 1 refused 1
answer "invalid_json"          400 "" '{"error":"invalid_json"}' 1 refused 1
answer "invalid_token"         401 "" '{"error":"invalid_token"}' 1 refused 1
answer "server_id_mismatch"    403 "" '{"error":"server_id_mismatch"}' 1 refused 1
answer "server_inactive"       403 "" '{"error":"server_inactive"}' 1 refused 1
answer "not found"             404 "" '<html>no</html>' 1 refused 1
answer "observation_conflict"  409 "" '{"error":"observation_conflict"}' 1 refused 1
answer "too_large"             413 "" '{"error":"too_large","max_bytes":16384}' 1 refused 1
answer "unsupported_media"     415 "" '{"error":"unsupported_media_type"}' 1 refused 1
answer "unknown version"       422 "" '{"error":"unsupported_profile_version","supported":["2"]}' 1 refused 1
answer "clock"                 422 "" '{"error":"observed_at_out_of_window"}' 1 refused 1
answer "500"                   500 "" '<html>x</html>' 3 retry 1
answer "502 HTML"              502 "" '<html>x</html>' 3 retry 1
read -r s1 s2 < <(paste -sd' ' "$W/sleeps"); (( s1 >= 30 && s1 <= 45 && s2 >= 60 && s2 <= 90 )) && ok "A backoff with jitter: $s1 s, $s2 s" || no "A backoff" "$s1 $s2"
answer "503 Retry-After 60"    503 60 '{"error":"temporarily_unavailable"}' 3 retry 1
read -r s1 s2 < <(paste -sd' ' "$W/sleeps"); (( s1 == 60 && s2 >= 60 )) && ok "A Retry-After 60 respected: $s1 s, $s2 s" || no "A Retry-After" "$s1 $s2"
answer "429 Retry-After 600"   429 600 '{"error":"rate_limited"}' 1 retry 1
out=$(pro health run); rc=$?; [[ $(reqs) -eq 1 && $rc -eq 0 && "$out" == *"asked to wait until"* ]] && ok "A the next run respects the long Retry-After" || no "A hold" "requests=$(reqs) $out"
answer "429 Retry-After 99999" 429 99999 '{"error":"rate_limited"}' 1 retry 1
left=$(( $(rec hold_until) - $(date +%s) )); (( left > 800 && left <= 900 )) && ok "A a very long Retry-After is limited to 15 minutes" || no "A limit" "$left"
reset; mode 503 0 "" '{}'; pro health submit >/dev/null; [[ $(reqs) -eq 1 ]] && ok "A submit asks once and does not make the operator wait" || no "A submit" "$(reqs)"
reset; pro health submit >/dev/null; good=$(rec last_accepted_at); mode 401 0 "" '{"error":"invalid_token"}'; pro health submit >/dev/null
st=$(pro status); [[ "$(rec last_accepted_at)" == "$good" && "$st" == *"refused by the portal (HTTP 401, invalid_token)"* && "$st" == *"Last Accepted: $good"* ]] \
    && ok "A status shows the refusal and keeps the last accepted time" || no "A status" "$st"
touch "$W/act.nftban-pro-health.timer"; st=$(pro status); [[ "$st" == *"Next Step:     the portal does not accept the token"* ]] && ok "A status names the next step" || no "A next step" "$st"
pro status --json | jq -e '.health_report | .result == "refused" and .http_code == "401" and .timer_active' >/dev/null && ok "A status --json" || no "A status --json" "$(pro status --json)"
jq -n --arg a "$(printf '\033[2Jx')" --arg e 'A"b' '{attempted_at:$a,result:"accepted; rm",error:$e}' > "$W/pro/license/health_last.json"
pro status --json | jq -e '.health_report | .result == "" and .error == "" and .last_attempt == ""' >/dev/null && ok "A a manipulated result file is not shown" || no "A untrusted file"

echo "=== N. no answer ==="
reset; mode 200 3 "" '{"stored":true}'; out=$(TMO=1 pro health run); rc=$?
[[ $rc -eq 1 && $(reqs) -eq 3 && "$(rec error)" == timeout ]] && cmp -s "$W/req/1.body" "$W/req/3.body" && ok "N1 timeout: 3 attempts with the same bytes" || no "N1" "rc=$rc $(reqs) $out"
reset; out=$(URL="http://127.0.0.1:1/api/v1/health" pro health run); rc=$?
[[ $rc -eq 1 && "$(rec result) $(rec error)" == "no_answer connection" && $(wc -l < "$W/sleeps") -eq 2 ]] && ok "N2 no server: 3 attempts, then the run ends" || no "N2" "$rc $out"
if command -v openssl >/dev/null && openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 -keyout "$W/k" -out "$W/c" >/dev/null 2>&1; then
    cat "$W/k" "$W/c" > "$W/pem"; start tport "$W/pem"; SRVT=$PID
    reset; echo insecure > "$W/.curlrc"; out=$(URL="https://127.0.0.1:$(cat "$W/tport")/api/v1/health" pro health submit); rc=$?; rm "$W/.curlrc"
    [[ $rc -eq 1 && $(reqs) -eq 0 && "$(rec error)" == tls ]] && ok "N3 untrusted certificate: nothing sent, also with 'insecure' in ~/.curlrc" || no "N3" "$rc $(reqs) $out"
else sk "N3 needs openssl"; fi
reset; out=$(URL="https://pro.invalid/api/v1/health" pro health submit); [[ "$(rec result)" == no_answer ]] && ok "N4 unknown name: $(rec error)" || no "N4" "$out"
reset; out=$(URL="http://192.0.2.10/api/v1/health" pro health submit); rc=$?; [[ $rc -eq 1 && "$out" == *"must be an https:// address"* ]] && ok "N5 plain http is refused" || no "N5" "$rc $out"

echo "=== T. token and P. two at the same time ==="
reset; mode 200 4 "" '{"stored":true}'
pro health submit > "$W/o1" & p1=$!
for _ in $(seq 100); do [[ $(reqs) -eq 1 ]] && break; sleep 0.05; done
seen=0; leak=0
for c in /proc/[0-9]*/cmdline; do l=""; { mapfile -d '' -t la < "$c" && l="${la[*]}"; } 2>/dev/null; [[ "$l" == *"--data-binary"*"$BASE"* ]] && seen=1; [[ "$l" == *"$TOKEN"* ]] && leak=1; done
o2=$(pro health submit); r2=$?
wait "$p1"; r1=$?
[[ $seen -eq 1 && $leak -eq 0 ]] && ok "T1 curl was seen in the process list, the token was not" || no "T1" "seen=$seen leak=$leak"
[[ $r1 -eq 0 && $r2 -eq 4 && $(reqs) -eq 1 && "$o2" == *"another PRO health report is being sent"* ]] && ok "P1 two at the same time: one request, the second says why" || no "P1" "$r1 $r2 $(reqs) $o2"
grep -rqF "$TOKEN" "$W/o1" "$W/pro" && no "T2 token in the output or the result" || ok "T2 token not in the output and not in the result"
[[ -z "$(find "$W/run" -type f)" ]] && ok "T3 no scratch file is left" || no "T3" "$(find "$W/run" -type f)"

echo "=== V. no usable firewall state ==="
bad_doc() { reset; printf '%s' "$2" > "$W/doc.json"; local o r=0; o=$(pro health run) || r=$?
    [[ $r -eq 1 && $(reqs) -eq 0 && "$(rec result)" == not_built ]] && ok "V $1: no request, result not_built" || no "V $1" "$r $(reqs) $o"; }
bad_doc "validator prints nothing" ""
bad_doc "validator prints text" "cannot read"
bad_doc "no observation time" '{"status":"protected"}'
bad_doc "value over 128 characters" "$(jq -c --arg x "$(printf 'x%.0s' {1..129})" '.status=$x' "$W/doc.good")"
reset; rm "$W/etc/server_id"; pro health run >/dev/null; [[ $(reqs) -eq 0 && ! -e "$W/etc/server_id" ]] && ok "V no server id: no request, no new id" || no "V server id"

echo "=== F. the sender has no firewall rights ==="
U="$SUBJ/../../../install/systemd/nftban-pro-health.service"
if [[ -f "$U" ]]; then
    grep -v '^#' "$U" > "$W/unit"
    ! grep -qE 'CAP_|AF_NETLINK' "$W/unit" && grep -qx 'CapabilityBoundingSet=' "$W/unit" && grep -qx 'User=nftban' "$W/unit" \
        && ok "F1 the unit has no capability and no AF_NETLINK" || no "F1"
    grep -q '^Wants=.*nftban-firewall-validate.service' "$W/unit" && grep -q '^After=.*nftban-firewall-validate.service' "$W/unit" \
        && ok "F2 the firewall check runs before every report" || no "F2"
else sk "F1-F2 need the repository"; fi
snap() { env -i PATH=/usr/bin:/bin NFTBAN_LIB_DIR="$W/libdir" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_VALIDATE_DIR="$W/val" \
    bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; _nftban_pro_health_snapshot' 2>/dev/null; }
reset; rm -rf "$W/val"; mkdir "$W/val"; L="$W/val/last.json"
refused() { local o; if o=$(snap) || [[ -n "$o" ]]; then no "$1" "$o"; else ok "$1"; fi; }
refused "F3 no result: refused"
if $ROOT; then
    cp "$W/doc.good" "$L"; [[ "$(snap)" == "$(cat "$W/doc.good")" ]] && ok "F4 a fresh result of root is used" || no "F4"
    touch -d '10 minutes ago' "$L"; refused "F5 an old result is refused"
    touch -d '10 minutes' "$L"; refused "F6 a result from the future is refused"
    touch "$L"; chown nobody "$L"; refused "F7 a result of another account is refused"
    rm "$L"; ln -s "$W/doc.good" "$L"; refused "F8 a symlink is refused"
    rm "$L"; echo "cannot read" > "$L"; refused "F9 text is refused"
    : > "$L"; refused "F10 an empty result is refused"
else sk "F4-F10 need root"; fi

echo "=== E. enroll and disable ==="
if $ROOT; then
    reset; rm "$W/etc/pro.consent"; out=$(pro enroll); rc=$?
    [[ $rc -eq 0 && -e "$W/act.nftban-pro-health.timer" && "$out" == *"Health reports: every 5 minutes"* ]] && ok "E1 enroll records consent and starts the timer" || no "E1" "$rc $out"
    pro disable >/dev/null
    [[ ! -e "$W/act.nftban-pro-health.timer" ]] && grep -qx 'disable nftban-pro-health.timer' "$W/systemctl.log" && grep -q '^stop .*nftban-pro-health.service' "$W/systemctl.log" \
        && ok "E2 disable stops timer and service and disables the timer" || no "E2" "$(cat "$W/systemctl.log")"
    out=$(pro health submit); [[ $(reqs) -eq 0 && "$out" == *"PRO disabled by the operator"* ]] && ok "E3 after disable nothing is sent" || no "E3" "$out"
else sk "E needs root"; fi

echo "=== I. server ID without xxd ==="
# Enterprise Linux has no xxd by default; the random part was empty there.
mkdir -p "$W/nox"; for c in bash cat head tr od mkdir dirname chmod chown; do ln -sf "$(command -v "$c")" "$W/nox/$c"; done
sid() { env -i PATH="$W/nox" HOME="$W" NFTBAN_PRO_SERVER_ID_FILE="$W/sid/$1" F="$SUBJ/lib/nftban_pro.sh" \
    bash -c 'eval "$(while IFS= read -r l; do [[ "$l" == "nftban_pro_ensure_server_id() {" ]] && p=1; [[ -z "${p:-}" ]] || printf "%s\n" "$l"; [[ -n "${p:-}" && "$l" == "}" ]] && break; done < "$F")"; nftban_pro_ensure_server_id' 2>/dev/null; }
i1=$(sid a); i2=$(sid b); i3=$(sid a)
[[ "$i1" =~ ^[0-9a-f]{16,32}-[0-9a-f]{8}$ && "$i1" != "$i2" ]] && ok "I1 the random part is there and differs" || no "I1" "$i1 $i2"
[[ "$i3" == "$i1" ]] && ok "I2 a stored ID stays" || no "I2" "$i3"

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
