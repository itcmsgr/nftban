#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: the /var/lib/nftban sweep never re-owns backup/ or update-backups/
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="backup_ownership_sweep_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="v1.240 BUG-FHS-PERMISSIONS-REOWNS-CONFLICT-BACKUP-FILES (VM 2026-12-07: after a takeover the permissions sweep made the backup's copy of /etc/ufw nftban:nftban 0640, and RESTORE cp -a put uid-nftban files into /etc/ufw). G: the REAL generated fhs-permissions.sh /var/lib/nftban lines (path rewritten to a sandbox) and P: the REAL perms_enforce_var_files, both run with recording chown/chmod stubs: no file under backup/ or update-backups/ is chowned nftban:nftban or chmodded 0640; every such file is chowned root:root and chmodded 0600 (a pre-v1.240 re-owned file is therefore repaired on upgrade / permissions enforce); a normal state file is still nftban:nftban 0640. S: the REAL _nftban_conflicts_backup writes SHA256SUMS and verifies the backup before it returns (owner 2026-12-07): a backup not owned by root is refused (rc 1); as root a verified backup has MANIFEST/RESTORE/SHA256SUMS 0600. M: an old backup without a checksum list is marked by the REAL nftban_backup_unverified --mark (RESTORE first line 'PROVENANCE UNVERIFIED — review the content before restore', once; marker name next to it) and listed by nftban_backup_unverified_report (nftban health). R (root only): the generated lines run for real, a re-owned backup copy ends root:root 0600, cp -a of it is root-owned, and a verified backup stays verified after the REAL perms_enforce_var_files. Sandbox only; no firewall change."
# meta:input="cli/lib/nftban/setup/fhs-permissions.sh,cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,find,grep,sed,stat"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,find,grep,sed,stat"
# meta:inventory.env_vars="NFTBAN_DATA_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the R arm runs only as root)"
# meta:ta.id="backup_ownership_sweep_v1240_test"
# meta:ta.owner="packaging"
# meta:ta.module="install-update-package"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
V="$W/var/lib/nftban"
mk_tree() {
    rm -rf "$V"; mkdir -p "$V/backup/conflicts_fix_20261207_195028_takeover/files/etc/ufw" "$V/update-backups" "$V/state" "$V/feeds" "$V/ordinary"
    echo "ENABLED=yes" > "$V/backup/conflicts_fix_20261207_195028_takeover/files/etc/ufw/ufw.conf"
    echo "systemctl unmask ufw.service" > "$V/backup/conflicts_fix_20261207_195028_takeover/RESTORE"
    echo "rules" > "$V/backup/ruleset_manual_20261207.nft"
    echo "tar" > "$V/update-backups/nftban-1.239.2.tar.gz"
    echo "state" > "$V/ordinary/country.txt"
}
# recording stubs: one line per file per call ("<cmd> <arg> <file>")
mkdir -p "$W/bin"
for c in chown chmod; do
    printf '#!/bin/bash\nop="$1"; shift\n[[ "$op" == -h ]] && { op="$1"; shift; }\nfor f in "$@"; do [[ "$f" == ./* ]] && f="$PWD/${f#./}"; echo "%s $op $f" >> "%s/log"; done\n' "$c" "$W" > "$W/bin/$c"
    chmod +x "$W/bin/$c"
done
check_log() { # check_log <label>
    local L="$W/log" bad own="${2:-nftban}"
    bad=$(grep -E " ($own:$own|0640) .*/(backup|update-backups)/" "$L" 2>/dev/null)
    [[ -z "$bad" ]] && ok "$1: nothing under backup/ or update-backups/ swept to $own:$own / 0640" || no "$1: backup files swept" "$(head -n 3 <<<"$bad")"
    local f miss=""
    for f in backup/conflicts_fix_20261207_195028_takeover/files/etc/ufw/ufw.conf backup/conflicts_fix_20261207_195028_takeover/RESTORE backup/ruleset_manual_20261207.nft update-backups/nftban-1.239.2.tar.gz; do
        # chown: logged, or not needed (the file is already root:root, e.g. a run as root: the
        # enforce sweep only touches files that differ)
        { grep -qF "chown root:root $V/$f" "$L" || [[ "$(stat -c '%U:%G' "$V/$f")" == root:root ]]; } \
            && grep -qF "chmod 0600 $V/$f" "$L" || miss+=" $f"
    done
    [[ -z "$miss" ]] && ok "$1: every backup/update-backups file -> root:root 0600" || no "$1: not restored to root:root 0600:" "$miss"
    # the ordinary file is created by this test (owned by the test user, never by $own), so the
    # sweep must chown it; chmod: logged, or not needed (already 0640 under a 027 umask)
    local cf="$V/ordinary/country.txt"
    if grep -qF "chown $own:$own $cf" "$L" \
       && { grep -qF "chmod 0640 $cf" "$L" || [[ "$(stat -c '%a' "$cf")" == 640 ]]; }; then
        ok "$1: an ordinary state file is still swept to $own:$own 0640"
    else
        no "$1: ordinary state file not swept" "$(grep -F "$cf" "$L" | tr '\n' '|') mode=$(stat -c '%U:%G %a' "$cf")"
    fi
}

echo "=== G. generated fhs-permissions.sh (the /var/lib/nftban lines) ==="
mk_tree; rm -f "$W/log"
GEN=$(grep -E '^    find "/var/lib/nftban(/backup|/update-backups)?" -type f' "$LIBDIR/setup/fhs-permissions.sh")
if [[ $(grep -c . <<<"$GEN") -ge 6 ]]; then
    PATH="$W/bin:$PATH" bash -c "${GEN//\/var\/lib\/nftban/$V}"
    check_log G
else
    no "generated lines for /var/lib/nftban, backup/, update-backups/ not found" "$(grep -c . <<<"$GEN")"
fi

echo "=== P. perms_enforce_var_files (nftban permissions enforce) ==="
# The sweep filters with `find -user nftban -group nftban`. On a host without that account (a CI
# runner) find refuses the predicate ("not the name of a known user") and the chown step never
# runs, which proves nothing. There the account name is replaced, in the function text only, by an
# account that exists and does not own the test files (daemon), so the same predicates run.
ACCT=nftban
if ! getent passwd nftban >/dev/null 2>&1 || ! getent group nftban >/dev/null 2>&1; then
    ACCT=daemon
    if ! getent passwd daemon >/dev/null 2>&1 || ! getent group daemon >/dev/null 2>&1; then
        echo "NOT_EXECUTED: neither the nftban nor the daemon account exists (precondition, not a verdict)"; exit 2
    fi
    echo "  - no nftban account on this host: the sweep's account is replaced by '$ACCT' for this arm"
fi
mk_tree; rm -f "$W/log"
PATH="$W/bin:$PATH" PERMS_VAR="$V" PERMS_LIB="$W/nolib" ACCT="$ACCT" bash -c '
    perms_say(){ :; }; perms_warn(){ :; }; perms_log_audit(){ :; }
    perms_run(){ "$@"; }
    perms_sweep(){ shift; local a=() x; for x in "$@"; do [[ "$x" == -- ]] || a+=("$x"); done; "${a[@]}"; }; perms_not_applied(){ :; }
    fn=$(awk "/^perms_enforce_var_files\\(\\)/{f=1} f{print} f&&/^\\}/{exit}" "$1")
    if [[ "$ACCT" != nftban ]]; then
        fn=${fn//nftban:nftban/$ACCT:$ACCT}; fn=${fn//-user nftban/-user $ACCT}; fn=${fn//-group nftban/-group $ACCT}
    fi
    eval "$fn"
    perms_enforce_var_files' _ "$LIBDIR/core/nftban_permissions.sh"
check_log P "$ACCT"

echo "=== S. conflicts --fix backup writer: verified before anything is disabled ==="
mkdir -p "$W/sw/backup"
swrite() {
    NFTBAN_DATA_DIR="$W/sw" NFTBAN_LIB_DIR="$LIBDIR" bash -c '
    systemctl(){ return 1; }; iptables-save(){ echo "*filter"; }; ip6tables-save(){ echo "*filter"; }
    export -f systemctl iptables-save ip6tables-save
    source "$NFTBAN_LIB_DIR/lib/nftban_backup_provenance.sh"
    eval "$(awk "/^_nftban_conflicts_backup\\(\\)/{g=1} g{print} g&&/^\\}/{exit}" "$1")"
    _nftban_conflict_paths(){ :; }; _nftban_conflict_units(){ echo ufw; }
    umask 022; _nftban_conflicts_backup ufw 2>&1 >/dev/null; echo "rc=$? dir=$NFTBAN_CONFLICTS_BACKUP_DIR"' _ "$LIBDIR/core/nftban_firewall_conflicts.sh"
}
out=$(swrite)
d="${out##*dir=}"
if [[ "$out" == *"rc=0 "* && -n "$d" && -s "$d/SHA256SUMS" ]]; then
    m=$(stat -c '%a' "$d" "$d/MANIFEST" "$d/RESTORE" "$d/SHA256SUMS" | tr '\n' ' ')
    [[ "$m" == "700 600 600 600 " ]] && ok "verified backup: dir 0700, MANIFEST/RESTORE/SHA256SUMS 0600 under umask 022" || no "modes" "[$m]"
else
    no "writer did not produce a verified backup" "[$out]"
fi
vf() { NFTBAN_DATA_DIR="$W/sw" bash -c 'source "$1/lib/nftban_backup_provenance.sh"; nftban_backup_verify "$2" "$3"' _ "$LIBDIR" "$@"; }
if [[ -n "$d" && -d "$d" ]]; then
    me=$(id -un)
    vf "$d" "$me" >/dev/null && ok "nftban_backup_verify accepts it" || no "verify rejects a good backup" "$(vf "$d" "$me")"
    [[ $EUID -ne 0 ]] && { r=$(vf "$d" root); [[ "$r" == *"owned by $me"* ]] && ok "not owned by root -> refused ('owned by $me')" || no "owner check" "[$r]"; }
    chmod 0606 "$d/MANIFEST"; r=$(vf "$d" "$me"); chmod 0600 "$d/MANIFEST"
    [[ "$r" == *"MANIFEST writable by others"* ]] && ok "an other-writable file -> refused" || no "other-write check" "[$r]"
    echo "tampered" >> "$d/RESTORE"; r=$(vf "$d" "$me")
    [[ "$r" == *"checksums do not match"* ]] && ok "content changed after the checksum list -> refused" || no "checksum check" "[$r]"
fi

echo "=== M. old backup (no checksum list) is marked provenance unverified ==="
O="$W/old"; mkdir -p "$O/backup/conflicts_fix_20261201_000000_1234/files/etc/ufw"
printf 'systemctl unmask ufw.service\n' > "$O/backup/conflicts_fix_20261201_000000_1234/RESTORE"
echo "x" > "$O/backup/conflicts_fix_20261201_000000_1234/MANIFEST"
mark() { NFTBAN_DATA_DIR="$O" bash -c 'source "$1/lib/nftban_backup_provenance.sh"; nftban_backup_unverified --mark' _ "$LIBDIR"; }
r1=$(mark); r2=$(mark)
R="$O/backup/conflicts_fix_20261201_000000_1234/RESTORE"
if [[ "$r1" == *conflicts_fix_20261201_000000_1234 && "$(head -n 1 "$R")" == "# PROVENANCE UNVERIFIED"* && "$(grep -c 'PROVENANCE UNVERIFIED' "$R")" == 1 \
      && "$(sed -n 2p "$R")" == "systemctl unmask ufw.service" && "$r2" == *conflicts_fix_20261201_000000_1234 ]]; then
    ok "RESTORE starts with 'PROVENANCE UNVERIFIED — review the content before restore' (once; the restore lines kept)"
else
    no "old backup not marked" "[$r1|$r2] $(head -n 2 "$R" | tr '\n' '|')"
fi
[[ -e "$O/backup/conflicts_fix_20261201_000000_1234.provenance-unverified" ]] && ok "marker name visible in the 0750 backup directory" || no "marker missing"
h=$(NFTBAN_DATA_DIR="$O" EUID_FAKE=1 bash -c 'source "$1/lib/nftban_backup_provenance.sh"; nftban_backup_unverified_report' _ "$LIBDIR")
[[ "$h" == *conflicts_fix_20261201_000000_1234 ]] && ok "health report lists it" || no "health report" "[$h]"

echo "=== R. real run (root only): sweep, permissions enforce, restore ==="
if [[ $EUID -ne 0 ]]; then
    echo "  - skipped: needs root to chown (precondition, not a verdict); covered by G/P/S/M above"
elif ! getent passwd nftban >/dev/null; then
    echo "  - skipped: no nftban account on this host (precondition, not a verdict)"
else
    mk_tree
    f="$V/backup/conflicts_fix_20261207_195028_takeover/files/etc/ufw/ufw.conf"
    chown nftban:nftban "$f"; chmod 0640 "$f"     # the pre-v1.240 re-owned state
    bash -c "${GEN//\/var\/lib\/nftban/$V}"
    [[ "$(stat -c '%U:%G %a' "$f")" == "root:root 600" ]] && ok "re-owned backup copy repaired to root:root 0600" || no "backup copy after sweep" "$(stat -c '%U:%G %a' "$f")"
    mkdir -p "$W/etc"; cp -a "$V/backup/conflicts_fix_20261207_195028_takeover/files/etc/ufw" "$W/etc/"
    [[ "$(stat -c '%U' "$W/etc/ufw/ufw.conf")" == root ]] && ok "RESTORE cp -a produces a root-owned file" || no "restored owner" "$(stat -c '%U' "$W/etc/ufw/ufw.conf")"
    # a fresh VERIFIED backup stays verified after the sweep and permissions enforce
    rm -rf "$W/sw/backup"; mkdir -p "$W/sw/backup"; out=$(swrite); d="${out##*dir=}"
    sw="$W/sw/var-like"; rm -rf "$sw"; mkdir -p "$sw"; cp -a "$W/sw/backup" "$sw/"
    PERMS_VAR="$sw" PERMS_LIB="$LIBDIR" bash -c '
        perms_say(){ :; }; perms_warn(){ echo "WARN $*"; }; perms_log_audit(){ :; }; perms_run(){ "$@"; }
        eval "$(awk "/^perms_enforce_var_files\\(\\)/{f=1} f{print} f&&/^\\}/{exit}" "$1")"
        perms_enforce_var_files' _ "$LIBDIR/core/nftban_permissions.sh" > "$W/pe.out" 2>&1
    vb="$sw/backup/${d##*/}"
    if NFTBAN_DATA_DIR="$sw" bash -c 'source "$1/lib/nftban_backup_provenance.sh"; nftban_backup_verify "$2"' _ "$LIBDIR" "$vb" >/dev/null \
       && ! grep -q "provenance unverified" "$W/pe.out"; then
        ok "verified backup still verified after permissions enforce (no provenance warning)"
    else
        no "verified backup after permissions enforce" "$(cat "$W/pe.out")"
    fi
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
