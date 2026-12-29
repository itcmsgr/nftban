#!/usr/bin/env bash
# =============================================================================
# NFTBan - run_dir_root_writers_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="run_dir_root_writers_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="SEC-ROOT-WRITES-PREDICTABLE-TMP-IN-NFTBAN-OWNED-RUN-DIR. Records in the runtime directory of the service account are replaced through a new file with a random name (nftban_put_line), so a name that already exists there is never written through. The scan lock is created only if absent and opened read-only. Records of root alone are in /run/nftban-writers. Hermetic: sandbox directory, stubbed transport."
# meta:inventory.files="cli/lib/nftban/lib/nft_writers.sh,cli/lib/nftban/lib/nft_ipc.sh,cli/sbin/nftban-botscan-collector,cli/sbin/nftban-botscan-processor"
# meta:inventory.binaries="bash,grep,sed,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="none"
# meta:inventory.privileges="none"
#
# meta:ta.id="run_dir_root_writers_v1242_test"
# meta:ta.owner="core"
# meta:ta.module="runtime-files"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="$ROOT/cli/lib/nftban"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
SB="$(mktemp -d)" || exit 1; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/run"
echo "=== records in the runtime directory of the service account ==="

# A: the shared writer
if ( source "$LIB/lib/nft_writers.sh"; declare -F nftban_put_line >/dev/null ); then
    echo keep > "$SB/other"; ln -s "$SB/other" "$SB/run/rec"
    ( source "$LIB/lib/nft_writers.sh"; nftban_put_line "$SB/run/rec" new )
    [[ "$(cat "$SB/other")" == keep && ! -L "$SB/run/rec" && "$(cat "$SB/run/rec")" == new ]] \
        && ok "A1 a link at the name is replaced, its target is not written" || bad "A1 target=$(cat "$SB/other")"
    mkdir "$SB/run/dir"
    ( source "$LIB/lib/nft_writers.sh"; nftban_put_line "$SB/run/dir" new ) && r=0 || r=$?
    [[ $r -eq 1 && -z "$(ls -A "$SB/run/dir")" ]] && ok "A2 a directory at the name: not written, rc 1" || bad "A2 rc=$r"
    ( source "$LIB/lib/nft_writers.sh"; nftban_put_line "$SB/run/m" x 077; cd "$SB/run" && nftban_put_line rel y )
    [[ "$(stat -c %a "$SB/run/m")" == 600 && "$(cat "$SB/run/rel")" == y ]] && ok "A3 umask argument and a name without directory" || bad "A3"
    [[ -z "$(find "$SB/run" -name '.*.*.*' ! -name '.')" ]] && ok "A4 no temporary file is left" || bad "A4 $(ls -A "$SB/run")"
else bad "A nftban_put_line is not there"; fi

# B: the record of the last full sync
sync_case() ( # <reply>
    export NFTBAN_RUN_DIR="$SB/run" NFTBAN_SYNC_RETRIES=1 NFTBAN_SYNC_RETRY_DELAY=0
    source "$LIB/lib/nft_ipc.sh" >/dev/null 2>&1; set +e +u
    REPLY_JSON="$1"; nft_ipc_request() { echo "$REPLY_JSON"; }
    nft_ipc_sync 1 >/dev/null 2>&1; echo "rc=$?"
)
for c in "ok|.sync_last|{\"success\":true}" "failed|.sync_last.pending|{\"success\":false}"; do
    IFS='|' read -r what name json <<< "$c"
    rm -f "$SB/run/".sync_last*; echo keep > "$SB/other"; ln -s "$SB/other" "$SB/run/$name"
    r="$(sync_case "$json")"
    [[ "$(cat "$SB/other")" == keep && -f "$SB/run/$name" && ! -L "$SB/run/$name" ]] \
        && ok "B sync $what: $name is a new file, the other file is unchanged ($r)" || bad "B sync $what ($r): $(ls -l "$SB/run/$name" 2>&1); other=$(cat "$SB/other")"
