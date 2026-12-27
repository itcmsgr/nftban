#!/usr/bin/env bash
# shellcheck disable=SC1090  # Dynamic paths, cannot follow
# =============================================================================
# NFTBan v1.3.0 - Update Command (Multi-Source Support)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Automated updates supporting RPM, DEB, Git, and Local installs
#
# meta:name="cmd_update"
# meta:type="cli"
# meta:header="Update Command"
# meta:version="1.71.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Automated updates with auto-detection of install type (loader)"
# meta:inventory.files="/etc/nftban/update.conf"
# meta:inventory.binaries="curl"
# meta:inventory.env_vars="NFTBAN_UPDATE_SOURCE"
# meta:inventory.config_files="/etc/nftban/update.conf"
# meta:inventory.systemd_units="nftban-update-check.timer,nftban-update-apply.timer"
# meta:inventory.network="github.com"
# meta:inventory.privileges="root"
#
# meta:created_date="2026-01-16"
# meta:updated_date="2026-02-04"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

# Prevent double-loading
[[ -n "${NFTBAN_CLI_UPDATE_LOADED:-}" ]] && return 0
readonly NFTBAN_CLI_UPDATE_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================

# Exported for submodules (cmd_update_helpers.sh, cmd_update_methods.sh)
export UPDATE_CONFIG_FILE="${NFTBAN_CONFIG_DIR:-/etc/nftban}/update.conf"
export UPDATE_LOG_FILE="${NFTBAN_LOG_DIR:-/var/log/nftban}/update.log"
export UPDATE_BACKUP_DIR="${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-backups"
export GITHUB_REPO="itcmsgr/nftban"
export GITHUB_API="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
export GITHUB_RELEASES="https://github.com/${GITHUB_REPO}/releases/download"

# Defaults (can be overridden by update.conf)
NFTBAN_UPDATE_SOURCE="${NFTBAN_UPDATE_SOURCE:-auto}"
NFTBAN_GIT_REPO="${NFTBAN_GIT_REPO:-/opt/nftban}"
NFTBAN_GIT_BRANCH="${NFTBAN_GIT_BRANCH:-main}"
NFTBAN_UPDATE_BACKUP_COUNT="${NFTBAN_UPDATE_BACKUP_COUNT:-3}"

# Lock file for preventing concurrent updates. v1.241 FS-RUN-ROOT: in the root-only
# /run/nftban-writers (2710 root:nftban, tmpfiles), not in /run/nftban, which the nftban service
# account owns (it could replace the name with a symlink that `exec 9>` follows and truncates, or
# hold a flock on a readable copy). NFTBAN_WRITERS_DIR redirects it to a sandbox in tests.
readonly UPDATE_LOCK_FILE="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/update.lock"
# The pre-v1.241 path. Never opened, created, flocked or removed by this code: only used to
# recognise a still-running pre-v1.241 updater during the upgrade window (_update_legacy_holder).
readonly UPDATE_LEGACY_LOCK_FILE="${NFTBAN_RUN_DIR:-/run/nftban}/update.lock"

# _update_legacy_holder — print the PID of a live ROOT process (other than this one) that holds
# the pre-v1.241 update lock open, i.e. a pre-v1.241 `nftban update` still running during the
# upgrade window, which locks only the old path. Evidence about a process, not trust in the
# path: the service account can create or replace the old name, but it cannot make a root
# process hold it open. DECISION-PENDING (owner): this refusal is the proposed upgrade-window
# rule (design v2.3 (b)). Test seam: NFTBAN_PROC_DIR.
_update_legacy_holder() {
    local proc="${NFTBAN_PROC_DIR:-/proc}" p pid fd
    for p in "$proc"/[0-9]*; do
        pid="${p##*/}"
        [[ "$pid" == "$$" || "$pid" == "${BASHPID:-$$}" ]] && continue
        [[ "$(stat -c '%u' -- "$p" 2>/dev/null)" == "${NFTBAN_UPDATE_HOLDER_UID:-0}" ]] || continue
        for fd in "$p"/fd/*; do
            if [[ "$(readlink -- "$fd" 2>/dev/null)" == "$UPDATE_LEGACY_LOCK_FILE" ]]; then
                printf '%s\n' "$pid"; return 0
            fi
        done
    done
    return 1
}

# Internal flags (exported for submodules)
export _NFTBAN_UPDATE_FORCE=0
export _NFTBAN_UPDATE_SKIP_CHECKSUM=0

# =============================================================================
# MODULE LOADER
# =============================================================================
# Update command functions are split into separate files for maintainability:
#
# cmd_update_helpers.sh    - Logging, dpkg repair, immutable flags, config
# cmd_update_detection.sh  - Install type/distro detection, version queries
# cmd_update_methods.sh    - Update via rpm/deb/git/local, GitHub functions
# cmd_update_backup.sh     - Backup creation, rollback, backup listing
# =============================================================================

# Determine CLI directory
_UPDATE_CLI_DIR="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/cli"

# Load all update command modules
_update_modules=(
    "cmd_update_helpers.sh"
    "cmd_update_detection.sh"
    "cmd_update_methods.sh"
    "cmd_update_backup.sh"
)

for _module in "${_update_modules[@]}"; do
    _module_path="${_UPDATE_CLI_DIR}/${_module}"
    if [[ -f "$_module_path" ]]; then
        source "$_module_path" || {
            echo "ERROR: Failed to load update module: $_module" >&2
            return 1
        }
    else
        echo "WARNING: Update module not found: $_module_path" >&2
    fi
done

# Cleanup temporary variables
unset _UPDATE_CLI_DIR _update_modules _module _module_path

# v1.230.0 P0-D2: the install-transaction truth authority (the positive
# assertion `state == COMMITTED`, its classifier and its operator block) lives in
# core/nftban_output.sh. On the real CLI path it is ALREADY loaded: cli/sbin/nftban
# sources core/nftban_output.sh unconditionally — and hard-exits when it is absent —
# BEFORE dispatching to any cli/cmd_*.sh (cli/sbin/nftban:1188-1195). This soft load
# covers direct-source contexts (tests, tooling) so there is never a SECOND COPY of
# the predicate to drift. If it still cannot be resolved, _update_finalize_verdict
# fails CLOSED to INDETERMINATE — it never falls back to the success arm.
if ! declare -F nftban_install_state_classify >/dev/null 2>&1; then
    if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_output.sh" 2>/dev/null || true
    fi
fi

# =============================================================================
# HELPERS
# =============================================================================

_update_detect_ssh_port() {
    # v1.145 PR-B: return the full SSH-port UNION (ListenAddress-aware,
    # multi-port), ONE PER LINE, via the shared Go detector — replaces the
    # scalar state-file/sshd_config `head -1` chain. Callers iterate every
    # detected port through the dual-surface durability check so a multi-port
    # or ListenAddress host can't have one of its listeners silently unchecked.
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_port_detect.sh" 2>/dev/null || true
    if declare -f nftban_detect_ssh_ports >/dev/null 2>&1; then
        local _u
        _u=$(nftban_detect_ssh_ports 2>/dev/null || true)
        if [[ -n "$_u" ]]; then
            printf '%s\n' "$_u"
            return 0
        fi
    fi
    echo 22
}

# =============================================================================
# MAIN COMMANDS
# =============================================================================

_cmd_update_status() {
    # Show current installation status
    local install_type current_version
    install_type=$(_detect_install_type)
    current_version=$(_get_current_version)

    # Get detailed distro info
    local distro_info sys_pkg
    distro_info=$(_detect_distro)
    sys_pkg=$(_detect_system_pkg_manager)

    local family distro version
    IFS=':' read -r family distro version <<< "$distro_info"

    local expected_pkg
    expected_pkg=$(_get_distro_package_name)

    # JSON output mode (v1.19.13)
    if [[ "${NFTBAN_JSON:-}" == "true" ]]; then
        local pkg_info=""
        case "$install_type" in
            rpm) pkg_info=$(rpm -q nftban-core 2>&1 | grep -v 'is not installed' || rpm -q nftban 2>&1 | grep -v 'is not installed' || echo 'not installed') ;;
            deb) pkg_info=$(dpkg-query -W -f='${Package} ${Version}' nftban-core 2>/dev/null || dpkg-query -W -f='${Package} ${Version}' nftban 2>/dev/null || echo 'not installed') ;;
            git) pkg_info="$NFTBAN_GIT_REPO@$NFTBAN_GIT_BRANCH" ;;
            *) pkg_info="unknown" ;;
        esac
        cat <<EOF
{"install_type":"$install_type","current_version":"$current_version","package_manager":"$sys_pkg","distribution":"$distro","distribution_version":"$version","package_family":"$family","expected_package":"$expected_pkg","package_info":"$pkg_info"}
EOF
        return 0
    fi

    # Human-readable output

    echo "  ┌─────────────────────────────────────────────────────────┐"
    echo "  │ SYSTEM INFORMATION                                      │"
    echo "  ├─────────────────────────────────────────────────────────┤"
    printf "  │ Package Manager:  %-38s │\n" "$sys_pkg"
    printf "  │ Distribution:     %-38s │\n" "${distro} ${version}"
    printf "  │ Package Family:   %-38s │\n" "$family"
    printf "  │ Expected Package: %-38s │\n" "$expected_pkg"
    echo "  └─────────────────────────────────────────────────────────┘"
    # v1.241 UX-01: say so when no release publishes the package this host would need.
    if [[ "$expected_pkg" != "unknown" ]] && ! _nftban_package_published "$expected_pkg"; then
        echo "  ⚠️  $expected_pkg is NOT published: NFTBan ships no package for ${distro} ${version}."
        local _pub; _pub=$(_nftban_published_packages)
        echo "     Published: ${_pub//$'\n'/ }"
    fi
    echo ""

    echo "  ┌─────────────────────────────────────────────────────────┐"
    echo "  │ NFTBAN INSTALLATION                                     │"
    echo "  ├─────────────────────────────────────────────────────────┤"
    printf "  │ Install Type:     %-38s │\n" "$install_type"
    printf "  │ Current Version:  %-38s │\n" "v$current_version"

    case "$install_type" in
        rpm)
            local rpm_pkg
            rpm_pkg=$(rpm -q nftban-core 2>&1 | grep -v 'is not installed' || rpm -q nftban 2>&1 | grep -v 'is not installed' || echo 'not installed')
            printf "  │ RPM Package:      %-38s │\n" "$rpm_pkg"
            ;;
        deb)
            local deb_pkg
            deb_pkg=$(dpkg-query -W -f='${Package} ${Version}' nftban-core 2>/dev/null || dpkg-query -W -f='${Package} ${Version}' nftban 2>/dev/null || echo 'not installed')
            printf "  │ DEB Package:      %-38s │\n" "$deb_pkg"
            ;;
        git)
            printf "  │ Repository:       %-38s │\n" "$NFTBAN_GIT_REPO"
            printf "  │ Branch:           %-38s │\n" "$NFTBAN_GIT_BRANCH"
            local git_commit
            git_commit=$(git -C "$NFTBAN_GIT_REPO" rev-parse --short HEAD 2>/dev/null || echo 'unknown')
            printf "  │ Commit:           %-38s │\n" "$git_commit"
            ;;
        *)
            printf "  │ Note:             %-38s │\n" "Unknown install method"
            ;;
    esac

    echo "  └─────────────────────────────────────────────────────────┘"
    echo ""

    # Show compatibility notes
    echo "  Package Compatibility:"
    case "$family" in
        rpm)
            echo "    • el9 packages work on: RHEL 9, Rocky 9, Alma 9, CentOS Stream 9"
            echo "    • el10 packages work on: RHEL 10, Rocky 10, Alma 10, CentOS Stream 10 (Fedora: not tested)"
            echo "    • Installing el10 on el9 will FAIL (glibc incompatibility)"
            ;;
        deb)
            # v1.241 UX-01: from the published-package list (debian11 / ubuntu20.04 were
            # listed here but are not published).
            echo "    • Debian packages: $(_nftban_published_targets debian)"
            echo "    • Ubuntu packages: $(_nftban_published_targets ubuntu)"
            echo "    • Debian packages MAY work on Ubuntu (with warnings)"
            echo "    • Ubuntu packages will NOT work on Debian"
            ;;
    esac
    echo ""
}

# _update_version_newer <a> <b>: rc 0 when version a is newer than b.
_update_version_newer() {
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | LC_ALL=C sort -V | tail -n 1)" == "$1" ]]
}

_cmd_update_check() {
    # Check for available updates
    # Supports: --cache flag to write /var/cache/nftban/update_available.json

    _load_config

    local write_cache=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cache) write_cache=1; shift ;;
            --json|-j) export NFTBAN_JSON="true"; shift ;;
            *) shift ;;
        esac
    done

    local install_type current_version latest_version
    install_type=$(_detect_install_type)
    current_version=$(_get_current_version)
    latest_version=$(_get_latest_release)

    # v1.242 FLEET-13: only a NEWER release is an available update (was: any different version).
    local update_available="false"
    [[ "$latest_version" != "unknown" ]] && _update_version_newer "$latest_version" "$current_version" \
        && update_available="true"

    # Determine channel eligibility
    local channel="${NFTBAN_UPDATE_CHANNEL:-stable}"
    local eligible="false"
    local reason="blocked_check_failed"

    if [[ "$latest_version" == "unknown" ]]; then
        reason="blocked_check_failed"
    elif [[ "$current_version" == "$latest_version" ]]; then
        reason="blocked_same_version"
    elif [[ "$update_available" != "true" ]]; then
        reason="blocked_not_newer"
    else
        local cur_major cur_minor lat_major lat_minor
        IFS='.' read -r cur_major cur_minor _ <<< "$current_version"
        IFS='.' read -r lat_major lat_minor _ <<< "$latest_version"

        if [[ "$channel" == "latest" ]]; then
            eligible="true"
            reason="eligible_any"
        elif [[ "$channel" == "stable" ]]; then
            if [[ "$cur_major" != "$lat_major" ]]; then
                reason="blocked_major_on_stable"
            elif [[ "$cur_minor" != "$lat_minor" ]]; then
                reason="blocked_minor_on_stable"
            else
                eligible="true"
                reason="eligible_patch"
            fi
        fi
    fi

    # Write cache if requested (atomic write)
    if [[ $write_cache -eq 1 ]]; then
        local cache_dir="${NFTBAN_CACHE_DIR:-/var/cache/nftban}"
        local cache_file="${cache_dir}/update_available.json"
        mkdir -p "$cache_dir" 2>/dev/null || true
        local _ts
        _ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
        local _tmp
        _tmp=$(mktemp "${cache_file}.XXXXXX") || {
            _update_log ERROR "Failed to create temp file for cache"
            return 1
        }
        # v1.242 FLEET-13: a failed check keeps the last good value and its time; the attempt is
        # recorded beside it. Nothing is eligible until a check succeeds again.
        local _c_latest="$latest_version" _c_ts="$_ts" _c_avail="$update_available" _c_extra="" _old=""
        if [[ "$latest_version" == "unknown" && -r "$cache_file" ]]; then
            _old=$(<"$cache_file") || _old=""
            if [[ "$_old" =~ \"latest\":\"([0-9]+(\.[0-9]+)+)\" ]]; then
                _c_latest="${BASH_REMATCH[1]}"
                if [[ "$_old" =~ \"timestamp\":\"([0-9TZ:-]+)\" ]]; then _c_ts="${BASH_REMATCH[1]}"; fi
                _c_avail="false"
                _update_version_newer "$_c_latest" "$current_version" && _c_avail="true"
                _c_extra=",\"failed_attempt\":\"${_ts}\""
            fi
        fi
        printf '{"timestamp":"%s","current":"%s","latest":"%s","available":%s,"channel":"%s","eligible":%s,"reason":"%s"%s}\n' \
            "$_c_ts" "$current_version" "$_c_latest" "$_c_avail" "$channel" "$eligible" "$reason" "$_c_extra" > "$_tmp"
        # The preflight reads the age from the file time: it must be the age of the value.
        [[ -n "$_c_extra" ]] && { touch -d "$_c_ts" "$_tmp" 2>/dev/null || true; }
        mv -f "$_tmp" "$cache_file"
        chmod 0644 "$cache_file" 2>/dev/null || true
    fi

    # JSON output mode (v1.19.13)
    if [[ "${NFTBAN_JSON:-}" == "true" ]]; then
        printf '{"install_type":"%s","current_version":"%s","latest_version":"%s","update_available":%s,"channel":"%s","eligible":%s,"reason":"%s"}\n' \
            "$install_type" "$current_version" "$latest_version" "$update_available" "$channel" "$eligible" "$reason"
        return 0
    fi

    # Human-readable output

    echo "  Install type:  $install_type"
    echo "  Current:       v$current_version"
    echo ""
    echo "  Checking GitHub for updates..."

    if [[ "$latest_version" == "unknown" ]]; then
        _update_log ERROR "Failed to check GitHub releases"
        [[ -n "${_c_extra:-}" ]] && _update_log INFO "The last good result is kept: v${_c_latest}, checked ${_c_ts}"
        return 1
    fi

    echo "  Latest:        v$latest_version"
    echo "  Channel:       $channel"
    echo "  Eligible:      $eligible ($reason)"
    echo ""

    if [[ "$current_version" == "$latest_version" ]]; then
        _update_log OK "Already up to date"
    elif [[ "$update_available" != "true" ]]; then
        _update_log INFO "The installed version is newer than the latest release; nothing to update"
    elif [[ "$eligible" == "true" ]]; then
        _update_log INFO "Update available: v$current_version → v$latest_version"
        echo ""
        echo "  Run 'nftban update' to install"
    else
        _update_log INFO "Update v$latest_version available but not eligible on '$channel' channel"
        echo ""
        echo "  Run 'nftban update' for manual update"
    fi

    [[ $write_cache -eq 1 ]] && _update_log OK "Cache written: ${NFTBAN_CACHE_DIR:-/var/cache/nftban}/update_available.json"

    return 0
}

_release_update_lock() {
    # Release the exclusive update lock held on fd 9 and remove the lock file.
    # MUST only be called by the flock holder (_cmd_update_main, after a
    # successful `flock -n 9`). We remove the file BEFORE closing the fd: while
    # the fd is still open we continue to hold the kernel lock, so no concurrent
    # updater can exist during the unlink — this is the strongest guarantee that
    # we never clobber a live updater's lock. Closing fd 9 then releases the
    # kernel lock. Removing the file prevents the empty left-behind marker that
    # confused operators (D-UPDATE-LOCK-LEFT-BEHIND, v1.135 — observed as a
    # 2-day stale /run/nftban/update.lock on dns2).
    rm -f "$UPDATE_LOCK_FILE" 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
}

_cmd_update_main() {
    # Main update command (lock wrapper)
    # Args: $1 = source (auto/github/git/local), $2 = version/path (optional)
    #
    # Acquires the exclusive update lock, delegates the actual update to
    # _cmd_update_main_locked, then releases the lock file on EVERY terminal
    # path (success / DEGRADED / handled failure). Pre-v1.135 the flock fd was
    # released on process exit but the empty /run/nftban/update.lock file was
    # left behind (D-UPDATE-LOCK-LEFT-BEHIND).

    local source="${1:-auto}"
    local arg="${2:-}"


    # Check root (pre-lock — nothing acquired yet, nothing to release)
    if [[ $EUID -ne 0 ]]; then
        _update_log ERROR "PolicyKit/polkit authorization failed or insufficient privileges"
        _update_log INFO "Hint: run this command from a root shell; membership of the nftban group is not enough."
        return 1
    fi

    # Acquire exclusive lock to prevent concurrent updates
    _update_log INFO "Acquiring update lock..."
    # tmpfiles creates the directory; 0700 only when absent (e.g. a test sandbox). The lock file
    # is created 0600: a lock any other account can open can be held by it.
    [[ -d "${UPDATE_LOCK_FILE%/*}" ]] || mkdir -m 0700 -- "${UPDATE_LOCK_FILE%/*}" 2>/dev/null || true
    local _um; _um=$(umask); umask 077
    exec 9>"$UPDATE_LOCK_FILE"
    umask "$_um"
    if ! flock -n 9; then
        _update_log ERROR "Another update is already in progress — not starting a second one."
        # Best-effort: name the running updater so the user knows what holds the lock.
        # (Our own PID also has the lock file open via fd 9, so exclude $$.)
        local _holder="" _hstart=""
        if command -v fuser >/dev/null 2>&1; then
            _holder=$(fuser "$UPDATE_LOCK_FILE" 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | grep -vx "$$" | head -1)
        elif command -v lsof >/dev/null 2>&1; then
            _holder=$(lsof -t "$UPDATE_LOCK_FILE" 2>/dev/null | grep -vx "$$" | head -1)
        fi
        if [[ -n "$_holder" ]] && kill -0 "$_holder" 2>/dev/null; then
            _hstart=$(ps -o lstart= -p "$_holder" 2>/dev/null | sed 's/^[[:space:]]*//')
            _update_log INFO "In-progress update: PID ${_holder}${_hstart:+ (started ${_hstart})}"
        fi
        _update_log INFO "Watch it finish:  tail -f ${UPDATE_LOG_FILE}"
        _update_log INFO "The lock ends with that process, also after a crash or reboot; no file has to be removed."
        # We did NOT acquire the lock — a live updater holds it. Close our fd
        # but DO NOT remove the file: it belongs to the running updater.
        exec 9>&- 2>/dev/null || true
        return 1
    fi
    # v1.241 upgrade window (DECISION-PENDING): a pre-v1.241 updater locks only the old path, so
    # it is not excluded by the lock above. Refuse while one is still running; release our lock.
    local _legacy=""
    if _legacy=$(_update_legacy_holder); then
        _update_log ERROR "Another update is already in progress (a pre-v1.241 updater, PID ${_legacy}) — not starting a second one."
        _update_log INFO "Watch it finish:  tail -f ${UPDATE_LOG_FILE}"
        _release_update_lock
        return 1
    fi
    _update_log INFO "Lock acquired"

    # Run the update body under the held lock, then always release the lock
    # file (cleanup on success / DEGRADED / handled failure alike).
    local _update_rc=0
    _cmd_update_main_locked "$source" "$arg" || _update_rc=$?
    _release_update_lock
    return $_update_rc
}

