#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 RAT-046 part 3: remaining shell counters use the canonical reader
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="count-canonical-reader-p3-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="count_canonical_reader_p3_v1241_test"
# meta:ta.owner="core"
# meta:ta.module="nft-counting"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="120"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="OPEN_NFT_TRUTH_AND_COUNT_SINGLE_AUTHORITY / RAT-046 part 3 (v1.241). The flush previews (_flush_setcount, whitelist, ddos_blocked), the DDoS ladder tiers and the Suricata blocked count, and the nftban_stats_count_active_bans fallback counted text lines of `nft list set` (grep -c expires/timeout, comma split) and turned an unreadable set into 0. They now use lib/nft_schema.sh nftban_nft_count_set / nftban_nft_ban_entries (nft -j). Runs the REAL functions with the REAL nft_schema.sh against an nft stub (JSON for -j, text otherwise) under the CLI IFS: N entries -> N; an unreadable set -> UNKNOWN, never 0; a flush total with one unreadable set -> UNKNOWN; active bans include the campaign /24 set; health perfdata says bans=U when unknown. Static checks: no text-line counting left in the changed functions. Run against the R4+R7 tree the checks FAIL (negative control). Hermetic; reserved documentation addresses; no nft, no network."
# meta:inventory.files="cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/core/nftban_ddos_classic.sh,cli/lib/nftban/core/nftban_ddos_suricata.sh,cli/lib/nftban/core/nftban_stats_collect.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/lib/nft_schema.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin" "$W/sets"

# nft stub. $W/sets/<family>.<set> holds the entry count; no file = unreadable (rc 1).
# -j list set -> JSON with N elements; plain list set -> text, one element per line
# with "timeout ... expires", plus the set's own "flags timeout" line.
cat > "$W/bin/nft" <<'STUB'
#!/bin/bash
j=0; [[ "${1:-}" == "-j" ]] && { j=1; shift; }
read -r -a a <<< "$*"
[[ "${a[0]:-}" == list && "${a[1]:-}" == set ]] || exit 1
f="$NFTSTUB_DIR/${a[2]}.${a[4]}"
[[ -f "$f" ]] || { echo "Error: No such file or directory" >&2; exit 1; }
n=$(cat "$f")
if (( j )); then
    printf '{"nftables":[{"metainfo":{"version":"1.0.9"}},{"set":{"family":"%s","name":"%s","table":"nftban","flags":["timeout"],"elem":[' "${a[2]}" "${a[4]}"
    for ((i=1;i<=n;i++)); do (( i>1 )) && printf ','; printf '"192.0.2.%d"' "$((i % 250 + 1))"; done
    printf ']}}]}\n'
else
    printf 'table %s nftban {\n\tset %s {\n\t\ttype ipv4_addr\n\t\tflags timeout\n' "${a[2]}" "${a[4]}"
    if (( n > 0 )); then
        printf '\t\telements = { '
        for ((i=1;i<=n;i++)); do (( i>1 )) && printf ', '; printf '192.0.2.%d timeout 1h expires 59m' "$((i % 250 + 1))"; done
        printf ' }\n'
    fi
    printf '\t}\n}\n'
fi
STUB
chmod +x "$W/bin/nft"
setn() { echo "$2" > "$W/sets/$1"; }
export NFTSTUB_DIR="$W/sets" NFTBAN_LIB_DIR="$LIB_DIR"

fn() { awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^}/{exit}' "$1"; }
FLUSH="$LIB_DIR/cli/cmd_flush.sh"
STATS="$LIB_DIR/core/nftban_stats_collect.sh"
{ fn "$FLUSH" _flush_setcount; fn "$STATS" nftban_stats_count_active_bans; } > "$W/fns.sh"

# run <snippet>: real nft_schema.sh + extracted functions, CLI IFS, stub nft first on PATH
run() {
    PATH="$W/bin:$PATH" bash -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/lib/nft_schema.sh"; source "$1"
        nftban_stats_get_unified() { return 1; }
        eval "$2"' _ "$W/fns.sh" "$1" 2>&1
}

echo "[1] flush preview counter (_flush_setcount)"
setn ip.blacklist_manual_ipv4 300; setn ip6.blacklist_manual_ipv6 2
out=$(run '_flush_setcount "ip nftban" blacklist_manual_ipv4')
[[ "$out" == 300 ]] && ok "300 entries -> 300 (CLI IFS, \"ip nftban\" split)" || bad "300 entries gave '$out'"
out=$(run '_flush_setcount "ip nftban" blacklist_ipv4')
[[ "$out" == UNKNOWN ]] && ok "unreadable set -> UNKNOWN, not 0" || bad "unreadable set gave '$out'"
out=$(run 'a=$(_flush_setcount "ip nftban" blacklist_ipv4); b=$(_flush_setcount "ip nftban" blacklist_manual_ipv4); nftban_count_sum "$a" "$b"')
[[ "$out" == UNKNOWN ]] && ok "flush total with one unreadable set -> UNKNOWN" || bad "flush total gave '$out'"
setn ip.blacklist_ipv4 0
out=$(run 'a=$(_flush_setcount "ip nftban" blacklist_ipv4); b=$(_flush_setcount "ip nftban" blacklist_manual_ipv4); nftban_count_sum "$a" "$b"')
[[ "$out" == 300 ]] && ok "empty + 300 -> 300 (a read empty set is a known 0)" || bad "known total gave '$out'"

