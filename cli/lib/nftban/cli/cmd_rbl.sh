#!/usr/bin/env bash
# =============================================================================
# NFTBan - RBL CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI interface for RBL (Real-time Blackhole List) monitoring
#
# meta:name="cmd_rbl"
# meta:type="cli"
# meta:header="RBL CLI Handler"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="CLI commands for RBL monitoring and watchlist management"
# meta:created_date="2025-12-31"
# meta:updated_date="2026-01-13"
#
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/rbl/main.conf, /etc/nftban/conf.d/rbl/watchlist.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="conditional"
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
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi
# =============================================================================

# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_RBL_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_RBL_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================

# Load RBL core module
if [[ ! $(type -t nftban_rbl_check_ip) == "function" ]]; then
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_rbl.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_rbl.sh" || return 1
    else
        echo "ERROR: nftban_rbl.sh not found" >&2
        return 1
    fi
fi

# Load output module for banner
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
fi

# =============================================================================
# HELP FUNCTIONS
# =============================================================================

nftban_cmd_rbl_help() {
    # Show RBL command help

    # v1.242: section title only; the version is in the shared banner.
    # v1.237 (BUG-CLI-HELP-PRINTS-LITERAL-NFTBAN_LOG_DIR): the body is an UNQUOTED heredoc so
    # ${NFTBAN_LOG_DIR} prints the resolved path. Other $, ` and \ in the body are escaped.
    printf '╔══════════════════════════════════════════════════════════════════╗\n'
    printf '║                          RBL Monitoring                          ║\n'
    printf '╚══════════════════════════════════════════════════════════════════╝\n'
    cat <<EOF

USAGE:
  nftban rbl <subcommand> [options]

SUBCOMMANDS:
  check       Check specific IP(s) against RBL servers (parallel DNS)
  server      Check full server (all IPs + hostname)
  status      Show RBL monitoring status
  list        List the zones rbl check queries (mode, skipped zones + reason)
  enable      Enable scheduled RBL checks
  disable     Disable scheduled RBL checks
  cache       Manage RBL cache
  alert       Test alert system
  critical    Manage critical IPs (mail, web, panel servers)
  watchlist   Monitor external IPs of interest (customers, partners)
  config      Show RBL configuration
  stats       Show RBL statistics
  test        Test RBL configuration/connectivity
  providers   Inspect the typed provider registry (list/validate/test/explain)

CHECK OPTIONS:
  --ip IP           Check specific IP address
  --fresh           Ignore cache, force fresh check
  --json            Output in JSON format
  --verbose         Show all results (including clean)
  --quiet           Minimal output (for cron)
  --alert           Send alert email if listings found
  --sequential      Use sequential DNS (default: parallel)

CACHE OPTIONS:
  purge             Purge all cache files
  purge --ip IP     Purge cache for specific IP
  show              Show cache statistics

CRITICAL IPS OPTIONS:
  list              Show configured critical IPs
  add IP TAG        Add critical IP (tag: mail, web, panel)
  remove IP         Remove critical IP

WATCHLIST OPTIONS:
  list              Show all watched IPs
  add IP [DESC]     Add IP to watchlist with description
  remove IP         Remove IP from watchlist
  check             Check all watched IPs against RBLs
  check --alert     Check watched IPs and send alerts

EXAMPLES:
  # Check full server (all IPs + hostname)
  nftban rbl server check

  # Check full server with fresh results
  nftban rbl server check --fresh

  # Check specific IP
  nftban rbl check --ip 192.0.2.10

  # Check with alert email
  nftban rbl check --alert

  # Show status
  nftban rbl status

  # List RBL providers
  nftban rbl list

  # Enable checks (nftban-rbl-check.timer: 02:00 and 14:00 daily)
  nftban rbl enable

  # Purge cache
  nftban rbl cache purge

  # Add mail server as critical IP
  nftban rbl critical add 203.0.113.10 mail

  # List critical IPs
  nftban rbl critical list

  # Add customer server to watchlist
  nftban rbl watchlist add 198.51.100.5 "Customer ABC mail server"

  # Check all watched IPs
  nftban rbl watchlist check --alert

CONFIGURATION:
  /etc/nftban/conf.d/rbl/main.conf       Main configuration
  /etc/nftban/conf.d/rbl/main.conf.local User overrides
  /etc/nftban/conf.d/rbl/rbls.conf       RBL providers list
  /etc/nftban/conf.d/rbl/custom.conf     Custom enable/disable
  /etc/nftban/conf.d/rbl/watchlist.conf  Watched IPs

CACHE LOCATION:
  ${NFTBAN_RBL_CACHE_DIR:-/var/cache/nftban/rbl}/{IP}.cache   Cached results per IP

PERFORMANCE:
  Parallel DNS queries (default): seconds for the configured providers
  Sequential DNS queries: minutes for the configured providers
  (see \`nftban rbl list\` for the effective provider set)

For more information: https://nftban.com/docs/rbl
EOF
}

# =============================================================================
# MAIN COMMAND HANDLER
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_rbl="providers"

nftban_cmd_rbl() {
    # Main RBL command handler
    # Args: subcommand [options]

    local subcommand="${1:-}"

    if [[ -z "$subcommand" ]] || [[ "$subcommand" == "help" ]] || [[ "$subcommand" == "--help" ]] || [[ "$subcommand" == "-h" ]]; then
        nftban_cmd_rbl_help
        return 0
    fi

    # Shift to get remaining args
    shift

    case "$subcommand" in
        check)
            nftban_cmd_rbl_check "$@"
            ;;
        server)
            nftban_cmd_rbl_server "$@"
            ;;
        status)
            nftban_cmd_rbl_status "$@"
            ;;
        config)
            nftban_cmd_rbl_config "$@"
            ;;
        stats)
            nftban_cmd_rbl_stats "$@"
            ;;
        test)
            nftban_cmd_rbl_test "$@"
            ;;
        list)
            nftban_cmd_rbl_list "$@"
            ;;
        enable)
            nftban_cmd_rbl_enable "$@"
            ;;
        disable)
            # v1.241: extra words were dropped and the command ran.
            (( $# == 0 )) || nftban_refuse_extra_args "rbl disable" \
                "Usage: nftban rbl disable. It has no options and no dry run." "$@" || return 1
            nftban_cmd_rbl_disable "$@"
            ;;
        cache)
            nftban_cmd_rbl_cache "$@"
            ;;
        alert)
            nftban_cmd_rbl_alert "$@"
            ;;
        critical)
            nftban_cmd_rbl_critical "$@"
            ;;
        watchlist)
            nftban_cmd_rbl_watchlist "$@"
            ;;
        providers)
            nftban_cmd_rbl_providers "$@"
            ;;
        *)
            echo "ERROR: Unknown subcommand: $subcommand" >&2
            echo "Run 'nftban rbl help' for usage" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# SUBCOMMAND IMPLEMENTATIONS
# =============================================================================

# =============================================================================
# CONFIG AND STATS COMMANDS
# =============================================================================

nftban_cmd_rbl_config() {
    # Show RBL configuration
    local format="text"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) format="json"; shift ;;
            *) shift ;;
        esac
    done

    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf"
    local config_local="${config_file}.local"
    # v1.239: Enabled comes from THE shared module rule (main.conf < main.conf.local <
    # nftban.conf.local, nftban_bool_is_true), the same answer status and health give. It was the
    # sourced variable with an unreachable ':-YES' default.
    local _rbl_en="UNKNOWN" _rbl_rc=3
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    case "$_rbl_rc" in 0) _rbl_en="YES" ;; 1) _rbl_en="NO" ;; esac

    if [[ "$format" == "json" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --arg config_file "$config_file" \
                --arg config_local "$config_local" \
                --arg local_exists "$([[ -f "$config_local" ]] && echo "true" || echo "false")" \
                --arg enabled "$_rbl_en" \
                --arg auto_discover "${NFTBAN_RBL_AUTO_DISCOVER_IPS:-YES}" \
                --arg check_ipv6 "${NFTBAN_RBL_CHECK_IPV6:-YES}" \
                --arg cache_ttl "${NFTBAN_RBL_CACHE_TTL:-24}" \
                --arg alert_email "${NFTBAN_RBL_ALERT_EMAIL:-}" \
                '{
                    config_file: $config_file,
                    config_local: $config_local,
                    local_exists: ($local_exists == "true"),
                    settings: {
                        enabled: (if $enabled == "UNKNOWN" then null else ($enabled == "YES") end),
                        auto_discover: ($auto_discover == "YES"),
                        check_ipv6: ($check_ipv6 == "YES"),
                        cache_ttl_hours: ($cache_ttl | tonumber),
                        alert_email: $alert_email
                    }
                }')
        else
            data="{\"config_file\":\"$config_file\"}"
        fi
        json_output "true" "$data"
        return 0
    fi

    echo "RBL Configuration"
    echo "================="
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
    echo "  Enabled:        ${_rbl_en}$([[ "$_rbl_en" == UNKNOWN ]] && echo ' (rbl config missing or unreadable)')"
    echo "  Auto-Discover:  ${NFTBAN_RBL_AUTO_DISCOVER_IPS:-YES}"
    echo "  Check IPv6:     ${NFTBAN_RBL_CHECK_IPV6:-YES}"
    echo "  Cache TTL:      ${NFTBAN_RBL_CACHE_TTL:-24} hours"
    echo "  Alert Email:    ${NFTBAN_RBL_ALERT_EMAIL:-(not set)}"
    echo ""
    echo "Scope:"
    echo "  RBL is advisory reputation monitoring (observe-only), not firewall blocking."
    echo "  A DNSBL check cannot determine a provider-specific Proofpoint/iCloud bounce."
    echo ""
    echo "To override settings, create/edit: $config_local"
}

nftban_cmd_rbl_stats() {
    # Show RBL statistics
    local format="text"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) format="json"; shift ;;
            *) shift ;;
        esac
    done

    # Count cache entries
    # v1.240 (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR): the fallback is the
    # writer's default (core/nftban_rbl.sh NFTBAN_RBL_CACHE_DIR), not /var/log/nftban/rbl.
    local _rbl_dir="${NFTBAN_RBL_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}"
    local cache_count=0
    if [[ -d "$_rbl_dir" ]]; then
        cache_count=$(find "$_rbl_dir" -name "*.cache" 2>/dev/null | wc -l)
    fi

    # Get last check time
    local last_check=""
    local last_check_file="$_rbl_dir/last_check"
    if [[ -f "$last_check_file" ]]; then
        last_check=$(cat "$last_check_file" 2>/dev/null || echo "")
    fi

    # Count providers: the set the check queries (registry projection, or legacy rbls.conf).
    local provider_count=0
    if declare -F nftban_rbl_effective_providers >/dev/null 2>&1; then
        provider_count=$(nftban_rbl_effective_providers 2>/dev/null | wc -l) || provider_count=0
    else
        provider_count=$(nftban_rbl_load_providers 2>/dev/null | wc -l) || provider_count=0
    fi

    if [[ "$format" == "json" ]] && declare -f json_output >/dev/null 2>&1; then
        local data
        if command -v jq &>/dev/null; then
            data=$(jq -n \
                --argjson cache_count "$cache_count" \
                --argjson provider_count "$provider_count" \
                --arg last_check "$last_check" \
                '{
                    stats: {
                        cached_ips: $cache_count,
                        rbl_providers: $provider_count,
                        last_check: (if $last_check == "" then null else $last_check end)
                    }
                }')
        else
            data="{\"stats\":{\"cached_ips\":$cache_count,\"rbl_providers\":$provider_count}}"
        fi
        json_output "true" "$data"
        return 0
    fi

    echo "RBL Statistics"
    echo "=============="
    echo ""
    echo "  Cached IPs:     $cache_count"
    echo "  RBL Providers:  $provider_count"
    echo "  Last Check:     ${last_check:-(never)}"
    echo ""
}

nftban_cmd_rbl_test() {
    # Test RBL module configuration and connectivity
    echo "RBL Module Test"
    echo "==============="
    echo ""

    local errors=0

    # Test 1: Check config file
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf"
    if [[ -f "$config_file" ]]; then
        echo "  [PASS] Config file exists"
    else
        echo "  [FAIL] Config file missing: $config_file"
        ((errors++)) || true
    fi

    # Test 2: Check DNS resolution capability
    if command -v dig &>/dev/null || command -v host &>/dev/null || command -v nslookup &>/dev/null; then
        echo "  [PASS] DNS lookup tool available"
    else
        echo "  [FAIL] No DNS lookup tool (dig, host, or nslookup)"
        ((errors++)) || true
    fi

    # Test 3: Test DNS resolution
    if host -W 3 google.com &>/dev/null 2>&1 || dig +short +time=3 google.com &>/dev/null 2>&1; then
        echo "  [PASS] DNS resolution working"
    else
        echo "  [WARN] DNS resolution may have issues"
    fi

    # Test 4: Check RBL providers loaded
    local provider_count
    provider_count=$(nftban_rbl_load_providers 2>/dev/null | wc -l) || provider_count=0
    if [[ $provider_count -gt 0 ]]; then
        echo "  [PASS] $provider_count RBL providers loaded"
    else
        echo "  [FAIL] No RBL providers loaded"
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
# IP CHECK COMMANDS
# =============================================================================

nftban_cmd_rbl_check() {
    # Check IPs against RBL servers (parallel DNS by default)
    # Options: --ip, --fresh, --json, --verbose, --quiet, --alert, --sequential

    local ip=""
    local fresh=0
    local format="text"
    local verbose=0
    local quiet=0
    local alert=0
    local sequential=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ip)
                ip="$2"
                shift 2
                ;;
            --fresh)
                fresh=1
                shift
                ;;
            --json)
                format="json"
                shift
                ;;
            --verbose)
                verbose=1
                export NFTBAN_RBL_VERBOSE="YES"
                shift
                ;;
            --quiet)
                quiet=1
                shift
                ;;
            --alert)
                alert=1
                shift
                ;;
            --sequential)
                sequential=1
                shift
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    # Get IPs to check
    local ips_to_check=()

    # v1.220.0: entries are TAB-delimited "<ip>\t<tag>" (tag may be empty). A TAB
    # can never appear inside an IP address, so full IPv6 addresses survive intact
    # (the legacy ":"-split truncated 2a01:... to "2a01").
    if [[ -n "$ip" ]]; then
        # F-RBL-2: manual --ip must be classified before lookup — a non-public
        # address never reaches a DNSBL, a stale cache read, or the counts.
        if nftban_rbl_admit_candidate "$ip" "$quiet"; then
            ips_to_check+=("$ip"$'\t')
        fi
    else
        # Auto-discover IPs (public routable self v4+v6 via the inventory authority —
        # project_rbl is already public-only, so no re-admission needed here).
        if [[ "${NFTBAN_RBL_AUTO_DISCOVER_IPS:-YES}" == "YES" ]]; then
            while IFS= read -r discovered_ip; do
                [[ -z "$discovered_ip" ]] && continue
                ips_to_check+=("$discovered_ip"$'\t')
            done < <(nftban_rbl_get_public_ips)
        fi

        # F-RBL-1: operator critical IPs (IPv6-safe "<ip>\t<tag>") — classify EACH at
        # consumption (the unattended timer path); never trust config an older release
        # accepted. Non-public entries are excluded (shown + stale cache purged).
        while IFS=$'\t' read -r critical_ip tag; do
            [[ -z "$critical_ip" ]] && continue
            if nftban_rbl_admit_candidate "$critical_ip" "$quiet"; then
                ips_to_check+=("$critical_ip"$'\t'"$tag")
            fi
        done < <(nftban_rbl_get_critical_ips)
    fi

    if [[ ${#ips_to_check[@]} -eq 0 ]]; then
        # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): when self-discovery found
        # NO address at all (not even loopback), the host-address scan itself failed (no
        # `ip`, or netlink denied by the unit sandbox). That is a failed check, not a
        # degraded one: rc 3, which the timer unit does not accept as success. A host that
        # has addresses but none public keeps rc 2 (nothing RBL-eligible).
        if [[ -z "$ip" && "${NFTBAN_RBL_AUTO_DISCOVER_IPS:-YES}" == "YES" ]] \
           && [[ -z "$(nftban_hostaddr_inventory 2>/dev/null)" ]]; then
            echo "ERROR: RBL check failed: the host-address scan returned no address at all (no 'ip' tool, or netlink denied?)" >&2
            return 3
        fi
        # Either no sources, or every candidate was non-public (rejected above).
        [[ $quiet -eq 0 ]] && echo "No RBL-eligible (public) IPs to check." >&2
        return 2
    fi

    # v1.240 (BUG-RBL-MANUAL-TEST-IPS-SHARE-HOST-STATE): a manual `--ip` check is an operator
    # query about ANY address. Its result is shown and cached per IP, but it never writes the
    # host's monitoring state (state.dat/state.json: the "Blacklisted" count of `rbl status`)
    # nor last_check (the scheduled check's age). Before, `rbl check --ip 8.8.8.8` was stored
    # as a host IP and made a stale timer look fresh.
    local host_state=1
    [[ -n "$ip" ]] && host_state=0
    # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): set when a result could not be
    # saved (cache, state, last_check). Such a run ends rc 3: the next run's new-listing
    # detection and `rbl status` depend on what this run saves.
    local save_failed=0

    # Check each IP
    local any_listed=0
    local any_degraded=0
    for ip_entry in "${ips_to_check[@]}"; do
        # TAB split — preserves full IPv6 addresses (no first-colon truncation).
        local check_ip="${ip_entry%%$'\t'*}"
        local ip_tag="${ip_entry#*$'\t'}"
        [[ "$ip_tag" == "$ip_entry" ]] && ip_tag=""

        [[ $quiet -eq 0 ]] && echo ""
        [[ $quiet -eq 0 ]] && [[ -n "$ip_tag" ]] && echo "Checking: $check_ip (tag: $ip_tag)"
        [[ $quiet -eq 0 ]] && [[ -z "$ip_tag" ]] && echo "Checking: $check_ip"

        # Check cache if not fresh
        local cache_file
        if [[ $fresh -eq 0 ]] && cache_file=$(nftban_rbl_cache_get "$check_ip"); then
            [[ $quiet -eq 0 ]] && echo "(Using cached results)"
            cat "$cache_file"
        else
            # Perform fresh check (parallel DNS by default)
            local results
            if [[ $sequential -eq 1 ]]; then
                results=$(nftban_rbl_check_ip "$check_ip" "$format")
            else
                results=$(nftban_rbl_check_ip_parallel "$check_ip" "$format")
            fi

            # Cache results
            if ! printf '%s\n' "$results" | nftban_rbl_cache_set "$check_ip"; then
                save_failed=1
            fi

            # Output results
            echo "$results"

            # v1.206 (TODO-1): 3-way state — listed / degraded / clean. A degraded
            # result (resolver-blocked, timeout, error, skipped, unsupported) means
            # the IP's reputation is UNKNOWN and MUST NOT be persisted as "clean".
            local _rbl_state="clean"
            if echo "$results" | grep -E >/dev/null 'LISTED:|"listed": *[1-9]'; then
                _rbl_state="listed"
            elif echo "$results" | grep -E >/dev/null 'RESOLVER_BLOCKED|Degraded total:|"degraded": *[1-9]|"resolver_blocked": *[1-9]|⏱️|SKIPPED \(IPv4-only|UNSUPPORTED \(no IPv6'; then
                _rbl_state="degraded"
            fi

            if [[ "$_rbl_state" == "listed" ]]; then
                any_listed=1
                if [[ $alert -eq 1 ]]; then
                    # Extract first RBL and reason for alert
                    local first_rbl
                    local first_reason
                    first_rbl=$(echo "$results" | grep "LISTED:" | head -n1 | awk '{print $3}' || true)
                    first_reason=$(echo "$results" | grep "Reason:" | head -n1 | sed 's/.*Reason: //' || true)
                    if [[ "${NFTBAN_RBL_ALERT_ON_NEW_LISTING:-YES}" == "YES" ]]; then
                        if nftban_rbl_check_new_listing "$check_ip" "listed"; then
                            nftban_rbl_send_alert "$check_ip" "$first_rbl" "$first_reason" "$ip_tag" || true
                        fi
                    fi
                fi
            elif [[ "$_rbl_state" == "degraded" ]]; then
                # Persist degraded — NEVER clean. Posture/health must not show
                # "fully protected" when the lookup could not be completed.
                any_degraded=1
                [[ $quiet -eq 0 ]] && echo "⚠️  RBL result DEGRADED for $check_ip — reputation NOT fully verified (not marked clean)"
            fi
            if [[ $host_state -eq 1 ]] && ! nftban_rbl_update_state "$check_ip" "$_rbl_state"; then
                save_failed=1
            fi
        fi
    done

    if [[ $host_state -eq 1 ]]; then
        # Update last check timestamp (host scheduled-check age; never for a manual --ip query)
        if ! { mkdir -p "${NFTBAN_RBL_CACHE_DIR}" && date -Iseconds > "${NFTBAN_RBL_CACHE_DIR}/last_check"; } 2>/dev/null; then
            save_failed=1
        fi
    fi

    # Prune expired cache entries (v1.46.0 — prevent unbounded cache growth)
    nftban_rbl_cache_purge --expired 2>/dev/null || true

    # v1.218.5 (§4.2): bound state.dat by AGE — drop lines not refreshed within the state-retention
    # TTL. Age-based (not set-membership), so it never removes a currently-monitored IP (its timestamp
    # is refreshed above via nftban_rbl_update_state) and a transiently-absent IP survives until it has
    # been gone for the full TTL. Safe on any path — a single-IP check leaves other IPs' fresh lines
    # untouched — so no monitored-set and no full-scan guard are needed.
    nftban_rbl_prune_state 2>/dev/null || true

    # Return-code contract (v1.220.0): 1 = listed; 2 = degraded/not-fully-verified
    # (no listing but coverage incomplete); 0 = fully-verified clean. A degraded run
    # is NEVER rc0 — automation must be able to tell "clean" from "could not verify".
    # v1.240: 3 = the check failed (results not saved; see also the host-address scan
    # failure above). The timer unit accepts only 0/1/2 (SuccessExitStatus=1 2).
    if [[ $save_failed -eq 1 ]]; then
        echo "ERROR: RBL check failed: results could not be saved under ${NFTBAN_RBL_CACHE_DIR} (read-only or not writable?)" >&2
        return 3
    fi
    [[ $any_listed -eq 1 ]] && return 1
    [[ $any_degraded -eq 1 ]] && return 2
    return 0
}

nftban_cmd_rbl_server() {
    # Check full server: all IPs (IPv4 + IPv6) + hostname (parallel DNS by default)
    # Subcommands: check
    # Options: --fresh, --json, --verbose, --quiet, --alert, --sequential

    local subcmd="${1:-check}"
    shift || true

    if [[ "$subcmd" != "check" ]]; then
        echo "ERROR: Unknown server subcommand: $subcmd" >&2
        echo "Usage: nftban rbl server check [options]" >&2
        return 1
    fi

    local fresh=0
    local format="text"
    local verbose=0
    local quiet=0
    local alert=0
    local sequential=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --fresh)
                fresh=1
                shift
                ;;
            --json)
                format="json"
                shift
                ;;
            --verbose)
                verbose=1
                export NFTBAN_RBL_VERBOSE="YES"
                shift
                ;;
            --quiet)
                quiet=1
                shift
                ;;
            --alert)
                alert=1
                shift
                ;;
            --sequential)
                sequential=1
                shift
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    [[ $quiet -eq 0 ]] && echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    [[ $quiet -eq 0 ]] && echo "NFTBan RBL Server Check"
    [[ $quiet -eq 0 ]] && echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    [[ $quiet -eq 0 ]] && echo ""

    # Get server hostname
    local hostname
    hostname=$(timeout 2 hostname -f 2>/dev/null || hostname 2>/dev/null || uname -n)
    [[ $quiet -eq 0 ]] && echo "Server: $hostname"
    [[ $quiet -eq 0 ]] && echo ""

    # Collect self IPs via the shared host-address inventory authority (DISCOVER
    # ONCE / CLASSIFY ONCE). Entries are TAB-delimited "<address>\t<source>" — a TAB
    # cannot appear inside an IP, so full IPv6 addresses survive intact (the legacy
    # "$ip:ipv6" + first-colon split truncated 2a01:… to "2a01"). Display lists every
    # local address with its scope; ONLY public routable addresses are checked.
    local all_ips=()
    local _addr _fam _scope _iface _state _src

    if [[ $quiet -eq 0 ]]; then
        echo "━━━ IPv4 Addresses ━━━"
        local _shown4=0
        while IFS=$'\t' read -r _addr _fam _scope _iface _state _src; do
            [[ "$_fam" == "ipv4" ]] || continue
            echo "  • $_addr ($_scope, $_iface, $_state)"; _shown4=1
        done < <(nftban_hostaddr_inventory)
        [[ $_shown4 -eq 0 ]] && echo "  (none found)"
        echo ""
        if [[ "${NFTBAN_RBL_CHECK_IPV6:-YES}" == "YES" ]]; then
            echo "━━━ IPv6 Addresses ━━━"
            local _shown6=0
            while IFS=$'\t' read -r _addr _fam _scope _iface _state _src; do
                [[ "$_fam" == "ipv6" ]] || continue
                echo "  • $_addr ($_scope, $_iface, $_state)"; _shown6=1
            done < <(nftban_hostaddr_inventory)
            [[ $_shown6 -eq 0 ]] && echo "  (none found)"
            echo ""
        fi
    fi

    # Checkable set: public routable self IPs only (project_rbl; honors IPv6 gate,
    # excludes private/ULA/CGNAT/link-local/loopback + tentative/deprecated + down).
    while IFS= read -r _addr; do
        [[ -z "$_addr" ]] && continue
        all_ips+=("$_addr"$'\t'"self")
    done < <(nftban_rbl_get_public_ips)

    # Hostname-resolution leg. v1.220.1: hostname-derived addresses are a SELF-identity
    # source and MUST pass the SAME shared classifier as self-interface IPs before
    # entering the RBL candidate set (DISCOVER → CLASSIFY ONCE → PROJECT PER CONSUMER).
    # Admit only public routable addresses; keep every resolved address VISIBLE with an
    # explicit exclusion reason otherwise (e.g. a local resolver answering the hostname
    # with 127.0.1.1 must be shown but NOT RBL-checked). Dedup vs self happens below.
    [[ $quiet -eq 0 ]] && echo "━━━ Hostname Resolution ━━━"
    local _hn_ip _hn_scope _hn_ips
    # v1.242: no answer (or no 'host' command) is not an error of this command, and it is not "not listed".
    _hn_ips=$(host "$hostname" 2>/dev/null | awk '/has (IPv6 )?address/ {print $NF}') || true
    if [[ -z "$_hn_ips" && $quiet -eq 0 ]]; then
        echo "  UNKNOWN: no address found for $hostname (no DNS answer, or the command 'host' is not installed)"
    fi
    while IFS= read -r _hn_ip; do
        [[ -z "$_hn_ip" ]] && continue
        if nftban_hostaddr_is_public "$_hn_ip"; then
            all_ips+=("$_hn_ip"$'\t'"hostname")
            [[ $quiet -eq 0 ]] && echo "  ✓ $hostname → $_hn_ip"
        else
            _hn_scope="$(nftban_hostaddr_scope "$_hn_ip")"
            [[ $quiet -eq 0 ]] && echo "  $hostname → $_hn_ip"
            [[ $quiet -eq 0 ]] && echo "  ⚠ excluded from RBL checks: ${_hn_scope}/non-public"
            # Drop any stale cache entry for a candidate that is no longer admitted.
            nftban_rbl_cache_purge "$_hn_ip" >/dev/null 2>&1 || true
        fi
    done <<< "$_hn_ips"
    [[ $quiet -eq 0 ]] && echo ""

    # Dedup by address — same IP from multiple sources yields ONE RBL check.
    local -a _uniq_ips=()
    local -A _seen_ips=()
    local _e _a
    for _e in "${all_ips[@]:-}"; do
        [[ -z "$_e" ]] && continue
        _a="${_e%%$'\t'*}"
        [[ -n "${_seen_ips[$_a]:-}" ]] && continue
        _seen_ips[$_a]=1
        _uniq_ips+=("$_e")
    done
    all_ips=("${_uniq_ips[@]:-}")

    if [[ ${#all_ips[@]} -eq 0 || -z "${all_ips[0]:-}" ]]; then
        # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): no address at all (not even
        # loopback) = the host-address scan failed → rc 3 (failed), not rc 2 (degraded).
        if [[ -z "$(nftban_hostaddr_inventory 2>/dev/null)" ]]; then
            echo "ERROR: RBL server check failed: the host-address scan returned no address at all (no 'ip' tool, or netlink denied?)" >&2
            return 3
        fi
        # Inventory produced nothing checkable — reputation is UNKNOWN, never clean.
        [[ $quiet -eq 0 ]] && echo "⚠️  No self IPs available to check — RBL coverage UNKNOWN (not verified, not clean)" >&2
        return 2
    fi

    [[ $quiet -eq 0 ]] && echo "━━━ RBL Checks ━━━"
    [[ $quiet -eq 0 ]] && echo "Total IPs to check: ${#all_ips[@]}"
    [[ $quiet -eq 0 ]] && echo ""

    # Check each IP. v1.220.0 3-way truth (mirrors the scheduled path): every
    # checked address is LISTED / DEGRADED / CLEAN. A timeout/error/degraded result
    # NEVER increments clean and NEVER persists clean — covering BOTH the cache and
    # fresh paths (the legacy code counted only the fresh branch, so cached degraded
    # results scored 0/0 and the summary printed the false "All IPs are clean").
    local any_listed=0
    local total_listed=0
    local total_clean=0
    local total_degraded=0
    local total_checked=0
    # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): results not saved → rc 3.
    local save_failed=0

    for ip_entry in "${all_ips[@]}"; do
        # TAB split — preserves full IPv6 addresses.
        local check_ip="${ip_entry%%$'\t'*}"
        local ip_source="${ip_entry#*$'\t'}"
        [[ "$ip_source" == "$ip_entry" ]] && ip_source="self"

        [[ $quiet -eq 0 ]] && echo "─────────────────────────────────────────────────────────────"
        [[ $quiet -eq 0 ]] && echo "Checking: $check_ip (source: $ip_source)"
        [[ $quiet -eq 0 ]] && echo ""

        # Obtain results from cache (if fresh not forced) or a live check.
        local results="" cache_file
        if [[ $fresh -eq 0 ]] && cache_file=$(nftban_rbl_cache_get "$check_ip"); then
            [[ $quiet -eq 0 ]] && echo "(Using cached results)"
            results="$(cat "$cache_file")"
        else
            if [[ $sequential -eq 1 ]]; then
                results=$(nftban_rbl_check_ip "$check_ip" "$format")
            else
                results=$(nftban_rbl_check_ip_parallel "$check_ip" "$format")
            fi
            printf '%s\n' "$results" | nftban_rbl_cache_set "$check_ip" || save_failed=1
        fi
        [[ $quiet -eq 0 ]] && printf '%s\n' "$results"

        total_checked=$((total_checked + 1))

        # Aggregate 3-way classification of this IP's result.
        local _srv_state="clean"
        if echo "$results" | grep -E >/dev/null 'LISTED:|"listed": *[1-9]'; then
            _srv_state="listed"
        elif echo "$results" | grep -E >/dev/null 'RESOLVER_BLOCKED|Degraded total:|"degraded": *[1-9]|"resolver_blocked": *[1-9]|⏱️|SKIPPED \(IPv4-only|UNSUPPORTED \(no IPv6'; then
            _srv_state="degraded"
        fi

        if [[ "$_srv_state" == "listed" ]]; then
            any_listed=1
            total_listed=$((total_listed + 1))
            if [[ $alert -eq 1 ]] && [[ "${NFTBAN_RBL_ALERT_ON_NEW_LISTING:-YES}" == "YES" ]]; then
                if nftban_rbl_check_new_listing "$check_ip" "listed"; then
                    local first_rbl first_reason
                    first_rbl=$(echo "$results" | grep "LISTED:" | head -n1 | awk '{print $3}' || true)
                    first_reason=$(echo "$results" | grep "Reason:" | head -n1 | sed 's/.*Reason: //' || true)
                    nftban_rbl_send_alert "$check_ip" "$first_rbl" "$first_reason" "$ip_source" || true
                fi
            fi
            nftban_rbl_update_state "$check_ip" "listed" || save_failed=1
        elif [[ "$_srv_state" == "degraded" ]]; then
            total_degraded=$((total_degraded + 1))
            [[ $quiet -eq 0 ]] && echo "⚠️  DEGRADED for $check_ip — reputation NOT fully verified (not marked clean)"
            nftban_rbl_update_state "$check_ip" "degraded" || save_failed=1
        else
            total_clean=$((total_clean + 1))
            nftban_rbl_update_state "$check_ip" "clean" || save_failed=1
        fi

        [[ $quiet -eq 0 ]] && echo "" || true
    done

    # Final summary
    [[ $quiet -eq 0 ]] && echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    [[ $quiet -eq 0 ]] && echo "Server RBL Check Summary"
    [[ $quiet -eq 0 ]] && echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    [[ $quiet -eq 0 ]] && echo "Server: $hostname"
    [[ $quiet -eq 0 ]] && echo "IPs Checked: $total_checked"
    [[ $quiet -eq 0 ]] && echo "Listed: $total_listed"
    [[ $quiet -eq 0 ]] && echo "Clean (fully verified): $total_clean"
    [[ $quiet -eq 0 ]] && echo "Degraded (not fully verified): $total_degraded"
    [[ $quiet -eq 0 ]] && echo ""

    # v1.220.0 verdict truth: "All IPs are clean" is allowed ONLY when there are no
    # listings, ZERO degraded/timeout/error, and every intended address was checked.
    # A degraded result never reads as clean; no-listings-but-degraded is distinct.
    if [[ $total_listed -gt 0 ]]; then
        [[ $quiet -eq 0 ]] && echo "⚠️  WARNING: Server has $total_listed IP(s) on RBL blacklists!"
    elif [[ $total_degraded -gt 0 || $total_checked -eq 0 ]]; then
        [[ $quiet -eq 0 ]] && echo "⚠️  No listings found, but RBL coverage is degraded — NOT fully verified"
    else
        [[ $quiet -eq 0 ]] && echo "✅ All IPs are clean (fully verified, not blacklisted)"
    fi

    # Update last check timestamp
    if ! { mkdir -p "${NFTBAN_RBL_CACHE_DIR}" && date -Iseconds > "${NFTBAN_RBL_CACHE_DIR}/last_check"; } 2>/dev/null; then
        save_failed=1
    fi

    # Return-code contract (v1.220.0): 1 = listed; 2 = degraded/not-fully-verified;
    # 0 = fully-verified clean. v1.240: 3 = results could not be saved (check failed).
    if [[ $save_failed -eq 1 ]]; then
        echo "ERROR: RBL server check failed: results could not be saved under ${NFTBAN_RBL_CACHE_DIR} (read-only or not writable?)" >&2
        return 3
    elif [[ $any_listed -eq 1 ]]; then
        return 1
    elif [[ $total_degraded -gt 0 || $total_checked -eq 0 ]]; then
        return 2
    fi
    return 0
}

nftban_cmd_rbl_status() {
    # Show RBL monitoring status
    # Options: --json, --brief

    local format="text"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json)
                format="json"
                shift
                ;;
            --brief)
                format="brief"
                shift
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    nftban_rbl_status "$format"

    # Show .local override file info (text format only)
    if [[ "$format" == "text" ]]; then
        local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf"
        echo ""
        echo "  Config File:    $config_file"
        local local_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf.local"
        echo -n "  Override File:  $local_file  "
        if [[ -f "$local_file" ]]; then
            echo "[Active]"
        else
            echo "[Not created]"
        fi
        echo ""
        echo "  Note: Put custom settings in main.conf.local (survives upgrades)"
    fi
}

nftban_cmd_rbl_list() {
    # The FINAL list `nftban rbl check` queries, the mode, and every skipped zone with its reason.
    # Options: --verbose
    # v1.240 (lane rbl3, owner): the queried list comes from the same function the check uses
    # (nftban_rbl_effective_providers). It printed nftban_rbl_load_providers (rbls.conf), which
    # in the default REGISTRY mode is not the queried set (e.g. 20 lines while 4 are queried).

    local verbose=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --verbose)
                verbose=1
                shift
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    local errf mode mode_note="" eff invalid
    errf=$(nftban_mktemp nftban-rbl-err 2>/dev/null) || { echo "ERROR: cannot create a temporary file" >&2; return 1; }
    # Mode: the same source selection the check uses (REGISTRY, or LEGACY with its reason).
    mode=$(nftban_rbl_projection_source 2>"$errf") || true
    if [[ "$mode" == "LEGACY" ]]; then
        if [[ "${RBL_PROJECTION_AUTHORITY:-REGISTRY}" == "LEGACY" ]]; then
            mode_note=" (RBL_PROJECTION_AUTHORITY=LEGACY)"
        else
            mode_note=$(sed -n 's/^DEGRADED_LEGACY_FALLBACK://p' "$errf")
            mode_note=" (fallback: registry not usable: ${mode_note%%$'\n'*})"
        fi
    fi
    # THE queried list: the function `nftban rbl check` reads (sequential and parallel).
    eff=$(nftban_rbl_effective_providers 2>"$errf") || true
    # Invalid entries (rbls.conf, custom.conf): reported by the readers, never queried.
    invalid=$( { nftban_rbl_rbls_conf_entries >/dev/null; nftban_rbl_custom_overrides >/dev/null; } 2>&1 \
        | sed -n 's/^nftban: rbl: ignoring invalid //p' | sort -u)
    rm -f "$errf"

    # Skip reasons. Candidates: rbls.conf zones, custom.conf zones and (REGISTRY) registry zones.
    local ov rbls_z proj="" recs="" skipped
    ov=$(nftban_rbl_custom_overrides 2>/dev/null)
    rbls_z=$(nftban_rbl_rbls_conf_entries 2>/dev/null | cut -d: -f1)
    if [[ "$mode" == "REGISTRY" ]]; then
        proj=$(nftban_rbl_registry_projection_table 2>/dev/null)
        recs=$(nftban_rbl_registry_parse "$NFTBAN_RBL_REGISTRY_FILE" 2>/dev/null)
    fi
    skipped=$(_L_MODE="$mode" _L_Q="$(printf '%s\n' "$eff" | cut -d: -f1)" _L_OV="$ov" _L_R="$rbls_z" \
        _L_P="$proj" _L_RECS="$recs" awk '
        function add(z) { if (z != "" && !(z in C)) { C[z] = 1; order[++nc] = z } }
        BEGIN {
            mode = ENVIRON["_L_MODE"]
            n = split(ENVIRON["_L_Q"], a, "\n");   for (i = 1; i <= n; i++) if (a[i] != "") Q[a[i]] = 1
            n = split(ENVIRON["_L_OV"], a, "\n")
            for (i = 1; i <= n; i++) { split(a[i], f, "\t"); if (f[1] == "disable") D[f[2]] = 1; if (f[1] != "") add(f[2]) }
            n = split(ENVIRON["_L_R"], a, "\n");   for (i = 1; i <= n; i++) add(a[i])
            if (mode == "REGISTRY") {
                n = split(ENVIRON["_L_RECS"], a, "\n")
                for (i = 1; i <= n; i++) { split(a[i], f, "\t"); if (f[1] != "") Z[f[1]] = f[2] }
                n = split(ENVIRON["_L_P"], a, "\n")
                for (i = 1; i <= n; i++) {
                    split(a[i], f, "\t"); if (f[1] == "") continue
                    cls = f[1]; ez = f[3]; cz = Z[f[2]]
                    K[ez] = cls; add(ez)
                    if (cz != "" && cz != ez) { RP[cz] = ez; RV[ez] = cz; K[cz] = cls; add(cz) }
                }
            }
            for (i = 1; i <= nc; i++) {
                z = order[i]; if (z in Q) continue
                if (z in D)                                      r = "disabled in custom.conf"
                else if (mode == "REGISTRY" && (z in RP) && (RP[z] in Q)) r = "queried as " RP[z] " (registry replacement zone)"
                else if (mode == "REGISTRY" && (z in RP) && (RP[z] in D)) r = "disabled in custom.conf (as " RP[z] ")"
                else if (mode == "REGISTRY" && (z in K)) {
                    if (K[z] == "voting" && (z in RV) && (RV[z] in D)) r = "disabled in custom.conf (as " RV[z] ")"
                    else if (K[z] == "conditional")   r = "conditional in registry (off by default)"
                    else if (K[z] == "informational") r = "informational in registry (not queried)"
                    else                              r = K[z] " in registry"
                }
                else if (mode == "REGISTRY")                     r = "no registry record (REGISTRY mode queries registry voting zones only)"
                else                                             r = "not queried"
                printf "%s\t%s\n", z, r
            }
        }' | sort)

    local count=0 nskip=0 ninv=0 rbl_domain rbl_url line
    echo "RBL Providers — the final list \`nftban rbl check\` queries"
    echo "─────────────────────────────────────────────────────────"
    echo "Mode: ${mode:-UNKNOWN}${mode_note}"
    echo "Queried:"
    while IFS=: read -r rbl_domain rbl_url; do
        [[ -z "$rbl_domain" ]] && continue
        count=$((count + 1))
        echo "  $count. $rbl_domain"
        [[ $verbose -eq 1 ]] && echo "     URL: $rbl_url"
    done <<< "$eff"
    [[ $count -eq 0 ]] && echo "  (none — the check verifies nothing; see the skipped zones)"
    local _cap="${NFTBAN_RBL_MAX_QUERIES_PER_RUN:-0}"
    if [[ "$_cap" =~ ^[0-9]+$ && "$_cap" -gt 0 && "$_cap" -lt "$count" ]]; then
        echo "  (NFTBAN_RBL_MAX_QUERIES_PER_RUN=$_cap: a parallel check queries only the first $_cap)"
    fi
    echo "Skipped:"
    while IFS=$'\t' read -r rbl_domain line; do
        [[ -z "$rbl_domain" ]] && continue
        nskip=$((nskip + 1))
        printf '  %-28s %s\n' "$rbl_domain" "$line"
    done <<< "$skipped"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        ninv=$((ninv + 1))
        echo "  invalid entry: $line"
    done <<< "$invalid"
    [[ $((nskip + ninv)) -eq 0 ]] && echo "  (none)"
    echo "─────────────────────────────────────────────────────────"
    echo "Total: $count RBL providers queried, $((nskip + ninv)) skipped"
}

nftban_cmd_rbl_enable() {
    # Enable scheduled RBL checks (systemd timer)

    # Check if running as root
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (enable timer)" >&2
        return 1
    fi

    # Check prerequisites (DNS lookup tool required for RBL)
    if declare -F nftban_prereq_check_rbl >/dev/null 2>&1; then
        nftban_prereq_check_rbl
        if ! nftban_prereq_satisfied; then
            nftban_prereq_report
            return 1
        fi
    fi

    # Check if timer exists. v1.239.1 O4 (v1.239.0 RC R1/R2): `systemctl list-unit-files |
    # grep -q` under the CLI's pipefail failed intermittently (grep -q exits at the match,
    # systemctl gets SIGPIPE, rc 141) and reported an existing timer as "not found".
    # Ask for this unit only, into a variable: no pipe.
    local _rbl_units=""
    _rbl_units=$(systemctl list-unit-files --no-legend "nftban-rbl-check.timer" 2>/dev/null) || _rbl_units=""
    if [[ "$_rbl_units" != *"nftban-rbl-check.timer"* ]]; then
        echo "ERROR: nftban-rbl-check.timer not found" >&2
        echo "Please install nftban RBL systemd units first" >&2
        return 1
    fi

    # Persist to config
    local local_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf.local"
    mkdir -p "$(dirname "$local_conf")" || return 1
    if grep -q "^NFTBAN_RBL_ENABLED=" "$local_conf" 2>/dev/null; then
        sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="YES"/' "$local_conf"
    else
        echo 'NFTBAN_RBL_ENABLED="YES"' >> "$local_conf"
    fi

    # Enable and start timer
    systemctl daemon-reload
    systemctl enable nftban-rbl-check.timer
    systemctl start nftban-rbl-check.timer

    # v1.239: the central nftban.conf.local wins over main.conf.local (shared module rule). If it
    # holds a value that keeps RBL off, say so instead of claiming success.
    local _rbl_rb="" _rbl_central="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"
    if declare -F nftban_module_enable_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rb=$(nftban_module_enable_resolve rbl 2>/dev/null) || _rbl_rb=""
    fi
    if [[ "$(cut -f2 <<<"$_rbl_rb")" == "$_rbl_central" ]] && ! nftban_module_effective_enabled rbl >/dev/null 2>&1; then
        echo "⚠ RBL timer enabled, but NFTBAN_RBL_ENABLED=\"$(cut -f1 <<<"$_rbl_rb")\" in $_rbl_central overrides main.conf.local: configuration stays DISABLED (change it there)"
    else
        echo "✅ RBL monitoring enabled"
    fi
    echo ""
    echo "Next run:"
    systemctl status nftban-rbl-check.timer | grep "Trigger:" || echo "  (Check with: systemctl status nftban-rbl-check.timer)"
}

nftban_cmd_rbl_disable() {
    # Disable scheduled RBL checks (systemd timer)

    # Check if running as root
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (disable timer)" >&2
        return 1
    fi

    # Persist to config
    local local_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf.local"
    mkdir -p "$(dirname "$local_conf")" || return 1
    if grep -q "^NFTBAN_RBL_ENABLED=" "$local_conf" 2>/dev/null; then
        sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="NO"/' "$local_conf"
    else
        echo 'NFTBAN_RBL_ENABLED="NO"' >> "$local_conf"
    fi

    # Stop and disable timer
    systemctl stop nftban-rbl-check.timer 2>/dev/null || true
    systemctl disable nftban-rbl-check.timer 2>/dev/null || true

    # v1.239: the central nftban.conf.local wins over main.conf.local (shared module rule). If it
    # holds a value that keeps RBL on, say so instead of claiming success.
    local _rbl_rb="" _rbl_central="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"
    if declare -F nftban_module_enable_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rb=$(nftban_module_enable_resolve rbl 2>/dev/null) || _rbl_rb=""
    fi
    if [[ "$(cut -f2 <<<"$_rbl_rb")" == "$_rbl_central" ]] && nftban_module_effective_enabled rbl >/dev/null 2>&1; then
        echo "⚠ RBL timer disabled, but NFTBAN_RBL_ENABLED=\"$(cut -f1 <<<"$_rbl_rb")\" in $_rbl_central overrides main.conf.local: configuration stays ENABLED (change it there)"
    else
        echo "✅ RBL monitoring disabled"
    fi
}

nftban_cmd_rbl_cache() {
    # Manage RBL cache
    # Subcommands: purge, show

    local subcmd="${1:-show}"
    shift || true

    case "$subcmd" in
        purge)
            local ip=""

            # Parse options
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --ip)
                        ip="$2"
                        shift 2
                        ;;
                    *)
                        echo "ERROR: Unknown option: $1" >&2
                        return 1
                        ;;
                esac
            done

            nftban_rbl_cache_purge "$ip"
            ;;
        show)
            echo "RBL Cache Statistics"
            echo "─────────────────────────────────────────────────────────"
            echo "Cache directory: ${NFTBAN_RBL_CACHE_DIR}"
            echo "Cache TTL: ${NFTBAN_RBL_CACHE_TTL} hours"
            echo ""

            local cache_count
            cache_count=$(find "${NFTBAN_RBL_CACHE_DIR}" -name "*.cache" 2>/dev/null | wc -l)
            echo "Cached IPs: $cache_count"

            if [[ $cache_count -gt 0 ]]; then
                echo ""
                echo "Cache files:"
                find "${NFTBAN_RBL_CACHE_DIR}" -name "*.cache" -exec basename {} \; | \
                    sed 's/.cache$//' | \
                    head -n 20
                [[ $cache_count -gt 20 ]] && echo "... and $((cache_count - 20)) more" || true
            fi
            ;;
        *)
            echo "ERROR: Unknown cache subcommand: $subcmd" >&2
            echo "Available: purge, show" >&2
            return 1
            ;;
    esac
}

