#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - health: "Action needed" is never NONE beside a degraded BotScan (UX-12)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_readiness_module_severity_ux12_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 UX-12 (owner: the headline must not hide an actionable fault). BotScan is not in the validator JSON, so nftban health printed Upgrade readiness PASS / Action needed NONE above a BotScan block that said DEGRADED_INPUT_BLIND COVERAGE DEGRADED. nftban_render_operator_readiness takes a raise-only 6th argument (module severity, with name and detail command), and cmd_health.sh passes the code of the existing shell BotScan check (nftban_health_check_botscan). Unit arms on the renderer (PASS raised to PASS_WITH_WARN with a pointer line; FAIL and INDETERMINATE never lowered; 0, empty and non-numeric change nothing) and end-to-end arms through the real nftban_health_cmd_truth with a stub validator and BotScan fixture files: DEGRADED_INPUT_BLIND gives Action needed WARN (never NONE), OK_SCANNED_NO_BOTS keeps PASS/NONE, BotScan disabled keeps PASS/NONE, a validator degraded verdict plus a degraded BotScan stays FAIL. F arms (owner rule: never 'Findings: none' while an actionable fault exists): a degraded BotScan with no validator findings prints Findings (1) with one MODULE-BOTSCAN line naming the state and nftban botscan status; with a validator finding it prints Findings (2) and keeps the validator line unchanged; BotScan OK keeps 'Findings: none'. G arms: a stale scan and a broken hand-off behind an OK health_state also raise WARN. H arms: health check --cache-status records WARNING, not PROTECTED, beside a degraded BotScan, exit code unchanged. I arms: nftban_health_check_all evaluates BotScan. Hermetic: copied lib tree, stub validator/nft/systemctl, fixture files in mktemp, documentation-only data, no traffic, no firewall change."
#
# meta:input="stub nftban-validate JSON, BotScan config/runstate/consumer fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_STATE_DIR,NFTBAN_LOG_DIR,NFTBAN_CACHE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_readiness_module_severity_ux12_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="operator-readiness"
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
SRC_LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
for f in "$SRC_LIB/core/nftban_output.sh" "$SRC_LIB/cli/cmd_health.sh" "$SRC_LIB/core/nftban_health_checks_modules.sh"; do
    [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION_MISSING: jq" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
line_of() { grep -m1 -E "^  $1" <<<"$2" || true; }

T="$(mktemp -d "${TMPDIR:-/tmp}/ux12_health.XXXXXX")"; trap 'rm -rf "$T"' EXIT
cp -a "$SRC_LIB" "$T/lib"
mkdir -p "$T/lib/bin" "$T/etc/conf.d/botscan" "$T/data/botscan/spool" "$T/data/state" "$T/state" "$T/log" "$T/cache" "$T/stubs"
printf '#!/bin/sh\nexit 1\n' > "$T/stubs/nft"
# systemctl stub: every unit reads active (the BotScan timer included); nothing is changed.
printf '#!/bin/sh\nexit 0\n' > "$T/stubs/systemctl"
chmod 0755 "$T/stubs/nft" "$T/stubs/systemctl"
# The firewall-transition axis (it probes nft) is not under test: without its helper the
# existing `[[ -r ]]` guard in cmd_health.sh leaves its code at 0, so only BotScan can raise.
rm -f "$T/lib/core/nftban_firewall_transition_health.sh"
# Committed install transaction, so the install axis is not what raises the verdict.
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$T/state/install_state"

# ---------------------------------------------------------------------------
echo "=== U: nftban_render_operator_readiness, 6th argument (unit) ==="
unit() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$T/lib" bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        nftban_render_operator_readiness "$@"' _ "$@" 2>&1
}
P='{"status":"protected","findings":[]}'
D='{"status":"degraded","findings":[{"severity":"warn","code":"VAL-X-001","message":"m"}]}'

