#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: status, status --brief and health say the same about one state
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_health_words_agree_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_health_words_agree_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
# meta:description="Point: a warning of the validator (for example a LoginMon source without logs) gave 'Action needed: WARN' in health and 'Modules: DEGRADED' in status, while the recorded health result, shown by the Health line of status and as the last word of status --brief, was PROTECTED. Runs the REAL nftban health check --cache-status, _status_section_health, output_brief and _status_verdict_validator_lines with a stub validator for: clean, INFO only, acknowledged source, a warning, a state that nobody could read, degraded firewall. The words PROTECTED/WARNING/ERROR/UNKNOWN, protected/info/errors/unknown and the exit codes are the ones of v1.241. Sandbox only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/lib/bin" "$W/stubs" "$W/etc/conf.d/botscan" "$W/data" "$W/state" "$W/log" "$W/cache"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$W/state/install_state"   # a host where NFTBan may write rules
for d in "$LIB"/*; do n="$(basename "$d")"; case "$n" in bin|tests) ;; core) cp -r "$d" "$W/lib/core" ;; *) ln -s "$d" "$W/lib/$n" ;; esac; done
rm -f "$W/lib/core/nftban_firewall_transition_health.sh"   # it probes nft; not the subject here
printf 'BOTSCAN_ENABLED=false\n' > "$W/etc/conf.d/botscan/main.conf"
for s in nft systemctl; do printf '#!/bin/sh\nexit 0\n' > "$W/stubs/$s"; done
printf '#!/bin/sh\ncat "%s/v.json"\nexit "$(cat "%s/v.rc")"\n' "$W" "$W" > "$W/lib/bin/nftban-validate"
chmod 755 "$W/stubs/"* "$W/lib/bin/nftban-validate"
run() {
    env -i HOME="$W" PATH="$W/stubs:/usr/bin:/bin" NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_STATE_DIR="$W/state" NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 \
        timeout 60 bash -c "$1" 2>/dev/null </dev/null || true
}
# Args: STATUS RC FINDINGS. Sets A (action needed), M (loginmon verdict), H (Health line), B (brief), R (rc of health).
observe() {
    jq -nc --arg s "$1" --argjson f "$3" '{schema_version:"1.84.0",status:$s,service_state:{nftband:"running",timer_count:4},
        modules:{loginmon:{config:"enabled",structural:"present",runtime:"running",effective:"idle"},botguard:{config:"disabled"},ddos:{config:"disabled"},portscan:{config:"disabled"},blacklist:{manual:{state:"idle"},geoban:{state:"disabled"}}},
        consistency:{kernel_vs_validator:"ok"},counters_phase:"contract",findings:$f}' > "$W/v.json"
    echo "$2" > "$W/v.rc"; rm -rf "$W/cache/health"
    local o
    # The communication check needs a mail set-up; it is not the subject here.
    o=$(run 'source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        _health_eval_communication_component() { :; }; _nftban_health_ban_persistence_dirs() { :; }; nftban_install_state_classify() { echo COMMITTED; }
        rc=0; nftban_cmd_health check --cache-status || rc=$?; echo "RC=$rc"')
    A="$(sed -n '/^ *Action needed:/{s/^ *Action needed: *//p;q}' <<<"$o")"; R="$(sed -n 's/^RC=//p' <<<"$o")"
    o=$(run 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        _status_package_consistency() { echo ""; }; nftban_stats_count_active_bans() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }
        nftban_validator_json_routed() { "$NFTBAN_LIB_DIR/bin/nftban-validate"; }
        nftban_kv() { printf "KV %s=%s\n" "$1" "$2"; }
        echo "BRIEF $(output_brief)"
        _status_verdict_validator_lines "$("$NFTBAN_LIB_DIR/bin/nftban-validate")" | grep "^loginmon"
        _status_section_health PROTECTED 1 | grep "^KV Health="')
    B="$(sed -n 's/^BRIEF //p' <<<"$o")"; M="$(sed -n 's/^loginmon|\([A-Z ]*\)|.*/\1/p' <<<"$o")"; H="$(sed -n 's/^KV Health=//p' <<<"$o")"
}
# Args: LABEL ACTION MODULE HEALTH-prefix BRIEF-last-word RC (after observe)
same() {
    [[ "$A" == "$2" && "$M" == "$3" && "$H" == "$4"* && "${B##* | }" == "$5" && "$R" == "$6" ]] \
        && ok "$1: action=$A module=$M health=${H%% *} brief=${B##* | } rc=$R" \
        || bad "$1: want $2/$3/$4/$5/$6, got action=$A module=$M health=$H brief=$B rc=$R"
}
f() { printf '{"code":"%s","severity":"%s","component":"module","message":"%s"}' "$1" "$2" "$3"; }
starved="$(f VAL-LOGINMON-002 warn 'LoginMon ftpauth source present but produced no readable logs')"
acked="$(f VAL-LOGINMON-002 info 'LoginMon ftpauth source present but produced no readable logs — operator-acked via LOGINMON_SOURCE_ACK')"
unk="$(f VAL-LOGINMON-003 warn 'LoginMon log sources UNKNOWN: nftband did not answer within 5s')"
observe idle 0 '[]';                 same "A clean" NONE ACTIVE PROTECTED protected 0
observe idle 0 "[$acked]";           same "B acknowledged source" NONE ACTIVE PROTECTED protected 0
observe idle 0 "[$starved]";         same "C a source without logs" WARN DEGRADED WARNING info 0
observe idle 0 "[$starved,$unk]";    same "D a state that nobody could read" WARN UNKNOWN UNKNOWN unknown 0
[[ "$H" != *"no health check result recorded"* && "$H" == *"run: nftban health"* ]] && ok "D2 the Health line says that a state could not be read" || bad "D2 $H"
observe degraded 1 "[$(f VAL-CHAIN-001 error 'chain missing')]"; same "E degraded firewall" FAIL ACTIVE WARNING info 1
echo "=== status_health_words_agree_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
