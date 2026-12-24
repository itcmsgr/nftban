#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_task_queue"
# meta:type="helper"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Async task queue with retry, exponential backoff, and dead-letter queue"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
#
# Architecture:
#   pending/  - New tasks waiting to be processed
#   work/     - Task currently being processed (atomic claim via rename)
#   dlq/      - Failed tasks after max retries (manual review required)
#
# Task file format:
#   TASK_ID="<timestamp>-<type>-<rand>"
#   TASK_TYPE="feeds_sync|geoban_apply|mail_send|..."
#   TASK_DESCRIPTION="Human-readable description"
#   TASK_CREATED_EPOCH="<unix timestamp>"
#   TASK_RETRIES="0"
#   TASK_NEXT_ATTEMPT_EPOCH="0"
#   TASK_LAST_ERROR=""
#   TASK_PAYLOAD_FILE=""  # Optional: path to JSON payload
#
# Processing flow:
#   1. Timer triggers every 2 minutes
#   2. Claim oldest eligible task (NEXT_ATTEMPT_EPOCH <= now) via atomic rename
#   3. Execute task handler
#   4. On success: delete task, increment success counter
#   5. On failure: increment RETRIES, calculate backoff, move back to pending
#   6. If RETRIES >= MAX: move to DLQ, emit alert
#
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${NFTBAN_TASK_QUEUE_LOADED:-}" ]] && return 0
readonly NFTBAN_TASK_QUEUE_LOADED=1

# Source central config
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

# =============================================================================
# CONFIGURATION (with safe defaults)
# =============================================================================

readonly QUEUE_MAX_RETRIES="${NFTBAN_QUEUE_MAX_RETRIES:-3}"
readonly QUEUE_BACKOFF_BASE="${NFTBAN_QUEUE_BACKOFF_BASE_SECONDS:-30}"
readonly QUEUE_BACKOFF_MAX="${NFTBAN_QUEUE_BACKOFF_MAX_SECONDS:-900}"
readonly QUEUE_LOCK_STUCK_THRESHOLD="${NFTBAN_QUEUE_LOCK_STUCK_THRESHOLD:-1200}"

# CWE-400 mitigation: Bounded queue to prevent resource exhaustion
readonly QUEUE_MAX_PENDING="${NFTBAN_QUEUE_MAX_PENDING:-10000}"
readonly QUEUE_DLQ_AUTO_RETENTION_DAYS="${NFTBAN_QUEUE_DLQ_AUTO_RETENTION_DAYS:-7}"

readonly QUEUE_PENDING_DIR="${NFTBAN_QUEUE_PENDING_DIR:-${NFTBAN_DATA_DIR}/queue/pending}"
readonly QUEUE_WORK_DIR="${NFTBAN_QUEUE_WORK_DIR:-${NFTBAN_DATA_DIR}/queue/work}"
readonly QUEUE_DLQ_DIR="${NFTBAN_QUEUE_DLQ_DIR:-${NFTBAN_DATA_DIR}/queue/dlq}"
readonly QUEUE_LOCK_FILE="${NFTBAN_RUN_DIR}/queue.lock"
readonly QUEUE_LOG="${NFTBAN_LOG_DIR}/queue.log"
readonly QUEUE_METRICS_FILE="${NFTBAN_QUEUE_METRICS_FILE:-${NFTBAN_DATA_DIR}/metrics/queue.prom}"

# Counters directory (atomic increment files)
readonly QUEUE_COUNTERS_DIR="${NFTBAN_DATA_DIR}/metrics/counters"

# =============================================================================
# SOURCE TASK HANDLERS (after config is loaded)
# =============================================================================

: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/core/nftban_feeds.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" 2>/dev/null || true
# feeds_sync / geoban_apply ask the daemon for its full sync (nft_ipc_sync); see _queue_execute_task.
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
# Task and payload files are DATA (v1.241 NO_SOURCE_NONROOT_PATH): read with nftban_config_kv_read.
# shellcheck source=../lib/nftban_config_kv.sh
source "${NFTBAN_LIB_DIR}/lib/nftban_config_kv.sh" || return 1

# =============================================================================
# TASK FILES ARE DATA (v1.241 NO_SOURCE_NONROOT_PATH)
# =============================================================================
# queue/{pending,work,dlq} and mailspool/ belong to the nftban service account
# (fhs-spec). Sourcing them ran a planted line in whoever read them; they are parsed
# with a closed key list and every value used is validated here. Root no longer
# reads or writes them at all (ROOT NEVER OPERATES ON THE QUEUE, below).

readonly _QUEUE_TASK_KEYS="TASK_ID TASK_TYPE TASK_DESCRIPTION TASK_CREATED_EPOCH TASK_RETRIES TASK_NEXT_ATTEMPT_EPOCH TASK_LAST_ERROR TASK_PAYLOAD_FILE TASK_DLQ_EPOCH TASK_DLQ_REASON"

# Loads TASK_* from a task file. Returns 1, with every TASK_* empty, for anything
# that is not a well-formed task file.
_queue_task_load() {
    local f="$1" v n ok=1
    local -a keys
    IFS=' ' read -r -a keys <<< "$_QUEUE_TASK_KEYS"
    if nftban_config_kv_read "$f" "${keys[@]}" 2>/dev/null; then
        ok=0
        [[ "$TASK_ID" =~ ^[A-Za-z0-9_-]+$ ]] || ok=1
        [[ "$TASK_TYPE" =~ ^[a-z][a-z0-9_]*$ ]] || ok=1
        # Numbers reach arithmetic contexts; only digits are numbers.
        for n in TASK_CREATED_EPOCH TASK_RETRIES TASK_NEXT_ATTEMPT_EPOCH TASK_DLQ_EPOCH; do
            v="${!n}"
            [[ -z "$v" || "$v" =~ ^[0-9]{1,12}$ ]] || ok=1
        done
        if [[ -n "$TASK_PAYLOAD_FILE" ]] && ! _queue_payload_path_ok "$TASK_PAYLOAD_FILE"; then
            ok=1
        fi
    fi
    if [[ "$ok" -ne 0 ]]; then
        for n in "${keys[@]}"; do printf -v "$n" '%s' ''; done
        return 1
    fi
    # Free-text fields are printed to an operator terminal and written to logs:
    # no control bytes (escape sequences, CR) survive the load.
    for n in TASK_DESCRIPTION TASK_LAST_ERROR TASK_DLQ_REASON; do
        printf -v "$n" '%s' "${!n//[[:cntrl:]]/?}"
    done
    return 0
}