# _update_render_module_off_info <installer_log> <lines_before_this_run>
# v1.239.2 (owner 2026-12-05): the installer reports an optional module that NFTBan's configuration
# has switched off, whose unit was already failed before this upgrade, as INFO and does not count it
# against the upgrade (internal/installer/validate INFO_PREEXISTING_MODULE_OFF). Show the same
# classification here, in the same plain words, from THIS run's installer.log lines only.
_update_render_module_off_info() {
    local _log="$1" _before="${2:-0}" _lines="" _l _unit _key
    _lines=$(nftban_log_read "$_log" | tail -n +$((_before + 1)) | grep -F 'INFO_PREEXISTING_MODULE_OFF unit=' || true)
    [[ -n "$_lines" ]] || return 0
    while IFS= read -r _l; do
        _unit=$(sed -n 's/.*INFO_PREEXISTING_MODULE_OFF unit=\([^ ]*\) .*/\1/p' <<<"$_l")
        _key=$(sed -n 's/.*INFO_PREEXISTING_MODULE_OFF unit=[^ ]* key=\([A-Z0-9_]*\).*/\1/p' <<<"$_l")
        [[ "$_unit" =~ ^nftban-[a-z0-9-]+\.service$ ]] || continue
        echo "  ℹ️  $_unit was already failed before this upgrade started."
        echo "      Its module is switched off in NFTBan configuration (${_key:-switch}), so this old"
        echo "      failure is not counted against the upgrade. To clear it:"
        echo "      systemctl reset-failed $_unit"
        echo ""
    done <<<"$_lines"
    return 0
}

# _render_degraded_failed_units <install_state_file>
# Renders the failed-NFTBan-unit remediation lines for a DEGRADED update, from the
# STRUCTURED install_state (SERVICES_FAILED + attribution) — never a hardcoded unit.
# Read-only; NEVER rewrites install_state. Output on stdout (caller supplies surrounding text).
# LOCAL render helper only — NOT a general state-file parsing authority.
#
# Reachability: this runs only inside the DEGRADED branch, entered only after INSTALL_STATE
# was read as "DEGRADED" from a readable file, so file-missing / file-unreadable CANNOT reach
# here — those cases are not handled here.
#
# ⛔ CORRECTED v1.230.0 P0-D2. This comment used to read "a missing/unreadable state file
#    defaults to COMMITTED upstream". THAT IS NO LONGER TRUE AND MUST NOT BE RESTORED: the
#    fail-open COMMITTED acquisition default was REMOVED, and an absent or unreadable state
#    file now resolves to INDETERMINATE (rc=3), never to success. Pre-fix, a missing state
#    file produced rc=0, DELETED state/update_failed and wrote history "success" — a measured
#    defect, not a hypothetical. The stale sentence survived the fix and was a standing
#    invitation to re-introduce it; see UPDATE-STATE-READ-FAILURE-DEFAULTS-COMMITTED for the
#    original defect this closed.
#
# E1a (BUG-V1_222_1-UPDATE-STATEFILE-GREP-UNGUARDED): a bare `x=$(grep '^KEY=' file | cut ...)`
#   aborts the renderer under `set -Eeuo pipefail` when KEY is ABSENT (grep rc=1 → pipefail →
#   assignment rc=1 → errexit). Presence is tested with `grep -q` (rc=1 = key absent, benign in
#   an `if` condition); the value is extracted with a single `sed` (first key authoritative,
#   matching the prior `grep -m1` contract) — no strict-mode-aborting bare pipeline.
# E1b (BUG-V1_222_1-UPDATE-DEGRADED-ALL-UNITS-FILTERED-NO-HINT): if the raw SERVICES_FAILED
#   field is non-empty but every token is filtered as non-canonical, the loop renders nothing;
#   emit a truthful hint that distinguishes "recorded-but-all-filtered" from "no list recorded".
#   Never claims health/recovery; the DEGRADED verdict is owned by the caller and is unchanged.
_render_degraded_failed_units() {
    local _sf=$1
    # Original inline variable names preserved (true move, not rewrite) so existing static
    # source guards (e.g. `grep -qF 'systemctl reset-failed $_u'`) keep matching.
    local _svc_failed="" _svc_pre="" _u _pre _rendered=0
    local -a _units
    # File readability is guaranteed here (the DEGRADED branch is entered only from a readable
    # state file; a missing/unreadable file defaults to COMMITTED upstream — the accepted
    # reachability). So a single `sed` per key cannot abort under `set -Eeuo pipefail` (sed rc=0
    # on a readable file, head rc=0). No `grep -q` presence test is needed — a redundant second
    # read whose only value is guarding the *unreachable* missing-file case; the render treats
    # absent-key and present-empty identically. `head -n1` = first key authoritative (preserves
    # the prior `grep -m1` contract for the machine-written state file).
    _svc_failed=$(sed -n 's/^SERVICES_FAILED=//p' "$_sf" | head -n1)
    _svc_pre=$(sed -n 's/^SERVICES_FAILED_PREEXISTING=//p' "$_sf" | head -n1)
    if [[ -n "$_svc_failed" ]]; then
        IFS=',' read -ra _units <<< "$_svc_failed"
        for _u in "${_units[@]}"; do
            [[ -n "$_u" ]] || continue
            # Only render injection-safe canonical nftban unit names.
            [[ "$_u" =~ ^nftband?[A-Za-z0-9@._-]*\.(service|timer|socket|target|path)$ ]] || continue
            _pre="NO"; case ",$_svc_pre," in *",$_u,"*) _pre="YES";; esac
            # v1.239.2: plain words instead of "predates this upgrade: YES/NO" (owner 2026-12-05).
            if [[ "$_pre" == "YES" ]]; then
                echo "      # Failed unit: $_u  (failed BEFORE this upgrade started; not caused by this upgrade)"
                echo "      systemctl reset-failed $_u   # clears the old failed state only; it does not show that the service works"
            else
                echo "      # Failed unit: $_u  (failed during this upgrade)"
            fi
            echo "      systemctl start $_u          # run once now (or wait for the timer)"
            echo "      systemctl status $_u --no-pager"
            _rendered=$((_rendered + 1))
        done
    fi
    if [[ "$_rendered" -eq 0 ]]; then
        if [[ -n "$_svc_failed" ]]; then
            # Non-empty evidence, but every token filtered as non-canonical/non-actionable.
            echo "      # Failed-unit evidence was recorded, but no canonical actionable NFTBan unit"
            echo "      # remained after filtering. Review the raw state and systemd failed units:"
            echo "      cat /var/lib/nftban/state/install_state"
            echo "      systemctl --failed 'nftban-*'"
        else
            # No recorded failed-service list (key empty or absent).
            echo "      # structured failed-unit list unavailable — do NOT guess a unit; inspect:"
            echo "      systemctl --failed 'nftban-*'"
        fi
    fi
}

_cmd_update_main_locked() {
    # Update body — runs while the caller (_cmd_update_main) holds the exclusive
    # flock on fd 9. Every terminal `return` here propagates to the wrapper,
    # which releases the lock file afterward via _release_update_lock.

    local source="${1:-auto}"
    local arg="${2:-}"

    _load_config

    local install_type current_version _RUN_ID
    install_type=$(_detect_install_type)
    current_version=$(_get_current_version)

    # v1.199 lifecycle forensics: mint a run_id + open a per-run record for this update.
    _RUN_ID=$(_forensic_run_id)
    # EXPORT so the Go nftban-installer (invoked via the package %post during the
    # install phase) inherits the SAME run_id and stamps it into installer.log's RUN
    # header — correlating installer.log + update.log + update-runs/<run_id>/.
    export NFTBAN_RUN_ID="$_RUN_ID"
    _forensic_begin "$_RUN_ID" "$source" "$current_version" "pending"
    # stamp the shared update.log with the run_id (clear correlation delimiter).
    _update_log INFO "lifecycle run_id=$_RUN_ID (per-run forensic record: ${FORENSIC_RUN_DIR:-n/a})"

    # v1.215.0 (OPEN_INSTALL_UPDATE_OBSERVABILITY, PR-1): up-front progress contract —
    # announce total phases + run_id + per-run log dir so the operator knows what to expect
    # (identical for RPM and DEB; both flow through the same phases below).
    _update_start_banner

    # v1.174: record the installer.log line count BEFORE the install so the final
    # verdict can detect a WARN_PRE_EXISTING_RECOVERED (a stale pre-existing failed
    # nftban unit cleared during THIS run) scoped to this update only — not a marker
    # left by a prior run.
    local _ilog_file="${NFTBAN_LOG_DIR:-/var/log/nftban}/installer.log"
    local _ilog_before_lines
    _ilog_before_lines=$(nftban_log_read "$_ilog_file" | wc -l) || true
    _ilog_before_lines=${_ilog_before_lines//[^0-9]/}; _ilog_before_lines=${_ilog_before_lines:-0}

    # Auto-detect source if needed
    # V108 Item 6: handle "source" (canonical from history.json) + "mixed" cleanly.
    # "git" is kept as a backward-compatible alias for "source" (same update path).
    if [[ "$source" == "auto" ]]; then
        case "$install_type" in
            rpm|deb)
                source="github"
                ;;
            source|git)
                source="git"
                ;;
            mixed)
                _update_log ERROR "Install method drift detected (install_type=mixed)"
                _update_log ERROR "Package db and update-history disagree — operator review required"
                _update_log INFO  "Run 'nftban update status' for diagnosis"
                return 13
                ;;
            unknown)
                _update_log ERROR "Install method unknown — cannot auto-select update source"
                _update_log INFO  "Specify explicitly: 'nftban update github' / 'nftban update git' / 'nftban update local <path>'"
                return 11
                ;;
            *)
                source="github"
                ;;
        esac
    fi

    # Log context for audit trail
    local _update_hostname
    _update_hostname=$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo "unknown")
    _update_log INFO "=== Update started on ${_update_hostname} ==="
    _update_log INFO "From: v${current_version} | Type: ${install_type} | Source: ${source}"
    local _update_start_seconds=$SECONDS

    echo "  Install type:  $install_type"
    echo "  Current:       v$current_version"
    echo "  Source:        $source"
    echo ""

    # v1.234 (PR #1439): filesystem-restriction preflight BEFORE any change —
    # before the backup, before cadence timers are inhibited, before the daemon
    # or any file is touched. Covers the installed payload and every destination
    # directory; the incoming package is checked again after download.
    if ! _update_fs_restriction_preflight; then
        _forensic_end "$_RUN_ID" preflight-refused 3
        _update_log INFO "Installed version unchanged (v${current_version}); nothing was changed."
        return 3
    fi

    # Create backup (H14 fix: abort if backup fails unless --force)
    _update_phase 1 "Backup"
    local _skip_why=""
    if [[ "$source" == github ]] && _skip_why="$(_backup_skip_reason)"; then
        _update_log WARN "No new backup: $_skip_why"
        _update_log INFO "The existing backups are kept, none is deleted. The update goes on; it installs the package again."
    elif ! _create_backup; then
        if [[ "$_NFTBAN_UPDATE_FORCE" -eq 1 ]]; then
            _update_log WARN "Backup failed but continuing (--force mode)"
        else
            _update_log ERROR "Backup failed - aborting update (use --force to override)"
            return 1
        fi
    fi

    # Execute update based on source
    # V108 Item 6: when source resolves to "github" (direct package-manager path),
    # only proceed for rpm/deb install types. Reject source/mixed/unknown.
    # v1.232.0 (BUG-LONG-CONVERGENCE-OPERATION-NO-PROGRESS-VISIBILITY): the old
    # hint claimed "package install may take up to 60s". Measured: monitor 244s,
    # srv3 277s, dns1 79s. The bound was false on every large-ruleset host and is
    # what made a working installer indistinguishable from a hang.
    _update_phase 2 "Install"
    _update_log INFO "Package installation can take several minutes on systems with large nftables rulesets."
    _update_log INFO "Progress will be shown while the installation runs."
    local _install_started=$SECONDS
    # v1.241 (D12-B): UTC start of THIS install. _update_record_is_current requires the installer's
    # COMMITTED record to be newer, so a record from an earlier run cannot pass for this one.
    local _update_started_utc
    _update_started_utc=$(date -u +'%Y-%m-%dT%H:%M:%S.%NZ')
    _update_heartbeat_start "package install"
    local result=0
    # v1.198.3 PR-A (BUG-WATCHDOG-TIMER-UPDATE-SWAP-EXEC203-RACE): inhibit the
    # racing cadence timers (watchdog @120s, maintenance @15m) across the binary
    # swap so they cannot fire mid-swap, hit EXEC-203, and latch a failed unit →
    # spurious DEGRADED. The scoped INT/TERM trap restores them on interrupt; the
    # explicit restore after the case covers the normal + handled-failure paths.
    # NO EXIT trap: cmd_update's lock cleanup is return-based (not trap-based) and
    # must not be clobbered (scoped trap only, cleared right after restore).
    _forensic_snapshot "$_RUN_ID" pre-swap
    _update_inhibit_cadence_timers
    trap '_update_heartbeat_stop; _update_restore_cadence_timers; _restore_owned_immutable_flags || true' INT TERM
    _forensic_event "$_RUN_ID" inhibit "timers=$_NFTBAN_INHIBITED_TIMERS"
    case "$source" in
        github)
            case "$install_type" in
                rpm)
                    _update_via_rpm "$arg" || result=$?
                    ;;
                deb)
                    _update_via_deb "$arg" || result=$?
                    ;;
                source|git)
                    _update_log ERROR "Direct package-manager update not applicable for source install"
                    _update_log INFO  "Use 'nftban update git' for source/git installs"
                    result=10
                    ;;
                mixed)
                    _update_log ERROR "Install method drift detected — operator review required"
                    result=13
                    ;;
                unknown|*)
                    _update_log ERROR "Install method unknown — cannot proceed with direct package upgrade"
                    _update_log INFO  "Specify update source explicitly"
                    result=11
                    ;;
            esac
            ;;
        git)
            _update_via_git "$arg" || result=$?
            ;;
        local)
            if [[ -z "$arg" ]]; then
                _update_log ERROR "Local path required: nftban update local /path/to/nftban"
                result=1
            else
                _update_via_local "$arg" || result=$?
            fi
            ;;
        *)
            _update_log ERROR "Unknown source: $source"
            _update_log INFO "Valid sources: auto, github, git, local"
            result=1
            ;;
    esac
    _update_heartbeat_stop "$( (( result )) || echo $(( SECONDS - _install_started )) )"    # "completed" only on success
    # v1.198.3 PR-A: binary swap complete — restore exactly the timers we stopped
    # (covers success AND handled-failure; the failure block below returns AFTER
    # this) and clear the scoped interrupt trap.
    _forensic_event "$_RUN_ID" restore "timers=$_NFTBAN_INHIBITED_TIMERS"
    _update_restore_cadence_timers
    trap - INT TERM
    # v1.234: put back exactly the NFTBan-owned +i flags this run removed when
    # no package transaction re-applied them (failed or no-op install).
    _restore_owned_immutable_flags || true
    _forensic_snapshot "$_RUN_ID" post-swap

    if [[ $result -ne 0 ]]; then
        local _update_duration=$(( SECONDS - _update_start_seconds ))
        _update_log ERROR "=== Update failed: v${current_version} (${_update_duration}s) ==="
        # v1.242: rc 3 and 4 mean that the package manager never ran. There is no failed
        # installation to record, and the marker would stop automatic updates for 7 days.
        if [[ $result -ne 3 && $result -ne 4 ]]; then
            local _files_version="$current_version"
            [[ $result -eq 5 ]] && _files_version=$(_get_current_version)
            _update_write_history "$current_version" "$_files_version" "install_fail" "$install_type" "$_update_duration"
            # Write failure marker for circuit breaker
            local _fail_marker="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/update_failed"
            mkdir -p "$(dirname "$_fail_marker")" 2>/dev/null || true
            nftban_put_line "$_fail_marker" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 027 || true
        fi
        echo ""
        if [[ $result -eq 3 ]]; then
            # v1.234: preflight refusal — nothing was installed or changed.
            _update_log ERROR "Update refused before any change: restricted NFTBan package path(s) listed above"
            _update_log INFO "Installed version unchanged (v${current_version}); repair/rollback/force are not needed"
        elif [[ $result -eq 4 ]]; then
            _update_log ERROR "No usable update package (see the error above): nothing was installed or changed"
            _update_log INFO "Installed version unchanged (v${current_version}); repair/rollback/force are not needed"
            _update_log INFO "Next: check the network connection of this server, then run the same update command again"
        elif [[ $result -eq 5 ]]; then
            # v1.242: the package step reports the failure of the installer (packaging/deb/postinst).
            _update_log ERROR "Update did NOT complete: the files of v${_files_version} are installed, but the NFTBan installer failed"
            nftban_render_install_transaction_truth "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" \
                "check it with 'nftban health'; an active firewall is NOT evidence that this update completed" || true
            echo ""
            _update_log INFO "Next: follow the 'To recover' steps that the package printed above; the last step is: dpkg --configure -a"
        elif [[ "$source:$install_type" == github:rpm ]] && _update_too_many_entries; then
            :   # the reason and the next step are printed
        else
            _update_log ERROR "Update failed"
            _update_log INFO "Run 'nftban update repair' to fix broken install state"
            _update_log INFO "It names the next step and changes no version. If it finds no fault, run the update again"
        fi
        echo ""
        echo "  Log: $UPDATE_LOG_FILE"
        echo ""
        _forensic_installer_slice "$_RUN_ID"
        _forensic_end "$_RUN_ID" install-fail "$result"
        [[ $result -eq 4 ]] && return 1    # the exit code of the command is unchanged
        [[ $result -eq 5 ]] && return 2    # not committed, as in _update_finalize_verdict
        return $result
    fi

    # v1.198.3 PR-A: confirm the watchdog runs clean on the freshly-installed
    # binary (a clean run also clears any stale failed-latch). Log-only — a
    # genuinely-broken watchdog is surfaced by the validator/health machinery and
    # its next timer cycle; this must not abort an otherwise-successful update.
    _update_verify_watchdog || true

    # Restart services to load new binaries
    echo ""
    _update_phase 3 "Restart services"
    local _svc_restart_failed=0
    for _svc in nftband.service nftban-core.service; do
        if systemctl is-active --quiet "$_svc" 2>/dev/null; then
            if systemctl restart "$_svc" 2>/dev/null; then
                _update_log OK "Restarted $_svc"
            else
                _update_log WARN "Failed to restart $_svc"
                _svc_restart_failed=1
            fi
        fi
    done
    if [[ $_svc_restart_failed -eq 0 ]]; then
        _update_log OK "Services restarted"
    fi

    # Run health check
    echo ""
    # Invalidate stale health cache from previous version
    rm -f "${NFTBAN_CACHE_DIR:-/var/cache/nftban}/health/health_status.cache" 2>/dev/null || true
    _update_phase 4 "Health check"
    local health_output health_status
    # v1.240 (BUG-HEALTH-AUTOHEAL-CALLERS-REPAIR-NOTHING): read-only protection truth; it never
    # repaired (it ignored the --auto-heal this call used to pass), so the log says what it checked.
    health_output=$(nftban health check --cache-status 2>&1) || health_status=$?
    health_status="${health_status:-0}"

    if [[ $health_status -eq 0 ]]; then
        _update_log OK "Health check (nftban health check, read-only): exit 0"
    else
        _update_log WARN "Health check (nftban health check, read-only): exit ${health_status} (1 = degraded, 2 = down); nothing was repaired"
        # Show warning details (filter to show only warnings/errors)
        echo "$health_output" | grep -E "(WARN|WARNING|ERROR|FAIL|\[!\])" | head -5 | while read -r line; do
            echo "    $line"
        done
    fi

    # Post-update verification (UPD-P1-1)
    local new_version
    new_version=$(_get_current_version)
    echo ""
    _update_phase 5 "Post-update verification"
    local _verify_fail=0

    # V1: nftables authority — nftban table must exist
    if command -v nft &>/dev/null; then
        if nft list tables 2>/dev/null | grep >/dev/null 2>&1 nftban; then
            _update_log OK "nftables authority: nftban table present"
        else
            _update_log ERROR "nftables authority: nftban table not found"
            _verify_fail=1
        fi
    else
        _update_log WARN "nft command not available, skipping authority check"
    fi

    # V2: SSH port reachable in whitelist (V121 dual-surface check —
    # D-NONDEFAULT-SSH-PORT-CONFIG-DRIFT-001 closure)
    if command -v nft &>/dev/null; then
        # v1.145 PR-B: iterate EVERY detected SSH port (union) through the
        # dual-surface check so a multi-port / ListenAddress host can't have one
        # of its listeners silently unchecked.
        local _ssh_port _ssh_ports_all
        local _tbl_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
        local _tbl_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
        _ssh_ports_all=$(_update_detect_ssh_port)
        while IFS= read -r _ssh_port; do
            [[ "$_ssh_port" =~ ^[0-9]+$ ]] || continue
            # Surface 1 (live kernel): SSH port in nft set tcp_ports_in
            local _ssh_in_kernel=0
            if nft list set ${_tbl_v4} tcp_ports_in 2>/dev/null | grep >/dev/null 2>&1 "\\b${_ssh_port}\\b"; then
                _ssh_in_kernel=1
            fi
            if nft list set ${_tbl_v6} tcp_ports_in 2>/dev/null | grep >/dev/null 2>&1 "\\b${_ssh_port}\\b"; then
                _ssh_in_kernel=1
            fi
            # Surface 2 (durable config): Mechanism A (TCP_PORTS_IN includes
            # port) OR Mechanism B (SSH_PORT=port drives render injection).
            local _ssh_in_durable=0
            if [[ -f /etc/nftban/nftban.conf.local ]] && \
               grep -qE "^[[:space:]]*TCP_PORTS_IN=[^#]*\\b${_ssh_port}\\b" /etc/nftban/nftban.conf.local 2>/dev/null; then
                _ssh_in_durable=1
            fi
            if [[ $_ssh_in_durable -eq 0 ]] && \
               [[ -f /etc/nftban/nftban.conf.local ]] && \
               grep -qE "^[[:space:]]*SSH_PORT=[\"']?${_ssh_port}\\b" /etc/nftban/nftban.conf.local 2>/dev/null && \
               grep -qE "\\b${_ssh_port}\\b" /etc/nftban/generated/nftban-boot.nft 2>/dev/null; then
                _ssh_in_durable=1
            fi
            # Report (per detected port)
            if [[ $_ssh_in_kernel -eq 1 && $_ssh_in_durable -eq 1 ]]; then
                _update_log OK "SSH port ${_ssh_port}: present in kernel AND durable config"
            elif [[ $_ssh_in_kernel -eq 1 && $_ssh_in_durable -eq 0 ]]; then
                _update_log WARN "SSH port ${_ssh_port}: present in kernel but NOT in durable config — lockout risk on next reload/reboot. Add SSH_PORT=${_ssh_port} or include ${_ssh_port} in TCP_PORTS_IN in /etc/nftban/nftban.conf.local"
            elif [[ $_ssh_in_kernel -eq 0 ]]; then
                _update_log ERROR "SSH port ${_ssh_port}: NOT in kernel set — lockout risk NOW"
                _verify_fail=1
            fi
        done <<< "$_ssh_ports_all"
    fi

    # V3: Health check severity — exit 2 = critical failure
    if [[ $health_status -ge 2 ]]; then
        _update_log ERROR "Health check returned critical errors (exit $health_status)"
        _verify_fail=1
    fi

    # V4: Daemon active (if installed) — allow 3s grace for restart
    if systemctl list-unit-files nftband.service &>/dev/null 2>&1; then
        if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
            sleep 3
        fi
        if systemctl is-active --quiet nftband.service 2>/dev/null; then
            _update_log OK "Daemon nftband.service: active"
        else
            _update_log ERROR "Daemon nftband.service: not active"
            _verify_fail=1
        fi
    fi

    # V5: VERSION matches expected target
    if [[ -n "${arg:-}" && "$arg" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        # Explicit version was requested — verify exact match
        if [[ "$new_version" == "$arg" ]]; then
            _update_log OK "VERSION: $new_version matches target $arg"
        else
            _update_log ERROR "VERSION: $new_version does not match target $arg"
            _verify_fail=1
        fi
    elif [[ "$new_version" != "unknown" && "$new_version" != "$current_version" ]]; then
        _update_log OK "VERSION: updated to $new_version"
    elif [[ "$new_version" == "$current_version" ]]; then
        _update_log OK "VERSION: $new_version (reinstalled same version)"
    else
        _update_log WARN "VERSION: could not determine installed version"
    fi
    # The version above is the package record. After a package update the program files must be of the
    # same version. (An update from git or a local tree replaces files and leaves the record.)
    local _mixed_rc=2
    if [[ "$source" == github ]]; then
        _mixed_rc=0; _install_consistent || _mixed_rc=$?
    fi
    if [[ $_mixed_rc -eq 1 ]]; then
        _update_log ERROR "Installation: $_IC_WHY"
        _verify_fail=1
    elif [[ $_mixed_rc -eq 0 ]]; then
        _update_log OK "Installation: package record and program files are both $_IC_FILES"
    fi

    # V6: Invariant validation — kernel schema matches installed code expectations
    # v1.84 A2-3: Use Go validator instead of shell invariant validator.
    local _go_validator="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"
    if [[ -x "$_go_validator" ]]; then
        local _go_json _go_exit=0
        _go_json=$("$_go_validator" --json 2>/dev/null) || _go_exit=$?
        if [[ $_go_exit -eq 0 && -n "$_go_json" ]]; then
            local _go_status
            _go_status=$(echo "$_go_json" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")
            case "$_go_status" in
                protected|idle)
                    _update_log OK "Invariant validation: PASS (Go validator — status: $_go_status)"
                    ;;
                degraded)
                    # Check if degradation is structural (blocks update) or non-structural (warning only).
                    # Structural findings (VAL-TABLE, VAL-CHAIN, VAL-ANCHOR) = FAIL.
                    # Non-structural (VAL-GEOBAN, VAL-TIMER, VAL-BOTGUARD, VAL-LOGINMON) = WARNING.
                    local _has_structural=false
                    if echo "$_go_json" | jq -e '.findings[] | select(.code | test("VAL-TABLE|VAL-CHAIN|VAL-ANCHOR|VAL-SET|VAL-SERVICE"))' >/dev/null 2>&1; then
                        _has_structural=true
                    fi
                    if [[ "$_has_structural" == "true" ]]; then
                        _update_log ERROR "Invariant validation: FAIL (Go validator — structural degradation)"
                        _verify_fail=1
                    else
                        _update_log WARN "Invariant validation: WARNING (Go validator — non-structural degradation)"
                    fi
                    ;;
                *)
                    _update_log ERROR "Invariant validation: FAIL (Go validator — status: $_go_status)"
                    _verify_fail=1
                    ;;
            esac
        else
            _update_log ERROR "Invariant validation: FAIL (Go validator returned empty output or error)"
            _verify_fail=1
        fi
    else
        _update_log WARN "Go validator not found at $_go_validator (post-update validation skipped)"
    fi

    # Handle verification failure
    local _update_duration=$(( SECONDS - _update_start_seconds ))
    if [[ $_verify_fail -ne 0 ]]; then
        _update_log ERROR "=== Post-update verification FAILED: v${current_version} → v${new_version} (${_update_duration}s) ==="
        _update_write_history "$current_version" "$new_version" "verify_fail" "$install_type" "$_update_duration"
        # Write failure marker for circuit breaker
        local _fail_marker="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/update_failed"
        mkdir -p "$(dirname "$_fail_marker")" 2>/dev/null || true
        nftban_put_line "$_fail_marker" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 027 || true
        echo ""
        _update_log ERROR "Post-update verification failed"
        _update_log INFO "Run 'nftban update verify' to re-check"
        if [[ $_mixed_rc -eq 1 ]]; then
            _update_log INFO "Install the package again: $(_install_package_step "$_IC_RECORD")"
        else
            _update_log INFO "Run 'nftban update rollback' to restore previous version"
        fi
        echo ""
        echo "  Log: $UPDATE_LOG_FILE"
        echo ""
        return 1
    fi

    # V127 UX-1 item 1.6: consolidate the final verdict with the installer's
    # install_state. Pre-V127 the CLI wrapper unconditionally emitted a green
    # "Updated:" block here even when the Go installer's prior output said
    # "State: DEGRADED / To fix: nftban-installer --repair" — producing
    # two contradictory verdicts on the same stdout that all 3 personas
    # (junior/mid/SRE) flagged as the most damaging text on the system in
    # the V126 live UX audit. Now we read /var/lib/nftban/state/install_state
    # (the canonical machine-readable surface the installer writes) and pick
    # the matching verdict block. Extends the V126.2 architectural principle
    # ("Go installer is the single source of truth on non-clean exits") from
    # the postinst path to the nftban update path.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.6)
    _update_phase 6 "Finalize"
    local _install_state_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state"
    # v1.230.0 P0-D2 (RELEASE BLOCKER): the pre-v1.230.0 acquisition defaulted
    # _installer_state to COMMITTED when the state file was absent or unreadable
    # — "I could not read the outcome" was spelled "the outcome was success".
    # ABSENT_QUERY IS NOT RESOURCE_ABSENT and an unreadable file is not a pass.
    # It now reports the literal verbatim, or the empty string when there is no
    # readable INSTALL_STATE; the classifier below turns that into
    # INDETERMINATE, which writes no success and deletes no failure marker.
    local _installer_state=""
    if declare -F nftban_install_state_field >/dev/null 2>&1; then
        _installer_state=$(nftban_install_state_field "$_install_state_file" "INSTALL_STATE") || _installer_state=""
    elif [[ -r "$_install_state_file" ]]; then
        _installer_state=$(grep -m1 '^INSTALL_STATE=' "$_install_state_file" 2>/dev/null | cut -d= -f2- || echo "")
    fi

    # v1.199 forensics: post-verify snapshot (binary swapped, timers restored,
    # install_state resolved) + close the per-run record.
    _forensic_snapshot "$_RUN_ID" post-verify
    _forensic_installer_slice "$_RUN_ID"
    # v1.215.0 (OPEN_INSTALL_UPDATE_OBSERVABILITY, PR-1): warnings in THIS run's
    # installer.log slice, for the structured final summary (read once; passed to
    # _update_final_summary in each terminal arm below).
    local _summary_warnings=0
    _summary_warnings=$(nftban_log_read "$_ilog_file" | tail -n +$((_ilog_before_lines + 1)) | grep -c -iE 'WARN|⚠' || true)
    _summary_warnings=${_summary_warnings//[^0-9]/}; _summary_warnings=${_summary_warnings:-0}
    # v1.216.4: classify the raw warnings into action / recovered / accepted / external so
    # the summary and operator-readiness reflect only warnings that actually need action.
    _update_classify_warnings "$_ilog_file" "$_ilog_before_lines"
    _update_collect_findings

    # v1.230.0 P0-D2: the terminal verdict and the STATE MUTATIONS it authorises
    # live in a separately callable function so a regression can assert the
    # FILESYSTEM EFFECTS of each state class (the history row that gets written,
    # the failure marker that does or does not get deleted) rather than only the
    # printed text. Every variable it reads is a local of this function and is
    # visible to it through bash dynamic scoping.
    local _fv_rc=0
    _update_finalize_verdict || _fv_rc=$?
    # v1.242: written after the verdict; it recorded rc=0 also when the update returned 1, 2, 3 or 14.
    _forensic_event "$_RUN_ID" run_end "state=$_installer_state" "new_version=$new_version" "rc=$_fv_rc"
    return $_fv_rc
}

