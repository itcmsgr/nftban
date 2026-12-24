#!/usr/bin/env bash
# =============================================================================
# NFTBan - Pro Subscription CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Manage NFTBan Pro subscription, enrollment, and inventory
#
# meta:name="cmd_pro"
# meta:type="cli"
# meta:header="Pro Subscription CLI Handler"
# meta:version="1.41.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for NFTBan Pro subscription management"
# meta:inventory.files=""
# meta:inventory.binaries="curl"
# meta:inventory.env_vars="NFTBAN_PRO_TOKEN"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network="https://api.nftban.com"
# meta:inventory.privileges="nftban"
#
# meta:created_date="2026-01-08"
# meta:updated_date="2026-01-08"
# =============================================================================

set -Eeuo pipefail

# Bootstrap paths (nftban.conf will make them readonly)
: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"

# Load main config (sets readonly paths)
if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_CONFIG_DIR}/nftban.conf" || true
fi

# Load Pro library
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_pro.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/lib/nftban_pro.sh" || return 1
fi

# Load pipeline validation
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_pipeline_validation.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/lib/nftban_pipeline_validation.sh" || return 1
fi

# =============================================================================
# CONSTANTS (configurable via nftban.conf)
# =============================================================================

: "${NFTBAN_PRO_TOKEN_FILE:=/etc/nftban/pro.token}"
: "${NFTBAN_PRO_SERVER_ID_FILE:=/etc/nftban/server_id}"
: "${NFTBAN_PRO_DATA_DIR:=/var/lib/nftban/pro}"
: "${NFTBAN_PRO_REMOTE_WRITE_URL:=https://pro.nftban.com/api/v1/write}"
: "${NFTBAN_PRO_INVENTORY_URL:=https://pro.nftban.com/api/v1/inventory}"
: "${NFTBAN_PRO_STATUS_URL:=https://pro.nftban.com/api/v1/enroll/status}"
: "${NFTBAN_PRO_TIMEOUT:=30}"

# =============================================================================
# TOKEN SECURITY FUNCTIONS
# =============================================================================

_pro_check_token_permissions() {
    # Check token file has secure permissions
    # Returns: 0 if secure, 1 if insecure

    local token_file="${1:-$NFTBAN_PRO_TOKEN_FILE}"

    if [[ ! -f "$token_file" ]]; then
        return 1
    fi

    # Check owner is root
    local owner
    owner=$(stat -c '%U' "$token_file" 2>/dev/null || echo "unknown")
    if [[ "$owner" != "root" ]]; then
        echo "ERROR: Token file must be owned by root (current: $owner)" >&2
        return 1
    fi

    # Check permissions are 0600 or 0640
    local perms
    perms=$(stat -c '%a' "$token_file" 2>/dev/null || echo "777")
    if [[ "$perms" != "600" ]] && [[ "$perms" != "640" ]]; then
        echo "ERROR: Token file must have mode 0600 or 0640 (current: $perms)" >&2
        echo "       World-readable tokens are a security risk." >&2
        echo "       Fix: chmod 600 $token_file" >&2
        return 1
    fi

    return 0
}

_pro_write_token_secure() {
    # Write token to file with secure permissions
    # Args: $1 = token value, $2 = optional file path

    local token="$1"
    local token_file="${2:-$NFTBAN_PRO_TOKEN_FILE}"

    # Validate token is not empty
    if [[ -z "$token" ]]; then
        echo "ERROR: Token cannot be empty" >&2
        return 1
    fi

    # Create directory if missing (atomic, avoids TOCTOU race)
    local token_dir
    token_dir=$(dirname "$token_file")
    # v1.241 D23: never widen it (the package owns /etc/nftban root:nftban 0750; this chmod 755
    # opened it to every local account on each enroll).
    mkdir -p "$token_dir" 2>/dev/null || true

    # Write token atomically with secure permissions
    local tmp_file="${token_file}.tmp.$$"

    # Set umask to ensure secure permissions
    (
        umask 077
        echo -n "$token" > "$tmp_file"
    )

    # Set ownership and permissions
    chown root:nftban "$tmp_file" 2>/dev/null || chown root:root "$tmp_file"
    chmod 640 "$tmp_file"

    # Atomic move
    mv "$tmp_file" "$token_file"

    return 0
}

# =============================================================================
# ENROLL COMMAND
# =============================================================================