# A payload is <mailspool>/mail-<id>/meta.sh, the only payload nftban_queue_add callers
# write (nftban_mail.sh). Anything else would let a task file name a path root then
# reads, prints or deletes.
_queue_payload_path_ok() {
    local p="$1"
    local spool="${NFTBAN_MAIL_SPOOL_DIR:-${NFTBAN_DATA_DIR}/mailspool}"
    [[ "$p" == "$spool"/mail-*/meta.sh ]] || return 1
    local id="${p#"$spool"/}"
    id="${id%/meta.sh}"
    [[ "$id" =~ ^mail-[A-Za-z0-9:_-]+$ ]]
}

# =============================================================================
# ROOT NEVER OPERATES ON THE QUEUE (v1.241, owner decision D13 option C)
# =============================================================================
# queue/, mailspool/, the counters and queue.log belong to the nftban service account, which
# can replace any entry between a check and a use. The worker already runs as that account
# (nftban-queue.service User=nftban); every entry point reachable as root (`nftban queue ...`,
# nftban_queue_add from root callers, the processor run by hand, mail spooling) now switches
# to it with runuser, the same drop module_authority.sh and cmd_connector.sh use. When the
# switch is unavailable the operation is refused; it never falls back to root.

# v1.242: a mail that waited longer than this is dropped, not sent.
readonly QUEUE_MAIL_MAX_AGE_SEC=86400

# Remove a whole spool entry (validated path; the spool belongs to the nftban account, never root).
_queue_remove_payload() {
    local d="${1%/meta.sh}"
    if [[ -z "${1:-}" ]] || _queue_is_root || ! _queue_payload_path_ok "$1" || [[ -L "$d" ]]; then return 0; fi
    rm -f -- "$d/body.html" "$d/body.txt" "$d/meta.sh" 2>/dev/null || true
    rmdir -- "$d" 2>/dev/null || true
}

# Up to v1.241 this worker could not send at all, so an updated host can hold old mails. They are
# dropped with one log line that gives the number: no flood after an update.
_queue_drop_old_mail() {
    local f d n=0 now; now=$(date +%s)
    for f in "$QUEUE_PENDING_DIR"/*.task; do
        [[ -f "$f" ]] && _queue_task_load "$f" && [[ "$TASK_TYPE" == mail_send ]] || continue
        (( now - 10#${TASK_CREATED_EPOCH:-0} > QUEUE_MAIL_MAX_AGE_SEC )) || continue
        rm -f -- "$f" || continue
        _queue_remove_payload "$TASK_PAYLOAD_FILE"
        n=$((n+1))
    done
    # Bodies that older versions left behind when they removed only meta.sh.
    for d in "${NFTBAN_MAIL_SPOOL_DIR:-${NFTBAN_DATA_DIR}/mailspool}"/mail-*; do
        [[ -d "$d" && ! -L "$d" && ! -e "$d/meta.sh" ]] || continue
        (( now - $(stat -c %Y -- "$d" 2>/dev/null || echo "$now") > 3600 )) || continue
        _queue_remove_payload "$d/meta.sh"
    done
    (( n == 0 )) || _queue_log "WARN" "Dropped $n spooled mail(s) older than $((QUEUE_MAIL_MAX_AGE_SEC / 3600)) h without sending"
    return 0
}

# A spool entry can be written by every process of the nftban account, so the worker sends only to
# an address that the root-owned configuration names.
_queue_mail_recipient_allowed() {
    local want="${1,,}" c="${NFTBAN_CONFIG_DIR:-/etc/nftban}" list a
    [[ -n "$want" ]] || return 1
    list="$(find "$c/nftban.conf" "$c/nftban.conf.local" "$c/conf.d" -type f \( -name '*.conf' -o -name '*.conf.local' \) \
        -exec sed -nE 's/^[[:space:]]*(export[[:space:]]+)?[A-Z0-9_]*(EMAIL|RECIPIENT)[A-Z0-9_]*=([^#]*).*/\3/p' {} + 2>/dev/null || true)"
    # rbl/watchlist.conf: IP|description|tags|notify_email
    [[ ! -r "$c/conf.d/rbl/watchlist.conf" ]] || list+=$'\n'"$(sed -nE '/^[[:space:]]*#/d; s/^[^|]*\|[^|]*\|[^|]*\|([^|]*).*/\1/p' "$c/conf.d/rbl/watchlist.conf")"
    while IFS= read -r a; do [[ "${a,,}" == "$want" ]] && return 0; done <<< "${list//[\"\',; $'\t']/$'\n'}"
    return 1
}

# Send one spooled mail (<entry directory> <body file> <recipient> <subject>). The body is opened
# once and checked on the open file; the sender gets the text, never a path.
_queue_send_spooled_mail() {
    local dir="$1" body_file="$2" to="$3" subject="$4" fd real owner size rc=0 body
    if ! declare -F nftban_mail_send >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" || { echo "mail library could not be loaded"; return 1; }
    fi
    nftban_mail_load_config
    _queue_mail_recipient_allowed "$to" || { echo "recipient is not in the NFTBan configuration"; return 1; }
    { exec {fd}< "$body_file"; } 2>/dev/null || { echo "mail body cannot be read"; return 1; }
    real="$(readlink "/proc/self/fd/$fd")" || real=""
    IFS=' ' read -r owner size < <(stat -Lc '%u %s' "/proc/self/fd/$fd" 2>/dev/null) || true
    if [[ "$real" != "$(realpath -m -- "${dir%/*}")/${dir##*/}/${body_file##*/}" || "${owner:-}" != "$EUID" ]]; then
        echo "mail body is not a file of its spool entry"; rc=1
    elif (( ${size:-0} > ${NFTBAN_MAIL_MAX_FILE_SIZE:-10240} * 1024 )); then
        echo "mail body is too large"; rc=1
    else
        body="$(cat <&"$fd")" || rc=1
    fi
    exec {fd}<&-
    [[ "$rc" -eq 0 ]] || return 1
    # shellcheck disable=SC2034  # read by nftban_mail_send
    local NFTBAN_MAIL_SUBJECT_OVERRIDE="$subject"
    nftban_mail_send "${body}"$'\n' "$to" 2>&1
}

_queue_is_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]]; }