nftban_cmd_rbl_alert() {
    # Test RBL alert system
    # Options: --ip, --rbl, --reason

    local ip=""
    local rbl="test.rbl.nftban.com"
    local reason="Test alert message"
    local tag="test"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            test)
                # Allow "alert test" syntax
                shift
                ;;
            --ip)
                ip="$2"
                shift 2
                ;;
            --rbl)
                rbl="$2"
                shift 2
                ;;
            --reason)
                reason="$2"
                shift 2
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    if [[ -z "$ip" ]]; then
        echo "ERROR: --ip required for test alert" >&2
        return 1
    fi

    echo "Sending test RBL alert..."
    echo "  IP: $ip"
    echo "  RBL: $rbl"
    echo "  Reason: $reason"
    # The same recipient rule as the real alert (nftban_rbl_send_alert).
    local email="${NFTBAN_RBL_ALERT_EMAIL:-${NFTBAN_MAIL_RECIPIENT:-}}" rc=0
    echo "  Email: ${email:-not configured}"
    echo ""

    nftban_rbl_send_alert "$ip" "$rbl" "$reason" "$tag" || rc=$?
    case "$rc" in
        0) echo "✅ Test alert handed to the mail system for: $email (check the mailbox)" ;;
        3) echo "Not sent: the same alert ($ip, $rbl) went out in the last 12 hours. Use another --rbl name to test again." >&2; return 1 ;;
        4) echo "ERROR: no mail recipient configured" >&2
           echo "Set one with: nftban mail setup   (or NFTBAN_RBL_ALERT_EMAIL in /etc/nftban/conf.d/rbl/main.conf.local)" >&2
           return 1 ;;
        *) echo "ERROR: the test alert was not sent. Check the mail setup: nftban mail test" >&2; return 1 ;;
    esac
}