nftban_pro_cmd_enroll() {
    # Enroll server with NFTBan Pro
    #
    # Usage:
    #   nftban pro enroll                    # Interactive prompt
    #   nftban pro enroll --token-file PATH  # Copy from file
    #   NFTBAN_PRO_TOKEN=… nftban pro enroll # From the environment
    #   (--token VALUE is refused since v1.239: a token on the command line is visible to every
    #    local user in the process list and is kept in shell history.)

    local token=""
    local token_file=""
    # shellcheck disable=SC2034  # Reserved for future env token support
    local _from_env=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --token|--token=*)
                # v1.239 BUG-PRO-ENROLL-TOKEN-ON-ARGV-ACCEPTED: refused, not warned about.
                echo "  ERROR: --token is not accepted: a token on the command line is visible to every" >&2
                echo "         local user (process list) and is kept in shell history." >&2
                echo "         Use one of: nftban pro enroll            (hidden prompt)" >&2
                echo "                     nftban pro enroll --token-file <root-only file>" >&2
                echo "                     NFTBAN_PRO_TOKEN=<token> nftban pro enroll" >&2
                return 2
                ;;
            --token-file)
                token_file="${2:-}"
                [[ -n "$token_file" ]] || { echo "  ERROR: --token-file needs a path" >&2; return 2; }
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan Pro Enrollment"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # Check for existing token
    if [[ -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        echo "  Note: Existing token found at $NFTBAN_PRO_TOKEN_FILE"
        echo "        It is replaced only if pro.nftban.com accepts the new token."
        echo ""
    fi

    # Get token from various sources
    if [[ -n "$token_file" ]]; then
        # Read from file
        if [[ ! -f "$token_file" ]]; then
            echo "  ERROR: Token file not found: $token_file"
            return 1
        fi
        token=$(cat "$token_file" | tr -d '\n\r')
        echo "  Reading token from: $token_file"
    elif [[ -n "${NFTBAN_PRO_TOKEN:-}" ]]; then
        # From environment variable
        token="$NFTBAN_PRO_TOKEN"
        echo "  Using token from NFTBAN_PRO_TOKEN environment variable"
    elif [[ -f "$NFTBAN_PRO_TOKEN_FILE" && ! -L "$NFTBAN_PRO_TOKEN_FILE" ]] \
         && _pro_check_token_permissions "$NFTBAN_PRO_TOKEN_FILE" >/dev/null 2>&1; then
        # v1.241 D23: re-enrolling an enrolled host (e.g. to record consent after the upgrade)
        # reuses the stored token and server_id: no prompt, no new identity, the token file is
        # not rewritten. A different token is given with --token-file or NFTBAN_PRO_TOKEN.
        token=$(tr -d '\n\r' < "$NFTBAN_PRO_TOKEN_FILE")
        echo "  Using the stored token at $NFTBAN_PRO_TOKEN_FILE (re-enrolment)"
    else
        # Interactive prompt (hidden input)
        echo "  Enter your Pro token (hidden input):"
        echo "  Pro tokens are issued by NFTBan on request (there is no self-service page)."
        echo ""
        read -rsp "  Token: " token
        echo ""

        if [[ -z "$token" ]]; then
            echo ""
            echo "  ERROR: No token provided"
            return 1
        fi
    fi

    # Validate token format (basic sanity check)
    if [[ ${#token} -lt 20 ]]; then
        echo ""
        echo "  ERROR: Token appears too short. Please check your token."
        return 1
    fi

    # Ensure server_id exists
    echo ""
    echo "  Ensuring server identity..."
    local server_id
    server_id=$(nftban_pro_ensure_server_id) || { echo "  ERROR: The server ID could not be created. Nothing was changed." >&2; return 1; }
    echo "    Server ID: $server_id"

    # v1.239 BUG-PRO-ENROLL-WRITES-TOKEN-BEFORE-VALIDATION: the token is validated FIRST and written
    # only when pro.nftban.com accepts it (200) or knows it (402/403: valid, subscription inactive).
    # A rejected token (401) or an unexpected answer never replaces the stored token; a network
    # error keeps an existing token and saves a new one only when none is stored (retry later).
    local had_token=false
    [[ -f "$NFTBAN_PRO_TOKEN_FILE" ]] && had_token=true
    _pro_enroll_save_token() {
        # v1.241 D23: the same token is not rewritten (re-enrolment is idempotent).
        if [[ "$had_token" == true ]] && [[ "$(tr -d '\n\r' < "$NFTBAN_PRO_TOKEN_FILE" 2>/dev/null)" == "$token" ]]; then
            echo "  Token unchanged: $NFTBAN_PRO_TOKEN_FILE"
            return 0
        fi
        echo "  Writing token..."
        if ! _pro_write_token_secure "$token"; then
            echo "  ERROR: Failed to write token"
            return 1
        fi
        echo "    Saved to: $NFTBAN_PRO_TOKEN_FILE (mode 0640)"
    }

    # Validate token against Pro endpoint
    echo ""
    echo "  Validating token with pro.nftban.com..."

    # v1.19.0: Use mktemp instead of predictable PID-based temp files (R17)
    local http_code
    local response_file
    # v1.238 BUG/OBS-PORTAL-API-KEY-IN-ARGV (owner GO 2026-11-23): the bearer token is passed in a
    # 0600 header file (curl -H @file), never on the command line (/proc/<pid>/cmdline is readable
    # by every local user). Same rule as the GeoIP licence key (curl -K, nftban_geoip_download.sh).
    local auth_hdr
    response_file=$(nftban_mktemp nftban_pro)
    auth_hdr=$(nftban_mktemp nftban_pro_hdr) || { rm -f "$response_file"; return 1; }
    trap 'rm -f "${response_file:-}" "${auth_hdr:-}"' RETURN
    printf 'Authorization: Bearer %s\n' "$token" > "$auth_hdr"

    # v1.239 BUG-PRO-ENROLL-HTTP-CODE-CAPTURE-CURL-F-APPENDS-000: no -f. With -f curl exits non-zero
    # on 4xx AFTER printing the code, so '|| echo 000' produced "401000" and the 401 branch never ran.
    # Without -f, -w prints the real status (000 when no HTTP answer was received).
    http_code=$(curl -s --connect-timeout "$NFTBAN_PRO_TIMEOUT" \
        -H @"$auth_hdr" \
        -w "%{http_code}" \
        -o "$response_file" \
        "${NFTBAN_PRO_STATUS_URL}?server_id=${server_id}" 2>/dev/null) || true
    [[ "$http_code" =~ ^[0-9]{3}$ ]] || http_code="000"

    local response=""
    [[ -f "$response_file" ]] && response=$(cat "$response_file")
    rm -f "$response_file" "$auth_hdr"

    echo ""
    case "$http_code" in
        200)
            _pro_enroll_save_token || return 1
            # Parse response
            local plan status expires_at
            plan=$(echo "$response" | jq -r '.plan // "unknown"' 2>/dev/null || echo "unknown")
            status=$(echo "$response" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")
            expires_at=$(echo "$response" | jq -r '.expires_at // "unknown"' 2>/dev/null || echo "unknown")

            # v1.241 D23: root does not write the licence cache (the nftban licence unit's
            # directory). The unit refreshes it now; the answer above is shown as-is.
            # v1.241 D23: enrolment is the operator's explicit consent; record it (root-owned
            # /etc/nftban/pro.consent). This also clears a legacy `pro disable` mark.
            nftban_pro_record_consent on "pro enroll" || return 1
            systemctl start --no-block nftban-pro-license.service 2>/dev/null || true
            # v1.242: the health report timer is off until this explicit consent; `pro disable` stops it.
            local health_line="off (start it: nftban timers enable nftban-pro-health.timer)"
            systemctl enable --now nftban-pro-health.timer >/dev/null 2>&1 || true
            systemctl is-active nftban-pro-health.timer &>/dev/null && health_line="every 5 minutes (see the content: nftban pro health show)"

            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Enrollment Successful"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "    Status:     $status"
            echo "    Plan:       $plan"
            echo "    Expires:    $expires_at"
            echo "    Server ID:  $server_id"
            echo "    Health reports: $health_line"
            echo ""
            echo "  Next steps:"
            echo "    nftban metrics enable --pro    # Enable metrics streaming"
            echo "    nftban pro status              # Check subscription status"
            echo ""
            ;;
        401)
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Enrollment Failed: Invalid Token (401)"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "    The token was rejected. Please check:"
            echo "    - Token was copied correctly (no extra spaces)"
            echo "    - Token has not been revoked"
            echo "    - Token is for the correct account"
            echo ""
            echo "    Ask NFTBan for a new Pro token (tokens are issued on request)."
            echo ""
            if [[ "$had_token" == true ]]; then
                echo "    The token already stored on this server was not changed."
            else
                echo "    Nothing was saved."
            fi
            echo ""
            return 1
            ;;
        402|403)
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Enrollment: Subscription Inactive ($http_code)"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "    Token is valid but subscription is inactive."
            echo "    Reason: $(echo "$response" | jq -r '.reason // "payment required"' 2>/dev/null)"
            echo ""
            echo "    Ask NFTBan to renew the subscription (there is no online billing page)."
            echo ""
            _pro_enroll_save_token || return 1
            echo "    Token saved for when subscription is renewed."
            echo ""
            return 1
            ;;
        000)
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Enrollment: Network Error"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "    Could not reach pro.nftban.com"
            echo ""
            if [[ "$had_token" == true ]]; then
                echo "    The token already stored on this server was NOT replaced (the new one is unverified)."
                echo "    Retry when pro.nftban.com is reachable: nftban pro enroll"
                echo ""
                return 1
            fi
            _pro_enroll_save_token || return 1
            echo "    Token saved locally (unverified). Validation will retry when Pro is enabled."
            echo "    You can proceed with: nftban metrics enable --pro"
            echo ""
            ;;
        *)
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Enrollment: Unexpected Error (HTTP $http_code)"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "    Please try again later or contact support."
            echo "    Nothing was saved."
            echo ""
            return 1
            ;;
    esac

    return 0
}