# _queue_as_service_account [--cli] <function> [args...]
# Runs <function> of this library (--cli: of cmd_queue.sh) as nftban, from /, in the
# errexit context of an `f || ...` caller; stdin, stdout, stderr and the exit status pass
# through. 125 = the switch is unavailable.
_queue_as_service_account() {
    local code='cd / && source "${NFTBAN_LIB_DIR}/helpers/nftban_task_queue.sh" >/dev/null || exit 97; "$@" && exit 0 || exit $?'
    if [[ "${1:-}" == "--cli" ]]; then
        code='cd / && source "${NFTBAN_LIB_DIR}/cli/cmd_queue.sh" >/dev/null || exit 97; "$@" && exit 0 || exit $?'
        shift
    fi
    # The switch is probed first, so a refused switch (no account, no runuser, or a confined
    # unit without the setuid/setgid capability) is reported as such, distinct from the
    # function's own status.
    if ! id -u nftban >/dev/null 2>&1 || ! command -v runuser >/dev/null 2>&1 \
        || ! runuser -u nftban -- true >/dev/null 2>&1; then
        echo "ERROR: queue operations run only as the nftban account, and switching to it is not possible here; nothing was done" >&2
        return 125
    fi
    runuser -u nftban -- env NFTBAN_LIB_DIR="$NFTBAN_LIB_DIR" bash -c "$code" nftban-queue "$@"
}

# =============================================================================
# INITIALIZATION
# =============================================================================

_queue_init() {
    # Create all queue directories with correct ownership
    if _queue_is_root; then
        # Never chown/chmod/create in a directory another account controls (see above).
        echo "ERROR: refusing to operate on the queue as root" >&2
        return 1
    fi
    local dir
    for dir in "$QUEUE_PENDING_DIR" "$QUEUE_WORK_DIR" "$QUEUE_DLQ_DIR" "$QUEUE_COUNTERS_DIR" "$(dirname "$QUEUE_METRICS_FILE")"; do
        mkdir -p "$dir" 2>/dev/null || true
        chown nftban:nftban "$dir" 2>/dev/null || true
        chmod 750 "$dir" 2>/dev/null || true
    done

    mkdir -p "$(dirname "$QUEUE_LOCK_FILE")" 2>/dev/null || true
    touch "$QUEUE_LOG" 2>/dev/null || true
    chown nftban:nftban "$QUEUE_LOG" 2>/dev/null || true
    chmod 640 "$QUEUE_LOG" 2>/dev/null || true

    # Initialize counter files if missing
    local counter
    for counter in processed_total failed_total retries_total dlq_total; do
        [[ ! -f "${QUEUE_COUNTERS_DIR}/${counter}" ]] && echo "0" > "${QUEUE_COUNTERS_DIR}/${counter}"
    done
    return 0   # the loop's last test is not the function's status (set -e callers)
}

# =============================================================================
# LOGGING
# =============================================================================

_queue_log() {
    local level="$1"
    shift
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local msg="$*"
    msg="${msg//[[:cntrl:]]/?}"   # one record per line, no terminal control bytes
    set -- "$msg"
    echo "[$timestamp] [$level] $*" >> "$QUEUE_LOG"

    # Also log to syslog for ALERT/ERROR levels
    if [[ "$level" == "ALERT" || "$level" == "ERROR" ]]; then
        logger -t nftban-queue -p "user.${level,,}" "$*"
    fi
}

# =============================================================================
# METRICS (Atomic counter increment)
# =============================================================================

_queue_counter_inc() {
    local counter_name="$1"
    local increment="${2:-1}"
    local counter_file="${QUEUE_COUNTERS_DIR}/${counter_name}"

    (
        flock -x 200
        local current
        current=$(cat "$counter_file" 2>/dev/null || echo "0")
        echo "$((current + increment))" > "$counter_file"
    ) 200>"${counter_file}.lock"
}

_queue_counter_get() {
    local counter_name="$1"
    cat "${QUEUE_COUNTERS_DIR}/${counter_name}" 2>/dev/null || echo "0"
}

_queue_write_metrics() {
    # Write Prometheus metrics to textfile
    local pending working dlq
    pending=$(find "$QUEUE_PENDING_DIR" -name "*.task" -type f 2>/dev/null | wc -l)
    working=$(find "$QUEUE_WORK_DIR" -name "*.task" -type f 2>/dev/null | wc -l)
    dlq=$(find "$QUEUE_DLQ_DIR" -name "*.task" -type f 2>/dev/null | wc -l)

    local processed_total failed_total retries_total dlq_total
    processed_total=$(_queue_counter_get "processed_total")
    failed_total=$(_queue_counter_get "failed_total")
    retries_total=$(_queue_counter_get "retries_total")
    dlq_total=$(_queue_counter_get "dlq_total")

    # Calculate oldest pending task age (seconds)
    local oldest_pending_age=0
    if (( pending > 0 )); then
        local oldest_file now oldest_mtime
        oldest_file=$(find "$QUEUE_PENDING_DIR" -name "*.task" -type f -printf '%T@ %p\n' 2>/dev/null | sort -n | head -1 | cut -d' ' -f2)
        if [[ -n "$oldest_file" ]] && [[ -f "$oldest_file" ]]; then
            now=$(date +%s)
            oldest_mtime=$(stat -c %Y "$oldest_file" 2>/dev/null || echo "$now")
            oldest_pending_age=$((now - oldest_mtime))
        fi
    fi

    cat > "${QUEUE_METRICS_FILE}.tmp" <<EOF
# HELP nftban_queue_tasks_pending Number of tasks waiting to be processed
# TYPE nftban_queue_tasks_pending gauge
nftban_queue_tasks_pending $pending

# HELP nftban_queue_tasks_working Number of tasks currently being processed
# TYPE nftban_queue_tasks_working gauge
nftban_queue_tasks_working $working

# HELP nftban_queue_tasks_dlq Number of tasks in dead-letter queue
# TYPE nftban_queue_tasks_dlq gauge
nftban_queue_tasks_dlq $dlq

# HELP nftban_queue_oldest_pending_age_seconds Age of oldest pending task in seconds
# TYPE nftban_queue_oldest_pending_age_seconds gauge
nftban_queue_oldest_pending_age_seconds $oldest_pending_age

# HELP nftban_queue_tasks_processed_total Total tasks successfully processed
# TYPE nftban_queue_tasks_processed_total counter
nftban_queue_tasks_processed_total $processed_total

# HELP nftban_queue_tasks_failed_total Total task processing failures
# TYPE nftban_queue_tasks_failed_total counter
nftban_queue_tasks_failed_total $failed_total

# HELP nftban_queue_task_retries_total Total task retry attempts
# TYPE nftban_queue_task_retries_total counter
nftban_queue_task_retries_total $retries_total

# HELP nftban_queue_dlq_total Total tasks moved to dead-letter queue
# TYPE nftban_queue_dlq_total counter
nftban_queue_dlq_total $dlq_total

# HELP nftban_queue_last_run_timestamp Unix timestamp of last queue processor run
# TYPE nftban_queue_last_run_timestamp gauge
nftban_queue_last_run_timestamp $(date +%s)
EOF

    mv "${QUEUE_METRICS_FILE}.tmp" "$QUEUE_METRICS_FILE" 2>/dev/null || true
    chmod 640 "$QUEUE_METRICS_FILE" 2>/dev/null || true
}