nftban_cmd_rbl_critical() {
    # Manage critical IPs for RBL monitoring
    # Subcommands: list, add, remove
    # Uses .conf.local override architecture (never modifies package defaults)

    local subcmd="${1:-list}"
    shift || true

    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl"
    local main_conf="${config_dir}/main.conf"
    local local_conf="${config_dir}/main.conf.local"

    # Helper: Get current critical IPs (checks .local first, then main)
    _get_critical_ips() {
        local value=""
        # Check .conf.local first (user overrides)
        if [[ -f "$local_conf" ]]; then
            value=$(grep -E "^NFTBAN_RBL_CRITICAL_IPS=" "$local_conf" 2>/dev/null | tail -1 | cut -d'"' -f2)
        fi
        # Fallback to main.conf if not in .local
        if [[ -z "$value" ]] && [[ -f "$main_conf" ]]; then
            value=$(grep -E "^NFTBAN_RBL_CRITICAL_IPS=" "$main_conf" 2>/dev/null | tail -1 | cut -d'"' -f2)
        fi
        echo "$value"
    }

    # Helper: Set critical IPs (always writes to .conf.local)
    _set_critical_ips() {
        local new_value="$1"

        # Create .conf.local if it doesn't exist
        if [[ ! -f "$local_conf" ]]; then
            cat > "$local_conf" << 'EOF'
# =============================================================================
# NFTBan RBL Local Overrides
# =============================================================================
# User customizations - survives package updates
# This file takes precedence over main.conf
# =============================================================================

EOF
        fi

        # Update or add the setting
        # shellcheck source=/usr/lib/nftban/lib/nftban_config_kv.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh" || return 1
        nftban_config_kv_set "$local_conf" NFTBAN_RBL_CRITICAL_IPS "$new_value" every
    }

    case "$subcmd" in
        list)
            echo "Critical IPs for RBL Monitoring"
            echo "─────────────────────────────────────────────────────────"

            # Get current value using config architecture
            local current_ips
            current_ips=$(_get_critical_ips)

            if [[ -z "$current_ips" ]]; then
                echo "(No critical IPs configured)"
                echo ""
                echo "Add critical IPs with:"
                echo "  nftban rbl critical add <IP> <tag>"
                echo ""
                echo "Tags: mail, web, panel, smtp, dns"
                return 0
            fi

            echo ""
            local count=0
            IFS=',' read -ra ips <<< "$current_ips"
            for entry in "${ips[@]}"; do
                local ip="${entry%%:*}"
                local tag="${entry#*:}"
                [[ "$tag" == "$ip" ]] && tag="default"
                # v1.19.20 FIX
                ((count++)) || true

                local severity
                severity=$(nftban_rbl_get_severity "$tag" 2>/dev/null || echo "medium")

                printf "  %d. %-20s  tag: %-10s  severity: %s\n" "$count" "$ip" "$tag" "$severity"
            done

            echo ""
            echo "─────────────────────────────────────────────────────────"
            echo "Total: $count critical IP(s)"

            # Show config source
            if [[ -f "$local_conf" ]] && grep -q "^NFTBAN_RBL_CRITICAL_IPS=" "$local_conf" 2>/dev/null; then
                echo "Config: ${local_conf}"
            fi
            ;;

        add)
            local ip="${1:-}"
            local tag="${2:-default}"

            if [[ -z "$ip" ]]; then
                echo "ERROR: IP address required" >&2
                echo "Usage: nftban rbl critical add <IP> [tag]" >&2
                echo "" >&2
                echo "Tags: mail, web, panel, smtp, dns" >&2
                return 1
            fi

            # Validate IP format
            if ! [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && \
               ! [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
                echo "ERROR: Invalid IP address format: $ip" >&2
                return 1
            fi

            # The list is stored as IP:TAG,IP:TAG between quotation marks.
            if [[ "$tag" == *[[:cntrl:]\"\'\\\$\`,:]* ]]; then
                echo "ERROR: Invalid tag: use letters, digits, hyphens and underscores. Nothing was changed." >&2
                return 1
            fi

            # F-RBL-1 (validate at config boundary): RBL/DNSBL reputation applies only
            # to public routable addresses — refuse a non-public critical IP at add time.
            if declare -F nftban_hostaddr_is_public >/dev/null 2>&1 && ! nftban_hostaddr_is_public "$ip"; then
                local _cs="non-public"
                declare -F nftban_hostaddr_scope >/dev/null 2>&1 && _cs="$(nftban_hostaddr_scope "$ip" 2>/dev/null || echo non-public)"
                echo "ERROR: refusing non-public critical IP: $ip (${_cs}) — DNSBL reputation applies only to public routable addresses." >&2
                return 1
            fi

            # Check if running as root
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (modify configuration)" >&2
                return 1
            fi

            # Get current value using config architecture
            local current_ips
            current_ips=$(_get_critical_ips)

            # Check if already exists
            if [[ "$current_ips" == *"$ip:"* ]] || [[ "$current_ips" == *"$ip,"* ]] || [[ "$current_ips" == "$ip" ]]; then
                echo "Warning: IP $ip already in critical list (updating tag)" >&2
                # Remove old entry before adding new one
                current_ips=$(echo "$current_ips" | sed "s/${ip}:[^,]*,*//g" | sed 's/,$//')
            fi

            # Build new value
            local new_ips
            if [[ -z "$current_ips" ]]; then
                new_ips="${ip}:${tag}"
            else
                new_ips="${current_ips},${ip}:${tag}"
            fi

            # Write to .conf.local (never modifies package defaults)
            _set_critical_ips "$new_ips" || return 1

            local severity
            severity=$(nftban_rbl_get_severity "$tag" 2>/dev/null || echo "medium")

            echo "✅ Added critical IP: $ip (tag: $tag, severity: $severity)"
            echo "Config: ${local_conf}"
            echo ""
            echo "Run 'nftban rbl check' to check this IP immediately"
            ;;

        remove)
            local ip="${1:-}"

            if [[ -z "$ip" ]]; then
                echo "ERROR: IP address required" >&2
                echo "Usage: nftban rbl critical remove <IP>" >&2
                return 1
            fi

            # Check if running as root
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (modify configuration)" >&2
                return 1
            fi

            # Get current value using config architecture
            local current_ips
            current_ips=$(_get_critical_ips)

            if [[ -z "$current_ips" ]]; then
                echo "ERROR: No critical IPs configured" >&2
                return 1
            fi

            # Check if IP exists
            if ! [[ "$current_ips" == *"$ip:"* ]] && ! [[ "$current_ips" == *"$ip,"* ]] && ! [[ "$current_ips" == "$ip" ]]; then
                echo "ERROR: IP $ip not found in critical list" >&2
                return 1
            fi

            # Remove IP entry
            local new_ips
            new_ips=$(echo "$current_ips" | sed "s/${ip}:[^,]*,*//g" | sed 's/,$//' | sed 's/^,//')

            # Write to .conf.local (never modifies package defaults)
            _set_critical_ips "$new_ips" || return 1

            echo "✅ Removed critical IP: $ip"
            echo "Config: ${local_conf}"
            ;;

        *)
            echo "ERROR: Unknown critical subcommand: $subcmd" >&2
            echo "Available: list, add, remove" >&2
            return 1
            ;;
    esac
}

nftban_cmd_rbl_watchlist() {
    # Manage watchlist IPs for external RBL monitoring (customers, partners, etc.)
    # Subcommands: list, add, remove, check
    # Uses config-based file architecture

    local subcmd="${1:-list}"
    shift || true

    case "$subcmd" in
        list)
            local format="text"

            # Parse options
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --json)
                        format="json"
                        shift
                        ;;
                    *)
                        echo "ERROR: Unknown option: $1" >&2
                        return 1
                        ;;
                esac
            done

            nftban_rbl_watchlist_list "$format"
            ;;

        add)
            local ip="${1:-}"
            local description="${2:-}"
            local tags="${3:-}"
            local notify_email="${4:-}"

            if [[ -z "$ip" ]]; then
                echo "ERROR: IP address required" >&2
                echo "Usage: nftban rbl watchlist add <IP> [description] [tags] [notify_email]" >&2
                echo "" >&2
                echo "Tags: customer, partner, mail, web, critical (comma-separated)" >&2
                return 1
            fi

            # Check if running as root
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (modify watchlist)" >&2
                return 1
            fi

            nftban_rbl_watchlist_add "$ip" "$description" "$tags" "$notify_email"
            ;;

        remove)
            local ip="${1:-}"

            if [[ -z "$ip" ]]; then
                echo "ERROR: IP address required" >&2
                echo "Usage: nftban rbl watchlist remove <IP>" >&2
                return 1
            fi

            # Check if running as root
            if [[ $EUID -ne 0 ]]; then
                echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (modify watchlist)" >&2
                return 1
            fi

            nftban_rbl_watchlist_remove "$ip"
            ;;

        check)
            local alert=0
            local format="text"
            local verbose=0
            local sequential=0

            # Parse options
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --alert)
                        alert=1
                        shift
                        ;;
                    --json)
                        format="json"
                        shift
                        ;;
                    --verbose)
                        verbose=1
                        export NFTBAN_RBL_VERBOSE="YES"
                        shift
                        ;;
                    --sequential)
                        sequential=1
                        shift
                        ;;
                    *)
                        echo "ERROR: Unknown option: $1" >&2
                        return 1
                        ;;
                esac
            done

            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "NFTBan RBL Watchlist Check"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""

            local total_checked=0
            local total_listed=0
            local total_clean=0
            local total_degraded=0
            # v1.240 (BUG-RBL-WATCHLIST-DEGRADED-COUNTED-CLEAN-AND-WRITES-HOST-STATE): the same
            # 3-way result as `rbl check` (listed / degraded / clean). `grep -q LISTED` counted
            # every timeout/error/resolver-blocked result (and every --json result) as clean.
            local _wl_listed_re='LISTED:|"listed": *[1-9]'
            local _wl_degraded_re='RESOLVER_BLOCKED|Degraded total:|"degraded": *[1-9]|"resolver_blocked": *[1-9]|⏱️|SKIPPED \(IPv4-only|UNSUPPORTED \(no IPv6'

            # Check each watchlist entry
            while IFS='|' read -r ip description tags notify_email; do
                [[ -z "$ip" ]] && continue

                echo "─────────────────────────────────────────────────────────────"
                # F-RBL-3: classify every watchlist entry before lookup. A non-public
                # entry stays inspectable (config is NOT deleted) but is never RBL-checked.
                if ! nftban_rbl_admit_candidate "$ip" 0; then
                    echo "Watchlist entry: ${ip}${description:+ — $description} — retained; not RBL-checked (non-public)"
                    echo ""
                    continue
                fi
                # v1.19.20 FIX
                ((total_checked++)) || true

                echo "Checking: $ip"
                [[ -n "$description" ]] && echo "Description: $description"
                [[ -n "$tags" ]] && echo "Tags: $tags"
                echo ""

                # Use parallel or sequential DNS
                local results _wl_rc=0
                if [[ $sequential -eq 1 ]]; then
                    results=$(nftban_rbl_check_ip "$ip" "$format") || _wl_rc=$?
                else
                    results=$(nftban_rbl_check_ip_parallel "$ip" "$format") || _wl_rc=$?
                fi

                # The previous result for this IP (its cache file) decides whether a listing is
                # new. v1.240: watchlist IPs are not host IPs, so they are no longer written into
                # the host state (state.dat/state.json, the `rbl status` and health counts).
                local _wl_prev=""
                [[ -f "${NFTBAN_RBL_CACHE_DIR}/${ip}.cache" ]] && _wl_prev=$(cat "${NFTBAN_RBL_CACHE_DIR}/${ip}.cache" 2>/dev/null)

                # Cache results
                echo "$results" | nftban_rbl_cache_set "$ip"

                # Output results
                echo "$results"

                local _wl_state="clean"
                if [[ "$results" =~ $_wl_listed_re ]]; then
                    _wl_state="listed"
                elif [[ -z "$results" || $_wl_rc -ge 2 || "$results" =~ $_wl_degraded_re ]]; then
                    _wl_state="degraded"
                fi

                # Check if listed
                if [[ "$_wl_state" == "listed" ]]; then
                    # v1.19.20 FIX
                    ((total_listed++)) || true

                    # Send alert if requested
                    if [[ $alert -eq 1 ]]; then
                        local alert_email="${notify_email:-${NFTBAN_RBL_ALERT_EMAIL:-${NFTBAN_MAIL_RECIPIENT:-}}}"
                        if [[ -n "$alert_email" ]]; then
                            # Extract first RBL and reason for alert
                            local first_rbl
                            local first_reason
                            first_rbl=$(echo "$results" | grep "LISTED:" | head -n1 | awk '{print $3}')
                            first_reason=$(echo "$results" | grep "Reason:" | head -n1 | sed 's/.*Reason: //')

                            # New = the previous cached result for this IP was not a listing.
                            # (The old code wrote "listed" into the host state first and then
                            # asked whether the listing was new, so it never alerted.)
                            if [[ ! "$_wl_prev" =~ $_wl_listed_re ]]; then
                                NFTBAN_RBL_ALERT_EMAIL="$alert_email" \
                                    nftban_rbl_send_alert "$ip" "$first_rbl" "$first_reason" "watchlist" || true
                            fi
                        fi
                    fi
                elif [[ "$_wl_state" == "degraded" ]]; then
                    ((total_degraded++)) || true
                    echo "⚠️  RBL result DEGRADED for $ip — reputation NOT fully verified (not counted as clean)"
                else
                    # v1.19.20 FIX
                    ((total_clean++)) || true
                fi

                echo ""
            done < <(nftban_rbl_watchlist_get)

            if [[ $total_checked -eq 0 ]]; then
                echo "(No IPs in watchlist)"
                echo ""
                echo "Add IPs with: nftban rbl watchlist add <IP> [description]"
                return 0
            fi

            # Final summary
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "Watchlist Check Summary"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "IPs Checked: $total_checked"
            echo "Listed: $total_listed"
            echo "Clean: $total_clean"
            echo "Degraded (not fully verified): $total_degraded"
            echo ""

            if [[ $total_listed -gt 0 ]]; then
                echo "⚠️  WARNING: $total_listed watchlist IP(s) on RBL blacklists!"
            elif [[ $total_degraded -gt 0 ]]; then
                echo "⚠️  No listings found, but $total_degraded watchlist IP(s) NOT fully verified (degraded)"
            else
                echo "✅ All watchlist IPs are clean (not blacklisted)"
            fi

            # Return exit code: same contract as `rbl check` (1 = listed, 2 = degraded, 0 = clean)
            [[ $total_listed -gt 0 ]] && return 1
            [[ $total_degraded -gt 0 ]] && return 2
            return 0
            ;;

        *)
            echo "ERROR: Unknown watchlist subcommand: $subcmd" >&2
            echo "Available: list, add, remove, check" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# PROVIDERS — typed provider-registry inspection (slice 2, READ-ONLY)
