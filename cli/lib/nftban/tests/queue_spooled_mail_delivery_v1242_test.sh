#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the queue worker sends spooled mail
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="queue_spooled_mail_delivery_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-QUEUE-MAIL-WORKER-NEVER-LOADS-MAIL-LIB. A mail stored for a later try is sent by the real queue worker with its text, subject and recipient, and its spool entry is removed. Mail older than 24 hours is dropped with one log line that gives the number. Only a recipient named in the configuration gets mail, only the body file of the entry is sent. Emulated transport, no network."
#
# meta:inventory.files="cli/lib/nftban/helpers/nftban_task_queue.sh,cli/lib/nftban/core/nftban_mail.sh,cli/sbin/nftban-queue-processor"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="queue_spooled_mail_delivery_v1242_test"
# meta:ta.owner="mail"
# meta:ta.module="mail"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

[[ "$EUID" -ne 0 ]] || { echo "NOT_EXECUTED: run as a normal account (the worker never works as root)" >&2; exit 2; }
fresh(){ rm -rf "$SB/h"; mkdir -p "$SB/h/etc/conf.d/rbl" "$SB/h/data" "$SB/h/run" "$SB/h/log" "$SB/h/bin"; : > "$SB/h/sent"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$SB/h/bin/logger"; chmod 0755 "$SB/h/bin/logger"
    # A sendmail stand-in that keeps the whole message.
    printf '#!/bin/sh\ncat >> "%s"\nprintf "\\n==END==\\n" >> "%s"\n' "$SB/h/sent" "$SB/h/sent" > "$SB/h/bin/sendmail"; chmod 0755 "$SB/h/bin/sendmail"
    printf 'NFTBAN_MAIL_RECIPIENT=""\nNFTBAN_MAIL_METHOD="sendmail"\n' > "$SB/h/etc/conf.d/mail.conf"
    printf 'NFTBAN_MAIL_RECIPIENT="admin@prot.example.test"\n' > "$SB/h/etc/conf.d/mail.conf.local"
    printf '192.0.2.1|x|mail|watch@prot.example.test\n' > "$SB/h/etc/conf.d/rbl/watchlist.conf"; }
