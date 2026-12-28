#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the PortScan log names the address that was handled
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="portscan_block_log_address_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="PORTSCAN-LOG-WRONG-ADDRESS. In-memory unit test with reserved documentation addresses: no traffic, no firewall change. Runs the real ban function while other addresses are in the state. Every 'Blocked' line must name the address that was given to the ban request; before v1.242 it named the last address of the saved state."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_portscan_classic.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_block_log_address_v1242_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan-classic"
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
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

run(){ # <address to ban>; three older addresses are in the state
( export NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB" NFTBAN_DATA_DIR="$SB" NFTBAN_RUN_DIR="$SB"
  # shellcheck source=/dev/null
  source "$LIB/core/nftban_portscan_classic.sh" >/dev/null 2>&1
  set +eu
  # shellcheck disable=SC2034  # read by the sourced library
  PORTSCAN_CLASSIC_STATE_FILE="$SB/state.db"
  _nftban_portscan_classic_log(){ echo "$*"; }
  unset -f nftban_ban
  nft_ipc_ban(){ echo "$1" > "$SB/banned"; }
  for a in 192.0.2.11 192.0.2.12 198.51.100.13; do _PORTSCAN_CLASSIC_IP_BLOCKED[$a]="$(date +%s):600"; _PORTSCAN_CLASSIC_IP_BAN_COUNT[$a]=1; done
  nftban_portscan_classic_block_ip "$1" block ) 2>&1; }
for a in 203.0.113.21 203.0.113.22 192.0.2.23 2001:db8::24; do
    out=$(run "$a")
    eq "$(cat "$SB/banned")" "$a" "the ban request names $a"
    has "$out" "Blocked $a for" "the log line names $a"
done
eq "$(grep -c '^BLOCKED|' "$SB/state.db")" "4" "the state keeps the older entries and the new one"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