# =============================================================================
# BACKOFF CALCULATION
# =============================================================================

_queue_calculate_backoff() {
    local retries="$1"
    local backoff

    # Exponential backoff: min(max, base * 2^retries)
    backoff=$((QUEUE_BACKOFF_BASE * (1 << retries)))

    if [[ $backoff -gt $QUEUE_BACKOFF_MAX ]]; then
        backoff=$QUEUE_BACKOFF_MAX
    fi

    echo "$backoff"
}

# =============================================================================
# TASK ID GENERATION
# =============================================================================

_queue_generate_task_id() {
    local task_type="$1"
    local timestamp rand
    timestamp=$(date +%Y%m%dT%H%M%SZ)
    rand=$(head -c 4 /dev/urandom | xxd -p 2>/dev/null || echo "$$")
    echo "${timestamp}-${task_type}-${rand}"
}

# =============================================================================
# TASK FILE WRITE (crash-safe)
# =============================================================================

# _queue_write_task <dest>: stdin becomes <dest> through a new file in the same directory
# and one rename, so a reader or a crash sees the old task file or the new one, never a
# truncated one. The temporary name (.task.XXXXXX) never matches the *.task scans.
_queue_write_task() {
    local dest="$1" tmp
    tmp=$(mktemp "${dest%/*}/.task.XXXXXX") || return 1
    if cat > "$tmp" && chmod 0640 "$tmp" && mv -f -- "$tmp" "$dest"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# =============================================================================
# ADD TASK TO QUEUE
# =============================================================================

nftban_queue_add() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_add "$@" && return 0 || return $?; fi
    local task_type="$1"
    local description="${2:-$task_type}"
    local payload_file="${3:-}"

    _queue_init

    # CWE-400 mitigation: Check pending queue capacity
    local pending_count
    pending_count=$(find "$QUEUE_PENDING_DIR" -name "*.task" -type f 2>/dev/null | wc -l)
    if [[ $pending_count -ge $QUEUE_MAX_PENDING ]]; then
        _queue_log "ERROR" "Queue at capacity ($QUEUE_MAX_PENDING tasks). Rejecting task: $task_type"
        echo "ERROR: Queue full" >&2
        return 1
    fi

    local task_id task_file now
    task_id=$(_queue_generate_task_id "$task_type")
    task_file="${QUEUE_PENDING_DIR}/${task_id}.task"
    now=$(date +%s)

    # C1 fix: Sanitize inputs before writing to task file (shell injection prevention)
    # Strip all characters except alphanumeric, space, dash, underscore, dot, colon, slash
    local safe_description safe_payload
    safe_description="${description//[^a-zA-Z0-9 _.\-:\/]/_}"
    safe_payload="${payload_file//[^a-zA-Z0-9 _.\-:\/]/_}"

    _queue_write_task "$task_file" <<EOF || return 1
TASK_ID="$task_id"
TASK_TYPE="$task_type"
TASK_DESCRIPTION="$safe_description"
TASK_CREATED_EPOCH="$now"
TASK_RETRIES="0"
TASK_NEXT_ATTEMPT_EPOCH="0"
TASK_LAST_ERROR=""
TASK_PAYLOAD_FILE="$safe_payload"
EOF

    _queue_log "INFO" "Task queued: $task_id ($task_type: $description)"
    echo "$task_id"
}

# nftban_queue_spool_mail <html|txt> <recipient> <subject>   (body on stdin)
# Writes one mailspool entry and queues its mail_send task, as the nftban account.
# The writer of the payload format _queue_payload_path_ok and mail_send read.
nftban_queue_spool_mail() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_spool_mail "$@" && return 0 || return $?; fi
    local kind="${1:-}" recipient="${2:-}" subject="${3:-}"
    [[ "$kind" == "html" || "$kind" == "txt" ]] || { echo "ERROR: spool kind must be html or txt" >&2; return 2; }
    local spool="${NFTBAN_MAIL_SPOOL_DIR:-${NFTBAN_DATA_DIR}/mailspool}"
    local rand mail_dir
    rand=$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')
    mail_dir="${spool}/mail-$(date -u +%Y%m%dT%H%M%SZ)-${rand:-$$}"
    mkdir -p "$spool" || return 1
    mkdir -m 0750 "$mail_dir" || return 1   # a new entry; never reuse an existing path
    cat > "${mail_dir}/body.${kind}" || return 1
    # One KEY="value" per line: a value never carries a quote, backslash or control byte.
    local _to="${recipient//[[:cntrl:]]/_}" _subject="${subject//[[:cntrl:]]/_}"
    _to="${_to//[\"\\\\]/_}"; _subject="${_subject//[\"\\\\]/_}"
    cat > "${mail_dir}/meta.sh" <<EOF || return 1
MAIL_TO="$_to"
MAIL_SUBJECT="$_subject"
MAIL_BODY_FILE="${mail_dir}/body.${kind}"
MAIL_CREATED_EPOCH="$(date +%s)"
EOF
    nftban_queue_add "mail_send" "Spooled mail to ${recipient%%@*}@..." "${mail_dir}/meta.sh"
}

