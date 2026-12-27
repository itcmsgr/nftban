#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 Mail counters, times, delivery log and metrics are written in the folder that was entered
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="mail_state_files_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. Mail counters, times, delivery log and metrics are written in the folder that was entered. The REAL functions of core/nftban_mail.sh and the health word of cli/cmd_health_core.sh run on a temp tree. Numbers count up, also from several processes at once; no lock or temp file stays; a link in place of a file is replaced, a link in place of the folder is refused, and what it points to stays as it was. Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="mail_state_files_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="mail"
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
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"

N="$W/t/nftban"; O="$W/out"
export NFTBAN_LIB_DIR="$L" NFTBAN_DATA_DIR="$N" NFTBAN_LOG_DIR="$N/log" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_CACHE_DIR="$N/cache"
M="$L/core/nftban_mail.sh"
LIBS="source '$L/lib/nft_writers.sh'; [[ ! -r '$L/lib/log_append.sh' ]] || source '$L/lib/log_append.sh'; set -Eeuo pipefail; IFS=$'\n\t'"
FN="MAIL_COUNTERS_DIR='$N/metrics/counters'; MAIL_METRICS_FILE='$N/metrics/mail.prom'; nftban_mail_detect_mta(){ echo postfix; }
$(for f in _mail_counter_inc _mail_write_metrics _mail_sanitize _mail_delivery_log _mail_record_last_failure _mail_emulate_record; do fn "$M" $f; done)"
run(){ bash -c "$LIBS; $FN
$1" 2>/dev/null; }
new(){ rm -rf "$W/t" "$O"; mkdir -p "$N/metrics" "$O/counters"; echo marker > "$O/marker"; }
C="$N/metrics/counters"
echo "== 1. normal work"
new; run '_mail_counter_inc attempts postfix; _mail_counter_inc attempts postfix'; is "a counter goes to 2" "$(cat "$C/mail_attempts_postfix")" 2
for i in 1 2 3 4 5 6 7 8; do run '_mail_counter_inc success postfix; _mail_counter_inc success postfix' & done; wait
is "8 processes, 16 counts" "$(cat "$C/mail_success_postfix")" 16
run '_mail_record_last_failure "send failed"'; is "reason and time of the last failure" "$(cat "$C/mail_last_failure_reason") $(grep -cE '^[0-9]+$' "$C/mail_last_failure_ts")" "send failed 1"
run '_mail_write_metrics'; has "metrics have the numbers" "$(cat "$N/metrics/mail.prom")" 'nftban_mail_send_success_total{transport="postfix"} 16'
is "metrics are complete" "$(tail -n 1 "$N/metrics/mail.prom")" 'nftban_mail_transport_selected{transport="postfix"} 1'
is "metrics: 644" "$(stat -c %a "$N/metrics/mail.prom")" 644
for i in 1 2 3 4; do NFTBAN_MAIL_DELIVERY_LOG_MAX=3 run "_mail_delivery_log success postfix a@b.c r$i"; done
is "the delivery log keeps its last 3 lines" "$(grep -c . "$N/mail/delivery.jsonl") $(grep -c r1 "$N/mail/delivery.jsonl")" "3 0"
run '_mail_emulate_record a@b.c subject'; has "the test record is written" "$(cat "$N/mail/test-delivery.jsonl")" '"transport":"emulate"'
is "no lock file and no temp file stays" "$(find "$N" -name '*.lock' -o -name '*.tmp' -o -name '.*' | wc -l)" 0
echo "== 2. links"
ALL='_mail_counter_inc attempts postfix; _mail_record_last_failure bad; _mail_delivery_log failed postfix a@b.c bad; _mail_write_metrics; echo end'
new; mkdir -p "$C" "$N/mail"
for f in "$C/mail_attempts_postfix" "$C/mail_attempts_postfix.lock" "$C/mail_last_failure_ts" "$C/mail_last_failure_reason" "$N/metrics/mail.prom" "$N/metrics/mail.prom.tmp" "$N/mail/delivery.jsonl" "$N/mail/delivery.jsonl.tmp"; do ln -s "$O/marker" "$f"; done
is "links in place of the files: runs to the end" "$(run "$ALL")" end
is "links in place of the files: the target is unchanged" "$(cat "$O/marker")" marker
new; ln -s "$O/counters" "$C"; is "link in place of the folder: runs to the end" "$(run "$ALL")" end
is "link in place of the folder: nothing arrives outside" "$(find "$O/counters" | wc -l)" 1
new; mkdir -p "$C"; mkfifo "$C/mail_attempts_postfix.lock"
timeout 20 bash -c "$LIBS; $FN
_mail_counter_inc attempts postfix" 2>/dev/null; is "a FIFO at the old name of the lock: no waiting" "$?" 0
echo "== 3. health word"
HW="$(fn "$L/cli/cmd_health_core.sh" nftban_health_write_status_cache)"
hw(){ bash -c "$LIBS; $HW
nftban_health_write_status_cache $1"; }
new; hw 1; is "the word is written, 644" "$(cat "$N/cache/health/health_status.cache") $(stat -c %a "$N/cache/health/health_status.cache")" "WARNING 644"
rm -rf "$N/cache/health"; ln -s "$O/counters" "$N/cache/health"; hw 0; is "link in place of its folder: goes on" "$?" 0
is "link in place of its folder: nothing arrives outside" "$(find "$O/counters" | wc -l)" 1
rm -rf "$N/cache"; mkdir -p "$N/cache/health"; ln -s "$O/marker" "$N/cache/health/health_status.cache.tmp"; hw 0; is "link at the old temp name: the target is unchanged" "$(cat "$O/marker")" marker

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
