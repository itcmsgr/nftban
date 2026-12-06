#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban enable|disable login` reaches the login module (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="system_enable_disable_login_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="BUG-CLI-ENABLE-DISABLE-LOGIN-IS-NOOP: cmd_system.sh called nftban_login_cmd_enable/disable only when already declared and never sourced cmd_login.sh, so `nftban enable login` / `disable login` printed a hint and returned 0 without doing anything. Asserts: the loader defines both login functions from the real cmd_login.sh; enable/disable login call them with 'service' and return their exit code (recording doubles defined after the load, so nothing is changed); a missing cmd_login.sh makes enable/disable login fail non-zero with an error instead of the old hint. No config, service or firewall change."
#
# meta:inventory.files="system_enable_disable_login_v1240_test.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="system_enable_disable_login_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="system"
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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/etc" "$tmp/bin"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/systemctl"; chmod 0755 "$tmp/bin/systemctl"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# run <lib_dir> <bash snippet>: a fresh shell with cmd_system.sh loaded from <lib_dir>.
run() {
    NFTBAN_LIB_DIR="$1" NFTBAN_CONFIG_DIR="$tmp/etc" NFTBAN_NO_BANNER=1 PATH="$tmp/bin:$PATH" \
        bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_system.sh" >/dev/null 2>&1; set +e +u; trap - ERR; eval "$1"' _ "$2" 2>&1 || true
}
# The login module re-enables strict mode when it is sourced (lib/strict.sh); the cases
# below relax it again before calling, as the router does (`|| return $?` context).
RELAX='set +e +u; trap - ERR'


out=$(run "$LIB" '
    declare -F nftban_login_cmd_enable >/dev/null && echo PRELOADED
    _nftban_system_load_login && declare -F nftban_login_cmd_enable >/dev/null && declare -F nftban_login_cmd_disable >/dev/null && echo LOADED')
grep -q "^LOADED$" <<< "$out" || fail "the login module is not loaded by cmd_system.sh: $out"
pass "cmd_system.sh loads the login module (nftban_login_cmd_enable/disable defined)"

for verb in enable disable; do
    rc=0
    out=$(run "$LIB" "
        _nftban_system_load_login >/dev/null 2>&1; ${RELAX}
        nftban_login_cmd_${verb}() { echo \"CALLED ${verb} \$*\"; return 7; }
        nftban_system_${verb} login; echo \"RC=\$?\"")
    grep -q "CALLED ${verb} service" <<< "$out" || fail "${verb} login did not reach the login module: $out"
    grep -q "RC=7" <<< "$out" || fail "${verb} login did not return the login module's exit code: $out"
    grep -q "Login module not loaded" <<< "$out" && fail "${verb} login printed the old no-op hint"
done
pass "enable/disable login call the login module with 'service' and return its exit code"

cp -a "$LIB" "$tmp/lib"; rm -f "$tmp/lib/cli/cmd_login.sh"
for verb in enable disable; do
    out=$(run "$tmp/lib" "${RELAX}; nftban_system_${verb} login; echo \"RC=\$?\"")
    grep -q "RC=0" <<< "$out" && fail "${verb} login without the login module returned 0: $out"
    grep -q "could not be loaded" <<< "$out" || fail "${verb} login without the module: no error: $out"
done
pass "without cmd_login.sh, enable/disable login fail non-zero with an error"
echo "ALL PASS"