# =============================================================================
# STATUS COMMAND
# =============================================================================

nftban_pro_cmd_status() {
    # Show Pro subscription status

    local json_mode=false
    local refresh=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) json_mode=true; shift ;;
            --refresh) refresh=true; shift ;;
            *) shift ;;
        esac
    done

    # Check if Pro is configured
    local pro_enabled=false
    local token_exists=false
    local token_valid=false
    local license_status="unknown"
    local license_plan="unknown"
    local license_expires="unknown"
    local server_id=""
    local vmagent_running=false
    local inventory_last=""

    # Check token
    if [[ -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        token_exists=true
        if _pro_check_token_permissions "$NFTBAN_PRO_TOKEN_FILE" 2>/dev/null; then
            token_valid=true
        fi
    fi

    # Check server ID
    if [[ -f "$NFTBAN_PRO_SERVER_ID_FILE" ]]; then
        server_id=$(cat "$NFTBAN_PRO_SERVER_ID_FILE" 2>/dev/null | tr -d '\n')
    fi

    # Check cached license
    if [[ -f "$NFTBAN_PRO_LICENSE_FILE" ]]; then
        license_status=$(nftban_pro_license_field status unknown)
        license_plan=$(nftban_pro_license_field plan unknown)
        license_expires=$(nftban_pro_license_field expires_at unknown)
    fi

    # Refresh from API if requested
    if [[ "$refresh" == "true" ]] && [[ "$token_exists" == "true" ]]; then
        nftban_pro_check_license >/dev/null 2>&1
        if [[ -f "$NFTBAN_PRO_LICENSE_FILE" ]]; then
            license_status=$(nftban_pro_license_field status unknown)
            license_plan=$(nftban_pro_license_field plan unknown)
            license_expires=$(nftban_pro_license_field expires_at unknown)
        fi
    fi

    # Check vmagent
    if systemctl is-active vmagent &>/dev/null; then
        vmagent_running=true
    fi

    # Check last inventory
    if [[ -f "$NFTBAN_PRO_DATA_DIR/last_submit.json" ]]; then
        inventory_last=$(jq -r '.submitted_at // "never"' "$NFTBAN_PRO_DATA_DIR/last_submit.json" 2>/dev/null || echo "never")
    fi

    # v1.241 D23: consent decides whether anything is sent; a licence never does.
    local consent vm_paused
    consent=$(nftban_pro_consent_effective)
    vm_paused=$(nftban_pro_vmagent_paused_notice)

    # v1.242: last health report (untrusted display state, checked field by field)
    local h_timer=false h_at h_result h_code h_error h_ok
    systemctl is-active nftban-pro-health.timer &>/dev/null && h_timer=true
    h_at=$(nftban_pro_health_field attempted_at)
    h_result=$(nftban_pro_health_field result)
    h_code=$(nftban_pro_health_field http_code)
    h_error=$(nftban_pro_health_field error)
    h_ok=$(nftban_pro_health_field last_accepted_at)

    # Determine overall Pro status
    if [[ "$token_exists" == "true" ]] && [[ "$license_status" == "active" ]] && [[ "$consent" == on ]]; then
        pro_enabled=true
    fi

    if [[ "$json_mode" == "true" ]]; then
        cat << EOF
{
  "pro_enabled": $pro_enabled,
  "consent": "${consent%%:*}",
  "vmagent_pro_paused": $([[ -n "$vm_paused" ]] && echo true || echo false),
  "token": {
    "exists": $token_exists,
    "valid_permissions": $token_valid,
    "path": "$NFTBAN_PRO_TOKEN_FILE"
  },
  "license": {
    "status": "$license_status",
    "plan": "$license_plan",
    "expires_at": "$license_expires"
  },
  "server_id": "$server_id",
  "vmagent_running": $vmagent_running,
  "inventory_last_submit": "$inventory_last",
  "health_report": {
    "timer_active": $h_timer,
    "last_attempt": "$h_at",
    "result": "$h_result",
    "http_code": "$h_code",
    "error": "$h_error",
    "last_accepted": "$h_ok"
  }
}
EOF
        return 0
    fi

    # Text output
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan Pro Status"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # Overall status
    if [[ "$pro_enabled" == "true" ]]; then
        echo "  Status: ACTIVE"
    elif [[ "$token_exists" == "true" && "$consent" != on ]]; then
        echo "  Status: $(nftban_pro_consent_message "$consent")"
        [[ -n "$vm_paused" ]] && echo "          $vm_paused"
    elif [[ "$token_exists" == "true" ]]; then
        echo "  Status: CONFIGURED (subscription ${license_status})"
    else
        echo "  Status: NOT ENROLLED"
    fi
    echo ""

    # Token
    echo "  Token:"
    if [[ "$token_exists" == "true" ]]; then
        echo "    File:        $NFTBAN_PRO_TOKEN_FILE"
        if [[ "$token_valid" == "true" ]]; then
            echo "    Permissions: OK (secure)"
        else
            echo "    Permissions: INSECURE (fix with: chmod 640 $NFTBAN_PRO_TOKEN_FILE)"
        fi
    else
        echo "    Not installed"
        echo "    Enroll with: nftban pro enroll"
    fi
    echo ""

    # License
    echo "  Subscription:"
    echo "    Status:  $license_status"
    echo "    Plan:    $license_plan"
    echo "    Expires: $license_expires"
    echo ""

    # Server
    echo "  Server:"
    echo "    ID:      ${server_id:-not generated}"
    echo ""

    # Services
    echo "  Services:"
    if [[ "$vmagent_running" == "true" ]]; then
        echo "    vmagent: Running"
    else
        echo "    vmagent: Stopped"
    fi

    if systemctl is-active nftban-pro-license.timer &>/dev/null; then
        echo "    License Timer: Running"
    else
        echo "    License Timer: Stopped"
    fi

    if systemctl is-active nftban-pro-inventory.timer &>/dev/null; then
        echo "    Inventory Timer: Running"
    else
        echo "    Inventory Timer: Stopped"
    fi

    if [[ "$h_timer" == true ]]; then
        echo "    Health Report Timer: Running"
    else
        echo "    Health Report Timer: Stopped"
    fi
    echo ""

    # Health report: time, answer, next step
    echo "  Health Report:"
    if [[ -n "$h_at" && -n "$h_result" ]]; then
        echo "    Last Report:   $h_at"
        echo "    Answer:        $(nftban_pro_health_text "$h_result" "$h_code" "$h_error")"
        echo "    Last Accepted: ${h_ok:-never}"
    else
        echo "    Last Report:   never"
    fi
    if [[ "$token_exists" != true || "$consent" != on ]]; then
        echo "    Next Step:     nothing is sent without token and consent: nftban pro enroll"
    elif [[ "$h_timer" != true ]]; then
        echo "    Next Step:     reports are off; start them: nftban timers enable nftban-pro-health.timer"
    elif [[ -z "$h_result" ]]; then
        echo "    Next Step:     none; the first report is sent within 10 minutes"
    else
        echo "    Next Step:     $(nftban_pro_health_next "$h_result" "$h_code" "$h_error")"
    fi
    echo ""

    # Inventory
    echo "  Inventory:"
    echo "    Last Submit: ${inventory_last:-never}"
    if [[ -f "$NFTBAN_PRO_DATA_DIR/inventory.sha256" ]]; then
        local hash
        hash=$(cat "$NFTBAN_PRO_DATA_DIR/inventory.sha256" 2>/dev/null | head -c 16)
        echo "    Checksum:    ${hash}..."
    fi
    echo ""

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

# =============================================================================
# DISABLE COMMAND
# =============================================================================

nftban_pro_cmd_disable() {
    # Disable Pro features (keeps token, stops remote submission)

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Disabling NFTBan Pro"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # Stop vmagent if configured for Pro. v1.241 D23: and move its PRO config aside, so no
    # restart (Restart=always, boot, a manual start) resumes sending to the portal.
    local vm_cfg="$NFTBAN_PRO_VMAGENT_CONFIG"
    if nftban_pro_vmagent_config_is_pro "$vm_cfg"; then
        echo "  Stopping vmagent (Pro remote_write)..."
        systemctl stop vmagent 2>/dev/null || true
        systemctl disable vmagent 2>/dev/null || true
        local vm_aside
        vm_aside="${vm_cfg}.pro-disabled.$(date +%Y%m%d_%H%M%S)"
        if mv -f -- "$vm_cfg" "$vm_aside"; then
            echo "    Done; the PRO vmagent config was moved aside: $vm_aside"
        else
            echo "  ERROR: could not move $vm_cfg aside; vmagent is stopped and disabled" >&2
        fi
    fi

    # Stop timers
    echo "  Stopping Pro timers..."
    systemctl stop nftban-pro-license.timer 2>/dev/null || true
    systemctl disable nftban-pro-license.timer 2>/dev/null || true
    systemctl stop nftban-pro-inventory.timer 2>/dev/null || true
    systemctl disable nftban-pro-inventory.timer 2>/dev/null || true
    systemctl stop nftban-pro-health.timer nftban-pro-health.service 2>/dev/null || true
    systemctl disable nftban-pro-health.timer 2>/dev/null || true
    echo "    Done"

    # v1.241 D23: record the opt-out in the root-owned consent record. Every PRO sender
    # checks it first; no licence refresh, update, repair or reboot changes it.
    nftban_pro_record_consent off "pro disable" || return 1

    echo ""
    echo "  Pro features disabled."
    echo ""
    echo "  Note: Token kept at $NFTBAN_PRO_TOKEN_FILE"
    echo "        Re-enable with: nftban metrics enable --pro"
    echo "        Remove token with: nftban pro token revoke"
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

# =============================================================================
# TOKEN MANAGEMENT COMMANDS
# =============================================================================

nftban_pro_cmd_token() {
    # Token management subcommands
    local action="${1:-}"
    shift || true

    case "$action" in
        rotate)
            nftban_pro_cmd_token_rotate "$@"
            ;;
        revoke)
            nftban_pro_cmd_token_revoke "$@"
            ;;
        check)
            nftban_pro_cmd_token_check "$@"
            ;;
        *)
            echo "Usage: nftban pro token {rotate|revoke|check}"
            echo ""
            echo "Commands:"
            echo "  rotate    Replace token with new one"
            echo "  revoke    Remove token and disable Pro"
            echo "  check     Verify token permissions and validity"
            return 1
            ;;
    esac
}

