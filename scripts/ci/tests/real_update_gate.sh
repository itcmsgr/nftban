#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - gate: a real `nftban update` from an installed release
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="real_update_gate"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="update"
# meta:description="Runs the updater of the INSTALLED release against a local candidate package on a disposable, snapshot-backed VM (root, systemd), with an edited configuration file and synthetic credentials. Every error or warning line fails the gate unless real_update_gate_allowed.tsv names it with a reason."
# meta:input="argv1 = candidate .deb/.rpm; the prior release is already installed (or argv2 = its package)"
# meta:inventory.files="scripts/ci/tests/real_update_gate_allowed.tsv"
# meta:inventory.binaries="bash,curl,openssl,python3,script,nft,journalctl,sha256sum"
# meta:inventory.env_vars="NFTBAN_GATE_DISPOSABLE_VM,NFTBAN_GATE_TTY,NFTBAN_GATE_UPDATE_ARGS"
# meta:inventory.config_files="/etc/nftban/conf.d"
# meta:inventory.systemd_units="nftband.service"
# meta:inventory.network="loopback only: 127.0.0.1:443 answers for the two release hosts"
# meta:inventory.privileges="root"
# =============================================================================
# How the old updater gets a local package without weaker checks: its two URLs are fixed
# (api.github.com and github.com). For the run, /etc/hosts sends both names to a local HTTPS
# server whose certificate comes from a CA made for this run and added to the system trust
# store. The updater is unchanged; its TLS verification and its SHA256SUMS check stay active.
set -Eeuo pipefail
umask 022
CAND="$(readlink -f "${1:?usage: real_update_gate.sh <candidate.deb|.rpm> [prior.deb|.rpm]}")"; PRIOR="${2:-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ALLOWED="$HERE/real_update_gate_allowed.tsv"
[[ "${NFTBAN_GATE_DISPOSABLE_VM:-}" == 1 ]] || { echo "refused: set NFTBAN_GATE_DISPOSABLE_VM=1 on a disposable VM only"; exit 3; }
[[ "$(id -u)" -eq 0 && -d /run/systemd/system && -r "$ALLOWED" ]] || { echo "BLOCKED: needs root, systemd and $ALLOWED"; exit 3; }
for b in curl openssl python3 script nft journalctl sha256sum; do command -v "$b" >/dev/null || { echo "BLOCKED: $b is missing"; exit 3; }; done
P=0; F=0
ok(){ P=$((P+1)); echo "[PASS] $1"; }
bad(){ F=$((F+1)); echo "[FAIL] $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | head -n 40 | sed 's/^/       | /'; }
W="$(mktemp -d /root/real_update_gate.XXXXXX)"; SRV=""
# shellcheck source=/dev/null
. /etc/os-release
case "$CAND" in
    *.rpm) KIND=rpm; ASSET="nftban-el${VERSION_ID%%.*}-x86_64.rpm"; WANT=$(rpm -qp --qf '%{VERSION}' "$CAND" 2>/dev/null)
           CA=/etc/pki/ca-trust/source/anchors/nftban-gate.crt; trust(){ update-ca-trust extract; }
           version(){ rpm -q --qf '%{VERSION}' nftban-core; }; [[ -z "$PRIOR" ]] || dnf install -y "$PRIOR" >"$W/prior.out" 2>&1 ;;
    *.deb) KIND=deb; ASSET="nftban-${ID}${VERSION_ID}-amd64.deb"; WANT=$(dpkg-deb -f "$CAND" Version)
           CA=/usr/local/share/ca-certificates/nftban-gate.crt; trust(){ update-ca-certificates --fresh; }
           version(){ dpkg-query -W -f '${Version}' nftban-core; }; [[ -z "$PRIOR" ]] || apt-get install -y "$(readlink -f "$PRIOR")" >"$W/prior.out" 2>&1 ;;
    *) echo "BLOCKED: not a package: $CAND"; exit 3 ;;
