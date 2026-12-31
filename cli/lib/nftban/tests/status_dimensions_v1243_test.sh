#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.243: four dimensions in status, health and JSON
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_dimensions_v1243_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-31"
# meta:description="Plan P0-3. Runs the REAL cmd_status.sh and cmd_health.sh with fixture documents: firewall protection, monitoring coverage, configuration integrity and verification freshness. A: a good server. B: one dimension fails and the other three stay the same. C to F: the words of each dimension; without proof never PROTECTED, COMPLETE, CLEAN or FRESH; what is off, quiet or without a detector asks for no action. G: status and health give the same object, old fields and exit codes stay. H: the settings check agrees with config local doctor, prints no value and changes no file; nftband and the feeds are asked once, nft never."
# meta:input="cli/lib/nftban/cli/cmd_status.sh, cli/lib/nftban/cli/cmd_health.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp,grep,sed,jq,sha256sum,touch"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/core/nftban_config_local.sh,cli/lib/nftban/core/nftban_config_schema.sh"
# meta:inventory.binaries="bash,mktemp,grep,sed,jq,sha256sum,touch"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_CACHE_DIR,NFTBAN_RUN_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_dimensions_v1243_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_status.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq not installed" >&2; exit 2; }
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'find "$W" -type d -exec chmod u+rwx {} \; 2>/dev/null; rm -rf "${W:?}"' EXIT
mkdir -p "$W/lib/bin" "$W/data/botscan" "$W/cache/health" "$W/run" "$W/stub"
for d in "$LIB"/*; do [[ "${d##*/}" == bin ]] || ln -s "$d" "$W/lib/${d##*/}"; done
printf '#!/bin/bash\n[[ "$1 $2 $3" == "feeds status --json" ]] || exit 1\necho x >> "%s/core.calls"\ncat "%s/feeds.json"\n' "$W" "$W" > "$W/lib/bin/nftban-core"
printf '#!/bin/bash\ncat "%s/v.json"\nexit "$(cat "%s/v.rc")"\n' "$W" "$W" > "$W/lib/bin/nftban-validate"
printf '#!/bin/sh\necho x >> "%s/nft.calls"\nexit 1\n' "$W" > "$W/stub/nft"
printf '#!/bin/sh\nexit 0\n' > "$W/stub/systemctl"
chmod 0755 "$W/lib/bin/"* "$W/stub/"*
C="$W/etc"

# --- fixtures: a server where everything is on, proven and fresh -------------------------
V_OK='{"schema_version":"1.84.0","status":"protected","timestamp":"@NOW@","service_state":{"nftband":"RUNNING"},"counters_phase":"contract","consistency":{"kernel_vs_validator":"ok"},"modules":{
 "botguard":{"config":"enabled","structural":"present","runtime":"running","effective":"observing"},
 "ddos":{"config":"enabled","structural":"present","effective":"enforcing"},
 "portscan":{"config":"enabled","structural":"present","effective":"observing"},
 "loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},
 "blacklist":{"geoban":{"state":"loaded"}}},"findings":[]}'
F_OK='{"master":true,"worst_state":"fresh","attention":[],"feeds":[{"feed":"a","enabled":true,"state":"fresh","enforcement":"enforced"}]}'
L_OK='{"overall":"COMPLETE","checked":@SEC@,"services":[{"id":"ssh","name":"SSH","result":"MONITORED","installed":"yes"},{"id":"roundcube","name":"Roundcube","result":"MONITORED","installed":"yes"},
 {"id":"vsftpd","name":"vsftpd","result":"NOT_INSTALLED","installed":"no"},{"id":"joomla","name":"Joomla","result":"NOT_SUPPORTED","installed":"unverified"},{"id":"postfix","name":"Postfix","result":"STOPPED","installed":"yes"}]}'
