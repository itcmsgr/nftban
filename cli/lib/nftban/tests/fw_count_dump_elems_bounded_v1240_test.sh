#!/usr/bin/env bash
# =============================================================================
# NFTBan - rebuild step 7 element count: bounded cost + identical count (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="fw_count_dump_elems_bounded_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="PERF-FIREWALL-REBUILD-COUNT-DUMP-ELEMS-QUADRATIC-UNDER-LOCK: _fw_count_dump_elems (rebuild step 7, inside the write boundary) must count a 10,000-element nft set dump within a bounded time, and must give the SAME count as the pre-v1.240 implementation (kept here as the oracle) on generated dumps: comments with commas, trailing comma, empty set, intervals, IPv6, timeouts, multiline. The shipped function is extracted and called in the step-7 form under set -Eeuo pipefail and IFS=newline-tab. Documentation IPs only; in-memory files; no nft/host change."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,tr,timeout"
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:inventory.binaries="bash,awk,grep,sed,tr,timeout"
# meta:inventory.env_vars="NFTBAN_TEST_FWCOUNT_BOUND_S"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="fw_count_dump_elems_bounded_v1240_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-rebuild"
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

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
FW="${NFTBAN_TEST_FW_FILE:-$REPO_ROOT/cli/lib/nftban/cli/cmd_firewall.sh}"
# Measured on lab4 (2 vCPU): the v1.240 form counts 10,000 elements in well under
# 1 s; the pre-v1.240 form needs ~172 s. 20 s keeps >= 5x headroom on a slow CI.
BOUND_S="${NFTBAN_TEST_FWCOUNT_BOUND_S:-20}"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
[[ -f "$FW" ]] || { echo "FATAL: $FW not found" >&2; exit 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# ---- the shipped function, extracted verbatim ----
FN="$WORK/fn.sh"
awk '/^_fw_count_dump_elems\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$FW" > "$FN"
grep -q '_fw_count_dump_elems()' "$FN" && ok "extracted _fw_count_dump_elems()" \
  || { no "could not extract _fw_count_dump_elems()"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; }
# shellcheck source=/dev/null
source "$FN"

# ---- oracle: the pre-v1.240 implementation (origin/main 9544de95, :3296-3308) ----
_old_count_dump_elems() {
    local f="$1" blob commas
    [[ -f "$f" ]] || { echo 0; return 0; }
    blob=$(tr '\n\t' '  ' < "$f" 2>/dev/null | grep -oP 'elements = \{\s*\K[^}]+' || true)
    blob=$(printf '%s' "$blob" | sed 's/comment "[^"]*"//g')
    blob="${blob// /}"
    blob="${blob%,}"
    [[ -z "$blob" ]] && { echo 0; return 0; }
    commas="${blob//[^,]/}"
    echo $(( ${#commas} + 1 ))
}

# Step-7 call form: _bl_before=$((_bl_before + $(_fw_count_dump_elems "$_dump")))
step7() { local _bl_before=0; _bl_before=$((_bl_before + $(_fw_count_dump_elems "$1"))); echo "$_bl_before"; }

# gen <file> <n> <kind> — write an nft-style `list set` dump with n elements.
# kinds: v4 | v4c (comments with commas) | v4i (intervals) | v6 | v6t (timeouts+comments)
gen() {
    local out="$1" n="$2" kind="$3" i a b e
    local -a nets=(192.0.2 198.51.100 203.0.113)
    {
        printf 'table ip nftban {\n\tset blacklist_ipv4 {\n\t\ttype ipv4_addr\n\t\tflags interval,timeout\n'
        if (( n > 0 )); then
            printf '\t\telements = { '
            for (( i = 0; i < n; i++ )); do
                a=$(( i % 254 + 1 )); b=$(( i / 254 % 3 ))
                case "$kind" in
                    v4)  e="${nets[b]}.$a" ;;
                    v4c) e="192.0.2.$a comment \"loginmon,ssh,$i\"" ;;
                    v4i) e="198.51.100.$(( (i % 32) * 8 ))/29" ;;
                    v6)  printf -v e '2001:db8:%x:%x::1' $(( i / 65536 )) $(( i % 65536 )) ;;
                    v6t) printf -v e '2001:db8::%x timeout 1h expires 59m30s comment "a,b"' "$i" ;;
                esac
                if (( i + 1 < n )); then
                    if (( i % 3 == 2 )); then printf '%s,\n\t\t\t     ' "$e"; else printf '%s, ' "$e"; fi
                else
                    printf '%s' "$e"
                fi
            done
            printf ' }\n'
        fi
        printf '\t}\n}\n'
    } > "$out"
}

