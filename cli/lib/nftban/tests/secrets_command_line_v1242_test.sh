#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - secrets_command_line_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="secrets_command_line_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="cli"
# meta:created_date="2026-12-24"
# meta:ta.id="secrets_command_line_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="credentials"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="Passwords, keys, tokens and secrets on command lines. Drives the real connector add/push/test, geoip config set-key/test-download, config set and doctor code with invented credentials: every option has a file and a standard input form, the old form works with a warning, the value is stored and read back unchanged (quotes, spaces, dollar, slash, ampersand, backslash) with owner and mode kept, and no started program has it in its arguments (recorded arguments and a scan of /proc while curl runs against a local server that checks user, password, URL and signature). Also: HMAC vectors of RFC 4231, the redactor on command lines in a journal, a census, four locales."
# meta:inventory.files="cli/lib/nftban/cli/cmd_connector.sh,cli/lib/nftban/cli/cmd_geoip.sh,cli/lib/nftban/cli/cmd_config.sh,cli/lib/nftban/lib/nftban_secret.sh,cli/lib/nftban/lib/nftban_config_kv.sh,cli/lib/nftban/lib/nftban_redact.sh"
# meta:inventory.binaries="bash,python3,curl,jq,sed,grep,stat"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="127.0.0.1"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
L="${F2_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ - $2}"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "got [$2] want [$3]"; fi; }
for t in python3 curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "FATAL: $t needed" >&2; exit 2; }; done
W="$(mktemp -d)"; SRV=""; trap '[[ -z "$SRV" ]] || kill "$SRV" 2>/dev/null; rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin" "$W/run" "$W/tmp"

# invented credentials; MARK is in each of them
MARK=Tst9inv
HARD="$MARK k\$HOME/&\\ \"q' \`id\` #;|(x)"
printf '%s\n' "$HARD" > "$W/hard"; printf '%s\n' "$MARK" > "$W/pat"; chmod 600 "$W/hard"

# record the arguments of every program that handled these values before
for p in curl openssl jq sed awk grep cut od sha256sum tail head tr; do
    r=$(command -v "$p") || continue
    printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/argv"\nexec "%s" "$@"\n' "$p" "$W" "$r" > "$W/bin/$p"
