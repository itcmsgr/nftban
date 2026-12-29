#!/usr/bin/env bash
# =============================================================================
# NFTBan - Bot Scanner CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="cmd_botscan"
# meta:type="cli"
# meta:header="Bot Scanner CLI"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI handler for bot scanner detection commands"
# meta:inventory.files=""
# meta:inventory.binaries="nft,grep,awk,tail"
# meta:inventory.env_vars="BOTSCAN_ENABLED"
# meta:inventory.config_files="/etc/nftban/conf.d/botscan/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2026-01-11"
# meta:updated_date="2026-01-11"
# =============================================================================

set -Eeuo pipefail

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# Load JSON helper for --json support
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# =============================================================================
# HELP TEXT
# =============================================================================

_nftban_botscan_help() {
    # Load output module for standard banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        nftban_banner "botscan"
    fi

    cat <<HELP

USAGE:
    nftban botscan <command> [options]

COMMANDS:
    enable              Enable bot scanner detection
    disable             Disable bot scanner detection
    status              Show detection status and configuration
    logs [--detect]     Show panel-aware HTTP access-log discovery (read-only; no bans)
    check               Run manual log analysis (parse recent entries)
    patterns            List all detection patterns
      patterns list     List patterns (all|enabled|disabled)
      patterns add      Add custom pattern
      patterns remove   Remove custom pattern
      patterns enable   Enable a pattern
      patterns disable  Disable a pattern
    history             Show detected bots (last 24 hours)
    test                Test pattern matching against sample URLs
    bots [category]     List bot patterns by category (--enabled|--disabled)
    blockbot <name>     Enable banning a bot (scanner/badbots/aibots/custom)
    allowbot <name>     Stop banning a bot (allow it)
    stats               Show detection statistics (--json)
    config              Show detection configuration (--json)
    help                Show this help message

    --json is accepted by stats and config only; other commands refuse it (exit 2).

DESCRIPTION:
    BotScan is the HTTP Exploit Scanner: it identifies web shells, exploit
    probes, and reconnaissance scanners by analyzing HTTP access logs.

    Unlike portscan detection which monitors network layer traffic, botscan
    operates at the application layer by parsing Apache/Nginx access logs.

    BotScan vs BotGuard: HTTP Guard (BotGuard) is the live, request-time bot
    guard; HTTP Exploit Scanner (BotScan) is this periodic access-log scanner.
    They are INDEPENDENT — BotGuard being disabled does NOT disable BotScan,
    and BotScan can enforce bans via the manual blacklist on its own.

HOW IT WORKS:

    1. Log Monitoring: Parses Apache/Nginx access logs
    2. Pattern Match: Matches URLs against malicious patterns
    3. Threshold: Flags IPs that hit N patterns in M seconds
    4. Action:  With BOTSCAN_ACTION_MODE=ban|both, bans flagged IPs via the
                manual blacklist; with =alert, DETECT-ONLY (logs, does not ban)

WHAT A BOTSCAN DECISION DOES (v1.238):

    A rule whose duration is 30 minutes or less produces a grey decision
    (throttle); a longer one produces a ban. The result depends on whether
    BotGuard (HTTP Guard) is enabled:

      Decision   BotGuard enabled                 BotGuard disabled
      grey       30-minute throttle (grey set),   1-hour blacklist ban
                 no blacklist ban
      ban        blacklist ban for the duration   24-hour blacklist ban
                 the rule requests, up to 96 h

    Disabling BotGuard therefore turns a grey decision into a 1-hour ban.
    A ban that already exists from another source is never shortened.

DETECTION CATEGORIES:

    Webshell Probes:
      • c99.php, r57.php, shell.php, b374k.php
      • WSO shells, China Chopper, FilesMan
      • Backdoor upload attempts

    Exploit Scanners:
      • Log4j (CVE-2021-44228) probes
      • PHPUnit RCE attempts
      • Spring4Shell exploits
      • ThinkPHP/Laravel exploits
      • Remote File Inclusion (RFI)
      • Local File Inclusion (LFI)

    Reconnaissance:
      • Backup file scanning (.bak, .old, .zip, .sql)
      • Admin panel probes (/admin, /manager, /phpmyadmin)
      • Config file discovery (.env, wp-config.php.bak)
      • Directory traversal attempts

PATTERN FORMAT:

    Shipped rules: /usr/lib/nftban/data/botscan_*.patterns (package defaults,
    replaced on upgrade; never edit). Your changes go in /etc/nftban/patterns.d/botscan/:
    override.local (NAME|true|false; written by patterns enable|disable, allowbot,
    blockbot) and your own *.patterns files (patterns add writes custom.patterns).

    Format: NAME|PATTERN|MATCH_TYPE|THRESHOLD|WINDOW|BAN|ENABLED|DESCRIPTION

    MATCH_TYPE options:
      url-404    = Match only if HTTP 404 response (RECOMMENDED)
      url-any    = Match any HTTP response code
      url-post   = Match POST requests only
      url-get    = Match GET requests only
      useragent  = Match against User-Agent header (for bad bots)
      path-404|path-any|path-get|path-post
                 = Match the request PATH only (the query string is ignored)
      distinct-404|distinct-any|distinct-get|distinct-post
                 = Match the full request target; each DISTINCT target counts
                   once per IP (for probing/enumeration; one URL requested again
                   and again is not multiplied). Put route boundaries in the regex.
    THRESHOLD and WINDOW are evaluated on the log lines' own request times.

PATTERN FILES:

    botscan_webshell.patterns - Web shell and backdoor probes
    botscan_exploit.patterns  - Known CVE and exploit attempts
    botscan_scanner.patterns  - Reconnaissance and backup scanners
    botscan_badbots.patterns  - Bad bots by User-Agent
    botscan_aibots.patterns   - AI crawlers by User-Agent
    custom.patterns     - User-defined patterns (preserved on upgrade)

CONFIGURATION:
    /etc/nftban/conf.d/botscan/main.conf

    Key settings:
      BOTSCAN_ENABLED           Enable/disable module (true/false)
      BOTSCAN_ACTION_MODE       alert = detect-only | ban = enforce | both = enforce
      BOTSCAN_DEFAULT_THRESHOLD Hits before ban (default: 5)
      BOTSCAN_DEFAULT_WINDOW    Time window in seconds (default: 60)
      BOTSCAN_404_TRACKING      Track excessive 404s (true/false)
      BOTSCAN_404_THRESHOLD     404s before ban (default: 50)

    User overrides:
      /etc/nftban/conf.d/botscan/main.conf.local

WHITELIST:

    Legitimate bots (user-agent based):
      googlebot, bingbot, yandexbot, duckduckbot

    Whitelisted paths (never trigger):
      /robots.txt, /favicon.ico, /sitemap.xml, /ads.txt

    Global whitelist also applies (if BOTSCAN_USE_GLOBAL_WHITELIST=true)

EXAMPLES:
    # Enable bot scanner detection
    nftban botscan enable

    # Check status
    nftban botscan status

    # Run manual check (parse recent logs)
    nftban botscan check

    # List all patterns
    nftban botscan patterns list

    # List only enabled patterns
    nftban botscan patterns list enabled

    # Add custom pattern
    nftban botscan patterns add MY_PATTERN "malicious\\.php" url-404 3 60 3600 "My pattern"

    # Show detection history
    nftban botscan history

LOG FILES:
    Detection logs: ${NFTBAN_LOG_DIR}/botscan.log
    State tracking: /var/lib/nftban/botscan-state.db

SEE ALSO:
    nftban botguard help   - HTTP Guard (live request-time bot guard; independent of BotScan)
    nftban login help      - Login/auth brute-force detection
    nftban portscan help   - Network port scan detection
    nftban ddos help       - DDoS protection

HELP
}

