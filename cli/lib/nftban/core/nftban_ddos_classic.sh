#!/usr/bin/env bash
# shellcheck disable=SC1083  # Braces in nftables syntax are literal, not bash
# =============================================================================
# NFTBan - DDoS Protection Module - CLASSIC MODE
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Standalone DDoS protection using native nftables (no Suricata)
#
# meta:name="nftban_ddos_classic"
# meta:type="core"
# meta:header="DDoS Protection (Classic)"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Pure nftables-based DDoS protection with rate limiting"
# meta:input="IPC commands, nftables metrics"
# meta:output="nftables rules, log entries"
# meta:depends="bash>=4.0,nftables>=0.9.0"
# meta:inventory.files="${NFTBAN_LOG_DIR}/ddos-classic.log"
# meta:inventory.binaries="nft"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/ddos/classic.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# meta:created_date="2025-12-01"
# meta:updated_date="2026-02-07"
# =============================================================================

set -Eeuo pipefail
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/log_append.sh" || true

# =============================================================================
# MODULE GUARD
# =============================================================================

[[ -n "${NFTBAN_DDOS_CLASSIC_LOADED:-}" ]] && return 0
readonly NFTBAN_DDOS_CLASSIC_LOADED=1

# =============================================================================
# LOAD IPC/FRAGMENT LIBRARIES (for single-writer architecture)
# =============================================================================
# These libraries provide fragment rendering and IPC communication with nftband

# Bootstrap path (may be readonly from nftban.conf)
: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_fragment.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_file_utils.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_alert_throttle.sh" 2>/dev/null || true
# v1.229.10 — canonical typed nft probe (PRESENT | ABSENT | CANNOT_READ). The
# penalty-ladder readiness line needs a probe that can say CANNOT_READ; a raw
# `nft list` collapses that into "absent" and would let an unobservable meter
# render as a determination. Loaded with the same tolerant pattern as its
# siblings — the caller guards on `declare -f` and falls back to UNKNOWN.
source "${NFTBAN_LIB_DIR}/lib/nft_probe.sh" 2>/dev/null || true
# v1.233.1: bounded non-whitespace predicate for the replace-preamble read.
# Loaded soft, matching this file's existing tolerance for an absent lib file.
# The fallback body is BYTE-IDENTICAL to the canonical definition in
# lib/shell_predicates.sh. Without it an absent helper returns 127, the predicate
# evaluates FALSE, and a readable table would be silently reported UNKNOWN.
# scripts/ci/check-predicate-loader-authority.sh enforces this pairing.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }

# =============================================================================
# CONFIGURATION LOADING
# =============================================================================

# Load classic mode config
_nftban_ddos_classic_load_config() {
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/classic.conf"
    local local_config="${config_file%.conf}.conf.local"

    # Load base config
    if [[ -f "$config_file" ]]; then
        # shellcheck source=/dev/null
        source "$config_file" || true
    fi

    # Load local overrides (BUG-003 fix: was missing .local support)
    if [[ -f "$local_config" ]]; then
        # shellcheck source=/dev/null
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "$local_config"
    fi

    # Set defaults if not configured
    # v1.60.2: Raised defaults — previous values too tight for production web workloads
    : "${DDOS_CLASSIC_SYN_RATE:=100/second}"
    : "${DDOS_CLASSIC_SYN_BURST:=200}"
    : "${DDOS_CLASSIC_SSH_CONN_LIMIT:=15}"
    : "${DDOS_CLASSIC_HTTP_CONN_LIMIT:=200}"
    : "${DDOS_CLASSIC_HTTPS_CONN_LIMIT:=200}"
    : "${DDOS_CLASSIC_SMTP_CONN_LIMIT:=30}"
    : "${DDOS_CLASSIC_DNS_CONN_LIMIT:=50}"
    : "${DDOS_CLASSIC_GENERIC_CONN_LIMIT:=50}"
    : "${DDOS_CLASSIC_ICMP_RATE:=10/second}"
    : "${DDOS_CLASSIC_ICMP_BURST:=20}"
    : "${DDOS_CLASSIC_ICMPV6_RATE:=10/second}"
    : "${DDOS_CLASSIC_ICMPV6_BURST:=20}"
    : "${DDOS_CLASSIC_UDP_RATE:=100/second}"
    : "${DDOS_CLASSIC_UDP_BURST:=200}"
    : "${DDOS_CLASSIC_PORT_FLOOD_RATE:=50/second}"
    : "${DDOS_CLASSIC_PORT_FLOOD_BURST:=100}"
    : "${DDOS_CLASSIC_AUTO_TUNE:=true}"
    : "${DDOS_CLASSIC_BAN_DURATION_SHORT:=300}"
    : "${DDOS_CLASSIC_BAN_DURATION_MEDIUM:=1800}"
    : "${DDOS_CLASSIC_BAN_DURATION_LONG:=3600}"
    : "${DDOS_CLASSIC_LOG_FILE:=${NFTBAN_LOG_DIR:-/var/log/nftban}/ddos-classic.log}"
    : "${DDOS_CLASSIC_LOG_LEVEL:=INFO}"
    : "${DDOS_CLASSIC_SYN_METER:=ddos_syn_flood}"
    : "${DDOS_CLASSIC_ICMP_METER:=ddos_icmp_flood}"
    : "${DDOS_CLASSIC_UDP_METER:=ddos_udp_flood}"
    : "${DDOS_CLASSIC_BLOCK_SET:=ddos_blocked}"

    # SYNPROXY defaults (disabled by default since v1.60.2 — see classic.conf)
    : "${DDOS_SYNPROXY_ENABLED:=false}"
    : "${DDOS_SYNPROXY_MSS:=1460}"
    : "${DDOS_SYNPROXY_WSCALE:=7}"
    : "${DDOS_SYNPROXY_SACK:=true}"
    : "${DDOS_SYNPROXY_TSTAMP:=true}"
    : "${DDOS_SYNPROXY_PORTS:=80,443,25,587,993,995,3306,5432,6379,27017}"
    : "${DDOS_SYNPROXY_CHAIN:=ddos_synproxy}"
    : "${DDOS_SYNPROXY_LOG_NEW:=false}"
    : "${DDOS_SYNPROXY_LOG_PREFIX:=NFTBAN_SYNPROXY:}"

    # Sanity check defaults (Stage 3 - packet validation)
    : "${DDOS_SANITY_CHAIN:=ddos_sanity}"
    : "${DDOS_SANITY_LOG_INVALID:=false}"
    : "${DDOS_SANITY_LOG_PREFIX:=NFTBAN_SANITY:}"

    # Prefix aggregation defaults (Stage 1.5 - distributed attack detection)
    : "${DDOS_PREFIX_ENABLED:=true}"
    : "${DDOS_PREFIX_IPV4_MASK:=/24}"
    : "${DDOS_PREFIX_IPV6_MASK:=/64}"
    : "${DDOS_PREFIX_SYN_RATE:=100/second}"
    : "${DDOS_PREFIX_SYN_BURST:=200}"
    : "${DDOS_PREFIX_CONN_RATE:=500/second}"
    : "${DDOS_PREFIX_CONN_BURST:=1000}"
    : "${DDOS_PREFIX_METER_SYN:=ddos_prefix_syn}"
    : "${DDOS_PREFIX_METER_CONN:=ddos_prefix_conn}"
    : "${DDOS_PREFIX_CHAIN:=ddos_prefix}"
}

# =============================================================================
# LOGGING
# =============================================================================

_nftban_ddos_classic_log() {
    local level="$1"
    local message="$2"
    local log_file="${DDOS_CLASSIC_LOG_FILE:-${NFTBAN_LOG_DIR:-/var/log/nftban}/ddos-classic.log}"

    # Create log directory if needed
    nftban_make_dir "$(dirname "$log_file")" || true

    # Use timestamp library with graceful fallback
    local timestamp
    if type -t nftban_timestamp_log &>/dev/null; then
        timestamp=$(nftban_timestamp_log)
    else
        timestamp="[$(date '+%Y-%m-%d %H:%M:%S')]"
    fi

    nftban_log_line "$log_file" "${timestamp} [CLASSIC] [$level] $message" || true
}

# =============================================================================
# AUTO-TUNING (Based on System Resources)
# =============================================================================

_nftban_ddos_classic_auto_tune() {
    if [[ "${DDOS_CLASSIC_AUTO_TUNE}" != "true" ]]; then
        return 0
    fi

    local cores
    cores=$(nproc 2>/dev/null || echo 1)

    local mem_kb
    mem_kb=$(grep MemTotal /proc/meminfo 2>/dev/null | awk '{print $2}')
    local mem_gb
    mem_gb=$(( mem_kb / 1024 / 1024 ))

    _nftban_ddos_classic_log "INFO" "Auto-tuning: cores=$cores, mem=${mem_gb}GB"

    # Scale connection limits based on resources
    # v1.60.2: Raised all profiles to avoid false positives
    if [[ $cores -ge 4 && $mem_gb -ge 4 ]]; then
        # High-end system: generous limits for production web servers
        DDOS_CLASSIC_SYN_RATE="200/second"
        DDOS_CLASSIC_SYN_BURST="400"
        DDOS_CLASSIC_HTTP_CONN_LIMIT="300"
        DDOS_CLASSIC_HTTPS_CONN_LIMIT="300"
        _nftban_ddos_classic_log "INFO" "Auto-tune: HIGH profile applied"
    elif [[ $cores -ge 2 && $mem_gb -ge 2 ]]; then
        # Medium system: default limits (already raised in v1.60.2)
        _nftban_ddos_classic_log "INFO" "Auto-tune: MEDIUM profile (defaults)"
    else
        # Low-end system: tighter but still safe limits
        DDOS_CLASSIC_SYN_RATE="50/second"
        DDOS_CLASSIC_SYN_BURST="100"
        DDOS_CLASSIC_HTTP_CONN_LIMIT="100"
        DDOS_CLASSIC_HTTPS_CONN_LIMIT="100"
        DDOS_CLASSIC_SSH_CONN_LIMIT="8"
        _nftban_ddos_classic_log "INFO" "Auto-tune: LOW profile applied"
    fi
}

# =============================================================================
# NFTABLES HELPERS
# =============================================================================

# Check if fragment/IPC libraries are available
_nftban_ddos_classic_has_ipc() {
    type -t nft_fragment_render_ddos_classic &>/dev/null && \
    type -t nft_fragment_apply &>/dev/null
}

# Check if SYNPROXY fragment functions are available
_nftban_ddos_synproxy_has_ipc() {
    type -t nft_fragment_render_synproxy &>/dev/null && \
    type -t nft_fragment_render_synproxy_raw &>/dev/null && \
    type -t nft_fragment_apply &>/dev/null
}

# Check if sanity check fragment functions are available
_nftban_ddos_sanity_has_ipc() {
    type -t nft_fragment_render_ddos_sanity &>/dev/null && \
    type -t nft_fragment_apply &>/dev/null
}

# Check if prefix aggregation fragment functions are available
_nftban_ddos_prefix_has_ipc() {
    type -t nft_fragment_render_ddos_prefix &>/dev/null && \
    type -t nft_fragment_apply &>/dev/null
}

_nftban_ddos_classic_chain_exists() {
    local table="$1"
    local chain="$2"
    nft list chain $table "$chain" &>/dev/null
}

