#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.3.0 - Update Command Detection Functions
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Install type and distribution detection for updates
#
# meta:name="cmd_update_detection"
# meta:type="cli"
# meta:header="Update Command Detection"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Install type/distro detection for update command"
# meta:depends="cmd_update.sh,cmd_update_helpers.sh"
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
[[ -n "${_NFTBAN_CLI_UPDATE_DETECTION_LOADED:-}" ]] && return 0
_NFTBAN_CLI_UPDATE_DETECTION_LOADED=1

# =============================================================================
# INSTALL TYPE DETECTION
# =============================================================================

# -----------------------------------------------------------------------------
# Read the oldest (first install) entry's "type" field from update-history.json.
# History is prepended newest-first (see internal/installer/history/history.go:81)
# so the FIRST install chronologically is at array index [-1].
#
# Returns the type string ("rpm" / "deb" / "source") or empty if unavailable.
# Test-overrides:
#   NFTBAN_TEST_HISTORY_FILE     - override path to history JSON (for fixtures)
# -----------------------------------------------------------------------------
_read_history_first_type() {
    local f="${NFTBAN_TEST_HISTORY_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-history.json}"
    [[ -r "$f" ]] || { echo ""; return 0; }

    # Prefer jq if available
    if command -v jq &>/dev/null; then
        jq -r '.[-1].type // empty' "$f" 2>/dev/null
        return 0
    fi

    # Bash fallback: walk JSON to find LAST occurrence of "type" field.
    # Newest-first → oldest is the last "type" line.
    local last_type
    last_type=$(grep -oE '"type"[[:space:]]*:[[:space:]]*"[a-zA-Z0-9_-]+"' "$f" 2>/dev/null \
                | tail -1 \
                | sed -E 's/.*"type"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
    echo "$last_type"
}

# -----------------------------------------------------------------------------
# V126 Lane B: Read the MOST-RECENT successful entry's "type" field from
# update-history.json. Skips entries with status != "success" (install_fail,
# verify_fail, etc.). Returns the type string ("rpm" / "deb" / "source") or
# empty if no successful entry exists.
#
# Why: _read_history_first_type returns the OLDEST entry, which catches
# packaging-family migrations (e.g., source→RPM) but treats them as permanent
# "mixed" drift even after a clean migration completes. This helper provides
# the complementary "latest-successful-known-good-state" signal so the
# detector can distinguish "host is cleanly RPM-migrated" from "host has
# genuine source/rpm mix".
#
# Closes part of D-DNS2-MIXED-HISTORY-AUTODETECT-FALSE-BLOCK
# (V126_UPDATE_HISTORY_MIXED_INSTALL_DETECTOR_SCOPE.md §3.1).
#
# Test-overrides:
#   NFTBAN_TEST_HISTORY_FILE     - override path to history JSON (for fixtures)
# -----------------------------------------------------------------------------
_read_history_last_successful_type() {
    local f="${NFTBAN_TEST_HISTORY_FILE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-history.json}"
    [[ -r "$f" ]] || { echo ""; return 0; }

    # Prefer jq if available — pick the type of the first object (newest-first
    # ordering) whose status == "success". Returns empty if no success entry.
    if command -v jq &>/dev/null; then
        jq -r '[.[] | select(.status == "success")][0].type // empty' "$f" 2>/dev/null
        return 0
    fi

    # Bash fallback: scan newest-first; track each line's type, emit the type
    # of the first object whose status field is "success". History entries
    # are flat JSON objects one-per-array-element; awk-style state machine.
    # Use a Python one-liner if available (more robust than awk for JSON);
    # else fall through to a best-effort grep that handles the common shape.
    if command -v python3 &>/dev/null; then
        python3 -c "
import json, sys
try:
    with open('$f') as fh:
        arr = json.load(fh)
    for ent in arr:
        if ent.get('status') == 'success':
            t = ent.get('type', '')
            if t:
                print(t)
            sys.exit(0)
except Exception:
    pass
" 2>/dev/null
        return 0
    fi

    # Last-resort grep fallback: limited but covers the canonical formatter
    # output (one entry per array element with status before type, or vice
    # versa, on adjacent lines within one record). We walk the file once,
    # buffering the type-seen-so-far within the current record (record
    # boundaries are blank-comma-brace transitions) and emit when status
    # == "success" is hit. Imperfect but works for the formatter
    # internal/installer/history/history.go currently uses.
    local current_type="" success_type=""
    while IFS= read -r line; do
        if [[ "$line" =~ \"type\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
            current_type="${BASH_REMATCH[1]}"
        fi
        if [[ "$line" =~ \"status\"[[:space:]]*:[[:space:]]*\"success\" ]]; then
            if [[ -n "$current_type" ]]; then
                success_type="$current_type"
                break
            fi
        fi
        # Reset current_type at object boundaries (closing brace on its own)
        if [[ "$line" =~ ^[[:space:]]*\}[[:space:]]*,?[[:space:]]*$ ]]; then
            current_type=""
        fi
    done < "$f"
    echo "$success_type"
}

# -----------------------------------------------------------------------------
# V126 Lane B: Returns 0 if install_state shows the host as a completed
# wrapper-managed install (INSTALL_STATE=COMMITTED AND AUTHORITY=UPDATE).
# Non-zero otherwise (including unreadable file).
#
# Why: cleanly-migrated source→RPM hosts have install_state COMMITTED +
# AUTHORITY=UPDATE (the migration ran the wrapper installer to a successful
# completion). Genuinely broken hosts (mid-failed install, takeover-only,
# uninitialized) lack this signal. This helper is the third positive-evidence
# requirement for the migration-clean unblock path (alongside current
# package-db ownership + latest-successful history type).
#
# Test-overrides:
#   NFTBAN_TEST_INSTALL_STATE_FILE - override path to install_state (for fixtures)
# -----------------------------------------------------------------------------
_probe_install_state_committed_update_authority() {
    local f="${NFTBAN_TEST_INSTALL_STATE_FILE:-${NFTBAN_LIB_DIR_STATE:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/state}/install_state}"
    [[ -r "$f" ]] || return 1
    local state authority
    state=$(grep -E '^INSTALL_STATE=' "$f" 2>/dev/null | head -1 | cut -d= -f2-)
    authority=$(grep -E '^AUTHORITY='   "$f" 2>/dev/null | head -1 | cut -d= -f2-)
    [[ "$state" == "COMMITTED" && "$authority" == "UPDATE" ]]
}

# -----------------------------------------------------------------------------
# Override-aware probes for test fixtures.
# Real production paths use rpm/dpkg/etc; fixtures inject mocked outputs via
# the NFTBAN_TEST_* env vars without polluting the rpm/dpkg databases.
# -----------------------------------------------------------------------------
_probe_rpm_owns_nftban() {
    # Returns 0 if rpm db reports ownership, non-zero otherwise.
    if [[ -n "${NFTBAN_TEST_RPM_OWNS:-}" ]]; then
        [[ "$NFTBAN_TEST_RPM_OWNS" == "yes" ]] && return 0 || return 1
    fi
    command -v rpm &>/dev/null || return 1
    rpm -q nftban &>/dev/null || rpm -q nftban-core &>/dev/null
}

_probe_dpkg_owns_nftban() {
    # Returns 0 if dpkg db reports ownership (files of the package installed), non-zero otherwise.
    # v1.242: U, F, W and t (unpacked, half-configured, waiting for a trigger) own the files too. A
    # package whose installer failed stays "iF"; with "^ii" only, the host was "mixed" or "unknown"
    # and 'nftban update' refused to run there.
    if [[ -n "${NFTBAN_TEST_DPKG_OWNS:-}" ]]; then
        [[ "$NFTBAN_TEST_DPKG_OWNS" == "yes" ]] && return 0 || return 1
    fi
    command -v dpkg &>/dev/null || return 1
    local pkg
    for pkg in nftban nftban-core; do
        case $'\n'"$(dpkg -l "$pkg" 2>/dev/null)" in *$'\n'i[iUFWt]*) return 0 ;; esac
    done
    return 1
}

_probe_git_repo_present() {
    if [[ -n "${NFTBAN_TEST_GIT_REPO_PRESENT:-}" ]]; then
        [[ "$NFTBAN_TEST_GIT_REPO_PRESENT" == "yes" ]] && return 0 || return 1
    fi
    [[ -d "${NFTBAN_GIT_REPO:-}/.git" ]]
}

# -----------------------------------------------------------------------------
# v1.135 D-UPDATE-MIXED-DRIFT: "clean and complete" on-disk package-ownership
# probes.
#
# These are STRONGER than _probe_rpm_owns_nftban / _probe_dpkg_owns_nftban
# (which only query the package NAME). They confirm that every core nftban
# binary actually present on disk is still owned by the package database. A
# source `make install` over a package install (a genuine mix) leaves at least
# one core binary unowned, so these probes return non-zero on a real mix while
# returning 0 on a cleanly package-managed host — even one whose update-history
# is stale source-era (the dns2 shape, where no nftban-updater update ran after
# the migration so the last SUCCESS history entry is still "source").
#
# Default probe set: both Go daemon binaries under ${NFTBAN_LIB_DIR}/bin.
# Override for tests via NFTBAN_OWNERSHIP_PROBE_BINS (space/newline-separated).
# -----------------------------------------------------------------------------
_nftban_ownership_probe_bins() {
    if [[ -n "${NFTBAN_OWNERSHIP_PROBE_BINS:-}" ]]; then
        printf '%s\n' ${NFTBAN_OWNERSHIP_PROBE_BINS}
        return 0
    fi
    local libdir="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"
    printf '%s\n' "${libdir}/bin/nftban-core" "${libdir}/bin/nftband"
}

_probe_rpm_owns_all_binaries() {
    # Returns 0 only if rpm cleanly owns EVERY core nftban binary on disk.
    if [[ -n "${NFTBAN_TEST_RPM_OWNS_BINARIES:-}" ]]; then
        [[ "$NFTBAN_TEST_RPM_OWNS_BINARIES" == "yes" ]] && return 0 || return 1
    fi
    command -v rpm &>/dev/null || return 1
    local b had=0
    while IFS= read -r b; do
        [[ -n "$b" ]] || continue
        had=1
        [[ -e "$b" ]] || return 1             # binary missing → not complete
        rpm -qf "$b" &>/dev/null || return 1  # unowned by any rpm → not clean
    done < <(_nftban_ownership_probe_bins)
    [[ "$had" -eq 1 ]]
}

_probe_dpkg_owns_all_binaries() {
    # Returns 0 only if dpkg cleanly owns EVERY core nftban binary on disk.
    if [[ -n "${NFTBAN_TEST_DPKG_OWNS_BINARIES:-}" ]]; then
        [[ "$NFTBAN_TEST_DPKG_OWNS_BINARIES" == "yes" ]] && return 0 || return 1
    fi
    command -v dpkg &>/dev/null || return 1
    local b had=0
    while IFS= read -r b; do
        [[ -n "$b" ]] || continue
        had=1
        [[ -e "$b" ]] || return 1               # binary missing → not complete
        dpkg -S "$b" &>/dev/null || return 1    # unowned by any deb → not clean
    done < <(_nftban_ownership_probe_bins)
    [[ "$had" -eq 1 ]]
}

_detect_install_type() {
    # Detect how NFTBan was installed.
    # Returns one of: rpm, deb, source, mixed, unknown
    #
    # V108 Item 6 (dns2-derived): adds history.json probe + mixed/source classes.
    # V126 Lane B (D-DNS2-MIXED-HISTORY-AUTODETECT-FALSE-BLOCK): adds the
    # migration-clean positive-evidence path so cleanly source→RPM (or DEB)
    # migrated hosts no longer classify as "mixed" permanently. The v1.108
    # strict-detection reads the OLDEST history entry; if that's non-rpm and
    # rpm-db owns the package, the host is flagged "mixed". v1.126 extends:
    # check the MOST-RECENT successful history type AND install_state
    # COMMITTED+AUTHORITY=UPDATE — if both confirm the current family, the
    # host is treated as cleanly migrated to that family rather than mixed.
    # All existing v1.125 refusals are preserved (any missing positive
    # signal falls back to "mixed").
    #
    # Probe order (deterministic, first-match):
    #   1. RPM db ownership (with drift check vs history "rpm";
    #      v1.126 migration-clean unblock when last-successful=rpm AND
    #      install_state=COMMITTED+AUTHORITY=UPDATE)
    #   2. DEB db ownership (symmetric to RPM)
    #   3. History first-entry "type":"source"          → source
    #   4. History first-entry "type":"rpm" no rpm db   → mixed
    #   5. History first-entry "type":"deb" no dpkg db  → mixed
    #   6. ${NFTBAN_GIT_REPO}/.git directory present    → source
    #   7. Fallthrough                                  → unknown
    # Legacy callers that handle "git" as a class can treat "source" identically.

    local history_type
    history_type=$(_read_history_first_type)

    # 1. RPM db check
    if _probe_rpm_owns_nftban; then
        # Drift check: rpm db says yes but history says non-rpm
        if [[ -n "$history_type" && "$history_type" != "rpm" ]]; then
            # V126: migration-clean unblock — was this host cleanly migrated
            # to RPM? Both signals must confirm:
            #   a) latest SUCCESS history entry is "rpm"
            #   b) install_state shows COMMITTED + AUTHORITY=UPDATE
            local last_successful_type
            last_successful_type=$(_read_history_last_successful_type)
            if [[ "$last_successful_type" == "rpm" ]] && \
               _probe_install_state_committed_update_authority; then
                echo "rpm"
                return 0
            fi
            # v1.135 D-UPDATE-MIXED-DRIFT: clean & complete on-disk ownership.
            # If rpm cleanly owns every core binary, the host IS an rpm install
            # regardless of stale source-era history (dns2 case: migrated but no
            # nftban-updater update ran post-migration). Partial/incomplete
            # ownership falls through to "mixed" — no unsafe bypass.
            if _probe_rpm_owns_all_binaries; then
                echo "rpm"
                return 0
            fi
            echo "mixed"
            return 0
        fi
        echo "rpm"
        return 0
    fi

    # 2. DEB db check
    if _probe_dpkg_owns_nftban; then
        # Drift check: dpkg db says yes but history says non-deb
        if [[ -n "$history_type" && "$history_type" != "deb" ]]; then
            # V126: migration-clean unblock (symmetric to RPM branch above)
            local last_successful_type
            last_successful_type=$(_read_history_last_successful_type)
            if [[ "$last_successful_type" == "deb" ]] && \
               _probe_install_state_committed_update_authority; then
                echo "deb"
                return 0
            fi
            # v1.135 D-UPDATE-MIXED-DRIFT: clean & complete on-disk ownership
            # (symmetric to the rpm branch above).
            if _probe_dpkg_owns_all_binaries; then
                echo "deb"
                return 0
            fi
            echo "mixed"
            return 0
        fi
        echo "deb"
        return 0
    fi

    # 3. History first-entry "source" — the dns2 case
    if [[ "$history_type" == "source" ]]; then
        echo "source"
        return 0
    fi

    # 4. History "rpm" but no rpm-db → drifted (rpm package removed but history retained)
    if [[ "$history_type" == "rpm" ]]; then
        echo "mixed"
        return 0
    fi

    # 5. History "deb" but no dpkg-db → drifted
    if [[ "$history_type" == "deb" ]]; then
        echo "mixed"
        return 0
    fi

    # 6. Git source checkout (legacy "git" class) — return canonical "source"
    if _probe_git_repo_present; then
        echo "source"
        return 0
    fi

    # 7. Fallthrough
    echo "unknown"
    return 0
}

# -----------------------------------------------------------------------------
# Gate-framework classifier: maps install_type → exit code for direct
# package-manager update paths.
#
# Args:
#   $1 - target package family ("rpm" or "deb")
#
# Exit codes (per V108_ITEM6_SOURCE_INSTALL_DETECTION_SCOPE.md §6.3):
#   0   PROCEED (host method matches target family)
#   10  NOT_APPLICABLE_SOURCE_INSTALL
#   11  NOT_APPLICABLE_UNKNOWN_INSTALL_METHOD
#   12  PRECONDITION_MISMATCH_PACKAGER_FAMILY (rpm host + deb target etc.)
#   13  PRECONDITION_MISMATCH_REQUIRES_OPERATOR (mixed)
# -----------------------------------------------------------------------------
_classify_for_pkg_mgr_update() {
    local target_family="${1:-}"
    if [[ -z "$target_family" ]]; then
        return 11
    fi

    local install_type
    install_type=$(_detect_install_type)

    case "$install_type" in
        rpm)
            [[ "$target_family" == "rpm" ]] && return 0 || return 12
            ;;
        deb)
            [[ "$target_family" == "deb" ]] && return 0 || return 12
            ;;
        source)
            return 10
            ;;
        mixed)
            return 13
            ;;
        unknown|*)
            return 11
            ;;
    esac
}

