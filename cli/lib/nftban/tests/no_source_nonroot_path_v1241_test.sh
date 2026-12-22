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
# meta:description="v1.241 NO_SOURCE_NONROOT_PATH (SEC-QUEUE-DLQ-RETRY-SOURCES-SERVICE-ACCOUNT-FILE-AS-ROOT). Plants queue task files, mail spool meta.sh and system.conf whose content is shell ($(touch marker), a ';' command tail, a bare command line, an arithmetic subscript) in an isolated fixture tree and drives the real readers: queue dlq list/retry/purge, auto-purge, process_next, eligible-task scan, nftban queue list/dlq show, mail spool status, health config check, health fix system config. Every reader must leave the marker directory empty, refuse the malformed file or keep the value as literal data, and never delete a payload path outside the mail spool. Also runs check-artifact-class-authority.sh R-6 on a planted fixture tree: a source of a service-account path and an unresolvable source are findings, a lib-dir source is not. Fails on the pre-v1.241 code. Hermetic, runs as any user, no host state, no network."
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

# --- G1: gate R-6 on a planted fixture tree ------------------------------------------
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
sed -n '/R-6/,/RESULT/p' <<< "$gout" > "$TOP/g.out"
grep -q 'planted.sh:5 source "\$f": .*queue' "$TOP/g.out" && ok "G1 R-6 flags a source of a service-account path" || bad "G1 R-6 missed the queue source: $(cat "$TOP/g.out")"
grep -q 'planted.sh:6 \. ' "$TOP/g.out" && ok "G1 R-6 flags an unresolvable source target" || bad "G1 R-6 missed the unresolved source"
grep -q 'planted.sh:2 ' "$TOP/g.out" && bad "G1 R-6 flagged a lib-dir source" || ok "G1 R-6 accepts a lib-dir source"
if grep -q '^NO_SOURCE_MODE = "blocking"' "$REPO/scripts/ci/check-artifact-class-authority.sh"; then
    [[ $grc -ne 0 ]] && ok "G1 blocking mode fails the gate on findings" || bad "G1 blocking mode exited 0 with findings"
fi

echo
echo "no_source_nonroot_path_v1241: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
