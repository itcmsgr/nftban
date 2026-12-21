#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 HD-01: nftban firewall help lists the safe-change and session verbs
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="firewall-help-lists-recovery-verbs-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="firewall_help_lists_recovery_verbs_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-help"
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
# meta:description="External Validation review v0.2 HD-01. Up to v1.240 'nftban firewall help' (show_firewall_help) listed no rebuild --confirm, confirm, rollback, render-boot or whitelist-session although the dispatcher runs them. Sources the REAL cmd_firewall.sh only to call show_firewall_help (prints text; no firewall call). For each verb: the dispatcher arm exists (authority) and the help names it; the help states the 30 s minimum that the rebuild parser enforces. NFTBAN_TEST_SUBJECT can point at another copy of cmd_firewall.sh (BEFORE run). Hermetic."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_firewall.sh}"
AUTH="$LIB_DIR/cli/cmd_firewall.sh"
# Only the help function is needed: extract it instead of sourcing the whole module.
awk '/^show_firewall_help\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SUBJECT" > "$W/help.sh"
[[ -s "$W/help.sh" ]] || { echo "NOT_EXECUTED: show_firewall_help not found"; exit 1; }
help=$(bash -c "source '$W/help.sh'; show_firewall_help" 2>&1)
echo "=== firewall help: recovery and session verbs ==="
for v in confirm rollback render-boot whitelist-session; do
    grep -qE "^        ${v}\)" "$AUTH" || { bad "D-$v dispatcher arm missing (authority changed)"; continue; }
    grep -qE "^  ${v}( |$)" <<<"$help" && ok "H-$v listed" || bad "H-$v not in firewall help"
done
grep -qE '"\$_cc_grace" -ge 30' "$AUTH" && grep -q 'rebuild --confirm\[=SECONDS\]' <<<"$help" && grep -q 'at least 30' <<<"$help" \
    && ok "H-confirm rebuild --confirm listed with the 30 s minimum the parser enforces" || bad "H-confirm rebuild --confirm / minimum missing"
echo "=== firewall_help_lists_recovery_verbs: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
