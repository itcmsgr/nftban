#!/usr/bin/env bash
# =============================================================================
# NFTBan - Portscan Protection Suricata Mode
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_portscan_suricata"
# meta:type="module"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-10-26"
# meta:description="Suricata IDS-based portscan detection via EVE JSON alerts"
# meta:input="Suricata EVE JSON alerts"
# meta:output="Ban actions for detected port scanners"
# meta:depends="nft_ipc.sh, suricata"
# meta:inventory.files="/var/lib/nftban/portscan-suricata-state.db"
# meta:inventory.binaries="nft, suricata"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/portscan/suricata.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================
# shellcheck disable=SC1083  # Braces in nftables syntax are literal, not bash
# =============================================================================

set -Eeuo pipefail
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/log_append.sh" || true

# Prevent double sourcing
[[ -n "${_NFTBAN_PORTSCAN_SURICATA_LOADED:-}" ]] && return 0
declare -g _NFTBAN_PORTSCAN_SURICATA_LOADED=1

# =============================================================================
# LOAD IPC AND SHARED LIBRARIES
# =============================================================================

: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_file_utils.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nftban_service_control.sh" 2>/dev/null || true

# =============================================================================
# CONFIGURATION LOADING
# =============================================================================

# Load suricata mode configuration
nftban_portscan_suricata_load_config() {
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/portscan/suricata.conf"
    local local_config="${config_file%.conf}.conf.local"

    # Load base config
    if [[ -f "$config_file" ]]; then
        # shellcheck source=/dev/null
        source "$config_file" || true
    else
        _nftban_portscan_suricata_log "WARN" "Config not found: $config_file"
    fi

    # Load local overrides
    if [[ -f "$local_config" ]]; then
        # shellcheck source=/dev/null
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "$local_config"
    fi

    # Set defaults
    : "${PORTSCAN_SURICATA_EVE_FILE:=${NFTBAN_LOG_DIR:-/var/log/nftban}/suricata/eve-alerts.json}"
    : "${PORTSCAN_SURICATA_SIG_PATTERNS:=[Pp]ort[Ss]can|[Pp]ort [Ss]weep|SCAN|Nmap|masscan}"
    : "${PORTSCAN_SURICATA_THRESHOLD_OBSERVE:=0.25}"
    : "${PORTSCAN_SURICATA_THRESHOLD_BLOCK_SHORT:=0.45}"
    : "${PORTSCAN_SURICATA_THRESHOLD_BLOCK_LONG:=0.65}"
    : "${PORTSCAN_SURICATA_THRESHOLD_BLOCK_PERMANENT:=0.85}"
    : "${PORTSCAN_SURICATA_BAN_DURATION_SHORT:=900}"
    : "${PORTSCAN_SURICATA_BAN_DURATION_LONG:=3600}"
    : "${PORTSCAN_SURICATA_BAN_DURATION_PERMANENT:=86400}"
    : "${PORTSCAN_SURICATA_ALERT_WINDOW:=300}"
    : "${PORTSCAN_SURICATA_SCORE_DECAY:=1800}"
    : "${PORTSCAN_SURICATA_MAX_TRACKED_IPS:=10000}"
    : "${PORTSCAN_SURICATA_BATCH_SIZE:=100}"
    : "${PORTSCAN_SURICATA_STATE_FILE:=/var/lib/nftban/portscan-suricata-state.db}"

    return 0
}

# =============================================================================
# LOGGING
# =============================================================================

# Log file for portscan suricata mode
# Default log file (can be overridden by config)
: "${PORTSCAN_SURICATA_LOG_FILE:=${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-suricata.log}"

_nftban_portscan_suricata_log() {
    local level="$1"
    local message="$2"
    local log_file="${PORTSCAN_SURICATA_LOG_FILE:-${NFTBAN_LOG_DIR:-/var/log/nftban}/portscan-suricata.log}"

    nftban_make_dir "$(dirname "$log_file")" || true

    # Use library timestamp if available, fallback to date
    local timestamp
    if type -t nftban_timestamp_log &>/dev/null; then
        timestamp=$(nftban_timestamp_log)
    else
        timestamp="[$(date '+%Y-%m-%d %H:%M:%S')]"
    fi

    nftban_log_line "$log_file" "${timestamp} [SURICATA] [$level] $message" || true
}

# =============================================================================
# SURICATA AVAILABILITY DETECTION
# =============================================================================

# Check if Suricata binary exists
# v1.238.2 (owner 2026-11-28, RC row 7): EPEL installs /usr/sbin/suricata, while the shipped
# PORTSCAN_SURICATA_BINARY is /usr/bin/suricata and nothing searched further. `auto` then
# resolved to classic with Suricata running (basis auto_suricata_unavailable, EL9 enforcing).
#   - PORTSCAN_SURICATA_BINARY set to any OTHER path = an explicit operator choice: only that
#     path counts, no search (its meaning is preserved).
#   - unset or the shipped default /usr/bin/suricata: that path first, then `command -v suricata`
#     in the caller's PATH (nftband's unit has no PATH override, so systemd's default PATH with
#     /usr/sbin applies to the daemon's cycles).
#     Limitation: an operator who explicitly writes the default value cannot be told apart from it.
# The chosen executable is kept in _PORTSCAN_SURICATA_BINARY_SELECTED (with its source) for the
# enable log line; nothing else reads it.
# v1.239.1 O3: the rule itself now lives in lib/suricata_binary.sh, shared by every
# shell reader and mirrored by the daemon; /usr/sbin/suricata is checked before the PATH search.
nftban_portscan_suricata_binary_exists() {
    local binary="${PORTSCAN_SURICATA_BINARY:-/usr/bin/suricata}" found=""
    _PORTSCAN_SURICATA_BINARY_SELECTED=""
    declare -F nftban_suricata_binary >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/suricata_binary.sh" 2>/dev/null || true
    declare -F nftban_suricata_binary >/dev/null 2>&1 || return 1
    found=$(nftban_suricata_binary "$binary") || return 1
    if [[ "$binary" != "/usr/bin/suricata" ]]; then
        _PORTSCAN_SURICATA_BINARY_SELECTED="$found (configured)"
    elif nftban_suricata_binary_is_candidate "$found"; then
        _PORTSCAN_SURICATA_BINARY_SELECTED="$found (default)"
    else
        _PORTSCAN_SURICATA_BINARY_SELECTED="$found (PATH)"
    fi
    return 0
}