# =============================================================================
# `nftban rbl providers {list,validate,test,explain}`. Read-only inspection over
# the additive registry substrate (slice 1). Does NOT change which providers are
# queried, does NOT curate/weight/group, and does NOT mutate state — enable/
# disable are deferred to a later sub-slice (the registry is still an additive
# compatibility layer, not yet an authoritative data source).

_nftban_rbl_providers_help() {
    cat <<'EOF'
Usage: nftban rbl providers <subcommand>

  list                 Typed provider table (ID · Zone · Type · State · Class) + counts
  projection           Effective projection: source · hash · class counts · diff vs legacy rbls.conf
  validate             Validate the registry data file (if any); report errors
  test [<id>|--all]    Live RFC5782 reachability probe from this host's resolver
                       (read-only; classifies each zone; changes NO state)
  explain <id>         Full typed record for one provider
  help                 This help

Read-only. When a valid registry is present it is the projection authority
(curated voting set); rbls.conf is retained as the rollback carrier. These
commands never mutate provider state — curation is fixed by the registry data.
EOF
}

# Split a TSV registry record into the named fields (empty-column-safe).
_nftban_rbl_prov_read() { # $1=record; sets the 16 typed-record fields
    IFS=$'\x1f' read -r id zone qt scope family access weight role group state \
        op repl audit conf lic url <<< "${1//$'\t'/$'\x1f'}"
}

