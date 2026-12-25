#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.1.0 - Trust CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI handler for trusted provider IP range management
#
# meta:name="cmd_trust"
# meta:type="cli"
# meta:header="Trust CLI Handler"
# meta:version="1.45.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI handler for trusted provider IP whitelist management"
# meta:input="User commands (list, enable, disable, update, status)"
# meta:output="Manages trusted provider IP ranges (Cloudflare, AWS, Google, etc.)"
# meta:depends="bash,curl,nftban_trust.sh"
# meta:created_date="2026-01-15"
#
# meta:inventory.files="nftban_trust.sh,nftban_output.sh,strict.sh,version.sh"
# meta:inventory.binaries="curl"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files="conf.d/trust.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network="outbound:https (provider APIs)"
# meta:inventory.privileges="root"
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

# Load JSON helper for --json support
[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    # Fallback to manual strict mode
    set -Eeuo pipefail
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

IFS=$'\n\t'

# =============================================================================
# TRUST COMMAND HANDLER
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_trust="enable disable update"

nftban_cmd_trust() {
    # Strip flags (--json, -j) from positional args before parsing
    local -a positional=()
    for arg in "$@"; do
        case "$arg" in
            --json|-j) export NFTBAN_JSON="true" ;;
            *)         positional+=("$arg") ;;
        esac
    done

    local action="${positional[0]:-status}"
    local provider="${positional[1]:-}"

    # v1.241: words after the provider were dropped and the provider was changed.
    case "$action" in
        enable|disable|update)
            local _tn=2 _tp="<PROVIDER>"
            [[ "$action" == "update" ]] && _tp="[PROVIDER]"
            case "$provider" in -h|--help) ;; -*) _tn=1 ;; esac
            (( ${#positional[@]} <= _tn )) || nftban_refuse_extra_args "trust ${action}" \
                "Usage: nftban trust ${action} ${_tp}. One provider at a time; there is no dry run." "${positional[@]:_tn}" || return 1
            ;;
    esac

    # Load core trust module
    if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_trust.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_trust.sh" || return 1
    else
        echo "ERROR: Trust module not found" >&2
        return 1
    fi

    # v1.141 PR-A (BUG-B6/B7/B8 + help-inertness contract): if the user is asking
    # for --help|-h|help on enable|disable|update, BYPASS the EUID gate. Help text
    # is operator-side guidance and must be readable without root. Prior to v1.141,
    # `nftban trust enable --help` as non-root short-circuited at the EUID gate
    # below with rc=1 BEFORE the action arm got a chance to print help.
    case "$action" in
        enable|disable|update)
            case "$provider" in -h|--help|help)
                # fall through to action arm; action arm handles help itself
                ;;
                *)
                    if [[ "$EUID" -ne 0 ]]; then
                        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
                        echo "Hint: run trust $action from a root shell; membership of the nftban" >&2
                        echo "      group is not enough." >&2
                        return 1
                    fi
                    ;;
            esac
            ;;
        load)
            if [[ "$EUID" -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges" >&2
                echo "Hint: run trust $action from a root shell; membership of the nftban" >&2
                echo "      group is not enough." >&2
                return 1
            fi
            ;;
    esac

    case "$action" in
        list)
            nftban_trust_list
            ;;
        enable)
            # v1.141 PR-A (BUG-B6): intercept --help BEFORE invoking nftban_trust_enable
            # (which upcases ${1^^} and treats --HELP as "Unknown provider").
            case "$provider" in -h|--help|help)
                cat <<'TRUST_ENABLE_HELP'
nftban trust enable <PROVIDER> — enable a trusted-IP provider

Usage:
    nftban trust enable <PROVIDER>        Enable the named provider
    nftban trust enable --help            Show this help text

Run `nftban trust list` to see available providers on this host.

Exit codes:
    0    Provider enabled and applied to the firewall
    1    Unknown provider, enablement failed, or saved but NOT applied
         to the firewall (the output names the reason; apply: nftban sync)
TRUST_ENABLE_HELP
                return 0
                ;;
            esac
            if [[ -z "$provider" ]]; then
                echo "ERROR: Provider name required" >&2
                echo "Usage: nftban trust enable <PROVIDER>" >&2
                echo ""
                echo "Available providers:"
                nftban_trust_list_providers
                return 1
            fi
            nftban_trust_enable "$provider"
            ;;
        disable)
            # v1.141 PR-A (BUG-B7): same upcase trap as enable.
            case "$provider" in -h|--help|help)
                cat <<'TRUST_DISABLE_HELP'