done
[[ -s "$SB/run/.sync_last.pending" ]] && ok "B2 an owed sync is still marked" || bad "B2 no mark"

# C: the scan lock
for s in nftban-botscan-processor nftban-botscan-collector; do
    rm -f "$SB/run/lock" "$SB/made"; ln -s "$SB/made" "$SB/run/lock"
    BOTSCAN_SCAN_LOCK_FILE="$SB/run/lock" BOTSCAN_SPOOL_DIR="$SB/spool" NFTBAN_BOTSCAN_COLLECTOR_OFFSET_DIR="$SB/off" \
        BOTSCAN_SPOOL_STATUS_FILE="$SB/st" BOTSCAN_LOG_PATHS="$SB/none" NFTBAN_LIB_DIR="$SB/nolib" NFTBAN_LOG_DIR="$SB/log" \
        timeout 20 bash "$ROOT/cli/sbin/$s" >/dev/null 2>&1 || true
    [[ ! -e "$SB/made" ]] && ok "C1 $s: nothing is made through a link at the lock name" || bad "C1 $s made a file"
    grep -qE 'exec [0-9]+<>|exec [0-9]+>' <(grep -v '^ *#' "$ROOT/cli/sbin/$s") && bad "C2 $s opens a lock for writing" || ok "C2 $s opens the lock read-only"
done
rm -f "$SB/run/lock"
( set -C; : > "$SB/run/lock" ); exec 8< "$SB/run/lock"; flock -n 8
out="$(BOTSCAN_SCAN_LOCK_FILE="$SB/run/lock" NFTBAN_LIB_DIR="$SB/nolib" timeout 20 bash "$ROOT/cli/sbin/nftban-botscan-processor" 2>&1)"
[[ "$out" == *"Another instance running"* ]] && ok "C3 a held lock still stops a second scan" || bad "C3 $out"
exec 8<&-

# D: records of root alone, and records that nobody read
code() { grep -rhv '^[[:space:]]*[#/]' "$@" --include='*.sh' --include='*.go' --exclude='*_test.*' --exclude-dir=tests; }
all="$(code "$LIB" "$ROOT/internal/installer")"
for w in 'NFTBAN_PLAN_RECORD_DIR:-/run/nftban}' '"/run/nftban/rebuild-results' suricata_fallback_requested daemon_memory.dat; do
    if grep -qF -- "$w" <<< "$all"; then bad "D still there: $w"; else ok "D gone: $w"; fi
done
grep -qE 'chown root:nftban /run/nftban/nftband.sock|chmod 660 /run/nftban/nftband.sock' "$LIB/core/nftban_health_fixes.sh" \
    && bad "D2 the socket is changed through its name" || ok "D2 the health fix does not follow a link at the socket name"
cur="$(NFTBAN_RUN_DIR=/r NFTBAN_WRITERS_DIR=/w NFTBAN_LIB_DIR="$LIB" bash -c 'source "$1" >/dev/null 2>&1; echo "$_LOGIN_CLASSIC_CURSOR_FILE"' _ "$LIB/core/nftban_login_classic.sh")"
want=/r/login-journal-cursor; [[ $EUID -eq 0 ]] && want=/w/login-journal-cursor
[[ "$cur" == "$want" ]] && ok "D3 login cursor of uid $EUID: $cur" || bad "D3 login cursor: $cur, expected $want"
grep -qF 'NFTBAN_WRITERS_DIR:-/run/nftban-writers}/login-journal-cursor' "$LIB/core/nftban_login_classic.sh" && ok "D4 root keeps the login cursor in its own directory" || bad "D4"
echo "----------------------------------------"
[[ $FAILS -eq 0 ]] && { echo "RESULT: PASS"; exit 0; }
echo "RESULT: FAIL ($FAILS)"; exit 1
