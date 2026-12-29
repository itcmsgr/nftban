#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_ipc" meta:type="lib" meta:version="1.39.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="IPC client library for nftband daemon communication"
# meta:inventory.files="/usr/lib/nftban/lib/nft_ipc.sh"
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_DAEMON_SOCKET,NFTBAN_IPC_TIMEOUT,NFTBAN_EMERGENCY_MODE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="/run/nftban/nftband.sock"
# meta:inventory.privileges="nftban"

set -Eeuo pipefail

# Double-load prevention
# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${_NFTBAN_NFT_IPC_LOADED:-}" ]] \
    && declare -F nftban_whitelist_line_is_ownership_only >/dev/null && return 0 2>/dev/null || true
[[ -n "${_NFTBAN_NFT_IPC_LOADED:-}" ]] || readonly _NFTBAN_NFT_IPC_LOADED=1

# v1.236: emergency direct writes go through the write boundary (nftban_nft_write).
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/nft_writers.sh"

# Socket path for daemon communication
NFTBAN_DAEMON_SOCKET="${NFTBAN_DAEMON_SOCKET:-/run/nftban/nftband.sock}"

# Timeout in seconds
NFTBAN_IPC_TIMEOUT="${NFTBAN_IPC_TIMEOUT:-30}"

# Emergency mode - allows direct nft calls when daemon is unavailable
# ONLY for disaster recovery, NOT normal operation
NFTBAN_EMERGENCY_MODE="${NFTBAN_EMERGENCY_MODE:-0}"

# =============================================================================
# SECURITY: IP VALIDATION (Defense-in-Depth)
# =============================================================================
# v1.19.27: Local validation function to prevent command injection
# Even if caller validated, we validate again before constructing nft commands

