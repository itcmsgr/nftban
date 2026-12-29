#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: update_repair_truth_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_repair_truth_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-26"
# meta:description="Owner 2026-12-26: nftban update repair put an old backup over a new package, also on a healthy host. Runs the REAL repair, backup-skip and rollback functions in a temporary root with a package manager that keeps a state: repair changes no program file in any case, never removes the dpkg lock files, stops when dpkg is busy, takes the last package state and not the first failure, names other broken packages as a warning, and reports success only when the package is configured and record and files name one version; no backup is made of a mixed or failed installation; a rollback says what the package record still names."
# meta:input="repository files (read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,awk,find,grep,mktemp,sed,sha256sum,sort,stat,tar"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_backup.sh"
# meta:inventory.binaries="bash,awk,find,grep,mktemp,sed,sha256sum,sort,stat,tar"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_repair_truth_v1242_test"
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
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1${2:+ :: $2}"; }
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
R="$T/root"; B="$T/data/update-backups"; S="$T/st"
mkdir -p "$T/lib/cli" "$T/etc" "$T/log" "$T/run" "$S" "$T/data/state"
for f in "$LIB"/*; do [[ "${f##*/}" == cli ]] || ln -s "$f" "$T/lib/"; done
for f in "$LIB"/cli/*; do
    case "${f##*/}" in cmd_update.sh|cmd_update_backup.sh) ;; *) ln -s "$f" "$T/lib/cli/" ;; esac
done
for f in cmd_update.sh cmd_update_backup.sh; do
    sed -e "s# -C / # -C $R #g" -e "s# /usr/lib/nftban/VERSION# $R/usr/lib/nftban/VERSION#g" -e "s#/var/lib/dpkg/#$R/var/lib/dpkg/#g" \
        -e "s#\(-[df] \)/\(usr/lib/nftban\|usr/sbin/nftban\|etc/nftban\) #\1$R/\2 #g" \
        -e 's#\$EUID -ne 0#0 -ne 0#g' "$LIB/cli/$f" > "$T/lib/cli/$f"
done
if grep -nE 'tar .*-C /( |$)|rm .* /var/lib/dpkg' "$T"/lib/cli/cmd_update.sh "$T"/lib/cli/cmd_update_backup.sh; then
    echo "NOT_EXECUTED: the subject is not confined to the sandbox" >&2; exit 2
fi

# The package manager: $S/pkg = "STATUS|VERSION"; each configure run takes the next line of $S/plan
# ("EXIT STATUS"); $S/other = another package that is broken.
cat > "$T/pm.sh" <<'PM'
dpkg-query() {
    [[ "$MGR" == dpkg ]] || return 1
    case "$*" in
        *nftban-core*) cat "$S/pkg" ;;
        *) printf '%s|nftban-core\n' "$(cut -d'|' -f1 "$S/pkg")"; [[ ! -s "$S/other" ]] || cat "$S/other" ;;
    esac
}
dpkg() {
    case "$*" in
        *--configure*)
            echo configure >> "$S/calls"
            local rc st; IFS=' ' read -r rc st < "$S/plan" || return 0
            sed -i 1d "$S/plan"
            printf '%s |%s\n' "$st" "$(cut -d'|' -f2 "$S/pkg")" > "$S/pkg"
            return "$rc" ;;
        *--audit*) [[ "$(cut -c1-2 "$S/pkg")" == ii && ! -s "$S/other" ]] || echo "broken packages" ;;
        *) return 1 ;;
    esac
}
rpm() { [[ "$MGR" == rpm && "$*" == *nftban-core* ]] && cut -d'|' -f2 "$S/pkg"; }
[[ "$MGR" == dpkg ]] || unset -f dpkg dpkg-query
command() { if [[ "$MGR" != dpkg && "$*" == *dpkg* ]]; then return 1; fi; builtin command "$@"; }
_remove_immutable_flags() { echo unlock >> "$S/calls"; }
_restore_owned_immutable_flags() { return "${RELOCK:-0}"; }
_update_repair_summary() { echo "SUMMARY flag=$1"; return "$1"; }
PM
call() {
    : > "$S/calls"
    # shellcheck disable=SC2097,SC2098  # S is set before; it is passed on under the same name
    OUT="$(NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_LOG_DIR="$T/log" \
        NFTBAN_RUN_DIR="$T/run" NFTBAN_WRITERS_DIR="$T/run" NFTBAN_NO_BANNER=1 NFTBAN_PROC_LOCKS="$S/locks" S="$S" MGR="${MGR:-dpkg}" \
        PM="$T/pm.sh" bash -c '
            source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" || exit 99
            source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" || exit 99
            source "$PM"
            "$@"' _ "$@" 2>&1 </dev/null)"
    RC=$?
}
files() { # VERSION : the installed program files
    rm -rf "$R"; mkdir -p "$R/usr/lib/nftban" "$R/usr/sbin" "$R/etc/nftban" "$R/var/lib/dpkg"
    echo "$1" > "$R/usr/lib/nftban/VERSION"; echo "$1" > "$R/usr/sbin/nftban"; echo "$1" > "$R/etc/nftban/a.conf"
    : > "$R/var/lib/dpkg/lock-frontend"; : > "$R/var/lib/dpkg/lock"
}
state() { (cd "$R" && find . -type f -exec stat -c '%n %i' {} + -exec sha256sum {} + | LC_ALL=C sort); }
fresh() { # FILES_VERSION PACKAGE_STATUS PACKAGE_VERSION [PLAN]
    rm -rf "$B"; mkdir -p "$B"; : > "$S/other"; : > "$S/locks"; : > "$S/plan"; rm -f "$T/data/state/install_state"
    files 1.241.1; tar -czf "$B/nftban-1.241.1-20261201-100000.tar.gz" -C "$R" usr/lib/nftban usr/sbin/nftban etc/nftban
    files "$1"; printf '%s |%s-1\n' "$2" "$3" > "$S/pkg"
    [[ -z "${4:-}" ]] || printf '%b\n' "$4" > "$S/plan"
    BEFORE="$(state)"
}
kept() { [[ "$(state)" == "$BEFORE" ]]; }