# =============================================================================
# BANNER
# =============================================================================

_nftban_botscan_banner() {
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        nftban_banner "botscan"
    else
        echo "NFTBan Bot Scanner"
        echo "=================="
    fi
}

# =============================================================================
# JSON STATS FUNCTION (for scripts/API)
# =============================================================================

# v1.239 (BUG-BOTSCAN-CENTRAL-ACTION-MODE-NOT-READ-BY-SCANNER): sets the caller's action_mode and
# mode_error from lib/module_authority.sh nftban_botscan_action_mode_resolve — the reader the
# scanner uses. An invalid value is shown as configured, with the error naming file and value.
_nftban_botscan_mode_view() {
    local r="" _m="" _v="" _s="" _st=""
    if declare -F nftban_botscan_action_mode_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        r="$(nftban_botscan_action_mode_resolve)" || r=""
    fi
    if [[ -z "$r" ]]; then
        action_mode="UNKNOWN"; mode_error="action mode could not be resolved (lib/module_authority.sh not loadable)"
        return 0
    fi
    IFS=$'\t' read -r _m _v _s _st <<<"$r" || true
    action_mode="$_m"; mode_error=""
    if [[ "$_st" == "unreadable" ]]; then
        action_mode="paused"
        mode_error="BotScan enforcement paused: the scanner cannot read ${_s}. Check that file's permissions. Existing bans remain active."
    elif [[ "$_st" == "invalid" ]]; then
        action_mode="$_v"
        mode_error="invalid BOTSCAN_ACTION_MODE=\"${_v}\" in ${_s} (accepted: alert, ban, both) — BotScan does NOT ban until this is corrected"
    fi
    return 0
}

