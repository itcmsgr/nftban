#!/usr/bin/env bash
# =============================================================================
# NFTBan - Tests for v1.219.0 PR-A BotScan operator-truth contract (shell/docs)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botscan_operator_truth_contract_v219_0_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-07-09"
# meta:description="v1.219.0 PR-A (shell/docs, daemon byte-identical) BotScan first-class operator-truth contract. Behaviorally exercises the cheap-read nftban health BotScan render across enabled+active, DEGRADED/blind, and alert-mode fixtures (as REFINED in v1.229.10: asserts a blind/degraded scanner renders COVERAGE DEGRADED and derives its enforcement axis from the daemon's durable ban evidence rather than from the coverage verdict — the original 'NOT currently enforcing' wording was measured false on srv3 2026-08-25 while the scanner was actively banning; alert renders DETECT-ONLY, and the render/facts NEVER open access-log content — the cheap-read invariant). Source-asserts: counter truth-fix wiring (signals emitted counter reset+increment+passed, unique_ips passed, lines_prefiltered marked RESERVED_NO_PRODUCER), nftban status DEGRADED honesty + action-mode note + runstate read, search cache-only relabelled 'CACHE ONLY — not currently enforced', support bundle collects botscan + pattern inventory, help draws BotGuard-vs-BotScan and drops 'Automatically bans', docs (TIMERS botscan-not-botguard, README BotScan row, BotGuard-vs-BotScan + recovery-drill docs), dead config keys marked non-functional."
# meta:input="None (extracts + stubs health render; greps sources/docs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,jq"
# meta:inventory.files="cli/lib/nftban/core/nftban_botscan.sh,cli/lib/nftban/core/nftban_botscan_adaptive.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/lib/nftban_botguard_explain.sh,cli/lib/nftban/cli/cmd_support.sh,cli/lib/nftban/cli/cmd_botscan.sh,cli/lib/nftban/tests/health_strict_harness.sh"
# meta:inventory.binaries="bash,awk,grep,jq,tr"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_operator_truth_contract_v219_0_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-operator-truth"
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
BOTSCAN="$REPO/cli/lib/nftban/core/nftban_botscan.sh"
ADAPT="$REPO/cli/lib/nftban/core/nftban_botscan_adaptive.sh"
STATUS="$REPO/cli/lib/nftban/cli/cmd_status.sh"
HMOD="$REPO/cli/lib/nftban/core/nftban_health_checks_modules.sh"
HEALTH="$REPO/cli/lib/nftban/cli/cmd_health.sh"
EXPLAIN="$REPO/cli/lib/nftban/lib/nftban_botguard_explain.sh"
SUPPORT="$REPO/cli/lib/nftban/cli/cmd_support.sh"
CMD="$REPO/cli/lib/nftban/cli/cmd_botscan.sh"

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
PASS=0; FAIL=0; FAILED=()
ok(){ printf "  [PASS] %s\n" "$1"; PASS=$((PASS+1)); }
no(){ printf "  [FAIL] %s\n" "$1"; FAIL=$((FAIL+1)); FAILED+=("$1"); }
has(){ [[ "$1" == *"$2"* ]]; }
hasf(){ grep -Fq -- "$2" "$1"; }

echo "=== v1.219.0 PR-A BotScan operator-truth contract ==="

# ---- Behavioral: extract the cheap-read health render + facts and run with fixtures ----
# The REAL module, sourced under the dispatcher's strict plane (health_strict_harness.sh);
# an aborted facts read is a failure here, not a DISABLED render that passes.
# shellcheck source=cli/lib/nftban/tests/health_strict_harness.sh
source "$SCRIPT_DIR/health_strict_harness.sh"
hs_init "$SB" && ok "strict harness bound to $HMOD" || { no "strict harness: subject files missing"; exit 1; }
hs_fn_source "${HS_BOTSCAN_READERS[@]}" > "$SB/render.sh" || true
[[ -s "$SB/render.sh" ]] && ok "real facts+render definitions read from the module" || no "facts+render definitions not found"