esac
FROM="$(version)"; LIB=/usr/lib/nftban
cleanup(){
    [[ -z "$SRV" ]] || kill "$SRV" 2>/dev/null || true
    sed -i '/# nftban-real-update-gate$/d' /etc/hosts; rm -f "$CA"; trust >/dev/null 2>&1 || true
}
trap cleanup EXIT
echo "== real update: installed ${FROM} (${KIND}) -> candidate ${WANT} $(sha256sum "$CAND" | cut -c1-16)"

# ---- release server
mkdir -p "$W/www"; cp "$CAND" "$W/www/$ASSET"; (cd "$W/www" && sha256sum "$ASSET" > SHA256SUMS)
printf '{"tag_name":"v%s","name":"v%s","published_at":"%s","assets":[]}\n' "$WANT" "$WANT" "$(date -u +%FT%TZ)" > "$W/www/latest"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=nftban gate CA" -keyout "$W/ca.key" -out "$W/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=github.com" -keyout "$W/s.key" -out "$W/s.csr" 2>/dev/null
openssl x509 -req -in "$W/s.csr" -CA "$W/ca.crt" -CAkey "$W/ca.key" -CAcreateserial -days 2 -out "$W/s.crt" \
    -extfile <(printf 'subjectAltName=DNS:github.com,DNS:api.github.com') 2>/dev/null
cat > "$W/server.py" <<'PY'
import http.server, os, ssl, sys
root, ver, asset, crt, key = sys.argv[1:6]
files = {"/repos/itcmsgr/nftban/releases/latest": "latest"}
for n in (asset, "SHA256SUMS"):
    files["/itcmsgr/nftban/releases/download/v%s/%s" % (ver, n)] = n
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        n = files.get(self.path.split("?")[0])
        if not n:
            self.send_error(404); return
        p = os.path.join(root, n)
        self.send_response(200); self.send_header("Content-Length", str(os.path.getsize(p))); self.end_headers()
        with open(p, "rb") as f:
            while True:
                b = f.read(1 << 16)
                if not b: break
                self.wfile.write(b)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 443), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(crt, key)
s.socket = c.wrap_socket(s.socket, server_side=True); s.serve_forever()
PY
cp "$W/ca.crt" "$CA"; trust >/dev/null 2>&1
echo "127.0.0.1 github.com api.github.com # nftban-real-update-gate" >> /etc/hosts
python3 "$W/server.py" "$W/www" "$WANT" "$ASSET" "$W/s.crt" "$W/s.key" >/dev/null 2>"$W/server.log" & SRV=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do curl -fsS -o /dev/null https://api.github.com/repos/itcmsgr/nftban/releases/latest 2>/dev/null && break; sleep 1; done
curl -fsS https://api.github.com/repos/itcmsgr/nftban/releases/latest | grep -F "v$WANT" >/dev/null || { echo "BLOCKED: the local release server does not answer"; exit 3; }

# ---- operator state: edited files, synthetic credentials, ban, whitelist, port
EDITED=/etc/nftban/conf.d/geoban/main.conf; CRED=/etc/nftban/conf.d/connectors.conf
[[ -f "$EDITED" && -f "$CRED" ]] || { echo "BLOCKED: configuration files are missing"; exit 3; }
echo "# operator edit of the update gate" >> "$EDITED"
sed -i 's/^\(NFTBAN_CONNECTOR_ELASTICSEARCH_PASS\)=.*/\1="SYNTHCANARY0001"/' "$CRED"
grep -F SYNTHCANARY0001 "$CRED" >/dev/null || { echo "BLOCKED: no credential key to seed"; exit 3; }
inset(){ nft get element ip nftban "$1" "{ $2 }" >/dev/null 2>&1; }
inset blacklist_manual_ipv4 45.33.32.51 || nftban ban 45.33.32.51 --yes --reason "update gate" >/dev/null 2>&1 || true
inset whitelist_ipv4 45.33.32.52 || nftban whitelist add --static 45.33.32.52 >/dev/null 2>&1 || true
inset blacklist_manual_ipv4 45.33.32.51 && inset whitelist_ipv4 45.33.32.52 || { echo "BLOCKED: ban/whitelist fixture not in the kernel"; exit 3; }
# The elements only: the kernel handle of a set changes with every rebuild.
ports(){ nft -j list set ip nftban tcp_ports_in | python3 -c 'import json,sys; print(sorted(map(str,[x["set"].get("elem",[]) for x in json.load(sys.stdin)["nftables"] if "set" in x][0])))'; }
# As on a production host: the installed release has cached itself as the latest release.
sed -i "s/v$WANT/v$FROM/g" "$W/www/latest"; nftban update check --cache >/dev/null 2>&1 || true
sed -i "s/v$FROM/v$WANT/g" "$W/www/latest"
[[ "$FROM" == "$WANT" ]] || grep -F "\"latest\":\"$FROM\"" /var/cache/nftban/update_available.json >/dev/null || { echo "BLOCKED: the update cache could not be prepared"; exit 3; }
EDIT_SHA=$(sha256sum < "$EDITED"); PORTS="$(ports)"
NEW_SUMMARY=0; grep -F '_update_collect_findings' "$LIB/cli/cmd_update_helpers.sh" >/dev/null && NEW_SUMMARY=1
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"

