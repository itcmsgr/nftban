#!/usr/bin/env bash
# =============================================================================
# NFTBan - tunnel scan: the temp-dir RETURN trap does not fire in the caller (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="tunnel_scan_return_trap_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-TUNNEL-SCAN-NO-QUERIES-RETURN-TRAP-UNBOUND-TMPDIR: nftban_tunnel_scan set trap 'rm -rf \"$tmp_dir\"' RETURN on a local; the trap stayed set and fired again when the CALLER returned (_tunnel_cmd_scan), where tmp_dir is unbound -> 'tmp_dir: unbound variable', rc 1, under set -u. Sources the real nftban_tunnel.sh and calls the scan through a caller function under set -Eeuo pipefail, with the DNS source and parser stubbed: (A) no queries in the window, (B) two queries (scored path, --quiet as the unit runs it). Asserts rc 0, no 'unbound variable', the temp dir removed and no RETURN trap left set. Reserved documentation IPs, temp dirs only, no network, no firewall change."
#
# meta:inventory.files="tunnel_scan_return_trap_v1240_test.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_TUNNEL_LOG,NFTBAN_TUNNEL_ENABLED"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="tunnel_scan_return_trap_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="tunnel"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# run <records-file> -> OUT (stdout+stderr), RC
run(){
    OUT=$(env -i PATH="/usr/bin:/bin" HOME="$W" TMPDIR="$W" NFTBAN_LIB_DIR="$LIB" \
        NFTBAN_TUNNEL_LOG="$W/tunnel.log" NFTBAN_TUNNEL_ENABLED=YES NFTBAN_TUNNEL_ALERT_ON_HIGH=NO \
        RECORDS="$1" STATE="$W/state" bash -c '
        set -Eeuo pipefail
        source "$NFTBAN_LIB_DIR/core/nftban_tunnel.sh"
        nftban_tunnel_detect_dns_source(){ TUNNEL_DNS_TYPE=dnsmasq; TUNNEL_DNS_LOG_PATH=/dev/null; return 0; }
        nftban_tunnel_parse_dns_logs(){ cat "$RECORDS"; }
        nftban_tunnel_state_dir(){ echo "$STATE"; }
        mktemp(){ command mktemp -d "$TMPDIR/nftban-tunnel.XXXXXX"; }
        caller_fn(){ nftban_tunnel_scan --quiet; }   # the CLI path: _tunnel_cmd_scan -> scan
        caller_fn
        echo "after-caller"
        trap -p RETURN
    ' 2>&1); RC=$?
}

echo "=== A. no queries in the window ==="
: > "$W/empty.txt"
run "$W/empty.txt"
[[ $RC -eq 0 ]] && ok "rc 0" || no "rc $RC" "$OUT"
[[ "$OUT" != *"unbound variable"* ]] && ok "no 'unbound variable'" || no "unbound variable" "$OUT"
[[ "$OUT" == *"after-caller"* ]] && ok "the caller returned normally" || no "caller did not return" "$OUT"
[[ "$OUT" != *"trap --"* ]] && ok "no RETURN trap left set" || no "RETURN trap still set" "$(grep 'trap --' <<<"$OUT")"

echo "=== B. two queries (scored path) ==="
printf '%s\n' "192.0.2.10|a1b2c3d4e5.example.test|A|NOERROR" "192.0.2.10|f6g7h8i9j0.example.test|A|NXDOMAIN" > "$W/two.txt"
run "$W/two.txt"
[[ $RC -eq 0 ]] && ok "rc 0" || no "rc $RC" "$OUT"
[[ "$OUT" != *"unbound variable"* ]] && ok "no 'unbound variable'" || no "unbound variable" "$OUT"
[[ "$OUT" != *"trap --"* ]] && ok "no RETURN trap left set" || no "RETURN trap still set" "$(grep 'trap --' <<<"$OUT")"
grep -q "Scan complete — 2 queries" "$W/tunnel.log" && ok "scan logged its result" || no "no scan result in the log" "$(cat "$W/tunnel.log" 2>/dev/null)"

left=$(find "$W" -maxdepth 1 -name 'nftban-tunnel.*' | wc -l)
[[ "$left" -eq 0 ]] && ok "temp dirs removed" || no "$left temp dir(s) left"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