# -----------------------------------------------------------------------------
# _update_finalize_verdict  (v1.230.0 P0-D2, RELEASE BLOCKER)
#
# ⛔ POSITIVE ASSERTION. Exactly one class — COMMITTED — authorises the success
#    verdict, the history row "success" and the deletion of state/update_failed.
#    Everything else is not-success, INCLUDING a state literal that does not
#    exist yet.
#
# What this replaces, and why a longer failure list would not have been a fix:
# the pre-v1.230.0 case dispatched on the raw literal with the arms
# COMMITTED, DEGRADED, a start-anchored FAILED-prefix glob, and a catch-all. The
# glob anchors at the start of the literal, so INSTALL_FAILED (a terminal token — see
# internal/installer/postinstall/verify.go:80 and
# scripts/ci/tests/lifecycle_deb_matrix.sh:970) did not match it and fell to
# `*)`, which logged "falling back to legacy green verdict", called
# _update_write_history … "success" AND `rm -f state/update_failed`. A FAILED
# UPDATE WAS RECORDED AS SUCCESSFUL AND ITS FAILURE MARKER WAS DELETED. Every
# non-FAILED_-prefixed literal in internal/installer/state/machine.go inherits
# that, and so would every literal a future release adds.
#
# Reads (locals of _cmd_update_main_locked, via dynamic scoping):
#   _install_state_file _installer_state current_version new_version
#   install_type _update_duration _summary_warnings health_status
#   _ilog_file _ilog_before_lines UPDATE_LOG_FILE
# Returns: 0 committed · 1 degraded · 2 not committed · 3 indeterminate
#
# =============================================================================
# OWNER RULING (v1.230.0) — KEEP INDETERMINATE AND rc=3. DO NOT COLLAPSE INTO FAIL.
# =============================================================================
# The rc contract is a THREE-VALUED EVIDENCE MODEL, deliberately:
#
#   0 = PASS           the evidence establishes the requirement is met
#   1 = FAIL           the evidence positively establishes the requirement is
#                      VIOLATED   (here: rc 1 DEGRADED and rc 2 NOT_COMMITTED are
#                                  both members of this FAIL class — two distinct
#                                  positively-established failures, not two
#                                  evidence classes)
#   3 = INDETERMINATE  the system could NOT OBTAIN sufficient trustworthy
#                      evidence to decide
#
# ⛔ ALL CALLERS MUST TREAT ANYTHING OTHER THAN 0 AS NON-SUCCESS, unless a caller
#    has an EXPLICIT reason to differentiate. `rc -ne 0` is the correct test;
#    `rc -eq 1` / `rc -eq 2` as a stand-in for "failed" is not.
#
# ⛔ INDETERMINATE MUST NOT BE COLLAPSED INTO FAIL. Operationally both stop: rc=3
#    is non-zero, this arm writes NO "success" history row and does NOT delete
#    state/update_failed, exactly like the failure arms. For FORENSICS they are
#    materially different — rc=2 means "the install_state says it failed"; rc=3
#    means "there was no readable install_state to adjudicate", which is a
#    different defect with a different recovery (re-establish the record via
#    --repair, not roll back a known-failed upgrade).
#
# ⛔ WHY COLLAPSING IT IS THE SAME MISTAKE AS THE ONE THIS RELEASE JUST FIXED.
#    v1.230.0 found REBUILD_EXIT_CODE and REBUILD_DURATION_MS being round-tripped
#    through the install_state format while NEVER being populated by production
#    code, so zero-values masqueraded as real measurements and produced fake
#    one-second history records. That INVENTED evidence provenance. Collapsing
#    INDETERMINATE into FAIL is the SAME semantic mistake in the opposite
#    direction — DESTROYING evidence-provenance information rather than inventing
#    it, by asserting a failure the system never actually established.
#
#       A FIELD THAT IS NEVER WRITTEN IS NOT A DEFAULT.
#       AN OUTCOME THAT WAS NEVER OBSERVED IS NOT A FAILURE.
#
# The "indeterminate" history status this arm writes is likewise NOT a success
# token: the only history consumer that adjudicates outcome,
# _read_history_last_successful_type (cli/cmd_update_detection.sh), selects
# POSITIVELY on status == "success" in all three of its jq / python3 / grep
# implementations, so an "indeterminate" row is skipped like any failure row.
# The parallel operator-surface contract is the INDETERMINATE -> action VERIFY
# mapping in nftban_render_operator_readiness (core/nftban_output.sh).
# Pinned by cli/lib/nftban/tests/update_degraded_render_truth_v225_test.sh.
# -----------------------------------------------------------------------------
# _update_record_is_current: rc 0 when the COMMITTED record in install_state was written by THIS
# update. Before v1.241 only INSTALL_STATE was read; an installer that never started (lock held,
# exit 75) or was killed early leaves the previous COMMITTED record, and it was reported as success.
# The decision is the installer's own read-only check, the one the package scripts run
# (nftban-installer --verify-install-state). Any failure to run it is "not current".
#   package, version changed or --force : record newer than this install AND of the new version
#   package, same version, not forced   : record of the installed version (the package manager may
#                                         correctly do nothing, so no newer record can exist)
#   git / local                         : record newer than this install; the installer of the source
#                                         tree always runs, and its build stamp may differ from VERSION
# Reads (dynamic scoping): source current_version new_version _update_started_utc _install_state_file
_update_record_is_current() {
    local _inst="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-installer"
    local _since="${_update_started_utc:-}" _want="${new_version:-}"
    case "${source:-}" in
        git|local)
            _want=$(nftban_install_state_field "$_install_state_file" "INSTALL_VERSION") || _want="" ;;
        *)
            if [[ "${current_version:-}" == "$_want" && "${_NFTBAN_UPDATE_FORCE:-0}" -ne 1 ]]; then
                _since="1970-01-01T00:00:00Z"
            fi ;;
    esac
    [[ -x "$_inst" && -n "$_since" && -n "$_want" ]] || return 1
    "$_inst" --verify-install-state --expected-version "$_want" --not-before "$_since" \
        --state-dir "${_install_state_file%/*}" >/dev/null 2>&1
}

