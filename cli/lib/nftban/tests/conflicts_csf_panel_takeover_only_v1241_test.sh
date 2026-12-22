#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1248: on a panel host CSF goes only through the takeover
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts-csf-panel-takeover-only-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="conflicts_csf_panel_takeover_only_v1241_test"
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
# meta:description="Owner 2026-12-20 (row 1248, all conflict entry points): on a control-panel host CSF/LFD must go only through the reversible, panel-aware 'nftban firewall takeover' (installer switchop: DirectAdmin 'build set csf no', csf -> csf.disabled, restore record). Up to v1.240 'health conflicts --fix' (nftban_remove_conflicts) and the maintenance DRIFT_POLICY=auto path called nftban_remove_csf (csf -x, systemctl stop/disable) on any host. Sources the REAL conflicts lib with the vendor tools stubbed: panel host = CSF not removed, takeover --panel-auto-takeover printed, other conflicts still handled; host without a panel = unchanged (CSF removed after backup). The maintenance arm is checked on the real file: CSF removal only when nftban_detect_panel says none. NFTBAN_TEST_SUBJECT / NFTBAN_TEST_MAINT can point at other copies (BEFORE run). Hermetic."
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/cron/maintenance.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_firewall_conflicts.sh}"
MAINT="${NFTBAN_TEST_MAINT:-$LIB_DIR/cron/maintenance.sh}"
export W
mkdir -p "$W/bin"; printf '#!/bin/sh\necho "csf $*" >> "$W/calls"\n' > "$W/bin/csf"; chmod +x "$W/bin/csf"
# run <panel> <panel conflicts> : nftban_remove_conflicts --yes --panel <panel>
run() {
    : > "$W/calls"; rm -rf "$W/data"; mkdir -p "$W/data"
    PANEL_CONFLICTS="$2" NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_DATA_DIR="$W/data" PATH="$W/bin:$PATH" bash -c '
        source "$1" >/dev/null 2>&1
        set +e
        systemctl(){ case "$1" in is-active) [[ "${!#}" == firewalld ]]; return ;; esac; echo "systemctl $*" >> "$W/calls"; }
        nftban_get_panel_conflicts(){ echo "$PANEL_CONFLICTS"; }
        _nftban_conflicts_backup(){ echo "backup $*" >> "$W/calls"; }
        nftban_remove_csf(){ echo "remove csf" >> "$W/calls"; }
        nftban_remove_firewalld(){ echo "remove firewalld" >> "$W/calls"; }
        nftban_cleanup_ghost_tables(){ :; }
        nftban_validate_hook_authority(){ :; }
        nftban_remove_conflicts --yes --panel "$2"; echo "rc=$?"' _ "$SUBJECT" "$1" 2>&1
}
echo "=== conflicts --fix: CSF on a panel host goes through the takeover ==="
out=$(run directadmin "csf firewalld")
! grep -qE '^(remove csf|csf )' "$W/calls" && ok "P1 DirectAdmin: CSF not removed by conflicts --fix" || bad "P1 calls: $(tr '\n' ' ' < "$W/calls")"
[[ "$out" == *"nftban firewall takeover --panel-auto-takeover"* && "$out" == *"undo by hand, see the RESTORE file"* && "$out" != *"firewall restore csf"* ]] \
    && ok "P2 DirectAdmin: takeover --panel-auto-takeover and undo printed" || bad "P2: $out"
grep -q '^remove firewalld' "$W/calls" && ! grep -q 'backup .*csf' "$W/calls" \
    && ok "P3 other conflicts still handled (firewalld), CSF not in the backup/remove list" || bad "P3 calls: $(tr '\n' ' ' < "$W/calls")"
out=$(run cpanel "csf")
! grep -q '^remove csf' "$W/calls" && [[ "$out" == *"No other active conflicting firewalls found."* && "$out" == *"takeover --panel-auto-takeover"* ]] \
    && ok "P4 cPanel, CSF only: nothing removed, takeover printed" || bad "P4: $out"
out=$(run none "csf")
grep -q '^remove csf' "$W/calls" && grep -q '^backup csf' "$W/calls" && [[ "$out" != *"takeover"* ]] \
    && ok "N1 no panel: CSF removed after backup as before (unchanged)" || bad "N1: $out / $(tr '\n' ' ' < "$W/calls")"

echo "=== maintenance DRIFT_POLICY=auto: CSF arm ==="
blk=$(awk '/^ *\*CSF\*\|\*LFD\*\)$/{f=1} f{print} f&&/^ *;;$/{exit}' "$MAINT")
[[ -n "$blk" ]] || { bad "M0 CSF arm not found in maintenance.sh"; blk=""; }
mrun() {  # $1 = panel answer ("" = detector absent)
    : > "$W/calls"
    ( log(){ echo "log $*" >> "$W/calls"; }
      nftban_remove_csf(){ echo "remove csf" >> "$W/calls"; }
      [[ -n "$1" ]] && eval "nftban_detect_panel(){ echo $1; }"
      eval "arm(){ case CSF in $blk esac; }"; arm ) >/dev/null 2>&1
}
mrun directadmin; ! grep -q '^remove csf' "$W/calls" && grep -q 'firewall takeover --panel-auto-takeover' "$W/calls" \
    && ok "M1 panel host: maintenance does not remove CSF, logs the takeover command" || bad "M1 calls: $(tr '\n' ' ' < "$W/calls")"
mrun ""; ! grep -q '^remove csf' "$W/calls" && ok "M2 panel unknown (detector absent): CSF not removed" || bad "M2 calls: $(tr '\n' ' ' < "$W/calls")"
mrun none; grep -q '^remove csf' "$W/calls" && ok "M3 no panel: DRIFT_POLICY=auto still removes CSF (unchanged)" || bad "M3 calls: $(tr '\n' ' ' < "$W/calls")"

echo "=== conflicts_csf_panel_takeover_only: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
