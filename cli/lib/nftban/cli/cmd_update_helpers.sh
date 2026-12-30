#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.3.0 - Update Command Helper Functions
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Helper functions for update command
#
# meta:name="cmd_update_helpers"
# meta:type="cli"
# meta:header="Update Command Helpers"
# meta:version="1.60.1"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Helper functions for update command (logging, dpkg repair, immutable flags)"
# meta:depends="cmd_update.sh"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
# meta:created_date="2026-02-04"
# =============================================================================

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_CLI_UPDATE_HELPERS_LOADED:-}" ]] && return 0
_NFTBAN_CLI_UPDATE_HELPERS_LOADED=1

# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it. This file is also
# sourced on its own (update preflight tests, update tooling).
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir nftban_root_dir nftban_log_read >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/log_append.sh" || true

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# _update_failed_marker_age <file>: seconds since the failed update that root recorded in state/update_failed.
# Returns 1 when there is no such record. A file that root does not own, a link, and a date in the future
# count as no record; the next failed update replaces the file (nftban_put_line).
_update_failed_marker_age() {
    local owner="" mtime="" now
    [[ -f "$1" && ! -L "$1" ]] || return 1
    IFS=' ' read -r owner mtime <<< "$(stat -c '%u %Y' -- "$1" 2>/dev/null)" || return 1
    [[ "$owner" == 0 && "$mtime" =~ ^[0-9]+$ ]] || return 1
    now=$(date +%s)
    (( mtime <= now )) || return 1
    echo $(( now - mtime ))
}

_update_log() {
    local level="$1"
    shift
    local msg="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')

    # v1.199 GATE-A (BUG-INSTALLER-PER-RUN-FORENSIC-LOG-MISSING / human.log-empty):
    # construct the canonical formatted line ONCE, then project it to every file
    # sink so the aggregate log and the per-run human slice can never drift in
    # format. The terminal keeps its own icon-decorated projection below.
    local _line="[$timestamp] [$level] $msg"

    # Aggregate lifecycle log (unchanged destination/behavior).
    nftban_make_dir "$(dirname "$UPDATE_LOG_FILE")" || true
    nftban_log_line "$UPDATE_LOG_FILE" "$_line" || true

    # Active per-run human slice (update-runs/<run_id>/human.log). Only while a
    # forensic run is active (FORENSIC_HUMAN set by _forensic_begin). Fail-safe
    # and non-blocking: a per-run append failure must never break an update,
    # rollback, or install (mirrors the aggregate-log `|| true` posture).
    if [[ -n "${FORENSIC_HUMAN:-}" ]]; then
        printf '%s\n' "$_line" >> "$FORENSIC_HUMAN" 2>/dev/null || true
    fi

    # Output to terminal
    case "$level" in
        INFO)  echo "  $msg" ;;
        OK)    echo "  ✓ $msg" ;;
        WARN)  echo "  ⚠ $msg" ;;
        ERROR) echo "  ✗ $msg" >&2; _NFTBAN_RUN_ERROR_LINES+=("[ERROR] $msg") ;;
    esac
    # v1.232.0: every real line pushes the next heartbeat back — the heartbeat
    # speaks only into silence, never over live output.
    _update_mark_output
}

# v1.242 UPDATE-02: ERROR messages of this run; the final summary counts and shows them.
_NFTBAN_RUN_ERROR_LINES=()

# v1.198 R1b-3: fixed-phase progress marker for the full `nftban update` run.
# Emits "[n/total] <phase>[ — <hint>]" through _update_log (timestamped in the
# log, prefixed on the terminal). Presentation only — there is NO progress bar
# and NO dynamic state machine; it does not change update logic, ordering, or
# the rc contract. The total is a fixed phase count for a full run.
_NFTBAN_UPDATE_PHASE_TOTAL="${_NFTBAN_UPDATE_PHASE_TOTAL:-6}"
_NFTBAN_UPDATE_PHASE_DONE=0   # v1.215.0: last phase reached (for the final "Completed phases: N/M")
_update_phase() {
    local n="$1" name="$2" hint="${3:-}"
    _NFTBAN_UPDATE_PHASE_DONE="$n"   # side-effect only; the emitted marker string is unchanged
    _update_log INFO "[${n}/${_NFTBAN_UPDATE_PHASE_TOTAL}] ${name}${hint:+ — ${hint}}"
}

# =============================================================================
# PROGRESS VISIBILITY (v1.232.0)
# =============================================================================
# BUG-LONG-CONVERGENCE-OPERATION-NO-PROGRESS-VISIBILITY.
#
# The Install phase announced "package install may take up to 60s". Measured
# wall-clock on the 2026-09-18 fleet run: monitor 244s (rebuild alone ~3m12s),
# srv3 277s, dns1 79s, srv1 75s, lab4 73s, lab2 39s. The 60s figure is wrong on
# every large-ruleset host, and it is the specific string that manufactured the
# operator's false expectation: on monitor the terminal printed "Installing DEB
# package..." and then nothing for over three minutes, so a working installer
# and a hung one looked identical.
#
#   A BOUND THE SYSTEM DOES NOT ENFORCE IS NOT A PROGRESS INDICATOR.
#
# The replacement is deliberately NOT a percentage — nothing here can measure
# fractional completion, and a fabricated bar would repeat the same error in a
# friendlier font. What is emitted instead is only what is actually known:
# elapsed time, liveness, and the inner installer's own phase.
_NFTBAN_UPDATE_HEARTBEAT_SECS="${NFTBAN_UPDATE_HEARTBEAT_SECS:-25}"
# Poll cadence. Deliberately finer than the emit interval so the silence test is
# accurate; overridable so the contract can be exercised without real waits.
_NFTBAN_UPDATE_HEARTBEAT_POLL="${NFTBAN_UPDATE_HEARTBEAT_POLL:-5}"
_NFTBAN_UPDATE_HEARTBEAT_PID=""
_NFTBAN_UPDATE_HEARTBEAT_LABEL=""
_NFTBAN_UPDATE_OUTPUT_STAMP=""

# Record that SOMETHING was printed. The heartbeat speaks only into silence, so
# every real line must push the next beat back.
_update_mark_output() {
    [[ -n "$_NFTBAN_UPDATE_OUTPUT_STAMP" ]] || return 0
    date +%s > "$_NFTBAN_UPDATE_OUTPUT_STAMP" 2>/dev/null || true
}

# Seconds -> "3m12s" / "45s". Operators read durations, not raw seconds.
_update_fmt_elapsed() {
    local s="${1:-0}"
    if (( s < 60 )); then
        printf '%ds' "$s"
    else
        printf '%dm%02ds' $(( s / 60 )) $(( s % 60 ))
    fi
}

# Newest inner-installer phase, or empty. The installer writes greppable
# "[PHASE] <name> start|end" lines (cmd/nftban-installer/phases.go); surfacing
# the newest START is how the outer updater reports what the inner one is doing
# instead of leaving the operator with a blank terminal.
_update_installer_phase() {
    local f="${FORENSIC_ILOG_FILE:-${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log}"
    local line
    line=$(nftban_log_read "$f" | tail -n 200 | grep -F '[PHASE]' | tail -n 1) || return 0
    [[ -n "$line" ]] || return 0
    case "$line" in
        *"[PHASE]"*" start"*)
            line="${line##*\[PHASE\] }"
            printf '%s' "${line% start*}"
            ;;
    esac
    return 0
}