# Check if Suricata service is running
nftban_portscan_suricata_service_running() {
    local service_name="${PORTSCAN_SURICATA_SERVICE_NAME:-suricata}"

    # Use library function if available
    if type -t nftban_service_is_active &>/dev/null; then
        if nftban_service_is_active "$service_name"; then
            return 0
        fi
    else
        # Fallback: Try systemctl first
        if command -v systemctl &>/dev/null; then
            if systemctl is-active --quiet "$service_name" 2>/dev/null; then
                return 0
            fi
        fi
    fi

    # Fall back to pgrep
    # v1.236: Suricata 7+ names its main thread "Suricata-Main", so `pgrep -x suricata` never
    # matched; match the binary in the command line instead.
    if pgrep -f '(^|/)suricata( |$)' &>/dev/null; then
        return 0
    fi

    return 1
}

# Check if EVE JSON file is active (being written to)
nftban_portscan_suricata_eve_active() {
    # ⛔ MISSING REQUIRED CONFIG IS AN EXPLICIT ANSWER, NOT A PROCESS DEATH.
    # This dereferenced PORTSCAN_SURICATA_EVE_FILE with no default at the point of use.
    # The canonical default is applied by nftban_portscan_suricata_load_config; a caller
    # that reaches this predicate without having loaded the config therefore terminated
    # the whole shell under `set -u`, while the DDoS twin degraded cleanly to false --
    # the same caller mistake crashing one module and returning a clean answer in the
    # other. Same class as the v1.229.8 maintenance defect.
    #   AN UNSET REQUIRED VALUE MUST YIELD AN EXPLICIT BOUNDED RESULT.
    # It is NOT silently defaulted here: inventing the path would make this a second
    # config authority beside load_config and would hide the caller's mistake.
    #   UNSET REQUIRED CONFIG != EMPTY/DEFAULT VALUE
    local eve_file="${PORTSCAN_SURICATA_EVE_FILE:-}"
    local freshness_threshold="${PORTSCAN_EVE_FRESHNESS_THRESHOLD:-60}"

    if [[ -z "$eve_file" ]]; then
        if type -t nftban_portscan_suricata_log &>/dev/null; then
            nftban_portscan_suricata_log "ERROR" "PORTSCAN_SURICATA_EVE_FILE is not established — call nftban_portscan_suricata_load_config first; reporting Suricata UNAVAILABLE rather than guessing a path"
        fi
        return 1
    fi

    [[ -f "$eve_file" ]] || return 1

    # Use library function if available
    if type -t nftban_file_is_fresh &>/dev/null; then
        nftban_file_is_fresh "$eve_file" "$freshness_threshold"
        return $?
    fi

    # Fallback: manual check (use -L to follow symlinks)
    local file_mtime
    file_mtime=$(stat -L -c %Y "$eve_file" 2>/dev/null || stat -L -f %m "$eve_file" 2>/dev/null) || return 1

    local current_time
    current_time=$(date +%s)

    local age
    age=$((current_time - file_mtime))

    [[ $age -le $freshness_threshold ]]
}

# v1.238.2 (owner 2026-11-28, RC row 11): readiness for an EXPLICIT PortScan suricata mode.
# The binary is present and the service is running. EVE freshness is NOT part of it: the alert
# file changes only when an alert is written, so on a quiet host it is "stale" while Suricata
# works. Freshness stays a criterion for `auto` (nftban_portscan_suricata_is_available).
# ONE definition, used by the plan resolver (module_authority.sh) and by enable below, so the
# plan never says suricata while enable would refuse it (row 11: enable refused AFTER the classic
# projection was removed, and neither detector ran).
nftban_portscan_suricata_ready() {
    nftban_portscan_suricata_binary_exists && nftban_portscan_suricata_service_running
}

# Combined availability check
nftban_portscan_suricata_is_available() {
    local check_binary="${PORTSCAN_AUTO_CHECK_BINARY:-true}"
    local check_service="${PORTSCAN_AUTO_CHECK_SERVICE:-true}"
    local check_eve="${PORTSCAN_AUTO_CHECK_EVE_FILE:-true}"

    # Check binary
    if [[ "$check_binary" == "true" ]]; then
        if ! nftban_portscan_suricata_binary_exists; then
            return 1
        fi
    fi

    # Check service
    if [[ "$check_service" == "true" ]]; then
        if ! nftban_portscan_suricata_service_running; then
            return 1
        fi
    fi

    # Check EVE file
    if [[ "$check_eve" == "true" ]]; then
        if ! nftban_portscan_suricata_eve_active; then
            return 1
        fi
    fi

    return 0
}

# =============================================================================
# STATE TRACKING
# =============================================================================