_detect_system_pkg_manager() {
    # Detect what package manager the SYSTEM uses (not what's installed)
    # This is critical for validation - prevents .deb on RPM systems
    # Returns: rpm, deb, unknown

    # Check for RPM-based systems
    if [[ -f /etc/redhat-release ]] || [[ -f /etc/centos-release ]] || \
       [[ -f /etc/fedora-release ]] || [[ -f /etc/rocky-release ]] || \
       [[ -f /etc/almalinux-release ]] || [[ -f /etc/products.d/baseproduct ]]; then
        echo "rpm"
        return 0
    fi

    # Check for DEB-based systems
    if [[ -f /etc/debian_version ]]; then
        echo "deb"
        return 0
    fi

    # Fallback: check available package managers
    if command -v dnf &>/dev/null || command -v yum &>/dev/null || command -v zypper &>/dev/null; then
        echo "rpm"
        return 0
    fi

    if command -v apt-get &>/dev/null || command -v apt &>/dev/null; then
        echo "deb"
        return 0
    fi

    echo "unknown"
    return 0
}

_detect_distro() {
    # Detect Linux distribution for package selection
    # Returns structured info: family:distro:version
    # Examples: rpm:el:9, deb:debian:12, deb:ubuntu:22.04

    local family distro version

    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release || true

        case "${ID:-}" in
            rhel|centos|rocky|almalinux|ol)
                family="rpm"
                distro="el"
                version="${VERSION_ID%%.*}"
                ;;
            fedora)
                family="rpm"
                distro="fedora"
                version="${VERSION_ID}"
                ;;
            opensuse-leap|sles)
                # v1.243: one package for openSUSE Leap and SUSE Linux Enterprise Server
                family="rpm"
                distro="suse"
                version="${VERSION_ID%%.*}"
                ;;
            debian)
                family="deb"
                distro="debian"
                version="${VERSION_ID%%.*}"
                ;;
            ubuntu)
                family="deb"
                distro="ubuntu"
                version="${VERSION_ID}"
                ;;
            *)
                # Try ID_LIKE for derivatives
                case "${ID_LIKE:-}" in
                    *rhel*|*centos*|*fedora*)
                        family="rpm"
                        distro="el"
                        version="9"  # Safe default
                        ;;
                    *debian*)
                        family="deb"
                        distro="debian"
                        version="12"  # Safe default
                        ;;
                    *ubuntu*)
                        family="deb"
                        distro="ubuntu"
                        version="22.04"  # Safe LTS default
                        ;;
                    *)
                        family="unknown"
                        distro="unknown"
                        version="0"
                        ;;
                esac
                ;;
        esac
    else
        family="unknown"
        distro="unknown"
        version="0"
    fi

    echo "${family}:${distro}:${version}"
}

