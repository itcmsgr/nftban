#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.3.0 - Global Status Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="cmd_status"
# meta:type="cli"
# meta:header="Global Status Command"
# meta:version="1.70.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Provides consolidated system status overview (firewall, services, protections, alerts)"
# meta:inventory.files=""
# meta:inventory.binaries="nft,systemctl"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-05"


# =============================================================================
# CONFIGURATION
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

# v1.229.13 Lane 2B: bounded non-whitespace predicate.
# Loaded soft, matching this file's existing tolerance for an absent lib file.
# The fallback body is BYTE-IDENTICAL to the canonical definition in
# lib/shell_predicates.sh. Without it an absent helper returns 127, the predicate
# evaluates FALSE, and a readable payload is silently reported UNKNOWN.
# scripts/ci/check-predicate-loader-authority.sh enforces this pairing.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }

# v1.230.0 P0-D3: the install-transaction truth authority (positive assertion
# `state == COMMITTED`, classifier, operator block) lives in
# core/nftban_output.sh. cli/sbin/nftban:1188-1195 sources it unconditionally
# before dispatching here, but the --json path of this file never sources it
# itself, so load it explicitly rather than depending on a caller. There is no
# fallback copy of the predicate: the surfaces below degrade to an explicit
# UNKNOWN, never to a claim of success.
if ! declare -F nftban_install_state_classify >/dev/null 2>&1; then
    if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_output.sh" 2>/dev/null || true
    fi
fi

# v1.230.0 P0-D3: the new install_transaction JSON object carries operator-written
# text (FAILURE_REASON), so it must be escaped. Loader pair, matching the
# convention above and in lib/shell_predicates.sh: a soft source of the canonical
# helper plus a `declare -F` fallback whose body is byte-identical to
# helpers/json_output.sh:404-420. Without the fallback an absent helper returns 127
# and the JSON surface emits a bare, unescaped value.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/helpers/json_output.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/helpers/json_output.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/helpers/json_output.sh" 2>/dev/null || true
fi
declare -F json_escape >/dev/null 2>&1 || \
json_escape() {
    local str="$1"

    # Escape backslash first
    str="${str//\\/\\\\}"
    # Escape quotes
    str="${str//\"/\\\"}"
    # Escape newlines
    str="${str//$'\n'/\\n}"
    # Escape tabs
    str="${str//$'\t'/\\t}"
    # Escape carriage returns
    str="${str//$'\r'/\\r}"

    echo "$str"
}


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
fi


# Load NFT schema (single source of truth for table/set names)
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" || return 1
elif [[ -f "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nft_schema.sh" ]]; then
    # Development fallback: Load from relative path
    source "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nft_schema.sh" || return 1
else
    # Last resort: Set defaults
    NFTBAN_TABLE_IPV4="${NFTBAN_TABLE_IPV4:-ip nftban}"
    NFTBAN_TABLE_IPV6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
fi
# Load statistics library (for centralized counting)
# shellcheck source=/usr/lib/nftban/core/nftban_stats.sh
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_stats.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_stats.sh" || return 1
elif [[ -f "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/core/nftban_stats.sh" ]]; then
    # Development fallback: Load from relative path
    source "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/core/nftban_stats.sh" || return 1
fi

# Load timestamp library (for unified timestamp formatting)
# shellcheck source=/usr/lib/nftban/lib/nftban_timestamp.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" || return 1
elif [[ -f "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nftban_timestamp.sh" ]]; then
    source "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nftban_timestamp.sh" || return 1
fi

# Load service control library (for systemd service checks)
# shellcheck source=/usr/lib/nftban/lib/nftban_service_control.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_service_control.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_service_control.sh" || return 1
elif [[ -f "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nftban_service_control.sh" ]]; then
    source "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nftban_service_control.sh" || return 1
fi

# Load shared feed-counter helpers (v1.167 PR-1: single source of truth for
# feed IP-total / enabled-file-count surfaces — BUG-CtCount-feeds)
# shellcheck source=/usr/lib/nftban/lib/nftban_feed_counters.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_feed_counters.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_feed_counters.sh" || return 1
elif [[ -f "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nftban_feed_counters.sh" ]]; then
    source "$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")/lib/nftban_feed_counters.sh" || return 1
fi

# =============================================================================
# BINARY INTEGRITY VALIDATION
# =============================================================================

_status_check_binaries() {
    # Check if Go binaries are valid ELF files
    # Returns 0 if all binaries are valid, 1 if any are corrupted
    if ! command -v file >/dev/null 2>&1; then
        # 'file' command not available — skip check silently
        return 0
    fi
    local binaries=(
        "/usr/lib/nftban/bin/nftban-core"
        "/usr/lib/nftban/bin/nftband"
    )
    local has_corruption=0

    for binary in "${binaries[@]}"; do
        if [[ -f "$binary" ]]; then
            local file_type
            file_type=$(file -b "$binary" 2>/dev/null)
            if [[ "$file_type" != *"ELF"* ]]; then
                echo "WARNING: $(basename "$binary") is corrupted (not ELF binary)"
                has_corruption=1
            fi
        fi
    done
    return $has_corruption
}

# =============================================================================
# PROTECTION STATE — Go Validator Integration (v1.78.0)
# =============================================================================
# v1.84: Go validator is the sole authority for protection state.
# No legacy fallback. Missing validator = DOWN.
# Returns: PROTECTED | DEGRADED[:reason] | DOWN
# Exit code contract:
#   0 = PROTECTED    — everything works
#   1 = DEGRADED     — firewall up but issues
#   2 = DOWN         — nothing protecting
# NFTBAN_EXIT_COMPAT=v1 → DEGRADED returns 0 (one-release transition)

# Go validator binary path
_NFTBAN_VALIDATOR_BIN="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"

# v1.83 Win-3: Validator JSON cache. The validator is called once per
# nftban status invocation. The result is cached here so downstream
# functions (banner, health render) can reuse it without re-executing
# the binary. This eliminates 2 of 3 validator calls per status run.
_NFTBAN_VALIDATOR_CACHE=""

# =============================================================================
# v1.83 Win-2: Batch systemctl queries
# =============================================================================
# nftban status makes ~75 individual systemctl calls. This prefetch runs
# ONE systemctl is-active call for all known units and caches the results
# in an associative array. Lookup is then a bash array read (zero subprocesses).

declare -gA _UNIT_STATE=()
_UNIT_STATE_LOADED=false

_nftban_prefetch_unit_states() {
    # Batch-query all known units in one systemctl call.
    # systemctl is-active prints one line per unit (active/inactive/failed/etc).
    [[ "$_UNIT_STATE_LOADED" == "true" ]] && return 0

    # v1.83: DEAD-4 removed duplicate "nftband" (nftband.service suffices)
    # v1.83: DEAD-1 removed unused conflict units (fail2ban etc) — no callers
    local -a units=(
        nftband.service nftables.service
        nftban-maintenance.timer nftban-watchdog.timer nftban-queue.timer
        nftban-botscan.timer nftban-health.timer
        nftban-core-feeds.timer nftban-core-geoip.timer
        nftban-update-check.timer nftban-update-apply.timer
        nftban-unified-exporter.timer nftban-unified-exporter.service
        nftban-suricata.service nftban-suricata.timer nftban-suricata-update.timer
        nftban-snapshot.timer nftban-rbl-check.timer
        nftban-pro-license.timer nftban-pro-inventory.timer
        nftban-tunnel.timer
        suricata.service prometheus victoriametrics
    )

    local output
    output=$(systemctl is-active "${units[@]}" 2>/dev/null || true)

    local i=0
    while IFS= read -r state; do
        if [[ $i -lt ${#units[@]} ]]; then
            _UNIT_STATE["${units[$i]}"]="$state"
        fi
        i=$((i + 1))
    done <<< "$output"

    _UNIT_STATE_LOADED=true
}

# Lookup: returns 0 if unit is active, 1 otherwise.
# Drop-in replacement for: systemctl is-active <unit> >/dev/null 2>&1
_unit_is_active() {
    local unit="${1:-}"
    # Empty unit name = inactive (not a bash error)
    [[ -z "$unit" ]] && return 1
    # Prefetch on first call (lazy init)
    [[ "$_UNIT_STATE_LOADED" != "true" ]] && _nftban_prefetch_unit_states
    [[ "${_UNIT_STATE[$unit]:-inactive}" == "active" ]]
}

# _status_eve_rules_loaded (newest Suricata rule count, last 4 MiB only) is in
# lib/nftban_file_utils.sh since v1.242: the Suricata health check reads the same value.

# THREAT FEEDS LINE (v1.241, BUG-STATUS-THREAT-FEEDS-ACTIVE-COUNTS-SELECTED-WHILE-SWITCH-OFF)
# Arg: the `nftban-core feeds status --json` document (may be empty). Prints "TEXT|HINT".
# Master switch off: OFF with the selected and enforced counts. On: enforced of selected, plus
# feeds pending a sync or of unknown kernel presence. An empty, unparseable or incomplete
# document (or no jq) is UNKNOWN: the selected feed files are never shown as active.
_status_threat_feeds_line() {
    local fj="$1" out=""
    if [[ -n "$fj" ]] && command -v jq >/dev/null 2>&1; then
        out=$(jq -r '
            ([.feeds[]? | select(.enabled == true)]) as $sel
            | ($sel | length) as $n
            | ([.feeds[]? | select(.enforcement == "enforced")] | length) as $e
            | ([.feeds[]? | select(.enforcement == "pending_sync")] | length) as $p
            | ([.feeds[]? | select(.enforcement == "unknown")] | length) as $u
            | ([.feeds[]? | select(.enforcement == "pending_removal")] | length) as $r
            | (if $p > 0 then ", \($p) pending sync" else "" end) as $ps
            | (if $u > 0 then ", \($u) unknown" else "" end) as $us
            | (if $r > 0 then ", \($r) pending removal" else "" end) as $rs
            | if (.feeds | type) != "array" then "feeds status incomplete|(details: nftban feeds status)"
              elif .master == false then "master switch off; \($n) selected, \($e) enforced\($ps)\($rs)\($us)|(turn on: nftban feeds enable | details: nftban feeds status)"
              elif .master == true and $n == 0 then "master switch on, no feed selected|(list: nftban feeds list | enable: nftban feeds enable <FEED>)"
              elif .master == true then "master switch on; \($e) of \($n) selected enforced\($ps)\($rs)\($us)|"
              else "master switch not reported|(details: nftban feeds status)" end' <<<"$fj" 2>/dev/null) || out=""
    fi
    [[ -n "$out" ]] || out="feeds status could not be read|(details: nftban feeds status)"
    printf '%s\n' "$out"
}

# v1.240 plain status rows. Seconds since boot, read as the banner and the exporters read
# it (/proc/uptime, integer part). NFTBAN_STATUS_PROC_UPTIME is a test seam only (fixture
# file in the same format). Prints nothing when unreadable: the caller then makes no
# before/after-boot statement.
_status_uptime_seconds() {
    local _f="${NFTBAN_STATUS_PROC_UPTIME:-/proc/uptime}" _u=""
    [[ -r "$_f" ]] || return 0
    _u=$(awk '{print int($1)}' "$_f" 2>/dev/null) || _u=""
    [[ "$_u" =~ ^[0-9]+$ ]] && printf '%s' "$_u"
    return 0
}

# Human age for an operator: 52s / 12m 52s / 3h 4m / 2d 5h.
_status_age_human() {
    local s="${1:-0}"
    [[ "$s" =~ ^[0-9]+$ ]] || { printf 'unknown'; return 0; }
    if [[ "$s" -lt 60 ]]; then printf '%ss' "$s"
    elif [[ "$s" -lt 3600 ]]; then printf '%sm %ss' "$(( s / 60 ))" "$(( s % 60 ))"
    elif [[ "$s" -lt 86400 ]]; then printf '%sh %sm' "$(( s / 3600 ))" "$(( s % 3600 / 60 ))"
    else printf '%sd %sh' "$(( s / 86400 ))" "$(( s % 86400 / 3600 ))"
    fi
    return 0
}

# v1.241 UX-12: freshness bound of health/health_status.cache (the Health line and the
# status --brief 5th word read it; status --json runs the health checks live). The cache
# is written once a day by nftban-health.service (install/systemd/nftban-health.timer:
# OnCalendar=*-*-* 03:00:00 local time, RandomizedDelaySec=10m, FixedRandomDelay=true;
# OnBootSec=15min only adds runs). The longest gap between two scheduled runs is the 25 h day
# at the end of daylight saving time (90000 s); 600 s cover the jitter window, the timer
# accuracy (1 min) and the run itself. An older result was not refreshed by the last scheduled
# run, so it does not describe the host now.
_NFTBAN_HEALTH_CACHE_MAX_AGE_SEC=90600

# Prints "<cached value>|<age in seconds, or - when it cannot be established>".
# The value is empty when no result is recorded or the file is unreadable.
_status_health_cache_read() {
    local f="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/health/health_status.cache"
    local v="" m="" now="" age="-"
    if [[ -r "$f" ]]; then
        v=$(cat "$f" 2>/dev/null) || v=""
        m=$(stat -c %Y "$f" 2>/dev/null) || m=""
        now=$(date +%s 2>/dev/null) || now=""
        if [[ "$m" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] && (( now >= m )); then
            age=$(( now - m ))
        fi
    fi
    printf '%s|%s' "${v//|/}" "$age"
    return 0
}

# True when a cache age (from _status_health_cache_read) is within the bound above.
_status_health_cache_fresh() {
    [[ "${1:-}" =~ ^[0-9]+$ ]] && (( $1 <= _NFTBAN_HEALTH_CACHE_MAX_AGE_SEC ))
}

# v1.242: checks that report the upkeep of the host, not its protection. Their warnings never
# change the health word; both views name them in their health section (text "Housekeeping" line,
# --json health.housekeeping_warnings).
_NFTBAN_HOUSEKEEPING_CHECKS=(auditor_acls cli_errors)

# Text view: runs only these checks, read-only. Prints "WARNING|names" or "ERROR|names", nothing
# when they are clean; rc 1 = they could not be run.
_status_housekeeping_run() (
    set +eE; trap - ERR
    export NFTBAN_HEALTH_AUTO_HEAL=false
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health.sh" >/dev/null 2>&1 || exit 1
    declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
    # shellcheck disable=SC2034 # the checks append to them
    NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
    out="" level=WARNING
    declare -F nftban_progress_start >/dev/null 2>&1 && nftban_progress_start "upkeep checks"
    for c in "${_NFTBAN_HOUSEKEEPING_CHECKS[@]}"; do
        declare -F "nftban_health_check_$c" >/dev/null 2>&1 || exit 1
        "nftban_health_check_$c" 0 >/dev/null 2>&1
        r="${NFTBAN_HEALTH_RESULTS[$c]:-}"
        [[ "$r" =~ ^[0-9]+$ ]] || exit 1
        [[ "$r" == 0 ]] || out+="${out:+, }$c"
        [[ "$r" -lt 2 ]] || level=ERROR
    done
    ! declare -F nftban_progress_end >/dev/null 2>&1 || nftban_progress_end
    [[ -z "$out" ]] || printf '%s|%s' "$level" "$out"
)

# v1.242: modules in use that are FAILED or UNKNOWN now, e.g. "ddos FAILED, botguard UNKNOWN".
# Input: the "module|STATE|reason|next" lines of this run (a switched-off module is DISABLED).
_status_modules_not_working_now() {
    local m st _rest out=""
    while IFS='|' read -r m st _rest; do
        [[ "$st" == FAILED || "$st" == UNKNOWN ]] || continue
        out+="${out:+, }$m $st"
    done
    printf '%s' "$out"
}

_nftban_protection_state_validator() {
    # v1.84: Go validator is the sole authority for protection state.
    # Returns: PROTECTED | DEGRADED[:reason] | DOWN
    # Missing or failed validator = DOWN (no fallback).

    if [[ ! -x "$_NFTBAN_VALIDATOR_BIN" ]]; then
        # v1.84 A2-1: Go validator is required. No legacy fallback.
        echo "ERROR: Go validator not found at $_NFTBAN_VALIDATOR_BIN" >&2
        # v1.241 contract 26_ D4: cannot inspect = DOWN (fail-safe, exit 2) with the
        # D-UNVERIFIED reason, so enforcement reads UNKNOWN, not UNPROTECTED.
        echo "DOWN:D-UNVERIFIED"
        return 1   # v1.152 BUG-S1a: ERROR-marked path must return rc>=1 (v1.139.2 rc-contract); DOWN sentinel still on stdout
    fi

    # Call validator with JSON output (or reuse cache)
    local _json _status _exit_code=0
    if [[ -n "$_NFTBAN_VALIDATOR_CACHE" ]]; then
        _json="$_NFTBAN_VALIDATOR_CACHE"
    else
        # v1.237 (BUG-STATUS-BRIEF-NONROOT-OPERATOR-REPORTS-DOWN-WHILE-PROTECTED): routed like
        # `nftban firewall validate` — a non-root operator goes through the validate unit instead of
        # running the validator without CAP_NET_ADMIN (which read DOWN while protected).
        _json=$(nftban_validator_json_routed) || _exit_code=$?
    fi

    if [[ -z "$_json" ]]; then
        # v1.84 A2-1: Validator failure = DOWN. No legacy fallback.
        echo "ERROR: Go validator returned empty output" >&2
        echo "DOWN:D-UNVERIFIED"
        return 1   # v1.152 BUG-S1b: ERROR-marked path must return rc>=1 (v1.139.2 rc-contract); DOWN sentinel still on stdout
    fi

    # v1.83 Win-3: Cache for downstream reuse (banner, health render)
    _NFTBAN_VALIDATOR_CACHE="$_json"

    # Extract status and schema version from JSON
    local _status _schema_version
    if command -v jq >/dev/null 2>&1; then
        _status=$(echo "$_json" | jq -r '.status' 2>/dev/null)
        _schema_version=$(echo "$_json" | jq -r '.schema_version // empty' 2>/dev/null)
    else
        _status=$(echo "$_json" | grep -oP '"status"\s*:\s*"\K[^"]+' || true)
        _schema_version=$(echo "$_json" | grep -oP '"schema_version"\s*:\s*"\K[^"]+' || true)
    fi

    # v1.83: Schema version guard — warn if validator schema doesn't match expected.
    # Prevents silent breakage if validator binary is from a different version.
    local _expected_schema="1.84.0"
    if [[ -n "$_schema_version" && "$_schema_version" != "$_expected_schema" ]]; then
        echo "WARNING: validator schema $_schema_version does not match expected $_expected_schema — binary may be outdated" >&2
    fi

    # Map validator status to display format with reason codes.
    # v1.83: The validator is the SOLE truth authority for protection state.
    # Shell MUST NOT recompute or override the validator verdict.
    # Daemon state (VAL-SERVICE-001) and timer liveness (VAL-TIMER-001)
    # are both checked inside the Go validator — if they were failing,
    # the validator would have returned "degraded", not "protected".
    case "$_status" in
        protected)
            echo "PROTECTED"
            ;;
        idle)
            echo "PROTECTED"
            ;;
        converging)
            # v1.241 (owner D3, contract 26_): the validator returns converging only
            # after every DOWN / critical / error / family check passed
            # (internal/validator/validator.go evaluateOverallStatus) and gives it
            # exit 0 (types.go StatusConverging). It is PROTECTED with the reason
            # "converging", never DOWN (was the `*)` fall-through: exit 2).
            echo "PROTECTED:converging"
            ;;
        degraded)
            # Reason display: the first finding that CAUSED the degraded verdict (error/critical),
            # else the first finding. v1.237: a non-error finding listed first used to mask the
            # cause (lab f2-d12: VAL-BOOT-001 shown as D-VALIDATOR). Display only; the verdict
            # itself is the validator's.
            local _first_code=""
            if command -v jq >/dev/null 2>&1; then
                _first_code=$(echo "$_json" | jq -r '([.findings[] | select(.severity == "error" or .severity == "critical")][0].code) // .findings[0].code // empty' 2>/dev/null)
            fi
            case "$_first_code" in
                VAL-CONFLICT-*|VAL-CSF-*) echo "DEGRADED:D-FIREWALL-CONFLICT" ;;  # v1.242: NFTBan is not alone
                VAL-ANCHOR-*)  echo "DEGRADED:D-ANCHOR" ;;
                VAL-CHAIN-*)   echo "DEGRADED:D-CHAIN" ;;
                VAL-TABLE-*)   echo "DEGRADED:D-TABLE" ;;
                VAL-SERVICE-*) echo "DEGRADED:D-DAEMON" ;;
                VAL-TIMER-*)   echo "DEGRADED:D-NOTIMERS" ;;
                VAL-BOOT-*)    echo "DEGRADED:D-BOOT-CONTENT" ;;  # v1.237: boot load failed, bans not yet restored
                *)             echo "DEGRADED:D-VALIDATOR" ;;
            esac
            ;;
        emergency)
            # v1.241 contract 26_ §4/§6 (boot work, validator exit 1): the emergency
            # ruleset is installed AND verified. Enforcement EMERGENCY; the
            # established status stays DEGRADED (exit 1).
            echo "DEGRADED:D-EMERGENCY"
            ;;
        down)
            echo "DOWN"
            ;;
        unknown)
            # v1.241 contract 26_ D4 (validator exit 2: nft read failure or
            # permission denial): cannot inspect, never "confirmed absent".
            echo "DOWN:D-UNVERIFIED"
            ;;
        *)
            # v1.84 A2-1: Unknown validator status = DOWN. No legacy fallback.
            # v1.241 contract 26_ D4: an unparseable document or an unrecognised
            # status cannot be inspected: DOWN:D-UNVERIFIED (enforcement UNKNOWN).
            echo "DOWN:D-UNVERIFIED"
            ;;
    esac
}

# v1.84 A2-1: _nftban_protection_state_legacy() deleted.
# Go validator is the sole truth authority. No shell fallback.

# v1.242 (QA3-083): the validator looks at rules, daemon and timers. When NFTBan may not write (for example after
# a refused update) the rules stay and every new ban is refused: DEGRADED:D-NO-AUTHORITY, never PROTECTED.
# This is the one place for the row, the headline, --brief, --json and the start screen.
_nftban_protection_state() {
    # v1.84: Direct call — no legacy fallback, no force-legacy override.
    local s rc=0
    s=$(_nftban_protection_state_validator) || rc=$?
    if [[ "${s%%:*}" == PROTECTED ]] && declare -F nftban_no_new_bans_reason >/dev/null 2>&1 \
       && nftban_no_new_bans_reason >/dev/null; then
        s="DEGRADED:D-NO-AUTHORITY"
    fi
    printf '%s\n' "$s"
    return "$rc"
}

# =============================================================================
# CONFIG DIVERGENCE CHECK (v1.66.0)
# =============================================================================

_check_config_divergence() {
    # v1.83 DUP-2: Read config divergence from validator consistency axis.
    # The Go validator (consistency.go) already checks config↔kernel agreement
    # per module and emits VAL-CONS-001 findings. Shell must not re-derive this.
    #
    # Returns: module names with mismatch (one per line), empty if no divergence.
    # With --detail: "<module>|<validator message>" per line.
    #
    # v1.241 UX-13: the module is the prefix of the finding's message
    # (internal/validator/consistency.go: Message = name + ": ..."). It used to be
    # .component, which is the constant "consistency" for every VAL-CONS-001 finding,
    # so status printed "Config divergence: consistency enabled in config ...".
    local _json="${_NFTBAN_VALIDATOR_CACHE:-}"
    if [[ -z "$_json" ]]; then
        return 0  # No validator data — cannot determine divergence
    fi

    if ! command -v jq >/dev/null 2>&1; then
        return 0  # No jq — cannot parse
    fi

    # Extract VAL-CONS-001 findings (config/kernel mismatch)
    local _detail=false
    [[ "${1:-}" == "--detail" ]] && _detail=true
    echo "$_json" | jq -r --argjson detail "$_detail" '.findings[] | select(.code == "VAL-CONS-001")
        | (.message // "") as $m | ($m | split(": ")[0]) as $n
        | (if $n == "" or $n == $m then "unknown module" else $n end) as $mod
        | if $detail then $mod + "|" + ($m | gsub("[|\n]"; " ")) else $mod end' 2>/dev/null || true
    return 0
}

# =============================================================================
# RULE COUNTING — Single Source of Truth (v1.24.0)
# =============================================================================

# Sum counts that may be UNKNOWN. Defined at FILE scope, not inside the human
# renderer: a helper that only exists after some other path happened to run is
# not available to the JSON surface, which can be invoked on its own.
_nftban_sum_or_unknown() {
    local t=0 v
    for v in "$@"; do
        [[ "$v" =~ ^[0-9]+$ ]] || { echo UNKNOWN; return 0; }
        t=$((t + v))
    done
    echo "$t"
}

# v1.240 (srv4 review F4): entries of campaign_prefix_ipv4 (BotScan HTTP campaign, own drop
# rule on tcp 80/443). Prints the count, or NOTHING when the set cannot be counted: the set
# exists only on hosts where the campaign was set up, and the four blacklist sets already
# carry the "kernel unreadable" verdict, so an absent campaign set must not turn the total
# into UNKNOWN. Shared by the text and the JSON surface.
_status_campaign_entries() {
    local c=""
    declare -f nftban_nft_count_set >/dev/null 2>&1 || return 0
    c=$(nftban_nft_count_set ip nftban campaign_prefix_ipv4 2>/dev/null) || c=""
    [[ "$c" =~ ^[0-9]+$ ]] && printf '%s' "$c"
    return 0
}

# v1.240 (srv4 review F3): ADDRESSES covered by one interval set, from `nft -j list set`.
# An element is an address (1), a prefix (2^(bits-len)) or a range (last-first+1); a timed
# element wraps it as {"elem":{"val":...}}. nft keeps an interval set free of overlaps, so the
# sum is the exact number of distinct addresses in that set. IPv6 prefixes/ranges other
# than a single address are not summed (UNKNOWN), so no rounded float is ever reported.
# Prints an integer or UNKNOWN.
_status_set_addresses() {
    local fam="$1" set="$2" raw="" n=""
    command -v jq >/dev/null 2>&1 || { printf 'UNKNOWN'; return 0; }
    raw=$(nft -j list set "$fam" nftban "$set" 2>/dev/null) || raw=""
    [[ -n "$raw" ]] || { printf 'UNKNOWN'; return 0; }
    n=$(jq -r --arg fam "$fam" '
        def ip4: split(".") | map(tonumber) | .[0]*16777216 + .[1]*65536 + .[2]*256 + .[3];
        [ .nftables[] | select(type == "object" and has("set")) | (.set.elem // [])[] ]
        | map(if type == "object" and has("elem") then .elem.val else . end)
        | map(if type == "string" then 1
              elif type == "object" and has("prefix") then
                  (if $fam == "ip" then pow(2; 32 - .prefix.len)
                   elif .prefix.len == 128 then 1 else null end)
              elif type == "object" and has("range") then
                  (if $fam == "ip" then ((.range[1] | ip4) - (.range[0] | ip4) + 1) else null end)
              else null end)
        | if any(. == null) then "UNKNOWN" else ((add // 0) | floor | tostring) end' < <(printf '%s\n' "$raw" 2>/dev/null) 2>/dev/null) || n=""
    [[ "$n" =~ ^[0-9]+$ ]] && { printf '%s' "$n"; return 0; }
    printf 'UNKNOWN'
}

# Addresses in the two feed sets (blacklist_ipv4 + blacklist_ipv6), or UNKNOWN.
_status_feed_addresses() {
    _nftban_sum_or_unknown "$(_status_set_addresses ip blacklist_ipv4)" "$(_status_set_addresses ip6 blacklist_ipv6)"
}

# v1.240 (srv4 review F2): events in bans.log during the LAST 24 HOURS. A record starts
# DATE|TIME (local time, internal/banlog/banlog.go and core/nftban_login_alert.sh), so the
# window is compared as "YYYY-MM-DD HH:MM:SS". The old readers compared whole days (text:
# up to 48 h) or an EPOCH against a date string (JSON: every line ever). Read-only: no
# cache file is written. Prints a count, 0 when there is no ban log, UNKNOWN when unreadable.
# Args: BANNED | UNBANNED
_status_ban_log_count_24h() {
    local kind="${1:-BANNED}" log="${NFTBAN_LOG_DIR:-/var/log/nftban}/bans.log" since="" c=""
    [[ -e "$log" ]] || { printf '0'; return 0; }
    [[ -r "$log" ]] || { printf 'UNKNOWN'; return 0; }
    since=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || since=""
    [[ -n "$since" ]] || { printf 'UNKNOWN'; return 0; }
    c=$(awk -F'|' -v since="$since" -v kind="$kind" \
        '($1 " " $2) >= since && $6 == kind {n++} END {print n+0}' "$log" 2>/dev/null) || c=""
    [[ "$c" =~ ^[0-9]+$ ]] && { printf '%s' "$c"; return 0; }
    printf 'UNKNOWN'
}

# v1.240 (srv4 review F5): is LoginMon enabled, decided the way nftband decides it
# (internal/loginmon: default Enabled=true, types.go; files in loginmonConfigFiles order,
# module.go; the LAST definition of LOGIN_ENABLED wins; enabled only for the value "true"
# after trimming quotes, module.go parseShellConfig). rc 0 = enabled, rc 1 = disabled.
_status_loginmon_config_enabled() {
    local cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}" val="true" f v
    for f in "$cfg/conf.d/login/main.conf" "$cfg/conf.d/login/scorer.conf" \
             "$cfg/conf.d/login/main.conf.local" "$cfg/conf.d/login/scorer.conf.local" \
             "$cfg/nftban.conf.local"; do
        [[ -r "$f" ]] || continue
        v=$(awk -F= '
            { line = $0; sub(/^[ \t]+/, "", line); sub(/[ \t\r]+$/, "", line) }
            line == "" || substr(line, 1, 1) == "#" { next }
            { k = substr(line, 1, index(line, "=") - 1); gsub(/[ \t]/, "", k) }
            k == "LOGIN_ENABLED" && index(line, "=") > 0 {
                val = substr(line, index(line, "=") + 1)
                sub(/^[ \t]+/, "", val); sub(/[ \t]+$/, "", val)
                gsub(/^["\047]+|["\047]+$/, "", val); last = val; seen = 1 }
            END { if (seen) print "v:" last }' "$f" 2>/dev/null) || v=""
        [[ "$v" == v:* ]] && val="${v#v:}"
    done
    [[ "$val" == "true" ]]
}

_nftban_count_rules() {
    # Count nftables rules consistently for both human and JSON output.
    #
    # This is the headline "Rules" figure, so a wrong value here is the most
    # visible untruth the CLI can tell. The previous form piped a possibly
    # failed read straight into `grep -c` and defaulted to 0, which rendered
    # an unreadable ruleset as a firewall with no rules — the same operator
    # signal as a genuinely empty table.
    #
    # Emits an integer when the table was read, or the literal UNKNOWN when it
    # was not. Callers MUST branch: never print UNKNOWN where a number is
    # expected, and never coerce it back to 0.
    local raw count
    raw=$(nft -a list table ${NFTBAN_TABLE_IPV4} 2>/dev/null) || { echo "UNKNOWN"; return 0; }
    # rc=0 with empty output is not a rule-free table: the table header alone
    # would have been printed had the read actually succeeded.
    nftban_has_non_whitespace "$raw" || { echo "UNKNOWN"; return 0; }
    count=$(printf '%s\n' "$raw" | grep -c "# handle" 2>/dev/null || true)
    echo "${count:-0}"
}

# =============================================================================
# STATUS AGGREGATION
# =============================================================================

nftban_cmd_status() {
    # Display global system status overview
    # Args: [--json] [--quiet]

    local json_mode=0
    local quiet_mode=0
    local brief_mode=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j)
                json_mode=1
                shift
                ;;
            --quiet|-q)
                quiet_mode=1
                shift
                ;;
            --brief|-b)
                brief_mode=1
                shift
                ;;
            pending|queue)
                # v1.43.0 P3-25: Show pending/queued operations
                shift || true
                _nftban_status_pending "$@"
                return $?
                ;;
            help|-h|--help)
                show_usage
                return 0
                ;;
            *)
                # v1.144.0 PR-B UX-C2: 3-line ERROR/Hint/Run replaces the
                # full show_usage block on the unknown-option parse error
                # path. The explicit `nftban status --help` path (above)
                # still renders the full show_usage block.
                # v1.150 CLI-02: hint now lists ONLY tokens the parser above
                # actually accepts. The old hint advertised --counts/--pending/
                # --quick (none handled) so an operator following it re-hit the
                # same error.
                _v144_error_with_hint \
                    "Unknown option: $1" \
                    "Valid options: --json/-j, --brief/-b, --quiet/-q, pending, queue, --help" \
                    "nftban status --help"
                return $?
                ;;
        esac
    done

    # v1.24.0: Brief mode — one-line output for CI/fleet/monitoring
    if [[ $brief_mode -eq 1 ]]; then
        output_brief
        return $?
    fi

    # v1.83 Win-3: Pre-populate validator cache ONCE before any rendering.
    if [[ -x "$_NFTBAN_VALIDATOR_BIN" && -z "$_NFTBAN_VALIDATOR_CACHE" ]]; then
        _NFTBAN_VALIDATOR_CACHE=$(nftban_validator_json_routed || true)   # v1.237: same routing
    fi

    # v1.83 Win-2: Batch-prefetch all systemctl unit states in one call.
    _nftban_prefetch_unit_states

    # JSON mode
    if [[ $json_mode -eq 1 ]]; then
        output_json
        return $?
    fi

    # Terminal mode (default)
    output_terminal "$quiet_mode"
    return $?
}

