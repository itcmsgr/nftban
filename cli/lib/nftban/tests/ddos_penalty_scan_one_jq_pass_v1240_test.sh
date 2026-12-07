#!/usr/bin/env bash
# =============================================================================
# NFTBan - DDoS penalty ladder: one jq pass for the strikes (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ddos_penalty_scan_one_jq_pass_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="PERF-DDOS-PENALTY-JQ-PER-OFFENDER-QUADRATIC: the real nftban_ddos_penalty_scan (sourced from the shipped core file, run under the maintenance shell options set -Eeuo pipefail + IFS=newline-tab) must produce the same strikes state file and the same penalty-set promotions (order, set, timeout) as the per-offender algorithm, and must finish 1,500 offenders within a bounded time. nft, the IPC add and date are shell-function stubs; documentation IPs only; no host/nft/daemon change. NFTBAN_TEST_DDOS_ORACLE_FILE=<pre-v1.240 nftban_ddos_classic.sh> adds a whole-function byte parity arm."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,timeout"
# meta:inventory.files="cli/lib/nftban/core/nftban_ddos_classic.sh"
# meta:inventory.binaries="bash,jq,timeout,grep,sort"
# meta:inventory.env_vars="NFTBAN_TEST_DDOS_BOUND_S,NFTBAN_TEST_DDOS_ORACLE_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ddos_penalty_scan_one_jq_pass_v1240_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos-penalty-ladder"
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
DDOS="${NFTBAN_TEST_DDOS_FILE:-$REPO_ROOT/cli/lib/nftban/core/nftban_ddos_classic.sh}"
ORACLE="${NFTBAN_TEST_DDOS_ORACLE_FILE:-}"
# Measured on lab4 (2 vCPU): one pass handles 1,500 offenders in well under 1 s;
# the per-offender form needs ~35 s (9.5 s at 768). 15 s keeps >= 5x headroom.
BOUND_S="${NFTBAN_TEST_DDOS_BOUND_S:-15}"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
[[ -f "$DDOS" ]] || { echo "FATAL: $DDOS not found" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
NOW=1800000000

# run_scan <ddos-file> <scenario-dir> — run the REAL nftban_ddos_penalty_scan in a
# child shell with the maintenance options. Scenario dir holds: meter4, meter6,
# whitelist (one IP per line), state.in (optional), env (optional, sourced).
# Leaves: state/ddos_penalty_strikes.json, ipc.log (one add per line), scan.log.
run_scan() {
    local file="$1" sc="$2"
    rm -rf "$sc/out"; mkdir -p "$sc/out/state" "$sc/out/log"
    [[ -f "$sc/state.in" ]] && cp "$sc/state.in" "$sc/out/state/ddos_penalty_strikes.json"
    : > "$sc/out/ipc.log"
    bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        file="$1" sc="$2" _fixed_now="$3"
        export NFTBAN_LIB_DIR="$4" NFTBAN_CONFIG_DIR="$sc/out/etc" NFTBAN_DATA_DIR="$sc/out"
        export NFTBAN_LOG_DIR="$sc/out/log" DDOS_CLASSIC_LOG_FILE="$sc/out/log/ddos-classic.log"
        # shellcheck source=/dev/null
        [[ -f "$sc/env" ]] && source "$sc/env"
        # shellcheck source=/dev/null
        source "$file"
        declare -A WL=(); while IFS= read -r _w; do [[ -n "$_w" ]] && WL[$_w]=1; done < "$sc/whitelist"
        # v1.240 (ddos-ladder): the scan reads the ladder input through
        # `nft -j list set … ddos_syn_offenders[6]`; the same scenario addresses
        # are served as nft JSON elements (timeout-set object form).
        _ladder_json() {
            { grep -oE "[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|[0-9a-fA-F:]+:[0-9a-fA-F:]+" "$1" || true; } \
                | { grep -vx "::" || true; } \
                | jq -R -s -c "split(\"\n\") | map(select(length > 0)) | {nftables: [{metainfo: {}}, {set: {name: \"ddos_syn_offenders\", elem: map({elem: {val: ., expires: 299}})}}]}"
        }
        nft() {
            local a; printf -v a "%s " "$@"; a="${a% }"
            case "$a" in
                "-j list set ip nftban ddos_limit_10s") echo "{\"nftables\": [{\"set\": {\"name\": \"ddos_limit_10s\"}}]}"; return 0 ;;
                "-j list set ip nftban ddos_syn_offenders") _ladder_json "$sc/meter4"; return 0 ;;
                "-j list set ip6 nftban ddos_syn_offenders6") _ladder_json "$sc/meter6"; return 0 ;;
                "list set ip nftban ddos_limit_10s") return 0 ;;
                "list meter ip nftban ddos_syn_flood") cat "$sc/meter4"; return 0 ;;
                "list meter ip6 nftban ddos_syn_flood6") cat "$sc/meter6"; return 0 ;;
                "get element ip nftban whitelist_ipv4 "*|"get element ip6 nftban whitelist_ipv6 "*)
                    local ip="${a##*\{ }"; ip="${ip% \}}"
                    [[ -n "${WL[$ip]:-}" ]] && return 0; return 1 ;;
            esac
            echo "UNEXPECTED nft $a" >> "$sc/out/ipc.log"; return 1
        }
        nft_ipc_add_element() { printf "%s|%s|%s|%s\n" "$1" "$2" "$3" "$4" >> "$sc/out/ipc.log"; }
        date() { if [[ "${1:-}" == "+%s" ]]; then echo "$_fixed_now"; else command date "$@"; fi; }
        nftban_ddos_penalty_scan
    ' _ "$file" "$sc" "$NOW" "$REPO_ROOT/cli/lib/nftban"
    sed -E 's/^\[[^]]*\] *//' "$sc/out/log/ddos-classic.log" 2>/dev/null > "$sc/out/scan.log" || : > "$sc/out/scan.log"
}