# v1.241 UX-01: the distribution packages a release publishes. Must equal the *.rpm/*.deb
# names in .github/workflows/release.yml ASSETS_TO_REPLACE (the publish step);
# enforced in CI by tests/update_published_packages_parity_v1241_test.sh.
_nftban_published_packages() {
    printf '%s\n' \
        "nftban-el9-x86_64.rpm" \
        "nftban-el10-x86_64.rpm" \
        "nftban-suse16-x86_64.rpm" \
        "nftban-ubuntu22.04-amd64.deb" \
        "nftban-ubuntu24.04-amd64.deb" \
        "nftban-ubuntu26.04-amd64.deb" \
        "nftban-debian12-amd64.deb" \
        "nftban-debian13-amd64.deb"
}

# Usage: _nftban_package_published <package-file-name>; rc 0 when a release publishes it.
_nftban_package_published() {
    local p
    while IFS= read -r p; do
        [[ "$p" == "$1" ]] && return 0
    done < <(_nftban_published_packages)
    return 1
}

# Usage: _nftban_published_targets <deb-prefix: debian|ubuntu> -> "debian12, debian13"
_nftban_published_targets() {
    local p out=""
    while IFS= read -r p; do
        [[ "$p" == "nftban-$1"*-amd64.deb ]] || continue
        p="${p#nftban-}"; p="${p%-amd64.deb}"
        out+="${out:+, }$p"
    done < <(_nftban_published_packages)
    printf '%s' "$out"
}

