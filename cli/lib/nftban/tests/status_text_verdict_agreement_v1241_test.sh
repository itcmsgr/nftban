#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status text rows use the status --json verdict words (U16)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_text_verdict_agreement_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 U16 UX-STATE-VOCABULARY-NOT-SHARED (owner GO 2026-12-21). Sources the REAL cmd_status.sh and runs output_json and _status_section_protection in the same sandbox, with the same validator document, nftban-core feeds answer and BotScan facts. For the seven protection modules (DDoS, Port Scan, Threat Feeds, Login Monitor, GeoBan, BotGuard, BotScan) the text row word must equal .protection.<module>.verdict, in four shapes: all working (ACTIVE), enabled but broken (FAILED / DEGRADED, BotScan input blind), present but not enabled (DISABLED) and no evidence (UNKNOWN, never ACTIVE). Text rows never print ENABLED, ON or OFF as the state. The module file report says PRESENT, not ENABLED. FAILS before the change (text rows used their own ENABLED/ON/OFF words), PASSES after. In-memory test with fixture documents only; no traffic, no firewall change."
#
# meta:input="Validator JSON fixtures, nftban-core and BotScan facts stubs in a mktemp sandbox"
# meta:output="ok/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_report_module.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_text_verdict_agreement_v1241_test"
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
REPO="${VALUE_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_status.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq not installed" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

