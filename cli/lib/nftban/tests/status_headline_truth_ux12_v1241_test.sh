#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status: the headline names a module that needs action; an old
# health result is not shown as current (UX-12)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_headline_truth_ux12_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 UX-12 (owner: the human-readable and JSON verdicts agree; the headline never hides an actionable fault). Runs the REAL cmd_status.sh in strict child shells (set -Eeuo pipefail, IFS newline/tab). (M) output_terminal with every section but SYSTEM stubbed and the real UX-5 verdict helpers fed by a validator-document fixture, a fake nftban-core feeds reader and a BotScan facts stub: BotScan DEGRADED_INPUT_BLIND puts 'Modules: DEGRADED' in the System Status headline and a SYSTEM Modules line naming botscan, its reason and its next command, with the exit code still 0 for PROTECTED; BotScan OK keeps the headline unchanged and prints Modules ACTIVE; no validator document is UNKNOWN, never clean. (B) status --brief: a health result older than the health timer bound (90600 s, from install/systemd/nftban-health.timer) or of unknown age is 'unknown'; a fresh one keeps its word; rc unchanged. (H) the Health line of the text view shows an old result with '(as of <age> ago ...)' and a fresh one unchanged. Hermetic: fixtures and stubs in mktemp, documentation-only data, no traffic, no firewall change."
#
# meta:input="health cache fixtures with set mtimes, a validator-document fixture, a fake nftban-core and function stubs in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,awk,jq,touch,date"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,awk,jq,touch,date"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CACHE_DIR,NFTBAN_STATE_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_headline_truth_ux12_v1241_test"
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
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$LIB/cli/cmd_status.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION_MISSING: jq" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_ux12.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cache/health" "$T/state" "$T/empty" "$T/fakelib/bin"
BASH_BIN="$(command -v bash)"
STRICT='set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"
NOW=$(date +%s)

# cache <value> <age seconds>: the health cache with its mtime set <age> seconds ago.
cache() {
    printf '%s\n' "$1" > "$T/cache/health/health_status.cache"
    touch -d "@$(( NOW - $2 ))" "$T/cache/health/health_status.cache"
}

# ---------------------------------------------------------------------------
echo "=== M: System Status headline and SYSTEM Modules line (= status --json verdict) ==="
# Feeds reader: master switch off -> feeds DISABLED (does not lower the verdict).
printf '#!/bin/sh\necho %s\n' "'{\"master\":false,\"feeds\":[],\"worst_state\":\"none\"}'" > "$T/fakelib/bin/nftban-core"
chmod 0755 "$T/fakelib/bin/nftban-core"
VDOC='{"status":"protected","modules":{"loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},"botguard":{"config":"disabled"},"ddos":{"config":"disabled"},"portscan":{"config":"disabled"},"blacklist":{"geoban":{"state":"idle"}}},"findings":[]}'
# term <validator doc> <botscan health_state> [action mode] [last run] [hand-off errors]: the real output_terminal; prints its output and RC.
term() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" \
        NFTBAN_CONFIG_DIR="$T/empty" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.241.0 FX_DOC="$1" FX_HS="$2" FX_MODE="${3:-both}" FX_LAST="${4:-5s}" FX_HO="${5:-0}" FX_LIB="$T/fakelib" FX_PSTATE="${FX_PSTATE:-PROTECTED}" \
        "$BASH_BIN" -c '
        set +e; source "$1" >/dev/null 2>&1; trap - ERR
        source "$NFTBAN_LIB_DIR/core/nftban_health_checks_modules.sh" >/dev/null 2>&1
        _nftban_protection_state() { echo "$FX_PSTATE"; }
        _status_package_consistency() { echo ""; }
        _status_overall_state() { echo "$1"; }
        _status_install_txn_summary() { echo "Completed successfully"; }
        _check_config_divergence() { :; }
        _nftban_health_botscan_facts() { echo "true|${FX_MODE}|active|${FX_HS}|${FX_LAST}|3|present|${FX_HO}|false"; }
        for s in install_transaction firewall_authority firewall authority services protection communication health activity timers logs requirements; do
            eval "_status_section_${s}() { :; }"
        done
        _NFTBAN_VALIDATOR_CACHE="$FX_DOC"; NFTBAN_LIB_DIR="$FX_LIB"
        '"$STRICT"'
        rc=0; out=$(output_terminal 0) || rc=$?
        printf "%s\nRC=%s\n" "$out" "$rc"' _ "$SRC" 2>&1
}
head_of() { grep -m1 'System Status' <<<"$1" || true; }

