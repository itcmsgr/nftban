#!/usr/bin/env bash
# =============================================================================
# NFTBan - a role refusal is reported as a refusal; UNKNOWN is never ABSENT (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="ipc_role_refusal_wording_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 row 1006. (G) nftban_ipc_check_or_emergency: when the daemon socket answers ping with a role refusal ('is not permitted for role'), the gate returns 2 and says 'refused by the nftband daemon (role)', never 'daemon is not running', and the flush caller adds no 'not running' line; a daemon that does not answer still reports 'not running'. (W) nftban_whitelist_remove_ip run by a NON-ROOT identity says 'not permitted for the nftban operator role as of v1.241' with no root/sudo hint (rc 1) and never 'not in the whitelist' (a failed read is UNKNOWN, not ABSENT). The REAL functions are extracted from nft_ipc.sh, cmd_flush.sh and cmd_whitelist.sh; the IPC request, nft and validators are stubs. Sandbox socket only; no daemon or kernel is touched."
# meta:ta.id="ipc_role_refusal_wording_v1241_test"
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
# meta:inventory.files="cli/lib/nftban/lib/nft_ipc.sh,cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/cli/cmd_whitelist.sh"
# meta:inventory.binaries="bash,python3,awk,runuser,setpriv"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (drops to nobody for the non-root arm when started as root)"
# =============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB="$LIBROOT/lib/nft_ipc.sh"; FLUSH="$LIBROOT/cli/cmd_flush.sh"; WL="$LIBROOT/cli/cmd_whitelist.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; bad(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
for f in "$LIB" "$FLUSH" "$WL"; do [[ -r "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }; done
command -v python3 >/dev/null 2>&1 || { echo "::error::NOT_EXECUTED: python3 missing (precondition, not a verdict)"; exit 2; }

W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT; chmod 0755 "$W"
extract(){ awk -v n="$1" '$0 ~ "^"n"\\(\\) *\\{" {c=1} c{print} c&&/^}/{exit}' "$2"; }
gate_fn=$(extract nftban_ipc_check_or_emergency "$LIB")
flush_fn=$(extract _flush_check_daemon "$FLUSH")
wl_fn=$(extract nftban_whitelist_remove_ip "$WL")
[[ -n "$gate_fn" && -n "$flush_fn" && -n "$wl_fn" ]] || { echo "FATAL: a subject function was not found"; exit 1; }
# Sandbox the gate's root-only paths (a stray host marker must not decide the verdict).
gate_fn="${gate_fn//\/run\/nftban-writers/$W/writers}"; gate_fn="${gate_fn//\/run\/nftban\/.emergency_unlock/$W/legacy}"

SOCK="$W/nftband.sock"
python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$SOCK"
[[ -S "$SOCK" ]] || { echo "::error::NOT_EXECUTED: could not create a sandbox socket"; exit 2; }

# gate <ping-response> -> prints "rc|caller_rc" then the stderr text
gate(){
    PING="$1" SOCK="$SOCK" bash -c '
        nft_ipc_is_daemon_running() { [[ "$PING" == *"\"success\":true"* ]]; }
        nft_ipc_request() { printf "%s\n" "$PING"; [[ "$PING" == *"\"success\":true"* ]]; }
        logger() { :; }
        NFTBAN_DAEMON_SOCKET="$SOCK"
        eval "$1"; eval "$2"
        rc=0; err=$(nftban_ipc_check_or_emergency 2>&1 >/dev/null) || rc=$?
        crc=0; cerr=$(_flush_check_daemon 2>&1 >/dev/null) || crc=$?
        printf "%s|%s\n%s\n--caller--\n%s\n" "$rc" "$crc" "$err" "$cerr"' _ "$gate_fn" "$flush_fn"
}

echo "=== (G) role refusal at the IPC gate ==="
out=$(gate '{"success":false,"error":"refused: method ping is not permitted for role suricata"}')
[[ "${out%%$'\n'*}" == '2|1' ]] && ok "role refusal: gate rc 2, flush caller rc 1" || bad "role refusal rc: ${out%%$'\n'*}"
[[ "$out" == *"refused by the nftband daemon (role): refused: method ping is not permitted for role suricata"* ]] \
    && ok "role refusal is named as a refusal with the daemon's reason" || bad "refusal wording missing: $out"
[[ "$out" != *"not running"* ]] && ok "role refusal never says 'not running'" || bad "role refusal says 'not running'"
[[ "$out" != *"emergency"* ]] && ok "role refusal does not offer the emergency path" || bad "role refusal offers the emergency path"

out=$(gate '{"success":false,"error":"daemon socket not found"}')
[[ "${out%%$'\n'*}" == '2|1' ]] && [[ "$out" == *"not running"* ]] \
    && ok "a daemon that does not answer is still reported as not running" || bad "no-answer case: $out"

out=$(gate '{"success":true,"data":"pong"}')
[[ "${out%%$'\n'*}" == '0|0' ]] && ok "daemon answers: gate rc 0" || bad "running case: ${out%%$'\n'*}"

echo "=== (W) whitelist remove by a non-root identity ==="
run_as_nonroot() {
    if (( EUID != 0 )); then "$@"; return; fi
    if command -v runuser >/dev/null 2>&1; then runuser -u nobody -- "$@"; return; fi
    if command -v setpriv >/dev/null 2>&1; then setpriv --reuid=65534 --regid=65534 --clear-groups -- "$@"; return; fi
    echo "::error::NOT_EXECUTED: root without runuser/setpriv (precondition, not a verdict)"; exit 2
}
printf '%s\n' "$wl_fn" > "$W/wl_fn.sh"; chmod 0644 "$W/wl_fn.sh"
rc=0; out=$(run_as_nonroot bash -c '
    nftban_validate_ip() { return 0; }; nftban_validate_cidr() { return 0; }
    nft() { return 1; }                       # an unreadable set looks like "absent" to nft get
    nftban_ipc_check_or_emergency() { echo "UNEXPECTED: reached the IPC gate"; return 2; }
    source "$1"; nftban_whitelist_remove_ip 192.0.2.10' _ "$W/wl_fn.sh" 2>&1) || rc=$?
[[ "$rc" == "1" && "$out" == *"not permitted for the nftban operator role as of v1.241"* && "$out" != *"needs root"* && "$out" != *sudo* ]] \
    && ok "non-root remove: 'not permitted for the nftban operator role as of v1.241' (no root/sudo hint), rc 1" \
    || bad "non-root remove: rc=$rc out=$out"
[[ "$out" != *"not in the"* ]] && ok "non-root remove never claims the entry is absent" || bad "non-root remove claims absence: $out"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
