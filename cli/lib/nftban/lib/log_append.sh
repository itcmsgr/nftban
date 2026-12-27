#!/usr/bin/env bash
# =============================================================================
# NFTBan - append to a log file
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="log_append"
# meta:type="lib"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. One way to append to a log in a directory of the service account (/var/log/nftban). Only a regular file is written, at its own name (O_NOFOLLOW), without waiting (O_NONBLOCK); everything else is refused. A refused or failed write never ends the caller: the functions return 0 and put one line in the journal, without the content. Owner and mode of an existing log stay; a new log gets its mode from the umask of the caller, or when root makes it the owner nftban and 0644 (0640 outside the nftban folders). Changes no shell options: safe to source from any script."
# meta:input="log file, text or stdin"
# meta:output="appended lines"
# meta:depends="bash,dd,cat,tee,tail,wc,mv,rm,mkdir,pwd,stat,chown,chgrp,chmod,logger"
# meta:inventory.files=""
# meta:inventory.binaries="dd,cat,tee,tail,wc,mv,rm,mkdir,pwd,stat,chown,chgrp,chmod,logger"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
#   nftban_log_line FILE TEXT     one entry, one write. NFTBAN_LOG_WRITTEN is 1 when it was written, else 0.
#   ... | nftban_log_append FILE  a batch. Reads its input to the end in every case, so the program in front
#                                 never dies of a closed pipe; with pipefail its exit code is the result.
#   ... | nftban_log_tee FILE     the same, and the input also goes to stdout.

#   nftban_log_keep FILE LINES    shorten a log to its last LINES lines (in the same file: owner and mode stay).
#   nftban_log_read FILE          the content on stdout; status 1 when it is absent, no regular file or a link.
# Folders of the service account can be exchanged as a whole, so every function first enters the folder:
#   nftban_enter_dir DIR [create] see below. nftban_put_line (nft_writers.sh) uses it for state files.
#   nftban_make_dir DIR           mkdir -p that follows no link below the first nftban* folder.
#   nftban_root_dir DIR [NAME]    for records of root: DIR (and DIR/NAME) exist and only root can write there.

# No load mark: a mark set by an older copy would hide a function that it did not have (nft_writers.sh).
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_log_keep nftban_log_read nftban_enter_dir nftban_make_dir \
    nftban_root_dir _nftban_only_root _nftban_above_ok _nftban_log_to _nftban_log_refused >/dev/null 2>&1 && return 0

