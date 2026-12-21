#!/usr/bin/env bash
# =============================================================================
# NFTBan - Benchmark Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Performance benchmarking of NFTBan components
#
# meta:name="cmd_benchmark"
# meta:type="cli"
# meta:header="Benchmark Command"
# meta:version="1.43.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="IPC latency, nft operations timing, set sizes"
# meta:inventory.files=""
# meta:inventory.binaries="nft,nftban-core"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
#
# meta:created_date="2026-03-27"
# meta:updated_date="2026-03-27"
# =============================================================================
set -Eeuo pipefail

# Prevent double-loading
[[ -n "${CMD_BENCHMARK_LOADED:-}" ]] && return 0

# Load common CLI helpers
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/cmd_common.sh" || return 1

cmd_init

readonly CMD_BENCHMARK_LOADED=1

# =============================================================================
# COMMAND HANDLER
# =============================================================================

nftban_cmd_benchmark() {
    # Run performance benchmarks
    # Usage: nftban benchmark [ipc|nft|sets|all] [--json] [--iterations N] [--verbose]

    local what="${1:-all}"
    local json_mode=false
    local iterations=10
    local verbose=false

    # Check for help first
    cmd_wants_help "$@" && { _benchmark_usage; return 0; }

    # Parse arguments
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j) json_mode=true; shift ;;
            --iterations|-n) iterations="$2"; shift 2 ;;
            --verbose|-v) verbose=true; shift ;;
            help|-h|--help) _benchmark_usage; return 0 ;;
            *) shift ;;
        esac
    done

    if [[ "$json_mode" != "true" ]]; then
        # v1.241 row 1226: the same banner as the other commands (text only; --json unchanged).
        declare -F nftban_banner >/dev/null 2>&1 && nftban_banner
        echo "NFTBan Performance Benchmark"
        echo "============================"
        echo "Iterations: $iterations"
        echo ""
    fi

    local results="{}"

    case "$what" in
        ipc)    results=$(_bench_ipc "$iterations" "$json_mode") ;;
        nft)    results=$(_bench_nft "$iterations" "$json_mode") ;;
        sets)   results=$(_bench_sets "$json_mode" "$verbose") ;;
        all)
            local ipc_r nft_r sets_r
            ipc_r=$(_bench_ipc "$iterations" "true")
            nft_r=$(_bench_nft "$iterations" "true")
            sets_r=$(_bench_sets "true")
            results=$(jq -n \
                --argjson ipc "$ipc_r" \
                --argjson nft "$nft_r" \
                --argjson sets "$sets_r" \
                '{ipc: $ipc, nft: $nft, sets: $sets}' 2>/dev/null || echo '{}')

            if [[ "$json_mode" != "true" ]]; then
                # v1.241: a value that was not measured is printed as NOT MEASURED with
                # its reason, never as a number (the old "Ban latency: N/A ms" line was
                # never measured at all, and an empty run printed "0 ms").
                echo "$results" | jq -r --argjson verbose "$verbose" "$_BENCH_JQ_SETS_SUMMARY"'
                    def ms(v; why): if v == null then "NOT MEASURED (\(why))" else "\(v) ms (avg)" end;
                    "IPC Benchmark:",
                    "  Status latency:  \(ms(.ipc.status_latency_ms; "no successful daemon status call"))",
                    "  Ban latency:     \(ms(.ipc.ban_latency_ms; "no isolated test set; live sets are never written"))",
                    "",
                    "NFT Benchmark:",
                    "  List ruleset:    \(ms(.nft.list_ruleset_ms; "listing the ruleset did not succeed"))",
                    "  Add element:     \(ms(.nft.add_element_ms; "no isolated test set; live sets are never written"))",
                    "  Delete element:  \(ms(.nft.delete_element_ms; "no isolated test set; live sets are never written"))",
                    "",
                    "Set Sizes:",
                    sets_summary(.sets; $verbose)
                ' 2>/dev/null || echo "$results"
                return 0
            fi
            ;;
        *)
            echo "ERROR: Unknown benchmark target: $what" >&2
            echo "Valid targets: ipc, nft, sets, all" >&2
            return 1
            ;;
    esac

    if [[ "$json_mode" == "true" ]]; then
        echo "$results"
    else
        # v1.241: a single target in text mode printed only the header: its report was
        # captured into $results together with the JSON and never shown. Print the
        # report lines, without the trailing JSON document (it starts at a line "{").
        awk '/^\{/{j=1} !j{print}' <<<"$results"
    fi
}

# =============================================================================
# IPC BENCHMARK
# =============================================================================

_bench_ipc() {
    local iterations="$1" json_mode="$2"

    # Load IPC module
    if ! declare -f nft_ipc_status >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" || true
        fi
    fi

    local total_ms=0
    local success=0
    local i

    for ((i=1; i<=iterations; i++)); do
        local start_ns end_ns elapsed_ms
        start_ns=$(date +%s%N 2>/dev/null || echo 0)
        if nft_ipc_status &>/dev/null; then
            end_ns=$(date +%s%N 2>/dev/null || echo 0)
            elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
            total_ms=$((total_ms + elapsed_ms))
            ((success++)) || true
        fi
    done

    # v1.241: no successful call = not measured (null), not "0 ms".
    local avg_ms=null
    [[ $success -gt 0 ]] && avg_ms=$((total_ms / success))

    if [[ "$json_mode" != "true" ]]; then
        echo "[IPC Benchmark]"
        echo "  Status calls:    $success/$iterations succeeded"
        if [[ "$avg_ms" == null ]]; then
            echo "  Avg latency:     NOT MEASURED (no successful daemon status call)"
        else
            echo "  Avg latency:     ${avg_ms} ms"
        fi
        echo "  Ban latency:     NOT MEASURED (no isolated test set; live sets are never written)"
        echo ""
    fi

    # ban_latency_ms is reported as null: there is no isolated set to ban into, and the
    # benchmark never writes a live set.
    jq -n --argjson avg "$avg_ms" --argjson ok "$success" --argjson total "$iterations" \
        '{status_latency_ms: $avg, ban_latency_ms: null, success: $ok, iterations: $total}' 2>/dev/null || echo '{}'
}

