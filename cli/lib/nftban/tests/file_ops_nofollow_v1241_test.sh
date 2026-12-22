#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 FS-NOFOLLOW-001 regression harness for nftban_file_ops.sh
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="file_ops_nofollow_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="Regression harness (owner Phase 0 B + harness C) for nftban_atomic_write and nftban_atomic_append, run in isolated fixture directories only (mktemp -d), never on real OS files. Every case runs in its own child shell under a timeout. Scenarios: a regular file is written and a repeat is idempotent; a planted symlink or hardlink at the target is refused and its victim is untouched; a directory or FIFO at the target is refused (no mv into a directory, no hang); an unsafe parent (group/world/sticky-world-writable, symlinked directory or ancestor, a POSIX ACL that lets a named user or group write, owned by another account, ancestor owned by another account) is refused with the reason, the previous content is kept and no temp is left; a target owned by another account or world-writable is refused; the owner of an existing target is never copied, its group and mode are kept, an explicit OWNER:GROUP MODE wins; a directory name with quotes and $(...) is handled as data; sourcing the library and calling it leaves the caller's set flags, IFS, umask and EXIT trap unchanged. A POSIX ACL without effective write is accepted, also the one that nftban_health_fix_auditor_acls sets. Cases needing another account (chown 65534) or setfacl skip when unavailable."
# meta:input="None (creates its own fixtures under mktemp -d)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,coreutils,timeout"
# meta:inventory.files="cli/lib/nftban/core/nftban_file_ops.sh"
# meta:inventory.binaries="bash,mktemp,stat,ln,mkfifo,timeout,setfacl"
# meta:inventory.env_vars="NFTBAN_FILE_OPS_LIB"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="file_ops_nofollow_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="fs-nofollow"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${NFTBAN_FILE_OPS_LIB:-$TEST_DIR/../core/nftban_file_ops.sh}"

# ---------------------------------------------------------------- child cases
# Each case runs in a fresh "bash $0 --case NAME FIXTURE W" child. W is write|append.
# rc 0 = pass, 1 = fail, 77 = skip. Diagnostics go to stdout.

