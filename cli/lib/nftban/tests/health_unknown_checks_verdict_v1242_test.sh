#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: a check without a result is counted and is not reported as ok
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_unknown_checks_verdict_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_unknown_checks_verdict_v1242_test"
# meta:ta.owner="health"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-HEALTH-JSON-OVERALL-OK-WHILE-CHECKS-ARE-UNKNOWN. overall_status of nftban health diagnostics --json came from errors and warnings only, so it said ok while a protection in use was not checked. Runs the REAL nftban_health_check_all, json, brief, summary and nagios renderers and the REAL limiter and BotScan checks; the other checks are stubs. N: a new, healthy server (first BotScan run pending; no web server) stays ok and shows the expected unknown. U: a check of a protection in use without a result gives unknown, named. M: errors and warnings keep their word. E: the exit codes are the ones of v1.241 in every case. L: the limiter check says UNKNOWN with the reason when nft or python3 is not installed. Sandbox only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/core/nftban_health_render.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/lib/bin" "$W/stubs" "$W/etc/conf.d/botscan" "$W/data/botscan" "$W/data/state" "$W/state" "$W/log" "$W/cache"
cp -r "$LIB/core" "$LIB/cli" "$LIB/lib" "$LIB/helpers" "$W/lib/"
# The machine that runs this test may have a web server: the detection answers from the fixture.
{ echo 'nftban_http_detect_stack() { echo ""; }'; echo 'nftban_http_detect_panel() { echo ""; }'; } >> "$W/lib/lib/nftban_http_logs.sh"
printf '#!/bin/sh\necho "{}"\n' > "$W/lib/bin/nftban-validate"
cat > "$W/stubs/systemctl" <<'EOF'
#!/bin/sh
case "$*" in *is-failed*) exit 1 ;; *ActiveEnterTimestampMonotonic*) cat "$HOME/since" ;; *is-active*) echo active ;; esac
exit 0
EOF
printf '#!/bin/sh\nexit 1\n' > "$W/stubs/nft"; chmod 755 "$W/stubs/"* "$W/lib/bin/nftban-validate"
printf '100000.00 1.00\n' > "$W/uptime"
printf '{"batch_handoff_errors":0,"batch_consumer_stale_backlog":false}\n' > "$W/data/state/botscan_consumer_status.json"
# Args: BOTSCAN(off|pending|noweb) STUBS(shell text that replaces checks). Sets J (json) and the lines B S N, each with rc.
observe() {
    printf 'BOTSCAN_ENABLED=%s\nBOTSCAN_ACTION_MODE=both\n' "$([[ "$1" == off ]] && echo false || echo true)" > "$W/etc/conf.d/botscan/main.conf"
    rm -f "$W/data/botscan/runstate.json"; echo 99880000000 > "$W/since"   # timer started 120 s ago
    if [[ "$1" == noweb ]]; then
        printf '{"health_state":"NO_INPUT_DISCOVERED","last_run_ts":%s}\n' "$(( $(date +%s) - 60 ))" > "$W/data/botscan/runstate.json"; echo 10000000000 > "$W/since"
    fi
    env -i HOME="$W" PATH="$W/stubs:/usr/bin:/bin" NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_STATE_DIR="$W/state" NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_PROC_UPTIME="$W/uptime" \
        OUT="$W/out" STUBS="$2" timeout 60 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health_core.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        while IFS=" " read -r _ _ f; do
            case "$f" in nftban_health_check_all|nftban_health_check_botscan) ;; nftban_health_check_*) eval "$f() { return 0; }" ;; esac
        done < <(declare -F)
        nftban_health_check_binaries() { NFTBAN_HEALTH_RESULTS[binaries]=0; return 0; }
        eval "$STUBS"
        mkdir -p "$OUT"
        for c in json brief summary nagios; do rc=0; "nftban_health_cmd_$c" > "$OUT/$c" 2>/dev/null || rc=$?; echo "$rc" > "$OUT/$c.rc"; done
        nftban_health_cmd_check --quiet --cache-status >/dev/null 2>&1' >/dev/null 2>&1 </dev/null || true
    J="$(jq -c '[.overall_status, .exit_code, .summary.errors, .summary.warnings, .summary.unknown, .summary.unknown_expected, (.summary.not_checked // [] | join(","))]' "$W/out/json" 2>&1)"
    B="$(cat "$W/out/brief")"; S="$(cat "$W/out/summary")"; N="$(cat "$W/out/nagios")"; C="$(cat "$W/cache/health/health_status.cache" 2>/dev/null)"
    R="$(cat "$W/out/json.rc" "$W/out/brief.rc" "$W/out/summary.rc" "$W/out/nagios.rc" | tr -d '\n')"
}
# Args: LABEL JSON BRIEF-prefix SUMMARY-prefix NAGIOS-prefix RECORDED RCS(json brief summary nagios)
want() {
    [[ "$J" == "$2" && "$B" == "$3"* && "$S" == "$4"* && "$N" == "$5"* && "$C" == "$6" && "$R" == "$7" ]] && ok "$1: $J" \
        || bad "$1: json=$J brief='$B' summary='$S' nagios='$N' recorded=$C rc=$R"
}
unk='nftban_health_check_forward_egress() { NFTBAN_HEALTH_RESULTS[forward_egress]=6; NFTBAN_HEALTH_ISSUES[forward_egress]="UNKNOWN: x"; return 0; };'
warn='nftban_health_check_config() { NFTBAN_HEALTH_RESULTS[config]=1; return 1; };'
err='nftban_health_check_config() { NFTBAN_HEALTH_RESULTS[config]=2; return 2; };'

