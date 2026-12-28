#!/usr/bin/env bash
# =============================================================================
# NFTBan - `health conflicts --fix` sees every registry entry under strict IFS (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_fix_ifs_split_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="OPEN_IFS_WORD_SPLIT_ENFORCEMENT_HOTFIX. Sources the REAL core/nftban_firewall_conflicts.sh under the strict.sh IFS ($'\\n\\t', as nftban health does) and runs nftban_remove_conflicts --yes for a panel whose SPACE-separated registry value lists several firewalls. systemctl/command probes and the nftban_remove_* / ghost-cleanup functions are stubs that only RECORD; nothing touches a firewall. Before the fix the whole value was one word, no arm matched and the function printed 'No active conflicting firewalls found' (rc 1). After it, each active entry is detected; since v1.242 only fail2ban is switched off and the other firewalls are named. iptables, whose service is not active here, stays untouched (its arm is pinned by conflicts_fix_iptables_backup_v1240_test)."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh"
# meta:inventory.binaries="bash,mktemp,grep"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_fix_ifs_split_v1240_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-conflicts"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIBDIR="$REPO/cli/lib/nftban"
SRC="$LIBDIR/core/nftban_firewall_conflicts.sh"
[[ -f "$SRC" ]] || { echo "NOT_EXECUTED: missing $SRC" >&2; exit 1; }

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export W

# run <panel> <active list> : systemctl is-active says yes only for names in ACTIVE.
run(){
    : > "$W/calls"; mkdir -p "$W/data/backup"
    PANEL="$1" ACTIVE="$2" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$W/data" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'            # strict.sh, as in nftban health
        # shellcheck source=/dev/null
        source "$1"
        systemctl(){ [[ "${1:-}" == "is-active" ]] || return 0; local u="${!#}"; [[ " $ACTIVE " == *" $u "* ]]; }
        iptables-save(){ :; }       # v1.240: --fix backs up first (covered by the iptables/backup test)
        ip6tables-save(){ :; }
        _nftban_conflict_paths(){ :; }  # hermetic: never copy the host /etc
        ufw(){ return 1; }
        nftban_detect_distro(){ echo rhel; }
        nftban_remove_fail2ban(){ echo "remove fail2ban" >> "$W/calls"; }
        nftban_remove_ufw(){ echo "remove ufw" >> "$W/calls"; }
        nftban_remove_firewalld(){ echo "remove firewalld" >> "$W/calls"; }
        nftban_remove_iptables(){ echo "remove iptables" >> "$W/calls"; }
        nftban_remove_csf(){ echo "remove csf" >> "$W/calls"; }
        nftban_cleanup_ghost_tables(){ :; }
        nftban_validate_hook_authority(){ :; }
        nftban_remove_conflicts --yes --panel "$PANEL"' _ "$SRC" 2>&1
}

echo "=== plesk:rhel registry = 'fail2ban firewalld iptables', fail2ban + firewalld active ==="
rc=0; out=$(run plesk "fail2ban firewalld") || rc=$?
grep -qx 'remove fail2ban' "$W/calls" && ok "fail2ban detected and its remover called" || no "fail2ban not handled" "$out"
! grep -qx 'remove firewalld' "$W/calls" && [[ "$out" == *"Another firewall is active: firewalld"* ]] && ok "firewalld detected and named, not changed" || no "firewalld not handled" "$out"
[[ "$out" != *"No active conflicting firewalls found"* && $rc -eq 0 ]] && ok "rc 0, not 'No active conflicting firewalls'" || no "disarm-zero" "rc=$rc"
if grep -qx 'remove iptables' "$W/calls"; then
    no "iptables remover reached without an active iptables service" "$(cat "$W/calls")"
else
    ok "iptables untouched: its service is not active (rules alone never trigger)"
fi

echo "=== nothing active: still rc 1 'No active conflicting firewalls found' ==="
rc=0; out=$(run plesk "") || rc=$?
[[ ! -s "$W/calls" && $rc -eq 1 && "$out" == *"No active conflicting firewalls found"* ]] && ok "no active entry: no remover, rc 1" || no "empty case" "rc=$rc $(cat "$W/calls")"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
