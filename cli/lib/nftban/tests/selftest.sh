#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan - Self-Test Suite
# =============================================================================
# meta:name="selftest"
# meta:type="test"
# meta:version="1.56.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="CLI health check with ban lifecycle verification"
# meta:inventory.files=""
# meta:inventory.binaries="nftban,nft,bash,bc,timeout"
# meta:inventory.env_vars="NFTBAN_TABLE_IPV4,NFTBAN_TABLE_IPV6,NFTBAN_LOG_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units="nftband.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================
# Purpose: Quick health check of CLI - detects stuck/failed scripts
#
# **How It Works**
# 1. Enables debug trace temporarily
# 2. Runs key commands with timeout
# 3. Runs ban/unban lifecycle tests (IPv4 + IPv6)
# 4. Checks trace log for START without END (stuck scripts)
# 5. Reports any failures
#
# **Usage**
#   ./selftest.sh              # Run all tests
#   ./selftest.sh --quick      # Quick test (core commands only)
#   ./selftest.sh --lifecycle  # Ban lifecycle tests only
#   ./selftest.sh --check      # Just check trace log for orphans
# =============================================================================

set -Eeuo pipefail

# =============================================================================
# CONFIGURATION
# =============================================================================

# shellcheck disable=SC2034  # Reserved for future logging
readonly SCRIPT_NAME="selftest"
readonly SCRIPT_VERSION="1.0.0"
DEFAULT_TIMEOUT=30            # seconds per command (default)
QUICK_TIMEOUT=15              # seconds for quick tests
CURRENT_TIMEOUT=$DEFAULT_TIMEOUT  # actual timeout to use
# V131 PR-A CB-4 fix: the v1.130 PR-C long-tail battery surfaced that
# running selftest.sh as a non-root operator (e.g. an nftban-group user)
# leaks `/var/log/nftban/debug_trace.log: Permission denied` on the trace
# append at line 154 below — the default log dir is root-owned. Compute
# a writable trace path BEFORE the readonly so the test stays usable for
# nftban-group operators without a stderr leak. Order of preference:
#   1) NFTBAN_LOG_DIR (operator-overridden; respected as-is even if not
#      writable — operator knows what they want)
#   2) /var/log/nftban (default; used if writable OR creatable)
#   3) $TMPDIR/nftban-selftest-$EUID/ (writable per-user fallback)
_st_trace_dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
if [[ -z "${NFTBAN_LOG_DIR:-}" ]] \
   && [[ ! -w "$_st_trace_dir" ]] \
   && ! mkdir -p "$_st_trace_dir" 2>/dev/null; then
    _st_trace_dir="${TMPDIR:-/tmp}/nftban-selftest-${EUID}"
    mkdir -p "$_st_trace_dir" 2>/dev/null || _st_trace_dir="${TMPDIR:-/tmp}"
fi
readonly TRACE_LOG="${_st_trace_dir}/debug_trace.log"
unset _st_trace_dir
SMOKE_LOG="$(mktemp /tmp/nftban_smoke_XXXXXX.log)"
readonly SMOKE_LOG
# shellcheck disable=SC2034  # Reserved for future trace tracking
readonly SMOKE_TRACE_PREFIX="selftest"

# Colors
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

# Counters
TESTS_TOTAL=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0
TESTS_TIMEOUT=0
TESTS_ORPHANS=0

# Email report recipient (optional)
EMAIL_RECIPIENT=""

# Trace IDs for this run (reserved for future trace tracking)
# reserved for future distributed tracing
# shellcheck disable=SC2034
declare -a SMOKE_TRACE_IDS=()

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

log() { echo -e "$*" | tee -a "$SMOKE_LOG"; }
log_info() { log "${BLUE}[INFO]${NC} $*"; }
log_pass() { log "${GREEN}[PASS]${NC} $*"; }
log_fail() { log "${RED}[FAIL]${NC} $*"; }
log_warn() { log "${YELLOW}[WARN]${NC} $*"; }
log_timeout() { log "${RED}[TIMEOUT]${NC} $*"; }

# Section progress marker - shows current section (helps identify hangs)
CURRENT_SECTION=""
log_section() {
    CURRENT_SECTION="$1"
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "▶ SECTION: $CURRENT_SECTION"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# Cleanup trap - ensures completion marker prints even on failure/interrupt
# Called via: trap '_smoke_cleanup $?' EXIT INT TERM
_smoke_cleanup() {
    local exit_code="${1:-0}"
    local smoke_status

    # Determine status
    if [[ $exit_code -eq 0 ]]; then
        smoke_status="SUCCESS"
    else
        smoke_status="FAILED"
    fi

    # Calculate duration if SMOKE_START_TS is set
    local duration_sec=0
    if [[ -n "${SMOKE_START_TS:-}" ]]; then
        duration_sec=$(( $(date +%s) - SMOKE_START_TS ))
    fi

    # Print completion marker (always, even on failure)
    echo ""
    echo "═══════════════════════════════════════════════════════════════════"
    echo "═══ SELFTEST_COMPLETE: ${smoke_status} ═══"
    echo "═══ Duration: ${duration_sec}s | Exit: ${exit_code} | $(date -Is) ═══"
    echo "═══════════════════════════════════════════════════════════════════"

    # Actionable failure hint
    if [[ "$smoke_status" == "FAILED" ]]; then
        echo ""
        echo "To find failures: grep -E '\\[FAIL\\]|\\[TIMEOUT\\]' ${SMOKE_LOG}"
    fi
}

banner() {
    cat <<'BANNER'
╔══════════════════════════════════════════════════════════════╗
║  🔬 NFTBan Self-Test Suite v1.0                             ║
║  Quick CLI health check with trace analysis                  ║
╚══════════════════════════════════════════════════════════════╝
BANNER
}

# =============================================================================
# TRACE MANAGEMENT
# =============================================================================

# Enable debug trace for this test run
enable_trace() {
    export NFTBAN_DEBUG_TRACE="true"
    export NFTBAN_DEBUG_TRACE_LOG="$TRACE_LOG"

    # Ensure log directory exists
    local log_dir
    log_dir=$(dirname "$TRACE_LOG")
    mkdir -p "$log_dir" 2>/dev/null || true

    # Mark test start in trace log
    echo "[$(date '+%Y-%m-%d %H:%M:%S.%N')] [SMOKE] [START] Smoke test run started PID=$$" >> "$TRACE_LOG"
}

# Disable debug trace
disable_trace() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S.%N')] [SMOKE] [END]   Smoke test run completed PID=$$" >> "$TRACE_LOG"
    export NFTBAN_DEBUG_TRACE="false"
}

# Check for orphaned traces from this self-test run
check_orphans() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "TRACE ANALYSIS - Checking for stuck/crashed scripts"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    [[ ! -f "$TRACE_LOG" ]] && log_warn "No trace log found" && return 0

    local orphan_count=0

    # Find START without matching END
    while IFS= read -r line; do
        # Extract trace ID
        local trace_id
        trace_id=$(echo "$line" | { grep -oP '\[\K[a-z_]+-[0-9]+_[0-9]+_[0-9]+-[0-9]+(?=\])' || true; })
        [[ -z "$trace_id" ]] && continue

        # Check if there's a matching END
        if ! grep -q "\[END\].*\[$trace_id\]" "$TRACE_LOG"; then
            orphan_count=$((orphan_count + 1))
            log_fail "ORPHAN TRACE: $trace_id"
            log "  $line"
        fi
    done < <(grep '\[START\]' "$TRACE_LOG" | tail -50)

    TESTS_ORPHANS=$orphan_count

    if [[ $orphan_count -eq 0 ]]; then
        log_pass "No orphaned traces found - all scripts completed normally"
    else
        log_fail "Found $orphan_count orphaned trace(s) - scripts may have crashed!"
    fi

    return $orphan_count
}

# =============================================================================
# TEST COMMAND FUNCTION
# =============================================================================

# Run a command with timeout and check results
# Usage: selftest_cmd <name> <command>
selftest_cmd() {
    local name="$1"
    shift
    local cmd="$*"
    local timeout_val="${CURRENT_TIMEOUT}"

    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    log ""
    log "─────────────────────────────────────────────────────────────────"
    log "TEST #$TESTS_TOTAL: $name"
    log "Command: $cmd"

    # Temp files for output
    local output_file
    output_file=$(mktemp -t smoke-output-XXXXXX.txt)
    local exit_file
    exit_file=$(mktemp -t smoke-exit-XXXXXX.txt)

    # Run with timeout
    local start_time
    start_time=$(date +%s.%N)

    local timeout_exit=0
    timeout "$timeout_val" bash -c "
        # Source trace library for this command
        if [[ -f /usr/lib/nftban/helpers/nftban_trace.sh ]]; then
            source /usr/lib/nftban/helpers/nftban_trace.sh || true
        fi
        export NFTBAN_DEBUG_TRACE=true
        export NFTBAN_DEBUG_TRACE_LOG='$TRACE_LOG'
        # Disable errexit so non-zero exit codes don't kill the subshell
        # before we can capture the exit code
        set +e
        $cmd
        echo \$? > '$exit_file'
    " > "$output_file" 2>&1 || timeout_exit=$?

    local end_time
    end_time=$(date +%s.%N)
    local duration
    duration=$(echo "$end_time - $start_time" | bc 2>/dev/null || echo "?")

    # Check timeout
    if [[ $timeout_exit -eq 124 ]]; then
        log_timeout "$name - exceeded ${timeout_val}s"
        TESTS_TIMEOUT=$((TESTS_TIMEOUT + 1))
        rm -f "$output_file" "$exit_file"
        return 1
    fi

    # Get exit code
    local exit_code=999
    [[ -f "$exit_file" ]] && exit_code=$(cat "$exit_file")

    # Get output
    local output=""
    [[ -f "$output_file" ]] && output=$(cat "$output_file")

    # Evaluate result
    local output_len=${#output}

    # H26 fix: Empty output with exit code 0 is a PASS, not a failure
    # Some commands succeed silently (e.g., optional modules that are disabled)
    if [[ -z "$output" ]] && [[ "$exit_code" != "0" ]]; then
        log_fail "$name - NO OUTPUT (exit=$exit_code, ${duration}s)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ -z "$output" ]] && [[ "$exit_code" == "0" ]]; then
        log_pass "$name - OK, no output (exit=0, ${duration}s)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif [[ "$exit_code" == "0" ]]; then
        log_pass "$name - OK (exit=0, ${output_len} chars, ${duration}s)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif [[ "$exit_code" == "1" ]] && [[ "$name" == "health summary" ]]; then
        # Health exit code 1 = warnings only (acceptable)
        log_pass "$name - OK with warnings (exit=1, ${output_len} chars, ${duration}s)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif [[ "$exit_code" == "1" ]] && [[ "$name" == "status" ]]; then
        # Status exit code 1 = warnings/degraded (acceptable)
        log_pass "$name - OK with warnings (exit=1, ${output_len} chars, ${duration}s)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif [[ "$exit_code" == "2" ]] && [[ "$name" == "health summary" ]]; then
        # v1.65.0: Health exit code 2 = errors present — FAIL (structural problems must be investigated)
        log_fail "$name - Health ERRORS detected (exit=2, ${output_len} chars, ${duration}s)"
        log_fail "  Run 'nftban health summary' to see failing checks."
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ "$exit_code" == "4" ]] && [[ "$name" == "health summary" ]]; then
        # Health exit code 4 = permission fixes applied (acceptable)
        log_pass "$name - OK, fixes applied (exit=4, ${output_len} chars, ${duration}s)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        # All other non-zero exits are failures
        log_fail "$name - FAILED (exit=$exit_code, ${duration}s)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Show output preview
    if [[ -n "$output" ]]; then
        log "  Output preview: $(echo "$output" | head -1 | cut -c1-60)..."
    fi

    rm -f "$output_file" "$exit_file"
}

# =============================================================================
# TEST SUITES
# =============================================================================

# Core commands that must always work
run_core_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "CORE COMMANDS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    selftest_cmd "version" "nftban version"
    selftest_cmd "help" "nftban help"
    selftest_cmd "status" "nftban status --quiet 2>/dev/null || nftban status"

    # Daemon memory health check
    run_daemon_memory_test
}