# ---- the documented command, nothing else
read -r -a ARGS <<<"${NFTBAN_GATE_UPDATE_ARGS:-}"
command_not_found_handle(){ printf '%s\n' "$1" >> "$W/notfound.log"; return 127; }
export W; export -f command_not_found_handle
rc=0
if [[ "${NFTBAN_GATE_TTY:-0}" == 1 ]]; then
    SYNTH_API_TOKEN=SYNTHCANARY0002 script -qec "nftban update ${ARGS[*]}" "$W/console.raw" >/dev/null 2>&1 </dev/null || rc=$?
else
    SYNTH_API_TOKEN=SYNTHCANARY0002 nftban update "${ARGS[@]}" >"$W/console.raw" 2>&1 </dev/null || rc=$?
fi
unset -f command_not_found_handle
sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\r$//' "$W/console.raw" > "$W/console.txt"
RUN=$(find /var/lib/nftban/update-runs /var/log/nftban/update-runs -mindepth 1 -maxdepth 1 -type d -newermt "$SINCE" -printf '%T@\t%p\n' 2>/dev/null | sort -n | tail -n 1 | cut -f2-)
journalctl --since "$SINCE" --no-pager -o cat -u 'nftban*' -u nftband.service > "$W/journal.txt" 2>/dev/null || true

# ---- outcome and kept state
[[ $rc -eq 0 ]] && ok "nftban update returns 0" || bad "nftban update returns $rc" "$(tail -n 25 "$W/console.txt")"
[[ "$(version)" == "$WANT" ]] && ok "package $WANT installed" || bad "package is $(version)"
grep -x 'INSTALL_STATE=COMMITTED' /var/lib/nftban/state/install_state >/dev/null && ok "install state COMMITTED" || bad "install state"
systemctl is-active --quiet nftband.service && ok "daemon active" || bad "daemon not active"
inset blacklist_manual_ipv4 45.33.32.51 && inset whitelist_ipv4 45.33.32.52 && ok "ban and whitelist kept in the kernel" || bad "ban or whitelist lost"
[[ -n "$PORTS" && "$(ports)" == "$PORTS" ]] && ok "open ports unchanged" || bad "open ports changed" "before $PORTS after $(ports)"
if [[ "$(sha256sum < "$EDITED")" == "$EDIT_SHA" ]]; then ok "edited configuration kept"
elif [[ "$KIND" == deb ]] && grep -P "^${FROM//./\\.}\tCHECK:edited-conf\t" "$ALLOWED" >/dev/null; then echo "[KNOWN] edited configuration replaced by the updater of $FROM (see the list)"
else bad "edited configuration was changed"; fi

# ---- errors
[[ ! -s "$W/notfound.log" ]] && ok "no missing command or function" || bad "commands not found" "$(sort "$W/notfound.log" | uniq -c)"
: > "$W/found.txt"
for f in "$W/console.txt" "$W/journal.txt" "${RUN:-/nonexistent}/human.log" "${RUN:-/nonexistent}/installer.log"; do
    [[ -r "$f" ]] || { bad "a log of the run is missing: $f"; continue; }
    { grep -E 'ERROR|\bWARN(ING)?\b|SECURITY\]|⚠|✗|: UNAVAILABLE —|redaction failed|command not found|unbound variable|syntax error|integer expression' "$f" || true; } \
        | sed "s|^|${f##*/}: |" >> "$W/found.txt"
