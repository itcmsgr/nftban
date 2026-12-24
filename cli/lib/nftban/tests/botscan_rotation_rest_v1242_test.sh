#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - BotScan reads the rest of a rotated log
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_rotation_rest_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BOTSCAN-ROTATION-GAP. Runs the REAL collector on sandbox logs. Lines written after the last read and before a rotation by rename (.1 or dated name) reach the spool exactly once, before the lines of the new file. A copied-and-truncated log and an already compressed old file are not guessed: nothing is counted twice, the new lines are read and the journal says that lines were not read. A foreign file or a symlink with a rotated name is never read."
#
# meta:inventory.files="cli/sbin/nftban-botscan-collector"
# meta:inventory.binaries="bash,grep,gzip,stat"
# meta:inventory.env_vars="BOTSCAN_SPOOL_DIR,NFTBAN_BOTSCAN_COLLECTOR_ALLOW_ROOTS,HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_rotation_rest_v1242_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-collector"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# In-memory unit test: reserved documentation IPs, no traffic, no firewall change.
new(){ SB="$W/$1"; LOG="$SB/logs/access.log"; SPOOL="$SB/spool"; mkdir -p "$SB/logs" "$SPOOL"; }
line(){ printf '192.0.2.10 - - [24/Dec/2026:10:00:00 +0000] "GET /%s HTTP/1.1" 200 10 "-" "Mozilla/5.0"\n' "$1" >> "${2:-$LOG}"; }
collect(){
    OUT="$(env NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" BOTSCAN_SPOOL_DIR="$SPOOL" BOTSCAN_SPOOL_STATUS_FILE="$SB/spool.status" \
        BOTSCAN_SCAN_LOCK_FILE="$SB/lock" NFTBAN_BOTSCAN_COLLECTOR_OFFSET_DIR="$SB/offsets" NFTBAN_BOTSCAN_COLLECTOR_ALLOW_ROOTS="$SB/logs" \
        BOTSCAN_LOG_PATHS="${GLOB:-$LOG}" BOTSCAN_COLLECTOR_MAX_BYTES="${CAP:-10485760}" timeout 60 bash "$REPO/cli/sbin/nftban-botscan-collector" 2>&1)"
}
got(){ grep -ohE 'GET /[a-z0-9]+' "$SPOOL"/* 2>/dev/null | sed 's,GET /,,' | paste -sd' '; }
said(){ if grep -qF -- "$1" <<<"$OUT"; then echo yes; else echo no; fi; }

for name in access.log.1 access.log-20261224; do
    new "rename_$name"; line a; collect; line b; line c
    mv "$LOG" "$SB/logs/$name"; line d; collect
    eq "$(got)" "a b c d" "rename to $name: the rest of the old file is read once, before the new lines"
    collect; eq "$(got)" "a b c d" "rename to $name: the next cycle adds nothing"
    line e; collect; eq "$(got)" "a b c d e" "rename to $name: the new file goes on normally"
done

# The shipped pattern for nginx is /var/log/nginx/*access*: it also matches the rotated name.
for name in access.log.1 access.log-20261224 access.log-20261224-1798145071; do
    new "glob_$name"; GLOB="$SB/logs/*access*"; line a; collect; line b; mv "$LOG" "$SB/logs/$name"; line c; collect; collect
    eq "$(got)" "a b c" "pattern *access*, rename to $name: the old file is not read again as a log of its own"
done
GLOB=""

new empty; line a; collect; line b; mv "$LOG" "$LOG.1"; : > "$LOG"; collect
eq "$(got)" "a b" "rename, new file still empty: the rest is read"
collect; line c; collect; eq "$(got)" "a b c" "rename, new file still empty: nothing twice"

new norest; line a; collect; mv "$LOG" "$LOG.1"; line b; collect
eq "$(got)" "a b" "rename without unread lines: nothing twice"

new older; line a; collect; line b; line old1 "$LOG.2"; mv "$LOG" "$LOG.1"; line c; collect
eq "$(got)" "a b c" "an older rotated file is not read"

new copytruncate; line a; line b; collect; line c; cp "$LOG" "$LOG.1"; : > "$LOG"; line d; collect
eq "$(got)" "a b d" "copytruncate: new lines read, nothing twice"
eq "$(said "truncated: $LOG")" yes "copytruncate: the journal says that lines were not read"

new compressed; line a; collect; line b; mv "$LOG" "$LOG.1"; line c; gzip "$LOG.1"; collect
eq "$(got)" "a c" "compressed at once: new lines read, no binary data in the spool"
eq "$(said "the old file is compressed or gone")" yes "compressed at once: the journal says that lines were not read"

new foreign; line a; collect; line b; mv "$LOG" "$SB/kept"; line secret "$SB/secret"; ln -s "$SB/secret" "$LOG.1"; line other "$LOG.2"; line c; collect
eq "$(got)" "a c" "a symlink or another file with a rotated name is not read"

new cap; line a; collect; for i in 1 2 3 4 5 6 7 8 9; do line "r$i"; done; mv "$LOG" "$LOG.1"; line z; CAP=300 collect
eq "$(said "the first 300 of")" yes "a rest above the size limit is cut and the journal says so"

echo; echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
