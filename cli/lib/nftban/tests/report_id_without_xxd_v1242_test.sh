#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the report id does not need xxd
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="report_id_without_xxd_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-28"
# meta:description="xxd is not installed on minimal systems. The id of the report email must have eight random hex digits without it."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_report_email.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="report_id_without_xxd_v1242_test"
# meta:ta.owner="report"
# meta:ta.module="report"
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

line=$(grep -E '^ *report_id=' "$LIB/core/nftban_report_email.sh")
o=$(LINE="$line" bash -c 'set -euo pipefail; xxd(){ return 127; }; eval "$LINE"; echo "$report_id"' 2>/dev/null)
eq "$([[ "$o" =~ ^[0-9]{14}-[0-9a-f]{8}$ ]] && echo yes || echo "'$o'")" yes "eight random hex digits without xxd"
eq "$(grep -cE '^[^#]*\| *xxd ' "$LIB/core/nftban_report_email.sh")" 0 "the report file does not call xxd"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