render(){ # render <enabled> <mode> <timer:active|inactive> <health_state>
  local en="$1" mode="$2" tmr="$3" hs="$4"
  mkdir -p "$SB/conf.d/botscan" "$SB/data/botscan" "$SB/data/botscan/spool"
  printf 'BOTSCAN_ENABLED="%s"\nBOTSCAN_ACTION_MODE="%s"\n' "$en" "$mode" > "$SB/conf.d/botscan/main.conf"
  printf '{"health_state":"%s","last_run_ts":%s,"bans_emitted_total":3}\n' "$hs" "$(date +%s)" > "$SB/data/botscan/runstate.json"
  local rc=0
  NFTBAN_CONFIG_DIR="$SB" NFTBAN_DATA_DIR="$SB/data" HS_TIMER="$tmr" \
    hs_call _nftban_health_render_botscan || rc=$?
  # Recorded, not asserted here: render() runs inside $(...), where a counter is lost.
  if [[ "$rc" -ne 0 ]] || hs_err_banner; then
    printf 'render(%s,%s,%s,%s) rc=%s %s\n' "$en" "$mode" "$tmr" "$hs" "$rc" "$(hs_err_first)" >> "$SB/strict.fail"
  fi
}

out=$(render true both active OK_SCANNED_NO_BOTS)
has "$out" "HTTP Exploit Scanner (BotScan)" && ok "render: BotScan section heading" || no "render heading"
has "$out" "ENABLED + timer active" && has "$out" "enforces via blacklist_manual" && ok "render enabled+active: enforcing" || no "render enabled+active"

# ⛔ CONTRACT REFINED IN v1.229.10 — this assertion previously required the render
# to say "NOT currently enforcing" whenever health_state was DEGRADED_*.
#
# The v1.219.0 INTENT — a degraded scanner must never read as healthy — is CORRECT
# and is still asserted below. What was wrong is that the wording turned a COVERAGE
# verdict into an ENFORCEMENT claim, consulting nothing that observes enforcement.
#
# Measured false on srv3, 2026-08-25: BotScan reported DEGRADED_BUDGET_HIT while
# actively banning an xmlrpc.php flood — three attackers held in
# ip nftban blacklist_manual_ipv4 and 1,241 records in the daemon's durable
# botscan_ban_evidence.jsonl. The report called a working control blind.
#
#   "NOT ENFORCING" IS AN ENFORCEMENT CLAIM.
#   IT MUST BE BACKED BY ENFORCEMENT EVIDENCE, NOT BY A COVERAGE VERDICT.
#   DEGRADED COVERAGE != ABSENT ENFORCEMENT.
#
# So the contract keeps the no-false-green half and drops the false claim.
out=$(render true both active DEGRADED_INPUT_BLIND)
has "$out" "COVERAGE DEGRADED" \
  && ok "render DEGRADED: degradation still surfaced (no false green)" \
  || no "render DEGRADED honesty — degradation was suppressed"
if has "$out" "NOT currently enforcing"; then
  no "render DEGRADED: still asserts absent enforcement from a coverage verdict"
else
  ok "render DEGRADED: does NOT claim absent enforcement without evidence"
fi

out=$(render true alert active OK_SCANNED_NO_BOTS)
has "$out" "DETECT-ONLY" && ok "render alert-mode: DETECT-ONLY" || no "render alert-mode"

out=$(render false both inactive UNKNOWN)
has "$out" "DISABLED" && ok "render disabled: DISABLED (no bans)" || no "render disabled"

if [[ -s "$SB/strict.fail" ]]; then
  no "strict plane: a render aborted or printed the ERR banner: $(tr '\n' ';' < "$SB/strict.fail")"
else ok "strict plane: every render exited 0 with no ERR-trap banner"; fi

# ---- Cheap-read invariant: facts/render must never read access-log CONTENT ----
if grep -nE 'access\.log|access_log|/var/log/(apache|httpd|nginx)|tail .*log|grep .*access' "$SB/render.sh" >/dev/null 2>&1; then
  no "cheap-read invariant: health render reads access-log content"
else ok "cheap-read invariant: health render has NO access-log content read"; fi
# status BotScan row must also be cheap (runstate/jq/systemctl only, no access-log content)
if awk '/HTTP Exploit Scanner \(BotScan\)/,/BotGuard disabled != BotScan disabled/' "$STATUS" | grep -nE 'access\.log|tail .*/var/log|grep .*access\.log' >/dev/null 2>&1; then
  no "cheap-read invariant: status row reads access-log content"
