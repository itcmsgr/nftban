#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.3.0 - Update Command Backup Functions
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Backup and rollback functions for update command
#
# meta:name="cmd_update_backup"
# meta:type="cli"
# meta:header="Update Command Backup"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Backup and rollback functions for update command"
# meta:depends="cmd_update.sh,cmd_update_helpers.sh,cmd_update_detection.sh"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# meta:created_date="2026-02-04"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_CLI_UPDATE_BACKUP_LOADED:-}" ]] && return 0
_NFTBAN_CLI_UPDATE_BACKUP_LOADED=1

# =============================================================================
# BACKUP & ROLLBACK
# =============================================================================

# _backups_newest_first — the one order for listing, keeping, deleting and choosing a backup
# (NUL-separated paths). Creation time is the file's modification time: an archive is written once and
# never changed, and the value does not depend on version, timezone or locale. The time in the name
# decides only between equal times.
_backups_newest_first() {
    local rec mtime path stamp
    while IFS= read -r -d '' rec; do
        mtime="${rec%%$'\t'*}"; path="${rec#*$'\t'}"
        stamp="${path%.tar.gz}"; stamp="${stamp: -15}"
        printf '%s\t%s\t%s\0' "$mtime" "$stamp" "$path"
    done < <(LC_ALL=C find "$UPDATE_BACKUP_DIR" -maxdepth 1 -name "nftban-*.tar.gz" -printf '%T@\t%p\0' 2>/dev/null) \
        | LC_ALL=C sort -z -t $'\t' -k1,1nr -k2,2r -k3r | cut -z -f3-
}

# _backup_check PATH — 0 when the archive can be restored. It writes nothing outside these variables:
#   _BACKUP_WHY      why it is usable, or why it is not
# The archive is read to its end (compression checksum, every member), the files that every backup has
# must be in it, and the VERSION file inside must agree with the version in the name.
_backup_check() {
    local path="$1" list name named="" inside member missing=""
    _BACKUP_WHY=""
    if ! list="$(LC_ALL=C tar -tzf "$path" 2>/dev/null)"; then
        _BACKUP_WHY="the archive is damaged or incomplete: it cannot be read to its end"
        return 1
    fi
    list=$'\n'"$list"$'\n'
    for member in usr/lib/nftban/VERSION usr/sbin/nftban etc/nftban/; do
        [[ "$list" == *$'\n'"$member"$'\n'* ]] || missing+=" /$member"
    done
    if [[ -n "$missing" ]]; then
        _BACKUP_WHY="expected files are not in the archive:$missing"
        return 1
    fi
    inside="$(LC_ALL=C tar -xzOf "$path" usr/lib/nftban/VERSION 2>/dev/null | tr -d '[:space:]')" || inside=""
    if [[ ! "$inside" =~ ^v?[0-9]+(\.[0-9]+)+ ]]; then
        _BACKUP_WHY="it has no usable identity: its VERSION file contains no version"
        return 1
    fi
    name="$(basename "$path" .tar.gz)"
    [[ "$name" =~ ^nftban-(v?[0-9].*)-[0-9]{8}-[0-9]{6}$ ]] && named="${BASH_REMATCH[1]}"
    if [[ -z "$named" ]]; then
        _BACKUP_WHY="the archive is complete; it contains NFTBan $inside (its name carries no version to compare)"
        return 0
    fi
    # A package suffix (1.2.3-1, 1.2.3~rc1) is not part of the VERSION file.
    local n="${named#v}" i="${inside#v}"
    if [[ "${n%%[-~+]*}" != "${i%%[-~+]*}" ]]; then
        _BACKUP_WHY="its name says NFTBan $named, but it contains NFTBan $inside"
        return 1
    fi
    _BACKUP_WHY="the archive is complete; it contains NFTBan $inside, as its name says"
    return 0
}