# Daemon memory health test
run_daemon_memory_test() {
    log ""
    log "─── Daemon Memory Health ───"

    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    local pid rss_kb uptime_sec
    pid=$(cat /run/nftban-writers/nftband.pid 2>/dev/null || echo "")

    if [[ -z "$pid" ]] || [[ ! -d "/proc/$pid" ]]; then
        log_warn "daemon memory — nftband not running, skipping"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
        return 0
    fi

    rss_kb=$(awk '/VmRSS/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo "0")
    uptime_sec=$(ps -p "$pid" -o etimes= 2>/dev/null | tr -d ' ' || echo "0")

    local rss_mb=$((rss_kb / 1024))
    local uptime_hours=$((uptime_sec / 3600))
    [[ $uptime_hours -lt 1 ]] && uptime_hours=1

    # Calculate growth rate
    local baseline_mb=15
    local growth_mb=$((rss_mb - baseline_mb))
    [[ $growth_mb -lt 0 ]] && growth_mb=0
    local mb_per_hour=$((growth_mb / uptime_hours))

    log "  PID: $pid | RSS: ${rss_mb}MB | Uptime: ${uptime_hours}h | Growth: ${mb_per_hour}MB/h"

    # Thresholds: warning at 100MB, critical at 300MB
    if [[ $rss_mb -gt 300 ]]; then
        log_fail "daemon memory — RSS ${rss_mb}MB exceeds 300MB critical threshold"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ $mb_per_hour -gt 50 ]] && [[ $uptime_hours -ge 1 ]]; then
        log_fail "daemon memory — growth ${mb_per_hour}MB/h exceeds 50MB/h critical threshold"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ $rss_mb -gt 100 ]]; then
        log_warn "daemon memory — RSS ${rss_mb}MB exceeds 100MB warning threshold"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_pass "daemon memory — RSS ${rss_mb}MB within healthy range"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi
}

# Security module status commands
run_module_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "MODULE STATUS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    selftest_cmd "firewall stats" "nftban firewall stats"
    selftest_cmd "login status" "nftban login status"
    selftest_cmd "portscan status" "nftban portscan status"
    selftest_cmd "ddos status" "nftban ddos status"
    selftest_cmd "feeds status" "nftban feeds status"
    selftest_cmd "whitelist list" "nftban whitelist list"
}

# Stats and reporting
run_stats_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "STATS & REPORTING"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    selftest_cmd "stats summary" "nftban stats summary"
    selftest_cmd "stats dashboard" "nftban stats dashboard"
    selftest_cmd "health summary" "nftban health summary"
}

# Search and list operations
run_search_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "SEARCH & LIST"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    selftest_cmd "search IP" "nftban search 8.8.8.8 --no-interactive 2>/dev/null || echo 'Not found (OK)'"
    selftest_cmd "port list" "nftban port list"
    selftest_cmd "feeds list" "nftban feeds list"
}

# Help commands (should never fail)
run_help_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "HELP COMMANDS (sample)"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    selftest_cmd "ban --help" "nftban ban --help"
    selftest_cmd "unban --help" "nftban unban --help"
    selftest_cmd "firewall --help" "nftban firewall --help"
    selftest_cmd "protect --help" "nftban protect --help"
    selftest_cmd "unprotect --help" "nftban unprotect --help"
    selftest_cmd "cleanup --help" "nftban cleanup --help"
}

# =============================================================================
# PROTECT/UNPROTECT/CLEANUP TESTS
# =============================================================================
# Tests for IP protection and cleanup commands

run_protection_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "PROTECT/UNPROTECT/CLEANUP COMMANDS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Test protect help
    selftest_cmd "protect help" "nftban protect --help"

    # Test unprotect help
    selftest_cmd "unprotect help" "nftban unprotect --help"

    # Test cleanup --stats returns valid JSON with required fields
    selftest_cmd "cleanup --stats JSON" "nftban cleanup --stats --json | jq -e '.data.total != null and .data.protected != null and .data.evictable != null'"

    # Test cleanup --dry-run returns valid JSON with ips array
    selftest_cmd "cleanup --dry-run JSON" "nftban cleanup --dry-run --json | jq -e '.data.ips | type == \"array\"'"

    # Test cleanup help
    selftest_cmd "cleanup help" "nftban cleanup --help"
}

# =============================================================================
# BAN LIFECYCLE TESTS
# =============================================================================
# Verifies ban/unban and whitelist add/remove with nft set assertions.
# Uses RFC 5737 TEST-NET-2 (198.51.100.0/24) and RFC 3849 (2001:db8::/32).
# All test IPs are cleaned up after each test, even on failure.

# Check if an IP is present in an nft set
# Usage: _nft_set_contains <nft_table> <set_name> <pattern>
_nft_set_contains() {
    local nft_table="$1"   # e.g., "ip nftban" — word-splits into family + table
    local nft_set="$2"
    local pattern="$3"
    # Avoid grep -q: it exits on first match, causing SIGPIPE on nft with
    # large sets (7000+ entries), which pipefail treats as a pipeline failure.
    # Plain grep reads all input, preventing SIGPIPE.
    # shellcheck disable=SC2086  # Intentional word splitting of nft_table
    nft list set ${nft_table} "${nft_set}" 2>/dev/null | grep "${pattern}" >/dev/null 2>&1
}

# Run a single add → verify → remove → verify lifecycle
# Usage: smoke_lifecycle <name> <add_cmd> <remove_cmd> <nft_table> <nft_set> <pattern>
smoke_lifecycle() {
    local name="$1"
    local add_cmd="$2"
    local remove_cmd="$3"
    local nft_table="$4"
    local nft_set="$5"
    local pattern="$6"

    log ""
    log "─── Lifecycle: ${name} ───"

    # v1.19.0: Replace eval with bash -c for command execution (R16)
    # Commands are test harness strings (e.g., "nftban ban 198.51.100.1")
    # that come from hardcoded test definitions, not user input.

    # v1.44.0 BUG-009: Wrap lifecycle commands in timeout to prevent infinite hang
    local lifecycle_timeout="${CURRENT_TIMEOUT:-30}"

    # Step 0: Cleanup — ensure test IP is not present
    timeout "$lifecycle_timeout" bash -c "${remove_cmd}" &>/dev/null || true
    sleep 1

    # Step 1: Baseline — IP must NOT be in set
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if _nft_set_contains "${nft_table}" "${nft_set}" "${pattern}"; then
        log_fail "${name} baseline — ${pattern} still in ${nft_set} after cleanup"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0  # failure counted, continue to next lifecycle
    fi
    log_pass "${name} baseline — ${pattern} absent from ${nft_set}"
    TESTS_PASSED=$((TESTS_PASSED + 1))

    # Step 2: Add (ban or whitelist add)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if ! timeout "$lifecycle_timeout" bash -c "${add_cmd}" &>/dev/null; then
        log_fail "${name} add — command failed: ${add_cmd}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
    sleep 1

    if _nft_set_contains "${nft_table}" "${nft_set}" "${pattern}"; then
        log_pass "${name} add — ${pattern} confirmed in ${nft_set}"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "${name} add — ${pattern} NOT found in ${nft_set}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        timeout "$lifecycle_timeout" bash -c "${remove_cmd}" &>/dev/null || true
        return 0
    fi

    # Step 3: Remove (unban or whitelist remove)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if ! timeout "$lifecycle_timeout" bash -c "${remove_cmd}" &>/dev/null; then
        log_fail "${name} remove — command failed: ${remove_cmd}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        timeout "$lifecycle_timeout" bash -c "${remove_cmd}" &>/dev/null || true
        return 0
    fi
    sleep 1

    if _nft_set_contains "${nft_table}" "${nft_set}" "${pattern}"; then
        log_fail "${name} remove — ${pattern} still in ${nft_set}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        timeout "$lifecycle_timeout" bash -c "${remove_cmd}" &>/dev/null || true
        return 0
    fi
    log_pass "${name} remove — ${pattern} absent from ${nft_set}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
}

# v1.241: a ban of a documentation address must be REFUSED by the address-class guard.
# PASS only when all three hold: the ban exits non-zero, its output names the
# non-bannable address (persistence: "refusing to persist non-public/non-bannable
# address"; backend: "non-bannable address class"), and the kernel set does not hold it.
# Usage: smoke_ban_refusal <family label> <ip> <nft_table> <nft_set>
smoke_ban_refusal() {
    local fam="$1" ip="$2" nft_table="$3" nft_set="$4"
    local lifecycle_timeout="${CURRENT_TIMEOUT:-30}"
    local out rc=0
    log ""
    log "─── Ban refusal: ${fam} documentation address ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    out=$(timeout "$lifecycle_timeout" nftban ban "$ip" --reason selftest --yes 2>&1) || rc=$?
    # shellcheck disable=SC2086  # Intentional word splitting of nft_table
    if nft get element ${nft_table} "${nft_set}" "{ $ip }" &>/dev/null; then
        log_fail "${fam} ban refusal — ${ip} ENTERED ${nft_set}: documentation addresses must never be banned"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        timeout "$lifecycle_timeout" nftban unban "$ip" &>/dev/null || true
    elif [[ $rc -eq 124 ]]; then
        log_timeout "${fam} ban refusal — nftban ban exceeded ${lifecycle_timeout}s"
        TESTS_TIMEOUT=$((TESTS_TIMEOUT + 1))
    elif [[ $rc -ne 0 ]] && grep -q "non-bannable address" <<<"$out"; then
        log_pass "${fam} ban refusal — ${ip} refused (non-bannable address class), absent from ${nft_set}"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "${fam} ban refusal — expected a non-bannable-class refusal, got exit=${rc}: $(awk 'NF{l=$0} END{print substr(l,1,120)}' <<<"$out")"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# Run all ban lifecycle tests
run_lifecycle_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "BAN LIFECYCLE TESTS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Prerequisites
    if ! systemctl is-active nftband &>/dev/null; then
        log_warn "nftband not running — skipping lifecycle tests"
        log_warn "Start with: systemctl start nftband"
        return 0
    fi
    if ! command -v nft &>/dev/null; then
        log_warn "nft not found — skipping lifecycle tests"
        return 0
    fi

    # Source config for table names
    source /etc/nftban/nftban.conf 2>/dev/null || true
    source /etc/nftban/nftban.conf.local 2>/dev/null || true
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"

    # Test IPs — RFC 5737 TEST-NET-2 (IPv4) / RFC 3849 (IPv6)
    local test_ban_v4="198.51.100.99"
    local test_ban_v6="2001:db8::dead:beef"
    local test_wl_v4="198.51.100.98"
    local test_wl_v6="2001:db8::cafe:babe"

    log_info "Using documentation-range IPs (RFC 5737 / RFC 3849)"
    log_info "Tables: v4=${table_v4}, v6=${table_v6}"

    # v1.241 BUG-SELFTEST-STALE-EXPECTATIONS: the product REFUSES to ban documentation
    # addresses by design (internal/netutil/ip.go EnforcementClassReject,
    # "reserved-doc-or-cgnat"; every non-public class is refused). The old ban → unban
    # lifecycle on these addresses could therefore never pass: it reported two false
    # FAILs ("command failed: nftban ban …") on every correct host. What IS checkable
    # with a documentation address is the refusal itself: the ban must fail, name the
    # address class, and leave the manual blacklist set without the address. A real
    # ban → unban lifecycle needs a public routable address; selftest uses documentation
    # addresses only, so that lifecycle is reported NOT EXECUTED (skipped), never PASS.
    smoke_ban_refusal "IPv4" "${test_ban_v4}" "${table_v4}" "blacklist_manual_ipv4"
    smoke_ban_refusal "IPv6" "${test_ban_v6}" "${table_v6}" "blacklist_manual_ipv6"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    log_warn "ban → unban lifecycle: NOT EXECUTED — it needs a public routable address; selftest uses documentation addresses only, which the product refuses to ban"

    # IPv4 whitelist add → remove
    smoke_lifecycle "IPv4 whitelist add/remove" \
        "nftban whitelist add ${test_wl_v4}" \
        "nftban whitelist remove ${test_wl_v4}" \
        "${table_v4}" "whitelist_ipv4" "${test_wl_v4}"

    # IPv6 whitelist add → remove
    smoke_lifecycle "IPv6 whitelist add/remove" \
        "nftban whitelist add ${test_wl_v6}" \
        "nftban whitelist remove ${test_wl_v6}" \
        "${table_v6}" "whitelist_ipv6" "${test_wl_v6}"

    # v1.18.8: Whitelist/blacklist conflict detection tests
    log ""
    log "─────────────────────────────────────────────────────────────────"
    log "CONFLICT DETECTION TESTS (v1.18.8)"
    log "─────────────────────────────────────────────────────────────────"

    # Test: Ban a whitelisted IP should fail gracefully
    # v1.241: the whitelist add is a PRECONDITION and is checked in the kernel set; the
    # ban must fail AND say "whitelisted" (cmd_ban.sh whitelist conflict guard). A
    # refusal for another reason (e.g. the documentation-address class) is not this
    # guard and does not count as a pass.
    local conflict_ip="198.51.100.77"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    log ""
    log "TEST: Ban whitelisted IP should fail"
    # First add to whitelist
    nftban whitelist add "$conflict_ip" &>/dev/null || true
    # shellcheck disable=SC2086  # Intentional word splitting of table_v4
    if ! nft get element ${table_v4} whitelist_ipv4 "{ $conflict_ip }" &>/dev/null; then
        log_fail "Ban-whitelisted precondition — 'nftban whitelist add $conflict_ip' did not reach whitelist_ipv4"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        # Try to ban (should fail with warning)
        local ban_output ban_rc=0
        ban_output=$(nftban ban "$conflict_ip" --reason selftest 2>&1) || ban_rc=$?
        if [[ $ban_rc -ne 0 ]] && grep -qi "whitelisted" <<<"$ban_output"; then
            log_pass "Ban correctly rejected whitelisted IP with warning"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "Ban did not refuse the whitelisted IP (exit=${ban_rc}): $(awk 'NF{l=$0} END{print substr(l,1,120)}' <<<"$ban_output")"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    fi
    # Cleanup
    nftban whitelist remove "$conflict_ip" &>/dev/null || true

    # Test: Whitelist a banned IP should remove from blacklist
    # v1.241: the ban is a PRECONDITION. A documentation address is refused by design,
    # so the precondition never holds here; the old code then reported PASS for an IP
    # that had never been banned. Without the precondition the row is NOT EXECUTED.
    local conflict_ip2="198.51.100.78"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    log ""
    log "TEST: Whitelist banned IP should remove from blacklist"
    # First ban the IP
    nftban ban "$conflict_ip2" --reason selftest &>/dev/null || true
    sleep 1
    # shellcheck disable=SC2086  # Intentional word splitting of table_v4
    if ! nft get element ${table_v4} blacklist_manual_ipv4 "{ $conflict_ip2 }" &>/dev/null; then
        log_warn "Whitelist-removes-ban: NOT EXECUTED — precondition not met: $conflict_ip2 is not banned (documentation addresses are refused by design)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    else
        # Then whitelist (should remove from blacklist)
        nftban whitelist add "$conflict_ip2" &>/dev/null || true
        # Verify it's no longer in blacklist
        # shellcheck disable=SC2086  # Intentional word splitting of table_v4
        if ! nft get element ${table_v4} blacklist_manual_ipv4 "{ $conflict_ip2 }" &>/dev/null; then
            log_pass "Whitelist correctly removed IP from blacklist"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "IP still in blacklist after whitelisting"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    fi
    # Cleanup (v1.38.0: BUG-009 — also unban to remove from 99-manual.conf)
    nftban whitelist remove "$conflict_ip2" &>/dev/null || true
    nftban unban "$conflict_ip2" &>/dev/null || true
    nftban unban "$conflict_ip" &>/dev/null || true
}