# _update_heartbeat_start <label>
# Emits ONE line per interval, and ONLY when nothing else has printed in that
# interval. Never floods; never claims progress it cannot observe.
_update_heartbeat_start() {
    _NFTBAN_UPDATE_HEARTBEAT_LABEL="${1:-installation}"
    command -v date >/dev/null 2>&1 || return 0
    [[ -z "$_NFTBAN_UPDATE_HEARTBEAT_PID" ]] || return 0

    _NFTBAN_UPDATE_OUTPUT_STAMP=$(nftban_mktemp nftban_update_hb 2>/dev/null) || {
        _NFTBAN_UPDATE_OUTPUT_STAMP=""; return 0; }
    date +%s > "$_NFTBAN_UPDATE_OUTPUT_STAMP" 2>/dev/null || true

    local started label stamp interval poll
    started=$(date +%s)
    label="$_NFTBAN_UPDATE_HEARTBEAT_LABEL"
    stamp="$_NFTBAN_UPDATE_OUTPUT_STAMP"
    interval="$_NFTBAN_UPDATE_HEARTBEAT_SECS"
    poll="$_NFTBAN_UPDATE_HEARTBEAT_POLL"

    (
        # Poll faster than the interval so the silence test is accurate, but
        # still emit at most one line per interval.
        while sleep "$poll"; do
            [[ -f "$stamp" ]] || exit 0
            local now last quiet
            now=$(date +%s 2>/dev/null) || exit 0
            last=$(cat "$stamp" 2>/dev/null) || exit 0
            [[ -n "$last" ]] || exit 0
            quiet=$(( now - last ))
            if (( quiet >= interval )); then
                local phase suffix=""
                phase=$(_update_installer_phase)
                [[ -n "$phase" ]] && suffix=" — installer phase: ${phase}"
                printf '  … still running: %s (%s elapsed)%s\n' \
                    "$label" "$(_update_fmt_elapsed $(( now - started )))" "$suffix"
                date +%s > "$stamp" 2>/dev/null || true
            fi
        done
    ) &
    _NFTBAN_UPDATE_HEARTBEAT_PID=$!
    return 0
}

# Stop the heartbeat. Kills by the EXACT recorded PID — never a pattern match —
# and removes the stamp first so the child exits even if the signal is missed.
_update_heartbeat_stop() {
    local total="${1:-}"
    [[ -n "$_NFTBAN_UPDATE_OUTPUT_STAMP" ]] && rm -f "$_NFTBAN_UPDATE_OUTPUT_STAMP" 2>/dev/null
    if [[ -n "$_NFTBAN_UPDATE_HEARTBEAT_PID" ]]; then
        kill "$_NFTBAN_UPDATE_HEARTBEAT_PID" 2>/dev/null || true
        wait "$_NFTBAN_UPDATE_HEARTBEAT_PID" 2>/dev/null || true
    fi
    _NFTBAN_UPDATE_HEARTBEAT_PID=""
    _NFTBAN_UPDATE_OUTPUT_STAMP=""
    if [[ -n "$total" ]] && [[ -n "$_NFTBAN_UPDATE_HEARTBEAT_LABEL" ]]; then
        printf '  ✓ %s completed in %s\n' \
            "$_NFTBAN_UPDATE_HEARTBEAT_LABEL" "$(_update_fmt_elapsed "$total")"
    fi
    _NFTBAN_UPDATE_HEARTBEAT_LABEL=""
    return 0
}

# v1.215.0 (OPEN_INSTALL_UPDATE_OBSERVABILITY, PR-1): the up-front progress contract —
# announce the total phase count + run_id + per-run log dir at the START of the run so the
# operator knows how many phases to expect and where the full record lives. Presentation
# only; identical for RPM and DEB (both flow through the same _cmd_update_main phases).
# Usage: _update_start_banner  (reads module-global _RUN_ID / FORENSIC_RUN_DIR)
_update_start_banner() {
    local run_id="${_RUN_ID:-${NFTBAN_RUN_ID:-n/a}}"
    local log_dir="${FORENSIC_RUN_DIR:-n/a}"
    echo ""
    echo "  NFTBan update started — ${_NFTBAN_UPDATE_PHASE_TOTAL} phases expected"
    echo "    run_id: ${run_id}"
    echo "    Logs:   ${log_dir}"
    echo ""
}

# v1.215.0 (OPEN_INSTALL_UPDATE_OBSERVABILITY, PR-1): one structured final operator
# summary, emitted on every terminal update path (COMMITTED/DEGRADED/FAILED/fallback).
# PRESENTATION ONLY — additive to the existing verdict blocks; does NOT change update
# logic, the rc contract, the per-run run.jsonl (untouched, machine-only), or the legacy
# "Updated: vX → vY" line. No lifecycle JSON is emitted here (v1.199 invariant preserved).
# Reads the module-global _RUN_ID / FORENSIC_RUN_DIR / UPDATE_LOG_FILE; failed-unit count
# is read LIVE at summary time. Usage:
#   _update_final_summary <result> <before_ver> <after_ver> <duration_s> <warnings> <validation>

# _update_classify_warnings: bucket the WARN/⚠ lines in THIS run's installer.log slice
# into operator-meaningful classes (v1.216.4) so a clean upgrade does not report generic
# scary warnings. Sets module globals used by _update_final_summary:
#   _NFTBAN_WARN_REAL      — warnings that require operator action
#   _NFTBAN_WARN_RECOVERED — transients that self-healed (e.g. a recovered timer restore)
#   _NFTBAN_WARN_ACCEPTED  — deliberate register-tracked exceptions (tmpfiles firewall-validate, v1.175)
#   _NFTBAN_WARN_EXTERNAL  — OS/package-manager advisories (needrestart, pending kernel) — not NFTBan
# W2 (tmpfiles exit 73) + W3 (unsafe path transition) are the SAME tmpfiles event → deduped to
# ONE accepted exception; needrestart/kernel lines dedup to one external advisory.
# Usage: _update_classify_warnings <installer_log> <before_line_count>
_update_classify_warnings() {
    local ilog="${1:-}" before="${2:-0}"
    _NFTBAN_WARN_REAL=0; _NFTBAN_WARN_RECOVERED=0; _NFTBAN_WARN_ACCEPTED=0; _NFTBAN_WARN_EXTERNAL=0
    # v1.229.10: RETAIN the actual REAL warning lines, not just a count. The summary told
    # the operator to "review N warning(s) requiring action" and then neither printed them
    # nor named where they were -- they existed only inside the per-run record the operator
    # was never pointed at.
    #   A COUNT IS NOT A FINDING.
    # Same authority, same parse, same classification -- only the text is now kept.
    _NFTBAN_WARN_REAL_LINES=()
    # ⛔ AN UNREADABLE SOURCE IS NOT "ZERO WARNINGS". This returned with every counter at 0
    # when the log was missing, which renders as "Action needed: NONE" -- a clean bill of
    # health derived from an absent observation.
    #   ABSENT SOURCE != NO FINDINGS
    _NFTBAN_WARN_SOURCE="READABLE"
    local text
    if ! text=$(set -o pipefail; nftban_log_read "$ilog" | tail -n +$((before + 1)) | tr -d '\0'); then
        _NFTBAN_WARN_SOURCE="UNREADABLE"
        return 0
    fi
    # Classify by SIGNATURE first (accepted/external lines often lack a WARN tag), skipping
    # the installer's own meta self-report; only genuinely warn-tagged remainder = REAL.
    # Order matters: specific signatures are matched before the generic WARN/non-fatal catch.
    local line _tmpfiles=0 _external=0
    while IFS= read -r line; do
        case "$line" in
            # v1.242 UPDATE-02: these carry no WARN tag and were never counted.
            *"[SECURITY]"*|*"[ERROR]"*|*"ERROR]"*|*": UNAVAILABLE — "*)                   _NFTBAN_WARN_REAL=$((_NFTBAN_WARN_REAL + 1)); _NFTBAN_WARN_REAL_LINES+=("$line"); continue ;;
            *"recovered — verified active"*)                                             _NFTBAN_WARN_RECOVERED=$((_NFTBAN_WARN_RECOVERED + 1)); continue ;;
            *"exit 73"*|*"unsafe path transition"*|*"firewall-validate"*)                 _tmpfiles=1; continue ;;                                       # W2/W3 accepted (deduped)
            *"Pending kernel"*|*needrestart*|*"deferred"*|*"Restarting services"*|*"outdated binaries"*) _external=1; continue ;;                        # W4 external (deduped)
            *"still inactive after restore"*)                                            _NFTBAN_WARN_REAL=$((_NFTBAN_WARN_REAL + 1)); _NFTBAN_WARN_REAL_LINES+=("$line"); continue ;;  # W1 real
            *", with "*"warning"*|*" warning — non-fatal"*|*"non-fatal"*)                 continue ;;                                                    # installer meta self-report — skip
            *"WARN"*|*"⚠"*)                                                              _NFTBAN_WARN_REAL=$((_NFTBAN_WARN_REAL + 1)); _NFTBAN_WARN_REAL_LINES+=("$line"); continue ;;  # any other warn-tagged line = real
        esac
    done <<< "$text"
    [[ "$_tmpfiles" -eq 1 ]] && _NFTBAN_WARN_ACCEPTED=1
    [[ "$_external" -eq 1 ]] && _NFTBAN_WARN_EXTERNAL=1
    return 0
}

