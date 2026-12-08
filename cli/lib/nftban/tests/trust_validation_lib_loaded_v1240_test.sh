#!/usr/bin/env bash
# =============================================================================
# NFTBan - trust module loads its validators (v1.240 HOLD)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="trust_validation_lib_loaded_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-08"
# meta:description="BUG-TRUST-ENABLE-UPDATE-FAIL-VALIDATION-LIB-NOT-LOADED (owner run on dns1, v1.239.2): `nftban trust enable cloudflare` printed 'nftban_trust.sh: line 424: nftban_validate_cidr: command not found' per range and failed closed with 'no admissible ranges', because core/nftban_trust.sh (since #1410) calls nftban_validate_ip / nftban_validate_ipv4 / nftban_validate_cidr from lib/validation.sh without loading it. Earlier tests stubbed those validators. This test sources the REAL nftban_trust.sh in a child bash under set -Eeuo pipefail with the CLI IFS and NO validator preloaded or stubbed, and calls the REAL _trust_validate_cidr. Pins: a /24 and a /20 IPv4 range and a /32 IPv6 range are accepted (rc 0); a bare host address is accepted; a malformed token is rejected (rc 1); an over-broad /4 IPv4 range is rejected (rc 2); no 'command not found' anywhere. With TRUST_REF_SRC=<previous nftban_trust.sh> the valid-range case must FAIL on that file (negative control). Documentation addresses only; in-memory, no network, no nft, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_trust.sh, cli/lib/nftban/lib/validation.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir"
# meta:inventory.files="cli/lib/nftban/core/nftban_trust.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,TRUST_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="trust_validation_lib_loaded_v1240_test"
# meta:ta.owner="firewall"
# meta:ta.module="trust"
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT

mk_tree() { # mk_tree <dir> <trust src>
    mkdir -p "$1/core"
    cp -r "$LIB/lib" "$1/lib"
    cp "$2" "$1/core/nftban_trust.sh"
}

# check <lib dir> <token> -> prints "rc=<n>" plus any output of the call
check() {
    NFTBAN_LIB_DIR="$1" TOK="$2" \
    TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
    NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        rc=0
        out="$(_trust_validate_cidr "$TOK")" || rc=$?
        echo "rc=$rc"
        [[ -n "$out" ]] && echo "out=$out"
        exit 0
    ' 2>&1
}

expect() { # expect <lib dir> <token> <rc> <label>
    local out; out="$(check "$1" "$2")"
    if grep -qx "rc=$3" <<<"$out" && ! grep -q "command not found" <<<"$out"; then
        ok "$4 (rc $3)"
    else
        no "$4: $(tr '\n' '|' <<<"$out")"
    fi
}

echo "=== trust_validation_lib_loaded_v1240 ==="
mk_tree "$SB/new" "$LIB/core/nftban_trust.sh"
expect "$SB/new" "192.0.2.0/24"     0 "IPv4 /24 range accepted"
expect "$SB/new" "198.51.96.0/20"   0 "IPv4 /20 range accepted"
expect "$SB/new" "2001:db8::/32"    0 "IPv6 /32 range accepted"
expect "$SB/new" "203.0.113.7"      0 "bare host address accepted"
expect "$SB/new" "not-an-address/24" 1 "malformed token rejected"
expect "$SB/new" "192.0.0.0/4"      2 "over-broad IPv4 /4 rejected"

if [[ -n "${TRUST_REF_SRC:-}" ]]; then
    mk_tree "$SB/ref" "$TRUST_REF_SRC"
    out="$(check "$SB/ref" "192.0.2.0/24")"
    if grep -q "command not found" <<<"$out" || ! grep -qx "rc=0" <<<"$out"; then
        ok "negative control: the reference file fails the valid-range case"
    else
        no "negative control did not fail on the reference file: $(tr '\n' '|' <<<"$out")"
    fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
