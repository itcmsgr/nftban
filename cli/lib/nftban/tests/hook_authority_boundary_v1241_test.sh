#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 N-5 - hook authority criterion + forward boundary bypass reporting
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="hook_authority_boundary_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="HOOK-AUTHORITY-CRITICAL-ON-DOCKER, FWD-BOUNDARY-BYPASS-PATHS-NOT-REPORTED, STATUS-PROTECTED-IGNORES-FORWARD (v1.241 N-5, owner rules). nftban_validate_hook_authority used to call ANY foreign table hooked at input/forward CRITICAL (every Docker host). In nftables a drop in any base chain is final and an accept only ends its own chain, so presence is not a violation. Now: CRITICAL = NFTBan's own ip/ip6 input or forward chain missing, not hooked, or not policy drop, or a foreign `fwd to`/`dup to` (actual bypass); UNKNOWN (never OK) = something unreadable; WARN = foreign flowtable or `saddr set`; INFO = foreign hooks that coexist, br_netfilter. Drives the REAL lib with a fixture-driven stub nft. Arms: C1 Docker-like foreign ip filter (input+forward) and ip nat hooks with own chains at drop -> info, rc 0, 'coexists'; C2 own ip forward policy accept -> critical + rebuild fix; C3 own ip6 input missing -> critical; C4 foreign netdev `fwd to` -> critical bypass; C5 foreign flowtable -> warn, not critical; C6 nft list tables fails -> unknown rc 1; C7 own chain unreadable -> unknown; C8 nft absent -> unknown; C9 --json carries authority + counts; S1-S4 nftban_forward_bypass_scan: fwd/dup CRITICAL, flowtable WARN, saddr set WARN, NFTBan's own tables ignored, clean table -> nothing; F1 forward status prints NOT PROTECTED for a forward policy accept; F2 forward status prints the boundary section (non-root: namespaces UNKNOWN, never none); F3 a foreign forward-hook table is listed once (the list was printed twice); F4 (root only, stubbed find/readlink/timeout/nsenter) other network namespaces are inspected with their pid under the CLI newline-tab IFS (was '(pid ) could not be inspected' for every namespace); F5 (root only) find exiting 1 because a process ended during the /proc walk keeps the namespace list under pipefail (was 'could not be listed'). Negative control: on the reference tree C1 is CRITICAL. In-memory/hermetic, no traffic/firewall change."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/lib/nftban_forward.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,grep,awk"
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/lib/nftban_forward.sh"
# meta:inventory.binaries="bash,mktemp,grep,awk"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="hook_authority_boundary_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward-policy"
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

echo "=== v1.241 N-5: hook authority criterion + forward boundary ==="
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
# nft stub, driven by $FIX: tables (list tables), tables.fail, chain_<fam>_<ch> (content;
# absent = "No such file or directory"; .err = other error), table_<fam>_<name>, ruleset.
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == "-a" ]] && shift
case "$1 $2" in
  "list tables") [[ -f "$FIX/tables.fail" ]] && { echo "Error: netlink: Operation not permitted" >&2; exit 1; }; cat "$FIX/tables"; exit 0 ;;
  "list chain")  f="$FIX/chain_$3_$5"
                 [[ -f "$f.err" ]] && { echo "Error: netlink: Operation not permitted" >&2; exit 1; }
                 [[ -f "$f" ]] || { echo "Error: No such file or directory" >&2; exit 1; }
                 cat "$f"; exit 0 ;;
  "list table")  cat "$FIX/table_$3_$4" 2>/dev/null || exit 1; exit 0 ;;
  "list ruleset") cat "$FIX/ruleset" 2>/dev/null; exit 0 ;;
esac
exit 0
EOF
chmod 0755 "$SB/bin/nft"

own(){ # <dir> <fam> <ch> <policy>
    printf 'table %s nftban {\n\tchain %s {\n\t\ttype filter hook %s priority filter; policy %s;\n\t}\n}\n' "$2" "$3" "$3" "$4" > "$1/chain_$2_$3"
}
mkfix(){ # <name> : own chains at drop, no foreign table
    local d="$SB/$1"; mkdir -p "$d"
    for f in ip ip6; do for c in input forward; do own "$d" $f $c drop; done; done
    printf 'table ip nftban\ntable ip6 nftban\n' > "$d/tables"
    printf '%s' "$d"
}
foreign(){ # <dir> <fam> <name> <content-body>
    printf 'table %s %s\n' "$2" "$3" >> "$1/tables"
    printf 'table %s %s {\n%s\n}\n' "$2" "$3" "$4" > "$1/table_$2_$3"
}
DOCKER_FILTER=$'\tchain DOCKER-USER {\n\t}\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy accept;\n\t\tcounter jump DOCKER-USER\n\t}\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t}'
DOCKER_NAT=$'\tchain PREROUTING {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t}\n\tchain OUTPUT {\n\t\ttype nat hook output priority -100; policy accept;\n\t}'

