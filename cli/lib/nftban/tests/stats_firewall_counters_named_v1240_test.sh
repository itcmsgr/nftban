#!/usr/bin/env bash
# =============================================================================
# NFTBan - stats FIREWALL COUNTERS reads the named ban counter (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="stats_firewall_counters_named_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="STATS-FIREWALL-COUNTERS-SECTION-NEVER-SHOWN. Runs the REAL nftban_stats_generate_dashboard (core/nftban_stats_format.sh) under set -Eeuo pipefail + ERR trap with a stubbed nft that answers like the shipped ruleset: the input ban rule carries 'counter name input_blacklist_drop' (no packets on the rule line) and the named counter object holds the packets. The FIREWALL COUNTERS section must show the named counter's packets per family (321 v4, 45 v6, total 366) and must not add the forward chain's own anonymous counter (nftban:fwd:). A zero counter keeps the section hidden. FAILS before the fix (the rule-line grep read 0, section never shown), PASSES after. No nftables access."
# meta:input="cli/lib/nftban/core/nftban_stats_format.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep,jq,mktemp"
# meta:inventory.files="cli/lib/nftban/core/nftban_stats_format.sh"
# meta:inventory.binaries="bash,grep,jq,mktemp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_TABLE_IPV4,NFTBAN_TABLE_IPV6"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="stats_firewall_counters_named_v1240_test"
# meta:ta.owner="metrics"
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
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
SRC="$REPO/cli/lib/nftban/core/nftban_stats_format.sh"
[[ -f "$SRC" ]] || { echo "NOT_EXECUTED: missing $SRC" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq not installed" >&2; exit 1; }

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
printf '%s' '{"blacklist":{"ipv4":{"total":0},"ipv6":{"total":0}},"blacklist_manual":{"ipv4":0,"ipv6":0},"feeds":{"ips_total":0},"geoban":{"countries_blocked":0}}' > "$SB/cache.json"

cat > "$SB/drive.sh" <<'DRV'
set -Eeuo pipefail
IFS=$'\n\t'
trap 'echo "ERR_TRAP_FIRED line=$LINENO cmd=$BASH_COMMAND" >&2; exit 97' ERR
SB="$1"; P4="$2"; P6="$3"
export STATS_GEOIP_ENABLED=false
export NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban"
export NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data"
mkdir -p "$NFTBAN_CONFIG_DIR/blacklist.d" "$NFTBAN_DATA_DIR"
timeout(){ shift; "$@"; }
# Shipped ruleset shape: named counter on the input ban rule, anonymous counter on the forward rule.
nft(){
    local IFS=' '
    local a="$*" fam=ip v=4 p="$P4"
    [[ "$a" == *"ip6 nftban"* ]] && { fam=ip6; v=6; p="$P6"; }
    case "$a" in
        "list counter "*" input_blacklist_drop")
            printf 'table %s nftban {\n\tcounter input_blacklist_drop {\n\t\tcomment "Feed/geoban blacklist drops"\n\t\tpackets %s bytes %s\n\t}\n}\n' "$fam" "$p" "$((p * 60))" ;;
        "list table "*)
            printf 'table %s nftban {\n\tchain input {\n\t\t%s saddr @blacklist_ipv%s counter name "input_blacklist_drop" counter name "total_input_drop" drop\n\t}\n\tchain forward {\n\t\t%s saddr @blacklist_ipv%s counter packets 9999 bytes 1 drop comment "nftban:fwd:blacklist"\n\t}\n}\n' \
                "$fam" "$fam" "$v" "$fam" "$v" ;;
        *) return 1 ;;
    esac
}
hostname(){ echo fixture; }
nftban_stats_unified_available(){ return 0; }
nftban_stats_get_unified(){ local v; v=$(jq -r "$1 // empty" "$SB/cache.json" 2>/dev/null) || v=""; echo "${v:-$2}"; }
nftban_stats_ban_sources(){ echo '{"login":0,"portscan":0,"ddos":0,"manual":0,"feeds":0,"suricata":0}'; }
nftban_stats_count_bans(){ echo 0; }
nftban_stats_count_unique_ips(){ echo 0; }
nftban_stats_count_whitelist(){ echo 0; }
nftban_stats_top_countries(){ :; }
nftban_stats_recent_activity(){ :; }
nftban_nft_count_set(){ echo 0; }
nftban_feeds_discover_all(){ :; }
nftban_feeds_get_property(){ echo false; }
# shellcheck source=/dev/null
source "$SRC_FILE"
nftban_stats_generate_dashboard 2026-12-05 2026-12-06
DRV

run(){ local rc=0; LC_ALL=C SRC_FILE="$SRC" bash "$SB/drive.sh" "$SB" "$1" "$2" >"$SB/out" 2>"$SB/err" || rc=$?; echo "$rc"; }

echo "=== named counters 321 (v4) + 45 (v6) ==="
rc=$(run 321 45)
[[ "$rc" == 0 ]] && ok "dashboard rendered (rc 0, no ERR trap)" || no "render" "rc=$rc $(sed -n 1,3p "$SB/err")"
grep -q '^FIREWALL COUNTERS' "$SB/out" && ok "FIREWALL COUNTERS section shown" || no "section hidden" "rule-line grep reads 0"
grep -qE 'IPv4 dropped\.+ +321 packets' "$SB/out" && ok "IPv4 = named counter (321)" || no "IPv4 figure" "$(grep -m1 'IPv4 dropped' "$SB/out" || true)"
grep -qE 'IPv6 dropped\.+ +45 packets' "$SB/out" && ok "IPv6 = named counter (45)" || no "IPv6 figure" "$(grep -m1 'IPv6 dropped' "$SB/out" || true)"
grep -qE 'Total dropped\.+ +366 packets' "$SB/out" && ok "Total = 366 (forward counter 9999 not added)" || no "total" "$(grep -m1 'Total dropped' "$SB/out" || true)"

echo "=== zero counters: section stays hidden ==="
rc=$(run 0 0)
[[ "$rc" == 0 ]] && ! grep -q '^FIREWALL COUNTERS' "$SB/out" && ok "zero packets: no section" || no "zero case" "rc=$rc"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
