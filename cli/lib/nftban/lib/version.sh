#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="version" meta:type="lib" meta:version="1.39.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Centralized version management for all NFTBan components"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"

set -Eeuo pipefail

# =============================================================================
# GUARD: Prevent double-loading
# =============================================================================

[[ -n "${NFTBAN_VERSION_LOADED:-}" ]] && return 0

# =============================================================================
# VERSION CONSTANTS
# =============================================================================

# Read version from VERSION file (single source of truth)
_nftban_read_version() {
    # Initialize to empty so `set -u` at line-39 [[ -f "$version_file" ]]
    # does not crash when none of the lookup paths match (which would otherwise
    # break every CLI subcommand — version.sh is sourced by all of them).
    local version_file=""
    # Try multiple possible locations (package path first, then source tree)
    for path in \
        "/usr/lib/nftban/VERSION" \
        "${BASH_SOURCE[0]%/*}/../../../../../VERSION" \
        "${NFTBAN_ROOT:-}/VERSION" \
        "$PWD/VERSION"; do
        if [[ -f "$path" ]]; then
            version_file="$path"
            break
        fi
    done

    if [[ -n "$version_file" && -f "$version_file" ]]; then
        cat "$version_file" | tr -d '[:space:]'
    else
        echo "unknown"  # Fallback if VERSION file not found
    fi
}

# Main NFTBan version (read from VERSION file)
NFTBAN_VERSION=$(_nftban_read_version)
readonly NFTBAN_VERSION

