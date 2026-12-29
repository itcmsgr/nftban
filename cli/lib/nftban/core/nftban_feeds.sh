#!/usr/bin/env bash
# =============================================================================
# NFTBan - Threat Feeds Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_feeds"
# meta:type="core"
# meta:header="Threat Feeds Core"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="Dynamic threat intelligence feeds with beautiful selection UI"
# meta:input="Feed URLs from config (dynamic discovery)"
# meta:output="Parsed IPs/CIDRs to nftables, logs to ${NFTBAN_LOG_DIR}/feeds.log"
# meta:depends="bash,curl,flock,nftban-feeds"
# meta:inventory.files=""
# meta:inventory.binaries="nftban-feeds"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files="/etc/nftban/conf.d/feeds.conf"
# meta:inventory.systemd_units="nftban-core-feeds.timer"
# meta:inventory.network="outbound"
# meta:inventory.privileges="nftban"
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/log_append.sh" || true
# Without it (an update that is only half unpacked) the sync goes on; only the log lines are missing.
declare -F nftban_log_tee >/dev/null || nftban_log_tee() { cat; }

set -Eeuo pipefail

# Prevent double-loading (required for circular dependency with task_queue.sh)
[[ -n "${NFTBAN_FEEDS_LOADED:-}" ]] && return 0
readonly NFTBAN_FEEDS_LOADED=1

# =============================================================================
# DEPENDENCIES
# =============================================================================

# Source canonical NFT schema (single source of truth for table/set names)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" 2>/dev/null || {
    echo "ERROR: Cannot load nft_schema.sh - NFTables schema undefined" >&2
    exit 1
}

# Load IPC library for single-writer architecture
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" 2>/dev/null || true

# Load timestamp library (for consistent timestamp handling)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_timestamp.sh" 2>/dev/null || true

# Load file utilities library (for file age/freshness checks)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh" 2>/dev/null || true

# v1.19.0: Load shared CIDR merge library (shared with geoban)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_dataset_cidr.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null || true

# =============================================================================
# CONFIGURATION
# =============================================================================

# Source central environment loader (single source of truth for paths)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" || return 1

readonly NFTBAN_FEEDS_CONFIG="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/feeds.conf"
readonly NFTBAN_FEEDS_STORAGE_DIR="${NFTBAN_FEEDS_STORAGE_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/feeds}"
readonly NFTBAN_FEEDS_CACHE_DIR="${NFTBAN_FEEDS_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/feeds}"
readonly NFTBAN_FEEDS_LOG="${NFTBAN_FEEDS_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/feeds.log}"
# Use central config for Go binary path (with fallbacks)
readonly NFTBAN_FEEDS_BINARY="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
# v1.241 FS-RUN-ROOT: in the root-only /run/nftban-writers (2710 root:nftban, tmpfiles), not in
# /run/nftban, which the nftban service account owns (`exec 9>` follows a planted symlink and
# truncates its target as root). Created 0600: a lock another account can open, it can hold.
readonly NFTBAN_FEEDS_LOCKFILE="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/feeds-update.lock"

# =============================================================================
# LOCKING - Prevent concurrent updates
# =============================================================================

# _feeds_open_lock — open fd 9 on the lock file, creating it 0600. The directory comes from
# tmpfiles; it is created (0700) only here, when a lock is actually taken and it is absent
# (e.g. a test sandbox), never when the library is merely sourced (`--help` stays inert).
_feeds_open_lock() {
    [[ -d "${NFTBAN_FEEDS_LOCKFILE%/*}" ]] || mkdir -m 0700 -- "${NFTBAN_FEEDS_LOCKFILE%/*}" 2>/dev/null || true
    local _um; _um=$(umask); umask 077
    exec 9>"$NFTBAN_FEEDS_LOCKFILE" || { umask "$_um"; return 1; }
    umask "$_um"
}

# Acquire lock (30 second timeout)
_feeds_lock() {
    _feeds_open_lock || return 1
    if ! flock -w 30 9; then
        return 1
    fi
    return 0
}

# Release lock
_feeds_unlock() {
    flock -u 9 2>/dev/null || true
}

# Check if another update is running
_feeds_is_locked() {
    if [[ -f "$NFTBAN_FEEDS_LOCKFILE" ]]; then
        # Check if lock is stale (older than 1 hour = hung process)
        # Use library function with graceful fallback
        local lock_age
        if declare -f nftban_file_age &>/dev/null; then
            lock_age=$(nftban_file_age "$NFTBAN_FEEDS_LOCKFILE")
        else
            # Fallback: inline calculation if library not loaded
            lock_age=$(( $(date +%s) - $(stat -c %Y "$NFTBAN_FEEDS_LOCKFILE" 2>/dev/null || echo 0) ))
        fi
        if [[ $lock_age -gt 3600 ]]; then
            # Stale lock, remove it
            rm -f "$NFTBAN_FEEDS_LOCKFILE"
            return 1
        fi

        # Try to acquire lock (non-blocking check)
        if _feeds_open_lock && flock -n 9 2>/dev/null; then
            flock -u 9
            return 1  # Not locked
        fi
        return 0  # Locked
    fi
    return 1  # Not locked
}

# =============================================================================
# LOGGING
# =============================================================================

nftban_feeds_log() {
    local level="$1"; shift
    local msg="$*"
    local timestamp
    # Use library function with graceful fallback
    if declare -f nftban_timestamp_log &>/dev/null; then
        # nftban_timestamp_log returns "[YYYY-MM-DD HH:MM:SS]" format
        timestamp=$(nftban_timestamp_log)
    else
        timestamp="[$(date '+%Y-%m-%d %H:%M:%S')]"
    fi

    # Ensure log directory exists
    mkdir -p "$(dirname "$NFTBAN_FEEDS_LOG")" || return 1

    # Log to dedicated feeds.log (timestamp already has brackets from library)
    # v1.39.0: Use append instead of tee to prevent duplicate output (UX-INST-5)
    # Write to log file silently, echo separately only if not in quiet/json mode
    nftban_log_line "$NFTBAN_FEEDS_LOG" "${timestamp} [$level] $msg" || true

    # Also log via main nftban logging if available
    if declare -f nftban_log_${level,,} >/dev/null 2>&1; then
        nftban_log_${level,,} "FEEDS: $msg" 2>/dev/null || true
    fi
}

# =============================================================================
# DYNAMIC FEED DISCOVERY (NO HARDCODED ARRAYS!)
# =============================================================================

# Discover all feeds from config file
nftban_feeds_discover_all() {
    if [[ ! -f "$NFTBAN_FEEDS_CONFIG" ]]; then
        nftban_feeds_log ERROR "Config file not found: $NFTBAN_FEEDS_CONFIG"
        return 1
    fi

    # Find all FEED_*_URL variables (dynamic discovery!)
    # v1.238 (BUG-FEEDS-STATUS-IGNORES-FEEDS-CONF-LOCAL-DEFINITIONS, VM pass 2026-11-23): discover
    # from the same files as the daemon/nftban-core reader (cmd_feeds.go parseFeedsConfig):
    # feeds.conf, feeds.conf.local, nftban.conf.local. A feed defined only in feeds.conf.local was
    # enforced while `feeds status` showed 0 enabled / 0 IPs.
    # v1.23.0 FIX (EVAL-1): Add || true to prevent pipefail crash when no feeds configured
    local f files=()
    for f in "$NFTBAN_FEEDS_CONFIG" "${NFTBAN_FEEDS_CONFIG}.local" "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"; do
        [[ -f "$f" ]] && files+=("$f")
    done
    # v1.240: a feed removed from the catalogue is not discovered (nftban_feeds_removed_in).
    local _names _n
    _names=$(grep -hoP '^[[:space:]]*FEED_\K[A-Z0-9_]+(?=_URL=)' "${files[@]}" 2>/dev/null | sort -u || true)
    for _n in $_names; do
        nftban_feeds_removed_in "$_n" >/dev/null || printf '%s\n' "$_n"
    done
}

