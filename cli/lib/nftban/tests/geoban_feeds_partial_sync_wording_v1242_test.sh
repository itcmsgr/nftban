#!/usr/bin/env bash
# =============================================================================
# NFTBan - GeoBan and feed apply never print success for a partial sync (v1.242)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="geoban_feeds_partial_sync_wording_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="v1.242: when a ban source cannot be read the daemon answers the full sync with effect partial and the file name. Drives the real nftban_geoban_apply_to_nftables and nftban_feeds_sync_to_nftables_bash with a stubbed sync: a partial sync prints a warning and no success line; an applied sync prints success as before. Sandbox only; no daemon, no firewall change."
#
# meta:inventory.files="geoban_feeds_partial_sync_wording_v1242_test.sh"
# meta:inventory.binaries="bash,awk"
# meta:inventory.env_vars="NFTBAN_WRITERS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="geoban_feeds_partial_sync_wording_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="geoban"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ok: $1"; }
no(){ FAIL=$((FAIL+1)); echo "  FAIL: $1: $2"; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/geoban.d" "$W/bin"
printf '192.0.2.0/24\n2001:db8::/48\n' > "$W/geoban.d/50-ban-XX.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$W/bin/nft"; chmod 755 "$W/bin/nft"
export PATH="$W/bin:$PATH" NFTBAN_WRITERS_DIR="$W" GEOBAN_FILES_DIR="$W/geoban.d" NFTBAN_FEEDS_LOG="$W/feeds.log"
export NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban"

pick(){ awk -v fn="$1" '$0 ~ "^" fn "\\(\\) \\{" {f=1} f {print} f && /^\}/ {exit}' "$2"; }
eval "$(pick nftban_geoban_apply_to_nftables "$LIB/core/nftban_geoban.sh")"
eval "$(pick nftban_feeds_sync_to_nftables_bash "$LIB/core/nftban_feeds.sh")"
# shellcheck source=/dev/null
[[ ! -r "$LIB/lib/log_append.sh" ]] || source "$LIB/lib/log_append.sh"
declare -F nftban_geoban_apply_to_nftables nftban_feeds_sync_to_nftables_bash >/dev/null || { echo "FAIL: functions not found"; exit 1; }

nftban_info(){ echo "INFO $*"; }; nftban_warn(){ echo "WARN $*"; }
nftban_error(){ echo "ERROR $*"; }; nftban_success(){ echo "SUCCESS $*"; }
nftban_feeds_discover_all(){ :; }
nftban_feeds_log(){ echo "$*"; }
nft_ipc_sync_or_apply(){ # as the real one leaves it
    export NFTBAN_IPC_SYNC_LAST_EFFECT="$EFF" NFTBAN_IPC_SYNC_LAST_REASONS="$RSN"
    [[ "$EFF" != partial ]] || echo "[NFTBan] WARNING: full sync PARTIAL: some requested state was NOT committed ($RSN)"
}

RSN="blacklist_ipv4_source_unreadable (/etc/nftban/geoban.d/50-ban-YY.conf)"
EFF=partial; rc=0; out="$(nftban_geoban_apply_to_nftables)" || rc=$?
[[ "$out" != *SUCCESS* && "$out" != *"ACTIVELY BLOCKING"* && "$out" == *"WARN "*"50-ban-YY.conf"* ]] && ok "geoban: partial is said with the file name, no success" || no "geoban partial" "rc=$rc $out"
rc=0; out="$(nftban_feeds_sync_to_nftables_bash)" || rc=$?
[[ "$out" != *"Sync complete"* && "$out" == *"WARN Sync PARTIAL"* && "$out" == *"50-ban-YY.conf"* ]] && ok "feeds: partial is said, no 'Sync complete'" || no "feeds partial" "rc=$rc $out"

EFF=applied; RSN=""; rc=0; out="$(nftban_geoban_apply_to_nftables)" || rc=$?
[[ $rc -eq 0 && "$out" == *"SUCCESS Added 1 IPv4"*"SUCCESS Added 1 IPv6"*"SUCCESS GeoBan applied"* && "$out" != *"WARN "* ]] && ok "geoban: applied prints success" || no "geoban applied" "rc=$rc $out"
rc=0; out="$(nftban_feeds_sync_to_nftables_bash)" || rc=$?
[[ $rc -eq 0 && "$out" == *"INFO Sync complete"* ]] && ok "feeds: applied prints 'Sync complete'" || no "feeds applied" "rc=$rc $out"

echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
