#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic config paths, cannot follow
# =============================================================================

# Load JSON helper for --json support
[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"
[[ -z "${NFTBAN_CONFIG_DIR:-}" ]] && readonly NFTBAN_CONFIG_DIR="/etc/nftban"
[[ -z "${NFTBAN_DATA_DIR:-}" ]] && readonly NFTBAN_DATA_DIR="/var/lib/nftban"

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
# NFTBan - GeoIP CLI Handler
# =============================================================================

# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: CLI interface for GO GeoIP lookups
#
# meta:name="cmd_geoip"
# meta:type="cli"
# meta:header="GeoIP CLI Handler"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for GeoIP lookups"
# meta:inventory.files=""
# meta:inventory.binaries="nftban-core"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# =============================================================================


# Enhanced strict mode
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_CLI_GEOIP_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_GEOIP_LOADED=1

# =============================================================================

# MAIN CLI HANDLER
# =============================================================================


nftban_cmd_geoip() {
    # Main GeoIP command handler
    # Args: subcommand [options]

    local subcommand="${1:-}"

    # Handle help flags first (CLI-003 fix: return 0 for --help)
    if [[ -z "$subcommand" || "$subcommand" == "-h" || "$subcommand" == "--help" || "$subcommand" == "help" ]]; then
        nftban_geoip_cmd_help
        return 0
    fi

    # Shift to get remaining args
    shift

    # Note: Banner is shown by help function or caller (geoban)
    # Load output module for help function
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
    fi

    case "$subcommand" in
        lookup)
            nftban_geoip_cmd_lookup "$@"
            ;;
        bulk)
            nftban_geoip_cmd_bulk "$@"
            ;;
        status)
            nftban_geoip_cmd_status "$@"
            ;;
        test)
            nftban_geoip_cmd_test "$@"
            ;;
        update)
            nftban_geoip_cmd_update "$@"
            ;;
        ban)
            nftban_geoip_cmd_ban "$@"
            ;;
        unban)
            nftban_geoip_cmd_unban "$@"
            ;;
        whitelist)
            nftban_geoip_cmd_whitelist "$@"
            ;;
        unwhitelist)
            nftban_geoip_cmd_unwhitelist "$@"
            ;;
        list)
            nftban_geoip_cmd_list "$@"
            ;;
        refresh)
            nftban_geoip_cmd_refresh "$@"
            ;;
        config)
            nftban_geoip_cmd_config "$@"
            ;;
        help|--help|-h)
            nftban_geoip_cmd_help
            ;;
        *)
            # v1.150 (TXT-07): no decorative banner on the error path. The
            # banner printed to stdout while the error goes to stderr, so
            # `nftban geoip <bad> 2>/dev/null` left a bare banner with no error.
            echo "ERROR: Unknown geoip command: $subcommand" >&2
            echo "Run 'nftban geoip help' for usage information" >&2
            return 1
            ;;
    esac
}

# =============================================================================

# SUBCOMMAND IMPLEMENTATIONS
# =============================================================================


nftban_geoip_cmd_lookup() {
    # Lookup single IP address via nftban-core
    # Args: $1 = IP address, $2 = format (optional: json|compact|country)

    local ip="${1:-}"
    local format="${2:-compact}"

    if [[ -z "$ip" ]]; then
        echo "ERROR: IP address required" >&2
        echo "Usage: nftban geoip lookup <IP> [json|compact|country]" >&2
        return 1
    fi

    # Use nftban-core geoip lookup command
    local nftban_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR}/bin/nftban-core}"

    # Fallback: try to find nftban-core in PATH
    if [[ ! -x "$nftban_core_bin" ]]; then
        nftban_core_bin=$(command -v nftban-core 2>/dev/null || echo "")
    fi

    if [[ -z "$nftban_core_bin" || ! -x "$nftban_core_bin" ]]; then
        echo "ERROR: nftban-core binary not found" >&2
        echo "" >&2
        echo "The 'geoip lookup' command requires the nftban-core Go binary." >&2
        echo "Expected location: ${NFTBAN_LIB_DIR}/bin/nftban-core" >&2
        echo "" >&2
        echo "This happens in CLI-only mode (bash scripts only)." >&2
        echo "" >&2
        echo "Solutions:" >&2
        echo "  1. Install full NFTBan package:" >&2
        echo "     dnf install nftban  (or: apt install nftban; SUSE: zypper install --force <the nftban .rpm file>)" >&2
        echo "" >&2
        echo "  2. Check if binary exists:" >&2
        echo "     ls -la ${NFTBAN_LIB_DIR}/bin/nftban-core" >&2
        echo "" >&2
        return 1
    fi

    case "$format" in
        json)
            # JSON format for scripts/API
            "$nftban_core_bin" geoip lookup "$ip" --json
            ;;
        compact)
            # Full format: CC/City/Timezone
            "$nftban_core_bin" geoip lookup "$ip"
            ;;
        country)
            # Country only
            "$nftban_core_bin" geoip lookup "$ip" 2>/dev/null | cut -d'/' -f1 || echo "Unknown"
            ;;
        *)
            echo "ERROR: Invalid format: $format" >&2
            echo "Valid formats: json, compact, country" >&2
            return 1
            ;;
    esac
}

