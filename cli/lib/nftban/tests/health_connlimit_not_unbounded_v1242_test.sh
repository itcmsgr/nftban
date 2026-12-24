#!/usr/bin/env bash
# =============================================================================
# NFTBan - connection-count sets are not unbounded limiters (v1.242)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_connlimit_not_unbounded_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="FLEET-10 / UPDATE-16 (UX-13 row P1): nftban_health_check_limiter_capacity warned 'dynamic limiter WITHOUT timeout ... run: nftban firewall rebuild' for the eight connlimit sets of every installation, although the shipped rules define them so and a rebuild creates them again. Runs the REAL check on nft -j output captured from nft 1.0.2, 1.0.9 and 1.1.7 (one kernel, one ruleset: conn = ct count set, legacy = rate limiter without timeout, dynlim = bounded limiter), empty and after traffic. conn is never reported by its missing timeout; legacy is; a full or nearly full connlimit set is; a set with mixed entries is; the name of the set does not matter. In-memory fixtures, no traffic or firewall change."
# meta:input="cli/lib/nftban/core/nftban_health_checks_security.sh, tests/fixtures/nft-versions/connlimit-*.json"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,python3"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:inventory.binaries="bash,python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_connlimit_not_unbounded_v1242_test"
# meta:ta.owner="health"
# meta:ta.module="limiter-capacity"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIBDIR="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }
W="$(mktemp -d)"; trap 'rm -rf "${W:?}"' EXIT
command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 needed" >&2; exit 2; }
FX="$LIBDIR/tests/fixtures/nft-versions"

# check <ip json> -> "RC=<n>" and one issue per line
check() {
    NFTBAN_LIB_DIR="$LIBDIR" F="$1" bash -c '
        set -uo pipefail
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/core/nftban_health_checks_security.sh" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 1; }
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3
        declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
        NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()
        nft() { [[ "$1 $2 $3" == "-j list table" ]] || return 1
                if [[ "$4" == ip ]]; then cat "$F"; else echo "{\"nftables\": []}"; fi; }
        python3() { return 127; }; export -f python3   # not a package dependency
        rc=0; nftban_health_check_limiter_capacity || rc=$?
        echo "RC=$rc"; printf "%s\n" "${NFTBAN_HEALTH_ISSUES[limiter_capacity]:-}"' 2>&1 |
        sed -E 's/ (WARNING|CRITICAL|UNKNOWN): /\n\1: /g'
}
# variant <src json> <dst json> <python statements on S (sets by name) and D (all objects)>
variant() {
    python3 - "$1" "$2" "$3" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1])); D = doc["nftables"]
S = {o["set"]["name"]: o["set"] for o in D if "set" in o}
def ct(n): return [{"elem": {"val": "192.0.2.%d" % i, "ct count": {"val": 15, "inv": True}}} for i in range(n)]
def rate(n): return [{"elem": {"val": "192.0.2.%d" % i, "limit": {"rate": 25, "burst": 5, "per": "second"}}} for i in range(n)]
def rename(old, new):
    S[old]["name"] = new
    for o in D:
        for e in o.get("rule", {}).get("expr", []):
            if "set" in e and e["set"]["set"] == "@" + old: e["set"]["set"] = "@" + new
exec(sys.argv[3])
json.dump(doc, open(sys.argv[2], "w"))
PY
}

echo "--- A. real captures ---"
for v in 1.0.2 1.0.9 1.1.7; do
    for s in empty full; do
        r="$(check "$FX/connlimit-$v-$s.json")"
        if [[ "$r" == RC=* && "$r" != *" conn "* ]]; then ok "A $v $s: the ct count set is not reported"
        else no "A $v $s: the ct count set is reported" "$r"; fi
        # an empty limiter without timeout can be named only when nft prints the rule statement
        [[ "$v $s" == "1.0.2 empty" ]] && continue
        if [[ "$r" == *"WARNING: ip legacy is a dynamic limiter WITHOUT timeout"*"run: nftban firewall rebuild"* && "$r" == *"RC=1"* ]]; then
            ok "A $v $s: the rate limiter without timeout is still reported"
        else no "A $v $s: the rate limiter without timeout is NOT reported" "$r"; fi
    done