# _update_pending_restart — prints why a restart is pending (rc 0), or rc 1. Read-only.
# Debian/Ubuntu write a marker; elsewhere a newer installed kernel of the running flavour decides.
_update_pending_restart() {
    local marker="${_NFTBAN_REBOOT_MARKER:-/run/reboot-required}" boot="${_NFTBAN_BOOT_DIR:-/boot}"
    local running="" newest="" k v
    running=$(uname -r 2>/dev/null) || running=""
    if [[ -n "$running" ]]; then
        newest="$running"
        for k in "$boot"/vmlinuz-*; do
            [[ -e "$k" ]] || continue
            v="${k##*/vmlinuz-}"
            [[ "$v" != *rescue* && "${v//[0-9._]/}" == "${running//[0-9._]/}" ]] || continue
            newest=$(printf '%s\n%s\n' "$newest" "$v" | LC_ALL=C sort -V | tail -n 1)
        done
    fi
    if [[ "$newest" != "$running" ]]; then
        printf 'kernel restart pending: running %s, installed %s' "$running" "$newest"
    elif [[ -e "$marker" ]]; then
        printf 'system restart pending: %s exists' "$marker"
    else
        return 1
    fi
}

# _update_collect_findings — adds to the counted list what the installer log does not hold: errors of
# the updater itself, an incomplete run record, a pending restart (v1.242 UPDATE-02). They go first,
# so the ten-line limit of the renderer never hides them. Call after _update_classify_warnings.
_update_collect_findings() {
    local found=() why=""
    _NFTBAN_RECORD_FAILED_EVENTS=0
    [[ -r "${FORENSIC_JSONL:-}" ]] \
        && _NFTBAN_RECORD_FAILED_EVENTS=$(grep -c '"redaction":"failed"' "$FORENSIC_JSONL" 2>/dev/null || true)
    [[ "${_NFTBAN_RECORD_FAILED_EVENTS:-0}" -gt 0 ]] \
        && found+=("run record incomplete: redaction failed in ${_NFTBAN_RECORD_FAILED_EVENTS} event(s), ${_NFTBAN_RECORD_WITHHELD:-0} value(s) withheld")
    why=$(_update_pending_restart) && found+=("$why")
    found+=("${_NFTBAN_RUN_ERROR_LINES[@]}")
    _NFTBAN_WARN_REAL_LINES=("${found[@]}" "${_NFTBAN_WARN_REAL_LINES[@]}")
    _NFTBAN_WARN_REAL=${#_NFTBAN_WARN_REAL_LINES[@]}
    return 0
}

# _update_finding_advice <line> — effect and next action of a counted line; nothing for a plain warning.
_update_finding_advice() {
    local effect="" next=""
    case "$1" in
        "run record incomplete:"*) effect="the withheld values were not written; the record of this update has gaps"
                                   next="keep the installer log; report it if the next update shows it again" ;;
        *"restart pending:"*)      effect="the installed update of the system is not active until the restart"
                                   next="plan a restart of the server; after it run: nftban health" ;;
        *"[SECURITY]"*)            effect="a protection step did not complete; affected content was withheld"
                                   next="read the installer log at this line, then run: nftban health" ;;
        *"feeds: UNAVAILABLE"*)    effect="it is not known whether the threat feeds are loaded"
                                   next="run: nftban feeds status" ;;
        *": UNAVAILABLE — "*)      effect="the result of this step is not known"
                                   next="run: nftban health" ;;
        *"ERROR]"*)                effect="a step of this update failed"
                                   next="read the installer log at this line, then run: nftban health" ;;
        *) return 0 ;;
    esac
    printf '        effect: %s\n        next:   %s\n' "$effect" "$next"
}

# _update_render_actionable_warnings <run_log_dir> <installer_log>
# Renders the REAL warnings the summary just counted, or names exactly where to read them.
# ⛔ NO SECOND STORE, NO SECOND PARSER: the lines come from _update_classify_warnings,
# the same authority that produced the count. A divergent renderer would be free to
# disagree with the number printed beside it.
_update_render_actionable_warnings() {
    local log_dir="${1:-}" ilog="${2:-}"
    if [[ "${_NFTBAN_WARN_SOURCE:-READABLE}" == "UNREADABLE" ]]; then
        printf "  %-20s %s\n" "Warnings:" "UNKNOWN — the run log could not be read (${ilog:-<no path>})"
        printf "  %-20s %s\n" "" "This is NOT a report of zero warnings."
    fi
    [[ "${_NFTBAN_WARN_REAL:-0}" -gt 0 ]] || return 0
    echo "  Warnings requiring action:"
    local n=0
    for _w in "${_NFTBAN_WARN_REAL_LINES[@]}"; do
        n=$((n + 1))
        [[ $n -gt 10 ]] && { echo "    … and $(( ${#_NFTBAN_WARN_REAL_LINES[@]} - 10 )) more"; break; }
        echo "    • ${_w}"
        _update_finding_advice "$_w"
    done
    # Always name the authority, even when every line was shown: the operator needs a
    # durable location, not only this terminal's scrollback.
    [[ -n "$log_dir" && "$log_dir" != "n/a" ]] && echo "    full run record: ${log_dir}"
    [[ -n "$ilog" ]] && echo "    installer log:   ${ilog}"
    echo ""
    return 0
}