echo "=== R. repair ==="
fresh 1.242.0 ii 1.242.0; call _cmd_update_repair
{ [[ $RC -eq 0 && "$OUT" == *SUMMARY* ]] && kept; } && ok "healthy host: nothing to do, success" || no "healthy host" "rc=$RC $OUT"
fresh 1.242.0 ii 1.242.0; export RELOCK=1; call _cmd_update_repair; unset RELOCK
[[ $RC -ne 0 && "$OUT" == *"SUMMARY flag=1"* ]] && ok "a flag that was not set again: the summary runs, no success" || no "flag not set again" "rc=$RC $OUT"
fresh 1.242.0 iF 1.242.0 "0 ii"; call _cmd_update_repair
{ [[ $RC -eq 0 ]] && kept; } && ok "open package step: finished, success" || no "open step" "rc=$RC $OUT"
fresh 1.242.0 iF 1.242.0 "1 iF\n0 ii"; call _cmd_update_repair
{ [[ $RC -eq 0 && "$OUT" == *SUMMARY* ]] && kept; } && ok "the first try fails, the second one succeeds: success, no old file" || no "second try" "rc=$RC $OUT"
fresh 1.242.0 ii 1.242.0 "1 ii\n1 ii"; echo "iF |some-other-package" > "$S/other"; call _cmd_update_repair
{ [[ $RC -eq 0 && "$OUT" == *"Other packages"*"some-other-package"* ]] && kept; } && ok "only another package is broken: a warning, NFTBan is not touched" || no "other package" "rc=$RC $OUT"
fresh 1.242.0 iF 1.242.0 "1 iF\n1 iF"; echo "RECOVERY_CLASS=REPAIR" > "$T/data/state/install_state"; call _cmd_update_repair
{ [[ $RC -ne 0 && "$OUT" != *SUMMARY* && "$OUT" == *"1. /usr/lib/nftban/bin/nftban-installer --repair"*"2. dpkg --configure -a"* && "$OUT" == *"No backup was restored"* ]] && kept; } \
    && ok "it stays broken: fails, prints the two steps, restores nothing" || no "stays broken" "rc=$RC $OUT"
fresh 1.242.0 iF 1.242.0 "1 iF\n1 iF"; echo "RECOVERY_CLASS=RETRY_FULL_TRANSACTION" > "$T/data/state/install_state"; call _cmd_update_repair
[[ $RC -ne 0 && "$OUT" != *"installer --repair"* && "$OUT" == *"dpkg --configure -a"* ]] && ok "a state that refuses --repair: only dpkg --configure -a is named" || no "other class" "rc=$RC $OUT"
for st in ii iF; do
    fresh 1.241.1 "$st" 1.242.0; call _cmd_update_repair
    { [[ $RC -ne 0 && "$OUT" != *SUMMARY* && "$OUT" == *"1.241.1"*"1.242.0"* && "$OUT" == *"dpkg -i <the nftban 1.242.0 .deb file>"* ]] && kept; } \
        && ok "old files under a new record ($st): fails and names the step" || no "mixed $st" "rc=$RC $OUT"
done
for l in lock-frontend lock; do
    fresh 1.242.0 ii 1.242.0
    printf '1: POSIX  ADVISORY  WRITE %s 08:01:%s 0 EOF\n' "$$" "$(stat -c %i "$R/var/lib/dpkg/$l")" > "$S/locks"; call _cmd_update_repair
    { [[ $RC -ne 0 && "$OUT" == *"busy"*"pid $$"* && ! -s "$S/calls" ]] && kept; } && ok "$l is held: says who, runs nothing" || no "$l held" "rc=$RC $OUT"