else ok "cheap-read invariant: status row has NO access-log content read"; fi

# ---- Counter truth-fix wiring ----
# ⛔ SUPERSEDED v1.231.0 P0-B. Three arms used to live here:
#     grep -q '_BOTSCAN_SIGNALS_EMITTED=0'                       (reset present)
#     grep -q '_BOTSCAN_SIGNALS_EMITTED=$(( ... + 1 ))'          (increment present)
#     grep -q 'signals="${_BOTSCAN_SIGNALS_EMITTED:-0}"'         (value passed on)
# All three string literals were present in the source, and all three passed, for
# the entire life of the v1.219.0 counter — while both counters were numerically
# DEAD on every host. The increment ran inside the fork created by the command
# substitution that invoked nftban_botscan_analyze, so it could never reach the
# parent that read the variable. A source-text grep proved only that somebody had
# typed the line; it CERTIFIED THE BROKEN IMPLEMENTATION. They are replaced with
# a behavioral arm that exercises the same claim across a real process boundary.
#
# Full end-to-end liveness (real log fixtures, runstate.json, trend, per-cycle
# delta == batch-signal appends) is owned by
# cli/lib/nftban/tests/botscan_emission_count_truth_v1231_0_test.sh.
_ctr_sb="$SB/ctr"; mkdir -p "$_ctr_sb"
_ctr_rc=0
_ctr_out="$(bash -c '
  set -Eeuo pipefail
  export NFTBAN_DATA_DIR="$2/data" BOTSCAN_COUNTER_DIR="$2/counters" \
         NFTBAN_CONFIG_DIR="$2/noetc" BOTSCAN_ENABLED=true \
         NFTBAN_LIB_DIR="$3"
  # shellcheck source=/dev/null
  source "$1"
  nftban_botscan_load_config
  nftban_botscan_init_state
  # Mutate the counter ONLY inside a child process — the exact boundary the
  # v1.219.0 counter could not cross.
  ( nftban_botscan_counter_add signals_emitted 2
    nftban_botscan_counter_add bans_emitted 3 )
  printf "%s %s\n" \
    "$(nftban_botscan_counter_get signals_emitted)" \
    "$(nftban_botscan_counter_get bans_emitted)"
' _ "$BOTSCAN" "$_ctr_sb" "$REPO/cli/lib/nftban" 2>/dev/null)" || _ctr_rc=$?
if [[ "$_ctr_rc" -ne 0 ]]; then
  no "counter (behavioral): probe exited rc=$_ctr_rc — UNMEASURED, not a pass"
elif [[ "$_ctr_out" == "2 3" ]]; then
  ok "counter (behavioral): child-process increments reach the parent (signals=2 bans=3)"
else
  no "counter (behavioral): parent observed '$_ctr_out', expected '2 3' — counts do not cross the execution boundary"
fi
# STRUCTURAL COMPANION — ⛔ THIS ARM CANNOT PROVE LIVENESS. It only pins the shape
# of the two channels so a future edit cannot quietly reintroduce the defect class:
# a COUNT must never be returned as an exit status (mod-256, and indistinguishable
# from failure), and record_runstate must be fed the named counters.
grep -qE '^[[:space:]]*return \$banned\b' "$BOTSCAN" \
  && no "structural companion: analyze still returns a COUNT as its exit status" \
  || ok "structural companion: analyze no longer encodes a count in its exit status"
grep -q 'signals="${_BOTSCAN_SIGNALS_EMITTED:-0}"' "$BOTSCAN" && ok "structural companion: signals passed to record_runstate (shape only)" || no "signals passed"
grep -q 'unique_ips="${#_BOTSCAN_IP_HITS\[@\]}"' "$BOTSCAN" && ok "structural companion: unique_ips passed to record_runstate (shape only)" || no "unique_ips passed"
grep -q 'unique_ips_flagged_last' "$ADAPT" && ok "runstate: unique_ips_flagged_last field" || no "unique_ips field"
# v1.242: the counter has a producer now (lines read minus lines after the prefilter), so it is no longer
# marked RESERVED_NO_PRODUCER. Before the first measured scan it must still say that nothing was measured.
grep -q 'NOT_MEASURED_YET' "$ADAPT" && ! grep -q '"RESERVED_NO_PRODUCER"' "$ADAPT" \
  && ok "runstate: lines_prefiltered is measured, or says NOT_MEASURED_YET" || no "lines_prefiltered honesty"

