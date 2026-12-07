#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 nftban_nft_probe_set reads the terse set listing
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_probe_set_terse_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 (PERF-NFT-PROBE-SET-FULL-LIST-SETS-WHERE-TERSE-SUFFICES). nftban_nft_probe_set (lib/nft_probe.sh; maintenance via ssh_port_detect x2 per run, 12x on BotGuard enable) answered 'does this set exist' from `nft list sets <family>`, which prints every element of every set (417 KB measured, 0.59 s capture). It now runs `nft -t list sets <family>`: terse leaves out elements only, and the verdict is read from the table and set header lines. Drives the REAL nftban_nft_probe_set under set -Eeuo pipefail and IFS=$'\\n\\t' with a fake nft (via NFTBAN_NFT_BIN) that logs its argv and serves a >= 250 KB element-bearing listing without -t and the same listing without its element lines with -t (documentation addresses only). Asserts: argv is `-t list sets <family>`; verdict and class for a present set (first, last), absent set, name-prefix set, set only in another table of the family, empty output, whitespace output, unrecognisable output and nft rc=1 are the same whether the fake honours -t or ignores it (serves the full listing). With NFT_PROBE_TERSE_REF_SRC=<previous nft_probe.sh> the same cases run through that file (full listing) and must give the same verdicts. No real nft, no firewall change."
# meta:input="cli/lib/nftban/lib/nft_probe.sh, cli/lib/nftban/lib (repo, read-only); temp dir"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,awk,date"
# meta:inventory.files="cli/lib/nftban/lib/nft_probe.sh"
# meta:inventory.binaries="bash,mktemp,awk,date"
# meta:inventory.env_vars="NFTBAN_NFT_BIN,NFTBAN_LIB_DIR,NFT_PROBE_TERSE_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="nft_probe_set_terse_v1240_test"
# meta:ta.owner="core"
# meta:ta.module="nft-probe"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
LIBDIR="$REPO_ROOT/cli/lib/nftban"
SRC="$LIBDIR/lib/nft_probe.sh"
REF_SRC="${NFT_PROBE_TERSE_REF_SRC:-}"

W="$(mktemp -d)"; trap 'rm -rf -- "${W:?}"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

# Element-bearing `nft list sets ip` listing in nft's layout: two tables, the
# nftban table's sets carry wrapped element lines. Documentation addresses only.
gen_full() {
    local s i a
    printf 'table ip filter {\n\tset only_in_filter {\n\t\ttype ipv4_addr\n\t\telements = { 192.0.2.1, 192.0.2.2 }\n\t}\n}\n'
    printf 'table ip nftban {\n'
    printf '\tset blacklist_ipv4_first {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { 192.0.2.9 }\n\t}\n'
    for ((s = 0; s < 40; s++)); do
        printf '\tset fixture_%03d {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { ' "$s"
        for a in 192.0.2 198.51.100 203.0.113; do
            for ((i = 1; i < 255; i++)); do
                printf '%s.%d, ' "$a" "$i"
                (( i % 6 == 0 )) && printf '\n\t\t\t     '
            done
        done
        printf '192.0.2.255 }\n\t}\n'
    done
    printf '\tset http_bot_suspect {\n\t\ttype ipv4_addr\n\t\tsize 65535\n\t\tflags dynamic,timeout\n\t\ttimeout 1h\n'
    printf '\t\telements = { 192.0.2.77 timeout 1h expires 59m58s,\n\t\t\t     198.51.100.77 timeout 1h expires 12m1s }\n\t}\n'
    printf '\tset blacklist_ipv4 {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { 192.0.2.1 }\n\t}\n}\n'
}
gen_full > "$W/full.txt"
# What nft -t prints: the same listing without the elements (start line through its closing brace).
awk '/^[[:space:]]*elements = \{/ {skip=1} !skip {print} skip && /\}[[:space:]]*$/ {skip=0}' "$W/full.txt" > "$W/terse.txt"
fz=$(wc -c < "$W/full.txt"); tz=$(wc -c < "$W/terse.txt")
(( fz >= 250000 && tz < 5000 )) && ok "fixtures: full listing $fz bytes, terse $tz bytes" || no "fixture sizes full=$fz terse=$tz"
printf 'garbage that is not a listing\n' > "$W/garbage.txt"
printf ' \n\t\n' > "$W/ws.txt"
: > "$W/empty.txt"