nftban_geoip_cmd_bulk() {
    # Bulk IP lookup from file or stdin
    # Args: $1 = input file (optional, uses stdin if not provided)

    local input_file="${1:-}"

    # Load GeoIP wrapper
    if ! declare -f nftban_geoip_bulk_lookup >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoip_go.sh" || {
            echo "ERROR: Failed to load GeoIP module" >&2
            return 1
        }
    fi

    # Check availability
    if ! nftban_geoip_check_available; then
        echo "ERROR: GeoIP system not available" >&2
        return 1
    fi

    if [[ -n "$input_file" ]]; then
        # Read from file
        if [[ ! -f "$input_file" ]]; then
            echo "ERROR: File not found: $input_file" >&2
            return 1
        fi
        nftban_geoip_bulk_lookup "$input_file"
    else
        # Read from stdin
        nftban_geoip_bulk_lookup
    fi
}

nftban_geoip_cmd_status() {
    # Show GeoIP system status via nftban-core
    # No args

    # Use nftban-core geoip status command
    local nftban_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR}/bin/nftban-core}"

    # Fallback: try to find nftban-core in PATH
    if [[ ! -x "$nftban_core_bin" ]]; then
        nftban_core_bin=$(command -v nftban-core 2>/dev/null || echo "")
    fi

    if [[ -z "$nftban_core_bin" || ! -x "$nftban_core_bin" ]]; then
        echo "ERROR: nftban-core binary not found" >&2
        echo "" >&2
        echo "The 'geoip status' command requires the nftban-core Go binary." >&2
        echo "Expected location: ${NFTBAN_LIB_DIR}/bin/nftban-core" >&2
        echo "" >&2
        echo "This happens in CLI-only mode (bash scripts only)." >&2
        echo "" >&2
        echo "Solutions:" >&2
        echo "  1. Install full NFTBan package:" >&2
        echo "     dnf install nftban  (or: apt install nftban; SUSE: zypper install --force <the nftban .rpm file>)" >&2
        echo "" >&2
        echo "  2. Check if binary exists:" >&2
        echo "     ls -la ${NFTBAN_LIB_DIR}/bin/nftban-core" >&2
        echo "" >&2
        return 1
    fi

    # Call nftban-core geoip status (shows database info and performance)
    # v1.240: --json is passed on (it was dropped, so `geoip status --json` printed text).
    local _a _json=()
    for _a in "$@"; do [[ "$_a" == "--json" ]] && _json=(--json) || true; done
    "$nftban_core_bin" geoip status "${_json[@]}"
}

nftban_geoip_cmd_test() {
    # Run built-in tests
    # No args
    #
    # v1.228.7: the standalone nftban-geoip binary (with its own `test`
    # subcommand) was retired; GeoIP lives in `nftban-core geoip`. The health
    # check here is now: the core binary is present, its database status
    # resolves, and a known lookup returns a country — exercising the real
    # production path instead of a dead entrypoint.
    local core_bin="${NFTBAN_CORE:-${NFTBAN_LIB_DIR}/bin/nftban-core}"

    if [[ ! -x "$core_bin" ]]; then
        echo "ERROR: nftban-core binary not found: $core_bin" >&2
        return 1
    fi

    echo "Running GeoIP system tests..."
    echo ""

    local result=0
    if "$core_bin" geoip status >/dev/null 2>&1; then
        echo "✓ database status: OK"
    else
        echo "✗ database status: FAILED (run: nftban geoip update)"; result=1
    fi

    local cc
    cc=$("$core_bin" geoip lookup 8.8.8.8 2>/dev/null | grep -oiE '[A-Z]{2}' | head -1 || true)
    if [[ -n "$cc" ]]; then
        echo "✓ lookup 8.8.8.8 -> ${cc}"
    else
        echo "✗ lookup FAILED"; result=1
    fi

    echo ""
    if [[ $result -eq 0 ]]; then
        echo "✓ All tests PASSED!"
    else
        echo "✗ Some tests FAILED"
    fi

    return $result
}

