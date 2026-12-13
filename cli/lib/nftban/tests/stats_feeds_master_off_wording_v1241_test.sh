#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - stats feed lines follow the feeds master switch
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="stats_feeds_master_off_wording_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 UX-STATS-FEEDS-LOADED-WORDING-WHILE-FEEDS-OFF. Runs the REAL nftban_stats_generate_dashboard (core/nftban_stats_format.sh) in a strict child (set -Eeuo pipefail, IFS newline/tab, ERR trap) over the unified-cache fixture, an nft fixture (documentation ranges only) and an nftban-core stub whose feeds status --json reports the master switch. Negative arm: master switch off -> the Threat Feeds header says the lists are not loaded into the firewall, the THREAT FEEDS section says not enforced and the BANS BY MODULE FEEDS line says not enforced; the old 'loaded into blacklist_ipv4/_ipv6, already counted above' claim is absent. Master on -> the old wording is kept. Unreadable reader (no core, or an answer without master) -> unknown wording, never 'loaded'. In-memory/hermetic: fixtures and stubs only, no traffic, no firewall change."
#
# meta:input="unified-cache, nft and nftban-core fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq"
# meta:inventory.files="cli/lib/nftban/core/nftban_stats_format.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_FEEDS_STORAGE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="stats_feeds_master_off_wording_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="stats"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$SCRIPT_DIR/.." && pwd)/core/nftban_stats_format.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }
grep -q '^_nftban_stats_feeds_master() {' "$SRC" || { echo "PRECONDITION_MISSING: _nftban_stats_feeds_master in $SRC" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION_MISSING: jq" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

SB="$(mktemp -d "${TMPDIR:-/tmp}/stats_feedsoff.XXXXXX")"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/lib/bin" "$SB/nft" "$SB/feeds" "$SB/etc/blacklist.d" "$SB/data"
printf '192.0.2.0/24\n198.51.100.0/24\n' > "$SB/feeds/blocklistde_bruteforce.txt"
cat > "$SB/nft/blacklist_ipv4" <<'EOF'
table ip nftban {
	set blacklist_ipv4 {
		type ipv4_addr
		flags interval
		elements = { 192.0.2.1, 203.0.113.0/24 }
	}
}
EOF
cat > "$SB/cache.json" <<'EOF'
{"blacklist":{"ipv4":{"total":2,"permanent":2,"temporary":0},"ipv6":{"total":0,"permanent":0,"temporary":0}},
 "blacklist_manual":{"ipv4":0,"ipv6":0},
 "feeds":{"ipv4_total":2,"ipv6_total":0,"ips_total":2},
 "geoban":{"countries_blocked":0},
 "bans_by_source":{"login":0,"portscan":0,"ddos":0,"manual":0,"suricata":0}}
EOF
# nftban-core stub: `feeds status --json` prints $SB/fs.json (absent = no answer, rc 1).
cat > "$SB/lib/bin/nftban-core" <<'EOF'
#!/bin/bash
[[ "$1 $2 ${3:-}" == "feeds status --json" && -f "$FS" ]] || exit 1
echo "$(<"$FS")"
EOF
chmod +x "$SB/lib/bin/nftban-core"

cat > "$SB/drive.sh" <<'DRV'
set -Eeuo pipefail
IFS=$'\n\t'
trap 'echo "ERR_TRAP_FIRED line=$LINENO cmd=$BASH_COMMAND" >&2; exit 97' ERR
SB="$1"
export STATS_GEOIP_ENABLED=false
export NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban"
export NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_FEEDS_STORAGE_DIR="$SB/feeds"
timeout(){ shift; "$@"; }
nft(){ local f="$SB/nft/${!#}"; [[ -f "$f" ]] && echo "$(<"$f")" || return 1; }
hostname(){ echo fixture; }
nftban_stats_unified_available(){ return 0; }
nftban_stats_get_unified(){ local v; v=$(jq -r "$1 // empty" "$SB/cache.json" 2>/dev/null) || v=""; echo "${v:-$2}"; }
nftban_stats_ban_sources(){ echo '{"login":0,"portscan":0,"ddos":0,"manual":0,"feeds":2,"suricata":0}'; }
nftban_stats_count_bans(){ echo 0; }
nftban_stats_count_unique_ips(){ echo 0; }
nftban_stats_count_whitelist(){ echo 0; }
nftban_stats_top_countries(){ :; }
nftban_stats_recent_activity(){ :; }
nftban_nft_count_set(){ echo 0; }
nftban_feeds_discover_all(){ echo BLOCKLISTDE_BRUTEFORCE; }
nftban_feeds_get_property(){ echo true; }
# shellcheck source=/dev/null
source "$SRC_FILE"
nftban_stats_generate_dashboard 2026-12-12 2026-12-13
DRV

# run <fs.json content or ""> [libdir]: prints the dashboard; rc in $SB/rc
run() {
    rm -f "$SB/fs.json"; [[ -n "$1" ]] && printf '%s\n' "$1" > "$SB/fs.json"
    local rc=0
    env NFTBAN_LIB_DIR="${2:-$SB/lib}" FS="$SB/fs.json" SRC_FILE="$SRC" LC_ALL=C bash "$SB/drive.sh" "$SB" > "$SB/out" 2> "$SB/err" || rc=$?
    echo "$rc" > "$SB/rc"
}
OLD='loaded into blacklist_ipv4/_ipv6, already counted above'

echo "=== negative arm: master switch off ==="
run '{"master":false,"feeds":[{"feed":"blocklistde_bruteforce","enabled":true,"enforcement":"not_enforced"}]}'
[[ "$(<"$SB/rc")" == 0 ]] && ok "N0 dashboard rendered (rc 0, no ERR trap)" || bad "N0 rc $(<"$SB/rc") $(head -2 "$SB/err")"
grep -qF "$OLD" "$SB/out" && bad "N1 says loaded while the switch is off" || ok "N1 no 'loaded ... already counted above'"
grep -qF 'Threat Feeds (source-list entries on disk; master switch OFF: not loaded into the firewall):' "$SB/out" && ok "N2 Threat Feeds header: not loaded" || bad "N2 header"
grep -qF 'THREAT FEEDS (master switch OFF: lists on disk, not enforced)' "$SB/out" && ok "N3 THREAT FEEDS section: not enforced" || bad "N3 section"
grep -qE '^  FEEDS +2 IPs \(source lists; master switch OFF, not enforced\)$' "$SB/out" && ok "N4 BANS BY MODULE FEEDS: not enforced" || bad "N4 $(grep -m1 '^  FEEDS' "$SB/out")"

echo "=== master switch on: wording kept ==="
run '{"master":true,"feeds":[{"feed":"blocklistde_bruteforce","enabled":true,"enforcement":"enforced"}]}'
grep -qF "Threat Feeds (source-list entries; $OLD):" "$SB/out" && ok "P1 header kept" || bad "P1 header"
grep -qx 'THREAT FEEDS' "$SB/out" && ok "P2 section header kept" || bad "P2 section"
grep -qE '^  FEEDS +2 IPs$' "$SB/out" && ok "P3 FEEDS line kept" || bad "P3 $(grep -m1 '^  FEEDS' "$SB/out")"

echo "=== reader unavailable: unknown, never loaded ==="
run '' "$SB/nolib"
grep -qF "$OLD" "$SB/out" && bad "U1 says loaded with no reader" || ok "U1 no 'loaded' claim without a reader"
grep -qF 'loaded state unknown' "$SB/out" && ok "U2 header: loaded state unknown" || bad "U2 header"
run '{"feeds":[]}'
grep -qF 'THREAT FEEDS (enforcement unknown, see: nftban feeds status)' "$SB/out" && ok "U3 master missing: section unknown" || bad "U3 section"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