B_OK='true|both|active|OK_NEW_LINES_HARMLESS|184s|3|present|0|false'
good(){
    V=. ; L=. ; F=. ; B="$B_OK"; OFF=0; NOBAN=""; VRC=0
    find "$C" -type d -exec chmod u+rwx {} \; 2>/dev/null; rm -rf "$C"; mkdir -p "$C/conf.d"/{botscan,ddos,portscan,botguard,geoban,login} "$C/whitelist.d"
    printf 'DDOS_ENABLED="true"\nPORTSCAN_ENABLED="true"\n' > "$C/conf.d/ddos/main.conf.local"
    printf '192.0.2.10 # the office (main\n' > "$C/whitelist.d/admin.conf.local"
    echo PROTECTED > "$W/cache/health/health_status.cache"
    echo '{"health_state":"OK_NEW_LINES_HARMLESS","sources":[{"name":"/var/log/a.log","state":"NO_NEW_LINES"}]}' > "$W/data/botscan/runstate.json"
}
# run <bash code>: the code after the real files are loaded, in the strict mode of the CLI. V, L and F are jq
# filters for the good documents ("-" = there is no answer), B the BotScan facts.
run(){
    local now sec; now=$(date -u +%Y-%m-%dT%H:%M:%SZ); sec=$(date +%s)
    if [[ "$V" == - ]]; then : > "$W/v.json"; else jq -c "$V" <<<"${V_OK/@NOW@/$now}" > "$W/v.json"; fi
    if [[ "$L" == - ]]; then : > "$W/login.json"; else jq -c "$L" <<<"${L_OK/@SEC@/$sec}" > "$W/login.json"; fi
    if [[ "$F" == - ]]; then : > "$W/feeds.json"; else jq -c "$F" <<<"$F_OK" > "$W/feeds.json"; fi
    echo "$VRC" > "$W/v.rc"
    env -i PATH="$W/stub:/usr/bin:/bin" HOME="$W" TERM=dumb NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$C" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/data" \
        NFTBAN_LOG_DIR="$W" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_RUN_DIR="$W/run" NFTBAN_PROGRESS_TTY=/nonexistent/tty FX="$W" FX_B="$B" FX_OFF="$OFF" FX_NB="$NOBAN" FX_CODE="$1" \
        bash -c '
        set +e; source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; trap - ERR
        source "$NFTBAN_LIB_DIR/core/nftban_health_checks_modules.sh" >/dev/null 2>&1
        _nftban_health_botscan_facts() { [[ "$FX_B" != - ]] || return 1; printf "%s\n" "$FX_B"; }
        _nftban_health_botscan_web_expected() { return 1; }
        nftban_switched_off() { [[ "$FX_OFF" == 1 ]]; }
        nftban_no_new_bans_reason() { [[ -n "$FX_NB" ]] && echo "$FX_NB"; }
        nftban_module_words() { echo "detecting, bans scanners"; }
        [[ -n "${FX_REAL_IPC:-}" ]] || _status_login_coverage() { echo x >> "$FX/ipc.calls"; [[ -s "$FX/login.json" ]] && cat "$FX/login.json"; }
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        eval "$FX_CODE"' 2>&1
}
dims(){ run '_status_dimensions_from_validator "$(cat "$FX/v.json")"'; }
g(){ jq -r "$2" <<<"$1" 2>/dev/null; }
# is <object> <dimension> <result> <attention> <label> [part of the reason]
is(){
    local r; r=$(g "$1" ".$2 | \"\(.result) \(.attention) \(.reason)\"")
    if [[ "$r" == "$3 $4 "*"${6:-}"* ]]; then ok "$5: $3"; else no "$5" "expected $3 $4 '${6:-}', got '${r:-${1:0:300}}'"; fi
}
FW=firewall_protection; MC=monitoring_coverage; CI=configuration_integrity; VF=verification_freshness

echo "=== A: a good server ==="
good; o=$(dims)
is "$o" $FW PROTECTED false A1; is "$o" $MC COMPLETE false A1 "All 8 services"; is "$o" $CI CLEAN false A1 "The 2 own settings"; is "$o" $VF FRESH false A1 "daily health check now"
[[ "$(g "$o" 'keys_unsorted | join(",")')" == "$FW,$MC,$CI,$VF" ]] && ok "A2 four dimensions, no common word" || no "A2" "$o"
[[ "$(g "$o" '[.[] | .reason | select(test("^[A-Z].*[.]$") | not)] | length')" == 0 ]] && ok "A2 every reason is a sentence" || no "A2 sentence" "$(g "$o" '.[].reason')"
[[ "$(g "$o" ".$CI.in_effect")" == yes ]] && ok "A2 the settings are in effect" || no "A2 in effect"