done
fresh 1.242.0 ii 1.242.0; printf '1: POSIX  ADVISORY  WRITE 1 08:01:999999999 0 EOF\n' > "$S/locks"; call _cmd_update_repair
[[ $RC -eq 0 ]] && ok "control: a lock on another file does not stop it" || no "foreign lock" "rc=$RC $OUT"
MGR=rpm; fresh 1.242.0 ii 1.242.0; call _cmd_update_repair
{ [[ $RC -eq 0 ]] && kept; } && ok "rpm, record and files agree: success" || no "rpm" "rc=$RC $OUT"
fresh 1.241.1 ii 1.242.0; call _cmd_update_repair
{ [[ $RC -ne 0 && "$OUT" == *"rpm -Uvh --replacepkgs --oldpackage <the nftban 1.242.0 .rpm file>"* ]] && kept; } && ok "rpm, mixed: fails and names the step" || no "rpm mixed" "rc=$RC $OUT"
MGR=dpkg

echo "=== B. no backup of a mixed or failed installation ==="
want() { # RC TEXT NAME
    call _backup_skip_reason
    [[ $RC -eq $1 && "$OUT" == *"$2"* ]] && ok "$3" || no "$3" "rc=$RC $OUT"
}
fresh 1.242.0 ii 1.242.0;  want 1 "" "healthy: a backup is made"
fresh 1.242.0 iF 1.242.0;  want 0 "not fully configured" "failed package step: no backup"
fresh 1.241.1 ii 1.242.0;  want 0 "the program files are NFTBan 1.241.1, but the package database says 1.242.0" "mixed: no backup"
fresh 1.242.0 ii 1.242.0; echo INSTALL_STATE=FAILED_REBUILD > "$T/data/state/install_state"; want 0 "FAILED_REBUILD" "failed installer run: no backup"
fresh 1.242.0 ii 1.242.0; echo INSTALL_STATE=DEGRADED > "$T/data/state/install_state"; want 1 "" "a run that finished with warnings: a backup is made"
fresh 1.242.0 "rc" 1.242.0; want 1 "" "removed package (source install): a backup is made"
caller="$(sed -n '/_update_phase 1 "Backup"/,/# Execute update based on source/p' "$LIB/cli/cmd_update.sh")"
[[ "$caller" == *"_backup_skip_reason"*"elif ! _create_backup"* ]] && ok "the update asks before it makes a backup" || no "caller"

echo "=== K. rollback ==="
fresh 1.241.1 ii 1.241.1; call _do_rollback
[[ $RC -eq 0 && "$OUT" == *"Rollback successful"* ]] && ok "same version: plain success" || no "same version" "rc=$RC $OUT"
fresh 1.242.0 ii 1.242.0; call _do_rollback
[[ $RC -eq 3 && "$OUT" != *"Rollback successful"* && "$OUT" == *"files of NFTBan 1.241.1 are restored"*"Not finished"*"says 1.242.0"*"dpkg -i <the nftban 1.241.1 .deb file>"* ]] \
    && ok "other version: files restored, record named, last step named" || no "other version" "rc=$RC $OUT"
[[ "$(cat "$R/usr/sbin/nftban")" == 1.241.1 ]] && ok "control: the files are really restored" || no "files"
fresh 1.242.0 iF 1.242.0 "1 iF\n1 iF"; call _do_rollback
[[ $RC -eq 3 && "$OUT" != *"Rollback successful"* && "$OUT" == *"Not finished"* ]] && ok "from a failed state: no plain success" || no "failed state" "rc=$RC $OUT"

echo "=== L. automatic update: the mail tells the real result of the rollback ==="
blk="$(sed -n '/_update_log WARN "Attempting auto-rollback/,/^        else$/p' "$LIB/cli/cmd_update.sh" | sed '$d')"
# shellcheck disable=SC2034  # both versions are read by the evaluated block
mail() { ( set -o pipefail; _update_log() { :; }; _update_notify_email() { echo "$4"; }; pre_update_version=1; latest_version=2
    eval "_do_rollback() { echo text; return $1; }; f() { $blk
}"; f ); }
[[ -n "$blk" && "$(mail 0)" == *"rolled back successfully"* ]] && ok "finished" || no "mail finished" "$(mail 0)"
[[ "$(mail 3)" == *"package is not finished"* && "$(mail 3)" != *success* ]] && ok "files only: own text, no success" || no "mail files only" "$(mail 3)"
[[ "$(mail 1)" == *"rollback also failed"* ]] && ok "failed" || no "mail failed" "$(mail 1)"

echo "RESULT: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
