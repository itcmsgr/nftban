#!/usr/bin/env bash
# =============================================================================
# NFTBan - write boundary for nft writes made outside nftband
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_writers"
# meta:type="library"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-23"
# meta:description="v1.236 (design V1236_STAGE2_DESIGN_DRAFT.md §3). The shell side of the inner write boundary /run/nftban-writers/nft_writers.lock (root-owned, fhs-spec). nftband holds it SHARED for each kernel transaction; every nft write made outside the daemon holds it EXCLUSIVE, so it can never land between a firewall replacement's kernel read and its commit, nor inside a daemon transaction. One implementation for the replacement (_fw_atomic_load) and for every direct writer. Changes no shell options: safe to source from any script."
# meta:input="nft arguments"
# meta:output="nft output; rc of nft, or 75 when the boundary was busy (NOT applied)"
# meta:depends="bash,flock,nft"
# meta:inventory.files="/run/nftban-writers/nft_writers.lock, /run/nftban-writers/nft_writers.intent"
# meta:inventory.binaries="flock, nft"
# meta:inventory.env_vars="NFTBAN_WRITERS_DIR, NFTBAN_BOUNDARY_WAIT, NFTBAN_RUN_DIR, TMPDIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

# LOAD-MARK RULE (v1.242, UPDATE-01). A load mark proves that SOME version of a library was loaded,
# not this one: a package update replaces the files under a running process, and a new file then
# asks the old, already marked library for a function it never had. So a library that other files
# load on demand for a function (declare -F f || source lib) skips a second load only when the mark
# is set AND those functions exist. Test: tests/load_mark_replaced_library_v1242_test.sh
[[ -n "${_NFTBAN_NFT_WRITERS_LOADED:-}" ]] \
    && declare -F nftban_root_lock_path nftban_mktemp nftban_mktemp_dir nftban_exec_stdio_only \
        nftban_whitelist_exact_stored nftban_put_line nftban_uint_vars nftban_dec_vars nftban_addr_ok >/dev/null && return 0

# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_enter_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/log_append.sh" || true

# Descriptor of the held lock while this shell is inside a section ("" otherwise). A second load
# in the same process (rule above) must not forget a lock that is held.
[[ -n "${_NFTBAN_NFT_WRITERS_LOADED:-}" ]] || _NFTBAN_WRITERS_FD=""
_NFTBAN_NFT_WRITERS_LOADED=1

# nftban_exec_stdio_only CMD [ARGS...] — run an external command that is NOT an nft
# writer with stdin/stdout/stderr only. The nft locks (nft_operations.lock, this
# boundary, plan/commit-confirm locks) are held through shell descriptors without
# close-on-exec, on purpose for nft children (above). Any other child inherits them
# too; where it changes SELinux domain (restorecon -> setfiles_t, ip -> ifconfig_t)
# the kernel revalidates the inherited descriptor and logs `denied { append }` on
# nftban_var_run_t (FD-LEAK-NFT-OPS-LOCK, v1.241; first fixed for one restorecon in
# v1.240 as _firewall_restorecon_nolock, now shared). The locks stay held by the
# caller; the child closes every descriptor above 2 before exec. Descriptors are
# listed before the loop, so the /proc read itself is not among them.
nftban_exec_stdio_only() {
    local _fd_path _fd
    (
        for _fd_path in /proc/"$BASHPID"/fd/*; do
            _fd="${_fd_path##*/}"
            if [[ "$_fd" =~ ^[0-9]+$ ]] && (( _fd > 2 )); then
                eval "exec ${_fd}>&-" 2>/dev/null || true
            fi
        done
        # A shell function (a test stub, or a wrapper) runs here, in the same clean subshell.
        if declare -F -- "$1" >/dev/null; then "$@"; exit; fi
        exec "$@"
    )
}