echo "=== B: one dimension fails, the other three stay the same ==="
# Everything but the ages, which count on between two runs.
rest(){ jq -cS "del(.$2) | del(.[].checks[]?.checked, .[].checks[]?.age_seconds) | if .$VF then .$VF.reason = \"\" else . end" <<<"$1"; }
same(){ if [[ "$(rest "$2" "$1")" == "$(rest "$o" "$1")" && -n "$(rest "$2" "$1")" ]]; then ok "$3: the other three are unchanged"; else no "$3 changed another one" "$(rest "$2" "$1")"; fi; }
V='.status="degraded" | .findings=[{"code":"VAL-CHAIN-001","severity":"error","message":"chain input is missing"}]'
x=$(dims); is "$x" $FW DEGRADED true B1 "chain input is missing"; same $FW "$x" B1
good; L='.services[1].result="NOT_MONITORED" | .services[1].reason="log_unreadable"'
x=$(dims); is "$x" $MC PARTIAL true B2 "7 of 8 services and modules are fully watched. Not watched: Roundcube (log unreadable)."; same $MC "$x" B2
is "$x" $FW PROTECTED false "B2 a good firewall beside a blind log source"
good; echo 'PORTSCAN_ENABLED="maybe"' > "$C/conf.d/portscan/main.conf.local"
x=$(dims); is "$x" $CI INVALID true B3 "PORTSCAN_ENABLED in conf.d/portscan/main.conf.local"; same $CI "$x" B3
good; touch -d '3 days ago' "$W/cache/health/health_status.cache"
x=$(dims); is "$x" $VF STALE true B4 "Too old: daily health check 3 days ago."; same $VF "$x" B4
good; V='.status="down" | .findings=[{"code":"VAL-TABLE-001","severity":"critical","message":"table ip nftban is missing"},{"code":"VAL-CONS-001","severity":"error","message":"ddos: enabled in config but the expected kernel objects are absent"}]'
x=$(dims); is "$x" $FW DOWN true B5 "table ip nftban is missing"; is "$x" $CI CLEAN false "B5 the settings are not blamed for a missing firewall" "Not checked: whether the firewall follows"
is "$x" $VF FRESH false B5; [[ "$(g "$x" ".$MC.result")" != COMPLETE ]] && ok "B5 without rules the modules are not confirmed" || no "B5 coverage"

echo "=== C: firewall protection ==="
good; V=-; x=$(dims); is "$x" $FW UNKNOWN true "C1 no validator document"
[[ "$x" != *PROTECTED* && "$x" != *COMPLETE* && "$x" != *'"FRESH","reason'* ]] && ok "C1 nothing is good without proof" || no "C1" "$x"
for s in unknown nonsense; do good; V=".status=\"$s\""; is "$(dims)" $FW UNKNOWN true "C2 status $s"; done
good; V='.status="unknown"'; is "$(dims)" $VF UNVERIFIED true "C2 a run that could not read the firewall is no fresh check" "Not confirmed: firewall"
good; V='del(.status)'; is "$(dims)" $FW UNKNOWN true "C2 no status"
good; V='.status="idle"'; is "$(dims)" $FW PROTECTED false "C3 idle"
good; V='.status="converging"'; is "$(dims)" $FW PROTECTED false "C3 converging" "still being applied"
good; V='.status="emergency"'; is "$(dims)" $FW DEGRADED true "C3 emergency rules" "public services are closed"
good; NOBAN=update_refused; is "$(dims)" $FW DEGRADED true "C4 NFTBan may not write" "new bans are not applied"
good; OFF=1; V='.status="down" | .service_state.nftband="STOPPED"'; x=$(dims); is "$x" $FW INACTIVE false "C5 switched off" "not a fault"; is "$x" $MC NONE false "C5 switched off"; is "$x" $VF FRESH false "C5 switched off"

