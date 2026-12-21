#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 HD-06: `nftban ban` help states the exit code the code returns for a whitelisted IP
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="ban-help-exit-whitelisted-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="ban_help_exit_whitelisted_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="ban"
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
# meta:description="HD-06 (external validation review): the ban help said exit 2 for a whitelisted IP; the whitelist-conflict branch of nftban_cmd_ban returns 1 (text and --json). The help now states 1; the exit code is unchanged. Reads the REAL usage function (sourced) and the return statements of the whitelist-conflict branch in cmd_ban.sh; asserts every one equals the code the help states, and that no exit code 2 for a whitelisted IP remains. Read-only, no traffic/firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_ban.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
F="$LIB_DIR/cli/cmd_ban.sh"
PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
no(){ echo "  [FAIL] $1${2:+ — $2}"; FAIL=$((FAIL+1)); }
[[ -f "$F" ]] || { echo "NOT_EXECUTED: $F missing"; exit 1; }

# NFTBAN_LIB_DIR = this tree: cmd_ban.sh sources lib/cmd_common.sh from it (default
# /usr/lib/nftban, absent on CI runners, so the usage function was never defined there).
help=$(env -i PATH=/usr/bin:/bin NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_CONFIG_DIR=/etc/nftban bash -c 'source "$1" >/dev/null 2>&1; nftban_cmd_ban_usage' _ "$F" 2>/dev/null | tr -s ' \n' '  ')
[[ -n "$help" ]] || { echo "NOT_EXECUTED: usage produced no text"; exit 1; }
# code: the return statements of the whitelist-conflict branch
rets=$(awk '/# Check whitelist conflict/{p=1} p && /return [0-9]+/{match($0, /return [0-9]+/); print substr($0, RSTART+7, RLENGTH-7)} p && /^    fi$/{exit}' "$F" | sort -u | tr '\n' ' ')
if [[ "$rets" == "1 " ]]; then ok "H0 the whitelist-conflict branch returns 1 (text and --json)"; else no "H0 whitelist-conflict returns" "got '$rets'"; fi
if [[ "$help" == *" 1 General error (invalid IP, IPC failure, write failure), or the IP is whitelisted (ban refused)"* && "$help" != *" 2 IP is whitelisted"* ]]; then
    ok "H1 help states exit 1 for a whitelisted IP (matches the code), never 2"
else no "H1 help exit code for a whitelisted IP" "$(grep -o 'Exit Codes:.\{0,200\}' <<<"$help")"; fi

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
