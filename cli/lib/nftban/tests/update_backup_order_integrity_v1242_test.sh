#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: update backups are ordered by creation time and tested before a restore
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_backup_order_integrity_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="Backups were ordered by the version in the name: after a downgrade the new backup was deleted by the retention, and rollback took an older one. A failed backup stayed on the disk and was the first candidate. Runs the REAL backup, list and rollback functions (and repair, which restores no backup) with real tar archives, on a copy whose root directory is a temporary directory: the newest by time is kept, listed first and restored, in several timezones and locales; a backup that fails (file size limit) leaves no file; a newest archive that is damaged, lacks an expected file or contains another version than its name says makes rollback stop with an error before any change, and the newest usable backup is named but not used; the chosen backup and the reason are printed. After the restore the SELinux types and the capability of nftban-core are set again before the immutable flags, the types are read back, and one line says so when they are still wrong; the exit codes stay. Package state, immutable flags, restorecon and setcap are recorders."
# meta:input="cmd_update.sh, cmd_update_backup.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,find,grep,gzip,head,mktemp,sed,sha256sum,sort,stat,tail,tar,touch"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_backup.sh"
# meta:inventory.binaries="bash,find,grep,gzip,head,mktemp,sed,sha256sum,sort,stat,tail,tar,touch"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_backup_order_integrity_v1242_test"
# meta:ta.owner="update"
# meta:ta.module="rollback"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
for f in cmd_update.sh cmd_update_backup.sh; do
    [[ -r "$LIB/cli/$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
R="$T/root"; B="$T/data/update-backups"; REC="$T/rec"
mkdir -p "$T/lib/cli" "$T/etc" "$T/log" "$T/run"

# The subject with its root directory moved into the sandbox. Everything else is the shipped code.
for f in "$LIB"/*; do [[ "${f##*/}" == cli ]] || ln -s "$f" "$T/lib/"; done
for f in "$LIB"/cli/*; do
    case "${f##*/}" in cmd_update.sh|cmd_update_backup.sh) ;; *) ln -s "$f" "$T/lib/cli/" ;; esac
done
for f in cmd_update.sh cmd_update_backup.sh; do
    sed -e "s# -C / # -C $R #g" -e "s# /usr/lib/nftban/VERSION# $R/usr/lib/nftban/VERSION#g" -e "s#/var/lib/dpkg/#$R/var/lib/dpkg/#g" \
        -e "s#\(-[df] \)/\(usr/lib/nftban\|usr/sbin/nftban\|etc/nftban\) #\1$R/\2 #g" \
        -e "s#=(/usr/sbin/nftban /usr/lib/nftban /etc/nftban)#=($R/usr/sbin/nftban $R/usr/lib/nftban $R/etc/nftban)#" -e "s#core=/usr/lib/#core=$R/usr/lib/#" \
        -e 's#\$EUID -ne 0#0 -ne 0#g' "$LIB/cli/$f" > "$T/lib/cli/$f"
done
if grep -nE 'tar .*-C /( |$)' "$T/lib/cli/cmd_update.sh" "$T/lib/cli/cmd_update_backup.sh" \
    || grep -nE '=\(?/usr/(sbin|lib)/nftban' "$T/lib/cli/cmd_update_backup.sh" \
    || [[ "$(grep -c -- "-C $R " "$T/lib/cli/cmd_update_backup.sh")" -lt 2 ]]; then
    echo "NOT_EXECUTED: a restore of the subject is not confined to the sandbox" >&2; exit 2
fi