_nftban_rbl_providers_list() {
    local id zone qt scope family access weight role group state op repl audit conf lic url n=0
    # id→projection-class map (voting/informational/conditional/excluded/retired)
    declare -A _cls=()
    while IFS=$'\t' read -r c cid _cz _cu; do [[ -n "$cid" ]] && _cls[$cid]="$c"; done \
        < <(nftban_rbl_registry_projection_table 2>/dev/null)
    local src; src="$(nftban_rbl_projection_source 2>/dev/null)"
    printf 'RBL Providers — typed registry (class = effective projection role)\n'
    printf -- '─────────────────────────────────────────────────────────────────────────────\n'
    printf '%-20s %-26s %-11s %-11s %-11s\n' "ID" "Zone" "Type" "State" "Class"
    while IFS= read -r rec; do
        [[ -z "$rec" ]] && continue
        _nftban_rbl_prov_read "$rec"
        printf '%-20s %-26s %-11s %-11s %-11s\n' "$id" "$zone" "$qt" "$state" "${_cls[$id]:-—}"
        n=$((n+1))
    done < <(nftban_rbl_registry_records)
    printf -- '─────────────────────────────────────────────────────────────────────────────\n'
    printf 'Records: %s   Projection source: %s\n' "$n" "$src"
    if [[ "$src" == "REGISTRY" ]]; then
        printf 'Voting: %s   Informational: %s   Conditional: %s   Excluded: %s   Retired: %s\n' \
            "$(nftban_rbl_registry_class voting|grep -c .)" "$(nftban_rbl_registry_class informational|grep -c .)" \
            "$(nftban_rbl_registry_class conditional|grep -c .)" "$(nftban_rbl_registry_class excluded|grep -c .)" \
            "$(nftban_rbl_registry_class retired|grep -c .)"
        printf 'Effective queried (voting) set = curated registry projection. See '\''providers projection'\''.\n'
        printf 'rbls.conf retained as rollback carrier (RBL_PROJECTION_AUTHORITY=LEGACY queries its zones).\n'
    else
        printf 'Registry not authoritative — legacy rbls.conf projection (%s zones) in effect.\n' \
            "$(nftban_rbl_load_providers 2>/dev/null | grep -c .)"
    fi
    return 0
}

