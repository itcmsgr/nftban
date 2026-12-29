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
# meta:description="v1.241: nftban health conflicts --fix on a host where NFTBan is installed but not active disabled fail2ban and said that NFTBan is now the primary firewall, and its restore commands failed because fail2ban was masked. v1.242 (owner 2026-12-29): fail2ban is not disabled any more. I: the real nftban health conflicts --fix beside fail2ban, NFTBan active or not, answer yes, no or --yes: no question, no command, no success claim, the guidance is printed. R: the RESTORE file of the real backup function enables fail2ban. Hermetic: temp dir, stubs, no unit or firewall is touched."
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
        source "$NFTBAN_LIB_DIR/cli/cmd_health_analysis.sh"
        systemctl() { case "$1" in is-active) [[ "${!#}" == fail2ban ]] && echo active ;; is-enabled) echo enabled ;; *) echo "systemctl $1" >> "$W/calls" ;; esac; }
        nft() { [[ "$LIVE" == 1 ]]; }
        iptables-save() { :; }; ip6tables-save() { :; }
        _nftban_conflict_paths() { :; }
        nftban_detect_distro() { echo rhel; }; nftban_detect_panel() { echo none; }
        nftban_detect_all_conflicts() { return 0; }
        nftban_nft_write() { echo "write" >> "$W/calls"; }
        nftban_fw_conflicts() { echo "fail2ban|running+boot|fail2ban"; }
        nftban_fw_conflict_guide() { echo "GUIDE $1"; }
        if [[ "$ANS" == backup ]]; then _nftban_conflicts_backup fail2ban
        elif [[ "$ANS" == --yes ]]; then nftban_health_cmd_conflicts --fix --yes
        else nftban_health_cmd_conflicts --fix <<<"$ANS"; fi' 2>&1); RC=$?
}
says() { [[ "$OUT" == *"$1"* ]]; }

echo "=== I. fail2ban is not changed ==="
for live in 0 1; do for a in yes no --yes; do
    run "$live" "$a"
    if [[ $RC -eq 1 && ! -s "$W/calls" && -z "$(ls -A "$W/data/backup")" ]] && says "GUIDE show" && says "Nothing was changed" && ! says "primary firewall" && ! says "will take over" && ! says "(yes/no)"; then
        ok "I1 NFTBan active=$live, answer '$a': named, nothing changed"; else no "I1 active=$live '$a'"; fi
done; done

echo "=== R. restore commands ==="
run 0 backup
OUT=$(cat "$W"/data/backup/conflicts_fix_*/RESTORE 2>&1); RC=0
if says 'systemctl enable --now fail2ban'; then ok "R1 fail2ban is enabled again"; else no "R1 restore"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
