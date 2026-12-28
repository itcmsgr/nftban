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
# meta:description="v1.242 (owner 2026-12-28): NFTBan never changes another firewall. Runs the real nftban_remove_conflicts and the real conflict arms of cron/maintenance.sh with recording stubs: CSF and firewalld are named with and without a control panel, no command runs; DRIFT_POLICY=auto only logs them; no disable command for them is left in the health, maintenance and enable code. Hermetic."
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
echo "=== conflicts --fix: CSF is named, never changed ==="
for p in directadmin cpanel none; do
    out=$(run $p "csf firewalld")
    [[ ! -s "$W/calls" && "$out" == *"Another firewall is active: CSF, firewalld"* && "$out" == *"resolve the conflict manually"* && "$out" != *"takeover"* && "$out" == *"rc=1"* ]] \
        && ok "P1 panel '$p': CSF and firewalld named, no command" || bad "P1 '$p': $out / $(tr '\n' ' ' < "$W/calls")"
done

echo "=== maintenance DRIFT_POLICY=auto ==="
blk=$(awk '/case "\$conflict" in/{f=1} f{print} f&&/^ *esac$/{exit}' "$MAINT")
[[ -n "$blk" ]] || bad "M0 the conflict arms were not found in maintenance.sh"
for c in CSF LFD UFW firewalld iptables; do
    : > "$W/calls"
    # shellcheck disable=SC2034  # read by the evaluated block
    ( conflict="$c"; log(){ echo "log $*" >> "$W/calls"; }; systemctl(){ echo "systemctl $*" >> "$W/calls"; }; nftban_remove_fail2ban(){ echo "remove $c" >> "$W/calls"; }; eval "$blk" ) >/dev/null 2>&1
    [[ "$(cat "$W/calls")" == "log WARN Not changed: $c. Please resolve the conflict manually." ]] && ok "M1 $c: only logged" || bad "M1 $c: $(tr '\n' ' ' < "$W/calls")"
done
code=$(sed 's/^[[:space:]]*#.*//' "$SUBJECT" "$MAINT" "$LIB_DIR/cli/cmd_health_core.sh" "$LIB_DIR/lib/service_control.sh")
! grep -qE 'nftban_remove_(ufw|firewalld|iptables|csf)|(stop|disable|disable --now) (firewalld|ufw|csf|lfd)|csf -x' <<<"$(grep -vE 'echo |(FIXES|CONFLICTS)\+=' <<<"$code")" \
    && ok "S1 no command that switches another firewall off" || bad "S1 a disable command is left"

echo "=== conflicts_csf_panel_takeover_only: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
