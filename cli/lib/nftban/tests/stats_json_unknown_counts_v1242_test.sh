#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - stats --json with counts that cannot be read
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="stats_json_unknown_counts_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-28"
# meta:description="Runs the real JSON dashboard under set -euo pipefail with stub counters. A count that cannot be read is null, every sum with it is null, and the command ends with 0. Known counts, also a real 0, stay numbers."
#
# meta:inventory.files="cli/lib/nftban/cli/cmd_stats.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="stats_json_unknown_counts_v1242_test"
# meta:ta.owner="stats"
# meta:ta.module="stats"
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
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT
export LIB SB

# run SETS_JSON WHITELIST: prints the data document of nftban stats --json
run(){ SETS="$1" WL="$2" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB" NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" bash -c '
    source "$LIB/cli/cmd_stats.sh" >/dev/null 2>&1; trap - ERR; set -euo pipefail
    nftban_nft_count_all_sets(){ [[ -n "$SETS" ]] && echo "$SETS"; }
    nftban_nft_count_whitelist(){ [[ -n "$WL" ]] && echo "$WL"; }
    nftban_nft_count_set_with_timeout(){ [[ -n "$SETS" ]] && echo 1; }
    nftban_stats_top_ips(){ echo "[]"; }; nftban_stats_top_countries(){ echo "[]"; }; nftban_stats_top_sources(){ echo "[]"; }
    json_output(){ printf "%s" "$2"; }
    nftban_stats_cmd_dashboard --json' 2>/dev/null; }
q(){ jq -c "$1" <<< "$2" 2>/dev/null; }

# the way without the shared counter library: the ban count is UNKNOWN there
o=$(NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB" NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" bash -c '
    source "$LIB/cli/cmd_stats.sh" >/dev/null 2>&1; trap - ERR; set -euo pipefail
    unset -f nftban_nft_count_all_sets nftban_nft_count_set_with_timeout
    nftban_stats_count_active_bans(){ return 1; }; nftban_stats_count_whitelist(){ return 1; }
    nftban_stats_top_ips(){ echo "[]"; }; nftban_stats_top_countries(){ echo "[]"; }; nftban_stats_top_sources(){ echo "[]"; }
    json_output(){ printf "%s" "$2"; }
    nftban_stats_cmd_dashboard --json' 2>/dev/null)
eq "$(q '[.summary.total_bans,.summary.active_bans,.breakdown.blacklist.ipv4,.breakdown.whitelist.total]' "$o")" "[0,null,null,null]" "without the shared counter library: null, and the log count stays a number"
o=$(run "" ""); rc=$?
eq "$rc" 0 "nothing can be read: the command ends with 0"
eq "$(q '[.summary.active_bans,.breakdown.blacklist.total,.breakdown.blacklist.ipv4,.breakdown.whitelist.total,.breakdown.whitelist.ipv6]' "$o")" "[null,null,null,null,null]" "nothing can be read: null, not 0"
o=$(run '{"blacklist":{"ipv4":5,"ipv6":null},"blacklist_manual":{"ipv4":2,"ipv6":0}}' "3 1 4")
eq "$(q '[.summary.active_bans,.breakdown.blacklist.total,.breakdown.blacklist.ipv4,.breakdown.blacklist.ipv6]' "$o")" "[null,null,5,null]" "one count unknown: its sums are null, the known count stays"
eq "$(q '.breakdown.whitelist' "$o")" '{"total":4,"ipv4":3,"ipv6":1}' "the known whitelist stays"
o=$(run '{"blacklist":{"ipv4":5,"ipv6":1},"blacklist_manual":{"ipv4":2,"ipv6":0}}' "0 0 0")
eq "$(q '[.summary.active_bans,.breakdown.blacklist.total,.breakdown.whitelist.total]' "$o")" "[8,6,0]" "all known: the numbers, and a real 0 stays 0"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
