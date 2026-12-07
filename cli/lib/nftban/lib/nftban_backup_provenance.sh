#!/usr/bin/env bash
# =============================================================================
# NFTBan - backup provenance: verify a firewall backup before it is trusted
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_backup_provenance"
# meta:type="lib"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="v1.240 (owner 2026-12-07): verify the conflicts --fix / takeover backups under /var/lib/nftban/backup (complete, checksums match, root-owned, not writable by nftban) and mark old backups 'provenance unverified' in their RESTORE. Used by the conflicts --fix writer (before disabling anything), nftban permissions enforce and nftban health."
# meta:inventory.files="/var/lib/nftban/backup"
# meta:inventory.binaries="find,sha256sum,grep"
# meta:inventory.env_vars="NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root (--mark); read-only otherwise"
# =============================================================================
# Sourced library: defines functions only, changes no shell option.

# nftban_backup_verify <dir> [owner] — rc 0 when the backup is complete (MANIFEST, RESTORE,
# SHA256SUMS non-empty), its checksums match, and nothing in it can be changed by the nftban account:
#   - the backup directory itself: owned by <owner>, no group/other access at all (0700)
#   - every entry: owned by <owner>
#   - every file: no other-write, no group-write when the group is nftban
# (inner directories copied with cp -a --parents keep their source mode, e.g. /tmp 1777 in a test,
# but are unreachable for anyone but <owner> behind the 0700 top directory).
# <owner> defaults to root (the production writers are root processes; a writer passes its own account).
# rc 1 prints the reasons on stdout. v1.240 (owner 2026-12-07); the Go installer's
# switchop.VerifyBackup applies the same rule.
nftban_backup_verify() {
    local dir="$1" own="${2:-root}" bad="" u g m t p f
    for f in MANIFEST RESTORE SHA256SUMS; do
        [[ -s "$dir/$f" ]] || bad+="$f missing or empty; "
    done
    while IFS=' ' read -r u g m t p; do
        [[ -n "$p" ]] || continue
        if [[ "$u" != "$own" ]]; then bad+="$p owned by $u; "; continue; fi
        if [[ "$p" == "$dir" ]]; then
            (( (8#$m & 8#077) == 0 )) || bad+="$p is not 0700; "
            continue
        fi
        [[ "$t" == f ]] || continue
        if (( (8#$m & 8#002) != 0 )); then bad+="$p writable by others; "
        elif [[ "$g" == nftban ]] && (( (8#$m & 8#020) != 0 )); then bad+="$p writable by group nftban; "; fi
    done < <(find "$dir" -printf '%u %g %m %y %p\n' 2>/dev/null)
    if [[ -s "$dir/SHA256SUMS" ]] && ! sha256sum --quiet -c "$dir/SHA256SUMS" >/dev/null 2>&1; then
        bad+="checksums do not match; "
    fi
    [[ -z "$bad" ]] && return 0
    printf '%s\n' "${bad%; }"
    return 1
}

# Marker prepended to the RESTORE of a backup whose provenance cannot be verified.
_NFTBAN_BACKUP_UNVERIFIED_LINE="# PROVENANCE UNVERIFIED — review the content before restore (written before v1.240 or changed since: no matching checksum list, or files were owned/writable by the nftban account; a chown fixes the owner, not the content)"

# nftban_backup_unverified [--mark] — list the conflicts_fix_* backups whose provenance is not
# verified (no or mismatching SHA256SUMS, or an entry not root-owned / writable by nftban).
# --mark (root): prepend _NFTBAN_BACKUP_UNVERIFIED_LINE to their RESTORE once.
# shellcheck disable=SC2120  # --mark is passed by nftban permissions enforce (another file)
nftban_backup_unverified() {
    local base="${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup" d mark=false
    [[ "${1:-}" == --mark ]] && mark=true
    [[ -d "$base" ]] || return 0
    for d in "$base"/conflicts_fix_*; do
        [[ -d "$d" && ! -L "$d" ]] || continue
        # an already-marked backup stays unverified (its RESTORE was changed by the mark)
        if [[ -r "$d/RESTORE" ]] && grep -qF "$_NFTBAN_BACKUP_UNVERIFIED_LINE" "$d/RESTORE" 2>/dev/null; then
            echo "$d"; continue
        fi
        nftban_backup_verify "$d" >/dev/null 2>&1 && continue
        echo "$d"
        if [[ "$mark" == true && -f "$d/RESTORE" && ! -L "$d/RESTORE" ]]; then
            if ( umask 077 && { echo "$_NFTBAN_BACKUP_UNVERIFIED_LINE"; cat "$d/RESTORE"; } > "$d/RESTORE.new" ) 2>/dev/null; then
                mv -f "$d/RESTORE.new" "$d/RESTORE" || rm -f "$d/RESTORE.new"
            else
                rm -f "$d/RESTORE.new"
            fi
        fi
        # a sibling marker NAME in the backup directory (0750 root:nftban): the backup itself is
        # 0700 root, so a non-root `nftban health` can only see this name
        if [[ "$mark" == true ]]; then
            ( umask 077 && : > "$d.provenance-unverified" ) 2>/dev/null || true
        fi
    done
    return 0
}

# nftban_backup_unverified_report — the backups to show as "provenance unverified" in
# nftban health: as root the full check; otherwise the markers that nftban permissions enforce
# (executed by root on install, upgrade and maintenance) left next to them.
nftban_backup_unverified_report() {
    local base="${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup" m
    if [[ $EUID -eq 0 ]]; then
        nftban_backup_unverified
        return 0
    fi
    [[ -d "$base" ]] || return 0
    for m in "$base"/conflicts_fix_*.provenance-unverified; do
        [[ -e "$m" ]] && echo "${m%.provenance-unverified}"
    done
    return 0
}
