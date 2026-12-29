#!/usr/bin/env bash
# =============================================================================
# NFTBan - Version Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Display version information
#
# meta:name="cmd_version"
# meta:type="cli"
# meta:header="Version Command"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Display NFTBan version information"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# meta:created_date="2025-11-24"
# =============================================================================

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
else
    echo "ERROR: version.sh library not found" >&2
    return 1
fi

# Prevent double-loading
[[ -n "${CMD_VERSION_LOADED:-}" ]] && return 0
readonly CMD_VERSION_LOADED=1

# =============================================================================
# UPDATE CHECK FUNCTION
# =============================================================================

nftban_check_for_updates() {
    # nftban version --update: ask GitHub for the latest published release and compare.
    # Read-only. rc 0 = checked, nothing newer; 2 = a newer release exists; 1 = the check failed.
    # The repository is fixed: a configurable name could point this answer at somebody else's releases.
    local repo="itcmsgr/nftban"
    local current_version="${NFTBAN_VERSION:-unknown}"
    current_version="${current_version#v}"

    # v1.141 PR-B (E-NO-BANNER): no decorative frame with NFTBAN_NO_BANNER=1 / --no-banner / --json.
    if [[ "${NFTBAN_NO_BANNER:-0}" != "1" ]]; then
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "NFTBan Update Check"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
    fi
    printf "  %-20s %s\n" "Installed version:" "v${current_version}"

    local api_response="" latest_version="" latest_date="" why="" rc=0 cmp=0
    if ! command -v curl &>/dev/null; then
        why="curl is not installed"
    else
        api_response=$(curl -sSf --max-time 10 "https://api.github.com/repos/${repo}/releases/latest" 2>&1) || rc=$?
        if (( rc != 0 )); then
            why="${api_response##*curl: }"; why="${why//$'\n'/ }"; why="${why:-curl exit $rc}"
        else
            [[ "$api_response" =~ \"tag_name\":[[:space:]]*\"v?([0-9]+\.[0-9]+\.[0-9]+)\" ]] && latest_version="${BASH_REMATCH[1]}"
            [[ "$api_response" =~ \"published_at\":[[:space:]]*\"([0-9-]+) ]] && latest_date="${BASH_REMATCH[1]}"
            [[ -n "$latest_version" ]] || why="the answer from GitHub has no release version"
        fi
    fi
    if [[ -z "$latest_version" ]]; then
        printf "  %-20s %s\n" "Latest release:" "UNKNOWN"
        echo ""
        echo "  The check failed: ${why}" >&2
        echo "  This does not tell you whether a newer release exists." >&2
        echo "  Releases: https://github.com/${repo}/releases" >&2
        return 1
    fi
    printf "  %-20s %s\n" "Latest release:" "v${latest_version}${latest_date:+ (${latest_date})}"
    echo ""

    if [[ ! "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        echo "  The installed version is not known, so the two cannot be compared." >&2
        return 1
    fi
    if [[ "$current_version" == "$latest_version" ]]; then cmp=0
    elif [[ "$(printf '%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" == "$latest_version" ]]; then cmp=1
    else cmp=2; fi
    case $cmp in
        0) echo "  The installed version is the latest release." ;;
        1)
            echo "  A newer release is available."
            echo "    See what would be done:  nftban update check"
            echo "    Update:                  nftban update   (from a root shell)"
            echo "    Release notes:           https://github.com/${repo}/releases/tag/v${latest_version}"
            return 2
            ;;
        2) echo "  The installed version is newer than the latest release." ;;
    esac
    return 0
}

# =============================================================================
# COMMAND HANDLER
# =============================================================================

nftban_cmd_version() {
    # Display version information
    # Usage: nftban version [--short|--numeric|--check|--json]

    local format="full"
    local json_output=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --short|-s|--brief|-b)
                format="short"
                shift
                ;;
            --numeric|-n)
                format="numeric"
                shift
                ;;
            --check|-c)
                format="check"
                shift
                ;;
            --update|-u)
                format="update"
                shift
                ;;
            --json|-j)
                json_output=true
                shift
                ;;
            --help|-h|help)
                nftban_cmd_version_usage
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                nftban_cmd_version_usage
                return 1
                ;;
        esac
    done

    # Show banner (skip for JSON, short, and numeric output)
    if [[ "$json_output" != "true" ]] && [[ "$format" != "short" ]] && [[ "$format" != "numeric" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
            if [[ $(type -t nftban_banner) == "function" ]]; then
                nftban_banner
            fi
        fi
        echo ""
    fi

    # Output based on format
    if [[ "$json_output" == "true" ]]; then
        # v1.240: the build date is resolved here, not when version.sh is sourced.
        local _build_date="${NFTBAN_BUILD_DATE:-}"
        if [[ -z "$_build_date" ]] && declare -F nftban_build_date >/dev/null 2>&1; then
            _build_date=$(nftban_build_date)
        fi
        # v1.241 row 1318: the same build commit, consistency and Latest verdict as the text view.
        nftban_version_provenance
        nftban_version_update_verdict
        _vj() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }
        cat <<EOF
{
  "version": "${NFTBAN_VERSION}",
  "version_name": "${NFTBAN_VERSION_NAME}",
  "version_date": "${NFTBAN_VERSION_DATE}",
  "build_date": "${_build_date}",
  "build": {
    "commit": "$(_vj "$NFTBAN_PROV_COMMIT")",
    "commit_display": "$(_vj "$NFTBAN_PROV_COMMIT_SHOWN")",
    "source": "$(_vj "$NFTBAN_PROV_SOURCE")"
  },
  "components": {
    "cli": "${NFTBAN_CLI_VERSION}",
    "core": "$(_vj "$NFTBAN_PROV_CORE_VER")",
    "daemon": "$(_vj "$NFTBAN_PROV_DAEMON_VER")",
    "consistency": "${NFTBAN_PROV_CONSISTENCY}",
    "consistency_detail": "$(_vj "$NFTBAN_PROV_CONSISTENCY_DETAIL")"
  },
  "update": {
    "installed": "${NFTBAN_VERSION}",
    "latest": "$(_vj "$NFTBAN_UPD_LATEST")",
    "verdict": "$(_vj "$NFTBAN_UPD_VERDICT")",
    "checked": "$(_vj "$NFTBAN_UPD_CHECKED")",
    "age": "$(_vj "${NFTBAN_UPD_AGE:-}")",
    "source": "cache of nftban update check",
    "failed_attempt": "$(_vj "${NFTBAN_UPD_FAILED_ATTEMPT:-}")"
  },
  "requirements": {
    "bash_min": "${NFTBAN_MIN_BASH_VERSION}",
    "nftables_min": "${NFTBAN_MIN_NFT_VERSION}"
  }
}
EOF
    elif [[ "$format" == "short" ]]; then
        nftban_version_short
    elif [[ "$format" == "numeric" ]]; then
        nftban_version_numeric
    elif [[ "$format" == "check" ]]; then
        # Use proper conditional to avoid set -e triggering on non-zero return
        if nftban_version_check_requirements; then
            echo "✅ All requirements met"
            return 0
        else
            echo "❌ Requirements not met"
            return 1
        fi
    elif [[ "$format" == "update" ]]; then
        nftban_check_for_updates
        return $?
    else
        nftban_version_info
    fi

    # Completion marker (debug-gated canonical helper — silent unless NFTBAN_DEBUG=true;
    # the raw echo here previously corrupted `version --json` output. PR-C C1.)
    command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "version"
    return 0
}

nftban_cmd_version_usage() {
    cat <<EOF
Usage: nftban version [OPTIONS]

Display NFTBan version information.

OPTIONS:
  --short, -s       Show version number only (e.g., "1.0.0")
  --brief, -b       Alias for --short
  --numeric, -n     Show numeric version for comparison (e.g., "100")
  --check, -c       Check system requirements
  --update, -u      Check GitHub for a newer release
                    (exit 0: none, 2: newer release exists, 1: check failed)
  --json, -j        Output in JSON format
  --help, -h        Show this help message

EXAMPLES:
  nftban version                 # Show full version information
  nftban version --short         # Show version number only
  nftban version --brief         # Same as --short
  nftban version --json          # Get version in JSON format
  nftban version --check         # Check system requirements
  nftban version --update        # Check for updates from GitHub

SEE ALSO:
  nftban update                  # Update NFTBan (auto-detects install type)
  nftban update check            # Check if an update is available (no changes)
  nftban update status           # Show install method + update channel

EOF
}

# Export functions
export -f nftban_cmd_version
export -f nftban_cmd_version_usage
export -f nftban_check_for_updates

# =============================================================================
# EXECUTE IF RUN DIRECTLY
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_version "$@"
fi
