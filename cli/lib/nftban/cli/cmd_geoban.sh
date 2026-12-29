#!/usr/bin/env bash
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

# Load JSON helper for --json support
[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"
[[ -z "${NFTBAN_CONFIG_DIR:-}" ]] && readonly NFTBAN_CONFIG_DIR="/etc/nftban"
[[ -z "${NFTBAN_DATA_DIR:-}" ]] && readonly NFTBAN_DATA_DIR="/var/lib/nftban"
[[ -z "${NFTBAN_CACHE_DIR:-}" ]] && readonly NFTBAN_CACHE_DIR="/var/cache/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    # Fallback to manual strict mode
    set -Eeuo pipefail
fi

# Load prerequisite checker
# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_prereq.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_prereq.sh" || return 1
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# Load timestamp library for consistent date formatting
# shellcheck source=/usr/lib/nftban/lib/nftban_timestamp.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" || return 1
fi
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi
# NFTBan v1.7.0 - GeoBan CLI Handler
# =============================================================================
#
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI interface for country-based IP blocking (wrapper for geoip)
#
# meta:name="cmd_geoban"
# meta:type="cli"
# meta:header="GeoBan CLI Handler"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI handler for country-based IP blocking (GeoBan)"
# meta:input="Command line arguments (enable, disable, ban, unban, list, status)"
# meta:output="GeoBan management output"
# meta:depends="bash,nftban_geoban.sh,nftban_prereq.sh"
#
# meta:inventory.files=""
# meta:inventory.binaries="nftban-core"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/geoban/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-06"
# meta:updated_date="2026-01-28"
# =============================================================================


# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_GEOBAN_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_GEOBAN_LOADED=1

# =============================================================================

# MAIN CLI HANDLER
# =============================================================================


# enable/disable take no argument. Only the output flags the router leaves in argv are accepted.
# Args: enable|disable [args...]. Returns 1, with the reason on stderr, for anything else.
_nftban_geoban_module_args_ok() {
    local action="$1" arg cc="<CC>"
    shift
    for arg in "$@"; do
        case "$arg" in
            --json|--plain|--quiet) continue ;;
        esac
        [[ "$arg" =~ ^[A-Za-z]{2}$ ]] && cc="${arg^^}"
        {
            echo "ERROR: Unexpected argument '${arg//[^[:print:]]/?}'."
            echo ""
            echo "'${action}' applies to the entire GeoBan module. It does not accept country codes."
            echo "No changes were made."
            echo ""
            echo "To block a country:                 nftban geoban ban ${cc}"
            echo "To remove a country block:          nftban geoban unban ${cc}"
            echo "To ${action} the entire GeoBan module: nftban geoban ${action}"
        } >&2
        return 1
    done
    return 0
}

nftban_cmd_geoban() {
    # Main GeoBan command handler - wraps geoip commands
    # Args: subcommand [options]
    #
    # This provides a user-friendly alias:
    #   nftban geoban ban CN    ->  nftban geoban ban CN
    #   nftban geoban whitelist US  ->  nftban geoban whitelist US

    local subcommand="${1:-help}"

    # v1.241: enable/disable act on the whole module. Checked before anything is loaded or
    # written: 'country disable RU' used to drop the argument and switch GeoBan off.
    case "$subcommand" in
        enable|disable) _nftban_geoban_module_args_ok "$@" || return 1 ;;
    esac

    # Check if --json flag is present - skip banner for JSON output
    local json_mode="false"
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode="true" || true
    done

    # Show banner (skip for JSON output)
    if [[ "$json_mode" != "true" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
            if [[ $(type -t nftban_banner) == "function" ]]; then
                nftban_banner
            fi
        fi
        echo ""
    fi

    # Load geoip command handler
    if ! declare -f nftban_cmd_geoip >/dev/null 2>&1; then
        # v1.238: NFTBAN_LIB_DIR, not a hard-coded /usr/lib path (with geoban out of the dispatcher
        # help stub, 'nftban geoban --help' must work from any lib dir; CI help-inertness sweep).
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli/cmd_geoip.sh" || {
            echo "ERROR: Failed to load geoip command handler" >&2
            return 1
        }
    fi

    # Map geoban subcommands to geoip subcommands
    case "$subcommand" in
        stats)
            # Stats command for scripts/API - provides JSON output
            nftban_geoban_stats "$@"
            ;;
        test)
            # Test geoban configuration and connectivity
            nftban_geoban_test "$@"
            ;;
        config)
            # Show GeoBan configuration
            nftban_geoban_config "$@"
            ;;
        enable)
            # Enable GeoBan module (persists to .local file)
            nftban_geoban_enable
            ;;
        disable)
            # Disable GeoBan module (persists to .local file)
            nftban_geoban_disable
            ;;
        update)
            # v1.241: the same as refresh. It went to 'geoip update', which updates only the lookup
            # database and leaves the blocked countries as they are.
            shift
            nftban_cmd_geoip refresh "$@"
            ;;
        status)
            shift
            _nftban_geoban_status_view "$@"
            ;;
        ban|unban|whitelist|unwhitelist|list|refresh)
            # Pass directly to geoip handler
            nftban_cmd_geoip "$@"
            ;;
        help|-h|--help)
            nftban_geoban_help
            ;;
        *)
            echo "ERROR: Unknown geoban command: $subcommand" >&2
            nftban_geoban_help
            return 1
            ;;
    esac
}