# _require_usable_backup PATH — PATH is the newest backup. 0 when it can be restored: prints which backup
# was chosen and why. Otherwise prints why it is refused, names the newest other backup that is usable,
# and returns 1. It never chooses another backup by itself.
_require_usable_backup() {
    local name when f good="" good_why=""
    name="$(basename "$1" .tar.gz)"
    when="$(date -u -r "$1" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)" || when="time unknown"
    if _backup_check "$1"; then
        _update_log INFO "Chosen backup: $name"
        _update_log INFO "Reason: it is the newest one ($when) and it passed the check: $_BACKUP_WHY"
        return 0
    fi
    _update_log ERROR "The newest backup cannot be used: $name ($when)"
    _update_log ERROR "Reason: $_BACKUP_WHY"
    _update_log ERROR "Nothing was restored from it."

    local -a unusable=("$1")
    while IFS= read -r -d '' f; do
        [[ "$f" == "$1" ]] && continue
        if _backup_check "$f"; then good="$f"; good_why="$_BACKUP_WHY"; break; fi
        unusable+=("$f")
    done < <(_backups_newest_first)
    if [[ -z "$good" ]]; then
        _update_log INFO "No other usable backup was found. To install a published version, also an older one: nftban update github <version> --force"
        return 1
    fi
    _update_log INFO "Newest usable backup: $(basename "$good" .tar.gz) ($good_why)"
    _update_log INFO "To restore that one, set the unusable file aside and run the rollback again:"
    for f in "${unusable[@]}"; do
        _update_log INFO "  mv '$f' '$f.unusable'"
    done
    _update_log INFO "  nftban rollback"
    return 1
}

# _install_consistent — do the package record and the program files name the same version, and is the
# package configured? 0 yes; 1 no (_IC_WHY says what differs); 2 no NFTBan package (source install).
# Sets _IC_MGR (dpkg|rpm), _IC_RECORD, _IC_FILES, _IC_STATUS. It changes nothing.
_install_consistent() {
    local q=""
    _IC_MGR=""; _IC_RECORD=""; _IC_FILES=""; _IC_STATUS=""; _IC_WHY=""
    if command -v dpkg-query &>/dev/null && q="$(dpkg-query -W -f='${db:Status-Abbrev}|${Version}' nftban-core 2>/dev/null)" \
        && [[ "$q" == [a-z][A-Za-z]*"|"?* && "${q:1:1}" != [cn] ]]; then
        _IC_MGR=dpkg; _IC_STATUS="${q%%|*}"; _IC_STATUS="${_IC_STATUS//[[:space:]]/}"; _IC_RECORD="${q#*|}"
    elif command -v rpm &>/dev/null && q="$(rpm -q --qf '%{VERSION}\n' nftban-core 2>/dev/null)"; then
        _IC_MGR=rpm; _IC_STATUS=ii; _IC_RECORD="${q%%$'\n'*}"
    else
        return 2
    fi
    _IC_RECORD="${_IC_RECORD#*:}"; _IC_RECORD="${_IC_RECORD#v}"; _IC_RECORD="${_IC_RECORD%%[-~+]*}"
    if [[ -r /usr/lib/nftban/VERSION ]]; then
        IFS= read -r _IC_FILES < /usr/lib/nftban/VERSION || true
        _IC_FILES="${_IC_FILES//[[:space:]]/}"; _IC_FILES="${_IC_FILES#v}"; _IC_FILES="${_IC_FILES%%[-~+]*}"
    fi
    if [[ -z "$_IC_FILES" ]]; then
        _IC_WHY="the version of the program files cannot be read; the package database says NFTBan $_IC_RECORD"
        return 1
    elif [[ "$_IC_FILES" != "$_IC_RECORD" ]]; then
        _IC_WHY="the program files are NFTBan $_IC_FILES, but the package database says $_IC_RECORD"
        return 1
    elif [[ "$_IC_STATUS" != [ih]i ]]; then
        _IC_WHY="the package NFTBan $_IC_RECORD is not fully configured (dpkg status: $_IC_STATUS)"
        return 1
    fi
    return 0
}

