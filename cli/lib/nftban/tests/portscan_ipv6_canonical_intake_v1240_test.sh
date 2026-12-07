#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: PortScan canonicalises IPv6 sources at intake (RFC 5952)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_ipv6_canonical_intake_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 phase E2 1b: the kernel logs an IPv6 SRC= in expanded form and PortScan wrote it verbatim to bans.log / portscan-events.log, so search lost the source and the whitelist.d string compare missed a whitelisted address. C: _nftban_portscan_classic_canon_ip against an RFC 5952 table (expanded, compressed, mixed case, leading zeros, longest zero run, first run on a tie, single zero group kept, ::1, ::, IPv4 untouched, IPv4-mapped dotted and malformed returned unchanged). P: the REAL nftban_portscan_classic_parse_line on kernel lines with an expanded / upper-case SRC returns the compressed form. W: the REAL nftban_portscan_classic_is_whitelisted gate, as the detection loop calls it on the parsed SRC, accepts an address that is in whitelist.d (compressed) but arrives expanded, so it is never tracked or banned; a non-whitelisted v6 address is not accepted. nft is a failing stub (no kernel set). Reserved documentation IPs (2001:db8::/32, 192.0.2.0/24); in-memory unit test; no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan_classic.sh,cli/lib/nftban/lib/nft_schema.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_ipv6_canonical_intake_v1240_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan-classic"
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
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W"/{bin,log,etc/whitelist.d,data,cache}
printf '#!/bin/sh\nexit 1\n' > "$W/bin/nft"; chmod +x "$W/bin/nft"
printf '%s\n' "# admin" "2001:db8:61::11  # office v6" "192.0.2.5" > "$W/etc/whitelist.d/admin.conf"

run() { # run <bash snippet> : REAL classic module in a fresh shell, product strict mode suspended
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" \
        PORTSCAN_CLASSIC_MODULE_LOG="$W/log/ps.log" bash -c '
        source "$1/core/nftban_portscan_classic.sh" >/dev/null 2>&1
        declare -F nftban_is_whitelisted >/dev/null 2>&1 || source "$1/lib/nft_schema.sh" >/dev/null 2>&1
        set +e
        eval "$2"' _ "$LIBDIR" "$1"
}

echo "=== C. RFC 5952 table ==="
declare -a CASES=(
  "2001:0db8:0061:0000:0000:0000:0000:0011|2001:db8:61::11"
  "2001:DB8:61::11|2001:db8:61::11"
  "2001:db8:0:0:1:0:0:1|2001:db8::1:0:0:1"
  "2001:db8:0:1:1:1:1:1|2001:db8:0:1:1:1:1:1"
  "2001:0:0:1:0:0:0:1|2001:0:0:1::1"
  "0000:0000:0000:0000:0000:0000:0000:0001|::1"
  "0:0:0:0:0:0:0:0|::"
  "2001:db8:0:0:0:0:0:0|2001:db8::"
  "fe80::0001|fe80::1"
  "192.0.2.10|192.0.2.10"
  "::FFFF:192.0.2.1|::ffff:192.0.2.1"
  "2001:db8::1::2|2001:db8::1::2"
  "2001:db8:zz::1|2001:db8:zz::1"
)
script='for c in "${CASES[@]}"; do in="${c%%|*}"; _nftban_portscan_classic_canon_ip "$in"; echo "$in|${_PSC_CANON_IP:-<unset>}"; done'
out=$(run "CASES=($(printf '%q ' "${CASES[@]}")); $script")
for c in "${CASES[@]}"; do
    in="${c%%|*}"; want="${c#*|}"
    got=$(grep -F -m1 "$in|" <<<"$out" | sed -n '1s/^[^|]*|//p')
    [[ "$got" == "$want" ]] && ok "$in -> $want" || no "$in" "got [$got] want [$want]"
done

echo "=== P. parse_line returns the canonical SRC ==="
L1='Dec  6 15:30:01 lab kernel: NFTBAN_PORTSCAN:SYN IN=eth0 OUT= SRC=2001:0db8:0061:0000:0000:0000:0000:0011 DST=2001:0db8:0000:0000:0000:0000:0000:0001 LEN=80 PROTO=TCP SPT=40000 DPT=22 SYN'
L2='Dec  6 15:30:02 lab kernel: NFTBAN_PORTSCAN:SYN IN=eth0 OUT= SRC=2001:DB8:0:0:0:0:0:BEEF DST=2001:db8::1 LEN=80 PROTO=TCP SPT=40001 DPT=23 SYN'
pl() { env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
        PORTSCAN_CLASSIC_MODULE_LOG="$W/log/ps.log" L="$1" bash -c 'source "$0/core/nftban_portscan_classic.sh" >/dev/null 2>&1; set +e
        nftban_portscan_classic_parse_line "$L"' "$LIBDIR"; }
p1=$(pl "$L1"); p2=$(pl "$L2")
[[ "$p1" == "2001:db8:61::11|2001:db8::1|22|"* ]] && ok "expanded SRC/DST -> 2001:db8:61::11 / 2001:db8::1" || no "parse expanded" "[$p1]"
[[ "$p2" == "2001:db8::beef|2001:db8::1|23|"* ]] && ok "upper-case SRC -> 2001:db8::beef" || no "parse upper-case" "[$p2]"

echo "=== W. whitelisted v6 arriving expanded is not banned ==="
wl() { env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
        PORTSCAN_CLASSIC_MODULE_LOG="$W/log/ps.log" L="$1" bash -c 'source "$0/core/nftban_portscan_classic.sh" >/dev/null 2>&1
        declare -F nftban_is_whitelisted >/dev/null 2>&1 || source "$0/lib/nft_schema.sh" >/dev/null 2>&1
        set +e
        parsed=$(nftban_portscan_classic_parse_line "$L") || { echo NOPARSE; exit 0; }
        IFS="|" read -r src _ <<<"$parsed"
        if nftban_portscan_classic_is_whitelisted "$src"; then echo "SKIP $src"; else echo "TRACK $src"; fi' "$LIBDIR"; }
r1=$(wl "$L1")
[[ "$r1" == "SKIP 2001:db8:61::11" ]] && ok "whitelist.d 2001:db8:61::11 matches expanded SRC -> skipped (never tracked/banned)" || no "whitelisted expanded v6" "[$r1]"
r2=$(wl "$L2")
[[ "$r2" == "TRACK 2001:db8::beef" ]] && ok "non-whitelisted v6 still tracked" || no "non-whitelisted v6" "[$r2]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