# oracle <scenario-dir> — the per-offender algorithm (two jq runs per offender,
# verbatim from origin/main 9544de95 :1489-1493) + the unchanged prune and ladder.
# Writes oracle.json and oracle.ipc.
oracle() {
    local sc="$1" s="{}" ip cur thr="${ESC:-3}" t sfx
    [[ -f "$sc/state.in" ]] && jq empty "$sc/state.in" 2>/dev/null && s=$(cat "$sc/state.in")
    : > "$sc/oracle.ipc"
    for ip in $( { grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$sc/meter4" | sort -u; \
                   grep -oE '[0-9a-fA-F:]+:[0-9a-fA-F:]+' "$sc/meter6" | grep -v '^::$' | sort -u; } || true); do
        grep -qxF -- "$ip" "$sc/whitelist" && continue
        cur=$(echo "$s" | jq -r --arg ip "$ip" '.[$ip].strikes // 0') 2>/dev/null || cur=0
        cur=$((cur + 1))
        s=$(echo "$s" | jq --arg ip "$ip" --argjson s "$cur" --argjson t "$NOW" \
            '.[$ip] = {"strikes": $s, "last_seen": $t}') 2>/dev/null || continue
        [[ "$ip" =~ : ]] && { t="ip6 nftban"; sfx=6; } || { t="ip nftban"; sfx=""; }
        if   (( cur >= thr * 4 )); then echo "$t|ddos_ban_1h$sfx|$ip|3600"
        elif (( cur >= thr * 3 )); then echo "$t|ddos_drop_5m$sfx|$ip|300"
        elif (( cur >= thr * 2 )); then echo "$t|ddos_limit_5m$sfx|$ip|300"
        elif (( cur >= thr ));     then echo "$t|ddos_limit_10s$sfx|$ip|10"
        fi >> "$sc/oracle.ipc"
    done
    s=$(echo "$s" | jq --argjson cutoff $((NOW - 7200)) \
        'to_entries | map(select(.value.last_seen > $cutoff)) | from_entries' 2>/dev/null) || true
    echo "$s" > "$sc/oracle.json"
}

# scenario <name> <n_v4> <n_v6> — meters with documentation IPs; every 7th IP is
# whitelisted; the seeded state gives a spread of prior strikes (incl. a stale
# entry that the prune must drop and an IP not in the meter that it must keep).
scenario() {
    local sc="$WORK/$1" n4="$2" n6="$3" i ip
    local -a nets=(192.0.2 198.51.100 203.0.113) ips=()
    mkdir -p "$sc"
    for (( i = 0; i < n4; i++ )); do ips+=("${nets[i / 254 % 3]}.$(( i % 254 + 1 ))"); done
    for (( i = 0; i < n6; i++ )); do printf -v ip '2001:db8:%x::%x' $(( i / 4096 )) $(( i % 4096 + 1 )); ips+=("$ip"); done
    {
        printf 'table ip nftban {\n\tmeter ddos_syn_flood {\n\t\ttype ipv4_addr\n\t\tsize 65535\n\t\telements = { '
        for ip in "${ips[@]}"; do [[ "$ip" =~ : ]] || printf '%s limit rate over 100/second burst 200 packets,\n\t\t\t     ' "$ip"; done
        printf '}\n\t}\n}\n'
    } > "$sc/meter4"
    {
        printf 'table ip6 nftban {\n\tmeter ddos_syn_flood6 {\n\t\ttype ipv6_addr\n\t\tsize 65535\n\t\telements = { '
        for ip in "${ips[@]}"; do [[ "$ip" =~ : ]] && printf '%s limit rate over 100/second burst 200 packets,\n\t\t\t     ' "$ip"; done
        printf '}\n\t}\n}\n'
    } > "$sc/meter6"
    : > "$sc/whitelist"
    for (( i = 0; i < ${#ips[@]}; i += 7 )); do echo "${ips[i]}" >> "$sc/whitelist"; done
    {
        printf '{'
        printf '"203.0.113.250":{"strikes":5,"last_seen":%d},' $(( NOW - 9000 ))
        printf '"198.51.100.254":{"strikes":2,"last_seen":%d}' $(( NOW - 60 ))
        for (( i = 0; i < ${#ips[@]}; i += 2 )); do
            printf ',"%s":{"strikes":%d,"last_seen":%d}' "${ips[i]}" $(( i % 13 )) $(( NOW - 300 ))
        done
        printf '}\n'
    } | jq . > "$sc/state.in"
}

compare() {
    local lbl="$1" sc="$2"
    if cmp -s "$sc/out/state/ddos_penalty_strikes.json" "$sc/oracle.json"; then
        ok "$lbl: strikes state file byte-identical to the per-offender algorithm ($(jq length "$sc/oracle.json" 2>/dev/null || echo '?') entries)"
    else
        no "$lbl: strikes state differs" "$(diff "$sc/out/state/ddos_penalty_strikes.json" "$sc/oracle.json" | sed -n 1,5p | tr '\n' ' ')"
    fi
    if cmp -s "$sc/out/ipc.log" "$sc/oracle.ipc"; then
        ok "$lbl: promotions identical in order/set/timeout ($(wc -l < "$sc/oracle.ipc") adds)"
    else
        no "$lbl: promotions differ" "$(diff "$sc/out/ipc.log" "$sc/oracle.ipc" | sed -n 1,5p | tr '\n' ' ')"
    fi
}

# ---- PARITY vs the per-offender algorithm ----
scenario mixed 300 200
run_scan "$DDOS" "$WORK/mixed"; oracle "$WORK/mixed"; compare "mixed v4+v6 (500)" "$WORK/mixed"
grep -q "Penalty scan: [0-9]* IPs promoted" "$WORK/mixed/out/scan.log" \
    && ok "mixed: summary log line written" || no "mixed: summary log line missing"

scenario fresh 40 10; rm -f "$WORK/fresh/state.in"
run_scan "$DDOS" "$WORK/fresh"; oracle "$WORK/fresh"; compare "no prior state" "$WORK/fresh"

scenario thr1 20 5; echo 'DDOS_CLASSIC_ESCALATE_THRESHOLD=1' > "$WORK/thr1/env"
run_scan "$DDOS" "$WORK/thr1"; ESC=1 oracle "$WORK/thr1"; compare "threshold 1 (every tier)" "$WORK/thr1"

scenario allwl 6 2; cat "$WORK/allwl/meter4" "$WORK/allwl/meter6" | grep -oE '([0-9]+\.){3}[0-9]+|2001:db8:[0-9a-f:]+' > "$WORK/allwl/whitelist"
run_scan "$DDOS" "$WORK/allwl"; oracle "$WORK/allwl"; compare "all offenders whitelisted" "$WORK/allwl"

scenario arr 5 0; echo '[1,2]' > "$WORK/arr/state.in"
run_scan "$DDOS" "$WORK/arr"; oracle "$WORK/arr"; compare "non-object state (no promotions)" "$WORK/arr"
scenario arr1 5 0; echo "[1,2]" > "$WORK/arr1/state.in"; echo "DDOS_CLASSIC_ESCALATE_THRESHOLD=1" > "$WORK/arr1/env"
run_scan "$DDOS" "$WORK/arr1"; ESC=1 oracle "$WORK/arr1"; compare "non-object state, threshold 1" "$WORK/arr1"
scenario empty 5 3; : > "$WORK/empty/state.in"; echo "DDOS_CLASSIC_ESCALATE_THRESHOLD=1" > "$WORK/empty/env"
run_scan "$DDOS" "$WORK/empty"; ESC=1 oracle "$WORK/empty"; compare "empty state file, threshold 1" "$WORK/empty"

# ---- whole-function byte parity against the pre-v1.240 file (lab arm) ----
if [[ -n "$ORACLE" ]]; then
    for s in mixed fresh thr1 allwl arr arr1 empty; do
        cp -r "$WORK/$s/out" "$WORK/$s/new.out"
        run_scan "$ORACLE" "$WORK/$s"
        if diff -r "$WORK/$s/new.out/state" "$WORK/$s/out/state" >/dev/null \
           && cmp -s "$WORK/$s/new.out/ipc.log" "$WORK/$s/out/ipc.log" \
           && cmp -s "$WORK/$s/new.out/scan.log" "$WORK/$s/out/scan.log"; then
            ok "oracle-file $s: state + promotions + log messages byte-identical"
        else
            no "oracle-file $s: differs from $ORACLE"
        fi
    done
fi

# ---- TIME: 1,500 offenders, bounded ----
scenario big 762 738
_t0=$(date +%s%N)
if timeout "$BOUND_S" bash -c "$(declare -f run_scan); NOW=$NOW REPO_ROOT='$REPO_ROOT'; run_scan '$DDOS' '$WORK/big'"; then
    _ms=$(( ($(date +%s%N) - _t0) / 1000000 ))
    ok "1,500 offenders scanned in ${_ms} ms (bound ${BOUND_S} s)"
    [[ $(jq length "$WORK/big/out/state/ddos_penalty_strikes.json") -gt 1000 ]] \
        && ok "big: strikes state written" || no "big: strikes state not written"
else
    no "1,500 offenders NOT scanned within ${BOUND_S} s" "set NFTBAN_TEST_DDOS_BOUND_S to raise the bound"
fi

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
