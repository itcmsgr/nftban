#!/usr/bin/env bash
# =============================================================================
# NFTBan - BotScan adaptive backlog reads the reader's own cursor (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botscan_backlog_cursor_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 fleet audit: nftban_botscan_backlog read the forward cursor as a plain number while the reader writes <inode>:<offset>, and keyed spool files by the full path while the reader keys them by namespace + basename, so every file counted as wholly unread (srv2 backlog=STARVED each cycle). The cursors here are written by the REAL reader (nftban_http_read_incremental, forward mode) and the backlog must be what the reader has not read yet: 0 after a full read, the appended bytes after an append, the new file after an inode change, the whole file without a cursor. Also: backlog_state does not report GROWING for a backlog below one per-file read slice (0 -> 3 KB flap). Hermetic sandbox; no network, no nft."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,stat,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,stat,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_DATA_DIR,BOTSCAN_SPOOL_DIR,NFTBAN_HTTP_LOG_OFFSET_DIR,NFTBAN_HTTP_LOG_READ_FORWARD"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_backlog_cursor_v1240_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-adaptive"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
export NFTBAN_LIB_DIR="${REPO_ROOT}/cli/lib/nftban"
SANDBOX=$(mktemp -d); trap 'rm -rf "$SANDBOX"' EXIT
export NFTBAN_DATA_DIR="$SANDBOX/data"; mkdir -p "$NFTBAN_DATA_DIR/botscan/proc-offsets"
export BOTSCAN_SPOOL_DIR="$SANDBOX/spool"; mkdir -p "$BOTSCAN_SPOOL_DIR"
OFFDIR="$NFTBAN_DATA_DIR/botscan/proc-offsets"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then echo "  [PASS] $3"; PASS=$((PASS+1)); else echo "  [FAIL] $3 (want '$2' got '$1')"; FAIL=$((FAIL+1)); fi; }

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/lib/nftban_http_logs.sh"
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/core/nftban_botscan_adaptive.sh"

# Access-log lines with documentation-range client addresses (RFC 5737).
addlines(){ # $1=file $2=count
    local i
    for ((i=0; i<$2; i++)); do
        printf '192.0.2.%s - - [06/Dec/2026:10:00:00 +0000] "GET /index.html HTTP/1.1" 200 512 "-" "test"\n' "$((i % 250 + 1))" >> "$1"
    done
}
# One cycle of the REAL scanner read: forward cursor, BotScan offset dir. Spool
# subjects get the same namespace the scanner passes (nftban_botscan.sh).
read_cycle(){ # $1=file
    if [[ "$1" == "$BOTSCAN_SPOOL_DIR"/* ]]; then
        NFTBAN_HTTP_LOG_READ_FORWARD=true NFTBAN_HTTP_LOG_OFFSET_DIR="$OFFDIR" \
            NFTBAN_HTTP_CURSOR_NS=_botscan_spool_ nftban_http_read_incremental "$1" >/dev/null
    else
        NFTBAN_HTTP_LOG_READ_FORWARD=true NFTBAN_HTTP_LOG_OFFSET_DIR="$OFFDIR" \
            nftban_http_read_incremental "$1" >/dev/null
    fi
}
sz(){ stat -c %s "$1"; }

echo "================================================="
echo "v1.240 BotScan backlog vs the reader's cursor"
echo "================================================="

echo "[B1] direct access log, fully read -> no backlog"
LOG="$SANDBOX/logs/access_log"; mkdir -p "$SANDBOX/logs"; addlines "$LOG" 30
read_cycle "$LOG"
eq "$(cat "$OFFDIR/$(printf '%s' "$LOG" | tr '/' '_')")" "$(stat -c %i "$LOG"):$(sz "$LOG")" "B1.0 reader wrote <inode>:<offset> (precondition)"
eq "$(nftban_botscan_backlog "$LOG")" "0 0" "B1.1 backlog after a full read is 0 bytes, 0 files behind"

echo "[B2] bytes appended after the read are the backlog"
before=$(sz "$LOG"); addlines "$LOG" 5; added=$(( $(sz "$LOG") - before ))
eq "$(nftban_botscan_backlog "$LOG")" "$added 1" "B2.1 backlog = appended bytes only"

echo "[B3] spool file keyed by namespace + basename, as the reader keys it"
SP="$BOTSCAN_SPOOL_DIR/_var_log_httpd_domains_example.test.log"; addlines "$SP" 40
read_cycle "$SP"
[[ -r "$OFFDIR/_botscan_spool__var_log_httpd_domains_example.test.log" ]] && k=present || k=absent
eq "$k" "present" "B3.0 reader cursor is the namespaced key (precondition)"
eq "$(nftban_botscan_backlog "$SP")" "0 0" "B3.1 spool backlog after a full read is 0"
eq "$(nftban_botscan_backlog "$LOG" "$SP")" "$added 1" "B3.2 two files: sum of what is unread"

echo "[B4] rotated file (new inode) -> the reader starts at 0, so all of it is backlog"
mv "$LOG" "$LOG.1"; addlines "$LOG" 3
eq "$(nftban_botscan_backlog "$LOG")" "$(sz "$LOG") 1" "B4.1 new inode: backlog = whole new file"

echo "[B5] no cursor -> whole file is backlog"
NEW="$SANDBOX/logs/other_log"; addlines "$NEW" 4
eq "$(nftban_botscan_backlog "$NEW")" "$(sz "$NEW") 1" "B5.1 absent cursor: backlog = file size"

echo "[B6] backlog_state: no GROWING below one per-file read slice"
eq "$(nftban_botscan_backlog_state 3000 0)"            "STABLE"   "B6.1 0 -> 3 KB is not GROWING"
eq "$(nftban_botscan_backlog_state 6000 3000)"         "STABLE"   "B6.2 3 KB -> 6 KB is not GROWING"
eq "$(nftban_botscan_backlog_state 600000 300000)"     "GROWING"  "B6.3 300 KB -> 600 KB is GROWING"
eq "$(nftban_botscan_backlog_state 100000000 100000000)" "STARVED" "B6.4 >64 MiB steady stays STARVED"
eq "$(nftban_botscan_backlog_state 0 5000)"            "DRAINING" "B6.5 0 bytes is DRAINING"

echo "================================================="
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