# =============================================================================
# ENABLE/DISABLE FUNCTIONS (persist to .local file)
# =============================================================================

# _geoban_save_local <file> <content>: rc 0 only when the file was written.
_geoban_save_local() {
    if declare -F nftban_atomic_write >/dev/null 2>&1; then
        printf '%s\n' "$2" | nftban_atomic_write "$1" || return 1
    else
        { printf '%s\n' "$2" > "$1"; } 2>/dev/null || return 1
        chmod 640 "$1" 2>/dev/null || true
        chown root:nftban "$1" 2>/dev/null || true
    fi
    return 0
}

# _nftban_geoban_status_view: v1.241 the switch and the country count first, then the lookup database.
# 'geoban status' showed only the database, so a switched-off GeoBan was not visible there.
_nftban_geoban_status_view() {
    local n sw=on arg json=0 doc
    for arg in "$@"; do [[ "$arg" == "--json" ]] && json=1; done
    n=$(find "${NFTBAN_CONFIG_DIR}/geoban.d" -maxdepth 1 -name '50-ban-*.conf' -type f 2>/dev/null | wc -l) || n=0
    declare -F nftban_geoban_switched_off >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR}/lib/module_authority.sh" >/dev/null 2>&1 || true
    if ! declare -F nftban_geoban_switched_off >/dev/null 2>&1; then sw=unknown
    elif nftban_geoban_switched_off; then sw=off; fi
    if [[ $json -eq 1 ]]; then
        doc="$(nftban_cmd_geoip status "$@")" || return 1
        jq --arg sw "$sw" --argjson n "$n" '. + {geoban: {switch: $sw, countries_listed: $n}}' <<<"$doc" 2>/dev/null \
            || printf '%s\n' "$doc"
        return 0
    fi
    case "$sw" in
        on)  if [[ "$n" -gt 0 ]]; then echo "GeoBan: ON, $n countries listed (list: nftban geoban list; in force: nftban health)"
             else echo "GeoBan: ON, no country listed, no country is blocked (block one: nftban geoban ban <CC>)"; fi ;;
        off) echo "GeoBan: OFF, no country is blocked; $n countries listed (switch on: nftban geoban enable)" ;;
        *)   echo "GeoBan: UNKNOWN, the switch could not be read" ;;
    esac
    echo ""
    nftban_cmd_geoip status "$@"
}

# _geoban_switch_file: the file that decides GEOBAN_ENABLED. When nftban.conf.local sets the key it
# wins over the module file, so enable/disable write there.
_geoban_switch_file() {
    local central="${NFTBAN_CONFIG_DIR}/nftban.conf.local"
    if [[ -f "$central" ]] && grep -q "^GEOBAN_ENABLED=" "$central" 2>/dev/null; then
        printf '%s\n' "$central"
    else
        printf '%s\n' "${NFTBAN_CONFIG_DIR}/conf.d/geoban/main.conf.local"
    fi
}