_nftban_botscan_stats_json() {
    local json_mode="${1:-false}"

    # Get botscan enabled status from config
    local botscan_enabled="false"
    local action_mode="both"
    local patterns_total=0
    local patterns_enabled=0
    local blocked_24h=0
    local blocked_total=0
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf"
    local log_file="${NFTBAN_LOG_DIR:-/var/log/nftban}/botscan.log"

    # Read from main.conf
    if [[ -f "$config_file" ]]; then
        local enabled_val
        enabled_val=$(grep "^BOTSCAN_ENABLED=" "$config_file" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '"' | tr -d "'" | tr -d ' ') || true
        [[ "$enabled_val" == "true" ]] && botscan_enabled="true"
    fi
    # v1.239: the action mode from THE shared reader (main.conf < .local < central), as the scanner.
    local mode_error=""
    _nftban_botscan_mode_view

    # Count patterns: THE count `botscan status` prints (core nftban_botscan_pattern_counts,
    # v1.240). The old per-line '|' split here ignored override.local and misread records
    # whose pattern contains '|' (CLI audit 2026-12-06: stats 119/154 vs status 139/154).
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" >/dev/null 2>&1 || true
    fi
    if declare -F nftban_botscan_pattern_counts >/dev/null 2>&1; then
        local _pc_shipped _pc_oper
        IFS=" " read -r patterns_enabled patterns_total _pc_shipped _pc_oper < <(nftban_botscan_pattern_counts 2>/dev/null) || true
    fi

    # Count bans from log
    if [[ -f "$log_file" ]]; then
        blocked_total=$(grep -c "BANNED" "$log_file" 2>/dev/null) || blocked_total=0
        # Count last 24 hours
        local yesterday
        yesterday=$(date -d '24 hours ago' '+%Y-%m-%d' 2>/dev/null) || yesterday=""
        if [[ -n "$yesterday" ]]; then
            blocked_24h=$(grep "BANNED" "$log_file" 2>/dev/null | grep -c "^${yesterday}" 2>/dev/null) || true
            local today
            today=$(date '+%Y-%m-%d')
            local today_count
            today_count=$(grep "BANNED" "$log_file" 2>/dev/null | grep -c "^${today}" 2>/dev/null) || today_count=0
            blocked_24h=$((blocked_24h + today_count))
        fi
    fi

    # Ensure numeric values
    patterns_total=$(echo "$patterns_total" | tr -dc '0-9')
    [[ -z "$patterns_total" ]] && patterns_total=0
    patterns_enabled=$(echo "$patterns_enabled" | tr -dc '0-9')
    [[ -z "$patterns_enabled" ]] && patterns_enabled=0
    blocked_24h=$(echo "$blocked_24h" | tr -dc '0-9')
    [[ -z "$blocked_24h" ]] && blocked_24h=0
    blocked_total=$(echo "$blocked_total" | tr -dc '0-9')
    [[ -z "$blocked_total" ]] && blocked_total=0

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg enabled "$botscan_enabled" \
                --arg mode "$action_mode" \
                --arg patterns_total "$patterns_total" \
                --arg patterns_enabled "$patterns_enabled" \
                --arg blocked_24h "$blocked_24h" \
                --arg blocked_total "$blocked_total" \
                --arg mode_error "$mode_error" \
                '{
                    botscan: {
                        enabled: ($enabled == "true"),
                        action_mode: $mode,
                        action_mode_error: (if $mode_error == "" then null else $mode_error end),
                        patterns_total: ($patterns_total | tonumber),
                        patterns_enabled: ($patterns_enabled | tonumber),
                        blocked_24h: ($blocked_24h | tonumber),
                        blocked_total: ($blocked_total | tonumber)
                    }
                }')
        else
            local enabled_json="false"
            [[ "$botscan_enabled" == "true" ]] && enabled_json="true"
            # v1.167 PR-2 (B): escape the only free-form string field
            # ($action_mode) so a value containing a quote/backslash/newline
            # cannot break the hand-built JSON in the no-jq fallback path.
            local action_mode_esc="$action_mode"
            if declare -f json_escape >/dev/null 2>&1; then
                action_mode_esc=$(json_escape "$action_mode")
            fi
            data="{\"botscan\":{\"enabled\":$enabled_json,\"action_mode\":\"$action_mode_esc\",\"patterns_total\":$patterns_total,\"patterns_enabled\":$patterns_enabled,\"blocked_24h\":$blocked_24h,\"blocked_total\":$blocked_total}}"
        fi

        json_output "true" "$data"
        return 0
    fi

    # Human-readable output
    echo "Bot Scanner Statistics"
    echo "======================"
    echo ""
    echo "  Enabled:           $botscan_enabled"
    echo "  Action Mode:       $action_mode"
    [[ -n "$mode_error" ]] && echo "  Mode ERROR:        $mode_error"
    echo "  Patterns Total:    $patterns_total"
    echo "  Patterns Enabled:  $patterns_enabled"
    echo "  Blocked (24h):     $blocked_24h"
    echo "  Blocked (Total):   $blocked_total"
    echo ""
}

# =============================================================================
# COMMAND: config
# =============================================================================

