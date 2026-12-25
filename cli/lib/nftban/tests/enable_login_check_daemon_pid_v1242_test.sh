#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: the login check of nftban enable reads the PID file of the daemon
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="enable_login_check_daemon_pid_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="SEC-ROOT-WRITES-PREDICTABLE-TMP-IN-NFTBAN-OWNED-RUN-DIR: login monitoring runs in nftband, which writes only nftband.pid in the writers directory. The last check of nftban enable must read that file. A loginmon.pid file, which no program writes, must not hide that nftband is stopped."
# meta:inventory.files="cli/lib/nftban/lib/service_control.sh,cmd/nftband/daemon_types.go"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_TEST_REPO_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="none"
# meta:inventory.privileges="none"
# meta:ta.id="enable_login_check_daemon_pid_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="service-control"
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
REPO="${NFTBAN_TEST_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/         | /'; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
mkdir -p "$T/run" "$T/writers"
SC="$REPO/cli/lib/nftban/lib/service_control.sh"
# The check itself, from the shipped file.
BLOCK=$(awk '/^    # Check 3: login monitoring active/{p=1} /^    # Check 4:/{p=0} p' "$SC")
[[ "$BLOCK" == *validation_failures* ]] && ok "check found" || no "check 3 not found in service_control.sh"
chk(){ # chk <state of nftband> -> R
    # shellcheck disable=SC2034  # read by the evaluated check
    local nftband_state="$1" NFTBAN_RUN_DIR="$T/run" NFTBAN_WRITERS_DIR="$T/writers"
    local -a validation_failures=()
    eval "$BLOCK"
    R="${validation_failures[*]-}"
}
chk failed;   [[ "$R" == *"loginmon: not running"* ]] && ok "nftband stopped: reported" || no "nftband stopped: not reported"
echo 1 > "$T/run/loginmon.pid"
chk failed;   [[ "$R" == *"loginmon: not running"* ]] && ok "nftband stopped, old loginmon.pid present: reported" || no "an old loginmon.pid hides the stopped daemon"
rm -f "$T/run/loginmon.pid"
chk active;   [[ -z "$R" ]] && ok "nftband active: nothing reported" || no "nftband active" "$R"
echo 1 > "$T/writers/nftband.pid"
chk active;   [[ -z "$R" ]] && ok "nftband active with its PID file: nothing reported" || no "nftband active with PID file" "$R"
# The path in the script is the path that the daemon writes.
w=$(sed -n 's/^const daemonPidFile = "\(.*\)"$/\1/p' "$REPO/cmd/nftband/daemon_types.go")
[[ -n "$w" && "$BLOCK" == *"\${NFTBAN_WRITERS_DIR:-${w%/*}}/${w##*/}"* ]] && ok "same file as nftband writes ($w)" || no "the script does not read $w"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
