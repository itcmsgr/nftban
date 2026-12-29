#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - S3 (tag-independent): route source L2 check, foreign drop-chain fact, C3 wording
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_route_status_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="v1.241 S3, the parts that do not depend on the rule tag (20_ FINAL §5/§6). Drives the REAL lib/nftban_forward.sh and core/nftban_health_checks_security.sh with stub ip / nft / docker and a fixture store. P1-P9 prefix containment (_nftban_fwd_within): IPv4 inside/outside/wider/unreadable, IPv6 exact to the bit on a non-nibble prefix (/62), compressed and upper-case forms, unreadable. S1-S7 status: a route row source inside its in-interface -> 'source inside'; a recreated subnet -> MISMATCH naming both; interface missing -> MISSING; ip -o addr fails -> UNKNOWN, never inside; IPv6 row with a link-scope address left out; rows with in any / src any / out host -> no section; a foreign forward chain with policy drop -> one fact line naming table and chain, policy accept -> none. T1-T6 Rule/Label | Policy | State (owner 2026-12-15): ACTIVE (tag in the kernel, interfaces present; id + label shown), STORED ONLY (host accept row without a host zone), NOT APPLIED (rebuild pending), IN KERNEL ONLY (tagged rule without a stored row), INTERFACE MISSING (even with the rule loaded; a new bridge is never named or given the authorization), UNKNOWN when the chain cannot be read. T7/T8 (S4): a host row whose rule is in chain fwd_hostzone -> ACTIVE and the host zone is listed with the whitelist precedence; no fwd_hostzone chain (pre-S4 ruleset) -> NOT APPLIED, not UNKNOWN. K1-K4 per-row counters from nft -j keyed by the id: own counter shown, 0 shown as 0, nft -j failure and unparseable JSON -> counters UNKNOWN, never 0 (NOT_EXECUTED without jq). L2 lines name the row by id (expected ids computed independently). H1-H6 health forward_route_subnet: OK / WARNING (MISMATCH, MISSING) / UNKNOWN (ip fails), read-only (store byte-identical), called by nftban_health_check_all, rendered with a label. C1 (C3 wording) no container/project/compose/service word in the route lines. Negative control: on a reference tree without S3 (FWD_REF_ROOT), S2 fails. In-memory/hermetic, documentation-range addresses only, no traffic/firewall change. S4 C-2 (32_): W1-W9 host zone vs whitelist: a whitelisted address inside, or a prefix covering, a host-zone subnet (v4 and v6) is one health WARNING each and the same line in forward status and the hostzone preview; outside / no zone = OK; whitelist set or ip -o addr unreadable = UNKNOWN, never OK; the check is called by health_check_all and rendered."
# meta:input="cli/lib/nftban/lib/nftban_forward.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,sha256sum,grep"
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/core/nftban_health_checks_security.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/core/nftban_health_render.sh"
# meta:inventory.binaries="bash,mktemp,sha256sum,grep"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_route_status_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward"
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
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 S3: route source L2 check, foreign drop-chain fact, C3 wording ==="
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
cat > "$SB/bin/ip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-o link show") [[ -f "$FIX/link.fail" ]] && exit 1
      i=1; while read -r n; do echo "$i: $n: <UP> mtu 1500"; i=$((i+1)); done < "$FIX/links"; exit 0 ;;
  "-o addr show") [[ -f "$FIX/addr.fail" ]] && exit 1; cat "$FIX/addrs"; exit 0 ;;
esac
exit 1
EOF
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
# v1.241 S4: chain fwd_hostzone is read from hz_<family> / hzjson_<family>; absent = no such chain.
if [[ "$1 $2 $3 ${6:-}" == "-j list chain fwd_hostzone" ]]; then
    [[ -f "$FIX/hzjson_$4" ]] && { cat "$FIX/hzjson_$4"; exit 0; }
    echo "Error: No such file or directory" >&2; exit 1
fi
if [[ "$1 $2 $3 ${6:-}" == "-a list chain fwd_hostzone" ]]; then
    [[ -f "$FIX/hz_$4" ]] && { cat "$FIX/hz_$4"; exit 0; }
    echo "Error: No such file or directory" >&2; exit 1
fi
if [[ "$1 $2 $3" == "-j list chain" ]]; then
    [[ -f "$FIX/json_$4" ]] && { cat "$FIX/json_$4"; exit 0; }
    echo "Error: Operation not permitted" >&2; exit 1
