#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status: health is health, enforcement is enforcement (SB1-SB3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_health_enforcement_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 owner SB1-SB3 (STATUS_BRIEF_DECISION_DOC 2026-12-13). Runs the REAL cmd_status.sh code in strict child shells (set -Eeuo pipefail, IFS newline/tab): output_brief (sourced) and, extracted from the shipped file by their own lines, the status Health roll-up and the status --json health block; plus the soak-check status reader extracted from scripts/nftban-soak-check.sh. Negative arms: a health ERROR while PROTECTED is 'errors' (brief), 'ERROR' (Health line) and \"errors\" (JSON), never relabelled protected/info/'OK (info notices)'; no health result is unknown, never derived from the enforcement state; the soak check passes on health.enforcement PROTECTED and records the health result as INFO, fails on DEGRADED, and keeps the old rule for a document without health.enforcement. Exit codes of status --brief are unchanged. In-memory/hermetic: fixture files and function stubs only, no traffic, no firewall change."
#
# meta:input="health cache fixtures, a nftban_health.sh stub and JSON documents in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sed,awk,jq,python3"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,scripts/nftban-soak-check.sh"
# meta:inventory.binaries="bash,sed,awk,jq,python3"
# meta:inventory.env_vars="NFTBAN_CACHE_DIR,NFTBAN_STATE_DIR,NFTBAN_LIB_DIR,NFTBAN_TEST_SUBJECT_LIB"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_health_enforcement_split_v1241_test"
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
SRC="${NFTBAN_TEST_SUBJECT_LIB:-$LIB}/cli/cmd_status.sh"
SOAK="$(cd "$LIB/../../.." && pwd)/scripts/nftban-soak-check.sh"
for f in "$SRC" "$SOAK"; do [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }; done
for b in jq python3; do command -v "$b" >/dev/null 2>&1 || { echo "PRECONDITION_MISSING: $b" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_sb.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cache/health" "$T/state" "$T/empty" "$T/lib/core"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$T/state/install_state"   # a host where NFTBan may write rules
BASH_BIN="$(command -v bash)"
STRICT='set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"

cache() { if [[ -n "$1" ]]; then printf '%s\n' "$1" > "$T/cache/health/health_status.cache"; else rm -f "$T/cache/health/health_status.cache"; fi; }

# ---------------------------------------------------------------------------
echo "=== SB1/SB2: status --brief 5th word = health only; rc from enforcement ==="
# brief <enforcement>: the real output_brief from the sourced cmd_status.sh.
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
cache ERROR;     out=$(brief PROTECTED)
[[ "$out" == "PROTECTED | v"*" | 7 banned | 3 whitelisted | errors RC=0" ]] && ok "B1 health ERROR while PROTECTED: 'errors', rc 0 (was 'info')" || bad "B1: $out"
cache CRITICAL;  out=$(brief PROTECTED)
[[ "$out" == *"| errors RC=0" ]] && ok "B2 CRITICAL while PROTECTED: errors" || bad "B2: $out"
cache WARNING;   out=$(brief PROTECTED)
[[ "$out" == *"| info RC=0" ]] && ok "B3 WARNING: info (Option B keeps info for warnings)" || bad "B3: $out"
cache PROTECTED; out=$(brief PROTECTED)
[[ "$out" == *"| protected RC=0" ]] && ok "B4 cache PROTECTED (health check writer): protected" || bad "B4: $out"
cache OK;        out=$(brief PROTECTED)
[[ "$out" == *"| protected RC=0" ]] && ok "B5 cache OK (banner writer): protected" || bad "B5: $out"
cache "";        out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B6 no health result while PROTECTED: unknown, not derived 'protected'" || bad "B6: $out"
cache UNKNOWN;   out=$(brief DOWN)
[[ "$out" == "DOWN | "*"| unknown RC=2" ]] && ok "B7 UNKNOWN cache while DOWN: unknown (not derived 'errors'), rc 2 unchanged" || bad "B7: $out"
cache "garbled"; out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B8 unrecognised cache value: unknown (was 'protected')" || bad "B8: $out"
cache PROTECTED; out=$(brief DEGRADED)
[[ "$out" == "DEGRADED | "*"| protected RC=1" ]] && ok "B9 DEGRADED with a clean health result: rc 1 unchanged" || bad "B9: $out"

# ---------------------------------------------------------------------------
echo "=== SB1/SB2: status Health roll-up line ==="
# The roll-up exactly as shipped: from the cache read in _status_section_health to its nftban_kv line.
# v1.241 UX-12: the cache read moved to _status_health_cache_read (with a freshness bound),
# so the roll-up starts at its "Read from health cache" comment and the sourced file
# supplies that helper.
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
cache ERROR;     out=$(hl)
[[ "$out" == "Health=ERROR" ]] && ok "H1 health ERROR: Health line says ERROR (was 'OK (info notices)' while PROTECTED)" || bad "H1: $out"
cache "";        out=$(hl)
[[ "$out" == "Health=UNKNOWN (no health check result recorded)" ]] && ok "H2 no health result: UNKNOWN, not derived from the State" || bad "H2: $out"
cache PROTECTED; out=$(hl)
[[ "$out" == "Health=PROTECTED" ]] && ok "H3 clean result unchanged" || bad "H3: $out"
grep -q 'info notices' "$T/hl_body.sh" && bad "H4 the 'OK (info notices)' relabel is still in the roll-up" || ok "H4 no relabel left in the roll-up"

has() { [[ "$1" == *"$2"* ]]; }

# ---------------------------------------------------------------------------
echo "=== SB3: status --json health.status from the health exit; health.enforcement ==="
awk '/local health_exit=0 _health_ran=0/{p=1} /# Memory protection state for JSON/{exit} p{print}' "$SRC" > "$T/js_body.sh"
grep -q 'nftban_health_check_all' "$T/js_body.sh" || { echo "PRECONDITION_MISSING: JSON health block in $SRC" >&2; exit 1; }
{ echo '_js() { local json_base_state="$1"'; cat "$T/js_body.sh"; echo 'echo "$health_status|$health_exit"; }'; } > "$T/js.sh"
printf 'nftban_health_check_all() { return "$FX_RC"; }\n' > "$T/lib/core/nftban_health.sh"
js() {  # <enforcement> <health rc> [lib dir]
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="${3:-$T/lib}" FX_RC="$2" "$BASH_BIN" -c '
        '"$STRICT"'
        source "$1"; _js "$2"' _ "$T/js.sh" "$1" 2>&1
}
out=$(js PROTECTED 2)
[[ "$out" == "errors|2" ]] && ok "J1 health exit 2 while PROTECTED: \"errors\", exit_code 2 (was \"protected\")" || bad "J1: $out"
out=$(js PROTECTED 1);  [[ "$out" == "warnings|1" ]] && ok "J2 exit 1: warnings" || bad "J2: $out"
out=$(js DEGRADED 0);   [[ "$out" == "protected|0" ]] && ok "J3 exit 0: protected" || bad "J3: $out"
out=$(js PROTECTED 0 "$T/empty")
[[ "$out" == "unknown|0" ]] && ok "J4 no health library: unknown (was protected)" || bad "J4: $out"
if grep -q 'health_status="protected"' "$T/js_body.sh" && ! grep -q 'json_base_state.*PROTECTED.*errors' "$T/js_body.sh"; then
    ok "J5 no PROTECTED relabel in the JSON health block"
else bad "J5 JSON health block still relabels"; fi
# The emitted members: status, then enforcement (= top-level status), then exit_code.
if awk '/echo "  \\"health\\": \{"/{f=1;next} f{print; if(++n==3) exit}' "$SRC" | tr -d ' ' > "$T/members"; then :; fi
if [[ "$(sed -n 1p "$T/members")" == 'echo"\"status\":\"$health_status\","' \
   && "$(sed -n 2p "$T/members")" == 'echo"\"enforcement\":\"$(_status_enforcement_word"$json_runtime_raw")\","' \
   && "$(sed -n 3p "$T/members")" == 'echo"\"exit_code\":$health_exit,"' ]]; then
    ok "J6 health object emits status, enforcement (from the runtime state), exit_code"
else bad "J6 health members: $(tr '\n' ' ' < "$T/members")"; fi
# The rendered fragment is valid JSON with the expected values.
frag=$(json_base_state=PROTECTED health_status=errors health_exit=2 "$BASH_BIN" -c '
    printf "{\"status\": \"%s\", \"enforcement\": \"%s\", \"exit_code\": %s}" "$health_status" "$json_base_state" "$health_exit"')
[[ "$(jq -r '[.status,.enforcement,(.exit_code|tostring)]|join(",")' <<<"$frag" 2>/dev/null)" == "errors,PROTECTED,2" ]] \
    && ok "J7 the health/enforcement pair reads back with jq" || bad "J7: $frag"

# ---------------------------------------------------------------------------
echo "=== contract 26_ D2/D4: cannot inspect = DOWN:D-UNVERIFIED -> UNKNOWN; confirmed DOWN -> UNPROTECTED ==="
# reader <validator bin> <routed output>: the real _nftban_protection_state_validator,
# captured exactly as its callers capture it (`$(...) || true`).
reader() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" \
        NFTBAN_CONFIG_DIR="$T/empty" NFTBAN_NO_BANNER=1 FX_BIN="$1" FX_OUT="$2" \
        "$BASH_BIN" -c '
        set +e; source "$1" >/dev/null 2>&1; trap - ERR
        _NFTBAN_VALIDATOR_BIN="$FX_BIN"; _NFTBAN_VALIDATOR_CACHE=""
        nftban_validator_json_routed() { printf "%s" "$FX_OUT"; }
        '"$STRICT"'
        rc=0; raw=$(_nftban_protection_state 2>/dev/null) || rc=$?
        echo "$raw RC=$rc WORD=$(_status_enforcement_word "$raw")"' _ "$SRC" 2>&1
}
printf '#!/bin/sh\nexit 0\n' > "$T/validator"; chmod +x "$T/validator"
out=$(reader "$T/no-such-validator" "")
[[ "$out" == "DOWN:D-UNVERIFIED RC=1 WORD=UNKNOWN" ]] && ok "E1 validator missing: DOWN:D-UNVERIFIED, rc 1, enforcement UNKNOWN" || bad "E1: $out"
out=$(reader "$T/validator" "")
[[ "$out" == "DOWN:D-UNVERIFIED RC=1 WORD=UNKNOWN" ]] && ok "E2 validator empty output: UNKNOWN" || bad "E2: $out"
out=$(reader "$T/validator" "not json {")
[[ "$out" == "DOWN:D-UNVERIFIED RC=0 WORD=UNKNOWN" ]] && ok "E3 unparseable validator output: UNKNOWN (not UNPROTECTED)" || bad "E3: $out"
out=$(reader "$T/validator" '{"schema_version":"1.84.0","status":"down","findings":[]}')
[[ "$out" == "DOWN RC=0 WORD=UNPROTECTED" ]] && ok "E4 validator down (confirmed): DOWN, enforcement UNPROTECTED" || bad "E4: $out"
out=$(reader "$T/validator" '{"schema_version":"1.84.0","status":"protected","findings":[]}')
[[ "$out" == "PROTECTED RC=0 WORD=PROTECTED" ]] && ok "E5 protected unchanged" || bad "E5: $out"
out=$(reader "$T/validator" '{"schema_version":"1.84.0","status":"degraded","findings":[{"code":"VAL-CHAIN-001","severity":"error"}]}')
[[ "$out" == "DEGRADED:D-CHAIN RC=0 WORD=DEGRADED" ]] && ok "E6 degraded unchanged (reason kept)" || bad "E6: $out"
cache PROTECTED; out=$(brief "DOWN:D-UNVERIFIED")
[[ "$out" == "DOWN:D-UNVERIFIED | "*" RC=2" ]] && ok "E7 brief: first field DOWN:D-UNVERIFIED, exit 2 unchanged" || bad "E7: $out"
# The SYSTEM section words (State + Firewall lines) from the real _status_section_system.
sysline() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_STATE_DIR="$T/state" NFTBAN_CONFIG_DIR="$T/empty" \
        NFTBAN_NO_BANNER=1 FX_STATE="$1" "$BASH_BIN" -c '
        set +e; source "$1" >/dev/null 2>&1; trap - ERR; set +eE
        _status_install_txn_summary() { echo "COMMITTED"; }; _check_config_divergence() { :; }
        _status_section_system "$FX_STATE" "$FX_STATE" "CONSISTENT|package and installed files match|-" 2>/dev/null' _ "$SRC" 2>&1
}
out=$(sysline "DOWN:D-UNVERIFIED")
has "$out" "State............... DOWN (D-UNVERIFIED) — UNKNOWN" && has "$out" "UNKNOWN: the firewall state could not be inspected" \
    && ok "E8 text: cannot inspect reads UNKNOWN on the State and Firewall lines" || bad "E8: $out"