out=$(term "$VDOC" DEGRADED_INPUT_BLIND)
h=$(head_of "$out")
[[ "$h" == "  System Status — PROTECTED · Modules: DEGRADED" ]] \
    && ok "M1 BotScan DEGRADED_INPUT_BLIND: headline names the module verdict ('${h#  }')" || bad "M1 headline: '$h'"
grep -qE '^  Modules\.+ +DEGRADED — action needed' <<<"$out" && ok "M1 SYSTEM Modules line: DEGRADED — action needed" || bad "M1 Modules line: $out"
grep -qF 'botscan: DEGRADED — some log sources were not scanned (DEGRADED_INPUT_BLIND) (next: nftban botscan status)' < <(tr -s '\n ' ' ' <<<"$out") \
    && ok "M1 the module, its reason and its next command are printed" || bad "M1 module line: $out"
grep -qE '^  State\.+ +PROTECTED$' <<<"$out" && ok "M1 State line unchanged (firewall enforcement)" || bad "M1 State: $out"
[[ "$out" == *$'\nRC=0' ]] && ok "M1 exit code unchanged (0 for PROTECTED)" || bad "M1 rc: $out"
grep -q 'loginmon: ' <<<"$out" && bad "M1 an ACTIVE module was listed as needing action" || ok "M1 ACTIVE/DISABLED modules are not listed"

out=$(term "$VDOC" OK_SCANNED_NO_BOTS)
h=$(head_of "$out")
[[ "$h" == "  System Status — PROTECTED" ]] && ok "M2 BotScan OK: headline unchanged" || bad "M2 headline: '$h'"
grep -qE '^  Modules\.+ +ACTIVE$' <<<"$out" && ok "M2 SYSTEM Modules line: ACTIVE" || bad "M2 Modules: $out"

# The emergency ruleset: exit 1 (contract 26_), and the headline says what is active.
out=$(FX_PSTATE=DEGRADED:D-EMERGENCY term "$VDOC" OK_SCANNED_NO_BOTS)
h=$(head_of "$out")
[[ "$h" == *"System Status — EMERGENCY: only the emergency rules are active (SSH and whitelisted sources)" && "$h" != *PROTECTED* ]] \
    && ok "M5 emergency ruleset: the headline says that only the emergency rules are active, without PROTECTED" || bad "M5 headline: '$h'"
[[ "$out" == *$'\nRC=1' ]] && ok "M5 emergency ruleset: exit 1" || bad "M5 rc: $(tail -n 1 <<<"$out")"

# Faults behind an OK health_state: the row, the JSON verdict and the headline use the full check.
for g in "stale scan|both|172800s|0|NOT SCANNING" "broken hand-off|both|5s|4|HAND-OFF BROKEN" "paused action mode|paused|5s|0|BotScan"; do
    IFS='|' read -r gn gm gl gh gt <<<"$g"
    out=$(term "$VDOC" OK_SCANNED_NO_BOTS "$gm" "$gl" "$gh")
    [[ "$(head_of "$out")" == *" · Modules: DEGRADED" ]] && grep -F 'botscan: DEGRADED — ' < <(tr -s '\n ' ' ' <<<"$out") | grep -F "$gt" >/dev/null \
        && ok "M4 $gn with last state OK: DEGRADED in the headline, with its reason" || bad "M4 $gn: $(head_of "$out")"
done