fi
if [[ "$1 $2 $3" == "-a list chain" ]]; then
    [[ -f "$FIX/chain.fail" ]] && { echo "Error: Operation not permitted" >&2; exit 1; }
    [[ -f "$FIX/chain_$4" ]] && { cat "$FIX/chain_$4"; exit 0; }
fi
# v1.241 S4 C-2: whitelist sets are read from wl_<set>; wl.fail = unreadable; else an empty set.
if [[ "$1 $2" == "list set" ]]; then
    [[ -f "$FIX/wl.fail" ]] && { echo "Error: Operation not permitted" >&2; exit 1; }
    [[ -f "$FIX/wl_$5" ]] && { printf 'table %s %s {\n\tset %s {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { %s }\n\t}\n}\n' "$3" "$4" "$5" "$(cat "$FIX/wl_$5")"; exit 0; }
    printf 'table %s %s {\n\tset %s {\n\t\ttype ipv4_addr\n\t}\n}\n' "$3" "$4" "$5"; exit 0
fi
if [[ "$*" == "list ruleset" ]]; then [[ -f "$FIX/ruleset" ]] && { cat "$FIX/ruleset"; exit 0; }; exit 1; fi
echo "Error: No such file or directory" >&2; exit 1
EOF
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/docker"
printf '#!/bin/sh\necho "nftban $*" >> "$FIX/nftban.calls"\n' > "$SB/bin/nftban"
chmod 0755 "$SB/bin/ip" "$SB/bin/nft" "$SB/bin/docker" "$SB/bin/nftban"

D8="2026-12-15T00:00:00Z"
R4="route|4|br-app0|198.51.100.0/24|wan0|any|tcp|443|accept|lab|$D8"
R6="route|6|br-app0|2001:db8:0:1::/64|wan0|any|tcp|443|accept|lab|$D8"
UPL="uplink|wan0|lab|$D8"
# rid <key> : the expected rule id, computed independently of the library (20_ FINAL §12).
rid() { local h; h=$(printf '%s' "$1" | sha256sum); printf 'r-%s' "${h:0:12}"; }
I4=$(rid 'route|4|br-app0|198.51.100.0/24|wan0|any|tcp|443'); IO=$(rid 'route|4|br-old0|192.0.2.0/24|wan0|any|tcp|80')
addr4(){ printf '7: br-app0    inet %s brd 0.0.0.0 scope global br-app0\\       valid_lft forever preferred_lft forever\n' "$1"; }
addr6(){ printf '7: br-app0    inet6 %s scope %s \\       valid_lft forever preferred_lft forever\n' "$1" "$2"; }
mkfix(){ # <name> <store> <links> <addrs>
    local d="$SB/$1"; mkdir -p "$d/etc/forward.d"
    printf '%s\n' "$2" > "$d/etc/forward.d/forward.conf"
    printf '%s\n' "$3" > "$d/links"
    printf '%s' "$4" > "$d/addrs"
    printf '%s' "$d"
}
LINKS=$'lo\nwan0\nbr-app0'
# status <root> <fixture> : the real `forward status` under the CLI IFS.
status(){
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" NFTBAN_LIB_DIR="$1/cli/lib/nftban" \
        LIB="$1/cli/lib/nftban/lib/nftban_forward.sh" bash -c '
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$LIB"; nftban_forward_status' 2>/dev/null
}
section(){ sed -n '/^Route rows checked/,/^$/p' <<<"$1"; }
within(){ # <fam> <net> <addr> -> rc
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" \
        A="$1" B="$2" C="$3" bash -c 'source "$LIB"; _nftban_fwd_within "$A" "$B" "$C"' >/dev/null 2>&1
    echo $?
}

