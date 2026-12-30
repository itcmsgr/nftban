#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.9.4 - Support Bundle Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Collect diagnostic information for troubleshooting
#
# meta:name="cmd_support"
# meta:type="cli"
# meta:header="Support Bundle Command"
# meta:version="1.50.1"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Collect diagnostic information for troubleshooting NFTBan issues"
# meta:inventory.files="/tmp/nftban-support-*.tar.gz"
# meta:inventory.binaries="tar,journalctl,nft"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2026-01-16"
# meta:updated_date="2026-03-28"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

# Prevent double-loading
[[ -n "${NFTBAN_CLI_SUPPORT_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_SUPPORT_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================

# NOT readonly: `nftban support --output DIR` assigns this during argument parsing.
# It WAS readonly, which made the documented --output flag fail outright:
#   cmd_support.sh: line 2133: SUPPORT_OUTPUT_DIR: readonly variable
#   exit 1, NO bundle produced.
# Reproduced on a production host mid-incident (srv3, 1.229.11) — the operator ran
# the documented command and got nothing back. The default path was unaffected,
# which is why this survived: every routine invocation omits --output.
SUPPORT_OUTPUT_DIR="${NFTBAN_SUPPORT_DIR:-/tmp}"
readonly SUPPORT_LOG_HOURS="${NFTBAN_SUPPORT_LOG_HOURS:-24}"

# Bootstrap paths (nftban.conf will make them readonly)
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"
: "${NFTBAN_DATA_DIR:=/var/lib/nftban}"
: "${NFTBAN_LOG_DIR:=${NFTBAN_LOG_DIR}}"
: "${NFTBAN_GIT_REPO:=/opt/nftban}"

# Load main config (sets readonly paths)
source "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || true

# SEC-P1-2 P2a: shared redaction authority (single source of truth for secret scrubbing).
# shellcheck source=/dev/null
[[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" ]] && \
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null || true

# SEC-P1-2 P-retire-2: FAIL-LOUD when the shared redaction authority is unavailable. The legacy
# SECRET_PATTERNS fallback (weak keyword sed that missed *_PASS) is RETIRED — a broken/partial
# install must NEVER silently weak-redact or pass raw content through. Emit an explicit marker to
# stdout (into the collected artifact) + a loud [SECURITY][ERROR] to stderr; callers all use
# `… || true` / capture, so returning 0 keeps the bundle generating with clearly-marked sections.
_redact_unavailable() {
    printf '%s\n' '[REDACTION-UNAVAILABLE: do not share]'
    echo '[SECURITY][ERROR] nftban_redact.sh unavailable — redaction skipped, content suppressed' >&2
}

# v1.241 P1 (BUG-PRIVACY-REDACTOR-FAIL-OPEN-CAT-PASSTHROUGH): the redactor is READY only
# when all three hold IN THIS SHELL: _NFTBAN_REDACT_LOADED (never exported), the
# function, and a non-empty pattern array. An inherited function (exported by a
# parent, possibly a stale v1.240 `|| cat` body) never counts: the lib is
# (re)sourced, which replaces it. Not ready after that -> rc 3.
_support_redaction_ready() {
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_stream >/dev/null 2>&1; then
        return 0
    fi
    # shellcheck source=/dev/null
    [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" ]] \
        && source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null
    [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
        && declare -F nftban_redact_stream >/dev/null 2>&1 && return 0
    return 3
}

# v1.241 P1: record a redaction failure in the bundle's private ledger
# ($_SUPPORT_LEDGER = <staging>/.redaction-failures, OUTSIDE the bundle dir so it is
# never archived). Path and cause only, never content. Any entry blocks publication
# (_support_finalize). Outside a bundle run (no ledger) the lib's stderr line stands.
_support_redaction_failed() {
    local where="${1:-stream}" cause="${2:-redaction failed}"
    [[ -n "${_SUPPORT_BUNDLE_DIR:-}" ]] && where="${where#"$_SUPPORT_BUNDLE_DIR"/}"
    [[ -n "${_SUPPORT_LEDGER:-}" ]] && printf '%s\t%s\n' "$where" "$cause" >> "$_SUPPORT_LEDGER" 2>/dev/null
    return 0
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================


# _support_write_lifecycle_timelines <bundle_root>
#
# v1.229.12 GA-hardening. Two INDEPENDENT timelines, because conflating them is
# what made the srv3 incident unreadable:
#
#   RULESET LIFECYCLE  render -> apply -> validation -> rollback -> final live state
#   INSTALLER RUN      phase -> duration -> exit -> deadline/cancellation -> verdict
#
# They can disagree, and the disagreement is the diagnosis. srv3: the ruleset
# lifecycle completed cleanly (render ok, apply ok, live state healthy) while the
# installer run reported a terminal failure. Only side-by-side does that read as
# "false verdict" rather than "firewall broken".
_support_write_lifecycle_timelines() {
    local root="$1" d="$1/incident"
    local log="${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log"
    if ! mkdir -p "$d"; then
        _support_log WARN "Lifecycle timelines NOT collected (cannot create $d)"
        return 0
    fi

    {
        _support_correlation_header "TIMELINE 1 — RULESET LIFECYCLE"
        echo "# TIMELINE 1 — RULESET LIFECYCLE"
        echo "# render -> apply -> validation -> rollback -> final live state"
        echo
        if [[ -r "$log" ]]; then
            grep -nE 'render|nft -f|apply|Post-rebuild validation|PRE state|POST state|rollback|snapshot' "$log" \
                | tail -40 | _support_scrub_stream
        else
            echo "UNAVAILABLE: $log not readable"
        fi
        echo
        echo "## final live state (observed now, not from logs)"
        # ⛔ Same discipline as chain_inventory.txt: `nft ... 2>/dev/null | grep -c` yields
        # 0 for BOTH an empty table and a failed nft, so a tool failure would render here
        # as "chains=0 rules=0" — i.e. as evidence the firewall was destroyed. Caught by
        # the nft parser-contract gate (R1 COVERAGE_PIN), which is exactly what it is for.
        local fam out rc
        for fam in ip ip6; do
            out=$(nft list table "$fam" nftban 2>&1); rc=$?
            if [[ $rc -ne 0 ]]; then
                echo "  $fam nftban chains=UNKNOWN rules=UNKNOWN (nft query failed, rc=$rc)"
                continue
            fi
            echo "  $fam nftban chains=$(printf '%s\n' "$out" | grep -cE '^[[:space:]]*chain ')" \
                 "rules=$(printf '%s\n' "$out" | grep -cE '^[[:space:]]+(ct|ip|ip6|tcp|udp|meta|iif|counter)')"
        done
        echo "  nftables_service=$(systemctl is-active nftables 2>/dev/null)"
        echo "  nftband_service=$(systemctl is-active nftband 2>/dev/null)"
        echo
        echo "# READING THIS: a healthy final live state alongside a terminal installer"
        echo "# verdict does NOT mean the host is unprotected. Compare with TIMELINE 2."
    } > "$d/timeline_ruleset_lifecycle.txt" 2>&1

    {
        _support_correlation_header "TIMELINE 2 — INSTALLER RUN"
        echo "# TIMELINE 2 — INSTALLER RUN"
        echo "# phase -> duration -> exit -> deadline/cancellation -> terminal verdict"
        echo
        echo "installer_global_budget=$(_support_installer_budget)"
        echo "terminal_state=$(grep -m1 '^INSTALL_STATE=' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" 2>/dev/null | cut -d= -f2)"
        echo
        if [[ ! -r "$log" ]]; then
            echo "UNAVAILABLE: $log not readable — no phase markers or cancellation records."
        fi
        # The attribution warning is emitted UNCONDITIONALLY. It previously sat inside the
        # log-present branch, so it vanished on exactly the degraded hosts where a reader is
        # most likely to mis-attribute a timeout to a phase that never ran.
        echo
        echo "## ⛔ ATTRIBUTION WARNING"
        echo "# The installer tests context expiry when ENTERING a phase. An error naming"
        echo "# phase X can therefore mean 'the deadline had already expired before X"
        echo "# started', NOT 'X overran'. Cross-check the phase that was RUNNING using the"
        echo "# rebuild start/end pairs in phase_timeline.txt before attributing blame."
        echo
        if [[ -r "$log" ]]; then
            echo "## phase markers, last run"
            grep -E '\[PHASE\]|Phase:' "$log" | tail -20 | _support_scrub_stream
            echo
            echo "## cancellation / deadline observations"
            grep -nE 'timed out or cancelled|context deadline|DeadlineExceeded|cancelled' "$log" | tail -10 | _support_scrub_stream
        fi
    } > "$d/timeline_installer_run.txt" 2>&1

    _support_log OK "Lifecycle timelines (ruleset lifecycle + installer run, kept separate)"
}

# _support_write_manifest <bundle_root>
#
# Records what the bundle CONTAINS and, as importantly, what it could NOT collect.
# Without this, an absent file is ambiguous: not collected, collected empty, or
# collection failed. During the srv3 incident that ambiguity cost real time.
_support_write_manifest() {
    local root="$1"
    # ⛔ APPEND, never overwrite. The pre-existing MANIFEST.txt carries the bundle ID and
    # the "may contain sensitive information — review before sharing publicly" warning.
    # Truncating it silently deleted that warning while --help still advertised it.
    local tmp
    tmp=$(mktemp "${root}/.manifest.XXXXXX") || return 0
    {
        echo
        echo "# === COLLECTION CENSUS (v1.229.12) ==="
        echo "generated=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "host=$(hostname -s 2>/dev/null)"
        echo "nftban_version=$(cat "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION" 2>/dev/null || echo UNKNOWN)"
        echo "nft_version=$(nft --version 2>/dev/null | awk '{print $2}' || echo UNAVAILABLE)"
        echo "kernel=$(uname -r)"
        echo "install_state=$(grep -m1 '^INSTALL_STATE=' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" 2>/dev/null | cut -d= -f2 || echo UNKNOWN)"
        echo
        echo "# files collected (path<TAB>bytes)"
        find "$root" -type f -printf '%P\t%s\n' 2>/dev/null | sort
        echo
        echo "# EMPTY — collected but produced no content"
        find "$root" -type f -empty -printf '%P\n' 2>/dev/null | sort
        echo
        echo "# UNAVAILABLE / FAILED — sections that declared they could not collect."
        echo "# An absent file is ambiguous; these are the ones that SAID SO."
        grep -rlE '^(UNAVAILABLE|# UNAVAILABLE)|=UNKNOWN|Command failed with exit code|^\[REDACTION-(FAILED|UNAVAILABLE)' "$root" 2>/dev/null \
            | sed "s|^$root/||" | sort || true
        _support_redaction_census "$root"
    } > "$tmp"
    # Concatenate AFTER the census is fully written, so the manifest's own recorded size is
    # the final one. Writing find output into the file being written made it report its own
    # partial length (measured: claimed 202 bytes, actual 6053).
    cat "$tmp" >> "$root/MANIFEST.txt" 2>/dev/null
    rm -f -- "$tmp"
    # Now correct this file's own entry, which was necessarily stale when written.
    local self
    self=$(stat -c%s "$root/MANIFEST.txt" 2>/dev/null || echo 0)
    printf '# MANIFEST.txt final size: %s bytes (its own entry above predates this line)\n' "$self" \
        >> "$root/MANIFEST.txt"
    _support_log OK "Bundle manifest (collected / empty / unavailable census)"
}

# _support_redaction_census <bundle_root>  (v1.241 P1, N-4)
#
# A redaction marker anywhere in the bundle is a redaction FAILURE, even when the
# collector that wrote it did not record one: it is added to the ledger, so the
# archive is not published (_support_finalize). A published bundle therefore always
# reads redaction_status=OK. Names only, never content.
_support_redaction_census() {
    local root="$1" kind f n=0 lines=""
    for kind in FAILED UNAVAILABLE; do
        while IFS= read -r f; do
            [[ -z "$f" || "$f" == "MANIFEST.txt" || "$f" == .manifest.* ]] && continue
            lines+="REDACTION-${kind}"$'\t'"${f}"$'\n'
            n=$((n + 1))
            [[ -n "${_SUPPORT_LEDGER:-}" ]] && printf '%s\tmarker REDACTION-%s present\n' "$f" "$kind" >> "$_SUPPORT_LEDGER" 2>/dev/null
        done < <(grep -rlE "^\[REDACTION-${kind}" "$root" 2>/dev/null | sed "s|^$root/||" | sort)
    done
    if [[ -n "${_SUPPORT_LEDGER:-}" && -s "${_SUPPORT_LEDGER}" ]]; then
        n=$(grep -c . "$_SUPPORT_LEDGER" 2>/dev/null || echo 1)
    fi
    echo
    echo "# === REDACTION (v1.241) ==="
    if [[ $n -eq 0 ]]; then
        echo "redaction_status=OK"
        echo "redaction_failures=0"
    else
        echo "redaction_status=FAILED"
        echo "redaction_failures=$n"
        printf '%s' "$lines"
    fi
}

# _support_redact_tree <bundle_dir>  (v1.241 P1 backstop sweep)
#
# Runs once, after every collector and before the MANIFEST census: every regular file
# except MANIFEST.txt goes through the shared redactor in place (atomic). The redactor
# is idempotent and keeps identifiers, so the sweep only ADDS coverage (surfaces nobody
# routed, and collectors added later). A failure leaves only the marker in that file
# and is recorded.
_support_redact_tree() {
    local root="$1" f rel frc rc=0
    if ! _support_redaction_ready; then
        _support_redaction_failed "(bundle)" "redactor unavailable for the sweep"
        return 3
    fi
    while IFS= read -r -d '' f; do
        rel="${f#"$root"/}"
        [[ "$rel" == "MANIFEST.txt" ]] && continue
        frc=0
        nftban_redact_file "$f" "$f" || frc=$?
        if [[ $frc -ne 0 ]]; then
            _support_redaction_failed "$f" "sweep rc=$frc"
            rc=3
        fi
    done < <(find "$root" -type f -print0 2>/dev/null)
    return $rc
}

# _support_failed_block <reason> <t0>  — the owner's five-line block (stdout, no indent).
_support_failed_block() {
    local reason="$1" t0="${2:-}" now el
    now="${EPOCHREALTIME:-$(date +%s.%N)}"
    el=$(LC_ALL=C awk -v a="${t0/,/.}" -v b="${now/,/.}" 'BEGIN{ d=b-a; if (a=="" || d<0) d=0; printf "%.1f", d }' 2>/dev/null)
    printf 'Support bundle: FAILED\nReason: %s\nArchive created: NO\nEmail sent: NO\nExecution time: %ss\n' \
        "$reason" "${el:-0.0}"
}

# _support_finalize <staging> <bundle_name> <output_dir> <t0>  (v1.241 P1, owner Q2)
#
# Publication decision. Everything (bundle dir, ledger, lib temps, partial archive)
# lives inside <staging>, a 0700 dir INSIDE the output dir, so the final rename is
# atomic and every failure path removes it all.
#   rc 3  redaction failed (ledger entry or a marker in the bundle): nothing published
#   rc 1  the archive could not be written: nothing published
#   rc 0  <output_dir>/<bundle_name>.tar.gz exists, mode 0600
_support_finalize() {
    local stage="$1" name="$2" outdir="$3" t0="${4:-}"
    local bdir="$stage/$name" ledger="$stage/.redaction-failures" final="$outdir/$name.tar.gz"
    local f p c
    while IFS= read -r f; do
        [[ -z "$f" || "$f" == "MANIFEST.txt" ]] && continue
        printf '%s\tmarker present\n' "$f" >> "$ledger" 2>/dev/null || printf 'x\tledger unwritable\n' > "$ledger"
    done < <(grep -rlE '^\[REDACTION-(FAILED|UNAVAILABLE)' "$bdir" 2>/dev/null | sed "s|^$bdir/||")
    if [[ -s "$ledger" || ! -d "$bdir" ]]; then
        [[ -d "$bdir" ]] || printf '(bundle)\tbundle directory missing\n' >> "$ledger" 2>/dev/null
        while IFS=$'\t' read -r p c; do
            printf '[SECURITY][ERROR] redaction failed: %s: %s\n' "$p" "${c:-unknown}" >&2
        done < <(sort -u "$ledger" 2>/dev/null)
        rm -rf -- "$stage"
        _support_failed_block "Sensitive-data redaction failed" "$t0"
        return 3
    fi
    if tar -czf "$stage/.archive.partial" -C "$stage" "$name" 2>/dev/null \
       && gzip -t "$stage/.archive.partial" 2>/dev/null \
       && chmod 0600 "$stage/.archive.partial" 2>/dev/null \
       && [[ ! -e "$final" && ! -L "$final" ]] \
       && mv -T -- "$stage/.archive.partial" "$final" 2>/dev/null; then
        rm -rf -- "$stage"
        return 0
    fi
    rm -rf -- "$stage"
    _support_failed_block "Archive could not be written" "$t0"
    return 1
}

# v1.242: the records of update and rebuild runs are below the data folder (root's); those of v1.241 and
# before are still below the log folder, which belongs to the service account: no link is followed there.
# _support_places NAME: the two folders, new one first.
_support_places() { printf '%s\n' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/$1" "${NFTBAN_LOG_DIR:-/var/log/nftban}/$1"; }
# _support_place_gaps NAME: one line for each place that is there but cannot be read.
_support_place_gaps() {
    local d
    while IFS= read -r d; do
        if [[ -d "${d%/*}" && ! -x "${d%/*}" ]]; then echo "${d%/*} is not readable"
        elif [[ -L "$d" ]]; then echo "$d is a link and is not followed"
        elif [[ -d "$d" && ( ! -r "$d" || ! -x "$d" ) ]]; then echo "$d is not readable"; fi
    done < <(_support_places "$1")
}
# _support_records NAME [find test ...]: paths in both places, newest first over both, each ended by NUL.
_support_records() {
    local -a p=()
    mapfile -t p < <(_support_places "$1"); shift
    { find "${p[@]}" -mindepth 1 -maxdepth 1 "$@" -printf '%T@\t%p\0' 2>/dev/null || true; } | sort -z -r -n | cut -z -f2-
}
# _support_record_text FILE: the text of one record. 1 = absent, a link or not a file; 4 = not readable.
_support_record_text() (
    declare -F nftban_enter_dir >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/log_append.sh" 2>/dev/null || exit 4
    n="${1##*/}"
    nftban_enter_dir "${1%/*}" || exit 1
    [[ -f "./$n" && ! -L "./$n" ]] || exit 1
    [[ -r "./$n" ]] || exit 4
    dd if="./$n" bs=64k iflag=nofollow,nonblock status=none 2>/dev/null || exit 4
)

# _support_correlation_header <label>
#
# Every evidence file carries this. A technically correct bundle can still MISLEAD if a
# reader takes rotated logs and a freshly-observed live state as one incident. The header
# states what each file is bound to, so "old log + current live state" cannot be read as a
# single coherent story by accident.
_support_correlation_header() {
    local label="$1"
    local sd="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state"
    echo "# === $label ==="
    echo "# collected_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)   (observation time, NOT incident time)"
    echo "# host=$(hostname -s 2>/dev/null)"
    echo "# nftban_version=$(cat "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION" 2>/dev/null || echo UNKNOWN)"
    echo "# install_state=$(grep -m1 '^INSTALL_STATE=' "$sd" 2>/dev/null | cut -d= -f2 || echo UNKNOWN)"
    echo "# install_state_timestamp=$(grep -m1 '^INSTALL_TIMESTAMP=' "$sd" 2>/dev/null | cut -d= -f2 || echo UNKNOWN)"
    # NOTE: `ls ... | head -1 || echo NONE` does NOT work — head exits 0 on empty input,
    # so the fallback never fires and the field renders blank. A blank field is exactly
    # the empty-vs-unavailable ambiguity this bundle exists to eliminate.
    local _rid="" _rgap
    IFS= read -r -d '' _rid < <(_support_records update-runs -type d) || true
    _rid="${_rid##*/}"; _rid="${_rid//[^A-Za-z0-9_.-]/_}"
    _rgap="$(_support_place_gaps update-runs | paste -sd';')" || true
    if [[ -z "$_rid" ]]; then
        if [[ -n "$_rgap" ]]; then _rid="UNAVAILABLE ($_rgap)"; else _rid="NONE (no per-run forensic records on this host)"; fi
    elif [[ -n "$_rgap" ]]; then _rid="$_rid (there can be a newer one: $_rgap)"
    fi
    echo "# latest_run_id=$_rid"
    echo "#"
    echo "# ⛔ CORRELATION: log-derived lines below carry their OWN timestamps. Where a"
    echo "# section reports LIVE state it is labelled as observed at collected_at above."
    echo "# Do not read a log line and a live observation as the same moment."
    echo
}

# _support_collect_incident_evidence <bundle_root>
#
# v1.229.12 — INCIDENT EVIDENCE. Added after a production upgrade failure (srv3,
# 1.229.11) could NOT be diagnosed from a support bundle. The bundle had the
# installer logs and install_state, yet three questions stayed unanswerable:
#
#   A  Was the run a REAL failure, or a false verdict from a deadline?
#      The bundle recorded neither the installer's global budget nor the moment the
#      context expired. Without both you cannot tell "rebuild failed" from "rebuild
#      succeeded in 318s against a 300s budget".
#   B  Which chains disappeared when post-rebuild validation reported degraded?
#      The bundle had counts in log prose (16 -> 6) but no chain IDENTITIES and no
#      expected-vs-actual inventory, so "which protections were lost" was unknowable.
#   C  What exactly did the feed parser reject? 371 "skip unparseable" lines with no
#      source, no input class, no totals.
#
# Everything here is READ-ONLY and bounded. It must never mutate the host being
# diagnosed — a host in a failed state is evidence.
_support_collect_incident_evidence() {
    local root="$1"
    local d="$root/incident"
    if ! mkdir -p "$d"; then
        _support_log WARN "Incident evidence NOT collected (cannot create $d)"
        return 0
    fi

    # ---- A: phase timing, budget, and the deadline moment ------------------------
    {
        _support_correlation_header "PHASE TIMELINE"
        echo "# Installer phase timeline — reconstructed from installer.log"
        echo "# A phase that never STARTED cannot have timed out. The installer checks"
        echo "# context expiry when ENTERING a phase, so the phase named in a timeout"
        echo "# error may be the one about to start, not the one that overran."
        echo
        echo "installer_global_timeout=$(_support_installer_budget)"
        echo
        local log="${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log"
        if [[ -r "$log" ]]; then
            echo "# phase markers (start/end/duration/exit), newest run last"
            # 'exempt by policy' and 'granting a single fresh budget' are the lines that
            # explain WHY a run continued past an exhausted budget. Without them a bundle
            # shows a >budget rebuild next to a success and leaves the reader to guess
            # whether the deadline logic worked or was simply not reached.
            grep -E '\[PHASE\]|Phase:|running nftban firewall rebuild|firewall rebuild --install-context|timed out or cancelled|phase .* failed|exempt operation|exempt by policy|granting a single fresh budget|deadline expired after phase' "$log" \
                | tail -80 | _support_scrub_stream
            echo
            echo "# rebuild durations (start -> end), computed"
            # A start with no matching end must be reported as DANGLING, never paired
            # with a later run's end. Silently pairing across runs would fabricate a
            # duration — the exact class of error this bundle exists to prevent.
            awk '
              /running nftban firewall rebuild/ {
                  if (sk) printf "rebuild_start=%s rebuild_end=DANGLING exit=UNKNOWN (no end line; run interrupted or log rotated)\n", start
                  start=$1; sk=1; next
              }
              sk && /firewall rebuild --install-context/ {
                  e="?"
                  if (match($0, /exit=-?[0-9]+/)) e = substr($0, RSTART+5, RLENGTH-5)
                  printf "rebuild_start=%s rebuild_end=%s exit=%s\n", start, $1, e
                  sk=0
              }
              END { if (sk) printf "rebuild_start=%s rebuild_end=DANGLING exit=UNKNOWN (no end line; run interrupted or log rotated)\n", start }
            ' "$log" | tail -10 | _support_scrub_stream
        else
            echo "# UNAVAILABLE: $log not readable"
        fi
    } > "$d/phase_timeline.txt" 2>&1

    # ---- B: firewall topology, structured, with chain identities ----------------
    {
        _support_correlation_header "CHAIN INVENTORY"
        echo "# Live chain inventory — identities, not just counts."
        echo "# A count of 6 is weak evidence; knowing the 6 survivors are the base"
        echo "# chains and every module chain is absent is strong evidence."
        if ! command -v nft >/dev/null 2>&1; then
            echo "UNAVAILABLE: nft not present — chain inventory NOT collected."
            echo "# This is NOT 'zero chains'. A tool failure must never be rendered as"
            echo "# evidence that protections were destroyed."
        else
            local fam out rc
            for fam in ip ip6; do
                echo "## table $fam nftban"
                out=$(nft list table "$fam" nftban 2>&1); rc=$?
                if [[ $rc -ne 0 ]]; then
                    # ⛔ A failed query is UNKNOWN, never zero. `$(... | grep -c)` returns 0
                    # for BOTH "empty table" and "nft failed", and this file's own comment
                    # calls zero module chains the degraded signature — so a tool failure
                    # would read as proof the firewall was flattened.
                    echo "  chain_count=UNKNOWN (nft query failed, rc=$rc)"
                    echo "  query_error=$(printf '%s' "$out" | head -1)"
                    continue
                fi
                printf '%s\n' "$out" | awk '/^\t*chain [a-z_0-9]+ \{/ {gsub(/[\t{]/,""); print "  chain: " $2}'
                echo "  chain_count=$(printf '%s\n' "$out" | grep -cE '^[[:space:]]*chain ')"
            done
        fi
        echo
        echo "# base chains are input/forward/output per family (6 total). Anything"
        echo "# beyond that is module-contributed; zero module chains after a rebuild"
        echo "# that previously had them is the 'degraded' signature."
    } > "$d/chain_inventory.txt" 2>&1

    # structured forms — parseable without scraping human text
    _safe_cmd "$d/nft_ruleset.json" "nft ruleset (structured)" nft -j list ruleset
    _safe_cmd "$d/nft_sets.json"    "nft sets (structured)"    nft -j list sets

    # ---- module re-apply evidence (v1.229.12 B-lane) ----------------------------
    # The 2026-08-26 incident was "POST degraded (chains: 6)" with no recoverable cause:
    # the module re-apply calls suppressed stderr and their warnings never reached
    # installer.log. Those records are the difference between "modules failed" and
    # "modules failed BECAUSE X".
    {
        _support_correlation_header "MODULE RE-APPLY EVIDENCE"
        local mdir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/rebuild-modules" mold="${NFTBAN_LOG_DIR:-/var/log/nftban}/rebuild-modules" rf
        local -a mrec=()
        _support_place_gaps rebuild-modules | sed 's/^/UNAVAILABLE: /; s/$/; its records are missing here./'
        if [[ ! -d "$mdir" && ! -d "$mold" ]]; then
            echo "UNAVAILABLE: $mdir and $mold do not exist — no rebuild has recorded module"
            echo "re-apply evidence on this host (pre-v1.229.12 rebuilds did not)."
        else
            mapfile -d '' -t mrec < <(_support_records rebuild-modules -type f -name 'reapply-*.log')
            local n=${#mrec[@]}
            echo "records_present=$n"
            if [[ "$n" -eq 0 ]]; then
                echo "# directory exists but holds no records — NOT the same as 'all modules succeeded'."
            else
                # newest 3 only: bounded. v1.241 P1: redacted AGAIN here (records written
                # by a fail-open v1.240 redactor may hold raw text).
                for rf in "${mrec[@]:0:3}"; do
                    echo "## ${rf##*/}"
                    { _support_record_text "$rf" || echo "(this record could not be read)"; } | { head -c 8192; cat >/dev/null; } || true
                    echo
                done
            fi
        fi
    } 2>&1 | _support_scrub_stream > "$d/module_reapply.txt"

    # ---- C: parser rejections, classified and counted ---------------------------
    {
        _support_correlation_header "PARSER REJECTIONS"
        echo "# Feed/list parser rejections, classified. Bounded samples, never raw feeds."
        local log="${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log"
        # ⛔ `grep -c ... || echo 0` emits BOTH greps' output when there are no matches,
        # producing "total_rejections=0" followed by a stray "0". And an unreadable log
        # must yield UNKNOWN, never a fabricated zero.
        if [[ -r "$log" ]]; then
            local n
            n=$(grep -c 'skip unparseable element' "$log" 2>/dev/null) || n=0
            echo "total_rejections=$n"
        else
            echo "total_rejections=UNKNOWN (installer.log not readable — this is NOT zero)"
        fi
        echo
        echo "# by input class (heuristic: dash range vs other)"
        if [[ -r "$log" ]]; then
            grep -o "skip unparseable element '[^']*'" "$log" 2>/dev/null \
              | sed "s/.*element '//; s/'$//" \
              | awk '{ if ($0 ~ /^[0-9.]+-[0-9.]+$/) c["dash_range"]++; else c["other"]++ }
                     END { for (k in c) printf "  input_class=%s count=%d\n", k, c[k] }'
            echo
            echo "# bounded samples (max 5 per class)"
            grep -o "skip unparseable element '[^']*'" "$log" 2>/dev/null \
              | sed "s/.*element '//; s/'$//" | sort -u | head -5 | sed 's/^/  sample=/'
        fi
    } > "$d/parser_rejections.txt" 2>&1

    _support_log OK "Incident evidence (phase timeline, chain inventory, parser rejections)"
}

# _support_installer_budget — the installer's global wall-clock budget, if it can be
# obtained. Recorded because a run can FAIL purely by exceeding it while every
# operation inside succeeded, and no other artifact in the bundle carries the number.
_support_installer_budget() {
    # Preferred source: the installer logging its own budget at run start. Until it
    # does, this is honestly UNKNOWN — do NOT guess 300s here. A bundle that asserts
    # a budget the running binary did not report would be fabricated evidence, and
    # the whole point of this collector is that the budget was unknowable.
    local log="${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log"
    if [[ -r "$log" ]]; then
        local b
        b=$(grep -oE 'global (budget|timeout)=[0-9]+[a-z]*' "$log" 2>/dev/null | tail -1)
        [[ -n "$b" ]] && { echo "${b#*=}"; return 0; }
    fi
    # Single line: this is consumed as key=value. A multi-line value made
    # terminal_state= look nested inside the budget block.
    echo "UNKNOWN (installer does not log its global wall-clock budget; a run that failed purely by exceeding it is then indistinguishable from one whose operations failed)"
}

_support_log() {
    local level="$1"
    shift
    local msg="$*"

    case "$level" in
        INFO)  echo -e "  $msg" ;;
        OK)    echo -e "  \033[0;32m✓\033[0m $msg" ;;
        WARN)  echo -e "  \033[1;33m⚠\033[0m $msg" ;;
        ERROR) echo -e "  \033[0;31m✖\033[0m $msg" >&2 ;;
        SKIP)  echo -e "  \033[0;90m-\033[0m $msg (skipped)" ;;
    esac
}

_support_banner() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Support Bundle"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

_redact_secrets() {
    # SEC-P1-2 P2a/P-retire-2: delegate to the shared redaction authority (the ONLY secret-redaction
    # path). If it is unavailable, FAIL LOUD — return the marker in place of the content, never the
    # raw string and never a weak fallback.
    # v1.241 P1: a failure is no longer a success: rc 3, recorded (blocks the archive).
    local rc=0
    if _support_redaction_ready; then
        nftban_redact_string "${1:-}" || rc=$?
    else
        _redact_unavailable; rc=3
    fi
    if [[ $rc -ne 0 ]]; then
        _support_redaction_failed "$(readlink /proc/self/fd/1 2>/dev/null || echo stdout)" "redactor rc=$rc"
        return 3
    fi
    return 0
}

# v1.241 P1: atomic (lib temp + rename), no `$(cat)` (which dropped NULs and trailing
# newlines). On failure dst holds ONLY the marker; rc 3; recorded.
_redact_file() {
    local src="$1"
    local dst="$2"
    local rc=0

    [[ -f "$src" ]] || return 0
    # v1.241: a file this account may not read is a gap in the bundle, not a redaction failure.
    # Nothing of it was read, so nothing can leak; the bundle names it. rc 4.
    if [[ ! -r "$src" ]]; then
        printf '# Not collected: %s cannot be read by %s\n' "$src" "$(id -un 2>/dev/null || echo "uid $EUID")" > "$dst"
        return 4
    fi
    if _support_redaction_ready; then
        nftban_redact_file "$src" "$dst" || rc=$?
    else
        _redact_unavailable > "$dst"; rc=3
    fi
    if [[ $rc -ne 0 ]]; then
        _support_redaction_failed "$dst" "redactor rc=$rc"
        return 3
    fi
    return 0
}

_safe_cmd() {
    local output_file="$1"
    local description="$2"
    shift 2
    local cmd=("$@")

    echo "# Command: ${cmd[*]}" > "$output_file"
    echo "# Collected: $(date -Iseconds)" >> "$output_file"
    echo "" >> "$output_file"

    if "${cmd[@]}" >> "$output_file" 2>&1; then
        _support_log OK "$description"
        return 0
    else
        echo "# Command failed with exit code: $?" >> "$output_file"
        _support_log WARN "$description (command failed)"
        return 0  # Don't fail bundle for individual command failures
    fi
}

_check_root() {
    if [[ $EUID -ne 0 ]]; then
        _support_log WARN "Running without root - some data may be incomplete"
        return 1
    fi
    return 0
}

# =============================================================================
# COLLECTION FUNCTIONS
# =============================================================================

_collect_version() {
    local bundle_dir="$1"

    echo "# NFTBan Version Information" > "$bundle_dir/version.txt"
    echo "# Collected: $(date -Iseconds)" >> "$bundle_dir/version.txt"
    echo "" >> "$bundle_dir/version.txt"

    # nftban version command
    if command -v nftban &>/dev/null; then
        echo "=== nftban version ===" >> "$bundle_dir/version.txt"
        # v1.242: capture mode, because this output goes to a file and must identify the host and the run.
        env -u NFTBAN_BANNER_DONE NFTBAN_BANNER_MODE=capture nftban version >> "$bundle_dir/version.txt" 2>&1 \
            || echo "Command failed" >> "$bundle_dir/version.txt"
        echo "" >> "$bundle_dir/version.txt"
    fi

    # VERSION file
    if [[ -f "$NFTBAN_GIT_REPO/VERSION" ]]; then
        echo "=== VERSION file ===" >> "$bundle_dir/version.txt"
        cat "$NFTBAN_GIT_REPO/VERSION" >> "$bundle_dir/version.txt"
        echo "" >> "$bundle_dir/version.txt"
    fi

    # Git commit
    if [[ -d "$NFTBAN_GIT_REPO/.git" ]]; then
        echo "=== Git Info ===" >> "$bundle_dir/version.txt"
        git -C "$NFTBAN_GIT_REPO" log -1 --format="Commit: %H%nDate: %ci%nMessage: %s" >> "$bundle_dir/version.txt" 2>&1 || true
        echo "" >> "$bundle_dir/version.txt"
    fi

    _support_log OK "Version information"
}

_collect_system() {
    local bundle_dir="$1"
    local sys_dir="$bundle_dir/system"
    mkdir -p "$sys_dir" || return 1

    _safe_cmd "$sys_dir/uname.txt" "Kernel info (uname)" uname -a
    _safe_cmd "$sys_dir/os-release.txt" "OS release" cat /etc/os-release
    _safe_cmd "$sys_dir/hostname.txt" "Hostname" timeout 2 hostname -f
    _safe_cmd "$sys_dir/uptime.txt" "Uptime" uptime
    _safe_cmd "$sys_dir/date.txt" "System time" date -Iseconds

    # Memory info
    if [[ -f /proc/meminfo ]]; then
        head -20 /proc/meminfo > "$sys_dir/meminfo.txt" 2>/dev/null
        _support_log OK "Memory info"
    fi

    # SELinux/AppArmor status
    if command -v getenforce &>/dev/null; then
        getenforce > "$sys_dir/selinux.txt" 2>&1
        _support_log OK "SELinux status"
    elif command -v aa-status &>/dev/null; then
        aa-status > "$sys_dir/apparmor.txt" 2>&1 || true
        _support_log OK "AppArmor status"
    fi

    # Container detection
    {
        echo "# Container/VM Detection"
        if [[ -f /.dockerenv ]]; then
            echo "Docker: yes"
        else
            echo "Docker: no"
        fi
        if systemd-detect-virt &>/dev/null; then
            echo "Virtualization: $(systemd-detect-virt 2>/dev/null || echo 'unknown')"
        fi
    } > "$sys_dir/virtualization.txt"
    _support_log OK "Virtualization detection"

    # Journald disk usage (capacity-pressure diagnosis)
    if command -v journalctl &>/dev/null; then
        journalctl --disk-usage > "$sys_dir/journald-disk-usage.txt" 2>&1 || true
        _support_log OK "Journald disk usage"
    fi

    # OOM-kill evidence (kernel ring buffer + journal; read-only, bounded to last 50 matches)
    {
        echo "# OOM-kill / out-of-memory evidence"
        echo "# Collected: $(date -Iseconds)"
        echo ""
        echo "=== journalctl -k (oom matches, last 50) ==="
        if command -v journalctl &>/dev/null; then
            journalctl -k --no-pager 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process|oom_reaper' | tail -50 || echo "(none)"
        else
            echo "(journalctl not available)"
        fi
        echo ""
        echo "=== dmesg (oom matches, last 50) ==="
        if command -v dmesg &>/dev/null; then
            dmesg 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process|oom_reaper' | tail -50 || echo "(none or insufficient privilege)"
        else
            echo "(dmesg not available)"
        fi
    } > "$sys_dir/oom-evidence.txt"
    _support_log OK "OOM-kill evidence"
}

# v1.216.0 (OPEN_UNIFIED_PROFILE_SYSCTL_SAFE_DEFAULT): sysctl / conntrack evidence.
# READ-ONLY — collects the shipped + operator sysctl files, the live kernel readback for
# the NFTBan-relevant keys, conntrack utilization, and the registry risk scan.
_collect_sysctl() {
    local bundle_dir="$1"
    local d="$bundle_dir/sysctl"
    mkdir -p "$d" || return 1

    # shipped + operator override files
    if [[ -f /etc/sysctl.d/90-nftban.conf ]]; then
        cp /etc/sysctl.d/90-nftban.conf "$d/90-nftban.conf" 2>/dev/null && _support_log OK "sysctl 90-nftban.conf"
    fi
    if [[ -f /etc/sysctl.d/99-local.conf ]]; then
        cp /etc/sysctl.d/99-local.conf "$d/99-local.conf" 2>/dev/null && _support_log OK "sysctl 99-local.conf (operator)"
    else
        echo "(no /etc/sysctl.d/99-local.conf)" > "$d/99-local.conf.absent"
    fi

    # live kernel readback for NFTBan-relevant keys + conntrack utilization
    {
        echo "# Live sysctl (NFTBan-relevant) — $(date -Iseconds 2>/dev/null)"
        for k in net.netfilter.nf_conntrack_tcp_timeout_established \
                 net.netfilter.nf_conntrack_tcp_timeout_time_wait \
                 net.netfilter.nf_conntrack_tcp_timeout_syn_sent \
                 net.netfilter.nf_conntrack_tcp_timeout_syn_recv \
                 net.netfilter.nf_conntrack_max \
                 net.netfilter.nf_conntrack_count \
                 net.ipv4.tcp_keepalive_time net.ipv4.tcp_retries2; do
            printf '%-56s = %s\n' "$k" "$(sysctl -n "$k" 2>/dev/null || echo 'n/a')"
        done
    } > "$d/live-sysctl.txt" 2>/dev/null && _support_log OK "live sysctl readback"

    # registry + read-only risk scan
    local reg="${NFTBAN_LIB_DIR:-/usr/lib/nftban/lib}/nftban_sysctl_registry.sh"
    [[ -f "$reg" ]] || reg="$(dirname "${BASH_SOURCE[0]}")/../lib/nftban_sysctl_registry.sh"
    if [[ -f "$reg" ]]; then
        # Source + emit in SUBSHELLS so the library's `set -Eeuo pipefail` / double-load
        # guard cannot leak into the support-bundle shell state.
        # shellcheck source=/dev/null
        ( source "$reg" 2>/dev/null && nftban_sysctl_registry ) > "$d/registry.txt" 2>/dev/null || true
        # shellcheck source=/dev/null
        if ( source "$reg" 2>/dev/null && nftban_sysctl_risk_scan ) > "$d/risk-scan.txt" 2>/dev/null; then
            _support_log OK "sysctl risk scan"
        fi
        # v1.216.1: explicit idle-age observability source (procfs on RHEL / conntrack-tool on Debian-Ubuntu / none)
        # so operators can see WHY dead-socket classification is CLEAN/INFO/WARN/UNKNOWN on this host.
        # shellcheck source=/dev/null
        ( source "$reg" 2>/dev/null && printf 'idle_age_source=%s\n' "$(_nftban_db_idle_source)" ) > "$d/idle-age-source.txt" 2>/dev/null || true
    fi
}

_collect_nftables() {
    local bundle_dir="$1"
    local nft_dir="$bundle_dir/nftables"
    mkdir -p "$nft_dir" || return 1

    if ! command -v nft &>/dev/null; then
        _support_log SKIP "nftables (nft not found)"
        return 0
    fi

    # Full ruleset
    _safe_cmd "$nft_dir/ruleset.txt" "nftables ruleset" nft list ruleset

    # Tables only
    _safe_cmd "$nft_dir/tables.txt" "nftables tables" nft list tables

    # Sets (often contains banned IPs)
    _safe_cmd "$nft_dir/sets.txt" "nftables sets" nft list sets

    # Counters
    _safe_cmd "$nft_dir/counters.txt" "nftables counters" nft list counters
}

_collect_configs() {
    local bundle_dir="$1"
    local conf_dir="$bundle_dir/config"
    mkdir -p "$conf_dir" || return 1

    if [[ ! -d "$NFTBAN_CONFIG_DIR" ]]; then
        _support_log SKIP "Config directory ($NFTBAN_CONFIG_DIR not found)"
        return 0
    fi

    # Collect all .conf files with secret redaction
    local count=0 unread="" rrc
    while IFS= read -r -d '' conf_file; do
        local basename
        basename=$(basename "$conf_file")
        rrc=0
        _redact_file "$conf_file" "$conf_dir/$basename" || rrc=$?
        if [[ $rrc -eq 4 ]]; then unread="$unread $basename"; continue; fi
        count=$((count + 1))
    done < <(find "$NFTBAN_CONFIG_DIR" -maxdepth 2 -name "*.conf" -type f -print0 2>/dev/null)

    if [[ $count -gt 0 ]]; then
        _support_log OK "Config files ($count files, secrets redacted)"
    else
        _support_log SKIP "Config files (none found)"
    fi
    [[ -z "$unread" ]] || _support_log SKIP "Config files not readable by this account:$unread"

    # Collect conf.d directory listing
    if [[ -d "$NFTBAN_CONFIG_DIR/conf.d" ]]; then
        ls -la "$NFTBAN_CONFIG_DIR/conf.d/" > "$conf_dir/conf.d-listing.txt" 2>&1
    fi
}

# SEC-P1-2 P2b-1: scrub SECRET material (credentials/tokens/keys/Bearer/netrc/URL creds)
# from a stream. Attacker IPs and usernames are deliberately NOT touched here — they are
# forensic evidence (identifier-privacy is a separate opt-in mode, P2b-2).
# v1.241 P1: FAIL CLOSED with rc 3. The lib buffers, so the destination receives either
# the complete redacted stream or ONLY the marker; the failure is recorded by the
# destination's path (fd 1) and blocks publication of the archive.
_support_scrub_stream() {
    # SEC-P1-2 P-retire-2: FAIL-CLOSED — never `cat` raw stdin through when the redactor is
    # unavailable (that was a silent full-leak of journal/log content). Drain+discard stdin and
    # emit the marker instead.
    local rc=0
    if _support_redaction_ready; then
        nftban_redact_stream || rc=$?
    else
        cat >/dev/null 2>&1
        _redact_unavailable; rc=3
    fi
    if [[ $rc -ne 0 ]]; then
        _support_redaction_failed "$(readlink /proc/self/fd/1 2>/dev/null || echo stdout)" "redactor rc=$rc"
        return 3
    fi
    return 0
}

_collect_logs() {
    local bundle_dir="$1"
    local log_dir="$bundle_dir/logs"
    mkdir -p "$log_dir" || return 1

    local since_time
    since_time=$(date -d "$SUPPORT_LOG_HOURS hours ago" '+%Y-%m-%d %H:%M' 2>/dev/null || date '+%Y-%m-%d %H:%M')

    # journalctl logs for nftban (secret-scrubbed; attacker IPs/usernames preserved)
    if command -v journalctl &>/dev/null; then
        journalctl -u nftband -u nftban-core-feeds \
            --since "$since_time" --no-pager 2>&1 \
            | _support_scrub_stream > "$log_dir/journalctl-nftban.txt" || true
        _support_log OK "Systemd journal logs (last ${SUPPORT_LOG_HOURS}h, secrets redacted)"
    fi

    # File-based logs (secret-scrubbed; identifiers preserved)
    if [[ -d "$NFTBAN_LOG_DIR" ]]; then
        local log_count=0
        while IFS= read -r -d '' log_file; do
            local basename
            basename=$(basename "$log_file")
            # Only get last 500 lines to keep bundle size reasonable
            tail -500 "$log_file" 2>/dev/null | _support_scrub_stream > "$log_dir/$basename" || true
            log_count=$((log_count + 1))
        done < <(find "$NFTBAN_LOG_DIR" -maxdepth 1 -name "*.log" -type f -print0 2>/dev/null)

        if [[ $log_count -gt 0 ]]; then
            _support_log OK "Log files ($log_count files, last 500 lines each, secrets redacted)"
        fi
    fi

    # Update log specifically (secret-scrubbed)
    if [[ -f "$NFTBAN_LOG_DIR/update.log" ]]; then
        _support_scrub_stream < "$NFTBAN_LOG_DIR/update.log" > "$log_dir/update.log" 2>/dev/null || true
    fi

    # v1.199: per-run lifecycle forensic records (update-runs/<run_id>/). Collect
    # the newest N runs only (bounded bundle), each redacted.
    # v1.242: from both places, newest first over both; a link is not followed (_support_record_text).
    local runs_gap
    while IFS= read -r runs_gap; do _support_log WARN "Per-run records: $runs_gap"; done < <(_support_place_gaps update-runs)
    local -a runs=()
    mapfile -d '' -t runs < <(_support_records update-runs -type d)
    if [[ ${#runs[@]} -gt 0 ]]; then
        local runs_dst="$log_dir/update-runs"
        local keep="${SUPPORT_UPDATE_RUNS_MAX:-10}"
        mkdir -p "$runs_dst" 2>/dev/null || true
        local run_count=0 run_dir
        # cap at $keep (no silent over-collect)
        for run_dir in "${runs[@]}"; do
            [[ $run_count -ge $keep ]] && break
            local rid="${run_dir##*/}"; rid="${rid//[^A-Za-z0-9_.-]/_}"
            # an update by v1.241 can have its record in both places under one id: the second one gets a name of its own
            [[ ! -e "$runs_dst/$rid" ]] || rid="$rid.2"
            mkdir -p "$runs_dst/$rid" 2>/dev/null || continue
            local f f_rc
            for f in run.jsonl human.log installer.log; do
                f_rc=0; _support_record_text "$run_dir/$f" >/dev/null || f_rc=$?
                case $f_rc in
                    0) _support_record_text "$run_dir/$f" | _support_scrub_stream > "$runs_dst/$rid/$f" || true ;;
                    4) echo "# Not collected: $run_dir/$f cannot be read" > "$runs_dst/$rid/$f" ;;
                esac
            done
            run_count=$((run_count + 1))
        done
        if [[ $run_count -gt 0 ]]; then
            local total=${#runs[@]}
            _support_log OK "Per-run forensic records ($run_count of $total collected, newest first, redacted)"
            [[ $total -gt $run_count ]] && _support_log WARN "Per-run records capped at $keep (SUPPORT_UPDATE_RUNS_MAX); $((total - run_count)) older run(s) omitted"
        fi
    fi
}

_collect_health() {
    local bundle_dir="$1"

    if ! command -v nftban &>/dev/null; then
        _support_log SKIP "Health check (nftban not in PATH)"
        return 0
    fi

    ( unset NFTBAN_BANNER_DONE; export NFTBAN_BANNER_MODE=capture   # v1.242: as in _collect_version
      _safe_cmd "$bundle_dir/health.txt" "Health check" nftban health check )
}

_collect_status() {
    local bundle_dir="$1"

    if ! command -v nftban &>/dev/null; then
        _support_log SKIP "Status (nftban not in PATH)"
        return 0
    fi

    ( unset NFTBAN_BANNER_DONE; export NFTBAN_BANNER_MODE=capture   # v1.242: as in _collect_version
      _safe_cmd "$bundle_dir/status.txt" "NFTBan status" nftban status )
}

# A2c: sanitized comms summary. `_redact_comms` now delegates wholesale to the shared redaction
# authority (SMTP Auth User / *_PASS / Recipient local-part covered), and fails
# closed with [REDACTION-UNAVAILABLE] if the authority is missing (SEC-P1-2 P-retire-2).
_redact_comms() {
    # SEC-P1-2 P2a/P-retire-2: the shared registry covers SMTP Auth User / *_PASS and the
    # Recipient: local-part, so delegate wholesale. If the authority is unavailable, FAIL LOUD —
    # never the original narrow sed fallback (which missed the broader field set).
    # (v1.241 P1: SMTP_USER is an identifier and is NOT redacted; the earlier comment said it was.)
    # v1.241 P1: rc 3 on failure, recorded (blocks the archive).
    local rc=0
    if _support_redaction_ready; then
        nftban_redact_string "${1:-}" || rc=$?
    else
        _redact_unavailable; rc=3
    fi
    if [[ $rc -ne 0 ]]; then
        _support_redaction_failed "$(readlink /proc/self/fd/1 2>/dev/null || echo stdout)" "redactor rc=$rc"
        return 3
    fi
    return 0
}

# A2c: sanitized central-comms + RBL observe-only summary. Reuses the existing redactor;
# includes the A2a delivery-log tail (already recipient-redacted, secret-free) and the A2r
# RBL honesty label. No secrets, no NFTBAN_SMTP_PASS, recipient redacted.
_collect_communications() {
    local bundle_dir="$1"
    local out="$bundle_dir/communications.txt"
    if ! command -v nftban &>/dev/null; then
        _support_log SKIP "Communication summary (nftban not in PATH)"
        return 0
    fi
    {
        echo "=== Communication (central-comms) — sanitized ==="
        echo "# Collected: $(date -Iseconds)"
        echo ""
    } > "$out"
    _redact_comms "$(nftban mail status 2>&1 || echo '(mail status unavailable)')" >> "$out"
    echo "" >> "$out"

    echo "=== Delivery-log tail (last 50, sanitized) ===" >> "$out"
    local dlog="${NFTBAN_MAIL_DELIVERY_LOG:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/mail/delivery.jsonl}"
    if [[ -f "$dlog" ]]; then
        _redact_comms "$(tail -n 50 "$dlog" 2>/dev/null)" >> "$out"
    else
        echo "(no delivery log yet)" >> "$out"
    fi
    echo "" >> "$out"

    {
        echo "=== RBL (observe-only advisory reputation) ==="
        echo "Note: RBL is advisory reputation monitoring, not firewall blocking."
        echo "      A DNSBL check cannot determine a provider-specific Proofpoint/iCloud bounce."
        echo ""
    } >> "$out"
    _redact_comms "$(nftban rbl status 2>&1 || echo '(rbl status unavailable)')" >> "$out"

    _support_log OK "Communication + RBL summary (sanitized)"
    return 0
}

_collect_update_info() {
    local bundle_dir="$1"
    local update_dir="$bundle_dir/update"
    mkdir -p "$update_dir" || return 1

    if ! command -v nftban &>/dev/null; then
        _support_log SKIP "Update info (nftban not in PATH)"
        return 0
    fi

    # Check for updates
    _safe_cmd "$update_dir/check.txt" "Update check" nftban update --check

    # List backups
    _safe_cmd "$update_dir/backups.txt" "Update backups" nftban update --list

    # Git status in repo
    if [[ -d "$NFTBAN_GIT_REPO/.git" ]]; then
        _safe_cmd "$update_dir/git-status.txt" "Git status" git -C "$NFTBAN_GIT_REPO" status
        _safe_cmd "$update_dir/git-log.txt" "Git log (last 10)" git -C "$NFTBAN_GIT_REPO" log -10 --oneline
    fi
}

_collect_network() {
    local bundle_dir="$1"
    local net_dir="$bundle_dir/network"
    mkdir -p "$net_dir" || return 1

    _safe_cmd "$net_dir/ip-addr.txt" "IP addresses" ip addr
    _safe_cmd "$net_dir/ip-route.txt" "Routing table" ip route
    _safe_cmd "$net_dir/ss-tulpn.txt" "Listening ports" ss -tulpn

    # DNS resolution test
    {
        echo "# DNS Resolution Test"
        echo "# Collected: $(date -Iseconds)"
        echo ""
        for host in google.com cloudflare.com; do
            echo "=== $host ==="
            host "$host" 2>&1 || echo "Resolution failed"
            echo ""
        done
    } > "$net_dir/dns-test.txt"
    _support_log OK "DNS resolution test"
}

_collect_services() {
    local bundle_dir="$1"
    local svc_dir="$bundle_dir/services"
    mkdir -p "$svc_dir" || return 1

    if ! command -v systemctl &>/dev/null; then
        _support_log SKIP "Systemd services (systemctl not found)"
        return 0
    fi

    # All NFTBan/nftband units (dynamic — services, sockets, timers; not a fixed list).
    # Covers nftband.service/.socket, nftban-soak, nftban-botscan, etc.
    local units
    units=$(systemctl list-unit-files 'nftban*' 'nftband*' 'nftables.service' --no-legend 2>/dev/null \
            | awk '{print $1}' | grep -E '\.(service|socket|timer)$' | sort -u)
    local nunits=0
    for unit in $units; do
        systemctl status "$unit" --no-pager > "$svc_dir/${unit}.txt" 2>&1 || true
        nunits=$((nunits + 1))
    done
    _support_log OK "Systemd unit status ($nunits nftban/nftband units)"

    # Failed units (whole-system) — DEGRADED diagnosis
    systemctl --failed --all --no-pager > "$svc_dir/failed-units.txt" 2>&1 || true
    _support_log OK "Failed units"

    # Per-unit Result / restart / OOM properties (actionable failure signal)
    {
        echo "# Per-unit properties (Result / ExecMainStatus / NRestarts / OOM)"
        echo "# Collected: $(date -Iseconds)"
        for unit in $units; do
            echo ""
            echo "=== $unit ==="
            systemctl show "$unit" \
                -p ActiveState -p SubState -p Result -p ExecMainStatus -p ExecMainCode \
                -p NRestarts -p OOMPolicy -p MemoryCurrent -p MemoryMax -p ActiveEnterTimestamp \
                2>/dev/null || echo "(show failed)"
        done
    } > "$svc_dir/unit-properties.txt"
    _support_log OK "Unit Result/OOM properties"

    # Timer status
    systemctl list-timers 'nftban*' 'nftband*' --all --no-pager > "$svc_dir/timers.txt" 2>&1 || true
}

_collect_install_info() {
    local bundle_dir="$1"
    local install_dir="$bundle_dir/install"
    mkdir -p "$install_dir" || return 1

    # Detect install type
    {
        echo "# NFTBan Installation Info"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # Install type detection
        echo "=== Install Type ==="
        if [[ -f ${NFTBAN_CONFIG_DIR}/.install_type ]]; then
            echo "Install type file: $(cat ${NFTBAN_CONFIG_DIR}/.install_type)"
        elif rpm -q nftban-core &>/dev/null 2>&1; then
            echo "Install type: rpm"
            echo ""
            echo "=== RPM Package Info ==="
            rpm -qi nftban-core 2>&1 || true
        elif dpkg -l nftban 2>/dev/null | grep -q '^ii'; then
            echo "Install type: deb"
            echo ""
            echo "=== DEB Package Info ==="
            dpkg -l nftban 2>&1 || true
            dpkg -s nftban 2>&1 || true
        elif [[ -d "${NFTBAN_GIT_REPO:-/opt/nftban}/.git" ]]; then
            echo "Install type: git"
            echo "Git repo: ${NFTBAN_GIT_REPO:-/opt/nftban}"
        else
            echo "Install type: unknown"
        fi
        echo ""

        # PATH info
        echo "=== PATH ==="
        echo "PATH=$PATH"
        echo ""
        echo "which nftban: $(which nftban 2>&1 || echo 'not found')"
        echo "which nftban-core: $(which nftban-core 2>&1 || echo 'not found')"
        echo "which nft: $(which nft 2>&1 || echo 'not found')"
        echo ""

    } > "$install_dir/install-type.txt"
    _support_log OK "Install type detection"

    # Machine-written install/upgrade state (INSTALL_STATE / INSTALL_VERSION /
    # PHASE_REACHED / FAILURE_REASON / REBUILD_EXIT_CODE) — DEGRADED/upgrade diagnosis.
    local state_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state"
    if [[ -f "$state_file" ]]; then
        {
            echo "# install_state (machine-written; do not edit)"
            echo "# Source: $state_file"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            cat "$state_file"
        } > "$install_dir/install_state.txt" 2>&1
        _support_log OK "install_state"
    else
        _support_log SKIP "install_state (not present: $state_file)"
    fi
}

_collect_binaries() {
    local bundle_dir="$1"
    local bin_dir="$bundle_dir/binaries"
    mkdir -p "$bin_dir" || return 1

    {
        echo "# NFTBan Binary Info"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # Binary locations
        echo "=== Binary Locations ==="
        for bin_path in /usr/sbin/nftban /usr/lib/nftban/bin/nftban-core \
                        /usr/lib/nftban/bin/nftband; do
            if [[ -f "$bin_path" ]]; then
                echo "$bin_path: $(ls -la "$bin_path" 2>&1)"
            else
                echo "$bin_path: NOT FOUND"
            fi
        done
        echo ""

        # Go binary versions
        echo "=== Go Binary Versions ==="
        for binary in nftban-core nftband; do
            local bin_path="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/$binary"

            if [[ -x "$bin_path" ]]; then
                echo "$binary: $("$bin_path" --version 2>&1 | head -1 || echo 'version failed')"
            else
                echo "$binary: not executable or not found"
            fi
        done
        echo ""

        # Capabilities
        echo "=== Binary Capabilities ==="
        if command -v getcap &>/dev/null; then
            for bin_path in /usr/lib/nftban/bin/nftban-core /usr/lib/nftban/bin/nftband; do
                if [[ -f "$bin_path" ]]; then
                    echo "$bin_path: $(getcap "$bin_path" 2>&1 || echo 'no caps')"
                fi
            done
        else
            echo "getcap not available"
        fi
        echo ""

        # File permissions on critical files
        echo "=== Critical File Permissions ==="
        for path in /usr/sbin/nftban ${NFTBAN_CONFIG_DIR}/nftban.conf \
                    /usr/lib/nftban/lib/nft_schema.sh ${NFTBAN_DATA_DIR}; do
            if [[ -e "$path" ]]; then
                ls -la "$path" 2>&1
            else
                echo "$path: NOT FOUND"
            fi
        done

    } > "$bin_dir/binaries.txt"
    _support_log OK "Binary information"
}

_collect_distro_config() {
    local bundle_dir="$1"
    local distro_dir="$bundle_dir/distro"
    mkdir -p "$distro_dir" || return 1

    {
        echo "# Distro Configuration"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # OS detection
        echo "=== OS Detection ==="
        if [[ -f /etc/os-release ]]; then
            source /etc/os-release || true
            echo "ID: ${ID:-unknown}"
            echo "VERSION_ID: ${VERSION_ID:-unknown}"
            echo "PRETTY_NAME: ${PRETTY_NAME:-unknown}"
        fi
        echo ""

        # Distro config file
        echo "=== Distro Config Files ==="
        ls -la "${NFTBAN_CONFIG_DIR}/distros/" 2>&1 || echo "${NFTBAN_CONFIG_DIR}/distros/ not found"
        echo ""

        # Active distro config
        local distro_id="${ID:-unknown}"
        local distro_version="${VERSION_ID:-unknown}"
        local expected_config="${NFTBAN_CONFIG_DIR}/distros/${distro_id}-${distro_version}.conf"
        echo "=== Expected Config: $expected_config ==="
        if [[ -f "$expected_config" ]]; then
            echo "EXISTS: yes"
            echo "Content preview:"
            head -30 "$expected_config"
        else
            echo "EXISTS: no"
            echo "Available configs:"
            ls ${NFTBAN_CONFIG_DIR}/distros/*.conf 2>/dev/null || echo "none"
        fi

    } > "$distro_dir/distro-config.txt"
    _support_log OK "Distro configuration"
}

_collect_fhs_structure() {
    local bundle_dir="$1"
    local fhs_dir="$bundle_dir/fhs"
    mkdir -p "$fhs_dir" || return 1

    {
        echo "# FHS Directory Structure"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # Key directories
        echo "=== Key Directories ==="
        for dir in ${NFTBAN_CONFIG_DIR} /usr/lib/nftban ${NFTBAN_DATA_DIR} ${NFTBAN_LOG_DIR} \
                   "${NFTBAN_RUN_DIR:-/run/nftban}" /usr/share/nftban; do
            if [[ -d "$dir" ]]; then
                echo "$dir: $(ls -ld "$dir" 2>&1)"
            else
                echo "$dir: NOT FOUND"
            fi
        done
        echo ""

        # Detailed listing
        echo "=== /etc/nftban structure ==="
        find ${NFTBAN_CONFIG_DIR} -type f -o -type d 2>/dev/null | head -50 || echo "not accessible"
        echo ""

        echo "=== /var/lib/nftban structure ==="
        find ${NFTBAN_DATA_DIR} -type f -o -type d 2>/dev/null | head -50 || echo "not accessible"
        echo ""

        # Disk space
        echo "=== Disk Space ==="
        df -h ${NFTBAN_CONFIG_DIR} ${NFTBAN_DATA_DIR} ${NFTBAN_LOG_DIR} 2>/dev/null || df -h / 2>/dev/null
        echo ""

        # Immutable flags
        echo "=== Immutable Flags (chattr) ==="
        if command -v lsattr &>/dev/null; then
            lsattr /usr/lib/nftban/lib/*.sh 2>/dev/null | grep -E '^....i' || echo "No immutable files found"
        else
            echo "lsattr not available"
        fi

    } > "$fhs_dir/fhs-structure.txt"
    _support_log OK "FHS directory structure"
}

_collect_whitelist_blacklist() {
    local bundle_dir="$1"
    local lists_dir="$bundle_dir/lists"
    mkdir -p "$lists_dir" || return 1

    # Whitelist files
    if [[ -d ${NFTBAN_CONFIG_DIR}/whitelist.d ]]; then
        {
            echo "# Whitelist Files"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            for wl in ${NFTBAN_CONFIG_DIR}/whitelist.d/*.conf; do
                if [[ -f "$wl" ]]; then
                    echo "=== $(basename "$wl") ==="
                    cat "$wl"
                    echo ""
                fi
            done
        } > "$lists_dir/whitelists.txt"
        _support_log OK "Whitelist files"
    else
        _support_log SKIP "Whitelist files (directory not found)"
    fi

    # Blacklist summary (don't dump full lists - could be huge)
    {
        echo "# Blacklist Summary"
        echo "# Collected: $(date -Iseconds)"
        echo ""
        if [[ -d ${NFTBAN_DATA_DIR}/blacklists ]]; then
            echo "=== Blacklist Files ==="
            ls -la ${NFTBAN_DATA_DIR}/blacklists/ 2>&1
            echo ""
            echo "=== Entry Counts ==="
            for bl in ${NFTBAN_DATA_DIR}/blacklists/*.txt; do
                if [[ -f "$bl" ]]; then
                    echo "$(basename "$bl"): $(wc -l < "$bl") entries"
                fi
            done 2>/dev/null || echo "No blacklist files"
        else
            echo "Blacklist directory not found"
        fi
    } > "$lists_dir/blacklist-summary.txt"
    _support_log OK "Blacklist summary"
}

_collect_geoip() {
    local bundle_dir="$1"
    local geoip_dir="$bundle_dir/geoip"
    mkdir -p "$geoip_dir" || return 1

    {
        echo "# GeoIP Database Info"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        local db_path="${NFTBAN_DATA_DIR}/geoip/dbip-country-lite.mmdb"
        echo "=== Database File ==="
        if [[ -f "$db_path" ]]; then
            echo "Path: $db_path"
            echo "Size: $(ls -lh "$db_path" | awk '{print $5}')"
            echo "Modified: $(stat -c '%y' "$db_path" 2>/dev/null || stat -f '%Sm' "$db_path" 2>/dev/null)"

            # Calculate age
            local db_mtime file_age_days
            db_mtime=$(stat -c '%Y' "$db_path" 2>/dev/null || stat -f '%m' "$db_path" 2>/dev/null)
            file_age_days=$(( ($(date +%s) - db_mtime) / 86400 ))
            echo "Age: ${file_age_days} days"

            if [[ $file_age_days -gt 30 ]]; then
                echo "WARNING: Database is older than 30 days!"
            fi
        else
            echo "Database NOT FOUND at $db_path"
        fi
        echo ""

        # GeoIP config (v1.241 P1: redacted — it can hold GEOIP_MAXMIND_KEY)
        echo "=== GeoIP Configuration ==="
        if [[ -f ${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf ]]; then
            grep -v '^#' ${NFTBAN_CONFIG_DIR}/conf.d/geoip/main.conf | grep -v '^$' || echo "empty config"
        else
            echo "Config not found"
        fi

    } | _support_scrub_stream > "$geoip_dir/geoip-info.txt"
    _support_log OK "GeoIP database info"
}

_collect_daemon_status() {
    local bundle_dir="$1"
    local daemon_dir="$bundle_dir/daemon"
    mkdir -p "$daemon_dir" || return 1

    {
        echo "# NFTBan Daemon Status"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # Socket status
        echo "=== nftband.socket ==="
        systemctl status nftband.socket --no-pager 2>&1 || echo "socket not found"
        echo ""

        # Daemon status
        echo "=== nftband.service ==="
        systemctl status nftband.service --no-pager 2>&1 || echo "service not found"
        echo ""

        # Socket file
        echo "=== Socket File ==="
        ls -la "${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock" 2>&1 || echo "socket file not found"
        echo ""

        # Test daemon connectivity
        echo "=== Daemon Connectivity Test ==="
        if [[ -S "${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock" ]]; then
            if command -v socat &>/dev/null; then
                # v1.236: the request key is "method" ({"action":...} was answered "unknown method"); -t keeps the answer.
                echo '{"method":"ping"}' | timeout 5 socat -t 5 - "UNIX-CONNECT:${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock" 2>&1 || echo "ping failed"
            else
                echo "socat not available for connectivity test"
            fi
        else
            echo "Socket not available"
        fi

    } > "$daemon_dir/daemon-status.txt"
    _support_log OK "Daemon status"
}

_collect_recent_activity() {
    local bundle_dir="$1"
    local activity_dir="$bundle_dir/activity"
    mkdir -p "$activity_dir" || return 1

    # Recent bans from journal
    {
        echo "# Recent Ban Activity"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== Last 20 Ban Events ==="
        if command -v journalctl &>/dev/null; then
            journalctl -u nftband --no-pager --since "24 hours ago" 2>/dev/null | \
                grep -iE '(ban|block|reject|drop)' | tail -20 || echo "No ban events found"
        fi
        echo ""

        echo "=== Last 10 Errors ==="
        if command -v journalctl &>/dev/null; then
            journalctl -u nftband -p err --no-pager --since "24 hours ago" -n 10 2>&1 || echo "No errors"
        fi

    } | _support_scrub_stream > "$activity_dir/recent-bans.txt"
    _support_log OK "Recent ban activity"

    # Feed status
    {
        echo "# Feed Status"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== Feed Configuration ==="
        if [[ -f ${NFTBAN_CONFIG_DIR}/conf.d/feeds.conf ]]; then
            grep -E '^FEED_.*_ENABLED=' ${NFTBAN_CONFIG_DIR}/conf.d/feeds.conf 2>/dev/null || echo "No feeds configured"
        else
            echo "feeds.conf not found"
        fi
        echo ""

        echo "=== Feed Files ==="
        if [[ -d ${NFTBAN_DATA_DIR}/feeds ]]; then
            ls -la ${NFTBAN_DATA_DIR}/feeds/ 2>&1
        else
            echo "Feed directory not found"
        fi

    } > "$activity_dir/feed-status.txt"
    _support_log OK "Feed status"
}

_collect_mail_status() {
    local bundle_dir="$1"
    local mail_dir="$bundle_dir/mail"
    mkdir -p "$mail_dir" || return 1

    {
        echo "# Mail System Status"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== Mail Configuration ==="
        if [[ -f ${NFTBAN_CONFIG_DIR}/conf.d/mail.conf ]]; then
            # v1.241 P1: the whole section goes through the shared redactor (the former
            # case-sensitive `grep -v (PASS|SECRET|TOKEN)` missed *_APIKEY and lower case).
            grep -v -E '^[[:space:]]*(#|$)' ${NFTBAN_CONFIG_DIR}/conf.d/mail.conf 2>/dev/null || echo "Could not read"
        else
            echo "mail.conf not found"
        fi
        echo ""

        echo "=== Mail System Detection ==="
        for mta in postfix sendmail exim4 msmtp mailx; do
            if command -v "$mta" &>/dev/null; then
                echo "$mta: $(which "$mta")"
            fi
        done
        echo ""

        echo "=== Mail Queue ==="
        if command -v mailq &>/dev/null; then
            mailq 2>&1 | head -20 || echo "mailq failed"
        else
            echo "mailq not available"
        fi
        echo ""

        echo "=== SMTP Ports ==="
        ss -tlnp 2>/dev/null | grep -E ':25|:465|:587' || echo "No SMTP ports listening locally"

    } | _support_scrub_stream > "$mail_dir/mail-status.txt"
    _support_log OK "Mail system status"
}

_collect_module_status() {
    local bundle_dir="$1"
    local mod_dir="$bundle_dir/modules"
    mkdir -p "$mod_dir" || return 1

    # Collect individual module status
    if command -v nftban &>/dev/null; then
        # DDoS module
        {
            echo "# DDoS Module Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban ddos status 2>&1 || echo "Command failed"
        } | _support_scrub_stream > "$mod_dir/ddos.txt"

        # Portscan module
        {
            echo "# Portscan Module Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban portscan status 2>&1 || echo "Command failed"
        } | _support_scrub_stream > "$mod_dir/portscan.txt"

        # GeoBan module
        {
            echo "# GeoBan Module Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban geoban status 2>&1 || echo "Command failed"
        } | _support_scrub_stream > "$mod_dir/geoban.txt"

        # Feeds module
        {
            echo "# Feeds Module Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban feeds status 2>&1 || echo "Command failed"
        } | _support_scrub_stream > "$mod_dir/feeds.txt"

        # RBL module
        {
            echo "# RBL Module Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban rbl status 2>&1 || echo "Command failed"
            echo ""
            echo "=== RBL Check Results (cached) ==="
            if [[ -d /var/cache/nftban/rbl ]]; then
                ls -la /var/cache/nftban/rbl/ 2>&1 || true
                for f in /var/cache/nftban/rbl/*.json; do
                    [[ -f "$f" ]] && echo "$(basename "$f"): $(cat "$f" 2>/dev/null | head -5)" || true
                done
            fi
        } | _support_scrub_stream > "$mod_dir/rbl.txt"

        # Login monitor
        {
            echo "# Login Monitor Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban login status 2>&1 || echo "Command failed"
        } | _support_scrub_stream > "$mod_dir/login.txt"

        # HTTP Exploit Scanner (BotScan) — v1.219.0: BotScan can ban via blacklist_manual_*,
        # so its config/timer/runstate/pattern-inventory must be in the bundle for forensics.
        # Read-only, cheap surfaces only (no access-log content scan). v1.241 P1: the whole section
        # (status, config, runstate.json, override.local) goes through the shared redactor.
        {
            echo "# HTTP Exploit Scanner (BotScan) Status"
            echo "# Collected: $(date -Iseconds)"
            echo ""
            nftban botscan status 2>&1 || echo "Command failed"
            echo ""
            echo "## botscan config"
            nftban botscan config 2>&1 || echo "Command failed"
            echo ""
            echo "## runstate.json"
            # v1.242: sources[] names every web log (site names). The bundle keeps the state and the
            # numbers of each source, not the name; a record that jq cannot read is not copied.
            jq '(.sources // []) as $s | .sources = [$s | to_entries[] | .value + {name: "log-\(.key + 1)"} | .cause |= (if . == "" then "" else "see: nftban botscan status" end)]' \
                "${NFTBAN_DATA_DIR:-/var/lib/nftban}/botscan/runstate.json" 2>/dev/null || echo "(no readable runstate.json)"
            echo ""
            echo "## pattern inventory (enabled/total per file; names + match_type only, no request data)"
            for pf in "${NFTBAN_LIB_DIR:-/usr/lib/nftban}"/data/botscan_*.patterns "${NFTBAN_CONFIG_DIR:-/etc/nftban}"/patterns.d/botscan/*.patterns; do
                [[ -f "$pf" ]] || continue
                local _en _tot
                # `|| echo 0` appended a second zero to grep -c's own "0" on
                # no-match, so an empty pattern file reported "0\n0 enabled" —
                # a support bundle stating a count it never measured.
                _tot=$(grep -cE '^[A-Za-z]' "$pf" 2>/dev/null || true)
                _en=$(grep -cE '\|true\|[^|]*$' "$pf" 2>/dev/null || true)
                echo "$(basename "$pf"): ${_en:-0} enabled / ${_tot:-0} records"
                awk -F'|' '/^[A-Za-z]/{print "    "$1" ["$(NF-5)"]"}' "$pf" 2>/dev/null | head -60
            done
            # v1.234.0: operator enable/disable decisions + stale (inactive) pattern files
            echo "override.local:"; sed 's/^/    /' "${NFTBAN_CONFIG_DIR:-/etc/nftban}/patterns.d/botscan/override.local" 2>/dev/null || echo "    (none)"
            echo "stale pattern files (NOT loaded):"
            local _spf _sn=0
            for _spf in "${NFTBAN_CONFIG_DIR:-/etc/nftban}"/patterns.d/botscan/*.patterns.{rpmsave,rpmnew,rpmorig,nftban-saved,migrated-v1234} \
                        "${NFTBAN_CONFIG_DIR:-/etc/nftban}"/patterns.d/botscan/*.patterns.dpkg-*; do
                [[ -e "$_spf" ]] || continue
                echo "    ${_spf##*/}"; _sn=$((_sn + 1))
            done
            [[ "$_sn" -gt 0 ]] || echo "    (none)"
        } | _support_scrub_stream > "$mod_dir/botscan.txt"

        _support_log OK "Module status (7 modules incl. BotScan)"
    else
        _support_log SKIP "Module status (nftban not in PATH)"
    fi
}

_collect_stats_summary() {
    local bundle_dir="$1"

    if ! command -v nftban &>/dev/null; then
        _support_log SKIP "Stats summary (nftban not in PATH)"
        return 0
    fi

    {
        echo "# Statistics Summary"
        echo "# Collected: $(date -Iseconds)"
        echo ""
        nftban stats 2>&1 || echo "Stats command failed"
        echo ""
        echo "=== Top IPs ==="
        nftban stats top --limit 10 2>&1 || echo "Top IPs failed"
    } > "$bundle_dir/stats-summary.txt"
    _support_log OK "Statistics summary"
}

_collect_disk_usage() {
    local bundle_dir="$1"

    {
        echo "# NFTBan Disk Usage"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== Directory Sizes ==="
        for dir in ${NFTBAN_CONFIG_DIR} ${NFTBAN_DATA_DIR} ${NFTBAN_LOG_DIR} /var/cache/nftban /usr/lib/nftban; do
            if [[ -d "$dir" ]]; then
                echo "$dir: $(du -sh "$dir" 2>/dev/null | cut -f1)"
            fi
        done
        echo ""

        echo "=== Large Files (>10MB) ==="
        find ${NFTBAN_DATA_DIR} ${NFTBAN_LOG_DIR} /var/cache/nftban -type f -size +10M 2>/dev/null | \
            while read -r f; do
                echo "$f: $(du -h "$f" 2>/dev/null | cut -f1)"
            done || echo "None found"
        echo ""

        echo "=== Disk Space Available ==="
        df -h / /var 2>/dev/null | head -5

    } > "$bundle_dir/disk-usage.txt"
    _support_log OK "Disk usage"
}

_collect_cron_jobs() {
    local bundle_dir="$1"

    {
        echo "# NFTBan Cron Jobs"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== /etc/cron.d/nftban* ==="
        for f in /etc/cron.d/nftban*; do
            if [[ -f "$f" ]]; then
                echo "--- $(basename "$f") ---"
                cat "$f"
                echo ""
            fi
        done 2>/dev/null || echo "No nftban cron files"

        echo "=== Root Crontab (nftban entries) ==="
        crontab -l 2>/dev/null | grep -i nftban || echo "No nftban entries in root crontab"
        echo ""

        echo "=== Systemd Timers ==="
        systemctl list-timers 'nftban*' --no-pager 2>&1 || echo "No timers or systemctl not available"

    } | _support_scrub_stream > "$bundle_dir/cron-jobs.txt"
    _support_log OK "Cron jobs and timers"
}

_collect_recent_errors() {
    local bundle_dir="$1"

    {
        echo "# Recent Errors and Warnings"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== Journal Errors (last 24h) ==="
        if command -v journalctl &>/dev/null; then
            journalctl -u 'nftban*' --since "24 hours ago" --no-pager -p err 2>&1 | tail -100 || echo "No errors"
        fi
        echo ""

        echo "=== Log File Errors ==="
        if [[ -d ${NFTBAN_LOG_DIR} ]]; then
            grep -h -i -E '(error|fail|critical|warn)' ${NFTBAN_LOG_DIR}/*.log 2>/dev/null | tail -50 || echo "No errors in log files"
        fi

    } | _support_scrub_stream > "$bundle_dir/recent-errors.txt"
    _support_log OK "Recent errors"
}

_collect_ssh_port() {
    local bundle_dir="$1"
    local ssh_dir="$bundle_dir/ssh"
    mkdir -p "$ssh_dir" || return 1

    {
        echo "# SSH Port Diagnostics"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # sshd_config port
        echo "=== sshd_config ==="
        if [[ -f /etc/ssh/sshd_config ]]; then
            grep -Ei '^[[:space:]]*(Port|ListenAddress)' /etc/ssh/sshd_config 2>/dev/null || echo "No explicit Port/ListenAddress (default 22)"
            # Include drop-in configs
            for inc in /etc/ssh/sshd_config.d/*.conf; do
                [[ -f "$inc" ]] || continue
                local port_line
                port_line=$(grep -Ei '^[[:space:]]*Port' "$inc" 2>/dev/null) || true
                [[ -n "$port_line" ]] && echo "  $inc: $port_line" || true
            done
        else
            echo "/etc/ssh/sshd_config not found"
        fi
        echo ""

        # State file
        echo "=== NFTBan SSH State ==="
        local state_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/ssh_port"
        if [[ -f "$state_file" ]]; then
            echo "State file: $(cat "$state_file")"
        else
            echo "No state file ($state_file)"
        fi
        echo ""

        # Live listening port
        echo "=== Live SSH Listening ==="
        ss -tlnp 2>/dev/null | grep -E 'sshd|:22\b' || echo "No sshd listeners found"
        echo ""

        # nftables tcp_ports_in set (IPv4 + IPv6)
        echo "=== nft tcp_ports_in (SSH) ==="
        if command -v nft &>/dev/null; then
            echo "# IPv4:"
            nft list set ip nftban tcp_ports_in 2>/dev/null || echo "Set not found"
            echo ""
            echo "# IPv6:"
            nft list set ip6 nftban tcp_ports_in 2>/dev/null || echo "Set not found"
        fi
        echo ""

        # SSH port in the rules file that is loaded at boot
        local boot_file; boot_file="$(_support_boot_file)"
        echo "=== $boot_file SSH ==="
        if [[ -f "$boot_file" ]]; then
            grep -n -m5 'ssh\|22\|__SSH_PORT__' "$boot_file" 2>/dev/null || echo "No SSH references"
        else
            echo "Not found"
        fi

    } > "$ssh_dir/ssh-port.txt"
    _support_log OK "SSH port diagnostics"
}

_collect_firewall_conflicts() {
    local bundle_dir="$1"
    local conflict_dir="$bundle_dir/conflicts"
    mkdir -p "$conflict_dir" || return 1

    {
        echo "# Firewall Conflict Detection"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # Ghost table scan
        echo "=== Ghost Tables (iptables-nft artifacts) ==="
        if command -v nft &>/dev/null; then
            local all_tables
            all_tables=$(nft list tables 2>/dev/null) || all_tables=""
            local ghost_candidates=("ip filter" "ip6 filter" "ip nat" "ip6 nat" "ip mangle" "ip6 mangle" "ip security" "ip6 security" "inet firewalld" "inet filter")
            for gt in "${ghost_candidates[@]}"; do
                if echo "$all_tables" | grep -F >/dev/null "table $gt"; then
                    echo "  FOUND: $gt"
                else
                    echo "  clean: $gt"
                fi
            done
        else
            echo "nft not available"
        fi
        echo ""

        # CSF detection
        echo "=== CSF (ConfigServer Firewall) ==="
        if [[ -f /etc/csf/csf.conf ]]; then
            echo "CSF installed: /etc/csf/csf.conf"
            grep -E '^TESTING\s*=' /etc/csf/csf.conf 2>/dev/null || true
            grep -E '^TCP_IN\s*=' /etc/csf/csf.conf 2>/dev/null || true
            systemctl is-active csf 2>/dev/null && echo "CSF service: active" || echo "CSF service: inactive/not found"
        else
            echo "CSF not installed"
        fi
        echo ""

        # firewalld detection
        echo "=== firewalld ==="
        if command -v firewall-cmd &>/dev/null; then
            echo "firewalld installed"
            systemctl is-active firewalld 2>/dev/null && echo "firewalld: active" || echo "firewalld: inactive"
        else
            echo "firewalld not installed"
        fi
        echo ""

        # iptables-nft detection
        echo "=== iptables backend ==="
        if command -v iptables &>/dev/null; then
            echo "iptables version: $(iptables --version 2>&1)"
            if iptables --version 2>&1 | grep -q 'nf_tables'; then
                echo "Backend: nf_tables (iptables-nft)"
            else
                echo "Backend: legacy"
            fi
        else
            echo "iptables not installed"
        fi

    } > "$conflict_dir/firewall-conflicts.txt"
    _support_log OK "Firewall conflict detection"
}

_collect_config_divergence() {
    local bundle_dir="$1"
    local div_dir="$bundle_dir/config-divergence"
    mkdir -p "$div_dir" || return 1

    {
        echo "# Config Divergence Detection"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # .rpmnew files
        echo "=== RPM .rpmnew Files ==="
        local rpmnew_count=0
        while IFS= read -r -d '' f; do
            echo "  FOUND: $f ($(stat -c '%y' "$f" 2>/dev/null || echo 'unknown date'))"
            rpmnew_count=$((rpmnew_count + 1))
        done < <(find /etc/nftban -name '*.rpmnew' -print0 2>/dev/null)
        [[ $rpmnew_count -eq 0 ]] && echo "  None found"
        echo ""

        # .dpkg-dist files
        echo "=== DEB .dpkg-dist Files ==="
        local dpkg_count=0
        while IFS= read -r -d '' f; do
            echo "  FOUND: $f ($(stat -c '%y' "$f" 2>/dev/null || echo 'unknown date'))"
            dpkg_count=$((dpkg_count + 1))
        done < <(find /etc/nftban -name '*.dpkg-dist' -print0 2>/dev/null)
        [[ $dpkg_count -eq 0 ]] && echo "  None found"
        echo ""

        # P12-E01 + OPEN-STALE-CONFFILE-ARTIFACT-SEMANTIC-REENTRY (v1.240): displaced copies
        # are NEVER loaded (every loader globs *.conf). Listed so the reader sees operator
        # lists that are not enforced and an older-release nftables.conf.rpmsave.
        echo "=== Displaced Files (.rpmsave/.rpmorig/.dpkg-old) - NOT loaded ==="
        local displaced_count=0
        while IFS= read -r -d '' f; do
            echo "  FOUND: $f ($(stat -c '%y' "$f" 2>/dev/null || echo 'unknown date'))"
            displaced_count=$((displaced_count + 1))
        done < <(find "${NFTBAN_CONFIG_DIR:-/etc/nftban}" -type f \
                      \( -name '*.rpmsave' -o -name '*.rpmorig' -o -name '*.dpkg-old' \) -print0 2>/dev/null)
        [[ $displaced_count -eq 0 ]] && echo "  None found"
        echo ""

        # Placeholder check in the rules file that is loaded at boot
        local boot_file; boot_file="$(_support_boot_file)"
        echo "=== Placeholder Check ($boot_file) ==="
        if [[ -f "$boot_file" ]]; then
            local placeholders
            placeholders=$(grep -cE '__SSH_PORT__|__CT_LIMIT_SSH__|__CT_LIMIT_HTTP__|__CT_LIMIT_MAIL__' "$boot_file" 2>/dev/null) || placeholders=0
            if [[ "$placeholders" -gt 0 ]]; then
                echo "  CRITICAL: $placeholders raw placeholders found — BOOT UNSAFE"
                grep -n '__SSH_PORT__\|__CT_LIMIT_' "$boot_file" 2>/dev/null
            else
                echo "  OK: No raw placeholders — boot safe"
            fi
        else
            echo "  $boot_file not found"
        fi
        echo ""

        # Template availability
        echo "=== Template File ==="
        local tpl="/usr/lib/nftban/templates/nftables.conf.tpl"
        if [[ -f "$tpl" ]]; then
            echo "  Present: $tpl ($(stat -c '%y' "$tpl" 2>/dev/null || echo 'unknown date'))"
        else
            echo "  Missing: $tpl (pre-v1.50.0 install)"
        fi

    } > "$div_dir/config-divergence.txt"
    _support_log OK "Config divergence detection"
}

_collect_feeds_nft_mismatch() {
    local bundle_dir="$1"
    local feeds_dir="$bundle_dir/feeds-mismatch"
    mkdir -p "$feeds_dir" || return 1

    {
        echo "# Feeds vs NFT Set Mismatch Check"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # Feed files on disk
        echo "=== Feed Files on Disk ==="
        local disk_total=0
        local data_feeds="${NFTBAN_DATA_DIR:-/var/lib/nftban}/feeds"
        if [[ -d "$data_feeds" ]]; then
            for feed_file in "$data_feeds"/*.txt; do
                [[ -f "$feed_file" ]] || continue
                local count
                count=$(grep -cE '^[0-9]' "$feed_file" 2>/dev/null) || count=0
                echo "  $(basename "$feed_file"): $count IPs"
                disk_total=$((disk_total + count))
            done
            echo "  TOTAL on disk: $disk_total IPs"
        else
            echo "  Feed directory not found ($data_feeds)"
        fi
        echo ""

        # NFT set counts
        echo "=== NFT Set Element Counts ==="
        if command -v nft &>/dev/null; then
            for setname in blacklist_ipv4 blacklist_ipv6; do
                local nft_family="ip"
                [[ "$setname" == *_ipv6 ]] && nft_family="ip6"
                local nft_count
                nft_count=$(nft -j list set "$nft_family" nftban "$setname" 2>/dev/null | grep -o '"elem"' | wc -l) || nft_count=0
                # Fallback: count elements line by line
                if [[ "$nft_count" -eq 0 ]]; then
                    nft_count=$(nft list set "$nft_family" nftban "$setname" 2>/dev/null | grep -cE '^\s+[0-9]') || nft_count=0
                fi
                echo "  $setname: $nft_count elements"
            done
        else
            echo "  nft not available"
        fi
        echo ""

        # Mismatch verdict
        echo "=== Mismatch Verdict ==="
        if [[ "$disk_total" -gt 0 ]]; then
            # The kernel side of this comparison used to be `... | grep -c` with
            # the count forced to 0 on failure, so a set that could not be READ
            # was indistinguishable from a set that was read and found EMPTY.
            # Only the second one means "feeds not loaded"; the first sent
            # operators to re-run feeds against a firewall that may be fine.
            local nft_raw nft_v4 nft_readable=true
            nft_raw=$(nft list set ip nftban blacklist_ipv4 2>/dev/null) || nft_readable=false
            if [[ "$nft_readable" == "true" ]]; then
                nft_v4=$(printf '%s\n' "$nft_raw" | grep -cE '^[[:space:]]+[0-9]') || nft_v4=0
            fi
            if [[ "$nft_readable" != "true" ]]; then
                echo "  UNKNOWN: $disk_total IPs on disk; the kernel set could not be read"
                echo "  The disk/kernel comparison was NOT performed — this is not evidence that feeds are missing."
                echo "  Check: nft list set ip nftban blacklist_ipv4"
            elif [[ "$nft_v4" -eq 0 ]]; then
                echo "  WARNING: $disk_total IPs on disk but 0 in nft — feeds not loaded"
                echo "  Fix: nftban feeds update && nftban sync"
            else
                echo "  OK: disk=$disk_total nft=$nft_v4"
            fi
        else
            echo "  No feed IPs on disk — nothing to compare"
        fi

    } > "$feeds_dir/feeds-nft-mismatch.txt"
    _support_log OK "Feeds vs NFT mismatch check"
}

_collect_panel_detection() {
    local bundle_dir="$1"
    local panel_dir="$bundle_dir/panel"
    mkdir -p "$panel_dir" || return 1

    {
        echo "# Control Panel Detection"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # DirectAdmin
        echo "=== DirectAdmin ==="
        if [[ -d /usr/local/directadmin ]]; then
            echo "Installed: /usr/local/directadmin"
            /usr/local/directadmin/directadmin v 2>/dev/null || echo "Version unknown"
            # BFM status
            if [[ -f /usr/local/directadmin/conf/directadmin.conf ]]; then
                grep -i 'brute_force' /usr/local/directadmin/conf/directadmin.conf 2>/dev/null | head -5 || echo "No BFM config"
            fi
        else
            echo "Not installed"
        fi
        echo ""

        # cPanel
        echo "=== cPanel ==="
        if [[ -f /usr/local/cpanel/version ]]; then
            echo "Installed: $(cat /usr/local/cpanel/version 2>/dev/null)"
            # cPHulk status
            if command -v whmapi1 &>/dev/null; then
                whmapi1 configureservice service=cphulkd 2>/dev/null | grep -E 'enabled|running' | head -3 || echo "cPHulk status unknown"
            fi
        else
            echo "Not installed"
        fi
        echo ""

        # Plesk
        echo "=== Plesk ==="
        if [[ -f /usr/local/psa/version ]]; then
            echo "Installed: $(cat /usr/local/psa/version 2>/dev/null)"
            # Plesk Firewall extension
            if [[ -d /usr/local/psa/admin/plib/modules/firewall ]]; then
                echo "Plesk Firewall extension: installed"
            else
                echo "Plesk Firewall extension: not installed"
            fi
        else
            echo "Not installed"
        fi
        echo ""

        # CSF on panels
        echo "=== CSF with Panel ==="
        if [[ -f /etc/csf/csf.conf ]]; then
            echo "CSF installed"
            grep -E '^TESTING\s*=' /etc/csf/csf.conf 2>/dev/null || true
            if [[ -f /usr/local/cpanel/version ]]; then
                echo "Panel: cPanel (CSF+cPanel combo)"
            elif [[ -d /usr/local/directadmin ]]; then
                echo "Panel: DirectAdmin (CSF+DA combo)"
            fi
        fi

    } > "$panel_dir/panel-detection.txt"
    _support_log OK "Control panel detection"
}

# v1.242: the file that the distro nftables config includes (lib/boot_projection.sh). Up to v1.241
# the bundle read /etc/nftban/nftables.conf, which is not loaded at boot since v1.229.13.
_support_boot_file() {
    declare -F nftban_boot_projection_path >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/boot_projection.sh" 2>/dev/null || true
    if declare -F nftban_boot_projection_path >/dev/null 2>&1; then
        nftban_boot_projection_path
    else
        printf '%s' "${NFTBAN_CONFIG_DIR:-/etc/nftban}/generated/nftban-boot.nft"
    fi
}

_collect_boot_safety() {
    local bundle_dir="$1"
    local boot_dir="$bundle_dir/boot-safety"
    mkdir -p "$boot_dir" || return 1

    {
        echo "# Boot Safety Check"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        # The rules file that nftables.service loads at boot
        local nftables_conf; nftables_conf="$(_support_boot_file)"
        local template="/usr/lib/nftban/templates/nftables.conf.tpl"

        # Config file exists
        echo "=== Config File Status ==="
        if [[ -f "$nftables_conf" ]]; then
            echo "Config: $nftables_conf ($(stat -c '%s bytes, %y' "$nftables_conf" 2>/dev/null))"
        else
            echo "CRITICAL: $nftables_conf NOT FOUND — no firewall on boot"
        fi
        echo ""

        # Placeholder scan
        echo "=== Placeholder Scan ==="
        if [[ -f "$nftables_conf" ]]; then
            local ph_count
            ph_count=$(grep -cE '__[A-Z_]+__' "$nftables_conf" 2>/dev/null) || ph_count=0
            if [[ "$ph_count" -gt 0 ]]; then
                echo "CRITICAL: $ph_count raw placeholders — nftables will fail on boot"
                grep -n '__[A-Z_]+__' "$nftables_conf" 2>/dev/null
            else
                echo "OK: No raw placeholders"
            fi
        fi
        echo ""

        # nft validation
        echo "=== Config Validation ==="
        if command -v nft &>/dev/null && [[ -f "$nftables_conf" ]]; then
            if nft -c -f "$nftables_conf" 2>&1; then
                echo "PASS: nft -c -f validates successfully"
            else
                echo "FAIL: nft -c -f validation failed"
            fi
        else
            echo "Cannot validate (nft or config missing)"
        fi
        echo ""

        # nftables.service include chain
        echo "=== nftables.service Include Chain ==="
        if [[ -f /etc/sysconfig/nftables.conf ]]; then
            echo "Source: /etc/sysconfig/nftables.conf"
            grep -n 'include.*nftban' /etc/sysconfig/nftables.conf 2>/dev/null || echo "No nftban include found"
        elif [[ -f /etc/nftables.conf ]]; then
            echo "Source: /etc/nftables.conf"
            grep -n 'include.*nftban' /etc/nftables.conf 2>/dev/null || echo "No nftban include found"
        elif [[ -f /etc/nftables/rules/main.nft ]]; then
            echo "Source: /etc/nftables/rules/main.nft"
            grep -n 'include.*nftban' /etc/nftables/rules/main.nft 2>/dev/null || echo "No nftban include found"
        fi
        echo ""

        # Template file
        echo "=== Template ==="
        if [[ -f "$template" ]]; then
            echo "Template: $template (present)"
        else
            echo "Template: $template (MISSING — pre-v1.50.0?)"
        fi

    } > "$boot_dir/boot-safety.txt"
    _support_log OK "Boot safety check"
}

_collect_ipc_test() {
    local bundle_dir="$1"
    local ipc_dir="$bundle_dir/ipc"
    mkdir -p "$ipc_dir" || return 1

    {
        echo "# NFTBand IPC Connectivity Test"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        local sock="${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock"

        echo "=== Socket Status ==="
        if [[ -S "$sock" ]]; then
            echo "Socket: $sock (exists)"
            ls -la "$sock" 2>&1
        else
            echo "Socket: $sock (NOT FOUND)"
            echo "nftband may not be running"
        fi
        echo ""

        echo "=== systemd Socket Activation ==="
        systemctl is-active nftband.socket 2>/dev/null && echo "nftband.socket: active" || echo "nftband.socket: inactive/missing"
        systemctl is-active nftband.service 2>/dev/null && echo "nftband.service: active" || echo "nftband.service: inactive"
        echo ""

        # v1.236 BUG-SUPPORT-BUNDLE-RUNS-SYNC-QUICK (D2): this ran `nftban sync --quick`,
        # a REAL sync that writes the kernel sets, from a diagnostic collector. The
        # connectivity question is answered by a ping, which changes nothing.
        echo "=== IPC Ping Test (read-only) ==="
        local _ipc_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" _ping_out _ping_rc=0
        if [[ -r "$_ipc_lib" ]]; then
            _ping_out="$(timeout 10s bash -c 'source "$1" && nft_ipc_request ping' _ "$_ipc_lib" 2>&1)" || _ping_rc=$?
            echo "$_ping_out"
            if [[ "$_ping_rc" -eq 0 && "$_ping_out" == *'"success":true'* ]]; then
                echo "IPC ping: OK"
            else
                echo "IPC ping: FAILED (exit $_ping_rc)"
            fi
        else
            echo "IPC library not found: $_ipc_lib"
        fi

    } > "$ipc_dir/ipc-test.txt"
    _support_log OK "IPC connectivity test"
}

_collect_postinst_history() {
    local bundle_dir="$1"
    local hist_dir="$bundle_dir/install-history"
    mkdir -p "$hist_dir" || return 1

    {
        echo "# Package Install/Upgrade History"
        echo "# Collected: $(date -Iseconds)"
        echo ""

        echo "=== RPM History ==="
        if command -v rpm &>/dev/null; then
            rpm -qa --last 2>/dev/null | grep -i nftban | head -20 || echo "No nftban RPMs in history"
        else
            echo "rpm not available"
        fi
        echo ""

        echo "=== DEB History ==="
        if [[ -f /var/log/dpkg.log ]]; then
            grep -i nftban /var/log/dpkg.log 2>/dev/null | tail -20 || echo "No nftban entries in dpkg.log"
        elif [[ -f /var/log/dpkg.log.1 ]]; then
            grep -i nftban /var/log/dpkg.log.1 2>/dev/null | tail -20 || echo "No nftban entries"
        else
            echo "dpkg.log not available"
        fi
        echo ""

        echo "=== DNF/YUM Transaction History ==="
        if command -v dnf &>/dev/null; then
            dnf history list 2>/dev/null | head -20 || echo "dnf history unavailable"
        elif command -v yum &>/dev/null; then
            yum history list 2>/dev/null | head -20 || echo "yum history unavailable"
        elif [[ -r /var/log/zypp/history ]]; then
            grep -i nftban /var/log/zypp/history | tail -20 || echo "No nftban entries in the zypper history"
        fi
        echo ""

        echo "=== Install State File ==="
        if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/.install_type" ]]; then
            echo "Type: $(cat "${NFTBAN_CONFIG_DIR:-/etc/nftban}/.install_type" 2>/dev/null)"
        fi
        if [[ -f "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_date" ]]; then
            echo "Install date: $(cat "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_date" 2>/dev/null)"
        fi

    } > "$hist_dir/install-history.txt"
    _support_log OK "Package install history"
}

_collect_botguard_status() {
    local bundle_dir="$1"
    local mod_dir="$bundle_dir/modules"
    mkdir -p "$mod_dir" || return 1

    {
        echo "# BotGuard Module Status"
        echo "# Collected: $(date -Iseconds)"
        echo ""
        if command -v nftban &>/dev/null; then
            nftban botguard status 2>&1 || echo "Command failed or module not available"
        else
            echo "nftban not in PATH"
        fi

        # v1.191 8B inc6B2 — bounded, read-only TEMPORARY decision-cache diagnostics. Aggregate
        # only (no full-cache dump, no IP list); degrade-safe; never fails the support bundle.
        echo ""
        if ! declare -f nftban_botguard_explain_diag_aggregate >/dev/null 2>&1; then
            # shellcheck source=/dev/null
            [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
            # shellcheck source=/dev/null
            [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" ]] && source "${NFTBAN_LIB_DIR}/lib/nftban_botguard_explain.sh" 2>/dev/null || true
        fi
        if declare -f nftban_botguard_explain_diag_aggregate >/dev/null 2>&1; then
            nftban_botguard_explain_diag_aggregate 2>/dev/null || echo "BotGuard temporary cache diagnostics: unavailable"
        else
            echo "BotGuard temporary cache diagnostics: unavailable (explain client not loaded; durable nft-set checks remain authoritative)"
        fi
    } > "$mod_dir/botguard.txt"
    _support_log OK "BotGuard module status"
}

_collect_suricata_status() {
    local bundle_dir="$1"
    local mod_dir="$bundle_dir/modules"
    mkdir -p "$mod_dir" || return 1

    {
        echo "# Suricata Module Status"
        echo "# Collected: $(date -Iseconds)"
        echo ""
        if command -v nftban &>/dev/null; then
            nftban suricata status 2>&1 || echo "Command failed or module not available"
            echo ""
            echo "=== Suricata Service ==="
            systemctl is-active suricata 2>/dev/null && echo "suricata: active" || echo "suricata: inactive/not installed"
            echo ""
            echo "=== Suricata Logs (last 10 alerts) ==="
            if [[ -f /var/log/suricata/fast.log ]]; then
                tail -10 /var/log/suricata/fast.log 2>/dev/null || echo "Cannot read fast.log"
            elif [[ -f /var/log/suricata/eve.json ]]; then
                tail -5 /var/log/suricata/eve.json 2>/dev/null || echo "Cannot read eve.json"
            else
                echo "No Suricata log files found"
            fi
        else
            echo "nftban not in PATH"
        fi
    } | _support_scrub_stream > "$mod_dir/suricata.txt"
    _support_log OK "Suricata module status"
}

# =============================================================================
# MAIN COMMAND HANDLERS
# =============================================================================

_cmd_support_bundle() {
    local include_network="${1:-false}"
    local email_recipient="${2:-}"

    # v1.241 P1 (owner Q2): private staging -> checked redaction -> atomic publication.
    # No archive of any name is published when any redaction step fails.
    local t0="${EPOCHREALTIME:-$(date +%s.%N)}"
    local _old_umask _had_errexit=0 _old_tmpdir="${TMPDIR-}" _had_tmpdir="${TMPDIR+x}" _old_traps
    _old_umask=$(umask)
    [[ $- == *e* ]] && _had_errexit=1
    _old_traps=$(trap -p INT TERM HUP)
    umask 077
    # Collectors keep going on an individual failure; the ledger, not errexit, decides.
    set +e

    _support_banner
    echo ""

    # Check root (optional - collection works in user mode too)
    _check_root || true

    local timestamp
    timestamp=$(date '+%Y%m%d-%H%M%S')
    local bundle_name="nftban-support-$timestamp"

    _support_bundle_restore() {
        umask "$_old_umask"
        if [[ -n "$_had_tmpdir" ]]; then export TMPDIR="$_old_tmpdir"; else unset TMPDIR; fi
        trap - INT TERM HUP
        [[ -n "$_old_traps" ]] && eval "$_old_traps"
        [[ $_had_errexit -eq 1 ]] && set -e
        unset _SUPPORT_LEDGER _SUPPORT_BUNDLE_DIR _SUPPORT_STAGE
        return 0
    }

    # The output dir must exist: the staging lives INSIDE it (same filesystem, so the
    # final rename is atomic). Nothing is created when it is unusable.
    if [[ ! -d "$SUPPORT_OUTPUT_DIR" || ! -w "$SUPPORT_OUTPUT_DIR" ]]; then
        _support_failed_block "Output directory unusable" "$t0"
        _support_bundle_restore
        return 1
    fi
    _SUPPORT_STAGE=$(mktemp -d "$SUPPORT_OUTPUT_DIR/.${bundle_name}.XXXXXX" 2>/dev/null) || _SUPPORT_STAGE=""
    if [[ -z "$_SUPPORT_STAGE" ]] || ! mkdir -m 0700 -- "$_SUPPORT_STAGE/$bundle_name" "$_SUPPORT_STAGE/.tmp" 2>/dev/null; then
        [[ -n "$_SUPPORT_STAGE" ]] && rm -rf -- "$_SUPPORT_STAGE"
        _support_failed_block "Output directory unusable" "$t0"
        _support_bundle_restore
        return 1
    fi
    # Removes exactly the staging dir (a variable, never a glob). SIGKILL cannot be
    # trapped: the leftover is then a 0700 dot-dir under the output dir.
    trap 'rm -rf -- "$_SUPPORT_STAGE"; exit 130' INT
    trap 'rm -rf -- "$_SUPPORT_STAGE"; exit 143' TERM
    trap 'rm -rf -- "$_SUPPORT_STAGE"; exit 129' HUP
    local bundle_dir="$_SUPPORT_STAGE/$bundle_name"
    _SUPPORT_LEDGER="$_SUPPORT_STAGE/.redaction-failures"
    _SUPPORT_BUNDLE_DIR="$bundle_dir"
    # Lib temp files and every child's mktemp land inside the private staging.
    export TMPDIR="$_SUPPORT_STAGE/.tmp"

    echo "  Collecting diagnostic information..."
    echo ""

    # Always collect these - Core diagnostics
    _collect_version "$bundle_dir"
    _collect_system "$bundle_dir"
    _collect_sysctl "$bundle_dir"
    _collect_install_info "$bundle_dir"
    _collect_binaries "$bundle_dir"
    _collect_distro_config "$bundle_dir"
    _collect_fhs_structure "$bundle_dir"
    _collect_nftables "$bundle_dir"
    _collect_configs "$bundle_dir"
    _collect_whitelist_blacklist "$bundle_dir"
    _collect_geoip "$bundle_dir"
    _collect_logs "$bundle_dir"
    _collect_health "$bundle_dir"
    _collect_status "$bundle_dir"
    _collect_communications "$bundle_dir"
    _collect_daemon_status "$bundle_dir"
    _collect_recent_activity "$bundle_dir"
    _collect_update_info "$bundle_dir"
    _collect_services "$bundle_dir"

    # Extended diagnostics (v1.9.4)
    _collect_mail_status "$bundle_dir"
    _collect_module_status "$bundle_dir"
    _collect_stats_summary "$bundle_dir"
    _collect_disk_usage "$bundle_dir"
    _collect_cron_jobs "$bundle_dir"
    _collect_recent_errors "$bundle_dir"

    # v1.50.1: Deploy safety + operational diagnostics
    _collect_ssh_port "$bundle_dir"
    _collect_firewall_conflicts "$bundle_dir"
    _collect_config_divergence "$bundle_dir"
    _collect_feeds_nft_mismatch "$bundle_dir"
    _collect_panel_detection "$bundle_dir"
    _collect_boot_safety "$bundle_dir"
    _collect_ipc_test "$bundle_dir"
    _collect_postinst_history "$bundle_dir"
    _collect_botguard_status "$bundle_dir"
    _collect_suricata_status "$bundle_dir"

    # Network info (optional, can be sensitive)
    if [[ "$include_network" == "true" ]]; then
        _collect_network "$bundle_dir"
    else
        _support_log SKIP "Network info (use --network to include)"
    fi

    # Create manifest
    {
        echo "NFTBan Support Bundle"
        echo "====================="
        echo ""
        echo "Generated: $(date -Iseconds)"
        echo "Hostname: $(uname -n)"
        echo "NFTBan: v${NFTBAN_VERSION:-unknown}"
        echo "Kernel: $(uname -r)"
        echo "OS: $(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
        echo "Bundle ID: $bundle_name"
        echo ""
        echo "Contents:"
        find "$bundle_dir" -type f | sort | while read -r f; do
            echo "  - ${f#$bundle_dir/}"
        done
        echo ""
        echo "IMPORTANT: Credential values are redacted. IP addresses and host names are kept by design."
        echo "Share this bundle privately only; never attach it to a public issue."
    } > "$bundle_dir/MANIFEST.txt"

    # v1.229.12: incident evidence + manifest, collected LAST so the manifest
    # reflects everything above it.
    _support_collect_incident_evidence "$bundle_dir"
        _support_write_lifecycle_timelines "$bundle_dir"
    # v1.241 P1: backstop sweep over every collected file, then the census.
    _support_redact_tree "$bundle_dir" || true   # a failure is recorded in the ledger
    _support_write_manifest "$bundle_dir"

    local output_file="$SUPPORT_OUTPUT_DIR/${bundle_name}.tar.gz"
    local frc=0
    _support_finalize "$_SUPPORT_STAGE" "$bundle_name" "$SUPPORT_OUTPUT_DIR" "$t0" || frc=$?
    if [[ $frc -ne 0 ]]; then
        # rc 3 = redaction failed, rc 1 = archive not written. Nothing was published and
        # the --email branch is never entered.
        _support_bundle_restore
        return "$frc"
    fi

    local size
    size=$(du -h "$output_file" | cut -f1)

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    _support_log OK "Support bundle created"
    echo ""
    echo "  File: $output_file"
    echo "  Size: $size"
    echo ""

    # Notification email if requested (v1.241 P1, owner Q1: the archive is NOT attached;
    # nftban_mail_send has no attachment support).
    if [[ -n "$email_recipient" ]]; then
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Sending a notification email (the archive is NOT attached)..."
        echo ""

        # Load mail module if available
        local mail_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh"
        if [[ -f "$mail_lib" ]]; then
            # shellcheck source=/dev/null
            source "$mail_lib" 2>/dev/null || true
        fi

        # Prepare email body
        local hostname_val
        hostname_val="$(timeout 2 hostname -f 2>/dev/null || hostname)"
        local email_body gen_ts
        gen_ts="$(date -Iseconds)"
        email_body=$(cat <<EOF
NFTBan Support Bundle

Server: $hostname_val
Bundle: $bundle_name
Size: $size
Generated: $gen_ts

This notification was generated by 'nftban support --email'.

Contents include:
- System and version information
- Configuration files (credential values redacted)
- Health check results
- Module status (DDoS, portscan, geoban, feeds, RBL, login)
- Recent logs and errors
- nftables ruleset
- Service/timer status

The archive is NOT attached to this message.
It stays on $hostname_val at: $output_file
It contains IP addresses and host names by design. Share it privately only.

---
NFTBan v${NFTBAN_VERSION:-unknown}
https://nftban.com
EOF
)
        # Notification only: nftban_mail_send has no attachment support (FEAT-SUPPORT-EMAIL-REAL-ATTACHMENT-DELIVERY).
        if declare -f nftban_mail_send &>/dev/null; then
            if nftban_mail_send "$email_body" "$email_recipient" 2>/dev/null; then
                _support_log OK "Notification sent to $email_recipient. The archive is NOT attached; it stays on this server: $output_file"
            else
                _support_log WARN "Notification email failed. Nothing was sent; the archive stays on this server: $output_file"
                echo ""
                echo "  Copy it privately, for example:"
                echo "    scp $output_file you@your-workstation:"
            fi
        else
            # A1 central-comms: no direct mutt/mail side channel.
            _support_log WARN "Central mail authority unavailable (no direct fallback). Nothing was sent; the archive stays on this server: $output_file"
            echo ""
            echo "  Copy it privately, for example:"
            echo "    scp $output_file you@your-workstation:"
        fi
        echo ""
    fi

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  Sharing this archive:"
    echo "    NFTBan does not upload or attach it. It stays on this server."
    echo "    Copy it privately (for example scp to your own machine) and give it"
    echo "    only to the person handling your support case, through a private channel."
    echo "    Do not attach it to a public issue tracker, forum post or chat: it contains"
    echo "    IP addresses, host names and log lines from this server by design."
    echo ""
    echo "  Next steps:"
    echo "    1. Check the files you plan to share (MANIFEST.txt lists them)"
    echo "    2. Share the archive privately, not as a public attachment (see above)"
    echo "    3. Describe what you expected and what happened"
    echo ""

    _support_bundle_restore
    return 0
}

_cmd_support_quick() {
    # Quick diagnostic output to terminal (no file)
    _support_banner
    echo ""

    echo "=== Version ==="
    if command -v nftban &>/dev/null; then
        nftban version 2>/dev/null || echo "nftban version command failed"
    elif [[ -f "$NFTBAN_GIT_REPO/VERSION" ]]; then
        echo "VERSION file: $(cat "$NFTBAN_GIT_REPO/VERSION")"
    else
        echo "Version unknown"
    fi
    echo ""

    echo "=== System ==="
    uname -a
    echo ""

    echo "=== Health ==="
    if command -v nftban &>/dev/null; then
        nftban health check 2>/dev/null || echo "Health check failed or unavailable"
    else
        echo "nftban not in PATH"
    fi
    echo ""

    echo "=== nftables Status ==="
    if command -v nft &>/dev/null; then
        nft list tables 2>/dev/null || echo "Cannot list tables (permissions?)"
    else
        echo "nft command not found"
    fi
    echo ""

    # v1.241 P1 (N-11): the journal lines go through the shared redactor. On a redaction
    # failure this section prints only the marker, the other sections still print, and
    # the command returns 3.
    local qrc=0
    echo "=== Recent Errors ==="
    if command -v journalctl &>/dev/null; then
        { journalctl -u nftband -p err --since "1 hour ago" --no-pager -n 10 2>/dev/null || echo "No recent errors"; } \
            | _support_scrub_stream || qrc=3
    fi
    echo ""
    return "$qrc"
}

_cmd_support_help() {
    cat << 'EOF'
NFTBan Support - Collect diagnostic information for troubleshooting

USAGE:
  nftban support [OPTIONS]
  nftban support-bundle [OPTIONS]

OPTIONS:
  (none)         Create support bundle tarball
  --quick        Quick diagnostics to terminal (no file)
  --network      Include network info (ip addr, routes, ports)
  --output DIR   Output directory (default: /tmp)
  --email ADDR   Send a notification email to ADDR (the archive is NOT attached)
  --email        Same, to NFTBAN_MAIL_RECIPIENT
  --help         Show this help

OUTPUT:
  Creates: /tmp/nftban-support-YYYYMMDD-HHMMSS.tar.gz

  Bundle contents:
    - version.txt         NFTBan and git version
    - system/             OS, kernel, memory, SELinux/AppArmor
    - install/            Install type (git/rpm/deb), PATH, which
    - binaries/           Binary locations, versions, capabilities
    - distro/             Distro detection, config file status
    - fhs/                Directory structure, permissions, disk space
    - nftables/           Ruleset, tables, sets, counters
    - config/             Config files (secrets redacted)
    - lists/              Whitelist files, blacklist summary
    - geoip/              Database status, age, config
    - logs/               Recent logs (last 24h)
    - health.txt          Health check output
    - status.txt          NFTBan status
    - daemon/             nftband socket/service, connectivity
    - activity/           Recent bans, feed status
    - update/             Update check and backup list
    - services/           Systemd service/timer status
    - network/            Network info (if --network)
    - modules/            Module status (ddos, portscan, geoban, feeds, rbl, login, botscan,
                          botguard, suricata)
    - mail/               Mail system status and configuration
    - stats-summary.txt   Current statistics and top IPs
    - disk-usage.txt      NFTBan directory sizes
    - cron-jobs.txt       Scheduled tasks and timers
    - recent-errors.txt   Recent errors from logs
    - ssh/                SSH port detection (sshd_config, ss, nft set)
    - conflicts/          Ghost tables, CSF, firewalld, iptables-nft backend
    - config-divergence/  .rpmnew/.dpkg-dist + displaced .rpmsave/.rpmorig/.dpkg-old files, placeholder detection
    - feeds-mismatch/     Feed files on disk vs NFT set element counts
    - panel/              Control panel detection (DA, cPanel, Plesk, CSF)
    - boot-safety/        Placeholder scan, nft -c -f validation, include chain
    - ipc/                nftband socket + IPC sync test
    - install-history/    RPM/DEB install and upgrade history
    - MANIFEST.txt        Bundle inventory

SECURITY:
  - Credential values (API keys, tokens, passwords, licence keys) are redacted;
    if redaction fails, no archive is created (exit code 3)
  - IP addresses and host names are kept: share the bundle privately only
  - Network info excluded by default (may reveal infrastructure)
  - The archive is written with mode 0600

EXAMPLES:
  nftban support                       # Create full support bundle
  nftban support --quick               # Quick terminal diagnostics
  nftban support --network             # Include network information
  nftban support --output /home        # Save to different directory
  nftban support --email admin@x.com   # Create bundle and send a notification (no attachment)
  nftban support --email               # Same, to the default recipient

WHEN REPORTING ISSUES:
  1. Run: nftban support
  2. Check the files you plan to share (MANIFEST.txt lists them)
  3. Share the bundle privately:
     - scp /tmp/nftban-support-<timestamp>.tar.gz you@your-workstation:
     - --email sends a notification only; it does not attach the archive
  4. Include with your report:
     - What you expected to happen
     - What actually happened
     - Exact commands run
     - Is the issue persistent or intermittent?

EXIT CODES:
  0   Bundle created (or --quick / --help completed)
  1   Usage error, or the archive could not be written (nothing was written)
  3   Sensitive-data redaction failed: no archive, no email (--quick: the
      affected section shows a marker instead of content)

EOF
}

# =============================================================================
# MAIN ENTRY POINT
# =============================================================================

nftban_cmd_support() {
    local include_network="false"
    local email_recipient=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quick|-q)
                _cmd_support_quick
                return $?
                ;;
            --network|-n)
                include_network="true"
                shift
                ;;
            --output|-o)
                # Must not swallow a following option: `--output --network` previously set
                # the output dir to "--network", dropped the real flag, and died with a
                # misleading tarball error. The --email branch already guards this.
                if [[ -n "${2:-}" && ! "${2:-}" =~ ^- ]]; then
                    SUPPORT_OUTPUT_DIR="$2"
                    shift 2
                else
                    echo "ERROR: --output requires a directory path" >&2
                    return 1
                fi
                ;;
            --email|-e)
                # Check if next arg is an email address or use default
                if [[ -n "${2:-}" && ! "${2:-}" =~ ^- ]]; then
                    email_recipient="$2"
                    shift 2
                else
                    # Use default from config
                    email_recipient="${NFTBAN_MAIL_RECIPIENT:-}"
                    if [[ -z "$email_recipient" ]]; then
                        echo "ERROR: --email requires an address or NFTBAN_MAIL_RECIPIENT must be set" >&2
                        return 1
                    fi
                    shift
                fi
                ;;
            --help|-h|help)
                _cmd_support_help
                return 0
                ;;
            -*)
                echo "ERROR: Unknown option: $1" >&2
                echo "Run 'nftban support --help' for usage" >&2
                return 1
                ;;
            *)
                shift
                ;;
        esac
    done

    _cmd_support_bundle "$include_network" "$email_recipient"
}

# Alias for support-bundle
nftban_cmd_support_bundle() {
    nftban_cmd_support "$@"
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_support
export -f nftban_cmd_support_bundle

# If executed directly, run.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_support "$@"
fi