# _install_package_step VERSION — the one command that works in every mixed state.
_install_package_step() {
    if [[ "$_IC_MGR" == rpm ]]; then
        printf 'rpm -Uvh --replacepkgs --oldpackage <the nftban %s .rpm file>' "$1"
    else
        printf 'dpkg -i <the nftban %s .deb file>' "$1"
    fi
}

# _backup_skip_reason — prints why a backup of the present files would not be a good one, and returns 0.
# Without this a second try after a failed update saved the failed version as the newest backup, and a
# further try could delete the last good one.
_backup_skip_reason() {
    local rc=0 state=""
    _install_consistent || rc=$?
    if [[ $rc -eq 1 ]]; then printf '%s' "$_IC_WHY"; return 0; fi
    [[ $rc -eq 0 ]] || return 1
    state="$(sed -n 's/^INSTALL_STATE=//p' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" 2>/dev/null | tail -n 1)" || state=""
    [[ "$state" == FAILED_* ]] || return 1
    printf 'the installer did not finish NFTBan %s (%s)' "$_IC_FILES" "$state"
}

_create_backup() {
    # The name says which version is in the archive. The package database can name another one, for
    # example after a rollback, which restores files only.
    local current_version=""
    if [[ -r /usr/lib/nftban/VERSION ]]; then
        IFS= read -r current_version < /usr/lib/nftban/VERSION || true
        current_version="${current_version//[[:space:]]/}"
    fi
    [[ "$current_version" =~ ^v?[0-9]+(\.[0-9]+)+[A-Za-z0-9.~+-]*$ ]] || current_version=$(_get_current_version)
    local backup_name
    backup_name="nftban-${current_version}-$(date '+%Y%m%d-%H%M%S')"
    local backup_path="${UPDATE_BACKUP_DIR}/${backup_name}.tar.gz"
    # Written under a name that no reader accepts; it gets its real name only when it is complete.
    local partial_path="${UPDATE_BACKUP_DIR}/.${backup_name}.tar.gz.partial"

    mkdir -p "$UPDATE_BACKUP_DIR" 2>/dev/null || {
        _update_log WARN "Backup failed: Cannot create backup directory $UPDATE_BACKUP_DIR"
        return 1
    }

    _update_log INFO "Creating backup..."

    # Check what directories exist to backup
    local backup_dirs=()
    [[ -d /usr/lib/nftban ]] && backup_dirs+=("usr/lib/nftban")
    [[ -f /usr/sbin/nftban ]] && backup_dirs+=("usr/sbin/nftban")
    [[ -d /etc/nftban ]] && backup_dirs+=("etc/nftban")

    if [[ ${#backup_dirs[@]} -eq 0 ]]; then
        _update_log WARN "Backup failed: No NFTBan directories found to backup"
        return 1
    fi

    # Left by a backup that was interrupted (the update lock is held: no other backup is running).
    rm -f -- "$UPDATE_BACKUP_DIR"/.nftban-*.tar.gz.partial 2>/dev/null || true

    local tar_output
    if tar_output=$(tar -czf "$partial_path" -C / "${backup_dirs[@]}" 2>&1) \
        && tar_output=$(mv -f -- "$partial_path" "$backup_path" 2>&1); then
        _update_log OK "Backup: $backup_name"

        # Cleanup old backups
        local count=0
        while IFS= read -r -d '' old_backup; do
            count=$((count + 1))
            if [[ $count -gt $NFTBAN_UPDATE_BACKUP_COUNT ]]; then
                rm -f "$old_backup"
            fi
        done < <(_backups_newest_first)

        return 0
    else
        rm -f -- "$partial_path" 2>/dev/null || true
        _update_log WARN "Backup failed: ${tar_output:-tar command failed}"
        return 1
    fi
}

_rollback_help() {
    cat <<'ROLLBACK_HELP'
nftban rollback — restore the most recent backup snapshot

Usage:
    nftban rollback              Restore the most recent backup (no question is asked)
    nftban rollback list         List the backups; changes nothing (also: --list, status)
    nftban rollback help         Show this help text (also: --help, -h)

Any other argument is refused and nothing is changed. A version cannot be
chosen: only the most recent backup is restored.

Backups are stored under:
    /var/lib/nftban/update-backups/

Notes:
  * Running 'nftban rollback' with no arguments will replace the current
    installation with the most recent backup snapshot. This is a destructive
    operation — there is no undo.
  * Use 'nftban rollback list' first: the backup marked [1] is restored. The
    order is by creation time, newest first, whatever the version is.
  * The backup is checked before the first file is changed: it must be readable
    to its end, contain the expected files, and contain the version that its
    name says. The chosen backup and the reason are printed. If the check fails,
    nothing is changed, the exit code is 1, and the newest usable backup is
    named. Another backup is never chosen automatically.
  * It restores files, not the package record. When the two then name different
    versions, the output says so and names the command that finishes it. The
    exit code is then 3.
  * To install a published version instead, also an older one:
    nftban update github <version> --force
ROLLBACK_HELP
    return 0
}

# _rollback_restore_attributes — what the archive does not hold (v1.242, QA3-085): the SELinux types of the
# restored files, and the capability of nftban-core. Without them nftables.service and nftband can fail at
# the next start. Call it before the immutable flags are back. It never changes the result of the rollback.
#   _RB_LABELS       1 when the types are still wrong afterwards (or could not be checked)
_rollback_restore_attributes() {
    local -a paths=(/usr/sbin/nftban /usr/lib/nftban /etc/nftban)
    local core=/usr/lib/nftban/bin/nftban-core left=""
    _RB_LABELS=0
    if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
        declare -F nftban_exec_stdio_only >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_writers.sh" 2>/dev/null || true
        # No -F: a type that the administrator chose stays.
        nftban_exec_stdio_only restorecon -R "${paths[@]}" >/dev/null 2>&1 || true
        # The result is read back, not taken from the exit code.
        left=$(nftban_exec_stdio_only restorecon -R -n -v "${paths[@]}" 2>/dev/null) || _RB_LABELS=1
        [[ "$left" != *"Would relabel"* ]] || _RB_LABELS=1
    fi
    if [[ -f "$core" ]]; then
        setcap cap_net_admin+ep "$core" >/dev/null 2>&1 \
            || _update_log WARN "The capability of nftban-core is not set again; installing the package of this version sets it"
    fi
    return 0
}

# _rollback_labels_warning [LINE] — the one line for labels that are still wrong; LINE is what repairs them
# when the caller prints no line of its own.
_rollback_labels_warning() {
    [[ "${_RB_LABELS:-0}" -eq 1 ]] || return 0
    _update_log WARN "The SELinux labels of the restored files are not right: do not restart the server before you have typed the line below"
    [[ $# -eq 0 ]] || _update_log INFO "$1"
}

_do_rollback() {
    # v1.139.2 hotfix: parse --help|-h|help before doing ANYTHING destructive.
    # The CLI dispatcher historically passed "$@" through unparsed, so
    # `nftban rollback --help` invoked a real rollback. Guard every entry to
    # _do_rollback at the source so all four dispatch sites (top-level rollback
    # alias + the three update sub-modes github/git/local) are covered with a
    # single fix, even if a future caller is added.
    local arg
    for arg in "$@"; do
        case "$arg" in
            -h|--help|help)
                _rollback_help
                return 0
                ;;
        esac
    done

    # v1.241 (owner 2026-12-22): only the bare command restores. Every other argument was ignored,
    # so 'nftban rollback --list' (a registry example) restored the latest backup over /.
    case "$#:${1:-}" in
        0:) ;;
        1:list|1:--list|1:status)
            _list_backups || return $?
            return 0
            ;;
        *)
            local bad="$1"
            case "$bad" in list|--list|status) bad="$2" ;; esac
            echo "ERROR: unexpected argument for 'nftban rollback': '$bad'" >&2
            echo "No changes were made." >&2
            echo "  List the backups:            nftban rollback list" >&2
            echo "  Restore the latest backup:   nftban rollback" >&2
            echo "  Install a published version: nftban update github <version> --force" >&2
            return 1
            ;;
    esac

    _update_log INFO "Looking for backups..."

    if [[ ! -d "$UPDATE_BACKUP_DIR" ]]; then
        _update_log ERROR "No backup directory found"
        return 1
    fi

    # Find latest backup
    local latest_backup=""
    while IFS= read -r -d '' f; do
        latest_backup="$f"
        break
    done < <(_backups_newest_first)

    if [[ -z "$latest_backup" ]]; then
        _update_log ERROR "No backups found"
        return 1
    fi

    # Before anything is changed (package state, flags, files).
    _require_usable_backup "$latest_backup" || return 1

    _update_log INFO "Rolling back to: $(basename "$latest_backup" .tar.gz)"

    # Fix broken dpkg state before rollback (interrupted installs leave dpkg broken)
    _fix_broken_dpkg || {
        _update_log WARN "Could not fully repair dpkg state, attempting rollback anyway"
    }

    # v1.234: refuse on restrictions NFTBan does not own (checked over the
    # backup's own file list); unlock only NFTBan-owned +i, restore it after.
    _remove_immutable_flags "$latest_backup" || return 1

    local _relabel="As root: restorecon -R /usr/sbin/nftban /usr/lib/nftban /etc/nftban"
    if tar -xzf "$latest_backup" -C / 2>&1; then
        _rollback_restore_attributes
        _restore_owned_immutable_flags || true

        # After file rollback, fix dpkg database if this was a deb install
        if command -v dpkg &>/dev/null; then
            local pkg_status
            pkg_status=$(dpkg -l nftban 2>/dev/null | tail -1 | awk '{print $1}') || true
            if [[ -n "$pkg_status" ]] && [[ "$pkg_status" != "ii" ]]; then
                _update_log INFO "Repairing dpkg package database after rollback..."
                dpkg --force-confdef --force-confold --configure -a 2>&1 | while read -r line; do echo "    $line"; done || true
            fi
        fi

        # A rollback restores files, not the package record: say what is true for both.
        local _rc=0
        _install_consistent || _rc=$?
        if [[ $_rc -eq 1 && -z "$_IC_FILES" ]]; then
            _rollback_labels_warning "$_relabel"
            _update_log ERROR "Rollback failed: $_IC_WHY"
            return 1
        elif [[ $_rc -eq 1 ]]; then
            _update_log OK "The files of NFTBan $_IC_FILES are restored from the backup"
            _update_log WARN "Not finished: $_IC_WHY"
            _rollback_labels_warning
            _update_log INFO "To finish, install the package of that version: $(_install_package_step "$_IC_FILES")"
            return 3   # restored, but one step is left for the operator
        else
            _rollback_labels_warning "$_relabel"
            _update_log OK "Rollback successful"
        fi
        return 0
    else
        _rollback_restore_attributes
        _restore_owned_immutable_flags || true
        _rollback_labels_warning "$_relabel"
        _update_log ERROR "Rollback failed"
        return 1
    fi
}

_list_backups() {
    echo ""
    echo "Available backups:"
    echo ""

    if [[ ! -d "$UPDATE_BACKUP_DIR" ]]; then
        echo "  No backups found"
        return 1
    fi

    local count=0
    while IFS= read -r -d '' backup; do
        count=$((count + 1))
        local name size
        name=$(basename "$backup" .tar.gz)
        size=$(du -h "$backup" | cut -f1)
        echo "  [$count] $name ($size)"
    done < <(_backups_newest_first)

    if [[ $count -eq 0 ]]; then
        echo "  No backups found"
        return 1
    fi

    echo ""
    return 0
}

