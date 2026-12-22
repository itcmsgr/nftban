#!/usr/bin/env bash
# =============================================================================
# NFTBan - files another account can change are parsed as data, never sourced
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="no_source_nonroot_path_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 NO_SOURCE_NONROOT_PATH (SEC-QUEUE-DLQ-RETRY-SOURCES-SERVICE-ACCOUNT-FILE-AS-ROOT). Plants queue task files, mail spool meta.sh and system.conf whose content is shell ($(touch marker), a ';' command tail, a bare command line, an arithmetic subscript) in an isolated fixture tree and drives the real readers: queue dlq list/retry/purge, auto-purge, process_next, eligible-task scan, nftban queue list/dlq show, mail spool status, health config check, health fix system config. Every reader must leave the marker directory empty, refuse the malformed file or keep the value as literal data, and never delete a payload path outside the mail spool. Also runs check-artifact-class-authority.sh R-7 on a planted fixture tree: a source of a service-account path and an unresolvable source are findings, a lib-dir source is not. Fails on the pre-v1.241 code. Hermetic, runs as any user, no host state, no network."
#
# meta:inventory.files="no_source_nonroot_path_v1241_test.sh"
# meta:inventory.binaries="bash,python3,stat,touch"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_RUN_DIR,NFTBAN_LOG_DIR,NFTBAN_MAIL_SPOOL_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="no_source_nonroot_path_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="queue"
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
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="$(cd "$LIBROOT/../../.." && pwd)"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

TOP="$(mktemp -d "${TMPDIR:-/tmp}/nsnp_v1241.XXXXXX")" || exit 2
trap 'rm -rf -- "$TOP"' EXIT
MK="$TOP/markers"

# Fresh fixture tree per row: data/queue/{pending,work,dlq}, mailspool, config, run, log.
fresh() {
    rm -rf -- "$TOP/f" "$MK"
    mkdir -p "$MK" "$TOP/f/etc/conf.d" "$TOP/f/run" "$TOP/f/log" \
        "$TOP/f/data/queue/pending" "$TOP/f/data/queue/work" "$TOP/f/data/queue/dlq" \
        "$TOP/f/data/metrics/counters" "$TOP/f/data/mailspool" "$TOP/f/data/config"
    Q="$TOP/f/data/queue"
    SPOOL="$TOP/f/data/mailspool"
}
no_marker() { [[ -z "$(ls -A "$MK" 2>/dev/null)" ]]; }
env_fx() {
    env NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_CONFIG_DIR="$TOP/f/etc" NFTBAN_DATA_DIR="$TOP/f/data" \
        NFTBAN_RUN_DIR="$TOP/f/run" NFTBAN_LOG_DIR="$TOP/f/log" NFTBAN_MAIL_SPOOL_DIR="$TOP/f/data/mailspool" "$@"
}
# Run bash code with the queue library loaded.
qrun() { env_fx bash -c 'source "$NFTBAN_LIB_DIR/helpers/nftban_task_queue.sh" >/dev/null 2>&1 || exit 97; '"$1" _ "${@:2}"; }

# --- planted files ---------------------------------------------------------
ID1="20261222T000000Z-mail_send-0000aaaa"
ID2="20261222T000000Z-mail_send-0000bbbb"
plant_subst() {   # $1 file, $2 marker: accepted keys, value is shell
    printf '%s\n' "TASK_ID=\"$ID1\"" 'TASK_TYPE="mail_send"' \
        "TASK_DESCRIPTION=\"\$(touch $MK/$2)\"" 'TASK_CREATED_EPOCH="1"' 'TASK_RETRIES="0"' \
        'TASK_NEXT_ATTEMPT_EPOCH="0"' 'TASK_LAST_ERROR=""' 'TASK_PAYLOAD_FILE=""' > "$1"
}
plant_semi() {    # $1 file, $2 marker, $3 payload path: a ';' tail and a bare command
    printf '%s\n' "TASK_ID=\"$ID2\"" "TASK_TYPE=\"mail_send\";touch $MK/$2" \
        "touch $MK/$2.bare" "TASK_PAYLOAD_FILE=\"${3:-}\"" 'TASK_DLQ_EPOCH="1"' > "$1"
}

