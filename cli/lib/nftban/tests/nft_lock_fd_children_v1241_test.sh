#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 FD-LEAK-NFT-OPS-LOCK: non-nft children do not inherit the nft lock descriptors
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_lock_fd_children_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 FD-LEAK-NFT-OPS-LOCK. The nft locks are held through shell descriptors without close-on-exec (on purpose for nft children). Children that change SELinux domain inherited them: restorecon (setfiles_t) from the emergency-ruleset install, ip (ifconfig_t) from host-address discovery and public-IP detection; Enforcing EL10 logged denied { append } on nft_operations.lock (ausearch --input-logs). With a lock descriptor held (fd 8 and an auto-allocated fd, opened for append on a temp file), stub ip/restorecon/nft on PATH record their /proc/self/fd targets. A: nftban_exec_stdio_only child sees no lock; H: the REAL _nftban_hostaddr_scan ip children see none; P: the REAL nftban_get_public_ip ipv4 and ipv6; E: the REAL _nftban_boot_emergency_install restorecon; N (negative, by design): a plain nft child still holds the lock. The caller still holds the lock after each call. Temp files only; no firewall, no SELinux change."
# meta:input="cli/lib/nftban/lib/nft_writers.sh,cli/lib/nftban/core/nftban_hostaddr.sh,cli/lib/nftban/core/nftban_system_ip.sh,cli/lib/nftban/lib/boot_projection.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,readlink,flock"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,readlink,flock"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="nft_lock_fd_children_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="firewall"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"; LOCK="$W/nft_operations.lock"; : > "$LOCK"
for c in ip restorecon nft; do
    cat > "$W/bin/$c" <<STUB
#!/bin/bash
for f in /proc/\$\$/fd/*; do readlink "\$f"; done | grep -c -- "$LOCK" >> "$W/$c.leak"
[ "\$1" = "-4" ] && echo "    inet 192.0.2.10/24 scope global eth0"
[ "\$1" = "-6" ] && echo "    inet6 2001:db8::10/64 scope global"
exit 0
STUB
    chmod +x "$W/bin/$c"
done
run() { # run <code>: libs sourced, lock held on fd 8 and an auto fd, CLI IFS; prints "held=<n>" after
    env PATH="$W/bin:$PATH" LIB="$LIBDIR" LOCK="$LOCK" bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$LIB/lib/nft_writers.sh" && source "$LIB/core/nftban_hostaddr.sh" && source "$LIB/core/nftban_system_ip.sh" && source "$LIB/lib/boot_projection.sh" || { echo SOURCE-FAILED; exit 0; }
        set +Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        exec 8>>"$LOCK"; exec {afd}>>"$LOCK"; flock -n 8 || echo LOCK-FAILED
        '"$1"'
        echo "held=$(for f in /proc/$$/fd/*; do readlink "$f"; done | grep -c -- "$LOCK")"' 2>&1
}
leak() { cat "$W/$1.leak" 2>/dev/null | tr '\n' ' '; rm -f "$W/$1.leak"; }

echo "=== A. nftban_exec_stdio_only ==="
r=$(run 'nftban_exec_stdio_only ip -o link show up >/dev/null')
l=$(leak ip); [[ "$l" == "0 " && "$r" == *"held=2"* ]] && ok "child sees no lock; caller still holds both" || no "stdio_only" "[leak=$l] [$r]"
echo "=== H. _nftban_hostaddr_scan ==="
r=$(run '_nftban_hostaddr_scan >/dev/null 2>&1')
l=$(leak ip); [[ -n "$l" && "$l" != *[1-9]* && "$r" == *"held=2"* ]] && ok "ip children see no lock ($l)" || no "hostaddr ip children" "[leak=$l] [$r]"
echo "=== P. nftban_get_public_ip ==="
r=$(run 'nftban_get_public_ip ipv4; nftban_get_public_ip ipv6')
l=$(leak ip); [[ "$l" == "0 0 " && "$r" == *"192.0.2.10"* && "$r" == *"2001:db8::10"* ]] && ok "ip -4/-6 see no lock, addresses parsed" || no "public ip" "[leak=$l] [$(tr '\n' '|' <<<"$r")]"
echo "=== E. _nftban_boot_emergency_install ==="
r=$(run 't=$(mktemp '"$W"'/e.XXXX); _nftban_boot_emergency_install "$t" '"$W"'/emergency.nft')
l=$(leak restorecon); [[ "$l" == "0 " && -f "$W/emergency.nft" ]] && ok "restorecon sees no lock; file published" || no "emergency restorecon" "[leak=$l] [$r]"
echo "=== N. (negative, by design) a plain nft child keeps the lock ==="
r=$(run 'nft list tables >/dev/null')
l=$(leak nft); [[ "$l" == "2 " ]] && ok "nft child inherits both lock descriptors (deliberate)" || no "nft inheritance" "[leak=$l]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