# Get feed property dynamically
# v1.238 (BUG-FEEDS-SHELL-PROPERTY-IGNORES-FEEDS-CONF-LOCAL): same sources and order as the Go
# reader (cmd/nftban-core parseFeedsConfig): feeds.conf -> feeds.conf.local -> nftban.conf.local,
# the last definition wins; the value is read like internal/feeds configValue (quoted value up to
# the closing quote, otherwise up to a '#' comment, trimmed). No pipes (EPIPE rule).
_nftban_feeds_conf_value() {
    local file="$1" key="$2" line v found=1 out="" lines
    [[ -f "$file" ]] || return 1
    # only the lines that can define the key (one grep, no pipe); none -> not defined here
    lines=$(grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null) || return 1
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ "$line" == "${key}="* ]] || continue
        v="${line#*=}"
        v="${v#"${v%%[![:space:]]*}"}"
        if [[ "$v" == \"* && "${v:1}" == *\"* ]]; then
            v="${v:1}"; v="${v%%\"*}"
        elif [[ "$v" == \'* && "${v:1}" == *\'* ]]; then
            v="${v:1}"; v="${v%%\'*}"
        else
            v="${v%%#*}"
            v="${v%"${v##*[![:space:]]}"}"
        fi
        out="$v"; found=0
    done <<<"$lines"
    [[ $found -eq 0 ]] || return 1
    printf '%s' "$out"
}

# nftban_feeds_property_source <feed> <property> — the file whose definition is effective (the last
# of feeds.conf, feeds.conf.local, nftban.conf.local that defines it); empty if none does. v1.238.
nftban_feeds_property_source() {
    local var_name="FEED_${1}_${2}" f src=""
    for f in "$NFTBAN_FEEDS_CONFIG" "${NFTBAN_FEEDS_CONFIG}.local" "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"; do
        _nftban_feeds_conf_value "$f" "$var_name" >/dev/null && src="$f"
    done
    printf '%s' "$src"
}

# _nftban_feeds_selection_readback <feed> <true|false> — v1.238 (owner 2026-11-23): after a write,
# read the value back through the same configuration path the daemon uses (feeds.conf ->
# feeds.conf.local -> nftban.conf.local) and report the file it comes from. "Selection saved" only
# when the read-back matches; a later file that overrides the write is named and the call fails.
_nftban_feeds_selection_readback() {
    local feed="$1" want="$2" got src
    got=$(nftban_feeds_get_property "$feed" "ENABLED")
    src=$(nftban_feeds_property_source "$feed" "ENABLED")
    if [[ "$got" == "$want" ]]; then
        echo "✓ Selection saved: FEED_${feed}_ENABLED=\"${want}\" (effective, from ${src:-defaults})"
        return 0
    fi
    echo "ERROR: FEED_${feed}_ENABLED is \"${got:-unset}\" in ${src:-the defaults} after the write — the selection is NOT saved as requested." >&2
    return 1
}

nftban_feeds_get_property() {
    local feed_name="$1"
    local property="$2"  # URL, ENABLED, CATEGORY, DESCRIPTION, etc.

    local var_name="FEED_${feed_name}_${property}"
    local value="" v f
    for f in "$NFTBAN_FEEDS_CONFIG" "${NFTBAN_FEEDS_CONFIG}.local" "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"; do
        if v=$(_nftban_feeds_conf_value "$f" "$var_name"); then
            value="$v"
        fi
    done

    echo "$value"
}

# Set feed property (enable/disable)
# Uses config architecture: writes to .conf.local (never modifies default feeds.conf)
nftban_feeds_set_property() {
    local feed_name="$1"
    local property="$2"
    local value="$3"

    local var_name="FEED_${feed_name}_${property}"
    local local_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"
    local section_marker="# --- FEEDS Configuration ---"

    # Ensure .conf.local exists
    if [[ ! -f "$local_conf" ]]; then
        cat > "$local_conf" << 'EOF'
# NFTBan Local Configuration Overrides
# User customizations - survives package updates
# Auto-generated by nftban

EOF
        chmod 640 "$local_conf"
        chown root:nftban "$local_conf" 2>/dev/null || true
    fi

    # Check if FEEDS section exists
    if ! grep -q "$section_marker" "$local_conf" 2>/dev/null; then
        # Add FEEDS section
        {
            echo ""
            echo "$section_marker"
            echo "${var_name}=\"${value}\""
        } >> "$local_conf"
        return 0
    fi

    # Section exists - update or add key
    local temp_file="${local_conf}.tmp.$$"
    local in_section=false
    local key_written=false

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Entering FEEDS section
        if [[ "$line" == *"$section_marker"* ]]; then
            in_section=true
            echo "$line"
            continue
        fi

        # Leaving section (next section marker)
        if [[ "$in_section" == true ]] && [[ "$line" == "# --- "* ]] && [[ "$line" != *"$section_marker"* ]]; then
            # Add key if not written yet
            if [[ "$key_written" == false ]]; then
                echo "${var_name}=\"${value}\""
                key_written=true
            fi
            in_section=false
            echo "$line"
            continue
        fi

        # In section - check if this is our key
        if [[ "$in_section" == true ]] && [[ "$line" =~ ^${var_name}= ]]; then
            echo "${var_name}=\"${value}\""
            key_written=true
            continue
        fi

        echo "$line"
    done < "$local_conf" > "$temp_file"

    # If still in section at EOF and key not written, add it
    if [[ "$in_section" == true ]] && [[ "$key_written" == false ]]; then
        echo "${var_name}=\"${value}\"" >> "$temp_file"
    fi

    # v1.239.1 B1: fhs-spec "*.local" = 0640 root:nftban, set on the temp BEFORE the mv
    # (mv kept the temp's root:root; User=nftban readers then could not read the file).
    chmod 640 "$temp_file"
    chgrp nftban "$temp_file" 2>/dev/null \
        || echo "WARNING: could not set group nftban on $local_conf; nftban services may not be able to read it" >&2
    mv "$temp_file" "$local_conf"
}

# Get all feeds in a category
nftban_feeds_get_by_category() {
    local category="$1"
    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    for feed in $all_feeds; do
        local feed_category
        feed_category=$(nftban_feeds_get_property "$feed" "CATEGORY")
        if [[ "$feed_category" == "$category" ]]; then
            echo "$feed"
        fi
    done
}

# Get all categories (dynamic!)
nftban_feeds_get_categories() {
    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    local categories=()
    for feed in $all_feeds; do
        local cat
        cat=$(nftban_feeds_get_property "$feed" "CATEGORY")
        local cat_pattern=" ${cat} "
        if [[ -n "$cat" ]] && [[ ! " ${categories[*]} " =~ $cat_pattern ]]; then
            categories+=("$cat")
        fi
    done

    printf '%s\n' "${categories[@]}" | sort -u
}

# List all enabled feeds
nftban_feeds_list_enabled() {
    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    for feed in $all_feeds; do
        local enabled
        enabled=$(nftban_feeds_get_property "$feed" "ENABLED")
        if [[ "$enabled" == "true" ]]; then
            echo "$feed"
        fi
    done
}

# =============================================================================
# FEED OPERATIONS
# =============================================================================

# nftban_feeds_removed_in <FEED>: prints the release that removed the feed from the catalogue
# (rc 0), or rc 1. Owner decision 2026-12-06 (v1.240): ABUSECH_SSL (retired by its provider on
# 2025-01-03, empty list), FIREHOL_PROXIES and FIREHOL_ANONYMOUS (~3.0 M entries each; on every
# host profile measured the set never reached the kernel). A feeds.conf kept from an older
# release may still define them and nftban.conf.local may still select them: they are not
# discovered (list, select, categories, 'all'), enabling one is refused, a selection is ignored
# and `feeds status` says so. The Go list is internal/feeds/removed.go; keep both in step.
nftban_feeds_removed_in() {
    case "${1^^}" in
        ABUSECH_SSL|FIREHOL_PROXIES|FIREHOL_ANONYMOUS) printf '%s' "v1.240" ;;
        *) return 1 ;;
    esac
}

# nftban_feeds_removed_why <FEED>: why it was removed (owner wording 2026-12-07; the reason
# without its "removed in <release>: " prefix), or rc 1. Go: feeds.RemovedReason/RemovedWhy.
nftban_feeds_removed_why() {
    case "${1^^}" in
        ABUSECH_SSL) printf '%s' "retired upstream 2025-01-03" ;;
        FIREHOL_PROXIES|FIREHOL_ANONYMOUS) printf '%s' "exceeds the supported capacity of this version (the upstream list is still active)" ;;
        *) return 1 ;;
    esac
}