nftban_pro_cmd_token_rotate() {
    # Rotate token (replace with new one)

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Token Rotation"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  To rotate your token:"
    echo ""
    echo "  1. Ask NFTBan for a new Pro token (tokens are issued on request;"
    echo "     there is no self-service page)."
    echo ""
    echo "  2. Install the new token:"
    echo "     nftban pro enroll --token-file /path/to/new/token"
    echo ""
    echo "  3. The old token will be replaced automatically."
    echo ""
    echo "  4. Optionally revoke the old token in the portal."
    echo ""

    # Offer to start enrollment
    echo "  Start enrollment now? (Enter new token):"
    nftban_pro_cmd_enroll
}

nftban_pro_cmd_token_revoke() {
    # Revoke token (remove locally and disable Pro)

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Token Revocation"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        echo "  No token file found."
        return 0
    fi

    echo "  This will:"
    echo "    - Remove the local token file"
    echo "    - Disable Pro remote submission"
    echo "    - Keep local metrics and watchdog running"
    echo ""
    echo "  NOTE: To fully revoke the token, also revoke it in the Pro portal."
    echo ""

    read -rp "  Proceed? [y/N]: " confirm
    if [[ "$confirm" != "y" ]] && [[ "$confirm" != "Y" ]]; then
        echo "  Cancelled."
        return 0
    fi

    # Disable Pro first
    nftban_pro_cmd_disable

    # Remove token
    echo "  Removing token file..."
    rm -f "$NFTBAN_PRO_TOKEN_FILE"
    echo "    Done"

    # Remove license cache
    # (by name: unlinking never follows a link; v1.241 D23 also drops the pre-split copy)
    rm -f "$NFTBAN_PRO_LICENSE_FILE" "$NFTBAN_PRO_DATA_DIR/license.json"

    echo ""
    echo "  Token revoked locally."
    echo "  Also ask NFTBan to revoke the old token on the Pro side."
    echo ""
}

