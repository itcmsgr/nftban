#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.3.0 - Update Command Methods
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Update methods (RPM, DEB, Git, Local) and GitHub release functions
#
# meta:name="cmd_update_methods"
# meta:type="cli"
# meta:header="Update Command Methods"
# meta:version="1.60.1"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Update methods for RPM, DEB, Git, and Local installs"
# meta:depends="cmd_update.sh,cmd_update_helpers.sh,cmd_update_detection.sh"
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
[[ -n "${_NFTBAN_CLI_UPDATE_METHODS_LOADED:-}" ]] && return 0
_NFTBAN_CLI_UPDATE_METHODS_LOADED=1

# v1.241: nftban_mktemp_dir (see cmd_update_helpers.sh). A no-op when it is already loaded.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

# =============================================================================
# GITHUB RELEASES
# =============================================================================

_get_latest_release() {
    # Get latest release version from GitHub
    # Returns: version string (e.g., "1.3.0")

    local response
    response=$(curl -sLf --connect-timeout "${NFTBAN_TIMEOUT_MEDIUM:-30}" --max-time 60 "$GITHUB_API" 2>/dev/null) || {
        echo "unknown"
        return 1
    }

    # Extract tag_name and remove 'v' prefix
    local latest_version
    if command -v jq &>/dev/null; then
        latest_version=$(echo "$response" | jq -r '.tag_name // empty')
    else
        latest_version=$(echo "$response" | grep -oP '"tag_name":\s*"\K[^"]+')
    fi
    echo "${latest_version}" | sed 's/^v//'
}

_get_package_url() {
    # Get download URL for current distro
    # Args: $1 = version (accepts N.N.N or vN.N.N or N.N.N-suffix or vN.N.N-suffix)
    # Returns: URL

    local version="$1"

    # V121 normalization (Part B — update github [VERSION] ergonomics):
    # Strip optional leading 'v' or 'V' so the operator can pass either
    # `nftban update github 1.120.0` (canonical) OR
    # `nftban update github v1.120.0` (matches the GitHub tag form they see
    # in release pages and runbooks). This closes the discoverability gap
    # surfaced during the lab2 v1.115.0 → v1.120.0 validation where the
    # first attempt with `v1.120.0` was rejected by the v1.115 CLI's strict
    # input validator. Downstream URL construction at line ~80 still uses
    # the canonical `v${version}` prefix when building the GitHub release
    # download URL — the leading v/V is purely an input convenience.
    version="${version#[vV]}"

    # v1.19.28 fix (preserved): validate version format to prevent arbitrary
    # strings in URL. Post-V121 the message also mentions the vN.N.N form
    # operators may have typed.
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9._-]+)?$ ]]; then
        _update_log ERROR "Invalid version format: '$1' (expected: N.N.N or vN.N.N — both accepted)"
        return 1
    fi

    # Use the validated package name function
    local pkg_name
    pkg_name=$(_get_distro_package_name)

    if [[ "$pkg_name" == "unknown" ]]; then
        _update_log ERROR "Cannot determine package for this system"
        _show_system_info
        return 1
    fi

    echo "${GITHUB_RELEASES}/v${version}/${pkg_name}"
}

