#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 log files are appended through one function
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="log_append_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. lib/log_append.sh and every program that uses it. Function: old content stays; a link, a FIFO (with and without a reader) and a directory are refused without waiting; the input is read to its end; the exit code of the program in front is kept; one journal line for each run and file; the tee form writes to the screen and to the log. Callers (the REAL functions from this tree): each writes its normal line, and leaves a marker outside the log directory unchanged when its log name is a link. The feeds unit writes the output of the update to the journal and to feeds.log and gives its exit code, also without the library. Hermetic: temp tree, logger is a stub; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,dd,sed,timeout,mkfifo"
# meta:inventory.files=""
# meta:inventory.binaries="bash,dd,sed,timeout,mkfifo"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="log_append_v1242_test"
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
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
mkdir -p "$W/bin" "$W/log" "$W/out"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" NFTBAN_DATA_DIR="$W/data"
journal(){ [[ -f "$W/journal" ]] && wc -l < "$W/journal" || echo 0; }
fresh(){ rm -rf -- "$W/log" "$W/out" "$W/journal"; mkdir -p "$W/log" "$W/out"; echo marker > "$W/out/marker"; }

echo "== 1. the function"
if [[ -r "$L/lib/log_append.sh" ]]; then
    # shellcheck source=/dev/null
    source "$L/lib/log_append.sh"
    fresh; echo old > "$W/log/a"; nftban_log_line "$W/log/a" "new line"
    is "old content stays, the line is added" "$(cat "$W/log/a")" $'old\nnew line'
    is "written is reported to the caller" "$NFTBAN_LOG_WRITTEN" 1
    printf 'x\ny\n' | nftban_log_append "$W/log/a"; is "a batch is added" "$(tail -n 2 "$W/log/a")" $'x\ny'
    nftban_log_line "$W/log/new" first; is "a new log is created" "$(cat "$W/log/new")" first
    ( umask 027; nftban_log_line "$W/log/mode" x ); is "its mode comes from the umask" "$(stat -c %a "$W/log/mode")" 640
    is "nothing in the journal so far" "$(journal)" 0
    ln -s "$W/out/marker" "$W/log/link"
    nftban_log_line "$W/log/link" bad; rc=$?
    is "link: return 0" "$rc" 0
    is "link: not written, and the caller can see it" "$NFTBAN_LOG_WRITTEN" 0
    nftban_log_line "$W/log/link" bad; echo bad | nftban_log_append "$W/log/link"
    is "link: the target is unchanged" "$(cat "$W/out/marker")" marker
    is "link: one journal line for the run and the file" "$(journal)" 1
    grep -q bad "$W/journal" && no "the journal line holds content" || ok "the journal line holds no content"
    ln -s "$W/out/absent" "$W/log/dangling"; nftban_log_line "$W/log/dangling" bad
    [[ -e "$W/out/absent" ]] && no "a dangling link created its target" || ok "a dangling link creates nothing"
    mkfifo "$W/log/fifo"; export W
    timeout 5 bash -c 'nftban_log_line "$W/log/fifo" bad; echo bad | nftban_log_append "$W/log/fifo"'; is "FIFO without a reader: no waiting" "$?" 0
    ( exec 7<>"$W/log/fifo"; timeout 5 bash -c 'nftban_log_line "$W/log/fifo" bad; echo bad | nftban_log_append "$W/log/fifo"'
      if IFS= read -r -t 1 -u 7 _; then echo got; else echo nothing; fi ) > "$W/r"
    is "FIFO with a reader: refused too" "$(cat "$W/r")" nothing
    mkdir "$W/log/dir"; nftban_log_line "$W/log/dir" x; is "directory: return 0" "$?" 0
    seq 1 200000 | nftban_log_append "$W/log/link"; is "refused: the input is read to its end" "${PIPESTATUS[*]}" "0 0"
    ( echo x; exit 7 ) | nftban_log_append "$W/log/a"; is "the exit code of the program in front is kept" "$?" 7
    out="$(printf 's1\ns2\n' | nftban_log_tee "$W/log/t")"
    is "tee form: on the screen" "$out" $'s1\ns2'
    is "tee form: in the log when it returns" "$(cat "$W/log/t")" $'s1\ns2'
    out="$(printf 's1\n' | nftban_log_tee "$W/log/link")"; is "tee form, link: still on the screen" "$out" s1
    is "tee form, link: the target is unchanged" "$(cat "$W/out/marker")" marker
    # A caller with variables of the same names, but of the type number (displaced_config.sh: local -i n).
    typed(){ local -i d=1 n=2 rc=3 new=4 l=5 tmp=6; "$@"; T="$? $d $n $rc $new $l $tmp"; }
    typedin(){ local -i d=1 n=2 rc=3 new=4 l=5 tmp=6; printf 'b\n' | "$@"; }
    # shellcheck source=/dev/null
    source "$L/lib/nft_writers.sh"
    fresh; typed nftban_log_line "$W/log/typed.log" a; is "number variables of the caller: they stay" "$T" "0 1 2 3 4 5 6"
    typedin nftban_log_append "$W/log/typed.log"; typedin nftban_log_tee "$W/log/typed.log" >/dev/null
    is "number variables of the caller: line, batch and tee form are written" "$(cat "$W/log/typed.log" 2>/dev/null)" $'a\nb\nb'
    seq 1 9 > "$W/log/typed.log"; typed nftban_log_keep "$W/log/typed.log" 2; is "number variables of the caller: a log is shortened" "$(cat "$W/log/typed.log")" $'8\n9'
    typed nftban_put_line "$W/log/typed.state" 7; is "number variables of the caller: a state file is written" "$T $(cat "$W/log/typed.state" 2>/dev/null)" "0 1 2 3 4 5 6 7"
