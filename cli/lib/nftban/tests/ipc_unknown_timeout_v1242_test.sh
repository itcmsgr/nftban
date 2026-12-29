#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 a ban with an unknown time is an error
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="ipc_unknown_timeout_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-29"
# meta:description="v1.242. nft_ipc_ban, nft_ipc_add_element, nft_smart_ban and nft_emergency_ban (the REAL functions of lib/nft_ipc.sh): a time that is empty or no number of seconds is refused and nothing is sent; it was sent as 0 = permanent. A number is sent as it is; no time and 0 stay permanent. Hermetic: the request and the nft writer are stubs."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,jq"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ipc_unknown_timeout_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="ipc"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
command -v jq >/dev/null || { echo "FAIL: jq is needed"; exit 1; }
# shellcheck source=/dev/null
source "$R/cli/lib/nftban/lib/nft_ipc.sh"
set +e
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
nft_ipc_request() { printf '%s %s\n' "$1" "$2" >> "$W/sent"; echo '{"success":true}'; }
nft_ipc_success() { return 0; }
nft_ipc_is_daemon_running() { return "$DOWN"; }
nftban_nft_write() { printf 'nft %s\n' "$*" >> "$W/sent"; }
logger() { :; }
export NFTBAN_EMERGENCY_MODE=1
DOWN=0
fail=0
# check <expected: refused | text in what was sent> <command...>
check() {
    local want="$1" rc sent; shift
    : > "$W/sent"
    "$@" > "$W/out" 2>&1; rc=$?
    sent=$(cat "$W/sent")
    if [[ "$want" == refused ]]; then
        [[ $rc -ne 0 && -z "$sent" ]] && grep -q "not a number of seconds" "$W/out"
    else
        [[ $rc -eq 0 && "$sent" == *"$want"* ]]
    fi && { echo "ok   $* -> $want"; return; }
    echo "FAIL $* -> want $want; rc=$rc sent=$sent out=$(cat "$W/out")"; fail=1
}
for bad in "" abc 1h -5 1.5 "3600 "; do
    check refused nft_ipc_ban 11.50.0.1 "$bad" r s
    check refused nft_ipc_add_element "ip nftban" blacklist_manual_ipv4 11.50.0.1 "$bad"
    check refused nft_emergency_ban 11.50.0.1 "$bad"
    DOWN=1; check refused nft_smart_ban 11.50.0.1 "$bad"; DOWN=0
done
check '"timeout":3600' nft_ipc_ban 11.50.0.1 3600 r s
check '"timeout":3600' nft_ipc_ban 2a0b:50::1 3600 r s
check '"timeout":0' nft_ipc_ban 11.50.0.1
check '"timeout":0' nft_ipc_ban 11.50.0.1 0
check '"timeout":60' nft_ipc_add_element "ip nftban" blacklist_manual_ipv4 11.50.0.1 60
check '"timeout":0' nft_ipc_add_element "ip nftban" tcp_ports_in 22
check 'timeout 60s' nft_emergency_ban 11.50.0.1 60
check '{ 11.50.0.1 }' nft_emergency_ban 11.50.0.1
exit "$fail"
