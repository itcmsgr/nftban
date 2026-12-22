#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 flush feeds: the element list is comma-joined under any IFS
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="flush_feeds_cidr_join_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 (PERF-CMD-FLUSH-CIDR-LIST-JOIN-QUADRATIC). _flush_feeds (cli/cmd_flush.sh, `nftban flush feeds`) built the nft element list as \"\${cidrs[*]}\" then \${list// /, }. \"\${arr[*]}\" joins with the first character of IFS, and cmd_flush.sh runs cmd_init, which sources strict.sh (IFS=\$'\\n\\t'): the CIDRs were joined with NEWLINES, the substitution matched nothing, and nft rejects that file (syntax error, expecting comma or '}'), so a feed with more than one entry of a family was never removed. Under a default IFS the substitution was quadratic (0.99 s at 10000 entries). SOURCES the REAL cmd_flush.sh in a child shell (its own cmd_init/strict.sh, NFTBAN_CONFIG_DIR an empty temp dir) with the IPC apply, the confirmation prompt and the daemon gate replaced by recorders, over a temp feeds dir (documentation addresses: IPv4, IPv4 prefixes, IPv6, comment and blank lines). Asserts the v4 and v6 files are exactly `delete element <table> <set> { a, b, c }` on one line, the counts, a 20000-entry feed inside a time budget (FLUSH_JOIN_BUDGET_MS, default 10000). With FLUSH_JOIN_REF_SRC=<previous cmd_flush.sh> it runs that file the same way and reports its v4 file (newline-joined under strict IFS: the defect). No nft is run; no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_flush.sh, cli/lib/nftban/lib (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions and timings; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,awk"
# meta:inventory.files="cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/lib/cmd_common.sh,cli/lib/nftban/lib/strict.sh"
# meta:inventory.binaries="bash,mktemp,awk"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_RUN_DIR,NFTBAN_WRITERS_DIR,NFTBAN_FEEDS_DIR,FLUSH_JOIN_BUDGET_MS,FLUSH_JOIN_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="flush_feeds_cidr_join_v1240_test"
# meta:ta.owner="blacklist"
# meta:ta.module="blacklist-flush"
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
LIB="$REPO_ROOT/cli/lib/nftban"
SRC="$LIB/cli/cmd_flush.sh"
REF_SRC="${FLUSH_JOIN_REF_SRC:-}"
BUDGET_MS="${FLUSH_JOIN_BUDGET_MS:-10000}"

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

# run_flush <cmd_flush.sh> <feeds dir> <capture dir> : stdout of _flush_feeds;
# each file handed to the IPC apply is copied to <capture dir>/<v4|v6>.
run_flush() {
    local src="$1" feeds="$2" cap="$3"
    mkdir -p "$cap" "$SB/run" "$SB/etc"
    env -i PATH="$PATH" HOME="$SB" \
        NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" \
        NFTBAN_FEEDS_DIR="$feeds" CAP="$cap" SRC_FILE="$src" \
        bash -c '
            set -Eeuo pipefail
            source "$SRC_FILE"
            _confirm_flush() { return 0; }
            _flush_check_daemon() { return 0; }
            _apply_file_via_ipc() {
                case "$1" in *_v4.*) cp "$1" "$CAP/v4" ;; *_v6.*) cp "$1" "$CAP/v6" ;; esac
                return 0
            }
            _flush_feeds true false
        '
}

echo "=== v1.240 flush feeds: nft element list joined with \", \" ==="

mkdir -p "$SB/feeds"
printf '# feed header\n192.0.2.1\n\n198.51.100.0/24\n2001:db8::1\n203.0.113.7\n2001:db8:1::/48\n' > "$SB/feeds/a.list"
printf '192.0.2.200\n' > "$SB/feeds/b.txt"

out="$(run_flush "$SRC" "$SB/feeds" "$SB/cap")" || { no "_flush_feeds returned non-zero"; echo "$out"; }