# call VERSION command... : real functions in a clean shell; package and flag steps are recorders.
call() {
    : > "$REC"
    OUT="$(NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_LOG_DIR="$T/log" \
        NFTBAN_RUN_DIR="$T/run" NFTBAN_WRITERS_DIR="$T/run" NFTBAN_NO_BANNER=1 REC="$REC" bash -c '
            source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" || exit 99
            source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" || exit 99
            _v="$1"; shift
            _get_current_version() { echo "$_v"; }
            dpkg() { return 1; }; dpkg-query() { return 1; }; rpm() { return 1; }
            _fix_broken_dpkg() { echo package-state >> "$REC"; return 1; }
            _remove_immutable_flags() { echo flags >> "$REC"; }
            _restore_owned_immutable_flags() { echo flags-back >> "$REC"; }
            tar() { local rc=0; command tar "$@" || rc=$?; [[ "$1" != -xzf ]] || { echo tar >> "$REC"; rc=$(( rc + ${TARFAIL:-0} )); }; return "$rc"; }
            selinuxenabled() { [[ "${SEL:-off}" != off ]]; }
            restorecon() { local IFS=" "; echo "restorecon $*" >> "$REC"; case "${SEL:-off} $*" in
                "missing "*) return 127 ;; "wrong "*" -n "*) echo "Would relabel x from a to b" ;; "wrong "*) return 1 ;;
                "chosen "*" -n "*) echo "x not reset as customized by admin to b" ;; esac; }
            setcap() { local IFS=" "; echo "setcap $*" >> "$REC"; return "${CAP:-0}"; }
            [[ -z "${LEFT:-}" ]] || _install_consistent() { _IC_FILES=1.242.0; _IC_WHY="the package record differs"; _IC_MGR=rpm; return 1; }
            _update_repair_summary() { :; }
            [[ -z "${LIMIT:-}" ]] || ulimit -f "$LIMIT"
            "$@"' _ "$@" 2>&1 </dev/null)"
    RC=$?
}
content() { # TEXT [VERSION] : what is installed in the sandbox root
    rm -rf "$R"; mkdir -p "$R/usr/lib/nftban" "$R/usr/sbin" "$R/etc/nftban"
    echo "${2:-1.242.0}" > "$R/usr/lib/nftban/VERSION"; echo "$1" > "$R/usr/sbin/nftban"; echo "$1" > "$R/etc/nftban/a.conf"
    head -c 400000 /dev/urandom > "$R/usr/lib/nftban/z.bin"
}
backup() { # NAME EPOCH TEXT : a backup with a present name, made at EPOCH
    local v="${1#nftban-}"; v="${v%-*-*}"; [[ "$v" == [0-9]* ]] || v=1.242.0; content "$3" "$v"
    tar -czf "$B/$1.tar.gz" -C "$R" usr/lib/nftban usr/sbin/nftban etc/nftban && touch -d "@$2" "$B/$1.tar.gz"
}
state() { (cd "$R" && find . -type f -exec sha256sum {} + | LC_ALL=C sort); }
installed() { cat "$R/etc/nftban/a.conf"; }
fresh() { rm -rf "$B"; mkdir -p "$B"; }
listed() { sed -n 's/^  \[[0-9]*\] \([^ ]*\) .*/\1/p' <<< "$OUT"; }

echo "=== A. order by creation time ==="
# Only a language that this host has; without one the third timezone runs with C.
other=C
while IFS= read -r l; do
    case "${l,,}" in el_gr.utf*|de_de.utf*|tr_tr.utf*) other="$l"; break ;; en_us.utf*) other="$l" ;; esac
done < <(locale -a 2>/dev/null)
for env in "UTC C" "Pacific/Kiritimati C.UTF-8" "America/Los_Angeles $other"; do
    export TZ="${env% *}" LC_ALL="${env#* }"
    fresh
    backup nftban-1.242.0-20261201-100000 1764579600 old1
    backup nftban-1.242.0-20261202-100000 1764666000 old2
    backup nftban-1.242.0-20261203-100000 1764752400 old3
    content downgraded 1.241.1
    call 1.241.1 _create_backup
    new="$(find "$B" -name 'nftban-1.241.1-*.tar.gz')"
    [[ $RC -eq 0 && -s "$new" ]] && ok "[$env] the backup made after a downgrade is kept" || no "[$env] the new backup was deleted (rc=$RC)"
    [[ ! -e "$B/nftban-1.242.0-20261201-100000.tar.gz" && -e "$B/nftban-1.242.0-20261202-100000.tar.gz" \
        && -e "$B/nftban-1.242.0-20261203-100000.tar.gz" ]] && ok "[$env] the oldest one is deleted, the others stay" || no "[$env] retention deleted the wrong backup"
    call 1.241.1 _list_backups
    want="$(printf '%s\n' "$(basename "${new:-none}" .tar.gz)" nftban-1.242.0-20261203-100000 nftban-1.242.0-20261202-100000)"
    [[ $RC -eq 0 && "$(listed)" == "$want" ]] && ok "[$env] the list has the newest first" || no "[$env] list order: $(listed | tr '\n' ' ')"
    content broken; call 1.241.1 _do_rollback
    [[ $RC -eq 0 && "$(installed)" == downgraded && "$OUT" == *"Chosen backup: $(basename "${new:-none}" .tar.gz)"*"Reason: "*"contains NFTBan 1.241.1, as its name says"* ]] \
        && ok "[$env] rollback restores the newest and says why" || no "[$env] rollback restored '$(installed)' (rc=$RC)"
    content broken; call 1.241.1 _cmd_update_repair
    [[ "$(installed)" == broken && "$OUT" != *"Chosen backup"* ]] && ok "[$env] repair restores no backup" || no "[$env] repair restored '$(installed)' (rc=$RC)"
done
unset TZ LC_ALL
fresh
backup nftban-1.241.1-20261205-100000 1764900000 later
backup nftban-1.242.0-20261204-100000 1764900000 earlier
call 1.242.0 _list_backups
first="$(listed)"; first="${first%%$'\n'*}"
[[ "$first" == nftban-1.241.1-20261205-100000 ]] && ok "equal file times: the time in the name decides" || no "equal file times: $first is first"