# =============================================================================
# NFT BENCHMARK
# =============================================================================

_bench_nft() {
    local iterations="$1" json_mode="$2"

    # v1.241 UX-BENCHMARK-BAN-LATENCY-NEVER-MEASURED-WRITES-LIVE-WHITELIST-NO-VERDICT:
    # this benchmark is READ-ONLY. It used to time add/delete by writing 198.51.100.99
    # into the LIVE `ip nftban whitelist_ipv4` set through the daemon, N times, on any
    # host it ran on; an interrupt between the add and the delete left the entry in the
    # live whitelist. Add/delete timing needs an isolated test set, which does not exist
    # yet, so those values are reported as not measured (null) instead.
    local list_total=0 list_ok=0
    local i

    # Benchmark: nft list ruleset
    for ((i=1; i<=iterations; i++)); do
        local start_ns end_ns elapsed_ms
        start_ns=$(date +%s%N 2>/dev/null || echo 0)
        if nft list ruleset &>/dev/null; then
            end_ns=$(date +%s%N 2>/dev/null || echo 0)
            elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
            list_total=$((list_total + elapsed_ms))
            ((list_ok++)) || true
        fi
    done

    local list_avg=null
    [[ $list_ok -gt 0 ]] && list_avg=$((list_total / list_ok))

    if [[ "$json_mode" != "true" ]]; then
        echo "[NFT Benchmark]"
        if [[ "$list_avg" == null ]]; then
            echo "  List ruleset:    NOT MEASURED (listing the ruleset did not succeed; 0/$iterations)"
        else
            echo "  List ruleset:    ${list_avg} ms avg ($list_ok/$iterations)"
        fi
        echo "  Add element:     NOT MEASURED (no isolated test set; live sets are never written)"
        echo "  Delete element:  NOT MEASURED (no isolated test set; live sets are never written)"
        echo ""
    fi

    jq -n --argjson list "$list_avg" \
        '{list_ruleset_ms: $list, add_element_ms: null, delete_element_ms: null}' 2>/dev/null || echo '{}'
}

# =============================================================================
# SET SIZES
# =============================================================================

# v1.241 (row 1226, remaining part): the text view summarises the sets (sets and elements
# per family, the 5 largest sets); every set is listed only with --verbose. JSON is unchanged.
# An empty result means the sets could not be read (nft -j list sets failed), not "no sets".
_BENCH_JQ_SETS_SUMMARY='
    def sets_summary(s; verbose):
        if (s | length) == 0 then "  NOT MEASURED (nft -j list sets did not succeed)"
        elif verbose then (s | to_entries[] | "  \(.key): \(.value) elements")
        else
            (s | to_entries | group_by(.key | split(" ")[0])[]
               | "  \(.[0].key | split(" ")[0]): \(length) sets, \(map(.value) | add) elements"),
            "  Largest:",
            (s | to_entries | sort_by(-.value, .key) | .[:5][] | "    \(.key): \(.value) elements"),
            "  (every set: nftban benchmark sets --verbose)"
        end;
'

_bench_sets() {
    local json_mode="$1"
    local verbose="${2:-false}"

    local result="{}"
    local sets_output
    sets_output=$(nft -j list sets 2>/dev/null) || sets_output=""

    if [[ -n "$sets_output" ]]; then
        result=$(echo "$sets_output" | jq '
            [.nftables[] | select(.set) | .set |
             {key: "\(.family) \(.table) \(.name)", value: (.elem // [] | length)}
            ] | from_entries
        ' 2>/dev/null || echo '{}')
    fi

    if [[ "$json_mode" != "true" ]]; then
        echo "[Set Sizes]"
        echo "$result" | jq -r --argjson verbose "$verbose" "$_BENCH_JQ_SETS_SUMMARY"'sets_summary(.; $verbose)' 2>/dev/null \
            || echo "  (unable to read sets)"
        echo ""
    fi

    echo "$result"
}

# =============================================================================
# USAGE
# =============================================================================

_benchmark_usage() {
    cat <<'EOF'
Usage: nftban benchmark [TARGET] [OPTIONS]

Run performance benchmarks on NFTBan components.

TARGETS:
    all         Run all benchmarks (default)
    ipc         IPC socket latency (daemon status calls)
    nft         nftables read timing (list ruleset). Read-only: add/delete are
                not measured, because live sets are never written
    sets        Show all nft set sizes

OPTIONS:
    --iterations N, -n N    Number of iterations (default: 10)
    --json, -j              JSON output
    --verbose, -v           List every set (default: totals per family and the 5 largest sets)
    --help, -h              Show this help

Examples:
    nftban benchmark
    nftban benchmark ipc --iterations 50
    nftban benchmark sets --json

EOF
}

# Export function
export -f nftban_cmd_benchmark
