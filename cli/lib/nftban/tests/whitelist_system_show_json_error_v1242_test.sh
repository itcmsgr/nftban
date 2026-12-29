#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - whitelist-system show --json without a system whitelist
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="whitelist_system_show_json_error_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-28"
# meta:description="Runs the real function on a host without the system whitelist file. The answer is one JSON document with success=false and the file name, and the exit code is 1."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_system_ip.sh,cli/lib/nftban/helpers/json_output.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="whitelist_system_show_json_error_v1242_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist"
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

o=$(NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB" NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" bash -c '
    source "$LIB/core/nftban_system_ip.sh" >/dev/null 2>&1; trap - ERR; set +e
    NFTBAN_WHITELIST_SYSTEM="$SB/none.conf"; nftban_show_system_whitelist --json' 2>"$SB/err"); rc=$?
eq "$rc" 1 "exit code 1"
eq "$(jq -c '[.success,.error]' <<< "$o" 2>/dev/null)" "[false,\"System whitelist not found: $SB/none.conf\"]" "one JSON document that names the file"
eq "$(cat "$SB/err")" "" "nothing on standard error"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
