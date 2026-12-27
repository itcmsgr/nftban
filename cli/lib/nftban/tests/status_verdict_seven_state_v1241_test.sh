#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status --json seven-state module verdict (UX-5)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_verdict_seven_state_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 UX-5 (owner F4 2026-12-13, 17_FIRST_DAY_UX): drives the REAL verdict helpers of cmd_status.sh (extracted from the shipped file by their header and executed in a strict child shell: set -Eeuo pipefail, IFS newline/tab, as the dispatcher runs them) over validator-document fixtures, an nftban-core feeds stub and a BotScan facts stub. Asserts the seven-state mapping per module (ACTIVE only with evidence; enabled without evidence = UNKNOWN, never ACTIVE; missing kernel objects / stopped daemon / stopped timer = FAILED; warn findings = DEGRADED; DISABLED and NOT CONFIGURED as defined), the aggregate order FAILED > UNKNOWN > DEGRADED > NOT CONFIGURED > ACTIVE with DISABLED never lowering it, and that a finding text containing the field separator cannot shift fields. In-memory test with fixture documents only; no traffic, no firewall change."
#
# meta:input="Validator JSON fixtures, nftban-core and BotScan facts stubs in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,jq,sed"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_verdict_seven_state_v1241_test"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$SCRIPT_DIR/.." && pwd)/cli/cmd_status.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_verdict.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/lib/bin"

# The helpers, exactly as shipped: from the section header up to output_json().
sed -n '/^# SEVEN-STATE MODULE VERDICT/,/^output_json() {/p' "$SRC" | sed '$d' > "$T/helpers.sh"
grep -q '^_status_verdict_validator_lines()' "$T/helpers.sh" && grep -q '^_status_verdict_aggregate()' "$T/helpers.sh" \
    || { echo "PRECONDITION_MISSING: verdict helpers not found in $SRC" >&2; exit 1; }

# nftban-core stub: prints $T/feeds.json for `feeds status --json` (absent file = no answer).
cat > "$T/lib/bin/nftban-core" <<'EOF'
#!/bin/bash
[[ "$1 $2 $3" == "feeds status --json" && -f "$FX_FEEDS" ]] && cat "$FX_FEEDS" && exit 0
exit 1
EOF
chmod +x "$T/lib/bin/nftban-core"

# run <validator-json-file|-> <feeds-json-file|-> <botscan-facts|->  → "module|STATE|reason|next" lines + "AGG|<state>"
run() {
    local v="$1" fe="$2" bs="$3"
    FX_FEEDS="$fe" FX_BS="$bs" NFTBAN_LIB_DIR="$T/lib" bash -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        source "$1"
        json_escape() { printf "%s" "$1"; }
        _nftban_health_botscan_facts() { [[ "$FX_BS" == "-" ]] && return 1; printf "%s\n" "$FX_BS"; }
        V=""; [[ "$2" != "-" ]] && V=$(cat "$2")
        L="$(_status_verdict_validator_lines "$V"; _status_verdict_feeds_line "$V"; _status_verdict_botscan_line)"
        printf "%s\n" "$L"
        printf "AGG|%s\n" "$(_status_verdict_aggregate <<<"$L")"' _ "$T/helpers.sh" "$v"
}
state() { grep -m1 "^$2|" <<<"$1" | cut -d'|' -f2; }
expect() { # expect <out> <module> <STATE> <label>
    local s; s=$(state "$1" "$2")
    if [[ "$s" == "$3" ]]; then ok "$4 ($2=$s)"; else bad "$4 ($2: expected $3, got '${s:-<none>}')"; fi
}

# --- fixtures -------------------------------------------------------------------------
cat > "$T/v_lab.json" <<'EOF'
{"status":"protected","modules":{
 "botguard":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},
 "ddos":{"config":"disabled"},"portscan":{"config":"disabled"},
 "loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},
 "blacklist":{"manual":{"state":"enforcing"},"feeds":{"state":"stale"},"geoban":{"state":"idle"}}},
 "findings":[{"code":"VAL-BOTGUARD-001","severity":"info","component":"module","message":"no recent BotGuard runtime evidence in journal (last 15m)"}]}
