#!/usr/bin/env bash
# =============================================================================
# NFTBan - Debug Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Debug and troubleshooting tools
#
# meta:name="cmd_debug"
# meta:type="cli"
# meta:header="Debug Command"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Debug tools: trace enable/disable, log viewing, diagnostics"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-12-04"
# meta:updated_date="2025-12-04"
# =============================================================================

set -Eeuo pipefail

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"
[[ -z "${NFTBAN_CONFIG_DIR:-}" ]] && readonly NFTBAN_CONFIG_DIR="/etc/nftban"

# v1.167 PR-2 (B): load the JSON helper so the no-jq JSON fallback below can
# escape free-form string fields ($trace_log path, $log_level) via
# json_escape(). Guarded + best-effort: if the helper is absent we fall back
# to raw interpolation (unchanged pre-v1.167 behaviour).
if [[ -f "${NFTBAN_LIB_DIR}/helpers/json_output.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/helpers/json_output.sh" 2>/dev/null || true
fi

# Prevent double-loading
[[ -n "${CMD_DEBUG_LOADED:-}" ]] && return 0
readonly CMD_DEBUG_LOADED=1

# SEC-P1-2 (duplicate-redactor retirement, P-retire-1): scrub secrets from debug output through the
# SHARED redaction authority, not a local sed. The previous raw sed matched PASSWORD but not PASS
# (leaking NFTBAN_SMTP_PASS / connector *_PASS) and matched bare KEY (over-redacting KAFKA_PARTITION_KEY).
# v1.241 P1: readiness = all three IN THIS SHELL (_NFTBAN_REDACT_LOADED is never exported,
# the function, a non-empty pattern array). An inherited function — possibly a stale
# v1.240 `|| cat` body exported by a parent — never counts: the lib is re-sourced, which
# replaces it. A failure returns 3 (marker only); `nftban debug dump` returns 3.
_debug_scrub_stream() {
    if [[ -z "${_NFTBAN_REDACT_LOADED:-}" || -z "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       || ! declare -F nftban_redact_stream >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null || true
        fi
    fi
    # SEC-P1-2 P-retire-2: FAIL-CLOSED — never `cat` raw config/env through when the redactor is
    # unavailable (that was a silent full-leak of debug output). Drain+discard stdin, emit marker.
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_stream >/dev/null 2>&1; then
        local rc=0
        nftban_redact_stream || rc=$?
        [[ $rc -eq 0 ]] || return 3
        return 0
    fi
    cat >/dev/null 2>&1
    printf '%s\n' '[REDACTION-UNAVAILABLE: do not share]'
    echo '[SECURITY][ERROR] nftban_redact.sh unavailable — redaction skipped, content suppressed' >&2
    return 3
}

# =============================================================================
# COMMAND HANDLER
# =============================================================================

nftban_cmd_debug() {
    local subcommand="${1:-status}"
    shift || true

    # Source output module for banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        nftban_banner
    fi
    echo ""

    case "$subcommand" in
        status)
            nftban_debug_status
            ;;
        enable|on)
            nftban_debug_enable "$@"
            ;;
        disable|off)
            nftban_debug_disable "$@"
            ;;
        trace)
            nftban_debug_trace "$@"
            ;;
        logs|log)
            nftban_debug_logs "$@"
            ;;
        dump)
            nftban_debug_dump "$@"
            ;;
        botguard)
            nftban_debug_botguard "$@"
            ;;
        help|--help|-h)
            nftban_cmd_debug_usage
            ;;
        *)
            echo "ERROR: Unknown subcommand: $subcommand" >&2
            nftban_cmd_debug_usage
            return 1
            ;;
    esac
}

# =============================================================================
# STATUS
# =============================================================================