# Validate IPv4 address (strict: only digits and dots, 4 octets 0-255)
_nft_ipc_validate_ipv4() {
    local ip="$1"
    # Must match exactly: 4 groups of 1-3 digits separated by dots
    [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    # Check each octet is 0-255
    local IFS='.'
    # intentional word-split on IFS='.' for octet parsing
    # shellcheck disable=SC2206
    local -a octets=($ip)
    for octet in "${octets[@]}"; do
        ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
    done
    return 0
}

# Validate IPv6 address (allows standard formats including ::)
_nft_ipc_validate_ipv6() {
    local ip="$1"
    # Only allow hex digits and colons (prevents injection chars like $`;\)
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    # Must have at least one colon
    [[ "$ip" == *:* ]] || return 1
    # Cannot have more than 7 colons (8 groups max)
    local colon_count="${ip//[^:]}"
    [[ ${#colon_count} -le 7 ]] || return 1
    return 0
}

# Validate CIDR notation
_nft_ipc_validate_cidr() {
    local cidr="$1"
    [[ "$cidr" =~ ^(.+)/([0-9]+)$ ]] || return 1
    local ip="${BASH_REMATCH[1]}"
    local prefix="${BASH_REMATCH[2]}"
    # Validate IP part
    if [[ "$ip" == *:* ]]; then
        _nft_ipc_validate_ipv6 "$ip" || return 1
        ((prefix >= 0 && prefix <= 128)) || return 1
    else
        _nft_ipc_validate_ipv4 "$ip" || return 1
        ((prefix >= 0 && prefix <= 32)) || return 1
    fi
    return 0
}

# Main validation entry point - validates IP or CIDR
_nft_ipc_validate_ip() {
    local ip="$1"
    [[ -z "$ip" ]] && return 1
    # Try IP first, then CIDR
    _nft_ipc_validate_ipv4 "$ip" && return 0
    _nft_ipc_validate_ipv6 "$ip" && return 0
    _nft_ipc_validate_cidr "$ip" && return 0
    return 1
}

# =============================================================================
# CORE IPC FUNCTIONS
# =============================================================================

# Check if socat is available
# v1.38.0: Lightweight JSON error response (no jq dependency)
_nft_ipc_json_error() {
    local msg="$1"
    # Escape quotes in message for valid JSON
    msg="${msg//\"/\\\"}"
    echo "{\"success\":false,\"error\":\"${msg}\"}"
}

_nft_ipc_check_socat() {
    if ! command -v socat &>/dev/null; then
        echo "ERROR: socat is required for IPC communication" >&2
        echo "Install with: dnf install socat  OR  apt install socat" >&2
        return 1
    fi
    return 0
}

# Check if daemon is running
nft_ipc_is_daemon_running() {
    [[ -S "$NFTBAN_DAEMON_SOCKET" ]] || return 1
    local resp
    resp=$(nft_ipc_request "ping" 2>/dev/null)
    [[ "$resp" == *'"success":true'* ]]
}

# v1.235 (owner 2026-10-10): the shared firewall-authority decision (lib/service_control.sh).
# Loaded in a subshell so this library's callers keep their own shell options and functions
# (service_control.sh defines names other libraries also define); a decision that cannot be
# loaded is a refusal (fail closed).
_nft_ipc_authority() {
    if declare -F nftban_firewall_authority >/dev/null 2>&1; then
        nftban_firewall_authority
        return
    fi
    (
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 \
            || { echo "DENIED check-unavailable lib/service_control.sh"; exit 1; }
        nftban_firewall_authority
    )
}

# _nft_ipc_authority_cached: the same decision, re-evaluated at most every 2 s per process
# (the daemon's own write gate uses the same window): a sync can send hundreds of requests.
# Sets _NFT_IPC_AUTH_OUT; rc 0 granted, 1 denied. Never called in a command substitution
# (the cache must live in this shell).
_NFT_IPC_AUTH_OUT=""; _NFT_IPC_AUTH_AT=-10
_nft_ipc_authority_cached() {
    if [[ -z "$_NFT_IPC_AUTH_OUT" ]] || (( SECONDS - _NFT_IPC_AUTH_AT >= 2 )); then
        _NFT_IPC_AUTH_OUT="$(_nft_ipc_authority)" || true
        [[ -n "$_NFT_IPC_AUTH_OUT" ]] || _NFT_IPC_AUTH_OUT="DENIED check-unavailable no-answer"
        _NFT_IPC_AUTH_AT=$SECONDS
    fi
    [[ "$_NFT_IPC_AUTH_OUT" == GRANTED* ]]
}

# Send a raw request to the daemon
# Usage: nft_ipc_request <method> [json_params]
# Returns: JSON response
nft_ipc_request() {
    local method="$1"
    local params="${2-}"
    [[ -z "$params" ]] && params="{}"

    # No authority, no request: a connection would socket-activate a daemon that may not
    # run (its unit is skipped), and the refusal is reported here instead of a timeout.
    if ! _nft_ipc_authority_cached; then
        _nft_ipc_json_error "refused: NFTBan has no firewall authority on this host (${_NFT_IPC_AUTH_OUT#DENIED })"
        return 1
    fi

    _nft_ipc_check_socat || return 1

    if [[ ! -S "$NFTBAN_DAEMON_SOCKET" ]]; then
        _nft_ipc_json_error "daemon socket not found"
        return 1
    fi

    # Validate params is valid JSON before using with --argjson
    # If params is empty or invalid, default to empty object
    if [[ -z "$params" ]] || ! echo "$params" | jq -e . >/dev/null 2>&1; then
        params="{}"
    fi

    local request
    request=$(jq -nc --arg method "$method" --argjson params "$params" \
        '{method: $method, params: $params}' 2>/dev/null)

    # Validate request was built successfully
    if [[ -z "$request" ]]; then
        _nft_ipc_json_error "failed to build request JSON"
        return 1
    fi

    local response
    # v1.236 BUG-SHELL-IPC-CLIENT-DROPS-ANSWERS-SLOWER-THAN-HALF-SECOND: socat's default
    # half-close timeout (-t 0.5) ended the read 0.5 s after the request was written, so
    # every daemon answer slower than that came back EMPTY ("daemon not responding") even
    # though the daemon had done the work (lab2: a ban that waited 2 s was applied but
    # reported failed; a 16 s full sync was always reported failed and retried). -t gives
    # the answer the same budget as the overall timeout.
    local serr
    # v1.241: through the scratch helper. A bare mktemp is denied in nftband_t (a unit), which
    # fell back to /dev/null and lost the "not reachable" vs "outcome unknown" distinction below.
    serr="$(nftban_mktemp nftban-ipc-err 2>/dev/null || echo /dev/null)"
    response=$(echo "$request" | timeout "$NFTBAN_IPC_TIMEOUT" socat -t "$NFTBAN_IPC_TIMEOUT" - "UNIX-CONNECT:$NFTBAN_DAEMON_SOCKET" 2>"$serr")

    if [[ -z "$response" ]]; then
        # v1.236: only a refused connection proves the request never reached the daemon.
        # Once connected, an empty answer says nothing about the effect: a mutation may have
        # been applied. Report it as unknown, never as "not applied".
        if grep -q 'connect(' "$serr" 2>/dev/null; then
            _nft_ipc_json_error "daemon not reachable — request not delivered, nothing applied"
        else
            _nft_ipc_json_error "no answer from daemon — outcome unknown (the request may have been applied; check before retrying)"
        fi
        [[ "$serr" != /dev/null ]] && rm -f "$serr"
        return 1
    fi
    [[ "$serr" != /dev/null ]] && rm -f "$serr"

    echo "$response"
}

# Parse success field from response
# Usage: if nft_ipc_success "$response"; then ...
nft_ipc_success() {
    local response="$1"
    [[ "$response" == *'"success":true'* ]]
}

# Parse error message from response
# Usage: error=$(nft_ipc_error "$response")
nft_ipc_error() {
    local response="$1"
    echo "$response" | grep -oP '"error":"[^"]*"' | sed 's/"error":"//;s/"$//' || echo "unknown error"
}

# =============================================================================
# HIGH-LEVEL API FUNCTIONS
# =============================================================================

# v1.242: a time that is empty or no number of seconds is an error. It was sent as 0 = permanent.
_nft_ipc_timeout_ok() {
    [[ "$1" =~ ^[0-9]+$ ]] && return 0
    echo "ERROR: timeout '$1' is not a number of seconds; nothing added" >&2
    return 1
}

# Ban an IP address
# Usage: nft_ipc_ban <ip> [timeout_seconds] [reason] [source]; no timeout or 0 = permanent
nft_ipc_ban() {
    local ip="$1"
    local timeout="${2-0}"
    local reason="${3:-}"
    local source="${4:-cli}"

    [[ -z "$ip" ]] && { echo "ERROR: IP required" >&2; return 1; }
    _nft_ipc_timeout_ok "$timeout" || return 1

    # v1.19.20 FIX: Remove insecure manual JSON escaping fallback - jq is required
    local params
    params=$(jq -nc --arg ip "$ip" --argjson timeout "$timeout" \
        --arg reason "$reason" --arg source "$source" \
        '{ip: $ip, timeout: $timeout, reason: $reason, source: $source}' 2>/dev/null) || {
        echo "ERROR: jq failed to build JSON params" >&2
        return 1
    }

    local response
    response=$(nft_ipc_request "ban" "$params")

    if nft_ipc_success "$response"; then
        return 0
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 1
    fi
}

# Unban an IP address
# Usage: nft_ipc_unban <ip>
nft_ipc_unban() {
    local ip="$1"

    [[ -z "$ip" ]] && { echo "ERROR: IP required" >&2; return 1; }

    local response
    response=$(nft_ipc_request "unban" "$(jq -nc --arg ip "$ip" '{ip: $ip}')")

    if nft_ipc_success "$response"; then
        return 0
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 1
    fi
}

# Add element to a set
# Usage: nft_ipc_add_element <table> <set> <element> [timeout_seconds]
nft_ipc_add_element() {
    local table="$1"
    local set="$2"
    local element="$3"
    local timeout="${4-0}"

    [[ -z "$table" || -z "$set" || -z "$element" ]] && {
        echo "ERROR: table, set, and element required" >&2
        return 1
    }

    _nft_ipc_timeout_ok "$timeout" || return 1

    # v1.19.20 FIX: Remove insecure manual JSON escaping fallback - jq is required
    local params
    params=$(jq -nc --arg table "$table" --arg set "$set" \
        --arg element "$element" --argjson timeout "$timeout" \
        '{table: $table, set: $set, element: $element, timeout: $timeout}' 2>/dev/null) || {
        echo "ERROR: jq failed to build JSON params" >&2
        return 1
    }

    local response
    response=$(nft_ipc_request "add_element" "$params")

    if nft_ipc_success "$response"; then
        return 0
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 1
    fi
}

# Delete element from a set
# Usage: nft_ipc_delete_element <table> <set> <element>
nft_ipc_delete_element() {
    local table="$1"
    local set="$2"
    local element="$3"

    [[ -z "$table" || -z "$set" || -z "$element" ]] && {
        echo "ERROR: table, set, and element required" >&2
        return 1
    }

    local params
    params=$(jq -nc --arg table "$table" --arg set "$set" --arg element "$element" \
        '{table: $table, set: $set, element: $element}')

    local response
    response=$(nft_ipc_request "delete_element" "$params")

    if nft_ipc_success "$response"; then
        return 0
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 1
    fi
}

# Flush all elements from a set
# Usage: nft_ipc_flush_set <table> <set>
nft_ipc_flush_set() {
    local table="$1"
    local set="$2"

    [[ -z "$table" || -z "$set" ]] && {
        echo "ERROR: table and set required" >&2
        return 1
    }

    local params
    params=$(jq -nc --arg table "$table" --arg set "$set" \
        '{table: $table, set: $set}')

    local response
    response=$(nft_ipc_request "flush_set" "$params")

    if nft_ipc_success "$response"; then
        return 0
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 1
    fi
}

# Apply ruleset from file
# Usage: nft_ipc_apply_ruleset <file_path> [check_only=0]
nft_ipc_apply_ruleset() {
    local file_path="$1"
    local check_only="${2:-0}"

    [[ -z "$file_path" ]] && { echo "ERROR: file path required" >&2; return 1; }
    [[ ! -f "$file_path" ]] && { echo "ERROR: file not found: $file_path" >&2; return 1; }

    # Ensure check_bool is always a valid JSON boolean literal
    local check_bool="false"
    [[ "$check_only" == "1" ]] && check_bool="true"

    # v1.19.20 FIX: Remove insecure manual JSON escaping fallback - jq is required
    local params
    params=$(jq -nc --arg file "$file_path" --argjson check "$check_bool" \
        '{file: $file, check: $check}' 2>/dev/null) || {
        echo "ERROR: jq failed to build JSON params" >&2
        return 1
    }

    local response
    response=$(nft_ipc_request "apply_ruleset" "$params")

    if nft_ipc_success "$response"; then
        return 0
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 1
    fi
}

# =============================================================================
# v1.213.0: FULL-SYNC TRIGGER (SET_APPLY_SINGLE_WRITER — Design A)
# =============================================================================
# The daemon's full `sync` (handleSyncRequest, quick=false) flush-replaces the
# interval blacklist_/whitelist_ sets from the SAME durable sources the shell
# writes (feeds /var/lib/nftban/feeds/*.txt, geoban /etc/nftban/geoban.d/*.conf,
# trust /etc/nftban/whitelist.d/*.conf). Feeds/geoban/trust therefore write
# their durable source and then trigger a FULL sync here, instead of pushing an
# additive add/delete element via apply_ruleset. That makes the daemon full sync
# the effective SOLE WRITER of those sets (no second additive writer to clobber).
#
# CONTRACT (all callers identical):
#   - FULL sync only (quick=false). A quick sync SKIPS feeds/geoban/whitelist
#     reconcile and would NOT apply the durable-source change — NEVER send quick.
#   - Debounced: rapid successive calls inside NFTBAN_SYNC_DEBOUNCE_SECONDS
#     coalesce into ONE sync (storm avoidance). The existing periodic reconcile
#     timer is the trailing backstop for any coalesced (pending-marked) request.
#   - Retries with backoff; returns nonzero if every attempt fails so the caller
#     can fall back to the legacy additive apply (mixed-version rollout safety).
#   - Ordering is the caller's responsibility: write the durable source FIRST,
#     then trigger the sync (never sync-then-write).

# Coalescing / retry knobs (test-overridable)
NFTBAN_SYNC_DEBOUNCE_SECONDS="${NFTBAN_SYNC_DEBOUNCE_SECONDS:-3}"

# ⛔ A COALESCED REQUEST IS NOT A COMPLETED ONE. Distinct, non-success status for
#    a full-sync request that was DEBOUNCED AWAY rather than executed. It must
#    never be conflated with 0: 0 means the daemon ran a full sync, this means no
#    IPC was sent at all and the caller's state is NOT proven committed.
NFTBAN_IPC_SYNC_COALESCED="${NFTBAN_IPC_SYNC_COALESCED:-3}"
NFTBAN_SYNC_RETRIES="${NFTBAN_SYNC_RETRIES:-3}"
NFTBAN_SYNC_RETRY_DELAY="${NFTBAN_SYNC_RETRY_DELAY:-1}"

_nft_ipc_sync_marker() {
    echo "${NFTBAN_RUN_DIR:-/run/nftban}/.sync_last"
}

# Trigger a FULL daemon reconcile sync (quick=false), debounced + retried.
# Usage: nft_ipc_sync [force]   (force=1 bypasses the debounce window)
# Returns: 0 on success (or coalesced), nonzero if all IPC attempts fail.
# shellcheck disable=SC2120  # force is an optional arg; callers may omit it (debounce path)
nft_ipc_sync() {
    local force="${1:-0}"
    NFTBAN_IPC_SYNC_LAST_EFFECT=""; NFTBAN_IPC_SYNC_LAST_REASONS=""
    local marker
    marker="$(_nft_ipc_sync_marker)"

    # Debounce: coalesce rapid successive full-sync requests into one.
    if [[ "$force" != "1" && "${NFTBAN_SYNC_DEBOUNCE_SECONDS}" -gt 0 && -f "$marker" ]]; then
        local last now
        last="$(cat "$marker" 2>/dev/null || echo 0)"
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        now="$(date +%s 2>/dev/null || echo 0)"
        if [[ "$now" -ge "$last" && $((now - last)) -lt "${NFTBAN_SYNC_DEBOUNCE_SECONDS}" ]]; then
            # A full sync ran within the debounce window; coalesce this request.
            # The maintenance cycle (cron/maintenance.sh, every 15 min) runs the owed
            # sync while the pending marker exists (v1.235: before that NOTHING read it).
            #
            # ⛔ THIS RETURNED 0 AND THAT WAS A FALSE SUCCESS. The debounce reasons
            #    "a full sync ran recently, so your state is committed" — which is
            #    FALSE whenever the caller mutated its durable source AFTER that
            #    sync. That is exactly the recovery flow: write geoban.d / the feed
            #    store, then request a sync. MEASURED on lab4 2026-08-31, counting
            #    the daemon's own replace lines per call:
            #        back-to-back : SYNCED(2 replaces) FAILED(0) SYNCED(2) FAILED(0)
            #        spaced 15s   : SYNCED(2) SYNCED(2) SYNCED(2)
            #    The failing calls performed ZERO replaces — no IPC was ever sent —
            #    yet the caller was told the sync had happened. Convergence does
            #    still occur later via the pending marker and the reconcile timer,
            #    but "it will be right eventually" is not what rc=0 means to a
            #    caller that verifies live state now.
            nftban_put_line "${marker}.pending" owed || true
            return "${NFTBAN_IPC_SYNC_COALESCED}"
        fi
    fi

    # FULL sync (quick=false). NEVER quick — quick skips feeds/geoban/whitelist.
    #
    # v1.236: the daemon answers within wait_seconds (kept inside the socat timeout).
    # If the sync is still running it says so and names the generation; the next
    # attempt JOINS that generation instead of submitting another full sync (each
    # resubmission used to queue one more full sync behind the running one). A daemon
    # that predates v1.236 ignores both keys and behaves as before.
    local _wait=$(( ${NFTBAN_IPC_TIMEOUT:-30} - 3 ))
    [[ "$_wait" -ge 1 ]] || _wait=1
    local params='{"quick":false,"wait_seconds":'"${_wait}"'}'
    local attempt=0 delay="${NFTBAN_SYNC_RETRY_DELAY}" response _gen=""
    while [[ "$attempt" -lt "${NFTBAN_SYNC_RETRIES}" ]]; do
        response="$(nft_ipc_request "sync" "$params")"
        if [[ "$response" == *'"execution":"running"'* ]]; then
            _gen="$(printf '%s' "$response" | jq -r '.data.generation // empty' 2>/dev/null)"
            if [[ "$_gen" =~ ^[0-9a-z]+-[0-9]+-(full|quick)$ ]]; then
                params="{\"join\":\"${_gen}\",\"wait_seconds\":${_wait}}"
            fi
        elif [[ "$response" == *'"execution":"unknown"'* ]]; then
            # The joined generation is gone (daemon restarted): submit again.
            params="{\"quick\":false,\"wait_seconds\":${_wait}}"
        fi
        if nft_ipc_success "$response"; then
            # v1.240: the effect and reasons of THIS sync, for callers that must not report
            # "applied" for a partial sync (nft_ipc_sync_feed_sets_applied). rc stays 0: the
            # sync ran; a partial effect is reported, as before, and named here.
            NFTBAN_IPC_SYNC_LAST_EFFECT=applied
            NFTBAN_IPC_SYNC_LAST_REASONS=""
            if [[ "$response" == *'"effect":"partial"'* ]]; then
                NFTBAN_IPC_SYNC_LAST_EFFECT=partial
                NFTBAN_IPC_SYNC_LAST_REASONS="$(printf '%s' "$response" | jq -r '(.data.partial_reasons // []) | join(",")' 2>/dev/null)" || NFTBAN_IPC_SYNC_LAST_REASONS="unknown"
                echo "[NFTBan] WARNING: full sync PARTIAL: some requested state was NOT committed (${NFTBAN_IPC_SYNC_LAST_REASONS})"
            fi
            nftban_put_line "$marker" "$(date +%s)" || true
            rm -f "${marker}.pending" 2>/dev/null || true
            # v1.235 (owner 2026-10-08): a sync that committed everything EXCEPT inputs
            # dropped at the never-ban split limit says so (stdout: some callers discard
            # stderr). The sync did run; the gap is named, never hidden behind "OK".
            if [[ "$response" == *'"degraded":true'* ]]; then
                echo "[NFTBan] WARNING: full sync DEGRADED (exemption_split_limit): some blacklist prefixes were NOT loaded because splitting them around never-ban addresses would exceed the split limit; their non-exempt addresses are not blocked (daemon log: [NEVER-BAN] exemption_split_limit)"
            fi
            return 0
        fi
        attempt=$((attempt + 1))
        if [[ "$attempt" -lt "${NFTBAN_SYNC_RETRIES}" ]]; then
            sleep "$delay" 2>/dev/null || true
            delay=$((delay * 2))
        fi
    done
    NFTBAN_IPC_SYNC_LAST_EFFECT=failed
    NFTBAN_IPC_SYNC_LAST_REASONS=""
    # v1.235 (owner 2026-10-08): a full sync that never ran is OWED. Mark it, so the
    # maintenance cycle (every 15 min) re-requests it; without the marker the next
    # attempt was the module's own timer (feeds daily, geoban weekly).
    nftban_put_line "${marker}.pending" owed || true
    return 1
}

# nft_ipc_sync_feed_sets_applied: rc 0 when the last nft_ipc_sync in this shell applied the
# feed sets in full: effect "applied", or "partial" with no reason about the feed sets
# (blacklist_ipv4*, blacklist_ipv6*, feeds_*, exemption_split_limit). The same rule as
# internal/feeds.FeedSetsApplied, which decides the daemon's full-sync record (v1.240,
# BUG-FEEDS-ENABLE-REPORTS-APPLIED-WHILE-SET-REPLACE-TIMED-OUT).
nft_ipc_sync_feed_sets_applied() {
    case "${NFTBAN_IPC_SYNC_LAST_EFFECT:-}" in
        applied) return 0 ;;
        partial) ;;
        *) return 1 ;;
    esac
    local _r _rs
    IFS=',' read -ra _rs <<<"${NFTBAN_IPC_SYNC_LAST_REASONS:-unknown}"
    for _r in "${_rs[@]}"; do
        case "$_r" in
            blacklist_ipv4*|blacklist_ipv6*|feeds_*|exemption_split_limit|unknown) return 1 ;;
        esac
    done
    return 0
}