# v1.235 (BUG-DDOS-STATUS-REPORTS-CHAIN-ACTIVE-WITH-ZERO-RULES): the status line for a
# stage whose chain AND input jump exist. Existence is not protection: a daemon stop
# re-applies through a closed IPC listener and leaves ddos_protection/ddos_prefix
# flushed with their jumps kept (lab3 witness 2026-09-24), and status still said
# ENABLED. The rules are counted from `nft -j` (never from text):
#   >0 rules -> ENABLED · 0 rules -> EMPTY, NOT protecting · count unreadable -> UNKNOWN.
# Status path only; the _exists/_jump predicates used by enable/disable are unchanged.
_nftban_ddos_status_stage_line() {
    local label="$1" table="$2" chain="$3" json="" n=""
    # shellcheck disable=SC2086  # $table is "<family> <name>", split on purpose
    if command -v jq >/dev/null 2>&1 && json="$(nft -j list chain $table "$chain" 2>/dev/null)"; then
        n="$(jq -r '[.nftables[]? | select(has("rule"))] | length' < <(printf '%s\n' "$json" 2>/dev/null) 2>/dev/null)" || n=""
    fi
    if [[ ! "$n" =~ ^[0-9]+$ ]]; then
        echo "  ${label}: UNKNOWN (chain + jump present; rule count unreadable)"
    elif (( n == 0 )); then
        echo "  ${label}: EMPTY (chain + jump present, 0 rules: NOT protecting; run 'nftban ddos enable')"
    else
        echo "  ${label}: ENABLED (chain + jump active, ${n} rules)"
    fi
}

_nftban_ddos_classic_jump_exists() {
    local table="$1"
    local chain="$2"
    nft list chain $table input 2>/dev/null | grep "jump $chain" >/dev/null 2>&1
}

_nftban_ddos_synproxy_chain_exists() {
    local table="$1"
    local chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"
    nft list chain $table "$chain" &>/dev/null
}

_nftban_ddos_sanity_chain_exists() {
    local table="$1"
    local chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"
    nft list chain $table "$chain" &>/dev/null
}

_nftban_ddos_prefix_chain_exists() {
    local table="$1"
    local chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"
    nft list chain $table "$chain" &>/dev/null
}

# =============================================================================
# v1.233.1 — OBSERVED, IDEMPOTENT STAGE REMOVAL (DDoS enable/disable transaction)
# =============================================================================
# Each `_remove_via_ipc` used to apply its cleanup fragment and, when that FAILED,
# print "WARNING: Failed to apply ... cleanup" and RETURN 0 — and classic_disable
# added `|| true` on top. With IPC down, lab3 (v1.233.0) printed four such
# warnings, then "✅ DDoS Protection DISABLED" rc 0, while 9 DROP rules per
# family (ddos_sanity 5 + ddos_penalty 4, ip and ip6) stayed jumped from input.
#   A CHILD FAILURE MAY NEVER BECOME PARENT SUCCESS.
# The cleanup fragments also flushed BOTH families unconditionally, and `flush
# chain` on a chain that does not exist rejects the whole `nft -f` — so a real
# failure and "nothing to remove" were indistinguishable, and a disable that
# propagated the result would fail on every host where a stage was never
# projected (synproxy is off by default). Each family is now OBSERVED first
# through the typed query (nft_fragment_observe_chain):
#   ABSENT, or PRESENT with 0 rules -> already the requested end state, no write
#   PRESENT with rules              -> flushed through the sanctioned IPC writer
#   UNMEASURED                      -> REFUSE (rc 1): absent != unobservable
# Only a successful query may decide that nothing needs removing. The
# transaction re-verifies the kernel afterwards (nftban_ddos.sh
# _nftban_ddos_kernel_observe); these functions only do not lie about the step.

