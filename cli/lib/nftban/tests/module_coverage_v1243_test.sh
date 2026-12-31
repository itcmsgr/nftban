#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.243: what is confirmed for each protection module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="module_coverage_v1243_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-31"
# meta:description="Plan P0-2. Runs the REAL cmd_status.sh (strict mode, IFS of the CLI) with fixture documents: the module_coverage object of status --json and its text block for BotScan, PortScan, DDoS, BotGuard, GeoBan and Feeds. C: each result with its proof. N: without proof, with an unreadable document, a stopped service, an old scan or a firewall that was not read, no module is MONITORED. Q: a module that is off, or on with nothing selected, is no fault. R: the feeds answer is read once per run, the table asks nft nothing and changes no file. G: every core module of internal/validator/types.go has a row."
# meta:input="cli/lib/nftban/cli/cmd_status.sh, internal/validator/types.go (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp,grep,sed,jq,sha256sum"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh"
# meta:inventory.binaries="bash,mktemp,grep,sed,jq,sha256sum"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="module_coverage_v1243_test"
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
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/lib/bin" "$W/etc/conf.d"/{botscan,ddos,portscan,botguard,geoban} "$W/data/botscan" "$W/stub"
for d in "$LIB"/*; do [[ "${d##*/}" == bin ]] || ln -s "$d" "$W/lib/${d##*/}"; done
printf '#!/bin/bash\n[[ "$1 $2 $3" == "feeds status --json" ]] || exit 1\necho x >> "%s/core.calls"\ncat "%s/feeds.json"\n' "$W" "$W" > "$W/lib/bin/nftban-core"
printf '#!/bin/sh\necho x >> "%s/nft.calls"\nexit 1\n' "$W" > "$W/stub/nft"
printf '#!/bin/sh\nexit 0\n' > "$W/stub/systemctl"
chmod 0755 "$W/lib/bin/nftban-core" "$W/stub/nft" "$W/stub/systemctl"

# --- fixtures: a server where everything is on and proven --------------------------------
V_OK='{"status":"protected","service_state":{"nftband":"RUNNING"},"modules":{
 "botguard":{"config":"enabled","structural":"present","runtime":"running","effective":"observing"},
 "ddos":{"config":"enabled","structural":"present","effective":"enforcing"},
 "portscan":{"config":"enabled","structural":"present","effective":"observing"},
 "loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},
 "blacklist":{"geoban":{"state":"loaded"}}},"findings":[]}'
F_OK='{"master":true,"worst_state":"fresh","attention":[],"feeds":[{"feed":"a","enabled":true,"state":"fresh","enforcement":"enforced"},{"feed":"b","enabled":true,"state":"fresh","enforcement":"enforced"},{"feed":"c","enabled":false,"state":"disabled","enforcement":"not_enforced"}]}'
R_OK='{"health_state":"OK_NEW_LINES_HARMLESS","sources":[{"name":"/var/log/a.log","state":"HARMLESS_ONLY"},{"name":"/var/log/b.log","state":"NO_NEW_LINES"}]}'
B_OK='true|both|active|OK_NEW_LINES_HARMLESS|184s|3|present|0|false'

# cov <validator filter> <feeds filter|-> <record filter|-> <facts|-> [json|text|calls]: the table for the
# good server after the jq filters ("-" = that source gives no answer).
cov(){
    local v="" t="${5:-json}"
    [[ "$1" == - ]] || v=$(jq -c "$1" <<<"$V_OK")
    if [[ "$2" == - ]]; then echo "no json" > "$W/feeds.json"; else jq -c "$2" <<<"$F_OK" > "$W/feeds.json"; fi
    if [[ "$3" == - ]]; then echo "{broken" > "$W/data/botscan/runstate.json"; else jq -c "$3" <<<"$R_OK" > "$W/data/botscan/runstate.json"; fi
    env -i PATH="$W/stub:/usr/bin:/bin" NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_STATE_DIR="$W/data" NFTBAN_LOG_DIR="$W" NFTBAN_CACHE_DIR="$W" NFTBAN_RUN_DIR="$W" FX_V="$v" FX_B="$4" FX_T="$t" FX_OFF="${FX_OFF:-0}" \
        bash -c '
        set +e; source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" >/dev/null 2>&1; trap - ERR
        source "$NFTBAN_LIB_DIR/core/nftban_health_checks_modules.sh" >/dev/null 2>&1
        _nftban_health_botscan_facts() { [[ "$FX_B" != - ]] || return 1; printf "%s\n" "$FX_B"; }
        _nftban_health_botscan_web_expected() { echo "web server found: apache"; }
        nftban_switched_off() { [[ "$FX_OFF" == 1 ]]; }
        nftban_module_words() { echo "detecting, bans scanners"; }
        _NFTBAN_VALIDATOR_CACHE="$FX_V"
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        main() {
            local _STATUS_FEEDS_JSON _STATUS_BOTSCAN_FACTS _STATUS_BOTSCAN_RUN l
            _status_verdict_prefetch
            l="$({ _status_verdict_validator_lines "$_NFTBAN_VALIDATOR_CACHE"; _status_verdict_feeds_line "$_NFTBAN_VALIDATOR_CACHE"; _status_verdict_botscan_line; } | _status_verdict_switched_off)"
            if [[ "$FX_T" == text ]]; then _status_section_coverage "$l"; else _status_module_coverage "$l" json; fi
        }
        main' 2>&1
}
f(){ jq -r --arg m "$2" --arg k "$3" '.modules[] | select(.id == $m) | .[$k]' <<<"$1" 2>/dev/null; }
# is <document> <module> <result> <label> [part of the reason]
is(){
    local r w; r=$(f "$1" "$2" result); w=$(f "$1" "$2" reason)
    if [[ "$r" == "$3" && "$w" == *"${5:-}"* ]]; then ok "$4: $2 $r"; else no "$4: $2" "expected $3 '${5:-}', got '$r' '$w' ${1:0:200}"; fi
}