_update_finalize_verdict() {
    # Adjudicate ONCE, from the single shared authority in
    # core/nftban_output.sh. If that authority is somehow not loaded we fail
    # CLOSED to INDETERMINATE — never to the success arm.
    local _verdict_class="INDETERMINATE"
    if declare -F nftban_install_state_classify >/dev/null 2>&1; then
        _verdict_class=$(nftban_install_state_classify "$_install_state_file")
    else
        _update_log WARN "install-state classifier unavailable; treating the transaction outcome as INDETERMINATE (never as success)"
    fi

    # Wording only — the verdict is already decided above.
    local _verdict_unknown_note=""
    if [[ "$_verdict_class" == "NOT_COMMITTED" ]] \
       && declare -F nftban_install_state_is_known_literal >/dev/null 2>&1 \
       && ! nftban_install_state_is_known_literal "$_installer_state"; then
        _verdict_unknown_note=" (UNKNOWN STATE — not a literal this build recognises)"
    fi

    # Route the classes onto the operator blocks. DEGRADED keeps its own
    # long-standing block; CONTRADICTORY joins the not-committed block (a state
    # file that says COMMITTED while recording a failure reason cannot have come
    # from the writer — internal/installer/state/file.go applyTerminalHygiene).
    # (if/elif, not a second `case`: there must be exactly ONE consolidated verdict
    #  case in this file — the dispatch below — and a structural guard counts it.)
    local _indet_why="no readable INSTALL_STATE at ${_install_state_file}"
    if [[ "$_verdict_class" == "COMMITTED" ]]; then
        if ! _update_record_is_current; then
            _verdict_class="INDETERMINATE"
            _indet_why="the COMMITTED record in ${_install_state_file} could not be confirmed as written by this update; the installer may not have run"
        fi
    elif [[ "$_verdict_class" == "CONTRADICTORY" ]]; then
        _verdict_class="NOT_COMMITTED"
        _verdict_unknown_note=" (CONTRADICTORY — COMMITTED recorded beside a FAILURE_REASON)"
    elif [[ "$_verdict_class" == "NOT_COMMITTED" ]]; then
        [[ "$_installer_state" == "DEGRADED" ]] && _verdict_class="DEGRADED"
        # v1.232.2: APPLIED_UNVERIFIED is not-COMMITTED — correctly — but it is
        # also not FAILED. The mutation landed and the validator passed; only the
        # convergence verdict is missing. Routing it to the FAILED block would
        # tell an operator to roll back an upgrade that actually applied, which is
        # the same "one truthful state wearing another's label" defect in the
        # opposite direction.
        [[ "$_installer_state" == "APPLIED_UNVERIFIED" ]] && _verdict_class="APPLIED_UNVERIFIED"
        :
    else
        _verdict_class="INDETERMINATE"
    fi

    case "$_verdict_class" in
        COMMITTED)
            # Clean success path — emit the green block (existing behavior)
            _update_log INFO "=== Update completed: v${current_version} → v${new_version} (${_update_duration}s) ==="
            _update_write_history "$current_version" "$new_version" "success" "$install_type" "$_update_duration"
            rm -f "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/update_failed" 2>/dev/null || true

            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Updated: v$current_version → v$new_version (${_update_duration}s)"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""

            # v1.198 R1b-3: explicit operator-readiness line, consistent with the
            # consolidated install_state verdict (COMMITTED = success). PASS unless
            # the post-update health check reported issues (then PASS_WITH_WARN);
            # never FAIL on this path (DEGRADED/FAILED emit their own blocks).
            # Derived from the update's OWN adjudicated signals — NOT the generic
            # nftban_render_operator_readiness helper, whose status==degraded→FAIL
            # rule would contradict a COMMITTED verdict (non-structural degraded can
            # be COMMITTED). One block only — no second/contradictory verdict.
            local _rd_ready="PASS" _rd_action="NONE"
            if [[ "${health_status:-0}" -ne 0 ]]; then _rd_ready="PASS_WITH_WARN"; _rd_action="review the health result: nftban health"; fi
            # v1.242: a log that could not be read is not "nothing to do".
            if [[ "${_NFTBAN_WARN_SOURCE:-READABLE}" == "UNREADABLE" ]]; then
                _rd_ready="PASS_WITH_WARN"; _rd_action="check the installer log (it could not be read)"
            fi
            # v1.216.4 invariant: "Action needed: NONE" iff there are ZERO warnings requiring
            # action. Recovered/accepted/external advisories never force an action verdict —
            # only WARN_REAL (a genuine unresolved warning) does.
            if [[ "${_NFTBAN_WARN_REAL:-0}" -gt 0 ]]; then
                _rd_ready="PASS_WITH_WARN"; _rd_action="review ${_NFTBAN_WARN_REAL} item(s) listed above"
            fi
            # v1.229.10: an operator told to "review N warning(s) requiring action" must be
            # able to act. Render the warnings the line just counted, from the SAME
            # classification authority, and always name the durable run record.
            #   TELLING AN OPERATOR THAT ACTION IS NEEDED, WITHOUT TELLING THEM WHAT OR
            #   WHERE, IS NOT AN ACTIONABLE REPORT.
            if declare -F _update_render_actionable_warnings >/dev/null 2>&1; then
                _update_render_actionable_warnings "${FORENSIC_RUN_DIR:-}" "${_ilog_file:-}"
            fi

            # v1.174 transparency: if this run auto-recovered a PRE-EXISTING failed
            # nftban unit (failed before the upgrade, live health clean → stale
            # systemd failed-state cleared), tell the operator. Scoped to THIS run's
            # installer.log lines so a clean COMMITTED with no recovery stays quiet.
            local _recovered_units=""
            _recovered_units=$(nftban_log_read "$_ilog_file" | tail -n +$((_ilog_before_lines + 1)) \
                | grep -E 'WARN_PRE_EXISTING_RECOVERED|: cleared stale') || true
            if [[ "$_recovered_units" == *WARN_PRE_EXISTING_RECOVERED* ]]; then
                _recovered_units=$(sed -n 's/.*reset-failed \([^ ]*\): cleared stale.*/\1/p' <<< "$_recovered_units" | sort -u | tr '\n' ' ')
                _recovered_units="${_recovered_units% }"
            else
                _recovered_units=""
            fi
            if [[ -n "$_recovered_units" ]]; then
                echo "  ℹ️  A pre-existing failed NFTBan unit was found before this upgrade:"
                echo "        ${_recovered_units}"
                echo "      Live NFTBan health is clean, so the stale systemd failed-state was"
                echo "      cleared automatically. No action is required."
                echo ""
            fi

            _update_render_module_off_info "${_ilog_file:-}" "${_ilog_before_lines:-0}"
            _update_session_whitelist_hint
            _update_final_summary "COMMITTED" "$current_version" "$new_version" "$_update_duration" "$_summary_warnings" "$([[ "${health_status:-0}" -eq 0 ]] && echo "PASS" || echo "PASS_WITH_WARN")" \
                "$_rd_ready" "$_rd_action" "YES"
            return 0
            ;;

        DEGRADED)
            # Installer reported DEGRADED — emit a single consolidated DEGRADED block
            # instead of a contradictory green "Updated:" line. The post-install
            # health/verify steps that ran above (showing "✓ Health check passed"
            # etc.) reflect kernel state which can be fine even when install_state
            # is DEGRADED (e.g., the V112.2-era exporter exit-2 transient). Surface
            # the install_state DEGRADED authoritatively + the canonical repair path.
            _update_log INFO "=== Update completed DEGRADED: v${current_version} → v${new_version} (${_update_duration}s) ==="
            _update_write_history "$current_version" "$new_version" "verify_fail" "$install_type" "$_update_duration"

            local _failure_reason
            _failure_reason=$(grep -m1 '^FAILURE_REASON=' "$_install_state_file" 2>/dev/null | cut -d= -f2- || echo "")

            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Update completed in DEGRADED state: v$current_version → v$new_version"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            # v1.230.0 P0-D4: DEGRADED is not COMMITTED, so the same operator block
            # applies — the state and when it was recorded, TRANSACTION truth kept
            # separate from ENFORCEMENT truth, the cause, the exact recovery command,
            # and the fact that a reboot is not neutral while it stands.
            if declare -F nftban_render_install_transaction_truth >/dev/null 2>&1; then
                nftban_render_install_transaction_truth "$_install_state_file" \
                    "kernel firewall may well be active — verify with 'nftban health'; that is NOT evidence this upgrade completed" || true
            fi
            echo ""
            if [[ -n "$_failure_reason" ]]; then
                echo "  Reason: $_failure_reason"
                echo ""
            fi
            _update_render_module_off_info "${_ilog_file:-}" "${_ilog_before_lines:-0}"
            echo "  A failed NFTBan unit was found during post-install validation."
            echo "  This may be a CURRENT failure, or a STALE pre-existing systemd failed-state"
            echo "  (a unit that failed BEFORE this upgrade) — the system may already be healthy."
            echo ""
            echo "  Verify and re-validate:"
            echo "      nftban health                                   # check live four-axis health"
            # v1.222.1 Lane 4 (BUG-INSTALLER-FAILED-UNIT-REMEDIATION-HARDCODED-BOTSCAN):
            # render the ACTUAL failed unit(s) from the STRUCTURED install_state
            # (SERVICES_FAILED + attribution), never a hardcoded nftban-botscan.service.
            # Strict-mode-safe (E1a) + all-filtered truthful hint (E1b) — see helper above.
            _render_degraded_failed_units "$_install_state_file"
            echo "      /usr/lib/nftban/bin/nftban-installer --repair   # re-run post-install validation"
            echo "      nftban support                                  # capture diagnostic bundle (optional)"
            echo ""
            echo "  Note: --repair re-runs validation but does NOT clear a stale oneshot failed-state;"
            echo "        reset-failed is required only when the failure PRE-DATES this upgrade (predates=YES"
            echo "        above). A fresh run that still fails is a REAL failure — capture support."
            echo ""
            echo "  Kernel-state verification (trust but verify):"
            echo "      nft list tables"
            echo "      systemctl is-active nftband"
            echo "      cat /var/lib/nftban/state/install_state"
            echo ""
            _update_render_actionable_warnings "${FORENSIC_RUN_DIR:-}" "${_ilog_file:-}"
            _update_final_summary "DEGRADED" "$current_version" "$new_version" "$_update_duration" "$_summary_warnings" "DEGRADED" \
                "FAIL" "review / repair (see above)" "YES (kernel firewall may be active)"
            return 1
            ;;

        NOT_COMMITTED)
            # v1.230.0 P0-D2: this arm is now reached by POSITIVE ASSERTION —
            # every readable install_state literal that is not COMMITTED, whether
            # this build recognises it or not. It replaces the glob
            # the start-anchored FAILED-prefix glob, which so
            # did NOT match INSTALL_FAILED (nor UNINSTALL_*, RESTORE_*, the
            # intermediate FILES_INSTALLED/SWITCH_COMPLETE literals a killed
            # installer leaves behind, nor any literal a future Go release adds):
            # all of those reached the legacy `*)` green arm, which wrote history
            # "success" and DELETED state/update_failed. That arm is gone.
            _update_log ERROR "=== Update FAILED: v${current_version} → v${new_version} (${_update_duration}s); install_state=${_installer_state} ==="
            _update_write_history "$current_version" "$new_version" "install_fail" "$install_type" "$_update_duration"

            local _failure_reason
            _failure_reason=$(grep -m1 '^FAILURE_REASON=' "$_install_state_file" 2>/dev/null | cut -d= -f2- || echo "")

            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Update did NOT complete: v$current_version → v$new_version"
            echo "  install_state: ${_installer_state}${_verdict_unknown_note}"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            if [[ -n "$_failure_reason" ]]; then
                echo "  Reason: $_failure_reason"
                echo ""
            fi
            # v1.230.0 P0-D4: state + when, ENFORCEMENT truth stated SEPARATELY from
            # TRANSACTION truth, the cause in one line, the exact recovery command,
            # and the reboot warning. Never a bare verdict word.
            if declare -F nftban_render_install_transaction_truth >/dev/null 2>&1; then
                nftban_render_install_transaction_truth "$_install_state_file" \
                    "unchanged by this verdict — check it with 'nftban health'; an active firewall is NOT evidence this upgrade completed" || true
                echo ""
            fi
            echo "  See the installer output above for the canonical recovery path."
            # v1.234.0: the installer's persisted RECOVERY_CLASS is the ONLY recovery
            # authority for this state (the 'Recovery:' line above renders it). A blanket
            # `--repair` hint here contradicted "Do NOT use --repair" for FAILED_REBUILD.
            echo "  Other commands:"
            echo "      nftban update rollback                          # restore previous version"
            echo "      nftban support                                  # diagnostic bundle"
            echo ""
            _update_render_actionable_warnings "${FORENSIC_RUN_DIR:-}" "${_ilog_file:-}"
            _update_final_summary "FAILED" "$current_version" "$new_version" "$_update_duration" "$_summary_warnings" "FAILED" \
                "FAIL" "recover as described above"
            return 2
            ;;

        APPLIED_UNVERIFIED)
            # v1.232.2 (BUG-UPDATE-APPLY-CAN-COMMIT-WITHOUT-CONVERGENCE-VERDICT).
            #
            # ⛔ NOT success, NOT failure, NOT indeterminate. Each of those three
            # would be a false statement here:
            #   success       — nothing observed that this transaction converged;
            #   failure       — the mutation applied and the validator passed;
            #   indeterminate — the outcome IS known, and the state file says so.
            #
            # Like the FAILED arm it writes NO success history row and does NOT
            # delete state/update_failed, and it returns non-zero. Unlike it, the
            # operator is not sent to roll back.
            _update_log WARN "=== Update APPLIED (convergence not certified): v${current_version} → v${new_version} (${_update_duration}s); install_state=${_installer_state} ==="
            _update_write_history "$current_version" "$new_version" "applied_unverified" "$install_type" "$_update_duration"

            local _conv_verdict
            _conv_verdict=$(grep -m1 '^CONVERGENCE_VERIFIED=' "$_install_state_file" 2>/dev/null | cut -d= -f2- || echo "")
            [[ -n "$_conv_verdict" ]] || _conv_verdict="(absent)"

            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Update APPLIED — convergence not certified"
            echo "  v$current_version → v$new_version"
            echo "  install_state: ${_installer_state}   CONVERGENCE_VERIFIED: ${_conv_verdict}"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "  The new files are installed and the validator passed."
            echo "  This run did NOT verify that the running firewall matches them."
            echo ""
            if declare -F nftban_render_install_transaction_truth >/dev/null 2>&1; then
                nftban_render_install_transaction_truth "$_install_state_file" \
                    "unchanged by this verdict — check it with 'nftban health'; an active firewall is NOT evidence this upgrade converged" || true
                echo ""
            fi
            echo "  See the installer output above for its RECOVERY_CLASS line — it is"
            echo "  the authority on which recovery mechanism applies to this state."
            echo ""
            _update_render_actionable_warnings "${FORENSIC_RUN_DIR:-}" "${_ilog_file:-}"
            _update_final_summary "APPLIED_UNVERIFIED" "$current_version" "$new_version" "$_update_duration" "$_summary_warnings" "UNVERIFIED" \
                "UNVERIFIED" "follow the RECOVERY_CLASS line of the installer"
            # 14 matches the installer's ExitAppliedUnverified. The same outcome
            # carries the same number on both planes — and 14 is the lowest value
            # free in BOTH exit-code namespaces (installer 0-10, update 0-3/10-13).
            return 14
            ;;

        INDETERMINATE)
            # v1.230.0 P0-D2: no readable INSTALL_STATE. THE OUTCOME OF THIS
            # TRANSACTION IS UNKNOWN, which is neither success nor failure — so
            # this arm asserts neither. Critically it does NOT write history as
            # "success" and does NOT delete state/update_failed; the pre-v1.230.0
            # code reached the legacy green arm here (an absent file defaulted to
            # COMMITTED) and did both.
            _update_log WARN "=== Update outcome INDETERMINATE: v${current_version} → v${new_version} (${_update_duration}s); ${_indet_why} ==="
            _update_write_history "$current_version" "$new_version" "indeterminate" "$install_type" "$_update_duration"

            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  Update outcome INDETERMINATE: v$current_version → v$new_version"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            if declare -F nftban_render_install_transaction_truth >/dev/null 2>&1; then
                nftban_render_install_transaction_truth "$_install_state_file" \
                    "unchanged by this verdict — check it with 'nftban health'; an active firewall is NOT evidence this upgrade completed" || true
            fi
            echo ""
            echo "  Reason: ${_indet_why}"
            echo "  This run cannot claim the upgrade succeeded and does not claim it failed."
            echo "  Re-establish the transaction record before treating the host as upgraded:"
            echo "      /usr/lib/nftban/bin/nftban-installer --repair   # re-runs post-install validation and rewrites install_state"
            echo "      nftban support                                  # diagnostic bundle"
            echo ""
            _update_render_actionable_warnings "${FORENSIC_RUN_DIR:-}" "${_ilog_file:-}"
            _update_final_summary "INDETERMINATE" "$current_version" "$new_version" "$_update_duration" "$_summary_warnings" "INDETERMINATE" \
                "UNKNOWN" "re-establish the install record (see above)"
            # ⛔ rc=3 IS THE CONTRACT, NOT A SPARE NUMBER. See the OWNER RULING in
            # this function's header: INDETERMINATE must stay distinct from the FAIL
            # codes (1 and 2). Do not renumber it and do not merge this arm into one
            # of them — non-zero already makes it non-success for every caller.
            return 3
            ;;

    esac
}

_cmd_update_recommit() {
    # v1.198.1 PR-B (D-V198-STICKY-DEGRADED-NO-RECOMMIT-PATH): official,
    # restart-free recompute of a stale DEGRADED install_state. Delegates to
    # `nftban-installer --revalidate`, which re-runs ONLY the live post-install
    # assertions and re-writes install_state — no package install, no firewall
    # render, no daemon restart. install_state goes COMMITTED only when every
    # live assertion passes; a real remaining failure leaves it DEGRADED (no
    # masking). This is the supported way to clear a stale DEGRADED marker once
    # the underlying cause (e.g. a pre-existing systemd failed-state latch) is
    # resolved — replacing manual edits of the machine-written state file.

    if [[ $EUID -ne 0 ]]; then
        _update_log ERROR "PolicyKit/polkit authorization failed or insufficient privileges"
        _update_log INFO "Hint: run this command from a root shell; membership of the nftban group is not enough."
        return 1
    fi

    local installer="/usr/lib/nftban/bin/nftban-installer"
    if [[ ! -x "$installer" ]]; then
        _update_log ERROR "nftban-installer not found at $installer — cannot recommit"
        return 1
    fi

    _update_log INFO "Recomputing install_state from live post-install assertions (no install, no daemon restart)..."
    "$installer" --revalidate
    local rc=$?
    case $rc in
        0) _update_log OK "install_state recommitted: COMMITTED" ;;
        1) _update_log WARN "install_state remains DEGRADED — live assertions still failing (see above); not masking a real failure" ;;
        5) _update_log WARN "Not recommitted: the installer gives the reason above" ;;
        *) _update_log ERROR "recommit failed (installer exit $rc)" ;;
    esac
    return $rc
}

# v1.241: the steps of 'update repair' are about packages. They say nothing about the firewall, so a
# clean result is reported only after the validator read the kernel.
_update_repair_summary() { # $1 = 1: an immutable flag was not set again
    local rc=0
    nftban firewall validate &>/dev/null || rc=$?
    _update_repair_record "$rc" "${1:-0}"
}

# v1.242: the record of the installer says whether the last installation or update finished. 0 = finished,
# the firewall check passed ($1 = 0) and every flag is set again ($2 = 0). 1 = finished in part, not
# finished, or not known: the text says which, with the reason and one next step, whatever $1 and $2 are.
_update_repair_record() {
    local fw="the firewall check passed" flag="${2:-0}"
    [[ "$1" -eq 0 ]] || fw="the firewall check did not pass (exit $1)"
    local f="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" class="" state="" why="" ver=""
    if declare -F nftban_install_state_classify >/dev/null 2>&1; then
        class="$(nftban_install_state_classify "$f")" || class=""
        state="$(nftban_install_state_field "$f" INSTALL_STATE)" || state=""
        why="$(nftban_install_state_field "$f" FAILURE_REASON)" || why=""
        ver="$(nftban_install_state_field "$f" INSTALL_VERSION)" || ver=""
        ver="${ver#v}"; ver="${ver%%[-~+]*}"
    fi
    # A finished record of another version: the installer of this package ended before it wrote its own.
    [[ "$class" != COMMITTED || -z "${_IC_RECORD:-}" || "$ver" == "$_IC_RECORD" ]] || class=OTHER_VERSION
    case "$class:$state" in
        COMMITTED:*)
            if [[ "$1" -ne 0 ]]; then
                echo "  Package repair finished, but $fw."
                echo "  The state and the reason:   nftban status"
                echo "  To load missing rules:      /usr/lib/nftban/bin/nftban-installer --repair"
            elif [[ "$flag" -ne 0 ]]; then
                echo "  Repair is not complete: the installation is finished and $fw, but the protection of a file was not set again."
                echo "  Next: see the message about chattr above."
            else
                echo "  Package repair finished. The firewall check passed."
                return 0
            fi
            return 1 ;;
        NOT_COMMITTED:APPLIED_UNVERIFIED)
            if [[ "$1" -eq 0 ]]; then echo "  Finished in part: the firewall works, the update was not confirmed."
            else echo "  Not finished: the update was applied and not confirmed, and $fw."; fi
            echo "  State: $state. Reason: ${why:-not recorded}" ;;
        NOT_COMMITTED:DEGRADED)
            if [[ "$1" -eq 0 ]]; then echo "  Finished in part: the firewall works, but the last installation ended with warnings."
            else echo "  Not finished: the last installation ended with warnings, and $fw."; fi
            echo "  State: $state. Reason: ${why:-not recorded}" ;;
        NOT_COMMITTED:*)
            if [[ "$1" -eq 0 ]]; then echo "  Not finished: the firewall check passed, but the last installation or update stopped ($state)."
            else echo "  Not finished: the last installation or update stopped ($state), and $fw."; fi
            echo "  Reason: ${why:-not recorded}" ;;
        OTHER_VERSION:*)
            echo "  Not known: $fw, but the last finished installation is NFTBan ${ver:-without a version}, the package is $_IC_RECORD."
            echo "  Record: $f" ;;
        *)
            echo "  Not known: $fw, and there is no usable record of the last installation."
            echo "  Record: $f"
            [[ -z "$why" ]] || echo "  Reason: $why" ;;
    esac
    [[ "$flag" -eq 0 ]] || echo "  Also: the protection of a file was not set again; see the message about chattr above."
    # The class that the installer wrote decides. Without one, only the package step makes a new record.
    if [[ "$class" == NOT_COMMITTED && "$(nftban_install_recovery_class "$f")" == REPAIR ]]; then
        echo "  Next: remove the cause, then: /usr/lib/nftban/bin/nftban-installer --repair"
    elif [[ -n "${_IC_MGR:-}" ]]; then
        echo "  Next: install the same package again; this writes a new record:"
        echo "    $(_install_package_step "$_IC_RECORD")"
    else
        echo "  Next: run the installation from the source again; this writes a new record."
    fi
    return 1
}

