#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 RBL check truth: exit contract, answer classification, host state, unit
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rbl_check_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="v1.240 lane rbl. (1) BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS: a check whose host-address scan returned no address, or whose results could not be saved, exits 3 (the timer unit accepts only 0/1/2); a lookup run that left no result, or queried no provider, is degraded (rc 2), never rc 0. (2) BUG-RBL-NON-127-OR-EMPTY-ANSWER-CLASSIFIED-CLEAN: host's '<reversed-ip>.<zone> has address 127.0.0.2' is LISTED (the old parse took the reversed query name as the answer and returned CLEAN); a non-127/8 answer, an rc 0 reply without an answer (NODATA, no status line) and an nslookup reply whose only address is the resolver's own are ERROR, never CLEAN or LISTED. (3) BUG-RBL-PUBLIC-RESOLVER-NO-SPAMHAUS-VERDICT: a Spamhaus NXDOMAIN is CLEAN only when the always-listed test point 127.0.0.2 resolves as listed through the same resolver, otherwise RESOLVER_BLOCKED. (4) BUG-RBL-MANUAL-TEST-IPS-SHARE-HOST-STATE: a manual --ip check writes neither state.dat nor last_check. (5) BUG-RBL-CHECK-UNIT-DENIES-NETLINK + CACHE-DIR-NOT-WRITABLE: the shipped unit allows AF_NETLINK, makes the default RBL cache dir writable and does not accept rc 3 as success. In-memory unit test: resolvers, checkers and address discovery are stubbed; test IPs are reserved documentation addresses (admission stubbed to accept them); no DNS traffic, no firewall change."
# meta:input="Repo cmd_rbl.sh + nftban_rbl.sh + install/systemd/nftban-rbl-check.service; stubbed dig/host/nslookup/timeout"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,grep,sed,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_RBL_CACHE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-rbl-check.service"
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rbl_check_truth_v1240_test"
# meta:ta.owner="rbl"
# meta:ta.module="rbl-check-truth"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# The harness shadows leaf functions (dig, timeout, nftban_rbl_resolver, checkers…) that the
# sourced modules call indirectly by name; shellcheck cannot see those calls.
# shellcheck disable=SC2329,SC2317
set -Eeuo pipefail
set +eE

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [[ -f "$SCRIPT_DIR/../core/nftban_rbl.sh" ]]; then
    NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
else
    NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/../../../.." && pwd)/cli/lib/nftban"
fi
export NFTBAN_LIB_DIR
REPO_ROOT="$(cd "$NFTBAN_LIB_DIR/../../.." && pwd)"
RBL_CORE="$NFTBAN_LIB_DIR/core/nftban_rbl.sh"
CMD_RBL="$NFTBAN_LIB_DIR/cli/cmd_rbl.sh"
UNIT="$REPO_ROOT/install/systemd/nftban-rbl-check.service"

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
export NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" NFTBAN_CACHE_DIR="$SB/cache"
mkdir -p "$NFTBAN_CONFIG_DIR" "$NFTBAN_LOG_DIR" "$NFTBAN_CACHE_DIR"

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); FAILED+=("$1"); }
eq(){ if [[ "$1" == "$2" ]]; then ok "$3"; else no "$3 (expected '$2', got '$1')"; fi; }