_download_package() {
    # Download package from GitHub
    # Args: $1 = URL, $2 = output path
    # Returns: 0 on success

    local url="$1"
    local output="$2"

    _update_log INFO "Downloading from GitHub..."
    _update_log INFO "URL: $url"

    if curl -sLf --connect-timeout "${NFTBAN_TIMEOUT_MEDIUM:-30}" --max-time "${NFTBAN_TIMEOUT_HTTP_LONG:-300}" -o "$output" "$url" 2>/dev/null; then
        if [[ -f "$output" ]] && [[ -s "$output" ]]; then
            local size
            size=$(du -h "$output" | cut -f1)
            _update_log OK "Downloaded ($size)"

            # SHA256 verification
            local release_url pkg_filename tmp_dir
            release_url="${url%/*}"
            pkg_filename=$(basename "$url")
            tmp_dir=$(dirname "$output")

            if curl -fsSL --connect-timeout "${NFTBAN_TIMEOUT_MEDIUM:-30}" --max-time 60 "${release_url}/SHA256SUMS" -o "${tmp_dir}/SHA256SUMS" 2>/dev/null; then
                local expected_hash actual_hash
                # C11 fix: anchor grep to exact filename to prevent substring matches (M38)
                expected_hash=$(grep -E "^[0-9a-f]+[[:space:]]+\*?${pkg_filename}$" "${tmp_dir}/SHA256SUMS" | awk '{print $1}')
                actual_hash=$(sha256sum "${output}" | awk '{print $1}')
                if [[ -z "$expected_hash" ]]; then
                    _update_log ERROR "Package not found in SHA256SUMS file - aborting (C11 fix)"
                    rm -f "$output" "${tmp_dir}/SHA256SUMS"
                    return 1
                fi
                if [[ "$expected_hash" != "$actual_hash" ]]; then
                    _update_log ERROR "Package checksum verification FAILED!"
                    rm -f "$output" "${tmp_dir}/SHA256SUMS"
                    return 1
                fi
                _update_log INFO "Package checksum verified: OK (sha256:${actual_hash:0:16}...)"
                rm -f "${tmp_dir}/SHA256SUMS"
            else
                # C11 fix: FAIL instead of silently skipping when SHA256SUMS unavailable
                if [[ "${_NFTBAN_UPDATE_SKIP_CHECKSUM:-0}" -eq 1 ]]; then
                    _update_log WARN "SHA256SUMS not available - skipping (--skip-checksum)"
                else
                    _update_log ERROR "SHA256SUMS not available - refusing to install unverified package"
                    _update_log INFO "To force install without checksum: nftban update --force --skip-checksum"
                    rm -f "$output"
                    return 1
                fi
            fi

            return 0
        fi
    fi

    _update_log ERROR "Download failed"
    return 1
}

# =============================================================================
# FORCED SAME-VERSION REINSTALL (v1.241 row 502)
# =============================================================================
# `nftban update --force` on the installed version ran `apt-get install` / `dnf install`. For the
# same version both do nothing and return 0, so "installed successfully" was printed and the
# package transaction (files, maintainer scripts, installer) never ran. In force mode with the
# same version the package manager is now asked to REINSTALL, and success is claimed only when
# a shipped file was really replaced (a reinstall writes a new inode; same content, same mtime).

# _update_same_version_installed <pkg-file> <deb|rpm>: rc 0 when the file's package is installed
# at exactly the file's version.
_update_same_version_installed() {
    local f="$1" kind="$2" name want have
    if [[ "$kind" == deb ]]; then
        name=$(dpkg-deb -f "$f" Package 2>/dev/null) || return 1
        want=$(dpkg-deb -f "$f" Version 2>/dev/null) || return 1
        have=$(dpkg-query -W -f '${Version}' "$name" 2>/dev/null) || return 1
        # v1.242: not for a package that waits for its configure step (its installer failed). There,
        # apt-get install --reinstall <file> stops with "Internal Error, No file name for ..." and
        # never starts the installer; a plain install finishes the package.
        case "$(dpkg-query -W -f '${db:Status-Abbrev}' "$name" 2>/dev/null)" in i[UFWt]*) return 1 ;; esac
    else
        name=$(rpm -qp --qf '%{NAME}' "$f" 2>/dev/null) || return 1
        want=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$f" 2>/dev/null) || return 1
        have=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$name" 2>/dev/null) || return 1
    fi
    [[ -n "$want" && "$want" == "$have" ]]
}

# Inode of a file every package ships; changes only when the package files are written again.
_UPDATE_REINSTALL_PROBE="${_UPDATE_REINSTALL_PROBE:-/usr/sbin/nftban}"
_update_probe_inode() {
    stat -c '%i' "$_UPDATE_REINSTALL_PROBE" 2>/dev/null || echo "none"
}

# _update_reinstall_happened <inode-before>: rc 0 when the probe file was replaced.
_update_reinstall_happened() {
    local after
    after=$(_update_probe_inode)
    if [[ "$after" == "none" || "$after" == "$1" ]]; then
        _update_log ERROR "The package manager returned success but did NOT reinstall the package (${_UPDATE_REINSTALL_PROBE} was not replaced); nothing was reinstalled"
        return 1
    fi
    return 0
}

# =============================================================================
# UPDATE METHODS
# =============================================================================

# Return codes of the two package methods: 0 = installed; 1 = the package manager ran and failed;
# 3 = refused before any package change; 4 (v1.242) = there was no usable package (latest version,
# download, checksum or package check failed), so the package manager was never started;
# 5 (v1.242) = the package files are installed, but the NFTBan installer in the package step failed.