# Lists the mail spool (entries written by nftban_queue_spool_mail), as the nftban account.
nftban_queue_spool_status() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_spool_status && return 0 || return $?; fi
    local spool_dir="${NFTBAN_MAIL_SPOOL_DIR:-${NFTBAN_DATA_DIR}/mailspool}"

    if [[ ! -d "$spool_dir" ]]; then
        echo "Mail spool directory not found: $spool_dir"
        return 0
    fi

    local count
    count=$(find "$spool_dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)

    echo "Mail Spool Status"
    echo "================="
    echo "Directory: $spool_dir"
    echo "Spooled mails: $count"
    echo ""

    if [[ $count -gt 0 ]]; then
        echo "Pending mails:"
        for mail_dir in "$spool_dir"/mail-*; do
            [[ ! -d "$mail_dir" ]] && continue

            if [[ -f "${mail_dir}/meta.sh" ]]; then
                # mailspool/ belongs to the service account: meta.sh is parsed as data,
                # never sourced (v1.241 NO_SOURCE_NONROOT_PATH; replaces the H10 grep).
                # shellcheck disable=SC2034  # every key is set by nftban_config_kv_read; not all are used
                local MAIL_TO MAIL_SUBJECT MAIL_BODY_FILE MAIL_CREATED_EPOCH
                if ! nftban_config_kv_read "${mail_dir}/meta.sh" MAIL_TO MAIL_SUBJECT MAIL_BODY_FILE MAIL_CREATED_EPOCH 2>/dev/null \
                    || [[ ! "${MAIL_CREATED_EPOCH:-0}" =~ ^[0-9]{0,12}$ ]]; then
                    echo "  WARNING: Skipping invalid meta.sh in $(basename "$mail_dir") (not parsed)" >&2
                    continue
                fi
                MAIL_TO="${MAIL_TO//[[:cntrl:]]/?}"
                local created_date
                created_date=$(date -d "@${MAIL_CREATED_EPOCH:-0}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown")
                printf "  %s | To: %s | Created: %s\n" "$(basename "$mail_dir")" "${MAIL_TO%%@*}@..." "$created_date"
            fi
        done
    fi
}

# =============================================================================
# QUEUE STATUS FUNCTIONS
# =============================================================================

nftban_queue_has_pending() {
    _queue_init
    [[ -n "$(find "$QUEUE_PENDING_DIR" -name "*.task" -type f 2>/dev/null | head -1)" ]]
}

nftban_queue_count() {
    _queue_init
    find "$QUEUE_PENDING_DIR" -name "*.task" -type f 2>/dev/null | wc -l
}

nftban_queue_count_dlq() {
    _queue_init
    find "$QUEUE_DLQ_DIR" -name "*.task" -type f 2>/dev/null | wc -l
}

# =============================================================================
# LOCK MANAGEMENT (with auto-recovery)
# =============================================================================

_queue_acquire_lock() {
    local now lock_pid lock_age
    now=$(date +%s)

    if [[ -f "$QUEUE_LOCK_FILE" ]]; then
        lock_pid=$(cat "$QUEUE_LOCK_FILE" 2>/dev/null | head -1)

        if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
            # Process exists, check if stuck
            lock_age=$(( now - $(stat -c %Y "$QUEUE_LOCK_FILE" 2>/dev/null || echo "$now") ))

            if [[ $lock_age -gt $QUEUE_LOCK_STUCK_THRESHOLD ]]; then
                # Stuck lock - auto-recovery
                _queue_log "ALERT" "Queue processor stuck for ${lock_age}s (PID: $lock_pid) - initiating auto-recovery"

                # Try graceful termination first
                kill -TERM "$lock_pid" 2>/dev/null || true
                sleep 5

                # Force kill if still running
                if kill -0 "$lock_pid" 2>/dev/null; then
                    _queue_log "WARN" "Graceful termination failed, force killing PID $lock_pid"
                    kill -KILL "$lock_pid" 2>/dev/null || true
                    sleep 1
                fi

                # Clean up any orphaned work tasks (the stuck processor was just killed)
                _queue_recover_orphaned_work 0

                rm -f "$QUEUE_LOCK_FILE"
                _queue_counter_inc "lock_recoveries_total"
                _queue_log "INFO" "Lock auto-recovery completed"
            else
                _queue_log "DEBUG" "Queue processor running (PID: $lock_pid, age: ${lock_age}s)"
                return 1  # Lock held, not stuck
            fi
        else
            # Stale lock (process doesn't exist)
            _queue_log "DEBUG" "Removing stale lock (PID $lock_pid not found)"
            rm -f "$QUEUE_LOCK_FILE"
        fi
    fi

    # Acquire lock with PID and timestamp
    echo "$$" > "$QUEUE_LOCK_FILE"
    echo "$now" >> "$QUEUE_LOCK_FILE"
    _queue_recover_orphaned_work "$QUEUE_LOCK_STUCK_THRESHOLD"
    return 0
}

# _queue_recover_orphaned_work <min-age-seconds> : called with the lock held. v1.241 F6 (data
# loss): before, only the stuck-lock path moved work/ tasks back; after a processor crash or a
# reboot (the lock in /run does not survive it) the claimed task stayed in work/ and never ran
# again. A task claimed (renamed into work/, which sets its ctime) at least <min-age-seconds> ago
# belongs to a processor that is gone: a live one would have been killed as stuck at that age.
# The orphan counts as one failed attempt through the existing failure path
# (_queue_handle_failure): back to pending with backoff, or to the DLQ at QUEUE_MAX_RETRIES,
# so a task that kills its processor cannot loop forever. A pending task of the same name is
# never overwritten.
_queue_recover_orphaned_work() {
    local min_age="${1:-0}" orphan_task now claimed
    now=$(date +%s)
    for orphan_task in "$QUEUE_WORK_DIR"/*.task; do
        [[ -f "$orphan_task" && ! -L "$orphan_task" ]] || continue
        claimed=$(stat -c %Z -- "$orphan_task" 2>/dev/null) || continue
        (( now - claimed >= min_age )) || continue
        if [[ -e "$QUEUE_PENDING_DIR/${orphan_task##*/}" ]]; then
            _queue_log "WARN" "Orphaned work task $(basename "$orphan_task") also exists in pending; left in work"
            continue
        fi
        _queue_log "WARN" "Recovering orphaned work task (counts as a failed attempt): $(basename "$orphan_task")"
        _queue_handle_failure "$orphan_task" "orphaned in work: processor gone" >/dev/null 2>&1 || true
    done
    return 0
}

_queue_release_lock() {
    rm -f "$QUEUE_LOCK_FILE"
}

# =============================================================================
# GET NEXT ELIGIBLE TASK
# =============================================================================