out=$(sysline "DOWN")
has "$out" "State............... DOWN — UNPROTECTED" && has "$out" "UNPROTECTED: this host is not protected" \
    && ok "E9 text: confirmed DOWN reads UNPROTECTED" || bad "E9: $out"
# v1.242: only the two lines of this test; the Forwarding line describes the host that runs it.
out=$(sysline "PROTECTED" | grep -E "^  (State|Firewall)\.")
has "$out" "State............... PROTECTED" && ! has "$out" "UNPROTECTED" && ! has "$out" "UNKNOWN" \
    && ok "E10 text: PROTECTED unchanged" || bad "E10: $out"
DISP="$(cd "$LIB/../../.." && pwd)/cli/sbin/nftban"
grep -q 'DOWN:D-UNVERIFIED|UNKNOWN) echo "  Protection:  UNKNOWN' "$DISP" \
    && ok "E11 dashboard: cannot inspect shows UNKNOWN, not UNPROTECTED" || bad "E11 dashboard case missing in $DISP"

echo "=== validator statuses of the boot work: emergency (exit 1), unknown (exit 2) ==="
out=$(reader "$T/validator" '{"schema_version":"1.84.0","status":"emergency","findings":[]}')
[[ "$out" == "DEGRADED:D-EMERGENCY RC=0 WORD=EMERGENCY" ]] && ok "E12 validator emergency: DEGRADED:D-EMERGENCY, enforcement EMERGENCY (was DOWN)" || bad "E12: $out"
out=$(reader "$T/validator" '{"schema_version":"1.84.0","status":"unknown","findings":[]}')
[[ "$out" == "DOWN:D-UNVERIFIED RC=0 WORD=UNKNOWN" ]] && ok "E13 validator unknown: DOWN:D-UNVERIFIED, enforcement UNKNOWN" || bad "E13: $out"
cache PROTECTED; out=$(brief "DEGRADED:D-EMERGENCY")
[[ "$out" == "DEGRADED:D-EMERGENCY | "*" RC=1" ]] && ok "E14 brief: emergency is DEGRADED:D-EMERGENCY, exit 1" || bad "E14: $out"
out=$(sysline "DEGRADED:D-EMERGENCY")
has "$out" "State............... DEGRADED (D-EMERGENCY) — EMERGENCY (services closed)" && has "$out" "EMERGENCY: emergency ruleset active, public services closed" \
    && ok "E15 text: emergency reads EMERGENCY (services closed)" || bad "E15: $out"
