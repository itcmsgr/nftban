#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - health fix never re-owns root records in /run/nftban
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_fix_run_ownership_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 BUG-HEALTH-FIX-CHOWNS-ROOT-BOOT-CONTENT-STATE. nftban_health_fix_permissions ran 'find /run/nftban -maxdepth 1 -type f ! -name nftband.sock -exec chown nftban:nftban', which re-owned the root-written boot-content.state; the validator then reported VAL-BOOT-002 and every upgrade/rebuild ended FAILED_REBUILD until a reboot. H1-H3 (static, real core/nftban_health_fixes.sh): no blanket find/chown over /run/nftban; the re-own list is exactly the files that a User=nftban service writes in place (v1.242: two); the block calls the boot-content repair. R1-R6 (real lib/boot_projection.sh nftban_boot_content_state_repair in a sandbox dir): absent file = nothing created; a trusted-owner file is left byte-identical; an untrusted-owner file and a symlink are replaced by an outcome=content-failed record in the boot helper's key format (the validator then requires kernel evidence), the symlink target untouched, no temp file left; a replace that cannot happen returns 1, says why and keeps the old entry. Hermetic: no root, no /run, no firewall change."
#
# meta:input="sandbox state dir"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,mktemp,stat,sha256sum,ln,chmod"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_fixes.sh,cli/lib/nftban/lib/boot_projection.sh"
# meta:inventory.binaries="bash,mktemp,stat,sha256sum,ln,chmod"
# meta:inventory.env_vars="NFTBAN_BOOT_STATE_DIR,NFTBAN_BOOT_STATE_TRUST_UID,TMPDIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_fix_run_ownership_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health"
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
FIX="$LIB/core/nftban_health_fixes.sh"
BP="$LIB/lib/boot_projection.sh"
for f in "$FIX" "$BP"; do [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
no()  { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

# --- static: the real health fix block ---------------------------------------
# The /run/nftban block: from its 'if [[ -d /run/nftban ]]' to the log-dir block that follows.
block=$(awk '/if \[\[ -d \/run\/nftban \]\]; then/{f=1} f{print} f&&/NFTBAN_LOG_DIR\} - logs/{exit}' "$FIX")
[[ -n "$block" ]] || { echo "PRECONDITION_MISSING: /run/nftban block not found in $FIX" >&2; exit 1; }
code=$(printf '%s\n' "$block" | grep -v '^[[:space:]]*#')

if ! grep -qE 'find[[:space:]]+/run/nftban' <<<"$code" && ! grep -qE -- '-exec[[:space:]]+chown' <<<"$code"; then
    ok "H1 no blanket find/chown over /run/nftban files"
else no "H1 a blanket find/chown over /run/nftban is still there"; fi

list=$(grep -E '^[[:space:]]*for _rf in ' <<<"$code" | sed -E 's/^[[:space:]]*for _rf in //; s/;[[:space:]]*do[[:space:]]*$//')
# v1.242: .sync_last(.pending) are replaced by rename now, suricata_fallback_requested had no reader.
want="queue.lock botscan-processor.lock"
if [[ "$list" == "$want" ]] && grep -qF 'chown -h nftban:nftban "/run/nftban/$_rf"' <<<"$code" \
   && grep -qF '[[ -f "/run/nftban/$_rf" && ! -L "/run/nftban/$_rf" ]]' <<<"$code"; then
    ok "H2 re-own list is exactly the two nftban in-place files, regular files only, chown -h"
else no "H2 re-own list/guard: '$list'"; fi
# every chown in the block: the directory, the listed names, the socket (root:nftban). Nothing else.
others=$(grep -oE 'chown[^;|]*' <<<"$code" | grep -vE 'chown nftban:nftban /run/nftban |chown -h nftban:nftban "/run/nftban/\$_rf"|chown -h root:nftban /run/nftban/nftband.sock')
for n in boot-content.state boot-bypass.state nftband.pid set_counts.json; do
    grep -qF "$n" <<<"$code" && others+=" names:$n"
done
[[ -z "${others// /}" ]] && ok "H2b no other chown in the block; no root record named for re-owning" || no "H2b unexpected: $others"
grep -qE '^[[:space:]]*nftban_boot_content_state_repair( |$)' <<<"$code" \
    && ok "H3 the block replaces an untrusted boot-content.state (nftban_boot_content_state_repair)" || no "H3 repair not called"

# --- functional: the real repair helper ---------------------------------------
SB=$(mktemp -d "${TMPDIR:-/tmp}/hfro.XXXXXX") || exit 1
trap 'chmod -R u+w "$SB" 2>/dev/null; rm -rf "$SB"' EXIT
# shellcheck source=/dev/null
source "$BP" || { echo "PRECONDITION_MISSING: cannot source $BP" >&2; exit 1; }
me=$(id -u)
other=$(( me == 0 ? 65534 : 0 ))          # an owner this run's files never have
export NFTBAN_BOOT_STATE_DIR="$SB/run"
mkdir -p "$SB/run"
S="$SB/run/boot-content.state"
rec() { printf 'outcome=content-loaded\nat=2026-12-21T10:00:00Z\nmonotonic_us=1\ndetail=loaded\n' > "$S"; }
leftover() { find "$SB/run" -maxdepth 1 -name '.boot-content.state.repair.*' | wc -l; }

out=$(NFTBAN_BOOT_STATE_TRUST_UID=$other nftban_boot_content_state_repair 2>&1); rc=$?
[[ $rc -eq 0 && ! -e "$S" && -z "$out" ]] && ok "R1 absent: rc 0, nothing created, silent" || no "R1 rc=$rc out=$out"

rec; before=$(sha256sum < "$S")
out=$(NFTBAN_BOOT_STATE_TRUST_UID=$me nftban_boot_content_state_repair 2>&1); rc=$?
[[ $rc -eq 0 && "$(sha256sum < "$S")" == "$before" && -z "$out" ]] && ok "R2 trusted owner: left byte-identical, silent" || no "R2 rc=$rc out=$out"

rec
out=$(NFTBAN_BOOT_STATE_TRUST_UID=$other nftban_boot_content_state_repair 2>&1); rc=$?
if [[ $rc -eq 0 && -f "$S" && ! -L "$S" ]] \
   && grep -qx 'outcome=content-failed' "$S" \
   && grep -qE '^at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$S" \
   && grep -qE '^monotonic_us=[0-9]*$' "$S" \
   && grep -q '^detail=recorded outcome not trusted: .*re-verified against the kernel$' "$S" \
   && [[ $(grep -c . "$S") -eq 4 && "$(stat -c %a "$S")" == 644 && "$(leftover)" -eq 0 ]] \
   && [[ "$out" == *"replaced by a root record"* ]]; then
    ok "R3 untrusted owner: replaced by outcome=content-failed (+at/monotonic_us/detail, 0644), no temp left"
else no "R3 rc=$rc out=$out content=$(tr '\n' '|' < "$S")"; fi

rm -f "$S"; printf 'keep\n' > "$SB/target"; ln -s "$SB/target" "$S"
out=$(NFTBAN_BOOT_STATE_TRUST_UID=$me nftban_boot_content_state_repair quiet 2>&1); rc=$?
[[ $rc -eq 0 && -f "$S" && ! -L "$S" && "$(cat "$SB/target")" == keep && -z "$out" ]] \
    && grep -qx 'outcome=content-failed' "$S" \
    && ok "R4 symlink: replaced by a regular record, link target untouched, 'quiet' prints nothing" || no "R4 rc=$rc out=$out"

# R5: the record format is the one the boot helper writes (same keys, same order).
keys=$(cut -d= -f1 "$S" | tr '\n' ' ')
helper_keys=$(awk '/^record\(\) \{/{f=1} f&&/echo "[a-z_]+=/{match($0,/echo "[a-z_]+=/); k=substr($0,RSTART+6,RLENGTH-7); printf "%s ",k} f&&/^\}/{exit}' "$LIB/../../../install/helpers/nftban-boot-early.sh" 2>/dev/null)
[[ -n "$helper_keys" && "$keys" == "$helper_keys" ]] && ok "R5 keys '$keys' match the boot helper's record()" || no "R5 keys '$keys' vs helper '$helper_keys'"

if [[ $me -ne 0 ]]; then
    rec; before=$(sha256sum < "$S"); chmod 555 "$SB/run"
    out=$(NFTBAN_BOOT_STATE_TRUST_UID=$other nftban_boot_content_state_repair 2>&1); rc=$?
    chmod 755 "$SB/run"
    [[ $rc -eq 1 && "$(sha256sum < "$S")" == "$before" && "$out" == *"could not be replaced"*"VAL-BOOT-002"* && "$(leftover)" -eq 0 ]] \
        && ok "R6 replace impossible: rc 1, names VAL-BOOT-002, old entry kept, no temp" || no "R6 rc=$rc out=$out"
else
    ok "R6 skipped as root (a read-only directory does not stop root)"
fi

# R7 idempotent: once replaced (and owned by the trusted uid, as root owns it on a host), repeated
# runs leave the record byte-identical.
rm -f "$S"; rec
NFTBAN_BOOT_STATE_TRUST_UID=$other nftban_boot_content_state_repair quiet >/dev/null 2>&1
r1=$(sha256sum < "$S")
NFTBAN_BOOT_STATE_TRUST_UID=$me nftban_boot_content_state_repair >/dev/null 2>&1
NFTBAN_BOOT_STATE_TRUST_UID=$me nftban_boot_content_state_repair >/dev/null 2>&1
[[ "$(sha256sum < "$S")" == "$r1" ]] && ok "R7 idempotent: repeated runs on the repaired record change nothing" || no "R7 record changed on re-run"

# --- nftband.pid (owner check: root write into the service-account directory) ---
pidfn=$(awk '/^_nftban_health_fix_stale_pid_file\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$FIX")
if [[ -z "$pidfn" ]]; then
    no "P0 _nftban_health_fix_stale_pid_file not found in $FIX"
else
    P="$SB/pid"; mkdir -p "$P"
    # pidrun: the real function with systemctl/pgrep stubbed (daemon active, running PID 4242)
    pidrun() { NFTBAN_WRITERS_DIR="$P" bash -c "systemctl(){ return 0; }; pgrep(){ echo 4242; }; $pidfn
_nftban_health_fix_stale_pid_file" 2>&1; }
    printf 'precious\n' > "$SB/victim"; ln -s "$SB/victim" "$P/nftband.pid"
    out=$(pidrun); rc=$?
    [[ $rc -eq 1 && "$(cat "$SB/victim")" == precious && -L "$P/nftband.pid" && "$out" == *"not a regular file"* ]] \
        && ok "P1 symlinked nftband.pid: target untouched, link left, warning, rc 1" || no "P1 rc=$rc victim=$(cat "$SB/victim") out=$out"
    rm -f "$P/nftband.pid"; printf '111\n' > "$P/nftband.pid"
    out=$(pidrun); rc=$?
    [[ $rc -eq 0 && -f "$P/nftband.pid" && ! -L "$P/nftband.pid" && "$(cat "$P/nftband.pid")" == 4242 && "$out" == *"Fixed stale PID file: 4242"* \
       && $(find "$P" -maxdepth 1 -name '.nftband.pid.*' | wc -l) -eq 0 ]] \
        && ok "P2 stale regular file: rewritten to the running PID, no temp left, rc 0" || no "P2 rc=$rc out=$out"
    before=$(sha256sum < "$P/nftband.pid"); out=$(pidrun); rc=$?
    [[ $rc -eq 1 && "$(sha256sum < "$P/nftband.pid")" == "$before" && -z "$out" ]] \
        && ok "P3 current PID: untouched (idempotent), rc 1" || no "P3 rc=$rc out=$out"
    rm -f "$P/nftband.pid"; out=$(pidrun); rc=$?
    [[ $rc -eq 0 && "$(cat "$P/nftband.pid" 2>/dev/null)" == 4242 ]] && ok "P4 absent: created with the running PID" || no "P4 rc=$rc out=$out"
    rm -f "$P/nftband.pid"; mkdir "$P/nftband.pid"; out=$(pidrun); rc=$?
    [[ $rc -eq 1 && -d "$P/nftband.pid" && "$out" == *"not a regular file"* ]] && ok "P5 a directory at the path: refused, unchanged" || no "P5 rc=$rc out=$out"
    rmdir "$P/nftband.pid"
fi
fixcode=$(grep -v '^[[:space:]]*#' "$FIX")
grep -qE '>[[:space:]]*"\$pid_file"' <<<"$fixcode" \
    && no "P6 a direct redirect into \$pid_file remains in $FIX" || ok "P6 no direct redirect into \$pid_file remains"

# --- rebuild path (separate commit: owner decision) ------------------------------
CF="$LIB/cli/cmd_firewall.sh"
core=$(awk '/^_firewall_rebuild_core\(\) \{/{f=1} f{print} f&&/pre_state=\$\(_rebuild_get_validator_state\)/{exit}' "$CF" | grep -v '^[[:space:]]*#')
if grep -qE '^[[:space:]]*nftban_boot_content_state_repair( quiet)? \|\| true$' <<<"$core" \
   && [[ "$(grep -n 'nftban_boot_content_state_repair' <<<"$core" | tail -1 | cut -d: -f1)" -lt "$(grep -n 'pre_state=\$(_rebuild_get_validator_state)' <<<"$core" | cut -d: -f1)" ]]; then
    ok "B1 rebuild replaces an untrusted boot-content.state before its PRE validation"
else no "B1 rebuild hook missing or after PRE validation"; fi

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
