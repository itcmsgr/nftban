#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 RBL status truth: readers, watchlist, nslookup NXDOMAIN, unit log path
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rbl_status_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 lane rbl2. (A) BUG-RBL-NSLOOKUP-NXDOMAIN-CLASSIFIED-ERROR: nslookup exits 1 on NXDOMAIN, which was classified ERROR; it is CLEAN (Spamhaus: RESOLVER_BLOCKED when the test point is suppressed); an rc 1 reply without NXDOMAIN stays ERROR. (B) BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR: rbl status never shows 'Blacklisted: 0' for an unmeasured result (no completed check, last check older than 48 h, no recorded result), shows degraded results as not verified, and counts the current status (a delisted IP is not listed); nftban status, the full health check and the report read last_check/state.dat from NFTBAN_RBL_CACHE_DIR (the writer dir), not NFTBAN_LOG_DIR/rbl. (C) BUG-RBL-WATCHLIST-DEGRADED-COUNTED-CLEAN-AND-WRITES-HOST-STATE: a degraded watchlist result is not counted clean (rc 2), watchlist IPs are not written into the host state.dat, and an alert is sent only for a listing the previous cached result did not show. (D) BUG-RBL-LOG-NOT-WRITABLE-UNDER-UNIT: the unit's ReadWritePaths covers /var/log/nftban/rbl.log. Lane rbl3: no valid measurement shows 'Unavailable' (rbl status text/brief/json, nftban status, report activity). In-memory unit test: resolvers, checkers, discovery and systemctl are stubbed; test IPs are reserved documentation addresses; no DNS traffic, no firewall change."
# meta:input="Repo cmd_rbl.sh + nftban_rbl.sh + cmd_status.sh + nftban_health_checks_modules.sh + nftban_report_data.sh + install/systemd/nftban-rbl-check.service; stubbed nslookup/systemctl/checkers"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,mktemp,date"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,grep,sed,mktemp,date"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_RBL_CACHE_DIR,NFTBAN_CACHE_DIR,NFTBAN_LOG_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-rbl-check.service"
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rbl_status_truth_v1240_test"
# meta:ta.owner="rbl"
# meta:ta.module="rbl-status-truth"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# The harness shadows leaf functions (nslookup, timeout, systemctl, checkers…) that the
# sourced modules call indirectly by name; shellcheck cannot see those calls.
# shellcheck disable=SC2329,SC2317
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [[ -f "$SCRIPT_DIR/../core/nftban_rbl.sh" ]]; then
    LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
else
    LIB="$(cd "$SCRIPT_DIR/../../../.." && pwd)/cli/lib/nftban"
fi
REPO_ROOT="$(cd "$LIB/../../.." && pwd)"
UNIT="$REPO_ROOT/install/systemd/nftban-rbl-check.service"
[[ -r "$LIB/core/nftban_rbl.sh" && -r "$LIB/lib/module_authority.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }

W="$(mktemp -d)"
trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin" "$W/etc" "$W/log" "$W/cache"
printf '#!/bin/sh\nexit 3\n' > "$W/bin/systemctl"; chmod 0755 "$W/bin/systemctl"   # timer: inactive
# Never the host config/state (section A sources the module directly).
export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache"

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); FAILED+=("$1"); }
eq(){ if [[ "$1" == "$2" ]]; then ok "$3"; else no "$3 (expected '$2', got '$1')"; fi; }
has(){ [[ "$1" == *"$2"* ]]; }

NOW_ISO="$(date -Iseconds)"
OLD_ISO="$(date -Iseconds -d '-5 days')"