# _nftban_ddos_stage_remove <label> <chain> <cleanup-renderer>
# Sets _NFTBAN_DDOS_STAGE_FLUSHED to the table specs it flushed (one per line).
_nftban_ddos_stage_remove() {
    local label="$1" chain="$2" renderer="$3" spec fam tbl path
    local -a flush_tables=()
    _NFTBAN_DDOS_STAGE_FLUSHED=""
    if ! declare -F nft_fragment_observe_chain >/dev/null 2>&1 \
       || ! declare -F "$renderer" >/dev/null 2>&1; then
        echo "  ERROR: ${label}: observation or cleanup authority unavailable — cannot establish what to remove." >&2
        _nftban_ddos_classic_log "ERROR" "${label} removal refused: authority unavailable"
        return 1
    fi
    for spec in "${DDOS_NFT_TABLE_IPV4:-ip nftban}" "${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"; do
        IFS=' ' read -r fam tbl <<<"$spec"
        if ! nft_fragment_observe_chain "$fam" "$tbl" "$chain"; then
            echo "  ERROR: ${label}: cannot observe ${fam} ${tbl} ${chain} (${NFT_FRAGMENT_OBS_REASON}) — removal UNMEASURED." >&2
            _nftban_ddos_classic_log "ERROR" "${label} removal refused: ${fam} ${tbl} ${chain} unobservable (${NFT_FRAGMENT_OBS_REASON})"
            return 1
        fi
        if [[ "$NFT_FRAGMENT_OBS_STATE" == "PRESENT" ]] && (( NFT_FRAGMENT_OBS_RULES > 0 )); then
            flush_tables+=("$spec")
        fi
    done
    if (( ${#flush_tables[@]} == 0 )); then
        echo "     ${label}: already absent or empty in every family (verified by query)"
        return 0
    fi
    path="$("$renderer" "${flush_tables[@]}")" || {
        echo "  ERROR: ${label}: failed to render the cleanup fragment — its rules are still in the kernel." >&2
        return 1
    }
    if ! nft_fragment_apply "$path"; then
        echo "  ERROR: ${label}: cleanup apply FAILED — its rules are still in the kernel." >&2
        _nftban_ddos_classic_log "ERROR" "${label} cleanup apply failed (${flush_tables[*]})"
        return 1
    fi
    _NFTBAN_DDOS_STAGE_FLUSHED="$(printf '%s\n' "${flush_tables[@]}")"
    echo "     ${label}: flushed (${#flush_tables[@]} table(s))"
    return 0
}

# _nftban_ddos_raw_notrack_count <family> — count nftban's SYNPROXY notrack rules
# in <family> raw prerouting. Sets _NFTBAN_DDOS_RAW_N; returns 1 when UNMEASURED
# (an absent raw table is a measured 0).
_nftban_ddos_raw_notrack_count() {
    local fam="$1" line n=0
    _NFTBAN_DDOS_RAW_N=""
    declare -F nft_fragment_observe_chain >/dev/null 2>&1 || return 1
    nft_fragment_observe_chain "$fam" raw prerouting || return 1
    if [[ "$NFT_FRAGMENT_OBS_STATE" == "PRESENT" ]]; then
        while IFS= read -r line; do
            [[ "$line" == *'"SYNPROXY:'* ]] && n=$((n + 1))
        done <<<"$NFT_FRAGMENT_OBS_TEXT"
    fi
    _NFTBAN_DDOS_RAW_N="$n"
    return 0
}

# =============================================================================
# SANITY CHECK SETUP (Fragment+IPC approach) - Stage 3
# =============================================================================

_nftban_ddos_sanity_setup_via_ipc() {
    if ! _nftban_ddos_sanity_has_ipc; then
        echo "  WARNING: Sanity check fragment functions not available"
        return 1
    fi

    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"

    echo "  Setting up sanity check protection (Stage 3)..."

    # Render and apply sanity check fragment
    local fragment_path
    fragment_path=$(nft_fragment_render_ddos_sanity) || {
        echo "  ERROR: Failed to render sanity check fragment"
        return 1
    }
    echo "     Fragment: $fragment_path"

    if ! nft_fragment_apply "$fragment_path"; then
        echo "  ERROR: Failed to apply sanity check rules"
        return 1
    fi
    echo "     Applied sanity check rules"

    # Add jump rules if not present
    if ! _nftban_ddos_classic_jump_exists "$table_v4" "$chain"; then
        local jump_path
        jump_path=$(nft_fragment_render_ddos_sanity_jump) || {
            echo "  ERROR: Failed to render sanity check jump fragment"
            return 1
        }
        if nft_fragment_apply "$jump_path"; then
            echo "     Added sanity check jump rules to input chains"
        fi
    else
        echo "     Sanity check jump rules already present"
    fi

    _nftban_ddos_classic_log "INFO" "Sanity check protection enabled (log_invalid=${DDOS_SANITY_LOG_INVALID})"
    return 0
}

_nftban_ddos_sanity_remove_via_ipc() {
    # v1.233.1: observed + idempotent; the result is propagated (see above).
    if ! _nftban_ddos_sanity_has_ipc; then
        echo "  ERROR: sanity check cleanup authority unavailable — cannot remove the sanity stage." >&2
        return 1
    fi
    echo "  Removing sanity check protection..."
    _nftban_ddos_stage_remove "sanity" "${DDOS_SANITY_CHAIN:-ddos_sanity}" \
        nft_fragment_render_ddos_sanity_cleanup || return 1
    _nftban_ddos_classic_log "INFO" "Sanity check stage removed or already empty (verified by query)"
    return 0
}

# =============================================================================
# SYNPROXY SETUP (Fragment+IPC approach)
# =============================================================================

_nftban_ddos_synproxy_setup_via_ipc() {
    if [[ "${DDOS_SYNPROXY_ENABLED}" != "true" ]]; then
        echo "  SYNPROXY: Disabled (DDOS_SYNPROXY_ENABLED=false)"
        # v1.60.2: Clean up stale SYNPROXY rules from previous installs where
        # it was enabled by default. Prevents leftover notrack rules causing
        # connection resets after upgrade.
        _nft_cleanup_synproxy_raw 2>/dev/null || true
        return 0
    fi

    if ! _nftban_ddos_synproxy_has_ipc; then
        echo "  WARNING: SYNPROXY fragment functions not available"
        return 1
    fi

    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"

    echo "  Setting up SYNPROXY protection..."

    # Step 1: Apply raw table rules (notrack for SYN packets)
    # v1.60.2 FIX: Clean stale notrack rules BEFORE adding new ones to prevent
    # duplicates accumulating across reloads (causes connection resets on OLS/LiteSpeed)
    _nft_cleanup_synproxy_raw
    local raw_path
    raw_path=$(nft_fragment_render_synproxy_raw) || {
        echo "  ERROR: Failed to render SYNPROXY raw fragment"
        return 1
    }
    echo "     Raw fragment: $raw_path"

    if ! nft_fragment_apply "$raw_path"; then
        echo "  ERROR: Failed to apply SYNPROXY raw rules"
        return 1
    fi
    echo "     Applied SYNPROXY notrack rules"

    # Step 2: Apply SYNPROXY chain rules
    local fragment_path
    fragment_path=$(nft_fragment_render_synproxy) || {
        echo "  ERROR: Failed to render SYNPROXY fragment"
        return 1
    }
    echo "     Fragment: $fragment_path"

    if ! nft_fragment_apply "$fragment_path"; then
        echo "  ERROR: Failed to apply SYNPROXY rules"
        return 1
    fi
    echo "     Applied SYNPROXY protection rules"

    # Step 3: Add jump rules if not present
    if ! _nftban_ddos_classic_jump_exists "$table_v4" "$chain"; then
        local jump_path
        jump_path=$(nft_fragment_render_synproxy_jump) || {
            echo "  ERROR: Failed to render SYNPROXY jump fragment"
            return 1
        }
        if nft_fragment_apply "$jump_path"; then
            echo "     Added SYNPROXY jump rules to input chains"
        fi
    else
        echo "     SYNPROXY jump rules already present"
    fi

    _nftban_ddos_classic_log "INFO" "SYNPROXY protection enabled (MSS=${DDOS_SYNPROXY_MSS}, WSCALE=${DDOS_SYNPROXY_WSCALE})"
    return 0
}

_nftban_ddos_synproxy_remove_via_ipc() {
    # v1.233.1: observed + idempotent; the result is propagated (see above).
    # The raw-table notrack rules are part of this stage: the cleanup fragment
    # only flushes ddos_synproxy and its own comment defers raw prerouting to
    # _nft_cleanup_synproxy_raw — which this path never called, so a disable left
    # nftban's "SYNPROXY: notrack SYN" rules in raw prerouting.
    if ! _nftban_ddos_synproxy_has_ipc; then
        echo "  ERROR: SYNPROXY cleanup authority unavailable — cannot remove the SYNPROXY stage." >&2
        return 1
    fi
    echo "  Removing SYNPROXY protection..."
    local rc=0 fam
    _nftban_ddos_stage_remove "synproxy" "${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}" \
        nft_fragment_render_synproxy_cleanup || rc=1
    for fam in ip ip6; do
        if ! _nftban_ddos_raw_notrack_count "$fam"; then
            echo "  ERROR: synproxy: cannot observe ${fam} raw prerouting (${NFT_FRAGMENT_OBS_REASON}) — notrack removal UNMEASURED." >&2
            rc=1; continue
        fi
        (( _NFTBAN_DDOS_RAW_N > 0 )) || continue
        if ! declare -F _nft_cleanup_synproxy_raw >/dev/null 2>&1; then
            echo "  ERROR: synproxy: raw notrack cleanup unavailable." >&2
            rc=1; break
        fi
        # Per-handle deletes are individually tolerant (fragment authority);
        # absence is VERIFIED right after, never assumed.
        _nft_cleanup_synproxy_raw
        if ! _nftban_ddos_raw_notrack_count "$fam" || (( _NFTBAN_DDOS_RAW_N > 0 )); then
            echo "  ERROR: synproxy: ${_NFTBAN_DDOS_RAW_N:-unmeasured} notrack rule(s) remain in ${fam} raw prerouting." >&2
            rc=1
        fi
    done
    if (( rc != 0 )); then
        _nftban_ddos_classic_log "ERROR" "SYNPROXY stage removal FAILED"
        return 1
    fi
    _nftban_ddos_classic_log "INFO" "SYNPROXY stage removed or already empty (verified by query)"
    return 0
}

# =============================================================================
# v1.233.1 — ONE TRANSACTION FOR REPLACE (flush + stale-set delete + re-add)
# =============================================================================
# BUG-DDOS-DAEMON-SHUTDOWN-RECONCILE-FAILURE-LEAVES-PROTECTION-CHAINS-FLUSHED
# (witnessed lab3 2026-09-24). The prefix and classic setup used to run
#     nft flush chain <table> <chain> 2>/dev/null || true
#     nft delete set  <table> <meter> 2>/dev/null || true
# DIRECTLY, outside the fragment transaction, and only THEN hand the fragment
# to the daemon over IPC. Whenever that IPC apply failed (daemon listener
# already closed during graceful shutdown) ddos_prefix and ddos_protection were
# left EMPTY, with their jumps still in place, for the whole outage — and the
# swallowed rc meant nothing surfaced.
#
#   A REPLACE IS ONE TRANSACTION: EITHER THE NEW RULES, OR THE OLD ONES.
#
# The same flush + delete-stale-set semantics now travel INSIDE the fragment
# that nft applies atomically (the pattern ddos_sanity already uses: flush and
# add in one fragment, lib/nft_fragment.sh). If the apply fails, nothing moved.
#
# The only thing done outside the transaction is a READ: which of the named
# sets currently exist, because `delete set` of an absent set would abort the
# whole transaction. That read is table-scoped and three-state:
#   read OK + name listed      -> emit `delete set` (PRESENT)
#   read OK + name not listed  -> emit nothing     (ABSENT, positive observation)
#   read failed / empty output -> rc 1, emit nothing, caller refuses to mutate
# A wrong answer here can only make the transaction FAIL ATOMICALLY (loud, rc 1,
# old rules intact) — it can never produce a partial state.

# _nftban_ddos_replace_preamble <table> <chain> [set...]
# Prints the in-transaction preamble for ONE family on stdout. rc 1 = UNKNOWN.
_nftban_ddos_replace_preamble() {
    local _table="$1" _chain="$2"
    shift 2
    local _listing="" _rc=0
    _listing=$(nft -t list table $_table 2>/dev/null) || _rc=$?
    if [[ "$_rc" -ne 0 ]] || ! nftban_has_non_whitespace "$_listing"; then
        echo "  ERROR: cannot read ${_table} (rc=${_rc}); existing DDoS sets are UNKNOWN — refusing to build the replace transaction" >&2
        return 1
    fi

    # Names of every set-like object in THIS table. nft prints implicit meter
    # sets as `meter NAME {` on some versions, so both spellings count.
    local _present=" " _kw _nm _rest
    while IFS=$' \t' read -r _kw _nm _rest; do
        case "$_kw" in
            set|meter|map) _present+="${_nm} " ;;
        esac
    done < <(printf '%s\n' "$_listing" 2>/dev/null)

    printf 'add chain %s %s\n' "$_table" "$_chain"
    printf 'flush chain %s %s\n' "$_table" "$_chain"
    local _s
    for _s in "$@"; do
        if [[ "$_present" == *" ${_s} "* ]]; then
            printf 'delete set %s %s\n' "$_table" "$_s"
        fi
    done
    return 0
}

# _nftban_ddos_compose_replace_txn <rendered_fragment> <preamble>
# Writes <preamble> + the rendered fragment as ONE file next to the rendered
# fragment and prints its path. The rendered fragment itself is not modified.
_nftban_ddos_compose_replace_txn() {
    local _rendered="$1" _preamble="$2"
    local _body=""
    _body=$(<"$_rendered") || {
        echo "  ERROR: cannot read rendered fragment: $_rendered" >&2
        return 1
    }
    local _txn="${_rendered%.nft}-txn.nft"
    # v1.239.1 S1a: the "# Managed by nftband" line in the first 5 lines is THE marker of a
    # rules.d file rendered by NFTBan (lib/commit_confirm.sh cc_is_rendered_fragment, the same
    # rule as every lib/nft_fragment.sh render). Without it this file, rewritten with a new
    # embedded timestamp by every DDoS re-apply, counted as operator configuration: each
    # `rebuild --confirm` rollback with DDoS on ended INCOMPLETE ("edited after the apply").
    _nft_fragment_write "$_txn" "#!/usr/sbin/nft -f
# Managed by nftband - DO NOT EDIT MANUALLY
# NFTBan v1.233.1 — atomic replace transaction (generated; DO NOT EDIT)
${_preamble}
${_body}" || {
        echo "  ERROR: cannot write replace transaction: $_txn" >&2
        return 1
    }
    printf '%s\n' "$_txn"
}

# =============================================================================
# PREFIX AGGREGATION SETUP (Fragment+IPC approach) - Stage 1.5
# =============================================================================

_nftban_ddos_prefix_setup_via_ipc() {
    if [[ "${DDOS_PREFIX_ENABLED}" != "true" ]]; then
        echo "  Prefix Aggregation: Disabled (DDOS_PREFIX_ENABLED=false)"
        return 0
    fi

    if ! _nftban_ddos_prefix_has_ipc; then
        echo "  WARNING: Prefix aggregation fragment functions not available"
        return 1
    fi

    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_v6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"
    local syn_meter="${DDOS_PREFIX_METER_SYN:-ddos_prefix_syn}"
    local conn_meter="${DDOS_PREFIX_METER_CONN:-ddos_prefix_conn}"

    echo "  Setting up prefix aggregation protection (Stage 1.5)..."

    # Render prefix aggregation fragment
    local fragment_path
    fragment_path=$(nft_fragment_render_ddos_prefix) || {
        echo "  ERROR: Failed to render prefix aggregation fragment"
        return 1
    }
    echo "     Fragment: $fragment_path"

    # v1.233.1: stale meters are replaced INSIDE the applied transaction
    # (flush the referencing rules, delete the stale meter set, re-add) — never
    # by a direct, rc-swallowed flush ahead of an apply that may fail.
    # Meters are stored as sets internally — the flush must precede the delete.
    local pre_v4 pre_v6 txn_path
    pre_v4=$(_nftban_ddos_replace_preamble "$table_v4" "$chain" "$syn_meter" "$conn_meter") || {
        echo "  ERROR: prefix aggregation not applied (existing state unreadable); previous rules left intact"
        return 1
    }
    pre_v6=$(_nftban_ddos_replace_preamble "$table_v6" "$chain" "${syn_meter}6" "${conn_meter}6") || {
        echo "  ERROR: prefix aggregation not applied (existing state unreadable); previous rules left intact"
        return 1
    }
    txn_path=$(_nftban_ddos_compose_replace_txn "$fragment_path" "${pre_v4}
${pre_v6}") || {
        echo "  ERROR: Failed to compose prefix aggregation transaction"
        return 1
    }

    if ! nft_fragment_apply "$txn_path"; then
        echo "  ERROR: Failed to apply prefix aggregation rules (transaction not applied; previous rules left intact)"
        return 1
    fi
    echo "     Applied prefix aggregation rules"

    # Add jump rules if not present
    if ! _nftban_ddos_classic_jump_exists "$table_v4" "$chain"; then
        local jump_path
        jump_path=$(nft_fragment_render_ddos_prefix_jump) || {
            echo "  ERROR: Failed to render prefix aggregation jump fragment"
            return 1
        }
        if nft_fragment_apply "$jump_path"; then
            echo "     Added prefix aggregation jump rules to input chains"
        fi
    else
        echo "     Prefix aggregation jump rules already present"
    fi

    _nftban_ddos_classic_log "INFO" "Prefix aggregation enabled (IPv4=${DDOS_PREFIX_IPV4_MASK}, IPv6=${DDOS_PREFIX_IPV6_MASK})"
    return 0
}

_nftban_ddos_prefix_remove_via_ipc() {
    # v1.233.1: observed + idempotent; the result is propagated (see above).
    if ! _nftban_ddos_prefix_has_ipc; then
        echo "  ERROR: prefix aggregation cleanup authority unavailable — cannot remove the prefix stage." >&2
        return 1
    fi
    echo "  Removing prefix aggregation protection..."
    _nftban_ddos_stage_remove "prefix" "${DDOS_PREFIX_CHAIN:-ddos_prefix}" \
        nft_fragment_render_ddos_prefix_cleanup || return 1
    _nftban_ddos_classic_log "INFO" "Prefix aggregation stage removed or already empty (verified by query)"
    return 0
}

# =============================================================================
# SETUP PROTECTION (Fragment+IPC approach)
# =============================================================================

_nftban_ddos_classic_setup_via_ipc() {
    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_v6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_NFT_CHAIN:-ddos_protection}"
    # syn_meter: the pre-v1.67.1 SYN meter of this chain. Nothing creates it any
    # more; it is listed only so the replace below deletes a leftover copy. The
    # penalty ladder reads ddos_syn_offenders[6] (v1.240), not this name.
    local syn_meter="${DDOS_CLASSIC_SYN_METER:-ddos_syn_flood}"
    local icmp_meter="${DDOS_CLASSIC_ICMP_METER:-ddos_icmp_flood}"
    local udp_meter="${DDOS_CLASSIC_UDP_METER:-ddos_udp_flood}"

    echo "  Setting up Classic DDoS protection via IPC..."

    # Render the fragment with all config values
    local fragment_path
    fragment_path=$(nft_fragment_render_ddos_classic) || {
        echo "  ERROR: Failed to render fragment"
        return 1
    }
    echo "     Fragment: $fragment_path"

    # v1.233.1: stale meters are replaced INSIDE the applied transaction, with
    # the same meters for both families (v1.242: the IPv6 UDP meter was missing, so
    # its addresses kept the old rate after the module was switched on again).
    local pre_v4 pre_v6 txn_path
    pre_v4=$(_nftban_ddos_replace_preamble "$table_v4" "$chain" "$syn_meter" "$icmp_meter" "$udp_meter") || {
        echo "  ERROR: Classic DDoS protection not applied (existing state unreadable); previous rules left intact"
        return 1
    }
    pre_v6=$(_nftban_ddos_replace_preamble "$table_v6" "$chain" "${syn_meter}6" "${icmp_meter}6" "${udp_meter}6") || {
        echo "  ERROR: Classic DDoS protection not applied (existing state unreadable); previous rules left intact"
        return 1
    }
    txn_path=$(_nftban_ddos_compose_replace_txn "$fragment_path" "${pre_v4}
${pre_v6}") || {
        echo "  ERROR: Failed to compose Classic DDoS transaction"
        return 1
    }

    # Apply via IPC — one transaction: new rules, or the old ones untouched
    if ! nft_fragment_apply "$txn_path"; then
        echo "  ERROR: Failed to apply fragment via IPC (transaction not applied; previous rules left intact)"
        return 1
    fi
    echo "     Applied DDoS protection rules"

    # Add jump rules if not present
    if ! _nftban_ddos_classic_jump_exists "$table_v4" "$chain"; then
        local jump_path
        jump_path=$(nft_fragment_render_ddos_classic_jump) || {
            echo "  ERROR: Failed to render jump fragment"
            return 1
        }
        if nft_fragment_apply "$jump_path"; then
            echo "     Added jump rules to input chains"
        fi
    else
        echo "     Jump rules already present"
    fi

    _nftban_ddos_classic_log "INFO" "Classic protection enabled via IPC"
    return 0
}

