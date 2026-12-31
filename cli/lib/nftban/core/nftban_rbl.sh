#!/usr/bin/env bash
# =============================================================================
# NFTBan - RBL Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Real-time Blackhole List (RBL) checking core logic
#
# meta:name="nftban_rbl"
# meta:type="core"
# meta:header="RBL Core Logic"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="RBL checking against 40+ DNS blackhole lists"
# meta:input="IP addresses, RBL configuration"
# meta:output="Blacklist status, cached results, alerts"
# meta:depends="bash>=4.0, dig, host"
# meta:created_date="2025-12-31"
# meta:updated_date="2026-01-13"
#
# meta:inventory.files=""
# meta:inventory.binaries="dig, host, mail"
# meta:inventory.env_vars="NFTBAN_RBL_ENABLED, NFTBAN_RBL_TIMEOUT, NFTBAN_RBL_PARALLEL_JOBS"
# meta:inventory.config_files="/etc/nftban/conf.d/rbl/main.conf, /etc/nftban/conf.d/rbl/rbls.conf, /etc/nftban/conf.d/rbl/watchlist.conf"
# meta:inventory.systemd_units="nftban-rbl-check.timer"
# meta:inventory.network="DNS queries (port 53/udp)"
# meta:inventory.privileges="none"
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

# Strict mode
set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_RBL_CORE_LOADED:-}" ]] && return 0
readonly NFTBAN_RBL_CORE_LOADED=1

# =============================================================================
# LOAD SHARED LIBRARIES
# =============================================================================

# Determine library path
_NFTBAN_RBL_LIB_DIR="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"