nftban_geoip_cmd_update() {
    # Update GeoLite2 database via nftban-core
    # No args

    # Use nftban-core geoip update command
    local nftban_core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR}/bin/nftban-core}"

    # Fallback: try to find nftban-core in PATH
    if [[ ! -x "$nftban_core_bin" ]]; then
        nftban_core_bin=$(command -v nftban-core 2>/dev/null || echo "")
    fi

    if [[ -z "$nftban_core_bin" || ! -x "$nftban_core_bin" ]]; then
        echo "ERROR: nftban-core binary not found" >&2
        echo "" >&2
        echo "The 'geoip update' command requires the nftban-core Go binary." >&2
        echo "Expected location: ${NFTBAN_LIB_DIR}/bin/nftban-core" >&2
        echo "" >&2
        echo "This happens in CLI-only mode (bash scripts only)." >&2
        echo "" >&2
        echo "Solutions:" >&2
        echo "  1. Install full NFTBan package:" >&2
        echo "     dnf install nftban  (or: apt install nftban; SUSE: zypper install --force <the nftban .rpm file>)" >&2
        echo "" >&2
        echo "  2. Check if binary exists:" >&2
        echo "     ls -la ${NFTBAN_LIB_DIR}/bin/nftban-core" >&2
        echo "" >&2
        return 1
    fi

    # Call nftban-core geoip update
    "$nftban_core_bin" geoip update
}