# --- P: prefix containment -----------------------------------------------------------
pc(){ # <id> <expected rc> <fam> <net> <addr> <what>
    local r; r=$(within "$3" "$4" "$5")
    [[ "$r" == "$2" ]] && ok "$1 $6 -> rc $2" || no "$1 $6" "rc=$r"
}
pc P1 0 4 198.51.100.1/24 198.51.100.0/24 "IPv4 prefix inside the interface subnet"
pc P2 1 4 203.0.113.1/24 198.51.100.0/24 "IPv4 prefix outside"
pc P3 1 4 198.51.100.1/25 198.51.100.0/24 "IPv4 row prefix wider than the subnet"
pc P4 0 4 198.51.100.1/24 198.51.100.77 "IPv4 single address inside"
pc P5 2 4 198.51.100.1/24 198.51.100.300/24 "IPv4 unreadable address"
pc P6 0 6 2001:db8::1/62 2001:db8:0:3::/64 "IPv6 /62 (not a nibble boundary) contains :3::/64"
pc P7 1 6 2001:db8::1/62 2001:db8:0:4::/64 "IPv6 /62 does not contain :4::/64"
pc P8 0 6 2001:DB8:0:1:0:0:0:1/64 2001:db8:0:1::/64 "IPv6 upper-case uncompressed vs compressed"
pc P9 2 6 2001:db8::1/64 2001:db8::1::/64 "IPv6 unreadable (two ::)"

# --- S: status ---------------------------------------------------------------------------
d="$(mkfix s1 "$UPL"$'\n'"$R4" "$LINKS" "$(addr4 198.51.100.1/24)")"
r="$(section "$(status "$REPO" "$d")")"
[[ "$r" == *"  route $I4 IPv4 br-app0 198.51.100.0/24 -> wan0 any tcp 443 accept: source inside br-app0 (198.51.100.1/24)"* && "$r" != *MISMATCH* ]] \
    && ok "S1 source inside its interface subnet -> 'source inside'" || no "S1" "$(tr '\n' '|' <<<"$r")"

s2(){
    local root="$1" d r
    d="$(mkfix s2 "$UPL"$'\n'"$R4" "$LINKS" "$(addr4 203.0.113.1/24)")"
    r="$(section "$(status "$root" "$d")")"
    if [[ "$r" == *"  route $I4 IPv4 br-app0 198.51.100.0/24 -> wan0 any tcp 443 accept: MISMATCH: interface br-app0 now carries 203.0.113.1/24; this row expects source 198.51.100.0/24"* ]]; then
        ok "S2 subnet recreated under the same name -> MISMATCH naming interface and both subnets"
    else no "S2" "$(tr '\n' '|' <<<"$r")"; fi
}
s2 "$REPO"

d="$(mkfix s3 "$UPL"$'\n'"$R4" $'lo\nwan0' "")"
r="$(section "$(status "$REPO" "$d")")"
[[ "$r" == *": MISSING (no interface named br-app0: this row matches nothing)"* ]] \
    && ok "S3 in-interface missing -> MISSING" || no "S3" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix s4 "$UPL"$'\n'"$R4" "$LINKS" "$(addr4 198.51.100.1/24)")"; : > "$d/addr.fail"
r="$(section "$(status "$REPO" "$d")")"
[[ "$r" == *"  UNKNOWN (cannot list addresses: ip -o addr failed)"* && "$r" != *"source inside"* ]] \
    && ok "S4 ip -o addr fails -> UNKNOWN, never inside" || no "S4" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix s5 "$UPL"$'\n'"$R6" "$LINKS" "$(addr6 fe80::1/64 link; addr6 2001:db8:0:1::1/64 global)")"
r="$(section "$(status "$REPO" "$d")")"
[[ "$r" == *": source inside br-app0 (2001:db8:0:1::1/64)"* && "$r" != *fe80* ]] \
    && ok "S5 IPv6 row inside; the link-scope address is left out" || no "S5" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix s6 "$UPL"$'\n'"route|4|any|198.51.100.0/24|wan0|any|tcp|443|accept|lab|$D8"$'\n'"route|4|br-app0|any|wan0|any|tcp|443|accept|lab|$D8"$'\n'"route|4|br-app0|198.51.100.0/24|host|any|tcp|443|accept|lab|$D8" "$LINKS" "$(addr4 203.0.113.1/24)")"
r="$(status "$REPO" "$d")"
[[ -n "$r" && "$r" != *"Route rows checked"* ]] \
    && ok "S6 rows with in-interface any, source any or out-interface host -> no L2 section" || no "S6" "$(section "$r" | tr '\n' '|')"

# v1.242 HEALTH-FORWARD-CHECKS: a row without a source, on an interface that is gone.
d="$(mkfix s6b "$UPL"$'\n'"route|4|br-app0|any|wan0|any|any|any|accept|lab|$D8" $'lo\nwan0' "")"
r="$(section "$(status "$REPO" "$d")")"
[[ "$r" == *": MISSING (no interface named br-app0: this row matches nothing)"* ]] \
    && ok "S6b a row without a source on a missing interface -> MISSING" || no "S6b" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix s7 "$UPL" "$LINKS" "")"