out=$(term "" OK_SCANNED_NO_BOTS)
h=$(head_of "$out")
[[ "$h" == *"· Modules: UNKNOWN" ]] && ok "M3 no validator document: Modules UNKNOWN in the headline (never clean)" || bad "M3 headline: '$h'"

# ---------------------------------------------------------------------------
echo "=== B: status --brief 5th word, health cache freshness (bound 90600 s: 25 h day + 600 s) ==="
brief() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" \
        NFTBAN_CONFIG_DIR="$T/empty" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.241.0 FX_STATE="$1" \
        "$BASH_BIN" -c '
        set +e; source "$1" >/dev/null 2>&1; trap - ERR
        _nftban_protection_state() { echo "$FX_STATE"; }
        _status_package_consistency() { echo ""; }
        _status_overall_state() { echo "$1"; }
        nftban_stats_count_active_bans() { echo 7; }; nftban_stats_count_whitelist() { echo 3; }
        '"$STRICT"'
        rc=0; out=$(output_brief) || rc=$?
        echo "$out RC=$rc"' _ "$SRC" 2>&1
}
cache PROTECTED 60;       out=$(brief PROTECTED)
[[ "$out" == *"| protected RC=0" ]] && ok "B1 fresh PROTECTED (60 s): protected" || bad "B1: $out"
cache PROTECTED 90000;    out=$(brief PROTECTED)
[[ "$out" == *"| protected RC=0" ]] && ok "B2 PROTECTED at 90000 s (25 h day at the end of DST, inside the bound): protected" || bad "B2: $out"
cache PROTECTED 91200;    out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B2b PROTECTED at 91200 s (past the bound): unknown" || bad "B2b: $out"
cache PROTECTED 172800;   out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B3 PROTECTED 2 days old: unknown (was 'protected'), rc 0 unchanged" || bad "B3: $out"
cache ERROR 172800;       out=$(brief DEGRADED)
[[ "$out" == "DEGRADED | "*"| unknown RC=1" ]] && ok "B4 ERROR 2 days old while DEGRADED: unknown, rc 1 unchanged" || bad "B4: $out"
cache PROTECTED -600;     out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B5 mtime in the future (age cannot be established): unknown" || bad "B5: $out"

# ---------------------------------------------------------------------------
echo "=== H: status Health line, health cache freshness ==="
awk '/^_status_section_health\(\) \{/{f=1} f && /# Read from health cache/{p=1} p{print} p && /nftban_kv "Health"/{exit}' "$SRC" > "$T/hl_body.sh"
grep -q 'nftban_kv "Health"' "$T/hl_body.sh" || { echo "PRECONDITION_MISSING: Health roll-up in $SRC" >&2; exit 1; }
{ echo '_hl() {'; cat "$T/hl_body.sh"; echo '}'; } > "$T/hl.sh"
hl() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" \
        NFTBAN_CONFIG_DIR="$T/empty" NFTBAN_NO_BANNER=1 "$BASH_BIN" -c '
        set +e; source "$2" >/dev/null 2>&1; trap - ERR
        '"$STRICT"'
        nftban_kv() { printf "%s=%s\n" "$1" "$2"; }
        source "$1"; _hl' _ "$T/hl.sh" "$SRC" 2>&1
}
cache PROTECTED 60;      out=$(hl)
[[ "$out" == "Health=PROTECTED" ]] && ok "H1 fresh result unchanged" || bad "H1: $out"
cache PROTECTED 183600;  out=$(hl)
[[ "$out" == "Health=PROTECTED (as of 2d 3h ago; not refreshed by the daily health check — run: nftban health check --cache-status)" ]] \
    && ok "H2 2d 3h old result: shown with its age and the refresh command" || bad "H2: $out"
cache ERROR -600;        out=$(hl)
[[ "$out" == "Health=ERROR (age unknown; run: nftban health check --cache-status)" ]] && ok "H3 age cannot be established: '(age unknown ...)'" || bad "H3: $out"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