# Trigger a FULL sync; on IPC failure fall back to the legacy additive apply so
# a ban/allow is not lost during the mixed-version rollout window. The daemon
# still accepts the legacy additive apply (no reject-guard in v1.213.0).
# Usage: nft_ipc_sync_or_apply <module_name> <fallback_nft_file>
# Returns: 0 on success (sync OR fallback apply), nonzero on total failure.
nft_ipc_sync_or_apply() {
    local module="${1:-nftban}"
    local fallback_file="${2:-}"

    # This helper's contract is to APPLY the caller's state, so a coalesced
    # request is not an acceptable outcome here: feeds/geoban/trust each write a
    # durable source and then need THAT state committed. Re-issue once with
    # force=1, which performs the work rather than waiting for it — this is not a
    # sleep or a settle, and the debounce still protects any caller that invokes
    # nft_ipc_sync directly and does not require immediate proof.
    local _sync_rc=0
    nft_ipc_sync || _sync_rc=$?
    if [[ "$_sync_rc" -eq 0 ]]; then
        return 0
    fi
    if [[ "$_sync_rc" -eq "${NFTBAN_IPC_SYNC_COALESCED}" ]]; then
        if nft_ipc_sync 1; then
            return 0
        fi
    fi

    # v1.235 P1S-A: the daemon REFUSES an additive element-add into an enforcement
    # (drop) set through apply_ruleset (no never-ban check is possible there), so for
    # feeds/geoban the fallback below fails by design; deletes and whitelist adds are
    # still accepted. Either way the full sync stays OWED (pending marker set by
    # nft_ipc_sync) and the maintenance cycle re-requests it every 15 min.
    echo "[WARN] ${module}: full sync IPC failed; the sync is OWED (maintenance retries it within 15 min); trying the legacy apply (refused for enforcement-set adds)" >&2
    logger -t nftban "[WARN] ${module}: full sync IPC failed; sync owed; legacy apply attempted" 2>/dev/null || true

    if [[ -n "$fallback_file" && -f "$fallback_file" ]]; then
        local _ap_rc=0
        nft_ipc_apply_ruleset "$fallback_file" || _ap_rc=$?
        [[ $_ap_rc -eq 0 ]] || echo "[ERROR] ${module}: NOT applied now (sync failed, legacy apply refused/failed rc=${_ap_rc}); the existing kernel state is unchanged and the owed sync will apply the stored source" >&2
        return $_ap_rc
    fi
    return 1
}