# sandbox <name> -> dir with RBL enabled (conf.d/rbl/main.conf), empty log/rbl and cache/rbl
sandbox(){
    local sb="$W/$1"
    mkdir -p "$sb/etc/conf.d/rbl" "$sb/log/rbl" "$sb/cache/rbl" "$sb/data" "$sb/run"
    printf 'NFTBAN_RBL_ENABLED="YES"\n' > "$sb/etc/conf.d/rbl/main.conf"
    printf '%s' "$sb"
}
# state <sandbox> <line>... -> state.dat (+ the state.json view the writer derives from it)
state(){
    local sb="$1"; shift
    printf '%s\n' "$@" > "$sb/cache/rbl/state.dat"
    {
        echo "{"
        local l ip d first=1
        for l in "$@"; do
            ip="${l%%=*}"; d="${l#*=}"
            IFS='|' read -r s t ps pt <<< "$d"
            [[ $first -eq 0 ]] && echo ","
            printf '  "%s": {\n    "status": "%s",\n    "timestamp": "%s",\n    "previous_status": "%s",\n    "previous_timestamp": "%s"\n  }' \
                "$ip" "$s" "$t" "${ps:-null}" "${pt:-null}"
            first=0
        done
        echo ""; echo "}"
    } > "$sb/cache/rbl/state.json"
}

# cli <sandbox> <consumer file> <invocation> — loaded the way the dispatcher loads them (env.sh first)
cli(){
    env -u NFTBAN_RBL_ENABLED NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$1/log" \
        NFTBAN_DATA_DIR="$1/data" NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RUN_DIR="$1/run" \
        NFTBAN_RBL_CACHE_DIR="$1/cache/rbl" PATH="$W/bin:$PATH" timeout 120 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/core/nftban_rbl.sh' 2>/dev/null || true
        source '$LIB/$2' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        nftban_rbl_get_public_ips(){ :; }
        nftban_rbl_effective_providers(){ printf 'a.example.test:u\nb.example.test:u\n'; }
        $3" 2>&1
}

echo "=== v1.240 RBL status truth ==="

# --------------------------------------------------------------------------
echo "[A] nslookup NXDOMAIN (BUG-RBL-NSLOOKUP-NXDOMAIN-CLASSIFIED-ERROR)"
# Recorded shape (BIND 9.16 lab4 / 9.18 lab2, 2026-12-06): NXDOMAIN → rc 1, on stdout:
#   Server: … / Address: …#53 / "** server can't find <name>: NXDOMAIN"
ns_lookup(){ # $1 zone  $2 scenario (nx|nx-suppressed|timeout) -> classification
    (
        # shellcheck source=/dev/null
        source "$LIB/core/nftban_rbl.sh" 2>/dev/null || true
        set +eE +u
        local _zone="$1" _sc="$2"
        nftban_rbl_resolver() { echo nslookup; }
        timeout() { shift; "$@"; }
        nslookup() {
            local q="${*: -1}"
            printf 'Server:\t\t127.0.0.53\nAddress:\t127.0.0.53#53\n\n'
            if [[ "$q" == 2.0.0.127.* && "$_sc" != nx-suppressed ]]; then
                printf 'Non-authoritative answer:\nName:\t%s\nAddress: 127.0.0.2\n\n' "$q"; return 0
            fi
            case "$_sc" in
                timeout) printf ';; connection timed out; no servers could be reached\n\n'; return 1 ;;
                *)       printf "** server can't find %s: NXDOMAIN\n\n" "$q"; return 1 ;;
            esac
        }
        _NFTBAN_RBL_QUERY_COUNT=0
        nftban_rbl_dns_lookup "30.113.0.203" "$_zone"
    )
}
eq "$(ns_lookup bl.example.test nx)"            "CLEAN"            "A1 nslookup NXDOMAIN (rc 1) → CLEAN, not ERROR"
eq "$(ns_lookup zen.spamhaus.org nx)"           "CLEAN"            "A2 nslookup Spamhaus NXDOMAIN with the test point listed → CLEAN"
eq "$(ns_lookup zen.spamhaus.org nx-suppressed)" "RESOLVER_BLOCKED" "A3 nslookup Spamhaus NXDOMAIN with the test point suppressed → RESOLVER_BLOCKED"
eq "$(ns_lookup bl.example.test timeout)"       "ERROR"            "A4 nslookup rc 1 without NXDOMAIN (no server reached) → ERROR (unchanged)"