# nftban_enter_dir DIR [create]: cd into DIR. Call it in a subshell: it changes the working directory.
# From the first nftban* folder downwards no link is followed: the real path of the folder that was entered
# must be the real path above that first folder plus the names. The caller then works on ./name, so an
# exchange of the folder afterwards has no effect. The first nftban* folder itself may be a link (log on
# another disk) when the service account cannot write in the folder above it (_nftban_above_ok).
# A path without an nftban* folder (own log folder of the administrator) is entered as it is: KNOWN LIMIT.
# With "create" missing folders are made one level at a time, each in a folder that was compared before. Made
# by root they get the owner nftban:nftban, set on the entered folder, so that the service account can use them.
# Status: 0 entered, 1 absent or not permitted, 2 refused (a link, or ..).
# _nftban_above_ok: the service account cannot exchange a name in the current folder. The owner is root or
# the caller, others cannot write, and a group that can write is none of nftban's (Ubuntu: root:syslog 775).
_nftban_above_ok() {
    local u g m ids
    IFS=' ' read -r u g m <<< "$(stat -c '%u %g %A' . 2>/dev/null)"
    [[ "$u" == 0 || "$u" == "$EUID" ]] && [[ ${#m} -ge 10 && "${m:8:1}" != w ]] || return 1
    [[ "${m:5:1}" == w ]] || return 0
    ids="$(id -G nftban 2>/dev/null)" && [[ -n "$ids" && " $ids " != *" $g "* ]]
}

nftban_enter_dir() {
    local dir="$1" above rest part want deep=0 made
    local -a parts=()
    if [[ "$dir" != /* || "$dir/" != */nftban*/* ]]; then
        [[ "${2:-}" != create || -d "$dir" ]] || mkdir -p -- "$dir" 2>/dev/null || return 1
        [[ "$dir" == /* ]] || dir="./$dir"
        cd -P -- "$dir" 2>/dev/null || return 1
        return 0
    fi
    [[ "$dir/" != */../* ]] || return 2
    rest="nftban${dir#*/nftban}"; above="${dir%"/$rest"}"; above="${above:-/}"
    [[ "${2:-}" != create || -d "$above" ]] || mkdir -p -- "$above" 2>/dev/null || return 1
    cd -P -- "$above" 2>/dev/null || return 1
    IFS=/ read -r -a parts <<< "$rest"
    [[ ${#parts[@]} -eq 1 ]] || deep=1
    if [[ -L "./${parts[0]}" ]]; then
        _nftban_above_ok || return 2
        cd -P -- "./${parts[0]}" 2>/dev/null || return 1
        parts=("${parts[@]:1}")
    fi
    # directly in the first folder: nothing below it to compare, no extra process
    [[ $deep -eq 0 ]] || { want="$(/bin/pwd -P)" && [[ "$want" == /* ]]; } || return 2
    for part in "${parts[@]}"; do
        [[ -n "$part" && "$part" != . ]] || continue
        made=0
        if [[ "${2:-}" == create && ! -e "./$part" && ! -L "./$part" ]]; then
            if mkdir -m 0750 -- "./$part" 2>/dev/null; then made=1; else [[ -d "./$part" ]] || return 1; fi
        fi
        [[ ! -L "./$part" ]] || return 2
        cd -P -- "./$part" 2>/dev/null || return 1
        [[ $deep -eq 1 ]] || continue
        want="${want%/}/$part"
        if [[ "${2:-}" == create ]]; then
            [[ "$(/bin/pwd -P)" == "$want" ]] || return 2
            [[ $made -eq 0 || $EUID -ne 0 ]] || chown -h nftban:nftban . 2>/dev/null || true
        fi
    done
    [[ $deep -eq 0 || "$(/bin/pwd -P)" == "$want" ]] || return 2
}

nftban_make_dir() ( [[ -d "$1" && ! -L "$1" && "$1" != */nftban*/* ]] || nftban_enter_dir "$1" create )

# nftban_root_dir DIR [NAME]: make DIR and DIR/NAME (2750, group nftban: it reads) when they are missing.
# Status 0 only when each is a real folder and nobody but root (or the caller) can write in it or in the
# folder above it. Else the caller writes no record there. A folder that exists is not changed.
_nftban_only_root() {
    local u m
    IFS=' ' read -r u m <<< "$(stat -c '%u %A' "$1" 2>/dev/null)"
    [[ "$u" == 0 || "$u" == "$EUID" ]] && [[ ${#m} -ge 10 && "${m:5:1}" != w && "${m:8:1}" != w ]]
}
nftban_root_dir() {
    local d
    [[ -d "${1%/*}" ]] || mkdir -p -- "${1%/*}" 2>/dev/null || return 1
    _nftban_only_root "${1%/*}/." || return 1
    for d in "$1" "$1${2:+/$2}"; do
        if [[ ! -e "$d" && ! -L "$d" ]]; then
            mkdir -m 0750 -- "$d" 2>/dev/null || return 1
            { chgrp nftban "$d" || true; chmod 2750 "$d" || true; } 2>/dev/null
        fi
        [[ -d "$d" && ! -L "$d" ]] && _nftban_only_root "$d" || return 1
    done
}

# _nftban_log_refused FILE STATUS: one journal line for each run and file.
_nftban_log_refused() {
    local _nlr_why="cannot be opened or written"
    case "|${_NFTBAN_LOG_REFUSED:-}|" in *"|$1|"*) return 0 ;; esac
    _NFTBAN_LOG_REFUSED="${_NFTBAN_LOG_REFUSED:-}|$1"
    case "$2" in
        2) _nlr_why="is a link" ;;
        3) _nlr_why="is not a regular file" ;;
        4) _nlr_why="the folder does not exist or cannot be entered" ;;
        5) _nlr_why="a folder in this path is a link; a real folder is required" ;;
    esac
    logger -t nftban -p daemon.warning -- "log not written: $1 ($_nlr_why)" >/dev/null 2>&1 || true
    return 0
}

# ... | _nftban_log_to FILE: append stdin. Status: 0 written, else the numbers above (1 = cannot be opened).
_nftban_log_to() (
    # local also in this subshell: a caller may have a variable n or d with another type (local -i n).
    local d=. n="${1##*/}" rc=0 new=0
    [[ "$1" != */* ]] || d="${1%/*}"
    nftban_enter_dir "${d:-/}" || rc=$?
    case $rc in 0) ;; 2) exit 5 ;; *) exit 4 ;; esac
    [[ ! -L "./$n" ]] || exit 2
    [[ ! -e "./$n" || -f "./$n" ]] || exit 3
    # A new log made by root: readers and later writers run as nftban, so it is theirs (readable where the
    # process may not change the owner). The nftban log folders are 0750, so 0644 opens it to nobody else;
    # in an own folder of the administrator it is 0640.
    if [[ $EUID -eq 0 && ! -e "./$n" ]]; then new=1; umask 022; [[ "$1" == */nftban*/* ]] || umask 027; fi
    dd of="./$n" bs=64k oflag=append,nofollow,nonblock conv=notrunc status=none 2>/dev/null || exit 1
    [[ $new -eq 0 ]] || chown -h nftban:nftban "./$n" 2>/dev/null || true
)

nftban_log_line() {
    local _nll_rc=0
    NFTBAN_LOG_WRITTEN=0
    { printf '%s\n' "${2-}" 2>/dev/null || true; } | _nftban_log_to "$1" || _nll_rc=$?
    if [[ $_nll_rc -eq 0 ]]; then
        # shellcheck disable=SC2034  # read by callers
        NFTBAN_LOG_WRITTEN=1
        return 0
    fi
    _nftban_log_refused "$1" "$_nll_rc"
}

nftban_log_append() {
    local _nla_rc=0
    _nftban_log_to "$1" || _nla_rc=$?
    [[ $_nla_rc -ne 0 ]] || return 0
    cat >/dev/null 2>&1 || true
    _nftban_log_refused "$1" "$_nla_rc"
}

nftban_log_keep() {
    local d=. n="${1##*/}" l
    (
        [[ "$1" != */* ]] || d="${1%/*}"
        nftban_enter_dir "${d:-/}" || exit 0
        [[ -f "./$n" && ! -L "./$n" ]] || exit 0
        { l="$(dd if="./$n" bs=64k iflag=nofollow,nonblock status=none | wc -l)"; } 2>/dev/null || exit 0
        [[ "$l" -gt "$2" ]] || exit 0
        { l="$(dd if="./$n" bs=64k iflag=nofollow,nonblock status=none | tail -n "$2")"; } 2>/dev/null || exit 0
        [[ -n "$l" ]] || exit 0
        # Not a new file with rename: it would belong to root, and the maintenance unit may not give it back.
        printf '%s\n' "$l" | dd of="./$n" bs=64k oflag=nofollow,nonblock status=none 2>/dev/null
    ) || true
    return 0
}

# nftban_log_read FILE: the content on stdout. Status 1 and no output when the file is absent, is not a regular
# file, or when it or a folder of its path (see nftban_enter_dir) is a link: root copies parts of a log into records.
nftban_log_read() (
    local d=. n="${1##*/}"
    [[ "$1" != */* ]] || d="${1%/*}"
    nftban_enter_dir "${d:-/}" || exit 1
    [[ -f "./$n" && ! -L "./$n" ]] || exit 1
    dd if="./$n" bs=64k iflag=nofollow,nonblock status=none 2>/dev/null || exit 1
)

nftban_log_tee() {
    tee >(nftban_log_append "$1" >/dev/null) || true
    wait "$!" 2>/dev/null || true
    return 0
}

export -f nftban_root_dir _nftban_only_root _nftban_above_ok nftban_enter_dir nftban_make_dir _nftban_log_to _nftban_log_refused nftban_log_line nftban_log_append nftban_log_tee nftban_log_keep nftban_log_read