echo "=== D: monitoring coverage ==="
good; V='.modules.ddos.effective="idle" | .modules.botguard.effective="idle"'
is "$(dims)" $MC COMPLETE false "D1 a quiet server is no fault" "Nothing seen yet by DDoS, BotGuard: normal"
good; L='.services += [{"id":"mysql","name":"MySQL/MariaDB","result":"NOT_SUPPORTED","installed":"yes"}]'
is "$(dims)" $MC PARTIAL false "D2 no detector is said, no action asked" "NFTBan has no detector for MySQL/MariaDB."
good; L='.services[].result |= (if . == "MONITORED" then "NOT_MONITORED" else . end) | .services[].reason="no_log_found"'
is "$(dims)" $MC PARTIAL true "D3 the same cause is said once" "Not watched: SSH, Roundcube (no log found)."
good; L=-; x=$(dims); is "$x" $MC UNVERIFIED true "D4 nftband without the table" "Not confirmed: login services"; is "$x" $VF UNVERIFIED true "D4 no time of the scan" "Not confirmed: login services"
good; V='.modules.loginmon={"config":"disabled"}'; is "$(dims)" $MC COMPLETE false "D5 login monitoring off" "Login monitoring is switched off."
ALLOFF='.modules.ddos={"config":"disabled"} | .modules.botguard={"config":"disabled"} | .modules.portscan={"config":"disabled"} | .modules.loginmon={"config":"disabled"} | .modules.blacklist.geoban.state="idle"'
good; V="$ALLOFF"; F='.master=false'; B='false|both|inactive|UNKNOWN|-|-|absent|UNKNOWN|UNKNOWN'
x=$(dims); is "$x" $MC NONE false "D6 everything off is no fault" "not a fault"; is "$x" $VF FRESH false "D6 nothing waits for a scan"; is "$x" $FW PROTECTED false "D6 the firewall is not blamed"
good; V="$ALLOFF"' | .modules.loginmon={"config":"enabled","structural":"present","runtime":"running","effective":"idle"}'; F='.master=false'; B='false|both|inactive|UNKNOWN|-|-|absent|UNKNOWN|UNKNOWN'; L='.services[].result="NOT_MONITORED"'
is "$(dims)" $MC NONE true "D7 nothing is read"
good; B=-; is "$(dims)" $MC UNVERIFIED true "D8 BotScan not readable" "Not confirmed: BotScan"
good; V='.service_state.nftband="STOPPED" | .modules.loginmon.runtime="stopped" | .status="degraded"'; L=-; is "$(dims)" $MC PARTIAL true "D9 nftband stopped" "login services (nftband is not running)"

echo "=== E: configuration integrity ==="
c(){ good; printf '%s\n' "$2" > "$C/$1"; dims; }
is "$(c conf.d/login/main.conf.local 'LOGIN_ENABLED="true')" $CI INVALID true "E1 syntax error" "Syntax error in conf.d/login/main.conf.local"
is "$(c nftban.conf.local 'NFTBAN_NO_SUCH_KEY="secret-value"')" $CI REVIEW false "E2 not known: no fault" "NFTBAN_NO_SUCH_KEY in nftban.conf.local"
[[ "$(c nftban.conf.local 'NFTBAN_NO_SUCH_KEY="secret-value"')" != *secret-value* ]] && ok "E2 no value is printed" || no "E2 a value is printed"
is "$(c conf.d/login/main.conf.local 'LOGIN_MODE="auto"')" $CI CLEAN false "E3 an old setting that is kept is no finding"
is "$(c conf.d/login/main.conf.local 'LOGIN_ENABLED=""')" $CI CLEAN false "E3 an empty value is not judged"
is "$(c conf.d/login/main.conf.local 'LOGIN_ENABLED="$OTHER"')" $CI CLEAN false "E3 a value from another setting is not judged"
good; mkdir -p "$C/conf.d/rbl"; echo 'a|b|' > "$C/conf.d/rbl/registry.conf"; echo 'c|d|' > "$C/conf.d/rbl/registry.conf.local"
is "$(dims)" $CI CLEAN false "E4 a list in a format of its own is no fault"
good; mkdir -p "$C/conf.d/panels/directadmin"; echo 'NFTBAN_DA_CUSTOM_TCP_IN="8443"' > "$C/conf.d/panels/directadmin/main.conf.local"
is "$(dims)" $CI REVIEW true "E5 a port setting that is not applied" "NFTBAN_DA_CUSTOM_TCP_IN"
good; V='.status="degraded" | .consistency.kernel_vs_validator="mismatch" | .findings=[{"code":"VAL-CONS-001","severity":"error","message":"ddos: enabled in config but the expected kernel objects are absent"}]'
x=$(dims); is "$x" $CI REVIEW true "E6 not in effect" "not in the firewall as expected: ddos."; [[ "$(g "$x" ".$CI.in_effect")" == no ]] && ok "E6 in_effect no" || no "E6 in_effect"
good; V='.consistency.kernel_vs_validator="unknown"'; x=$(dims); is "$x" $CI CLEAN false "E7 effect not known is said" "Not checked: whether"; [[ "$(g "$x" ".$CI.in_effect")" == unverified ]] && ok "E7 in_effect unverified" || no "E7 in_effect"
good; rm -f "$C/conf.d/ddos/main.conf.local"; is "$(dims)" $CI CLEAN false "E8 no own settings" "No own settings"
good; rm -rf "$C"; is "$(dims)" $CI UNVERIFIED true "E9 no settings folder"
if (( EUID != 0 )); then
    good; chmod 000 "$C/conf.d/ddos/main.conf.local"; is "$(dims)" $CI UNVERIFIED true "E10 a file that may not be read" "may not read conf.d/ddos/main.conf.local"
    good; chmod 000 "$C/conf.d/ddos"; is "$(dims)" $CI UNVERIFIED true "E10 a folder that may not be read" "may not read conf.d/ddos/"