_queue_get_next_eligible_task() {
    local now task_file
    now=$(date +%s)

    # Find oldest task that is eligible (NEXT_ATTEMPT_EPOCH <= now)
    for task_file in $(find "$QUEUE_PENDING_DIR" -name "*.task" -type f 2>/dev/null | sort); do
        [[ ! -f "$task_file" ]] && continue

        # Read NEXT_ATTEMPT_EPOCH from task
        local next_attempt
        next_attempt=$(grep "^TASK_NEXT_ATTEMPT_EPOCH=" "$task_file" 2>/dev/null | cut -d'"' -f2)
        next_attempt="${next_attempt:-0}"
        # Data, not arithmetic: a non-number is eligible now and is refused at load.
        [[ "$next_attempt" =~ ^[0-9]{1,12}$ ]] || next_attempt=0

        if [[ $next_attempt -le $now ]]; then
            echo "$task_file"
            return 0
        fi
    done

    return 1
}

# =============================================================================
# TASK EXECUTION HANDLERS
# =============================================================================

_queue_execute_task() {
    local task_type="$1"
    local task_description="$2"
    local task_payload_file="$3"
    local error_output

    case "$task_type" in
        feeds_sync|geoban_apply)
            # v1.239 BUG-FEEDS-QUEUE-SYNC-TABLE-VAR-UNSET-ALWAYS-DLQ: these handlers called
            # nftban_feeds_sync_to_nftables / nftban_geoban_apply_to_nftables, which run `nft`
            # themselves. This worker runs as the nftban service account (nftban-queue.service:
            # User=nftban, no capabilities, RestrictAddressFamilies without AF_NETLINK), so the
            # first `nft list set` failed ("Unable to initialize Netlink socket") and EVERY such
            # task ended in the DLQ as "IPv4 blacklist set missing!" (lab4 queue.log, 2026-11-25).
            # The daemon's full sync rebuilds blacklist_ipv4/_ipv6 from the durable feed, geoban
            # and blacklist.d sources in one transaction, and `sync` is the IPC method the
            # service account is allowed to send for exactly these tasks
            # (cmd/nftband/daemon_ipc_authz.go). force=1: a coalesced request did no work.
            # A PARTIAL sync did not commit everything, so it is not a success.
            _queue_log "INFO" "Executing: $task_description (daemon full sync)"
            local sync_rc=0
            error_output=$(nft_ipc_sync 1 2>&1) || sync_rc=$?
            if [[ $sync_rc -eq 0 && "$error_output" != *"full sync PARTIAL"* ]]; then
                return 0
            fi
            error_output="daemon full sync not completed (rc=${sync_rc}): ${error_output}"
            ;;
        mail_send)
            _queue_log "INFO" "Executing: mail send"
            if [[ -n "$task_payload_file" ]] && [[ -f "$task_payload_file" ]]; then
                # Load mail payload (MAIL_BODY_FILE, MAIL_TO, MAIL_SUBJECT) as data.
                # shellcheck disable=SC2034  # every key is set by nftban_config_kv_read; not all are used
                local MAIL_TO MAIL_SUBJECT MAIL_BODY_FILE MAIL_CREATED_EPOCH
                local _mail_dir="${task_payload_file%/meta.sh}"
                if ! _queue_payload_path_ok "$task_payload_file" \
                    || ! nftban_config_kv_read "$task_payload_file" MAIL_TO MAIL_SUBJECT MAIL_BODY_FILE MAIL_CREATED_EPOCH 2>/dev/null; then
                    error_output="Mail payload is not a valid payload file"
                elif [[ "$MAIL_BODY_FILE" != "$_mail_dir/body.html" && "$MAIL_BODY_FILE" != "$_mail_dir/body.txt" ]]; then
                    error_output="Mail payload body is outside its spool entry"
                elif [[ -z "${MAIL_BODY_FILE:-}" ]]; then
                    error_output="Mail payload missing MAIL_BODY_FILE"
                elif [[ ! -f "$MAIL_BODY_FILE" ]]; then
                    error_output="Mail body file not found: $MAIL_BODY_FILE"
                else
                    error_output=$(_queue_send_spooled_mail "$_mail_dir" "$MAIL_BODY_FILE" "$MAIL_TO" "$MAIL_SUBJECT") && return 0
                fi
            else
                error_output="Mail payload file not found: $task_payload_file"
            fi
            ;;
        *)
            error_output="Unknown task type: $task_type"
            ;;
    esac

    # If we get here, task failed
    # Sanitize error output (truncate, strip secrets)
    error_output="${error_output:0:200}"
    error_output="${error_output//[^a-zA-Z0-9 ._:\/\-]/_}"  # Strip special chars
    echo "$error_output"
    return 1
}

# =============================================================================
# HANDLE TASK FAILURE (Retry or DLQ)
# =============================================================================

_queue_handle_failure() {
    local task_file="$1"
    local error_msg="$2"
    local task_id task_type retries next_attempt backoff now

    # Read current values (data, never sourced)
    if ! _queue_task_load "$task_file"; then
        _queue_log "ERROR" "Refused invalid task file, moved to DLQ unparsed: $(basename "$task_file")"
        _queue_counter_inc "failed_total"
        mv "$task_file" "$QUEUE_DLQ_DIR/" 2>/dev/null || true
        _queue_counter_inc "dlq_total"
        return 1
    fi

    retries=$(( ${TASK_RETRIES:-0} + 1 ))
    now=$(date +%s)

    _queue_counter_inc "failed_total"

    if [[ $retries -ge $QUEUE_MAX_RETRIES ]]; then
        # Move to DLQ
        _queue_log "ERROR" "Task $TASK_ID exhausted retries ($retries/$QUEUE_MAX_RETRIES), moving to DLQ"

        # Update task with final state
        _queue_write_task "$task_file" <<EOF
TASK_ID="$TASK_ID"
TASK_TYPE="$TASK_TYPE"
TASK_DESCRIPTION="$TASK_DESCRIPTION"
TASK_CREATED_EPOCH="$TASK_CREATED_EPOCH"
TASK_RETRIES="$retries"
TASK_NEXT_ATTEMPT_EPOCH="0"
TASK_LAST_ERROR="$error_msg"
TASK_PAYLOAD_FILE="$TASK_PAYLOAD_FILE"
TASK_DLQ_EPOCH="$now"
TASK_DLQ_REASON="max_retries_exceeded"
EOF

        mv "$task_file" "$QUEUE_DLQ_DIR/" 2>/dev/null || true
        _queue_counter_inc "dlq_total"

        # Emit alert
        logger -t nftban-queue -p user.alert "Task moved to DLQ: $TASK_ID ($TASK_TYPE) after $retries retries"

        return 1
    else
        # Calculate backoff and reschedule
        backoff=$(_queue_calculate_backoff "$retries")
        next_attempt=$((now + backoff))

        _queue_log "WARN" "Task $TASK_ID failed (attempt $retries/$QUEUE_MAX_RETRIES), retry in ${backoff}s"
        _queue_counter_inc "retries_total"

        # Update task with retry info
        _queue_write_task "$task_file" <<EOF
TASK_ID="$TASK_ID"
TASK_TYPE="$TASK_TYPE"
TASK_DESCRIPTION="$TASK_DESCRIPTION"
TASK_CREATED_EPOCH="$TASK_CREATED_EPOCH"
TASK_RETRIES="$retries"
TASK_NEXT_ATTEMPT_EPOCH="$next_attempt"
TASK_LAST_ERROR="$error_msg"
TASK_PAYLOAD_FILE="$TASK_PAYLOAD_FILE"
EOF

        # Move back to pending
        mv "$task_file" "$QUEUE_PENDING_DIR/" 2>/dev/null || true

        return 0
    fi
}