SB="$W/sb"
mkdir -p "$SB/etc/conf.d/login" "$SB/etc/conf.d/botscan" "$SB/data/botscan" "$SB/log" "$SB/cache" "$SB/run" "$SB/state" "$SB/bin"
: > "$SB/log/bans.log"
# nftban-core stub: `feeds status --json` prints $FX_FEEDS ("-" = no answer). Found through
# NFTBAN_LIB_DIR/bin by both the text row and the verdict reader, so LIB is overlaid.
mkdir -p "$W/lib"
for d in "$LIB"/*; do ln -s "$d" "$W/lib/$(basename "$d")"; done
rm -f "$W/lib/bin"; mkdir -p "$W/lib/bin"
cat > "$W/lib/bin/nftban-core" <<'EOF'
#!/bin/bash
[[ "$1 $2 $3" == "feeds status --json" && "$FX_FEEDS" != "-" ]] && cat "$FX_FEEDS" && exit 0
exit 1
EOF
chmod +x "$W/lib/bin/nftban-core"

# run <validator-file|-> <feeds-file|-> <botscan-facts|-> <invocation>
run(){
    FX_V="$1" FX_FEEDS="$2" FX_BS="$3" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$W/lib" NFTBAN_LOG_DIR="$SB/log" \
        NFTBAN_DATA_DIR="$SB/data" NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_RUN_DIR="$SB/run" \
        NFTBAN_STATE_DIR="$SB/state" STATS_BAN_LOG="$SB/log/bans.log" timeout 180 bash -c "
        source '$W/lib/lib/env.sh' 2>/dev/null || true
        source '$W/lib/core/nftban_stats.sh' 2>/dev/null || true
        source '$W/lib/cli/cmd_status.sh' 2>/dev/null || true
        source '$W/lib/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        nft(){ return 1; }
        nftban_nft_count_set(){ echo 0; }
        nftban_stats_count_active_bans(){ echo 0; }
        nftban_stats_count_whitelist(){ echo 0; }
        nftban_stats_unified_available(){ return 1; }
        _nftban_count_rules(){ echo 50; }
        _nftban_protection_state(){ echo PROTECTED; }
        _check_config_divergence(){ return 0; }
        _unit_is_active(){ return 0; }
        systemctl(){ return 0; }
        nftban_render_banner(){ :; }; nftban_banner(){ :; }
        _nftban_health_botscan_facts(){ [[ \"\$FX_BS\" == - ]] && return 1; printf '%s\n' \"\$FX_BS\"; }
        _NFTBAN_VALIDATOR_BIN=/nonexistent
        _NFTBAN_VALIDATOR_CACHE=''; [[ \"\$FX_V\" != - ]] && _NFTBAN_VALIDATOR_CACHE=\$(cat \"\$FX_V\")
        $4" 2>&1
}

# text label (as printed) -> json key under .protection
declare -A LABEL=( [ddos]="DDoS" [portscan]="Port Scan" [feeds]="Threat Feeds" [login_monitor]="Login Monitor"
                   [geoban]="GeoBan" [botguard]="BotGuard" [botscan]="BotScan" )
# row word: the text after the dotted label, up to " — " or " · "
word(){ local r; r=$(grep -m1 -E "^  $2\.{3,}" <<<"$1") || return 1; r="${r#*.. }"; r="${r%% — *}"; r="${r%% · *}"; printf '%s' "$r"; }

# check <shape> <validator> <feeds> <botscan> <expected per key: "key=STATE ..."
check(){
    local shape="$1" exp="$5" j t k e jv tv
    j=$(run "$2" "$3" "$4" output_json); jq -e . >/dev/null 2>&1 <<<"$j" || { no "$shape status --json parses" "$(tail -3 <<<"$j")"; return; }
    t=$(run "$2" "$3" "$4" "_status_section_protection 1")
    for k in ddos portscan feeds login_monitor geoban botguard botscan; do
        e=$(tr ' ' '\n' <<<"$exp" | sed -n "s/^$k=//p" | tr '_' ' ')
        jv=$(jq -r ".protection.${k}.verdict // \"<none>\"" <<<"$j")
        tv=$(word "$t" "${LABEL[$k]}") || tv="<no row>"
        if [[ "$tv" == "$jv" && "$jv" == "$e" ]]; then ok "$shape ${LABEL[$k]}: text = json = $e"
        else no "$shape ${LABEL[$k]}" "text '$tv', json '$jv', expected '$e'"; fi
    done
    grep -E "^  (DDoS|Port Scan|Threat Feeds|Login Monitor|GeoBan|BotGuard|BotScan)\.{3,} (ENABLED|ON|OFF)( |$)" <<<"$t" \
        && no "$shape a module row still uses ENABLED/ON/OFF as its state" || ok "$shape no ENABLED/ON/OFF state word in the module rows"
}

# --- fixtures ------------------------------------------------------------------------------
cat > "$W/v_ok.json" <<'EOF'
{"status":"protected","modules":{
 "botguard":{"config":"enabled","structural":"present","runtime":"running","effective":"enforcing"},
 "ddos":{"config":"enabled","structural":"present","runtime":"running","effective":"enforcing"},
 "portscan":{"config":"enabled","structural":"present","runtime":"running","effective":"enforcing"},
 "loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"enforcing"},
 "blacklist":{"geoban":{"state":"enforcing"}}},"findings":[]}
EOF
echo '{"master":true,"worst_state":"fresh","attention":[],"feeds":[{"feed":"A","enabled":true,"enforcement":"enforced"}]}' > "$W/f_ok.json"
BS_OK='true|both|active|OK_SCANNED_NO_BOTS|60s|0|present|0|false'

jq '.modules.ddos.structural="missing" | .modules.loginmon.runtime="stopped"
    | .findings += [{"code":"VAL-MODULE-001","severity":"warn","component":"module","message":"portscan: EVE input unreadable"},
                    {"code":"VAL-GEOBAN-003","severity":"warn","component":"module","message":"country not applied"}]' "$W/v_ok.json" > "$W/v_broken.json"
echo '{"master":true,"worst_state":"stale","attention":[{"text":"A stale"}],"feeds":[{"feed":"A","enabled":true,"enforcement":"enforced"}]}' > "$W/f_stale.json"
BS_BLIND='true|both|active|DEGRADED_INPUT_BLIND|184s|1803|present|0|false'

cat > "$W/v_off.json" <<'EOF'
{"status":"protected","modules":{
 "botguard":{"config":"disabled","structural":"present"},"ddos":{"config":"disabled","structural":"present"},
 "portscan":{"config":"disabled","structural":"present"},"loginmon":{"config":"disabled","structural":"present"},
 "blacklist":{"geoban":{"state":"idle"}}},"findings":[]}
EOF
echo '{"master":false,"worst_state":"fresh","attention":[],"feeds":[{"feed":"A","enabled":true,"enforcement":"not_enforced"}]}' > "$W/f_off.json"
BS_OFF='false|both|inactive|UNKNOWN|-|-|absent|UNKNOWN|UNKNOWN'

echo "=== S1 enabled and working ==="
check S1 "$W/v_ok.json" "$W/f_ok.json" "$BS_OK" "ddos=ACTIVE portscan=ACTIVE feeds=ACTIVE login_monitor=ACTIVE geoban=ACTIVE botguard=ACTIVE botscan=ACTIVE"
echo "=== S2 enabled but broken ==="
check S2 "$W/v_broken.json" "$W/f_stale.json" "$BS_BLIND" "ddos=FAILED portscan=DEGRADED feeds=DEGRADED login_monitor=FAILED geoban=DEGRADED botguard=ACTIVE botscan=DEGRADED"
echo "=== S3 present, not enabled ==="
check S3 "$W/v_off.json" "$W/f_off.json" "$BS_OFF" "ddos=DISABLED portscan=DISABLED feeds=DISABLED login_monitor=DISABLED geoban=DISABLED botguard=DISABLED botscan=DISABLED"
echo "=== S4 no evidence ==="
check S4 - - - "ddos=UNKNOWN portscan=UNKNOWN feeds=UNKNOWN login_monitor=UNKNOWN geoban=UNKNOWN botguard=UNKNOWN botscan=UNKNOWN"

echo "=== M module file report ==="
m=$(NFTBAN_LIB_DIR="$LIB" bash -c 'source "$1/core/nftban_report_module.sh" >/dev/null 2>&1; nftban_module_check_enabled "$1/cli/cmd_status.sh"' _ "$LIB" 2>&1)
[[ "$m" == "PRESENT" ]] && ok "M1 a module file in a loaded path reads PRESENT" || no "M1 module file word" "got '$m'"
grep -q '"  ✔ ENABLED  - Module is active and available"' "$LIB/core/nftban_report_module.sh" \
    && no "M2 legend still calls a present file 'active'" || ok "M2 legend does not call a present file ENABLED/active"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
