#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1226 (remaining part): benchmark summarises the sets
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="benchmark-sets-summary-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="benchmark_sets_summary_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="benchmark"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="UX-BENCHMARK-BAN-LATENCY-NEVER-MEASURED-WRITES-LIVE-WHITELIST-NO-VERDICT, remaining part after batch 3 (f89eb8c1b made the command read-only). Up to v1.240 the text view of `nftban benchmark` / `benchmark sets` listed every nft set (about 50 lines, most with 0 elements). Sources the REAL cli/cmd_benchmark.sh with a stub nft (8 sets in two families) and the daemon set writers replaced by recorders: text `sets` and `all` print per-family totals and the 5 largest sets only, plus the --verbose hint; `sets --verbose` lists all 8; --json is unchanged (all 8 keys); an unreadable set list is NOT MEASURED, not an empty list; no target calls a set writer. NFTBAN_TEST_SUBJECT can point at another copy of cmd_benchmark.sh (BEFORE run). Hermetic: stubs only, no daemon, no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_benchmark.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${NFTBAN_TEST_SUBJECT:-$LIB/cli/cmd_benchmark.sh}"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/bin" "$T/conf"

# 8 sets: ip (5) and ip6 (3); element counts 0..40 (documentation addresses only)
elems() { local n=$1 i out=""; for ((i = 1; i <= n; i++)); do out+="\"192.0.2.$i\","; done; echo "[${out%,}]"; }
{
    printf '{"nftables":['
    printf '{"set":{"family":"ip","table":"nftban","name":"blacklist_ipv4","elem":%s}},' "$(elems 40)"
    printf '{"set":{"family":"ip","table":"nftban","name":"whitelist_ipv4","elem":%s}},' "$(elems 3)"
    printf '{"set":{"family":"ip","table":"nftban","name":"feeds_ipv4","elem":%s}},' "$(elems 25)"
    printf '{"set":{"family":"ip","table":"nftban","name":"geoban_ipv4"}},'
    printf '{"set":{"family":"ip","table":"nftban","name":"ddos_ipv4","elem":%s}},' "$(elems 7)"
    printf '{"set":{"family":"ip6","table":"nftban","name":"blacklist_ipv6","elem":%s}},' "$(elems 12)"
    printf '{"set":{"family":"ip6","table":"nftban","name":"whitelist_ipv6"}},'
    printf '{"set":{"family":"ip6","table":"nftban","name":"feeds_ipv6","elem":%s}}' "$(elems 1)"
    printf ']}\n'
} > "$T/sets.json"
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
case "$*" in
  "list ruleset") echo "table ip nftban {}"; exit 0 ;;
  "-j list sets") [[ -f "$BT/sets_fail" ]] && exit 1; cat "$BT/sets.json"; exit 0 ;;
esac
exit 1
EOF
chmod +x "$T/bin/nft"
bench() {
    env PATH="$T/bin:$PATH" BT="$T" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" bash -c '
        nft_ipc_add_element()    { echo "add $*" >> "$BT/writes"; return 0; }
        nft_ipc_delete_element() { echo "del $*" >> "$BT/writes"; return 0; }
        nft_ipc_status()         { return 0; }
        source "$1" || exit 90
        shift
        nftban_cmd_benchmark "$@"
    ' _ "$SRC" "$@" 2>&1
}
set_lines() { grep -cE '^ +(ip|ip6) nftban [a-z0-9_]+: [0-9]+ elements$' <<<"$1"; }

echo "=== benchmark set summary (row 1226 remaining part) ==="
out=$(bench sets)
grep -qx '  ip: 5 sets, 75 elements' <<<"$out" && grep -qx '  ip6: 3 sets, 13 elements' <<<"$out" \
    && ok "S1 sets: totals per family" || bad "S1 no per-family totals"
[[ $(set_lines "$out") -eq 5 ]] && ok "S2 sets: only the 5 largest sets are listed" \
    || bad "S2 sets: $(set_lines "$out") set lines (want 5)"
grep -qx '    ip nftban blacklist_ipv4: 40 elements' <<<"$out" && ! grep -q 'whitelist_ipv6' <<<"$out" \
    && ok "S3 largest first; an empty set is not listed" || bad "S3 order/content wrong"
grep -q 'nftban benchmark sets --verbose' <<<"$out" && ok "S4 the --verbose hint is printed" || bad "S4 no --verbose hint"
out=$(bench sets --verbose)
[[ $(set_lines "$out") -eq 8 ]] && ok "V1 sets --verbose lists all 8 sets" || bad "V1 --verbose: $(set_lines "$out") set lines"
out=$(bench all -n 1)
[[ $(set_lines "$out") -eq 5 ]] && grep -qx '  ip: 5 sets, 75 elements' <<<"$out" \
    && ok "A1 all: same summary" || bad "A1 all: $(set_lines "$out") set lines"
js=$(bench sets --json)
[[ "$(jq 'length' <<<"$js" 2>/dev/null)" == 8 ]] && ok "J1 --json unchanged: all 8 sets" || bad "J1 --json: $js"
: > "$T/sets_fail"
out=$(bench sets)
grep -q 'NOT MEASURED' <<<"$out" && ok "F1 unreadable set list: NOT MEASURED" || bad "F1 unreadable list not reported"
rm -f "$T/sets_fail"
[[ ! -s "$T/writes" ]] && ok "W1 no set writer was called" || bad "W1 writes: $(cat "$T/writes")"

echo "=== benchmark_sets_summary: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