# --------------------------------------------------------------------------
# Lookup harness: classify one query with a stubbed resolver.
#   $1 resolver (dig|host|nslookup)  $2 zone  $3 scenario  -> prints the classification
# Scenarios set what the stubbed resolver answers for the IP query and for the
# test point 2.0.0.127.<zone>.
# --------------------------------------------------------------------------
lookup() {
    (
        # shellcheck source=/dev/null
        source "$RBL_CORE" 2>/dev/null || true
        set +eE
        local _res="$1" _zone="$2" _sc="$3"
        nftban_rbl_resolver() { echo "$_res"; }
        timeout() { shift; "$@"; }
        _block() { echo ";; ->>HEADER<<- opcode: QUERY, status: $1, id: 4242"; [[ -n "${2:-}" ]] && echo "x.${_zone}. 300 IN A $2"; return 0; }
        dig() {
            local q="${*: -1}"
            if [[ "$q" == 2.0.0.127.* ]]; then
                case "$_sc" in
                    suppressed*) _block NXDOMAIN ;;
                    *)           _block NOERROR 127.0.0.2 ;;
                esac; return 0
            fi
            case "$_sc" in
                non127)        _block NOERROR 192.0.2.1 ;;
                nodata)        _block NOERROR ;;
                nostatus)      return 0 ;;
                nxdomain|suppressed-nx) _block NXDOMAIN ;;
                listed)        _block NOERROR 127.0.0.2 ;;
            esac
            return 0
        }
        host() {
            local q="${*: -1}"
            if [[ "$q" == 2.0.0.127.* ]]; then
                case "$_sc" in
                    suppressed*) echo "Host $q not found: 3(NXDOMAIN)"; return 1 ;;
                    *)           echo "$q has address 127.0.0.2"; return 0 ;;
                esac
            fi
            case "$_sc" in
                listed)               echo "$q has address 127.0.0.2"; return 0 ;;
                nodata)               echo "$q has no A record"; return 0 ;;
                nxdomain|suppressed-nx) echo "Host $q not found: 3(NXDOMAIN)"; return 1 ;;
            esac
            return 0
        }
        nslookup() {
            # The header names the RESOLVER (8.8.8.8 = a non-127 resolver), not an answer.
            local _srv="127.0.0.53"; [[ "$_sc" == resolver8 ]] && _srv="8.8.8.8"
            printf 'Server:\t\t%s\nAddress:\t%s#53\n\n' "$_srv" "$_srv"
            case "$_sc" in
                noanswer|resolver8) printf 'Non-authoritative answer:\n*** Can%st find x: No answer\n' "'" ;;
                listed)             printf 'Non-authoritative answer:\nName:\tx.%s\nAddress: 127.0.0.2\n' "$_zone" ;;
            esac
            return 0
        }
        _NFTBAN_RBL_QUERY_COUNT=0
        nftban_rbl_dns_lookup "1.2.0.192" "$_zone"
    )
}

echo "=== v1.240 RBL check truth ==="

echo "[A] answer classification (BUG-RBL-NON-127-OR-EMPTY-ANSWER-CLASSIFIED-CLEAN)"
eq "$(lookup dig  bl.example.test non127)"   "ERROR"  "A1 dig non-127 answer (192.0.2.1) → ERROR, not CLEAN"
eq "$(lookup dig  bl.example.test nodata)"   "ERROR"  "A2 dig NOERROR without an answer (NODATA) → ERROR, not CLEAN"
eq "$(lookup dig  bl.example.test nostatus)" "ERROR"  "A3 dig empty reply without a status line → ERROR, not CLEAN"
eq "$(lookup host bl.example.test nodata)"   "ERROR"  "A4 host rc 0 'has no A record' → ERROR, not CLEAN"
eq "$(lookup nslookup bl.example.test noanswer)"  "ERROR" "A5 nslookup no answer (only the resolver's 127.0.0.53) → ERROR, not LISTED"
eq "$(lookup nslookup bl.example.test resolver8)" "ERROR" "A6 nslookup no answer via a non-127 resolver → ERROR, not CLEAN"
eq "$(lookup nslookup bl.example.test listed)"    "LISTED" "A7 nslookup real answer 127.0.0.2 → LISTED (unchanged)"
eq "$(lookup dig  bl.example.test nxdomain)" "CLEAN"  "A8 dig NXDOMAIN → CLEAN (unchanged)"
eq "$(lookup host bl.example.test nxdomain)" "CLEAN"  "A9 host NXDOMAIN → CLEAN (unchanged)"
eq "$(lookup dig  bl.example.test listed)"   "LISTED" "A10 dig 127.0.0.2 → LISTED (unchanged)"
eq "$(lookup host bl.example.test listed)"   "LISTED" "A11 host '<reversed-ip>.<zone> has address 127.0.0.2' → LISTED (the reversed query name is not the answer)"

echo "[B] Spamhaus test-point trust (BUG-RBL-PUBLIC-RESOLVER-NO-SPAMHAUS-VERDICT)"
eq "$(lookup dig  zen.spamhaus.org suppressed-nx)" "RESOLVER_BLOCKED" "B1 dig: zone NXDOMAIN while the test point is NXDOMAIN too → RESOLVER_BLOCKED, not CLEAN"
eq "$(lookup host zen.spamhaus.org suppressed-nx)" "RESOLVER_BLOCKED" "B2 host: same (rc 1 'not found' path) → RESOLVER_BLOCKED, not CLEAN"
eq "$(lookup dig  zen.spamhaus.org nxdomain)"      "CLEAN"            "B3 dig: test point listed → the NXDOMAIN is trusted → CLEAN"
eq "$(lookup host sbl.spamhaus.org nxdomain)"      "CLEAN"            "B4 host: test point listed → CLEAN"
eq "$(lookup dig  bl.example.test suppressed-nx)"  "CLEAN"            "B5 non-Spamhaus zone: no test-point rule (not every DNSBL lists 127.0.0.2) → CLEAN"

