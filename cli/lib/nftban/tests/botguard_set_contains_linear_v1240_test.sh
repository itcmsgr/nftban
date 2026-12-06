#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 BotGuard set membership: linear in the dump, same answers
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botguard_set_contains_linear_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 (PERF-BOTGUARD-SET-CONTAINS-IP-QUADRATIC). _botguard_set_contains_ip (cli/cmd_botguard.sh, used by `nftban botguard test <ip>`) cut the elements block with ${body%%\}*} and walked it with ${rest#*,} per element; each step rescans or copies the remaining text, so an absent address took 0.72 s at 768 elements and 10.3 s at 3072 (http_bot_suspect is size 65535). Extracts the REAL function from cmd_botguard.sh and runs it in a child shell with the production options (set -Eeuo pipefail, IFS=$'\\n\\t'). Asserts: exact-element membership on nft-shaped dumps (first/middle/last element, timeout/expires metadata, interval and prefix elements compared literally, substring 192.0.2.1 vs 192.0.2.12 absent, regex needle '.*' absent, metadata word 'timeout' absent, empty needle, no elements block); the caller's IFS and noglob option unchanged after the call; an absent lookup on a 20000-element dump inside a time budget (BOTGUARD_CONTAINS_BUDGET_MS, default 10000; the previous form does not finish in it). With BOTGUARD_CONTAINS_REF_SRC=<previous cmd_botguard.sh> it also runs that file's function on every case (and on 768/3072-element dumps with present and absent needles) and requires the same return code. Documentation addresses only; in-memory, no nft, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_botguard.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions and timings; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_botguard.sh"
# meta:inventory.binaries="bash,awk,mktemp"
# meta:inventory.env_vars="BOTGUARD_CONTAINS_BUDGET_MS,BOTGUARD_CONTAINS_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botguard_set_contains_linear_v1240_test"
# meta:ta.owner="botguard"
# meta:ta.module="botguard-cli"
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
SRC="$REPO_ROOT/cli/lib/nftban/cli/cmd_botguard.sh"
REF_SRC="${BOTGUARD_CONTAINS_REF_SRC:-}"
BUDGET_MS="${BOTGUARD_CONTAINS_BUDGET_MS:-10000}"

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

extract() { # extract <cmd_botguard.sh> <out>
    awk '/^_botguard_set_contains_ip\(\) \{/{c=1} c{print} c&&/^}$/{exit}' "$1" > "$2"
    [[ -s "$2" ]]
}
extract "$SRC" "$SB/new.sh" || { echo "[FAIL] _botguard_set_contains_ip not found in $SRC"; exit 1; }
HAVE_REF=0
if [[ -n "$REF_SRC" ]]; then
    extract "$REF_SRC" "$SB/ref.sh" && HAVE_REF=1 || { no "reference function not found in $REF_SRC"; }
fi

# dump <file> <ip>... : `nft list set` shape, one element per line, timeout metadata
dump() {
    local f="$1"; shift
    {
        printf 'table ip nftban {\n\tset http_bot_suspect {\n\t\ttype ipv4_addr\n'
        printf '\t\tsize 65535\n\t\tflags dynamic,timeout\n\t\ttimeout 1h\n\t\telements = { '
        local first=1 e
        for e in "$@"; do
            ((first)) || printf ',\n\t\t\t     '
            printf '%s' "$e"; first=0
        done
        printf ' }\n\t}\n}\n'
    } > "$f"
}

# ask <impl.sh> <dumpfile> <needle> : rc of the function in a production-shaped shell.
# Prints the rc, then "opts=<$- has f?> ifs=<IFS unchanged?>" checked after the call.
ask() {
    bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$1"
        out="$(cat "$2")"
        rc=0; _botguard_set_contains_ip "$out" "$3" || rc=$?
        f=no; [[ $- == *f* ]] && f=yes
        i=changed; [[ "$IFS" == $'"'"'\n\t'"'"' ]] && i=same
        printf "%s %s %s\n" "$rc" "$f" "$i"
    ' _ "$@"
}

echo "=== v1.240 _botguard_set_contains_ip: exact membership, linear ==="

dump "$SB/small" 192.0.2.1 "192.0.2.12 timeout 1h expires 59m58s" "198.51.100.0/24" \
    "203.0.113.10-203.0.113.20" "192.0.2.99 expires 3s"
printf 'table ip nftban {\n\tset http_bot_suspect {\n\t\ttype ipv4_addr\n\t}\n}\n' > "$SB/empty"
printf 'table ip nftban {\n\tset http_bot_suspect {\n\t\ttype ipv4_addr\n\t\telements = { 192.0.2.7 }\n\t}\n}\n' > "$SB/one"

# case: <dump> <needle> <expected rc> <label>
CASES=(
    "small|192.0.2.1|0|first element"
    "small|192.0.2.12|0|element with timeout/expires metadata"
    "small|192.0.2.99|0|last element"
    "small|198.51.100.0/24|0|prefix element, literal text"
    "small|203.0.113.10-203.0.113.20|0|interval element, literal text"
    "small|198.51.100.7|1|address inside a prefix is not a member (membership, not containment)"
    "small|192.0.2.2|1|absent address"
    "small|192.0.2.1 |1|needle with a trailing space"
    "small|.*|1|regex needle is compared, not interpreted"
    "small|192.0.2.|1|substring of an element"
    "small|timeout|1|metadata word is not an element"
    "small|*|1|glob needle is compared, not expanded"
    "small||1|empty needle"
    "empty|192.0.2.1|1|no elements block"
    "one|192.0.2.7|0|single element"
)
for c in "${CASES[@]}"; do
    IFS='|' read -r d needle want label <<<"$c"
    got="$(ask "$SB/new.sh" "$SB/$d" "$needle")"
    IFS=' ' read -r rc fopt ifs <<<"$got"
    if [[ "$rc" == "$want" ]]; then ok "$label (rc=$rc)"; else no "$label (want rc=$want, got $rc)"; fi
    if [[ "$fopt" == no && "$ifs" == same ]]; then :; else no "$label: caller shell changed (noglob=$fopt IFS=$ifs)"; fi
    if ((HAVE_REF)); then
        ref="$(ask "$SB/ref.sh" "$SB/$d" "$needle")"; ref="${ref%% *}"
        [[ "$ref" == "$rc" ]] && ok "parity with reference: $label" || no "parity with reference: $label (ref=$ref new=$rc)"
    fi
done

# Large dumps: IPv6 documentation addresses (enough distinct values).
gen_v6() { # gen_v6 <n> -> elements on stdout, one per line
    local n="$1" i
    for ((i = 1; i <= n; i++)); do printf '2001:db8::%x timeout 1h expires 59m\n' "$i"; done
}
big_dump() { # big_dump <n> <file>
    local -a els=()
    mapfile -t els < <(gen_v6 "$1")
    dump "$2" "${els[@]}"
}

if ((HAVE_REF)); then
    for n in 768 3072; do
        big_dump "$n" "$SB/d$n"
        for needle in 2001:db8::1 "2001:db8::$(printf '%x' $((n / 2)))" "2001:db8::$(printf '%x' "$n")" 2001:db8::ffff:1 2001:db8::1:0; do
            s0=$EPOCHREALTIME
            a="$(ask "$SB/new.sh" "$SB/d$n" "$needle")"; a="${a%% *}"
            s1=$EPOCHREALTIME
            b="$(ask "$SB/ref.sh" "$SB/d$n" "$needle")"; b="${b%% *}"
            s2=$EPOCHREALTIME
            [[ "$a" == "$b" ]] && ok "parity n=$n needle=$needle (rc=$a)" || no "parity n=$n needle=$needle (ref=$b new=$a)"
            echo "    n=$n needle=$needle: new $(awk -v a="$s0" -v b="$s1" 'BEGIN{printf "%.3f s", b-a}'), reference $(awk -v a="$s1" -v b="$s2" 'BEGIN{printf "%.3f s", b-a}')"
        done
    done
fi

N=20000
big_dump "$N" "$SB/dbig"
echo "    dump: $N elements, $(wc -c < "$SB/dbig") bytes"
s0=$EPOCHREALTIME
got="$(ask "$SB/new.sh" "$SB/dbig" 2001:db8::ffff:1)"; got="${got%% *}"
s1=$EPOCHREALTIME
ms="$(awk -v a="$s0" -v b="$s1" 'BEGIN{printf "%d", (b-a)*1000}')"
[[ "$got" == 1 ]] && ok "absent needle on $N elements -> rc=1" || no "absent needle on $N elements (got rc=$got)"
((ms <= BUDGET_MS)) && ok "absent lookup on $N elements in ${ms} ms (budget ${BUDGET_MS} ms)" \
    || no "absent lookup on $N elements took ${ms} ms (budget ${BUDGET_MS} ms)"
got="$(ask "$SB/new.sh" "$SB/dbig" "2001:db8::$(printf '%x' "$N")")"; got="${got%% *}"
[[ "$got" == 0 ]] && ok "last of $N elements -> rc=0" || no "last of $N elements (got rc=$got)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