# --- Q1: dlq list -------------------------------------------------------------
fresh
plant_subst "$Q/dlq/$ID1.task" q1s; plant_semi "$Q/dlq/$ID2.task" q1b
out=$(qrun 'nftban_queue_dlq_list' 2>&1)
no_marker && ok "Q1 dlq list runs nothing from task files" || bad "Q1 dlq list executed task content: $(ls "$MK")"
grep -q "$ID2 | INVALID" <<< "$out" && ok "Q1 malformed task file is refused" || bad "Q1 malformed task not refused: $out"
grep -qF "\$(touch $MK/q1s)" <<< "$out" && ok "Q1 shell in a value is listed as literal data" || bad "Q1 value not literal: $out"

# --- Q2: dlq retry --------------------------------------------------------------
fresh
plant_subst "$Q/dlq/$ID1.task" q2s; plant_semi "$Q/dlq/$ID2.task" q2b
qrun 'nftban_queue_dlq_retry "$1"' "$ID1" >/dev/null 2>&1; rc1=$?
qrun 'nftban_queue_dlq_retry "$1"' "$ID2" >/dev/null 2>&1; rc2=$?
no_marker && ok "Q2 dlq retry runs nothing from task files" || bad "Q2 dlq retry executed task content: $(ls "$MK")"
[[ $rc1 -eq 0 && -f "$Q/pending/$ID1.task" ]] && grep -qF "\$(touch $MK/q2s)" "$Q/pending/$ID1.task" \
    && ok "Q2 valid task retried, value kept as data" || bad "Q2 valid task not retried as data (rc=$rc1)"
[[ $rc2 -ne 0 && -f "$Q/dlq/$ID2.task" ]] && ok "Q2 malformed task refused and left in the DLQ" || bad "Q2 malformed task retried (rc=$rc2)"

# --- Q3: purge + auto-purge: no execution, no delete outside the spool ------------
for fn in 'nftban_queue_dlq_purge 0' '_queue_auto_purge_dlq'; do
    fresh
    echo keep > "$TOP/f/victim"
    plant_subst "$Q/dlq/$ID1.task" q3s
    plant_semi "$Q/dlq/$ID2.task" q3b "$TOP/f/victim"
    touch -d '@1000000000' "$Q/dlq/$ID2.task"
    NFTBAN_QUEUE_DLQ_AUTO_RETENTION_DAYS=0 qrun "$fn" >/dev/null 2>&1
    [[ ! -e "$Q/dlq/$ID1.task" ]] && ok "Q3 $fn ran (valid aged task purged)" || bad "Q3 $fn did not run"
    no_marker && ok "Q3 $fn runs nothing from task files" || bad "Q3 $fn executed task content: $(ls "$MK")"
    [[ -f "$TOP/f/victim" ]] && ok "Q3 $fn never deletes a payload path outside the spool" || bad "Q3 $fn deleted $TOP/f/victim"
    [[ ! -e "$Q/dlq/$ID2.task" ]] && ok "Q3 $fn still ages out a refused file (file time)" || bad "Q3 $fn kept the refused file"
done

# --- Q4: process_next: malformed task -> DLQ unparsed; payload is data ----------
fresh
plant_semi "$Q/pending/$ID2.task" q4b
qrun 'nftban_queue_process_next' >/dev/null 2>&1; rc=$?
no_marker && ok "Q4 processor runs nothing from a task file" || bad "Q4 processor executed task content: $(ls "$MK")"
[[ $rc -eq 3 && -f "$Q/dlq/$ID2.task" ]] && ok "Q4 malformed task moved to the DLQ unparsed (rc 3)" || bad "Q4 malformed task not refused (rc=$rc)"
fresh
mkdir -p "$SPOOL/mail-a1"
printf '%s\n' 'MAIL_TO="ops@example.invalid"' "MAIL_SUBJECT=\"\$(touch $MK/q4p)\"" \
    "MAIL_BODY_FILE=\"\$(touch $MK/q4p2)\"" 'MAIL_CREATED_EPOCH="1"' > "$SPOOL/mail-a1/meta.sh"
plant_subst "$Q/pending/$ID1.task" q4s
sed -i "s|^TASK_PAYLOAD_FILE=.*|TASK_PAYLOAD_FILE=\"$SPOOL/mail-a1/meta.sh\"|" "$Q/pending/$ID1.task"
qrun 'nftban_queue_process_next' >/dev/null 2>&1
no_marker && ok "Q4 mail payload is parsed as data, nothing runs" || bad "Q4 mail payload executed: $(ls "$MK")"