# ha <root> <fixture> [PATH] : runs the classifier in a real child; prints rc|level then details
ha(){
    env -i PATH="${3:-$SB/bin:/usr/bin:/bin}" FIX="$2" NFTBAN_LIB_DIR="$1/cli/lib/nftban" LIB="$1/cli/lib/nftban/core/nftban_firewall_conflicts.sh" ARGS="${4:-}" bash -c '
        source "$LIB" >/dev/null 2>&1
        rc=0
        if [[ -n "$ARGS" ]]; then out=$(nftban_validate_hook_authority $ARGS) || rc=$?; echo "JSON $out"
        else nftban_validate_hook_authority --quiet >/dev/null 2>&1 || rc=$?; fi
        echo "RC=$rc LEVEL=${NFTBAN_HOOK_AUTHORITY_LEVEL:-unset}"
        printf "D: %s\n" "${NFTBAN_HOOK_AUTHORITY_DETAILS[@]}"' 2>&1
}

c1(){
    local root="$1" d r
    d="$(mkfix c1)"; foreign "$d" ip filter "$DOCKER_FILTER"; foreign "$d" ip nat "$DOCKER_NAT"
    r="$(ha "$root" "$d")"
    if [[ "$r" == *"RC=0 LEVEL=info"* && "$r" == *"'ip filter' hooks: input forward (coexists"* && "$r" == *"'ip nat' hooks: output prerouting (coexists"* && "$r" != *CRITICAL* ]]; then
        ok "C1 Docker-like foreign ip filter (input+forward) + ip nat, own chains drop -> info (coexists), rc 0"
    else no "C1" "$(tr '\n' '|' <<<"$r")"; fi
}
c1 "$REPO"

d="$(mkfix c2)"; own "$d" ip forward accept
r="$(ha "$REPO" "$d")"
[[ "$r" == *"RC=2 LEVEL=critical"* && "$r" == *"CRITICAL: NFTBan's own ip forward chain is not policy drop. Fix: nftban firewall rebuild"* ]] \
    && ok "C2 own ip forward policy accept -> critical + rebuild fix" || no "C2" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix c3)"; rm -f "$d/chain_ip6_input"
r="$(ha "$REPO" "$d")"
[[ "$r" == *"RC=2 LEVEL=critical"* && "$r" == *"CRITICAL: NFTBan's own ip6 input chain is missing"* ]] \
    && ok "C3 own ip6 input chain missing -> critical" || no "C3" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix c4)"; foreign "$d" netdev f2x $'\tchain ing {\n\t\ttype filter hook ingress device "eth0" priority 0; policy accept;\n\t\tip saddr 192.0.2.10 fwd to "eth1"\n\t}'
r="$(ha "$REPO" "$d")"
[[ "$r" == *"RC=2 LEVEL=critical"* && "$r" == *'CRITICAL: bypass: netdev f2x: `fwd to` sends packets out without the IP forward hook: ip saddr 192.0.2.10 fwd to "eth1"'* ]] \
    && ok "C4 foreign netdev 'fwd to' -> critical bypass" || no "C4" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix c5)"; foreign "$d" inet f2ft $'\tflowtable ft {\n\t\thook ingress priority filter\n\t\tdevices = { "eth0", "docker0" }\n\t}\n\tchain fw {\n\t\ttype filter hook forward priority 10; policy accept;\n\t\tct state established flow add @ft\n\t}'
r="$(ha "$REPO" "$d")"
[[ "$r" == *"RC=1 LEVEL=warn"* && "$r" == *"WARN: inet f2ft: flowtable ft: flows offloaded to it skip the forward hook"* && "$r" != *CRITICAL* ]] \
    && ok "C5 foreign flowtable -> warn, not critical" || no "C5" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix c6)"; : > "$d/tables.fail"