else
    no "lib/log_append.sh is missing"
fi

echo "== 2. the callers"
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *{/,/^}/p" "$1"; }
# caller LABEL LOGNAME WANT CODE: normal log, then a link in its place. CODE runs in a strict child.
caller(){
    local label="$1" log="$2" want="$3" code="$4"
    fresh
    timeout 60 bash -c "$code" > "$W/o1" 2>&1
    if grep -q -- "$want" "$W/log/$log" 2>/dev/null; then ok "$label: the normal line is written"; else no "$label: no line in $log: $(tail -n 2 "$W/o1")"; fi
    fresh; ln -s "$W/out/marker" "$W/log/$log"
    timeout 60 bash -c "$code" > "$W/o2" 2>&1
    is "$label: a link in place of the log leaves its target unchanged" "$(cat "$W/out/marker")" marker
}
LIB="set -Eeuo pipefail; IFS=$'\n\t'; [[ ! -r $L/lib/log_append.sh ]] || source $L/lib/log_append.sh"
caller "error log of the CLI" cli-errors.log "ERROR: " "source $L/lib/strict.sh; false; true"
caller "maintenance" maintenance.log "one entry" "$LIB; LOGFILE=$W/log/maintenance.log; $(fn "$L/cron/maintenance.sh" log); log INFO 'one entry'"
AH="$(sed -n '/helpers\/autoheal.sh" \(>>\|2>&1 |\)/,/^        fi$/p' "$L/cron/maintenance.sh")"
mkdir -p "$W/fake/helpers"; printf '#!/bin/sh\necho healed\nexit 3\n' > "$W/fake/helpers/autoheal.sh"; chmod 755 "$W/fake/helpers/autoheal.sh"
AHC="$LIB; LOGFILE=$W/log/maintenance.log; NFTBAN_LIB_DIR=$W/fake; log(){ echo \"\$*\" >> $W/verdict; }; $AH"
rm -f "$W/verdict"; caller "output of the repair step" maintenance.log healed "$AHC"
is "a failed repair step is reported as failed, twice of two" "$(grep -c '^WARN' "$W/verdict")" 2
printf '#!/bin/sh\necho healed\n' > "$W/fake/helpers/autoheal.sh"; rm -f "$W/verdict"; bash -c "$AHC" >/dev/null 2>&1
is "a good repair step is reported as OK" "$(grep -c '^INFO' "$W/verdict")" 1
caller "feeds" feeds.log "one entry" "$LIB; NFTBAN_FEEDS_LOG=$W/log/feeds.log; $(fn "$L/core/nftban_feeds.sh" nftban_feeds_log); nftban_feeds_log INFO 'one entry'"
SY="$(sed -n '/"\$go_binary" sync "\$enabled_feeds_lowercase"/,/^    fi$/p' "$L/core/nftban_feeds.sh")"
printf '#!/bin/sh\necho synced\nexit ${GRC:-0}\n' > "$W/bin/gosync"; chmod 755 "$W/bin/gosync"
SYC="$LIB; NFTBAN_FEEDS_LOG=$W/log/feeds.log; go_binary=gosync; enabled_feeds_lowercase=x; nftban_feeds_log(){ :; }; nftban_feeds_sync_to_nftables_bash(){ return 9; }; f(){ $SY
}; f"
caller "feeds sync output" feeds.log synced "$SYC"
GRC=0 bash -c "$SYC" >/dev/null 2>&1; is "a good sync is good" "$?" 0
GRC=4 bash -c "$SYC" >/dev/null 2>&1; is "a failed sync goes to the fallback" "$?" 9
caller "logger" nftban.log "one entry" "source $L/helpers/nftban_logger.sh; nftban_log INFO m 'one entry'"
caller "logger, own file of a module" mod.log "one entry" "source $L/helpers/nftban_logger.sh; nftban_log_to_module_file $W/log/mod.log INFO 'one entry'"
caller "mail" mail.log "one entry" "$LIB; $(fn "$L/core/nftban_mail.sh" _mail_log); _mail_log INFO 'one entry'"
caller "login alert" login_alert.log "one entry" "$LIB; NFTBAN_LOGIN_ALERT_LOG=$W/log/login_alert.log; $(fn "$L/core/nftban_login_alert.sh" nftban_login_alert_log); nftban_login_alert_log 'one entry'"
caller "saved package files" installer.log "one entry" "export NFTBAN_DISPLACED_LOG=$W/log/installer.log; source $L/lib/displaced_config.sh; _nftban_dsp_log 'one entry'"
CF="set -Eeuo pipefail; source $L/lib/nft_writers.sh; source $L/core/nftban_firewall_conflicts.sh; NFTBAN_FIREWALL_SEVERITY=3; NFTBAN_FIREWALL_CONFLICTS=('UFW: active'); nftban_emit_firewall_conflict_alerts"
rm -rf "$W/data"; caller "firewall conflict alert" service-alerts.log "service=ufw" "rm -rf $W/data; $CF"
T="$W/data"; [[ "$(id -u)" -eq 0 ]] || T="$W/data/alerts"
[[ -e "$T/alert_throttle_firewall_ufw" ]] && no "an alert that was not written is counted as sent" || ok "an alert that was not written is not counted as sent"
HI="$(grep -E '(>> "\$incident_log"|nftban_log_line "\$incident_log")' "$L/core/nftban_health_checks_services.sh")"
is "health incidents: three places" "$(grep -c . <<<"$HI")" 3
caller "health incidents" health-incidents.log "HUNG_PROCESS" "$LIB; incident_log=$W/log/health-incidents.log; timestamp=t; pid=1; elapsed=1; root_cause=c; wchan=w; fd_count=0; cmd=c; $HI"
PB="$(sed -n '/^    _rec_log=/,/^    fi$/p' "$R/packaging/deb/preinst" | sed "s|/var/log/nftban|$W/log|g")"
fresh; sh -ec "_c=c; _bak=b; _s1=s; _stamp=t; $PB"; grep -q '^RESULT=' "$W/log/installer.log" && ok "package script: the record is written" || no "package script: no record"
fresh; ln -s "$W/out/marker" "$W/log/installer.log"; sh -ec "_c=c; _bak=b; _s1=s; _stamp=t; $PB"; is "package script, link: goes on" "$?" 0
is "package script, link: the target is unchanged" "$(cat "$W/out/marker")" marker
is "package script, link: one journal line" "$(journal)" 1
fresh; mkfifo "$W/log/installer.log"; timeout 5 sh -ec "_c=c; _bak=b; _s1=s; _stamp=t; $PB"; is "package script, FIFO: no waiting" "$?" 0

