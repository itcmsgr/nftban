#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban sync help` states the exit codes the sync returns (partial = 3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="sync-help-partial-exit-code-v1240-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="v1.240 port lane, residual of BUG-SYNC-PARTIAL-REPORTED-AS-SUCCESS (v1.236 F1b, 71d6668d). The fix made a partial sync exit 3 (cmd/nftban-core/cmd_sync.go syncExitPartial) and the wrapper warns on 3, but `nftban sync help` still said '0 completed (a partial result is printed as a warning)' and listed no exit 3, so an operator or script reading the help took a partial sync for exit 0. Hermetic: sources the sync library and reads its help; asserts every exit code declared in cmd_sync.go is listed, exit 0 does not cover a partial result, exit 3 is listed as PARTIAL, and the wrapper still has its exit-3 branch. No nft, no daemon, no firewall change."
# meta:ta.id="sync_help_partial_exit_code_v1240_test"
# meta:ta.owner="firewall"
# meta:ta.module="sync"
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
# meta:inventory.files="cli/lib/nftban/core/nftban_sync.sh,cmd/nftban-core/cmd_sync.go"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_ROOT="$(cd "$TEST_DIR/.." && pwd)"
REPO_ROOT="$(cd "$LIB_ROOT/../../.." && pwd)"
SYNC_LIB="$LIB_ROOT/core/nftban_sync.sh"
GO_SYNC="$REPO_ROOT/cmd/nftban-core/cmd_sync.go"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad() { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

echo "=== sync help: exit codes match the sync contract ==="

# Fixtures present before any verdict is read.
[[ -r "$SYNC_LIB" ]] && ok "fixture: $SYNC_LIB" || { bad "fixture missing: $SYNC_LIB"; exit 1; }
[[ -r "$GO_SYNC" ]] && ok "fixture: $GO_SYNC" || { bad "fixture missing: $GO_SYNC"; exit 1; }

# The help as the operator sees it (the library sourced, the function run).
HELP="$(NFTBAN_LIB_DIR="$LIB_ROOT" bash -c 'source "$1" >/dev/null 2>&1 && nftban_sync_help' _ "$SYNC_LIB" 2>/dev/null)"
[[ "$HELP" == *"EXIT CODES:"* ]] && ok "help prints an EXIT CODES section" || { bad "help has no EXIT CODES section"; exit 1; }

# The EXIT CODES block: lines after the heading up to the next blank line.
CODES="$(awk '/^EXIT CODES:/{f=1;next} f&&/^[[:space:]]*$/{exit} f' <<<"$HELP")"

# Exit codes declared by nftban-core sync (the contract the wrapper returns AS IS).
mapfile -t GO_CODES < <(sed -n 's/^[[:space:]]*syncExit[A-Za-z]*[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$GO_SYNC")
[[ "${#GO_CODES[@]}" -ge 5 ]] && ok "cmd_sync.go declares ${#GO_CODES[@]} non-zero exit codes (${GO_CODES[*]})" \
    || bad "could not read the exit-code constants from cmd_sync.go (got ${#GO_CODES[@]})"

for c in 0 "${GO_CODES[@]}"; do
    if [[ "$CODES" =~ (^|$'\n')[[:space:]]*${c}[[:space:]] ]]; then
        ok "help lists exit $c"
    else
        bad "help does not list exit $c"
    fi
done

line0="$(awk '$1=="0"' <<<"$CODES")"
if [[ -n "$line0" && "${line0,,}" != *partial* ]]; then
    ok "exit 0 does not cover a partial result: '$line0'"
else
    bad "exit 0 claims to cover a partial result (or is missing): '$line0'"
fi

line3="$(awk '$1=="3"' <<<"$CODES")"
if [[ "$line3" == *PARTIAL* ]]; then
    ok "exit 3 is described as PARTIAL: '$line3'"
else
    bad "exit 3 is not described as PARTIAL: '$line3'"
fi

# The wrapper's own exit-3 branch (71d6668d) is still there.
FULL_SRC="$(NFTBAN_LIB_DIR="$LIB_ROOT" bash -c 'source "$1" >/dev/null 2>&1 && declare -f nftban_sync_full' _ "$SYNC_LIB" 2>/dev/null)"
if [[ "$FULL_SRC" =~ 3\)[[:space:]]+nftban_output\ \"warning\"\ \"Firewall\ sync\ PARTIAL ]]; then
    ok "nftban_sync_full warns on exit 3 (PARTIAL)"
else
    bad "nftban_sync_full has no exit-3 PARTIAL branch"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