out=$(unit "$P" COMMITTED 0 0 0 1 "BotScan (HTTP Exploit Scanner)" "nftban botscan status")
[[ "$(line_of 'Action needed:' "$out")" =~ Action\ needed:[[:space:]]+WARN$ ]] \
    && ok "U1 protected + module 1: Action needed WARN" || bad "U1: $out"
[[ "$(line_of 'Upgrade readiness:' "$out")" =~ PASS_WITH_WARN$ ]] && ok "U1 readiness PASS_WITH_WARN" || bad "U1 readiness: $out"
grep -qF "→ BotScan (HTTP Exploit Scanner) needs attention: see its block below (details: nftban botscan status)" <<<"$out" \
    && ok "U1 pointer line names the module and the detail command" || bad "U1 pointer: $out"

for arg in 0 "" x; do
    out=$(unit "$P" COMMITTED 0 0 0 "$arg" "BotScan (HTTP Exploit Scanner)" "nftban botscan status")
    if [[ "$(line_of 'Action needed:' "$out")" =~ NONE$ ]] && ! grep -q 'needs attention' <<<"$out"; then
        ok "U2 module severity '${arg}': PASS / NONE, no pointer (unchanged)"
    else bad "U2 '${arg}': $out"; fi
done

out=$(unit "$D" COMMITTED 1 0 0 1 "BotScan (HTTP Exploit Scanner)" "nftban botscan status")
[[ "$(line_of 'Action needed:' "$out")" =~ FAIL$ && "$(line_of 'Upgrade readiness:' "$out")" =~ FAIL$ ]] \
    && ok "U3 validator degraded + module 1: still FAIL (raise-only, never lowered)" || bad "U3: $out"

out=$(unit "$P" INDETERMINATE 0 0 0 1 "BotScan (HTTP Exploit Scanner)" "nftban botscan status")
[[ "$(line_of 'Action needed:' "$out")" =~ VERIFY$ ]] \
    && ok "U4 INDETERMINATE + module 1: still VERIFY (not lowered to WARN)" || bad "U4: $out"

out=$(unit "$P" COMMITTED 0 0 0 1)
grep -qF "→ a protection module needs attention: see its block below (details: nftban health)" <<<"$out" \
    && ok "U5 no name/command given: generic pointer" || bad "U5: $out"

# ---------------------------------------------------------------------------
echo "=== E: nftban health (real nftban_health_cmd_truth, stub validator, BotScan fixtures) ==="
# mkvalidator <status> <exit code>
mkvalidator() {
    cat > "$T/lib/bin/nftban-validate" <<EOF
#!/bin/sh
cat <<'JSON'
{"schema_version":"1.84.0","status":"$1","service_state":{"nftband":"RUNNING","timer_count":4},"modules":{"blacklist":{"manual":{"state":"idle"}}},"consistency":{"kernel_vs_validator":"ok"},"counters_phase":"contract","findings":$( [[ "$1" == degraded ]] && echo '[{"severity":"warn","code":"VAL-X-001","message":"fixture"}]' || echo '[]' )}
JSON
exit $2
EOF
    chmod 0755 "$T/lib/bin/nftban-validate"
}
# botscan <enabled> <health_state> [age of the last run in seconds] [hand-off errors]
botscan() {
    printf 'BOTSCAN_ENABLED=%s\nBOTSCAN_ACTION_MODE=both\n' "$1" > "$T/etc/conf.d/botscan/main.conf"
    printf '{"health_state":"%s","last_run_ts":%s,"bans_emitted_total":3}\n' "$2" "$(( $(date +%s) - ${3:-0} ))" > "$T/data/botscan/runstate.json"
    printf '{"batch_handoff_errors":%s,"batch_consumer_stale_backlog":false}\n' "${4:-0}" > "$T/data/state/botscan_consumer_status.json"
}
render() {
    env -i HOME="$T" PATH="$T/stubs:/usr/bin:/bin" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" \
        NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_LOG_DIR="$T/log" NFTBAN_CACHE_DIR="$T/cache" \
        NFTBAN_NO_BANNER=1 timeout 120 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1   # loaded by the dispatcher in production
        source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        # Called the way the dispatcher calls it (cmd_health.sh: `nftban_health_cmd_truth ... || _hc_rc=$?`).
        _hc_rc=0; nftban_health_cmd_truth false false || _hc_rc=$?' 2>/dev/null </dev/null || true
}