echo "=== C: confirmed, with its proof ==="
o=$(cov . . . "$B_OK")
for m in botscan portscan ddos botguard geoban feeds; do is "$o" "$m" MONITORED "C1 all proven"; done
is "$o" botscan MONITORED "C1 the logs are counted" "read all 2 web logs"
is "$o" feeds MONITORED "C1 only selected lists are counted" "all 2 selected lists"
[[ "$(jq -c '[.modules[] | keys | length] | unique' <<<"$o")" == "[16]" ]] && ok "C1 every row has the same 16 fields" || no "C1 fields" "$(jq -c '[.modules[]|keys|length]' <<<"$o")"
[[ "$(jq -r '[.modules[] | .evidence, .reason | select(. == "" or . == null)] | length' <<<"$o")" == 0 ]] && ok "C1 every row has a reason and its evidence" || no "C1 empty reason or evidence"
[[ "$(jq -r '[.modules[] | .reason | select(test("[.]$") | not)] | length' <<<"$o")" == 0 ]] && ok "C1 every reason is a sentence" || no "C1 sentence"
[[ "$(f "$o" portscan enforcement_enabled)" == yes ]] && ok "C1 PortScan bans" || no "C1 PortScan enforcement"
o=$(cov '.status="degraded"' '.feeds[1].enforcement="pending_sync"' '.sources[1].state="UNREADABLE" | .health_state="DEGRADED_SOURCE_UNREADABLE"' 'true|alert|active|DEGRADED_SOURCE_UNREADABLE|60s|3|present|0|false')
is "$o" feeds PARTIAL "C2 one list waits" "1 of 2"
is "$o" botscan PARTIAL "C2 one log unread" "read 1 of 2 web logs completely"
[[ "$(f "$o" botscan alert_only)/$(f "$o" botscan enforcement_enabled)" == yes/no ]] && ok "C2 alert only is said" || no "C2 alert only"
is "$o" ddos MONITORED "C2 a degraded firewall was read"

echo "=== N: no proof is never MONITORED ==="
o=$(cov - - - -)
for m in botscan portscan ddos botguard geoban feeds; do is "$o" "$m" UNVERIFIED "N1 nothing readable"; done
o=$(cov '.modules.ddos.effective="idle" | .modules.portscan.effective="idle" | .modules.botguard.effective="idle" | .modules.blacklist.geoban.state="primed"' . . "$B_OK")
for m in portscan ddos botguard geoban; do is "$o" "$m" UNVERIFIED "N2 on, but nothing seen"; done
o=$(cov 'del(.modules.ddos.effective) | .service_state.nftband="STOPPED" | .modules.botguard.runtime="stopped" | .modules.blacklist.geoban.state="degraded"' . . "$B_OK")
is "$o" ddos UNVERIFIED "N3 counters not found"; is "$o" portscan UNVERIFIED "N3 nftband stopped" "nftband"
is "$o" botguard NOT_MONITORED "N3 nftband stopped"; is "$o" geoban UNVERIFIED "N3 country files not usable"
for s in down unknown; do
    o=$(cov ".status=\"$s\"" . . "$B_OK")
    [[ "$(jq -r '[.modules[] | select(.id != "botscan" and .result == "MONITORED")] | length' <<<"$o")" == 0 ]] && ok "N4 firewall $s: no firewall module is MONITORED" || no "N4 firewall $s"
