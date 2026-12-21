#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: nftban log is an alias of nftban logs
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="router-log-alias-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="router_log_alias_v1241_test"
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
# meta:description="UX-LOGS-COMMAND-ONLY-RETENTION-NO-STATUS-NO-BANNER (HANDLES 1219), router part. Up to v1.240 'nftban log status' was "Unknown command 'log'" with a did-you-mean hint. Runs the REAL cli/sbin/nftban with the repo lib dir and NFTBAN_LOG_DIR pointing at a sandbox: 'log status', 'log' and 'logs status' print the same NFTBan log-file listing with rc 0; 'log --help' prints the logs usage; 'help log' is a known topic; the registry declares log as an alias of logs. NFTBAN_TEST_SBIN can point at another copy of the router (BEFORE run). Hermetic sandbox, read-only command."
# meta:inventory.files="cli/sbin/nftban,commands.registry.yml,cli/lib/nftban/cli/cmd_logs.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
SBIN="${NFTBAN_TEST_SBIN:-$ROOT/cli/sbin/nftban}"
mkdir -p "$W/log"; printf 'x\n' > "$W/log/nftban.log"
nb() { NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_LOG_DIR="$W/log" NFTBAN_NONINTERACTIVE=1 NFTBAN_NO_BANNER=1 \
       bash "$SBIN" "$@" 2>&1; echo "rc=$?"; }
echo "=== nftban log = nftban logs ==="
ref=$(nb logs status)
[[ "$ref" == *"nftban.log"* && "$ref" == *"rc=0"* ]] || { echo "NOT_EXECUTED: 'logs status' reference failed: $ref"; exit 1; }
out=$(nb log status)
[[ "$out" == "$ref" ]] && ok "L1 'log status' = 'logs status' (rc 0)" || bad "L1 log status: $out"
out=$(nb log)
[[ "$out" == "$ref" ]] && ok "L2 bare 'log' = 'logs status'" || bad "L2 bare log: $out"
out=$(nb log --help)
[[ "$out" == *"Usage: nftban logs"* && "$out" == *"rc=0"* ]] && ok "L3 'log --help' prints the logs usage" || bad "L3: $out"
out=$(nb help log)
[[ "$out" != *"Unknown"* && "$out" == *"rc=0"* ]] && ok "L4 'help log' is a known topic" || bad "L4: $out"
grep -A3 -E '^logs:$' "$ROOT/commands.registry.yml" | grep -qF 'aliases: ["log"]' \
    && ok "R1 registry: log is an alias of logs" || bad "R1 registry alias missing"
echo "=== router_log_alias: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