# _dpkg_lock_holder — prints "process NAME, pid N" when another process holds a dpkg lock; 1 when none does.
# Read from /proc/locks: no helper program is needed, and the lock files are never touched.
_dpkg_lock_holder() {
    local f ino pid name
    for f in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock; do
        ino="$(stat -c %i "$f" 2>/dev/null)" || continue
        pid="$(awk -v i="$ino" '{ n = split($6, a, ":") } $4 == "WRITE" && a[n] == i { p = $5 } END { print p }' "${NFTBAN_PROC_LOCKS:-/proc/locks}" 2>/dev/null)" || pid=""
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        name="$(cat "/proc/$pid/comm" 2>/dev/null)" || name=""
        printf 'process %s, pid %s' "${name:-unknown}" "$pid"
        return 0
    done
    return 1
}

# _repair_next_steps — the steps that finish the installation, by what is wrong with it (_IC_*). A package
# that is not configured gets the same steps that the package itself prints (packaging/deb/postinst).
_repair_next_steps() {
    local class=""
    if [[ "$_IC_FILES" != "$_IC_RECORD" ]]; then
        echo "  Next: install the package again:"
        echo "    $(_install_package_step "$_IC_RECORD")"
        return 0
    fi
    class="$(sed -n '/^RECOVERY_CLASS=/{s///p;q;}' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state" 2>/dev/null)" || class=""
    echo "  Next: remove the cause that is named above, then:"
    if [[ "$class" == REPAIR ]]; then
        echo "    1. /usr/lib/nftban/bin/nftban-installer --repair"
        echo "    2. dpkg --configure -a"
    else
        echo "    dpkg --configure -a"
    fi
}

_cmd_update_repair() {
    # Finish an interrupted NFTBan installation: package state and NFTBan-owned immutable flags.
    # v1.242 (owner 2026-12-26): it never restores a backup. That put old program files over a new
    # package, also on a healthy host where only another package was broken or dpkg was busy. Going
    # back to a backup is 'nftban rollback'.

    # Check root
    if [[ $EUID -ne 0 ]]; then
        _update_log ERROR "PolicyKit/polkit authorization failed or insufficient privileges"
        _update_log INFO "Hint: run this command from a root shell; membership of the nftban group is not enough."
        return 1
    fi

    _update_log INFO "Starting nftban repair..."
    echo ""

    local repair_status=0 has_dpkg=0 holder="" ic=0 others=""
    if command -v dpkg &>/dev/null; then has_dpkg=1; fi

    if [[ $has_dpkg -eq 1 ]] && holder="$(_dpkg_lock_holder)"; then
        _update_log ERROR "The package manager is busy ($holder). Nothing was changed."
        _update_log INFO "Wait until it has finished, then run again: nftban update repair"
        return 1
    fi

    # Step 1: v1.234 — refuse on restrictions NFTBan does not own; unlock only
    # NFTBan-owned +i (re-locked at the end of repair).
    echo "  [1/3] Checking immutable/read-only restrictions..."
    if ! _remove_immutable_flags; then
        _update_log ERROR "Repair refused: see the restricted paths above (nothing was changed)"
        return 1
    fi

    # Step 2: finish what dpkg has open. The result is read from the package in step 3: a first try
    # that failed, or another broken package, is not a failure of NFTBan.
    echo ""
    echo "  [2/3] Finishing open package steps..."
    if [[ $has_dpkg -eq 1 ]]; then
        _fix_broken_dpkg || true
        # v1.241: confdef+confold — an edited conffile is kept, no prompt
        if dpkg --force-confdef --force-confold --configure -a 2>&1 | while read -r line; do echo "    $line"; done; then
            _update_log OK "dpkg configure completed"
        else
            _update_log WARN "dpkg configure had issues"
        fi
    else
        _update_log INFO "Not a dpkg-based system, no open package steps"
    fi

    # Step 3: what is installed now?
    echo ""
    echo "  [3/3] Checking the NFTBan package and its files..."
    _install_consistent || ic=$?
    case "$ic" in
        0) _update_log OK "NFTBan $_IC_FILES: the package is configured, and the program files are of the same version" ;;
        1) _update_log ERROR "NFTBan is not completely installed: $_IC_WHY"; repair_status=1 ;;
        *) _update_log INFO "NFTBan is not installed from a package; no package check" ;;
    esac
    if [[ $has_dpkg -eq 1 ]]; then
        others="$(dpkg-query -W -f='${db:Status-Abbrev}|${Package}\n' 2>/dev/null \
            | awk -F'|' '(substr($1,2,1) !~ /[icn]/ || substr($1,3,1) == "R") && $2 != "nftban-core" { printf "%s%s", s, $2; s = ", " }')" || others=""
        if [[ -n "$others" ]]; then
            _update_log WARN "Other packages are not completely installed: $others. This is not a fault of NFTBan; see: dpkg --audit"
        fi
    fi

    local flag=0
    _restore_owned_immutable_flags || flag=1

    # Summary
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    if [[ $repair_status -eq 0 ]]; then
        _update_repair_summary "$flag" || repair_status=1
    else
        echo "  Repair is not complete"
        [[ $ic -ne 1 ]] || _repair_next_steps
        echo "  No backup was restored."
        echo "  Do not use --force-all / --nodeps: they hide the failure instead of fixing it."
    fi
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    return $repair_status
}

_cmd_update_history() {
    # Show update history from JSON state file
    local history_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-history.json"

    if [[ ! -f "$history_file" ]]; then
        echo "  No update history found."
        echo "  History is recorded after the first update using v1.60.1+."
        return 0
    fi

    # JSON output mode
    if [[ "${NFTBAN_JSON:-}" == "true" ]]; then
        cat "$history_file"
        return 0
    fi

    # Human-readable output
    echo "  UPDATE HISTORY (last 9)"
    echo "  ────────────────────────────────────────────────────"

    if ! command -v jq &>/dev/null; then
        echo "  (jq not available — showing raw JSON)"
        echo ""
        cat "$history_file"
        return 0
    fi

    local count
    # single integer for single/appended arrays; strip/default guards the `[[ -eq 0 ]]`.
    count=$(jq -s 'add // [] | length' "$history_file" 2>/dev/null || true)
    count=${count//[^0-9]/}; count=${count:-0}

    if [[ "$count" -eq 0 ]]; then
        echo "  (empty)"
        return 0
    fi

    jq -r '.[] | "  \(.timestamp)  \(.from) → \(.to)  \(.status)  \(.type)  \(.duration_s)s"' "$history_file" 2>/dev/null
    echo ""
    echo "  Entries: $count"
    echo "  File: $history_file"
    echo "  JSON: nftban update history --json"
    echo ""
}

_cmd_update_preflight() {
    # Pre-flight checks for auto-update — ALL hard gates
    # Returns: 0=all pass, 1=blocked (with reason)
    local _pf_fail=0 _pf_count=0 _pf_pass=0

    _pf_check() {
        _pf_count=$(( _pf_count + 1 ))
        local label="$1" result="$2"
        if [[ "$result" == "PASS" ]]; then
            _pf_pass=$(( _pf_pass + 1 ))
            echo "  [PASS] PF${_pf_count}: $label"
        elif [[ "$result" == "WARN" ]]; then
            _pf_pass=$(( _pf_pass + 1 ))
            echo "  [WARN] PF${_pf_count}: $label"
        else
            _pf_fail=1
            echo "  [FAIL] PF${_pf_count}: $label"
        fi
    }

    echo ""
    echo "  UPDATE PREFLIGHT (10 checks)"
    echo "  ────────────────────────────────────────────────────"

    # Load config (grep-based, not source)
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/update.conf"
    local config_local="${config_file}.local"
    local _auto_enabled="false"
    if [[ -f "$config_local" ]]; then
        local _val
        _val=$(grep -E '^\s*NFTBAN_UPDATE_AUTO_ENABLED=' "$config_local" 2>/dev/null | tail -1 | sed 's/.*="\?\([^"]*\)"\?.*/\1/') || true
        [[ -n "$_val" ]] && _auto_enabled="$_val"
    fi
    if [[ "$_auto_enabled" != "true" && -f "$config_file" ]]; then
        local _val
        _val=$(grep -E '^\s*NFTBAN_UPDATE_AUTO_ENABLED=' "$config_file" 2>/dev/null | tail -1 | sed 's/.*="\?\([^"]*\)"\?.*/\1/') || true
        [[ -n "$_val" ]] && _auto_enabled="$_val"
    fi

    # PF1: Auto-update enabled
    if [[ "$_auto_enabled" == "true" ]]; then
        _pf_check "Auto-update enabled" "PASS"
    else
        _pf_check "Auto-update enabled (current: $_auto_enabled)" "FAIL"
    fi

    # PF2: Cache fresh (<48h)
    local cache_file="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/update_available.json"
    local _cache_fresh="FAIL"
    if [[ -f "$cache_file" ]]; then
        local _cache_mtime _now _cache_age
        _now=$(date +%s)
        _cache_mtime=$(stat -c %Y "$cache_file" 2>/dev/null || echo "0")
        _cache_age=$(( _now - _cache_mtime ))
        if [[ $_cache_age -lt 172800 ]]; then
            _cache_fresh="PASS"
        fi
    fi
    if [[ "$_cache_fresh" == "PASS" ]]; then
        _pf_check "Cache fresh ($(( _cache_age / 3600 ))h old)" "PASS"
    else
        _pf_check "Cache missing or stale (run: nftban update check --cache)" "FAIL"
    fi

    # PF3: Eligible in cache
    local _eligible="false"
    if [[ -f "$cache_file" ]]; then
        if command -v jq &>/dev/null; then
            _eligible=$(jq -r '.eligible // false' "$cache_file" 2>/dev/null || echo "false")
        else
            _eligible=$(grep -o '"eligible":[a-z]*' "$cache_file" 2>/dev/null | head -1 | sed 's/.*://') || true
        fi
    fi
    [[ "$_eligible" == true || "$_eligible" == false ]] || _eligible="not readable"
    if [[ "$_eligible" == "true" ]]; then
        _pf_check "Cache shows eligible update" "PASS"
    else
        _pf_check "Cache shows not eligible (eligible=$_eligible)" "FAIL"
    fi

    # PF4: nftables authority
    if command -v nft &>/dev/null; then
        if nft list tables 2>/dev/null | grep >/dev/null 2>&1 nftban; then
            _pf_check "nftables authority: nftban table present" "PASS"
        else
            _pf_check "nftables authority: nftban table not found" "FAIL"
        fi
    else
        _pf_check "nftables authority: nft command not available" "FAIL"
    fi

    # PF5: SSH port in service ports (V121 dual-surface — D-NONDEFAULT-SSH-PORT-CONFIG-DRIFT-001)
    if command -v nft &>/dev/null; then
        # v1.145 PR-B: check EVERY detected SSH port (union), not just one.
        local _ssh_port _ssh_ports_all
        local _tbl_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
        local _tbl_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
        _ssh_ports_all=$(_update_detect_ssh_port)
        while IFS= read -r _ssh_port; do
            [[ "$_ssh_port" =~ ^[0-9]+$ ]] || continue
            local _ssh_kernel=0
            nft list set ${_tbl_v4} tcp_ports_in 2>/dev/null | grep >/dev/null 2>&1 "\\b${_ssh_port}\\b" && _ssh_kernel=1
            nft list set ${_tbl_v6} tcp_ports_in 2>/dev/null | grep >/dev/null 2>&1 "\\b${_ssh_port}\\b" && _ssh_kernel=1
            local _ssh_durable=0
            if [[ -f /etc/nftban/nftban.conf.local ]] && \
               grep -qE "^[[:space:]]*TCP_PORTS_IN=[^#]*\\b${_ssh_port}\\b" /etc/nftban/nftban.conf.local 2>/dev/null; then
                _ssh_durable=1
            elif [[ -f /etc/nftban/nftban.conf.local ]] && \
                 grep -qE "^[[:space:]]*SSH_PORT=[\"']?${_ssh_port}\\b" /etc/nftban/nftban.conf.local 2>/dev/null && \
                 grep -qE "\\b${_ssh_port}\\b" /etc/nftban/generated/nftban-boot.nft 2>/dev/null; then
                _ssh_durable=1
            fi
            if [[ $_ssh_kernel -eq 1 && $_ssh_durable -eq 1 ]]; then
                _pf_check "SSH port ${_ssh_port} in service ports (kernel + durable config)" "PASS"
            elif [[ $_ssh_kernel -eq 1 && $_ssh_durable -eq 0 ]]; then
                _pf_check "SSH port ${_ssh_port}: kernel YES, durable config NO — fix nftban.conf.local before next reload" "WARN"
            else
                _pf_check "SSH port ${_ssh_port} NOT in service ports" "FAIL"
            fi
        done <<< "$_ssh_ports_all"
    else
        _pf_check "SSH port check: nft not available" "FAIL"
    fi

    # PF6: Config validation
    if command -v nftban &>/dev/null; then
        if nftban config validate --quiet 2>/dev/null; then
            _pf_check "Config validation passed" "PASS"
        else
            _pf_check "Config validation failed" "FAIL"
        fi
    else
        _pf_check "Config validation: nftban command not available" "FAIL"
    fi

    # PF7: No active lock
    if [[ -f "$UPDATE_LOCK_FILE" ]]; then
        if command -v fuser &>/dev/null; then
            if fuser "$UPDATE_LOCK_FILE" &>/dev/null 2>&1; then
                _pf_check "Update lock: active (another update running)" "FAIL"
            else
                _pf_check "Update lock: stale file (will be overridden)" "WARN"
            fi
        else
            _pf_check "Update lock: file exists, cannot verify holder (fuser unavailable)" "FAIL"
        fi
    else
        _pf_check "No active update lock" "PASS"
    fi

    # PF8: Load average acceptable
    local _load_thresh="${NFTBAN_UPDATE_SKIP_HIGH_LOAD:-4.0}"
    if [[ "$_load_thresh" != "0" ]]; then
        local _load_avg
        _load_avg=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "0")
        local _is_high=0
        if command -v bc &>/dev/null; then
            _is_high=$(echo "$_load_avg > $_load_thresh" | bc -l 2>/dev/null || echo "0")
        else
            _is_high=$(awk -v load="$_load_avg" -v thresh="$_load_thresh" 'BEGIN { print (load > thresh) ? 1 : 0 }')
        fi
        if [[ "$_is_high" == "1" ]]; then
            _pf_check "Load average ${_load_avg} > threshold ${_load_thresh}" "FAIL"
        else
            _pf_check "Load average ${_load_avg} <= ${_load_thresh}" "PASS"
        fi
    else
        _pf_check "Load check disabled" "PASS"
    fi

    # PF9: Circuit breaker clear
    local _fail_marker="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/update_failed"
    local _cooldown="${NFTBAN_UPDATE_FAILURE_COOLDOWN:-604800}"
    local _marker_age
    if [[ "$_cooldown" != "0" ]] && _marker_age=$(_update_failed_marker_age "$_fail_marker"); then
        if [[ $_marker_age -lt $_cooldown ]]; then
            _pf_check "Circuit breaker active (failure ${_marker_age}s ago, cooldown ${_cooldown}s)" "FAIL"
        else
            _pf_check "Circuit breaker: marker expired" "PASS"
        fi
    else
        _pf_check "Circuit breaker clear" "PASS"
    fi

    # PF10: Memory pressure (v1.240 OPEN_ROLLOUT_MEMORY_PRESSURE_PREFLIGHT_SCOPE). The update
    # unpacks a package and restarts the services; on a host without swap an OOM kill during
    # that step is the risk. WARN only (never blocks); the threshold is the watchdog's own
    # memory WARNING percentage (NFTBAN_WATCHDOG_MEM_WARNING, default 80).
    local _mem_warn="${NFTBAN_WATCHDOG_MEM_WARNING:-80}" _mk _mv _mrest
    local _mem_total=0 _mem_avail=-1 _swap_total=0
    [[ "$_mem_warn" =~ ^[0-9]+$ ]] || _mem_warn=80
    if [[ -r /proc/meminfo ]]; then
        while IFS=': ' read -r _mk _mv _mrest; do
            case "$_mk" in
                MemTotal)     _mem_total="${_mv//[^0-9]/}" ;;
                MemAvailable) _mem_avail="${_mv//[^0-9]/}" ;;
                SwapTotal)    _swap_total="${_mv//[^0-9]/}" ;;
            esac
        done < /proc/meminfo
    fi
    if [[ ${_mem_total:-0} -gt 0 && ${_mem_avail:--1} -ge 0 ]]; then
        local _mem_used_pct=$(( (_mem_total - _mem_avail) * 100 / _mem_total ))
        local _swap_txt="swap $(( ${_swap_total:-0} / 1024 )) MiB"
        [[ ${_swap_total:-0} -eq 0 ]] && _swap_txt="no swap"
        if [[ $_mem_used_pct -ge $_mem_warn ]]; then
            _pf_check "Memory ${_mem_used_pct}% used (>= ${_mem_warn}%), $(( _mem_avail / 1024 )) MiB available, ${_swap_txt}: the package step may be OOM-killed" "WARN"
        else
            _pf_check "Memory ${_mem_used_pct}% used, $(( _mem_avail / 1024 )) MiB available, ${_swap_txt}" "PASS"
        fi
    else
        _pf_check "Memory: not measured (/proc/meminfo has no MemTotal/MemAvailable)" "WARN"
    fi

    # Summary
    echo ""
    echo "  Result: ${_pf_pass}/${_pf_count} checks passed"
    if [[ $_pf_fail -ne 0 ]]; then
        echo "  Status: BLOCKED — resolve failures before auto-apply"
        echo ""
        return 1
    else
        echo "  Status: READY for auto-apply"
        echo ""
        return 0
    fi
}