_get_distro_package_name() {
    # Get the package filename for this distro
    # Returns: package name like "nftban-el9-x86_64.rpm" or "nftban-debian12-amd64.deb"

    local distro_info
    distro_info=$(_detect_distro)

    local family distro version
    IFS=':' read -r family distro version <<< "$distro_info"

    case "$family" in
        rpm)
            # RPM naming: nftban-el9-x86_64.rpm, nftban-el10-x86_64.rpm
            case "$distro" in
                el)
                    echo "nftban-el${version}-x86_64.rpm"
                    ;;
                fedora)
                    # Fedora 39+ is offered the el10 package; not tested on Fedora
                    if [[ "$version" -ge 39 ]]; then
                        echo "nftban-el10-x86_64.rpm"
                    else
                        echo "nftban-el9-x86_64.rpm"
                    fi
                    ;;
                suse)
                    echo "nftban-suse${version}-x86_64.rpm"
                    ;;
                *)
                    echo "nftban-el9-x86_64.rpm"  # Safe fallback
                    ;;
            esac
            ;;
        deb)
            # DEB naming: nftban-debian12-amd64.deb, nftban-ubuntu22.04-amd64.deb
            case "$distro" in
                debian)
                    echo "nftban-debian${version}-amd64.deb"
                    ;;
                ubuntu)
                    echo "nftban-ubuntu${version}-amd64.deb"
                    ;;
                *)
                    echo "nftban-debian12-amd64.deb"  # Safe fallback
                    ;;
            esac
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