# Check if IP is banned
# Usage: nft_ipc_check <ip>
# Returns: 0 if banned, 1 if not banned
nft_ipc_check() {
    local ip="$1"

    [[ -z "$ip" ]] && { echo "ERROR: IP required" >&2; return 1; }

    local response
    response=$(nft_ipc_request "check" "$(jq -nc --arg ip "$ip" '{ip: $ip}')")

    if nft_ipc_success "$response"; then
        if [[ "$response" == *'"banned":true'* ]]; then
            return 0
        else
            return 1
        fi
    else
        echo "ERROR: $(nft_ipc_error "$response")" >&2
        return 2
    fi
}

# Whitelist membership through the daemon's read-only `check` method (v1.241 row 1006: a non-root
# operator cannot run nft). Prints "present", "absent" or "unknown: <reason>"; UNKNOWN is never
# ABSENT. Usage: state=$(nft_ipc_whitelist_state <ip>)
nft_ipc_whitelist_state() {
    local ip="$1" response reason
    response=$(nft_ipc_request "check" "$(jq -nc --arg ip "$ip" '{ip: $ip, whitelist: true}')" 2>/dev/null)
    if ! nft_ipc_success "$response"; then
        reason=$(nft_ipc_error "$response" 2>/dev/null)
        echo "unknown: ${reason:-no answer from nftband}"
        return 0
    fi
    jq -r 'if (.data.whitelist_error // "") != "" then "unknown: " + .data.whitelist_error
           elif .data.whitelisted == true then "present"
           elif .data.whitelisted == false then "absent"
           else "unknown: nftband did not report whitelist membership (a daemon older than v1.241?)" end' \
        <<<"$response" 2>/dev/null || echo "unknown: unreadable reply"
}

