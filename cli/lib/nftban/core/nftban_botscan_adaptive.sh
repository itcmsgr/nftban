#!/usr/bin/env bash
# =============================================================================
# NFTBan - BotScan smart-adaptive controller (v1.207) — pressure/backlog/health
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_botscan_adaptive"
# meta:type="core"
# meta:header="BotScan smart-adaptive control loop"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-06-26"
# meta:description="v1.207 BotScan smart-adaptive controller. Pure-shell control loop that REUSES existing signals (watchdog pressure trend /var/lib/nftban/watchdog/trend_hourly.json + live /proc/loadavg + BotScan forward-cursor proc-offsets backlog) to derive a deterministic pressure_state (NORMAL/ELEVATED/HIGH/CRITICAL), backlog_state (DRAINING/STABLE/GROWING/STARVED) and scan_mode (FULL/PREFILTERED/FAIR_SHARE/SURVIVAL) that MODULATE the existing prefilter/budget/rotation; an additive run-state/counters file (botscan/runstate.json) + a health model that NEVER reports 0-clean when input was not scanned (disabled!=clean, blind!=clean, throttled visible); and a RECORDING-DISCIPLINE guard (a disabled+never-run module emits NO scan counters/noise). Reads existing CPU/RAM/load trend — does NOT create a duplicate host-vitals store. No nft schema change; no daemon."
# meta:input="watchdog trend_hourly.json, /proc/loadavg, BotScan proc-offsets, BOTSCAN_ENABLED"
# meta:output="botscan/runstate.json (additive); pressure_state/scan_mode/health_state strings"
# meta:depends="nftban_botscan.sh,nftban_watchdog.sh"
# meta:inventory.files="/var/lib/nftban/botscan/runstate.json"
# meta:inventory.binaries="awk,jq"
# meta:inventory.env_vars="BOTSCAN_ENABLED,BOTSCAN_SCAN_BUDGET_SECS,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="none"
# meta:inventory.network="none"
# meta:inventory.privileges="root:read-metrics"
# =============================================================================
set -Eeuo pipefail
# IFS intentionally NOT set globally (codebase convention; avoids ifs-tampering).
# Every field-splitting read sets IFS locally per-read (e.g. `IFS=' ' read ...`).
[[ -n "${NFTBAN_BOTSCAN_ADAPTIVE_LOADED:-}" ]] && return 0
readonly NFTBAN_BOTSCAN_ADAPTIVE_LOADED=1

# nftban_uint_vars: a number read from a file is checked before it is used (v1.242)
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_uint_vars >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

: "${NFTBAN_DATA_DIR:=/var/lib/nftban}"
readonly _BS_RUNSTATE="${NFTBAN_DATA_DIR}/botscan/runstate.json"
readonly _BS_OFFSET_DIR="${NFTBAN_DATA_DIR}/botscan/proc-offsets"
readonly _BS_WATCHDOG_TREND="${NFTBAN_DATA_DIR}/watchdog/trend_hourly.json"
# v1.208 — durable BotScan pressure/mode trend (append-only, bounded). REUSES the
# watchdog trend for host load/mem/iowait; this file holds only BotScan's own
# per-run decision + the cheap load_ratio. NO duplicate host-vitals store.
readonly _BS_TREND="${NFTBAN_DATA_DIR}/botscan/trend.jsonl"
: "${BOTSCAN_TREND_RETENTION:=500}"   # keep last N records (bounded)

# --- cheap live load ratio (load1 / nproc) ----------------------------------
nftban_botscan_load_ratio() {
    local load1 _ rest ncpu
    if ! IFS=' ' read -r load1 _ rest < /proc/loadavg 2>/dev/null; then echo "0"; return 0; fi
    ncpu=$(nproc 2>/dev/null || echo 1); [[ "$ncpu" -ge 1 ]] || ncpu=1
    awk -v l="$load1" -v c="$ncpu" 'BEGIN{ if(c<1)c=1; printf "%.2f", l/c }'
}

# --- smoothed pressure inputs from the EXISTING watchdog trend (no new store) -
# Echoes "load5 mem_pct iowait_pct" (best-effort; "0 0 0" if trend absent).
nftban_botscan_watchdog_pressure() {
    if [[ -f "$_BS_WATCHDOG_TREND" ]] && command -v jq &>/dev/null; then
        jq -r '(.samples // []) | (last // {}) | "\(.load_5m // 0) \(.mem_percent // 0) \(.iowait_percent // 0)"' \
            "$_BS_WATCHDOG_TREND" 2>/dev/null || echo "0 0 0"
    else
        echo "0 0 0"
    fi
}

