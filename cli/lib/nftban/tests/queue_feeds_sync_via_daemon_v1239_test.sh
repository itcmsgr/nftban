#!/usr/bin/env bash
# =============================================================================
# NFTBan - queued feeds_sync / geoban_apply tasks apply through the daemon full sync
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="queue-feeds-sync-via-daemon-v1239-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="v1.239 BUG-FEEDS-QUEUE-SYNC-TABLE-VAR-UNSET-ALWAYS-DLQ. nftban-queue.service runs the worker as the nftban service account (User=nftban, no capabilities, RestrictAddressFamilies without AF_NETLINK). Its feeds_sync and geoban_apply handlers ran nft themselves, so the first 'nft list set' failed ('Unable to initialize Netlink socket', measured on lab4 2026-11-30 in a transient unit with the same sandbox) and every task ended in the DLQ as 'IPv4 blacklist set missing!' (lab4 queue.log 2026-11-25). The handlers now ask the daemon for its full sync over IPC (sync is the method the service account may send). Hermetic: nft is a stub that fails like the sandbox, nft_ipc_request is a stub that records requests; asserts a FULL (quick:false) sync is sent, nft is never run, success returns 0, and a failed or PARTIAL sync is reported as a failure. No traffic, no firewall change."
# meta:ta.id="queue_feeds_sync_via_daemon_v1239_test"
# meta:ta.owner="firewall"
# meta:ta.module="task-queue"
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
# meta:inventory.files="cli/lib/nftban/helpers/nftban_task_queue.sh,cli/lib/nftban/lib/nft_ipc.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_ROOT="$(cd "$TEST_DIR/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad() { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

SBX="$(mktemp -d)"; trap 'rm -rf "$SBX"' EXIT
mkdir -p "$SBX/bin" "$SBX/data" "$SBX/run" "$SBX/log" "$SBX/cache" "$SBX/etc/conf.d"
NFT_LOG="$SBX/nft.log"; IPC_LOG="$SBX/ipc.log"
# nft fails exactly as it does inside nftban-queue.service (no AF_NETLINK).
cat > "$SBX/bin/nft" <<EOF
#!/usr/bin/env bash
echo "nft \$*" >> "$NFT_LOG"
echo "mnl.c:61: Unable to initialize Netlink socket: Address family not supported by protocol" >&2
exit 3
EOF
chmod 755 "$SBX/bin/nft"

# One task execution in a fresh subshell. $1 = task type, $2 = stub daemon answer to "sync".
run_task() {
( set +eu
  export PATH="$SBX/bin:$PATH" NFTBAN_LIB_DIR="$LIB_ROOT" NFTBAN_CONFIG_DIR="$SBX/etc" \
         NFTBAN_DATA_DIR="$SBX/data" NFTBAN_RUN_DIR="$SBX/run" NFTBAN_WRITERS_DIR="$SBX/run" \
         NFTBAN_LOG_DIR="$SBX/log" NFTBAN_CACHE_DIR="$SBX/cache" \
         NFTBAN_SYNC_RETRIES=1 NFTBAN_SYNC_RETRY_DELAY=0
  # shellcheck source=/dev/null
  source "$LIB_ROOT/helpers/nftban_task_queue.sh" >/dev/null 2>&1
  set +eu
  STUB_ANSWER="$2"
  nft_ipc_request() { echo "method=$1 params=${2-}" >> "$IPC_LOG"; echo "$STUB_ANSWER"; }
  _queue_execute_task "$1" "test task" "" >/dev/null 2>&1
  echo "rc=$?" )
}
reset() { : > "$NFT_LOG"; : > "$IPC_LOG"; rm -f "$SBX/run/.sync_last" "$SBX/run/.sync_last.pending"; }
full_syncs() { grep -c 'method=sync params=.*"quick":false' "$IPC_LOG" 2>/dev/null; }

APPLIED='{"success":true,"data":{"effect":"applied","execution":"completed"}}'
PARTIAL='{"success":true,"data":{"effect":"partial","partial_reasons":["blacklist_ipv4_replace_failed"]}}'
REFUSED='{"success":false,"error":"daemon not reachable"}'

for t in feeds_sync geoban_apply; do
    echo "=== $t: daemon applies the full sync ==="
    reset; r=$(run_task "$t" "$APPLIED")
    [[ "$r" == "rc=0" ]] && ok "$t succeeds when the daemon full sync succeeds" \
                         || bad "$t returned '$r' (the task would be retried, then DLQ'd)"
    n=$(full_syncs) || n=0
    [[ "$n" -ge 1 ]] && ok "$t sent a FULL (quick:false) daemon sync" \
                     || bad "$t sent no daemon full sync (IPC log: $(tr '\n' ' ' < "$IPC_LOG"))"
    [[ ! -s "$NFT_LOG" ]] && ok "$t did not run nft in the unprivileged worker" \
                          || bad "$t ran nft in the worker: $(head -1 "$NFT_LOG")"

    echo "=== $t: a PARTIAL sync is not a success ==="
    reset; r=$(run_task "$t" "$PARTIAL")
    [[ "$r" == "rc=1" ]] && ok "$t reports a PARTIAL full sync as failed" || bad "$t returned '$r' for a PARTIAL sync"

    echo "=== $t: a failed sync is not a success ==="
    reset; r=$(run_task "$t" "$REFUSED")
    [[ "$r" == "rc=1" ]] && ok "$t reports a failed full sync as failed" || bad "$t returned '$r' for a failed sync"
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