_update_final_summary() {
    local result="${1:-UNKNOWN}" before="${2:-?}" after="${3:-?}" dur="${4:-?}"
    local warnings="${5:-0}" validation="${6:-unavailable}"
    # v1.242 UPDATE-07: readiness and action are part of this one summary, not a second block.
    local ready="${7:-}" action="${8:-}" operational="${9:-}"
    local run_id="${_RUN_ID:-${NFTBAN_RUN_ID:-n/a}}"
    local log_dir="${FORENSIC_RUN_DIR:-n/a}"
    local log_path="${UPDATE_LOG_FILE:-/var/log/nftban/update.log}"
    local failed_units
    failed_units=$(systemctl --failed --no-legend --plain list-units 'nftban*' 2>/dev/null | grep -c '^nftban' || true)
    failed_units=${failed_units//[^0-9]/}; failed_units=${failed_units:-0}
    [[ "$warnings" =~ ^[0-9]+$ ]] || warnings=0
    local phases_done="${_NFTBAN_UPDATE_PHASE_DONE:-0}" phases_total="${_NFTBAN_UPDATE_PHASE_TOTAL:-6}"

    echo ""
    echo "  ┌─ Update summary ─────────────────────────────────────"
    printf '  │ %-18s %s\n' "Result:"          "$result"
    printf '  │ %-18s %s\n' "Version:"         "v${before} → v${after} (${dur}s)"
    # v1.216.4: class-aware warning breakdown so a clean upgrade doesn't show a scary
    # generic count. Falls back to the plain count if warnings were not classified.
    if [[ "${_NFTBAN_WARN_SOURCE:-READABLE}" == "UNREADABLE" ]]; then
        printf '  │ %-18s %s\n' "Warnings:" "unknown (the installer log could not be read)"
    elif [[ -n "${_NFTBAN_WARN_REAL:-}" ]]; then
        printf '  │ %-18s %s\n' "Warnings:" "${_NFTBAN_WARN_REAL} action / ${_NFTBAN_WARN_RECOVERED:-0} recovered / ${_NFTBAN_WARN_ACCEPTED:-0} accepted / ${_NFTBAN_WARN_EXTERNAL:-0} external"
    else
        printf '  │ %-18s %s\n' "Warnings:" "$warnings"
    fi
    # v1.229.10 — this line read "Failed units: 0" while the SAME RUN carried
    # "ASSERT failed_units_postinstall_ok: FAIL — 2 failed" (monitor run
    # 20260824T211440Z-2782103). It reads as a contradiction, and an operator
    # takes the 0 as refuting the assertion.
    #
    # Neither is lying. They are two producers, two planes, two moments:
    #
    #   SUMMARY    here — `systemctl --failed` filtered to nftban,
    #              observed AT SUMMARY TIME
    #   ASSERTION  internal/installer/validate/assertions.go:654,
    #              observed AT POSTINSTALL TIME, Go validate plane
    #
    #   POSTINSTALL ASSERTION != SUMMARY-TIME OBSERVATION.
    #   TWO NUMBERS FROM ONE RUN MUST NOT DISAGREE WITHOUT SAYING WHY.
    #
    # The defect is that the summary never said WHICH MOMENT its number
    # describes. Naming the observation point removes the false contradiction
    # without touching either measurement.
    #
    # ⛔ DELIBERATELY NOT FIXED HERE: `systemctl --failed` does not show a unit in
    # activating/auto-restart (proven by FB-12, where it returned 0 across 75
    # consecutive restart-loop failures). Widening the query changes WHAT is
    # measured, not how it is described, and is a separate measurement-authority
    # decision. This PR is presentation only.
    printf '  │ %-18s %s\n' "Failed units:"    "${failed_units} (observed now, at summary time)"
    printf '  │ %-18s %s\n' "" "post-install assertions are reported separately and may differ"
    printf '  │ %-18s %s\n' "Validation:"      "$validation"
    [[ -n "$operational" ]] && printf '  │ %-18s %s\n' "Operational:" "$operational"
    [[ -n "$ready" ]]       && printf '  │ %-18s %s\n' "Upgrade readiness:" "$ready"
    [[ -n "$action" ]]      && printf '  │ %-18s %s\n' "Action needed:" "$action"
    printf '  │ %-18s %s\n' "Completed phases:" "${phases_done}/${phases_total}"
    [[ "${_NFTBAN_RECORD_FAILED_EVENTS:-0}" -gt 0 ]] \
        && printf '  │ %-18s %s\n' "Run record:" "INCOMPLETE (redaction failed in ${_NFTBAN_RECORD_FAILED_EVENTS} event(s))"
    printf '  │ %-18s %s\n' "Run ID:"          "$run_id"
    printf '  │ %-18s %s\n' "Log dir:"         "$log_dir"
    printf '  │ %-18s %s\n' "Log:"             "$log_path"
    printf '  │ %-18s %s\n' "History:"         "nftban update history"
    echo "  └──────────────────────────────────────────────────────"
    echo ""
}

_fix_broken_dpkg() {
    # Fix broken dpkg state left by interrupted installs
    # Safe to call even when dpkg is healthy - it will be a no-op
    # Returns: 0 on success or no dpkg, 1 on failure to repair

    if ! command -v dpkg &>/dev/null; then
        return 0
    fi

    # Check if dpkg has interrupted/broken packages
    local dpkg_audit
    dpkg_audit=$(dpkg --audit 2>&1) || true

    local needs_configure=0

    # dpkg --audit outputs nothing when everything is clean
    if [[ -n "$dpkg_audit" ]]; then
        needs_configure=1
        _update_log WARN "Broken dpkg state detected"
        _update_log INFO "dpkg audit: $(echo "$dpkg_audit" | head -3)"
    fi

    # Also check for packages in an inconsistent state
    if dpkg -l nftban 2>/dev/null | grep -qE "^(iF|iU|iW|iH|.R|.H)"; then
        needs_configure=1
        _update_log WARN "NFTBan package in inconsistent dpkg state"
    fi
    if dpkg -l nftban-core 2>/dev/null | grep -qE "^(iF|iU|iW|iH|.R|.H)"; then
        needs_configure=1
        _update_log WARN "NFTBan-core package in inconsistent dpkg state"
    fi

    # Also check /var/lib/dpkg/updates for pending triggers
    if [[ -d /var/lib/dpkg/updates ]] && compgen -G "/var/lib/dpkg/updates/*" >/dev/null 2>&1; then
        needs_configure=1
        _update_log WARN "Pending dpkg updates found"
    fi

    if [[ "$needs_configure" -eq 1 ]]; then
        _update_log INFO "Running dpkg --configure -a to fix broken state (edited config files are kept)..."
        # v1.241: a pending configure can raise a conffile question; keep the edited file, never prompt.
        if dpkg --force-confdef --force-confold --configure -a 2>&1 | while read -r line; do echo "    $line"; done; then
            _update_log OK "dpkg state repaired"
            return 0
        else
            _update_log ERROR "dpkg --configure -a failed"
            _update_log INFO "Manual intervention may be needed (as root): dpkg --force-confdef --force-confold --configure -a"
            return 1
        fi
    fi

    return 0
}

# =============================================================================
# Filesystem-restriction handling for update / repair / rollback (v1.234)
# =============================================================================
# BUG-UPDATE-STRIPS-ADMIN-IMMUTABLE-FLAGS / BUG-UPDATE-OWNED-FLAGS-NOT-RELOCKED.
# Before v1.234 this helper ran `chattr -i` on EVERY file under /usr/lib/nftban,
# /etc/nftban and /usr/sbin/nftban, silently removing flags an administrator or
# vendor had set, and nothing re-applied NFTBan's own flags when no package
# transaction ran.
#
# Contract (PR #1439 acceptance): one implementation, shared with the package
# scripts — cli/lib/nftban/lib/nftban_immutable_owned.sh:
#   1. Preflight over every package destination BEFORE any change (and before
#      `nftban update` inhibits timers or touches the daemon): IMMUTABLE,
#      APPEND-ONLY, READ-ONLY or WRITE-DENIED, each with the exact path.
#   2. NFTBan removes only flags whose ownership is PROVEN (record entry matched
#      by inode+ctime, or a pre-v1.234 installer.log 'set immutable' line at the
#      file's ctime). Unproven flags are administrator-owned: refused, never cleared.
#   3. _restore_owned_immutable_flags puts back exactly what this run removed.
_NFTBAN_IMMUT_LIB="${BASH_SOURCE[0]%/*}/../lib/nftban_immutable_owned.sh"
if [[ -r "$_NFTBAN_IMMUT_LIB" ]]; then
    # shellcheck source=cli/lib/nftban/lib/nftban_immutable_owned.sh
    . "$_NFTBAN_IMMUT_LIB"
fi

# Payload paths the next operation will create, replace or delete.
# Args: [SOURCE] — a .deb / .rpm package file or a .tar.gz backup.
_update_payload_paths() {
    local src="${1:-}"
    {
        if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W nftban-core >/dev/null 2>&1; then
            dpkg-query -L nftban-core
        elif command -v rpm >/dev/null 2>&1 && rpm -q nftban-core >/dev/null 2>&1; then
            rpm -ql nftban-core
        fi
        if [[ -n "$src" && -f "$src" ]]; then
            case "$src" in
                *.deb) dpkg-deb -c "$src" | awk '{print $6}' ;;
                *.rpm) rpm -qlp "$src" ;;
                *.tar.gz|*.tgz) tar -tzf "$src" ;;
            esac
        fi
        if declare -F _nftban_immut_fixed_dirs >/dev/null; then _nftban_immut_fixed_dirs; fi
    } 2>/dev/null | grep -v ' ' | sed -e 's#^\./#/#' -e 's#^\([^/]\)#/\1#' -e 's#/$##' -e '/^\/\.$/d' | grep -E '^/.+' | sort -u || true
}