# --- per-vhost backlog from the EXISTING forward cursor (file_size - offset) --
# Args: log files. Echoes "backlog_bytes vhosts_behind".
#
# v1.240 (fleet audit 2026-12-06: srv2 backlog=STARVED every cycle with ~4 KB of real
# lag). This read the cursor as a plain number, but the reader writes
# "<inode>:<offset>" (lib/nftban_http_logs.sh nftban_http_read_incremental), so the
# offset was always 0 and the backlog was the whole size of every file. It also built
# the key with `tr / _` of the full path, while the reader keys spool files as
# BOTSCAN_SPOOL_CURSOR_NS + basename (nftban_http_cursor_key). The backlog now uses
# the reader's key and the reader's start rule: a cursor for another inode, or past
# the end of the file, means the reader starts again at 0.
nftban_botscan_backlog() {
    local bytes=0 behind=0 f key ns off ino cur_ino sz
    for f in "$@"; do
        [[ -f "$f" ]] || continue
        sz=$(stat -c %s "$f" 2>/dev/null || echo 0)
        cur_ino=$(stat -c %i "$f" 2>/dev/null || echo 0)
        ns=""
        [[ "$f" == "${BOTSCAN_SPOOL_DIR:-/var/lib/nftban/botscan/spool}"/* ]] \
            && ns="${BOTSCAN_SPOOL_CURSOR_NS:-_botscan_spool_}"
        if declare -F nftban_http_cursor_key >/dev/null 2>&1; then
            key=$(NFTBAN_HTTP_CURSOR_NS="$ns" nftban_http_cursor_key "$f")
        else
            key=$(printf '%s' "$f" | tr '/' '_')
        fi
        ino=0; off=0
        if [[ -r "$_BS_OFFSET_DIR/$key" ]]; then
            IFS=':' read -r ino off < "$_BS_OFFSET_DIR/$key" 2>/dev/null || { ino=0; off=0; }
        fi
        [[ "$ino" =~ ^[0-9]+$ ]] || ino=0
        [[ "$off" =~ ^[0-9]+$ ]] || off=0
        [[ "$ino" == "$cur_ino" && "$off" -le "$sz" ]] || off=0
        if [[ "$sz" -gt "$off" ]]; then bytes=$(( bytes + sz - off )); behind=$(( behind + 1 )); fi
    done
    echo "$bytes $behind"
}

# --- deterministic pressure_state ------------------------------------------
# Args: load_ratio runtime_ratio budget_hit_recent(0/1) mem_pct iowait_pct
nftban_botscan_pressure_state() {
    local lr="${1:-0}" rr="${2:-0}" bh="${3:-0}" mem="${4:-0}" io="${5:-0}"
    awk -v lr="$lr" -v rr="$rr" -v bh="$bh" -v mem="$mem" -v io="$io" 'BEGIN{
        st="NORMAL"
        if (lr>=1.0 || rr>=0.5 || mem>=80 || io>=20) st="ELEVATED"
        if (lr>=2.0 || rr>=0.7 || mem>=90 || io>=35) st="HIGH"
        if (lr>=4.0 || rr>=0.9 || bh==1)             st="CRITICAL"
        print st
    }'
}

# --- backlog_state ----------------------------------------------------------
# Args: backlog_bytes prev_backlog_bytes
#
# v1.240: GROWING also needs a backlog larger than one per-file read slice
# (BOTSCAN_SCAN_MAX_BYTES_PER_FILE, default 256 KiB). Below that the next cycle's
# first pass reads all of it, and the relative 25 % rule measured noise: a few KB of
# new requests after an empty cycle (0 -> 3 KB) reported GROWING, so health_state
# DEGRADED_BACKLOG_GROWING on quiet hosts.
nftban_botscan_backlog_state() {
    local now="${1:-0}" prev="${2:-0}" floor="${BOTSCAN_SCAN_MAX_BYTES_PER_FILE:-262144}"
    [[ "$now" =~ ^[0-9]+$ ]] || now=0; [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
    [[ "$floor" =~ ^[0-9]+$ ]] || floor=262144
    if   [[ "$now" -eq 0 ]]; then echo "DRAINING"
    elif [[ "$now" -gt $(( prev + prev/4 + 1 )) && "$now" -gt "$floor" ]]; then echo "GROWING"
    elif [[ "$now" -lt $(( prev - prev/4 )) ]]; then echo "DRAINING"
    elif [[ "$now" -gt 67108864 ]]; then echo "STARVED"   # >64MiB behind = starved
    else echo "STABLE"; fi
}

# --- scan_mode from pressure + backlog --------------------------------------
nftban_botscan_select_mode() {
    local pressure="${1:-NORMAL}" backlog="${2:-STABLE}"
    case "$pressure" in
        CRITICAL) echo "SURVIVAL" ;;
        HIGH)     echo "FAIR_SHARE" ;;
        ELEVATED) [[ "$backlog" == "STARVED" || "$backlog" == "GROWING" ]] && echo "FAIR_SHARE" || echo "PREFILTERED" ;;
        *)        [[ "$backlog" == "STARVED" ]] && echo "FAIR_SHARE" || echo "FULL" ;;
    esac
}

# --- health_state (INVARIANT: 0-clean only if input was actually scanned) ----
# Args: enabled(true/false) lines_scanned bots_found budget_hit backlog_state has_input(0/1) error(0/1)
#       lines_read sources_unreadable sources_missing sources_not_understood
#
# v1.242 (BUG-BOTSCAN-QUIET-CYCLE-REPORTED-AS-INPUT-BLIND-COVERAGE-DEGRADED): lines_scanned is
# what is left AFTER the prefilter, so 0 is the normal result for harmless traffic and proves
# nothing about the source. lines_read (counted BEFORE the prefilter) decides. A caller that
# does not say how many lines were read gets the old answer: 0 scanned is then unexplained.
nftban_botscan_health_state() {
    local en="${1:-true}" scanned="${2:-0}" bots="${3:-0}" bh="${4:-0}" bl="${5:-STABLE}" hasin="${6:-0}" err="${7:-0}"
    local rd="${8:-}" unreadable="${9:-0}" missing="${10:-0}" blind="${11:-0}"
    [[ "$err" == "1" ]] && { echo "ERROR_RUNTIME_FAILURE"; return; }
    [[ "$en" != "true" ]] && { echo "DISABLED_BY_CONFIG"; return; }      # disabled != clean
    [[ "$bh" == "1" ]] && { echo "DEGRADED_BUDGET_HIT"; return; }
    [[ "$bl" == "GROWING" || "$bl" == "STARVED" ]] && { echo "DEGRADED_BACKLOG_GROWING"; return; }
    [[ "$unreadable" -gt 0 ]] && { echo "DEGRADED_SOURCE_UNREADABLE"; return; }
    [[ "$missing" -gt 0 ]] && { echo "DEGRADED_SOURCE_MISSING"; return; }
    [[ "$blind" -gt 0 ]] && { echo "DEGRADED_INPUT_BLIND"; return; }
    [[ "${bots:-0}" -gt 0 ]] && { echo "OK_SCANNED_BOTS_FOUND"; return; }
    [[ "${scanned:-0}" -gt 0 ]] && { echo "OK_SCANNED_NO_BOTS"; return; }
    if [[ "$hasin" == "1" && "$rd" =~ ^[0-9]+$ ]]; then
        [[ "$rd" -gt 0 ]] && { echo "OK_NEW_LINES_HARMLESS"; return; }
        echo "OK_NO_NEW_INPUT"; return
    fi
    echo "DEGRADED_INPUT_BLIND"   # nothing scanned and nobody can say why: never clean
}

# --- v1.242: the state of every log source in this scan ----------------------
# One of: NO_NEW_LINES        readable, nothing new since the last read
#         HARMLESS_ONLY       new lines, the prefilter kept none for examination
#         EXAMINED_NO_MATCH   new lines examined, no line rule matched
#         FINDINGS            new lines, at least one line rule matched
#         MISSING             set in BOTSCAN_LOG_PATHS, but no such file     (degraded)
#         UNREADABLE          exists, but its lines cannot be read           (degraded)
#         STOPPED_EARLY       unread lines are left for the next scan        (degraded)
# Kept in this process only and written into runstate.json (sources[]).
declare -gA _BS_SRC=() _BS_SRC_KEY=()
declare -ga _BS_SRC_ORDER=()

# Args: path state lines_read lines_after_prefilter lines_examined [cause]
nftban_botscan_source_set() {
    local n="${1//[|\"\\]/_}" c="${6:-}" old
    n="${n//[[:cntrl:]]/_}"; c="${c//[|\"\\]/_}"; c="${c//[[:cntrl:]]/_}"
    old="${_BS_SRC[$n]:-}"
    [[ -n "$old" ]] || _BS_SRC_ORDER+=("$n")
    # A fault the collector reported is not cleared by the part that could be read.
    case "${old%%|*}" in
        MISSING|UNREADABLE|STOPPED_EARLY) _BS_SRC["$n"]="${old%%|*}|${3:-0}|${4:-0}|${5:-0}|${old##*|}"; return 0 ;;
    esac
    _BS_SRC["$n"]="$2|${3:-0}|${4:-0}|${5:-0}|$c"
    return 0
}
nftban_botscan_source_count() {
    local k n=0
    for k in "${!_BS_SRC[@]}"; do [[ "${_BS_SRC[$k]%%|*}" == "$1" ]] && n=$((n + 1)); done
    printf '%s' "$n"
}
nftban_botscan_sources_json() {
    local k st rd ps ex c out="" sep=""
    for k in "${_BS_SRC_ORDER[@]}"; do
        IFS='|' read -r st rd ps ex c <<< "${_BS_SRC[$k]}"
        out+="${sep}{\"name\":\"$k\",\"state\":\"$st\",\"lines_read\":$rd,\"lines_after_prefilter\":$ps,\"lines_examined\":$ex,\"cause\":\"$c\"}"
        sep=","
    done
    printf '[%s]' "$out"
}

# The collector's own per-source result ("STATE|canonical path|path as found"), from its fresh
# record for this spool. Return 1 = no such record (no collector, stale, or an older version).
nftban_botscan_collector_sources() {
    local spool="${BOTSCAN_SPOOL_DIR:-/var/lib/nftban/botscan/spool}"
    local ss="${BOTSCAN_SPOOL_STATUS_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool.status}"
    local k v ts="" dir="" age; local -a recs=()
    [[ -r "$ss" ]] || return 1
    while IFS='=' read -r k v; do case "$k" in
        ts) ts="$v" ;; spool_dir) dir="$v" ;; source) recs+=("$v") ;;
    esac; done < "$ss"
    [[ "$dir" == "$spool" && "$ts" =~ ^[0-9]+$ && ${#recs[@]} -gt 0 ]] || return 1
    age=$(( $(date +%s) - ts ))
    (( age >= 0 && age <= _BS_COLLECTOR_FRESH_SEC )) || return 1
    printf '%s\n' "${recs[@]}"
}

# Start the source list of a scan: what the collector reported, else the access logs this
# account can see but not read; plus every BOTSCAN_LOG_PATHS entry that nothing covers.
# Args: the files this scan is going to read.
nftban_botscan_sources_begin() {
    local rec="" st canon found g f d hit has_rec=0
    local -a known=("$@") globs_set=() m=()
    _BS_SRC=(); _BS_SRC_KEY=(); _BS_SRC_ORDER=()
    if rec="$(nftban_botscan_collector_sources)"; then
        has_rec=1
        while IFS='|' read -r st canon found; do
            known+=("$canon" "$found"); _BS_SRC_KEY["${canon//\//_}"]="$canon"
            case "$st" in
                UNREADABLE)  nftban_botscan_source_set "$canon" UNREADABLE 0 0 0 "the collector cannot open it" ;;
                READ_FAILED) nftban_botscan_source_set "$canon" UNREADABLE 0 0 0 "the collector could not copy its new lines to the spool" ;;
                NOT_READ)    nftban_botscan_source_set "$canon" STOPPED_EARLY 0 0 0 "$found" ;;
                *)           nftban_botscan_source_set "$canon" NO_NEW_LINES ;;
            esac
        done <<< "$rec"
    elif declare -F nftban_http_candidate_globs >/dev/null 2>&1 && ! nftban_botscan_collector_feeding; then
        while IFS= read -r g; do
            [[ -n "$g" ]] || continue
            mapfile -t m < <(compgen -G "$g" 2>/dev/null || true)
            for f in "${m[@]}"; do
                [[ -f "$f" && ! -r "$f" ]] || continue
                _nftban_http_is_nonaccess_name "$f" && continue
                nftban_botscan_source_set "$f" UNREADABLE 0 0 0 "no read permission for the scanner account"
            done
        done < <(nftban_http_candidate_globs "$(nftban_http_detect_panel)")
    fi
    IFS=$' \t\n' read -ra globs_set <<< "${BOTSCAN_LOG_PATHS:-}"
    for g in "${globs_set[@]}"; do
        hit=0
        # shellcheck disable=SC2053  # the entry is a glob by definition
        for f in "${known[@]}"; do [[ -n "$f" && "$f" == $g ]] && { hit=1; break; }; done
        (( hit )) && continue
        mapfile -t m < <(compgen -G "$g" 2>/dev/null || true)
        if (( ${#m[@]} > 0 )); then
            if (( has_rec )); then
                nftban_botscan_source_set "$g" UNREADABLE 0 0 0 "the collector does not read this path"
            elif ! nftban_botscan_collector_feeding; then
                for f in "${m[@]}"; do
                    [[ -r "$f" ]] || nftban_botscan_source_set "$f" UNREADABLE 0 0 0 "no read permission for the scanner account"
                done
            fi
            continue
        fi
        # No match: absent, or hidden behind a directory this account may not enter.
        d="${g%%[\*\?\[]*}"; d="${d%/*}"
        while [[ -n "$d" && ! -e "$d" ]]; do d="${d%/*}"; done
        d="${d:-/}"
        if [[ -x "$d" && ( "$g" != *[\*\?\[]* || -r "$d" ) ]]; then
            nftban_botscan_source_set "$g" MISSING 0 0 0 "set in BOTSCAN_LOG_PATHS, but no such file"
        else
            nftban_botscan_source_set "$g" UNREADABLE 0 0 0 "the scanner account may not enter $d"
        fi
    done
    return 0
}

# --- v1.242: why a scan is degraded (ONE text for health, status and botscan status) ---------
# Args: health_state [runstate.json]. Prints "cause<TAB>effect<TAB>next action"; return 1 = the
# state is not a degraded one this function knows.
nftban_botscan_state_reason() {
    local hs="$1" rs="${2:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json}"
    local want="" names="" done_n="" all="" old=0
    case "$hs" in
        DEGRADED_SOURCE_UNREADABLE|DEGRADED_INPUT_BLIND) want="UNREADABLE" ;;
        DEGRADED_SOURCE_MISSING)  want="MISSING" ;;
        DEGRADED_BACKLOG_GROWING|DEGRADED_BUDGET_HIT) want="STOPPED_EARLY" ;;
        *) return 1 ;;
    esac
    if [[ -r "$rs" ]] && command -v jq >/dev/null 2>&1; then
        names="$(jq -r --arg s "$want" '[.sources[]? | select(.state == $s) | "\(.name) (\(.cause))"]
            | if length == 0 then "" else (.[0:2] | join(", ")) + (if length > 2 then " and \(length - 2) more" else "" end) end' "$rs" 2>/dev/null)" || names=""
        IFS=' ' read -r done_n all old < <(jq -r '"\(.vhosts_scanned // "?") \((.vhosts_scanned // 0) + (.vhosts_deferred // 0)) \(if has("lines_read_last") then 0 else 1 end)"' "$rs" 2>/dev/null) || true
    fi
    case "$hs" in
        DEGRADED_SOURCE_UNREADABLE)
            printf 'log not readable: %s\trequests in it are not checked\tnftban botscan logs --detect\n' "${names:-name not recorded}" ;;
        DEGRADED_SOURCE_MISSING)
            printf 'configured log not found: %s\trequests to that site are not checked\tcorrect BOTSCAN_LOG_PATHS in /etc/nftban/conf.d/botscan/main.conf.local\n' "${names:-name not recorded}" ;;
        DEGRADED_BUDGET_HIT)
            printf 'the last scan reached its time limit (%s of %s log files)\tthe rest is checked by the next scans, so detection is late\tno action if it is rare; if it repeats, raise BOTSCAN_SCAN_BUDGET_SECS\n' "${done_n:-?}" "${all:-?}" ;;
        DEGRADED_BACKLOG_GROWING)
            printf 'log lines were left unread%s\tthose requests are checked late or not at all\tno action if it is rare; if it repeats: nftban health botscan\n' "${names:+: $names}" ;;
        DEGRADED_INPUT_BLIND)
            if [[ "$old" == 1 ]]; then
                printf 'recorded by an older version that could not tell a quiet log from an unread one\tthe coverage of that scan is unknown\twait for the next scan (every 10 minutes); it records the real state\n'
            elif [[ -n "$names" ]]; then
                printf 'log lines not understood: %s\trequests in it are not checked\tuse the combined access log format for this log\n' "$names"
            else
                printf 'some log sources were not scanned\tthe coverage of that scan is unknown\tnftban botscan logs --detect\n'
            fi ;;
    esac
    return 0
}

# --- v1.242: the last recorded scan in words, for 'nftban botscan status' ---------------------
nftban_botscan_last_scan_text() {
    local rs="${1:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json}" l hs ts rd ps ex c e n now
    [[ -e "$rs" ]] || { echo "Last scan:      none recorded yet"; return 0; }
    command -v jq >/dev/null 2>&1 && l="$(jq -r '[.health_state // "UNKNOWN", .last_run_ts // 0, .lines_read_last // "not measured", .lines_after_prefilter_last // "not measured", .lines_examined_last // "not measured"] | map(tostring) | join("|")' "$rs" 2>/dev/null)" || l=""
    [[ -n "$l" ]] || { echo "Last scan:      UNKNOWN ($rs cannot be read)"; return 0; }
    IFS='|' read -r hs ts rd ps ex <<< "$l"
    now=$(date +%s)
    if [[ "$ts" =~ ^[0-9]+$ ]] && (( ts > 0 && ts <= now )); then echo "Last scan:      $(( now - ts ))s ago, state $hs"
    else echo "Last scan:      time unknown, state $hs"; fi
    echo "  Lines:        read $rd, left after the prefilter $ps, examined $ex"
    jq -r '(.sources // []) as $s | if ($s | length) == 0 then "  Sources:      not recorded" else
        "  Sources:      \($s | length): " + ([["NO_NEW_LINES","no new lines"],["HARMLESS_ONLY","only harmless lines"],["EXAMINED_NO_MATCH","lines examined, no match"],["FINDINGS","findings"],["MISSING","MISSING"],["UNREADABLE","NOT READABLE"],["STOPPED_EARLY","NOT FULLY READ"]]
        | map(. as $k | ($s | map(select(.state == $k[0])) | length) as $n | select($n > 0) | "\($k[1]) \($n)") | join(", ")),
        ([$s[] | select(.state == "MISSING" or .state == "UNREADABLE" or .state == "STOPPED_EARLY")] | (.[0:10][] | "    \(.state): \(.name) (\(.cause))"), (if length > 10 then "    and \(length - 10) more" else empty end)) end' "$rs" 2>/dev/null || true
    if l="$(nftban_botscan_state_reason "$hs" "$rs")"; then
        IFS=$'\t' read -r c e n <<< "$l"
        echo "  Cause:        $c"; echo "  Effect:       $e"; echo "  Next:         $n"
    fi
    return 0
}

# --- v1.239: is the collector feeding the scanner? (ONE answer) --------------
# BUG-HEALTH-BOTSCAN-COVERAGE-DISAGREES-WITH-BOTSCAN-LOGS-VERDICT (dns3 v1.238.4,
# DirectAdmin + LiteSpeed). The access logs there are unreadable by the nftban
# account; nftban-botscan-collector reads them and appends new requests to the
# spool, and the scanner reaps each spool file once it has read it. On a quiet
# host the spool is therefore EMPTY at most scans. The scanner then fell back to
# direct discovery, found nothing it could read, and recorded NO_INPUT_DISCOVERED,
# so `nftban health` and `nftban status` said COVERAGE DEGRADED while
# `nftban botscan logs` (which happened to see a fresh spool file) said OK.
#
# This function is the one derivation all of them use:
#   fed  = a non-empty readable spool file exists (new requests waiting), OR
#          the collector's own record (spool.status, rewritten every cycle) is
#          for THIS spool dir, is fresh, is not backpressured and says it read
#          at least one access log (sources>0).
# A record without sources= (older collector), a stale record or another spool
# dir is NOT fed: the caller keeps its uncovered verdict.
# Fresh = 3 collector cycles: nftban-botscan-collector.timer OnUnitActiveSec=5min
# + RandomizedDelaySec=1min -> 360s worst gap, x3.
_BS_COLLECTOR_FRESH_SEC=1080
nftban_botscan_collector_feeding() {
    local spool="${BOTSCAN_SPOOL_DIR:-/var/lib/nftban/botscan/spool}" f
    [[ -d "$spool" ]] || return 1
    for f in "$spool"/*; do [[ -f "$f" && -r "$f" && -s "$f" ]] && return 0; done
    local ss="${BOTSCAN_SPOOL_STATUS_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool.status}"
    [[ -r "$ss" ]] || return 1
    local k v ts="" bp="" src="" dir=""
    while IFS='=' read -r k v; do case "$k" in
        ts) ts="$v" ;; backpressure) bp="$v" ;; sources) src="$v" ;; spool_dir) dir="$v" ;;
    esac; done < "$ss"
    [[ "$dir" == "$spool" && "$bp" == "0" && "$src" =~ ^[0-9]+$ && "$ts" =~ ^[0-9]+$ ]] || return 1
    (( src > 0 )) || return 1
    local age=$(( $(date +%s) - ts ))
    (( age >= 0 && age <= _BS_COLLECTOR_FRESH_SEC )) || return 1
    return 0
}

# v1.242: "fed" says that the collector runs and sees logs, not that it could read all of them.
# Prints "<logs it could not read> <logs it reported>"; "0 0" with a record of an older collector.
nftban_botscan_collector_unread() {
    local ss="${BOTSCAN_SPOOL_STATUS_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/spool.status}" k v bad=0 all=0
    [[ -r "$ss" ]] && while IFS='=' read -r k v; do
        [[ "$k" == source ]] || continue
        all=$((all+1)); case "$v" in UNREADABLE\|*|READ_FAILED\|*) bad=$((bad+1)) ;; esac
    done < "$ss"
    printf '%s %s' "$bad" "$all"
}

# --- RECORDING DISCIPLINE: should we record this run at all? -----------------
# Returns 0 (record) only if BotScan is enabled OR a meaningful prior run-state
# exists. A disabled+never-run module records nothing (no counters/noise).
nftban_botscan_should_record() {
    [[ "${BOTSCAN_ENABLED:-true}" == "true" ]] && return 0
    [[ -f "$_BS_RUNSTATE" ]] && return 0   # previously ran → preserve/mark disabled
    return 1                                # disabled + never ran → no record
}

# --- write additive run-state/counters (schema-free) ------------------------
# Reads prior counters to accumulate *_total. Honors recording discipline.
#
# v1.231.0 P0-C (G-02) — THE WRITER MUST NOT MINT AN OK IT WAS NEVER TOLD.
# health_state used to default to OK_SCANNED_NO_BOTS when the caller supplied
# none, so a run that never classified itself recorded a clean verdict as DURABLE
# TRUTH in runstate.json — the health reader's primary input surface. A fall-
# through OK at the writer is worse than one at a reader: it outlives the process,
# and every downstream surface then faithfully reports it.
#
# The default is now UNKNOWN. That is not a new state: it is exactly what
# _nftban_health_botscan_facts already synthesises when run-state is absent or
# unreadable, and what the reader already NAMES as non-OK (P0-C G-05). "The run
# did not say" and "there is nothing to read" are the same epistemic position and
# now carry the same value.
#
# All three production call sites pass health_state explicitly
# (nftban_botscan.sh:1661 DISABLED_BY_CONFIG, :1682 NO_INPUT_DISCOVERED, :1908 the
# classifier's verdict; v1.239 adds OK_NO_NEW_INPUT for a collector-fed host whose
# spool is empty), so this changes no classified run — only the unclassified
# one that should never have read as clean.
nftban_botscan_record_runstate() {
    # k=v pairs on argv: ts dur lines_seen lines_scanned lines_prefiltered
    #   lines_skipped_pressure backlog_bytes backlog_lines vhosts_scanned
    #   vhosts_deferred signals unique_ips bans already_banned_skipped pressure_state
    #   scan_mode backlog_state health_state disabled_reason
    #   v1.242: lines_read (before the prefilter), lines_after_prefilter, lines_examined,
    #   sources_json. Not passed = not measured = null, never 0. lines_seen_total and
    #   lines_scanned_total keep their meaning (lines EXAMINED, i.e. after the prefilter).
    local -A v=(); local kv
    for kv in "$@"; do v["${kv%%=*}"]="${kv#*=}"; done
    if ! nftban_botscan_should_record; then return 0; fi
    mkdir -p "${_BS_RUNSTATE%/*}" 2>/dev/null || true
    # accumulate totals from prior file
    local p_bh=0 p_seen=0 p_scan=0 p_pf=0 p_skip=0 p_sig=0 p_ban=0 p_abs=0 p_edge=0 p_read=0 p_since=0
    if [[ -f "$_BS_RUNSTATE" ]] && command -v jq &>/dev/null; then
        IFS=' ' read -r p_bh p_seen p_scan p_pf p_skip p_sig p_ban p_abs p_edge p_read p_since < <(
            jq -r '"\(.budget_hit_total//0) \(.lines_seen_total//0) \(.lines_scanned_total//0) \(.lines_prefiltered_total//0) \(.lines_skipped_pressure_total//0) \(.signals_emitted_total//0) \(.bans_emitted_total//0) \(.already_banned_skipped_total//0) \(.shared_edge_skipped_total//0) \(.lines_read_total//0) \(.lines_counted_since_ts//0)"' "$_BS_RUNSTATE" 2>/dev/null) || true
    fi
    nftban_uint_vars p_bh p_seen p_scan p_pf p_skip p_sig p_ban p_abs p_edge p_read p_since
    local pf_status="NOT_MEASURED_YET"
    [[ "$p_since" -eq 0 && -n "${v[lines_read]:-}" ]] && p_since="${v[ts]:-0}"
    [[ "$p_since" -gt 0 ]] && pf_status="MEASURED"
    local en="${BOTSCAN_ENABLED:-true}"
    cat > "${_BS_RUNSTATE}.tmp" <<EOF
{
  "enabled": ${en/true/true},
  "last_run_ts": ${v[ts]:-0},
  "last_duration_sec": ${v[dur]:-0},
  "budget_hit_total": $(( p_bh + ${v[budget_hit]:-0} )),
  "lines_seen_total": $(( p_seen + ${v[lines_seen]:-0} )),
  "lines_scanned_total": $(( p_scan + ${v[lines_scanned]:-0} )),
  "lines_prefiltered_total": $(( p_pf + ${v[lines_prefiltered]:-0} )),
  "lines_prefiltered_status": "$pf_status",
  "lines_read_total": $(( p_read + ${v[lines_read]:-0} )),
  "lines_counted_since_ts": $p_since,
  "lines_read_last": ${v[lines_read]:-null},
  "lines_after_prefilter_last": ${v[lines_after_prefilter]:-null},
  "lines_examined_last": ${v[lines_examined]:-null},
  "sources": ${v[sources_json]:-[]},
  "lines_skipped_pressure_total": $(( p_skip + ${v[lines_skipped_pressure]:-0} )),
  "backlog_bytes": ${v[backlog_bytes]:-0},
  "backlog_lines": ${v[backlog_lines]:-0},
  "vhosts_scanned": ${v[vhosts_scanned]:-0},
  "vhosts_deferred": ${v[vhosts_deferred]:-0},
  "unique_ips_flagged_last": ${v[unique_ips]:-0},
  "signals_emitted_total": $(( p_sig + ${v[signals]:-0} )),
  "bans_emitted_total": $(( p_ban + ${v[bans]:-0} )),
  "already_banned_skipped_total": $(( p_abs + ${v[already_banned_skipped]:-0} )),
  "shared_edge_skipped_last": ${v[shared_edge_skipped]:-0},
  "shared_edge_skipped_total": $(( p_edge + ${v[shared_edge_skipped]:-0} )),
  "shared_edge_ranges": ${v[shared_edge_ranges]:-0},
  "last_budget_hit": ${v[budget_hit]:-0},
  "pressure_state": "${v[pressure_state]:-NORMAL}",
  "scan_mode": "${v[scan_mode]:-FULL}",
  "backlog_state": "${v[backlog_state]:-STABLE}",
  "health_state": "${v[health_state]:-UNKNOWN}",
  "disabled_reason": "${v[disabled_reason]:-}"
}
EOF
    mv -f "${_BS_RUNSTATE}.tmp" "$_BS_RUNSTATE" 2>/dev/null || rm -f "${_BS_RUNSTATE}.tmp"
    # v1.208 — append one durable trend record (gated by should_record above).
    nftban_botscan_trend_append v
    return 0
}

# --- v1.208 durable trend append (append-only, bounded, dedupe-aware) --------
# Args: name of the assoc array `v` populated in record_runstate (passed by name).
nftban_botscan_trend_append() {
    local -n _v="$1" 2>/dev/null || return 0
    # v1.231.0 P0-C (G-02) — the trend writer repeated record_runstate's OK default
    # verbatim, so a caller that supplied no health_state minted a durable OK on
    # BOTH surfaces. Same rule, same reason: see record_runstate's health_state
    # field above. UNKNOWN is what the health reader already synthesises for
    # unmeasured authority and already names as non-OK.
    local hs="${_v[health_state]:-UNKNOWN}"
    mkdir -p "${_BS_TREND%/*}" 2>/dev/null || true
    # Dedupe consecutive identical ZERO-PROGRESS records. A no-web host (no logs →
    # NO_INPUT_DISCOVERED) or a quiet host (OK_NO_NEW_INPUT, OK_NEW_LINES_HARMLESS) re-emits the same state every cycle — do NOT fill the
    # trend with identical no-progress lines. Any record that scanned > 0 lines is
    # always recorded (real signal); a state CHANGE is always recorded.
    local _scanned="${_v[lines_scanned]:-0}"
    if [[ "${_scanned:-0}" -eq 0 && -s "$_BS_TREND" ]]; then
        local _last; _last=$(tail -1 "$_BS_TREND" 2>/dev/null)
        [[ "$_last" == *"\"health_state\":\"$hs\""* ]] && return 0
    fi
    local _host; _host=$(hostname -s 2>/dev/null || echo unknown)
    local rec
    rec=$(printf '{"ts":%s,"host":"%s","source":"botscan","health_state":"%s","pressure_state":"%s","scan_mode":"%s","backlog_state":"%s","last_duration_sec":%s,"budget_hit":%s,"lines_scanned":%s,"bans_emitted":%s,"vhosts_scanned":%s,"vhosts_deferred":%s,"backlog_bytes":%s,"load_ratio":"%s"}' \
        "${_v[ts]:-0}" "$_host" "$hs" "${_v[pressure_state]:-NORMAL}" "${_v[scan_mode]:-FULL}" "${_v[backlog_state]:-STABLE}" \
        "${_v[dur]:-0}" "${_v[budget_hit]:-0}" "${_v[lines_scanned]:-0}" "${_v[bans]:-0}" \
        "${_v[vhosts_scanned]:-0}" "${_v[vhosts_deferred]:-0}" "${_v[backlog_bytes]:-0}" "${_v[load_ratio]:-0}")
    # atomic append under flock (processor is single-instance, but guard anyway)
    {
        flock -w 2 9 2>/dev/null || true
        printf '%s\n' "$rec" >> "$_BS_TREND"
        # bounded retention: trim to last N
        local _n; _n=$(wc -l < "$_BS_TREND" 2>/dev/null || echo 0)
        if [[ "${_n:-0}" -gt "${BOTSCAN_TREND_RETENTION:-500}" ]]; then
            tail -n "${BOTSCAN_TREND_RETENTION:-500}" "$_BS_TREND" > "${_BS_TREND}.tmp" 2>/dev/null \
                && mv -f "${_BS_TREND}.tmp" "$_BS_TREND" 2>/dev/null || rm -f "${_BS_TREND}.tmp"
        fi
    } 9>>"$_BS_TREND" 2>/dev/null || true
    return 0
}

# --- v1.208 trend history summary (answers the operator questions) ----------
nftban_botscan_history() {
    if [[ ! -s "$_BS_TREND" ]]; then echo "No BotScan trend history yet ($_BS_TREND absent/empty)."; return 0; fi
    command -v jq >/dev/null 2>&1 || { echo "(jq unavailable — raw tail:)"; tail -10 "$_BS_TREND"; return 0; }
    local total; total=$(wc -l < "$_BS_TREND" 2>/dev/null)
    echo "BotScan trend history — $total records ($_BS_TREND)"
    echo "─────────────────────────────────────────"
    echo "  Scan modes:"
    jq -r '.scan_mode' "$_BS_TREND" 2>/dev/null | sort | uniq -c | awk '{printf "    %-12s %s\n", $2, $1}'
    echo "  Health states:"
    jq -r '.health_state' "$_BS_TREND" 2>/dev/null | sort | uniq -c | awk '{printf "    %-26s %s\n", $2, $1}'
    local bh; bh=$(jq -r 'select(.budget_hit==1)|.host' "$_BS_TREND" 2>/dev/null | sort | uniq -c | awk '{printf "%s(%s) ", $2, $1}')
    echo "  Budget-hit by host: ${bh:-none}"
    local grow; grow=$(jq -r 'select(.backlog_state=="GROWING")|.host' "$_BS_TREND" 2>/dev/null | sort -u | tr '\n' ' ')
    echo "  Backlog GROWING (any record): ${grow:-none}"
    echo "  Last OK scan:       $(jq -rc 'select(.health_state|startswith("OK_"))|"\(.ts) \(.host) \(.scan_mode) scanned=\(.lines_scanned)"' "$_BS_TREND" 2>/dev/null | tail -1 || echo none)"
    echo "  Last DEGRADED scan: $(jq -rc 'select(.health_state|startswith("DEGRADED_"))|"\(.ts) \(.host) \(.health_state) backlog=\(.backlog_state)"' "$_BS_TREND" 2>/dev/null | tail -1 || echo none)"
    return 0
}

# --- one-line operator advisory from the run-state --------------------------
nftban_botscan_advisory() {
    [[ "${BOTSCAN_ENABLED:-true}" != "true" ]] && { echo "BotScan: DISABLED (by config) — not scanning; not 'clean'."; return; }
    [[ -f "$_BS_RUNSTATE" ]] && command -v jq &>/dev/null || { echo "BotScan: no run recorded yet."; return; }
    local hs mode pr scan bans dur bl
    IFS=' ' read -r hs mode pr scan bans dur bl < <(jq -r '"\(.health_state) \(.scan_mode) \(.pressure_state) \(.lines_scanned_total) \(.bans_emitted_total) \(.last_duration_sec) \(.backlog_state)"' "$_BS_RUNSTATE" 2>/dev/null)
    case "$hs" in
        OK_SCANNED_*)              echo "BotScan: OK — mode=$mode, scanned ${scan} lines, ${bans} bans, backlog ${bl,,}." ;;
        WARN_PARTIAL_PROGRESS|DEGRADED_PRESSURE_THROTTLED) echo "BotScan: WARN — $hs (mode=$mode, pressure=$pr); coverage reduced but VISIBLE (not clean)." ;;
        DEGRADED_*)                echo "BotScan: DEGRADED — $hs (mode=$mode, pressure=$pr); NOT clean."
                                   local c="" e="" n=""
                                   IFS=$'\t' read -r c e n < <(nftban_botscan_state_reason "$hs") || true
                                   [[ -n "$c" ]] && printf '  Cause: %s\n  Effect: %s\n  Next: %s\n' "$c" "$e" "$n" ;;
        DISABLED_BY_CONFIG)        echo "BotScan: DISABLED (by config)." ;;
        OK_NO_NEW_INPUT)           echo "BotScan: OK — no new requests since the last scan." ;;
        OK_NEW_LINES_HARMLESS)     echo "BotScan: OK — new requests were read, none needed a closer look." ;;
        NO_INPUT_DISCOVERED)       echo "BotScan: NO INPUT — no web access logs found on this host (not scanning; not 'clean'). Informational on a non-web host." ;;
        *)                         echo "BotScan: $hs (mode=$mode)." ;;
    esac
    [[ "$pr" == "HIGH" || "$pr" == "CRITICAL" ]] && echo "Host pressure: $pr — primary load may be the web/db stack; consider web-layer mitigation."
}