if declare -F nftban_log_line >/dev/null; then
    # A failed write (full disk): file size limit 0. The journal stub writes to a pipe, which has no such limit.
    fresh; o="$( exec 9>&1; logger(){ echo "J $*" >&9; }; export -f logger; trap '' XFSZ; ulimit -f 0; unset _NFTBAN_LOG_REFUSED
        nftban_log_line "$W/log/full" text; echo "rc=$? written=$NFTBAN_LOG_WRITTEN"
        ( seq 1 20000; exit 3 ) | nftban_log_append "$W/log/full2"; echo "rc=${PIPESTATUS[*]}" )"
    has "a write that fails: goes on, not counted as written" "$o" "rc=0 written=0"
    has "a write that fails: one journal line" "$o" "J -t nftban -p daemon.warning -- log not written: $W/log/full (cannot be opened or written)"
    has "a write that fails: the input is read to its end" "$o" "rc=3 0"
else no "no log function: a write that fails"; fi

echo "== 2b. folders are entered"
if ( source "$L/lib/log_append.sh"; declare -F nftban_enter_dir nftban_make_dir nftban_log_keep >/dev/null ) 2>/dev/null; then
    source "$L/lib/log_append.sh"; source "$L/lib/nft_writers.sh"
    N="$W/tree/nftban"
    ftree(){ fresh; unset _NFTBAN_LOG_REFUSED; rm -rf "$W/tree"; mkdir -p "$N/sub/deep"; }
    ftree; here="$PWD"
    nftban_log_line "$N/sub/deep/a.log" one; echo two | nftban_log_append "$N/sub/deep/a.log"; nftban_put_line "$N/sub/st" 7
    is "real folders: log and state are written" "$(cat "$N/sub/deep/a.log" "$N/sub/st" | tr '\n' ' ')" "one two 7 "
    is "the folder of the caller stays" "$PWD" "$here"
    nftban_make_dir "$N/n1/n2/n3"; is "missing folders are made" "$? $(test -d "$N/n1/n2/n3" && echo yes)" "0 yes"
    for how in sub sub/deep; do
        ftree; rm -rf "${N:?}/$how"; mkdir -p "$W/out/deep"; ln -s "$W/out" "$N/$how"; f="$N/sub/deep/a.log"
        nftban_log_line "$f" bad; is "link at $how: not counted as written" "$NFTBAN_LOG_WRITTEN" 0
        echo bad | nftban_log_append "$f"; nftban_put_line "$f" bad; is "link at $how: a state is refused with 1" "$?" 1
        nftban_make_dir "$N/sub/deep/new"; is "link at $how: no folder is made, status 2" "$?" 2
        is "link at $how: nothing arrives outside" "$(find "$W/out" | sort | tr '\n' ' ')" "$W/out $W/out/deep $W/out/marker "
        is "link at $how: one journal line, it names the file and the reason" "$(grep -c "$f (a folder in this path is a link" "$W/journal")" 1
    done
    ftree; chmod 0755 "$W/tree"; mv "$N" "$W/tree/disk2"; ln -s "$W/tree/disk2" "$N"; nftban_log_line "$N/sub/x.log" moved
    is "the first folder may be a link (log on another disk)" "$(cat "$W/tree/disk2/sub/x.log" 2>/dev/null)" moved
    chmod 0777 "$W/tree"; nftban_log_line "$N/sub/x.log" bad; is "but not when others can write in the folder above" "$(cat "$W/tree/disk2/sub/x.log")" moved
    chmod 0775 "$W/tree"; g="$(stat -c %g "$W/tree")"
    printf '#!/bin/sh\n[ "$1 $2" = "-G nftban" ] && echo "$F2_GIDS"\n' > "$W/bin/id"; chmod 755 "$W/bin/id"
    F2_GIDS="4242424 4242425" nftban_log_line "$N/sub/x.log" two; is "a group that can write above, nftban is not in it: written" "$(tail -n 1 "$W/tree/disk2/sub/x.log")" two
    F2_GIDS="4242424 $g" nftban_log_line "$N/sub/x.log" bad; is "a group that can write above, nftban is in it: refused" "$(tail -n 1 "$W/tree/disk2/sub/x.log")" two
    F2_GIDS="" nftban_log_line "$N/sub/x.log" bad; is "the groups of nftban are not known: refused" "$(tail -n 1 "$W/tree/disk2/sub/x.log")" two
    rm -f "$W/bin/id"; hash -r; chmod 0755 "$W/tree"
    is "a log directly in the first folder: no extra process to compare" "$(bash -c 'source "$1"; set -x; ( nftban_enter_dir "$2" )' _ "$L/lib/log_append.sh" "$W/tree/disk2/nftban_x" 2>&1 | grep -c /bin/pwd)" 0
    ftree; nftban_log_line "$N/sub/../sub/x.log" bad; [[ -e "$N/sub/x.log" ]] && no ".. in the path is used" || ok ".. in the path is refused"
    ftree; seq 1 30 > "$N/sub/k"; chmod 0604 "$N/sub/k"; i="$(stat -c '%i %u %g %a' "$N/sub/k")"; nftban_log_keep "$N/sub/k" 5; is "log_keep: the last lines stay" "$(tr '\n' ' ' < "$N/sub/k")" "26 27 28 29 30 "
    is "log_keep: it is the same file with its owner and mode" "$(stat -c '%i %u %g %a' "$N/sub/k")" "$i"
    ln -s "$W/out/marker" "$N/sub/kl"; nftban_log_keep "$N/sub/kl" 0; is "log_keep: a link is left alone" "$(cat "$W/out/marker") $(test -L "$N/sub/kl" && echo link)" "marker link"
    mkfifo "$N/sub/kf"; timeout 5 bash -c 'nftban_log_keep "$1" 1' _ "$N/sub/kf"; is "log_keep: a FIFO does not wait" "$?" 0
    if [[ $EUID -eq 0 ]] && id nftban >/dev/null 2>&1; then
        ftree; nftban_log_line "$N/sub/r.log" one; nftban_make_dir "$N/r1/r2"
        is "as root: a new log belongs to nftban" "$(stat -c '%U:%G %a' "$N/sub/r.log")" "nftban:nftban 644"
        is "as root: new folders belong to nftban" "$(stat -c '%U:%G %a' "$N/r1" "$N/r1/r2" | tr '\n' ';')" "nftban:nftban 750;nftban:nftban 750;"
        seq 1 30 > "$N/sub/m.log"; chown nftban:nftban "$N/sub/m.log"; chmod 0640 "$N/sub/m.log"; nftban_log_keep "$N/sub/m.log" 5
        is "as root: a shortened log still belongs to nftban" "$(stat -c '%U:%G %a' "$N/sub/m.log") $(wc -l < "$N/sub/m.log")" "nftban:nftban 640 5"
        chown root:root "$N/sub/m.log"; nftban_log_line "$N/sub/m.log" x; is "as root: the owner of an existing log is left alone" "$(stat -c '%U:%G' "$N/sub/m.log")" root:root
    else echo "  NOT_EXECUTED: owner of new logs and folders (needs root and the account nftban)"; fi
    is "no scratch file is left" "$(find "$N" -name '.*' | wc -l)" 0
else no "there is no function that enters the folder"; fi

echo "== 2b. without the library (an update that is only half unpacked) the work goes on"
mkdir -p "$W/nolib2"; cp -a "$L/." "$W/nolib2/"; rm -rf -- "$W/nolib2/tests" "$W/nolib2/lib/log_append.sh"
bare="$(grep -rnE 'nftban_log_(line|keep) ' "$W/nolib2" --include='*.sh' | grep -vE ':[0-9]+:[[:space:]]*#|declare -F|\|\| true$')"
is "every log call is followed by || true" "$bare" ""
# The functions are exported by the cases above. Without env -u the child has them, and the substitute is not tested.
fresh; o="$(env -u BASH_FUNC_nftban_log_tee%% NFTBAN_LIB_DIR="$W/nolib2" bash -c 'set -Eeuo pipefail; source "$1/core/nftban_feeds.sh" 2>/dev/null; rc=0; ( echo x; exit 6 ) | nftban_log_tee "$2/f" || rc=$?; echo "$rc"' _ "$W/nolib2" "$W/log")"
is "feeds: the output and the exit code of the sync stay" "$o" $'x\n6'
is "feeds: the substitute was used, no log was written" "$(test -e "$W/log/f" && echo written)" ""
sed -n '/^source .*lib\/log_append.sh"/,/^$/p' "$L/cron/maintenance.sh" > "$W/mload"
fresh; o="$(env -u BASH_FUNC_nftban_log_append%% NFTBAN_LIB_DIR="$W/nolib2" bash -c 'set -Eeuo pipefail; source "$1" 2>/dev/null; rc=0; ( echo x; exit 6 ) | nftban_log_append "$2/f" || rc=$?; echo "$rc"' _ "$W/mload" "$W/log")"
is "maintenance: it starts, and the exit code of a step stays" "$o" 6
is "maintenance: the substitute was used, no log was written" "$(test -e "$W/log/f" && echo written)" ""

echo "== 3. the feeds unit"
U="$R/install/systemd/nftban-core-feeds.service"
X="$(sed -n 's/^ExecStart=//p' "$U")"
if grep -qE '(^|[|;& ])tee ' <<<"$X"; then no "ExecStart uses plain tee"; else ok "ExecStart does not use plain tee"; fi
case "$X" in /bin/bash\ -c\ *) ok "it still starts through bash (same SELinux domain)" ;; *) no "it does not start through bash" ;; esac
# systemd takes the text between the single quotes as one word; so does this line. LIBD: where the library is.
unit(){ # LIBD: runs ExecStart with the paths of this test; the update is a stub
    local x="${X#/bin/bash -c \'}"; x="${x%\'}"
    x="${x//\/usr\/sbin\/nftban/$W/bin/nb}"; x="${x//\/usr\/lib\/nftban\/lib/$1}"; x="${x//\/var\/log\/nftban/$W/log}"
    env -u BASH_FUNC_nftban_log_tee%% /bin/bash -c "$x" 2>/dev/null
}
for rcw in 6 0; do
    printf '#!/bin/sh\necho "feed line out"; echo "feed line err" >&2\nexit %s\n' "$rcw" > "$W/bin/nb"; chmod 755 "$W/bin/nb"
    fresh; o="$(unit "$L/lib")"; is "update ends with $rcw: the unit too" "$?" "$rcw"
    is "update ends with $rcw: both lines in feeds.log" "$(grep -c 'feed line' "$W/log/feeds.log" 2>/dev/null)" 2
    is "update ends with $rcw: both lines in the journal" "$(grep -c 'feed line' <<<"$o")" 2
    fresh; o="$(unit "$W/nolib")"; is "without the library, update ends with $rcw: the unit too" "$?" "$rcw"
    is "without the library: the output is in the journal" "$(grep -c 'feed line' <<<"$o")" 2
done
fresh; ln -s "$W/out/marker" "$W/log/feeds.log"; unit "$L/lib" >/dev/null; is "feeds.log is a link: the target is unchanged" "$(cat "$W/out/marker")" marker

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
