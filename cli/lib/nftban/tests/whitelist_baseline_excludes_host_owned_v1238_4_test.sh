#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.238.4: the rebuild's whitelist baseline excludes host-owned addresses
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="whitelist_baseline_excludes_host_owned_v1238_4_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-29"
# meta:description="REG-REBUILD-WHITELIST-BASELINE-COUNTS-HOST-OWNED-v1238-3. MEASURED on the v1.238.3 RC (EL9 f2-t13-a9b; RHEL 9.9/10.3 qualification): an operator `nftban firewall rebuild` ends rc 1 'Final status: DEGRADED (whitelist did not converge)' because _nftban_wl_read_baseline (lib/whitelist_members.sh, used by cmd_firewall.sh:2580 and cmd_whitelist.sh:1002) still counts the host-owned lines that #1542 keeps out of whitelist_ipv4/6. Drives the REAL function on a fixture whitelist.d: ownership-only lines (00-system.conf interface/public comments, a bare line after 'Auto-added … by maintenance', 00-system-ip.conf) are NOT in the baseline; localhost, admin session, SSH client, whitelistme, an unknown-origin bare line and operator files ARE; EXPIRES_AT entries stay excluded as before. Non-vacuity: v1.238.3 lists the host-owned lines. Sandbox only; reserved documentation IPs; no traffic, no firewall change."
# meta:input="cli/lib/nftban/lib/whitelist_members.sh, cli/lib/nftban/lib/nft_ipc.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,sort"
# meta:inventory.files="cli/lib/nftban/lib/whitelist_members.sh,cli/lib/nftban/lib/nft_ipc.sh"
# meta:inventory.binaries="bash,mktemp,grep,sort"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="whitelist_baseline_excludes_host_owned_v1238_4_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
D="$W/whitelist.d"; mkdir -p "$D"
A=" (added: 2026-11-29 10:00:00 UTC)"
cat > "$D/00-system.conf" <<EOF
# NFTBan System Whitelist - Auto-Generated
127.0.0.1  # Localhost (critical)$A
192.0.2.10  # Server interface (auto-detected)$A
2001:db8::10  # Server interface (auto-detected)$A
192.0.2.11  # Server public IPv4 (auto-detected)$A
192.0.2.12  # Server IPv4 (auto-detected)
198.51.100.20  # Admin session (--protect-session)$A
198.51.100.21  # SSH client IP (auto-detected)
198.51.100.22  # Current user (whitelistme on 2026-11-29)$A
# Auto-added by maintenance: Sun Nov 29 10:00:00 UTC 2026
192.0.2.13
198.51.100.23
EOF
printf '192.0.2.40\n' > "$D/00-system-ip.conf"
printf '192.0.2.50  # Server interface (auto-detected)\n203.0.113.5  # ops\n198.51.100.30  # tmp EXPIRES_AT=2099-01-01T00:00:00Z\n' > "$D/99-manual.conf"

base(){ env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" W="$W" bash -c '
    source "$1/lib/whitelist_members.sh" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 0; }
    _NFTBAN_WHITELIST_CONF_DIR="$W/whitelist.d"
    _nftban_wl_read_baseline "$2" | sort -u | tr "\n" " "' _ "$LIB" "$1"; }
b4=" $(base 4) "; b6=" $(base 6) "
echo "baseline v4:$b4"; echo "baseline v6:$b6"

echo "=== host-owned lines are NOT in the baseline ==="
for ip in 192.0.2.10 192.0.2.11 192.0.2.12 192.0.2.13 192.0.2.40; do
    [[ "$b4" != *" $ip "* ]] && ok "$ip excluded" || no "$ip still in the baseline"; done
[[ "$b6" != *" 2001:db8::10 "* ]] && ok "2001:db8::10 excluded" || no "2001:db8::10 still in the baseline"

echo "=== trusted lines ARE in the baseline ==="
for ip in 127.0.0.1 198.51.100.20 198.51.100.21 198.51.100.22 198.51.100.23 192.0.2.50 203.0.113.5; do
    [[ "$b4" == *" $ip "* ]] && ok "$ip kept" || no "$ip missing from the baseline"; done

echo "=== EXPIRES_AT entries stay excluded (unchanged rule) ==="
[[ "$b4" != *" 198.51.100.30 "* ]] && ok "timed entry excluded" || no "timed entry in the baseline"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
