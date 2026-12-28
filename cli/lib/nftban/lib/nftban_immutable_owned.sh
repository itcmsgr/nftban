#!/bin/sh
# =============================================================================
# NFTBan - proven ownership of immutable flags + filesystem-restriction preflight
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_immutable_owned"
# meta:type="lib"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-01"
# meta:description="POSIX sh library (v1.234, PR #1439). One implementation, used by the CLI update/repair/rollback paths (sourced) and inlined into the DEB preinst/prerm/postinst and the RPM pretrans/preun/posttrans by build/generate-immutable-owned-blocks.sh. NFTBan only removes or restores an immutable flag whose ownership is PROVEN: a record entry written when NFTBan itself set or cleared the flag, matched by inode AND ctime (ctime changes on any later attribute change), or for flags set by NFTBan before v1.234 an installer.log 'set immutable' line whose timestamp equals the file's ctime. A path name never proves ownership. The preflight reports, before any change, every package destination that cannot be modified and why: IMMUTABLE, APPEND-ONLY, READ-ONLY mount, or WRITE-DENIED (permission/ACL/SELinux/AppArmor; never reported as immutable). Inspection that cannot run is UNMEASURED."
# meta:inventory.files="/var/lib/nftban/state/immutable-owned, /var/log/nftban/installer.log (read)"
# meta:inventory.binaries="lsattr,chattr,stat,date,findmnt,awk,sort,xargs"
# meta:inventory.env_vars="NFTBAN_IMMUT_RECORD,NFTBAN_IMMUT_INSTALLER_LOG,NFTBAN_IMMUT_CANDIDATES,NFTBAN_IMMUT_FIXED_DIRS"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================
#
# Record format (/var/lib/nftban/state/immutable-owned), one line per file:
#   <path> TAB <inode> TAB <ctime epoch s> TAB <locked|unlocked> TAB <written at epoch s>
#   locked   = NFTBan set +i; inode/ctime captured right after.
#   unlocked = NFTBan removed its own +i; inode/ctime captured right after.
# Written by: Go validate.SetImmutableFlags (locked) and the functions below.
#
# Candidates: the files NFTBan applies its +i policy to
# (build/+i-lifecycle-matrix.yaml protected_files):
#   /etc/nftban/nftban.conf /usr/lib/nftban/lib/nft_schema.sh
# Being a candidate is NOT ownership. Ownership is proven per flag, per file.

_nftban_immut_record() { printf '%s' "${NFTBAN_IMMUT_RECORD:-/var/lib/nftban/state/immutable-owned}"; }
_nftban_immut_ilog() { printf '%s' "${NFTBAN_IMMUT_INSTALLER_LOG:-/var/log/nftban/installer.log}"; }
_nftban_immut_candidates() {
    # The list is space-separated: awk splits it into one path per line, so the
    # result does not depend on the caller's IFS (the CLI runs with IFS=$'\n\t'),
    # no IFS is assigned, and no path is glob-expanded. POSIX sh compatible.
    printf '%s\n' "${NFTBAN_IMMUT_CANDIDATES:-/etc/nftban/nftban.conf /usr/lib/nftban/lib/nft_schema.sh}" \
        | awk '{ for (i = 1; i <= NF; i++) print $i }'
}

# _nftban_immut_has_i PATH -> 0 has +i, 1 no +i, 2 UNMEASURED (lsattr missing/unsupported)
_nftban_immut_has_i() {
    _hi_a=$(lsattr -d -- "$1" 2>/dev/null) || return 2
    _hi_a=${_hi_a%% *}
    case "$_hi_a" in *i*) return 0 ;; esac
    return 1
}

# _nftban_immut_inoct PATH -> prints "<inode> <ctime epoch s>"
_nftban_immut_inoct() { stat -c '%i %Z' -- "$1" 2>/dev/null; }