else echo "  skip E10 (root reads every file)"; fi

echo "=== F: verification freshness ==="
good; rm -f "$W/cache/health/health_status.cache"; is "$(dims)" $VF UNVERIFIED false "F1 no daily check yet: said, no alarm" "Not confirmed: daily health check"
good; B='true|both|active|OK_NEW_LINES_HARMLESS|90000s|3|present|0|false'; is "$(dims)" $VF STALE true "F2 old scan" "Too old: web logs 25 h ago"
good; B='true|both|active|OK_NEW_LINES_HARMLESS|-|3|present|0|false'; is "$(dims)" $VF UNVERIFIED true "F2 scan without a time"
good; V='.timestamp="2020-01-01T00:00:00Z"'; is "$(dims)" $VF STALE true "F3 old validator document" "Too old: firewall"
good; V='.timestamp="yesterday"'; is "$(dims)" $VF UNVERIFIED true "F3 validator document without a time"
good; L='.checked -= 3600'; is "$(dims)" $VF STALE true "F4 nftband looks no more" "login services 60 min ago"
good; L='.checked += 86400'; is "$(dims)" $VF UNVERIFIED true "F4 a time in the future is no proof"

echo "=== G: status and health, text and JSON ==="
good; h=$(run 'nftban_health_cmd_truth true true'); rc=$?
[[ $rc == 0 && "$(rest "$(g "$h" .dimensions)" none)" == "$(rest "$(dims)" none)" ]] && ok "G1 health --json has the same object" || no "G1" "rc=$rc $h"
[[ "$(g "$h" 'keys_unsorted | join(",")')" == "schema_version,status,service_state,modules,consistency,counters_phase,findings,dimensions" ]] && ok "G1 the old fields stay" || no "G1 fields" "$(g "$h" 'keys_unsorted|join(",")')"
[[ "$(g "$h" .schema_version)/$(g "$h" .status)" == 1.85.0/protected ]] && ok "G1 schema 1.85.0, status word as before" || no "G1 schema" "$(g "$h" .schema_version)"
L='.services[1].result="NOT_MONITORED"'; echo 'PORTSCAN_ENABLED="maybe"' > "$C/conf.d/portscan/main.conf.local"
h=$(run 'nftban_health_cmd_truth true true'); rc=$?; [[ $rc == 0 && "$(g "$h" .status)" == protected ]] && ok "G2 another dimension changes neither exit code nor status" || no "G2" "rc=$rc"
t=$(run 'nftban_health_cmd_truth false false')
grep -q '^  1. Firewall protection\.* PROTECTED — ' <<<"$t" && grep -q '^  2. Monitoring coverage\.* PARTIAL — ' <<<"$t" && grep -q '^  3. Configuration integrity\.* INVALID (1) — ' <<<"$t" && grep -q '^  4. Verification freshness\.* FRESH — ' <<<"$t" && ok "G3 health: four rows" || no "G3" "$t"
good; V=-; VRC=3; h=$(run 'nftban_health_cmd_truth true true'); rc=$?
[[ $rc == 2 && "$(g "$h" '"\(.status) \(.truth) \(.dimensions.firewall_protection.result)"')" == "down failed UNKNOWN" ]] && ok "G4 validator failed: old answer and exit code stay, the dimension says UNKNOWN" || no "G4" "rc=$rc $h"
SECT='for f in $(compgen -A function _status_section_); do eval "$f() { echo \"@$f\"; }"; done; nftban_banner() { :; }; _status_package_consistency() { echo "CONSISTENT|-|-"; }; _NFTBAN_VALIDATOR_CACHE=$(cat "$FX/v.json")'
good; L='.services[1].result="NOT_MONITORED"'; t=$(run "$SECT; output_terminal 0"); rc=$?
[[ $rc == 0 && "${t%%@_status_section_system*}" == *"Monitoring coverage..... PARTIAL"* ]] && ok "G5 status: the rows come before the details, exit code 0" || no "G5" "rc=$rc $t"
[[ "$(grep -c '^@_status_section_' <<<"$t")" == "$(grep -cE '^    _status_section_' "$LIB/cli/cmd_status.sh")" ]] && ok "G5 every section is still there" || no "G5 sections" "$(grep -c '^@_status_section_' <<<"$t")"
good; j=$(run "$SECT; nftban_health_check_all() { return 0; }; output_json"); rc=$?
[[ $rc == 0 && "$(rest "$(g "$j" .dimensions)" none)" == "$(rest "$(dims)" none)" ]] && ok "G6 status --json has the same object" || no "G6" "rc=$rc ${j:0:600}"
[[ "$(g "$j" '[.status, (.verdict | length > 0), (.module_coverage.modules | length)] | join(",")')" == PROTECTED,true,6 ]] && ok "G6 the old fields stay" || no "G6 fields" "$(g "$j" '[.status,.verdict]')"
t=$(run '_status_dimensions_text ""'); grep -q 'not known' <<<"$t" && ok "G7 no object: said, not hidden" || no "G7" "$t"