# Enable a feed
nftban_feeds_enable() {
    local feed_name="$1"
    local quiet="${2:-false}"  # Optional: quiet mode for batch operations

    local _removed
    if _removed=$(nftban_feeds_removed_in "$feed_name"); then
        local _why; _why=$(nftban_feeds_removed_why "$feed_name" 2>/dev/null) || _why=""
        nftban_feeds_log ERROR "Feed not enabled: ${feed_name^^} was removed from the feed catalogue in $_removed${_why:+: $_why}"
        echo "ERROR: ${feed_name^^} was removed from the feed catalogue in $_removed${_why:+: $_why}; not enabled" >&2
        return 1
    fi

    # Validate feed exists
    local feed_url
    feed_url=$(nftban_feeds_get_property "$feed_name" "URL")
    if [[ -z "$feed_url" ]]; then
        nftban_feeds_log ERROR "Feed not found: $feed_name"
        return 1
    fi

    # Enable feed
    nftban_feeds_set_property "$feed_name" "ENABLED" "true"
    _nftban_feeds_selection_readback "$feed_name" true >/dev/null || {
        _nftban_feeds_selection_readback "$feed_name" true; return 1; }
    nftban_feeds_log INFO "Feed enabled: $feed_name"

    # Download immediately (foreground) so user can see success/failure
    if [[ "$quiet" != "true" ]]; then
        _nftban_feeds_selection_readback "$feed_name" true
        echo ""
        echo "📥 Downloading feed..."
    fi

    # v1.238 part B2: a provider feed (FEED_<NAME>_FORMAT) is downloaded only by nftban-core: the one
    # downloader that reads the key, records the outcome and ends with the daemon full sync. Its exit
    # status is the update's (a failed or deferred download is reported, the feed stays enabled).
    # v1.238 (BUG-FEEDS-ENABLE-ROOT-WRITES-INTO-SERVICE-ACCOUNT-OWNED-CACHE): every feed, not only
    # provider feeds, is downloaded by nftban-core when it is installed (always, in a package):
    # one downloader, writing only into the root-owned feeds/ directory. The shell curl below is
    # the fallback for a host without nftban-core.
    local feed_format
    feed_format=$(nftban_feeds_get_property "$feed_name" "FORMAT")
    local core="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
    if [[ -n "$feed_format" || -x "$core" ]]; then
        if [[ ! -x "$core" ]]; then
            echo "❌ Feed $feed_name (format $feed_format) needs nftban-core to download; it is enabled but not downloaded" >&2
            return 1
        fi
        if [[ "$quiet" == "true" ]]; then
            "$core" feeds update "$feed_name" >/dev/null 2>&1
        else
            "$core" feeds update "$feed_name"
        fi
        return $?
    fi

    # Download in foreground with live feedback
    # Pass "true" for no_sync since we'll queue the sync after download
    if nftban_feeds_update_single "$feed_name" "true"; then
        if [[ "$quiet" != "true" ]]; then
            echo "✅ Feed downloaded successfully"
        fi

        # ARCHITECTURE COMPLIANCE: Always use timer-based queue for nftables sync
        # NEVER execute synchronous sync - all feeds/ban/unban/countries managed by timer
        # This prevents 30+ second hangs with large feed sets and respects async architecture
        if command -v nftban_queue_add &>/dev/null; then
            nftban_queue_add "feeds_sync" "Feed enabled: $feed_name" >/dev/null 2>&1 || true
            if [[ "$quiet" != "true" ]]; then
                echo "   NFTables update queued (processed every 2 minutes)"
                echo "   Check queue: tail -f ${NFTBAN_LOG_DIR}/queue.log"
                echo ""
            fi
        else
            # Queue function not available, note in logs
            # BUG-MED-005 FIX: Add || true to prevent log failure from affecting exit code
            nftban_feeds_log "WARN" "Queue function not available, sync will run on next timer cycle" || true
            if [[ "$quiet" != "true" ]]; then
                echo "   NFTables will sync on next timer cycle (every 2 minutes)"
                echo ""
            fi
        fi
        return 0
    else
        if [[ "$quiet" != "true" ]]; then
            echo "❌ Feed download failed (check ${NFTBAN_LOG_DIR}/feeds.log)"
            echo ""
        fi
        return 1
    fi
}

# Disable a feed
# v1.18.1 FIX: Also removes cached feed file and triggers IPC flush for immediate effect
nftban_feeds_disable() {
    local feed_name="$1"
    local feed_name_lower
    feed_name_lower=$(echo "$feed_name" | tr '[:upper:]' '[:lower:]')

    # Disable feed in config
    nftban_feeds_set_property "$feed_name" "ENABLED" "false"
    _nftban_feeds_selection_readback "$feed_name" false || return 1
    nftban_feeds_log INFO "Feed disabled: $feed_name"

    # Show immediate feedback

    # v1.18.1 FIX: Delete cached feed file to prevent reloading on next sync
    local feed_cache_file="${NFTBAN_FEEDS_STORAGE_DIR:-/var/lib/nftban/feeds/storage}/${feed_name_lower}.txt"
    local feed_data_file="${NFTBAN_FEEDS_DATA_DIR:-/var/lib/nftban/feeds}/${feed_name_lower}.txt"
    local removed_files=0

    for cache_file in "$feed_cache_file" "$feed_data_file"; do
        if [[ -f "$cache_file" ]]; then
            if rm -f "$cache_file" 2>/dev/null; then
                nftban_feeds_log INFO "Removed cached feed file: $cache_file"
                # v1.19.20 FIX (B1): Prevent exit 1 when var is 0 under set -e
                ((removed_files++)) || true
            fi
        fi
    done

    if [[ $removed_files -gt 0 ]]; then
        echo "✓ Removed $removed_files cached feed file(s)"
    fi

    # v1.236 BUG-FEED-DISABLE-IPC-REQUEST-MALFORMED-FALSE-SUCCESS: this sent
    # {"action":"flush_source",...}; the daemon reads "method", answered "unknown method",
    # and the output was discarded, so "✓ Feed IPs removal queued via IPC" was printed for
    # a request that never ran (lab2 2026-10-23). A working flush_source would also be
    # wrong here: it removes EVERY feed-sourced element until a later re-sync. The daemon's
    # full sync rebuilds the feed/geoban/CIDR union from the remaining files in ONE
    # transaction, so the disabled feed's addresses go and the others never leave.
    if declare -F nft_ipc_sync >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" 2>/dev/null; then
        local _fs_rc=0
        nft_ipc_sync 1 >/dev/null 2>&1 || _fs_rc=$?
        # v1.240: a partial sync that did not apply the feed sets did not remove the addresses.
        if [[ $_fs_rc -eq 0 ]] && declare -F nft_ipc_sync_feed_sets_applied >/dev/null 2>&1 && ! nft_ipc_sync_feed_sets_applied; then
            _fs_rc=3
        fi
        if [[ $_fs_rc -eq 0 ]]; then
            nftban_feeds_log INFO "full sync applied after disabling $feed_name"
            echo "✓ Feed addresses removed from the firewall (full sync completed)"
        else
            nftban_feeds_log WARN "full sync after disabling $feed_name did not complete (rc=$_fs_rc); queued for the timer"
            echo "⚠ Firewall not updated yet (sync rc=$_fs_rc${NFTBAN_IPC_SYNC_LAST_REASONS:+, partial: $NFTBAN_IPC_SYNC_LAST_REASONS}); the queued sync will remove the feed's addresses"
        fi
    fi

    # Queue feeds_sync as fallback (ensures eventual consistency)
    if command -v nftban_queue_add &>/dev/null; then
        nftban_queue_add "feeds_sync" "Feed disabled: $feed_name" >/dev/null 2>&1 || true
    fi

    echo ""
    echo "✅ Feed disabled"
    echo "   Config: disabled, Cache: cleared (firewall: see the sync line above)"
    echo ""

    return 0
}