# nftban_writers_acquire — enter the boundary EXCLUSIVE. Publishes the intent (new daemon
# sections wait), then waits at most NFTBAN_BOUNDARY_WAIT (default 60 s) for every daemon
# transaction in flight to finish. Returns 0 held, 75 busy / cannot open (NOT held).
# The descriptor is not close-on-exec: children (nft) keep the lock if this shell dies.
# Rules while held: no daemon IPC, no daemon start/restart, no long-lived child.
nftban_writers_acquire() {
    local dir="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}" fd=""
    if [[ -n "$_NFTBAN_WRITERS_FD" ]]; then
        echo "nftban: write boundary already held by this shell (nested acquire refused)" >&2
        return 75
    fi
    # tmpfiles creates it (fhs-spec); the parent (/run, or a test sandbox) exists, so no -p.
    [[ -d "$dir" ]] || mkdir -m 0700 -- "$dir" 2>/dev/null || true
    if ! { exec {fd}>>"$dir/nft_writers.lock"; } 2>/dev/null; then
        echo "nftban: cannot open $dir/nft_writers.lock — nft write NOT applied" >&2
        return 75
    fi
    # v1.240: 0600 (umask 077), as the daemon writes it: the directory is 2710 root:nftban, so a
    # umask-default 0644 intent would be readable by the nftban group. The pid is taken HERE:
    # inside the subshell $BASHPID is the subshell's, and _nftban_writers_drop_intent compares it.
    local _own_pid="$BASHPID"
    ( umask 077; printf 'pid=%s boot=%s\n' "$_own_pid" "$(</proc/sys/kernel/random/boot_id)" \
        > "$dir/nft_writers.intent" ) 2>/dev/null || true
    if ! flock -w "${NFTBAN_BOUNDARY_WAIT:-60}" "$fd"; then
        exec {fd}>&-
        _nftban_writers_drop_intent "$dir"
        echo "nftban: nft writes paused (firewall replacement or daemon transaction) for ${NFTBAN_BOUNDARY_WAIT:-60}s — NOT applied" >&2
        return 75
    fi
    _NFTBAN_WRITERS_FD="$fd"
    return 0
}

# nftban_writers_release — leave the boundary (no-op when not held).
nftban_writers_release() {
    [[ -n "$_NFTBAN_WRITERS_FD" ]] || return 0
    exec {_NFTBAN_WRITERS_FD}>&-
    _NFTBAN_WRITERS_FD=""
    _nftban_writers_drop_intent "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}"
}

# =============================================================================
# v1.238 root locks (SEC-WRITE-BOUNDARY-LEGACY-ROOT-LOCKS-IN-NFTBAN-OWNED-RUN-DIR)
# nft_operations.lock (the OUTER nft lock), session_whitelist.lock and maintenance.lock live in
# this root-only directory (build/fhs-spec.yaml /run/nftban-writers), not in /run/nftban, which
# the nftban service account owns (it could unlink and recreate a lock there, so two root
# holders would lock different inodes). Lock order is unchanged: nft_operations.lock (outer)
# before nft_writers.lock (inner).
# v1.239 (SEC-LEGACY-RUN-NFTBAN-LOCKS-STILL-TAKEN-SERVICE-ACCOUNT-CAN-HOLD): the one-release
# v1.238 compatibility acquisition of the old copies in /run/nftban is retired; these root
# locks are taken ONLY here. The service account owns /run/nftban and could replace and hold
# a lock file there. Upgrade bridge: the package refuses an upgrade from a version older than
# 1.238 (nftban_lock_bridge_preflight, lib/nftban_immutable_owned.sh), because only 1.238.x
# processes also hold the canonical locks.
# =============================================================================

# nftban_root_lock_path <name> — canonical path of a root lock file.
nftban_root_lock_path() { printf '%s/%s' "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}" "$1"; }

# nftban_root_lock_dir_ready — the canonical directory exists (tmpfiles creates it; created
# 0700 here only when absent, e.g. a test sandbox).
nftban_root_lock_dir_ready() {
    local dir="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}"
    [[ -d "$dir" ]] || mkdir -m 0700 -- "$dir" 2>/dev/null || true
}

# Remove the intent only if it is still ours (a later waiter may have replaced it).
_nftban_writers_drop_intent() {
    local ipath="$1/nft_writers.intent" own
    own="pid=$BASHPID "
    [[ "$(head -c ${#own} "$ipath" 2>/dev/null)" == "$own" ]] && rm -f "$ipath"
    return 0
}