_update_installed_conffiles() {
    {
        if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W nftban-core >/dev/null 2>&1; then
            dpkg-query -W -f='${Conffiles}\n' nftban-core | awk 'NF{print $1}'
        elif command -v rpm >/dev/null 2>&1 && rpm -q nftban-core >/dev/null 2>&1; then
            rpm -qc nftban-core
        fi
    } 2>/dev/null || true
}

# Read-only preflight. Args: [SOURCE]. Returns 0 = proceed, 1 = refused.
_update_fs_restriction_preflight() {
    local src="${1:-}" conff out rc=0 line
    if ! declare -F nftban_fs_preflight >/dev/null; then
        _update_log WARN "Filesystem restriction preflight UNMEASURED (library missing: $_NFTBAN_IMMUT_LIB)"
        return 0
    fi
    conff=$(nftban_mktemp) || { _update_log WARN "Filesystem restriction preflight UNMEASURED (mktemp failed)"; return 0; }
    _update_installed_conffiles > "$conff"
    out=$(_update_payload_paths "$src" | nftban_fs_preflight "$conff") || rc=$?
    rm -f "$conff"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        case "$line" in
            BLOCKED*)    _update_log ERROR "  ${line#BLOCKED }" ;;
            WARN*)       _update_log WARN "Filesystem restriction: ${line#WARN }" ;;
            UNMEASURED*) _update_log WARN "Filesystem restriction preflight UNMEASURED (not proof of no restriction): ${line#UNMEASURED }" ;;
        esac
    done <<< "$out"
    if (( rc != 0 )); then
        _update_log ERROR "Refusing before any change: the NFTBan package path(s) above cannot be modified."
        while IFS= read -r line; do
            _update_log INFO "${line#nftban: }"
        done < <(nftban_fs_preflight_report 2>&1)
        return 1
    fi
    return 0
}

_remove_immutable_flags() {
    # Args: [SOURCE] — package file or backup the caller is about to apply.
    # Returns 1 (and changes nothing) when the preflight refuses; 0 otherwise.
    _update_log INFO "Checking NFTBan package paths for immutable/read-only/permission restrictions..."
    _update_fs_restriction_preflight "${1:-}" || return 1
    declare -F nftban_immut_unlock_owned >/dev/null || return 0
    local line
    while IFS= read -r line; do
        case "$line" in
            UNLOCKED*)   _update_log OK "Temporarily unlocked NFTBan-owned file: ${line#UNLOCKED }" ;;
            NOT_PROVEN*) _update_log WARN "Immutable flag left in place (ownership not provable): ${line#NOT_PROVEN }" ;;
        esac
    done < <(nftban_immut_unlock_owned)
    return 0
}

# Put back exactly the NFTBan-owned +i flags removed earlier (record-proven: same
# inode and ctime as when NFTBan removed them). Idempotent; never adds a new flag.
_restore_owned_immutable_flags() {
    declare -F nftban_immut_relock_owned >/dev/null || return 0
    local line
    local rc=0
    while IFS= read -r line; do
        case "$line" in
            RELOCKED*)      _update_log OK "Re-applied NFTBan's immutable protection: ${line#RELOCKED }" ;;
            RELOCK_FAILED*) _update_log ERROR "Could NOT re-apply NFTBan's immutable protection on ${line#RELOCK_FAILED } (chattr +i failed) — the file is unprotected; re-apply it: chattr +i ${line#RELOCK_FAILED }"; rc=1 ;;
            NOT_RELOCKED*)  _update_log WARN "NFTBan unlocked ${line#NOT_RELOCKED } but the file changed since; protection not re-applied automatically — verify the file, then: chattr +i ${line#NOT_RELOCKED }"; rc=1 ;;
        esac
    done < <(nftban_immut_relock_owned)
    return $rc
}