nftban_pro_cmd_token_check() {
    # Check token permissions and validity

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Token Check"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        echo "  Token file: NOT FOUND"
        echo "  Enroll with: nftban pro enroll"
        return 1
    fi

    echo "  Token file: $NFTBAN_PRO_TOKEN_FILE"

    # Check permissions
    local owner perms
    owner=$(stat -c '%U:%G' "$NFTBAN_PRO_TOKEN_FILE" 2>/dev/null || echo "unknown")
    perms=$(stat -c '%a' "$NFTBAN_PRO_TOKEN_FILE" 2>/dev/null || echo "unknown")

    echo "  Owner:       $owner"
    echo "  Permissions: $perms"

    if _pro_check_token_permissions "$NFTBAN_PRO_TOKEN_FILE" 2>/dev/null; then
        echo "  Security:    OK"
    else
        echo "  Security:    INSECURE"
        echo ""
        echo "  Fix with:"
        echo "    chown root:nftban $NFTBAN_PRO_TOKEN_FILE"
        echo "    chmod 640 $NFTBAN_PRO_TOKEN_FILE"
        return 1
    fi

    # Check validity
    echo ""
    echo "  Validating with pro.nftban.com..."
    if nftban_pro_check_license; then
        echo "  Validity:    OK"
    else
        echo "  Validity:    FAILED or EXPIRED"
    fi

    echo ""
}