done
o=$(cov '.findings=[{"code":"VAL-BOOT-001","severity":"error","message":"missing"}]' . . "$B_OK")
is "$o" geoban UNVERIFIED "N5 lists not complete after a start"; is "$o" feeds UNVERIFIED "N5 lists not complete after a start"
o=$(cov '.modules.ddos.structural="missing" | .modules.portscan.structural="missing" | .modules.botguard.structural="missing" | .findings=[{"code":"VAL-FEEDS-001","severity":"error","message":"Feeds are enabled but the kernel blacklist set is empty"}]' . . "$B_OK")
for m in portscan ddos botguard feeds; do is "$o" "$m" NOT_MONITORED "N6 not in the firewall"; done
p(){ cov ".findings=[{\"code\":\"$1\",\"severity\":\"warn\",\"message\":\"$2\"}]" . . "$B_OK"; }
is "$(p VAL-PORTSCAN-001 'detection | fails')" portscan NOT_MONITORED "N7 runs fail" "detection   fails."
is "$(p VAL-PORTSCAN-002 'bans are refused')" portscan PARTIAL "N7 bans refused"
is "$(p VAL-PORTSCAN-003 'runs UNKNOWN')" portscan UNVERIFIED "N7 runs unknown"
is "$(p VAL-BOTGUARD-001 'not running')" botguard NOT_MONITORED "N7 BotGuard does not run"
is "$(p VAL-FEEDS-001 'Feeds: only 1 of 9 stored IPv4 feed entries are in the kernel')" feeds PARTIAL "N7 part of the lists"
is "$(p VAL-FEEDS-002 'sets could not be read')" feeds UNVERIFIED "N7 lists not readable"
b(){ cov . . "${2:-.}" "$1"; }
is "$(b 'true|both|active|OK_NEW_LINES_HARMLESS|90000s|3|present|0|false')" botscan NOT_MONITORED "N8 old scan" "25 h"
is "$(b 'true|both|active|DEGRADED_BUDGET_HIT|90000s|3|present|0|false')" botscan NOT_MONITORED "N8 old and incomplete scan"
is "$(b 'true|both|active|OK_NEW_LINES_HARMLESS|-|3|present|0|false')" botscan UNVERIFIED "N8 scan without a time"
is "$(b 'true|both|inactive|OK_NEW_LINES_HARMLESS|60s|3|present|0|false')" botscan NOT_MONITORED "N8 timer stopped" "timer"
is "$(b 'true|both|active|ERROR_RUNTIME_FAILURE|60s|3|present|0|false')" botscan NOT_MONITORED "N8 scan failed"
is "$(b 'true|both|active|NO_INPUT_DISCOVERED|60s|3|present|0|false')" botscan NOT_MONITORED "N8 no log found"
is "$(b 'true|both|active|NO_INPUT_DISCOVERED|60s|3|present|0|false' '.sources=[]')" botscan NOT_MONITORED "N8 no log beside a web server" "although this server has a web server (apache)"
is "$(b 'true|both|active|NEW_WORD|60s|3|present|0|false')" botscan UNVERIFIED "N8 unknown state word"
is "$(b 'true|both|active|OK_NEW_LINES_HARMLESS|60s|3|present/BACKPRESSURED@120%|0|false')" botscan PARTIAL "N8 buffer full"
is "$(b 'true|both|active|DEGRADED_SOURCE_UNREADABLE|60s|3|present|0|false' '.sources[].state="UNREADABLE"')" botscan NOT_MONITORED "N8 no log readable" "none of the 2"
is "$(b 'true|both|active|DEGRADED_INPUT_BLIND|60s|3|present|0|false' '.sources=[]')" botscan UNVERIFIED "N8 no list of logs"
o=$(b 'true|both|active|OK_NEW_LINES_HARMLESS|60s|3|present|4|false'); is "$o" botscan PARTIAL "N9 bans do not arrive" "do not reach the firewall"
[[ "$(f "$o" botscan enforcement_enabled)" == no ]] && ok "N9 no enforcement" || no "N9 enforcement"
o=$(b 'true|both|active|OK_NEW_LINES_HARMLESS|60s|3|present|UNKNOWN|UNKNOWN'); [[ "$(f "$o" botscan enforcement_enabled)" == unverified ]] && ok "N9 hand-over not known: enforcement unverified" || no "N9 unknown hand-over"
is "$(b 'true|invalid|active|OK_NEW_LINES_HARMLESS|60s|3|present|0|false')" botscan PARTIAL "N9 invalid action" "bans nobody"