# =============================================================================
# MAIN: PROCESS NEXT TASK
# =============================================================================

# Returns: 0=task processed, 1=no eligible tasks, 2=lock held, 3=processing error
nftban_queue_process_next() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_process_next && return 0 || return $?; fi
    local start_time task_file work_file task_basename
    start_time=$(date +%s)

    _queue_init

    # Try to acquire lock
    if ! _queue_acquire_lock; then
        return 2
    fi

    # CWE-400 mitigation: Auto-purge old DLQ entries to prevent unbounded growth
    _queue_auto_purge_dlq
    _queue_drop_old_mail

    # Find next eligible task
    task_file=$(_queue_get_next_eligible_task)

    if [[ -z "$task_file" ]] || [[ ! -f "$task_file" ]]; then
        _queue_release_lock
        _queue_write_metrics
        return 1
    fi

    task_basename=$(basename "$task_file")
    work_file="${QUEUE_WORK_DIR}/${task_basename}"

    # Atomic claim: rename to work directory
    if ! mv "$task_file" "$work_file" 2>/dev/null; then
        _queue_log "WARN" "Failed to claim task (race condition?): $task_basename"
        _queue_release_lock
        return 1
    fi

    # Load task (data, never sourced)
    if ! _queue_task_load "$work_file"; then
        _queue_log "ERROR" "Refused invalid task file, moved to DLQ unparsed: $task_basename"
        _queue_counter_inc "failed_total"
        mv "$work_file" "$QUEUE_DLQ_DIR/" 2>/dev/null || true
        _queue_counter_inc "dlq_total"
        _queue_release_lock
        _queue_write_metrics
        return 3
    fi

    _queue_log "INFO" "Processing task: $TASK_ID ($TASK_TYPE: $TASK_DESCRIPTION)"

    # Execute task
    local error_output
    error_output=$(_queue_execute_task "$TASK_TYPE" "$TASK_DESCRIPTION" "$TASK_PAYLOAD_FILE")
    local result=$?

    if [[ $result -eq 0 ]]; then
        # Success
        _queue_log "SUCCESS" "Task completed: $TASK_ID (${TASK_TYPE})"
        _queue_counter_inc "processed_total"

        # Clean up payload file if exists
        _queue_remove_payload "$TASK_PAYLOAD_FILE"

        # Delete task
        rm -f "$work_file"
    else
        # Failure - handle retry or DLQ
        _queue_log "ERROR" "Task failed: $TASK_ID ($TASK_TYPE): $error_output"
        _queue_handle_failure "$work_file" "$error_output"
    fi

    # Calculate duration and write metrics
    local duration=$(($(date +%s) - start_time))
    _queue_log "DEBUG" "Queue processor completed in ${duration}s"

    _queue_release_lock
    _queue_write_metrics

    return $result
}

# =============================================================================
# BATCH PROCESSING (M31 fix: drain multiple tasks per cycle)
# =============================================================================

# Process up to N eligible tasks per cycle instead of just one
# Args: $1 = max tasks to process (default: 10)
nftban_queue_process_batch() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_process_batch "$@" && return 0 || return $?; fi
    local max_tasks="${1:-10}"
    local processed=0
    local failed=0

    while (( processed + failed < max_tasks )); do
        nftban_queue_process_next
        local rc=$?
        # v1.19.20 FIX: Added || true to prevent set -e failures
        case $rc in
            0) ((processed++)) || true ;;    # task processed
            1) break ;;              # no more eligible tasks
            2) break ;;              # lock held by another process
            3) ((failed++)) || true ;;       # processing error, try next
            *) break ;;
        esac
    done

    if (( processed > 0 )); then
        _queue_log "INFO" "Batch complete: processed=$processed failed=$failed"
    fi

    return 0
}

# =============================================================================
# DLQ MANAGEMENT
# =============================================================================