echo "=== B. a backup that fails leaves no candidate ==="
fresh
backup nftban-1.241.1-20261201-100000 1764579600 good
content current; before="$(ls -A "$B")"
LIMIT=64 call 1.242.0 _create_backup
[[ $RC -ne 0 && "$OUT" == *"Backup failed"* ]] && ok "the failed backup is reported" || no "failed backup: rc=$RC"
[[ "$(ls -A "$B")" == "$before" ]] && ok "no file of the failed backup is left" || no "left behind: $(ls -A "$B" | tr '\n' ' ')"
call 1.242.0 _do_rollback
[[ $RC -eq 0 && "$(installed)" == good ]] && ok "rollback restores the good backup" || no "rollback after a failed backup (rc=$RC)"
: > "$B/.nftban-1.242.0-20261202-100000.tar.gz.partial"
call 1.242.0 _list_backups
[[ "$(listed)" == nftban-1.241.1-20261201-100000 ]] && ok "an interrupted backup is not listed" || no "listed: $(listed | tr '\n' ' ')"
content current; call 1.242.0 _create_backup
[[ $RC -eq 0 && -z "$(find "$B" -name '.nftban-*')" ]] && ok "the next backup removes it" || no "interrupted backup still there (rc=$RC)"

echo "=== C. a damaged archive is refused before any change ==="
N=nftban-1.242.0-20261203-100000
damage() { # KIND
    local a="$B/$N.tar.gz" size
    size=$(stat -c %s "$a")
    case "$1" in
        version|nofile|noversion)
            [[ "$1" == version ]] && echo 1.240.0 > "$R/usr/lib/nftban/VERSION"
            [[ "$1" == noversion ]] && : > "$R/usr/lib/nftban/VERSION"
            [[ "$1" == nofile ]] && rm -f "$R/usr/sbin/nftban"
            tar -czf "$T/x" -C "$R" usr/lib/nftban usr/sbin etc/nftban ;;
        cut)      head -c $((size / 2)) "$a" > "$T/x" ;;
        checksum) head -c $((size - 8)) "$a" > "$T/x"; printf '\1\2\3\4' >> "$T/x"; tail -c 4 "$a" >> "$T/x" ;;
        empty)    : > "$T/x" ;;
    esac
    cat "$T/x" > "$a"; touch -d @1764752400 "$a"
}
for kind in cut checksum empty version nofile noversion; do
    fresh; why="cannot be read to its end"
    case "$kind" in version) why="but it contains NFTBan 1.240.0" ;; nofile) why="not in the archive: /usr/sbin/nftban" ;; noversion) why="no usable identity" ;; esac
    backup nftban-1.241.0-20261201-100000 1764579600 oldest
    backup nftban-1.241.1-20261202-100000 1764666000 good
    backup "$N" 1764752400 newest; damage "$kind"
    content current; before="$(state)"; files="$(ls -A "$B")"
    call 1.242.0 _do_rollback
    [[ $RC -ne 0 && "$(state)" == "$before" ]] && ok "$kind: rollback fails and changes no file" || no "$kind: rollback rc=$RC, installed now: $(installed)"
    [[ ! -s "$REC" && "$(ls -A "$B")" == "$files" ]] && ok "$kind: package state, flags and backups are not touched" || no "$kind: touched: $(tr '\n' ' ' < "$REC")"
    [[ "$OUT" == *"cannot be used: $N"*"$why"* && "$OUT" == *"Newest usable backup: nftban-1.241.1-20261202-100000"* ]] \
        && ok "$kind: names the refused backup, the reason and the usable backup" || no "$kind: the message names no other backup"
    content current; before="$(state)"
    call 1.242.0 _cmd_update_repair
    [[ "$(state)" == "$before" ]] && ok "$kind: repair changes no file" || no "$kind: repair rc=$RC, installed now: $(installed)"
    call 1.242.0 _do_rollback
done
# The advice that is printed works.
while IFS= read -r line; do bash -c "$line"; done < <(sed -n "s/^.*\(mv '[^']*' '[^']*'\).*\$/\1/p" <<< "$OUT")
call 1.242.0 _do_rollback
[[ $RC -eq 0 && "$(installed)" == good ]] && ok "after the printed mv command, rollback restores the good one" || no "printed advice (rc=$RC)"
fresh; backup "$N" 1764752400 newest; damage cut; content current; before="$(state)"
call 1.242.0 _do_rollback
[[ $RC -ne 0 && "$(state)" == "$before" && "$OUT" == *"No other usable backup"* ]] && ok "only a damaged backup: says so, changes nothing" || no "only a damaged backup (rc=$RC)"

