#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_file_utils" meta:type="lib" meta:version="1.39.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Centralized file age, freshness, and staleness checking utilities"
# meta:inventory.files="/usr/lib/nftban/lib/nftban_file_utils.sh"
# meta:inventory.binaries="stat,date"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"

set -Eeuo pipefail

# USAGE:
#   source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_file_utils.sh"
#
#   # Get file age in seconds
#   age=$(nftban_file_age "/path/to/file")
#
#   # Check if file is fresh (within threshold)
#   if nftban_file_is_fresh "/path/to/file" 300; then
#       echo "File is fresh (less than 5 minutes old)"
#   fi
#
#   # Check if file is stale (older than threshold)
#   if nftban_file_is_stale "/path/to/file" 600; then
#       echo "File is stale (more than 10 minutes old)"
#   fi
#
#   # Get modification timestamp
#   mtime=$(nftban_file_mtime "/path/to/file")
#
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_FILE_UTILS_LOADED:-}" ]] && return 0
_NFTBAN_FILE_UTILS_LOADED=1

# =============================================================================
# FILE AGE FUNCTIONS
# =============================================================================

nftban_file_mtime() {
    # Get file modification time as Unix timestamp
    # Usage: nftban_file_mtime "/path/to/file"
    # Returns: Unix timestamp (seconds since epoch), or 0 if file doesn't exist
    # Exit code: 0=success, 1=file not found
    #
    # Examples:
    #   mtime=$(nftban_file_mtime "/var/log/nftban/bans.log")
    #   echo "Last modified: $(date -d @$mtime)"

    local filepath="$1"

    if [[ ! -e "$filepath" ]]; then
        echo "0"
        return 1
    fi

    # Try GNU stat first (-c format), then BSD stat (-f format)
    local mtime
    mtime=$(stat -c %Y "$filepath" 2>/dev/null || stat -f %m "$filepath" 2>/dev/null || echo 0)
    echo "$mtime"
    return 0
}

nftban_file_age() {
    # Get file age in seconds since last modification
    # Usage: nftban_file_age "/path/to/file"
    # Returns: Age in seconds, or 0 if file doesn't exist
    # Exit code: 0=success, 1=file not found
    #
    # Examples:
    #   age=$(nftban_file_age "/var/cache/nftban/stats.json")
    #   echo "File is ${age} seconds old"

    local filepath="$1"

    if [[ ! -e "$filepath" ]]; then
        echo "0"
        return 1
    fi

    local mtime current_time
    mtime=$(nftban_file_mtime "$filepath")
    current_time=$(date +%s)

    echo $(( current_time - mtime ))
    return 0
}

nftban_file_is_fresh() {
    # Check if file was modified within the specified threshold
    # Usage: nftban_file_is_fresh "/path/to/file" [max_age_seconds]
    # Arguments:
    #   $1 - File path to check
    #   $2 - Maximum age in seconds (default: 120)
    # Returns:
    #   0 - File exists and is fresh (age < max_age)
    #   1 - File is stale (age >= max_age)
    #   2 - File does not exist
    #
    # Examples:
    #   # Check if cache is fresh (less than 5 minutes old)
    #   if nftban_file_is_fresh "/var/cache/nftban/metrics.json" 300; then
    #       echo "Cache is fresh"
    #   fi

    local filepath="$1"
    local max_age="${2:-120}"

    if [[ ! -e "$filepath" ]]; then
        return 2
    fi

    local age
    age=$(nftban_file_age "$filepath")

    if [[ $age -lt $max_age ]]; then
        return 0  # Fresh
    else
        return 1  # Stale
    fi
}

nftban_file_is_stale() {
    # Check if file is older than the specified threshold (inverse of is_fresh)
    # Usage: nftban_file_is_stale "/path/to/file" [min_age_seconds]
    # Arguments:
    #   $1 - File path to check
    #   $2 - Minimum age to be considered stale in seconds (default: 120)
    # Returns:
    #   0 - File is stale (age >= min_age)
    #   1 - File is fresh (age < min_age)
    #   2 - File does not exist
    #
    # Examples:
    #   # Check if EVE log is stale (no updates in 10 minutes)
    #   if nftban_file_is_stale "/var/log/suricata/eve.json" 600; then
    #       echo "WARNING: Suricata EVE log appears stale"
    #   fi

    local filepath="$1"
    local min_age="${2:-120}"

    if [[ ! -e "$filepath" ]]; then
        return 2
    fi

    local age
    age=$(nftban_file_age "$filepath")

    if [[ $age -ge $min_age ]]; then
        return 0  # Stale
    else
        return 1  # Fresh
    fi
}

# =============================================================================
# EXTENDED FILE UTILITIES
# =============================================================================

nftban_file_age_human() {
    # Get file age in human-readable format
    # Usage: nftban_file_age_human "/path/to/file"
    # Returns: Human-readable age string (e.g., "5m 30s", "2h 15m", "3d 4h")
    # Exit code: 0=success, 1=file not found
    #
    # Examples:
    #   echo "Cache age: $(nftban_file_age_human /var/cache/nftban/stats.json)"

    local filepath="$1"

    if [[ ! -e "$filepath" ]]; then
        echo "N/A"
        return 1
    fi

    local age
    age=$(nftban_file_age "$filepath")

    local days hours minutes seconds
    days=$((age / 86400))
    hours=$(( (age % 86400) / 3600 ))
    minutes=$(( (age % 3600) / 60 ))
    seconds=$((age % 60))

    if [[ $days -gt 0 ]]; then
        echo "${days}d ${hours}h"
    elif [[ $hours -gt 0 ]]; then
        echo "${hours}h ${minutes}m"
    elif [[ $minutes -gt 0 ]]; then
        echo "${minutes}m ${seconds}s"
    else
        echo "${seconds}s"
    fi
    return 0
}