# Get daemon status
# Usage: status=$(nft_ipc_status)
nft_ipc_status() {
    nft_ipc_request "status"
}

# =============================================================================
# CONFIG RELOAD (v1.13.12)
# =============================================================================

# Request config reload from daemon
# Returns: JSON with {success, data: {reloaded, config_hash, reloaded_at}}
# Usage: response=$(nft_ipc_reload)
nft_ipc_reload() {
    nft_ipc_request "reload" "{}"
}

# Get config hash from daemon status
# Returns: config hash string or empty if not available
# Usage: hash=$(nft_ipc_config_hash)
nft_ipc_config_hash() {
    local response
    response=$(nft_ipc_status 2>/dev/null) || return 1
    echo "$response" | jq -r '.data.config_hash // empty' 2>/dev/null
}

# Check if daemon supports config reload (has config_hash in status)
# Returns: 0 if supports, 1 if not
# Usage: if nft_ipc_supports_reload; then ...
nft_ipc_supports_reload() {
    local hash
    hash=$(nft_ipc_config_hash 2>/dev/null)
    [[ -n "$hash" ]]
}

# =============================================================================
# EMERGENCY MODE FALLBACK
# =============================================================================
# These functions are ONLY for disaster recovery when daemon is unavailable.
# Normal operation MUST use IPC functions above.