out=$(sysline "DEGRADED:D-CHAIN")
has "$out" "State............... DEGRADED (D-CHAIN)" && ! has "$out" "EMERGENCY" && has "$out" "protection is reduced" \
    && ok "E16 text: an ordinary DEGRADED is not called EMERGENCY" || bad "E16: $out"
grep -q 'DEGRADED:D-EMERGENCY) echo "  Protection:  EMERGENCY — only the emergency rules are active' "$DISP" \
    && ok "E17 dashboard: emergency says that only the emergency rules are active" || bad "E17 dashboard emergency case missing"
w=""; for s in PROTECTED PROTECTED:converging DEGRADED:D-CHAIN DEGRADED:D-PACKAGE DEGRADED:D-EMERGENCY DOWN DOWN:D-UNVERIFIED garbage; do
    w+="$s=$(env -i PATH=/usr/bin:/bin NFTBAN_LIB_DIR="$LIB" "$BASH_BIN" -c 'set +e; source "$1" >/dev/null 2>&1; _status_enforcement_word "$2"' _ "$SRC" "$s");"
done
[[ "$w" == "PROTECTED=PROTECTED;PROTECTED:converging=PROTECTED;DEGRADED:D-CHAIN=DEGRADED;DEGRADED:D-PACKAGE=DEGRADED;DEGRADED:D-EMERGENCY=EMERGENCY;DOWN=UNPROTECTED;DOWN:D-UNVERIFIED=UNKNOWN;garbage=UNKNOWN;" ]] \
    && ok "E18 enforcement word table (contract 26_ §4)" || bad "E18: $w"