echo "=== Q: off, or nothing selected, is no fault ==="
printf 'DDOS_ENABLED="false"\n' > "$W/etc/conf.d/ddos/main.conf.local"
printf 'HTTP_BOTGUARD_ENABLED="false"\n' > "$W/etc/conf.d/botguard/main.conf"
printf 'PORTSCAN_ENABLED="maybe"\n' > "$W/etc/conf.d/portscan/main.conf.local"
printf 'BOTSCAN_ENABLED="false"\n' > "$W/etc/conf.d/botscan/main.conf.local"
printf 'NFTBAN_FEEDS_ENABLED="false"\n' > "$W/etc/nftban.conf.local"
before=$(find "$W/etc" -type f -exec sha256sum {} + | sort)
OFFV='.modules.ddos={"config":"disabled"} | .modules.botguard={"config":"disabled"} | .modules.portscan={"config":"disabled"} | .modules.blacklist.geoban.state="idle"'
o=$(cov "$OFFV" '.master=false' . 'false|both|inactive|UNKNOWN|-|-|absent|UNKNOWN|UNKNOWN')
for m in ddos botguard feeds botscan; do is "$o" "$m" DISABLED "Q1 off"; done
for m in ddos feeds botscan; do [[ "$(f "$o" "$m" disabled_by_administrator)" == yes ]] && ok "Q1 $m: off in a file of the administrator" || no "Q1 $m administrator" "$(f "$o" "$m" disabled_by_administrator)"; done
[[ "$(f "$o" botguard disabled_by_administrator)" == unverified ]] && ok "Q1 off in the shipped file: who chose it is not claimed" || no "Q1 shipped default"
[[ "$(f "$o" ddos evidence)" == "setting DDOS_ENABLED in $W/etc/conf.d/ddos/main.conf.local" ]] && ok "Q1 the setting and its file are named" || no "Q1 evidence" "$(f "$o" ddos evidence)"
is "$o" portscan NOT_MONITORED "Q2 a value that is not valid is said" "PORTSCAN_ENABLED is not valid"
is "$o" geoban NOT_CONFIGURED "Q3 no country selected" "not a fault"
is "$(cov . '.feeds[].enabled=false' . "$B_OK")" feeds NOT_CONFIGURED "Q3 no list selected" "not a fault"
o=$(FX_OFF=1 cov . . . "$B_OK"); [[ "$(jq -r '[.modules[].result] | unique | join(",")' <<<"$o")" == STOPPED ]] && ok "Q4 NFTBan off: every module STOPPED" || no "Q4" "$o"
[[ "$before" == "$(find "$W/etc" -type f -exec sha256sum {} + | sort)" ]] && ok "Q5 no setting was changed" || no "Q5 a setting was changed"

echo "=== T: the text ==="
t=$(cov "$OFFV" . . "$B_OK" text)
grep -qE '^    BotScan   confirmed      The last scan, 3 min ago, read all 2 web logs\. \[record of the last scan\]$' <<<"$t" && ok "T1 confirmed" || no "T1" "$t"
grep -qE '^    GeoBan    not set up     No country is selected' <<<"$t" && ok "T1 not set up" || no "T1 not set up" "$t"
grep -qE '^    DDoS      switched off ' <<<"$t" && ok "T1 switched off" || no "T1 switched off" "$t"
[[ "$(grep -cE '^    [A-Z]' <<<"$t")" == 6 ]] && ok "T1 six rows" || no "T1 rows" "$t"
[[ "$(FX_OFF=1 cov . . . "$B_OK" text | grep -c 'NFTBan is switched off')" == 1 ]] && ok "T2 NFTBan off: said once" || no "T2"

echo "=== R: cost ==="
rm -f "$W/core.calls" "$W/nft.calls"; cov . . . "$B_OK" >/dev/null
[[ "$(wc -l < "$W/core.calls")" == 1 ]] && ok "R1 the feeds answer is read once" || no "R1" "$(wc -l < "$W/core.calls") reads"
[[ ! -e "$W/nft.calls" ]] && ok "R2 nft is not asked" || no "R2 nft was asked"

echo "=== G: every core module has a row ==="
o=$(cov . . . "$B_OK")
mods=$(sed -n '/^var ModuleClassification/,/^}/s/^[[:space:]]*"\([a-z]*\)":[[:space:]]*ModuleCoreModule.*/\1/p' "$REPO/internal/validator/types.go")
[[ -n "$mods" ]] || no "G1 the list of modules could not be read"
for m in $mods; do
    [[ "$m" != loginmon ]] || continue   # the login services have their own table (internal/loginmon/coverage.go)
    [[ -n "$(f "$o" "$m" result)" ]] && ok "G1 $m has a row" || no "G1 $m has no row"
done
[[ -z "$(f "$o" testmodule result)" ]] && ok "G2 a module without a row is found missing" || no "G2"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