# nftban_writers_run <command> [args...] — run a command (an nft call, or a shell function
# that reads handles and then writes) inside ONE section; inside a section already held by this
# shell it joins it. Returns the command's rc, or 75 (busy, NOT run). Functions run this way are
# named *_held by convention (scripts/ci/check-nft-write-boundary.sh accepts raw writes in them);
# they must not call the daemon. Note: the command runs on the left of `||`, so errexit does not
# apply inside it — such functions handle their own errors.
nftban_writers_run() {
    if [[ -n "$_NFTBAN_WRITERS_FD" ]]; then
        "$@"
        return
    fi
    local rc=0
    nftban_writers_acquire || return 75
    "$@" || rc=$?
    nftban_writers_release
    return "$rc"
}

# nftban_nft_write <nft args...> — run ONE `nft` write inside the boundary. Returns nft's rc,
# or 75 (busy, NOT applied). stdin is passed through (`nft -f -`).
nftban_nft_write() {
    nftban_writers_run nft "$@"
}

# nftban_whitelist_exact_stored: write the stored whitelist (whitelist.d) exactly, with the writer of
# the daemon's sync. For a caller that has just loaded a kernel DUMP as nft text (rollback, restore):
# nft joins neighbouring whitelist entries into one range with one lifetime, so a stored entry could
# leave the kernel with a timed one, and a dump also brings back timed entries that have ended since.
# Prints the reason and returns 1 when it was not written; the loaded entries then stay.
nftban_whitelist_exact_stored() {
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" out
    out="$(nftban_writers_run timeout 60 "$core" ruleset whitelist-exact --stored "${NFTBAN_CONFIG_DIR:-/etc/nftban}" 2>&1)" && return 0
    out="${out//$'\n'/ }"
    printf '%s' "${out:0:300}"
    return 1
}

# nftban_ban_ranges_exact CONTENT_FILE RENDERED_AT: v1.242: nft joins neighbouring network bans into one
# range with one lifetime. After a load of "ruleset content" into the range sets, each ban gets its own
# lifetime back, as after a reload. Called by a holder of the write boundary, before it is released.
# RENDERED_AT is the time (Unix seconds) before the content was made. Prints the reason and returns 1 when not done.
nftban_ban_ranges_exact() {
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" out
    out="$({ grep -F ' nftban blacklist_ipv' "$1" || true; } | "$core" ruleset whitelist-exact --rendered-at "$2" 2>&1)" && return 0
    out="${out//$'\n'/ }"
    printf '%s' "${out:0:300}"
    return 1
}

# v1.238.2: the root-lock helpers are called by module_authority.sh's EXPORTED
# _nftban_plan_lock_acquire / _nftban_plan_lock_release, so they must reach the same child shells
# (see the export note in module_authority.sh). Guarded by exported_function_closure_v1238_2_test.
export -f nftban_root_lock_path nftban_root_lock_dir_ready