done
printf '#!/bin/sh\nexit 0\n' > "$W/bin/chgrp"   # no nftban group in a build environment
chmod 755 "$W/bin"/*

fresh(){ rm -rf "${W:?}/etc"; mkdir -p "$W/etc/connectors" "$W/etc/conf.d/geoip"; : > "$W/argv"
    printf 'GEOIP_PROVIDER="dbip"\nGEOIP_MAXMIND_KEY=""\n' > "$W/etc/conf.d/geoip/main.conf"
    printf 'NFTBAN_SMTP_HOST="mail.example.invalid"\nNFTBAN_SMTP_PASS=""\n' > "$W/etc/conf.d/mail.conf"; }
# cli <file> <function> <args...>: the real command; output in $W/out, result in RC
cli(){ RC=0; env PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_CONFD_DIR="$W/etc/conf.d" \
        NFTBAN_LOCAL_CONF="$W/etc/nftban.conf.local" NFTBAN_RUN_DIR="$W/run" NFTBAN_LOG_DIR="$W/log" TMPDIR="$W/tmp" \
        bash -c 'f=$1; c=$2; shift 2; source "$NFTBAN_LIB_DIR/cli/$f" >/dev/null 2>&1; set +eu; "$c" "$@"' _ "$@" > "$W/out" 2>&1 || RC=$?; }
conn(){ cli cmd_connector.sh nftban_cmd_connector "$@"; }
geo(){ cli cmd_geoip.sh nftban_geoip_cmd_config "$@"; }
val(){ bash -c 'source "$1" 2>/dev/null; printf "%s" "${!2}"' _ "$1" "$2"; }   # as the readers do
quiet(){ if grep -qF "$MARK" "$W/argv"; then no "$1: no program has the value in its arguments" "$(grep -oE '^[a-z0-9]+' <(grep -F "$MARK" "$W/argv") | sort | uniq -c | tr '\n' ' ')"; else ok "$1: no program has the value in its arguments"; fi
         if grep -qF "$MARK" "$W/out"; then no "$1: value not printed"; else ok "$1: value not printed"; fi; }
warned(){ if grep -q 'WARNING.*command line' "$W/out" && grep -qF -- "$2" "$W/out"; then ok "$1: warning names $2"; else no "$1: warning names $2" "$(head -5 "$W/out")"; fi; }

cat > "$W/srv.py" <<'EOF'
import base64, hashlib, hmac, http.server, sys, time
port, hard, rec = sys.argv[1:4]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        want = open(hard, encoding="utf-8").read().rstrip("\n")
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        a = self.headers.get("Authorization", ""); s = self.headers.get("X-NFTBan-Signature", "")
        cred = base64.b64decode(a[6:]).decode("utf-8", "replace") if a.startswith("Basic ") else ""
        sig = "sha256=" + hmac.new(want.encode(), body, hashlib.sha256).hexdigest()
        time.sleep(0.7)
        with open(rec, "a") as f:
            f.write("%s auth=%s sig=%s\n" % (self.path, "ok" if cred == "elastic:" + want else "no", "ok" if s == sig else "no"))
        self.send_response(200); self.end_headers()
    do_GET = do_HEAD = do_POST
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port, "w").write(str(s.server_address[1])); s.serve_forever()
EOF
cp "$W/hard" "$W/want"; python3 "$W/srv.py" "$W/port" "$W/want" "$W/rec" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$W/port")"
# watched <command...>: scan the process list while it runs
watched(){ : > "$W/seen"; : > "$W/rec"; : > "$W/argv"
    ( while [[ ! -e "$W/stop" ]]; do grep -laFf "$W/pat" /proc/[0-9]*/cmdline >> "$W/seen" 2>/dev/null; sleep 0.05; done ) & local s=$!
    "$@"; : > "$W/stop"; wait "$s"; rm -f "$W/stop"; }
unseen(){ if [[ -s "$W/seen" ]]; then no "$1: value not in the process list"; else ok "$1: value not in the process list"; fi; }

echo "=== 1. connector: add ==="
F="$W/etc/connectors/es.conf"
fresh; conn add es --type elasticsearch --url "$URL" --index idx --user elastic --pass-file "$W/hard"
is "1.1 --pass-file: value stored unchanged" "$(val "$F" CONNECTOR_ES_PASS)" "$HARD"; quiet 1.1
is "1.1 mode of the connector file" "$(stat -c %a "$F" 2>/dev/null)" 640
fresh; conn add es --type elasticsearch --url "$URL" --index idx --user elastic --pass - < "$W/hard"
is "1.2 --pass -: value stored unchanged" "$(val "$F" CONNECTOR_ES_PASS)" "$HARD"; quiet 1.2
fresh; conn add es --type elasticsearch --url "$URL" --pass "$HARD"
is "1.3 --pass VALUE still works" "$(val "$F" CONNECTOR_ES_PASS)" "$HARD"; warned 1.3 "--pass-file"; quiet 1.3
F="$W/etc/connectors/wh.conf"; printf '%s\n' "$URL/hook/$MARK/a?k=1&v=2" > "$W/whurl"; chmod 600 "$W/whurl"
fresh; conn add wh --type webhook --webhook-url-file="$W/whurl" --secret-file "$W/hard"
is "1.4 --webhook-url-file" "$(val "$F" CONNECTOR_WEBHOOK_URL)" "$(cat "$W/whurl")"
is "1.4 --secret-file" "$(val "$F" CONNECTOR_WEBHOOK_SECRET)" "$HARD"; quiet 1.4
fresh; conn add wh --type webhook --webhook-url="$URL/hook/$MARK" --secret="$HARD"
is "1.5 --secret=VALUE still works" "$(val "$F" CONNECTOR_WEBHOOK_SECRET)" "$HARD"
warned 1.5 "--secret-file"; warned 1.5 "--webhook-url-file"; quiet 1.5
fresh; conn add wh --type webhook --webhook-url "$URL" --secret-file "$W/none"
if (( RC != 0 )) && [[ ! -e "$F" ]] && grep -q 'cannot read' "$W/out"; then ok "1.6 missing file: refused, nothing saved"; else no "1.6 missing file" "rc=$RC"; fi