# find order is filesystem order: compare the element SET, and the exact line shape.
want_v4_elems="192.0.2.1|192.0.2.200|198.51.100.0/24|203.0.113.7"
want_v6_elems="2001:db8:1::/48|2001:db8::1"
check_file() { # check_file <file> <family table> <set> <want sorted elems joined by |> <label>
    local f="$1" tbl="$2" set="$3" want="$4" label="$5" body lines got
    [[ -f "$f" ]] || { no "$label: no file handed to the IPC apply"; return; }
    lines="$(awk 'END{print NR}' "$f")"
    [[ "$lines" == 1 ]] && ok "$label: one line" || no "$label: $lines lines (element list split across lines)"
    body="$(cat "$f")"
    local re="^delete element ${tbl} ${set} \\{ (.*) \\}\$"
    if [[ "$body" =~ $re ]]; then
        local list="${BASH_REMATCH[1]}"
        got="$(printf '%s\n' "$list" | awk 'BEGIN{RS=", "} {sub(/\n$/,""); print}' | LC_ALL=C sort | awk '{printf "%s%s", (NR>1?"|":""), $0}')"
        [[ "$got" == "$want" ]] && ok "$label: elements joined by \", \" ($got)" || no "$label: elements '$got' want '$want'"
    else
        no "$label: not 'delete element $tbl $set { a, b }': $(printf '%q' "$body")"
    fi
}
check_file "$SB/cap/v4" "ip nftban" blacklist_ipv4 "$want_v4_elems" "IPv4 file"
check_file "$SB/cap/v6" "ip6 nftban" blacklist_ipv6 "$want_v6_elems" "IPv6 file"
[[ "$out" == *"IPv4: 4 entries"* && "$out" == *"IPv6: 2 entries"* ]] && ok "counts reported (4 IPv4, 2 IPv6)" \
    || no "counts not reported as 4/2"

if [[ -n "$REF_SRC" ]]; then
    run_flush "$REF_SRC" "$SB/feeds" "$SB/capref" >/dev/null 2>&1 || true
    echo "    reference v4 file: $(printf '%q' "$(cat "$SB/capref/v4" 2>/dev/null)")"
fi

# Size: 20000 IPv4 entries (documentation /24s, repeated: the join does not dedupe).
mkdir -p "$SB/feeds_big"
awk 'BEGIN{n=0; while (n < 20000) { for (p = 0; p < 3 && n < 20000; p++) for (i = 0; i < 256 && n < 20000; i++) { split("192.0.2 198.51.100 203.0.113", b, " "); print b[p+1] "." i; n++ } } }' \
    > "$SB/feeds_big/big.list"
s0=$EPOCHREALTIME
run_flush "$SRC" "$SB/feeds_big" "$SB/capbig" >/dev/null
s1=$EPOCHREALTIME
ms="$(awk -v a="$s0" -v b="$s1" 'BEGIN{printf "%d", (b-a)*1000}')"
n_commas="$(awk -F', ' '{print NF}' "$SB/capbig/v4")"
[[ "$n_commas" == 20000 ]] && ok "20000-entry feed -> 20000 elements in one list" || no "20000-entry feed -> $n_commas fields"
((ms <= BUDGET_MS)) && ok "20000-entry flush feeds path in ${ms} ms (budget ${BUDGET_MS} ms)" \
    || no "20000-entry flush feeds path took ${ms} ms (budget ${BUDGET_MS} ms)"
if [[ -n "$REF_SRC" ]]; then
    s0=$EPOCHREALTIME
    run_flush "$REF_SRC" "$SB/feeds_big" "$SB/capbigref" >/dev/null 2>&1 || true
    s1=$EPOCHREALTIME
    echo "    reference 20000-entry path: $(awk -v a="$s0" -v b="$s1" 'BEGIN{printf "%.3f s", b-a}')"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