# _geoban_switch_apply: put the saved switch in force with a full sync. rc 0 only when the daemon
# reports the sync as fully applied. Without country files there is nothing to add or remove.
_geoban_switch_apply() {
    local n
    n=$(find "${NFTBAN_CONFIG_DIR}/geoban.d" -maxdepth 1 -name '50-ban-*.conf' -type f 2>/dev/null | wc -l) || n=0
    [[ "$n" -gt 0 ]] || return 0
    if ! declare -F nft_ipc_sync_or_apply >/dev/null 2>&1; then
        # shellcheck source=../lib/nft_ipc.sh
        source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || return 1
    fi
    NFTBAN_IPC_SYNC_LAST_EFFECT=""
    nft_ipc_sync_or_apply geoban || return 1
    [[ "${NFTBAN_IPC_SYNC_LAST_EFFECT:-}" == applied ]]
}

nftban_geoban_enable() {
    # Enable GeoBan module by writing to .local config file
    # This follows the standard pattern: base.conf + base.conf.local for overrides

    # Check prerequisites (nftban-core binary required for GeoBan)
    if declare -F nftban_prereq_check_geoban >/dev/null 2>&1; then
        nftban_prereq_check_geoban
        if ! nftban_prereq_satisfied; then
            nftban_prereq_report
            return 1
        fi
    fi

    local config_local
    config_local="$(_geoban_switch_file)"

    # Ensure directory exists
    if ! mkdir -p "$(dirname "$config_local")" 2>/dev/null; then
        echo "ERROR: $(dirname "$config_local") could not be created. Nothing was changed. Run the command from a root shell." >&2
        return 1
    fi

    # Source atomic file ops if not already loaded
    if ! declare -F nftban_atomic_write >/dev/null 2>&1; then
        # shellcheck source=../core/nftban_file_ops.sh
        source "${NFTBAN_LIB_DIR}/core/nftban_file_ops.sh" 2>/dev/null || true
    fi

    # Build content atomically: update existing key or create new file
    local content
    if [[ -f "$config_local" ]] && grep -q "^GEOBAN_ENABLED=" "$config_local"; then
        content=$(sed 's/^GEOBAN_ENABLED=.*/GEOBAN_ENABLED="true"/' "$config_local")
    elif [[ -f "$config_local" ]]; then
        content=$(cat "$config_local")
        content="${content}"$'\n'"GEOBAN_ENABLED=\"true\""
    else
        content="# GeoBan local overrides (user-managed)
# Generated by: nftban geoban enable
# Date: $(if declare -F nftban_timestamp >/dev/null 2>&1; then nftban_timestamp; else date -u +%Y-%m-%dT%H:%M:%SZ; fi)

GEOBAN_ENABLED=\"true\""
    fi

    # v1.241: a refused write used to end as "GeoBan module ENABLED".
    if ! _geoban_save_local "$config_local" "$content"; then
        echo "ERROR: GeoBan was not enabled: $config_local could not be written. Nothing was changed. Run the command from a root shell." >&2
        return 1
    fi

    # v1.241: the switch is applied now. It changed only the configuration file.
    if ! _geoban_switch_apply; then
        echo "ERROR: GeoBan is switched on in $config_local, but the firewall did not confirm the country blocks." >&2
        echo "       A blocked country may still have access. Run: nftban sync" >&2
        return 1
    fi

    echo "✓ GeoBan module ENABLED"
    echo ""
    echo "Configuration saved to: $config_local"
    echo ""
    echo "Next steps:"
    echo "  nftban geoban ban CN RU    # Block countries"
    echo "  nftban geoban list         # List active blocks"
    echo "  nftban geoban status       # Check module status"
}

