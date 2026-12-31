#!/usr/bin/env bash
# =============================================================================
# NFTBan - Permission Hardening Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_permissions"
# meta:type="core"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-11-05"
# meta:description="Enforces strict permissions on NFTBan directories and files"
# meta:input="System paths and current permission states"
# meta:output="Enforced secure permissions and ownership"
# meta:depends="bash,chmod,chown,find"
# meta:inventory.files="/etc/nftban/,/var/lib/nftban/,${NFTBAN_LOG_DIR}/"
# meta:inventory.binaries="chmod,chown,find,mkdir"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

set -Eeuo pipefail

# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_PERMISSIONS_LOADED:-}" ]] && return 0
readonly NFTBAN_PERMISSIONS_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================

# CRITICAL: Load FHS spec - this is the SINGLE SOURCE OF TRUTH for permissions!
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_fhs_spec.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_fhs_spec.sh" || return 1
else
    echo "ERROR: FHS spec not found - cannot enforce permissions" >&2
    return 1
fi

# Path shortcuts (for legacy compatibility, but permissions come from FHS spec)
readonly PERMS_ETC="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
readonly PERMS_LIB="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"
readonly PERMS_SBIN="${NFTBAN_SBIN_DIR:-/usr/sbin}"
readonly PERMS_VAR="${NFTBAN_VAR_DIR:-/var/lib/nftban}"
readonly PERMS_LOG="${NFTBAN_LOG_DIR:-/var/log/nftban}"
# shellcheck disable=SC2034  # May be used by sourcing scripts
readonly PERMS_USRSHARE="${NFTBAN_SHARE_DIR:-/usr/share/nftban}"

# Audit logging
# v1.228.5 FHS: this is an append-only OPERATIONAL LOG, not authoritative state, so it
# belongs under PERMS_LOG (/var/log/nftban) — declared on the line above and previously
# unused for it. Under /var/lib it carried SELinux type nftban_var_lib_t, which logrotate_t
# has NO file access to, so the package-generated logrotate stanza made logrotate.service
# fail daily on EL9 Enforcing (MEASURED: denied { getattr }, service exit-code, 08-05+08-06).
# /var/log/nftban is already labelled nftban_log_t via logging_log_file(), so this needs
# ZERO new SELinux policy.
readonly PERMS_AUDIT_LOG="${PERMS_LOG}/permissions_audit.log"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

perms_say() {
    # Print message
    # Args: message
    printf "[PERMS] %s\n" "$*"
}

perms_err() {
    # Print error message
    # Args: message
    printf "[PERMS ERROR] %s\n" "$*" >&2
}

perms_warn() {
    # Print warning message
    # Args: message
    printf "[PERMS WARNING] %s\n" "$*" >&2
}

perms_log_audit() {
    # Log to audit trail
    # Args: message
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local user="${SUDO_USER:-${USER:-root}}"

    # Write audit entry. v1.241 FS-NOFOLLOW: the log directory belongs to the service account, so
    # the file is opened O_NOFOLLOW (dd) and its owner is set on the name itself (chown -h).
    local new=0
    [[ -e "$PERMS_AUDIT_LOG" ]] || new=1
    mkdir -p "$(dirname "$PERMS_AUDIT_LOG")" || return 1
    echo "[$timestamp] [$user] $*" \
        | (umask 027; dd of="$PERMS_AUDIT_LOG" oflag=append,nofollow,nonblock conv=notrunc status=none 2>/dev/null) || true
    if [[ $new -eq 1 ]]; then
        find "$PERMS_AUDIT_LOG" -maxdepth 0 -type f -links 1 -execdir chown -h nftban:nftban {} + 2>/dev/null || true
    fi
}

perms_run() {
    # Run command (or simulate in dry-run mode)
    # Args: command and arguments

    if [[ "${PERMS_DRYRUN:-0}" == "1" ]]; then
        local IFS=' '   # the CLI runs with a newline IFS, which put every word on its own line
        perms_say "DRYRUN: $*"
    else
        # Log the action to audit trail
        perms_log_audit "EXEC: $*"

        "$@" || {
            perms_err "Command failed: $*"
            perms_log_audit "FAILED: $*"
            # v1.241 (BUG-PERMS-ENFORCE-SWALLOWS-MIDSTEP-FAILURES): counted here, because the legacy
            # sweeps call perms_run as plain statements and only their last status reached the caller.
            _PERMS_RUN_FAILS=$(( ${_PERMS_RUN_FAILS:-0} + 1 ))
            return 1
        }

        perms_log_audit "SUCCESS: $*"
    fi
}