# --------------------------------------------------------------------------
echo "[B] rbl status never reports an unmeasured result as 0 (fleet: monitor 'Blacklisted: 0')"
rbl_status(){ cli "$1" cli/cmd_rbl.sh "nftban_rbl_status text; echo '#BRIEF'; nftban_rbl_status brief; echo '#JSON'; nftban_rbl_status json"; }
bl_line(){ grep -m1 'Blacklisted:' <<<"$1" || true; }
brief_line(){ grep -m1 '^RBL: ' <<<"$1" || true; }

sb=$(sandbox b1); o=$(rbl_status "$sb")
has "$(bl_line "$o")" "Unavailable" && ok "B1 no completed check → Blacklisted: Unavailable" || no "B1 no completed check → Blacklisted: Unavailable (got '$(bl_line "$o")')"
! has "$(brief_line "$o")" "clean" && ok "B1b brief does not say clean" || no "B1b brief says clean: $(brief_line "$o")"
has "$o" '"result": "unavailable"' && ok "B1c json result unavailable" || no "B1c json result unavailable"

sb=$(sandbox b2); printf '%s\n' "$OLD_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=clean|$OLD_ISO||"
o=$(rbl_status "$sb")
{ has "$(bl_line "$o")" "Unavailable" && has "$(bl_line "$o")" "STALE"; } && ok "B2 last check 5 days old → Blacklisted: Unavailable (STALE), not 0" \
    || no "B2 stale check (got '$(bl_line "$o")')"

sb=$(sandbox b3); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=degraded|$NOW_ISO||" "203.0.113.11=clean|$NOW_ISO||"
o=$(rbl_status "$sb")
has "$(bl_line "$o")" "NOT fully verified" && ok "B3 degraded result → 'NOT fully verified', not a plain 0" || no "B3 degraded (got '$(bl_line "$o")')"
! has "$(brief_line "$o")" "clean" && ok "B3b brief does not say clean" || no "B3b brief says clean: $(brief_line "$o")"

sb=$(sandbox b4); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=clean|$NOW_ISO|listed|$OLD_ISO"
o=$(rbl_status "$sb")
eq "$(bl_line "$o" | tr -s ' ')" " Blacklisted: 0" "B4 delisted IP (status clean, previous listed) → Blacklisted: 0, not 1"

sb=$(sandbox b5); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=listed|$NOW_ISO|clean|$OLD_ISO" "203.0.113.11=clean|$NOW_ISO||"
o=$(rbl_status "$sb")
has "$(bl_line "$o")" "Blacklisted:  1 " && ok "B5 listed IP → Blacklisted: 1 (unchanged)" || no "B5 listed (got '$(bl_line "$o")')"
has "$o" '"result": "listed"' && ok "B5b json result listed" || no "B5b json result listed"

echo "[C] other readers use the writer dir (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR)"
# nftban status: RBL line shows the age of the writer's ISO last_check.
sb=$(sandbox c1); printf '%s\n' "$OLD_ISO" > "$sb/cache/rbl/last_check"
o=$(cli "$sb" cli/cmd_status.sh "_status_section_protection false")
st_line=$(grep -m1 'RBL Monitoring' <<<"$o" || true)
{ has "$st_line" "(last: 5 days ago, STALE — result Unavailable)"; } && ok "C1 nftban status reads cache/rbl/last_check (ISO) → 'last: 5 days ago, STALE — result Unavailable'" \
    || no "C1 nftban status RBL line (got '$st_line')"