mkvalidator protected 0; botscan true DEGRADED_INPUT_BLIND
out=$(render)
grep -q 'DEGRADED_INPUT_BLIND' <<<"$out" && ok "E1 precondition: the BotScan block shows DEGRADED_INPUT_BLIND" || bad "E1 precondition: $out"
a=$(line_of 'Action needed:' "$out")
if [[ -n "$a" && ! "$a" =~ NONE$ && "$a" =~ WARN$ ]]; then
    ok "E1 BotScan DEGRADED_INPUT_BLIND: '${a#  }' (never NONE)"
else bad "E1 BotScan DEGRADED_INPUT_BLIND: Action line '${a}'"; fi
grep -qF "→ BotScan (HTTP Exploit Scanner) needs attention: see its block below (details: nftban botscan status)" <<<"$out" \
    && ok "E1 pointer line to the BotScan block" || bad "E1 pointer missing"

mkvalidator protected 0; botscan true OK_SCANNED_NO_BOTS
out=$(render)
a=$(line_of 'Action needed:' "$out"); r=$(line_of 'Upgrade readiness:' "$out")
if [[ "$a" =~ NONE$ && "$r" =~ PASS$ ]] && ! grep -q 'needs attention' <<<"$out"; then
    ok "E2 BotScan OK_SCANNED_NO_BOTS: readiness unchanged ('${r#  }', '${a#  }')"
else bad "E2 BotScan OK: '$r' '$a'"; fi

mkvalidator protected 0; botscan false OK_SCANNED_NO_BOTS
out=$(render)
a=$(line_of 'Action needed:' "$out")
[[ "$a" =~ NONE$ ]] && ok "E3 BotScan disabled: Action needed NONE (unchanged)" || bad "E3 disabled: '$a'"

mkvalidator degraded 1; botscan true DEGRADED_INPUT_BLIND
out=$(render)
a=$(line_of 'Action needed:' "$out"); r=$(line_of 'Upgrade readiness:' "$out")
[[ "$a" =~ FAIL$ && "$r" =~ FAIL$ ]] && ok "E4 validator degraded + BotScan degraded: still FAIL (raise-only)" || bad "E4: '$r' '$a'"

echo "=== F: Findings is never 'none' while BotScan needs attention (owner rule) ==="
MODF="[WARN] MODULE-BOTSCAN: BotScan (HTTP Exploit Scanner) needs attention: "
mkvalidator protected 0; botscan true DEGRADED_INPUT_BLIND
out=$(render)
grep -q 'Findings: none' <<<"$out" && bad "F1 degraded BotScan + no validator findings: 'Findings: none' printed" \
    || ok "F1 degraded BotScan + no validator findings: no 'Findings: none'"
grep -qF "  Findings (1):" <<<"$out" && ok "F2 Findings (1) counts the module" || bad "F2 Findings count" "$(grep -m1 'Findings' <<<"$out")"
fl=$(grep -F "$MODF" <<<"$out")
[[ "$fl" == *"DEGRADED_INPUT_BLIND"* && "$fl" == *"(details: nftban botscan status)" ]] \
    && ok "F3 module finding names the state and the detail command" || bad "F3 module finding line: '$fl'"
mkvalidator degraded 1; botscan true DEGRADED_INPUT_BLIND
out=$(render)
grep -qF "  Findings (2):" <<<"$out" && grep -qF "[WARN] VAL-X-001: fixture" <<<"$out" && grep -qF "$MODF" <<<"$out" \
    && ok "F4 validator finding kept unchanged, module added: Findings (2)" || bad "F4 validator + module findings" "$(grep -A3 'Findings' <<<"$out")"
