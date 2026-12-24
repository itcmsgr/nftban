#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: queue dlq purge checks the number of days before it deletes
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="queue_dlq_purge_args_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="'nftban queue dlq purge -1' deleted every failed task: a negative number moves the age limit into the future. Runs the REAL queue handler and helper on DLQ files in a sandbox data directory, as an unprivileged account: a value that is not a whole number, a number that overflows, or an extra word exits 1 and deletes nothing; no argument, 0 and 08 keep their meaning. A retention value in the configuration that is not a whole number purges nothing."
# meta:input="cmd_queue.sh, nftban_task_queue.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_queue.sh,cli/lib/nftban/helpers/nftban_task_queue.sh"
# meta:inventory.binaries="bash,grep,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="queue_dlq_purge_args_v1241_test"
# meta:ta.owner="core"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
for f in "$LIB/cli/cmd_queue.sh" "$LIB/helpers/nftban_task_queue.sh"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
if [[ $(id -u) -eq 0 ]]; then
    echo "NOT_EXECUTED: run as an ordinary account (root hands the queue to the nftban account)" >&2; exit 2
fi
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
D="$T/data/queue/dlq"

# Two refused task files (aged by file time): 1 day and 30 days old.
fresh() {
    rm -rf "$T/data"; mkdir -p "$D" "$T/data/queue/pending" "$T/data/queue/work" "$T/data/metrics/counters" \
        "$T/data/mailspool" "$T/etc/conf.d" "$T/run" "$T/log"
    echo x > "$D/new.task"; touch -d '1 day ago' "$D/new.task"
    echo x > "$D/old.task"; touch -d '30 days ago' "$D/old.task"
}
in_env() {
    NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_RUN_DIR="$T/run" \
        NFTBAN_LOG_DIR="$T/log" NFTBAN_MAIL_SPOOL_DIR="$T/data/mailspool" NFTBAN_NO_BANNER=1 "$@" 2>&1 </dev/null
}
# shellcheck disable=SC2016  # expanded by the inner shell
run() { fresh; OUT="$(in_env bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_queue.sh" || exit 99; nftban_cmd_queue dlq purge "$@"' _ "$@")"; RC=$?; }
left() { local n="" f; for f in new old; do [[ -e "$D/$f.task" ]] && n+="$f "; done; echo "${n% }"; }

refused() {
    run "$@"
    if [[ $RC -eq 1 && "$(left)" == "new old" ]] && grep -qF "No tasks were deleted" <<< "$OUT"; then ok "refused, nothing deleted: purge $*"
    else no "purge $* (rc=$RC, left: $(left)): $OUT"; fi
}
keeps() {   # expected files left, args...
    local want="$1"; shift; run "$@"
    [[ $RC -eq 0 && "$(left)" == "$want" ]] && ok "purge ${*:-(no argument)} leaves: ${want:-nothing}" || no "purge $* (rc=$RC, left: $(left)): $OUT"
}
for a in -1 -999 abc 7x 1.5 --dry-run --json 99999999999999999999 '1 2'; do refused "$a"; done
refused 7 --dry-run
refused 7 abc
keeps "new"
keeps "new" 7
keeps "new" 08
keeps "new old" 365
keeps "" 0

# The automatic purge takes the number from the configuration.
# shellcheck disable=SC2016
auto() { fresh; in_env env NFTBAN_QUEUE_DLQ_AUTO_RETENTION_DAYS="$1" bash -c 'source "$NFTBAN_LIB_DIR/helpers/nftban_task_queue.sh" >/dev/null || exit 99; _queue_auto_purge_dlq' >/dev/null; RC=$?; }
for a in -1 abc; do
    auto "$a"
    [[ $RC -eq 0 && "$(left)" == "new old" ]] && ok "automatic purge with retention '$a' deletes nothing and goes on" || no "automatic purge '$a' (rc=$RC, left: $(left))"
done
auto 7
[[ $RC -eq 0 && "$(left)" == "new" ]] && ok "control: automatic purge with retention 7 removes only the old task" || no "control: automatic purge 7 (rc=$RC, left: $(left))"

echo "RESULT: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