# full health check (core/nftban_health_checks_modules.sh)
hcheck(){
    env -u NFTBAN_RBL_ENABLED NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$1/log" \
        NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RBL_CACHE_DIR="$1/cache/rbl" PATH="$W/bin:$PATH" timeout 60 bash -c '
set +e
declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; declare -a NFTBAN_HEALTH_ERRORS NFTBAN_HEALTH_WARNINGS
HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2
source "$NFTBAN_LIB_DIR/core/nftban_health_checks_modules.sh" 2>/dev/null
st=0; nftban_health_check_rbl >/dev/null 2>&1 || st=$?
printf "%s|%s\n" "$st" "${NFTBAN_HEALTH_ISSUES[rbl]:-}"' 2>/dev/null
}
sb=$(sandbox c2); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=listed|$NOW_ISO||"
o=$(hcheck "$sb")
{ [[ "$o" == 2\|* ]] && has "$o" "BLACKLISTED: 203.0.113.10"; } && ok "C2 health check reads cache/rbl/state.dat: listed → ERROR 'BLACKLISTED: 203.0.113.10'" \
    || no "C2 health check listed (got '$o')"
sb=$(sandbox c3); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=clean|$NOW_ISO|listed|$OLD_ISO"
o=$(hcheck "$sb")
[[ "$o" == 0\|* ]] && ok "C3 health check: delisted IP (previous listed) → OK, not ERROR" || no "C3 health check delisted (got '$o')"
sb=$(sandbox c4); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=degraded|$NOW_ISO||"
o=$(hcheck "$sb")
{ [[ "$o" == 1\|* ]] && has "$o" "NOT fully verified"; } && ok "C4 health check: degraded → WARNING 'NOT fully verified'" || no "C4 health check degraded (got '$o')"
sb=$(sandbox c5)
o=$(hcheck "$sb")
{ [[ "$o" == 1\|* ]] && has "$o" "no completed check"; } && ok "C5 health check: enabled, no last_check → WARNING (not 'not configured')" || no "C5 health check never checked (got '$o')"

# report data
sb=$(sandbox c6); printf '%s\n' "$NOW_ISO" > "$sb/cache/rbl/last_check"
state "$sb" "203.0.113.10=listed|$NOW_ISO||" "203.0.113.11=degraded|$NOW_ISO||"
o=$(cli "$sb" lib/nftban_report_data.sh 'declare -A d=(); _collect_rbl_info d; echo "L=${d[RBL_LISTED_COUNT]:-} LC=${d[RBL_LAST_CHECK]:-}"; nftban_report_rbl_table')
has "$o" "L=1 LC=$NOW_ISO" && ok "C6 report reads cache/rbl (listed count 1, last check)" || no "C6 report counts (got '$(grep -m1 '^L=' <<<"$o")')"
has "$o" "Not verified" && ok "C7 report table: degraded IP is 'Not verified', not 'Clean'" || no "C7 report table degraded row"
# v1.240 lane rbl3: no valid measurement is shown as "Unavailable" (owner wording).
sb=$(sandbox c8)
o=$(cli "$sb" cli/cmd_status.sh "_status_section_protection false")
st_line=$(grep -m1 'RBL Monitoring' <<<"$o" || true)
has "$st_line" "ENABLED (last: never — result Unavailable)" && ok "C8 nftban status: enabled, no completed check → 'last: never — result Unavailable'" \
    || no "C8 nftban status never checked (got '$st_line')"
o=$(cli "$sb" lib/nftban_report_data.sh 'declare -A d=(); _collect_rbl_info d; echo "ACT=${d[MODULE_RBL_ACTIVITY]:-}"')
has "$(grep -m1 '^ACT=' <<<"$o" || true)" "ACT=Unavailable" && ok "C9 report: no recorded result → activity 'Unavailable …'" || no "C9 report activity (got '$(grep -m1 '^ACT=' <<<"$o" || true)')"
o=$(rbl_status "$sb")
has "$(brief_line "$o")" "result Unavailable" && ok "C10 rbl status brief: no completed check → 'result Unavailable'" || no "C10 brief (got '$(brief_line "$o")')"