# In-memory tracking
declare -gA _PORTSCAN_SURICATA_IP_SCORES       # IP -> current score
declare -gA _PORTSCAN_SURICATA_IP_ALERTS       # IP -> alert count
declare -gA _PORTSCAN_SURICATA_IP_FIRST_SEEN   # IP -> first seen timestamp
declare -gA _PORTSCAN_SURICATA_IP_LAST_SEEN    # IP -> last seen timestamp
declare -gA _PORTSCAN_SURICATA_IP_SCAN_TYPES   # IP -> scan types seen
declare -gA _PORTSCAN_SURICATA_IP_BLOCKED      # IP -> blocked timestamp
declare -g  _PORTSCAN_SURICATA_EVE_OFFSET=0    # EVE file read offset (bytes of COMPLETE lines handled)
# v1.238.2: 1 once the offset comes from a v1.238.2+ state file (EVE_READER|0|v2). Before v1.238.2
# the offset was never saved by the daemon cycle, so an older value is not a position anyone can trust.
declare -g  _PORTSCAN_SURICATA_EVE_READER_V2=0

# Initialize state
nftban_portscan_suricata_init_state() {
    _PORTSCAN_SURICATA_IP_SCORES=()
    _PORTSCAN_SURICATA_IP_ALERTS=()
    _PORTSCAN_SURICATA_IP_FIRST_SEEN=()
    _PORTSCAN_SURICATA_IP_LAST_SEEN=()
    _PORTSCAN_SURICATA_IP_SCAN_TYPES=()
    _PORTSCAN_SURICATA_IP_BLOCKED=()
    _PORTSCAN_SURICATA_EVE_OFFSET=0
    _PORTSCAN_SURICATA_EVE_READER_V2=0

    # Load persistent state
    if [[ -f "${PORTSCAN_SURICATA_STATE_FILE}" ]]; then
        nftban_portscan_suricata_load_state
    fi

    return 0
}

# Save state to disk
# nftban_portscan_suricata_save_state [--position-only]
# v1.238.2: returns the real result of the write (it returned 0 even when nothing was written).
# --position-only (the daemon cycle) writes the EVE read position and nothing else: the in-memory
# BLOCKED map is never pruned by cleanup, so persisting it every cycle would make an address banned
# once be ignored for good after its ban expired. The full form (disable) is unchanged apart from
# the reader marker.
nftban_portscan_suricata_save_state() {
    local state_file="${PORTSCAN_SURICATA_STATE_FILE}"
    local state_dir position_only=false
    [[ "${1:-}" == "--position-only" ]] && position_only=true
    state_dir=$(dirname "$state_file")

    mkdir -p "$state_dir" 2>/dev/null || true

    if [[ "$position_only" == true ]]; then
        { printf '# NFTBan Portscan Suricata State (EVE read position)\n# Format: TYPE|IP|DATA\nEVE_READER|0|v2\nEVE_OFFSET|0|%s\n' \
              "${_PORTSCAN_SURICATA_EVE_OFFSET}" > "${state_file}.tmp" \
          && mv -f "${state_file}.tmp" "${state_file}"; } 2>/dev/null
        return $?
    fi

    # Use library timestamp if available
    local state_timestamp
    if type -t nftban_timestamp &>/dev/null; then
        state_timestamp=$(nftban_timestamp)
    else
        state_timestamp=$(date -Iseconds)
    fi

    {
        echo "# NFTBan Portscan Suricata State - ${state_timestamp}"
        echo "# Format: TYPE|IP|DATA"
        [[ "${_PORTSCAN_SURICATA_EVE_READER_V2:-0}" == 1 ]] && echo "EVE_READER|0|v2"
        echo "EVE_OFFSET|0|${_PORTSCAN_SURICATA_EVE_OFFSET}"

        for ip in "${!_PORTSCAN_SURICATA_IP_SCORES[@]}"; do
            echo "SCORE|${ip}|${_PORTSCAN_SURICATA_IP_SCORES[$ip]}"
        done

        for ip in "${!_PORTSCAN_SURICATA_IP_BLOCKED[@]}"; do
            echo "BLOCKED|${ip}|${_PORTSCAN_SURICATA_IP_BLOCKED[$ip]}"
        done
    } > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
}

# Load state from disk
nftban_portscan_suricata_load_state() {
    local state_file="${PORTSCAN_SURICATA_STATE_FILE}"

    [[ -f "$state_file" ]] || return 0

    # v1.242: a record is used only when its address is an address and its value has the written form.
    local type key data bad=0
    while IFS='|' read -r type key data; do
        [[ "$type" =~ ^# ]] && continue
        [[ -z "$type" ]] && continue

        case "$type" in
            EVE_READER)
                [[ "$data" == "v2" ]] && _PORTSCAN_SURICATA_EVE_READER_V2=1
                ;;
            EVE_OFFSET)
                [[ "$data" =~ ^[0-9]+$ ]] && _PORTSCAN_SURICATA_EVE_OFFSET="$data"
                ;;
            SCORE)        # as bc writes it: 1.0, .7500, 0
                if nftban_addr_ok "$key" && [[ "$data" =~ ^([0123456789]{1,9}([.][0123456789]{0,20})?|[.][0123456789]{1,20})$ ]]; then
                    _PORTSCAN_SURICATA_IP_SCORES["$key"]="$data"
                else bad=$((bad + 1)); fi
                ;;
            BLOCKED)      # the time of the ban
                if nftban_addr_ok "$key" && [[ "$data" =~ ^[0123456789]{1,12}(:[0123456789]{1,12})?$ ]]; then
                    _PORTSCAN_SURICATA_IP_BLOCKED["$key"]="$data"
                else bad=$((bad + 1)); fi
                ;;
        esac
    done < "$state_file"
    (( bad == 0 )) || _nftban_portscan_suricata_log "WARN" "PORTSCAN_STATE_RECORDS_DROPPED records=${bad} file=${state_file}: not in the form this module writes" || true

    return 0
}

# =============================================================================
# EVE JSON PARSING
# =============================================================================

