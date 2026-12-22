#!/usr/bin/env bash
# =============================================================================
# NFTBan - CLI code reached from units must not need /tmp (nftband_t) (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftband_t_no_tmp_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-UNIT-RUN-CLI-IN-NFTBAND-T-TMP-AND-CAPS-CLASS (EL9, measured): a unit that runs /usr/sbin/nftban runs the CLI in nftband_t, which may not create files in /tmp. (1) nftban_nft_generation_read fed the >64 KiB table listing to jq through here-strings, which bash spills to a /tmp file: denied, the readback was unreadable and rebuild-recovery reported a good load as UNKNOWN. (2) nftban_stats_top_ips / _top_countries / _timeline used mktemp: denied, they printed nothing and the daily report's JSON export was invalid. G1/G2 lock the class statically (no here-string in the reader, no mktemp in the three producers; the old code fails both). B1-B2 run the real reader on a >128 KiB JSON and text listing (stubbed nft). B3-B6 run the real producers on a fixture ban log (documentation IPs) and require valid JSON."
#
# meta:inventory.files="nftband_t_no_tmp_v1241_test.sh"
# meta:inventory.binaries="bash,jq,awk,sort,head"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_BAN_LOG,NFTBAN_NFT_BIN,STATS_TOP_N,STATS_GEOIP_ENABLED"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="nftband_t_no_tmp_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="atomic-load"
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
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not present"; exit 0; }
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

fn_body() { # fn_body <file> <function>: the function's text, header to the closing brace
    awk -v f="$2" '$0 ~ "^"f"\\(\\) *\\{" {p=1} p {print} p && /^\}/ {exit}' "$1"
}

echo "=== G1. generation reader: no here-string (bash spills > 64 KiB to /tmp) ==="
b=$(fn_body "$LIBDIR/lib/nft_probe.sh" nftban_nft_generation_read | grep -v '^[[:space:]]*#')
if [[ -z "$b" ]]; then no "nftban_nft_generation_read not found"
elif grep -q '<<<' <<<"$b"; then no "here-string in nftban_nft_generation_read" "$(grep -n -m3 '<<<' <<<"$b")"
else ok "no here-string in nftban_nft_generation_read"; fi

echo "=== G2. stats producers: no mktemp ==="
for fn in nftban_stats_top_ips nftban_stats_top_countries nftban_stats_timeline; do
    b=$(fn_body "$LIBDIR/core/nftban_stats_collect.sh" "$fn" | grep -v '^[[:space:]]*#')
    if [[ -z "$b" ]]; then no "$fn not found"
    elif grep -q 'mktemp' <<<"$b"; then no "mktemp in $fn"
    else ok "no mktemp in $fn"; fi
done

# nft stub: a table with 16000 set elements (JSON and text both > 128 KiB; documentation
# addresses repeated: the reader only needs the bulk, not distinct values).
mkdir -p "$W/bin"
cat > "$W/bin/nft" <<'S'
#!/usr/bin/env bash
gen="$(cat "$STUB/gen")"; fl="$(cat "$STUB/flavour")"
case "$*" in
  "-j list table ip nftban")
    { printf '{"nftables":[{"metainfo":{"json_schema_version":1}},{"table":{"family":"ip","name":"nftban","handle":3'
      [[ "$fl" == json ]] && printf ',"comment":"%s"' "$gen"
      printf '}},{"set":{"family":"ip","table":"nftban","name":"bl","type":"ipv4_addr","elem":['
      sep=""; for ((i = 0; i < 16000; i++)); do printf '%s"192.0.2.%d"' "$sep" $((i % 256)); sep=","; done
      printf ']}}]}\n'; } ;;
  "list table ip nftban")
    printf 'table ip nftban {\n'
    printf '\tcomment "%s"\n' "$gen"
    printf '\tset bl {\n\t\ttype ipv4_addr\n\t\telements = { '
    for ((i = 0; i < 16000; i++)); do printf '192.0.2.%d, ' $((i % 256)); done
    printf '}\n\t}\n}\n' ;;
esac
S
chmod 755 "$W/bin/nft"
export STUB="$W" NFTBAN_NFT_BIN="$W/bin/nft"
echo "nftban-gen=1797906607891661218-5183" > "$W/gen"

echo "=== B1-B2. generation reader on a > 128 KiB listing (2x the pipe buffer) ==="
for fl in json text; do
    echo "$fl" > "$W/flavour"
    sz=$(if [[ $fl == json ]]; then "$W/bin/nft" -j list table ip nftban; else "$W/bin/nft" list table ip nftban; fi | wc -c)
    out=$(bash -c 'source "$1/lib/nft_probe.sh" >/dev/null 2>&1; nftban_nft_generation_read ip nftban; echo "rc=$? val=$NFTBAN_NFT_GEN_VALUE src=$NFTBAN_NFT_GEN_SOURCE"' _ "$LIBDIR" 2>&1)
    if [[ "$sz" -gt 131072 &&"$out" == "rc=0 val=nftban-gen=1797906607891661218-5183 src=$fl" ]]; then
        ok "$fl listing of $sz bytes read: $out"
    else
        no "$fl listing ($sz bytes)" "[$out]"
    fi
done

echo "=== B3-B6. stats producers return valid JSON ==="
L="$W/bans.log"
{
    echo "2026-12-20 10:00:00|ssh|login|192.0.2.1|5|BANNED|x"
    echo "2026-12-20 11:00:00|ssh|login|192.0.2.1|5|BANNED|x"
    echo "2026-12-21 12:00:00|ssh|login|192.0.2.2|5|BANNED|x"
} > "$L"
run_collect() {
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_BAN_LOG="$L" STATS_TOP_N=10 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_stats_collect.sh" >/dev/null 2>&1 || { echo "SOURCE-FAILED"; exit 0; }
        nftban-core() { echo "ZZ/Testland"; }
        "$@"' _ "$@" 2>/dev/null
}
out=$(STATS_GEOIP_ENABLED=false run_collect nftban_stats_top_ips 10 1970-01-01 2099-12-31)
jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out" && ok "top_ips is a JSON array: $out" || no "top_ips JSON" "[$out]"
out=$(STATS_GEOIP_ENABLED=true run_collect nftban_stats_top_countries 10 1970-01-01 2099-12-31)
jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out" && ok "top_countries is a JSON array: $out" || no "top_countries JSON" "[$out]"
out=$(STATS_GEOIP_ENABLED=false run_collect nftban_stats_timeline "1970-01-01 00:00:00" "2099-12-31 23:59:59" day)
if [[ "$out" == '[{"timestamp":"2026-12-20","count":2},{"timestamp":"2026-12-21","count":1}]' ]]; then
    ok "timeline per day: $out"
else
    no "timeline" "[$out]"
fi
out=$(NFTBAN_BAN_LOG="$W/empty.log" bash -c ': > "$NFTBAN_BAN_LOG"; source "$1/core/nftban_stats_collect.sh" >/dev/null 2>&1; nftban_stats_timeline "1970-01-01 00:00:00" "2099-12-31 23:59:59" day' _ "$LIBDIR" 2>/dev/null)
[[ "$out" == "[]" ]] && ok "timeline with no bans: []" || no "empty timeline" "[$out]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