echo "=== 2. connector: push and test ==="
fresh; conn add es --type elasticsearch --url "$URL" --index idx --user elastic --pass-file "$W/hard"
conn add wh --type webhook --webhook-url-file "$W/whurl" --secret-file "$W/hard"
watched conn push es
is "2.1 push: server got user and password" "$(cat "$W/rec")" "/idx/_doc auth=ok sig=no"; quiet 2.1; unseen 2.1
watched conn push wh
is "2.2 push: server got the URL and a valid signature" "$(cat "$W/rec")" "/hook/$MARK/a?k=1&v=2 auth=no sig=ok"; quiet 2.2; unseen 2.2
watched conn test wh; quiet 2.3; unseen 2.3
# connector files as v1.241 and older wrote them
fresh; printf '%s\n' "$MARK-plain" > "$W/want"
printf 'CONNECTOR_NAME="wh"\nCONNECTOR_TYPE="webhook"\nCONNECTOR_ENABLED="true"\nCONNECTOR_WEBHOOK_URL="%s"\nCONNECTOR_WEBHOOK_SECRET="%s"\n' "$URL/hook/$MARK" "$MARK-plain" > "$W/etc/connectors/wh.conf"
printf 'CONNECTOR_NAME="es"\nCONNECTOR_TYPE="elasticsearch"\nCONNECTOR_ENABLED="true"\nCONNECTOR_ES_URL="%s"\nCONNECTOR_ES_INDEX="idx"\nCONNECTOR_ES_USER="elastic"\nCONNECTOR_ES_PASS="%s"\n' "$URL" "$MARK-plain" > "$W/etc/connectors/es.conf"
watched conn push wh; is "2.3 older file, webhook push" "$(cat "$W/rec")" "/hook/$MARK auth=no sig=ok"; quiet "2.3 older file, webhook push"; unseen "2.3 older file, webhook push"
watched conn push es; is "2.3 older file, Elasticsearch push" "$(cat "$W/rec")" "/idx/_doc auth=ok sig=no"; quiet "2.3 older file, Elasticsearch push"; unseen "2.3 older file, Elasticsearch push"
is "2.4 no credential file left" "$(grep -rlF "$MARK" "$W/run" "$W/tmp" 2>/dev/null)" ""
printf 'CONNECTOR_NAME="bad"\nCONNECTOR_TYPE="webhook"\nCONNECTOR_ENABLED="true"\nCONNECTOR_WEBHOOK_URL="$(touch %s/ran)"\n' "$W" > "$W/etc/connectors/bad.conf"
conn push bad; [[ ! -e "$W/ran" ]] && grep -q 'unsafe content' "$W/out" && ok "2.5 a file with a command in it is still refused" || no "2.5 unsafe connector file" "rc=$RC"
printf 'CONNECTOR_NAME="bad"\nCONNECTOR_TYPE="webhook"\nCONNECTOR_ENABLED="true"; touch %s/ran\n' "$W" > "$W/etc/connectors/bad.conf"
conn push bad; [[ ! -e "$W/ran" ]] && grep -q 'unsafe content' "$W/out" && ok "2.6 a command after a value is still refused" || no "2.6 unsafe connector file" "rc=$RC"

echo "=== 3. geoip config set-key ==="
F="$W/etc/conf.d/geoip/main.conf.local"; K=GEOIP_MAXMIND_LICENSE_KEY
for how in file stdin value; do
    fresh; printf '# my note\nGEOIP_DB_SOURCE="maxmind"\n%s="old"\nOTHER="a&b"\n' "$K" > "$F"; chmod 640 "$F"; own=$(stat -c %U:%G "$F")
    case $how in file) geo set-key --key-file "$W/hard" ;; stdin) geo set-key - < "$W/hard" ;; value) geo set-key "$HARD" ;; esac
    is "3 $how: value stored unchanged" "$(val "$F" "$K")" "$HARD"
    is "3 $how: other lines kept, one key line" "$(grep -v "^$K" "$F" | tr '\n' '|')$(grep -c "^$K=" "$F")" '# my note|GEOIP_DB_SOURCE="maxmind"|OTHER="a&b"|1'
    is "3 $how: owner and mode" "$(stat -c '%U:%G %a' "$F")" "$own 600"
    [[ $how == value ]] && warned "3 $how" "--key-file"
    quiet "3 $how"
