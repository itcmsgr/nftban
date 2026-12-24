#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: the recorded Health line does not contradict the live module states
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_health_recorded_vs_live_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_health_recorded_vs_live_v1242_test"
# meta:ta.owner="status"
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
# meta:description="The Health line of nftban status shows the last recorded result. R: a module in use that is FAILED or UNKNOWN now is named on that line, with the recorded word, its age and the words 'last recorded result'; a clean, a switched-off and a degraded module change nothing. W: output_terminal passes the live module states to the line. K: the housekeeping warnings (auditor_acls, cli_errors) never change the health word and are named in the health section of the text and of --json; every other warning keeps the JSON word warnings. Real cmd_status.sh and real checks in a sandbox; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_health_checks_core.sh,cli/lib/nftban/core/nftban_health_checks_config.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/conf.d" "$W/state" "$W/log" "$W/cache/health" "$W/stubs"
for s in nft systemctl; do printf '#!/bin/sh\nexit 0\n' > "$W/stubs/$s"; done
printf '#!/bin/sh\nexit 0\n' > "$W/stubs/getfacl"                             # no ACL entry printed
printf '#!/bin/sh\n[ -e "%s/noauditor" ] && exit 2; exit 0\n' "$W" > "$W/stubs/getent"
chmod 755 "$W/stubs/"*; touch "$W/noauditor"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=FRESH\nCONFLICTS=\n' > "$W/state/install_state"
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="${LIBDIR:-$LIB}" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 LINES_IN="${LINES_IN:-}" WN="${WN:-}" EN="${EN:-}" RC="${RC:-0}" NC="${NC:-0}" \
        timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