EOF
cat > "$T/f_off.json" <<'EOF'
{"master":false,"worst_state":"fresh","attention":[],"feeds":[{"feed":"A","enabled":false,"state":"disabled"}]}
EOF
BS_BLIND='true|both|active|DEGRADED_INPUT_BLIND|184s|1803|present|0|false'

# --- R1: the lab2 shape (v1.240.0 installed host, 2026-12-13 walkthrough) ----------------
o=$(run "$T/v_lab.json" "$T/f_off.json" "$BS_BLIND")
expect "$o" loginmon ACTIVE   "R1 enabled+present+running+idle"
expect "$o" botguard ACTIVE   "R1 info finding does not lower"
expect "$o" ddos     DISABLED "R1 config disabled"
expect "$o" portscan DISABLED "R1 config disabled"
expect "$o" geoban   DISABLED "R1 geoban idle = no country selected"
expect "$o" feeds    DISABLED "R1 feeds master switch off (validator says stale; the switch decides)"
expect "$o" botscan  DEGRADED "R1 BotScan DEGRADED_INPUT_BLIND"
expect "$o" AGG      DEGRADED "R1 aggregate: DEGRADED beats ACTIVE, DISABLED never lowers"

# --- R2: no validator document, no feeds reader, no BotScan facts → UNKNOWN, never ACTIVE --
o=$(run - - -)
for m in loginmon botguard ddos portscan geoban feeds botscan; do expect "$o" "$m" UNKNOWN "R2 evidence unavailable"; done
expect "$o" AGG UNKNOWN "R2 aggregate"
grep -q '|ACTIVE|' <<<"$o" && bad "R2 an unavailable reader produced ACTIVE" || ok "R2 no ACTIVE without evidence"

