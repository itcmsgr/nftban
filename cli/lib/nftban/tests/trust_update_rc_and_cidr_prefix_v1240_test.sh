#!/usr/bin/env bash
# =============================================================================
# NFTBan - trust update-all exit code; canonical CIDR prefixes (v1.240 trust audit D7, D8)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="trust_update_rc_and_cidr_prefix_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-09"
# meta:description="Trust audit D7: `nftban trust update` (all providers) printed 'Summary: 2 updated, 1 failed' and returned 0 (nftban_trust_update_all always returned 0), so callers chaining `trust enable X && trust update` could not see a failure. D8: lib/validation.sh nftban_validate_cidr compared the prefix inside [[ ]], which reads a zero-padded prefix as OCTAL ('/040' -> 32), so non-canonical prefixes such as 198.51.100.0/040 were admitted into a trust whitelist file and later skipped or read differently. Runs the REAL nftban_trust.sh and the REAL lib/validation.sh (no validator stub) under set -Eeuo pipefail with the CLI IFS. Pins: update-all returns non-zero when one provider fails and 0 when all succeed (download/write/apply stubbed, recording); nftban_validate_cidr reads the prefix in base 10 like nft: accepts /0, /24, /32, /024 (=24, as the v1.232 A13 test requires), /00, IPv6 /32, /032 and /128; rejects /040 (=40, admitted before as octal 32), /33 for IPv4, /129 and /0129 for IPv6. Documentation addresses only; in-memory, no network, no nft."
# meta:input="cli/lib/nftban/core/nftban_trust.sh, cli/lib/nftban/lib/validation.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir"
# meta:inventory.files="cli/lib/nftban/core/nftban_trust.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="trust_update_rc_and_cidr_prefix_v1240_test"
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
mkdir -p "$SB/tree/core"; cp -r "$LIB/lib" "$SB/tree/lib"; cp "$LIB/core/nftban_trust.sh" "$SB/tree/core/"

run() { # run <bash snippet> ; module sourced first
    NFTBAN_LIB_DIR="$SB/tree" TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
    NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" SNIP="$1" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        eval "$SNIP"
    ' 2>&1
}

echo "=== trust_update_rc_and_cidr_prefix_v1240 ==="

# D7: one provider fails -> non-zero; all succeed -> 0
out="$(run '
    _trust_is_enabled() { [[ "$1" == CLOUDFLARE || "$1" == FASTLY ]]; }
    _trust_download_provider() { [[ "$1" != FASTLY ]]; }
    _trust_write_whitelist() { return 0; }
    _trust_apply_to_nft() { return 0; }
    rc=0; nftban_trust_update_all >/dev/null || rc=$?; echo "rc=$rc"')"
grep -qx "rc=1" <<<"$out" && ok "update-all with one failed provider returns non-zero" || no "one failed: ${out//$'\n'/|}"

out="$(run '
    _trust_is_enabled() { [[ "$1" == CLOUDFLARE || "$1" == FASTLY ]]; }
    _trust_download_provider() { return 0; }
    _trust_write_whitelist() { return 0; }
    _trust_apply_to_nft() { return 0; }
    rc=0; nftban_trust_update_all >/dev/null || rc=$?; echo "rc=$rc"')"
grep -qx "rc=0" <<<"$out" && ok "update-all with all providers updated returns 0" || no "all ok: ${out//$'\n'/|}"

# D8: canonical prefixes only (real validators)
check_cidr() { # check_cidr <cidr> <expect 0|1>
    local o; o="$(run "rc=0; nftban_validate_cidr '$1' || rc=\$?; echo \"rc=\$rc\"")"
    if grep -qx "rc=$2" <<<"$o"; then ok "validate_cidr $1 -> rc $2"
    else no "validate_cidr $1 expected rc $2: ${o//$'\n'/|}"; fi
}
check_cidr "192.0.2.0/24"      0
check_cidr "192.0.2.0/0"       0
check_cidr "192.0.2.1/32"      0
check_cidr "2001:db8::/32"     0
check_cidr "2001:db8::1/128"   0
check_cidr "198.51.100.0/040"  1
check_cidr "198.51.100.0/024"  0
check_cidr "192.0.2.0/00"      0
check_cidr "2001:db8::/032"    0
check_cidr "2001:db8::/0129"   1
check_cidr "192.0.2.0/33"      1
check_cidr "2001:db8::/129"    1

# Trust audit D11: DigitalOcean CSV rows split by family.
printf '192.0.2.0/24,NL,NL-NH\n2001:db8::/32,NL,NL-NH\n198.51.100.0/24,US,US-NY\n' > "$SB/do.csv"
v4="$(run "_trust_parse_do_csv ipv4 < '$SB/do.csv'")"
v6="$(run "_trust_parse_do_csv ipv6 < '$SB/do.csv'")"
if [[ "$v4" == $'192.0.2.0/24\n198.51.100.0/24' && "$v6" == "2001:db8::/32" ]]; then
    ok "do_csv splits IPv4 (2) and IPv6 (1) rows"
else no "do_csv split: v4=[${v4//$'\n'/,}] v6=[${v6//$'\n'/,}]"; fi

# DigitalOcean has one URL for both families: the IPv6 cache must hold networks, not CSV rows.
for i in {1..12}; do printf '198.51.100.%s/32,US,US-NY\n' "$i"; done >> "$SB/do.csv"
mkdir -p "$SB/cache"
out="$(run "
    curl() { cp '$SB/do.csv' \"\${@: -1}\"; }
    rc=0; _trust_download_provider DIGITALOCEAN >/dev/null || rc=\$?
    echo \"rc=\$rc\"; echo \"v6=\$(cat \"\$(_trust_get_cache_file DIGITALOCEAN ipv6)\")\"")"
if grep -qx "rc=0" <<<"$out" && grep -qx "v6=2001:db8::/32" <<<"$out"; then
    ok "DigitalOcean download: the IPv6 cache holds the network only"
else no "DigitalOcean download: ${out//$'\n'/|}"; fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