output_brief() {
    # v1.66.0: One-line status output for CI/fleet/monitoring
    # Format: PROTECTED | v1.84.0 | 26 banned | 9 whitelisted | protected
    # Exit codes: 0=PROTECTED, 1=DEGRADED, 2=DOWN

    local protection_state_raw _brief_pkg
    protection_state_raw=$(_nftban_protection_state) || true   # v1.152 BUG-S1a/b: DOWN now returns rc>=1; keep the string, don't abort under set -e (exit-code mapped from base_state below)
    # v1.234 (PR #1439): an incomplete installation lowers the overall verdict.
    _brief_pkg=$(_status_package_consistency 2>/dev/null) || _brief_pkg=""
    protection_state_raw=$(_status_overall_state "$protection_state_raw" "$_brief_pkg")
    local base_state="${protection_state_raw%%:*}"
    local reason="${protection_state_raw#*:}"
    [[ "$reason" == "$base_state" ]] && reason=""

    local ban_count=0
    if declare -f nftban_stats_count_active_bans >/dev/null 2>&1; then
        ban_count=$(nftban_stats_count_active_bans 2>/dev/null || echo 0)
    fi

    local whitelist_count=0
    if declare -f nftban_stats_count_whitelist >/dev/null 2>&1; then
        # `|| echo 0` does not fire when the helper exits 0 while printing
        # nothing, which emitted `"whitelist_ips": ,` and broke the document.
        # Pre-existing on main; fixed here because an unparseable status
        # surface fails every consumer at once.
        whitelist_count=$(nftban_stats_count_whitelist 2>/dev/null)
        [[ "$whitelist_count" =~ ^[0-9]+$ ]] || whitelist_count=null
    fi

    local health_word=""
    local _hs="" _hc=""
    _hc=$(_status_health_cache_read)
    _hs="${_hc%|*}"
    # v1.241 UX-12 (SB1): a result older than the health timer's bound (or of unknown
    # age) is not current evidence, so the word is "unknown", not the old result.
    _status_health_cache_fresh "${_hc##*|}" || _hs=""

    # v1.241 (SB1/SB2, owner): the last word is the recorded HEALTH result only; enforcement is
    # the first field and the exit code. No recorded result, UNKNOWN or an unrecognised value is
    # "unknown": it was taken from the enforcement state, or defaulted to "protected".
    # M81-5: "healthy" is a banned term. Use "protected" per vocabulary.
    case "$_hs" in
        PROTECTED|OK) health_word="protected" ;;
        WARNING*) health_word="info" ;;
        ERROR*|CRITICAL*) health_word="errors" ;;
        *) health_word="unknown" ;;
    esac

    # v1.66.0: Include reason code for DEGRADED
    local display_state="$base_state"
    [[ -n "$reason" ]] && display_state="${base_state}:${reason}"

    # v1.242: a rollback hold is named in every state (DOWN and UNKNOWN too), as a last field.
    local hold_field="" _hk _hi=""
    _hk="$(_status_hold_kind)" || _hk=unknown
    if [[ "$_hk" != none ]]; then
        # shellcheck source=/dev/null
        declare -F nftban_cc_hold_text >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh" 2>/dev/null || true
        _hi="$(sed -n 's/^apply_id=//p' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/commit-confirm.state" 2>/dev/null)" || _hi=""
        hold_field=" | HOLD: $(nftban_cc_hold_text "$_hk" "$_hi" 2>/dev/null || printf 'a rollback hold is set')"
    fi

    # v1.242: another firewall or fail2ban, as a last field like the hold.
    local _cf_names
    _cf_names="$(_status_conflict_names)" || _cf_names=""
    [[ -z "$_cf_names" ]] || hold_field+=" | CONFLICT: $_cf_names"

    echo "${display_state} | v${NFTBAN_VERSION:-unknown} | ${ban_count} banned | ${whitelist_count} whitelisted | ${health_word}${hold_field}"

    # v1.66.0: Exit code contract — 0=PROTECTED, 1=DEGRADED, 2=DOWN
    case "$base_state" in
        PROTECTED) return 0 ;;
        DEGRADED)
            # NFTBAN_EXIT_COMPAT=v1 → DEGRADED returns 0 (one-release transition)
            [[ "${NFTBAN_EXIT_COMPAT:-}" == "v1" ]] && return 0
            return 1
            ;;
        *) return 2 ;;
    esac
}

# =============================================================================
# STATUS SECTION HELPERS (v1.38.0)
# Each function renders one section of the terminal status output.
# Placed before output_terminal() to allow forward references.
# =============================================================================

# =============================================================================
# INSTALL-TRANSACTION SURFACE (v1.230.0 P0-D3 / P0-D4)
# =============================================================================
# Before v1.230.0 this command read AUTHORITY= and CONFLICTS= out of
# /var/lib/nftban/state/install_state but NEVER the INSTALL_STATE= key, and
# `nftban status --json` exposed only an "authority" object. NO STRUCTURED
# SURFACE EXPOSED THE INSTALL STATE AT ALL, so fleet automation could not see
# that a host's last transaction had failed. Both surfaces below adjudicate
# through the single shared authority in core/nftban_output.sh — the POSITIVE
# assertion `state == COMMITTED` — so a state literal that does not exist today
# is reported as not-committed by construction.
# =============================================================================

# Canonical path of the machine-written install state for this command.
_status_install_state_file() {
    printf '%s' "${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/install_state"
}

# Class token, or UNKNOWN when the shared authority is unavailable. Never
# degrades to a success claim.
_status_install_txn_class() {
    declare -F nftban_install_state_classify >/dev/null 2>&1 || { printf 'UNKNOWN'; return 0; }
    nftban_install_state_classify "$(_status_install_state_file)"
}

# One line for the SYSTEM block.
_status_install_txn_summary() {
    local _f _class _state _ts
    _f="$(_status_install_state_file)"
    _class="$(_status_install_txn_class)"
    _state=""
    if declare -F nftban_install_state_field >/dev/null 2>&1; then
        _state=$(nftban_install_state_field "$_f" "INSTALL_STATE") || _state=""
        _ts=$(nftban_install_state_field "$_f" "INSTALL_TIMESTAMP") || _ts=""
    fi
    # v1.240 (owner 2026-12-06): plain words, minute precision in UTC. The machine class
    # (COMMITTED ...) and the full timestamp stay in --json (_status_json_install_transaction).
    # The installer writes INSTALL_TIMESTAMP as RFC3339 UTC (internal/installer/state/file.go).
    local _when=""
    if [[ "${_ts:-}" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2}:[0-9]{2}).*Z$ ]]; then
        _when="${BASH_REMATCH[1]} ${BASH_REMATCH[2]} UTC"
    elif [[ -n "${_ts:-}" ]]; then
        _when="$_ts"
    fi
    case "$_class" in
        COMMITTED)
            if [[ -n "$_when" ]]; then
                printf 'Completed successfully · %s' "$_when"
            else
                printf 'Completed successfully'
            fi
            ;;
        NOT_COMMITTED)
            printf 'Did not complete — stopped at %s (details below)' "${_state:-UNKNOWN}"
            ;;
        CONTRADICTORY)
            printf 'Unclear — the install record contradicts itself (%s; details below)' "${_state:-UNKNOWN}"
            ;;
        INDETERMINATE)
            printf 'Unknown — no readable install record (details below)'
            ;;
        *)
            printf 'Unknown — the install-state check is unavailable (details below)'
            ;;
    esac
}

# JSON object for `nftban status --json`. v1.230.0 P0-D3: before this, the only
# thing this command exposed from install_state was the "authority" object; the
# INSTALL_STATE= key was never read, so fleet automation was blind to a host
# whose last transaction failed. `committed` is the machine-readable verdict and
# it is TRUE ONLY for the COMMITTED class — an unrecognised or future literal is
# false, not absent.
_status_json_install_transaction() {
    local _f _class _state _ts _reason _phase _ver _committed _known
    _f="$(_status_install_state_file)"
    _class="$(_status_install_txn_class)"
    _state=""; _ts=""; _reason=""; _phase=""; _ver=""
    if declare -F nftban_install_state_field >/dev/null 2>&1; then
        _state=$(nftban_install_state_field "$_f" "INSTALL_STATE") || _state=""
        _ts=$(nftban_install_state_field "$_f" "INSTALL_TIMESTAMP") || _ts=""
        _reason=$(nftban_install_state_field "$_f" "FAILURE_REASON") || _reason=""
        _phase=$(nftban_install_state_field "$_f" "PHASE_REACHED") || _phase=""
        _ver=$(nftban_install_state_field "$_f" "INSTALL_VERSION") || _ver=""
    fi
    _committed=false
    [[ "$_class" == "COMMITTED" ]] && _committed=true
    _known=false
    if declare -F nftban_install_state_is_known_literal >/dev/null 2>&1 \
       && nftban_install_state_is_known_literal "$_state"; then
        _known=true
    fi
    local _fa="UNKNOWN check-unavailable _status_firewall_authority" _fa_g=false _fa_r _fa_d
    declare -F _status_firewall_authority >/dev/null 2>&1 && _fa="$(_status_firewall_authority)"
    [[ "$_fa" == GRANTED* ]] && _fa_g=true
    _fa_r="${_fa#* }"; _fa_d="${_fa_r#* }"; _fa_r="${_fa_r%% *}"
    echo "  \"install_transaction\": {"
    echo "    \"firewall_authority\": {\"granted\": $_fa_g, \"reason\": \"$(json_escape "$_fa_r")\", \"detail\": \"$(json_escape "$_fa_d")\"},"
    echo "    \"state\": \"$(json_escape "$_state")\","
    echo "    \"class\": \"$(json_escape "$_class")\","
    echo "    \"committed\": $_committed,"
    echo "    \"known_state_literal\": $_known,"
    echo "    \"recorded_at\": \"$(json_escape "$_ts")\","
    echo "    \"install_version\": \"$(json_escape "$_ver")\","
    echo "    \"phase_reached\": \"$(json_escape "$_phase")\","
    echo "    \"reason\": \"$(json_escape "$_reason")\","
    echo "    \"state_file\": \"$(json_escape "$_f")\","
    echo "    \"recovery_class\": \"$(json_escape "$(declare -F nftban_install_recovery_class >/dev/null 2>&1 && nftban_install_recovery_class "$_f" || printf UNRECORDED)")\","
    echo "    \"recovery_command\": \"$(json_escape "$(declare -F nftban_install_recovery_instruction >/dev/null 2>&1 && nftban_install_recovery_instruction "$_f" || printf "see the RECOVERY_CLASS line in /var/log/nftban/installer.log")")\""
    echo "  },"
}

# =============================================================================
# INSTALLATION / PACKAGE CONSISTENCY (v1.234, PR #1439)
# =============================================================================
# BUG-STATUS-IGNORES-PACKAGE-MANAGER-TRANSACTION-STATE (+ related
# BUG-INSTALL-STATE-SAYS-COMMITTED-AFTER-PACKAGE-REMOVE). install_state is written
# only by nftban-installer, so a package-manager failure before or around it
# (dpkg iHR/iF/reinstreq, an RPM upgrade that replaced part of the payload and
# left rpmdb at the old version, a postinst that died, a removed package) left
# the previous COMMITTED verdict in place and `nftban status` reported the host
# as PROTECTED/COMMITTED. This probe reads the package database and the on-disk
# VERSION. It is a SEPARATE indication: firewall runtime protection stays what
# the validator measured; the overall verdict becomes DEGRADED (D-PACKAGE) when
# an incomplete installation is confirmed. Read-only.
#
# Prints "<CLASS>|<detail>|<recovery>" with CLASS one of
#   CONSISTENT  INCOMPLETE  UNMEASURED
_status_package_consistency() {
    local vfile="${NFTBAN_VERSION_FILE:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION}"
    local sfile files_ver="" pkg_ver="" mgr="" abbrev="" installed=0 state_ver="" state_txn=""
    sfile="$(_status_install_state_file)"
    [[ -r "$vfile" ]] && files_ver=$(tr -d '[:space:]' < "$vfile" 2>/dev/null)
    if [[ -r "$sfile" ]]; then
        state_ver=$(awk -F= '$1=="INSTALL_VERSION"{v=$2} END{print v}' "$sfile" 2>/dev/null)
        state_txn=$(awk -F= '$1=="INSTALL_STATE"{v=$2} END{print v}' "$sfile" 2>/dev/null)
    fi
    if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W nftban-core >/dev/null 2>&1; then
        mgr=dpkg
        local q
        q=$(dpkg-query -W -f='${db:Status-Abbrev}|${Version}' nftban-core 2>/dev/null) || q=""
        abbrev=${q%%|*}; abbrev=${abbrev%% *}; pkg_ver=${q#*|}
        case "$abbrev" in
            ii) installed=1 ;;
            i?*)
                pkg_ver=${pkg_ver#*:}; pkg_ver=${pkg_ver%%-*}
                if [[ -n "$files_ver" && "$files_ver" != "$pkg_ver" ]]; then
                    printf 'INCOMPLETE|dpkg reports nftban-core %s as "%s", and the installed files say %s|dpkg -i <the nftban %s .deb file>\n' "$pkg_ver" "$abbrev" "$files_ver" "$pkg_ver"
                    return 0
                fi
                printf 'INCOMPLETE|dpkg reports nftban-core %s as "%s" (not fully installed: half-installed, half-configured or reinstall-required)|lift the cause the package manager reported, then: dpkg --configure -a (or reinstall the package)\n' "${pkg_ver:-?}" "$abbrev"
                return 0 ;;
            *) installed=0 ;;
        esac
    elif command -v rpm >/dev/null 2>&1 && rpm -q nftban-core >/dev/null 2>&1; then
        mgr=rpm; installed=1
        pkg_ver=$(rpm -q --qf '%{VERSION}\n' nftban-core 2>/dev/null) || pkg_ver=""
        pkg_ver=${pkg_ver%%$'\n'*}
    elif ! command -v dpkg-query >/dev/null 2>&1 && ! command -v rpm >/dev/null 2>&1; then
        printf 'UNMEASURED|no package manager query tool (dpkg-query/rpm)|-\n'; return 0
    fi
    if (( installed == 0 )); then
        if [[ -z "$files_ver" && -n "$state_txn" ]]; then
            printf 'INCOMPLETE|nftban-core is not installed, but %s still records INSTALL_STATE=%s|reinstall the package, or remove the stale state file after an intended removal\n' "$sfile" "$state_txn"
        else
            printf 'UNMEASURED|nftban-core not found in the package database (source install?)|-\n'
        fi
        return 0
    fi
    pkg_ver=${pkg_ver#*:}; pkg_ver=${pkg_ver%%-*}
    if [[ -n "$files_ver" && -n "$pkg_ver" && "$files_ver" != "$pkg_ver" ]]; then
        printf 'INCOMPLETE|package database says nftban-core %s but the installed files say %s (partial upgrade or rollback)|install the package of the version you want: %s\n' "$pkg_ver" "$files_ver" \
            "$([[ "$mgr" == rpm ]] && echo 'rpm -Uvh --replacepkgs --oldpackage <the nftban .rpm file>' || echo 'dpkg -i <the nftban .deb file>')"
        return 0
    fi
    if [[ -n "$state_ver" && -n "$pkg_ver" && "$state_ver" != "$pkg_ver" ]]; then
        printf 'INCOMPLETE|nftban-core %s is installed but the last installer transaction was for %s (the package installer step did not run or did not finish)|%s\n' "$pkg_ver" "$state_ver" \
            "$([[ "$(nftban_install_recovery_class "$sfile" 2>/dev/null)" == RETRY_FULL_TRANSACTION ]] && nftban_install_recovery_instruction "$sfile" || echo '/usr/lib/nftban/bin/nftban-installer --repair')"
        return 0
    fi
    printf 'CONSISTENT|nftban-core %s (%s), installed files %s|-\n' "${pkg_ver:-?}" "$mgr" "${files_ver:-?}"
}

# Kind of the rollback hold (lib/lifecycle_facts.sh): none when there is none, unknown when it cannot be classified.
_status_hold_kind() {
    local d="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state" k=""
    [[ -e "$d/commit-confirm.rollback-failed" || -L "$d/commit-confirm.rollback-failed" ]] || { printf 'none'; return 0; }
    # shellcheck source=/dev/null
    declare -F nftban_cc_hold_kind >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh" 2>/dev/null || true
    k="$(nftban_cc_hold_kind "$d" 2>/dev/null)" || k=""
    printf '%s' "${k:-unknown}"
}

# Overall verdict: the validator's runtime state, lowered to DEGRADED:D-PACKAGE when
# the installation is confirmed incomplete. Never raised; never claims protection
# stopped (DOWN stays the validator's call).
# Args: RUNTIME_STATE PACKAGE_LINE
_status_overall_state() {
    local runtime="$1" pkg="$2" hold works=0
    hold="$(_status_hold_kind)" || hold=unknown
    # D-NO-AUTHORITY is the general reason; an incomplete package or a hold names the cause.
    [[ "${runtime%%:*}" == PROTECTED || "$runtime" == DEGRADED:D-NO-AUTHORITY ]] && works=1
    if [[ $works -eq 1 && "${pkg%%|*}" == "INCOMPLETE" ]]; then
        printf 'DEGRADED:D-PACKAGE'
    elif [[ $works -eq 1 && ( "$hold" == no-record || "$hold" == traces ) ]]; then
        printf 'DEGRADED:D-HOLD-NO-RECORD'      # v1.242: a hold, but no record of an apply: cause unknown
    elif [[ $works -eq 1 && "$hold" != none ]]; then
        # v1.241 (row 1313 follow-up): a failed or incomplete commit-confirm rollback (the D10
        # hold marker of lib/commit_confirm.sh, CC_FAILED_MARK) is not a PROTECTED host: the
        # writers are held and the restored state differs from the baseline. Same contract as
        # D-PACKAGE: DEGRADED, exit 1 (text, --brief, --json).
        printf 'DEGRADED:D-ROLLBACK-FAILED'
    else
        printf '%s' "$runtime"
    fi
}

# v1.241 contract 26_ (D2/D4): the ENFORCEMENT word for a state from the reader
# above (same value as the top-level status, so the two cannot disagree).
# PROTECTED | DEGRADED | EMERGENCY (DEGRADED:D-EMERGENCY, emergency ruleset verified)
# | UNPROTECTED (DOWN, confirmed) | UNKNOWN (DOWN:D-UNVERIFIED, cannot inspect, or
# anything unrecognised).
_status_enforcement_word() {
    case "$1" in
        PROTECTED|PROTECTED:*) printf 'PROTECTED' ;;
        DEGRADED:D-EMERGENCY)  printf 'EMERGENCY' ;;
        DEGRADED|DEGRADED:*)   printf 'DEGRADED' ;;
        DOWN:D-UNVERIFIED)     printf 'UNKNOWN' ;;
        DOWN|DOWN:*)           printf 'UNPROTECTED' ;;
        *)                     printf 'UNKNOWN' ;;
    esac
}

# v1.235 (owner 2026-10-10): may NFTBan write firewall rules here (lib/service_control.sh
# nftban_firewall_authority — the same decision the daemon, the timers and the firewall
# verbs obey). Prints "GRANTED|DENIED <reason> <detail>", or "UNKNOWN check-unavailable".
_status_firewall_authority() {
    declare -F nftban_firewall_authority >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 || true
    if ! declare -F nftban_firewall_authority >/dev/null 2>&1; then
        echo "UNKNOWN check-unavailable lib/service_control.sh"; return 0
    fi
    nftban_firewall_authority || true
}

# Silent when authority is granted. Otherwise: why, what is in the kernel, and that NFTBan
# maintains none of it (no bans, feeds or repairs) until authority is restored.
_status_section_firewall_authority() {
    local _a _r _d _k
    _a="$(_status_firewall_authority)"
    [[ "$_a" == GRANTED* ]] && return 0
    _r="${_a#* }"; _d="${_r#* }"; _r="${_r%% *}"
    # The typed probe authority (lib/nft_probe.sh): CANNOT_READ is never reported as "none".
    declare -F nftban_nft_probe_table >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" >/dev/null 2>&1 || true
    NFTBAN_NFT_PROBE_VERDICT=""
    if declare -F nftban_nft_probe_table >/dev/null 2>&1; then
        nftban_nft_probe_table ip nftban status >/dev/null 2>&1 || true
    fi
    case "${NFTBAN_NFT_PROBE_VERDICT:-}" in
        PRESENT) _k="present in the kernel — KEPT, but NOT maintained: bans, feeds and repairs are not applied" ;;
        ABSENT)  _k="none loaded" ;;
        *)  if [[ "${NFTBAN_NFT_PROBE_CLASS:-}" == "EMPTY_OUTPUT_NO_ABSENCE_PROOF" ]]; then
                _k="none seen — the kernel ruleset read back empty"
            else
                _k="UNKNOWN — the nftables ruleset could not be read"
            fi ;;
    esac
    echo "FIREWALL AUTHORITY"
    echo "───────────────────────────────────────────────────────────────"
    echo "  Authority:           NOT GRANTED (${_r}: ${_d})"
    echo "  NFTBan rules:        ${_k}"
    echo "  NFTBan daemon/timers/repairs and firewall verbs change nothing in this state."
    case "$_r" in
        disabled)  echo "  To resume:           nftban enable" ;;
        emergency-bypass) echo "  To resume:           reboot without the kernel parameter nftban=disabled" ;;
        *)         echo "  To resume:           $(nftban_authority_way_out "$_r")" ;;
    esac
    echo ""
}

_status_section_install_transaction() {
    # ─────────────────────────────────────────────────────────────────────
    # INSTALL TRANSACTION (v1.230.0 P0-D4)
    # ─────────────────────────────────────────────────────────────────────
    # Silent on a committed transaction; the full operator block otherwise.
    local _class
    _class="$(_status_install_txn_class)"
    [[ "$_class" == "COMMITTED" ]] && return 0
    declare -F nftban_render_install_transaction_truth >/dev/null 2>&1 || {
        echo "INSTALL TRANSACTION"
        echo "───────────────────────────────────────────────────────────────"
        echo "  Transaction state:   UNKNOWN — the install-state authority"
        echo "                       (core/nftban_output.sh) could not be loaded."
        echo "  Recovery:            see the RECOVERY_CLASS line in /var/log/nftban/installer.log"
        echo ""
        return 0
    }
    # The shared renderer carries its own heading, so this section adds none.
    # ENFORCEMENT truth is the headline + FIREWALL section of this same command;
    # TRANSACTION truth is this block. Naming both, separately, is the point.
    nftban_render_install_transaction_truth "$(_status_install_state_file)" \
        "reported above by this command's own headline and FIREWALL section — an enforcing firewall is NOT evidence that this transaction completed" || true
    echo ""
}

# v1.242 STATUS-PROTECTED-IGNORES-FORWARD: the verdict of lib/nftban_forward.sh (the reader of
# `nftban firewall forward status`) as "key=value" lines; empty when the library is not there.
_status_forward_verdict() {
    declare -F nftban_forward_verdict >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh" >/dev/null 2>&1 || true
    if declare -F nftban_forward_verdict >/dev/null 2>&1; then nftban_forward_verdict 2>/dev/null || true; fi
}
_status_kv() { local l; while IFS= read -r l; do if [[ "$l" == "$2="* ]]; then printf '%s' "${l#*=}"; return 0; fi; done <<<"$1"; }

# The row beside "Firewall": printed when this host forwards traffic (or when that is unknown).
_status_forward_rows() {
    local fv verdict text="" n b
    fv="$(_status_forward_verdict)"
    verdict="$(_status_kv "$fv" verdict)"; n="$(_status_kv "$fv" published)"; b="$(_status_kv "$fv" blocked)"
    case "$verdict" in
        off) return 0 ;;
        ok) text="no published port"
            [[ "$n" == 0 ]] || text="each of the ${n} published port(s) has one"
            text="ON — forwarded traffic is dropped unless allowed ($(_status_kv "$fv" allows) allow row(s) stored; ${text})" ;;
        blocked) text="$(_status_kv "$fv" blocked_ports)"
            text="WARNING — the NFTBan forward policy blocks published port(s): ${text//,/, } (${b} of ${n} published)" ;;
        nothing_allowed) text="ON — all forwarded traffic is dropped (no allow is stored)" ;;
        not_protected) text="WARNING — NFTBan does not filter forwarded traffic (forward policy: IPv4 $(_status_kv "$fv" policy_ipv4), IPv6 $(_status_kv "$fv" policy_ipv6); expected drop)" ;;
        *) text="UNKNOWN — the forwarding switch, the forward rules, the stored allows or the published ports could not be read" ;;
    esac
    printf "  %-20s %s\n" "Forwarding.........." "$text"
    printf "  %-20s %s\n" "" "(details: nftban firewall forward status)"
}

# One JSON object for `nftban status --json` ("forwarding").
_status_forward_json() {
    local fv k v out="" ports=""
    fv="$(_status_forward_verdict)"
    for k in ipv4 ipv6; do
        case "$(_status_kv "$fv" "$k")" in on) v=true ;; off) v=false ;; *) v=null ;; esac
        out+="\"$k\": $v, "
    done
    for k in policy_ipv4 policy_ipv6 verdict; do
        v="$(_status_kv "$fv" "$k")"; out+="\"$k\": \"${v:-unknown}\", "
    done
    for k in allows published blocked; do
        v="$(_status_kv "$fv" "$k")"; [[ "$v" =~ ^[0-9]+$ ]] || v=null
        out+="\"$k\": $v, "
    done
    ports="$(_status_kv "$fv" blocked_ports)"
    [[ -z "$ports" ]] || ports="\"${ports//,/\", \"}\""
    printf '{%s"blocked_ports": [%s]}' "$out" "$ports"
}

# v1.242 STATUS-OTHER-FIREWALL: other active firewalls ("name" or "name|unknown" per line), from
# core/nftban_firewall_conflicts.sh. rc 1 = the reader is not available.
_status_other_firewalls() {
    declare -F nftban_other_firewalls_active >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_conflicts.sh" >/dev/null 2>&1 || true
    declare -F nftban_other_firewalls_active >/dev/null 2>&1 || return 1
    nftban_other_firewalls_active 2>/dev/null || true
}

# v1.242: names of the other firewalls and fail2ban that run or start at boot. rc 1 = not checked.
_status_conflict_names() {
    declare -F nftban_fw_guide_load >/dev/null 2>&1 && nftban_fw_guide_load || return 1
    nftban_fw_conflict_names 2>/dev/null
}

# v1.242 (owner): an inactive installation is a normal state. The facts in the order that the
# administrator needs them: what is installed, what is not active, what stands in the way, what to do.
_status_inactive_rows() {
    local names="" checked=1 why steps
    names="$(_status_conflict_names)" || checked=0
    names="${names//$'\n'/, }"
    printf "  %-20s %s\n" "Installation........" "INSTALLED"
    printf "  %-20s %s\n" "Firewall............" "INACTIVE — no NFTBan rules are loaded"
    printf "  %-20s %s\n" "Protection.........." "NOT ACTIVE — NFTBan does not protect this server"
    printf "  %-20s %s\n" "Modules............." "INACTIVE"
    if [[ $checked -eq 0 ]]; then
        printf "  %-20s %s\n" "Activation.........." "UNKNOWN — other firewalls could not be checked"
        printf "  %-20s %s\n" "Administrator action" "REQUIRED — see: nftban health conflicts"
    elif [[ -n "$names" ]]; then
        printf "  %-20s %s\n" "Activation.........." "BLOCKED"
        printf "  %-20s %s\n" "Reason.............." "Existing firewall conflict: $(nftban_fw_guide_load && nftban_fw_conflict_summary 2>/dev/null | sed -e 's/^Also on this server: //' -e 's/\. Details: .*//')"
        printf "  %-20s %s\n" "Administrator action" "REQUIRED — solve the conflict (nftban health conflicts), then as root: nftban enable"
    elif declare -F nftban_activation_steps >/dev/null 2>&1 && ! steps="$(nftban_activation_steps 2>/dev/null)"; then
        # A restore, an uninstall or an interrupted installation: 'nftban enable' alone cannot activate.
        steps="${steps//$'\n'/, then }"
        [[ -n "$steps" ]] || steps="nftban enable (it changes nothing in this state and prints the way out)"
        printf "  %-20s %s\n" "Activation.........." "BLOCKED"
        printf "  %-20s %s\n" "Reason.............." "The recorded installation state is $(nftban_install_state_field "$(_status_install_state_file)" INSTALL_STATE 2>/dev/null)"
        printf "  %-20s %s\n" "Administrator action" "REQUIRED — as root: $steps"
    else
        why="NFTBan is switched off by choice (NFTBAN_ENABLED=false)"
        [[ "$(nftban_install_state_field "$(_status_install_state_file)" AUTHORITY 2>/dev/null)" != ABORT ]] || why="NFTBan was installed inactive because of another firewall; there is no conflict now"
        printf "  %-20s %s\n" "Activation.........." "POSSIBLE"
        printf "  %-20s %s\n" "Reason.............." "$why"
        printf "  %-20s %s\n" "Administrator action" "To activate, as root: nftban enable"
    fi
}

# The same as a JSON array; null = not checked.
_status_conflicts_json() {
    local l out="" n s u
    { declare -F nftban_fw_guide_load >/dev/null 2>&1 && nftban_fw_guide_load && l="$(nftban_fw_conflicts 2>/dev/null)"; } || { printf null; return 0; }
    while IFS='|' read -r n s u; do
        [[ -n "$n" ]] || continue
        out+="${out:+, }{\"name\": \"$(json_escape "$n")\", \"unit\": \"$(json_escape "$u")\", \"running\": $([[ "$s" == *running* ]] && echo true || echo false), \"starts_at_boot\": $([[ "$s" == *boot* ]] && echo true || echo false)}"
    done <<<"$l"
    printf '[%s]' "$out"
}