# =============================================================================
# PORT LIFECYCLE TESTS
# =============================================================================
# Verifies port add/remove with nft set assertions.
# Uses high port numbers (59000-59999) to avoid conflicts.

run_port_lifecycle_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "PORT LIFECYCLE TESTS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Prerequisites
    if ! systemctl is-active nftband &>/dev/null; then
        log_warn "nftband not running — skipping port lifecycle tests"
        log_warn "Start with: systemctl start nftband"
        return 0
    fi
    if ! command -v nft &>/dev/null; then
        log_warn "nft not found — skipping port lifecycle tests"
        return 0
    fi

    # Source config for table names
    source /etc/nftban/nftban.conf 2>/dev/null || true
    source /etc/nftban/nftban.conf.local 2>/dev/null || true
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"

    # Test ports — use high ephemeral range to avoid conflicts
    local test_port_tcp_in="59001"
    local test_port_tcp_out="59002"
    local test_port_udp_in="59003"
    local test_port_both_inout="59004"

    log_info "Using test ports in 59000 range (ephemeral)"
    log_info "Tables: ${table_v4}, ${table_v6}"
    log_info "Directional architecture: tcp_ports_in/out, udp_ports_in/out (IPv4 + IPv6)"

    # TCP INPUT port add → remove (IPv4)
    smoke_lifecycle "TCP INPUT port add/remove (IPv4)" \
        "nftban port add ${test_port_tcp_in} tcp in" \
        "nftban port remove ${test_port_tcp_in}" \
        "${table_v4}" "tcp_ports_in" "${test_port_tcp_in}"

    # TCP INPUT port add → remove (IPv6)
    smoke_lifecycle "TCP INPUT port add/remove (IPv6)" \
        "nftban port add ${test_port_tcp_in} tcp in" \
        "nftban port remove ${test_port_tcp_in}" \
        "${table_v6}" "tcp_ports_in" "${test_port_tcp_in}"

    # TCP OUTPUT port add → remove (IPv4)
    smoke_lifecycle "TCP OUTPUT port add/remove (IPv4)" \
        "nftban port add ${test_port_tcp_out} tcp out" \
        "nftban port remove ${test_port_tcp_out}" \
        "${table_v4}" "tcp_ports_out" "${test_port_tcp_out}"

    # TCP OUTPUT port add → remove (IPv6)
    smoke_lifecycle "TCP OUTPUT port add/remove (IPv6)" \
        "nftban port add ${test_port_tcp_out} tcp out" \
        "nftban port remove ${test_port_tcp_out}" \
        "${table_v6}" "tcp_ports_out" "${test_port_tcp_out}"

    # UDP INPUT port add → remove (IPv4)
    smoke_lifecycle "UDP INPUT port add/remove (IPv4)" \
        "nftban port add ${test_port_udp_in} udp in" \
        "nftban port remove ${test_port_udp_in}" \
        "${table_v4}" "udp_ports_in" "${test_port_udp_in}"

    # UDP INPUT port add → remove (IPv6)
    smoke_lifecycle "UDP INPUT port add/remove (IPv6)" \
        "nftban port add ${test_port_udp_in} udp in" \
        "nftban port remove ${test_port_udp_in}" \
        "${table_v6}" "udp_ports_in" "${test_port_udp_in}"

    # Both TCP+UDP, INOUT port add → remove (tests all 4 sets in both IPv4 and IPv6)
    log ""
    log "─── Lifecycle: Both TCP+UDP, INOUT port add/remove (IPv4 + IPv6) ───"

    # Cleanup first
    nftban port remove ${test_port_both_inout} &>/dev/null || true
    sleep 1

    # Add port (both protocols, both directions)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if nftban port add ${test_port_both_inout} both inout &>/dev/null; then
        sleep 1
        # Check IPv4
        local tcp_in_ok_v4=false tcp_out_ok_v4=false udp_in_ok_v4=false udp_out_ok_v4=false
        _nft_set_contains "${table_v4}" "tcp_ports_in" "${test_port_both_inout}" && tcp_in_ok_v4=true
        _nft_set_contains "${table_v4}" "tcp_ports_out" "${test_port_both_inout}" && tcp_out_ok_v4=true
        _nft_set_contains "${table_v4}" "udp_ports_in" "${test_port_both_inout}" && udp_in_ok_v4=true
        _nft_set_contains "${table_v4}" "udp_ports_out" "${test_port_both_inout}" && udp_out_ok_v4=true

        # Check IPv6
        local tcp_in_ok_v6=false tcp_out_ok_v6=false udp_in_ok_v6=false udp_out_ok_v6=false
        _nft_set_contains "${table_v6}" "tcp_ports_in" "${test_port_both_inout}" && tcp_in_ok_v6=true
        _nft_set_contains "${table_v6}" "tcp_ports_out" "${test_port_both_inout}" && tcp_out_ok_v6=true
        _nft_set_contains "${table_v6}" "udp_ports_in" "${test_port_both_inout}" && udp_in_ok_v6=true
        _nft_set_contains "${table_v6}" "udp_ports_out" "${test_port_both_inout}" && udp_out_ok_v6=true

        local v4_ok=false v6_ok=false
        [[ "$tcp_in_ok_v4" == "true" && "$tcp_out_ok_v4" == "true" && "$udp_in_ok_v4" == "true" && "$udp_out_ok_v4" == "true" ]] && v4_ok=true
        [[ "$tcp_in_ok_v6" == "true" && "$tcp_out_ok_v6" == "true" && "$udp_in_ok_v6" == "true" && "$udp_out_ok_v6" == "true" ]] && v6_ok=true

        if [[ "$v4_ok" == "true" && "$v6_ok" == "true" ]]; then
            log_pass "Both/inout port add — ${test_port_both_inout} in all 4 sets (IPv4 + IPv6)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "Both/inout port add — IPv4[tcp_in:${tcp_in_ok_v4} tcp_out:${tcp_out_ok_v4} udp_in:${udp_in_ok_v4} udp_out:${udp_out_ok_v4}] IPv6[tcp_in:${tcp_in_ok_v6} tcp_out:${tcp_out_ok_v6} udp_in:${udp_in_ok_v6} udp_out:${udp_out_ok_v6}]"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    else
        log_fail "Both/inout port add — command failed"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Remove port
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    nftban port remove ${test_port_both_inout} &>/dev/null || true
    sleep 1

    # Check IPv4 removal
    local tcp_in_gone_v4=true tcp_out_gone_v4=true udp_in_gone_v4=true udp_out_gone_v4=true
    _nft_set_contains "${table_v4}" "tcp_ports_in" "${test_port_both_inout}" && tcp_in_gone_v4=false
    _nft_set_contains "${table_v4}" "tcp_ports_out" "${test_port_both_inout}" && tcp_out_gone_v4=false
    _nft_set_contains "${table_v4}" "udp_ports_in" "${test_port_both_inout}" && udp_in_gone_v4=false
    _nft_set_contains "${table_v4}" "udp_ports_out" "${test_port_both_inout}" && udp_out_gone_v4=false

    # Check IPv6 removal
    local tcp_in_gone_v6=true tcp_out_gone_v6=true udp_in_gone_v6=true udp_out_gone_v6=true
    _nft_set_contains "${table_v6}" "tcp_ports_in" "${test_port_both_inout}" && tcp_in_gone_v6=false
    _nft_set_contains "${table_v6}" "tcp_ports_out" "${test_port_both_inout}" && tcp_out_gone_v6=false
    _nft_set_contains "${table_v6}" "udp_ports_in" "${test_port_both_inout}" && udp_in_gone_v6=false
    _nft_set_contains "${table_v6}" "udp_ports_out" "${test_port_both_inout}" && udp_out_gone_v6=false

    local v4_gone=false v6_gone=false
    [[ "$tcp_in_gone_v4" == "true" && "$tcp_out_gone_v4" == "true" && "$udp_in_gone_v4" == "true" && "$udp_out_gone_v4" == "true" ]] && v4_gone=true
    [[ "$tcp_in_gone_v6" == "true" && "$tcp_out_gone_v6" == "true" && "$udp_in_gone_v6" == "true" && "$udp_out_gone_v6" == "true" ]] && v6_gone=true

    if [[ "$v4_gone" == "true" && "$v6_gone" == "true" ]]; then
        log_pass "Both/inout port remove — ${test_port_both_inout} absent from all 4 sets (IPv4 + IPv6)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "Both/inout port remove — IPv4[tcp_in:${tcp_in_gone_v4} tcp_out:${tcp_out_gone_v4} udp_in:${udp_in_gone_v4} udp_out:${udp_out_gone_v4}] IPv6[tcp_in:${tcp_in_gone_v6} tcp_out:${tcp_out_gone_v6} udp_in:${udp_in_gone_v6} udp_out:${udp_out_gone_v6}]"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# =============================================================================
# PORT ALLOW (PER-IP ACCESS) LIFECYCLE SMOKE TEST (v1.41.0)
# =============================================================================
# Validates nftban port allow add/remove using concat sets.
# Uses RFC 5737 documentation IPs (198.51.100.x) to avoid conflicts.

run_port_allow_lifecycle_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "PORT ALLOW (PER-IP ACCESS) LIFECYCLE"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local table_v4="ip nftban"
    local test_ip="198.51.100.99"
    local test_port="59010"

    if ! systemctl is-active nftband.service &>/dev/null; then
        log_warn "nftband not running — skipping port allow lifecycle tests"
        return 0
    fi
    if ! command -v nft &>/dev/null; then
        log_warn "nft not found — skipping port allow lifecycle tests"
        return 0
    fi

    # Cleanup any leftover from previous runs
    nftban port allow remove "${test_port}" from "${test_ip}" &>/dev/null || true

    # Test 1: port allow add (TCP, default)
    log "─── Lifecycle: port allow add ${test_port} from ${test_ip} ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if nftban port allow add "${test_port}" from "${test_ip}" --proto tcp --timeout 60 --comment "smoke-test" &>/dev/null; then
        # Verify element in concat set
        if nft list set ${table_v4} port_allow_tcp_ipv4 2>/dev/null | grep -q "${test_ip}"; then
            log_pass "port allow add — ${test_ip}:${test_port} present in port_allow_tcp_ipv4"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "port allow add — element not found in port_allow_tcp_ipv4"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    else
        log_fail "port allow add — command failed"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Test 2: port allow list (should show the entry)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if nftban port allow list 2>/dev/null | grep -q "${test_ip}"; then
        log_pass "port allow list — shows ${test_ip} entry"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "port allow list — ${test_ip} not in output"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Test 3: port allow remove
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if nftban port allow remove "${test_port}" from "${test_ip}" --proto tcp &>/dev/null; then
        # Verify element removed
        if ! nft list set ${table_v4} port_allow_tcp_ipv4 2>/dev/null | grep -q "${test_ip}"; then
            log_pass "port allow remove — ${test_ip}:${test_port} absent from port_allow_tcp_ipv4"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "port allow remove — element still present"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    else
        log_fail "port allow remove — command failed"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# =============================================================================