# Read new alerts from EVE file
nftban_portscan_suricata_read_eve() {
    # ⛔ SAME PRECONDITION, SAME TREATMENT. All three of these are established by
    # nftban_portscan_suricata_load_config. Guarding only the EVE file would leave this
    # function terminating the shell under `set -u` on the next unset value, so the
    # failure mode would survive a fix that appeared to address it.
    #   FIXING ONE DEREFERENCE OF A SHARED PRECONDITION IS NOT FIXING THE PRECONDITION.
    # Reported, never defaulted: guessing a batch size or a signature pattern set would
    # make this a second config authority and hide the caller's mistake.
    local eve_file="${PORTSCAN_SURICATA_EVE_FILE:-}"
    local batch_size="${PORTSCAN_SURICATA_BATCH_SIZE:-}"
    local sig_patterns="${PORTSCAN_SURICATA_SIG_PATTERNS:-}"

    if [[ -z "$eve_file" || -z "$batch_size" || -z "$sig_patterns" ]]; then
        if type -t nftban_portscan_suricata_log &>/dev/null; then
            nftban_portscan_suricata_log "ERROR" "Suricata EVE reader configuration is not established (eve_file/batch_size/sig_patterns) — call nftban_portscan_suricata_load_config first; refusing to read rather than guessing"
        fi
        return 1
    fi

    [[ -f "$eve_file" ]] || return 1

    # v1.238.2 (owner 2026-11-28; BUG-PORTSCAN-SURICATA-EVE-OFFSET-NEVER-PERSISTED-REPLAYS-EVERY-CYCLE).
    # MEASURED on v1.238.1 EL9 enforcing: 2 EVE alerts -> 2,185 BANNED lines, one per minute for
    # ~36 h. Each daemon cycle is a fresh shell, the offset was set only in memory and never saved,
    # so every cycle re-read the file from an old position and acted on the same alerts again.
    # Rules now:
    #   - bytes are counted in the C locale (${#line} = bytes);
    #   - the window is [offset, size measured NOW): lines appended later are next cycle's work
    #     (tail used to read past the measured size, then the offset was set back to it);
    #   - only COMPLETE lines are acted on; a half-written last line waits for its newline;
    #   - the offset moves to the end of the last line HANDLED: after a batch cut it stops there
    #     (the rest is next cycle's, not skipped), and at an alert whose ban FAILED it stops before
    #     that alert, so the alert is retried next cycle and nothing before it is repeated;
    #   - a position from before v1.238.2 is not trusted: the reader starts at the current end, so
    #     old alerts never act again. The caller saves the position (nftban_portscan_suricata_run).
    local -x LC_ALL=C
    local file_size
    file_size=$(stat -c %s "$eve_file" 2>/dev/null) || return 1

    if [[ $file_size -lt $_PORTSCAN_SURICATA_EVE_OFFSET ]]; then
        _nftban_portscan_suricata_log "INFO" "EVE file ${eve_file} is smaller than the saved position (${_PORTSCAN_SURICATA_EVE_OFFSET} > ${file_size}): treated as rotated, reading from the start"
        _PORTSCAN_SURICATA_EVE_OFFSET=0
    fi
    if [[ "${_PORTSCAN_SURICATA_EVE_READER_V2:-0}" != 1 ]]; then
        _PORTSCAN_SURICATA_EVE_OFFSET=$file_size
        _PORTSCAN_SURICATA_EVE_READER_V2=1
        _nftban_portscan_suricata_log "INFO" "EVE read position initialised at the end of ${eve_file} (${file_size} bytes); alerts written before this point are not acted on"
        return 0
    fi

    local off=$_PORTSCAN_SURICATA_EVE_OFFSET
    local len=$(( file_size - off ))
    (( len > 0 )) || return 0

    # Bytes of the window that end with a newline. The window is read with dd (skip_bytes /
    # count_bytes): exact bytes from the file, no early-closing reader in a pipe (EPIPE gate).
    # The last byte of the window is the byte at file_size-1. When it is not a newline, awk's END
    # keeps the last record = the partial line (looked at in the window's last <=1 MiB).
    local last_byte partial=0 complete tail_off tail_len
    last_byte=$(dd if="$eve_file" iflag=skip_bytes,count_bytes skip=$(( file_size - 1 )) count=1 status=none 2>/dev/null \
                | od -An -tx1 | tr -d ' \n')
    if [[ "$last_byte" != "0a" ]]; then
        tail_len=$(( len < 1048576 ? len : 1048576 )); tail_off=$(( file_size - tail_len ))
        partial=$(dd if="$eve_file" iflag=skip_bytes,count_bytes skip="$tail_off" count="$tail_len" status=none 2>/dev/null \
                  | awk 'END { print length($0) }')
        [[ "$partial" =~ ^[0-9]+$ ]] || partial=$len
    fi
    complete=$(( len - partial ))
    (( complete > 0 )) || return 0

    local count=0 rec start line end rc handled_end=0 stop_at=-1 no_addr=0
    while IFS= read -r rec; do
        start=${rec%%:*}; line=${rec#*:}
        end=$(( start + ${#line} + 1 ))
        (( end <= complete )) || break
        rc=0
        nftban_portscan_suricata_process_alert "$line" || rc=$?
        if (( rc == 2 )); then
            stop_at=$start
            _nftban_portscan_suricata_log "ERROR" "ban action failed for an EVE alert at byte $((off + start)); the alert is retried next cycle"
            echo "nftban: WARN portscan-suricata: a ban for an EVE alert failed; it is retried next cycle (see portscan-suricata.log)" >&2
            break
        fi
        (( rc != 3 )) || no_addr=$((no_addr + 1))
        handled_end=$end
        count=$((count + 1))
        (( count >= batch_size )) && break
    done < <(dd if="$eve_file" iflag=skip_bytes,count_bytes skip="$off" count="$complete" status=none 2>/dev/null | \
             grep -ab -E '"event_type"\s*:\s*"alert"' | \
             grep -iE "$sig_patterns")

    (( no_addr == 0 )) || _nftban_portscan_suricata_log "WARN" "PORTSCAN_ALERTS_DROPPED alerts=${no_addr}: the source is not a plain address" || true
    if (( stop_at >= 0 )); then
        _PORTSCAN_SURICATA_EVE_OFFSET=$(( off + stop_at ))
    elif (( count >= batch_size )); then
        _PORTSCAN_SURICATA_EVE_OFFSET=$(( off + handled_end ))
    else
        _PORTSCAN_SURICATA_EVE_OFFSET=$(( off + complete ))
    fi
    return 0
}

# Process a single EVE alert
nftban_portscan_suricata_process_alert() {
    local alert_json="$1"

    # Check if jq is available
    if ! command -v jq &>/dev/null; then
        nftban_portscan_suricata_process_alert_regex "$alert_json"
        return $?
    fi

    # Parse with jq
    local src_ip severity signature category

    src_ip=$(echo "$alert_json" | jq -r '.src_ip // empty' 2>/dev/null)
    [[ -z "$src_ip" ]] && return 1

    severity=$(echo "$alert_json" | jq -r '.alert.severity // 3' 2>/dev/null)
    signature=$(echo "$alert_json" | jq -r '.alert.signature // ""' 2>/dev/null)
    category=$(echo "$alert_json" | jq -r '.alert.category // ""' 2>/dev/null)

    # Process the alert
    nftban_portscan_suricata_record_alert "$src_ip" "$severity" "$signature" "$category" || return $?

    return 0
}

# Fallback regex parser for EVE alerts
nftban_portscan_suricata_process_alert_regex() {
    local alert_json="$1"

    local src_ip="" severity="3" signature="" category=""

    # Extract src_ip
    if [[ "$alert_json" =~ \"src_ip\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
        src_ip="${BASH_REMATCH[1]}"
    fi

    [[ -z "$src_ip" ]] && return 1

    # Extract severity
    if [[ "$alert_json" =~ \"severity\"[[:space:]]*:[[:space:]]*([0-9]+) ]]; then
        severity="${BASH_REMATCH[1]}"
    fi

    # Extract signature
    if [[ "$alert_json" =~ \"signature\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
        signature="${BASH_REMATCH[1]}"
    fi

    # Extract category
    if [[ "$alert_json" =~ \"category\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
        category="${BASH_REMATCH[1]}"
    fi

    nftban_portscan_suricata_record_alert "$src_ip" "$severity" "$signature" "$category" || return $?

    return 0
}

# Record an alert and update scores
nftban_portscan_suricata_record_alert() {
    local src_ip="$1"
    local severity="$2"
    local signature="$3"
    local category="$4"

    # v1.242: the address becomes the key of the tracking tables. Anything else is not an alert to act on
    # (3: the reader counts it and reports once).
    nftban_addr_ok "$src_ip" || return 3

    local current_time
    # Use library function if available, fallback to date
    if type -t nftban_timestamp_unix &>/dev/null; then
        current_time=$(nftban_timestamp_unix)
    else
        current_time=$(date +%s)
    fi

    # Skip whitelisted IPs
    if nftban_portscan_suricata_is_whitelisted "$src_ip"; then
        return 0
    fi

    # Skip already blocked IPs
    [[ -n "${_PORTSCAN_SURICATA_IP_BLOCKED[$src_ip]:-}" ]] && return 0

    # Update tracking
    [[ -z "${_PORTSCAN_SURICATA_IP_FIRST_SEEN[$src_ip]:-}" ]] && \
        _PORTSCAN_SURICATA_IP_FIRST_SEEN["$src_ip"]=$current_time

    _PORTSCAN_SURICATA_IP_LAST_SEEN["$src_ip"]=$current_time

    # Increment alert count
    local alert_count="${_PORTSCAN_SURICATA_IP_ALERTS[$src_ip]:-0}"
    _PORTSCAN_SURICATA_IP_ALERTS["$src_ip"]=$((alert_count + 1))

    # Detect scan type from signature
    local scan_type
    scan_type=$(nftban_portscan_suricata_detect_scan_type "$signature")

    if [[ -n "$scan_type" ]]; then
        local current_types="${_PORTSCAN_SURICATA_IP_SCAN_TYPES[$src_ip]:-}"
        local type_pattern=" ${scan_type} "
        if [[ ! " $current_types " =~ $type_pattern ]]; then
            _PORTSCAN_SURICATA_IP_SCAN_TYPES["$src_ip"]="${current_types} ${scan_type}"
        fi
    fi

    # Calculate score
    local score
    score=$(nftban_portscan_suricata_calculate_score "$src_ip" "$severity" "$scan_type")

    _PORTSCAN_SURICATA_IP_SCORES["$src_ip"]="$score"

    # Log if verbose
    if [[ "${PORTSCAN_SURICATA_LOG_ALL_ALERTS:-false}" == "true" ]]; then
        _nftban_portscan_suricata_log "DEBUG" "Alert: IP=${src_ip} severity=${severity} sig=${signature} score=${score}"
    fi

    # Check thresholds and take action
    nftban_portscan_suricata_check_thresholds "$src_ip" "$score" || return $?

    return 0
}

# =============================================================================
# SCAN TYPE DETECTION
# =============================================================================

# Detect scan type from signature string
nftban_portscan_suricata_detect_scan_type() {
    local signature="$1"

    local sig_lower
    sig_lower=$(echo "$signature" | tr '[:upper:]' '[:lower:]')

    # Check for specific scan types
    if [[ "$sig_lower" =~ portsweep|port[[:space:]]sweep ]]; then
        echo "portsweep"
    elif [[ "$sig_lower" =~ decoy|spoofed ]]; then
        echo "decoy"
    elif [[ "$sig_lower" =~ distributed ]]; then
        echo "distributed"
    elif [[ "$sig_lower" =~ nmap ]]; then
        echo "nmap"
    elif [[ "$sig_lower" =~ masscan ]]; then
        echo "masscan"
    elif [[ "$sig_lower" =~ portscan|port[[:space:]]scan ]]; then
        echo "portscan"
    elif [[ "$sig_lower" =~ scan ]]; then
        echo "generic"
    fi

    return 0
}

# =============================================================================
# SCORING ENGINE
# =============================================================================

# Calculate score for an IP
nftban_portscan_suricata_calculate_score() {
    local ip="$1"
    local severity="$2"
    local scan_type="$3"

    local score=0.0
    local current_score="${_PORTSCAN_SURICATA_IP_SCORES[$ip]:-0}"

    # Apply score decay
    local last_seen="${_PORTSCAN_SURICATA_IP_LAST_SEEN[$ip]:-0}"
    local current_time
    # Use library function if available, fallback to date
    if type -t nftban_timestamp_unix &>/dev/null; then
        current_time=$(nftban_timestamp_unix)
    else
        current_time=$(date +%s)
    fi
    local score_decay="${PORTSCAN_SURICATA_SCORE_DECAY}"

    if [[ $last_seen -gt 0 && -n "$current_score" ]]; then
        local time_diff
        time_diff=$((current_time - last_seen))
        if [[ $time_diff -gt $score_decay ]]; then
            current_score=0
        else
            # Linear decay
            local decay_factor
            decay_factor=$(echo "scale=4; 1 - ($time_diff / $score_decay)" | bc 2>/dev/null || echo "0.5")
            current_score=$(echo "scale=4; $current_score * $decay_factor" | bc 2>/dev/null || echo "0")
        fi
    fi

    score="$current_score"

    # Add severity score (1=High, 2=Medium, 3=Low, 4=Info - matches Go)
    local severity_score=0
    case "$severity" in
        1) severity_score="${PORTSCAN_SURICATA_SCORE_SEVERITY_1:-0.50}" ;;
        2) severity_score="${PORTSCAN_SURICATA_SCORE_SEVERITY_2:-0.35}" ;;
        3) severity_score="${PORTSCAN_SURICATA_SCORE_SEVERITY_3:-0.20}" ;;
        4) severity_score="${PORTSCAN_SURICATA_SCORE_SEVERITY_4:-0.10}" ;;
    esac

    score=$(echo "scale=4; $score + $severity_score" | bc 2>/dev/null || echo "$score")

    # Add scan type bonus
    local type_score=0
    case "$scan_type" in
        portscan)    type_score="${PORTSCAN_SURICATA_SCORE_PORTSCAN:-0.15}" ;;
        portsweep)   type_score="${PORTSCAN_SURICATA_SCORE_PORTSWEEP:-0.20}" ;;
        decoy)       type_score="${PORTSCAN_SURICATA_SCORE_DECOY:-0.25}" ;;
        distributed) type_score="${PORTSCAN_SURICATA_SCORE_DISTRIBUTED:-0.30}" ;;
        nmap|masscan) type_score="${PORTSCAN_SURICATA_SCORE_KNOWN_TOOL:-0.20}" ;;
    esac

    score=$(echo "scale=4; $score + $type_score" | bc 2>/dev/null || echo "$score")

    # Add repetition bonus
    local alert_count="${_PORTSCAN_SURICATA_IP_ALERTS[$ip]:-0}"
    local repeat_score=0

    if [[ $alert_count -ge 20 ]]; then
        repeat_score="${PORTSCAN_SURICATA_SCORE_REPEAT_20:-0.30}"
    elif [[ $alert_count -ge 10 ]]; then
        repeat_score="${PORTSCAN_SURICATA_SCORE_REPEAT_10:-0.20}"
    elif [[ $alert_count -ge 5 ]]; then
        repeat_score="${PORTSCAN_SURICATA_SCORE_REPEAT_5:-0.10}"
    fi

    score=$(echo "scale=4; $score + $repeat_score" | bc 2>/dev/null || echo "$score")

    # Add reputation bonus if feeds integration enabled
    if [[ "${PORTSCAN_SURICATA_USE_FEEDS:-true}" == "true" ]]; then
        if type -t nftban_feeds_is_known_bad &>/dev/null; then
            if nftban_feeds_is_known_bad "$ip" 2>/dev/null; then
                local rep_score="${PORTSCAN_SURICATA_SCORE_BAD_REPUTATION:-0.15}"
                score=$(echo "scale=4; $score + $rep_score" | bc 2>/dev/null || echo "$score")
            fi
        fi
    fi

    # Add GeoIP risk if enabled
    if [[ "${PORTSCAN_SURICATA_USE_GEOIP:-true}" == "true" ]]; then
        if type -t nftban_geoip_is_high_risk &>/dev/null; then
            if nftban_geoip_is_high_risk "$ip" 2>/dev/null; then
                local geo_score="${PORTSCAN_SURICATA_SCORE_HIGH_RISK_GEO:-0.10}"
                score=$(echo "scale=4; $score + $geo_score" | bc 2>/dev/null || echo "$score")
            fi
        fi
    fi

    # Cap score at 1.0
    if (( $(echo "$score > 1.0" | bc -l 2>/dev/null || echo 0) )); then
        score="1.0"
    fi

    echo "$score"
}

# =============================================================================
# THRESHOLD ACTIONS
# =============================================================================

# Check thresholds and take action
nftban_portscan_suricata_check_thresholds() {
    local ip="$1"
    local score="$2"

    local threshold_observe="${PORTSCAN_SURICATA_THRESHOLD_OBSERVE}"
    local threshold_short="${PORTSCAN_SURICATA_THRESHOLD_BLOCK_SHORT}"
    local threshold_long="${PORTSCAN_SURICATA_THRESHOLD_BLOCK_LONG}"
    local threshold_permanent="${PORTSCAN_SURICATA_THRESHOLD_BLOCK_PERMANENT}"

    # Use bc for float comparison
    local compare_result

    # Check permanent threshold
    compare_result=$(echo "$score >= $threshold_permanent" | bc -l 2>/dev/null || echo 0)
    if [[ "$compare_result" == "1" ]]; then
        nftban_portscan_suricata_block_ip "$ip" "permanent" "$score" || return $?
        return 0
    fi

    # Check long block threshold
    compare_result=$(echo "$score >= $threshold_long" | bc -l 2>/dev/null || echo 0)
    if [[ "$compare_result" == "1" ]]; then
        nftban_portscan_suricata_block_ip "$ip" "long" "$score" || return $?
        return 0
    fi

    # Check short block threshold
    compare_result=$(echo "$score >= $threshold_short" | bc -l 2>/dev/null || echo 0)
    if [[ "$compare_result" == "1" ]]; then
        nftban_portscan_suricata_block_ip "$ip" "short" "$score" || return $?
        return 0
    fi

    # Check observe threshold
    compare_result=$(echo "$score >= $threshold_observe" | bc -l 2>/dev/null || echo 0)
    if [[ "$compare_result" == "1" ]]; then
        if [[ "${PORTSCAN_SURICATA_LOG_SCORES:-true}" == "true" ]]; then
            _nftban_portscan_suricata_log "INFO" "Observing ${ip} score=${score}"
        fi
    fi

    return 0
}

# =============================================================================
# BLOCKING
# =============================================================================

# Block an IP based on threshold level
nftban_portscan_suricata_block_ip() {
    local ip="$1"
    local level="$2"
    local score="$3"

    # Determine duration
    local duration
    case "$level" in
        short)     duration="${PORTSCAN_SURICATA_BAN_DURATION_SHORT}" ;;
        long)      duration="${PORTSCAN_SURICATA_BAN_DURATION_LONG}" ;;
        permanent) duration="${PORTSCAN_SURICATA_BAN_DURATION_PERMANENT}" ;;
        *)         duration="${PORTSCAN_SURICATA_BAN_DURATION_SHORT}" ;;
    esac

    local scan_types="${_PORTSCAN_SURICATA_IP_SCAN_TYPES[$ip]:-unknown}"

    # v1.238.2: the ban's real result is returned (2 = the ban action failed). It was ignored, and
    # "Blocked …" below was logged for a ban that never happened. rc 2 makes the EVE reader stop at
    # this alert and retry it next cycle (nftban_portscan_suricata_read_eve).
    local ban_rc=0
    # Use nftban ban command if available
    if type -t nftban_ban &>/dev/null; then
        nftban_ban "$ip" \
            --timeout "$duration" \
            --reason "portscan:suricata:${level}:${scan_types}" \
            --source "portscan-suricata" \
            --score "$score" || ban_rc=$?
        (( ban_rc == 0 )) || _nftban_portscan_suricata_log "ERROR" "ban failed for $ip (rc=$ban_rc)"
    elif type -t nft_ipc_ban &>/dev/null; then
        # Use IPC to ban (single-writer architecture)
        local ipc_result
        if ! ipc_result=$(nft_ipc_ban "$ip" "$duration" "portscan:suricata:${level}:${scan_types}" "portscan-suricata" 2>&1); then
            _nftban_portscan_suricata_log "ERROR" "IPC ban failed for $ip: $ipc_result"
            ban_rc=1
        fi
    else
        # Fallback: Direct IPC add element
        local table_ipv4="${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}"
        local table_ipv6="${PORTSCAN_NFT_TABLE_IPV6:-ip6 nftban}"

        if [[ "$ip" =~ : ]]; then
            if ! nft_ipc_add_element "$table_ipv6" "blacklist" "$ip" "$duration"; then
                _nftban_portscan_suricata_log "WARN" "IPC ban failed for $ip"
                ban_rc=1
            fi
        else
            if ! nft_ipc_add_element "$table_ipv4" "blacklist" "$ip" "$duration"; then
                _nftban_portscan_suricata_log "WARN" "IPC ban failed for $ip"
                ban_rc=1
            fi
        fi
    fi
    (( ban_rc == 0 )) || return 2

    # Record block - Use library function if available, fallback to date
    if type -t nftban_timestamp_unix &>/dev/null; then
        _PORTSCAN_SURICATA_IP_BLOCKED["$ip"]=$(nftban_timestamp_unix)
    else
        _PORTSCAN_SURICATA_IP_BLOCKED["$ip"]=$(date +%s)
    fi

    _nftban_portscan_suricata_log "WARN" "Blocked ${ip} for ${duration}s (${level}, score=${score}, types=${scan_types})"

    # Send notification
    nftban_portscan_suricata_send_alert "$ip" "$level" "$score"

    return 0
}