_cmd_update_verify() {
    # Post-update verification (standalone)
    # The checks are the _vf_check calls below. Their number is printed only in the result line,
    # where it is counted: a number in the title or the help was wrong as soon as VF7 was added.
    # Supports: --expected VERSION for exact match

    local expected_version=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --expected) expected_version="${2:-}"; shift 2 || { echo "ERROR: --expected requires a version" >&2; return 1; } ;;
            *) shift ;;
        esac
    done

    echo ""
    echo "  POST-UPDATE VERIFICATION"
    echo "  ────────────────────────────────────────────────────"

    local _vf_fail=0 _vf_count=0 _vf_pass=0

    _vf_check() {
        _vf_count=$(( _vf_count + 1 ))
        local label="$1" result="$2"
        if [[ "$result" == "PASS" ]]; then
            _vf_pass=$(( _vf_pass + 1 ))
            echo "  [PASS] VF${_vf_count}: $label"
        elif [[ "$result" == "WARN" ]]; then
            _vf_pass=$(( _vf_pass + 1 ))
            echo "  [WARN] VF${_vf_count}: $label"
        else
            _vf_fail=1
            echo "  [FAIL] VF${_vf_count}: $label"
        fi
    }

    # VF1: nftables authority
    if command -v nft &>/dev/null; then
        if nft list tables 2>/dev/null | grep >/dev/null 2>&1 nftban; then
            _vf_check "nftables authority: nftban table present" "PASS"
        else
            _vf_check "nftables authority: nftban table not found" "FAIL"
        fi
    else
        _vf_check "nftables authority: nft command not available" "FAIL"
    fi

    # VF2: SSH port in service ports (V121 dual-surface — D-NONDEFAULT-SSH-PORT-CONFIG-DRIFT-001)
    if command -v nft &>/dev/null; then
        local _ssh_port _ssh_ports_all
        local _tbl_v4="${NFTBAN_TABLE_IPV4:-ip nftban}"
        local _tbl_v6="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
        _ssh_ports_all=$(_update_detect_ssh_port)
        # Each port alone: joined in one pattern, a missing port was not seen.
        while IFS= read -r _ssh_port; do
            [[ "$_ssh_port" =~ ^[0-9]+$ ]] || continue
            local _ssh_kernel=0
            nft list set ${_tbl_v4} tcp_ports_in 2>/dev/null | grep >/dev/null 2>&1 "\\b${_ssh_port}\\b" && _ssh_kernel=1
            nft list set ${_tbl_v6} tcp_ports_in 2>/dev/null | grep >/dev/null 2>&1 "\\b${_ssh_port}\\b" && _ssh_kernel=1
            local _ssh_durable=0
            if [[ -f /etc/nftban/nftban.conf.local ]] && \
               grep -qE "^[[:space:]]*TCP_PORTS_IN=[^#]*\\b${_ssh_port}\\b" /etc/nftban/nftban.conf.local 2>/dev/null; then
                _ssh_durable=1
            elif [[ -f /etc/nftban/nftban.conf.local ]] && \
                 grep -qE "^[[:space:]]*SSH_PORT=[\"']?${_ssh_port}\\b" /etc/nftban/nftban.conf.local 2>/dev/null && \
                 grep -qE "\\b${_ssh_port}\\b" /etc/nftban/generated/nftban-boot.nft 2>/dev/null; then
                _ssh_durable=1
            fi
            if [[ $_ssh_kernel -eq 1 && $_ssh_durable -eq 1 ]]; then
                _vf_check "SSH port ${_ssh_port} in service ports (kernel + durable config)" "PASS"
            elif [[ $_ssh_kernel -eq 1 && $_ssh_durable -eq 0 ]]; then
                _vf_check "SSH port ${_ssh_port}: kernel YES, durable config NO — lockout risk on next reload/reboot" "WARN"
            else
                _vf_check "SSH port ${_ssh_port} NOT in service ports — lockout risk" "FAIL"
            fi
        done <<< "$_ssh_ports_all"
    else
        _vf_check "SSH port check: nft not available" "FAIL"
    fi

    # VF3: Health check
    local _health_exit=0
    # v1.240: read-only protection truth (exit 0 protected/idle/converging, 1 degraded, 2 down);
    # the --auto-heal it used to pass was ignored, so the check names what it is.
    nftban health check --cache-status &>/dev/null || _health_exit=$?
    if [[ $_health_exit -eq 0 ]]; then
        _vf_check "nftban health check: exit 0 (protected, idle or converging)" "PASS"
    elif [[ $_health_exit -eq 1 ]]; then
        _vf_check "nftban health check: exit 1 (degraded)" "WARN"
    else
        _vf_check "nftban health check: exit $_health_exit (down, or the truth could not be collected)" "FAIL"
    fi

    # VF4: Daemon responsive
    if systemctl list-unit-files nftband.service &>/dev/null 2>&1; then
        if systemctl is-active --quiet nftband.service 2>/dev/null; then
            _vf_check "Daemon nftband.service: active" "PASS"
        else
            _vf_check "Daemon nftband.service: not active" "FAIL"
        fi
    else
        _vf_check "Daemon nftband.service: not installed (optional)" "PASS"
    fi

    # VF5: VERSION present + valid
    local _cur_ver
    _cur_ver=$(_get_current_version)
    if [[ -z "$_cur_ver" || "$_cur_ver" == "unknown" ]]; then
        _vf_check "VERSION: not found or unknown" "FAIL"
    elif ! [[ "$_cur_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        _vf_check "VERSION: invalid format '$_cur_ver'" "FAIL"
    elif [[ -n "$expected_version" ]]; then
        if [[ "$_cur_ver" == "$expected_version" ]]; then
            _vf_check "VERSION: $_cur_ver matches expected $expected_version" "PASS"
        else
            _vf_check "VERSION: $_cur_ver does not match expected $expected_version" "FAIL"
        fi
    else
        _vf_check "VERSION: $_cur_ver (valid)" "PASS"
    fi
    # The package record alone does not say which files are installed.
    local _ic_rc=0
    _install_consistent || _ic_rc=$?
    if [[ $_ic_rc -eq 1 ]]; then
        _vf_check "installation: $_IC_WHY. Install the package again: $(_install_package_step "$_IC_RECORD")" "FAIL"
    elif [[ $_ic_rc -eq 0 ]]; then
        _vf_check "installation: package record and program files are both $_IC_FILES" "PASS"
    fi

    # VF6: Invariant validator
    if command -v nftban &>/dev/null; then
        local _inv_exit=0
        nftban firewall validate &>/dev/null || _inv_exit=$?
        if [[ $_inv_exit -eq 0 ]]; then
            _vf_check "Invariant validator passed" "PASS"
        else
            _vf_check "Invariant validator: errors (exit $_inv_exit)" "FAIL"
        fi
    else
        _vf_check "Invariant validator: nftban command not available" "FAIL"
    fi

    # VF7: THE INSTALLER'S OWN VERDICT.
    # v1.229.14. Observed on 2 of 9 production hosts during the v1.229.13 rollout: the
    # installer wrote INSTALL_STATE=FAILED_REBUILD / INSTALL_VERIFIED=NO and `nftban update`
    # correctly exited 2 — yet THIS verifier reported 6/6 VERIFIED, because not one check
    # consulted the record the installer had just written. A verifier that ignores the
    # authority's own terminal verdict is not verifying; it is guessing and agreeing.
    local _vf_state_file="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/install_state"
    if [[ -f "$_vf_state_file" ]]; then
        local _vf_istate
        _vf_istate=$(grep -m1 '^INSTALL_STATE=' "$_vf_state_file" 2>/dev/null | cut -d= -f2- || true)
        # v1.241 (D12-B): a COMMITTED record of another version is not a verdict on the installed
        # one. Package installs only (a source build stamp may differ from VERSION). The age of a
        # same-version record cannot be judged here: this command has no update start time.
        local _vf_iver="" _vf_itype=""
        _vf_iver=$(grep -m1 '^INSTALL_VERSION=' "$_vf_state_file" 2>/dev/null | cut -d= -f2- || true)
        _vf_itype=$(_detect_install_type)
        if [[ "$_vf_istate" == "COMMITTED" && -n "$_vf_iver" && "$_vf_iver" != "$_cur_ver" \
              && ( "$_vf_itype" == "rpm" || "$_vf_itype" == "deb" ) ]]; then
            _vf_istate="STALE_RECORD"
        fi
        case "$_vf_istate" in
            STALE_RECORD)
                _vf_check "installer verdict: the record is for v${_vf_iver}, installed is v${_cur_ver} — the installer did not record a commit of the installed version. Recover with: nftban update force" "FAIL" ;;
            COMMITTED|"")
                _vf_check "installer verdict: ${_vf_istate:-none recorded} (no terminal failure)" "PASS" ;;
            # UX-13d (v1.241): the old "Recover with: nftban firewall rebuild" was wrong:
            # a rebuild never rewrites install_state, so this check kept failing on re-run.
            # The recovery depends on the state (FAILED_REBUILD must NOT use --repair), so it
            # is not chosen here: 'nftban status' prints the installer's RECOVERY_CLASS block
            # (nftban_render_install_transaction_truth) whenever the state is not COMMITTED.
            *)
                _vf_check "installer verdict: $_vf_istate — the installer did NOT commit this version. 'nftban status' shows the recovery for this state ('Install transaction' block); then re-run this verification" "FAIL" ;;
        esac
    else
        _vf_check "installer verdict: no state file (older install)" "PASS"
    fi

    # Summary
    echo ""
    echo "  Result: ${_vf_pass}/${_vf_count} checks passed"
    if [[ $_vf_fail -ne 0 ]]; then
        echo "  Status: VERIFICATION FAILED"

        # B2: Auto-rollback if in auto-apply context (systemd ExecStartPost)
        if [[ "${NFTBAN_UPDATE_AUTO_CONTEXT:-}" == "true" ]]; then
            echo ""
            echo "  Auto-apply context detected — triggering rollback..."
            if declare -f _do_rollback >/dev/null 2>&1; then
                local _rb_rc=0
                _do_rollback 2>&1 | while IFS= read -r line; do
                    echo "    $line"
                done || _rb_rc=$?
                # Check rollback result
                if [[ $_rb_rc -eq 3 ]]; then
                    echo "  Rollback: files restored, package not finished — a person must do the step named above"
                elif [[ $_rb_rc -ne 0 ]]; then
                    echo "  Rollback: NOT done (reason above) — manual intervention required"
                elif command -v nft &>/dev/null && nft list tables 2>/dev/null | grep >/dev/null 2>&1 nftban; then
                    echo "  Rollback: firewall authority restored"
                else
                    echo "  Rollback: firewall authority NOT restored — manual intervention required"
                fi
            else
                echo "  Rollback: _do_rollback not available"
            fi
        fi

        # Write failure marker (circuit breaker)
        local _fail_marker="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/update_failed"
        mkdir -p "$(dirname "$_fail_marker")" 2>/dev/null || true
        nftban_put_line "$_fail_marker" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" 027 || true

        echo ""
        return 1
    else
        echo "  Status: VERIFIED"
        echo ""
        return 0
    fi
}

