#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 what an operator cannot read is not reported as missing
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="operator_unreadable_not_missing_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241 UX-13c: a member of the nftban group without root cannot read the kernel ruleset and may not enter the boot projection directory. T: fth_eval_health with an nft stub that refuses every call reports no missing port, floor or table; a recorded breach is still reported; with a readable kernel and no tables it is still CRITICAL. P: nftban_boot_projection_state answers unknown for a directory that this account may not enter, and missing for a readable directory without the file (P1 is skipped as root). Hermetic: temp dir, stubs, no root, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_firewall_transition_health.sh,cli/lib/nftban/lib/boot_projection.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,chmod"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,chmod"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="operator_unreadable_not_missing_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; export LIB
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'chmod 700 "$W/closed" 2>/dev/null; rm -rf -- "$W"' EXIT
mkdir -p "$W/state" "$W/open" "$W/closed"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=EXCLUSIVE\n' > "$W/install_state"
printf '#!/bin/bash\necho NFTBAN_SVC_TCP_IN=22,80,443\n' > "$W/core"
printf '#!/bin/bash\necho "Operation not permitted" >&2; exit 1\n' > "$W/nft_refused"
printf '#!/bin/bash\n[[ "$*" == "list tables" ]] && exit 0\nexit 1\n' > "$W/nft_empty"
chmod +x "$W/core" "$W"/nft_*
ev() { # $1 = nft stub
    FTH_NFT="$W/$1" FTH_CORE="$W/core" FTH_INSTALL_STATE="$W/install_state" FTH_STATE_FILE="$W/state/fth.json" \
    FTH_RECOVERY_MARKER="$W/none" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W" NFTBAN_STATE_DIR="$W/state" \
        bash -c 'nftban_detect_ssh_ports(){ echo 22; }; source "$LIB/core/nftban_firewall_transition_health.sh"; fth_eval_health' 2>/dev/null
}

echo "=== T. firewall transition check ==="
r=$(ev nft_refused)
[[ "$r" == "0|" ]] && ok "T1 kernel not readable: nothing is called missing" || no "T1 kernel not readable" "$r"
r=$(ev nft_empty)
[[ "$r" == "3|"*"nftban table absent"* ]] && ok "T2 kernel readable and no tables: still CRITICAL" || no "T2 readable kernel without tables" "$r"
printf '{"floor_breach_count": 1}\n' > "$W/state/fth.json"
r=$(ev nft_refused)
[[ "$r" == "3|floor_breach=1" ]] && ok "T3 kernel not readable: a recorded breach is still reported" || no "T3 recorded breach" "$r"

echo "=== P. boot projection ==="
ps_of() { bash -c 'source "$1/lib/boot_projection.sh"; nftban_boot_projection_state "$2"' _ "$LIB" "$1" 2>/dev/null; }
chmod 000 "$W/closed"
if [[ $EUID -eq 0 ]]; then echo "  - P1 skipped: root may enter every directory"; else
    r=$(ps_of "$W/closed/nftban-boot.nft"); [[ "$r" == unknown ]] && ok "P1 closed directory: unknown" || no "P1 closed directory" "$r"
fi
r=$(ps_of "$W/open/nftban-boot.nft"); [[ "$r" == missing ]] && ok "P2 readable directory without the file: missing" || no "P2 missing file" "$r"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