_nft_emergency_warning() {
    echo "WARNING: EMERGENCY MODE - Direct nft access (daemon unavailable)" >&2
    logger -t nftban "EMERGENCY MODE: Direct nft call - daemon unavailable"
}

# Emergency ban - direct nft call
# ONLY USE WHEN DAEMON IS UNAVAILABLE
nft_emergency_ban() {
    [[ "$NFTBAN_EMERGENCY_MODE" != "1" ]] && {
        echo "ERROR: Emergency mode not enabled. Set NFTBAN_EMERGENCY_MODE=1" >&2
        return 1
    }

    local ip="$1"
    local timeout="${2-0}"
    _nft_ipc_timeout_ok "$timeout" || return 1

    # v1.19.27 SECURITY: Validate IP before constructing nft command (defense-in-depth)
    # Prevents command injection even if caller failed to validate
    if ! _nft_ipc_validate_ip "$ip"; then
        echo "ERROR: Invalid IP address format: $ip" >&2
        return 1
    fi

    _nft_emergency_warning

    # Determine IP version
    if [[ "$ip" == *:* ]]; then
        local table="ip6 nftban"
        local set="blacklist_ipv6"
    else
        local table="ip nftban"
        local set="blacklist_ipv4"
    fi

    local element
    if [[ "$timeout" -gt 0 ]]; then
        element="{ $ip timeout ${timeout}s }"
    else
        element="{ $ip }"
    fi

    # C7 fix: $table contains space (e.g. "ip nftban"), must not be quoted as single arg
    # $table must word-split into "ip nftban" for nft syntax
    # shellcheck disable=SC2086
    nftban_nft_write add element $table "$set" "$element"
}

# Emergency unban - direct nft call
# v1.18.0: Tries all ban sets (blacklist, auto, manual) to find the IP
nft_emergency_unban() {
    [[ "$NFTBAN_EMERGENCY_MODE" != "1" ]] && {
        echo "ERROR: Emergency mode not enabled. Set NFTBAN_EMERGENCY_MODE=1" >&2
        return 1
    }

    local ip="$1"

    # v1.19.27 SECURITY: Validate IP before constructing nft command (defense-in-depth)
    if ! _nft_ipc_validate_ip "$ip"; then
        echo "ERROR: Invalid IP address format: $ip" >&2
        return 1
    fi

    _nft_emergency_warning

    local removed=0

    # v2.1: All bans are in unified blacklist set (no separate auto/manual sets)
    if [[ "$ip" == *:* ]]; then
        # IPv6 - unified blacklist
        nftban_nft_write delete element ip6 nftban blacklist_ipv6 "{ $ip }" 2>/dev/null && ((removed++)) || true
    else
        # IPv4 - unified blacklist
        nftban_nft_write delete element ip nftban blacklist_ipv4 "{ $ip }" 2>/dev/null && ((removed++)) || true
    fi

    [[ $removed -gt 0 ]] && return 0 || return 1
}

# =============================================================================
# SMART WRAPPER - Auto-fallback to emergency mode
# =============================================================================

# Smart ban - tries IPC first, falls back to emergency mode if enabled
# Usage: nft_smart_ban <ip> [timeout] [reason] [source]
nft_smart_ban() {
    if nft_ipc_is_daemon_running; then
        nft_ipc_ban "$@"
    elif [[ "$NFTBAN_EMERGENCY_MODE" == "1" ]]; then
        nft_emergency_ban "$1" "${2-0}"
    else
        echo "ERROR: Daemon not running and emergency mode not enabled" >&2
        echo "Start daemon: $(nftban_daemon_start_hint 2>/dev/null || echo 'systemctl start nftband')" >&2
        echo "Or enable emergency mode: export NFTBAN_EMERGENCY_MODE=1" >&2
        return 1
    fi
}

# Smart unban - tries IPC first, falls back to emergency mode if enabled
nft_smart_unban() {
    if nft_ipc_is_daemon_running; then
        nft_ipc_unban "$@"
    elif [[ "$NFTBAN_EMERGENCY_MODE" == "1" ]]; then
        nft_emergency_unban "$1"
    else
        echo "ERROR: Daemon not running and emergency mode not enabled" >&2
        return 1
    fi
}

# =============================================================================
# v1.1 ASYNC IPC FUNCTIONS (Source-Aware)
# =============================================================================

# Replace entire set with elements from file (async, for feeds/geoban)
# Usage: nft_ipc_replace_set <set_name> <elements_file> [source]
# Note: Daemon reads file directly (file-based protocol for large payloads)
nft_ipc_replace_set() {
    local set_name="$1"
    local elements_file="$2"
    local source="${3:-unknown}"

    # Validate file exists
    if [[ ! -f "$elements_file" ]]; then
        _nft_ipc_json_error "file not found"
        return 1
    fi

    # Send file path (daemon reads directly)
    local params
    params=$(jq -nc \
        --arg set "$set_name" \
        --arg file "$elements_file" \
        --arg source "$source" \
        '{set: $set, file: $file, source: $source, delete_file: true}')

    nft_ipc_request "replace_set" "$params"
}

# Flush all elements from a source (async)
# Usage: nft_ipc_flush_source <source>
nft_ipc_flush_source() {
    local source="$1"

    [[ -z "$source" ]] && { echo "ERROR: source required" >&2; return 1; }

    local params
    params=$(jq -nc --arg source "$source" '{source: $source}')

    nft_ipc_request "flush_source" "$params"
}