_nftban_rbl_providers_projection() {
    if ! declare -F nftban_rbl_projection_report >/dev/null 2>&1; then
        echo "ERROR: projection layer unavailable (registry module not loaded)" >&2; return 1
    fi
    nftban_rbl_projection_report
    return 0
}

_nftban_rbl_providers_validate() {
    local rf="${NFTBAN_RBL_REGISTRY_FILE:-}"
    if [[ -z "$rf" || ! -f "$rf" ]]; then
        printf 'No registry data file present (module-only substrate).\n'
        printf 'Legacy rbls.conf is authoritative — %s effective providers.\n' \
            "$(nftban_rbl_load_providers 2>/dev/null | grep -c .)"
        return 0
    fi
    printf 'Validating registry: %s\n' "$rf"
    if nftban_rbl_registry_validate "$rf"; then
        printf '✅ registry valid\n'; return 0
    else
        printf '❌ registry INVALID — the legacy rbls.conf set remains authoritative.\n' >&2
        return 1
    fi
}

_nftban_rbl_providers_explain() {
    local want="${1:-}"
    [[ -z "$want" ]] && { echo "ERROR: usage: nftban rbl providers explain <id>" >&2; return 1; }
    local rec id zone qt scope family access weight role group state op repl audit conf lic url
    rec="$(nftban_rbl_registry_get "$want")" || { echo "ERROR: no provider with id '$want' (see 'rbl providers list')" >&2; return 1; }
    _nftban_rbl_prov_read "$rec"
    cat <<EOF
Provider:            ${id}
  Zone:              ${zone}
  Query type:        ${qt}
  Scope:             ${scope}
  Family:            ${family}
  Access:            ${access}
  Weight:            ${weight:-(none)}
  Role:              ${role}
  Group:             ${group}
  State (proposed):  ${state}
  Operational:       ${op:-UNVERIFIED}
  Replacement:       ${repl:-—}
  Audit date:        ${audit:-—}
  Confidence:        ${conf:-—}
  License:           ${lic:-UNVERIFIED}
  Info:              ${url:-—}
EOF
    return 0
}

