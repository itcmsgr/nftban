#!/usr/bin/env bash
# =============================================================================
# NFTBan - update auto-apply never installs an older cached target (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_auto_apply_no_downgrade_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="OPEN_UPDATE_AUTO_APPLY_STALE_CACHE_DOWNGRADE_GUARD. Runs the REAL _cmd_update_auto_apply (extracted from cli/cmd_update.sh) against a fresh eligibility cache in a sandbox, with _cmd_update_main stubbed to record the call. A cached target older than the installed version (inside the 48h window) must not reach _cmd_update_main; a newer target must; equal stays 'up to date'; X.Y.Z is compared numerically (1.240.10 > 1.240.9); an unparsable installed version keeps the previous behaviour. FAILS before the fix (the older target was installed), PASSES after."
# meta:input="cli/lib/nftban/cli/cmd_update.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,mktemp,touch,stat,date,grep,sed,head"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.binaries="bash,awk,mktemp,touch,stat,date,grep,sed,head"
# meta:inventory.env_vars="NFTBAN_CACHE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_auto_apply_no_downgrade_v1240_test"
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
export W
FN=$(awk '/^_cmd_update_auto_apply\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC")
[[ -n "$FN" ]] || { echo "NOT_EXECUTED: _cmd_update_auto_apply not found" >&2; exit 1; }

# run <installed> <cached target> -> prints output; $W/main records a _cmd_update_main call
run(){
    mkdir -p "$W/cache"; rm -f "$W/main"
    printf '{"eligible":true,"latest":"%s","current":"%s","reason":"ok"}\n' "$2" "$1" > "$W/cache/update_available.json"
    touch "$W/cache/update_available.json"
    LIVE="$1" NFTBAN_CACHE_DIR="$W/cache" bash -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        _update_log(){ printf "[%s] %s\n" "$1" "${*:2}"; }
        _get_current_version(){ printf "%s\n" "$LIVE"; }
        nftban_is_enabled(){ return "${SWITCH_RC:-0}"; }
        _cmd_update_main(){ printf "%s %s\n" "$1" "$2" > "$W/main"; return 0; }
        eval "$1"
        _cmd_update_auto_apply' _ "$FN" 2>&1
}

echo "=== installed newer than the cached target: no install ==="
rc=0; out=$(run 1.240.0 1.239.2) || rc=$?
[[ ! -f "$W/main" ]] && ok "1.240.0 installed, cache 1.239.2: _cmd_update_main not called" || no "older target was installed" "$(cat "$W/main")"
[[ $rc -eq 0 ]] && ok "rc 0 (nothing to apply is not a failure)" || no "rc" "$rc"
[[ "$out" == *"not newer than installed v1.240.0"* ]] && ok "says why" || no "message" "$out"

echo "=== numeric, not lexical: 1.240.10 installed, cache 1.240.9 ==="
rc=0; out=$(run 1.240.10 1.240.9) || rc=$?
[[ ! -f "$W/main" ]] && ok "1.240.9 not installed over 1.240.10" || no "lexical compare" "$(cat "$W/main")"

echo "=== newer target: installed ==="
rc=0; out=$(run 1.239.2 1.240.0) || rc=$?
[[ -f "$W/main" && "$(cat "$W/main")" == "github 1.240.0" ]] && ok "1.239.2 -> 1.240.0 calls _cmd_update_main github 1.240.0" || no "newer target not applied" "$out"
rc=0; out=$(run 1.240.9 1.240.10) || rc=$?
[[ -f "$W/main" ]] && ok "1.240.9 -> 1.240.10 applied" || no "patch upgrade not applied" "$out"
rc=0; out=$(run 1.99.0 2.0.0) || rc=$?
[[ -f "$W/main" ]] && ok "1.99.0 -> 2.0.0 applied" || no "major upgrade not applied" "$out"

echo "=== equal: up to date ==="
rc=0; out=$(run 1.240.0 1.240.0) || rc=$?
[[ ! -f "$W/main" && "$out" == *"Already up to date"* && $rc -eq 0 ]] && ok "equal version: up to date, rc 0" || no "equal" "$out"

echo "=== installed version unparsable: unchanged behaviour (proceeds) ==="
rc=0; out=$(run unknown 1.240.0) || rc=$?
[[ -f "$W/main" ]] && ok "unknown installed version still proceeds as before" || no "unknown" "$out"

echo "=== v1.242: the main switch ==="
rc=0; out=$(SWITCH_RC=1 run 1.239.2 1.240.0) || rc=$?
[[ ! -f "$W/main" && $rc -eq 0 && "$out" == *"switched off"* ]] && ok "switched off: nothing installed, rc 0, says why" || no "switched off" "rc=$rc $out"
rc=0; out=$(SWITCH_RC=2 run 1.239.2 1.240.0) || rc=$?
[[ ! -f "$W/main" && $rc -eq 1 && "$out" == *"not readable or not valid"* ]] && ok "invalid switch: refused, rc 1" || no "invalid switch" "rc=$rc $out"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