# Says why FILE is not an address list, or nothing. The rule of internal/feeds/list_content.go (v1.242):
# the content decides, not the size; a short list is accepted.
_nftban_feeds_list_problem() {
    if [[ "$(LC_ALL=C tr -dc '\000' < "$1" | wc -c)" -gt 0 ]]; then
        echo "it holds binary data"; return 0
    fi
    LC_ALL=C awk '
        function v4(s,  a, o, n, i) {
            n = split(s, a, "/"); if (n > 2 || (n == 2 && (a[2] !~ /^[0-9]+$/ || a[2] + 0 > 32))) return 0
            if (split(a[1], o, ".") != 4) return 0
            for (i = 1; i <= 4; i++) if (o[i] !~ /^[0-9]+$/ || o[i] + 0 > 255) return 0
            return 1
        }
        /^[ \t\r]*$/ || /^[ \t]*[#;]/ { next }
        /^[ \t]*</ { web = 1; next }
        { split($1, f, /[;,#]/)
          if (v4(f[1]) || (f[1] ~ /:.*:/ && f[1] ~ /^[0-9a-fA-F:]+(\/[0-9]+)?$/)) good++; else bad++ }
        END {
            if (web) print "it is a web page or XML"
            else if (!good) print "no valid address"
            else if (!((bad <= 3 && bad < good) || bad * 10 <= good + bad)) print bad " of " good + bad " lines are no address"
        }' "$1"
}

# Update single feed
nftban_feeds_update_single() {
    local feed_name="$1"
    local no_sync="${2:-false}"  # Optional: skip sync (for batch updates)

    nftban_feeds_log INFO "Updating feed: $feed_name"

    # Get feed properties
    local feed_url
    feed_url=$(nftban_feeds_get_property "$feed_name" "URL")
    local feed_enabled
    feed_enabled=$(nftban_feeds_get_property "$feed_name" "ENABLED")

    if [[ "$feed_enabled" != "true" ]]; then
        nftban_feeds_log WARN "Feed is disabled, skipping: $feed_name"
        return 0
    fi

    # v1.238 (BUG-FEEDS-ENABLE-ROOT-WRITES-INTO-SERVICE-ACCOUNT-OWNED-CACHE): with nftban-core
    # installed, the one Go downloader refreshes the feed (root-owned feeds/ only, refresh record,
    # ends with the daemon full sync, so no_sync does not apply). The curl path below runs only
    # on a host without nftban-core.
    local _core="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
    if [[ -x "$_core" ]]; then
        if "$_core" feeds update "$feed_name"; then
            return 0
        fi
        nftban_feeds_log ERROR "Feed update failed: $feed_name (nftban-core feeds update)"
        return 1
    fi

    # v1.238: a provider feed (FEED_<NAME>_FORMAT, e.g. abuseipdb) needs its API key and the
    # provider's response format: only nftban-core handles it, never this curl fallback.
    local feed_format
    feed_format=$(nftban_feeds_get_property "$feed_name" "FORMAT")
    if [[ -n "$feed_format" ]]; then
        nftban_feeds_log ERROR "Feed $feed_name (format $feed_format) needs nftban-core; not downloaded by the shell fallback"
        return 1
    fi

    # Ensure directories exist
    mkdir -p "$NFTBAN_FEEDS_STORAGE_DIR" || return 1

    # TLS enforcement (v1.19.0): reject plaintext HTTP feed URLs
    if [[ "$feed_url" =~ ^http:// ]]; then
        nftban_feeds_log ERROR "Rejecting insecure HTTP feed URL (TLS required): $feed_url"
        return 1
    fi

    # Download feed with configurable timeout (v1.19.0)
    local feed_timeout="${FEEDS_DOWNLOAD_TIMEOUT:-30}"
    # v1.238: never write as root into /var/cache/nftban/feeds (owned by the nftban service
    # account, which could plant a symlink at the name): a private mktemp directory (0700, root).
    local _dl_dir
    _dl_dir=$(nftban_mktemp_dir nftban-feed) || return 1
    local temp_file="${_dl_dir}/${feed_name}.tmp"
    nftban_feeds_log DEBUG "Downloading: $feed_url (timeout: ${feed_timeout}s)"

    # v1.19.0: Add max download size limit to prevent DoS (R05)
    local max_size="${FEEDS_MAX_DOWNLOAD_SIZE:-52428800}"  # 50MB default
    # v1.242: -f, an error page of the provider is a failed download
    if ! curl -fsSL --connect-timeout "$feed_timeout" --max-time "$feed_timeout" --max-filesize "$max_size" "$feed_url" > "$temp_file" 2>/dev/null; then
        nftban_feeds_log ERROR "Download failed: $feed_name"
        rm -rf -- "$_dl_dir"
        return 1
    fi

    local list_problem
    list_problem=$(_nftban_feeds_list_problem "$temp_file") || list_problem="it cannot be read"
    if [[ -n "$list_problem" ]]; then
        nftban_feeds_log ERROR "Feed is not an address list ($list_problem), previous list kept: $feed_name"
        rm -rf -- "$_dl_dir"
        return 1
    fi

    # Parse with Go binary (FAST!) or fallback to bash
    # Store files in lowercase for consistency with Go binary expectations
    local feed_name_lowercase
    feed_name_lowercase=$(echo "$feed_name" | tr '[:upper:]' '[:lower:]')
    local parsed_file="${NFTBAN_FEEDS_STORAGE_DIR}/${feed_name_lowercase}.txt"
    local parse_result=""

    # Parse feed file to extract IPs and CIDRs (bash parser - handles all formats)
    # Note: Go binary is used for 'feeds load' and 'feeds sync' operations
    # v1.19.0: Support both IPv4 and IPv6 addresses/CIDRs
    local clean_lines
    clean_lines=$(grep -v '^\s*$' "$temp_file" | \
                  grep -v '^\s*#' | \
                  grep -v '^\s*;' | \
                  sed 's/[[:space:]]*;.*//' | \
                  sed 's/[[:space:]]*#.*//')

    # Extract IPv4 addresses/CIDRs
    local ipv4_result
    ipv4_result=$(echo "$clean_lines" | \
                  grep -oE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(/[0-9]{1,2})?' || true)

    # Extract IPv6 addresses/CIDRs (e.g., 2001:db8::/32, ::1, fe80::1/64)
    local ipv6_result
    ipv6_result=$(echo "$clean_lines" | \
                  grep -oE '^[0-9a-fA-F:]+:+[0-9a-fA-F:]*((/[0-9]{1,3})?)' || true)

    # Combine IPv4 and IPv6 results
    # v1.24.0: Add || true to prevent pipefail when all lines are empty
    parse_result=$(printf '%s\n%s' "$ipv4_result" "$ipv6_result" | grep -v '^\s*$' | sort -u || true)

    # v1.19.0: Write to staging file first, validate, then atomically rename (R05)
    # This preserves last-known-good data on validation failure
    # v1.59.1 TOCTOU: Set perms before rename (prevents window with wrong perms)
    local staging_file="${parsed_file}.staging"
    echo "$parse_result" > "${staging_file}.tmp"
    # v1.238 (SEC-FEED-STAGING-SNAPSHOTS-OWNED-BY-NFTBAN-ACCOUNT, fhs-spec feeds/*.txt): root:nftban,
    # group read for the exporter and operators; the service account does not own enforced content.
    chown root:nftban "${staging_file}.tmp" 2>/dev/null || true
    chmod 640 "${staging_file}.tmp" 2>/dev/null || true
    mv -f "${staging_file}.tmp" "$staging_file"
    local ip_count
    # v1.18.1 FIX: Prevent exit code 1 when parse_result is empty
    ip_count=$(echo "$parse_result" | grep -c . || true)
    ip_count=${ip_count:-0}

    # Validate minimum entries
    local min_entries
    # v1.18.1 FIX: Prevent exit code 1 when config missing or no match
    min_entries=$(grep "^FEEDS_MIN_ENTRIES=" "$NFTBAN_FEEDS_CONFIG" 2>/dev/null | cut -d'=' -f2 | cut -d'#' -f1 | tr -d '" ' | grep -oE '[0-9]+' || echo "10")
    min_entries=${min_entries:-10}

    # Final validation — on failure, keep last-known-good parsed_file intact.
    # v1.242: only an empty result is refused; a short list can be right (the content was checked above).
    if [[ $ip_count -eq 0 ]]; then
        nftban_feeds_log ERROR "Feed has no entries, previous list kept: $feed_name"
        rm -f "$staging_file"; rm -rf -- "$_dl_dir"
        return 1
    fi
    if [[ $ip_count -lt $min_entries ]]; then
        nftban_feeds_log WARN "Feed has only $ip_count entries (FEEDS_MIN_ENTRIES=$min_entries), accepted: $feed_name"
    fi

    # v1.19.0: Enforce FEEDS_MAX_ENTRIES — truncate oversized feeds to prevent memory exhaustion
    local max_entries
    max_entries=$(grep "^FEEDS_MAX_ENTRIES=" "$NFTBAN_FEEDS_CONFIG" 2>/dev/null | cut -d'=' -f2 | cut -d'#' -f1 | tr -d '" ' | grep -oE '[0-9]+' || echo "500000")
    max_entries=${max_entries:-500000}
    if [[ $ip_count -gt $max_entries ]]; then
        nftban_feeds_log WARNING "Feed $feed_name has $ip_count entries, truncating to $max_entries"
        head -n "$max_entries" "$staging_file" > "${staging_file}.trunc"
        mv "${staging_file}.trunc" "$staging_file"
        ip_count=$max_entries
    fi

    # Validation passed — atomically promote staging to production
    mv "$staging_file" "$parsed_file"

    nftban_feeds_log INFO "Feed updated: $feed_name ($ip_count IPs)"

    # Cleanup
    rm -rf -- "$_dl_dir"

    # Sync to nftables (unless told to skip for batch updates)
    if [[ "$no_sync" != "true" ]]; then
        # ARCHITECTURE COMPLIANCE: Always use timer-based queue for nftables sync
        # NEVER execute synchronous sync - all feeds/ban/unban/countries managed by timer
        # This prevents system crashes when loading thousands of IPs at once
        if command -v nftban_queue_add &>/dev/null; then
            nftban_queue_add "feeds_sync" "Feed updated: $feed_name" >/dev/null 2>&1
        else
            nftban_feeds_log "WARN" "Queue function not available, sync will run on next timer cycle"
        fi
    fi

    return 0
}

# Update all enabled feeds
nftban_feeds_update_all() {
    # Master enable switch, resolved through the ONE canonical authority.
    #
    # ⛔ THIS WAS FAIL-OPEN. `${NFTBAN_FEEDS_ENABLED:-YES}` treated an ABSENT
    #    master gate as enabled, while the shipped configuration explicitly
    #    defaults it to false — so a host with no readable authority ran feed
    #    updates that its configuration never asked for. Absent authority is not
    #    affirmative enablement.
    # ⛔ IT ALSO REQUIRED EXACTLY "YES". A host configured NFTBAN_FEEDS_ENABLED
    #    ="true" was silently skipped here while autoheal saw the same value as
    #    enabled. One parser now answers for both.
    if declare -f nftban_module_effective_enabled >/dev/null 2>&1; then
        if ! nftban_module_effective_enabled feeds; then
            nftban_feeds_log INFO "Feeds master gate is not enabled (NFTBAN_FEEDS_ENABLED=${NFTBAN_FEEDS_ENABLED:-<unset>})"
            echo "Feeds module is disabled. Enable with: nftban config set NFTBAN_FEEDS_ENABLED=true"
            return 0
        fi
    else
        # The authority itself is unreachable. That is UNAVAILABLE, not enabled:
        # fail closed rather than update feeds on an unverifiable gate.
        nftban_feeds_log ERROR "Module enablement authority unavailable — refusing to update feeds (this is NOT 'disabled', the gate could not be read)"
        echo "Feeds enablement could not be determined (module authority unavailable). No feeds were updated." >&2
        return 1
    fi

    # Check if another update is already running
    if _feeds_is_locked; then
        echo "⚠️  Another feed update is already running"
        echo ""
        echo "If this is stuck, check: ps aux | grep 'nftban feeds'"
        echo "Lock file: $NFTBAN_FEEDS_LOCKFILE"
        nftban_feeds_log WARN "Update skipped: another update is already running"
        return 1
    fi

    # Acquire lock with timeout
    if ! _feeds_lock; then
        echo "❌ Failed to acquire lock (timeout after 30 seconds)"
        echo ""
        echo "Another update may be running or system is overloaded."
        echo "Wait and try again, or check: ps aux | grep 'nftban feeds'"
        nftban_feeds_log ERROR "Failed to acquire update lock (timeout)"
        return 1
    fi

    # Ensure lock is released on exit
    trap '_feeds_unlock' EXIT INT TERM

    nftban_feeds_log INFO "Updating all enabled feeds... (lock acquired)"

    echo "⏳ Downloading all enabled feeds..."
    echo ""

    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    local success_count=0
    local fail_count=0
    local _load_failed=0

    # Download all feeds WITHOUT syncing (sync once at the end for efficiency)
    for feed in $all_feeds; do
        local enabled
        enabled=$(nftban_feeds_get_property "$feed" "ENABLED")

        if [[ "$enabled" == "true" ]]; then
            echo "  → Downloading: $feed"
            if nftban_feeds_update_single "$feed" "true"; then
                success_count=$((success_count + 1))
            else
                fail_count=$((fail_count + 1))
            fi
        fi
    done

    echo ""
    echo "✓ Downloaded $success_count feed(s), $fail_count failed"

    nftban_feeds_log INFO "Update complete: $success_count succeeded, $fail_count failed"

    # Immediately load feeds into nftables using Go binary (central config path)
    echo ""
    echo "⏳ Loading feeds into nftables..."
    if [[ -x "${NFTBAN_FEEDS_BINARY}" ]]; then
        # v1.24.0: Capture output first to avoid pipefail when grep matches nothing
        local _feeds_output="" _load_rc=0
        _feeds_output=$("${NFTBAN_FEEDS_BINARY}" feeds load 2>&1) || _load_rc=$?
        local _feeds_summary=""
        _feeds_summary=$(echo "$_feeds_output" | grep -E "^(✅|⚠️|Feed entries:|Total)" || true)
        if [[ -n "$_feeds_summary" && $_load_rc -eq 0 ]]; then
            echo "$_feeds_summary"
            nftban_feeds_log INFO "Feeds loaded into nftables successfully"
            echo ""
        else
            [[ -n "$_feeds_summary" ]] && echo "$_feeds_summary"
            nftban_feeds_log ERROR "Failed to load feeds into nftables (rc=${_load_rc})"
            echo "❌ Failed to load feeds - check logs"
            echo ""
            _load_failed=1
        fi
    else
        nftban_feeds_log "WARN" "Go binary not found at ${NFTBAN_FEEDS_BINARY}, feeds downloaded but not loaded"
        echo "⚠️ Feeds downloaded but Go binary not found at: ${NFTBAN_FEEDS_BINARY}"
        echo "   Check NFTBAN_CORE_BIN in /etc/nftban/nftban.conf"
        echo ""
        _load_failed=1
    fi

    # v1.240 (OPEN_FEEDS_UPDATE_RC0_FALSE_SUCCESS): this returned 0 after counting failed
    # downloads and after a failed load, so the caller and the feeds timer reported success.
    # Same outcome rule as the Go path (cmd_feeds.go updateOutcome): a failed download or a
    # load that did not complete is non-zero. Lock will be released by trap.
    if [[ $fail_count -gt 0 || $_load_failed -ne 0 ]]; then
        return 1
    fi
    return 0
}

# Sync all enabled feeds to nftables (Go-optimized with bash fallback)
nftban_feeds_sync_to_nftables() {
    nftban_feeds_log INFO "Syncing feeds to nftables (v2.1 architecture)..."

    # v2.1: Feeds go to main blacklist_ipv4/blacklist_ipv6 sets
    # No separate feeds sets - CIDR aggregation, lower memory, no duplicates

    # Verify blacklist sets exist (should be created by nftables.conf)
    if ! timeout 10s nft list set ${NFTBAN_TABLE_IPV4} blacklist_ipv4 >/dev/null 2>&1; then
        nftban_feeds_log ERROR "IPv4 blacklist set missing! Run: nftban firewall rebuild"
        return 1
    fi

    if ! timeout 10s nft list set ${NFTBAN_TABLE_IPV6} blacklist_ipv6 >/dev/null 2>&1; then
        nftban_feeds_log ERROR "IPv6 blacklist set missing! Run: nftban firewall rebuild"
        return 1
    fi

    # Check if Go binary is available (v0.6.0)
    local go_binary="${NFTBAN_LIB_DIR}/bin/nftban-feeds"
    if [[ -x "$go_binary" ]]; then
        nftban_feeds_log INFO "Using Go-optimized feed loader (fast, atomic)"
        nftban_feeds_sync_to_nftables_go
        return $?
    else
        nftban_feeds_log INFO "Using bash feed loader (Go binary not found)"
        nftban_feeds_sync_to_nftables_bash
        return $?
    fi
}

# Go-optimized feed sync (v0.6.0)
nftban_feeds_sync_to_nftables_go() {
    local go_binary="${NFTBAN_LIB_DIR}/bin/nftban-feeds"

    # Get list of enabled feeds
    local enabled_feeds
    enabled_feeds=$(nftban_feeds_list_enabled | tr '\n' ',' | sed 's/,$//')

    if [[ -z "$enabled_feeds" ]]; then
        nftban_feeds_log INFO "No feeds enabled"
        return 0
    fi

    nftban_feeds_log INFO "Enabled feeds: $enabled_feeds"

    # Convert feed names to lowercase for Go binary compatibility
    # Go binary expects: "spamhaus_drop", Bash config has: "SPAMHAUS_DROP"
    local enabled_feeds_lowercase
    enabled_feeds_lowercase=$(echo "$enabled_feeds" | tr '[:upper:]' '[:lower:]')

    nftban_feeds_log DEBUG "Calling Go binary with: $enabled_feeds_lowercase"

    # Call Go binary with atomic loading
    if "$go_binary" sync "$enabled_feeds_lowercase" 2>&1 | nftban_log_tee "$NFTBAN_FEEDS_LOG"; then
        nftban_feeds_log INFO "Go feed sync completed successfully"
        return 0
    else
        nftban_feeds_log ERROR "Go feed sync failed, falling back to bash"
        nftban_feeds_sync_to_nftables_bash
        return $?
    fi
}

# =============================================================================
# CIDR MERGING FOR BASH FALLBACK
# =============================================================================
# nftables interval sets CANNOT have overlapping ranges. Multiple feeds often
# contain overlapping CIDRs (e.g., 1.0.0.0/8 and 1.0.0.0/24). This function
# merges them to prevent "conflicting intervals" errors.
#
# Priority order:
# 1. aggregate6 (Python tool, best CIDR aggregation)
# 2. netmask (C tool, good aggregation)
# 3. Pure bash fallback (removes contained CIDRs)
# =============================================================================

# Merge overlapping CIDRs in a file
# v1.19.0: Delegate to shared library if available, else use inline fallback
# Usage: _feeds_merge_cidrs <input_file> <output_file> <ip_version>
# ip_version: 4 or 6
_feeds_merge_cidrs() {
    # Prefer shared library (also used by geoban)
    if declare -f nftban_cidr_merge &>/dev/null; then
        nftban_cidr_merge "$@"
        return $?
    fi
    # Inline fallback for backward compatibility:
    local input_file="$1"
    local output_file="$2"
    local ip_version="${3:-4}"

    if [[ ! -s "$input_file" ]]; then
        : > "$output_file"
        return 0
    fi

    local input_count
    input_count=$(wc -l < "$input_file")

    # Method 1: aggregate6 (best - handles all edge cases)
    if command -v aggregate6 &>/dev/null; then
        nftban_feeds_log DEBUG "Using aggregate6 for CIDR merging (IPv${ip_version})"
        if [[ "$ip_version" == "4" ]]; then
            aggregate6 -4 < "$input_file" > "$output_file" 2>/dev/null
        else
            aggregate6 -6 < "$input_file" > "$output_file" 2>/dev/null
        fi
        local output_count
        output_count=$(wc -l < "$output_file")
        local merged=$((input_count - output_count))
        [[ $merged -gt 0 ]] && nftban_feeds_log INFO "CIDR merge (aggregate6): ${input_count} -> ${output_count} (merged ${merged} overlaps)"
        return 0
    fi

    # Method 2: netmask (good alternative)
    if command -v netmask &>/dev/null && [[ "$ip_version" == "4" ]]; then
        nftban_feeds_log DEBUG "Using netmask for CIDR merging (IPv4)"
        # netmask can aggregate but needs special handling
        # Convert to ranges and back - this merges overlapping
        netmask -c < "$input_file" 2>/dev/null | sort -u > "$output_file"
        local output_count
        output_count=$(wc -l < "$output_file")
        local merged=$((input_count - output_count))
        [[ $merged -gt 0 ]] && nftban_feeds_log INFO "CIDR merge (netmask): ${input_count} -> ${output_count} (merged ${merged} overlaps)"
        return 0
    fi

    # Method 3: Pure bash fallback - remove obvious overlaps
    # This removes smaller CIDRs that are contained within larger ones
    # Not as comprehensive as aggregate6 but handles the most common cases
    nftban_feeds_log DEBUG "Using bash fallback for CIDR deduplication (IPv${ip_version})"
    _feeds_merge_cidrs_bash "$input_file" "$output_file" "$ip_version"
}

# Pure bash CIDR overlap removal
# Removes CIDRs that are contained within larger CIDRs
_feeds_merge_cidrs_bash() {
    local input_file="$1"
    local output_file="$2"
    local ip_version="${3:-4}"

    local temp_sorted="${input_file}.sorted"
    local temp_filtered="${input_file}.filtered"

    # Sort by prefix length (largest networks first, i.e., smallest prefix number)
    # Format: prefix_len|cidr for sorting
    if [[ "$ip_version" == "4" ]]; then
        # IPv4: extract prefix length, default to /32 for bare IPs
        while IFS= read -r cidr; do
            [[ -z "$cidr" ]] && continue
            if [[ "$cidr" == */* ]]; then
                local prefix="${cidr##*/}"
                printf '%02d|%s\n' "$prefix" "$cidr"
            else
                printf '32|%s/32\n' "$cidr"
            fi
        done < "$input_file" | sort -t'|' -k1,1n -k2,2 | cut -d'|' -f2 > "$temp_sorted"
    else
        # IPv6: extract prefix length, default to /128 for bare IPs
        while IFS= read -r cidr; do
            [[ -z "$cidr" ]] && continue
            if [[ "$cidr" == */* ]]; then
                local prefix="${cidr##*/}"
                printf '%03d|%s\n' "$prefix" "$cidr"
            else
                printf '128|%s/128\n' "$cidr"
            fi
        done < "$input_file" | sort -t'|' -k1,1n -k2,2 | cut -d'|' -f2 > "$temp_sorted"
    fi

    # Now filter: keep only CIDRs not contained in a larger one
    # We process from largest (smallest prefix) to smallest (largest prefix)
    : > "$temp_filtered"
    declare -a kept_cidrs=()

    while IFS= read -r cidr; do
        [[ -z "$cidr" ]] && continue
        local dominated=false

        # Check if this CIDR is contained within any already-kept CIDR
        for kept in "${kept_cidrs[@]}"; do
            if _cidr_contains "$kept" "$cidr" "$ip_version"; then
                dominated=true
                break
            fi
        done

        if [[ "$dominated" == "false" ]]; then
            echo "$cidr" >> "$temp_filtered"
            kept_cidrs+=("$cidr")
        fi
    done < "$temp_sorted"

    # Move result to output
    mv "$temp_filtered" "$output_file"
    rm -f "$temp_sorted"

    local input_count output_count merged
    input_count=$(wc -l < "$input_file")
    output_count=$(wc -l < "$output_file")
    merged=$((input_count - output_count))
    [[ $merged -gt 0 ]] && nftban_feeds_log INFO "CIDR merge (bash): ${input_count} -> ${output_count} (removed ${merged} contained CIDRs)"
}

# Check if CIDR A contains CIDR B (IPv4)
# Returns 0 if A contains B, 1 otherwise
_cidr_contains() {
    local cidr_a="$1"
    local cidr_b="$2"
    local ip_version="${3:-4}"

    if [[ "$ip_version" == "4" ]]; then
        _cidr_contains_ipv4 "$cidr_a" "$cidr_b"
    else
        _cidr_contains_ipv6 "$cidr_a" "$cidr_b"
    fi
}

# IPv4 containment check
_cidr_contains_ipv4() {
    local cidr_a="$1"
    local cidr_b="$2"

    # Parse CIDR A
    local net_a="${cidr_a%/*}"
    local prefix_a="${cidr_a##*/}"
    [[ "$prefix_a" == "$cidr_a" ]] && prefix_a=32

    # Parse CIDR B
    local net_b="${cidr_b%/*}"
    local prefix_b="${cidr_b##*/}"
    [[ "$prefix_b" == "$cidr_b" ]] && prefix_b=32

    # A can only contain B if A's prefix is smaller or equal
    [[ $prefix_a -gt $prefix_b ]] && return 1

    # Convert IPs to integers
    local -a octets_a octets_b
    IFS='.' read -ra octets_a <<< "$net_a"
    IFS='.' read -ra octets_b <<< "$net_b"

    local int_a=$(( (octets_a[0] << 24) + (octets_a[1] << 16) + (octets_a[2] << 8) + octets_a[3] ))
    local int_b=$(( (octets_b[0] << 24) + (octets_b[1] << 16) + (octets_b[2] << 8) + octets_b[3] ))

    # Calculate network mask for A
    local mask=$(( 0xFFFFFFFF << (32 - prefix_a) & 0xFFFFFFFF ))

    # B is contained in A if (B & mask_A) == (A & mask_A)
    [[ $(( int_b & mask )) -eq $(( int_a & mask )) ]]
}

# IPv6 containment check (simplified - compares prefix bits)
_cidr_contains_ipv6() {
    local cidr_a="$1"
    local cidr_b="$2"

    # Parse prefixes
    local prefix_a="${cidr_a##*/}"
    local prefix_b="${cidr_b##*/}"
    [[ "$prefix_a" == "$cidr_a" ]] && prefix_a=128
    [[ "$prefix_b" == "$cidr_b" ]] && prefix_b=128

    # A can only contain B if A's prefix is smaller or equal
    [[ $prefix_a -gt $prefix_b ]] && return 1

    # For IPv6, we use a simpler string comparison of the network portion
    # This works for most common cases but isn't perfect
    local net_a="${cidr_a%/*}"
    local net_b="${cidr_b%/*}"

    # Expand IPv6 addresses to full form for comparison
    local expanded_a expanded_b
    expanded_a=$(_expand_ipv6 "$net_a")
    expanded_b=$(_expand_ipv6 "$net_b")

    # Compare the first prefix_a bits
    local chars_to_compare=$(( (prefix_a + 3) / 4 ))  # Hex chars needed
    local prefix_str_a="${expanded_a:0:$chars_to_compare}"
    local prefix_str_b="${expanded_b:0:$chars_to_compare}"

    [[ "$prefix_str_a" == "$prefix_str_b" ]]
}

# Expand IPv6 address to full 32-char hex form (no colons)
_expand_ipv6() {
    local addr="$1"

    # Handle :: expansion
    if [[ "$addr" == *"::"* ]]; then
        local left="${addr%%::*}"
        local right="${addr#*::}"
        local left_groups=0 right_groups=0

        [[ -n "$left" ]] && left_groups=$(echo "$left" | tr -cd ':' | wc -c)
        # v1.19.20 FIX
        [[ -n "$left" ]] && { ((left_groups++)) || true; }
        [[ -n "$right" ]] && right_groups=$(echo "$right" | tr -cd ':' | wc -c)
        # v1.19.20 FIX
        [[ -n "$right" ]] && { ((right_groups++)) || true; }

        local missing=$((8 - left_groups - right_groups))
        local zeros=""
        for ((i=0; i<missing; i++)); do
            zeros="${zeros}:0000"
        done

        if [[ -z "$left" ]]; then
            addr="${zeros#:}:$right"
        elif [[ -z "$right" ]]; then
            addr="$left$zeros"
        else
            addr="$left$zeros:$right"
        fi
    fi

    # Now expand each group to 4 hex chars
    IFS=':' read -ra groups <<< "$addr"
    for group in "${groups[@]}"; do
        printf '%04x' "0x${group:-0}" 2>/dev/null || printf '0000'
    done
}

# Bash feed sync (fallback, v0.6.0) - ATOMIC RELOAD
nftban_feeds_sync_to_nftables_bash() {
    # v1.241 (firewall integrity, RC1): the lists and the nft file are built in a private
    # directory under the root-only /run/nftban-writers (fhs-spec.yaml 2710 root:nftban), not in
    # /var/cache/nftban/feeds, which the nftban service account owns: there it could pre-create or
    # swap these fixed names (a link turns root's `: >` into a truncation of any file; a swapped
    # feeds.nft is what apply_ruleset would load). Gate: scripts/ci/check-nft-script-root-dir.sh.
    local work
    work=$(mktemp -d "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_feeds.XXXXXX") || {
        nftban_feeds_log ERROR "Cannot create a private work directory in ${NFTBAN_WRITERS_DIR:-/run/nftban-writers} (root only)"
        return 1
    }
    # Collect all IPs from enabled feeds
    local ipv4_list="${work}/feeds_ipv4.tmp"
    local ipv6_list="${work}/feeds_ipv6.tmp"
    local ipv4_merged="${work}/feeds_ipv4_merged.tmp"
    local ipv6_merged="${work}/feeds_ipv6_merged.tmp"

    : > "$ipv4_list"
    : > "$ipv6_list"

    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    for feed in $all_feeds; do
        local enabled
        enabled=$(nftban_feeds_get_property "$feed" "ENABLED")

        if [[ "$enabled" == "true" ]]; then
            # Convert to lowercase for filename (files are saved as lowercase)
            local feed_lowercase
            feed_lowercase=$(echo "$feed" | tr '[:upper:]' '[:lower:]')
            local feed_file="${NFTBAN_FEEDS_STORAGE_DIR}/${feed_lowercase}.txt"
            if [[ -f "$feed_file" ]]; then
                # Separate IPv4 and IPv6
                while IFS= read -r ip; do
                    if [[ "$ip" =~ : ]]; then
                        echo "$ip" >> "$ipv6_list"
                    else
                        echo "$ip" >> "$ipv4_list"
                    fi
                done < "$feed_file"
            fi
        fi
    done

    # Sort unique first, then merge overlapping CIDRs
    # This is CRITICAL for nftables interval sets which reject overlapping ranges
    local ipv4_count=0
    local ipv6_count=0

    if [[ -s "$ipv4_list" ]]; then
        sort -u "$ipv4_list" -o "$ipv4_list"
        _feeds_merge_cidrs "$ipv4_list" "$ipv4_merged" 4 || { nftban_feeds_log ERROR "IPv4 CIDR merge failed: no IPv4 feed entries in this fallback file (the daemon full sync still loads them from the stored feed files)"; : > "$ipv4_merged"; }
        mv "$ipv4_merged" "$ipv4_list"
        ipv4_count=$(wc -l < "$ipv4_list")
    fi

    if [[ -s "$ipv6_list" ]]; then
        sort -u "$ipv6_list" -o "$ipv6_list"
        _feeds_merge_cidrs "$ipv6_list" "$ipv6_merged" 6 || { nftban_feeds_log ERROR "IPv6 CIDR merge failed: no IPv6 feed entries in this fallback file (the daemon full sync still loads them from the stored feed files)"; : > "$ipv6_merged"; }
        mv "$ipv6_merged" "$ipv6_list"
        ipv6_count=$(wc -l < "$ipv6_list")
    fi

    # Build nftables file for atomic reload (v1.18.0 architecture - dedicated feed sets)
    local nft_file="${work}/feeds.nft" generated_at
    # Taken before the heredoc: no command substitution runs inside its body (heredoc-safety gate).
    generated_at=$(date)
    cat > "$nft_file" << EOF
#!/usr/sbin/nft -f
# NFTBan Feed Sync - Generated ${generated_at}
# IPv4: $ipv4_count | IPv6: $ipv6_count
# Architecture: v2.1 (feeds go to main blacklist sets)

EOF

    # Add IPv4 elements to ip nftban blacklist_ipv4
    if [[ -s "$ipv4_list" ]]; then
        echo "add element ${NFTBAN_TABLE_IPV4} blacklist_ipv4 {" >> "$nft_file"
        sort -u "$ipv4_list" | sed 's/$/,/' | sed '$ s/,$//' >> "$nft_file"
        echo "}" >> "$nft_file"
        echo "" >> "$nft_file"
    fi

    # Add IPv6 elements to ip6 nftban blacklist_ipv6
    if [[ -s "$ipv6_list" ]]; then
        echo "add element ${NFTBAN_TABLE_IPV6} blacklist_ipv6 {" >> "$nft_file"
        sort -u "$ipv6_list" | sed 's/$/,/' | sed '$ s/,$//' >> "$nft_file"
        echo "}" >> "$nft_file"
    fi

    # v1.213.0 SET_APPLY_SINGLE_WRITER (Design A): the durable per-feed source
    # (/var/lib/nftban/feeds/*.txt) is already written upstream; trigger a FULL
    # daemon sync (which reconciles blacklist_ipv4/_ipv6 from those same durable
    # files) instead of pushing an additive add-element. On IPC failure fall back
    # to the legacy additive apply of "$nft_file" (mixed-version rollout safety),
    # emitting a visible WARN. Ordering is write-durable-source-THEN-sync.
    if nft_ipc_sync_or_apply "feeds" "$nft_file" 2>&1 | tee -a "$work/sync.out" | nftban_log_tee "$NFTBAN_FEEDS_LOG"; then
        if grep -q 'full sync PARTIAL' "$work/sync.out" 2>/dev/null; then
            nftban_feeds_log WARN "Sync PARTIAL: some requested state was NOT committed (reasons above)"
        else
            nftban_feeds_log INFO "Sync complete: $ipv4_count IPv4, $ipv6_count IPv6 (CIDRs merged)"
        fi
    else
        nftban_feeds_log ERROR "Atomic reload failed"
        rm -rf -- "$work"
        return 1
    fi

    rm -rf -- "$work"
    return 0
}

# =============================================================================
# STATUS & INFORMATION
# =============================================================================

# List all feeds with status
nftban_feeds_list_simple() {
    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    for feed in $all_feeds; do
        local enabled
        enabled=$(nftban_feeds_get_property "$feed" "ENABLED")
        local category
        category=$(nftban_feeds_get_property "$feed" "CATEGORY")
        local description
        description=$(nftban_feeds_get_property "$feed" "DESCRIPTION")

        local status_icon="[✗]"
        [[ "$enabled" == "true" ]] && status_icon="[✓]"

        printf "%-4s %-30s %-15s %s\n" "$status_icon" "$feed" "$category" "$description"
    done
}

# Get feed statistics
nftban_feeds_get_stats() {
    local all_feeds
    all_feeds=$(nftban_feeds_discover_all)

    local total_count=0
    local enabled_count=0
    local total_ips=0

    for feed in $all_feeds; do
        total_count=$((total_count + 1))

        local enabled
        enabled=$(nftban_feeds_get_property "$feed" "ENABLED")

        if [[ "$enabled" == "true" ]]; then
            enabled_count=$((enabled_count + 1))

            # Convert to lowercase for filename (files are saved as lowercase)
            local feed_lowercase
            feed_lowercase=$(echo "$feed" | tr '[:upper:]' '[:lower:]')
            local feed_file="${NFTBAN_FEEDS_STORAGE_DIR}/${feed_lowercase}.txt"
            if [[ -f "$feed_file" ]]; then
                local count
                count=$(wc -l < "$feed_file")
                ((total_ips += count))
            fi
        fi
    done

    # v1.238: "selected" (the per-feed choice) and snapshot entries (lines of the feed files —
    # often CIDRs, not single IPs). Whether they are enforced is the feed authority's answer.
    echo "$enabled_count/$total_count feeds selected | $total_ips snapshot entries"
}

# Export functions
export -f nftban_feeds_discover_all
export -f nftban_feeds_get_property
export -f nftban_feeds_set_property
export -f nftban_feeds_property_source
export -f _nftban_feeds_selection_readback
export -f nftban_feeds_get_by_category
export -f nftban_feeds_get_categories
export -f nftban_feeds_removed_in
export -f nftban_feeds_removed_why
export -f nftban_feeds_enable
export -f nftban_feeds_disable
export -f nftban_feeds_update_single
export -f nftban_feeds_update_all
export -f nftban_feeds_sync_to_nftables
export -f nftban_feeds_list_simple
export -f nftban_feeds_get_stats
export -f nftban_feeds_log

# =============================================================================
# TASK QUEUE INTEGRATION
# =============================================================================
# Source task queue at end to make nftban_queue_add available for async operations
# Guard above prevents circular dependency (task_queue.sh sources this file)
# The queue is optional here (|| true), but under set -u an unset directory variable inside the
# helper aborts the whole shell rather than failing the source, so it is sourced only when the
# directories it derives its paths from are set (nftban.conf sets them on installed hosts).
# Without them `nftban feeds --help` (no config, e.g. CI) aborted with rc=1 (v1.238 part B).
if [[ -n "${NFTBAN_DATA_DIR:-}" && -n "${NFTBAN_RUN_DIR:-}" && -n "${NFTBAN_LOG_DIR:-}" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/helpers/nftban_task_queue.sh" 2>/dev/null || true
fi
