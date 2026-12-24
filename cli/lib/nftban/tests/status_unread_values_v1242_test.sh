#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: a value that could not be read is null or UNKNOWN, never 0 or healthy
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_unread_values_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_unread_values_v1242_test"
# meta:ta.owner="status"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="Owner decision 2026-12-24 (false zeros). Runs the REAL output_json of nftban status, its text rows and the REAL health checks protection and memory_protection against fixture state files and a fake daemon socket: permanent and protected bans, cache_count, source_index_count, memory protection. A: readable values are shown (source_index_count was always 0: the function that asked the daemon does not exist). Z: a real 0 stays 0. U: a broken file, no fresh cache, a wrong or missing answer of the daemon give null in JSON and UNKNOWN in text. S: a stopped service is not contacted through its socket. Sandbox only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/nftban_file_utils.sh,cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

command -v jq >/dev/null && command -v socat >/dev/null || { echo "SKIP: jq or socat missing"; exit 0; }
mkdir -p "$W/etc/conf.d" "$W/data/state" "$W/log" "$W/cache/stats" "$W/run"
printf '#!/bin/sh\necho x >> "%s/asked"; cat > /dev/null; cat "%s/answer"\n' "$W" "$W" > "$W/daemon.sh"; chmod 755 "$W/daemon.sh"
socat "UNIX-LISTEN:$W/run/d.sock,fork" "EXEC:$W/daemon.sh" 2>/dev/null & SP=$!
trap 'kill $SP 2>/dev/null; rm -rf -- "$W"' EXIT
for _ in $(seq 50); do [[ -S "$W/run/d.sock" ]] && break; sleep 0.1; done
# Args: shell text. Runs it with the real libraries in the sandbox.
box() {
    env -i HOME="$W" PATH="$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/data/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_RUN_DIR="$W/run" NFTBAN_DAEMON_SOCKET="$W/run/d.sock" NFTBAN_NO_BANNER=1 ACTIVE="${ACTIVE:-1}" CACHE="${CACHE:-}" \
        timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
# Prints [permanent total, protected, source_index_count, cache_count, active, feeds_skipped, geoban_skipped]
json() {
    box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
        _unit_is_active() { [[ "$ACTIVE" == 1 ]]; }
        nftban_nft_count_set() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }; _nftban_count_rules() { echo 1; }; _nftban_protection_state() { echo PROTECTED; }
        nftban_stats_get_unified() { [[ -n "$CACHE" ]] && echo "$CACHE"; }; nftban_health_check_all() { return 0; }
        output_json' | jq -c '[.health.permanent_bans.total, .health.permanent_bans.protected, .firewall.counts.source_index_count, .firewall.counts.cache_count, (.health.memory_protection | .active, .feeds_skipped, .geoban_skipped)]' 2>&1
}
is() { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want $3, got $2"; }
S="$W/data/state"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=FRESH\nCONFLICTS=\n' > "$S/install_state"   # NFTBan may ask its daemon

echo "=== A: readable ==="
printf '{"bans":{"192.0.2.1":{"protected":true},"192.0.2.2":{"protected":false},"192.0.2.3":{}}}' > "$S/permanent_bans.json"
printf '{"feeds_skipped":true,"geoban_skipped":false,"reason":"r","timestamp":"t"}' > "$S/protection.json"
printf '{"success":true,"data":{"count":7}}\n' > "$W/answer"
CACHE=5; is "A1 all values" "$(json)" '[3,1,7,5,true,true,false]'
echo "=== Z: a real 0 stays 0 ==="
rm -f "$S/permanent_bans.json" "$S/protection.json"; printf '{"success":true,"data":{"count":0}}\n' > "$W/answer"
CACHE=0; is "Z1 no file, 0 answered" "$(json)" '[0,0,0,0,false,false,false]'
printf '{"bans":{}}' > "$S/permanent_bans.json"; is "Z2 empty list" "$(json)" '[0,0,0,0,false,false,false]'
echo "=== U: not readable ==="
printf '{"bans":{"192.0' > "$S/permanent_bans.json"; printf 'garbage' > "$S/protection.json"; printf '{"success":false,"error":"x"}\n' > "$W/answer"
CACHE=""; is "U1 broken files, refused, no cache" "$(json)" '[null,null,null,null,null,null,null]'
: > "$S/permanent_bans.json"; : > "$W/answer"; is "U2 empty file, no answer" "$(json)" '[null,null,null,null,null,null,null]'
echo "=== S: the service is stopped ==="
rm -f "$W/asked"; printf '{"success":true,"data":{"count":7}}\n' > "$W/answer"
ACTIVE=0; is "S1 source_index_count is null" "$(json | jq -c '.[2]')" null; ACTIVE=1
[[ ! -e "$W/asked" ]] && ok "S2 the socket was not contacted (it would start the service)" || bad "S2 the socket was contacted"

echo "=== T: text of status ==="
sed -n '/^    # Memory Protection Status/,/^    # Quick security hardening check/p' "$LIB/cli/cmd_status.sh" > "$W/rows.sh"
[[ -s "$W/rows.sh" ]] || bad "T0 rows not found in cmd_status.sh"
rows() { box "source \"\$NFTBAN_LIB_DIR/lib/nftban_file_utils.sh\"; set -Eeuo pipefail; r() { $(cat "$W/rows.sh")
:; }; r"; }
o="$(rows)"
[[ "$o" == *"Permanent Bans...... UNKNOWN — $S/permanent_bans.json could not be read"* && "$o" == *"Memory Protection... UNKNOWN — $S/protection.json could not be read"* ]] && ok "T1 both rows say UNKNOWN and name the file" || bad "T1 '$o'"
printf '{"bans":{"192.0.2.1":{"protected":true},"192.0.2.2":{}}}' > "$S/permanent_bans.json"; rm -f "$S/protection.json"
o="$(rows)"; [[ "$o" == *"Permanent Bans...... 2 (1 protected)"* && "$o" != *"Memory Protection"* ]] && ok "T2 readable: 2 (1 protected), no protection row" || bad "T2 '$o'"
rm -f "$S/permanent_bans.json"; o="$(rows)"; [[ "$o" != *"Permanent Bans"* ]] && ok "T3 no permanent ban: no row, as before" || bad "T3 '$o'"

echo "=== H: health checks ==="
health() {
    box 'source "$NFTBAN_LIB_DIR/core/nftban_health.sh"; set +e +u; trap - ERR
        declare -gA NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=(); NFTBAN_RUN_DIR=/nonexistent
        nftban_health_check_protection; nftban_health_check_memory_protection
        echo "R=${NFTBAN_HEALTH_RESULTS[protection]}"; echo "${NFTBAN_HEALTH_ISSUES[protection]}"; echo "${NFTBAN_HEALTH_ISSUES[memory_protection]}"'
}
o="$(health)"; [[ "$o" == *"R=0"* && "$o" == *"Total=0, Protected=0, Evictable=0"* ]] && ok "H1 nothing recorded: OK and real zeros" || bad "H1 '$o'"
printf 'garbage' > "$S/permanent_bans.json"; printf 'garbage' > "$S/protection.json"; o="$(health)"
[[ "$o" == *"R=6"* && "$o" == *"Protection State: UNKNOWN"* && "$o" == *"Total=UNKNOWN, Protected=UNKNOWN, Evictable=UNKNOWN"* ]] && ok "H2 broken files: UNKNOWN" || bad "H2 '$o'"
printf '{"feeds_skipped":true}' > "$S/protection.json"; o="$(health)"; [[ "$o" == *"R=1"* && "$o" == *"Feeds skipped"* ]] && ok "H3 feeds skipped: WARNING, as before" || bad "H3 '$o'"
echo "=== status_unread_values_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