# =============================================================================
# REMOVE PROTECTION (Fragment+IPC approach)
# =============================================================================

_nftban_ddos_classic_remove_via_ipc() {
    # v1.233.1: observed + idempotent; the result is propagated (see above).
    echo "  Removing Classic DDoS protection via IPC..."
    _nftban_ddos_stage_remove "protection" "${DDOS_NFT_CHAIN:-ddos_protection}" \
        nft_fragment_render_ddos_classic_cleanup || return 1
    _nftban_ddos_classic_log "INFO" "Classic protection stage removed or already empty (verified by query)"
    return 0
}

# _nftban_ddos_penalty_remove_via_ipc — v1.233.1. The penalty ladder used to be
# removed by `nft_fragment_disable_module ddos-penalty 2>/dev/null || true`: the
# lab3 witness kept its 4 DROP rules per family with nothing printed at all.
# Same observed + idempotent removal as the other stages (the cleanup fragment
# flushes the chain and deletes that family's penalty sets in ONE nft
# transaction). Then, as nft_fragment_disable_module did, the now-empty chain's
# jump and the chain itself are removed so no empty jump target is left.
_nftban_ddos_penalty_remove_via_ipc() {
    local chain="${DDOS_PENALTY_CHAIN:-ddos_penalty}" spec fam
    if ! declare -F nft_fragment_render_ddos_penalty_cleanup >/dev/null 2>&1; then
        echo "  ERROR: penalty ladder cleanup authority unavailable — cannot remove the penalty stage." >&2
        return 1
    fi
    echo "  Removing penalty ladder..."
    _nftban_ddos_stage_remove "penalty" "$chain" nft_fragment_render_ddos_penalty_cleanup || return 1
    while IFS= read -r spec; do
        [[ -n "$spec" ]] || continue
        IFS=' ' read -r fam _ <<<"$spec"
        # nftban:rc-suppression-ok: structural hygiene AFTER the penalty rules were flushed by a verified apply; a residual empty chain satisfies the disable postcondition, which the transaction re-verifies by query
        nft_fragment_delete_object "$fam" chain "$chain"
    done <<<"$_NFTBAN_DDOS_STAGE_FLUSHED"
    _nftban_ddos_classic_log "INFO" "Penalty ladder removed or already empty (verified by query)"
    return 0
}

# =============================================================================
# PUBLIC API
# =============================================================================

nftban_ddos_classic_enable() {
    _nftban_ddos_classic_load_config
    _nftban_ddos_classic_auto_tune

    echo ""
    echo "Enabling Classic DDoS Protection..."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # v1.233.1: every stage's result is PROPAGATED. Stage failures used to be
    # WARNINGs ("continuing without packet validation", "Penalty ladder setup
    # failed (non-fatal)") and the enable returned 0, so the reconcile root
    # committed a plan generation for protection that was never projected
    # (the DDoS twin of BUG-PORTSCAN-RECONCILE-COMMITS-GENERATION-ON-FAILED-APPLY).
    # Every stage is still ATTEMPTED — a failed sanity stage must not also cost
    # the rate limits — but a failure of any makes the enable fail.
    local failed=""
    # Use IPC if available (single-writer architecture)
    if _nftban_ddos_classic_has_ipc; then
        # Stage 3: Sanity checks (drop invalid/malformed packets)
        # Applied FIRST to filter garbage before any other processing
        if ! _nftban_ddos_sanity_setup_via_ipc; then
            echo "  ERROR: Sanity check stage FAILED" >&2
            failed="${failed} sanity"
        fi

        echo ""

        # Stage 1: SYNPROXY (kernel-level SYN flood protection)
        # Applied BEFORE rate limiting for maximum efficiency
        if ! _nftban_ddos_synproxy_setup_via_ipc; then
            echo "  ERROR: SYNPROXY stage FAILED" >&2
            failed="${failed} synproxy"
        fi

        echo ""

        # Stage 1.5: Prefix Aggregation (distributed attack detection)
        # Tracks by /24 (IPv4) and /64 (IPv6) to detect botnets
        if ! _nftban_ddos_prefix_setup_via_ipc; then
            echo "  ERROR: Prefix aggregation stage FAILED" >&2
            failed="${failed} prefix"
        fi

        echo ""

        # Stage 2: Classic rate limiting and connection limits
        if ! _nftban_ddos_classic_setup_via_ipc; then
            echo "  ERROR: Classic rate-limiting stage FAILED" >&2
            failed="${failed} protection"
        fi

        echo ""

        # Penalty Ladder: Graduated response sets (populated by maintenance timer)
        if declare -f nft_fragment_enable_module >/dev/null 2>&1; then
            echo "  Setting up Penalty Ladder sets..."
            if nft_fragment_enable_module ddos-penalty; then
                echo "     Penalty ladder: 4-tier sets deployed"
            else
                echo "  ERROR: Penalty ladder stage FAILED" >&2
                failed="${failed} penalty"
            fi
        else
            echo "  ERROR: nft_fragment_enable_module unavailable — penalty ladder not deployed" >&2
            failed="${failed} penalty"
        fi
    else
        echo "  WARNING: IPC not available, DDoS classic cannot be enabled"
        echo "  Ensure nftband daemon is running and nft_fragment.sh is loaded"
        return 1
    fi

    if [[ -n "$failed" ]]; then
        echo "" >&2
        echo "  ERROR: Classic DDoS enable FAILED for stage(s):${failed}" >&2
        _nftban_ddos_classic_log "ERROR" "Classic enable FAILED:${failed}"
        return 1
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Protection Stages:"
    if [[ "${DDOS_SYNPROXY_ENABLED}" == "true" ]]; then
        echo "  Stage 1 - SYNPROXY:"
        echo "    MSS:       ${DDOS_SYNPROXY_MSS}"
        echo "    WSCALE:    ${DDOS_SYNPROXY_WSCALE}"
        echo "    SACK:      ${DDOS_SYNPROXY_SACK}"
        echo "    Timestamp: ${DDOS_SYNPROXY_TSTAMP}"
        echo "    Ports:     ${DDOS_SYNPROXY_PORTS}"
        echo ""
    fi
    if [[ "${DDOS_PREFIX_ENABLED}" == "true" ]]; then
        echo "  Stage 1.5 - Prefix Aggregation:"
        echo "    IPv4 Mask: ${DDOS_PREFIX_IPV4_MASK}"
        echo "    IPv6 Mask: ${DDOS_PREFIX_IPV6_MASK}"
        echo "    SYN Rate:  ${DDOS_PREFIX_SYN_RATE} burst ${DDOS_PREFIX_SYN_BURST}"
        echo "    Conn Rate: ${DDOS_PREFIX_CONN_RATE} burst ${DDOS_PREFIX_CONN_BURST}"
        echo ""
    fi
    echo "  Stage 2 - Rate Limiting:"
    echo "    SYN Rate:  ${DDOS_CLASSIC_SYN_RATE} burst ${DDOS_CLASSIC_SYN_BURST}"
    # v1.231.0 P12-A02 — the ENFORCEMENT limb is now closed, so this wording moves
    # with it. v1.229.10 correctly reported GLOBAL because the shipped rules were
    # `ct count over N` with NO `ip saddr` key. They are now keyed per source:
    #   ct state new tcp dport <p> add @connlimit_<svc>_v4 { ip saddr ct count over N } drop
    # projected from cli/lib/nftban/data/connlimit-services.tsv.
    #
    #   REPORT WHAT THE RULE ACTUALLY KEYS ON, NOT WHAT IT WAS MEANT TO.
    #
    # The rule stayed the authority for this text in BOTH directions: the claim was
    # downgraded when it overstated protection, and is restored only now that the
    # keying is proven — nft --check on 1.0.9 and 1.1.6, and behaviourally measured
    # in netns. At set capacity the limiter FAILS OPEN (measured), so the cap stops
    # applying rather than denying service; see nft-limiter-capacity-policy.tsv.
    # and is NOT touched here — this PR must not change rule semantics.
    echo "    SSH Conn:  max ${DDOS_CLASSIC_SSH_CONN_LIMIT} concurrent PER SOURCE"
    echo "    HTTP Conn: max ${DDOS_CLASSIC_HTTP_CONN_LIMIT} concurrent PER SOURCE"
    # ⛔ MAIL WAS MISSING ENTIRELY (found on lab3). TCP {25,465,587} is enforced
    # per-source by the base MAIL rule exactly like SSH and HTTP, but no operator
    # line reported it — so a surface that is supposed to state the enforcement
    # contract silently omitted one third of it. An unreported control is not a
    # reported control.
    echo "    MAIL Conn: max ${DDOS_CLASSIC_SMTP_CONN_LIMIT} concurrent PER SOURCE (25/465/587)"
    echo "               keyed by source address; one source cannot consume another's allowance"
    echo "    ICMP Rate: ${DDOS_CLASSIC_ICMP_RATE} burst ${DDOS_CLASSIC_ICMP_BURST}"
    echo ""
    echo "  Penalty Ladder:"
    echo "    Tier 1: ${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s} (${DDOS_PENALTY_TIMEOUT_10S:-10s})"
    echo "    Tier 2: ${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m} (${DDOS_PENALTY_TIMEOUT_5M:-5m})"
    echo "    Tier 3: ${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m} (${DDOS_PENALTY_TIMEOUT_5M:-5m})"
    echo "    Tier 4: ${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h} (${DDOS_PENALTY_TIMEOUT_1H:-1h})"
    echo "    Escalate: after ${DDOS_CLASSIC_ESCALATE_THRESHOLD:-3} strikes"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    return 0
}