nftban trust disable <PROVIDER> — disable a trusted-IP provider

Usage:
    nftban trust disable <PROVIDER>       Disable the named provider
    nftban trust disable --help           Show this help text

Run `nftban trust list` to see currently enabled providers.

Exit codes:
    0    Provider disabled (or already disabled)
    1    Unknown provider or disable failed
TRUST_DISABLE_HELP
                return 0
                ;;
            esac
            if [[ -z "$provider" ]]; then
                echo "ERROR: Provider name required" >&2
                echo "Usage: nftban trust disable <PROVIDER>" >&2
                return 1
            fi
            nftban_trust_disable "$provider"
            ;;
        update)
            # v1.141 PR-A (BUG-B8): same upcase trap as enable/disable.
            case "$provider" in -h|--help|help)
                cat <<'TRUST_UPDATE_HELP'
nftban trust update [PROVIDER] — refresh trusted-IP provider state

Usage:
    nftban trust update                   Refresh all enabled providers
    nftban trust update <PROVIDER>        Refresh only the named provider
    nftban trust update --help            Show this help text

Run `nftban trust list` to see currently enabled providers.

Exit codes:
    0    Refresh completed and applied to the firewall
    1    Unknown provider, provider not enabled, a refresh failed, or the
         refreshed ranges are saved but NOT applied (apply: nftban sync)
TRUST_UPDATE_HELP
                return 0
                ;;
            esac
            if [[ -n "$provider" ]]; then
                nftban_trust_update "$provider"
            else
                nftban_trust_update_all
            fi
            ;;
        load)
            nftban_trust_load
            ;;
        status)
            case "$provider" in   # v1.242: an option was read as a provider name
                --quiet|-q) provider="" ;;
                -*) echo "ERROR: Unknown option: $provider (usage: nftban trust status [PROVIDER] [--json])" >&2; return 1 ;;
            esac
            if [[ -n "$provider" ]]; then
                nftban_trust_status "$provider"
            else
                nftban_trust_status_all
            fi
            ;;
        config)
            _nftban_trust_config
            ;;
        stats)
            _nftban_trust_stats
            ;;
        test)
            _nftban_trust_test
            ;;
        help|--help|-h)
            _nftban_trust_help
            ;;
        *)
            echo "ERROR: Unknown trust action: $action" >&2
            echo ""
            _nftban_trust_help
            return 1
            ;;
    esac
}

# =============================================================================
# CONFIG / STATS / TEST SUBCOMMANDS (v1.29.0)
# =============================================================================

_nftban_trust_config() {
    # Show trust module configuration
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/trust.conf"
    local config_local="${config_file}.local"

    if [[ "${NFTBAN_JSON:-}" == "true" ]]; then
        if command -v jq &>/dev/null; then
            jq -n \
                --arg config_file "$config_file" \
                --arg config_local "$config_local" \
                --arg local_exists "$([[ -f "$config_local" ]] && echo "true" || echo "false")" \
                --arg enabled "${TRUST_ENABLED:-true}" \
                --arg auto_update "false" \
                --arg update_interval "none" \
                --arg cache_dir "${TRUST_CACHE_DIR:-/var/lib/nftban/trust/cache}" \
                --arg log_file "${TRUST_LOG_FILE:-/var/log/nftban/trust.log}" \
                '{
                    config_file: $config_file,
                    config_local: $config_local,
                    local_exists: ($local_exists == "true"),
                    settings: {
                        enabled: ($enabled == "true"),
                        auto_update: ($auto_update == "true"),
                        update_interval_hours: ($update_interval | tonumber),
                        cache_dir: $cache_dir,
                        log_file: $log_file
                    }
                }'
        else
            printf '{"config_file":"%s","enabled":"%s"}\n' "$config_file" "${TRUST_ENABLED:-true}"
        fi
        return 0
    fi

    echo "Trust Module Configuration"
    echo "=========================="
    echo ""
    echo "  Config File:      $config_file"
    echo "  Override File:    $config_local"
    if [[ -f "$config_local" ]]; then
        echo "  Status:           [Override Active]"
    else
        echo "  Status:           [Using defaults]"
    fi
    echo ""
    echo "Settings:"
    echo "  Module Enabled:   ${TRUST_ENABLED:-true}"
    # v1.240 (trust audit D5): no timer or maintenance step refreshes provider ranges, and
    # TRUST_AUTO_UPDATE / _INTERVAL / MIN_RANGES / MAX_RANGES / DOWNLOAD_TIMEOUT have no reader.
    echo "  Auto-Update:      not available — ranges change only when you run 'nftban trust update'"
    echo "  Cache Directory:  ${TRUST_CACHE_DIR:-/var/lib/nftban/trust/cache}"
    echo "  Log File:         ${TRUST_LOG_FILE:-/var/log/nftban/trust.log}"
    echo "  Limits:           per provider, built in (TRUST_MIN_RANGES, TRUST_MAX_RANGES and"
    echo "                    TRUST_DOWNLOAD_TIMEOUT are not applied)"
    echo "  Enabled providers are stored in: ${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"
    echo ""
    echo "To override settings, create/edit: $config_local"
}

