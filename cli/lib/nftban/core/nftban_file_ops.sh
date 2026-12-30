#!/usr/bin/env bash
# =============================================================================
# NFTBan - Atomic File Operations Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_file_ops"
# meta:type="core"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Atomic file write operations to prevent race conditions and corruption. v1.241 FS-NOFOLLOW-001: refuses a directory another account can change (symlink, foreign owner, group/world-writable also through an ACL, unsafe ancestor) and an existing target that is not a single-link regular file owned by the caller; never copies the owner of an existing target; publishes with mv -T; leaves the sourcing shell unchanged (no set -e, IFS, umask or traps)."
# meta:inventory.files=""
# meta:inventory.binaries="mktemp,mv,stat,ls,chown,chmod,sync,restorecon"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

# v1.241 (FS-NOFOLLOW-001, owner Phase 0 B): this file is a SOURCED library. It does not
# change the caller's shell (no set -e/-u/pipefail, IFS, umask or traps at source time or
# inside the functions); every step checks its own result.
#
# Contract of both writers (refuse, never repair; the reason goes to stderr, rc 1):
#   - the directory written into is not a symlink, is owned by root (a non-root caller:
#     root or itself), is neither group- nor world-writable (with a POSIX
#     ACL the group bits are its mask: no named user or group has more);
#     every ancestor is owned the same way, is not a symlink, and is not
#     world-writable unless sticky. Under that rule no other account can change any
#     entry on the path, so the by-name steps below cannot be redirected.
#   - an existing target must be a regular file with one link, owned by the caller's
#     uid. Its owner is never copied: the result is owned by the caller; the group and
#     mode of a valid existing target are kept, an explicit OWNER:GROUP MODE wins, and a
#     new file defaults to the caller's uid:gid 0644.
#   - publication is mv -T of a temp created by mktemp (0600) in the same directory.

# _nftban_fo_refuse <reason...>: report a refusal (rc 1).
_nftban_fo_refuse() {
  echo "nftban_file_ops: REFUSED: $*" >&2
  return 1
}