_status_section_system() {
    # ─────────────────────────────────────────────────────────────────────
    # SYSTEM
    # ─────────────────────────────────────────────────────────────────────
    local protection_state_raw="$1"
    local runtime_raw="${2:-$1}" pkg_line="${3:-}"
    local mod_lines="${4:-}" mod_verdict="${5:-}"
    local base_state="${protection_state_raw%%:*}"
    local reason="${protection_state_raw#*:}"
    [[ "$reason" == "$base_state" ]] && reason=""

    # v1.66.0: Show reason in parentheses for DEGRADED
    local state_display="$base_state"
    [[ -n "$reason" ]] && state_display="${base_state} (${reason})"
    # v1.241 contract 26_ D2/D4: DOWN and the emergency ruleset say which
    # enforcement state they are.
    case "$(_status_enforcement_word "$protection_state_raw")" in
        UNPROTECTED|UNKNOWN)
            if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then state_display="NOT ACTIVE"
            else state_display="${state_display} — $(_status_enforcement_word "$protection_state_raw")"; fi ;;
        EMERGENCY)           state_display="${state_display} — EMERGENCY (services closed)" ;;
    esac

    echo "SYSTEM"
    echo "───────────────────────────────────────────────────────────────"
    printf "  %-20s %s\n" "Hostname............" "$(hostname)"
    printf "  %-20s %s\n" "Kernel.............." "$(uname -r)"
    printf "  %-20s %s\n" "Uptime.............." "$(uptime -p 2>/dev/null | sed 's/^up //' || uptime | awk '{print $3, $4}' | sed 's/,$//')"
    printf "  %-20s %s\n" "NFTBan.............." "v${NFTBAN_VERSION:-unknown}"
    printf "  %-20s %s\n" "State..............." "$state_display"
    # v1.241 UX-12: the module verdict (= status --json "verdict"), and each module that
    # needs action with its reason and next command. Not printed when no verdict was passed.
    if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
        _status_inactive_rows
    elif [[ -n "$mod_verdict" ]]; then
        if _status_verdict_needs_action "$mod_verdict"; then
            printf "  %-20s %s\n" "Modules............." "${mod_verdict} — action needed. The firewall itself: see State above. What needs attention:"
            local _ml _mm _ms _mr _mn
            # v1.243: words for the administrator, and lines that fit the screen.
            mod_lines="$(_status_verdict_plain_words <<<"$mod_lines")"
            while IFS='|' read -r _mm _ms _mr _mn; do
                [[ -n "$_mm" ]] && _status_verdict_needs_action "$_ms" || continue
                [[ "$_ms" == "UNKNOWN" && "$_mr" == "not measured yet"* ]] && continue
                [[ "$_mm" != loginmon ]] || _mm="login monitor"
                _ml="${_mm}: ${_ms} — ${_mr}"
                [[ -n "$_mn" && "$_mn" != "-" ]] && _ml="${_ml} (next: ${_mn})"
                while IFS= read -r _ml; do
                    printf "  %-20s %s\n" "" "$_ml"
                done < <(fold -s -w 76 <<<"$_ml")
            done <<<"$mod_lines"
        else
            printf "  %-20s %s\n" "Modules............." "$mod_verdict"
        fi
    fi
    # v1.234 (PR #1439): separate indications. Firewall runtime = what the
    # validator measured; Installation = package database vs installed files.
    if [[ -n "$pkg_line" ]]; then
        local _rt="${runtime_raw%%:*}" _rr="${runtime_raw#*:}"
        [[ "$_rr" != "$runtime_raw" ]] && _rt="$_rt ($_rr)"
        local _pc="${pkg_line%%|*}" _rest="${pkg_line#*|}"
        local _pd="${_rest%%|*}" _prc="${_rest#*|}"
        # v1.240 (owner 2026-12-06): each state is followed by what it means in plain words.
        # PROTECTED is the validator's verdict, and the validator checks the daemon
        # (VAL-SERVICE-001) and timers itself (see _nftban_protection_state_validator).
        local _rt_plain _pc_plain _ofw="" _of _oa="" _ou=""
        case "${runtime_raw%%:*}" in
            PROTECTED) _rt_plain="$_rt — rules loaded, nftband active" ;;
            DEGRADED)
                if [[ "$(_status_enforcement_word "$runtime_raw")" == "EMERGENCY" ]]; then
                    _rt_plain="$_rt — EMERGENCY: emergency ruleset active, public services closed (check: nftban health check)"
                elif [[ "$runtime_raw" == DEGRADED:D-NO-AUTHORITY ]]; then
                    _rt_plain="$_rt — rules loaded and kept, NEW BANS ARE NOT APPLIED (see FIREWALL AUTHORITY below)"
                else
                    _rt_plain="$_rt — protection is reduced (check: nftban health check)"
                fi ;;
            *)
                # v1.241 contract 26_ D2/D4: confirmed absence vs cannot inspect.
                if [[ "$(_status_enforcement_word "$runtime_raw")" == "UNKNOWN" ]]; then
                    _rt_plain="$_rt — UNKNOWN: the firewall state could not be inspected (check: nftban firewall validate)"
                elif [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
                    _rt_plain=""   # printed by _status_inactive_rows
                else
                    _rt_plain="$_rt — UNPROTECTED: this host is not protected (check: nftban health check)"
                    _ofw="$(_status_other_firewalls)" || _ofw=""
                    while IFS= read -r _of; do
                        case "$_of" in "") ;; *"|unknown") _ou+="${_ou:+, }${_of%|*}" ;; *) _oa+="${_oa:+, }$_of" ;; esac
                    done <<<"$_ofw"
                    [[ -z "$_oa$_ou" ]] || _rt_plain="$_rt — UNPROTECTED: NFTBan does not protect this host (check: nftban health check)"
                fi ;;
        esac
        case "$_pc" in
            CONSISTENT)
                if [[ "$_pd" =~ installed\ files\ ([^ ]+)$ ]]; then
                    _pc_plain="CONSISTENT — package and installed files match (${BASH_REMATCH[1]})"
                else
                    _pc_plain="CONSISTENT — package and installed files match"
                fi ;;
            *) _pc_plain="$_pc — $_pd" ;;
        esac
        [[ -z "$_rt_plain" ]] || printf "  %-20s %s\n" "Firewall............" "$_rt_plain"
        [[ -z "$_oa" ]] || printf "  %-20s %s\n" "Other firewall......" "${_oa} is active. NFTBan did not check what it blocks."
        [[ -z "$_ou" ]] || printf "  %-20s %s\n" "Other firewall......" "${_ou} is switched on in its configuration; UNKNOWN whether it is active (not readable by this account)"
        # Loaded here: the function below loads it only for its own subshell.
        if [[ -n "$_rt_plain" ]] && declare -F nftban_fw_guide_load >/dev/null 2>&1 && nftban_fw_guide_load; then
            # Kept for the authority section of this run: the check asks systemd 14 times.
            _STATUS_CONFLICTS_RC=0
            _STATUS_CONFLICTS="$(_status_conflict_names)" || _STATUS_CONFLICTS_RC=1
            [[ -z "$_STATUS_CONFLICTS" ]] || printf "  %-20s %s\n" "Conflict............" "$(nftban_fw_conflict_summary 2>/dev/null)"
        fi
        _status_forward_rows
        printf "  %-20s %s\n" "Installed version..." "$_pc_plain"
        [[ "$_pc" == "INCOMPLETE" && "$_prc" != "-" ]] && printf "  %-20s %s\n" "" "Recovery: $_prc"
    fi
    # v1.230.0 P0-D3/D4: the headline above reports ENFORCEMENT (PROTECTED /
    # DEGRADED / DOWN). It says nothing about whether the last install or upgrade
    # TRANSACTION completed, and the two genuinely differ — a host can enforce
    # correctly while its last upgrade never committed. ⛔ PROTECTED IS NEVER
    # PRINTED WITHOUT THE TRANSACTION LINE BESIDE IT, so this line is
    # unconditional; the detail block below appears only when it is not COMMITTED.
    printf "  %-20s %s\n" "Last install/upgrade" "$(_status_install_txn_summary)"

    # v1.66.0: Config divergence hint
    local _divergence
    _divergence=$(_check_config_divergence --detail 2>/dev/null)
    if [[ -n "$_divergence" ]]; then
        local _div_line _div_mod _div_msg
        while IFS= read -r _div_line; do
            [[ -n "$_div_line" ]] || continue
            _div_mod="${_div_line%%|*}"; _div_msg="${_div_line#*|}"
            # v1.241 UX-13: the validator's own message (enabled and absent, or the opposite), and
            # what the rebuild does to rules added outside NFTBan.
            printf "  %-20s %s\n" "" "Config divergence (${_div_mod}): ${_div_msg#"${_div_mod}: "}"
            printf "  %-20s %s\n" "" "  fix: nftban firewall rebuild (rebuilds the nftban tables from the configuration; rules added to them outside NFTBan are removed)"
        done <<< "$_divergence"
    fi

    echo ""
}

_status_section_firewall() {
    # ─────────────────────────────────────────────────────────────────────
    # FIREWALL
    # ─────────────────────────────────────────────────────────────────────
    local quiet_mode="$1"

    echo "FIREWALL"
    echo "───────────────────────────────────────────────────────────────"

    local nft_status="INACTIVE"
    # Use service control library with graceful fallback
    if declare -f nftban_service_is_active &>/dev/null; then
        nftban_service_is_active nftables.service && nft_status="ACTIVE"
    elif _unit_is_active nftables.service; then
        nft_status="ACTIVE"
    fi
    printf "  %-20s %s\n" "nftables............" "$nft_status"

    # v1.24.0: Use shared rule counting function
    local rule_count="UNKNOWN"
    if command -v nft >/dev/null 2>&1; then
        rule_count=$(_nftban_count_rules)
    fi
    if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
        printf "  %-20s %s\n" "Rules..............." "none loaded (NFTBan is switched off)"
    elif [[ "$rule_count" == "UNKNOWN" ]]; then
        printf "  %-20s %s\n" "Rules..............." "UNKNOWN (ruleset could not be read)"
    else
        printf "  %-20s %s\n" "Rules..............." "$rule_count"
    fi

    # v1.141 PR-C (D-headline + D-cache-wording): kernel is authoritative per
    # SELECT_CACHE_KERNEL_AUTHORITY=kernel (operator 2026-05-28). Headline
    # 'Banned IPs' is the sum of kernel blacklist_ipv4 (feed+geoban) +
    # blacklist_manual_ipv4 (admin) + v6 equivalents. Four-way split shown
    # below so an operator sees attribution. Pre-v1.141 'cache may lag' is
    # replaced by an explicit 'reconciled Ns ago' note that only fires when
    # the source-index disagrees with the kernel. (V1_141_0 §2 D-headline.)
    local kernel_v4_auto=UNKNOWN kernel_v4_manual=UNKNOWN kernel_v6_auto=UNKNOWN kernel_v6_manual=UNKNOWN
    if declare -f nftban_nft_count_set >/dev/null 2>&1; then
        kernel_v4_auto=$(nftban_nft_count_set ip nftban blacklist_ipv4 2>/dev/null || echo UNKNOWN)
        kernel_v4_manual=$(nftban_nft_count_set ip nftban blacklist_manual_ipv4 2>/dev/null || echo UNKNOWN)
        kernel_v6_auto=$(nftban_nft_count_set ip6 nftban blacklist_ipv6 2>/dev/null || echo UNKNOWN)
        kernel_v6_manual=$(nftban_nft_count_set ip6 nftban blacklist_manual_ipv6 2>/dev/null || echo UNKNOWN)
    fi
    # "Banned IPs" is the headline protection figure. A component that could not
    # be read makes the TOTAL unestablished — summing it as 0 would report an
    # unreadable kernel as an empty one, which is the strongest claim this
    # surface can make from the weakest evidence.
    local _auto_total _manual_total kernel_total
    _auto_total=$(_nftban_sum_or_unknown "$kernel_v4_auto" "$kernel_v6_auto")
    _manual_total=$(_nftban_sum_or_unknown "$kernel_v4_manual" "$kernel_v6_manual")
    # v1.240 (srv4 review F4): campaign_prefix_ipv4 has its own drop rule (BotScan HTTP
    # campaign, /24 on tcp 80/443) and was left out of the total. Counted when the set exists.
    local _campaign
    _campaign=$(_status_campaign_entries)
    kernel_total=$(_nftban_sum_or_unknown "$kernel_v4_auto" "$kernel_v6_auto" "$kernel_v4_manual" "$kernel_v6_manual" "${_campaign:-0}")
    # ban_count stays the headline-authority count so existing quick-commands
    # gating on it works unchanged.
    local ban_count=$kernel_total

    # v1.240 (srv4 review F3/F4): these are SET ENTRIES. nft merges adjacent addresses
    # of an interval set into one prefix or range entry, so entries != addresses. The feed
    # sets also get their address count (exact: one interval set never overlaps itself).
    local _feed_addr _auto_val="$_auto_total"
    _feed_addr=$(_status_feed_addresses)
    [[ "$_auto_total" =~ ^[0-9]+$ ]] && _auto_val="$_auto_total entries"
    [[ "$_feed_addr" =~ ^[0-9]+$ ]] && _auto_val="$_auto_val · $_feed_addr addresses"
    local _total_val="$kernel_total"
    [[ "$kernel_total" =~ ^[0-9]+$ ]] && _total_val="$kernel_total set entries (a prefix or range counts once)"
    # v1.242: nothing to read is not "could not be read".
    if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
        printf "  %-20s %s\n" "Ban entries........." "none loaded (NFTBan is switched off)"
    else
    printf "  %-20s %s\n" "Ban entries........." "$_total_val"
    printf "  %-20s %s\n" "  Automatic (feeds)." "$_auto_val"
    # v1.240 (owner 2026-12-06): blacklist_manual_* holds admin bans AND module bans (BotScan
    # bans land here, see the BotScan rows), so it is not labelled as the admin's alone.
    printf "  %-20s %s\n" "  Local ban set....." "$_manual_total entries — admin and module bans"
    [[ -n "$_campaign" ]] && printf "  %-20s %s\n" "  Campaign /24s....." "$_campaign entries — BotScan HTTP campaign, ports 80/443 only"
    printf "  %-20s %s\n" "  Total kernel......" "$kernel_total"

    if declare -f nftban_stats_count_active_bans >/dev/null 2>&1; then
        local _cache_count
        _cache_count=$(nftban_stats_count_active_bans 2>/dev/null || echo "")
        if [[ -n "$_cache_count" ]] && [[ "$_cache_count" != "$kernel_total" ]]; then
            local _cache_file="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/stats/unified_stats.json"
            local _stale_msg=""
            if [[ -f "$_cache_file" ]]; then
                local _ct _now _age
                _ct=$(stat -c %Y "$_cache_file" 2>/dev/null || echo 0)
                _now=$(date +%s)
                _age=$((_now - _ct))
                if (( _age >= 0 )); then
                    _stale_msg=" (reconciled ${_age}s ago)"
                fi
            fi
            printf "  %-20s %s\n" "  Source-index......" "${_cache_count}${_stale_msg}"
        fi
    fi
    fi

    # Count whitelisted IPs (SINGLE SOURCE OF TRUTH: nftban_stats.sh)
    local whitelist_count=0
    if declare -f nftban_stats_count_whitelist >/dev/null 2>&1; then
        whitelist_count=$(nftban_stats_count_whitelist 2>/dev/null) || whitelist_count=UNKNOWN
        [[ "$whitelist_count" =~ ^[0-9]+$ ]] || whitelist_count=UNKNOWN
    fi
    # v1.241 CI-A008: the count is whitelist set entries (a prefix counts once), not IPs.
    if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
        printf "  %-20s %s\n" "Whitelist entries..." "none loaded (NFTBan is switched off)"
    else
        printf "  %-20s %s\n" "Whitelist entries..." "$whitelist_count"
    fi
    # v1.235 (BUG-CLI-STATUS-UNBOUND-VARIABLE-UNKNOWN-WHEN-RULESET-UNREADABLE):
    # ban_count is "UNKNOWN" by design when the kernel cannot be read (see
    # _nftban_sum_or_unknown above), and `[[ $ban_count -gt 0 ]]` evaluates a
    # non-numeric operand as a VARIABLE NAME: under set -u that aborted the human
    # status with "UNKNOWN: unbound variable" (production srv1 v1.233.1; reproduced
    # lab4 @e942f4c3, rc 1 after 32 lines). The hint gates below use numeric
    # copies; an unestablished count simply shows no hint.
    local _ban_n=0 _wl_n=0
    [[ "$ban_count" =~ ^[0-9]+$ ]] && _ban_n=$ban_count
    [[ "$whitelist_count" =~ ^[0-9]+$ ]] && _wl_n=$whitelist_count

    # Check master switch
    # v1.150 MOD-09: source the BASE services.conf first, then the .local
    # override. Pre-v1.150 only the .local file was sourced, so NFTBAN_ENABLED=false
    # set in the base services.conf was ignored and status reported ENABLED.
    # (The files are still loaded for the other settings this section reads.)
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/services.conf" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_CONFIG_DIR}/conf.d/services.conf" 2>/dev/null || true
    fi
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/services.conf.local" ]]; then
        # shellcheck source=/dev/null
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "${NFTBAN_CONFIG_DIR}/conf.d/services.conf.local"
    fi

    # v1.235 audit K2-a: the switch itself is decided by the ONE NFTBAN_ENABLED contract
    # (lib/service_control.sh nftban_master_switch_state), never by the raw sourced value.
    local master_status="ENABLED" _sw=""
    declare -F nftban_master_switch_state >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 || true
    if grep -q 'nftban=disabled' /proc/cmdline 2>/dev/null; then
        master_status="DISABLED (kernel)"
    elif ! declare -F nftban_master_switch_state >/dev/null 2>&1; then
        master_status="UNKNOWN (stored choice not read)"
    else
        _sw="$(nftban_master_switch_state)"; _sw="${_sw%%$'\t'*}"
        case "$_sw" in
            on)  master_status="ENABLED" ;;
            off) master_status="DISABLED (config)" ;;
            *)   master_status="$(nftban_master_switch_invalid_text)" ;;
        esac
    fi
    printf "  %-20s %s\n" "Master Control......" "$master_status"
    # v1.235 (row 486 contract D8): stored / applied / on-reboot / recovery as separate
    # facts, with named EXPECTED/DIVERGENCE lines; an unread fact is UNKNOWN.
    if [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh"
        nftban_lifecycle_collect && nftban_lifecycle_render
    fi

    # Helpful hints (only in non-quiet mode)
    if [[ $quiet_mode -eq 0 ]] && (( _ban_n > 0 || _wl_n > 0 )); then
        echo ""
        echo "  Quick Commands:"
        if (( _ban_n > 0 )); then
            echo "    View banned IPs:     nftban list banned"
        fi
        if (( _wl_n > 0 )); then
            echo "    View whitelist:      nftban list whitelist"
        fi
        echo "    View all:            nftban list all"
    fi

    # v1.141 PR-C (D-verify-hint): kernel is the authoritative source per
    # CLAUDE.md project rule ('Kernel verification (nft list set) proves
    # enforcement, not CLI output alone'). Print copy-pasteable nft list set
    # commands so an operator can independently confirm the four blacklist
    # sets that produced the headline above. Gated on quiet mode AND on
    # ban_count > 0 so a fresh install with zero bans isn't given advice it
    # can't act on. (V1_141_0 §2 D-verify-hint.)
    if [[ $quiet_mode -eq 0 ]] && (( _ban_n > 0 )); then
        echo ""
        echo "  Verify kernel (authoritative):"
        echo "    nft list set ip nftban blacklist_ipv4"
        echo "    nft list set ip nftban blacklist_manual_ipv4"
        echo "    nft list set ip6 nftban blacklist_ipv6"
        echo "    nft list set ip6 nftban blacklist_manual_ipv6"
    fi
    echo ""
}

_status_section_authority() {
    # ─────────────────────────────────────────────────────────────────────
    # AUTHORITY (v1.118 B1)
    # ─────────────────────────────────────────────────────────────────────
    # Surfaces install_state AUTHORITY + CONFLICTS so operators on
    # AMBIGUOUS hosts (CSF/lfd/firewalld still active) see the resolution
    # command without having to read /var/lib/nftban/state/install_state.
    # No-op when the state file is missing or AUTHORITY is empty.
    local state_file="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/install_state"
    [[ -f "$state_file" ]] || return 0

    local authority conflicts
    authority=$(grep '^AUTHORITY=' "$state_file" 2>/dev/null | head -1 | cut -d= -f2-)
    conflicts=$(grep '^CONFLICTS=' "$state_file" 2>/dev/null | head -1 | cut -d= -f2-)

    [[ -z "$authority" ]] && return 0

    echo "AUTHORITY"
    echo "───────────────────────────────────────────────────────────────"
    # v1.153 UX-A1: frame the authority block by what it actually means.
    # When nftban holds authority (NOT AMBIGUOUS), the recorded CONFLICTS are
    # those of the last install. The pre-v1.153 line read "Active conflicts.... UFW,…"
    # which mis-implied four firewalls still contending. Only the AMBIGUOUS
    # path means they are genuinely still active (handled below).
    if [[ "$authority" == "AMBIGUOUS" ]]; then
        nftban_kv "Firewall authority" "⚠️  AMBIGUOUS"
        if [[ -n "$conflicts" ]]; then
            nftban_kv "Active conflicts" "$conflicts"
        fi
    elif [[ "$(_status_firewall_authority)" != GRANTED* ]]; then
        # v1.235: a recorded AUTHORITY is not authority. A refused install (ABORT) never
        # neutralized anything, and an interrupted/failed one holds no standing grant.
        local _fa
        _fa="$(_status_firewall_authority)"; _fa="${_fa#* }"
        nftban_kv "Firewall authority" "NOT GRANTED (${_fa%% *}; recorded decision: $authority)"
        if [[ -n "$conflicts" && "$authority" == "ABORT" ]]; then
            nftban_kv "Other firewalls" "LEFT AS THEY WERE: $conflicts"
        elif [[ -n "$conflicts" ]]; then
            nftban_kv "Recorded conflicts" "$conflicts"
        fi
    else
        # v1.242: EXCLUSIVE needs a look at the host now, the record is only about the last install.
        local _live="" _live_rc=0
        if [[ "${_STATUS_CONFLICTS_RC:-}" == 0 ]]; then _live="$_STATUS_CONFLICTS"
        else _live="$(_status_conflict_names)" || _live_rc=1; fi
        if [[ $_live_rc -ne 0 ]]; then
            nftban_kv "Firewall authority" "GRANTED ($authority); other firewalls were not checked"
            [[ -z "$conflicts" ]] || nftban_kv "Recorded conflicts" "$conflicts"
        elif [[ -n "$_live" ]]; then
            nftban_kv "Firewall authority" "GRANTED ($authority), NOT EXCLUSIVE"
            nftban_kv "Active conflicts" "$_live"
        else
            nftban_kv "Firewall authority" "🔒 EXCLUSIVE ($authority)"
            # Only a takeover of an older version switched them off; NFTBan does not do that any more.
            if [[ -n "$conflicts" && "$authority" == TAKEOVER ]]; then
                nftban_kv "Legacy firewalls" "🛡️ NEUTRALIZED: $conflicts"
            elif [[ -n "$conflicts" ]]; then
                nftban_kv "Recorded conflicts" "$conflicts (none is active now)"
            fi
        fi
    fi
    if [[ "$authority" == "AMBIGUOUS" && -n "$conflicts" ]]; then
        echo ""
        echo "  WARNING: $conflicts still active — nftban is not sole authority."
        echo "  ACTION:  NFTBan never changes another firewall. Please resolve the conflict"
        echo "           manually. Details: nftban health conflicts"
    fi
    echo ""
}

_status_section_services() {
    # ─────────────────────────────────────────────────────────────────────
    # SERVICES
    # ─────────────────────────────────────────────────────────────────────
    echo "SERVICES"
    echo "───────────────────────────────────────────────────────────────"

    check_service_clean "nftables" "nftables.service"
    check_service_clean "nftband" "nftband.service"
    _status_http_api_state
    check_service_clean "suricata" "suricata.service"
    check_service_clean "nftban-suricata" "${NFTBAN_SERVICE_SURICATA:-nftban-suricata.service}"
    # v1.23.0: login-monitor removed (replaced by nftband loginmon module)
    check_service_clean "metrics-exporter" "${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}"
    echo ""
}

# v1.229.2 TRACK A — report the OPTIONAL HTTP API honestly.
#
# The HTTP API is optional: when another service already owns its port the daemon
# runs IPC-only, which is a supported degraded state, not a fault. Without this line
# an operator sees only http_ready=false and cannot tell "disabled on purpose" from
# "startup is unhealthy" — the same ambiguity the daemon-side fix removes. Silent on
# a stopped daemon or an unreachable socket: absence of an answer is not a state.
_status_http_api_state() {
    [[ -S /run/nftban/nftband.sock ]] || return 0
    local resp
    # v1.242: the call used nftban_ipc_call, which does not exist, so this row was never printed.
    _unit_is_active nftband.service || return 0
    resp=$(
        export NFTBAN_IPC_TIMEOUT="${NFTBAN_TIMEOUT_FAST:-5}"
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" >/dev/null 2>&1 || exit 0
        nft_ipc_request status 2>/dev/null
    ) || return 0
    [[ -n "$resp" ]] || return 0

    if grep -q '"http_disabled_by_design":[[:space:]]*true' <<<"$resp"; then
        printf '  %-22s %s\n' "HTTP API" "disabled by design (port already in use) — IPC-only, daemon healthy"
    elif grep -q '"http_ready":[[:space:]]*true' <<<"$resp"; then
        printf '  %-22s %s\n' "HTTP API" "running"
    else
        printf '  %-22s %s\n' "HTTP API" "not ready"
    fi
}

# v1.241 U16 (UX-STATE-VOCABULARY-NOT-SHARED): the text rows of the seven protection modules
# (DDoS, Port Scan, Threat Feeds, Login Monitor, GeoBan, BotGuard, BotScan) lead with the
# state that `status --json` reports as "verdict", read from the SAME lines (_status_verdict_*,
# the B3 reader). No state is computed here. ACTIVE | DISABLED | NOT APPLICABLE |
# NOT CONFIGURED | DEGRADED | FAILED | UNKNOWN; UNKNOWN is information, not a failure.
# Args: VERDICT_LINES MODULE -> "STATE|reason|next" (the module's line without its name).
_status_verdict_pick() {
    local l
    while IFS= read -r l; do
        [[ "${l%%|*}" == "$2" ]] && { printf '%s\n' "${l#*|}"; return 0; }
    done <<<"$1"
    printf 'UNKNOWN|no verdict for this module|nftban status --json\n'
}

# Filter for "module|STATE|reason|next" lines: the reason in administrator words.
_status_verdict_plain_words() {
    local m st why next rest
    # Without the words of nftban_output.sh the lines pass unchanged; a verdict is never lost.
    declare -F nftban_module_words >/dev/null 2>&1 && declare -F nftban_plain_findings >/dev/null 2>&1 || { cat; return 0; }
    while IFS='|' read -r m st why next; do
        [[ -n "$m" ]] || continue
        if [[ "$st" == ACTIVE ]]; then
            rest=""; [[ "$why" == *";"* ]] && rest=";${why#*;}"
            why="$(nftban_module_words "$m" "${why%%;*}")$rest"
        fi
        printf '%s|%s|%s|%s\n' "$m" "$st" "$why" "$next"
    done | nftban_plain_findings
}

# Args: STATE NEXT. The next command, for every state that asks the operator to act.
_status_verdict_next_row() {
    case "$1" in ACTIVE|INACTIVE|DISABLED|"NOT APPLICABLE") return 0 ;; esac
    [[ -n "$2" && "$2" != "-" ]] && printf "      %-16s %s\n" "" "(next: $2)"
    return 0
}

