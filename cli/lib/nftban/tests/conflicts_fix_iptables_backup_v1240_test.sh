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
# meta:description="OPEN_DUPLICATE_AUTHORITY_LOCKOUT_P1S part (a) + pre-disarm backup (owner decisions 2026-12-06). Sources the REAL core/nftban_firewall_conflicts.sh under strict IFS and runs nftban_remove_conflicts --yes with systemctl / iptables / iptables-save stubs that only RECORD (no firewall is touched; backups go to a temp NFTBAN_DATA_DIR). Pins (v1.242): an active iptables service or firewalld is named and never stopped, disabled, flushed or backed up here, with and without docker; iptables rules without an active service trigger nothing; fail2ban is backed up (iptables-save/ip6tables-save, MANIFEST, RESTORE) BEFORE it is disabled; a failed backup disables nothing (rc 2)."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh"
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
mkdir -p "$W/etc/sysconfig" "$W/etc/fail2ban/jail.d"
printf '*filter\n:INPUT DROP [0:0]\nCOMMIT\n' > "$W/etc/sysconfig/iptables"
printf '<zone/>\n' > "$W/etc/fail2ban/jail.d/x.conf"

# run <panel> <active units> [backup-dir-present yes|no] ; SAVE_FAIL=1 makes iptables-save fail.
run(){
    : > "$W/calls"; rm -rf "$W/data"; mkdir -p "$W/data"
    [[ "${3:-yes}" == yes ]] && mkdir -p "$W/data/backup"
    # v1.241: the netavark state path comes from the sandbox (absent = no rootful Podman), never the host /run.
    PANEL="$1" ACTIVE="$2" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$W/data" NFTBAN_NETAVARK_STATE_DIR="$W/no-netavark" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$1"
        isact(){ [[ " $ACTIVE " == *" $1 "* ]]; }
        systemctl(){
            case "$1" in
                is-active) isact "${!#}" ;;
                is-enabled) if isact "${!#}"; then echo enabled; else echo disabled; return 1; fi ;;
                *) local IFS=" "; echo "systemctl $*" >> "$W/calls" ;;
            esac
        }
        iptables(){ local IFS=" "; echo "iptables $*" >> "$W/calls"; }
        ip6tables(){ local IFS=" "; echo "ip6tables $*" >> "$W/calls"; }
        iptables-save(){ [[ "${SAVE_FAIL:-0}" == 1 ]] && { echo "Permission denied" >&2; return 1; }
                         echo "SAVE v4" >> "$W/calls"; printf "*nat\n-A DOCKER -j RETURN\nCOMMIT\n"; }
        ip6tables-save(){ echo "SAVE v6" >> "$W/calls"; printf "*filter\nCOMMIT\n"; }
        ufw(){ return 1; }
        # CP91=1: cp of coreutils 9.1 (Debian 12) fails for an absolute path when --parents has to create the first directory.
        cp(){ if [[ "${CP91:-0}" == 1 && "$*" == *--parents* ]]; then
                  local src="${*: -2:1}" dst="${!#}" top; top="${src#/}"; top="${top%%/*}"
                  [[ "$src" != /* || -d "$dst/$top" ]] || { echo "cp: $top: No such file or directory" >&2; return 1; }
              fi; command cp "$@"; }
        # hermetic: the per-firewall rule files come from the sandbox, never the host /etc
        _nftban_conflict_paths(){ case "$1" in iptables) echo "$W/etc/sysconfig/iptables" ;; fail2ban) echo "$W/etc/fail2ban" ;; esac; }
        nftban_detect_distro(){ echo rhel; }
        nftban_remove_fail2ban(){ echo "remove fail2ban" >> "$W/calls"; }
        nftban_remove_firewalld(){ echo "remove firewalld" >> "$W/calls"; }
        nftban_remove_ufw(){ echo "remove ufw" >> "$W/calls"; }
        nftban_remove_csf(){ echo "remove csf" >> "$W/calls"; }
        nftban_delete_ghost_table_if_empty(){ :; }
        nftban_cleanup_ghost_tables(){ :; }
        nftban_validate_hook_authority(){ :; }
        nftban_remove_conflicts --yes --panel "$PANEL"' _ "$SRC" 2>&1
}
line_of(){ grep -nF -m1 -- "$1" "$W/calls" | cut -d: -f1; }
bkdir(){ local d; for d in "$W"/data/backup/conflicts_fix_*; do [[ -d "$d" ]] && echo "$d"; done; return 0; }

echo "=== A/B: another firewall is active -> named, never changed ==="
for a in iptables "iptables docker" firewalld "iptables firewalld"; do
    rc=0; out=$(run none "$a") || rc=$?
    if [[ $rc -eq 1 && ! -s "$W/calls" && -z "$(bkdir)" && "$out" == *"Another firewall is active: "* && "$out" == *"NFTBan never stops, disables or changes another firewall."* ]]; then
        ok "A active '$a': named, no command, rc 1"; else no "A active '$a'" "rc=$rc $(cat "$W/calls") $out"; fi
done

echo "=== C: iptables rules only (no active service) -> nothing ==="
rc=0; out=$(run none "docker") || rc=$?
if grep -qE '^systemctl (stop|disable)' "$W/calls"; then no "C acted on rules alone" "$(cat "$W/calls")"; else ok "C no stop/disable"; fi
[[ -z "$(bkdir)" && "$out" == *"No active conflicting firewalls found"* ]] && ok "C no backup, 'No active conflicting firewalls found'" || no "C" "$out"

echo "=== D: iptables-save fails -> backup failed, NOTHING disabled ==="
rc=0; out=$(SAVE_FAIL=1 run none "fail2ban") || rc=$?
if grep -qE '^(systemctl (stop|disable)|remove)' "$W/calls"; then no "D disabled despite failed backup" "$(cat "$W/calls")"; else ok "D nothing stopped/disabled"; fi
[[ $rc -eq 2 && "$out" == *"NOTHING was disabled"* && "$out" == *"Permission denied"* ]] && ok "D rc 2 with the reason" || no "D rc/msg" "rc=$rc $out"

echo "=== E: backup location missing -> NOTHING disabled ==="
rc=0; out=$(run none "fail2ban" no) || rc=$?
if grep -qE '^(systemctl (stop|disable)|remove)' "$W/calls"; then no "E disabled without backup dir" "$(cat "$W/calls")"; else ok "E nothing stopped/disabled"; fi
[[ $rc -eq 2 && "$out" == *"does not exist"* ]] && ok "E rc 2, location named" || no "E" "rc=$rc $out"

echo "=== F: fail2ban is backed up before it is disabled too ==="
rc=0; out=$(run none "fail2ban") || rc=$?
s=$(line_of 'SAVE v4'); d=$(line_of 'remove fail2ban')
[[ -n "$s" && -n "$d" && $s -lt $d ]] && ok "F backup before fail2ban removal" || no "F order" "save=$s remove=$d"
b=$(bkdir)
grep -qx 'systemctl enable --now fail2ban' "$b/RESTORE" 2>/dev/null && ok "F RESTORE re-enables fail2ban" || no "F RESTORE" "$(cat "$b/RESTORE" 2>/dev/null)"
[[ -f "$b/files$W/etc/fail2ban/jail.d/x.conf" ]] && ok "F fail2ban config copied" || no "F config copy" "missing"

echo "=== G: v1.242, cp of coreutils 9.1 (Debian 12) -> the backup is complete and the change goes on ==="
rc=0; out=$(CP91=1 run none "fail2ban") || rc=$?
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