# Parse version components (safely handle non-standard formats)
# Use subshell to avoid IFS contamination from strict.sh
if [[ "$NFTBAN_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    NFTBAN_VERSION_MAJOR="${BASH_REMATCH[1]}"
    NFTBAN_VERSION_MINOR="${BASH_REMATCH[2]}"
    NFTBAN_VERSION_PATCH="${BASH_REMATCH[3]}"
else
    # Fallback for non-standard versions (e.g., "unknown", "dev")
    NFTBAN_VERSION_MAJOR="0"
    NFTBAN_VERSION_MINOR="0"
    NFTBAN_VERSION_PATCH="0"
fi
readonly NFTBAN_VERSION_MAJOR
readonly NFTBAN_VERSION_MINOR
readonly NFTBAN_VERSION_PATCH

# Version details
readonly NFTBAN_VERSION_NAME="Linux Firewall & IPS for nftables"

# Release date resolved from a per-release VERSION_DATE artifact — NEVER a frozen
# compile-time constant (the old hardcoded March-2026 date went stale on every
# release). Resolution order (mirrors _nftban_read_version's paths):
#   1. packaged /usr/lib/nftban/VERSION_DATE (authoritative on installed hosts)
#   2. source-tree VERSION_DATE (running from a checkout)
#   3. explicit "unknown" fallback — ONLY when neither exists or the artifact is
#      not a strict ISO YYYY-MM-DD date.
_nftban_read_version_date() {
    local date_file="" path d
    for path in \
        "/usr/lib/nftban/VERSION_DATE" \
        "${BASH_SOURCE[0]%/*}/../../../../../VERSION_DATE" \
        "${NFTBAN_ROOT:-}/VERSION_DATE" \
        "$PWD/VERSION_DATE"; do
        if [[ -f "$path" ]]; then
            date_file="$path"
            break
        fi
    done
    if [[ -n "$date_file" && -f "$date_file" ]]; then
        d=$(tr -d '[:space:]' < "$date_file" 2>/dev/null)
        # strict ISO date only; anything else falls through to the fallback
        if [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
            printf '%s' "$d"
            return 0
        fi
    fi
    printf 'unknown'
}
NFTBAN_VERSION_DATE="$(_nftban_read_version_date)"
readonly NFTBAN_VERSION_DATE

# v1.151 BUG-VERSION-BUILD-DATE-RUNTIME: "Build Date" must reflect the PACKAGE
# build, not the current clock. The old `$(date)` here made `nftban version`
# print the run-second on every invocation (useless for support / CVE-patch
# tracking). Resolution order — NEVER the current clock:
#   1. a build-written stamp file (forward-compat; future packaging may write it)
#   2. the package manager's recorded BUILD time (rpm) — real on RPM hosts
#   3. "" (empty) — no authoritative build metadata. The caller OMITS the
#      "Build Date" field entirely rather than printing "unknown" (v1.220.x:
#      honest omission under reproducible-build, per the release-date lane).
_nftban_resolve_build_date() {
    local _stamp="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/.build_date" _d _t
    if [[ -r "$_stamp" ]]; then
        _d=$(head -n1 "$_stamp" 2>/dev/null | tr -d '\r')
        [[ -n "$_d" ]] && { printf '%s' "$_d"; return 0; }
    fi
    if command -v rpm >/dev/null 2>&1; then
        _t=$(rpm -q --qf '%{BUILDTIME}' nftban-core 2>/dev/null) || _t=""
        if [[ "$_t" =~ ^[0-9]+$ ]]; then
            _d=$(date -u -d "@${_t}" '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null) || _d=""
            [[ -n "$_d" ]] && { printf '%s' "$_d"; return 0; }
        fi
    fi
    printf ''
}
# v1.240 BUG-VERSION-BUILD-DATE-RPM-QUERY-DENIED-UNDER-NNP-INITRC: resolved only when shown
# (nftban version), never at source time. Every script that sources this file used to run
# `rpm -q` — under a NoNewPrivileges unit SELinux denies that transition (one AVC per run).
# A caller-set NFTBAN_BUILD_DATE is kept as given.
nftban_build_date() {
    if [[ -n "${NFTBAN_BUILD_DATE:-}" ]]; then
        printf '%s' "$NFTBAN_BUILD_DATE"
    else
        _nftban_resolve_build_date
    fi
}

# v1.241 row 1318 (UX-VERSION-NO-BUILD-COMMIT-LATEST-NOT-CHECKED): the build commit, the
# component consistency and the Latest verdict come from what is already there, resolved only
# when shown (nftban version), never at source time:
#   - commit/source: the provenance every Go binary embeds and prints with --version,
#     "<component> v<ver> (git <40-hex>, build <date>, source <src>)" (pkg/version Line; the
#     format packaging/lib/provenance.sh reads). No stamp file.
#   - Latest: the cache `nftban update check --cache` writes ({"timestamp","latest","reason",
#     "available",...}). The reader used to look for "latest_version", a key that writer never
#     wrote, so Latest said "not checked yet" next to a real Last-checked time.
# An unreadable or uninjected value is named as such, never an empty field.

# Prints the --version line of one NFTBan binary; empty when it is absent or does not answer.
_nftban_bin_version_line() {
    local bin="$1" out=""
    [[ -x "$bin" ]] || return 0
    out=$(timeout 5 "$bin" --version 2>/dev/null) || out=""
    printf '%s' "${out%%$'\n'*}"
}

# Sets NFTBAN_PROV_* for the binaries (nftban-core = commit anchor, nftband) and the CLI.
#   NFTBAN_PROV_COMMIT        full 40-hex commit of nftban-core, or "unknown"
#   NFTBAN_PROV_COMMIT_SHOWN  "<12 hex> (source <src>)" or "unknown (<why>)"
#   NFTBAN_PROV_SOURCE        build source kind, or "unknown"
#   NFTBAN_PROV_CORE_VER / NFTBAN_PROV_DAEMON_VER   version each binary reports, or "unreadable"
#   NFTBAN_PROV_CONSISTENCY   consistent | MISMATCH | UNKNOWN
#   NFTBAN_PROV_CONSISTENCY_DETAIL  the reason for MISMATCH/UNKNOWN (empty when consistent)
nftban_version_provenance() {
    local bindir="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin"
    local core_bin="${NFTBAN_CORE_BIN:-$bindir/nftban-core}" daemon_bin="${NFTBAN_DAEMON_BIN:-$bindir/nftband}"
    local core_line daemon_line re_ver='^[^ ]+ v([^ ]+) \(git ([^,]*), build [^,]*, source ([^)]*)\)'
    local d_commit=""
    core_line=$(_nftban_bin_version_line "$core_bin")
    daemon_line=$(_nftban_bin_version_line "$daemon_bin")

    NFTBAN_PROV_COMMIT="unknown"; NFTBAN_PROV_SOURCE="unknown"
    NFTBAN_PROV_CORE_VER="unreadable"; NFTBAN_PROV_DAEMON_VER="unreadable"
    local -a m=()
    if [[ "$core_line" =~ $re_ver ]]; then
        m=("${BASH_REMATCH[@]}")   # the next =~ replaces BASH_REMATCH
        NFTBAN_PROV_CORE_VER="${m[1]}"
        if [[ "${m[2]}" =~ ^[0-9a-f]{40}$ ]]; then
            NFTBAN_PROV_COMMIT="${m[2]}"
            NFTBAN_PROV_SOURCE="${m[3]}"
            NFTBAN_PROV_COMMIT_SHOWN="${NFTBAN_PROV_COMMIT:0:12} (source ${NFTBAN_PROV_SOURCE})"
        else
            NFTBAN_PROV_COMMIT_SHOWN="unknown (uninjected build)"
        fi
    elif [[ -z "$core_line" ]]; then
        NFTBAN_PROV_COMMIT_SHOWN="unknown (nftban-core did not answer --version: $core_bin)"
    else
        NFTBAN_PROV_COMMIT_SHOWN="unknown (unrecognised nftban-core --version output)"
    fi
    if [[ "$daemon_line" =~ $re_ver ]]; then
        NFTBAN_PROV_DAEMON_VER="${BASH_REMATCH[1]}"
        d_commit="${BASH_REMATCH[2]}"
    fi

    local -a diff=() unk=()
    [[ "$NFTBAN_PROV_CORE_VER" == "unreadable" ]] && unk+=("nftban-core version unreadable")
    [[ "$NFTBAN_PROV_DAEMON_VER" == "unreadable" ]] && unk+=("nftband version unreadable")
    [[ "$NFTBAN_PROV_CORE_VER" != "unreadable" && "$NFTBAN_PROV_CORE_VER" != "$NFTBAN_VERSION" ]] \
        && diff+=("nftban-core ${NFTBAN_PROV_CORE_VER}")
    [[ "$NFTBAN_PROV_DAEMON_VER" != "unreadable" && "$NFTBAN_PROV_DAEMON_VER" != "$NFTBAN_VERSION" ]] \
        && diff+=("nftband ${NFTBAN_PROV_DAEMON_VER}")
    # The two binaries come from one build: a different embedded commit is a mixed install.
    [[ "$NFTBAN_PROV_COMMIT" != "unknown" && "$d_commit" =~ ^[0-9a-f]{40}$ && "$d_commit" != "$NFTBAN_PROV_COMMIT" ]] \
        && diff+=("nftband commit ${d_commit:0:12} != nftban-core ${NFTBAN_PROV_COMMIT:0:12}")
    local x
    if (( ${#diff[@]} > 0 )); then
        NFTBAN_PROV_CONSISTENCY="MISMATCH"
        NFTBAN_PROV_CONSISTENCY_DETAIL="CLI ${NFTBAN_VERSION}"
        for x in "${diff[@]}" "${unk[@]}"; do NFTBAN_PROV_CONSISTENCY_DETAIL+="; $x"; done
    elif (( ${#unk[@]} > 0 )); then
        NFTBAN_PROV_CONSISTENCY="UNKNOWN"
        NFTBAN_PROV_CONSISTENCY_DETAIL="${unk[0]}"
        for x in "${unk[@]:1}"; do NFTBAN_PROV_CONSISTENCY_DETAIL+="; $x"; done
    else
        NFTBAN_PROV_CONSISTENCY="consistent"
        NFTBAN_PROV_CONSISTENCY_DETAIL=""
    fi
    return 0
}

# Sets NFTBAN_UPD_LATEST ("v<ver>" or the fallback text), NFTBAN_UPD_VERDICT, NFTBAN_UPD_CHECKED,
# NFTBAN_UPD_AGE and NFTBAN_UPD_FAILED_ATTEMPT from the update-check cache.
# v1.242 FLEET-13: a cached release older than the installed version is never given as "latest".
nftban_version_update_verdict() {
    local cache="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/update_available.json" c="" latest="" ts="" reason="" avail=""
    NFTBAN_UPD_LATEST="not checked yet"
    NFTBAN_UPD_VERDICT="not checked yet"
    NFTBAN_UPD_CHECKED="never (run: nftban update check --cache)"
    NFTBAN_UPD_AGE=""; NFTBAN_UPD_FAILED_ATTEMPT=""
    [[ -f "$cache" ]] || return 0
    c=$(cat -- "$cache" 2>/dev/null) || c=""
    [[ "$c" =~ \"latest\":[[:space:]]*\"([^\"]*)\" ]] && latest="${BASH_REMATCH[1]}"
    # Legacy key, kept readable: caches written by older tooling or fixtures.
    [[ -z "$latest" && "$c" =~ \"latest_version\":[[:space:]]*\"([^\"]*)\" ]] && latest="${BASH_REMATCH[1]}"
    [[ "$c" =~ \"timestamp\":[[:space:]]*\"([^\"]*)\" ]] && ts="${BASH_REMATCH[1]}"
    [[ "$c" =~ \"reason\":[[:space:]]*\"([^\"]*)\" ]] && reason="${BASH_REMATCH[1]}"
    [[ "$c" =~ \"(available|update_available)\":[[:space:]]*(true|false) ]] && avail="${BASH_REMATCH[2]}"
    if [[ -z "$ts" ]]; then
        local m
        m=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
        [[ "$m" =~ ^[0-9]+$ && "$m" -gt 0 ]] && ts=$(date -u -d "@${m}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "")
    fi
    NFTBAN_UPD_CHECKED="${ts:-unknown}"
    [[ "$c" =~ \"failed_attempt\":[[:space:]]*\"([^\"]*)\" ]] && NFTBAN_UPD_FAILED_ATTEMPT="${BASH_REMATCH[1]}"
    local then_s="" age_s=0
    [[ -n "$ts" ]] && then_s=$(date -u -d "$ts" +%s 2>/dev/null || echo "")
    NFTBAN_UPD_AGE="age unknown"
    if [[ "$then_s" =~ ^[0-9]+$ ]]; then
        age_s=$(( $(date -u +%s) - then_s ))
        if   (( age_s < 0 ));      then :
        elif (( age_s < 3600 ));   then NFTBAN_UPD_AGE="$(( age_s / 60 )) minute(s) ago"
        elif (( age_s < 172800 )); then NFTBAN_UPD_AGE="$(( age_s / 3600 )) hour(s) ago"
        else NFTBAN_UPD_AGE="$(( age_s / 86400 )) day(s) ago"; fi
    fi
    latest="${latest#v}"
    if [[ "$latest" != "unknown" && ! "$latest" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
        # A cache exists, but it holds no version: not a failed check, and never printed as a version.
        NFTBAN_UPD_LATEST="unknown"
        NFTBAN_UPD_VERDICT="update cache unreadable; run: nftban update check --cache"
    elif [[ "$latest" == "unknown" ]]; then
        NFTBAN_UPD_LATEST="unknown"
        NFTBAN_UPD_VERDICT="check failed${reason:+: ${reason}}"
    elif [[ "$latest" == "${NFTBAN_VERSION#v}" ]]; then
        NFTBAN_UPD_LATEST="v${latest}"
        NFTBAN_UPD_VERDICT="up to date"
    elif [[ "${NFTBAN_VERSION#v}" =~ ^[0-9]+(\.[0-9]+)+ \
        && "$(printf '%s\n%s\n' "$latest" "${NFTBAN_VERSION#v}" | LC_ALL=C sort -V | tail -n 1)" != "$latest" ]]; then
        NFTBAN_UPD_LATEST="unknown"
        NFTBAN_UPD_VERDICT="the last check found v${latest}, older than the installed version; run: nftban update check --cache"
    elif [[ "$avail" == "true" ]]; then
        NFTBAN_UPD_LATEST="v${latest}"
        NFTBAN_UPD_VERDICT="update available${reason:+: ${reason}}"
    else
        NFTBAN_UPD_LATEST="v${latest}"
        NFTBAN_UPD_VERDICT="differs from installed${reason:+: ${reason}}"
    fi
    return 0
}

# Component versions (kept in sync with main version)
# V127 UX-1 item 1.3: GUI/API component slots are NOT shipped in v1.127+ —
# they were advertised in prior output but never resolved to real binaries.
# Removed to prevent operator-inventory queries returning ghost components.
# (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.3)
readonly NFTBAN_CLI_VERSION="$NFTBAN_VERSION"
readonly NFTBAN_CORE_VERSION="$NFTBAN_VERSION"

# Compatibility
readonly NFTBAN_MIN_BASH_VERSION="4.0"
readonly NFTBAN_MIN_NFT_VERSION="0.9.3"

# Export all version variables (required for subshells/child processes)
export NFTBAN_VERSION NFTBAN_VERSION_MAJOR NFTBAN_VERSION_MINOR NFTBAN_VERSION_PATCH
export NFTBAN_VERSION_NAME NFTBAN_VERSION_DATE
export NFTBAN_CLI_VERSION NFTBAN_CORE_VERSION
export NFTBAN_MIN_BASH_VERSION NFTBAN_MIN_NFT_VERSION

# =============================================================================
# VERSION INFORMATION FUNCTIONS
# =============================================================================

nftban_version_full() {
    # Get full version string
    # Returns: "NFTBan v0.6.5 (Strict Mode) - 2025-11-24"
    echo "NFTBan v${NFTBAN_VERSION} (${NFTBAN_VERSION_NAME}) - ${NFTBAN_VERSION_DATE}"
}

nftban_version_short() {
    # Get short version string
    # Returns: "0.6.5"
    echo "$NFTBAN_VERSION"
}

nftban_version_numeric() {
    # Get numeric version for comparison
    # Returns: 605 (for 0.6.5)
    echo "$((NFTBAN_VERSION_MAJOR * 10000 + NFTBAN_VERSION_MINOR * 100 + NFTBAN_VERSION_PATCH))"
}

nftban_version_check() {
    # Check if a version requirement is met
    # Args: $1 = required version (e.g., "0.6.0")
    # Returns: 0 if current version >= required, 1 otherwise

    local required="$1"
    local required_major required_minor required_patch

    IFS='.' read -r required_major required_minor required_patch <<< "$required"

    local required_numeric=$((required_major * 10000 + required_minor * 100 + required_patch))
    local current_numeric
    current_numeric=$(nftban_version_numeric)

    [[ $current_numeric -ge $required_numeric ]]
}

nftban_version_info() {
    # Print detailed version information
    # V127 UX-1 item 1.3: GUI/API rows removed (ghost components — see header note above NFTBAN_CLI_VERSION).
    # V127 UX-1 item 1.4: Adds Update Status block (Installed / Latest / Last checked) so the operator
    # gets upgrade-eligibility status without running `nftban update check` separately.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 items 1.3 + 1.4)

    # Update-check cache (written by `nftban update check --cache`) and the binaries' embedded
    # provenance (v1.241 row 1318). Without a cache: Latest "not checked yet", Last checked "never".
    nftban_version_update_verdict
    nftban_version_provenance
    local _latest="$NFTBAN_UPD_LATEST" _last_checked="$NFTBAN_UPD_CHECKED"
    [[ "$NFTBAN_UPD_LATEST" != "not checked yet" ]] && _latest="${NFTBAN_UPD_LATEST} (${NFTBAN_UPD_VERDICT}, checked ${NFTBAN_UPD_CHECKED})"
    [[ -n "${NFTBAN_UPD_AGE:-}" ]] && _last_checked+=" (${NFTBAN_UPD_AGE}; source: cache of nftban update check)"
    [[ -n "${NFTBAN_UPD_FAILED_ATTEMPT:-}" ]] && _last_checked+="; a later check at ${NFTBAN_UPD_FAILED_ATTEMPT} failed"

    # v1.141 PR-B (E-NO-BANNER): split decorative ━━━ frame + heading from
    # data lines so `nftban version 2>/dev/null | grep ^Version` works when
    # NFTBAN_NO_BANNER=1 / --no-banner / --json is set.
    if [[ "${NFTBAN_NO_BANNER:-0}" != "1" ]]; then
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "NFTBan Version Information"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
    fi
    cat <<EOF
Version:        ${NFTBAN_VERSION}
Name:           ${NFTBAN_VERSION_NAME}
Release Date:   ${NFTBAN_VERSION_DATE}
EOF
    # Build Date: render ONLY when authoritative build metadata exists; omit the
    # field entirely otherwise (no "unknown", no invented timestamp).
    local _build_date
    _build_date=$(nftban_build_date)
    [[ -n "${_build_date}" ]] && printf 'Build Date:     %s\n' "${_build_date}"
    printf 'Build commit:   %s\n' "${NFTBAN_PROV_COMMIT_SHOWN}"
    cat <<EOF

Components:     ${NFTBAN_PROV_CONSISTENCY}${NFTBAN_PROV_CONSISTENCY_DETAIL:+ (${NFTBAN_PROV_CONSISTENCY_DETAIL})}
  CLI:          ${NFTBAN_CLI_VERSION}
  nftban-core:  ${NFTBAN_PROV_CORE_VER}
  nftband:      ${NFTBAN_PROV_DAEMON_VER}

Update Status:
  Installed:    v${NFTBAN_VERSION}
  Latest:       ${_latest}
  Last checked: ${_last_checked}

Requirements:
  Bash:         >= ${NFTBAN_MIN_BASH_VERSION}
  nftables:     >= ${NFTBAN_MIN_NFT_VERSION}
EOF
    # v1.141 PR-B (E-NO-BANNER): suppress trailing decorative frame too.
    if [[ "${NFTBAN_NO_BANNER:-0}" != "1" ]]; then
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    fi
}

# =============================================================================
# COMPATIBILITY CHECK
# =============================================================================

nftban_version_check_requirements() {
    # Check if system meets minimum requirements
    # Returns: 0 if all requirements met, 1 otherwise

    local status=0

    # Check bash version
    if [[ "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}" < "$NFTBAN_MIN_BASH_VERSION" ]]; then
        echo "ERROR: Bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]} is too old. Need >= $NFTBAN_MIN_BASH_VERSION" >&2
        status=1
    fi

    # Check nftables version (if nft is available)
    if command -v nft &>/dev/null; then
        local nft_version
        nft_version=$(nft --version 2>&1 | grep -oP 'v\K[0-9]+\.[0-9]+\.[0-9]+' | head -1)

        if [[ -n "$nft_version" ]]; then
            # Simple version comparison (works for most cases)
            if [[ "$nft_version" < "$NFTBAN_MIN_NFT_VERSION" ]]; then
                echo "WARNING: nftables $nft_version may be too old. Recommend >= $NFTBAN_MIN_NFT_VERSION" >&2
            fi
        fi
    fi

    return $status
}

# =============================================================================
# EXPORT FUNCTIONS
# =============================================================================

export -f nftban_version_full
export -f nftban_version_short
export -f nftban_version_numeric
export -f nftban_version_check
export -f nftban_version_info
export -f nftban_build_date _nftban_resolve_build_date   # v1.242: nftban_version_info calls them in a child shell too
export -f _nftban_bin_version_line nftban_version_provenance nftban_version_update_verdict
export -f nftban_version_check_requirements

# =============================================================================
# MARK AS LOADED
# =============================================================================

readonly NFTBAN_VERSION_LOADED=1
export NFTBAN_VERSION_LOADED

# =============================================================================
# MODULE LOADED SUCCESSFULLY
# =============================================================================

# Silent - no output on load
true