# --------------------------------------------------------------------------
echo "[D] watchlist (BUG-RBL-WATCHLIST-DEGRADED-COUNTED-CLEAN-AND-WRITES-HOST-STATE)"
wl(){ # $1 sandbox  $2 result kind (clean|degraded|listed) -> output + RC=
    cli "$1" cli/cmd_rbl.sh "
        export NFTBAN_RBL_ALERT_EMAIL=ops@example.test
        nftban_rbl_admit_candidate(){ return 0; }
        nftban_rbl_watchlist_get(){ printf '203.0.113.30|customer||\n'; }
        nftban_rbl_send_alert(){ echo \"ALERT-SENT \$1\"; }
        nftban_rbl_check_ip_parallel(){
            case '$2' in
                listed)   printf 'RBL Check Results for: %s\n❌ LISTED: bl.example.test\nSummary:\n  Listed: 1\n' \"\$1\"; return 1 ;;
                degraded) printf 'RBL Check Results for: %s\n⏱️  TIMEOUT: bl.example.test\nSummary:\n  Listed: 0\n  Clean: 1\n  Timeout: 1\n  Degraded total: 1 (RBL coverage incomplete — NOT fully verified)\n' \"\$1\"; return 2 ;;
                *)        printf 'RBL Check Results for: %s\nSummary:\n  Listed: 0\n  Clean: 2\n' \"\$1\"; return 0 ;;
            esac
        }
        rc=0; nftban_cmd_rbl_watchlist check --alert || rc=\$?; echo \"RC=\$rc\""
}
sb=$(sandbox d1); o=$(wl "$sb" degraded)
has "$o" "RC=2" && ok "D1 degraded watchlist result → rc 2, not 0" || no "D1 degraded rc (got '$(grep -m1 '^RC=' <<<"$o")')"
{ has "$o" "Clean: 0" && ! has "$o" "All watchlist IPs are clean"; } && ok "D2 degraded result not counted clean" || no "D2 degraded counted clean"
[[ ! -e "$sb/cache/rbl/state.dat" ]] && ok "D3 watchlist IP not written into the host state.dat" || no "D3 host state.dat written: $(cat "$sb/cache/rbl/state.dat" 2>/dev/null)"
sb=$(sandbox d4); o=$(wl "$sb" listed)
{ has "$o" "RC=1" && has "$o" "ALERT-SENT 203.0.113.30"; } && ok "D4 new listing → rc 1 and one alert" || no "D4 new listing (rc/alert missing)"
[[ ! -e "$sb/cache/rbl/state.dat" ]] && ok "D5 listed watchlist IP not written into the host state.dat" || no "D5 host state.dat written"
o=$(wl "$sb" listed)
! has "$o" "ALERT-SENT" && ok "D6 same listing again (previous cached result listed) → no second alert" || no "D6 repeated alert"
sb=$(sandbox d7); o=$(wl "$sb" clean)
{ has "$o" "RC=0" && has "$o" "All watchlist IPs are clean"; } && ok "D7 clean → rc 0, clean (unchanged)" || no "D7 clean"

# --------------------------------------------------------------------------
echo "[E] unit can write the RBL log (BUG-RBL-LOG-NOT-WRITABLE-UNDER-UNIT)"
rwp=" $(sed -n 's/^ReadWritePaths=//p' "$UNIT" | tr '\n' ' ') "
cov=0
for p in $rwp; do p="${p#-}"; [[ "/var/log/nftban/rbl.log" == "${p%/}/"* || "/var/log/nftban/rbl.log" == "$p" ]] && cov=1; done
[[ $cov -eq 1 ]] && ok "E1 ReadWritePaths covers /var/log/nftban/rbl.log (NFTBAN_RBL_LOG_FILE default)" || no "E1 ReadWritePaths does not cover /var/log/nftban/rbl.log:$rwp"
log_default=$(sed -n 's/^: "\${NFTBAN_RBL_LOG_FILE:=\(.*\)}"$/\1/p' "$LIB/core/nftban_rbl.sh")
eq "$log_default" '${NFTBAN_LOG_DIR}/rbl.log' "E2 the writer's default log file is \${NFTBAN_LOG_DIR}/rbl.log"

echo
echo "=== RESULTS: $PASS passed, $FAIL failed ==="
if [[ $FAIL -gt 0 ]]; then printf 'FAILED: %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