# _nftban_immut_proven PATH STATE -> 0 only when ownership is PROVEN. Accepted evidence:
#   1. record entry for PATH in STATE whose inode AND ctime equal the file's current
#      inode and ctime (ctime moves on every later attribute change; a replaced file
#      has a new inode);
#   2. STATE=locked only, no record entry for PATH at all (pre-v1.234 flag): the LAST
#      "[DEBUG] set immutable: PATH" line in installer.log (exact path) is timestamped
#      at exactly the file's ctime second. An older matching line, a line one second
#      off, or a line for another path is not proof. Pre-v1.234 lines carry no inode,
#      so an administrator action in that same second is indistinguishable (residual).
#   Everything else -> not proven (treated as administrator-owned).
_nftban_immut_proven() {
    _pv_p=$1; _pv_st=$2
    _pv_ic=$(_nftban_immut_inoct "$_pv_p") || return 1
    [ -n "$_pv_ic" ] || return 1
    _pv_ino=${_pv_ic% *}; _pv_ct=${_pv_ic#* }
    _pv_rec=$(_nftban_immut_record)
    if [ -f "$_pv_rec" ]; then
        if awk -F'\t' -v p="$_pv_p" -v i="$_pv_ino" -v c="$_pv_ct" -v s="$_pv_st" \
                '$1==p && $2==i && $3==c && $4==s {f=1} END {exit f ? 0 : 1}' "$_pv_rec"; then
            return 0
        fi
        # the record knows this path: its entry is the only admissible evidence
        if awk -F'\t' -v p="$_pv_p" '$1==p {f=1} END {exit f ? 0 : 1}' "$_pv_rec"; then
            return 1
        fi
    fi
    [ "$_pv_st" = locked ] || return 1
    _pv_log=$(_nftban_immut_ilog)
    [ -f "$_pv_log" ] || return 1
    _pv_last=$(awk -v p="$_pv_p" 'index($0, " [DEBUG] set immutable: ") {
            s=$0; sub(/^.* \[DEBUG\] set immutable: /, "", s); sub(/[ \r]+$/, "", s)
            if (s == p) last=$1 } END {print last}' "$_pv_log" 2>/dev/null)
    [ -n "$_pv_last" ] || return 1
    _pv_ts=$(date -u -d "@$_pv_ct" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) || return 1
    [ "$_pv_last" = "$_pv_ts" ]
}

# _nftban_immut_record_set PATH STATE [WRITTEN_AT] -> replace PATH's record line with
# the current inode+ctime and STATE. Never fatal for the caller.
_nftban_immut_record_set() {
    _rs_ic=$(_nftban_immut_inoct "$1") || return 1
    [ -n "$_rs_ic" ] || return 1
    _rs_rec=$(_nftban_immut_record)
    _rs_at=${3:-$(date -u +%s)}
    mkdir -p "${_rs_rec%/*}" 2>/dev/null || true
    _rs_tmp="$_rs_rec.tmp.$$"
    {
        if [ -f "$_rs_rec" ]; then awk -F'\t' -v p="$1" '$1!=p' "$_rs_rec"; fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$1" "${_rs_ic% *}" "${_rs_ic#* }" "$2" "$_rs_at"
    } > "$_rs_tmp" 2>/dev/null && mv -f "$_rs_tmp" "$_rs_rec" 2>/dev/null
}

# nftban_immut_unlock_owned -> remove NFTBan's own PROVEN +i from the candidates.
# Prints one line per candidate that carries +i: "UNLOCKED <path>" or
# "NOT_PROVEN <path>" (left untouched: treated as administrator-owned). Always rc 0;
# refusing is the preflight's job.
nftban_immut_unlock_owned() {
    for _uo_f in $(_nftban_immut_candidates); do
        [ -f "$_uo_f" ] && [ ! -L "$_uo_f" ] || continue
        _uo_r=0; _nftban_immut_has_i "$_uo_f" || _uo_r=$?
        [ "$_uo_r" -eq 0 ] || continue
        if _nftban_immut_proven "$_uo_f" locked && chattr -i -- "$_uo_f" 2>/dev/null; then
            _nftban_immut_record_set "$_uo_f" unlocked || true
            printf 'UNLOCKED %s\n' "$_uo_f"
        else
            printf 'NOT_PROVEN %s\n' "$_uo_f"
        fi
    done
    return 0
}

# nftban_immut_relock_owned -> put back +i ONLY where the record proves NFTBan removed
# it and nothing changed the file since (same inode and ctime). Prints per candidate:
#   RELOCKED <path>        protection restored
#   RELOCK_FAILED <path>   proven NFTBan-unlocked, but chattr +i failed
#   NOT_RELOCKED <path>    NFTBan unlocked it, but the file changed since (new inode
#                          or ctime) - not restored automatically; reported.
nftban_immut_relock_owned() {
    _ro_rec=$(_nftban_immut_record)
    for _ro_f in $(_nftban_immut_candidates); do
        [ -f "$_ro_f" ] && [ ! -L "$_ro_f" ] || continue
        _ro_r=0; _nftban_immut_has_i "$_ro_f" || _ro_r=$?
        [ "$_ro_r" -eq 1 ] || continue
        if _nftban_immut_proven "$_ro_f" unlocked; then
            if chattr +i -- "$_ro_f" 2>/dev/null; then
                _nftban_immut_record_set "$_ro_f" locked || true
                printf 'RELOCKED %s\n' "$_ro_f"
            else
                printf 'RELOCK_FAILED %s\n' "$_ro_f"
            fi
        elif [ -f "$_ro_rec" ] && awk -F'\t' -v p="$_ro_f" '$1==p && $4=="unlocked" {f=1} END {exit f ? 0 : 1}' "$_ro_rec"; then
            printf 'NOT_RELOCKED %s\n' "$_ro_f"
        fi
    done
    return 0
}

# nftban_immut_txn_restore MARKER_EPOCH -> RPM transition repair, run in posttrans.
# On upgrade RPM runs the OLD package's preun AFTER the new installer set +i; an old
# preun (v1.233.x and earlier) strips +i unconditionally. Restore +i only when the record
# shows NFTBan set it IN THIS TRANSACTION (written at >= MARKER_EPOCH, written by the
# pretrans of this transaction), on the same inode, and the flag is now absent.
nftban_immut_txn_restore() {
    _tr_m=$1
    _tr_rec=$(_nftban_immut_record)
    [ -n "$_tr_m" ] && [ -f "$_tr_rec" ] || return 0
    for _tr_f in $(_nftban_immut_candidates); do
        [ -f "$_tr_f" ] && [ ! -L "$_tr_f" ] || continue
        _tr_r=0; _nftban_immut_has_i "$_tr_f" || _tr_r=$?
        [ "$_tr_r" -eq 1 ] || continue
        _tr_ic=$(_nftban_immut_inoct "$_tr_f") || continue
        if awk -F'\t' -v p="$_tr_f" -v i="${_tr_ic% *}" -v m="$_tr_m" \
                '$1==p && $2==i && $4=="locked" && $5+0 >= m+0 {f=1} END {exit f ? 0 : 1}' "$_tr_rec" \
           && chattr +i -- "$_tr_f" 2>/dev/null; then
            _nftban_immut_record_set "$_tr_f" locked || true
            printf 'RESTORED %s\n' "$_tr_f"
        fi
    done
    return 0
}

# Destination directories of a package install that may exist before NFTBan does.
_nftban_immut_fixed_dirs() {
    if [ -n "${NFTBAN_IMMUT_FIXED_DIRS:-}" ]; then printf '%s\n' $NFTBAN_IMMUT_FIXED_DIRS; return 0; fi
    printf '%s\n' /usr/sbin /usr/lib/systemd/system /usr/lib/tmpfiles.d /etc/sysctl.d \
        /etc/logrotate.d /etc/polkit-1/rules.d /usr/share/polkit-1/rules.d /etc/apparmor.d \
        /usr/share/bash-completion/completions /usr/share/licenses /usr/share/doc \
        /usr/lib/nftban /usr/lib/nftban/bin /usr/lib/nftban/lib /usr/share/nftban /etc/nftban
}

# nftban_fs_preflight CONFFILES_FILE < payload-paths
#   Read-only. For every payload path: an existing file is checked for its own flags
#   (replace/delete), its parent directory (and, for a path that does not exist yet,
#   the nearest existing ancestor) is checked for flags, mount and write access.
#   Prints:  BLOCKED <IMMUTABLE|APPEND-ONLY|READ-ONLY|WRITE-DENIED> <file|dir> <path> (<detail>)
#            WARN <...>        UNMEASURED <...>
#   rc 1 when anything is BLOCKED, else 0. A flag on a file NFTBan can PROVE it set is
#   not blocking (it is unlocked separately); a flag on a conffile is a WARN (the
#   package manager leaves an unchanged conffile in place).
nftban_fs_preflight() {
    _pf_conff=${1:-/dev/null}
    # v1.241: scratch directory. From the CLI (update-apply, firewall forward check) the helper
    # (lib/nft_writers.sh) is loaded and picks a directory a unit may write; the inlined copy in
    # a maintainer script runs under the package manager, not in nftband_t, and keeps TMPDIR.
    _pf_d=${TMPDIR:-/tmp}
    if command -v _nftban_scratch_dir >/dev/null 2>&1; then _pf_d=$(_nftban_scratch_dir); fi
    _pf_tmp=$(mktemp -d -p "$_pf_d" nftban-preflight.XXXXXXXXXX 2>/dev/null) || { printf 'UNMEASURED preflight: cannot create a temporary directory\n'; return 0; }
    _pf_rc=0
    while IFS= read -r _pf_p; do
        case "$_pf_p" in /?*) ;; *) continue ;; esac
        _pf_p=${_pf_p%/}
        if [ -L "$_pf_p" ]; then
            :   # flags do not apply to a symlink itself
        elif [ -d "$_pf_p" ]; then
            printf 'dir\t%s\n' "$_pf_p"
        elif [ -e "$_pf_p" ]; then
            printf 'file\t%s\n' "$_pf_p"
        fi
        _pf_d=${_pf_p%/*}; [ -n "$_pf_d" ] || _pf_d=/
        while [ "$_pf_d" != / ] && [ ! -e "$_pf_d" ]; do _pf_d=${_pf_d%/*}; [ -n "$_pf_d" ] || _pf_d=/; done
        if [ -d "$_pf_d" ] && [ ! -L "$_pf_d" ]; then printf 'dir\t%s\n' "$_pf_d"; fi
    done | sort -u > "$_pf_tmp/targets"

    if [ ! -s "$_pf_tmp/targets" ]; then
        printf 'UNMEASURED preflight: no package paths resolved\n'
        rm -rf "$_pf_tmp"; return 0
    fi

    # 1. attribute flags (one lsattr batch)
    if command -v lsattr >/dev/null 2>&1; then
        cut -f2 "$_pf_tmp/targets" | xargs -d '\n' -r lsattr -d -- > "$_pf_tmp/attrs" 2> "$_pf_tmp/attrs.err" || true
        awk 'NR==FNR {t=index($0, "\t"); k[substr($0, t+1)]=substr($0, 1, t-1); next}
            { s=index($0, " "); a=substr($0, 1, s-1); p=substr($0, s+1); if ((p in k) && a ~ /[ia]/) print k[p] "\t" a "\t" p }' \
            "$_pf_tmp/targets" "$_pf_tmp/attrs" > "$_pf_tmp/flagged"
        while IFS= read -r _pf_p; do
            printf 'UNMEASURED %s\n' "${_pf_p#lsattr: }"
        done < "$_pf_tmp/attrs.err"
        while IFS="	" read -r _pf_kind _pf_attrs _pf_path; do
            _pf_what=IMMUTABLE
            case "$_pf_attrs" in *i*) ;; *) _pf_what=APPEND-ONLY ;; esac
            if [ "$_pf_kind" = file ] && [ "$_pf_what" = IMMUTABLE ] && _nftban_immut_proven "$_pf_path" locked; then
                continue   # NFTBan's own proven flag: unlocked by nftban_immut_unlock_owned
            fi
            if [ "$_pf_kind" = file ] && grep -qxF -- "$_pf_path" "$_pf_conff" 2>/dev/null; then
                printf 'WARN %s conffile %s (%s): blocks only if the new version changes this file\n' "$_pf_what" "$_pf_path" "$_pf_attrs"
                continue
            fi
            printf 'BLOCKED %s %s %s (%s; not set by NFTBan, or ownership not provable)\n' "$_pf_what" "$_pf_kind" "$_pf_path" "$_pf_attrs"
            _pf_rc=1
            [ "$_pf_kind" = dir ] && printf '%s\n' "$_pf_path" >> "$_pf_tmp/dir_reported"
        done < "$_pf_tmp/flagged"
    else
        printf 'UNMEASURED attribute flags on %s paths (lsattr not available)\n' "$(wc -l < "$_pf_tmp/targets" | tr -d ' ')"
    fi

    # 2. read-only mounts and 3. write access, per directory
    # 3. write access asks the KERNEL: the shell builtin `[ -w ]` is faccessat(2)
    # with AT_EACCESS (dash: faccessat2, bash: eaccess), which applies the caller's
    # real privileges (root CAP_DAC_OVERRIDE, ACLs, MAC). v1.235: an external test
    # binary must never decide this. uutils test (rust-coreutils 0.8.0, /usr/bin/test
    # on Ubuntu 26.04) never calls access(2); it does mode-bit arithmetic from statx and
    # ignores root privilege, so it answered "not writable" for 0750 nftban:nftban dirs
    # that root could write (measured on a production host: create+remove succeeded,
    # gnutest and the builtins answered writable) and the upgrade was falsely refused.
    # (BUG-PREFLIGHT-WRITE-DENIED-FALSE-ON-UBUNTU-26-UUTILS-TEST)
    : > "$_pf_tmp/ro_seen"
    awk -F'\t' '$1=="dir" {print $2}' "$_pf_tmp/targets" > "$_pf_tmp/dirs"
    while IFS= read -r _pf_d; do
        grep -qxF -- "$_pf_d" "$_pf_tmp/dir_reported" 2>/dev/null && continue
        _pf_mnt=unmeasured
        if command -v findmnt >/dev/null 2>&1; then
            _pf_tgt=""; _pf_opts=""
            # v1.241 (BUG-UPDATE-WRITE-DENIED-MESSAGE-SAYS-NOT-READONLY-MOUNT): findmnt separates
            # its columns with SPACES. Under the CLI's IFS=$'\n\t' a plain `read` put the whole
            # line in _pf_tgt and left _pf_opts empty, so a read-only mount (systemd
            # ProtectSystem=strict in nftban-update-apply.service) was never seen and every
            # directory was reported as "WRITE-DENIED ... not a read-only mount". IFS is set here.
            IFS=' 	' read -r _pf_tgt _pf_opts <<EOF_FINDMNT
$(findmnt -no TARGET,OPTIONS -T "$_pf_d" 2>/dev/null)
EOF_FINDMNT
            if [ -z "$_pf_tgt" ] || [ -z "$_pf_opts" ]; then
                printf 'UNMEASURED mount options for %s\n' "$_pf_d"
            else
                _pf_mnt=measured
                case ",$_pf_opts," in
                    *,ro,*)
                        if ! grep -qxF -- "$_pf_tgt" "$_pf_tmp/ro_seen"; then
                            printf '%s\n' "$_pf_tgt" >> "$_pf_tmp/ro_seen"
                            printf 'BLOCKED READ-ONLY dir %s (read-only mount %s: %s; systemd ProtectSystem=/ReadOnlyPaths= in the calling unit, or a filesystem mounted read-only)\n' "$_pf_d" "$_pf_tgt" "$_pf_opts"
                            _pf_rc=1
                        fi
                        continue ;;
                esac
            fi
        else
            printf 'UNMEASURED mount options for %s (findmnt not available)\n' "$_pf_d"
        fi
        if [ ! -w "$_pf_d" ]; then
            if [ "$_pf_mnt" = measured ]; then
                printf 'BLOCKED WRITE-DENIED dir %s (no immutable flag and not a read-only mount: permission, ACL or SELinux/AppArmor policy; check the audit log)\n' "$_pf_d"
            else
                printf 'BLOCKED WRITE-DENIED dir %s (no immutable flag; mount options not measured, so a read-only mount is not ruled out: permission, ACL, SELinux/AppArmor policy or a read-only mount)\n' "$_pf_d"
            fi
            _pf_rc=1
        fi
    done < "$_pf_tmp/dirs"

    rm -rf "$_pf_tmp"
    return "$_pf_rc"
}

# nftban_fs_preflight_report -> human guidance after a refusal (stderr).
nftban_fs_preflight_report() {
    {
        printf 'nftban: Nothing was changed. NFTBan never removes a protection it cannot prove it set itself,\n'
        printf 'nftban: and never remounts a filesystem. Treat each path above as protected by its administrator.\n'
        printf 'nftban: IMMUTABLE/APPEND-ONLY: only the administrator responsible for that protection can decide to lift it.\n'
        printf 'nftban:   That is a deliberate removal of one specific protection on one named path (e.g. chattr -i <path>),\n'
        printf 'nftban:   followed by this operation and by re-applying the protection. It is not a repair step.\n'
        printf 'nftban:   An earlier NFTBan version may have set +i on nftban.conf / nft_schema.sh; if installer.log no longer\n'
        printf 'nftban:   proves it, decide yourself whether that flag is NFTBan'\''s before removing it.\n'
        printf 'nftban: READ-ONLY: a read-only mount. If it comes from the calling unit (systemd ProtectSystem=/ReadOnlyPaths=,\n'
        printf 'nftban:   e.g. nftban-update-apply.service), run the update outside that unit; otherwise retry while the filesystem is writable.\n'
        printf 'nftban: WRITE-DENIED: check permissions/ACLs and the audit log.\n'
        printf 'nftban: Inspect: lsattr -d <path>   findmnt -T <path>   ausearch -m AVC -ts recent\n'
    } >&2
}

# Package entry points ---------------------------------------------------------
# nftban_immut_pkg_preflight deb|rpm -> preflight over the INSTALLED manifest (upgrade)
# plus the fixed destination directories (fresh install). rc 1 = refuse.
nftban_immut_pkg_preflight() {
    # v1.241: scratch file; directory choice as in nftban_fs_preflight.
    _pp_d=${TMPDIR:-/tmp}
    if command -v _nftban_scratch_dir >/dev/null 2>&1; then _pp_d=$(_nftban_scratch_dir); fi
    _pp_tmp=$(mktemp -p "$_pp_d" nftban-pkgpre.XXXXXXXXXX 2>/dev/null) || return 0
    case "$1" in
        deb) dpkg-query -W -f='${Conffiles}\n' nftban-core 2>/dev/null | awk 'NF {print $1}' > "$_pp_tmp" || true ;;
        rpm) rpm -qc nftban-core 2>/dev/null > "$_pp_tmp" || true ;;
    esac
    _pp_rc=0
    _pp_out=$( {
        case "$1" in
            deb) dpkg-query -L nftban-core 2>/dev/null || true ;;
            rpm) rpm -ql nftban-core 2>/dev/null | grep '^/' || true ;;
        esac
        _nftban_immut_fixed_dirs
    } | nftban_fs_preflight "$_pp_tmp") || _pp_rc=$?
    rm -f "$_pp_tmp"
    [ -n "$_pp_out" ] && printf '%s\n' "$_pp_out" | sed 's/^/nftban: /' >&2
    if [ "$_pp_rc" -ne 0 ]; then
        nftban_fs_preflight_report
        return 1
    fi
    return 0
}

# -----------------------------------------------------------------------------
# v1.235 C20 (owner D5, 2026-10-06) + forward migration (owner 2026-10-08).
# An upgrade STOPS before a destructive change it cannot preserve and shows the rules.
# Every rule NFTBan itself renders in the ip/ip6 nftban forward chain carries comment
# "nftban:fwd:<id>"; a rule WITHOUT that tag was added outside NFTBan, and the rebuild
# that follows the upgrade erases it. A read failure is UNKNOWN = stop; an absent nft,
# table or chain means there is nothing to erase.
# Migration (owner conditions, 2026-10-08): ONE mapper (here; the CLI uses the same
# code) turns each unmanaged rule into stored records, COVERED, or UNMAPPED, and marks
# every behaviour difference (DIFF). The upgrade proceeds only with the operator's
# approval of THAT plan: NFTBAN_FORWARD_MIGRATE=<plan id> (the id is a hash of the
# shown plan, so a changed plan needs a new approval). Any UNMAPPED rule, any invalid
# existing record or a failed write = STOP before any change. The store is written in
# ONE atomic replace; no rule is deleted here (the rebuild replaces the chain).
# NFTBAN_ACCEPT_FORWARD_RULE_LOSS=1 stays as the D5 last resort (not the chosen path).

_nfw_norm() {
    printf '%s\n' "$1" | sed -E 's/[[:space:]]+# handle [0-9]+$//; s/counter packets [0-9]+ bytes [0-9]+ ?//; s/[[:space:]]+/ /g; s/^ //; s/ $//'
}
_nfw_valid_ifname() {
    case "$1" in ''|*[!A-Za-z0-9_.:-]*) return 1 ;; esac
    [ "${#1}" -le 15 ]
}
_nfw_recognised_bridge() {
    case "$1" in docker0|br-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0 ;; *) return 1 ;; esac
}
_nfw_uplinks() {
    { ip -o -4 route show default 2>/dev/null; ip -o -6 route show default 2>/dev/null; } \
        | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u
}
_nfw_route_dev() {  # <4|6> <prefix> -> devices of the exact route
    ip -o "-$1" route show exact "$2" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u
}

# nftban_forward_unmanaged_rules : "<fam>\t<normalized rule>" per unmanaged rule.
# rc 0 ok, 3 UNKNOWN (a chain could not be read, or no nft binary to read it; reason on stderr).
# F1 (owner 2026-10-08): without nft the kernel cannot be read, so this is UNKNOWN, never "no
# rules". The packages declare nftables before their pre-install script (DEB Pre-Depends, RPM
# Requires(pre)), so the binary is present whenever the package manager runs the preflight.
nftban_forward_unmanaged_rules() {
    command -v nft >/dev/null 2>&1 || { echo "nftban: UNKNOWN: the nft binary is not installed, so the nftban forward chains cannot be read" >&2; return 3; }
    _nfu_rc=0
    for _nfu_fam in ip ip6; do
        if ! _nfu_out=$(nft -a list chain "$_nfu_fam" nftban forward 2>&1); then
            case "$_nfu_out" in *"No such file or directory"*) continue ;; esac
            echo "nftban: UNKNOWN: the $_nfu_fam nftban forward chain could not be read: $_nfu_out" >&2
            _nfu_rc=3; continue
        fi
        printf '%s\n' "$_nfu_out" | grep -E '# handle [0-9]+$' | grep -vE '^[[:space:]]*(table|chain)[[:space:]]' \
            | grep -vF 'comment "nftban:fwd:' | while IFS= read -r _nfu_l; do
                printf '%s\t%s\n' "$_nfu_fam" "$(_nfw_norm "$_nfu_l")"
            done
    done
    return $_nfu_rc
}

# _nfw_map_rule <fam> <rule> <uplinks> : the mapping of ONE unmanaged rule (plan lines).
_nfw_map_rule() {
    _m_fam="$1"; _m_rule="$2"; _m_up="$3"; _m_v=4
    [ "$_m_fam" = ip6 ] && _m_v=6
    case "$_m_rule" in
        "ct state established,related accept"|"ct state related,established accept")
            echo "COVERED by the NFTBan rule nftban:fwd:ct (return path)"
            echo "DIFF bans are evaluated BEFORE the return path: an established flow with a banned peer is cut (owner Q1/Q2)"
            return 0 ;;
        "ip saddr "*" accept"|"ip6 saddr "*" accept")
            _nfw_map_prefix "$_m_v" "$_m_rule" "$_m_up"; return 0 ;;
        "iifname "*)
            _nfw_map_iif "$_m_rule" "$_m_up"; return 0 ;;
    esac
    echo "UNMAPPED no safe equivalent is known for this rule"
}

_nfw_map_prefix() {  # <4|6> <rule> <uplinks>
    _p_pfx=$(printf '%s' "$2" | awk '{print $3}')
    if [ "$2" != "ip saddr $_p_pfx accept" ] && [ "$2" != "ip6 saddr $_p_pfx accept" ]; then
        echo "UNMAPPED not a plain source-prefix accept"; return 0
    fi
    _p_devs=$(_nfw_route_dev "$1" "$_p_pfx")
    _p_n=$(printf '%s\n' "$_p_devs" | grep -c . || true)
    if [ "$_p_n" -ne 1 ]; then echo "UNMAPPED $_p_pfx is not the network of exactly one interface (found: ${_p_devs:-none})"; return 0; fi
    if ! _nfw_recognised_bridge "$_p_devs"; then echo "UNMAPPED $_p_pfx belongs to $_p_devs, not a recognised and tested Docker bridge"; return 0; fi
    if [ -z "$3" ]; then echo "UNMAPPED no default-route uplink to bind egress of $_p_devs to"; return 0; fi
    echo "RECORD egress|$_p_devs"
    # The uplink list is space-separated; split on a space whatever IFS the caller set (the CLI runs
    # under strict.sh IFS=$'\n\t': without this the CLI and the package printed different plan ids).
    _p_ifs=$IFS; IFS=' '
    for _p_u in $3; do echo "RECORD uplink|$_p_u"; done
    IFS=$_p_ifs
    echo "DIFF NOT EQUIVALENT: the old rule accepted every forwarded packet with source $_p_pfx, to ANY interface; the records accept only traffic from $_p_devs to the uplink(s) $3 (replies via the return path). Traffic from $_p_pfx to other interfaces (other bridges, VPN, LAN), and packets with source $_p_pfx arriving on another interface, will be DROPPED."
}

_nfw_map_iif() {  # <rule> <uplinks>
    _i_words=$(printf '%s' "$1" | wc -w | tr -d ' ')
    _i_iif=$(printf '%s' "$1" | awk '{gsub(/"/,"",$2); print $2}'); _i_oif=""
    if [ "$_i_words" -eq 3 ] && [ "$(printf '%s' "$1" | awk '{print $3}')" = accept ]; then
        :
    elif [ "$_i_words" -eq 5 ] && [ "$(printf '%s' "$1" | awk '{print $3" "$5}')" = "oifname accept" ]; then
        _i_oif=$(printf '%s' "$1" | awk '{gsub(/"/,"",$4); print $4}')
    else
        echo "UNMAPPED unsupported iifname rule shape"; return 0
    fi
    if ! _nfw_valid_ifname "$_i_iif" || ! _nfw_recognised_bridge "$_i_iif"; then
        echo "UNMAPPED $_i_iif is not a recognised and tested Docker bridge"; return 0
    fi
    if [ -n "$_i_oif" ]; then
        _nfw_valid_ifname "$_i_oif" || { echo "UNMAPPED invalid interface $_i_oif"; return 0; }
        echo "RECORD egress|$_i_iif"; echo "RECORD uplink|$_i_oif"
        echo "DIFF uplink $_i_oif becomes an uplink for EVERY allowed bridge, not only $_i_iif"
        return 0
    fi
    [ -n "$2" ] || { echo "UNMAPPED no default-route uplink"; return 0; }
    echo "RECORD egress|$_i_iif"
    _i_ifs=$IFS; IFS=' '   # space-separated list, independent of the caller's IFS (see _nfw_map_prefix)
    for _i_u in $2; do echo "RECORD uplink|$_i_u"; done
    IFS=$_i_ifs
    echo "DIFF NOT EQUIVALENT: the old rule accepted $_i_iif to ANY interface; the records accept $_i_iif to the uplink(s) $2 only"
}

# nftban_forward_migration_plan <rules> : prints the plan; rc 1 when any rule is UNMAPPED.
#   RULE <fam> <rule> | RECORD <record> | COVERED <what> | DIFF <text> | UNMAPPED <why>
nftban_forward_migration_plan() {
    _nfp_up=$(_nfw_uplinks | tr '\n' ' '); _nfp_up="${_nfp_up% }"
    _nfp_tab=$(printf '\t')
    _nfp_out=$(printf '%s\n' "$1" | while IFS="$_nfp_tab" read -r _nfp_fam _nfp_rule; do
        [ -n "$_nfp_rule" ] || continue
        echo "RULE $_nfp_fam $_nfp_rule"
        _nfw_map_rule "$_nfp_fam" "$_nfp_rule" "$_nfp_up"
    done)
    printf '%s\n' "$_nfp_out"
    _nfp_nl='
'
    case "${_nfp_nl}${_nfp_out}" in *"${_nfp_nl}UNMAPPED "*) return 1 ;; esac
    return 0
}

nftban_forward_plan_id() { printf '%s\n' "$1" | sha256sum | cut -c1-12; }

# _nfw_store_valid <store> : strict check of the existing store before it is rewritten.
# v1.241 S1: route rows (route|<4|6>|<in>|<src>|<out>|<dst>|<proto>|<ports>|<action>[|comment|date[|label]])
# are valid records here too; their field rules are checked by nftban_forward_valid_record.
# v1.241: an egress row may carry the 5th field written by v1.241 development builds
# (egress|<if>|<comment>|<date>|<5th>), which nftban_forward_valid_record reads and ignores;
# before this, an approved migration on such a store STOPPED as "invalid record".
_nfw_store_valid() {
    [ -e "$1" ] || return 0
    [ -r "$1" ] || return 1
    # Whole-output capture (no early-exit reader): a non-empty remainder is an invalid line.
    _nfs_bad=$(grep -vE '^[[:space:]]*(#.*)?$' "$1" \
        | grep -vE '^(egress|uplink)\|[A-Za-z0-9_.:-]{1,15}(\|[^|]*){0,2}$|^egress\|[A-Za-z0-9_.:-]{1,15}(\|[^|]*){3}$' \
        | grep -vE '^publish\|(tcp|udp)\|[1-9][0-9]{0,4}\|[46]\|[0-9a-fA-F.:/]+(\|[^|]*){0,2}$|^publish\|(tcp|udp)\|[1-9][0-9]{0,4}\|[46]\|any(\|[^|]*){0,2}$' \
        | grep -vE '^hostzone\|[A-Za-z0-9_.:-]{1,15}(\|[^|]*){0,2}$' \
        | grep -vE '^route\|[46]\|[A-Za-z0-9_.:-]{1,15}\|[0-9a-fA-Fny.:/]+\|[A-Za-z0-9_.:-]{1,15}\|[0-9a-fA-Fny.:/]+\|(tcp|udp|icmp|any)\|(any|[0-9,-]+)\|(accept|drop)((\|[^|]*){0,2}|(\|[^|]*){2}\|[a-z0-9._-]{0,24})$') || :
    [ -z "$_nfs_bad" ]
}

# nftban_forward_apply_plan <plan> : appends the plan's records (deduplicated, existing kept)
# in ONE atomic replace. rc 0 written, 1 refused/failed (nothing changed).
nftban_forward_apply_plan() {
    _nfa_store="${NFTBAN_CONFIG_DIR:-/etc/nftban}/forward.d/forward.conf"
    _nfa_dir=$(dirname "$_nfa_store")
    if ! _nfw_store_valid "$_nfa_store"; then
        echo "nftban: STOP: $_nfa_store holds an invalid record; nothing changed" >&2; return 1
    fi
    mkdir -p "$_nfa_dir" 2>/dev/null || { echo "nftban: STOP: cannot create $_nfa_dir; nothing changed" >&2; return 1; }
    _nfa_tmp=$(mktemp "$_nfa_store.XXXXXX" 2>/dev/null) || { echo "nftban: STOP: cannot write in $_nfa_dir; nothing changed" >&2; return 1; }
    _nfa_now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    _nfa_id=$(nftban_forward_plan_id "$1")
    {
        [ -e "$_nfa_store" ] && cat "$_nfa_store"
        # v1.235 K9: the APPROVED plan id, in the same atomic write as its records. A later
        # rebuild/reset/update proceeds without re-approval only for THIS plan (changed rules =
        # new plan id = STOP again).
        if ! { [ -e "$_nfa_store" ] && grep -qxF "# nftban:approved-plan $_nfa_id" "$_nfa_store"; }; then
            printf '# nftban:approved-plan %s\n' "$_nfa_id"
        fi
        printf '%s\n' "$1" | sed -n 's/^RECORD //p' | sort -u | while IFS= read -r _r; do
            [ -e "$_nfa_store" ] && awk -F'|' -v k="$_r" '{split(k,a,"|"); if ($1==a[1] && $2==a[2]) f=1} END{exit f?0:1}' "$_nfa_store" && continue
            printf '%s|migrated from an unmanaged forward rule|%s\n' "$_r" "$_nfa_now"
        done
    } > "$_nfa_tmp" || { rm -f "$_nfa_tmp"; echo "nftban: STOP: write failed; nothing changed" >&2; return 1; }
    if ! _nfw_store_valid "$_nfa_tmp"; then rm -f "$_nfa_tmp"; echo "nftban: STOP: the migrated store would be invalid; nothing changed" >&2; return 1; fi
    chmod 0640 "$_nfa_tmp" 2>/dev/null || true; chgrp nftban "$_nfa_tmp" 2>/dev/null || true
    mv -f "$_nfa_tmp" "$_nfa_store" || { rm -f "$_nfa_tmp"; echo "nftban: STOP: could not install $_nfa_store; nothing changed" >&2; return 1; }
    return 0
}

# _nfw_plan_approved <plan> <id>: 0 when <id> was approved earlier (marker in the store) AND
# every RECORD of the plan is stored. The records exist only through that approval.
_nfw_plan_approved() {
    _npa_store="${NFTBAN_CONFIG_DIR:-/etc/nftban}/forward.d/forward.conf"
    [ -r "$_npa_store" ] || return 1
    grep -qxF "# nftban:approved-plan $2" "$_npa_store" || return 1
    _npa_recs=$(printf '%s\n' "$1" | sed -n 's/^RECORD //p')
    _npa_ifs=$IFS; IFS='
'
    for _npa_r in $_npa_recs; do
        if ! awk -F'|' -v k="$_npa_r" '{split(k,a,"|"); if ($1==a[1] && $2==a[2] && (a[3]=="" || ($3==a[3] && $4==a[4] && $5==a[5]))) f=1} END{exit f?0:1}' "$_npa_store"; then
            IFS=$_npa_ifs; return 1
        fi
    done
    IFS=$_npa_ifs
    return 0
}

# >>> NFTBAN_ENABLED reader (v1.235 K2, owner 2026-10-08) >>>
# The ONE meaning of NFTBAN_ENABLED, POSIX sh so the SAME text also runs in the DEB preinst / RPM
# %pre. ONE SOURCE: this block in lib/nftban_immutable_owned.sh (inlined into the package
# scripts); build/generate-immutable-owned-blocks.sh writes it into lib/service_control.sh and
# helpers/nftban-boot-early.sh and its --check (CI) fails on any divergence. The Go twin is
# configloader.ParseSwitch / MasterSwitch. Cases: scripts/ci/data/master-switch-cases.tsv.
_nftban_switch_word() {  # <declared value> -> on | off | invalid
    _nsw_v=$1
    _nsw_v=${_nsw_v#"${_nsw_v%%[![:space:]]*}"}; _nsw_v=${_nsw_v%"${_nsw_v##*[![:space:]]}"}
    case $_nsw_v in
        \"*|\'*)
            _nsw_q=${_nsw_v%"${_nsw_v#?}"}; _nsw_v=${_nsw_v#?}
            case $_nsw_v in *"$_nsw_q"*) _nsw_v=${_nsw_v%%"$_nsw_q"*} ;; *) echo invalid; return 0 ;; esac ;;
        *[[:space:]]*)
            # an unquoted value ends at whitespace followed by "#" (a trailing comment)
            _nsw_t=${_nsw_v%%[[:space:]]*}; _nsw_r=${_nsw_v#"$_nsw_t"}
            _nsw_r=${_nsw_r#"${_nsw_r%%[![:space:]]*}"}
            case $_nsw_r in \#*) _nsw_v=$_nsw_t ;; esac ;;
    esac
    _nsw_v=${_nsw_v#"${_nsw_v%%[![:space:]]*}"}; _nsw_v=${_nsw_v%"${_nsw_v##*[![:space:]]}"}
    case $_nsw_v in
        [Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|1|[Oo][Nn]) echo on ;;
        [Ff][Aa][Ll][Ss][Ee]|[Nn][Oo]|0|[Oo][Ff][Ff]) echo off ;;
        *) echo invalid ;;
    esac
}
# _nftban_switch_state_files <file>... : the STORED choice from these files (last declaration
# wins; absent key = the documented default, on). Prints "on", "off",
# "invalid<TAB><value><TAB><file>" or "unknown<TAB><TAB><file>" (K2-c: a file that EXISTS but is
# not a regular file, or whose READ fails, is UNKNOWN and wins: the choice was not read). The
# read itself is the authority (owner 2026-10-08): a permission bit or test -r does not prove
# that this process (root included) can read the file; cat's exit status does.
_nftban_switch_state_files() {
    _nss_st=on; _nss_raw=; _nss_file=; _nss_unread=
    for _nss_f in "$@"; do
        [ -e "$_nss_f" ] || [ -L "$_nss_f" ] || continue
        if [ ! -f "$_nss_f" ]; then _nss_unread=$_nss_f; continue; fi
        if ! _nss_c=$(cat -- "$_nss_f" 2>/dev/null); then _nss_unread=$_nss_f; continue; fi
        while IFS= read -r _nss_l || [ -n "$_nss_l" ]; do
            _nss_l=${_nss_l#"${_nss_l%%[![:space:]]*}"}
            case $_nss_l in
                NFTBAN_ENABLED=*) _nss_raw=${_nss_l#NFTBAN_ENABLED=}; _nss_file=$_nss_f
                                  _nss_st=$(_nftban_switch_word "$_nss_raw") ;;
            esac
        done <<_NFTBAN_SWITCH_EOF_
$_nss_c
_NFTBAN_SWITCH_EOF_
    done
    if [ -n "$_nss_unread" ]; then printf 'unknown\t\t%s\n' "$_nss_unread"
    elif [ "$_nss_st" = invalid ]; then printf 'invalid\t%s\t%s\n' "$_nss_raw" "$_nss_file"
    else printf '%s\n' "$_nss_st"; fi
}
# <<< NFTBAN_ENABLED reader <<<

# nftban_master_switch_preflight [context] : v1.235 K2/K2-c (owner 2026-10-08). The package
# pre-install check (DEB preinst / RPM %pre) stops BEFORE any change by this package when the
# stored master switch is INVALID or UNKNOWN; an ABSENT setting keeps the agreed default (on).
# Returns 0 = proceed, 1 = stop. Same words as lib/service_control.sh and the Go SwitchProblem.
nftban_master_switch_preflight() {
    _nmp_ctx=${1:-install/upgrade}; _nmp_d=${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d
    _nmp_s=$(_nftban_switch_state_files "$_nmp_d/services.conf" "$_nmp_d/services.conf.local")
    _nmp_t=$(printf '\t')
    _nmp_st=${_nmp_s%%"$_nmp_t"*}; _nmp_r=${_nmp_s#*"$_nmp_t"}; _nmp_raw=${_nmp_r%%"$_nmp_t"*}; _nmp_f=${_nmp_r#*"$_nmp_t"}
    case $_nmp_st in
        on|off) return 0 ;;
        invalid) echo "nftban: ${_nmp_ctx} STOPPED before any change: NFTBan master switch is INVALID (NFTBAN_ENABLED=${_nmp_raw} in ${_nmp_f}: set it to true or false)." >&2 ;;
        *) echo "nftban: ${_nmp_ctx} STOPPED before any change: NFTBan master switch is UNKNOWN (${_nmp_f} exists but could not be read: make it a readable file)." >&2 ;;
    esac
    echo "nftban: the installed version (if any), its rules and its boot configuration are untouched; fix the setting and repeat the ${_nmp_ctx}." >&2
    return 1
}

# nftban_module_switch_preflight <installed version> : v1.238 D1/D2 (owner 2026-11-23). v1.238 resolves
# the DDoS / PortScan / BotGuard enable switches with ONE rule (module main.conf < main.conf.local <
# central nftban.conf.local, an explicit central value wins; true|yes|1|on|enabled) and fixes the
# BotGuard daemon, which ignored every central HTTP_BOT* key. Before the upgrade changes what this host
# enforces, compare what the installed version's rule resolves from these files (versions before 1.238
# apply module files only: DDoS/PortScan via the rebuild's shell gate table, BotGuard via the daemon
# table true|yes|1|on) with the new one. This is a config resolution, not a kernel observation: a failed
# rebuild on the old version can leave the kernel elsewhere (lab4 2026-11-23: rollback after PortScan).
# Agree -> proceed. Differ -> STOP before any change, name module, key and files, and say how to resolve
# with a text editor (the installed CLI predates the new rule). Upgrades from >= 1.238 and installs
# without a previous version are not affected. Returns 0 = proceed, 1 = stop.
_nmsp_val() { # <file> <key> -> last value, quotes/comment stripped; rc 1 when not defined
    [ -r "$1" ] || return 1
    _nmsp_l=$(grep -E "^[[:space:]]*$2=" "$1" 2>/dev/null | tail -n 1)
    [ -n "$_nmsp_l" ] || return 1
    _nmsp_l=${_nmsp_l#*=}
    case $_nmsp_l in
        \"*) _nmsp_l=${_nmsp_l#\"}; _nmsp_l=${_nmsp_l%%\"*} ;;
        \'*) _nmsp_l=${_nmsp_l#\'}; _nmsp_l=${_nmsp_l%%\'*} ;;
        *)   _nmsp_l=${_nmsp_l%%#*}; _nmsp_l=$(printf '%s' "$_nmsp_l" | tr -d '[:space:]') ;;
    esac
    printf '%s' "$_nmsp_l"
}
_nmsp_on() { # <value> <table: new|bgold>
    _nmsp_lc=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
    case $2:$_nmsp_lc in
        new:true|new:yes|new:1|new:on|new:enabled) return 0 ;;
        bgold:true|bgold:yes|bgold:1|bgold:on) return 0 ;;
    esac
    return 1
}
nftban_module_switch_preflight() {
    _nmsp_old=${1:-}
    [ -n "$_nmsp_old" ] || return 0
    _nmsp_maj=${_nmsp_old%%.*}; _nmsp_rest=${_nmsp_old#*.}; _nmsp_min=${_nmsp_rest%%.*}
    case "$_nmsp_maj$_nmsp_min" in *[!0-9]*|'') return 0 ;; esac
    if [ "$_nmsp_maj" -gt 1 ] || { [ "$_nmsp_maj" -eq 1 ] && [ "$_nmsp_min" -ge 238 ]; }; then return 0; fi
    _nmsp_d=${NFTBAN_CONFIG_DIR:-/etc/nftban}; _nmsp_c=$_nmsp_d/nftban.conf.local; _nmsp_stop=0
    for _nmsp_m in ddos portscan botguard; do
        case $_nmsp_m in ddos) _nmsp_k=DDOS_ENABLED; _nmsp_t=new; _nmsp_n=DDoS ;;
                         portscan) _nmsp_k=PORTSCAN_ENABLED; _nmsp_t=new; _nmsp_n=PortScan ;;
                         botguard) _nmsp_k=HTTP_BOTGUARD_ENABLED; _nmsp_t=bgold; _nmsp_n=BotGuard ;; esac
        _nmsp_b=$_nmsp_d/conf.d/$_nmsp_m/main.conf; _nmsp_mv=""; _nmsp_mf=""
        for _nmsp_f in "$_nmsp_b" "$_nmsp_b.local"; do
            if _nmsp_x=$(_nmsp_val "$_nmsp_f" "$_nmsp_k"); then _nmsp_mv=$_nmsp_x; _nmsp_mf=$_nmsp_f; fi
        done
        _nmsp_v=$_nmsp_mv; _nmsp_vf=$_nmsp_mf
        if _nmsp_x=$(_nmsp_val "$_nmsp_c" "$_nmsp_k"); then _nmsp_v=$_nmsp_x; _nmsp_vf=$_nmsp_c; fi
        if _nmsp_on "$_nmsp_mv" "$_nmsp_t"; then _nmsp_o=ON; else _nmsp_o=OFF; fi
        if _nmsp_on "$_nmsp_v" new; then _nmsp_w=ON; else _nmsp_w=OFF; fi
        if [ "$_nmsp_o" != "$_nmsp_w" ]; then
            _nmsp_stop=1
            echo "nftban:   $_nmsp_n ($_nmsp_k): installed version resolves $_nmsp_o (\"$_nmsp_mv\" in ${_nmsp_mf:-defaults}); v1.238 resolves $_nmsp_w (\"$_nmsp_v\" in ${_nmsp_vf:-defaults})." >&2
            if [ "$_nmsp_vf" = "$_nmsp_c" ]; then
                echo "nftban:     to keep $_nmsp_n $_nmsp_o: delete the $_nmsp_k line from $_nmsp_c" >&2
                echo "nftban:     to apply $_nmsp_w: set $_nmsp_k=\"$_nmsp_v\" in $_nmsp_b.local" >&2
            else
                echo "nftban:     to keep $_nmsp_n $_nmsp_o: set $_nmsp_k=\"$(_nmsp_on "$_nmsp_mv" "$_nmsp_t" && echo true || echo false)\" in $_nmsp_b.local" >&2
            fi
        fi
    done
    # BotGuard: central HTTP_BOT* keys are ignored before 1.238 and apply after it. Only keys whose
    # value differs from what the module files give today change behaviour.
    if [ -r "$_nmsp_c" ]; then
        _nmsp_bb=$_nmsp_d/conf.d/botguard/main.conf
        for _nmsp_k in $(grep -oE '^[[:space:]]*HTTP_BOT[A-Z0-9_]*=' "$_nmsp_c" 2>/dev/null | tr -d ' \t=' | sort -u); do
            [ "$_nmsp_k" = HTTP_BOTGUARD_ENABLED ] && continue
            _nmsp_cv=$(_nmsp_val "$_nmsp_c" "$_nmsp_k") || continue
            _nmsp_mv=""; _nmsp_set=0
            for _nmsp_f in "$_nmsp_bb" "$_nmsp_bb.local"; do
                if _nmsp_x=$(_nmsp_val "$_nmsp_f" "$_nmsp_k"); then _nmsp_mv=$_nmsp_x; _nmsp_set=1; fi
            done
            [ "$_nmsp_set" -eq 1 ] && [ "$_nmsp_mv" = "$_nmsp_cv" ] && continue
            _nmsp_stop=1
            echo "nftban:   BotGuard $_nmsp_k: set in $_nmsp_c (ignored before 1.238) and different from the BotGuard files; it will take effect after the upgrade." >&2
            echo "nftban:     to keep the installed behaviour: delete the $_nmsp_k line from $_nmsp_c — to apply it: copy that line to $_nmsp_bb.local" >&2
        done
    fi
    [ "$_nmsp_stop" -eq 0 ] && return 0
    echo "nftban: upgrade STOPPED before any change: v1.238 resolves the module settings above differently on this host (see each line)." >&2
    echo "nftban: nothing was changed; the installed version keeps running. Edit the files as shown (any text editor), then repeat the upgrade." >&2
    return 1
}

# nftban_lock_bridge_preflight <install|upgrade> [installed version] : v1.239 (owner 2026-11-30,
# SEC-LEGACY-RUN-NFTBAN-LOCKS-STILL-TAKEN-SERVICE-ACCOUNT-CAN-HOLD). From v1.239 the root locks
# nft_operations.lock, session_whitelist.lock and maintenance.lock are taken ONLY in the root-only
# /run/nftban-writers. Versions before 1.238 take them only in /run/nftban, so a rebuild or
# maintenance run of such a version still active during the package transaction would not exclude
# the new code. Every 1.238.x release takes both copies, so 1.238.x is the upgrade bridge.
# The installed version is the one the package manager reports (DEB preinst: dpkg's old-version
# argument; RPM %pre: the old package's /usr/lib/nftban/VERSION, as for the module-switch check).
# install -> 0. upgrade: >= 1.238 -> 0; older, or not determinable -> 1 with the one message,
# before this package changes anything.
nftban_lock_bridge_preflight() {
    [ "${1:-}" = upgrade ] || return 0
    _nlb_v=${2:-}
    _nlb_v=${_nlb_v#*:}
    _nlb_v=${_nlb_v%%[-~+]*}
    _nlb_maj=${_nlb_v%%.*}; _nlb_rest=${_nlb_v#*.}; _nlb_min=${_nlb_rest%%.*}
    case $_nlb_v in *.*) ;; *) _nlb_maj="" ;; esac
    case "$_nlb_maj:$_nlb_min" in
        *[!0-9:]*|:*|*:) ;;
        *) if [ "$_nlb_maj" -gt 1 ] || { [ "$_nlb_maj" -eq 1 ] && [ "$_nlb_min" -ge 238 ]; }; then
               return 0
           fi ;;
    esac
    echo "Install NFTBan v1.238.4 and let any active rebuild or maintenance job finish. Then retry the v1.239 upgrade." >&2
    return 1
}

# Shared entry point: package (DEB preinst / RPM %pre) AND every CLI path that replaces the
# forward chain (firewall rebuild/init/reload/reset/restore/takeover, update git/local).
# $1 = what is stopped (default: the package install/upgrade). Returns 0 = proceed, 1 = stop.
nftban_forward_unmanaged_preflight() {
    _nfw_ctx="${1:-install/upgrade}"
    _nfw_rc=0
    _nfw_rules=$(nftban_forward_unmanaged_rules) || _nfw_rc=$?
    if [ "$_nfw_rc" -ne 0 ]; then
        [ "${NFTBAN_ACCEPT_FORWARD_RULE_LOSS:-}" = "1" ] && { echo "nftban: NFTBAN_ACCEPT_FORWARD_RULE_LOSS=1: proceeding despite an UNKNOWN forward chain." >&2; return 0; }
        echo "nftban: ${_nfw_ctx} STOPPED before any change (forward chain UNKNOWN: the kernel could not be read (reason above), so NFTBan cannot prove there is nothing to preserve)." >&2
        return 1
    fi
    [ -n "$_nfw_rules" ] || return 0
    _nfw_plan_rc=0
    _nfw_plan=$(nftban_forward_migration_plan "$_nfw_rules") || _nfw_plan_rc=$?
    _nfw_id=$(nftban_forward_plan_id "$_nfw_plan")
    if [ "$_nfw_plan_rc" -eq 0 ] && _nfw_plan_approved "$_nfw_plan" "$_nfw_id"; then
        echo "nftban: forward rules NFTBan did not create are covered by the stored allows of plan $_nfw_id (approved earlier): ${_nfw_ctx} proceeds; they are replaced by the managed rules." >&2
        return 0
    fi
    echo "nftban: the nftban forward chain holds rules NFTBan did not create; ${_nfw_ctx} would ERASE them." >&2
    echo "nftban: migration plan $_nfw_id (old rule -> stored record; every DIFF changes behaviour):" >&2
    printf '%s\n' "$_nfw_plan" | sed 's/^/    /' >&2
    if [ "$_nfw_plan_rc" -eq 0 ] && [ "${NFTBAN_FORWARD_MIGRATE:-}" = "$_nfw_id" ]; then
        if nftban_forward_apply_plan "$_nfw_plan"; then
            echo "nftban: plan $_nfw_id approved and recorded in ${NFTBAN_CONFIG_DIR:-/etc/nftban}/forward.d/forward.conf; continuing." >&2
            return 0
        fi
        echo "nftban: ${_nfw_ctx} STOPPED before any change." >&2
        return 1
    fi
    if [ "${NFTBAN_ACCEPT_FORWARD_RULE_LOSS:-}" = "1" ]; then
        echo "nftban: NFTBAN_ACCEPT_FORWARD_RULE_LOSS=1: the administrator accepts the loss of the rules above; continuing." >&2
        return 0
    fi
    echo "nftban: ${_nfw_ctx} STOPPED before any change; the installed version (if any) and the live rules are untouched." >&2
    if [ "$_nfw_plan_rc" -ne 0 ]; then
        echo "nftban: at least one rule has no safe equivalent (UNMAPPED above): it cannot be migrated automatically." >&2
    elif [ -n "${NFTBAN_FORWARD_MIGRATE:-}" ]; then
        echo "nftban: NFTBAN_FORWARD_MIGRATE='${NFTBAN_FORWARD_MIGRATE}' does not match this plan ($_nfw_id): review the plan above." >&2
    else
        echo "nftban: to approve EXACTLY this plan (including every DIFF), repeat the ${_nfw_ctx} with:" >&2
        if [ "$_nfw_ctx" = "install/upgrade" ]; then
            echo "nftban:     NFTBAN_FORWARD_MIGRATE=$_nfw_id <your package install/upgrade command>" >&2
        else
            echo "nftban:     NFTBAN_FORWARD_MIGRATE=$_nfw_id ${_nfw_ctx}" >&2
            echo "nftban: or record it first: nftban firewall forward migrate --confirm $_nfw_id   (then repeat: ${_nfw_ctx})" >&2
        fi
    fi
    return 1
}

# v1.242 (owner 2026-12-28): NFTBan never stops, disables or changes another firewall.
# A new installation and nftban enable find it, back it up, say so and stop.
# Only services and their own switch are read, no rules: installed but switched-off tools, left-over
# configuration files, nftables itself and container networking are no conflict.
_nxf_unit() { # <unit>... -> "running" or "boot" (starts at the next boot); rc 1: neither
    for _nxf_u in "$@"; do
        systemctl is-active --quiet "$_nxf_u" >/dev/null 2>&1 && { echo running; return 0; }
    done
    for _nxf_u in "$@"; do
        systemctl is-enabled --quiet "$_nxf_u" >/dev/null 2>&1 && { echo boot; return 0; }
    done
    return 1
}
# One line per other firewall: "<name> running" or "<name> boot".
nftban_exclusive_firewall_conflicts() {
    # ufw.service is active also when ufw is switched off: its own switch decides.
    if command -v ufw >/dev/null 2>&1 && grep -Eiq "^[[:space:]]*ENABLED=[\"']?yes" "${NFTBAN_XF_ROOT:-}/etc/ufw/ufw.conf" 2>/dev/null \
       && [ "$(systemctl is-enabled ufw.service 2>/dev/null)" != masked ]; then
        echo "ufw $(_nxf_unit ufw.service || echo running)"
    fi
    _nxf_s=$(_nxf_unit firewalld.service) && echo "firewalld $_nxf_s"
    _nxf_s=$(_nxf_unit csf.service lfd.service) && echo "CSF $_nxf_s"
    _nxf_s=$(_nxf_unit iptables.service ip6tables.service netfilter-persistent.service) && echo "iptables $_nxf_s"
    return 0
}
# Copy of the configuration and the loaded rules in a new folder only root can read. Prints the
# folder; rc 1 with the reason on stdout when it is not complete. Changes no firewall.
_nxf_backup() {
    _nxf_d=$(umask 077; mktemp -d "${NFTBAN_XF_BACKUP_BASE:-/root}/nftban-firewall-backup-$(date -u +%Y%m%d_%H%M%S)-XXXXXX" 2>/dev/null) \
        || { echo "no folder could be made in ${NFTBAN_XF_BACKUP_BASE:-/root}"; return 1; }
    (
        umask 077
        mkdir "$_nxf_d/files" || exit 1
        cd "${NFTBAN_XF_ROOT:-}/" || exit 1
        for _nxf_p in etc/ufw etc/default/ufw etc/firewalld etc/csf etc/sysconfig/iptables etc/sysconfig/ip6tables etc/iptables; do
            [ -e "$_nxf_p" ] || continue
            cp -a --parents -- "$_nxf_p" "$_nxf_d/files/" || exit 1
            find "$_nxf_p" -type f -exec sha256sum {} + >> "$_nxf_d/SHA256SUMS" || exit 1
        done
        for _nxf_c in "nft list ruleset" iptables-save ip6tables-save; do
            command -v "${_nxf_c%% *}" >/dev/null 2>&1 || continue
            case "$_nxf_c" in
                nft*) nft list ruleset > "$_nxf_d/nft-ruleset.txt" || exit 1 ;;
                *)    "$_nxf_c" > "$_nxf_d/$_nxf_c.txt" || exit 1 ;;
            esac
        done
        [ -s "$_nxf_d/SHA256SUMS" ] || exit 0
        cd "$_nxf_d/files" && sha256sum -c --status ../SHA256SUMS
    ) >/dev/null 2>&1 || { echo "the copy in $_nxf_d is not complete"; return 1; }
    echo "$_nxf_d"
}
# nftban_exclusive_firewall_preflight <Installation|Activation>: rc 0 without another firewall;
# else backup, message, rc 1. Nothing is stopped, disabled or changed.
nftban_exclusive_firewall_preflight() {
    _nxf_list=$(nftban_exclusive_firewall_conflicts)
    [ -n "$_nxf_list" ] || return 0
    _nxf_names=$(printf '%s\n' "$_nxf_list" | awk '{printf "%s%s", (NR > 1 ? ", " : ""), $1}')
    _nxf_boot=$(printf '%s\n' "$_nxf_list" | awk '$2 == "boot" {printf "%s%s", (n++ ? ", " : ""), $1}')
    if _nxf_where=$(_nxf_backup); then _nxf_res=SUCCESS; else _nxf_res="FAILED ($_nxf_where)"; _nxf_where=none; fi
    {
        echo ""
        echo "NFTBan — $1 Stopped"
        echo "══════════════════════════════════════════════"
        echo ""
        echo "Conflicting firewall detected: $_nxf_names"
        echo ""
        echo "NFTBan requires exclusive firewall management."
        echo ""
        echo "Existing configuration backup: $_nxf_res"
        echo "Backup location: $_nxf_where"
        echo ""
        if printf '%s\n' "$_nxf_list" | grep ' running$' >/dev/null; then echo "Your existing firewall remains active."; fi
        [ -z "$_nxf_boot" ] || echo "Not running now, but set to start at the next boot: $_nxf_boot"
        echo "No firewall rules have been modified."
        echo ""
        echo "Please resolve the firewall conflict manually"
        echo "before continuing $(printf '%s' "$1" | tr 'IA' 'ia')."
        echo ""
        echo "Ensure you have recovery access before making"
        echo "changes to your existing firewall."
        echo ""
    } >&2
    return 1
}
