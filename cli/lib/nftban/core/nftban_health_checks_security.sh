#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic config paths, cannot follow
# =============================================================================
# NFTBan - Health Check Security Functions
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Security-related health check functions (nftables, firewalls, polkit, etc.)
#
# meta:name="nftban_health_checks_security"
# meta:type="lib"
# meta:header="Health Check Security Functions"
# meta:version="1.50.1"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Security health check functions for system verification"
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
[[ -n "${_NFTBAN_HEALTH_CHECKS_SECURITY_LOADED:-}" ]] && return 0
_NFTBAN_HEALTH_CHECKS_SECURITY_LOADED=1

# v1.236: direct nft writes (fix paths) go through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh"

# =============================================================================
# LOAD SHARED LIBRARIES (with graceful fallbacks)
# =============================================================================

_NFTBAN_LIBS_DIR="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib"

# Load timestamp library (provides nftban_timestamp_unix, nftban_timestamp)
if [[ -f "${_NFTBAN_LIBS_DIR}/nftban_timestamp.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_LIBS_DIR}/nftban_timestamp.sh" 2>/dev/null || true
fi

# Load file utilities library (provides nftban_file_mtime, nftban_file_age)
if [[ -f "${_NFTBAN_LIBS_DIR}/nftban_file_utils.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_LIBS_DIR}/nftban_file_utils.sh" 2>/dev/null || true
fi

# Load service control library (provides nftban_service_is_active, nftban_service_start)
if [[ -f "${_NFTBAN_LIBS_DIR}/nftban_service_control.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_LIBS_DIR}/nftban_service_control.sh" 2>/dev/null || true

# v1.229.13 Lane 2B: bounded non-whitespace predicate.
# Loaded soft, matching this file's existing tolerance for an absent lib file.
# The fallback body is BYTE-IDENTICAL to the canonical definition in
# lib/shell_predicates.sh. Without it an absent helper returns 127, the predicate
# evaluates FALSE, and a readable payload is silently reported UNKNOWN.
# scripts/ci/check-predicate-loader-authority.sh enforces this pairing.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }

fi

# Load IPC client library (provides nft_ipc_add_element for atomic SSH port updates)
if [[ -f "${_NFTBAN_LIBS_DIR}/nft_ipc.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_LIBS_DIR}/nft_ipc.sh" 2>/dev/null || true
fi

# =============================================================================
# FALLBACK FUNCTIONS (if libraries are not available)
# =============================================================================

# Fallback for nftban_timestamp_unix if library not loaded
if ! declare -f nftban_timestamp_unix &>/dev/null; then
    nftban_timestamp_unix() { date '+%s'; }
fi

# Fallback for nftban_timestamp if library not loaded
if ! declare -f nftban_timestamp &>/dev/null; then
    nftban_timestamp() { date '+%Y-%m-%d %H:%M:%S'; }
fi

# Fallback for nftban_service_is_active if library not loaded
if ! declare -f nftban_service_is_active &>/dev/null; then
    nftban_service_is_active() { systemctl is-active --quiet "$1" 2>/dev/null; }
fi

# Fallback for nftban_service_start if library not loaded
if ! declare -f nftban_service_start &>/dev/null; then
    nftban_service_start() { systemctl start "$1" 2>/dev/null; }
fi

# File permissions helper (not in file_utils library, so define locally)
# Usage: nftban_file_perms "/path/to/file"
# Returns: octal permissions (e.g., "644") or "000" if file not found
nftban_file_perms() {
    local filepath="$1"
    if [[ ! -e "$filepath" ]]; then
        echo "000"
        return 1
    fi
    # Try GNU stat first, then BSD stat
    stat -c '%a' "$filepath" 2>/dev/null || stat -f '%Lp' "$filepath" 2>/dev/null || echo "000"
}

# =============================================================================
# NFTABLES SECURITY CHECKS
# =============================================================================

# v1.242 HEALTH-NO-ROOT-READINESS: rc 0 when this account is not allowed to read the kernel ruleset.
# Only a refused read: an empty or damaged ruleset stays a finding of the checks.
_nftban_health_kernel_refused() {
    [[ $EUID -ne 0 ]] || return 1
    declare -F nftban_nft_probe_table >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" >/dev/null 2>&1 || true
    declare -F nftban_nft_probe_table >/dev/null 2>&1 || return 1
    nftban_nft_probe_table ip nftban health >/dev/null 2>&1 || true
    [[ "${NFTBAN_NFT_PROBE_CLASS:-}" == PERMISSION_DENIED ]]
}
_NFTBAN_HEALTH_REFUSED_TEXT="UNKNOWN: this account cannot read the kernel ruleset, so this was NOT checked (as root: nftban health diagnostics)"

nftban_health_check_nftables_security() {
    # Check for security vulnerabilities in nftables configuration
    # Specifically: CVE-2025-NFTBAN-001 (inet filter bypass)
    # Returns: 0=OK, 2=Critical Error

    local status=$HEALTH_OK
    local security_issues=()

    if _nftban_health_kernel_refused; then
        NFTBAN_HEALTH_ISSUES["nftables_security"]="$_NFTBAN_HEALTH_REFUSED_TEXT"
        NFTBAN_HEALTH_RESULTS["nftables_security"]=${HEALTH_UNKNOWN:-6}
        return "${HEALTH_UNKNOWN:-6}"
    fi

    # Check for legacy inet filter table (CVE-2025-NFTBAN-001)
    if nft list table inet filter &>/dev/null 2>&1; then
        # Table exists - check if it has ACCEPT policy at priority 0
        local filter_policy _filter_raw _filter_readable=true
        _filter_raw=$(nft list table inet filter 2>/dev/null) || _filter_readable=false
        nftban_has_non_whitespace "$_filter_raw" || _filter_readable=false
        filter_policy=""
        if [[ "$_filter_readable" == "true" ]]; then
            filter_policy=$(printf '%s' "$_filter_raw" | grep -E 'chain input.*priority 0.*policy accept' || true)
        else
            # The guard above proved the table exists. An unreadable table cannot
            # be declared free of an accept-policy bypass.
            security_issues+=("UNKNOWN: inet filter table present but unreadable — accept-policy bypass NOT ruled out (CVE-2025-NFTBAN-001)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi

        if [[ -n "$filter_policy" ]]; then
            security_issues+=("CRITICAL: inet filter table with 'policy accept' at priority 0 bypasses nftban blocking (CVE-2025-NFTBAN-001)")
            security_issues+=("  └─ All banned IPs can still connect!")
            security_issues+=("  └─ FIX: nft delete table inet filter")
            status=$HEALTH_CRITICAL
        else
            # Table exists but not at priority 0 or doesn't have accept policy
            # v1.24.0: Check if ALL chains have 'policy accept' — if so, zero impact → INFO only
            local all_accept=true
            local chain_policies
            chain_policies=$(nft list table inet filter 2>/dev/null | grep -E 'policy (accept|drop)' || true)
            if [[ -n "$chain_policies" ]] && echo "$chain_policies" | grep >/dev/null 'policy drop'; then
                all_accept=false
            fi

            if [[ "$all_accept" == "true" ]]; then
                # v1.24.0: All chains accept → harmless (common on DEB from iptables-nft)
                security_issues+=("INFO: 'inet filter' table detected with all-accept policy (iptables-nft or Docker)")
                security_issues+=("  └─ Zero impact on NFTBan — uses separate 'ip nftban' table")
                # Don't change status — leave as OK (informational only)
            else
                # Some chains have drop policy — this could interfere
                security_issues+=("WARNING: 'inet filter' table detected with drop policy chains")
                security_issues+=("  └─ May interfere with NFTBan — check: nft list table inet filter")
                security_issues+=("  └─ Remove if unused: nft delete table inet filter")
                status=$HEALTH_WARNING
            fi
        fi
    fi

    # Check nftban tables exist (v0.7.3: dual-table architecture)
    if ! nft list table ${NFTBAN_TABLE_IPV4} &>/dev/null 2>&1; then
        security_issues+=("ERROR: IPv4 table (${NFTBAN_TABLE_IPV4}) missing - firewall not active")
        status=$HEALTH_CRITICAL
    fi

    if ! nft list table ${NFTBAN_TABLE_IPV6} &>/dev/null 2>&1; then
        security_issues+=("WARNING: IPv6 table (${NFTBAN_TABLE_IPV6}) missing - IPv6 firewall not active")
        [[ $status -eq $HEALTH_OK ]] && status=$HEALTH_WARNING
    fi

    # Store results
    if [[ ${#security_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["nftables_security"]="${security_issues[*]}"
        if [[ $status -eq $HEALTH_CRITICAL ]]; then
            NFTBAN_HEALTH_ERRORS+=("CRITICAL nftables security issue: ${security_issues[*]}")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("nftables security warning: ${security_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["nftables_security"]=$status
    return $status
}

nftban_health_check_conflicting_firewalls() {
    # Check for conflicting firewall services using comprehensive detection
    # Detects: firewalld, iptables, ufw, fail2ban, CSF, iptables-nft, cPHulk
    # Returns: 0=OK, 1=Warning, 2=Critical Error
    #
    # NOTE: cPHulk (cPanel) is treated as INFO only - it's designed to coexist

    local status=$HEALTH_OK

    # Source the comprehensive conflict detection library
    local conflict_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_conflicts.sh"
    if [[ -f "$conflict_lib" ]]; then
        # shellcheck source=/dev/null
        source "$conflict_lib" 2>/dev/null || true
    fi

    # Check if detection functions are available
    if ! declare -f nftban_detect_all_conflicts &>/dev/null; then
        # Fallback to basic checks if library not available
        local firewall_conflicts=()

        # Basic firewalld check
        if command -v firewall-cmd &>/dev/null; then
            if nftban_service_is_active firewalld; then
                firewall_conflicts+=("ERROR: firewalld is ACTIVE")
                status=$HEALTH_CRITICAL
            fi
        fi

        # Basic iptables check
        if nftban_service_is_active iptables; then
            firewall_conflicts+=("ERROR: iptables service is ACTIVE")
            status=$HEALTH_CRITICAL
        fi

        # Basic ufw check
        if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
            firewall_conflicts+=("ERROR: ufw is ACTIVE")
            status=$HEALTH_CRITICAL
        fi

        if [[ ${#firewall_conflicts[@]} -gt 0 ]]; then
            NFTBAN_HEALTH_ISSUES["conflicting_firewalls"]="${firewall_conflicts[*]}"
            NFTBAN_HEALTH_ERRORS+=("Conflicting firewall(s): ${firewall_conflicts[*]}")
        fi

        NFTBAN_HEALTH_RESULTS["conflicting_firewalls"]=$status
        return $status
    fi

    # Use comprehensive detection
    nftban_detect_all_conflicts

    # Map severity to health status
    case $NFTBAN_FIREWALL_SEVERITY in
        0) status=$HEALTH_OK ;;      # CONFLICT_NONE
        1) status=$HEALTH_OK ;;      # CONFLICT_INFO (e.g., cPHulk - OK to coexist)
        2) status=$HEALTH_WARNING ;; # CONFLICT_WARNING
        3) status=$HEALTH_CRITICAL ;; # CONFLICT_CRITICAL
        *) status=$HEALTH_OK ;;
    esac

    # Store results
    if [[ ${#NFTBAN_FIREWALL_CONFLICTS[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["conflicting_firewalls"]="${NFTBAN_FIREWALL_CONFLICTS[*]}"

        if [[ $status -eq $HEALTH_CRITICAL ]]; then
            NFTBAN_HEALTH_ERRORS+=("Conflicting firewall(s) detected - see: nftban health conflicts")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Firewall conflicts detected - see: nftban health conflicts")
        fi
        # INFO level (cPHulk) doesn't add to warnings/errors
    fi

    NFTBAN_HEALTH_RESULTS["conflicting_firewalls"]=$status

    # v1.138 PR-B (SEC-BYPASS-ALERT): emit detected WARNING/CRITICAL firewall
    # conflicts to service-alerts.log so the operator-actionable signal is no
    # longer trapped inside in-memory health arrays. Per-service throttling
    # (default 3600s, override via NFTBAN_ALERT_THROTTLE_SECONDS) prevents spam
    # across repeated health-timer firings. Best-effort — never aborts the
    # health check on emitter failure.
    if declare -F nftban_emit_firewall_conflict_alerts >/dev/null 2>&1; then
        nftban_emit_firewall_conflict_alerts || true
    fi

    return $status
}

# =============================================================================
# MEMORY PROTECTION CHECKS
# =============================================================================

nftban_health_check_protection() {
    # Check if memory protection has been triggered (feeds/geoban skipped)
    # Returns: 0=OK (no protection), 1=Warning (protection active)

    local status=$HEALTH_OK
    local protection_issues=()
    local protection_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/protection.json"

    local feeds_skipped geoban_skipped reason timestamp
    IFS=' ' read -r feeds_skipped geoban_skipped < <(nftban_protection_skips "$protection_file") || true
    if [[ "$feeds_skipped" != "true" && "$feeds_skipped" != "false" ]]; then
        status=${HEALTH_UNKNOWN:-6}   # v1.242: this read as "not triggered"
        protection_issues+=("UNKNOWN: memory protection state: $protection_file could not be read")
    elif [[ -f "$protection_file" ]]; then
        # Protection is active - feeds or geoban were skipped
        reason=$(jq -r '.reason // "Unknown"' "$protection_file" 2>/dev/null)
        timestamp=$(jq -r '.timestamp // "Unknown"' "$protection_file" 2>/dev/null)

        if [[ "$feeds_skipped" == "true" || "$geoban_skipped" == "true" ]]; then
            status=$HEALTH_WARNING

            if [[ "$feeds_skipped" == "true" && "$geoban_skipped" == "true" ]]; then
                protection_issues+=("⚠️ Memory protection ACTIVE: Feeds+Geoban skipped")
            elif [[ "$feeds_skipped" == "true" ]]; then
                protection_issues+=("⚠️ Memory protection ACTIVE: Feeds skipped")
            else
                protection_issues+=("⚠️ Memory protection ACTIVE: Geoban skipped")
            fi

            protection_issues+=("   └─ Reason: $reason")
            protection_issues+=("   └─ Since: $timestamp")
            protection_issues+=("   └─ Action: Add more RAM or reduce enabled feeds/geoban countries")
        fi
    else
        protection_issues+=("✓ Memory protection: Not triggered")
    fi

    NFTBAN_HEALTH_ISSUES["protection"]=$(IFS=$'\n'; echo "${protection_issues[*]}")
    NFTBAN_HEALTH_RESULTS["protection"]=$status
    return "$status"
}

nftban_health_check_memory_protection() {
    # Comprehensive check of the memory protection system
    # Reads: protection.json, permanent_bans.json, daemon IPC for memory pressure
    # Returns: 0=OK, 1=Warning, 2=Error

    local status=$HEALTH_OK
    local mp_issues=()

    local protection_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/protection.json"
    local permanent_bans_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/permanent_bans.json"
    local socket_path="${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock"

    # =========================================================================
    # 1. Memory Pressure Level (from daemon via IPC)
    # =========================================================================
    local pressure_level="unknown"

    if [[ -S "$socket_path" ]] && command -v socat >/dev/null 2>&1; then
        local response
        response=$(echo '{"method":"stats","params":{}}' | timeout "${NFTBAN_TIMEOUT_FAST:-5}" socat -t "${NFTBAN_TIMEOUT_FAST:-5}" - "UNIX-CONNECT:$socket_path" 2>/dev/null) || response=""

        if [[ -n "$response" ]] && command -v jq >/dev/null 2>&1; then
            local success
            success=$(echo "$response" | jq -r '.success // false' 2>/dev/null)
            if [[ "$success" == "true" ]]; then
                pressure_level=$(echo "$response" | jq -r '.data.pressure_level // "unknown"' 2>/dev/null)
            fi
        fi
    fi

    case "$pressure_level" in
        normal)
            mp_issues+=("Memory Pressure: NORMAL")
            ;;
        warning)
            mp_issues+=("Memory Pressure: WARNING (70-85% of budget)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            ;;
        high)
            mp_issues+=("Memory Pressure: HIGH (85-95% of budget, geoban may be skipped)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            ;;
        critical)
            mp_issues+=("Memory Pressure: CRITICAL (>95% of budget, feeds+geoban skipped)")
            [[ $status -lt $HEALTH_ERROR ]] && status=$HEALTH_ERROR
            ;;
        *)
            mp_issues+=("Memory Pressure: Unable to determine (daemon not responding?)")
            ;;
    esac

    # =========================================================================
    # 2. Protection State (from protection.json)
    # =========================================================================
    if [[ -f "$protection_file" ]]; then
        local feeds_skipped geoban_skipped reason timestamp
        IFS=' ' read -r feeds_skipped geoban_skipped < <(nftban_protection_skips "$protection_file") || true

        if command -v jq >/dev/null 2>&1; then
            reason=$(jq -r '.reason // "Unknown"' "$protection_file" 2>/dev/null)
            timestamp=$(jq -r '.timestamp // "Unknown"' "$protection_file" 2>/dev/null)
        else
            reason="unknown"
            timestamp="unknown"
        fi

        if [[ "$feeds_skipped" == "true" && "$geoban_skipped" == "true" ]]; then
            mp_issues+=("Protection State: ACTIVE (feeds+geoban skipped)")
            mp_issues+=("   Reason: $reason")
            mp_issues+=("   Since: $timestamp")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        elif [[ "$feeds_skipped" == "true" ]]; then
            mp_issues+=("Protection State: ACTIVE (feeds skipped)")
            mp_issues+=("   Reason: $reason")
            mp_issues+=("   Since: $timestamp")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        elif [[ "$geoban_skipped" == "true" ]]; then
            mp_issues+=("Protection State: ACTIVE (geoban skipped)")
            mp_issues+=("   Reason: $reason")
            mp_issues+=("   Since: $timestamp")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        elif [[ "$feeds_skipped" != "false" ]]; then
            mp_issues+=("Protection State: UNKNOWN ($protection_file could not be read)")
        else
            mp_issues+=("Protection State: Not triggered")
        fi
    else
        mp_issues+=("Protection State: Not triggered (no protection.json)")
    fi

    # =========================================================================
    # 3. Permanent Ban Stats (from permanent_bans.json or daemon IPC)
    # =========================================================================
    # v1.242: empty = not read yet; a value that nobody could read is printed as UNKNOWN, not 0.
    local total_bans="" protected_bans="" evictable_bans=""

    # Try IPC first (more accurate, includes runtime state)
    if [[ -S "$socket_path" ]] && command -v socat >/dev/null 2>&1; then
        local ban_response
        ban_response=$(echo '{"method":"permanent_ban_stats","params":{}}' | timeout "${NFTBAN_TIMEOUT_FAST:-5}" socat -t "${NFTBAN_TIMEOUT_FAST:-5}" - "UNIX-CONNECT:$socket_path" 2>/dev/null) || ban_response=""

        if [[ -n "$ban_response" ]] && command -v jq >/dev/null 2>&1; then
            local ban_success
            ban_success=$(echo "$ban_response" | jq -r '.success // false' 2>/dev/null)
            if [[ "$ban_success" == "true" ]]; then
                total_bans=$(echo "$ban_response" | jq -r '.data.total // empty' 2>/dev/null)
                protected_bans=$(echo "$ban_response" | jq -r '.data.protected // empty' 2>/dev/null)
                evictable_bans=$(echo "$ban_response" | jq -r '.data.evictable // empty' 2>/dev/null)
            fi
        fi
    fi

    # Fall back to reading the file directly if IPC failed
    if [[ -z "$total_bans" || "$total_bans" == 0 ]]; then
        IFS=' ' read -r total_bans protected_bans < <(nftban_permanent_ban_counts "$permanent_bans_file") || true
        [[ "$total_bans" == 0 ]] && evictable_bans=0
        if [[ "$total_bans" =~ ^[1-9] ]]; then
            # Evictable = not protected and older than 30 days
            local now_ts thirty_days_ago
            now_ts=$(nftban_timestamp_unix)
            thirty_days_ago=$((now_ts - 30*24*60*60))
            evictable_bans=$(jq -r --argjson cutoff "$thirty_days_ago" \
                '[.bans[] | select(.protected != true) | select((.added_at | fromdateiso8601 // 0) < $cutoff)] | length // 0' \
                "$permanent_bans_file" 2>/dev/null) || evictable_bans=""
        fi
    fi
    [[ "$protected_bans" =~ ^[0-9]+$ ]] || protected_bans=UNKNOWN
    [[ "$evictable_bans" =~ ^[0-9]+$ ]] || evictable_bans=UNKNOWN

    mp_issues+=("Permanent Bans: Total=$total_bans, Protected=$protected_bans, Evictable=$evictable_bans")

    # =========================================================================
    # 4. CIDR Limit for Server Tier
    # =========================================================================
    local total_ram_kb cidr_limit tier_name
    total_ram_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo "0")
    local total_ram_gb=$(( total_ram_kb / 1024 / 1024 ))

    if [[ $total_ram_gb -le 4 ]]; then
        cidr_limit=75000
        tier_name="small (<=4GB RAM)"
    elif [[ $total_ram_gb -le 8 ]]; then
        cidr_limit=100000
        tier_name="medium (4-8GB RAM)"
    else
        cidr_limit=150000
        tier_name="large (>8GB RAM)"
    fi

    mp_issues+=("CIDR Limit: $cidr_limit (tier: $tier_name)")

    # =========================================================================
    # Store results
    # =========================================================================
    if [[ $status -eq $HEALTH_ERROR ]]; then
        NFTBAN_HEALTH_ERRORS+=("Memory Protection: Critical pressure or protection issues")
    elif [[ $status -eq $HEALTH_WARNING ]]; then
        NFTBAN_HEALTH_WARNINGS+=("Memory Protection: Elevated pressure or protection active")
    fi

    NFTBAN_HEALTH_ISSUES["memory_protection"]=$(IFS=$'\n'; echo "${mp_issues[*]}")
    NFTBAN_HEALTH_RESULTS["memory_protection"]=$status
    return "$status"
}

# =============================================================================
# POLKIT AUTHORIZATION CHECK
# =============================================================================

nftban_health_check_polkit() {
    # Check Polkit authorization rules installation
    # Args: $1 = auto_heal (1 to auto-fix, 0 to just report)
    # Returns: 0=OK, 1=Warning, 2=Error (CRITICAL security violation)

    local auto_heal="${1:-0}"
    local status=$HEALTH_OK
    local polkit_issues=()

    # Check if Polkit is available on the system
    # Polkit is required for non-root privilege separation
    # Root-only deployments can operate without polkit
    if ! command -v pkaction >/dev/null 2>&1; then
        polkit_issues+=("Polkit not installed - privilege separation unavailable")
        polkit_issues+=("FIX (Debian/Ubuntu): apt install polkitd  (or policykit-1 on older releases)")
        polkit_issues+=("FIX (RHEL/Rocky/Fedora): dnf install polkit")
        polkit_issues+=("FIX (openSUSE/SLES): zypper install polkit")
        # Downgrade to WARNING if running as root (polkit optional for root)
        if [[ $EUID -eq 0 ]]; then
            polkit_issues+=("INFO: Running as root - polkit is optional unless enabling group access")
            status=$HEALTH_WARNING
        else
            polkit_issues+=("ERROR: Non-root execution requires polkit for privilege separation")
            status=$HEALTH_ERROR
        fi
    else
        # Check if NFTBAN systemd authorization rules are installed (v1.0.19+ naming)
        local polkit_rules_dir="${NFTBAN_POLKIT_RULES_DIR:-$(nftban_distro_get_polkit_dir 2>/dev/null || echo "")}"

        # v1.24.0: If primary path misses, try alternate DEB/RPM paths
        if [[ -n "$polkit_rules_dir" ]] && [[ ! -f "${polkit_rules_dir}/10-nftban-systemd.rules" ]]; then
            for _alt_dir in /usr/share/polkit-1/rules.d /etc/polkit-1/rules.d; do
                if [[ -f "${_alt_dir}/10-nftban-systemd.rules" ]]; then
                    polkit_rules_dir="$_alt_dir"
                    break
                fi
            done
        fi

        # The rules directory is closed for other accounts on some systems: not seen is not missing.
        if [[ $EUID -ne 0 && ! -f "${polkit_rules_dir}/10-nftban-systemd.rules" ]]; then
            local _pd
            for _pd in "$polkit_rules_dir" /usr/share/polkit-1/rules.d /etc/polkit-1/rules.d; do
                [[ -d "$_pd" && ! -x "$_pd" ]] || continue
                NFTBAN_HEALTH_ISSUES["polkit"]="UNKNOWN: this account cannot read $_pd, so the polkit rules were NOT checked (as root: nftban health diagnostics)"
                NFTBAN_HEALTH_RESULTS["polkit"]=${HEALTH_UNKNOWN:-6}
                return "${HEALTH_UNKNOWN:-6}"
            done
        fi

        local polkit_systemd_rules="${polkit_rules_dir}/10-nftban-systemd.rules"
        if [[ ! -f "$polkit_systemd_rules" ]]; then
            polkit_issues+=("CRITICAL: Polkit systemd rules missing at $polkit_systemd_rules")
            polkit_issues+=("This violates NFTBAN security model - privilege separation not functional!")
            polkit_issues+=("Members of the nftban group cannot manage NFTBan services while it is missing")
            polkit_issues+=("FIX (as root): reinstall the nftban package (it ships the polkit rules)")
            status=$HEALTH_ERROR
        else
            # Verify file permissions using shared helper
            local perms
            perms=$(nftban_file_perms "$polkit_systemd_rules")
            if [[ "$perms" != "644" ]]; then
                polkit_issues+=("Polkit systemd rules have wrong permissions: $perms (should be 644)")
                status=$HEALTH_WARNING
            fi
        fi

        # Check if NFTBAN Auditor authorization rules are installed (v1.0.19+)
        local polkit_auditor_rules="${polkit_rules_dir}/20-nftban-auditor.rules"
        if [[ ! -f "$polkit_auditor_rules" ]]; then
            polkit_issues+=("WARNING: Polkit auditor rules missing at $polkit_auditor_rules")
            polkit_issues+=("Members of the nftban-auditor group cannot run inventory helpers while it is missing")
            polkit_issues+=("FIX (as root): reinstall the nftban package (it ships the polkit rules)")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        else
            # Verify file permissions using shared helper
            local perms
            perms=$(nftban_file_perms "$polkit_auditor_rules")
            if [[ "$perms" != "644" ]]; then
                polkit_issues+=("Polkit auditor rules have wrong permissions: $perms (should be 644)")
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            fi
        fi

        # NOTE: the nftban-panel polkit tier (30-nftban-panel.rules) was retired in
        # v1.137. A missing panel rule is no longer a WARNING/DEGRADED condition;
        # the model is now two-tier (nftban operator + nftban-auditor read-only).

        # Check if polkit service is running (using shared library)
        if command -v systemctl >/dev/null 2>&1; then
            local polkit_service="polkit"
            # Use distro config if available
            if declare -F nftban_distro_get_service >/dev/null 2>&1; then
                polkit_service=$(nftban_distro_get_service polkit)
                [[ -z "$polkit_service" ]] && polkit_service="polkit"
            fi

            if ! nftban_service_is_active "$polkit_service"; then
                if [[ "$auto_heal" == "1" ]]; then
                    if nftban_service_start "$polkit_service"; then
                        polkit_issues+=("Polkit service was stopped - AUTO-HEALED: started successfully")
                        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
                    else
                        polkit_issues+=("Polkit service not running (optional for minimal installs)")
                        polkit_issues+=("Only needed if non-root users manage services")
                        [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
                    fi
                else
                    polkit_issues+=("Polkit service not running (optional for minimal installs)")
                    polkit_issues+=("Only needed if non-root users manage services")
                    polkit_issues+=("FIX (as root): systemctl start $polkit_service")
                    [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
                fi
            fi
        fi
    fi

    # Store results
    if [[ ${#polkit_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["polkit"]="${polkit_issues[*]}"
        if [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("Polkit issues: ${polkit_issues[*]}")
        else
            NFTBAN_HEALTH_WARNINGS+=("Polkit issues: ${polkit_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["polkit"]=$status
    return $status
}

# =============================================================================
# SYSTEMD HARDENING CHECK
# =============================================================================

nftban_health_check_systemd_hardening() {
    # Check systemd service hardening (NoNewPrivileges, security scores)
    # Returns: 0=OK, 1=Warning, 2=Error, 3=Critical

    local status=$HEALTH_OK
    local hardening_issues=()

    # =========================================================================
    # CHECK 1: Scan all NFTBan systemd units for NoNewPrivileges=false
    # =========================================================================

    local units_with_nnp_false=()
    local systemd_unit_paths=(
        "/etc/systemd/system"
        "/usr/lib/systemd/system"
        "/lib/systemd/system"
    )

    # Find all nftban*.service files
    local nftban_units=()
    for unit_path in "${systemd_unit_paths[@]}"; do
        if [[ -d "$unit_path" ]]; then
            while IFS= read -r -d '' unit_file; do
                nftban_units+=("$unit_file")
            done < <(find "$unit_path" -maxdepth 1 -name 'nftban*.service' -type f -print0 2>/dev/null)
        fi
    done

    # Scan all units for NoNewPrivileges=false (one grep; it names the files that match)
    if [[ ${#nftban_units[@]} -gt 0 ]]; then
        while IFS= read -r unit_file; do
            units_with_nnp_false+=("${unit_file##*/}")
        done < <(grep -lE '^\s*NoNewPrivileges\s*=\s*false\s*$' "${nftban_units[@]}" 2>/dev/null || true)
    fi

    # Report NoNewPrivileges=false findings
    if [[ ${#units_with_nnp_false[@]} -gt 0 ]]; then
        hardening_issues+=("CRITICAL: ${#units_with_nnp_false[@]} systemd service(s) have NoNewPrivileges=false")
        hardening_issues+=("  └─ This allows privilege escalation via setuid/setcap executables")
        for unit in "${units_with_nnp_false[@]}"; do
            hardening_issues+=("  └─ $unit")
        done
        hardening_issues+=("  └─ FIX: Set NoNewPrivileges=yes in all units")
        status=$HEALTH_CRITICAL
    fi

    # =========================================================================
    # CHECK 2: Run systemd-analyze security on key services
    # =========================================================================

    if command -v systemd-analyze >/dev/null 2>&1; then
        # Key security-sensitive services to check
        local key_services=(
            "nftban-maintenance.service"
            "nftband.service"
        )

        local poor_scores=()
        for service in "${key_services[@]}"; do
            # Check if service exists
            if systemctl list-unit-files "$service" &>/dev/null; then
                # Run systemd-analyze security (extract exposure score)
                local score_output
                score_output=$(systemd-analyze security "$service" 2>/dev/null | grep -E '^→ Overall exposure level:' | head -1)

                if [[ -n "$score_output" ]]; then
                    # Extract exposure level (SAFE, OK, MEDIUM, EXPOSED, UNSAFE)
                    local exposure_level
                    exposure_level=$(echo "$score_output" | awk '{print $NF}')

                    # Warn on EXPOSED or UNSAFE
                    if [[ "$exposure_level" == "EXPOSED" || "$exposure_level" == "UNSAFE" ]]; then
                        poor_scores+=("$service: $exposure_level")
                    fi
                fi
            fi
        done

        if [[ ${#poor_scores[@]} -gt 0 ]]; then
            hardening_issues+=("WARNING: ${#poor_scores[@]} service(s) have poor systemd security scores")
            for score in "${poor_scores[@]}"; do
                hardening_issues+=("  └─ $score")
            done
            hardening_issues+=("  └─ Run: systemd-analyze security <service> for details")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    fi

    # =========================================================================
    # Store results
    # =========================================================================

    if [[ ${#hardening_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["systemd_hardening"]="${hardening_issues[*]}"
        if [[ $status -eq $HEALTH_CRITICAL ]]; then
            NFTBAN_HEALTH_ERRORS+=("CRITICAL systemd hardening issues: ${hardening_issues[*]}")
        elif [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("systemd hardening issues: ${hardening_issues[*]}")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("systemd hardening warnings: ${hardening_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["systemd_hardening"]=$status
    return $status
}

# =============================================================================
# SSH PORT CHECK
# =============================================================================

nftban_health_check_ssh_port() {
    # Check and (auto_heal=1 only) auto-update SSH port whitelist
    # Args: $1 = auto_heal (1 = may fix, anything else = report only)
    # Returns: 0=OK, 1=Warning (mismatch reported or auto-fixed), 2=Error (couldn't fix)
    #
    # v1.236 BUG-STATUS-HEALTH-SSH-PORT-AUTOFIX-WRITES-WITHOUT-AUTHORITY (D3): this ran
    # from every read (`nftban status --json`, health brief/summary/nagios/--quiet, all
    # with auto_heal=0) and rewrote ports.d/00-ssh.conf, ran `nft add/delete element`
    # on tcp_ports_in/ssh_ports and rewrote ssh_port_active.state, gated only by table
    # readiness. A read now reports the mismatch and changes nothing. The fix runs with
    # auto_heal=1 (`nftban health --fix`, the auto-heal health timer) and with firewall
    # authority; the maintenance cycle (every 15 min, step 1) keeps its own SSH-port
    # lockout prevention unchanged.
    local auto_heal="${1:-0}"

    local status=$HEALTH_OK
    local ssh_issues=()

    # State file to track the currently active SSH port (for cleanup)
    local ssh_port_active="${NFTBAN_DATA_DIR}/state/ssh_port_active.state"

    # v1.145 PR-B: detect the full SSH-port union (ListenAddress-aware,
    # multi-port) instead of scalar head -1. ssh_ports_union drives both-set
    # firewall enforcement below; current_ssh_port is the primary for the
    # single-value ports.d write / mismatch messages (display/back-compat).
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_port_detect.sh" 2>/dev/null || true
    local ssh_ports_union=()
    if declare -f nftban_detect_ssh_ports >/dev/null 2>&1; then
        mapfile -t ssh_ports_union < <(nftban_detect_ssh_ports 2>/dev/null || true)
    fi
    [[ ${#ssh_ports_union[@]} -eq 0 ]] && ssh_ports_union=(22)
    local current_ssh_port="${ssh_ports_union[0]}"

    # Check current whitelisted SSH port in config
    local config_ssh_port=""
    if [[ -f "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" ]]; then
        config_ssh_port=$(grep -oP '^\d+' "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" 2>/dev/null | head -1)
    fi

    # Get old SSH port from state (for cleanup)
    local old_ssh_port=""
    if [[ -f "$ssh_port_active" ]]; then
        old_ssh_port=$(cat "$ssh_port_active" 2>/dev/null || echo "")
        # Validate it's a number and different from current
        if [[ -z "$old_ssh_port" ]] || ! [[ "$old_ssh_port" =~ ^[0-9]+$ ]] || [[ "$old_ssh_port" == "$current_ssh_port" ]]; then
            old_ssh_port=""
        fi
    fi

    # Compare and auto-update if needed
    # Authority for the write branch (fail closed when the decision cannot be loaded).
    local _ssh_fix_authority="DENIED not-evaluated"
    if [[ "$auto_heal" == "1" && "$current_ssh_port" != "$config_ssh_port" ]]; then
        if declare -F nftban_firewall_authority >/dev/null 2>&1; then
            _ssh_fix_authority="$(nftban_firewall_authority 2>/dev/null || true)"
        else
            _ssh_fix_authority="$( (source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 && nftban_firewall_authority) 2>/dev/null || true)"
        fi
        [[ -n "$_ssh_fix_authority" ]] || _ssh_fix_authority="DENIED check-unavailable"
    fi

    if [[ "$current_ssh_port" != "$config_ssh_port" && "$auto_heal" != "1" ]]; then
        ssh_issues+=("SSH port mismatch: sshd_config=$current_ssh_port, nftban=$config_ssh_port")
        ssh_issues+=("NOT CHANGED (read-only check). Applied by the maintenance cycle (every 15 min), or now with: nftban health --fix (or: nftban health diagnostics --auto-heal)")
        status=$HEALTH_WARNING
    elif [[ "$current_ssh_port" != "$config_ssh_port" && "$_ssh_fix_authority" != GRANTED* ]]; then
        ssh_issues+=("SSH port mismatch: sshd_config=$current_ssh_port, nftban=$config_ssh_port")
        ssh_issues+=("NOT CHANGED: no firewall authority (${_ssh_fix_authority})")
        status=$HEALTH_WARNING
    elif [[ "$current_ssh_port" != "$config_ssh_port" ]]; then
        ssh_issues+=("SSH port mismatch: sshd_config=$current_ssh_port, nftban=$config_ssh_port")

        # Auto-fix: Update the SSH port config (format: PORT/PROTOCOL)
        if mkdir -p "${NFTBAN_CONFIG_DIR}/ports.d" 2>/dev/null; then
            cat > "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" << EOF
# SSH port auto-updated by health check ($(nftban_timestamp))
# Port format: PORT/PROTOCOL where PROTOCOL = T/tcp, U/udp, or B/both
$current_ssh_port/T
EOF
            chown nftban:nftban "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" 2>/dev/null || true
            chmod 644 "${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf" 2>/dev/null || true

            ssh_issues+=("AUTO-FIXED: Updated SSH port to $current_ssh_port in ${NFTBAN_CONFIG_DIR}/ports.d/00-ssh.conf")

            # v1.48.0: Direct nft commands with verification (replaces unreliable IPC)
            # IPC add/delete was fire-and-forget — claimed success without verifying.
            # Direct nft commands give immediate feedback and guaranteed state change.
            # v1.145 PR-C2: live apply-readiness re-probe (table + tcp_ports_in +
            # ssh_ports), add EVERY detected SSH port to BOTH sets (IPv4+IPv6),
            # then VERIFY the kernel actually carries the port — do NOT trust the
            # `nft add` return code (it is non-zero when the element already
            # exists). Success = verified kernel state, never a blind claim.
            local _hstate _add_ok=false _sp _set
            _hstate=$(nftban_ssh_apply_state "${NFTBAN_TABLE_IPV4}" 2>/dev/null || echo no-table)
            if [[ "$_hstate" == "ready" ]]; then
                for _sp in "${ssh_ports_union[@]}"; do
                    for _set in tcp_ports_in ssh_ports; do
                        nftban_nft_write add element ${NFTBAN_TABLE_IPV4} "$_set" "{ $_sp }" 2>/dev/null || true
                        nftban_nft_write add element ${NFTBAN_TABLE_IPV6} "$_set" "{ $_sp }" 2>/dev/null || true
                    done
                done

                if nftban_ssh_port_in_both_sets "${NFTBAN_TABLE_IPV4}" "$current_ssh_port"; then
                    _add_ok=true
                    ssh_issues+=("AUTO-FIXED: SSH port(s) ${ssh_ports_union[*]} verified in tcp_ports_in + ssh_ports")
                else
                    ssh_issues+=("FAILED: SSH port $current_ssh_port not confirmed in both sets — run: nftban firewall reload")
                fi

                # THEN: Remove old port — only if it is NOT a current listener
                # (absent from the detected union) and NOT the active SSH_CLIENT
                # session port. Remove from BOTH sets (parity). v1.145 PR-B:
                # conservative removal; apply-verification hardening = PR-C.
                if [[ -n "$old_ssh_port" ]] && [[ "$_add_ok" == "true" ]]; then
                    local _active_ssh_port="${SSH_CLIENT:-}"; _active_ssh_port="${_active_ssh_port##* }"; local _old_listener=0 _u
                    for _u in "${ssh_ports_union[@]}"; do
                        if [[ "$_u" == "$old_ssh_port" ]]; then _old_listener=1; break; fi
                    done
                    if [[ "$_old_listener" -eq 0 && "$old_ssh_port" != "${_active_ssh_port:-}" ]]; then
                        local _del_ok=false _dset
                        for _dset in tcp_ports_in ssh_ports; do
                            if nftban_nft_write delete element ${NFTBAN_TABLE_IPV4} "$_dset" "{ $old_ssh_port }" 2>/dev/null; then
                                _del_ok=true
                            fi
                            nftban_nft_write delete element ${NFTBAN_TABLE_IPV6} "$_dset" "{ $old_ssh_port }" 2>/dev/null || true
                        done
                        if [[ "$_del_ok" == "true" ]]; then
                            ssh_issues+=("AUTO-FIXED: Stale old port $old_ssh_port removed from tcp_ports_in + ssh_ports")
                        fi
                    else
                        ssh_issues+=("INFO: Kept old port $old_ssh_port (still a listener or active SSH session)")
                    fi
                fi
            elif [[ "$_hstate" == "no-sets" ]]; then
                ssh_issues+=("WARNING: nftban set-driven schema (tcp_ports_in/ssh_ports) not loaded — config updated but NOT applied. Run: nftban firewall reload")
            else
                ssh_issues+=("Action required: nftban firewall table absent — config updated but NOT applied. Run: nftban firewall reload")
            fi

            status=$HEALTH_WARNING  # Warning — port was changed
        else
            ssh_issues+=("FAILED to auto-fix: Cannot write to ${NFTBAN_CONFIG_DIR}/ports.d/")
            status=$HEALTH_ERROR
        fi
    fi

    # Update the active SSH port state file (tracks what port is currently in use).
    # v1.236 D3: only on the fix path; a read must not move the state maintenance
    # uses to find the old port to clean up.
    if [[ "$auto_heal" == "1" ]] && mkdir -p "${NFTBAN_DATA_DIR}/state" 2>/dev/null; then
        echo "$current_ssh_port" > "${ssh_port_active}.tmp" 2>/dev/null && mv -f "${ssh_port_active}.tmp" "$ssh_port_active" 2>/dev/null || true
    fi

    # Verify SSH port is actually in nftables (v0.7.3: check IPv4 table)
    if nft list table ${NFTBAN_TABLE_IPV4} >/dev/null 2>&1; then
        # v1.24.0: Break pipeline to avoid pipefail false positive
        local nft_tcp_ports
        local _ports_readable=true
        nft_tcp_ports=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV4} tcp_ports_in 2>/dev/null) || {
            nft_tcp_ports=""; _ports_readable=false
        }
        if [[ "$_ports_readable" != "true" ]]; then
            # The enclosing branch already proved the table exists, so this is a
            # read failure, not an absent set. Staying silent here reported an
            # unverified SSH port exactly like a verified one.
            ssh_issues+=("UNKNOWN: could not read tcp_ports_in — SSH port $current_ssh_port NOT verified in nftables")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
        # v1.25.0: Only check elements section — empty set has no "elements" line
        # grep against full nft output could false-match on metadata or fail on empty set
        if [[ -n "$nft_tcp_ports" ]] && echo "$nft_tcp_ports" | grep >/dev/null "elements"; then
            if ! echo "$nft_tcp_ports" | grep -w >/dev/null "$current_ssh_port"; then
                ssh_issues+=("WARNING: SSH port $current_ssh_port NOT in nftables tcp_ports_in set")
                ssh_issues+=("Fix: nftban firewall reload")
                status=$HEALTH_ERROR
            fi

            # Check for stale old SSH port in firewall (cleanup detection)
            if [[ -n "$old_ssh_port" ]]; then
                if echo "$nft_tcp_ports" | grep -w >/dev/null "$old_ssh_port"; then
                    ssh_issues+=("CLEANUP: Old SSH port $old_ssh_port still in firewall tcp_ports_in set")
                    ssh_issues+=("Run 'nftban firewall reload' to remove old port")
                    [[ $status -eq $HEALTH_OK ]] && status=$HEALTH_WARNING
                fi
            fi
        elif [[ -n "$nft_tcp_ports" ]]; then
            # Set exists but has no elements — SSH port definitely missing
            ssh_issues+=("WARNING: SSH port $current_ssh_port NOT in nftables tcp_ports_in set (set empty)")
            ssh_issues+=("Fix: nftban firewall reload")
            status=$HEALTH_ERROR
        fi
    fi

    # Store results
    if [[ ${#ssh_issues[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_ISSUES["ssh_port"]="${ssh_issues[*]}"
        if [[ $status -eq $HEALTH_ERROR ]]; then
            NFTBAN_HEALTH_ERRORS+=("SSH port issues: ${ssh_issues[*]}")
        else
            NFTBAN_HEALTH_WARNINGS+=("SSH port issues: ${ssh_issues[*]}")
        fi
    fi

    NFTBAN_HEALTH_RESULTS["ssh_port"]=$status
    return $status
}

# =============================================================================
# NFT SCHEMA VALIDATION CHECK
# =============================================================================

nftban_health_check_nft_schema() {
    # Validate nftables structure against canonical schema
    # Checks: tables, sets, chains, set types/flags, rule order
    # Returns: 0=OK, 1=Warning, 2=Error

    local status=$HEALTH_OK
    local schema_issues=()
    local output

    # Ensure nft command is available
    if ! command -v nft &>/dev/null; then
        schema_issues+=("nft command not found - cannot validate schema")
        NFTBAN_HEALTH_RESULTS["nft_schema"]=$HEALTH_WARNING
        NFTBAN_HEALTH_WARNINGS+=("NFT Schema: nft command not available")
        return 1
    fi

    # Ensure schema is loaded
    if ! declare -f nftban_nft_validate_tables >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" ]]; then
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" 2>/dev/null || {
                schema_issues+=("Cannot load nft_schema.sh")
                NFTBAN_HEALTH_RESULTS["nft_schema"]=$HEALTH_WARNING
                NFTBAN_HEALTH_WARNINGS+=("NFT Schema: Cannot load schema module")
                return 1
            }
        else
            schema_issues+=("nft_schema.sh not found")
            NFTBAN_HEALTH_RESULTS["nft_schema"]=$HEALTH_WARNING
            NFTBAN_HEALTH_WARNINGS+=("NFT Schema: Schema module not installed")
            return 1
        fi
    fi

    if _nftban_health_kernel_refused; then
        NFTBAN_HEALTH_ISSUES["nft_schema"]="$_NFTBAN_HEALTH_REFUSED_TEXT"
        NFTBAN_HEALTH_RESULTS["nft_schema"]=${HEALTH_UNKNOWN:-6}
        return "${HEALTH_UNKNOWN:-6}"
    fi

    local errors=0
    # One read of the two tables for the set, chain and flag checks below.
    local _NFTBAN_NFT_FACTS
    _NFTBAN_NFT_FACTS=$(_nftban_nft_table_facts)

    # 1. Validate tables exist
    if output=$(nftban_nft_validate_tables 2>&1); then
        schema_issues+=("Tables: OK")
    else
        schema_issues+=("Tables: FAILED - $output")
        errors=$((errors + 1))
    fi

    # 2. Validate sets exist
    if output=$(nftban_nft_validate_sets 2>&1); then
        schema_issues+=("Sets: OK")
    else
        schema_issues+=("Sets: FAILED - $output")
        errors=$((errors + 1))
    fi

    # 3. Validate chains
    if output=$(nftban_nft_validate_chains 2>&1); then
        schema_issues+=("Chains: OK")
    else
        schema_issues+=("Chains: FAILED - $output")
        errors=$((errors + 1))
    fi

    # 4. Validate set types and flags
    if output=$(nftban_nft_validate_set_flags 2>&1); then
        schema_issues+=("Set flags: OK")
    else
        schema_issues+=("Set flags: WARNING - $output")
    fi

    # 5. SECURITY-CRITICAL: Validate rule order (blacklist before established)
    if output=$(nftban_nft_validate_rule_order 2>&1); then
        schema_issues+=("Rule order: OK (blacklist before established)")
    else
        schema_issues+=("CRITICAL: Rule order incorrect - $output")
        errors=$((errors + 1))
        status=$HEALTH_CRITICAL
    fi

    # 6. Check for deprecated tables
    local existing_tables
    existing_tables=$(nft list tables 2>/dev/null)
    for deprecated_table in "${!NFTBAN_DEPRECATED_TABLES[@]}"; do
        if echo "$existing_tables" | grep >/dev/null "^table ${deprecated_table}$"; then
            schema_issues+=("Legacy table present: ${deprecated_table}")
        fi
    done

    # Set status
    if [[ $status -ne $HEALTH_CRITICAL ]]; then
        if [[ $errors -gt 0 ]]; then
            status=$HEALTH_ERROR
        fi
    fi

    # Store results
    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_ISSUES["nft_schema"]="${schema_issues[*]}"
    if [[ $status -ge $HEALTH_ERROR ]]; then
        NFTBAN_HEALTH_ERRORS+=("NFT Schema: $errors validation errors")
    elif [[ $status -eq $HEALTH_WARNING ]]; then
        NFTBAN_HEALTH_WARNINGS+=("NFT Schema: validation warnings")
    fi

    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["nft_schema"]=$status
    return $status
}

# =============================================================================
# SET SIZE HEALTH MONITORING (v1.35.0)
# =============================================================================
# Warns when nftables sets approach sizes that cause performance degradation.
# Interval sets (blacklist_ipv4/ipv6) are O(n) — slow at 100K+, critical at 500K+.
# Hash sets (blacklist_manual_*) are O(1) — no scaling concern.

nftban_health_check_set_sizes() {
    local status=$HEALTH_OK
    local set_issues=()

    # Read from daemon cache (fast) or fall back to nft (slow)
    local cache_file="${NFTBAN_RUN_DIR:-/run/nftban}/set_counts.json"
    local -A set_counts=()

    if [[ -f "$cache_file" ]] && command -v jq &>/dev/null; then
        # v1.235: the daemon writes {"timestamp":…,"sets":{"<name>":{"count":N,…}}}
        # (internal/stats/set_counters.go SetCountSnapshot). The top-level keys were read
        # before, so no set name ever matched and every size defaulted to 0: scale
        # warnings could never fire on a host running the daemon. A cache that cannot be
        # parsed leaves set_counts empty, and every set below then reads UNKNOWN, never 0.
        local _cache_rows key val
        if _cache_rows=$(jq -r '.sets | to_entries[] | "\(.key)=\(.value.count)"' "$cache_file" 2>/dev/null); then
            while IFS='=' read -r key val; do
                [[ -n "$key" ]] && set_counts["$key"]="$val"
            done <<<"$_cache_rows"
        fi
    else
        # Fallback: query kernel directly for key sets
        for set_name in blacklist_ipv4 blacklist_ipv6 blacklist_manual_ipv4 blacklist_manual_ipv6 whitelist_ipv4 whitelist_ipv6; do
            local family="ip"
            [[ "$set_name" == *_ipv6 ]] && family="ip6"
            local count
            # A failed dump is not a small set. Counting commas on empty output
            # reported a 500k set as healthily small, which is the one thing this
            # threshold check exists to catch.
            local _raw
            if _raw=$(nft list set "$family" nftban "$set_name" 2>/dev/null) && nftban_has_non_whitespace "$_raw"; then
                count=$(printf '%s' "$_raw" | grep -c ',' || true)
                count=${count:-0}
            else
                count="UNKNOWN"
            fi
            set_counts["$set_name"]="$count"
        done
    fi

    # Check interval sets (O(n) performance concern)
    for set_name in blacklist_ipv4 blacklist_ipv6; do
        local count="${set_counts[$set_name]:-UNKNOWN}"   # absent = unmeasured, not 0
        if [[ ! "$count" =~ ^[0-9]+$ ]]; then
            # Unmeasured is not small. Comparing UNKNOWN numerically would both
            # error and silently pass the threshold.
            set_issues+=("UNKNOWN: $set_name size could not be measured — scale thresholds NOT evaluated")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            continue
        fi
        if [[ "$count" -ge 500000 ]]; then
            set_issues+=("CRITICAL: $set_name has ${count} elements (CRITICAL_SCALE) — expect 20-30s per query")
            status=$HEALTH_CRITICAL
        elif [[ "$count" -ge 100000 ]]; then
            set_issues+=("WARNING: $set_name has ${count} elements (HUGE) — ban operations may take 10-60s")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    done

    # Check whitelist sets (should be small)
    for set_name in whitelist_ipv4 whitelist_ipv6; do
        local count="${set_counts[$set_name]:-UNKNOWN}"   # absent = unmeasured, not 0
        if [[ ! "$count" =~ ^[0-9]+$ ]]; then
            set_issues+=("UNKNOWN: $set_name size could not be measured — whitelist size NOT evaluated")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            continue
        fi
        if [[ "$count" -ge 10000 ]]; then
            set_issues+=("WARNING: $set_name has ${count} elements — whitelists should be small for performance")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        fi
    done

    # Store results
    if [[ ${#set_issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_ISSUES["set_sizes"]="${set_issues[*]}"
        if [[ $status -ge $HEALTH_CRITICAL ]]; then
            NFTBAN_HEALTH_ERRORS+=("Set sizes: ${set_issues[*]}")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Set sizes: ${set_issues[*]}")
        fi
    fi

    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["set_sizes"]=$status
    return $status
}

# =============================================================================
# LIMITER CAPACITY CHECK (v1.228.6)
# =============================================================================
# The meter-capacity incident (2026-08-04) was invisible to every health
# surface: four resolvers served DNS outages from saturated 65535-cap rate
# state and no check reported anything. v1.228.6 converts the meters to
# explicit named dynamic sets; this check makes their occupancy observable:
#   >=95% fill  CRITICAL  (saturation: NEW sources take the fallthrough verdict)
#               WARNING   for a FAIL_OPEN limiter (below): coverage reduced,
#                         traffic not affected (v1.240,
#                         BUG-HEALTH-LIMITER-CAPACITY-IGNORES-FAIL-OPEN-POLICY-SAYS-FALLTHROUGH)
#   >=80% fill  WARNING   (near-capacity)
#   dynamic set with NO timeout  WARNING  (unbounded legacy limiter — the
#   runtime did not converge to the bounded v1.228.6 definitions; a rebuild
#   recreates them; its fill level is reported too), except a connection-count set (ct count): its entries end
#   with the connections, the shipped rules define it without a timeout on
#   purpose (lib/nftban_connlimit.sh) and a rebuild would create the same set.
#   Its fill level is checked like every other limiter. (v1.242, FLEET-10)
# Measurement: `nft -j` ONLY (text parsing measured false zeros on 5/9 hosts).
# One JSON dump per family — never a per-set enumeration loop.

# The limiters whose at-capacity policy is FAIL_OPEN_VISIBLE in
# scripts/ci/data/nft-limiter-capacity-policy.tsv (that manifest is not shipped;
# health_limiter_fail_open_policy_v1240_test keeps this list equal to its
# FAIL_OPEN rows). At capacity their rule does not match and traffic continues,
# so "fallthrough verdict" would be wrong.
_NFTBAN_LIMITER_FAIL_OPEN="syn_prefix_meter_v6 ddos_prefix_syn ddos_prefix_syn6 http_bot_meter http_bot_meter6 connlimit_ssh_v4 connlimit_ssh_v6 connlimit_http_v4 connlimit_http_v6 connlimit_mail_v4 connlimit_mail_v6 connlimit_dns_v4 connlimit_dns_v6 ddos_syn_rate ddos_syn_rate6 ddos_syn_offenders ddos_syn_offenders6"

nftban_health_check_limiter_capacity() {
    local status=$HEALTH_OK
    local limiter_issues=() usage=""
    # One line per limiter for the renderers: "FAMILY SET ENTRIES SIZE PERCENT" (v1.242).
    export NFTBAN_HEALTH_LIMITER_USAGE=""

    # v1.242: a limiter that was not measured is UNKNOWN; this said OK.
    local _tool
    for _tool in nft jq; do
        command -v "$_tool" &>/dev/null && continue
        NFTBAN_HEALTH_ISSUES["limiter_capacity"]="UNKNOWN: limiter capacity was not checked: $_tool is not installed"
        NFTBAN_HEALTH_RESULTS["limiter_capacity"]=${HEALTH_UNKNOWN:-6}
        return "${HEALTH_UNKNOWN:-6}"
    done

    local family line _dump _rc _out
    for family in ip ip6; do
        # One netlink dump for the whole table. A FAILED dump is not an empty
        # one: `nft` exits non-zero both when the table is genuinely absent and
        # when the read itself could not be performed, and those two must not
        # collapse. Absence is owned by the kernel-parity/boot-safety checks;
        # unreadability has to surface here, because a limiter this check
        # cannot see is exactly the saturated limiter it exists to find.
        _dump=""; _rc=0
        _dump=$(nft -j list table "$family" nftban 2>/dev/null) || _rc=$?
        if [[ $_rc -ne 0 ]]; then
            if declare -f nftban_nft_probe_table >/dev/null 2>&1 &&
               nftban_nft_probe_table "$family" nftban limiter_capacity 2>/dev/null &&
               [[ "$NFTBAN_NFT_PROBE_VERDICT" == "$NFTBAN_NFT_PROBE_ABSENT" ]]; then
                continue   # proven absent — another check owns that verdict
            fi
            limiter_issues+=("UNKNOWN: $family limiter occupancy could not be measured (nft read failed, rc=$_rc) — capacity is NOT established; this is not evidence of healthy limiters")
            continue
        fi

        # No answer from jq tells us NOTHING about occupancy: it is UNKNOWN, not healthy limiters.
        # A document that is not an nft dump is an error in the program below, not an empty answer.
        _out=$(printf '%s' "$_dump" | jq -nr --arg family "$family" --arg fail_open "$_NFTBAN_LIMITER_FAIL_OPEN" '
def ct_count: any(.[]?; type == "object" and has("ct count"));
def has_flag($f): (.flags // []) | if type == "array" then any(.[]; . == $f) else tostring | contains($f) end;
(input | .nftables | if type == "array" then . else error("no nftables array") end) as $objects
# set name -> one entry per rule that fills it: is it a ct count rule?
# (nft 1.0.2 does not print the statement of such a rule: null)
| (reduce ($objects[] | .rule?.expr[]? | objects | .set? | objects) as $w ({};
    .[$w.set // "" | tostring | ltrimstr("@")] += [($w.stmt // []) | if length > 0 then ct_count else null end])) as $fed
| ($fail_open | split(" ")) as $open
| $objects[] | .set? | objects
# Identify a limiter SEMANTICALLY, by the properties that make it one: a
# capacity cap plus per-element expiry. Do NOT gate on the "dynamic" flag
# token — nft 1.0.2 omits it from "nft -j list sets" output (measured on
# srv3, where 13 correctly-bounded limiters reported flags=["timeout"]).
# Gating on the token made every limiter invisible on that version, which
# is the blindness this check was written to end.
| (.name // "?") as $name | (.size // 0) as $size | (.elem // []) as $elems | ($elems | length) as $count
| ((.timeout // 0) != 0 or has_flag("timeout")) as $has_timeout
| $fed[$name] as $rules
| select(has_flag("dynamic") or $rules != null or ($size > 0 and $has_timeout))
# The entries say what they are on every nft version; an empty set is judged by the rules that fill it.
| (if $count > 0 then all($elems[]; type == "object" and ((.elem? // {}) | type == "object" and has("ct count")))
   else $rules != null and all($rules[]; . == true) end) as $conn
| (if $conn then "connections close" elif $has_timeout then "entries expire" else "a rebuild" end) as $until
# no timeout, no entries, and no rule says what would fill it: no state
| select($has_timeout or $conn or $count > 0 or ($rules != null and all($rules[]; . != null)))
| (if $has_timeout or $conn then empty
   else "WARNING: \($family) \($name) is a dynamic limiter WITHOUT timeout (unbounded legacy state, \($count) entries) — run: nftban firewall rebuild" end),
  (if $size > 0 then
     ($count * 100 / $size | floor) as $pct | "\($family) \($name) at \($count)/\($size) (\($pct)%)" as $at
     | "USAGE:\($family) \($name) \($count) \($size) \($pct)",
       # FAIL_OPEN_VISIBLE (scripts/ci/data/nft-limiter-capacity-policy.tsv):
       # at capacity the rule does not match and traffic continues.
       (if $pct >= 95 and any($open[]; . == $name) then
          "WARNING: \($at) — coverage reduced — new sources are not recorded until \($until); traffic is not affected"
        elif $pct >= 95 then "CRITICAL: \($at) — SATURATED: new sources take the fallthrough verdict until \($until)"
        elif $pct >= 80 then "WARNING: \($at) — near capacity" else empty end)
   else empty end)
' 2>/dev/null) || _out="UNKNOWN: $family limiter occupancy could not be measured (unparseable nft JSON) — capacity is NOT established"

        while IFS= read -r line; do
            if [[ "$line" == USAGE:* ]]; then
                usage+="${line#USAGE:}"$'\n'
            elif [[ -n "$line" ]]; then
                limiter_issues+=("$line")
            fi
        done <<<"$_out"
    done
    NFTBAN_HEALTH_LIMITER_USAGE="$usage"

    if [[ ${#limiter_issues[@]} -gt 0 ]]; then
        local issue
        for issue in "${limiter_issues[@]}"; do
            if [[ "$issue" == CRITICAL:* ]]; then
                status=$HEALTH_CRITICAL
            elif [[ "$issue" == WARNING:* || "$issue" == UNKNOWN:* ]]; then
                # UNKNOWN is a WARNING, never OK: an unmeasured limiter is an
                # unproven one. It must never be reported at the same level as
                # a limiter measured and found healthy.
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            fi
        done
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_ISSUES["limiter_capacity"]="${limiter_issues[*]}"
        if [[ $status -ge $HEALTH_CRITICAL ]]; then
            NFTBAN_HEALTH_ERRORS+=("Limiter capacity: ${limiter_issues[*]}")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Limiter capacity: ${limiter_issues[*]}")
        fi
    fi

    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["limiter_capacity"]=$status
    return $status
}

# =============================================================================
# BOOT SAFETY CHECK (v1.50.0)
# =============================================================================
# Verifies that the file nftables.service loads at boot (generated/nftban-boot.nft, named by the
# include line of internal/installer/render/sysconf.go) is placeholder-free and nft-valid.
# If it is not, nftables.service boot/restart fails → no firewall.
# v1.242: up to v1.241 this read /etc/nftban/nftables.conf, which nothing loads at boot since
# v1.229.13. Path, state and validation come from lib/boot_projection.sh. A file that this
# account cannot read (the daily check runs as nftban) or validate is HEALTH_UNKNOWN, never OK.

nftban_health_check_boot_safety() {
    local status=$HEALTH_OK
    local boot_issues=()
    local boot_file="" boot_state="unknown" _lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib"

    declare -F nftban_boot_projection_state >/dev/null 2>&1 || source "$_lib/boot_projection.sh" 2>/dev/null || true
    declare -F nftban_master_switch_on >/dev/null 2>&1 || source "$_lib/service_control.sh" 2>/dev/null || true
    if declare -F nftban_boot_projection_state >/dev/null 2>&1; then
        boot_file="$(nftban_boot_projection_path)"
        boot_state="$(nftban_boot_projection_state "$boot_file" 2>/dev/null)" || boot_state="unknown"
    fi

    # Switched off (or the per-boot bypass): no NFTBan rules at boot is the wanted state.
    local _sw=0
    if declare -F nftban_master_switch_on >/dev/null 2>&1; then
        nftban_master_switch_on >/dev/null 2>&1 || _sw=$?
    fi
    if [[ $_sw -ne 1 ]] && declare -F nftban_emergency_bypass_active >/dev/null 2>&1 \
       && nftban_emergency_bypass_active >/dev/null 2>&1; then
        _sw=1
    fi

    if [[ -n "$boot_file" && -r "$boot_file" ]] && grep -qE '__[A-Z][A-Z0-9_]*__' "$boot_file" 2>/dev/null; then
        # Unrendered placeholders (boot-fatal)
        boot_issues+=("CRITICAL: The boot rules file contains unrendered placeholders — boot will fail!")
        boot_issues+=("  └─ File: $boot_file")
        local _placeholders
        _placeholders=$(grep -oE '__[A-Z][A-Z0-9_]*__' "$boot_file" 2>/dev/null | sort -u | tr '\n' ' ' || true)
        boot_issues+=("  └─ Found: ${_placeholders}")
        boot_issues+=("  └─ FIX: nftban firewall rebuild")
        status=$HEALTH_CRITICAL
    elif [[ "$boot_state" == missing || "$boot_state" == inert ]]; then
        if [[ $_sw -ne 1 ]]; then
            boot_issues+=("WARNING: The boot rules file is ${boot_state}: $boot_file — NFTBan rules will not load at the next boot")
            boot_issues+=("  └─ FIX: nftban firewall render-boot, then: nftban firewall rebuild")
            status=$HEALTH_WARNING
        fi
    elif [[ -z "$boot_file" || ! -r "$boot_file" ]]; then
        boot_issues+=("UNKNOWN: The boot rules file was not read by this account: ${boot_file:-lib/boot_projection.sh not available} (as root: nftban health diagnostics)")
        status=${HEALTH_UNKNOWN:-6}
    else
        local _validate_out _validate_rc=0
        _validate_out=$(nftban_boot_projection_validate "$boot_file" 2>&1) || _validate_rc=$?
        if [[ $_validate_rc -eq 1 ]]; then
            boot_issues+=("CRITICAL: The boot rules file fails nft validation — boot will fail!")
            boot_issues+=("  └─ Error: ${_validate_out}")
            boot_issues+=("  └─ FIX: nftban firewall render-boot, then: nftban firewall rebuild")
            status=$HEALTH_CRITICAL
        elif [[ $_validate_rc -ne 0 ]]; then
            boot_issues+=("UNKNOWN: The boot rules file was not validated: ${_validate_out}")
            status=${HEALTH_UNKNOWN:-6}
        elif [[ "$boot_state" != active ]]; then
            boot_issues+=("WARNING: The boot rules file has no NFTBan table: $boot_file — NFTBan rules will not load at the next boot")
            boot_issues+=("  └─ FIX: nftban firewall rebuild")
            status=$HEALTH_WARNING
        fi
    fi

    if [[ ${#boot_issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_ISSUES["boot_safety"]="${boot_issues[*]}"
        if [[ $status -eq $HEALTH_CRITICAL ]]; then
            NFTBAN_HEALTH_ERRORS+=("Boot safety: ${boot_issues[*]}")
        elif [[ $status -eq $HEALTH_WARNING ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Boot safety: ${boot_issues[*]}")
        fi
    fi

    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["boot_safety"]=$status
    return $status
}

# =============================================================================
# PORTSCAN PLACEMENT CHECK (v1.60.6)
# =============================================================================
# Verifies portscan_detection jump is before SYN meter in input chain.
# If portscan is after the SYN meter, TCP detection is structurally dead
# because the meter accepts all slow SYN traffic before portscan sees it.

# _nftban_health_line_of <variable> <text> <word>: sets the variable to the number of the first line
# that contains the word (as grep -n | head -1), or to nothing.
_nftban_health_line_of() {
    local _line _n=0
    printf -v "$1" ''
    while IFS= read -r _line; do
        _n=$((_n + 1))
        if [[ "$_line" == *"$3"* ]]; then printf -v "$1" '%d' "$_n"; return 0; fi
    done <<< "$2"
    return 0
}

nftban_health_check_portscan_placement() {
    local status=$HEALTH_OK
    local issues=()

    # Only check if portscan is enabled
    local ps_enabled="${PORTSCAN_ENABLED:-false}"
    if [[ "$ps_enabled" != "true" ]]; then
        # shellcheck disable=SC2034
        NFTBAN_HEALTH_RESULTS["portscan_placement"]=$HEALTH_DISABLED
        return $HEALTH_DISABLED
    fi

    local family meter_name chain_rules jump_idx meter_idx
    for family in ip ip6; do
        [[ "$family" == "ip" ]] && meter_name="syn_meter_v4" || meter_name="syn_meter_v6"

        chain_rules=$(nft -a list chain ${family} nftban input 2>/dev/null) || continue

        _nftban_health_line_of jump_idx "$chain_rules" "jump portscan_detection"
        _nftban_health_line_of meter_idx "$chain_rules" "$meter_name"

        if [[ -z "$jump_idx" ]]; then
            issues+=("ERROR: Portscan enabled but ${family} jump rule missing — detection inactive")
            status=$HEALTH_ERROR
        elif [[ -n "$meter_idx" ]] && [[ "$jump_idx" -gt "$meter_idx" ]]; then
            issues+=("ERROR: Portscan ${family} jump AFTER SYN meter — TCP detection dead. Fix: nftban portscan restart")
            status=$HEALTH_ERROR
        fi
    done

    if [[ ${#issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034
        NFTBAN_HEALTH_ISSUES["portscan_placement"]="${issues[*]}"
        NFTBAN_HEALTH_ERRORS+=("Portscan placement: ${issues[*]}")
    fi

    # shellcheck disable=SC2034
    NFTBAN_HEALTH_RESULTS["portscan_placement"]=$status
    return $status
}

# v1.61.0: Verify all placement-sensitive module jumps are before their anchors.
# Modules checked: ddos_sanity, ddos_ban_enforce, ddos_penalty, ddos_prefix,
# ddos_protection (classic), http_bot_guard, portscan_detection, ddos_synproxy.
#
# A module is considered BROKEN if its jump exists but is AFTER its anchor.
# A module is considered MISSING if it is enabled but its jump does not exist.
# Missing anchors indicate chain structure damage (requires rebuild).

nftban_health_check_module_jump_placement() {
    local status=$HEALTH_OK
    local issues=()

    # Module definitions: chain_name|anchor_grep|module_description
    # Only check modules that have jump rules in the input chain
    # v1.62.1: Primary anchors use NFTBAN_ANCHOR comment markers
    local -a modules=(
        "ddos_sanity|NFTBAN_ANCHOR:ANCHOR_TRUSTED|DDoS sanity"
        "ddos_ban_enforce|NFTBAN_ANCHOR:ANCHOR_BAN|DDoS ban enforce"
        "ddos_penalty|NFTBAN_ANCHOR:ANCHOR_ESTABLISHED|DDoS penalty"
        "portscan_detection|NFTBAN_ANCHOR:ANCHOR_DETECT|Portscan detection"
        "ddos_prefix|NFTBAN_ANCHOR:ANCHOR_SERVICE|DDoS prefix"
        "ddos_protection|NFTBAN_ANCHOR:ANCHOR_SERVICE|DDoS classic"
        "http_bot_guard|NFTBAN_ANCHOR:ANCHOR_DETECT|HTTP Bot Guard"   # v1.236: before the SYN-rate accept
        "ddos_synproxy|NFTBAN_ANCHOR:ANCHOR_ESTABLISHED|SYNPROXY"
    )

    local family chain_rules
    for family in ip ip6; do
        chain_rules=$(nft -a list chain ${family} nftban input 2>/dev/null) || continue

        local mod_entry chain anchor_grep desc jump_idx anchor_idx
        for mod_entry in "${modules[@]}"; do
            IFS='|' read -r chain anchor_grep desc <<< "$mod_entry"

            # Find jump position (line number in chain output)
            _nftban_health_line_of jump_idx "$chain_rules" "jump ${chain}"
            _nftban_health_line_of anchor_idx "$chain_rules" "$anchor_grep"

            # Skip if jump does not exist (module may not be enabled)
            [[ -z "$jump_idx" ]] && continue

            if [[ -z "$anchor_idx" ]]; then
                issues+=("ERROR: ${desc} (${family}) jump exists but anchor '${anchor_grep}' missing — chain structure damaged")
                status=$HEALTH_ERROR
            elif [[ "$jump_idx" -gt "$anchor_idx" ]]; then
                issues+=("ERROR: ${desc} (${family}) jump AFTER anchor '${anchor_grep}' — module functionally dead. Fix: rebuild or restart module")
                status=$HEALTH_ERROR
            fi
        done
    done

    if [[ ${#issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034
        NFTBAN_HEALTH_ISSUES["module_jump_placement"]="${issues[*]}"
        NFTBAN_HEALTH_ERRORS+=("Module jump placement: ${issues[*]}")
    fi

    # shellcheck disable=SC2034
    NFTBAN_HEALTH_RESULTS["module_jump_placement"]=$status
    return $status
}

# v1.240 (BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-METER-NEVER-PENALISES): the
# DDoS penalty ladder can be present (chain + sets + jump) and still never
# penalise anyone: its input is the ddos_syn_offenders[6] set (sources over the
# SYN flood rate) and its producer is the maintenance timer's penalty scan.
# Until v1.240 the scan read a meter that did not exist and nothing reported it.
# This check names the cause when either is missing. Not deployed -> DISABLED (5).
nftban_health_check_ddos_penalty_ladder() {
    local status=$HEALTH_OK issues=()
    local chain="${DDOS_PENALTY_CHAIN:-ddos_penalty}"
    local family sfx chain_rules deployed=0 _rc _err
    for family in ip ip6; do
        chain_rules=$(nft list chain "$family" nftban input 2>/dev/null) || continue
        [[ "$chain_rules" == *"jump ${chain}"* ]] && deployed=1
    done
    if [[ $deployed -eq 0 ]]; then
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_RESULTS["ddos_penalty_ladder"]=$HEALTH_DISABLED
        return $HEALTH_DISABLED
    fi

    for family in ip ip6; do
        sfx=""; [[ "$family" == "ip6" ]] && sfx="6"
        _rc=0
        _err=$(nft -j list set "$family" nftban "ddos_syn_offenders${sfx}" 2>&1 >/dev/null) || _rc=$?
        if [[ $_rc -ne 0 ]]; then
            local _msg="${_err:0:200}"
            _msg="${_msg//$'\n'/ }"
            _err="$_msg"
            if [[ "$_err" == *"No such file or directory"* ]]; then
                issues+=("penalty ladder: not working — input set ${family} nftban ddos_syn_offenders${sfx} is absent, no source can be penalised. Fix: nftban ddos reload")
            else
                issues+=("penalty ladder: not working — input set ${family} nftban ddos_syn_offenders${sfx} cannot be read (nft rc=${_rc}: ${_err:0:120})")
            fi
        fi
    done
    if command -v systemctl >/dev/null 2>&1 \
       && ! systemctl is-active --quiet nftban-maintenance.timer 2>/dev/null; then
        issues+=("penalty ladder: not working — nftban-maintenance.timer is not active, the penalty scan does not run")
    fi
    # v1.240 (owner 2026-12-07): a full input set no longer records NEW flooding
    # sources (traffic is not affected). Reduced coverage, not an outage.
    local _s _n
    if command -v jq >/dev/null 2>&1; then
        for _s in "ip ddos_syn_rate" "ip ddos_syn_offenders" "ip6 ddos_syn_rate6" "ip6 ddos_syn_offenders6"; do
            _n=$(nft -j list set "${_s%% *}" nftban "${_s##* }" 2>/dev/null \
                 | jq '[.nftables[]? | select(type == "object" and has("set")) | .set.elem[]?] | length' 2>/dev/null) || _n=""
            if [[ "$_n" =~ ^[0-9]+$ ]] && (( _n * 100 >= 65535 * 95 )); then
                issues+=("penalty ladder input coverage: REDUCED — ${_s} ${_n}/65535, new flooding sources are not recorded until entries expire (traffic is not affected)")
            fi
        done
    fi

    if [[ ${#issues[@]} -gt 0 ]]; then
        status=$HEALTH_WARNING
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_ISSUES["ddos_penalty_ladder"]="${issues[*]}"
        NFTBAN_HEALTH_WARNINGS+=("DDoS ${issues[*]}")
    fi
    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["ddos_penalty_ladder"]=$status
    return $status
}

# v1.63.0: Validate anchor skeleton integrity.
# Checks: all 7 NFTBAN_ANCHOR markers present exactly once per address family,
# and anchor order matches the canonical phase model.

nftban_health_check_anchor_integrity() {
    local status=$HEALTH_OK
    local issues=()

    # v1.84 A2-4: Use Go validator for anchor/structural integrity checks.
    # Replaces shell invariant validator with Go validator findings.
    local _go_validator="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"
    if [[ -x "$_go_validator" ]] && command -v jq >/dev/null 2>&1; then
        # nftban status --json has the validator document of this run already (as root the same call).
        local _val_json=""
        [[ $EUID -ne 0 ]] || _val_json="${_NFTBAN_VALIDATOR_CACHE:-}"
        [[ -n "$_val_json" ]] || _val_json=$("$_go_validator" --json 2>/dev/null || true)
        if [[ -n "$_val_json" ]]; then
            local _val_status
            _val_status=$(echo "$_val_json" | jq -r '.status' 2>/dev/null)
            if [[ "$_val_status" == "degraded" || "$_val_status" == "down" ]]; then
                status=$HEALTH_ERROR
                # Extract structural findings
                local _finding
                while IFS= read -r _finding; do
                    [[ -n "$_finding" ]] && issues+=("$_finding")
                done < <(echo "$_val_json" | jq -r '.findings[] | "\(.code): \(.message)"' 2>/dev/null)
            fi
        else
            issues+=("Go validator returned empty output")
            status=$HEALTH_ERROR
        fi
    else
        issues+=("Go validator not found — anchor integrity check unavailable")
        status=$HEALTH_WARNING
    fi

    if [[ ${#issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034
        NFTBAN_HEALTH_ISSUES["anchor_integrity"]="${issues[*]}"
        NFTBAN_HEALTH_ERRORS+=("Anchor integrity: ${issues[*]}")
    fi

    # shellcheck disable=SC2034
    NFTBAN_HEALTH_RESULTS["anchor_integrity"]=$status
    return $status
}

# v1.65.0 (M-06): Detect config-enabled modules not loaded in kernel.
# Compares what config says is enabled with what nft actually has.
nftban_health_check_kernel_parity() {
    local status=$HEALTH_OK
    local issues=()
    # Module → chain name → config check
    # Format: config_path|config_key|chain_name|label
    local -a module_checks=(
        "conf.d/ddos/main.conf|DDOS_ENABLED|ddos_protection|DDoS Classic"
        "conf.d/portscan/main.conf|PORTSCAN_ENABLED|portscan_detection|Portscan"
    )

    local entry config_rel chain_name label
    local config_val chain_exists

    for entry in "${module_checks[@]}"; do
        IFS='|' read -r config_rel _ chain_name label <<< "$entry"

        # v1.238 D1/D2: the shared module rule (module_authority.sh) — same decision as the rebuild
        # gate and the daemon (was .local-then-base, "true" only, no central file).
        config_val="false"
        local _mod="${config_rel#conf.d/}"; _mod="${_mod%%/*}"
        if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
           || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
            nftban_module_effective_enabled "$_mod" >/dev/null 2>&1 && config_val="true"
        fi

        [[ "$config_val" != "true" ]] && continue

        # Module enabled in config — verify kernel has the chain with rules
        # v1.229.11 (OPEN_NFT_PARSER_FAILURE_TRUTH_TAIL): the rule count used to be
        # produced by piping `nft list chain` straight into grep -c with `|| true`.
        # If that read FAILED, grep saw empty input, printed 0, and rule_count became
        # 0 — then compared against the expectation AS IF MEASURED, reporting
        # "chain has 0 rules in kernel". A failed observation was published as a
        # measurement of emptiness.
        #
        #   A FAILED READ IS NOT A COUNT OF ZERO.
        #   INSTRUMENT FAILURE IS NOT SUBJECT STATE.
        #
        # Capture the output and its rc SEPARATELY so an unreadable chain renders
        # UNKNOWN and skips the comparison entirely.
        chain_exists=false
        local rule_count=0 rule_count_known=false _chain_out=""
        if nft list chain ip nftban "${chain_name}" &>/dev/null; then
            chain_exists=true
            if _chain_out="$(nft list chain ip nftban "${chain_name}" 2>/dev/null)"; then
                # grep -c PRINTS a count and EXITS 1 when that count is zero, so its
                # exit status must be ignored while its stdout is kept.
                rule_count="$(grep -cE '^[[:space:]]+(meta|ip|tcp|udp|ct |counter|drop|accept|jump|reject|log|return|limit|meter)' < <(printf '%s\n' "$_chain_out" 2>/dev/null) || true)"
                rule_count="${rule_count//[^0-9]/}"; rule_count="${rule_count:-0}"
                rule_count_known=true
            fi
        fi

        if [[ "$chain_exists" == "false" ]]; then
            issues+=("${label}: enabled in config but chain missing from kernel")
            status=$HEALTH_ERROR
        elif [[ "$rule_count_known" != "true" ]]; then
            # Chain is present but its contents could not be read. Do NOT compare.
            issues+=("${label}: chain present but rule count UNKNOWN — kernel read failed, not verified as empty")
            [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
        elif [[ "$rule_count" -eq 0 ]]; then
            issues+=("${label}: enabled in config but chain has 0 rules in kernel")
            status=$HEALTH_WARNING
        fi

        # Also check the jump exists in input chain
        if [[ "$chain_exists" == "true" ]]; then
            if ! nft list chain ip nftban input 2>/dev/null | grep "jump ${chain_name}" >/dev/null 2>&1; then
                issues+=("${label}: chain exists but jump missing from input chain")
                [[ $status -lt $HEALTH_WARNING ]] && status=$HEALTH_WARNING
            fi
        fi
    done

    if [[ ${#issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034
        NFTBAN_HEALTH_ISSUES["kernel_parity"]="${issues[*]}"
        NFTBAN_HEALTH_ERRORS+=("Kernel parity: ${issues[*]}")
    fi

    # shellcheck disable=SC2034
    NFTBAN_HEALTH_RESULTS["kernel_parity"]=$status
    return $status
}

# SEC-RULEFP (v1.138): verify the live nftban ruleset against the captured
# fingerprint baseline via 'nftban-core verify-rules'.
#   exit 2 (MISMATCH)        -> security/integrity WARNING (possible rule
#                               injection or chain-policy flip)
#   BASELINE_MISSING (exit0) -> deliberate advisory WARNING (run a rebuild to capture)
#   exit 3 (NFT_UNAVAILABLE) -> skip (not a finding)
#   exit 4 (BASELINE_OUTDATED) -> WARNING: the baseline of an older version cannot
#                               be compared, nothing was verified (v1.242, FLEET-01)
# Read-only: never mutates rules or the baseline.
nftban_health_check_ruleset_fingerprint() {
    local status=$HEALTH_OK
    local core_bin="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
    if [[ ! -x "$core_bin" ]]; then
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_RESULTS["ruleset_fingerprint"]=$HEALTH_OK
        return "$HEALTH_OK"
    fi

    local out rc
    out=$("$core_bin" verify-rules 2>&1)
    rc=$?
    case "$rc" in
        0)
            if [[ "$out" == *BASELINE_MISSING* ]]; then
                NFTBAN_HEALTH_WARNINGS+=("Ruleset fingerprint baseline not captured yet — run 'nftban firewall rebuild' to establish the integrity baseline")
                status=$HEALTH_WARNING
            fi
            ;;
        2)
            NFTBAN_HEALTH_WARNINGS+=("SECURITY: nftban ruleset fingerprint MISMATCH — the live ruleset differs from the trusted baseline (possible rule injection or chain-policy flip). Inspect first with 'nftban-core verify-rules'. 'nftban firewall rebuild' re-baselines by replacing the nftban tables: rules NFTBan did not create are removed; hand-added forward rules stop the rebuild until migrated ('nftban firewall forward status', then 'nftban firewall forward migrate')")
            status=$HEALTH_WARNING
            ;;
        4)
            NFTBAN_HEALTH_WARNINGS+=("Ruleset fingerprint baseline must be captured again: it was written by another NFTBan version and cannot be compared, so the live rules were NOT verified. 'nftban firewall rebuild' captures a new one and replaces the nftban tables: rules NFTBan did not create are removed; hand-added forward rules stop the rebuild until migrated ('nftban firewall forward status', then 'nftban firewall forward migrate')")
            status=$HEALTH_WARNING
            ;;
        *)
            # 3 = NFT_UNAVAILABLE (skip), or other inconclusive — not a finding.
            :
            ;;
    esac
    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["ruleset_fingerprint"]=$status
    return "$status"
}

# SEC-IMMUT (v1.163): advisory verification that the security-critical files
# still carry the immutable bit (chattr +i). The installer applies +i via
# internal/installer/validate/authority.go SetImmutableFlags(); this check only
# READS state with lsattr and reports drift — it NEVER re-applies the flag.
#   file present + has 'i'   -> OK (no finding)
#   file present + missing i -> advisory WARNING with remediation hint
#   file absent              -> silent skip (nft_schema.sh may not exist on all installs)
#   lsattr unavailable / non-root / unreadable attrs -> INFO skip (not a finding)
# Advisory-only: appends to NFTBAN_HEALTH_WARNINGS, never to errors/issues, so it
# does not escalate the health exit code. Read-only — no chattr writes.
nftban_health_check_immutable_flags() {
    local status=$HEALTH_OK

    # File list pinned to internal/installer/validate/authority.go:62
    # (SetImmutableFlags immutableFiles). Keep in sync with that source.
    # Allow tests to override the list via NFTBAN_IMMUT_FILES (space-separated).
    local immutable_files
    if [[ -n "${NFTBAN_IMMUT_FILES:-}" ]]; then
        # Whitespace-split the override into the array with IFS scoped to this
        # read only — no persistent IFS= assignment (avoids Semgrep ifs-tampering).
        IFS=$' \t\n' read -r -a immutable_files <<< "${NFTBAN_IMMUT_FILES}"
    else
        immutable_files=(
            "/etc/nftban/nftban.conf"
            "/usr/lib/nftban/lib/nft_schema.sh"
        )
    fi

    # Graceful INFO/skip when the tool is unavailable. lsattr ships with e2fsprogs
    # and may be absent on minimal images; treat as not-a-finding.
    if ! command -v lsattr &>/dev/null; then
        # shellcheck disable=SC2034  # Used by render functions externally
        NFTBAN_HEALTH_RESULTS["immutable_flags"]=$HEALTH_OK
        return "$HEALTH_OK"
    fi

    local f attr_field lsattr_out rc
    for f in "${immutable_files[@]}"; do
        # Absent file -> silent skip (not a finding).
        [[ -e "$f" ]] || continue

        # Read the attribute string. lsattr can fail (EPERM as non-root on some
        # paths/filesystems, or unsupported fs) -> graceful skip for that file.
        rc=0
        lsattr_out=$(lsattr -d "$f" 2>/dev/null) || rc=$?
        if [[ $rc -ne 0 || -z "$lsattr_out" ]]; then
            # Could not read attributes (non-root EPERM, unsupported fs, etc.).
            # Advisory cannot conclude -> skip silently, do NOT warn.
            continue
        fi

        # lsattr -d output: "<attr-string> <path>". The immutable bit is the
        # literal 'i' inside the attribute field (first whitespace-delimited
        # token), e.g. "----i---------e----- /etc/nftban/nftban.conf".
        attr_field=${lsattr_out%%[[:space:]]*}
        if [[ "$attr_field" != *i* ]]; then
            NFTBAN_HEALTH_WARNINGS+=("Immutable flag missing on security-critical file: ${f} — restore tamper-resistance with 'chattr +i ${f}'")
            status=$HEALTH_WARNING
        fi
    done

    # shellcheck disable=SC2034  # Used by render functions externally
    NFTBAN_HEALTH_RESULTS["immutable_flags"]=$status
    return "$status"
}

# v1.192.1 PR-B: harm-keyed firewall transition health. Reports SERVICE-PORT /
# mgmt-FLOOR / TABLE-ABSENT-while-COMMITTED / BLACKLIST-EMPTY harm — never
# rebuild cadence. Delegates to fth_eval_health (read-only: persisted counters +
# fresh live-vs-effective probe). Healthy transitions produce zero harm.
nftban_health_check_firewall_transition() {
    local status=$HEALTH_OK
    local issues=()
    local _helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_transition_health.sh"
    if [[ -r "$_helper" ]]; then
        # shellcheck source=/dev/null
        source "$_helper" 2>/dev/null || true
        if declare -f fth_eval_health >/dev/null 2>&1; then
            local _res _code _reason
            _res=$(fth_eval_health 2>/dev/null || echo "0|")
            _code="${_res%%|*}"; _reason="${_res#*|}"
            [[ "$_code" =~ ^[0-9]+$ ]] || _code=$HEALTH_OK
            status=$_code
            [[ -n "$_reason" ]] && issues+=("$_reason")
        fi
    fi
    if [[ ${#issues[@]} -gt 0 ]]; then
        # shellcheck disable=SC2034  # consumed by render functions externally
        NFTBAN_HEALTH_ISSUES["firewall_transition"]="${issues[*]}"
        if (( status >= HEALTH_ERROR )); then
            NFTBAN_HEALTH_ERRORS+=("Firewall transition: ${issues[*]}")
        else
            NFTBAN_HEALTH_WARNINGS+=("Firewall transition: ${issues[*]}")
        fi
    fi
    # shellcheck disable=SC2034  # consumed by render functions externally
    NFTBAN_HEALTH_RESULTS["firewall_transition"]=$status
    return "$status"
}

# v1.241 FWD-EGRESS-BRIDGE-MISSING (BUG-FWD-EGRESS-BOUND-TO-BRIDGE-NAME-COMPOSE-DOWN-UP-LOSES-EGRESS):
# an egress allow is bound to an interface NAME; after `docker compose down/up` the network
# gets a new br-<id> and the allow matches nothing (container egress silently dropped).
# Read-only. Reuses the Option A checker of lib/nftban_forward.sh (_nftban_fwd_egress_check,
# the same text `nftban firewall forward status` prints); no second parser of the store or
# of `ip`. Fix commands are PRINTED, never run.
#   no egress allow                   -> OK (nothing to check)
#   every egress allow present        -> OK
#   an allow's interface is missing   -> WARNING, with the checker's exact command if it
#                                        names a replacement, else the status command
#   store unreadable / `ip` failed    -> UNKNOWN (never OK; not counted as a warning)
# shellcheck disable=SC2034  # NFTBAN_HEALTH_RESULTS/ISSUES are consumed by render functions externally
nftban_health_check_forward_egress() {
    local key="forward_egress" recs rc=0 out name="" hint="" line
    local -a warn=()
    if ! declare -F _nftban_fwd_egress_check >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/nftban_forward.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh" 2>/dev/null || true
    fi
    if ! declare -F _nftban_fwd_egress_check >/dev/null 2>&1; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forward library could not be loaded, so egress allows were NOT checked. Check: nftban firewall forward status"
        return 0
    fi
    recs=$(nftban_forward_records 2>/dev/null) || rc=$?
    if [[ $rc -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forwarding store could not be read (rc=$rc), so egress allows were NOT checked. Check: nftban firewall forward list"
        return 0
    fi
    if [[ $'\n'"$recs" != *$'\n'egress\|* ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_OK
        return 0
    fi
    out=$(_nftban_fwd_egress_check "$recs")
    if [[ "$out" == *"UNKNOWN (cannot list interfaces"* ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the interfaces could not be listed (ip -o link failed), so egress allows were NOT checked. Check: nftban firewall forward status"
        return 0
    fi
    # One block per egress allow; only MISSING blocks are findings. A block ends at the
    # next "  egress " line or at the end of the checker output.
    while IFS= read -r line; do
        if [[ "$line" =~ ^\ \ egress\ ([^:]+):\  ]]; then
            [[ -n "$name" ]] && warn+=("FWD-EGRESS-BRIDGE-MISSING: egress allow '$name' matches no interface; container egress from that network is dropped. $hint")
            name=""
            if [[ "$line" == *": MISSING "* ]]; then
                name="${BASH_REMATCH[1]}"; hint="Review (not run): nftban firewall forward status"
            fi
        elif [[ -n "$name" && "$line" =~ ^\ +run:\ (.+)$ ]]; then
            hint="Fix (printed, not run): ${BASH_REMATCH[1]}"
        fi
    done <<<"$out"
    [[ -n "$name" ]] && warn+=("FWD-EGRESS-BRIDGE-MISSING: egress allow '$name' matches no interface; container egress from that network is dropped. $hint")
    if [[ ${#warn[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_WARNINGS+=("${warn[@]}")
        NFTBAN_HEALTH_ISSUES[$key]="${#warn[@]} egress allow(s) match no interface"
        NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_WARNING
        return "$HEALTH_WARNING"
    fi
    NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_OK
    return 0
}

# v1.241 S3 L2 FWD-ROUTE-SUBNET-MISMATCH (20_ FINAL §6): a route row's source prefix is checked
# against the current addresses of its in-interface. When a network is recreated under the
# same bridge name with another subnet, the row's source no longer matches (its traffic falls
# to the default drop; nothing is widened). Read-only; reuses _nftban_fwd_route_subnet_check,
# the same text `nftban firewall forward status` prints. Names interface + subnet only (C3).
#   no route row that names an interface                 -> OK (nothing to check)
#   every source inside its interface's addresses         -> OK
#   MISMATCH or interface MISSING (also a row without a source, v1.242) -> WARNING
#   store unreadable / `ip` failed / address unreadable   -> UNKNOWN (never OK)
# shellcheck disable=SC2034  # NFTBAN_HEALTH_RESULTS/ISSUES are consumed by render functions externally
nftban_health_check_forward_route_subnet() {
    local key="forward_route_subnet" recs rc=0 out line unk=0
    local -a warn=()
    if ! declare -F _nftban_fwd_route_subnet_check >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/nftban_forward.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh" 2>/dev/null || true
    fi
    if ! declare -F _nftban_fwd_route_subnet_check >/dev/null 2>&1; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forward library could not be loaded, so route row sources were NOT checked. Check: nftban firewall forward status"
        return 0
    fi
    recs=$(nftban_forward_records 2>/dev/null) || rc=$?
    if [[ $rc -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forwarding store could not be read (rc=$rc), so route row sources were NOT checked. Check: nftban firewall forward list"
        return 0
    fi
    out=$(_nftban_fwd_route_subnet_check "$recs")
    while IFS= read -r line; do
        case "$line" in
            *": MISMATCH: "*|*": MISSING ("*) warn+=("FWD-ROUTE-SUBNET-MISMATCH: ${line#  }. Review (not run): nftban firewall forward status") ;;
            *"UNKNOWN ("*) unk=1 ;;
        esac
    done <<<"$out"
    if [[ ${#warn[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_WARNINGS+=("${warn[@]}")
        NFTBAN_HEALTH_ISSUES[$key]="${#warn[@]} route row(s) do not match a live interface"
        NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_WARNING
        return "$HEALTH_WARNING"
    fi
    if [[ $unk -eq 1 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: interface addresses could not be read or compared, so route row sources were NOT checked. Check: nftban firewall forward status"
        return 0
    fi
    NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_OK
    return 0
}

# v1.241 row 1294 (lead GO 2026-12-16): feed / GeoBan / CIDR bans skip forwarded traffic from the
# interfaces of fwd_antispoof_ifaces. A default-route (WAN) interface there loses them silently.
# Read-only; reuses _nftban_fwd_default_route_internal, the lines `nftban firewall forward status`
# prints under "Ban scope".
#   no default-route interface classified internal         -> OK
#   one or more                                            -> WARNING (one per interface)
#   default route or forwarding store unreadable           -> UNKNOWN (never OK)
# shellcheck disable=SC2034  # NFTBAN_HEALTH_RESULTS/ISSUES are consumed by render functions externally
nftban_health_check_forward_wan_internal() {
    local key="forward_wan_internal" out line rc=0
    local -a warn=()
    if ! declare -F _nftban_fwd_default_route_internal >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/nftban_forward.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh" 2>/dev/null || true
    fi
    if ! declare -F _nftban_fwd_default_route_internal >/dev/null 2>&1; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forward library could not be loaded, so the ban scope of the default-route interface was NOT checked. Check: nftban firewall forward status"
        return 0
    fi
    out=$(_nftban_fwd_default_route_internal) || rc=$?
    if [[ $rc -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="${out:-UNKNOWN}. Check: nftban firewall forward status"
        return 0
    fi
    while IFS= read -r line; do
        [[ "$line" == WARNING:* ]] && warn+=("FWD-WAN-CLASSIFIED-INTERNAL: ${line#WARNING: }")
    done <<<"$out"
    if [[ ${#warn[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_WARNINGS+=("${warn[@]}")
        NFTBAN_HEALTH_ISSUES[$key]="${#warn[@]} default-route interface(s) classified internal: feed/CIDR bans do not apply to forwarded traffic from them"
        NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_WARNING
        return "$HEALTH_WARNING"
    fi
    NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_OK
    return 0
}

# v1.241 S4 C-2 (32_ S4 plan): a whitelisted address inside, or covering, a host-zone interface's
# subnet is accepted before the zone (documented precedence: the whitelist is trusted everywhere;
# OPEN-S4-1 keeps that order). Read-only; reuses _nftban_fwd_hostzone_wl_overlap, the same lines
# `nftban firewall forward status` prints under "Host zones".
#   no host zone, or no overlap                           -> OK
#   a whitelisted address/prefix inside or covering a zone -> WARNING (one per overlap)
#   store, address list or whitelist set unreadable       -> UNKNOWN (never OK)
# shellcheck disable=SC2034  # NFTBAN_HEALTH_RESULTS/ISSUES are consumed by render functions externally
nftban_health_check_forward_hostzone_whitelist() {
    local key="forward_hostzone_whitelist" recs rc=0 out line unk=0
    local -a warn=()
    if ! declare -F _nftban_fwd_hostzone_wl_overlap >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/nftban_forward.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh" 2>/dev/null || true
    fi
    if ! declare -F _nftban_fwd_hostzone_wl_overlap >/dev/null 2>&1; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forward library could not be loaded, so host zones were NOT checked against the whitelist. Check: nftban firewall forward status"
        return 0
    fi
    recs=$(nftban_forward_records 2>/dev/null) || rc=$?
    if [[ $rc -ne 0 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: the forwarding store could not be read (rc=$rc), so host zones were NOT checked against the whitelist. Check: nftban firewall forward list"
        return 0
    fi
    out=$(_nftban_fwd_hostzone_wl_overlap "$recs")
    while IFS= read -r line; do
        case "$line" in
            *"UNKNOWN ("*) unk=1 ;;
            *": whitelisted "*) warn+=("FWD-HOSTZONE-WHITELIST: ${line#  }. Review (not run): nftban firewall forward status") ;;
        esac
    done <<<"$out"
    if [[ ${#warn[@]} -gt 0 ]]; then
        NFTBAN_HEALTH_WARNINGS+=("${warn[@]}")
        NFTBAN_HEALTH_ISSUES[$key]="${#warn[@]} whitelisted address(es) bypass a host zone"
        NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_WARNING
        return "$HEALTH_WARNING"
    fi
    if [[ $unk -eq 1 ]]; then
        NFTBAN_HEALTH_RESULTS[$key]=${HEALTH_UNKNOWN:-6}
        NFTBAN_HEALTH_ISSUES[$key]="UNKNOWN: interface addresses or the whitelist sets could not be read, so host zones were NOT checked against the whitelist. Check: nftban firewall forward status"
        return 0
    fi
    NFTBAN_HEALTH_RESULTS[$key]=$HEALTH_OK
    return 0
}

# Export functions
export -f nftban_health_check_immutable_flags
export -f nftban_health_check_ruleset_fingerprint
export -f nftban_health_check_nftables_security nftban_health_check_conflicting_firewalls
export -f nftban_health_check_protection nftban_health_check_memory_protection
export -f nftban_health_check_polkit nftban_health_check_systemd_hardening
export -f nftban_health_check_ssh_port nftban_health_check_nft_schema
export -f nftban_health_check_set_sizes nftban_health_check_boot_safety
export -f _nftban_health_line_of nftban_health_check_portscan_placement nftban_health_check_module_jump_placement
export -f nftban_health_check_anchor_integrity nftban_health_check_kernel_parity
export -f nftban_health_check_firewall_transition nftban_health_check_forward_egress
export -f nftban_health_check_forward_route_subnet
export -f nftban_health_check_forward_wan_internal
export -f nftban_health_check_forward_hostzone_whitelist
export -f nftban_health_check_limiter_capacity
export -f nftban_health_check_ddos_penalty_ladder