cat > "$W/nft" <<'EOF'
#!/bin/bash
# fake nft: logs argv; FAKE_NFT_MODE = honour (terse listing on -t) | full (ignores -t) |
# empty | ws | garbage | fail
printf '%s\n' "$*" >> "$FAKE_NFT_DIR/argv.log"
terse=0; for a in "$@"; do [[ "$a" == -t || "$a" == --terse ]] && terse=1; done
case "${FAKE_NFT_MODE:-honour}" in
  empty) exit 0 ;;
  ws) cat "$FAKE_NFT_DIR/ws.txt" ;;
  garbage) cat "$FAKE_NFT_DIR/garbage.txt" ;;
  fail) echo "Error: Could not process rule: Operation not permitted" >&2; exit 1 ;;
  full) cat "$FAKE_NFT_DIR/full.txt" ;;
  *) if ((terse)); then cat "$FAKE_NFT_DIR/terse.txt"; else cat "$FAKE_NFT_DIR/full.txt"; fi ;;
esac
EOF
chmod 0755 "$W/nft"

# probe <nft_probe.sh> <mode> <set> -> "<verdict>|<class>|<rc>"
probe() {
    env NFTBAN_NFT_BIN="$W/nft" FAKE_NFT_DIR="$W" FAKE_NFT_MODE="$2" NFTBAN_LIB_DIR="$LIBDIR" \
        PROBE_LIB="$1" SETNAME="$3" \
        bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
            source "$PROBE_LIB"
            rc=0; nftban_nft_probe_set ip nftban "$SETNAME" test 2>/dev/null || rc=$?
            printf "%s|%s|%s\n" "$NFTBAN_NFT_PROBE_VERDICT" "$NFTBAN_NFT_PROBE_CLASS" "$rc"'
}

echo "=== v1.240 nftban_nft_probe_set: terse listing, same verdicts ==="

: > "$W/argv.log"
probe "$SRC" honour blacklist_ipv4 >/dev/null
argv="$(cat "$W/argv.log")"
[[ "$argv" == "-t list sets ip" ]] && ok "argv is '-t list sets ip'" || no "argv is '$argv' (want '-t list sets ip')"

# case: <mode> <set> <want verdict> <label>
CASES=(
    "honour|blacklist_ipv4|PRESENT|last set of the nftban table"
    "honour|blacklist_ipv4_first|PRESENT|first set of the nftban table"
    "honour|http_bot_suspect|PRESENT|set with timeout elements"
    "honour|no_such_set|ABSENT|absent set"
    "honour|blacklist|ABSENT|name that is only a prefix of a set"
    "honour|only_in_filter|PRESENT|set present only in another table of the family (unchanged rule)"
    "empty|blacklist_ipv4|CANNOT_READ|empty output"
    "ws|blacklist_ipv4|CANNOT_READ|whitespace-only output"
    "garbage|blacklist_ipv4|CANNOT_READ|unrecognisable output"
    "fail|blacklist_ipv4|CANNOT_READ|nft rc=1"
)
for c in "${CASES[@]}"; do
    IFS='|' read -r mode set want label <<<"$c"
    got="$(probe "$SRC" "$mode" "$set")"
    [[ "${got%%|*}" == "$want" ]] && ok "$label: $got" || no "$label: got $got want $want"
    if [[ "$mode" == honour ]]; then
        full="$(probe "$SRC" full "$set")"
        [[ "$full" == "$got" ]] && ok "$label: same answer from the full listing" || no "$label: terse=$got full=$full"
    fi
    if [[ -n "$REF_SRC" ]]; then
        ref="$(probe "$REF_SRC" "$mode" "$set")"
        [[ "$ref" == "$got" ]] && ok "$label: same as reference ($ref)" || no "$label: reference=$ref new=$got"
    fi
done

if [[ -n "$REF_SRC" ]]; then
    for impl in "$REF_SRC" "$SRC"; do
        s0=$EPOCHREALTIME
        for _ in 1 2 3 4 5; do probe "$impl" honour blacklist_ipv4 >/dev/null; done
        s1=$EPOCHREALTIME
        echo "    $(awk -v a="$s0" -v b="$s1" 'BEGIN{printf "%.1f ms", (b-a)*1000/5}') per probe: $impl"
    done
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