nftban_ddos_classic_disable() {
    # v1.233.1: the "prevent duplicate disable calls" guard is gone. It made a
    # SECOND call in the same process return 0 without doing anything — e.g. a
    # suricata apply ran classic_disable for exclusivity, and a later teardown in
    # the same transaction was then a silent no-op. Removal is now observed and
    # idempotent, so a repeated call costs queries, not writes.
    _nftban_ddos_classic_load_config

    echo ""
    echo "Disabling Classic DDoS Protection..."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Use IPC if available (single-writer architecture)
    if ! _nftban_ddos_classic_has_ipc; then
        echo "  ERROR: IPC/fragment authority not available — cannot remove the classic DDoS rules." >&2
        return 1
    fi

    # Remove in reverse order of enable. EVERY stage is attempted, so one
    # failure does not leave the others in place, and EVERY result counts.
    local failed=""
    _nftban_ddos_penalty_remove_via_ipc  || failed="${failed} penalty"
    _nftban_ddos_classic_remove_via_ipc  || failed="${failed} protection"
    _nftban_ddos_prefix_remove_via_ipc   || failed="${failed} prefix"
    _nftban_ddos_synproxy_remove_via_ipc || failed="${failed} synproxy"
    _nftban_ddos_sanity_remove_via_ipc   || failed="${failed} sanity"

    if [[ -n "$failed" ]]; then
        echo "  ERROR: classic DDoS teardown FAILED for:${failed} — those rules may still be active." >&2
        _nftban_ddos_classic_log "ERROR" "Classic teardown FAILED:${failed}"
        return 1
    fi
    echo ""
    echo "Classic DDoS teardown step completed (every stage absent or empty by query)"
    echo ""
    return 0
}

nftban_ddos_classic_status() {
    _nftban_ddos_classic_load_config

    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_v6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_NFT_CHAIN:-ddos_protection}"
    local synproxy_chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"
    local sanity_chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"
    local prefix_chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"

    echo ""
    echo "Classic DDoS Protection Status"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Sanity Check Status (Stage 3 - applied first)
    echo ""
    echo "Stage 3 - Sanity Checks (Packet Validation):"
    if _nftban_ddos_sanity_chain_exists "$table_v4"; then
        if _nftban_ddos_classic_jump_exists "$table_v4" "$sanity_chain"; then
            _nftban_ddos_status_stage_line IPv4 "$table_v4" "$sanity_chain"
        else
            echo "  IPv4: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
        fi
        if _nftban_ddos_sanity_chain_exists "$table_v6"; then
            if _nftban_ddos_classic_jump_exists "$table_v6" "$sanity_chain"; then
                _nftban_ddos_status_stage_line IPv6 "$table_v6" "$sanity_chain"
            else
                echo "  IPv6: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
            fi
        else
            echo "  IPv6: DISABLED"
        fi
    else
        echo "  IPv4: DISABLED (chain not found)"
        echo "  IPv6: DISABLED"
    fi

    # SYNPROXY Status
    echo ""
    echo "Stage 1 - SYNPROXY:"
    if [[ "${DDOS_SYNPROXY_ENABLED}" != "true" ]]; then
        echo "  Status: DISABLED (config)"
    elif _nftban_ddos_synproxy_chain_exists "$table_v4"; then
        if _nftban_ddos_classic_jump_exists "$table_v4" "$synproxy_chain"; then
            _nftban_ddos_status_stage_line IPv4 "$table_v4" "$synproxy_chain"
        else
            echo "  IPv4: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
        fi
        if _nftban_ddos_synproxy_chain_exists "$table_v6"; then
            if _nftban_ddos_classic_jump_exists "$table_v6" "$synproxy_chain"; then
                _nftban_ddos_status_stage_line IPv6 "$table_v6" "$synproxy_chain"
            else
                echo "  IPv6: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
            fi
        else
            echo "  IPv6: DISABLED"
        fi
    else
        echo "  IPv4: DISABLED (chain not found)"
        echo "  IPv6: DISABLED"
    fi

    # Prefix Aggregation Status (Stage 1.5)
    echo ""
    echo "Stage 1.5 - Prefix Aggregation:"
    if [[ "${DDOS_PREFIX_ENABLED}" != "true" ]]; then
        echo "  Status: DISABLED (config)"
    elif _nftban_ddos_prefix_chain_exists "$table_v4"; then
        if _nftban_ddos_classic_jump_exists "$table_v4" "$prefix_chain"; then
            _nftban_ddos_status_stage_line IPv4 "$table_v4" "$prefix_chain"
        else
            echo "  IPv4: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
        fi
        if _nftban_ddos_prefix_chain_exists "$table_v6"; then
            if _nftban_ddos_classic_jump_exists "$table_v6" "$prefix_chain"; then
                _nftban_ddos_status_stage_line IPv6 "$table_v6" "$prefix_chain"
            else
                echo "  IPv6: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
            fi
        else
            echo "  IPv6: DISABLED"
        fi
    else
        echo "  IPv4: DISABLED (chain not found)"
        echo "  IPv6: DISABLED"
    fi

    # Classic Rate Limiting Status
    echo ""
    echo "Stage 2 - Rate Limiting:"
    if _nftban_ddos_classic_chain_exists "$table_v4" "$chain"; then
        if _nftban_ddos_classic_jump_exists "$table_v4" "$chain"; then
            _nftban_ddos_status_stage_line IPv4 "$table_v4" "$chain"
        else
            echo "  IPv4: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
        fi
    else
        echo "  IPv4: DISABLED"
    fi

    # IPv6 Status
    if nft list table $table_v6 &>/dev/null; then
        if _nftban_ddos_classic_chain_exists "$table_v6" "$chain"; then
            if _nftban_ddos_classic_jump_exists "$table_v6" "$chain"; then
                _nftban_ddos_status_stage_line IPv6 "$table_v6" "$chain"
            else
                echo "  IPv6: PARTIAL (chain exists but not active — run 'nftban ddos enable')"
            fi
        else
            echo "  IPv6: DISABLED"
        fi
    else
        echo "  IPv6: N/A (table not found)"
    fi

    # Penalty Ladder Status
    echo ""
    echo "Penalty Ladder:"
    local penalty_set="${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}"
    if nft list set $table_v4 "$penalty_set" &>/dev/null; then
        # v1.241 RAT-046 part 3 (OPEN_NFT_TRUTH_AND_COUNT_SINGLE_AUTHORITY): tier
        # entries from the canonical reader (nft -j). `grep -c 'expires'` counted
        # text LINES, and an unreadable set printed 0; now UNKNOWN when unreadable.
        local count_10s=UNKNOWN count_5m=UNKNOWN count_drop=UNKNOWN count_ban=UNKNOWN _pl_fam _pl_tbl
        if ! declare -f nftban_nft_count_set >/dev/null 2>&1; then
            # shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_schema.sh" 2>/dev/null || true
        fi
        _pl_fam="${table_v4%% *}"; _pl_tbl="${table_v4##* }"
        if declare -f nftban_nft_count_set >/dev/null 2>&1; then
            count_10s=$(nftban_nft_count_set "$_pl_fam" "$_pl_tbl" "${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}")
            count_5m=$(nftban_nft_count_set "$_pl_fam" "$_pl_tbl" "${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m}")
            count_drop=$(nftban_nft_count_set "$_pl_fam" "$_pl_tbl" "${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m}")
            count_ban=$(nftban_nft_count_set "$_pl_fam" "$_pl_tbl" "${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h}")
        fi
        # v1.229.10 — "DEPLOYED" used to be printed on SET EXISTENCE ALONE
        # (the `nft list set` gate above). Existence of the penalty sets says
        # nothing about whether the ladder can operate: the sets are filled by
        # nftban_ddos_penalty_scan(), which runs ONLY from the maintenance timer
        # (cron/maintenance.sh:1001) and takes its offender input from the SYN
        # flood meter. If the scanner never runs, or the meter is absent, the
        # ladder is present and permanently idle — autoban never fires — while
        # the operator was told DEPLOYED.
        #
        #   OBJECT PRESENT != PRODUCER LIVE != FUNCTIONAL ENFORCEMENT PATH.
        #   CONFIGURED/INSTALLED != FUNCTIONALLY DEPLOYED.
        #
        # This reports the axes separately. It does NOT repair starvation: if the
        # ladder cannot receive the events it needs, the report says exactly that.
        local _pl_prod="UNKNOWN" _pl_input="UNKNOWN"
        if command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet nftban-maintenance.timer 2>/dev/null; then
                _pl_prod="LIVE"
            elif systemctl list-unit-files nftban-maintenance.timer >/dev/null 2>&1; then
                _pl_prod="NOT_RUNNING"
            else
                _pl_prod="ABSENT"
            fi
        fi
        # Use the CANONICAL typed probe, not a raw `nft list`. It already returns
        # the exact three-valued verdict this readiness line needs
        # (PRESENT | ABSENT | CANNOT_READ) and keeps its diagnostics — an untyped
        # probe would collapse "cannot read" into "absent", which is the very
        # failure this block exists to avoid.
        #   ABSENT_QUERY != RESOURCE_ABSENT.
        # Called in CONDITIONAL context so its rc cannot trip the caller's set -e,
        # and NEVER in a subshell, which would discard the diagnostic variables.
        # v1.240: the input is the ddos_syn_offenders set of EACH family (the
        # probe used to look for ddos_syn_flood, which nothing creates). Both
        # must be PRESENT; any family ABSENT -> ABSENT; any unreadable -> UNKNOWN.
        local _pl_missing=""
        if declare -f nftban_nft_probe_set >/dev/null 2>&1; then
            local _pt _fam _tbl _ps _v4in="UNKNOWN" _v6in="UNKNOWN"
            for _pt in "${table_v4}|ddos_syn_offenders|_v4in" "${table_v6}|ddos_syn_offenders6|_v6in"; do
                IFS='|' read -r _fam _ps _tbl <<< "$_pt"
                local _vn="$_tbl"
                _tbl="${_fam##* }"; _fam="${_fam%% *}"
                if nftban_nft_probe_set "$_fam" "$_tbl" "$_ps" 2>/dev/null; then
                    case "${NFTBAN_NFT_PROBE_VERDICT:-}" in
                        "${NFTBAN_NFT_PROBE_PRESENT:-PRESENT}") printf -v "$_vn" '%s' "PRESENT" ;;
                        "${NFTBAN_NFT_PROBE_ABSENT:-ABSENT}")   printf -v "$_vn" '%s' "ABSENT"
                                                                _pl_missing+=" ${_fam} ${_tbl} ${_ps}" ;;
                    esac
                fi
                # rc=1 means CANNOT_READ -> stays UNKNOWN. No else branch: an
                # unreadable probe must never resolve to a determination.
            done
            if [[ "$_v4in" == "PRESENT" && "$_v6in" == "PRESENT" ]]; then
                _pl_input="PRESENT"
            elif [[ "$_v4in" == "ABSENT" || "$_v6in" == "ABSENT" ]]; then
                _pl_input="ABSENT"
            fi
        fi
        # An unobservable producer or input is UNKNOWN and must never render as
        # the favourable state.
        if [[ "$_pl_prod" == "LIVE" && "$_pl_input" == "PRESENT" ]]; then
            echo "  Status: DEPLOYED (sets present · penalty scanner LIVE · ladder input readable)"
        elif [[ "$_pl_prod" == "UNKNOWN" || "$_pl_input" == "UNKNOWN" ]]; then
            echo "  Status: PRESENT — readiness UNKNOWN (scanner=${_pl_prod}, input=${_pl_input}); autoban operation NOT established"
        else
            local _pl_cause=""
            [[ "$_pl_prod" != "LIVE" ]] && \
                _pl_cause="penalty scanner does not run (nftban-maintenance.timer is ${_pl_prod})"
            [[ "$_pl_input" != "PRESENT" ]] && \
                _pl_cause="${_pl_cause:+${_pl_cause}; }no offender input (set${_pl_missing} ABSENT; run: nftban ddos reload)"
            echo "  Status: PRESENT but STARVED — sets exist, autoban will NOT fire (scanner=${_pl_prod}, input=${_pl_input})"
            echo "  penalty ladder: NOT WORKING — ${_pl_cause}"
        fi
        # v1.240 (owner 2026-12-07): a full input set (65,535 sources) stops
        # recording NEW flooding sources; traffic is not affected. Say so.
        local _pl_cov=""
        if [[ "$_pl_input" == "PRESENT" ]]; then
            _pl_cov=$(_nftban_ddos_penalty_input_coverage "$table_v4" "$table_v6")
            if [[ -n "$_pl_cov" ]]; then
                echo "  penalty ladder input coverage: REDUCED — ${_pl_cov}; new flooding sources are not recorded until entries expire (traffic is not affected)"
            fi
        fi
        echo "  Tier 1 (limit 10s): ${count_10s} IPs"
        echo "  Tier 2 (limit 5m):  ${count_5m} IPs"
        echo "  Tier 3 (drop 5m):   ${count_drop} IPs"
        echo "  Tier 4 (ban 1h):    ${count_ban} IPs"
        # v1.240 (owner 2026-12-07): UDP has no ladder input.
        echo "  UDP rate limiting active · excess packets dropped · no source-IP escalation"
    else
        echo "  Status: NOT DEPLOYED (run 'nftban ddos enable')"
    fi

    echo ""
    echo "Configuration:"
    echo "  SYNPROXY:"
    echo "    Enabled:   ${DDOS_SYNPROXY_ENABLED}"
    echo "    MSS:       ${DDOS_SYNPROXY_MSS}"
    echo "    WSCALE:    ${DDOS_SYNPROXY_WSCALE}"
    echo "    SACK:      ${DDOS_SYNPROXY_SACK}"
    echo "    Timestamp: ${DDOS_SYNPROXY_TSTAMP}"
    echo "    Ports:     ${DDOS_SYNPROXY_PORTS}"
    echo ""
    echo "  Prefix Aggregation:"
    echo "    Enabled:   ${DDOS_PREFIX_ENABLED}"
    echo "    IPv4 Mask: ${DDOS_PREFIX_IPV4_MASK}"
    echo "    IPv6 Mask: ${DDOS_PREFIX_IPV6_MASK}"
    echo "    SYN Rate:  ${DDOS_PREFIX_SYN_RATE} burst ${DDOS_PREFIX_SYN_BURST}"
    echo "    Conn Rate: ${DDOS_PREFIX_CONN_RATE} burst ${DDOS_PREFIX_CONN_BURST}"
    echo ""
    echo "  Rate Limiting:"
    echo "    SYN Rate:  ${DDOS_CLASSIC_SYN_RATE} burst ${DDOS_CLASSIC_SYN_BURST}"
    # v1.231.0 P12-A02 — the ENFORCEMENT limb is now closed, so this wording moves
    # with it. v1.229.10 correctly reported GLOBAL because the shipped rules were
    # `ct count over N` with NO `ip saddr` key. They are now keyed per source:
    #   ct state new tcp dport <p> add @connlimit_<svc>_v4 { ip saddr ct count over N } drop
    # projected from cli/lib/nftban/data/connlimit-services.tsv.
    #
    #   REPORT WHAT THE RULE ACTUALLY KEYS ON, NOT WHAT IT WAS MEANT TO.
    #
    # The rule stayed the authority for this text in BOTH directions: the claim was
    # downgraded when it overstated protection, and is restored only now that the
    # keying is proven — nft --check on 1.0.9 and 1.1.6, and behaviourally measured
    # in netns. At set capacity the limiter FAILS OPEN (measured), so the cap stops
    # applying rather than denying service; see nft-limiter-capacity-policy.tsv.
    # and is NOT touched here — this PR must not change rule semantics.
    echo "    SSH Conn:  max ${DDOS_CLASSIC_SSH_CONN_LIMIT} concurrent PER SOURCE"
    echo "    HTTP Conn: max ${DDOS_CLASSIC_HTTP_CONN_LIMIT} concurrent PER SOURCE"
    # ⛔ MAIL WAS MISSING ENTIRELY (found on lab3). TCP {25,465,587} is enforced
    # per-source by the base MAIL rule exactly like SSH and HTTP, but no operator
    # line reported it — so a surface that is supposed to state the enforcement
    # contract silently omitted one third of it. An unreported control is not a
    # reported control.
    echo "    MAIL Conn: max ${DDOS_CLASSIC_SMTP_CONN_LIMIT} concurrent PER SOURCE (25/465/587)"
    echo "               keyed by source address; one source cannot consume another's allowance"
    echo "    ICMP Rate: ${DDOS_CLASSIC_ICMP_RATE} burst ${DDOS_CLASSIC_ICMP_BURST}"
    echo "    Auto-tune: ${DDOS_CLASSIC_AUTO_TUNE}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    return 0
}