# v1.241 (BUG-UNIT-RUN-CLI-IN-NFTBAND-T-TMP-AND-CAPS-CLASS): scratch temporaries.
# Moved from lib/strict.sh, where they were unused; here because this file is sourced by env.sh
# and is safe to source from any script (no new env.sh source site is needed for standalone
# helpers). From a unit the CLI runs in nftband_t, which may not create files in /tmp (EL9:
# denied { create } tcontext=tmp_t). A root caller gets its scratch in this boundary directory
# (/run/nftban-writers, root:nftban 2710, nftban_var_run_t, fhs-spec), and only when it is a
# real, root-owned directory. Root never uses /run/nftban: the nftban service account owns it,
# and a root temporary in a directory another account owns is the CWE-59 class. The service
# account itself (User=nftban units: rbl-check, health, ...) gets /run/nftban, only when it is
# that directory's owner and the directory is real (not a symlink) and not group/other-writable:
# an account writing into its own directory, no root involved. Anyone else keeps ${TMPDIR:-/tmp}.
# mktemp creates 0600 with O_EXCL; callers must not chmod/chown the result afterwards (no
# fsetid/chown in nftband_t). The caller removes what it creates.
#   f=$(nftban_mktemp [prefix [suffix]])      d=$(nftban_mktemp_dir [prefix])
# _nftban_scratch_pick <euid>: the decision, with the euid as an argument so that every branch is
# testable without root (unit_tmp_class_gate_v1241_test).
_nftban_scratch_pick() {
    local u="$1" w="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}" r="${NFTBAN_RUN_DIR:-/run/nftban}" m
    if [[ "$u" == 0 ]]; then
        if [[ -d "$w" && ! -L "$w" && "$(stat -c %u "$w" 2>/dev/null)" == 0 ]]; then
            printf '%s' "$w"; return 0
        fi
    elif [[ -d "$r" && ! -L "$r" && "$(stat -c %u "$r" 2>/dev/null)" == "$u" ]]; then
        m="$(stat -c %a "$r" 2>/dev/null)"
        if [[ -n "$m" && $(( 8#$m & 8#022 )) -eq 0 ]]; then
            printf '%s' "$r"; return 0
        fi
    fi
    printf '%s' "${TMPDIR:-/tmp}"
}
_nftban_scratch_dir() { _nftban_scratch_pick "${EUID:-$(id -u)}"; }
nftban_mktemp() { mktemp -p "$(_nftban_scratch_dir)" ${2:+"--suffix=$2"} "${1:-nftban}.XXXXXXXXXX"; }
nftban_mktemp_dir() { mktemp -d -p "$(_nftban_scratch_dir)" "${1:-nftban}.XXXXXXXXXX"; }

# nftban_put_line <file> <text> [umask]: replace a small one-line record in one step. Moved here in v1.242
# from cmd_config.sh (_config_track_put, v1.241), for each record that root and the nftban service account
# both write. The text goes to a new file with a random name in the same directory (created only if absent)
# and is renamed over the record, so the write goes to a file that this process made. The folder is entered
# first (nftban_enter_dir, log_append.sh): a link below the first nftban* folder is refused. The text may have
# more than one line. Returns 1 when not written.
nftban_put_line() {
    local d="${1%/*}" n="${1##*/}" tmp
    (
        tmp=".$n.$BASHPID.${RANDOM}${RANDOM}"
        [[ "$1" == */* ]] || d=.
        nftban_enter_dir "${d:-/}" 2>/dev/null || exit 1
        set -C; umask "${3:-022}"
        if { printf '%s\n' "$2" > "./$tmp"; } 2>/dev/null && mv -fT -- "./$tmp" "./$n" 2>/dev/null; then exit 0; fi
        rm -f -- "./$tmp" 2>/dev/null
        exit 1
    )
}
export -f nftban_put_line

# nftban_uint_vars <name>...: v1.242. Each named variable holds a whole number afterwards: 1 to 18 digits are
# read as base 10, everything else becomes 0. Call it directly after a value was read from a file, before the
# first comparison or calculation: bash evaluates text in a number context. nftban_dec_vars does the same for
# numbers with decimals (12, 0.35). No subprocess. The names are fixed text in the caller, never data.
nftban_uint_vars() {
    local _nuv_n _nuv_v
    for _nuv_n in "$@"; do
        _nuv_v="${!_nuv_n:-}"
        if [[ "$_nuv_v" =~ ^[0123456789]{1,18}$ ]]; then
            printf -v "$_nuv_n" '%s' "$((10#$_nuv_v))"
        else
            printf -v "$_nuv_n" '%s' 0
        fi
    done
}
nftban_dec_vars() {
    local _ndv_n
    for _ndv_n in "$@"; do
        [[ "${!_ndv_n:-}" =~ ^[0123456789]{1,18}([.][0123456789]{1,18})?$ ]] || printf -v "$_ndv_n" '%s' 0
    done
}
# nftban_addr_ok <text>: v1.242. True only for one plain IPv4 or IPv6 address (no prefix, no zone). For an
# address that comes from a file and becomes the key of an array: bash evaluates such a key again in a number
# context and in unset. No subprocess.
nftban_addr_ok() {
    local _o='(25[012345]|2[01234][0123456789]|1[0123456789][0123456789]|[123456789]?[0123456789])'
    [[ "${1:-}" =~ ^${_o}[.]${_o}[.]${_o}[.]${_o}$ ]] && return 0
    [[ "${1:-}" == *:*:* && ${#1} -le 45 ]] || return 1
    [[ "$1" =~ ^([0123456789abcdefABCDEF]{0,4}:){2,7}([0123456789abcdefABCDEF]{0,4}|${_o}[.]${_o}[.]${_o}[.]${_o})$ ]]
}
export -f nftban_uint_vars nftban_dec_vars nftban_addr_ok