printf 'table ip filter {\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy drop;\n\t}\n}\ntable ip6 filter {\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy accept;\n\t}\n}\n' > "$d/ruleset"
r="$(status "$REPO" "$d")"
n=$(grep -c 'policy drop. Forwarded traffic that NFTBan accepts is still dropped there' <<<"$r" || true)
[[ "$n" == 1 && "$r" == *"  ip filter chain FORWARD: policy drop. Forwarded traffic that NFTBan accepts is still dropped there unless that chain accepts it (table fact; NFTBan does not change that table)."* ]] \
    && ok "S7 foreign forward chain with policy drop -> one fact line (table + chain); policy accept -> none" || no "S7" "n=$n"

# --- H: health ---------------------------------------------------------------------------
hc(){ # <root> <fixture>
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" NFTBAN_LIB_DIR="$1/cli/lib/nftban" ROOT="$1" bash -c '
        set -uo pipefail
        IFS=$'"'"'\n\t'"'"'
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_UNKNOWN=6
        declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        # shellcheck source=/dev/null
        source "$ROOT/cli/lib/nftban/core/nftban_health_checks_security.sh" >/dev/null 2>&1
        rc=0; nftban_health_check_forward_route_subnet || rc=$?
        echo "RC=$rc RES=${NFTBAN_HEALTH_RESULTS[forward_route_subnet]:-unset} NW=${#NFTBAN_HEALTH_WARNINGS[@]}"
        printf "W: %s\n" "${NFTBAN_HEALTH_WARNINGS[@]+"${NFTBAN_HEALTH_WARNINGS[@]}"}"
        echo "I: ${NFTBAN_HEALTH_ISSUES[forward_route_subnet]:-}"' 2>&1
}
d="$(mkfix h1 "$UPL"$'\n'"$R4" "$LINKS" "$(addr4 198.51.100.1/24)")"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=0 NW=0"* ]] && ok "H1 (negative) source inside -> OK, no warning" || no "H1" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix h2 "$UPL"$'\n'"$R4"$'\n'"route|4|br-old0|192.0.2.0/24|wan0|any|tcp|80|accept|lab|$D8" "$LINKS" "$(addr4 203.0.113.1/24)")"
s0=$(sha256sum < "$d/etc/forward.d/forward.conf")
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RC=1 RES=1 NW=2"* && "$r" == *"W: FWD-ROUTE-SUBNET-MISMATCH: route $I4 IPv4 br-app0 198.51.100.0/24 -> wan0 any tcp 443 accept: MISMATCH: interface br-app0 now carries 203.0.113.1/24"* \
      && "$r" == *"W: FWD-ROUTE-SUBNET-MISMATCH: route $IO IPv4 br-old0 192.0.2.0/24 -> wan0 any tcp 80 accept: MISSING"* && "$r" == *"Review (not run): nftban firewall forward status"* ]] \
    && ok "H2 MISMATCH and MISSING -> WARNING, one warning each, with the status command" || no "H2" "$(tr '\n' '|' <<<"$r")"
[[ ! -e "$d/nftban.calls" && "$s0" == "$(sha256sum < "$d/etc/forward.d/forward.conf")" ]] \
    && ok "H3 read-only: store byte-identical, no command run" || no "H3"

d="$(mkfix h4 "$UPL"$'\n'"$R4" "$LINKS" "")"; : > "$d/addr.fail"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=6 NW=0"* && "$r" == *"I: UNKNOWN: interface addresses could not be read"* ]] \
    && ok "H4 (negative) ip -o addr fails -> UNKNOWN (6), not OK, no warning" || no "H4" "$(tr '\n' '|' <<<"$r")"