# shellcheck disable=SC2120  # Function accepts optional arguments
nftban_debug_status() {
    local json_mode=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j) json_mode=1; shift ;;
            *) shift ;;
        esac
    done

    # Check current trace status from config
    local trace_enabled="false"
    local trace_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/debug_trace.log"
    local log_level="INFO"

    if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
        trace_enabled=$(grep -E '^NFTBAN_DEBUG_TRACE=' "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null | cut -d'"' -f2 || echo "false")
        trace_log=$(grep -E '^NFTBAN_DEBUG_TRACE_LOG=' "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null | cut -d'"' -f2 || echo "${NFTBAN_LOG_DIR:-/var/log/nftban}/debug_trace.log")
        log_level=$(grep -E '^NFTBAN_LOG_LEVEL=' "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null | cut -d'"' -f2 || echo "INFO")
    fi

    # JSON output mode
    if [[ $json_mode -eq 1 ]]; then
        local trace_size="0"
        local trace_lines=0
        local start_count=0
        local end_count=0
        if [[ -f "$trace_log" ]]; then
            trace_size=$(du -b "$trace_log" 2>/dev/null | cut -f1 || echo "0")
            trace_lines=$(wc -l < "$trace_log" 2>/dev/null || echo 0)
            start_count=$(grep -c '\[START\]' "$trace_log" 2>/dev/null || true)
            start_count=${start_count:-0}
            end_count=$(grep -c '\[END\]' "$trace_log" 2>/dev/null || true)
            end_count=${end_count:-0}
        fi
        local orphans=$((start_count - end_count))
        [[ $orphans -lt 0 ]] && orphans=0
        # v1.167 PR-2 (B): escape the free-form string fields so a path or
        # log-level value containing a quote/backslash/newline cannot break
        # the hand-built JSON in this no-jq fallback.
        local trace_log_esc="$trace_log"
        local log_level_esc="$log_level"
        if declare -f json_escape >/dev/null 2>&1; then
            trace_log_esc=$(json_escape "$trace_log")
            log_level_esc=$(json_escape "$log_level")
        fi
        echo "{\"trace_enabled\":$([ "$trace_enabled" == "true" ] && echo true || echo false),\"trace_log\":\"$trace_log_esc\",\"trace_size_bytes\":$trace_size,\"trace_entries\":$trace_lines,\"log_level\":\"$log_level_esc\",\"start_count\":$start_count,\"end_count\":$end_count,\"potential_orphans\":$orphans,\"timestamp\":\"$(date -Iseconds)\"}"
        return 0
    fi

    echo "NFTBan Debug Status"
    echo "==================="
    echo ""

    # Display status
    echo "Debug Trace:"
    if [[ "$trace_enabled" == "true" ]]; then
        echo "  Status:     ✅ ENABLED"
    else
        echo "  Status:     ⚪ Disabled"
    fi
    echo "  Log file:   $trace_log"

    if [[ -f "$trace_log" ]]; then
        local trace_size
        trace_size=$(du -h "$trace_log" 2>/dev/null | cut -f1)
        local trace_lines
        trace_lines=$(wc -l < "$trace_log" 2>/dev/null || echo 0)
        echo "  Log size:   $trace_size ($trace_lines entries)"
    else
        echo "  Log size:   (no log file yet)"
    fi

    echo ""
    echo "Log Level:    $log_level"
    echo ""

    # Show orphan check
    if [[ -f "$trace_log" ]] && [[ "$trace_enabled" == "true" ]]; then
        echo "Recent Trace Activity:"
        echo "─────────────────────────────────────────"
        local start_count end_count
        start_count=$(grep -c '\[START\]' "$trace_log" 2>/dev/null || true)
        start_count=${start_count:-0}
        end_count=$(grep -c '\[END\]' "$trace_log" 2>/dev/null || true)
        end_count=${end_count:-0}
        echo "  START entries: $start_count"
        echo "  END entries:   $end_count"

        if [[ $start_count -gt $end_count ]]; then
            local diff=$((start_count - end_count))
            echo "  ⚠️  Potential orphans: $diff (run 'nftban debug trace orphans' to check)"
        else
            echo "  ✅ No orphaned traces detected"
        fi
    fi

    echo ""
    echo "Commands:"
    echo "  nftban debug enable     Enable debug trace"
    echo "  nftban debug disable    Disable debug trace"
    echo "  nftban debug trace      View trace log"
    echo "  nftban debug logs       View main log"
}

# =============================================================================
# ENABLE/DISABLE
# =============================================================================

nftban_debug_enable() {
    local what="${1:-trace}"
    local config_file="${NFTBAN_CONFIG_DIR}/nftban.conf"

    case "$what" in
        trace|all)
            echo "Enabling debug trace..."

            if [[ ! -f "$config_file" ]]; then
                echo "ERROR: Config file not found: $config_file" >&2
                return 1
            fi

            # Check if already enabled
            if grep -q '^NFTBAN_DEBUG_TRACE="true"' "$config_file" 2>/dev/null; then
                echo "Debug trace is already enabled"
                return 0
            fi

            # Update config
            if grep -q '^NFTBAN_DEBUG_TRACE=' "$config_file"; then
                sed -i 's/^NFTBAN_DEBUG_TRACE="false"/NFTBAN_DEBUG_TRACE="true"/' "$config_file"
            else
                echo 'NFTBAN_DEBUG_TRACE="true"' >> "$config_file"
            fi

            # Ensure log directory exists
            local log_dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
            mkdir -p "$log_dir" 2>/dev/null || true

            echo ""
            echo "✅ Debug trace ENABLED"
            echo ""
            echo "What happens now:"
            echo "  - Each script logs START/END with unique trace ID"
            echo "  - Log file: ${NFTBAN_LOG_DIR:-/var/log/nftban}/debug_trace.log"
            echo "  - Check for stuck scripts: nftban debug trace orphans"
            echo ""
            echo "To disable: nftban debug disable"
            ;;

        verbose)
            echo "Enabling verbose logging..."
            if grep -q '^NFTBAN_LOG_LEVEL=' "$config_file"; then
                sed -i 's/^NFTBAN_LOG_LEVEL="[^"]*"/NFTBAN_LOG_LEVEL="DEBUG"/' "$config_file"
            else
                echo 'NFTBAN_LOG_LEVEL="DEBUG"' >> "$config_file"
            fi
            echo "✅ Log level set to DEBUG"
            ;;

        *)
            echo "Unknown debug type: $what"
            echo "Options: trace, verbose, all"
            return 1
            ;;
    esac
}

