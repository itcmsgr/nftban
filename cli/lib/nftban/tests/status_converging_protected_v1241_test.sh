#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status maps the validator's "converging" to PROTECTED, exit 0 (D3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_converging_protected_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 owner D3 (contract 26_), BUG-STATUS-MAPS-VALIDATOR-CONVERGING-TO-DOWN. The Go validator returns converging only after every DOWN/critical/error/family check passed, with exit 0; cmd_status.sh mapped it through its `*)` fall-through to DOWN, exit 2. Runs the REAL _nftban_protection_state_validator and output_brief (sourced cmd_status.sh, strict child shell) over validator-document fixtures, the real _status_section_system, and the real nftban_render_operator_readiness. Positive: converging -> PROTECTED:converging, brief rc 0, State 'PROTECTED (converging)', readiness Operational YES. Negative arms (converging never masks anything): degraded -> DEGRADED rc 1, down -> DOWN rc 2, an unknown status -> DOWN rc 2, validator missing -> DOWN rc 2. In-memory/hermetic: fixture documents and function stubs only, no traffic, no firewall change."
#
# meta:input="validator JSON fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_output.sh,cli/sbin/nftban"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CACHE_DIR,NFTBAN_STATE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_converging_protected_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$LIB/cli/cmd_status.sh"
DISP="$(cd "$LIB/../../.." && pwd)/cli/sbin/nftban"
for f in "$SRC" "$DISP" "$LIB/core/nftban_output.sh"; do [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }; done
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION_MISSING: jq" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_conv.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cache/health" "$T/state" "$T/empty"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$T/state/install_state"   # a host where NFTBan may write rules
printf 'PROTECTED\n' > "$T/cache/health/health_status.cache"
printf '#!/bin/sh\nexit 0\n' > "$T/validator"; chmod +x "$T/validator"
BASH_BIN="$(command -v bash)"
STRICT='set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"
doc() { printf '{"schema_version":"1.84.0","status":"%s","findings":%s}' "$1" "${2:-[]}"; }

# run <validator bin> <validator document> <code>: sourced cmd_status.sh, stubs, then <code>.
run() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" \
        NFTBAN_CONFIG_DIR="$T/empty" NFTBAN_NO_BANNER=1 FX_BIN="$1" FX_OUT="$2" "$BASH_BIN" -c '
        set +e; source "$1" >/dev/null 2>&1; trap - ERR
        _NFTBAN_VALIDATOR_BIN="$FX_BIN"; _NFTBAN_VALIDATOR_CACHE=""
        nftban_validator_json_routed() { printf "%s" "$FX_OUT"; }
        _status_package_consistency() { echo ""; }
        nftban_stats_count_active_bans() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }
        _status_install_txn_summary() { echo COMMITTED; }; _check_config_divergence() { :; }
        '"$STRICT"'
        eval "$2"' _ "$SRC" "$3" 2>&1
}
READ='raw=$(_nftban_protection_state 2>/dev/null) || true; echo "$raw"'
BRIEF='rc=0; out=$(output_brief 2>/dev/null) || rc=$?; echo "${out%% |*} RC=$rc"'

echo "=== D3: converging is PROTECTED with the reason, exit 0 ==="
out=$(run "$T/validator" "$(doc converging)" "$READ")
[[ "$out" == "PROTECTED:converging" ]] && ok "C1 reader: converging -> PROTECTED:converging (was DOWN)" || bad "C1: $out"
out=$(run "$T/validator" "$(doc converging)" "$BRIEF")
[[ "$out" == "PROTECTED:converging RC=0" ]] && ok "C2 status --brief: PROTECTED:converging, exit 0 (was DOWN, exit 2)" || bad "C2: $out"
out=$(run "$T/validator" "$(doc converging)" '_status_section_system "$(_nftban_protection_state 2>/dev/null || true)" "$(_nftban_protection_state 2>/dev/null || true)" "CONSISTENT|package and installed files match|-"')
[[ "$out" == *"State............... PROTECTED (converging)"* && "$out" == *"rules loaded, nftband active"* ]] \
    && ok "C3 status text: State 'PROTECTED (converging)', Firewall line agrees" || bad "C3: $out"
# JSON: output_json takes its top-level status and reason from the same reader result.
if grep -q 'json_runtime_raw=$(_nftban_protection_state) || true' "$SRC" \
   && grep -q 'local json_base_state="${json_state_raw%%:\*}"' "$SRC" \
   && grep -q 'local json_reason="${json_state_raw#\*:}"' "$SRC"; then
    ok "C4 status --json: top-level status/reason are split from the same reader result (PROTECTED, \"converging\")"
else bad "C4 output_json no longer derives status/reason from the reader"; fi

echo "=== converging never masks a fault (negative arms) ==="
out=$(run "$T/validator" "$(doc degraded '[{"code":"VAL-CHAIN-001","severity":"error"}]')" "$BRIEF")
[[ "$out" == "DEGRADED:D-CHAIN RC=1" ]] && ok "N1 degraded document: DEGRADED, exit 1" || bad "N1: $out"
out=$(run "$T/validator" "$(doc down)" "$BRIEF")
[[ "$out" == DOWN*" RC=2" ]] && ok "N2 down document: DOWN, exit 2" || bad "N2: $out"
out=$(run "$T/validator" "$(doc somethingnew)" "$BRIEF")
[[ "$out" == DOWN*" RC=2" ]] && ok "N3 unrecognised status: still DOWN, exit 2 (only converging was added)" || bad "N3: $out"
out=$(run "$T/no-such-validator" "" "$BRIEF")
[[ "$out" == DOWN*" RC=2" ]] && ok "N4 validator unavailable: DOWN, exit 2" || bad "N4: $out"
out=$(run "$T/validator" "not json {" "$BRIEF")
[[ "$out" == DOWN*" RC=2" ]] && ok "N5 unparseable document: DOWN, exit 2" || bad "N5: $out"

echo "=== other readers of the validator status agree ==="
out=$(env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" "$BASH_BIN" -c '
    source "$1/core/nftban_output.sh" >/dev/null 2>&1
    nftban_render_operator_readiness "{\"status\":\"converging\",\"findings\":[]}" "" 0' _ "$LIB" 2>&1)
grep -qE 'Operational:[[:space:]]+YES$' <<<"$out" && ok "R1 readiness: converging -> Operational YES (was NO)" || bad "R1: $out"
# v1.242: the real banner with a recorded validator result (up to v1.241.1 a grep of its source).
BVD="$(mktemp -d)"
ban() { # <validator status>: the protection line of the banner
    printf '{"status":"%s"}\n' "$1" > "$BVD/last.json"
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_VALIDATE_DIR="$BVD" NFTBAN_TTY=true NFTBAN_COLOR=false TERM=dumb "$BASH_BIN" -c '
        source "$1/core/nftban_output.sh" >/dev/null 2>&1; nftban_banner' _ "$LIB" 2>/dev/null | grep 'Protection:' || true
}
out="$(ban converging)"
[[ "$out" == *"🟢 PROTECTED, converging"* ]] && ok "R2 banner: converging is green like idle" || bad "R2 banner: '$out'"
out="$(ban emergency)"
[[ "$out" == *"🟠 EMERGENCY rules only"* ]] && ok "R2b banner: emergency (validator exit 1) is orange like degraded" || bad "R2b banner: '$out'"
rm -rf "$BVD"
grep -q 'PROTECTED:converging) echo "  Protection:  PROTECTED (converging)"' "$DISP" \
    && ok "R3 dashboard: PROTECTED (converging), not the UNPROTECTED fall-through" || bad "R3 dashboard mapping"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