# Send alert notification
nftban_portscan_suricata_send_alert() {
    local ip="$1"
    local level="$2"
    local score="$3"

    local threshold="${PORTSCAN_NOTIFY_THRESHOLD:-10}"
    local alert_count="${_PORTSCAN_SURICATA_IP_ALERTS[$ip]:-0}"

    # Only alert if above threshold
    [[ $alert_count -lt $threshold ]] && return 0

    local scan_types="${_PORTSCAN_SURICATA_IP_SCAN_TYPES[$ip]:-unknown}"
    local message="Portscan detected by Suricata: ${ip} (${level} block, score=${score}, alerts=${alert_count}, types=${scan_types})"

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
            -d "{\"type\":\"portscan\",\"mode\":\"suricata\",\"ip\":\"${ip}\",\"level\":\"${level}\",\"score\":${score},\"alerts\":${alert_count}}" \
            2>/dev/null || true
    fi

    return 0
}

# =============================================================================
# WHITELIST
# =============================================================================

# Check if IP is whitelisted
nftban_portscan_suricata_is_whitelisted() {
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
            fc*|fd*) return 0 ;;
        esac
    fi

    # Use nftban whitelist check if available
    if type -t nftban_is_whitelisted &>/dev/null; then
        if nftban_is_whitelisted "$ip"; then
            return 0
        fi
    fi

    return 1
}