_nftban_botscan_cmd_config() {
    local json_mode="${1:-false}"
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf"
    local config_local="${config_file}.local"
    local action_mode="both" mode_error=""
    _nftban_botscan_mode_view   # v1.239: same reader as the scanner

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg config_file "$config_file" \
                --arg config_local "$config_local" \
                --arg local_exists "$([[ -f "$config_local" ]] && echo "true" || echo "false")" \
                --arg enabled "${BOTSCAN_ENABLED:-false}" \
                --arg action_mode "$action_mode" \
                --arg default_threshold "${BOTSCAN_DEFAULT_THRESHOLD:-5}" \
                --arg default_window "${BOTSCAN_DEFAULT_WINDOW:-60}" \
                '{
                    config_file: $config_file,
                    config_local: $config_local,
                    local_exists: ($local_exists == "true"),
                    settings: {
                        enabled: ($enabled == "true"),
                        action_mode: $action_mode,
                        default_threshold: ($default_threshold | tonumber),
                        default_window: ($default_window | tonumber)
                    }
                }')
        else
            data="{\"config_file\":\"$config_file\"}"
        fi
        json_output "true" "$data"
        return 0
    fi

    echo "HTTP Exploit Scanner (BotScan) — Configuration"
    echo "=============================================="
    echo "  Periodic access-log exploit scanner. INDEPENDENT of BotGuard (HTTP Guard) —"
    echo "  can enforce bans via the manual blacklist even when BotGuard is disabled."
    echo ""
    echo "  Config File:    $config_file"
    echo "  Override File:  $config_local"
    if [[ -f "$config_local" ]]; then
        echo "  Status:         [Override Active]"
    else
        echo "  Status:         [Using defaults]"
    fi
    echo ""
    echo "Settings:"
    echo "  Enabled:        ${BOTSCAN_ENABLED:-false}"
    echo "  Timer:          $(systemctl is-active nftban-botscan.timer 2>/dev/null || echo inactive) (nftban-botscan.timer)"
    echo "  Action Mode:    ${action_mode}"
    [[ -n "$mode_error" ]] && echo "  Mode ERROR:     ${mode_error}"
    echo "  Threshold:      ${BOTSCAN_DEFAULT_THRESHOLD:-5} hits"
    echo "  Time Window:    ${BOTSCAN_DEFAULT_WINDOW:-60} seconds"
    echo "  404 Tracking:   ${BOTSCAN_404_TRACKING:-true}"
    echo "  404 Threshold:  ${BOTSCAN_404_THRESHOLD:-50}"
    echo ""
    echo "To override settings, create/edit: $config_local"
}

# =============================================================================
# COMMAND: enable
# =============================================================================

_nftban_botscan_cmd_enable() {
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
        return 1
    fi

    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf"
    local config_local="${config_file}.local"

    # Ensure local config exists
    if [[ ! -f "$config_local" ]]; then
        mkdir -p "$(dirname "$config_local")" || return 1
        echo "# NFTBan Bot Scanner - User Overrides" > "$config_local"
        chmod 640 "$config_local"
        chown root:nftban "$config_local" 2>/dev/null || true
    fi

    # Persist BOTSCAN_ENABLED=true to local config override
    if grep -q "^BOTSCAN_ENABLED=" "$config_local" 2>/dev/null; then
        sed -i 's/^BOTSCAN_ENABLED=.*/BOTSCAN_ENABLED="true"/' "$config_local"
    else
        echo 'BOTSCAN_ENABLED="true"' >> "$config_local"
    fi

    echo "Bot scanner enabled"
    echo ""
    echo "Run 'nftban botscan check' to analyze current logs"
    echo "Run 'nftban botscan status' to verify configuration"
}

# =============================================================================
# COMMAND: disable
# =============================================================================

_nftban_botscan_cmd_disable() {
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
        return 1
    fi

    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf"
    local config_local="${config_file}.local"

    # Ensure local config exists
    if [[ ! -f "$config_local" ]]; then
        mkdir -p "$(dirname "$config_local")" || return 1
        echo "# NFTBan Bot Scanner - User Overrides" > "$config_local"
        chmod 640 "$config_local"
        chown root:nftban "$config_local" 2>/dev/null || true
    fi

    # Persist BOTSCAN_ENABLED=false to local config override
    if grep -q "^BOTSCAN_ENABLED=" "$config_local" 2>/dev/null; then
        sed -i 's/^BOTSCAN_ENABLED=.*/BOTSCAN_ENABLED="false"/' "$config_local"
    else
        echo 'BOTSCAN_ENABLED="false"' >> "$config_local"
    fi

    # HTTP campaign: withdraw the marker first (the daemon then refuses queued campaign
    # signals), then empty the campaign set through the daemon (no direct nft write).
    rm -f "${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/campaign.enabled" 2>/dev/null || true
    if declare -F nft_ipc_flush_set >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" 2>/dev/null; then
        nft_ipc_flush_set "ip nftban" campaign_prefix_ipv4 >/dev/null 2>&1 \
            || echo "WARN: campaign prefixes not flushed (daemon unreachable); they expire on their own (max 5400 s) or at the next 'nftban firewall reload'" >&2
    fi

    echo "Bot scanner disabled"
}

