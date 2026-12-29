#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the owner of a log is set on the log itself
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="log_owner_change_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="Owner changes of logs and state files name the file itself. A1 loading helpers/nftban_audit.sh creates nothing and changes no owner; A2 the first audit entry creates the log and asks for its owner; A3 a second entry changes no owner again. S1 every owner change of the listed files uses chown -h (chown shim for the audit helper, source check for the modules); S2 the log sweep of autoheal takes only files with one name and works inside the directory. R1-R4 as root with the nftban account: owner and mode of a new log are right, and an entry that is not a regular file keeps its target unchanged, also for every listed module. Without root R1-R4 are NOT_EXECUTED. Set LOGOWN_SUBJECT_ROOT to an older tree (e.g. v1.241.1): A1, S1 and S2 must FAIL there."
# meta:inventory.files="log_owner_change_v1242_test.sh"
# meta:inventory.binaries="bash,grep,sed,mktemp,stat,id"
# meta:inventory.env_vars="LOGOWN_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="log_owner_change_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="filesystem"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${LOGOWN_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}/cli/lib/nftban"
PASS=0; FAIL=0; SKIPPED=""
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
echo "=== v1.242: the owner of a log is set on the log itself ==="
[[ -f "$LIB/helpers/nftban_audit.sh" ]] || { echo "  NOT_EXECUTED: subject missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/cfg" "$W/log"; : > "$W/cfg/nftban.conf"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/chown.args"\n' "$W" > "$W/bin/chown"; chmod +x "$W/bin/chown"
# audit <log> <entries> [real] : load the helper in a fresh shell and write that many entries
audit(){
    local p="$W/bin:$PATH"; [[ "${3:-}" == real ]] && p="$PATH"
    env PATH="$p" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/cfg" NFTBAN_AUDIT_ENABLED=true NFTBAN_AUDIT_LOG="$1" \
        bash -c '. "$1/helpers/nftban_audit.sh" || exit 9; i=0; while [ "$i" -lt "$2" ]; do nftban_audit_log ban 192.0.2.1 test || exit 8; i=$((i+1)); done' _ "$LIB" "$2" >"$W/out" 2>&1
}
nargs(){ local n=0; [[ -f "$W/chown.args" ]] && n=$(grep -c . "$W/chown.args" || true); echo "$n"; }

L="$W/log/a.log"
rc=0; audit "$L" 0 || rc=$?
[[ "$rc" -eq 0 && ! -e "$L" && "$(nargs)" == 0 ]] && ok "A1 loading the helper creates nothing and changes no owner" || no "A1 loading the helper has a side effect" "rc=$rc exists=$([[ -e "$L" ]] && echo yes || echo no) owner changes=$(nargs)"
rm -f "$L" "$W/chown.args"
rc=0; audit "$L" 1 || rc=$?
# the owner is asked for by root only; without root the log keeps the umask of the caller
want_n=0; want_m="$(stat -c %a "$W/cfg/nftban.conf")"; [[ "$(id -u)" -ne 0 ]] || { want_n=1; want_m=640; }
[[ "$rc" -eq 0 && -s "$L" && "$(nargs)" == "$want_n" && "$(stat -c %a "$L")" == "$want_m" ]] && ok "A2 the first entry creates the log ($want_m, owner changes: $want_n)" || no "A2 first entry" "rc=$rc owner changes=$(nargs) mode=$(stat -c %a "$L")"
bad=""; [[ -f "$W/chown.args" ]] && bad="$(grep -v '^-h ' "$W/chown.args" || true)"
[[ -z "$bad" ]] && ok "S1 audit helper: the owner change names the file itself" || no "S1 audit helper: owner change without -h" "$bad"
rm -f "$W/chown.args"; rc=0; audit "$L" 1 || rc=$?
[[ "$rc" -eq 0 && "$(nargs)" == 0 && "$(grep -c . "$L")" == 2 ]] && ok "A3 the next entry only adds a line" || no "A3 next entry" "rc=$rc owner changes=$(nargs)"

# S1 for the modules: <file>|<variable that holds the path>|<number of owner changes>
# 0 = the module changes no owner itself; lib/log_append.sh sets it for a new log (arms A2 and R1)
PLACES="core/nftban_ddos.sh|NFTBAN_DDOS_LOG_FILE|0
core/nftban_portscan.sh|NFTBAN_PORTSCAN_LOG_FILE|0
core/nftban_trust.sh|TRUST_LOG|0
core/nftban_watchdog.sh|NFTBAN_WATCHDOG_METRICS_FILE|1
core/nftban_watchdog.sh|NFTBAN_WATCHDOG_TREND_FILE|1
core/nftban_watchdog.sh|trend_file|0
core/nftban_watchdog.sh|report_file|1
core/nftban_watchdog.sh|trend_dir|0
helpers/autoheal.sh|LOGIN_LOG_DIR|1
cli/cmd_watchdog.sh|trends_dir|1"
while IFS='|' read -r f v want; do
    all=$(grep -v '^[[:space:]]*#' "$LIB/$f" | grep -oE "chown( -h)? [a-z:-]+ \"[$]$v\"" || true)
    n=$(grep -c . <<<"$all" || true); nh=$(grep -c '^chown -h ' <<<"$all" || true)
    [[ "$n" == "$want" && "$nh" == "$want" ]] && ok "S1 $f \$$v: $nh of $n with -h" || no "S1 $f \$$v" "found=$n with -h=$nh expected=$want"
done <<<"$PLACES"
# S2 the real sweep command of autoheal, taken from the file and run on a sample directory
sweep="$(sed -n '/find "${NFTBAN_LOG_DIR}".*\*\.gz.*\\$/,/|| true$/p' "$LIB/helpers/autoheal.sh" | sed -n '1,/|| true$/p')"
mkdir -p "$W/sw/sub"; : > "$W/sw/one.log"; : > "$W/sw/two.log"; ln "$W/sw/two.log" "$W/other"; : > "$W/sw/sub/deep.log"
if [[ "$sweep" =~ ^[[:space:]]*PATH=/ && "$sweep" == *" -links 1 "* && "$sweep" == *"-execdir chown -h "* && "$sweep" != *"-exec chown"* ]]; then
    ok "S2 autoheal log sweep: one name only, inside the directory, on the file itself"
else no "S2 autoheal log sweep" "$sweep"; fi

if [[ "$(id -u)" -eq 0 ]] && id nftban >/dev/null 2>&1; then
    chmod 755 "$W" "$W/log"
    N="$W/log/new.log"; rc=0; audit "$N" 1 real || rc=$?
    [[ "$(stat -c '%U:%G %a' "$N")" == "nftban:nftban 640" ]] && ok "R1 a new log belongs to nftban:nftban, 640" || no "R1 new log" "$(stat -c '%U:%G %a' "$N")"
    mkdir "$W/target"; chmod 711 "$W/target"; ln -s "$W/target" "$W/log/link.log"; before="$(stat -c '%u:%g' "$W/target")"
    audit "$W/log/link.log" 0 real || true; audit "$W/log/link.log" 1 real || true
    [[ "$(stat -c '%u:%g' "$W/target")" == "$before" ]] && ok "R2 audit helper: the target keeps its owner ($before)" || no "R2 the target changed its owner" "$before -> $(stat -c '%u:%g' "$W/target")"
    ln -s "$W/target/absent" "$W/log/gone.log"; audit "$W/log/gone.log" 1 real || true
    [[ ! -e "$W/target/absent" || "$(stat -c %U "$W/target/absent")" != nftban ]] && ok "R2 audit helper: a name that did not exist is not given to nftban" || no "R2 an absent target was given to nftban"
    # R4 the real owner-change commands of every listed place, on a directory and on an absent name behind the entry
    bad=""; cnt=0
    while IFS='|' read -r f v _; do
        while IFS= read -r c; do
            [[ -n "$c" ]] || continue
            for t in "$W/target" "$W/target/absent2"; do
                rm -f "$W/log/r4"; ln -s "$t" "$W/log/r4"; cnt=$((cnt+1))
                env "$v=$W/log/r4" bash -c "$c" 2>/dev/null || bad+=" $f:$v(rc)"
                [[ "$(stat -c '%u:%g' "$W/target")" == "$before" && "$(stat -c %U "$W/log/r4")" == nftban ]] || bad+=" $f:$v"
                chown "$before" "$W/target"
            done
        done < <(grep -v '^[[:space:]]*#' "$LIB/$f" | grep -oE "chown( -h)? nftban:nftban \"[$]$v\"" || true)
    done <<<"$PLACES"
    [[ "$cnt" -ge 10 && -z "$bad" ]] && ok "R4 $cnt runs of the listed owner changes: the target keeps its owner" || no "R4 owner change went to the target" "runs=$cnt$bad"
    AUDIT_GROUP=nftban; NFTBAN_LOG_DIR="$W/sw"; export AUDIT_GROUP NFTBAN_LOG_DIR; ob="$(stat -c %u "$W/other")"
    bash -c "$sweep" || true
    [[ "$(stat -c %U "$W/sw/one.log") $(stat -c %U "$W/sw/sub/deep.log")" == "nftban nftban" && "$(stat -c %u "$W/other")" == "$ob" ]] && ok "R3 the sweep sets the owner of normal logs and leaves a file with two names" || no "R3 sweep" "one=$(stat -c %U "$W/sw/one.log") deep=$(stat -c %U "$W/sw/sub/deep.log") other=$(stat -c %U "$W/other")"
else
    SKIPPED="R1-R4"; echo "  - R1-R4 NOT_EXECUTED: needs root and the nftban account"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS${SKIPPED:+ (parts without root; $SKIPPED NOT_EXECUTED)}"; exit 0; fi
echo "RESULT: FAIL"; exit 1
