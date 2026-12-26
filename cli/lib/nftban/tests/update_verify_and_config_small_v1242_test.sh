#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: update_verify_and_config_small_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_verify_and_config_small_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-26"
# meta:description="Three small faults, on the real code. update verify joined several SSH ports in one pattern, so a missing port was not seen; it checks each port. The version lookup, SHA256SUMS and the connectivity check of the DEB had no time limit; with a server that accepts and stays silent each call has one. nftban config refused or left out keys with a digit; set, list and merge accept them."
# meta:input="repository files (read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,mktemp,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_methods.sh,cli/lib/nftban/core/nftban_config.sh,packaging/deb/preinst"
# meta:inventory.binaries="bash,grep,mktemp,sed"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_verify_and_config_small_v1242_test"
# meta:ta.owner="update"
# meta:ta.module="cli"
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
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1${2:+ :: $2}"; }
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT

echo "=== P. SSH ports in update verify ==="
# The real block, in a function; nft and the checks are recorders.
{ echo 'vf2() {'; sed -n '/# VF2: SSH port/,/# VF3: Health check/p' "$LIB/cli/cmd_update.sh"; echo '}'; } > "$T/vf2.sh"
ports() { # DETECTED KERNEL_SET
    D="$1" K="$2" bash -c '
        set -Eeuo pipefail
        _update_detect_ssh_port() { printf "%s\n" $D; }
        nft() { echo "elements = { $K }"; }
        _vf_check() { echo "$2 $1"; }
        source "$1"; vf2' _ "$T/vf2.sh" 2>&1
}
o="$(ports "22 2222" "2200, 443")"
[[ "$(grep -c '^FAIL' <<< "$o")" == 2 ]] && ok "22 and 2222 are both missing: both fail" || no "both missing" "$o"
o="$(ports "22 2222" "22, 443")"
[[ "$(grep -c '^FAIL SSH port 2222' <<< "$o")" == 1 && "$(grep -c '^FAIL' <<< "$o")" == 1 ]] && ok "only 2222 is missing: it is named" || no "one missing" "$o"
o="$(ports "22" "22, 443")"
[[ -n "$o" && "$o" != *FAIL* ]] && ok "control: one port that is open" || no "control" "$o"

echo "=== L. time limits ==="
n=0
while IFS= read -r line; do
    n=$((n + 1))
    [[ "$line" == *--connect-timeout* && "$line" == *--max-time* ]] && ok "limit: ${line:0:70}" || no "no full time limit" "$line"
done < <(grep -hE '(^|[^#]*[( ])curl -[a-zA-Z]' "$LIB/cli/cmd_update_methods.sh" "$ROOT/packaging/deb/preinst" | sed 's/^ *//' | grep -v '^#')
[[ $n -ge 4 ]] && ok "$n calls read" || no "only $n calls read"

echo "=== C. configuration keys with a digit ==="
printf '%s\n' 'BOTSCAN_404_BAN="true"' 'PLAIN_KEY="a"' '# X9="no"' > "$T/m.conf"
c() { NFTBAN_CONFIG_DIR="$T" NFTBAN_LOCAL_CONF="$T/local.conf" bash -c '
    source "$1/core/nftban_config.sh" 2>/dev/null
    _nftban_local_conf_own() { :; }; shift; "$@"' _ "$LIB" "$@" 2>&1; }
o="$(c nftban_config_parse_file "$T/m.conf")"
[[ "$o" == *'BOTSCAN_404_BAN="true"'* && "$o" == *PLAIN_KEY* && "$o" != *X9* ]] && ok "read from a module file" || no "module file" "$o"
o="$(NFTBAN_LIB_DIR="$LIB" c nftban_config_set botscan BOTSCAN_404_BAN=true)"; rc=$?
[[ $rc -eq 0 ]] && grep -q '^BOTSCAN_404_BAN=' "$T/local.conf" && ok "stored" || no "set" "rc=$rc $o"
o="$(NFTBAN_LIB_DIR="$LIB" c nftban_config_get_overrides botscan)"
[[ "$o" == *BOTSCAN_404_BAN* ]] && ok "read back" || no "read back" "$o"
o="$(NFTBAN_LIB_DIR="$LIB" c nftban_config_set botscan 4KEY=1)"; rc=$?
[[ $rc -ne 0 ]] && ok "control: a name that starts with a digit is refused" || no "4KEY accepted" "$o"

echo "RESULT: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