# Unban from specific source's sets
# Usage: nft_ipc_unban_source <ip> <source>
nft_ipc_unban_source() {
    local ip="$1"
    local source="$2"

    [[ -z "$ip" ]] && { echo "ERROR: IP required" >&2; return 1; }
    [[ -z "$source" ]] && { echo "ERROR: source required" >&2; return 1; }

    local params
    params=$(jq -nc --arg ip "$ip" --arg source "$source" '{ip: $ip, source: $source}')

    nft_ipc_request "unban" "$params"
}

# Unban from ALL sets where IP exists (async)
# Usage: nft_ipc_unban_any <ip>
nft_ipc_unban_any() {
    local ip="$1"

    [[ -z "$ip" ]] && { echo "ERROR: IP required" >&2; return 1; }

    local params
    params=$(jq -nc --arg ip "$ip" '{ip: $ip, any: true}')

    nft_ipc_request "unban" "$params"
}

# Get queue status (sync)
# Usage: nft_ipc_queue_status
nft_ipc_queue_status() {
    nft_ipc_request "status" "{}"
}

# v1.235 B1: nft_ipc_load_ports removed. The daemon's load_ports method is retired
# (it flushed every port set and reloaded ports.d without an SSH floor); port sets
# are rendered by `nftban firewall rebuild`. Nothing in the product called it.

# =============================================================================
# EXPORTS
# =============================================================================

export NFTBAN_DAEMON_SOCKET
export NFTBAN_IPC_TIMEOUT
export NFTBAN_EMERGENCY_MODE
# v1.213.0 SET_APPLY_SINGLE_WRITER coalescing/retry knobs
export NFTBAN_SYNC_DEBOUNCE_SECONDS NFTBAN_IPC_SYNC_COALESCED
export NFTBAN_SYNC_RETRIES
export NFTBAN_SYNC_RETRY_DELAY

export -f nft_ipc_is_daemon_running
export -f nft_ipc_request
export -f nft_ipc_success
export -f nft_ipc_error
export -f _nft_ipc_timeout_ok
export -f nft_ipc_ban
export -f nft_ipc_unban
export -f nft_ipc_add_element
export -f nft_ipc_delete_element
export -f nft_ipc_flush_set
export -f nft_ipc_apply_ruleset
# v1.213.0 SET_APPLY_SINGLE_WRITER (Design A): full-sync trigger + sync-or-apply
export -f _nft_ipc_sync_marker
export -f nft_ipc_sync
export -f nft_ipc_sync_or_apply
export -f nft_ipc_check
export -f nft_ipc_status
export -f nft_smart_ban
export -f nft_smart_unban

# v1.1 async functions
export -f nft_ipc_replace_set
export -f nft_ipc_flush_source
export -f nft_ipc_unban_source
export -f nft_ipc_unban_any
export -f nft_ipc_queue_status

# v1.13.12 config reload
export -f nft_ipc_reload
export -f nft_ipc_config_hash
export -f nft_ipc_supports_reload

# v1.15.0 port management

# Add port(s) atomically to nftables
# Usage: nft_ipc_add_port PORT PROTOCOL DIRECTION
#   PORT: port number (1-65535)
#   PROTOCOL: tcp, udp, or both
#   DIRECTION: in, out, or both
nft_ipc_add_port() {
    local port="${1:-}"
    local protocol="${2:-tcp}"
    local direction="${3:-in}"

    [[ -z "$port" ]] && return 1

    local json
    json=$(printf '{"port":%d,"protocol":"%s","direction":"%s"}' "$port" "$protocol" "$direction")

    local response
    response=$(nft_ipc_request "add_port_element" "$json")
    nft_ipc_success "$response" && return 0
    # shellcheck disable=SC2034  # read by cmd_port.sh: which set and family were not changed
    NFT_IPC_PORT_ERROR="$(nft_ipc_error "$response")"
    return 1
}

# Delete port(s) atomically from nftables
# Usage: nft_ipc_delete_port PORT PROTOCOL DIRECTION
nft_ipc_delete_port() {
    local port="${1:-}"
    local protocol="${2:-tcp}"
    local direction="${3:-in}"

    [[ -z "$port" ]] && return 1

    local json
    json=$(printf '{"port":%d,"protocol":"%s","direction":"%s"}' "$port" "$protocol" "$direction")

    local response
    response=$(nft_ipc_request "delete_port_element" "$json")
    nft_ipc_success "$response" && return 0
    # shellcheck disable=SC2034  # read by cmd_port.sh: which set and family were not changed
    NFT_IPC_PORT_ERROR="$(nft_ipc_error "$response")"
    return 1
}

export -f nft_ipc_add_port
export -f nft_ipc_delete_port

# =============================================================================
# v1.19.0: IPC-OR-EMERGENCY GATE (R20 + Task 23)
# =============================================================================
# Returns: 0=IPC available, 1=emergency direct, 2=error (no daemon, no gate)
# Called by cmd_whitelist.sh and cmd_flush.sh before any nft operations

