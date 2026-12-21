#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 HD-04: system help shows the disable all --flush-rules emergency form
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="system-help-disable-flush-rules-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="system_help_disable_flush_rules_v1241_test"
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
# meta:description="External Validation review v0.2 HD-04. Up to v1.240 the EXAMPLES of the system help (_nftban_system_help, shown for nftban enable/disable/restart --help) gave 'EMERGENCY: nftban disable all' only; the flag that also removes NFTBan rules from the kernel was listed only in the bare 'disable' usage. Authority: nftban_system_disable passes --flush-rules to nftban_disable_all, which handles it. Prints the REAL help function (extracted; text only) and checks both emergency forms and that the plain form says the rules stay loaded. NFTBAN_TEST_SUBJECT can point at another copy of cmd_system.sh (BEFORE run). Hermetic."
# meta:inventory.files="cli/lib/nftban/cli/cmd_system.sh,cli/lib/nftban/lib/service_control.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_system.sh}"
SC="$LIB_DIR/lib/service_control.sh"
awk '/^_nftban_system_help\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$SUBJECT" > "$W/help.sh"
[[ -s "$W/help.sh" ]] || { echo "NOT_EXECUTED: _nftban_system_help not found"; exit 1; }
help=$(NFTBAN_CONFIG_DIR=/etc/nftban bash -c "source '$W/help.sh'; _nftban_system_help" 2>&1)
echo "=== system help: emergency disable forms ==="
grep -q 'case "$arg" in --flush-rules) flush_rules=true' "$SC" \
    && grep -q 'nftban_disable_all "${extra_flags\[@\]}"' "$LIB_DIR/cli/cmd_system.sh" \
    && ok "A1 authority: disable all passes --flush-rules to nftban_disable_all, which handles it" \
    || bad "A1 --flush-rules handling changed: re-read before trusting the help"
grep -qE '^    nftban disable all --flush-rules$' <<<"$help" && ok "H1 EXAMPLES show disable all --flush-rules" \
    || bad "H1 no --flush-rules example"
grep -qE '^    nftban disable all$' <<<"$help" && grep -q 'the rules stay loaded, unmanaged' <<<"$help" \
    && ok "H2 plain form kept and says the rules stay loaded" || bad "H2 plain form / rules-stay note missing"
echo "=== system_help_disable_flush_rules: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
