#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - BotScan: no web server and a pending first scan are not malfunctions (UX-12)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_neutral_states_ux12_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241 UX-12 (owner: Action needed when an ENABLED BotScan is MALFUNCTIONING). One fixture per host state is read by the real nftban health, health check --cache-status, health diagnostics rows, nagios, status text and status --brief, and all must agree. Neutral (state shown, no action, never OK or ACTIVE): no web server and no web log; first scan pending within the stale-scan bound counted from the timer activation; just enabled. Malfunction (WARN everywhere): a web server, a panel or configured log paths without logs; first scan overdue; timer stopped; scan unit failed; run-state present but unreadable. Disabled: nothing. Hermetic: stub systemctl, validator and web detection; no root, no traffic, no firewall change."
#
# meta:input="BotScan config, run-state and uptime fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,awk,grep,jq,date"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/core/nftban_health_render.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,awk,grep,jq,date"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_PROC_UPTIME"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_neutral_states_ux12_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="botscan"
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
SRC_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION: jq missing"; exit 2; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/bs_neutral.XXXXXX")"; trap 'rm -rf "$T"' EXIT
cp -a "$SRC_LIB" "$T/lib"
mkdir -p "$T/lib/bin" "$T/etc/conf.d/botscan" "$T/data/botscan/spool" "$T/data/state" "$T/state" "$T/log" "$T/cache/health" "$T/stubs"
rm -f "$T/lib/core/nftban_firewall_transition_health.sh"   # probes nft; not under test
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$T/state/install_state"
printf '#!/bin/sh\nexit 1\n' > "$T/stubs/nft"
# systemctl: timer active or not, scan unit failed or not, timer activation time from files.
cat > "$T/stubs/systemctl" <<EOF
#!/bin/sh
case "\$*" in
    *is-failed*nftban-botscan.service*) [ -e "$T/unit_failed" ] && exit 0; exit 1 ;;
    *is-failed*) exit 1 ;;
    *show*ActiveEnterTimestampMonotonic*) cat "$T/since"; exit 0 ;;
    cat*|start*) exit 1 ;;   # no validate unit: the validator is run directly
    *is-active*nftban-botscan.timer*) [ -e "$T/timer_on" ] && exit 0; exit 3 ;;
