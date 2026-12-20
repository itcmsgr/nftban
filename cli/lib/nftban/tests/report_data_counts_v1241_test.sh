#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: report data ban/whitelist counts are measured or UNKNOWN
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="report-data-counts-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="report_data_counts_v1241_test"
# meta:ta.owner="core"
# meta:ta.module="nft-counting"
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
# meta:description="OPEN_NFT_TRUTH_AND_COUNT_SINGLE_AUTHORITY (RAT-046, v1.241). lib/nftban_report_data.sh nftban_report_collect_all hard-coded WHITELIST_COUNT and every ban count to 0 when jq was missing, and took ACTIVE_BANS / BANS_IPV4 / BANS_IPV6 from .blacklist.* of nftban_nft_count_all_sets, which is the feed set only: a host whose bans are all in the local ban set reported 0 active bans. Runs the REAL nftban_report_collect_all with the REAL nft_schema.sh and an nft stub (other collectors stubbed): feed 0 + local 302 + campaign 1 (IPv4), local 2 (IPv6) -> ACTIVE_BANS 305, BANS_IPV4 303, BANS_IPV6 2, WHITELIST_COUNT 4; an unreadable local ban set -> UNKNOWN, never a number; no jq on PATH -> WHITELIST_COUNT and the ban counts UNKNOWN, not 0. Run against the R4+R7 tree the checks FAIL (negative control). Hermetic; reserved documentation addresses."
# meta:inventory.files="cli/lib/nftban/lib/nftban_report_data.sh,cli/lib/nftban/lib/nft_schema.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin" "$W/nojq" "$W/sets"

# nft stub: $W/sets/<family>.<set> = entry count; missing file = unreadable.
cat > "$W/bin/nft" <<'STUB'
#!/bin/bash
[[ "${1:-}" == "-j" ]] || exit 1
f="$NFTSTUB_DIR/$4.$6"; [[ -f "$f" ]] || exit 1
n=$(cat "$f"); printf '{"nftables":[{"metainfo":{}},{"set":{"elem":['
for ((i=1;i<=n;i++)); do (( i>1 )) && printf ','; printf '"192.0.2.%d"' "$((i % 250 + 1))"; done
printf ']}}]}\n'
STUB
chmod +x "$W/bin/nft"
# PATH without jq: links to the tools the code needs, jq left out
for t in bash cat awk hostname date sed grep tr head; do
    p=$(command -v "$t") && ln -s "$p" "$W/nojq/$t"
done
ln -s "$W/bin/nft" "$W/nojq/nft"
setn() { echo "$2" > "$W/sets/$1"; }
export NFTSTUB_DIR="$W/sets" NFTBAN_LIB_DIR="$LIB_DIR"

awk '/^nftban_report_collect_all\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$LIB_DIR/lib/nftban_report_data.sh" > "$W/fn.sh"
collect() {   # collect <PATH>: prints KEY=VALUE for the count keys
    PATH="$1" bash -c '
        source "$NFTBAN_LIB_DIR/lib/nft_schema.sh"; source "$1"
        for f in _count_bans_24h _count_unbans_24h _count_unique_ips_24h _get_health_status _health_to_class \
                 _collect_module_status _collect_feeds_info _collect_rbl_info _collect_posture_info \
                 _collect_system_resources _collect_suricata_status _collect_dns_status; do eval "$f() { :; }"; done
        declare -A d; nftban_report_collect_all d
        for k in ACTIVE_BANS BANS_IPV4 BANS_IPV6 WHITELIST_COUNT; do echo "$k=${d[$k]}"; done' _ "$W/fn.sh" 2>/dev/null
}
val() { sed -n "s/^$1=//p" <<<"$2"; }

setn ip.blacklist_ipv4 0; setn ip6.blacklist_ipv6 0
setn ip.blacklist_manual_ipv4 302; setn ip6.blacklist_manual_ipv6 2; setn ip.campaign_prefix_ipv4 1
setn ip.whitelist_ipv4 3; setn ip6.whitelist_ipv6 1

echo "[1] measured counts (jq present)"
out=$(collect "$W/bin:$PATH")
[[ "$(val ACTIVE_BANS "$out")" == 305 ]] && ok "ACTIVE_BANS 305 (feed 0 + local 302 + campaign 1 + v6 local 2)" || bad "ACTIVE_BANS: $(val ACTIVE_BANS "$out")"
[[ "$(val BANS_IPV4 "$out")" == 303 && "$(val BANS_IPV6 "$out")" == 2 ]] && ok "BANS_IPV4 303, BANS_IPV6 2" || bad "per family: $out"
[[ "$(val WHITELIST_COUNT "$out")" == 4 ]] && ok "WHITELIST_COUNT 4" || bad "WHITELIST_COUNT: $(val WHITELIST_COUNT "$out")"

echo "[2] unreadable local ban set"
rm -f -- "$W/sets/ip.blacklist_manual_ipv4"
out=$(collect "$W/bin:$PATH")
[[ "$(val ACTIVE_BANS "$out")" == UNKNOWN && "$(val BANS_IPV4 "$out")" == UNKNOWN ]] && ok "ACTIVE_BANS and BANS_IPV4 UNKNOWN, not a number" || bad "unreadable: $out"
setn ip.blacklist_manual_ipv4 302

echo "[3] no jq on PATH"
out=$(collect "$W/nojq")
[[ "$(val WHITELIST_COUNT "$out")" == UNKNOWN ]] && ok "WHITELIST_COUNT UNKNOWN, not 0" || bad "no jq WHITELIST_COUNT: $(val WHITELIST_COUNT "$out")"
[[ "$(val ACTIVE_BANS "$out")" != 0 ]] && ok "ACTIVE_BANS is not a made-up 0 ($(val ACTIVE_BANS "$out"))" || bad "no jq ACTIVE_BANS 0"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
