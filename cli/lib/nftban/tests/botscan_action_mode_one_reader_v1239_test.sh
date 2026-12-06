#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: BotScan action mode has ONE reader (scanner == every status surface)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botscan_action_mode_one_reader_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-BOTSCAN-CENTRAL-ACTION-MODE-NOT-READ-BY-SCANNER (v1.239, owner 2026-11-30). Before: the scanner loader read only conf.d/botscan/main.conf + main.conf.local, while `nftban config set` writes the central nftban.conf.local and `nftban status` applied it, so status said alert while the scanner banned; only the exact value alert stopped bans (Alert, detect and any typo enforced). Drives the REAL scanner (sources core/nftban_botscan.sh in a fresh process, real loader, real nftban_botscan_analyze 404-flood + endpoint-flood decisions, ban function nftban_botscan_write_signal STUBBED to record calls) and the REAL status surfaces (nftban botscan status, botscan stats/config, the nftban status BotScan row, the nftban health BotScan block and check) on one fixture per arm. Arms: A central alert over module both -> no ban call, every surface shows alert; B main.conf.local alert over main.conf both -> no ban; B2 main.conf alert + main.conf.local ban -> ban calls (positive control: the harness sees bans); C central Alert / C2 module .local detect -> no ban call, an error naming file and value on the scanner and on every status surface, health WARNING; D unset everywhere -> both (bans). Non-vacuity: set BSM_SUBJECT_ROOT to a v1.238.4 / origin/main tree: A, C and C2 must FAIL there. Sandbox only; reserved documentation IPs; no traffic, no firewall change. Owner 2026-11-30: an applicable file that exists but is unreadable pauses enforcement (arms E, E2) and the resolved mode resumes once it is readable (E3)."
# meta:input="cli/lib/nftban/core/nftban_botscan.sh, cli/lib/nftban/lib/module_authority.sh, cli/lib/nftban/cli/cmd_botscan.sh, cli/lib/nftban/cli/cmd_status.sh, cli/lib/nftban/core/nftban_health_checks_modules.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,timeout"
# meta:inventory.files="cli/lib/nftban/core/nftban_botscan.sh,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/cli/cmd_botscan.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh"
# meta:inventory.binaries="bash,mktemp,grep,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,BSM_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_action_mode_one_reader_v1239_test"
# meta:ta.owner="botscan"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${BSM_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/core/nftban_botscan.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
has(){ [[ "$1" == *"$2"* ]]; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
unset BOTSCAN_ACTION_MODE BOTSCAN_ACTION_MODE_SOURCE NFTBAN_CONFIG_LOADED

# --- the scanner: fresh process, real loader + real analyze; the ban function is stubbed -----
cat > "$W/scan.sh" <<'SCAN'
set -Eeuo pipefail
LIB="$1"; SB="$2"
export NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LOG_DIR="$SB/log" \
       NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_RUN_DIR="$SB/run" BOTSCAN_LOG_FILE="$SB/botscan.log" \
       BOTSCAN_STATE_FILE="$SB/state.db" BOTSCAN_BATCH_SIGNAL_MODE=true BOTSCAN_VERIFY_CRAWLERS=false \
       BOTSCAN_USE_GLOBAL_WHITELIST=false BOTSCAN_PATTERNS_DIR="$SB/patterns" BOTSCAN_SHIPPED_PATTERNS_DIR=""
# shellcheck source=/dev/null
source "$LIB/core/nftban_botscan.sh"
# The processor's order (cli/sbin/nftban-botscan-processor): source the module (loads config,
# and on first load pulls in env.sh) and then nftban_botscan_check, which loads it AGAIN.
nftban_botscan_load_config
# THE ban function in batch mode (pattern / 404 via nftban_botscan_ban_ip, endpoint flood direct).
nftban_botscan_write_signal() { printf 'BAN_CALL %s %s\n' "$1" "${4:-}" >> "$SB/ban_calls"; }
nftban_botscan_shared_edge() { return 1; }
nftban_botscan_init_state
BOTSCAN_404_TRACKING=true; BOTSCAN_404_THRESHOLD=3; BOTSCAN_404_WINDOW=3600; BOTSCAN_404_BAN=3600
BOTSCAN_ENDPOINT_FLOOD_ENABLED=true; BOTSCAN_ENDPOINT_FLOOD_THRESHOLD=3; BOTSCAN_ENDPOINT_FLOOD_WINDOW=60
now=$(date +%s)
_BOTSCAN_IP_404_COUNT[192.0.2.10]=50; _BOTSCAN_IP_404_FIRST_SEEN[192.0.2.10]=$now; _BOTSCAN_IP_404_LAST_SEEN[192.0.2.10]=$now
_BOTSCAN_IP_ENDPOINT_COUNT["198.51.100.20|xmlrpc.php"]=40
_BOTSCAN_IP_ENDPOINT_FIRST_SEEN["198.51.100.20|xmlrpc.php"]=$now; _BOTSCAN_IP_ENDPOINT_LAST_SEEN["198.51.100.20|xmlrpc.php"]=$now
echo "SCANNER_MODE=${BOTSCAN_ACTION_MODE}"
rc=0; ( nftban_botscan_analyze ) || rc=$?
echo "ANALYZE_RC=$rc"
echo "--- botscan status ---"
nftban_botscan_status 2>&1 || true
SCAN

# --- the CLI surfaces, loaded the way the dispatcher loads them (env.sh first) ---------------
cli(){ # <sandbox> <consumer file> <invocation>
    env -u BOTSCAN_ACTION_MODE NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$1/log" \
        NFTBAN_DATA_DIR="$1/data" NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RUN_DIR="$1/run" \
        PATH="$W/bin:$PATH" timeout 180 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/$2' 2>/dev/null || true
        source '$LIB/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        $3" 2>&1
}
mkdir -p "$W/bin"
printf '#!/bin/sh\nexit 3\n' > "$W/bin/systemctl"; chmod 0755 "$W/bin/systemctl"

# --- nftban health BotScan block (strict dispatcher plane, shared harness) -----------------------
# shellcheck source=cli/lib/nftban/tests/health_strict_harness.sh
source "$TEST_DIR/health_strict_harness.sh"
hs_init "$W" || { echo "NOT_EXECUTED: health harness: subject files missing" >&2; exit 2; }

# fixture <name> <main.conf mode|-> <main.conf.local mode|-> <central mode|-> -> sandbox path
fixture(){
    local sb="$W/$1"
    mkdir -p "$sb/etc/conf.d/botscan" "$sb/data/botscan" "$sb/log" "$sb/cache" "$sb/run" "$sb/patterns"
    printf 'BOTSCAN_ENABLED="true"\n' > "$sb/etc/conf.d/botscan/main.conf"
    [[ "$2" != - ]] && printf 'BOTSCAN_ACTION_MODE="%s"\n' "$2" >> "$sb/etc/conf.d/botscan/main.conf"
    [[ "$3" != - ]] && printf 'BOTSCAN_ACTION_MODE="%s"\n' "$3" > "$sb/etc/conf.d/botscan/main.conf.local"
    # exactly what `nftban config set` (nftban_config_set_global) writes
    [[ "$4" != - ]] && printf '# NFTBan Local Configuration Overrides\nBOTSCAN_ACTION_MODE="%s"\n' "$4" > "$sb/etc/nftban.conf.local"
    printf '{"health_state":"OK_SCANNED_NO_BOTS","last_run_ts":%s,"bans_emitted_total":0}\n' "$(date +%s)" > "$sb/data/botscan/runstate.json"
    printf '%s' "$sb"
}

# run_arm <sandbox> -> sets SCAN, BANS, STATUS_ROW, STATS, CONFIG, HEALTH, HCHECK
run_arm(){
    local sb="$1"
    SCAN=$(env -u BOTSCAN_ACTION_MODE PATH="$W/bin:$PATH" timeout 180 bash "$W/scan.sh" "$LIB" "$sb" 2>&1)
    BANS=$(cat "$sb/ban_calls" 2>/dev/null || true)
    local _st; _st=$(cli "$sb" cli/cmd_status.sh "_status_section_protection false")
    # v1.240 plain-status: BotScan is a block of rows (header ... Details), not one row.
    STATUS_ROW=$(sed -n '/^  BotScan\.\.\./,/^    Details\.\.\./p' <<<"$_st")
    STATS=$(cli "$sb" cli/cmd_botscan.sh "_nftban_botscan_stats_json false")
    CONFIG=$(cli "$sb" cli/cmd_botscan.sh "_nftban_botscan_cmd_config false")
    HEALTH=$(NFTBAN_CONFIG_DIR="$sb/etc" NFTBAN_DATA_DIR="$sb/data" HS_TIMER=active hs_call _nftban_health_render_botscan 2>&1)
    HCHECK=$(NFTBAN_CONFIG_DIR="$sb/etc" NFTBAN_DATA_DIR="$sb/data" HS_TIMER=active hs_call _hs_check_botscan 2>&1)
}

# expect_mode <arm> <mode> : every surface shows <mode>
expect_mode(){
    local a="$1" m="$2"
    has "$SCAN" "SCANNER_MODE=$m" && ok "$a scanner: mode $m" || no "$a scanner: mode $m" "$(grep -m1 SCANNER_MODE <<<"$SCAN")"
    has "$SCAN" "Action Mode:    $m" && ok "$a nftban botscan status: $m" || no "$a nftban botscan status: $m" "$(grep -m1 'Action Mode' <<<"$SCAN")"
    has "$STATS" "Action Mode:       $m" && ok "$a nftban botscan stats: $m" || no "$a nftban botscan stats: $m" "$(grep -m1 'Action Mode' <<<"$STATS")"
    has "$CONFIG" "Action Mode:    $m" && ok "$a nftban botscan config: $m" || no "$a nftban botscan config: $m" "$(grep -m1 'Action Mode' <<<"$CONFIG")"
    has "$STATUS_ROW" "action=$m" && ok "$a nftban status: action=$m" || no "$a nftban status: action=$m" "$STATUS_ROW"
    has "$HEALTH" "action=$m" && ok "$a nftban health: action=$m" || no "$a nftban health: action=$m" "$(grep -m1 'Config:' <<<"$HEALTH")"
}
expect_no_ban(){
    [[ -z "$BANS" ]] && ok "$1 scanner: NO ban call" || no "$1 scanner: ban function was called" "$(tr '\n' ';' <<<"$BANS")"
    has "$SCAN" "Would ban 192.0.2.10" && has "$SCAN" "Would ban 198.51.100.20" \
        && ok "$1 scanner: 'would ban' record for the 404 flood and the endpoint flood" \
        || no "$1 scanner: 'would ban' record missing" "$(grep -m2 'ALERT' <<<"$SCAN" | tr '\n' ';')"
}
expect_bans(){
    has "$BANS" "BAN_CALL 192.0.2.10" && has "$BANS" "BAN_CALL 198.51.100.20" \
        && ok "$1 scanner: ban function called for both floods" || no "$1 scanner: expected ban calls" "$(tr '\n' ';' <<<"$BANS")"
}
# expect_error <arm> <value> <file> : the error names file and value on every surface
expect_error(){
    local a="$1" v="$2" f="$3" want="BOTSCAN_ACTION_MODE=\"$2\" in $3"
    has "$SCAN" "[ERROR] botscan: invalid $want" && ok "$a scanner: error names value and file" || no "$a scanner: error naming '$v' and $f" "$(grep -m1 -i 'error' <<<"$SCAN")"
    has "$SCAN" "NOT banned: invalid" && ok "$a scanner: 'would ban' record says NOT banned (invalid mode)" || no "$a scanner: would-ban record lacks the reason"
    has "$SCAN" "Mode ERROR:     invalid $want" && ok "$a nftban botscan status: error" || no "$a nftban botscan status: error" "$(grep -m1 'Mode' <<<"$SCAN")"
    has "$STATS" "Mode ERROR:        invalid $want" && ok "$a nftban botscan stats: error" || no "$a nftban botscan stats: error" "$(grep -m1 'Mode' <<<"$STATS")"
    has "$CONFIG" "Mode ERROR:     invalid $want" && ok "$a nftban botscan config: error" || no "$a nftban botscan config: error"
    has "$STATUS_ROW" "CONFIG ERROR: invalid BOTSCAN_ACTION_MODE in $f" && has "$STATUS_ROW" "action=$v" && has "$STATUS_ROW" "does NOT ban" \
        && ok "$a nftban status: CONFIG ERROR row (value + file)" || no "$a nftban status: CONFIG ERROR row" "$STATUS_ROW"
    has "$HEALTH" "CONFIG ERROR: invalid $want" && has "$HEALTH" "does NOT ban" \
        && ok "$a nftban health: CONFIG ERROR (value + file)" || no "$a nftban health: CONFIG ERROR" "$(grep -m1 'State:' <<<"$HEALTH")"
    [[ "${HCHECK%%|*}" == "1" ]] && has "$HCHECK" "CONFIG ERROR" && ok "$a health check: WARNING, names the error" || no "$a health check verdict" "$HCHECK"
}

echo "=== A: central nftban.conf.local alert over module main.conf both ==="
sb=$(fixture A both - alert); run_arm "$sb"
expect_mode A alert; expect_no_ban A

echo "=== B: main.conf.local alert over main.conf both ==="
sb=$(fixture B both alert -); run_arm "$sb"
expect_mode B alert; expect_no_ban B

echo "=== B2: main.conf alert, main.conf.local ban (positive control: bans are observed) ==="
sb=$(fixture B2 alert ban -); run_arm "$sb"
expect_mode B2 ban; expect_bans B2

echo "=== C: central 'Alert' (invalid) ==="
sb=$(fixture C both - Alert); run_arm "$sb"
expect_no_ban C; expect_error C Alert "$sb/etc/nftban.conf.local"

echo "=== C2: main.conf.local 'detect' (invalid) ==="
sb=$(fixture C2 both detect -); run_arm "$sb"
expect_no_ban C2; expect_error C2 detect "$sb/etc/conf.d/botscan/main.conf.local"

echo "=== D: unset everywhere -> both ==="
sb=$(fixture D - - -); run_arm "$sb"
expect_mode D both; expect_bans D

# expect_paused <arm> <file> : owner 2026-11-30 — an applicable file that exists but cannot be read
# pauses enforcement (it may hold the alert override); every surface says so in one line.
expect_paused(){
    local a="$1" f="$2" msg="BotScan enforcement paused: the scanner cannot read $2"
    [[ -z "$BANS" ]] && ok "$a scanner: NO ban call while paused" || no "$a scanner: ban function called while paused" "$(tr '\n' ';' <<<"$BANS")"
    has "$SCAN" "[ERROR] botscan: $msg" && ok "$a scanner: one-line paused message names the file" || no "$a scanner: paused message" "$(grep -m1 -i 'error' <<<"$SCAN")"
    has "$SCAN" "Existing bans remain active" && ok "$a scanner: says existing bans remain active" || no "$a scanner: existing-bans note missing"
    has "$SCAN" "Mode ERROR:     $msg" && ok "$a nftban botscan status: paused reason" || no "$a nftban botscan status: paused reason" "$(grep -m1 'Mode' <<<"$SCAN")"
    has "$STATUS_ROW" "ENFORCEMENT PAUSED" && has "$STATUS_ROW" "$f" && ok "$a nftban status: ENFORCEMENT PAUSED (file named)" || no "$a nftban status row" "$STATUS_ROW"
    has "$HEALTH" "$msg" && ok "$a nftban health: paused reason" || no "$a nftban health: paused reason" "$(grep -m2 -E 'State:|Config:' <<<"$HEALTH" | tr '\n' ';')"
}

echo "=== E: central nftban.conf.local exists but is unreadable (it holds alert) -> paused, never both ==="
sb=$(fixture E both - alert); chmod 000 "$sb/etc/nftban.conf.local"; run_arm "$sb"
expect_paused E "$sb/etc/nftban.conf.local"

echo "=== E2: module main.conf.local exists but is unreadable -> paused ==="
sb=$(fixture E2 both alert -); chmod 000 "$sb/etc/conf.d/botscan/main.conf.local"; run_arm "$sb"
expect_paused E2 "$sb/etc/conf.d/botscan/main.conf.local"

echo "=== E3: the central file becomes readable again -> the resolved mode (alert) resumes, no paused message ==="
chmod 0644 "$W/E/etc/nftban.conf.local"; rm -f "$W/E/ban_calls"; run_arm "$W/E"
expect_mode E3 alert; expect_no_ban E3
has "$SCAN$STATUS_ROW$HEALTH" "enforcement paused" && no "E3: paused message still shown after recovery" || ok "E3: no paused message after recovery"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