nftban_geoip_cmd_ban() {
    # Ban countries (block all traffic from country)
    # Args: $@ = country codes (e.g., CN RU KP)

    # Load GeoBan module
    if ! declare -f nftban_geoban_ban_countries >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" || {
            echo "ERROR: Failed to load GeoBan module" >&2
            return 1
        }
    fi

    if [[ $# -eq 0 ]]; then
        echo "ERROR: At least one country code required" >&2
        echo "Usage: nftban geoip ban <CC> [CC...]" >&2
        echo "Example: nftban geoip ban CN RU KP" >&2
        return 1
    fi

    nftban_geoban_ban_countries "$@"
}

nftban_geoip_cmd_unban() {
    # Remove country bans
    # Args: $@ = country codes

    # Load GeoBan module
    if ! declare -f nftban_geoban_unban_countries >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" || {
            echo "ERROR: Failed to load GeoBan module" >&2
            return 1
        }
    fi

    if [[ $# -eq 0 ]]; then
        echo "ERROR: At least one country code required" >&2
        echo "Usage: nftban geoip unban <CC> [CC...]" >&2
        echo "Example: nftban geoip unban CN RU" >&2
        return 1
    fi

    nftban_geoban_unban_countries "$@"
}

nftban_geoip_cmd_whitelist() {
    # Whitelist countries (exception from GeoBan only)
    # Args: $@ = country codes

    # Load GeoBan module
    if ! declare -f nftban_geoban_whitelist_countries >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" || {
            echo "ERROR: Failed to load GeoBan module" >&2
            return 1
        }
    fi

    if [[ $# -eq 0 ]]; then
        echo "ERROR: At least one country code required" >&2
        echo "Usage: nftban geoip whitelist <CC> [CC...]" >&2
        echo "Example: nftban geoip whitelist US GB DE" >&2
        return 1
    fi

    nftban_geoban_whitelist_countries "$@"
}

nftban_geoip_cmd_unwhitelist() {
    # Remove country whitelists
    # Args: $@ = country codes

    # Load GeoBan module
    if ! declare -f nftban_geoban_unwhitelist_countries >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" || {
            echo "ERROR: Failed to load GeoBan module" >&2
            return 1
        }
    fi

    if [[ $# -eq 0 ]]; then
        echo "ERROR: At least one country code required" >&2
        echo "Usage: nftban geoip unwhitelist <CC> [CC...]" >&2
        return 1
    fi

    nftban_geoban_unwhitelist_countries "$@"
}

nftban_geoip_cmd_list() {
    # List all active GeoBan countries
    # No args

    # Load GeoBan module
    if ! declare -f nftban_geoban_list >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" || {
            echo "ERROR: Failed to load GeoBan module" >&2
            return 1
        }
    fi

    nftban_geoban_list "$@"
}

nftban_geoip_cmd_refresh() {
    # Refresh all active GeoBan countries (re-download IPs)
    # No args

    # Load GeoBan module
    if ! declare -f nftban_geoban_update >/dev/null 2>&1; then
        source "${NFTBAN_LIB_DIR}/core/nftban_geoban.sh" || {
            echo "ERROR: Failed to load GeoBan module" >&2
            return 1
        }
    fi

    nftban_geoban_update
}

nftban_geoip_cmd_config() {
    # Configure GeoIP database source and settings
    # Subcommands: show, set-source, set-key, test-download

    local config_cmd="${1:-show}"
    shift 2>/dev/null || true

    # nftban_kv_quote/unquote, nftban_config_kv_set, nftban_secret_read (load-mark rule in the files)
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh" || return 1
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_secret.sh" || return 1

    case "$config_cmd" in
        show)
            echo ""
            echo "═══════════════════════════════════════════════════════════"
            echo "  GeoIP Configuration"
            echo "═══════════════════════════════════════════════════════════"
            echo ""

            # Load config — v1.238: the same files, order and key spellings as the consumer
            # (nftban-core loadGeoIPConfig): main.conf, main.conf.local, legacy nftban-go.conf(.local),
            # central nftban.conf.local; later files win; GEOIP_PROVIDER / GEOIP_MAXMIND_KEY (the
            # shipped names) are accepted, the canonical names win within one file. Before v1.238
            # this read main.conf only and showed "dbip" while the consumer used MaxMind.
            local _f _src="" _key="" _srcfile="" _acct=""
            for _f in "${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf" "${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf.local" \
                      "${NFTBAN_CONFIG_DIR}/conf.d/nftban-go.conf" "${NFTBAN_CONFIG_DIR}/conf.d/nftban-go.conf.local" \
                      "${NFTBAN_CONFIG_DIR}/nftban.conf.local"; do
                [[ -r "$_f" ]] || continue
                local _line _k _v _fs="" _fsa="" _fk="" _fka=""
                while IFS= read -r _line || [[ -n "$_line" ]]; do
                    _line="${_line#"${_line%%[![:space:]]*}"}"
                    [[ -z "$_line" || "$_line" == \#* || "$_line" != *=* ]] && continue
                    _k="${_line%%=*}"; _v=$(nftban_kv_unquote "${_line#*=}")
                    case "$_k" in
                        GEOIP_DB_SOURCE) _fs="$_v" ;;           GEOIP_PROVIDER) _fsa="$_v" ;;
                        GEOIP_MAXMIND_LICENSE_KEY) _fk="$_v" ;; GEOIP_MAXMIND_KEY) _fka="$_v" ;;
                        GEOIP_MAXMIND_ACCOUNT_ID) _acct="$_v" ;;
                    esac
                done < "$_f"
                if [[ -n "$_fs" ]]; then _src="$_fs"; _srcfile="$_f"; elif [[ -n "$_fsa" ]]; then _src="$_fsa"; _srcfile="$_f"; fi
                if [[ -n "$_fk" ]]; then _key="$_fk"; elif [[ -n "$_fka" ]]; then _key="$_fka"; fi
            done
            local GEOIP_DB_SOURCE="${_src:-dbip}" GEOIP_MAXMIND_LICENSE_KEY="$_key" GEOIP_MAXMIND_ACCOUNT_ID="$_acct"
            echo "  (effective values; source set in: ${_srcfile:-default})"

            echo "Database Source:"
            echo "  Current: ${GEOIP_DB_SOURCE:-dbip}"
            echo ""

            if [[ "${GEOIP_DB_SOURCE:-dbip}" == "maxmind" ]]; then
                echo "MaxMind GeoLite2 Settings:"
                if [[ -n "${GEOIP_MAXMIND_LICENSE_KEY:-}" ]]; then
                    echo "  License Key: ••••••••${GEOIP_MAXMIND_LICENSE_KEY: -4}"
                else
                    echo "  License Key: NOT SET"
                    echo "  ⚠ MaxMind source requires a license key!"
                fi
                echo "  Account ID:  ${GEOIP_MAXMIND_ACCOUNT_ID:-NOT SET}"
                echo ""
                echo "To get a FREE MaxMind license key:"
                echo "  1. Sign up: https://www.maxmind.com/en/geolite2/signup"
                echo "  2. Generate license key in account dashboard"
                echo "  3. Set key: nftban geoip config set-key   (asks for the key, input hidden)"
            else
                echo "DB-IP Lite Settings (DEFAULT):"
                echo "  URL: https://download.db-ip.com/free/"
                echo "  License: CC BY 4.0 (Free, no registration)"
                echo "  Updates: Monthly (automatic)"
                echo ""
                echo "DB-IP Lite provides free IP geolocation data."
                echo "No account or license key needed!"
                echo "Attribution: IP Geolocation by DB-IP (https://db-ip.com)"
            fi

            echo ""
            echo "Database Location:"
            local geoip_db="${NFTBAN_DATA_DIR}/geoip/dbip-country-lite.mmdb"
            echo "  Path: ${geoip_db}"
            if [[ -f "${geoip_db}" ]]; then
                local db_size db_date
                db_size=$(du -h "${geoip_db}" | cut -f1)
                db_date=$(stat -c %y "${geoip_db}" | cut -d' ' -f1)
                echo "  Size: $db_size"
                echo "  Date: $db_date"
            else
                echo "  Status: NOT FOUND"
                echo "  Run: nftban geoip update"
            fi

            echo ""
            echo "═══════════════════════════════════════════════════════════"
            echo ""
            ;;

        set-source)
            local source="${1:-}"
            if [[ "$source" != "dbip" && "$source" != "maxmind" ]]; then
                echo "ERROR: Invalid source: $source" >&2
                echo "Valid sources: dbip (default), maxmind" >&2
                return 1
            fi

            local config_local="${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf.local"

            # Ensure directory exists
            mkdir -p "$(dirname "$config_local")" || return 1

            # Update or add setting
            if [[ -f "$config_local" ]] && grep -q "^GEOIP_DB_SOURCE=" "$config_local"; then
                sed -i "s/^GEOIP_DB_SOURCE=.*/GEOIP_DB_SOURCE=\"$source\"/" "$config_local"
            else
                echo "GEOIP_DB_SOURCE=\"$source\"" >> "$config_local"
            fi

            echo "✓ Database source set to: $source"

            if [[ "$source" == "maxmind" ]]; then
                echo ""
                echo "Next steps:"
                echo "  1. Get FREE license key: https://www.maxmind.com/en/geolite2/signup"
                echo "  2. Set key: nftban geoip config set-key   (asks for the key, input hidden)"
                echo "  3. Test download: nftban geoip config test-download"
                echo "  4. Update database: nftban geoip update"
            fi
            ;;

        set-key)
            local key="" key_src=""
            case "${1:-}" in
                --key-file)   key_src="${2:-}"; [[ -n "$key_src" ]] || { echo "ERROR: --key-file needs a file" >&2; return 1; } ;;
                --key-file=*) key_src="${1#*=}" ;;
                "")           if [[ -t 0 ]]; then key_src="-"; fi ;;
                -)            key_src="-" ;;
                -*)           echo "ERROR: unknown option for set-key" >&2; return 1 ;;
                *)            key="$1"
                              nftban_secret_argv_warn "set-key KEY" "nftban geoip config set-key (hidden prompt), or set-key --key-file FILE" ;;
            esac
            if [[ -n "$key_src" ]]; then
                nftban_secret_read key "$key_src" "MaxMind license key" || return 1
            fi
            if [[ -z "$key" ]]; then
                echo "ERROR: License key required" >&2
                echo "Usage: nftban geoip config set-key                    (asks for the key, input hidden)" >&2
                echo "       nftban geoip config set-key --key-file FILE    (FILE holds the key alone)" >&2
                echo "       nftban geoip config set-key - < FILE           (standard input)" >&2
                return 1
            fi

            nftban_kv_value_ok GEOIP_MAXMIND_LICENSE_KEY "$key" literal || return 1

            local config_local="${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf.local"

            # Ensure directory exists
            mkdir -p "$(dirname "$config_local")" || return 1

            # Mode 600 before the key is written; the owner of an existing file stays.
            [[ -e "$config_local" ]] || ( umask 077; : > "$config_local" ) || return 1
            chmod 600 "$config_local" || return 1
            if ! nftban_config_kv_set "$config_local" GEOIP_MAXMIND_LICENSE_KEY "$key" literal; then
                echo "ERROR: MaxMind license key NOT saved" >&2
                return 1
            fi

            echo "✓ MaxMind license key saved to $config_local"
            echo "  Permissions: 600 (root only)"
            echo ""
            echo "Test download: nftban geoip config test-download"
            ;;

        test-download)
            echo "Testing database download..."
            echo ""

            # Load config
            source "${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf" 2>/dev/null || true
            # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
            declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
            _source_local "${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf.local"

            local test_url=""
            local current_month
            current_month=$(date +%Y-%m)

            if [[ "${GEOIP_DB_SOURCE:-dbip}" == "maxmind" ]]; then
                if [[ -z "${GEOIP_MAXMIND_LICENSE_KEY:-}" ]]; then
                    echo "ERROR: MaxMind license key not set" >&2
                    echo "Set key: nftban geoip config set-key   (asks for the key, input hidden)" >&2
                    return 1
                fi
                # v1.19.0: Use curl config file to avoid key exposure in process args (R04)
                test_url="https://download.maxmind.com/app/geoip_download?edition_id=GeoLite2-Country&license_key=$(nftban_urlencode "$GEOIP_MAXMIND_LICENSE_KEY")&suffix=tar.gz"
                echo "Testing MaxMind download..."
            else
                test_url="https://download.db-ip.com/free/dbip-country-lite-${current_month}.mmdb.gz"
                echo "Testing DB-IP Lite download..."
            fi

            echo "URL: ${test_url%%\?*}..."
            echo ""

            local _curl_cfg=""
            if [[ "$test_url" == *"license_key="* ]]; then
                # 0600 from mktemp; no chmod afterwards (fsetid in the setgid boundary dir).
                _curl_cfg=$(nftban_mktemp nftban-geoip-test)
                nftban_curl_opt url "$test_url" > "$_curl_cfg"
            fi

            local _test_ok=false
            if [[ -n "$_curl_cfg" ]]; then
                curl -I -L -K "$_curl_cfg" 2>&1 | head -20 && _test_ok=true
                rm -f "$_curl_cfg"
            else
                curl -I -L "$test_url" 2>&1 | head -20 && _test_ok=true
            fi

            if [[ "$_test_ok" == "true" ]]; then
                echo ""
                echo "✓ Download test PASSED"
                echo "  Run: nftban geoip update"
            else
                echo ""
                echo "✗ Download test FAILED"
                if [[ "${GEOIP_DB_SOURCE:-dbip}" == "maxmind" ]]; then
                    echo "  Check your license key is valid"
                fi
            fi
            ;;

        *)
            echo "ERROR: Unknown config command: $config_cmd" >&2
            echo "Usage: nftban geoip config <show|set-source|set-key|test-download>" >&2
            return 1
            ;;
    esac
}