# =============================================================================
# COMMAND: patterns
# =============================================================================

_nftban_botscan_cmd_patterns() {
    local action="${1:-list}"
    shift || true

    # Load core module for pattern functions
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" || return 1
    else
        echo "ERROR: Bot scanner core module not found" >&2
        return 1
    fi

    case "$action" in
        list)
            local filter="${1:-all}"
            local category="${2:-}"
            echo "Bot Scanner Patterns"
            echo "===================="
            echo ""
            nftban_botscan_list_patterns "$filter" "$category"
            ;;
        add)
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
                return 1
            fi
            if [[ $# -lt 2 ]]; then
                echo "Usage: nftban botscan patterns add NAME PATTERN [MATCH_TYPE] [THRESHOLD] [WINDOW] [BAN] [DESCRIPTION]" >&2
                echo "" >&2
                echo "Example:" >&2
                echo "  nftban botscan patterns add MY_PATTERN 'evil\\.php' url-404 3 60 3600 'My custom pattern'" >&2
                return 1
            fi
            nftban_botscan_add_pattern "$@"
            ;;
        remove)
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
                return 1
            fi
            if [[ -z "${1:-}" ]]; then
                echo "Usage: nftban botscan patterns remove NAME" >&2
                return 1
            fi
            nftban_botscan_remove_pattern "$1"
            ;;
        enable)
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
                return 1
            fi
            if [[ -z "${1:-}" ]]; then
                echo "Usage: nftban botscan patterns enable NAME" >&2
                return 1
            fi
            nftban_botscan_toggle_pattern "$1" "enable"
            ;;
        disable)
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
                return 1
            fi
            if [[ -z "${1:-}" ]]; then
                echo "Usage: nftban botscan patterns disable NAME" >&2
                return 1
            fi
            nftban_botscan_toggle_pattern "$1" "disable"
            ;;
        *)
            echo "ERROR: Unknown patterns action: $action" >&2
            echo "Usage: nftban botscan patterns <list|add|remove|enable|disable>" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# COMMAND: history
# =============================================================================

_nftban_botscan_cmd_history() {
    local lines="${1:-50}"
    local log_file="${NFTBAN_LOG_DIR:-/var/log/nftban}/botscan.log"

    _nftban_botscan_banner
    echo ""
    echo "Bot Scanner Detection History (last $lines entries)"
    echo ""

    if [[ ! -f "$log_file" ]]; then
        echo "  (no detections yet - log file not created)"
        echo ""
        echo "Log file: $log_file"
        return 0
    fi

    local banned_count
    banned_count=$(grep -c "BANNED" "$log_file" 2>/dev/null) || banned_count=0

    if [[ "$banned_count" -eq 0 ]]; then
        echo "  (no bans recorded yet)"
    else
        echo "Format: TIMESTAMP|SOURCE|IP|DURATION|ACTION|REASON"
        echo ""
        grep "BANNED" "$log_file" | tail -n "$lines" | sed 's/^/  /'
    fi

    echo ""
    echo "Total bans: $banned_count"
    echo "Log file: $log_file"
}

# =============================================================================
# COMMAND: test
# =============================================================================