nftban_debug_disable() {
    local what="${1:-trace}"
    local config_file="${NFTBAN_CONFIG_DIR}/nftban.conf"

    case "$what" in
        trace|all)
            echo "Disabling debug trace..."

            if [[ ! -f "$config_file" ]]; then
                echo "ERROR: Config file not found: $config_file" >&2
                return 1
            fi

            # Update config
            if grep -q '^NFTBAN_DEBUG_TRACE=' "$config_file"; then
                sed -i 's/^NFTBAN_DEBUG_TRACE="true"/NFTBAN_DEBUG_TRACE="false"/' "$config_file"
            fi

            echo "✅ Debug trace DISABLED"
            ;;

        verbose)
            echo "Resetting log level to INFO..."
            if grep -q '^NFTBAN_LOG_LEVEL=' "$config_file"; then
                sed -i 's/^NFTBAN_LOG_LEVEL="DEBUG"/NFTBAN_LOG_LEVEL="INFO"/' "$config_file"
            fi
            echo "✅ Log level set to INFO"
            ;;

        *)
            echo "Unknown debug type: $what"
            return 1
            ;;
    esac
}

# =============================================================================
# TRACE SUBCOMMANDS
# =============================================================================

nftban_debug_trace() {
    local subcommand="${1:-recent}"
    shift || true

    # Source trace library
    if [[ -f "${NFTBAN_LIB_DIR}/helpers/nftban_trace.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/helpers/nftban_trace.sh" || return 1
    fi

    case "$subcommand" in
        recent|tail)
            local count="${1:-30}"
            echo "Recent Trace Entries (last $count)"
            echo "════════════════════════════════════════════════════════════════"
            local trace_log="${NFTBAN_DEBUG_TRACE_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/debug_trace.log}"
            if [[ -f "$trace_log" ]]; then
                tail -n "$count" "$trace_log"
            else
                echo "(no trace log file)"
            fi
            ;;

        orphans|stuck)
            local minutes="${1:-5}"
            echo "Checking for Orphaned Traces (older than ${minutes}m)"
            echo "════════════════════════════════════════════════════════════════"
            echo ""
            if type nftban_trace_find_orphans &>/dev/null; then
                nftban_trace_find_orphans "$minutes"
            else
                echo "ERROR: Trace library not loaded" >&2
                return 1
            fi
            ;;

        stats)
            echo "Trace Statistics"
            echo "════════════════════════════════════════════════════════════════"
            if type nftban_trace_stats &>/dev/null; then
                nftban_trace_stats
            else
                # Manual stats
                local trace_log="${NFTBAN_DEBUG_TRACE_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/debug_trace.log}"
                if [[ -f "$trace_log" ]]; then
                    echo "START entries: $(grep -c '\[START\]' "$trace_log" 2>/dev/null || true)"
                    echo "END entries:   $(grep -c '\[END\]' "$trace_log" 2>/dev/null || true)"
                    echo "ERROR entries: $(grep -c '\[ERROR\]' "$trace_log" 2>/dev/null || true)"
                    echo "Log size:      $(du -h "$trace_log" | cut -f1)"
                else
                    echo "(no trace log)"
                fi
            fi
            ;;

        clear|rotate)
            local days="${1:-7}"
            echo "Rotating trace log (keeping ${days} days)..."
            if type nftban_trace_rotate &>/dev/null; then
                nftban_trace_rotate "$days"
            else
                local trace_log="${NFTBAN_DEBUG_TRACE_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/debug_trace.log}"
                if [[ -f "$trace_log" ]]; then
                    mv "$trace_log" "${trace_log}.old"
                    touch "$trace_log"
                    echo "✅ Trace log rotated"
                fi
            fi
            ;;

        *)
            echo "Unknown trace command: $subcommand"
            echo "Options: recent [N], orphans [minutes], stats, clear [days]"
            return 1
            ;;
    esac
}

