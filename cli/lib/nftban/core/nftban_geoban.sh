#!/usr/bin/env bash
# =============================================================================
# NFTBan - GeoBan Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Wrapper for Go-based country blocking (nftban-geoip geoban)
#
# meta:name="nftban_geoban"
# meta:type="module"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-11-05"
#
# meta:description="Country-based IP blocking from the country lists in geoban.d"
# meta:input="Country codes (ISO alpha-2)"
# meta:output="IP lists to nftables, tracking JSON to /etc/nftban/geoban.d/"
# meta:depends="bash,nftban-geoip"
#
# meta:inventory.files="nftban.conf,nft_schema.sh,nftban_logger.sh,nftban_audit.sh,nft_ipc.sh,nft_fragment.sh"
# meta:inventory.binaries="nftban-geoip"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf,/etc/nftban/geoban.d/"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# =============================================================================

set -Eeuo pipefail

# Source central environment loader (single source of truth for paths)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" || return 1

# Source NFT schema for canonical table/set names
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" 2>/dev/null || true

# Load logging modules if available (uses central config paths)
if [[ -f "${NFTBAN_LIB_DIR}/helpers/nftban_logger.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/helpers/nftban_logger.sh" || return 1
    source "${NFTBAN_LIB_DIR}/helpers/nftban_audit.sh" || return 1
    LOGGING_ENABLED=true
else
    LOGGING_ENABLED=false
fi

# Load IPC library for single-writer architecture
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true

# v1.19.0: Load shared CIDR merge library (eliminates "conflicting intervals" errors)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_dataset_cidr.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_recovery_status.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_fragment.sh" 2>/dev/null || true

# Load shared utility libraries
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_file_utils.sh" 2>/dev/null || true

# Note: nftban_task_queue.sh is sourced by queue processor, not here (avoid circular dependency)

# Simple output functions (with file logging support)
readonly MODULE_LOG_FILE="${NFTBAN_LOG_DIR}/geoban.log"

nftban_info() {
    echo "[INFO] $*"
    if [[ "$LOGGING_ENABLED" == "true" ]]; then
        nftban_log_to_module_file "$MODULE_LOG_FILE" "INFO" "$*"
    fi
}

nftban_success() {
    echo "[SUCCESS] $*"
    if [[ "$LOGGING_ENABLED" == "true" ]]; then
        nftban_log_to_module_file "$MODULE_LOG_FILE" "SUCCESS" "$*"
    fi
}

nftban_error() {
    echo "[ERROR] $*" >&2
    if [[ "$LOGGING_ENABLED" == "true" ]]; then
        nftban_log_to_module_file "$MODULE_LOG_FILE" "ERROR" "$*"
    fi
}

nftban_warn() {
    echo "[WARN] $*" >&2
    if [[ "$LOGGING_ENABLED" == "true" ]]; then
        nftban_log_to_module_file "$MODULE_LOG_FILE" "WARN" "$*"
    fi
}

# Load configuration (new standard paths)
source "${NFTBAN_CONFIG_DIR}/conf.d/geoban/main.conf" 2>/dev/null || true
_source_local "${NFTBAN_CONFIG_DIR}/conf.d/geoban/main.conf.local"
# Legacy path support (deprecated - will be removed in v2.0)
source "${NFTBAN_CONFIG_DIR}/conf.d/nftban-go.conf" 2>/dev/null || true
_source_local "${NFTBAN_CONFIG_DIR}/conf.d/nftban-go.conf.local"

# v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. Every base/module-local load for
# this subject is complete and no value has been consumed yet, so the single central
# operator override is applied LAST to give it the precedence the contract requires:
#     shipped base < module-local < central operator override
# Without this the shipped base (plain assignments) silently defeats the operator.
# ⛔ NO NEW env.sh SOURCE SITE. env.sh is not a side-effect-free function library — it
#    participates in configuration initialisation, so sourcing it here merely to reach the
#    helper could itself change load order and create the very defect class B1 removes.
#    This consumer already loads env.sh for _source_local; guard on definedness and call.
declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
    && nftban_config_apply_final_operator_overlay

# =============================================================================
# CONFIGURATION DEFAULTS (uses central config paths)
# =============================================================================

: "${GEOBAN_ENABLED:=true}"
: "${GEOBAN_ATOMIC:=true}"
: "${GEOBAN_FILES_DIR:=${NFTBAN_CONFIG_DIR}/geoban.d}"
: "${GEOBAN_CACHE_DIR:=${NFTBAN_CACHE_DIR}/geoban}"
: "${GEOBAN_TRACKING_DIR:=${NFTBAN_DATA_DIR}/geoban/tracking}"

# v1.228.7: the standalone nftban-geoip binary was RETIRED in the shell->Go
# migration; GeoIP lookups moved into `nftban-core geoip` (update|status|lookup)
# and country-set population is served by the complete bash implementation
# below (nftban_geoban_fetch_bash, IPDENY). nftban-core has NO `geoban` action,
# so the old Go fast-path can never succeed — it is left permanently empty so
# every check_binary_soft resolves to bash. Do NOT reintroduce a
# bin/.real/nftban-geoip-* path here: it is a retired entrypoint and the CI
# guard rejects it.
GEOIP_BINARY=""

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Check if GeoBan is enabled
nftban_geoban_check_enabled() {
    if [[ "${GEOBAN_ENABLED}" != "true" ]]; then
        nftban_error "GeoBan is switched off (GEOBAN_ENABLED=\"${GEOBAN_ENABLED}\"). Nothing was changed."
        nftban_info "Switch it on: nftban geoban enable"
        return 1
    fi
    return 0
}

# v1.228.7: nftban_geoban_check_binary REMOVED. It hard-failed on the retired
# standalone nftban-geoip binary and its only remaining caller (geoban update)
# now falls through to the bash implementation. Country-set population is served
# by nftban_geoban_fetch_bash; GeoIP lookups by `nftban-core geoip lookup`.

# Ensure directories exist
nftban_geoban_ensure_directories() {
    mkdir -p "${GEOBAN_FILES_DIR}" 2>/dev/null || return 1
    mkdir -p "${GEOBAN_CACHE_DIR}" 2>/dev/null || return 1
    mkdir -p "${GEOBAN_TRACKING_DIR}" 2>/dev/null || return 1

    # Set permissions
    chmod 750 "${GEOBAN_FILES_DIR}" 2>/dev/null
    chmod 750 "${GEOBAN_CACHE_DIR}" 2>/dev/null
    chmod 750 "${GEOBAN_TRACKING_DIR}" 2>/dev/null
}

# Validate country code
nftban_geoban_validate_country_code() {
    local cc="$1"

    # Must be exactly 2 uppercase letters
    if [[ ! "${cc}" =~ ^[A-Z]{2}$ ]]; then
        nftban_error "Invalid country code: ${cc}"
        nftban_info "Country codes must be 2-letter ISO alpha-2 (e.g., US, GB, CN, RU)"
        return 1
    fi

    return 0
}

# =============================================================================
# NFTABLES INTEGRATION (Phase 1)
# =============================================================================

# Apply GeoBan rules to nftables
# v2.1: Adds GeoBan CIDRs to main blacklist_ipv4/blacklist_ipv6 sets
# No separate geoban sets - CIDR aggregation, lower memory, no duplicates
nftban_geoban_apply_to_nftables() {
    # Use correct table families (consistent with rest of nftban)
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
    # v2.1: All bans go to main blacklist (source tracked in daemon DB)
    local set_v4="blacklist_ipv4"
    local set_v6="blacklist_ipv6"

    nftban_info "Applying GeoBan to blacklist sets (v2.1: unified blacklist)..."

    # Check if nftables is available
    if ! command -v nft &>/dev/null; then
        nftban_error "nft command not found"
        return 1
    fi

    # Check if IPv4 table exists (required)
    if ! nft list table $table_v4 &>/dev/null; then
        nftban_error "Table $table_v4 does not exist"
        nftban_info "Run: nftban firewall reload"
        return 1
    fi

    # Check if IPv6 table exists (optional, warn if missing)
    local has_ipv6=true
    if ! nft list table $table_v6 &>/dev/null; then
        nftban_warn "Table $table_v6 does not exist - IPv6 geoban disabled"
        has_ipv6=false
    fi

    # =========================================================================
    # 1. Verify geoban sets exist (should be in base config)
    # =========================================================================

    if ! timeout 10s nft list set $table_v4 "$set_v4" &>/dev/null; then
        nftban_error "Set $set_v4 does not exist in $table_v4"
        nftban_info "Base nftables config missing. Run: nftban firewall reload"
        return 1
    fi

    if [[ "$has_ipv6" == "true" ]]; then
        if ! timeout 10s nft list set $table_v6 "$set_v6" &>/dev/null; then
            nftban_warn "Set $set_v6 does not exist in $table_v6"
            has_ipv6=false
        fi
    fi

    # =========================================================================
    # 2. Load all banned country CIDRs from geoban.d/
    # =========================================================================

    local ban_files=()
    mapfile -t ban_files < <(find "${GEOBAN_FILES_DIR}" -name "50-ban-*.conf" 2>/dev/null)

    if [[ ${#ban_files[@]} -eq 0 ]]; then
        nftban_warn "No banned country files found in ${GEOBAN_FILES_DIR}"
        nftban_info "Use: nftban geoip ban <CC> to add countries"
        return 0
    fi

    nftban_info "Loading CIDRs from ${#ban_files[@]} country file(s)..."

    # Separate IPv4 and IPv6 addresses
    local cidrs_v4=()
    local cidrs_v6=()
    local cidr_count_v4=0
    local cidr_count_v6=0
    # Starts UNAVAILABLE, never SYNCED: an outcome that was never established
    # must not default to success. Only proven application may raise it.
    local _geoban_recovery_state="${NFTBAN_RECOVERY_UNAVAILABLE:-UNAVAILABLE}"

    for file in "${ban_files[@]}"; do
        while IFS= read -r line; do
            # Skip empty lines and comments
            [[ -z "$line" ]] && continue
            [[ "$line" =~ ^#.* ]] && continue

            # Check if IPv4 or IPv6
            if [[ "$line" =~ : ]]; then
                # IPv6 (contains colons)
                cidrs_v6+=("$line")
                # v1.19.20 FIX
                ((cidr_count_v6++)) || true
            else
                # IPv4 (no colons)
                cidrs_v4+=("$line")
                # v1.19.20 FIX
                ((cidr_count_v4++)) || true
            fi
        done < "$file"
    done

    local total_cidrs=$((cidr_count_v4 + cidr_count_v6))
    if [[ $total_cidrs -eq 0 ]]; then
        nftban_warn "No valid CIDRs found in ban files"
        return 0
    fi

    # =========================================================================
    # 2b. v1.19.0: CIDR merge — eliminate overlapping intervals (Task 53)
    #     Prevents nftables "conflicting intervals" errors
    # =========================================================================

    if declare -f nftban_cidr_merge &>/dev/null; then
        if [[ $cidr_count_v4 -gt 0 ]]; then
            local _geoban_tmp_v4 _geoban_merged_v4
            _geoban_tmp_v4=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_v4_XXXXXX")
            _geoban_merged_v4=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_v4m_XXXXXX")
            printf '%s\n' "${cidrs_v4[@]}" > "$_geoban_tmp_v4"
            # ⛔ The merge status is LOAD-BEARING. A converter handed a non-empty
            #    list that emits nothing has FAILED; applying its empty output
            #    would zero this country's coverage while the step reported
            #    success. Handled in an `if` so the inherited `set -e` cannot turn
            #    a reportable failure into a bare mid-apply abort.
            if ! nftban_cidr_merge "$_geoban_tmp_v4" "$_geoban_merged_v4" 4; then
                nftban_error "IPv4 CIDR merge FAILED — refusing to apply an empty GeoBan set (intended ${cidr_count_v4} ranges)"
                rm -f "$_geoban_tmp_v4" "$_geoban_merged_v4"
                _geoban_recovery_state="${NFTBAN_RECOVERY_FAILED:-FAILED}"
                nftban_recovery_render geoban "$_geoban_recovery_state" "IPv4 CIDR conversion produced no usable list" 2>/dev/null || true
                return 1
            fi
            # Reload merged CIDRs
            cidrs_v4=()
            while IFS= read -r line; do
                [[ -n "$line" ]] && cidrs_v4+=("$line")
            done < "$_geoban_merged_v4"
            local new_count_v4=${#cidrs_v4[@]}
            if [[ $new_count_v4 -lt $cidr_count_v4 ]]; then
                nftban_info "IPv4 CIDR merge: $cidr_count_v4 -> $new_count_v4 (saved $((cidr_count_v4 - new_count_v4)) overlaps)"
            fi
            cidr_count_v4=$new_count_v4
            rm -f "$_geoban_tmp_v4" "$_geoban_merged_v4"
        fi

        if [[ $cidr_count_v6 -gt 0 ]]; then
            local _geoban_tmp_v6 _geoban_merged_v6
            _geoban_tmp_v6=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_v6_XXXXXX")
            _geoban_merged_v6=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_v6m_XXXXXX")
            printf '%s\n' "${cidrs_v6[@]}" > "$_geoban_tmp_v6"
            if ! nftban_cidr_merge "$_geoban_tmp_v6" "$_geoban_merged_v6" 6; then
                nftban_error "IPv6 CIDR merge FAILED — refusing to apply an empty GeoBan set (intended ${cidr_count_v6} ranges)"
                rm -f "$_geoban_tmp_v6" "$_geoban_merged_v6"
                _geoban_recovery_state="${NFTBAN_RECOVERY_FAILED:-FAILED}"
                nftban_recovery_render geoban "$_geoban_recovery_state" "IPv6 CIDR conversion produced no usable list" 2>/dev/null || true
                return 1
            fi
            cidrs_v6=()
            while IFS= read -r line; do
                [[ -n "$line" ]] && cidrs_v6+=("$line")
            done < "$_geoban_merged_v6"
            local new_count_v6=${#cidrs_v6[@]}
            if [[ $new_count_v6 -lt $cidr_count_v6 ]]; then
                nftban_info "IPv6 CIDR merge: $cidr_count_v6 -> $new_count_v6 (saved $((cidr_count_v6 - new_count_v6)) overlaps)"
            fi
            cidr_count_v6=$new_count_v6
            rm -f "$_geoban_tmp_v6" "$_geoban_merged_v6"
        fi
    fi

    # =========================================================================
    # 3. Add IPv4 CIDRs to blacklist_ipv4
    # v1.213.0 SET_APPLY_SINGLE_WRITER (Design A): the durable source
    # (/etc/nftban/geoban.d/50-ban-*.conf) is already written upstream by the
    # geoip ban/unban command; trigger a FULL daemon sync (reconciles
    # blacklist_ipv4/_ipv6 from those same conf files — both additions and
    # country removals) instead of an additive add-element. The fragment is kept
    # as the legacy IPC-failure fallback (mixed-version rollout safety).
    # =========================================================================

    if [[ $cidr_count_v4 -gt 0 ]]; then
        nftban_info "Adding $cidr_count_v4 IPv4 CIDRs to $set_v4..."

        # Build comma-separated list
        local cidr_list_v4=""
        for cidr in "${cidrs_v4[@]}"; do
            cidr_list_v4+="$cidr,"
        done
        cidr_list_v4="${cidr_list_v4%,}"  # Remove trailing comma

        # v1.19.0: Use mktemp instead of predictable PID-based temp files (R17)
        local element_fragment
        element_fragment=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_frag_XXXXXX.nft")
        echo "add element $table_v4 $set_v4 { $cidr_list_v4 }" > "$element_fragment"

        if nft_ipc_sync_or_apply "geoban" "$element_fragment" 2>/dev/null; then
            rm -f "$element_fragment" 2>/dev/null
            if [[ "${NFTBAN_IPC_SYNC_LAST_EFFECT:-}" == partial ]]; then
                nftban_warn "GeoBan IPv4 not fully applied, the sync was partial (${NFTBAN_IPC_SYNC_LAST_REASONS:-unknown})"
            else
                nftban_success "Added $cidr_count_v4 IPv4 CIDRs to $set_v4"
            fi
        else
            rm -f "$element_fragment" 2>/dev/null
            nftban_error "Failed to add IPv4 CIDRs (IPC command failed)"
            return 1
        fi
    fi

    # =========================================================================
    # 4. Add IPv6 CIDRs to blacklist_ipv6
    # =========================================================================

    if [[ "$has_ipv6" == "true" && $cidr_count_v6 -gt 0 ]]; then
        nftban_info "Adding $cidr_count_v6 IPv6 CIDRs to $set_v6..."

        # Build comma-separated list
        local cidr_list_v6=""
        for cidr in "${cidrs_v6[@]}"; do
            cidr_list_v6+="$cidr,"
        done
        cidr_list_v6="${cidr_list_v6%,}"  # Remove trailing comma

        # v1.19.0: Use mktemp (R17)
        local element_fragment
        element_fragment=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_frag_XXXXXX.nft")
        echo "add element $table_v6 $set_v6 { $cidr_list_v6 }" > "$element_fragment"

        # v1.213.0: FULL sync (durable geoban.d source) with legacy additive fallback
        if nft_ipc_sync_or_apply "geoban" "$element_fragment" 2>/dev/null; then
            rm -f "$element_fragment" 2>/dev/null
            if [[ "${NFTBAN_IPC_SYNC_LAST_EFFECT:-}" == partial ]]; then
                nftban_warn "GeoBan IPv6 not fully applied, the sync was partial (${NFTBAN_IPC_SYNC_LAST_REASONS:-unknown})"
            else
                nftban_success "Added $cidr_count_v6 IPv6 CIDRs to $set_v6"
            fi
        else
            rm -f "$element_fragment" 2>/dev/null
            # v1.235 P1S-A (owner 2026-10-08): propagate the failure like IPv4 (it only
            # warned, so the caller reported success with the IPv6 CIDRs missing).
            nftban_error "Failed to add IPv6 CIDRs (IPC command failed; the full sync is owed and retried by maintenance)"
            return 1
        fi
    fi

    # =========================================================================
    # 5. Summary - NO chain/rules needed (geoban sets already have rules)
    # =========================================================================

    echo ""
    # v1.242: a partial sync is said, never reported as applied (one sync covers both families).
    if [[ "${NFTBAN_IPC_SYNC_LAST_EFFECT:-}" == partial ]]; then
        nftban_warn "GeoBan not fully applied: the sync was partial (${NFTBAN_IPC_SYNC_LAST_REASONS:-unknown})"
        return 0
    fi
    nftban_success "GeoBan applied to dedicated geoban sets!"
    nftban_info "IPv4: $cidr_count_v4 CIDRs added to $table_v4 $set_v4"
    if [[ "$has_ipv6" == "true" && $cidr_count_v6 -gt 0 ]]; then
        nftban_info "IPv6: $cidr_count_v6 CIDRs added to $table_v6 $set_v6"
    elif [[ $cidr_count_v6 -gt 0 ]]; then
        nftban_warn "IPv6: $cidr_count_v6 CIDRs found but IPv6 table not available"
    fi
    echo ""
    nftban_info "GeoBan is now ACTIVELY BLOCKING at firewall level"
    nftban_info "Verify: nft list set $table_v4 $set_v4 | head -20"

    return 0
}

# Remove GeoBan entries from dedicated geoban sets (cleanup)
# Uses dedicated blacklist_ipv4/blacklist_ipv6 sets - safe to flush entirely
nftban_geoban_remove_from_nftables() {
    local table_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local table_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
    # DEDICATED GEOBAN SETS: Separate from feeds/auto/manual
    local set_v4="blacklist_ipv4"
    local set_v6="blacklist_ipv6"

    nftban_info "Removing GeoBan entries from dedicated geoban sets..."

    # Check for banned country files
    local ban_files=()
    mapfile -t ban_files < <(find "${GEOBAN_FILES_DIR}" -name "50-ban-*.conf" 2>/dev/null)

    if [[ ${#ban_files[@]} -eq 0 ]]; then
        nftban_info "No GeoBan entries to remove"
        return 0
    fi

    # Collect all GeoBan CIDRs from ban files
    local cidrs_v4=()
    local cidrs_v6=()

    for file in "${ban_files[@]}"; do
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            [[ "$line" =~ ^#.* ]] && continue

            if [[ "$line" =~ : ]]; then
                cidrs_v6+=("$line")
            else
                cidrs_v4+=("$line")
            fi
        done < "$file"
    done

    # Remove IPv4 entries from geoban set
    if [[ ${#cidrs_v4[@]} -gt 0 ]]; then
        nftban_info "Removing ${#cidrs_v4[@]} IPv4 CIDRs from $set_v4..."

        local cidr_list_v4=""
        for cidr in "${cidrs_v4[@]}"; do
            cidr_list_v4+="$cidr,"
        done
        cidr_list_v4="${cidr_list_v4%,}"

        local delete_fragment
        delete_fragment=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_del_v4_XXXXXX.nft")
        echo "delete element $table_v4 $set_v4 { $cidr_list_v4 }" > "$delete_fragment"

        # v1.213.0 SET_APPLY_SINGLE_WRITER (Design A): a FULL daemon sync
        # reconciles blacklist_ipv4/_ipv6 from the current geoban.d source (a
        # removed country's 50-ban conf is gone → its CIDRs drop out) instead of
        # an additive delete-element. Legacy delete kept as IPC-failure fallback.
        if nft_ipc_sync_or_apply "geoban" "$delete_fragment" 2>/dev/null; then
            rm -f "$delete_fragment" 2>/dev/null
            nftban_success "Removed ${#cidrs_v4[@]} IPv4 CIDRs from $set_v4"
        else
            rm -f "$delete_fragment" 2>/dev/null
            nftban_warn "Failed to remove some IPv4 CIDRs (may not exist in set)"
        fi
    fi

    # Remove IPv6 entries from geoban set
    if [[ ${#cidrs_v6[@]} -gt 0 ]]; then
        nftban_info "Removing ${#cidrs_v6[@]} IPv6 CIDRs from $set_v6..."

        local cidr_list_v6=""
        for cidr in "${cidrs_v6[@]}"; do
            cidr_list_v6+="$cidr,"
        done
        cidr_list_v6="${cidr_list_v6%,}"

        local delete_fragment
        delete_fragment=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_geoban_del_v6_XXXXXX.nft")
        echo "delete element $table_v6 $set_v6 { $cidr_list_v6 }" > "$delete_fragment"

        # v1.213.0: FULL sync (durable geoban.d source) with legacy delete fallback
        if nft_ipc_sync_or_apply "geoban" "$delete_fragment" 2>/dev/null; then
            rm -f "$delete_fragment" 2>/dev/null
            nftban_success "Removed ${#cidrs_v6[@]} IPv6 CIDRs from $set_v6"
        else
            rm -f "$delete_fragment" 2>/dev/null
            nftban_warn "Failed to remove some IPv6 CIDRs (may not exist in set)"
        fi
    fi

    nftban_info "GeoBan entries removed from dedicated geoban sets"
    return 0
}

# =============================================================================
# BASH FALLBACK FUNCTIONS (NO GO BINARY REQUIRED)
# =============================================================================

nftban_geoban_fetch_bash() {
    # Download country IP ranges from IPDENY (bash-only, no Go required)
    # Args: $1 = country code, $2 = action (ban/whitelist)
    # Returns: 0 if success, 1 if failed

    local cc="$1"
    local action="${2:-ban}"
    local cc_lower="${cc,,}"

    nftban_info "Downloading $cc IP ranges from IPDENY (bash mode)"

    # Ensure directories exist
    mkdir -p "$GEOBAN_CACHE_DIR" "$GEOBAN_FILES_DIR" "$GEOBAN_TRACKING_DIR" || return 1

    # Determine file prefix based on action
    local prefix
    case "$action" in
        ban)
            prefix="50-ban"
            ;;
        whitelist)
            prefix="40-whitelist"
            ;;
        *)
            nftban_error "Invalid action: $action"
            return 1
            ;;
    esac

    local cache_file="$GEOBAN_CACHE_DIR/${cc}.txt"
    local output_file="$GEOBAN_FILES_DIR/${prefix}-${cc}.conf"
    local tracking_file="$GEOBAN_TRACKING_DIR/${cc}.json"

    # Download IPv4 ranges from IPDENY
    nftban_info "Fetching IPv4 ranges for $cc from ipdeny.com..."

    if ! curl -s -f "https://www.ipdeny.com/ipblocks/data/countries/${cc_lower}.zone" \
        -o "$cache_file" --max-time 30; then
        nftban_error "Failed to download $cc from IPDENY"
        nftban_info "URL: https://www.ipdeny.com/ipblocks/data/countries/${cc_lower}.zone"
        return 1
    fi

    # Validate download
    if [[ ! -s "$cache_file" ]]; then
        nftban_error "Downloaded file is empty for $cc"
        rm -f "$cache_file"
        return 1
    fi

    # Count IPs
    local ip_count
    ip_count=$(wc -l < "$cache_file")

    # BUG-MED-004 FIX: Accept countries with 1+ CIDR (e.g., North Korea has only 1)
    # Changed from 10 to 1 - some countries have very small IP allocations
    if [[ $ip_count -lt 1 ]]; then
        nftban_error "Downloaded 0 IP ranges for $cc (empty response)"
        nftban_warn "This may indicate an invalid country code or IPDENY service issue"
        rm -f "$cache_file"
        return 1
    fi

    # v1.238: reject incomplete or invalid country data before anything is written — every data
    # line must be an IPv4 CIDR (the IPDENY zone format); a bad file is never installed, so an
    # existing good file stays in place and no false success is reported.
    local bad_lines
    local octet='(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])' # v1.242: 999.1.2.3/99 is no range either
    bad_lines=$(LC_ALL=C grep -avcE "^($octet\\.){3}$octet/(3[0-2]|[12]?[0-9])[[:space:]]*$" "$cache_file" || true)
    if [[ "${bad_lines:-0}" -ne 0 ]]; then
        nftban_error "Downloaded data for $cc has ${bad_lines} invalid line(s); nothing changed"
        rm -f "$cache_file"
        return 1
    fi

    # Copy to output location with header comment (atomic: temp file + rename)
    local tmp_out="${output_file}.tmp.$$"
    {
        echo "# NFTBan GeoBan - Country: $cc"
        echo "# Action: $action"
        echo "# Source: IPDENY (bash fallback mode)"
        echo "# Downloaded: $(nftban_timestamp 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "# IP Ranges: $ip_count"
        echo "#"
        echo "# Coverage: IPv4 only (IPv6 not downloaded)"
        cat "$cache_file"
    } > "$tmp_out" && mv -f "$tmp_out" "$output_file" || { rm -f "$tmp_out"; nftban_error "Could not write $output_file"; return 1; }
    # v1.240: root:nftban 0640 like the other /etc/nftban/*.d files (perms_enforce_etc_files), so
    # the health check (nftban-health.service, User=nftban) can read the country data.
    chown root:nftban "$output_file" 2>/dev/null || true; chmod 0640 "$output_file" 2>/dev/null || true

    # Create tracking JSON (simple format for bash mode)
    # v1.61.1 TOCTOU fix: atomic write via tmp+mv
    cat > "${tracking_file}.tmp" <<EOF
{
  "country": "$cc",
  "action": "$action",
  "source": "bash",
  "ipv4_count": $ip_count,
  "ipv6_count": 0,
  "downloaded": "$(nftban_timestamp 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)",
  "url": "https://www.ipdeny.com/ipblocks/data/countries/${cc_lower}.zone"
}
EOF
    mv -f "${tracking_file}.tmp" "$tracking_file" 2>/dev/null || rm -f "${tracking_file}.tmp"

    nftban_success "Downloaded $ip_count IPv4 ranges for $cc (bash mode)"
    nftban_info "File: $output_file"

    return 0
}

nftban_geoban_check_binary_soft() {
    # Soft check: returns 0 if Go binary exists, 1 if not (no error messages)
    # Used to decide between Go and bash mode

    if [[ -n "${GEOIP_BINARY}" ]] && [[ -x "${GEOIP_BINARY}" ]]; then
        return 0
    fi
    return 1
}

nftban_geoban_fetch_country() {
    # Smart fetch: Try Go first, fallback to bash
    # Args: $1 = country code, $2 = action (ban/whitelist)
    # Returns: 0 if success, 1 if failed

    local cc="$1"
    local action="${2:-ban}"

    # Try Go binary first if available
    if nftban_geoban_check_binary_soft; then
        nftban_info "Using Go binary for fast loading (recommended)"

        if "${GEOIP_BINARY}" geoban fetch "${cc}" \
            --action "$action" \
            --atomic="${GEOBAN_ATOMIC}" \
            --files-dir="${GEOBAN_FILES_DIR}" \
            --tracking-dir="${GEOBAN_TRACKING_DIR}" \
            --cache-dir="${GEOBAN_CACHE_DIR}" 2>&1; then
            return 0
        else
            nftban_warn "Go binary failed, falling back to bash mode"
        fi
    else
        nftban_info "Go binary not found - using bash fallback (slower but works)"
    fi

    # Bash fallback: download from IPDENY
    nftban_geoban_fetch_bash "$cc" "$action"
    return $?
}

# =============================================================================
# CORE FUNCTIONS
# =============================================================================

# Ban countries (add to blacklist)
nftban_geoban_ban_countries() {
    local countries=("$@")

    # Checks
    nftban_geoban_check_enabled || return 1
    # Don't fail if binary missing - we have bash fallback now!
    nftban_geoban_ensure_directories

    if [[ ${#countries[@]} -eq 0 ]]; then
        nftban_error "No countries specified"
        nftban_info "Usage: nftban geoip ban <CC> [CC...]"
        nftban_info "Example: nftban geoip ban CN RU KP"
        return 1
    fi

    # Process each country
    local success=0
    local failed=0

    for cc in "${countries[@]}"; do
        # Uppercase country code
        cc=$(echo "${cc}" | tr '[:lower:]' '[:upper:]')

        # Validate
        nftban_geoban_validate_country_code "${cc}" || {
            ((++failed))
            continue
        }

        # v1.238: a country with a GeoBan exception is not also blocked (see whitelist).
        if [[ -f "${GEOBAN_FILES_DIR}/40-whitelist-${cc}.conf" ]]; then
            nftban_error "${cc} has a GeoBan exception; remove it first: nftban geoban unwhitelist ${cc}"
            ((++failed))
            continue
        fi

        nftban_info "Banning country: ${cc}"

        # Use smart fetch (Go with bash fallback)
        if nftban_geoban_fetch_country "${cc}" "ban"; then
            nftban_success "Successfully banned ${cc}"
            # Audit log the action
            if [[ "$LOGGING_ENABLED" == "true" ]]; then
                nftban_audit_geoban "block" "${cc}" "geoban_ban_countries"
            fi
            ((++success))
        else
            nftban_error "Failed to ban ${cc}"
            ((++failed))
        fi
    done

    # Summary
    echo ""
    nftban_info "Summary: ${success} succeeded, ${failed} failed"

    if [[ ${success} -gt 0 ]]; then
        nftban_info "View banned countries: nftban geoip list"
        echo ""

        # ARCHITECTURE COMPLIANCE: Always use timer-based queue for nftables sync
        # NEVER execute synchronous sync - all feeds/ban/unban/countries managed by timer
        # This prevents 30+ second hangs with large IP sets and respects async architecture
        if command -v nftban_queue_add &>/dev/null; then
            nftban_queue_add "geoban_apply" "Countries banned: $*" >/dev/null 2>&1
            nftban_info "✅ GeoBan configured successfully"
            nftban_info "   NFTables update queued (processed every 2 minutes)"
            nftban_info "   Check queue: tail -f ${NFTBAN_LOG_DIR}/queue.log"
        else
            # Fallback: trigger immediate sync since queue not available
            # NOTE: Must use full sync (not --quick) because --quick skips geoban loading
            nftban sync 2>/dev/null || true
            nftban_info "✅ GeoBan configured and applied successfully"
        fi
        echo ""
    fi

    [[ ${failed} -eq 0 ]] && return 0 || return 1
}

# Remove country ban
nftban_geoban_unban_countries() {
    local countries=("$@")

    # Checks
    nftban_geoban_check_enabled || return 1
    # Don't fail if binary missing - bash mode can remove files directly

    if [[ ${#countries[@]} -eq 0 ]]; then
        nftban_error "No countries specified"
        nftban_info "Usage: nftban geoip unban <CC> [CC...]"
        nftban_info "Example: nftban geoip unban CN RU"
        return 1
    fi

    # Process each country
    local success=0
    local failed=0

    for cc in "${countries[@]}"; do
        # Uppercase country code
        cc=$(echo "${cc}" | tr '[:lower:]' '[:upper:]')

        # Validate
        nftban_geoban_validate_country_code "${cc}" || {
            ((++failed))
            continue
        }

        nftban_info "Unbanning country: ${cc}"

        # Try Go binary first if available
        if nftban_geoban_check_binary_soft; then
            if "${GEOIP_BINARY}" geoban remove "${cc}" \
                --action ban \
                --atomic="${GEOBAN_ATOMIC}" \
                --files-dir="${GEOBAN_FILES_DIR}" \
                --tracking-dir="${GEOBAN_TRACKING_DIR}" 2>&1; then

                nftban_success "Successfully unbanned ${cc}"
                # Audit log the action
                if [[ "$LOGGING_ENABLED" == "true" ]]; then
                    nftban_audit_geoban "unblock" "${cc}" "geoban_unban_countries"
                fi
                ((++success))
                continue
            else
                nftban_warn "Go binary failed, using bash fallback"
            fi
        fi

        # Bash fallback: just remove the files
        local ban_file="$GEOBAN_FILES_DIR/50-ban-${cc}.conf"
        local tracking_file="$GEOBAN_TRACKING_DIR/${cc}.json"
        local cache_file="$GEOBAN_CACHE_DIR/${cc}.txt"

        if [[ -f "$ban_file" ]]; then
            rm -f "$ban_file" "$tracking_file" "$cache_file"
            nftban_success "Successfully unbanned ${cc} (bash mode)"
            # Audit log the action
            if [[ "$LOGGING_ENABLED" == "true" ]]; then
                nftban_audit_geoban "unblock" "${cc}" "geoban_unban_countries"
            fi
            ((++success))
        else
            nftban_error "Country $cc not found in ban list"
            ((++failed))
        fi
    done

    # Summary
    echo ""
    nftban_info "Summary: ${success} succeeded, ${failed} failed"

    if [[ ${success} -gt 0 ]]; then
        echo ""

        # Add apply task to queue (processed by systemd timer every 2 minutes)
        # ARCHITECTURE COMPLIANCE: Always use timer-based queue for nftables sync
        # NEVER execute synchronous sync - all feeds/ban/unban/countries managed by timer
        # This prevents 30+ second hangs with large IP sets and respects async architecture
        if command -v nftban_queue_add &>/dev/null; then
            nftban_queue_add "geoban_apply" "Countries unbanned: $*" >/dev/null 2>&1
            nftban_info "✅ GeoBan configured successfully"
            nftban_info "   NFTables update queued (processed every 2 minutes)"
            nftban_info "   Check queue: tail -f ${NFTBAN_LOG_DIR}/queue.log"
        else
            # Fallback: trigger immediate sync since queue not available
            # NOTE: Must use full sync (not --quick) because --quick skips geoban loading
            nftban sync 2>/dev/null || true
            nftban_info "✅ GeoBan configured and applied successfully"
        fi
        echo ""
    fi

    [[ ${failed} -eq 0 ]] && return 0 || return 1
}

# Whitelist countries
nftban_geoban_whitelist_countries() {
    local countries=("$@")

    # Checks
    nftban_geoban_check_enabled || return 1
    # Don't fail if binary missing - we have bash fallback!
    nftban_geoban_ensure_directories

    if [[ ${#countries[@]} -eq 0 ]]; then
        nftban_error "No countries specified"
        nftban_info "Usage: nftban geoip whitelist <CC> [CC...]"
        nftban_info "Example: nftban geoip whitelist US GB DE"
        return 1
    fi

    # Process each country
    local success=0
    local failed=0

    for cc in "${countries[@]}"; do
        # Uppercase country code
        cc=$(echo "${cc}" | tr '[:lower:]' '[:upper:]')

        # Validate
        nftban_geoban_validate_country_code "${cc}" || {
            ((++failed))
            continue
        }

        # v1.238 (owner GO 2026-11-23, option B): one country is either GeoBan-blocked or
        # excepted, never both — the operator removes one before adding the other.
        if [[ -f "${GEOBAN_FILES_DIR}/50-ban-${cc}.conf" ]]; then
            nftban_error "${cc} is GeoBan-blocked; remove the block first: nftban geoban unban ${cc}"
            ((++failed))
            continue
        fi

        nftban_info "Adding GeoBan exception for country: ${cc} (GeoBan blocking only; not a global whitelist)"

        # Use smart fetch (Go with bash fallback)
        if nftban_geoban_fetch_country "${cc}" "whitelist"; then
            nftban_success "GeoBan exception saved for ${cc}"
            ((++success))
        else
            nftban_error "Failed to whitelist ${cc}"
            ((++failed))
        fi
    done

    # Summary
    echo ""
    nftban_info "Summary: ${success} succeeded, ${failed} failed"

    if [[ ${success} -gt 0 ]]; then
        nftban_info "View GeoBan exceptions: nftban geoip list"
    fi

    # v1.238: exceptions are applied by the next GeoBan sync, through the same queue as ban/unban
    # (before v1.238 nothing read the exception files).
    if [[ ${success} -gt 0 ]]; then
        echo ""
        nftban_info "Exceptions affect GeoBan blocking only; feeds, detection modules and manual bans keep blocking these addresses."
        if command -v nftban_queue_add &>/dev/null; then
            nftban_queue_add "geoban_apply" "GeoBan exceptions changed: $*" >/dev/null 2>&1
            nftban_info "   NFTables update queued (processed every 2 minutes); verify with: nftban geoban list"
        else
            nftban sync 2>/dev/null || true
            nftban_info "   Applied by a full sync"
        fi
    fi

    [[ ${failed} -eq 0 ]] && return 0 || return 1
}

# Remove country whitelist
nftban_geoban_unwhitelist_countries() {
    local countries=("$@")

    # Checks
    nftban_geoban_check_enabled || return 1
    # Don't fail if binary missing - bash mode can remove files directly

    if [[ ${#countries[@]} -eq 0 ]]; then
        nftban_error "No countries specified"
        nftban_info "Usage: nftban geoip unwhitelist <CC> [CC...]"
        nftban_info "Example: nftban geoip unwhitelist US"
        return 1
    fi

    # Process each country
    local success=0
    local failed=0

    for cc in "${countries[@]}"; do
        # Uppercase country code
        cc=$(echo "${cc}" | tr '[:lower:]' '[:upper:]')

        # Validate
        nftban_geoban_validate_country_code "${cc}" || {
            ((++failed))
            continue
        }

        nftban_info "Removing whitelist for country: ${cc}"

        # Try Go binary first if available
        if nftban_geoban_check_binary_soft; then
            if "${GEOIP_BINARY}" geoban remove "${cc}" \
                --action whitelist \
                --atomic="${GEOBAN_ATOMIC}" \
                --files-dir="${GEOBAN_FILES_DIR}" \
                --tracking-dir="${GEOBAN_TRACKING_DIR}" 2>&1; then

                nftban_success "Successfully removed whitelist for ${cc}"
                ((++success))
                continue
            else
                nftban_warn "Go binary failed, using bash fallback"
            fi
        fi

        # Bash fallback: just remove the files
        local whitelist_file="$GEOBAN_FILES_DIR/40-whitelist-${cc}.conf"
        local tracking_file="$GEOBAN_TRACKING_DIR/${cc}.json"
        local cache_file="$GEOBAN_CACHE_DIR/${cc}.txt"

        if [[ -f "$whitelist_file" ]]; then
            rm -f "$whitelist_file" "$tracking_file" "$cache_file"
            nftban_success "Successfully removed GeoBan exception for ${cc}"
            ((++success))
        else
            nftban_error "Country $cc has no GeoBan exception"
            ((++failed))
        fi
    done

    # Summary
    echo ""
    nftban_info "Summary: ${success} succeeded, ${failed} failed"

    # v1.238: exceptions are applied by the next GeoBan sync, through the same queue as ban/unban
    # (before v1.238 nothing read the exception files).
    if [[ ${success} -gt 0 ]]; then
        echo ""
        nftban_info "Exceptions affect GeoBan blocking only; feeds, detection modules and manual bans keep blocking these addresses."
        if command -v nftban_queue_add &>/dev/null; then
            nftban_queue_add "geoban_apply" "GeoBan exceptions changed: $*" >/dev/null 2>&1
            nftban_info "   NFTables update queued (processed every 2 minutes); verify with: nftban geoban list"
        else
            nftban sync 2>/dev/null || true
            nftban_info "   Applied by a full sync"
        fi
    fi

    [[ ${failed} -eq 0 ]] && return 0 || return 1
}

# List active GeoBan countries
nftban_geoban_list() {
    nftban_geoban_check_enabled || return 1

    # v1.240 BUG-GEOBAN-GEOIP-STATUS-IGNORE-JSON-FLAG: --json was ignored (text only).
    local _arg
    for _arg in "$@"; do
        if [[ "$_arg" == "--json" ]]; then
            _nftban_geoban_list_json
            return $?
        fi
    done

    echo "╔═══════════════════════════════════════════════════════════════════════════╗"
    echo "║  🌍 GeoBan Active Countries                                              ║"
    echo "╚═══════════════════════════════════════════════════════════════════════════╝"
    echo ""

    # Check for banned countries
    local banned_files=("${GEOBAN_FILES_DIR}"/50-ban-*.conf)
    local banned_count=0

    if [[ -e "${banned_files[0]}" ]]; then
        echo "🚫 Banned Countries:"
        for file in "${banned_files[@]}"; do
            if [[ -f "${file}" ]]; then
                local cc
                cc=$(basename "${file}" | sed -n 's/50-ban-\(.*\)\.conf/\1/p')
                local ipv4_count
                # v1.238: data lines only (the header comments contain ':' and were counted as IPv6)
                ipv4_count=$(grep -cE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?[[:space:]]*$' "${file}" 2>/dev/null || true)
                ipv4_count=${ipv4_count:-0}
                local ipv6_count
                ipv6_count=$(grep -cE '^[0-9A-Fa-f]*:[0-9A-Fa-f:]*(/[0-9]+)?[[:space:]]*$' "${file}" 2>/dev/null || true)
                ipv6_count=${ipv6_count:-0}
                echo "   ${cc} - ${ipv4_count} IPv4 ranges, ${ipv6_count} IPv6 ranges"
                ((++banned_count))
            fi
        done
        echo ""
    else
        echo "🚫 Banned Countries: None"
        echo ""
    fi

    # Check for whitelisted countries
    local whitelist_files=("${GEOBAN_FILES_DIR}"/40-whitelist-*.conf)
    local whitelist_count=0

    if [[ -e "${whitelist_files[0]}" ]]; then
        echo "✅ GeoBan country exceptions (GeoBan blocking only; feeds, detection and manual bans still apply):"
        for file in "${whitelist_files[@]}"; do
            if [[ -f "${file}" ]]; then
                local cc
                cc=$(basename "${file}" | sed -n 's/40-whitelist-\(.*\)\.conf/\1/p')
                local ipv4_count
                # v1.238: data lines only (the header comments contain ':' and were counted as IPv6)
                ipv4_count=$(grep -cE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?[[:space:]]*$' "${file}" 2>/dev/null || true)
                ipv4_count=${ipv4_count:-0}
                local ipv6_count
                ipv6_count=$(grep -cE '^[0-9A-Fa-f]*:[0-9A-Fa-f:]*(/[0-9]+)?[[:space:]]*$' "${file}" 2>/dev/null || true)
                ipv6_count=${ipv6_count:-0}
                echo "   ${cc} - ${ipv4_count} IPv4 ranges, ${ipv6_count} IPv6 ranges"
                ((++whitelist_count))
            fi
        done
        echo ""
    else
        echo "✅ GeoBan country exceptions: None"
        echo ""
    fi

    # Summary
    echo "📊 Summary:"
    echo "   Banned: ${banned_count}"
    echo "   Exceptions: ${whitelist_count}"
    echo "   Files directory: ${GEOBAN_FILES_DIR}"
    # v1.240 BUG-GEOBAN-COUNTRY-DATA-IPV4-ONLY: the country data is the IPDENY IPv4 zone only.
    echo "   Coverage: IPv4 only (IPv6 traffic from these countries is not blocked by GeoBan)"
    echo ""

    # Usage hints
    if [[ ${banned_count} -eq 0 ]] && [[ ${whitelist_count} -eq 0 ]]; then
        echo "💡 Usage:"
        echo "   nftban geoip ban CN RU       - Ban China and Russia"
        echo "   nftban geoip whitelist US GB - Exempt US and UK from GeoBan blocking only"
        echo ""
    fi
}

# _nftban_geoban_list_json: the same country files as nftban_geoban_list, as one JSON object.
_nftban_geoban_list_json() {
    command -v jq >/dev/null 2>&1 || { echo '{"error":"jq is required for --json"}'; return 1; }
    local file name v4 v6 banned="" excepted=""
    for file in "${GEOBAN_FILES_DIR}"/50-ban-*.conf "${GEOBAN_FILES_DIR}"/40-whitelist-*.conf; do
        [[ -f "$file" ]] || continue
        name=$(basename "$file" .conf)
        v4=$(grep -cE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?[[:space:]]*$' "$file" 2>/dev/null) || v4=0
        v6=$(grep -cE '^[0-9A-Fa-f]*:[0-9A-Fa-f:]*(/[0-9]+)?[[:space:]]*$' "$file" 2>/dev/null) || v6=0
        if [[ "$name" == 50-ban-* ]]; then
            banned+=$(jq -cn --arg cc "${name#50-ban-}" --argjson a "${v4:-0}" --argjson b "${v6:-0}" \
                '{country: $cc, ipv4_ranges: $a, ipv6_ranges: $b}')$'\n'
        else
            excepted+=$(jq -cn --arg cc "${name#40-whitelist-}" --argjson a "${v4:-0}" --argjson b "${v6:-0}" \
                '{country: $cc, ipv4_ranges: $a, ipv6_ranges: $b}')$'\n'
        fi
    done
    jq -n --arg dir "${GEOBAN_FILES_DIR}" \
        --argjson banned "$(printf '%s' "$banned" | jq -s '.')" \
        --argjson excepted "$(printf '%s' "$excepted" | jq -s '.')" \
        '{enabled: true, coverage: "ipv4", files_directory: $dir,
          banned: $banned, exceptions: $excepted,
          summary: {banned: ($banned | length), exceptions: ($excepted | length)}}'
}

# Update all active GeoBan countries
nftban_geoban_update() {
    nftban_geoban_check_enabled || return 1
    # v1.228.7: NO hard binary check — each nftban_geoban_fetch_country call
    # below falls back to bash when the (retired) Go binary is absent, which it
    # now always is. The hard check here made `nftban geoban update/refresh`
    # fail outright on every host post-migration (measured on dns1). Every other
    # geoban path already dropped it; this one was missed.

    nftban_info "Updating all active GeoBan countries..."
    echo ""

    # Find all active countries
    local all_files=("${GEOBAN_FILES_DIR}"/*-*.conf)
    local updated=0
    local failed=0

    if [[ ! -e "${all_files[0]}" ]]; then
        nftban_warn "No GeoBan countries configured"
        nftban_info "Use: nftban geoip ban <CC> to add countries"
        return 0
    fi

    for file in "${all_files[@]}"; do
        if [[ -f "${file}" ]]; then
            local basename
            basename=$(basename "${file}" .conf)
            local cc=""
            local action=""

            # Parse filename: 50-ban-CN.conf or 40-whitelist-US.conf
            if [[ "${basename}" =~ ^[0-9]+-ban-(.*)$ ]]; then
                cc="${BASH_REMATCH[1]}"
                action="ban"
            elif [[ "${basename}" =~ ^[0-9]+-whitelist-(.*)$ ]]; then
                cc="${BASH_REMATCH[1]}"
                action="whitelist"
            else
                continue
            fi

            nftban_info "Updating ${action}: ${cc}"

            # v1.228.8 PR2 Step 0: call the canonical fetch authority, which
            # picks the Go path when available and otherwise downloads via the
            # bash IPDENY fallback.
            #
            # This loop previously invoked "${GEOIP_BINARY}" DIRECTLY, without
            # the soft-check its sibling call sites use. v1.228.7 retired the
            # standalone geoip binary and set GEOIP_BINARY="" — so the direct
            # invocation became an empty command, exiting 127 and reporting
            # "Failed to update" for EVERY configured country, while the
            # comment above still claimed a bash fallback. The refresh timer
            # has been failing on any host with countries configured since.
            if nftban_geoban_fetch_country "${cc}" "${action}"; then
                ((++updated))
            else
                nftban_error "Failed to update ${cc}"
                ((++failed))
            fi
        fi
    done

    # Summary
    echo ""
    nftban_info "Update complete: ${updated} updated, ${failed} failed"

    [[ ${failed} -eq 0 ]] && return 0 || return 1
}

# Show GeoBan status
nftban_geoban_status() {
    nftban_geoban_check_enabled || return 1

    echo "╔═══════════════════════════════════════════════════════════════════════════╗"
    echo "║  🌍 GeoBan Status                                                        ║"
    echo "╚═══════════════════════════════════════════════════════════════════════════╝"
    echo ""

    # Configuration
    echo "📋 Configuration:"
    echo "   Enabled: ${GEOBAN_ENABLED}"
    echo "   Atomic operations: ${GEOBAN_ATOMIC}"
    echo "   Files directory: ${GEOBAN_FILES_DIR}"
    echo "   Cache directory: ${GEOBAN_CACHE_DIR}"
    echo "   Tracking directory: ${GEOBAN_TRACKING_DIR}"
    echo ""

    # Binary status
    echo "🔧 Go Binary:"
    if [[ -n "${GEOIP_BINARY}" ]] && [[ -x "${GEOIP_BINARY}" ]]; then
        local version
        version=$("${GEOIP_BINARY}" version 2>/dev/null | grep -oP 'v\S+' || echo "unknown")
        echo "   Binary: ${GEOIP_BINARY}"
        echo "   Version: ${version}"
        echo "   Status: ✅ Available"
    else
        echo "   Status: ❌ Not found"
    fi
    echo ""

    # Active countries count
    local banned_count
    banned_count=$(ls -1 "${GEOBAN_FILES_DIR}"/50-ban-*.conf 2>/dev/null | wc -l || true)
    local whitelist_count
    whitelist_count=$(ls -1 "${GEOBAN_FILES_DIR}"/40-whitelist-*.conf 2>/dev/null | wc -l || true)

    echo "📊 Active Countries:"
    echo "   Banned: ${banned_count}"
    echo "   Whitelisted: ${whitelist_count}"
    echo ""

    # Cache status
    if [[ -d "${GEOBAN_CACHE_DIR}" ]]; then
        local cache_files
        cache_files=$(find "${GEOBAN_CACHE_DIR}" -type f 2>/dev/null | wc -l)
        local cache_size
        cache_size=$(du -sh "${GEOBAN_CACHE_DIR}" 2>/dev/null | awk '{print $1}')
        echo "💾 Cache:"
        echo "   Files: ${cache_files}"
        echo "   Size: ${cache_size}"
    fi
    echo ""

    # Commands
    echo "💡 Commands:"
    echo "   nftban geoip ban <CC>        - Ban country"
    echo "   nftban geoip unban <CC>      - Remove ban"
    echo "   nftban geoip whitelist <CC>  - Whitelist country"
    echo "   nftban geoip list            - List active countries"
    echo "   nftban geoip update          - Update all countries"
    echo ""
}

# =============================================================================
# END OF MODULE
# =============================================================================