done

echo "--- B. by nature, not by name ---"
b="$FX/connlimit-1.1.7-full.json"
variant "$b" "$W/1.json" 'rename("conn", "xyz"); rename("legacy", "connlimit_ssh_v4")'
r="$(check "$W/1.json")"
[[ "$r" == *"WARNING: ip connlimit_ssh_v4 is a dynamic limiter WITHOUT timeout"* && "$r" != *xyz* ]] \
    && ok "B1 a rate limiter named connlimit_* is reported, a ct count set with another name is not" || no "B1" "$r"
variant "$b" "$W/2.json" 'S["conn"]["elem"] = ct(3) + rate(1)'
r="$(check "$W/2.json")"
[[ "$r" == *"WARNING: ip conn is a dynamic limiter WITHOUT timeout"* ]] && ok "B2 a set that also holds rate entries is reported" || no "B2" "$r"
variant "$b" "$W/3.json" 'D[:] = [o for o in D if "rule" not in o]; S["conn"]["elem"] = []; S["legacy"]["elem"] = rate(2)'
r="$(check "$W/3.json")"
[[ "$r" != *" conn "* && "$r" == *"ip legacy is a dynamic limiter WITHOUT timeout (unbounded legacy state, 2 entries)"* ]] \
    && ok "B3 no rule left: an empty set is not reported, one that still holds rate entries is" || no "B3" "$r"

echo "--- C. a full connlimit set is reported ---"
for v in 1.0.2 1.1.7; do
    variant "$FX/connlimit-$v-full.json" "$W/4.json" 'rename("conn", "connlimit_ssh_v4"); S["conn"]["size"] = 200; S["conn"]["elem"] = ct(199); S["legacy"]["timeout"] = 300'
    r="$(check "$W/4.json")"
    [[ "$r" == *"RC=1"*"WARNING: ip connlimit_ssh_v4 at 199/200 (99%) — coverage reduced — new sources are not recorded until connections close; traffic is not affected"* ]] \
        && ok "C1 $v 199/200: WARNING, coverage reduced until connections close" || no "C1 $v" "$r"
    variant "$FX/connlimit-$v-full.json" "$W/5.json" 'S["conn"]["size"] = 200; S["conn"]["elem"] = ct(170); S["legacy"]["timeout"] = 300'
    r="$(check "$W/5.json")"
    [[ "$r" == *"WARNING: ip conn at 170/200 (85%) — near capacity"* ]] && ok "C2 $v 170/200: near capacity" || no "C2 $v" "$r"
done

echo "--- D. a limiter without timeout that is full: both facts ---"
variant "$b" "$W/6.json" 'S["legacy"]["size"] = 200; S["legacy"]["elem"] = rate(200)'
r="$(check "$W/6.json")"
[[ "$r" == *"RC=3"*"ip legacy is a dynamic limiter WITHOUT timeout"*"CRITICAL: ip legacy at 200/200 (100%) — SATURATED: new sources take the fallthrough verdict until a rebuild"* ]] \
    && ok "D1 200/200 without timeout: WITHOUT timeout and SATURATED, CRITICAL" || no "D1" "$r"

echo "--- E. a dump that is not readable is UNKNOWN, never healthy ---"
n=0
for d in '' 'garbage' '{"nftables": [{"set": {"name": "x"' '{}' '{"nftables": 5}' '[]'; do
    n=$((n+1)); printf '%s' "$d" > "$W/7.json"; r="$(check "$W/7.json")"
    [[ "$r" == *"RC=1"*"UNKNOWN: ip limiter occupancy could not be measured (unparseable nft JSON)"* ]] \
        && ok "E$n '$d': UNKNOWN" || no "E$n '$d'" "$r"
done

echo "=== PASS=$PASS FAIL=$FAIL ==="
(( FAIL == 0 ))