nftban_file_freshness_status() {
    # Get file freshness status with configurable thresholds
    # Usage: nftban_file_freshness_status "/path/to/file" [fresh_threshold] [warn_threshold]
    # Arguments:
    #   $1 - File path to check
    #   $2 - Fresh threshold in seconds (default: 120)
    #   $3 - Warning threshold in seconds (default: 300)
    # Returns: "fresh", "warning", "stale", or "missing"
    # Exit code: 0=fresh, 1=warning, 2=stale, 3=missing
    #
    # Examples:
    #   status=$(nftban_file_freshness_status "/var/cache/nftban/metrics.json" 120 300)
    #   case $status in
    #       fresh)   echo "OK" ;;
    #       warning) echo "Getting old" ;;
    #       stale)   echo "Needs refresh" ;;
    #       missing) echo "File not found" ;;
    #   esac

    local filepath="$1"
    local fresh_threshold="${2:-120}"
    local warn_threshold="${3:-300}"

    if [[ ! -e "$filepath" ]]; then
        echo "missing"
        return 3
    fi

    local age
    age=$(nftban_file_age "$filepath")

    if [[ $age -lt $fresh_threshold ]]; then
        echo "fresh"
        return 0
    elif [[ $age -lt $warn_threshold ]]; then
        echo "warning"
        return 1
    else
        echo "stale"
        return 2
    fi
}

# =============================================================================
# SURICATA EVE FILES
# =============================================================================

# EVE RULES_LOADED TAIL READ (v1.241, UX-STATUS-GREPS-WHOLE-SURICATA-EVE-FILE-26S)
# Suricata writes "rules_loaded" in every stats event (stats.interval, default 8 s), so the
# newest value is near the end of the EVE file. Reading the whole file took 26 s of a 29.7 s
# `nftban status` on a 5 GB eve-alerts.json (lab2, 2026-12-13); only the last 4 MiB is read.
# Args: EVE files in order. Prints the newest value from the first file whose window has one
# > 0; "0" when only zero values were seen; NOTHING when no readable file had the key in its
# window (unknown, never 0: the caller must not print BROKEN for it).
# Callers: cli/cmd_status.sh and core/nftban_health_checks_services.sh (moved here in v1.242).
_status_eve_rules_loaded() {
    local ef hits last saw_zero=false
    local win=4194304
    for ef in "$@"; do
        [[ -f "$ef" && -r "$ef" ]] || continue
        # Process substitution, not a pipe: grep consumes the whole bounded window.
        hits=$(grep -o '"rules_loaded":[0-9][0-9]*' < <(tail -c "$win" -- "$ef" 2>/dev/null) 2>/dev/null) || hits=""
        [[ -n "$hits" ]] || continue
        last="${hits##*$'\n'}"
        last="${last##*:}"
        [[ "$last" =~ ^[0-9]+$ ]] || continue
        if (( 10#$last > 0 )); then
            echo "$last"
            return 0
        fi
        saw_zero=true
    done
    if [[ "$saw_zero" == "true" ]]; then echo 0; fi
    return 0
}

# =============================================================================
# DAEMON STATE FILES (v1.242: a file that cannot be read gives UNKNOWN, never 0 or false)
# =============================================================================

# Readers of the two state files nftband keeps in state/: status and health use the same answer.
# Args: FILE. A missing file is a real 0 / false: the daemon creates it when there is something
# to record. It is UNKNOWN when this account may not enter the directory.
_nftban_state_file_absent() { [[ ! -e "$1" && -x "${1%/*}" ]]; }

# Prints "TOTAL PROTECTED" of permanent_bans.json: two numbers, or "UNKNOWN UNKNOWN".
nftban_permanent_ban_counts() {
    local n=""
    if _nftban_state_file_absent "$1"; then echo "0 0"; return 0; fi
    n=$(jq -r '(.bans // {}) | if type == "object" or type == "array" then "\(length) \([.[] | select(.protected == true)] | length)" else empty end' "$1" 2>/dev/null) || n=""
    [[ "$n" =~ ^[0-9]+\ [0-9]+$ ]] || n="UNKNOWN UNKNOWN"
    echo "$n"
}

# Prints "FEEDS_SKIPPED GEOBAN_SKIPPED" of protection.json: true/false, or "UNKNOWN UNKNOWN".
nftban_protection_skips() {
    local n=""
    if _nftban_state_file_absent "$1"; then echo "false false"; return 0; fi
    n=$(jq -r 'if type == "object" then "\(.feeds_skipped == true) \(.geoban_skipped == true)" else empty end' "$1" 2>/dev/null) || n=""
    [[ "$n" =~ ^(true|false)\ (true|false)$ ]] || n="UNKNOWN UNKNOWN"
    echo "$n"
}

# =============================================================================
# EXPORT FUNCTIONS
# =============================================================================

export -f nftban_file_mtime
export -f nftban_file_age
export -f nftban_file_is_fresh
export -f nftban_file_is_stale
export -f nftban_file_age_human
export -f nftban_file_freshness_status
export -f _status_eve_rules_loaded
export -f _nftban_state_file_absent nftban_permanent_ban_counts nftban_protection_skips