echo "[C] nothing verified is never rc 0 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS, core)"
core_rc() { # $1 function  $2 provider list ("" = none)  $3 1 = result files unwritable
    (
        # shellcheck source=/dev/null
        source "$RBL_CORE" 2>/dev/null || true
        set +eE
        export NFTBAN_RBL_CACHE_DIR="$SB/cache/core"
        local _plist="$2" _nowrite="$3"
        nftban_hostaddr_is_public() { return 0; }   # documentation IP admitted for the test
        nftban_rbl_effective_providers() { [[ -n "$_plist" ]] && printf '%s\n' $_plist; return 0; }
        nftban_rbl_dns_lookup() { echo CLEAN; }
        if [[ "$_nowrite" == 1 ]]; then mktemp() { echo "$SB/does-not-exist/tmp.X"; }; fi
        local rc=0
        "$1" "203.0.113.20" text >/dev/null 2>&1 || rc=$?
        echo "$rc"
    )
}
eq "$(core_rc nftban_rbl_check_ip_parallel "" 0)"                       "2" "C1 parallel: no provider queried → rc 2, not rc 0"
eq "$(core_rc nftban_rbl_check_ip "" 0)"                                "2" "C2 sequential: no provider queried → rc 2, not rc 0"
eq "$(core_rc nftban_rbl_check_ip_parallel "a.example.test:u b.example.test:u" 1)" "2" "C3 parallel: lookups left no result (temp dir unwritable) → rc 2, not rc 0"
eq "$(core_rc nftban_rbl_check_ip_parallel "a.example.test:u b.example.test:u" 0)" "0" "C4 parallel: every lookup CLEAN → rc 0 (unchanged)"

# --------------------------------------------------------------------------
# CLI harness: run a snippet with the repo cmd_rbl.sh and stubbed discovery/checkers.
#   $1 cache dir  $2 snippet  -> output, then "RC=<rc>"
# --------------------------------------------------------------------------
cli() {
    (
        # shellcheck source=/dev/null
        source "$RBL_CORE" 2>/dev/null || true
        # shellcheck source=/dev/null
        source "$CMD_RBL" 2>/dev/null || true
        set +eE
        export NFTBAN_RBL_CACHE_DIR="$1"
        RESULT_KIND="${RESULT_KIND:-clean}"
        nftban_rbl_admit_candidate() { return 0; }  # documentation IPs admitted for the test
        nftban_hostaddr_is_public() { return 0; }
        # shellcheck disable=SC2086  # deliberate word split of the stub lists
        nftban_rbl_get_public_ips() { [[ -n "${SELF_IPS-203.0.113.10}" ]] && printf '%s\n' ${SELF_IPS-203.0.113.10}; return 0; }
        nftban_rbl_get_critical_ips() { :; }
        nftban_hostaddr_inventory() { [[ -n "${INVENTORY-127.0.0.1}" ]] && printf '%s\tipv4\tloopback\tlo\tpreferred\tinterface\n' "${INVENTORY-127.0.0.1}"; return 0; }
        nftban_rbl_check_ip_parallel() {
            if [[ "$RESULT_KIND" == listed ]]; then
                printf 'RBL Check Results for: %s\n❌ LISTED: bl.example.test\nSummary:\n  Listed: 1\n' "$1"; return 1
            fi
            printf 'RBL Check Results for: %s\nSummary:\n  Listed: 0\n  Clean: 3\n' "$1"; return 0
        }
        nftban_rbl_check_ip() { nftban_rbl_check_ip_parallel "$@"; }
        nftban_rbl_send_alert() { :; }
        nftban_rbl_prune_state() { :; }
        host() { return 0; }          # server leg: no hostname resolution
        hostname() { echo "lab.example.test"; }
        local rc=0
        eval "$2" || rc=$?
        echo "RC=$rc"
    ) 2>&1
}
rc_of(){ local o="$1"; o="${o##*RC=}"; printf '%s' "${o%%[!0-9]*}"; }