run(){ env NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/h/etc" NFTBAN_DATA_DIR="$SB/h/data" NFTBAN_RUN_DIR="$SB/h/run" NFTBAN_LOG_DIR="$SB/h/log" TMPDIR="$SB" \
    NFTBAN_SENDMAIL_BIN="$SB/h/bin/sendmail" NFTBAN_QUEUE_BACKOFF_BASE_SECONDS=0 PATH="$SB/h/bin:$PATH" timeout 60 "$@"; }
spool(){ printf '%s' "$3" | run bash -c 'source "$NFTBAN_LIB_DIR/helpers/nftban_task_queue.sh" >/dev/null 2>&1; nftban_queue_spool_mail txt "$1" "$2"' _ "$1" "$2"; }
worker(){ run bash "$REPO/cli/sbin/nftban-queue-processor" >/dev/null 2>&1; }
n(){ find "$SB/h/data/$1" -mindepth 1 -maxdepth 1 ${2:+-name "$2"} 2>/dev/null | wc -l; }
sent(){ grep -c '^==END==' "$SB/h/sent" 2>/dev/null || true; }

fresh; id="$(spool admin@prot.example.test "[NFTBan] stored alert" "Line one of the stored text")"
has "$id" "mail_send" "a mail is stored in the queue"
worker
eq "$(sent)" 1 "one worker run sends it"
m="$(cat "$SB/h/sent" 2>/dev/null)"
has "$m" "To: admin@prot.example.test" "to the recipient"; has "$m" "Subject: [NFTBan] stored alert" "with its subject"; has "$m" "Line one of the stored text" "with its text"
eq "$(n queue/pending '*.task') $(n queue/dlq '*.task') $(n mailspool)" "0 0 0" "nothing is left in pending, dead letters and spool"

fresh; spool watch@prot.example.test s t >/dev/null; worker
eq "$(sent)" 1 "an address of the RBL watch list is a configured recipient"

fresh; spool other@elsewhere.example.test s t >/dev/null; worker
eq "$(sent)" 0 "a recipient that the configuration does not name gets nothing"
has "$(cat "$SB/h/log/queue.log")" "recipient is not in the NFTBan configuration" "the log gives the reason"

fresh; echo "other file" > "$SB/h/other.txt"; spool admin@prot.example.test s t >/dev/null
b="$(find "$SB/h/data/mailspool" -name body.txt)"; rm -f "$b"; ln -s "$SB/h/other.txt" "$b"; worker
eq "$(sent)" 0 "a link in the place of the body is not sent"

fresh; for i in 1 2 3; do spool admin@prot.example.test s "old $i" >/dev/null; done
old=$(( $(date +%s) - 90000 )); sed -i "s/^TASK_CREATED_EPOCH=.*/TASK_CREATED_EPOCH=\"$old\"/" "$SB/h/data/queue/pending/"*.task
spool admin@prot.example.test s "fresh mail" >/dev/null; worker; worker
eq "$(sent)" 1 "3 mails older than 24 h and 1 new: only the new one is sent"
has "$(cat "$SB/h/sent" 2>/dev/null)" "fresh mail" "it is the new one"
eq "$(grep -c 'Dropped 3 spooled mail' "$SB/h/log/queue.log")" 1 "one log line gives the number"
eq "$(n queue/pending '*.task') $(n mailspool)" "0 0" "the old entries are removed"

fresh; id="$(spool admin@prot.example.test s "retried by hand")"; mv "$SB/h/data/queue/pending/$id.task" "$SB/h/data/queue/dlq/"
sed -i "s/^TASK_CREATED_EPOCH=.*/TASK_CREATED_EPOCH=\"$old\"/" "$SB/h/data/queue/dlq/$id.task"
printf 'TASK_DLQ_EPOCH="%s"\n' "$(date +%s)" >> "$SB/h/data/queue/dlq/$id.task"; worker
eq "$(sent)" 0 "a dead letter is not sent by itself"
run bash -c 'source "$NFTBAN_LIB_DIR/helpers/nftban_task_queue.sh" >/dev/null 2>&1; nftban_queue_dlq_retry "$1"' _ "$id" >/dev/null; worker
eq "$(sent)" 1 "it is sent when the operator retries it"

echo "direct SMTP (curl)"
fresh; printf 'NFTBAN_MAIL_METHOD="curl"\nNFTBAN_SMTP_HOST="127.0.0.1"\nNFTBAN_SMTP_PORT="2525"\n' >> "$SB/h/etc/conf.d/mail.conf.local"
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -T ] && cat "$2" >> "%s"; shift; done; printf "\\n==END==\\n" >> "%s"\nexit "${CURL_RC:-0}"\n' "$SB/h/sent" "$SB/h/sent" > "$SB/h/bin/curl"; chmod 0755 "$SB/h/bin/curl"
alert(){ run env CURL_RC="$1" NFTBAN_MAIL_RETRY_BACKOFF=0,0,0 bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh"; source "$NFTBAN_LIB_DIR/core/nftban_mail.sh"; source "$NFTBAN_CONFIG_DIR/conf.d/mail.conf"; source "$NFTBAN_CONFIG_DIR/conf.d/mail.conf.local"; set +e; nftban_mail_alert "[NFTBan] one alert" "text"; echo "rc=$?"' 2>&1 | tail -1; }
eq "$(alert 0)" "rc=0" "a mail that the server took is a success"; eq "$(sent)" 1 "it is sent one time, not three"
has "$(cat "$SB/h/sent")" "Subject: [NFTBan] one alert" "with the subject of the alert"; eq "$(n mailspool)" 0 "and not stored"
eq "$(alert 7)" "rc=1" "a failed transfer is a failure"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