# =============================================================================
# HIGH ATTRIBUTION BAN API (Stage 4) - v1.18.0 IPC-ONLY
# =============================================================================
# These functions use IPC to communicate with nftband daemon.
# Direct nft commands are ONLY used for verification (read-only).

# Convert human-readable timeout (1h, 30m, etc.) to seconds
_nftban_ddos_timeout_to_seconds() {
    local timeout="$1"
    local value="${timeout%[smhd]}"
    local unit="${timeout: -1}"

    case "$unit" in
        s) echo "$value" ;;
        m) echo "$((value * 60))" ;;
        h) echo "$((value * 3600))" ;;
        d) echo "$((value * 86400))" ;;
        *) echo "$timeout" ;;  # Assume already in seconds
    esac
}

# Add IP to ban set via IPC (called by external detection logic)
# Usage: nftban_ddos_ban_ip <ip> [timeout]
# Example: nftban_ddos_ban_ip 192.168.1.100 1h
nftban_ddos_ban_ip() {
    local ip="$1"
    local timeout="${2:-${DDOS_BAN_TIMEOUT:-1h}}"

    if [[ -z "$ip" ]]; then
        echo "ERROR: IP address required" >&2
        return 1
    fi

    # Convert timeout to seconds for IPC
    local timeout_seconds
    timeout_seconds=$(_nftban_ddos_timeout_to_seconds "$timeout")

    # Use IPC for ban operation (v1.18.0: IPC-only writes)
    if nft_ipc_ban "$ip" "$timeout_seconds" "ddos-classic" "ddos"; then
        _nftban_ddos_classic_log "INFO" "Banned via IPC: $ip (timeout: $timeout)"

        # Verify the ban was applied (read-only nft check)
        # v2.1: All bans go to unified blacklist set
        local family="ip"
        local set_name="blacklist_ipv4"
        [[ "$ip" =~ : ]] && family="ip6" && set_name="blacklist_ipv6"

        if nft get element "$family" nftban "$set_name" "{ $ip }" &>/dev/null; then
            [[ "${DDOS_BAN_LOG:-true}" == "true" ]] && echo "Banned: $ip (timeout: $timeout)"
            return 0
        else
            _nftban_ddos_classic_log "WARN" "IPC success but verification failed for $ip"
            [[ "${DDOS_BAN_LOG:-true}" == "true" ]] && echo "Banned: $ip (timeout: $timeout)"
            return 0
        fi
    else
        echo "ERROR: Failed to ban $ip via IPC" >&2
        return 1
    fi
}

# Remove IP from ban set via IPC
# Usage: nftban_ddos_unban_ip <ip>
nftban_ddos_unban_ip() {
    local ip="$1"

    if [[ -z "$ip" ]]; then
        echo "ERROR: IP address required" >&2
        return 1
    fi

    # Use IPC for unban operation (v1.18.0: IPC-only writes)
    if nft_ipc_unban "$ip"; then
        _nftban_ddos_classic_log "INFO" "Unbanned via IPC: $ip"

        # Verify the unban was applied (read-only nft check)
        # v2.1: All bans go to unified blacklist set
        local family="ip"
        local set_name="blacklist_ipv4"
        [[ "$ip" =~ : ]] && family="ip6" && set_name="blacklist_ipv6"

        if ! nft get element "$family" nftban "$set_name" "{ $ip }" &>/dev/null; then
            echo "Unbanned: $ip"
            return 0
        else
            _nftban_ddos_classic_log "WARN" "IPC success but verification shows IP still in set for $ip"
            echo "Unbanned: $ip"
            return 0
        fi
    else
        echo "ERROR: Failed to unban $ip via IPC" >&2
        return 1
    fi
}

