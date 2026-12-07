#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: BotScan first cycle scans a fresh collector spool
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botscan_first_cycle_collector_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 OBS-BOTSCAN-FIRST-CYCLE-HTTPD-LOG-DIR-0700-UNREADABLE: on EL /var/log/httpd is 0700, so the scanner reads those logs only through the collector spool; the first cycle could run on a spool that did not have the log yet. U: the shipped nftban-botscan.service pulls in (Wants=) and orders itself after (After=) nftban-botscan-collector.service, and the collector unit keeps Before= the scanner (no ordering cycle). S: the REAL nftban_botscan_status with the read verdict DEGRADED and no spool.status yet prints 'Waiting for the first collector run', not the install/enable hint; with a spool.status present it keeps the install/enable hint. Helpers that read live host state are stubbed. In-memory unit test; no traffic, no firewall change."
# meta:input="install/systemd/nftban-botscan.service,install/systemd/nftban-botscan-collector.service,cli/lib/nftban/core/nftban_botscan.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,BOTSCAN_SPOOL_STATUS_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botscan_first_cycle_collector_v1240_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$LIBDIR/../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
SCAN="$ROOT/install/systemd/nftban-botscan.service"
COLL="$ROOT/install/systemd/nftban-botscan-collector.service"

echo "=== U. unit ordering ==="
if grep -qE '^Wants=.*nftban-botscan-collector\.service' "$SCAN"; then
    ok "scanner Wants= the collector"
else
    no "scanner does not pull in the collector"
fi
if grep -qE '^After=.*nftban-botscan-collector\.service' "$SCAN"; then
    ok "scanner After= the collector"
else
    no "scanner not ordered after the collector"
fi
if grep -qE '^Before=.*nftban-botscan\.service' "$COLL" && ! grep -qE '^After=.*nftban-botscan\.service' "$COLL"; then
    ok "collector Before= scanner, no reverse After= (no cycle)"
else
    no "collector ordering"
fi

echo "=== S. status before the first collector run ==="
mkdir -p "$W/log" "$W/etc" "$W/data/botscan" "$W/cache"
status() {
    env -i PATH="/usr/bin:/bin" HOME="$W" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" BOTSCAN_SPOOL_STATUS_FILE="$W/data/botscan/spool.status" \
        BOTSCAN_SPOOL_DIR="$W/data/botscan/spool" bash -c '
        source "$1/core/nftban_botscan.sh" >/dev/null 2>&1
        set +e
        declare -F nftban_botscan_status >/dev/null || { echo SOURCE_FAILED; exit 9; }
        nftban_botscan_load_config() { BOTSCAN_ENABLED=true; BOTSCAN_ACTION_MODE=ban; BOTSCAN_PATTERNS_DIR=/nonexistent; }
        systemctl() { echo active; }
        nftban_botscan_shipped_patterns_dir() { echo /nonexistent; }
        nftban_botscan_pattern_files() { :; }
        nftban_botscan_pattern_sidecars() { :; }
        nftban_botscan_duration_truth() { :; }
        nftban_botscan_load_shared_edges() { _BS_EDGE4_NET=(x); _BS_EDGE6_G=(); _BS_EDGE_SOURCES=test; }
        nftban_botscan_find_log() { echo /var/log/httpd/access_log; }
        nftban_botscan_collector_feeding() { return 1; }
        nftban_http_classify_candidates() { _NFTBAN_HTTP_READ_VERDICT=DEGRADED; _NFTBAN_HTTP_COUNT_VALID=0
            _NFTBAN_HTTP_COUNT_NEVER=0; _NFTBAN_HTTP_COUNT_INVALID=0; _NFTBAN_HTTP_READ_COUNT_UNREADABLE=1
            _NFTBAN_HTTP_READ_COUNT_TOTAL=1; return 0; }
        nftban_botscan_status 2>&1' _ "$LIBDIR"
}
out=$(status)
if grep -q "Waiting for the first collector run" <<<"$out" && ! grep -q "install/enable nftban-botscan-collector" <<<"$out"; then
    ok "no spool.status yet -> 'Waiting for the first collector run'"
else
    no "status before first collector run" "$(grep -A2 'Log source' <<<"$out" | tr '\n' ' ')"
fi
printf 'ts=1\nbackpressure=0\nsources=0\nspool_dir=%s\n' "$W/data/botscan/spool" > "$W/data/botscan/spool.status"
out=$(status)
if grep -q "install/enable nftban-botscan-collector" <<<"$out"; then
    ok "spool.status present, still unreadable -> install/enable hint kept"
else
    no "status after a collector run" "$(grep -A2 'Log source' <<<"$out" | tr '\n' ' ')"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
