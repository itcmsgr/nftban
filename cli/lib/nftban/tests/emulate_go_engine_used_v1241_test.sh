#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: nftban emulate uses the Go engine in the lib dir
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="emulate-go-engine-used-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="emulate_go_engine_used_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="emulate"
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
# meta:description="BUG-EMULATE-ALWAYS-SLOW-BASH-FALLBACK. Up to v1.240 nftban_emulate_packet looked for nftban-core with a bare 'command -v' (the binary lives in ${NFTBAN_LIB_DIR}/bin, not on PATH), so the Go engine was never used. Sources the REAL nftban_emulate.sh with NFTBAN_CORE_BIN pointing at a stub engine and nft stubbed on PATH (logs any call, i.e. the Bash path): engine answers -> its JSON is returned and nft is never called; v1.241 one engine: engine without 'emulate' -> UNKNOWN JSON naming the binary, the Bash path never runs; engine error -> UNKNOWN 'engine failed (exit N): <its error>', no Bash fallback; binary missing (or a directory) -> UNKNOWN 'engine unavailable: nftban-core not found at <path>', the Bash path never runs. NFTBAN_TEST_SUBJECT can point at another copy (BEFORE run). Hermetic, reserved documentation IP 192.0.2.10, no traffic."
# meta:inventory.files="cli/lib/nftban/core/nftban_emulate.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_emulate.sh}"
export W
mkdir -p "$W/bin" "$W/core"
printf '#!/bin/sh\necho "nft $*" >> "$W/calls"\nexit 1\n' > "$W/bin/nft"; chmod +x "$W/bin/nft"
mkcore() {  # $1 = mode: ok | unknown | error
    case "$1" in
        ok)      printf '#!/bin/sh\n[ "$1" = emulate ] || exit 9\necho "{\\"engine\\":\\"go\\",\\"ip\\":\\"$2\\"}"\n' ;;
        unknown) printf '#!/bin/sh\necho "Unknown command: $1" >&2\nexit 1\n' ;;
        error)   printf '#!/bin/sh\necho "Error: invalid IP address" >&2\nexit 1\n' ;;
    esac > "$W/core/nftban-core"; chmod +x "$W/core/nftban-core"
}
emu() {  # $1 = core path
    : > "$W/calls"
    ( export NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_CORE_BIN="$1" PATH="$W/bin:/usr/bin:/bin"
      # shellcheck source=/dev/null
      source "$SUBJECT" >/dev/null 2>&1
      set +e
      out=$(nftban_emulate_packet 192.0.2.10 tcp 22 in 2>"$W/err"); rc=$?
      printf 'OUT=%s\nRC=%s\nERR=%s\n' "$out" "$rc" "$(cat "$W/err")" ) 2>&1
}
echo "=== emulate engine selection ==="
mkcore ok; r=$(emu "$W/core/nftban-core")
[[ "$r" == *'OUT={"engine":"go","ip":"192.0.2.10"}'* && "$r" == *"RC=0"* ]] && [[ ! -s "$W/calls" ]] \
    && ok "G1 engine present: its JSON is returned, the Bash path (nft) never runs" || bad "G1: $r / calls: $(tr '\n' ' ' < "$W/calls")"
mkcore unknown; r=$(emu "$W/core/nftban-core")
[[ "$r" == *'"decision": "unknown"'* && "$r" == *"engine unavailable: $W/core/nftban-core does not provide 'emulate'"* && "$r" == *"RC=0"* ]] && [[ ! -s "$W/calls" ]] \
    && ok "U1 engine without emulate: UNKNOWN with the reason, no Bash verdict" || bad "U1: $r / calls: $(tr '\n' ' ' < "$W/calls")"
mkcore error; r=$(emu "$W/core/nftban-core")
[[ "$r" == *'"decision": "unknown"'* && "$r" == *"engine failed (exit 1): Error: invalid IP address"* && "$r" == *"RC=0"* ]] && [[ ! -s "$W/calls" ]] \
    && ok "E1 engine error: UNKNOWN with the engine's error, no Bash fallback" || bad "E1: $r / calls: $(tr '\n' ' ' < "$W/calls")"
mkdir -p "$W/core/adir"; r=$(emu "$W/core/adir")
[[ "$r" == *'"decision": "unknown"'* && "$r" == *"engine unavailable: nftban-core not found at $W/core/adir"* ]] && [[ ! -s "$W/calls" ]] \
    && ok "M2 path is a directory: UNKNOWN engine unavailable, no Bash verdict" || bad "M2: $r"
r=$(emu "$W/core/absent")
[[ "$r" == *'"decision": "unknown"'* && "$r" == *"engine unavailable: nftban-core not found at $W/core/absent"* ]] && [[ ! -s "$W/calls" ]] \
    && ok "M1 binary missing: UNKNOWN engine unavailable, no Bash verdict" || bad "M1: $r"
echo "=== emulate_go_engine_used: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
