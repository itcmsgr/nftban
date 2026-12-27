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
# meta:description="v1.242. One way to append to a log in a directory of the service account (/var/log/nftban). Only a regular file is written, at its own name (O_NOFOLLOW), without waiting (O_NONBLOCK); everything else is refused. A refused or failed write never ends the caller: the functions return 0 and put one line in the journal, without the content. Owner and mode of an existing log stay; a new log gets its mode from the umask of the caller. Changes no shell options: safe to source from any script."
# meta:input="log file, text or stdin"
# meta:output="appended lines"
# meta:depends="bash,dd,cat,tee,logger"
# meta:inventory.files=""
# meta:inventory.binaries="dd,cat,tee,logger"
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

# No load mark: a mark set by an older copy would hide a function that it did not have (nft_writers.sh).
declare -F nftban_log_line nftban_log_append nftban_log_tee _nftban_log_reason _nftban_log_refused >/dev/null 2>&1 && return 0

# _nftban_log_reason FILE: why FILE is no log to write to; empty when it is a regular file or absent.
_nftban_log_reason() {
    if [[ -L "$1" ]]; then printf 'is a link'
    elif [[ -e "$1" && ! -f "$1" ]]; then printf 'is not a regular file'
    fi
}

# _nftban_log_refused FILE REASON: one journal line for each run and file.
_nftban_log_refused() {
    case "|${_NFTBAN_LOG_REFUSED:-}|" in *"|$1|"*) return 0 ;; esac
    _NFTBAN_LOG_REFUSED="${_NFTBAN_LOG_REFUSED:-}|$1"
    logger -t nftban -p daemon.warning -- "log not written: $1 ($2)" >/dev/null 2>&1 || true
    return 0
}

nftban_log_line() {
    local _nll_why
    NFTBAN_LOG_WRITTEN=0
    _nll_why="$(_nftban_log_reason "$1")"
    if [[ -z "$_nll_why" ]]; then
        if { printf '%s\n' "${2-}" | dd of="$1" bs=64k oflag=append,nofollow,nonblock conv=notrunc status=none; } 2>/dev/null; then
            # shellcheck disable=SC2034  # read by callers
            NFTBAN_LOG_WRITTEN=1
            return 0
        fi
        _nll_why="cannot be opened or written"
    fi
    _nftban_log_refused "$1" "$_nll_why"
}

nftban_log_append() {
    local _nla_why
    _nla_why="$(_nftban_log_reason "$1")"
    if [[ -z "$_nla_why" ]]; then
        dd of="$1" bs=64k oflag=append,nofollow,nonblock conv=notrunc status=none 2>/dev/null && return 0
        _nla_why="cannot be opened or written"
    fi
    cat >/dev/null 2>&1 || true
    _nftban_log_refused "$1" "$_nla_why"
}

nftban_log_tee() {
    tee >(nftban_log_append "$1" >/dev/null) || true
    wait "$!" 2>/dev/null || true
    return 0
}

export -f _nftban_log_reason _nftban_log_refused nftban_log_line nftban_log_append nftban_log_tee
