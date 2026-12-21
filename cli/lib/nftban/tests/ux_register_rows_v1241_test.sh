#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - small UX register rows (510, 1248, 1219, 1226)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ux_register_rows_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 small UX register rows. T: every timer `nftban timers` lists is a shipped unit in install/systemd (row 510: the retired nftban-suricata-update.timer always read NOT INSTALLED and was counted as missing). Each row is checked against the source tree; in-memory test, no traffic, no firewall change."
#
# meta:input="the repository source tree"
# meta:output="ok/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,grep,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_timers.sh"
# meta:inventory.binaries="bash,grep,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ux_register_rows_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_timers.sh" && -d "$REPO/install/systemd" ]] || { echo "NOT_EXECUTED: subject missing: $REPO" >&2; exit 2; }
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }

echo "=== T row 510: nftban timers lists shipped units only ==="
mapfile -t TL < <(sed -n '/^readonly NFTBAN_TIMERS=(/,/^)/p' "$LIB/cli/cmd_timers.sh" | grep -o '"nftban-[^"]*\.timer"' | tr -d '"')
(( ${#TL[@]} >= 10 )) && ok "T0 timer list read (${#TL[@]} entries)" || no "T0 timer list not found" "${#TL[@]}"
miss=""
for t in "${TL[@]}"; do [[ -f "$REPO/install/systemd/$t" ]] || miss+="$t "; done
[[ -z "$miss" ]] && ok "T1 every listed timer is shipped in install/systemd" || no "T1 listed but not shipped" "$miss"
printf '%s\n' "${TL[@]}" | grep -qx 'nftban-suricata-update.timer' && no "T2 the retired Suricata update timer is listed" || ok "T2 the retired Suricata update timer is not listed"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
