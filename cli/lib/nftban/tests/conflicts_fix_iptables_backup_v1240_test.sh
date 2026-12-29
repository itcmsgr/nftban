#!/usr/bin/env bash
# =============================================================================
# NFTBan - `health conflicts --fix`: iptables service authority + backup first (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_fix_iptables_backup_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="OPEN_DUPLICATE_AUTHORITY_LOCKOUT_P1S part (a) (owner decisions 2026-12-06, 2026-12-29). Runs the REAL nftban health conflicts --fix --yes under strict IFS with systemctl, iptables, ufw, csf and nft stubs that only RECORD, and a stub of the conflict library with its contract. A (v1.242): beside any other firewall or fail2ban, alone or several, --fix runs no command, deletes no table, names every one and returns 1. D, E, F, G: the REAL _nftban_conflicts_backup (not reachable from a command in v1.242): a failed iptables-save or a missing location is rc 1 with the reason; the fail2ban configuration, the rules and the RESTORE file are complete, also with cp of coreutils 9.1."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh, cli/lib/nftban/cli/cmd_health_analysis.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,grep,cp"
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh"
# meta:inventory.binaries="bash,mktemp,grep,cp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_DATA_DIR,NFTBAN_NETAVARK_STATE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_fix_iptables_backup_v1240_test"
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
mkdir -p "$W/etc/fail2ban/jail.d" "$W/bin"
printf '<zone/>\n' > "$W/etc/fail2ban/jail.d/x.conf"
for c in ufw csf fail2ban-client firewall-cmd iptables ip6tables apt-get dnf nftban-installer; do
    printf '#!/bin/sh\n[ "$1" = --detect-external ] || echo "%s $*" >> "$W/calls"\nexit 1\n' "$c" > "$W/bin/$c"