_nftban_trust_stats() {
    # Show trust module statistics
    local cache_dir="${TRUST_CACHE_DIR:-/var/lib/nftban/trust/cache}"
    local total_ipv4=0
    local total_ipv6=0
    local enabled_count=0
    local total_providers=0

    # Count providers and ranges
    if declare -f nftban_trust_list_providers &>/dev/null; then
        for provider in "${TRUST_PROVIDER_LIST[@]:-}"; do
            [[ -z "$provider" ]] && continue
            ((total_providers++)) || true
            if _trust_is_enabled "$provider" 2>/dev/null; then
                ((enabled_count++)) || true
                local ipv4_cache ipv6_cache
                ipv4_cache=$(_trust_get_cache_file "$provider" "ipv4" 2>/dev/null || echo "")
                ipv6_cache=$(_trust_get_cache_file "$provider" "ipv6" 2>/dev/null || echo "")
                [[ -f "$ipv4_cache" ]] && total_ipv4=$((total_ipv4 + $(_trust_count_ranges "$ipv4_cache")))
                [[ -f "$ipv6_cache" ]] && total_ipv6=$((total_ipv6 + $(_trust_count_ranges "$ipv6_cache"))) || true
            fi
        done
    fi

    # Check whitelist files
    local whitelist_count=0
    local whitelist_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d"
    if [[ -d "$whitelist_dir" ]]; then
        whitelist_count=$(find "$whitelist_dir" -name "30-trust-*.conf" 2>/dev/null | wc -l)
    fi

    if [[ "${NFTBAN_JSON:-}" == "true" ]]; then
        if command -v jq &>/dev/null; then
            jq -n \
                --argjson total_providers "$total_providers" \
                --argjson enabled_count "$enabled_count" \
                --argjson total_ipv4 "$total_ipv4" \
                --argjson total_ipv6 "$total_ipv6" \
                --argjson whitelist_files "$whitelist_count" \
                '{
                    stats: {
                        total_providers: $total_providers,
                        enabled_providers: $enabled_count,
                        total_ipv4_ranges: $total_ipv4,
                        total_ipv6_ranges: $total_ipv6,
                        whitelist_files: $whitelist_files
                    }
                }'
        else
            printf '{"stats":{"enabled":%d,"ipv4":%d,"ipv6":%d}}\n' "$enabled_count" "$total_ipv4" "$total_ipv6"
        fi
        return 0
    fi

    echo "Trust Module Statistics"
    echo "======================"
    echo ""
    echo "  Providers:        $enabled_count / $total_providers enabled"
    echo "  IPv4 Ranges:      $total_ipv4"
    echo "  IPv6 Ranges:      $total_ipv6"
    echo "  Total Ranges:     $((total_ipv4 + total_ipv6))"
    echo "  Whitelist Files:  $whitelist_count"
    echo ""
}