nftban_geoban_disable() {
    # Disable GeoBan module by writing to .local config file
    # This follows the standard pattern: base.conf + base.conf.local for overrides

    local config_local
    config_local="$(_geoban_switch_file)"

    # Ensure directory exists
    if ! mkdir -p "$(dirname "$config_local")" 2>/dev/null; then
        echo "ERROR: $(dirname "$config_local") could not be created. Nothing was changed. Run the command from a root shell." >&2
        return 1
    fi

    # Source atomic file ops if not already loaded
    if ! declare -F nftban_atomic_write >/dev/null 2>&1; then
        # shellcheck source=../core/nftban_file_ops.sh
        source "${NFTBAN_LIB_DIR}/core/nftban_file_ops.sh" 2>/dev/null || true
    fi

    # Build content atomically: update existing key or create new file
    local content
    if [[ -f "$config_local" ]] && grep -q "^GEOBAN_ENABLED=" "$config_local"; then
        content=$(sed 's/^GEOBAN_ENABLED=.*/GEOBAN_ENABLED="false"/' "$config_local")
    elif [[ -f "$config_local" ]]; then
        content=$(cat "$config_local")
        content="${content}"$'\n'"GEOBAN_ENABLED=\"false\""
    else
        content="# GeoBan local overrides (user-managed)
# Generated by: nftban geoban disable
# Date: $(date -u +%Y-%m-%dT%H:%M:%SZ)

GEOBAN_ENABLED=\"false\""
    fi

    # v1.241: a refused write used to end as "GeoBan module DISABLED".
    if ! _geoban_save_local "$config_local" "$content"; then
        echo "ERROR: GeoBan was not disabled: $config_local could not be written. Nothing was changed. Run the command from a root shell." >&2
        return 1
    fi

    # v1.241: the country blocks leave the firewall now. They stayed in force up to v1.240.
    if ! _geoban_switch_apply; then
        echo "ERROR: GeoBan is switched off in $config_local, but the firewall did not confirm the removal of the country blocks." >&2
        echo "       The countries may still be blocked. Run: nftban sync" >&2
        return 1
    fi

    echo "✓ GeoBan module DISABLED"
    echo ""
    echo "Configuration saved to: $config_local"
    echo ""
    echo "No country is blocked by GeoBan now. The country list is kept for the next enable."
    echo "Other bans (manual, feeds, detection modules) stay in force."
    echo "To re-enable: nftban geoban enable"
}

# =============================================================================
# STATS FUNCTION (for scripts/API)
# =============================================================================