# BINARY INTEGRITY SMOKE TEST
# =============================================================================
# Validates that Go binaries are real ELF files (not corrupted or dummy files).
# Checks file type and minimum size to detect build/install issues.

selftest_binary_integrity() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "BINARY INTEGRITY"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local test_name="Binary Integrity"
    local binaries=(
        "/usr/lib/nftban/bin/nftban-core:nftban-core"
        "/usr/lib/nftban/bin/nftband:nftband"
    )
    local errors=0
    local checked=0

    for entry in "${binaries[@]}"; do
        local binary="${entry%%:*}"
        local name="${entry##*:}"

        if [[ -f "$binary" ]]; then
            ((++checked))  # Pre-increment to avoid exit code 1 when checked=0
            TESTS_TOTAL=$((TESTS_TOTAL + 1))

            local file_type
            if ! command -v file >/dev/null 2>&1; then
                log_warn "${test_name} — 'file' command not installed, skipping binary check"
                TESTS_PASSED=$((TESTS_PASSED + 1))
                continue
            fi
            file_type=$(file -b "$binary" 2>/dev/null)

            if [[ "$file_type" != *"ELF"* ]]; then
                log_fail "${test_name} — ${name} is NOT ELF binary (corrupted/dummy)"
                log "  File type: ${file_type}"
                TESTS_FAILED=$((TESTS_FAILED + 1))
                ((++errors))  # Pre-increment to avoid exit code 1 when errors=0
                continue
            fi

            local size
            size=$(stat -c%s "$binary" 2>/dev/null || echo 0)
            if [[ $size -lt 100000 ]]; then
                log_fail "${test_name} — ${name} is too small (${size} bytes) - likely corrupted"
                TESTS_FAILED=$((TESTS_FAILED + 1))
                ((++errors))  # Pre-increment to avoid exit code 1 when errors=0
                continue
            fi

            log_pass "${test_name} — ${name} is valid ELF (${size} bytes)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_warn "${test_name} — ${name} not found at ${binary} (skipped)"
        fi
    done

    if [[ $checked -eq 0 ]]; then
        log_warn "${test_name} — No Go binaries found to check"
        return 0
    fi

    if [[ $errors -eq 0 ]]; then
        log_pass "${test_name} — All Go binaries are valid ELF executables"
    fi

    # Don't return error count - would abort script with set -e
    return 0
}

# =============================================================================
# AUDITOR ACL VERIFICATION
# =============================================================================
# Verifies that nftban-auditor group has correct ACL access to logs and reports.
# This ensures the auditor role can read security logs without write access.

selftest_auditor_acls() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "AUDITOR ACL VERIFICATION"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local test_name="Auditor ACLs"
    local errors=0

    # Check if nftban-auditor group exists
    if ! getent group nftban-auditor &>/dev/null; then
        log_warn "${test_name} — nftban-auditor group not found (skipped)"
        return 0
    fi

    # Check if getfacl is available
    if ! command -v getfacl &>/dev/null; then
        log_warn "${test_name} — getfacl not available (skipped)"
        return 0
    fi

    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    # Check ACL on /var/log/nftban
    if [[ -d /var/log/nftban ]]; then
        if getfacl /var/log/nftban 2>/dev/null | grep -q "group:nftban-auditor:"; then
            log_pass "${test_name} — /var/log/nftban has auditor ACL"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "${test_name} — /var/log/nftban missing auditor ACL"
            log "  Fix: nftban health fix permissions"
            TESTS_FAILED=$((TESTS_FAILED + 1))
            ((++errors))
        fi
    fi

    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    # Check ACL on /var/lib/nftban
    if [[ -d /var/lib/nftban ]]; then
        if getfacl /var/lib/nftban 2>/dev/null | grep -q "group:nftban-auditor:"; then
            log_pass "${test_name} — /var/lib/nftban has auditor ACL"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "${test_name} — /var/lib/nftban missing auditor ACL"
            log "  Fix: nftban health fix permissions"
            TESTS_FAILED=$((TESTS_FAILED + 1))
            ((++errors))
        fi
    fi

    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    # Check ACL on /etc/nftban (config read access)
    if [[ -d /etc/nftban ]]; then
        if getfacl /etc/nftban 2>/dev/null | grep -q "group:nftban-auditor:"; then
            log_pass "${test_name} — /etc/nftban has auditor ACL"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "${test_name} — /etc/nftban missing auditor ACL"
            log "  Fix: nftban health fix permissions"
            TESTS_FAILED=$((TESTS_FAILED + 1))
            ((++errors))
        fi
    fi

    if [[ $errors -eq 0 ]]; then
        log_pass "${test_name} — All auditor ACLs configured correctly"
    fi

    return 0
}

# =============================================================================
# FEEDS & GEOBAN NFT VALIDATION
# =============================================================================
# Validates that feeds/geoban CIDRs are actually loaded in nftables sets.
# Non-destructive: checks current state without modifying sets.

# Get element count from an nft set (robust: never hang)
# Usage: _nft_set_count <nft_table> <set_name>
# Returns: element count, or "[FAIL]..." on error
# Strategy: JSON+jq (fast, no dump) → timeout+text fallback → explicit fail
_nft_set_count() {
    local nft_table="$1"
    local setname="$2"
    local timeout_sec=10

    # Hard requirement: nft must exist
    if ! command -v nft &>/dev/null; then
        echo "[FAIL] nft missing"
        return 2
    fi

    # 1) Fast path: nft JSON + jq (no element dump, bounded by timeout)
    if command -v jq &>/dev/null; then
        local out
        # $nft_table must word-split (e.g. "ip nftban")
        # shellcheck disable=SC2086
        if out="$(timeout ${timeout_sec}s nft -j list set ${nft_table} ${setname} 2>/dev/null)"; then
            # Count elements safely even if "elem" key missing
            # nft JSON: { "nftables":[ { "set": { "elem":[ ... ] } } ] }
            local cnt
            cnt="$(jq -r '
                .nftables[]
                | objects
                | .set? // empty
                | .elem? // []
                | length
            ' <<<"$out" 2>/dev/null | awk '{s+=$1} END{print s+0}')"
            echo "${cnt:-0}"
            return 0
        fi
        # JSON path timed out or failed, fall through to text method
    fi

    # 2) Fallback: timeout + plain list (can be slow, but bounded)
    local text_out exit_code
    # $nft_table must word-split (e.g. "ip nftban")
    # shellcheck disable=SC2086
    text_out="$(timeout ${timeout_sec}s nft list set ${nft_table} ${setname} 2>/dev/null)"
    exit_code=$?

    if [[ $exit_code -eq 124 ]]; then
        echo "[TIMEOUT] set ${nft_table} ${setname}"
        return 124
    fi

    if [[ $exit_code -ne 0 ]]; then
        echo "[FAIL] nft list set ${nft_table} ${setname} (exit=$exit_code)"
        return 1
    fi

    # Count non-comment, non-empty lines with IP/CIDR patterns
    local count
    count=$(echo "$text_out" | grep -cE '^\s+[0-9a-fA-F.:/-]+' || true)
    count=${count:-0}
    echo "$count"
    return 0
}

# Validate CIDRs loaded in nft set
# Usage: smoke_validate_nft_set <name> <nft_table> <set_name> <min_expected>
smoke_validate_nft_set() {
    local name="$1"
    local nft_table="$2"
    local nft_set="$3"
    local min_expected="${4:-1}"

    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    local count exit_code
    count=$(_nft_set_count "${nft_table}" "${nft_set}")
    exit_code=$?

    # Handle [TIMEOUT] response
    if [[ "$count" == "[TIMEOUT]"* ]]; then
        log_timeout "${name} — ${count}"
        TESTS_TIMEOUT=$((TESTS_TIMEOUT + 1))
        return 1
    fi

    # Handle [FAIL] response
    if [[ "$count" == "[FAIL]"* ]]; then
        log_fail "${name} — ${count}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 1
    fi

    # Handle non-numeric result (shouldn't happen, but be safe)
    if ! [[ "$count" =~ ^[0-9]+$ ]]; then
        log_warn "${name} — Unexpected response: ${count}"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
        return 0
    fi

    if [[ "$count" -ge "$min_expected" ]]; then
        log_pass "${name} — ${count} elements in ${nft_set} (min: ${min_expected})"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        log_fail "${name} — ${count} elements in ${nft_set} (expected >= ${min_expected})"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 1
    fi
}

# Run feeds nft validation tests
run_feeds_nft_validation() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "FEEDS NFT VALIDATION"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # v1.241: the expectation comes from the feeds authority, not from a directory scan.
    # The old scan read /etc/nftban/feeds (pre-FHS; feeds live in /var/lib/nftban/feeds)
    # and so always reported "No feed IPs loaded". Downloaded files are not enforcement
    # either: with the feeds switch off they stay on disk and nothing is loaded. The
    # sets are checked only when `nftban-core feeds status --json` says the switch is on
    # and at least one feed is selected.
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" fs="" master enabled
    if ! command -v jq &>/dev/null; then
        log_warn "jq not available — skipping feeds validation"
        return 0
    fi
    [[ -x "$core" ]] && fs=$(timeout 30 "$core" feeds status --json 2>/dev/null) || fs=""
    if [[ -z "$fs" ]] || ! jq -e . >/dev/null 2>&1 <<<"$fs"; then
        log_warn "Feeds status could not be read (${core} feeds status --json) — skipping feeds validation"
        return 0
    fi
    master=$(jq -r '.master | tostring' <<<"$fs" 2>/dev/null) || master=""
    enabled=$(jq -r '[.feeds[]? | select(.enabled == true)] | length' <<<"$fs" 2>/dev/null) || enabled=""
    if [[ "$master" == "false" ]]; then
        log_info "Feeds are switched off (NFTBAN_FEEDS_ENABLED) — nothing is enforced, skipping feeds validation"
        return 0
    fi
    if [[ "$enabled" == "0" ]]; then
        log_info "Feeds are switched on but no feed is selected — skipping feeds validation"
        return 0
    fi
    if ! [[ "$enabled" =~ ^[0-9]+$ ]]; then
        log_warn "Feeds status did not report the selected feeds — skipping feeds validation"
        return 0
    fi

    log_info "Feeds switched on, ${enabled} feed(s) selected"

    # Source config for table names
    source /etc/nftban/nftban.conf 2>/dev/null || true
    source /etc/nftban/nftban.conf.local 2>/dev/null || true
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"

    # Validate feeds CIDRs in nft sets (expect at least 1 if feeds exist)
    smoke_validate_nft_set "Feeds IPv4 in nft" "${table_v4}" "blacklist_ipv4" 1
    # IPv6 feeds may have 0 entries (e.g., TOR_EXITS is IPv4-only) — just validate set exists
    smoke_validate_nft_set "Feeds IPv6 in nft" "${table_v6}" "blacklist_ipv6" 0
}

