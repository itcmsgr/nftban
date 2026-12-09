#!/usr/bin/env bash
# =============================================================================
# NFTBan - trust plain-list parser: every range counted (v1.240 trust audit D1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="trust_plain_parser_count_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-09"
# meta:description="Trust audit D1 (Rocky 9, main 64d7cc251): `nftban trust enable cloudflare` reported 'IPv4 ranges: 14 / IPv6 ranges: 6' while the cache and the kernel held 15 and 7, because cloudflare.com/ips-v4|v6 end without a trailing newline and _trust_parse_plain was a bare `cat`, so every `wc -l` count (the minimum-ranges check at download, status, stats, list) was one short. Sources the REAL nftban_trust.sh under set -Eeuo pipefail with the CLI IFS and runs the REAL _trust_parse_plain. Pins: a list without a trailing newline gives one line per range and wc -l equals the range count; CRLF line ends are stripped; blank and whitespace-only lines are dropped; the ranges are unchanged. With TRUST_REF_SRC=<previous nftban_trust.sh> the no-trailing-newline case must undercount (negative control). Documentation addresses only; in-memory, no network, no nft."
# meta:input="cli/lib/nftban/core/nftban_trust.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir,awk,wc"
# meta:inventory.files="cli/lib/nftban/core/nftban_trust.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir,awk,wc"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,TRUST_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="trust_plain_parser_count_v1240_test"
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

mk_tree() { mkdir -p "$1/core"; cp -r "$LIB/lib" "$1/lib"; cp "$2" "$1/core/nftban_trust.sh"; }

# parse <lib dir> <input file> -> parsed output on stdout
parse() {
    NFTBAN_LIB_DIR="$1" IN="$2" \
    TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
    NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        _trust_parse_plain < "$IN"
    ' 2>&1
}

echo "=== trust_plain_parser_count_v1240 ==="
mk_tree "$SB/new" "$LIB/core/nftban_trust.sh"

# 3 ranges, no trailing newline (like cloudflare.com/ips-v4)
printf '192.0.2.0/24\n198.51.100.0/24\n203.0.113.0/24' > "$SB/no_nl.txt"
parse "$SB/new" "$SB/no_nl.txt" > "$SB/out1"
n=$(wc -l < "$SB/out1")
if [[ "$n" -eq 3 ]] && diff -q <(printf '192.0.2.0/24\n198.51.100.0/24\n203.0.113.0/24\n') "$SB/out1" >/dev/null; then
    ok "no trailing newline: 3 ranges, wc -l = 3, ranges unchanged"
else no "no trailing newline: wc -l=$n, output: $(tr '\n' '|' < "$SB/out1")"; fi

# CRLF, blank and whitespace-only lines, IPv6
printf '2001:db8::/32\r\n\r\n   \n2001:db8:1::/48\r\n' > "$SB/crlf.txt"
parse "$SB/new" "$SB/crlf.txt" > "$SB/out2"
if diff -q <(printf '2001:db8::/32\n2001:db8:1::/48\n') "$SB/out2" >/dev/null; then
    ok "CRLF stripped, blank/whitespace lines dropped (2 IPv6 ranges)"
else od_out="$(od -c "$SB/out2")"; no "CRLF/blank case: ${od_out//$'\n'/ }"; fi

# already newline-terminated input is unchanged
printf '192.0.2.0/24\n' > "$SB/nl.txt"
parse "$SB/new" "$SB/nl.txt" > "$SB/out3"
if diff -q "$SB/nl.txt" "$SB/out3" >/dev/null; then ok "newline-terminated input unchanged"
else no "newline-terminated input changed: $(tr '\n' '|' < "$SB/out3")"; fi

# Trust audit D2: Azure is refused as not available, before any download or write.
az="$(NFTBAN_LIB_DIR="$SB/new" TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
      NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        _trust_download_provider() { echo "DOWNLOAD CALLED"; return 0; }
        rc=0; nftban_trust_enable azure || rc=$?; echo "rc=$rc"
    ' 2>&1)"
if grep -qx "rc=1" <<<"$az" && grep -q "not available in this version" <<<"$az" \
   && ! grep -q "DOWNLOAD CALLED" <<<"$az" && [[ ! -e "$SB/etc/whitelist.d/30-trust-azure.conf" ]]; then
    ok "azure enable refused as not available; no download, no whitelist file"
else no "azure case: ${az//$'\n'/|}"; fi

# Trust audit D3: DigitalOcean uses the final https://www. URL (no redirect to follow).
if grep -q '^TRUST_PROVIDERS\[DIGITALOCEAN_IPV4_URL\]="https://www\.digitalocean\.com/geo/google\.csv"$' "$LIB/core/nftban_trust.sh"; then
    ok "digitalocean URL is the final www URL"
else no "digitalocean URL is not the www URL"; fi

# Trust audit D4: `trust update <P>` applies to the kernel, like enable and update-all.
up="$(NFTBAN_LIB_DIR="$SB/new" TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
      NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        _trust_is_enabled() { return 0; }
        _trust_download_provider() { return 0; }
        _trust_write_whitelist() { return 0; }
        _trust_apply_to_nft() { echo "APPLY $1"; return 0; }
        rc=0; nftban_trust_update cloudflare || rc=$?; echo "rc=$rc"
    ' 2>&1)"
if grep -qx "rc=0" <<<"$up" && grep -qx "APPLY CLOUDFLARE" <<<"$up"; then
    ok "trust update applies the provider to the kernel (apply called once)"
else no "update/apply case: ${up//$'\n'/|}"; fi

# Trust audit D6: an unreadable cache counts as 0 and never aborts the caller (non-root operator).
printf '192.0.2.0/24\n198.51.100.0/24\n' > "$SB/cache_readable.txt"
printf '192.0.2.0/24\n' > "$SB/cache_unreadable.txt"; chmod 000 "$SB/cache_unreadable.txt"
cnt="$(NFTBAN_LIB_DIR="$SB/new" TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
      NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" A="$SB/cache_readable.txt" B="$SB/cache_unreadable.txt" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        total=0
        total=$((total + $(_trust_count_ranges "$A")))
        total=$((total + $(_trust_count_ranges "$B")))
        echo "total=$total"
    ' 2>&1)"
chmod 600 "$SB/cache_unreadable.txt"
if [[ "$(id -u)" -eq 0 ]]; then
    # root reads mode-000 files; only check the readable count and no abort
    grep -qE "^total=(3|2)$" <<<"$cnt" && ok "count helper (root): no abort" || no "count helper (root): ${cnt//$'\n'/|}"
elif grep -qx "total=2" <<<"$cnt"; then
    ok "unreadable cache counts 0, readable 2, no abort (non-root)"
else no "count helper: ${cnt//$'\n'/|}"; fi

if [[ -n "${TRUST_REF_SRC:-}" ]]; then
    mk_tree "$SB/ref" "$TRUST_REF_SRC"
    parse "$SB/ref" "$SB/no_nl.txt" > "$SB/outr"
    nr=$(wc -l < "$SB/outr")
    if [[ "$nr" -eq 2 ]]; then ok "negative control: the reference parser undercounts (wc -l = 2 for 3 ranges)"
    else no "negative control did not undercount (wc -l = $nr)"; fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
