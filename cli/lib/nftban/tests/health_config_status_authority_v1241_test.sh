#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - `nftban health config` reads the authorities `nftban status` reads (UX-07)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_config_status_authority_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 UX-07 BUG-HEALTH-CONFIG-TABLE-CONTRADICTS-STATUS-AND-VALIDATOR. Runs the REAL nftban_health_cmd_config (extracted from cmd_health_analysis.sh) with a stub validator document, a stub nftban-core feeds status and a stub systemctl. ON/OFF follows the validator (.modules.<m>.config, .modules.blacklist.geoban.state) and the feeds master switch, not a grep of main.conf; no document is UNKNOWN; login uses the status reader _status_loginmon_config_enabled (absent = enabled) and is served by nftband; non-object members and geoban unknown are UNKNOWN; the SERVICE column stays aligned. Negative arm: a config file whose DDOS_ICMP_ENABLED=true must not make ddos ON. Hermetic, no traffic, no firewall change."
# meta:input="stub documents in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq,awk"
# meta:inventory.files="cli/lib/nftban/cli/cmd_health_analysis.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_config_status_authority_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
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
LIB="$(cd "$HERE/.." && pwd)"
SRC="$LIB/cli/cmd_health_analysis.sh"
BASH_BIN="$(command -v bash)"
PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
[[ -r "$SRC" ]] || { echo "PRECONDITION: $SRC not readable"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION: jq missing"; exit 2; }

T=$(mktemp -d "${TMPDIR:-/tmp}/hc_auth.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/lib/bin" "$T/bin" "$T/etc/conf.d/ddos" "$T/etc/conf.d/geoban" "$T/etc/conf.d/login"
awk '/^nftban_health_cmd_config\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC" > "$T/fn.sh"
# The Login Monitor reader status uses (one authority), from the real cmd_status.sh.
awk '/^_status_loginmon_config_enabled\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LIB/cli/cmd_status.sh" >> "$T/fn.sh"
grep -q '^_status_loginmon_config_enabled() {' "$T/fn.sh" || { echo "PRECONDITION: _status_loginmon_config_enabled not found"; exit 2; }
[[ -s "$T/fn.sh" ]] || { echo "PRECONDITION: function not found"; exit 2; }

# Config files that fooled the old grep: ddos has an unrelated *ENABLED=true key,
# geoban's file exists, login's main.conf says enabled.
printf 'DDOS_ENABLED="false"\nDDOS_ICMP_ENABLED="true"\n' > "$T/etc/conf.d/ddos/main.conf"
printf 'GEOBAN_ENABLED="true"\n' > "$T/etc/conf.d/geoban/main.conf"

cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
# nftband active; everything else inactive.
case " $* " in *" is-active "*nftband.service*) exit 0 ;; esac
exit 3
EOF
chmod +x "$T/bin/systemctl"

run() {  # validator-doc feeds-json
    printf '%s' "$1" > "$T/vdoc"; printf '%s' "$2" > "$T/feeds"
    cat > "$T/lib/bin/nftban-core" <<EOF
#!/usr/bin/env bash
[[ "\$*" == "feeds status --json" ]] && cat "$T/feeds"
EOF
    chmod +x "$T/lib/bin/nftban-core"
    env -i PATH="$T/bin:/usr/bin:/bin" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" VDOC="$T/vdoc" NFTBAN_CONFIG_TRACK_DIR="$T/track" \
        "$BASH_BIN" -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        nftban_validator_json_routed() { cat "$VDOC"; [[ -s "$VDOC" ]]; }
        source "$1"; nftban_health_cmd_config' _ "$T/fn.sh" 2>&1
}
row() { awk -v m="$2" '$1==m{$1=""; sub(/^ /,""); print; exit}' <<< "$1"; }

DOC='{"status":"protected","modules":{"ddos":{"config":"disabled"},"portscan":{"config":"enabled"},"loginmon":{"config":"enabled","runtime":"running"},"blacklist":{"geoban":{"state":"idle"},"feeds":{"state":"stale"}}}}'

echo "=== validator document + feeds master=false ==="
out=$(run "$DOC" '{"master":false,"feeds":[]}'); rc=$?
[[ $rc -eq 0 ]] && ok "A0 runs under strict mode (rc 0)" || bad "A0 rc=$rc: $out"
[[ "$(row "$out" ddos)" == "○ OFF"* ]] && ok "A1 ddos OFF from the validator; DDOS_ICMP_ENABLED=true does not make it ON (negative arm)" || bad "A1: $(row "$out" ddos)"
[[ "$(row "$out" portscan)" == "● ON"* ]] && ok "A2 portscan ON from the validator (no config file at all)" || bad "A2: $(row "$out" portscan)"
r=$(row "$out" login)
[[ "$r" == "● ON"*"running"* ]] && ok "A3 login ON (LOGIN_ENABLED absent), served by nftband (running), not the retired login-monitor unit" || bad "A3: $r"
[[ "$(row "$out" geoban)" == "● ON (idle)"* ]] && ok "A4 geoban shows the validator state (idle), not plain ON" || bad "A4: $(row "$out" geoban)"
[[ "$(row "$out" feeds)" == "○ OFF"* ]] && ok "A5 feeds OFF from the master switch (was ON: feeds.conf exists)" || bad "A5: $(row "$out" feeds)"

echo "=== T: is the running config current? ==="
GOOD="All running services have current config"
if ! grep -qF "$GOOD" <<<"$out" && grep -qF 'Not known whether the running services use the current config' <<<"$out"; then
    ok "T1 not tracked: says that it is not known (was: all current)"
else bad "T1: $(tail -n 3 <<<"$out")"; fi
mkdir -p "$T/track"; date +%s > "$T/track/.timestamp"
out=$(run "$DOC" '{"master":false}')
grep -qF "$GOOD" <<<"$out" && ok "T2 load record present, no override file: current" || bad "T2: $out"
echo 'DDOS_ENABLED="true"' > "$T/etc/conf.d/ddos/main.conf.local"
out=$(run "$DOC" '{"master":false}')
grep -qF "Not known whether" <<<"$out" && ok "T3 an override file without a load record: not known (was: current)" || bad "T3: $out"
echo 0000 > "$T/track/main.conf.local.sha256"
out=$(run "$DOC" '{"master":false}')
grep -qF "Config changed on disk" <<<"$out" && ok "T4 the override differs from the load record: changed" || bad "T4: $out"
rm -rf "$T/track"; rm -f "$T/etc/conf.d/ddos/main.conf.local"

echo "=== feeds master=true; geoban enforcing ==="
out=$(run "${DOC/\"idle\"/\"enforcing\"}" '{"master":true}')
[[ "$(row "$out" feeds)" == "● ON"* ]] && ok "B1 feeds ON when master is true" || bad "B1: $(row "$out" feeds)"
[[ "$(row "$out" geoban)" == "● ON "* && "$(row "$out" geoban)" != *"("* ]] && ok "B2 geoban enforcing = ON" || bad "B2: $(row "$out" geoban)"

echo "=== no validator document, no feeds answer: UNKNOWN, never ON/OFF ==="
out=$(run '' ''); rc=$?
[[ $rc -eq 0 ]] && ok "C0 rc 0 without evidence" || bad "C0 rc=$rc"
n=0; for m in portscan ddos geoban feeds; do [[ "$(row "$out" "$m")" == "? UNKNOWN"* ]] && n=$((n + 1)); done
[[ $n -eq 4 ]] && ok "C1 portscan/ddos/geoban/feeds UNKNOWN without a document or master" || bad "C1 $n/4: $out"
out=$(run 'not json' '{"master":"yes"}')
n=0; for m in portscan ddos geoban feeds; do [[ "$(row "$out" "$m")" == "? UNKNOWN"* ]] && n=$((n + 1)); done
[[ $n -eq 4 ]] && ok "C2 unparseable document / non-boolean master: UNKNOWN" || bad "C2 $n/4: $out"

echo "=== A1 review: non-object members, geoban unknown, login reader, columns ==="
out=$(run '{"modules":{"ddos":"x","blacklist":"x"}}' '{"master":true}'); rc=$?
[[ $rc -eq 0 && "$(row "$out" ddos)" == "? UNKNOWN"* && "$(row "$out" geoban)" == "? UNKNOWN"* ]] \
    && ok "D1 non-object .modules.ddos / .modules.blacklist: rc 0, UNKNOWN (no errexit abort)" || bad "D1 rc=$rc: $out"
out=$(run "${DOC/\"idle\"/\"unknown\"}" '{"master":true}')
[[ "$(row "$out" geoban)" == "? UNKNOWN"* ]] && ok "D2 geoban state unknown -> UNKNOWN, not ON (unknown)" || bad "D2: $(row "$out" geoban)"
out=$(run "${DOC/\"idle\"/\"degraded\"}" '{"master":true}')
[[ "$(row "$out" geoban)" == "● ON (degraded)"* ]] && ok "D3 geoban degraded -> ON (degraded)" || bad "D3: $(row "$out" geoban)"
out=$(run '{"modules":{"portscan":{},"blacklist":{}}}' '{"master":true}')
[[ "$(row "$out" portscan)" == "? UNKNOWN"* && "$(row "$out" geoban)" == "? UNKNOWN"* ]] \
    && ok "D4 a document without the module's field -> UNKNOWN, not OFF" || bad "D4: $out"
grep -qE '^MODULE +CONFIGURED +SERVICE ' <<<"$out" && ok "D5 the table separates CONFIGURED from SERVICE" || bad "D5 header"
# login: the status reader (LOGIN_ENABLED, absent = enabled), not the validator document.
out=$(run '' '')
[[ "$(row "$out" login)" == "● ON"* ]] && ok "L1 LOGIN_ENABLED absent -> ON even without a validator document (status rule)" || bad "L1: $(row "$out" login)"
printf 'LOGIN_ENABLED="false"\n' > "$T/etc/conf.d/login/main.conf"
out=$(run "$DOC" '{"master":true}')
[[ "$(row "$out" login)" == "○ OFF"* ]] && ok "L2 LOGIN_ENABLED=false -> OFF although the validator document says enabled" || bad "L2: $(row "$out" login)"
rm -f "$T/etc/conf.d/login/main.conf"
# Columns: the icon sits outside the padded field; SERVICE starts at the same column everywhere.
out=$(run "${DOC/\"idle\"/\"degraded\"}" '{"master":true}')
cols=$(sed 's/●/X/; s/○/X/' <<< "$out" | awk '
    /^MODULE/ { h = index($0, "SERVICE") }
    $1 ~ /^(portscan|ddos|login|geoban|feeds|suricata)$/ { s = substr($0, h, 7); if (s !~ /^(running|stopped|timer)/) bad = bad $1 "[" s "] " }
    END { print h ":" bad }')
[[ "$cols" == "32:" ]] && ok "W1 SERVICE column aligned for every row (incl. ON (degraded))" || bad "W1: $cols"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && echo "ALL PASS"
[[ $FAIL -eq 0 ]]