# Args: recorded word ("" = none), age in minutes, module lines. Prints the Health and Housekeeping lines.
health() {
    rm -f "$W/cache/health/health_status.cache"
    # Without root the binary check of status logs a CLI error itself: start sections R clean.
    [[ -e "$W/keeplog" ]] || rm -f "$W/log/cli-errors.log"
    [[ -z "$1" ]] || { echo "$1" > "$W/cache/health/health_status.cache"; touch -d "-$2 minutes" "$W/cache/health/health_status.cache"; }
    LINES_IN="$3" box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set -Eeuo pipefail
        nftban_kv() { printf "%s=%s\n" "$1" "$2"; }
        _status_section_health PROTECTED 1 "$LINES_IN"' | grep -E '^(Health|Housekeeping)='
}
is() { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
ALL='loginmon|ACTIVE|-|-
ddos|DISABLED|turned off|-
portscan|DEGRADED|x|-
geoban|NOT CONFIGURED|x|-'

echo "=== R: recorded word and live state ==="
is "R1 nothing failed: the line is unchanged" "$(health PROTECTED 180 "$ALL")" "Health=PROTECTED"
is "R2 FAILED and UNKNOWN now" "$(health PROTECTED 180 "$ALL"$'\nbotguard|FAILED|x|-\nfeeds|UNKNOWN|x|-')" \
    "Health=PROTECTED (as of 3h 0m ago) — this is the last recorded result; now: botguard FAILED, feeds UNKNOWN — run: nftban health"
is "R3 a recorded WARNING keeps its word" "$(health WARNING 60 'ddos|FAILED|x|-')" \
    "Health=WARNING (as of 1h 0m ago) — this is the last recorded result; now: ddos FAILED — run: nftban health"
o="$(health PROTECTED 5000 'ddos|UNKNOWN|x|-')"
[[ "$o" == "Health=PROTECTED (as of 3d "*"not refreshed by the daily health check"*"— this is the last recorded result; now: ddos UNKNOWN — run: nftban health" ]] \
    && ok "R4 an old result keeps its age text" || bad "R4 $o"
is "R5 no recorded result" "$(health "" 0 'ddos|FAILED|x|-')" "Health=UNKNOWN (no health check result recorded); now: ddos FAILED — run: nftban health"

echo "=== W: nftban status passes the live states ==="
echo PROTECTED > "$W/cache/health/health_status.cache"
o="$(box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
    for f in $(compgen -A function | grep "^_status_section_"); do [[ $f == _status_section_health ]] || eval "$f() { :; }"; done
    _status_package_consistency() { :; }; _nftban_protection_state() { echo PROTECTED; }; nftban_validator_json_routed() { echo "{}"; }
    _status_verdict_validator_lines() { echo "botguard|FAILED|x|-"; }; _status_verdict_feeds_line() { :; }; _status_verdict_botscan_line() { :; }
    nftban_kv() { printf "%s=%s\n" "$1" "$2"; }
    output_terminal' | grep '^Health=')"
[[ "$o" == "Health=PROTECTED (as of "*"now: botguard FAILED"* ]] && ok "W1 $o" || bad "W1 '$o'"

echo "=== K: housekeeping warnings ==="
NOW="$(date '+%Y-%m-%d %H:%M:%S')"; touch "$W/keeplog"
printf 'ERROR: %s x\nERROR: %s y\n' "$NOW" "$NOW" > "$W/log/cli-errors.log"
T1=" (not a protection fault; details: nftban health diagnostics)"
is "K1 text: cli_errors, the health word stays" "$(health PROTECTED 1 "$ALL")" $'Health=PROTECTED\nHousekeeping=⚠ WARNING: cli_errors'"$T1"
rm -f "$W/noauditor"
is "K2 text: both" "$(health PROTECTED 1 "$ALL")" $'Health=PROTECTED\nHousekeeping=⚠ WARNING: auditor_acls, cli_errors'"$T1"
for _ in 1 2 3 4; do printf 'ERROR: %s z\n' "$NOW" >> "$W/log/cli-errors.log"; done
is "K3 text: many CLI errors are an ERROR" "$(health PROTECTED 1 "$ALL")" $'Health=PROTECTED\nHousekeeping=⚠ ERROR: auditor_acls, cli_errors'"$T1"
# A library directory whose check run reports what the test says.
mkdir -p "$W/lib/core"
for d in "$LIB"/*; do n="${d##*/}"; case "$n" in core|tests) ;; *) ln -s "$d" "$W/lib/$n" ;; esac; done
for d in "$LIB/core"/*; do n="${d##*/}"; case "$n" in nftban_health.sh|nftban_firewall_transition_health.sh) ;; *) ln -s "$d" "$W/lib/core/$n" ;; esac; done
cat > "$W/lib/core/nftban_health.sh" <<'EOF'
nftban_health_check_all() { NFTBAN_HEALTH_WARNING_NAMES="$WN" NFTBAN_HEALTH_ERROR_NAMES="$EN" NFTBAN_HEALTH_NOTCHECKED_COUNT="$NC"; return "$RC"; }
EOF
# Args: health exit, names that warn, names that fail, not-checked count. Prints [status, exit_code, housekeeping_warnings].
json() {
    RC="$1" WN="$2" EN="$3" NC="$4" LIBDIR="$W/lib" box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
        _unit_is_active() { return 1; }; nftban_nft_count_set() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }; _nftban_count_rules() { echo 1; }; _nftban_protection_state() { echo PROTECTED; }
        output_json' | jq -c '.health | [.status, .exit_code, .housekeeping_warnings]' 2>&1
}
is "K4 json: only housekeeping warnings" "$(json 1 "auditor_acls cli_errors" "" 0)" '["protected",1,["auditor_acls","cli_errors"]]'
is "K5 json: another warning too" "$(json 1 "auditor_acls limiter_capacity" "" 0)" '["warnings",1,["auditor_acls"]]'
is "K6 json: a protection was not checked" "$(json 1 "cli_errors" "" 1)" '["unknown",1,["cli_errors"]]'
is "K7 json: an error stays an error" "$(json 2 "auditor_acls" "cli_errors" 0)" '["errors",2,["auditor_acls","cli_errors"]]'
is "K8 json: clean" "$(json 0 "" "" 0)" '["protected",0,[]]'

echo "=== status_health_recorded_vs_live_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