# all_calls NAME RC: the real nftban_health_check_all with every check replaced; the check NAME answers RC.
all_calls() {
    bash -c 'src=$1; HEALTH_DISABLED=5; declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; NFTBAN_HEALTH_ERROR_COUNT=0; NFTBAN_HEALTH_WARNING_COUNT=0
        eval "$(sed -n "/^_nftban_health_run_if_on()/,/^}/p; /^nftban_health_check_all()/,/^}/p" "$src")"
        for f in $(grep -oE "nftban_health_(check|init)[a-z0-9_]*" "$src" | sort -u) $(sed -n "s/^ *_nftban_health_run_if_on \([a-z0-9_]*\).*/nftban_health_check_\1/p" "$src"); do
            [[ "$f" == nftban_health_check_all ]] || eval "$f() { :; }"; done
        _nftban_health_derive_counts() { echo "errors=$errors warnings=$warnings"; }
        eval "nftban_health_check_$2() { echo called; return $3; }"
        nftban_health_check_all' _ "$REPO/cli/lib/nftban/core/nftban_health.sh" "$1" "$2" 2>&1 | paste -sd' ' || true
}
r="$(all_calls forward_route_subnet 1)"; if [[ "$r" == "called errors=0 warnings=1" ]]; then
    ok "H5 nftban_health_check_all calls nftban_health_check_forward_route_subnet and counts its warning"
else no "H5 the check is not called by nftban_health_check_all" "$r"; fi
if grep -qF '[forward_route_subnet]="Forward Route Subnets"' "$REPO/cli/lib/nftban/core/nftban_health_render.sh" \
   && grep -qE '^[[:space:]]+for check in .* forward_route_subnet[ ;]' "$REPO/cli/lib/nftban/core/nftban_health_render.sh"; then
    ok "H6 the terminal renderer has a label and lists forward_route_subnet"
else no "H6 render label/list entry missing"; fi

# --- W: host zone vs whitelist (S4 C-2: WARN, the whitelist order is kept) ----------------
hz(){ # <root> <fixture> : the real health check
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" NFTBAN_LIB_DIR="$1/cli/lib/nftban" ROOT="$1" bash -c '
        set -uo pipefail
        IFS=$'"'"'\n\t'"'"'
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_UNKNOWN=6
        declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        # shellcheck source=/dev/null
        source "$ROOT/cli/lib/nftban/core/nftban_health_checks_security.sh" >/dev/null 2>&1
        rc=0; nftban_health_check_forward_hostzone_whitelist || rc=$?
        echo "RC=$rc RES=${NFTBAN_HEALTH_RESULTS[forward_hostzone_whitelist]:-unset} NW=${#NFTBAN_HEALTH_WARNINGS[@]}"
        printf "W: %s\n" "${NFTBAN_HEALTH_WARNINGS[@]+"${NFTBAN_HEALTH_WARNINGS[@]}"}"
        echo "I: ${NFTBAN_HEALTH_ISSUES[forward_hostzone_whitelist]:-}"' 2>&1
}
ZW="hostzone|br-app0|lab|$D8"
ZA="$(addr4 192.0.2.65/26)"$'\n'"$(addr6 2001:db8:17:1::1/64 global)"
d="$(mkfix w1 "$UPL"$'\n'"$ZW" "$LINKS" "$ZA")"; printf '192.0.2.66, 203.0.113.5' > "$d/wl_whitelist_ipv4"
r="$(hz "$REPO" "$d")"
[[ "$r" == *"RC=1 RES=1 NW=1"* && "$r" == *"W: FWD-HOSTZONE-WHITELIST: host zone br-app0: whitelisted 192.0.2.66 is inside br-app0 (192.0.2.65/26): accepted before the zone. Review (not run): nftban firewall forward status"* && "$r" != *203.0.113.5* ]] \
    && ok "W1 a whitelisted address inside a host-zone subnet -> one WARNING naming it; an address elsewhere is not named" || no "W1" "$(tr '\n' '|' <<<"$r")"
r="$(status "$REPO" "$d")"
[[ "$r" == *"Host zones ("*"  host zone br-app0: whitelisted 192.0.2.66 is inside br-app0 (192.0.2.65/26): accepted before the zone"* ]] \
    && ok "W2 forward status prints the same overlap line under Host zones" || no "W2" "$(sed -n '/^Host zones/,/^$/p' <<<"$r" | tr '\n' '|')"