r="$(ha "$REPO" "$d")"
[[ "$r" == *"RC=1 LEVEL=unknown"* && "$r" == *"UNKNOWN: listing the nftables tables failed"* ]] \
    && ok "C6 nft list tables fails -> unknown (rc 1), never ok" || no "C6" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix c7)"; : > "$d/chain_ip_forward.err"
r="$(ha "$REPO" "$d")"
[[ "$r" == *"RC=1 LEVEL=unknown"* && "$r" == *"UNKNOWN: NFTBan's own ip forward chain could not be read"* ]] \
    && ok "C7 own chain unreadable -> unknown" || no "C7" "$(tr '\n' '|' <<<"$r")"

mkdir -p "$SB/nonft"; for b in bash cat awk grep sed mkdir dirname readlink find id; do p=$(command -v $b) && ln -sf "$p" "$SB/nonft/$b"; done
d="$(mkfix c8)"
r="$(ha "$REPO" "$d" "$SB/nonft")"
[[ "$r" == *"RC=1 LEVEL=unknown"* && "$r" == *"UNKNOWN: nft not found"* ]] \
    && ok "C8 nft absent -> unknown, never ok" || no "C8" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix c9)"; own "$d" ip forward accept
r="$(ha "$REPO" "$d" "" "--json")"
[[ "$r" == *'JSON {"authority":"critical","critical":1,"unknown":0,"warn":0,"info":'* && "$r" == *'"details":["CRITICAL: NFTBan'"'"'s own ip forward chain is not policy drop'* ]] \
    && ok "C9 --json carries authority, counts and details" || no "C9" "$(tr '\n' '|' <<<"$r")"