esac
exit 0
EOF
cat > "$T/lib/bin/nftban-validate" <<'EOF'
#!/bin/sh
cat <<'JSON'
{"schema_version":"1.84.0","status":"protected","service_state":{"nftband":"RUNNING","timer_count":4},"modules":{"loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},"botguard":{"config":"disabled"},"ddos":{"config":"disabled"},"portscan":{"config":"disabled"},"blacklist":{"manual":{"state":"idle"},"geoban":{"state":"disabled"}}},"consistency":{"kernel_vs_validator":"ok"},"counters_phase":"contract","findings":[]}
JSON
exit 0
EOF
printf '#!/bin/sh\necho %s\n' "'{\"master\":false,\"feeds\":[],\"worst_state\":\"none\"}'" > "$T/lib/bin/nftban-core"
chmod 0755 "$T/stubs/nft" "$T/stubs/systemctl" "$T/lib/bin/nftban-validate" "$T/lib/bin/nftban-core"
# The host running this test may have a web server: the detection answers from the fixture.
{ echo 'nftban_http_detect_stack() { echo "${FX_STACK:-}"; }'; echo 'nftban_http_detect_panel() { echo "${FX_PANEL:-}"; }'; } >> "$T/lib/lib/nftban_http_logs.sh"
printf '100000.00 1.00\n' > "$T/uptime"

# host <enabled> <health_state|none|corrupt> <timer on|off> <timer started, s ago> [last run, s ago]
host() {
    printf 'BOTSCAN_ENABLED=%s\nBOTSCAN_ACTION_MODE=both\n' "$1" > "$T/etc/conf.d/botscan/main.conf"
    rm -f "$T/data/botscan/runstate.json" "$T/unit_failed" "$T/timer_on"
    case "$2" in
        none) ;;
        corrupt) echo '{"health_state":' > "$T/data/botscan/runstate.json" ;;
        *) printf '{"health_state":"%s","last_run_ts":%s}\n' "$2" "$(( $(date +%s) - ${5:-60} ))" > "$T/data/botscan/runstate.json" ;;
    esac
    [[ "$3" == on ]] && : > "$T/timer_on"
    echo "$(( (100000 - $4) * 1000000 ))" > "$T/since"
    printf '{"batch_handoff_errors":0,"batch_consumer_stale_backlog":false}\n' > "$T/data/state/botscan_consumer_status.json"
    FX_STACK=""; FX_PANEL=""
}
run() { # <script> : a child shell with the fixture
    env -i HOME="$T" PATH="$T/stubs:/usr/bin:/bin" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" \
        NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_LOG_DIR="$T/log" NFTBAN_CACHE_DIR="$T/cache" \
        NFTBAN_PROC_UPTIME="$T/uptime" FX_STACK="$FX_STACK" FX_PANEL="$FX_PANEL" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.241.0 \
        timeout 120 bash -c "$1" 2>/dev/null </dev/null || true
}
# Every surface from the same fixture. Sets H (health), C (cache), D (diagnostics), N (nagios), S (status), B (brief).
observe() {
    H=$(run 'source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        nftban_cmd_health check --cache-status; echo "RC=$?"')
    C=$(cat "$T/cache/health/health_status.cache" 2>/dev/null)
    local only='source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health_core.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        while IFS=" " read -r _ _ f; do
            case "$f" in nftban_health_check_all|nftban_health_check_botscan) ;; nftban_health_check_*) eval "$f() { return 0; }" ;; esac
        done < <(declare -F)'
    D=$(run "$only"'; nftban_health_check_all 0 >/dev/null 2>&1 || true; nftban_health_render_terminal')
    N=$(run "$only"'; rc=0; nftban_health_cmd_nagios || rc=$?; echo "RC=$rc"')
    S=$(run 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" >/dev/null 2>&1; set +e; trap - ERR
        _status_package_consistency() { echo ""; }; _status_install_txn_summary() { echo "Completed successfully"; }; _check_config_divergence() { :; }
        for s in install_transaction firewall_authority firewall authority services communication health activity timers logs requirements; do eval "_status_section_${s}() { :; }"; done
        _NFTBAN_VALIDATOR_CACHE=$("$NFTBAN_LIB_DIR/bin/nftban-validate")   # filled by a section stubbed above
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        rc=0; out=$(output_terminal 0) || rc=$?; printf "%s\nRC=%s\n" "$out" "$rc"')
    B=$(run 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" >/dev/null 2>&1; set +e; trap - ERR
        _status_package_consistency() { echo ""; }; nftban_stats_count_active_bans() { echo 7; }; nftban_stats_count_whitelist() { echo 3; }
        rc=0; out=$(output_brief) || rc=$?; echo "$out RC=$rc"')
}
line() { grep -m1 -E "$1" <<<"$2" || true; }
# neutral <label> <text>: no surface asks for action; health block, diagnostics and status row show the text.
neutral() {
    local l="$1" t="$2" e=""
    observe
    [[ "$(line 'Action needed:' "$H")" =~ NONE$ ]] || e+=" health[$(line 'Action needed:' "$H")]"
    grep -q 'MODULE-BOTSCAN' <<<"$H" && e+=" health-finding"
    [[ "$(line 'State:' "$H")" == *"$t"* ]] || e+=" health-block[$(line 'State:' "$H")]"
    [[ "$C" == PROTECTED ]] || e+=" cache[$C]"
    [[ "$(line 'BotScan' "$D")" == *UNKNOWN ]] || e+=" diag-row[$(line 'BotScan' "$D")]"
    grep -qF "$t" <<<"$D" || e+=" diag-text"
    [[ "$N" == "OK - NFTBan: 0 checks passed, 1 without a result | checks=1 ok=0 warnings=0"*$'\n'"RC=0" ]] || e+=" nagios[$N]"
    [[ "$(line 'System Status' "$S")" == *"System Status — PROTECTED" ]] || e+=" headline[$(line 'System Status' "$S")]"
    grep -q 'action needed' <<<"$S" && e+=" status-action"
    grep -qE '^  BotScan\.+ +(UNKNOWN|NOT APPLICABLE) ' <<<"$S" || e+=" status-row[$(line '^  BotScan' "$S")]"
    grep -qF "$t" <<<"$S" || e+=" status-text"
    [[ "$B" == "PROTECTED | "*"| protected RC=0" ]] || e+=" brief[$B]"
    [[ -z "$e" ]] && ok "$l: no action asked, state shown ('$t')" || bad "$l:$e"
}
# fault <label> <text in the health finding>: every surface reports it.
fault() {
    local l="$1" t="$2" e=""
    observe
    [[ "$(line 'Action needed:' "$H")" =~ WARN$ ]] || e+=" health[$(line 'Action needed:' "$H")]"
    [[ "$(line 'MODULE-BOTSCAN' "$H")" == *"$t"* ]] || e+=" finding[$(line 'MODULE-BOTSCAN' "$H")]"
    [[ "$C" == WARNING ]] || e+=" cache[$C]"
    [[ "$(line 'BotScan' "$D")" == *WARNING ]] || e+=" diag-row[$(line 'BotScan' "$D")]"
    [[ "$N" == "WARNING - "*"warnings=1"*$'\n'"RC=1" ]] || e+=" nagios[$N]"
    [[ "$(line 'System Status' "$S")" == *" · Modules: "* ]] || e+=" headline[$(line 'System Status' "$S")]"
    grep -qE 'botscan: .*\(next: ' < <(tr -s '\n ' ' ' <<<"$S") || e+=" status-line" # v1.243: the line is wrapped
    [[ "$B" == "PROTECTED | "*"| info RC=0" ]] || e+=" brief[$B]"
    [[ -z "$e" ]] && ok "$l: health, cache, diagnostics, nagios, status and brief all report it" || bad "$l:$e"
}

echo "=== neutral: shown, no action ==="
host true NO_INPUT_DISCOVERED on 90000;              neutral "N1 host without a web server" "no web server and no web access log found on this host"
host true none on 120;                               neutral "N2 fresh install, first scan pending" "not measured yet"
host true none on 3600;                              neutral "N3 first scan pending, at the bound (3600 s)" "not measured yet"
host true DISABLED_BY_CONFIG on 90000 300;           neutral "N4 just enabled, timer was already running" "not measured yet"
host true DISABLED_BY_CONFIG on 60 500000;           neutral "N5 just enabled, last run days ago" "not measured yet"
host true OK_SCANNED_NO_BOTS on 60 500000;           neutral "N6 after a long power-off, first scan of this boot pending" "not measured yet"

echo "=== malfunction: reported everywhere ==="
host true NO_INPUT_DISCOVERED on 90000; FX_STACK="apache";      fault "F1 web server without logs" "web server found: apache"
host true NO_INPUT_DISCOVERED on 90000; FX_PANEL="cpanel";      fault "F2 control panel without logs" "control panel found: cpanel"
host true NO_INPUT_DISCOVERED on 90000; echo 'BOTSCAN_LOG_PATHS="/srv/logs/*.log"' > "$T/etc/conf.d/botscan/main.conf.local"
fault "F3 log paths set by the operator, none found" "BOTSCAN_LOG_PATHS is set in"
rm -f "$T/etc/conf.d/botscan/main.conf.local"
host true none on 3700;                                         fault "F4 first scan overdue" "NOT MEASURED"
host true none off 60;                                          fault "F5 never scanned and the timer is stopped" "timer inactive"
host true none on 60; : > "$T/unit_failed";                     fault "F6 never scanned and the scan unit failed" "NOT MEASURED"
host true corrupt on 60;                                        fault "F7 run-state present but unreadable" "NOT MEASURED"
host true OK_SCANNED_NO_BOTS on 90000 7200;                     fault "F8 scanned in this activation, then stopped" "NOT SCANNING"
host true DEGRADED_INPUT_BLIND on 90000;                        fault "F9 log sources not readable" "DEGRADED_INPUT_BLIND"
host true NO_INPUT_DISCOVERED off 90000;                        fault "F10 no web server, but the timer is stopped" "NO_INPUT_DISCOVERED"

echo "=== disabled ==="
host false none off 60; observe
[[ "$(line 'Action needed:' "$H")" =~ NONE$ && "$C" == PROTECTED && "$N" == "OK - "* && "$B" == *"| protected RC=0" \
   && "$(line 'System Status' "$S")" == *"System Status — PROTECTED" ]] && grep -qE '^  BotScan\.+ +DISABLED' <<<"$S" \
    && ok "D1 disabled: DISABLED in the row, no action on any surface" || bad "D1: $C | $N | $B | $(line '^  BotScan' "$S")"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
