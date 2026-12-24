#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 'health conflicts --fix' tells the truth when NFTBan is not active
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_fix_nftban_inactive_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241: nftban health conflicts --fix on a host where NFTBan is installed but not active disabled firewalld and said that NFTBan is now the primary firewall, and its restore commands failed because firewalld was masked. Runs the real nftban_remove_conflicts with stubs. I: not active: a warning before the question and at the end with the next step, never the primary-firewall line; the answer no changes nothing. A: active: the text as before, no warning. R: the RESTORE file unmasks firewalld before it enables it. Hermetic: temp dir, stubs, no unit or firewall is touched."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_fix_nftban_inactive_v1241_test"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; OUT=""; RC=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1 rc=$RC — $(tr '\n' '|' <<<"$OUT" | tail -c 700)"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
run() { # run <1|0 NFTBan active> <answer, or --yes>
    rm -rf "$W/data"; mkdir -p "$W/data/backup"; : > "$W/calls"
    OUT=$(env -i PATH=/usr/bin:/bin HOME="$W" W="$W" LIVE="$1" ANS="$2" NFTBAN_LIB_DIR="$LIB" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/st" bash -c '
        set -Eeuo pipefail; IFS=$'"'\\n\\t'"'
        source "$NFTBAN_LIB_DIR/core/nftban_firewall_conflicts.sh"
        systemctl() { case "$1" in is-active) [[ "${!#}" == firewalld ]] && echo active ;; is-enabled) echo enabled ;; esac; }
        nft() { [[ "$LIVE" == 1 ]]; }
        iptables-save() { :; }; ip6tables-save() { :; }
        _nftban_conflict_paths() { :; }
        nftban_detect_distro() { echo rhel; }
        nftban_get_panel_conflicts() { echo "firewalld"; }
        source "$NFTBAN_LIB_DIR/lib/service_control.sh"; nftban_master_switch_on() { :; }
        nftban_remove_firewalld() { echo "remove firewalld" >> "$W/calls"; }
        nftban_cleanup_ghost_tables() { :; }
        nftban_validate_hook_authority() { :; }
        if [[ "$ANS" == --yes ]]; then nftban_remove_conflicts --yes --panel none
        else nftban_remove_conflicts --panel none <<<"$ANS"; fi' 2>&1); RC=$?
}
says() { [[ "$OUT" == *"$1"* ]]; }

echo "=== I. NFTBan installed but not active ==="
for a in yes --yes; do
    run 0 "$a"
    if [[ $RC -eq 0 && -s "$W/calls" ]] && says "has NO active firewall" && says "does not protect this host" && says "nftban enable" && ! says "is now the primary firewall" && ! says "will take over"; then ok "I1 '$a': warned before and after, no success claim"; else no "I1 '$a'"; fi
done
run 0 no
if [[ $RC -eq 0 && ! -s "$W/calls" ]] && says "has NO active firewall" && says "Aborted"; then ok "I2 the warning comes before the question; no changes nothing"; else no "I2 answer no"; fi

mkdir -p "$W/st"; printf 'INSTALL_STATE=FAILED_AUTHORITY_ABORT\nAUTHORITY=ABORT\n' > "$W/st/install_state"
run 0 yes
if [[ $RC -eq 0 && -s "$W/calls" ]] && [[ "$(grep -c 'NFTBAN_TAKEOVER=1 /usr/lib/nftban/bin/nftban-installer --repair' <<<"$OUT")" == 2 ]] && ! says "nftban enable"; then ok "I3 the install was refused authority: the takeover command is named"; else no "I3 refused install"; fi
rm -f "$W/st/install_state"

echo "=== A. NFTBan active ==="
run 1 yes
if [[ $RC -eq 0 && -s "$W/calls" ]] && says "NFTBan is now the primary firewall" && ! says "WARNING"; then ok "A1 primary firewall, no warning"; else no "A1 active"; fi

echo "=== R. restore commands ==="
OUT=$(cat "$W"/data/backup/conflicts_fix_*/RESTORE 2>&1); RC=0
if says $'systemctl unmask firewalld\nsystemctl enable --now firewalld'; then ok "R1 firewalld is unmasked, then enabled"; else no "R1 restore"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