_nftban_botscan_cmd_test() {
    local test_input="${1:-}"
    local test_type="${2:-}"

    _nftban_botscan_banner
    echo ""
    echo "Testing Bot Scanner Pattern Matching"
    echo ""

    # Load core module
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" || return 1
    else
        echo "ERROR: Bot scanner core module not found" >&2
        return 1
    fi

    # Load patterns
    nftban_botscan_load_patterns

    echo "Loaded ${#_BOTSCAN_PATTERNS[@]} patterns"
    echo ""

    if [[ -n "$test_input" ]]; then
        if [[ "$test_type" == "ua" || "$test_type" == "useragent" ]]; then
            echo "Testing User-Agent: $test_input"
            echo ""
            local matched
            matched=$(nftban_botscan_match_url "/" "GET" "200" "$test_input") || matched=""
            if [[ -n "$matched" ]]; then
                echo "MATCH: Pattern '$matched' matched this User-Agent"
            else
                echo "NO MATCH: User-Agent did not match any pattern"
            fi
        else
            echo "Testing URL: $test_input"
            echo ""
            local matched
            matched=$(nftban_botscan_match_url "$test_input" "GET" "404" "") || matched=""
            if [[ -n "$matched" ]]; then
                echo "MATCH: Pattern '$matched' matched this URL"
            else
                echo "NO MATCH: URL did not match any pattern"
            fi
        fi
    else
        echo "Sample URL tests:"
        echo ""

        local test_urls=(
            "/shell.php"
            "/c99.php"
            "/wp-content/uploads/backdoor.php"
            "/jndi:\${env:AWS_SECRET}"
            "/.env"
            "/backup.sql"
            "/phpMyAdmin/index.php"
            "/favicon.ico"
            "/normal-page.html"
        )

        for url in "${test_urls[@]}"; do
            local matched
            matched=$(nftban_botscan_match_url "$url" "GET" "404" "") || matched=""
            if [[ -n "$matched" ]]; then
                printf "  %-40s -> MATCH (%s)\n" "$url" "$matched"
            else
                printf "  %-40s -> no match\n" "$url"
            fi
        done

        echo ""
        echo "Sample User-Agent tests:"
        echo ""

        local test_uas=(
            "Mozilla/5.0 (compatible; PetalBot;+https://webmaster.petalsearch.com/site/petalbot)"
            "Mozilla/5.0 (compatible; AwarioBot/1.0; +https://awario.com/bots.html)"
            "Mozilla/5.0 (compatible; GPTBot/1.0; +https://openai.com/gptbot)"
            "masscan/1.3"
            "sqlmap/1.5"
            "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0"
        )

        for ua in "${test_uas[@]}"; do
            local matched
            matched=$(nftban_botscan_match_url "/" "GET" "200" "$ua") || matched=""
            local display_ua="${ua:0:60}"
            [[ ${#ua} -gt 60 ]] && display_ua="${display_ua}..."
            if [[ -n "$matched" ]]; then
                printf "  %-63s -> MATCH (%s)\n" "$display_ua" "$matched"
            else
                printf "  %-63s -> no match\n" "$display_ua"
            fi
        done
    fi

    echo ""
    echo "Usage: nftban botscan test [URL|USER-AGENT] [ua]"
    echo "       Add 'ua' as second argument to test user-agent strings"
}

# =============================================================================
# MAIN COMMAND HANDLER
# =============================================================================

# v1.177: `nftban botscan logs [--detect]` — READ-ONLY HTTP access-log discovery
# diagnostic. Shows detected panel/stack, candidate globs, selected + skipped logs,
# and remediation. Never bans, never mutates.
_nftban_botscan_cmd_logs() {
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" || return 1
    else
        echo "ERROR: Bot scanner core module not found" >&2
        return 1
    fi
    nftban_botscan_load_config 2>/dev/null || true
    _nftban_botscan_banner
    echo ""
    echo "HTTP access-log discovery (read-only)"
    if ! declare -F nftban_http_discover_access_logs >/dev/null 2>&1; then
        echo "  ERROR: discovery helper (lib/nftban_http_logs.sh) not loaded" >&2
        return 1
    fi
    local panel stack
    panel="$(nftban_http_detect_panel)"; stack="$(nftban_http_detect_stack)"
    echo "  Detected panel:    ${panel:-none}"
    echo "  Detected web stack:${stack:+ $stack}"
    echo "  Override (BOTSCAN_LOG_PATHS): ${BOTSCAN_LOG_PATHS:-<unset>}"
    echo ""
    echo "  Candidate globs:"
    nftban_http_candidate_globs "$panel" | sed 's/^/    /'
    echo ""
    # Authoritative health: classify candidates by SERVICE-ACCOUNT readability.
    # Decide by access-log presence + readability as nftban — NOT by panel name and
    # NOT by the (often root) caller's readability. Call directly (NOT in $(...)) so
    # the populated globals survive into this shell.
    local svc="${NFTBAN_BOTSCAN_SERVICE_USER:-nftban}"
    nftban_http_classify_candidates "${BOTSCAN_LOG_PATHS:-}" >/dev/null 2>&1 || true
    local verdict="${_NFTBAN_HTTP_READ_VERDICT:-UNKNOWN}"
    local n=${_NFTBAN_HTTP_READ_COUNT_TOTAL}
    if [[ $n -gt 0 ]]; then
        echo "  Candidate access logs ($n):"
        printf '    %s\n' "${_NFTBAN_HTTP_LAST_CANDIDATES[@]}"
    else
        echo "  Candidate access logs: NONE"
    fi
    echo ""
    echo "  Service-account readability (User=${svc}):"
    echo "    perspective: ${_NFTBAN_HTTP_READ_PERSPECTIVE}"
    echo "    readable:    ${_NFTBAN_HTTP_READ_COUNT_READABLE}"
    echo "    unreadable:  ${_NFTBAN_HTTP_READ_COUNT_UNREADABLE}"
    [[ ${_NFTBAN_HTTP_READ_COUNT_UNKNOWN} -gt 0 ]] && echo "    unknown:     ${_NFTBAN_HTTP_READ_COUNT_UNKNOWN}"
    if [[ ${#_NFTBAN_HTTP_LAST_UNREADABLE[@]} -gt 0 ]]; then
        echo "    Unreadable by service account:"
        printf '      %s\n' "${_NFTBAN_HTTP_LAST_UNREADABLE[@]}"
    fi
    echo ""
    # v1.178-A: spool-aware override. If direct source readability is DEGRADED/UNKNOWN
    # but the privileged collector is feeding the spool, the scanner DOES get input →
    # report OK (via collector spool) while still showing the upstream source reason.
    # v1.239 (BUG-HEALTH-BOTSCAN-COVERAGE-DISAGREES-WITH-BOTSCAN-LOGS-VERDICT): "is the
    # collector feeding?" comes from the same function the scanner uses to record its
    # run-state, so this verdict and the one in `nftban health` / `nftban status` agree.
    # (The old inline check also defaulted to the pre-v1.209.3 /run spool path.)
    local _spool="${BOTSCAN_SPOOL_DIR:-/var/lib/nftban/botscan/spool}" _spool_fed=0
    declare -F nftban_botscan_collector_feeding >/dev/null 2>&1 && nftban_botscan_collector_feeding && _spool_fed=1
    local _unread="0 0"
    declare -F nftban_botscan_collector_unread >/dev/null 2>&1 && _unread="$(nftban_botscan_collector_unread)"
    if [[ "$_spool_fed" -eq 1 && "${_unread%% *}" -gt 0 ]]; then
        # v1.242: a running collector that cannot open a log is not "OK".
        echo "  Verdict: DEGRADED: nftban-botscan-collector.service cannot read ${_unread%% *} of ${_unread##* } log(s):"
        sed -n -e 's/^source=UNREADABLE|\([^|]*\)|.*/    \1/p' -e 's/^source=READ_FAILED|\([^|]*\)|.*/    \1/p' \
            "${BOTSCAN_SPOOL_STATUS_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool.status}" 2>/dev/null
        echo "  Effect:  requests in them are not checked."
        echo "  Next:    journalctl -u nftban-botscan-collector.service -n 20"
        return 1
    fi
    if [[ "$_spool_fed" -eq 1 && ( "$verdict" == "DEGRADED" || "$verdict" == "UNKNOWN" ) ]]; then
        echo "  Verdict: OK (served via collector spool) — direct source readability is ${verdict} for"
        echo "  '${svc}', but nftban-botscan-collector.service is feeding ${_spool} (read-authority active)."
        return 0
    fi
    case "$verdict" in
        NO_LOGS)
            echo "  Verdict: NO-LOGS — no web access logs discovered and no web stack detected (inactive)."
            echo "  Remediation:"
            echo "    - If a web server is expected here, confirm it is logging (apache/nginx/litespeed)."
            echo "    - For a non-standard layout, set BOTSCAN_LOG_PATHS to your access-log glob(s)"
            echo "      in /etc/nftban/conf.d/botscan/main.conf (space/newline list), then re-run."
            return 1 ;;
        WARN_NO_LOGS)
            echo "  Verdict: WARN — a web stack (${_NFTBAN_HTTP_READ_STACK}) is present but NO access-log candidates were discovered."
            echo "  Remediation:"
            echo "    - Confirm access logging is enabled and check the log path layout."
            echo "    - Set BOTSCAN_LOG_PATHS to your access-log glob(s) in"
            echo "      /etc/nftban/conf.d/botscan/main.conf, then re-run."
            return 1 ;;
        DEGRADED)
            echo "  Verdict: DEGRADED — ${n} access log(s) discovered but 0 readable by service account '${svc}'."
            echo "  Known limitation (BOTSCAN_READ_AUTHORITY): discovery works, but the unprivileged"
            echo "  botscan service cannot traverse/read panel-owned log directories (for example on"
            echo "  DirectAdmin, /var/log/httpd/domains is drwx--x--- apache:root). BotScan enforcement"
            echo "  stays blocked on this host until a least-privilege read-authority mechanism (ACL/"
            echo "  reconcile or a separate privileged collector) lands in a later lane. v1.177 detects"
            echo "  and reports this; it does NOT grant read access."
            return 2 ;;
        UNKNOWN)
            echo "  Verdict: UNKNOWN — cannot test readability as service account '${svc}' from this context."
            echo "    Re-run with administrator privileges (it then drops to '${svc}' via runuser) for an authoritative result."
            return 0 ;;
        INVALID_SOURCE)
            echo "  Verdict: INVALID-SOURCE — ${n} file(s) matched but NONE are valid HTTP access logs."
            echo "  They are readable by '${svc}' but their content is not HTTP access-log data (e.g. FTP"
            echo "  transfer logs, bandwidth offset/byte-count state files, or other non-HTTP files)."
            echo "  BotScan is NOT effectively scanning web traffic on this host."
            if [[ ${#_NFTBAN_HTTP_LAST_INVALID[@]} -gt 0 ]]; then
                echo "  Bound but not access logs:"; printf '    %s\n' "${_NFTBAN_HTTP_LAST_INVALID[@]}"
            fi
            echo "  Remediation: set BOTSCAN_LOG_PATHS to your real access-log glob(s) in"
            echo "    /etc/nftban/conf.d/botscan/main.conf, then re-run."
            return 2 ;;
        NEVER_OBSERVED)
            echo "  Verdict: NEVER-OBSERVED — ${_NFTBAN_HTTP_COUNT_NEVER} valid access log(s) are bound and readable by"
            echo "  '${svc}', but empty (no HTTP request logged yet). The source is correct; there is simply"
            echo "  no traffic to scan yet. This is NOT a failure and NOT degraded."
            return 0 ;;
        OK)
            echo "  Verdict: OK — ${_NFTBAN_HTTP_COUNT_VALID} valid access log(s) readable by service account '${svc}'; BotScan will scan them."
            [[ ${_NFTBAN_HTTP_READ_COUNT_UNREADABLE} -gt 0 ]] && echo "  Note: ${_NFTBAN_HTTP_READ_COUNT_UNREADABLE} discovered log(s) are NOT readable by '${svc}' and will be skipped."
            [[ ${_NFTBAN_HTTP_COUNT_INVALID} -gt 0 ]] && echo "  Note: ${_NFTBAN_HTTP_COUNT_INVALID} matched file(s) are not HTTP access logs and were ignored."
            return 0 ;;
        *)
            echo "  Verdict: ${verdict} — unrecognized source-health state; treating as NOT healthy (fail-safe)."
            return 2 ;;
    esac
}

nftban_cmd_botscan() {
    local action="${1:-status}"
    local json_mode=false

    # Check for --json flag
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode=true && break || true
    done
    shift || true

    # v1.240 (CLI audit 2026-12-06): `botscan status --json` printed text with exit 0. Only
    # stats and config have a JSON output; any other verb refuses --json (exit 2) instead of
    # answering a JSON caller with text.
    if [[ "$json_mode" == "true" ]]; then
        case "$action" in
            stats|config|help|--help|-h) ;;
            *)
                echo "ERROR: 'nftban botscan ${action}' has no JSON output." >&2
                echo "JSON is available from: nftban botscan stats --json, nftban botscan config --json" >&2
                return 2
                ;;
        esac
    fi

    case "$action" in
        enable|disable)
            # v1.241: extra words were dropped and the module was switched.
            (( $# == 0 )) || nftban_refuse_extra_args "botscan ${action}" \
                "Usage: nftban botscan ${action}. It has no options and no dry run." "$@" || return 1
            ;;&

        enable)
            _nftban_botscan_cmd_enable "$@"
            ;;

        disable)
            _nftban_botscan_cmd_disable "$@"
            ;;

        status)
            # Load core module for status
            if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" || return 1
            else
                echo "ERROR: Bot scanner core module not found" >&2
                return 1
            fi
            _nftban_botscan_banner
            echo ""
            nftban_botscan_status
            ;;

        stats)
            _nftban_botscan_stats_json "$json_mode"
            ;;

        config)
            _nftban_botscan_cmd_config "$json_mode"
            ;;

        logs)
            _nftban_botscan_cmd_logs "$@"
            ;;

        check)
            # Load core module for check
            if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" || return 1
            else
                echo "ERROR: Bot scanner core module not found" >&2
                return 1
            fi
            _nftban_botscan_banner
            echo ""
            echo "Running bot scanner check..."
            echo ""
            nftban_botscan_check "$@"
            ;;

        patterns)
            _nftban_botscan_cmd_patterns "$@"
            ;;

        history)
            _nftban_botscan_cmd_history "$@"
            ;;

        test)
            _nftban_botscan_cmd_test "$@"
            ;;

        bots|blockbot|allowbot)
            # v1.188 B2 — bot-policy UX. Core funcs live in the core module, which
            # cmd_botscan only sources inside its _cmd_* wrappers (not globally) — so
            # source it here too. Sourcing runs nftban_botscan_load_config (config) and
            # is idempotent (core has a double-load guard).
            if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/core/nftban_botscan.sh" || return 1
            else
                echo "ERROR: Bot scanner core module not found" >&2
                return 1
            fi
            nftban_botscan_load_config 2>/dev/null || true
            case "$action" in
                bots)     nftban_botscan_bots "$@" ;;
                blockbot) nftban_botscan_blockbot "$@" ;;
                allowbot) nftban_botscan_allowbot "$@" ;;
            esac
            ;;

        help|--help|-h)
            _nftban_botscan_help
            ;;

        *)
            echo "ERROR: Unknown command: $action" >&2
            echo ""
            echo "Available commands: enable, disable, status, stats, config, check, patterns, history, test, bots, blockbot, allowbot, help"
            echo "Run 'nftban botscan help' for detailed usage information"
            return 1
            ;;
    esac

    return 0
}

# =============================================================================
# EXPORT FOR MAIN CLI
# =============================================================================

export -f nftban_cmd_botscan
export -f _nftban_botscan_banner
export -f _nftban_botscan_cmd_config
export -f _nftban_botscan_cmd_disable
export -f _nftban_botscan_cmd_enable
export -f _nftban_botscan_cmd_history
export -f _nftban_botscan_cmd_patterns
export -f _nftban_botscan_cmd_test
export -f _nftban_botscan_help
export -f _nftban_botscan_stats_json
export -f _nftban_botscan_mode_view

# Execute if called directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_botscan "$@"
fi