mkvalidator protected 0; botscan true OK_SCANNED_NO_BOTS
out=$(render)
grep -qF "  Findings: none" <<<"$out" && ! grep -qF "MODULE-BOTSCAN" <<<"$out" \
    && ok "F5 BotScan OK: Findings unchanged ('none', no module line)" || bad "F5 BotScan OK findings" "$(grep -A2 'Findings' <<<"$out")"

echo "=== G: faults behind an OK health_state (stale scan, broken hand-off) ==="
for g in "stale:172800:0:NOT SCANNING" "hand-off:0:4:HAND-OFF BROKEN"; do
    IFS=: read -r gn gage gerr gtxt <<<"$g"
    mkvalidator protected 0; botscan true OK_SCANNED_NO_BOTS "$gage" "$gerr"
    out=$(render); a=$(line_of 'Action needed:' "$out")
    [[ "$a" =~ WARN$ ]] && grep -F "$MODF" <<<"$out" | grep -F "$gtxt" >/dev/null \
        && ok "G $gn: Action needed WARN, finding says $gtxt" || bad "G $gn: '$a'"
done

echo "=== H: the recorded health result (health check --cache-status, read by nftban status) ==="
recorded() {
    rm -f "$T/cache/health/health_status.cache"
    env -i HOME="$T" PATH="$T/stubs:/usr/bin:/bin" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" \
        NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_LOG_DIR="$T/log" NFTBAN_CACHE_DIR="$T/cache" \
        NFTBAN_NO_BANNER=1 timeout 120 bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        rc=0; nftban_cmd_health check --cache-status >/dev/null 2>&1 || rc=$?; printf "RC=%s " "$rc"' 2>/dev/null </dev/null || true
    cat "$T/cache/health/health_status.cache" 2>/dev/null || echo ABSENT
}
mkvalidator protected 0
botscan true DEGRADED_INPUT_BLIND; r=$(recorded)
[[ "$r" == "RC=0 WARNING" ]] && ok "H1 degraded BotScan is recorded as WARNING (was PROTECTED), exit code still 0" || bad "H1: $r"
botscan true OK_SCANNED_NO_BOTS; r=$(recorded)
[[ "$r" == "RC=0 PROTECTED" ]] && ok "H2 BotScan OK: PROTECTED" || bad "H2: $r"
botscan false DEGRADED_INPUT_BLIND; r=$(recorded)
[[ "$r" == "RC=0 PROTECTED" ]] && ok "H3 BotScan disabled: PROTECTED" || bad "H3: $r"

echo "=== I: health diagnostics / brief / summary / nagios evaluate BotScan ==="
# The real nftban_health_check_all with every other check stubbed to OK.
all_names() {
    env -i HOME="$T" PATH="$T/stubs:/usr/bin:/bin" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" \
        NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_LOG_DIR="$T/log" NFTBAN_CACHE_DIR="$T/cache" \
        timeout 120 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        while IFS=" " read -r _ _ f; do
            case "$f" in nftban_health_check_all|nftban_health_check_botscan) ;; nftban_health_check_*) eval "$f() { return 0; }" ;; esac
        done < <(declare -F)
        rc=0; nftban_health_check_all 0 >/dev/null 2>&1 || rc=$?
        printf "rc=%s warn=%s listed=%s" "$rc" "$NFTBAN_HEALTH_WARNING_NAMES" "${#NFTBAN_HEALTH_WARNINGS[@]}"' 2>/dev/null </dev/null || true
}
botscan true DEGRADED_INPUT_BLIND; r=$(all_names)
[[ "$r" == "rc=1 warn=botscan listed=1" ]] && ok "I1 degraded BotScan: a warning named botscan" || bad "I1: $r"
botscan false DEGRADED_INPUT_BLIND; r=$(all_names)
[[ "$r" == "rc=0 warn= listed=0" ]] && ok "I2 BotScan disabled: no warning" || bad "I2: $r"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