echo "=== N: a new, healthy server ==="
observe off "";      want "N1 no unknown" '["ok",0,0,0,0,0,""]' "OK | 2 checks passed | 0 info" "Health: OK" "OK - " PROTECTED 0000
observe pending "";    want "N2 first scan pending" '["ok",0,0,0,1,1,""]' "OK | 1 checks passed | 0 info, 1 without a result" "Health: OK" "OK - NFTBan: 1 checks passed, 1 without a result" PROTECTED 0000
observe noweb "";       want "N3 no web server" '["ok",0,0,0,1,1,""]' "OK | " "Health: OK" "OK - " PROTECTED 0000
echo "=== U: a protection in use was not checked ==="
observe off "$unk";  want "U1 not checked" '["unknown",0,0,0,1,0,"forward_egress"]' "UNKNOWN | 2 checks passed | 0 info, not checked: forward_egress" "Health: UNKNOWN (1 not checked: forward_egress)" "UNKNOWN - NFTBan: 2 checks passed, not checked: forward_egress" UNKNOWN 0000
observe pending "$unk"; want "U2 one expected, one not" '["unknown",0,0,0,2,1,"forward_egress"]' "UNKNOWN | " "Health: UNKNOWN (1 not" "UNKNOWN - " UNKNOWN 0000
echo "=== M: errors and warnings keep their word ==="
observe off "$unk$warn"; want "M1 warning and not checked" '["warning",0,0,1,1,0,"forward_egress"]' "UNKNOWN | 2 checks passed | 1 info (config), not checked: forward_egress" "Health: WARNING" "WARNING - " UNKNOWN 0001
observe off "$unk$err";  want "M2 error and not checked" '["error",2,1,0,1,0,"forward_egress"]' "ERROR | " "Health: ERROR" "CRITICAL - " ERROR 2222

echo "=== L: limiter capacity without its tools ==="
lim() { # Args: names of the tools that are not installed
    PATH="$PATH" HIDE=" $* " bash -c '
        declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=(); NFTBAN_HEALTH_WARNINGS=(); NFTBAN_HEALTH_ERRORS=()
        HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_CRITICAL=3 HEALTH_UNKNOWN=6
        source <(sed -n "/^nftban_health_check_limiter_capacity() {/,/^}/p" "$1")
        command() { [[ "$1" == -v && "$HIDE" == *" $2 "* ]] && return 1; [[ "$1" == -v ]] && return 0; builtin command "$@"; }
        nft() { echo "{\"nftables\":[]}"; }; python3() { cat >/dev/null; }
        rc=0; nftban_health_check_limiter_capacity || rc=$?; echo "$rc|${NFTBAN_HEALTH_RESULTS[limiter_capacity]}|${NFTBAN_HEALTH_ISSUES[limiter_capacity]:-}"' _ "$LIB/core/nftban_health_checks_security.sh" 2>&1
}
for t in nft python3; do
    o="$(lim $t)"; [[ "$o" == "6|6|UNKNOWN: limiter capacity was not checked: $t is not installed" ]] && ok "L $t missing: UNKNOWN with the reason" || bad "L $t: '$o'"
done
o="$(lim none)"; [[ "$o" == "0|0|" ]] && ok "L both installed, no limiter full: OK" || bad "L both: '$o'"
echo "=== C: the use of each limiter is visible ==="
if command -v python3 >/dev/null; then
    mkdir -p "$W/py"; ln -sf "$(command -v python3)" "$W/py/python3"
    cat > "$W/py/nft" <<'EOF'
#!/bin/sh
[ "$*" = "-j list table ip nftban" ] || { [ "$*" = "-j list table ip6 nftban" ] && echo '{"nftables":[]}' && exit 0; exit 1; }
echo '{"nftables":[{"set":{"name":"syn_meter_v4","size":65535,"timeout":300,"flags":["timeout"],"elem":[{"elem":{"val":"192.0.2.1"}},{"elem":{"val":"192.0.2.2"}}]}},{"set":{"name":"FX_FULL","size":2,"timeout":300,"flags":["timeout"],"elem":["192.0.2.1","192.0.2.2"]}}]}' | sed "s/FX_FULL/${FX_FULL:-ddos_udp_flood}/"
EOF
    chmod 755 "$W/py/nft"
    out="$(env -i HOME="$W" PATH="$W/py:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" timeout 60 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        declare -gA NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=(); _NFTBAN_VALIDATOR_CACHE="{}"
        nftban_health_check_limiter_capacity; echo "RC=$?"; nftban_health_render_terminal; echo "=JSON="; nftban_health_render_json' 2>/dev/null </dev/null)"
    j="$(sed '1,/^=JSON=$/d' <<<"$out" | jq -c '.checks.limiter_capacity | [.status, .exit_code, .limiters]' 2>&1)"
    [[ "$j" == '["error",3,[{"family":"ip","set":"syn_meter_v4","entries":2,"size":65535,"percent":0},{"family":"ip","set":"ddos_udp_flood","entries":2,"size":2,"percent":100}]]' ]] \
        && ok "C1 JSON: entries, size and percent per set; a full FAIL_CLOSED set is an error, not ok" || bad "C1 $j"
    grep -qE '^ +ip +syn_meter_v4 +2 of 65535 entries \(0%\)' <<<"$out" && grep -qE '^ +ip +ddos_udp_flood +2 of 2 entries \(100%\)' <<<"$out" \
        && ok "C2 health diagnostics: one line per limiter" || bad "C2 $(grep -A4 -i limiter <<<"$out")"
else
    echo "  SKIP: C needs python3"
fi

echo "=== health_unknown_checks_verdict_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