_validate_package_for_system() {
    # Validate that a package file is compatible with this system
    # Args: $1 = package file path
    # Returns: 0 if compatible, 1 if not (with error message)

    local pkg_file="$1"
    local sys_pkg_manager
    sys_pkg_manager=$(_detect_system_pkg_manager)

    # Check file extension matches system
    if [[ "$pkg_file" == *.rpm ]]; then
        if [[ "$sys_pkg_manager" != "rpm" ]]; then
            _update_log ERROR "Cannot install RPM package on non-RPM system"
            _update_log INFO "This system uses: $sys_pkg_manager"
            return 1
        fi
    elif [[ "$pkg_file" == *.deb ]]; then
        if [[ "$sys_pkg_manager" != "deb" ]]; then
            _update_log ERROR "Cannot install DEB package on non-DEB system"
            _update_log INFO "This system uses: $sys_pkg_manager"
            return 1
        fi
    fi

    # Validate RPM package details
    if [[ "$pkg_file" == *.rpm ]] && [[ -f "$pkg_file" ]]; then
        local distro_info
        distro_info=$(_detect_distro)
        local family distro version
        IFS=':' read -r family distro version <<< "$distro_info"

        # Extract target OS from package name (e.g., nftban-el10-x86_64.rpm -> el10)
        local pkg_target
        pkg_target=$(basename "$pkg_file" | grep -oP '(el|suse)\d+' || echo "")

        # v1.243: an EL package does not install on SUSE, and a SUSE package not on EL.
        if [[ -n "$pkg_target" && "${pkg_target%%[0-9]*}" != "$distro" && ( "$pkg_target" == suse* || "$distro" == "suse" ) ]]; then
            _update_log ERROR "This package was built for another distribution: $pkg_target"
            _update_log INFO "Expected package: $(_get_distro_package_name)"
            return 1
        fi

        if [[ -n "$pkg_target" ]]; then
            local pkg_version="${pkg_target##*[a-z]}" os_word="EL"
            [[ "$pkg_target" == suse* ]] && os_word="SUSE "
            local sys_version="$version"

            # Version mismatch detection (both directions)
            if [[ "$pkg_version" != "$sys_version" ]]; then
                local expected_pkg
                expected_pkg=$(_get_distro_package_name)
                if [[ "$pkg_version" -gt "$sys_version" ]]; then
                    _update_log ERROR "Package incompatibility detected"
                    _update_log ERROR "Package built for: ${os_word}${pkg_version}"
                    _update_log ERROR "System version: ${os_word}${sys_version}"
                    _update_log INFO "Packages built for newer OS may have library incompatibilities"
                    _update_log INFO "Use: nftban update github  (auto-selects correct package)"
                    _update_log INFO "Expected package: $expected_pkg"
                    return 1
                else
                    _update_log WARN "Package version mismatch detected"
                    _update_log WARN "Package built for: ${os_word}${pkg_version}"
                    _update_log WARN "System version: ${os_word}${sys_version}"
                    _update_log INFO "Expected package: $expected_pkg"
                    _update_log INFO "Use: nftban update github  (auto-selects correct package)"
                fi
            fi
        fi
    fi

    # Validate DEB package details
    if [[ "$pkg_file" == *.deb ]] && [[ -f "$pkg_file" ]]; then
        local distro_info
        distro_info=$(_detect_distro)
        local family distro version
        IFS=':' read -r family distro version <<< "$distro_info"

        # Extract target from package name
        local pkg_name
        pkg_name=$(basename "$pkg_file")

        # Check Debian version mismatch
        if [[ "$pkg_name" == *debian* ]]; then
            local pkg_deb_ver
            pkg_deb_ver=$(echo "$pkg_name" | grep -oP 'debian\K\d+' || echo "")

            if [[ -n "$pkg_deb_ver" ]] && [[ "$distro" == "debian" ]]; then
                if [[ "$pkg_deb_ver" != "$version" ]]; then
                    local expected_pkg
                    expected_pkg=$(_get_distro_package_name)
                    if [[ "$pkg_deb_ver" -gt "$version" ]]; then
                        _update_log ERROR "Package incompatibility detected"
                        _update_log ERROR "Package built for: Debian ${pkg_deb_ver}"
                        _update_log ERROR "System version: Debian ${version}"
                    else
                        _update_log ERROR "Wrong distro package detected"
                        _update_log ERROR "Package built for: Debian ${pkg_deb_ver}"
                        _update_log ERROR "System version: Debian ${version}"
                    fi
                    _update_log INFO "Expected package: $expected_pkg"
                    _update_log INFO "Use: nftban update github  (auto-selects correct package)"
                    return 1
                fi
            fi

            # Debian package on Ubuntu - may work but warn
            if [[ "$distro" == "ubuntu" ]]; then
                _update_log WARN "Installing Debian package on Ubuntu"
                _update_log INFO "Consider using Ubuntu-specific package"
            fi
        fi

        # Check Ubuntu version mismatch
        if [[ "$pkg_name" == *ubuntu* ]]; then
            local pkg_ubuntu_ver
            pkg_ubuntu_ver=$(echo "$pkg_name" | grep -oP 'ubuntu\K[0-9.]+' || echo "")

            if [[ -n "$pkg_ubuntu_ver" ]] && [[ "$distro" == "ubuntu" ]]; then
                # Compare major versions (22.04 -> 22, 24.04 -> 24)
                local pkg_major="${pkg_ubuntu_ver%%.*}"
                local sys_major="${version%%.*}"

                if [[ "$pkg_major" != "$sys_major" ]]; then
                    local expected_pkg
                    expected_pkg=$(_get_distro_package_name)
                    if [[ "$pkg_major" -gt "$sys_major" ]]; then
                        _update_log ERROR "Package incompatibility detected"
                        _update_log ERROR "Package built for: Ubuntu ${pkg_ubuntu_ver}"
                        _update_log ERROR "System version: Ubuntu ${version}"
                        _update_log INFO "Expected package: $expected_pkg"
                        return 1
                    else
                        _update_log ERROR "Wrong distro package detected"
                        _update_log ERROR "Package built for: Ubuntu ${pkg_ubuntu_ver}"
                        _update_log ERROR "System version: Ubuntu ${version}"
                        _update_log INFO "Expected package: $expected_pkg"
                        _update_log INFO "Use: nftban update github  (auto-selects correct package)"
                        return 1
                    fi
                fi
            fi

            # Ubuntu package on Debian - usually won't work
            if [[ "$distro" == "debian" ]]; then
                _update_log ERROR "Cannot install Ubuntu package on Debian"
                _update_log INFO "Use Debian-specific package instead"
                return 1
            fi
        fi
    fi

    return 0
}

