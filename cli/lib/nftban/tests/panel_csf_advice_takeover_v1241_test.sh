#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1248: panel CSF advice names the takeover, not csf -x
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="panel-csf-advice-takeover-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="panel_csf_advice_takeover_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="v1.242 (owner 2026-12-28): the CSF advice of the panel pages (cPanel, DirectAdmin, Plesk) says that NFTBan never changes another firewall and names the manual way; it names no takeover and no bare csf -x. Static, reads the panel libraries only."
# meta:inventory.files="cli/lib/nftban/lib/nftban_panel_cpanel.sh,cli/lib/nftban/lib/nftban_panel_directadmin.sh,cli/lib/nftban/lib/nftban_panel_plesk.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
PD="${NFTBAN_TEST_PANEL_DIR:-$LIB_DIR/lib}"
echo "=== panel CSF advice ==="
for p in cpanel directadmin plesk; do
    f="$PD/nftban_panel_$p.sh"
    adv=$(grep -nE 'csf -x|disable csf lfd' "$f" | grep -vE '^[0-9]+:[[:space:]]*#') || true
    [[ -z "$adv" ]] && grep -q 'NFTBan never changes another firewall. Please resolve the conflict manually.' "$f" && ! grep -q 'firewall takeover' "$f" \
        && ok "P-$p advice names the manual way; no takeover, no csf -x" || bad "P-$p: ${adv:-the manual way is not named}"
done
echo "=== panel_csf_advice_takeover: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
