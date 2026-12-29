#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - a request is checked once
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_no_second_read_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BOTSCAN-SPOOL-EMPTY-READS-SAME-LINES-AGAIN. The scanner can read the web logs itself (as on hosts where they are world-readable). After the collector handed the lines over and the spool is empty, the next scan must not read the same lines again. A log that the collector does not read is still scanned. Real collector and processor, reserved documentation addresses, alert mode, no firewall change."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_botscan.sh,cli/sbin/nftban-botscan-collector,cli/sbin/nftban-botscan-processor"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_no_second_read_v1242_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan"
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

mkdir -p "$SB/bin" "$SB/logs" "$SB/other" "$SB/etc/conf.d/botscan" "$SB/data/botscan/spool" "$SB/data/state" "$SB/log" "$SB/tmp"
printf '#!/bin/sh\nexit 0\n' > "$SB/bin/systemctl"
cat > "$SB/bin/nftban-botscan-matcher" <<'STUB'
#!/usr/bin/env bash
# The Go prefilter helper is not built in every test job: pass everything through.
case "$1" in --check) echo "matcher: test stand-in" ;; --filter) cat ;; esac
STUB
chmod 0755 "$SB/bin/systemctl" "$SB/bin/nftban-botscan-matcher"
RS="$SB/data/botscan/runstate.json"
cfg(){ printf 'BOTSCAN_ENABLED="true"\nBOTSCAN_ACTION_MODE="alert"\nBOTSCAN_VERIFY_CRAWLERS="false"\nBOTSCAN_LOG_PATHS="%s"\n' "$1" > "$SB/etc/conf.d/botscan/main.conf"; PATHS="$1"; }
run(){ env NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LOG_DIR="$SB/log" TMPDIR="$SB/tmp" BOTSCAN_LOG_PATHS="$PATHS" \
    BOTSCAN_SPOOL_DIR="$SB/data/botscan/spool" BOTSCAN_SPOOL_STATUS_FILE="$SB/data/botscan/spool.status" BOTSCAN_SCAN_LOCK_FILE="$SB/lock" \
    NFTBAN_BOTSCAN_COLLECTOR_OFFSET_DIR="$SB/data/collector" NFTBAN_BOTSCAN_COLLECTOR_ALLOW_ROOTS="$SB/logs" BOTSCAN_BATCH_SIGNAL_FILE="$SB/data/signals.jsonl" \
    BOTSCAN_LOG_NGINX="$SB/none" BOTSCAN_LOG_APACHE="$SB/none" BOTSCAN_LOG_APACHE_ALT="$SB/none" PATH="$SB/bin:$PATH" timeout 120 bash "$REPO/cli/sbin/$1" 2>&1; }
probes(){ local i t; t="$(LC_ALL=C date -u '+%d/%b/%Y:%H:%M:%S +0000')"; for ((i=1;i<=$2;i++)); do printf '198.51.100.7 - - [%s] "GET /.env?n=%d HTTP/1.1" 404 10 "-" "curl/8"\n' "$t" "$i" >> "$1"; done; }
rs(){ jq -r '"\(.health_state) \(.lines_scanned_total)"' "$RS" 2>/dev/null || echo NO-RUNSTATE; }

cfg "$SB/logs/*.log"; probes "$SB/logs/a.log" 12
run nftban-botscan-collector >/dev/null; run nftban-botscan-processor >/dev/null
eq "$(rs)" "OK_SCANNED_BOTS_FOUND 12" "scan 1 reads the 12 new requests"
run nftban-botscan-collector >/dev/null; run nftban-botscan-processor >/dev/null
eq "$(rs)" "OK_NO_NEW_INPUT 12" "scan 2, no new request: nothing is read again"
run nftban-botscan-processor >/dev/null
eq "$(rs)" "OK_NO_NEW_INPUT 12" "scan 3 without a collector run in between: nothing is read again"
probes "$SB/logs/a.log" 11
run nftban-botscan-collector >/dev/null; run nftban-botscan-processor >/dev/null
eq "$(rs)" "OK_SCANNED_BOTS_FOUND 23" "scan 4 reads only the 11 new requests"
# A log outside the collector's directories, that the scanner can read itself.
cfg "$SB/logs/*.log $SB/other/b.log"; probes "$SB/other/b.log" 13
run nftban-botscan-collector >/dev/null; run nftban-botscan-processor >/dev/null
eq "$(rs)" "OK_SCANNED_BOTS_FOUND 36" "a log that the collector does not read is still scanned, and only that log"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
