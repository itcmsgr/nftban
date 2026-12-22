#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 R4/R7: ban and set counts come from the canonical reader
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="count-canonical-reader-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="count_canonical_reader_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="counters"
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
# meta:description="COUNT-MECH-INDEPENDENT-PARSERS-DISAGREE, COUNT-MECH-MISSING-SHOWN-AS-ZERO-OR-HEALTHY, OPEN_NFT_TRUTH_AND_COUNT_SINGLE_AUTHORITY (v1.241 R4/R7). Up to v1.240 `nftban blacklist count` and `nftban sync status` read the feed sets only (lab4: 298 entries in blacklist_manual_ipv4, blacklist count said 0), sync status used a single-line regex that missed multi-line sets, and snapshot/zabbix/DirectAdmin/nft_schema status used `grep -c elements` (1 for any non-empty set). A stub `nft` executable on PATH serves JSON and multi-line text fixtures for the ip/ip6 nftban sets; the REAL nft_schema.sh is sourced and the REAL nftban_blacklist_count / nftban_sync_status functions are extracted by name. Asserts: the ban-entry producer sums feeds + local ban set + campaign /24 with the set list of `nftban status`; an unreadable set is UNKNOWN (JSON null, text 'unavailable'), never 0; no `grep -c elements` counter remains in the changed files. Run against the v1.240 tree the same checks FAIL (negative control). In-memory, reserved documentation addresses, no traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/lib/nft_schema.sh,cli/lib/nftban/cli/cmd_blacklist.sh,cli/lib/nftban/core/nftban_sync.sh,cli/lib/nftban/cli/cmd_snapshot.sh,cli/lib/nftban/cli/cmd_zabbix.sh,cli/lib/nftban/core/nftban_report_email.sh,cli/lib/nftban/lib/nftban_panel_directadmin.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

# --- stub nft: serves fixtures, fails for a set with no fixture ------------------
# Fixture names: <family>_<set>.json (for nft -j) and <family>_<set>.txt (text form).
mkdir -p "$W/bin" "$W/fx"
cat > "$W/bin/nft" <<'STUB'
#!/usr/bin/env bash
json=0; [[ "${1:-}" == "-j" ]] && { json=1; shift; }
[[ "$*" == "list tables" ]] && { printf 'table ip nftban\ntable ip6 nftban\n'; exit 0; }
# `list table` answers for the table-presence checks of sync status
[[ "${1:-} ${2:-}" == "list table" ]] && { echo "table $3 nftban {"; echo "}"; exit 0; }
[[ "${1:-} ${2:-}" == "list set" ]] || exit 1
f="$NFT_FX/${3}_${5}"
if [[ $json == 1 ]]; then [[ -f "$f.json" ]] && cat "$f.json" && exit 0; else [[ -f "$f.txt" ]] && cat "$f.txt" && exit 0; fi
echo "Error: No such file or directory" >&2; exit 1
STUB
chmod +x "$W/bin/nft"
export NFT_FX="$W/fx" PATH="$W/bin:$PATH"