# =============================================================================
# INVENTORY COMMAND
# =============================================================================

nftban_pro_cmd_inventory() {
    # Inventory management subcommands
    local action="${1:-show}"
    shift || true

    case "$action" in
        show)
            nftban_pro_cmd_inventory_show "$@"
            ;;
        run)
            nftban_pro_cmd_inventory_run "$@"
            ;;
        submit)
            nftban_pro_cmd_inventory_submit "$@"
            ;;
        *)
            echo "Usage: nftban pro inventory {show|run|submit}"
            echo ""
            echo "Commands:"
            echo "  show      Display current inventory"
            echo "  run       Collect and submit inventory (if changed)"
            echo "  submit    Force submit inventory to Pro"
            return 1
            ;;
    esac
}

nftban_pro_cmd_inventory_show() {
    # Show current inventory

    if [[ -f "$NFTBAN_PRO_DATA_DIR/inventory.json" ]]; then
        echo ""
        echo "Current Inventory:"
        echo ""
        jq '.' "$NFTBAN_PRO_DATA_DIR/inventory.json" 2>/dev/null || cat "$NFTBAN_PRO_DATA_DIR/inventory.json"
        echo ""

        if [[ -f "$NFTBAN_PRO_DATA_DIR/inventory.sha256" ]]; then
            echo "Checksum: $(cat "$NFTBAN_PRO_DATA_DIR/inventory.sha256")"
        fi
    else
        echo ""
        echo "No inventory collected yet."
        echo "Run: nftban pro inventory run"
        echo ""
    fi
}

