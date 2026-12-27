#!/usr/bin/env bash
# =============================================================================
# NFTBan - Portscan Protection Classic Mode
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_portscan_classic"
# meta:type="module"
# meta:header="Portscan Classic Mode"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Pure nftables-based portscan detection with journalctl support"
# meta:inventory.files="/var/lib/nftban/portscan-state.db"
# meta:inventory.binaries="nft,journalctl"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/portscan/classic.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-10-26"
# meta:updated_date="2026-01-11"
# =============================================================================
# shellcheck disable=SC1083  # Braces in nftables syntax are literal, not bash
# =============================================================================

set -Eeuo pipefail

# Prevent double sourcing
[[ -n "${_NFTBAN_PORTSCAN_CLASSIC_LOADED:-}" ]] && return 0
declare -g _NFTBAN_PORTSCAN_CLASSIC_LOADED=1

# Load fragment and IPC libraries for single-writer architecture
# See: ARCHITECTURE-NFT-POLICY.md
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
# v1.240 rotation: bans.log + its rotated copies (the aggregate's last-ban gate reads the window)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_banlog_history.sh" 2>/dev/null || true
# v1.229.x PORTSCAN-CURSOR: canonical incremental file reader (inode:offset,
# rotation/truncation, forward drain). Reused, never reimplemented — the same
# authority BotScan consumes. Guarded: absence degrades to the legacy bounded
# read, never to silence.
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_http_logs.sh" 2>/dev/null || true
# v1.240 (missing-lib-loads sweep): nftban_portscan_classic_process_logs consults the
# trusted-monitoring-flow filter (core/nftban_portscan_trusted_flow.sh). Only the module
# loader in nftban_portscan.sh loaded it; maintenance step 7 sources THIS file alone, so
# on that ingest path the filter never ran and declared trusted flows emitted events.
# Load it here when it is not already defined. Absent file: the existing type -t guard
# in process_logs keeps the previous behaviour (no suppression).
if ! declare -F nftban_portscan_trusted_flow_suppress >/dev/null 2>&1 \
   && [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_portscan_trusted_flow.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/core/nftban_portscan_trusted_flow.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_portscan_trusted_flow.sh" 2>/dev/null || true
fi

# v1.229.13 Lane 2B-1a: bounded non-whitespace predicate.
# Loaded soft, matching this file's existing tolerance for an absent lib file
# (every source here is already wrapped in a presence test). The fallback body is
# BYTE-IDENTICAL to the canonical definition in lib/shell_predicates.sh, so an
# absent helper degrades to nothing at all. Without the fallback an absent helper
# would return 127, and a readable ruleset would be silently reported UNKNOWN --
# the exact false-negative class this file exists to prevent.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }


# =============================================================================
# CONFIGURATION LOADING
# =============================================================================

# Load classic mode configuration
nftban_portscan_classic_load_config() {
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/classic.conf"
    local local_config="${config_file%.conf}.conf.local"

    # Load base config
    if [[ -f "$config_file" ]]; then
        # shellcheck source=/dev/null
        source "$config_file" || true
    else
        _nftban_portscan_classic_log "WARN" "Config not found: $config_file"
    fi

    # Load local overrides
    if [[ -f "$local_config" ]]; then
        # shellcheck source=/dev/null
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "$local_config"
    fi

    # Set defaults
    : "${PORTSCAN_CLASSIC_LOG_PREFIX:=NFTBAN_PORTSCAN:}"
    : "${PORTSCAN_CLASSIC_LOG_FILE:=/var/log/kern.log}"
    : "${PORTSCAN_CLASSIC_MIN_PORTS:=5}"
    : "${PORTSCAN_CLASSIC_TIME_WINDOW:=60}"
    : "${PORTSCAN_CLASSIC_VERTICAL_PORTS:=10}"
    : "${PORTSCAN_CLASSIC_HORIZONTAL_TARGETS:=5}"
    : "${PORTSCAN_CLASSIC_ACTION:=block}"
    : "${PORTSCAN_CLASSIC_BAN_DEFAULT:=1800}"
    : "${PORTSCAN_CLASSIC_MAX_TRACKED_IPS:=10000}"
    : "${PORTSCAN_CLASSIC_LOG_RATE:=10/second}"
    : "${PORTSCAN_CLASSIC_LOG_BURST:=50}"
    : "${PORTSCAN_CLASSIC_STATE_FILE:=/var/lib/nftban/portscan-state.db}"

    return 0
}

# =============================================================================
# LOGGING
# =============================================================================

# Module output log file for portscan classic mode debug/info messages.
# IMPORTANT: This is the MODULE OUTPUT log, NOT the kernel input source.
# The kernel input source is PORTSCAN_CLASSIC_LOG_FILE (set in classic.conf line 32).
# These MUST be different variables — see portscan-log-collision bugfix.
PORTSCAN_CLASSIC_MODULE_LOG="${PORTSCAN_CLASSIC_MODULE_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-classic.log}"

_nftban_portscan_classic_log() {
    local level="$1"
    local message="$2"
    local log_file="${PORTSCAN_CLASSIC_MODULE_LOG:-${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-classic.log}"

    # Create log directory if needed
    mkdir -p "$(dirname "$log_file")" 2>/dev/null || return 1

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [CLASSIC] [$level] $message" >> "$log_file"
}

# =============================================================================
# MICRO-EVENT EMISSION (for stealth aggregation)
# =============================================================================
# Emits structured scan events for later aggregation by timer job.
# Uses journald (preferred) for rotation-safe, queryable storage.

_nftban_portscan_emit_event() {
    [[ "${_PORTSCAN_CLASSIC_REPORT_ONLY:-false}" != true ]] || return 0
    local src="$1"
    local dst="$2"
    local dpt="$3"
    local proto="$4"
    local flags="${5:-SYN}"
    local log_ts="${6:-}"

    # Use original log timestamp if provided, else current time
    local ts
    if [[ -n "$log_ts" ]]; then
        ts="$log_ts"
    else
        # Use timestamp library if available, fallback to date
        if declare -f nftban_timestamp_local &>/dev/null; then
            ts=$(nftban_timestamp_local)
        else
            ts=$(date -Iseconds)
        fi
    fi

    # Emit to journald with dedicated tag for easy querying
    # Query with: journalctl -t nftban-portscan-event _UID=0 --since "24 hours ago"
    # v1.238.2 (owner 2026-11-26, v1.238.1 RC acceptance): best-effort, NEVER fatal. This runs inside
    # nftband's PortScan cycle under `set -Eeuo pipefail`. On EL9/EL10 Enforcing nftband_t may not
    # write /dev/log (AVC devlog_t), logger exits 1, and that aborted the WHOLE classic cycle on the
    # first scan line: no connection recorded, no detection, no ban — while the read offset had
    # already been committed, so the lines were never re-read. The event still goes to the file below.
    if command -v logger &>/dev/null; then
        logger -t nftban-portscan-event "ts=${ts} src=${src} dst=${dst} proto=${proto} dpt=${dpt} flags=${flags}" \
            2>/dev/null || true
    fi

    # Also write to file for systems without journald queryable by tag (the CLI's fallback source).
    # v1.238.2 (owner 2026-11-26): a failed event RECORD must not stop detection either. Detection,
    # the state update and the ban keep their own results; only this record is optional. A failure
    # is made VISIBLE once per cycle (each daemon cycle is a fresh shell) on stderr, which the daemon
    # journals with the cycle output.
    local event_log="${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-events.log"
    if ! { mkdir -p "$(dirname "$event_log")" \
           && echo "ts=${ts} src=${src} dst=${dst} proto=${proto} dpt=${dpt} flags=${flags}" >> "$event_log"; } 2>/dev/null; then
        if [[ -z "${_NFTBAN_PS_EVENT_RECORD_WARNED:-}" ]]; then
            _NFTBAN_PS_EVENT_RECORD_WARNED=1
            echo "nftban: WARN portscan: event record not written to ${event_log}; detection continues, event logging is lost for this cycle" >&2
        fi
    fi
    return 0
}

# =============================================================================
# STARTUP SELF-CHECK
# =============================================================================
# Verifies nftables has the expected LOG prefix to prevent silent "no detections"

_nftban_portscan_verify_prefix() {
    local expected_prefix="${PORTSCAN_CLASSIC_LOG_PREFIX:-NFTBAN_PORTSCAN:}"
    local legacy_prefix="${PORTSCAN_CLASSIC_LOG_PREFIX_LEGACY:-nftban: portscan:}"

    # Check live ruleset for either prefix
    local ruleset
    # `|| return 0` reported the LOG-prefix as verified whenever the ruleset
    # could not be read. Not verified is its own outcome, not a pass.
    ruleset=$(nft list ruleset 2>/dev/null) || {
        _nftban_portscan_classic_log "WARN" "UNKNOWN: ruleset unreadable - LOG prefix NOT verified (this is not a pass)"
        return 2
    }
    if ! nftban_has_non_whitespace "$ruleset"; then
        _nftban_portscan_classic_log "WARN" "UNKNOWN: ruleset read returned no output - LOG prefix NOT verified"
        return 2
    fi

    if [[ "$ruleset" == *"$expected_prefix"* ]]; then
        _nftban_portscan_classic_log "INFO" "Prefix verified: $expected_prefix found in live ruleset"
        return 0
    elif [[ "$ruleset" == *"$legacy_prefix"* ]]; then
        _nftban_portscan_classic_log "WARN" "Legacy prefix in use: '$legacy_prefix' - parser will accept it, but consider reloading nftables"
        return 0
    else
        _nftban_portscan_classic_log "ERROR" "CRITICAL: No portscan LOG prefix found in live ruleset!"
        _nftban_portscan_classic_log "ERROR" "Expected '$expected_prefix' or '$legacy_prefix'"
        _nftban_portscan_classic_log "ERROR" "Portscan detection will NOT work until nftables rules are loaded"
        return 1
    fi
}

# =============================================================================
# STATE TRACKING
# =============================================================================

# In-memory tracking arrays (initialized empty to prevent unbound-variable
# errors under set -u when accessed before nftban_portscan_classic_init_state)
declare -gA _PORTSCAN_CLASSIC_IP_PORTS=()       # IP -> ports seen (space-separated)
declare -gA _PORTSCAN_CLASSIC_IP_TIMESTAMPS=()  # IP -> timestamps (space-separated)
declare -gA _PORTSCAN_CLASSIC_IP_TARGETS=()     # IP -> target IPs (space-separated)
declare -gA _PORTSCAN_CLASSIC_IP_BLOCKED=()     # IP -> "block_ts:duration" (legacy: block_ts)
declare -gA _PORTSCAN_CLASSIC_IP_BAN_COUNT=()   # IP -> number of times banned
# v1.233.1 EVENT-TIME: per-connection evidence, one "ts,port,target" token per
# recorded connection (space-separated), ts = the log line's OWN event time.
# The aggregate arrays above are derived views of this list (kept for callers).
declare -gA _PORTSCAN_CLASSIC_IP_EVENTS=()      # IP -> "ts,port,target ..." (event time)
# Freshness cutoff (epoch) of the running cycle: evidence older than this is not
# eligible for realtime classification. Set once per cycle by process_logs.
declare -g _PORTSCAN_CLASSIC_EVIDENCE_CUTOFF=""
# D = ACCEPTED-AGE POLICY BOUND (seconds): how old a record may be when a cycle
# first sees it and still count as CURRENT evidence. It is an explicit internal
# POLICY, NOT a proven maximum delivery latency, and it is NOT the scan span W
# (PORTSCAN_CLASSIC_TIME_WINDOW, which bounds how far apart one scan's events
# may be). Derived mechanically from the scheduling authority:
#   D = 2 x constants.PortscanCheckInterval (60 s, internal/constants/timeouts.go)
# i.e. it tolerates ONE missed 60 s daemon cycle (the Go loop in
# internal/portscan/module.go runs each bash cycle synchronously off a
# time.Ticker, which drops ticks while a cycle overruns) plus start-up jitter.
# It is NOT a scheduler maximum: the bash cycle has no timeout, so a longer
# overrun delivers older records. Such records are a counted false-negative
# residual (reported as stale= in PORTSCAN_EVENT_TIME), never "impossible".
# Eligibility: cycle_start - max(W, D) <= ts <= processing now.
# DRIFT GUARD: portscan_classic_event_time_v1233_1_test parses
# PortscanCheckInterval from timeouts.go and fails if this != 2 x it.
# Internal constant (leading underscore), deliberately not a config key.
declare -g _PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S=120
# Cutoff of the last pressure cleanup (a repeat with the same cutoff is a no-op).
declare -g _PORTSCAN_CLASSIC_PRESSURE_CUTOFF=""
# Upper eligibility bound ("processing now"), sampled after the cycle's read.
declare -g _PORTSCAN_CLASSIC_EVIDENCE_NOW=""
# Cycle start (epoch): the reference for year-less syslog stamps.
declare -g _PORTSCAN_CLASSIC_EVIDENCE_START=""
declare -g _PORTSCAN_CLASSIC_EXCLUDED_MALFORMED=0 _PORTSCAN_CLASSIC_EXCLUDED_STALE=0 _PORTSCAN_CLASSIC_EXCLUDED_FUTURE=0
declare -g _PORTSCAN_CLASSIC_NOT_KERNEL=0   # v1.242: lines with our prefix that are no kernel lines
# v1.239 (BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN): refused bans in the running cycle.
declare -g _PORTSCAN_CLASSIC_BAN_FAILURES=0
# v1.242: true only inside 'nftban portscan check' without --ban: what is found is printed; no ban, no
# alert, no event, no saved state and no moved read position.
declare -g _PORTSCAN_CLASSIC_REPORT_ONLY=false
declare -ga _PORTSCAN_CLASSIC_EVIDENCE_WINDOWS=()
declare -g _PORTSCAN_CLASSIC_EVENT_EPOCH="" _PORTSCAN_CLASSIC_EPOCH_CACHE_KEY="" _PORTSCAN_CLASSIC_EPOCH_CACHE_VAL=""

# Initialize state tracking
nftban_portscan_classic_init_state() {
    _PORTSCAN_CLASSIC_IP_PORTS=()
    _PORTSCAN_CLASSIC_IP_TIMESTAMPS=()
    _PORTSCAN_CLASSIC_IP_TARGETS=()
    _PORTSCAN_CLASSIC_IP_BLOCKED=()
    _PORTSCAN_CLASSIC_IP_BAN_COUNT=()
    _PORTSCAN_CLASSIC_IP_EVENTS=()

    # Load persistent state if exists
    if [[ -f "${PORTSCAN_CLASSIC_STATE_FILE}" ]]; then
        nftban_portscan_classic_load_state
    fi

    return 0
}

# Save state to disk
nftban_portscan_classic_save_state() {
    [[ "${_PORTSCAN_CLASSIC_REPORT_ONLY:-false}" != true ]] || return 0
    local state_file="${PORTSCAN_CLASSIC_STATE_FILE}"
    local state_dir
    state_dir=$(dirname "$state_file")
    # v1.242: without this the loops below set the caller's ip, and the caller's log line then
    # named the last address of the state, not the one it handled.
    local ip

    mkdir -p "$state_dir" 2>/dev/null || true

    {
        # Use timestamp library if available, fallback to date
        local state_ts
        if declare -f nftban_timestamp_local &>/dev/null; then
            state_ts=$(nftban_timestamp_local)
        else
            state_ts=$(date -Iseconds)
        fi
        echo "# NFTBan Portscan Classic State - ${state_ts}"
        echo "# Format: TYPE|IP|DATA"

        for ip in "${!_PORTSCAN_CLASSIC_IP_BLOCKED[@]}"; do
            echo "BLOCKED|${ip}|${_PORTSCAN_CLASSIC_IP_BLOCKED[$ip]}"
        done

        for ip in "${!_PORTSCAN_CLASSIC_IP_BAN_COUNT[@]}"; do
            echo "BAN_COUNT|${ip}|${_PORTSCAN_CLASSIC_IP_BAN_COUNT[$ip]}"
        done
    } > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

    return 0
}

# Load state from disk
nftban_portscan_classic_load_state() {
    local state_file="${PORTSCAN_CLASSIC_STATE_FILE}"

    [[ -f "$state_file" ]] || return 0

    # v1.242: a record is used only when its address is an address and its value has the written form.
    local type ip data bad=0
    while IFS='|' read -r type ip data; do
        [[ "$type" =~ ^# ]] && continue
        [[ -z "$type" ]] && continue

        case "$type" in
            BLOCKED)      # "time:duration"; before v1.241 only "time"
                if nftban_addr_ok "$ip" && [[ "$data" =~ ^[0123456789]{1,12}(:[0123456789]{1,12})?$ ]]; then
                    _PORTSCAN_CLASSIC_IP_BLOCKED["$ip"]="$data"
                else bad=$((bad + 1)); fi
                ;;
            BAN_COUNT)
                if nftban_addr_ok "$ip" && [[ "$data" =~ ^[0123456789]{1,9}$ ]]; then
                    _PORTSCAN_CLASSIC_IP_BAN_COUNT["$ip"]="$((10#$data))"
                else bad=$((bad + 1)); fi
                ;;
        esac
    done < "$state_file"
    (( bad == 0 )) || _nftban_portscan_classic_log "WARN" "PORTSCAN_STATE_RECORDS_DROPPED records=${bad} file=${state_file}: not in the form this module writes" || true
    # v1.241: entries whose ban has expired are dropped (not saved again).
    local _blk
    for _blk in "${!_PORTSCAN_CLASSIC_IP_BLOCKED[@]}"; do
        _nftban_portscan_classic_block_active "$_blk" time || true
    done

    return 0
}

# =============================================================================
# NFTABLES RULES (via IPC - single-writer architecture)
# =============================================================================

# Create nftables chain for portscan detection
# Uses fragment renderer + IPC instead of direct nft calls
nftban_portscan_classic_create_chain() {
    _nftban_portscan_classic_log "INFO" "Creating portscan detection chain via IPC"

    # Chain creation is handled by the fragment in add_rules
    # This function is kept for compatibility but is now a no-op
    # The fragment includes "add chain" which is idempotent
    return 0
}

# Add logging rules for portscan detection
# Uses fragment renderer + IPC instead of direct nft calls
nftban_portscan_classic_add_rules() {
    _nftban_portscan_classic_log "INFO" "Adding portscan logging rules via IPC"

    # Check if IPC is available
    if ! type -t nft_fragment_render_portscan_classic &>/dev/null; then
        _nftban_portscan_classic_log "ERROR" "Fragment library not loaded"
        return 1
    fi

    # Render the fragment with current configuration
    local fragment_path
    fragment_path=$(nft_fragment_render_portscan_classic) || {
        _nftban_portscan_classic_log "ERROR" "Failed to render fragment"
        return 1
    }

    _nftban_portscan_classic_log "DEBUG" "Fragment rendered: $fragment_path"

    # Apply via IPC
    if ! nft_fragment_apply "$fragment_path"; then
        _nftban_portscan_classic_log "ERROR" "Failed to apply fragment via IPC"
        return 1
    fi

    _nftban_portscan_classic_log "INFO" "Portscan rules applied via IPC"
    return 0
}

# Add jump to portscan chain from input chain
# Uses fragment renderer + IPC instead of direct nft calls
nftban_portscan_classic_add_jump() {
    local table_ipv4="${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}"
    local chain="${PORTSCAN_NFT_CHAIN:-portscan_detection}"

    _nftban_portscan_classic_log "INFO" "Adding jump to portscan chain via IPC"

    # Check if jump already exists (to avoid duplicates)
    if nft_fragment_has_jump "$table_ipv4" "$chain" 2>/dev/null; then
        _nftban_portscan_classic_log "DEBUG" "Jump rule already exists, skipping"
        return 0
    fi

    # Render and apply jump fragment
    local fragment_path
    fragment_path=$(nft_fragment_render_portscan_classic_jump) || {
        _nftban_portscan_classic_log "ERROR" "Failed to render jump fragment"
        return 1
    }

    if ! nft_fragment_apply "$fragment_path"; then
        _nftban_portscan_classic_log "ERROR" "Failed to apply jump fragment via IPC"
        return 1
    fi

    # v1.233.1 (BUG-PORTSCAN-RECONCILE-COMMITS-GENERATION-ON-FAILED-APPLY): the
    # jump renderer inserts inline and only WARNS on a failed insert or a missing
    # ANCHOR_DETECT, then returns /dev/null, so "applied" above proves nothing.
    # Verify the jump in EVERY family through a typed query; an unobservable
    # input chain is a failure, not a pass.
    local spec fam tbl
    if ! declare -F nft_fragment_observe_jumps >/dev/null 2>&1; then
        _nftban_portscan_classic_log "ERROR" "jump verification unavailable (nft_fragment_observe_jumps missing)"
        return 1
    fi
    for spec in "${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}" "${PORTSCAN_NFT_TABLE_IPV6:-ip6 nftban}"; do
        IFS=' ' read -r fam tbl <<<"$spec"
        if ! nft_fragment_observe_jumps "$fam" "$tbl" "$chain"; then
            echo "  ERROR: cannot verify the ${fam} portscan jump (${NFT_FRAGMENT_OBS_REASON})." >&2
            _nftban_portscan_classic_log "ERROR" "jump unverified in ${fam} (${NFT_FRAGMENT_OBS_REASON})"
            return 1
        fi
        if (( NFT_FRAGMENT_OBS_JUMPS < 1 )); then
            echo "  ERROR: the ${fam} input chain has no jump to ${chain} after the insert." >&2
            _nftban_portscan_classic_log "ERROR" "jump absent in ${fam} after insert"
            return 1
        fi
    done

    _nftban_portscan_classic_log "INFO" "Jump rules applied via IPC"
    return 0
}

# Remove portscan rules
# Uses fragment renderer + IPC instead of direct nft calls
#
# v1.233.1 — IDEMPOTENT AND OBSERVED. The cleanup fragment flushed both families
# unconditionally, and `flush chain` on a never-projected chain is an nft error
# that rejects the whole transaction (dns4 / lab3 witness, v1.233.0). Each
# family is now OBSERVED first through a typed query:
#   ABSENT, or PRESENT with 0 rules -> already the requested end state, no write
#   PRESENT with rules              -> flushed through the sanctioned IPC writer
#   UNMEASURED                      -> REFUSE (rc 1): absent != unobservable
# Only a successful query may decide that nothing needs removing.
#
# v1.240 (BUG-PORTSCAN-DISABLE-LEAVES-DETECTION-CHAIN-AND-JUMP): the flush kept the
# empty chain and its input jump "for reference safety", so after `portscan disable`
# (rc 0) status read `chain portscan_detection present` and reported INCONSISTENT
# (config=false daemon=true kernel=true). The chain is now REMOVED: jump edges first,
# then the chain (nft_fragment_delete_object, the sanctioned writer the mode-switch
# purge already uses), and absence is VERIFIED by query in both families. Residue or
# an unobservable result returns 1 with the reason; it is never reported as removed.
# Named counters (portscan_syn_*) are not part of the chain and stay; enable re-adds
# the chain and the jump (nft_fragment_render_portscan_classic `add chain`).
nftban_portscan_classic_remove_rules() {
    _nftban_portscan_classic_log "INFO" "Removing portscan rules via IPC"

    local chain="${PORTSCAN_NFT_CHAIN:-portscan_detection}" spec fam tbl
    local -a flush_tables=() present_fams=()
    if ! declare -F nft_fragment_observe_chain >/dev/null 2>&1; then
        echo "  ERROR: nft_fragment_observe_chain unavailable — cannot establish what to remove." >&2
        _nftban_portscan_classic_log "ERROR" "removal refused: observation authority unavailable"
        return 1
    fi
    for spec in "${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}" "${PORTSCAN_NFT_TABLE_IPV6:-ip6 nftban}"; do
        IFS=' ' read -r fam tbl <<<"$spec"
        if ! nft_fragment_observe_chain "$fam" "$tbl" "$chain"; then
            echo "  ERROR: cannot observe ${fam} ${tbl} ${chain} (${NFT_FRAGMENT_OBS_REASON}) — removal UNMEASURED." >&2
            _nftban_portscan_classic_log "ERROR" "removal refused: ${fam} ${tbl} ${chain} unobservable (${NFT_FRAGMENT_OBS_REASON})"
            return 1
        fi
        if [[ "$NFT_FRAGMENT_OBS_STATE" == "PRESENT" ]]; then
            present_fams+=("$fam")
            (( NFT_FRAGMENT_OBS_RULES > 0 )) && flush_tables+=("$spec")
        fi
    done
    if (( ${#present_fams[@]} == 0 )); then
        _nftban_portscan_classic_log "INFO" "Portscan chain already absent in every family (verified by query) — nothing to remove"
        return 0
    fi

    if (( ${#flush_tables[@]} > 0 )); then
        # Render cleanup fragment
        local fragment_path
        fragment_path=$(nft_fragment_render_portscan_classic_cleanup "${flush_tables[@]}") || {
            _nftban_portscan_classic_log "ERROR" "Failed to render cleanup fragment"
            return 1
        }

        # Apply via IPC
        if ! nft_fragment_apply "$fragment_path"; then
            _nftban_portscan_classic_log "ERROR" "Failed to apply cleanup fragment via IPC"
            return 1
        fi
    fi

    # v1.240: remove the (now empty) chain and its input jump, then verify absence.
    if ! declare -F nft_fragment_delete_object >/dev/null 2>&1; then
        echo "  ERROR: nft_fragment_delete_object unavailable — cannot remove chain ${chain}." >&2
        _nftban_portscan_classic_log "ERROR" "chain removal refused: nft_fragment_delete_object unavailable"
        return 1
    fi
    for fam in "${present_fams[@]}"; do
        # nftban:rc-suppression-ok: best effort per family; absence is VERIFIED by the query below, which fails the call
        nft_fragment_delete_object "$fam" chain "$chain" || true
    done
    local residue=""
    for spec in "${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}" "${PORTSCAN_NFT_TABLE_IPV6:-ip6 nftban}"; do
        IFS=' ' read -r fam tbl <<<"$spec"
        if ! nft_fragment_observe_chain "$fam" "$tbl" "$chain"; then
            residue="${residue} ${fam}:unobservable(${NFT_FRAGMENT_OBS_REASON})"
        elif [[ "$NFT_FRAGMENT_OBS_STATE" != "ABSENT" ]]; then
            residue="${residue} ${fam}:chain-present"
        fi
        if ! nft_fragment_observe_jumps "$fam" "$tbl" "$chain"; then
            residue="${residue} ${fam}:jumps-unobservable(${NFT_FRAGMENT_OBS_REASON})"
        elif (( NFT_FRAGMENT_OBS_JUMPS > 0 )); then
            residue="${residue} ${fam}:jumps=${NFT_FRAGMENT_OBS_JUMPS}"
        fi
    done
    if [[ -n "$residue" ]]; then
        echo "  ERROR: portscan chain ${chain} not removed:${residue}" >&2
        _nftban_portscan_classic_log "ERROR" "chain removal unverified:${residue}"
        return 1
    fi

    _nftban_portscan_classic_log "INFO" "Portscan rules, chain and input jump removed (verified by query)"
    return 0
}

# =============================================================================
# LOG PARSING
# =============================================================================

# Find the correct log source
# Returns: file path OR "journalctl" for systemd journal
#
# v1.239 (BUG-PORTSCAN-CLASSIC-PREFERS-RSYSLOG-FILE-OVER-JOURNAL). The kernel
# journal is the PortScan lines' first stop; the rsyslog file is a copy that
# rsyslog rate-limits (dns4: ~34% fewer PortScan lines in /var/log/messages than
# in the journal). Selection, explicit choices first:
#   PORTSCAN_CLASSIC_USE_JOURNALCTL=true   -> journal (unchanged)
#   PORTSCAN_CLASSIC_USE_JOURNALCTL=false  -> files only (unchanged)
#   auto + PORTSCAN_CLASSIC_LOG_FILE set to a path other than the shipped
#        default (/var/log/kern.log)       -> that file first (operator's choice)
#   auto otherwise                         -> journal when `journalctl -k` returns
#        kernel records (readable here), else the file chain as before
# The effective source is reported when it changes (PORTSCAN_INPUT_SOURCE).
_PORTSCAN_CLASSIC_SHIPPED_LOG_FILE="/var/log/kern.log"

# rc 0 when the kernel journal returns at least one record to this process.
_nftban_portscan_classic_journal_usable() {
    command -v journalctl &>/dev/null || return 1
    local probe
    probe=$(LC_ALL=C journalctl -k -n 1 -q --no-pager 2>/dev/null) || return 1
    nftban_has_non_whitespace "$probe"
}

nftban_portscan_classic_find_log() {
    local log_file="${PORTSCAN_CLASSIC_LOG_FILE}"
    local alt_logs="${PORTSCAN_CLASSIC_LOG_FILE_ALT:-/var/log/messages,/var/log/syslog}"
    local use_journalctl="${PORTSCAN_CLASSIC_USE_JOURNALCTL:-auto}"

    # Check if journalctl is explicitly enabled or auto-detect
    if [[ "$use_journalctl" == "true" ]]; then
        if command -v journalctl &>/dev/null; then
            echo "journalctl"
            return 0
        fi
    fi

    # v1.239: auto prefers the journal unless the operator named their own file.
    if [[ "$use_journalctl" == "auto" && "$log_file" == "$_PORTSCAN_CLASSIC_SHIPPED_LOG_FILE" ]] \
       && _nftban_portscan_classic_journal_usable; then
        echo "journalctl"
        return 0
    fi

    # Check primary log file
    if [[ -f "$log_file" ]]; then
        echo "$log_file"
        return 0
    fi

    # Check alternatives
    IFS=',' read -ra alt_array <<< "$alt_logs"
    for alt in "${alt_array[@]}"; do
        alt=$(echo "$alt" | xargs)  # trim whitespace
        if [[ -f "$alt" ]]; then
            echo "$alt"
            return 0
        fi
    done

    # Default to syslog
    if [[ -f "/var/log/syslog" ]]; then
        echo "/var/log/syslog"
        return 0
    fi

    # Auto-detect: if no traditional log files exist and journalctl is available, use it
    # This handles systemd-only systems (Fedora, RHEL 8+, AlmaLinux 9, etc.)
    if [[ "$use_journalctl" == "auto" ]] && command -v journalctl &>/dev/null; then
        echo "journalctl"
        return 0
    fi

    return 1
}

# _nftban_portscan_classic_canon_ip <ip> -> sets _PSC_CANON_IP (no subshell: runs per event).
# v1.240 (BUG-PORTSCAN-IPV6-SRC-EXPANDED-FORM, phase E2 1b): the kernel logs an IPv6 SRC= in full
# expanded form (2001:0db8:0000:...:0011). It reached bans.log, portscan-events.log, the per-IP
# tracking keys and the whitelist.d string compare verbatim, so `search` lost the source and a
# whitelisted address written compressed did not match. Every address is canonicalised at intake:
# IPv6 -> RFC 5952 (lowercase, leading zeros dropped, the longest run of >= 2 zero groups -> "::",
# the first on a tie), the same text form Go's netip/net.IP String() writes. IPv4 and anything
# that is not a plain 8-group IPv6 address (IPv4-mapped dotted tail, malformed) are returned
# unchanged apart from lowercase.
_nftban_portscan_classic_canon_ip() {
    local ip="${1,,}" h t i n best=-1 bestlen=0 run=-1 runlen=0 out=""
    _PSC_CANON_IP="$ip"
    [[ "$ip" == *:* && "$ip" != *.* ]] || return 0
    local -a g=() hd=() tl=()
    if [[ "$ip" == *::* ]]; then
        h="${ip%%::*}"; t="${ip#*::}"
        [[ "$t" == *::* ]] && return 0
        [[ -n "$h" ]] && IFS=':' read -ra hd <<<"$h"
        [[ -n "$t" ]] && IFS=':' read -ra tl <<<"$t"
        n=$(( 8 - ${#hd[@]} - ${#tl[@]} ))
        (( n >= 1 )) || return 0
        g=("${hd[@]}")
        for (( i = 0; i < n; i++ )); do g+=(0); done
        g+=("${tl[@]}")
    else
        IFS=':' read -ra g <<<"$ip"
    fi
    (( ${#g[@]} == 8 )) || return 0
    for (( i = 0; i < 8; i++ )); do
        [[ "${g[i]}" =~ ^[0-9a-f]{1,4}$ ]] || return 0
        printf -v "g[i]" '%x' "$(( 16#${g[i]} ))"
        if [[ "${g[i]}" == 0 ]]; then
            (( run < 0 )) && { run=$i; runlen=0; }
            runlen=$(( runlen + 1 ))
            (( runlen > bestlen )) && { best=$run; bestlen=$runlen; }
        else
            run=-1
        fi
    done
    (( bestlen >= 2 )) || best=-1
    for (( i = 0; i < 8; i++ )); do
        if (( i == best )); then
            out+="::"; i=$(( i + bestlen - 1 )); continue
        fi
        [[ -n "$out" && "$out" != *:: ]] && out+=":"
        out+="${g[i]}"
    done
    _PSC_CANON_IP="$out"
}

# What stands before our prefix in a kernel line: at most five words for time and host, "kernel:", bracket
# groups. The words are not checked as a time here: a line with a damaged time is counted as malformed later.
# A word that ends with ":" is the name of another program.
_PORTSCAN_CLASSIC_KERNEL_HEAD_RE='^([[:alnum:]:.,+_/-]*[[:alnum:]] +){0,5}kernel: *(\[[^]]*\] *)*$'

# Parse a log line for portscan info
# Returns: SRC_IP|DST_IP|DST_PORT|PROTO
nftban_portscan_classic_parse_line() {
    local line="$1"
    local log_prefix="${PORTSCAN_CLASSIC_LOG_PREFIX:-NFTBAN_PORTSCAN:}"
    local log_prefix_legacy="${PORTSCAN_CLASSIC_LOG_PREFIX_LEGACY:-nftban: portscan:}"

    # Our entry is a line of the kernel: time, host, "kernel:", bracket groups, then our prefix at once
    # (new NFTBAN_PORTSCAN: or legacy nftban: portscan:), v1.242. The same text inside the message of
    # another program is not an entry. A log file does not prove who wrote a line, because the program
    # name in it is chosen by the sender; the kernel journal does, so it is the recommended source.
    local head="${line%%"$log_prefix"*}"
    [[ "$head" != "$line" && "$head" =~ $_PORTSCAN_CLASSIC_KERNEL_HEAD_RE ]] || {
        head="${line%%"$log_prefix_legacy"*}"
        [[ "$head" != "$line" && "$head" =~ $_PORTSCAN_CLASSIC_KERNEL_HEAD_RE ]] || return 2   # 2: our prefix, but not a kernel line
    }
    line="${line:${#head}}"

    local src_ip="" dst_ip="" dst_port="" proto=""

    # Extract source IP
    # v1.240: canonical form at intake (see _nftban_portscan_classic_canon_ip)
    if [[ "$line" =~ SRC=([0-9a-fA-F.:]+) ]]; then
        _nftban_portscan_classic_canon_ip "${BASH_REMATCH[1]}"; src_ip="$_PSC_CANON_IP"
    fi

    # Extract destination IP
    if [[ "$line" =~ DST=([0-9a-fA-F.:]+) ]]; then
        _nftban_portscan_classic_canon_ip "${BASH_REMATCH[1]}"; dst_ip="$_PSC_CANON_IP"
    fi

    # Extract destination port
    if [[ "$line" =~ DPT=([0-9]+) ]]; then
        dst_port="${BASH_REMATCH[1]}"
    fi

    # Extract protocol
    if [[ "$line" =~ PROTO=([A-Z]+) ]]; then
        proto="${BASH_REMATCH[1]}"
    fi

    # Validate we got required fields
    [[ -n "$src_ip" && -n "$dst_port" ]] || return 1

    echo "${src_ip}|${dst_ip}|${dst_port}|${proto}"
    return 0
}

# Extract timestamp from syslog line (e.g., "Feb 07 00:54:21")
# Returns ISO format for micro-events
_nftban_portscan_extract_timestamp() {
    local line="$1"
    local ts=""

    # Match syslog format: "Feb 07 00:54:21" or ISO format from journalctl
    if [[ "$line" =~ ^([A-Z][a-z]{2}\ +[0-9]+\ [0-9:]+) ]]; then
        # Syslog format - convert to ISO (use current year)
        local syslog_ts="${BASH_REMATCH[1]}"
        ts=$(date -d "$syslog_ts" -Iseconds 2>/dev/null) || {
            if declare -f nftban_timestamp_local &>/dev/null; then
                ts=$(nftban_timestamp_local)
            else
                ts=$(date -Iseconds)
            fi
        }
    elif [[ "$line" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+) ]]; then
        # Already ISO format
        ts="${BASH_REMATCH[1]}"
    else
        # Use timestamp library if available, fallback to date
        if declare -f nftban_timestamp_local &>/dev/null; then
            ts=$(nftban_timestamp_local)
        else
            ts=$(date -Iseconds)
        fi
    fi
    echo "$ts"
}

# v1.233.1 EVENT-TIME: parse the line's OWN event time to epoch seconds into the
# global _PORTSCAN_CLASSIC_EVENT_EPOCH. Returns 1 when the line carries no
# parseable timestamp. There is deliberately NO "now" fallback here:
# _nftban_portscan_extract_timestamp falls back to the current time (acceptable
# for the micro-event it feeds), but re-stamping evidence with processing time
# is exactly the defect this lane removes, so an unparseable line is EXCLUDED
# from realtime classification instead. Same two stamp shapes as the extractor.
# No subshell for the cache: consecutive kernel lines usually share a second.
#
# YEAR-LESS syslog stamps ("Mon DD HH:MM:SS"): the year is inferred as the most
# recent year that puts the stamp at or before processing now (standard syslog
# practice), so a Dec 31 record read on Jan 1 is 40 s old, not ~1 year in the
# future. Consequently a year-less stamp is never "future"; if even the cycle
# year is ahead of now, the previous year is used and the stale rule applies.
# ISO stamps carry their year and keep the strict future exclusion.
_nftban_portscan_classic_line_epoch() {
    local line="$1" stamp="" ep="" yearless=false
    _PORTSCAN_CLASSIC_EVENT_EPOCH=""
    if [[ "$line" =~ ^([A-Z][a-z]{2})\ +([0-9]+)\ ([0-9:]+) ]]; then
        stamp="${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
        yearless=true
    elif [[ "$line" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+) ]]; then
        stamp="${BASH_REMATCH[1]}"
    else
        return 1
    fi
    if [[ "$stamp" == "$_PORTSCAN_CLASSIC_EPOCH_CACHE_KEY" ]]; then
        _PORTSCAN_CLASSIC_EVENT_EPOCH="$_PORTSCAN_CLASSIC_EPOCH_CACHE_VAL"
        return 0
    fi
    if [[ "$yearless" == "true" ]]; then
        # Most recent NON-FUTURE occurrence: try the cycle's year, then earlier
        # years (up to 8 back, so a "Feb 29" reaches the previous leap year).
        # A text that is not a valid date in any of those years (Feb 30,
        # Apr 31, hour 25, ...) is malformed. Never a fallback to now.
        local ref="${_PORTSCAN_CLASSIC_EVIDENCE_START:-}" year now="" y cand cacheable=true
        if [[ ! "$ref" =~ ^[0-9]+$ ]]; then
            if declare -f nftban_timestamp_unix &>/dev/null; then ref=$(nftban_timestamp_unix); else ref=$(date +%s); fi
        fi
        printf -v year '%(%Y)T' "$ref"
        local mon="${stamp%% *}" rest="${stamp#* }"
        local day="${rest%% *}" hms="${rest#* }"
        ep=""
        for (( y = year; y >= year - 8; y-- )); do
            cand=$(date -d "${mon} ${day} ${y} ${hms}" +%s 2>/dev/null) || continue
            [[ "$cand" =~ ^[0-9]+$ ]] || continue
            if (( cand > ref )); then
                # Ahead of cycle start: compare with the real processing now (a
                # record written during the read is legitimately after ref).
                # The decision depends on the moment of the read: not cached.
                cacheable=false
                if [[ -z "$now" ]]; then
                    if declare -f nftban_timestamp_unix &>/dev/null; then now=$(nftban_timestamp_unix); else now=$(date +%s); fi
                fi
                (( cand > now )) && continue
            fi
            ep="$cand"
            break
        done
        [[ -n "$ep" ]] || return 1
        if [[ "$cacheable" != "true" ]]; then
            _PORTSCAN_CLASSIC_EVENT_EPOCH="$ep"
            return 0
        fi
    else
        ep=$(date -d "$stamp" +%s 2>/dev/null) || return 1
        [[ "$ep" =~ ^[0-9]+$ ]] || return 1
    fi
    _PORTSCAN_CLASSIC_EPOCH_CACHE_KEY="$stamp"
    _PORTSCAN_CLASSIC_EPOCH_CACHE_VAL="$ep"
    _PORTSCAN_CLASSIC_EVENT_EPOCH="$ep"
    return 0
}

# Process log entries and detect portscans
# =============================================================================
# v1.229.x PORTSCAN-CURSOR — replay elimination
# =============================================================================
# The window readers below used to re-read the SAME tail every cycle with no
# record of what had already been consumed, so each cycle re-emitted events it
# had emitted before. Measured on srv3: 4.6x window amplification (5000 lines ->
# 1079 unique), one line re-emitted 24x, portscan-events.log growing ~16 lines/s.
#
# DETECTION IS UNCHANGED. Thresholds read _IP_PORTS / _IP_TARGETS, and both
# deduplicate on insert, so replay never contributed to a threshold. The only
# timestamp-sensitive branch (strobe, duration < 10) was HARMED by replay, which
# appended a fresh cycle-time per replayed line and stretched the duration.
#
# TWO SOURCES, TWO EXISTING AUTHORITIES, NEITHER INVENTED HERE:
#   file     -> nftban_http_read_incremental (lib/nftban_http_logs.sh)
#   journald -> --after-cursor / --show-cursor (the LoginMon model,
#               core/nftban_login_classic.sh)
#
# COMMIT SEMANTICS — BOTH SOURCES AT-LEAST-ONCE (v1.239,
# BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING):
#
#   FILE     = the shared reader STAGES the new offset (NFTBAN_HTTP_CURSOR_PENDING)
#              instead of persisting it while the consumer is still reading;
#              _nftban_portscan_classic_file_commit moves it into place.
#              (Before v1.239 the offset was persisted right after the read, so an
#              aborted cycle lost its batch: EL9 enforcing, pre-#1534.)
#   JOURNALD = the batch-end cursor is committed by _nftban_portscan_classic_journal_commit.
#
#   Both commits run at the END of nftban_portscan_classic_process_logs, after
#   the line loop, the analysis (bans) and save_state. A cycle that aborts before
#   that point re-reads the same batch next cycle: replay, never loss. A replayed
#   batch does not ban twice: every successful ban is persisted (save_state)
#   immediately, and analyze_all skips an address already recorded as BLOCKED.
: "${PORTSCAN_CLASSIC_CURSOR_ENABLED:=true}"
: "${PORTSCAN_CLASSIC_CURSOR_DIR:=${NFTBAN_DATA_DIR:-/var/lib/nftban}/portscan/log-cursors}"
: "${PORTSCAN_CLASSIC_CURSOR_MAX_BYTES:=1048576}"

# Report ONCE per cycle, before the read, when the unread backlog exceeds the
# incremental cap and older records will therefore be skipped.
#
# This READS the shared reader's state file (inode:offset) rather than owning it.
# The coupling is deliberate and one-directional: PortScan never WRITES that file,
# and every parse step below fails closed to "no warning". If the reader's format
# ever changes, this degrades to silence on the WARN only — it can never affect
# detection, and it can never invent a backlog that is not there.
_nftban_portscan_classic_warn_backlog() {
    local f="$1" size ino key state prev_ino prev_off backlog cap
    cap="${PORTSCAN_CLASSIC_CURSOR_MAX_BYTES:-1048576}"
    size="$(stat -c %s "$f" 2>/dev/null)" || return 0
    ino="$(stat -c %i "$f" 2>/dev/null)"  || return 0
    [[ "$size" =~ ^[0-9]+$ && "$ino" =~ ^[0-9]+$ ]] || return 0
    # v1.235: the SAME key the reader writes (nftban_http_cursor_key), so a long path whose
    # key is hashed (part c1 of BUG-HTTP-READ-INCREMENTAL-…) is still found here.
    if declare -F nftban_http_cursor_key >/dev/null 2>&1; then key="$(nftban_http_cursor_key "$f")"
    else key="$(printf '%s' "$f" | tr '/' '_')"; fi
    state="${PORTSCAN_CLASSIC_CURSOR_DIR}/${key}"
    # No cursor yet: the bounded current tail IS the intended first read, not a skip.
    [[ -r "$state" ]] || return 0
    IFS=':' read -r prev_ino prev_off < "$state" 2>/dev/null || return 0
    [[ "$prev_ino" =~ ^[0-9]+$ && "$prev_off" =~ ^[0-9]+$ ]] || return 0
    # Rotation is a different condition and is handled by the reader, not a backlog.
    [[ "$prev_ino" == "$ino" ]] || return 0
    backlog=$(( size - prev_off ))
    (( backlog > cap )) || return 0
    _nftban_portscan_classic_log "WARN" \
        "PortScan log backlog exceeds incremental read cap; older records will be skipped to preserve live-tail detection (path=${f} backlog_bytes=${backlog} cap_bytes=${cap})"
}

# Emit only records not yet consumed from a FILE source.
#
# READ MODE — tail-biased (the shared reader's DEFAULT). Do not re-enable
# NFTBAN_HTTP_LOG_READ_FORWARD here. Forward mode is correct for BotScan, which
# owns its spool and legitimately drains backlog, and WRONG for PortScan, which
# consumes an external live system log. Proven on srv3 (kern.log, 484 MB), three
# separate runtime failures came from that one line:
#
#   D1 CURSOR NEVER PERSISTED. Forward mode runs `tail -c +N file | head -c CAP`;
#      on a file larger than CAP, head exits early, tail takes SIGPIPE (141),
#      pipefail propagates it and errexit aborts the process-substitution subshell
#      BEFORE the reader persists its offset. maintenance.sh and this module both
#      run `set -Eeuo pipefail`, so in production the cursor was never written and
#      the whole feature was inert. Measured: set-e+pipefail -> cursor absent;
#      any other combination -> cursor present.
#   D2 BOF BOOTSTRAP. With no cursor, prev_ino=0 never matches the real inode, so
#      the reader treats first use as ROTATION and starts at byte 0. Forward mode
#      then drains CAP bytes per cycle: ~8 hours to reach the tail of a 484 MB log
#      that keeps growing, i.e. current scans unread. Replay traded for blindness.
#   D3 the original replay, left unfixed because D1 made the fix inert.
#
# Tail-biased mode fixes all three: `start` is clamped to size-CAP so the first
# read is the CURRENT tail and the offset is seeded at EOF; `tail` then emits
# ≈exactly CAP bytes so head does not close early and the SIGPIPE abort does not
# arise. Verified on the live file under `set -Eeuo pipefail` inside this exact
# pipeline: call 1 -> bounded current tail + cursor seeded at EOF, call 2 -> only
# the newly appended records, call 3 -> zero.
#
# The trade is explicit: falling more than CAP behind SKIPS the excess instead of
# lagging. For a live detector that is the correct side — stale records are worth
# less than current ones — but the skip must never be silent, hence the WARN above.
#
# Degradation ladder (a broken cursor must never look like "nothing happened"):
#   cursor disabled / reader absent -> legacy bounded read, silent (by design)
#   state dir unwritable            -> legacy bounded read + WARN
#   backlog > cap                   -> incremental read + WARN (records skipped)
_nftban_portscan_classic_read_file_source() {
    local f="$1"
    if [[ "${PORTSCAN_CLASSIC_CURSOR_ENABLED:-true}" == "true" ]] \
       && type -t nftban_http_read_incremental &>/dev/null; then
        if mkdir -p "$PORTSCAN_CLASSIC_CURSOR_DIR" 2>/dev/null; then
            _nftban_portscan_classic_warn_backlog "$f"
            # v1.239: the new offset is STAGED, not persisted; it is committed only
            # after this batch has been processed (_nftban_portscan_classic_file_commit).
            # A staged offset left by an aborted cycle is never committed.
            rm -f "${PORTSCAN_CLASSIC_CURSOR_DIR}/file.pending" 2>/dev/null || true
            # v1.239 (P12-W01): complete records only; a half-written last line waits.
            NFTBAN_HTTP_COMPLETE_RECORDS_ONLY=true \
            NFTBAN_HTTP_CURSOR_PENDING="${PORTSCAN_CLASSIC_CURSOR_DIR}/file.pending" \
            NFTBAN_HTTP_LOG_OFFSET_DIR="$PORTSCAN_CLASSIC_CURSOR_DIR" \
            NFTBAN_HTTP_LOG_MAX_BYTES="$PORTSCAN_CLASSIC_CURSOR_MAX_BYTES" \
            nftban_http_read_incremental "$f"
            return 0
        fi
        _nftban_portscan_classic_log "WARN" \
            "cursor state dir not writable (${PORTSCAN_CLASSIC_CURSOR_DIR}) — falling back to bounded re-read; replay suppression INACTIVE"
    fi
    { tail -5000 "$f" 2>/dev/null || true; }
}

# Fetch a journald batch into $1, echoing the batch's end cursor on stdout.
# The cursor is NOT persisted here — the caller commits it only after the batch
# has been processed.
_nftban_portscan_classic_journal_fetch() {
    local out="$1" window="$2"
    local cursor_file="${PORTSCAN_CLASSIC_CURSOR_DIR}/journal.cursor"
    # v1.241: LC_ALL=C: the parser reads English month names; a localized month made every line malformed.
    local -a jcmd=(env LC_ALL=C journalctl -k --no-pager --show-cursor)
    local resumed=false

    if [[ "${PORTSCAN_CLASSIC_CURSOR_ENABLED:-true}" == "true" && -r "$cursor_file" ]]; then
        local saved
        saved=$(cat "$cursor_file" 2>/dev/null) || saved=""
        if [[ -n "$saved" ]]; then
            jcmd+=(--after-cursor="$saved")
            resumed=true
        else
            _nftban_portscan_classic_log "WARN" \
                "journal cursor file present but unreadable/empty — bounded re-read this cycle; replay suppression INACTIVE"
        fi
    fi
    # BOOTSTRAP (no cursor yet) is not a failure: bound by the time window
    # exactly as before, and this cycle establishes the cursor.
    [[ "$resumed" == "true" ]] || jcmd+=(--since "${window} seconds ago")

    "${jcmd[@]}" >"$out" 2>/dev/null || true
    # journalctl prints "-- cursor: <c>" as the final line under --show-cursor.
    sed -n 's/^-- cursor: //p' "$out" 2>/dev/null | tail -1
}

# Emit the journald records to process this cycle.
#   batch file present -> the cursor-resumed batch already fetched
#   batch file absent   -> legacy bounded read (degraded: replays, never blind)
_nftban_portscan_classic_journal_stream() {
    local batch="$1" window="$2"
    if [[ -n "$batch" && -r "$batch" ]]; then
        cat "$batch" 2>/dev/null || true
        return 0
    fi
    { LC_ALL=C journalctl -k --since "${window} seconds ago" --no-pager 2>/dev/null || true; }
}

# Commit a journald cursor atomically. Called ONLY after successful processing.
_nftban_portscan_classic_journal_commit() {
    local cursor="$1"
    [[ -n "$cursor" && "${PORTSCAN_CLASSIC_CURSOR_ENABLED:-true}" == "true" ]] || return 0
    local cursor_file="${PORTSCAN_CLASSIC_CURSOR_DIR}/journal.cursor"
    if ! mkdir -p "$PORTSCAN_CLASSIC_CURSOR_DIR" 2>/dev/null; then
        _nftban_portscan_classic_log "WARN" \
            "cannot create cursor dir — journal cursor NOT advanced; next cycle will re-read (replay, not loss)"
        return 0
    fi
    if printf '%s\n' "$cursor" > "${cursor_file}.tmp" 2>/dev/null; then
        mv -f "${cursor_file}.tmp" "$cursor_file" 2>/dev/null || \
            _nftban_portscan_classic_log "WARN" "journal cursor commit failed — next cycle re-reads this batch"
    else
        _nftban_portscan_classic_log "WARN" "journal cursor write failed — next cycle re-reads this batch"
    fi
    return 0
}

# v1.239 (BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING): commit the
# file offset the shared reader STAGED for this batch. Called ONLY after the batch
# has been processed. No staged offset (cursor disabled, degraded read, stat
# failure) = nothing to commit. A staged entry that does not name a cursor in
# PortScan's own cursor dir, or carries no inode:offset, is discarded with a WARN.
_nftban_portscan_classic_file_commit() {
    [[ "${PORTSCAN_CLASSIC_CURSOR_ENABLED:-true}" == "true" ]] || return 0
    local pending="${PORTSCAN_CLASSIC_CURSOR_DIR}/file.pending" statefile="" value=""
    [[ -r "$pending" ]] || return 0
    IFS=$'\t' read -r statefile value < "$pending" 2>/dev/null || true
    rm -f "$pending" 2>/dev/null || true
    if [[ "$statefile" != "${PORTSCAN_CLASSIC_CURSOR_DIR}/"* || "$statefile" == *"/../"* \
          || ! "$value" =~ ^[0-9]+:[0-9]+$ ]]; then
        _nftban_portscan_classic_log "WARN" "staged file cursor malformed — not committed; next cycle re-reads this batch (replay, not loss)"
        return 0
    fi
    if printf '%s\n' "$value" > "${statefile}.tmp" 2>/dev/null \
       && mv -f "${statefile}.tmp" "$statefile" 2>/dev/null; then
        return 0
    fi
    rm -f "${statefile}.tmp" 2>/dev/null || true
    _nftban_portscan_classic_log "WARN" "file cursor commit failed — next cycle re-reads this batch (replay, not loss)"
    return 0
}

# v1.239 (BUG-PORTSCAN-CLASSIC-INPUT-WINDOW-COUNTS-FOREIGN-LINES): the per-cycle
# volume bound counts MATCHING lines only. Before v1.239 both pipelines ran
# `tail -5000` over RAW lines before the prefix filter, so on a busy kernel log
# (drop logs, other modules) PortScan lines older than the last 5000 raw lines of
# the batch were silently dropped, and `tail -1000` after the filter dropped more
# without a word. Internal bound (deliberately not a config key).
declare -g _PORTSCAN_CLASSIC_MATCH_CAP=1000
# Sentinel line the bound emits after the kept lines when it dropped any
# (record separator byte: never the first byte of a kernel log line).
declare -g _PORTSCAN_CLASSIC_SKIP_SENTINEL=$'\036PORTSCAN_INPUT_SKIPPED'

# Keep the newest _PORTSCAN_CLASSIC_MATCH_CAP lines of the (already prefix-filtered)
# stream; when more arrived, append "<sentinel> <skipped> <cap>". awk reads to EOF,
# so its producer never takes SIGPIPE under pipefail.
_nftban_portscan_classic_bound_matches() {
    awk -v cap="${_PORTSCAN_CLASSIC_MATCH_CAP:-1000}" -v sent="${_PORTSCAN_CLASSIC_SKIP_SENTINEL}" '
        { buf[NR % cap] = $0 }
        END {
            first = (NR > cap) ? NR - cap + 1 : 1
            for (i = first; i <= NR; i++) print buf[i % cap]
            if (NR > cap) printf "%s %d %d\n", sent, NR - cap, cap
        }'
}

# Report the sentinel line (input skipped by the bound) in the module log. rc 0 = it was the sentinel.
_nftban_portscan_classic_report_skip() {
    local line="$1" rest skipped cap
    [[ "$line" == "${_PORTSCAN_CLASSIC_SKIP_SENTINEL} "* ]] || return 1
    # Split by expansion, not read: the module runs under IFS=$'\n\t' (strict.sh).
    rest="${line#"${_PORTSCAN_CLASSIC_SKIP_SENTINEL} "}"
    skipped="${rest%% *}"; cap="${rest#* }"
    _nftban_portscan_classic_log "WARN" \
        "PORTSCAN_INPUT_SKIPPED matching_lines=${skipped:-?} cap=${cap:-?} source=${2:-?}: more PortScan lines than the per-cycle bound arrived; the oldest were not processed"
    return 0
}

# v1.239 (BUG-PORTSCAN-CLASSIC-PREFERS-RSYSLOG-FILE-OVER-JOURNAL): the effective
# input source is VISIBLE. Logged once when it changes (first cycle, a switch
# journal <-> file), not every minute; an explicit journal choice that cannot be
# honoured is a WARN every cycle.
_nftban_portscan_classic_report_source() {
    [[ "${_PORTSCAN_CLASSIC_REPORT_ONLY:-false}" != true ]] || return 0
    local src="$1" mark="${PORTSCAN_CLASSIC_CURSOR_DIR}/source.effective" prev=""
    if [[ "${PORTSCAN_CLASSIC_USE_JOURNALCTL:-auto}" == "true" && "$src" != "journalctl" ]]; then
        _nftban_portscan_classic_log "WARN" "PORTSCAN_INPUT_SOURCE USE_JOURNALCTL=true but journalctl is unavailable; reading ${src}"
    fi
    [[ -r "$mark" ]] && prev=$(<"$mark")
    [[ "$prev" == "$src" ]] && return 0
    _nftban_portscan_classic_log "INFO" "PORTSCAN_INPUT_SOURCE source=${src} previous=${prev:-none} USE_JOURNALCTL=${PORTSCAN_CLASSIC_USE_JOURNALCTL:-auto} LOG_FILE=${PORTSCAN_CLASSIC_LOG_FILE:-}"
    if mkdir -p "$PORTSCAN_CLASSIC_CURSOR_DIR" 2>/dev/null; then
        printf '%s\n' "$src" > "$mark" 2>/dev/null || true
    fi
    return 0
}

nftban_portscan_classic_process_logs() {
    # BUGFIX v1.78.1: Self-initialize config before using variables
    # Invariant: No module function may assume config is loaded by its caller
    nftban_portscan_classic_load_config 2>/dev/null || true
    # A report reads the recent lines beside the detector: its read position is neither used nor moved.
    if [[ "${_PORTSCAN_CLASSIC_REPORT_ONLY:-false}" == true ]]; then
        local PORTSCAN_CLASSIC_CURSOR_ENABLED=false
    fi

    local log_source
    log_source=$(nftban_portscan_classic_find_log) || {
        _nftban_portscan_classic_log "ERROR" "No log source found (checked /var/log/kern.log, /var/log/messages, /var/log/syslog, journalctl)"
        return 1
    }
    _nftban_portscan_classic_report_source "$log_source"

    # All config variables use safe defaults for strict mode (set -u)
    local log_prefix="${PORTSCAN_CLASSIC_LOG_PREFIX:-NFTBAN_PORTSCAN:}"
    local log_prefix_legacy="${PORTSCAN_CLASSIC_LOG_PREFIX_LEGACY:-nftban: portscan:}"
    local time_window="${PORTSCAN_CLASSIC_TIME_WINDOW:-60}"
    local current_time
    # Use timestamp library if available, fallback to date
    if declare -f nftban_timestamp_unix &>/dev/null; then
        current_time=$(nftban_timestamp_unix)
    else
        current_time=$(date +%s)
    fi
    local cutoff_time
    cutoff_time=$((current_time - time_window))
    # v1.233.1 EVENT-TIME FRESHNESS: evidence whose EVENT time is older than
    # cycle start - max(W, D) is not eligible for realtime classification.
    # W = PORTSCAN_CLASSIC_TIME_WINDOW (scan span; bounds the class windows),
    # D = _PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S (accepted-age policy bound
    # derived from the daemon cadence, see its declaration). This also makes
    # offline input (`nftban portscan check <file>`) safe by construction:
    # offline historical input is not automatically current enforcement
    # evidence -- it is still parsed, emitted and reported, but older lines
    # are counted stale and cannot ban now. A resumed --after-cursor backlog or a
    # bootstrap tail older than that is still EMITTED as micro-events (stealth
    # aggregation is unchanged) but cannot be classified as one current scan.
    # The upper bound ("processing now") is sampled AFTER the read, below: a
    # record appended while this cycle was reading is not "future".
    local fresh_span="$time_window"
    (( _PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S > fresh_span )) && fresh_span="$_PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S"
    _PORTSCAN_CLASSIC_EVIDENCE_CUTOFF=$((current_time - fresh_span))
    _PORTSCAN_CLASSIC_EVIDENCE_START="$current_time"
    _PORTSCAN_CLASSIC_PRESSURE_CUTOFF=""
    _PORTSCAN_CLASSIC_EPOCH_CACHE_KEY=""; _PORTSCAN_CLASSIC_EPOCH_CACHE_VAL=""
    _PORTSCAN_CLASSIC_EVIDENCE_NOW=""
    _PORTSCAN_CLASSIC_EXCLUDED_MALFORMED=0
    _PORTSCAN_CLASSIC_EXCLUDED_STALE=0
    _PORTSCAN_CLASSIC_EXCLUDED_FUTURE=0
    _PORTSCAN_CLASSIC_NOT_KERNEL=0
    _PORTSCAN_CLASSIC_BAN_FAILURES=0

    # Escape regex metacharacters in log prefixes for safe use in grep -E
    # This prevents injection attacks if config values contain special characters
    local log_prefix_escaped log_prefix_legacy_escaped
    # Journal batch file + its end cursor (set by the journal branch; committed at the end).
    local _ps_jbatch="" _ps_jcursor=""
    log_prefix_escaped=$(printf '%s' "$log_prefix" | sed 's/[][\.|$(){}?+*^]/\\&/g')
    log_prefix_legacy_escaped=$(printf '%s' "$log_prefix_legacy" | sed 's/[][\.|$(){}?+*^]/\\&/g')

    # Read recent log entries - handle both file and journalctl
    # Accept both new and legacy prefixes for backwards compatibility
    # Use process substitution with direct commands instead of eval for safety
    if [[ "$log_source" == "journalctl" ]]; then
        # Use journalctl for kernel logs on systemd systems
        _nftban_portscan_classic_log "DEBUG" "Reading from journalctl (kernel logs)"
        # v1.238.1: this runs every detection cycle inside nftband (nftband_t, PrivateTmp), which may
        # not create in /tmp — batch in the labelled runtime dir (lib/nft_probe.sh _nftban_probe_capture_dir).
        if ! declare -F _nftban_probe_capture_dir >/dev/null 2>&1 \
           && [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" ]]; then
            # shellcheck source=/usr/lib/nftban/lib/nft_probe.sh
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" 2>/dev/null || true
        fi
        if declare -F _nftban_probe_capture_dir >/dev/null 2>&1; then
            _ps_jbatch=$(mktemp "$(_nftban_probe_capture_dir)/nftban-portscan-journal.XXXXXX" 2>/dev/null) || _ps_jbatch=""
        else
            _ps_jbatch=""
        fi
        if [[ -z "$_ps_jbatch" ]]; then
            # DEGRADED, NOT BLIND. An earlier version pointed the batch at
            # /dev/null here: it logged a warning and then processed nothing,
            # which is exactly the "cursor failure looks like nothing happened"
            # outcome this lane exists to prevent. The stream helper now performs
            # the legacy bounded read directly, so detection continues with
            # replay (the old behaviour) rather than silently stopping.
            _nftban_portscan_classic_log "WARN" \
                "cannot create journal batch file — falling back to bounded re-read; replay suppression INACTIVE this cycle"
        else
            _ps_jcursor=$(_nftban_portscan_classic_journal_fetch "$_ps_jbatch" "$time_window")
        fi
        while IFS= read -r line; do
            _nftban_portscan_classic_report_skip "$line" journal && continue
            local parsed
            parsed=$(nftban_portscan_classic_parse_line "$line") || {
                [[ $? -ne 2 ]] || _PORTSCAN_CLASSIC_NOT_KERNEL=$((_PORTSCAN_CLASSIC_NOT_KERNEL + 1))
                continue
            }

            IFS='|' read -r src_ip dst_ip dst_port proto <<< "$parsed"

            # Skip whitelisted IPs - HARD GATE (no state accumulation)
            if nftban_portscan_classic_is_whitelisted "$src_ip"; then
                continue
            fi

            # Trusted-monitoring-flow exclusion: suppress EVENT GENERATION (no event,
            # no spool/state entry) ONLY for an exactly-declared, within-rate trusted
            # flow tuple. Any dimension mismatch or an over-rate matching flow falls
            # through to the normal emit+record path (abnormal behaviour stays visible).
            # Firewall acceptance, ban authority, whitelist, and the classifier are unchanged.
            if type -t nftban_portscan_trusted_flow_suppress &>/dev/null \
               && nftban_portscan_trusted_flow_suppress "$src_ip" "$dst_ip" "$dst_port" "$proto"; then
                continue
            fi

            # Emit micro-event for stealth aggregation (uses original log timestamp)
            local log_ts
            log_ts=$(_nftban_portscan_extract_timestamp "$line")
            _nftban_portscan_emit_event "$src_ip" "$dst_ip" "$dst_port" "$proto" "SYN" "$log_ts"

            # Record this connection for realtime detection at its OWN event time
            # (v1.233.1: was the per-run $current_time, which collapsed every
            # batch to duration 0 and made any STROBE_PORTS ports a "strobe").
            # A line without a parseable event time is excluded, never re-stamped.
            if _nftban_portscan_classic_line_epoch "$line"; then
                nftban_portscan_classic_record_connection "$src_ip" "$dst_ip" "$dst_port" "$_PORTSCAN_CLASSIC_EVENT_EPOCH"
            else
                _PORTSCAN_CLASSIC_EXCLUDED_MALFORMED=$((_PORTSCAN_CLASSIC_EXCLUDED_MALFORMED + 1))
            fi

        # v1.229.x PORTSCAN-CURSOR: resume after the last COMMITTED cursor so
        # already-consumed records are not re-emitted. The batch is buffered because
        # the cursor must not be committed until the batch has been processed.
        # v1.239: the prefix filter runs FIRST and the bound counts matching lines
        # (_nftban_portscan_classic_bound_matches); a skip is reported, never silent.
        # NOTE the braces around grep: an unbraced `grep ... || true | next` parses as
        # `grep || (true | next)`, which silently DROPS the bound whenever grep matches.
        done < <({ _nftban_portscan_classic_journal_stream "$_ps_jbatch" "$time_window"; } | { grep -E -- "${log_prefix_escaped}|${log_prefix_legacy_escaped}" 2>/dev/null || true; } | _nftban_portscan_classic_bound_matches)

        # v1.239: the cursor is committed at the END of this function (after the
        # analysis and save_state), not here: an abort in the analysis would
        # otherwise skip this batch for good.
    else
        # grep returns 1 when no matches found - use || true to handle this
        _nftban_portscan_classic_log "DEBUG" "Reading from file: $log_source"
        while IFS= read -r line; do
            _nftban_portscan_classic_report_skip "$line" file && continue
            local parsed
            parsed=$(nftban_portscan_classic_parse_line "$line") || {
                [[ $? -ne 2 ]] || _PORTSCAN_CLASSIC_NOT_KERNEL=$((_PORTSCAN_CLASSIC_NOT_KERNEL + 1))
                continue
            }

            IFS='|' read -r src_ip dst_ip dst_port proto <<< "$parsed"

            # Skip whitelisted IPs - HARD GATE (no state accumulation)
            if nftban_portscan_classic_is_whitelisted "$src_ip"; then
                continue
            fi

            # Trusted-monitoring-flow exclusion: suppress EVENT GENERATION (no event,
            # no spool/state entry) ONLY for an exactly-declared, within-rate trusted
            # flow tuple. Any dimension mismatch or an over-rate matching flow falls
            # through to the normal emit+record path (abnormal behaviour stays visible).
            # Firewall acceptance, ban authority, whitelist, and the classifier are unchanged.
            if type -t nftban_portscan_trusted_flow_suppress &>/dev/null \
               && nftban_portscan_trusted_flow_suppress "$src_ip" "$dst_ip" "$dst_port" "$proto"; then
                continue
            fi

            # Emit micro-event for stealth aggregation (uses original log timestamp)
            local log_ts
            log_ts=$(_nftban_portscan_extract_timestamp "$line")
            _nftban_portscan_emit_event "$src_ip" "$dst_ip" "$dst_port" "$proto" "SYN" "$log_ts"

            # Record this connection for realtime detection at its OWN event time
            # (v1.233.1: was the per-run $current_time, which collapsed every
            # batch to duration 0 and made any STROBE_PORTS ports a "strobe").
            # A line without a parseable event time is excluded, never re-stamped.
            if _nftban_portscan_classic_line_epoch "$line"; then
                nftban_portscan_classic_record_connection "$src_ip" "$dst_ip" "$dst_port" "$_PORTSCAN_CLASSIC_EVENT_EPOCH"
            else
                _PORTSCAN_CLASSIC_EXCLUDED_MALFORMED=$((_PORTSCAN_CLASSIC_EXCLUDED_MALFORMED + 1))
            fi

        # v1.229.x PORTSCAN-CURSOR: emit only bytes not yet consumed (inode:offset
        # via the canonical incremental reader, itself bounded by
        # PORTSCAN_CLASSIC_CURSOR_MAX_BYTES with a WARN on a skipped backlog).
        # v1.239: the prefix filter runs FIRST and the bound counts MATCHING lines
        # (_nftban_portscan_classic_bound_matches); the v1.82 raw `tail -5000` before
        # the filter silently dropped PortScan lines behind foreign kernel lines.
        # SIGPIPE: { cmd || true; } and an awk that reads to EOF.
        done < <({ _nftban_portscan_classic_read_file_source "$log_source"; } | { grep -E -- "${log_prefix_escaped}|${log_prefix_legacy_escaped}" 2>/dev/null || true; } | _nftban_portscan_classic_bound_matches)
    fi

    # v1.233.1 EVENT-TIME: sample "processing now" once the read is complete and
    # drop evidence stamped after it (future-dated records never take part in
    # current enforcement), then report every exclusion so none is silent.
    if declare -f nftban_timestamp_unix &>/dev/null; then
        _PORTSCAN_CLASSIC_EVIDENCE_NOW=$(nftban_timestamp_unix)
    else
        _PORTSCAN_CLASSIC_EVIDENCE_NOW=$(date +%s)
    fi
    nftban_portscan_classic_cleanup_old_entries
    if (( _PORTSCAN_CLASSIC_EXCLUDED_MALFORMED + _PORTSCAN_CLASSIC_EXCLUDED_STALE + _PORTSCAN_CLASSIC_EXCLUDED_FUTURE > 0 )); then
        _nftban_portscan_classic_log "INFO" "PORTSCAN_EVENT_TIME excluded from realtime classification: malformed=${_PORTSCAN_CLASSIC_EXCLUDED_MALFORMED} stale=${_PORTSCAN_CLASSIC_EXCLUDED_STALE} future=${_PORTSCAN_CLASSIC_EXCLUDED_FUTURE} eligible=[${_PORTSCAN_CLASSIC_EVIDENCE_CUTOFF},${_PORTSCAN_CLASSIC_EVIDENCE_NOW}] (micro-events still emitted)"
    fi

    if (( _PORTSCAN_CLASSIC_NOT_KERNEL > 0 )); then
        _nftban_portscan_classic_log "WARN" "PORTSCAN_LINES_NOT_READ lines=${_PORTSCAN_CLASSIC_NOT_KERNEL}: they have the PortScan prefix, but not the form of a kernel line (time, host, kernel:), so they are not counted. If 'journalctl -k -n 1' shows a line, use the kernel journal: PORTSCAN_CLASSIC_USE_JOURNALCTL=\"true\""
    fi

    # Analyze and block if needed
    nftban_portscan_classic_analyze_all

    # Save state for progressive banning persistence
    nftban_portscan_classic_save_state

    # v1.239 COMMIT-AFTER-PROCESSING (BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING).
    # Reaching this point means the batch was read, recorded, analysed (bans) and the
    # state saved, so the read position may advance. Before v1.239 the file offset was
    # persisted by the reader itself and the journal cursor before the analysis, so an
    # aborted cycle lost its batch. Advancing any earlier converts replay into loss.
    if [[ "$log_source" == "journalctl" ]]; then
        _nftban_portscan_classic_journal_commit "$_ps_jcursor"
        if [[ -n "$_ps_jbatch" ]]; then rm -f "$_ps_jbatch" 2>/dev/null || true; fi
    else
        _nftban_portscan_classic_file_commit
    fi

    # v1.239 (BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN): refused bans stay in
    # _PORTSCAN_CLASSIC_BAN_FAILURES; nftban_portscan_run turns them into the cycle
    # result (rc 1) AFTER every source has run. Returning 1 here would abort the
    # remaining sources (hybrid) under set -e.
    return 0
}

# =============================================================================
# CONNECTION TRACKING
# =============================================================================

# Record a connection attempt
nftban_portscan_classic_record_connection() {
    local src_ip="$1"
    local dst_ip="$2"
    local dst_port="$3"
    local timestamp="$4"

    local max_tracked="${PORTSCAN_CLASSIC_MAX_TRACKED_IPS}"

    # v1.233.1 EVENT-TIME: evidence older than the cycle's freshness cutoff is not
    # eligible for realtime classification, so it is not tracked at all (its
    # micro-event was already emitted by the caller for stealth aggregation).
    local cutoff="${_PORTSCAN_CLASSIC_EVIDENCE_CUTOFF:-}"
    if [[ "$cutoff" =~ ^[0-9]+$ && "$timestamp" =~ ^[0-9]+$ ]] && (( timestamp < cutoff )); then
        _PORTSCAN_CLASSIC_EXCLUDED_STALE=$(( ${_PORTSCAN_CLASSIC_EXCLUDED_STALE:-0} + 1 ))
        return 0
    fi

    # Check if we're tracking too many IPs
    if [[ ${#_PORTSCAN_CLASSIC_IP_PORTS[@]} -ge $max_tracked ]]; then
        # v1.233.1: within a cycle the cutoff is fixed and stale evidence is
        # never admitted (above), so a second pressure cleanup with the same
        # cutoff cannot remove anything; skip it instead of rescanning every
        # tracked IP on every record (O(records x evidence)).
        if [[ -z "$cutoff" || "$cutoff" != "${_PORTSCAN_CLASSIC_PRESSURE_CUTOFF:-}" ]]; then
            nftban_portscan_classic_cleanup_old_entries
            _PORTSCAN_CLASSIC_PRESSURE_CUTOFF="$cutoff"
        fi
    fi

    # Add port to tracked list for this IP
    local current_ports="${_PORTSCAN_CLASSIC_IP_PORTS[$src_ip]:-}"
    local port_pattern=" ${dst_port} "
    if [[ ! " $current_ports " =~ $port_pattern ]]; then
        _PORTSCAN_CLASSIC_IP_PORTS["$src_ip"]="${current_ports} ${dst_port}"
    fi

    # Add timestamp
    local current_timestamps="${_PORTSCAN_CLASSIC_IP_TIMESTAMPS[$src_ip]:-}"
    _PORTSCAN_CLASSIC_IP_TIMESTAMPS["$src_ip"]="${current_timestamps} ${timestamp}"

    # Add target if different from self
    if [[ -n "$dst_ip" ]]; then
        local current_targets="${_PORTSCAN_CLASSIC_IP_TARGETS[$src_ip]:-}"
        local target_pattern=" ${dst_ip} "
        if [[ ! " $current_targets " =~ $target_pattern ]]; then
            _PORTSCAN_CLASSIC_IP_TARGETS["$src_ip"]="${current_targets} ${dst_ip}"
        fi
    fi

    # Per-connection evidence (event time, port, target) for event-time windows.
    _PORTSCAN_CLASSIC_IP_EVENTS["$src_ip"]="${_PORTSCAN_CLASSIC_IP_EVENTS[$src_ip]:-} ${timestamp},${dst_port},${dst_ip}"

    return 0
}

# Cleanup old tracking entries
#
# v1.233.1 EVENT-TIME: the cutoff is the SAME freshness cutoff the classifier
# uses (optional $1, else the running cycle's _PORTSCAN_CLASSIC_EVIDENCE_CUTOFF,
# else now - TIME_WINDOW). Tracked timestamps are real event times now, so a
# cutoff taken from a later wall-clock "now" would evict evidence that is still
# eligible. For an IP with per-connection evidence, stale connections are
# dropped and the aggregate views (ports/targets/timestamps) are REBUILT from
# the survivors -- previously ports/targets were never pruned at all.
nftban_portscan_classic_cleanup_old_entries() {
    local time_window="${PORTSCAN_CLASSIC_TIME_WINDOW}"
    local cutoff_time="${_PORTSCAN_CLASSIC_EVIDENCE_CUTOFF:-}"
    if [[ ! "$cutoff_time" =~ ^[0-9]+$ ]]; then
        local current_time
        # Use timestamp library if available, fallback to date
        if declare -f nftban_timestamp_unix &>/dev/null; then
            current_time=$(nftban_timestamp_unix)
        else
            current_time=$(date +%s)
        fi
        local fresh_span="$time_window"
        (( _PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S > fresh_span )) && fresh_span="$_PORTSCAN_CLASSIC_ACCEPTED_AGE_POLICY_S"
        cutoff_time=$((current_time - fresh_span))
    fi

    # Upper bound: only once the cycle has sampled "processing now" (after the
    # read). A mid-ingest cleanup has no upper bound yet and removes nothing
    # that could still be eligible.
    local now_bound="${_PORTSCAN_CLASSIC_EVIDENCE_NOW:-}"
    [[ "$now_bound" =~ ^[0-9]+$ ]] || now_bound=""

    local ip
    for ip in "${!_PORTSCAN_CLASSIC_IP_EVENTS[@]}"; do
        local -a ev_array=()
        IFS=$' \t\n' read -ra ev_array <<< "${_PORTSCAN_CLASSIC_IP_EVENTS[$ip]}"
        local kept="" kept_ts="" kept_ports=" " kept_targets=" " ev ev_ts ev_rest ev_port ev_tgt
        for ev in "${ev_array[@]}"; do
            ev_ts="${ev%%,*}"; ev_rest="${ev#*,}"
            ev_port="${ev_rest%%,*}"; ev_tgt="${ev_rest#*,}"
            [[ "$ev_ts" =~ ^[0-9]+$ ]] || continue
            (( ev_ts >= cutoff_time )) || continue
            if [[ -n "$now_bound" ]] && (( ev_ts > now_bound )); then
                _PORTSCAN_CLASSIC_EXCLUDED_FUTURE=$(( ${_PORTSCAN_CLASSIC_EXCLUDED_FUTURE:-0} + 1 ))
                continue
            fi
            kept+=" ${ev}"
            kept_ts+=" ${ev_ts}"
            [[ "$kept_ports" == *" ${ev_port} "* ]] || kept_ports+="${ev_port} "
            if [[ -n "$ev_tgt" && "$kept_targets" != *" ${ev_tgt} "* ]]; then
                kept_targets+="${ev_tgt} "
            fi
        done
        if [[ -n "$kept" ]]; then
            _PORTSCAN_CLASSIC_IP_EVENTS["$ip"]="$kept"
            _PORTSCAN_CLASSIC_IP_TIMESTAMPS["$ip"]="$kept_ts"
            _PORTSCAN_CLASSIC_IP_PORTS["$ip"]="${kept_ports% }"
            if [[ "$kept_targets" =~ [^[:space:]] ]]; then
                _PORTSCAN_CLASSIC_IP_TARGETS["$ip"]="${kept_targets% }"
            else
                unset "_PORTSCAN_CLASSIC_IP_TARGETS[$ip]"
            fi
        else
            unset "_PORTSCAN_CLASSIC_IP_EVENTS[$ip]"
            unset "_PORTSCAN_CLASSIC_IP_PORTS[$ip]"
            unset "_PORTSCAN_CLASSIC_IP_TIMESTAMPS[$ip]"
            unset "_PORTSCAN_CLASSIC_IP_TARGETS[$ip]"
        fi
    done

    # Aggregate-only entries (no per-connection evidence): legacy pruning.
    for ip in "${!_PORTSCAN_CLASSIC_IP_TIMESTAMPS[@]}"; do
        [[ -n "${_PORTSCAN_CLASSIC_IP_EVENTS[$ip]:-}" ]] && continue
        local timestamps="${_PORTSCAN_CLASSIC_IP_TIMESTAMPS[$ip]}"
        local new_timestamps=""
        local has_recent=false

        # Use read -ra to properly split into array. v1.156 PR-D: timestamps
        # are space-joined (see assignment "${current_timestamps} ${timestamp}"
        # at the tracker), so split on whitespace EXPLICITLY. A bare read -ra
        # would inherit a strict IFS=$'\n\t' (strict.sh) from the caller and
        # collapse the whole string into one element — same bug family as the
        # v1.152 feeds-select fix.
        local -a ts_array
        IFS=$' \t\n' read -ra ts_array <<< "$timestamps"

        for ts in "${ts_array[@]}"; do
            # Skip empty or non-numeric entries
            [[ -z "$ts" || ! "$ts" =~ ^[0-9]+$ ]] && continue

            if [[ $ts -ge $cutoff_time ]]; then
                new_timestamps="${new_timestamps} ${ts}"
                has_recent=true
            fi
        done

        if [[ "$has_recent" == "true" ]]; then
            _PORTSCAN_CLASSIC_IP_TIMESTAMPS["$ip"]="$new_timestamps"
        else
            # No recent activity, remove tracking
            unset "_PORTSCAN_CLASSIC_IP_PORTS[$ip]"
            unset "_PORTSCAN_CLASSIC_IP_TIMESTAMPS[$ip]"
            unset "_PORTSCAN_CLASSIC_IP_TARGETS[$ip]"
        fi
    done

    return 0
}

# v1.241 (BUG-PORTSCAN-CLASSIC-BLOCKED-STATE-NEVER-EXPIRES): a BLOCKED entry suppresses
# re-detection only while the ban it records can still be in force. The entry is
# "block_ts:duration"; a legacy entry (block_ts only, written before v1.241) uses
# PORTSCAN_CLASSIC_BAN_DEFAULT. An expired or malformed entry is dropped, so a repeat
# scanner is detected and banned again, and progressive banning (BAN_COUNT) applies.
# A ban removed before its expiry (manual unban) is found with the daemon's existing
# check request (nft_ipc_check: 1 = not in any ban set); the entry is dropped too. An
# unanswered check (rc 2, daemon down) keeps the entry: no duplicate ban on doubt.
# Second argument "time": the expiry test only, no daemon request (used at load).
# Returns 0 while the entry is active, 1 otherwise.
_nftban_portscan_classic_block_active() {
    local ip="$1" mode="${2:-}" v ts dur now rc
    v="${_PORTSCAN_CLASSIC_IP_BLOCKED[$ip]:-}"
    [[ -n "$v" ]] || return 1
    ts="${v%%:*}"; dur="${PORTSCAN_CLASSIC_BAN_DEFAULT:-1800}"
    [[ "$v" == *:* ]] && dur="${v#*:}"
    if declare -f nftban_timestamp_unix &>/dev/null; then now=$(nftban_timestamp_unix); else now=$(date +%s); fi
    if [[ "$ts" =~ ^[0-9]+$ && "$dur" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] && (( now < ts + dur )); then
        [[ "$mode" == time ]] && return 0
        type -t nft_ipc_check &>/dev/null || return 0
        rc=0; nft_ipc_check "$ip" 2>/dev/null || rc=$?
        (( rc == 1 )) || return 0
        _nftban_portscan_classic_log "INFO" "PORTSCAN_BLOCKED_CLEARED ip=${ip}: no longer in a ban set before its expiry (unbanned); detection resumes"
    fi
    unset '_PORTSCAN_CLASSIC_IP_BLOCKED[$ip]'
    return 1
}

# =============================================================================
# SCAN DETECTION
# =============================================================================

# Analyze all tracked IPs for portscan behavior
nftban_portscan_classic_analyze_all() {
    local min_ports="${PORTSCAN_CLASSIC_MIN_PORTS}"

    for ip in "${!_PORTSCAN_CLASSIC_IP_PORTS[@]}"; do
        # Skip an address only while the ban recorded for it can still be in force
        _nftban_portscan_classic_block_active "$ip" && continue

        local scan_type
        # detect_scan_type returns 1 if no scan detected - that's normal behavior
        scan_type=$(nftban_portscan_classic_detect_scan_type "$ip") || true

        if [[ -n "$scan_type" ]]; then
            # v1.239 (BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN): a failed action for one
            # address is counted and the loop goes on. Bare, a refused ban aborted the
            # whole cycle under set -e: every address after it was never acted on.
            if ! nftban_portscan_classic_handle_detection "$ip" "$scan_type"; then
                _PORTSCAN_CLASSIC_BAN_FAILURES=$(( ${_PORTSCAN_CLASSIC_BAN_FAILURES:-0} + 1 ))
            fi
        fi
    done

    if (( ${_PORTSCAN_CLASSIC_BAN_FAILURES:-0} > 0 )); then
        _nftban_portscan_classic_log "ERROR" "PORTSCAN_BAN_FAILED count=${_PORTSCAN_CLASSIC_BAN_FAILURES} this cycle; the other detections were still processed; failed addresses are not recorded as blocked and are retried on new evidence"
    fi
    return 0
}

# v1.204 PORTSCAN GO-CLASSIFIER: read the live known-open service-port set
# (tcp_ports_in) so the Go classifier can EXCLUDE those ports from scan scoring.
# These ports are allowed context, never scan evidence.
#
# v1.235 (P12-A06 / OPEN_PORTSCAN_IPV6_VERDICT_SCORED_ON_IPV4_PORTS): the set was
# always read from the IPv4 table, so an IPv6 source was scored against the IPv4
# host's open ports. Both family tables carry their own tcp_ports_in
# (nftables.conf.tpl), which differ whenever ports.d differs per family.
_nftban_portscan_classic_known_open_ports() {
    local family="${1:-ipv4}" fam_table
    if [[ "$family" == "ipv6" ]]; then
        fam_table="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
    else
        fam_table="${NFTBAN_TABLE_IPV4:-ip nftban}"
    fi
    # Only the elements block is port data: the header names the table, and
    # "table ip6 nftban" would otherwise contribute a bogus port 6. awk reads to
    # EOF (no early exit), so the nft producer never takes SIGPIPE under pipefail.
    # v1.241 row 1289 A4: a failed read returns 1 (the known-open ports are UNKNOWN),
    # never an empty list; a set that reads fine with no elements is still "".
    local _out
    _out=$(nft list set ${fam_table} tcp_ports_in 2>/dev/null) || return 1
    awk '/elements = \{/ { f = 1; sub(/.*elements = \{/, "") }
         f { l = $0; if (l ~ /\}/) { sub(/\}.*/, "", l); f = 0 }
             gsub(/[^0-9]+/, " ", l); print l }' < <(printf '%s\n' "$_out" 2>/dev/null) \
        | tr ' ' '\n' | { grep -E '^[0-9]+$' || true; } | sort -un | tr '\n' ' '
}

# v1.204: obtain the TYPED Go verdict for one IP. Builds the per-IP request JSON
# (events from the tracked ports/target/timestamps + known-open set + thresholds),
# pipes it to `nftban-core portscan-classify`, logs the old-vs-new shadow line, and
# echoes the Go scan_type (empty when action=allow). Pure decision call — the shell
# (root) remains the log reader; nftban-core does not read logs or write sets.
_nftban_portscan_classic_go_verdict() {
    local ip="$1" family="${2:-ipv4}"
    local core_bin="${NFTBAN_CORE_BIN:-/usr/lib/nftban/bin/nftban-core}"
    [[ -x "$core_bin" ]] || { echo ""; return 0; }

    local ports="${_PORTSCAN_CLASSIC_IP_PORTS[$ip]:-}"
    local targets="${_PORTSCAN_CLASSIC_IP_TARGETS[$ip]:-}"
    local timestamps="${_PORTSCAN_CLASSIC_IP_TIMESTAMPS[$ip]:-}"
    local one_target; one_target=$(echo "$targets" | tr ' ' '\n' | grep -v '^$' | head -1)
    # v1.241 row 1289 A4: unknown known-open ports would score real open services as scan
    # evidence. No verdict from an unknown state: skip this IP for this cycle, and log it.
    local known_open
    if ! known_open=$(_nftban_portscan_classic_known_open_ports "$family"); then
        _nftban_portscan_classic_log "WARN" "PORTSCAN_KNOWN_OPEN_UNREAD family=${family} src_ip=${ip}: tcp_ports_in unreadable, classification skipped this cycle"
        echo ""; return 0
    fi

    # Build events[] (pair each port with the IP's first target + a timestamp).
    local -a parr tarr
    IFS=$' \t\n' read -ra parr <<< "$ports"
    IFS=$' \t\n' read -ra tarr <<< "$timestamps"
    local events="" i=0 sep=""
    if [[ -n "${_PORTSCAN_CLASSIC_IP_EVENTS[$ip]:-}" ]]; then
        # v1.233.1 EVENT-TIME: one event per recorded connection carrying its
        # REAL event time, restricted to the same eligibility bounds the shell
        # classifier uses (cutoff <= ts <= processing now). The Go classifier
        # takes min/max over these, so its strobe span is the true event span.
        # Target pairing is unchanged (the IP's first target).
        local -a garr=()
        IFS=$' \t\n' read -ra garr <<< "${_PORTSCAN_CLASSIC_IP_EVENTS[$ip]}"
        local g_cut="${_PORTSCAN_CLASSIC_EVIDENCE_CUTOFF:-}" g_now="${_PORTSCAN_CLASSIC_EVIDENCE_NOW:-}" gev g_ts g_rest g_port
        for gev in "${garr[@]}"; do
            g_ts="${gev%%,*}"; g_rest="${gev#*,}"; g_port="${g_rest%%,*}"
            [[ "$g_ts" =~ ^[0-9]+$ && "$g_port" =~ ^[0-9]+$ ]] || continue
            [[ "$g_cut" =~ ^[0-9]+$ ]] && (( g_ts < g_cut )) && continue
            [[ "$g_now" =~ ^[0-9]+$ ]] && (( g_ts > g_now )) && continue
            events+="${sep}{\"port\":${g_port},\"target\":\"${one_target}\",\"ts\":${g_ts}}"; sep=","
        done
    else
    for p in "${parr[@]}"; do
        [[ "$p" =~ ^[0-9]+$ ]] || continue
        local ts="${tarr[$i]:-0}"; [[ "$ts" =~ ^[0-9]+$ ]] || ts=0
        events+="${sep}{\"port\":${p},\"target\":\"${one_target}\",\"ts\":${ts}}"; sep=","
        i=$((i+1))
    done
    fi
    local ko_json; ko_json=$(echo "$known_open" | tr ' ' '\n' | grep -E '^[0-9]+$' | paste -sd, -)

    local req
    req=$(printf '{"ip":"%s","family":"%s","known_open_ports":[%s],"block_range":%s,"vertical_ports":%s,"horizontal_targets":%s,"strobe_ports":%s,"strobe_window_sec":10,"events":[%s]}' \
        "$ip" "$family" "${ko_json:-}" "${PORTSCAN_CLASSIC_BLOCK_RANGE:-0}" "${PORTSCAN_CLASSIC_VERTICAL_PORTS:-0}" \
        "${PORTSCAN_CLASSIC_HORIZONTAL_TARGETS:-0}" "${PORTSCAN_CLASSIC_STROBE_PORTS:-0}" "$events")

    local verdict; verdict=$(printf '%s' "$req" | "$core_bin" portscan-classify 2>/dev/null) || { echo ""; return 0; }
    local scan_type action kc uc
    scan_type=$(printf '%s' "$verdict" | grep -oE '"scan_type":"[^"]*"' | cut -d'"' -f4)
    action=$(printf '%s' "$verdict" | grep -oE '"action":"[^"]*"' | cut -d'"' -f4)
    kc=$(printf '%s' "$verdict" | grep -oE '"known_open_count":[0-9]+' | grep -oE '[0-9]+')
    uc=$(printf '%s' "$verdict" | grep -oE '"unexpected_count":[0-9]+' | grep -oE '[0-9]+')

    # Shadow line: old shell verdict (total-port-count heuristic) vs new Go verdict.
    local old_pc; old_pc=$(echo "$ports" | tr ' ' '\n' | grep -v '^$' | sort -u | wc -l)
    local old_v="none"
    [[ ${old_pc:-0} -ge ${PORTSCAN_CLASSIC_VERTICAL_PORTS:-99999} || ${old_pc:-0} -ge ${PORTSCAN_CLASSIC_STROBE_PORTS:-99999} ]] && old_v="ban-capable"
    _nftban_portscan_classic_log "INFO" "PORTSCAN_SHADOW old=${old_v} new=${scan_type:-none} known_open_count=${kc:-0} unexpected_count=${uc:-0} family=${family} src_ip=${ip} action=${action:-allow}"

    [[ "$action" == "ban" ]] && echo "$scan_type" || echo ""
}

# v1.233.1 EVENT-TIME WINDOWS
# Builds, from the IP's per-connection evidence, the candidate windows the
# classifier evaluates, into _PORTSCAN_CLASSIC_EVIDENCE_WINDOWS as
# "<kind> <distinct_ports> <distinct_targets>" entries:
#   W  every maximal window whose EVENT-time span <= PORTSCAN_CLASSIC_TIME_WINDOW
#      (block / vertical / horizontal / generic are evaluated per W window)
#   S  every maximal window whose EVENT-time span < 10 s (strobe; same literal
#      as the classifier's historical strobe rule and the Go request's
#      strobe_window_sec)
# Windows are anchored at each distinct event time over the events sorted by
# event time, so span = max - min of the events inside, never array order.
# Only eligible evidence participates: cutoff <= ts <= processing now.
_nftban_portscan_classic_evidence_windows() {
    local ip="$1"
    local window="${PORTSCAN_CLASSIC_TIME_WINDOW:-60}"
    local strobe_span=10
    local cutoff="${_PORTSCAN_CLASSIC_EVIDENCE_CUTOFF:-}" now_bound="${_PORTSCAN_CLASSIC_EVIDENCE_NOW:-}"
    _PORTSCAN_CLASSIC_EVIDENCE_WINDOWS=()
    [[ "$window" =~ ^[0-9]+$ ]] || return 1

    local -a ev_array=() fresh=()
    IFS=$' \t\n' read -ra ev_array <<< "${_PORTSCAN_CLASSIC_IP_EVENTS[$ip]:-}"
    local ev ev_ts
    for ev in "${ev_array[@]}"; do
        ev_ts="${ev%%,*}"
        [[ "$ev_ts" =~ ^[0-9]+$ ]] || continue
        [[ "$cutoff" =~ ^[0-9]+$ ]] && (( ev_ts < cutoff )) && continue
        [[ "$now_bound" =~ ^[0-9]+$ ]] && (( ev_ts > now_bound )) && continue
        fresh+=("$ev")
    done
    (( ${#fresh[@]} > 0 )) || return 0

    local sorted_out
    sorted_out=$(printf '%s\n' "${fresh[@]}" | sort -t, -k1,1n) || return 1
    local -a sorted=() ts_l=() port_l=() tgt_l=()
    mapfile -t sorted <<< "$sorted_out"
    local rest
    for ev in "${sorted[@]}"; do
        [[ -n "$ev" ]] || continue
        ts_l+=("${ev%%,*}"); rest="${ev#*,}"
        port_l+=("${rest%%,*}"); tgt_l+=("${rest#*,}")
    done

    local n=${#ts_l[@]} kind i j d p t c P T
    local -A seen=() pc=() tc=()
    for kind in W S; do
        pc=(); tc=()
        P=0; T=0; j=0
        for (( i = 0; i < n; i++ )); do
            while (( j < n )); do
                d=$(( ts_l[j] - ts_l[i] ))
                if [[ "$kind" == "W" ]]; then
                    (( d <= window )) || break
                else
                    (( d < strobe_span )) || break
                fi
                p="${port_l[j]}"; c="${pc[$p]:-0}"; pc[$p]=$(( c + 1 ))
                [[ "$c" == "0" ]] && P=$(( P + 1 ))
                t="${tgt_l[j]}"
                if [[ -n "$t" ]]; then
                    c="${tc[$t]:-0}"; tc[$t]=$(( c + 1 ))
                    [[ "$c" == "0" ]] && T=$(( T + 1 ))
                fi
                j=$(( j + 1 ))
            done
            # One window per distinct anchor time (the maximal one).
            if (( i == 0 )) || [[ "${ts_l[i]}" != "${ts_l[i-1]}" ]]; then
                if [[ -z "${seen["$kind $P $T"]:-}" ]]; then
                    seen["$kind $P $T"]=1
                    _PORTSCAN_CLASSIC_EVIDENCE_WINDOWS+=("$kind $P $T")
                fi
            fi
            # Slide: drop event i from the window.
            p="${port_l[i]}"; c="${pc[$p]:-0}"
            if (( c <= 1 )); then unset "pc[$p]"; P=$(( P - 1 )); else pc[$p]=$(( c - 1 )); fi
            t="${tgt_l[i]}"
            if [[ -n "$t" ]]; then
                c="${tc[$t]:-0}"
                if (( c <= 1 )); then unset "tc[$t]"; T=$(( T - 1 )); else tc[$t]=$(( c - 1 )); fi
            fi
        done
    done
    return 0
}

# Detect what type of scan an IP is performing
nftban_portscan_classic_detect_scan_type() {
    local ip="$1"

    # v1.204 PORTSCAN GO-CLASSIFIER mode gate (default shadow = safe, no behavior
    # change; 'go' enforces the typed known-open-aware verdict [the FP fix]; 'shell'
    # = legacy). Shadow/go both emit the old-vs-new shadow audit line.
    local classifier_mode="${PORTSCAN_CLASSIC_CLASSIFIER:-shadow}"
    local family="ipv4"; [[ "$ip" == *:* ]] && family="ipv6"
    if [[ "$classifier_mode" == "go" || "$classifier_mode" == "shadow" ]]; then
        local go_scan; go_scan=$(_nftban_portscan_classic_go_verdict "$ip" "$family")
        if [[ "$classifier_mode" == "go" ]]; then
            # Authoritative: the Go classifier owns the verdict (known-open excluded).
            [[ -n "$go_scan" ]] && { echo "$go_scan"; return 0; }
            return 1
        fi
        # shadow: comparison logged above; legacy shell logic below still enforces.
    fi

    local vertical_threshold="${PORTSCAN_CLASSIC_VERTICAL_PORTS}"
    local horizontal_threshold="${PORTSCAN_CLASSIC_HORIZONTAL_TARGETS}"
    local block_threshold="${PORTSCAN_CLASSIC_BLOCK_RANGE}"
    local strobe_ports="${PORTSCAN_CLASSIC_STROBE_PORTS}"
    local min_ports="${PORTSCAN_CLASSIC_MIN_PORTS}"

    # v1.233.1 EVENT-TIME: the thresholds are evaluated per EVENT-time window
    # (see _nftban_portscan_classic_evidence_windows) instead of over the whole
    # batch, so a class only fires when its port/target count falls within one
    # TIME_WINDOW span (strobe: within a span < 10 s) of real event time.
    local -a windows=()
    if declare -p _PORTSCAN_CLASSIC_IP_EVENTS &>/dev/null \
       && [[ -n "${_PORTSCAN_CLASSIC_IP_EVENTS[$ip]:-}" ]] \
       && declare -F _nftban_portscan_classic_evidence_windows >/dev/null; then
        _nftban_portscan_classic_evidence_windows "$ip" || return 1
        windows=("${_PORTSCAN_CLASSIC_EVIDENCE_WINDOWS[@]}")
    else
        # Aggregate-only view (no per-connection evidence recorded for this IP,
        # e.g. a caller that populated the aggregate arrays directly): the whole
        # set is one window, and the strobe span is max - min of its timestamps.
        local ports="${_PORTSCAN_CLASSIC_IP_PORTS[$ip]:-}"
        local targets="${_PORTSCAN_CLASSIC_IP_TARGETS[$ip]:-}"

        # Count unique ports
        local port_count
        port_count=$(echo "$ports" | tr ' ' '\n' | grep -v '^$' | sort -u | wc -l)

        # Count unique targets
        local target_count
        target_count=$(echo "$targets" | tr ' ' '\n' | grep -v '^$' | sort -u | wc -l)

        windows=("W ${port_count} ${target_count}")

        local timestamps="${_PORTSCAN_CLASSIC_IP_TIMESTAMPS[$ip]:-}"
        # Convert to array, filtering empty elements. v1.156 PR-D: timestamps
        # are space-joined, so split on whitespace EXPLICITLY — a bare read -ra
        # would collapse them into one element under a strict IFS=$'\n\t' caller.
        local -a ts_array
        IFS=$' \t\n' read -ra ts_array <<< "$timestamps"
        local ts_count=${#ts_array[@]}
        if [[ $ts_count -gt 1 ]]; then
            local ts_min="" ts_max="" one_ts
            for one_ts in "${ts_array[@]}"; do
                [[ "$one_ts" =~ ^[0-9]+$ ]] || continue
                if [[ -z "$ts_min" ]] || (( one_ts < ts_min )); then ts_min="$one_ts"; fi
                if [[ -z "$ts_max" ]] || (( one_ts > ts_max )); then ts_max="$one_ts"; fi
            done
            # Strobe span = max - min (never first/last array order).
            if [[ -n "$ts_min" ]] && (( ts_max - ts_min < 10 )); then
                windows+=("S ${port_count} ${target_count}")
            fi
        fi
    fi

    # Evaluate every window with the unchanged per-class rules and keep the
    # highest-precedence class (block > vertical > horizontal > strobe >
    # generic > generic-observe), i.e. the historical check order.
    local best="" best_rank=0 w kind wp wt cand rank
    for w in "${windows[@]}"; do
        IFS=' ' read -r kind wp wt <<< "$w"
        [[ "$wp" =~ ^[0-9]+$ && "$wt" =~ ^[0-9]+$ ]] || continue
        cand=""; rank=0
        if [[ "$kind" == "S" ]]; then
            # Check for strobe scan (rapid scanning of common ports): the S
            # window already guarantees an event-time span < 10 s.
            if [[ $wp -ge $strobe_ports ]]; then
                cand="strobe"; rank=3
            fi
        # Check for block scan (scanning port ranges)
        elif [[ $wp -ge $block_threshold ]]; then
            cand="block"; rank=6
        # Check for vertical scan (many ports on one target)
        elif [[ $wp -ge $vertical_threshold && $wt -le 1 ]]; then
            cand="vertical"; rank=5
        # Check for horizontal scan (same ports across many targets)
        elif [[ $wt -ge $horizontal_threshold && $wp -le 3 ]]; then
            cand="horizontal"; rank=4
        # Check minimum port threshold
        elif [[ $wp -ge $min_ports ]]; then
            # v1.149.0 false-ban hardening: the "generic" remainder here is non-rapid
            # (rapid low-port bursts were already caught by the strobe path above),
            # single-target (horizontal caught multi-target above), with MIN_PORTS..
            # (VERTICAL-1) distinct ports — the bursty/NAT/admin multi-service profile.
            # Require DIVERSITY corroboration before this auto-bans; otherwise downgrade
            # to log/alert only so a legitimate source is not banned on port-count alone.
            if _nftban_portscan_classic_generic_corroborated "$wp"; then
                cand="generic"; rank=2
            else
                cand="generic-observe"; rank=1
            fi
        fi
        if (( rank > best_rank )); then
            best="$cand"; best_rank=$rank
        fi
    done

    if [[ -n "$best" ]]; then
        echo "$best"
        return 0
    fi

    return 1
}

# v1.149.0 — corroboration gate for the "generic" classification (classic mode
# only; suricata mode bans on IDS-alert score and is left untouched). Returns 0
# (corroborated → may ban) when the distinct-port count reaches the corroboration
# floor (default: the vertical-scan threshold), else 1 (downgrade to log/alert).
# Corroboration is diversity-only by design: sensitive-port or event-volume
# corroboration would re-ban the admin/NAT case this hardening exists to prevent.
_nftban_portscan_classic_generic_corroborated() {
    local port_count="$1"
    # Disabled → restore pre-v1.149 behavior (generic bans at MIN_PORTS).
    [[ "${PORTSCAN_CLASSIC_GENERIC_CORROBORATE:-true}" != "true" ]] && return 0
    local floor="${PORTSCAN_CLASSIC_GENERIC_CORROBORATE_PORTS:-}"
    [[ -z "$floor" ]] && floor="${PORTSCAN_CLASSIC_VERTICAL_PORTS:-10}"
    [[ "$port_count" -ge "$floor" ]] && return 0
    return 1
}

# =============================================================================
# BLOCKING
# =============================================================================

# Handle detected portscan
nftban_portscan_classic_handle_detection() {
    local ip="$1"
    local scan_type="$2"

    local action="${PORTSCAN_CLASSIC_ACTION}"

    if [[ "${_PORTSCAN_CLASSIC_REPORT_ONLY:-false}" == true ]]; then
        if [[ "$scan_type" == "generic-observe" ]]; then
            echo "  Seen:  $ip, activity on several ports, below the limit for a ban"
        else
            echo "  Found: $ip, $scan_type scan"
        fi
        return 0
    fi

    # v1.149.0: an uncorroborated "generic" detection is observe-only — it is
    # logged/alerted but NEVER auto-banned, regardless of PORTSCAN_CLASSIC_ACTION.
    # This is the false-ban guard for bursty/NAT/admin multi-service traffic.
    if [[ "$scan_type" == "generic-observe" ]]; then
        _nftban_portscan_classic_log "INFO" "Observed uncorroborated generic activity from ${ip} (below diversity floor — NOT banned; set PORTSCAN_CLASSIC_GENERIC_CORROBORATE=false to restore legacy banning)"
        if [[ "$action" == "alert" || "$action" == "block_and_alert" ]]; then
            nftban_portscan_classic_send_alert "$ip" "generic-observe"
        fi
        return 0
    fi

    _nftban_portscan_classic_log "WARN" "Detected ${scan_type} scan from ${ip}"

    # v1.239 (BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN): a failed ban is RETURNED
    # (the caller counts it and goes on); block_and_alert still alerts.
    local rc=0
    case "$action" in
        block)
            nftban_portscan_classic_block_ip "$ip" "$scan_type" || rc=1
            ;;
        log)
            _nftban_portscan_classic_log "INFO" "Logged ${scan_type} scan from ${ip} (no block)"
            ;;
        alert)
            nftban_portscan_classic_send_alert "$ip" "$scan_type"
            ;;
        block_and_alert)
            nftban_portscan_classic_block_ip "$ip" "$scan_type" || rc=1
            nftban_portscan_classic_send_alert "$ip" "$scan_type"
            ;;
    esac

    return "$rc"
}

# Block an IP
# Uses IPC instead of direct nft calls (single-writer architecture)
nftban_portscan_classic_block_ip() {
    local ip="$1"
    local scan_type="$2"

    # Determine ban duration
    local duration
    case "$scan_type" in
        vertical)   duration="${PORTSCAN_CLASSIC_BAN_VERTICAL:-1800}" ;;
        horizontal) duration="${PORTSCAN_CLASSIC_BAN_HORIZONTAL:-3600}" ;;
        block)      duration="${PORTSCAN_CLASSIC_BAN_BLOCK:-7200}" ;;
        strobe)     duration="${PORTSCAN_CLASSIC_BAN_STROBE:-600}" ;;
        *)          duration="${PORTSCAN_CLASSIC_BAN_DEFAULT:-1800}" ;;
    esac

    # Progressive banning
    local ban_count=""
    if [[ "${PORTSCAN_CLASSIC_PROGRESSIVE_BAN:-true}" == "true" ]]; then
        ban_count="${_PORTSCAN_CLASSIC_IP_BAN_COUNT[$ip]:-0}"
        local multiplier="${PORTSCAN_CLASSIC_PROGRESSIVE_MULTIPLIER:-2}"
        local max_duration="${PORTSCAN_CLASSIC_PROGRESSIVE_MAX:-86400}"

        if [[ $ban_count -gt 0 ]]; then
            duration=$((duration * multiplier * ban_count))
            [[ $duration -gt $max_duration ]] && duration=$max_duration
        fi
    fi

    # v1.239 (BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN): the ban result is CHECKED.
    # A refused ban is logged (with the IPC error, which the daemon otherwise discards),
    # is not recorded as blocked or counted toward progressive banning, and returns 1
    # to the caller, which goes on with the remaining detections.
    local ban_err=""
    # Use nftban ban command if available (preferred - handles all logic)
    if type -t nftban_ban &>/dev/null; then
        if ! nftban_ban "$ip" \
            --timeout "$duration" \
            --reason "portscan:${scan_type}" \
            --source "portscan-classic"; then
            _nftban_portscan_classic_log "ERROR" "PORTSCAN_BAN_FAILED ip=${ip} type=${scan_type} via=nftban_ban; not recorded as blocked"
            return 1
        fi
    # Fall back to IPC directly (single-writer architecture)
    elif type -t nft_ipc_ban &>/dev/null; then
        if ! ban_err=$(nft_ipc_ban "$ip" "$duration" "portscan:${scan_type}" "portscan-classic" 2>&1); then
            _nftban_portscan_classic_log "ERROR" "PORTSCAN_BAN_FAILED ip=${ip} type=${scan_type} via=ipc error=${ban_err//$'\n'/ }; not recorded as blocked"
            return 1
        fi
    else
        _nftban_portscan_classic_log "ERROR" "PORTSCAN_BAN_FAILED ip=${ip} type=${scan_type}: no ban method available (IPC library not loaded)"
        return 1
    fi
    if [[ -n "$ban_count" ]]; then
        _PORTSCAN_CLASSIC_IP_BAN_COUNT["$ip"]=$((ban_count + 1))
    fi

    # Record block - use timestamp library if available. v1.241: the applied duration is
    # stored with it, so the entry stops suppressing detection when the ban expires.
    if declare -f nftban_timestamp_unix &>/dev/null; then
        _PORTSCAN_CLASSIC_IP_BLOCKED["$ip"]="$(nftban_timestamp_unix):${duration}"
    else
        _PORTSCAN_CLASSIC_IP_BLOCKED["$ip"]="$(date +%s):${duration}"
    fi
    # v1.239 (BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING): persist the ban
    # NOW, not only at the end of the cycle. The read position is committed after the
    # cycle, so an abort after this point replays the batch; the persisted BLOCKED
    # entry is what stops the replay from banning this address a second time.
    nftban_portscan_classic_save_state 2>/dev/null \
        || _nftban_portscan_classic_log "WARN" "state not saved after banning ${ip}; a replayed batch may ban it again"

    _nftban_portscan_classic_log "INFO" "Blocked ${ip} for ${duration}s (${scan_type} scan)"

    return 0
}

# Send alert notification
nftban_portscan_classic_send_alert() {
    local ip="$1"
    local scan_type="$2"

    # Check alert throttling (avoid alert storms for same IP/scan_type)
    # Throttle per IP to prevent flooding on repeated scans from same source
    local throttle_key="portscan_${scan_type}_${ip//[^a-zA-Z0-9]/_}"
    local throttle_seconds="${PORTSCAN_ALERT_THROTTLE_SECONDS:-3600}"

    if declare -f nftban_should_alert &>/dev/null; then
        if ! nftban_should_alert "$throttle_key" "$throttle_seconds"; then
            _nftban_portscan_classic_log "DEBUG" "Alert throttled for ${ip} (${scan_type})"
            return 0
        fi
    fi

    local ports="${_PORTSCAN_CLASSIC_IP_PORTS[$ip]:-unknown}"
    local port_count
    port_count=$(echo "$ports" | tr ' ' '\n' | grep -v '^$' | wc -l)

    local message="Portscan detected: ${scan_type} scan from ${ip} (${port_count} ports)"

    # Email notification via NFTBan unified mail mechanism
    # Per-module override: PORTSCAN_NOTIFY_EMAIL_TO, fallback: NFTBAN_MAIL_RECIPIENT
    if [[ "${PORTSCAN_NOTIFY_EMAIL:-false}" == "true" ]]; then
        local recipient="${PORTSCAN_NOTIFY_EMAIL_TO:-${NFTBAN_MAIL_RECIPIENT:-}}"
        if [[ -n "$recipient" ]]; then
            NFTBAN_MAIL_SUBJECT_OVERRIDE="NFTBan Port Scan Alert" nftban_mail_send "$message" "$recipient" 2>/dev/null || true
        fi
    fi

    # Webhook notification
    if [[ "${PORTSCAN_NOTIFY_WEBHOOK:-false}" == "true" && -n "${PORTSCAN_NOTIFY_WEBHOOK_URL:-}" ]]; then
        # The webhook URL can hold a secret: curl reads it on a pipe, not as an argument.
        declare -F nftban_curl_opt >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_secret.sh" || return 0
        curl -s -X POST -K <(nftban_curl_opt url "${PORTSCAN_NOTIFY_WEBHOOK_URL}") \
            -H "Content-Type: application/json" \
            -d "{\"type\":\"portscan\",\"ip\":\"${ip}\",\"scan_type\":\"${scan_type}\",\"ports\":${port_count}}" \
            2>/dev/null || true
    fi

    return 0
}

# =============================================================================
# WHITELIST
# =============================================================================

# Check if IP is whitelisted
nftban_portscan_classic_is_whitelisted() {
    local ip="$1"

    # Localhost
    if [[ "${PORTSCAN_WHITELIST_LOCALHOST:-true}" == "true" ]]; then
        case "$ip" in
            127.*|::1|0.0.0.0) return 0 ;;
        esac
    fi

    # Private networks
    if [[ "${PORTSCAN_WHITELIST_PRIVATE:-true}" == "true" ]]; then
        case "$ip" in
            10.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|192.168.*) return 0 ;;
            fc*|fd*) return 0 ;;  # IPv6 private
        esac
    fi

    # Central whitelist check (SINGLE SOURCE OF TRUTH)
    # Uses nft_schema.sh nftban_is_whitelisted() which checks:
    # 1. nftables whitelist sets (whitelist_ipv4/whitelist_ipv6)
    # 2. /etc/nftban/whitelist.d/*.conf files
    if declare -f nftban_is_whitelisted &>/dev/null; then
        nftban_is_whitelisted "$ip" && return 0
    fi

    return 1
}

# =============================================================================
# MODULE LIFECYCLE
# =============================================================================

# Enable classic portscan detection
nftban_portscan_classic_enable() {
    _nftban_portscan_classic_log "INFO" "Enabling classic portscan detection"

    # Load configuration
    nftban_portscan_classic_load_config

    # Initialize state
    nftban_portscan_classic_init_state

    # Create nftables chain and rules.
    # v1.233.1 (BUG-PORTSCAN-RECONCILE-COMMITS-GENERATION-ON-FAILED-APPLY): these
    # were bare calls, so a failed apply returned 0 and the reconcile root
    # COMMITTED a new plan generation for rules that were never projected.
    #   A CHILD FAILURE MAY NEVER BECOME PARENT SUCCESS.
    if ! nftban_portscan_classic_create_chain; then
        _nftban_portscan_classic_log "ERROR" "Classic enable FAILED: chain creation"
        return 1
    fi
    if ! nftban_portscan_classic_add_rules; then
        _nftban_portscan_classic_log "ERROR" "Classic enable FAILED: portscan rules were not applied"
        return 1
    fi
    if ! nftban_portscan_classic_add_jump; then
        _nftban_portscan_classic_log "ERROR" "Classic enable FAILED: portscan jump not established"
        return 1
    fi

    # Verify prefix is in live ruleset (prevents silent "no detections")
    _nftban_portscan_verify_prefix || {
        _nftban_portscan_classic_log "WARN" "Prefix verification failed - detection may not work"
    }

    _nftban_portscan_classic_log "INFO" "Classic portscan detection enabled"
    return 0
}

# Disable classic portscan detection
#
# v1.233.1: the rule-removal result is PROPAGATED. This returned 0 whatever
# remove_rules did, so a failed flush (IPC down, nft error) became a successful
# disable while the rules stayed live (lab3 witness ARM2, v1.233.0).
#   A CHILD FAILURE MAY NEVER BECOME PARENT SUCCESS.
nftban_portscan_classic_disable() {
    _nftban_portscan_classic_log "INFO" "Disabling classic portscan detection"

    # Save state before disabling. This persists detection COUNTERS (blocked /
    # ban-count history), not enforcement; the disable postcondition is the
    # kernel, which remove_rules owns. A failed save is reported, not fatal.
    if ! nftban_portscan_classic_save_state; then
        _nftban_portscan_classic_log "WARN" "detection state not saved before disable (counters only; enforcement unaffected)"
    fi

    # Remove rules
    if ! nftban_portscan_classic_remove_rules; then
        _nftban_portscan_classic_log "ERROR" "Classic portscan rule removal FAILED — module rules may still be active"
        return 1
    fi

    _nftban_portscan_classic_log "INFO" "Classic portscan detection disabled"
    return 0
}

# Process pending detections (called periodically)
nftban_portscan_classic_run() {
    # Process logs
    nftban_portscan_classic_process_logs

    # Cleanup old entries
    nftban_portscan_classic_cleanup_old_entries

    return 0
}

# =============================================================================
# STEALTH AGGREGATION (Runs every 15 min via maintenance timer)
# =============================================================================
# Catches low-and-slow scans that evade realtime detection.
# Uses scoring from nftban_portscan_suricata.sh patterns.

# Sensitive ports (higher weight in scoring)
# Sensitive ports - higher weight in scoring (can be overridden by config)
: "${PORTSCAN_SENSITIVE_PORTS:=22,23,25,53,80,110,111,135,139,143,389,443,445,465,512,513,514,587,631,873,902,1080,1433,1521,2049,2375,3306,3389,5000,5432,5601,5900,6379,8080,8443,9000,9200,9300,11211,27017}"

# _nftban_portscan_agg_score "<epoch:port> ..." -> "events unique_ports sensitive_hits span_hours score"
# v1.238.2: the existing scoring, computed from one event list so it can be applied to all in-window
# events and again to the events newer than the last ban. Formula unchanged.
_nftban_portscan_agg_score() {
    local list="$1" ev ep port first="" last="" n=0 sens=0 span=0 score=0
    local -A seen=()
    local -a agg_list_arr=()
    # The module runs under IFS=$'\n\t'; this list is space-separated (split per command, as at 1384).
    IFS=$' \t\n' read -ra agg_list_arr <<< "$list"
    for ev in "${agg_list_arr[@]}"; do
        ep=${ev%%:*}; port=${ev#*:}
        n=$((n + 1))
        [[ -z "$first" || $ep -lt $first ]] && first=$ep
        [[ -z "$last"  || $ep -gt $last  ]] && last=$ep
        [[ -n "$port" ]] && seen[$port]=1
    done
    for port in "${!seen[@]}"; do
        [[ ",$PORTSCAN_SENSITIVE_PORTS," == *",$port,"* ]] && sens=$((sens + 1))
    done
    [[ -n "$first" ]] && span=$(( (last - first) / 3600 ))
    score=$(( n + ${#seen[@]} * 3 / 10 + sens * 2 ))
    (( span >= 6 )) && score=$((score + 5))
    echo "$n ${#seen[@]} $sens $span $score"
}

# _nftban_portscan_agg_qualifies <score> <events> <unique> <score_min> <events_min> <unique_min>
_nftban_portscan_agg_qualifies() {
    [[ $1 -ge $4 && $2 -ge $5 && $3 -ge $6 ]]
}

# _nftban_portscan_agg_last_ban_epoch <ip> [window seconds] -> epoch of the most recent PortScan
# BANNED line for the address inside the window (default 86400, the aggregate's event window), or
# empty. Format (internal/banlog/banlog.go): DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID, local.
# v1.240 rotation (owner GO 2026-12-06): reads bans.log + every rotated copy that can hold the
# window (numbered or dated, plain or .gz; lib/nftban_banlog_history.sh, mtime bound). Only
# bans.log.1 was read, so on a dateext host (bans.log-YYYYMMDD) or after a second rotation in a
# day (bans.log.2.gz) a ban from before the rotation was not seen and the same evidence was
# acted on again. A ban older than the window changes nothing (every in-window event is newer),
# and the newest time wins, so a line found in two copies changes nothing either.
_nftban_portscan_agg_last_ban_epoch() {
    local ip="$1" win="${2:-86400}" live="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log" f d="" now
    local -a files=()
    [[ "$win" =~ ^[0-9]+$ ]] || win=86400
    now=$(date +%s)
    if declare -F nftban_banlog_window_files >/dev/null 2>&1; then
        mapfile -t files < <(nftban_banlog_window_files "$live" "$((now - win))")
    elif [[ -r "${live}.1" ]]; then
        files=("${live}.1")
    fi
    [[ -r "$live" ]] && files+=("$live")
    (( ${#files[@]} > 0 )) && [[ -n "${files[0]}" ]] || return 0
    d=$(for f in "${files[@]}"; do
            [[ -n "$f" ]] || continue
            case "$f" in
                *.gz) gzip -dc -- "$f" 2>/dev/null || true ;;
                *)    cat -- "$f" 2>/dev/null || true ;;
            esac
        done | awk -F'|' -v ip="$ip" '$4 == ip && $3 ~ /^portscan/ && $6 == "BANNED" && $1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ { s = $1 " " $2; if (s > d) d = s } END { print d }' 2>/dev/null)
    [[ -n "$d" ]] || return 0
    date -d "$d" +%s 2>/dev/null || true
}

# _nftban_portscan_agg_merge "<journal lines>" "<file lines>" -> merged records, one per line.
# A record is the text from "ts=" to the end of the line (the journal adds a
# syslog header before it). Per identical record: max(journal count, file count).
_nftban_portscan_agg_merge() {
    { printf '%s\n' "$1"; printf '\036\n'; printf '%s\n' "$2"; } | awk '
        $0 == "\036" { part = 2; next }
        {
            i = index($0, "ts="); if (i == 0) next
            r = substr($0, i); sub(/[ \t\r]+$/, "", r)
            if (part == 2) f[r]++; else j[r]++
            if (!(r in seen)) { seen[r] = 1; key[++n] = r }
        }
        END {
            for (k = 1; k <= n; k++) {
                r = key[k]; c = (j[r] > f[r]) ? j[r] : f[r]
                for (x = 0; x < c; x++) print r
            }
        }'
}

# _nftban_portscan_agg_count "<lines>" -> number of lines carrying a record (ts=).
_nftban_portscan_agg_count() {
    local n
    n=$(printf '%s\n' "$1" | grep -c 'ts=') || n=0
    printf '%s' "${n:-0}"
}

# _nftban_portscan_agg_ts_epoch "<ts>" -> sets _PS_AGG_EPOCH to the record's own time (epoch),
# or empty when it is unreadable. The one time reader of the aggregate (events and coverage).
_nftban_portscan_agg_ts_epoch() {
    local ts="$1"
    _PS_AGG_EPOCH=""
    [[ -n "$ts" ]] || return 0
    if declare -f nftban_timestamp_to_unix &>/dev/null; then
        _PS_AGG_EPOCH=$(nftban_timestamp_to_unix "$ts" 2>/dev/null) || _PS_AGG_EPOCH=""
    fi
    [[ "$_PS_AGG_EPOCH" =~ ^[1-9][0-9]*$ ]] || _PS_AGG_EPOCH=$(date -d "$ts" +%s 2>/dev/null) || _PS_AGG_EPOCH=""
    [[ "$_PS_AGG_EPOCH" =~ ^[0-9]+$ ]] || _PS_AGG_EPOCH=""
    return 0
}

# _nftban_portscan_agg_ts_epochs <ts>... -> sets the array _PS_AGG_EPOCHS, one entry per argument
# in order: the value _nftban_portscan_agg_ts_epoch gives for it (epoch, or empty when unreadable).
# v1.240 (PERF-PORTSCAN-AGGREGATE-PER-EVENT-WHITELIST-AND-DATE): ONE `date -f -` process for the
# whole batch instead of one `date -d` per event (14 s at the 10000-event cap). `date -f` prints
# nothing for an unreadable line, so a fixed marker line ("@0.5" -> "0 500000000") follows every
# record: a readable record prints "<epoch> 000000000" (records carry no fraction, ts=[0-9T:+-]+)
# before its marker, an unreadable one prints only the marker. Anything else (no date, a different
# shape) -> the per-record reader for every entry, so the result is never different, only slower.
_nftban_portscan_agg_ts_epochs() {
    _PS_AGG_EPOCHS=()
    (( $# > 0 )) || return 0
    local -a out=()
    local t e k=0 n ok=true mark="0 500000000"
    mapfile -t out < <(for t in "$@"; do
        [[ -n "$t" ]] && printf '%s\n' "$t"
        printf '@0.5\n'
    done | { date -f - '+%s %N' 2>/dev/null || true; })
    n=${#out[@]}
    for t in "$@"; do
        e=""
        if [[ -n "$t" ]] && (( k < n )) && [[ "${out[k]}" != "$mark" ]]; then
            if [[ "${out[k]}" =~ ^(-?[0-9]+)\ 0{9}$ ]]; then e="${BASH_REMATCH[1]}"; else ok=false; break; fi
            k=$((k + 1))
        fi
        if (( k < n )) && [[ "${out[k]}" == "$mark" ]]; then k=$((k + 1)); else ok=false; break; fi
        [[ "$e" =~ ^[0-9]+$ ]] || e=""
        _PS_AGG_EPOCHS+=("$e")
    done
    (( k == n )) || ok=false
    [[ "$ok" == "true" ]] && return 0
    _PS_AGG_EPOCHS=()
    for t in "$@"; do
        _nftban_portscan_agg_ts_epoch "$t"
        _PS_AGG_EPOCHS+=("$_PS_AGG_EPOCH")
    done
    return 0
}

# _nftban_portscan_agg_first_epoch "<lines>" -> sets _PS_AGG_EPOCH to the time of the first
# line whose record time is readable (sources are read oldest first), or empty.
_nftban_portscan_agg_first_epoch() {
    local line
    _PS_AGG_EPOCH=""
    while IFS= read -r line; do
        [[ "$line" =~ ts=([0-9T:+-]+) ]] || continue
        _nftban_portscan_agg_ts_epoch "${BASH_REMATCH[1]}"
        [[ -n "$_PS_AGG_EPOCH" ]] && return 0
    done <<< "$1"
    return 0
}

# _nftban_portscan_agg_fmt <epoch> [<same-day-epoch>] -> local "YYYY-MM-DD HH:MM", or only
# "HH:MM" when the second epoch is on the same local day.
_nftban_portscan_agg_fmt() {
    if [[ -n "${2:-}" && "$(date -d "@$1" +%F)" == "$(date -d "@$2" +%F)" ]]; then
        date -d "@$1" +%H:%M
    else
        date -d "@$1" '+%Y-%m-%d %H:%M'
    fi
}

# Aggregation function - called by maintenance.sh every 15 min
# v1.239 (BUG-PORTSCAN-AGGREGATE-24H-WINDOW-CAPPED-AT-10000-LINES): each source is still capped
# at the last 10000 lines (cap and ban gate unchanged). On a busy host that is about an hour, not
# 24 h, so every run now logs the interval it really covered ("aggregate coverage: ..."), and
# `--json` prints it on stdout: requested_since, covered_from, covered_to, capped, events_observed,
# events_24h (null when the 24 h window was not fully read).
nftban_portscan_aggregate() {
    local since="${1:---since 24h}"
    local do_ban=false
    [[ "$*" == *"--ban"* ]] && do_ban=true
    local json_out=false
    [[ "$*" == *"--json"* ]] && json_out=true
    local agg_cap=10000

    _nftban_portscan_classic_log "INFO" "Starting stealth aggregation (since=$since, ban=$do_ban)"

    # Load config
    nftban_portscan_classic_load_config 2>/dev/null || true

    # Thresholds for stealth detection (higher than realtime = 99% certainty)
    local min_events="${PORTSCAN_AGG_MIN_EVENTS:-8}"
    local min_unique_ports="${PORTSCAN_AGG_MIN_UNIQUE_PORTS:-20}"
    local score_threshold="${PORTSCAN_AGG_SCORE_THRESHOLD:-25}"

    # Read events from journald (preferred) or file.
    # v1.82: Added tail -10000 cap on journalctl output to prevent timeout
    # on high-volume hosts (monitor: 1.4M+ journal entries caused SIGTERM).
    # v1.239 (BUG-PORTSCAN-AGGREGATE-JOURNAL-FIRST-IGNORES-FILE-WHEN-PARTIAL): BOTH
    # sources are read and merged. The file was used only when the journal answer was
    # EMPTY, so a partly filled journal (EL enforcing denies the daemon's logger, CLI
    # runs still log) hid the daemon's file records. Every event is written to both
    # when both work, so the merge takes, per identical record, the HIGHER of its two
    # counts: overlap is not counted twice, and distinct packets that produce identical
    # records (1 s resolution, no source port) are not collapsed.
    # v1.239: one line beyond the cap is read only to know whether the cap cut the source; that
    # line is dropped, so the same last 10000 lines are processed as before.
    local events="" j_events="" f_events="" j_cut=false f_cut=false
    if command -v journalctl &>/dev/null; then
        # v1.242: only records that root wrote (nftband and the maintenance unit); journald sets _UID.
        j_events=$(journalctl -t nftban-portscan-event _UID=0 --since "24 hours ago" --no-pager 2>/dev/null | { grep "src=" || true; } | { tail -n $((agg_cap + 1)) || true; })
    fi
    if [[ -f "${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-events.log" ]]; then
        f_events=$({ tail -n $((agg_cap + 1)) "${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-events.log" 2>/dev/null || true; })
    fi
    if [[ -n "$j_events" ]] && (( $(printf '%s\n' "$j_events" | wc -l) > agg_cap )); then
        j_cut=true; j_events=${j_events#*$'\n'}
    fi
    if [[ -n "$f_events" ]] && (( $(printf '%s\n' "$f_events" | wc -l) > agg_cap )); then
        f_cut=true; f_events=${f_events#*$'\n'}
    fi
    events=$(_nftban_portscan_agg_merge "$j_events" "$f_events")
    _nftban_portscan_classic_log "INFO" "aggregate input: journal=$(_nftban_portscan_agg_count "$j_events") file=$(_nftban_portscan_agg_count "$f_events") merged=$(_nftban_portscan_agg_count "$events")"

    [[ -z "$events" ]] && _nftban_portscan_classic_log "INFO" "No events to aggregate"

    # v1.238.2 (owner 2026-11-28; BUG-PORTSCAN-AGGREGATE-24H-RESCAN-RE-BANS-EVERY-CYCLE-AND-FALLBACK-UNWINDOWED).
    # MEASURED on EL10 enforcing: this 15-min aggregate re-banned two addresses from file records
    # two days old at every run, and an operator `nftban unban` did not hold. The journal source
    # was windowed (--since 24h), the FILE source (always used on EL enforcing, where the event
    # logger is denied) was not, and an unreadable time counted as "now".
    # Rules now, for BOTH sources:
    #   - an event counts only if its OWN time is readable and inside [now-24h, now+5min];
    #     an unreadable time is skipped (never "now");
    #   - evidence already acted on does not act again: for an address that qualifies, only events
    #     NEWER than its most recent PortScan ban in bans.log (the operator-visible ledger) are
    #     scored again. So an identical input does not re-ban, an operator unban holds (the ban
    #     line still predates the evidence), and fresh evidence after the unban acts again.
    declare -A ip_evts
    local now_epoch cutoff_epoch skipped_old=0 skipped_bad=0
    now_epoch=$(date +%s)
    cutoff_epoch=$(( now_epoch - 86400 ))

    # v1.239: the interval this run really covered. A source cut by the cap covers only from its
    # first record read; when that record is older than the 24 h start, the window was read in full.
    local capped=false cov_from="$cutoff_epoch" cov_to="" seen_last="" observed=0 src_cut
    for src_cut in "j:$j_cut" "f:$f_cut"; do
        [[ "${src_cut#*:}" == "true" ]] || continue
        if [[ "${src_cut%%:*}" == "j" ]]; then
            _nftban_portscan_agg_first_epoch "$j_events"
        else
            _nftban_portscan_agg_first_epoch "$f_events"
        fi
        if [[ -z "$_PS_AGG_EPOCH" ]]; then
            capped=true; cov_from=""
        elif (( _PS_AGG_EPOCH > cutoff_epoch )); then
            capped=true
            [[ -n "$cov_from" ]] && (( _PS_AGG_EPOCH > cov_from )) && cov_from="$_PS_AGG_EPOCH"
        fi
    done

    # v1.240 (PERF-PORTSCAN-AGGREGATE-PER-EVENT-WHITELIST-AND-DATE): pass 1 parses and applies the
    # whitelist; pass 2 converts every kept event's time in ONE date process and scores as before.
    # The whitelist verdict is read once per distinct address and kept for THIS run only (the list
    # can change between runs; no cache outlives the call): 32.7 s -> 0.6 s at the 10000-event cap.
    # A failed read still counts as "not whitelisted", now for every event of that address in the
    # run instead of only that event.
    local -A wl_seen=()
    local -a k_src=() k_dpt=() k_ts=()
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue

        local src="" dpt="" ts=""
        # Parse key=value format
        # v1.240: events written before the intake fix hold expanded IPv6; one key per address.
        if [[ "$line" =~ src=([0-9a-fA-F.:]+) ]]; then
            src="${BASH_REMATCH[1]}"
            [[ "$src" == *:* ]] && { _nftban_portscan_classic_canon_ip "$src"; src="$_PSC_CANON_IP"; }
        fi
        if [[ "$line" =~ dpt=([0-9]+) ]]; then dpt="${BASH_REMATCH[1]}"; fi
        if [[ "$line" =~ ts=([0-9T:+-]+) ]]; then ts="${BASH_REMATCH[1]}"; fi

        [[ -z "$src" ]] && continue

        # Skip whitelisted IPs (HARD GATE - no state accumulation)
        if [[ -z "${wl_seen[$src]:-}" ]]; then
            if nftban_portscan_classic_is_whitelisted "$src"; then wl_seen[$src]=yes; else wl_seen[$src]=no; fi
        fi
        [[ "${wl_seen[$src]}" == "yes" ]] && continue

        k_src+=("$src"); k_dpt+=("$dpt"); k_ts+=("$ts")
    done <<< "$events"

    _nftban_portscan_agg_ts_epochs ${k_ts[@]+"${k_ts[@]}"}
    local ki
    for (( ki = 0; ki < ${#k_src[@]}; ki++ )); do
        local src="${k_src[ki]}" dpt="${k_dpt[ki]}"

        # The event's own time; unreadable = skipped, never "now".
        local ts_epoch="${_PS_AGG_EPOCHS[ki]:-}"
        if [[ ! "$ts_epoch" =~ ^[0-9]+$ ]]; then skipped_bad=$((skipped_bad + 1)); continue; fi
        if (( ts_epoch < cutoff_epoch || ts_epoch > now_epoch + 300 )); then skipped_old=$((skipped_old + 1)); continue; fi
        # v1.239: the reported count covers only the reported interval. Scoring is unchanged:
        # every in-window event is still scored, as before.
        if [[ "$capped" != "true" ]]; then
            observed=$((observed + 1))
        elif [[ -n "$cov_from" ]] && (( ts_epoch >= cov_from )); then
            observed=$((observed + 1))
        fi
        if [[ -z "$seen_last" ]] || (( ts_epoch > seen_last )); then seen_last="$ts_epoch"; fi
        ip_evts[$src]="${ip_evts[$src]:-} ${ts_epoch}:${dpt}"
    done
    (( skipped_old + skipped_bad > 0 )) && \
        _nftban_portscan_classic_log "INFO" "aggregate: skipped ${skipped_old} event(s) outside the 24 h window and ${skipped_bad} with an unreadable time"

    local banned=0 detected=0 acted_skip=0

    # Analyze each IP
    for src in "${!ip_evts[@]}"; do
        # Score the in-window events (scoring unchanged: +1/event, +0.3/unique port,
        # +2/sensitive port, +3 and +2 for a span of 6 h or more).
        local event_count unique_ports sensitive_hits span_hours score
        IFS=$' \t\n' read -r event_count unique_ports sensitive_hits span_hours score \
            < <(_nftban_portscan_agg_score "${ip_evts[$src]}")
        _nftban_portscan_agg_qualifies "$score" "$event_count" "$unique_ports" \
            "$score_threshold" "$min_events" "$min_unique_ports" || continue

        # Evidence already acted on does not act again: re-score only the events newer than this
        # address's most recent PortScan ban (bans.log). No ban yet -> all events are new.
        local last_ban agg_new_evts="" ev
        last_ban=$(_nftban_portscan_agg_last_ban_epoch "$src")
        if [[ "$last_ban" =~ ^[0-9]+$ ]]; then
            local -a agg_src_arr=()
            IFS=$' \t\n' read -ra agg_src_arr <<< "${ip_evts[$src]}"
            for ev in "${agg_src_arr[@]}"; do
                (( ${ev%%:*} > last_ban )) && agg_new_evts+=" $ev"
            done
            IFS=$' \t\n' read -r event_count unique_ports sensitive_hits span_hours score \
                < <(_nftban_portscan_agg_score "$agg_new_evts")
            if ! _nftban_portscan_agg_qualifies "$score" "$event_count" "$unique_ports" \
                    "$score_threshold" "$min_events" "$min_unique_ports"; then
                acted_skip=$((acted_skip + 1))
                continue
            fi
        fi

        {

            # v1.19.20 FIX
            ((detected++)) || true

            local reason="stealth_scan: events=$event_count unique=$unique_ports sensitive=$sensitive_hits span=${span_hours}h score=$score"
            _nftban_portscan_classic_log "WARN" "Stealth scan detected: $src - $reason"

            if [[ "$do_ban" == "true" ]]; then
                # Ban with detailed reason
                local duration="${PORTSCAN_AGG_BAN_DURATION:-3600}"

                if type -t nftban_ban &>/dev/null; then
                    # v1.19.20 FIX. v1.239 (BUG-PORTSCAN-CYCLE-STOPS-AFTER-A-FAILED-BAN):
                    # a refused ban is logged, not silently uncounted.
                    if nftban_ban "$src" \
                        --timeout "$duration" \
                        --reason "portscan:stealth:$reason" \
                        --source "portscan-aggregate" 2>/dev/null; then
                        ((banned++)) || true
                    else
                        _nftban_portscan_classic_log "ERROR" "PORTSCAN_BAN_FAILED ip=$src type=stealth via=nftban_ban"
                    fi
                elif type -t nft_ipc_ban &>/dev/null; then
                    local ipc_result
                    if ipc_result=$(nft_ipc_ban "$src" "$duration" "portscan:stealth" "portscan-aggregate" 2>&1); then
                        # v1.19.20 FIX
                        ((banned++)) || true
                    else
                        _nftban_portscan_classic_log "ERROR" "IPC ban failed for $src: $ipc_result"
                    fi
                fi
            fi
        }
    done

    _nftban_portscan_classic_log "INFO" "Aggregation complete: detected=$detected banned=$banned already_acted=$acted_skip"

    # v1.239: report the interval really covered. Complete window: the count is the 24 h total
    # (no events = 0). Capped: the count observed in the covered interval; the 24 h total is unknown.
    local cov_text j_from="null" j_to j_24h
    if [[ "$capped" == "true" ]]; then
        cov_to="${seen_last:-$now_epoch}"
        if [[ -n "$cov_from" ]]; then
            cov_text="covered $(_nftban_portscan_agg_fmt "$cov_from") to $(_nftban_portscan_agg_fmt "$cov_to" "$cov_from") ($(( (cov_to - cov_from) / 60 )) min of the requested 24 h; capped at ${agg_cap} lines)"
            j_from="\"$(date -u -d "@$cov_from" +%Y-%m-%dT%H:%M:%SZ)\""
        else
            cov_text="covered an unknown part of the requested 24 h (capped at ${agg_cap} lines; first record time unreadable)"
        fi
        cov_text+="; events seen=${observed}; 24 h total=unavailable"
        j_24h="null"
    else
        cov_to="$now_epoch"
        cov_text="covered the full 24 h ($(_nftban_portscan_agg_fmt "$cov_from") to $(_nftban_portscan_agg_fmt "$cov_to" "$cov_from")); events in 24 h=${observed}"
        j_from="\"$(date -u -d "@$cov_from" +%Y-%m-%dT%H:%M:%SZ)\""
        j_24h="$observed"
    fi
    j_to=$(date -u -d "@$cov_to" +%Y-%m-%dT%H:%M:%SZ)
    _nftban_portscan_classic_log "INFO" "aggregate coverage: ${cov_text}"
    if [[ "$json_out" == "true" ]]; then
        printf '{"requested_since":"%s","covered_from":%s,"covered_to":"%s","capped":%s,"cap_lines":%s,"events_observed":%s,"events_24h":%s,"detected":%s,"banned":%s}\n' \
            "$(date -u -d "@$cutoff_epoch" +%Y-%m-%dT%H:%M:%SZ)" "$j_from" "$j_to" "$capped" "$agg_cap" \
            "$observed" "$j_24h" "$detected" "$banned"
    fi
    return 0
}

# Export aggregation function
export -f nftban_portscan_aggregate

# =============================================================================
# END OF CLASSIC MODE IMPLEMENTATION
# =============================================================================