_w() { # _w W target [args...] ; content from stdin
  local w="$1"; shift
  if [[ "$w" == write ]]; then nftban_atomic_write "$@"; else nftban_atomic_append "$@"; fi
}
_refused() { # expect rc!=0 and the reason text on stderr
  local reason="$1" err="$2" rc="$3"
  if [[ "$rc" -eq 0 ]]; then echo "expected a refusal ($reason), got success"; return 1; fi
  if ! grep -q -- "REFUSED: .*$reason" "$err"; then echo "refusal must name '$reason'; stderr: $(cat "$err")"; return 1; fi
  return 0
}
_count() { local n=0 f; for f in "$1"/* "$1"/.[!.]*; do [[ -e "$f" || -L "$f" ]] && n=$((n+1)); done; echo "$n"; }

case_regular() {
  local fx="$1" w="$2" t="$1/d/state"
  mkdir -m 0700 "$fx/d"
  printf 'v1\n' | _w "$w" "$t" || { echo "first write failed"; return 1; }
  printf 'v1\n' | _w "$w" "$t" || { echo "second write failed"; return 1; }
  local want=$'v1'; [[ "$w" == append ]] && want=$'v1\nv1'
  [[ "$(cat "$t")" == "$want" ]] || { echo "content: $(cat "$t")"; return 1; }
  [[ "$(_count "$fx/d")" == 1 ]] || { echo "stray entries: $(ls -A "$fx/d")"; return 1; }
}
case_symlink() {
  local fx="$1" w="$2" t="$1/d/state" err="$1/err"
  mkdir -m 0700 "$fx/d" "$fx/v"; printf 'victim\n' > "$fx/v/victim"
  ln -s "$fx/v/victim" "$t"
  printf 'ATTACK\n' | _w "$w" "$t" 2>"$err"; local rc=$?
  [[ "$(cat "$fx/v/victim")" == victim ]] || { echo "symlink followed: victim=$(cat "$fx/v/victim")"; return 1; }
  [[ -L "$t" ]] || { echo "link replaced"; return 1; }
  _refused "symlink" "$err" "$rc"
}
case_hardlink() {
  local fx="$1" w="$2" t="$1/d/state" err="$1/err"
  mkdir -m 0700 "$fx/d" "$fx/v"; printf 'victim\n' > "$fx/v/victim"
  ln "$fx/v/victim" "$t" 2>/dev/null || { echo "cannot hardlink here"; return 77; }
  printf 'ATTACK\n' | _w "$w" "$t" 2>"$err"; local rc=$?
  [[ "$(cat "$fx/v/victim")" == victim ]] || { echo "hardlink written: victim=$(cat "$fx/v/victim")"; return 1; }
  _refused "hard links" "$err" "$rc"
}
case_dir_target() {
  local fx="$1" w="$2" t="$1/d/state" err="$1/err"
  mkdir -m 0700 "$fx/d" "$t"
  printf 'X\n' | _w "$w" "$t" 2>"$err"; local rc=$?
  [[ "$(_count "$t")" == 0 ]] || { echo "something was moved into the directory: $(ls -A "$t")"; return 1; }
  _refused "not a regular file" "$err" "$rc"
}
case_fifo_target() {
  local fx="$1" w="$2" t="$1/d/state" err="$1/err"
  mkdir -m 0700 "$fx/d"; mkfifo "$t" || return 77
  printf 'X\n' | _w "$w" "$t" 2>"$err"; local rc=$?
  _refused "not a regular file" "$err" "$rc"
}
_parent_case() { # _parent_case fx w reason setup-fn
  local fx="$1" w="$2" reason="$3" setup="$4" err="$1/err"
  mkdir -m 0700 "$fx/d"; printf 'previous\n' > "$fx/d/state"
  local dir; dir="$("$setup" "$fx")" || return $?
  printf 'NEW\n' | _w "$w" "$dir/state" 2>"$err"; local rc=$?
  _restore_"$setup" "$fx" 2>/dev/null || true
  [[ "$(cat "$fx/d/state")" == previous ]] || { echo "previous content changed: $(cat "$fx/d/state")"; return 1; }
  [[ "$(_count "$fx/d")" == 1 ]] || { echo "entries left: $(ls -A "$fx/d")"; return 1; }
  _refused "$reason" "$err" "$rc"
}
s_gw() { chmod 0770 "$1/d"; echo "$1/d"; };            _restore_s_gw() { chmod 0700 "$1/d"; }
s_ww() { chmod 0707 "$1/d"; echo "$1/d"; };            _restore_s_ww() { chmod 0700 "$1/d"; }
s_sticky() { chmod 1777 "$1/d"; echo "$1/d"; };        _restore_s_sticky() { chmod 0700 "$1/d"; }
s_linkdir() { ln -s "$1/d" "$1/l"; echo "$1/l"; };     _restore_s_linkdir() { :; }
s_linkanc() { mkdir -m 0700 "$1/a"; mv "$1/d" "$1/a/d"; ln -s "$1/a" "$1/la"; ln -s "$1/a/d" "$1/d"; echo "$1/la/d"; }
_restore_s_linkanc() { rm -f "$1/d"; mv "$1/a/d" "$1/d"; }
s_acl() { command -v setfacl >/dev/null 2>&1 || { echo "no setfacl" >&2; return 77; }
          setfacl -m "$2" "$1/d" 2>/dev/null || { echo "no ACL support" >&2; return 77; }; echo "$1/d"; }
s_acl_uw() { s_acl "$1" u:65534:rwx; }
s_acl_gw() { s_acl "$1" g:65534:rwx; }
_restore_s_acl_uw() { _restore_s_acl "$1"; }
_restore_s_acl_gw() { _restore_s_acl "$1"; }
_acl_ok() { # _acl_ok FIXTURE W ACL: an ACL without effective write does not stop the writer
  local fx="$1" w="$2" d
  mkdir -m 0750 "$fx/d"; printf 'v1\n' > "$fx/d/state"
  d="$(s_acl "$fx" "$3")" || return 77
  [[ "$(LC_ALL=C ls -ld -- "$d")" == d*+* ]] || { echo "the fixture has no ACL"; return 1; }
  printf 'v2\n' | _w "$w" "$d/state" || { echo "refused with $3"; return 1; }
  [[ "$(tail -n 1 "$d/state")" == v2 ]] || { echo "content: $(cat "$d/state")"; return 1; }
}
case_acl_group_rx()   { _acl_ok "$1" "$2" g:65534:rx; }
case_acl_user_rx()    { _acl_ok "$1" "$2" u:65534:rx; }
case_acl_masked_rwx() { _acl_ok "$1" "$2" g:65534:rwx,m::rx; }
# The real function of health fix on a sandbox configuration directory, then a real write. Only the
# group name is replaced where the host has no nftban-auditor group.
case_health_fix_acl() {
  local fx="$1" w="$2" e="$1/etc/nftban" real
  real="$(command -v setfacl)" || { echo "no setfacl"; return 77; }
  mkdir -p "$fx/bin" "$fx/log" "$fx/data/reports/auditors" "$fx/etc"; mkdir -m 0750 "$e"
  printf 'v1\n' > "$e/nftban.conf.local"; echo a > "$e/nftban.conf"
  if ! getent group nftban-auditor >/dev/null; then
    printf '#!/bin/bash\nexit 0\n' > "$fx/bin/getent"
    printf '#!/bin/bash\nexec "%s" "${@//nftban-auditor/65534}"\n' "$real" > "$fx/bin/setfacl"
    chmod 0755 "$fx/bin/getent" "$fx/bin/setfacl"
  fi
  PATH="$fx/bin:$PATH" NFTBAN_CONFIG_DIR="$e" NFTBAN_DATA_DIR="$fx/data" NFTBAN_LOG_DIR="$fx/log" bash -c '
    source "$1" && nftban_health_fix_auditor_acls' _ "$TEST_DIR/../core/nftban_health_fixes.sh" > "$fx/hf" 2>&1
  [[ "$(LC_ALL=C ls -ld -- "$e")" == d*+* ]] || { echo "health fix set no ACL: $(tail -n 2 "$fx/hf")"; return 1; }
  printf 'v2\n' | _w "$w" "$e/nftban.conf.local" || { echo "refused after health fix"; return 1; }
  [[ "$(tail -n 1 "$e/nftban.conf.local")" == v2 ]] || { echo "content: $(cat "$e/nftban.conf.local")"; return 1; }
}
_restore_s_acl() { setfacl -b "$1/d"; }
s_foreign() { [[ $EUID -eq 0 ]] || return 77; chown 65534:65534 "$1/d"; echo "$1/d"; }
_restore_s_foreign() { chown 0:0 "$1/d"; }
s_foreignanc() { [[ $EUID -eq 0 ]] || return 77; mkdir -m 0700 "$1/a"; mv "$1/d" "$1/a/d"; chown 65534:65534 "$1/a"; ln -s "$1/a/d" "$1/d"; echo "$1/a/d"; }
_restore_s_foreignanc() { chown 0:0 "$1/a"; rm -f "$1/d"; mv "$1/a/d" "$1/d"; }
case_parent_gw()         { _parent_case "$1" "$2" "group-writable" s_gw; }
case_parent_ww()         { _parent_case "$1" "$2" "world-writable" s_ww; }
case_parent_sticky()     { _parent_case "$1" "$2" "world-writable" s_sticky; }
case_parent_linkdir()    { _parent_case "$1" "$2" "symlink" s_linkdir; }
case_parent_linkanc()    { _parent_case "$1" "$2" "symlink" s_linkanc; }
case_parent_acl_user_w()  { _parent_case "$1" "$2" "group-writable" s_acl_uw; }
case_parent_acl_group_w() { _parent_case "$1" "$2" "group-writable" s_acl_gw; }
case_parent_foreign()    { _parent_case "$1" "$2" "not owned by" s_foreign; }
case_parent_foreignanc() { _parent_case "$1" "$2" "not owned by" s_foreignanc; }
case_target_ww() {
  local fx="$1" w="$2" t="$1/d/state" err="$1/err"
  mkdir -m 0700 "$fx/d"; printf 'previous\n' > "$t"; chmod 0666 "$t"
  printf 'NEW\n' | _w "$w" "$t" 2>"$err"; local rc=$?
  [[ "$(cat "$t")" == previous ]] || { echo "content changed"; return 1; }
  _refused "world-writable" "$err" "$rc"
}
case_target_foreign() {
  [[ $EUID -eq 0 ]] || return 77
  local fx="$1" w="$2" t="$1/d/state" err="$1/err"
  mkdir -m 0700 "$fx/d"; printf 'previous\n' > "$t"; chown 65534:65534 "$t"
  printf 'NEW\n' | _w "$w" "$t" 2>"$err"; local rc=$?
  [[ "$(cat "$t")" == previous ]] || { echo "content changed"; return 1; }
  _refused "owned by uid 65534" "$err" "$rc"
}
case_owner_not_copied() {
  local fx="$1" w="$2" t="$1/d/state"
  mkdir -m 0700 "$fx/d"; printf 'previous\n' > "$t"; chmod 0640 "$t"
  local g; g="$(id -g)"; [[ $EUID -eq 0 ]] && { chgrp 65534 "$t"; g=65534; }
  printf 'NEW\n' | _w "$w" "$t" || { echo "write failed"; return 1; }
  local got; got="$(stat -c '%u:%g %a' -- "$t")"
  [[ "$got" == "$EUID:$g 640" ]] || { echo "owner/group/mode = $got, want $EUID:$g 640"; return 1; }
  if [[ "$w" == write ]]; then
    printf 'X\n' | nftban_atomic_write "$t" "$EUID:$(id -g)" 0600 || { echo "explicit write failed"; return 1; }
    got="$(stat -c '%u:%g %a' -- "$t")"
    [[ "$got" == "$EUID:$(id -g) 600" ]] || { echo "explicit owner/mode = $got"; return 1; }
  fi
}
case_quote_dir() {
  local fx="$1" w="$2"
  # A name that is Python code if interpolated into Python source, and shell code if
  # evaluated by a shell. Neither may run; it must stay a name.
  cd "$fx" || return 1
  local d="$fx/x\" if open(\"PWNED\",\"w\") else \"\$(touch PWNED2)'"
  mkdir -m 0700 -- "$d" || return 1
  printf 'ok\n' | _w "$w" "$d/state" || { echo "write into a quoted dir failed"; return 1; }
  [[ ! -e "$fx/PWNED" && ! -e "$fx/PWNED2" ]] || { echo "directory name was executed as code"; return 1; }
  [[ "$(cat -- "$d/state")" == ok ]] || { echo "content wrong"; return 1; }
}
case_caller_state() {
  local fx="$1" w="$2"
  # Runs in a fresh shell: source, call, compare. The parent sourced nothing yet.
  bash -c '
    set +e +u +o pipefail; IFS=":"; umask 0022; trap "echo exit-trap" EXIT
    before="$- $(printf %q "$IFS") $(umask) $(trap -p EXIT)"
    source "$1" || exit 3
    mkdir -m 0700 "$2/d"
    printf "x\n" | nftban_atomic_write "$2/d/state" || exit 4
    printf "y\n" | nftban_atomic_append "$2/d/state" || exit 5
    after="$- $(printf %q "$IFS") $(umask) $(trap -p EXIT)"
    trap - EXIT
    [[ "$before" == "$after" ]] || { echo "caller state changed: [$before] -> [$after]"; exit 1; }
  ' _ "$LIB" "$fx"
}

if [[ "${1:-}" == --case ]]; then
  # shellcheck source=../core/nftban_file_ops.sh
  source "$LIB" || exit 2
  "case_$2" "$3" "$4"
  exit $?
fi

# ---------------------------------------------------------------- driver
PASS=0; FAIL=0; SKIP=0
CASES="regular symlink hardlink dir_target fifo_target parent_gw parent_ww parent_sticky parent_linkdir parent_linkanc parent_acl_user_w parent_acl_group_w acl_group_rx acl_user_rx acl_masked_rwx health_fix_acl parent_foreign parent_foreignanc target_ww target_foreign owner_not_copied quote_dir"
ROOT="$(mktemp -d)" || exit 1
chmod 0700 "$ROOT"
cleanup() { chmod -R u+rwx "$ROOT" 2>/dev/null; chown -R "$EUID" "$ROOT" 2>/dev/null; rm -rf -- "$ROOT"; }
trap cleanup EXIT
run() {
  local name="$1" w="$2" fx out rc
  fx="$(mktemp -d "$ROOT/c.XXXXXX")"; chmod 0700 "$fx"
  out="$(timeout 20 bash "$0" --case "$name" "$fx" "$w" 2>&1)"; rc=$?
  case "$rc" in
    0) PASS=$((PASS+1)); echo "  ✓ $name/$w" ;;
    77) SKIP=$((SKIP+1)); echo "  - $name/$w (skipped: ${out:-precondition})" ;;
    124) FAIL=$((FAIL+1)); echo "  ✗ $name/$w — timed out (blocked)" ;;
    *) FAIL=$((FAIL+1)); echo "  ✗ $name/$w — ${out//$'\n'/ | }" ;;
  esac
}
echo "=== nftban_file_ops FS-NOFOLLOW-001 harness (euid $EUID) ==="
for c in $CASES; do for w in write append; do run "$c" "$w"; done; done
run caller_state write
echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ "$FAIL" -eq 0 ]]