fresh; content after-rollback 1.241.1
call 1.242.0 _create_backup
[[ $RC -eq 0 && -n "$(find "$B" -name 'nftban-1.241.1-*.tar.gz')" ]] && ok "a new backup is named after the files in it, not after the package database" || no "backup name: $(ls "$B")"
content broken; call 1.242.0 _do_rollback
[[ $RC -eq 0 && "$(installed)" == after-rollback ]] && ok "and it can be restored" || no "restore of that backup (rc=$RC)"
fresh; backup nftban-unknown-20261201-100000 1764579600 unnamed; call 1.242.0 _do_rollback
[[ $RC -eq 0 && "$(installed)" == unnamed && "$OUT" == *"its name carries no version to compare"* ]] && ok "a name without a version: restored, and the output says so" || no "name without a version (rc=$RC)"

echo "=== E. labels and capability of the restored files ==="
fresh; content good 1.242.0; mkdir -p "$R/usr/lib/nftban/bin"; echo x > "$R/usr/lib/nftban/bin/nftban-core"
tar -czf "$B/nftban-1.242.0-20261201-100000.tar.gz" -C "$R" usr/lib/nftban usr/sbin/nftban etc/nftban
P="$R/usr/sbin/nftban $R/usr/lib/nftban $R/etc/nftban"; C="setcap cap_net_admin+ep $R/usr/lib/nftban/bin/nftban-core"
WL="do not restart the server before you have typed the line below"
rb() { content broken; call 1.242.0 _do_rollback; steps="$(sed -n '/^tar$/,$p' "$REC")"; warned="$(grep -c "$WL" <<< "$OUT")"; }
eq() { [[ "$2" == "$3" ]] && ok "$1" || no "$1: got '$2', want '$3'"; }
L="tar"$'\n'"restorecon -R $P"$'\n'"restorecon -R -n -v $P"$'\n'"$C"$'\n'"flags-back"
export SEL=on; rb; eq "SELinux on: restore, labels, check, capability, flags" "$steps" "$L"; eq "SELinux on: exit and warnings" "$RC $warned" "0 0"
SEL=off; rb; eq "SELinux off: only the capability" "$steps" "tar"$'\n'"$C"$'\n'"flags-back"; eq "SELinux off: exit and warnings" "$RC $warned" "0 0"
SEL=chosen; rb; eq "a type that the administrator chose is no fault" "$RC $warned" "0 0"
for SEL in wrong missing; do
    rb; eq "labels $SEL: one line, the exit code stays" "$RC $warned" "0 1"
    eq "labels $SEL: the line below is the repair" "$(grep -A1 "$WL" <<< "$OUT" | grep -c 'As root: restorecon -R /usr/sbin/nftban /usr/lib/nftban /etc/nftban')" 1
    LEFT=1 rb; eq "labels $SEL, package step open: one line, exit 3" "$RC $warned" "3 1"
    eq "labels $SEL, package step open: the line below is the package step" "$(grep -A1 "$WL" <<< "$OUT" | grep -c 'To finish, install the package')" 1
done
SEL=on; LEFT=1 rb; eq "labels right, package step open: exit 3, no such line" "$RC $warned" "3 0"
TARFAIL=1 rb; eq "the restore fails in the middle: the same steps, exit 1" "$RC $steps" "1 $L"
SEL=off; CAP=127 rb; eq "setcap missing: one line, the exit code stays" "$RC $(grep -c 'capability of nftban-core is not set' <<< "$OUT")" "0 1"
unset SEL

echo "=== D. arguments, and the caller after a failed verification ==="
call 1.242.0 _do_rollback 1.241.1
[[ $RC -eq 1 && ! -s "$REC" && "$OUT" == *"No changes were made"* ]] && ok "a version argument is still refused" || no "version argument (rc=$RC)"
{ echo 'set -Eeuo pipefail; f() {'; sed -n '/# B2: Auto-rollback/,/# Write failure marker/p' "$LIB/cli/cmd_update.sh"; echo 'echo MARKER; }'; } > "$T/b2.sh"
b2() { # RC of the rollback
    NFTBAN_UPDATE_AUTO_CONTEXT=true WANT="$1" bash -c '
        nft() { echo "table ip nftban"; }
        _do_rollback() { return "$WANT"; }
        source "$1"; f' _ "$T/b2.sh" 2>&1
}
o="$(b2 1)"
[[ "$o" == *MARKER* && "$o" != *restored* && "$o" == *"NOT done"* ]] && ok "a refused rollback is not reported as restored, the failure marker is written" || no "refused rollback: $(tail -n 1 <<< "$o")"
o="$(b2 0)"
[[ "$o" == *MARKER* && "$o" == *"firewall authority restored"* ]] && ok "control: a completed rollback is reported as before" || no "completed rollback: $o"

echo "RESULT: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