_nftban_rbl_providers_test() {
    local target="${1:---all}" recs
    recs="$(nftban_rbl_registry_records)"
    local id zone qt scope family access weight role group state url
    local queried=0 clean=0 listed=0 timeout=0 refused=0 servfail=0 reach=0 other=0
    printf 'Provider reachability test (RFC5782 test point, this host'\''s resolver)\n'
    printf -- '─────────────────────────────────────────────────────────────────────\n'
    while IFS= read -r rec; do
        [[ -z "$rec" ]] && continue
        _nftban_rbl_prov_read "$rec"
        [[ "$qt" == "IP_DNSBL" ]] || continue          # IP checker probes IP_DNSBL only
        if [[ "$target" != "--all" && "$id" != "$target" ]]; then continue; fi
        local res; res="$(nftban_rbl_registry_test_zone "$zone")"
        queried=$((queried+1))
        case "$res" in
            CLEAN)              clean=$((clean+1)) ;;
            LISTED_TESTPOINT)   listed=$((listed+1)) ;;
            REACHABLE_NOANSWER) reach=$((reach+1)) ;;
            TIMEOUT)            timeout=$((timeout+1)) ;;
            REFUSED)            refused=$((refused+1)) ;;
            SERVFAIL)           servfail=$((servfail+1)) ;;
            *)                  other=$((other+1)) ;;
        esac
        printf '%-24s %-30s %s\n' "$id" "$zone" "$res"
    done <<< "$recs"
    [[ "$queried" -eq 0 ]] && { echo "No IP_DNSBL provider matched '$target'." >&2; return 1; }
    printf -- '─────────────────────────────────────────────────────────────────────\n'
    printf 'Provider coverage:\n'
    printf '  Queried:              %s\n' "$queried"
    printf '  Clean (NXDOMAIN):     %s\n' "$clean"
    printf '  Listed (test point):  %s\n' "$listed"
    printf '  Reachable/no-answer:  %s\n' "$reach"
    printf '  Timeout:              %s\n' "$timeout"
    printf '  Refused:              %s\n' "$refused"
    printf '  SERVFAIL:             %s\n' "$servfail"
    [[ "$other" -gt 0 ]] && printf '  Other:                %s\n' "$other"
    local authoritative=$((clean+listed+reach))
    if [[ "$authoritative" -eq "$queried" ]]; then
        printf 'Verdict: OK — all %s providers returned an authoritative result.\n' "$queried"
    else
        printf 'Verdict: DEGRADED — %s/%s providers did not return an authoritative result.\n' \
            "$((queried-authoritative))" "$queried"
    fi
    return 0
}