# List all currently banned IPs
# Usage: nftban_ddos_list_banned
nftban_ddos_list_banned() {
    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_v6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local ban_set="${DDOS_BAN_SET:-ddos_banned}"

    echo "DDoS Banned IPs (Stage 4 - High Attribution)"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # v1.231.0 (Lane H): the two presence GATES below were
    #   `timeout 10s nft list set ... | grep -q "elements"`.
    # Under this file's `set -Eeuo pipefail` (:30) that short-circuits: grep
    # exits at the first match, nft keeps writing, fills the 64 KiB pipe buffer
    # and takes SIGPIPE, so pipefail reports the pipeline FAILED even though
    # PIPESTATUS[1]=0 proves the match succeeded -- and the if-TRUE branch IS
    # the "are there bans?" decision. A POPULATED ban list then renders
    # "  (none)": an enforcement-visibility truth defect, the operator told
    # nothing is banned while thousands are.
    # Measured against THIS function with a stubbed `nft` streaming real
    # `nft list set` rendering, 20 trials per size:
    #     100 el /   4.8 KB  -> entries 20/20      1000 el /  47.7 KB -> 20/20
    #     500 el /  23.9 KB  -> entries 20/20      2000 el /  95.3 KB -> 20/20
    #    5000 el / 240.4 KB  -> "(none)" 20/20   20000 el / 969.0 KB -> 20/20 "(none)"
    # `cat` is the CONSERVATIVE producer; the real `timeout 10s nft list set`
    # is slower and misses lower.
    # Only the GATE changes. The body pipeline is left byte-identical: its
    # consumers (grep -A100 / grep -v / tr / sed) all read to EOF, so none of
    # them short-circuits and none of them can send the producer SIGPIPE.
    local _v4_set_out _v6_set_out
    echo "IPv4 banned IPs (${ban_set}):"
    _v4_set_out=$(timeout 10s nft list set "${table_v4}" "${ban_set}" 2>/dev/null) || _v4_set_out=""
    if [[ "$_v4_set_out" == *elements* ]]; then
        timeout 10s nft list set "${table_v4}" "${ban_set}" 2>/dev/null | grep -A100 "elements" | grep -v "elements" | tr ',' '\n' | sed 's/[{}]//g' | sed 's/^[ \t]*/  /'
    else
        echo "  (none)"
    fi

    echo ""
    echo "IPv6 banned IPs (${ban_set}6):"
    _v6_set_out=$(timeout 10s nft list set "${table_v6}" "${ban_set}6" 2>/dev/null) || _v6_set_out=""
    if [[ "$_v6_set_out" == *elements* ]]; then
        timeout 10s nft list set "${table_v6}" "${ban_set}6" 2>/dev/null | grep -A100 "elements" | grep -v "elements" | tr ',' '\n' | sed 's/[{}]//g' | sed 's/^[ \t]*/  /'
    else
        echo "  (none)"
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# Check if ban set fragment functions are available
_nftban_ddos_ban_has_ipc() {
    type -t nft_fragment_render_ddos_ban_set &>/dev/null && \
    type -t nft_fragment_render_ddos_ban_enforce &>/dev/null && \
    type -t nft_fragment_apply &>/dev/null
}

# =============================================================================
# PENALTY LADDER POPULATOR (v1.60.2)
# =============================================================================
# Reads the sources whose SYN rate went over DDOS_CLASSIC_SYN_RATE (the
# ddos_syn_offenders / ddos_syn_offenders6 sets, filled by the first rule of the
# ddos_penalty chain), tracks repeat offenders in a state file, and promotes
# them through the penalty ladder sets:
# ddos_limit_10s → ddos_limit_5m → ddos_drop_5m → ddos_ban_1h.
#
# Called from maintenance timer (every 5 minutes).
# Design: no dynamic pressure response, reads the kernel sets directly, uses an
# atomic state file, nftables expiry handles cleanup.
#
# v1.240 (BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-METER-NEVER-PENALISES): this
# read `nft list meter … ddos_syn_flood`, a meter nothing has created since
# v1.67.1, so the ladder never penalised any source and the caller still logged
# "OK". The result is now returned:
#   rc 0  ran (NFTBAN_DDOS_PENALTY_SCAN_STATE=OK), or the ladder is not deployed
#         (NOT_DEPLOYED: the penalty sets do not exist)
#   rc 1  DEGRADED: offenders read, but some promotions were not written
#   rc 2  NOT_WORKING: the ladder input cannot be read; no strikes applied
# NFTBAN_DDOS_PENALTY_SCAN_REASON says why. Call it in a conditional, not in a
# subshell, so the caller sees both variables.
NFTBAN_DDOS_PENALTY_SCAN_STATE=""
NFTBAN_DDOS_PENALTY_SCAN_REASON=""

# _nftban_ddos_penalty_read_set <outvar> <table-spec> <set>
# Reads the addresses in one kernel set through `nft -j` (JSON: text listings
# give false zeros on several nft versions). rc 0 = read, <outvar> holds one
# "address<TAB>age" line per element (empty = an empty set); age = seconds since
# the element was last refreshed (timeout - expires), empty when nft does not
# report an expiry. rc 1 = the set does not exist; rc 2 = cannot read or parse.
# The reason is in _NFTBAN_DDOS_PENALTY_READ_ERR.
_nftban_ddos_penalty_read_set() {
    local _ov="$1" _tbl="$2" _set="$3" _out="" _rc=0 _list=""
    _NFTBAN_DDOS_PENALTY_READ_ERR=""
    printf -v "$_ov" '%s' ""
    # shellcheck disable=SC2086  # table spec is "<family> <table>"
    _out=$(nft -j list set $_tbl "$_set" 2>&1) || _rc=$?
    if [[ $_rc -ne 0 ]]; then
        # On failure the capture is nft's error text; only a bounded prefix is
        # reworded (no substitution over an nft payload).
        local _msg="${_out:0:200}"
        _msg="${_msg//$'\n'/ }"
        if [[ "$_msg" == *"No such file or directory"* ]]; then
            _NFTBAN_DDOS_PENALTY_READ_ERR="set ${_tbl} ${_set} does not exist"
            return 1
        fi
        _NFTBAN_DDOS_PENALTY_READ_ERR="cannot read ${_tbl} ${_set} (nft rc=${_rc}: ${_msg:0:160})"
        return 2
    fi
    # A set object must be present; an absent "elem" key is an empty set.
    # shellcheck disable=SC2016  # jq program
    _list=$(printf '%s' "$_out" | jq -r '
        [.nftables[]? | select(type == "object" and has("set"))] as $s
        | if ($s | length) == 0 then error("no set object") else
            ($s[0].set.timeout // null) as $T
            | $s[0].set.elem[]?
            | if type == "string" then "\(.)\t"
              elif type == "object" then
                  (.elem // .) as $e
                  | ($e.val // empty) as $v
                  | if ($v | type) != "string" then empty
                    elif (($e.expires | type) == "number") and ((($e.timeout // $T) | type) == "number")
                    then "\($v)\t\((($e.timeout // $T) - $e.expires) | if . < 0 then 0 else floor end)"
                    else "\($v)\t" end
              else empty end
          end' 2>/dev/null) || {
        _NFTBAN_DDOS_PENALTY_READ_ERR="cannot parse the nft JSON for ${_tbl} ${_set}"
        return 2
    }
    printf -v "$_ov" '%s' "$_list"
    return 0
}

# _nftban_ddos_penalty_input_coverage <table_v4> <table_v6> — v1.240 (owner
# 2026-12-07). Prints "<family> <set> <n>/65535" for every ladder input set at
# 95 % or more of its declared size (nothing when coverage is full). At
# capacity the input rule cannot insert a new source, so that source is not
# recorded and cannot be penalised (its packets still pass to the rules below).
_nftban_ddos_penalty_input_coverage() {
    local _t4="$1" _t6="$2" _spec _tbl _s _lst _n _out=""
    for _spec in "${_t4}|ddos_syn_rate" "${_t4}|ddos_syn_offenders" \
                 "${_t6}|ddos_syn_rate6" "${_t6}|ddos_syn_offenders6"; do
        IFS='|' read -r _tbl _s <<< "$_spec"
        _lst=""
        _nftban_ddos_penalty_read_set _lst "$_tbl" "$_s" || continue
        _n=0
        [[ -n "$_lst" ]] && _n=$(printf '%s\n' "$_lst" | wc -l)
        if (( _n * 100 >= 65535 * 95 )); then
            _out+="${_out:+, }${_tbl%% *} ${_s} ${_n}/65535"
        fi
    done
    printf '%s' "$_out"
}

nftban_ddos_penalty_scan() {
    _nftban_ddos_classic_load_config
    NFTBAN_DDOS_PENALTY_SCAN_STATE=""
    NFTBAN_DDOS_PENALTY_SCAN_REASON=""

    local table_v4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_v6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    # v1.240: the ladder input (nft_fragment.sh _nft_fragment_ddos_penalty_input_sets).
    local in_set="ddos_syn_offenders"

    # Penalty set names
    local set_10s="${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}"
    local set_5m="${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m}"
    local set_drop="${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m}"
    local set_ban="${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h}"
    local escalate_threshold="${DDOS_CLASSIC_ESCALATE_THRESHOLD:-3}"

    # State file for tracking repeat offenders
    local state_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state"
    local state_file="${state_dir}/ddos_penalty_strikes.json"
    mkdir -p "$state_dir" 2>/dev/null || true

    # The strike state and every read below need jq.
    if ! command -v jq &>/dev/null; then
        NFTBAN_DDOS_PENALTY_SCAN_STATE="NOT_WORKING"
        NFTBAN_DDOS_PENALTY_SCAN_REASON="jq is not installed; the ladder input cannot be read"
        _nftban_ddos_classic_log "WARN" "Penalty scan NOT WORKING: ${NFTBAN_DDOS_PENALTY_SCAN_REASON}"
        return 2
    fi

    # Check if penalty sets exist (DDoS must be enabled)
    local _pl="" _prc=0
    _nftban_ddos_penalty_read_set _pl "$table_v4" "$set_10s" || _prc=$?
    case $_prc in
        0) ;;
        1)  NFTBAN_DDOS_PENALTY_SCAN_STATE="NOT_DEPLOYED"
            NFTBAN_DDOS_PENALTY_SCAN_REASON="penalty ladder not deployed (${_NFTBAN_DDOS_PENALTY_READ_ERR})"
            return 0 ;;
        *)  NFTBAN_DDOS_PENALTY_SCAN_STATE="NOT_WORKING"
            NFTBAN_DDOS_PENALTY_SCAN_REASON="${_NFTBAN_DDOS_PENALTY_READ_ERR}"
            _nftban_ddos_classic_log "WARN" "Penalty scan NOT WORKING: ${NFTBAN_DDOS_PENALTY_SCAN_REASON}"
            return 2 ;;
    esac

    # The ladder input: sources over the SYN flood rate, both families.
    # An input that cannot be read is not an input with no offenders: no strikes
    # are applied (striking on evidence we do not have would be worse), and the
    # scan says so through its return code instead of a log line nobody reads.
    local offenders_v4="" offenders_v6="" _in4="" _in6="" _why=""
    _nftban_ddos_penalty_read_set _in4 "$table_v4" "$in_set" || _why="${_NFTBAN_DDOS_PENALTY_READ_ERR}"
    _nftban_ddos_penalty_read_set _in6 "$table_v6" "${in_set}6" \
        || _why="${_why:+${_why}; }${_NFTBAN_DDOS_PENALTY_READ_ERR}"
    if [[ -n "$_why" ]]; then
        NFTBAN_DDOS_PENALTY_SCAN_STATE="NOT_WORKING"
        NFTBAN_DDOS_PENALTY_SCAN_REASON="ladder input unreadable: ${_why}; no strikes applied, this is not evidence of zero offenders (run: nftban ddos reload)"
        _nftban_ddos_classic_log "WARN" "Penalty scan NOT WORKING: ${NFTBAN_DDOS_PENALTY_SCAN_REASON}"
        return 2
    fi
    # v1.240 (owner 2026-12-07): ONE exceedance episode is ONE strike. An input
    # entry stays readable for its whole timeout (5 min) after the last packet
    # over the rate, so it can be read by several scans. Each entry's last
    # refresh time ("episode" = now - age) is kept with the strikes; a source is
    # struck again only when the kernel refreshed its entry after the episode
    # already counted, i.e. it exceeded the rate again. Without an expiry from
    # nft the episode is unknown and a source is struck at most once per
    # input timeout (300 s).
    local now _a _age
    now=$(date +%s)
    local -A _episode=()
    while IFS=$'\t' read -r _a _age; do
        if [[ "$_a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            offenders_v4+="${_a}"$'\n'
            if [[ "$_age" =~ ^[0-9]+$ ]]; then _episode[$_a]=$((now - _age)); fi
        fi
    done <<< "$_in4"
    while IFS=$'\t' read -r _a _age; do
        if [[ "$_a" =~ ^[0-9a-fA-F:]+:[0-9a-fA-F:]*$ && "$_a" != "::" ]]; then
            offenders_v6+="${_a}"$'\n'
            if [[ "$_age" =~ ^[0-9]+$ ]]; then _episode[$_a]=$((now - _age)); fi
        fi
    done <<< "$_in6"
    offenders_v4=$(printf '%s' "$offenders_v4" | sort -u)
    offenders_v6=$(printf '%s' "$offenders_v6" | sort -u)

    NFTBAN_DDOS_PENALTY_SCAN_STATE="OK"
    [[ -z "$offenders_v4" && -z "$offenders_v6" ]] && return 0

    # Read existing strikes (or start fresh)
    local strikes_json="{}"
    if command -v jq &>/dev/null && [[ -f "$state_file" ]] && jq empty "$state_file" 2>/dev/null; then
        strikes_json=$(cat "$state_file")
    fi

    local promoted=0 not_written=0 last_write_err=""

    # Pass 1 — skip whitelisted IPs (whitelist_ipv4 in ip table, whitelist_ipv6
    # in ip6 table), keeping the offender order (IPv4 then IPv6, sorted).
    local ip table_fam wl_set
    local -a _eligible=()
    for ip in $offenders_v4 $offenders_v6; do
        if [[ "$ip" =~ : ]]; then
            table_fam="$table_v6"; wl_set="whitelist_ipv6"
        else
            table_fam="$table_v4"; wl_set="whitelist_ipv4"
        fi
        if nft get element ${table_fam} ${wl_set} "{ $ip }" &>/dev/null; then
            continue
        fi
        _eligible+=("${ip}"$'\t'"${_episode[$ip]:-}")
    done

    # Pass 2 — ONE jq pass increments the strikes of every eligible offender
    # that is in a NEW exceedance episode (see above).
    # v1.240 (perf): this used to be two jq runs per offender over the whole,
    # growing strikes JSON (quadratic: 9.5 s at 768 offenders, during an attack).
    # A struck source gets .[ip] = {strikes: old+1, last_seen: now, episode: E}
    # (episode only when known); a source whose episode was already counted is
    # left exactly as it was and is not promoted again.
    # Output line 1 = the new strikes JSON (compact; the prune below re-renders
    # it), then one "ip<TAB>strikes" line per STRUCK offender, in order.
    # Degenerate states reproduce the old per-IP outcome: an EMPTY state file
    # gave every offender strike 1 and stayed empty; a non-object state (array,
    # number...) failed the first offender's jq, which emptied the state, and the
    # rest then counted as on an empty state. A multi-document state (the old
    # code hit a bash arithmetic error) is treated as a fresh {}.
    local _batch="" _new_json current_strikes
    if [[ ${#_eligible[@]} -gt 0 ]]; then
        # shellcheck disable=SC2016  # $vars are jq variables
        _batch=$(printf '%s' "$strikes_json" | jq -n -r --argjson t "$now" \
            --rawfile ips <(printf '%s\n' "${_eligible[@]}") '
            [inputs] as $d
            | ($ips | split("\n") | map(select(length > 0) | split("\t")
                | {ip: .[0], ep: ((.[1] // "") | if . == "" then null else (tonumber? // null) end)})) as $R
            | ($R | map(.ip)) as $L
            | if ($d | length) == 0 then "", ($L[] | "\(.)\t1")
              else (if ($d | length) == 1 then $d[0] else {} end) as $s0
              | if ($s0 | type) == "object" or ($s0 | type) == "null" then
                  (reduce $R[] as $r ({s: $s0, hit: []};
                      (.s[$r.ip] // {}) as $o
                      | (($o.strikes // 0)
                         | if type == "number" then . else (tostring | tonumber? // 0) end) as $c
                      | (if $r.ep != null then
                            (($o.episode // null) | if type == "number" then ($r.ep > . + 2) else true end)
                         else
                            (($o.last_seen // null) | if type == "number" then (($t - .) >= 300) else true end)
                         end) as $new
                      | if $new then
                          .s[$r.ip] = ({"strikes": ($c + 1), "last_seen": $t}
                                       + (if $r.ep != null then {"episode": $r.ep} else {} end))
                          | .hit += [$r.ip]
                        else . end)) as $acc
                  | ($acc.s | tojson), ($acc.hit[] as $h | "\($h)\t\($acc.s[$h].strikes)")
                else "", ($L[1:][] | "\(.)\t1") end
              end' 2>/dev/null) || _batch=""
    fi

    # Pass 3 — promotions, in the same offender order as before.
    {
    IFS= read -r -u 3 _new_json || _new_json=""
    # A failed/absent jq leaves the state as read (the old per-IP jq failed too).
    [[ -n "$_batch" ]] && strikes_json="$_new_json"
    while IFS=$'\t' read -r -u 3 ip current_strikes; do
        [[ -n "$ip" && "$current_strikes" =~ ^[0-9]+$ ]] || continue
        if [[ "$ip" =~ : ]]; then
            table_fam="$table_v6"
            local suffix="6"
        else
            table_fam="$table_v4"
            local suffix=""
        fi

        # Determine penalty level based on strikes (+ the matching per-tier
        # timeout, so the IPC-routed add carries the same expiry the set default
        # would have applied — behaviour-preserving vs the old direct write).
        local target_set="" target_timeout=""
        if [[ $current_strikes -ge $((escalate_threshold * 4)) ]]; then
            target_set="${set_ban}${suffix}";  target_timeout="${DDOS_PENALTY_TIMEOUT_1H:-1h}"
        elif [[ $current_strikes -ge $((escalate_threshold * 3)) ]]; then
            target_set="${set_drop}${suffix}"; target_timeout="${DDOS_PENALTY_TIMEOUT_5M:-5m}"
        elif [[ $current_strikes -ge $((escalate_threshold * 2)) ]]; then
            target_set="${set_5m}${suffix}";   target_timeout="${DDOS_PENALTY_TIMEOUT_5M:-5m}"
        elif [[ $current_strikes -ge $escalate_threshold ]]; then
            target_set="${set_10s}${suffix}";  target_timeout="${DDOS_PENALTY_TIMEOUT_10S:-10s}"
        fi

        # Add to penalty set if threshold reached.
        # v1.150 AUTH-1: route the escalation write through the daemon IPC
        # (nft_ipc_add_element) so it goes through the single nftables write
        # authority (daemon lock + audit), instead of the prior direct
        # `nft add element` that bypassed the daemon. The explicit per-tier
        # timeout preserves the penalty set's expiry. A direct-nft fallback is
        # retained ONLY when the IPC helper/daemon is unavailable AND
        # NFTBAN_EMERGENCY_MODE=1 (default 0) — so a down daemon cannot silently
        # stop DDoS escalation, while normal operation stays daemon-only.
        if [[ -n "$target_set" ]]; then
            local _to_secs _added=0 _ipc_err=""
            _to_secs=$(_nftban_ddos_timeout_to_seconds "$target_timeout")
            if declare -f nft_ipc_add_element >/dev/null 2>&1 \
               && _ipc_err=$(nft_ipc_add_element "${table_fam}" "${target_set}" "$ip" "${_to_secs}" 2>&1); then
                _added=1
            elif [[ "${NFTBAN_EMERGENCY_MODE:-0}" == "1" ]] || ! declare -f nft_ipc_add_element >/dev/null 2>&1; then
                # Emergency / IPC-unavailable fallback (gated): direct nft write.
                if nftban_nft_write add element ${table_fam} ${target_set} "{ $ip }" 2>/dev/null; then
                    _added=1
                    _nftban_ddos_classic_log "WARN" "Penalty via emergency direct-nft (daemon IPC unavailable): ${ip} → ${target_set}"
                fi
            else
                # v1.240: name the daemon's answer (it was always reported as
                # "IPC unavailable", also when the daemon refused the set).
                _ipc_err="${_ipc_err//$'\n'/ }"
                _nftban_ddos_classic_log "WARN" "Penalty skipped — daemon IPC refused or unavailable (${_ipc_err:0:160}), NFTBAN_EMERGENCY_MODE=0: ${ip} → ${target_set}"
            fi
            if [[ $_added -eq 1 ]]; then
                _nftban_ddos_classic_log "INFO" "Penalty: ${ip} → ${target_set} (strikes=${current_strikes})"
                promoted=$((promoted + 1))
            else
                not_written=$((not_written + 1))
                if [[ -n "$_ipc_err" ]]; then last_write_err="${_ipc_err:0:160}"; fi
            fi
        fi
    done
    } 3< <(printf '%s\n' "$_batch")

    # Prune stale entries (not seen in 2 hours)
    local cutoff=$((now - 7200))
    strikes_json=$(echo "$strikes_json" | jq --argjson cutoff "$cutoff" \
        'to_entries | map(select(.value.last_seen > $cutoff)) | from_entries') 2>/dev/null || true

    # Atomic write state file
    local tmp_state _state_saved=0
    if tmp_state=$(mktemp "${state_file}.XXXXXX"); then
        if echo "$strikes_json" > "$tmp_state" && mv -f "$tmp_state" "$state_file"; then
            _state_saved=1
        else
            rm -f "$tmp_state"
        fi
    fi
    chmod 0640 "$state_file" 2>/dev/null || true

    [[ $promoted -gt 0 ]] && _nftban_ddos_classic_log "INFO" "Penalty scan: ${promoted} IPs promoted"

    # v1.240: a scan that could not write what it decided is not "OK".
    if [[ $not_written -gt 0 || $_state_saved -eq 0 ]]; then
        # shellcheck disable=SC2034  # read by the caller (cron/maintenance.sh)
        NFTBAN_DDOS_PENALTY_SCAN_STATE="DEGRADED"
        NFTBAN_DDOS_PENALTY_SCAN_REASON=""
        [[ $not_written -gt 0 ]] && NFTBAN_DDOS_PENALTY_SCAN_REASON="${not_written} promotion(s) not written${last_write_err:+ (${last_write_err})}"
        [[ $_state_saved -eq 0 ]] && NFTBAN_DDOS_PENALTY_SCAN_REASON="${NFTBAN_DDOS_PENALTY_SCAN_REASON:+${NFTBAN_DDOS_PENALTY_SCAN_REASON}; }strike state not saved to ${state_file}"
        _nftban_ddos_classic_log "WARN" "Penalty scan DEGRADED: ${NFTBAN_DDOS_PENALTY_SCAN_REASON}"
        return 1
    fi
    return 0
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_ddos_classic_enable
export -f nftban_ddos_classic_disable
export -f nftban_ddos_classic_status
export -f nftban_ddos_ban_ip
export -f nftban_ddos_unban_ip
export -f nftban_ddos_list_banned
export -f nftban_ddos_penalty_scan
