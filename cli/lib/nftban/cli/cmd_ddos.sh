#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.9.3 - DDoS CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Command-line interface for DDoS protection management
#
# meta:name="cmd_ddos"
# meta:type="cli"
# meta:header="DDoS CLI"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI handler for DDoS protection commands"
# meta:input="Command line arguments (enable, disable, status, etc.)"
# meta:output="DDoS protection management output"
# meta:depends="bash,nftban_ddos.sh"
#
# meta:inventory.files=""
# meta:inventory.binaries="nft"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/ddos/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2026-02-02"
# =============================================================================

set -Eeuo pipefail

# Load common CLI helpers (provides cmd_init, cmd_error, cmd_is_json_mode, etc.)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/cmd_common.sh" || return 1

# Load prerequisite checker
# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_prereq.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_prereq.sh" || return 1
fi

# Initialize CLI environment (loads config, sets paths, enables strict mode)
cmd_init

# =============================================================================
# HELP TEXT
# =============================================================================


_nftban_ddos_help() {
    # Load output module for standard banner
    source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1

    # Show standard banner
    nftban_banner

    cat <<HELP

USAGE:
    nftban ddos <command> [options]

COMMANDS:
    enable              Enable DDoS protection (all configured protections)
    disable             Disable all DDoS protections
    reload              Reload DDoS rules (re-reads config, strips SSH, no duplicates)
    status              Show status of all DDoS protections
    stats               Show DDoS statistics (use --json for scripts/API)
    test                Test DDoS protection rules
    mode                Show or set protection mode (auto|classic|suricata|hybrid)
    help                Show this help message

NOTE:
    DDoS protections are managed as a unified set. Individual protection
    types (synflood, connlimit, etc.) are controlled via configuration
    files, not separate commands.

DESCRIPTION:
    The DDoS protection module provides comprehensive protection against
    distributed denial-of-service attacks using nftables rate limiting
    and connection tracking.

PROTECTION TYPES:

    The DDoS module includes multiple protection layers:

    • SYN Flood Protection - Rate limits TCP SYN packets
    • Connection Limits - Caps concurrent connections per service port.
      PER SOURCE IP (v1.233.0): each rule is keyed with \`ip saddr\` / \`ip6 saddr\`
      into a named dynamic set, so every source gets its own allowance and one
      busy source can no longer consume another's. ESTABLISHED connections still
      count toward that source's own cap. Over the cap the packet is dropped
      silently — no log, no event, no ban.
      Scope is the NETWORK SOURCE ADDRESS. nftables cannot see the HTTP Host
      header, so this is not per-website, per-account or per-vhost: many sites
      behind one shared IP share one source identity, and a NAT/CDN egress counts
      as a single source.
    • ICMP Rate Limiting - Prevents ping floods
    • UDP Flood Protection - Rate limits UDP traffic

    All protections are configured via environment variables in:
      /etc/nftban/conf.d/ddos/main.conf
      /etc/nftban/conf.d/ddos/classic.conf

    Key configuration variables:
      DDOS_ENABLED="true"                        # Master enable/disable
      DDOS_MODE="auto"                           # auto|classic|suricata|hybrid
      DDOS_CLASSIC_SYN_RATE="100/second"        # Above it a source is recorded as a flood source
      DDOS_CLASSIC_SYN_BURST="200"              # Burst for the rate above
                                                # (new TCP connections to open ports have a fixed
                                                # limit: 25/second, burst 50, not for the whitelist)
      DDOS_CLASSIC_AUTO_TUNE="true"             # Replaces the SYN rate and burst by the size of
                                                # the server; "false" uses your own values
      DDOS_CLASSIC_SSH_CONN_LIMIT="15"          # Max concurrent SSH conns PER SOURCE
      DDOS_CLASSIC_HTTP_CONN_LIMIT="200"        # Max concurrent HTTP conns PER SOURCE
      DDOS_CLASSIC_ICMP_RATE="10/second"        # ICMP rate limit
      DDOS_CLASSIC_UDP_RATE="100/second"        # UDP rate limit

CONFIGURATION:
    DDoS protection is configured in:
      /etc/nftban/conf.d/ddos/main.conf

    Your own values for DDOS_CLASSIC_*:
      /etc/nftban/conf.d/ddos/classic.conf.local

      DDOS_CLASSIC_HTTP_CONN_LIMIT="400"   # Raise the HTTP cap (default 200); then run
                                           # nftban firewall rebuild
      DDOS_CLASSIC_AUTO_TUNE="false"       # Use your own SYN values, and
      DDOS_CLASSIC_SYN_RATE="200/second"   # record flood sources later (default 100/second);
                                           # then run nftban ddos enable

    Your own mode:
      /etc/nftban/conf.d/ddos/main.conf.local

      DDOS_MODE="classic"                  # Force classic mode

GUIDED SETUP:
    nftban wizard asks for a security level (standard, strict, paranoid),
    a traffic level and optional features.

EXAMPLES:
    # Enable all DDoS protections (based on config)
    nftban ddos enable

    # Disable all DDoS protections
    nftban ddos disable

    # Show status of all protections
    nftban ddos status

    # Show statistics
    nftban ddos stats

    # Test DDoS protection rules
    nftban ddos test

    # Show current mode
    nftban ddos mode show

    # Set mode to classic
    nftban ddos mode set classic

LOG FILES:
    DDoS protection logs: ${NFTBAN_LOG_DIR}/ddos.log
    Statistics: /var/lib/nftban/ddos/stats.json

REQUIREMENTS:
    • A root shell for enable and disable (membership of the nftban group is not enough)
    • nftables >= 0.9.0
    • Linux kernel >= 3.13 (for connection tracking)

SEE ALSO:
    nftban profile help      - Profile selection help
    nftban portscan help     - Port scan detection help
    nftban cloudflare help   - Cloudflare integration help

HELP
}

# =============================================================================

# JSON STATS FUNCTION (for scripts/API)
# =============================================================================

# _nftban_ddos_drop_counters — v1.240. Prints ONE line:
#   "<packets> <bytes> <by-stage JSON>"   or   "UNKNOWN UNKNOWN {}"
# Sums the anonymous counter of every rule that ends in DROP in each DDoS chain
# (ddos_sanity, ddos_prefix, ddos_protection, ddos_penalty), ip and ip6, read with
# `nft -j` (no text column parsing). The named counter total_input_drop that the
# same rules also update is shared with the base chain, so it is not used here.
# A chain that does not exist ("No such file or directory") adds nothing; any
# other read or parse failure makes the result UNKNOWN (never 0).
_nftban_ddos_drop_counters() {
    if ! command -v nft >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        echo "UNKNOWN UNKNOWN {}"; return 0
    fi
    local fam chain out rc pb stages="" tp=0 tb=0 p b
    for chain in ddos_sanity ddos_prefix ddos_protection ddos_penalty; do
        local cp=0 cb=0
        for fam in ip ip6; do
            rc=0
            out=$(nft -j list chain "$fam" nftban "$chain" 2>&1) || rc=$?
            if [[ $rc -ne 0 ]]; then
                [[ "$out" == *"No such file or directory"* ]] && continue
                echo "UNKNOWN UNKNOWN {}"; return 0
            fi
            # shellcheck disable=SC2016  # jq program
            pb=$(printf '%s' "$out" | jq -r '
                [.nftables[]? | select(type == "object" and has("rule")) | .rule
                 | select(any(.expr[]?; type == "object" and has("drop")))
                 | .expr[]? | select(type == "object" and (.counter | type) == "object") | .counter]
                | "\(map(.packets // 0) | add // 0) \(map(.bytes // 0) | add // 0)"' 2>/dev/null) || pb=""
            if ! [[ "$pb" =~ ^[0-9]+\ [0-9]+$ ]]; then
                echo "UNKNOWN UNKNOWN {}"; return 0
            fi
            p="${pb% *}"; b="${pb#* }"
            cp=$((cp + p)); cb=$((cb + b))
        done
        tp=$((tp + cp)); tb=$((tb + cb))
        stages+="${stages:+,}\"${chain}\":{\"packets\":${cp},\"bytes\":${cb}}"
    done
    echo "$tp $tb {${stages}}"
}

_nftban_ddos_stats_json() {
    local json_mode="${1:-false}"

    # Get DDoS enabled status, mode, and rate limit from config
    local ddos_enabled="false"
    local ddos_mode="classic"
    local rate_limit=0
    local suricata_available="false"
    local config_main="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/main.conf"
    local config_classic="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/classic.conf"

    # Check if Suricata is available
    if systemctl is-active suricata.service >/dev/null 2>&1; then
        suricata_available="true"
    fi

    if [[ -f "$config_main" ]]; then
        # v1.238 (BUG-DDOS-STATS-JSON-READS-BASE-ONLY, lab4 2026-11-23): this read the shipped base
        # file only and said false while DDoS was enforcing. Use the module decision the rest of the
        # CLI and the rebuild use (nftban_module_effective_enabled).
        if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
           || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
            nftban_module_effective_enabled ddos >/dev/null 2>&1 && ddos_enabled="true"
        fi
        # Get mode (auto, classic, suricata, hybrid)
        local mode_val
        mode_val=$(grep "^DDOS_MODE=" "$config_main" 2>/dev/null | cut -d= -f2 | tr -d '"' | tr -d "'" | xargs)
        [[ -n "$mode_val" ]] && ddos_mode="$mode_val"
        # If mode is "auto", report the effective mode the reconcile root DECIDED (the plan).
        # v1.238.1: this used to resolve auto itself (suricata.service active => suricata), a second
        # authority that also ignored mode admission (suricata is not an admitted DDoS mode).
        if [[ "$ddos_mode" == "auto" ]]; then
            local _eff=""
            if declare -F nftban_module_report_modes >/dev/null 2>&1; then
                _eff=$(nftban_module_report_modes ddos 2>/dev/null | sed -n 's/^NFTBAN_REPORT_EFFECTIVE_MODE=//p')
            fi
            ddos_mode="${_eff:-unknown}"
        fi
    fi

    # Get rate limit from classic config (if exists)
    if [[ -f "$config_classic" ]]; then
        local rate_val
        rate_val=$(grep "^DDOS_CLASSIC_SYN_RATE=" "$config_classic" 2>/dev/null | cut -d= -f2 | tr -d '"' | tr -d "'" | grep -oE '^[0-9]+' || echo "0")
        [[ -n "$rate_val" ]] && rate_limit="$rate_val"
    elif [[ -f "$config_main" ]]; then
        local rate_val2
        rate_val2=$(grep "^DDOS_CLASSIC_SYN_RATE=" "$config_main" 2>/dev/null | cut -d= -f2 | tr -d '"' | tr -d "'" | grep -oE '^[0-9]+' || echo "0")
        [[ -n "$rate_val2" ]] && rate_limit="$rate_val2" || true
    fi

    # Count DDoS blocks from nftban-actions.log
    local blocked_24h=0
    local blocked_total=0
    local packets_dropped=0
    local bytes_dropped=0

    if [[ -f "${NFTBAN_LOG_DIR:-/var/log/nftban}/nftban-actions.log" ]]; then
        # Count ddos bans in last 24 hours
        local yesterday_ts
        yesterday_ts=$(date -d '24 hours ago' +%s 2>/dev/null || echo "0")
        # pipefail-safe: wrap the filtering jq so a parse error / zero match (rc!=0) can't
        # combine with the trailing `|| echo "0"` to double-emit "0\n0" (the slurp `jq -s`
        # already yields a single integer); strip+default below guards the tonumber feed.
        blocked_24h=$({ jq -r --arg ts "$yesterday_ts" 'select(.source == "ddos" and .event == "ban") | select((.ts | fromdateiso8601) >= ($ts | tonumber))' "${NFTBAN_LOG_DIR:-/var/log/nftban}/nftban-actions.log" 2>/dev/null || true; } | jq -s 'length' 2>/dev/null || true)

        # Count total ddos bans
        blocked_total=$({ jq -r 'select(.source == "ddos" and .event == "ban")' "${NFTBAN_LOG_DIR:-/var/log/nftban}/nftban-actions.log" 2>/dev/null || true; } | jq -s 'length' 2>/dev/null || true)
    fi

    # Packets/bytes dropped by the DDoS stages (v1.240, phase E2 lab finding).
    # This took the FIRST `counter packets` of `ip nftban ddos_protection` (the DNS
    # concurrency rule), so a UDP/ICMP flood dropped by the rules below it read 0, and
    # IPv6 and the other DDoS chains were never counted. Now: the anonymous counter of
    # every DROP rule in each DDoS chain, ip + ip6 (the shared named counter
    # total_input_drop is not per protection and is not used). A chain that does not
    # exist adds nothing; a chain that cannot be read makes the total UNKNOWN.
    local dropped_by_stage="{}" _dc=""
    _dc=$(_nftban_ddos_drop_counters) || _dc=""
    # IFS pinned: cmd_init leaves IFS=$'\n\t', which would put the whole line into
    # packets_dropped (measured on the lab VM: digits of all three fields concatenated).
    IFS=' ' read -r packets_dropped bytes_dropped dropped_by_stage <<< "${_dc:-UNKNOWN UNKNOWN {\}}"

    # Ensure numeric values (strip any non-digit so the `| tonumber` jq feed never aborts);
    # an unmeasured total stays UNKNOWN (JSON null, text "unknown"), never 0.
    if [[ "$packets_dropped" != UNKNOWN ]]; then
        packets_dropped=${packets_dropped//[^0-9]/}; packets_dropped=${packets_dropped:-0}
        bytes_dropped=${bytes_dropped//[^0-9]/};     bytes_dropped=${bytes_dropped:-0}
    else
        bytes_dropped=UNKNOWN
    fi
    [[ "$dropped_by_stage" == "{"* ]] || dropped_by_stage="{}"
    blocked_24h=${blocked_24h//[^0-9]/};         blocked_24h=${blocked_24h:-0}
    blocked_total=${blocked_total//[^0-9]/};     blocked_total=${blocked_total:-0}

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg packets "$packets_dropped" \
                --arg bytes "$bytes_dropped" \
                --arg blocked_24h "$blocked_24h" \
                --arg blocked_total "$blocked_total" \
                --arg enabled "$ddos_enabled" \
                --arg rate "$rate_limit" \
                --arg mode "$ddos_mode" \
                --arg suricata "$suricata_available" \
                --argjson stages "$dropped_by_stage" \
                '{
                    ddos: {
                        packets_dropped: (if $packets == "UNKNOWN" then null else ($packets | tonumber) end),
                        bytes_dropped: (if $bytes == "UNKNOWN" then null else ($bytes | tonumber) end),
                        dropped_by_stage: (if $packets == "UNKNOWN" then null else $stages end),
                        blocked_24h: ($blocked_24h | tonumber),
                        blocked_total: ($blocked_total | tonumber),
                        enabled: ($enabled == "true"),
                        rate_limit: ($rate | tonumber),
                        mode: $mode,
                        suricata_available: ($suricata == "true")
                    }
                }')
        else
            local enabled_json="false"
            local suricata_json="false"
            [[ "$ddos_enabled" == "true" ]] && enabled_json="true"
            [[ "$suricata_available" == "true" ]] && suricata_json="true"
            local _pj="$packets_dropped" _bj="$bytes_dropped"
            [[ "$_pj" == UNKNOWN ]] && _pj="null"
            [[ "$_bj" == UNKNOWN ]] && _bj="null"
            data="{\"ddos\":{\"packets_dropped\":$_pj,\"bytes_dropped\":$_bj,\"blocked_24h\":$blocked_24h,\"blocked_total\":$blocked_total,\"enabled\":$enabled_json,\"rate_limit\":$rate_limit,\"mode\":\"$ddos_mode\",\"suricata_available\":$suricata_json}}"
        fi

        json_output "true" "$data"
        return 0
    fi

    # Human-readable output
    echo "DDoS Protection Statistics"
    echo "=========================="
    echo ""
    echo "  Enabled:         $ddos_enabled"
    echo "  Mode:            $ddos_mode"
    echo "  Suricata:        $suricata_available"
    echo "  Rate Limit:      $rate_limit conn/s"
    if [[ "$packets_dropped" == UNKNOWN ]]; then
        echo "  Packets Dropped: unknown (a DDoS chain could not be read)"
        echo "  Bytes Dropped:   unknown"
    else
        echo "  Packets Dropped: $packets_dropped (ip + ip6, all DDoS stages)"
        echo "  Bytes Dropped:   $bytes_dropped"
        if command -v jq >/dev/null 2>&1; then
            local _st
            while IFS= read -r _st; do
                [[ -n "$_st" ]] && echo "    $_st"
            done < <(jq -r 'to_entries[] | "\(.key): \(.value.packets) packets"' <<<"$dropped_by_stage" 2>/dev/null || true)
        fi
    fi
    echo "  Blocked (24h):   $blocked_24h"
    echo "  Blocked (Total): $blocked_total"
    echo ""
}

# =============================================================================
# MODE COMMAND: Wrapper using shared helper
# =============================================================================

_nftban_ddos_mode() {
    local subcommand="${1:-show}"
    local json_mode="${2:-false}"
    local mode_arg="${3:-}"

    # Load shared mode helper
    local mode_helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/helpers/nftban_mode.sh"
    if [[ -f "$mode_helper" ]]; then
        # shellcheck source=/dev/null
        source "$mode_helper" || return 1
    else
        echo "ERROR: Mode helper not found: $mode_helper" >&2
        return 1
    fi

    # Delegate to shared handler with DDoS-specific parameters
    _nftban_mode_handler "ddos" "DDOS_MODE" \
        "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/main.conf" \
        "DDoS Protection" \
        "$subcommand" "$json_mode" "$mode_arg"
}

# =============================================================================
# MAIN COMMAND HANDLER
# =============================================================================

nftban_cmd_ddos() {
    local action="${1:-status}"
    local json_mode

    # Check for help first
    cmd_wants_help "$@" && { _nftban_ddos_help; return 0; }

    # Detect JSON mode and load helper
    json_mode=$(cmd_is_json_mode "$@")
    cmd_load_helpers json

    # Shift past the action argument
    shift || true

    # Load core DDoS module (lazy loading for performance)
    local ddos_module="${NFTBAN_LIB_DIR}/core/nftban_ddos.sh"
    if [[ -f "$ddos_module" ]]; then
        # shellcheck source=/dev/null
        source "$ddos_module" || return 1
    else
        cmd_error "DDoS protection module not found at $ddos_module" "$json_mode"
        return 1
    fi

    # Handle commands
    case "$action" in
        # v1.233.1: the transaction's exit code IS the verdict. The router calls
        # this function in an `||` context, which suspends errexit for the whole
        # call tree — a bare call here let a failed enable/disable fall through
        # to the `return 0` below.
        enable)
            # Enable all DDoS protections (granular controls not implemented)
            # v1.241: a name after it was dropped and the WHOLE module was switched. 'all' says the same.
            [[ "${1:-}" != "all" ]] || shift
            (( $# == 0 )) || nftban_refuse_extra_args "ddos enable" \
                "Usage: nftban ddos enable. It switches the whole module. There is no dry run." "$@" || return 1
            nftban_ddos_enable || return $?
            ;;

        disable)
            # Disable all DDoS protections
            # v1.241: a name after it was dropped and the WHOLE module was switched. 'all' says the same.
            [[ "${1:-}" != "all" ]] || shift
            (( $# == 0 )) || nftban_refuse_extra_args "ddos disable" \
                "Usage: nftban ddos disable. It switches the whole module. There is no dry run." "$@" || return 1
            nftban_ddos_disable || return $?
            ;;

        reload)
            # v1.34.0: Reload DDoS rules — re-reads config, strips SSH port,
            # flushes raw table before re-adding (no duplicates)
            echo "Reloading DDoS protection rules..."
            # v1.229.7 PR-2a: RELOAD != CONFIG MUTATION.
            # This arm previously called the CLI orchestrators, which since PR-2
            # persist DDOS_ENABLED via nftban_module_set_enabled and run
            # `systemctl restart nftband`. `nftban ddos reload` is invoked by the
            # firewall lane (cmd_firewall.sh:2234, :3580, :3924), so a rebuild
            # transiently persisted DDOS_ENABLED="false", then "true", and
            # restarted the daemon mid-rebuild -- violating PR-2's own contract:
            # ONLY EXPLICIT OPERATOR ACTIONS MAY WRITE DURABLE INTENT.
            # Reload is a RUNTIME re-application, so it uses the neutral halves.
            # v1.236: its result is the command's result. The function ends with `return 0`,
            # so a reload that applied nothing (e.g. Suricata mode with Suricata unavailable:
            # effective mode UNKNOWN, or a failed apply) used to exit 0. Callers in the
            # firewall lane already treat a failure as a warning / MR_FAILED.
            nftban_ddos_reconcile || return $?
            ;;

        status)
            # v1.141 PR-B (J-DDOS): pass json_mode so the core function can
            # short-circuit to a JSON payload instead of decorative chrome.
            # Pre-v1.141 this arm called nftban_ddos_status with NO json_mode
            # arg, producing banner + ━━━ heading bars + text body even on
            # `nftban ddos status --json` (cruel-judge §3 E_J6).
            # v1.238 D1/D2 option A: plus configuration / daemon / kernel (and .enable_state in JSON)
            declare -F nftban_module_status_with_state >/dev/null 2>&1 \
                || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null || true
            if declare -F nftban_module_status_with_state >/dev/null 2>&1; then
                nftban_module_status_with_state ddos "$json_mode" nftban_ddos_status
            else
                nftban_ddos_status "$json_mode"
            fi
            ;;

        stats)
            # JSON stats for scripts/API - output DDoS statistics
            _nftban_ddos_stats_json "$json_mode"
            ;;

        test)
            # Delegate to main controller's test function
            if type -t nftban_ddos_test &>/dev/null; then
                nftban_ddos_test
            else
                cmd_error "DDoS test function not available" "$json_mode"
                return 1
            fi
            ;;

        mode)
            # Handle mode subcommand (show/set) via shared helper
            local mode_subcmd="${1:-show}"
            shift || true
            local mode_arg="${1:-}"
            shift || true
            # v1.241: words after the mode were dropped and the mode was changed.
            [[ "$mode_subcmd" != "set" ]] || (( $# == 0 )) || nftban_refuse_extra_args "ddos mode set" \
                "Usage: nftban ddos mode set <mode>. Show the modes: nftban ddos mode. There is no dry run." "$@" || return 1
            _nftban_ddos_mode "$mode_subcmd" "$json_mode" "$mode_arg"
            ;;

        help|--help|-h)
            _nftban_ddos_help
            ;;

        *)
            cmd_error "Unknown command: $action. Use: enable, disable, reload, status, stats, test, mode, help" "$json_mode"
            return 1
            ;;
    esac

    return 0
}

# =============================================================================
# EXPORT FOR MAIN CLI
# =============================================================================

export -f nftban_cmd_ddos
export -f _nftban_ddos_help
export -f _nftban_ddos_stats_json
export -f _nftban_ddos_mode
