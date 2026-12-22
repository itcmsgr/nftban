#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (firewall/sync): space-separated pairs under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="firewall_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), firewall/sync. Both libraries run under the CLI IFS=$'\n\t' (no space). R: the REAL _nftban_dsr_producer_coverage composes per-family '<covered> <intended>' pairs (family producer stubbed, in-memory): v4 full + v6 inactive must compose to '1 1', both inactive to '0 0', v4 none to '0 1'; old code read the pair into one variable and composed PARTIAL ('1 2') for every case. V: the REAL nftban_dsr_verify with the same stub returns RECONCILED for full coverage and FAILED for none; old code split the pair into ONE field, failed its strict arity check and returned UNKNOWN for every producer. F: the REAL _nftban_fwd_hostzone_preview lists a host listener (stub listener reader, documentation address 192.0.2.10) that no host row covers; old code skipped every listener and said none. In-memory only; no nft, no traffic, no firewall change."
# meta:input="cli/lib/nftban/lib/derived_state_reconcile.sh,cli/lib/nftban/lib/nftban_forward.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,sort"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,sort"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="firewall_ifs_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="firewall"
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
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT

echo "=== R. _nftban_dsr_producer_coverage composition ==="
cov() { # cov <v4 pair> <v6 pair>
    NFTBAN_LIB_DIR="$LIBDIR" bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/lib/derived_state_reconcile.sh" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
        IFS=$'"'"'\n\t'"'"'
        V4="$1" V6="$2"
        _nftban_dsr_producer_coverage_fam() { [[ "$2" == 4 ]] && echo "$V4" || echo "$V6"; }
        _nftban_dsr_producer_coverage feeds' _ "$1" "$2" 2>/dev/null
}
r=$(cov "5 5" "0 0"); [[ "$r" == "1 1" ]] && ok "v4 full + v6 inactive -> 1 1" || no "v4 full + v6 inactive" "[$r]"
r=$(cov "0 0" "0 0"); [[ "$r" == "0 0" ]] && ok "nothing intended -> 0 0" || no "nothing intended" "[$r]"
r=$(cov "0 5" "3 3"); [[ "$r" == "0 1" ]] && ok "(negative) v4 none -> 0 1 (failed)" || no "v4 none" "[$r]"
r=$(cov "2 5" "3 3"); [[ "$r" == "1 2" ]] && ok "(negative) v4 partial -> 1 2 (partial)" || no "v4 partial" "[$r]"

echo "=== V. nftban_dsr_verify (strict arity of the composed pair) ==="
ver() { # ver <v4 pair> <v6 pair> -> "<state> rc=<rc>"
    NFTBAN_LIB_DIR="$LIBDIR" bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/lib/derived_state_reconcile.sh" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
        IFS=$'"'"'\n\t'"'"'
        V4="$1" V6="$2"
        _nftban_dsr_producer_coverage_fam() { [[ "$2" == 4 ]] && echo "$V4" || echo "$V6"; }
        s=$(nftban_dsr_verify "producer=feeds"$'"'"'\n'"'"'"planned_state=RESTORE"); echo "$s rc=$?"' _ "$1" "$2" 2>/dev/null
}
r=$(ver "5 5" "0 0"); [[ "$r" == "RECONCILED rc=0" ]] && ok "full coverage -> RECONCILED" || no "verify full" "[$r]"
r=$(ver "0 5" "0 0"); [[ "$r" == "FAILED rc=1" ]] && ok "(negative) zero coverage -> FAILED rc 1" || no "verify none" "[$r]"

echo "=== F. _nftban_fwd_hostzone_preview listener list ==="
mkdir -p "$W/core"
cat > "$W/core/nftban_report_port.sh" <<'STUB'
nftban_port_gather_listeners() {
    declare -gA NFTBAN_PORT_BIND_ADDR=([tcp_22_0]="192.0.2.10" [tcp_631_0]="127.0.0.1")
    NFTBAN_PORT_LISTEN_STATE=read
}
STUB
r=$(NFTBAN_LIB_DIR="$W" LIB="$LIBDIR/lib/nftban_forward.sh" bash -c '
    IFS=$'"'"'\n\t'"'"'
    source "$LIB" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
    IFS=$'"'"'\n\t'"'"'
    _nftban_fwd_hostzone_preview br-app0 ""' 2>&1)
[[ "$r" == *"    tcp 22 (bound to 192.0.2.10)"* ]] && ok "uncovered listener tcp 22 listed" || no "listener list" "$(tr '\n' '|' <<<"$r")"
[[ "$r" != *"none (every listener is covered"* && "$r" != *"631"* ]] && ok "no false 'none'; loopback listener left out" || no "none/loopback" "$(tr '\n' '|' <<<"$r")"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
