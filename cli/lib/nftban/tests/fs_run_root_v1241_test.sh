#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - FS-RUN-ROOT: root job locks and root caches never follow a planted name
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="fs_run_root_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 FS-RUN-ROOT (owner GO 2026-12-22). Root writers that used names in /run/nftban, a directory the nftban service account owns. U1-U5 (real cmd_update.sh _cmd_update_main, root check bypassed, body stubbed): the update lock is in the writers dir, created 0600; a symlink planted at the OLD path is never followed (target untouched); a ROOT process holding the old lock open (pre-v1.241 updater, fake /proc and a real process) refuses the update and releases the new lock; a non-root holder does not. F1-F2 (real nftban_feeds.sh lock functions): feeds lock in the writers dir, 0600, a planted old-path symlink untouched. R1 (static): recovery lock default in the writers dir, created under umask 077. C1-C4 (real cmd_config.sh reload-cache writer): a symlinked cache dir is refused (target dir untouched); links planted at an entry name or at the former fixed temp name are never written through; entries are regular files with the checksums; no temp left. Isolated fixture dirs; no root, no /run, no firewall change."
#
# meta:input="sandbox dirs"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,mktemp,stat,sha256sum,ln,awk,sed,flock,sleep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/core/nftban_feeds.sh,cli/lib/nftban/core/nftban_rebuild_recovery.sh,cli/lib/nftban/cli/cmd_config.sh"
# meta:inventory.binaries="bash,mktemp,stat,sha256sum,ln,awk,sed,flock,sleep"
# meta:inventory.env_vars="NFTBAN_RUN_DIR,NFTBAN_WRITERS_DIR,NFTBAN_PROC_DIR,NFTBAN_UPDATE_HOLDER_UID,NFTBAN_CONFIG_DIR,TMPDIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="fs_run_root_v1241_test"
# meta:ta.owner="core"
# meta:ta.module="core"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
UPD="$LIB/cli/cmd_update.sh"
FEEDS="$LIB/core/nftban_feeds.sh"
REC="$LIB/core/nftban_rebuild_recovery.sh"
CFG="$LIB/cli/cmd_config.sh"
for f in "$UPD" "$FEEDS" "$REC" "$CFG"; do [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
no()  { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
fn()  { awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{"{f=1} f{print} f&&/^\}/{exit}' "$1"; }

SB=$(mktemp -d "${TMPDIR:-/tmp}/fsrr.XXXXXX") || exit 1
holder=""
trap '[[ -n "$holder" ]] && kill "$holder" 2>/dev/null; rm -rf "$SB"' EXIT
me=$(id -u)
other=$(( me == 0 ? 65534 : 0 ))
export NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/wr"
mkdir -p "$SB/run" "$SB/wr" "$SB/proc"
printf 'precious\n' > "$SB/victim"
victim_ok() { [[ "$(cat "$SB/victim")" == precious && "$(stat -c %a "$SB/victim")" == 644 ]]; }
chmod 644 "$SB/victim"

# --- update.lock ----------------------------------------------------------------
main_fn=$(fn "$UPD" _cmd_update_main)
[[ -n "$main_fn" ]] || { echo "PRECONDITION_MISSING: _cmd_update_main" >&2; exit 1; }
main_fn=${main_fn//'$EUID -ne 0'/'1 -eq 0'}   # the root check only; everything else is real
updrun() {  # extra env assignments are inherited
    (
        # shellcheck source=/dev/null
        source "$UPD" >/dev/null 2>&1 || { echo "SOURCE_FAILED"; exit 0; }
        set +e
        _update_banner() { :; }
        _update_log() { echo "$1 $2"; }
        _cmd_update_main_locked() { echo "BODY_RAN mode=$(stat -c %a "$UPDATE_LOCK_FILE")"; return 0; }
        eval "$main_fn"
        _cmd_update_main github 1.241.0; echo "rc=$?"
    ) 2>&1
}

ln -s "$SB/victim" "$SB/run/update.lock"           # planted at the pre-v1.241 path
out=$(NFTBAN_PROC_DIR="$SB/proc" updrun)
if [[ "$out" == *"BODY_RAN mode=600"* && "$out" == *"rc=0"* ]] && victim_ok && [[ -L "$SB/run/update.lock" && ! -e "$SB/wr/update.lock" ]]; then
    ok "U1 update lock in the writers dir, created 0600, removed at the end; old-path symlink never followed (target untouched, link left)"
else no "U1 out=$(tr '\n' '|' <<<"$out") victim=$(cat "$SB/victim")"; fi
rm -f "$SB/run/update.lock"

mkdir -p "$SB/proc/4242/fd"; ln -s "$SB/run/update.lock" "$SB/proc/4242/fd/9"
out=$(NFTBAN_PROC_DIR="$SB/proc" NFTBAN_UPDATE_HOLDER_UID="$me" updrun)
if [[ "$out" == *"pre-v1.241 updater, PID 4242"* && "$out" != *BODY_RAN* && "$out" == *"rc=1"* && ! -e "$SB/wr/update.lock" ]]; then
    ok "U2 a root process holding the old lock open (fake /proc) -> refused, body not run, new lock released"
else no "U2 out=$(tr '\n' '|' <<<"$out")"; fi
out=$(NFTBAN_PROC_DIR="$SB/proc" NFTBAN_UPDATE_HOLDER_UID="$other" updrun)
[[ "$out" == *BODY_RAN* && "$out" == *"rc=0"* ]] && ok "U3 a holder that is not root -> not a pre-v1.241 updater, update runs" || no "U3 out=$(tr '\n' '|' <<<"$out")"
rm -rf "$SB/proc/4242"

: > "$SB/run/update.lock"
( exec 7>>"$SB/run/update.lock"; exec sleep 30 ) & holder=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ "$(readlink "/proc/$holder/fd/7" 2>/dev/null)" == "$SB/run/update.lock" ]] && break; sleep 0.2; done
out=$(NFTBAN_UPDATE_HOLDER_UID="$me" updrun)
if [[ "$out" == *"pre-v1.241 updater, PID $holder"* && "$out" != *BODY_RAN* ]]; then
    ok "U4 a real process holding the old lock open (kernel /proc) -> refused, names its PID"
else no "U4 holder=$holder out=$(tr '\n' '|' <<<"$out")"; fi
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; holder=""
rm -f "$SB/run/update.lock"

up_code=$(grep -v '^[[:space:]]*#' "$UPD")
if ! grep -qE 'exec 9>"\$UPDATE_LEGACY_LOCK_FILE"|flock[^|]*LEGACY|rm -f[^|]*UPDATE_LEGACY_LOCK_FILE' <<<"$up_code"; then
    ok "U5 the old lock path is never opened, flocked or removed by new code"
else no "U5 the old update.lock path is still written"; fi

# --- feeds-update.lock ------------------------------------------------------------
fl_line=$(grep -m1 '^readonly NFTBAN_FEEDS_LOCKFILE=' "$FEEDS")
f_open=$(fn "$FEEDS" _feeds_open_lock); f_lock=$(fn "$FEEDS" _feeds_lock)
ln -s "$SB/victim" "$SB/run/feeds-update.lock"
out=$( set +e; eval "$fl_line"; eval "$f_open"; eval "$f_lock"
       _feeds_lock && echo "LOCKED $NFTBAN_FEEDS_LOCKFILE mode=$(stat -c %a "$NFTBAN_FEEDS_LOCKFILE")" ) 2>&1
if [[ "$out" == "LOCKED $SB/wr/feeds-update.lock mode=600" ]] && victim_ok && [[ -L "$SB/run/feeds-update.lock" ]]; then
    ok "F1 feeds lock in the writers dir, created 0600; old-path symlink never followed"
else no "F1 out=$out victim=$(cat "$SB/victim")"; fi
rm -f "$SB/run/feeds-update.lock" "$SB/wr/feeds-update.lock"
opens=$(grep -v '^[[:space:]]*#' "$FEEDS" | grep -c 'exec 9>"\$NFTBAN_FEEDS_LOCKFILE"')
[[ "$opens" -eq 1 ]] && grep -qF 'exec 9>"$NFTBAN_FEEDS_LOCKFILE"' <<<"$f_open" \
    && ok "F2 the only open of the feeds lock is in _feeds_open_lock (0600)" || no "F2 $opens opens of the feeds lock outside the 0600 helper"

# --- rebuild-recovery.lock (static: the script needs a trusted marker and the CLI) ---------
rc_code=$(grep -v '^[[:space:]]*#' "$REC")
if grep -qF 'RECOVERY_LOCK="${NFTBAN_RECOVERY_LOCK:-/run/nftban-writers/rebuild-recovery.lock}"' <<<"$rc_code" \
   && grep -qE 'umask 077' <<<"$rc_code"; then
    ok "R1 recovery lock default in the writers dir, created under umask 077"
else no "R1 recovery lock default/umask"; fi

# --- config-loaded cache (root writer in /run/nftban) -------------------------------
mkdir -p "$SB/etc/conf.d"; printf 'A=1\n' > "$SB/etc/nftban.conf"; printf 'B=2\n' > "$SB/etc/conf.d/x.conf"
cfgrun() {  # <track dir>
    ( set +e
      export NFTBAN_CONFIG_DIR="$SB/etc"
      eval "_CONFIG_TRACK_DIR='$1'"
      source "$(dirname "$CFG")/../lib/nft_writers.sh"   # nftban_put_line (v1.242)
      eval "$(fn "$CFG" _config_get_checksum)"; eval "$(fn "$CFG" _config_track_put)"; eval "$(fn "$CFG" _config_save_loaded)"
      _config_save_loaded; echo "rc=$?" ) 2>&1
}
mkdir "$SB/elsewhere"; ln -s "$SB/elsewhere" "$SB/run/config-loaded"
out=$(cfgrun "$SB/run/config-loaded")
if [[ "$out" == *"not a directory"*"rc=1"* && -z "$(ls -A "$SB/elsewhere")" ]]; then
    ok "C1 symlinked cache dir -> refused, link target dir untouched"
else no "C1 out=$(tr '\n' '|' <<<"$out") elsewhere=$(ls -A "$SB/elsewhere" | tr '\n' ' ')"; fi
rm -f "$SB/run/config-loaded"

T="$SB/run/config-loaded"; mkdir "$T"
ln -s "$SB/victim" "$T/nftban.conf.sha256"            # planted at an entry name
ln -s "$SB/victim" "$T/x.conf.sha256.tmp"             # planted at the former fixed temp name
ln "$SB/victim" "$T/.timestamp" 2>/dev/null || ln -s "$SB/victim" "$T/.timestamp"
out=$(cfgrun "$T")
want=$(sha256sum "$SB/etc/nftban.conf"); want=${want%% *}
if [[ "$out" == *"rc=0"* ]] && victim_ok && [[ -f "$T/nftban.conf.sha256" && ! -L "$T/nftban.conf.sha256" && "$(cat "$T/nftban.conf.sha256")" == "$want" ]] \
   && [[ -f "$T/x.conf.sha256" && ! -L "$T/x.conf.sha256" && -L "$T/x.conf.sha256.tmp" ]]; then
    ok "C2 links at an entry name / the old fixed temp name / a hardlink: never written through; entries are regular files with the checksum"
else no "C2 out=$(tr '\n' '|' <<<"$out") victim=$(cat "$SB/victim") entry=$(cat "$T/nftban.conf.sha256" 2>/dev/null)"; fi
[[ -f "$T/.timestamp" && ! -L "$T/.timestamp" && "$(stat -c %i "$T/.timestamp")" != "$(stat -c %i "$SB/victim")" ]] \
    && ok "C3 a hardlink at .timestamp is replaced, not written through" || no "C3 .timestamp still the victim's inode"
leftover=$(find "$T" -maxdepth 1 -name '.*.[0-9]*' ! -name .timestamp | wc -l)
[[ "$leftover" -eq 0 ]] && ok "C4 no temp left in the cache dir" || no "C4 $leftover temp files left"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