_status_section_protection() {
    # ─────────────────────────────────────────────────────────────────────
    # PROTECTION MODULES
    # ─────────────────────────────────────────────────────────────────────
    local quiet_mode="$1"

    echo "PROTECTION MODULES"
    echo "───────────────────────────────────────────────────────────────"

    # v1.241 U16: one verdict read for the whole section, the same call status --json makes.
    # output_terminal passes the lines it built for the headline, so rows and headline agree.
    local _vd="${2:-}" _v_st _v_why _v_next
    [[ -n "$_vd" ]] || _vd="$({ _status_verdict_validator_lines "${_NFTBAN_VALIDATOR_CACHE:-}"; _status_verdict_feeds_line "${_NFTBAN_VALIDATOR_CACHE:-}"; _status_verdict_botscan_line; } | _status_verdict_switched_off)"

    # v1.243: administrator words in the rows; --json keeps the validator's words.
    _vd="$(_status_verdict_plain_words <<<"$_vd")"
    _STATUS_PORTSCAN_WORDS="$(_status_verdict_pick "$_vd" portscan)"

    # Suricata IDS (check binary + service + EVE freshness for consistent reporting)
    # Matches the same 3-tier check used by portscan and ddos modules
    # v1.153 UX-A5: Suricata is an optional add-on — say so, and use one
    # consistent "not installed (optional add-on)" term (not the bare
    # "NOT INSTALLED" that read like a fault).
    local suricata_status="[i] not installed (optional add-on)"
    local suricata_eve_ok=false
    local eve_threshold="${PORTSCAN_EVE_FRESHNESS_THRESHOLD:-60}"
    if command -v suricata &>/dev/null; then
        # Binary exists — check service (use library with fallback)
        local _suricata_active=false
        if declare -f nftban_service_is_active &>/dev/null; then
            nftban_service_is_active suricata.service && _suricata_active=true
        elif _unit_is_active suricata.service; then
            _suricata_active=true
        fi

        if [[ "$_suricata_active" == "true" ]]; then
            # Service is running — verify EVE log is fresh (same check as portscan/ddos)
            # Support Suricata 7.x threaded logging: check all eve-alerts*.json files
            local eve_dir="${NFTBAN_LOG_DIR:-/var/log/nftban}/suricata"
            local eve_file="${PORTSCAN_SURICATA_EVE_FILE:-${eve_dir}/eve-alerts.json}"
            local eve_fresh=false
            local freshest_mtime=0

            shopt -s nullglob
            for f in "$eve_dir"/eve-alerts*.json; do
                [[ -f "$f" ]] || continue
                local m
                m=$(stat -L -c %Y -- "$f" 2>/dev/null) || continue
                [[ "$m" =~ ^[0-9]+$ ]] || continue
                (( m > freshest_mtime )) && freshest_mtime=$m
            done
            shopt -u nullglob

            if [[ $freshest_mtime -gt 0 ]]; then
                local now_ts eve_age
                # Use timestamp library with fallback
                if declare -f nftban_timestamp_unix &>/dev/null; then
                    now_ts=$(nftban_timestamp_unix)
                else
                    now_ts=$(date +%s)
                fi
                eve_age=$(( now_ts - freshest_mtime ))
                [[ $eve_age -le $eve_threshold ]] && eve_fresh=true || true
            fi

            if [[ "$eve_fresh" == "true" ]]; then
                suricata_eve_ok=true
                # Check rules_loaded from any EVE JSON file (main or threaded)
                # v1.241: last 4 MiB per file only (was a whole-file grep: 26 s on 5 GB).
                local rules_loaded _rules_txt
                shopt -s nullglob
                rules_loaded=$(_status_eve_rules_loaded "$eve_file" "$eve_dir"/eve-alerts.*.json)
                shopt -u nullglob

                if [[ -z "$rules_loaded" ]]; then
                    _rules_txt="rules count not in recent EVE data"
                else
                    _rules_txt="${rules_loaded} rules"
                fi
                if [[ "$rules_loaded" == "0" ]]; then
                    suricata_status="BROKEN (0 rules loaded!)"
                elif _unit_is_active nftban-suricata.service; then
                    suricata_status="ACTIVE (IDS + Banning, ${_rules_txt})"
                else
                    suricata_status="ACTIVE (IDS only, ${_rules_txt})"
                fi
            else
                suricata_status="DEGRADED (running, EVE log stale)"
            fi
        else
            suricata_status="INSTALLED (stopped)"
        fi
    fi
    nftban_kv "Suricata IDS" "$suricata_status"

    # DDoS Protection — v1.83 DUP-3: read from validator JSON, not config+kernel
    # v1.241 U16: the row word is the verdict (ENABLED / NOT INSTALLED / PRESENT were file and
    # config words). _ddos_config stays: the explanation block below reads it.
    local _ddos_config
    if [[ -n "${_NFTBAN_VALIDATOR_CACHE:-}" ]] && command -v jq >/dev/null 2>&1; then
        _ddos_config=$(echo "$_NFTBAN_VALIDATOR_CACHE" | jq -r '.modules.ddos.config // "disabled"' 2>/dev/null)
    fi
    IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" ddos)"
    printf "  %-20s %s\n" "DDoS................" "${_v_st} — ${_v_why}"
    local _ddos_st="$_v_st" _ddos_why="$_v_why"   # for the Detection Modes block below
    _status_verdict_next_row "$_v_st" "$_v_next"

    # Port-scan Detection — v1.83 DUP-3: read from validator JSON
    # v1.241 U16: the row word is the verdict; the detection mode stays as detail.
    local portscan_mode="" _ps_eff=""
    local portscan_enabled="false"
    if [[ -n "${_NFTBAN_VALIDATOR_CACHE:-}" ]] && command -v jq >/dev/null 2>&1; then
        local _ps_config
        _ps_config=$(echo "$_NFTBAN_VALIDATOR_CACHE" | jq -r '.modules.portscan.config // "disabled"' 2>/dev/null)
        if [[ "$_ps_config" == "enabled" ]]; then
            portscan_enabled="true"
            # v1.243: the mode in use, not whether Suricata writes its log (auto stays classic).
            if declare -F nftban_module_report_modes >/dev/null 2>&1; then
                _ps_eff=$(nftban_module_report_modes portscan 2>/dev/null | sed -n 's/^NFTBAN_REPORT_EFFECTIVE_MODE=//p') || _ps_eff=""
            fi
            if [[ "$_ps_eff" == suricata && "$suricata_eve_ok" == "true" ]]; then
                portscan_mode=" · Suricata mode"
            elif [[ "$_ps_eff" == suricata ]]; then
                portscan_mode=" · Suricata mode (EVE log stale or missing)"
            else
                portscan_mode=" · Classic mode"
            fi
        elif [[ "$suricata_eve_ok" == "true" ]]; then
            portscan_mode=" · Suricata EVE available"
        fi
    fi
    IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" portscan)"
    printf "  %-20s %s\n" "Port Scan..........." "${_v_st} — ${_v_why}${portscan_mode}"
    _status_verdict_next_row "$_v_st" "$_v_next"

    # Protection module explanation (if not quiet mode)
    local ddos_enabled="false"
    [[ "${_ddos_config:-disabled}" == "enabled" ]] && ddos_enabled="true"
    if [[ $quiet_mode -eq 0 ]]; then
        local show_note=false

        # Show note if portscan or ddos are enabled
        if [[ "$portscan_enabled" == "true" ]] || [[ "$ddos_enabled" == "true" ]]; then
            show_note=true
        fi

        if [[ "$show_note" == "true" ]]; then
            echo ""
            echo "  Detection Modes:"
            if [[ "$portscan_enabled" == "true" ]]; then
                if [[ "$_ps_eff" == suricata && "$suricata_eve_ok" == "true" ]]; then
                    echo "    Port Scan: Using Suricata IDS (deep packet inspection)"
                elif [[ "$_ps_eff" == suricata ]]; then
                    echo "    Port Scan: Suricata mode, but the EVE log is stale or missing: nothing new is detected"
                else
                    echo "    Port Scan: Classic mode (nftables log monitoring)"
                fi
            fi
            if [[ "$ddos_enabled" == "true" ]]; then
                # v1.238.1: in suricata mode the classic rate limiting is not applied and NFTBan does not
                # consume DDoS alerts — do not present it as active detection.
                local _ddos_eff="" _ddos_warn=""
                if declare -F nftban_module_report_modes >/dev/null 2>&1; then
                    _ddos_eff=$(nftban_module_report_modes ddos 2>/dev/null | sed -n 's/^NFTBAN_REPORT_EFFECTIVE_MODE=//p')
                fi
                if [[ "$_ddos_eff" == suricata ]] && declare -F nftban_module_mode_unadmitted >/dev/null 2>&1 \
                   && _ddos_warn=$(nftban_module_mode_unadmitted ddos suricata); then
                    echo "    DDoS: suricata mode — WARN: ${_ddos_warn}"
                elif [[ "$_ddos_st" == ACTIVE ]]; then
                    echo "    DDoS: Active (connection rate limiting + SYN flood protection)"
                else
                    # v1.242: this block runs on the configuration switch; "Active" needs the verdict.
                    echo "    DDoS: ${_ddos_st}: ${_ddos_why} (switched on, not confirmed active; see: nftban ddos status)"
                fi
            fi
            echo ""
            echo "  View details: nftban portscan status | nftban ddos status"
        fi
    fi
    echo ""

    # Trust Feeds (CDN whitelist - including Cloudflare)
    # v1.211.1 STATUS_LABEL_TRUTH: resolve nftban-core at its installed path (it ships in
    # /usr/lib/nftban/bin, NOT on $PATH, so a bare `command -v` falsely yields NOT INSTALLED),
    # and count enabled providers from the stable `trust list --json` (`"enabled": true`) rather
    # than grepping the human text for the word "enabled" (which false-matches the help line
    # "...apply all enabled" and never matches the [✓]/[✗] markers).
    local trust_status="NOT INSTALLED"
    local trust_core="${NFTBAN_LIB_DIR}/bin/nftban-core"
    [[ ! -x "$trust_core" ]] && trust_core="/usr/lib/nftban/bin/nftban-core"
    [[ ! -x "$trust_core" ]] && trust_core=$(command -v nftban-core 2>/dev/null || echo "")
    if [[ -n "$trust_core" ]] && [[ -x "$trust_core" ]]; then
        local trust_json="" trust_count=0
        trust_json=$("$trust_core" trust list --json 2>/dev/null) || trust_json=""
        if [[ -z "$trust_json" ]] || ! printf '%s' "$trust_json" | grep >/dev/null '"trusts"'; then
            trust_status="UNKNOWN"   # installed but trust list unreadable/malformed — not a false DISABLED
        else
            trust_count=$(printf '%s\n' "$trust_json" | grep -cE '"enabled":[[:space:]]*true' || true)
            if [[ "${trust_count:-0}" -gt 0 ]]; then
                trust_status="ENABLED ($trust_count feeds)"
            else
                trust_status="DISABLED"
            fi
        fi
    fi
    printf "  %-20s %s\n" "Trust Feeds........." "$trust_status"
    # Show last-updated timestamp if trust data exists
    local trust_data_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/trust"
    if [[ -d "$trust_data_dir" ]]; then
        local newest_file
        newest_file=$(find "$trust_data_dir" -name "*.txt" -type f -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
        if [[ -n "$newest_file" ]]; then
            local last_updated
            last_updated=$(stat -c '%Y' "$newest_file" 2>/dev/null) || true
            if [[ -n "$last_updated" ]]; then
                printf "      %-16s %s\n" "Last updated...." "$(date -d "@$last_updated" '+%Y-%m-%d %H:%M' 2>/dev/null || echo 'unknown')"
            fi
        fi
    fi

    # Feeds — v1.241 (BUG-STATUS-THREAT-FEEDS-ACTIVE-COUNTS-SELECTED-WHILE-SWITCH-OFF): the line
    # follows the master switch and the enforcement state of the one feeds reader
    # (`nftban-core feeds status --json`, as the --json verdict does). It printed "N Active" from
    # the selected feed files even with the master switch off. Unreadable = UNKNOWN.
    local _fs_core="${NFTBAN_LIB_DIR}/bin/nftban-core" _fs_json="" _fs_line _fs_n=0 _fs_text _fs_hint
    if [[ -n "${_STATUS_FEEDS_JSON+x}" ]]; then _fs_json="$_STATUS_FEEDS_JSON"
    elif [[ -x "$_fs_core" ]]; then _fs_json=$("$_fs_core" feeds status --json 2>/dev/null) || _fs_json=""; fi
    IFS='|' read -r _fs_text _fs_hint <<<"$(_status_threat_feeds_line "$_fs_json")"
    # v1.241 U16: the row word is the feeds verdict; the helper text is the detail.
    IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" feeds)"
    printf "  %-20s %s\n" "Threat Feeds........" "${_v_st} — ${_fs_text}"
    case "$_v_st" in FAILED|UNKNOWN) [[ "$_v_why" != "$_fs_text" ]] && printf "      %-16s %s\n" "" "$_v_why" ;; esac
    if [[ -n "$_fs_hint" ]]; then printf "      %-16s %s\n" "" "$_fs_hint"; else _status_verdict_next_row "$_v_st" "$_v_next"; fi
    # v1.238 part B3: refresh state from the one reader (nftban-core feeds status): expired,
    # stale or missing snapshots, failed downloads, the API key and a failed full sync, each on
    # its own line. No thresholds here: this only prints the reader's attention list.
    if [[ -n "$_fs_json" ]]; then
        while IFS= read -r _fs_line; do
            [[ -n "$_fs_line" ]] || continue
            _fs_n=$((_fs_n + 1))
            printf "      %-16s ⚠️  %s\n" "" "$_fs_line"
        done < <(jq -r '(.attention // [])[] | .text' <<<"$_fs_json" 2>/dev/null || true)
        if [[ $_fs_n -gt 0 ]]; then
            printf "      %-16s %s\n" "" "(details: nftban feeds status)"
        fi
    fi

    # Login Monitor (v1.52.0: runs inside nftband as loginmon module)
    # v1.56.0 FIX: Check both LOGIN_ENABLED (Go daemon config) and
    #   NFTBAN_LOGIN_ALERT_ENABLED (bash alert config) — `nftban login enable` writes LOGIN_ENABLED
    # v1.240 (srv4 review F5): ONE reader, the one nftband uses (_status_loginmon_config_enabled:
    # absent LOGIN_ENABLED = enabled). The text and --json now agree; the old reader treated an
    # absent key as disabled and fell back to the shell login_alert key nftband never reads.
    # v1.241 U16: the row is the loginmon verdict (validator config/structural/runtime axes, the
    # reader status --json uses); the old ACTIVE/ENABLED strings were computed here.
    IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" loginmon)"
    printf "  %-20s %s\n" "Login Monitor......." "${_v_st} — ${_v_why}"
    _status_verdict_next_row "$_v_st" "$_v_next"
    [[ "$_v_st" == "DISABLED" ]] && printf "      %-16s %s\n" "" "(enable: nftban login enable)"

    # GeoIP (database module) - use nftban-core directly for accurate detection
    local geoip_status="NOT INSTALLED"
    local nftban_core="${NFTBAN_LIB_DIR}/bin/nftban-core"
    [[ ! -x "$nftban_core" ]] && nftban_core=$(command -v nftban-core 2>/dev/null || echo "")
    if [[ -n "$nftban_core" ]] && [[ -x "$nftban_core" ]]; then
        if "$nftban_core" geoip status >/dev/null 2>&1; then
            # Get database info from status output
            local db_info
            db_info=$("$nftban_core" geoip status 2>/dev/null | grep -i "database" | head -1 || echo "")
            if [[ -n "$db_info" ]]; then
                geoip_status="ACTIVE"
            else
                geoip_status="ACTIVE"
            fi
        else
            geoip_status="DB MISSING (run: nftban geoip update)"
        fi
    fi
    printf "  %-20s %s\n" "GeoIP..............." "$geoip_status"

    # GeoBan (country blocking module) - separate from GeoIP database
    # v1.150 HLT-08: count banned countries by the real geoban.d/50-ban-*.conf
    # files. The previous `geoban list | grep -c "BLOCKED"` never matched: the
    # list output emits "🚫 Banned Countries:" plus country lines, never the
    # token "BLOCKED", so geoban always showed DISABLED even with countries
    # actively banned. The file count mirrors nftban_geoban.sh and the exporter.
    local geoban_status="DISABLED"
    local banned_countries=0
    local _geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d"
    if [[ -d "$_geoban_dir" ]]; then
        banned_countries=$(find "$_geoban_dir" -maxdepth 1 -name '50-ban-*.conf' -type f 2>/dev/null | wc -l)
    fi
    banned_countries=${banned_countries//[^0-9]/}
    banned_countries=${banned_countries:-0}
    if [[ "$banned_countries" =~ ^[0-9]+$ ]] && [[ "$banned_countries" -gt 0 ]]; then
        geoban_status="ACTIVE ($banned_countries countries blocked)"
    fi
    # v1.241 U16: the row word is the geoban verdict (validator geoban state); the configured
    # country count above is detail only, it is not evidence of enforcement.
    IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" geoban)"
    local _gb_cc=""
    [[ "$geoban_status" != "DISABLED" ]] && _gb_cc=" · ${banned_countries} countries configured"
    printf "  %-20s %s\n" "GeoBan.............." "${_v_st} — ${_v_why}${_gb_cc}"
    _status_verdict_next_row "$_v_st" "$_v_next"
    [[ "$_v_st" == "DISABLED" && "$geoban_status" == "DISABLED" ]] && printf "      %-16s %s\n" "" "(block a country: nftban geoban ban <CC>)"

    # RBL Monitoring
    local rbl_status="DISABLED"
    local rbl_last_check=""

    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf" || true
    fi
    # v1.19.0: Source .local override (user customizations survive package updates)
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf.local" ]]; then
        # shellcheck source=/dev/null
        _source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/main.conf.local"
    fi
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
    # v1.239 (BUG-RBL-ENABLED-HAS-FIVE-READERS): the decision comes from THE shared module rule
    # (lib/module_authority.sh nftban_module_effective_enabled rbl: same files and order as above,
    # nftban_bool_is_true), not from an exact "YES" on the sourced variable — so status, health and
    # `nftban rbl status` agree on true/1/on. Unresolved = UNKNOWN, never DISABLED.
    local _rbl_rc=3
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    case "$_rbl_rc" in
        0) rbl_status="ENABLED" ;;
        1) rbl_status="DISABLED" ;;
        *) rbl_status="UNKNOWN (rbl config missing or unreadable)" ;;
    esac

    # Check last check time
    # v1.240 (BUG-RBL-STATUS-READERS-USE-LOG-DIR-WRITER-USES-CACHE-DIR): read the writer's
    # file (cmd_rbl.sh: ${NFTBAN_RBL_CACHE_DIR}/last_check, default /var/cache/nftban/rbl, set by
    # conf.d/rbl/main.conf sourced above), not /var/log/nftban/rbl. The writer stores ISO 8601
    # (date -Iseconds); an epoch value is still accepted. Unparseable = no age shown.
    local rbl_last_file="${NFTBAN_RBL_CACHE_DIR:-${NFTBAN_CACHE_DIR:-/var/cache/nftban}/rbl}/last_check"
    if [[ -f "$rbl_last_file" ]]; then
        local last_ts
        last_ts=$(cat "$rbl_last_file" 2>/dev/null)
        if [[ -n "$last_ts" && ! "$last_ts" =~ ^[0-9]+$ ]]; then
            last_ts=$(date -d "$last_ts" +%s 2>/dev/null || true)
        fi
        if [[ "$last_ts" =~ ^[0-9]+$ ]]; then
            local now_ts
            now_ts=$(date +%s)
            local rbl_age=$((now_ts - last_ts))
            if [[ $rbl_age -lt 3600 ]]; then
                rbl_last_check="$((rbl_age / 60)) min ago"
            elif [[ $rbl_age -lt 86400 ]]; then
                rbl_last_check="$((rbl_age / 3600)) hours ago"
            else
                rbl_last_check="$((rbl_age / 86400)) days ago"
            fi
            # Same STALE limit as `nftban health rbl` (48 h). v1.241 U18: only an ENABLED check is
            # expected to run; a disabled RBL keeps its last-run age without the STALE verdict.
            [[ $rbl_age -gt 172800 && "$rbl_status" == "ENABLED" ]] && rbl_last_check+=", STALE — result Unavailable"
        fi
    fi
    # v1.240 (lane rbl3): enabled with no completed check = no valid measurement.
    if [[ "$rbl_status" == "ENABLED" && -z "$rbl_last_check" ]]; then
        rbl_last_check="never — result Unavailable"
    fi

    printf "  %-21s %s" "RBL Monitoring........" "$rbl_status"
    if [[ -n "$rbl_last_check" ]]; then
        printf " (last: %s)" "$rbl_last_check"
    fi
    echo ""

    # HTTP Bot Guard (v1.20.0)
    local botguard_status="DISABLED"
    local botguard_enabled="false"
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botguard/main.conf" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botguard/main.conf" || true
    fi
    # Source .local override (user customizations survive package updates)
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botguard/main.conf.local" ]]; then
        # shellcheck source=/dev/null
        _source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botguard/main.conf.local"
    fi
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
    botguard_enabled="${HTTP_BOTGUARD_ENABLED:-false}"
    if [[ "$botguard_enabled" == "true" ]]; then
        # v1.231.0 (FU-5): two defects here, one root cause.
        #  - only the IPv4 set was probed. A readable v4 set gated the v6 read as
        #    well, so an ABSENT or unreadable http_bot_suspect6 was reported as
        #    "0v6 suspects" — a count of a set that was never successfully read.
        #  - the outer probe's failure arm claimed "sets not loaded", which is a
        #    conclusion about the ruleset drawn from a command that may have
        #    failed for any reason (nft missing, EPERM, netns).
        # Each family is now read independently, and a read that did not succeed
        # stays UNKNOWN rather than becoming 0. A set that IS readable and holds
        # no elements is still a legitimate 0.
        #
        # v1.231.0 EPIPE FAIL-TO-ZERO FIX, COMPOSED WITH THE ABOVE (see
        # cmd_botguard.sh _botguard_kernel_set_count for the full derivation).
        # The `elements = {` presence test MUST NOT be a pipeline: `grep -q`
        # exits at the first match, which is near the TOP of `nft list set`
        # output, so the producing subshell dies of SIGPIPE while writing the
        # rest. `cli/sbin/nftban` arms `set -Eeuo pipefail` for this whole
        # dispatch, so pipefail adopts 141 as the pipeline status even though
        # grep MATCHED, the `if` takes the false branch, and the count stays at
        # its initialiser. Measured threshold on this output shape: 929 elements
        # / 43,677 B. Pure-bash substring match is one process with no pipe, so
        # it is size-independent.
        #
        # The two fixes are orthogonal and BOTH are required. Without the
        # pure-bash presence test, a large READABLE set silently takes the
        # else-branch and reports its initialiser; changing that initialiser from
        # 0 to UNKNOWN would only relabel the same wrong answer. Without the
        # per-family UNKNOWN split, a set that truly could not be read still
        # publishes a fabricated 0. Read each family independently, then decide
        # presence without a short-circuiting consumer.
        local v4_suspects=UNKNOWN v6_suspects=UNKNOWN
        # v1.80.0 FIX: Only count within "elements = { }" section
        local _bg_out_v4 _bg_out_v6
        if _bg_out_v4=$(nft list set ip nftban http_bot_suspect 2>/dev/null); then
            v4_suspects=0
            if [[ "$_bg_out_v4" == *'elements = {'* ]]; then
                # `grep -o` exits 1 on zero matches and this file runs under
                # pipefail, so the pipeline fails where the set is readable but
                # holds no timed element. wc -l has already printed 0; that is a
                # KNOWN 0 (the set was read), never UNKNOWN.
                v4_suspects=$(echo "$_bg_out_v4" | sed -n '/elements = {/,/}/p' | grep -o ' timeout ' | wc -l) || v4_suspects=0
            fi
        fi
        if _bg_out_v6=$(nft list set ip6 nftban http_bot_suspect6 2>/dev/null); then
            v6_suspects=0
            if [[ "$_bg_out_v6" == *'elements = {'* ]]; then
                v6_suspects=$(echo "$_bg_out_v6" | sed -n '/elements = {/,/}/p' | grep -o ' timeout ' | wc -l) || v6_suspects=0
            fi
        fi
        if nftban_count_is_known "$v4_suspects" || nftban_count_is_known "$v6_suspects"; then
            botguard_status="ACTIVE (${v4_suspects}v4+${v6_suspects}v6 suspects)"
        else
            botguard_status="ENABLED (suspect sets UNREADABLE — FIX: systemctl restart nftband)"
        fi
    fi
    # v1.229.10 — lead with the name the operator TYPES. `nftban botguard ...` is
    # the command; the row said only "HTTP Guard", so the product name appeared
    # nowhere an operator scanning this list would see it.
    #   THE NAME AN OPERATOR TYPES MUST BE THE NAME THE REPORT PRINTS.
    # Label kept at exactly 20 chars so column alignment is unchanged.
    # v1.240 (owner 2026-12-06): plain words. The label is the name the operator types; the
    # value says ON/OFF and what the module does. botguard_status keeps the measured state.
    # v1.241 U16: the row word is the botguard verdict (ON/OFF were switch words); the measured
    # suspect counts stay as detail when the sets were read.
    local _bg_plain
    IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" botguard)"
    if [[ "$_v_st" != DISABLED && "$botguard_status" == ACTIVE* ]]; then
        _bg_plain="${_v_st} — live HTTP request protection · ${v4_suspects} IPv4 + ${v6_suspects} IPv6 addresses currently marked suspect"
    else
        _bg_plain="${_v_st} — live HTTP request protection · ${_v_why}"
    fi
    printf "  %-20s %s\n" "BotGuard............" "$_bg_plain"
    [[ "$_v_st" != ACTIVE && "$botguard_status" == ACTIVE* ]] && printf "      %-16s %s\n" "" "$_v_why"
    _status_verdict_next_row "$_v_st" "$_v_next"

    # HTTP Exploit Scanner (BotScan) — periodic access-log exploit scanner (v1.218.11 operator-truth).
    # INDEPENDENT of BotGuard: BotScan can enforce bans via blacklist_manual_* even when BotGuard is OFF.
    local botscan_enabled="false" botscan_mode="both"
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf" || true
    fi
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf.local" ]]; then
        # shellcheck source=/dev/null
        _source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/botscan/main.conf.local"
    fi
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
    botscan_enabled="${BOTSCAN_ENABLED:-false}"
    # v1.239 (BUG-BOTSCAN-CENTRAL-ACTION-MODE-NOT-READ-BY-SCANNER): the mode comes from THE reader
    # the scanner uses (lib/module_authority.sh nftban_botscan_action_mode_resolve), not from the
    # variables sourced above, so status cannot show a mode the scanner does not apply.
    local _bs_r="" _bs_m="both" _bs_v="" _bs_src="" _bs_st=""
    if declare -F nftban_botscan_action_mode_resolve >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _bs_r="$(nftban_botscan_action_mode_resolve)" || _bs_r=""
    fi
    [[ -n "$_bs_r" ]] && IFS=$'\t' read -r _bs_m _bs_v _bs_src _bs_st <<<"$_bs_r"
    [[ -n "$_bs_r" ]] || _bs_m="UNKNOWN"
    botscan_mode="$_bs_m"
    [[ "$_bs_st" == "invalid" ]] && botscan_mode="$_bs_v"
    # v1.240 (owner 2026-12-06, srv4 output: "I understand nothing from this"): the BotScan rows
    # are written in plain words, one fact per row. The previous single row mixed the scheduler
    # (timer), the action mode, the last scan's coverage, an enforcement-evidence verdict and
    # three counters, and printed the health token twice. Now:
    #   header        ON/OFF · what BotScan does when it detects something · timer (scheduling only)
    #   Action        the action mode in words, raw value kept as (action=<mode>)
    #   Current boot  only when the last recorded scan is older than this boot
    #   Last recorded scan  when, and how long it took
    #   Scan coverage ONE description of that scan's result; the raw health token once, in [ ]
    #   Bans recorded only when the action mode bans (never next to alert mode)
    #   Details       the command with the full picture
    # The run-state counters (bans_emitted_total, signals_emitted_total, budget_hit_total) are NOT
    # shown here: bans_emitted is incremented for every ban DECISION, including alert-mode
    # "would ban" records (core/nftban_botscan.sh nftban_botscan_analyze), and accumulated over
    # every recorded scan (core/nftban_botscan_adaptive.sh nftban_botscan_record_runstate), so
    # "bans N" was neither "bans" nor recent. --json and `nftban health` keep the raw states.
    if [[ "$botscan_enabled" != "true" ]]; then
        IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" botscan)"
        printf "  %-20s %s\n" "BotScan............." "${_v_st} — periodic web access-log scanning · ${_v_why}"
        _status_verdict_next_row "$_v_st" "$_v_next"
    else
        local botscan_timer="stopped" _bs_tw="Timer stopped"
        if systemctl is-active nftban-botscan.timer &>/dev/null; then
            botscan_timer="active"; _bs_tw="Timer active"
        fi
        local _bs_aw="" _bs_al="" _bs_bans=0
        case "$_bs_m" in
            alert)
                _bs_aw="Alerts only"
                _bs_al="Alerts only — BotScan records detections and is not set to ban (action=alert)" ;;
            ban|both)
                _bs_aw="Bans"; _bs_bans=1
                _bs_al="Bans — BotScan bans the source address of each detection (action=${botscan_mode})" ;;
            invalid)
                _bs_aw="CONFIG ERROR"
                _bs_al="CONFIG ERROR: invalid BOTSCAN_ACTION_MODE in ${_bs_src} (action=${botscan_mode}; accepted: alert, ban, both) — BotScan does NOT ban until this is fixed" ;;
            paused)
                _bs_aw="Bans paused"
                _bs_al="ENFORCEMENT PAUSED — the scanner cannot read ${_bs_src} (check its permissions); BotScan does not ban; existing bans remain active" ;;
            *)
                _bs_aw="Action unknown"
                _bs_al="UNKNOWN — the action mode could not be read (lib/module_authority.sh not loadable)" ;;
        esac
        # v1.241 U16: the header word is the botscan verdict (was ON).
        IFS='|' read -r _v_st _v_why _v_next <<<"$(_status_verdict_pick "$_vd" botscan)"
        printf "  %-20s %s\n" "BotScan............." "${_v_st} · ${_bs_aw} · ${_bs_tw}"
        case "$_v_st|$_v_next" in "UNKNOWN|-"|"NOT APPLICABLE|"*|"INACTIVE|"*) printf "  %-20s %s\n" "" "$_v_why" ;; esac
        _status_verdict_next_row "$_v_st" "$_v_next"
        printf "  %-20s %s\n" "  Action............" "$_bs_al"

        local _bs_rs="${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json"
        local _bs_line="" _bs_hs="" _bs_ts="" _bs_dur="" _bs_fs="" _bs_fd=""
        if [[ ! -e "$_bs_rs" ]]; then
            if [[ "$botscan_timer" == "active" ]]; then
                printf "  %-20s %s\n" "  Last recorded scan" "None yet — the first scan runs when the timer fires"
            else
                printf "  %-20s %s\n" "  Last recorded scan" "None — the timer is stopped, so no scan is scheduled$([[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]] || printf ' (see: nftban timers)')"
            fi
        elif [[ ! -r "$_bs_rs" ]] || ! command -v jq &>/dev/null; then
            printf "  %-20s %s\n" "  Last recorded scan" "UNKNOWN — run-state UNREADABLE (${_bs_rs}: no read access or jq missing)"
        else
            # v1.235 (BUG-STATUS-ABORTS-ON-DAMAGED-BOTSCAN-RUNSTATE): one guarded read; a
            # damaged run-state is SHOWN as such, never aborts status, never skipped.
            _bs_line=$(jq -r '[(.health_state//"UNKNOWN"), (.last_run_ts//0), (.last_duration_sec//0), (.vhosts_scanned//0), (.vhosts_deferred//0)] | map(tostring) | join("|")' "$_bs_rs" 2>/dev/null) || _bs_line=""
            if [[ -z "$_bs_line" ]]; then
                printf "  %-20s %s\n" "  Last recorded scan" "UNKNOWN — run-state UNREADABLE (${_bs_rs}: not valid JSON); scan coverage is unknown"
            else
                IFS='|' read -r _bs_hs _bs_ts _bs_dur _bs_fs _bs_fd <<<"$_bs_line"
                local _bs_now _bs_age="" _bs_up="" _bs_before_boot=0 _bs_when=""
                _bs_now=$(date +%s)
                if [[ "$_bs_ts" =~ ^[0-9]+$ ]] && [[ "$_bs_ts" -gt 0 ]]; then
                    _bs_age=$(( _bs_now - _bs_ts ))
                    [[ "$_bs_age" -lt 0 ]] && _bs_age=0
                    # Boot time = now - /proc/uptime, as the exporters and the banner read it.
                    _bs_up=$(_status_uptime_seconds)
                    if [[ "$_bs_up" =~ ^[0-9]+$ ]] && [[ "$_bs_ts" -lt $(( _bs_now - _bs_up )) ]]; then
                        _bs_before_boot=1
                    fi
                fi
                [[ "$_bs_dur" =~ ^[0-9]+$ ]] || _bs_dur="?"
                if [[ -z "$_bs_age" ]]; then
                    _bs_when="UNKNOWN — the run-state carries no scan time"
                elif [[ "$_bs_before_boot" -eq 1 ]]; then
                    if [[ "$botscan_timer" == "active" ]]; then
                        printf "  %-20s %s\n" "  Current boot......" "Awaiting first recorded scan"
                    else
                        printf "  %-20s %s\n" "  Current boot......" "No scan this boot — the timer is stopped (see: nftban timers)"
                    fi
                    _bs_when="Before reboot · $(_status_age_human "$_bs_age") ago · duration ${_bs_dur}s"
                else
                    _bs_when="$(_status_age_human "$_bs_age") ago · duration ${_bs_dur}s"
                fi
                printf "  %-20s %s\n" "  Last recorded scan" "$_bs_when"
                [[ "$_bs_fs" =~ ^[0-9]+$ ]] || _bs_fs=0
                [[ "$_bs_fd" =~ ^[0-9]+$ ]] || _bs_fd=0
                local _bs_files="" _bs_cov=""
                [[ $(( _bs_fs + _bs_fd )) -gt 0 ]] && _bs_files="read ${_bs_fs} of $(( _bs_fs + _bs_fd )) log file(s); "
                case "$_bs_hs" in
                    OK_SCANNED_NO_BOTS)    _bs_cov="Full — ${_bs_files}nothing suspicious found" ;;
                    OK_SCANNED_BOTS_FOUND) _bs_cov="Full — ${_bs_files}detections recorded (see: nftban botscan status)" ;;
                    OK_NO_NEW_INPUT)       _bs_cov="Full — no new web requests since the scan before it" ;;
                    OK_NEW_LINES_HARMLESS) _bs_cov="Full — ${_bs_files}new web requests, all harmless" ;;
                    DEGRADED_BUDGET_HIT)   _bs_cov="Partial — that scan reached its time limit; ${_bs_files}the next scan starts with the files not read" ;;
                    DEGRADED_*)            _bs_cov="$(_status_botscan_cause "$_bs_hs")"
                                           if [[ -n "$_bs_cov" ]]; then _bs_cov="Partial — ${_bs_cov}"
                                           else _bs_cov="Partial — some log sources were not scanned in that run"; fi ;;
                    NO_INPUT_*)            _bs_cov="None — no readable web access log was found in that run" ;;
                    ERROR_*)               _bs_cov="Unknown — that scan failed before it finished (see: nftban botscan logs)" ;;
                    DISABLED_BY_CONFIG)    _bs_cov="None — BotScan was disabled when that run was recorded" ;;
                    *)                     _bs_cov="Unknown — the scan result was not recorded" ;;
                esac
                printf "  %-20s %s\n" "  Scan coverage....." "${_bs_cov} [${_bs_hs:-UNKNOWN}]"
            fi
        fi
        # Ban evidence is shown ONLY when the action mode bans (owner rule: never next to alert).
        # botscan_ban_evidence.jsonl is the daemon's durable per-ban record
        # (internal/botguard/botscan_truth.go): present = BotScan bans reached the daemon.
        # v1.242 STATUS-BANS-RECORDED: nftband creates the file with the first ban, and v1.241 moved
        # it from botguard/ to state/. An absent or unreadable file is UNKNOWN, never "None".
        if [[ "$_bs_bans" -eq 1 ]]; then
            local _bs_dd="${NFTBAN_DATA_DIR:-/var/lib/nftban}" _bs_bw=""
            local _bs_ev="$_bs_dd/state/botscan_ban_evidence.jsonl" _bs_old="$_bs_dd/botguard/botscan_ban_evidence.jsonl"
            if [[ -s "$_bs_ev" ]]; then
                _bs_bw="Yes — BotScan bans are on record"
            elif [[ -r "$_bs_ev" ]]; then
                _bs_bw="None recorded — normal when no attack has needed a ban"
            elif [[ -e "$_bs_ev" || ( -d "$_bs_dd/state" && ! -x "$_bs_dd/state" ) ]]; then
                _bs_bw="UNKNOWN — this account cannot read the ban record ($_bs_ev)"
            elif [[ -s "$_bs_old" ]]; then
                _bs_bw="UNKNOWN — no ban record since the update to v1.241; the older record is $_bs_old"
            else
                _bs_bw="UNKNOWN — there is no ban record yet (it starts with the first BotScan ban)"
            fi
            printf "  %-20s %s\n" "  Bans recorded....." "$_bs_bw"
        fi
        printf "  %-20s %s\n" "  Details..........." "nftban botscan status"
    fi
    # end of the BotScan rows (two modules: BotGuard disabled != BotScan disabled)

    # Tunnel Suspicion (v1.30.0)
    local tunnel_status="DISABLED"
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf" || true
    fi
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf.local" ]]; then
        # shellcheck source=/dev/null
        _source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf.local"
    fi
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
    if [[ "${NFTBAN_TUNNEL_ENABLED:-NO}" == "YES" ]]; then
        local tunnel_high=0 tunnel_med=0
        local tunnel_state_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/tunnel"
        if [[ -d "$tunnel_state_dir" ]]; then
            for _sf in "${tunnel_state_dir}"/*.state; do
                [[ ! -f "$_sf" ]] && continue
                local _lvl
                _lvl=$(head -1 "$_sf" 2>/dev/null | cut -d'|' -f3)
                case "$_lvl" in
                    HIGH) tunnel_high=$((tunnel_high + 1)) ;;
                    MEDIUM) tunnel_med=$((tunnel_med + 1)) ;;
                esac
            done
        fi
        if [[ $tunnel_high -gt 0 ]]; then
            tunnel_status="ACTIVE (H:${tunnel_high} M:${tunnel_med}) advisory-only"
        elif [[ $tunnel_med -gt 0 ]]; then
            tunnel_status="ACTIVE (M:${tunnel_med}) advisory-only"
        else
            tunnel_status="ENABLED (advisory-only)"
        fi
    fi
    printf "  %-20s %s\n" "Tunnel Suspicion...." "$tunnel_status"

    # Metrics Database
    local metrics_db_status="NOT INSTALLED"
    local prom_running=false vm_running=false
    # Use distro abstraction layer for service names (with fallback if not loaded)
    local prometheus_service victoriametrics_service
    prometheus_service=$(nftban_distro_get_service prometheus 2>/dev/null || echo "prometheus")
    victoriametrics_service=$(nftban_distro_get_service victoriametrics 2>/dev/null || echo "victoriametrics")
    _unit_is_active "$prometheus_service" && prom_running=true
    _unit_is_active "$victoriametrics_service" && vm_running=true
    if [[ "$prom_running" == "true" ]]; then
        metrics_db_status="Prometheus (running)"
    elif [[ "$vm_running" == "true" ]]; then
        metrics_db_status="VictoriaMetrics (running)"
    elif systemctl list-unit-files "${prometheus_service}.service" "${victoriametrics_service}.service" --no-legend 2>/dev/null | grep -E >/dev/null "^(${prometheus_service}|${victoriametrics_service}).service"; then
        metrics_db_status="INSTALLED (stopped)"
    fi
    printf "  %-20s %s\n" "Metrics DB.........." "$metrics_db_status"

    # Metrics Exporter
    local metrics_exp_status="NOT INSTALLED"
    if _unit_is_active nftban-unified-exporter.timer || \
       _unit_is_active nftban-unified-exporter.service; then
        metrics_exp_status="ACTIVE"
    elif systemctl list-unit-files 'nftban-unified-exporter*' --no-legend 2>/dev/null | grep >/dev/null "nftban-unified-exporter"; then
        metrics_exp_status="INACTIVE"
    fi
    printf "  %-20s %s\n" "Metrics Exporter...." "$metrics_exp_status"

    # Zabbix Exporter (v1.3.0)
    local zabbix_status="NOT CONFIGURED"
    # Load Zabbix config
    local zabbix_conf="${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf"
    local zabbix_local="${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf.local"
    [[ -f "$zabbix_conf" ]] && source "$zabbix_conf" 2>/dev/null || true
    _source_local "$zabbix_local"
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay

    if [[ "${NFTBAN_ZABBIX_ENABLED:-false}" =~ ^([Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1|[Oo][Nn])$ ]]; then
        if _unit_is_active nftban-unified-exporter.timer; then
            zabbix_status="ACTIVE (${NFTBAN_ZABBIX_SERVER:-unconfigured})"
        else
            zabbix_status="ENABLED (timer inactive)"
        fi
        # Check transport binary availability
        if ! command -v zabbix_sender &>/dev/null && ! command -v nc &>/dev/null && ! command -v ncat &>/dev/null; then
            zabbix_status+=" [NO TRANSPORT]"
        fi
    elif [[ -f "$zabbix_conf" ]]; then
        zabbix_status="DISABLED"
    fi
    printf "  %-20s %s\n" "Zabbix Exporter....." "$zabbix_status"

    # Generic Connectors (v1.3.0)
    local connector_status="NOT CONFIGURED"
    local connectors_conf="${NFTBAN_CONFIG_DIR}/conf.d/connectors.conf"
    local connectors_local="${NFTBAN_CONFIG_DIR}/conf.d/connectors.conf.local"
    [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf" ]] && source "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf" 2>/dev/null || true
    _source_local "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf.local"
    [[ -f "$connectors_conf" ]] && source "$connectors_conf" 2>/dev/null || true
    _source_local "$connectors_local"
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay

    # v1.240 BUG-HEALTH-CONNECTORS-CHECK-READS-UNUSED-KEYS (same reader class): this read
    # NFTBAN_CONNECTOR_ENABLED / NFTBAN_CONNECTOR_*_ENABLED, keys nothing else uses. The exporter
    # sends the enabled files in ${NFTBAN_CONFIG_DIR}/connectors/ when NFTBAN_EXPORT_CONNECTORS=true.
    local connector_count=0 _cf
    for _cf in "${NFTBAN_CONFIG_DIR}/connectors"/*.conf; do
        [[ -r "$_cf" ]] || continue
        grep -qsE '^[[:space:]]*CONNECTOR_ENABLED="?true"?[[:space:]]*$' "$_cf" && connector_count=$((connector_count + 1))
    done
    if [[ "${NFTBAN_EXPORT_CONNECTORS:-false}" == "true" ]]; then
        if _unit_is_active nftban-unified-exporter.timer; then
            connector_status="ACTIVE ($connector_count connectors)"
        else
            connector_status="ENABLED ($connector_count connectors, timer inactive)"
        fi
    elif [[ $connector_count -gt 0 ]]; then
        connector_status="DISABLED ($connector_count enabled connectors not sent: NFTBAN_EXPORT_CONNECTORS=false)"
    elif [[ -f "$connectors_conf" ]]; then
        connector_status="DISABLED"
    fi
    printf "  %-20s %s\n" "Connectors.........." "$connector_status"
    echo ""
}

_status_section_health() {
    # ─────────────────────────────────────────────────────────────────────
    # HEALTH
    # ─────────────────────────────────────────────────────────────────────
    local protection_state="$1"
    local quiet_mode="$2"
    local _hc_mod_lines="${3:-}"

    echo "HEALTH"
    echo "───────────────────────────────────────────────────────────────"

    # Read from health cache (written by nftban-health.timer)
    local health_status="" _hc_line _hc_age
    _hc_line=$(_status_health_cache_read)
    health_status="${_hc_line%|*}"
    _hc_age="${_hc_line##*|}"

    # v1.241 (SB1/SB2, owner): this line reports the recorded health result only. No result is
    # UNKNOWN, never taken from the enforcement state, and an ERROR stays ERROR while the
    # firewall is PROTECTED (enforcement is the State line).
    local _hc_recorded=1
    [[ -n "$health_status" ]] || { health_status="UNKNOWN"; _hc_recorded=0; }
    # v1.153 UX-A6: this is the HEALTH section's own roll-up, not a second
    # authoritative posture verdict. Label it "Health" so the authoritative
    # firewall posture is stated once (in the State line), and the health
    # roll-up reads as diagnostics rather than a competing PROTECTED claim.
    # v1.198.2 PR-B (BUG-HEALTH-VERDICT-IGNORES-FW-TRANSITION-CRITICAL): read the
    # transition harm counters BEFORE the Health roll-up so a CRITICAL alarm
    # qualifies it — the Health line must not read clean/green beside the 🔴
    # CRITICAL "FW Transition" line below. Cheap persisted read (sed, jq-free).
    local _fthf="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/firewall_transition_health.json" _fth_crit=0
    if [[ -r "$_fthf" ]]; then
        local _qf _qt _qb
        _qf=$(sed -n 's/.*"floor_breach_count"[: ]*\([0-9]*\).*/\1/p' "$_fthf" | head -1)
        _qt=$(sed -n 's/.*"table_absent_while_committed_count"[: ]*\([0-9]*\).*/\1/p' "$_fthf" | head -1)
        _qb=$(sed -n 's/.*"blacklist_empty_during_refresh_count"[: ]*\([0-9]*\).*/\1/p' "$_fthf" | head -1)
        (( ${_qf:-0} > 0 || ${_qt:-0} > 0 || ${_qb:-0} > 0 )) && _fth_crit=1
    fi
    local _health_render="$health_status"
    # v1.241 UX-12: a recorded result older than the daily health timer's bound is shown
    # with its age, so an old PROTECTED is not read as the state now.
    if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
        _health_render="not checked: NFTBan is switched off"
    elif [[ $_hc_recorded -eq 0 ]]; then
        _health_render="UNKNOWN (no health check result recorded)"
    elif ! _status_health_cache_fresh "$_hc_age"; then
        if [[ "$_hc_age" =~ ^[0-9]+$ ]]; then
            _health_render="${_health_render} (as of $(_status_age_human "$_hc_age") ago; not refreshed by the daily health check — run: nftban health check --cache-status)"
        else
            _health_render="${_health_render} (age unknown; run: nftban health check --cache-status)"
        fi
    fi
    # v1.242: the recorded word is not the state now: name the modules in use that do not work now.
    local _hc_now=""
    [[ -z "${_hc_mod_lines:-}" ]] || _hc_now=$(_status_modules_not_working_now <<<"$_hc_mod_lines")
    if [[ -n "$_hc_now" && $_hc_recorded -eq 1 ]]; then
        if _status_health_cache_fresh "$_hc_age"; then
            _health_render="${_health_render} (as of $(_status_age_human "$_hc_age") ago)"
        fi
        _health_render="${_health_render} — this is the last recorded result; now: ${_hc_now} — run: nftban health"
    elif [[ -n "$_hc_now" ]]; then
        _health_render="${_health_render}; now: ${_hc_now} — run: nftban health"
    # v1.242: a recorded UNKNOWN = the last health check could not read every module state.
    elif [[ "$health_status" == UNKNOWN && $_hc_recorded -eq 1 ]]; then
        _health_render="${_health_render} — a module state could not be read; run: nftban health"
    fi
    (( _fth_crit == 1 )) && _health_render="${_health_render} — ⚠ firewall-transition alarm (see FW Transition)"
    nftban_kv "Health" "$_health_render"

    # v1.242: upkeep warnings are not part of the health word; --json names them too.
    local _hk=""
    if _hk=$(_status_housekeeping_run); then
        [[ -z "$_hk" ]] || nftban_kv "Housekeeping" "⚠ ${_hk%%|*}: ${_hk#*|} (not a protection fault; details: nftban health diagnostics)"
    else
        nftban_kv "Housekeeping" "UNKNOWN (the checks could not be run)"
    fi

    # v1.192.1 PR-B: firewall transition health (harm-keyed; cadence never alarms).
    # Reads persisted counters only (cheap, no live nft probe here).
    local _fth_file="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/firewall_transition_health.json"
    if [[ -r "$_fth_file" ]]; then
        local _fsvc _ffloor _ftbl _fbl _fna _fatomic _fth_ok=1
        if command -v jq >/dev/null 2>&1; then
            # v1.235: one guarded read. Six bare $(jq ...) reads aborted status under
            # errexit on a damaged file, and where they did not abort, empty values
            # defaulted to 0 below and rendered "OK" from a file nobody could read.
            local _fth_line=""
            _fth_line=$(jq -r '[(.service_port_breach_count // 0), (.floor_breach_count // 0), (.table_absent_while_committed_count // 0), (.blacklist_empty_during_refresh_count // 0), (.non_atomic_rebuild_count // 0), (if has("last_rebuild_atomic") then .last_rebuild_atomic else true end)] | map(tostring) | join("|")' "$_fth_file" 2>/dev/null) || _fth_line=""
            if [[ -n "$_fth_line" ]]; then
                IFS='|' read -r _fsvc _ffloor _ftbl _fbl _fna _fatomic <<<"$_fth_line"
            else
                _fth_ok=0
            fi
        else
            _fsvc=$(sed -n 's/.*"service_port_breach_count"[: ]*\([0-9]*\).*/\1/p' "$_fth_file" | head -1)
            _ffloor=$(sed -n 's/.*"floor_breach_count"[: ]*\([0-9]*\).*/\1/p' "$_fth_file" | head -1)
            _ftbl=$(sed -n 's/.*"table_absent_while_committed_count"[: ]*\([0-9]*\).*/\1/p' "$_fth_file" | head -1)
            _fbl=$(sed -n 's/.*"blacklist_empty_during_refresh_count"[: ]*\([0-9]*\).*/\1/p' "$_fth_file" | head -1)
            _fna=$(sed -n 's/.*"non_atomic_rebuild_count"[: ]*\([0-9]*\).*/\1/p' "$_fth_file" | head -1)
            _fatomic=$(sed -n 's/.*"last_rebuild_atomic"[: ]*\([a-z]*\).*/\1/p' "$_fth_file" | head -1)
        fi
        _fsvc=${_fsvc:-0}; _ffloor=${_ffloor:-0}; _ftbl=${_ftbl:-0}; _fbl=${_fbl:-0}; _fna=${_fna:-0}
        # A non-numeric count would be evaluated as a variable name below.
        local _fv
        for _fv in "$_fsvc" "$_ffloor" "$_ftbl" "$_fbl" "$_fna"; do
            [[ "$_fv" =~ ^[0-9]+$ ]] || _fth_ok=0
        done
        if (( _fth_ok == 0 )); then
            nftban_kv "FW Transition" "UNKNOWN (state file unreadable: ${_fth_file})"
        elif (( _ffloor > 0 || _ftbl > 0 || _fbl > 0 )); then
            nftban_kv "FW Transition" "🔴 CRITICAL (floor=$_ffloor table=$_ftbl blacklist=$_fbl)"
        elif (( _fsvc > 0 || _fna > 0 )); then
            nftban_kv "FW Transition" "⚠️  DEGRADED (service_port_breach=$_fsvc non_atomic=$_fna)"
        else
            nftban_kv "FW Transition" "🟢 OK (atomic=$_fatomic)"
        fi
    fi

    # Check binary integrity (show warning if corrupted)
    local binary_warning
    binary_warning=$(_status_check_binaries 2>&1) || true   # 1 = a damaged program: named below
    if [[ -n "$binary_warning" ]]; then
        # Display each warning line
        while IFS= read -r warning_line; do
            if [[ -n "$warning_line" ]]; then
                printf "  %-20s %s\n" "Binary Integrity...." "$warning_line"
            fi
        done <<< "$binary_warning"
    fi

    # ==========================================================================
    # Memory Protection Status (only show if notable)
    # ==========================================================================
    local protection_file="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/protection.json"
    local permanent_bans_file="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/permanent_bans.json"

    # Check memory pressure level from cgroup (v2)
    local pressure_file="/sys/fs/cgroup/system.slice/nftband.service/memory.pressure"
    local memory_pressure=0
    local pressure_level="normal"
    if [[ -f "$pressure_file" ]]; then
        memory_pressure=$(awk '/^some/ {gsub(/avg10=/, ""); printf "%.0f", $2}' "$pressure_file" 2>/dev/null || echo "0")
        if [[ $memory_pressure -gt 80 ]]; then
            pressure_level="critical"
        elif [[ $memory_pressure -gt 50 ]]; then
            pressure_level="high"
        elif [[ $memory_pressure -gt 25 ]]; then
            pressure_level="warning"
        fi
    fi

    # Show memory pressure if not normal
    if [[ "$pressure_level" != "normal" ]]; then
        local pressure_icon="⚠️"
        [[ "$pressure_level" == "critical" ]] && pressure_icon="🔴"
        [[ "$pressure_level" == "high" ]] && pressure_icon="🟠"
        printf "  %-20s %s %s (%d%%)\n" "Memory Pressure....." "$pressure_icon" "$pressure_level" "$memory_pressure"
    fi

    # Check if memory protection is active (feeds/geoban skipped)
    local feeds_skipped geoban_skipped
    IFS=' ' read -r feeds_skipped geoban_skipped < <(nftban_protection_skips "$protection_file") || true
    if [[ "$feeds_skipped" == "true" || "$geoban_skipped" == "true" ]]; then
        local skipped_items=""
        [[ "$feeds_skipped" == "true" ]] && skipped_items="feeds"
        [[ "$geoban_skipped" == "true" ]] && skipped_items="${skipped_items:+$skipped_items+}geoban"
        printf "  %-20s 💾 Active (%s skipped)\n" "Memory Protection..." "$skipped_items"
    elif [[ "$feeds_skipped" != "false" ]]; then
        printf "  %-20s %s\n" "Memory Protection..." "UNKNOWN — $protection_file could not be read"
    fi

    # Count permanent bans if any exist. v1.242: a file that could not be read is UNKNOWN; it had no row.
    local perm_count protected_count
    IFS=' ' read -r perm_count protected_count < <(nftban_permanent_ban_counts "$permanent_bans_file") || true
    if [[ ! "$perm_count" =~ ^[0-9]+$ ]]; then
        printf "  %-20s %s\n" "Permanent Bans......" "UNKNOWN — $permanent_bans_file could not be read"
    elif [[ "$perm_count" -gt 0 && "$protected_count" -gt 0 ]]; then
        printf "  %-20s %d (%d protected)\n" "Permanent Bans......" "$perm_count" "$protected_count"
    elif [[ "$perm_count" -gt 0 ]]; then
        printf "  %-20s %d\n" "Permanent Bans......" "$perm_count"
    fi

    # Quick security hardening check (systemd NoNewPrivileges)
    local security_issues=0
    local systemd_unit_paths=("/etc/systemd/system" "/usr/lib/systemd/system" "/lib/systemd/system")
    for unit_path in "${systemd_unit_paths[@]}"; do
        if [[ -d "$unit_path" ]]; then
            # Count service files with NoNewPrivileges=false (security weakness)
            local count
            count=$(find "$unit_path" -maxdepth 1 -name 'nftban*.service' -type f \
                    -exec grep -l '^\s*NoNewPrivileges\s*=\s*false\s*$' {} + 2>/dev/null | wc -l) || count=0
            security_issues=$((count + 0))  # Ensure numeric
            [[ $security_issues -gt 0 ]] && break || true
        fi
    done

    local security_status="PROTECTED"
    if [[ $security_issues -gt 0 ]]; then
        security_status="${security_issues} systemd issue(s)"
    fi

    # Get posture status + details (SSH, sudo, systemd, config integrity, MAC)
    local posture_status="PROTECTED"
    local posture_details=""
    local posture_mac_verdict="INFO"
    local posture_mac_summary=""
    local posture_mac_system="none"
    local posture_time_sync="unknown" posture_time_summary="" posture_time_hint=""
    if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_report_data.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/lib/nftban_report_data.sh" 2>/dev/null || true
        if declare -f _collect_posture_info &>/dev/null; then
            declare -A _posture_data
            _collect_posture_info _posture_data 2>/dev/null || true
            posture_status="${_posture_data[POSTURE_STATUS]:-OK}"
            posture_details="${_posture_data[POSTURE_DETAILS]:-}"
            # v1.158: compact MAC posture row (advisory-only). Shown when a MAC
            # system applies (PASS or WARN); the WARN already feeds the advisory
            # count + posture_details via the collector, so here we only surface a
            # terse PASS row. N/A (no MAC system) shows nothing.
            posture_mac_verdict="${_posture_data[POSTURE_MAC_VERDICT]:-INFO}"
            posture_mac_summary="${_posture_data[POSTURE_MAC_SUMMARY]:-}"
            posture_mac_system="${_posture_data[POSTURE_MAC_SYSTEM]:-none}"
            # v1.239: time sync row. NOT synchronized already feeds the advisory
            # count + posture_details; OK and UNKNOWN rows are printed below.
            posture_time_sync="${_posture_data[POSTURE_TIME_SYNC]:-unknown}"
            posture_time_summary="${_posture_data[POSTURE_TIME_SUMMARY]:-}"
            posture_time_hint="${_posture_data[POSTURE_TIME_HINT]:-}"
            unset _posture_data
        fi
    fi

    # Combine into single posture line
    local combined_posture="PROTECTED"
    if [[ "$security_status" != "PROTECTED" || "$posture_status" != "PROTECTED" ]]; then
        combined_posture=""
        [[ "$security_status" != "PROTECTED" ]] && combined_posture="$security_status"
        if [[ "$posture_status" != "PROTECTED" ]]; then
            [[ -n "$combined_posture" ]] && combined_posture+=", "
            combined_posture+="$posture_status"
        fi
    fi

    if [[ "$combined_posture" == "PROTECTED" ]]; then
        printf "  %-20s ✅ %s\n" "Security Posture...." "$combined_posture"
    else
        printf "  %-20s ⚠️  %s\n" "Security Posture...." "$combined_posture"
        # Show what the advisories are so the user knows what to fix
        if [[ -n "$posture_details" ]]; then
            # Split semicolon-separated details into individual lines
            local IFS=';'
            for detail in $posture_details; do
                detail="${detail# }"  # trim leading space
                [[ -n "$detail" ]] && printf "      → %s\n" "$detail"
            done
            unset IFS
        fi
    fi

    # v1.158: terse MAC posture row. A WARN is already surfaced above (it feeds
    # posture_details + the advisory count). Here we add a quiet PASS row so the
    # operator can see MAC is actually enforcing; N/A (no MAC system) prints
    # nothing to avoid noise on hosts without that MAC system.
    if [[ "$posture_mac_system" != "none" && "$posture_mac_verdict" == "PASS" && -n "$posture_mac_summary" ]]; then
        printf "      → MAC: %s\n" "$posture_mac_summary"
    fi

    # v1.239: time sync. The NOT-synchronized advisory is printed above with the
    # other details; here: its next-step command, or the OK / UNKNOWN row.
    if [[ "$posture_time_sync" == "no" ]]; then
        [[ -n "$posture_time_hint" ]] && printf "      → Check time sync: %s\n" "$posture_time_hint"
    elif [[ -n "$posture_time_summary" ]]; then
        printf "      → %s\n" "$posture_time_summary"
    fi

    # Show hints if not OK (only in non-quiet mode)
    if [[ $quiet_mode -eq 0 ]] && { [[ "$health_status" != "PROTECTED" ]] || [[ "$combined_posture" != "PROTECTED" ]]; }; then
        echo "      → Details: nftban health check"
    fi
    echo ""
}