done
# an empty ip mangle table is loaded: it can belong to the other firewall
printf '#!/bin/sh\ncase "$*" in "list tables"*) echo "table ip mangle" ;; *"list table"*) printf "table ip mangle {\\n}\\n" ;; *) echo "nft $*" >> "$W/calls" ;; esac\n' > "$W/bin/nft"
chmod 0755 "$W"/bin/*

# child <code>: the real libraries with recording stubs.
child(){
    : > "$W/calls"; rm -rf "$W/data"; mkdir -p "$W/data"
    [[ "${BKDIR:-yes}" == yes ]] && mkdir -p "$W/data/backup"
    PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$W/data" NFTBAN_NETAVARK_STATE_DIR="$W/no-netavark" NFTBAN_INSTALLER_BIN="$W/bin/nftban-installer" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$1"
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/cli/cmd_health_analysis.sh"
        systemctl(){
            case "$1" in
                is-active) echo active ;;
                is-enabled) echo enabled ;;
                *) local IFS=" "; echo "systemctl $*" >> "$W/calls" ;;
            esac
        }
        iptables-save(){ [[ "${SAVE_FAIL:-0}" == 1 ]] && { echo "Permission denied" >&2; return 1; }
                         printf "*nat\n-A DOCKER -j RETURN\nCOMMIT\n"; }
        ip6tables-save(){ printf "*filter\nCOMMIT\n"; }
        # CP91=1: cp of coreutils 9.1 (Debian 12) fails for an absolute path when --parents has to create the first directory.
        cp(){ if [[ "${CP91:-0}" == 1 && "$*" == *--parents* ]]; then
                  local src="${*: -2:1}" dst="${!#}" top; top="${src#/}"; top="${top%%/*}"
                  [[ "$src" != /* || -d "$dst/$top" ]] || { echo "cp: $top: No such file or directory" >&2; return 1; }
              fi; command cp "$@"; }
        _nftban_conflict_paths(){ case "$1" in fail2ban) echo "$W/etc/fail2ban" ;; esac; }
        nftban_detect_distro(){ echo rhel; }
        nftban_detect_panel(){ echo none; }
        nftban_detect_all_conflicts(){ return 0; }
        nftban_nft_write(){ local IFS=" "; echo "WRITE $*" >> "$W/calls"; }
        nftban_fw_conflicts(){ [[ -z "${FW:-}" ]] || printf "%s\n" "$FW"; }
        nftban_fw_conflict_names(){ local IFS=,; echo "${FW:-}"; }
        nftban_fw_conflict_guide(){ echo "GUIDE $1"; }
        eval "$2"' _ "$SRC" "$1" 2>&1
}
bkdir(){ local d; for d in "$W"/data/backup/conflicts_fix_*; do [[ -d "$d" ]] && echo "$d"; done; return 0; }

echo "=== A: another firewall or fail2ban -> named, never changed ==="
for a in "iptables|running+boot|iptables" "firewalld|running|firewalld" "ufw|boot|ufw" "csf|running+boot|csf,lfd" "fail2ban|running+boot|fail2ban" "fail2ban|boot|fail2ban" \
         $'iptables|running|iptables\nfirewalld|boot|firewalld\nfail2ban|running|fail2ban'; do
    names=$(cut -d'|' -f1 <<<"$a" | paste -sd, - | sed 's/,/, /g')
    rc=0; out=$(FW="$a" child 'nftban_health_cmd_conflicts --fix --yes') || rc=$?
    if [[ $rc -eq 1 && ! -s "$W/calls" && -z "$(bkdir)" && "$out" == *"STILL PRESENT: $names"* && "$out" == *"Nothing was changed. NFTBan never changes another firewall or fail2ban."* && "$out" == *"GUIDE show"* ]]; then
        ok "A '$names': named, no command, no table deleted, rc 1"; else no "A '$names'" "rc=$rc $(cat "$W/calls") $out"; fi
done

echo "=== D: iptables-save fails -> rc 1 with the reason ==="
rc=0; out=$(SAVE_FAIL=1 child '_nftban_conflicts_backup fail2ban') || rc=$?
[[ $rc -eq 1 && ! -s "$W/calls" && "$out" == *"Permission denied"* ]] && ok "D rc 1 with the reason, no command" || no "D rc/msg" "rc=$rc $out"

echo "=== E: backup location missing ==="
rc=0; out=$(BKDIR=no child '_nftban_conflicts_backup fail2ban') || rc=$?
[[ $rc -eq 1 && ! -s "$W/calls" && "$out" == *"does not exist"* ]] && ok "E rc 1, location named" || no "E" "rc=$rc $out"

echo "=== F: the backup of fail2ban is complete ==="
rc=0; out=$(child '_nftban_conflicts_backup fail2ban') || rc=$?
b=$(bkdir)
[[ $rc -eq 0 && -s "$b/iptables-save.rules" && ! -s "$W/calls" ]] && ok "F rules saved, no command" || no "F" "rc=$rc $out"
grep -qx 'systemctl enable --now fail2ban' "$b/RESTORE" 2>/dev/null && ok "F RESTORE names fail2ban" || no "F RESTORE" "$(cat "$b/RESTORE" 2>/dev/null)"
[[ -f "$b/files$W/etc/fail2ban/jail.d/x.conf" ]] && ok "F fail2ban config copied" || no "F config copy" "missing"

echo "=== G: v1.242, cp of coreutils 9.1 (Debian 12) -> the backup is complete ==="
rc=0; out=$(CP91=1 child '_nftban_conflicts_backup fail2ban') || rc=$?
b=$(bkdir)
[[ $rc -eq 0 && "$out" != *"cannot copy"* ]] && ok "G rc 0, no copy error" || no "G rc" "rc=$rc $out"
cmp -s "$W/etc/fail2ban/jail.d/x.conf" "$b/files$W/etc/fail2ban/jail.d/x.conf" && ok "G fail2ban config copied" || no "G config copy" "missing"
[[ "$(stat -c %a "$b/files" 2>/dev/null)" == 700 ]] && ok "G files/ is 0700" || no "G mode" "$(stat -c '%a %n' "$b/files" 2>/dev/null)"
[[ "$(stat -c %a "$b/files$W/etc" 2>/dev/null)" == "$(stat -c %a "$W/etc")" ]] && ok "G the parent directory keeps the mode of the original" || no "G parent mode" "$(stat -c '%a %n' "$b/files$W/etc" "$W/etc" 2>/dev/null)"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
