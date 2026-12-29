#!/usr/bin/env bash
# =============================================================================
# NFTBan - Export Output Name Rules
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_path_security"
# meta:type="core"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Output names of user-named exports: one approved directory per command, one name rule, a bad or existing name is rejected (v1.241 D18)"
# meta:inventory.files=""
# meta:inventory.binaries="date,dd"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# =============================================================================

set -Eeuo pipefail

# Module guard
[[ -n "${NFTBAN_PATH_SECURITY_LOADED:-}" ]] && return 0
declare -g NFTBAN_PATH_SECURITY_LOADED=1

# =============================================================================
# EXPORT OUTPUT RULES (v1.241, owner decision D18)
# =============================================================================
# A user-named export (nftban stats export, nftban report generate) goes to the one approved
# directory of its command. A name that breaks a rule is REJECTED with the reason: it is never
# changed, and an existing file is never overwritten. There is no flag that relaxes this.

# -----------------------------------------------------------------------------
# Reject an export with a reason
# Arguments: $1 - rejected value, $2 - approved directory, $3 - required extension, $4 - reason
# Returns: 1 always
# -----------------------------------------------------------------------------
_nftban_path_reject() {
    {
        printf 'ERROR: output rejected: %q\n' "$1"
        echo "  Reason:  $4"
        echo "  Use:     a file name ending in $3, for example --output myexport$3 (written to $2)"
        echo "  Nothing was written."
    } >&2
    nftban_path_audit_log "DENIED" "output_rejected dir=$2 input=$(printf '%q' "$1")"
    return 1
}

# -----------------------------------------------------------------------------
# Get the output path of an export
# Arguments:
#   $1 - user input: empty (a name with the time and the process number is used), a file name, or the approved
#        directory followed by a file name
#   $2 - approved directory
#   $3 - required extension (.json, .csv or .html)
# Output:  the path to write, on stdout
# Returns: 0, or 1 with the reason on stderr
# Usage:   safe=$(nftban_path_get_safe_output "$output" "$exports_dir" ".json") || return 1
# -----------------------------------------------------------------------------
nftban_path_get_safe_output() {
    local input="$1" dir="${2%/}" ext="$3"
    local name="$input"
    local LC_ALL=C

    if [[ -z "$name" ]]; then
        # v1.242: the process number keeps two runs in one second apart
        name="report-$(date +%Y%m%d-%H%M%S)-${BASHPID}${ext}"
    elif [[ "$name" == */* ]]; then
        if [[ "${name%/*}" != "$dir" ]]; then
            _nftban_path_reject "$input" "$dir" "$ext" "exports are written only directly in $dir"
            return 1
        fi
        name="${name##*/}"
    fi

    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || (( ${#name} > 128 )); then
        _nftban_path_reject "$input" "$dir" "$ext" "a file name has 1 to 128 letters, digits, dots, hyphens or underscores and starts with a letter or digit"
        return 1
    fi
    if [[ "$name" != *"$ext" ]]; then
        _nftban_path_reject "$input" "$dir" "$ext" "the file name must end in $ext for this format"
        return 1
    fi
    if [[ -e "$dir/$name" || -L "$dir/$name" ]]; then
        _nftban_path_reject "$input" "$dir" "$ext" "$dir/$name already exists; it is not overwritten"
        return 1
    fi

    nftban_path_audit_log "ALLOWED" "output path=$dir/$name"
    printf '%s\n' "$dir/$name"
}

# =============================================================================
# AUDIT LOGGING
# =============================================================================

# -----------------------------------------------------------------------------
# Log path security event to audit log
# Arguments:
#   $1 - Event type (ALLOWED, DENIED, WARNING)
#   $2 - Message
# Output:
#   Appends to ${NFTBAN_LOG_DIR}/security-audit.log
# Security:
#   - Logs all path validation decisions
#   - /var/log/nftban belongs to the service account: dd opens the file with O_NOFOLLOW and
#     O_NONBLOCK, so a link or a FIFO planted at the name is not written through
#   - Includes timestamp, user, PID, action
# -----------------------------------------------------------------------------
nftban_path_audit_log() {
    local event_type="$1"
    local message="$2"
    local audit_log="${NFTBAN_LOG_DIR}/security-audit.log"

    # Only log if parent directory exists
    if [[ -d "$(dirname "$audit_log")" ]]; then
        local timestamp
        timestamp=$(date '+%Y-%m-%d %H:%M:%S')
        local user="${SUDO_USER:-${USER:-unknown}}"
        local pid="$$"
        local ppid="${PPID:-0}"

        # Format: timestamp [TYPE] pid=PID ppid=PPID user=USER action message
        echo "${timestamp} [${event_type}] pid=${pid} ppid=${ppid} user=${user} ${message}" \
            | dd of="$audit_log" oflag=append,nofollow,nonblock conv=notrunc status=none 2>/dev/null || true
    fi
}

# =============================================================================
# MODULE INITIALIZATION
# =============================================================================

# Export functions for use by other modules
declare -fx _nftban_path_reject
declare -fx nftban_path_get_safe_output
declare -fx nftban_path_audit_log

return 0
