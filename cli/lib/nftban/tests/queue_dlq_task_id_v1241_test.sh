#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 queue DLQ task id: show and retry refuse a task id that is not one name
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="queue_dlq_task_id_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 task-id path traversal. `nftban queue dlq show <id>` (cli/cmd_queue.sh _queue_dlq_show) and `nftban queue dlq retry <id>` (helpers/nftban_task_queue.sh nftban_queue_dlq_retry) build <dlq>/<id>.task from the operator argument and SOURCE that file; retry also rewrites and moves it. A task id is <date>-<type>-<hex> ([A-Za-z0-9_-]); anything else is refused before a path is built. The REAL functions are extracted from the repo and run against a fixture DLQ in a temp dir; a victim file next to the DLQ records whether it was sourced. S1 show ../out/victim: rc 1, victim not sourced. S2 show a/b: rc 1. S3 show <valid id>: rc 0, details printed. S4 show <valid id>.task: rc 0. R1 retry ../out/victim: rc 1, victim not sourced, unchanged, not moved. R2 retry <valid id>: rc 0, moved to pending. Set QDT_SUBJECT_ROOT to an older tree: S1, S2 and R1 must FAIL there. In-memory unit test, no traffic or firewall change."
# meta:input="cli/lib/nftban/cli/cmd_queue.sh,cli/lib/nftban/helpers/nftban_task_queue.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,mktemp"
# meta:inventory.env_vars="QDT_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="queue_dlq_task_id_v1241_test"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBJ="${QDT_SUBJECT_ROOT:-$LIBDIR}"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
fn(){ awk -v n="$2" '$0 ~ "^"n"\\(\\) *\\{" {p=1} p{print} p && /^}/{exit}' "$1"; }
SHOW_FN=$(fn "$SUBJ/cli/cmd_queue.sh" _queue_dlq_show)
RETRY_FN=$(fn "$SUBJ/helpers/nftban_task_queue.sh" nftban_queue_dlq_retry)
# Helpers the two functions call since task files are parsed as data (v1.241, never sourced).
# The run is the service account's: root hands the call over to that account.
HELPERS=$(grep -E '^readonly _QUEUE_TASK_KEYS=' "$SUBJ/helpers/nftban_task_queue.sh" || true)
for f in _queue_task_load _queue_payload_path_ok _queue_write_task; do
    HELPERS+=$'\n'$(fn "$SUBJ/helpers/nftban_task_queue.sh" "$f")
done
[[ -n "$SHOW_FN" && -n "$RETRY_FN" ]] || { echo "  ✗ could not extract the subject functions"; exit 1; }

ID="20261222-feeds_sync-0a1b2c3d"
reset(){
    rm -rf "$W/q"; mkdir -p "$W/q/dlq" "$W/q/pending" "$W/q/out"
    # The victim records that it was sourced; it is not a task file.
    printf 'MARK=1\ntouch "%s/q/SOURCED"\n' "$W" > "$W/q/out/victim.task"
    printf 'TASK_ID="%s"\nTASK_TYPE="feeds_sync"\nTASK_DESCRIPTION="fixture"\nTASK_CREATED_EPOCH="0"\nTASK_PAYLOAD_FILE=""\n' "$ID" > "$W/q/dlq/$ID.task"
}
# run <show|retry> <arg>: subject function in a subshell (it sources files); output and rc in $W
run(){
    ( set +u
      export QUEUE_DLQ_DIR="$W/q/dlq" QUEUE_PENDING_DIR="$W/q/pending"
      # shellcheck disable=SC2317  # called by the extracted nftban_queue_dlq_retry
      _queue_log(){ :; }
      # shellcheck disable=SC2317
      _queue_is_root(){ return 1; }
      export NFTBAN_DATA_DIR="$W/data"
      # shellcheck source=/dev/null
      [[ -f "$SUBJ/lib/nftban_config_kv.sh" ]] && source "$SUBJ/lib/nftban_config_kv.sh"
      eval "$HELPERS"; eval "$SHOW_FN"; eval "$RETRY_FN"
      if [[ $1 == show ]]; then _queue_dlq_show "$2"; else nftban_queue_dlq_retry "$2"; fi
    ) > "$W/out" 2>&1
    echo $? > "$W/rc"
}
rc(){ cat "$W/rc"; }
sourced(){ [[ -e "$W/q/SOURCED" ]]; }

echo "=== dlq show ==="
reset; run show ../out/victim
if [[ $(rc) == 1 ]] && ! sourced && grep -q 'Invalid task id' "$W/out"; then
    ok "S1 show ../out/victim refused (rc 1), the file outside the DLQ is not sourced"
else
    no "S1 show ../out/victim" "rc=$(rc) sourced=$(sourced && echo yes || echo no) $(head -c 200 "$W/out" | tr '\n' ' ')"
fi
reset; mkdir -p "$W/q/dlq/a"; cp "$W/q/out/victim.task" "$W/q/dlq/a/b.task"; run show a/b
if [[ $(rc) == 1 ]] && ! sourced; then ok "S2 show a/b refused (rc 1), nothing sourced"
else no "S2 show a/b" "rc=$(rc) sourced=$(sourced && echo yes || echo no)"; fi
reset; run show "$ID"
if [[ $(rc) == 0 ]] && grep -q "Task ID:      $ID" "$W/out"; then ok "S3 show <valid id> prints the task (rc 0)"
else no "S3 show <valid id>" "rc=$(rc) $(head -c 200 "$W/out" | tr '\n' ' ')"; fi
reset; run show "$ID.task"
if [[ $(rc) == 0 ]] && grep -q "Task ID:      $ID" "$W/out"; then ok "S4 show <valid id>.task prints the task (rc 0)"
else no "S4 show <valid id>.task" "rc=$(rc) $(head -c 200 "$W/out" | tr '\n' ' ')"; fi

echo "=== dlq retry ==="
reset; run retry ../out/victim
if [[ $(rc) == 1 ]] && ! sourced && [[ -f "$W/q/out/victim.task" ]] && grep -q '^MARK=1$' "$W/q/out/victim.task" \
   && [[ ! -e "$W/q/pending/victim.task" ]]; then
    ok "R1 retry ../out/victim refused (rc 1): not sourced, not rewritten, not moved"
else
    no "R1 retry ../out/victim" "rc=$(rc) sourced=$(sourced && echo yes || echo no) victim=$([[ -f $W/q/out/victim.task ]] && echo present || echo MOVED)"
fi
reset; run retry "$ID"
if [[ $(rc) == 0 ]] && [[ -f "$W/q/pending/$ID.task" ]] && [[ ! -e "$W/q/dlq/$ID.task" ]]; then
    ok "R2 retry <valid id> moves the task to pending (rc 0)"
else no "R2 retry <valid id>" "rc=$(rc) $(head -c 200 "$W/out" | tr '\n' ' ')"; fi

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