# =============================================================================
# CLEANUP
# =============================================================================

# Cleanup stale tracking entries
nftban_portscan_suricata_cleanup() {
    local current_time
    # Use library function if available, fallback to date
    if type -t nftban_timestamp_unix &>/dev/null; then
        current_time=$(nftban_timestamp_unix)
    else
        current_time=$(date +%s)
    fi
    local alert_window="${PORTSCAN_SURICATA_ALERT_WINDOW}"
    local max_tracked="${PORTSCAN_SURICATA_MAX_TRACKED_IPS}"

    # Remove entries older than alert window
    for ip in "${!_PORTSCAN_SURICATA_IP_LAST_SEEN[@]}"; do
        local last_seen="${_PORTSCAN_SURICATA_IP_LAST_SEEN[$ip]}"
        local age
        age=$((current_time - last_seen))

        if [[ $age -gt $alert_window ]]; then
            # Check if blocked, keep those for longer
            if [[ -z "${_PORTSCAN_SURICATA_IP_BLOCKED[$ip]:-}" ]]; then
                unset '_PORTSCAN_SURICATA_IP_SCORES[$ip]'
                unset '_PORTSCAN_SURICATA_IP_ALERTS[$ip]'
                unset '_PORTSCAN_SURICATA_IP_FIRST_SEEN[$ip]'
                unset '_PORTSCAN_SURICATA_IP_LAST_SEEN[$ip]'
                unset '_PORTSCAN_SURICATA_IP_SCAN_TYPES[$ip]'
            fi
        fi
    done

    # If still over limit, remove oldest entries
    if [[ ${#_PORTSCAN_SURICATA_IP_SCORES[@]} -gt $max_tracked ]]; then
        local count_to_remove
        count_to_remove=$((${#_PORTSCAN_SURICATA_IP_SCORES[@]} - max_tracked))
        local removed=0

        for ip in "${!_PORTSCAN_SURICATA_IP_LAST_SEEN[@]}"; do
            [[ $removed -ge $count_to_remove ]] && break
            [[ -n "${_PORTSCAN_SURICATA_IP_BLOCKED[$ip]:-}" ]] && continue

            unset '_PORTSCAN_SURICATA_IP_SCORES[$ip]'
            unset '_PORTSCAN_SURICATA_IP_ALERTS[$ip]'
            unset '_PORTSCAN_SURICATA_IP_FIRST_SEEN[$ip]'
            unset '_PORTSCAN_SURICATA_IP_LAST_SEEN[$ip]'
            unset '_PORTSCAN_SURICATA_IP_SCAN_TYPES[$ip]'

            # v1.19.20 FIX
            ((removed++)) || true
        done
    fi

    return 0
}

# =============================================================================
# MODULE LIFECYCLE
# =============================================================================

# Enable suricata portscan detection
nftban_portscan_suricata_enable() {
    _nftban_portscan_suricata_log "INFO" "Enabling Suricata portscan detection"

    # v1.238.2 (RC row 11): the same readiness the plan resolver used (binary + service), not the
    # auto criterion with EVE freshness, so a resolved suricata plan is never refused here.
    if ! nftban_portscan_suricata_ready; then
        _nftban_portscan_suricata_log "ERROR" "Suricata is not ready (binary: ${_PORTSCAN_SURICATA_BINARY_SELECTED:-not found}; service: $(nftban_portscan_suricata_service_running && echo running || echo not running))"
        return 1
    fi

    # Load configuration
    nftban_portscan_suricata_load_config

    # Initialize state
    nftban_portscan_suricata_init_state

    _nftban_portscan_suricata_log "INFO" "Suricata portscan detection enabled (binary: ${_PORTSCAN_SURICATA_BINARY_SELECTED:-not checked})"
    return 0
}

# Disable suricata portscan detection
nftban_portscan_suricata_disable() {
    _nftban_portscan_suricata_log "INFO" "Disabling Suricata portscan detection"

    # Save state (v1.238.2: the save reports its result; a failure is logged, disable still completes)
    nftban_portscan_suricata_save_state \
        || _nftban_portscan_suricata_log "ERROR" "state NOT saved to ${PORTSCAN_SURICATA_STATE_FILE} on disable"

    _nftban_portscan_suricata_log "INFO" "Suricata portscan detection disabled"
    return 0
}

# Process pending alerts (called periodically)
nftban_portscan_suricata_run() {
    # Read and process EVE alerts
    nftban_portscan_suricata_read_eve || true

    # Cleanup old entries
    nftban_portscan_suricata_cleanup

    # v1.238.2: the read position survives cycles and restarts (it was never saved by the cycle).
    # A failed save is VISIBLE (daemon journal via stderr + portscan-suricata.log) but does not fail
    # the cycle: in hybrid mode the classic run follows in the same call and must not be skipped.
    # If the ban already happened, the next cycle may act on the same alerts again; the message says so.
    if ! nftban_portscan_suricata_save_state --position-only; then
        _nftban_portscan_suricata_log "ERROR" "EVE read position NOT saved to ${PORTSCAN_SURICATA_STATE_FILE}; alerts handled in this cycle may be acted on again next cycle"
        echo "nftban: WARN portscan-suricata: EVE read position not saved (${PORTSCAN_SURICATA_STATE_FILE}); alerts of this cycle may be acted on again" >&2
    fi

    return 0
}

# =============================================================================
# END OF SURICATA MODE IMPLEMENTATION
# =============================================================================