echo "[D] CLI exit contract (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS)"
o="$(SELF_IPS="" INVENTORY="" cli "$SB/d1" 'nftban_cmd_rbl_check --quiet')"
eq "$(rc_of "$o")" "3" "D1 check: host-address scan returned nothing (not even loopback) → rc 3, not rc 2"
o="$(SELF_IPS="" cli "$SB/d2" 'nftban_cmd_rbl_check --quiet')"
eq "$(rc_of "$o")" "2" "D2 check: addresses but none public → rc 2 (unchanged)"
: > "$SB/blocker"   # a regular file: nothing can be created below it
o="$(cli "$SB/blocker/rbl" 'nftban_cmd_rbl_check --quiet --fresh')"
eq "$(rc_of "$o")" "3" "D3 check: results could not be saved (cache dir not writable) → rc 3, not 0/1"
o="$(RESULT_KIND=listed cli "$SB/blocker/rbl" 'nftban_cmd_rbl_check --quiet --fresh')"
eq "$(rc_of "$o")" "3" "D4 check: listed but results not saved → rc 3 (the unit must fail)"
o="$(cli "$SB/d5" 'nftban_cmd_rbl_check --quiet --fresh')"
eq "$(rc_of "$o")" "0" "D5 check: clean and saved → rc 0 (unchanged)"
o="$(RESULT_KIND=listed cli "$SB/d6" 'nftban_cmd_rbl_check --quiet --fresh')"
eq "$(rc_of "$o")" "1" "D6 check: listed and saved → rc 1 (unchanged)"
o="$(cli "$SB/blocker/rbl" 'nftban_cmd_rbl_server check --quiet --fresh')"
eq "$(rc_of "$o")" "3" "D7 server check: results could not be saved → rc 3"
o="$(SELF_IPS="" INVENTORY="" cli "$SB/d8" 'nftban_cmd_rbl_server check --quiet --fresh')"
eq "$(rc_of "$o")" "3" "D8 server check: host-address scan returned nothing → rc 3, not rc 2"

echo "[E] manual --ip keeps out of host state (BUG-RBL-MANUAL-TEST-IPS-SHARE-HOST-STATE)"
mkdir -p "$SB/e1"; printf 'OLD\n' > "$SB/e1/last_check"
cli "$SB/e1" 'nftban_cmd_rbl_check --ip 198.51.100.7 --quiet --fresh' >/dev/null
if [[ -f "$SB/e1/state.dat" ]] && grep -q '^198\.51\.100\.7=' "$SB/e1/state.dat"; then
    no "E1 manual --ip 198.51.100.7 was written into the host state.dat"
else
    ok "E1 manual --ip result not written into the host state.dat"
fi
eq "$(cat "$SB/e1/last_check")" "OLD" "E2 manual --ip did not touch last_check (scheduled-check age)"
[[ -f "$SB/e1/198.51.100.7.cache" ]] && ok "E3 manual --ip result still cached per IP" || no "E3 manual --ip result not cached"
cli "$SB/e4" 'nftban_cmd_rbl_check --quiet --fresh' >/dev/null
{ [[ -f "$SB/e4/state.dat" ]] && grep -q '^203\.0\.113\.10=clean|' "$SB/e4/state.dat" && [[ -s "$SB/e4/last_check" ]]; } \
    && ok "E4 scheduled check still writes state.dat + last_check (control)" || no "E4 scheduled check did not write host state"

echo "[F] shipped unit (BUG-RBL-CHECK-UNIT-DENIES-NETLINK / CACHE-DIR-NOT-WRITABLE / exit contract)"
if [[ ! -f "$UNIT" ]]; then
    no "F0 unit file present at $UNIT"
else
    unit_val(){ sed -n "s/^$1=//p" "$UNIT" | tail -n 1; }
    raf=" $(unit_val RestrictAddressFamilies) "
    [[ "$raf" == *" AF_NETLINK "* ]] && ok "F1 RestrictAddressFamilies allows AF_NETLINK (self-IP discovery via ip -o)" \
        || no "F1 RestrictAddressFamilies lacks AF_NETLINK:$raf"
    rwp=" $(unit_val ReadWritePaths) "
    cov=0
    for p in $rwp; do p="${p#-}"; [[ "/var/cache/nftban/rbl/" == "${p%/}/"* ]] && cov=1; done
    [[ $cov -eq 1 ]] && ok "F2 ReadWritePaths covers the default RBL cache dir /var/cache/nftban/rbl" \
        || no "F2 ReadWritePaths does not cover /var/cache/nftban/rbl:$rwp"
    ses=" $(unit_val SuccessExitStatus) "
    [[ "$ses" != *" 3 "* ]] && ok "F3 SuccessExitStatus does not accept rc 3 (a failed check fails the unit)" \
        || no "F3 SuccessExitStatus accepts rc 3:$ses"
fi

echo
echo "=== RESULTS: $PASS passed, $FAIL failed ==="
if [[ $FAIL -gt 0 ]]; then printf 'FAILED: %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