nftban_geoip_cmd_help() {
    # Show help text

    nftban_banner "geoip"
    echo ""

    cat << EOF
nftban geoip - Fast IP geolocation lookups + Country blocking (GeoBan)

USAGE:
    nftban geoip <command> [options]

GEOIP LOOKUP COMMANDS:
    lookup <IP> [format]    Lookup single IP address
                            Formats: compact (default), json, country

    bulk [file]             Bulk lookup from file or stdin
                            Outputs JSONL (one JSON per line)

    status                  Show GeoIP system status
                            (binary, database, performance)

    test                    Run built-in tests
                            Tests database and performance

    update                  Update the GeoIP database (DB-IP Lite by
                            default; MaxMind GeoLite2 when configured)
                            Downloads latest database

    config <cmd>            Configure database source and settings
                            show - Show current configuration
                            set-source <dbip|maxmind> - Set database source
                            set-key - Set the MaxMind license key (asks for it,
                              input hidden; or: set-key --key-file <FILE>,
                              set-key - to read standard input)
                            test-download - Test database download

GEOBAN COUNTRY BLOCKING COMMANDS:
    ban <CC> [CC...]        Block all traffic from countries
                            Example: nftban geoip ban CN RU KP

    unban <CC> [CC...]      Remove country bans
                            Example: nftban geoip unban CN

    whitelist <CC> [CC...]  Exempt countries from GeoBan only (other bans still apply)
                            Example: nftban geoip whitelist US GB DE

    unwhitelist <CC> [...]  Remove country whitelists

    list                    Show all active GeoBan countries
                            (banned and whitelisted)

    refresh                 Update all active countries
                            (re-download latest IP ranges)

    help                    Show this help message

GEOIP LOOKUP EXAMPLES:
    # Lookup single IP (compact, the default)
    nftban geoip lookup 8.8.8.8

    # Lookup with JSON format
    nftban geoip lookup 8.8.8.8 json

    # Get country only
    nftban geoip lookup 8.8.8.8 country

    # Bulk lookup from file
    nftban geoip bulk ip_list.txt

    # Bulk lookup from stdin
    cat ips.txt | nftban geoip bulk

    # Check system status
    nftban geoip status

    # Run tests
    nftban geoip test

    # Update database
    nftban geoip update

GEOBAN EXAMPLES:
    # Block China, Russia, North Korea
    nftban geoip ban CN RU KP

    # Remove China ban
    nftban geoip unban CN

    # Exempt USA, UK, Germany from GeoBan
    nftban geoip whitelist US GB DE

    # Show all active countries
    nftban geoip list

    # Refresh all countries (re-download IPs)
    nftban geoip refresh

DATABASE CONFIGURATION:
    # Show current database configuration
    nftban geoip config show

    # Use DB-IP Lite (FREE, no key required - DEFAULT)
    nftban geoip config set-source dbip

    # Use MaxMind GeoLite2 (FREE, requires license key)
    nftban geoip config set-source maxmind
    nftban geoip config set-key
    nftban geoip config set-key --key-file /root/maxmind.key

    # Test database download
    nftban geoip config test-download

    # Get FREE MaxMind key: https://www.maxmind.com/en/geolite2/signup

DATABASE PROVIDERS:
    DB-IP Lite (DEFAULT):
      - Free, no registration required
      - License: CC BY 4.0
      - Country-level accuracy
      - Monthly updates (~7MB)
      - https://db-ip.com

    MaxMind GeoLite2 (OPTIONAL):
      - Free with registration
      - Requires license key
      - City-level accuracy available
      - Weekly updates
      - https://www.maxmind.com

PERFORMANCE:
    GeoIP Lookup: 50-200 microseconds (0.05-0.2ms)
    GeoBan Load:  Atomic, zero-downtime updates
    Unlimited lookups (no rate limits)
    Offline operation (no internet after database download)

FILES AND LOCATIONS:
    Binary:          /usr/lib/nftban/bin/nftban-core (Go 1.21+)
    Database:        /var/lib/nftban/geoip/dbip-country-lite.mmdb (~7MB)
    GeoIP config:    /etc/nftban/conf.d/geoip/main.conf
    GeoBan config:   /etc/nftban/conf.d/geoban/main.conf
    User overrides:  *.conf.local files in same directories
    GeoBan files:    /etc/nftban/geoban.d/
    Country IPs:     /var/lib/nftban/geoip/
    Tracking:        /var/lib/nftban/geoban/tracking/
    Logs:            ${NFTBAN_LOG_DIR}/geoip.log

ATTRIBUTION:
    IP Geolocation by DB-IP (https://db-ip.com)
EOF
}

# =============================================================================

# EXPORTS
# =============================================================================


# Export main handler
# Exit marker for testing validation
command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "geoip"

export -f nftban_cmd_geoip

# Export subcommand functions (GeoIP lookup)
export -f nftban_geoip_cmd_lookup
export -f nftban_geoip_cmd_bulk
export -f nftban_geoip_cmd_status
export -f nftban_geoip_cmd_test
export -f nftban_geoip_cmd_update
export -f nftban_geoip_cmd_config
export -f nftban_geoip_cmd_help

# Export GeoBan subcommand functions
export -f nftban_geoip_cmd_ban
export -f nftban_geoip_cmd_unban
export -f nftban_geoip_cmd_whitelist
export -f nftban_geoip_cmd_unwhitelist
export -f nftban_geoip_cmd_list
export -f nftban_geoip_cmd_refresh