nftban_queue_dlq_list() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_dlq_list "$@" && return 0 || return $?; fi
    # List all DLQ tasks
    _queue_init

    local task_file
    for task_file in "$QUEUE_DLQ_DIR"/*.task; do
        [[ ! -f "$task_file" ]] && continue

        if ! _queue_task_load "$task_file"; then
            printf "%s | INVALID task file (refused, not parsed)\n" "$(basename "$task_file" .task)"
            continue
        fi

        local created_date dlq_date
        created_date=$(date -d "@$TASK_CREATED_EPOCH" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown")
        dlq_date=$(date -d "@${TASK_DLQ_EPOCH:-0}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown")

        printf "%s | %s | %s | Created: %s | DLQ: %s | Error: %s\n" \
            "$TASK_ID" "$TASK_TYPE" "$TASK_DESCRIPTION" \
            "$created_date" "$dlq_date" "${TASK_LAST_ERROR:0:50}"
    done
}

nftban_queue_dlq_retry() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_dlq_retry "$@" && return 0 || return $?; fi
    # Retry a specific DLQ task
    local task_id="$1"

    if [[ -z "$task_id" ]]; then
        echo "Usage: nftban_queue_dlq_retry <task_id>" >&2
        return 1
    fi

    # v1.241 FS-NOFOLLOW-001: a task id is <date>-<type>-<hex> ([A-Za-z0-9_-]). Anything
    # else is refused: the id names a file that is sourced and then rewritten, so "/" or
    # ".." would have sourced and overwritten a file outside the DLQ. The substitution in
    # the path is the identity after this check; it lets the gate prove the directory.
    if [[ "$task_id" != "${task_id//[^A-Za-z0-9_-]/}" ]]; then
        echo "Invalid task id (allowed: letters, digits, '_' and '-'): $task_id" >&2
        return 1
    fi
    local dlq_file="${QUEUE_DLQ_DIR}/${task_id//[^A-Za-z0-9_-]/_}.task"

    if [[ ! -f "$dlq_file" ]]; then
        echo "Task not found in DLQ: $task_id" >&2
        return 1
    fi

    # Reset retry counter and move to pending (data, never sourced)
    if ! _queue_task_load "$dlq_file"; then
        echo "Refusing to retry $task_id: not a valid task file (left in the DLQ)" >&2
        return 1
    fi

    # The operator asks for this one mail now: it is not an old one that is dropped by age.
    [[ "$TASK_TYPE" != mail_send ]] || TASK_CREATED_EPOCH="$(date +%s)"
    _queue_write_task "$dlq_file" <<EOF
TASK_ID="$TASK_ID"
TASK_TYPE="$TASK_TYPE"
TASK_DESCRIPTION="$TASK_DESCRIPTION"
TASK_CREATED_EPOCH="$TASK_CREATED_EPOCH"
TASK_RETRIES="0"
TASK_NEXT_ATTEMPT_EPOCH="0"
TASK_LAST_ERROR=""
TASK_PAYLOAD_FILE="$TASK_PAYLOAD_FILE"
EOF

    mv "$dlq_file" "$QUEUE_PENDING_DIR/"
    _queue_log "INFO" "DLQ task retried: $task_id"
    echo "Task $task_id moved from DLQ to pending queue"
}

# A retention in days: digits only, at most 9 of them (a longer number overflows the epoch arithmetic).
_queue_valid_days() { [[ "${1:-}" =~ ^[0-9]{1,9}$ ]]; }

nftban_queue_dlq_purge() {
    if _queue_is_root; then _queue_as_service_account nftban_queue_dlq_purge "$@" && return 0 || return $?; fi
    # Purge all DLQ tasks older than N days. 0 = every task older than this second.
    local days="${1:-7}"
    local cutoff now count
    # v1.241: checked before any deletion. A negative or overflowing number moves the cutoff into the
    # future and removed every task; an extra word (--dry-run) was ignored.
    if (( $# > 1 )) || ! _queue_valid_days "$days"; then
        (( $# > 1 )) && days="$2"
        echo "ERROR: unexpected argument for 'queue dlq purge': '$days'" >&2
        echo "No tasks were deleted. Usage: nftban queue dlq purge [days]   (a whole number, default 7)" >&2
        return 1
    fi
    now=$(date +%s)
    cutoff=$((now - (10#$days * 86400)))
    count=0
    echo "Purging DLQ tasks older than $days days..."

    local task_file
    for task_file in "$QUEUE_DLQ_DIR"/*.task; do
        [[ ! -f "$task_file" ]] && continue

        # Retention age: the task's DLQ epoch, or the file time for a refused file
        # (so it still ages out; CWE-400). A refused file leaves TASK_* empty.
        local dlq_epoch
        if _queue_task_load "$task_file"; then
            dlq_epoch="${TASK_DLQ_EPOCH:-0}"
        else
            dlq_epoch=$(stat -c %Y -- "$task_file" 2>/dev/null || echo 0)
        fi
        if [[ $dlq_epoch -lt $cutoff ]]; then
            rm -f "$task_file"
            # TASK_PAYLOAD_FILE is set only for a valid task file (validated path).
            _queue_remove_payload "$TASK_PAYLOAD_FILE"
            # v1.19.20 FIX
            ((count++)) || true
        fi
    done

    _queue_log "INFO" "Purged $count DLQ tasks older than $days days"
    echo "Purged $count tasks from DLQ"
}

# =============================================================================
# AUTO-PURGE DLQ (CWE-400 mitigation)
# =============================================================================

_queue_auto_purge_dlq() {
    # Silently purge old DLQ entries based on configured retention
    # Called automatically during queue processing to prevent unbounded growth
    local days="$QUEUE_DLQ_AUTO_RETENTION_DAYS"
    local cutoff now count
    # v1.241: a negative value in the configuration removed every task; now it removes none.
    if ! _queue_valid_days "$days"; then
        _queue_log "WARN" "NFTBAN_QUEUE_DLQ_AUTO_RETENTION_DAYS='$days' is not a whole number of days; the DLQ was not purged"
        return 0
    fi
    now=$(date +%s)
    cutoff=$((now - (10#$days * 86400)))
    count=0

    local task_file
    for task_file in "$QUEUE_DLQ_DIR"/*.task; do
        [[ ! -f "$task_file" ]] && continue

        # Retention age: the task's DLQ epoch, or the file time for a refused file
        # (so it still ages out; CWE-400). A refused file leaves TASK_* empty.
        local dlq_epoch
        if _queue_task_load "$task_file"; then
            dlq_epoch="${TASK_DLQ_EPOCH:-0}"
        else
            dlq_epoch=$(stat -c %Y -- "$task_file" 2>/dev/null || echo 0)
        fi
        if [[ $dlq_epoch -lt $cutoff ]]; then
            rm -f "$task_file"
            # TASK_PAYLOAD_FILE is set only for a valid task file (validated path).
            _queue_remove_payload "$TASK_PAYLOAD_FILE"
            # v1.19.20 FIX
            ((count++)) || true
        fi
    done

    if [[ $count -gt 0 ]]; then
        _queue_log "INFO" "Auto-purged $count DLQ tasks older than $days days"
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_queue_add
export -f nftban_queue_spool_mail
export -f nftban_queue_spool_status
export -f nftban_queue_has_pending
export -f nftban_queue_count
export -f nftban_queue_count_dlq
export -f nftban_queue_process_next
export -f nftban_queue_process_batch
export -f nftban_queue_dlq_list
export -f nftban_queue_dlq_retry
export -f nftban_queue_dlq_purge