d="$(mkfix w3 "$UPL"$'\n'"$ZW" "$LINKS" "$ZA")"; printf '192.0.2.0/24' > "$d/wl_whitelist_ipv4"; printf '2001:db8:17:1::9' > "$d/wl_whitelist_ipv6"
r="$(hz "$REPO" "$d")"
[[ "$r" == *"RC=1 RES=1 NW=2"* && "$r" == *"whitelisted 192.0.2.0/24 covers br-app0 (192.0.2.65/26): every source on br-app0 is accepted before the zone"* \
   && "$r" == *"whitelisted 2001:db8:17:1::9 is inside br-app0 (2001:db8:17:1::1/64)"* ]] \
    && ok "W3 a whitelisted prefix covering the subnet and an IPv6 address inside it -> two WARNINGs" || no "W3" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix w4 "$UPL"$'\n'"$ZW" "$LINKS" "$ZA")"; printf '203.0.113.5, 198.51.100.0/24' > "$d/wl_whitelist_ipv4"
r="$(hz "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=0 NW=0"* ]] && ok "W4 (negative) whitelist outside the zone subnet -> OK, no warning" || no "W4" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix w5 "$UPL"$'\n'"$R4" "$LINKS" "$ZA")"; printf '192.0.2.66' > "$d/wl_whitelist_ipv4"
r="$(hz "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=0 NW=0"* ]] && ok "W5 (negative) no host zone -> OK, nothing compared" || no "W5" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix w6 "$UPL"$'\n'"$ZW" "$LINKS" "$ZA")"; : > "$d/wl.fail"
r="$(hz "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=6 NW=0"* && "$r" == *"I: UNKNOWN: interface addresses or the whitelist sets could not be read"* ]] \
    && ok "W6 (negative) whitelist set unreadable -> UNKNOWN (6), never OK" || no "W6" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix w7 "$UPL"$'\n'"$ZW" "$LINKS" "")"; : > "$d/addr.fail"
r="$(hz "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=6 NW=0"* ]] && ok "W7 (negative) ip -o addr fails -> UNKNOWN (6), never OK" || no "W7" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix w8 "$UPL" "$LINKS" "$ZA")"; printf '192.0.2.66' > "$d/wl_whitelist_ipv4"
r="$(env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$d" NFTBAN_CONFIG_DIR="$d/etc" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" bash -c '
    IFS=$'"'"'\n\t'"'"'
    source "$LIB"; _nftban_fwd_hostzone_preview br-app0 ""' 2>&1)"
[[ "$r" == *"Preview: host zone on br-app0 (nothing written)."* && "$r" == *"  host zone br-app0: whitelisted 192.0.2.66 is inside br-app0 (192.0.2.65/26): accepted before the zone"* ]] \
    && ok "W8 the hostzone preview names the same overlap before anything is written" || no "W8" "$(tr '\n' '|' <<<"$r")"
r="$(all_calls forward_hostzone_whitelist 1)"
if [[ "$r" == "called errors=0 warnings=1" ]] \
   && grep -qF '[forward_hostzone_whitelist]="Forward Host Zones"' "$REPO/cli/lib/nftban/core/nftban_health_render.sh" \
   && grep -qE '^[[:space:]]+for check in .* forward_hostzone_whitelist; do$' "$REPO/cli/lib/nftban/core/nftban_health_render.sh"; then
    ok "W9 nftban_health_check_all calls the check; the renderer has its label and lists it"
else no "W9 registration or render entry missing"; fi

# --- T: Rule/Label | Policy | State (rule identity, owner 2026-12-15) -------------------
states(){ sed -n '/^Route rows (Rule\/Label | Policy | State/,/^$/p' <<<"$1"; }
kchain(){ # <file> <tag...> : a forward chain listing carrying those rule tags
    local f="$1" t; shift
    { printf 'table ip nftban {\n\tchain forward { # handle 9\n\t\ttype filter hook forward priority filter; policy drop;\n'
      for t in "$@"; do printf '\t\tiifname "br-app0" counter packets 0 bytes 0 accept comment "%s" # handle 1%s\n' "$t" "${#t}"; done
      printf '\t}\n}\n'; } > "$f"
}
RL="route|4|br-app0|198.51.100.0/24|wan0|any|tcp|443|accept|lab|$D8|web"
RH="route|4|br-app0|any|host|any|tcp|22|accept|lab|$D8"
GONE=$(rid 'route|4|br-app0|any|wan0|any|tcp|25')
d="$(mkfix t1 "$UPL"$'\n'"$RL"$'\n'"$RH"$'\n'"$R6" "$LINKS" "$(addr4 198.51.100.1/24)")"
kchain "$d/chain_ip" "nftban:fwd:route:$I4:web" "nftban:fwd:route:$GONE:old.rule"
r="$(states "$(status "$REPO" "$d")")"
[[ "$r" == *"  $I4 (web) | IPv4 br-app0 198.51.100.0/24 -> wan0 any tcp 443 accept | ACTIVE"* ]] \
    && ok "T1 a stored row whose tagged rule is in the kernel and whose interfaces exist -> ACTIVE (id + label shown)" || no "T1" "$(tr '\n' '|' <<<"$r")"