# _update_failed_installer_exit <package manager output>: prints the exit of the NFTBan installer and
# returns 0 when the package step failed because of it. 0, 1 and 14 are results of a finished run
# (packaging/deb/postinst, RPM post scriptlet).
_update_failed_installer_exit() {
    local n
    n=$(sed -n 's/.*NFTBAN_PACKAGE_INSTALLER_EXIT=\([0-9][0-9]*\).*/\1/p' <<< "$1" | tail -n 1)
    case "$n" in ''|0|1|14) return 1 ;; esac
    printf '%s\n' "$n"
}

# _update_too_many_entries: returns 0, with the reason and the next step, when the package step (RPM) ended
# because the firewall would hold too many entries. A repair without a change ends in the same way.
_update_too_many_entries() {
    local f="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" state why
    state="$(nftban_install_state_field "$f" INSTALL_STATE)" || return 1
    why="$(nftban_install_state_field "$f" FAILURE_REASON)" || return 1
    [[ "$state" == FAILED_REBUILD && "$why" == *"too many entries for one load"* ]] || return 1
    _update_log ERROR "Update did NOT complete: the package files are installed, but the NFTBan installer stopped"
    echo "  Reason: $why"
    local again="dnf reinstall"
    [[ "$(_detect_distro)" != rpm:suse:* ]] || again="zypper install --force"
    _update_log INFO "Next, as root: env NFTBAN_RULESET_MAX_ELEMENTS=<number> $again <the nftban .rpm file>"
    _update_log INFO "With fewer countries or feeds: the same command without the number"
}

_update_via_rpm() {
    # Update using RPM package from GitHub
    # Args: $1 = version (optional, defaults to latest)

    local version="${1:-}"

    # VALIDATION: Ensure this is an RPM-based system
    local sys_pkg
    sys_pkg=$(_detect_system_pkg_manager)
    if [[ "$sys_pkg" != "rpm" ]]; then
        _update_log ERROR "Cannot install RPM package on this system"
        _update_log INFO "System package manager: $sys_pkg"
        _update_log INFO "Use 'nftban update' for auto-detection"
        return 4
    fi

    if [[ -z "$version" ]]; then
        version=$(_get_latest_release)
        if [[ "$version" == "unknown" ]]; then
            _update_log ERROR "Failed to get latest version from GitHub"
            return 4
        fi
    fi

    local url
    url=$(_get_package_url "$version")
    if [[ $? -ne 0 ]] || [[ -z "$url" ]]; then
        return 4
    fi

    local pkg_name tmp_dir tmp_file
    pkg_name=$(_get_distro_package_name)
    # H13 fix: Use mktemp directory instead of predictable /tmp path (symlink attack prevention)
    tmp_dir=$(nftban_mktemp_dir nftban-update)
    tmp_file="${tmp_dir}/${pkg_name}"

    # Download
    if ! _download_package "$url" "$tmp_file"; then
        rm -rf "$tmp_dir"
        return 4
    fi

    # Verify it's a valid RPM
    if ! rpm -qp "$tmp_file" &>/dev/null; then
        _update_log ERROR "Invalid RPM package (corrupted download?)"
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 4
    fi

    # VALIDATION: Check package compatibility with system
    if ! _validate_package_for_system "$tmp_file"; then
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 4
    fi

    # v1.234: preflight the payload for restrictions NFTBan does not own and
    # refuse before the package manager runs; unlock only NFTBan-owned +i.
    if ! _remove_immutable_flags "$tmp_file"; then
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 3    # refused before any package change
    fi

    # Install using dnf/yum to automatically resolve dependencies
    # v1.14.0: Changed from rpm -Uvh to dnf/yum install for dependency resolution
    _update_log INFO "Installing RPM package..."

    # Detect package manager (dnf preferred, fallback to yum, then rpm; zypper on SUSE)
    local pkg_manager=""
    if [[ "$(_detect_distro)" == rpm:suse:* ]] && command -v zypper &>/dev/null; then
        pkg_manager="zypper"
    elif command -v dnf &>/dev/null; then
        pkg_manager="dnf"
    elif command -v yum &>/dev/null; then
        pkg_manager="yum"
    fi

    # v1.241 (row 502): force on the installed version = reinstall, proven by a replaced file.
    local _reinstall=0 _probe_before=""
    if [[ "${_NFTBAN_UPDATE_FORCE:-0}" -eq 1 ]] && _update_same_version_installed "$tmp_file" rpm; then
        _reinstall=1
        _probe_before=$(_update_probe_inode)
        _update_log INFO "Force mode: same version installed; reinstalling the package"
    fi

    if [[ -n "$pkg_manager" ]]; then
        # Use dnf/yum for automatic dependency resolution
        # Note: Use PIPESTATUS[0] to capture the actual package manager exit code
        # instead of relying on pipeline exit status (fixes Fedora false-negative)
        local _pm_verb="install"
        [[ "$_reinstall" -eq 1 ]] && _pm_verb="reinstall"
        local -a _pm_cmd=("$pkg_manager" "$_pm_verb" -y "$tmp_file")
        if [[ "$pkg_manager" == zypper ]]; then
            # The checksum of the file was verified above, as for dnf, which does not ask for a
            # signature of a local file either. An older version is accepted, as dnf does.
            _pm_cmd=(zypper --non-interactive install --allow-unsigned-rpm --oldpackage)
            [[ "$_reinstall" -eq 1 ]] && _pm_cmd+=(--force)
            _pm_cmd+=("$tmp_file")
        fi
        "${_pm_cmd[@]}" 2>&1 | while read -r line; do echo "    $line"; done
        local pkg_exit="${PIPESTATUS[0]}"
        if [[ "$pkg_manager" == zypper ]]; then
            case "$pkg_exit" in
                102|103|106)  # installed; a restart is recommended, or another repository was skipped
                    [[ -z "$version" || "$(rpm -q --qf '%{VERSION}' nftban-core 2>/dev/null)" != "${version#v}" ]] || pkg_exit=0 ;;
                107) _update_log ERROR "The package files are installed, but the NFTBan installer failed; the reason is in the lines above" ;;
            esac
        fi
        if [[ "$pkg_exit" -eq 0 && "$_reinstall" -eq 1 ]] && ! _update_reinstall_happened "$_probe_before"; then
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 1
        fi
        if [[ "$pkg_exit" -eq 0 ]]; then
            _update_log OK "RPM installed successfully"
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 0
        else
            _update_log ERROR "RPM installation failed (exit code: $pkg_exit)"
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 1
        fi
    else
        # Fallback to rpm (no automatic dependency resolution)
        _update_log WARN "dnf/yum not found, using rpm (dependencies may need manual install)"
        rpm -Uvh --force "$tmp_file" 2>&1 | while read -r line; do echo "    $line"; done
        local rpm_exit="${PIPESTATUS[0]}"
        if [[ "$rpm_exit" -eq 0 && "$_reinstall" -eq 1 ]] && ! _update_reinstall_happened "$_probe_before"; then
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 1
        fi
        if [[ "$rpm_exit" -eq 0 ]]; then
            _update_log OK "RPM installed successfully"
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 0
        else
            _update_log ERROR "RPM installation failed (exit code: $rpm_exit)"
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 1
        fi
    fi
}