# _nftban_fo_dir_ok <dir>: the directory rule above (rc 0 = safe to write into).
_nftban_fo_dir_ok() {
  local dir="$1" p="" comp uid mode perms
  [[ "$dir" == /* ]] || dir="$PWD/$dir"
  local -a comps=()
  IFS='/' read -r -a comps <<< "${dir#/}"
  local rule="root"
  [[ "$EUID" == 0 ]] || rule="root or uid $EUID"
  local n=${#comps[@]} i=0
  for (( i = -1; i < n; i++ )); do
    if (( i < 0 )); then p="/"; else
      comp="${comps[$i]}"
      [[ -z "$comp" || "$comp" == "." ]] && continue
      [[ "$comp" == ".." ]] && { _nftban_fo_refuse "$dir: path contains '..'"; return 1; }
      p="${p%/}/$comp"
    fi
    if [[ -L "$p" ]]; then _nftban_fo_refuse "$p is a symlink"; return 1; fi
    [[ -d "$p" ]] || { _nftban_fo_refuse "$p is not a directory"; return 1; }
    uid="$(stat -c '%u' -- "$p" 2>/dev/null)" || { _nftban_fo_refuse "cannot stat $p"; return 1; }
    mode="$(stat -c '%a' -- "$p" 2>/dev/null)" || { _nftban_fo_refuse "cannot stat $p"; return 1; }
    if [[ "$uid" != 0 && ( "$EUID" == 0 || "$uid" != "$EUID" ) ]]; then
      _nftban_fo_refuse "$p is not owned by $rule (uid $uid)"; return 1
    fi
    perms=$(( 8#$mode ))
    if (( i == n - 1 )); then
      if (( perms & 8#002 )); then _nftban_fo_refuse "$p is world-writable (mode $mode)"; return 1; fi
      if (( perms & 8#020 )); then _nftban_fo_refuse "$p is group-writable (mode $mode)"; return 1; fi
    elif (( (perms & 8#002) && !(perms & 8#1000) )); then
      _nftban_fo_refuse "ancestor $p is world-writable without the sticky bit (mode $mode)"; return 1
    fi
  done
  return 0
}

# _nftban_fo_target_ok <target>: an existing target is a regular single-link file owned by
# the caller. Prints "<gid> <mode>" of a valid existing target, nothing when absent.
_nftban_fo_target_ok() {
  local target="$1" info ftype nlink uid gid mode
  if [[ ! -e "$target" && ! -L "$target" ]]; then return 0; fi
  info="$(LC_ALL=C stat -c '%F|%h|%u|%g|%a' -- "$target" 2>/dev/null)" || { _nftban_fo_refuse "cannot stat $target"; return 1; }
  ftype="${info%%|*}"; info="${info#*|}"
  nlink="${info%%|*}"; info="${info#*|}"
  uid="${info%%|*}"; info="${info#*|}"
  gid="${info%%|*}"; mode="${info#*|}"
  case "$ftype" in
    "symbolic link") _nftban_fo_refuse "$target is a symlink"; return 1 ;;
    "regular file"|"regular empty file") ;;
    *) _nftban_fo_refuse "$target is not a regular file ($ftype)"; return 1 ;;
  esac
  if (( nlink > 1 )); then _nftban_fo_refuse "$target has $nlink hard links"; return 1; fi
  if [[ "$uid" != "$EUID" ]]; then _nftban_fo_refuse "$target is owned by uid $uid, not by the caller (uid $EUID)"; return 1; fi
  if (( 8#$mode & 8#002 )); then _nftban_fo_refuse "$target is world-writable (mode $mode)"; return 1; fi
  printf '%s %s\n' "$gid" "$mode"
}

# _nftban_fo_publish <dir> <tmp> <target> <owner:group> <mode>: set attributes on the
# temp, move it into place (mv -T), fsync the directory. Removes the temp on failure.
_nftban_fo_publish() {
  local dir="$1" tmp="$2" target="$3" og="$4" mode="$5"
  if ! chown -h -- "$og" "$tmp" 2>/dev/null; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot set owner $og on the temp file"; return 1; fi
  if ! chmod -- "$mode" "$tmp" 2>/dev/null; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot set mode $mode on the temp file"; return 1; fi
  # Without the nft lock descriptors where the library is loaded (lib/nft_writers.sh): SELinux logs a denial for each inherited one.
  if command -v restorecon >/dev/null 2>&1; then
    if declare -F nftban_exec_stdio_only >/dev/null; then nftban_exec_stdio_only restorecon -- "$tmp" 2>/dev/null || true
    else restorecon -- "$tmp" 2>/dev/null || true; fi
  fi
  if ! mv -fT -- "$tmp" "$target"; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot move the temp file onto $target"; return 1; fi
  # Directory entry durability (best effort; coreutils sync fsyncs a named directory).
  sync -- "$dir" 2>/dev/null || true
  return 0
}

# Replace entire file atomically with content from stdin
# Usage: echo "full new content" | nftban_atomic_write /path/to/file [OWNER:GROUP MODE]
nftban_atomic_write() {
  local target="${1:-}" og="${2:-}" mode="${3:-}"
  local dir base tmp attrs gid
  [[ -n "$target" ]] || { _nftban_fo_refuse "no target"; return 1; }
  dir="$(dirname -- "$target")"
  base="$(basename -- "$target")"

  _nftban_fo_dir_ok "$dir" || return 1
  attrs="$(_nftban_fo_target_ok "$target")" || return 1
  if [[ -z "$og" ]]; then
    if [[ -n "$attrs" ]]; then gid="${attrs%% *}"; og="${EUID}:${gid}"; mode="${mode:-${attrs#* }}"
    else og="${EUID}:$(id -g)"; fi
  fi
  mode="${mode:-0644}"

  tmp="$(umask 077; mktemp --tmpdir="$dir" ".${base}.tmp.XXXXXX")" || { _nftban_fo_refuse "mktemp failed in $dir"; return 1; }
  if ! cat > "$tmp"; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot write the temp file"; return 1; fi
  _nftban_fo_publish "$dir" "$tmp" "$target" "$og" "$mode"
}

# Append to file atomically (reads existing file + appends stdin)
# Usage:
#   nftban_atomic_append /path/to/file <<<"one new line"
#   echo "a=b" | nftban_atomic_append /path/file
#   nftban_atomic_append /path/file "one new line"
nftban_atomic_append() {
  local target="${1:-}"
  local dir base tmp attrs og mode
  [[ -n "$target" ]] || { _nftban_fo_refuse "no target"; return 1; }
  shift || true
  dir="$(dirname -- "$target")"
  base="$(basename -- "$target")"

  _nftban_fo_dir_ok "$dir" || return 1
  attrs="$(_nftban_fo_target_ok "$target")" || return 1
  if [[ -n "$attrs" ]]; then og="${EUID}:${attrs%% *}"; mode="${attrs#* }"
  else og="${EUID}:$(id -g)"; mode="0644"; fi

  tmp="$(umask 077; mktemp --tmpdir="$dir" ".${base}.tmp.XXXXXX")" || { _nftban_fo_refuse "mktemp failed in $dir"; return 1; }
  # The existing content is read only after the checks above (regular, single link,
  # owned by the caller, in a directory no other account can change).
  if [[ -n "$attrs" ]] && ! cat -- "$target" > "$tmp"; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot read $target"; return 1; fi
  if [[ $# -gt 0 ]]; then
    if ! printf '%s\n' "$*" >> "$tmp"; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot write the temp file"; return 1; fi
  else
    if ! cat >> "$tmp"; then rm -f -- "$tmp"; _nftban_fo_refuse "cannot write the temp file"; return 1; fi
  fi
  _nftban_fo_publish "$dir" "$tmp" "$target" "$og" "$mode"
}