# ---- Status honesty ----
# ⛔ REFINED v1.229.10 — same correction as the render assertion above. The
# DEGRADED branch must still exist and must still be honest about degradation,
# but it must report COVERAGE, and derive the enforcement axis from the daemon's
# durable ban evidence rather than from the coverage verdict.
# v1.240 (owner 2026-12-06): the summary words it plainly; the raw health token is still shown once in [ ].
hasf "$STATUS" "Partial — some log sources were not scanned" && ok "status: DEGRADED branch still surfaces degradation (plain words)" || no "status DEGRADED"
hasf "$STATUS" "botscan_ban_evidence.jsonl" && ok "status: enforcement axis read from durable ban evidence" || no "status enforcement evidence"
if hasf "$STATUS" "NOT currently enforcing (scanner blind/degraded)"; then
  no "status: still derives an enforcement claim from a coverage verdict"
else
  ok "status: no coverage-derived enforcement claim"
fi
hasf "$STATUS" "is not set to ban (action=alert)" && ok "status: alert-mode note (v1.240 plain words)" || no "status alert note"
hasf "$STATUS" "runstate.json" && ok "status: reads runstate (cheap counters)" || no "status runstate read"

# ---- Search relabel + kernel-authority preserved ----
hasf "$EXPLAIN" "CACHE ONLY — not currently enforced" && ok "search: cache-only relabelled" || no "search relabel"
# kernel authority not weakened: top-level STATUS still derived from nft reads (search unchanged)
grep -q 'nft get element' "$REPO/cli/lib/nftban/cli/cmd_search.sh" && ok "search: top-level still nft/kernel-authoritative" || no "search kernel authority"

# ---- Health wiring ----
grep -q '_nftban_health_render_botscan' "$HEALTH" && ok "health: BotScan render wired into nftban health" || no "health wiring"
grep -q 'nftban_health_check_botscan' "$HMOD" && ok "health: nftban_health_check_botscan present" || no "health check fn"
# must NOT touch the Go four-axis loop (ModulesJSON frozen — deferred v1.220+)
grep -q 'for mod in botguard ddos portscan loginmon botscan' "$HEALTH" && no "health: botscan wrongly added to Go four-axis loop" || ok "health: Go four-axis loop untouched (ModulesJSON frozen)"

# ---- Support bundle ----
hasf "$SUPPORT" 'mod_dir/botscan.txt' && ok "support: collects botscan.txt" || no "support botscan.txt"
hasf "$SUPPORT" 'pattern inventory' && ok "support: pattern inventory collected" || no "support patterns"
hasf "$SUPPORT" '7 modules incl. BotScan' && ok "support: module count updated" || no "support count"

# ---- Help + config honesty ----
hasf "$CMD" 'BotScan vs BotGuard' && ok "help: BotGuard-vs-BotScan distinction" || no "help distinction"
grep -q 'Automatically bans detected bot scanners' "$CMD" && no "help: stale 'Automatically bans' wording remains" || ok "help: 'always bans' wording removed"
grep -c 'NON-FUNCTIONAL / RESERVED' "$REPO/etc/nftban/conf.d/botscan/main.conf" | grep -q '[34]' && ok "config: dead keys marked non-functional" || no "config dead keys"

# ---- Docs ----
grep -q '| .nftban-botscan.timer. | Every 10min | botscan |' "$REPO/docs/systemd/TIMERS.md" && ok "docs: TIMERS botscan not attributed to botguard" || no "docs TIMERS"
grep -qi 'BotScan.*HTTP Exploit Scanner' "$REPO/README.md" && ok "docs: README BotScan row" || no "docs README"
[[ -f "$REPO/docs/operator/BOTGUARD_VS_BOTSCAN.md" ]] && ok "docs: BotGuard-vs-BotScan contract" || no "docs BotGuard-vs-BotScan"
[[ -f "$REPO/docs/operator/FALSE_POSITIVE_AND_RECOVERY_DRILL.md" ]] && ok "docs: FP recovery drill runbook" || no "docs recovery drill"

echo
echo "=== RESULTS: $PASS passed, $FAIL failed ==="
if [[ $FAIL -gt 0 ]]; then printf 'FAILED: %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