done
fresh; geo set-key --key-file "$W/hard"
is "3 new file: value and mode" "$(val "$F" "$K") $(stat -c %a "$F" 2>/dev/null)" "$HARD 600"
geo show; if grep -qF "$MARK" "$W/out"; then no "3 show prints the key"; else ok "3 show does not print the key"; fi
fresh; geo set-key < /dev/null; [[ $RC -ne 0 && ! -s "$F" ]] && grep -q -- '--key-file' "$W/out" && ok "3 no value: error names the forms" || no "3 no value" "rc=$RC $(head -3 "$W/out")"

echo "=== 4. config set, get and doctor ==="
F="$W/etc/nftban.conf.local"
for how in file stdin value; do
    fresh
    case $how in file) cli cmd_config.sh nftban_cmd_config set mail NFTBAN_SMTP_PASS --value-file "$W/hard" ;;
        stdin) cli cmd_config.sh nftban_cmd_config set mail NFTBAN_SMTP_PASS - < "$W/hard" ;;
        value) cli cmd_config.sh nftban_cmd_config set mail "NFTBAN_SMTP_PASS=$HARD" ;; esac
    is "4 $how: value stored unchanged" "$(val "$F" NFTBAN_SMTP_PASS)" "$HARD"
    [[ $how == value ]] && warned "4 $how" "--value-file"
    quiet "4 $how"
done
cli cmd_config.sh nftban_cmd_config set mail NFTBAN_SMTP_HOST=mx.example.invalid
is "4 a normal value: stored and shown as before" "$(grep '^NFTBAN_SMTP_HOST' "$F") $(grep -c 'NFTBAN_SMTP_HOST=mx.example.invalid' "$W/out") $(grep -c WARNING "$W/out")" 'NFTBAN_SMTP_HOST="mx.example.invalid" 1 0'
printf 'NFTBAN_SMTP_PASS="%s-1"\n' "$MARK" > "$F"; : > "$W/argv"
for a in "get mail --json" "show --json" "diff"; do IFS=' ' read -ra av <<<"$a"; : > "$W/argv"; cli cmd_config.sh nftban_cmd_config "${av[@]}"; quiet "4 config $a"; done
printf 'NFTBAN_SMTP_PASS="%s-2"\nNFTBAN_SMTP_HOST="mx2.example.invalid"\nNFTBAN_NO_SUCH_TOKEN="%s-3"\n' "$MARK" "$MARK" > "$W/etc/conf.d/mail.conf.local"; : > "$W/argv"
cat > "$W/doc.sh" <<'EOF'
f2_doc(){ _doctor_override_analysis; printf '%s\n' "${_DOCTOR_OVR_ACTIVE[@]}" "${_DOCTOR_OVR_DEAD[@]}" "${_DOCTOR_OVR_STALE[@]}"; }
EOF
RC=0; env PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_CONFD_DIR="$W/etc/conf.d" NFTBAN_LOCAL_CONF="$F" TMPDIR="$W/tmp" \
    bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_config.sh" >/dev/null 2>&1; set +eu; source "$1"; f2_doc' _ "$W/doc.sh" > "$W/out" 2>&1 || RC=$?
quiet "4 doctor"
is "4 doctor: other values as before" "$(grep -F mx2 "$W/out" | jq -r '.key+" "+.default+" "+.override' 2>/dev/null)" "NFTBAN_SMTP_HOST mail.example.invalid mx2.example.invalid"
is "4 doctor: secrets are listed without the value" "$(grep -cF '[REDACTED]' "$W/out")" 3

