#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 'nftban update repair' reports a clean result only after a firewall check
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_repair_summary_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241: the steps of 'nftban update repair' are about packages. The function _update_repair_summary of cmd_update.sh runs here with a stub nftban: validator exit 0 gives the clean line and return 0; exit 1, 2 and a missing nftban give no clean line, name the next commands and return 1. W: _cmd_update_repair ends through that function and the unchecked success sentence is gone. Hermetic: temp dir, stub, no root, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_update.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,grep,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_repair_summary_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="update"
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
SUBJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../cli" && pwd)/cmd_update.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"
sed -n '/^_update_repair_summary() {/,/^}/p' "$SUBJECT" > "$W/fn.sh"
[[ -s "$W/fn.sh" ]] && ok "the summary function exists" || no "the summary function is missing"

run_with() { # $1 = exit code of the validator, or "missing"
    rm -f "$W/bin/nftban" "$W/args"
    if [[ "$1" != missing ]]; then
        printf '#!/bin/bash\necho "$*" >> "%s/args"\nexit %s\n' "$W" "$1" > "$W/bin/nftban"
        chmod +x "$W/bin/nftban"
    fi
    local sh; sh=$(command -v bash)
    out=$(PATH="$W/bin" "$sh" -c 'source "$1"; _update_repair_summary' _ "$W/fn.sh" 2>&1); rc=$?
}

echo "=== S. the result follows the firewall check ==="
run_with 0
[[ $rc -eq 0 && "$out" == *"The firewall check passed."* ]] && ok "check passed: clean result, exit 0" || no "check passed" "rc=$rc $out"
[[ "$(cat "$W/args" 2>/dev/null)" == "firewall validate" ]] && ok "the validator was asked" || no "the validator was not asked"
for code in 1 2 missing; do
    run_with "$code"
    [[ $rc -eq 1 && "$out" != *"check passed"* ]] && ok "validator $code: no success, exit 1" || no "validator $code" "rc=$rc $out"
    [[ "$out" == *"nftban status"* && "$out" == *"nftban-installer --repair"* ]] && ok "validator $code: names the next commands" || no "validator $code: next commands missing"
done

echo "=== W. 'update repair' uses it ==="
body=$(sed -n '/^_cmd_update_repair() {/,/^}/p' "$SUBJECT")
grep -q '_update_repair_summary || repair_status=1' <<<"$body" && ok "the summary decides the exit code" || no "the summary is not used"
grep -q 'Repair completed successfully' <<<"$body" && no "unchecked success sentence" || ok "no unchecked success sentence"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