_status_section_communication() {
    # A2b: read-only central-comms summary from A2a-produced state (sends nothing).
    if ! declare -F nftban_mail_status_summary >/dev/null 2>&1 && [[ -f "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" 2>/dev/null || true
    fi
    declare -F nftban_mail_status_summary >/dev/null 2>&1 || return 0
    # Passive detection: status never runs a transport probe (v1.235; `sendmail -bv` queues mail).
    local transport; transport="$(nftban_mail_detect_mta --passive 2>/dev/null || echo none)"
    echo ""
    echo "COMMUNICATION"
    printf "  %-21s %s\n" "Transport............" "$transport (detected)"
    printf "  %-21s %s\n" "Delivery............." "not verified here (run: nftban mail test)"
    # recipient / spool depth+age / last success / last failure (all A2a state, sanitized)
    nftban_mail_status_summary 2>/dev/null
    return 0
}

_status_section_activity() {
    # ─────────────────────────────────────────────────────────────────────
    # RECENT ACTIVITY
    # ─────────────────────────────────────────────────────────────────────
    echo "RECENT ACTIVITY"
    echo "───────────────────────────────────────────────────────────────"

    # v1.240 (srv4 review F2): a real 24-hour window (date AND time), shared with --json.
    # The day-granular compare used here before counted from yesterday 00:00 (up to 48 h).
    local bans_24h unbans_24h
    bans_24h=$(_status_ban_log_count_24h BANNED)
    unbans_24h=$(_status_ban_log_count_24h UNBANNED)

    printf "  %-20s %s\n" "Bans (24h).........." "$bans_24h"
    printf "  %-20s %s\n" "Unbans (24h)........" "$unbans_24h"
    echo ""
}

_status_section_timers() {
    # ─────────────────────────────────────────────────────────────────────
    # TIMERS
    # ─────────────────────────────────────────────────────────────────────
    local quiet_mode="$1"

    echo "TIMERS"
    echo "───────────────────────────────────────────────────────────────"
    if [[ "${_STATUS_NOT_ACTIVE:-0}" == 1 ]]; then
        nftban_kv "Active timers" "none (NFTBan is switched off; 'nftban enable' starts them)"
        echo ""
        return 0
    fi

    # Define all NFTBan timers with their descriptions
    local -A timer_desc=(
        ["nftban-health.timer"]="Health check"
        ["nftban-maintenance.timer"]="Maintenance tasks"
        ["nftban-unified-exporter.timer"]="Unified metrics export"
        ["nftban-core-feeds.timer"]="Threat feeds update"
        ["nftban-core-geoip.timer"]="GeoIP database update"
        ["nftban-watchdog.timer"]="System watchdog"
        ["nftban-queue.timer"]="Queue processing"
        ["nftban-suricata-update.timer"]="Suricata rules update"
        ["nftban-snapshot.timer"]="Snapshot creation"
        ["nftban-rbl-check.timer"]="RBL Check"
        ["nftban-tunnel.timer"]="Tunnel suspicion scan"
        ["nftban-pro-inventory.timer"]="Pro inventory collection"
        ["nftban-pro-license.timer"]="Pro license check"
        ["nftban-update-check.timer"]="Daily update check"
        ["nftban-update-apply.timer"]="Weekly auto-update apply"
    )

    local timer_count=0
    local timer_active=0
    local timer_output=""
    # v1.153 UX-A2: partition timers into CORE (always-on, must run) vs
    # OPTIONAL (config-gated, off by design) so the summary stops reading the
    # bare "8 / 16" as a 50% failure. The core set mirrors the always-enabled
    # timers in lib/service_control.sh (health, maintenance, watchdog + the
    # default-on geoip). FAILED counts only core timers that are enabled but
    # not active — an optional disabled timer is not a failure.
    local -A core_timer=(
        ["nftban-health.timer"]=1
        ["nftban-maintenance.timer"]=1
        ["nftban-watchdog.timer"]=1
        ["nftban-core-geoip.timer"]=1
    )
    local core_installed=0 core_active=0
    local optional_installed=0 optional_disabled=0
    local timer_failed=0
    # v1.241 (row 511): the timer class (opt-in label) comes from cmd_timers.sh, the CLI copy of
    # the installer's classification; failed core timers are named in the hint.
    local -a core_failed_names=()
    if ! declare -F nftban_timer_class >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/cli/cmd_timers.sh" >/dev/null 2>&1 || true
    fi

    # One question to systemd for all timers: which are installed, and when each runs next.
    local -A _t_installed=() _t_next=()
    local _t_line _t_id="" _t_when=""
    while IFS= read -r _t_line; do
        _t_line="${_t_line%%[[:space:]]*}"
        [[ -n "$_t_line" ]] && _t_installed["$_t_line"]=1
    done < <(systemctl list-unit-files "${!timer_desc[@]}" --no-legend 2>/dev/null || true)
    if [[ ${#_t_installed[@]} -gt 0 ]]; then
        # One block per timer, an empty line between them; the order of the lines is systemd's.
        while IFS= read -r _t_line; do
            case "$_t_line" in
                Id=*) _t_id="${_t_line#Id=}" ;;
                NextElapseUSecRealtime=*) _t_when="${_t_line#*=}" ;;
                "") [[ -n "$_t_id" ]] && _t_next["$_t_id"]="$_t_when"; _t_id=""; _t_when="" ;;
            esac
        done < <(systemctl show "${!_t_installed[@]}" --property=Id --property=NextElapseUSecRealtime 2>/dev/null || true; echo "")
    fi

    for timer in "${!timer_desc[@]}"; do
        if [[ -n "${_t_installed[$timer]:-}" ]]; then
            timer_count=$((timer_count + 1))
            local status_text="INACTIVE"
            local next_run=""
            local _is_core=0
            [[ -n "${core_timer[$timer]:-}" ]] && _is_core=1
            if [[ $_is_core -eq 1 ]]; then
                core_installed=$((core_installed + 1))
            else
                optional_installed=$((optional_installed + 1))
            fi

            if _unit_is_active "$timer"; then
                timer_active=$((timer_active + 1))
                [[ $_is_core -eq 1 ]] && core_active=$((core_active + 1))

                # Get time left until next trigger
                # systemctl show gives the time of the next elapse (reliable, locale-independent)
                local next_usec="${_t_next[$timer]:-}"
                if [[ -n "$next_usec" ]] && [[ "$next_usec" != "n/a" ]] && [[ "$next_usec" != "0" ]]; then
                    local next_epoch now_epoch
                    next_epoch=$(date -d "$next_usec" +%s 2>/dev/null || true)
                    printf -v now_epoch '%(%s)T' -1
                    if [[ -n "$next_epoch" ]] && [[ "$next_epoch" -gt "$now_epoch" ]]; then
                        local secs_left=$((next_epoch - now_epoch))
                        if [[ $secs_left -ge 86400 ]]; then
                            next_run="$((secs_left / 86400))d $((secs_left % 86400 / 3600))h"
                        elif [[ $secs_left -ge 3600 ]]; then
                            next_run="$((secs_left / 3600))h $((secs_left % 3600 / 60))m"
                        elif [[ $secs_left -ge 60 ]]; then
                            next_run="$((secs_left / 60))m"
                        else
                            next_run="${secs_left}s"
                        fi
                    fi
                fi

                if [[ -n "$next_run" ]] && [[ "$next_run" != "n/a" ]]; then
                    status_text="OK — next in $next_run"
                else
                    status_text="ACTIVE"
                fi
            elif systemctl is-enabled "$timer" >/dev/null 2>&1; then
                status_text="ENABLED (stopped)"
                # Enabled-but-not-active is only a failure for a core timer;
                # an optional timer that is enabled-but-stopped is counted as a
                # core failure only when core, else treated as disabled/optional.
                if [[ $_is_core -eq 1 ]]; then
                    timer_failed=$((timer_failed + 1))
                else
                    optional_disabled=$((optional_disabled + 1))
                fi
            else
                # Inactive + not enabled = disabled by design for optional,
                # a failure for a core timer that should always run.
                if [[ $_is_core -eq 1 ]]; then
                    timer_failed=$((timer_failed + 1))
                    core_failed_names+=("$timer")
                else
                    optional_disabled=$((optional_disabled + 1))
                    if declare -F nftban_timer_class >/dev/null 2>&1 \
                        && [[ "$(nftban_timer_class "$timer")" == "opt-in" ]]; then
                        status_text="off (opt-in)"
                    fi
                fi
            fi

            # Format timer name (remove .timer suffix and prefix)
            local timer_name="${timer%.timer}"
            timer_name="${timer_name#nftban-}"
            [[ "$timer_name" == "nftban" ]] && timer_name="main"
            timer_name=$(printf "%-16s" "$timer_name")
            timer_name="${timer_name// /.}"

            timer_output+=$(printf "  %s %s\n" "$timer_name" "$status_text")
            timer_output+=$'\n'
        fi
    done

    if [[ $timer_count -gt 0 ]]; then
        # v1.153 UX-A2: report core vs optional vs failed instead of a bare
        # ratio that reads as a failure. Example:
        #   Core 4/4 active · Optional 8 disabled · Failed 0
        nftban_kv "Active timers" "Core ${core_active}/${core_installed} active · Optional ${optional_disabled} disabled · Failed ${timer_failed}"
        echo ""
        echo -n "$timer_output"
    else
        nftban_kv "Active timers" "None installed"
    fi

    # Timer status explanation
    if [[ $timer_count -gt 0 ]] && [[ $quiet_mode -eq 0 ]]; then
        echo "  Timer Status Guide:"
        echo "    OK              - Running automatically"
        echo "    ENABLED (stopped) - Will start at boot (or run: systemctl start <timer>)"
        echo "    INACTIVE        - Disabled (optional feature)"
        echo "    off (opt-in)    - Off until you enable it (not a problem)"
        echo ""
        local _t
        for _t in "${core_failed_names[@]}"; do
            echo "  To enable: nftban timers enable $_t"
        done
    fi
    echo ""
}

_status_section_logs() {
    # ─────────────────────────────────────────────────────────────────────
    # LOGS
    # ─────────────────────────────────────────────────────────────────────
    echo "LOGS"
    echo "───────────────────────────────────────────────────────────────"

    local log_rotation_status="NOT CONFIGURED"
    local log_size="N/A"
    local last_rotate="N/A"

    if [[ -f /etc/logrotate.d/nftban ]]; then
        log_rotation_status="CONFIGURED"
    fi

    if [[ -d "${NFTBAN_LOG_DIR}" ]]; then
        log_size=$(du -sh "${NFTBAN_LOG_DIR}" 2>/dev/null | awk '{print $1}' || echo "N/A")
    fi

    if [[ -f /var/lib/logrotate/status ]] && grep -q "nftban" /var/lib/logrotate/status 2>/dev/null; then
        last_rotate=$(grep "nftban" /var/lib/logrotate/status 2>/dev/null | head -1 | awk '{print $NF}' || echo "N/A")
    elif [[ -f /var/lib/logrotate.status ]] && grep -q "nftban" /var/lib/logrotate.status 2>/dev/null; then
        last_rotate=$(grep "nftban" /var/lib/logrotate.status 2>/dev/null | head -1 | awk '{print $NF}' || echo "N/A")
    fi

    printf "  %-20s %s\n" "Log rotation........" "$log_rotation_status"
    printf "  %-20s %s\n" "Size................" "$log_size"
    printf "  %-20s %s\n" "Last rotation......." "$last_rotate"
    echo ""
}

# AUTO-REPORTS PRODUCER STATE (v1.241 R9, BUG-STATUS-AUTO-REPORTS-ENABLED-FROM-DIRECTORY-EXISTENCE)
# Reports are produced by nftban-report-daily.timer (`nftban report run daily`) and by the
# schedules `nftban report schedule` writes to /etc/cron.d/nftban-stats; they are written to
# ${NFTBAN_LOG_DIR}/reports (cmd_report.sh NFTBAN_REPORTS_DIR). The old check said ENABLED
# when ${NFTBAN_DATA_DIR}/reports existed, a directory no producer writes. A directory is
# never evidence of a producer; a producer that cannot be read is UNKNOWN.
# Prints: STATE|detail|reports_dir   (STATE = ENABLED | DISABLED | UNKNOWN)
_status_auto_reports_state() {
    local timer="nftban-report-daily.timer"
    local cron_file="${NFTBAN_CRON_FILE:-/etc/cron.d/nftban-stats}"
    local dir="${NFTBAN_REPORTS_DIR:-${STATS_REPORTS_DIR:-${NFTBAN_LOG_DIR:-/var/log/nftban}/reports}}"
    local t_active="" t_enabled="" line freq
    local -a src_rows=() unknown=() off_rows=()

    if command -v systemctl >/dev/null 2>&1; then
        t_active=$(systemctl is-active "$timer" 2>/dev/null) || true
        t_enabled=$(systemctl is-enabled "$timer" 2>/dev/null) || true
    fi
    case "$t_active" in
        active) src_rows+=("daily timer") ;;
        inactive|failed|activating|deactivating)
            [[ "$t_enabled" == "enabled" ]] && off_rows+=("daily timer enabled but ${t_active}") ;;
        *) unknown+=("timer state unreadable") ;;
    esac

    if [[ -e "$cron_file" ]]; then
        if [[ -r "$cron_file" ]]; then
            for freq in daily weekly monthly; do
                while IFS= read -r line; do
                    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
                    if [[ "$line" =~ nftban.*report.*run.*${freq} ]]; then
                        src_rows+=("cron ${freq}"); break
                    fi
                done < "$cron_file"
            done
        else
            unknown+=("${cron_file} unreadable")
        fi
    fi

    local count="" f
    if [[ -d "$dir" && -r "$dir" && -x "$dir" ]]; then
        count=0
        for f in "$dir"/*.html "$dir"/*.json; do [[ -f "$f" ]] && count=$((count + 1)); done
    fi
    local cnt_txt="report count unknown"
    [[ -n "$count" ]] && cnt_txt="${count} reports"
    [[ "$count" == "0" ]] && cnt_txt="no reports yet"

    local IFS=','
    if (( ${#src_rows[@]} > 0 )); then
        printf 'ENABLED|%s; %s|%s\n' "${src_rows[*]}" "$cnt_txt" "$dir"
    elif (( ${#unknown[@]} > 0 )); then
        printf 'UNKNOWN|%s|%s\n' "${unknown[*]}" "$dir"
    else
        printf 'DISABLED|%s|%s\n' "${off_rows[*]:-no report timer or schedule}" "$dir"
    fi
}

_status_section_requirements() {
    # ─────────────────────────────────────────────────────────────────────
    # SYSTEM REQUIREMENTS
    # ─────────────────────────────────────────────────────────────────────
    echo "SYSTEM REQUIREMENTS"
    echo "───────────────────────────────────────────────────────────────"

    # Check DNS
    # v1.243: one question (address), by one tool. Without a working DNS server `host` waited for three
    # record types and nslookup then repeated the wait: the longest pause of the command, near its end.
    local dns_status="NOT WORKING"
    ! declare -F nftban_progress_start >/dev/null 2>&1 || nftban_progress_start "DNS check" || true
    if command -v host >/dev/null 2>&1; then
        ! host -t A google.com >/dev/null 2>&1 || dns_status="AVAILABLE"
    elif nslookup google.com >/dev/null 2>&1; then
        dns_status="AVAILABLE"
    fi
    ! declare -F nftban_progress_end >/dev/null 2>&1 || nftban_progress_end
    printf "  %-20s %s\n" "DNS................." "$dns_status"

    # Check Email capability
    local email_status="NOT CONFIGURED"
    local email_working=false
    # v1.240: one reader for mail.conf < mail.conf.local (lib/module_authority.sh); was a literal
    # `MAIL_ENABLED=true` grep that never matched NFTBAN_MAIL_ENABLED="YES" (nftban mail setup).
    if declare -F nftban_mail_enabled_effective >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        if nftban_mail_enabled_effective; then
            if command -v sendmail >/dev/null 2>&1 || \
               command -v msmtp >/dev/null 2>&1 || \
               command -v mailx >/dev/null 2>&1; then
                email_status="CONFIGURED"
                # shellcheck disable=SC2034  # Reserved for email test status
                email_working=true
            else
                email_status="CONFIGURED (no mail cmd)"
            fi
        fi
    fi
    printf "  %-20s %s\n" "Email..............." "$email_status"

    # Check Auto-Reports
    # v1.241 R9: the producer (timer / cron schedules), not the existence of a directory.
    local _ar _ar_state _ar_detail _ar_dir
    _ar=$(_status_auto_reports_state)
    IFS='|' read -r _ar_state _ar_detail _ar_dir <<<"$_ar"
    printf "  %-20s %s\n" "Auto-Reports........" "${_ar_state} (${_ar_detail//,/, })"
    echo "      → ${_ar_dir}/"
    echo ""
}

# =============================================================================
# TERMINAL OUTPUT (orchestrator)
# =============================================================================

output_terminal() {
    # Output formatted terminal status - Clean professional layout v1.0
    # Decomposed in v1.38.0: each section is a _status_section_*() helper.
    local quiet_mode="$1"

    # v1.243: the checks before the first line can take more than 2 seconds.
    ! declare -F nftban_progress_start >/dev/null 2>&1 || nftban_progress_start "status checks" || true

    # v1.66.0: Use unified protection state function (single source of truth)
    local protection_state runtime_state pkg_line
    runtime_state=$(_nftban_protection_state) || true   # v1.152 BUG-S1a/b: DOWN now returns rc>=1; keep the string, don't abort under set -e
    # v1.234 (PR #1439): overall = runtime, lowered to DEGRADED:D-PACKAGE on a
    # confirmed incomplete installation (firewall runtime shown separately).
    pkg_line=$(_status_package_consistency 2>/dev/null) || pkg_line="UNMEASURED|package probe failed|-"
    protection_state=$(_status_overall_state "$runtime_state" "$pkg_line")
    local _base_state="${protection_state%%:*}"

    # v1.241 UX-12 (owner: the headline must not hide an actionable fault): the same
    # seven-state module verdict status --json prints ("verdict", UX-5 helpers below, same
    # readers), so the text and JSON verdicts cannot disagree. The State word stays the
    # host enforcement axis; a module that needs action is named next to it.
    local _mod_lines _mod_verdict _mod_head="" _STATUS_FEEDS_JSON _STATUS_BOTSCAN_FACTS _STATUS_BOTSCAN_RUN _STATUS_PORTSCAN_WORDS
    local _STATUS_CONFLICTS="" _STATUS_CONFLICTS_RC=""
    _status_verdict_prefetch
    _mod_lines="$({ _status_verdict_validator_lines "${_NFTBAN_VALIDATOR_CACHE:-}"; _status_verdict_feeds_line "${_NFTBAN_VALIDATOR_CACHE:-}"; _status_verdict_botscan_line; } | _status_verdict_switched_off)"
    if _status_switched_off; then _mod_verdict=INACTIVE; else _mod_verdict=$(_status_verdict_aggregate <<<"$_mod_lines"); fi
    _status_verdict_needs_action "$_mod_verdict" && _mod_head=" · Modules: ${_mod_verdict}"

    # v1.241 contract 26_: the emergency ruleset says so in the headline, not only as a code.
    local _head_state="$protection_state"
    [[ "$(_status_enforcement_word "$runtime_state")" == "EMERGENCY" ]] \
        && _head_state="EMERGENCY: only the emergency rules are active (SSH and whitelisted sources)"

    # v1.242: switched off by choice, no rules in the kernel: not a fault. The exit code (2) and the
    # word DOWN of --brief and --json stay: NFTBan does not protect this server.
    local _STATUS_NOT_ACTIVE=0
    if [[ "$_base_state" == DOWN && "$(_status_enforcement_word "$runtime_state")" == UNPROTECTED ]] && _status_switched_off; then
        _STATUS_NOT_ACTIVE=1
        _head_state="NOT ACTIVE (NFTBan is switched off)"
    fi

    # v1.243: the four answers, printed first so that nobody has to guess how far the headline reaches.
    local _STATUS_COVERAGE _dims
    _STATUS_COVERAGE=$(_status_module_coverage "$_mod_lines" json) || _STATUS_COVERAGE=""
    _dims=$(_status_dimensions "$runtime_state" "$_mod_lines" "$_STATUS_COVERAGE") || _dims=""
    ! declare -F nftban_progress_end >/dev/null 2>&1 || nftban_progress_end

    # v1.242: the banner of this run, with the same state as the headline below.
    declare -F nftban_banner >/dev/null 2>&1 && nftban_banner "$protection_state"

    # Header with the state
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  System Status — ${_head_state}${_mod_head}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    _status_dimensions_text "$_dims"

    _status_section_system "$protection_state" "$runtime_state" "$pkg_line" "$_mod_lines" "$_mod_verdict"
    # v1.230.0 P0-D4: immediately after the headline/SYSTEM block, so a failed or
    # incomplete transaction is never buried below a reassuring PROTECTED line.
    _status_section_install_transaction
    _status_section_firewall_authority
    _status_section_firewall "$quiet_mode"
    _status_section_authority
    _status_section_services
    _status_section_protection "$quiet_mode" "$_mod_lines"
    _status_section_coverage "$_mod_lines"
    _status_section_communication
    _status_section_health "$runtime_state" "$quiet_mode" "$_mod_lines"
    _status_section_activity
    _status_section_timers "$quiet_mode"
    _status_section_logs
    _status_section_requirements

    # ─────────────────────────────────────────────────────────────────────
    # QUICK COMMANDS
    # ─────────────────────────────────────────────────────────────────────
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "QUICK COMMANDS"
    echo "  nftban menu              Interactive TUI menu"
    # v1.241 U13 (UX-HEALTH-CHECK-ALIAS-LABELLED-FULL-DIAGNOSTICS): `health check` is the read-only
    # protection verdict (cmd_health.sh check|""|truth|axes); the extended checks are `diagnostics`.
    echo "  nftban health check      Protection verdict (read-only)"
    echo "  nftban health diagnostics Full diagnostics"
    echo "  nftban stats dashboard   Detailed statistics"
    echo "  nftban firewall validate Firewall details"
    echo "  nftban help              Show all commands"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # v1.66.0: Exit code contract — 0=PROTECTED, 1=DEGRADED, 2=DOWN
    case "$_base_state" in
        PROTECTED) return 0 ;;
        DEGRADED)
            [[ "${NFTBAN_EXIT_COMPAT:-}" == "v1" ]] && return 0
            return 1
            ;;
        *) return 2 ;;
    esac
}

# =============================================================================
# SEVEN-STATE MODULE VERDICT (v1.241 UX-5, owner F4 2026-12-13) — JSON, additive; the
# text headline and SYSTEM "Modules" line use the same helpers (v1.241 UX-12)
# =============================================================================
# ACTIVE | DISABLED | NOT APPLICABLE | NOT CONFIGURED | DEGRADED | FAILED | UNKNOWN.
# No new reader: the four-axis modules and GeoBan come from the Go validator document
# already cached for this status run ($_NFTBAN_VALIDATOR_CACHE, the `nftban health --json`
# authority); the feeds come from `nftban-core feeds status --json` (the one feeds reader,
# also used by the text view). Evidence that cannot be read is UNKNOWN, never ACTIVE.
# Output: one "module|STATE|reason|next" line per module (reason/next may be "-").

# v1.242: rc 0 when NFTBan is switched off by choice; asked once per run.
_status_switched_off() {
    if [[ -z "${_STATUS_SWITCHED_OFF:-}" ]]; then
        if declare -F nftban_switched_off >/dev/null 2>&1 && nftban_switched_off; then _STATUS_SWITCHED_OFF=1; else _STATUS_SWITCHED_OFF=0; fi
    fi
    [[ "$_STATUS_SWITCHED_OFF" == 1 ]]
}

# Filter for the verdict lines below: a switched-off NFTBan runs no module, and that is not a fault of
# the module: INACTIVE. DISABLED (the module's own switch) stays DISABLED.
_status_verdict_switched_off() {
    local m st rest
    if ! _status_switched_off; then cat; return 0; fi
    while IFS='|' read -r m st rest; do
        [[ "$st" == DISABLED ]] || { st="INACTIVE"; rest="not running: NFTBan is switched off|-"; }
        printf '%s|%s|%s\n' "$m" "$st" "$rest"
    done
}

# v1.243: two sources that several readers of one run need, read once: the answer of
# `nftban-core feeds status --json`, and the BotScan facts line with the age of the last scan
# ("FRESH|STALE|UNKNOWN <age> <limit>"). Empty = it could not be read. The caller declares the variables.
_status_verdict_prefetch() {
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" b=""
    _STATUS_FEEDS_JSON=""
    [[ ! -x "$core" ]] || _STATUS_FEEDS_JSON=$("$core" feeds status --json 2>/dev/null) || _STATUS_FEEDS_JSON=""
    b=$(
        # shellcheck source=/dev/null
        declare -F _nftban_health_botscan_facts >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" >/dev/null 2>&1
        f=$(_nftban_health_botscan_facts 2>/dev/null) || exit 1
        IFS='|' read -r _ _ _ _ last _ <<<"$f"
        printf '%s\n%s' "$f" "$(_nftban_health_botscan_run_staleness "$last" 2>/dev/null)"
    ) || b=""
    _STATUS_BOTSCAN_FACTS="${b%%$'\n'*}"
    _STATUS_BOTSCAN_RUN=""
    [[ "$b" != *$'\n'* ]] || _STATUS_BOTSCAN_RUN="${b#*$'\n'}"
    # Printed in several rows: resolved once for this run (nftban_module_words).
    if [[ -z "${_NFTBAN_PORTSCAN_WORDS:-}" && "${_NFTBAN_VALIDATOR_CACHE:-}" == *'"observing"'* ]] && declare -F nftban_module_words >/dev/null 2>&1; then
        _NFTBAN_PORTSCAN_WORDS="$(nftban_module_words portscan observing)" || _NFTBAN_PORTSCAN_WORDS=""
    fi
}

# Args: VALIDATOR_JSON. Four-axis modules + GeoBan.
_status_verdict_validator_lines() {
    local v="$1" m code
    command -v jq >/dev/null 2>&1 || v=""
    for m in loginmon botguard ddos portscan; do
        case "$m" in
            loginmon) code="VAL-LOGINMON-" ;;
            botguard) code="VAL-BOTGUARD-" ;;
            portscan) code="VAL-PORTSCAN-" ;;
            *)        code="VAL-NONE-" ;;
        esac
        if [[ -z "$v" ]]; then
            printf '%s|UNKNOWN|validator document unavailable|nftban health --json\n' "$m"; continue
        fi
        jq -r --arg m "$m" --arg code "$code" '
            (.modules[$m] // null) as $x
            | ([.findings[]? | select((.severity // "") | test("^(warn|error|critical)$"))
                | select(((.code // "") | startswith($code))
                         or (.code == "VAL-MODULE-001" and ((.message // "") | startswith($m + ":"))))
                | (.message // "" | gsub("[|\n]"; " "))] | first // "") as $f
            # v1.242 (UPDATE-15): the running service gave no state for this module or source.
            | ([.findings[]? | select(.code == "VAL-LOGINMON-003" or .code == "VAL-BOTGUARD-002" or .code == "VAL-PORTSCAN-003")
                | select(.code | startswith($code)) | (.message // "" | gsub("[|\n]"; " "))] | first // "") as $u
            # An acknowledged source has no logs and is not resolved: it stays in the text.
            | ([.findings[]? | select((.code // "") | startswith($code)) | (.message // "")
                | select(contains("operator-acked")) | capture("^LoginMon (?<s>[a-z]+) source").s]
                | if length > 0 then "; acknowledged without logs: " + join(", ") else "" end) as $ack
            | if $x == null then "\($m)|UNKNOWN|module not in the validator document|nftban health --json"
              elif $x.config == "disabled" then "\($m)|DISABLED|turned off in the configuration|-"
              elif $x.config != "enabled" then "\($m)|UNKNOWN|config state \($x.config)|nftban health --json"
              elif $x.structural == "missing" then "\($m)|FAILED|enabled but its kernel objects are missing|nftban health"
              elif ($x.structural // "unknown") != "present" then "\($m)|UNKNOWN|kernel objects not established (\($x.structural // "not reported"))|nftban health --json"
              elif $x.runtime == "stopped" then "\($m)|FAILED|enabled but the daemon is not running|systemctl start nftband"
              elif ($x.effective // "") == "" then "\($m)|UNKNOWN|enforcement could not be read|nftban health"
              elif $u != "" then "\($m)|UNKNOWN|\($u)\($ack)|nftban health"
              elif $f != "" then "\($m)|DEGRADED|\($f)\($ack)|nftban health"
              else "\($m)|ACTIVE|\($x.effective)\($ack)|-" end' <<<"$v" 2>/dev/null \
            || printf '%s|UNKNOWN|validator document unreadable|nftban health --json\n' "$m"
    done
    if [[ -z "$v" ]]; then
        printf 'geoban|UNKNOWN|validator document unavailable|nftban health --json\n'; return 0
    fi
    jq -r '
        (.modules.blacklist.geoban.state // "") as $s
        | ([.findings[]? | select((.severity // "") | test("^(warn|error|critical)$"))
            | select((.code // "") | startswith("VAL-GEOBAN-")) | (.message // "" | gsub("[|\n]"; " "))] | first // "") as $f
        | if $s == "" then "geoban|UNKNOWN|geoban state not reported|nftban health --json"
          elif $s == "disabled" then "geoban|DISABLED|switched off, no country is blocked|nftban geoban enable"
          elif $s == "idle" then "geoban|DISABLED|no country selected|-"
          elif $f != "" then "geoban|DEGRADED|\($f)|nftban geoban list"
          elif $s == "enforcing" or $s == "primed" then "geoban|ACTIVE|\($s)|-"
          elif $s == "stale" or $s == "degraded" then "geoban|DEGRADED|country data \($s)|nftban geoban list"
          else "geoban|UNKNOWN|geoban state \($s)|nftban health --json" end' <<<"$v" 2>/dev/null \
        || printf 'geoban|UNKNOWN|validator document unreadable|nftban health --json\n'
    return 0
}

# Args: VALIDATOR_JSON. Threat feeds: switch + per-feed refresh state from nftban-core,
# kernel-side findings (VAL-FEEDS-*) from the validator.
_status_verdict_feeds_line() {
    local v="$1" core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" fj=""
    command -v jq >/dev/null 2>&1 || { printf 'feeds|UNKNOWN|jq not available|nftban feeds status\n'; return 0; }
    if [[ -n "${_STATUS_FEEDS_JSON+x}" ]]; then fj="$_STATUS_FEEDS_JSON"
    else [[ -x "$core" ]] && fj=$("$core" feeds status --json 2>/dev/null) || fj=""; fi
    if [[ -z "$fj" ]] || ! jq -e . >/dev/null 2>&1 <<<"$fj"; then
        printf 'feeds|UNKNOWN|feeds status could not be read|nftban feeds status\n'; return 0
    fi
    local kf=""
    [[ -n "$v" ]] && kf=$(jq -r '[.findings[]? | select((.severity // "") | test("^(warn|error|critical)$"))
        | select((.code // "") | startswith("VAL-FEEDS-")) | "\(.code)|\(.message // "" | gsub("[|\n]"; " "))"] | first // ""' <<<"$v" 2>/dev/null) || kf=""
    jq -r --arg kf "$kf" '
        ([.feeds[]? | select(.enabled == true)] | length) as $n
        | ((.attention // []) | map((.text // "") | gsub("[|\n]"; " ")) | first // "") as $att
        | if (.master | tostring) == "false" then "feeds|DISABLED|feeds switched off (NFTBAN_FEEDS_ENABLED)|-"
          elif $n == 0 then "feeds|NOT CONFIGURED|feeds switched on but no feed selected|nftban feeds list"
          elif ($kf | startswith("VAL-FEEDS-002")) then "feeds|UNKNOWN|\($kf | sub("^[^|]*[|]"; ""))|nftban feeds status"
          elif ($kf | startswith("VAL-FEEDS-001")) then "feeds|FAILED|\($kf | sub("^[^|]*[|]"; ""))|nftban feeds status"
          elif (.worst_state // "") == "fresh" and $att == "" then "feeds|ACTIVE|\($n) feed(s) fresh|-"
          elif (.worst_state // "") == "fresh" then "feeds|DEGRADED|\($att)|nftban feeds status"
          elif ((.worst_state // "") | test("^(stale|missing|expired)$")) then "feeds|DEGRADED|worst feed state \(.worst_state)\(if $att != "" then ": " + $att else "" end)|nftban feeds status"
          else "feeds|UNKNOWN|feeds state \(.worst_state // "not reported")|nftban feeds status" end' <<<"$fj" 2>/dev/null \
        || printf 'feeds|UNKNOWN|feeds status unreadable|nftban feeds status\n'
    return 0
}

# v1.241 UX-12: the full BotScan check that 'nftban health' uses. It also covers what an OK
# health_state hides: a stale scan, a broken hand-off to the daemon, a paused action mode.
# Return 0 = OK; 6 = not OK and not a malfunction (no web server, first scan pending);
# else 1. For 6 and 1 the check's own text is on stdout.
_status_botscan_check_issue() {
    declare -F nftban_health_check_botscan >/dev/null 2>&1 || return 0
    # shellcheck disable=SC2034  # written by nftban_health_check_botscan
    local -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
    : "${HEALTH_OK:=0}" "${HEALTH_WARNING:=1}"
    local rc=0
    nftban_health_check_botscan >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 0 ]] && return 0
    local t="${NFTBAN_HEALTH_ISSUES[botscan]:-the BotScan check could not be evaluated}"
    t="${t//[|$'\n']/ }"
    t="${t#HTTP Exploit Scanner }"
    if [[ "$rc" == 6 ]]; then printf '%s' "${t#enabled · }"; return 6; fi
    printf '%s' "$t"
    return 1
}

# v1.242: the cause of a degraded scan, from the text 'nftban health' uses. Empty = not known.
# Args: health_state. No '|' in the result: the verdict lines are split on it.
_status_botscan_cause() {
    local t=""
    t="$(
        # shellcheck source=/dev/null
        declare -F _nftban_health_botscan_cause >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" >/dev/null 2>&1
        _nftban_health_botscan_cause "$1" cause 2>/dev/null
    )" || t=""
    [[ "$t" == "some sources not scanned" ]] && t=""
    printf '%s' "${t//[|$'\n']/ }"
}

# BotScan has no Go four-axis entry yet; its verdict comes from the cheap facts reader that
# `nftban health` renders (core/nftban_health_checks_modules.sh _nftban_health_botscan_facts:
# enabled|mode|timer|health_state|last|bans|spool|handoff|stale). Read only.
_status_verdict_botscan_line() {
    local f="" en mode timer hs spool ck="" ck_rc=0
    if ! declare -F _nftban_health_botscan_facts >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_health_checks_modules.sh" >/dev/null 2>&1 || true
    fi
    if [[ -n "${_STATUS_BOTSCAN_FACTS+x}" ]]; then f="$_STATUS_BOTSCAN_FACTS"
    else declare -F _nftban_health_botscan_facts >/dev/null 2>&1 && f=$(_nftban_health_botscan_facts 2>/dev/null) || f=""; fi
    if [[ -z "$f" ]]; then printf 'botscan|UNKNOWN|BotScan facts could not be read|nftban botscan status\n'; return 0; fi
    IFS='|' read -r en mode timer hs _ _ spool _ <<<"$f"
    local on=0
    if declare -F nftban_bool_is_true >/dev/null 2>&1; then nftban_bool_is_true "$en" && on=1; else [[ "${en,,}" =~ ^(true|yes|1|on)$ ]] && on=1; fi
    if (( on == 0 )); then
        printf 'botscan|DISABLED|turned off in the configuration|-\n'; return 0
    fi
    case "$mode" in
        invalid) printf 'botscan|FAILED|invalid BOTSCAN_ACTION_MODE: BotScan does not ban|nftban botscan status\n'; return 0 ;;
        UNKNOWN) printf 'botscan|UNKNOWN|action mode could not be read|nftban botscan status\n'; return 0 ;;
    esac
    if [[ "$timer" != "active" ]]; then
        printf 'botscan|FAILED|enabled but nftban-botscan.timer is not active|nftban timers\n'; return 0
    fi
    # Not a malfunction: the state is shown, no action is asked for.
    ck=$(_status_botscan_check_issue) || ck_rc=$?
    if [[ "$ck_rc" == 6 ]]; then
        case "$ck" in
            "no web server"*) printf 'botscan|NOT APPLICABLE|%s|-\n' "$ck" ;;
            *)                printf 'botscan|UNKNOWN|%s|-\n' "$ck" ;;
        esac
        return 0
    fi
    case "$hs" in
        ERROR_*)    printf 'botscan|FAILED|last scan failed (%s)|nftban botscan status\n' "$hs" ;;
        DEGRADED_*) ck="$(_status_botscan_cause "$hs")"
                    printf 'botscan|DEGRADED|%s (%s)|nftban botscan status\n' "${ck:-some log sources were not scanned}" "$hs" ;;
        OK_*)
            if [[ "$spool" == *BACKPRESSURED* ]]; then
                printf 'botscan|DEGRADED|collector spool backpressured|nftban botscan status\n'
            elif [[ "$ck_rc" == 0 ]]; then
                printf 'botscan|ACTIVE|%s|-\n' "$hs"
            else
                printf 'botscan|DEGRADED|%s|nftban botscan status\n' "$ck"
            fi ;;
        DISABLED_BY_CONFIG) printf 'botscan|UNKNOWN|enabled now, last scan recorded it disabled|nftban botscan status\n' ;;
        *)          printf 'botscan|UNKNOWN|scan state %s%s|nftban botscan status\n' "${hs:-not recorded}" "${ck:+: $ck}" ;;
    esac
    return 0
}

# Aggregate (proposal, 17_FIRST_DAY_UX): FAILED > UNKNOWN > DEGRADED > NOT CONFIGURED > ACTIVE;
# DISABLED and NOT APPLICABLE never lower it. UNKNOWN "not measured yet" (BotScan just installed
# or enabled, first scan pending) is shown in its own row only; every other UNKNOWN counts.
# Reads "module|STATE|..." lines on stdin.
_status_verdict_aggregate() {
    local s why best="" rank=0 r
    while IFS='|' read -r _ s why _; do
        [[ "$s" == "UNKNOWN" && "$why" == "not measured yet"* ]] && continue
        case "$s" in
            FAILED) r=5 ;; UNKNOWN) r=4 ;; DEGRADED) r=3 ;; "NOT CONFIGURED") r=2 ;; ACTIVE) r=1 ;; *) r=0 ;;
        esac
        (( r > rank )) && { rank=$r; best="$s"; }
    done
    [[ -n "$best" ]] || best="DISABLED"
    printf '%s' "$best"
}

# v1.241 UX-12: the states that print a next command (17_FIRST_DAY_UX): every state that is
# not ACTIVE, DISABLED or NOT APPLICABLE. UNKNOWN is never a clean state.
_status_verdict_needs_action() {
    case "${1:-}" in
        FAILED|UNKNOWN|DEGRADED|"NOT CONFIGURED") return 0 ;;
        *) return 1 ;;
    esac
}

# =============================================================================
# MODULE COVERAGE (v1.243, plan P0-2): what is CONFIRMED for each protection module
# =============================================================================
# The table of login services (internal/loginmon/coverage.go) has the same fields for services. The
# verdict above says how a module is judged; this table says what proves it. It reads nothing from the
# kernel: it uses the verdict lines, the validator document, the feeds answer and the BotScan facts of
# this run, and the record of the last scan.
# result: MONITORED (confirmed) | PARTIAL | NOT_MONITORED | UNVERIFIED (nothing proves it now) |
#         DISABLED | NOT_CONFIGURED (on, nothing selected) | NOT_APPLICABLE | STOPPED (NFTBan is off)
# Every other field is yes, no, unverified (not checked, or it cannot be checked here) or
# not_applicable. No proof is never MONITORED. It changes no health state and no exit code.

# Args: MODULE. For a module that is off: "module|yes or unverified|setting|file|valid or invalid". yes =
# the setting is in a file of the administrator; a shipped file does not say who chose it.
_status_module_off_source() {
    local m="$1" cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}" key="" src="" valid=valid f admin=unverified
    case "$m" in
        feeds|botscan)
            local -a files=("$cfg/nftban.conf" "$cfg/nftban.conf.local"); key=NFTBAN_FEEDS_ENABLED
            [[ "$m" == feeds ]] || { files=("$cfg/conf.d/botscan/main.conf"{,.local}); key=BOTSCAN_ENABLED; }
            for f in "${files[@]}"; do
                [[ -z "$(_nftban_module_read_key "$f" "$key" 2>/dev/null)" ]] || src="$f"
            done ;;
        *)  key=$(_nftban_module_enable_var "$m" 2>/dev/null) || key=""
            IFS=$'\t' read -r _ src valid <<<"$(nftban_module_enable_resolve "$m" 2>/dev/null | sed 's/^\t/-\t/; s/\t\t/\t-\t/')" || true
            [[ "$src" != - ]] || src="" ;;
    esac
    [[ "$src" != *.local ]] || admin=yes
    printf '%s|%s|%s|%s|%s\n' "$m" "$admin" "$key" "$src" "$valid"
}

# Args: VERDICT_LINES json|text. json: the object of status --json. text: "name|result|reason|evidence".
# Return 1 = jq is missing or a document could not be parsed.
_status_module_coverage() {
    local lines="$1" out="$2" v="${_NFTBAN_VALIDATOR_CACHE:-}" fj="${_STATUS_FEEDS_JSON:-}" rs="" off="" m st hs now
    local ps="${_STATUS_PORTSCAN_WORDS:-}" facts="${_STATUS_BOTSCAN_FACTS:-}"
    command -v jq >/dev/null 2>&1 || return 1
    # A document that the verdict readers could not use is not used here either.
    [[ "$lines" != *"|validator document un"* && "$lines" != *"|INACTIVE|"* ]] || v=""
    [[ "$lines" != *"feeds|UNKNOWN|feeds status "* && "$lines" != *"|INACTIVE|"* ]] || fj=""
    IFS='|' read -r _ _ _ hs _ <<<"$facts" || true
    if [[ "${hs:-UNKNOWN}" != UNKNOWN ]]; then   # UNKNOWN: the facts reader could not use the record
        rs=$(cat "${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json" 2>/dev/null) || rs=""
    fi
    # The settings are only read for a module that is off (loaded once, not once per module).
    [[ "$lines" != *"|DISABLED|"* ]] || declare -F nftban_module_enable_resolve >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
    while IFS='|' read -r m st _; do
        [[ "$st" != DISABLED ]] || case "$m" in
            ddos|portscan|botguard|geoban|feeds|botscan) off+="$(_status_module_off_source "$m")"$'\n' ;;
        esac
    done <<<"$lines"
    if [[ -z "$ps" && "$lines" == *"portscan|ACTIVE|observing"* ]]; then
        ps="$(nftban_module_words portscan observing 2>/dev/null)" || ps=""
    fi
    printf -v now '%(%s)T' -1
    printf '%s\n%s\n%s\n' "${v:-null}" "${fj:-null}" "${rs:-null}" | jq -n -r --arg lines "$lines" --arg off "$off" --arg ps "$ps" \
        --arg facts "$facts" --arg run "${_STATUS_BOTSCAN_RUN:-}" --argjson now "$now" --arg out "$out" '
        input as $v | input as $f | input as $r
        | def clean: tostring | gsub("[|\n]"; " ");
          def sentence: clean | if test("[.!?]$") then . else . + "." end;
          def rows: split("\n") | map(select(length > 0) | split("|"));
          def age: tonumber | if 120 > . then "\(.) s" elif 7200 > . then "\(. / 60 | floor) min" else "\(. / 3600 | floor) h" end;
          def found($p): [($v.findings // [])[] | select((.code // "") | startswith($p)) | .message // ""] | first // "";
          def ans($r; $why): {result: $r, reason: ($why | sentence)};
          def seen: {source_available: "yes", source_readable: "yes", monitoring_operational: "yes"};
          def dead: {running: "no", monitoring_operational: "no", enforcement_enabled: "no"};
        ($lines | rows | map({key: .[0], value: {st: .[1], why: (.[2] // "")}}) | from_entries) as $vd
        | ($off | rows | map({key: .[0], value: .}) | from_entries) as $o
        | ($facts | split("|")) as $b | ($run | split(" ")) as $age
        | ($v.status // "not known" | tostring) as $fw
        | ($fw | test("^(protected|idle|converging|degraded)$")) as $fwok
        | (($v.service_state.nftband // "") | ascii_upcase) as $daemon

        # The answers that are the same for every module; null = the module has its own rule.
        | def common($m): $vd[$m] as $x
            | if $x == null then ans("UNVERIFIED"; "No answer about this module could be read")
              elif $x.st == "INACTIVE" then dead + ans("STOPPED"; "NFTBan is switched off, so this module does not run")
              elif $m == "geoban" and $x.why == "no country selected" then
                  dead + {configured: "no", source_available: "no"} + ans("NOT_CONFIGURED"; "No country is selected, so no country is blocked. This is not a fault")
              elif $x.st == "DISABLED" and $o[$m][4] == "invalid" then
                  dead + {configured: "no", evidence: "setting \($o[$m][2]) in \($o[$m][3])"}
                  + ans("NOT_MONITORED"; "The value of \($o[$m][2]) is not valid, so NFTBan treats this module as switched off")
              elif $x.st == "DISABLED" then
                  dead + {configured: "no", disabled_by_administrator: $o[$m][1],
                          evidence: (if $o[$m][3] != "" then "setting \($o[$m][2]) in \($o[$m][3])" else "settings of NFTBan" end)}
                  + ans("DISABLED"; "This module is switched off in the settings")
              elif $x.st == "NOT CONFIGURED" then dead + {configured: "no"} + ans("NOT_CONFIGURED"; "It is switched on, but nothing is selected. This is not a fault")
              elif $x.st == "NOT APPLICABLE" then dead + {source_available: "no"} + ans("NOT_APPLICABLE"; $x.why)
              elif $x.st == "UNKNOWN" and $m != "botscan" and $m != "geoban" then ans("UNVERIFIED"; $x.why)
              else null end;

          # MONITORED needs traffic that the rules have dropped: a chain alone does not show that packets reach it.
          def ddos: $vd.ddos as $x | $v.modules.ddos.effective as $e
            | if $x.st == "FAILED" then dead + ans("NOT_MONITORED"; "It is switched on, but the rules in the firewall are not the expected ones")
              elif $x.st == "ACTIVE" and $e == "enforcing" then seen + {running: "yes", enforcement_enabled: "yes"} + ans("MONITORED"; "The rules are in the firewall and have dropped packets")
              elif $x.st == "ACTIVE" then {running: "yes"} + ans("UNVERIFIED"; "The rules are in the firewall, but have dropped nothing yet. Normal without an attack, but no proof")
              else ans("UNVERIFIED"; $x.why) end;

          def portscan: $vd.portscan as $x | $v.modules.portscan.effective as $e
            | (if $ps | test("bans are switched off") then {alert_only: "yes", enforcement_enabled: "no"}
               elif $ps | test("bans scanners") then {alert_only: "no", enforcement_enabled: "yes"}
               else {alert_only: "unverified"} end) as $ban
            | if $x.st == "FAILED" then dead + ans("NOT_MONITORED"; "It is switched on, but the rules in the firewall are not the expected ones")
              elif found("VAL-PORTSCAN-001") != "" then {monitoring_operational: "no"} + ans("NOT_MONITORED"; found("VAL-PORTSCAN-001"))
              elif found("VAL-PORTSCAN-002") != "" then seen + {running: "yes", enforcement_enabled: "no"} + ans("PARTIAL"; found("VAL-PORTSCAN-002"))
              elif $x.st == "ACTIVE" and $e == "observing" and $daemon == "RUNNING" then
                  seen + $ban + {running: "yes"} + ans("MONITORED"; "Connection attempts reach the detector and no failed detection run is reported")
              elif $x.st == "ACTIVE" and $e == "observing" then ans("UNVERIFIED"; "Connection attempts are logged, but nftband is not seen running, so no detection run is confirmed")
              elif $x.st == "ACTIVE" then ans("UNVERIFIED"; "It is switched on, but no logged connection attempt shows that it works. Normal on a quiet server and in Suricata mode")
              else ans("UNVERIFIED"; $x.why) end;

          def botguard: $vd.botguard as $x | $v.modules.botguard as $g
            | if $x.st == "FAILED" and $g.runtime == "stopped" then dead + ans("NOT_MONITORED"; "It is switched on, but nftband is not running")
              elif $x.st == "FAILED" then dead + ans("NOT_MONITORED"; "It is switched on, but its rules or lists are missing in the firewall")
              elif found("VAL-BOTGUARD-001") != "" and $x.st == "DEGRADED" then dead + ans("NOT_MONITORED"; "It is switched on, but nftband reports it as not running")
              elif $x.st == "ACTIVE" and ($g.effective == "enforcing" or $g.effective == "observing") then
                  seen + {running: "yes", enforcement_enabled: (if $g.effective == "enforcing" then "yes" else "unverified" end)}
                  + ans("MONITORED"; "It runs and has web clients in its lists now")
              elif $x.st == "ACTIVE" then {running: "yes"} + ans("UNVERIFIED"; "It runs, but has no web client in its lists now. Normal on a quiet server, but no proof")
              else ans("UNVERIFIED"; $x.why) end;

          # The state of the country files and of the last full sync decides, not the verdict word.
          def geoban: ($v.modules.blacklist.geoban.state // "") as $g
            | if $g == "loaded" then seen + {running: "yes", parser_verified: "yes", enforcement_enabled: "yes"}
                  + ans("MONITORED"; "The last full sync loaded the selected countries into the firewall")
              elif $g == "primed" then {source_available: "yes", source_readable: "yes", parser_verified: "yes"}
                  + ans("UNVERIFIED"; found("VAL-GEOBAN-003") | if . == "" then "No full sync confirms that the selected countries are in the firewall" else . end)
              elif $g == "degraded" then ans("UNVERIFIED"; found("VAL-GEOBAN-002") | if . == "" then "The country files are not usable" else . end)
              else ans("UNVERIFIED"; $vd.geoban.why) end;

          def feeds: [($f.feeds // [])[] | select(.enabled == true)] as $s | ($s | length) as $n
            | ([$s[] | select(.enforcement == "enforced")] | length) as $e
            | ([$s[] | select(.enforcement == "unknown")] | length) as $u
            | ([$s[] | select(.state == "stale")] | length) as $old
            | (if $old > 0 then ". \($old) of them older than expected" else "" end) as $note
            | (seen + {running: "yes", enforcement_enabled: "yes"}) as $ok
            | found("VAL-FEEDS-001") as $k
            | if $k != "" and ($k | test("^Feeds: only")) then $ok + ans("PARTIAL"; $k)
              elif $k != "" then dead + ans("NOT_MONITORED"; "The lists are selected, but their addresses are not in the firewall")
              elif $n > 0 and $e == $n then $ok + ans("MONITORED"; "The last full sync loaded all \($n) selected lists into the firewall\($note)")
              elif $e > 0 then $ok + ans("PARTIAL"; "The last full sync loaded \($e) of \($n) selected lists into the firewall\($note)")
              elif $n == 0 or $u > 0 then ans("UNVERIFIED"; "It is not known whether the selected lists are in the firewall")
              else dead + ans("NOT_MONITORED"; "None of the \($n) selected lists was loaded by a full sync yet") end;

          def botscan: $vd.botscan as $x | ($b[3] // "") as $hs
            | (if ($r.sources | type) == "array" then $r.sources else [] end) as $s | ($s | length) as $n
            | ([$s[] | select((.state // "") | test("^(NO_NEW_LINES|HARMLESS_ONLY|EXAMINED_NO_MATCH|FINDINGS)$"))] | length) as $k
            | ([$s[] | select(.state == "STOPPED_EARLY")] | length) as $cut
            | (($b[7] // "") | if test("^[0-9]+$") then tonumber else -1 end) as $lost
            | (if $lost > 0 or $b[8] == "true" then "broken" elif $lost < 0 or $b[8] != "false" then "unknown" else "ok" end) as $hand
            | (if $b[1] == "alert" then {alert_only: "yes", enforcement_enabled: "no"}
               elif $b[1] == "invalid" or $b[1] == "paused" then {alert_only: "yes", enforcement_enabled: "no", note: ". It bans nobody: its action setting is not valid or not readable"}
               elif $b[1] != "ban" and $b[1] != "both" then {alert_only: "unverified"}
               elif $hand == "broken" then {alert_only: "no", enforcement_enabled: "no", note: ". Its bans do not reach the firewall"}
               elif $hand == "ok" then {alert_only: "no", enforcement_enabled: "yes"}
               else {alert_only: "no"} end) as $ban
            | (if ($age[1] // "") | test("^[0-9]+$") then $age[1] | age else "?" end) as $ago
            | ({running: "yes"} + $ban) as $on
            | (if $hs | startswith("DEGRADED_") then ($x.why | sub(" \\([A-Z_]+\\)$"; "")) else "" end) as $cause
            | def scan($res; $why): $on + ans($res; $why + ($ban.note // ""));
            if ($facts == "") then ans("UNVERIFIED"; $x.why)
              elif $b[2] != "active" then dead + ans("NOT_MONITORED"; "It is switched on, but nftban-botscan.timer is not active, so no web log is read")
              elif $x.st == "UNKNOWN" and ($x.why | startswith("not measured yet")) then $on + ans("UNVERIFIED"; $x.why)
              elif $age[0] == "STALE" then $on + {monitoring_operational: "no"} + ans("NOT_MONITORED"; "The last scan is \($ago) old, so the web logs are not read now")
              elif $age[0] != "FRESH" then $on + ans("UNVERIFIED"; "No usable record of a scan was found")
              elif $hs | startswith("ERROR_") then $on + {monitoring_operational: "no"} + ans("NOT_MONITORED"; "The last scan failed \($ago) ago")
              elif $hs | startswith("NO_INPUT_") then $on + {source_available: "no", source_readable: "no", monitoring_operational: "no"}
                  + ans("NOT_MONITORED"; "The last scan, \($ago) ago, found no web access log to read"
                      + (($x.why | capture("web server found: (?<w>.+)$") | ", although this server has a web server (\(.w))") // ""))
              elif ($hs | test("^(OK|DEGRADED)_") | not) then $on + ans("UNVERIFIED"; $x.why)
              elif $n > 0 and $k + $cut == 0 then $on + {source_available: "yes", source_readable: "no", monitoring_operational: "no"}
                  + ans("NOT_MONITORED"; "The last scan, \($ago) ago, could read none of the \($n) web logs")
              elif ($b[6] // "") | test("BACKPRESSURED") then seen + scan("PARTIAL"; "The buffer for new web log lines is full, so new requests are not checked")
              elif $n > $k then seen + scan("PARTIAL"; "The last scan, \($ago) ago, read \($k) of \($n) web logs completely" + (if $cause == "" then "" else ": " + $cause end))
              elif $hs | startswith("DEGRADED_") then (if $n > 0 then seen + scan("PARTIAL"; $cause) else $on + ans("UNVERIFIED"; $cause) end)
              else seen + scan(if $ban.note then "PARTIAL" else "MONITORED" end;
                  if $n > 0 then "The last scan, \($ago) ago, read all \($n) web logs" else "The last scan ended without a problem \($ago) ago" end) end;

          def row($m; $name; $evidence; own):
            {id: $m, name: $name} + ({result: "UNVERIFIED", reason: "", evidence: $evidence, installed: "yes", running: "unverified",
              supported: "yes", configured: "yes", source_available: "unverified", source_readable: "unverified",
              parser_verified: (if $m == "ddos" or $m == "botguard" then "not_applicable" else "unverified" end),
              monitoring_operational: "unverified", alert_only: "no", enforcement_enabled: "unverified", disabled_by_administrator: "no"}
            + (common($m) // own))
            | del(.note)
            | if (.result == "MONITORED" or .result == "PARTIAL") and $m != "botscan" then
                  if $fwok | not then . + {running: "unverified", monitoring_operational: "unverified", enforcement_enabled: "unverified"}
                      + ans("UNVERIFIED"; "The state of the firewall is \($fw), so this module is not confirmed")
                  elif ($m == "geoban" or $m == "feeds") and found("VAL-BOOT-") != "" then . + {running: "unverified", monitoring_operational: "unverified", enforcement_enabled: "unverified"}
                      + ans("UNVERIFIED"; "After the last start of the server it is not confirmed that the lists are complete in the firewall")
                  else . end
              else . end;

        [ row("botscan"; "BotScan"; "record of the last scan"; botscan),
          row("portscan"; "PortScan"; "firewall counters and nftband"; portscan),
          row("ddos"; "DDoS"; "firewall rules and counters"; ddos),
          row("botguard"; "BotGuard"; "nftband and firewall lists"; botguard),
          row("geoban"; "GeoBan"; "country files and record of the last full sync"; geoban),
          row("feeds"; "Feeds"; "record of the last full sync"; feeds) ]
        | if $out == "text" then .[] | "\(.name)|\(.result)|\(.reason)|\(.evidence)" else {checked: $now, modules: .} | tojson end' 2>/dev/null
}

# Args: VERDICT_LINES. The table above for the administrator, below the module rows.
_status_section_coverage() {
    local rows name res why from word
    echo "  Confirmed now (what NFTBan can prove, not what the settings say):"
    if _status_switched_off; then
        printf '    %s\n\n' "nothing: NFTBan is switched off, no module runs"; return 0
    fi
    if [[ -n "${_STATUS_COVERAGE:-}" ]]; then   # already worked out in this run
        rows=$(jq -r '.modules[] | "\(.name)|\(.result)|\(.reason)|\(.evidence)"' <<<"$_STATUS_COVERAGE" 2>/dev/null) || rows=""
    else
        rows=$(_status_module_coverage "$1" text) || rows=""
    fi
    if [[ -z "$rows" ]]; then
        printf '    %s\n\n' "not known: the results of the checks could not be read (is jq installed?)"; return 0
    fi
    while IFS='|' read -r name res why from; do
        case "$res" in
            MONITORED)      word="confirmed" ;;
            PARTIAL)        word="in part" ;;
            NOT_MONITORED)  word="NOT WORKING" ;;
            DISABLED)       word="switched off" ;;
            NOT_CONFIGURED) word="not set up" ;;
            NOT_APPLICABLE) word="not needed" ;;
            STOPPED)        word="stopped" ;;
            *)              word="not confirmed" ;;
        esac
        printf '    %-9s %-14s %s [%s]\n' "$name" "$word" "$why" "$from"
    done <<<"$rows"
    echo ""
}

# =============================================================================
# FOUR DIMENSIONS (v1.243, plan P0-3): firewall, coverage, settings, age of the proof
# =============================================================================
# Four answers, each from its own evidence; none is an input of another and there is no common word.
#   firewall_protection:     PROTECTED | DEGRADED | DOWN | UNKNOWN | INACTIVE (switched off): the validator
#   monitoring_coverage:     COMPLETE | PARTIAL | NONE | UNVERIFIED: the table of login services of nftband
#                            (internal/loginmon/coverage.go) and the table of modules above
#   configuration_integrity: CLEAN | REVIEW | INVALID | UNVERIFIED: nftban_config_local_summary, and
#                            VAL-CONS-001 of the validator for a setting that is not in effect
#   verification_freshness:  FRESH | STALE | UNVERIFIED: the time of each check
# "attention" is false for what is no fault: switched off, nothing selected, a quiet module, a service
# without a detector, a setting that is only unknown to the schema. No exit code depends on this.
# nftban status, nftban health and both JSON documents print this one answer.

# The login services table of nftband. It is asked only when it runs: the socket would start it.
_status_login_coverage() {
    local sock="${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock"
    [[ "${_NFTBAN_VALIDATOR_CACHE:-}" =~ \"nftband\":[[:space:]]*\"RUNNING\" && -S "$sock" ]] || return 1
    command -v socat >/dev/null 2>&1 || return 1
    echo '{"method":"modules","params":{}}' | timeout 5 socat -t 5 - "UNIX-CONNECT:$sock" 2>/dev/null \
        | jq -ce '[.data[]? | select(.name == "loginmon") | .extra.coverage // empty] | first // empty' 2>/dev/null
}

# Args: STATE (of _nftban_protection_state) VERDICT_LINES COVERAGE (of _status_module_coverage json, or empty).
# Prints the object "dimensions". Return 1 = jq is missing.
_status_dimensions() {
    local state="$1" lines="$2" cov="$3" v="${_NFTBAN_VALIDATOR_CACHE:-}" login="" cfg="" now off=0
    command -v jq >/dev/null 2>&1 || return 1
    [[ "$lines" != *"|validator document un"* ]] || v=""
    ! _status_switched_off || off=1
    [[ $off == 1 || "$lines" == *"loginmon|DISABLED|"* ]] || login=$(_status_login_coverage) || login=""
    cfg=$(
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_config_schema.sh" >/dev/null 2>&1 \
            && source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_config_local.sh" >/dev/null 2>&1 \
            && nftban_config_local_summary 2>/dev/null
    ) || cfg=""
    printf -v now '%(%s)T' -1
    printf '%s\n%s\n%s\n%s\n' "${v:-null}" "${cov:-null}" "${login:-null}" "${cfg:-null}" | jq -nce --arg state "$state" --arg lines "$lines" \
        --arg run "${_STATUS_BOTSCAN_RUN:-}" --arg hc "$(_status_health_cache_read)" --argjson hcmax "$_NFTBAN_HEALTH_CACHE_MAX_AGE_SEC" \
        --argjson now "$now" --argjson off "$off" '
        input as $v | input as $cov | input as $login | input as $cfg
        | def clean: tostring | gsub("[|\n]"; " ") | sub("[. ]+$"; "");
          def list: join(", ");
          def age: if 5 > . then "now" elif 120 > . then "\(.) s ago" elif 7200 > . then "\(. / 60 | floor) min ago"
                   elif 172800 > . then "\(. / 3600 | floor) h ago" else "\(. / 86400 | floor) days ago" end;
          def ans($r; $why; $next; $att): {result: $r, reason: $why, next: $next, attention: $att};
        ($lines | split("\n") | map(select(length > 0) | split("|") | {key: .[0], value: {st: .[1], why: (.[2] // ""), next: (.[3] // "-")}})
            | from_entries) as $vd
        | ($v.status // "" | tostring) as $vs
        | (($v.service_state.nftband // "") | ascii_upcase) as $daemon
        | ($vs | test("^(protected|idle|converging|degraded)$")) as $fwread

        | def firewall: ($state | split(":")) as $s | ($s[1] // "") as $code
            | ([$v.findings[]? | select(.severity == "critical" or .severity == "error") | .message // ""] | first // "" | clean) as $f
            | if $code == "D-UNVERIFIED" or $s[0] == "" then ans("UNKNOWN"; "The firewall could not be checked, so it is not known whether this server is protected."; "nftban health check"; true)
              elif $s[0] == "PROTECTED" and $code == "converging" then ans("PROTECTED"; "The rules are in the kernel. A change of mode is still being applied."; null; false)
              elif $s[0] == "PROTECTED" then ans("PROTECTED"; "The rules are in the kernel\(if $daemon == "RUNNING" then " and nftband runs" else "" end)."; null; false)
              elif $code == "D-NO-AUTHORITY" then ans("DEGRADED"; "The rules are in the kernel, but NFTBan may not write to the firewall: new bans are not applied."; "nftban health check"; true)
              elif $code == "D-EMERGENCY" then ans("DEGRADED"; "Only the emergency rules are in the kernel: public services are closed."; "nftban health check"; true)
              elif $s[0] == "DEGRADED" then ans("DEGRADED"; "The rules are in the kernel, but a check failed: \(if $f == "" then "no detail was given" else $f end)."; "nftban health check"; true)
              elif $off == 1 then ans("INACTIVE"; "NFTBan is switched off, so its rules are not in the kernel. This is a choice, not a fault."; null; false)
              else ans("DOWN"; "The firewall does not protect this server\(if $f == "" then "" else ": " + $f end)."; "nftban health check"; true) end;

          # One entry per service and module in use: ok, quiet (works, nothing seen yet), gap, part, nodet, open.
          def entries:
            (if $off == 1 or $vd.loginmon.st == "DISABLED" then []
             elif $login == null then [{n: "login services", k: (if $daemon == "STOPPED" or $daemon == "ERROR" then "gap" else "open" end),
                 w: (if $daemon == "STOPPED" or $daemon == "ERROR" then "nftband is not running" else "nftband gave no table of them" end), next: "nftban login status"}]
             else [$login.services[]? | {n: .name, w: ((.reason // "") | gsub("_"; " ") | clean), next: "nftban login status",
                 k: (if .result == "MONITORED" then "ok" elif .result == "PARTIAL" then "part" elif .result == "NOT_MONITORED" then "gap"
                     elif .result == "NOT_SUPPORTED" and .installed == "yes" then "nodet"
                     elif .result == "UNVERIFIED" and .installed == "yes" then "open" else "" end)}] end)
            + (if $off == 1 then [] elif $cov == null then [{n: "protection modules", k: "open", w: "their state could not be read", next: "nftban health"}]
               else [$cov.modules[] | . as $m | $vd[.id] as $x | {n: .name, w: (.reason | clean | sub("^The "; "the ") | sub("^It "; "it ")),
                 next: (if ($x.next // "-") == "-" then "nftban \(.id) status" else $x.next end),
                 k: (if .result == "MONITORED" then "ok" elif .result == "PARTIAL" then "part" elif .result == "NOT_MONITORED" then "gap"
                     elif .result != "UNVERIFIED" then ""
                     elif .id == "botscan" and ($x.why | startswith("not measured yet")) then "quiet"
                     elif (.id | IN("ddos", "portscan", "botguard")) and $x.st == "ACTIVE" and $daemon == "RUNNING" and $fwread then "quiet"
                     else "open" end)}] end)
            | map(select(.k != ""));

          def coverage: entries as $e
            | def of($k): [$e[] | select(.k == $k)];
              def names($k): of($k) | map(.n);
              # Entries with the same cause are named together.
              def why($k): of($k) | reduce .[] as $i ([]; (map(.w) | index($i.w)) as $p
                    | if $p == null then . + [{w: $i.w, n: [$i.n]}] else .[$p].n += [$i.n] end)
                  | map((.n | list) + (if .w == "" then "" else " (\(.w))" end)) | join("; ");
              def part($k; $t): if (of($k) | length) > 0 then " \($t): \(why($k))." else "" end;
            ($e | length) as $m | (of("ok") + of("quiet") | length) as $n
            | (if (of("quiet") | length) > 0 then " Nothing seen yet by \(names("quiet") | list): normal on a quiet server." else "" end
               + if $off == 0 and $vd.loginmon.st == "DISABLED" then " Login monitoring is switched off." else "" end) as $note
            | (part("gap"; "Not watched") + part("part"; "Only in part") + part("open"; "Not confirmed")
               + (if (of("nodet") | length) > 0 then " NFTBan has no detector for \(names("nodet") | list)." else "" end)) as $miss
            | ((of("gap") + of("part") + of("open"))[0].next // null) as $next
            | (if $off == 1 then ans("NONE"; "NFTBan is switched off, so nothing is watched."; null; false)
               elif $m == 0 then ans("NONE"; "No monitoring is in use: it is switched off or has nothing to watch. This is not a fault."; null; false)
               elif $n == $m then ans("COMPLETE"; "All \($m) services and modules in use are watched.\($note)"; null; false)
               elif (of("gap") + of("part") + of("nodet") | length) == 0 then ans("UNVERIFIED"; "\($n) of \($m) services and modules are confirmed.\($miss)\($note)"; $next; true)
               else ans((if $n + (of("part") + of("open") | length) == 0 then "NONE" else "PARTIAL" end);
                   "\($n) of \($m) services and modules are fully watched.\($miss)\($note)"; $next; $next != null) end)
              + {watched: $n, in_use: $m, not_watched: names("gap"), in_part: names("part"), not_confirmed: names("open"),
                 no_detector: names("nodet"), nothing_seen_yet: names("quiet")};

          def config: ([$v.findings[]? | select(.code == "VAL-CONS-001") | .message // "" | split(":")[0]] | unique) as $diff
            | (if $fwread | not then "unverified" elif ($diff | length) > 0 then "no"
               elif $v.consistency.kernel_vs_validator == "ok" then "yes" else "unverified" end) as $eff
            | (if $eff == "no" then $diff else [] end) as $diff
            | def keyed: map(if .file == "" then .key else "\(.key) in \(.file)" end) | list;
              def say($l; $t): if ($l | length) > 0 then " \($t)" else "" end;
            if $cfg == null then ans("UNVERIFIED"; "The settings could not be checked."; "nftban config local doctor"; true) + {in_effect: $eff}
            else ($cfg.syntax + $cfg.invalid | length) as $bad | ($cfg.review + $cfg.not_applied + $diff | length) as $look
            | (say($cfg.syntax; "Syntax error in \($cfg.syntax | list).") + say($cfg.invalid; "Value not allowed: \($cfg.invalid | keyed).")
               + say($cfg.not_read; "This account may not read \($cfg.not_read | list).")
               + say($diff; "Switched on, but not in the firewall as expected: \($diff | list).")
               + say($cfg.not_applied; "Port settings that the firewall does not apply: \($cfg.not_applied | list) (use: nftban port add).")
               + say($cfg.review; "To look at, no fault: \($cfg.review | keyed) (not known, or an old name).")) as $text
            | (if $eff == "unverified" then " Not checked: whether the firewall follows the settings." else "" end) as $tail
            | (if $bad + ($cfg.not_read | length) + ($cfg.review | length) > 0 then "nftban config local doctor"
               elif ($diff | length) > 0 then "nftban health" else null end) as $next
            | (if $bad > 0 then ans("INVALID"; ($text[1:] + $tail); $next; true)
               elif ($cfg.not_read | length) > 0 then ans("UNVERIFIED"; ($text[1:] + $tail); $next; true)
               elif $look > 0 then ans("REVIEW"; ($text[1:] + $tail); $next; ($diff + $cfg.not_applied | length) > 0)
               elif $cfg.settings == 0 then ans("CLEAN"; "No own settings (*.conf.local): the shipped settings apply.\($tail)"; null; false)
               else ans("CLEAN"; "The \($cfg.settings) own settings (*.conf.local) are valid.\($tail)"; null; false) end)
              + {settings_checked: $cfg.settings, invalid: $bad, review: $look, in_effect: $eff} end;

          def freshness:
            def check($id; $name; $age; $max; $next): {id: $id, name: $name, checked: (if $age == null then null else $now - $age end), age_seconds: $age,
                limit_seconds: $max, result: (if $age == null then "UNVERIFIED" elif $age > $max then "STALE" else "FRESH" end), next: $next};
            def since: if type != "number" or . <= 0 or . > $now + 60 then null else [$now - ., 0] | max end;
            ($run | split(" ")) as $r | ($hc | split("|")) as $h
            # The validator runs inside this command, so a document older than 10 minutes is not of this run.
            # nftband looks for login services every 5 minutes: three missed rounds are too many.
            # A run that could not read the firewall has checked nothing.
            | [ check("firewall"; "firewall"; (if $fwread or ($vs | IN("down", "emergency")) then (try ($v.timestamp | fromdateiso8601) catch null | since) else null end); 600; "nftban health"),
                (if $off == 1 or $vd.loginmon.st == "DISABLED" then empty else check("login_services"; "login services"; ($login.checked | since); 900; "nftban login status") end),
                (if $off == 1 or ($vd.botscan.st | IN("DISABLED", "NOT APPLICABLE")) then empty
                 elif ($vd.botscan.why // "") | startswith("not measured yet") then check("web_logs"; "web logs"; null; null; null) + {result: "PENDING"}
                 else check("web_logs"; "web logs"; (if $r[0] == "FRESH" or $r[0] == "STALE" then $r[1] | tonumber else null end); ($r[2] // "null" | tonumber? // null); "nftban botscan status") end),
                (if $off == 1 then empty else check("daily_health"; "daily health check"; (if ($h[0] // "") != "" then ($h[1] | tonumber? // null) else null end); $hcmax; "nftban health check --cache-status") end)
              ] as $c
            | def of($s): [$c[] | select(.result == $s)];
              def told($s; $t): of($s) | if length > 0 then " \($t): \(map("\(.name)\(if .age_seconds == null then "" else " " + (.age_seconds | age) end)") | list)." else "" end;
            (told("STALE"; "Too old") + told("UNVERIFIED"; "Not confirmed") + told("FRESH"; "Checked") + told("PENDING"; "First run still to come")) as $text
            | (of("STALE") + of("UNVERIFIED")) as $bad
            | ans((if (of("STALE") | length) > 0 then "STALE" elif ($bad | length) > 0 then "UNVERIFIED" else "FRESH" end); $text[1:]; ($bad[0].next // null);
                  ($bad | map(select(.result == "STALE" or .id != "daily_health")) | length) > 0)
              + {checks: [$c[] | del(.name, .next)]};

        {firewall_protection: firewall, monitoring_coverage: coverage, configuration_integrity: config, verification_freshness: freshness}' 2>/dev/null
}

# Args: VALIDATOR_JSON (empty = there is none). For a command that has only this document: nftban health.
_status_dimensions_from_validator() {
    local _STATUS_FEEDS_JSON _STATUS_BOTSCAN_FACTS _STATUS_BOTSCAN_RUN lines cov state="DOWN:D-UNVERIFIED"
    _NFTBAN_VALIDATOR_CACHE="$1"
    [[ -z "$1" ]] || state=$(_nftban_protection_state 2>/dev/null) || true
    _status_verdict_prefetch
    lines="$({ _status_verdict_validator_lines "$1"; _status_verdict_feeds_line "$1"; _status_verdict_botscan_line; } | _status_verdict_switched_off)"
    cov=$(_status_module_coverage "$lines" json) || cov=""
    _status_dimensions "$state" "$lines" "$cov"
}

# Args: DIMENSIONS_JSON. The four rows for the administrator. With numbers: the row "Firewall" stays the only one
# that starts with this word.
_status_dimensions_text() {
    local rows name word why line
    echo "FOUR SEPARATE ANSWERS (none of them changes another)"
    echo "───────────────────────────────────────────────────────────────"
    rows=$(jq -r 'def row($n; $w): "\($n)|\($w)|\(.reason)\(if .next then " (next: \(.next))" else "" end)";
        (.firewall_protection | row("1. Firewall protection"; .result)),
        (.monitoring_coverage | row("2. Monitoring coverage"; .result)),
        (.configuration_integrity | row("3. Configuration integrity"; .result + (if .result == "INVALID" then " (\(.invalid))" elif .result == "REVIEW" then " (\(.review))" else "" end))),
        (.verification_freshness | row("4. Verification freshness"; .result))' <<<"$1" 2>/dev/null) || rows=""
    [[ -n "$rows" ]] || echo "  not known: the results of the checks could not be read (is jq installed?)"
    while IFS='|' read -r name word why; do
        [[ -n "$name" ]] || continue
        while IFS= read -r line; do
            if [[ -n "$name" ]]; then nftban_kv "$name" "$line" 27; else printf '  %-27s %s\n' "" "$line"; fi
            name=""
        done < <(fold -s -w 72 <<<"$word — $why")
    done <<<"$rows"
    echo ""
}

output_json() {
    # Output JSON format

    # v1.66.0: Use unified protection state function (single source of truth)
    local json_state_raw json_runtime_raw json_pkg_line
    json_runtime_raw=$(_nftban_protection_state) || true   # v1.152 BUG-S1a/b: DOWN now returns rc>=1; keep the string, don't abort under set -e (json path)
    json_pkg_line=$(_status_package_consistency 2>/dev/null) || json_pkg_line="UNMEASURED|package probe failed|-"
    json_state_raw=$(_status_overall_state "$json_runtime_raw" "$json_pkg_line")
    local json_base_state="${json_state_raw%%:*}"
    local json_reason="${json_state_raw#*:}"
    [[ "$json_reason" == "$json_base_state" ]] && json_reason=""

    # v1.241 UX-5: seven-state module verdicts (additive; every existing field is unchanged).
    local _json_verdicts _json_verdict _STATUS_FEEDS_JSON _STATUS_BOTSCAN_FACTS _STATUS_BOTSCAN_RUN
    _status_verdict_prefetch
    _json_verdicts="$({ _status_verdict_validator_lines "${_NFTBAN_VALIDATOR_CACHE:-}"; _status_verdict_feeds_line "${_NFTBAN_VALIDATOR_CACHE:-}"; _status_verdict_botscan_line; } | _status_verdict_switched_off)"
    if _status_switched_off; then _json_verdict=INACTIVE; else _json_verdict=$(_status_verdict_aggregate <<<"$_json_verdicts"); fi
    # Prints the JSON members for one module: "verdict", "verdict_reason", "next".
    _json_verdict_members() {
        local _l _s _r _n
        _l=$(grep -m1 "^$1|" <<<"$_json_verdicts" || true)
        IFS='|' read -r _ _s _r _n <<<"${_l:-$1|UNKNOWN|no verdict computed|nftban health --json}"
        printf '"verdict": "%s", "verdict_reason": "%s", "next": %s' "$(json_escape "$_s")" "$(json_escape "$_r")" \
            "$([[ "$_n" == "-" || -z "$_n" ]] && echo null || printf '"%s"' "$(json_escape "$_n")")"
    }
    # The BotGuard row is extracted and executed on its own by
    # botguard_count_truth_v1231_test.sh (S5): it must stay valid JSON even when
    # this helper is absent, so its members are precomputed and joined with ${:+}.
    local _json_bg_verdict
    _json_bg_verdict="$(_json_verdict_members botguard)"

    # v1.66.0: Config divergence detection
    local _json_divergence
    _json_divergence=$(_check_config_divergence 2>/dev/null)
    local _json_div_array=""
    if [[ -n "$_json_divergence" ]]; then
        local _first=true _div_item
        while IFS= read -r _div_item; do
            if [[ -n "$_div_item" ]]; then
                [[ "$_first" == "true" ]] && _first=false || _json_div_array+=", "
                _json_div_array+="\"${_div_item}\""
            fi
        done <<< "$_json_divergence"
    fi

    echo "{"
    echo "  \"version\": \"${NFTBAN_VERSION:-unknown}\","
    echo "  \"status\": \"$json_base_state\","
    # v1.241 UX-5: the worst protection-module state (seven-state vocabulary). The host-level
    # "status" above keeps its own meaning; this one never raises or lowers it.
    echo "  \"verdict\": \"$(json_escape "$_json_verdict")\","
    echo "  \"verdict_scope\": \"protection modules: loginmon, botguard, ddos, portscan, botscan, geoban, feeds (worst state; DISABLED does not lower it)\","
    # v1.86 B86-3: "state" backward-compat key removed (was scheduled for v1.83)
    if [[ -n "$json_reason" ]]; then
        echo "  \"degraded_reason\": \"$json_reason\","
    fi
    # v1.234 (PR #1439): separate indications next to the overall "status".
    local _jp_rest="${json_pkg_line#*|}"
    echo "  \"firewall_runtime_status\": \"${json_runtime_raw%%:*}\","
    echo "  \"installation\": {\"class\": \"$(json_escape "${json_pkg_line%%|*}")\", \"detail\": \"$(json_escape "${_jp_rest%%|*}")\", \"recovery\": \"$(json_escape "${_jp_rest#*|}")\"},"
    echo "  \"config_divergence\": [${_json_div_array}],"
    # v1.235 (row 486 contract D8): lifecycle facts, same collector as the human view.
    if [[ -r "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/lifecycle_facts.sh"
        nftban_lifecycle_collect
        echo "  \"lifecycle\": $(nftban_lifecycle_json),"
    fi
    echo "  \"timestamp\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
    echo "  \"hostname\": \"$(hostname)\","

    # Firewall
    local nft_active=false
    _unit_is_active nftables.service && nft_active=true

    # v1.242: the forward verdict (same reader as the text row), and the other active firewalls.
    # other_active: looked up only when NFTBan is confirmed not active; null = not looked up.
    echo "  \"forwarding\": $(_status_forward_json),"
    local _ofj=null _ofl _ofi
    if [[ "$(_status_enforcement_word "$json_runtime_raw")" == UNPROTECTED ]] && _ofl="$(_status_other_firewalls)"; then
        _ofj=""
        while IFS= read -r _ofi; do
            [[ -z "$_ofi" ]] || _ofj+="${_ofj:+, }{\"name\": \"${_ofi%|*}\", \"active\": $([[ "$_ofi" == *"|unknown" ]] && echo null || echo true)}"
        done <<<"$_ofl"
        _ofj="[$_ofj]"
    fi

    echo "  \"firewall\": {"
    echo "    \"nftables_active\": $nft_active,"
    echo "    \"other_active\": $_ofj,"
    # v1.242: other firewalls and fail2ban, running or starting at boot, in every state; null = not checked.
    echo "    \"current_conflicts\": $(_status_conflicts_json),"

    # v1.24.0: Use shared rule counting function (matches human output)
    local rule_count="UNKNOWN"
    if command -v nft >/dev/null 2>&1; then
        rule_count=$(_nftban_count_rules)
    fi
    # null, not 0: a consumer must be able to tell "no rules" from "not read".
    [[ "$rule_count" == "UNKNOWN" ]] && rule_count=null
    echo "    \"rule_count\": $rule_count,"

    # v1.141 PR-C (D-json-fork): banned_ips is now ALWAYS the kernel total
    # so the text-mode headline (which also uses kernel total) and the JSON
    # surface never contradict. The four-way kernel split is exposed under
    # counts.kernel_{total,automatic,manual} so JSON consumers can attribute
    # bans to feed/admin sources. cache_count + source_index_count remain
    # below but are clearly subordinate; counts.authority="kernel" marks
    # which field consumers should use. (V1_141_0 §2 D-json-fork.)
    local jk_v4_auto=UNKNOWN jk_v4_manual=UNKNOWN jk_v6_auto=UNKNOWN jk_v6_manual=UNKNOWN
    if declare -f nftban_nft_count_set >/dev/null 2>&1; then
        jk_v4_auto=$(nftban_nft_count_set ip nftban blacklist_ipv4 2>/dev/null || echo UNKNOWN)
        jk_v4_manual=$(nftban_nft_count_set ip nftban blacklist_manual_ipv4 2>/dev/null || echo UNKNOWN)
        jk_v6_auto=$(nftban_nft_count_set ip6 nftban blacklist_ipv6 2>/dev/null || echo UNKNOWN)
        jk_v6_manual=$(nftban_nft_count_set ip6 nftban blacklist_manual_ipv6 2>/dev/null || echo UNKNOWN)
    fi
    local kernel_automatic kernel_manual kernel_count
    kernel_automatic=$(_nftban_sum_or_unknown "$jk_v4_auto" "$jk_v6_auto")
    kernel_manual=$(_nftban_sum_or_unknown "$jk_v4_manual" "$jk_v6_manual")
    # v1.240 (srv4 review F4): the campaign set has a drop rule; it is part of the total.
    local jk_campaign
    jk_campaign=$(_status_campaign_entries)
    kernel_count=$(_nftban_sum_or_unknown "$jk_v4_auto" "$jk_v6_auto" "$jk_v4_manual" "$jk_v6_manual" "${jk_campaign:-0}")
    # null, not 0: a JSON consumer must be able to tell "no bans" from
    # "the kernel could not be read". Emitting 0 for an unreadable set would
    # report an unprotected-looking host as a measured empty one.
    local ban_count=$kernel_count
    local _banned_json="$ban_count"
    [[ "$_banned_json" =~ ^[0-9]+$ ]] || _banned_json=null
    echo "    \"banned_ips\": $_banned_json,"

    # v1.141 PR-C (D-json-fork): structured counts subordinate to the
    # kernel authority computed above. cache_count + source_index_count are
    # surfaced for transparency / drift detection but `authority`="kernel"
    # tells JSON consumers which field to trust. kernel_elements is kept as
    # a backward-compat alias for kernel_total.
    # v1.242: null when it was not read (no fresh cache, no answer of the daemon). The daemon was
    # asked through nftban_ipc_call, which does not exist, so source_index_count was always 0.
    local cache_count="" source_index_count=""
    if declare -f nftban_stats_get_unified >/dev/null 2>&1; then
        cache_count=$(nftban_stats_get_unified ".blacklist.total" 2>/dev/null) || cache_count=""
    fi
    [[ "$cache_count" =~ ^[0-9]+$ ]] || cache_count=null
    # Not asked when the service is stopped: the socket unit would start it.
    if _unit_is_active nftband.service; then
        # In a subshell: the library brings its own names. A short limit: this is a read.
        source_index_count=$(
            export NFTBAN_IPC_TIMEOUT="${NFTBAN_TIMEOUT_FAST:-5}"
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" >/dev/null 2>&1 || exit 0
            nft_ipc_request source_index_count 2>/dev/null | jq -r 'select(.success == true) | .data.count' 2>/dev/null
        ) || source_index_count=""
    fi
    [[ "$source_index_count" =~ ^[0-9]+$ ]] || source_index_count=null
    echo "    \"counts\": {"
    echo "      \"authority\": \"kernel\","
    # These siblings of banned_ips must be JSON too. When PR3 made the counts
    # three-valued, banned_ips was converted to null but these were not, so an
    # unreadable kernel emitted a bare UNKNOWN token and the whole document
    # stopped parsing — a status surface that cannot be read is worse than one
    # reporting a wrong number, because every consumer fails at once.
    local _jt="$kernel_count" _ja="$kernel_automatic" _jm="$kernel_manual"
    [[ "$_jt" =~ ^[0-9]+$ ]] || _jt=null
    [[ "$_ja" =~ ^[0-9]+$ ]] || _ja=null
    [[ "$_jm" =~ ^[0-9]+$ ]] || _jm=null
    echo "      \"kernel_total\": $_jt,"
    echo "      \"kernel_automatic\": $_ja,"
    echo "      \"kernel_manual\": $_jm,"
    echo "      \"kernel_campaign\": ${jk_campaign:-null},"
    echo "      \"kernel_elements\": $_jt,"
    echo "      \"cache_count\": $cache_count,"
    echo "      \"source_index_count\": $source_index_count"
    echo "    },"

    # Add dashboard fields for scripts/API consumers
    # whitelist_ips: Total whitelist count
    # `command -v` (not `declare -f`) is why this path was missed once already.
    #
    # Two defects, both baseline-present and both inside PR1's scope:
    #  - `|| echo 0` only handles a NON-ZERO exit. The helper can exit 0 while
    #    printing nothing, leaving this empty and emitting the syntactically
    #    invalid `"whitelist_ips": ,` — one bad field fails every consumer of
    #    the whole document at once.
    #  - a successful-but-empty result is NOT zero. Empty output is not a
    #    measured count, and inventing 0 would report an unestablished
    #    whitelist as an empty one.
    local whitelist_count=UNKNOWN
    if command -v nftban_stats_count_whitelist >/dev/null 2>&1; then
        whitelist_count=$(nftban_stats_count_whitelist 2>/dev/null)
        [[ "$whitelist_count" =~ ^[0-9]+$ ]] || whitelist_count=UNKNOWN
    fi
    local _jw="$whitelist_count"
    [[ "$_jw" =~ ^[0-9]+$ ]] || _jw=null
    echo "    \"whitelist_ips\": $_jw,"

    # feed_ips: distinct ADDRESSES in the kernel feed sets (blacklist_ipv4 + blacklist_ipv6).
    # v1.240 (srv4 review F3): this was a hard-coded 0. null = could not be established.
    local _jf
    _jf=$(_status_feed_addresses)
    [[ "$_jf" =~ ^[0-9]+$ ]] || _jf=null
    echo "    \"feed_ips\": $_jf,"

    # M81-5/M81-6: renamed from threats_blocked_24h to enforcement_events_24h.
    # "threats blocked" is a banned interpretation per vocabulary.
    # This counter represents enforcement events (bans issued), not threats mitigated.
    # v1.240 (srv4 review F2): an epoch was passed to nftban_stats_count_bans, which compares
    # it as a DATE STRING ("2026-..." >= "1796..." is always true), so every line of bans.log
    # was counted (srv4: 110,569 vs 248 in the last 24 h), and each call wrote a new cache
    # file. Now the shared read-only 24-hour reader; null when bans.log is unreadable.
    local enforcement_24h
    enforcement_24h=$(_status_ban_log_count_24h BANNED)
    [[ "$enforcement_24h" =~ ^[0-9]+$ ]] || enforcement_24h=null
    echo "    \"enforcement_events_24h\": $enforcement_24h"
    echo "  },"

    # Authority + conflicts (v1.118 B1)
    local _json_auth_state="" _json_auth_conflicts=""
    local _json_auth_file="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/install_state"
    if [[ -f "$_json_auth_file" ]]; then
        _json_auth_state=$(grep '^AUTHORITY=' "$_json_auth_file" 2>/dev/null | head -1 | cut -d= -f2-)
        _json_auth_conflicts=$(grep '^CONFLICTS=' "$_json_auth_file" 2>/dev/null | head -1 | cut -d= -f2-)
    fi
    local _json_auth_ambig=false
    [[ "$_json_auth_state" == "AMBIGUOUS" && -n "$_json_auth_conflicts" ]] && _json_auth_ambig=true
    echo "  \"authority\": {"
    echo "    \"state\": \"${_json_auth_state}\","
    echo "    \"conflicts\": \"${_json_auth_conflicts}\","
    echo "    \"ambiguous_with_conflicts\": $_json_auth_ambig"
    echo "  },"

    # Install transaction (v1.230.0 P0-D3) — the structured surface fleet
    # automation needs. Emitted from the SAME adjudication the text path uses.
    _status_json_install_transaction

    # Master control
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/services.conf.local" ]]; then
        # shellcheck source=/dev/null
        _source_local "${NFTBAN_CONFIG_DIR}/conf.d/services.conf.local"
        # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
        # transaction are complete and no value has been consumed yet, so the single central
        # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
        declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
            && nftban_config_apply_final_operator_overlay
    fi
    # v1.235 audit K2-a: NFTBAN_ENABLED is NOT taken from the transaction above: it follows the ONE
    # switch contract every acting reader uses (services.conf, then services.conf.local; the central
    # nftban.conf.local is not a switch source anywhere). The JSON value is always true/false/null (an
    # unquoted raw value broke --json, even for valid words such as "on"); INVALID is null + text.
    local _sw="" _mjson="null" _mdesc="unknown"
    declare -F nftban_master_switch_state >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 || true
    if grep -q 'nftban=disabled' /proc/cmdline 2>/dev/null; then
        _mjson="false"; _mdesc="disabled (kernel nftban=disabled)"
    elif declare -F nftban_master_switch_state >/dev/null 2>&1; then
        _sw="$(nftban_master_switch_state)"; _sw="${_sw%%$'\t'*}"
        case "$_sw" in
            on)  _mjson="true";  _mdesc="enabled" ;;
            off) _mjson="false"; _mdesc="disabled" ;;
            *)   _mjson="null";  _mdesc="$(nftban_master_switch_invalid_text)" ;;
        esac
    fi
    _mdesc="${_mdesc//\\/\\\\}"; _mdesc="${_mdesc//\"/\\\"}"
    echo "  \"master_enabled\": $_mjson,"
    echo "  \"master_switch\": \"$_mdesc\","

    # Services (detailed)
    echo "  \"services\": {"

    # Helper to get service info as JSON
    _json_service_info() {
        local unit="$1"
        local status="inactive" pid="" mem="" uptime=""

        if ! systemctl list-unit-files "$unit" --no-legend 2>/dev/null | grep -q "$unit"; then
            echo "null"
            return
        fi

        if _unit_is_active "$unit"; then
            status="active"
            pid=$(systemctl show "$unit" --property=MainPID --value 2>/dev/null || echo "")
            # pid=0 means no main process, treat as null
            if [[ -n "$pid" ]] && [[ "$pid" != "0" ]]; then
                mem=$(ps -o rss= -p "$pid" 2>/dev/null | awk '{printf "%.1f", $1/1024}' || echo "")
                # v1.241: seconds from ps. A start date that 'date -d' could not read was shown as 20810 days.
                uptime=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || uptime=""
                [[ "$uptime" =~ ^[0-9]+$ ]] || uptime=""
            else
                pid=""  # Reset 0 to empty so it becomes null
            fi
        elif systemctl is-enabled "$unit" >/dev/null 2>&1; then
            status="enabled"
        fi

        # Build JSON with proper null handling
        local pid_json="${pid:-null}"
        [[ -n "$pid" ]] && pid_json="$pid"
        local mem_json="${mem:-null}"
        [[ -n "$mem" ]] && mem_json="$mem"
        local uptime_json="${uptime:-null}"
        [[ -n "$uptime" ]] && uptime_json="$uptime"

        echo "{\"status\": \"$status\", \"pid\": $pid_json, \"memory_mb\": $mem_json, \"uptime_sec\": $uptime_json}"
    }

    echo "    \"nftables\": $(_json_service_info nftables.service),"
    echo "    \"suricata\": $(_json_service_info suricata.service),"
    echo "    \"nftban_core\": $(_json_service_info "${NFTBAN_SERVICE_CORE:-nftban-core.service}"),"
    echo "    \"nftban_suricata\": $(_json_service_info "${NFTBAN_SERVICE_SURICATA:-nftban-suricata.service}"),"
    # v1.23.0: login_monitor removed (replaced by nftband loginmon module)
    echo "    \"metrics_exporter\": $(_json_service_info "${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}")"
    echo "  },"

    # Health
    local health_exit=0 _health_ran=0
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_health.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/core/nftban_health.sh" || return 1
        _health_ran=1
        nftban_health_check_all 0 >/dev/null 2>&1 || health_exit=$?
    fi

    # v1.241 SB3 (owner): health.status is the health result only (from the health
    # exit); it is no longer relabelled "protected" while the firewall is PROTECTED.
    # Enforcement is reported separately in health.enforcement (= top-level status).
    # No health run is "unknown". M81-5: "healthy" is a banned term.
    local health_status="unknown" _hk _hk_warn="" json_housekeeping=null
    if (( _health_ran == 1 )); then
        json_housekeeping=""
        for _hk in "${_NFTBAN_HOUSEKEEPING_CHECKS[@]}"; do
            [[ " ${NFTBAN_HEALTH_WARNING_NAMES:-} " != *" $_hk "* ]] || _hk_warn+="${_hk_warn:+ }$_hk"
            [[ " ${NFTBAN_HEALTH_WARNING_NAMES:-} ${NFTBAN_HEALTH_ERROR_NAMES:-} " != *" $_hk "* ]] \
                || json_housekeeping+="${json_housekeeping:+,}\"$_hk\""
        done
        json_housekeeping="[$json_housekeeping]"
        case $health_exit in
            0) health_status="protected"
               # v1.242: clean, but a protection in use was not checked: not "protected".
               [[ ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -eq 0 ]] || health_status="unknown" ;;
            1) health_status="warnings"
               # v1.242: only upkeep warnings (named below): the same word as without them.
               if [[ -n "$_hk_warn" && "$_hk_warn" == "${NFTBAN_HEALTH_WARNING_NAMES:-}" ]]; then
                   health_status="protected"
                   [[ ${NFTBAN_HEALTH_NOTCHECKED_COUNT:-0} -eq 0 ]] || health_status="unknown"
               fi ;;
            2) health_status="errors" ;;
        esac
    fi
    # v1.242: switched off, nothing wrong was found: neither "protected" nor "errors".
    [[ "${NFTBAN_HEALTH_SWITCHED_OFF:-0}" != 1 || "${NFTBAN_HEALTH_ERROR_COUNT:-0}" != 0 ]] || health_status="inactive"

    # Memory protection state for JSON
    # v1.242: a value that was not read is null (level: unknown), not 0, false or normal.
    local json_pressure_level="unknown"
    local json_pressure_pct=""
    local json_feeds_skipped json_geoban_skipped json_protection_active=false
    local json_perm_bans json_perm_protected

    # Check memory pressure from cgroup
    local json_pressure_file="/sys/fs/cgroup/system.slice/nftband.service/memory.pressure"
    if [[ -f "$json_pressure_file" ]]; then
        json_pressure_pct=$(awk '/^some/ {gsub(/avg10=/, ""); printf "%.0f", $2}' "$json_pressure_file" 2>/dev/null) || json_pressure_pct=""
        if [[ ! "$json_pressure_pct" =~ ^[0-9]+$ ]]; then
            json_pressure_pct=""
        elif [[ $json_pressure_pct -gt 80 ]]; then
            json_pressure_level="critical"
        elif [[ $json_pressure_pct -gt 50 ]]; then
            json_pressure_level="high"
        elif [[ $json_pressure_pct -gt 25 ]]; then
            json_pressure_level="warning"
        else
            json_pressure_level="normal"
        fi
    fi

    # Check protection state
    IFS=' ' read -r json_feeds_skipped json_geoban_skipped < <(nftban_protection_skips "${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/protection.json") || true
    if [[ "$json_feeds_skipped" == "true" || "$json_geoban_skipped" == "true" ]]; then
        json_protection_active=true
    elif [[ "$json_feeds_skipped" != "false" ]]; then
        json_protection_active=null json_feeds_skipped=null json_geoban_skipped=null
    fi

    # Check permanent bans
    IFS=' ' read -r json_perm_bans json_perm_protected < <(nftban_permanent_ban_counts "${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/permanent_bans.json") || true

    # Check binary integrity for JSON output
    local json_binaries_valid=true
    local json_corrupted_binaries=""
    local json_binaries=(
        "/usr/lib/nftban/bin/nftban-core"
        "/usr/lib/nftban/bin/nftband"
    )
    if command -v file >/dev/null 2>&1; then
        for json_binary in "${json_binaries[@]}"; do
            if [[ -f "$json_binary" ]]; then
                local json_file_type
                json_file_type=$(file -b "$json_binary" 2>/dev/null)
                if [[ "$json_file_type" != *"ELF"* ]]; then
                    json_binaries_valid=false
                    [[ -n "$json_corrupted_binaries" ]] && json_corrupted_binaries+=","
                    json_corrupted_binaries+="\"$(basename "$json_binary")\""
                fi
            fi
        done
    fi

    echo "  \"health\": {"
    echo "    \"status\": \"$health_status\","
    echo "    \"enforcement\": \"$(_status_enforcement_word "$json_runtime_raw")\","
    echo "    \"exit_code\": $health_exit,"
    echo "    \"housekeeping_warnings\": $json_housekeeping,"
    echo "    \"binary_integrity\": {"
    echo "      \"valid\": $json_binaries_valid,"
    echo "      \"corrupted\": [${json_corrupted_binaries}]"
    echo "    },"
    echo "    \"memory_pressure\": {"
    echo "      \"level\": \"$json_pressure_level\","
    echo "      \"percent\": ${json_pressure_pct:-null}"
    echo "    },"
    echo "    \"memory_protection\": {"
    echo "      \"active\": $json_protection_active,"
    echo "      \"feeds_skipped\": $json_feeds_skipped,"
    echo "      \"geoban_skipped\": $json_geoban_skipped"
    echo "    },"
    echo "    \"permanent_bans\": {"
    echo "      \"total\": $(nftban_count_json "$json_perm_bans"),"
    echo "      \"protected\": $(nftban_count_json "$json_perm_protected")"
    echo "    },"
    # v1.192.1 PR-B: harm-keyed firewall transition health.
    local _ftf="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/firewall_transition_health.json"
    if [[ -r "$_ftf" ]] && command -v jq >/dev/null 2>&1; then
        echo "    \"firewall_transition\": $(jq -c '{service_port_breach_count,floor_breach_count,table_absent_while_committed_count,blacklist_empty_during_refresh_count,non_atomic_rebuild_count,last_rebuild_atomic,last_trigger,last_duration_ms,last_transition_anomaly_at,last_transition_anomaly_reason}' "$_ftf" 2>/dev/null || echo '{}')"
    else
        echo "    \"firewall_transition\": {}"
    fi
    echo "  },"

    # System info for scripts/API
    local uptime_sec
    uptime_sec=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
    local kernel
    kernel=$(uname -r 2>/dev/null || echo "unknown")

    echo "  \"system\": {"
    echo "    \"kernel\": \"$kernel\","
    echo "    \"uptime_sec\": $uptime_sec"
    echo "  },"

    # Protection modules status
    echo "  \"protection\": {"

    # Suricata
    local suricata_enabled=false suricata_banning=false
    _unit_is_active suricata.service && suricata_enabled=true
    _unit_is_active nftban-suricata.service && suricata_banning=true
    echo "    \"suricata\": {\"enabled\": $suricata_enabled, \"banning\": $suricata_banning},"

    # Login monitoring (nftband loginmon module, replaces deprecated login-monitor service)
    # v1.240 (srv4 review F5): the same reader as the text row (nftband's rule: absent
    # LOGIN_ENABLED = enabled). The old test was a loginmon.pid file that nothing writes.
    local loginmon_enabled=false
    _status_loginmon_config_enabled && loginmon_enabled=true
    echo "    \"login_monitor\": {\"enabled\": $loginmon_enabled, $(_json_verdict_members loginmon)},"

    # GeoIP (database) - use nftban-core for accurate detection
    local geoip_installed=false
    local nftban_core="${NFTBAN_LIB_DIR}/bin/nftban-core"
    [[ ! -x "$nftban_core" ]] && nftban_core=$(command -v nftban-core 2>/dev/null || echo "")
    if [[ -n "$nftban_core" ]] && [[ -x "$nftban_core" ]]; then
        "$nftban_core" geoip status >/dev/null 2>&1 && geoip_installed=true
    fi
    echo "    \"geoip\": {\"installed\": $geoip_installed},"

    # GeoBan (country blocking) - separate from GeoIP
    # v1.150 HLT-08: count banned countries by the real geoban.d/50-ban-*.conf
    # files (mirrors the terminal-mode fix). The old `geoban list | grep -c
    # "BLOCKED"` never matched the list output, so JSON status reported geoban
    # disabled with 0 countries even while countries were actively banned.
    local geoban_enabled=false geoban_countries=0
    local _json_geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d"
    if [[ -d "$_json_geoban_dir" ]]; then
        geoban_countries=$(find "$_json_geoban_dir" -maxdepth 1 -name '50-ban-*.conf' -type f 2>/dev/null | wc -l)
    fi
    geoban_countries=${geoban_countries//[^0-9]/}
    geoban_countries=${geoban_countries:-0}
    # v1.241: a switched-off GeoBan blocks no country, whatever files exist.
    # shellcheck source=/usr/lib/nftban/lib/module_authority.sh
    declare -F nftban_geoban_switched_off >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
    if declare -F nftban_geoban_switched_off >/dev/null 2>&1 && nftban_geoban_switched_off; then geoban_countries=0; fi
    [[ "$geoban_countries" =~ ^[0-9]+$ ]] && [[ "$geoban_countries" -gt 0 ]] && geoban_enabled=true
    echo "    \"geoban\": {\"enabled\": $geoban_enabled, \"blocked_countries\": $geoban_countries, $(_json_verdict_members geoban)},"

    # Bot Guard
    local json_botguard_enabled=false
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/botguard/main.conf" ]]; then
        local bg_val=""
        bg_val=$(grep -m1 "^HTTP_BOTGUARD_ENABLED=" "${NFTBAN_CONFIG_DIR}/conf.d/botguard/main.conf.local" 2>/dev/null | cut -d'=' -f2- | tr -d '"' || true)
        [[ -z "$bg_val" ]] && bg_val=$(grep -m1 "^HTTP_BOTGUARD_ENABLED=" "${NFTBAN_CONFIG_DIR}/conf.d/botguard/main.conf" 2>/dev/null | cut -d'=' -f2- | tr -d '"' || true)
        [[ "$bg_val" == "true" ]] && json_botguard_enabled=true || true
    fi
    # v1.231.0 (FU-5): this is the MACHINE-READABLE surface and it had NO
    # existence probe at all. `nft list set ...` failing left the pre-seeded 0 in
    # place, and the grep on an empty capture then confirmed it, so an unreadable
    # or absent suspect set was published to every JSON consumer as the measured
    # figure 0. Unestablished counts now render as JSON null; a readable but
    # empty set still renders 0. Consumers MUST test for null — a `// 0` default
    # manufactures the same false zero by a longer route.
    local json_bg_v4=UNKNOWN json_bg_v6=UNKNOWN
    if [[ "$json_botguard_enabled" == "true" ]]; then
        # v1.80.0 FIX: Only count within "elements = { }" section
        local _json_bg_out_v4 _json_bg_out_v6
        # v1.231.0 EPIPE FAIL-TO-ZERO FIX, COMPOSED WITH THE UNKNOWN CONTRACT.
        # Same defect and same derivation as the human-render path above: a
        # short-circuiting `grep -q` consumer kills the producing subshell with
        # SIGPIPE, and pipefail reports a SUCCESSFUL MATCH as a failed pipeline
        # once the set exceeds ~43.7 KB. On this path the consequence is a JSON
        # document asserting ipv4_suspects: 0 for a set holding thousands --
        # machine-readable, so consumed without a human sanity check. Pure-bash
        # substring match: no pipe, size-independent.
        #
        # The read itself is now the existence probe (one `nft list set` per
        # family, its exit status kept), so "could not read" leaves UNKNOWN and
        # renders as JSON null, while "read it, holds nothing" is a known 0. The
        # pure-bash presence test is what keeps a large READABLE set from falling
        # through to the initialiser and being published as that 0.
        if _json_bg_out_v4=$(nft list set ip nftban http_bot_suspect 2>/dev/null); then
            json_bg_v4=0
            if [[ "$_json_bg_out_v4" == *'elements = {'* ]]; then
                json_bg_v4=$(echo "$_json_bg_out_v4" | sed -n '/elements = {/,/}/p' | grep -o ' timeout ' | wc -l) || json_bg_v4=0
            fi
        fi
        if _json_bg_out_v6=$(nft list set ip6 nftban http_bot_suspect6 2>/dev/null); then
            json_bg_v6=0
            if [[ "$_json_bg_out_v6" == *'elements = {'* ]]; then
                json_bg_v6=$(echo "$_json_bg_out_v6" | sed -n '/elements = {/,/}/p' | grep -o ' timeout ' | wc -l) || json_bg_v6=0
            fi
        fi
    fi
    echo "    \"botguard\": {\"enabled\": $json_botguard_enabled, \"ipv4_suspects\": $(nftban_count_json "$json_bg_v4"), \"ipv6_suspects\": $(nftban_count_json "$json_bg_v6")${_json_bg_verdict:+, $_json_bg_verdict}},"
    # v1.241 UX-5: DDoS, PortScan and BotScan had no object here; verdict members only (additive).
    echo "    \"ddos\": {$(_json_verdict_members ddos)},"
    echo "    \"portscan\": {$(_json_verdict_members portscan)},"
    echo "    \"botscan\": {$(_json_verdict_members botscan)},"

    # Tunnel Suspicion
    local json_tunnel_enabled=false
    local tunnel_val=""
    tunnel_val=$(grep -m1 "^NFTBAN_TUNNEL_ENABLED=" "${NFTBAN_CONFIG_DIR}/conf.d/tunnel/main.conf.local" 2>/dev/null | cut -d'=' -f2- | tr -d '"' || true)
    [[ -z "$tunnel_val" ]] && tunnel_val=$(grep -m1 "^NFTBAN_TUNNEL_ENABLED=" "${NFTBAN_CONFIG_DIR}/conf.d/tunnel/main.conf" 2>/dev/null | cut -d'=' -f2- | tr -d '"' || true)
    [[ "$tunnel_val" == "YES" ]] && json_tunnel_enabled=true
    local json_tunnel_high=0 json_tunnel_med=0
    if [[ "$json_tunnel_enabled" == "true" ]]; then
        local _tsd="${NFTBAN_DATA_DIR:-/var/lib/nftban}/tunnel"
        if [[ -d "$_tsd" ]]; then
            for _tsf in "${_tsd}"/*.state; do
                [[ ! -f "$_tsf" ]] && continue
                local _tlvl
                _tlvl=$(head -1 "$_tsf" 2>/dev/null | cut -d'|' -f3)
                case "$_tlvl" in
                    HIGH) json_tunnel_high=$((json_tunnel_high + 1)) ;;
                    MEDIUM) json_tunnel_med=$((json_tunnel_med + 1)) ;;
                esac
            done
        fi
    fi
    echo "    \"tunnel\": {\"enabled\": $json_tunnel_enabled, \"high\": $json_tunnel_high, \"medium\": $json_tunnel_med, \"advisory_only\": true},"

    # Feeds — feed FILE count (enabled feed files). v1.167 PR-1: unified via the
    # shared nftban_feed_file_count() helper (BUG-CtCount-feeds). The pre-v1.167
    # `find *.txt | wc -l` counted every on-disk file (incl. disabled/orphans);
    # the helper counts ENABLED feed files via the canonical v1.141 PR-C
    # resolution, matching the other feed surfaces. The "count" label is a FILE
    # count, so it routes through nftban_feed_file_count (not the IP-total).
    local feeds_count=0
    if declare -f nftban_feed_file_count >/dev/null 2>&1; then
        feeds_count=$(nftban_feed_file_count)
    elif [[ -d "${NFTBAN_DATA_DIR}/feeds" ]]; then
        feeds_count=$(find "${NFTBAN_DATA_DIR}/feeds" -name "*.txt" -type f 2>/dev/null | wc -l || true)
    fi
    feeds_count="${feeds_count:-0}"
    echo "    \"feeds\": {\"count\": $feeds_count, $(_json_verdict_members feeds)}"
    echo "  },"

    # v1.243: what is confirmed per module (null = it could not be worked out). Additive.
    local _json_cov _json_dims
    _json_cov=$(_status_module_coverage "$_json_verdicts" json) || _json_cov=""
    echo "  \"module_coverage\": ${_json_cov:-null},"
    _json_dims=$(_status_dimensions "$json_runtime_raw" "$_json_verdicts" "$_json_cov") || _json_dims=""
    echo "  \"dimensions\": ${_json_dims:-null},"

    # Timers
    echo "  \"timers\": {"
    local timer_list=("nftban-health.timer" "nftban-core-feeds.timer" "nftban-core-geoip.timer" "nftban-maintenance.timer" "nftban-unified-exporter.timer" "nftban-queue.timer" "nftban-suricata-update.timer" "nftban-snapshot.timer" "nftban-rbl-check.timer" "nftban-tunnel.timer" "nftban-pro-inventory.timer" "nftban-pro-license.timer" "nftban-update-check.timer" "nftban-update-apply.timer")
    local timer_json=""
    for timer in "${timer_list[@]}"; do
        local timer_name="${timer%.timer}"
        timer_name="${timer_name#nftban-}"
        local timer_active=false
        _unit_is_active "$timer" && timer_active=true
        [[ -n "$timer_json" ]] && timer_json+=","
        timer_json+="\"$timer_name\": $timer_active"
    done
    echo "    $timer_json"
    echo "  }"

    echo "}"


    # Exit marker for testing validation
    command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "status"

    # v1.66.0: Exit code contract — 0=PROTECTED, 1=DEGRADED, 2=DOWN
    case "$json_base_state" in
        PROTECTED) return 0 ;;
        DEGRADED)
            [[ "${NFTBAN_EXIT_COMPAT:-}" == "v1" ]] && return 0
            return 1
            ;;
        *) return 2 ;;
    esac
}

check_service_clean() {
    # Check and display service status with clean format (dot leaders)
    # Args: service_name systemd_unit
    local name="$1"
    local unit="$2"

    # Pad name with dots for alignment
    local padded_name
    padded_name=$(printf "%-16s" "$name")
    padded_name="${padded_name// /.}"

    # Check if unit exists
    # v1.153 UX-A5: one consistent term — "not installed (optional add-on)".
    if ! systemctl list-unit-files "$unit" --no-legend 2>/dev/null | grep -q "$unit"; then
        printf "  %s not installed (optional add-on)\n" "$padded_name"
        return 0
    fi

    # Check if active
    if ! _unit_is_active "$unit"; then
        # For timer-triggered services, check if the corresponding timer is active
        local timer_unit="${unit%.service}.timer"
        if _unit_is_active "$timer_unit"; then
            printf "  %s TIMER (scheduled)\n" "$padded_name"
            return 0
        fi
        # Check if enabled but not running
        if systemctl is-enabled "$unit" >/dev/null 2>&1; then
            printf "  %s ENABLED (stopped)\n" "$padded_name"
        else
            printf "  %s INACTIVE (optional)\n" "$padded_name"
        fi
        return 0
    fi

    # Active - get details
    local pid mem_mb uptime_str=""
    pid=$(systemctl show "$unit" --property=MainPID --value 2>/dev/null || echo "")

    if [[ -n "$pid" ]] && [[ "$pid" != "0" ]]; then
        # Memory in MB
        mem_mb=$(ps -o rss= -p "$pid" 2>/dev/null | awk '{printf "%.1fMB", $1/1024}' || echo "")

        # Uptime
        local uptime_sec
        uptime_sec=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || uptime_sec=""
        if [[ "$uptime_sec" =~ ^[0-9]+$ ]]; then
            if [[ $uptime_sec -ge 86400 ]]; then
                uptime_str="$((uptime_sec / 86400))d"
            elif [[ $uptime_sec -ge 3600 ]]; then
                uptime_str="$((uptime_sec / 3600))h"
            else
                uptime_str="$((uptime_sec / 60))m"
            fi
        fi

        local details=""
        [[ -n "$pid" ]] && details="pid:$pid"
        [[ -n "$mem_mb" ]] && details="${details:+$details }$mem_mb"
        [[ -n "$uptime_str" ]] && details="${details:+$details }up:$uptime_str"

        printf "  %s ACTIVE (%s)\n" "$padded_name" "$details"
    else
        printf "  %s ACTIVE\n" "$padded_name"
    fi
    return 0
}

show_usage() {
    cat <<'EOF'
nftban status — Global system status overview

USAGE:
  nftban status [OPTIONS]

OPTIONS:
  --json          Output in JSON format
  --brief         One-line output for CI/fleet/monitoring; the health word is
                  'unknown' when no health result is recorded
  --quiet         Suppress suggestions and tips
  --help          Show this help

DESCRIPTION:
  Displays a consolidated overview of:
    • System information (hostname, kernel, uptime)
    • Firewall status (nftables, rules, bans)
    • Service status (nftables, login-alert)
    • Protection modules (DDoS, port-scan, Cloudflare, feeds)
    • Health check summary
    • Recent activity statistics

READING THE OUTPUT (plain words):
  Four separate answers Each has its own evidence; none of them changes another.
                        1. Firewall protection: are the rules in the kernel?
                        2. Monitoring coverage: is everything that runs here watched?
                        3. Configuration integrity: are your settings valid and in effect?
                        4. Verification freshness: how old is the proof?
                        UNKNOWN or UNVERIFIED = it could not be checked, never "good".
                        In --json: "dimensions"; "attention" says whether to act.
  Firewall              PROTECTED = rules loaded, nftband active. DEGRADED or DOWN:
                        run 'nftban health check'. INACTIVE = NFTBan is installed
                        but not active, a normal state: "Activation" says whether
                        another firewall blocks it, and what to do.
  Installed version     CONSISTENT = the package and the installed files match.
  Last install/upgrade  "Completed successfully" with the time in UTC; anything else
                        prints the details and the recovery step below it.
  Ban entries           Kernel set ENTRIES. A prefix or a range of addresses counts
                        once, so entries are fewer than addresses. The feed row
                        also shows the number of addresses.
  Local ban set         Admin bans AND module bans (BotScan and others write here).
  Campaign /24s         BotScan HTTP campaign prefixes (ports 80/443 only).
  Bans (24h)            bans.log records of the last 24 hours (date and time).
  BotGuard              Live per-request HTTP guard. OFF is a valid choice.
  BotScan               Periodic web access-log scanner, separate from BotGuard.
                        "Alerts only" = records detections, is not set to ban.
                        "Timer active" = scans are scheduled; the result is on
                        "Scan coverage". "Awaiting first recorded scan" after a
                        reboot is normal until the timer runs.
                        Counters and full detail: 'nftban botscan status'.
  --json keeps the machine states (COMMITTED, health_state tokens, timestamps).

SUBCOMMANDS:
  pending, queue  Show pending/queued daemon operations

EXAMPLES:
  nftban status                Show full status dashboard
  nftban status --json         Output as JSON
  nftban status --quiet        Show status without tips

SEE ALSO:
  nftban health check         Protection verdict (read-only)
  nftban health diagnostics   Full diagnostics
  nftban firewall validate    Detailed firewall info
  nftban stats dashboard      Detailed statistics
EOF
}

# =============================================================================
# SUBCOMMAND: pending (v1.43.0 P3-25)
# =============================================================================

_nftban_status_pending() {
    # Show pending/queued operations from the daemon opqueue
    # Args: [--json]

    local json_mode=0
    for arg in "$@"; do
        [[ "$arg" == "--json" || "$arg" == "-j" ]] && json_mode=1 || true
    done

    # Load IPC module
    if ! declare -f nft_ipc_queue_status >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" || true
        fi
    fi

    # Check daemon availability
    if ! declare -f nft_ipc_is_daemon_running >/dev/null 2>&1 || ! nft_ipc_is_daemon_running; then
        if [[ $json_mode -eq 1 ]]; then
            echo '{"success":false,"error":"daemon not running","pending":[]}'
        else
            echo "Daemon is not running — no pending operations"
        fi
        return 1
    fi

    # Query daemon status (includes queue depth)
    local response
    response=$(nft_ipc_queue_status 2>/dev/null) || {
        if [[ $json_mode -eq 1 ]]; then
            echo '{"success":false,"error":"IPC query failed","pending":[]}'
        else
            echo "ERROR: Failed to query daemon status" >&2
        fi
        return 1
    }

    if [[ $json_mode -eq 1 ]]; then
        echo "$response" | jq '{
            success: true,
            queue_depth: (.queue_depth // .pending_count // 0),
            total_applied: (.total_applied // 0),
            total_dropped: (.total_dropped // 0)
        }' 2>/dev/null || echo "$response"
    else
        local depth applied dropped
        depth=$(echo "$response" | jq -r '.queue_depth // .pending_count // 0' 2>/dev/null || echo "0")
        applied=$(echo "$response" | jq -r '.total_applied // 0' 2>/dev/null || echo "0")
        dropped=$(echo "$response" | jq -r '.total_dropped // 0' 2>/dev/null || echo "0")

        echo "NFTBan Pending Operations"
        echo "========================="
        echo ""
        echo "  Queue depth:     $depth"
        echo "  Total applied:   $applied"
        echo "  Total dropped:   $dropped"
        echo ""
        if [[ "$depth" == "0" ]]; then
            echo "  No pending operations."
        else
            echo "  $depth operations waiting to be applied."
        fi
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_status

# =============================================================================
# DIRECT EXECUTION SUPPORT
# =============================================================================

# If executed directly (not sourced), run the command handler
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_status "$@"
fi