echo "=== 5. HMAC-SHA256: vectors of RFC 4231 ==="
hm(){ bash -c 'source "$1/lib/nftban_secret.sh" 2>/dev/null && printf "%s" "$3" | nftban_hmac_sha256 "$(printf "%b" "$2")"' _ "$L" "$1" "$2" 2>/dev/null; }
is "5 case 1" "$(hm "$(printf '\\x0b%.0s' {1..20})" "Hi There")" b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7
is "5 case 2" "$(hm Jefe "what do ya want for nothing?")" 5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843
is "5 case 6 (key longer than a block)" "$(hm "$(printf '\\xaa%.0s' {1..131})" "Test Using Larger Than Block-Size Key - Hash Key First")" 60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54

echo "=== 6. a command line in a journal is redacted ==="
red(){ bash -c 'source "$1/lib/nft_writers.sh"; source "$1/lib/nftban_redact.sh"; nftban_redact_stream' _ "$L" 2>/dev/null; }
P='sudo: adm : USER=root ; COMMAND=/usr/sbin/nftban'
for a in "connector add x --user u --pass $MARK a \"b" "connector add x --secret $MARK" "connector add x --webhook-url https://h.example.invalid/$MARK" "geoip config set-key $MARK" "connector add x --pass=$MARK" "config set mail NFTBAN_SMTP_PASS=$MARK"; do
    o=$(red <<<"$P $a"); if [[ "$o" == *'[REDACTED]'* && "$o" != *"$MARK"* && "$o" == "$P"* && "$(red <<<"$o")" == "$o" ]]; then ok "6 ${a%% *} ${a#* }"; else no "6 $a" "$o"; fi
done
is "6 the safe forms stay readable" "$(red <<<"$P connector add x --pass-file /root/f --secret - --type webhook")" "$P connector add x --pass-file /root/f --secret - --type webhook"
is "6 a JSON line stays JSON" "$(red <<<"{\"C\":\"nftban geoip config set-key $MARK \\\"x\",\"n\":1}" | jq -c . 2>/dev/null)" '{"C":"nftban geoip config set-key [REDACTED]","n":1}'

echo "=== 7. census of the shipped shell ==="
code(){ grep -rnE "$1" "$L" --include=*.sh | grep -vE '/tests/|^[^:]+:[0-9]+:[[:space:]]*#' | grep -vE "${2:-^$}"; }
is "7 no netrc file, no -hmac, no curl -u with a value" "$(code '\-\-netrc-file|-hmac |curl [^#|]*(-u|--user) +"?\$')" ""
is "7 no curl with a webhook or connector URL as argument" "$(code 'curl .*\$\{?(CONNECTOR_(ES|WEBHOOK)_URL|[A-Z_]*WEBHOOK_URL)' 'nftban_curl_opt url')" ""
is "7 no hint to type a key on the command line" "$(code 'set-key (YOUR_|<KEY)|--pass PASS|--secret SECRET')" ""

echo "=== 8. locales ==="
printf '%s\n' "$MARK κωδικός 密码 é&/\\\"\$x'" > "$W/uni"; chmod 600 "$W/uni"
have=" $(locale -a 2>/dev/null | tr 'A-Z\n' 'a-z ' | tr -d '-') "
for loc in C en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do
    want="${loc,,}"; want="${want//-/}"
    [[ "$have" == *" $want "* ]] || { echo "  NOT TESTED 8 $loc: this host does not have it"; continue; }
    export LC_ALL=$loc; fresh; geo set-key --key-file "$W/uni"; conn add es --type elasticsearch --pass - < "$W/uni"
    is "8 $loc: both values unchanged" "$(val "$W/etc/conf.d/geoip/main.conf.local" "$K")|$(val "$W/etc/connectors/es.conf" CONNECTOR_ES_PASS)" "$(cat "$W/uni")|$(cat "$W/uni")"
    is "8 $loc: percent-encoding" "$(bash -c 'source "$1/lib/nftban_secret.sh" 2>/dev/null && nftban_urlencode "é &/a-Z_~.%"' _ "$L" 2>/dev/null)" "%C3%A9%20%26%2Fa-Z_~.%25"
    unset LC_ALL
done

echo "=== secrets_command_line_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
