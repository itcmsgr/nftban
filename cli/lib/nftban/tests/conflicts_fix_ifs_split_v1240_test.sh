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
# meta:description="OPEN_IFS_WORD_SPLIT_ENFORCEMENT_HOTFIX. Sources the REAL core/nftban_firewall_conflicts.sh and cli/cmd_health_analysis.sh under the strict.sh IFS ($'\\n\\t', as nftban health does). P: the SPACE-separated registry value of a panel is printed with every name. S (v1.242): several conflicts of the library are split into name, running and starts at boot, each on its own line; --fix finds both and changes none; without a conflict the verdict is clean and rc 0. systemctl and the write function are stubs that only RECORD; nothing touches a firewall."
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

# run <args>...: nftban health conflicts <args>; FW holds the lines of nftban_fw_conflicts.
run(){
    : > "$W/calls"
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$W/data" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'            # strict.sh, as in nftban health
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/core/nftban_firewall_conflicts.sh"
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/cli/cmd_health_analysis.sh"
        systemctl(){ local IFS=" "; case "${1:-}" in is-*) return 1 ;; esac; echo "systemctl $*" >> "$W/calls"; }
        nft(){ :; }
        nftban_nft_write(){ local IFS=" "; echo "WRITE $*" >> "$W/calls"; }
        nftban_detect_distro(){ echo rhel; }
        nftban_detect_panel(){ echo plesk; }
        nftban_detect_all_conflicts(){ return 0; }
        nftban_fw_conflicts(){ [[ -z "${FW:-}" ]] || printf "%s\n" "$FW"; }
        nftban_fw_conflict_guide(){ echo "GUIDE $1"; }
        nftban_health_cmd_conflicts "$@"' _ "$@" 2>&1
}

echo "=== P: plesk:rhel registry = 'fail2ban firewalld iptables' ==="
v=$(NFTBAN_LIB_DIR="$LIBDIR" bash -c 'source "$1" >/dev/null 2>&1; IFS=$'"'"'\n\t'"'"'; nftban_get_panel_conflicts plesk rhel' _ "$SRC") || true
[[ "$v" == *fail2ban*" "*firewalld* ]] && ok "the registry value is separated by spaces" || no "registry" "$v"

echo "=== S: two conflicts under strict IFS ==="
two=$'fail2ban|running|fail2ban\nfirewalld|boot|firewalld'
rc=0; out=$(FW="$two" run) || rc=$?
for want in "fail2ban +yes +no " "firewalld +no +yes "; do
    grep -qE "│  $want" <<<"$out" && ok "line: $want" || no "line: $want" "$out"
done
[[ $rc -eq 1 && "$out" == *"Found: fail2ban, firewalld "* ]] && ok "rc 1, both in the verdict" || no "verdict" "rc=$rc $out"
rc=0; out=$(FW="$two" run --fix --yes) || rc=$?
[[ $rc -eq 1 && ! -s "$W/calls" && "$out" == *"STILL PRESENT: fail2ban, firewalld"* ]] && ok "--fix: both named, none changed, rc 1" || no "--fix" "rc=$rc $(cat "$W/calls") $out"

echo "=== nothing active: rc 0 ==="
rc=0; out=$(FW="" run --fix) || rc=$?
[[ $rc -eq 0 && ! -s "$W/calls" && "$out" == *"NO CONFLICTS DETECTED"* && "$out" == *"none active"* && "$out" != *"has sole authority"* ]] && ok "no conflict: rc 0, nothing changed" || no "empty case" "rc=$rc $(cat "$W/calls") $out"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
