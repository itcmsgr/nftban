#!/usr/bin/env bash
# =============================================================================
# NFTBan - a non-root `whitelist add` reports what the daemon confirms (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="whitelist_add_nonroot_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 row 1006. nftban_whitelist_add_ip run by a NON-ROOT operator (nft needs root) reads the ban state and the whitelist confirmation through the daemon's read-only check method. Banned + confirmed -> the exact ban is removed; check query failed -> 'whether ... is banned could not be checked' (UNKNOWN is not 'not banned'); whitelist set unreadable or an older daemon -> 'could not be confirmed' with the reason and a ban is KEPT; confirmed and not banned -> no note. The REAL functions are extracted from cmd_whitelist.sh and nft_ipc.sh; the IPC request, nft, validators and nftban-core are stubs. Reserved documentation IP; no daemon or kernel is touched."
# meta:ta.id="whitelist_add_nonroot_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="120"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/lib/nft_ipc.sh,cli/lib/nftban/cli/cmd_whitelist.sh"
# meta:inventory.binaries="bash,jq,awk,runuser,setpriv"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (drops to nobody when started as root)"
# =============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB="$LIBROOT/lib/nft_ipc.sh"; WL="$LIBROOT/cli/cmd_whitelist.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; bad(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
for f in "$LIB" "$WL"; do [[ -r "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }; done
command -v jq >/dev/null 2>&1 || { echo "::error::NOT_EXECUTED: jq missing (precondition, not a verdict)"; exit 2; }

W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT; chmod 0755 "$W"
extract(){ awk -v n="$1" '$0 ~ "^"n"\\(\\) *\\{" {c=1} c{print} c&&/^}/{exit}' "$2"; }
{
    extract _nftban_wl_reject_overbroad "$WL"
    extract nftban_whitelist_add_ip "$WL"
    extract nft_ipc_check "$LIB"
    extract nft_ipc_success "$LIB"
    extract nft_ipc_error "$LIB"
    extract nft_ipc_whitelist_state "$LIB"
} > "$W/subject.sh"
grep -q '^nftban_whitelist_add_ip()' "$W/subject.sh" && grep -q '^nft_ipc_check()' "$W/subject.sh" \
    || { echo "FATAL: a subject function was not found"; exit 1; }
# nft_ipc_whitelist_state is new in v1.241; on the base it is absent (the arms then show the defect).
mkdir -p "$W/lib/bin"
printf '#!/bin/bash\necho "$*" >> "%s/core.calls"\nexit 0\n' "$W" > "$W/lib/bin/nftban-core"
chmod 0755 "$W/lib/bin/nftban-core" "$W/lib/bin"; chmod 0644 "$W/subject.sh"; touch "$W/core.calls"; chmod 0666 "$W/core.calls"

run_as_nonroot() {
    if (( EUID != 0 )); then "$@"; return; fi
    if command -v runuser >/dev/null 2>&1; then runuser -u nobody -- "$@"; return; fi
    if command -v setpriv >/dev/null 2>&1; then setpriv --reuid=65534 --regid=65534 --clear-groups -- "$@"; return; fi
    echo "::error::NOT_EXECUTED: root without runuser/setpriv (precondition, not a verdict)"; exit 2
}

# arm <check-reply> <whitelist-reply> -> prints "rc=<n>" then the output; core.calls records unban
arm() {
    : > "$W/core.calls"
    local rc=0 out
    out=$(run_as_nonroot env CK="$1" WLR="$2" NFTBAN_LIB_DIR="$W/lib" bash -c '
        nftban_validate_ip() { return 0; }; nftban_validate_cidr() { return 0; }
        nft() { return 1; }                                   # nft needs root: always fails here
        nftban_ipc_check_or_emergency() { return 0; }
        nft_ipc_add_element() { return 0; }
        nft_ipc_request() { if [[ "$2" == *"\"whitelist\":true"* ]]; then printf "%s\n" "$WLR"; else printf "%s\n" "$CK"; fi; }
        source "$1"; nftban_whitelist_add_ip 192.0.2.10' _ "$W/subject.sh" 2>&1) || rc=$?
    printf 'rc=%s\n%s\n--calls--\n%s\n' "$rc" "$out" "$(cat "$W/core.calls")"
}
calls(){ printf '%s\n' "${1#*--calls--}"; }   # what nftban-core was asked to do (not the printed text)
BANNED='{"success":true,"data":{"ip":"192.0.2.10","banned":true,"set":"blacklist_manual_ipv4"}}'
CLEAN='{"success":true,"data":{"ip":"192.0.2.10","banned":false,"set":""}}'
FAILED='{"success":false,"error":"no answer from daemon"}'
WL_YES='{"success":true,"data":{"ip":"192.0.2.10","banned":false,"set":"","whitelisted":true,"whitelist_set":"whitelist_ipv4"}}'
WL_ERR='{"success":true,"data":{"ip":"192.0.2.10","banned":false,"set":"","whitelist_error":"whitelist_ipv4 could not be read: netlink receive: operation not permitted"}}'
WL_OLD='{"success":true,"data":{"ip":"192.0.2.10","banned":false,"set":""}}'

echo "=== banned + confirmed: the exact ban is removed ==="
o=$(arm "$BANNED" "$WL_YES")
[[ "$o" == rc=0* && "$o" == *"Removed the NFTBan ban on 192.0.2.10"* && "$(calls "$o")" == *"unban 192.0.2.10"* ]] \
    && ok "non-root: ban seen through nftband check and removed after the confirmed add" || bad "banned+confirmed: $o"
[[ "$o" != *"NOTE:"* ]] && ok "confirmed add prints no note" || bad "unexpected note: $o"

echo "=== not banned + confirmed ==="
o=$(arm "$CLEAN" "$WL_YES")
[[ "$o" == rc=0* && "$o" != *"NOTE:"* && "$(calls "$o")" != *"unban"* ]] && ok "clean add: no note, no unban" || bad "clean add: $o"

echo "=== check query failed: UNKNOWN is not 'not banned' ==="
o=$(arm "$FAILED" "$WL_YES")
[[ "$o" == *"whether 192.0.2.10 is banned could not be checked"* && "$(calls "$o")" != *"unban"* ]] \
    && ok "failed ban query is reported as unknown; nothing removed" || bad "ban unknown: $o"

echo "=== whitelist set unreadable: not confirmed, ban KEPT ==="
o=$(arm "$BANNED" "$WL_ERR")
[[ "$o" == *"could not be confirmed in whitelist_ipv4"* && "$o" == *"operation not permitted"* ]] \
    && ok "unconfirmed add names the daemon's reason" || bad "unconfirmed reason: $o"
[[ "$o" == *"Ban KEPT"* && "$(calls "$o")" != *"unban"* ]] && ok "unconfirmed add keeps the ban" || bad "ban not kept: $o"

echo "=== older daemon without whitelist fields ==="
o=$(arm "$CLEAN" "$WL_OLD")
[[ "$o" == *"could not be confirmed"* && "$o" == *"older than v1.241"* ]] \
    && ok "older daemon: not confirmed, says why" || bad "older daemon: $o"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
