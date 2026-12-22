#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (stats): space-separated producer output split under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="stats_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), stats area. The CLI runs with IFS=$'\n\t' (no space). T1: the REAL nftban_stats_top_ips (core/nftban_stats_collect.sh, which itself sets IFS=$'\n\t') over a fixture ban log reports each IP with its count (the old `read -r count ip` put '2 192.0.2.1' in count and skipped every row). T2: the REAL nftban_stats_top_countries aggregates counts per country (old: ip held '<ip> <count>', count empty). T3: the REAL cmd_stats.sh statement reading the REAL _nftban_stats_temporary_counts ('<v4> <v6> <total>') under IFS=$'\n\t' yields three fields. In-memory unit test, reserved documentation IPs (192.0.2.0/24), no traffic or firewall change; nft counters and the GeoIP lookup are stubs."
# meta:input="cli/lib/nftban/core/nftban_stats_collect.sh,cli/lib/nftban/cli/cmd_stats.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,sort,head,grep,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,sort,head,grep,mktemp"
# meta:inventory.env_vars="NFTBAN_BAN_LOG,STATS_TOP_N,STATS_GEOIP_ENABLED"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="stats_ifs_split_v1241_test"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
L="$W/bans.log"
{
    echo "2026-12-20 10:00:00|ssh|login|192.0.2.1|5|BANNED|x"
    echo "2026-12-20 11:00:00|ssh|login|192.0.2.1|5|BANNED|x"
    echo "2026-12-20 12:00:00|ssh|login|192.0.2.2|5|BANNED|x"
} > "$L"

run_collect() { # run_collect <function call...>; output on stdout
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_BAN_LOG="$L" STATS_TOP_N=10 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_stats_collect.sh" >/dev/null 2>&1 || { echo "SOURCE-FAILED"; exit 0; }
        [[ "$IFS" == $'"'"'\n\t'"'"' ]] || echo "IFS-NOT-STRICT"
        nftban-core() { echo "ZZ/Testland"; }
        "$@"' _ "$@" 2>&1
}

echo "=== T1. nftban_stats_top_ips under the file's IFS=\$'\\n\\t' ==="
out=$(STATS_GEOIP_ENABLED=false run_collect nftban_stats_top_ips 10 1970-01-01 2099-12-31)
if [[ "$out" == *'"ip":"192.0.2.1","count":2,'* && "$out" == *'"ip":"192.0.2.2","count":1,'* && "$out" != *IFS-NOT-STRICT* ]]; then
    ok "both IPs reported with their counts"
else
    no "top IPs" "[$out]"
fi

echo "=== T2. nftban_stats_top_countries under the file's IFS=\$'\\n\\t' ==="
out=$(STATS_GEOIP_ENABLED=true run_collect nftban_stats_top_countries 10 1970-01-01 2099-12-31)
if [[ "$out" == *'"country":"ZZ"'* && "$out" == *'"count":3'* && "$out" != *IFS-NOT-STRICT* ]]; then
    ok "country count aggregates both IPs (3 bans)"
else
    no "top countries" "[$out]"
fi

echo "=== T3. cmd_stats.sh temporary counts read ==="
stmt=$(grep -F 'read -r temp_v4 temp_v6 total_temp <<<"$(_nftban_stats_temporary_counts)"' "$LIBDIR/cli/cmd_stats.sh" | grep -v '^[[:space:]]*#')
prod=$(awk '/^_nftban_stats_temporary_counts\(\)/{f=1} f{print} f&&/^\}/{exit}' "$LIBDIR/cli/cmd_stats.sh")
if [[ $(grep -c . <<<"$stmt") -ne 1 || -z "$prod" ]]; then
    no "statement or producer not found in cmd_stats.sh" "stmt=$(grep -c . <<<"$stmt")"
else
    out=$(bash -c '
        IFS=$'"'"'\n\t'"'"'
        nftban_nft_count_set_with_timeout() { echo 2; }
        nftban_count_sum() { echo $(( $1 + $2 )); }
        eval "$1"; eval "$2"
        printf "%s|%s|%s" "$temp_v4" "$temp_v6" "$total_temp"' _ "$prod" "$stmt")
    [[ "$out" == "4|4|8" ]] && ok "temp_v4=4 temp_v6=4 total=8" || no "temporary counts split" "[$out]"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