echo "[2] active bans fallback (nftban_stats_count_active_bans)"
setn ip.blacklist_ipv4 10; setn ip.campaign_prefix_ipv4 3; setn ip6.blacklist_ipv6 0
out=$(run 'nftban_stats_count_active_bans')
[[ "$out" == 315 ]] && ok "feeds 10 + manual 300 + campaign 3 + v6 2 -> 315 (as nftban status)" || bad "active bans gave '$out'"
rm -f -- "$W/sets/ip6.blacklist_ipv6"
out=$(run 'nftban_stats_count_active_bans')
[[ "$out" == UNKNOWN ]] && ok "an unreadable ban set -> UNKNOWN" || bad "unreadable ban set gave '$out'"

echo "[3] health perfdata"
blk=$(awk '/local ban_count=/{f=1} f{print} /perfdata=/{exit}' "$LIB_DIR/cli/cmd_health_core.sh")
pd=$(bash -c 'nftban_stats_count_active_bans() { echo UNKNOWN; }; f() { local total_checks=1 ok_count=1 warning_count=0 error_count=0
'"$blk"'
echo "$perfdata"; }; f' 2>&1)
[[ "$pd" == *" bans=U" ]] && ok "unknown ban count -> perfdata bans=U" || bad "perfdata gave '$pd'"
pd=$(bash -c 'nftban_nft_ban_entries() { if [[ $1 == ipv4 ]]; then echo "0 300 2 302"; else echo "0 5 - 5"; fi; }; nftban_count_sum() { echo $(( $1 + $2 )); }; f() { local total_checks=1 ok_count=1 warning_count=0 error_count=0
'"$blk"'
echo "$perfdata"; }; f' 2>&1)
[[ "$pd" == *" bans=307" ]] && ok "stats library not loaded: bans from the ban-set reader (307), not the initial 0" || bad "no-stats perfdata gave '$pd'"
pd=$(bash -c 'f() { local total_checks=1 ok_count=1 warning_count=0 error_count=0
'"$blk"'
echo "$perfdata"; }; f' 2>&1)
[[ "$pd" == *" bans=U" ]] && ok "no reader at all -> bans=U, not 0" || bad "no-reader perfdata gave '$pd'"
pd=$(bash -c 'nftban_stats_count_active_bans() { echo 42; }; f() { local total_checks=1 ok_count=1 warning_count=0 error_count=0
'"$blk"'
echo "$perfdata"; }; f' 2>&1)
[[ "$pd" == *" bans=42" ]] && ok "known ban count kept (bans=42)" || bad "perfdata gave '$pd'"

echo "[4] static: no text-line counting left in the changed sites"
ladder=$(awk '/local penalty_set=/{f=1} f{print} /Tier 4 \(ban 1h\)/{exit}' "$LIB_DIR/core/nftban_ddos_classic.sh")
suri=$(awk '/# Block set stats/{f=1} f{print} /Currently Blocked/{exit}' "$LIB_DIR/core/nftban_ddos_suricata.sh")
fl=$(awk '/^_flush_whitelist\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$FLUSH"; awk '/^_flush_ddos\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$FLUSH")
for pair in "ddos ladder|$ladder" "suricata blocked|$suri" "flush whitelist/ddos|$fl"; do
    name="${pair%%|*}"; body=$(grep -vE '^[[:space:]]*#' <<<"${pair#*|}")
    if grep -qE "grep -c|wc -l|tr ','" <<<"$body"; then bad "$name still counts text lines"; else ok "$name: no text-line counting"; fi
    grep -q "nftban_nft_count_set\|_flush_setcount" <<<"$body" && ok "$name uses the canonical reader" || bad "$name does not use the reader"
done
grep -q '^source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh"' "$FLUSH" && ok "cmd_flush.sh loads the reader at file level (cmd_init does not)" || bad "cmd_flush.sh does not load nft_schema.sh"
grep -q '^_count_set_elements()' "$FLUSH" && bad "dead _count_set_elements still defined" || ok "dead _count_set_elements removed"
grep -q '_confirm_flush "ddos_blocked" "\$count_v4" "\$count_v6"' "$FLUSH" && ok "ddos confirm gets per-family counts" || bad "ddos confirm still passes the total as IPv4"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
