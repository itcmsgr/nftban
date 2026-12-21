#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 U13: status names health check as the verdict, diagnostics as full diagnostics
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status-health-check-label-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_health_check_label_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
# meta:description="UX-HEALTH-CHECK-ALIAS-LABELLED-FULL-DIAGNOSTICS (U13). Up to v1.240 the status QUICK COMMANDS block and the status help SEE ALSO said 'nftban health check  Full diagnostics', but cmd_health.sh routes check (with '', truth, axes) to the read-only Go protection verdict and runs the extended checks only under diagnostics. Authority: both dispatcher arms in cmd_health.sh. Checks the two status lines now label check as the verdict and name diagnostics; a negative arm replays the v1.240 line. NFTBAN_TEST_SUBJECT can point at another copy of cmd_status.sh (BEFORE run). Static, hermetic."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/cli/cmd_health.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_status.sh}"
HEALTH="$LIB_DIR/cli/cmd_health.sh"
labels_ok() {
    ! grep -qE 'nftban health check +Full diagnostics' "$1" \
      && [[ $(grep -cE 'nftban health check +Protection verdict \(read-only\)' "$1") -eq 2 ]] \
      && [[ $(grep -cE 'nftban health diagnostics +Full diagnostics' "$1") -eq 2 ]]
}
echo "=== status: health check label ==="
grep -qE '^        check\|""\|truth\|axes\)' "$HEALTH" && grep -qE '^        diagnostics\|detailed\)' "$HEALTH" \
    && ok "A1 authority: check = verdict path, diagnostics = extended checks (cmd_health.sh)" \
    || bad "A1 cmd_health.sh routing changed: re-read before trusting the labels"
labels_ok "$SUBJECT" && ok "L1 quick commands and SEE ALSO: check = verdict, diagnostics = full diagnostics" \
    || bad "L1 labels: $(grep -nE 'nftban health (check|diagnostics) ' "$SUBJECT" | tr '\n' ' ')"
printf '%s\n' '    echo "  nftban health check      Full diagnostics"' '  nftban health check         Full diagnostics' > "$W/old.sh"
labels_ok "$W/old.sh" && bad "N1 the v1.240 lines passed (check is blind)" || ok "N1 the v1.240 lines fail the check"
echo "=== status_health_check_label: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
