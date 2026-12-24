#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_alert_throttle" meta:type="lib" meta:version="1.39.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Unified alert throttling to prevent alert storms"
# meta:inventory.files="/var/lib/nftban/state"
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_ALERT_THROTTLE_LOADED:-}" ]] && return 0
declare -g _NFTBAN_ALERT_THROTTLE_LOADED=1

# =============================================================================
# CONFIGURATION DEFAULTS
# =============================================================================

# Default throttle period in seconds (1 hour)
: "${NFTBAN_ALERT_THROTTLE_SECONDS:=3600}"

# Default state directory
: "${NFTBAN_DATA_DIR:=/var/lib/nftban}"
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_put_line >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/nft_writers.sh" || true

# nftban_alert_state_dir: where this caller keeps its throttle files. v1.242: state/ is writable by root only
# (since v1.237), so an alert sent by a User=nftban unit was never throttled on a new host. The service account
# uses alerts/ (nftban-owned, build/fhs-spec.yaml), where nftban-service-alert already keeps its own.
nftban_alert_state_dir() {
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        printf '%s/state' "${NFTBAN_DATA_DIR:-/var/lib/nftban}"
    else
        printf '%s/alerts' "${NFTBAN_DATA_DIR:-/var/lib/nftban}"
    fi
}

# nftban_alert_stamp_read <file>: the time in a throttle file, or 0. A file of another account, a value that
# is not a number and a time in the future count as "no alert yet": the alert is sent and the file is replaced.
nftban_alert_stamp_read() {
    local ts=""
    [[ -f "$1" && -O "$1" ]] && ts="$(cat "$1" 2>/dev/null || true)"
    if [[ "$ts" =~ ^[0-9]{1,12}$ ]] && (( 10#$ts <= $(date +%s) )); then echo "$((10#$ts))"; else echo 0; fi
}

# =============================================================================
# CORE FUNCTION
# =============================================================================

# nftban_should_alert - Check if an alert should be sent (throttle check)
#
# Arguments:
#   $1 - alert_key: Unique identifier for the alert type (e.g., "health_nft_stale", "watchdog_load")
#   $2 - throttle_seconds: Optional. Seconds to throttle between alerts (default: 3600)
#   $3 - state_dir: Optional. Directory for state files (default: nftban_alert_state_dir)
#
# Returns:
#   0 - Should send alert (not throttled or first occurrence)
#   1 - Alert is throttled (sent recently within throttle window)
#
# State File:
#   ${state_dir}/alert_throttle_${alert_key}.state
#   Contains single line with Unix timestamp of last alert
#
# Example:
#   if nftban_should_alert "health_nft_binary" 3600; then
#       send_alert "NFT binary missing"
#   fi
#
nftban_should_alert() {
    local alert_key="${1:?alert_key required}"
    local throttle_seconds="${2:-${NFTBAN_ALERT_THROTTLE_SECONDS:-3600}}"
    local state_dir="${3:-$(nftban_alert_state_dir)}"

    # Sanitize alert_key for filesystem safety (replace non-alphanumeric with _)
    local safe_key
    safe_key="${alert_key//[^a-zA-Z0-9_-]/_}"

    local state_file="${state_dir}/alert_throttle_${safe_key}.state"

    # Ensure state directory exists
    if [[ ! -d "$state_dir" ]]; then
        mkdir -p "$state_dir" 2>/dev/null || return 0  # Allow alert on mkdir failure
    fi

    local current_time
    current_time=$(date +%s)

    if (( current_time - $(nftban_alert_stamp_read "$state_file") < throttle_seconds )); then
        return 1  # Throttled
    fi

    # Update throttle timestamp
    nftban_put_line "$state_file" "$current_time" 027 || true

    return 0  # Should alert
}

# nftban_clear_alert_throttle - Clear throttle state for an alert
#
# Arguments:
#   $1 - alert_key: Unique identifier for the alert type
#   $2 - state_dir: Optional. Directory for state files (default: nftban_alert_state_dir)
#
# Returns:
#   0 - Always succeeds
#
nftban_clear_alert_throttle() {
    local alert_key="${1:?alert_key required}"
    local state_dir="${2:-$(nftban_alert_state_dir)}"

    local safe_key
    safe_key="${alert_key//[^a-zA-Z0-9_-]/_}"

    local state_file="${state_dir}/alert_throttle_${safe_key}.state"

    rm -f "$state_file" 2>/dev/null || true
    return 0
}

# nftban_get_alert_last_time - Get the last alert timestamp
#
# Arguments:
#   $1 - alert_key: Unique identifier for the alert type
#   $2 - state_dir: Optional. Directory for state files (default: nftban_alert_state_dir)
#
# Outputs:
#   Unix timestamp of last alert, or 0 if never alerted
#
nftban_get_alert_last_time() {
    local alert_key="${1:?alert_key required}"
    local state_dir="${2:-$(nftban_alert_state_dir)}"

    local safe_key
    safe_key="${alert_key//[^a-zA-Z0-9_-]/_}"

    local state_file="${state_dir}/alert_throttle_${safe_key}.state"

    nftban_alert_stamp_read "$state_file"
    return 0
}