_cmd_update_auto_apply() {
    # Self-validates cache then applies update
    # Does NOT assume preflight was run — self-sufficient safety

    local cache_file="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/update_available.json"

    # v1.242 (OBS-UPDATE-APPLY-HAS-NO-MASTER-SWITCH-GATE): an unattended update installs nothing on
    # a host where the administrator switched NFTBan off. An unreadable or invalid switch refuses.
    local _sw=0
    declare -F nftban_is_enabled >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
    if declare -F nftban_is_enabled >/dev/null 2>&1; then nftban_is_enabled || _sw=$?; else _sw=2; fi
    case "$_sw" in
        0) ;;
        1) _update_log INFO "NFTBan is switched off on this server: automatic update not applied. To update by hand: nftban update"
           return 0 ;;
        *) _update_log ERROR "The NFTBan main switch (NFTBAN_ENABLED) is not readable or not valid: automatic update not applied"
           return 1 ;;
    esac

    echo ""
    _update_log INFO "Auto-apply: validating cache..."

    # 1. Cache file exists
    if [[ ! -f "$cache_file" ]]; then
        _update_log ERROR "No cache file found. Run: nftban update check --cache"
        return 1
    fi

    # 2. Cache fresh (<48h)
    local _now _cache_mtime _cache_age
    _now=$(date +%s)
    _cache_mtime=$(stat -c %Y "$cache_file" 2>/dev/null || echo "0")
    _cache_age=$(( _now - _cache_mtime ))
    if [[ $_cache_age -ge 172800 ]]; then
        _update_log ERROR "Cache stale ($(( _cache_age / 3600 ))h old). Run: nftban update check --cache"
        return 1
    fi

    # 3. Parse cache
    local _eligible="" _target="" _reason=""
    if command -v jq &>/dev/null; then
        _eligible=$(jq -r '.eligible // false' "$cache_file" 2>/dev/null || echo "false")
        _target=$(jq -r '.latest // ""' "$cache_file" 2>/dev/null || echo "")
        _reason=$(jq -r '.reason // ""' "$cache_file" 2>/dev/null || echo "")
    else
        _eligible=$(grep -o '"eligible":[a-z]*' "$cache_file" 2>/dev/null | head -1 | sed 's/.*://') || true
        _target=$(grep -o '"latest":"[^"]*"' "$cache_file" 2>/dev/null | head -1 | sed 's/.*:"//;s/"//') || true
        _reason=$(grep -o '"reason":"[^"]*"' "$cache_file" 2>/dev/null | head -1 | sed 's/.*:"//;s/"//') || true
    fi

    # v1.242: only text in the form that `update check --cache` writes is used and printed
    [[ "$_reason" =~ ^[[:alnum:]_]{1,64}$ ]] || _reason=""
    [[ "$_target" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || _target=""

    # 3. Eligible
    if [[ "$_eligible" != "true" ]]; then
        _update_log ERROR "Not eligible for auto-update (reason: ${_reason:-unknown})"
        return 1
    fi

    # 4. Target version present and valid
    if [[ -z "$_target" ]]; then
        _update_log ERROR "No valid target version in the cache. Run: nftban update check --cache"
        return 1
    fi

    # 5. Current version < target version
    local _live_current
    _live_current=$(_get_current_version)
    if [[ "$_live_current" == "$_target" ]]; then
        _update_log INFO "Already up to date: v${_live_current}"
        return 0
    fi
    # v1.240 (OPEN_UPDATE_AUTO_APPLY_STALE_CACHE_DOWNGRADE_GUARD): the comment above said
    # "current < target" but only equality was tested, so a cache written before a newer
    # release was installed (still inside the 48h window) installed the OLDER release.
    # X.Y.Z is compared numerically; a target that is not newer is never installed here.
    if [[ "$_live_current" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        local _c1="${BASH_REMATCH[1]}" _c2="${BASH_REMATCH[2]}" _c3="${BASH_REMATCH[3]}"
        local _t1="" _t2="" _t3="" _newer=0
        IFS=. read -r _t1 _t2 _t3 <<< "$_target"
        if (( 10#$_t1 != 10#$_c1 )); then
            _newer=$(( 10#$_t1 > 10#$_c1 ))
        elif (( 10#$_t2 != 10#$_c2 )); then
            _newer=$(( 10#$_t2 > 10#$_c2 ))
        else
            _newer=$(( 10#$_t3 > 10#$_c3 ))
        fi
        if [[ $_newer -ne 1 ]]; then
            _update_log WARN "Cached target v${_target} is not newer than installed v${_live_current}: nothing to apply, no downgrade. Refresh the cache: nftban update check --cache"
            return 0
        fi
    fi

    _update_log INFO "Auto-apply: v${_live_current} → v${_target}"

    # 6. Set auto-apply context for verify-triggered rollback
    export NFTBAN_UPDATE_AUTO_CONTEXT="true"

    # 7. Call main update
    _cmd_update_main "github" "$_target"
    return $?
}

# _update_args_ok <subcommand> [args...]: v1.241 an argument that the subcommand does not use is refused
# before anything is downloaded or replaced. 'update github --dryrun' skipped the unknown option and ran
# a real update. rc 0 = go on, 1 = refused (reason on stderr), 2 = help was asked for.
_update_args_ok() {
    local sub="$1" arg pos="" bad=""
    shift
    for arg in "$@"; do
        case "$sub:$arg" in
            *:--json|*:-j|*:--plain|*:--quiet) ;;
            *:help|*:--help|*:-h) return 2 ;;
            github:rollback|github:--rollback|git:rollback|git:--rollback|local:rollback|local:--rollback) return 0 ;;
            github:--force|github:-f|github:force|github:reinstall|github:--skip-checksum|github:repair|github:--repair|github:fix|github:list|github:--list) ;;
            git:--force|git:-f|git:force|git:reinstall|git:repair|git:--repair|git:fix|git:list|git:--list) ;;
            local:--force|local:-f|local:force|local:reinstall|local:repair|local:--repair|local:fix|local:list|local:--list) ;;
            github:-*|git:-*|local:-*) bad="$arg"; break ;;
            github:*|git:*|local:*) if [[ -n "$pos" ]]; then bad="$arg"; break; fi; pos="$arg" ;;
            *) bad="$arg"; break ;;
        esac
    done
    [[ -n "$bad" ]] || return 0
    {
        echo "ERROR: unexpected argument for 'nftban update ${sub}': '${bad//[^[:print:]]/?}'"
        echo "No changes were made."
        echo "  Show the forms:      nftban update help"
        echo "  Check for a release: nftban update check"
    } >&2
    return 1
}

_cmd_update_help() {
    cat << EOF
NFTBan Update - Multi-source update system

USAGE:
    nftban update [COMMAND] [OPTIONS]

COMMANDS:
    (none)              Auto-detect install type and update from appropriate source
    check               Check if updates are available (no changes)
    check --cache       Check + write eligibility cache for auto-apply
    status              Show current installation information
    github [VERSION]    Update from GitHub releases (RPM/DEB packages)
    git [BRANCH]        Update from git repository (requires git install)
    local PATH          Install from local directory path
    force               Force reinstall/update (fixes dpkg, removes immutable flags).
                        Also --force. Installs the package again when its version is
                        already installed; success only when files were replaced
    rollback            Restore previous version from backup (fixes dpkg first)
    repair              Finish an interrupted install (dpkg state, immutable flags).
                        Restores no backup; that is 'nftban rollback'
    recommit            Recompute a stale DEGRADED install_state from live post-install
                        assertions (no install/restart); → COMMITTED only if all pass
    list                List available backups
    history             Show update history (last 9 updates, --json supported)
    auto [ACTION]       Manage auto-update timer (enable|disable|status)
                        Requires --email for enable (mandatory notification)
    preflight           Validate system readiness for auto-update (10 checks)
    verify              Post-update verification: firewall, SSH port, health, daemon, version
    verify --expected V Verify and confirm VERSION matches V exactly
    auto-apply          Install from cached eligibility (self-validates)
    help                Show this help message

AUTOMATED UPDATE WORKFLOW:
    1. check --cache     Discover updates, write eligibility cache
    2. preflight         Validate system readiness (10 checks)
    3. auto-apply        Install from cached eligibility
    4. verify            Confirm post-update health

AUTO-DETECTION:
    The update command automatically detects your install type:
    - RPM package  → Downloads from GitHub releases (dnf/yum compatible)
    - DEB package  → Downloads from GitHub releases (apt compatible)
    - Git install  → Runs git pull + install.sh
    - Unknown      → Attempts GitHub release download

EXAMPLES:
    # Standard update (auto-detect)
    nftban update

    # Check for updates only
    nftban update check

    # Show current install info
    nftban update status

    # Force GitHub release update
    nftban update github

    # Update to specific version
    nftban update github 1.3.0

    # Update from git repository
    nftban update git
    nftban update git develop

    # Install from local path
    nftban update local /home/user/nftban

    # Force reinstall (fixes dpkg state, removes immutable flags, forces overwrite)
    nftban update force

    # Finish an interrupted install (package state, NFTBan immutable flags; restores no backup)
    # Exit code: 0 = finished; 1 = finished in part, not finished or not known (the text says which)
    nftban update repair

    # Rollback to previous version (fixes dpkg state first)
    nftban update rollback

    # List available backups
    nftban update list

    # Show update history
    nftban update history
    nftban update history --json

    # Enable weekly auto-updates (uses global NFTBAN_MAIL_RECIPIENT if set)
    nftban update auto enable

    # Enable with specific email
    nftban update auto enable --email admin@example.com

    # Enable using panel admin email (auto-detect)
    nftban update auto enable --email panel

    # Check auto-update status
    nftban update auto status

    # Disable auto-updates
    nftban update auto disable

AUTO-UPDATE:
    v1.71.0: Split into two systemd units for privilege separation:
      nftban-update-check.timer   Daily 03:30 — unprivileged, writes cache only
      nftban-update-apply.timer   Weekly Sun 04:00 — privileged, gated by preflight+verify

    The check timer is off on a fresh install (opt-in); an upgrade keeps its
    state. Enable only the check: nftban timers enable nftban-update-check.timer
    (it never enables the apply timer). The manual check, nftban update check,
    works either way.
    The apply timer must be enabled explicitly with notification email:
      nftban update auto enable --email admin@example.com
    Known limitation: the automatic installation does not complete; the installed
    version stays as it is. The daily update check works. To install a new
    version, run: nftban update

    Email is resolved in order:
      1. --email argument (explicit)
      2. NFTBAN_UPDATE_NOTIFY_EMAIL in update.conf
      3. NFTBAN_MAIL_RECIPIENT in mail.conf (global email)
      4. Panel admin email (if --email panel)

    Configuration: /etc/nftban/conf.d/update.conf
    Logs: ${NFTBAN_LOG_DIR}/update.log
          journalctl -u nftban-update-check.service  (daily check)
          journalctl -u nftban-update-apply.service  (auto-apply)

CONFIGURATION:
    File: /etc/nftban/update.conf

    NFTBAN_UPDATE_SOURCE="auto"        # auto, github, git
    NFTBAN_GIT_REPO="/opt/nftban"      # Git repository path
    NFTBAN_GIT_BRANCH="main"           # Git branch to track
    NFTBAN_UPDATE_BACKUP_COUNT=3       # Number of backups to keep

CTRL+C / INTERRUPTION:
    Do NOT interrupt 'nftban update' with Ctrl+C once package installation
    has started. dpkg/rpm transactions interrupted mid-install can leave
    the package manager in a broken state requiring manual recovery
    ('dpkg --configure -a' on Debian/Ubuntu; 'dnf clean all' on RPM).
    If an update appears stuck, prefer waiting and inspecting logs at
    journalctl -u nftban-update-apply.service first.

REQUIRES:
    Elevated privileges for mutating subcommands:
      'update', 'update github', 'update git', 'update local',
      'update force', 'update rollback', 'update repair',
      'update auto-apply'.

    Users in the nftban group may be authorized through PolicyKit/polkit
    rules for supported NFTBan operations.

    Read-only subcommands do not require elevated privileges:
      'update check', 'update status', 'update list',
      'update history', 'update preflight', 'update verify'.

EXIT CODES:
    0  Success
    1  Update/install failed
    2  PolicyKit/polkit authorization failed or insufficient privileges
    3  Configuration error

SEE ALSO:
    nftban version             # Show current installed NFTBan version
    nftban version --update    # Check GitHub for newer version (read-only;
                               # equivalent to \`nftban update check\` for
                               # discovery purposes, does not install)
    nftban update check        # Check if an update is available (no changes)

NOTES:
    --dry-run is NOT supported on \`nftban update\`. (\`nftban ban --dry-run\`
    is supported; that asymmetry is intentional — update mutations span
    package-manager transactions where dry-run cannot be safely simulated
    end-to-end.) To preview available versions without installing, run:
        nftban update check       # is an update available?
        nftban update list        # list backups (post-update rollback targets)
        nftban update status      # current install info
    (v1.144.0 PR-B UX-C5; operator decision SELECT_V1_144_UX_C5_SHAPE=document.)

EOF
}

# =============================================================================
# AUTO-UPDATE MANAGEMENT
# =============================================================================

_cmd_update_auto() {
    # Manage auto-update timer
    # Usage: nftban update auto [enable|disable|status] [--email EMAIL]

    local action="${1:-status}"
    local email_arg=""

    # Parse arguments
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            enable|disable|status)
                action="$1"
                shift
                ;;
            --email|-e)
                email_arg="${2:-}"
                shift 2 || { echo "ERROR: --email requires an argument" >&2; return 1; }
                ;;
            *)
                shift
                ;;
        esac
    done

    case "$action" in
        enable)
            _update_auto_enable "$email_arg"
            ;;
        disable)
            _update_auto_disable
            ;;
        status)
            _update_auto_status
            ;;
        *)
            echo "Usage: nftban update auto [enable|disable|status] [--email EMAIL]" >&2
            echo "" >&2
            echo "  enable                            Enable (uses global NFTBAN_MAIL_RECIPIENT)" >&2
            echo "  enable --email user@example.com   Enable with specific email" >&2
            echo "  enable --email panel              Enable using panel admin email" >&2
            echo "  disable                           Disable auto-updates" >&2
            echo "  status                            Show current status" >&2
            echo "" >&2
            echo "Email is resolved in order: --email arg > update.conf > mail.conf (global)" >&2
            return 1
            ;;
    esac
}

_update_auto_enable() {
    # Enable auto-update timer
    # REQUIRES: Valid notification email configured
    # Args: $1 = email (optional, overrides config)
    #
    # Email resolution order:
    #   1. --email argument (explicit override)
    #   2. NFTBAN_UPDATE_NOTIFY_EMAIL from update.conf
    #   3. NFTBAN_MAIL_RECIPIENT from mail.conf (global email)
    #   4. Panel admin email detection (if --email panel)

    local email_override="$1"
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/update.conf"
    local config_local="${config_file}.local"
    local mail_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf"
    local mail_config_local="${mail_config}.local"


    # Check root
    if [[ $EUID -ne 0 ]]; then
        _update_log ERROR "PolicyKit/polkit authorization failed or insufficient privileges"
        _update_log INFO "Hint: run this command from a root shell; membership of the nftban group is not enough. Then: nftban update auto enable --email EMAIL"
        return 1
    fi

    # Load update config
    source "$config_file" 2>/dev/null || true
    # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
    declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
    _source_local "$config_local"

    # Load mail config for global recipient
    source "$mail_config" 2>/dev/null || true
    _source_local "$mail_config_local"

    # Email resolution: override -> update config -> global mail recipient
    local notify_email="${email_override:-${NFTBAN_UPDATE_NOTIFY_EMAIL:-${NFTBAN_MAIL_RECIPIENT:-}}}"
    local resolved_email=""
    local email_source=""

    if [[ -z "$notify_email" ]]; then
        _update_log ERROR "Cannot enable auto-update: No notification email configured"
        echo ""
        echo "  Configure email using one of these methods:" >&2
        echo "    nftban update auto enable --email user@example.com" >&2
        echo "    nftban update auto enable --email panel   # Use panel admin email" >&2
        echo "" >&2
        echo "  Or set a global email in /etc/nftban/conf.d/mail.conf:" >&2
        echo "    NFTBAN_MAIL_RECIPIENT=\"admin@example.com\"" >&2
        return 1
    elif [[ "$notify_email" == "panel" ]]; then
        email_source="panel detection"
        # Load panel common module for email detection
        local panel_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_panel_common.sh"
        if [[ -f "$panel_lib" ]]; then
            # shellcheck source=/dev/null
            source "$panel_lib" || return 1
        fi

        # Use panel admin email detection
        if declare -f nftban_panel_get_admin_email &>/dev/null; then
            resolved_email=$(nftban_panel_get_admin_email 2>/dev/null || echo "")
        fi

        if [[ -z "$resolved_email" ]]; then
            _update_log ERROR "Cannot detect panel admin email"
            _update_log INFO "No hosting panel detected or panel has no admin email configured"
            echo "  Please specify email manually: nftban update auto enable --email user@example.com" >&2
            return 1
        fi
        _update_log INFO "Using panel admin email: $resolved_email"
    else
        resolved_email="$notify_email"
        # Determine email source for logging
        if [[ -n "$email_override" ]]; then
            email_source="--email argument"
        elif [[ -n "${NFTBAN_UPDATE_NOTIFY_EMAIL:-}" ]]; then
            email_source="update.conf"
        elif [[ -n "${NFTBAN_MAIL_RECIPIENT:-}" ]]; then
            email_source="mail.conf (global)"
            _update_log INFO "Using global mail recipient: $resolved_email"
        else
            email_source="config"
        fi
    fi

    # Validate email format
    if ! [[ "$resolved_email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        _update_log ERROR "Invalid email format: $resolved_email"
        return 1
    fi

    # Update local config with resolved email and enable flag
    mkdir -p "$(dirname "$config_local")" 2>/dev/null || true

    # v1.242: only these two keys are written; every other line of the file stays.
    declare -F nftban_config_kv_set >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh" || return 1
    if [[ ! -f "$config_local" ]]; then
        printf '%s\n' "# NFTBan Auto-Update Local Configuration" "# Created by: nftban update auto enable" "" \
            > "$config_local" || return 1
        chmod 640 "$config_local" 2>/dev/null || true
        chown root:nftban "$config_local" 2>/dev/null || true
    fi
    if ! nftban_config_kv_set "$config_local" NFTBAN_UPDATE_AUTO_ENABLED "true" every \
        || ! nftban_config_kv_set "$config_local" NFTBAN_UPDATE_NOTIFY_EMAIL "$resolved_email" every; then
        _update_log ERROR "Auto-update settings NOT saved in $config_local; the timers were not changed"
        return 1
    fi

    _update_log OK "Configuration saved to: $config_local (email source: ${email_source})"

    # Enable and start timer
    _update_log INFO "Enabling systemd timer..."
    # Enable check timer (daily, read-only — always safe)
    systemctl enable --now nftban-update-check.timer 2>/dev/null || true
    # Enable apply timer (weekly, gated by preflight + verify)
    if systemctl enable --now nftban-update-apply.timer 2>/dev/null; then
        _update_log OK "Timer enabled"
    else
        _update_log WARN "Could not enable timer (systemd may not be available)"
        _update_log INFO "Timer will be enabled on next system reboot"
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Auto-update enabled"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  Schedule:          Weekly, Sunday 4:00 AM (with 30min jitter)"
    echo "  Notification:      $resolved_email"
    echo "  Config:            $config_local"
    echo "  Known limitation:  the automatic installation does not complete; the installed"
    echo "                     version stays as it is. The daily check works."
    echo "                     To install a new version: nftban update"

    # Show next run time if apply timer is active
    local next_run=""
    if systemctl is-active nftban-update-apply.timer &>/dev/null; then
        next_run=$(systemctl show nftban-update-apply.timer --property=NextElapseUSecRealtime --value 2>/dev/null || echo "")
        [[ -n "$next_run" ]] && echo "  Next apply:        $next_run" || true
    fi

    echo ""
    echo "  Check status:      nftban update auto status"
    echo "  View check logs:   journalctl -u nftban-update-check.service"
    echo "  View apply logs:   journalctl -u nftban-update-apply.service"
    echo ""
}

_update_auto_disable() {
    # Disable auto-update timer

    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/update.conf"
    local config_local="${config_file}.local"


    # Check root
    if [[ $EUID -ne 0 ]]; then
        _update_log ERROR "PolicyKit/polkit authorization failed or insufficient privileges"
        _update_log INFO "Hint: run this command from a root shell; membership of the nftban group is not enough."
        return 1
    fi

    # v1.230.0 PR-5c-B2: WRITE_SUCCESS != MUTATION_SUCCESS.
    # The previous form was an EXACT LITERAL sed guarded by `[[ -f "$config_local" ]]`:
    #     sed -i 's/NFTBAN_UPDATE_AUTO_ENABLED="true"/...="false"/' "$config_local"
    # It carried TWO independent silent drops, both measured:
    #   1. Value-form mismatch — `=true`, `='true'` and `= "true"` were all left
    #      UNCHANGED at rc=0 while the CLI still printed "Configuration updated".
    #   2. Missing target — when update.conf.local did not exist NOTHING was written at
    #      all, while the timers below were disabled anyway, leaving the durable split
    #      TIMERS OFF / CONFIG SAYS ENABLED. Any later path that re-derives timer state
    #      from configuration could then silently resume auto-update.
    # Both are replaced by the single set-or-append authority (PR-5c-A1), which appends
    # when the key is absent, REFUSES ambiguous cardinality, and re-reads the file to
    # verify REQUESTED == EFFECTIVE before reporting success.
    local _auto_disable_persisted=1
    declare -F nftban_config_kv_set >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh" 2>/dev/null || true
    if ! declare -F nftban_config_kv_set >/dev/null 2>&1; then
        _auto_disable_persisted=0
        _update_log ERROR "Mutation authority unavailable; auto-update state NOT persisted"
    else
        mkdir -p "$(dirname "$config_local")" 2>/dev/null || true
        [[ -f "$config_local" ]] || : > "$config_local"
        if nftban_config_kv_set "$config_local" NFTBAN_UPDATE_AUTO_ENABLED "false"; then
            _update_log OK "Configuration updated: $config_local"
        else
            _auto_disable_persisted=0
            _update_log ERROR "Auto-update state NOT persisted to $config_local"
        fi
    fi

    # Disable both update timers
    if systemctl disable --now nftban-update-apply.timer 2>/dev/null; then
        _update_log OK "Apply timer disabled"
    else
        _update_log INFO "Apply timer was not active"
    fi
    if systemctl disable --now nftban-update-check.timer 2>/dev/null; then
        _update_log OK "Check timer disabled"
    else
        _update_log INFO "Check timer was not active"
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Auto-update disabled"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  Re-enable with: nftban update auto enable --email EMAIL"
    echo ""
    # ⛔ The timers ARE still disabled when the persist fails: stopping auto-update is the
    # protective action the operator asked for, and skipping it would fail OPEN. The
    # failure is surfaced as a non-zero return so an inconsistent state is never
    # reported as success.
    [[ $_auto_disable_persisted -eq 1 ]] || return 1
}

_update_auto_status() {
    # Show auto-update status

    echo "AUTO-UPDATE STATUS"
    echo "════════════════════════════════════════════════════════════════"
    echo ""

    # Load config
    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/update.conf"
    local config_local="${config_file}.local"
    local mail_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf"
    local mail_config_local="${mail_config}.local"
    local enabled="false"
    local channel="stable"
    local notify_email=""
    local notify_success="true"
    local notify_failure="true"
    local log_file="${NFTBAN_LOG_DIR}/update.log"
    local email_source=""

    # Load update config
    if [[ -f "$config_file" ]]; then
        source "$config_file" || true
    fi
    if [[ -f "$config_local" ]]; then
        _source_local "$config_local"
    fi

    # Load mail config for global recipient fallback
    local global_mail_recipient=""
    if [[ -f "$mail_config" ]]; then
        source "$mail_config" || true
        global_mail_recipient="${NFTBAN_MAIL_RECIPIENT:-}"
    fi
    if [[ -f "$mail_config_local" ]]; then
        _source_local "$mail_config_local"
        global_mail_recipient="${NFTBAN_MAIL_RECIPIENT:-$global_mail_recipient}"
    fi

    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete, so the single central operator override is applied LAST:
    # BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay

    # ⛔ The two capture lines above are DELIBERATELY LEFT AS THEY WERE, and this third
    #    capture repeats the IDENTICAL "${VAR:-$prior}" cascade form. An earlier attempt
    #    replaced all three with a single post-transaction capture; that silently changed
    #    empty-value handling — with base="ops@example.com" and an empty module-local, the
    #    cascade keeps the base value while a bare capture yields "". What an empty value
    #    MEANS is owned by CONFIG-LOCAL-EMPTY-VALUE-SEMANTICS and must not be redefined here.
    #    Repeating the same cascade lets the central override win when it sets a NON-EMPTY
    #    value, and changes nothing otherwise.
    global_mail_recipient="${NFTBAN_MAIL_RECIPIENT:-$global_mail_recipient}"

    enabled="${NFTBAN_UPDATE_AUTO_ENABLED:-false}"
    channel="${NFTBAN_UPDATE_CHANNEL:-stable}"
    notify_email="${NFTBAN_UPDATE_NOTIFY_EMAIL:-}"
    notify_success="${NFTBAN_UPDATE_NOTIFY_SUCCESS:-true}"
    notify_failure="${NFTBAN_UPDATE_NOTIFY_FAILURE:-true}"
    log_file="${NFTBAN_UPDATE_LOG_FILE:-$log_file}"

    # Determine effective email and source
    if [[ -n "$notify_email" ]]; then
        email_source="update.conf"
    elif [[ -n "$global_mail_recipient" ]]; then
        notify_email="$global_mail_recipient"
        email_source="mail.conf (global)"
    fi

    # Timer status (split units: check + apply)
    local timer_active timer_enabled next_run last_run exit_code
    local check_timer_active check_timer_enabled
    check_timer_active=$(systemctl is-active nftban-update-check.timer 2>/dev/null || echo "inactive")
    check_timer_enabled=$(systemctl is-enabled nftban-update-check.timer 2>/dev/null || echo "disabled")
    timer_active=$(systemctl is-active nftban-update-apply.timer 2>/dev/null || echo "inactive")
    timer_enabled=$(systemctl is-enabled nftban-update-apply.timer 2>/dev/null || echo "disabled")

    # Configuration
    echo "  Configuration"
    echo "  ─────────────────────────────────────"
    if [[ "$enabled" == "true" ]]; then
        echo "  Config enabled:    YES"
    else
        echo "  Config enabled:    NO"
    fi
    echo "  Update channel:    $channel"
    if [[ -n "$notify_email" ]]; then
        echo "  Notify email:      $notify_email"
        [[ -n "$email_source" ]] && echo "  Email source:      $email_source"
    else
        echo "  Notify email:      (not configured)"
        echo "                     Set NFTBAN_MAIL_RECIPIENT in mail.conf or use --email"
    fi
    echo "  Notify success:    $notify_success"
    echo "  Notify failure:    $notify_failure"
    echo ""

    # Timer status (split units v1.71.0)
    echo "  Systemd Timers"
    echo "  ─────────────────────────────────────"
    echo "  Check timer:"
    if [[ "$check_timer_active" == "active" ]]; then
        echo "    Status:          ACTIVE (running)"
    else
        echo "    Status:          INACTIVE"
    fi
    echo "    Enabled:         $check_timer_enabled"
    if [[ "$check_timer_active" == "active" ]]; then
        local check_next
        check_next=$(systemctl show nftban-update-check.timer --property=NextElapseUSecRealtime --value 2>/dev/null || echo "")
        [[ -n "$check_next" ]] && echo "    Next check:      $check_next" || true
    fi
    echo ""
    echo "  Apply timer:"
    if [[ "$timer_active" == "active" ]]; then
        echo "    Status:          ACTIVE (running)"
    else
        echo "    Status:          INACTIVE"
    fi
    echo "    Enabled:         $timer_enabled"
    if [[ "$timer_active" == "active" ]]; then
        next_run=$(systemctl show nftban-update-apply.timer --property=NextElapseUSecRealtime --value 2>/dev/null || echo "")
        [[ -n "$next_run" ]] && echo "    Next apply:      $next_run" || true
    fi

    # Last run info from apply service
    if systemctl show nftban-update-apply.service &>/dev/null 2>&1; then
        last_run=$(systemctl show nftban-update-apply.service --property=ExecMainExitTimestamp --value 2>/dev/null || echo "")
        exit_code=$(systemctl show nftban-update-apply.service --property=ExecMainStatus --value 2>/dev/null || echo "")

        if [[ -n "$last_run" && "$last_run" != "n/a" ]]; then
            echo "    Last apply:      $last_run"
            case "$exit_code" in
                0) echo "    Last result:     SUCCESS (updated)" ;;
                1) echo "    Last result:     OK (no update needed)" ;;
                2) echo "    Last result:     FAILED" ;;
                *) [[ -n "$exit_code" ]] && echo "    Last exit code:  $exit_code" ;;
            esac
        fi
    fi
    echo ""

    # Config files
    echo "  Files"
    echo "  ─────────────────────────────────────"
    echo "  Config:            $config_file"
    [[ -f "$config_local" ]] && echo "  Local override:    $config_local"
    echo "  Log file:          $log_file"
    echo ""

    # Show recent log entries
    if [[ -f "$log_file" ]]; then
        echo "  Recent Log Entries"
        echo "  ─────────────────────────────────────"
        tail -5 "$log_file" 2>/dev/null | sed 's/^/  /' || echo "  (no entries)"
        echo ""
    fi

    # Show help if not enabled
    if [[ "$enabled" != "true" ]] || [[ "$timer_enabled" == "disabled" ]]; then
        echo "────────────────────────────────────────────────────────────────"
        echo "  To enable auto-updates:"
        echo "    nftban update auto enable --email admin@example.com"
        echo "    nftban update auto enable --email panel  # Use panel email"
        echo ""
    fi
}

_cmd_update_auto_run() {
    # Called by systemd timer - non-interactive update
    # Returns: 0=updated, 1=no update needed, 2=failed

    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/update.conf"
    local config_local="${config_file}.local"
    local mail_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/mail.conf"
    local mail_config_local="${mail_config}.local"
    local log_file="${NFTBAN_LOG_DIR}/update.log"

    # Load update config
    source "$config_file" 2>/dev/null || true
    _source_local "$config_local"

    # Load mail config for global email fallback
    source "$mail_config" 2>/dev/null || true
    _source_local "$mail_config_local"
    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. All base/module-local loads for this
    # transaction are complete and no value has been consumed yet, so the single central
    # operator override is applied LAST: BASE < MODULE_LOCAL < CENTRAL.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay

    log_file="${NFTBAN_UPDATE_LOG_FILE:-$log_file}"

    # Check if enabled
    if [[ "${NFTBAN_UPDATE_AUTO_ENABLED:-false}" != "true" ]]; then
        _update_log INFO "Auto-update disabled in config, skipping"
        return 1
    fi

    # Circuit breaker: skip if recent failure within cooldown period
    local _fail_marker="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/update_failed"
    local _cooldown="${NFTBAN_UPDATE_FAILURE_COOLDOWN:-604800}"
    local _marker_age
    if [[ "$_cooldown" != "0" ]] && _marker_age=$(_update_failed_marker_age "$_fail_marker"); then
        if [[ $_marker_age -lt $_cooldown ]]; then
            local _remaining=$(( _cooldown - _marker_age ))
            local _days=$(( _remaining / 86400 ))
            _update_log WARN "Circuit breaker active: previous update failed ${_marker_age}s ago (cooldown: ${_cooldown}s, ${_days}d remaining)"
            _update_log INFO "Clear manually: rm $_fail_marker"
            return 1
        else
            _update_log INFO "Circuit breaker: failure marker expired (${_marker_age}s > ${_cooldown}s), clearing"
            rm -f "$_fail_marker" 2>/dev/null || true
        fi
    fi

    # Resolve notification email (same chain as _update_auto_enable)
    # Priority: NFTBAN_UPDATE_NOTIFY_EMAIL -> NFTBAN_MAIL_RECIPIENT -> panel detection
    local resolved_email="${NFTBAN_UPDATE_NOTIFY_EMAIL:-${NFTBAN_MAIL_RECIPIENT:-}}"

    # Try panel detection as last resort
    if [[ -z "$resolved_email" ]]; then
        if declare -f nftban_panel_get_admin_email &>/dev/null; then
            resolved_email=$(nftban_panel_get_admin_email 2>/dev/null || echo "")
        fi
    fi

    # Check for notification email (mandatory)
    if [[ -z "$resolved_email" ]]; then
        _update_log ERROR "Auto-update requires notification email but none configured"
        _update_log INFO "Run: nftban update auto enable --email admin@example.com"
        return 2
    fi

    # Set the resolved email for use by _update_notify_email
    NFTBAN_UPDATE_NOTIFY_EMAIL="$resolved_email"

    # Check load average
    if [[ -n "${NFTBAN_UPDATE_SKIP_HIGH_LOAD:-}" && "${NFTBAN_UPDATE_SKIP_HIGH_LOAD}" != "0" ]]; then
        local load_avg
        load_avg=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "0")
        # Use bc for floating point comparison, fallback to awk if bc not available
        local is_high_load=0
        if command -v bc &>/dev/null; then
            is_high_load=$(echo "$load_avg > ${NFTBAN_UPDATE_SKIP_HIGH_LOAD}" | bc -l 2>/dev/null || echo "0")
        else
            is_high_load=$(awk -v load="$load_avg" -v thresh="${NFTBAN_UPDATE_SKIP_HIGH_LOAD}" 'BEGIN { print (load > thresh) ? 1 : 0 }')
        fi
        if [[ "$is_high_load" == "1" ]]; then
            _update_log WARN "Skipping update: load average $load_avg > ${NFTBAN_UPDATE_SKIP_HIGH_LOAD}"
            return 1
        fi
    fi

    _update_log INFO "=== Auto-update started ==="

    # Check for updates
    local current_version latest_version
    current_version=$(_get_current_version)
    latest_version=$(_get_latest_release)

    if [[ "$latest_version" == "unknown" ]]; then
        _update_log ERROR "Failed to check GitHub releases"
        _update_notify_email "failure" "$current_version" "unknown" "Failed to check GitHub for updates"
        return 2
    fi

    _update_log INFO "Current version: $current_version"
    _update_log INFO "Latest version:  $latest_version"

    if [[ "$current_version" == "$latest_version" ]]; then
        _update_log INFO "Already on latest version: $current_version"
        return 1
    fi

    # Channel check (stable = only patch versions)
    if [[ "${NFTBAN_UPDATE_CHANNEL:-stable}" == "stable" ]]; then
        local cur_major cur_minor lat_major lat_minor
        IFS='.' read -r cur_major cur_minor _ <<< "$current_version"
        IFS='.' read -r lat_major lat_minor _ <<< "$latest_version"

        if [[ "$cur_major" != "$lat_major" || "$cur_minor" != "$lat_minor" ]]; then
            _update_log INFO "New major/minor version available ($latest_version) but channel=stable, skipping"
            _update_log INFO "To update, run manually: nftban update"
            return 1
        fi
    fi

    _update_log INFO "Updating: $current_version -> $latest_version"

    # Store current version for rollback notification
    local pre_update_version="$current_version"

    # Perform update
    local update_result=0
    if _cmd_update_main "auto" "" 2>&1 | while IFS= read -r line; do
        _update_log INFO "$line"
    done; then
        update_result=0
    else
        update_result=$?
    fi

    # ⛔ v1.232.2: 14 (APPLIED_UNVERIFIED) IS NOT A FAILED UPDATE AND MUST NOT BE
    # ROLLED BACK. `set -Eeuo pipefail` is in force, so the pipeline above does
    # propagate _cmd_update_main's rc — which means a bare `-eq 0` test would send
    # this outcome down the else-arm, and NFTBAN_UPDATE_AUTO_ROLLBACK defaults to
    # true. That reverses a mutation that applied and validated, on the strength of
    # a MISSING PROOF rather than an observed failure.
    #
    #     AN OUTCOME THAT WAS NEVER VERIFIED IS NOT AN OUTCOME THAT FAILED.
    #
    # Handled before the success test so neither arm can claim it.
    if [[ $update_result -eq 14 ]]; then
        local new_version
        new_version=$(_get_current_version)
        _update_log WARN "Update APPLIED but convergence was not certified: $pre_update_version -> $new_version"
        _update_log WARN "  NOT rolling back: the files applied and the validator passed."
        _update_log WARN "  Run 'nftban health' and re-run the full update transaction to obtain a verdict."
        if [[ "${NFTBAN_UPDATE_NOTIFY_SUCCESS:-true}" == "true" ]]; then
            _update_notify_email "applied_unverified" "$pre_update_version" "$new_version" \
                "Update applied and validated; this transaction did not certify convergence"
        fi
        return 14
    fi

    if [[ $update_result -eq 0 ]]; then
        local new_version
        new_version=$(_get_current_version)
        _update_log OK "Update successful: $pre_update_version -> $new_version"

        # Send success notification if enabled
        if [[ "${NFTBAN_UPDATE_NOTIFY_SUCCESS:-true}" == "true" ]]; then
            _update_notify_email "success" "$pre_update_version" "$new_version"
        fi

        return 0
    else
        _update_log ERROR "Update failed"

        # Auto-rollback if enabled
        if [[ "${NFTBAN_UPDATE_AUTO_ROLLBACK:-true}" == "true" ]]; then
            _update_log WARN "Attempting auto-rollback..."
            local _rb_rc=0
            _do_rollback 2>&1 | while IFS= read -r line; do
                _update_log INFO "  $line"
            done || _rb_rc=$?
            if [[ $_rb_rc -eq 0 ]]; then
                _update_log OK "Rollback successful"
                _update_notify_email "failure" "$pre_update_version" "$latest_version" "Update failed, rolled back successfully"
            elif [[ $_rb_rc -eq 3 ]]; then
                _update_log WARN "Rollback not finished: the files of the old version are restored, the package is not (step above)"
                _update_notify_email "failure" "$pre_update_version" "$latest_version" "Update failed. The files of the old version are restored, but the package is not finished: a person must install the package of that version. The log and 'nftban status' name the step."
            else
                _update_log ERROR "Rollback failed!"
                _update_notify_email "failure" "$pre_update_version" "$latest_version" "Update failed and rollback also failed - manual intervention required"
            fi
        else
            _update_notify_email "failure" "$pre_update_version" "$latest_version" "Update failed"
        fi

        return 2
    fi
}

_update_notify_email() {
    # Send email notification about update status
    # Args: $1 = status (success|applied_unverified|failure)
    #       $2 = old_version
    #       $3 = new_version
    #       $4 = additional message (optional)

    local status="$1"
    local old_version="$2"
    local new_version="$3"
    local extra_msg="${4:-}"

    local recipient="${NFTBAN_UPDATE_NOTIFY_EMAIL:-}"
    [[ -z "$recipient" ]] && return 0

    local hostname_val
    hostname_val=$(hostname -f 2>/dev/null || hostname)

    local subject body

    if [[ "$status" == "success" ]]; then
        subject="[NFTBan] Update successful on $hostname_val"
        body="NFTBan auto-update completed successfully.

Server:   $hostname_val
Previous: v$old_version
Current:  v$new_version
Time:     $(date '+%Y-%m-%d %H:%M:%S %Z')

The update was applied automatically and all health checks passed.

View update log: ${NFTBAN_LOG_DIR}/update.log
View apply log: journalctl -u nftban-update-apply.service"
    elif [[ "$status" == "applied_unverified" ]]; then
        # ⛔ v1.232.2: its own message. The two existing arms are "successful" and
        # "FAILED", and this outcome is neither — sending either one would put a
        # false statement in an operator's inbox, which is the least recoverable
        # surface in the whole chain.
        subject="[NFTBan] Update APPLIED, convergence NOT certified on $hostname_val"
        body="NFTBan auto-update applied, but this transaction did not certify convergence.

Server:   $hostname_val
Previous: v$old_version
Current:  v$new_version
Time:     $(date '+%Y-%m-%d %H:%M:%S %Z')
${extra_msg:+
Details: $extra_msg}

WHAT THIS MEANS
  The new files are installed and the validator passed.
  This run did NOT verify that the running firewall matches them.
  Enforcement may well be correct — it has simply not been PROVEN by this run.

NOTHING WAS ROLLED BACK. The mutation applied; there is no failure to undo.

What to do:
  nftban health                 # current enforcement state
  nftban update                 # re-run the full transaction to obtain a verdict

View update log: ${NFTBAN_LOG_DIR}/update.log
View apply log: journalctl -u nftban-update-apply.service"
    else
        subject="[NFTBan] Update FAILED on $hostname_val"
        body="NFTBan auto-update failed!

Server:    $hostname_val
Attempted: v$old_version -> v$new_version
Time:      $(date '+%Y-%m-%d %H:%M:%S %Z')
${extra_msg:+
Details: $extra_msg}

Please check the server and review the logs:
  ${NFTBAN_LOG_DIR}/update.log
  journalctl -u nftban-update-apply.service

To manually update:
  nftban update

To rollback:
  nftban update rollback"
    fi

    # Load mail module if available
    local mail_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_mail.sh"
    if [[ -f "$mail_lib" ]]; then
        # shellcheck source=/dev/null
        source "$mail_lib" 2>/dev/null || true
    fi

    # A1 central-comms: send via the central authority's spool/retry variant. On failure the
    # notice is SPOOLED for later delivery — there is NO direct sendmail/mail side channel.
    if declare -f nftban_mail_send_with_retry &>/dev/null; then
        local old_html="${NFTBAN_MAIL_USE_HTML:-}"
        NFTBAN_MAIL_USE_HTML="NO"
        if nftban_mail_send_with_retry "$body" "$recipient" "$subject" 2>/dev/null; then
            _update_log INFO "Notification sent to: $recipient"
            NFTBAN_MAIL_USE_HTML="$old_html"
            return 0
        fi
        NFTBAN_MAIL_USE_HTML="$old_html"
        _update_log WARN "Central mail send failed for $recipient — spooled for retry (no direct fallback)"
        return 0
    fi

    _update_log WARN "Central mail authority unavailable — update notification not sent (no direct fallback)"
    return 1
}

# v1.241 UX-4 (UX-OPERATOR-IP-ONLY-SESSION-WHITELISTED-NO-PERMANENT-HINT): information
# only. The installer whitelists the operator's SSH address in 00-session.conf for
# 30 minutes (DefaultSessionWhitelistTTL); after that a detector can ban it. Say so
# once, with the permanent command. Never adds anything itself (owner: no automatic
# permanent admin whitelist). Silent when there is no SSH session address or the
# address already has a non-session whitelist entry.
_update_session_whitelist_hint() {
    local ip="${NFTBAN_OPERATOR_SESSION_IP:-}" d="${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d" f
    [[ -n "$ip" ]] || return 0
    for f in "$d"/*.conf; do
        [[ -f "$f" && "${f##*/}" != "00-session.conf" ]] || continue
        if grep -qE "^[[:space:]]*${ip//./\\.}([[:space:]]|#|$)" "$f" 2>/dev/null; then return 0; fi
    done
    echo "  ℹ️  Your SSH address ${ip} is whitelisted for 30 minutes only (update safety)."
    echo "      To keep it whitelisted: nftban whitelist add --static ${ip}"
    echo ""
    return 0
}

# =============================================================================
# MAIN ENTRY POINT
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_update="rollback"

nftban_cmd_update() {
    # v1.117 (registry option update.options.--panel-auto-takeover):
    # parse-and-forward to the installer via the env mirror that
    # cmd/nftban-installer/flags.go:141 already honors. install.sh
    # exec's the installer (install.sh:67) and inherits env, so this
    # works for every update path (github / git / local / package).
    # The flag is stripped from argv before the case dispatch so it
    # doesn't pollute version/branch/path subcommand parsers.
    #
    # v1.124 fix (BUG-B / V124_TAKEOVER_CLI_GUIDANCE_AND_WRAPPER_FIX):
    # This filter MUST run before `cmd="${1:-}"` extraction, otherwise
    # the bare form `nftban update --panel-auto-takeover` (no subcommand
    # between `update` and the flag) captures the flag as $cmd and falls
    # through to the "Unknown command" branch. dns2 migration evidence:
    # AUDIT_190_LIFECYCLE/DNS2_MIGRATION_EXECUTED_CLOSURE.md §4.2.
    local _filtered_args=()
    for arg in "$@"; do
        if [[ "$arg" == "--panel-auto-takeover" ]]; then
            export NFTBAN_PANEL_AUTO_TAKEOVER=1
        else
            _filtered_args+=("$arg")
        fi
    done
    if [[ ${#_filtered_args[@]} -lt $# ]]; then
        set -- "${_filtered_args[@]}"
    fi

    local cmd="${1:-}"
    shift || true

    # Check for --json flag in remaining args (v1.19.13)
    for arg in "$@"; do
        if [[ "$arg" == "--json" || "$arg" == "-j" ]]; then
            export NFTBAN_JSON="true"
        fi
    done

    # v1.167 PR-2 (C) UX-C5 flag-parity: `--dry-run` is intentionally NOT
    # supported on `nftban update` (the help NOTES section documents the
    # asymmetry — package-manager transactions cannot be safely simulated
    # end-to-end). Before subcommand dispatch, catch `--dry-run` in any
    # position (bare `nftban update --dry-run` captures it as $cmd; a
    # trailing `nftban update auto --dry-run` lands in "$@") and emit the
    # canonical 3-line ERROR/Hint/Run via _v144_error_with_hint instead of
    # routing it to the generic "Unknown command" path. rc=1.
    if [[ "$cmd" == "--dry-run" ]] || printf '%s\n' "$@" | grep -qx -- '--dry-run'; then
        _v144_error_with_hint \
            "--dry-run is not supported for 'nftban update'" \
            "package transactions cannot be safely simulated" \
            "nftban update check"
        return 1
    fi

    # v1.120 (D-UPDATE-OPERATOR-SELF-BAN-GAP-001): capture the operator's
    # SSH peer IP from $SSH_CLIENT and propagate it to the installer via
    # the env mirror NFTBAN_OPERATOR_SESSION_IP. The installer's
    # phaseConfigure auto-seeds /etc/nftban/whitelist.d/00-session.conf
    # with a bounded TTL so the operator does not self-ban during update.
    # The capture is best-effort and skipped silently for non-SSH invocations
    # (cron, systemd, local console). install.sh exec's the installer and
    # inherits env, so this works across all update paths.
    if [[ -z "${NFTBAN_OPERATOR_SESSION_IP:-}" ]]; then
        # v1.242: also when sudo removed SSH_CLIENT (lib/ssh_admin_port_guard.sh).
        local _op_ip=""
        # shellcheck source=/dev/null
        _op_ip="$(source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_admin_port_guard.sh" 2>/dev/null && nftban_ssh_active_admin_ip)" || _op_ip=""
        [[ -z "$_op_ip" ]] || export NFTBAN_OPERATOR_SESSION_IP="$_op_ip"
    fi

    case "$cmd" in
        github|git|local|force|--force|reinstall|repair|--repair|fix|recommit|--recommit|revalidate)
            local _uargs=0
            _update_args_ok "$cmd" "$@" || _uargs=$?
            if [[ $_uargs -eq 2 ]]; then _cmd_update_help; return 0; fi
            [[ $_uargs -eq 0 ]] || return 1
            ;;
    esac

    case "$cmd" in
        check|--check|-c)
            _cmd_update_check "$@"
            ;;
        status|--status|-s)
            _cmd_update_status
            ;;
        github)
            # Parse flags and version argument
            # v1.19.28 fix: intercept subcommand words so they are not used as version
            local version_arg=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --force|-f) _NFTBAN_UPDATE_FORCE=1; shift ;;
                    --skip-checksum) _NFTBAN_UPDATE_SKIP_CHECKSUM=1; shift ;;
                    force|reinstall)
                        _NFTBAN_UPDATE_FORCE=1
                        _NFTBAN_UPDATE_SKIP_CHECKSUM=1
                        shift ;;
                    repair|--repair|fix)
                        _cmd_update_repair; return $? ;;
                    rollback|--rollback)
                        # v1.139.2: pass "$@" so _do_rollback's help-guard sees --help/-h/help
                        shift; _do_rollback "$@"; return $? ;;
                    list|--list)
                        _list_backups; return $? ;;
                    -*) shift ;;  # output flags only: _update_args_ok refused the others
                    *) version_arg="$1"; shift ;;
                esac
            done
            _cmd_update_main "github" "$version_arg"
            ;;
        git)
            # Parse flags and branch argument
            # v1.19.28 fix: intercept subcommand words so they are not used as branch
            local branch_arg=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --force|-f) _NFTBAN_UPDATE_FORCE=1; shift ;;
                    force|reinstall)
                        _NFTBAN_UPDATE_FORCE=1; shift ;;
                    repair|--repair|fix)
                        _cmd_update_repair; return $? ;;
                    rollback|--rollback)
                        # v1.139.2: pass "$@" so _do_rollback's help-guard sees --help/-h/help
                        shift; _do_rollback "$@"; return $? ;;
                    list|--list)
                        _list_backups; return $? ;;
                    -*) shift ;;
                    *) branch_arg="$1"; shift ;;
                esac
            done
            _cmd_update_main "git" "$branch_arg"
            ;;
        local)
            # Parse flags and path argument
            # v1.19.28 fix: intercept subcommand words so they are not used as path
            local path_arg=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --force|-f) _NFTBAN_UPDATE_FORCE=1; shift ;;
                    force|reinstall)
                        _NFTBAN_UPDATE_FORCE=1; shift ;;
                    repair|--repair|fix)
                        _cmd_update_repair; return $? ;;
                    rollback|--rollback)
                        # v1.139.2: pass "$@" so _do_rollback's help-guard sees --help/-h/help
                        shift; _do_rollback "$@"; return $? ;;
                    list|--list)
                        _list_backups; return $? ;;
                    -*) shift ;;
                    *) path_arg="$1"; shift ;;
                esac
            done
            _cmd_update_main "local" "$path_arg"
            ;;
        force|--force|reinstall)
            _NFTBAN_UPDATE_FORCE=1
            # v1.241: the lock file is never removed here. A leftover file does not block (the kernel
            # drops the flock with its holder); the former fuser check removed a LIVE lock where
            # fuser cannot run, and two updaters then ran together.
            _cmd_update_main "auto" ""
            ;;
        repair|--repair|fix)
            _cmd_update_repair
            ;;
        recommit|--recommit|revalidate)
            # v1.198.1 PR-B: restart-free recompute of a stale DEGRADED
            # install_state → COMMITTED via nftban-installer --revalidate.
            _cmd_update_recommit
            ;;
        rollback|--rollback|-r)
            # v1.139.2: pass "$@" so _do_rollback's help-guard sees --help/-h/help.
            # Prior to v1.139.2, `nftban rollback --help` executed a real rollback
            # because args were not parsed at any dispatcher site. The guard is
            # defended-in-depth: implemented in _do_rollback itself so all four
            # entry points (this one + the github/git/local sub-modes) are safe.
            _do_rollback "$@"
            ;;
        list|--list|-l)
            _list_backups
            ;;
        history|--history)
            _cmd_update_history
            ;;
        auto)
            _cmd_update_auto "$@"
            ;;
        auto-run)
            # Called by systemd timer - non-interactive
            _cmd_update_auto_run
            ;;
        preflight|pre-flight)
            _cmd_update_preflight
            ;;
        verify)
            _cmd_update_verify "$@"
            ;;
        auto-apply)
            _cmd_update_auto_apply
            ;;
        help|-h|--help)
            _cmd_update_help
            ;;
        "")
            # V127 UX-1 item 1.5: same-version no-op short-circuit (unless --force).
            # Pre-V127 the no-arg path always ran the full install pipeline (backup,
            # download, dpkg reinstall, service restart) even on a host already at
            # latest version, wasting bandwidth and producing service-restart noise
            # in fleet config-management loops. The Eligible:false signal from the
            # update-check cache was honored by `nftban update check` but ignored
            # by the no-arg `nftban update` path. Now: if current==latest AND not
            # forced, print a calm "already on latest" message and exit 0 in <1s.
            # `nftban update --force` (or `nftban update force`) bypasses this check.
            # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.5)
            if [[ "${_NFTBAN_UPDATE_FORCE:-0}" != "1" ]]; then
                # v1.149 BUG-1: initialize all three. Under `set -u`, an absent update
                # cache (fresh host) OR missing jq skips the assignment block below, so a
                # bare `local _latv` left `$_latv` unbound → `[[ -z "$_latv" ]]` aborted
                # `nftban update` on any host that never ran `nftban update check`.
                local _curv="" _latv="" _cache_file=""
                _curv=$(_get_current_version 2>/dev/null || echo "unknown")
                _cache_file="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/update_available.json"
                # Prefer cache (fast); fall back to live check only if cache absent.
                if [[ -f "$_cache_file" ]] && command -v jq &>/dev/null; then
                    _latv=$(jq -r '.latest_version // empty' "$_cache_file" 2>/dev/null)
                fi
                if [[ -z "$_latv" ]]; then
                    _latv=$(_get_latest_release 2>/dev/null || echo "unknown")
                fi
                if [[ "$_curv" != "unknown" && "$_latv" != "unknown" && "$_curv" == "$_latv" ]]; then
                    echo ""
                    echo "  Already on latest version: v${_curv}"
                    echo ""
                    echo "  No action taken. To force re-install on the same version, run:"
                    echo "      nftban update --force"
                    echo ""
                    echo "  To check for updates explicitly:"
                    echo "      nftban update check"
                    echo ""
                    return 0
                fi
            fi
            _cmd_update_main "auto" ""
            ;;
        *)
            # Check if it's a version number (e.g., 1.3.0)
            if [[ "$cmd" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                _cmd_update_main "github" "$cmd"
            else
                # v1.144.0 PR-B UX-C2: 3-line ERROR/Hint/Run replaces
                # the 2-line emit on the unknown-command parse error
                # path. Note: this is also a UX-C5 dry-run surface —
                # see the help text for the `--dry-run` doc note added
                # in this same release.
                _v144_error_with_hint \
                    "Unknown command: $cmd" \
                    "Valid: check, status, github [VERSION], git, local, force, repair, recommit, rollback, list, history, auto, preflight, verify, auto-apply" \
                    "nftban update help"
                return $?
            fi
            ;;
    esac
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_update

# If executed directly, run
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_update "$@"
fi