# --- Q5: eligible-task scan: no arithmetic evaluation of a task value -------------
fresh
plant_subst "$Q/pending/$ID1.task" q5s
sed -i "s|^TASK_NEXT_ATTEMPT_EPOCH=.*|TASK_NEXT_ATTEMPT_EPOCH=\"a[\$(touch $MK/q5a)]\"|" "$Q/pending/$ID1.task"
qrun '_queue_get_next_eligible_task' >/dev/null 2>&1
no_marker && ok "Q5 next-attempt value is never evaluated as arithmetic" || bad "Q5 arithmetic subscript executed: $(ls "$MK")"

# --- Q6: nftban queue list / dlq show (cli) ---------------------------------------
fresh
plant_semi "$Q/pending/$ID2.task" q6b; plant_semi "$Q/dlq/$ID2.task" q6c
crun() { env_fx bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_queue.sh" >/dev/null 2>&1 || exit 97; set +e; '"$1" _ "${@:2}"; }
out=$(crun '_queue_list_pending' 2>&1); rcl=$?
crun '_queue_dlq_show "$1"' "$ID2" >/dev/null 2>&1; rcs=$?
if [[ $rcl -eq 97 ]]; then
    bad "Q6 cmd_queue.sh could not be loaded in the fixture"
else
    no_marker && ok "Q6 queue list / dlq show run nothing from task files" || bad "Q6 cli executed task content: $(ls "$MK")"
    grep -q "INVALID" <<< "$out" && [[ $rcs -ne 0 ]] && ok "Q6 malformed task refused by list and show" || bad "Q6 not refused (show rc=$rcs): $out"
fi

# --- M1: mail spool status ----------------------------------------------------------
fresh
mkdir -p "$SPOOL/mail-b1" "$SPOOL/mail-b2"
printf '%s\n' 'MAIL_TO="ops@example.invalid"' "touch $MK/m1bare" 'MAIL_CREATED_EPOCH="1"' > "$SPOOL/mail-b1/meta.sh"
printf '%s\n' 'MAIL_TO="ops@example.invalid"' "MAIL_SUBJECT=\"\$(touch $MK/m1s)\"" 'MAIL_CREATED_EPOCH="1"' > "$SPOOL/mail-b2/meta.sh"
env_fx bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_mail.sh" >/dev/null 2>&1 || exit 97; nftban_mail_spool_status' >/dev/null 2>&1; rc=$?
[[ $rc -ne 97 ]] || bad "M1 nftban_mail.sh could not be loaded in the fixture"
no_marker && ok "M1 mail spool status runs nothing from meta.sh" || bad "M1 mail spool status executed meta.sh: $(ls "$MK")"

# --- S1: system.conf (health check + health fix) -------------------------------------
fresh
printf '%s\n' '# planted' "touch $MK/s1bare" 'NFTBAN_UID=1' > "$TOP/f/data/config/system.conf"
env_fx bash -c 'HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_NOT_INSTALLED=4 HEALTH_DISABLED=5
    declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=(); NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()
    source "$NFTBAN_LIB_DIR/core/nftban_health_checks_config.sh" >/dev/null 2>&1 || exit 97
    set +e; nftban_health_check_config; echo "issues=${NFTBAN_HEALTH_ISSUES[config]:-}"' > "$TOP/s1.out" 2>&1
grep -q "not a valid KEY=value file" "$TOP/s1.out" && ok "S1 health check refuses a malformed system.conf" || bad "S1 not refused: $(tail -2 "$TOP/s1.out")"
no_marker && ok "S1 health check runs nothing from system.conf" || bad "S1 health check executed system.conf: $(ls "$MK")"
fresh
printf '%s\n' "touch $MK/s2bare" > "$TOP/f/data/config/system.conf"
env_fx bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_health_fixes.sh" >/dev/null 2>&1 || exit 97
    set +e; declare -F nftban_health_fix_system_config >/dev/null || exit 98; nftban_health_fix_system_config' >/dev/null 2>&1
no_marker && ok "S2 health fix runs nothing from system.conf" || bad "S2 health fix executed system.conf: $(ls "$MK")"

# --- R1: reader contract ---------------------------------------------------------
fresh
printf '%s\n' 'A="x"' 'B=y' > "$TOP/kv1"; printf '%s\n' 'A="x"' 'C="z"' > "$TOP/kv2"
ln -s "$TOP/kv1" "$TOP/kv3"
r=$(bash -c 'source "$1/lib/nftban_config_kv.sh"; A=pre; B=pre
    nftban_config_kv_read "$2" A B; echo "r1=$? A=$A B=$B"
    nftban_config_kv_read "$3" A B 2>/dev/null; echo "r2=$? A=$A B=$B"
    nftban_config_kv_read "$4" A B 2>/dev/null; echo "r3=$?"' _ "$LIBROOT" "$TOP/kv1" "$TOP/kv2" "$TOP/kv3" 2>&1)
grep -q "r1=0 A=x B=y" <<< "$r" && ok "R1 reader parses KEY=\"v\" and KEY=v" || bad "R1 reader parse: $r"
grep -q "r2=2 A= B=" <<< "$r" && ok "R1 unknown key refuses the file and sets nothing" || bad "R1 unknown key: $r"
grep -q "r3=3" <<< "$r" && ok "R1 symlink is refused" || bad "R1 symlink: $r"

# --- P: root never operates on the queue (D13 option C) ------------------------------
# The rows emulate root by redefining _queue_is_root, with stub `runuser` and `id` first
# on PATH: they prove every root entry point hands the work to `runuser -u nftban` and
# touches nothing itself; and that a failed switch stops (rc 125), never runs as root.
STUB="$TOP/stub"; mkdir -p "$STUB"
cat > "$STUB/runuser" <<'EOS'
#!/usr/bin/env bash
[[ -n "${STUB_RUNUSER_FAIL:-}" ]] && { echo "runuser: cannot set groups: Operation not permitted" >&2; exit 1; }
[[ "$*" == "-u nftban -- true" ]] && exit 0
printf '%s\n' "$*" >> "$RUNUSER_LOG"
exit 0
EOS
cat > "$STUB/id" <<'EOS'
#!/usr/bin/env bash
if [[ "$*" == "-u nftban" ]]; then [[ -n "${STUB_NO_NFTBAN:-}" ]] && exit 1; echo 990; exit 0; fi
exec /usr/bin/id "$@"
EOS
chmod +x "$STUB/runuser" "$STUB/id"
asroot() { env_fx env PATH="$STUB:$PATH" RUNUSER_LOG="$TOP/runuser.log" bash -c \
    'source "$NFTBAN_LIB_DIR/'"$1"'" >/dev/null 2>&1 || exit 97; _queue_is_root() { return 0; }; set +e; '"$2" _ "${@:3}"; }
for row in 'helpers/nftban_task_queue.sh#nftban_queue_add feeds_sync d#nftban_queue_add' \
           'helpers/nftban_task_queue.sh#nftban_queue_process_next#nftban_queue_process_next' \
           'helpers/nftban_task_queue.sh#nftban_queue_dlq_retry x#nftban_queue_dlq_retry' \
           'helpers/nftban_task_queue.sh#nftban_queue_dlq_purge 0#nftban_queue_dlq_purge' \
           'helpers/nftban_task_queue.sh#nftban_queue_dlq_list#nftban_queue_dlq_list' \
           'helpers/nftban_task_queue.sh#echo body | nftban_queue_spool_mail txt a@example.invalid s#nftban_queue_spool_mail' \
           'helpers/nftban_task_queue.sh#nftban_queue_spool_status#nftban_queue_spool_status' \
           'cli/cmd_queue.sh#nftban_cmd_queue status#nftban_cmd_queue status'; do
    IFS='#' read -r lib code want <<< "$row"
    fresh; rm -f "$TOP/runuser.log"
    asroot "$lib" "$code" >/dev/null 2>&1; rc=$?
    if [[ $rc -eq 0 ]] && grep -q -- "^-u nftban -- env NFTBAN_LIB_DIR=.* bash -c .* nftban-queue ${want}" "$TOP/runuser.log" 2>/dev/null \
        && [[ -z "$(find "$Q" "$SPOOL" "$TOP/f/log" "$TOP/f/data/metrics" -mindepth 1 -newer "$STUB/id" ! -type d 2>/dev/null)" ]]; then
        ok "P1 as root, ${want} runs as nftban via runuser and writes nothing itself"
    else
        bad "P1 as root, ${want} did not switch (rc=$rc, runuser: $(cat "$TOP/runuser.log" 2>/dev/null))"
    fi
done
fresh; rm -f "$TOP/runuser.log"
out=$(STUB_NO_NFTBAN=1 asroot helpers/nftban_task_queue.sh 'nftban_queue_add feeds_sync d' 2>&1); rc=$?
[[ $rc -eq 125 && ! -e "$TOP/runuser.log" && -z "$(ls -A "$Q/pending")" ]] && grep -q "not possible" <<< "$out" \
    && ok "P2 switch unavailable: refused (rc 125), nothing written as root" || bad "P2 failed switch did not stop (rc=$rc): $out"
fresh; rm -f "$TOP/runuser.log"
out=$(STUB_RUNUSER_FAIL=1 asroot helpers/nftban_task_queue.sh 'nftban_queue_add feeds_sync d' 2>&1); rc=$?
[[ $rc -eq 125 && -z "$(ls -A "$Q/pending")" ]] && grep -q "not possible" <<< "$out" \
    && ok "P3 switch refused by the system (confined unit): rc 125, clear message, nothing written as root" || bad "P3 refused switch not reported (rc=$rc): $out"

# --- B1: _queue_init as root changes nothing (symlinked dlq/ and queue.log) -------------
fresh; mkdir -p "$TOP/f/outside/dir"; chmod 0755 "$TOP/f/outside/dir"; echo x > "$TOP/f/outside/file"; chmod 0600 "$TOP/f/outside/file"
rmdir "$Q/dlq"; ln -s "$TOP/f/outside/dir" "$Q/dlq"; ln -s "$TOP/f/outside/file" "$TOP/f/log/queue.log"
asroot helpers/nftban_task_queue.sh '_queue_init' >/dev/null 2>&1; rc=$?
[[ $rc -ne 0 && "$(stat -c %a "$TOP/f/outside/dir")" == 755 && "$(stat -c %a "$TOP/f/outside/file")" == 600 ]] \
    && ok "B1 _queue_init as root refuses and changes no mode/owner through a symlink" \
    || bad "B1 _queue_init as root followed a symlink (rc=$rc dir=$(stat -c %a "$TOP/f/outside/dir") file=$(stat -c %a "$TOP/f/outside/file"))"

# --- B2: task rewrite is a new file + rename: a planted symlink is replaced, not followed --
fresh; echo ORIGINAL > "$TOP/f/victim"
printf '%s\n' "TASK_ID=\"$ID1\"" 'TASK_TYPE="mail_send"' 'TASK_DESCRIPTION="d"' 'TASK_CREATED_EPOCH="1"' \
    'TASK_RETRIES="0"' 'TASK_NEXT_ATTEMPT_EPOCH="0"' 'TASK_LAST_ERROR=""' 'TASK_PAYLOAD_FILE=""' > "$Q/dlq/$ID1.task"
env_fx env VICTIM="$TOP/f/victim" QDLQ="$Q/dlq" TID="$ID1" bash -c 'source "$NFTBAN_LIB_DIR/helpers/nftban_task_queue.sh" >/dev/null 2>&1 || exit 97
    eval "_orig_$(declare -f nftban_config_kv_read)"
    nftban_config_kv_read() { _orig_nftban_config_kv_read "$@"; local r=$?; [[ "$1" == "$QDLQ/$TID.task" ]] && ln -sfn "$VICTIM" "$1"; return $r; }
    nftban_queue_dlq_retry "$TID"' >/dev/null 2>&1
[[ "$(cat "$TOP/f/victim")" == ORIGINAL && -f "$Q/pending/$ID1.task" && ! -L "$Q/pending/$ID1.task" ]] \
    && ok "B2 dlq retry with the task swapped for a symlink: victim untouched, regular task in pending" \
    || bad "B2 rewrite followed the symlink: victim now '$(head -c 40 "$TOP/f/victim")'"
[[ -z "$(find "$Q" -name '.task.*' 2>/dev/null)" ]] && ok "B2 no temporary file left behind" || bad "B2 temporary file left: $(find "$Q" -name '.task.*')"

# --- S1: reader is bounded on the opened descriptor ----------------------------------------
head -c 5000000 /dev/zero | tr '\0' a | sed '1s/^/K="/' > "$TOP/long"
out=$(bash -c 'source "$1/lib/nftban_config_kv.sh"; nftban_config_kv_read "$2" K; echo "rc=$?"' _ "$LIBROOT" "$TOP/long" 2>&1)
grep -q 'longer than 4096' <<< "$out" && grep -q 'rc=6' <<< "$out" \
    && ok "S1 a 5 MB line is refused at 4096 characters (rc 6)" || bad "S1 long line not refused by the cap: ${out:0:200}"

# --- N1: control bytes never reach the terminal or the log ---------------------------------
fresh
printf '%s\n' "TASK_ID=\"$ID1\"" 'TASK_TYPE="nosuch"' "TASK_DESCRIPTION=\"x$(printf '\033')]0;t$(printf '\007\r')y\"" \
    'TASK_CREATED_EPOCH="1"' 'TASK_RETRIES="0"' 'TASK_NEXT_ATTEMPT_EPOCH="0"' "TASK_LAST_ERROR=\"e$(printf '\033')[2J\"" \
    'TASK_PAYLOAD_FILE=""' 'TASK_DLQ_EPOCH="1"' > "$Q/dlq/$ID1.task"
cp "$Q/dlq/$ID1.task" "$Q/pending/$ID1.task"
out=$(qrun 'nftban_queue_dlq_list; nftban_queue_process_next' 2>&1)
if LC_ALL=C grep -q $'[\x01-\x08\x0b-\x1f\x7f]' <<< "$out" || LC_ALL=C grep -q $'[\x01-\x08\x0b-\x1f\x7f]' "$TOP/f/log/queue.log" 2>/dev/null; then
    bad "N1 control bytes printed or logged"
else
    grep -q "x?]0;t??y" <<< "$out" && ok "N1 description shown and logged without control bytes" || bad "N1 description not shown: ${out:0:200}"
fi

# --- W1: spool writer (nftban_queue_spool_mail) ---------------------------------------------
fresh
printf 'line1\nline2\n' | qrun 'nftban_queue_spool_mail html "a\"b@example.invalid
x" "s\\ub"' >/dev/null 2>&1; rc=$?
ent=$(find "$SPOOL" -mindepth 1 -maxdepth 1 -type d -name 'mail-*' -print -quit)
# shellcheck disable=SC2016
chk=$(bash -c 'source "$1/lib/nftban_config_kv.sh"; nftban_config_kv_read "$2/meta.sh" MAIL_TO MAIL_SUBJECT MAIL_BODY_FILE MAIL_CREATED_EPOCH && printf "%s|%s|%s" "$MAIL_TO" "$MAIL_SUBJECT" "$MAIL_BODY_FILE"' _ "$LIBROOT" "$ent" 2>&1)
[[ $rc -eq 0 && "$chk" == "a_b@example.invalid_x|s_ub|$ent/body.html" && "$(cat "$ent/body.html")" == $'line1\nline2' ]] \
    && [[ -n "$(ls "$Q/pending")" ]] && grep -q "TASK_PAYLOAD_FILE=\"$ent/meta.sh\"" "$Q"/pending/*.task \
    && ok "W1 spool entry: sanitized one-line values, body inside the entry, task queued" || bad "W1 spool writer (rc=$rc): $chk"

# --- W2-W5: F6 crash recovery: a task claimed by a processor that is gone is recovered --------------
# (the lock holder is the only processor; before v1.241 only the stuck-lock path did this, so after a
# crash or a reboot a claimed task stayed in work/ and never ran again). A recovered orphan counts as
# one failed attempt through the existing failure path, so it ends in the DLQ at QUEUE_MAX_RETRIES.
plant_ok() {      # $1 file, $2 retries: a well-formed task
    printf '%s\n' "TASK_ID=\"$ID1\"" 'TASK_TYPE="feeds_sync"' 'TASK_DESCRIPTION="w"' \
        'TASK_CREATED_EPOCH="1"' "TASK_RETRIES=\"$2\"" 'TASK_NEXT_ATTEMPT_EPOCH="0"' \
        'TASK_LAST_ERROR=""' 'TASK_PAYLOAD_FILE=""' > "$1"
}
fresh
plant_ok "$Q/work/$ID1.task" 0; printf '4194303\n1\n' > "$TOP/f/run/queue.lock"
NFTBAN_QUEUE_LOCK_STUCK_THRESHOLD=0 qrun '_queue_acquire_lock' >/dev/null 2>&1; rc=$?
[[ $rc -eq 0 && ! -e "$Q/work/$ID1.task" ]] && grep -q '^TASK_RETRIES="1"$' "$Q/pending/$ID1.task" 2>/dev/null \
    && ok "W2 stale lock (dead processor): its claimed task is back in pending, one attempt counted" \
    || bad "W2 orphan not recovered (rc=$rc): $(ls "$Q/work" "$Q/pending")"
fresh
plant_ok "$Q/work/$ID1.task" 0
qrun '_queue_acquire_lock' >/dev/null 2>&1; rc=$?
[[ $rc -eq 0 && -f "$Q/work/$ID1.task" && ! -e "$Q/pending/$ID1.task" ]] \
    && ok "W3 a task claimed less than the stuck threshold ago is left in work (a live processor's)" || bad "W3 fresh claim moved (rc=$rc)"
fresh
echo WORKCOPY > "$Q/work/$ID1.task"; echo PENDINGCOPY > "$Q/pending/$ID1.task"
NFTBAN_QUEUE_LOCK_STUCK_THRESHOLD=0 qrun '_queue_acquire_lock' >/dev/null 2>&1
[[ "$(cat "$Q/pending/$ID1.task")" == PENDINGCOPY && "$(cat "$Q/work/$ID1.task")" == WORKCOPY ]] \
    && ok "W4 a pending task of the same name is never overwritten" || bad "W4 pending overwritten"
fresh
plant_ok "$Q/work/$ID1.task" 0; n=0
while (( n < 3 )); do   # QUEUE_MAX_RETRIES=3: each round the processor "dies" holding the task
    [[ -f "$Q/pending/$ID1.task" ]] && mv "$Q/pending/$ID1.task" "$Q/work/"
    rm -f "$TOP/f/run/queue.lock"
    NFTBAN_QUEUE_MAX_RETRIES=3 NFTBAN_QUEUE_LOCK_STUCK_THRESHOLD=0 qrun '_queue_acquire_lock && _queue_release_lock' >/dev/null 2>&1
    n=$((n + 1))
done
[[ -f "$Q/dlq/$ID1.task" && ! -e "$Q/pending/$ID1.task" && ! -e "$Q/work/$ID1.task" ]] \
    && grep -q '^TASK_DLQ_REASON="max_retries_exceeded"$' "$Q/dlq/$ID1.task" \
    && ok "W5 an orphan recovered QUEUE_MAX_RETRIES times ends in the DLQ, not in pending" \
    || bad "W5 orphan loop not bounded: work=[$(ls "$Q/work")] pending=[$(ls "$Q/pending")] dlq=[$(ls "$Q/dlq")]"

# --- G1: gate R-7 on a planted fixture tree ------------------------------------------
G="$TOP/g"
mkdir -p "$G/scripts/ci" "$G/build" "$G/internal/logretention" "$G/cli/lib/nftban/lib"
cp "$REPO/scripts/ci/check-artifact-class-authority.sh" "$G/scripts/ci/"
cp "$REPO/build/fhs-spec.yaml" "$G/build/"
cp "$REPO/internal/logretention/inventory.go" "$G/internal/logretention/"
cat > "$G/cli/lib/nftban/lib/planted.sh" <<'EOF'
#!/usr/bin/env bash
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh"
_planted() {
    local f="${NFTBAN_DATA_DIR:-/var/lib/nftban}/queue/dlq/$1.task"
    source "$f"
    . "$(some_unknown_function)"
}
EOF
gout=$(bash "$G/scripts/ci/check-artifact-class-authority.sh" 2>&1); grc=$?
sed -n '/R-7/,/RESULT/p' <<< "$gout" > "$TOP/g.out"
grep -q 'planted.sh:5 source "\$f": .*queue' "$TOP/g.out" && ok "G1 R-7 flags a source of a service-account path" || bad "G1 R-7 missed the queue source: $(cat "$TOP/g.out")"
grep -q 'planted.sh:6 \. ' "$TOP/g.out" && ok "G1 R-7 flags an unresolvable source target" || bad "G1 R-7 missed the unresolved source"
grep -q 'planted.sh:2 ' "$TOP/g.out" && bad "G1 R-7 flagged a lib-dir source" || ok "G1 R-7 accepts a lib-dir source"
if grep -q '^NO_SOURCE_MODE = "blocking"' "$REPO/scripts/ci/check-artifact-class-authority.sh"; then
    [[ $grc -ne 0 ]] && ok "G1 blocking mode fails the gate on findings" || bad "G1 blocking mode exited 0 with findings"
fi

echo
echo "no_source_nonroot_path_v1241: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