_update_via_deb() {
    # Update using DEB package from GitHub
    # Args: $1 = version (optional, defaults to latest)

    local version="${1:-}"

    # VALIDATION: Ensure this is a DEB-based system
    local sys_pkg
    sys_pkg=$(_detect_system_pkg_manager)
    if [[ "$sys_pkg" != "deb" ]]; then
        _update_log ERROR "Cannot install DEB package on this system"
        _update_log INFO "System package manager: $sys_pkg"
        _update_log INFO "Use 'nftban update' for auto-detection"
        return 4
    fi

    if [[ -z "$version" ]]; then
        version=$(_get_latest_release)
        if [[ "$version" == "unknown" ]]; then
            _update_log ERROR "Failed to get latest version from GitHub"
            return 4
        fi
    fi

    local url
    url=$(_get_package_url "$version")
    if [[ $? -ne 0 ]] || [[ -z "$url" ]]; then
        return 4
    fi

    local pkg_name tmp_dir tmp_file
    pkg_name=$(_get_distro_package_name)
    # H13 fix: Use mktemp directory instead of predictable /tmp path (symlink attack prevention)
    tmp_dir=$(nftban_mktemp_dir nftban-update)
    tmp_file="${tmp_dir}/${pkg_name}"

    # Download
    if ! _download_package "$url" "$tmp_file"; then
        rm -rf "$tmp_dir"
        return 4
    fi

    # Verify it's a valid DEB
    if ! dpkg-deb --info "$tmp_file" &>/dev/null; then
        _update_log ERROR "Invalid DEB package (corrupted download?)"
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 4
    fi

    # VALIDATION: Check package compatibility with system
    if ! _validate_package_for_system "$tmp_file"; then
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 4
    fi

    # v1.234: preflight the payload for restrictions NFTBan does not own and
    # refuse before the package manager runs; unlock only NFTBan-owned +i
    # (dpkg cannot make its backup link of an immutable file).
    if ! _remove_immutable_flags "$tmp_file"; then
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 3    # refused before any package change
    fi

    # Cleanup old/retired paths from pre-1.8.13 versions
    # Old DEB packages incorrectly installed CLI to /usr/bin instead of /usr/sbin
    if [[ -f "/usr/bin/nftban" ]] && [[ ! -L "/usr/bin/nftban" ]]; then
        rm -f "/usr/bin/nftban"
        _update_log INFO "Removed old CLI from /usr/bin/nftban (migrated to /usr/sbin)"
    fi

    # Force mode: also fix broken dpkg state
    if [[ "$_NFTBAN_UPDATE_FORCE" -eq 1 ]]; then
        _update_log INFO "Force mode: repairing system state before install..."
        _fix_broken_dpkg || {
            _update_log WARN "Could not fully repair dpkg state, attempting install anyway"
        }
    fi

    # Install using apt to automatically resolve dependencies
    # v1.14.0: Changed from dpkg -i to apt install for dependency resolution
    _update_log INFO "Installing DEB package..."
    local apt_result
    export DEBIAN_FRONTEND=noninteractive

    # apt install ./file.deb automatically resolves dependencies
    # v1.242 UPDATE-06: `</dev/null` on every apt-get here. With a terminal as its input, apt puts
    # that terminal in raw mode while dpkg runs; the progress lines we print meanwhile then lose
    # their carriage return and run down the screen as a staircase.
    # v1.241 (BUG-UPDATE-DEB-FORCE-CONFNEW-REPLACES-OPERATOR-EDITED-CONFFILES, owner 2026-12-20
    # "keep the user's file"): --force-confdef --force-confold, never --force-confnew. Measured on
    # Debian 13 (v1.240.0 -> repack with two changed conffiles): confnew replaced an operator-edited
    # conffile (the edit survived only in the archived .dpkg-old, never loaded); confdef+confold keeps
    # the edited file, upgrades unedited ones, never prompts, ends ii; the new default (.dpkg-dist) is
    # quarantined by postinst, as RPM %config(noreplace) does with .rpmnew.
    if [[ "$_NFTBAN_UPDATE_FORCE" -eq 1 ]]; then
        # v1.241 (row 502): on the installed version apt-get install is a no-op ("already the
        # newest version", rc 0); --reinstall re-runs the package transaction.
        local _reinstall=0 _probe_before="" _reinstall_opt=()
        if _update_same_version_installed "$tmp_file" deb; then
            _reinstall=1
            _probe_before=$(_update_probe_inode)
            _reinstall_opt=(--reinstall)
            _update_log INFO "Force mode: same version installed; reinstalling the package"
        else
            _update_log INFO "Force mode: using apt install with --allow-downgrades"
        fi
        apt_result=$(apt-get install -y "${_reinstall_opt[@]}" --allow-downgrades -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$tmp_file" </dev/null 2>&1) && {
            echo "$apt_result" | while IFS= read -r line; do echo "    $line"; done
            if [[ "$_reinstall" -eq 1 ]] && ! _update_reinstall_happened "$_probe_before"; then
                rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
                return 1
            fi
            _update_log OK "DEB installed successfully"
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 0
        }
    else
        apt_result=$(apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$tmp_file" </dev/null 2>&1) && {
            echo "$apt_result" | while IFS= read -r line; do echo "    $line"; done
            _update_log OK "DEB installed successfully"
            rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
            return 0
        }
    fi

    # Installation failed - try to fix broken packages
    echo "$apt_result" | while IFS= read -r line; do echo "    $line"; done
    # v1.242: not when the NFTBan installer itself failed. There is no dependency to fix, and each
    # apt-get call below would run the installer one more time.
    local installer_exit
    if ! installer_exit=$(_update_failed_installer_exit "$apt_result"); then
        _update_log WARN "apt install failed, attempting to fix dependencies..."
        # v1.241: the dependency fix can configure a pending nftban-core too, so it answers a conffile
        # question the same way (keep the edited file), never hanging on a prompt.
        apt_result=$(apt-get --fix-broken install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" </dev/null 2>&1) || true
        echo "$apt_result" | while IFS= read -r line; do echo "    $line"; done
        installer_exit=$(_update_failed_installer_exit "$apt_result") || installer_exit=""
    fi
    if [[ -n "$installer_exit" ]]; then
        _update_log ERROR "The package files are installed, but the NFTBan installer failed (installer exit ${installer_exit})"
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 5
    fi

    # Retry after fixing
    if apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$tmp_file" </dev/null 2>&1; then
        _update_log OK "DEB installed successfully (after dependency fix)"
        rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
        return 0
    fi

    _update_log ERROR "DEB installation failed"
    rm -rf "${tmp_dir:-/tmp/nftban-update-cleanup}"
    return 1
}

_update_via_git() {
    # Update using git pull
    # Args: $1 = branch (optional, defaults to main)

    local branch="${1:-$NFTBAN_GIT_BRANCH}"

    if [[ ! -d "${NFTBAN_GIT_REPO}/.git" ]]; then
        _update_log ERROR "Git repository not found at: $NFTBAN_GIT_REPO"
        _update_log INFO "Set NFTBAN_GIT_REPO in $UPDATE_CONFIG_FILE"
        return 1
    fi

    _update_log INFO "Repository: $NFTBAN_GIT_REPO"
    _update_log INFO "Branch: $branch"

    # Stash local changes
    git -C "$NFTBAN_GIT_REPO" stash --quiet 2>/dev/null || true

    # Fetch and pull
    _update_log INFO "Pulling latest changes..."
    if git -C "$NFTBAN_GIT_REPO" pull origin "$branch" 2>&1 | while read -r line; do echo "    $line"; done; then
        _update_log OK "Git pull successful"
    else
        _update_log ERROR "Git pull failed"
        return 1
    fi

    # v1.235 K9: hand-added forward rules STOP the update before any change (same preflight as
    # the package and the firewall verbs; the installer's rebuild would erase them).
    if ! { declare -F nftban_forward_unmanaged_preflight >/dev/null 2>&1 \
           || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_immutable_owned.sh" 2>/dev/null; }; then
        _update_log ERROR "forward-rule check could not be loaded: update refused before any change"; return 3
    fi
    nftban_forward_unmanaged_preflight "nftban update" || return 3

    # v1.234: refuse on restrictions NFTBan does not own; unlock only owned +i.
    _remove_immutable_flags || return 3    # refused before any change

    # install.sh is non-interactive; it takes only nftban-installer flags
    local install_script="${NFTBAN_GIT_REPO}/install.sh"
    if [[ -f "$install_script" ]]; then
        _update_log INFO "Running installer..."
        if bash "$install_script" 2>&1 | while read -r line; do echo "    $line"; done; then
            _update_log OK "Installation successful"
            return 0
        else
            _update_log ERROR "Installation failed"
            return 1
        fi
    else
        _update_log WARN "No install.sh found, git pull only"
        return 0
    fi
}

_update_via_local() {
    # Update from local path
    # Args: $1 = path to nftban source directory

    local source_path="$1"

    if [[ ! -d "$source_path" ]]; then
        _update_log ERROR "Local path not found: $source_path"
        return 1
    fi

    local install_script="${source_path}/install.sh"
    if [[ ! -f "$install_script" ]]; then
        _update_log ERROR "install.sh not found in: $source_path"
        return 1
    fi

    _update_log INFO "Source: $source_path"

    # v1.235 K9: hand-added forward rules STOP the update before any change (same preflight as
    # the package and the firewall verbs; the installer's rebuild would erase them).
    if ! { declare -F nftban_forward_unmanaged_preflight >/dev/null 2>&1 \
           || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_immutable_owned.sh" 2>/dev/null; }; then
        _update_log ERROR "forward-rule check could not be loaded: update refused before any change"; return 3
    fi
    nftban_forward_unmanaged_preflight "nftban update" || return 3

    # v1.234: refuse on restrictions NFTBan does not own; unlock only owned +i.
    _remove_immutable_flags || return 3    # refused before any change

    _update_log INFO "Running installer..."

    # install.sh is non-interactive; it takes only nftban-installer flags
    if bash "$install_script" 2>&1 | while read -r line; do echo "    $line"; done; then
        _update_log OK "Installation successful"
        return 0
    else
        _update_log ERROR "Installation failed"
        return 1
    fi
}