_nftban_trust_test() {
    # Test trust module prerequisites and connectivity
    echo "Trust Module Test"
    echo "================="
    echo ""

    local errors=0

    # Test 1: Config file
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/trust.conf"
    if [[ -f "$config_file" ]]; then
        echo "  [PASS] Config file exists"
    else
        echo "  [FAIL] Config file missing: $config_file"
        ((errors++)) || true
    fi

    # Test 2: curl available
    if command -v curl &>/dev/null; then
        echo "  [PASS] curl available"
    else
        echo "  [FAIL] curl not available (required for provider downloads)"
        ((errors++)) || true
    fi

    # Test 3: Cache directory writable
    local cache_dir="${TRUST_CACHE_DIR:-/var/lib/nftban/trust/cache}"
    if [[ -d "$cache_dir" ]] && [[ -w "$cache_dir" ]]; then
        echo "  [PASS] Cache directory writable: $cache_dir"
    elif [[ -d "$cache_dir" ]]; then
        echo "  [WARN] Cache directory not writable: $cache_dir"
    else
        echo "  [WARN] Cache directory missing: $cache_dir (will be created on first use)"
    fi

    # Test 4: Provider list loaded
    local provider_count=0
    if [[ -n "${TRUST_PROVIDER_LIST[*]:-}" ]]; then
        provider_count=${#TRUST_PROVIDER_LIST[@]}
    fi
    if [[ $provider_count -gt 0 ]]; then
        echo "  [PASS] $provider_count providers registered"
    else
        echo "  [FAIL] No providers registered"
        ((errors++)) || true
    fi

    # Test 5: Connectivity (try Cloudflare as canary)
    if curl -sf --max-time 5 "https://www.cloudflare.com/ips-v4" &>/dev/null; then
        echo "  [PASS] Internet connectivity (Cloudflare reachable)"
    else
        echo "  [WARN] Cannot reach Cloudflare — downloads may fail"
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
# HELP TEXT
# =============================================================================

_nftban_trust_help() {
    # Load output module for standard banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        nftban_banner
    fi

    cat <<HELP

USAGE:
    nftban trust <command> [provider] [--json]

OPTIONS:
    --json, -j      Output in JSON format (machine-readable)

COMMANDS:
    list                List all available trusted providers
                        Shows enabled/disabled status for each

    enable <PROVIDER>   Enable a trusted provider
                        - Downloads provider IP ranges
                        - Adds to system whitelist
                        - Applies to nftables

    disable <PROVIDER>  Disable a trusted provider
                        - Removes from whitelist
                        - Removes from nftables

    update [PROVIDER]   Update IP ranges
                        - If PROVIDER specified, updates only that provider
                        - If omitted, updates all enabled providers

    load                Reload all enabled providers from disk
                        - Re-applies whitelist without downloading

    status [PROVIDER]   Show status
                        - If PROVIDER specified, shows detailed status
                        - If omitted, shows summary of all providers

    config              Show trust module configuration
    stats               Show trust module statistics
    test                Test prerequisites and connectivity
    help                Show this help message

SUPPORTED PROVIDERS:
    CLOUDFLARE          Cloudflare CDN/Proxy IP ranges
    QUICCLOUD           QUIC.cloud / LiteSpeed CDN IP ranges
    AWS                 Amazon Web Services IP ranges
    GOOGLE              Google Cloud Platform IP ranges
    AZURE               Microsoft Azure IP ranges
    DIGITALOCEAN        DigitalOcean IP ranges
    FASTLY              Fastly CDN IP ranges

EXAMPLES:
    # List all providers
    nftban trust list

    # Enable Cloudflare
    nftban trust enable CLOUDFLARE

    # Enable AWS
    nftban trust enable AWS

    # Check status
    nftban trust status

    # Update all enabled providers
    nftban trust update

    # Update only Cloudflare
    nftban trust update CLOUDFLARE

    # Disable Google Cloud
    nftban trust disable GOOGLE

CONFIGURATION:
    Config file: /etc/nftban/conf.d/trust.conf
    User overrides: /etc/nftban/nftban.conf.local

    Key settings:
      TRUST_CLOUDFLARE_ENABLED="true|false"
      TRUST_AWS_ENABLED="true|false"
      (TRUST_AUTO_UPDATE is not applied: there is no automatic refresh)

WHY USE TRUSTED PROVIDERS?
    If you use CDN/cloud services:
    - Traffic comes from provider IPs, not real client IPs
    - Need to whitelist them to avoid blocking legitimate traffic
    - Providers update their IP ranges periodically
    - Run "nftban trust update" to refresh the ranges (there is no automatic refresh)

FILES:
    Cache: /var/lib/nftban/trust/cache/
    Whitelist: /etc/nftban/whitelist.d/30-trust-*.conf
    Logs: ${NFTBAN_LOG_DIR}/trust.log

NOTES:
    - Ranges are refreshed only by "nftban trust update" (no timer runs it)
    - Provider IPs change occasionally
    - IPv4 and IPv6 support (where available)
    - Cloudflare is also accessible via: nftban cloudflare

For more information:
    https://docs.nftban.com/modules/trust

HELP
}

# =============================================================================
# EXPORT FUNCTION
# =============================================================================

export -f nftban_cmd_trust
export -f _nftban_trust_help
export -f _nftban_trust_config
export -f _nftban_trust_stats
export -f _nftban_trust_test

# =============================================================================
# END OF CLI HANDLER
# =============================================================================