[[ "$r" == *" | IPv4 br-app0 any -> host any tcp 22 accept | STORED ONLY (no host zone on br-app0: nftban firewall forward allow hostzone br-app0 --confirm)"* ]] \
    && ok "T2 host accept row on an interface without a host zone -> STORED ONLY + the zone command" || no "T2" "$(tr '\n' '|' <<<"$r")"
[[ "$r" == *" | IPv6 br-app0 2001:db8:0:1::/64 -> wan0 any tcp 443 accept | NOT APPLIED (rebuild pending: nftban firewall rebuild --confirm)"* ]] \
    && ok "T3 stored row with no kernel rule (no ip6 chain) -> NOT APPLIED + the rebuild command" || no "T3" "$(tr '\n' '|' <<<"$r")"
[[ "$r" == *"  $GONE (old.rule) | (no stored row) | IN KERNEL ONLY (removed from the store; rebuild pending)"* ]] \
    && ok "T4 a tagged kernel rule with no stored row -> IN KERNEL ONLY" || no "T4" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix t5 "$UPL"$'\n'"$RL" $'lo\nwan0\nbr-new1' "")"
kchain "$d/chain_ip" "nftban:fwd:route:$I4:web"
r="$(states "$(status "$REPO" "$d")")"
[[ "$r" == *"  $I4 (web) | IPv4 br-app0 198.51.100.0/24 -> wan0 any tcp 443 accept | INTERFACE MISSING (br-app0): matches nothing; not transferred to another interface"* && "$r" != *ACTIVE* && "$r" != *br-new1* ]] \
    && ok "T5 in-interface gone (a new bridge exists) -> INTERFACE MISSING even with the rule loaded; nothing names or moves to the new bridge" || no "T5" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix t6 "$UPL"$'\n'"$RL" "$LINKS" "")"; : > "$d/chain.fail"
r="$(states "$(status "$REPO" "$d")")"
[[ "$r" == *"| UNKNOWN (the IPv4 nftban chains could not be read)"* && "$r" != *ACTIVE* && "$r" != *"NOT APPLIED"* ]] \
    && ok "T6 forward chain unreadable -> UNKNOWN, never ACTIVE or NOT APPLIED" || no "T6" "$(tr '\n' '|' <<<"$r")"

# --- T7/T8 (S4): a host row in chain fwd_hostzone -> ACTIVE with its counter; zone listed -----
ZH="hostzone|br-app0|lab|$D8"; RZH="route|4|br-app0|any|host|any|tcp|22|accept|lab|$D8"; IZH=$(rid 'route|4|br-app0|any|host|any|tcp|22')
d="$(mkfix t7 "$UPL"$'\n'"$ZH"$'\n'"$RZH" "$LINKS" "")"
kchain "$d/chain_ip"
printf 'table ip nftban {\n\tchain fwd_hostzone { # handle 30\n\t\tiifname "br-app0" tcp dport 22 counter packets 3 bytes 180 accept comment "nftban:fwd:route:%s" # handle 31\n\t}\n}\n' "$IZH" > "$d/hz_ip"
r="$(status "$REPO" "$d")"
[[ "$(states "$r")" == *"  $IZH | IPv4 br-app0 any -> host any tcp 22 accept | ACTIVE"* && "$r" == *"Host zones (traffic from these interfaces to this host: host rows only, the rest dropped):"*"  br-app0"* \
   && "$r" == *"whitelisted source is accepted before the zone"* ]] \
    && ok "T7 host row whose rule is in fwd_hostzone -> ACTIVE; status lists the host zone and the whitelist precedence" || no "T7" "$(tr '\n' '|' <<<"$r")"
d="$(mkfix t8 "$UPL"$'\n'"$ZH"$'\n'"$RZH" "$LINKS" "")"
kchain "$d/chain_ip"
r="$(states "$(status "$REPO" "$d")")"
[[ "$r" == *"  $IZH | IPv4 br-app0 any -> host any tcp 22 accept | NOT APPLIED (rebuild pending: nftban firewall rebuild --confirm)"* ]] \
    && ok "T8 zone stored, no fwd_hostzone chain in the kernel (pre-S4 ruleset) -> NOT APPLIED, not UNKNOWN" || no "T8" "$(tr '\n' '|' <<<"$r")"

