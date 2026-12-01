#!/usr/bin/env bash
# =============================================================================
# NFTBan - the Zabbix trapper push tells the truth (v1.239 Z1/Z2/Z4)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="zabbix-push-truth-v1239-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="zabbix_push_truth_v1239_test"
# meta:ta.owner="cross-cutting"
# meta:ta.module="exporter"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="Runs the real export_zabbix against a fake transport (shell functions for ncat and timeout capture the packet and return a canned Zabbix reply; no network). Z1 BUG-ZABBIX-PUSH-SUCCESS-IGNORES-FAILED-ITEMS: a reply of success with 'failed: 1' must give rc!=0 and 'Zabbix accepted N, rejected M items'. Z2 BUG-ZABBIX-PUSH-LENGTH-COUNTS-CHARACTERS-NOT-BYTES: under a UTF-8 locale the ZBXD header length must equal the byte length of the body actually sent. Z4 BUG-ZABBIX-PUSH-HOST-AND-CONTROL-CHARS-NOT-JSON-ESCAPED: a host with a double quote and \\x01 must still produce valid JSON carrying that exact host."
# meta:inventory.files="cli/lib/nftban/exporters/nftban_unified_exporter_export.sh"
# meta:inventory.binaries="jq,od"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
EXP="$ROOT/cli/lib/nftban/exporters/nftban_unified_exporter_export.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); printf '  [FAIL] %s%s\n' "$1" "${2:+ — $2}"; }
echo "=== zabbix_push_truth_v1239 ==="
[[ -f "$EXP" ]] || { echo "  FATAL: $EXP missing"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "  FATAL: jq required"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# A UTF-8 locale is the premise of Z2; without one the arm would pass vacuously.
export LC_ALL=C.UTF-8
_probe=$'\xce\xb1'   # one character, two bytes
[[ ${#_probe} -eq 1 ]] || { echo "  FATAL: C.UTF-8 locale unavailable (Z2 arm would be vacuous)"; exit 2; }

# ---- fake transport: no network --------------------------------------------
log_info(){ printf 'INFO %s\n' "$*" >> "$WORK/log"; }
log_warn(){ printf 'WARN %s\n' "$*" >> "$WORK/log"; }
log_debug(){ :; }
ncat(){ :; }                                   # makes `command -v ncat` resolve
timeout(){ cat > "$WORK/pkt"; printf 'ZBXD\x01%s' "$FAKE_REPLY"; }
REPLY_OK='{"response":"success","info":"processed: 1; failed: 0; total: 1; seconds spent: 0.000050"}'

# shellcheck source=/dev/null
source "$EXP"
set +e

export NFTBAN_ZABBIX_ENABLED=true NFTBAN_ZABBIX_SERVER=zbx.invalid NFTBAN_ZABBIX_PORT=10051
export METRICS_CACHE="$WORK/metrics" NFTBAN_CACHE_DIR="$WORK"

run_push(){ # host, metrics-line, reply -> sets RC; packet in $WORK/pkt
    export NFTBAN_ZABBIX_HOSTNAME="$1" FAKE_REPLY="$3"
    printf '%s\n' "$2" > "$METRICS_CACHE"
    : > "$WORK/log"; rm -f "$WORK/pkt"
    ( export_zabbix ); RC=$?
}
body(){ tail -c +14 "$WORK/pkt"; }

echo "--- Z1: success reply with failed > 0 is a partial failure ---"
run_push testhost 'nftban.banned.total 4' \
    '{"response":"success","info":"processed: 2; failed: 1; total: 3; seconds spent: 0.000055"}'
if [[ $RC -ne 0 ]] && grep -q 'Zabbix accepted 2, rejected 1 items' "$WORK/log"; then
    ok "failed: 1 -> rc=$RC, 'Zabbix accepted 2, rejected 1 items'"
else
    bad "failed: 1 reported as success" "rc=$RC log=[$(tr '\n' ' ' < "$WORK/log")]"
fi

echo "--- Z2: ZBXD header length = byte length of the body sent ---"
run_push testhost $'nftban.server.location |STRING|\xce\x91\xce\xb8\xce\xae\xce\xbd\xce\xb1' "$REPLY_OK"
if [[ -s "$WORK/pkt" ]]; then
    read -r b0 b1 b2 b3 < <(od -An -tu1 -j5 -N4 "$WORK/pkt")
    hdr_len=$(( b0 + (b1 << 8) + (b2 << 16) + (b3 << 24) ))
    real_len=$(body | LC_ALL=C wc -c); real_len=${real_len//[[:space:]]/}
    [[ "$hdr_len" -eq "$real_len" ]] && ok "header length $hdr_len = $real_len body bytes" \
        || bad "header length counts characters" "header=$hdr_len body_bytes=$real_len"
else
    bad "no packet captured" "rc=$RC"
fi

echo "--- Z4: host with a quote and \\x01 still yields valid JSON ---"
weird_host=$'ho"st\x01x'
run_push "$weird_host" 'nftban.banned.total 4' "$REPLY_OK"
if [[ -s "$WORK/pkt" ]] && got=$(body | jq -er '.data[0].host' 2>/dev/null) && [[ "$got" == "$weird_host" ]]; then
    ok "valid JSON, host round-trips exactly"
else
    bad "request JSON invalid or host altered" "body=[$( [[ -s "$WORK/pkt" ]] && body | od -An -c | tr '\n' ' ')]"
fi

echo "=== zabbix_push_truth_v1239: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