# mk <family> <set> <addr...>: write both fixture forms; text splits elements over lines
mk() {
    local fam=$1 set=$2; shift 2
    local js="" a first=1 txt="table $fam nftban {\n\tset $set {\n\t\ttype ipv4_addr\n"
    for a in "$@"; do [[ $first == 1 ]] || js+=","; js+="\"$a\""; first=0; done
    printf '{"nftables":[{"metainfo":{"version":"1.0.9"}},{"set":{"family":"%s","name":"%s","table":"nftban","elem":[%s]}}]}\n' "$fam" "$set" "$js" > "$NFT_FX/${fam}_${set}.json"
    if [[ $# -gt 0 ]]; then
        txt+="\t\telements = { $1"; shift
        for a in "$@"; do txt+=",\n\t\t\t     $a"; done
        txt+=" }\n"
    fi
    printf '%b\t}\n}\n' "$txt" > "$NFT_FX/${fam}_${set}.txt"
}
reset_fx() { rm -f -- "$NFT_FX"/*.json "$NFT_FX"/*.txt; }

# Lab-like state: feed set 2, local ban set 3 (admin + module bans), campaign 1, ip6 feed 1
std_fx() {
    reset_fx
    mk ip  blacklist_ipv4        192.0.2.1 198.51.100.0/24
    mk ip  blacklist_manual_ipv4 203.0.113.5 203.0.113.6 203.0.113.7
    mk ip  campaign_prefix_ipv4  198.51.100.0/24
    mk ip  whitelist_ipv4        192.0.2.200 192.0.2.201
    mk ip6 blacklist_ipv6        2001:db8::1
    mk ip6 blacklist_manual_ipv6
    mk ip6 whitelist_ipv6        2001:db8::200
}

export NFTBAN_LIB_DIR="$LIB_DIR"
SCHEMA="$LIB_DIR/lib/nft_schema.sh"
extract() { awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}' "$2"; }

# Runs a snippet in a child shell with the real nft_schema.sh loaded, under the
# CLI IFS ($'\n\t', lib/strict.sh): a default-IFS harness hid a field-split bug.
run() {
    bash -c 'IFS=$'"'"'\n\t'"'"'; source "$1" >/dev/null 2>&1 || exit 97; shift; eval "$1"' _ "$SCHEMA" "$1" 2>&1
}

# ---------------------------------------------------------------------------------
echo "[1] the ban-entry producer: same set list as nftban status"
std_fx
out=$(run 'nftban_nft_ban_entries ipv4'); [[ "$out" == "2 3 1 6" ]] && ok "ipv4 feeds 2 + local 3 + campaign 1 = 6" || bad "ipv4 entries: got '$out'"
out=$(run 'nftban_nft_ban_entries ipv6'); [[ "$out" == "1 0 - 1" ]] && ok "ipv6 feeds 1 + local 0 (no campaign) = 1" || bad "ipv6 entries: got '$out'"
rm -f -- "$NFT_FX/ip_campaign_prefix_ipv4".*
out=$(run 'nftban_nft_ban_entries ipv4'); [[ "$out" == "2 3 - 5" ]] && ok "absent campaign set is omitted, not an error" || bad "no campaign: got '$out'"
rm -f -- "$NFT_FX/ip_blacklist_manual_ipv4".*
out=$(run 'nftban_nft_ban_entries ipv4'); [[ "$out" == "2 UNKNOWN - UNKNOWN" ]] && ok "unreadable local ban set -> total UNKNOWN (not 2)" || bad "unreadable: got '$out'"

# ---------------------------------------------------------------------------------
echo "[2] nftban blacklist count (real function)"
BL_FN="$W/bl.sh"; extract nftban_blacklist_count "$LIB_DIR/cli/cmd_blacklist.sh" > "$BL_FN"
mkdir -p "$W/bl.d"; printf '# x\n203.0.113.5\n203.0.113.6\n' > "$W/bl.d/manual.conf"
blc() { NFTBAN_BLACKLIST_DIR="$W/bl.d" NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban" run "source '$BL_FN'; nftban_blacklist_count $*"; }
std_fx
out=$(blc); [[ "$out" == *"nftables: 7 (IPv4: 6, IPv6: 1)"* ]] && ok "text total includes the local ban set and campaign (7)" || bad "text total: $out"
[[ "$out" == *"local ban set: 3"* ]] && ok "text names the local ban set count" || bad "local ban set line: $out"
js=$(blc --json)
[[ "$(jq -r '.nftables.total' <<<"$js" 2>/dev/null)" == "7" ]] && ok "JSON total 7" || bad "JSON total: $js"
[[ "$(jq -r '.nftables.manual' <<<"$js" 2>/dev/null)" == "3" ]] && ok "JSON manual 3" || bad "JSON manual: $js"
[[ "$(jq -r '.config.total' <<<"$js" 2>/dev/null)" == "2" ]] && ok "config count unchanged (2 data lines)" || bad "config total: $js"
rm -f -- "$NFT_FX/ip6_blacklist_ipv6".*
js=$(blc --json)
[[ "$(jq -r '.nftables.total' <<<"$js" 2>/dev/null)" == "null" ]] && ok "unreadable set -> JSON total null (not a partial sum)" || bad "unreadable JSON total: $js"
out=$(blc); [[ "$out" == *"UNKNOWN"* && "$out" != *"nftables: 6 "* ]] && ok "unreadable set -> text says UNKNOWN" || bad "unreadable text: $out"

# ---------------------------------------------------------------------------------
echo "[3] nftban sync status (real function, multi-line nft text)"
SY_FN="$W/sy.sh"; extract nftban_sync_status "$LIB_DIR/core/nftban_sync.sh" > "$SY_FN"
syc() { NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban" NFTBAN_DATA_DIR="$W/data" \
        run "nftban_output(){ echo \"\$2\"; }; source '$SY_FN'; nftban_sync_status"; }
std_fx
out=$(syc)
grep -Eq '^ *blacklist_ipv4: +2 ' <<<"$out" && ok "multi-line feed set counted (2), not 0" || bad "blacklist_ipv4 line: $(grep blacklist_ipv4 <<<"$out")"
grep -Eq '^ *blacklist_manual_ipv4: +3 ' <<<"$out" && ok "local ban set listed (3)" || bad "blacklist_manual_ipv4 missing: $out"
grep -Eq '^ *whitelist_ipv4: +2 ' <<<"$out" && ok "whitelist_ipv4 2" || bad "whitelist_ipv4 line: $(grep whitelist_ipv4 <<<"$out")"
rm -f -- "$NFT_FX/ip_whitelist_ipv4".*
out=$(syc)
grep -Eq '^ *whitelist_ipv4: +unavailable' <<<"$out" && ok "unreadable set -> 'unavailable', not '0 elements'" || bad "unreadable whitelist: $(grep whitelist_ipv4 <<<"$out")"

# ---------------------------------------------------------------------------------
echo "[4] no text-parser counter left in the changed surfaces"
for f in cli/cmd_snapshot.sh cli/cmd_zabbix.sh lib/nftban_panel_directadmin.sh lib/nft_schema.sh \
         core/nftban_sync.sh cli/cmd_blacklist.sh; do
    code=$(grep -vE '^[[:space:]]*#' "$LIB_DIR/$f")
    if grep -qE 'nft list set.*grep -c|grep -c "elements|grep -c .elements' <<<"$code"; then
        bad "$f still counts with grep -c on nft text"
    else
        ok "$f: no grep -c counter on nft text"
    fi
done
# report email: the blocked/whitelist counts come from the canonical reader
blk=$(awk '/GET REAL DATA FROM NFTABLES/{f=1} /GET THREAT FEEDS STATUS/{f=0} f' "$LIB_DIR/core/nftban_report_email.sh")
grep -q 'nftban_nft_ban_entries' <<<"$blk" && ! grep -q 'nft list set' <<<"$blk" \
    && ok "report email counts via nftban_nft_ban_entries" || bad "report email still parses nft text"
for f in cli/cmd_snapshot.sh cli/cmd_zabbix.sh; do
    grep -q 'nftban_nft_ban_entries' "$LIB_DIR/$f" && ok "$f uses nftban_nft_ban_entries" || bad "$f does not use the canonical producer"
done
# zabbix: an UNKNOWN count is not pushed as a number
zb=$(grep -n 'nftban.active.count' "$LIB_DIR/cli/cmd_zabbix.sh")
grep -q 'nftban_count_is_known' "$LIB_DIR/cli/cmd_zabbix.sh" && [[ -n "$zb" ]] \
    && ok "zabbix gates nftban.active.count on a known count" || bad "zabbix pushes the count unconditionally"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