# --- R3: FAILED / UNKNOWN / DEGRADED per axis ------------------------------------------
jq '.modules.loginmon.runtime="stopped"' "$T/v_lab.json" > "$T/v3.json"
o=$(run "$T/v3.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" loginmon FAILED "R3 daemon stopped"; expect "$o" AGG FAILED "R3 aggregate FAILED first"
jq '.modules.botguard.structural="missing"' "$T/v_lab.json" > "$T/v4.json"
o=$(run "$T/v4.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" botguard FAILED "R3 kernel objects missing"
jq '.modules.botguard.structural="unknown"' "$T/v_lab.json" > "$T/v5.json"
o=$(run "$T/v5.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" botguard UNKNOWN "R3 structural unknown"
jq 'del(.modules.botguard.effective) | .findings += [{"code":"VAL-MODULE-001","severity":"warn","component":"module","message":"botguard: set read failed — enforcement state unknown"}]' "$T/v_lab.json" > "$T/v6.json"
o=$(run "$T/v6.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" botguard UNKNOWN "R3 set read failed (effective omitted)"
jq '.findings += [{"code":"VAL-LOGINMON-002","severity":"warn","component":"module","message":"LoginMon mail source present but produced | no readable logs"}]' "$T/v_lab.json" > "$T/v7.json"
o=$(run "$T/v7.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" loginmon DEGRADED "R3 warn finding"
[[ "$(grep -m1 '^loginmon|' <<<"$o" | awk -F'|' '{print NF}')" == 4 ]] && ok "R3 separator in a finding text cannot shift fields" || bad "R3 field count changed by a '|' in the finding"
jq '.findings += [{"code":"VAL-LOGINMON-002","severity":"info","component":"module","message":"acked"}]' "$T/v_lab.json" > "$T/v8.json"
o=$(run "$T/v8.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" loginmon ACTIVE "R3 info finding (operator-acked) does not lower"
# v1.242: how the PortScan detection runs end.
_ps='.modules.portscan={"config":"enabled","structural":"present","effective":"idle"}'
jq "$_ps" "$T/v_lab.json" > "$T/v9.json"
o=$(run "$T/v9.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" portscan ACTIVE "R3 PortScan without a finding"
for _p in "001 warn DEGRADED" "002 warn DEGRADED" "003 info UNKNOWN"; do
    read -r _c _s _w <<<"$_p"
    jq --arg c "VAL-PORTSCAN-$_c" --arg s "$_s" "$_ps"' | .findings += [{code:$c,severity:$s,component:"module",message:"PortScan runs"}]' "$T/v_lab.json" > "$T/v9.json"
    o=$(run "$T/v9.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" portscan "$_w" "R3 PortScan finding $_c"
done
# v1.242 UPDATE-15: an acknowledged source stays in the text, alone and next to a real finding;
# a state the service did not give is UNKNOWN, also next to a DEGRADED source.
_ack='{"code":"VAL-LOGINMON-002","severity":"info","component":"module","message":"LoginMon ftpauth source present but produced no readable logs (reason=x) — operator-acked via LOGINMON_SOURCE_ACK (starved by design); no action needed"}'
_starved='{"code":"VAL-LOGINMON-002","severity":"warn","component":"module","message":"LoginMon webauth source present but produced no readable logs"}'
jq --argjson a "$_ack" '.findings += [$a]' "$T/v_lab.json" > "$T/v8a.json"
o=$(run "$T/v8a.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" loginmon ACTIVE "R3 acknowledged source"
[[ "$(grep -m1 '^loginmon|' <<<"$o")" == *"idle; acknowledged without logs: ftpauth|"* ]] && ok "R3 the acknowledged source is named" || bad "R3 acknowledged source not named: $(grep -m1 '^loginmon|' <<<"$o")"
jq --argjson a "$_ack" --argjson s "$_starved" '.findings += [$a,$s]' "$T/v_lab.json" > "$T/v8b.json"
o=$(run "$T/v8b.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" loginmon DEGRADED "R3 acknowledged source next to a starved one"
[[ "$(grep -m1 '^loginmon|' <<<"$o")" == *"webauth"*"acknowledged without logs: ftpauth|"* ]] && ok "R3 both sources are named" || bad "R3 one source missing: $(grep -m1 '^loginmon|' <<<"$o")"
for _u in loginmon:VAL-LOGINMON-003 botguard:VAL-BOTGUARD-002; do
    jq --arg c "${_u#*:}" --argjson s "$_starved" '.findings += [$s,{"code":$c,"severity":"warn","component":"module","message":"state UNKNOWN: no answer"}]' "$T/v_lab.json" > "$T/v8c.json"
    o=$(run "$T/v8c.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" "${_u%%:*}" UNKNOWN "R3 no answer from the service"
done

# --- R4: geoban --------------------------------------------------------------------------
jq '.modules.blacklist.geoban.state="enforcing"' "$T/v_lab.json" > "$T/g1.json"
o=$(run "$T/g1.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" geoban ACTIVE "R4 enforcing"
jq '.modules.blacklist.geoban.state="enforcing" | .findings += [{"code":"VAL-GEOBAN-003","severity":"warn","component":"module","message":"country not applied"}]' "$T/v_lab.json" > "$T/g2.json"
o=$(run "$T/g2.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" geoban DEGRADED "R4 not applied"
jq '.modules.blacklist.geoban.state="loaded"' "$T/v_lab.json" > "$T/g3.json"
o=$(run "$T/g3.json" "$T/f_off.json" "$BS_BLIND"); expect "$o" geoban UNKNOWN "R4 file-only state is not kernel evidence"

# --- R5: feeds ---------------------------------------------------------------------------
echo '{"master":true,"worst_state":"fresh","attention":[],"feeds":[]}' > "$T/f1.json"
o=$(run "$T/v_lab.json" "$T/f1.json" "$BS_BLIND"); expect "$o" feeds "NOT CONFIGURED" "R5 switched on, nothing selected"
echo '{"master":true,"worst_state":"fresh","attention":[],"feeds":[{"feed":"A","enabled":true}]}' > "$T/f2.json"
o=$(run "$T/v_lab.json" "$T/f2.json" "$BS_BLIND"); expect "$o" feeds ACTIVE "R5 fresh"
echo '{"master":true,"worst_state":"stale","attention":[{"text":"A stale"}],"feeds":[{"feed":"A","enabled":true}]}' > "$T/f3.json"
o=$(run "$T/v_lab.json" "$T/f3.json" "$BS_BLIND"); expect "$o" feeds DEGRADED "R5 stale"
jq '.findings += [{"code":"VAL-FEEDS-001","severity":"warn","component":"set","message":"feed set empty in the kernel"}]' "$T/v_lab.json" > "$T/v9.json"
o=$(run "$T/v9.json" "$T/f2.json" "$BS_BLIND"); expect "$o" feeds FAILED "R5 kernel feed set empty"
echo 'not json' > "$T/f4.json"
o=$(run "$T/v_lab.json" "$T/f4.json" "$BS_BLIND"); expect "$o" feeds UNKNOWN "R5 unreadable feeds answer"

# --- R6: BotScan -------------------------------------------------------------------------
o=$(run "$T/v_lab.json" "$T/f_off.json" 'false|both|inactive|UNKNOWN|-|-|absent|UNKNOWN|UNKNOWN'); expect "$o" botscan DISABLED "R6 off"
o=$(run "$T/v_lab.json" "$T/f_off.json" 'true|both|inactive|OK_SCANNED_NO_BOTS|60s|0|present|0|false'); expect "$o" botscan FAILED "R6 timer stopped"
o=$(run "$T/v_lab.json" "$T/f_off.json" 'true|both|active|ERROR_RUNTIME_FAILURE|60s|0|present|0|false'); expect "$o" botscan FAILED "R6 last scan failed"
o=$(run "$T/v_lab.json" "$T/f_off.json" 'true|invalid|active|OK_SCANNED_NO_BOTS|60s|0|present|0|false'); expect "$o" botscan FAILED "R6 invalid action mode"
o=$(run "$T/v_lab.json" "$T/f_off.json" 'true|both|active|OK_SCANNED_NO_BOTS|60s|0|present|0|false'); expect "$o" botscan ACTIVE "R6 scanned"
o=$(run "$T/v_lab.json" "$T/f_off.json" 'true|both|active|OK_SCANNED_NO_BOTS|60s|0|present/BACKPRESSURED@120%|0|false'); expect "$o" botscan DEGRADED "R6 spool backpressure"
o=$(run "$T/v_lab.json" "$T/f_off.json" 'true|both|active|NO_INPUT_NO_LOGS|60s|0|present|0|false'); expect "$o" botscan UNKNOWN "R6 no input is not proof of ACTIVE"

# --- R7: aggregate -----------------------------------------------------------------------
agg() { bash -c 'source "$1"; _status_verdict_aggregate' _ "$T/helpers.sh"; }
[[ "$(printf 'a|DISABLED|x|-\nb|DISABLED|x|-\n' | agg)" == DISABLED ]] && ok "R7 all DISABLED -> DISABLED" || bad "R7 all DISABLED"
[[ "$(printf 'a|DISABLED|x|-\nb|ACTIVE|x|-\n' | agg)" == ACTIVE ]] && ok "R7 DISABLED does not lower ACTIVE" || bad "R7 DISABLED lowered"
[[ "$(printf 'a|DEGRADED|x|-\nb|UNKNOWN|x|-\nc|NOT CONFIGURED|x|-\n' | agg)" == UNKNOWN ]] && ok "R7 UNKNOWN > DEGRADED > NOT CONFIGURED" || bad "R7 order"
[[ "$(printf 'a|ACTIVE|x|-\nb|NOT CONFIGURED|x|-\n' | agg)" == "NOT CONFIGURED" ]] && ok "R7 NOT CONFIGURED > ACTIVE" || bad "R7 NOT CONFIGURED"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && echo "ALL PASS" && exit 0
exit 1
