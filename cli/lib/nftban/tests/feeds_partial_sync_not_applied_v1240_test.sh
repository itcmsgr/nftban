#!/usr/bin/env bash
# =============================================================================
# NFTBan - a partial full sync is never reported as "Applied" for the feed sets (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="feeds_partial_sync_not_applied_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="BUG-FEEDS-ENABLE-REPORTS-APPLIED-WHILE-SET-REPLACE-TIMED-OUT (lab4 2026-12-06: 'nftban feeds enable' printed 'Applied ... a full sync completed', rc 0, while the daemon journal showed the blacklist_ipv4 replace timed out). Drives the real nft_ipc_sync_feed_sets_applied (lib/nft_ipc.sh) and _nftban_feeds_master_resolve (cli/cmd_feeds.sh), with nft_ipc_sync and nftban-core stubbed: an applied sync, or a partial one for an unrelated reason (manual hash sets), prints Applied with rc 0; a partial sync whose reasons concern the feed sets (blacklist_ipv4_replace_failed, feeds_refused_oversize, blacklist_ipv6_replace_skipped_ipv4_failed) prints 'NOT applied' with the reasons and rc 1. Sandbox only; no daemon, no firewall change."
#
# meta:inventory.files="feeds_partial_sync_not_applied_v1240_test.sh"
# meta:inventory.binaries="bash,awk"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="feeds_partial_sync_not_applied_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="feeds"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$TEST_DIR/.." && pwd)"
CMD="$LIB/cli/cmd_feeds.sh"
IPC="$LIB/lib/nft_ipc.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc" "$W/lib/bin"
printf 'NFTBAN_FEEDS_ENABLED="false"\n' > "$W/etc/nftban.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$W/lib/bin/nftban-core"
chmod 755 "$W/lib/bin/nftban-core"
export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$W/lib" W

pick(){ awk -v re="$2" '$0 ~ "^("re")\\(\\) \\{" {f=1} f {print} f && /^\}/ {f=0}' "$1"; }
fns="$(pick "$IPC" 'nft_ipc_sync_feed_sets_applied')
$(pick "$CMD" '_nftban_feeds_master_resolve|_nftban_feeds_master_effective')
$(pick "$LIB/core/nftban_feeds.sh" '_nftban_feeds_conf_value')"
[[ "$fns" == *"nft_ipc_sync_feed_sets_applied()"* && "$fns" == *"_nftban_feeds_master_resolve()"* ]] || { echo "FAIL: functions not found"; exit 1; }

# run <effect> <reasons>: nft_ipc_sync stub returns 0 and leaves the effect, as the real one does.
run(){ bash -c 'eval "$1"
         nftban_config_set_global(){ printf "%s=\"%s\"\n" "$1" "$2" > "$W/etc/nftban.conf.local"; }
         nft_ipc_sync(){ NFTBAN_IPC_SYNC_LAST_EFFECT="$EFF"; NFTBAN_IPC_SYNC_LAST_REASONS="$RSN"; return 0; }
         _nftban_feeds_master_resolve true' _ "$fns" 2>&1; }

echo "=== nft_ipc_sync_feed_sets_applied ==="
chk(){ local want="$1" eff="$2" rsn="$3" got=0
       NFTBAN_IPC_SYNC_LAST_EFFECT="$eff" NFTBAN_IPC_SYNC_LAST_REASONS="$rsn" bash -c 'eval "$1"; nft_ipc_sync_feed_sets_applied' _ "$fns" || got=$?
       [[ "$got" == "$want" ]] && ok "effect=$eff reasons=${rsn:-none} -> rc $want" || no "effect=$eff reasons=$rsn" "rc $got"; }
chk 0 applied ""
chk 0 partial "blacklist_manual_ip_not_verified_converged"
chk 1 partial "blacklist_ipv4_replace_failed"
chk 1 partial "blacklist_manual_ip_x,feeds_refused_oversize"
chk 1 partial "blacklist_ipv6_replace_skipped_ipv4_failed"
chk 1 partial ""
chk 1 failed ""
chk 1 "" ""

echo "=== nftban feeds enable (master switch) ==="
rc=0; out=$(EFF=applied RSN="" run) || rc=$?
[[ $rc -eq 0 && "$out" == *"Applied: master switch enabled"* ]] && ok "applied sync -> Applied, rc 0" || no "applied" "rc=$rc $out"
rc=0; out=$(EFF=partial RSN="blacklist_manual_ip_not_verified_converged" run) || rc=$?
[[ $rc -eq 0 && "$out" == *"Applied: master switch enabled"* ]] && ok "partial for an unrelated reason -> Applied, rc 0" || no "unrelated partial" "rc=$rc $out"
for r in "blacklist_ipv4_replace_failed" "feeds_refused_oversize"; do
  rc=0; out=$(EFF=partial RSN="$r" run) || rc=$?
  [[ $rc -ne 0 && "$out" != *"Applied:"* && "$out" == *"feed sets were NOT applied"*"$r"* ]] \
    && ok "partial ($r) -> NOT applied, rc $rc" || no "partial $r" "rc=$rc $out"
done

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
