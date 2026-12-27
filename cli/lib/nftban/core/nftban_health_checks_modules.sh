#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034  # SC1090: Dynamic paths; SC2034: Global arrays used by render module
# =============================================================================
# NFTBan - Health Check Modules Functions
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Module-related health check functions (geoip, geoban, databases, rbl)
#
# meta:name="nftban_health_checks_modules"
# meta:type="lib"
# meta:header="Health Check Modules Functions"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Module health check functions for system verification"
# meta:depends="nftban_health.sh,nftban_health_checks_core.sh"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# meta:created_date="2026-02-04"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_HEALTH_CHECKS_MODULES_LOADED:-}" ]] && return 0
_NFTBAN_HEALTH_CHECKS_MODULES_LOADED=1

# nftban_uint_vars: a number read from a file is checked before it is used (v1.242)
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_uint_vars >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

# =============================================================================
# LOAD SHARED LIBRARIES
# =============================================================================

# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_timestamp.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_timestamp.sh" || return 1
fi

# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh" || return 1
fi

# =============================================================================
# MODULE CHECKS
# =============================================================================

nftban_health_check_modules() {
    # Check loaded modules and their functions
    # Returns: 0=OK, 1=Warning, 2=Error

    local status=$HEALTH_OK
    local module_issues=()

    # Core modules that should be loadable
    local core_modules=(
        "nftban_output.sh"
        "nftban_report_port.sh"
        "nftban_report_module.sh"
        "nftban_report_fhs.sh"
        "nftban_geoip_go.sh"
        "nftban_health.sh"
        "nftban_login_alert.sh"
        "nftban_mail.sh"
    )

    for module in "${core_modules[@]}"; do
        local module_path="${NFTBAN_LIB_DIR}/core/$module"
        if [[ ! -f "$module_path" ]]; then
            module_issues+=("Module not found: $module")
            status=$HEALTH_ERROR
        elif [[ ! -r "$module_path" ]]; then
            module_issues+=("Module not readable: $module")
            status=$HEALTH_ERROR
        else
            # Try to source it (in subshell to avoid side effects)
            if ! (source "$module_path") 2>/dev/null; then
                module_issues+=("Module has syntax errors: $module")
                status=$HEALTH_ERROR
            fi
        fi
    done

    # v1.236 (design §7): the feed authority. A kept conflict, a feed file that is present but
    # not enforced, or an authority that cannot be decided is a WARNING with its reason key.
    local _fa _fa_core="${NFTBAN_LIB_DIR}/bin/nftban-core" _fa_reasons=""
    if [[ -x "$_fa_core" ]]; then
        if _fa=$("$_fa_core" feeds effective --kernel 2>/dev/null) && [[ -n "$_fa" ]]; then
            _fa_reasons=$(jq -r '(.reasons // []) as $r | (.texts // []) as $t | range(0; $r | length) | "[\($r[.])] \($t[.])"' <<<"$_fa" 2>/dev/null || true)
            # v1.238 part B3: the refresh state from the one reader (nftban-core feeds status):
            # failed downloads, stale/missing snapshots, the API key, the last full sync. Expiry
            # is already among the authority reasons above, so feed_expired is not repeated.
            local _fs _fs_lines
            if _fs=$("$_fa_core" feeds status --json 2>/dev/null) && [[ -n "$_fs" ]]; then
                _fs_lines=$(jq -r '(.attention // [])[] | select(.key != "feed_expired") | "[\(.key)] \(.text)"' <<<"$_fs" 2>/dev/null || true)
                if [[ -n "$_fs_lines" ]]; then
                    _fa_reasons="${_fa_reasons:+$_fa_reasons$'\n'}$_fs_lines"
                fi
            fi
            # v1.239 (BUG-HEALTH-NO-FEED-KERNEL-PARITY-CHECK-EMPTY-FEED-SET-INVISIBLE, srv3 2026-11-28):
            # the authority above says which feeds SHOULD be loaded ("enforced" = enabled feeds whose
            # file holds >=1 entry); only the kernel says what IS loaded. Feeds enforced while
            # blacklist_ipv4 + blacklist_ipv6 hold 0 elements = feed protection silently gone.
            # The set size is judged only as "0 vs more than 0": these sets also hold geoban/country
            # ranges and the interval sets merge/overlap CIDRs. v1.242: the stored entries themselves
            # are looked up in the kernel by nftban-core (.kernel, per family); less than half of them
            # present is CRITICAL (same rule: evaluateFeedsKernelParity, module_health.go). Set size
            # from nftban_nft_count_set_elements (nft -j, lib/nft_schema.sh); UNKNOWN (kernel unreadable) is never reported as OK.
            local _fk_enf _fk_v4=UNKNOWN _fk_v6=UNKNOWN _fk_sum=UNKNOWN
            _fk_enf=$(jq -r '(.enforced // []) | length' <<<"$_fa" 2>/dev/null || true)
            if [[ "$_fk_enf" =~ ^[1-9][0-9]*$ ]]; then
                if declare -F nftban_nft_count_set_elements >/dev/null 2>&1 \
                   && declare -F nftban_count_sum >/dev/null 2>&1; then
                    _fk_v4=$(nftban_nft_count_set_elements ip nftban blacklist_ipv4)
                    _fk_v6=$(nftban_nft_count_set_elements ip6 nftban blacklist_ipv6)
                    _fk_sum=$(nftban_count_sum "$_fk_v4" "$_fk_v6")
                fi
                if [[ "$_fk_sum" == "0" ]]; then
                    module_issues+=("Feeds: CRITICAL: Feeds are enabled but the kernel blacklist set is empty ($_fk_enf feed(s) enforced with entries; blacklist_ipv4 = 0, blacklist_ipv6 = 0 elements). Feed addresses are NOT blocked. Next: nftban sync")
                    status=$HEALTH_CRITICAL
                elif [[ "$_fk_sum" == "UNKNOWN" ]]; then
                    module_issues+=("Feeds: UNKNOWN: $_fk_enf feed(s) enforced, but the kernel blacklist sets could not be read (blacklist_ipv4 = $_fk_v4, blacklist_ipv6 = $_fk_v6), so feed loading is NOT confirmed")
                    NFTBAN_HEALTH_WARNINGS+=("Feeds: kernel blacklist sets unreadable — feed loading NOT confirmed")
                    [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
                else
                    local _fk_low
                    _fk_low=$(jq -r '(.kernel // {}) | to_entries[] | select(.value.loaded * 2 < .value.stored)
                        | "only \(.value.loaded) of \(.value.stored) stored IP\(.key) feed entries are in the kernel"' <<<"$_fa" 2>/dev/null || true)
                    if [[ -n "$_fk_low" ]]; then
                        module_issues+=("Feeds: CRITICAL: ${_fk_low//$'\n'/; }. The other feed addresses are NOT blocked. Next: nftban sync")
                        status=$HEALTH_CRITICAL
                    fi
                fi
            fi
        else
            _fa_reasons="[feeds_authority_unknown] the feed authority could not be decided (nftban-core feeds effective failed)"
        fi
        if [[ -n "$_fa_reasons" ]]; then
            local _fa_line
            while IFS= read -r _fa_line; do
                [[ -n "$_fa_line" ]] && module_issues+=("Feeds: $_fa_line")
            done <<<"$_fa_reasons"
            NFTBAN_HEALTH_WARNINGS+=("Feeds: ${_fa_reasons//$'\n'/; }")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    fi

    # Store results
    if [[ ${#module_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["modules"]="${module_issues[*]}"
        [[ $status -ge $HEALTH_ERROR ]] && NFTBAN_HEALTH_ERRORS+=("Module issues: ${module_issues[*]}")
    fi

    NFTBAN_HEALTH_RESULTS["modules"]=$status
    return $status
}

# =============================================================================
# GEOIP CHECKS
# =============================================================================

nftban_health_check_geoip() {
    # Check GeoIP system (v0.7.3 unified architecture)
    # - All GeoIP functionality in nftban-core (update, status, lookup)
    # Returns: 0=OK, 1=Warning, 2=Error

    local status=$HEALTH_OK
    local geoip_issues=()

    local nftban_core="${NFTBAN_LIB_DIR}/bin/nftban-core"

    # Check for ANY supported GeoIP database (DB-IP free or MaxMind)
    local db_path=""
    local geoip_dir="${NFTBAN_DATA_DIR}/geoip"
    for db_file in "dbip-country-lite.mmdb" "GeoLite2-City.mmdb" "GeoLite2-Country.mmdb"; do
        if [[ -f "${geoip_dir}/${db_file}" ]]; then
            db_path="${geoip_dir}/${db_file}"
            break
        fi
    done

    # Check nftban-core (REQUIRED CORE MODULE - handles country/feeds/geoip)
    if [[ ! -x "$nftban_core" ]]; then
        # Try fallback paths
        nftban_core=$(command -v nftban-core 2>/dev/null || echo "")
        if [[ -z "$nftban_core" ]]; then
            geoip_issues+=("nftban-core binary NOT FOUND - REQUIRED core module")
            geoip_issues+=("FIX: nftban-core must be installed and compiled (handles country/feeds/geoip)")
            status=$HEALTH_ERROR
            # Store and return immediately - no point checking database if core is missing
            NFTBAN_HEALTH_ISSUES["geoip"]="${geoip_issues[*]}"
            NFTBAN_HEALTH_ERRORS+=("nftban-core: ${geoip_issues[*]}")
            NFTBAN_HEALTH_RESULTS["geoip"]=$status
            return "$status"
        fi
    fi

    # Check database (nftban-core is installed, now check if GeoIP DB is downloaded)
    if [[ -z "$db_path" ]]; then
        geoip_issues+=("GeoIP database not downloaded")
        geoip_issues+=("FIX: Run 'nftban geoip update' to download database")
        status=$HEALTH_ERROR
    elif [[ ! -r "$db_path" ]]; then
        geoip_issues+=("Database not readable: $db_path")
        status=$HEALTH_WARNING
    else
        # Database exists - verify with nftban-core
        if [[ -n "$nftban_core" && -x "$nftban_core" ]]; then
            if ! "$nftban_core" geoip status >/dev/null 2>&1; then
                geoip_issues+=("Database verification failed")
                status=$HEALTH_WARNING
            else
                # Performance test
                local start_time end_time elapsed
                start_time=$(date +%s%N)
                if "$nftban_core" geoip lookup 8.8.8.8 >/dev/null 2>&1; then
                    end_time=$(date +%s%N)
                    elapsed=$(( (end_time - start_time) / 1000 ))

                    if (( elapsed > 10000 )); then
                        geoip_issues+=("Lookup performance degraded: ${elapsed}μs (expected <1000μs)")
                    fi
                else
                    geoip_issues+=("Lookup test failed")
                fi
            fi
        fi
    fi

    # Store results
    if [[ ${#geoip_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["geoip"]="${geoip_issues[*]}"
        if [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("nftban-core: ${geoip_issues[*]}")
        elif [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("nftban-core: ${geoip_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["geoip"]=$status
    return "$status"
}

# =============================================================================
# GEOBAN (COUNTRY BLOCKING) CHECK
# =============================================================================

nftban_health_check_geoban() {
    # Check GeoBan country blocking module
    # This is SEPARATE from GeoIP (database) - GeoBan is the country blocking feature
    # Returns: 0=OK (configured or not needed), 1=Warning, 2=Error

    local status=$HEALTH_OK
    local geoban_issues=()

    # v1.240 (BUG-GEOBAN-HEALTH-FOLLOWS-GEOIP-DB-NOT-COUNTRY-FILES): the selected countries are
    # the files the daemon loads, ${NFTBAN_CONFIG_DIR}/geoban.d/50-ban-<CC>.conf. This check
    # used to count "MODE=...block" lines in ${NFTBAN_DATA_DIR}/geoban/*.conf, which no writer
    # produces, so it never saw a configured country; and it judged GeoBan by the GeoIP lookup
    # database, which GeoBan blocking does not use (the GeoIP check reports that database).
    local geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d"
    local file cc

    if [[ -d "$geoban_dir" && ! ( -r "$geoban_dir" && -x "$geoban_dir" ) ]]; then
        geoban_issues+=("GeoBan country files not checked: $geoban_dir is not readable by $(id -un 2>/dev/null || echo this user) (FHS spec: root:nftban 0750; fix: nftban permissions enforce)")
        status=$HEALTH_WARNING
    elif [[ -d "$geoban_dir" ]]; then
        shopt -s nullglob 2>/dev/null || true
        for file in "$geoban_dir"/50-ban-*.conf; do
            cc="${file##*/50-ban-}"; cc="${cc%.conf}"
            if [[ ! -r "$file" ]]; then
                geoban_issues+=("$cc IPv4: country file unreadable ($file)")
                status=$HEALTH_WARNING
            elif ! grep -qE '^[[:space:]]*[0-9A-Fa-f:.]+(/[0-9]+)?([[:space:]]|$)' "$file" 2>/dev/null; then
                geoban_issues+=("$cc IPv4: country file has no prefix ($file); fix: nftban geoip refresh")
                status=$HEALTH_WARNING
            fi
        done
        shopt -u nullglob 2>/dev/null || true
    fi

    # Store results
    if [[ ${#geoban_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["geoban"]="${geoban_issues[*]}"
        if [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("geoban: ${geoban_issues[*]}")
        elif [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("geoban: ${geoban_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["geoban"]=$status
    return "$status"
}

# =============================================================================
# DATABASE CHECKS
# =============================================================================

nftban_health_check_databases() {
    # Check database files
    # Returns: 0=OK, 1=Warning, 2=Error

    local status=$HEALTH_OK
    local db_issues=()

    # Auto-detect GeoIP database from config
    local geoip_db=""
    local geoip_dir="${NFTBAN_DATA_DIR}/geoip"
    if [[ -n "${NFTBAN_GEOIP_DATABASE:-}" ]] && [[ -f "${NFTBAN_GEOIP_DATABASE}" ]]; then
        geoip_db="${NFTBAN_GEOIP_DATABASE}"
    else
        # IFS-safe split: strict.sh sets IFS=$'\n\t', so space-separated vars need explicit splitting
        local _geoip_dbs
        IFS=' ' read -ra _geoip_dbs <<< "${NFTBAN_GEOIP_DATABASES:-dbip-country-lite.mmdb GeoLite2-City.mmdb GeoLite2-Country.mmdb}"
        for db_file in "${_geoip_dbs[@]}"; do
            [[ -f "${geoip_dir}/${db_file}" ]] && geoip_db="${geoip_dir}/${db_file}" && break
        done
    fi

    if [[ -n "$geoip_db" ]] && [[ -f "$geoip_db" ]]; then
        # Check age (warn if >90 days old)
        local file_age days_old db_name
        # Use library function with graceful fallback
        if type -t nftban_file_age &>/dev/null; then
            file_age=$(nftban_file_age "$geoip_db")
        else
            file_age=$(( $(date +%s) - $(stat -c %Y "$geoip_db" 2>/dev/null || echo 0) ))
        fi
        days_old=$(( file_age / 86400 ))
        db_name=$(basename "$geoip_db")

        if (( days_old > 90 )); then
            db_issues+=("${db_name} is ${days_old} days old (consider updating)")
            status=$HEALTH_WARNING
        fi
    fi

    # Store results
    if [[ ${#db_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["databases"]="${db_issues[*]}"
        NFTBAN_HEALTH_WARNINGS+=("Database issues: ${db_issues[*]}")
    fi

    NFTBAN_HEALTH_RESULTS["databases"]=$status
    return "$status"
}

# =============================================================================
# RBL CHECK
# =============================================================================

nftban_health_check_rbl() {
    # Check RBL monitoring status (v1.0.24)
    # Returns: 0=OK, 1=WARNING, 2=ERROR
    # Checks: enabled status, last check time, blacklist status

    local status=$HEALTH_OK
    local rbl_issues=()

    # Load RBL configuration
    local rbl_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf"
    # v1.240 (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR): the writer's dir
    # (core/nftban_rbl.sh NFTBAN_RBL_CACHE_DIR, default /var/cache/nftban/rbl), as
    # `nftban health rbl` (cmd_health_analysis.sh) reads it. /var/log/nftban/rbl holds no result.
    local rbl_cache_dir="${NFTBAN_RBL_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}"

    # Check if RBL is enabled — v1.239: the shared module rule (module_authority.sh: main.conf <
    # main.conf.local < nftban.conf.local, nftban_bool_is_true); was main.conf only, exact "YES".
    local rbl_enabled="UNKNOWN" _rbl_rc=3
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    case "$_rbl_rc" in 0) rbl_enabled="YES" ;; 1) rbl_enabled="NO" ;; esac

    if [[ "$rbl_enabled" == "UNKNOWN" ]]; then
        # Unresolved (main.conf absent, a config file unreadable, authority not loadable): never OK.
        NFTBAN_HEALTH_RESULTS["rbl"]=$HEALTH_WARNING
        NFTBAN_HEALTH_ISSUES["rbl"]="RBL enabled state UNKNOWN (conf.d/rbl/main.conf missing or a config file unreadable)"
        return $HEALTH_WARNING
    fi

    if [[ "$rbl_enabled" != "YES" ]]; then
        rbl_issues+=("RBL monitoring disabled (optional)")
        # Not an error - just informational
        NFTBAN_HEALTH_RESULTS["rbl"]=$HEALTH_OK
        NFTBAN_HEALTH_ISSUES["rbl"]="RBL monitoring disabled (optional; advisory reputation monitoring, not blocking)"
        return $HEALTH_OK
    fi

    # v1.218.5 (§4.3): RBL is ENABLED but may have NO effective watch targets — that must surface as a
    # config advisory, not a silent effective-CLEAN. Determination is CONFIG-ONLY (no discovery run, no
    # DNSBL/network, no mail): auto-discovery supplies the server's own IPs at runtime, so only when it
    # is OFF do explicit targets (NFTBAN_RBL_CRITICAL_IPS or a non-empty watchlist file) matter.
    local _rbl_autodisc _rbl_critical _rbl_watchlist
    # grep fallbacks use `|| echo ""` so a no-match under `set -o pipefail` yields empty (never aborts
    # the function mid-body) — matching the line-316 idiom.
    _rbl_autodisc="${NFTBAN_RBL_AUTO_DISCOVER_IPS:-}"
    [[ -z "$_rbl_autodisc" && -f "$rbl_config" ]] && _rbl_autodisc=$(grep -E "^NFTBAN_RBL_AUTO_DISCOVER_IPS=" "$rbl_config" 2>/dev/null | cut -d'"' -f2 || echo "")
    _rbl_autodisc="${_rbl_autodisc:-YES}"
    _rbl_critical="${NFTBAN_RBL_CRITICAL_IPS:-}"
    [[ -z "$_rbl_critical" && -f "$rbl_config" ]] && _rbl_critical=$(grep -E "^NFTBAN_RBL_CRITICAL_IPS=" "$rbl_config" 2>/dev/null | cut -d'"' -f2 || echo "")
    _rbl_watchlist="${NFTBAN_RBL_WATCHLIST_FILE:-}"
    [[ -z "$_rbl_watchlist" && -f "$rbl_config" ]] && _rbl_watchlist=$(grep -E "^NFTBAN_RBL_WATCHLIST_FILE=" "$rbl_config" 2>/dev/null | cut -d'"' -f2 || echo "")
    local _rbl_watchlist_has=0
    [[ -n "$_rbl_watchlist" && -f "$_rbl_watchlist" ]] && grep -qvE '^[[:space:]]*(#|$)' "$_rbl_watchlist" 2>/dev/null && _rbl_watchlist_has=1
    if [[ "$_rbl_autodisc" != "YES" && -z "$_rbl_critical" && "$_rbl_watchlist_has" -eq 0 ]]; then
        rbl_issues+=("RBL enabled but no watch targets configured — nothing is being monitored (advisory reputation monitoring, not firewall blocking; set NFTBAN_RBL_CRITICAL_IPS, add a watchlist, or enable auto-discovery)")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
    fi

    # Check last check time
    local last_check_file="${rbl_cache_dir}/last_check"
    if [[ -f "$last_check_file" ]]; then
        local last_check last_check_epoch now_epoch hours_ago
        last_check=$(cat "$last_check_file" 2>/dev/null)
        # Use library functions with graceful fallback
        if type -t nftban_timestamp_to_unix &>/dev/null; then
            last_check_epoch=$(nftban_timestamp_to_unix "$last_check")
            [[ "$last_check_epoch" == "0" ]] && last_check_epoch=$(date -d "$last_check" +%s 2>/dev/null || echo 0)
        else
            last_check_epoch=$(date -d "$last_check" +%s 2>/dev/null || echo 0)
        fi
        if type -t nftban_timestamp_unix &>/dev/null; then
            now_epoch=$(nftban_timestamp_unix)
        else
            now_epoch=$(date +%s)
        fi
        hours_ago=$(( (now_epoch - last_check_epoch) / 3600 ))

        if [[ $hours_ago -gt 48 ]]; then
            rbl_issues+=("Last RBL check was ${hours_ago}h ago (stale)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    else
        # v1.240: RBL is ENABLED here (the disabled case returned above), so a missing
        # last_check means no check has completed: not measured, never "not configured"/OK.
        # (Same rule as `nftban health rbl`: enabled + Never = WARNING.)
        rbl_issues+=("RBL enabled but no completed check recorded (${last_check_file}) — reputation not measured")
        rbl_issues+=("  └─ Run: nftban rbl check   (timer log: journalctl -u nftban-rbl-check)")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
    fi

    # Check for blacklisted IPs in state file — show WHICH IP on WHICH RBL
    # v1.240: read the CURRENT status field of state.dat (IP=status|ts|prev_status|prev_ts).
    # state.json was grepped for '"listed"', which also matched '"previous_status": "listed"'
    # (a delisted IP raised ERROR). Degraded results are not clean: WARNING.
    local state_file="${rbl_cache_dir}/state.dat"
    if [[ -f "$state_file" ]]; then
        local degraded_n=0
        degraded_n=$(grep -c '=degraded|' "$state_file" 2>/dev/null || true)
        if [[ "${degraded_n:-0}" -gt 0 ]]; then
            rbl_issues+=("RBL result NOT fully verified for ${degraded_n} IP(s) (degraded: timeout/error/resolver-blocked)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
        local listed_ips=""
        listed_ips=$(awk -F'[=|]' '$2 == "listed" {print $1}' "$state_file" 2>/dev/null || true)
        if [[ -n "$listed_ips" ]]; then
            status=$HEALTH_ERROR
            if [[ -n "$listed_ips" ]]; then
                while IFS= read -r listed_ip; do
                    [[ -z "$listed_ip" ]] && continue
                    # Check cache file for which RBLs
                    local cache_file="${rbl_cache_dir}/${listed_ip}.cache"
                    local rbl_names=""
                    if [[ -f "$cache_file" ]]; then
                        rbl_names=$(grep "LISTED:" "$cache_file" 2>/dev/null | sed 's/.*LISTED: //' | head -3 | tr '\n' ', ' | sed 's/,$//')
                    fi
                    if [[ -n "$rbl_names" ]]; then
                        rbl_issues+=("BLACKLISTED: $listed_ip on $rbl_names")
                    else
                        rbl_issues+=("BLACKLISTED: $listed_ip (run 'nftban rbl check' for details)")
                    fi
                done <<< "$listed_ips"
            else
                rbl_issues+=("Server IP(s) currently BLACKLISTED on RBLs!")
            fi
            NFTBAN_HEALTH_ERRORS+=("RBL: Server IP blacklisted - run 'nftban rbl check' for details")
        fi
    fi

    # Check RBL timer status
    if systemctl is-enabled nftban-rbl-check.timer &>/dev/null; then
        if ! systemctl is-active nftban-rbl-check.timer &>/dev/null; then
            rbl_issues+=("RBL timer enabled but not active")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    else
        # v1.25.0: RBL timer is optional — disabled is INFO, not WARNING
        rbl_issues+=("RBL auto-check disabled (optional)")
        rbl_issues+=("  └─ Enable daily blacklist monitoring: nftban rbl enable")
        # Not a warning — user choice to not enable RBL timer
    fi

    # Store results
    NFTBAN_HEALTH_RESULTS["rbl"]=$status
    if [[ ${#rbl_issues[@]} -eq 0 ]]; then
        NFTBAN_HEALTH_ISSUES["rbl"]="RBL monitoring active, no blacklistings"
    else
        NFTBAN_HEALTH_ISSUES["rbl"]="${rbl_issues[*]}"
    fi

    return $status
}

# =============================================================================
# PORTSCAN PREFIX CHECK (Bug #24: Log prefix mismatch causes no detection logging)
# =============================================================================

nftban_health_check_portscan_prefix() {
    # Check if nftables portscan log prefix matches what the parser expects
    # Bug found: nftables uses "nftban: portscan: " but parser expects "NFTBAN_PORTSCAN:"
    # Returns: 0=OK, 1=Warning (mismatch found)

    local status=$HEALTH_OK
    local prefix_issues=()

    # Get the expected prefix from config
    local expected_prefix="${PORTSCAN_CLASSIC_LOG_PREFIX:-NFTBAN_PORTSCAN:}"

    # Get actual prefix from nftables ruleset
    local actual_prefix
    actual_prefix=$(nft list ruleset 2>/dev/null | grep -oP 'log prefix "\K[^"]*portscan[^"]*' | head -1 || echo "")

    if [[ -n "$actual_prefix" ]]; then
        # Check if they match (actual should contain expected or vice versa)
        if [[ "$actual_prefix" != *"$expected_prefix"* ]] && [[ "$expected_prefix" != *"$actual_prefix"* ]]; then
            # Normalize for comparison (strip spaces, lowercase)
            local norm_actual norm_expected
            norm_actual=$(echo "$actual_prefix" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
            norm_expected=$(echo "$expected_prefix" | tr -d ' ' | tr '[:upper:]' '[:lower:]')

            if [[ "$norm_actual" != "$norm_expected" ]]; then
                prefix_issues+=("Portscan log prefix MISMATCH:")
                prefix_issues+=("  nftables uses: '$actual_prefix'")
                prefix_issues+=("  parser expects: '$expected_prefix'")
                prefix_issues+=("FIX: Update /etc/nftban/conf.d/portscan/classic.conf PORTSCAN_CLASSIC_LOG_PREFIX")
                status=$HEALTH_WARNING
                NFTBAN_HEALTH_WARNINGS+=("Portscan prefix mismatch - detections not being logged")
            fi
        fi
    fi

    NFTBAN_HEALTH_RESULTS["portscan_prefix"]=$status
    [[ ${#prefix_issues[@]} -gt 0 ]] && NFTBAN_HEALTH_ISSUES["portscan_prefix"]="${prefix_issues[*]}"
    return $status
}

# =============================================================================
# BOTGUARD MODULE CHECK (v1.20.0)
# =============================================================================

nftban_health_check_botguard() {
    # Check HTTP Bot Guard module health
    # Validates: config exists, directories exist, permissions, crawler configs, daemon integration
    # Returns: 0=OK, 1=Warning, 2=Error
    # Auto-fix: Creates missing dirs with correct ownership

    local status=$HEALTH_OK
    local botguard_issues=()
    local auto_fixed=0

    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local botguard_conf="$config_dir/conf.d/botguard/main.conf"
    local allowed_conf="$config_dir/conf.d/botguard/allowed_crawlers.conf"
    local denied_conf="$config_dir/conf.d/botguard/denied_crawlers.conf"
    local botguard_data="${NFTBAN_DATA_DIR:-/var/lib/nftban}/botguard"
    local botguard_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/botguard"

    # Check config file
    if [[ ! -f "$botguard_conf" ]]; then
        botguard_issues+=("Config missing: $botguard_conf")
        status=$HEALTH_WARNING
    fi

    # Check crawler config files
    if [[ ! -f "$allowed_conf" ]]; then
        botguard_issues+=("Allowed crawlers config missing: $allowed_conf")
        status=$HEALTH_WARNING
    fi
    if [[ ! -f "$denied_conf" ]]; then
        botguard_issues+=("Denied crawlers config missing: $denied_conf")
        status=$HEALTH_WARNING
    fi

    # Check data directory (auto-fix if root)
    if [[ ! -d "$botguard_data" ]]; then
        if [[ $EUID -eq 0 ]]; then
            mkdir -p "$botguard_data" && chown nftban:nftban "$botguard_data" && chmod 750 "$botguard_data"
            botguard_issues+=("Data directory created (auto-fix): $botguard_data")
            ((auto_fixed++))
        else
            botguard_issues+=("Data directory missing: $botguard_data")
            botguard_issues+=("FIX: mkdir -p $botguard_data && chown nftban:nftban $botguard_data && chmod 750 $botguard_data")
            status=$HEALTH_WARNING
        fi
    else
        # Verify ownership
        local owner
        owner=$(stat -c '%U:%G' "$botguard_data" 2>/dev/null || echo "unknown")
        if [[ "$owner" != "nftban:nftban" ]]; then
            if [[ $EUID -eq 0 ]]; then
                chown nftban:nftban "$botguard_data" && chmod 750 "$botguard_data"
                botguard_issues+=("Data directory ownership fixed (auto-fix): $botguard_data")
                ((auto_fixed++))
            else
                botguard_issues+=("Data directory wrong ownership: $botguard_data (is $owner, expected nftban:nftban)")
                status=$HEALTH_WARNING
            fi
        fi
    fi

    # Check log directory (auto-fix if root)
    if [[ ! -d "$botguard_log" ]]; then
        if [[ $EUID -eq 0 ]]; then
            mkdir -p "$botguard_log" && chown nftban:nftban "$botguard_log" && chmod 750 "$botguard_log"
            botguard_issues+=("Log directory created (auto-fix): $botguard_log")
            ((auto_fixed++))
        else
            botguard_issues+=("Log directory missing: $botguard_log")
            botguard_issues+=("FIX: mkdir -p $botguard_log && chown nftban:nftban $botguard_log && chmod 750 $botguard_log")
            status=$HEALTH_WARNING
        fi
    else
        # Verify ownership
        local owner
        owner=$(stat -c '%U:%G' "$botguard_log" 2>/dev/null || echo "unknown")
        if [[ "$owner" != "nftban:nftban" ]]; then
            if [[ $EUID -eq 0 ]]; then
                chown nftban:nftban "$botguard_log" && chmod 750 "$botguard_log"
                botguard_issues+=("Log directory ownership fixed (auto-fix): $botguard_log")
                ((auto_fixed++))
            else
                botguard_issues+=("Log directory wrong ownership: $botguard_log (is $owner, expected nftban:nftban)")
                status=$HEALTH_WARNING
            fi
        fi
    fi

    # Check if enabled - verify sets exist when enabled
    local enabled="false"
    if [[ -f "$botguard_conf" ]]; then
        # v1.238 D1/D2: the shared module rule (module_authority.sh), same as the rebuild gate and the
        # daemon — was first-line of the .local, "true" only, no central file.
        if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
           || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
            nftban_module_effective_enabled botguard >/dev/null 2>&1 && enabled="true"
        fi
    fi

    if [[ "$enabled" == "true" ]]; then
        # Verify nft sets exist when module is enabled
        if ! nft list set ip nftban http_bot_suspect &>/dev/null 2>&1; then
            botguard_issues+=("Bot Guard enabled but http_bot_suspect set not found in nftables")
            botguard_issues+=("FIX: Restart nftband to create sets: systemctl restart nftband")
            status=$HEALTH_WARNING
        fi
        if ! nft list set ip6 nftban http_bot_suspect6 &>/dev/null 2>&1; then
            botguard_issues+=("Bot Guard enabled but http_bot_suspect6 (IPv6) set not found in nftables")
            botguard_issues+=("FIX: Restart nftband to create sets: systemctl restart nftband")
            status=$HEALTH_WARNING
        fi
    fi

    # Store results
    if [[ ${#botguard_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["botguard"]="${botguard_issues[*]}"
        if [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("botguard: ${botguard_issues[*]}")
        elif [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("botguard: ${botguard_issues[*]}")
        fi
    else
        if [[ "$enabled" == "true" ]]; then
            NFTBAN_HEALTH_ISSUES["botguard"]="HTTP Bot Guard enabled and healthy"
        else
            NFTBAN_HEALTH_ISSUES["botguard"]="HTTP Bot Guard installed (disabled)"
        fi
    fi

    NFTBAN_HEALTH_RESULTS["botguard"]=$status
    return "$status"
}

# =============================================================================
# BINARY INTEGRITY CHECK
# =============================================================================

nftban_health_check_binary_integrity() {
    # Validate Go binaries are real ELF files, not corrupted or dummy placeholders
    # Returns: 0=OK, 3=Critical (corrupted binary detected)

    local status=$HEALTH_OK
    local integrity_issues=()
    local binaries=(
        "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core"
        "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftband"
    )

    # Guard: 'file' command may not be installed on minimal systems
    if ! command -v file >/dev/null 2>&1; then
        NFTBAN_HEALTH_ISSUES["binary_integrity"]="Skipped ('file' command not installed)"
        return $HEALTH_OK
    fi

    for binary in "${binaries[@]}"; do
        if [[ -f "$binary" ]]; then
            local file_type
            file_type=$(file -b "$binary" 2>/dev/null)

            if [[ "$file_type" != *"ELF"* ]]; then
                integrity_issues+=("$binary is NOT a valid ELF binary (got: $file_type)")
                status=$HEALTH_CRITICAL
            elif [[ $(stat -c%s "$binary" 2>/dev/null) -lt 100000 ]]; then
                integrity_issues+=("$binary is suspiciously small (< 100KB)")
                status=$HEALTH_CRITICAL
            fi
        fi
    done

    # Store results
    if [[ ${#integrity_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["binary_integrity"]="${integrity_issues[*]}"
        NFTBAN_HEALTH_ERRORS+=("Binary integrity: ${integrity_issues[*]}")
    else
        NFTBAN_HEALTH_ISSUES["binary_integrity"]="All Go binaries are valid ELF executables"
    fi

    NFTBAN_HEALTH_RESULTS["binary_integrity"]=$status
    return $status
}

# =============================================================================
# TUNNEL SUSPICION CHECK
# =============================================================================

nftban_health_check_tunnel() {
    # Check tunnel suspicion module status (v1.30.0)
    # Returns: 0=OK, 1=WARNING, 2=ERROR
    # Advisory-only module — issues are informational only

    local status=$HEALTH_OK
    local tunnel_issues=()

    # Check if tunnel is enabled
    local tunnel_enabled="NO"
    local tunnel_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf"
    local tunnel_config_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf.local"
    if [[ -f "$tunnel_config_local" ]]; then
        tunnel_enabled=$(grep -E "^NFTBAN_TUNNEL_ENABLED=" "$tunnel_config_local" 2>/dev/null | cut -d'"' -f2 || echo "NO")
    fi
    [[ -z "$tunnel_enabled" || "$tunnel_enabled" == "NO" ]] && \
        [[ -f "$tunnel_config" ]] && \
        tunnel_enabled=$(grep -E "^NFTBAN_TUNNEL_ENABLED=" "$tunnel_config" 2>/dev/null | cut -d'"' -f2 || echo "NO")

    if [[ "$tunnel_enabled" != "YES" ]]; then
        NFTBAN_HEALTH_RESULTS["tunnel"]=$HEALTH_OK
        NFTBAN_HEALTH_ISSUES["tunnel"]="Tunnel suspicion monitoring disabled (optional)"
        return $HEALTH_OK
    fi

    # Check timer status
    if systemctl is-enabled nftban-tunnel.timer &>/dev/null; then
        if ! systemctl is-active nftban-tunnel.timer &>/dev/null; then
            tunnel_issues+=("Tunnel timer enabled but not active")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    else
        tunnel_issues+=("Tunnel enabled in config but timer not enabled")
        tunnel_issues+=("  FIX: nftban tunnel enable")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
    fi

    # Check state directory
    local state_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/tunnel"
    if [[ ! -d "$state_dir" ]]; then
        tunnel_issues+=("Tunnel state directory missing: $state_dir")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
    fi

    # Check for HIGH suspicion IPs
    local high_count=0
    if [[ -d "$state_dir" ]]; then
        for state_file in "${state_dir}"/*.state; do
            [[ ! -f "$state_file" ]] && continue
            local level
            level=$(head -1 "$state_file" 2>/dev/null | cut -d'|' -f3)
            [[ "$level" == "HIGH" ]] && high_count=$((high_count + 1))
        done
    fi

    if [[ $high_count -gt 0 ]]; then
        tunnel_issues+=("$high_count HIGH-suspicion DNS tunnel source(s) detected (advisory only)")
        tunnel_issues+=("  Review: nftban tunnel top")
        # Not a health error — advisory only, never bans
    fi

    # Store results
    NFTBAN_HEALTH_RESULTS["tunnel"]=$status
    if [[ ${#tunnel_issues[@]} -eq 0 ]]; then
        NFTBAN_HEALTH_ISSUES["tunnel"]="Tunnel monitoring active, no issues"
    else
        NFTBAN_HEALTH_ISSUES["tunnel"]="${tunnel_issues[*]}"
        if [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("tunnel: ${tunnel_issues[*]}")
        fi
    fi

    return $status
}

# Export functions
# A2b: communication (central-comms) health — CONSUME A2a delivery-truth. Reads state only
# (recipient/transport + spool + last-failure); sends nothing. CLEAN when alerting is not
# configured OR recipient+transport are valid; WARN on enabled-but-unusable / backlog /
# unresolved last-failure; ERROR only for a very old spool backlog. Does not harden the
# overall contract — advisory/offline mail never becomes a false critical.
nftban_health_check_communication() {
    local status=$HEALTH_OK
    local issues=()
    local spool_warn_depth="${NFTBAN_MAIL_SPOOL_WARN_DEPTH:-1}"
    local spool_oldest_error="${NFTBAN_MAIL_SPOOL_OLDEST_ERROR_S:-86400}"
    local lastfail_warn_age="${NFTBAN_MAIL_LASTFAIL_WARN_S:-86400}"

    if ! declare -F nftban_mail_resolve_recipient >/dev/null 2>&1 && [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh" 2>/dev/null || true
    fi

    local recipient=""
    declare -F nftban_mail_resolve_recipient >/dev/null 2>&1 && \
        recipient="$(nftban_mail_resolve_recipient "" 2>/dev/null || echo "")"

    local transport="none"
    # Passive: health never runs a transport probe (v1.235; `sendmail -bv` queues mail).
    declare -F nftban_mail_detect_mta >/dev/null 2>&1 && transport="$(nftban_mail_detect_mta --passive 2>/dev/null || echo none)"

    # v1.218.1 policy: missing comms config is only WARN when an alert PRODUCER is enabled
    # (a path that generates outbound notifications). Otherwise it is INFO/NOT CONFIGURED —
    # declared, never a false critical, and never fails firewall/security posture.
    local producers=()
    # auto-reports is an EMAIL producer only when scheduled reports are actually configured to be
    # EMAILED. The canonical signal is STATS_EMAIL_ENABLED truthy (conf.d/stats.conf, or the
    # environment) — that is exactly what the default `nftban report run` timer checks before
    # emailing (cmd_report.sh:984, with NO --email flag), and STATS_EMAIL_RECIPIENTS is the report's
    # own recipient. Disk-only reports (STATS_EMAIL_ENABLED false/unset) never produce a
    # Communication WARN. (Supersedes the v1.218.2 NFTBAN_MAIL_REPORT_RECIPIENT / timer-`--email`
    # gate, which keyed on signals the scheduled report path does not use — NFTBAN_MAIL_REPORT_RECIPIENT
    # is only a fallback for the on-demand `module/fhs/port` report emails, not a standing producer.)
    local _stats_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/stats.conf" _stats_email_on=0 _report_rcpt=""
    if [[ -f "$_stats_conf" ]]; then
        grep -qiE '^[[:space:]]*STATS_EMAIL_ENABLED="?(yes|true|1|on)"?[[:space:]]*$' "$_stats_conf" 2>/dev/null && _stats_email_on=1
        _report_rcpt=$(grep -E '^[[:space:]]*STATS_EMAIL_RECIPIENTS=' "$_stats_conf" 2>/dev/null | head -n1 \
            | sed -E 's/^[[:space:]]*STATS_EMAIL_RECIPIENTS=//; s/^"//; s/"$//')
    fi
    local _se="${STATS_EMAIL_ENABLED:-}"; [[ "${_se,,}" =~ ^(yes|true|1|on)$ ]] && _stats_email_on=1
    [[ -n "${STATS_EMAIL_RECIPIENTS:-}" ]] && _report_rcpt="${STATS_EMAIL_RECIPIENTS}"
    [[ "$_stats_email_on" -eq 1 ]] && producers+=("auto-reports")
    # rbl-alerts and tunnel-alerts have their OWN recipient (with a general fallback), just like
    # auto-reports — RBL delivers to NFTBAN_RBL_ALERT_EMAIL (else general — nftban_rbl.sh:1303),
    # tunnel delivers to NFTBAN_TUNNEL_ALERT_EMAIL/NFTBAN_ALERT_EMAIL (else general). Capture each so
    # the deliverability check credits the producer's own recipient (no false MISSING_RECIPIENT when
    # only the producer-specific recipient is set).
    local _rbl_on=0 _rbl_rcpt="" _tunnel_on=0 _tunnel_rcpt="" _mail_on=0
    local _rbl_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf"
    # v1.239: RBL enabled through the shared module rule (module_authority.sh), not a main.conf grep.
    # UNKNOWN (rc>=2) does not count as an enabled producer.
    if { declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
         || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; } \
       && nftban_module_effective_enabled rbl >/dev/null 2>&1; then
        _rbl_on=1; producers+=("rbl-alerts")
        _rbl_rcpt="${NFTBAN_RBL_ALERT_EMAIL:-}"
        [[ -z "$_rbl_rcpt" ]] && _rbl_rcpt=$(grep -E '^[[:space:]]*NFTBAN_RBL_ALERT_EMAIL=' "$_rbl_conf" 2>/dev/null | head -n1 \
            | sed -E 's/^[[:space:]]*NFTBAN_RBL_ALERT_EMAIL=//; s/^"//; s/"$//')
    fi
    if [[ -n "${NFTBAN_TUNNEL_ALERT_EMAIL:-}${NFTBAN_ALERT_EMAIL:-}" ]]; then
        _tunnel_on=1; producers+=("tunnel-alerts"); _tunnel_rcpt="${NFTBAN_TUNNEL_ALERT_EMAIL:-${NFTBAN_ALERT_EMAIL:-}}"
    fi
    # v1.240: mail.conf < mail.conf.local through the shared reader (was a literal `MAIL_ENABLED=true`
    # grep of mail.conf, which never matched the shipped/written NFTBAN_MAIL_ENABLED="YES").
    if { declare -F nftban_mail_enabled_effective >/dev/null 2>&1 \
         || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; } \
       && nftban_mail_enabled_effective; then
        _mail_on=1; producers+=("mail-enabled")
    fi
    local producer_enabled=0; [[ ${#producers[@]} -gt 0 ]] && producer_enabled=1

    # Per-producer deliverability — a producer WARNs when IT SPECIFICALLY cannot deliver, judged by
    # its OWN recipient (with the general NFTBAN_MAIL_RECIPIENT as a shared fallback). A producer's
    # own recipient satisfies ONLY that producer (no cross-masking: a stray RBL/tunnel/report recipient
    # never makes another producer deliverable). Transport-none is undeliverable for any producer.
    local _undeliverable=0 _why=""
    # auto-reports: delivers ONLY to STATS_EMAIL_RECIPIENTS (cmd_report.sh:984 has NO general fallback);
    # enabled with no report recipient is a misconfiguration (nothing sends).
    if [[ "$_stats_email_on" -eq 1 ]]; then
        if [[ -z "$_report_rcpt" ]]; then
            _undeliverable=1; _why="COMMUNICATION_CONFIG_MISSING_RECIPIENT: email reports enabled but no recipient configured"
        elif [[ "$transport" == "none" ]]; then
            _undeliverable=1; _why="COMMUNICATION_TRANSPORT_UNAVAILABLE: no usable mail transport"
        fi
    fi
    # rbl-alerts: own recipient NFTBAN_RBL_ALERT_EMAIL, else general.
    if [[ "$_undeliverable" -eq 0 && "$_rbl_on" -eq 1 ]]; then
        if [[ -z "$_rbl_rcpt" && -z "$recipient" ]]; then
            _undeliverable=1; _why="COMMUNICATION_CONFIG_MISSING_RECIPIENT: no recipient resolves"
        elif [[ "$transport" == "none" ]]; then
            _undeliverable=1; _why="COMMUNICATION_TRANSPORT_UNAVAILABLE: no usable mail transport"
        fi
    fi
    # tunnel-alerts: own recipient NFTBAN_TUNNEL_ALERT_EMAIL/NFTBAN_ALERT_EMAIL, else general.
    if [[ "$_undeliverable" -eq 0 && "$_tunnel_on" -eq 1 ]]; then
        if [[ -z "$_tunnel_rcpt" && -z "$recipient" ]]; then
            _undeliverable=1; _why="COMMUNICATION_CONFIG_MISSING_RECIPIENT: no recipient resolves"
        elif [[ "$transport" == "none" ]]; then
            _undeliverable=1; _why="COMMUNICATION_TRANSPORT_UNAVAILABLE: no usable mail transport"
        fi
    fi
    # mail-enabled: no own recipient — delivers via the general NFTBAN_MAIL_RECIPIENT only.
    if [[ "$_undeliverable" -eq 0 && "$_mail_on" -eq 1 ]]; then
        if [[ -z "$recipient" ]]; then
            _undeliverable=1; _why="COMMUNICATION_CONFIG_MISSING_RECIPIENT: no recipient resolves"
        elif [[ "$transport" == "none" ]]; then
            _undeliverable=1; _why="COMMUNICATION_TRANSPORT_UNAVAILABLE: no usable mail transport"
        fi
    fi
    # Is the general comms path configured at all? (drives the INFO/NOT-CONFIGURED terminal.)
    local _config_unusable=0
    [[ -z "$recipient" || "$transport" == "none" ]] && _config_unusable=1

    local spool_dir="${NFTBAN_MAIL_SPOOL_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/mailspool}"
    local depth=0 oldest_age=0
    if [[ -d "$spool_dir" ]]; then
        depth=$(find "$spool_dir" -mindepth 2 -maxdepth 2 -name "meta.sh" -type f 2>/dev/null | wc -l)
        local _m; _m=$(find "$spool_dir" -mindepth 2 -maxdepth 2 -name "meta.sh" -type f -printf '%T@\n' 2>/dev/null | sort -rn | tail -n1)
        [[ -n "$_m" ]] && oldest_age=$(( $(date +%s) - ${_m%.*} ))
    fi
    if [[ "${depth:-0}" -ge "$spool_warn_depth" && "${depth:-0}" -gt 0 ]]; then
        issues+=("COMMUNICATION_SPOOL_BACKLOG: ${depth} spooled, oldest ${oldest_age}s")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        [[ "$oldest_age" -ge "$spool_oldest_error" ]] && status=$HEALTH_ERROR
    fi

    local counters="${NFTBAN_DATA_DIR:-/var/lib/nftban}/metrics/counters"
    local lf_ts ls_ts
    lf_ts=$(cat "${counters}/mail_last_failure_ts" 2>/dev/null || echo 0)
    ls_ts=$(cat "${counters}/mail_last_success_ts" 2>/dev/null || echo 0)
    nftban_uint_vars lf_ts ls_ts
    if [[ "${lf_ts:-0}" -gt 0 && "${lf_ts:-0}" -ge "${ls_ts:-0}" ]]; then
        local age=$(( $(date +%s) - lf_ts ))
        if [[ "$age" -le "$lastfail_warn_age" ]]; then
            issues+=("COMMUNICATION_LAST_SEND_FAILED: last send failed ${age}s ago (unresolved)")
            issues+=("COMMUNICATION_SEND_FAILURE: see delivery log")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    fi

    # Producer-aware verdict. A degraded/backlogged delivery state (spool / last-failure, gathered
    # above) is always WARN/ERROR. Any enabled producer that cannot deliver (reason computed above)
    # is WARN. If nothing needs email and the general comms path is not configured — and there is no
    # other delivery evidence — declare INFO/NOT CONFIGURED (severity OK, but named — not silent).
    if [[ "$_undeliverable" -eq 1 ]]; then
        issues+=("${_why} (alert producers enabled: ${producers[*]})")
        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
    elif [[ "$producer_enabled" -eq 0 && "$_config_unusable" -eq 1 && ${#issues[@]} -eq 0 ]]; then
        NFTBAN_HEALTH_RESULTS["communication"]=$HEALTH_OK
        NFTBAN_HEALTH_ISSUES["communication"]="NOT CONFIGURED — no outbound alert transport configured; no enabled alert producer currently requires it"
        return $HEALTH_OK
    fi

    NFTBAN_HEALTH_RESULTS["communication"]=$status
    if [[ ${#issues[@]} -gt 0 ]]; then
        local _joined; printf -v _joined '%s; ' "${issues[@]}"; _joined="${_joined%; }"
        NFTBAN_HEALTH_ISSUES["communication"]="$_joined"
        [[ $status -eq $HEALTH_ERROR ]] && NFTBAN_HEALTH_ERRORS+=("Communication: ${issues[0]}")
    else
        NFTBAN_HEALTH_ISSUES["communication"]="Communication OK (recipient + transport valid)"
    fi
    return $status
}

# v1.218.1: evaluate the communication component for the LIVE health render. The
# `nftban health check` four-axis table is validator-JSON-driven and does not include
# central-comms; this runs the A2b shell check and returns, via namerefs, a severity code
# (0=CLEAN,1=WARN,2=ERROR) and a named "Communication: STATE (reason)" display line so the
# check surfaces as a named operator-visible component AND can raise the readiness verdict.
# Reason is the COMMUNICATION_* issue text (no secrets, no recipient). Shell-only.
_health_eval_communication_component() {
    local -n _out_code="$1" _out_line="$2" _out_reason="$3"
    if ! declare -F nftban_health_check_communication >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health.sh" ]] && \
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health.sh" 2>/dev/null || true
        # shellcheck source=/dev/null
        [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" ]] && \
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" 2>/dev/null || true
    fi
    declare -p NFTBAN_HEALTH_RESULTS >/dev/null 2>&1 || declare -gA NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES
    declare -p NFTBAN_HEALTH_ERRORS  >/dev/null 2>&1 || declare -ga NFTBAN_HEALTH_ERRORS
    : "${HEALTH_OK:=0}" "${HEALTH_WARNING:=1}" "${HEALTH_ERROR:=2}"
    declare -F nftban_health_check_communication >/dev/null 2>&1 && \
        nftban_health_check_communication >/dev/null 2>&1 || true
    local _res="${NFTBAN_HEALTH_RESULTS[communication]:-}" _reason="${NFTBAN_HEALTH_ISSUES[communication]:-}" _state
    case "$_res" in
        0)   if [[ "$_reason" == *"NOT CONFIGURED"* ]]; then _state="INFO"; else _state="CLEAN"; fi ;;
        1)   _state="WARN"  ;;
        2|3) _state="ERROR" ;;
        *)   _state="UNKNOWN"; _res=0 ;;
    esac
    _out_code="$_res"
    _out_reason="$_reason"
    if [[ -n "$_reason" && "$_state" != "CLEAN" ]]; then
        _out_line=$(printf "  %-20s %s  (%s)" "Communication:" "$_state" "$_reason")
    else
        _out_line=$(printf "  %-20s %s" "Communication:" "$_state")
    fi
    # New-user remediation UX: every WARN/ERROR must give an immediate fix + verify path; an
    # INFO state (no producer needs email) states an explicit no-action-required outcome. Wording
    # only — no recipient/secret is ever printed.
    local _rl
    case "$_state" in
        WARN|ERROR)
            if [[ "$_reason" == *"MISSING_RECIPIENT"* || "$_reason" == *"TRANSPORT_UNAVAILABLE"* ]]; then
                _rl=$(printf "  %-20s %s" "" "Impact: alert notifications are generated but cannot be delivered.")
                _out_line+=$'\n'"$_rl"
                _rl=$(printf "  %-20s %s" "" "Fix:    nftban mail setup <your-email>")
                _out_line+=$'\n'"$_rl"
                _rl=$(printf "  %-20s %s" "" "Verify: nftban mail test   then   nftban health")
                _out_line+=$'\n'"$_rl"
                if [[ "$_reason" == *"TRANSPORT_UNAVAILABLE"* ]]; then
                    _rl=$(printf "  %-20s %s" "" "Note:   no local mail transport — 'mail setup' can use SMTP (curl); no local MTA required.")
                    _out_line+=$'\n'"$_rl"
                fi
            fi
            ;;
        INFO)
            _rl=$(printf "  %-20s %s" "" "(no action required — no enabled alert producer needs email delivery)")
            _out_line+=$'\n'"$_rl"
            ;;
    esac
}

# =============================================================================
# HTTP EXPLOIT SCANNER (BotScan) — cheap-read health (v1.219.0)
# =============================================================================
# CHEAP-READ ONLY: config source, systemctl timer, stat spool dir, jq runstate.json.
# MUST NOT scan/read access-log CONTENT synchronously (log-read-at-init blow-up guard:
# v1.187.1 cycle-timeout, v1.209.3 spool-OOM). BotScan can ban via blacklist_manual_*
# independently of BotGuard. Go four-axis module (frozen ModulesJSON) deferred to v1.220+;
# consumer hand-off truth now wired (v1.219.0 PR-B botscan_consumer_status.json).
_nftban_health_botscan_facts() {
    # Emits: enabled|mode|timer|health_state|last_ago|bans|spool_state  (all cheap)
    local cfgdir="${NFTBAN_CONFIG_DIR:-/etc/nftban}" conf
    conf="$cfgdir/conf.d/botscan/main.conf"
    local enabled="false" mode="both"
    if [[ -f "$conf" ]]; then
        enabled=$(grep -m1 '^BOTSCAN_ENABLED=' "$conf" 2>/dev/null | cut -d= -f2- | tr -d '"' || echo false)
        local lconf="$conf.local" le
        if [[ -f "$lconf" ]]; then
            # v1.235 H1 — a .local that does not set the key is the normal case (our own
            # containment wrote one holding only BOTSCAN_404_TRACKING=false). grep's
            # no-match exit 1 under pipefail failed the assignment, errexit killed the
            # process substitution the callers read from, and BotScan rendered DISABLED
            # with empty fields. No match = keep the main.conf value, as above.
            le=$(grep -m1 '^BOTSCAN_ENABLED=' "$lconf" 2>/dev/null | cut -d= -f2- | tr -d '"' || true); [[ -n "$le" ]] && enabled="$le"
        fi
    fi
    # v1.239 (BUG-BOTSCAN-CENTRAL-ACTION-MODE-NOT-READ-BY-SCANNER): the action mode from THE
    # reader the scanner uses (main.conf < .local < central nftban.conf.local). The facts field
    # is alert|ban|both, "invalid" (the scanner refuses to ban) or UNKNOWN (reader not loadable).
    local _bsr=""
    if declare -F nftban_botscan_action_mode_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _bsr="$(nftban_botscan_action_mode_resolve)" || _bsr=""
    fi
    mode="${_bsr%%$'\t'*}"; [[ -n "$mode" ]] || mode="UNKNOWN"
    local timer="inactive"
    systemctl is-active nftban-botscan.timer &>/dev/null && timer="active"
    local rs="${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json"
    local hs="UNKNOWN" last="-" bans="-"
    if [[ -r "$rs" ]] && command -v jq &>/dev/null; then
        # v1.235 H1 — same failure class: jq exits non-zero on a truncated or
        # malformed file, which must not abort the facts line either.
        hs=$(jq -r '.health_state//"UNKNOWN"' "$rs" 2>/dev/null) || hs="UNKNOWN"
        local lt; lt=$(jq -r '.last_run_ts//0' "$rs" 2>/dev/null) || lt=0
        [[ "$lt" =~ ^[0-9]+$ && "$lt" -gt 0 ]] && last="$(( $(date +%s) - lt ))s"
        bans=$(jq -r '.bans_emitted_total//0' "$rs" 2>/dev/null) || bans="-"
    fi
    local spool="${BOTSCAN_SPOOL_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool}" spool_state="absent"
    [[ -d "$spool" ]] && { spool_state="present"; [[ -r "$spool" ]] || spool_state="present/UNREADABLE"; }
    # v1.231.0 P0-C (G-07) — SPOOL BACKPRESSURE REACHES THE HEALTH VERDICT.
    # cli/sbin/nftban-botscan-collector writes this record EVERY cycle (through
    # $SPOOL_STATUS_FILE, which is why a literal-filename grep finds no writer) and
    # sets backpressure=1 exactly when the spool total exceeds its cap, refusing to
    # append for that cycle. Until now only cmd_health_analysis.sh:619 opened it,
    # and only for its own return code: `nftban health` never saw a latched spool.
    # This is a cheap keyed read of one small file — it does NOT violate the
    # CHEAP-READ contract at the top of this section (no access-log content).
    local _ss="${BOTSCAN_SPOOL_STATUS_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool.status}"
    if [[ -r "$_ss" ]]; then
        local _sk _sv _sbp=0 _spct=0
        while IFS='=' read -r _sk _sv; do case "$_sk" in
            backpressure) _sbp="$_sv" ;; cap_pct) _spct="$_sv" ;;
        esac; done < "$_ss"
        [[ "${_sbp:-0}" == "1" ]] && spool_state="${spool_state}/BACKPRESSURED@${_spct:-0}%"
    fi
    # v1.219.0 PR-B — consumer hand-off truth from the daemon status snapshot (cheap jq read).
    # handoff=UNKNOWN when the daemon hasn't written it yet (honest, never assumed-healthy).
    local cs="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/botscan_consumer_status.json"
    local handoff="UNKNOWN" stale="UNKNOWN"
    if [[ -r "$cs" ]] && command -v jq &>/dev/null; then
        handoff=$(jq -r '.batch_handoff_errors//0' "$cs" 2>/dev/null) || handoff="UNKNOWN"
        stale=$(jq -r '.batch_consumer_stale_backlog//false' "$cs" 2>/dev/null) || stale="UNKNOWN"
    fi
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$enabled" "$mode" "$timer" "$hs" "$last" "$bans" "$spool_state" "$handoff" "$stale"
}

# =============================================================================
# v1.231.0 P0-C (G-01) — RUN-AGE STALENESS. THRESHOLD DERIVED, NOT HARDCODED.
# =============================================================================
# _nftban_health_botscan_facts MEASURES the run age (the last= field) and, before
# this block, nothing consulted it: an ancient last_run_ts rendered healthy. The
# threshold below is expressed as N MISSED EXECUTION CYCLES, reading the
# configured cadence where one exists and falling back to the timer's documented
# cadence — never a literal age:
#
#   configured  HTTP_BOT_BOTSCAN_INTERVAL in conf.d/botguard/main.conf[.local],
#               same key and same local-overrides-main precedence the botguard
#               CLI uses (cmd_botguard.sh:610, default 600)
#   scheduled   install/systemd/nftban-botscan.timer — OnUnitActiveSec=10min,
#               i.e. the same 600s, which is the fallback when nothing is set
#
# N = 6 (one hour at the default cadence). The worst LEGITIMATE gap between two
# runs is OnUnitActiveSec(600) + RandomizedDelaySec(120) + AccuracySec(30) = 750s,
# all three declared in that timer unit, so six cycles is ~4.8x the documented
# scheduling-jitter envelope: normal variance can never trip it, and the unit's
# Persistent=true absorbs a short reboot or maintenance window. What it buys is a
# BOUND: a stalled scanner is visible within an hour instead of never.
#
# ⛔ THE 30-DAY REPRODUCER IS A WITNESS, NOT THE THRESHOLD. It demonstrated that
#    the age was discarded entirely; it says nothing about where the boundary
#    belongs. The boundary belongs to the cadence authority, and moves with it.
_NFTBAN_BOTSCAN_STALE_CYCLES=6
_NFTBAN_BOTSCAN_CADENCE_FALLBACK_SEC=600   # nftban-botscan.timer OnUnitActiveSec=10min

_nftban_health_botscan_stale_threshold() {
    local cfgdir="${NFTBAN_CONFIG_DIR:-/etc/nftban}" v="" f
    for f in "$cfgdir/conf.d/botguard/main.conf.local" "$cfgdir/conf.d/botguard/main.conf"; do
        [[ -n "$v" || ! -r "$f" ]] && continue
        v=$(grep -m1 '^HTTP_BOT_BOTSCAN_INTERVAL=' "$f" 2>/dev/null | cut -d= -f2- | tr -d '"') || v=""
    done
    [[ "$v" =~ ^[0-9]+$ && "$v" -gt 0 ]] || v="$_NFTBAN_BOTSCAN_CADENCE_FALLBACK_SEC"
    printf '%s' "$(( v * _NFTBAN_BOTSCAN_STALE_CYCLES ))"
}

# Classify the facts layer's `last` field ("-" or "<N>s") against that threshold.
# Emits three space-separated tokens: "<FRESH|STALE|UNKNOWN> <age_sec> <threshold_sec>".
# UNKNOWN means the run-state carried no usable last_run_ts — an unmeasured axis,
# which clause 3 forbids collapsing to OK just as firmly as a stale one.
_nftban_health_botscan_run_staleness() {
    local last="${1:--}" thr age
    thr="$(_nftban_health_botscan_stale_threshold)"
    if [[ ! "$last" =~ ^[0-9]+s$ ]]; then printf 'UNKNOWN 0 %s' "$thr"; return 0; fi
    age="${last%s}"
    if [[ "$age" -gt "$thr" ]]; then printf 'STALE %s %s' "$age" "$thr"
    else printf 'FRESH %s %s' "$age" "$thr"; fi
    return 0
}

# Human age, following the RBL staleness convention in this file
# ("Last RBL check was ${hours_ago}h ago (stale)").
_nftban_health_botscan_age_human() {
    local age="${1:-0}"
    [[ "$age" =~ ^[0-9]+$ ]] || { printf 'unknown'; return 0; }
    if (( age >= 3600 )); then printf '%sh' "$(( age / 3600 ))"; else printf '%ss' "$age"; fi
}

# =============================================================================
# v1.235 H1 — A FAILED COLLECTION IS VISIBLE, NEVER A VERDICT.
# =============================================================================
# Both callers used to read the facts through `IFS='|' read ... < <(facts)`. A
# process substitution's exit status is lost: when the collector died (v1.234.0,
# dns4: errexit on a grep no-match), `read` saw an empty line, every field was
# empty, and the renderer printed "DISABLED (not scanning; no bans)" with empty
# `key=` fields for an ENABLED scanner. Absence of facts was rendered as a fact.
#
# This reads the line so the caller sees the failure (rc and shape), and gives
# both callers one contract:
#   rc 0  _NFTBAN_BOTSCAN_FACTS holds exactly 9 '|' fields, enabled in {true,false}
#   rc 1  _NFTBAN_BOTSCAN_FACTS_ERR says why; the caller renders UNKNOWN
_nftban_health_botscan_collect() {
    _NFTBAN_BOTSCAN_FACTS=""
    _NFTBAN_BOTSCAN_FACTS_ERR=""
    local line="" rc=0 seps
    line=$(_nftban_health_botscan_facts) || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        _NFTBAN_BOTSCAN_FACTS_ERR="collector exited rc=${rc}"
        return 1
    fi
    seps="${line//[^|]/}"
    if [[ -z "$line" || "$line" == *$'\n'* || "${#seps}" -ne 8 ]]; then
        _NFTBAN_BOTSCAN_FACTS_ERR="malformed facts line ($(( ${#seps} + 1 )) fields, want 9)"
        return 1
    fi
    case "${line%%|*}" in
        true|false) ;;
        *) _NFTBAN_BOTSCAN_FACTS_ERR="malformed facts line (enabled='${line%%|*}', want true|false)"
           return 1 ;;
    esac
    _NFTBAN_BOTSCAN_FACTS="$line"
    return 0
}

# v1.241 UX-12: what makes the program expect web access logs on this host: a web server or a
# panel (the detection of 'nftban botscan logs'), or log paths set by the operator. Prints the
# reason; empty = none. If the detection cannot be loaded, logs are expected (never "no web server").
_nftban_health_botscan_web_expected() {
    local s="" p="" f v
    if ! declare -F nftban_http_detect_stack >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_http_logs.sh" 2>/dev/null || true
    fi
    declare -F nftban_http_detect_stack >/dev/null 2>&1 || { printf 'web server detection not available'; return 0; }
    s=$(nftban_http_detect_stack 2>/dev/null) || s=""
    p=$(nftban_http_detect_panel 2>/dev/null) || p=""
    if [[ -n "$s" ]]; then printf 'web server found: %s' "$s"; return 0; fi
    if [[ -n "$p" ]]; then printf 'control panel found: %s' "$p"; return 0; fi
    for f in "${NFTBAN_CONFIG_DIR:-/etc/nftban}"/conf.d/botscan/main.conf{,.local} "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"; do
        [[ -r "$f" ]] || continue
        v=$(grep -E '^[[:space:]]*BOTSCAN_LOG_PATHS=' "$f" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d "\"' ") || v=""
        [[ -n "$v" ]] && { printf 'BOTSCAN_LOG_PATHS is set in %s' "$f"; return 0; }
    done
    return 0
}

# v1.241 UX-12 (owner: action is needed when an ENABLED BotScan is MALFUNCTIONING). Two states of
# an enabled BotScan with an active timer are neither OK nor a malfunction:
#   - no web access log, on a host where the program finds no web server;
#   - no scan yet since the timer started (install, enable, boot). Bounded by the threshold of the
#     stale check, counted from the timer's own activation time. A failed scan unit is not neutral.
# Args: health_state timer last. Return 0 and print the state; 1 = not one of these states.
_nftban_health_botscan_neutral() {
    local hs="$1" timer="$2" last="$3" run since up age st
    [[ "$timer" == "active" ]] || return 1
    IFS=' ' read -r run _ _ < <(_nftban_health_botscan_run_staleness "$last")
    if [[ "$hs" == NO_INPUT_* && "$run" == "FRESH" ]]; then
        [[ -z "$(_nftban_health_botscan_web_expected)" ]] || return 1
        printf 'no web server and no web access log found on this host — nothing to scan (%s)' "$hs"
        return 0
    fi
    if [[ "$hs" == "DISABLED_BY_CONFIG" && "$run" == "FRESH" ]]; then
        printf 'not measured yet — BotScan was turned on after the last timer run; the next run scans'
        return 0
    fi
    if [[ "$hs" == "UNKNOWN" ]]; then
        [[ ! -e "${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json" ]] || return 1
    elif [[ "$run" != "STALE" || "$hs" == ERROR_* ]]; then
        return 1
    fi
    systemctl is-failed --quiet nftban-botscan.service 2>/dev/null && return 1
    since=$(systemctl show nftban-botscan.timer -p ActiveEnterTimestampMonotonic --value 2>/dev/null) || since=""
    [[ "$since" =~ ^[0-9]+$ ]] && (( since > 0 )) || return 1
    IFS=' .' read -r up _ < "${NFTBAN_PROC_UPTIME:-/proc/uptime}" 2>/dev/null || return 1
    [[ "$up" =~ ^[0-9]+$ ]] || return 1
    age=$(( up - since / 1000000 )); (( age >= 0 )) || age=0
    # The last scan must be older than this activation; otherwise the timer ran and stopped scanning.
    if [[ "$hs" != "UNKNOWN" ]] && (( ${last%s} < age )); then return 1; fi
    IFS=' ' read -r st _ _ < <(_nftban_health_botscan_run_staleness "${age}s")
    [[ "$st" == "FRESH" ]] || return 1
    printf 'not measured yet — first scan pending, timer started %s ago' "$(_nftban_health_botscan_age_human "$age")"
}

# v1.239 — the operator-facing text for an action mode that does not authorize bans because it
# is not a valid value (names file and value) or could not be resolved at all.
_nftban_health_botscan_mode_error() {
    local r="" _m="" _v="" _s="" _st=""
    if declare -F nftban_botscan_action_mode_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        r="$(nftban_botscan_action_mode_resolve)" || r=""
    fi
    if [[ -z "$r" ]]; then
        printf '%s' "action mode UNKNOWN (lib/module_authority.sh not loadable) — cannot tell whether BotScan bans"
        return 0
    fi
    IFS=$'\t' read -r _m _v _s _st <<<"$r" || true
    if [[ "$_st" == "unreadable" ]]; then
        printf 'BotScan enforcement paused: the scanner cannot read %s. Check that file'"'"'s permissions. Existing bans remain active.' "$_s"
        return 0
    fi
    printf 'CONFIG ERROR: invalid BOTSCAN_ACTION_MODE="%s" in %s (accepted: alert, ban, both) — BotScan does NOT ban' "$_v" "$_s"
}

# v1.242: why the coverage is degraded, in one text shared with 'nftban status' and 'nftban botscan
# status' (core/nftban_botscan_adaptive.sh nftban_botscan_state_reason). Args: health_state
# [cause]. Prints "cause; effect; next: action", or the cause alone. Read in a subshell: the module sets
# readonly paths.
_nftban_health_botscan_cause() {
    local r="" c="" e="" n=""
    r="$(
        # shellcheck source=/dev/null
        declare -F nftban_botscan_state_reason >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_botscan_adaptive.sh" 2>/dev/null
        nftban_botscan_state_reason "$1" "${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json" 2>/dev/null
    )" || r=""
    IFS=$'\t' read -r c e n <<< "$r" || true
    if [[ -z "$c" ]]; then printf 'some sources not scanned'
    elif [[ "${2:-}" == "cause" ]]; then printf '%s' "$c"
    else printf '%s; %s; next: %s' "$c" "$e" "$n"; fi
}

_nftban_health_render_botscan() {
    echo ""
    echo "  HTTP Exploit Scanner (BotScan) — periodic access-log exploit scanner (bans via blacklist_manual)"
    echo "  ────────────────────────────────────────────────────────────────────────────────────────────"
    local enabled mode timer hs last bans spool handoff stale
    if ! _nftban_health_botscan_collect; then
        # v1.235 H1 — no field is known, so none is printed as if it were; "?" is
        # the honest value. The Overall line above was computed without BotScan.
        NFTBAN_HEALTH_INCOMPLETE="${NFTBAN_HEALTH_INCOMPLETE:+${NFTBAN_HEALTH_INCOMPLETE} }botscan"
        printf "  %-11s  %s\n" "State:" "UNKNOWN (fact collection failed: ${_NFTBAN_BOTSCAN_FACTS_ERR})"
        printf "  %-11s  enabled=? · action=? · timer=?\n" "Config:"
        printf "  %-11s  health_state=? · last_scan=? · spool=?\n" "Runtime:"
        printf "  %-11s  %s\n" "Handoff:" "handoff=?"
        printf "  %-11s  %s\n" "Health:" "EVALUATION INCOMPLETE — BotScan was not evaluated; the Overall verdict does not cover it"
        return 0
    fi
    IFS='|' read -r enabled mode timer hs last bans spool handoff stale <<<"$_NFTBAN_BOTSCAN_FACTS"
    local mode_note="enforces via blacklist_manual"
    [[ "$mode" == "alert" ]] && mode_note="DETECT-ONLY (does not ban)"
    [[ "$mode" == "invalid" || "$mode" == "paused" || "$mode" == "UNKNOWN" ]] && mode_note="$(_nftban_health_botscan_mode_error)"
    # v1.229.10 — enforcement proof is read from the daemon's DURABLE per-ban
    # side-record (internal/botguard/botscan_truth.go), which exists precisely so
    # ban truth survives batch-signal consumption. It is the only artefact here
    # that speaks to enforcement; health_state speaks to COVERAGE.
    #
    #   "NOT ENFORCING" IS AN ENFORCEMENT CLAIM.
    #   IT MUST BE BACKED BY ENFORCEMENT EVIDENCE, NOT BY A COVERAGE VERDICT.
    #   DEGRADED COVERAGE != ABSENT ENFORCEMENT.
    #   ABSENCE OF EVIDENCE != EVIDENCE OF ABSENCE.
    local _bs_enf="UNPROVEN"
    [[ -s "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/botscan_ban_evidence.jsonl" ]] && _bs_enf="PROVEN"

    # v1.219.0 PR-B — a broken consumer hand-off (batch signals not draining to the kernel)
    # must NOT read as healthy/enforcing: the scanner produces bans but they are not applied.
    local broken_handoff="no"
    [[ "$handoff" =~ ^[0-9]+$ && "$handoff" -gt 0 ]] && broken_handoff="yes"
    [[ "$stale" == "true" ]] && broken_handoff="yes"
    # v1.231.0 P0-C (G-01) — INDEPENDENT stall evidence, derived from the run age
    # the facts layer already measures. IFS is pinned: this module is sourced into
    # callers that run under strict IFS=$'\n\t' (no space), where a bare read over
    # "STALE 2592000 3600" would yield ONE token.
    local _bs_age_state _bs_age _bs_age_thr
    IFS=' ' read -r _bs_age_state _bs_age _bs_age_thr \
        < <(_nftban_health_botscan_run_staleness "$last")
    local verdict _bs_neutral=""
    if [[ "$enabled" != "true" ]]; then
        verdict="DISABLED (not scanning; no bans)"
    elif [[ "$mode" == "invalid" || "$mode" == "paused" || "$mode" == "UNKNOWN" ]]; then
        verdict="ENABLED but ${mode_note}"
    elif [[ "$broken_handoff" == "yes" ]]; then
        verdict="ENABLED but CONSUMER HAND-OFF BROKEN (handoff_errors=${handoff}, stale_backlog=${stale}) — bans NOT reaching the kernel"
    elif [[ "$spool" == *BACKPRESSURED* ]]; then
        # v1.231.0 P0-C (G-07) — CAUSAL PRECEDENCE, STATED EXPLICITLY:
        #
        #   spool backpressure=1  +  cap exceeded  +  no demonstrated recovery
        #     =>  THIS CANNOT BE OK
        #
        # All three conjuncts are carried by the record itself. The collector sets
        # backpressure=1 only when the spool total is already OVER its cap and then
        # SKIPS appending for that cycle (nftban-botscan-collector, the total-dir
        # cap gate), so backpressure=1 IS "cap exceeded"; cap_pct is the
        # independent post-collection measurement of the same footprint, surfaced
        # here so the operator sees how far over it sits. The file is rewritten
        # EVERY cycle and backpressure self-clears once the scanner reaps enough
        # files, so a record that still says 1 is the collector's LATEST statement
        # and is itself the absence of demonstrated recovery.
        #
        # ⛔ consumer_status.stale_backlog=false MUST NOT OVERRIDE THIS, and does
        #    not reach here. That field says only that the consumer observed no
        #    stale work IN WHAT IT DRAINED. It is not evidence that the spool is
        #    healthy — in the srv3 shape it is precisely the opposite: nothing
        #    drains, so the consumer sees nothing stale and answers "false" while
        #    the spool sits latched at its cap. A quiet consumer downstream of a
        #    blocked queue is a symptom, never a clearance.
        #
        # This precedes the coverage branch because health_state cannot see the
        # spool at all: the classifier takes no such argument, and the forward
        # cursor it does see reads 0 bytes behind -> DRAINING -> "healthy".
        verdict="ENABLED but SPOOL BACKPRESSURED (${spool}) — the collector is over its spool cap and is NOT appending new input; coverage is silently incomplete"
    elif [[ "$hs" == ERROR_* ]]; then
        # v1.231.0 P0-C (G-04) — A RUNTIME FAILURE IS NOT PROGRESS EVIDENCE.
        # ERROR_RUNTIME_FAILURE is emitted by the classifier
        # (nftban_botscan_adaptive.sh:115) but is matched by NEITHER DEGRADED_* nor
        # NO_INPUT_* below. Without this branch the last scan could have aborted
        # outright and this surface still read "ENABLED + timer active".
        verdict="ENABLED but LAST RUN FAILED (${hs}) — the scan did not complete; coverage for that cycle is unknown"
    elif _bs_neutral=$(_nftban_health_botscan_neutral "$hs" "$timer" "$last"); then
        verdict="ENABLED · ${_bs_neutral}"
    elif [[ "$hs" == "UNKNOWN" ]]; then
        # v1.231.0 P0-C (G-05) — INCOMPLETE MEASUREMENT AUTHORITY IS NOT A PASS.
        # The facts layer synthesises UNKNOWN when runstate.json is absent or
        # unreadable (see hs's initialiser and the jq default above). That is an
        # honest collection result and must stay honest at the VERDICT layer:
        # "we have not measured" is not "we measured and it was fine". Reported as
        # OK it would be indistinguishable from a healthy scan on a host where the
        # scanner has never run at all.
        verdict="ENABLED but NOT MEASURED — run-state absent or unreadable (${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json); coverage is UNKNOWN, not clean"
    elif [[ "$_bs_age_state" == "UNKNOWN" ]]; then
        # v1.231.0 P0-C (G-01) — run-state readable but carrying no usable
        # last_run_ts: the stall axis is UNMEASURED, which clause 3 forbids
        # collapsing to OK exactly as firmly as a measured-and-stale one.
        verdict="ENABLED but LAST RUN TIME UNKNOWN — run-state carries no usable last_run_ts; staleness cannot be evaluated"
    elif [[ "$_bs_age_state" == "STALE" ]]; then
        # v1.231.0 P0-C (G-01 / clause 4) — STALENESS IS INDEPENDENT STALL EVIDENCE.
        # The run age was already measured above and then discarded: no branch
        # consulted it, so a last_run_ts from a month ago rendered
        # "ENABLED + timer active". The consumer's stale_backlog=false does NOT
        # reach this branch and must not: it only says the consumer saw no stale
        # work in what it drained, which is trivially true when the scanner has
        # produced nothing for weeks. A quiet consumer is not proof of a running
        # scanner.
        #
        # This branch sits AHEAD of the coverage branch on purpose: a
        # DEGRADED_*/NO_INPUT_* verdict that is itself weeks old describes nothing
        # current, so the age is the more truthful thing to report.
        verdict="ENABLED but NOT SCANNING — last scan was $(_nftban_health_botscan_age_human "$_bs_age") ago (stale; no run within ${_NFTBAN_BOTSCAN_STALE_CYCLES} scan cycles / ${_bs_age_thr}s)"
    elif [[ "$hs" == DEGRADED_* || "$hs" == NO_INPUT_* ]]; then
        if [[ "$_bs_enf" == "PROVEN" ]]; then
            verdict="ENABLED · ${hs} — COVERAGE DEGRADED ($(_nftban_health_botscan_cause "$hs")); enforcement PROVEN by durable ban evidence"
        else
            verdict="ENABLED · ${hs} — COVERAGE DEGRADED ($(_nftban_health_botscan_cause "$hs")); enforcement UNPROVEN (no ban evidence recorded — not the same as proven absent)"
        fi
    elif [[ "$timer" != "active" ]]; then
        verdict="ENABLED but timer ${timer} — not scanning on schedule"
    elif [[ "$hs" == OK_* || "$hs" == "DISABLED_BY_CONFIG" ]]; then
        # v1.231.0 P0-C (G-03) — the healthy verdict is NAMED, and reached only
        # after every non-OK axis above has been ruled out.
        verdict="ENABLED + timer active — ${mode_note}"
    else
        # v1.231.0 P0-C (G-03) — FAIL CLOSED ON AN UNNAMED STATE. This else used to
        # render the healthy verdict for ANY health_state the reader did not name.
        # An unrecognised state means this surface and its producer have diverged;
        # that is not evidence of health.
        verdict="ENABLED but UNRECOGNISED health_state (${hs}) — this surface does not know what that means; it cannot be reported as healthy"
    fi
    local handoff_line
    case "$handoff" in
        UNKNOWN) handoff_line="handoff=UNKNOWN (daemon status not yet written)" ;;
        *)       handoff_line="handoff_errors=${handoff} · stale_backlog=${stale}$([[ "$broken_handoff" == yes ]] && echo ' · BROKEN — bans not applied')" ;;
    esac
    printf "  %-11s  %s\n" "State:" "$verdict"
    printf "  %-11s  enabled=%s · action=%s (%s) · timer=%s\n" "Config:" "$enabled" "$mode" "$mode_note" "$timer"
    # v1.240 (srv4 review F6): bans_emitted_total is a LIFETIME total of ban decisions over every
    # recorded scan (alert-mode "would ban" records included), so it no longer sits on the
    # last-scan row, and it is not shown at all next to a mode that does not ban.
    printf "  %-11s  health_state=%s · last_scan=%s · spool=%s\n" "Runtime:" "$hs" "${last:+${last} ago}" "$spool"
    case "$mode" in
        ban|both) printf "  %-11s  ban decisions=%s (all recorded scans; detail: nftban botscan status)\n" "Lifetime:" "$bans" ;;
    esac
    printf "  %-11s  %s\n" "Handoff:" "$handoff_line"
    echo "  (BotGuard disabled does NOT disable BotScan — they are independent. HTTP Guard = BotGuard.)"
}

# Shell health-check entrypoint (cheap-read; populates NFTBAN_HEALTH_RESULTS like the others).
nftban_health_check_botscan() {
    # v1.231.0 P0-C (G-03) — NO DEFAULT VERDICT. This used to read
    # `status=$HEALTH_OK`, which made OK the value you got by NOT deciding: every
    # branch below had to remember to downgrade, and the terminal else was
    # unqualified, so ANY health_state the reader did not NAME returned OK.
    # `status` now starts UNSET and every path must POSITIVELY assert one; the
    # guard before the return is the fail-closed backstop if a future branch
    # forgets.
    local enabled mode timer hs last bans spool handoff stale status="" _bs_neutral="" _bs_web=""
    if ! _nftban_health_botscan_collect; then
        # v1.235 H1 — see _nftban_health_botscan_collect. Not DISABLED, not OK.
        NFTBAN_HEALTH_INCOMPLETE="${NFTBAN_HEALTH_INCOMPLETE:+${NFTBAN_HEALTH_INCOMPLETE} }botscan"
        NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner state UNKNOWN — fact collection failed (${_NFTBAN_BOTSCAN_FACTS_ERR}); health evaluation is INCOMPLETE for BotScan"
        NFTBAN_HEALTH_RESULTS["botscan"]=$HEALTH_WARNING
        return "$HEALTH_WARNING"
    fi
    IFS='|' read -r enabled mode timer hs last bans spool handoff stale <<<"$_NFTBAN_BOTSCAN_FACTS"
    local broken_handoff="no"
    [[ "$handoff" =~ ^[0-9]+$ && "$handoff" -gt 0 ]] && broken_handoff="yes"
    [[ "$stale" == "true" ]] && broken_handoff="yes"
    # v1.231.0 P0-C (G-01) — see the renderer above. IFS=' ' is required: callers
    # may run under strict IFS=$'\n\t'.
    local _bs_age_state _bs_age _bs_age_thr
    IFS=' ' read -r _bs_age_state _bs_age _bs_age_thr \
        < <(_nftban_health_botscan_run_staleness "$last")
    if [[ "$enabled" == "true" ]]; then
        if [[ "$mode" == "invalid" || "$mode" == "paused" || "$mode" == "UNKNOWN" ]]; then
            # v1.239 — a configuration error is never a healthy BotScan.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED but $(_nftban_health_botscan_mode_error)"
            status=$HEALTH_WARNING
        elif [[ "$broken_handoff" == "yes" ]]; then
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner consumer HAND-OFF BROKEN (handoff_errors=${handoff}, stale_backlog=${stale}) — bans NOT reaching the kernel"
            status=$HEALTH_WARNING
        elif [[ "$spool" == *BACKPRESSURED* ]]; then
            # v1.231.0 P0-C (G-07) — CAUSAL PRECEDENCE:
            #   backpressure=1 + cap exceeded + no demonstrated recovery => NOT OK.
            # See the renderer above for why all three conjuncts are carried by the
            # collector's own record, and for why consumer stale_backlog=false must
            # not override this: it reports only that the consumer saw no stale work
            # in WHAT IT DRAINED, which is exactly what a blocked queue produces. A
            # quiet consumer downstream of a latched spool is a symptom, not a
            # clearance. health_state cannot see the spool at all — the classifier
            # takes no such argument and the forward cursor reads DRAINING.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner SPOOL BACKPRESSURED (${spool}) — the collector is over its spool cap and is NOT appending new input; coverage is silently incomplete"
            status=$HEALTH_WARNING
        elif [[ "$hs" == ERROR_* ]]; then
            # v1.231.0 P0-C (G-04) — see the renderer above. A runtime FAILURE is
            # not progress evidence and matches neither DEGRADED_* nor NO_INPUT_*,
            # so it needs its own NAMED branch or it reaches OK by fall-through.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner LAST RUN FAILED (${hs}) — the scan did not complete; coverage for that cycle is unknown"
            status=$HEALTH_WARNING
        elif _bs_neutral=$(_nftban_health_botscan_neutral "$hs" "$timer" "$last"); then
            # v1.241 UX-12: not OK and not a malfunction. UNKNOWN is not counted as a warning.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner enabled · ${_bs_neutral}"
            NFTBAN_HEALTH_UNKNOWN_EXPECTED="${NFTBAN_HEALTH_UNKNOWN_EXPECTED:-} botscan"
            status=${HEALTH_UNKNOWN:-6}
        elif [[ "$hs" == "UNKNOWN" ]]; then
            # v1.231.0 P0-C (G-05) — see the renderer above. UNKNOWN is what the
            # facts layer emits when run-state is absent or unreadable. Incomplete
            # measurement authority must be reported as UNKNOWN or DEGRADED, never
            # as a passing control: "not measured" is not "measured and fine".
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED but NOT MEASURED — run-state absent or unreadable (${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json); coverage is UNKNOWN, not clean (timer ${timer})"
            status=$HEALTH_WARNING
        elif [[ "$_bs_age_state" == "UNKNOWN" ]]; then
            # v1.231.0 P0-C (G-01) — see the renderer above.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED but LAST RUN TIME UNKNOWN — run-state carries no usable last_run_ts; staleness cannot be evaluated"
            status=$HEALTH_WARNING
        elif [[ "$_bs_age_state" == "STALE" ]]; then
            # v1.231.0 P0-C (G-01 / clause 4) — INDEPENDENT stall evidence. The
            # consumer's stale_backlog=false does not reach here and must not
            # override this: it reports only that the consumer saw no stale work
            # in what it drained, which is trivially true when the scanner has
            # emitted nothing for weeks. See the renderer for the full reasoning
            # and for why this precedes the coverage branch.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED but NOT SCANNING — last scan was $(_nftban_health_botscan_age_human "$_bs_age") ago (stale; no run within ${_NFTBAN_BOTSCAN_STALE_CYCLES} scan cycles / ${_bs_age_thr}s)"
            status=$HEALTH_WARNING
        elif [[ "$hs" == DEGRADED_* || "$hs" == NO_INPUT_* ]]; then
            # Same authority rule as the verdict renderer above: a coverage verdict
            # must not be reported as an enforcement verdict. WARNING is still
            # correct — degraded coverage IS an operator concern — but the wording
            # must not assert that enforcement has stopped.
            local _bs_enf2="UNPROVEN"
            [[ -s "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/botscan_ban_evidence.jsonl" ]] && _bs_enf2="PROVEN"
            [[ "$hs" == NO_INPUT_* ]] && _bs_web=$(_nftban_health_botscan_web_expected)
            if [[ "$_bs_enf2" == "PROVEN" ]]; then
                NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED · ${hs} — COVERAGE DEGRADED ($(_nftban_health_botscan_cause "$hs")); enforcement PROVEN by durable ban evidence"
            else
                NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED · ${hs} — COVERAGE DEGRADED ($(_nftban_health_botscan_cause "$hs")); enforcement UNPROVEN (no ban evidence recorded)"
            fi
            [[ -n "$_bs_web" ]] && NFTBAN_HEALTH_ISSUES["botscan"]+="; no web access log found, but ${_bs_web}"
            status=$HEALTH_WARNING
        elif [[ "$timer" != "active" ]]; then
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner ENABLED but timer ${timer}"
            status=$HEALTH_WARNING
        elif [[ "$hs" == OK_* || "$hs" == "DISABLED_BY_CONFIG" ]]; then
            # v1.231.0 P0-C (G-03) — OK IS POSITIVELY ASSERTED, NEVER OBTAINED BY
            # DEFAULT. This branch names the states that MAY return HEALTH_OK, and
            # it is reached only after every non-OK axis above has been ruled out:
            # hand-off, spool backpressure, runtime error, unmeasured authority,
            # run staleness, degraded coverage, inactive timer.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner enabled (action=${mode}, timer active)"
            status=$HEALTH_OK
        else
            # v1.231.0 P0-C (G-03) — FAIL CLOSED ON AN UNNAMED STATE. This else used
            # to be unqualified and simply left the OK initialiser standing, so any
            # health_state the reader did not name — a new classifier state, a
            # renamed one, a typo in a writer, a truncated read — reported a
            # healthy scanner. An unrecognised state is not evidence of health; it
            # is evidence that this reader and its producer have diverged.
            NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner reported an UNRECOGNISED health_state (${hs}) — this reader does not know what that means, so it cannot be treated as healthy"
            status=$HEALTH_WARNING
        fi
    else
        NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner installed (disabled)"
        status=$HEALTH_OK
    fi
    # v1.231.0 P0-C (G-03) — fail-closed backstop. If any future branch is added
    # without asserting a verdict, that is a WARNING, not a silent pass.
    if [[ ! "$status" =~ ^[0-9]+$ ]]; then
        NFTBAN_HEALTH_ISSUES["botscan"]="HTTP Exploit Scanner health verdict was never asserted — no branch decided; reported as a warning rather than defaulting to OK"
        status=$HEALTH_WARNING
    fi
    NFTBAN_HEALTH_RESULTS["botscan"]=$status
    return "$status"
}

export -f _nftban_health_botscan_facts _nftban_health_botscan_collect _nftban_health_render_botscan nftban_health_check_botscan _nftban_health_botscan_mode_error
export -f _nftban_health_botscan_stale_threshold _nftban_health_botscan_run_staleness _nftban_health_botscan_age_human
export -f _nftban_health_botscan_web_expected _nftban_health_botscan_neutral _nftban_health_botscan_cause
export -f nftban_health_check_communication _health_eval_communication_component
export -f nftban_health_check_modules nftban_health_check_geoip
export -f nftban_health_check_geoban nftban_health_check_databases
export -f nftban_health_check_rbl nftban_health_check_portscan_prefix
export -f nftban_health_check_botguard
export -f nftban_health_check_binary_integrity
export -f nftban_health_check_tunnel