nftban_cmd_rbl_providers() {
    local sub="${1:-list}"; [[ $# -gt 0 ]] && shift
    case "$sub" in
        list)          _nftban_rbl_providers_list "$@" ;;
        projection)    _nftban_rbl_providers_projection "$@" ;;
        validate)      _nftban_rbl_providers_validate "$@" ;;
        test)          _nftban_rbl_providers_test "$@" ;;
        explain)       _nftban_rbl_providers_explain "$@" ;;
        enable|disable)
            echo "ERROR: 'rbl providers $sub' is deferred to a later registry sub-slice." >&2
            echo "       The registry is an additive compatibility substrate, not yet an" >&2
            echo "       authoritative data source; provider state cannot be mutated here." >&2
            return 2 ;;
        help|--help|-h) _nftban_rbl_providers_help ;;
        *) echo "ERROR: Unknown providers subcommand: $sub" >&2; _nftban_rbl_providers_help; return 1 ;;
    esac
}

# Export main function and subcommands
export -f nftban_cmd_rbl
export -f nftban_cmd_rbl_providers
export -f _nftban_rbl_providers_help _nftban_rbl_prov_read _nftban_rbl_providers_list
export -f _nftban_rbl_providers_projection
export -f _nftban_rbl_providers_validate _nftban_rbl_providers_explain _nftban_rbl_providers_test
export -f nftban_cmd_rbl_alert
export -f nftban_cmd_rbl_cache
export -f nftban_cmd_rbl_check
export -f nftban_cmd_rbl_config
export -f nftban_cmd_rbl_critical
export -f nftban_cmd_rbl_disable
export -f nftban_cmd_rbl_enable
export -f nftban_cmd_rbl_help
export -f nftban_cmd_rbl_list
export -f nftban_cmd_rbl_server
export -f nftban_cmd_rbl_stats
export -f nftban_cmd_rbl_status
export -f nftban_cmd_rbl_test
export -f nftban_cmd_rbl_watchlist