# Run geoban nft validation tests
run_geoban_nft_validation() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "GEOBAN NFT VALIDATION"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # v1.241: blocked countries are the <NN>-ban-<CC>.conf files in geoban.d, the files
    # the daemon loads and `nftban geoban status` counts (cmd_geoban.sh). The old reader
    # looked for /etc/nftban/geoban/geoban.conf, which no current writer produces, so
    # geoban was never validated ("Geoban config not found").
    local geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d" f name countries=""
    if [[ -d "$geoban_dir" ]]; then
        for f in "$geoban_dir"/*.conf; do
            [[ -f "$f" ]] || continue
            name=$(basename "$f" .conf)
            [[ "$name" =~ ^[0-9]+-ban-([A-Za-z]{2})$ ]] && countries+="${countries:+ }${BASH_REMATCH[1]}"
        done
    fi

    if [[ -z "$countries" ]]; then
        log_info "No blocked country in ${geoban_dir} — skipping geoban validation"
        return 0
    fi

    log_info "Geoban countries configured: ${countries}"

    # Source config for table names
    source /etc/nftban/nftban.conf 2>/dev/null || true
    source /etc/nftban/nftban.conf.local 2>/dev/null || true
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"

    # Geoban loads thousands of CIDRs - expect at least 100 for any country
    smoke_validate_nft_set "Geoban IPv4 in nft" "${table_v4}" "blacklist_ipv4" 100
    smoke_validate_nft_set "Geoban IPv6 in nft" "${table_v6}" "blacklist_ipv6" 10
}

# =============================================================================
# NFT SCHEMA VALIDATION (v1.38.0)
# =============================================================================
# Validates live nft schema against canonical nft_schema.sh definitions.
# Checks: tables, sets, chains, set types/flags, rule order.
# Uses individual validators for granular PASS/FAIL per check.

run_nft_schema_validation() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "NFT SCHEMA VALIDATION"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Prerequisites
    if ! command -v nft &>/dev/null; then
        log_warn "nft not found — skipping schema validation"
        return 0
    fi

    # Ensure nft_schema.sh is loaded (provides NFTBAN_IPV4_SETS, etc.)
    local lib_dir="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"
    if [[ -z "${NFTBAN_NFT_SCHEMA_LOADED:-}" ]]; then
        if [[ -f "${lib_dir}/lib/nft_schema.sh" ]]; then
            # shellcheck source=/dev/null
            source "${lib_dir}/lib/nft_schema.sh" || {
                log_fail "NFT schema — cannot load nft_schema.sh"
                TESTS_TOTAL=$((TESTS_TOTAL + 1))
                TESTS_FAILED=$((TESTS_FAILED + 1))
                return 0
            }
        else
            log_warn "nft_schema.sh not found at ${lib_dir}/lib/nft_schema.sh — skipping"
            return 0
        fi
    fi

    # Source config for table names
    source /etc/nftban/nftban.conf 2>/dev/null || true
    source /etc/nftban/nftban.conf.local 2>/dev/null || true

    local output=""

    # ── Check 1: Required tables exist (IPv4 = FAIL, IPv6 = WARN) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if output=$(nftban_nft_validate_tables 2>&1); then
        log_pass "NFT schema — required tables exist (ip nftban, ip6 nftban)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        # Distinguish IPv4 (FAIL) vs IPv6-only (WARN)
        if echo "$output" | grep -q "^ERROR:.*${NFTBAN_TABLE_IPV4}"; then
            log_fail "NFT schema — IPv4 table missing: ${NFTBAN_TABLE_IPV4}"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        else
            log_warn "NFT schema — IPv6 table missing (IPv4 OK)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        fi
    fi

    # ── Check 2: IPv4 required sets exist (13 sets — FAIL if any missing) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local ipv4_sets_missing=0
    local ipv4_sets_list=""
    for set_name in "${!NFTBAN_IPV4_SETS[@]}"; do
        if ! nft list set ${NFTBAN_TABLE_IPV4} "$set_name" &>/dev/null; then
            ipv4_sets_missing=$((ipv4_sets_missing + 1))
            ipv4_sets_list="${ipv4_sets_list} ${set_name}"
        fi
    done
    if [[ $ipv4_sets_missing -eq 0 ]]; then
        log_pass "NFT schema — all ${#NFTBAN_IPV4_SETS[@]} IPv4 sets exist"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "NFT schema — ${ipv4_sets_missing} IPv4 sets missing:${ipv4_sets_list}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # ── Check 3: IPv6 required sets exist (13 sets — WARN if missing) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local ipv6_sets_missing=0
    local ipv6_sets_list=""
    for set_name in "${!NFTBAN_IPV6_SETS[@]}"; do
        if ! nft list set ${NFTBAN_TABLE_IPV6} "$set_name" &>/dev/null; then
            ipv6_sets_missing=$((ipv6_sets_missing + 1))
            ipv6_sets_list="${ipv6_sets_list} ${set_name}"
        fi
    done
    if [[ $ipv6_sets_missing -eq 0 ]]; then
        log_pass "NFT schema — all ${#NFTBAN_IPV6_SETS[@]} IPv6 sets exist"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_warn "NFT schema — ${ipv6_sets_missing} IPv6 sets missing:${ipv6_sets_list}"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi

    # ── Check 4: Base chains exist (input/forward/output per table — FAIL) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local chains_missing=0
    local chains_list=""
    for chain_name in "${!NFTBAN_IPV4_CHAINS[@]}"; do
        if ! nft list chain ip nftban "$chain_name" &>/dev/null; then
            chains_missing=$((chains_missing + 1))
            chains_list="${chains_list} ip:${chain_name}"
        fi
    done
    for chain_name in "${!NFTBAN_IPV6_CHAINS[@]}"; do
        if ! nft list chain ip6 nftban "$chain_name" &>/dev/null; then
            chains_missing=$((chains_missing + 1))
            chains_list="${chains_list} ip6:${chain_name}"
        fi
    done
    if [[ $chains_missing -eq 0 ]]; then
        log_pass "NFT schema — all base chains exist (input/forward/output x2)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "NFT schema — ${chains_missing} chains missing:${chains_list}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # ── Check 5: Chain policies correct (input=drop, output=accept — FAIL) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if output=$(nftban_nft_validate_chains 2>&1); then
        log_pass "NFT schema — chain types, hooks, and policies correct"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "NFT schema — chain validation errors"
        log "  $output"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # ── Check 6: Set types match (ipv4_addr, inet_service, etc. — FAIL) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if output=$(nftban_nft_validate_set_flags 2>&1); then
        log_pass "NFT schema — set types and flags correct"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        # Differentiate ERROR (FAIL) from WARNING (pass with note)
        if echo "$output" | grep -q "^ERROR:"; then
            log_fail "NFT schema — set type/flag errors"
            log "  $output"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        else
            log_pass "NFT schema — set types correct (minor flag warnings)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        fi
    fi

    # ── Check 7: Rule order correct (blacklist before ct established — FAIL) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if output=$(nftban_nft_validate_rule_order 2>&1); then
        log_pass "NFT schema — rule order correct (blacklist before established)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "NFT schema — SECURITY: rule order incorrect!"
        log "  $output"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # ── Check 8: Named counters (v1.43.0) ──
    if declare -f nftban_nft_validate_named_counters >/dev/null 2>&1; then
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        if output=$(nftban_nft_validate_named_counters 2>&1); then
            log_pass "NFT schema — named counters validated (38 expected)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            # Named counters missing is a WARNING (anonymous counters still work)
            log_warn "NFT schema — named counters: some missing (non-critical)"
            [[ -n "$output" ]] && log "  $output"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        fi
    fi

    # ── Check 9: Module jump placement (v1.61.0) ──
    # Verifies placement-sensitive module jumps are BEFORE their anchors.
    # A jump AFTER its anchor means the module is functionally dead.
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local placement_errors=0
    local placement_details=""
    # v1.62.1: Primary anchors use NFTBAN_ANCHOR comment markers
    local _jmp_modules=(
        "ddos_sanity|NFTBAN_ANCHOR:ANCHOR_TRUSTED"
        "ddos_ban_enforce|NFTBAN_ANCHOR:ANCHOR_BAN"
        "ddos_penalty|NFTBAN_ANCHOR:ANCHOR_ESTABLISHED"
        "portscan_detection|NFTBAN_ANCHOR:ANCHOR_DETECT"
        "ddos_protection|NFTBAN_ANCHOR:ANCHOR_SERVICE"
        "ddos_prefix|NFTBAN_ANCHOR:ANCHOR_SERVICE"
        "http_bot_guard|NFTBAN_ANCHOR:ANCHOR_DETECT"
        "ddos_synproxy|NFTBAN_ANCHOR:ANCHOR_ESTABLISHED"
    )
    for _jmp_family in ip ip6; do
        local _jmp_chain_out
        _jmp_chain_out=$(nft -a list chain ${_jmp_family} nftban input 2>/dev/null) || continue
        local _jmp_entry _jmp_chain _jmp_anchor _jmp_idx _jmp_anc_idx
        for _jmp_entry in "${_jmp_modules[@]}"; do
            IFS='|' read -r _jmp_chain _jmp_anchor <<< "$_jmp_entry"
            _jmp_idx=$(echo "$_jmp_chain_out" | grep -n "jump ${_jmp_chain}" | cut -d: -f1 | head -1) || true
            [[ -z "$_jmp_idx" ]] && continue  # module not active, skip
            _jmp_anc_idx=$(echo "$_jmp_chain_out" | grep -n "${_jmp_anchor}" | cut -d: -f1 | head -1) || true
            if [[ -z "$_jmp_anc_idx" ]]; then
                placement_errors=$((placement_errors + 1))
                placement_details="${placement_details} ${_jmp_family}:${_jmp_chain}(anchor_missing)"
            elif [[ "$_jmp_idx" -gt "$_jmp_anc_idx" ]]; then
                placement_errors=$((placement_errors + 1))
                placement_details="${placement_details} ${_jmp_family}:${_jmp_chain}(after_anchor)"
            fi
        done
    done
    if [[ $placement_errors -eq 0 ]]; then
        log_pass "NFT schema — module jump placement correct (all active jumps before anchors)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "NFT schema — ${placement_errors} module jump(s) mispositioned:${placement_details}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# =============================================================================
# WHITELIST SAFETY TESTS (v1.15.1)
# =============================================================================
# Verifies critical system IPs are whitelisted to prevent self-lockout:
# - All server interface IPs (IPv4 + IPv6)
# - Loopback (127.0.0.1, ::1)
# - Default gateway
# - Active SSH port detection

# Check if IP is in whitelist nft set
# Usage: _whitelist_contains <ip>
_whitelist_contains() {
    local ip="$1"

    # Source config for table names
    source /etc/nftban/nftban.conf 2>/dev/null || true
    source /etc/nftban/nftban.conf.local 2>/dev/null || true
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"

    # v1.241: a KERNEL lookup (nft get element), not grep over the listing. The listing
    # grep missed every address covered by an interval (127.0.0.1 inside 127.0.0.0/8
    # reported "NOT in whitelist - CRITICAL" on lab2), matched substrings (1.2.3.4 in
    # 11.2.3.45) and was exposed to SIGPIPE under pipefail (grep -q on a large set).
    if [[ "$ip" =~ : ]]; then
        # $table_v6 must word-split (e.g. "ip6 nftban")
        # shellcheck disable=SC2086
        nft get element ${table_v6} whitelist_ipv6 "{ $ip }" &>/dev/null
    else
        # $table_v4 must word-split (e.g. "ip nftban")
        # shellcheck disable=SC2086
        nft get element ${table_v4} whitelist_ipv4 "{ $ip }" &>/dev/null
    fi
}

# v1.241: is <ip> on the daemon's published never-ban list? Since v1.238.4 (#1542)
# host-owned addresses are deliberately KEPT OUT of whitelist_ipv4/6; the never-ban
# exemption resolver protects them at the ban boundary (Backend.Ban refuses an exempt
# IP) and nftband publishes its resolved list to botscan/exempt.list (one IP or CIDR
# per line; cmd/nftband/main.go EnableExemptionGuard). Exact lines and IPv4 CIDRs are
# matched; host-owned addresses are published as exact lines.
# Returns 0 covered, 1 not covered, 2 list not readable (cannot verify).
_never_ban_covers() {
    local ip="$1" list="${NFTBAN_EXEMPT_LIST:-/var/lib/nftban/botscan/exempt.list}"
    local line net bits a b c d n m ipn
    [[ -r "$list" ]] || return 2
    if grep -qxF -- "$ip" "$list"; then
        return 0
    fi
    [[ "$ip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
    ipn=$(( (10#${BASH_REMATCH[1]} << 24) | (10#${BASH_REMATCH[2]} << 16) | (10#${BASH_REMATCH[3]} << 8) | 10#${BASH_REMATCH[4]} ))
    while IFS= read -r line; do
        [[ "$line" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)/([0-9]+)$ ]] || continue
        a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}; c=${BASH_REMATCH[3]}; d=${BASH_REMATCH[4]}; bits=${BASH_REMATCH[5]}
        (( 10#$bits <= 32 )) || continue
        net=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
        n=$(( 10#$bits == 0 ? 0 : (0xFFFFFFFF << (32 - 10#$bits)) & 0xFFFFFFFF ))
        m=$(( ipn & n ))
        (( m == (net & n) )) && return 0
    done < "$list"
    return 1
}

# v1.241: one row for a host-owned address: whitelisted, or protected by the never-ban
# guard, or a REAL lockout risk (FAIL). An unreadable list is "cannot verify" (skipped),
# never a pass.
# Usage: _host_ip_protection_row <label> <ip>
_host_ip_protection_row() {
    local label="$1" ip="$2" rc=0
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if _whitelist_contains "$ip"; then
        log_pass "${label} $ip is whitelisted"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        passed_ips+=("$ip")
        return 0
    fi
    _never_ban_covers "$ip" || rc=$?
    if [[ $rc -eq 0 ]]; then
        log_pass "${label} $ip is protected by the never-ban guard (host-owned addresses are kept out of the whitelist by design)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        passed_ips+=("$ip")
    elif [[ $rc -eq 2 ]]; then
        log_warn "${label} $ip — cannot verify: not whitelisted and the never-ban list (${NFTBAN_EXEMPT_LIST:-/var/lib/nftban/botscan/exempt.list}) is not readable (is nftband running? run as root)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    else
        log_fail "${label} $ip is neither whitelisted nor on the never-ban list - RISK OF LOCKOUT"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        failed_ips+=("$ip")
    fi
}

# Run whitelist safety validation tests
run_whitelist_safety_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "WHITELIST SAFETY TESTS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "Verifying critical system IPs are protected from self-lockout..."
    log ""

    local failed_ips=()
    local passed_ips=()

    # Test 1: Loopback 127.0.0.1 must be whitelisted
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if _whitelist_contains "127.0.0.1"; then
        log_pass "Loopback 127.0.0.1 is whitelisted"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        passed_ips+=("127.0.0.1")
    else
        log_fail "Loopback 127.0.0.1 NOT in whitelist - CRITICAL"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        failed_ips+=("127.0.0.1")
    fi

    # Test 2: IPv6 loopback ::1 must be whitelisted
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if _whitelist_contains "::1"; then
        log_pass "IPv6 loopback ::1 is whitelisted"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        passed_ips+=("::1")
    else
        log_fail "IPv6 loopback ::1 NOT in whitelist - CRITICAL"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        failed_ips+=("::1")
    fi

    # Test 3: every server IPv4 address must be protected from a ban
    # v1.241: whitelisted OR on the daemon never-ban list (host-owned addresses are kept
    # out of whitelist_ipv4/6 by design since v1.238.4 #1542); see _host_ip_protection_row.
    log ""
    log "─── Server Interface IPs ───"
    local server_ipv4
    server_ipv4=$(ip -4 addr show 2>/dev/null | grep -oP 'inet \K[\d.]+' | grep -v '^127\.' | sort -u || true)

    for ip in $server_ipv4; do
        _host_ip_protection_row "Server IPv4" "$ip"
    done

    # Test 4: every server IPv6 address (global scope) must be protected from a ban
    local server_ipv6
    server_ipv6=$(ip -6 addr show scope global 2>/dev/null | grep -oP 'inet6 \K[^/]+' | grep -v '^fe80' | grep -v '^::1' | sort -u || true)

    for ip in $server_ipv6; do
        _host_ip_protection_row "Server IPv6" "$ip"
    done

    # Test 5: Default gateway should be whitelisted (prevents routing issues)
    log ""
    log "─── Default Gateway ───"
    local gateway
    gateway=$(ip route 2>/dev/null | grep -E '^default' | awk '{print $3}' | head -1)

    if [[ -n "$gateway" ]]; then
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        if _whitelist_contains "$gateway"; then
            log_pass "Default gateway $gateway is whitelisted"
            TESTS_PASSED=$((TESTS_PASSED + 1))
            passed_ips+=("$gateway")
        elif _never_ban_covers "$gateway"; then
            # v1.241: the never-ban resolver includes the gateway (DetectSystemIPs).
            log_pass "Default gateway $gateway is protected by the never-ban guard"
            TESTS_PASSED=$((TESTS_PASSED + 1))
            passed_ips+=("$gateway")
        else
            log_warn "Default gateway $gateway NOT in whitelist (recommended)"
            # Not a failure, just a warning
            TESTS_PASSED=$((TESTS_PASSED + 1))
        fi
    else
        log_warn "No default gateway detected (skipping)"
    fi

    # Test 6: SSH Port Detection - verify active SSH port is allowed
    log ""
    log "─── SSH Port Safety ───"
    local ssh_port
    # Method 1: From sshd config
    if [[ -f /etc/ssh/sshd_config ]]; then
        ssh_port=$(grep -E '^Port\s+[0-9]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -1 || true)
    fi

    # Method 2: From ss/netstat
    if [[ -z "$ssh_port" ]]; then
        ssh_port=$(ss -tlnp 2>/dev/null | grep -E 'sshd|ssh' | grep -oP ':\K\d+' | head -1 || true)
    fi

    # Default to 22 if not detected
    ssh_port="${ssh_port:-22}"

    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    # $table_v4 must word-split (e.g. "ip nftban")
    # shellcheck disable=SC2086
    if nft list set ${table_v4} tcp_ports_in 2>/dev/null | grep -qw "$ssh_port"; then
        log_pass "SSH port $ssh_port is allowed in firewall"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_warn "SSH port $ssh_port not explicitly in tcp_ports_in (may be open by default)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi

    # Summary
    log ""
    log "─── Whitelist Safety Summary ───"
    log "Protected IPs: ${#passed_ips[@]}"
    if [[ ${#failed_ips[@]} -gt 0 ]]; then
        log_fail "UNPROTECTED IPs: ${#failed_ips[@]} - a ban of these addresses would not be refused; preview the fix: nftban whitelist-system --dry-run"
        for ip in "${failed_ips[@]}"; do
            log "  - $ip"
        done
    else
        log_pass "All critical IPs are protected"
    fi
}

# =============================================================================
# METRICS & EXPORTER VALIDATION
# =============================================================================
# Validates stats.json, dynamic.json, and exporter output integrity.
# Based on real bugs found during v1.56.0 testing:
#   - open_fds JSON corruption (pipefail + wc -l producing "0\n0")
#   - rate_per_minute bare decimal (.60 instead of 0.60)
#   - Extended/inventory data zeroed on live-only runs
#   - daemon.version showing "unknown" when inventory group not active
# =============================================================================

run_metrics_validation() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "METRICS & EXPORTER VALIDATION"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local metrics_dir="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/metrics"
    local stats_json="${metrics_dir}/stats.json"
    local dynamic_json="${metrics_dir}/dynamic.json"
    local inventory_json="${metrics_dir}/inventory.json"
    local combined_json="${metrics_dir}/combined.json"

    # Skip if jq not available
    if ! command -v jq &>/dev/null; then
        log_warn "jq not installed — skipping metrics validation"
        return 0
    fi

    # ── Test: stats.json exists and is valid JSON ──
    log ""
    log "─── stats.json Validity ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if [[ ! -f "$stats_json" ]]; then
        log_warn "stats.json not found at $stats_json (exporter may not have run)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    elif jq -e . "$stats_json" >/dev/null 2>&1; then
        log_pass "stats.json — valid JSON ($(wc -c < "$stats_json") bytes)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        local jq_err
        jq_err=$(jq . "$stats_json" 2>&1 | tail -1)
        log_fail "stats.json — INVALID JSON: $jq_err"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        # Cannot proceed with further stats.json tests
        return 0
    fi

    # ── Test: No bare decimals in stats.json (JSON spec violation) ──
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    # Match patterns like ": .60" or ": -.60" (bare decimals without leading zero)
    if grep -qE ':\s+(-)?\.([0-9])' "$stats_json" 2>/dev/null; then
        local bare_decimals
        bare_decimals=$(grep -oE ':\s+(-)?\.([0-9]+)' "$stats_json" | head -3)
        log_fail "stats.json — bare decimal(s) found (invalid JSON): $bare_decimals"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        log_pass "stats.json — no bare decimals (JSON number format correct)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi

    # ── Test: Required fields are populated (not zero/unknown on cached runs) ──
    log ""
    log "─── stats.json Required Fields ───"

    # firewall.sets_total should be > 0 if nftables is active
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local fw_sets
    fw_sets=$(jq -r '.firewall.sets_total // 0' "$stats_json" 2>/dev/null)
    if [[ "$fw_sets" -gt 0 ]] 2>/dev/null; then
        log_pass "firewall.sets_total = $fw_sets (populated)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif command -v nft &>/dev/null && nft list tables 2>/dev/null | grep -q nftban; then
        log_fail "firewall.sets_total = $fw_sets (zero despite active nftban tables)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        log_warn "firewall.sets_total = $fw_sets (nftban tables not loaded — OK)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    fi

    # server.nftban_version should not be "unknown"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local s_ver
    s_ver=$(jq -r '.server.nftban_version // "unknown"' "$stats_json" 2>/dev/null)
    if [[ "$s_ver" != "unknown" ]] && [[ "$s_ver" != "null" ]] && [[ -n "$s_ver" ]]; then
        log_pass "server.nftban_version = $s_ver"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "server.nftban_version = \"$s_ver\" (should show actual version)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # server.hostname should not be "unknown"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local s_host
    s_host=$(jq -r '.server.hostname // "unknown"' "$stats_json" 2>/dev/null)
    if [[ "$s_host" != "unknown" ]] && [[ "$s_host" != "null" ]] && [[ -n "$s_host" ]]; then
        log_pass "server.hostname = $s_host"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "server.hostname = \"$s_host\" (should show actual hostname)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # memory.open_fds should be a sane integer (not "0\n0", not negative)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local m_fds
    m_fds=$(jq -r '.memory.open_fds // 0' "$stats_json" 2>/dev/null)
    if [[ "$m_fds" =~ ^[0-9]+$ ]]; then
        log_pass "memory.open_fds = $m_fds (valid integer)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "memory.open_fds = \"$m_fds\" (expected integer, got corrupted value)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # daemon.status should be 0 or 1
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local d_status
    d_status=$(jq -r '.daemon.status // -1' "$stats_json" 2>/dev/null)
    if [[ "$d_status" == "0" ]] || [[ "$d_status" == "1" ]]; then
        log_pass "daemon.status = $d_status"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "daemon.status = \"$d_status\" (expected 0 or 1)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # ── Test: Cross-consistency with CLI ──
    log ""
    log "─── Metrics Cross-Consistency ───"

    # Compare stats.json blacklist total with nftban status
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local json_bans cli_bans
    json_bans=$(jq -r '.blacklist.total // 0' "$stats_json" 2>/dev/null)
    cli_bans=$(nftban status --quiet 2>/dev/null | grep -oP 'Active Bans:\s*\K\d+' || echo "")

    if [[ -z "$cli_bans" ]]; then
        # Try alternate format
        cli_bans=$(nftban blacklist count 2>/dev/null | grep -oP '\d+' | head -1 || echo "")
    fi

    if [[ -n "$cli_bans" ]] && [[ -n "$json_bans" ]]; then
        # Allow ±5% tolerance (bans can change between reads)
        local diff=$((json_bans - cli_bans))
        [[ $diff -lt 0 ]] && diff=$((-diff))
        local threshold=$(( (json_bans / 20) + 2 ))  # 5% + 2 for small counts

        if [[ $diff -le $threshold ]]; then
            log_pass "ban count consistency — stats.json=$json_bans, CLI=$cli_bans (delta=$diff, threshold=$threshold)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "ban count MISMATCH — stats.json=$json_bans, CLI=$cli_bans (delta=$diff > threshold=$threshold)"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    else
        log_warn "ban count cross-check skipped (stats.json=$json_bans, CLI=$cli_bans)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    fi

    # ── Test: Legacy compat JSON files (if NFTBAN_EXPORT_JSON enabled) ──
    log ""
    log "─── Legacy JSON Compat Files ───"

    for compat_file in "$dynamic_json" "$combined_json"; do
        local fname
        fname=$(basename "$compat_file")
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        if [[ ! -f "$compat_file" ]]; then
            log_warn "$fname not found (legacy compat may be disabled)"
            TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
        elif jq -e . "$compat_file" >/dev/null 2>&1; then
            log_pass "$fname — valid JSON ($(wc -c < "$compat_file") bytes)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "$fname — INVALID JSON"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    done

    # Verify dynamic.json has required top-level keys (legacy schema)
    if [[ -f "$dynamic_json" ]] && jq -e . "$dynamic_json" >/dev/null 2>&1; then
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        local required_keys=("daemon" "bans" "memory" "modules" "feeds" "network" "kernel")
        local missing_keys=()
        for key in "${required_keys[@]}"; do
            if ! jq -e ".$key" "$dynamic_json" >/dev/null 2>&1; then
                missing_keys+=("$key")
            fi
        done
        if [[ ${#missing_keys[@]} -eq 0 ]]; then
            log_pass "dynamic.json — all ${#required_keys[@]} required sections present"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "dynamic.json — missing sections: ${missing_keys[*]}"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    fi

    # Verify inventory.json (if it exists — hourly only)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if [[ ! -f "$inventory_json" ]]; then
        log_warn "inventory.json not found (generated hourly — may not exist yet)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    elif jq -e '.server.hostname' "$inventory_json" >/dev/null 2>&1; then
        log_pass "inventory.json — valid with server.hostname"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "inventory.json — missing server.hostname"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # ── Test: Login monitor config-status consistency ──
    log ""
    log "─── Login Monitor Status Consistency ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))

    local lm_conf_enabled="false"
    local lm_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/login/main.conf"
    # Check .local first (override), then base config
    if [[ -f "${lm_conf}.local" ]]; then
        lm_conf_enabled=$(grep -m1 '^LOGIN_ENABLED=' "${lm_conf}.local" 2>/dev/null | cut -d'"' -f2 || echo "false")
    fi
    if [[ "$lm_conf_enabled" != "true" ]] && [[ -f "$lm_conf" ]]; then
        lm_conf_enabled=$(grep -m1 '^LOGIN_ENABLED=' "$lm_conf" 2>/dev/null | cut -d'"' -f2 || echo "false")
    fi
    # Fallback: check legacy key
    if [[ "$lm_conf_enabled" != "true" ]]; then
        local alert_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/login/alerts.conf"
        for f in "${alert_conf}.local" "$alert_conf"; do
            if [[ -f "$f" ]]; then
                local v
                v=$(grep -m1 '^NFTBAN_LOGIN_ALERT_ENABLED=' "$f" 2>/dev/null | cut -d'"' -f2 || echo "")
                [[ "$v" == "true" ]] && lm_conf_enabled="true" && break
            fi
        done
    fi

    local lm_status_output
    lm_status_output=$(nftban login status 2>/dev/null || echo "")
    local lm_cli_active="false"
    if echo "$lm_status_output" | grep -qiE 'ACTIVE|ENABLED|running'; then
        lm_cli_active="true"
    fi

    if [[ "$lm_conf_enabled" == "$lm_cli_active" ]]; then
        log_pass "login monitor — config=$lm_conf_enabled matches CLI=$lm_cli_active"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif [[ "$lm_conf_enabled" == "true" ]] && [[ "$lm_cli_active" == "false" ]]; then
        log_fail "login monitor — config=enabled but CLI shows disabled (status display bug?)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        log_pass "login monitor — config=$lm_conf_enabled, CLI=$lm_cli_active (consistent)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi
}

# =============================================================================
# ALL CLI COMMANDS TEST (comprehensive)
# =============================================================================
# Automatically discovers and tests ALL cmd_*.sh files
# Tests: 1) File can be sourced  2) Help command works

run_all_cli_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "ALL CLI COMMANDS (comprehensive test)"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local cli_dir="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli"

    # Fallback for dev environment: resolve repo-relative cli/lib path
    # from the script's own location so this works on any clone.
    if [[ ! -d "$cli_dir" ]]; then
        local _self_dir
        _self_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
        cli_dir="${_self_dir}/../cli"
    fi

    if [[ ! -d "$cli_dir" ]]; then
        log_fail "CLI directory not found: $cli_dir"
        return 1
    fi

    local cmd_count=0
    local cmd_files=()

    # Collect all cmd_*.sh files
    for cmd_file in "$cli_dir"/cmd_*.sh; do
        [[ -f "$cmd_file" ]] || continue
        cmd_files+=("$cmd_file")
        cmd_count=$((cmd_count + 1))
    done

    log_info "Found $cmd_count CLI command files in $cli_dir"
    log ""

    # Test each command
    for cmd_file in "${cmd_files[@]}"; do
        local cmd_name
        cmd_name=$(basename "$cmd_file" .sh | sed 's/cmd_//' | sed 's/_/-/g')

        # Test help command (should never fail if script is valid)
        selftest_cmd "$cmd_name help" "nftban $cmd_name help 2>/dev/null || nftban $cmd_name --help 2>/dev/null || echo 'No help available'"
    done

    log ""
    log_info "Tested $cmd_count CLI commands"
}

# =============================================================================
# RUNTIME ANOMALY TESTS (v1.80)
# =============================================================================
# Checks that go beyond "does the command work?" into "is the system behaving
# sanely right now?" These detect:
#   - kernel truth ↔ validator agreement
#   - daemon stability (no restart loops)
#   - maintenance stability (no failures)
#   - pipeline health (snapshot continuity, if PIPELINE_ENABLED)
#   - BotGuard kernel objects (if module enabled)
#   - source binding truth (parsers bound to real paths)
#   - log anomaly patterns (panic, fatal, unbound variable)
#
# These tests are read-only, lightweight, and operator-safe.
# Added in v1.80 Phase E as part of the truth/observability work.

run_runtime_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "RUNTIME ANOMALY CHECKS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # --- 1. Validator kernel truth ---
    log ""
    log "─── Kernel Truth ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local validator_status
    validator_status=$(/usr/lib/nftban/bin/nftban-validate --json 2>/dev/null | jq -r '.status' 2>/dev/null || echo "error")
    if [[ "$validator_status" == "protected" ]]; then
        log_pass "kernel truth — validator reports PROTECTED"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    elif [[ "$validator_status" == "degraded" ]]; then
        log_warn "kernel truth — validator reports DEGRADED"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "kernel truth — validator reports $validator_status"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Check both families have FINAL anchor via direct kernel query.
    # Note: validator --json uses HealthOutput schema which does not include
    # per-family anchor details. Check kernel directly.
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local _final_ipv4=false _final_ipv6=false
    nft list chain ip nftban input 2>/dev/null | grep -q "ANCHOR_FINAL" && _final_ipv4=true
    nft list chain ip6 nftban input 2>/dev/null | grep -q "ANCHOR_FINAL" && _final_ipv6=true
    if [[ "$_final_ipv4" == "true" && "$_final_ipv6" == "true" ]]; then
        log_pass "kernel truth — FINAL anchor present on both families"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "kernel truth — FINAL anchor missing (ipv4=$_final_ipv4 ipv6=$_final_ipv6)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # --- INV-CONS-001: CLI truth surface agrees with Go validator ---
    # Added 2026-04-13 as part of B80-1 truth consolidation (see test
    # tests/test_validate_structure_is_shim.sh for the static guard).
    # The top-level `nftban status --json` output MUST agree with the Go
    # validator on the protection state. Divergence is a consistency-axis
    # violation (INV-CONS-001) and MUST be a smoke failure, not a warning.
    #
    # Extraction hierarchy (intended truth order):
    #   .status           — canonical key name (not currently emitted at top level)
    #   .protection_state — alternate canonical key (not currently emitted)
    #   .state            — ACTUAL key emitted by output_json() in cmd_status.sh
    #                       as of 2026-04-13 (see cmd_status.sh:1562)
    #
    # NOTE: .health is deliberately EXCLUDED from this chain because
    # cmd_status.sh emits .health as a NESTED OBJECT ({"status":"healthy",...}),
    # not a string. Including it in the jq // chain would short-circuit to the
    # object (truthy) before reaching .state, producing the wrong value.
    #
    # The fall-through order is preserved so that if the shell key is later
    # renamed to the canonical .status / .protection_state, this test
    # automatically picks up the rename without code change.
    # Comparison is uppercase-normalized to handle case differences between
    # the Go validator ("protected"/"degraded"/"down") and the shell side
    # ("PROTECTED"/"DEGRADED"/"DOWN").
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local cli_status_json cli_state validator_state
    cli_status_json=$(nftban status --json 2>/dev/null || echo "")
    cli_state=$(printf '%s' "$cli_status_json" | jq -r '.status // .protection_state // .state // empty' 2>/dev/null | tr '[:lower:]' '[:upper:]')
    validator_state=$(/usr/lib/nftban/bin/nftban-validate --json 2>/dev/null | jq -r '.status // empty' 2>/dev/null | tr '[:lower:]' '[:upper:]')

    if [[ -z "$cli_state" ]]; then
        log_fail "INV-CONS-001 — nftban status --json has no state key (.status/.protection_state/.state all missing)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ -z "$validator_state" ]]; then
        log_fail "INV-CONS-001 — nftban-validate --json has no .status field"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ "$cli_state" == "$validator_state" ]]; then
        log_pass "INV-CONS-001 — nftban status ($cli_state) agrees with validator ($validator_state)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "INV-CONS-001 — nftban status=$cli_state, validator=$validator_state (DIVERGENCE)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # --- 2. Daemon stability ---
    log ""
    log "─── Daemon Stability ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    if systemctl is-active --quiet nftband 2>/dev/null; then
        log_pass "daemon — nftband is active"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "daemon — nftband is NOT active"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Check for unexpected restarts in the last hour
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local restart_count
    restart_count=$(journalctl -u nftband --since "1 hour ago" 2>/dev/null | grep -c "Started nftband"; true)
    if [[ "$restart_count" -le 1 ]]; then
        log_pass "daemon — $restart_count restart(s) in last hour (normal)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "daemon — $restart_count restarts in last hour (possible restart loop)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # --- 3. Maintenance stability ---
    log ""
    log "─── Maintenance Stability ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local maint_fail
    maint_fail=$(journalctl -u nftban-maintenance.service --since "1 hour ago" 2>/dev/null | grep -cE "Failed|unbound"; true)
    if [[ "$maint_fail" -eq 0 ]]; then
        log_pass "maintenance — 0 failures in last hour"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "maintenance — $maint_fail failure(s) in last hour"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # --- 4. Pipeline health (if enabled) ---
    log ""
    log "─── Pipeline Health ───"
    local pipeline_enabled
    pipeline_enabled=$(grep -q 'PIPELINE_ENABLED.*true' /etc/nftban/conf.d/login/main.conf.local 2>/dev/null && echo "true" || echo "false")

    if [[ "$pipeline_enabled" == "true" ]]; then
        # Check pipeline init lines exist in current boot
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        local pipeline_init
        pipeline_init=$(journalctl -u nftband -b 2>/dev/null | grep -c "pipeline: initialized"; true)
        if [[ "$pipeline_init" -ge 1 ]]; then
            log_pass "pipeline — initialized ($pipeline_init init(s) this boot)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "pipeline — PIPELINE_ENABLED=true but no init lines found"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi

        # Check snapshot continuity (should emit every 5 min)
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        local snapshot_count
        snapshot_count=$(journalctl -u nftband --since "15 minutes ago" 2>/dev/null | grep -c "\[PIPELINE\] effective=" ; true)
        if [[ "$snapshot_count" -ge 2 ]]; then
            log_pass "pipeline — $snapshot_count snapshot(s) in last 15 min (expected ≥2)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        elif [[ "$snapshot_count" -ge 1 ]]; then
            log_warn "pipeline — $snapshot_count snapshot in last 15 min (expected ≥2, may be recent restart)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "pipeline — 0 snapshots in last 15 min (pipeline may have stopped)"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi

        # Check effective-axis state is sane (not FAILING without high volume)
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        local last_effective
        last_effective=$(journalctl -u nftband --since "15 minutes ago" 2>/dev/null | grep "\[PIPELINE\] effective=" | tail -1 | grep -oE "effective=[A-Z]+" | cut -d= -f2 || echo "UNKNOWN")
        if [[ "$last_effective" == "ACTIVE" || "$last_effective" == "DEGRADED" ]]; then
            log_pass "pipeline — effective-axis state: $last_effective"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        elif [[ "$last_effective" == "FAILING" ]]; then
            log_warn "pipeline — effective-axis state: FAILING (investigate)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_warn "pipeline — effective-axis state: $last_effective (no recent snapshot)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        fi
    else
        log "  Pipeline not enabled (PIPELINE_ENABLED != true) — skipping pipeline checks"
    fi

    # --- 5. BotGuard kernel objects (if module enabled) ---
    log ""
    log "─── BotGuard Objects ───"
    local bg_enabled
    bg_enabled=$(nftban botguard status 2>/dev/null | grep -c "Module:.*ENABLED" ; true)

    if [[ "$bg_enabled" -ge 1 ]]; then
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        # Check set existence using direct nft exit code (PROBE-CORRECTNESS-RULE)
        local bg_sets_ok=0
        local bg_sets_missing=0
        for setname in http_bot_suspect http_bot_pending http_bot_allow http_bot_grey http_bot_ban http_bot_emergency; do
            if nft list set ip nftban "$setname" >/dev/null 2>&1; then
                bg_sets_ok=$((bg_sets_ok + 1))
            else
                bg_sets_missing=$((bg_sets_missing + 1))
            fi
        done

        if [[ "$bg_sets_missing" -eq 0 ]]; then
            log_pass "botguard — all 6 IPv4 sets present ($bg_sets_ok/6)"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "botguard — $bg_sets_missing of 6 IPv4 sets MISSING"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi

        # Check jump rule
        TESTS_TOTAL=$((TESTS_TOTAL + 1))
        if nft list chain ip nftban input 2>/dev/null | grep "http_bot_guard" >/dev/null 2>&1; then
            log_pass "botguard — jump rule present in input chain"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            log_fail "botguard — jump rule MISSING from input chain"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    else
        log "  BotGuard not enabled — skipping BotGuard checks"
    fi

    # --- 6. Source binding truth ---
    log ""
    log "─── Source Binding ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local distroconf_loaded
    distroconf_loaded=$(journalctl -u nftband -b 2>/dev/null | grep -c "distroconf loaded:"; true)
    if [[ "$distroconf_loaded" -ge 1 ]]; then
        log_pass "source binding — distroconf loaded ($distroconf_loaded init(s))"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_warn "source binding — no distroconf loaded line found (older binary or loader failed)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi

    # Check for MISSING sources (sources that should exist but path didn't resolve)
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local missing_sources
    missing_sources=$(journalctl -u nftband -b 2>/dev/null | grep -c "state=MISSING"; true)
    if [[ "$missing_sources" -eq 0 ]]; then
        log_pass "source binding — 0 MISSING sources"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_warn "source binding — $missing_sources source(s) in MISSING state"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi

    # --- 7. Log anomaly patterns ---
    log ""
    log "─── Log Anomalies ───"
    TESTS_TOTAL=$((TESTS_TOTAL + 1))
    local panic_count fatal_count unbound_count
    panic_count=$(journalctl -u nftband --since "1 hour ago" 2>/dev/null | grep -ci "panic"; true)
    fatal_count=$(journalctl -u nftband --since "1 hour ago" 2>/dev/null | grep -ci "fatal"; true)
    unbound_count=$(journalctl -u nftband --since "1 hour ago" -u nftban-maintenance.service 2>/dev/null | grep -ci "unbound variable"; true)

    local anomaly_total=$((panic_count + fatal_count + unbound_count))
    if [[ "$anomaly_total" -eq 0 ]]; then
        log_pass "log anomalies — 0 panic/fatal/unbound in last hour"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        log_fail "log anomalies — panic=$panic_count fatal=$fatal_count unbound=$unbound_count in last hour"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# Additional status commands (not in quick test)
run_extended_status_tests() {
    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "EXTENDED STATUS CHECKS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    selftest_cmd "module status" "nftban module summary"
    selftest_cmd "services status" "nftban services status"
    selftest_cmd "health summary" "nftban health summary"
    selftest_cmd "timers status" "nftban timers status 2>/dev/null || nftban timers list"
    selftest_cmd "fhs check" "nftban fhs check 2>/dev/null || nftban fhs status"
    selftest_cmd "geoip status" "nftban geoip status 2>/dev/null || echo 'GeoIP not configured'"
    selftest_cmd "cloudflare status" "nftban cloudflare status 2>/dev/null || echo 'Cloudflare not configured'"
    selftest_cmd "nftables status" "nftban nftables status 2>/dev/null || nftban nftables list"
}

# =============================================================================
# REPORT GENERATION
# =============================================================================

generate_report() {
    local duration_sec="${1:-0}"
    local duration_str
    if [[ $duration_sec -ge 60 ]]; then
        duration_str="$((duration_sec / 60))m $((duration_sec % 60))s"
    else
        duration_str="${duration_sec}s"
    fi

    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "SMOKE TEST RESULTS"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log ""
    log "Total Tests:     $TESTS_TOTAL"
    log "${GREEN}Passed:          $TESTS_PASSED${NC}"
    log "${RED}Failed:          $TESTS_FAILED${NC}"
    log "${RED}Timeouts:        $TESTS_TIMEOUT${NC}"
    log "${YELLOW}Skipped:         $TESTS_SKIPPED${NC}"
    log "${RED}Orphan Traces:   $TESTS_ORPHANS${NC}"
    log ""

    local pass_rate=0
    [[ $TESTS_TOTAL -gt 0 ]] && pass_rate=$((TESTS_PASSED * 100 / TESTS_TOTAL))

    log "Pass Rate:       ${pass_rate}%"
    log "Duration:        ${duration_str}"
    log ""
    log "Log file:        $SMOKE_LOG"
    log "Trace log:       $TRACE_LOG"
    log ""

    # Final verdict (completion marker handled by trap)
    local total_problems=$((TESTS_FAILED + TESTS_TIMEOUT + TESTS_ORPHANS))

    if [[ $total_problems -eq 0 ]]; then
        log "${GREEN}✅ ALL SMOKE TESTS PASSED${NC}"
        return 0
    else
        log "${RED}❌ SMOKE TEST FAILED ($total_problems problems)${NC}"
        return 1
    fi
}

# =============================================================================
# EMAIL REPORT
# =============================================================================

send_email_report() {
    # Send self-test results via email
    # Uses nftban mail infrastructure for delivery
    local recipient="$1"

    [[ -z "$recipient" ]] && return 0

    log ""
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    log "SENDING EMAIL REPORT"
    log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Determine result status for subject
    local total_problems=$((TESTS_FAILED + TESTS_TIMEOUT + TESTS_ORPHANS))
    local status_emoji status_text
    if [[ $total_problems -eq 0 ]]; then
        status_emoji="✅"
        status_text="PASSED"
    else
        status_emoji="❌"
        status_text="FAILED"
    fi

    local pass_rate=0
    [[ $TESTS_TOTAL -gt 0 ]] && pass_rate=$((TESTS_PASSED * 100 / TESTS_TOTAL))

    # Build subject line
    local hostname
    hostname=$(hostname -f 2>/dev/null || hostname)
    local subject="${status_emoji} NFTBan Self-Test ${status_text} - ${hostname} (${pass_rate}% pass rate)"

    # Build plain text body (strip ANSI colors from log)
    local body
    body=$(cat <<BODY
NFTBan Self-Test Report
========================
Host: ${hostname}
Date: $(date '+%Y-%m-%d %H:%M:%S %Z')
Version: $(nftban version 2>/dev/null | head -1 || echo "unknown")

Results Summary
---------------
Total Tests:   ${TESTS_TOTAL}
Passed:        ${TESTS_PASSED}
Failed:        ${TESTS_FAILED}
Timeouts:      ${TESTS_TIMEOUT}
Orphan Traces: ${TESTS_ORPHANS}

Pass Rate:     ${pass_rate}%
Status:        ${status_text}

Log File: ${SMOKE_LOG}

---
NFTBan Self-Test Suite v${SCRIPT_VERSION}
Open-source Linux IPS and nftables firewall manager
https://nftban.com
BODY
)

    # Try to send via nftban mail infrastructure
    local lib_dir="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"
    if [[ -f "${lib_dir}/core/nftban_mail.sh" ]]; then
        # shellcheck source=/dev/null
        source "${lib_dir}/core/nftban_mail.sh" 2>/dev/null || true
    fi

    # Use nftban_mail_send if available, otherwise fallback to mail command
    if declare -f nftban_mail_send &>/dev/null; then
        if echo "$body" | nftban_mail_send - "$recipient" "$subject" 2>/dev/null; then
            log_pass "Email report sent to ${recipient}"
            return 0
        fi
    fi

    # Fallback: try sendmail directly
    if command -v sendmail &>/dev/null; then
        {
            echo "To: ${recipient}"
            echo "Subject: ${subject}"
            echo "Content-Type: text/plain; charset=utf-8"
            echo ""
            echo "$body"
        } | sendmail -t 2>/dev/null && {
            log_pass "Email report sent to ${recipient} (via sendmail)"
            return 0
        }
    fi

    # Fallback: try mail command
    if command -v mail &>/dev/null; then
        echo "$body" | mail -s "$subject" "$recipient" 2>/dev/null && {
            log_pass "Email report sent to ${recipient} (via mail)"
            return 0
        }
    fi

    log_fail "Could not send email report - no mail transport available"
    log_warn "Install sendmail or mailx, or configure SMTP in /etc/nftban/conf.d/mail.conf"
    return 1
}

# =============================================================================
# USAGE
# =============================================================================

usage() {
    cat <<EOF
NFTBan Self-Test Suite v${SCRIPT_VERSION}

Usage: $0 [OPTIONS]

Options:
  --quick             Run quick test (core commands only: version, help, status)
  --full              Run standard test suite (default) - key modules + lifecycle
  --all               Run ALL CLI commands test (43 commands) - comprehensive
  --detailed          Same as --all
  --lifecycle         Run ban lifecycle tests only (ban/unban + whitelist)
  --check             Just check trace log for orphaned traces
  --stats             Show trace statistics
  --email <address>   Send test results via email to specified address
  --help              Show this help

Test Modes:
  quick     = 3 tests    (version, help, status)
  full      = ~50 tests  (core + binary integrity + modules + stats + search + help + protection + schema validation + lifecycle + nft validation)
  all       = 74+ tests  (every cmd_*.sh + binary integrity + extended status + protection + schema validation + lifecycle + nft validation)
  lifecycle = 12 tests   (ban/unban + whitelist add/remove, IPv4 + IPv6)

Validation Tests (included in full/all):
  - Binary Integrity: verifies Go binaries are valid ELF executables
  - NFT Schema: validates tables, sets, chains, types, rule order vs canonical schema
  - Feeds IPv4/IPv6: verifies CIDRs loaded in blacklist sets
  - Geoban IPv4/IPv6: verifies country CIDRs loaded in blacklist sets

Examples:
  $0                              # Run full self-test (~32 commands)
  $0 --quick                      # Quick core test (3 commands)
  $0 --all                        # Test ALL 43+ CLI commands + lifecycle
  $0 --lifecycle                  # Ban lifecycle tests only
  $0 --check                      # Check for stuck scripts
  $0 --email admin@example.com    # Run full test and email results
  $0 --quick --email ops@co.com   # Quick test with email report

EOF
}

# =============================================================================
# MAIN
# =============================================================================

main() {
    local mode="full"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quick|-q)
                mode="quick"
                shift
                ;;
            --full|-f)
                mode="full"
                shift
                ;;
            --all|-a|--detailed)
                mode="all"
                shift
                ;;
            --lifecycle|-l)
                mode="lifecycle"
                shift
                ;;
            --check|-c)
                mode="check"
                shift
                ;;
            --stats|-s)
                mode="stats"
                shift
                ;;
            --email|-e)
                shift
                if [[ $# -eq 0 || "$1" == -* ]]; then
                    echo "ERROR: --email requires an email address argument" >&2
                    usage
                    exit 1
                fi
                EMAIL_RECIPIENT="$1"
                shift
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1"
                usage
                exit 1
                ;;
        esac
    done

    # Check root
    if [[ $EUID -ne 0 ]]; then
        log_warn "Not running as root - some tests may fail"
    fi

    # Handle check-only mode
    if [[ "$mode" == "check" ]]; then
        echo "Checking trace log for orphaned traces..."
        source /usr/lib/nftban/helpers/nftban_trace.sh 2>/dev/null || true
        nftban_trace_find_orphans 5
        exit $?
    fi

    # Handle stats mode
    if [[ "$mode" == "stats" ]]; then
        echo "Trace statistics..."
        source /usr/lib/nftban/helpers/nftban_trace.sh 2>/dev/null || true
        nftban_trace_stats
        exit $?
    fi

    # Run self-tests
    banner
    log ""

    # Track start time for duration calculation
    local SMOKE_START_TS
    SMOKE_START_TS=$(date +%s)

    # Clear start marker with ISO timestamp
    log "═══════════════════════════════════════════════════════════════════"
    log "═══ SELFTEST_START: $(date -Is) ═══"
    log "═══════════════════════════════════════════════════════════════════"
    log "Mode: $mode"
    log "Log:  $SMOKE_LOG"
    log ""

    # Trap to ensure completion marker prints even on failure/interrupt
    trap '_smoke_cleanup $?' EXIT INT TERM

    # Enable tracing
    enable_trace

    # Run tests based on mode
    case "$mode" in
        quick)
            CURRENT_TIMEOUT=$QUICK_TIMEOUT
            run_core_tests
            ;;
        full)
            run_core_tests
            run_runtime_tests
            selftest_binary_integrity
            selftest_auditor_acls
            run_module_tests
            run_stats_tests
            run_search_tests
            run_help_tests
            run_protection_tests
            run_nft_schema_validation
            run_lifecycle_tests
            run_port_lifecycle_tests
            run_port_allow_lifecycle_tests
            run_feeds_nft_validation
            run_geoban_nft_validation
            run_whitelist_safety_tests
            run_metrics_validation
            ;;
        all)
            # Comprehensive: test ALL CLI commands
            run_core_tests
            run_runtime_tests
            selftest_binary_integrity
            selftest_auditor_acls
            run_all_cli_tests        # Tests all 43 cmd_*.sh files
            run_extended_status_tests
            run_protection_tests
            run_nft_schema_validation
            run_lifecycle_tests
            run_port_lifecycle_tests
            run_port_allow_lifecycle_tests
            run_feeds_nft_validation
            run_geoban_nft_validation
            run_whitelist_safety_tests
            run_metrics_validation
            ;;
        lifecycle)
            run_lifecycle_tests
            ;;
    esac

    # Check for orphans (count stored in TESTS_ORPHANS)
    check_orphans || true

    # Disable tracing
    disable_trace

    # Calculate duration (using SMOKE_START_TS set earlier, for trap compatibility)
    local duration_sec
    duration_sec=$(( $(date +%s) - SMOKE_START_TS ))

    # Generate report with duration
    local report_exit=0
    generate_report "$duration_sec" || report_exit=$?

    # Send email report if requested
    if [[ -n "$EMAIL_RECIPIENT" ]]; then
        send_email_report "$EMAIL_RECIPIENT"
    fi

    # Exit with report status (trap will print completion marker)
    exit $report_exit
}

# Run if executed directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