# ---------------------------------------------------------------------------
echo "=== soak check: enforcement decides the check, health is INFO ==="
awk '/^SOAK_STATUS_PY=/{p=1} p{print} p && /^soak_record_status_check\(\) \{/{g=1} g && /^\}/{exit}' "$SOAK" > "$T/soak.sh"
grep -q '^soak_record_status_check() {' "$T/soak.sh" || { echo "PRECONDITION_MISSING: soak_record_status_check in $SOAK" >&2; exit 1; }
soak() {
    env -i PATH="/usr/bin:/bin" "$BASH_BIN" -c '
        set -Eeuo pipefail
        record() { echo "$1|$2|$3"; }
        source "$1"; soak_record_status_check validator_status "$2"' _ "$T/soak.sh" "$1" 2>&1 | tr '\n' ';'
}
out=$(soak '{"status":"PROTECTED","health":{"status":"errors","enforcement":"PROTECTED","exit_code":2}}')
[[ "$out" == "PASS|validator_status|enforcement=PROTECTED;INFO|validator_status_health|health=errors;" ]] && ok "K1 enforcement PROTECTED + health errors: PASS + INFO health=errors" || bad "K1: $out"
out=$(soak '{"health":{"status":"protected","enforcement":"DEGRADED"}}')
[[ "$out" == "FAIL|validator_status|enforcement=DEGRADED;INFO|validator_status_health|health=protected;" ]] && ok "K2 enforcement DEGRADED: FAIL" || bad "K2: $out"
out=$(soak '{"health":{"status":"protected"}}')
[[ "$out" == "PASS|validator_status|protected;" ]] && ok "K3 older CLI (no enforcement), status protected: PASS as before" || bad "K3: $out"
out=$(soak '{"health":{"status":"warnings"}}')
[[ "$out" == "FAIL|validator_status|warnings;" ]] && ok "K4 older CLI, warnings: FAIL as before" || bad "K4: $out"
out=$(soak '{"health":{"status":"idle"}}')
[[ "$out" == "FAIL|validator_status|idle;" ]] && ok "K5 'idle' (never emitted) no longer passes" || bad "K5: $out"
out=$(soak '{}');          [[ "$out" == "FAIL|validator_status|unknown;" ]] && ok "K6 empty document: FAIL unknown" || bad "K6: $out"
out=$(soak 'garbage');     [[ "$out" == "FAIL|validator_status|unknown;" ]] && ok "K7 unparseable output: FAIL unknown" || bad "K7: $out"
out=$(soak '{"health":{"status":"x\"|y","enforcement":"PRO|TECTED"}}')
[[ "$out" == FAIL\|validator_status\|enforcement=* && "$out" != *PASS* ]] && ok "K8 a separator inside a value cannot forge PASS" || bad "K8: $out"
n=$(grep -c '^soak_record_status_check "\(validator_status\|post_rebuild_validator\)"' "$SOAK")
[[ "$n" -eq 2 ]] && ok "K9 both soak sites use the reader" || bad "K9 sites using the reader: $n"
grep -q 'idle' "$SOAK" && bad "K10 'idle' still referenced in the soak check" || ok "K10 dead 'idle' dropped"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1