done
: > "$W/unlisted.txt"
while IFS= read -r line; do
    hit=0
    while IFS=$'\t' read -r v re _row _why; do
        [[ -z "$v" || "$v" == \#* || "$re" == CHECK:* ]] && continue
        [[ "$v" == '*' || "$v" == "$FROM" ]] && grep -E -- "$re" <<<"$line" >/dev/null && { hit=1; printf '%s\n' "$re" >> "$W/used.txt"; break; }
    done < "$ALLOWED"
    [[ $hit -eq 1 ]] || printf '%s\n' "$line" >> "$W/unlisted.txt"
done < "$W/found.txt"
echo "[INFO] error/warning lines: $(wc -l < "$W/found.txt"), not on the reasoned list: $(wc -l < "$W/unlisted.txt")"
[[ ! -s "$W/unlisted.txt" ]] && ok "no error line outside the reasoned list" || bad "error lines outside the reasoned list" "$(sort "$W/unlisted.txt" | uniq -c | sort -rn | cut -c1-240)"

# ---- secrets
leak=$( { grep -l SYNTHCANARY "$W/console.txt" "$W/journal.txt"; grep -rl SYNTHCANARY /var/log/nftban /tmp /run/nftban; } 2>/dev/null || true)
[[ -z "$leak" ]] && ok "no synthetic credential in console, journal or logs" || bad "synthetic credential found" "$leak"

# ---- run record
end=$(tail -n 1 "${RUN:-/nonexistent}/run.jsonl" 2>/dev/null || true)
[[ "$end" == *'"event":"run_end"'*'"state":"COMMITTED"'*"\"new_version\":\"$WANT\""*'"rc":"0"'* ]] && ok "run record ends with state, version, rc" || bad "run record" "$end"
grep -F 'REDACTION-FAILED' "${RUN:-/nonexistent}/run.jsonl" >/dev/null 2>&1 && bad "run record has withheld values" || ok "run record has no withheld value"

# ---- screen text
[[ "$(grep -c 'BASH_FUNC_' "$W/console.txt" || true)" -eq 0 ]] && ok "inherited functions are not listed on the screen" || bad "inherited functions on the screen: $(grep -c 'BASH_FUNC_' "$W/console.txt")"
grep -F 'NFTBAN_INSTALLER_EXIT=-1' "$W/console.txt" >/dev/null && bad "installer exit shown as -1" || ok "installer exit is not shown as -1"
if [[ $NEW_SUMMARY -eq 1 ]]; then
    [[ "$(grep -c 'Action needed:' "$W/console.txt" || true)" -eq 1 ]] && ok "one final summary" || bad "number of 'Action needed' lines" "$(grep -n 'Action needed:' "$W/console.txt" || true)"
    if grep -E 'Action needed: +NONE' "$W/console.txt" >/dev/null && grep -E 'ERROR\]|SECURITY\]|: UNAVAILABLE —|redaction failed' "$W/console.txt" >/dev/null; then bad "Action needed: NONE beside errors"; else ok "no NONE beside errors"; fi
else
    echo "[N/A ] final summary: printed by the updater of $FROM, which this candidate cannot change"
fi
ver_out=$(NFTBAN_NO_BANNER=1 nftban version 2>/dev/null || true)
shown=$(sed -n 's/^ *Latest: *v\([0-9.]*\).*/\1/p' <<<"$ver_out")
[[ -z "$shown" || "$(printf '%s\n%s\n' "$shown" "$WANT" | sort -V | tail -n 1)" == "$shown" ]] && ok "version shows no older release as latest" || bad "version shows Latest v$shown beside installed $WANT"

echo "evidence: $W"
echo "NFTBAN_REAL_UPDATE_GATE from=$FROM to=$WANT kind=$KIND pass=$P fail=$F"
[[ $F -eq 0 ]]