# ---- PARITY: shipped vs oracle ----
parity() {
    local lbl="$1" f="$2" exp="${3:-}" got old
    got=$(step7 "$f"); old=$(_old_count_dump_elems "$f")
    if [[ "$got" == "$old" && ( -z "$exp" || "$got" == "$exp" ) ]]; then
        ok "parity: $lbl = $got"
    else
        no "parity: $lbl" "new=$got old=$old want=${exp:-old}"
    fi
}
pbody() { printf '%b' "$2" > "$WORK/p.nft"; parity "$1" "$WORK/p.nft" "${3:-}"; }

pbody "single-line x3"              'elements = { 192.0.2.1, 198.51.100.2, 203.0.113.3 }' 3
pbody "wrapped multiline x3"        'elements = { 192.0.2.1 timeout 1h expires 59m,\n\t198.51.100.2 timeout 2h,\n\t203.0.113.3 }' 3
pbody "comment with commas x1"      'elements = { 192.0.2.1 comment "a,b,c" }' 1
pbody "comment + timed x2"          'elements = { 192.0.2.1 timeout 1h expires 5m comment "x,y", 198.51.100.7 }' 2
pbody "trailing comma x2"           'elements = { 192.0.2.1, 198.51.100.2, }' 2
pbody "trailing comma + newline"    'elements = { 192.0.2.1,\n\t\t198.51.100.2,\n\t}' 2
pbody "empty { }"                   'elements = { }' 0
pbody "empty {}"                    'elements = {}' 0
pbody "lone comma {,}"              'elements = { , }'
pbody "no elements block"           'type ipv4_addr\n\tflags interval,timeout' 0
pbody "interval + range"            'elements = { 192.0.2.0/24, 198.51.100.1-198.51.100.9 }' 2
pbody "IPv6 host/cidr/range x3"     'elements = { 2001:db8::1, 2001:db8:1::/48, 2001:db8::a-2001:db8::f }' 3
pbody "two elements blocks"         'set a {\n elements = { 192.0.2.1, 192.0.2.2 }\n}\nset b {\n elements = { 2001:db8::1 }\n}'
pbody "comment-only element"        'elements = { comment "a,b" }'
: > "$WORK/empty.nft"; parity "zero-byte file" "$WORK/empty.nft" 0
[[ "$(step7 "$WORK/does_not_exist.nft")" == "0" ]] && ok "missing file = 0" || no "missing file"

for spec in "v4:1" "v4:762" "v4c:500" "v4i:256" "v6:1200" "v6t:900" "v4:0"; do
    gen "$WORK/g.nft" "${spec#*:}" "${spec%%:*}"
    parity "generated ${spec}" "$WORK/g.nft" "${spec#*:}"
done

# ---- TIME: bounded at 10,000 elements (the old form took ~172 s on lab4) ----
gen "$WORK/big.nft" 10000 v6t
_t0=$(date +%s%N)
if big=$(timeout "$BOUND_S" bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; _fw_count_dump_elems "$2"' _ "$FN" "$WORK/big.nft"); then
    _ms=$(( ($(date +%s%N) - _t0) / 1000000 ))
    [[ "$big" == "10000" ]] && ok "10,000-element dump counted = 10000 in ${_ms} ms (bound ${BOUND_S} s)" \
        || no "10,000-element count" "got=$big"
else
    no "10,000-element dump NOT counted within ${BOUND_S} s" "set NFTBAN_TEST_FWCOUNT_BOUND_S to raise the bound"
fi

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