echo "=== H: the settings check and the cost ==="
good; cat > "$C/nftban.conf.local" <<'E'
BOTSCAN_ENABLED="yes"
DDOS_ENABLED="2"
NFTBAN_NO_SUCH_KEY=1
NFTBAN_LOG_DIR="relative/path"
FEED_TEST_URL="https://example.com/list.txt"
FEED_TEST_NOTHING="x"
E
jq -r '[.properties | to_entries[] | select(.value.deprecated | not)] | (map(select(.value["$ref"] == "#/definitions/positive_integer")) | .[0].key + "=\"-5\"", .[1].key + "=\"abc\"", .[2].key + "=\"7\""),
    (map(select(.value.enum and (.value.invalid_level | not))) | .[0].key + "=\"sometimes\"")' "$LIB/data/config-schema.json" >> "$C/nftban.conf.local"
before=$(find "$C" -type f -exec sha256sum {} + | sort)
S='source "$NFTBAN_LIB_DIR/core/nftban_config_schema.sh"; source "$NFTBAN_LIB_DIR/core/nftban_config_local.sh";'
a=$(run "$S nftban_config_local_summary" | jq -r '(.invalid[] | "BAD_VALUE " + .key), (.review[] | "REVIEW " + .key)' | sort)
b=$(run "$S nftban_cmd_config_local_doctor --json || true" | jq -r '.[] | select(.path | endswith("nftban.conf.local")) | .keys[] | select(.class != "OK") | (if .class == "BAD_VALUE" then "BAD_VALUE " else "REVIEW " end) + .key' | sort)
[[ -n "$a" && "$a" == "$b" ]] && ok "H1 the same findings as config local doctor ($(wc -l <<<"$a"))" || no "H1" "summary: $a; doctor: $b"
[[ "$before" == "$(find "$C" -type f -exec sha256sum {} + | sort)" ]] && ok "H2 no setting was changed" || no "H2 a setting was changed"
good; rm -f "$W"/{core,nft,ipc}.calls; dims >/dev/null
[[ "$(wc -l < "$W/core.calls")/$(wc -l < "$W/ipc.calls")" == 1/1 && ! -e "$W/nft.calls" ]] && ok "H3 feeds once, nftband once, nft never" || no "H3" "$(wc -l "$W"/*.calls)"
if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$W/run/nftband.sock"
    printf '#!/bin/bash\necho x >> "%s/socat.calls"\nprintf "{\\"data\\":[{\\"name\\":\\"loginmon\\",\\"extra\\":{\\"coverage\\":{\\"checked\\":1}}}]}"\n' "$W" > "$W/stub/socat"; chmod 0755 "$W/stub/socat"
    q(){ run 'unset -f _status_login_coverage; FX_REAL_IPC=1; source <(sed -n "/^_status_login_coverage() {/,/^}/p" "$NFTBAN_LIB_DIR/cli/cmd_status.sh"); _NFTBAN_VALIDATOR_CACHE=$(cat "$FX/v.json"); _status_login_coverage || echo none'; }
    good; [[ "$(q)" == '{"checked":1}' ]] && ok "H4 the table is read from nftband" || no "H4" "$(q)"
    rm -f "$W/socat.calls"; V='.service_state.nftband="STOPPED"'; [[ "$(q)" == none && ! -e "$W/socat.calls" ]] && ok "H4 a stopped nftband is not asked (the socket would start it)" || no "H4 stopped" "$(q)"
else echo "  skip H4 (no python3)"; fi

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