_load_config() {
    if [[ -f "$UPDATE_CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$UPDATE_CONFIG_FILE" || true
    fi
}

_update_write_history() {
    # Write update result to JSON history file (keep last 9 entries)
    # Args: $1=from_version $2=to_version $3=status(ok|fail) $4=install_type $5=duration_secs
    local from_ver="$1" to_ver="$2" status="$3" install_type="$4" duration="$5"
    local history_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-history.json"
    local hostname_val
    hostname_val=$(timeout 2 hostname -f 2>/dev/null || hostname 2>/dev/null || echo "unknown")
    local ts
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

    local new_entry
    new_entry=$(printf '{"timestamp":"%s","from":"%s","to":"%s","status":"%s","type":"%s","duration_s":%s,"host":"%s"}' \
        "$ts" "$from_ver" "$to_ver" "$status" "$install_type" "$duration" "$hostname_val")

    mkdir -p "$(dirname "$history_file")" 2>/dev/null || true

    if command -v jq &>/dev/null && [[ -f "$history_file" ]] && jq empty "$history_file" 2>/dev/null; then
        # Prepend new entry + keep last 9
        local tmp_hist
        tmp_hist=$(mktemp "${history_file}.XXXXXX") || return 0
        jq --argjson entry "$new_entry" '[$entry] + . | .[0:9]' "$history_file" > "$tmp_hist" 2>/dev/null && \
            mv -f "$tmp_hist" "$history_file" || rm -f "$tmp_hist"
    else
        # First entry or no jq — write single-element array
        printf '[%s]\n' "$new_entry" > "$history_file" 2>/dev/null || true
    fi
    chmod 0640 "$history_file" 2>/dev/null || true
}


# =============================================================================
# v1.198.3 PR-A (BUG-WATCHDOG-TIMER-UPDATE-SWAP-EXEC203-RACE)
# -----------------------------------------------------------------------------
# Cadence timers (nftban-watchdog.timer @120s, nftban-maintenance.timer @15m)
# exec /usr/sbin/nftban. If one fires while `nftban update` is replacing /
# permission/attribute-toggling the binary, systemd hits a transient EXEC-203
# Permission-denied, latches the .service failed, and the post-install
# failed-unit assertion marks install_state=DEGRADED on an otherwise-healthy
# upgrade (reproduced on dns2 2026-06-22 20:23:24Z). These helpers transiently
# STOP the racing timers for the binary-swap critical section and RESTORE exactly
# the ones that were active — never mask, never enable a disabled timer.
# =============================================================================

# Timers that exec the nftban binary on a tight enough cadence to race the swap.
# watchdog = the proven 120s racer; maintenance = defensive 15m sibling.
_NFTBAN_UPDATE_CADENCE_TIMERS=("nftban-watchdog.timer" "nftban-maintenance.timer")
# Records exactly which timers THIS run stopped (so restore only re-starts those).
_NFTBAN_INHIBITED_TIMERS=""

# _update_inhibit_cadence_timers: stop the racing cadence timers that are
# currently active; record them for restore. Best-effort — never fail the update.
_update_inhibit_cadence_timers() {
    _NFTBAN_INHIBITED_TIMERS=""
    command -v systemctl >/dev/null 2>&1 || return 0
    local t
    for t in "${_NFTBAN_UPDATE_CADENCE_TIMERS[@]}"; do
        if systemctl is-active --quiet "$t" 2>/dev/null; then
            if systemctl stop "$t" 2>/dev/null; then
                _NFTBAN_INHIBITED_TIMERS="${_NFTBAN_INHIBITED_TIMERS:+$_NFTBAN_INHIBITED_TIMERS }$t"
            fi
        fi
    done
    [[ -n "$_NFTBAN_INHIBITED_TIMERS" ]] && _update_log INFO "Inhibited cadence timer(s) for the install window: ${_NFTBAN_INHIBITED_TIMERS}" || true
    return 0
}

# _update_restore_cadence_timers: re-start exactly the timers this run stopped.
# IDEMPOTENT (empty list = no-op), so it is safe to call from both the normal
# path and a scoped INT/TERM trap. Never enables a timer that was disabled.
_update_restore_cadence_timers() {
    [[ -z "${_NFTBAN_INHIBITED_TIMERS:-}" ]] && return 0
    command -v systemctl >/dev/null 2>&1 || { _NFTBAN_INHIBITED_TIMERS=""; return 0; }
    # v1.216.4 BUG-UPDATE-INHIBITED-TIMER-FALSE-WARN: _NFTBAN_INHIBITED_TIMERS is a
    # space-joined string, but the update entrypoint sets IFS=$'\n\t' (space excluded),
    # so a bare `for t in $var` did NOT split it — systemctl was handed both timers as
    # ONE malformed unit name and always "failed", emitting a false WARN even though the
    # installer's timer reconciliation left them active. Split on space explicitly (scoped
    # IFS on the read), start each timer individually, then VERIFY with is-active: warn
    # ONLY if a timer is genuinely still inactive after restore (a transient start failure
    # that self-heals is a recovered advisory, not a real warning).
    local t transient=0
    local -a _timers_arr=() restored=() still_inactive=()
    IFS=' ' read -r -a _timers_arr <<< "$_NFTBAN_INHIBITED_TIMERS"
    for t in "${_timers_arr[@]}"; do
        [[ -n "$t" ]] || continue
        systemctl start "$t" 2>/dev/null || transient=1
        if systemctl is-active --quiet "$t" 2>/dev/null; then
            restored+=("$t")
        else
            still_inactive+=("$t")
        fi
    done
    if [[ ${#still_inactive[@]} -gt 0 ]]; then
        # WARN_REAL: a cadence timer is actually down after restore — operator action needed.
        _update_log WARN "cadence timer(s) still inactive after restore: ${still_inactive[*]} — start manually: systemctl start ${still_inactive[*]}"
    elif [[ "$transient" -eq 1 ]]; then
        # WARN_RECOVERED: start returned non-zero but is-active confirms recovery (no action).
        _update_log INFO "Restored cadence timer(s): ${restored[*]} (recovered — verified active after a transient start error)"
    else
        _update_log INFO "Restored cadence timer(s): ${restored[*]} (verified active)"
    fi
    _NFTBAN_INHIBITED_TIMERS=""
    return 0
}

# _update_verify_watchdog: after the swap + restore, run the watchdog oneshot
# ONCE to confirm it is healthy on the new binary. Clears a stale failed-latch
# only if the fresh run succeeds (never masks a genuinely-broken watchdog).
# Returns 0 if the post-update watchdog run is clean (or systemctl/unit absent),
# 1 if the watchdog genuinely still fails.
_update_verify_watchdog() {
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl cat nftban-watchdog.service >/dev/null 2>&1 || return 0
    systemctl reset-failed nftban-watchdog.service 2>/dev/null || true
    systemctl start nftban-watchdog.service 2>/dev/null || true
    if systemctl is-failed --quiet nftban-watchdog.service 2>/dev/null; then
        _update_log WARN "post-update watchdog verification FAILED — nftban-watchdog.service still failing after the update (not a transient swap-window race)"
        return 1
    fi
    _update_log OK "post-update watchdog verification passed"
    return 0
}

# =============================================================================
# v1.199 Lifecycle Forensics (BUG-INSTALLER-PER-RUN-FORENSIC-LOG-MISSING +
#                            BUG-INSTALLER-LOG-FORMAT-MIXED-JSON)
# -----------------------------------------------------------------------------
# Per-run forensic record under /var/lib/nftban/update-runs/<run_id>/ (v1.242: a folder of root,
# up to v1.241 below /var/log/nftban; records there are read, never written or cleaned): a parseable
# JSONL event stream (run.jsonl) + a human slice (human.log) + allowlisted
# lifecycle snapshots at pre-swap / post-swap / post-restore. jq-free; values are
# redaction-filtered; ONLY an explicit allowlist of fields is emitted (no env, no
# secrets, no config dump). Bounded retention (keep newest N, prune + log the rest).
# Forensics ONLY — no reliability/self-heal logic here.
# =============================================================================
FORENSIC_RUNS_DIR="${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-runs"
FORENSIC_RETAIN_N="${NFTBAN_FORENSIC_RETAIN:-20}"
FORENSIC_RUN_DIR=""; FORENSIC_JSONL=""; FORENSIC_HUMAN=""
# v1.199 GATE-A: per-run installer.log slice (self-contained record). The aggregate
# installer.log path + its pre-install line count are captured at run start; the
# slice for THIS run is extracted at run end (run_id-delimited PRIMARY, line-count
# delta FALLBACK). FORENSIC_ILOG_BEFORE is the fallback lower boundary only.
FORENSIC_INSTALLER=""; FORENSIC_ILOG_FILE=""; FORENSIC_ILOG_BEFORE=0

# deterministic run_id (tests/callers may pin via NFTBAN_RUN_ID)
_forensic_run_id() { printf '%s' "${NFTBAN_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null)-$$}"; }

# minimal JSON string escaper (no jq dependency)
_fx_jstr() { local s="${1-}"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/ }"; s="${s//$'\t'/ }"; s="${s//$'\r'/ }"; printf '%s' "$s"; }
# secret redaction safety-net (the snapshot is allowlisted, but values pass this too)
_fx_redact() {
    # SEC-P1-2 P2b-1/P-retire-2: delegate to the shared redaction authority (the ONLY secret path).
    # v1.241 P1: readiness = all three IN THIS SHELL (_NFTBAN_REDACT_LOADED, never exported; the
    # function; a non-empty pattern array), so an inherited (possibly stale v1.240 `|| cat`)
    # function is replaced by re-sourcing. rc 3 + marker on any failure.
    if [[ -z "${_NFTBAN_REDACT_LOADED:-}" || -z "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       || ! declare -F nftban_redact_stream >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null || true
        fi
    fi
    # FAIL-CLOSED — the legacy weak sed (missed *_PASS) is RETIRED. If the authority is unavailable,
    # drain+discard stdin and emit the marker; never weak-redact, never raw passthrough.
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_stream >/dev/null 2>&1; then
        local rc=0
        nftban_redact_stream || rc=$?
        [[ $rc -eq 0 ]] || return 3
        return 0
    fi
    cat >/dev/null 2>&1
    printf '%s\n' '[REDACTION-UNAVAILABLE: do not share]'
    echo '[SECURITY][ERROR] nftban_redact.sh unavailable — redaction skipped, content suppressed' >&2
    return 3
}

# _forensic_lost <path>: said once for each run; the update goes on.
_FORENSIC_LOST=""
_forensic_lost() {
    [[ -z "$_FORENSIC_LOST" ]] || return 0
    _FORENSIC_LOST=1
    _update_log WARN "The record of this run is not complete or not kept: cannot write $1, or its folder does not belong to root only. The update goes on." || true
}

# _forensic_begin <run_id> <mode> <from> <to>
_forensic_begin() {
    local id="$1" mode="${2:-}" from="${3:-}" to="${4:-}"
    command -v date >/dev/null 2>&1 || return 0
    # The run id is one folder name; anything else from the environment becomes "_" (as in rebuild).
    local name="${id//[^A-Za-z0-9_-]/_}"
    [[ ! -e "$FORENSIC_RUNS_DIR/$name" ]] || name="$name-$$"   # the same id again: a record of its own
    FORENSIC_RUN_DIR="$FORENSIC_RUNS_DIR/$name"; FORENSIC_JSONL=""; FORENSIC_HUMAN=""; FORENSIC_INSTALLER=""; _FORENSIC_LOST=""
    # A record never decides the result: without a safe folder the update goes on and says so.
    nftban_root_dir "$FORENSIC_RUNS_DIR" "$name" || { _forensic_lost "$FORENSIC_RUN_DIR"; FORENSIC_RUN_DIR=""; return 0; }
    FORENSIC_JSONL="$FORENSIC_RUN_DIR/run.jsonl"; FORENSIC_HUMAN="$FORENSIC_RUN_DIR/human.log"
    # v1.199 GATE-A: stable 3-file record set — installer.log is created up front so
    # the record shape is predictable (support-bundle + tooling) even if the run
    # dies before the installer child runs; it is filled at run end by
    # _forensic_installer_slice (empty-but-present is truthful, tracked in run.jsonl).
    FORENSIC_INSTALLER="$FORENSIC_RUN_DIR/installer.log"
    : > "$FORENSIC_JSONL" 2>/dev/null || true; : > "$FORENSIC_HUMAN" 2>/dev/null || true
    : > "$FORENSIC_INSTALLER" 2>/dev/null || true
    chmod 0640 "$FORENSIC_JSONL" "$FORENSIC_HUMAN" "$FORENSIC_INSTALLER" 2>/dev/null || true
    # Capture the aggregate installer.log lower boundary for the line-count FALLBACK
    # (the run_id-delimited extraction is primary and does not need this).
    FORENSIC_ILOG_FILE="${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log"
    FORENSIC_ILOG_BEFORE=$(nftban_log_read "$FORENSIC_ILOG_FILE" | wc -l) || true
    FORENSIC_ILOG_BEFORE=${FORENSIC_ILOG_BEFORE//[^0-9]/}; FORENSIC_ILOG_BEFORE=${FORENSIC_ILOG_BEFORE:-0}
    _forensic_event "$id" run_start "mode=$mode" "from=$from" "to=$to" "pid=$$"
    _forensic_prune
}

# _fx_safe_value <key> <value>: rc 0 when the value has a fixed, harmless form for this key, so it may be
# recorded although redaction is not available (v1.242 UPDATE-01). Everything else stays withheld.
_fx_safe_value() {
    case "$1" in
        rc|pid|bytes|lines)      [[ "$2" =~ ^[0-9]{1,10}$ ]] ;;
        new_version|from|to)     [[ "$2" =~ ^v?[0-9]{1,5}(\.[0-9]{1,5}){1,3}$ ]] ;;
        state|install_state)
            [[ "$2" == "preflight-refused" || "$2" == "install-fail" ]] && return 0
            declare -F nftban_install_state_is_known_literal >/dev/null 2>&1 \
                && nftban_install_state_is_known_literal "$2" ;;
        *) return 1 ;;
    esac
}

# Values withheld from the run record of this run (see _fx_safe_value).
_NFTBAN_RECORD_WITHHELD=0

# _forensic_event <run_id> <event> [key=value ...]  (values redacted; allowlisted callers only)
_forensic_event() {
    [ -n "${FORENSIC_JSONL:-}" ] || return 0
    local id="$1" ev="$2"; shift 2 || true
    local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')
    local json kv k v raw vrc redaction_failed=0
    json="{\"ts\":\"$(_fx_jstr "$ts")\",\"run_id\":\"$(_fx_jstr "$id")\",\"event\":\"$(_fx_jstr "$ev")\""
    for kv in "$@"; do
        k="${kv%%=*}"; v="${kv#*=}"
        # defense-in-depth: if the KEY is secret-named, redact the whole value;
        # otherwise run the substring redaction safety-net over the value.
        if printf '%s' "$k" | grep -iE >/dev/null '^(pass(word)?|secret|token|api[_-]?key|bearer|authorization)$'; then
            v="<redacted>"
        else
            # v1.241 P1: a failed redaction leaves only the marker in the value and is
            # RECORDED ("redaction":"failed"); the update outcome is unchanged.
            vrc=0; raw="$v"
            v=$(printf '%s' "$v" | _fx_redact) || vrc=$?
            if [[ $vrc -ne 0 ]]; then
                redaction_failed=1
                if _fx_safe_value "$k" "$raw"; then
                    v="$raw"
                else
                    v='[REDACTION-FAILED: content withheld - do not share]'
                    _NFTBAN_RECORD_WITHHELD=$(( ${_NFTBAN_RECORD_WITHHELD:-0} + 1 ))
                fi
            fi
        fi
        json="$json,\"$(_fx_jstr "$k")\":\"$(_fx_jstr "$v")\""
    done
    [[ $redaction_failed -eq 1 ]] && json="$json,\"redaction\":\"failed\""
    # v1.242: the closing event says that the record has gaps, and how many.
    [[ "$ev" == "run_end" && "${_NFTBAN_RECORD_WITHHELD:-0}" -gt 0 ]] \
        && json="$json,\"record\":\"incomplete\",\"withheld_values\":\"${_NFTBAN_RECORD_WITHHELD}\""
    json="$json}"
    printf '%s\n' "$json" 2>/dev/null >> "$FORENSIC_JSONL" || _forensic_lost "$FORENSIC_JSONL"
}

# _forensic_snapshot <run_id> <phase>  (allowlisted lifecycle-critical fields ONLY)
_forensic_snapshot() {
    [ -n "${FORENSIC_JSONL:-}" ] || return 0
    local id="$1" ph="$2" bin="${NFTBAN_SBIN:-/usr/sbin/nftban}"
    local mode mtime xattr ist wd_act wd_next mt_act failed u
    mode=$(stat -c '%a' "$bin" 2>/dev/null || printf '?'); mtime=$(stat -c '%Y' "$bin" 2>/dev/null || printf '?')
    xattr=$(lsattr "$bin" 2>/dev/null | awk '{print $1}' || printf '?')
    ist=$(grep -m1 '^INSTALL_STATE=' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" 2>/dev/null | cut -d= -f2- || printf '?')
    wd_act=$(systemctl is-active nftban-watchdog.timer 2>/dev/null || printf '?')
    wd_next=$(systemctl show nftban-watchdog.timer -p NextElapseUSecRealtime --value 2>/dev/null || printf '?')
    mt_act=$(systemctl is-active nftban-maintenance.timer 2>/dev/null || printf '?')
    failed=$(systemctl list-units --failed --no-legend --plain 'nftban*' 2>/dev/null | awk '/^nftban/ {print $1}' | tr '\n' ',' || printf '')
    _forensic_event "$id" snapshot "phase=$ph" "bin_mode=$mode" "bin_mtime=$mtime" "bin_xattr=$xattr" \
        "install_state=$ist" "watchdog_timer=$wd_act" "watchdog_next=$wd_next" "maintenance_timer=$mt_act" "failed_units=$failed"
    for u in $(systemctl list-units --failed --no-legend --plain 'nftban*' 2>/dev/null | awk '/^nftban/ {print $1}'); do
        _forensic_event "$id" failed_unit "phase=$ph" "unit=$u" \
            "result=$(systemctl show "$u" -p Result --value 2>/dev/null)" \
            "exec_status=$(systemctl show "$u" -p ExecMainStatus --value 2>/dev/null)" \
            "exec_exit=$(systemctl show "$u" -p ExecMainExitTimestamp --value 2>/dev/null)" \
            "inactive_enter=$(systemctl show "$u" -p InactiveEnterTimestamp --value 2>/dev/null)"
    done
}

# _forensic_end <run_id> <state> <rc>
_forensic_end() { [ -n "${FORENSIC_JSONL:-}" ] || return 0; _forensic_event "$1" run_end "state=${2:-}" "rc=${3:-}"; }

# _forensic_installer_slice <run_id>
# v1.199 GATE-A (A2): extract THIS run's slice of the aggregate installer.log into
# the per-run record (update-runs/<run_id>/installer.log) so the record is
# self-contained. Boundary hierarchy (owner-approved): (1) run_id-delimited from the
# installer RUN header (logger.go RunHeader stamps `... run_id=<id>`) through the
# next RUN header / EOF — robust to rotation and concurrency; (2) line-count delta
# from FORENSIC_ILOG_BEFORE as fallback/cross-check. Never mutates/truncates the
# aggregate installer.log. Fully fail-safe: any failure leaves the (already-created)
# empty per-run installer.log in place and never breaks the update. Records an
# `installer_slice` event in run.jsonl describing method/bytes/reason (no silent cap).
_forensic_installer_slice() {
    [ -n "${FORENSIC_INSTALLER:-}" ] || return 0
    local id="$1" ilog=""
    local method="none" reason="" bytes=0 lines=0

    # Everything below works on one copy that belongs to root: the log is in a folder of the service account.
    ilog=$(nftban_mktemp nftban_update_ilog 2>/dev/null) || ilog=""
    if [[ -z "$ilog" ]] || ! nftban_log_read "${FORENSIC_ILOG_FILE:-}" > "$ilog"; then
        reason=installer_log_absent
        [[ ! -e "${FORENSIC_ILOG_FILE:-}" && ! -L "${FORENSIC_ILOG_FILE:-}" ]] || reason=installer_log_not_read
        [[ -z "$ilog" ]] || rm -f -- "$ilog"
        _forensic_event "$id" installer_slice "method=none" "bytes=0" "reason=$reason"
        return 0
    fi

    local total; total=$(wc -l < "$ilog" 2>/dev/null || echo 0)
    total=${total//[^0-9]/}; total=${total:-0}

    # PRIMARY: run_id-delimited extraction (last RUN header carrying this run_id).
    local hdr_ln; hdr_ln=$(grep -Fn "run_id=${id}" "$ilog" 2>/dev/null | tail -1 | cut -d: -f1)
    hdr_ln=${hdr_ln//[^0-9]/}
    if [[ -n "$hdr_ln" && "$hdr_ln" -ge 1 ]]; then
        # include the leading separator/header lines (run_id line is the 3rd RUN line)
        local start_ln=$(( hdr_ln - 3 )); [ "$start_ln" -lt 1 ] && start_ln=1
        # end boundary = next installer RUN header after this one, else EOF
        local rel end_ln
        rel=$(tail -n +"$(( hdr_ln + 1 ))" "$ilog" 2>/dev/null | grep -nF "[RUN] nftban-installer " | head -1 | cut -d: -f1)
        rel=${rel//[^0-9]/}
        if [[ -n "$rel" && "$rel" -ge 1 ]]; then end_ln=$(( hdr_ln + rel - 1 )); else end_ln="$total"; fi
        [ "$end_ln" -ge "$start_ln" ] 2>/dev/null && \
            sed -n "${start_ln},${end_ln}p" "$ilog" > "$FORENSIC_INSTALLER" 2>/dev/null || true
        method="run_id_delimited"
    else
        # FALLBACK: line-count delta vs the pre-install boundary.
        local before="${FORENSIC_ILOG_BEFORE:-0}"; before=${before//[^0-9]/}; before=${before:-0}
        if [[ "$total" -lt "$before" ]]; then
            # aggregate shrank → rotated/truncated during the run: do NOT copy
            # unrelated historical content; record the condition honestly.
            method="none"; reason="truncated_or_rotated"
        elif [[ "$total" -eq "$before" ]]; then
            method="none"; reason="no_installer_output"
        else
            tail -n +"$(( before + 1 ))" "$ilog" > "$FORENSIC_INSTALLER" 2>/dev/null || true
            method="line_count_delta"
        fi
    fi
    rm -f -- "$ilog"

    chmod 0640 "$FORENSIC_INSTALLER" 2>/dev/null || true
    if [[ -s "$FORENSIC_INSTALLER" ]]; then
        bytes=$(wc -c < "$FORENSIC_INSTALLER" 2>/dev/null || echo 0); bytes=${bytes//[^0-9]/}; bytes=${bytes:-0}
        lines=$(wc -l < "$FORENSIC_INSTALLER" 2>/dev/null || echo 0); lines=${lines//[^0-9]/}; lines=${lines:-0}
    else
        [ -z "$reason" ] && reason="empty"
    fi
    if [[ -n "$reason" ]]; then
        _forensic_event "$id" installer_slice "method=$method" "bytes=$bytes" "lines=$lines" "reason=$reason"
    else
        _forensic_event "$id" installer_slice "method=$method" "bytes=$bytes" "lines=$lines"
    fi
    return 0
}

# _forensic_prune — keep newest N run dirs; log what is pruned (no silent cap). Only folders with the
# name of a run id are counted and removed, and only here: the old place below /var/log is not cleaned.
_forensic_prune() {
    [ -d "$FORENSIC_RUNS_DIR" ] || return 0
    # read the env at call time (operator may set NFTBAN_FORENSIC_RETAIN after source)
    local n="${NFTBAN_FORENSIC_RETAIN:-${FORENSIC_RETAIN_N:-20}}"; [ "$n" -gt 0 ] 2>/dev/null || n=20
    local pruned=0 d i=0
    while IFS= read -r -d '' d; do
        d="${d#*$'\t'}"
        [[ "$d" =~ ^(rebuild-[A-Za-z0-9_-]+-)?[0-9]{8}T[0-9]{6}Z(-[A-Za-z0-9_-]+)?$ ]] || continue
        i=$((i+1)); [ "$i" -gt "$n" ] || continue
        [[ "$FORENSIC_RUNS_DIR/$d" != "${FORENSIC_RUN_DIR:-}" ]] || continue   # never the open run
        rm -rf -- "${FORENSIC_RUNS_DIR:?}/$d" 2>/dev/null && pruned=$((pruned+1))
    done < <(find "$FORENSIC_RUNS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%T@\t%f\0' 2>/dev/null | sort -z -r -n)
    [ "$pruned" -gt 0 ] && _update_log INFO "forensics: pruned $pruned old run-record(s), retained newest $n (NFTBAN_FORENSIC_RETAIN)" || true
    return 0
}