# S1-S4: the shared scanner (pure text)
scan(){ env -i PATH="/usr/bin:/bin" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" TXT="$1" bash -c 'source "$LIB"; nftban_forward_bypass_scan "$TXT"' 2>&1; }
r="$(scan $'table netdev a {\n\tchain c {\n\t\tfwd to "eth1" # handle 4\n\t\tdup to "eth2"\n\t}\n}')"
[[ "$r" == *$'CRITICAL\tnetdev a: `fwd to` sends packets out without the IP forward hook: fwd to "eth1"'* && "$r" == *$'CRITICAL\tnetdev a: `dup to`'* ]] \
    && ok "S1 fwd to / dup to -> CRITICAL (handle stripped)" || no "S1" "$(tr '\n' '|' <<<"$r")"
r="$(scan $'table inet b {\n\tflowtable ft {\n\t}\n\tchain p {\n\t\tip saddr set 198.51.100.1\n\t}\n}')"
[[ "$r" == *$'WARN\tinet b: flowtable ft:'* && "$r" == *$'WARN\tinet b: rewrites source addresses before NFTBan checks them: ip saddr set 198.51.100.1'* ]] \
    && ok "S2 flowtable and saddr set -> WARN" || no "S2" "$(tr '\n' '|' <<<"$r")"
r="$(scan $'table ip nftban {\n\tchain c {\n\t\tfwd to "eth1"\n\t}\n}\ntable ip raw {\n\tflowtable ft {\n\t}\n}')"
[[ -z "$r" ]] && ok "S3 NFTBan's own tables (ip nftban, ip raw) are not scanned" || no "S3" "$r"
r="$(scan $'table ip filter {\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy accept;\n\t\tcounter accept\n\t}\n}')"
[[ -z "$r" ]] && ok "S4 a clean foreign table -> no finding" || no "S4" "$r"

# F1/F2: forward status (as a non-root user)
d="$(mkfix f1)"; own "$d" ip forward accept; foreign "$d" ip filter "$DOCKER_FILTER"
cat "$d/chain_ip_forward" > "$d/ruleset"; cat "$d/table_ip_filter" >> "$d/ruleset"
mkdir -p "$d/etc/forward.d"; : > "$d/etc/forward.d/forward.conf"
r="$(env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$d" NFTBAN_CONFIG_DIR="$d/etc" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" bash -c 'source "$LIB"; nftban_forward_status' 2>&1)"
[[ "$r" == *"  ip: NOT PROTECTED: forwarded traffic is accepted unless a rule drops it (policy accept, expected drop). Fix: nftban firewall rebuild --confirm"* ]] \
    && ok "F1 forward status: own forward policy accept -> NOT PROTECTED + fix" || no "F1" "$(grep -n 'ip:' <<<"$r" | tr '\n' '|')"
n=$(grep -cx '  ip filter' <<<"$r" || true)
[[ "$n" == 1 && "$r" == *$'Foreign forward-hook chains:\n  ip filter\n'* ]] \
    && ok "F3 forward status lists a foreign forward-hook table once (was printed twice)" || no "F3" "count=$n"
if [[ $(id -u) -ne 0 ]]; then
    [[ "$r" == *"Paths outside the nftban forward chain (kernel facts; read-only):"* && "$r" == *"  UNKNOWN: macvlan/ipvlan interfaces and host-network containers were NOT checked"* && "$r" == *"(they coexist: NFTBan's drop is final"* ]] \
        && ok "F2 forward status: boundary section; non-root -> namespaces UNKNOWN (never none); foreign hooks coexist" || no "F2" "$(sed -n '/^Paths outside/,/^$/p' <<<"$r" | tr '\n' '|')"
else echo "  [NOT_EXECUTED] F2 non-root UNKNOWN arm (running as root)"; fi

# F4: other network namespaces under the CLI's IFS=$'\n\t' (strict mode). The "ns pid" pairs
# were read with the default-IFS `read`, so pid stayed empty: "(pid ) could not be inspected"
# for every namespace. Stubbed find/readlink/timeout/nsenter (no namespace is entered);
# the root check is real, so this arm runs as root only.
if [[ $(id -u) -eq 0 ]]; then
    mkdir -p "$SB/ns/bin"
    printf '#!/bin/sh\necho "net:[4026531840]"\n' > "$SB/ns/bin/readlink"
    printf '#!/bin/sh\nprintf "%%s\\n" "/proc/4000001/ns net:[4026532001]" "/proc/4000002/ns net:[4026531840]"\n' > "$SB/ns/bin/find"
    printf '#!/bin/sh\nshift; exec "$@"\n' > "$SB/ns/bin/timeout"
    printf '#!/bin/sh\n[ -n "$2" ] || exit 1\necho "2: mv0@if2: <BROADCAST,MULTICAST,UP> mtu 1500 qdisc noqueue state UP \\\\    macvlan mode bridge"\n' > "$SB/ns/bin/nsenter"
    chmod +x "$SB/ns/bin/"*
    r="$(env -i PATH="$SB/ns/bin:/usr/bin:/bin" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" bash -c 'IFS=$'"'"'\n\t'"'"'; source "$LIB"; nftban_forward_boundary_facts' 2>&1)"
    [[ "$r" == *$'OUTSIDE\tmacvlan mv0 in network namespace net:[4026532001] (pid 4000001): leaves by its parent NIC'* && "$r" != *"(pid )"* && "$r" != *"could not be inspected"* ]] \
        && ok "F4 namespaces are inspected with their pid under IFS=\$'\\n\\t' (was '(pid ) could not be inspected')" || no "F4" "$(tr '\n' '|' <<<"$r")"
    # F5: find exits 1 when a process ends during the /proc walk; under the CLI's pipefail
    # the whole list was discarded ("could not be listed").
    printf '#!/bin/sh\nprintf "%%s\\n" "/proc/4000001/ns net:[4026532001]" "/proc/4000002/ns net:[4026531840]"\necho "find: /proc/4000003: No such file or directory" >&2\nexit 1\n' > "$SB/ns/bin/find"
    r="$(env -i PATH="$SB/ns/bin:/usr/bin:/bin" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" bash -c 'set -o pipefail; IFS=$'"'"'\n\t'"'"'; source "$LIB"; nftban_forward_boundary_facts' 2>&1)"
    [[ "$r" == *$'OUTSIDE\tmacvlan mv0 in network namespace net:[4026532001] (pid 4000001)'* && "$r" != *"could not be listed"* ]] \
        && ok "F5 a process ending during the /proc walk (find rc 1) keeps the namespace list under pipefail (was 'could not be listed')" || no "F5" "$(tr '\n' '|' <<<"$r")"
else echo "  [NOT_EXECUTED] F4/F5 namespace arms (need root for the real EUID check)"; fi

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (C1 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    c1 "$FWD_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 1 ]]; then ok "negative control: C1 fails on the reference tree (foreign hook = CRITICAL there)"; else no "negative control: C1 passed on the reference tree"; fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
