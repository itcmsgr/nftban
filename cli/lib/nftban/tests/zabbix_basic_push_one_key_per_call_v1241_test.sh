#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: zabbix basic push sends one key per zabbix_sender call
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="zabbix-basic-push-one-key-per-call-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="zabbix_basic_push_one_key_per_call_v1241_test"
# meta:ta.owner="metrics"
# meta:ta.module="zabbix"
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
# meta:description="BUG-ZABBIX-BASIC-PUSH-MULTIPLE-KEYS-ONE-SENDER-CALL (v1.241). The _cmd_zabbix_push fallback (unified exporter absent, zabbix_sender present) passed nftban.version AND nftban.active.count as two -k/-o pairs to ONE zabbix_sender call; zabbix_sender takes one key per call, and the push then printed 'Basic metrics pushed' whatever the sender returned. Runs the REAL _cmd_zabbix_push with a stub zabbix_sender that, like the real one, refuses more than one -k (rc 2) and logs each accepted key: both keys are delivered, one call each; an unknown ban count sends only nftban.version; a failing sender -> rc 1 and no success line (negative arm). Run against the previous tree the checks FAIL (negative control). Hermetic; documentation address for the server."
# meta:inventory.files="cli/lib/nftban/cli/cmd_zabbix.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/lib" "$W/bin"
printf '1.2.3\n' > "$W/lib/VERSION"
awk '/^_cmd_zabbix_push\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$LIB_DIR/cli/cmd_zabbix.sh" > "$W/fn.sh"
cat > "$W/bin/zabbix_sender" <<'STUB'
#!/bin/bash
# one -k per call, as zabbix_sender; ZBX_FAIL=1 makes every call fail
[[ "${ZBX_FAIL:-0}" == 1 ]] && exit 2
k=""; v=""; n=0
while [[ $# -gt 0 ]]; do
    case "$1" in -k) n=$((n+1)); k="$2"; shift 2 ;; -o) v="$2"; shift 2 ;; *) shift ;; esac
done
if (( n != 1 )); then echo "zabbix_sender [stub]: option -k specified more than once" >&2; exit 2; fi
echo "$k=$v" >> "$ZBX_LOG"
echo 'sent: 1; skipped: 0; total: 1'
STUB
chmod +x "$W/bin/zabbix_sender"

push() {  # push <ban total or UNKNOWN> [ZBX_FAIL]
    : > "$W/log"
    NFTBAN_LIB_DIR="$W/lib" ZBX_LOG="$W/log" ZBX_FAIL="${2:-0}" BANS="$1" PATH="$W/bin:/usr/bin:/bin" bash -c '
        nftban_nft_ban_entries() { echo "0 0 - $BANS"; }
        nftban_count_sum() { if [[ "$1" == UNKNOWN || "$2" == UNKNOWN ]]; then echo UNKNOWN; else echo $(( $1 + $2 )); fi; }
        nftban_count_is_known() { [[ "$1" =~ ^[0-9]+$ ]]; }
        _zabbix_print_info() { :; }; _zabbix_print_warning() { echo "WARN $*"; }
        _zabbix_print_error() { echo "ERR $*"; }; _zabbix_print_success() { echo "OK $*"; }
        _zabbix_config_get() { case "$1" in NFTBAN_ZABBIX_SERVER) echo 192.0.2.50;; NFTBAN_ZABBIX_ENABLED) echo true;; *) echo "$2";; esac; }
        source "$1"; rc=0; _cmd_zabbix_push || rc=$?; echo "rc=$rc"' _ "$W/fn.sh" 2>&1
}

echo "[1] both keys delivered, one call each"
out=$(push 7)
grep -qx 'nftban.version=1.2.3' "$W/log" && ok "nftban.version delivered" || bad "nftban.version not delivered: $(cat "$W/log") / $out"
grep -qx 'nftban.active.count=14' "$W/log" && ok "nftban.active.count delivered (7 + 7)" || bad "active.count not delivered: $(cat "$W/log")"
[[ "$out" == *"OK Basic metrics pushed"* && "$out" == *"rc=0"* ]] && ok "success reported, rc 0" || bad "result: $out"

echo "[2] unknown ban count: only the version is sent"
out=$(push UNKNOWN)
[[ "$(cat "$W/log")" == 'nftban.version=1.2.3' ]] && ok "only nftban.version sent" || bad "sent: $(cat "$W/log")"
[[ "$out" == *"not sent"* ]] && ok "warning names the unsent count" || bad "no warning: $out"

echo "[3] negative arm: a failing sender is not reported as pushed"
out=$(push 7 1)
[[ "$out" == *"rc=1"* && "$out" != *"OK Basic metrics pushed"* ]] && ok "rc 1, no success line" || bad "failing sender gave: $out"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