# v1.220.0: shared host-address inventory authority (DISCOVER ONCE / CLASSIFY ONCE /
# PROJECT PER CONSUMER). RBL self-IP discovery + public classification route through
# this; RBL never re-implements `ip … addr show` self-IP discovery.
if [[ -f "${_NFTBAN_RBL_LIB_DIR}/core/nftban_hostaddr.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_RBL_LIB_DIR}/core/nftban_hostaddr.sh" || return 1
fi

# v1.220.x (OPEN_SCOPE_RBL_PROVIDER_REGISTRY slice 1): additive typed-provider
# registry substrate. Functions-only, no side effects; the live check path is
# UNCHANGED — nftban_rbl_load_providers stays authoritative (rbls.conf). The
# registry projects/validates typed records for later slices; sourcing it does
# not alter provider membership, order, or count.
if [[ -f "${_NFTBAN_RBL_LIB_DIR}/core/nftban_rbl_registry.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_RBL_LIB_DIR}/core/nftban_rbl_registry.sh" || return 1
fi

# Load timestamp library (for nftban_timestamp, nftban_timestamp_unix)
if [[ -f "${_NFTBAN_RBL_LIB_DIR}/lib/nftban_timestamp.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_RBL_LIB_DIR}/lib/nftban_timestamp.sh" || return 1
fi

# Load file utilities library (for nftban_file_age, nftban_file_mtime, nftban_file_is_stale)
if [[ -f "${_NFTBAN_RBL_LIB_DIR}/lib/nftban_file_utils.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_RBL_LIB_DIR}/lib/nftban_file_utils.sh" || return 1
fi

# Load alert throttle library (for nftban_should_alert)
if [[ -f "${_NFTBAN_RBL_LIB_DIR}/lib/nftban_alert_throttle.sh" ]]; then
    # shellcheck source=/dev/null
    source "${_NFTBAN_RBL_LIB_DIR}/lib/nftban_alert_throttle.sh" || return 1
fi

# Load configuration
[[ -z "${NFTBAN_CONFIG_DIR:-}" ]] && readonly NFTBAN_CONFIG_DIR="/etc/nftban"
[[ -z "${NFTBAN_LOG_DIR:-}" ]] && readonly NFTBAN_LOG_DIR="/var/log/nftban"

# Load RBL configuration (package defaults)
if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/rbl/main.conf" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_CONFIG_DIR}/conf.d/rbl/main.conf" || true
fi

# Load user overrides (takes precedence over defaults)
if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/rbl/main.conf.local" ]]; then
    # shellcheck source=/dev/null
    # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
    declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
    _source_local "${NFTBAN_CONFIG_DIR}/conf.d/rbl/main.conf.local"
fi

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

# Set defaults if not configured
: "${NFTBAN_RBL_ENABLED:=NO}"
: "${NFTBAN_RBL_TIMEOUT:=4}"
: "${NFTBAN_RBL_CACHE_TTL:=24}"
: "${NFTBAN_RBL_AUTO_DISCOVER_IPS:=YES}"
: "${NFTBAN_RBL_CHECK_IPV6:=YES}"
: "${NFTBAN_RBL_CACHE_DIR:=${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}"
: "${NFTBAN_RBL_PROVIDERS_FILE:=${NFTBAN_CONFIG_DIR}/conf.d/rbl/rbls.conf}"
: "${NFTBAN_RBL_CUSTOM_FILE:=${NFTBAN_CONFIG_DIR}/conf.d/rbl/custom.conf}"
: "${NFTBAN_RBL_WATCHLIST_FILE:=${NFTBAN_CONFIG_DIR}/conf.d/rbl/watchlist.conf}"
: "${NFTBAN_RBL_ALERT_ON_NEW_LISTING:=YES}"
: "${NFTBAN_RBL_PARALLEL_JOBS:=10}"

# =============================================================================
# LOGGING (P1.4 — dedicated RBL log file, v1.29.0)
# =============================================================================

: "${NFTBAN_RBL_LOG_FILE:=${NFTBAN_LOG_DIR}/rbl.log}"

nftban_rbl_log() {
    # Write structured entry to dedicated RBL log file
    # Args: $1 = level (INFO|WARN|ERROR)
    #       $2 = message
    local level="${1:-INFO}"
    local message="$2"
    local timestamp
    timestamp=$(date -Iseconds 2>/dev/null || date)

    # Ensure log directory exists
    local log_dir
    log_dir=$(dirname "$NFTBAN_RBL_LOG_FILE")
    [[ -d "$log_dir" ]] || mkdir -p "$log_dir" 2>/dev/null || true

    printf '%s [%s] %s\n' "$timestamp" "$level" "$message" >> "$NFTBAN_RBL_LOG_FILE" 2>/dev/null || true
}

# =============================================================================
# IP DISCOVERY FUNCTIONS
# =============================================================================

nftban_rbl_get_public_ips() {
    # Auto-discover public routable self IPs (IPv4 + IPv6) for RBL self-monitoring.
    # v1.220.0: single source of truth — the host-address inventory authority's RBL
    # projection (public + preferred + up-interface, full addresses, deduped). No
    # inline `ip … addr show` here. IPv6 gate honored: drop v6 records when disabled.
    # Output: one full address per line.
    if [[ "${NFTBAN_RBL_CHECK_IPV6:-YES}" == "YES" ]]; then
        nftban_hostaddr_project_rbl
    else
        # IPv4 only: exclude any address containing ':'
        nftban_hostaddr_project_rbl | grep -v ':'
    fi
}

nftban_rbl_get_critical_ips() {
    # Get operator-configured critical IPs. v1.220.0: IPv6-SAFE parsing.
    #   Canonical (new):  NFTBAN_RBL_CRITICAL_IPS="2a01:...::1|mail,203.0.113.5|web"
    #   Legacy (v4-only): NFTBAN_RBL_CRITICAL_IPS="1.2.3.4:mail,5.6.7.8:web"
    # Output: "<ip>\t<tag>" (one per line; tag may be empty). NEVER splits an IPv6
    # address at a colon. Legacy IPv4 "ip:tag" is still read (with a one-time warn);
    # malformed entries are passed through as a bare IP (not silently reinterpreted).
    if [[ -z "${NFTBAN_RBL_CRITICAL_IPS:-}" ]]; then
        return 0
    fi

    local _legacy_seen=0 entry ip tag
    # nosemgrep: bash.lang.security.ifs-tampering.ifs-tampering
    local IFS=','
    for entry in ${NFTBAN_RBL_CRITICAL_IPS}; do
        # trim surrounding whitespace
        entry="${entry#"${entry%%[![:space:]]*}"}"
        entry="${entry%"${entry##*[![:space:]]}"}"
        [[ -z "$entry" ]] && continue
        if [[ "$entry" == *"|"* ]]; then
            # New IPv6-safe format: ip|tag (ip may be IPv6 with colons)
            ip="${entry%%|*}"
            tag="${entry#*|}"
        elif [[ "$entry" == *:*:* ]]; then
            # Two or more colons → an IPv6 address with NO tag. Do NOT split.
            ip="$entry"; tag=""
        elif [[ "$entry" == *:* ]]; then
            # Exactly one colon: legacy IPv4 "ip:tag".
            ip="${entry%%:*}"; tag="${entry#*:}"
            _legacy_seen=1
        else
            ip="$entry"; tag=""
        fi
        printf '%s\t%s\n' "$ip" "$tag"
    done

    if [[ $_legacy_seen -eq 1 ]]; then
        nftban_rbl_log "WARN" "NFTBAN_RBL_CRITICAL_IPS uses the legacy IPv4 'ip:tag' format; migrate to the IPv6-safe 'ip|tag' format (colon-tag cannot hold an IPv6 address)." 2>/dev/null || true
    fi
}

nftban_rbl_is_public_ip() {
    # Check if IP is public routable (not private/loopback/special).
    # v1.220.0: CLASSIFY ONCE — delegate to the host-address inventory authority so
    # RBL and every other consumer share identical scope classification (fixes the
    # legacy ULA fc00::/7 gap + adds CGNAT/doc/multicast/reserved).
    # Args: $1 = IP address (IPv4 or IPv6). Return: 0 if public, 1 otherwise.
    nftban_hostaddr_is_public "$1"
}

nftban_rbl_reverse_ip() {
    # Reverse IP address for DNS lookup
    # Args: $1 = IP address (IPv4 or IPv6)
    # Output: Reversed IP for RBL query

    local ip="$1"

    # Detect IPv4 vs IPv6
    if [[ "$ip" =~ : ]]; then
        # v1.19.0: Full IPv6 nibble-format reverse (R23)
        # Example: 2001:db8::1 -> 1.0.0.0...8.b.d.0.1.0.0.2
        # First expand to full 32-char hex form
        # v1.150 (16.6): initialize so the no-python3 path doesn't trip `set -u`
        # (the `if command -v python3` block below is skipped when absent, which
        # used to leave `expanded` unbound for the `[[ -n "$expanded" ]]` test).
        local expanded=""
        if command -v python3 &>/dev/null; then
            expanded=$(python3 -c "
import ipaddress
try:
    addr = ipaddress.ip_address('$ip')
    full = addr.exploded.replace(':','')
    print('.'.join(reversed(full)))
except:
    print('')
" 2>/dev/null) || expanded=""
        fi

        if [[ -n "$expanded" ]]; then
            echo "$expanded"
        else
            # No python3 — cannot reverse IPv6, return empty to skip
            echo ""
        fi
    else
        # IPv4: Simple octet reversal
        echo "$ip" | awk -F. '{print $4"."$3"."$2"."$1}'
    fi
}

# =============================================================================
# WATCHLIST FUNCTIONS
# =============================================================================

nftban_rbl_watchlist_get() {
    # Get all watchlist entries
    # Output: IP|description|tags|notify_email (one per line)

    local watchlist_file="${NFTBAN_RBL_WATCHLIST_FILE}"

    if [[ ! -f "$watchlist_file" ]]; then
        return 0
    fi

    # Read entries, skip comments and empty lines.
    # v1.220.3 (BUG-RBL-WATCHLIST-EMPTY-GREP): the trailing `grep '|'` returns 1
    # when the watchlist has no data rows, which tripped the ERR trap and printed
    # a spurious "Script failed" before the real "(No IPs in watchlist)" message.
    # An empty watchlist is not an error — no match must yield no output, rc 0.
    grep -v '^#' "$watchlist_file" 2>/dev/null | grep -v '^$' | grep '|' || true
}

nftban_rbl_watchlist_add() {
    # Add IP to watchlist
    # Args: $1 = IP address
    #       $2 = description (optional)
    #       $3 = tags (optional, comma-separated)
    #       $4 = notify_email (optional)

    local ip="$1"
    local description="${2:-}"
    local tags="${3:-}"
    local notify_email="${4:-}"
    local watchlist_file="${NFTBAN_RBL_WATCHLIST_FILE}"

    # Validate IP format
    if ! [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && \
       ! [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
        echo "Error: Invalid IP address format: $ip" >&2
        return 1
    fi

    # One entry is one line with fields between | characters.
    if [[ "$description$tags$notify_email" == *[[:cntrl:]]* || "$tags$notify_email" == *\|* ]]; then
        echo "Error: The description, tags and email cannot have a line break, tags and email no | character. Nothing was changed." >&2
        return 1
    fi

    # Check if already exists
    if grep -q "^${ip}|" "$watchlist_file" 2>/dev/null; then
        echo "Error: IP $ip already in watchlist" >&2
        return 1
    fi

    # Sanitize description (remove pipes)
    description="${description//|/-}"

    # Add entry
    echo "${ip}|${description}|${tags}|${notify_email}" >> "$watchlist_file"

    echo "Added to watchlist: $ip"
    [[ -n "$description" ]] && echo "  Description: $description"
    [[ -n "$tags" ]] && echo "  Tags: $tags"
    return 0
}

nftban_rbl_watchlist_remove() {
    # Remove IP from watchlist
    # Args: $1 = IP address

    local ip="$1"
    local watchlist_file="${NFTBAN_RBL_WATCHLIST_FILE}"

    if [[ ! -f "$watchlist_file" ]]; then
        echo "Error: Watchlist file not found" >&2
        return 1
    fi

    # Atomic check + remove: filter out entry, compare line counts to detect if it existed
    local _before _after
    _before=$(wc -l < "$watchlist_file" 2>/dev/null || echo 0)
    grep -v "^${ip}|" "$watchlist_file" > "${watchlist_file}.tmp" 2>/dev/null || true
    _after=$(wc -l < "${watchlist_file}.tmp" 2>/dev/null || echo 0)
    if [[ "$_before" -eq "$_after" ]]; then
        rm -f "${watchlist_file}.tmp"
        echo "Error: IP $ip not found in watchlist" >&2
        return 1
    fi
    mv -f "${watchlist_file}.tmp" "$watchlist_file"

    echo "Removed from watchlist: $ip"
    return 0
}

nftban_rbl_watchlist_list() {
    # List all watchlist entries in formatted output
    # Args: $1 = format (text|json)

    local format="${1:-text}"
    local count=0

    if [[ "$format" == "json" ]]; then
        echo "["
        local first=1
        while IFS='|' read -r ip description tags notify_email; do
            [[ -z "$ip" ]] && continue
            [[ $first -eq 0 ]] && echo ","
            echo "  {"
            echo "    \"ip\": \"$ip\","
            echo "    \"description\": \"${description:-}\","
            echo "    \"tags\": \"${tags:-}\","
            echo "    \"notify_email\": \"${notify_email:-}\""
            echo -n "  }"
            first=0
            # v1.19.20 FIX
            ((count++)) || true
        done < <(nftban_rbl_watchlist_get)
        echo ""
        echo "]"
    else
        echo "RBL Watchlist"
        echo "─────────────────────────────────────────────────────────"

        while IFS='|' read -r ip description tags notify_email; do
            [[ -z "$ip" ]] && continue
            # v1.19.20 FIX
            ((count++)) || true
            printf "%d. %-18s" "$count" "$ip"
            [[ -n "$description" ]] && printf "  %s" "$description"
            echo ""
            [[ -n "$tags" ]] && echo "   Tags: $tags"
            [[ -n "$notify_email" ]] && echo "   Notify: $notify_email"
        done < <(nftban_rbl_watchlist_get)

        if [[ $count -eq 0 ]]; then
            echo "(No IPs in watchlist)"
            echo ""
            echo "Add IPs with: nftban rbl watchlist add <IP> [description]"
        fi

        echo "─────────────────────────────────────────────────────────"
        echo "Total: $count watched IP(s)"
    fi
}

# =============================================================================
# PARALLEL DNS FUNCTIONS
# =============================================================================

# =============================================================================
# v1.220.1: NON-PUBLIC ADDRESS ADMISSION (classify once; RBL is public-only)
# =============================================================================
# RBL/DNSBL reputation applies ONLY to public routable addresses. Every RBL
# candidate source (self-interface, hostname, critical/configured, manual --ip,
# watchlist, cache) MUST pass this admission before it can reach a DNSBL query,
# the cache, or the listed/clean/degraded counts. Loopback/private/ULA/link-local/
# CGNAT/unspecified/multicast/documentation/reserved/invalid are rejected.

nftban_rbl_admit_candidate() {
    # Args: $1 = IP · $2 = quiet (1 = suppress the exclusion line)
    # Returns 0 if admissible (public); 1 if rejected. On reject: renders an explicit
    # exclusion reason (unless quiet) and purges any stale cache entry.
    local ip="$1" quiet="${2:-0}"
    if declare -F nftban_hostaddr_is_public >/dev/null 2>&1; then
        nftban_hostaddr_is_public "$ip" && return 0
    else
        # Authority unavailable — fall back to the RBL classifier (defence in depth).
        nftban_rbl_is_public_ip "$ip" && return 0
    fi
    local _scope="non-public"
    declare -F nftban_hostaddr_scope >/dev/null 2>&1 && _scope="$(nftban_hostaddr_scope "$ip" 2>/dev/null || echo non-public)"
    [[ "$quiet" -eq 0 ]] && echo "  ⚠ excluded from RBL checks: ${ip} (${_scope}/non-public — external reputation N/A)"
    nftban_rbl_cache_purge "$ip" >/dev/null 2>&1 || true
    return 1
}

_nftban_rbl_emit_not_eligible() {
    # Emit a NON-public backstop result: never clean, never listed. Matches the
    # degraded regex so any legacy caller treats it as not-verified (not clean).
    local ip="$1" format="${2:-text}"
    if [[ "$format" == "json" ]]; then
        printf '{\n  "ip": %s,\n  "results": [],\n  "summary": { "listed": 0, "clean": 0, "timeout": 0, "degraded": 1, "not_eligible": 1, "reason": "non-public" }\n}\n' "$(_nftban_rbl_json_str "$ip")"
    else
        echo "🚫 NOT_ELIGIBLE (non-public — no external reputation): $ip"
        echo "─────────────────────────────────────────────────────────"
        echo "Summary:"
        echo "  Listed: 0"
        echo "  Clean: 0"
        echo "  Degraded total: 1 (non-public — not RBL-eligible)"
    fi
}

nftban_rbl_check_ip_parallel() {
    # Check single IP against all RBL providers using parallel DNS queries
    # Args: $1 = IP address
    #       $2 = output format (text|json)
    # Output: RBL check results (much faster than sequential)
    # Note: Uses subshell to scope EXIT trap — prevents collision with caller's traps

    local ip="$1"
    local format="${2:-text}"

    # v1.220.1 F-RBL-0 (defence in depth): never query a DNSBL for a non-public
    # address, whatever the caller. Admission sites exclude these upstream; this is
    # the last-resort choke point so no current/future caller can leak one through.
    if declare -F nftban_hostaddr_is_public >/dev/null 2>&1 && ! nftban_hostaddr_is_public "$ip"; then
        _nftban_rbl_emit_not_eligible "$ip" "$format"
        return 2
    fi

    # Run entire parallel block in subshell to scope the EXIT trap (P0.3 fix)
    (
        local reversed_ip
        local temp_dir
        local jobs="${NFTBAN_RBL_PARALLEL_JOBS:-10}"
        # Cap parallel jobs to prevent resource exhaustion (VULN-19, P1-5)
        # v1.33.0: Hard cap at 10 concurrent DNS lookups
        [[ "$jobs" -gt 10 ]] && jobs=10

        reversed_ip=$(nftban_rbl_reverse_ip "$ip")
        # v1.206 (TODO-1) IPv6 honesty: detect family + the operator-declared set of
        # IPv4-only RBL zones (space-separated domains in NFTBAN_RBL_IPV4_ONLY_ZONES).
        # For an IPv6 target: a zone with no IPv6 reputation must be SKIPPED, and an
        # un-reversible IPv6 (no python3) is UNSUPPORTED — NEVER a silent CLEAN.
        local _ip_family="ipv4"
        [[ "$ip" == *:* ]] && _ip_family="ipv6"
        local _ipv4_only_zones=" ${NFTBAN_RBL_IPV4_ONLY_ZONES:-} "
        temp_dir=$(nftban_mktemp_dir)
        # shellcheck disable=SC2064  # Intentional: expand $temp_dir NOW at set time (local var)
        trap "rm -rf '$temp_dir'" EXIT

        # Create list of RBL checks to run
        local rbl_list=()
        while IFS=: read -r rbl_domain rbl_url; do
            rbl_list+=("${rbl_domain}:${rbl_url}")
        done < <(nftban_rbl_effective_providers)

        # v1.150 (11.5): enforce the per-run query cap in the PARENT, before
        # fan-out. The per-query _NFTBAN_RBL_QUERY_COUNT increment lives inside
        # `( … ) &` background subshells, so it never propagates back here and
        # the cap never tripped on the parallel path. Bound the number of
        # providers dispatched to min(count, MAX_QUERIES_PER_RUN) when the cap
        # is set and > 0.
        local _max_queries="${NFTBAN_RBL_MAX_QUERIES_PER_RUN:-0}"
        if [[ "$_max_queries" =~ ^[0-9]+$ ]] && [[ "$_max_queries" -gt 0 ]] \
           && [[ "${#rbl_list[@]}" -gt "$_max_queries" ]]; then
            rbl_list=("${rbl_list[@]:0:$_max_queries}")
        fi

        # Run DNS lookups in parallel using background jobs
        local pids=()
        local job_count=0

        for rbl_entry in "${rbl_list[@]}"; do
            local rbl_domain="${rbl_entry%%:*}"
            local rbl_url="${rbl_entry#*:}"

            # Run lookup in background, write result to temp file
            (
                local result
                local txt_record=""
                # v1.206: IPv6 zone-support gating BEFORE any query — distinct
                # degraded states, never CLEAN.
                if [[ "$_ip_family" == "ipv6" ]] && [[ -z "$reversed_ip" ]]; then
                    result="UNSUPPORTED_IPV6_ZONE"
                elif [[ "$_ip_family" == "ipv6" ]] && [[ "$_ipv4_only_zones" == *" ${rbl_domain} "* ]]; then
                    result="SKIPPED_IPV4_ONLY_ZONE"
                else
                    result=$(nftban_rbl_dns_lookup "$reversed_ip" "$rbl_domain")
                    if [[ "$result" == "LISTED" ]]; then
                        txt_record=$(nftban_rbl_get_txt_record "$reversed_ip" "$rbl_domain")
                    fi
                fi

                echo "${result}|${rbl_domain}|${rbl_url}|${txt_record}" > "${temp_dir}/${rbl_domain}.result"
            ) &

            pids+=($!)
            job_count=$((job_count + 1))

            # Limit concurrent jobs
            if [[ $job_count -ge $jobs ]]; then
                wait "${pids[0]}"
                pids=("${pids[@]:1}")
                ((job_count--))
            fi
        done

        # Wait for all remaining jobs
        wait

        # Collect results
        local listed_count=0
        local clean_count=0
        local timeout_count=0
        # v1.206 (TODO-1): degraded sub-counts. NONE of these ever count as clean.
        local blocked_count=0     # RESOLVER_BLOCKED (Spamhaus block-code / REFUSED)
        local skipped_count=0     # SKIPPED_IPV4_ONLY_ZONE
        local unsupported_count=0 # UNSUPPORTED_IPV6_ZONE

        if [[ "$format" == "json" ]]; then
            echo "{"
            echo "  \"ip\": \"$ip\","
            echo "  \"checks\": ["
        else
            echo "RBL Check Results for: $ip"
            echo "─────────────────────────────────────────────────────────"
        fi

        local first=1
        for result_file in "${temp_dir}"/*.result; do
            [[ ! -f "$result_file" ]] && continue

            IFS='|' read -r result rbl_domain rbl_url txt_record < "$result_file"

            if [[ "$result" == "LISTED" ]]; then
                # v1.19.20 FIX
                ((listed_count++)) || true

                if [[ "$format" == "json" ]]; then
                    [[ $first -eq 0 ]] && echo ","
                    # v1.150 (11.6): build the object with jq so a TXT record
                    # containing " \ or newline can't corrupt the JSON.
                    nftban_rbl_json_listed_obj "$rbl_domain" "$txt_record" "$rbl_url"
                    first=0
                else
                    echo "❌ LISTED: $rbl_domain"
                    [[ -n "$txt_record" ]] && echo "   Reason: $txt_record"
                    echo "   Info: $rbl_url"
                fi
            elif [[ "$result" == "TIMEOUT" ]] || [[ "$result" == "ERROR" ]] || [[ "$result" == "RATE_LIMITED" ]] \
                 || [[ "$result" == "RESOLVER_BLOCKED" ]] || [[ "$result" == "SKIPPED_IPV4_ONLY_ZONE" ]] \
                 || [[ "$result" == "UNSUPPORTED_IPV6_ZONE" ]]; then
                # v1.150 (11.3): ERROR/RATE_LIMITED counted as degraded, never CLEAN.
                # v1.206 (TODO-1): RESOLVER_BLOCKED / SKIPPED_IPV4_ONLY_ZONE /
                # UNSUPPORTED_IPV6_ZONE are ALSO degraded — they mean the IP's
                # reputation is UNKNOWN, and MUST NEVER increment clean_count.
                local _status_lc
                case "$result" in
                    TIMEOUT)               _status_lc="timeout";                ((timeout_count++)) || true ;;
                    ERROR)                 _status_lc="error";                  ((timeout_count++)) || true ;;
                    RATE_LIMITED)          _status_lc="rate_limited";           ((timeout_count++)) || true ;;
                    RESOLVER_BLOCKED)      _status_lc="resolver_blocked";       ((blocked_count++)) || true ;;
                    SKIPPED_IPV4_ONLY_ZONE) _status_lc="skipped_ipv4_only_zone"; ((skipped_count++)) || true ;;
                    UNSUPPORTED_IPV6_ZONE) _status_lc="unsupported_ipv6_zone";  ((unsupported_count++)) || true ;;
                esac

                if [[ "$format" == "json" ]]; then
                    [[ $first -eq 0 ]] && echo ","
                    nftban_rbl_json_status_obj "$rbl_domain" "$_status_lc" "$rbl_url"
                    first=0
                else
                    case "$result" in
                        RESOLVER_BLOCKED)       echo "🚫 RESOLVER_BLOCKED: $rbl_domain (reputation UNKNOWN — not clean)" ;;
                        SKIPPED_IPV4_ONLY_ZONE) echo "⏭️  SKIPPED (IPv4-only zone): $rbl_domain" ;;
                        UNSUPPORTED_IPV6_ZONE)  echo "⏭️  UNSUPPORTED (no IPv6 reputation): $rbl_domain" ;;
                        *)                      echo "⏱️  ${result}: $rbl_domain" ;;
                    esac
                fi
            else
                # v1.19.20 FIX — reached ONLY by a genuine successful negative lookup.
                ((clean_count++)) || true

                if [[ "$format" == "text" ]] && [[ "${NFTBAN_RBL_VERBOSE:-NO}" == "YES" ]]; then
                    echo "✅ CLEAN: $rbl_domain"
                fi
            fi
        done

        # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): a dispatched lookup that left
        # no result (its result file could not be written, e.g. no writable temp dir) and a
        # run with NO provider at all verified nothing. Count them as errors so the run is
        # degraded (rc 2), never "fully verified clean" (rc 0) with Clean: 0.
        local _accounted=$(( listed_count + clean_count + timeout_count + blocked_count + skipped_count + unsupported_count ))
        local _expected=${#rbl_list[@]}
        [[ $_expected -eq 0 ]] && _expected=1
        if [[ $_accounted -lt $_expected ]]; then
            timeout_count=$(( timeout_count + _expected - _accounted ))
            [[ "$format" == "text" ]] && echo "⏱️  ERROR: $(( _expected - _accounted )) lookup(s) produced no result (not verified)"
        fi

        # v1.206: total degraded = every non-LISTED, non-CLEAN outcome. When >0
        # the IP's reputation is NOT fully verified — callers/posture must not
        # report "fully protected/clean".
        local degraded_count=$(( timeout_count + blocked_count + skipped_count + unsupported_count ))

        if [[ "$format" == "json" ]]; then
            echo ""
            echo "  ],"
            echo "  \"summary\": {"
            echo "    \"listed\": $listed_count,"
            echo "    \"clean\": $clean_count,"
            echo "    \"timeout\": $timeout_count,"
            echo "    \"resolver_blocked\": $blocked_count,"
            echo "    \"skipped_ipv4_only_zone\": $skipped_count,"
            echo "    \"unsupported_ipv6_zone\": $unsupported_count,"
            echo "    \"degraded\": $degraded_count"
            echo "  }"
            echo "}"
        else
            echo "─────────────────────────────────────────────────────────"
            echo "Summary:"
            echo "  Listed: $listed_count"
            echo "  Clean: $clean_count"
            echo "  Timeout: $timeout_count"
            [[ $blocked_count -gt 0 ]]     && echo "  Resolver-blocked: $blocked_count (reputation UNKNOWN — not clean)"
            [[ $skipped_count -gt 0 ]]     && echo "  Skipped (IPv4-only zone): $skipped_count"
            [[ $unsupported_count -gt 0 ]] && echo "  Unsupported (no IPv6 reputation): $unsupported_count"
            [[ $degraded_count -gt 0 ]]    && echo "  Degraded total: $degraded_count (RBL coverage incomplete — NOT fully verified)"
        fi

        # Exit code: 1 = listed; 2 = no listings but degraded (reputation not fully
        # verified — callers must not treat as a clean all-pass); 0 = all-clean.
        [[ $listed_count -gt 0 ]] && exit 1
        [[ $degraded_count -gt 0 ]] && exit 2
        exit 0
    )
}

# =============================================================================
# RBL PROVIDER FUNCTIONS
# =============================================================================

# The valid entries of rbls.conf (domain:url), in file order, before custom.conf. The one
# rbls.conf reader: nftban_rbl_load_providers and `nftban rbl list` (skip reasons) use it.
nftban_rbl_rbls_conf_entries() {
    local providers=()

    # Load main RBL list.
    # v1.220.3 (BUG-RBL-BLANK-PROVIDER): trim whitespace, skip blank/comment
    # rows, reject malformed DNS names (reporting file:line to stderr), and never
    # emit an empty provider. Previously a blank/whitespace row, or the empty
    # expansion of an unset enabled-list, produced a numbered empty provider
    # ("1. ") in `rbl list` and a phantom zero-domain query in the checker.
    if [[ -f "$NFTBAN_RBL_PROVIDERS_FILE" ]]; then
        local _lineno=0
        while IFS= read -r line; do
            _lineno=$((_lineno + 1))
            # Trim leading/trailing whitespace
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            # Skip comments and empty lines
            [[ -z "$line" ]] && continue
            [[ "$line" == \#* ]] && continue

            # Extract + trim the domain (before the first colon)
            local domain="${line%%:*}"
            domain="${domain#"${domain%%[![:space:]]*}"}"
            domain="${domain%"${domain##*[![:space:]]}"}"

            # Reject malformed DNS names (must be a dotted hostname)
            if ! [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?)+$ ]]; then
                printf 'nftban: rbl: ignoring invalid provider "%s" (%s:%d)\n' \
                    "$domain" "$NFTBAN_RBL_PROVIDERS_FILE" "$_lineno" >&2
                continue
            fi

            providers+=("$line")
        done < "$NFTBAN_RBL_PROVIDERS_FILE"
    fi
    if [[ ${#providers[@]} -gt 0 ]]; then printf '%s\n' "${providers[@]}"; fi
    return 0
}

nftban_rbl_load_providers() {
    # Load RBL providers from configuration files
    # Output: domain:url (one per line)

    # custom.conf (disablerbl:<zone> / enablerbl:<zone>[:url]). v1.240 (lane rbl3): read by
    # THE shared reader in nftban_rbl_registry.sh (nftban_rbl_custom_overrides), which the
    # default REGISTRY projection applies too. A disabled zone is never emitted, even when it
    # is also enabled; an invalid enabled zone is reported on stderr and ignored.
    # Output unique, non-empty providers
    nftban_rbl_rbls_conf_entries | _nftban_rbl_apply_custom | sort -u
}

# =============================================================================
# DNS LOOKUP FUNCTIONS
# =============================================================================

# v1.150 (11.6): JSON object builders. The RBL TXT "reason" field is attacker-
# influenced data (it is whatever the remote blocklist returns) and may contain
# `"`, `\`, or newlines, which broke the old string-concat JSON. Build the
# object with `jq -n --arg` so every field is properly escaped. `jq` is already
# a hard dependency on the JSON path (see nftban_rbl_status).
nftban_rbl_json_listed_obj() {
    # Args: $1 = rbl domain, $2 = reason (raw TXT), $3 = info url
    local rbl="$1" reason="$2" url="$3"
    if command -v jq &>/dev/null; then
        jq -n --arg rbl "$rbl" --arg reason "$reason" --arg url "$url" \
            '{rbl: $rbl, status: "listed", reason: $reason, url: $url}'
    else
        # Fallback: no jq — emit a minimal object with the unsafe field dropped
        # rather than risk corrupt JSON. (jq is expected to be present.)
        printf '{"rbl":%s,"status":"listed","url":%s}' \
            "$(_nftban_rbl_json_str "$rbl")" "$(_nftban_rbl_json_str "$url")"
    fi
}

nftban_rbl_json_status_obj() {
    # Args: $1 = rbl domain, $2 = status (timeout|error|rate_limited), $3 = url
    local rbl="$1" status="$2" url="$3"
    if command -v jq &>/dev/null; then
        jq -n --arg rbl "$rbl" --arg status "$status" --arg url "$url" \
            '{rbl: $rbl, status: $status, url: $url}'
    else
        printf '{"rbl":%s,"status":%s,"url":%s}' \
            "$(_nftban_rbl_json_str "$rbl")" \
            "$(_nftban_rbl_json_str "$status")" \
            "$(_nftban_rbl_json_str "$url")"
    fi
}

_nftban_rbl_json_str() {
    # Minimal JSON string escaper for the no-jq fallback path.
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

nftban_rbl_check_ip() {
    # Check single IP against all RBL providers
    # Args: $1 = IP address
    #       $2 = output format (text|json)
    # Output: RBL check results

    local ip="$1"
    local format="${2:-text}"

    # v1.220.1 F-RBL-0 (defence in depth): never query a DNSBL for a non-public address.
    if declare -F nftban_hostaddr_is_public >/dev/null 2>&1 && ! nftban_hostaddr_is_public "$ip"; then
        _nftban_rbl_emit_not_eligible "$ip" "$format"
        return 2
    fi

    local reversed_ip
    # shellcheck disable=SC2034  # Reserved for detailed RBL results
    local results=()
    local listed_count=0
    local clean_count=0
    local timeout_count=0
    # v1.206 (TODO-1) degraded sub-counts — never count as clean.
    local blocked_count=0 skipped_count=0 unsupported_count=0

    reversed_ip=$(nftban_rbl_reverse_ip "$ip")
    # v1.206 IPv6 honesty (parity with parallel path)
    local _ip_family="ipv4"
    [[ "$ip" == *:* ]] && _ip_family="ipv6"
    local _ipv4_only_zones=" ${NFTBAN_RBL_IPV4_ONLY_ZONES:-} "

    if [[ "$format" == "json" ]]; then
        echo "{"
        echo "  \"ip\": \"$ip\","
        echo "  \"checks\": ["
    else
        echo "RBL Check Results for: $ip"
        echo "─────────────────────────────────────────────────────────"
    fi

    local first=1
    while IFS=: read -r rbl_domain rbl_url; do
        local result
        local txt_record

        # v1.206: IPv6 zone-support gating before any query (never silent CLEAN).
        if [[ "$_ip_family" == "ipv6" ]] && [[ -z "$reversed_ip" ]]; then
            result="UNSUPPORTED_IPV6_ZONE"
        elif [[ "$_ip_family" == "ipv6" ]] && [[ "$_ipv4_only_zones" == *" ${rbl_domain} "* ]]; then
            result="SKIPPED_IPV4_ONLY_ZONE"
        else
            result=$(nftban_rbl_dns_lookup "$reversed_ip" "$rbl_domain")
        fi

        if [[ "$result" == "LISTED" ]]; then
            txt_record=$(nftban_rbl_get_txt_record "$reversed_ip" "$rbl_domain")
            # v1.19.20 FIX
            ((listed_count++)) || true

            if [[ "$format" == "json" ]]; then
                [[ $first -eq 0 ]] && echo ","
                # v1.150 (11.6): jq-escaped object (raw TXT can contain " \ newline).
                nftban_rbl_json_listed_obj "$rbl_domain" "$txt_record" "$rbl_url"
                first=0
            else
                echo "❌ LISTED: $rbl_domain"
                [[ -n "$txt_record" ]] && echo "   Reason: $txt_record"
                echo "   Info: $rbl_url"
            fi
        elif [[ "$result" == "TIMEOUT" ]] || [[ "$result" == "ERROR" ]] || [[ "$result" == "RATE_LIMITED" ]] \
             || [[ "$result" == "RESOLVER_BLOCKED" ]] || [[ "$result" == "SKIPPED_IPV4_ONLY_ZONE" ]] \
             || [[ "$result" == "UNSUPPORTED_IPV6_ZONE" ]]; then
            # v1.150 (11.3) + v1.206 (TODO-1): all of these are non-clean unknowns
            # (degraded) — MUST NEVER count as CLEAN.
            local _status_lc
            case "$result" in
                TIMEOUT)                _status_lc="timeout";                 ((timeout_count++)) || true ;;
                ERROR)                  _status_lc="error";                   ((timeout_count++)) || true ;;
                RATE_LIMITED)           _status_lc="rate_limited";            ((timeout_count++)) || true ;;
                RESOLVER_BLOCKED)       _status_lc="resolver_blocked";        ((blocked_count++)) || true ;;
                SKIPPED_IPV4_ONLY_ZONE) _status_lc="skipped_ipv4_only_zone";  ((skipped_count++)) || true ;;
                UNSUPPORTED_IPV6_ZONE)  _status_lc="unsupported_ipv6_zone";   ((unsupported_count++)) || true ;;
            esac

            if [[ "$format" == "json" ]]; then
                [[ $first -eq 0 ]] && echo ","
                nftban_rbl_json_status_obj "$rbl_domain" "$_status_lc" "$rbl_url"
                first=0
            else
                case "$result" in
                    RESOLVER_BLOCKED)       echo "🚫 RESOLVER_BLOCKED: $rbl_domain (reputation UNKNOWN — not clean)" ;;
                    SKIPPED_IPV4_ONLY_ZONE) echo "⏭️  SKIPPED (IPv4-only zone): $rbl_domain" ;;
                    UNSUPPORTED_IPV6_ZONE)  echo "⏭️  UNSUPPORTED (no IPv6 reputation): $rbl_domain" ;;
                    *)                      echo "⏱️  ${result}: $rbl_domain" ;;
                esac
            fi
        else
            # v1.19.20 FIX — reached ONLY by a genuine successful negative lookup.
            ((clean_count++)) || true

            if [[ "$format" == "text" ]] && [[ "${NFTBAN_RBL_VERBOSE:-NO}" == "YES" ]]; then
                echo "✅ CLEAN: $rbl_domain"
            fi
        fi
    done < <(nftban_rbl_effective_providers)

    # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): no provider at all = nothing
    # verified → degraded (rc 2), never "fully verified clean" (rc 0).
    if [[ $(( listed_count + clean_count + timeout_count + blocked_count + skipped_count + unsupported_count )) -eq 0 ]]; then
        timeout_count=1
        [[ "$format" == "text" ]] && echo "⏱️  ERROR: no RBL provider was queried (not verified)"
    fi

    local degraded_count=$(( timeout_count + blocked_count + skipped_count + unsupported_count ))

    if [[ "$format" == "json" ]]; then
        echo ""
        echo "  ],"
        echo "  \"summary\": {"
        echo "    \"listed\": $listed_count,"
        echo "    \"clean\": $clean_count,"
        echo "    \"timeout\": $timeout_count,"
        echo "    \"resolver_blocked\": $blocked_count,"
        echo "    \"skipped_ipv4_only_zone\": $skipped_count,"
        echo "    \"unsupported_ipv6_zone\": $unsupported_count,"
        echo "    \"degraded\": $degraded_count"
        echo "  }"
        echo "}"
    else
        echo "─────────────────────────────────────────────────────────"
        echo "Summary:"
        echo "  Listed: $listed_count"
        echo "  Clean: $clean_count"
        echo "  Timeout: $timeout_count"
        [[ $blocked_count -gt 0 ]]     && echo "  Resolver-blocked: $blocked_count (reputation UNKNOWN — not clean)"
        [[ $skipped_count -gt 0 ]]     && echo "  Skipped (IPv4-only zone): $skipped_count"
        [[ $unsupported_count -gt 0 ]] && echo "  Unsupported (no IPv6 reputation): $unsupported_count"
        [[ $degraded_count -gt 0 ]]    && echo "  Degraded total: $degraded_count (RBL coverage incomplete — NOT fully verified)"
    fi

    # Exit code parity with the parallel path: 1=listed, 2=degraded-only, 0=all-clean.
    [[ $listed_count -gt 0 ]] && return 1
    [[ $degraded_count -gt 0 ]] && return 2
    return 0
}

# v1.150 (11.1): resolver-binary selection. `host` is preferred (its output
# is what the legacy parsers expect), then `dig`, then `nslookup`. If NONE of
# them exists we MUST NOT pretend the answer was empty (= false CLEAN); callers
# treat an empty selection as "no resolver → ERROR/unknown".
nftban_rbl_resolver() {
    # Output: the name of the first available resolver binary, or empty.
    if command -v host &>/dev/null; then
        echo "host"
    elif command -v dig &>/dev/null; then
        echo "dig"
    elif command -v nslookup &>/dev/null; then
        echo "nslookup"
    else
        echo ""
    fi
}

nftban_rbl_dns_lookup() {
    # Perform DNS A record lookup for RBL.
    # Args: $1 = reversed IP (4.3.2.1)
    #       $2 = RBL domain (zen.spamhaus.org)
    # Output (v1.206 7-state model): LISTED, CLEAN, ERROR, RESOLVER_BLOCKED,
    #        TIMEOUT, RATE_LIMITED  (zone-skip states SKIPPED_IPV4_ONLY_ZONE /
    #        UNSUPPORTED_IPV6_ZONE are decided by the caller before this query).
    #
    # INVARIANT (v1.206 TODO-1): CLEAN means ONLY a successful negative lookup
    # (authoritative NXDOMAIN / RFC5782 not-listed). A resolver/provider failure
    # or a provider block-code must NEVER collapse into CLEAN.
    #
    # v1.150 (11.1/11.3): capture the resolver's real rc (no `|| true`).
    #   rc==124              → TIMEOUT
    #   rc!=0 (other)        → ERROR (resolver/network failure — NOT clean)
    # v1.206 classification (rc==0):
    #   answer 127.255.255.252/.253/.254 → RESOLVER_BLOCKED (Spamhaus query-blocked
    #        / volume-limit / wrong-query — NOT listed and NOT clean) — carved out
    #        BEFORE the blanket 127/8 listed check.
    #   dig status REFUSED   → RESOLVER_BLOCKED (the resolver refused the zone)
    #   dig status SERVFAIL  → ERROR (authority/delegation failure — NOT clean)
    #   dig status NXDOMAIN / empty 127/8-absent → CLEAN (authoritative negative)
    #   other 127/8 answer   → LISTED (RFC 5782 valid hit)
    #   non-127/8 answer     → ERROR (invalid per RFC 5782; v1.240, was CLEAN)
    #   rc 0, no answer and no NXDOMAIN → ERROR (v1.240, was CLEAN)
    #   NXDOMAIN on a *.spamhaus.org zone whose test point 127.0.0.2 is not listed
    #                        → RESOLVER_BLOCKED (v1.240, _nftban_rbl_negative_trusted)

    local reversed_ip="$1"
    local rbl_domain="$2"
    local lookup_host="${reversed_ip}.${rbl_domain}"
    local timeout="${NFTBAN_RBL_TIMEOUT:-4}"

    # v1.19.0: Rate limiting - track query count per run (R23)
    _NFTBAN_RBL_QUERY_COUNT=$(( ${_NFTBAN_RBL_QUERY_COUNT:-0} + 1 ))
    local max_queries="${NFTBAN_RBL_MAX_QUERIES_PER_RUN:-500}"
    if [[ $_NFTBAN_RBL_QUERY_COUNT -gt $max_queries ]]; then
        echo "RATE_LIMITED"
        return 0
    fi

    # v1.150 (11.1): no resolver at all → unknown, never CLEAN.
    local resolver
    resolver=$(nftban_rbl_resolver)
    if [[ -z "$resolver" ]]; then
        echo "ERROR"
        return 0
    fi

    # Perform DNS lookup with timeout. Capture rc WITHOUT `|| true` (preserves the
    # real rc: 124 for timeout SIGTERM, etc). For dig we ALSO capture the response
    # status (REFUSED/SERVFAIL/NXDOMAIN/NOERROR) so resolver-block and authority
    # failures are classified honestly instead of looking empty/CLEAN.
    local dns_result="" rc=0 dns_status=""
    case "$resolver" in
        host)
            dns_result=$(timeout "$timeout" host -t A "$lookup_host" 2>/dev/null) || rc=$?
            # v1.240 (BUG-RBL-NON-127-OR-EMPTY-ANSWER-CLASSIFIED-CLEAN): keep only the answer
            # addresses. host prints "<reversed-ip>.<zone> has address 127.0.0.2"; the first
            # dotted quad on that line is the REVERSED QUERY NAME, so the old parse read
            # the reversed octets of the queried IP as the answer and classified every listing as CLEAN (lab4
            # 2026-12-05: test point 127.0.0.2 on bl.spamcop.net → CLEAN via host, LISTED via dig).
            if [[ $rc -eq 0 ]]; then
                dns_result=$(printf '%s\n' "$dns_result" | awk '/ has address /{print $NF}')
            fi
            ;;
        dig)
            # +noall +answer +comments → answer records AND the "status:" line in
            # one query (no extra round-trip), so REFUSED/SERVFAIL are visible.
            local dig_full=""
            dig_full=$(timeout "$timeout" dig +noall +answer +comments A "$lookup_host" 2>/dev/null) || rc=$?
            dns_status=$(printf '%s\n' "$dig_full" | grep -oP 'status:\s*\K[A-Z]+' | head -1)
            dns_result=$(printf '%s\n' "$dig_full" | awk '!/^;/ && NF {print $NF}' | grep -E '^[0-9.]+$')
            ;;
        nslookup)
            dns_result=$(timeout "$timeout" nslookup -type=A "$lookup_host" 2>/dev/null) || rc=$?
            dns_status=$(printf '%s\n' "$dns_result" | grep -oiP '\b(REFUSED|SERVFAIL|NXDOMAIN)\b' | head -1 | tr '[:lower:]' '[:upper:]')
            # v1.240 (BUG-RBL-NON-127-OR-EMPTY-ANSWER-CLASSIFIED-CLEAN): keep only the
            # answer section. The header's "Server:/Address: <resolver>#53" lines are the
            # RESOLVER's address, not an answer; parsed as one they turned a no-answer
            # reply into LISTED (127.0.0.53) or, with a non-127 resolver, into CLEAN.
            if [[ -z "$dns_status" ]]; then
                dns_result=$(printf '%s\n' "$dns_result" | awk '/^Name:/ {a=1; next} a && /^Address/ {print $NF}')
            fi
            ;;
    esac

    if [[ $rc -eq 124 ]]; then
        echo "TIMEOUT"
        return 0
    fi

    # v1.206: resolver-status classification (when the resolver surfaced one).
    # REFUSED = the resolver/provider refused to answer the zone → blocked, not clean.
    # SERVFAIL = authority/delegation failure → ERROR, never clean.
    case "$dns_status" in
        REFUSED)  echo "RESOLVER_BLOCKED"; return 0 ;;
        SERVFAIL) echo "ERROR";            return 0 ;;
    esac

    if [[ $rc -ne 0 ]]; then
        # host returns rc=1 on NXDOMAIN (not listed); dig/nslookup return rc=0
        # with empty output (nslookup: rc=1 on NXDOMAIN too, see below).
        # For `host`, distinguish "not found" (= CLEAN) from
        # a genuine resolver/network failure (= ERROR). dig REFUSED/SERVFAIL were
        # already handled above via dns_status.
        if [[ "$resolver" == "host" ]] && \
           printf '%s' "$dns_result" | grep -i >/dev/null "not found\|NXDOMAIN\|has no .* record"; then
            # v1.240: same test-point trust rule as the rc 0 NXDOMAIN path below.
            _nftban_rbl_negative_trusted "$rbl_domain" || { echo "RESOLVER_BLOCKED"; return 0; }
            echo "CLEAN"
        elif [[ "$resolver" == "nslookup" && "$dns_status" == "NXDOMAIN" ]]; then
            # v1.240 (BUG-RBL-NSLOOKUP-NXDOMAIN-CLASSIFIED-ERROR): nslookup also exits 1 on
            # NXDOMAIN ("** server can't find <name>: NXDOMAIN" on stdout; BIND 9.16 on lab4 and
            # 9.18 on lab2, 2026-12-06), so every not-listed answer ended as ERROR (degraded).
            # Same negative rule as host and dig.
            _nftban_rbl_negative_trusted "$rbl_domain" || { echo "RESOLVER_BLOCKED"; return 0; }
            echo "CLEAN"
        elif [[ "$resolver" == "host" ]] && \
             printf '%s' "$dns_result" | grep -i >/dev/null "REFUSED"; then
            echo "RESOLVER_BLOCKED"
        else
            echo "ERROR"
        fi
        return 0
    fi

    # rc==0 + authoritative negative → CLEAN.
    # v1.240 (BUG-RBL-PUBLIC-RESOLVER-NO-SPAMHAUS-VERDICT): a resolver that suppresses a
    # zone also answers NXDOMAIN (lab4 2026-12-05: 8.8.8.8 answers NXDOMAIN for the Spamhaus
    # test point 127.0.0.2, which Spamhaus always lists). For such a zone the negative is
    # only trusted when the test point resolves as listed (_nftban_rbl_negative_trusted).
    if [[ "$dns_status" == "NXDOMAIN" ]]; then
        _nftban_rbl_negative_trusted "$rbl_domain" || { echo "RESOLVER_BLOCKED"; return 0; }
        echo "CLEAN"
        return 0
    fi
    local _dns_lc="${dns_result,,}"
    if [[ "$_dns_lc" == *"not found"* || "$_dns_lc" == *"nxdomain"* ]]; then
        _nftban_rbl_negative_trusted "$rbl_domain" || { echo "RESOLVER_BLOCKED"; return 0; }
        echo "CLEAN"
        return 0
    fi
    # v1.240 (BUG-RBL-NON-127-OR-EMPTY-ANSWER-CLASSIFIED-CLEAN): rc 0 with NO answer and
    # no NXDOMAIN (NODATA, a missing status line, an empty reply) is not an authoritative
    # negative: the reputation is UNKNOWN, never CLEAN (fail closed).
    if [[ -z "$dns_result" ]]; then
        echo "ERROR"
        return 0
    fi

    # v1.19.0: RFC 5782 validation - responses must be in 127.0.0.0/8 (R23).
    local response_ip
    response_ip=$(printf '%s' "$dns_result" | grep -oP '\d+\.\d+\.\d+\.\d+' | head -1)
    # v1.206 (TODO-1): carve out Spamhaus resolver/provider BLOCK codes BEFORE the
    # blanket 127/8 listed check — these answers do NOT mean "listed", they mean
    # the query was blocked (open-resolver / volume-limit / use DQS) and the IP's
    # true reputation is UNKNOWN. Must classify RESOLVER_BLOCKED, never LISTED/CLEAN.
    case "$response_ip" in
        127.255.255.252|127.255.255.253|127.255.255.254)
            echo "RESOLVER_BLOCKED"
            return 0
            ;;
    esac
    if [[ -n "$response_ip" ]] && [[ "$response_ip" =~ ^127\. ]]; then
        echo "LISTED"
    else
        # v1.240 (BUG-RBL-NON-127-OR-EMPTY-ANSWER-CLASSIFIED-CLEAN): a non-127/8 answer is
        # invalid per RFC 5782 (a hijacking or NXDOMAIN-rewriting resolver answers this way),
        # and an answer with no parseable A record is no answer. Both mean the reputation is
        # UNKNOWN: ERROR (degraded), never CLEAN.
        echo "ERROR"
    fi
}

# v1.240 (BUG-RBL-PUBLIC-RESOLVER-NO-SPAMHAUS-VERDICT-RESOLVER-NOT-CONFIGURABLE): is a
# negative answer from this zone trustworthy through the resolver in use?
# Spamhaus documents 127.0.0.2 as permanently listed in every zone (RFC 5782 section 5
# test point), and some public resolvers (8.8.8.8, measured on lab4 2026-12-05) answer
# NXDOMAIN for Spamhaus zones instead of the 127.255.255.254 block code. For a
# *.spamhaus.org zone the negative is trusted only when the test point resolves to a
# 127/8 listing code through the same resolver. Other zones: trusted (unchanged), since
# not every DNSBL lists the test point. The probe result is cached per shell (each
# parallel lookup runs in its own subshell, so there it is one probe per clean answer).
# Return: 0 = trusted, 1 = not trusted (report RESOLVER_BLOCKED, never CLEAN).
_nftban_rbl_negative_trusted() {
    local zone="$1"
    # The probe itself returns the raw classification (no recursion).
    [[ -n "${_NFTBAN_RBL_TESTPOINT_PROBE:-}" ]] && return 0
    [[ "$zone" == *.spamhaus.org ]] || return 0
    local _key="${zone//[^A-Za-z0-9]/_}"
    local _var="_NFTBAN_RBL_TESTPOINT_${_key}"
    if [[ -z "${!_var:-}" ]]; then
        local _tp
        _tp=$(_NFTBAN_RBL_TESTPOINT_PROBE=1 nftban_rbl_dns_lookup "$(nftban_rbl_reverse_ip 127.0.0.2)" "$zone")
        printf -v "$_var" '%s' "$_tp"
    fi
    [[ "${!_var}" == "LISTED" ]]
}

nftban_rbl_get_txt_record() {
    # Get TXT record for listed IP (reason/description)
    # Args: $1 = reversed IP (4.3.2.1)
    #       $2 = RBL domain
    # Output: TXT record content (or empty)
    #
    # v1.150 (11.1): same resolver fallback as the A-record path. Empty output
    # here is only a "no reason text" signal (the LISTED verdict was already
    # decided by nftban_rbl_dns_lookup), so empty-on-failure is acceptable.

    local reversed_ip="$1"
    local rbl_domain="$2"
    local lookup_host="${reversed_ip}.${rbl_domain}"
    local timeout="${NFTBAN_RBL_TIMEOUT:-4}"

    local resolver
    resolver=$(nftban_rbl_resolver)
    [[ -z "$resolver" ]] && { echo ""; return 0; }

    case "$resolver" in
        host)
            timeout "$timeout" host -t TXT "$lookup_host" 2>/dev/null | \
                grep -oP '(?<=").*(?=")' | \
                head -n1 || echo ""
            ;;
        dig)
            # dig +short TXT yields quoted strings; strip the surrounding quotes.
            timeout "$timeout" dig +short TXT "$lookup_host" 2>/dev/null | \
                head -n1 | sed -E 's/^"(.*)"$/\1/' || echo ""
            ;;
        nslookup)
            timeout "$timeout" nslookup -type=TXT "$lookup_host" 2>/dev/null | \
                grep -oP '(?<=text = ").*(?=")' | \
                head -n1 || echo ""
            ;;
    esac
}

# =============================================================================
# CACHE FUNCTIONS
# =============================================================================

nftban_rbl_cache_get() {
    # Get cached RBL results for IP
    # Args: $1 = IP address
    # Return: 0 if valid cache exists, 1 otherwise
    # Output: Cache file path if valid

    local ip="$1"
    local cache_file="${NFTBAN_RBL_CACHE_DIR}/${ip}.cache"
    local cache_ttl_seconds=$((NFTBAN_RBL_CACHE_TTL * 3600))

    if [[ ! -f "$cache_file" ]]; then
        return 1
    fi

    # Check if cache expired
    local cache_age=$(($(date +%s) - $(stat -c %Y "$cache_file" 2>/dev/null || echo 0)))
    if [[ $cache_age -gt $cache_ttl_seconds ]]; then
        return 1
    fi

    echo "$cache_file"
    return 0
}

nftban_rbl_cache_set() {
    # Cache RBL results for IP
    # Args: $1 = IP address
    #       stdin = check results

    local ip="$1"
    # v1.241 FS-NOFOLLOW-001: the cache name is the address; an IPv4/IPv6 literal is
    # [0-9A-Fa-f.:]. Anything else is refused, so the name cannot carry "/" out of the cache
    # directory. The substitution in the path is the identity after this check; it lets
    # the gate prove the directory.
    if [[ -z "$ip" || "$ip" != "${ip//[^0-9A-Fa-f.:]/}" ]]; then
        echo "nftban_rbl_cache_set: not an IP address: $ip" >&2
        return 1
    fi
    local cache_file="${NFTBAN_RBL_CACHE_DIR}/${ip//[^0-9A-Fa-f.:]/_}.cache"

    # Create cache directory if needed
    mkdir -p "$NFTBAN_RBL_CACHE_DIR" || return 1

    # Write cache file. v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): a failed
    # write is a failure of this call (the CLI runs with errexit off under `main || exit`,
    # so an unchecked write failure was silently ignored and the run still ended rc 0).
    cat > "$cache_file" || return 1

    # Set permissions
    chmod 640 "$cache_file" 2>/dev/null || true
}

nftban_rbl_cache_purge() {
    # Purge RBL cache
    # Args: $1 = IP address, "--expired", or empty (purge all)
    #   nftban_rbl_cache_purge              → purge ALL cache files
    #   nftban_rbl_cache_purge 1.2.3.4      → purge specific IP
    #   nftban_rbl_cache_purge --expired    → purge only files older than TTL (v1.46.0)

    local ip="${1:-}"

    if [[ "$ip" == "--expired" ]]; then
        # Prune only expired entries (TTL-aware)
        [[ ! -d "$NFTBAN_RBL_CACHE_DIR" ]] && return 0
        local cache_ttl_seconds=$((NFTBAN_RBL_CACHE_TTL * 3600))
        local pruned=0 now
        now=$(date +%s)
        for cache_file in "${NFTBAN_RBL_CACHE_DIR}"/*.cache; do
            [[ -f "$cache_file" ]] || continue
            local file_mtime
            file_mtime=$(stat -c %Y "$cache_file" 2>/dev/null || echo 0)
            if (( now - file_mtime > cache_ttl_seconds )); then
                rm -f "$cache_file"
                ((pruned++)) || true
            fi
        done
        [[ $pruned -gt 0 ]] && echo "Pruned $pruned expired RBL cache entries"
    elif [[ -n "$ip" ]]; then
        # Purge specific IP
        rm -f "${NFTBAN_RBL_CACHE_DIR}/${ip}.cache"
        echo "Purged cache for: $ip"
    else
        # Purge all
        rm -f "${NFTBAN_RBL_CACHE_DIR}"/*.cache 2>/dev/null || true
        echo "Purged all RBL cache files"
    fi
}

nftban_rbl_cache_expired() {
    # Check if cache is expired
    # Args: $1 = IP address
    # Return: 0 if expired, 1 if valid

    local ip="$1"

    if nftban_rbl_cache_get "$ip" &>/dev/null; then
        return 1  # Valid cache
    else
        return 0  # Expired or missing
    fi
}

# =============================================================================
# ALERT FUNCTIONS
# =============================================================================

nftban_rbl_check_new_listing() {
    # Check if IP has new listing (state transition: clean → listed)
    # Args: $1 = IP address
    #       $2 = current status (listed/clean)
    # Return: 0 if new listing, 1 otherwise

    local ip="$1"
    local current_status="$2"
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat"

    # If currently clean, no alert needed
    if [[ "$current_status" != "listed" ]]; then
        return 1
    fi

    # Check previous state
    if [[ ! -f "$state_file" ]]; then
        # No previous state - this is first check, treat as new
        return 0
    fi

    # Check if IP was already listed (format: IP=status|timestamp|...)
    local prev_status
    prev_status=$(grep "^${ip}=" "$state_file" 2>/dev/null | head -1 | cut -d'|' -f1 | cut -d'=' -f2)

    if [[ "$prev_status" == "listed" ]]; then
        return 1  # Already listed, not new
    fi

    return 0  # New listing (was clean or unknown)
}

nftban_rbl_check_delisting() {
    # Check if IP was delisted (state transition: listed → clean)
    # Args: $1 = IP address
    #       $2 = current status (listed/clean)
    # Return: 0 if delisted, 1 otherwise

    local ip="$1"
    local current_status="$2"
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat"

    # If currently listed, not delisted
    if [[ "$current_status" != "clean" ]]; then
        return 1
    fi

    # Check previous state
    if [[ ! -f "$state_file" ]]; then
        return 1  # No previous state
    fi

    # Check if IP was previously listed
    local prev_status
    prev_status=$(grep "^${ip}=" "$state_file" 2>/dev/null | head -1 | cut -d'|' -f1 | cut -d'=' -f2)

    if [[ "$prev_status" == "listed" ]]; then
        return 0  # Was listed, now clean = DELISTED
    fi

    return 1  # Was not listed before
}

nftban_rbl_update_state() {
    # Update RBL state file (preserves all IP states)
    # Args: $1 = IP address
    #       $2 = status (listed/clean/timeout)
    #
    # State file format: Simple key=value for bash compatibility
    # IP=status|timestamp|previous_status|previous_timestamp
    # This preserves history and supports multi-IP tracking

    local ip="$1"
    local status="$2"
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat"
    local state_json="${NFTBAN_RBL_CACHE_DIR}/state.json"  # JSON view for compatibility
    local timestamp
    timestamp=$(date -Iseconds)

    # Create directory if needed
    mkdir -p "$NFTBAN_RBL_CACHE_DIR" || return 1

    # Initialize state file if missing
    # v1.240 (BUG-RBL-CHECK-FAILURE-EXIT-COUNTS-AS-SUCCESS): every write below is checked;
    # a state that could not be saved is a failure of this call, not a silent success.
    if [[ ! -f "$state_file" ]]; then touch "$state_file" || return 1; fi

    # Get previous state for this IP (for history tracking)
    local prev_entry=""
    local prev_status=""
    local prev_timestamp=""
    if [[ -f "$state_file" ]]; then
        prev_entry=$(grep "^${ip}=" "$state_file" 2>/dev/null | head -1)
        if [[ -n "$prev_entry" ]]; then
            prev_status=$(echo "$prev_entry" | cut -d'|' -f1 | cut -d'=' -f2)
            prev_timestamp=$(echo "$prev_entry" | cut -d'|' -f2)
        fi
    fi

    # Remove old entry for this IP
    if [[ -f "$state_file" ]]; then
        # grep rc 1 (no other line) is fine; a temp file that was not written is not.
        grep -v "^${ip}=" "$state_file" > "${state_file}.tmp" 2>/dev/null || true
        [[ -f "${state_file}.tmp" ]] || return 1
        mv "${state_file}.tmp" "$state_file" || return 1
    fi

    # Add updated entry (format: IP=status|timestamp|prev_status|prev_timestamp)
    echo "${ip}=${status}|${timestamp}|${prev_status}|${prev_timestamp}" >> "$state_file" || return 1

    # Log state transitions
    if [[ "$status" != "$prev_status" ]] && [[ -n "$prev_status" ]]; then
        nftban_rbl_log "INFO" "STATE: IP=$ip transition ${prev_status}→${status}"
    fi

    # Generate JSON view for API compatibility
    _nftban_rbl_state_to_json > "$state_json" || return 1
}

nftban_rbl_prune_state() {
    # v1.218.5 (§4.2, AGE-BASED): remove state.dat lines whose last-update timestamp is older than the
    # state-retention TTL. This is NOT based on the current enumerated IP set — so it is immune to
    # transient enumeration misses, floating/VRRP movement, DHCP renewal, IPv6 privacy-address
    # rotation, and scheduled-vs-server path mismatch. A currently-monitored IP has its timestamp
    # refreshed by nftban_rbl_update_state at least every cache-TTL (default 24h — on cache expiry;
    # cache-served scans do not rewrite state.dat), far inside the retention window, so it is
    # effectively always fresh and can NEVER be pruned; a transiently-absent IP keeps its transition
    # baseline until it has been absent for the FULL TTL.
    # RISK GUARDS:
    #   - A line whose timestamp is UNPARSEABLE is KEPT (never prune on ambiguity).
    #   - A non-numeric / zero TTL disables pruning entirely (fail-safe: keep everything).
    #   - The effective TTL is FLOORED to max(48h, 2x cache-TTL): a sub-floor override can never prune a
    #     live cache-served IP, so "a live IP is never pruned" holds unconditionally, not just at default.
    #   - Retained lines are copied VERBATIM (transition baseline byte-identical — no alert-once reset).
    #   - Comments/blank lines kept. Pure file op — no network, no DNSBL, no alert, no enumeration.
    # State retention default = 30d, internal (NFTBAN_RBL_STATE_TTL override; NOT in the conf template).
    # The RBL cache TTL (24h, result freshness) is intentionally NOT reused as the window — too short.
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat"
    [[ -f "$state_file" ]] || return 0
    local _ttl="${NFTBAN_RBL_STATE_TTL:-2592000}"
    [[ "$_ttl" =~ ^[0-9]+$ ]] && [[ "$_ttl" -gt 0 ]] || return 0
    # Floor the window so a mis-set tiny TTL can never prune a still-live (cache-served) IP.
    local _cache_ttl_h="${NFTBAN_RBL_CACHE_TTL:-24}"
    [[ "$_cache_ttl_h" =~ ^[0-9]+$ ]] && [[ "$_cache_ttl_h" -gt 0 ]] || _cache_ttl_h=24
    local _min_ttl=$(( _cache_ttl_h * 7200 ))         # 2x cache-TTL, in seconds
    [[ "$_min_ttl" -lt 172800 ]] && _min_ttl=172800   # hard floor 48h
    [[ "$_ttl" -lt "$_min_ttl" ]] && _ttl="$_min_ttl"
    local _now _cutoff
    _now=$(date +%s 2>/dev/null) || return 0
    [[ "$_now" =~ ^[0-9]+$ ]] || return 0
    _cutoff=$(( _now - _ttl ))
    local _tmp="${state_file}.prune.$$"
    : > "$_tmp" || return 0
    local _line _ts _ts_epoch
    while IFS= read -r _line || [[ -n "$_line" ]]; do
        if [[ -z "$_line" || "$_line" == \#* ]]; then printf '%s\n' "$_line" >> "$_tmp"; continue; fi
        # format: IP=status|timestamp|prev_status|prev_timestamp — extract field-2 (last-update ts).
        _ts="${_line#*=}"; _ts="${_ts#*|}"; _ts="${_ts%%|*}"
        _ts_epoch=$(date -d "$_ts" +%s 2>/dev/null || echo "")
        if [[ -z "$_ts_epoch" || ! "$_ts_epoch" =~ ^[0-9]+$ ]]; then
            # unparseable timestamp -> KEEP (never prune on ambiguity)
            printf '%s\n' "$_line" >> "$_tmp"; continue
        fi
        # keep if within retention window (fresh); prune only if strictly older than the cutoff.
        [[ "$_ts_epoch" -ge "$_cutoff" ]] && printf '%s\n' "$_line" >> "$_tmp"
    done < "$state_file"
    mv "$_tmp" "$state_file" 2>/dev/null || { rm -f "$_tmp"; return 0; }
    _nftban_rbl_state_to_json > "${NFTBAN_RBL_CACHE_DIR}/state.json" 2>/dev/null || true
    return 0
}

_nftban_rbl_state_to_json() {
    # Convert state.dat to state.json for API compatibility
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat"

    echo "{"
    local first=1
    while IFS='=' read -r ip data; do
        [[ -z "$ip" ]] && continue
        [[ "$ip" =~ ^# ]] && continue

        local status timestamp prev_status prev_timestamp
        status=$(echo "$data" | cut -d'|' -f1)
        timestamp=$(echo "$data" | cut -d'|' -f2)
        prev_status=$(echo "$data" | cut -d'|' -f3)
        prev_timestamp=$(echo "$data" | cut -d'|' -f4)

        [[ $first -eq 0 ]] && echo ","
        echo "  \"$ip\": {"
        echo "    \"status\": \"$status\","
        echo "    \"timestamp\": \"$timestamp\","
        echo "    \"previous_status\": \"${prev_status:-null}\","
        echo "    \"previous_timestamp\": \"${prev_timestamp:-null}\""
        echo -n "  }"
        first=0
    done < "$state_file"
    echo ""
    echo "}"
}

nftban_rbl_get_state() {
    # Get current state for an IP
    # Args: $1 = IP address
    # Output: status (listed/clean/timeout) or empty if not tracked

    local ip="$1"
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat"

    if [[ -f "$state_file" ]]; then
        grep "^${ip}=" "$state_file" 2>/dev/null | head -1 | cut -d'|' -f1 | cut -d'=' -f2
    fi
}

nftban_rbl_get_severity() {
    # Get severity level for IP tag
    # Args: $1 = tag (mail/web/panel/unknown)
    # Output: critical/high/medium/low

    local tag="${1:-unknown}"

    case "$tag" in
        mail|smtp|mta)
            echo "${NFTBAN_RBL_SEVERITY_MAIL:-critical}"
            ;;
        web|http|https)
            echo "${NFTBAN_RBL_SEVERITY_WEB:-high}"
            ;;
        panel|cpanel|directadmin|plesk)
            echo "${NFTBAN_RBL_SEVERITY_PANEL:-high}"
            ;;
        *)
            echo "${NFTBAN_RBL_SEVERITY_DEFAULT:-medium}"
            ;;
    esac
}

# Hand one RBL mail to the central mail library. The library is loaded here, on first use, as in
# core/nftban_tunnel.sh; nothing loaded it before v1.242, so no RBL alert was ever sent.
_nftban_rbl_submit_mail() {
    if ! declare -F nftban_mail_alert >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${_NFTBAN_RBL_LIB_DIR}/core/nftban_mail.sh" || return 1
    fi
    nftban_mail_alert "$1" "$2" "$3" >/dev/null
}

nftban_rbl_send_alert() {
    # Send RBL listing alert
    # Returns: 0 = handed to the mail system, 1 = not sent, 3 = same alert in the last 12 hours,
    #          4 = no recipient configured
    # Args: $1 = IP address
    #       $2 = RBL domain
    #       $3 = reason
    #       $4 = tag (mail/web/panel)

    local ip="$1"
    local rbl="$2"
    local reason="$3"
    local tag="${4:-unknown}"

    # Per-module override: NFTBAN_RBL_ALERT_EMAIL, fallback: NFTBAN_MAIL_RECIPIENT
    local email="${NFTBAN_RBL_ALERT_EMAIL:-${NFTBAN_MAIL_RECIPIENT:-}}"

    if [[ -z "$email" ]]; then
        return 4
    fi

    # v1.19.0: Use alert throttle to prevent duplicate alerts (R07)
    if declare -f nftban_should_alert &>/dev/null; then
        if ! nftban_should_alert "rbl_${ip}_${rbl}" 43200; then
            return 3  # Throttled (12-hour window per IP+RBL combination)
        fi
    fi

    nftban_rbl_log "WARN" "ALERT: IP=$ip listed on $rbl — reason: ${reason:-unknown} — sending to $email"

    # Get severity based on tag
    local severity
    severity=$(nftban_rbl_get_severity "$tag")
    local severity_upper
    severity_upper=$(echo "$severity" | tr '[:lower:]' '[:upper:]')

    # Build alert message
    local subject="[NFTBAN ${severity_upper}] IP Blacklisted: $ip ($tag)"
    # Build impact message based on tag
    local impact_msg
    case "$tag" in
        mail|smtp|mta)
            impact_msg="  - Email delivery WILL FAIL to many recipients
  - Server reputation severely damaged
  - Spam complaints may escalate
  - Possible mail server compromise"
            ;;
        web|http|https)
            impact_msg="  - Some security filters may block access
  - Web reputation affected
  - May indicate malware/spam on server"
            ;;
        *)
            impact_msg="  - Reputation damage
  - Some services may be blocked
  - Possible compromise indicator"
            ;;
    esac

    local body
    body=$(cat <<EOF
Subject: $subject

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
NFTBan RBL Alert - IP Blacklisted
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Severity:     ${severity_upper}
IP Address:   $ip
Tag:          $tag
Blacklist:    $rbl
Reason:       $reason
Detected:     $(date)

Impact:
$impact_msg

Recommended Actions:
  1. Check outbound mail logs for spam
  2. Verify no open relay: telnet localhost 25
  3. Check for unauthorized processes
  4. Review recent logins: last -n 50
  5. Request delisting from RBL provider

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Full Report: nftban rbl check --verbose
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
EOF
)

    # A2r: submit to the central authority so the attempt lands in the A2a delivery-log /
    # last-failure / spool (observable via 'nftban stats comms'). No direct transport.
    _nftban_rbl_submit_mail "$subject" "$body" "$email" && return 0
    # It did not go out, so the 12-hour window must not hold back the next one.
    declare -F nftban_clear_alert_throttle >/dev/null 2>&1 && nftban_clear_alert_throttle "rbl_${ip}_${rbl}" || true
    echo "Warning: RBL alert not sent now (kept for a later try if it could be stored; see: nftban stats comms)" >&2
    return 1
}

nftban_rbl_send_degraded_alert() {
    # Send alert when too many RBLs timeout (degraded monitoring)
    # Args: $1 = timeout count
    #       $2 = total RBL count

    local timeout_count="$1"
    local total_count="$2"
    # Per-module override: NFTBAN_RBL_ALERT_EMAIL, fallback: NFTBAN_MAIL_RECIPIENT
    local email="${NFTBAN_RBL_ALERT_EMAIL:-${NFTBAN_MAIL_RECIPIENT:-}}"

    if [[ -z "$email" ]]; then
        return 0
    fi

    # Only alert if degraded alerts are enabled
    if [[ "${NFTBAN_RBL_ALERT_ON_DEGRADED:-NO}" != "YES" ]]; then
        return 0
    fi

    # Calculate timeout percentage
    local timeout_pct=$(( (timeout_count * 100) / total_count ))

    # Only alert if >30% of RBLs timeout
    if [[ $timeout_pct -lt 30 ]]; then
        return 0
    fi

    local body
    body=$(cat <<EOF
Subject: [NFTBAN WARNING] RBL Monitoring Degraded (${timeout_pct}% timeouts)

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
NFTBan RBL Alert - Monitoring Degraded
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Severity:     WARNING
Issue:        Many RBL servers timing out
Timeouts:     $timeout_count / $total_count (${timeout_pct}%)
Detected:     $(date)

Impact:
  - RBL monitoring is incomplete
  - Blacklisted IPs may go undetected
  - False sense of security

Possible Causes:
  1. Network connectivity issues
  2. DNS resolver problems
  3. RBL servers experiencing issues
  4. Firewall blocking DNS queries

Recommended Actions:
  1. Check DNS resolver: dig +short zen.spamhaus.org
  2. Check network: ping -c 3 8.8.8.8
  3. Increase timeout: NFTBAN_RBL_TIMEOUT=10
  4. Review firewall rules for outbound DNS (port 53)

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Run manually: nftban rbl check --fresh --verbose
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
EOF
)

    # A2r: submit to the central authority (delivery-log / last-failure / spool via A2a).
    _nftban_rbl_submit_mail "[NFTBan] RBL monitoring degraded" "$body" "$email" || \
        echo "Warning: RBL degraded alert not sent now (see: nftban stats comms)" >&2
}

# =============================================================================
# STATUS FUNCTIONS
# =============================================================================

nftban_rbl_status() {
    # Get overall RBL monitoring status (enhanced v1.29.0)
    # Args: $1 = format (text|json|brief)

    local format="${1:-text}"
    local last_check last_check_ago=""
    local cache_count provider_count
    local listed_count=0 degraded_count=0 recorded_count=0
    local timer_status="unknown" timer_next=""
    # v1.240 (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR, fleet 2026-12-06): the
    # result is only "measured" when the last completed check is at most 48 h old (the STALE
    # limit of `nftban health rbl`, cmd_health_analysis.sh) and the host state holds a result.
    # monitor showed "Last Check: 2026-07-14 … Blacklisted: 0" while every timer run failed.
    local last_epoch=0 now_epoch measured=1 unmeasured_why=""

    # Get last check time
    now_epoch=$(date +%s)
    if [[ -f "${NFTBAN_RBL_CACHE_DIR}/last_check" ]]; then
        last_check=$(cat "${NFTBAN_RBL_CACHE_DIR}/last_check")
        last_epoch=$(date -d "$last_check" +%s 2>/dev/null || echo 0)
        if [[ $last_epoch -gt 0 ]]; then
            local hours_ago=$(( (now_epoch - last_epoch) / 3600 ))
            last_check_ago="${hours_ago}h ago"
        fi
    else
        last_check="Never"
    fi

    # Count cache files
    cache_count=$(find "${NFTBAN_RBL_CACHE_DIR}" -name "*.cache" 2>/dev/null | wc -l)

    # Count providers: the set the check queries (registry projection, or legacy rbls.conf).
    if declare -F nftban_rbl_effective_providers >/dev/null 2>&1; then
        provider_count=$(nftban_rbl_effective_providers 2>/dev/null | grep -c .) || true
    else
        provider_count=$(nftban_rbl_load_providers 2>/dev/null | grep -c .) || true
    fi
    provider_count=${provider_count:-0}

    # Results per IP from the host state (IP=status|timestamp|prev_status|prev_timestamp).
    # v1.240: counted on the CURRENT status field. state.json was grepped for '"listed"', which
    # also matched '"previous_status": "listed"', so a delisted IP still counted as listed.
    local state_file="${NFTBAN_RBL_CACHE_DIR}/state.dat" _st_line _st_status
    if [[ -f "$state_file" ]]; then
        while IFS= read -r _st_line || [[ -n "$_st_line" ]]; do
            [[ -z "$_st_line" || "$_st_line" == \#* || "$_st_line" != *=* ]] && continue
            _st_status="${_st_line#*=}"; _st_status="${_st_status%%|*}"
            recorded_count=$((recorded_count + 1))
            case "$_st_status" in
                listed)   listed_count=$((listed_count + 1)) ;;
                clean)    ;;
                *)        degraded_count=$((degraded_count + 1)) ;;
            esac
        done < "$state_file"
    fi
    if [[ $last_epoch -le 0 ]]; then
        measured=0; unmeasured_why="no completed check recorded"
    elif [[ $(( now_epoch - last_epoch )) -gt 172800 ]]; then
        measured=0; unmeasured_why="last completed check older than 48h (STALE): see journalctl -u nftban-rbl-check"
    elif [[ $recorded_count -eq 0 ]]; then
        measured=0; unmeasured_why="no result recorded for this host"
    fi

    # Timer status
    if systemctl is-active nftban-rbl-check.timer &>/dev/null 2>&1; then
        timer_status="active"
        timer_next=$(systemctl show nftban-rbl-check.timer --property=NextElapseUSecRealtime 2>/dev/null | cut -d= -f2 | head -c 19 || echo "")
    elif systemctl is-enabled nftban-rbl-check.timer &>/dev/null 2>&1; then
        timer_status="enabled (not active)"
    else
        timer_status="disabled"
    fi

    # Count monitored IPs (auto-discovered). v1.220.0: the EXACT scheduled-check
    # input — the status projection == the RBL projection == what the timer checks.
    # No separate status discoverer, no inline `ip … addr show`.
    local monitored_ipv4=0 monitored_ipv6=0
    # v1.239 (BUG-RBL-ENABLED-HAS-FIVE-READERS): enabled comes from THE shared module rule
    # (lib/module_authority.sh: main.conf < main.conf.local < nftban.conf.local, nftban_bool_is_true),
    # the answer `nftban status` and `nftban health` give. It compared the sourced value to exactly
    # "YES", so "true"/"1"/"on" showed DISABLED here while the other surfaces said enabled.
    # Unresolved (config absent/unreadable, authority not loadable) = UNKNOWN, never DISABLED.
    local _rbl_en="UNKNOWN" _rbl_rc=3
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${_NFTBAN_RBL_LIB_DIR}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    case "$_rbl_rc" in 0) _rbl_en="YES" ;; 1) _rbl_en="NO" ;; esac
    if [[ "$_rbl_en" == "YES" ]]; then
        local _mon_ip
        while IFS= read -r _mon_ip; do
            [[ -z "$_mon_ip" ]] && continue
            if [[ "$_mon_ip" == *:* ]]; then
                monitored_ipv6=$((monitored_ipv6 + 1))
            else
                monitored_ipv4=$((monitored_ipv4 + 1))
            fi
        done < <(nftban_rbl_get_public_ips)
    fi
    local monitored_total=$((monitored_ipv4 + monitored_ipv6))

    # Brief mode (one-line)
    if [[ "$format" == "brief" ]]; then
        if [[ "$_rbl_en" == "UNKNOWN" ]]; then
            echo "RBL: UNKNOWN (rbl config missing or unreadable)"
        elif [[ "$_rbl_en" == "YES" ]]; then
            if [[ $measured -eq 0 ]]; then
                echo "RBL: ENABLED — result Unavailable (${unmeasured_why}) — ${provider_count} providers — last check: ${last_check_ago:-never}"
            elif [[ $listed_count -gt 0 ]]; then
                echo "RBL: ENABLED — ${listed_count} IP(s) BLACKLISTED — ${provider_count} providers — last check: ${last_check_ago:-never}"
            elif [[ $degraded_count -gt 0 ]]; then
                echo "RBL: ENABLED — NOT fully verified (${degraded_count} IP(s) degraded) — ${provider_count} providers — last check: ${last_check_ago:-never}"
            else
                echo "RBL: ENABLED — clean — ${provider_count} providers — last check: ${last_check_ago:-never}"
            fi
        else
            echo "RBL: DISABLED (enable with: nftban rbl enable)"
        fi
        return 0
    fi

    # v1.240: one verdict for every format: unavailable (no valid measurement) / listed /
    # degraded / clean. Lane rbl3: the owner wording for "no valid measurement" is Unavailable.
    local result="clean"
    if [[ $measured -eq 0 ]]; then result="unavailable"
    elif [[ $listed_count -gt 0 ]]; then result="listed"
    elif [[ $degraded_count -gt 0 ]]; then result="degraded"
    fi

    if [[ "$format" == "json" ]]; then
        if command -v jq &>/dev/null; then
            jq -n \
                --arg enabled "$_rbl_en" \
                --arg result "$result" \
                --argjson degraded_count "$degraded_count" \
                --arg last_check "$last_check" \
                --arg last_check_ago "${last_check_ago:-}" \
                --argjson cached_ips "$cache_count" \
                --argjson cache_ttl "${NFTBAN_RBL_CACHE_TTL}" \
                --argjson provider_count "$provider_count" \
                --argjson listed_count "$listed_count" \
                --arg timer_status "$timer_status" \
                --arg timer_next "${timer_next:-}" \
                --argjson monitored_ipv4 "$monitored_ipv4" \
                --argjson monitored_ipv6 "$monitored_ipv6" \
                '{
                    enabled: (if $enabled == "UNKNOWN" then null else ($enabled == "YES") end),
                    last_check: $last_check,
                    last_check_ago: $last_check_ago,
                    cached_ips: $cached_ips,
                    cache_ttl_hours: $cache_ttl,
                    provider_count: $provider_count,
                    listed_count: $listed_count,
                    degraded_count: $degraded_count,
                    result: $result,
                    timer_status: $timer_status,
                    timer_next: $timer_next,
                    monitored_ipv4: $monitored_ipv4,
                    monitored_ipv6: $monitored_ipv6
                }'
        else
            echo "{"
            echo "  \"enabled\": \"${_rbl_en}\","
            echo "  \"last_check\": \"$last_check\","
            echo "  \"cached_ips\": $cache_count,"
            echo "  \"cache_ttl_hours\": ${NFTBAN_RBL_CACHE_TTL},"
            echo "  \"provider_count\": $provider_count,"
            echo "  \"listed_count\": $listed_count,"
            echo "  \"degraded_count\": $degraded_count,"
            echo "  \"result\": \"$result\""
            echo "}"
        fi
    else
        echo "RBL Monitoring Status"
        echo "─────────────────────────────────────────────────────────"
        echo "  Module:       RBL (Self-IP reputation monitoring)"
        echo "  Enabled:      ${_rbl_en}$([[ "$_rbl_en" == UNKNOWN ]] && echo ' (rbl config missing or unreadable)')"
        if [[ "$_rbl_en" == "NO" ]]; then
            echo "                (enable with: nftban rbl enable)"
        fi
        echo "  Timer:        $timer_status"
        [[ -n "$timer_next" ]] && echo "                (next: $timer_next)"
        echo "  Last Check:   ${last_check}${last_check_ago:+ ($last_check_ago)}"
        echo "  Providers:    $provider_count active"
        echo "  Monitored:    $monitored_total IPs ($monitored_ipv4 IPv4, $monitored_ipv6 IPv6)"
        case "$result" in
            unavailable) echo "  Blacklisted:  Unavailable — no valid measurement (${unmeasured_why})"
                      [[ $listed_count -gt 0 ]] && echo "                (last recorded: $listed_count listed)" ;;
            listed)   echo "  Blacklisted:  $listed_count (run 'nftban rbl check' for details)"
                      [[ $degraded_count -gt 0 ]] && echo "                ($degraded_count other IP(s) NOT fully verified: degraded)" ;;
            degraded) echo "  Blacklisted:  0 listed, $degraded_count IP(s) NOT fully verified (degraded; not clean)" ;;
            *)        echo "  Blacklisted:  0" ;;
        esac
        echo "  Cache:        $cache_count entries (${NFTBAN_RBL_CACHE_TTL}h TTL)"
        echo ""
        echo "  Scope:        advisory reputation monitoring (observe-only), not firewall blocking"
        echo "                a DNSBL check cannot determine a provider-specific Proofpoint/iCloud bounce"
    fi
}

# =============================================================================
# OBSERVABILITY COUNTERS (P1.5 — v1.29.0)
# =============================================================================

nftban_rbl_update_counters() {
    # Update RBL observability counters after a check run
    # Args: $1 = listed_count
    #       $2 = clean_count
    #       $3 = timeout_count
    #       $4 = duration_ms (optional)

    local listed="${1:-0}"
    local clean="${2:-0}"
    local timeout="${3:-0}"
    local duration_ms="${4:-0}"
    local counters_file="${NFTBAN_RBL_CACHE_DIR}/counters.dat"
    local total=$((listed + clean + timeout))

    # Load existing counters
    local prev_total_checks=0 prev_total_listed=0 prev_total_timeouts=0
    if [[ -f "$counters_file" ]]; then
        prev_total_checks=$(grep "^total_checks=" "$counters_file" 2>/dev/null | cut -d= -f2 || echo 0)
        prev_total_listed=$(grep "^total_listed=" "$counters_file" 2>/dev/null | cut -d= -f2 || echo 0)
        prev_total_timeouts=$(grep "^total_timeouts=" "$counters_file" 2>/dev/null | cut -d= -f2 || echo 0)
    fi

    # Write updated counters
    mkdir -p "$NFTBAN_RBL_CACHE_DIR" 2>/dev/null || true
    cat > "$counters_file" <<EOF
total_checks=$((prev_total_checks + total))
total_listed=$((prev_total_listed + listed))
total_timeouts=$((prev_total_timeouts + timeout))
last_run_checks=$total
last_run_listed=$listed
last_run_timeouts=$timeout
last_duration_ms=$duration_ms
last_run_timestamp=$(date -Iseconds 2>/dev/null || date)
EOF

    nftban_rbl_log "INFO" "CHECK: total=$total listed=$listed clean=$clean timeout=$timeout duration=${duration_ms}ms"
}

nftban_rbl_get_counters() {
    # Get current observability counters
    # Args: $1 = format (text|json)
    local format="${1:-text}"
    local counters_file="${NFTBAN_RBL_CACHE_DIR}/counters.dat"

    if [[ ! -f "$counters_file" ]]; then
        if [[ "$format" == "json" ]]; then
            echo '{"total_checks":0,"total_listed":0,"total_timeouts":0}'
        else
            echo "No counter data (run 'nftban rbl check' first)"
        fi
        return 0
    fi

    if [[ "$format" == "json" ]]; then
        # Convert key=value to JSON
        echo "{"
        local first=1
        while IFS='=' read -r key value; do
            [[ -z "$key" ]] && continue
            [[ $first -eq 0 ]] && echo ","
            if [[ "$value" =~ ^[0-9]+$ ]]; then
                echo -n "  \"$key\": $value"
            else
                echo -n "  \"$key\": \"$value\""
            fi
            first=0
        done < "$counters_file"
        echo ""
        echo "}"
    else
        echo "RBL Observability Counters"
        echo "─────────────────────────────────────────────────────────"
        while IFS='=' read -r key value; do
            [[ -z "$key" ]] && continue
            printf "  %-20s  %s\n" "$key" "$value"
        done < "$counters_file"
    fi
}

# Export functions for use by CLI module
export -f nftban_rbl_get_public_ips
export -f nftban_rbl_get_critical_ips
export -f nftban_rbl_is_public_ip
export -f nftban_rbl_check_ip
export -f nftban_rbl_cache_purge
export -f nftban_rbl_cache_get
export -f nftban_rbl_cache_set
export -f nftban_rbl_status
export -f nftban_rbl_load_providers nftban_rbl_rbls_conf_entries
export -f nftban_rbl_get_severity
export -f nftban_rbl_send_alert
export -f nftban_rbl_send_degraded_alert
export -f nftban_rbl_check_new_listing
export -f nftban_rbl_check_delisting
export -f nftban_rbl_update_state
export -f nftban_rbl_prune_state
export -f nftban_rbl_get_state
export -f nftban_rbl_watchlist_get
export -f nftban_rbl_watchlist_add
export -f nftban_rbl_watchlist_remove
export -f nftban_rbl_watchlist_list
export -f nftban_rbl_check_ip_parallel
export -f nftban_rbl_resolver
export -f nftban_rbl_json_listed_obj
export -f nftban_rbl_json_status_obj
export -f nftban_rbl_log
export -f nftban_rbl_update_counters
export -f nftban_rbl_get_counters