# The countries in geoban.d: one line "ban|whitelist <CC> <file>" for each. The kind comes from the
# file name the writer uses (50-ban-<CC>.conf / 40-whitelist-<CC>.conf, nftban_geoban_fetch_bash);
# no writer produces a ^MODE= line (v1.240 BUG-GEOBAN-STATS-ALWAYS-ZERO). Used by stats and config.
_nftban_geoban_country_files() {
    local file name
    for file in "$1"/*.conf; do
        [[ -f "$file" ]] || continue
        name=$(basename "$file" .conf)
        [[ "$name" =~ ^[0-9]+-(ban|whitelist)-([A-Za-z]{2})$ ]] || continue
        printf '%s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$file"
    done
}

nftban_geoban_stats() {
    local json_mode="false"

    # Check for --json flag
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode="true" || true
    done

    # Get banned countries from geoban.d directory
    local banned_countries=()
    local whitelisted_countries=()
    local total_blocked_ips=0

    # Read banned countries
    local geoban_dir="${NFTBAN_CONFIG_DIR}/geoban.d"
    if [[ -d "$geoban_dir" ]]; then
        # The range count is the data lines of the ban file the daemon loads (not the cache copy).
        local kind file cc count
        while IFS=' ' read -r kind cc file; do
            if [[ "$kind" == "ban" ]]; then
                banned_countries+=("$cc")
                count=$(grep -cE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?[[:space:]]*$' "$file" 2>/dev/null) || count=0
                total_blocked_ips=$((total_blocked_ips + ${count:-0}))
            else
                whitelisted_countries+=("$cc")
            fi
        done < <(_nftban_geoban_country_files "$geoban_dir")
    fi

    local banned_count=${#banned_countries[@]}
    local whitelisted_count=${#whitelisted_countries[@]}

    # Check if geoip database is available
    local geoip_enabled="false"
    local db_path
    db_path=$(cmd_get_geoip_database 2>/dev/null) || db_path=""
    [[ -n "$db_path" ]] && [[ -f "$db_path" ]] && geoip_enabled="true"

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local banned_json="["
        local first=true
        for cc in "${banned_countries[@]}"; do
            [[ "$first" == "false" ]] && banned_json+=","
            banned_json+="\"$cc\""
            first=false
        done
        banned_json+="]"

        local whitelist_json="["
        first=true
        for cc in "${whitelisted_countries[@]}"; do
            [[ "$first" == "false" ]] && whitelist_json+=","
            whitelist_json+="\"$cc\""
            first=false
        done
        whitelist_json+="]"

        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --argjson banned_count "$banned_count" \
                --argjson whitelisted_count "$whitelisted_count" \
                --argjson total_blocked_ips "$total_blocked_ips" \
                --argjson geoip_enabled "$geoip_enabled" \
                --argjson banned_countries "$banned_json" \
                --argjson whitelisted_countries "$whitelist_json" \
                '{
                    geoban: {
                        enabled: $geoip_enabled,
                        banned_countries: $banned_count,
                        whitelisted_countries: $whitelisted_count,
                        total_blocked_ips: $total_blocked_ips,
                        countries_banned: $banned_countries,
                        countries_whitelisted: $whitelisted_countries
                    }
                }')
        else
            data="{\"geoban\":{\"enabled\":$geoip_enabled,\"banned_countries\":$banned_count,\"whitelisted_countries\":$whitelisted_count,\"total_blocked_ips\":$total_blocked_ips,\"countries_banned\":$banned_json,\"countries_whitelisted\":$whitelist_json}}"
        fi

        json_output "true" "$data"
        return 0
    fi

    # Human-readable output
    echo "GeoBan Statistics"
    echo "================="
    echo ""
    echo "  GeoIP Enabled:      $geoip_enabled"
    echo "  Banned Countries:   $banned_count"
    echo "  Exceptions:         $whitelisted_count"
    echo "  Blocked ranges:     $total_blocked_ips (IPv4 CIDRs; GeoBan country data is IPv4 only)"
    echo ""
    if [[ $banned_count -gt 0 ]]; then
        echo "  Countries Banned:   ${banned_countries[*]}"
    fi
    if [[ $whitelisted_count -gt 0 ]]; then
        echo "  GeoBan exceptions:  ${whitelisted_countries[*]} (GeoBan blocking only)"
    fi
}

# =============================================================================
# CONFIG FUNCTION
# =============================================================================

nftban_geoban_config() {
    # Display GeoBan configuration settings
    # Args: json_mode (optional) - if "true", output JSON format
    local json_mode="${1:-false}"

    # Check for --json flag in arguments
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode="true" || true
    done

    local config_file="${NFTBAN_CONFIG_DIR}/conf.d/geoban/main.conf"
    local config_local="${config_file}.local"
    local geoban_dir="${NFTBAN_CONFIG_DIR}/geoban.d"
    local cache_dir="${NFTBAN_CACHE_DIR}/geoban"

    # Source config file if it exists to get current values
    # shellcheck source=/dev/null
    source "$config_file" 2>/dev/null || true
    # shellcheck source=/dev/null
    # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
    declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
    _source_local "$config_local"

    # Count configured countries
    local banned_count=0
    local whitelisted_count=0
    if [[ -d "$geoban_dir" ]]; then
        # v1.242: the same count as 'geoban stats'; it counted ^MODE= lines and was always 0.
        local _kind _cc _file
        while IFS=' ' read -r _kind _cc _file; do
            if [[ "$_kind" == "ban" ]]; then banned_count=$((banned_count + 1)); else whitelisted_count=$((whitelisted_count + 1)); fi
        done < <(_nftban_geoban_country_files "$geoban_dir")
    fi

    # Calculate cache size
    local cache_size="0"
    if [[ -d "$cache_dir" ]]; then
        cache_size=$(du -sh "$cache_dir" 2>/dev/null | cut -f1) || cache_size="0"
    fi

    if [[ "$json_mode" == "true" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg config_file "$config_file" \
                --arg config_local "$config_local" \
                --arg local_exists "$([[ -f "$config_local" ]] && echo "true" || echo "false")" \
                --arg enabled "${GEOBAN_ENABLED:-true}" \
                --arg atomic "${GEOBAN_ATOMIC:-true}" \
                --arg default_policy "${GEOBAN_DEFAULT_POLICY:-allow}" \
                --arg logging "${GEOBAN_LOGGING:-true}" \
                --arg log_blocks "${GEOBAN_LOG_BLOCKS:-false}" \
                --arg geoban_dir "$geoban_dir" \
                --arg cache_dir "$cache_dir" \
                --arg cache_size "$cache_size" \
                --argjson banned_count "$banned_count" \
                --argjson whitelisted_count "$whitelisted_count" \
                '{
                    config_file: $config_file,
                    config_local: $config_local,
                    local_exists: ($local_exists == "true"),
                    settings: {
                        enabled: ($enabled == "true"),
                        atomic: ($atomic == "true"),
                        default_policy: $default_policy,
                        logging: ($logging == "true"),
                        log_blocks: ($log_blocks == "true")
                    },
                    paths: {
                        geoban_dir: $geoban_dir,
                        cache_dir: $cache_dir,
                        cache_size: $cache_size
                    },
                    countries: {
                        banned: $banned_count,
                        whitelisted: $whitelisted_count
                    }
                }')
        else
            data="{\"config_file\":\"$config_file\",\"enabled\":${GEOBAN_ENABLED:-true}}"
        fi
        json_output "true" "$data"
        return 0
    fi

    # Human-readable output
    echo "GeoBan Configuration"
    echo "===================="
    echo ""
    echo "  Config File:    $config_file"
    echo "  Override File:  $config_local"
    if [[ -f "$config_local" ]]; then
        echo "  Status:         [Override Active]"
    else
        echo "  Status:         [Using defaults]"
    fi
    echo ""
    echo "Module Settings:"
    echo "  Enabled:        ${GEOBAN_ENABLED:-true}"
    echo "  Atomic Mode:    ${GEOBAN_ATOMIC:-true}"
    echo "  Default Policy: allow (a country that is not listed is not blocked)"
    [[ "${GEOBAN_DEFAULT_POLICY:-allow}" == "allow" ]] || echo "                  GEOBAN_DEFAULT_POLICY=${GEOBAN_DEFAULT_POLICY} is not applied: NFTBan has no allow-only mode"
    echo ""
    echo "Logging Settings:"
    echo "  Logging:        ${GEOBAN_LOGGING:-true}"
    echo "  Log Blocks:     ${GEOBAN_LOG_BLOCKS:-false}"
    echo ""
    echo "Paths:"
    echo "  Country Files:  $geoban_dir"
    echo "  Cache Dir:      $cache_dir"
    echo "  Cache Size:     $cache_size"
    echo ""
    echo "Countries:"
    echo "  Banned:         $banned_count"
    echo "  Exceptions:     $whitelisted_count"
    echo ""
    echo "To override settings, create/edit: $config_local"
}

# =============================================================================
# TEST FUNCTION
# =============================================================================

nftban_geoban_test() {
    # Test GeoBan module configuration and connectivity
    local json_mode="false"
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode="true" || true
    done

    echo "GeoBan Module Test"
    echo "=================="
    echo ""

    local errors=0

    # Test 1: Check config directory
    local config_dir="${NFTBAN_CONFIG_DIR}/conf.d/geoban"
    if [[ -d "$config_dir" ]] || [[ -f "${config_dir}/main.conf" ]]; then
        echo "  [PASS] Config directory exists"
    else
        echo "  [WARN] Config directory not found: $config_dir"
    fi

    # Test 2: Check nftban-core binary (Go implementation)
    local core_bin="${NFTBAN_LIB_DIR}/bin/nftban-core"
    if [[ -x "$core_bin" ]]; then
        echo "  [PASS] nftban-core binary found"
    else
        echo "  [FAIL] nftban-core binary not found: $core_bin"
        ((errors++)) || true
    fi

    # Test 3: Check cache directory
    local cache_dir="${NFTBAN_CACHE_DIR}/geoban"
    if [[ -d "$cache_dir" ]]; then
        echo "  [PASS] Cache directory exists"
    else
        echo "  [INFO] Cache directory will be created on first use"
    fi

    # Test 4: Check network connectivity to RIR
    if curl -s --max-time 5 --head "https://ftp.ripe.net" &>/dev/null; then
        echo "  [PASS] Network connectivity to RIRs OK"
    else
        echo "  [WARN] Cannot reach RIPE NCC (network issue?)"
    fi

    # Test 5: Check nftables
    if command -v nft &>/dev/null; then
        echo "  [PASS] nftables available"
    else
        echo "  [FAIL] nftables not found"
        ((errors++)) || true
    fi

    echo ""
    if [[ $errors -eq 0 ]]; then
        echo "All tests passed!"
        return 0
    else
        echo "Tests completed with $errors error(s)"
        return 1
    fi
}

# =============================================================================
# HELP
# =============================================================================


nftban_geoban_help() {
    cat <<'EOF'
GeoBan Country Blocking

Usage:
  nftban geoban enable                     # Switch GeoBan on: all listed countries are blocked
  nftban geoban disable                    # Switch GeoBan off: no country is blocked, the list is kept
  nftban geoban ban <CC> [CC...]           # Ban country traffic
  nftban geoban unban <CC> [CC...]         # Remove country ban
  nftban geoban whitelist <CC> [CC...]     # GeoBan exception: never GeoBan-block this country
  nftban geoban unwhitelist <CC> [CC...]   # Remove a GeoBan exception
  nftban geoban list                       # List active country blocks
  nftban geoban status                     # Show the switch, the number of countries and the lookup database
  nftban geoban refresh                    # Download the address lists of all active countries again
  nftban geoban update                     # Same as refresh (lookup database: nftban geoip update)
  nftban geoban config                     # Show GeoBan configuration
  nftban geoban stats                      # Show GeoBan statistics
  nftban geoban test                       # Test GeoBan config/connectivity
  nftban geoban help                       # Show this help

GeoBan exceptions ("whitelist"):
  An exception removes a country's addresses from GeoBan blocking only. It is not a
  global whitelist: feeds, detection modules (LoginMon, DDoS, PortScan, BotGuard) and
  manual bans keep blocking those addresses. A country cannot be both blocked and excepted.
  Country data is IPv4 only (IPv6 is not downloaded).

GeoBan health (nftban health / validator, contract M81-3):
  The GeoBan health state comes from the country files GeoBan blocks from: loaded, primed
  (valid, not confirmed by a full sync yet), degraded (a file is unreadable, empty or has
  invalid lines) or idle (no country selected). A GeoIP lookup database that is missing or
  older than 45 days is a separate warning; it does not affect blocking.

enable / disable:
  disable removes all country blocks from the firewall and keeps the country list. enable
  puts them back. Both apply at once; if the firewall does not confirm, they exit 1.
  They act on the entire module. With a country code or any other argument they
  change nothing and exit 1. For one country use: nftban geoban ban|unban <CC>

Country Codes:
  Use ISO 3166-1 alpha-2 codes (2 letters, uppercase)
  Examples: CN (China), RU (Russia), US (United States), GB (United Kingdom)

Examples:
  nftban geoban ban CN RU              # Block China and Russia
  nftban geoban whitelist US GB        # Exempt USA and UK from GeoBan blocking only
  nftban geoban list                   # Show active blocks
  nftban geoban unban CN               # Remove China block
  nftban geoban status                 # Check GeoBan status

Notes:
  • Country address lists are stored in /etc/nftban/geoban.d/ (50-ban-<CC>.conf)
  • ban and unban are queued and reach the firewall within about 2 minutes
  • Under memory pressure the daemon can skip the country blocks; nftban status shows it

EOF
}

# Export the main function
# Exit marker for testing validation
command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "geoban"

export -f nftban_cmd_geoban
export -f _nftban_geoban_module_args_ok
export -f nftban_geoban_enable
export -f nftban_geoban_disable
export -f _nftban_geoban_country_files
export -f nftban_geoban_stats
export -f nftban_geoban_config
export -f nftban_geoban_test
export -f nftban_geoban_help