# --- K: per-row counters (nft -j, keyed by the rule id) ------------------------------------
jrule(){ # <comment> <packets> <bytes>
    printf '{"rule":{"family":"ip","table":"nftban","chain":"forward","handle":7,"expr":[{"match":{"op":"==","left":{"meta":{"key":"iifname"}},"right":"br-app0"}},{"counter":{"packets":%s,"bytes":%s}},{"accept":null}],"comment":"%s"}}' "$2" "$3" "$1"
}
if command -v jq >/dev/null 2>&1; then
    RZ="route|4|br-app0|any|wan0|any|tcp|80|accept|lab|$D8"; IZ=$(rid 'route|4|br-app0|any|wan0|any|tcp|80')
    d="$(mkfix k1 "$UPL"$'\n'"$RL"$'\n'"$RZ" "$LINKS" "$(addr4 198.51.100.1/24)")"
    kchain "$d/chain_ip" "nftban:fwd:route:$I4:web" "nftban:fwd:route:$IZ"
    printf '{"nftables":[{"metainfo":{"version":"1.0.9"}},{"chain":{"family":"ip","table":"nftban","name":"forward"}},%s,%s,%s]}\n' \
        "$(jrule "nftban:fwd:route:$I4:web" 12 840)" "$(jrule "nftban:fwd:route:$IZ" 0 0)" "$(jrule "nftban:fwd:egress" 99 99)" > "$d/json_ip"
    r="$(states "$(status "$REPO" "$d")")"
    [[ "$r" == *"  $I4 (web) | IPv4 br-app0 198.51.100.0/24 -> wan0 any tcp 443 accept | ACTIVE | 12 packets, 840 bytes since the last rebuild"* ]] \
        && ok "K1 ACTIVE row shows its own counter from nft -j, keyed by the id (12 packets, 840 bytes)" || no "K1" "$(tr '\n' '|' <<<"$r")"
    [[ "$r" == *"  $IZ | IPv4 br-app0 any -> wan0 any tcp 80 accept | ACTIVE | 0 packets, 0 bytes since the last rebuild"* ]] \
        && ok "K2 a counter of 0 is shown as 0 packets, not interpreted" || no "K2" "$(tr '\n' '|' <<<"$r")"
    rm -f "$d/json_ip"
    r="$(states "$(status "$REPO" "$d")")"
    [[ "$r" == *"| ACTIVE | counters UNKNOWN (nft -j or jq not available, or not readable)"* && "$r" != *"0 packets"* ]] \
        && ok "K3 nft -j fails -> counters UNKNOWN, never 0" || no "K3" "$(tr '\n' '|' <<<"$r")"
    printf 'not json\n' > "$d/json_ip"
    r="$(states "$(status "$REPO" "$d")")"
    [[ "$r" == *"| ACTIVE | counters UNKNOWN"* && "$r" != *"packets"* ]] \
        && ok "K4 unparseable JSON -> counters UNKNOWN, never 0" || no "K4" "$(tr '\n' '|' <<<"$r")"
else
    echo "  [NOT_EXECUTED] K1-K4 counters (jq not installed here)"
fi

# --- C3 wording: route lines name interface, subnet and ports only ------------------------
d="$(mkfix c1 "$UPL"$'\n'"$R4"$'\n'"route|4|br-gone|192.0.2.0/24|wan0|any|tcp|80|drop|lab|$D8" "$LINKS" "$(addr4 203.0.113.1/24)")"
r="$(status "$REPO" "$d")"
rl="$(grep -E '^  route ' <<<"$r"; section "$r"; states "$r"; hc "$REPO" "$d")"
if [[ -n "$rl" ]] && ! grep -qiE 'container|project|compose|service|identity' <<<"$rl"; then
    ok "C1 route lines (list, L2 section, health warnings) carry no container/project/compose/service/identity word"
else no "C1" "$(grep -iE 'container|project|compose|service|identity' <<<"$rl" | tr '\n' '|')"; fi

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (S2 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    s2 "$FWD_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 1 ]]; then ok "negative control: S2 fails on the reference tree"; else no "negative control: S2 passed on the reference tree"; fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