# =============================================================================
# LOGS
# =============================================================================

nftban_debug_logs() {
    local log_type="${1:-main}"
    local count="${2:-50}"
    local log_dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"

    local log_file=""
    case "$log_type" in
        main|nftban)
            log_file="${log_dir}/nftban.log"
            ;;
        trace)
            log_file="${log_dir}/debug_trace.log"
            ;;
        login)
            log_file="${log_dir}/login-monitor.log"
            ;;
        bans)
            log_file="${log_dir}/bans.log"
            ;;
        all)
            echo "Available log files:"
            echo "─────────────────────────────────────────"
            for f in "${log_dir}"/*.log; do
                if [[ -f "$f" ]]; then
                    local size
                    size=$(du -h "$f" 2>/dev/null | cut -f1)
                    printf "  %-40s %s\n" "$f" "$size"
                fi
            done
            return 0
            ;;
        *)
            # Treat as filename
            if [[ -f "$log_type" ]]; then
                log_file="$log_type"
            elif [[ -f "${log_dir}/${log_type}.log" ]]; then
                log_file="${log_dir}/${log_type}.log"
            else
                echo "Unknown log type: $log_type"
                echo "Options: main, trace, login, bans, all"
                return 1
            fi
            ;;
    esac

    echo "Log: $log_file (last $count lines)"
    echo "════════════════════════════════════════════════════════════════"

    if [[ -f "$log_file" ]]; then
        tail -n "$count" "$log_file"
    else
        echo "(log file does not exist)"
    fi
}

# =============================================================================
# DUMP
# =============================================================================

nftban_debug_dump() {
    local what="${1:-all}"

    echo "NFTBan Debug Dump"
    echo "════════════════════════════════════════════════════════════════"
    echo "Generated: $(date)"
    echo ""

    case "$what" in
        config)
            echo "=== Configuration ==="
            if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
                # Filter secrets from debug output via the shared redaction authority (R42).
                # v1.241 P1: a redaction failure is rc 3, never a success.
                local src=0
                { grep -v '^#' "${NFTBAN_CONFIG_DIR}/nftban.conf" | grep -v '^$' || true; } \
                    | _debug_scrub_stream || src=$?
                [[ $src -eq 0 ]] || return 3
            fi
            ;;

        env)
            echo "=== Environment Variables ==="
            # Filter secret-like env vars from debug output via the shared redaction authority (R42).
            local erc=0
            { env | grep -E '^NFTBAN_' | sort || true; } \
                | _debug_scrub_stream || erc=$?
            [[ $erc -eq 0 ]] || return 3
            ;;

        services)
            echo "=== NFTBan Services ==="
            systemctl list-units 'nftban*' --no-pager 2>/dev/null || echo "(no systemd services)"
            ;;

        nft)
            echo "=== nftables Sets ==="
            nft list sets 2>/dev/null | head -50 || echo "(nft not available)"
            ;;

        all)
            # v1.241 P1 (N-18): the dispatcher runs modules in an `||` context (errexit off),
            # so the section rc is aggregated explicitly: every section still prints, and the
            # dump returns 3 if config or env could not be redacted.
            local arc=0 r
            r=0; nftban_debug_dump config || r=$?; [[ $r -eq 3 ]] && arc=3
            echo ""
            r=0; nftban_debug_dump env || r=$?; [[ $r -eq 3 ]] && arc=3
            echo ""
            nftban_debug_dump services
            echo ""
            nftban_debug_dump nft
            return "$arc"
            ;;

        *)
            echo "Unknown dump type: $what"
            echo "Options: config, env, services, nft, all"
            return 1
            ;;
    esac
}

# =============================================================================
# BOTGUARD DECISION-CACHE (read-only, single IP)
# =============================================================================

# nftban debug botguard <ip>
# v1.191 8B inc6B1 — read-only detailed dump of ONE IP's temporary BotGuard decision-cache
# record via the daemon explain_ip verb. Single IP only (no full-cache dump), no unrelated
# IPs, non-mutating, degrades cleanly when the daemon/cache is unavailable.
nftban_debug_botguard() {
    local ip="${1:-}"
    if [[ -z "$ip" ]]; then
        echo "Usage: nftban debug botguard <ip>" >&2
        echo "  Read-only: shows the temporary BotGuard decision-cache record for ONE IP." >&2
        return 1
    fi

    if ! declare -f nftban_botguard_explain_render >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
        # shellcheck source=/dev/null
        [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" 2>/dev/null || true
    fi

    echo "BotGuard decision-cache record (read-only, single IP): $ip"
    echo ""
    if declare -f nftban_botguard_explain_render >/dev/null 2>&1; then
        nftban_botguard_explain_render "$ip"
    else
        echo "BotGuard temporary cache: unavailable (explain client not loaded)"
        echo "  (cache failure does NOT imply this IP is safe or not banned)"
    fi
    return 0
}

# =============================================================================
# USAGE
# =============================================================================

nftban_cmd_debug_usage() {
    cat <<EOF
Usage: nftban debug <command> [OPTIONS]

Debug and troubleshooting tools.

Commands:
  status [--json]        Show debug status
  enable [trace|verbose] Enable debug trace or verbose logging
  disable [trace|verbose] Disable debug trace or verbose logging
  trace recent [N]       Show last N trace entries (default: 30)
  trace orphans [MIN]    Find stuck scripts (older than MIN minutes)
  trace stats            Show trace statistics
  trace clear [DAYS]     Rotate trace log, keep DAYS (default: 7)
  logs [TYPE] [N]        View log file (main, trace, login, bans, all)
  dump [WHAT]            Dump debug info (config, env, services, nft, all)
  botguard <ip>          Read-only temporary BotGuard decision-cache record for one IP

Examples:
  nftban debug status              # Show debug status
  nftban debug enable              # Enable debug trace
  nftban debug enable verbose      # Also enable verbose logging
  nftban debug disable             # Disable debug trace
  nftban debug trace recent 50     # Show last 50 trace entries
  nftban debug trace orphans       # Find stuck/crashed scripts
  nftban debug logs main 100       # Show last 100 main log entries
  nftban debug dump all            # Full debug dump

Exit codes:
  0   Success
  1   Usage error (e.g. unknown dump type)
  3   Sensitive-data redaction failed (dump config/env/all): a marker was
      printed instead of the values

Debug Trace:
  When enabled, each script logs START/END with unique trace ID.
  If a script has START without matching END = script is stuck/crashed.

  Enable:  nftban debug enable
  Check:   nftban debug trace orphans
  Disable: nftban debug disable

EOF
}

# Export functions
export -f nftban_cmd_debug
export -f nftban_cmd_debug_usage
export -f nftban_debug_botguard