nftban_pro_cmd_inventory_run() {
    # Collect and submit inventory (non-interactive, idempotent)
    # Called by timer and at Pro enable time

    local verbose=false
    [[ "${1:-}" == "--verbose" ]] && verbose=true

    [[ "$verbose" == "true" ]] && echo "$(date '+%Y-%m-%d %H:%M:%S') Starting inventory collection..."

    # v1.241 D23: no recorded consent = no collection and no submission (the reason is printed).
    if ! nftban_pro_consent_given; then
        return 0
    fi

    # Step 1: Ensure server_id exists
    local server_id
    server_id=$(nftban_pro_ensure_server_id) || { echo "  ERROR: The server ID could not be created. Nothing was changed." >&2; return 1; }
    [[ "$verbose" == "true" ]] && echo "  Server ID: $server_id"

    # Step 2: Collect inventory (v1.241 D23: in memory; the files are written by root through
    # the atomic writer into the root-only /var/lib/nftban/pro, no fixed temp name)
    local inventory
    inventory=$(nftban_pro_collect_inventory)

    # Step 3: Compute hash
    local new_hash
    new_hash=$(printf '%s\n' "$inventory" | sha256sum | awk '{print $1}')
    [[ "$verbose" == "true" ]] && echo "  New hash: ${new_hash:0:16}..."

    # Step 4: Compare with existing hash
    local old_hash=""
    if [[ -f "$NFTBAN_PRO_DATA_DIR/inventory.sha256" ]]; then
        old_hash=$(cat "$NFTBAN_PRO_DATA_DIR/inventory.sha256" 2>/dev/null || echo "")
    fi

    if [[ "$new_hash" == "$old_hash" ]]; then
        [[ "$verbose" == "true" ]] && echo "  Inventory unchanged, skipping submission"
        return 0
    fi

    [[ "$verbose" == "true" ]] && echo "  Inventory changed, updating..."

    # Step 5: Update inventory files
    printf '%s\n' "$inventory" | _nftban_pro_root_write "$NFTBAN_PRO_DATA_DIR/inventory.json" || return 1
    printf '%s\n' "$new_hash" | _nftban_pro_root_write "$NFTBAN_PRO_DATA_DIR/inventory.sha256" || return 1

    # Step 6: Check Pro entitlement
    if ! nftban_pro_is_enabled; then
        [[ "$verbose" == "true" ]] && echo "  Pro inactive, inventory saved locally only"
        return 0
    fi

    # Step 7: Submit to Pro
    [[ "$verbose" == "true" ]] && echo "  Submitting to Pro..."

    if nftban_pro_submit_inventory true >/dev/null 2>&1; then
        [[ "$verbose" == "true" ]] && echo "  Submission successful"
    else
        [[ "$verbose" == "true" ]] && echo "  Submission failed (will retry)" || true
    fi

    return 0
}

nftban_pro_cmd_inventory_submit() {
    # Force submit inventory to Pro

    echo ""
    echo "Force submitting inventory..."

    # First collect
    nftban_pro_cmd_inventory_run --verbose

    # Then force submit
    if nftban_pro_submit_inventory true; then
        echo ""
        echo "Inventory submitted successfully."
    else
        echo ""
        echo "Submission failed. Check Pro subscription status."
    fi
    echo ""
}

# =============================================================================
# HEALTH REPORT COMMAND (v1.242)
# =============================================================================

nftban_pro_cmd_health() {
    local action="${1:-show}" rc=0
    shift || true

    case "$action" in
        show)
            nftban_pro_cmd_health_show "$@"
            ;;
        run)
            # Called by nftban-pro-health.timer. No consent or no token is a normal state here.
            nftban_pro_health_send 3 || rc=$?
            [[ $rc -eq 3 || $rc -eq 4 ]] && rc=0
            return "$rc"
            ;;
        submit)
            nftban_pro_health_send 1
            ;;
        *)
            echo "Usage: nftban pro health {show|run|submit}"
            echo ""
            echo "Commands:"
            echo "  show      Show exactly what is sent, without sending (--json: the body only)"
            echo "  run       Send one report, repeat it if the portal is busy (used by the timer)"
            echo "  submit    Send one report now and show the answer"
            return 1
            ;;
    esac
}

