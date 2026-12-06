#!/usr/bin/env bash
# =============================================================================
# NFTBan - update preflight has a memory/swap arm (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_preflight_memory_arm_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="OPEN_ROLLOUT_MEMORY_PRESSURE_PREFLIGHT_SCOPE. Runs the REAL _cmd_update_preflight (extracted from cli/cmd_update.sh, with /proc/meminfo pointed at a fixture file) and reads only its memory line. A host using >= 80% memory with no swap gets a WARN naming the OOM risk; a host with headroom gets PASS with the swap state; a meminfo without MemAvailable is WARN 'not measured'. The arm never turns the preflight into BLOCKED by itself. FAILS before the fix (there was no memory line), PASSES after. Other preflight arms run against stubs and their verdicts are not asserted."
# meta:input="cli/lib/nftban/cli/cmd_update.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,mktemp,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.binaries="bash,awk,mktemp,grep"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_CACHE_DIR,NFTBAN_DATA_DIR,NFTBAN_WATCHDOG_MEM_WARNING,NFTBAN_UPDATE_SKIP_HIGH_LOAD"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_preflight_memory_arm_v1240_test"
# meta:ta.owner="update"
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
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
SRC="$REPO/cli/lib/nftban/cli/cmd_update.sh"
[[ -f "$SRC" ]] || { echo "NOT_EXECUTED: missing $SRC" >&2; exit 1; }

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d" "$W/cache" "$W/data/state"
FN=$(awk '/^_cmd_update_preflight\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC")
[[ -n "$FN" ]] || { echo "NOT_EXECUTED: _cmd_update_preflight not found" >&2; exit 1; }
FN="${FN//\/proc\/meminfo/$W/meminfo}"

# Memory line of the preflight for the fixture in $W/meminfo.
memline(){
    local out
    out=$(W="$W" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
          NFTBAN_UPDATE_SKIP_HIGH_LOAD=0 UPDATE_LOCK_FILE="$W/none.lock" bash -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        nft(){ return 1; }
        nftban(){ return 0; }
        _update_detect_ssh_port(){ :; }
        eval "$1"
        _cmd_update_preflight || true' _ "$FN" 2>&1)
    grep -E 'PF[0-9]+: Memory' <<< "$out" || true
}

echo "=== 90% used, no swap -> WARN with OOM risk ==="
printf 'MemTotal:        1000000 kB\nMemFree:          50000 kB\nMemAvailable:     100000 kB\nSwapTotal:             0 kB\n' > "$W/meminfo"
l=$(memline)
[[ "$l" == *"[WARN]"*"Memory 90% used"*"no swap"*"OOM"* ]] && ok "WARN: 90% used, no swap, OOM named" || no "no memory WARN" "$l"

echo "=== 40% used, 2 GiB swap -> PASS with swap state ==="
printf 'MemTotal:        1000000 kB\nMemAvailable:     600000 kB\nSwapTotal:       2097152 kB\n' > "$W/meminfo"
l=$(memline)
[[ "$l" == *"[PASS]"*"Memory 40% used"*"swap 2048 MiB"* ]] && ok "PASS: 40% used, swap 2048 MiB" || no "headroom line" "$l"

echo "=== no MemAvailable -> WARN not measured ==="
printf 'MemTotal:        1000000 kB\nSwapTotal:             0 kB\n' > "$W/meminfo"
l=$(memline)
[[ "$l" == *"[WARN]"*"not measured"* ]] && ok "unmeasured is WARN, not PASS" || no "unmeasured" "$l"

echo "=== the arm is WARN-only: it is never a FAIL line ==="
printf 'MemTotal:        1000000 kB\nMemAvailable:       1000 kB\nSwapTotal:             0 kB\n' > "$W/meminfo"
l=$(memline)
[[ -n "$l" && "$l" != *"[FAIL]"* ]] && ok "99% used is still WARN, not FAIL" || no "memory arm blocks" "$l"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
