#!/usr/bin/env bash
# =============================================================================
# NFTBan - Tests for v1.218.11 BotScan operator-truth V1 (shell surfacing)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botscan_operator_truth_v218_11_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-07-09"
# meta:description="Verifies the v1.218.11 shell surfacing that makes BotScan (the periodic HTTP-log exploit scanner) first-class alongside BotGuard, after the 2026-07-08 incident where BotGuard showed DISABLED while BotScan was enabled and banning via blacklist_manual_*. Extracts the nftban status BotScan render block and exercises it with enabled/disabled fixtures (asserts HTTP Exploit Scan row, ENABLED with action mode + timer state, DISABLED, and the BotGuard-independence note); asserts nftban help exposes botscan with the HTTP-Guard-vs-HTTP-Exploit-Scanner distinction; asserts nftban botscan status carries the HTTP Exploit Scanner label + timer line. Shell/display only — no Go/schema/pattern change."
# meta:input="None (extracts + stubs the status render block; greps help/botscan sources)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,grep,systemctl-stub"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/nftban_help.sh,cli/lib/nftban/cli/cmd_botscan.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_operator_truth_v218_11_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-status-surface"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
STATUS="$REPO/cli/lib/nftban/cli/cmd_status.sh"
HELP="$REPO/cli/lib/nftban/nftban_help.sh"
BOTSCAN="$REPO/cli/lib/nftban/cli/cmd_botscan.sh"

SANDBOX=$(mktemp -d); trap 'rm -rf "$SANDBOX"' EXIT
PASS=0; FAIL=0; FAILED=()
ok(){ printf "  [PASS] %s\n" "$1"; PASS=$((PASS+1)); }
no(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); FAILED+=("$1"); }
has(){ [[ "$1" == *"$2"* ]]; }

# Extract the BotScan render block from cmd_status.sh.
awk '/# HTTP Exploit Scanner \(BotScan\)/{c=1} c{print} /BotGuard disabled != BotScan disabled/{exit}' "$STATUS" > "$SANDBOX/block.sh"
[[ -s "$SANDBOX/block.sh" ]] && ok "status BotScan render block present" || no "status BotScan render block MISSING"

# v1.241 U16: the header word is the status --json verdict, read by _status_verdict_pick from
# the section's verdict lines ($_vd). The REAL helpers come from cmd_status.sh; the verdict
# line is a fixture (render's 4th argument), as _status_section_protection would pass it.
sed -n '/^_status_verdict_pick() {/,/^}/p; /^_status_verdict_next_row() {/,/^}/p' "$STATUS" > "$SANDBOX/helpers.sh"
grep -q '^_status_verdict_pick' "$SANDBOX/helpers.sh" && ok "status verdict helpers present" || no "status verdict helpers MISSING"

# Render harness: wrap the block in a function with config + systemctl stubs.
render() {  # render <enabled> <action_mode> <timer-active:1|0> <verdict line>
  local en="$1" mode="$2" tmr="$3"
  printf '%s\n' "$4" > "$SANDBOX/verdict"
  mkdir -p "$SANDBOX/conf.d/botscan"
  printf 'BOTSCAN_ENABLED="%s"\nBOTSCAN_ACTION_MODE="%s"\n' "$en" "$mode" > "$SANDBOX/conf.d/botscan/main.conf"
  STIMER="$tmr" bash -c '
    set +e
    NFTBAN_CONFIG_DIR="'"$SANDBOX"'"
    # v1.239: the block resolves the action mode through lib/module_authority.sh — the subject tree, not /usr/lib.
    NFTBAN_LIB_DIR="'"$REPO/cli/lib/nftban"'"
    _source_local(){ source "$1"; }
    source "'"$SANDBOX/helpers.sh"'"; _vd=$(cat "'"$SANDBOX/verdict"'")
    systemctl(){ [ "${STIMER:-0}" = 1 ] && return 0 || return 1; }
    render(){
      '"$(cat "$SANDBOX/block.sh")"'
    }
    render
  '
}

echo "=== v1.218.11 BotScan operator-truth ==="

# v1.240 (owner 2026-12-06) plain-words rows; v1.241 U16: the leading word is the verdict —
# "BotScan.... ACTIVE · <action> · Timer <state>", "DISABLED — periodic web access-log scanning · <reason>";
# the raw mode stays as (action=<mode>).
out=$(render true ban 1 "botscan|ACTIVE|OK_SCANNED_NO_BOTS|-")
has "$out" "BotScan....."      && ok "enabled: BotScan row rendered"            || no "enabled: row"
has "$out" "ACTIVE · Bans"     && ok "enabled: shows the verdict (ACTIVE) + what it does" || no "enabled: ACTIVE · Bans"
has "$out" "action=ban"        && ok "enabled: shows action mode"              || no "enabled: action mode"
has "$out" "Timer active"      && ok "enabled: shows timer active"             || no "enabled: timer state"

out=$(render true ban 0 "botscan|FAILED|enabled but nftban-botscan.timer is not active|nftban timers")
has "$out" "FAILED · Bans · Timer stopped" && has "$out" "(next: nftban timers)" && ok "enabled+timer-off: FAILED, timer stopped, next command" || no "timer stopped"

out=$(render false both 0 "botscan|DISABLED|turned off in the configuration|-")
has "$out" "BotScan....." && has "$out" "DISABLED — periodic web access-log scanning · turned off in the configuration" && ok "disabled: row shows DISABLED" || no "disabled: row"

# BotGuard row says what it is (live HTTP request protection) — independent of BotScan
grep -q 'live HTTP request protection' "$STATUS" && ok "status: BotGuard described as live HTTP request protection" || no "status: BotGuard description"

# help exposes botscan + the distinction
help=$(cat "$HELP")
has "$help" "botscan" && ok "help: lists botscan" || no "help: botscan"
has "$help" "HTTP Exploit Scanner" && ok "help: HTTP Exploit Scanner label" || no "help: label"
grep -qiE 'independent of botguard|BotGuard is disabled' "$HELP" && ok "help: BotGuard-independence stated" || no "help: independence"

# botscan status carries the label + timer line
bs=$(cat "$BOTSCAN")
has "$bs" "HTTP Exploit Scanner (BotScan)" && ok "botscan status: HTTP Exploit Scanner label" || no "botscan status: label"
grep -q 'Timer:.*nftban-botscan.timer' "$BOTSCAN" && ok "botscan status: timer state line" || no "botscan status: timer"

echo
echo "=== RESULTS: $PASS passed, $FAIL failed ==="
if [[ $FAIL -gt 0 ]]; then printf 'FAILED: %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