nftban_pro_cmd_health_show() {
    # The exact body and headers of the next report. Sends nothing, records nothing.
    local body
    _nftban_pro_health_profile || return 1
    body=$(nftban_pro_health_report) || return 1
    if [[ "${1:-}" == "--json" ]]; then
        printf '%s\n' "$body"
        return 0
    fi

    echo ""
    echo "PRO health report (preview, nothing was sent)"
    echo ""
    echo "  To:      POST $NFTBAN_PRO_HEALTH_URL"
    echo "  Headers: Authorization: Bearer <token, not shown>"
    echo "           Content-Type: application/json"
    echo "           X-NFTBan-Server-Id: $(jq -r '.server_id // "not established"' <<<"$body")"
    echo "           X-NFTBan-Profile-Version: $NFTBAN_PRO_PROFILE_VERSION"
    echo "           X-NFTBan-Sender: nftban-pro-sender/$(jq -r '.nftban_version // "unknown"' <<<"$body")"
    echo "  Body (null = not established):"
    printf '%s\n' "$body"
    echo ""
    nftban_pro_health_report_ok "$body" \
        || echo "  This report is incomplete and would not be sent (server id or state missing)."
    echo "  Consent: $(nftban_pro_consent_message "$(nftban_pro_consent_effective)")"
    echo ""
}

# =============================================================================
# LICENSE CHECK COMMAND (for timer)
# =============================================================================

nftban_pro_cmd_license_check() {
    # Check license and enforce Pro gating (called by timer)

    echo "$(date '+%Y-%m-%d %H:%M:%S') Checking Pro license..."

    # v1.241 D23: recorded consent first (no licence query, no state change).
    if ! nftban_pro_consent_given; then
        return 0
    fi

    if nftban_pro_is_enabled; then
        echo "  License valid - Pro features enabled"
        nftban_pro_enable_remote
        # NOTE: Inventory collection handled by nftban-pro-inventory.timer (daily)
        # Removed duplicate call here to avoid 5x/day redundant execution (v1.46.0)
    else
        echo "  License invalid - disabling Pro features"
        nftban_pro_disable_remote
    fi
}

# =============================================================================
# HELP
# =============================================================================

nftban_cmd_pro_help() {
    echo "Usage: nftban pro <command> [options]"
    echo ""
    echo "Commands:"
    echo "  enroll              Enroll with NFTBan Pro; records your consent to send data"
    echo "                      to the portal (/etc/nftban/pro.consent)"
    echo "  status              Show Pro subscription status"
    echo "  disable             Disable Pro features and record that nothing may be sent"
    echo "  token rotate        Rotate Pro token"
    echo "  token revoke        Remove token and disable Pro"
    echo "  token check         Verify token permissions"
    echo "  inventory show      Display current inventory"
    echo "  inventory run       Collect and submit inventory"
    echo "  inventory submit    Force submit inventory"
    echo "  health show         Show the health report exactly as it is sent, without sending"
    echo "  health submit       Send one health report now and show the answer"
    echo "  health run          Send one health report (used by the timer, every 5 minutes)"
    echo "  community <cmd>     Anonymous community stats, opt-in (enable, disable, show,"
    echo "                      show-v3, send-test, status, submit): nftban pro community help"
    echo ""
    echo "Enrollment Options:"
    echo "  --token-file PATH   Read the token from a root-only file (recommended)"
    echo "  (none)              Interactive prompt (hidden input)"
    echo "  --token VALUE is not accepted (v1.239): a token on the command line is visible"
    echo "  to every local user and is kept in shell history."
    echo ""
    echo "Environment Variables:"
    echo "  NFTBAN_PRO_TOKEN    Token for automation (instead of --token-file)"
    echo ""
    echo "Examples:"
    echo "  nftban pro enroll --token-file /root/nftban-pro.token   # file mode 0600, owner root"
    echo "  nftban pro enroll                    # Interactive"
    echo "  nftban pro status"
    echo "  nftban pro status --json"
    echo "  nftban pro status --refresh"
    echo "  nftban pro token check"
    echo "  nftban pro inventory show"
    echo "  nftban pro health show"
    echo ""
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
_NFTBAN_HELP_OWNED_VERBS_pro="community"

nftban_cmd_pro() {
    local subcommand="${1:-status}"
    shift || true

    # Show banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        if [[ $(type -t nftban_banner) == "function" ]]; then
            nftban_banner
        fi
    fi

    case "$subcommand" in
        enroll)
            nftban_pro_cmd_enroll "$@"
            ;;
        status)
            nftban_pro_cmd_status "$@"
            ;;
        disable)
            # v1.241: extra words were dropped and the command ran.
            (( $# == 0 )) || nftban_refuse_extra_args "pro disable" \
                "Usage: nftban pro disable. It has no options and no dry run." "$@" || return 1
            nftban_pro_cmd_disable "$@"
            ;;
        token)
            nftban_pro_cmd_token "$@"
            ;;
        inventory)
            nftban_pro_cmd_inventory "$@"
            ;;
        health)
            nftban_pro_cmd_health "$@"
            ;;
        license-check)
            # Internal command for timer
            nftban_pro_cmd_license_check "$@"
            ;;
        community)
            # v1.41.0: Anonymous community stats
            nftban_pro_cmd_community "$@"
            ;;
        help|--help|-h)
            nftban_cmd_pro_help
            ;;
        *)
            echo "Unknown command: $subcommand"
            echo "Usage: nftban pro {enroll|status|disable|token|inventory|health|community|help}"
            return 1
            ;;
    esac
}

# Export functions
export -f nftban_cmd_pro
