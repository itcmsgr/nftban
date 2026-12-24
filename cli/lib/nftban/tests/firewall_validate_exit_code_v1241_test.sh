#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 'nftban firewall validate' returns the result of the validator in every output form
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="firewall_validate_exit_code_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241: firewall_validate of cmd_firewall.sh runs here with a stub validator in strict mode and in a condition. For the text, --quiet and --json forms the exit code is 0 for a validator result of 0 and non-zero for 1 (DEGRADED) and 2 (DOWN), in the text form always 1; the text form still prints the status. Before the fix the text form returned 0 for a firewall that was DOWN, so 'nftban update repair' and the update verification reported a passed check. Hermetic: temp dir, stub, no root, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_firewall.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,jq,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,jq,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="firewall_validate_exit_code_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="firewall"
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
SUBJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../cli" && pwd)/cmd_firewall.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"; printf '#!/bin/bash\nexit 0\n' > "$W/bin/nftban-validate"; chmod +x "$W/bin/nftban-validate"
{ grep -E '^readonly VALIDATE_[A-Z_]+=' "$SUBJECT"; sed -n '/^firewall_validate() {/,/^}/p' "$SUBJECT"; } > "$W/fn.sh"
cat > "$W/run.sh" <<'EOF'
set -Eeuo pipefail
source "$W/fn.sh"
nftban_validator_json_routed() { printf '{"status":"%s","findings":[]}' "$ST"; return "$RC"; }
if [[ "$HOW" == condition ]]; then firewall_validate $ARGS || exit $?; else firewall_validate $ARGS; fi
EOF
export W NFTBAN_LIB_DIR="$W"
for how in plain condition; do for args in "" --quiet --json; do for row in "0 protected 0" "1 degraded 1" "2 down 1"; do
    read -r vrc st want <<<"$row"
    out=$(HOW=$how ARGS="$args" RC=$vrc ST=$st bash "$W/run.sh" 2>&1); rc=$?
    # --quiet and --json can pass the validator's own non-zero code on; text is always 0 or 1.
    [[ $rc -eq $want || ( -n "$args" && $want -ne 0 && $rc -eq $vrc ) ]] && ok "$how '${args:-text}' validator $vrc: exit $rc" || no "$how '${args:-text}' validator $vrc" "exit $rc, expected $want"
    if [[ -z "$args" ]]; then
        [[ "$out" == *"Validator Status: ${st^^}"* ]] && ok "$how text form prints ${st^^}" || no "$how text form lost the status" "$out"
    fi
done; done; done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