_show_system_info() {
    # Display system information for debugging
    local distro_info sys_pkg
    distro_info=$(_detect_distro)
    sys_pkg=$(_detect_system_pkg_manager)

    local family distro version
    IFS=':' read -r family distro version <<< "$distro_info"

    echo ""
    echo "  System Info:"
    echo "    Package Manager: $sys_pkg"
    echo "    Distribution:    $distro $version"
    echo "    Family:          $family"

    local expected_pkg
    expected_pkg=$(_get_distro_package_name)
    echo "    Expected Pkg:    $expected_pkg"
    echo ""
}

_get_current_version() {
    # Get currently installed version
    local install_type
    install_type=$(_detect_install_type)

    case "$install_type" in
        rpm)
            # Try both package names
            # Note: rpm -q writes "package X is not installed" to stdout, not stderr,
            # so we must capture and filter the output to avoid corrupted version strings
            local ver
            ver=$(rpm -q --qf '%{VERSION}' nftban-core 2>/dev/null | grep -v 'not installed' | head -1)
            if [[ -z "$ver" ]]; then
                ver=$(rpm -q --qf '%{VERSION}' nftban 2>/dev/null | grep -v 'not installed' | head -1)
            fi
            echo "${ver:-unknown}"
            ;;
        deb)
            # Try both package names
            local ver
            ver=$(dpkg-query -W -f='${Version}' nftban 2>/dev/null | cut -d'-' -f1)
            if [[ -z "$ver" ]] || [[ "$ver" == "unknown" ]]; then
                ver=$(dpkg-query -W -f='${Version}' nftban-core 2>/dev/null | cut -d'-' -f1)
            fi
            echo "${ver:-unknown}"
            ;;
        git)
            if [[ -f "${NFTBAN_GIT_REPO}/VERSION" ]]; then
                cat "${NFTBAN_GIT_REPO}/VERSION"
            else
                git -C "$NFTBAN_GIT_REPO" describe --tags 2>/dev/null | sed 's/^v//' || echo "unknown"
            fi
            ;;
        *)
            # Try reading from installed version file
            if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION" ]]; then
                cat "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION"
            else
                echo "unknown"
            fi
            ;;
    esac
}

