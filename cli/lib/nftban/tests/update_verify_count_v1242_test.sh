#!/usr/bin/env bash
# =============================================================================
# NFTBan - update verify prints one number of checks, the counted one (v1.242)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="update_verify_count_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="'nftban update verify' printed 'POST-UPDATE VERIFICATION (6 checks)' and then 'Result: 7/7 checks passed'. Runs the REAL _cmd_update_verify with stubbed nft, systemctl and nftban: every number of checks in the output equals the number of VF lines, for a passing and a failing run; the help names no number. No host change."
# meta:input="cli/lib/nftban/cli/cmd_update.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_verify_count_v1242_test"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIBDIR="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }
W="$(mktemp -d)"; trap 'rm -rf "${W:?}"' EXIT

run() { # <install_state>
    mkdir -p "$W/data/state"; printf 'INSTALL_STATE=%s\n' "$1" > "$W/data/state/install_state"
    env -i PATH="/usr/bin:/bin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$W/data" NFTBAN_CONFIG_DIR="$W/etc" bash -c '
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" >/dev/null 2>&1
        set +eu; trap - ERR
        nft() { echo "table ip nftban 22"; }; nftban() { return 0; }; systemctl() { return 0; }
        _update_detect_ssh_port() { echo 22; }; _get_current_version() { echo 1.2.3; }; _detect_install_type() { echo source; }
        declare -F _cmd_update_verify >/dev/null || { echo NOT_LOADED; exit 1; }
        _cmd_update_verify; echo "RC=$?"; echo ==HELP; _cmd_update_help' 2>&1
}
for st in COMMITTED FAILED_REBUILD; do
    out="$(run "$st")"; body="${out%%==HELP*}"; help="${out#*==HELP}"
    n=$(grep -cE '^ *\[(PASS|WARN|FAIL)\] VF[0-9]+:' <<<"$body")
    nums="$(grep -oE '[0-9]+ checks' <<<"$body" | grep -oE '[0-9]+' | sort -u | tr '\n' ' ')"
    if (( n >= 7 )) && [[ "$nums" == "$n " ]]; then ok "V-$st: $n checks listed, and every printed number is $n"
    else no "V-$st: numbers differ" "listed=$n printed=[$nums] $(grep -E 'checks|NOT_LOADED' <<<"$body" | tr '\n' '|')"; fi
    [[ "$body" == *"POST-UPDATE VERIFICATION"* ]] && ok "V-$st: the title is printed" || no "V-$st: title"
done
[[ "$body" == *"/$n checks passed"*"VERIFICATION FAILED"*"RC=1"* ]] && ok "V-FAILED_REBUILD: still fails" || no "V-FAILED_REBUILD verdict" "$body"
line="$(grep -E '^ +verify +' <<<"$help")"
[[ -n "$line" && ! "$line" =~ [0-9]+\ checks ]] && ok "H help names no number of checks" || no "H help" "$line"

echo "=== PASS=$PASS FAIL=$FAIL ==="
(( FAIL == 0 ))