nftban_ipc_check_or_emergency() {
    # v1.238 (owner 2026-11-24, audit KERNEL_WRITER_AUDIT_d016f838 V3): the marker lives in the
    # root-written /run/nftban-writers (build/fhs-spec.yaml, tmpfiles.d: d 2710 root nftban), so the
    # nftban service account controls no part of the path. The old /run/nftban/.emergency_unlock
    # (service-owned directory) no longer enables anything.
    local gate_dir="/run/nftban-writers"
    local emergency_gate="$gate_dir/.emergency_unlock"
    local legacy_gate="/run/nftban/.emergency_unlock"
    local dir_st gate_st

    # 1. Check if daemon is running (preferred path)
    # v1.241 row 1006: a daemon that ANSWERS with a role refusal is running; say that it refused
    # this caller (never "not running"), and never fall back to the emergency path for it.
    if nft_ipc_is_daemon_running; then
        return 0
    fi
    local _ping=""
    if [[ -S "${NFTBAN_DAEMON_SOCKET:-}" ]]; then
        _ping=$(nft_ipc_request "ping" 2>/dev/null) || true
        if [[ "$_ping" == *"is not permitted for role"* ]]; then
            local _why="${_ping#*\"error\":\"}"
            _why="${_why%%\"*}"
            echo "ERROR: refused by the nftband daemon (role): ${_why}" >&2
            return 2
        fi
    fi

    if [[ -e "$legacy_gate" || -L "$legacy_gate" ]]; then
        echo "WARNING: $legacy_gate is ignored since v1.238 (use $emergency_gate, created by root)" >&2
    fi

    # 2. Emergency marker. Decided ONCE from one lstat of each object (stat without -L does not
    #    follow symlinks): the directory must be a real directory owned by root, either root:root
    #    0700 or (fhs-spec v1.240) root:nftban 2710 (setgid, group search only, no write), the marker a
    #    regular file owned by root. Only root can change the contents of such a directory, so
    #    what was observed is what root authorised; nothing re-tests the path afterwards.
    # LC_ALL=C: %F is localised ("regular file" differs under e.g. el_GR), the comparison below is not.
    dir_st=$(LC_ALL=C stat -c '%u:%G:%a:%F' -- "$gate_dir" 2>/dev/null) || dir_st=""
    gate_st=$(LC_ALL=C stat -c '%u:%F' -- "$emergency_gate" 2>/dev/null) || gate_st=""
    if [[ -n "$gate_st" ]]; then
        if [[ "$dir_st" == "0:root:700:directory" || "$dir_st" == "0:nftban:2710:directory" ]] \
           && [[ "$gate_st" == "0:regular file" || "$gate_st" == "0:regular empty file" ]]; then
            echo "WARNING: Daemon not running. Using emergency direct access." >&2
            logger -t nftban "EMERGENCY GATE: Direct nft access via $emergency_gate"
            export NFTBAN_EMERGENCY_MODE=1
            return 1
        fi
        echo "WARNING: ignoring $emergency_gate (dir '$dir_st', marker '$gate_st'): needs a root:root 0700 or root:nftban 2710 directory and a regular root-owned file" >&2
        logger -t nftban "EMERGENCY GATE IGNORED: $emergency_gate dir=$dir_st marker=$gate_st" 2>/dev/null || true
    fi

    # 3. No daemon, no valid emergency gate — fail
    echo "ERROR: nftband daemon is not running. Start with: $(nftban_daemon_start_hint 2>/dev/null || echo 'systemctl start nftband')" >&2
    echo "       For emergency access (as root): touch $emergency_gate   (remove it after recovery: rm $emergency_gate)" >&2
    return 2
}

# v1.19.0 emergency gate (exported after definition)
export -f nftban_ipc_check_or_emergency

# nftban_whitelist_line_is_ownership_only <file-basename> <line> [<previous line>]
# v1.238.2 (SEC-WHITELIST-SELF-ADDRESSES-INCLUDE-DOCKER-BRIDGE-AND-LINK-LOCAL-INPUT-ACCEPT): NFTBan
# records the host's own addresses for SELF-BAN PROTECTION. Ownership alone grants NO kernel
# whitelist accept. Returns 0 for a line NFTBan wrote only because the host owns the address:
#   - 00-system-ip.conf (default-route source address, bare lines);
#   - 00-system.conf with an ownership comment, or a bare line right after maintenance's
#     "# Auto-added by maintenance:" / "# Auto-added IPv6 by maintenance:";
#   - 99-manual.conf: only the source-install seed's exact "# Interface <if> IP (auto-detected)" (v1.241).
# Anything else (operator, session, localhost, whitelistme, unknown origin) returns 1.
# The Go twin is ownershipOnlyLine (internal/whitelist/loader.go); both MUST classify the same lines.
nftban_whitelist_line_is_ownership_only() {
    local base="${1:-}" line="${2:-}" prev="${3:-}"
    case "$base" in
        00-system-ip.conf) return 0 ;;
        99-manual.conf)
            # v1.241 (owner GO 2026-12-20): only the source-install seed's exact comment
            # "# Interface <if> IP (auto-detected)" (Go twin: seedInterfaceComment). Operator lines
            # stay trusted. A trusted seed line let a WAN packet spoofing the host's IPv6 (or a
            # Docker bridge IPv6 gateway) through INPUT before every ban, limit and port rule.
            [[ "$line" == *"#"* ]] || return 1
            local _c="#${line#*#}" _re='^#[ 	]*Interface [^[:space:]#]{1,15} IP \(auto-detected\)[ 	]*$'
            _c="${_c%$'\r'}"
            [[ "$_c" =~ $_re ]]
            return ;;
        00-system.conf) ;;
        *) return 1 ;;
    esac
    if [[ "$line" != *"#"* ]]; then
        prev="${prev#"${prev%%[![:space:]]*}"}"
        [[ "$prev" == "# Auto-added by maintenance:"* || "$prev" == "# Auto-added IPv6 by maintenance:"* ]]
        return
    fi
    case "#${line#*#}" in
        *"Server interface (auto-detected)"*|*"Server public IPv4 (auto-detected)"*|\
        *"Server public IPv6 (auto-detected)"*|*"Server IPv4 (auto-detected)"*|*"Server IPv6 (auto-detected)"*)
            return 0 ;;
    esac
    return 1
}
export -f nftban_whitelist_line_is_ownership_only

# =============================================================================
# STANDALONE EXECUTION (for testing)
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        ping)
            if nft_ipc_is_daemon_running; then
                echo "Daemon is running"
                exit 0
            else
                echo "Daemon is NOT running"
                exit 1
            fi
            ;;
        status)
            nft_ipc_status
            ;;
        ban)
            nft_ipc_ban "${2:-}" "${3-0}" "${4:-}" "${5:-cli}"
            ;;
        unban)
            nft_ipc_unban "${2:-}"
            ;;
        *)
            echo "Usage: $0 {ping|status|ban <ip> [timeout] [reason] [source]|unban <ip>}"
            exit 1
            ;;
    esac
fi