# v1.241 FS-NOFOLLOW: repair entries in directories the service account can change.
# perms_sweep ACCOUNT find PATH SELECT... -- ACTION...
# Runs the find as ACCOUNT, then selects again: what is still selected was not applied, and counts
# once in the same counter as perms_run. The two actions used:
#   root     -links 1 -execdir chown -h O:G {} +   works inside the opened directory; never
#                                                  through a link; a hard-linked file is reported
#   <owner>  -exec chmod MODE {} +                 chmod follows a link, so it runs as the owner
#                                                  account, which can only change its own files
# There is no fallback to root. A unit that may not chown or switch account (EL9 nftband_t) gets
# "not applied" with the command for a root shell; without drift nothing is run or reported.
perms_sweep() {
    local acct="$1" i left first err=""
    shift
    for (( i = 1; i <= $#; i++ )); do [[ "${!i}" == "--" ]] && break; done
    local -a sel=("${@:1:i-1}") act=("${@:i+1}")
    if ! left="$("${sel[@]}" -printf .)" && [[ -z "$left" ]]; then
        perms_run "${sel[@]}" -quit   # the selection itself fails (e.g. no such account)
        return 1
    fi
    [[ -n "$left" ]] || return 0
    if [[ "${PERMS_DRYRUN:-0}" == "1" ]]; then
        perms_say "DRYRUN (as $acct): ${sel[*]} ${act[*]}"
        return 0
    fi
    perms_log_audit "EXEC (as $acct): ${sel[*]} ${act[*]}"
    # Twice at most: a running exporter can create a file between the change and the check.
    for i in 1 2; do
        if [[ "$acct" == root ]]; then
            err="$("${sel[@]}" "${act[@]}" 2>&1)" || true
        else
            # from /: find -exec fails in a directory the account cannot enter (/root)
            err="$(cd / && runuser -u "$acct" -- "${sel[@]}" "${act[@]}" 2>&1)" || true
        fi
        left="$("${sel[@]}" -printf . 2>/dev/null)" || true
        if [[ -z "$left" ]]; then
            perms_log_audit "SUCCESS (as $acct): ${sel[*]}"
            return 0
        fi
    done
    first="$("${sel[@]}" -print -quit 2>/dev/null)" || true
    if ! runuser -u nftban -- true >/dev/null 2>&1; then
        # v1.241, health fix only: under /var, a file that no other account owns and that neither its
        # group nor others can write is a difference, not a security problem.
        if [[ "${PERMS_HARMLESS_AS_WARNING:-0}" == 1 && "${sel[1]}" == /var/* ]] \
           && [[ -z "$("${sel[@]}" \( -perm /022 -o ! -user root ! -user nftban -o -links +1 -type f \) -printf . -quit 2>&1)" ]]; then
            perms_warn "left as is: ${#left} runtime file(s) need ${act[-3]}, first: $first. Correct them from a root shell: nftban permissions enforce"
            perms_log_audit "LEFT AS IS: ${#left} need ${act[-3]}, first: $first"
            _PERMS_RUN_LEFT=$(( ${_PERMS_RUN_LEFT:-0} + ${#left} ))
            return 0
        fi
        perms_not_applied "${#left}" "$first" "${act[-3]}" "this process may not change owner or switch account" \
            "nftban permissions enforce   (as root, from a shell)"
    else
        perms_not_applied "${#left}" "$first" "${act[-3]}" "${err%%$'\n'*}" ""
    fi
    return 1
}

# perms_not_applied COUNT FIRST WANTED REASON NEXT: one reported and counted row
perms_not_applied() {
    local msg="$1 entry(ies) need $3, first: $2"
    [[ -z "$4" ]] || msg+=" ($4)"
    # "refused": nothing this process can repair, the next step is named. Otherwise a plain failure.
    if [[ -n "$5" ]]; then perms_err "not applied: $msg. Run: $5"; else perms_err "Command failed: $msg"; fi
    perms_log_audit "NOT APPLIED: $msg"
    _PERMS_RUN_FAILS=$(( ${_PERMS_RUN_FAILS:-0} + 1 ))
}

# =============================================================================
# DIRECTORY CREATION AND CORRECTION
# =============================================================================

# v1.241 FS-NOFOLLOW: _perms_fix_dir PATH OWNER:GROUP MODE  (runs in a subshell)
# Creates or corrects one directory without trusting its path twice. Every component is entered from
# / with chdir: its device and inode are read with lstat before the step and compared with "." after
# it, so a name that another account replaced in between is noticed. chown and chmod then act on ".",
# which is the directory that was entered, whatever happens to its name.
# A link is refused at the last component and everywhere below the first nftban* directory. Above it
# (for example /var on another disk) a link is followed only in a directory that root alone can write.
# Prints what was changed or why not. Status: 0 nothing to do, 10 changed, 1 failed, 2 refused.
_perms_fix_dir() (
    path="$1" og="$2" mode="$3" at="" below=0 made="" cur=""
    export LC_ALL=C   # stat %F is translated
    [[ "$path" == /* ]] || { echo "not an absolute path"; exit 2; }
    path="/$(tr -s / <<< "${path#/}")"; path="${path%/}"
    IFS=/ read -r -a parts <<< "${path#/}"
    cd -P / || exit 1
    for part in "${parts[@]}"; do
        [[ "$part" != . && "$part" != .. ]] || { echo "path contains $part"; exit 2; }
        at+="/$part"
        if [[ ! -e "./$part" && ! -L "./$part" ]]; then
            [[ "${PERMS_DRYRUN:-0}" != 1 ]] || { echo "DRYRUN: create $path ($og $mode)"; exit 10; }
            mkdir -- "./$part" 2>/dev/null || { echo "cannot create $at"; exit 1; }
            made="created"
        fi
        id="$(stat -c '%F %d:%i' -- "./$part" 2>/dev/null)" || { echo "cannot read $at"; exit 1; }
        case "$id" in
            "directory "*)
                cd -P -- "./$part" 2>/dev/null || { echo "cannot enter $at"; exit 1; }
                [[ "$(stat -c '%F %d:%i' .)" == "$id" ]] || { echo "$at changed while it was opened"; exit 2; } ;;
            "symbolic link "*)
                [[ $below -eq 0 && "$at" != "$path" && "$(stat -c %u .)" == 0 && $(( 8#$(stat -c %a .) & 8#022 )) -eq 0 ]] \
                    || { echo "$at is a link"; exit 2; }
                cd -P -- "./$part" 2>/dev/null || { echo "cannot enter $at"; exit 1; } ;;
            *) echo "$at is not a directory"; exit 2 ;;
        esac
        [[ "$part" != nftban* ]] || below=1
    done
    cur="$(stat -c '%U:%G %a' .)" || exit 1
    [[ "$cur" != "$og ${mode#0}" ]] || { [[ -n "$made" ]] || exit 0; echo "$made"; exit 10; }
    [[ "${PERMS_DRYRUN:-0}" != 1 ]] || { echo "DRYRUN: $cur → $og ${mode#0}"; exit 10; }
    err=""
    [[ "${cur% *}" == "$og" ]] || err="$(chown -h -- "$og" . 2>&1)" || true
    # PERMS_DROP_ACL=1 (autoheal): an ACL is removed when the mode has to change
    if [[ "${PERMS_DROP_ACL:-0}" == 1 && "$(stat -c %a .)" != "${mode#0}" && "$(getfacl -- . 2>/dev/null)" == *mask::* ]]; then setfacl -b -- . 2>/dev/null || true; fi
    # five digits: with four, GNU chmod keeps a setgid bit that the spec does not have
    [[ "$(stat -c %a .)" == "${mode#0}" ]] || err+="$(chmod -- "0$mode" . 2>&1)" || true
    now="$(stat -c '%U:%G %a' .)" || exit 1
    [[ "$now" == "$og ${mode#0}" ]] || { echo "is $now; ${err%%$'\n'*}"; exit 1; }
    echo "${made:-$cur → $now}"
    exit 10
)

declare -gA _PERMS_DIR_SEEN=()

# _perms_dirs_scan PATH...: reads type, owner and mode of all PATHs and of every directory above them with
# one stat (lstat, no link is followed at the last component). Fills _PERMS_DIR_SEEN[path]="TYPE|OWNER:GROUP MODE".
# It only answers "nothing to do": a directory that is missing, different or behind a link goes to _perms_fix_dir.
_perms_dirs_scan() {
    declare -gA _PERMS_DIR_SEEN=()
    local -A all=()
    local p line
    for p in "$@"; do
        [[ "$p" == /* && "$p/" != *//* && "$p/" != */./* && "$p/" != */../* ]] || continue
        while [[ -n "$p" ]]; do all["$p"]=1; p="${p%/*}"; done
    done
    [[ ${#all[@]} -gt 0 ]] || return 0
    while IFS= read -r -d '' line; do
        _PERMS_DIR_SEEN["${line#*|*|}"]="${line%"|${line#*|*|}"}"
    done < <(LC_ALL=C stat --printf '%F|%U:%G %a|%n\0' -- "${!all[@]}" 2>/dev/null || true)   # a missing one is not an error
    return 0
}

# _perms_dir_right PATH OWNER:GROUP MODE: true when the last scan saw PATH with this owner and mode, and PATH
# and everything above it are real directories. No process is started.
_perms_dir_right() {
    local p="$1"
    [[ -n "$p" && "${_PERMS_DIR_SEEN["$p"]:-}" == "directory|$2 ${3#0}" ]] || return 1
    while p="${p%/*}"; [[ -n "$p" ]]; do
        [[ "${_PERMS_DIR_SEEN["$p"]:-}" == "directory|"* ]] || return 1
    done
    return 0
}

# perms_fix_dir PATH OWNER:GROUP MODE: one spec directory. A refusal or failure is named and counted
# in the perms_run counter. Status: 0 nothing to do, 10 changed, 1 not applied.
perms_fix_dir() {
    local out rc=0
    out="$(_perms_fix_dir "$1" "$2" "$3")" || rc=$?
    case $rc in
        0) return 0 ;;
        10) if [[ "${PERMS_DRYRUN:-0}" == 1 ]]; then perms_say "Would fix directory: $1 ($out)"; else perms_say "Fixed directory: $1 ($out)"; fi
            [[ "${PERMS_DRYRUN:-0}" == 1 ]] || perms_log_audit "FIXED directory: $1 ($out)"
            return 10 ;;
        2) perms_not_applied 1 "$1" "$2 $3" "refused: $out" \
               "ls -ld $1   (a real directory is required; correct it, then: nftban permissions enforce)" ;;
        *) if ! runuser -u nftban -- true >/dev/null 2>&1; then
               perms_not_applied 1 "$1" "$2 $3" "$out" "nftban permissions enforce   (as root, from a shell)"
           else
               perms_not_applied 1 "$1" "$2 $3" "$out" ""
           fi ;;
    esac
    return 1
}

# perms_opened_file FILE CMD [ARGS...]: runs CMD ARGS on the file that was opened, not on its name (chmod,
# setfacl). The opened file must be the one at this path (no link in it), regular, with one name. FILE is
# absolute and without links. A FIFO ends after 5 s.
perms_opened_file() {
    # shellcheck disable=SC2016  # expanded by the inner shell
    timeout 5 bash -c 'f="$1"; shift; exec 3<"$f" || exit 1
        [[ -f /proc/$$/fd/3 && "$(readlink /proc/$$/fd/3)" == "$f" && "$(stat -Lc %h /proc/$$/fd/3)" == 1 ]] || exit 2
        "$@" "/proc/$$/fd/3"' _ "$@" 2>/dev/null
}

# perms_link_in PATH: prints the first link at PATH or between it and its nftban* directory
perms_link_in() {
    local p="$1"
    while [[ "$p" == */nftban* ]]; do
        if [[ -L "$p" && ( "$p" == "$1" || "${p%/*}" == */nftban* ) ]]; then echo "$p"; return 0; fi
        p="${p%/*}"
    done
    return 1
}

# =============================================================================
# PERMISSION ENFORCEMENT FUNCTIONS
# =============================================================================

perms_enforce_etc_files() {
    # Enforce file permissions in /etc/nftban (directories handled by FHS spec)
    # Security: files 0640

    perms_say "Enforcing file permissions in: $PERMS_ETC"

    # Check if nftban group exists
    if ! getent group nftban >/dev/null 2>&1; then
        perms_warn "Group nftban does not exist - creating it"
        perms_run groupadd nftban || true   # reported and counted there; --dry-run only prints it
    fi

    # NOTE: Directory permissions now handled by perms_enforce_from_fhs_spec()

    # Secure files in /etc/nftban (readable by nftban group)
    if [[ -d "$PERMS_ETC" ]]; then
        # Fix conf.d/*.conf files - MUST be readable by nftban group for services
        # v1.240 (PERF-AUTOHEAL-...-EVERY-PASS): every sweep in this module touches only the files
        # whose owner/group/mode differs from the target, batched (-exec ... +). The unconditional
        # form forked once per file and changed the ctime of every file on every maintenance pass.
        if [[ -d "$PERMS_ETC/conf.d" ]]; then
            perms_run find "$PERMS_ETC/conf.d" -type f -name "*.conf" \( ! -user root -o ! -group nftban \) -exec chown root:nftban {} +
            perms_run find "$PERMS_ETC/conf.d" -type f -name "*.conf" ! -perm 0640 -exec chmod 0640 {} +
        fi

        # Fix whitelist.d, blacklist.d, etc.
        # v1.237: blacklist.d/*.conf.lock are the persistence sibling locks, not config. FHS spec
        # (file_permissions, /etc/nftban/blacklist.d *.conf.lock): 0600 root:root, writer-owned. They
        # are excluded from the 0640 root:nftban config mode (group read would let an nftban-group
        # process take flock(LOCK_EX) on a read-only fd and stall every writer) and restored to the
        # spec triple in place: chown/chmod keep the inode, so a lock held across the repair still
        # excludes. Config file permissions are unchanged.
        # v1.240 (owner GO 2026-12-06, BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES): geoban.d
        # joins the same model (dir root:nftban 0750 in build/fhs-spec.yaml, files root:nftban 0640),
        # so the health check (User=nftban) can read the country files. Group read only.
        for subdir in whitelist.d blacklist.d ports.d rules.d patterns.d geoban.d; do
            if [[ -d "$PERMS_ETC/$subdir" ]]; then
                perms_run find "$PERMS_ETC/$subdir" -type f ! -name "*.conf.lock" \( ! -user root -o ! -group nftban \) -exec chown root:nftban {} +
                perms_run find "$PERMS_ETC/$subdir" -type f ! -name "*.conf.lock" ! -perm 0640 -exec chmod 0640 {} +
            fi
        done
        if [[ -d "$PERMS_ETC/blacklist.d" ]]; then
            perms_run find "$PERMS_ETC/blacklist.d" -maxdepth 1 -type f -name "*.conf.lock" \( ! -user root -o ! -group root \) -exec chown root:root {} +
            perms_run find "$PERMS_ETC/blacklist.d" -maxdepth 1 -type f -name "*.conf.lock" ! -perm 0600 -exec chmod 0600 {} +
        fi

        # Handle .local files (user overrides)
        perms_run find "$PERMS_ETC" -type f -name "*.local" \( ! -user root -o ! -group nftban \) -exec chown root:nftban {} +
        perms_run find "$PERMS_ETC" -type f -name "*.local" ! -perm 0640 -exec chmod 0640 {} +
    fi
}

perms_enforce_lib_files() {
    # Enforce file permissions in /usr/lib/nftban (directories handled by FHS spec)
    # Security: files 0644, shell scripts 0755 (executable), binaries 0755 (executable)

    perms_say "Enforcing file permissions in: $PERMS_LIB"

    # NOTE: Directory permissions now handled by perms_enforce_from_fhs_spec()

    if [[ -d "$PERMS_LIB" ]]; then
        # CRITICAL: Shell scripts in lib need to be executable (755)
        # Scripts like cron/maintenance.sh are executed directly by systemd
        perms_run find "$PERMS_LIB" -type f -name "*.sh" ! -perm 0755 -exec chmod 0755 {} +

        # CRITICAL: Go binaries in bin/ need to be executable (755)
        # BUG FIX: Previously all non-.sh files got 644, breaking nftban-core/nftband
        if [[ -d "$PERMS_LIB/bin" ]]; then
            # v1.241 row 1286 (fhs-spec): nftban-core and nftband are root:nftban 0750; every
            # other binary stays root:root 0755.
            local _priv=(-name nftban-core -o -name nftband)
            perms_run find "$PERMS_LIB/bin" -type f ! \( "${_priv[@]}" \) ! -perm 0755 -exec chmod 0755 {} +
            perms_run find "$PERMS_LIB/bin" -type f ! \( "${_priv[@]}" \) \( ! -user root -o ! -group root \) -exec chown root:root {} +
            # chown clears security.capability: ownership first, then the capability below.
            perms_run find "$PERMS_LIB/bin" -maxdepth 1 -type f \( "${_priv[@]}" \) \( ! -user root -o ! -group nftban \) -exec chown root:nftban {} +
            perms_run find "$PERMS_LIB/bin" -maxdepth 1 -type f \( "${_priv[@]}" \) ! -perm 0750 -exec chmod 0750 {} +
            perms_say "  ✓ Binaries in $PERMS_LIB/bin set to 755; nftban-core and nftband root:nftban 750"

            # CRITICAL: nftban-core needs CAP_NET_ADMIN (its privilege gate for nftban-group
            # members). v1.240: set only when the capability set is not exactly cap_net_admin+ep
            # (setcap rewrites the security.capability xattr, which changes the ctime).
            # v1.241 row 1286: nftband runs as root under nftband.service and carries NO file
            # capability; one left by an older release is removed.
            if command -v setcap &>/dev/null; then
                local _cap _f
                for binary in nftban-core nftband; do
                    _f="$PERMS_LIB/bin/$binary"
                    [[ -f "$_f" ]] || continue
                    # getcap prints "<path> cap_net_admin=ep" (libcap >= 2.4x) or
                    # "<path> = cap_net_admin+ep" (older libcap); nothing when unset.
                    _cap="$(getcap "$_f" 2>/dev/null || true)"
                    _cap="${_cap#"$_f"}"
                    _cap="${_cap# }"
                    if [[ "$binary" == "nftband" ]]; then
                        if [[ -z "$_cap" ]]; then
                            perms_say "  ✓ nftband has no file capability"
                        elif [[ "${PERMS_DRYRUN:-0}" == "1" ]]; then
                            perms_say "DRYRUN: setcap -r $_f"
                        elif setcap -r "$_f" 2>/dev/null; then
                            perms_say "  ✓ Removed the file capability from nftband (runs as root under nftband.service)"
                        else
                            perms_warn "  Failed to remove the file capability from nftband"
                        fi
                    elif [[ "$_cap" == "cap_net_admin=ep" || "$_cap" == "= cap_net_admin+ep" ]]; then
                        perms_say "  ✓ CAP_NET_ADMIN already set on $binary"
                    elif setcap 'cap_net_admin+ep' "$_f" 2>/dev/null; then
                        perms_say "  ✓ CAP_NET_ADMIN set on $binary"
                    else
                        perms_warn "  Failed to set CAP_NET_ADMIN on $binary"
                    fi
                done
            fi
        fi

        # CRITICAL: Internal sbin binaries need to be executable (755)
        # These are helper scripts called by systemd units (queue-processor, apply, rollback, etc.)
        if [[ -d "$PERMS_LIB/sbin" ]]; then
            perms_run find "$PERMS_LIB/sbin" -type f ! -perm 0755 -exec chmod 0755 {} +
            perms_run find "$PERMS_LIB/sbin" -type f \( ! -user root -o ! -group root \) -exec chown root:root {} +
            perms_say "  ✓ Binaries in $PERMS_LIB/sbin set to 755 (executable)"
        fi

        # Other files are 644 (EXCLUDING bin/ and sbin/ directories which were handled above)
        perms_run find "$PERMS_LIB" -type f ! -name "*.sh" ! -path "*/bin/*" ! -path "*/sbin/*" ! -perm 0644 -exec chmod 0644 {} +
    fi
}

perms_enforce_sbin() {
    # Enforce permissions on /usr/sbin/nftban* binaries ONLY
    # Security: root:nftban, 0750 (group-restricted executable)
    # NOTE: We do NOT touch /usr/sbin directory itself - it's a system directory!

    perms_say "Enforcing permissions on: $PERMS_SBIN/nftban* binaries"

    # Check if nftban group exists
    if ! getent group nftban >/dev/null 2>&1; then
        perms_warn "Group nftban does not exist - creating it"
        perms_run groupadd nftban || true   # reported and counted there; --dry-run only prints it
    fi

    # /usr/sbin/nftban, then the other nftban-* binaries (also restricted).
    # v1.240: changed only when owner/group/mode differs (stat -L: chown/chmod follow a symlink).
    for bin in "$PERMS_SBIN/nftban" "$PERMS_SBIN"/nftban-*; do
        if [[ -f "$bin" ]]; then
            [[ "$(stat -L -c '%U:%G' "$bin" 2>/dev/null)" == "root:nftban" ]] || perms_run chown root:nftban "$bin"
            [[ "$(stat -L -c '%a' "$bin" 2>/dev/null)" == "750" ]] || perms_run chmod 0750 "$bin"
        fi
    done
}

perms_enforce_var_files() {
    # Enforce file permissions in /var/lib/nftban (directories handled by FHS spec)
    # Security: files nftban:nftban 0640
    # v1.13.12: Added chown to fix files created by Go binaries with root:root

    perms_say "Enforcing file permissions in: $PERMS_VAR"

    # NOTE: Directory permissions now handled by perms_enforce_from_fhs_spec()

    # Secure all files (excluding auditors which has special perms)
    if [[ -d "$PERMS_VAR" ]]; then
        # Fix ownership: nftban:nftban (feeds, banned, whitelist, etc.)
        # v1.237 C2 (fhs-spec): state/ is root's and excluded from this sweep (pruned, never descended);
        # its declared entries are restored below by the generated policy.
        # v1.238: feeds/ likewise (enforced feed snapshots are root:nftban 0640, fhs-spec feeds/*.txt).
        # v1.240 (P12-E01): backups/ likewise (archived displaced config, root:root 0600).
        # v1.240 (BUG-FHS-PERMISSIONS-REOWNS-CONFLICT-BACKUP-FILES): backup/ and update-backups/ too
        # (fhs-spec: firewall/takeover backups and rollback tarballs are root:root 0600, below).
        # v1.241 D23: pro/ too (root-written PRO state; the licence unit's pro/license is its own).
        # v1.241 D22: generated/ too (log-retention state record and lock are root:root 0644, fhs-spec).
        # v1.241 D22: trust/ too (provider lists root:root 0644, caches root:nftban 0640, fhs-spec globs).
        # v1.241 FS-NOFOLLOW (D13 B): geoip/, analytics/, stats/, recorder/, suricata/, panels/ and exports/ too (root:nftban 0640, fhs-spec globs).
        perms_sweep root find "$PERMS_VAR" \( -path "$PERMS_VAR/reports/auditors" -o -path "$PERMS_VAR/state" \) -prune -o -path "$PERMS_VAR/backups" -prune -o -path "$PERMS_VAR/backup" -prune -o -path "$PERMS_VAR/update-backups" -prune -o -path "$PERMS_VAR/update-runs" -prune -o -path "$PERMS_VAR/rebuild-modules" -prune -o -path "$PERMS_VAR/pro" -prune -o -path "$PERMS_VAR/feeds" -prune -o -path "$PERMS_VAR/generated" -prune -o -path "$PERMS_VAR/trust" -prune -o -path "$PERMS_VAR/geoip" -prune -o -path "$PERMS_VAR/analytics" -prune -o -path "$PERMS_VAR/stats" -prune -o -path "$PERMS_VAR/recorder" -prune -o -path "$PERMS_VAR/suricata" -prune -o -path "$PERMS_VAR/panels" -prune -o -path "$PERMS_VAR/exports" -prune -o -type f \( -not -user nftban -o -not -group nftban \) -- -links 1 -execdir chown -h nftban:nftban {} +

        # Files 640 (only owner read/write, group read)
        perms_sweep nftban find "$PERMS_VAR" \( -path "$PERMS_VAR/reports/auditors" -o -path "$PERMS_VAR/state" \) -prune -o -path "$PERMS_VAR/backups" -prune -o -path "$PERMS_VAR/backup" -prune -o -path "$PERMS_VAR/update-backups" -prune -o -path "$PERMS_VAR/update-runs" -prune -o -path "$PERMS_VAR/rebuild-modules" -prune -o -path "$PERMS_VAR/pro" -prune -o -path "$PERMS_VAR/feeds" -prune -o -path "$PERMS_VAR/generated" -prune -o -path "$PERMS_VAR/trust" -prune -o -path "$PERMS_VAR/geoip" -prune -o -path "$PERMS_VAR/analytics" -prune -o -path "$PERMS_VAR/stats" -prune -o -path "$PERMS_VAR/recorder" -prune -o -path "$PERMS_VAR/suricata" -prune -o -path "$PERMS_VAR/panels" -prune -o -path "$PERMS_VAR/exports" -prune -o -type f -not -perm 0640 -- -exec chmod 0640 {} +

        # v1.240 (owner 2026-12-07): a backup whose provenance cannot be verified (written before
        # v1.240, when the sweep made its files nftban-owned, or changed since) is marked in its
        # RESTORE "provenance unverified — review the content before restore": the chown below
        # fixes the owner, not the content.
        if [[ "${PERMS_DRYRUN:-0}" != 1 ]]; then
            declare -F nftban_backup_unverified >/dev/null 2>&1 \
                || source "${PERMS_LIB}/lib/nftban_backup_provenance.sh" 2>/dev/null || true
            if declare -F nftban_backup_unverified >/dev/null 2>&1; then
                local _uv
                while IFS= read -r _uv; do
                    [[ -n "$_uv" ]] && perms_warn "backup provenance unverified — review the content before restore: $_uv"
                done < <(NFTBAN_DATA_DIR="${PERMS_VAR}" nftban_backup_unverified --mark)
            fi
        fi

        # v1.240: the files under backup/ and update-backups/ are root:root 0600 (fhs-spec recursive
        # entries). Regular files only, never through a link.
        local _bkd
        for _bkd in "$PERMS_VAR/backup" "$PERMS_VAR/update-backups"; do
            [[ -d "$_bkd" && ! -L "$_bkd" ]] || continue
            perms_run find "$_bkd" -type f \( ! -user root -o ! -group root \) -exec chown -h root:root {} +
            perms_run find "$_bkd" -type f ! -perm 0600 -exec chmod 0600 {} +
        done
        # v1.242: the records of update and rebuild runs: root:nftban 0640, in folders of root.
        for _bkd in "$PERMS_VAR/update-runs" "$PERMS_VAR/rebuild-modules"; do
            [[ -d "$_bkd" && ! -L "$_bkd" ]] || continue
            perms_run find "$_bkd" -type f -links 1 \( ! -user root -o ! -group nftban \) -exec chown -h root:nftban {} +
            perms_run find "$_bkd" -type f -links 1 -user root ! -perm 0640 -exec chmod 0640 {} +
        done

        # v1.237: the exact state entries (fhs-spec file_permissions exact: true), restored IN PLACE by
        # the ONE generated policy that autoheal also uses.
        local _pol="${PERMS_LIB}/setup/fhs-state-policy.sh"
        if [[ -r "$_pol" ]]; then
            # shellcheck source=/dev/null
            source "$_pol" && perms_run nftban_fhs_enforce_exact_entries
        else
            perms_warn "state policy not found: $_pol"
        fi

        # Files in auditors directory need group write with nftban-auditor group
        if [[ -d "$PERMS_VAR/reports/auditors" ]]; then
            perms_sweep root find "$PERMS_VAR/reports/auditors" -type f \( ! -user root -o ! -group nftban-auditor \) -- -links 1 -execdir chown -h root:nftban-auditor {} +
            # The mode is only checked: the files are root's in a directory the auditor group can
            # write, so chmod by name could be led elsewhere. The installer sets it on descriptors.
            local _am _af
            _am="$(find "$PERMS_VAR/reports/auditors" -type f ! -perm 0660 -printf . 2>/dev/null)" || true
            if [[ -n "$_am" ]]; then
                _af="$(find "$PERMS_VAR/reports/auditors" -type f ! -perm 0660 -print -quit 2>/dev/null)" || true
                perms_not_applied "${#_am}" "$_af" 0660 "" "${NFTBAN_INSTALL_REPAIR_CMD:-/usr/lib/nftban/bin/nftban-installer --repair}   (as root)"
            fi
        fi
    fi
}

perms_enforce_cache_files() {
    # FIX v1.17.0: Enforce file permissions in /var/cache/nftban
    # The unified exporter runs as nftban user and needs write access
    # Files created by root during install must be fixed

    local PERMS_CACHE="/var/cache/nftban"

    perms_say "Enforcing file permissions in: $PERMS_CACHE"

    if [[ -d "$PERMS_CACHE" ]]; then
        # Fix ownership: nftban:nftban for all files (exporter runs as nftban)
        perms_sweep root find "$PERMS_CACHE" -type f \( -not -user nftban -o -not -group nftban \) -- -links 1 -execdir chown -h nftban:nftban {} +

        # Fix directory ownership recursively
        perms_sweep root find "$PERMS_CACHE" -type d \( -not -user nftban -o -not -group nftban \) -- -execdir chown -h nftban:nftban {} +

        # Files 0640 (owner read/write, group read)
        perms_sweep nftban find "$PERMS_CACHE" -type f -not -perm 0640 -- -exec chmod 0640 {} +
    fi
}

perms_enforce_log_files() {
    # Enforce file permissions in ${NFTBAN_LOG_DIR} (directories handled by FHS spec)
    # Security: files 0640
    # EXCEPTION: suricata/ subdirectory owned by suricata:nftban (Suricata writes, nftban reads)

    perms_say "Enforcing file permissions in: $PERMS_LOG"

    # NOTE: Directory permissions now handled by perms_enforce_from_fhs_spec()

    # Secure all log files (excluding suricata subdirectory)
    if [[ -d "$PERMS_LOG" ]]; then
        # v1.228.10 INV-LOG-OWN-01 — THIS SWEEP IS REMOVED, NOT NARROWED.
        #
        # It was:
        #     find "$PERMS_LOG" -type f ! -path "*/suricata*" -exec chown nftban:nftban {} \;
        #     find "$PERMS_LOG" -type f ! -path "*/suricata*" -exec chmod 0640 {} \;
        #
        # IDENTIFIED BY SYSCALL TRACE on lab2 as the actor that re-owned a nested foreign
        # file during a normal package install — fchownat(...,113,115) + fchmodat(...,0640),
        # one forked process per file, the signature of `find -exec … \;`. It survived the
        # canonical-spec correction because it is a SECOND permission authority: it does not
        # derive from build/fhs-spec.yaml at all, so regenerating the spec could never reach it.
        #
        # A file's presence under $PERMS_LOG is not authority over it. Extension, basename,
        # nesting depth and parent directory are all equally not authority. Directory
        # ownership is handled by perms_enforce_from_fhs_spec() from the canonical matrix
        # (see the NOTE above); file ownership belongs to the writer that creates the file,
        # to logrotate's `create` directive, and to the exact-path package migration.
        # An unknown pre-existing descendant keeps the ownership it already has.
        :

        # Handle suricata directory specially: suricata:nftban so Suricata can write, nftban can read
        # v1.160: optional-module skip. On a host WITHOUT Suricata the directory is
        # absent and the suricata user does not exist; skip silently rather than
        # erroring (this legacy fallback runs when nftban_fhs_enforce_file_rules is
        # not defined). Absent optional-module target => SKIP, not error.
        if [[ ! -d "$PERMS_LOG/suricata" ]]; then
            perms_say "Skipping absent optional path: $PERMS_LOG/suricata (Suricata not provisioned)"
        elif [[ -d "$PERMS_LOG/suricata" ]]; then
            perms_say "Securing suricata log directory and files (suricata:nftban)"
            # v1.241: suricata is NOT added to the nftban group (see perms_enforce_suricata_identity).
            # Directory: suricata:nftban 2770 (suricata writes, nftban reads; setgid keeps new files in group nftban)
            # Only chown to suricata if user exists, otherwise use root
            local _so=root
            if id suricata &>/dev/null; then _so=suricata; fi
            perms_fix_dir "$PERMS_LOG/suricata" "$_so:nftban" 2770 || true   # reported and counted there
            perms_sweep root find "$PERMS_LOG/suricata" -type f \( ! -user "$_so" -o ! -group nftban \) -- -links 1 -execdir chown -h "$_so:nftban" {} +
            # Files: 640, set by their owner. Without the suricata account they are root's in a
            # directory the nftban group can write: reported, not changed by name.
            if [[ "$_so" == suricata ]]; then
                perms_sweep suricata find "$PERMS_LOG/suricata" -type f ! -perm 0640 -- -exec chmod 0640 {} +
            else
                local _sf
                _sf="$(find "$PERMS_LOG/suricata" -type f ! -perm 0640 -print -quit 2>/dev/null)" || true
                [[ -z "$_sf" ]] || perms_warn "$_sf is not 0640; left as it is (no suricata account on this host)"
            fi
        fi
    fi
}

# The maintenance unit runs with a read-only /etc (ProtectSystem=strict).
_perms_etc_readonly() { [[ $EUID -eq 0 && ! -w /etc ]]; }

perms_enforce_suricata_identity() {
    # v1.241 (owner GO 2026-12-16, item c): the suricata account is not an nftban group member.
    # Membership gave it nftban-socket access, read of /etc/nftban and exec of the nftban
    # binaries; it needs only to reach $PERMS_LOG/suricata (2770 suricata:nftban) through
    # $PERMS_LOG (0750 nftban:nftban). It gets traverse-only on $PERMS_LOG via the ACL u:suricata:x.
    # Order: ACL first, then leave the group, then restart a running suricata whose process
    # still carries the nftban group (supplementary groups are fixed at process start).
    id suricata >/dev/null 2>&1 || return 0
    [[ -d "$PERMS_LOG" ]] || return 0
    local rc=0 gid pid

    if ! command -v setfacl >/dev/null 2>&1; then
        perms_err "setfacl not found: suricata cannot traverse $PERMS_LOG (install the acl package)"
        rc=1
    elif [[ $'\n'"$(getfacl -cp "$PERMS_LOG" 2>/dev/null)"$'\n' != *$'\nuser:suricata:--x\n'* ]]; then
        perms_say "Granting suricata traverse-only access to $PERMS_LOG (ACL u:suricata:x)"
        perms_run setfacl -m u:suricata:x "$PERMS_LOG" || rc=1
    fi

    if [[ $rc -eq 0 && " $(id -nG suricata 2>/dev/null) " == *" nftban "* ]]; then
        if _perms_etc_readonly; then
            # nothing failed here: this process cannot change accounts; the upgrade or a root shell can
            perms_warn "suricata is still a member of the nftban group. Remove it from a root shell: nftban permissions enforce"
            return $rc
        fi
        perms_say "Removing suricata from the nftban group"
        perms_run gpasswd -d suricata nftban >/dev/null || rc=1
    fi

    gid=$(getent group nftban | cut -d: -f3)
    pid=$(systemctl show -p MainPID --value suricata.service 2>/dev/null)
    if [[ $rc -eq 0 && -n "$gid" && "${pid:-0}" =~ ^[1-9][0-9]*$ ]] &&
        awk -v g="$gid" '/^Groups:/ { for (i = 2; i <= NF; i++) if ($i == g) f = 1 } END { exit !f }' "${PERMS_PROCFS:-/proc}/$pid/status" 2>/dev/null; then
        perms_say "Restarting suricata: its running process still holds the nftban group"
        perms_run systemctl restart suricata.service || rc=1
    fi
    return $rc
}

# NOTE: perms_enforce_usrshare removed - now handled by perms_enforce_from_fhs_spec()

# =============================================================================
# FHS SPEC-BASED ENFORCEMENT (NEW - USES SINGLE SOURCE OF TRUTH)
# =============================================================================

perms_enforce_from_fhs_spec() {
    # Enforce permissions using the canonical FHS spec
    # This is the CORRECT way - using the single source of truth!

    # v1.241 (owner D24): --no-usr skips the package directories under /usr (health fix).
    local no_usr=0
    [[ "${1:-}" == "--no-usr" ]] && no_usr=1

    perms_say "Enforcing permissions from FHS specification..."

    # Ensure FHS spec is loaded
    if [[ ${#NFTBAN_FHS_DIRECTORIES[@]} -eq 0 ]]; then
        nftban_fhs_load_spec
    fi

    local errors=0
    local fixed=0
    _perms_dirs_scan "${!NFTBAN_FHS_DIRECTORIES[@]}"

    # Iterate through ALL paths defined in FHS spec
    for path in "${!NFTBAN_FHS_DIRECTORIES[@]}"; do
        [[ $no_usr -eq 1 && "$path" == /usr/* ]] && continue
        local spec="${NFTBAN_FHS_DIRECTORIES[$path]}"

        # Parse spec: mode|owner|group|description
        IFS='|' read -r exp_mode exp_owner exp_group _description <<< "$spec"

        # v1.160: optional-module path handling.
        # Some FHS dirs belong to optional modules (notably Suricata) whose owner
        # user only exists when that module is provisioned (e.g. /var/log/nftban/suricata
        # owned by suricata:nftban). On a host WITHOUT the module the owner user is
        # absent. Previously the create branch below ran `install -d -o suricata`,
        # which fails (no such user) and incremented errors -> nftban_permissions_enforce_all
        # rc=1 -> "permissions enforce failed (exit 1)" WARN on otherwise-fine hosts.
        # Resolve the effective owner up front: if the expected (non-root) owner user
        # does not exist, fall back to root for both the create AND the fix paths.
        local _eff_owner="$exp_owner"
        if [[ "$exp_owner" != "root" ]] && ! id -u "$exp_owner" >/dev/null 2>&1; then
            _eff_owner="root"
        fi

        # v1.242.1: a directory that the scan found right starts no process
        _perms_dir_right "$path" "$_eff_owner:$exp_group" "$exp_mode" && continue

        # v1.241 FS-NOFOLLOW: created or corrected through the entered directory, never by name
        local _drc=0
        perms_fix_dir "$path" "$_eff_owner:$exp_group" "$exp_mode" || _drc=$?
        case $_drc in
            0) ;;
            10) ((fixed++)) || true ;;
            *) ((errors++)) || true ;;
        esac
    done

    perms_say ""
    if [[ "${PERMS_DRYRUN:-0}" == 1 ]]; then perms_say "FHS spec check: $fixed directories would be changed, $errors errors"
    else perms_say "FHS spec enforcement: $fixed fixes applied, $errors errors"; fi

    [[ $errors -gt 0 ]] && return 1
    return 0
}

# =============================================================================
# MAIN ENFORCEMENT FUNCTION
# =============================================================================

nftban_permissions_enforce_all() {
    # Enforce all permission rules using FHS spec (SINGLE SOURCE OF TRUTH)
    # Args: [--no-usr]  (v1.241 owner D24, used by health fix: leave the nftban-core
    #        package files under /usr alone; `nftban permissions enforce` passes nothing)
    # Returns: 0 on success, 1 on error

    local no_usr=""
    [[ "${1:-}" == "--no-usr" ]] && no_usr="--no-usr"

    perms_say "Starting permission enforcement (dry-run: ${PERMS_DRYRUN:-0})"
    perms_say ""

    local errors=0

    # Step 1: Directory permissions from FHS spec
    # v1.241: every directory that was not applied counts (the counter the sweeps below use)
    local _d0=${_PERMS_RUN_FAILS:-0}
    if ! perms_enforce_from_fhs_spec ${no_usr:+"$no_usr"}; then
        if (( ${_PERMS_RUN_FAILS:-0} > _d0 )); then errors=$(( _PERMS_RUN_FAILS - _d0 )); else errors=1; fi
    fi

    # Step 2: File permissions from FHS spec (UNIFIED - replaces 5 legacy functions)
    perms_say "Enforcing file permissions from FHS specification..."
    if declare -f nftban_fhs_enforce_file_rules >/dev/null 2>&1; then
        if ! nftban_fhs_enforce_file_rules; then
            errors=$((errors + 1))
        fi
        perms_say "  ✓ File permissions enforced via FHS spec"
    else
        # Fallback to legacy functions if FHS file rules not available
        perms_say "  Using legacy file permission functions"
        # v1.241 (BUG-PERMS-ENFORCE-SWALLOWS-MIDSTEP-FAILURES): every failed perms_run in a sweep
        # counts, not only the sweep's last statement (EL9, measured: conf.d/banner.conf 0666+i ->
        # "Command failed: find", mode kept, enforce exit 0). What the sweeps repair is unchanged.
        local _sweep _f0 _rc _n
        for _sweep in perms_enforce_etc_files perms_enforce_lib_files perms_enforce_sbin \
            perms_enforce_var_files perms_enforce_log_files perms_enforce_cache_files; do
            # --no-usr (D24, health fix): leave the package files under /usr alone.
            if [[ -n "$no_usr" && ( "$_sweep" == perms_enforce_lib_files || "$_sweep" == perms_enforce_sbin ) ]]; then
                continue
            fi
            _f0=${_PERMS_RUN_FAILS:-0} _rc=0
            "$_sweep" || _rc=$?
            _n=$(( ${_PERMS_RUN_FAILS:-0} - _f0 ))
            if [[ $_n -eq 0 && $_rc -ne 0 ]]; then _n=1; fi
            if [[ $_n -gt 0 ]]; then
                perms_err "$_sweep: $_n command(s) failed"
                errors=$((errors + _n))
            fi
        done
    fi

    # Step 3: suricata identity (both branches above; v1.241)
    perms_enforce_suricata_identity || errors=$((errors + 1))

    perms_say ""
    if ((errors > 0)); then
        perms_err "Permission enforcement completed with $errors error(s)"
        return 1
    else
        perms_say "✅ Permission enforcement completed successfully"
        return 0
    fi
}

# =============================================================================
# VALIDATION FUNCTIONS
# =============================================================================

nftban_permissions_check() {
    # Check current permissions against FHS spec (single source of truth)
    # Args: none
    # Returns: 0 if all OK, 1 if issues found

    perms_say "Checking permissions against FHS specification..."
    perms_say ""

    # Ensure FHS spec is loaded
    if [[ ${#NFTBAN_FHS_DIRECTORIES[@]} -eq 0 ]]; then
        nftban_fhs_load_spec
    fi

    local issues=0
    _perms_dirs_scan "${!NFTBAN_FHS_DIRECTORIES[@]}"

    # Check ALL paths defined in FHS spec
    for path in "${!NFTBAN_FHS_DIRECTORIES[@]}"; do
        local spec="${NFTBAN_FHS_DIRECTORIES[$path]}"

        # Parse spec: mode|owner|group|description
        IFS='|' read -r exp_mode exp_owner exp_group _description <<< "$spec"

        # v1.243: a directory that the scan found right starts no process (as in enforce)
        _perms_dir_right "$path" "$exp_owner:$exp_group" "$exp_mode" && continue

        # v1.241: a link is not the directory of the spec, whatever it points to (enforce refuses it)
        local _lnk
        if _lnk="$(perms_link_in "$path")"; then
            perms_warn "$path: $_lnk is a link, a real directory is required"
            ((issues++)) || true
            continue
        fi

        # Skip if directory doesn't exist
        [[ ! -d "$path" ]] && continue

        # Get actual values
        local act_mode act_owner act_group
        act_mode=$(stat -c "%a" "$path" 2>/dev/null || echo "000")
        act_owner=$(stat -c "%U" "$path" 2>/dev/null || echo "nobody")
        act_group=$(stat -c "%G" "$path" 2>/dev/null || echo "nogroup")

        # Normalize expected mode (strip leading 0)
        local exp_mode_norm="${exp_mode#0}"

        # v1.241 UX-L1 U17: expect what enforce sets. When the spec owner is an optional-module
        # account that does not exist (e.g. suricata on a host without Suricata), enforce
        # (perms_enforce_from_fhs_spec) falls back to root; checking against the absent account
        # reported a "wrong ownership" that enforce can never change.
        local _eff_owner="$exp_owner"
        if [[ "$exp_owner" != "root" ]] && ! id -u "$exp_owner" >/dev/null 2>&1; then
            _eff_owner="root"
            perms_say "INFO: $path: owner account '$exp_owner' does not exist (module dormant); expecting root:$exp_group"
        fi

        # Check ownership
        if [[ "$act_owner" != "$_eff_owner" || "$act_group" != "$exp_group" ]]; then
            perms_warn "$path has wrong ownership: $act_owner:$act_group (expected: $_eff_owner:$exp_group)"
            # v1.19.20 FIX
            ((issues++)) || true
        fi

        # Check permissions
        if [[ "$act_mode" != "$exp_mode_norm" ]]; then
            perms_warn "$path has wrong permissions: $act_mode (expected: $exp_mode_norm)"
            # v1.19.20 FIX
            ((issues++)) || true
        fi
    done

    perms_say ""
    if ((issues > 0)); then
        perms_warn "Found $issues permission issue(s)"
        perms_say "Run 'nftban permissions enforce' to fix"
        return 1
    else
        perms_say "✅ All permissions match FHS specification"
        return 0
    fi
}

# No "export -f": a child nftban would find the function by name without the rest of this file
# (cli/cmd_permissions.sh loads the file only when the function is missing).
