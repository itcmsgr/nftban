#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_pro" meta:type="lib" meta:version="1.41.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Manages NFTBan Pro subscription, inventory, and license"
# meta:inventory.files=""
# meta:inventory.binaries="curl"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network="https://api.nftban.com"
# meta:inventory.privileges="nftban"
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/nft_writers.sh" || true

set -Eeuo pipefail

# Prevent double-loading
# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${NFTBAN_PRO_LOADED:-}" ]] \
    && declare -F nftban_pro_consent_effective >/dev/null && return 0
[[ -n "${NFTBAN_PRO_LOADED:-}" ]] || readonly NFTBAN_PRO_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================

# Load main configuration
if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" || true
fi

# Pro endpoints
: "${NFTBAN_PRO_REMOTE_WRITE_URL:=https://pro.nftban.com/api/v1/write}"
: "${NFTBAN_PRO_INVENTORY_URL:=https://pro.nftban.com/api/v1/inventory}"
: "${NFTBAN_PRO_STATUS_URL:=https://pro.nftban.com/api/v1/enroll/status}"
: "${NFTBAN_PRO_HEALTH_URL:=https://pro.nftban.com/api/v1/health}"

# Local paths
: "${NFTBAN_PRO_TOKEN_FILE:=/etc/nftban/pro.token}"
: "${NFTBAN_PRO_SERVER_ID_FILE:=/etc/nftban/server_id}"
: "${NFTBAN_PRO_DATA_DIR:=/var/lib/nftban/pro}"
: "${NFTBAN_PRO_INVENTORY_FILE:=${NFTBAN_PRO_DATA_DIR}/inventory.json}"
: "${NFTBAN_PRO_INVENTORY_HASH_FILE:=${NFTBAN_PRO_DATA_DIR}/inventory.sha256}"
# v1.241 D23: the licence cache and the subscription state are written by the nftban
# licence unit only, in their own nftban-owned directory. Root never writes there and
# treats what it reads there as untrusted input (nftban_pro_license_field).
: "${NFTBAN_PRO_LICENSE_DIR:=${NFTBAN_PRO_DATA_DIR}/license}"
: "${NFTBAN_PRO_LICENSE_FILE:=${NFTBAN_PRO_LICENSE_DIR}/license.json}"
: "${NFTBAN_PRO_SUBSCRIPTION_FILE:=${NFTBAN_PRO_LICENSE_DIR}/status.json}"
: "${NFTBAN_PRO_LAST_SUBMIT_FILE:=${NFTBAN_PRO_DATA_DIR}/last_submit.json}"

# Timeouts
: "${NFTBAN_PRO_TIMEOUT:=30}"

# =============================================================================
# SERVER ID MANAGEMENT
# =============================================================================

nftban_pro_ensure_server_id() {
    # Ensure server_id exists, generate if missing
    #
    # Returns: server_id string
    # Creates: /etc/nftban/server_id if not exists

    local server_id=""

    if [[ -f "$NFTBAN_PRO_SERVER_ID_FILE" ]]; then
        server_id=$(cat "$NFTBAN_PRO_SERVER_ID_FILE" 2>/dev/null | tr -d '\n')
    fi

    if [[ -z "$server_id" ]]; then
        # Generate new server_id using machine-id + random suffix
        local machine_id=""
        if [[ -f /etc/machine-id ]]; then
            machine_id=$(cat /etc/machine-id | head -c 16)
        else
            machine_id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
        fi

        local random_suffix
        # v1.242: od is always installed, xxd is not; without it the random part was empty.
        random_suffix=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n') || random_suffix=""
        [[ "$random_suffix" =~ ^[0-9a-f]{8}$ ]] || return 1

        server_id="${machine_id}-${random_suffix}"

        # Ensure directory exists
        mkdir -p "$(dirname "$NFTBAN_PRO_SERVER_ID_FILE")" || return 1

        # Write with secure permissions
        echo "$server_id" > "$NFTBAN_PRO_SERVER_ID_FILE"
        chmod 640 "$NFTBAN_PRO_SERVER_ID_FILE"
        chown root:nftban "$NFTBAN_PRO_SERVER_ID_FILE" 2>/dev/null || true
    fi

    echo "$server_id"
}

nftban_pro_get_server_id() {
    # Get server_id (read-only, does not create)
    #
    # Returns: server_id or empty string

    if [[ -f "$NFTBAN_PRO_SERVER_ID_FILE" ]]; then
        cat "$NFTBAN_PRO_SERVER_ID_FILE" 2>/dev/null | tr -d '\n'
    fi
}

# =============================================================================
# INVENTORY COLLECTION
# =============================================================================

nftban_pro_collect_inventory() {
    # Collect stable inventory fields
    #
    # Fields collected (stable only, no IPs/uptime/load):
    #   - OS distro/version/kernel
    #   - Control panel name/version
    #   - CPU model/cores
    #   - RAM total
    #   - Storage type/totals
    #   - Suricata present/version
    #
    # Output: JSON to stdout

    local server_id
    server_id=$(nftban_pro_get_server_id)

    local hostname
    hostname=$(timeout 2 hostname -f 2>/dev/null || hostname)

    # OS info
    local os_distro=""
    local os_version=""
    local os_kernel=""

    if [[ -f /etc/os-release ]]; then
        os_distro=$(grep "^ID=" /etc/os-release | cut -d= -f2 | tr -d '"')
        os_version=$(grep "^VERSION_ID=" /etc/os-release | cut -d= -f2 | tr -d '"')
    fi
    os_kernel=$(uname -r)

    # Control panel detection
    local panel_name="none"
    local panel_version=""

    if [[ -f /usr/local/cpanel/version ]]; then
        panel_name="cpanel"
        panel_version=$(cat /usr/local/cpanel/version 2>/dev/null || echo "")
    elif [[ -f /usr/local/directadmin/directadmin ]]; then
        panel_name="directadmin"
        panel_version=$(/usr/local/directadmin/directadmin v 2>/dev/null | grep -oP '\d+\.\d+\.\d+' | head -1 || echo "")
    elif [[ -f /usr/local/psa/version ]]; then
        panel_name="plesk"
        panel_version=$(cat /usr/local/psa/version 2>/dev/null || echo "")
    elif [[ -d /usr/local/cwp ]]; then
        panel_name="cwp"
        panel_version=""
    elif [[ -d /usr/local/CyberCP ]]; then
        panel_name="cyberpanel"
        panel_version=""
    fi

    # CPU info
    local cpu_model=""
    local cpu_cores=0

    if [[ -f /proc/cpuinfo ]]; then
        cpu_model=$(grep "model name" /proc/cpuinfo | head -1 | cut -d: -f2 | xargs)
        cpu_cores=$(grep -c "^processor" /proc/cpuinfo)
    fi

    # RAM total (in MB)
    local ram_total_mb=0
    if [[ -f /proc/meminfo ]]; then
        local mem_kb
        mem_kb=$(grep "^MemTotal:" /proc/meminfo | awk '{print $2}')
        ram_total_mb=$((mem_kb / 1024))
    fi

    # Storage info
    local storage_type="unknown"
    local storage_total_gb=0

    # Try to detect SSD/HDD
    local root_device
    root_device=$(df / | tail -1 | awk '{print $1}' | sed 's/[0-9]*$//')
    root_device=$(basename "$root_device" 2>/dev/null || echo "")

    if [[ -n "$root_device" ]] && [[ -f "/sys/block/${root_device}/queue/rotational" ]]; then
        local rotational
        rotational=$(cat "/sys/block/${root_device}/queue/rotational" 2>/dev/null || echo "1")
        if [[ "$rotational" == "0" ]]; then
            storage_type="ssd"
        else
            storage_type="hdd"
        fi
    fi

    # Total storage (root filesystem in GB)
    storage_total_gb=$(df -BG / | tail -1 | awk '{print $2}' | tr -d 'G')

    # Suricata detection
    local suricata_present="false"
    local suricata_version=""

    if command -v suricata &>/dev/null; then
        suricata_present="true"
        suricata_version=$(suricata --build-info 2>/dev/null | grep "Suricata version" | grep -oP '\d+\.\d+\.\d+' || echo "")
    fi

    # NFTBan version
    local nftban_version="${NFTBAN_VERSION:-unknown}"

    # Generate JSON
    local timestamp
    timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

    cat << EOF
{
  "server_id": "$server_id",
  "hostname": "$hostname",
  "collected_at": "$timestamp",
  "os": {
    "distro": "$os_distro",
    "version": "$os_version",
    "kernel": "$os_kernel"
  },
  "panel": {
    "name": "$panel_name",
    "version": "$panel_version"
  },
  "cpu": {
    "model": "$cpu_model",
    "cores": $cpu_cores
  },
  "memory": {
    "total_mb": $ram_total_mb
  },
  "storage": {
    "type": "$storage_type",
    "total_gb": $storage_total_gb
  },
  "suricata": {
    "present": $suricata_present,
    "version": "$suricata_version"
  },
  "nftban": {
    "version": "$nftban_version"
  }
}
EOF
}

# v1.241 D23: is this vmagent config the PRO one (it sends to the PRO portal)?
# The generated header (setup/install_vmagent.sh create_vmagent_config_pro) or the PRO URL.
nftban_pro_vmagent_config_is_pro() {
    local f="$1"
    [[ -f "$f" ]] || return 1
    grep -qE '^# vmagent Configuration - NFTBan Pro|pro\.nftban\.com' "$f" 2>/dev/null && return 0
    [[ -n "${NFTBAN_PRO_REMOTE_WRITE_URL:-}" ]] && grep -qF -- "$NFTBAN_PRO_REMOTE_WRITE_URL" "$f" 2>/dev/null
}

# v1.241 D23 (owner 2026-12-22, decision B): on install/upgrade (DEB postinst and RPM %post,
# twins), a vmagent that sends to PRO without a recorded consent is paused: its config is moved
# aside FIRST (so no restart, reboot or interrupted run can send with it), then vmagent is
# stopped and disabled. Acts only on a config matching nftban_pro_vmagent_config_is_pro; any
# other vmagent config, or none, is left alone. Idempotent: once moved, a re-run does nothing.
# Resume: `nftban metrics enable --pro` (records consent=on, writes a new config, starts vmagent).
NFTBAN_PRO_VMAGENT_PAUSED_LINE="PRO metrics paused after upgrade: consent not recorded — run: nftban metrics enable --pro"
nftban_pro_upgrade_pause_vmagent() {
    local cfg="$NFTBAN_PRO_VMAGENT_CONFIG" st aside
    [[ $EUID -eq 0 ]] || return 0
    nftban_pro_vmagent_config_is_pro "$cfg" || return 0
    st=$(nftban_pro_consent_effective)
    [[ "$st" == on ]] && return 0
    aside="${cfg}.pro-paused-upgrade.$(date +%Y%m%d_%H%M%S)"
    if ! mv -f -- "$cfg" "$aside"; then
        echo "WARNING: could not move the PRO vmagent config aside ($cfg); stopping vmagent"
    fi
    systemctl stop vmagent >/dev/null 2>&1 || true
    systemctl disable vmagent >/dev/null 2>&1 || true
    if [[ "$st" == off ]]; then
        echo "PRO metrics stopped: PRO disabled by the operator; the vmagent config was moved to $aside"
    else
        echo "$NFTBAN_PRO_VMAGENT_PAUSED_LINE (vmagent config moved to $aside)"
    fi
    return 0
}

# nftban_pro_vmagent_paused_notice: prints the paused line while the upgrade pause above is in
# effect (a moved-aside PRO config, no live PRO config, consent not recorded); nothing otherwise.
# After an opt-out nothing is waiting for consent, so it does not invite re-enabling.
nftban_pro_vmagent_paused_notice() {
    local cfg="$NFTBAN_PRO_VMAGENT_CONFIG" p
    case "$(nftban_pro_consent_effective)" in on|off) return 0 ;; esac
    nftban_pro_vmagent_config_is_pro "$cfg" && return 0
    for p in "$cfg".pro-paused-upgrade.*; do
        [[ -f "$p" ]] && { echo "$NFTBAN_PRO_VMAGENT_PAUSED_LINE"; return 0; }
    done
    return 0
}

# The existing atomic writer, loaded in a subshell: core/nftban_file_ops.sh sets umask 027,
# strict mode and IFS when sourced. In the caller's shell that made `metrics enable --pro`
# create /etc/victoriametrics 0750 root:root, which the vmagent account cannot enter.
_nftban_pro_atomic_write() (
    if ! declare -F nftban_atomic_write >/dev/null 2>&1; then
        # shellcheck source=../core/nftban_file_ops.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_file_ops.sh" 2>/dev/null || true
    fi
    declare -F nftban_atomic_write >/dev/null 2>&1 || { cat >/dev/null; echo "ERROR: the atomic writer is not available" >&2; exit 1; }
    nftban_atomic_write "$1"
)

# v1.241 D23: /var/lib/nftban/pro is root's (class B): inventory.json, inventory.sha256 and
# last_submit.json are written only by root, through the existing atomic writer
# (core/nftban_file_ops.sh: temp in the same directory, rename). The directory must be
# root-owned and closed to group/other writes, or nothing is written. A target that is a
# symlink or is owned by another account (left by the pre-v1.241 recursive sweep) is
# unlinked first, so the new file is root:root 0644 (the writer's default; no chmod/chown).
_nftban_pro_root_write() {
    local target="$1" d st
    d=$(dirname -- "$target")
    if [[ $EUID -ne 0 ]]; then
        cat >/dev/null; echo "ERROR: only a root shell can write $target" >&2; return 1
    fi
    st=$(stat -c '%u %a' -- "$d" 2>/dev/null) || { cat >/dev/null; echo "ERROR: $d is missing" >&2; return 1; }
    if [[ -L "$d" || "${st%% *}" != 0 ]] || (( 8#${st##* } & 8#022 )); then
        cat >/dev/null; echo "ERROR: $d is not a root-only directory; nothing written (fix with: nftban permissions enforce)" >&2; return 1
    fi
    if [[ -L "$target" ]] || { [[ -e "$target" ]] && [[ "$(stat -c '%u' -- "$target" 2>/dev/null)" != 0 ]]; }; then
        rm -f -- "$target"
    fi
    _nftban_pro_atomic_write "$target"
}

nftban_pro_save_inventory() {
    # Collect and save inventory to disk with SHA256 hash
    #
    # Creates:
    #   - /var/lib/nftban/pro/inventory.json
    #   - /var/lib/nftban/pro/inventory.sha256

    # Collect inventory
    local inventory
    inventory=$(nftban_pro_collect_inventory)

    # Save inventory (v1.241 D23: root-only directory, atomic writer; no chown of the directory)
    printf '%s\n' "$inventory" | _nftban_pro_root_write "$NFTBAN_PRO_INVENTORY_FILE" || return 1

    # Calculate and save hash
    local hash
    hash=$(printf '%s\n' "$inventory" | sha256sum | awk '{print $1}')
    printf '%s\n' "$hash" | _nftban_pro_root_write "$NFTBAN_PRO_INVENTORY_HASH_FILE" || return 1

    echo "$hash"
}

nftban_pro_inventory_changed() {
    # Check if inventory has changed since last save
    #
    # Returns: 0 if changed (or no previous hash), 1 if unchanged

    if [[ ! -f "$NFTBAN_PRO_INVENTORY_HASH_FILE" ]]; then
        return 0  # No previous hash = changed
    fi

    local old_hash
    old_hash=$(cat "$NFTBAN_PRO_INVENTORY_HASH_FILE" 2>/dev/null || echo "")

    local current_inventory
    current_inventory=$(nftban_pro_collect_inventory)

    local new_hash
    new_hash=$(echo "$current_inventory" | sha256sum | awk '{print $1}')

    if [[ "$old_hash" != "$new_hash" ]]; then
        return 0  # Changed
    fi

    return 1  # Unchanged
}

# =============================================================================
# OPERATOR CONSENT (v1.241 row 516)
# =============================================================================
# `nftban pro disable` writes ${NFTBAN_PRO_DATA_DIR}/status.json with
# "reason": "user_disabled" and keeps the token. Nothing read that file, so every
# PRO sender (gated on the token only) still sent on a manual service start, and a
# license check on a valid license re-enabled the remote path. This is the one reader;
# every sender and nftban_pro_enable_remote check it first. Only explicit re-consent
# (`nftban pro enroll`, `nftban metrics enable --pro`) clears it.
nftban_pro_operator_disabled() {
    local f="${NFTBAN_PRO_DATA_DIR}/status.json"
    [[ -f "$f" ]] || return 1
    grep -Eq '"reason"[[:space:]]*:[[:space:]]*"user_disabled"' "$f" 2>/dev/null
}

# Clear the legacy operator-disabled mark (explicit re-consent only). rc 1 if it stays.
nftban_pro_clear_operator_disabled() {
    nftban_pro_operator_disabled || return 0
    rm -f "${NFTBAN_PRO_DATA_DIR}/status.json" 2>/dev/null || true
    if nftban_pro_operator_disabled; then
        echo "ERROR: could not clear the PRO operator-disabled mark (${NFTBAN_PRO_DATA_DIR}/status.json): PolicyKit/polkit authorization failed or insufficient privileges" >&2
        return 1
    fi
    return 0
}

# v1.241 D23: operator consent is a root-owned record, separate from the licence, the token
# and the timers (a licence is not consent; an active timer is not consent). It is
# /etc/nftban/pro.consent, one line "consent=on" or "consent=off" (plus informational
# recorded_at/recorded_by lines), written only by root through the CLI: `pro enroll` and
# `metrics enable --pro` record on, `pro disable` (and `pro token revoke`) record off.
# Missing, unsafe or unreadable consent means NOTHING is sent; a legacy `user_disabled`
# mark in status.json also means nothing is sent (opt-out wins). No update, repair, reboot
# or licence refresh writes this file.
: "${NFTBAN_PRO_CONSENT_FILE:=/etc/nftban/pro.consent}"
: "${NFTBAN_PRO_VMAGENT_CONFIG:=/etc/victoriametrics/vmagent.yml}"

# nftban_pro_consent_state: prints on | off | missing | unsafe:<reason>. rc 0 always.
# Safe = a regular file (not a symlink) owned by root, not group/world-writable, in a
# directory (not a symlink) owned by root and not group/world-writable.
nftban_pro_consent_state() {
    local f="$NFTBAN_PRO_CONSENT_FILE" d st
    d=$(dirname -- "$f")
    if [[ -L "$d" ]]; then echo "unsafe:directory is a symlink ($d)"; return 0; fi
    if [[ ! -d "$d" ]]; then echo "missing"; return 0; fi
    st=$(stat -c '%u %a' -- "$d" 2>/dev/null) || { echo "unsafe:cannot stat $d"; return 0; }
    if [[ "${st%% *}" != 0 ]]; then echo "unsafe:directory not owned by root ($d)"; return 0; fi
    if (( 8#${st##* } & 8#022 )); then echo "unsafe:directory is group/world-writable ($d)"; return 0; fi
    if [[ -L "$f" ]]; then echo "unsafe:consent file is a symlink ($f)"; return 0; fi
    # An account that cannot enter the directory (e.g. nftban-auditor) cannot tell missing from present.
    if [[ ! -x "$d" ]]; then echo "unreadable"; return 0; fi
    if [[ ! -e "$f" ]]; then echo "missing"; return 0; fi
    if [[ ! -f "$f" ]]; then echo "unsafe:consent file is not a regular file ($f)"; return 0; fi
    st=$(stat -c '%u %a' -- "$f" 2>/dev/null) || { echo "unsafe:cannot stat $f"; return 0; }
    if [[ "${st%% *}" != 0 ]]; then echo "unsafe:consent file not owned by root ($f)"; return 0; fi
    if (( 8#${st##* } & 8#022 )); then echo "unsafe:consent file is group/world-writable ($f)"; return 0; fi
    local lines
    lines=$(head -c 512 -- "$f" 2>/dev/null | grep -E '^consent=' || true)
    case "$lines" in
        consent=on)  echo "on" ;;
        consent=off) echo "off" ;;
        *)           echo "unsafe:consent file content not recognised ($f)" ;;
    esac
}

# nftban_pro_consent_given: rc 0 only when consent is recorded "on" and no legacy opt-out
# mark exists. Otherwise prints the reason (stderr) and returns 1. The ONE gate for every
# PRO sender (inventory submit, licence check, remote write enable).
nftban_pro_consent_given() {
    local st
    st=$(nftban_pro_consent_effective)
    [[ "$st" == on ]] && return 0
    nftban_pro_consent_message "$st" >&2
    return 1
}

# nftban_pro_consent_effective: the consent state with the legacy opt-out mark applied
# (opt-out wins): on | off | missing | unreadable | unsafe:<reason>.
nftban_pro_consent_effective() {
    if nftban_pro_operator_disabled; then echo off; return 0; fi
    nftban_pro_consent_state
}

# nftban_pro_consent_message <state>: the one wording for a consent state, shared by the
# senders' gate, `nftban pro status` and `nftban health`.
nftban_pro_consent_message() {
    case "$1" in
        on) echo "PRO consent recorded" ;;
        off) echo "PRO disabled by the operator; nothing sent" ;;
        missing) echo "PRO paused: consent not recorded after upgrade — run: nftban pro enroll (or nftban metrics enable --pro)" ;;
        unreadable) echo "PRO consent cannot be read by this account (use an account in the nftban group, or a root shell)" ;;
        *) echo "PRO paused: consent record is not trusted (${1#unsafe:}); nothing sent — from a root shell: nftban pro enroll (or nftban metrics enable --pro)" ;;
    esac
}

# nftban_pro_record_consent on|off <command>: root only. Writes the record through the
# existing atomic writer (core/nftban_file_ops.sh: temp in the same root-owned directory,
# rename); a new record is root:root 0644 (the writer's default), so no chmod/chown.
# "on" also clears a legacy `user_disabled` mark.
nftban_pro_record_consent() {
    local value="$1" by="${2:-nftban}"
    case "$value" in on|off) ;; *) echo "ERROR: consent must be on or off" >&2; return 1 ;; esac
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PRO consent can be recorded only from a root shell; nothing was changed" >&2
        return 1
    fi
    case "$(nftban_pro_consent_state)" in
        unsafe:*) echo "ERROR: $(nftban_pro_consent_state | sed 's/^unsafe://'); PRO consent not recorded (fix with: nftban permissions enforce)" >&2; return 1 ;;
    esac
    printf 'consent=%s\nrecorded_at=%s\nrecorded_by=%s\n' "$value" \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$by" | _nftban_pro_atomic_write "$NFTBAN_PRO_CONSENT_FILE" || {
        echo "ERROR: could not write $NFTBAN_PRO_CONSENT_FILE" >&2
        return 1
    }
    if [[ "$value" == on ]]; then
        nftban_pro_clear_operator_disabled || return 1
    fi
    [[ "$(nftban_pro_consent_state)" == "$value" ]] || {
        echo "ERROR: PRO consent record did not read back as $value" >&2
        return 1
    }
}

# =============================================================================
# INVENTORY SUBMISSION
# =============================================================================

nftban_pro_submit_inventory() {
    # Submit inventory to Pro endpoint (only if changed)
    #
    # Returns:
    #   0 = Submitted successfully
    #   1 = Submission failed
    #   2 = No change (not submitted)
    #   3 = Token missing
    #   4 = Pro endpoint not available

    local force="${1:-false}"

    # v1.241 D23: recorded operator consent first (missing/unsafe/off = nothing sent).
    if ! nftban_pro_consent_given; then
        return 0
    fi

    # Check token exists
    if [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        echo "ERROR: Token file not found: $NFTBAN_PRO_TOKEN_FILE" >&2
        return 3
    fi

    local token
    token=$(cat "$NFTBAN_PRO_TOKEN_FILE" | tr -d '\n')

    if [[ -z "$token" ]]; then
        echo "ERROR: Token file is empty" >&2
        return 3
    fi

    # Check if inventory changed (unless forced)
    if [[ "$force" != "true" ]] && ! nftban_pro_inventory_changed; then
        echo "INFO: Inventory unchanged, skipping submission"
        return 2
    fi

    # Save current inventory and get hash
    local hash
    hash=$(nftban_pro_save_inventory)

    # Read inventory
    local inventory
    inventory=$(cat "$NFTBAN_PRO_INVENTORY_FILE")

    # Build submission payload
    local server_id
    server_id=$(nftban_pro_get_server_id)

    local timestamp
    timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

    local payload
    payload=$(cat << EOF
{
  "server_id": "$server_id",
  "checksum": "$hash",
  "timestamp": "$timestamp",
  "inventory": $inventory
}
EOF
)

    # Submit to Pro endpoint
    # v1.19.0: Use mktemp instead of predictable PID-based temp files (R17)
    local _pro_tmp_response
    # v1.238 BUG/OBS-PORTAL-API-KEY-IN-ARGV (owner GO 2026-11-23): the bearer token is passed in a
    # 0600 header file (curl -H @file), never on the command line (/proc/<pid>/cmdline is readable
    # by every local user). Same rule as the GeoIP licence key (curl -K, nftban_geoip_download.sh).
    local _pro_auth_hdr
    _pro_tmp_response=$(nftban_mktemp nftban_pro)
    _pro_auth_hdr=$(nftban_mktemp nftban_pro_hdr) || { rm -f "$_pro_tmp_response"; return 1; }
    trap 'rm -f "${_pro_tmp_response:-}" "${_pro_auth_hdr:-}"' RETURN
    printf 'Authorization: Bearer %s\n' "$token" > "$_pro_auth_hdr"

    local response
    local http_code
    http_code=$(curl -sf --connect-timeout "$NFTBAN_PRO_TIMEOUT" \
        -X POST \
        -H @"$_pro_auth_hdr" \
        -H "Content-Type: application/json" \
        -d "$payload" \
        -w "%{http_code}" \
        -o "$_pro_tmp_response" \
        "$NFTBAN_PRO_INVENTORY_URL" 2>/dev/null || echo "000")

    response=$(cat "$_pro_tmp_response" 2>/dev/null || echo "")
    rm -f "$_pro_tmp_response" "$_pro_auth_hdr"

    case "$http_code" in
        200|201|202)
            # Success - save submission record (v1.241 D23: root-only directory, atomic writer)
            printf '{\n  "submitted_at": "%s",\n  "checksum": "%s",\n  "http_code": %s,\n  "success": true\n}\n' \
                "$timestamp" "$hash" "$http_code" | _nftban_pro_root_write "$NFTBAN_PRO_LAST_SUBMIT_FILE" || true
            echo "OK: Inventory submitted successfully"
            return 0
            ;;
        401)
            echo "ERROR: Invalid token (401 Unauthorized)" >&2
            return 1
            ;;
        402|403)
            echo "ERROR: Subscription inactive or limit exceeded ($http_code)" >&2
            return 1
            ;;
        000)
            echo "ERROR: Could not reach Pro endpoint" >&2
            return 4
            ;;
        *)
            echo "ERROR: Submission failed with HTTP $http_code" >&2
            return 1
            ;;
    esac
}

# =============================================================================
# HEALTH REPORT (v1.242, PRO step 1)
# =============================================================================
# One POST of the approved profile (exporters/nftban_export_profile_pro.sh, version 2: 22 fields,
# no hostname) to the PRO portal. Wire contract: PRO_HEALTH_INGEST_CONTRACT_v1.md section 7.
#   - consent and token first; without them nothing is built and nothing is sent
#   - delivered = HTTP 200 AND "stored": true or "duplicate": true in the body
#   - the same report is repeated only for 429, 5xx and "no answer" (timeout, DNS, TLS, network)
#   - no queue: the report lives in memory; the next run builds a new one
# The last result is display state. It is written by the nftban account (the unit, or runuser for a
# root caller) in its own licence directory, so root never writes there and treats it as untrusted.
: "${NFTBAN_PRO_HEALTH_RESULT_FILE:=${NFTBAN_PRO_LICENSE_DIR}/health_last.json}"

# The sender has no firewall rights. A caller that is not root reads the document that
# nftban-firewall-validate.service (root) has just written for the nftban group; the sender's unit
# starts that service before every run. Prints the document, or fails: a missing, old, replaced or
# unreadable document is "not established" and is never sent.
_nftban_pro_health_snapshot() {
    local f="${NFTBAN_VALIDATE_DIR:-/run/nftban-firewall-validate}/last.json" owner mtime now doc
    [[ -f "$f" && ! -L "$f" && -r "$f" ]] || return 1
    IFS=' ' read -r owner mtime < <(stat -c '%u %Y' -- "$f" 2>/dev/null) || return 1
    now=$(date +%s)
    [[ "$owner" == 0 && "$mtime" =~ ^[0-9]+$ ]] || return 1
    (( now - mtime <= 120 && mtime - now <= 5 )) || return 1
    doc=$(cat -- "$f" 2>/dev/null) || return 1
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$doc" || return 1
    printf '%s\n' "$doc"
}

# Always sourced in the caller's shell: the field list is an array and does not reach a child shell.
_nftban_pro_health_profile() {
    # shellcheck source=../exporters/nftban_export_profile_pro.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/exporters/nftban_export_profile_pro.sh" && return 0
    echo "ERROR: the PRO profile is not installed; no report was built" >&2
    return 1
}

# nftban_pro_health_report: prints the exact body that is sent (one line of JSON).
# Needs _nftban_pro_health_profile first, as nftban_pro_health_report_ok does.
nftban_pro_health_report() {
    local doc=""
    if [[ $EUID -ne 0 ]] && ! doc=$(_nftban_pro_health_snapshot); then
        echo "ERROR: no firewall check result of the last 2 minutes; no report was built. Next: nftban firewall validate, then try again" >&2
        return 1
    fi
    nftban_pro_profile_build "$doc"
}

# nftban_pro_health_report_ok <body>: exactly the profile's fields; every value null or a string of
# 1 to 128 characters; server_id and observed_at established.
nftban_pro_health_report_ok() {
    local fields
    fields=$(nftban_pro_profile_fields) || return 1
    [[ "$(jq --arg f "$fields" '
        type == "object" and (keys == ($f | split("\n") | sort))
        and all(.[]; . == null or (type == "string" and length > 0 and length <= 128))
        and .server_id != null and .observed_at != null' 2>/dev/null <<<"$1")" == true ]]
}

# https only. http is accepted only for the loopback address (it never leaves this host).
_nftban_pro_health_url_ok() {
    [[ "$1" =~ ^https://[^[:space:]]+$ || "$1" =~ ^http://(127\.0\.0\.1|\[::1\])(:[0-9]+)?/[^[:space:]]*$ ]]
}

# nftban_pro_health_field <field>: one checked field of the last result, or nothing.
nftban_pro_health_field() {
    local v re
    case "$1" in
        attempted_at|observed_at|last_accepted_at) re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]{8,18}(Z|[+-][0-9]{2}:[0-9]{2})$' ;;
        result)     re='^(accepted|duplicate|refused|unconfirmed|retry|no_answer|not_built)$' ;;
        http_code)  re='^[0-9]{3}$' ;;
        hold_until) re='^[1-9][0-9]{0,11}$' ;;
        error)      re='^[a-z0-9_]{1,40}$' ;;
        *) return 0 ;;
    esac
    v=$(NFTBAN_PRO_LICENSE_FILE="$NFTBAN_PRO_HEALTH_RESULT_FILE" nftban_pro_license_field "$1" "")
    [[ "$v" =~ $re ]] && printf '%s\n' "$v"
    return 0
}

# _nftban_pro_health_record <result> <http code> <error> <observed_at> <hold until>
_nftban_pro_health_record() {
    local now last="" owner rec d="$NFTBAN_PRO_LICENSE_DIR"
    now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    case "$1" in accepted|duplicate) last="$now" ;; *) last=$(nftban_pro_health_field last_accepted_at) ;; esac
    rec=$(jq -cn --arg a "$now" --arg r "$1" --arg c "$2" --arg e "$3" --arg o "$4" --arg h "$5" --arg l "$last" \
        '{attempted_at:$a,result:$r,http_code:$c,error:$e,observed_at:$o,hold_until:$h,last_accepted_at:$l}') || return 1
    [[ -d "$d" && ! -L "$d" ]] || return 1
    if [[ $EUID -ne 0 ]]; then
        [[ -w "$d" ]] || return 1
        printf '%s\n' "$rec" | _nftban_pro_license_dir_write "$NFTBAN_PRO_HEALTH_RESULT_FILE"
        return
    fi
    owner=$(stat -c '%U' -- "$d") || return 1
    [[ "$owner" != root && "$owner" != UNKNOWN ]] || return 1
    printf '%s\n' "$rec" | (cd / && runuser -u "$owner" -- env NFTBAN_PRO_LICENSE_DIR="$d" bash -c \
        "$(declare -f _nftban_pro_license_dir_write)"'; _nftban_pro_license_dir_write "$1"' _ "$NFTBAN_PRO_HEALTH_RESULT_FILE")
}

# nftban_pro_health_text <result> <http code> <error>: the one wording of a result.
nftban_pro_health_text() {
    local d=""
    [[ -n "$2" && "$2" != 000 ]] && d="HTTP $2"
    [[ -n "$3" ]] && d="${d:+$d, }$3"
    case "$1" in
        accepted)    echo "accepted by the portal" ;;
        duplicate)   echo "accepted (the portal already had this report)" ;;
        refused)     echo "refused by the portal ($d)" ;;
        unconfirmed) echo "not confirmed: the answer does not say that the report was stored ($d)" ;;
        retry)       echo "not accepted: the portal is busy or has a problem ($d)" ;;
        no_answer)   echo "no answer from the portal ($d)" ;;
        not_built)   echo "no report: the firewall state could not be read completely" ;;
        *)           echo "unknown" ;;
    esac
}

# nftban_pro_health_next <result> <http code> <error>: the next step for the operator.
nftban_pro_health_next() {
    case "$1:$2:$3" in
        accepted:*|duplicate:*) echo "none" ;;
        refused:401:*) echo "the portal does not accept the token; install a valid one: nftban pro enroll --token-file <file>" ;;
        refused:403:server_inactive) echo "activate this server in the portal" ;;
        refused:403:*) echo "the token belongs to another server; install the token of this server: nftban pro enroll --token-file <file>" ;;
        refused:422:observed_at*) echo "check the clock of this server: timedatectl" ;;
        refused:422:unsupported_profile_version) echo "update NFTBan: nftban update check" ;;
        refused:404:*|refused:3??:*|unconfirmed:*) echo "check the address NFTBAN_PRO_HEALTH_URL in /etc/nftban/nftban.conf; if it is right, tell NFTBan support" ;;
        refused:*) echo "tell NFTBan support; the next report is sent as usual" ;;
        retry:*) echo "none; the next report is sent as usual" ;;
        no_answer:*:tls) echo "check the clock (timedatectl) and the CA certificates of this server" ;;
        no_answer:*) echo "check outgoing HTTPS from this server to the portal; the next report is sent as usual" ;;
        not_built:*) echo "nftban health check" ;;
        *) echo "nftban pro health submit" ;;
    esac
}

# nftban_pro_health_send [attempts]: builds one report and sends it.
#   0 delivered   1 not delivered   3 no consent or no usable token (nothing built, nothing sent)
#   4 not sent now (another send is running, or the portal asked to wait)
# A subshell: the lock, the scratch files and the shell options end with it.
nftban_pro_health_send() (
    set +e; trap - ERR
    LC_ALL=C
    attempts="${1:-1}"; url="$NFTBAN_PRO_HEALTH_URL"

    nftban_pro_consent_given || exit 3
    if [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" || -L "$NFTBAN_PRO_TOKEN_FILE" || ! -r "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        echo "ERROR: no readable token at $NFTBAN_PRO_TOKEN_FILE; nothing sent. Next: nftban pro enroll" >&2; exit 3
    fi
    # One send at a time. flock on the token file itself: it is root-owned, both callers can read it,
    # and no lock file is needed in a directory the service account owns.
    exec {lock}<"$NFTBAN_PRO_TOKEN_FILE" || exit 3
    if ! flock -n "$lock"; then
        echo "INFO: another PRO health report is being sent now; nothing sent"; exit 4
    fi
    token=$(tr -d '\r\n' <"$NFTBAN_PRO_TOKEN_FILE")
    if [[ -z "$token" || "$token" == *[![:graph:]]* ]]; then
        echo "ERROR: the token in $NFTBAN_PRO_TOKEN_FILE is empty or not valid; nothing sent. Next: nftban pro enroll" >&2; exit 3
    fi
    if ! _nftban_pro_health_url_ok "$url"; then
        echo "ERROR: NFTBAN_PRO_HEALTH_URL must be an https:// address; nothing sent" >&2; exit 1
    fi
    now=$(date +%s); hold=$(nftban_pro_health_field hold_until)
    # A hold is never longer than 15 minutes, so a larger value is not ours.
    if [[ -n "$hold" ]] && (( hold > now && hold <= now + 900 )); then
        echo "INFO: the portal asked to wait until $(date -d "@$hold" '+%H:%M:%S'); nothing sent"; exit 4
    fi

    _nftban_pro_health_profile || exit 1
    if ! body=$(nftban_pro_health_report) || ! nftban_pro_health_report_ok "$body"; then
        _nftban_pro_health_record not_built "" "" "" "" || true
        echo "ERROR: $(nftban_pro_health_text not_built "" ""); nothing sent. Next: $(nftban_pro_health_next not_built "" "")" >&2
        exit 1
    fi
    { read -r sid; read -r observed; read -r ver; } < <(jq -r '.server_id, .observed_at, (.nftban_version // "unknown")' <<<"$body")

    trap 'rm -f "${hdr:-}" "${ans:-}" "${ans_h:-}"' EXIT
    # The token is only in this 0600 file (curl -H @file), never on a command line.
    if ! hdr=$(nftban_mktemp nftban_pro_hdr) || ! ans=$(nftban_mktemp nftban_pro) || ! ans_h=$(nftban_mktemp nftban_pro); then
        echo "ERROR: no scratch file could be created; nothing sent" >&2; exit 1
    fi
    printf '%s\n' "Authorization: Bearer $token" "Content-Type: application/json" \
        "X-NFTBan-Server-Id: $sid" "X-NFTBan-Profile-Version: $NFTBAN_PRO_PROFILE_VERSION" \
        "X-NFTBan-Sender: nftban-pro-sender/$ver" >"$hdr" || exit 1

    limit=20
    [[ "$NFTBAN_PRO_TIMEOUT" =~ ^[1-9]$|^1[0-9]$ ]] && limit="$NFTBAN_PRO_TIMEOUT"
    proto="=https"; [[ "$url" == http://* ]] && proto="=http"
    n=0
    while :; do
        n=$((n + 1))
        # Consent or the token can be withdrawn while a repeat is waiting.
        if (( n > 1 )) && { ! nftban_pro_consent_given || [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" ]]; }; then exit 3; fi
        : >"$ans"; : >"$ans_h"; err=""; wait_s=0
        # -q: no ~/.curlrc (it could turn certificate checks off). No redirects are followed.
        code=$(printf '%s' "$body" | curl -q -s --proto "$proto" --connect-timeout 10 --max-time "$limit" \
            --max-filesize 65536 -X POST -H @"$hdr" --data-binary @- -D "$ans_h" -o "$ans" -w '%{http_code}' "$url" 2>/dev/null)
        rc=$?
        if (( rc != 0 )) || [[ ! "$code" =~ ^[1-5][0-9][0-9]$ ]]; then
            result=no_answer; code=000
            case "$rc" in
                6) err=dns ;; 7) err=connection ;; 28) err=timeout ;;
                35|51|53|54|58|59|60|64|66|77|80|83|90|91) err=tls ;; *) err=network ;;
            esac
        else
            [[ "$code" == 200 ]] || err=$(jq -r 'if type == "object" then (.error // "" | tostring) else "" end' "$ans" 2>/dev/null)
            [[ "$err" =~ ^[a-z0-9_]{1,40}$ ]] || err=""
            case "$code" in
                # The printed value, not the exit code: jq 1.6 (Enterprise Linux 9) "succeeds" on an empty body.
                200) if [[ "$(jq '.duplicate == true' "$ans" 2>/dev/null)" == true ]]; then result=duplicate
                     elif [[ "$(jq '.stored == true' "$ans" 2>/dev/null)" == true ]]; then result=accepted
                     else result=unconfirmed; fi ;;
                429|5??) result=retry
                     wait_s=$(sed -nE 's/^retry-after:[[:space:]]*0*([0-9]{1,9})[[:space:]]*$/\1/Ip' "$ans_h" | tail -n 1)
                     wait_s="${wait_s:-0}" ;;
                *) result=refused ;;
            esac
        fi
        case "$result" in retry|no_answer) ;; *) break ;; esac
        (( n < attempts )) || break
        # Backoff 30 s, 60 s, each with up to half more as jitter; Retry-After wins when longer.
        # Longer than 90 s: stop, because a newer report is ready soon.
        pause=$(( 30 * n + RANDOM % (15 * n + 1) ))
        (( wait_s > pause )) && pause=$wait_s
        (( pause <= 90 )) || break
        echo "INFO: PRO health report: $(nftban_pro_health_text "$result" "$code" "$err"); same report again in $pause s"
        sleep "$pause"
    done

    hold=""
    if [[ "$result" == retry ]] && (( wait_s > 0 )); then
        (( wait_s > 900 )) && wait_s=900
        hold=$(( $(date +%s) + wait_s ))
    fi
    _nftban_pro_health_record "$result" "$code" "$err" "$observed" "$hold" \
        || echo "WARNING: the result could not be saved for 'nftban pro status'" >&2
    text="PRO health report of $observed: $(nftban_pro_health_text "$result" "$code" "$err")"
    case "$result" in accepted|duplicate) echo "OK: $text"; exit 0 ;; esac
    echo "ERROR: $text. Next: $(nftban_pro_health_next "$result" "$code" "$err")" >&2
    exit 1
)

# =============================================================================
# LICENSE MANAGEMENT
# =============================================================================

# v1.241 D23: the licence cache is untrusted input (the nftban service account writes it).
# nftban_pro_license_field <field> <default>: prints the field only from a regular file
# (not a symlink) of at most 64 KiB that parses as a JSON object; the default otherwise.
# It never decides consent; callers use it only after nftban_pro_consent_given.
nftban_pro_license_field() {
    local f="$NFTBAN_PRO_LICENSE_FILE" field="$1" def="$2" sz v
    if [[ -L "$f" || ! -f "$f" ]]; then echo "$def"; return 0; fi
    sz=$(stat -c '%s' -- "$f" 2>/dev/null || echo 0)
    if (( sz <= 0 || sz > 65536 )); then echo "$def"; return 0; fi
    v=$(jq -er --arg k "$field" 'if type == "object" then (.[$k] // empty | tostring) else empty end' -- "$f" 2>/dev/null) || v=""
    [[ -n "$v" && ${#v} -le 128 ]] && echo "$v" || echo "$def"
}

# _nftban_pro_license_dir_write <file>: stdin -> <file> in the licence directory, ONLY as
# the nftban licence unit (never as root: root does not write into the service account's
# directory). Temp in the same directory, then rename. rc 0 when skipped.
_nftban_pro_license_dir_write() {
    local target="$1" tmp
    if [[ $EUID -eq 0 || ! -d "$NFTBAN_PRO_LICENSE_DIR" || ! -w "$NFTBAN_PRO_LICENSE_DIR" ]]; then
        cat >/dev/null
        return 0
    fi
    tmp=$(mktemp "${NFTBAN_PRO_LICENSE_DIR}/.$(basename -- "$target").XXXXXX") || return 1
    if cat > "$tmp" && chmod 0640 "$tmp" && mv -f -- "$tmp" "$target"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

nftban_pro_check_license() {
    # Check Pro license/subscription status
    #
    # Returns:
    #   0 = Valid subscription
    #   1 = Invalid/expired subscription
    #   2 = Token missing
    #   3 = Could not reach endpoint

    # v1.241 (row 516): operator consent first. rc 1, not 0: 0 means "license valid" to
    # every caller (is_enabled -> enable_remote, `pro token check` -> "Validity: OK").
    # v1.241 D23: the licence check also contacts the portal (token, server id): consent first.
    if ! nftban_pro_consent_given; then
        return 1
    fi

    # Check token exists
    if [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        return 2
    fi

    local token
    token=$(cat "$NFTBAN_PRO_TOKEN_FILE" | tr -d '\n')

    if [[ -z "$token" ]]; then
        return 2
    fi

    local server_id
    server_id=$(nftban_pro_get_server_id)

    # Query status endpoint
    # v1.19.0: Use mktemp instead of predictable PID-based temp files (R17)
    local _pro_tmp_license
    # v1.238 BUG/OBS-PORTAL-API-KEY-IN-ARGV (owner GO 2026-11-23): the bearer token is passed in a
    # 0600 header file (curl -H @file), never on the command line (/proc/<pid>/cmdline is readable
    # by every local user). Same rule as the GeoIP licence key (curl -K, nftban_geoip_download.sh).
    local _pro_lic_hdr
    _pro_tmp_license=$(nftban_mktemp nftban_pro)
    _pro_lic_hdr=$(nftban_mktemp nftban_pro_hdr) || { rm -f "$_pro_tmp_license"; return 1; }
    trap 'rm -f "${_pro_tmp_license:-}" "${_pro_lic_hdr:-}"' RETURN
    printf 'Authorization: Bearer %s\n' "$token" > "$_pro_lic_hdr"

    local http_code
    http_code=$(curl -sf --connect-timeout "$NFTBAN_PRO_TIMEOUT" \
        -H @"$_pro_lic_hdr" \
        -w "%{http_code}" \
        -o "$_pro_tmp_license" \
        "${NFTBAN_PRO_STATUS_URL}?server_id=${server_id}" 2>/dev/null || echo "000")

    local response
    response=$(cat "$_pro_tmp_license" 2>/dev/null || echo "")
    rm -f "$_pro_tmp_license" "$_pro_lic_hdr"

    case "$http_code" in
        200)
            # Save license info (the nftban licence unit only; skipped for root callers)
            printf '%s\n' "$response" | _nftban_pro_license_dir_write "$NFTBAN_PRO_LICENSE_FILE" || true

            # Check if subscription is active
            local status
            status=$(echo "$response" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")

            if [[ "$status" == "active" ]]; then
                return 0
            else
                return 1
            fi
            ;;
        401|403)
            return 1
            ;;
        000)
            return 3
            ;;
        *)
            return 1
            ;;
    esac
}

nftban_pro_is_enabled() {
    # Check if Pro features are enabled and valid
    #
    # Returns: 0 if enabled and valid, 1 otherwise

    # v1.241 D23: no recorded consent = not enabled, whatever the licence cache says.
    nftban_pro_consent_given 2>/dev/null || return 1

    # Check if token exists
    if [[ ! -f "$NFTBAN_PRO_TOKEN_FILE" ]]; then
        return 1
    fi

    # Check cached license (avoid hitting endpoint every time). v1.241 D23: untrusted input,
    # read through nftban_pro_license_field (regular file, bounded, JSON object).
    if [[ -f "$NFTBAN_PRO_LICENSE_FILE" ]]; then
        local cached_status
        cached_status=$(nftban_pro_license_field status unknown)

        local cached_expires
        cached_expires=$(nftban_pro_license_field expires_at 1970-01-01)

        # Check if cached license is still valid (not expired)
        local now_epoch
        now_epoch=$(date +%s)
        local expires_epoch
        expires_epoch=$(date -d "$cached_expires" +%s 2>/dev/null || echo "0")

        if [[ "$cached_status" == "active" ]] && [[ $expires_epoch -gt $now_epoch ]]; then
            return 0
        fi
    fi

    # No valid cache - check online
    nftban_pro_check_license
    return $?
}

nftban_pro_disable_remote() {
    # Disable Pro remote submission (when subscription invalid)
    # Keeps local metrics/watchdog running

    # Stop vmagent if it's configured for Pro
    if [[ -f /etc/victoriametrics/vmagent.yml ]]; then
        if grep -q "pro.nftban.com" /etc/victoriametrics/vmagent.yml 2>/dev/null; then
            systemctl stop vmagent 2>/dev/null || true
            systemctl disable vmagent 2>/dev/null || true
            echo "INFO: Disabled vmagent (Pro remote_write)"
        fi
    fi

    # v1.241 (row 516): keep the operator's mark; overwriting it with subscription_invalid
    # would let a later valid license re-enable PRO.
    nftban_pro_operator_disabled && return 0

    # Mark the subscription state (v1.241 D23: the licence directory, nftban licence unit only;
    # it is display state, never consent).
    # polkit-aware refusal instead of a silent skip for a non-root caller
    if [[ $EUID -ne 0 && ! -w "$NFTBAN_PRO_LICENSE_DIR" ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (update Pro status)" >&2
        return 1
    fi
    printf '{"enabled": false, "reason": "subscription_invalid", "disabled_at": "%s"}\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" | _nftban_pro_license_dir_write "$NFTBAN_PRO_SUBSCRIPTION_FILE"
}

nftban_pro_enable_remote() {
    # Enable Pro remote submission (when subscription valid)

    # v1.241 D23: no caller enables the remote path without recorded consent.
    if ! nftban_pro_consent_given; then
        return 0
    fi

    # Start vmagent if configured for Pro
    if [[ -f /etc/victoriametrics/vmagent.yml ]]; then
        if grep -q "pro.nftban.com" /etc/victoriametrics/vmagent.yml 2>/dev/null; then
            systemctl enable vmagent 2>/dev/null || true
            systemctl start vmagent 2>/dev/null || true
            echo "INFO: Enabled vmagent (Pro remote_write)"
        fi
    fi

    # Mark the subscription state (v1.241 D23: the licence directory, nftban licence unit only).
    # polkit-aware refusal instead of a silent skip for a non-root caller
    if [[ $EUID -ne 0 && ! -w "$NFTBAN_PRO_LICENSE_DIR" ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (update Pro status)" >&2
        return 1
    fi
    printf '{"enabled": true, "enabled_at": "%s"}\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" | _nftban_pro_license_dir_write "$NFTBAN_PRO_SUBSCRIPTION_FILE"
}

# =============================================================================
# LICENSE TIMER (for systemd timer)
# =============================================================================

nftban_pro_license_check_timer() {
    # Called by license timer to check and enforce subscription status
    # This is the main entry point for the license timer service

    echo "$(date '+%Y-%m-%d %H:%M:%S') Checking Pro license..."

    # v1.241 D23: recorded consent first (no licence query, no state change).
    if ! nftban_pro_consent_given; then
        return 0
    fi

    if nftban_pro_is_enabled; then
        echo "License valid - Pro features enabled"
        nftban_pro_enable_remote
        # NOTE: Inventory submission handled by nftban-pro-inventory.timer (daily)
        # Removed duplicate call here to avoid redundant execution (v1.46.0)
    else
        echo "License invalid - disabling Pro features"
        nftban_pro_disable_remote
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

# =============================================================================
# COMMUNITY STATS (v1.41.0 — anonymous usage stats, opt-in only)
# =============================================================================

NFTBAN_COMMUNITY_CONF="/etc/nftban/conf.d/community_stats.conf"

nftban_pro_cmd_community() {
    local action="${1:-help}"
    shift || true

    # v1.240 (CLI audit 2026-12-06): a help flag after the action shows this help and runs
    # nothing. `pro community enable --help` reached the telemetry consent prompt and
    # `enable --yes --help` enabled telemetry; `submit --help` checked the opt-in state.
    local _pc_a
    for _pc_a in "$@"; do
        case "$_pc_a" in
            --) break ;;
            -h|--help) action="help"; break ;;
        esac
    done

    case "$action" in
        enable)   nftban_community_enable "$@" ;;
        disable)  nftban_community_disable ;;
        show)     nftban_community_show ;;
        show-v3)  nftban_community_show_v3 ;;
        send-test) nftban_community_send_test "$@" ;;
        status)   nftban_community_status ;;
        submit)   nftban_community_submit ;;
        help|--help|-h)
            echo "Usage: nftban pro community {enable|disable|show|show-v3|send-test|status|submit}"
            echo "  show-v3    Preview the v3 trial telemetry payload (opt-in, private, minimal)"
            echo "  send-test  Send ONE v3 trial payload and print the server response (requires enable)"
            echo ""
            echo "  enable   - Opt in to community stats (random pseudonymous id)"
            echo "  disable  - Opt out of community stats"
            echo "  show     - Display exact JSON payload (verify no PII)"
            echo "  status   - Show current state and timer info"
            echo "  submit   - Manually submit stats now"
            echo ""
            echo "  enable asks for a typed 'yes' (or --yes), writes the community config and"
            echo "  enables the nftban-community-stats timer; disable turns both off."
            echo ""
            echo "Example:"
            echo "  nftban pro community show-v3    # see the exact payload first"
            echo "  nftban pro community enable"
            ;;
        *)
            echo "ERROR: Unknown community action: $action" >&2
            return 1
            ;;
    esac
}

nftban_community_enable() {
    # NON-NEGOTIABLE: explicit opt-in, no silent enablement. Require a typed 'yes'
    # unless --yes/-y is passed (for controlled automation).
    local _assume_yes=0 _a
    for _a in "$@"; do [[ "$_a" == "--yes" || "$_a" == "-y" ]] && _assume_yes=1; done
    if [[ "$_assume_yes" -eq 0 ]]; then
        echo "About to ENABLE community telemetry (opt-in, private, internal analysis)."
        echo "  Sends ONLY: NFTBan version, OS/CPU/RAM buckets, per-module/health CLASS, a random installation id"
        echo "  (pseudonymous: random, not derived from this machine)."
        echo "  The receiving server can see the connection's source IP."
        echo "  NEVER sends: IPs, hostnames, domains, emails, usernames, logs, tokens, config, ban lists."
        echo "  Preview the exact payload first:  nftban pro community show-v3"
        printf "Type 'yes' to enable (anything else cancels): "
        local _reply; read -r _reply || true
        if [[ "$_reply" != "yes" ]]; then echo "Cancelled — nothing enabled, nothing sent."; return 1; fi
    fi
    # Create config from default if not exists
    if [[ ! -f "$NFTBAN_COMMUNITY_CONF" ]]; then
        local default_conf="/usr/lib/nftban/install/config/conf.d/community_stats.conf.default"
        if [[ -f "$default_conf" ]]; then
            cp "$default_conf" "$NFTBAN_COMMUNITY_CONF"
        else
            # Create minimal config
            cat > "$NFTBAN_COMMUNITY_CONF" <<'CONFEOF'
COMMUNITY_STATS_ENABLED=yes
COMMUNITY_STATS_ID=""
COMMUNITY_STATS_URL="https://stats.nftban.com/api/v1/community"
CONFEOF
        fi
    fi

    # Generate UUID if not set
    local current_id
    current_id=$(grep -oP 'COMMUNITY_STATS_ID="\K[^"]+' "$NFTBAN_COMMUNITY_CONF" 2>/dev/null || true)
    if [[ -z "$current_id" ]]; then
        local new_id
        new_id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
        sed -i "s|COMMUNITY_STATS_ID=\"\"|COMMUNITY_STATS_ID=\"$new_id\"|" "$NFTBAN_COMMUNITY_CONF"
    fi

    # Set enabled
    sed -i 's|COMMUNITY_STATS_ENABLED=.*|COMMUNITY_STATS_ENABLED=yes|' "$NFTBAN_COMMUNITY_CONF"

    # Enable systemd timer if available
    if systemctl list-unit-files nftban-community-stats.timer &>/dev/null; then
        systemctl enable --now nftban-community-stats.timer 2>/dev/null || true
    fi

    echo "Community stats ENABLED."
    echo "Run 'nftban pro community show' to see the exact data being sent."
    echo "Run 'nftban pro community disable' to opt out at any time."
}

nftban_community_disable() {
    if [[ -f "$NFTBAN_COMMUNITY_CONF" ]]; then
        sed -i 's|COMMUNITY_STATS_ENABLED=.*|COMMUNITY_STATS_ENABLED=no|' "$NFTBAN_COMMUNITY_CONF"
    fi

    # Disable timer
    systemctl disable --now nftban-community-stats.timer 2>/dev/null || true

    # v1.241 (row 516): the claim below is made only after reading back what can send:
    # the opt-in value (submit and send-test refuse unless it is "yes"), the timer, and a
    # submission already running. Before, both steps above could fail and the claim was
    # still printed with rc 0.
    local -a _still=()
    if [[ -f "$NFTBAN_COMMUNITY_CONF" ]]; then
        local _v
        # shellcheck source=/dev/null
        _v="$(set +u; source "$NFTBAN_COMMUNITY_CONF" >/dev/null 2>&1; printf '%s' "${COMMUNITY_STATS_ENABLED:-no}")" || true
        [[ "$_v" == "yes" ]] && _still+=("config: COMMUNITY_STATS_ENABLED=yes in ${NFTBAN_COMMUNITY_CONF}")
    fi
    if command -v systemctl >/dev/null 2>&1; then
        local _t="nftban-community-stats.timer" _en _act _svc _luf
        _en="$(systemctl is-enabled "$_t" 2>/dev/null || true)"
        _act="$(systemctl is-active "$_t" 2>/dev/null || true)"
        _svc="$(systemctl is-active nftban-community-stats.service 2>/dev/null || true)"
        case "$_en" in
            disabled|masked|masked-runtime|not-found) ;;
            "")
                _luf="$(systemctl list-unit-files --no-legend "$_t" 2>/dev/null || true)"
                [[ -z "$_luf" ]] || _still+=("timer: ${_t} state could not be read")
                ;;
            *) _still+=("timer: ${_t} is ${_en}") ;;
        esac
        case "$_act" in
            active|activating|reloading) _still+=("timer: ${_t} is ${_act}") ;;
        esac
        case "$_svc" in
            active|activating|reloading) _still+=("a submission is running now: nftban-community-stats.service is ${_svc}") ;;
        esac
    fi

    if (( ${#_still[@]} == 0 )); then
        echo "Community stats DISABLED. No data will be sent."
        return 0
    fi
    echo "[X] Community stats NOT fully disabled. Still on:"
    local _s
    for _s in "${_still[@]}"; do echo "    - ${_s}"; done
    echo "    Check: nftban pro community status"
    return 1
}

nftban_community_show() {
    echo "Community Stats Payload (this is exactly what gets sent):"
    echo "========================================================="
    # v1.238: same builder as `submit` (schema v3) — this preview must match what the timer sends.
    nftban_community_build_payload_v3
    echo ""
    echo "NOTE: No hostname, IP addresses, logs, or PII included."
}

nftban_community_show_v3() {
    echo "Community TRIAL Payload (schema_version 3) — exactly what send-test would transmit:"
    echo "================================================================================="
    nftban_community_build_payload_v3
    echo ""
    echo "opt-in · private · internal-analysis-only. No hostname/IP/domain/email/log/token/ban-list."
    echo "Full contract: docs/telemetry/COMMUNITY_TRIAL_V3.md"
}

nftban_community_send_test() {
    # Send exactly ONE v3 trial payload and print the server response. Requires opt-in.
    # shellcheck source=/dev/null
    [[ -f "$NFTBAN_COMMUNITY_CONF" ]] && source "$NFTBAN_COMMUNITY_CONF" 2>/dev/null || true
    if [[ "${COMMUNITY_STATS_ENABLED:-no}" != "yes" ]]; then
        echo "Community telemetry is DISABLED — run 'nftban pro community enable' first (opt-in)." >&2
        echo "Nothing sent." >&2; return 1
    fi
    local url="${COMMUNITY_STATS_TRIAL_URL:-${COMMUNITY_STATS_URL:-https://stats.nftban.com/api/v1/community}}"
    local payload; payload=$(nftban_community_build_payload_v3)
    echo "Sending ONE v3 trial payload to: $url"
    echo "--- payload ---"; echo "$payload"; echo "--- end payload ---"
    if ! command -v curl >/dev/null 2>&1; then echo "curl not available — cannot send." >&2; return 1; fi
    local resp
    resp=$(curl -sS -m "${NFTBAN_PRO_TIMEOUT:-30}" -X POST -H 'Content-Type: application/json' \
        --data-binary "$payload" "$url" -w '\nHTTP %{http_code}' 2>&1 || echo "(send error)")
    echo "Server response:"; echo "$resp"
}

nftban_community_status() {
    echo "Community Stats Status:"
    echo "======================="

    if [[ ! -f "$NFTBAN_COMMUNITY_CONF" ]]; then
        echo "  Config:  not configured"
        echo "  Status:  disabled (never enabled)"
        return 0
    fi

    # shellcheck source=/dev/null
    source "$NFTBAN_COMMUNITY_CONF" 2>/dev/null || true

    echo "  Enabled: ${COMMUNITY_STATS_ENABLED:-no}"
    echo "  ID:      ${COMMUNITY_STATS_ID:-not set}"
    echo "  URL:     ${COMMUNITY_STATS_URL:-not set}"

    # Timer status
    if systemctl list-unit-files nftban-community-stats.timer &>/dev/null 2>&1; then
        local timer_state
        timer_state=$(systemctl is-enabled nftban-community-stats.timer 2>/dev/null || echo "not-found")
        local timer_active
        timer_active=$(systemctl is-active nftban-community-stats.timer 2>/dev/null || echo "inactive")
        echo "  Timer:   enabled=$timer_state active=$timer_active"
    else
        echo "  Timer:   not installed"
    fi
}

nftban_community_build_payload() {
    # Build the JSON payload with ONLY non-identifying data
    local os_name os_version nftban_version cpu_bucket ram_bucket panel modules health

    # OS info (generic, not hostname)
    os_name=$(. /etc/os-release 2>/dev/null && echo "${ID:-unknown}" || echo "unknown")
    os_version=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-unknown}" || echo "unknown")

    # NFTBan version — fallback chain to avoid "unknown"
    nftban_version=""
    # 1. Canonical VERSION file
    [[ -z "$nftban_version" ]] && nftban_version=$(cat /usr/lib/nftban/VERSION 2>/dev/null | tr -d '\n')
    # 2. Root VERSION file
    [[ -z "$nftban_version" ]] && nftban_version=$(cat /VERSION 2>/dev/null | tr -d '\n')
    # 3. Package metadata (RPM)
    [[ -z "$nftban_version" ]] && nftban_version=$(rpm -q --queryformat '%{VERSION}' nftban-core 2>/dev/null)
    # 4. Package metadata (DEB)
    [[ -z "$nftban_version" ]] && nftban_version=$(dpkg-query -W -f '${Version}' nftban-core 2>/dev/null | cut -d- -f1)
    # 5. Last resort
    [[ -z "$nftban_version" ]] && nftban_version="unknown"

    # Bucketed CPU (not exact — privacy-preserving)
    local cpu_count
    cpu_count=$(nproc 2>/dev/null || echo "0")
    if [[ "$cpu_count" -le 1 ]]; then cpu_bucket="1"
    elif [[ "$cpu_count" -le 2 ]]; then cpu_bucket="2"
    elif [[ "$cpu_count" -le 4 ]]; then cpu_bucket="2-4"
    elif [[ "$cpu_count" -le 8 ]]; then cpu_bucket="4-8"
    elif [[ "$cpu_count" -le 16 ]]; then cpu_bucket="8-16"
    else cpu_bucket="16+"
    fi

    # Bucketed RAM (not exact)
    local ram_mb
    ram_mb=$(awk '/MemTotal/ { printf "%d", $2/1024 }' /proc/meminfo 2>/dev/null || echo "0")
    if [[ "$ram_mb" -le 1024 ]]; then ram_bucket="<=1GB"
    elif [[ "$ram_mb" -le 2048 ]]; then ram_bucket="1-2GB"
    elif [[ "$ram_mb" -le 4096 ]]; then ram_bucket="2-4GB"
    elif [[ "$ram_mb" -le 8192 ]]; then ram_bucket="4-8GB"
    elif [[ "$ram_mb" -le 16384 ]]; then ram_bucket="8-16GB"
    elif [[ "$ram_mb" -le 32768 ]]; then ram_bucket="16-32GB"
    else ram_bucket="32GB+"
    fi

    # Panel type
    panel="none"
    [[ -d /usr/local/cpanel ]] && panel="cpanel"
    [[ -d /usr/local/psa ]] && panel="plesk"
    [[ -d /usr/local/directadmin ]] && panel="directadmin"

    # Enabled modules (just names, no config)
    modules=$(nftban status --brief 2>/dev/null | grep -oP 'modules:\K.*' || echo "")
    modules="${modules## }"

    # Health status (just ok/warn/error) — legacy field, retained for compat
    health=$(nftban health check --brief 2>/dev/null | head -1 || echo "unknown")

    # Protection state — authoritative, from validator (kernel truth)
    # INVARIANT: health_state is the KERNEL protection verdict, NOT the
    # community enrollment state. These are separate axes:
    #   health_state = PROTECTED | IDLE | CONVERGING | DEGRADED | DOWN  (kernel truth)
    #   community    = ENABLED | DISABLED | ERROR          (enrollment status)
    # They MUST NOT be conflated or derived from each other.
    local health_state
    health_state=$(/usr/lib/nftban/bin/nftban-validate --json 2>/dev/null | jq -r '.status // "UNKNOWN"' 2>/dev/null || echo "UNKNOWN")
    # Normalize to UPPERCASE (canonical — prevents PROTECTED vs protected mismatch)
    health_state=$(echo "$health_state" | tr '[:lower:]' '[:upper:]')

    # Installation ID
    local install_id=""
    if [[ -f "$NFTBAN_COMMUNITY_CONF" ]]; then
        install_id=$(grep -oP 'COMMUNITY_STATS_ID="\K[^"]+' "$NFTBAN_COMMUNITY_CONF" 2>/dev/null || true)
    fi

    # Architecture type
    local arch
    arch=$(uname -m 2>/dev/null || echo "unknown")

    # Package type (deb or rpm)
    local package_type="unknown"
    if command -v dpkg >/dev/null 2>&1 && dpkg -l nftban-core >/dev/null 2>&1; then
        package_type="deb"
    elif command -v rpm >/dev/null 2>&1 && rpm -q nftban-core >/dev/null 2>&1; then
        package_type="rpm"
    fi

    # Server node_id — reuse existing anonymous stable ID (nftban_pro.sh)
    local node_id
    node_id=$(nftban_pro_get_server_id 2>/dev/null || echo "unknown")

    # Output JSON — canonical payload structure
    # INVARIANT: health_state is the kernel protection verdict from the validator.
    # It is NOT the community enrollment state. See state-separation invariant.
    cat <<JSONEOF
{
  "schema_version": 2,
  "node_id": "$node_id",
  "install_id": "$install_id",
  "nftban_version": "$nftban_version",
  "os": "$os_name",
  "os_version": "$os_version",
  "arch": "$arch",
  "package_type": "$package_type",
  "cpu_bucket": "$cpu_bucket",
  "ram_bucket": "$ram_bucket",
  "panel": "$panel",
  "modules": "$modules",
  "health": "$health",
  "health_state": "$health_state",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSONEOF
}

# ============================================================================
# v3 TRIAL community payload (schema_version 3) — current-state (v1.218.7)
# telemetry. v2 above is FROZEN LEGACY and untouched. See
# docs/telemetry/COMMUNITY_TRIAL_V3.md. PRIVACY INVARIANT: this payload emits
# ONLY buckets / class labels / booleans — NEVER an IP, hostname, domain,
# email, username, token, admin port, ban list, raw log, or config value.
# ============================================================================

# Classify one module into a v3 state class from validator JSON + a config flag.
# Args: $1=module key in validator JSON (may be empty), $2=enabled-flag (yes/no/""),
#       $3=available (1/0). Echoes: unavailable|installed_disabled|enabled_ok|
#       enabled_warn|enabled_degraded|enabled_fatal|unknown
_nftban_v3_module_state() {
    local vstatus="$1" enabled="$2" avail="$3"
    [[ "$avail" != "1" ]] && { echo "unavailable"; return; }
    if [[ "$enabled" == "no" || "$enabled" == "false" || "$enabled" == "NO" ]]; then
        echo "installed_disabled"; return
    fi
    case "$(echo "${vstatus:-}" | tr '[:upper:]' '[:lower:]')" in
        ok|pass|protected|active|clean|enabled) echo "enabled_ok" ;;
        warn|warning|degraded_warn)              echo "enabled_warn" ;;
        degraded)                                echo "enabled_degraded" ;;
        fatal|error|down|critical)               echo "enabled_fatal" ;;
        *) [[ "$enabled" == "yes" || "$enabled" == "true" || "$enabled" == "YES" ]] && echo "enabled_ok" || echo "unknown" ;;
    esac
}

# v1.240 (COMMUNITY_STATS_CHECK_v1240 C1/C6/C7): one module's state from ITS OWN enable switch
# and ITS OWN validator health; the overall validator status is never copied into a module.
# Args: $1 = enable rc (0 enabled, 1 disabled, other = not determinable),
#       $2 = own health: ok|warn|degraded|fatal|unknown|none (none = the validator has no health
#            axis for this module, so an enabled module is enabled_ok as for rbl/botguard before).
# Echoes the same MODULE_STATE values: installed_disabled|enabled_ok|enabled_warn|
#       enabled_degraded|enabled_fatal|unknown
# LEAD DECISION 2026-12-07 (portal fixture review C): for a module with NO validator health axis
# (botscan, rbl, rblmon, tunnel, watchdog) "enabled_ok" means "enabled, no fault signal
# measured"; it is not a measured health verdict. Documented in COMMUNITY_STATS_CHECK_v1240.md.
_nftban_v3_module_state2() {
    case "$1" in
        0) ;;
        1) echo "installed_disabled"; return ;;
        *) echo "unknown"; return ;;
    esac
    case "$2" in
        ok|none)  echo "enabled_ok" ;;
        warn)     echo "enabled_warn" ;;
        degraded) echo "enabled_degraded" ;;
        fatal)    echo "enabled_fatal" ;;
        *)        echo "unknown" ;;
    esac
}

# _nftban_v3_enabled <module dir> <KEY> [file] -> rc 0 enabled / 1 disabled / 3 not determinable.
# conf.d/<module>/main.conf modules use the shared module rule (module_authority.sh:
# main.conf < main.conf.local, central override where the rule has one); a module kept in a
# single conf.d/<file> (watchdog.conf, mail.conf) reads that file then its .local the same way.
_nftban_v3_enabled() {
    local m="$1" key="$2" f="${3:-}" cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}" v="" vv
    if [[ -z "$f" ]]; then
        declare -F nftban_module_effective_enabled >/dev/null 2>&1 || return 3
        [[ "$m" == feeds || "$m" == rbl || -f "$cfg/conf.d/$m/main.conf" ]] || return 3
        local rc=0
        nftban_module_effective_enabled "$m" "$key" >/dev/null 2>&1 || rc=$?
        return "$rc"
    fi
    [[ -f "$cfg/conf.d/$f" && -r "$cfg/conf.d/$f" ]] || return 3
    declare -F _nftban_module_read_key >/dev/null 2>&1 || return 3
    vv=$(_nftban_module_read_key "$cfg/conf.d/$f" "$key"); [[ -n "$vv" ]] && v="$vv"
    vv=$(_nftban_module_read_key "$cfg/conf.d/$f.local" "$key"); [[ -n "$vv" ]] && v="$vv"
    nftban_bool_is_true "${v:-false}" && return 0
    return 1
}

# _nftban_v3_age_bucket <age seconds|""> -> "<1h"|"1-6h"|"6-24h"|"1-7d"|">7d"|"unknown" (C3)
_nftban_v3_age_bucket() {
    local a="$1"
    [[ "$a" =~ ^[0-9]+$ ]] || { echo "unknown"; return; }
    if   (( a < 3600 ));    then echo "<1h"
    elif (( a < 21600 ));   then echo "1-6h"
    elif (( a < 86400 ));   then echo "6-24h"
    elif (( a < 604800 ));  then echo "1-7d"
    else echo ">7d"; fi
}

nftban_community_build_payload_v3() {
  # Collection is best-effort; isolate set +e in a subshell so it can never
  # contaminate the caller's errexit, and so a failed probe just yields unknown.
  ( set +e; set +o pipefail
    # --- reusable privacy-safe primitives (recomputed; v2 fn is frozen) ---
    local os_family distro distro_version kernel_mm arch cpu_bucket ram_bucket container
    distro=$(. /etc/os-release 2>/dev/null && echo "${ID:-unknown}" || echo "unknown")
    distro_version=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-unknown}" || echo "unknown")
    case "$distro" in debian|ubuntu) os_family=debian ;; rhel|centos|almalinux|rocky|fedora) os_family=rhel ;; *) os_family=unknown ;; esac
    kernel_mm=$(uname -r 2>/dev/null | grep -oE '^[0-9]+\.[0-9]+' || echo "unknown")
    arch=$(uname -m 2>/dev/null || echo "unknown")
    local cpu_count; cpu_count=$(nproc 2>/dev/null || echo 0)
    if   [[ "$cpu_count" -le 1 ]]; then cpu_bucket=1
    elif [[ "$cpu_count" -le 2 ]]; then cpu_bucket=2
    elif [[ "$cpu_count" -le 4 ]]; then cpu_bucket=2-4
    elif [[ "$cpu_count" -le 8 ]]; then cpu_bucket=4-8
    elif [[ "$cpu_count" -le 16 ]]; then cpu_bucket=8-16
    else cpu_bucket=16+; fi
    local ram_mb; ram_mb=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    if   [[ "$ram_mb" -le 1024 ]]; then ram_bucket="<=1GB"
    elif [[ "$ram_mb" -le 2048 ]]; then ram_bucket="1-2GB"
    elif [[ "$ram_mb" -le 4096 ]]; then ram_bucket="2-4GB"
    elif [[ "$ram_mb" -le 8192 ]]; then ram_bucket="4-8GB"
    elif [[ "$ram_mb" -le 16384 ]]; then ram_bucket="8-16GB"
    elif [[ "$ram_mb" -le 32768 ]]; then ram_bucket="16-32GB"
    else ram_bucket="32GB+"; fi
    container=unknown
    { [[ -f /.dockerenv ]] || grep -qaE 'docker|containerd|lxc|kubepods' /proc/1/cgroup 2>/dev/null; } && container=true
    [[ "$container" == unknown ]] && [[ -d /proc/1 ]] && container=false

    local nftban_version=""
    [[ -z "$nftban_version" ]] && nftban_version=$(cat "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION" 2>/dev/null | tr -d '\n')
    [[ -z "$nftban_version" ]] && nftban_version=$(cat /VERSION 2>/dev/null | tr -d '\n')
    [[ -z "$nftban_version" ]] && nftban_version="unknown"
    local package_type=unknown
    if command -v dpkg >/dev/null 2>&1 && dpkg -l nftban-core >/dev/null 2>&1; then package_type=deb
    elif command -v rpm >/dev/null 2>&1 && rpm -q nftban-core >/dev/null 2>&1; then package_type=rpm
    # v1.239 BUG-COMMUNITY-PACKAGE-TYPE-SOURCE-ON-EL9-SELINUX-SERVICE: the package query can fail
    # (EL9 SELinux enforcing, service domain), so a failed query is never evidence of a source
    # install. Read files the package itself ships: BUILD_TARGET is written only by the RPM/DEB
    # build (packaging/build_nftban.sh); the RPM %license LICENSE / DEB doc copyright name the
    # family. Packaged but family unreadable = unknown; only a tree without BUILD_TARGET is source.
    elif [[ -f /usr/lib/nftban/BUILD_TARGET ]]; then
        if compgen -G '/usr/share/licenses/nftban-core*/LICENSE' >/dev/null; then package_type=rpm
        elif [[ -f /usr/share/doc/nftban-core/copyright ]]; then package_type=deb; fi
    elif [[ -f /usr/lib/nftban/VERSION ]]; then package_type=source; fi
    [[ "$container" == true && "$package_type" == unknown ]] && package_type=docker
    local install_id=""
    [[ -f "$NFTBAN_COMMUNITY_CONF" ]] && install_id=$(grep -oP 'COMMUNITY_STATS_ID="\K[^"]+' "$NFTBAN_COMMUNITY_CONF" 2>/dev/null || true)
    [[ -z "$install_id" ]] && install_id="unset"

    # --- health summary from the validator (kernel-truth), no values ---
    # (D, portal fixture review) ok/warn/degraded/fatal_count stay 0 when there is no validator
    # result (overall UNKNOWN); the portal shows counts as Unavailable when overall is UNKNOWN.
    # They count .status keys in the validator JSON (C8): a trend, not a module count.
    local vjson vstatus vschema ok_c=0 warn_c=0 deg_c=0 fatal_c=0 validate_age=unknown
    # v1.240 C3: last_validate_age_bucket = the age of the validator result these health fields
    # come from: a result produced now is "<1h"; when the validator cannot run here, the result
    # the validate unit last wrote (root:nftban 0640) is used and its age is its file age.
    local _now_s; _now_s=$(date -u +%s 2>/dev/null)
    vjson=$("${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate" --json 2>/dev/null || true)
    if [[ -n "$vjson" ]] && echo "$vjson" | jq -e '.status' >/dev/null 2>&1; then
        validate_age="<1h"
    else
        vjson=""
        local _vlast="${NFTBAN_VALIDATE_DIR:-/run/nftban-firewall-validate}/last.json" _vm
        if [[ -r "$_vlast" ]] && jq -e '.status' "$_vlast" >/dev/null 2>&1; then
            vjson=$(cat "$_vlast" 2>/dev/null)
            _vm=$(stat -c %Y "$_vlast" 2>/dev/null)
            if [[ "$_vm" =~ ^[0-9]+$ && "$_now_s" =~ ^[0-9]+$ ]] && (( _now_s >= _vm )); then
                validate_age=$(_nftban_v3_age_bucket $(( _now_s - _vm )))
            fi
        fi
    fi
    if [[ -n "$vjson" ]] && command -v jq >/dev/null 2>&1; then
        vstatus=$(echo "$vjson" | jq -r '.status // "UNKNOWN"' 2>/dev/null | tr '[:lower:]' '[:upper:]')
        vschema=$(echo "$vjson" | jq -r '.schema_version // "unknown"' 2>/dev/null)
        ok_c=$(echo "$vjson"  | jq '[.. | .status? // empty | ascii_upcase | select(.=="OK" or .=="PASS" or .=="PROTECTED")] | length' 2>/dev/null || echo 0)
        warn_c=$(echo "$vjson"| jq '[.. | .status? // empty | ascii_upcase | select(.=="WARN" or .=="WARNING")] | length' 2>/dev/null || echo 0)
        deg_c=$(echo "$vjson" | jq '[.. | .status? // empty | ascii_upcase | select(.=="DEGRADED")] | length' 2>/dev/null || echo 0)
        fatal_c=$(echo "$vjson"| jq '[.. | .status? // empty | ascii_upcase | select(.=="FATAL" or .=="DOWN" or .=="ERROR")] | length' 2>/dev/null || echo 0)
    else
        vstatus=UNKNOWN; vschema=unknown
    fi
    local overall
    # v1.232.0: CONVERGING maps to OK. It is a transient window, not a fault;
    # without it the default arm would report UNKNOWN on every reload.
    case "$vstatus" in PROTECTED|IDLE|CONVERGING|OK) overall=OK ;; DEGRADED) overall=DEGRADED ;; DOWN|FATAL) overall=FATAL ;; WARN*) overall=WARN ;; *) overall=UNKNOWN ;; esac
    local daemon_active=unknown nft_present=unknown failed_units=0
    systemctl is-active nftband >/dev/null 2>&1 && daemon_active=true || { systemctl list-unit-files 2>/dev/null | grep -q nftband && daemon_active=false; }
    # v1.240 (portal fixture review A): "false" only when `nft list tables` SUCCEEDED and lists no
    # nftban table; a failed read (no privilege, sandbox, nft missing) is "unknown". The timer's
    # unit (nftban-community-stats.service) runs as root with AF_NETLINK, so it can read tables.
    if command -v nft >/dev/null 2>&1; then
        local _nt
        if _nt=$(nft list tables 2>/dev/null); then
            grep -qE '^table [a-z0-9]+ nftban$' < <(printf '%s\n' "$_nt" 2>/dev/null) && nft_present=true || nft_present=false
        fi
    fi
    # v1.242: by unit name; a foreign unit with "nftban" in its description was counted too.
    failed_units=$(systemctl list-units --failed --no-legend --plain 'nftban*' 2>/dev/null | grep -c '^nftban' 2>/dev/null); failed_units=${failed_units//[^0-9]/}; failed_units=${failed_units:-0}

    # --- config-flag helpers (read enable state only; never send values) ---
    local cdir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d"
    local rbl_en rblmon_en
    # v1.239: RBL through the shared module rule (module_authority.sh: main.conf < main.conf.local <
    # nftban.conf.local, nftban_bool_is_true); was main.conf only. Payload vocabulary kept: YES|NO|unknown.
    local _rbl_rc=3
    if declare -F nftban_module_effective_enabled >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; then
        _rbl_rc=0; nftban_module_effective_enabled rbl >/dev/null 2>&1 || _rbl_rc=$?
    fi
    # v1.240: one normalised form "true"|"false"|"unknown" (agreed values; the receiver keeps the old
    # YES/NO for older senders).
    case "$_rbl_rc" in 0) rbl_en="true" ;; 1) rbl_en="false" ;; *) rbl_en="unknown" ;; esac
    # rblmon = rbl enabled + the rbl monitor timer present (observe-only); unknown when RBL is.
    case "$rbl_en" in
        true)  [[ "$(systemctl list-unit-files 2>/dev/null)" == *nftban-rbl-check.timer* ]] && rblmon_en=true || rblmon_en=false ;;
        false) rblmon_en=false ;;
        *)     rblmon_en=unknown ;;
    esac
    # v1.240 C2: measured from the watchlist ENTRY COUNT only (data rows "IP|..."; no address is
    # read into the payload): true = 0 entries, false = 1+. "unknown" when the file cannot be read
    # AND whenever RBL or the RBL monitor is off or unknown (agreed values: the watchlist only
    # means something while the monitor runs; portal fixture review B).
    local wl_empty=unknown _wl="${NFTBAN_RBL_WATCHLIST_FILE:-${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/rbl/watchlist.conf}" _wn
    if [[ "$rbl_en" != true || "$rblmon_en" != true ]]; then
        wl_empty=unknown
    elif [[ ! -e "$_wl" ]]; then
        wl_empty=true
    elif [[ -r "$_wl" ]]; then
        _wn=$(awk '!/^[[:space:]]*#/ && /\|/ { n++ } END { print n + 0 }' "$_wl" 2>/dev/null)
        [[ "$_wn" =~ ^[0-9]+$ ]] && { (( _wn == 0 )) && wl_empty=true || wl_empty=false; }
    fi

    # --- comms transport CLASS only (no recipients/addresses) ---
    local mail_on=false webhook_on=false
    # v1.240: the shared mail reader (mail.conf < mail.conf.local, lib/module_authority.sh).
    if { declare -F nftban_mail_enabled_effective >/dev/null 2>&1 \
         || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; } \
       && nftban_mail_enabled_effective; then
        mail_on=true
    fi
    grep -rqE '^[[:space:]]*NFTBAN_WEBHOOK_URL=' "$cdir" 2>/dev/null && webhook_on=true
    local transport_class=none
    if   [[ "$mail_on" == true && "$webhook_on" == true ]]; then transport_class=mixed
    elif [[ "$mail_on" == true ]]; then transport_class=email
    elif [[ "$webhook_on" == true ]]; then transport_class=webhook; fi

    # --- api bind CLASS only (classify config value; never send the address) ---
    local api_bind_class=unknown api_enabled=unknown
    local apiaddr; apiaddr=$(grep -rhoE '^[[:space:]]*APIAddr[=: ]+"?[^"]+' "${NFTBAN_CONFIG_DIR:-/etc/nftban}" 2>/dev/null | grep -oE '[0-9a-fA-F:.]+:[0-9]+|/[^" ]+\.sock' | head -1)
    if   [[ -z "$apiaddr" ]]; then api_bind_class=loopback; api_enabled=true   # code default 127.0.0.1:9580
    elif [[ "$apiaddr" == /*.sock ]]; then api_bind_class=unix_socket; api_enabled=true
    elif [[ "$apiaddr" =~ ^127\.|^\[::1\]|^::1 ]]; then api_bind_class=loopback; api_enabled=true
    elif [[ "$apiaddr" =~ ^10\.|^192\.168\.|^172\.(1[6-9]|2[0-9]|3[01])\. ]]; then api_bind_class=private_lan; api_enabled=true
    elif [[ "$apiaddr" =~ ^0\.0\.0\.0|^\[::\]|^:: ]]; then api_bind_class=public_or_all_interfaces; api_enabled=true
    else api_bind_class=public_or_all_interfaces; api_enabled=true; fi
    # v1.240 C4: true = the exporter's stats file exists; false = the exporter timer is not
    # enabled and no stats file; unknown = neither can be told.
    local metrics_avail=unknown _met_t
    if [[ -f "${NFTBAN_CACHE_DIR:-/var/cache/nftban}/metrics/stats.json" ]]; then
        metrics_avail=true
    else
        _met_t=$(systemctl is-enabled nftban-unified-exporter.timer 2>/dev/null)
        case "$_met_t" in
            disabled|masked|not-found|"") [[ -n "$_met_t" ]] && metrics_avail=false ;;
        esac
    fi

    # --- suricata CLASS only (no EVE/signatures/IPs) ---
    local suri_avail=false suri_enabled=unknown eve_visible=false
    { [[ -f "$cdir/suricata/main.conf" ]] || command -v suricata >/dev/null 2>&1; } && suri_avail=true
    [[ -f /var/log/nftban/suricata/eve-alerts.json ]] && eve_visible=true
    [[ "$suri_avail" == true ]] && suri_enabled=$(systemctl is-active nftban-suricata >/dev/null 2>&1 && echo true || echo false)

    # --- per-module state classes ---
    local m_ddos m_ps m_lm m_geo m_feeds m_bg m_bs m_suri m_rbl m_rblmon m_tun m_comm m_wd m_metrics m_api
    # v1.240 C1/C6/C7: each module from its own enable switch (shared module rule) and its own
    # validator health; never from the overall status.
    _vh() {   # own validator health of a 4-axis module (ddos|portscan|loginmon|botguard)
        [[ -n "$vjson" ]] || { echo unknown; return; }
        printf '%s' "$vjson" | jq -r --arg m "$1" '
            (.modules[$m] // null) as $x
            | if $x == null then "unknown"
              elif ($x.structural // "") == "missing" then "fatal"
              elif (($x.runtime // "") | ascii_downcase) as $r | ($r == "stopped" or $r == "error") then "degraded"
              elif ($x.structural // "") == "unknown" then "unknown"
              elif (($x.effective // "") | IN("enforcing", "observing", "idle", "primed")) then "ok"
              else "unknown" end' 2>/dev/null || echo unknown
    }
    _bh() {   # own validator health of a blacklist source (feeds|geoban)
        [[ -n "$vjson" ]] || { echo unknown; return; }
        printf '%s' "$vjson" | jq -r --arg m "$1" '
            ((.modules.blacklist // {})[$m].state // "") as $s
            | if ($s | IN("enforcing", "primed", "idle", "loaded")) then "ok"
              elif $s == "stale" then "warn"
              elif $s == "degraded" then "degraded"
              else "unknown" end' 2>/dev/null || echo unknown
    }
    local _rc
    _rc=0; _nftban_v3_enabled ddos DDOS_ENABLED || _rc=$?;              m_ddos=$(_nftban_v3_module_state2 "$_rc" "$(_vh ddos)")
    _rc=0; _nftban_v3_enabled portscan PORTSCAN_ENABLED || _rc=$?;      m_ps=$(_nftban_v3_module_state2 "$_rc" "$(_vh portscan)")
    _rc=0; _nftban_v3_enabled login LOGIN_ENABLED || _rc=$?;            m_lm=$(_nftban_v3_module_state2 "$_rc" "$(_vh loginmon)")
    _rc=0; _nftban_v3_enabled botguard HTTP_BOTGUARD_ENABLED || _rc=$?; m_bg=$(_nftban_v3_module_state2 "$_rc" "$(_vh botguard)")
    _rc=0; _nftban_v3_enabled feeds NFTBAN_FEEDS_ENABLED || _rc=$?;     m_feeds=$(_nftban_v3_module_state2 "$_rc" "$(_bh feeds)")
    _rc=0; _nftban_v3_enabled geoban GEOBAN_ENABLED || _rc=$?;          m_geo=$(_nftban_v3_module_state2 "$_rc" "$(_bh geoban)")
    _rc=0; _nftban_v3_enabled botscan BOTSCAN_ENABLED || _rc=$?;        m_bs=$(_nftban_v3_module_state2 "$_rc" none)
    m_rbl=$(_nftban_v3_module_state2 "$_rbl_rc" none)
    case "$rblmon_en" in true) _rc=0 ;; false) _rc=1 ;; *) _rc=3 ;; esac; m_rblmon=$(_nftban_v3_module_state2 "$_rc" none)
    m_suri=$(_nftban_v3_module_state "" "$suri_enabled" "$( [[ "$suri_avail" == true ]] && echo 1 || echo 0 )")
    # C6: the DNS tunnel detector's own switch (conf.d/tunnel/main.conf), not the alert transport.
    _rc=0; _nftban_v3_enabled tunnel NFTBAN_TUNNEL_ENABLED || _rc=$?;   m_tun=$(_nftban_v3_module_state2 "$_rc" none)
    # communication = an alert transport is configured (mail or webhook).
    if [[ "$transport_class" != none ]]; then m_comm=enabled_ok
    elif [[ -f "$cdir/mail.conf" ]]; then m_comm=installed_disabled
    else m_comm=unknown; fi
    _rc=0; _nftban_v3_enabled watchdog NFTBAN_WATCHDOG_ENABLED watchdog.conf || _rc=$?; m_wd=$(_nftban_v3_module_state2 "$_rc" none)
    local a1=1
    m_metrics=$(_nftban_v3_module_state "" "$( case "$metrics_avail" in true) echo yes ;; false) echo no ;; *) echo unknown ;; esac )" "$a1")
    m_api=$(_nftban_v3_module_state "" "$api_enabled" "$a1")

    local now; now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    # v1.240 BUG-COMMUNITY-V3-PAYLOAD-HEREDOC-UNESCAPED-JSON: values went into the heredoc raw, so
    # a quote, backslash or control character (e.g. from /etc/os-release or the validator) made the
    # payload invalid JSON (receiver 400). Every string value is now encoded by jq (_v3s) and every
    # count is forced to an integer (_v3n). A plain value encodes to the same text as before, so the
    # payload layout and payload_hash are unchanged for normal hosts.
    _v3s() { jq -cn --arg v "$1" '$v' 2>/dev/null || printf '"unknown"'; }
    _v3n() { [[ "$1" =~ ^[0-9]+$ ]] && printf '%s' "$1" || printf '0'; }
    local body
    body=$(cat <<JSONV3
{
  "schema_version": 3,
  "trial_mode": true,
  "internal_analysis_only": true,
  "consent_version": "1",
  "nftban_version": $(_v3s "$nftban_version"),
  "payload_created_at": $(_v3s "$now"),
  "anonymous_install_id": $(_v3s "$install_id"),
  "package_type": $(_v3s "$package_type"),
  "update_channel": "unknown",
  "platform": {
    "os_family": $(_v3s "$os_family"), "distro": $(_v3s "$distro"), "distro_version": $(_v3s "$distro_version"),
    "kernel_major_minor": $(_v3s "$kernel_mm"), "architecture": $(_v3s "$arch"),
    "cpu_count_bucket": $(_v3s "$cpu_bucket"), "ram_bucket": $(_v3s "$ram_bucket"), "container": $(_v3s "$container")
  },
  "modules": {
    "ddos": $(_v3s "$m_ddos"), "portscan": $(_v3s "$m_ps"), "loginmon": $(_v3s "$m_lm"), "geoban": $(_v3s "$m_geo"),
    "feeds": $(_v3s "$m_feeds"), "botguard": $(_v3s "$m_bg"), "botscan": $(_v3s "$m_bs"), "suricata": $(_v3s "$m_suri"),
    "rbl": $(_v3s "$m_rbl"), "rblmon": $(_v3s "$m_rblmon"), "tunnel": $(_v3s "$m_tun"), "communication": $(_v3s "$m_comm"),
    "watchdog": $(_v3s "$m_wd"), "metrics": $(_v3s "$m_metrics"), "api": $(_v3s "$m_api")
  },
  "health": {
    "validator_schema_version": $(_v3s "$vschema"), "overall_status": $(_v3s "$overall"),
    "ok_count": $(_v3n "${ok_c:-0}"), "warn_count": $(_v3n "${warn_c:-0}"), "degraded_count": $(_v3n "${deg_c:-0}"), "fatal_count": $(_v3n "${fatal_c:-0}"),
    "daemon_active": $(_v3s "$daemon_active"), "nft_table_present": $(_v3s "$nft_present"),
    "failed_nftban_units_count": $(_v3n "${failed_units:-0}"), "last_validate_age_bucket": $(_v3s "$validate_age")
  },
  "communication": { "central_comms_available": "true", "alert_transport_classes": $(_v3s "$transport_class") },
  "api_metrics": { "api_enabled": $(_v3s "$api_enabled"), "api_bind_class": $(_v3s "$api_bind_class"), "metrics_available": $(_v3s "$metrics_avail") },
  "rbl": { "rbl_enabled": $(_v3s "$rbl_en"), "rblmon_enabled": $(_v3s "$rblmon_en"), "rblmon_watchlist_empty": $(_v3s "$wl_empty") },
  "suricata": { "suricata_available": $(_v3s "$suri_avail"), "suricata_enabled": $(_v3s "$suri_enabled"), "eve_source_visible": $(_v3s "$eve_visible") },
  "last_send_result": "none"
JSONV3
)
    # payload_hash = sha256 of the payload body (integrity/change marker); appended as the final field.
    local phash; phash=$(printf '%s' "$body" | sha256sum 2>/dev/null | cut -d' ' -f1)
    printf '%s,\n  "payload_hash": "%s"\n}\n' "$body" "$phash"
  )
}

nftban_community_submit() {
    # Read config
    if [[ ! -f "$NFTBAN_COMMUNITY_CONF" ]]; then
        echo "ERROR: Community stats not configured. Run 'nftban pro community enable' first." >&2
        return 1
    fi

    # shellcheck source=/dev/null
    source "$NFTBAN_COMMUNITY_CONF" 2>/dev/null || true

    if [[ "${COMMUNITY_STATS_ENABLED:-no}" != "yes" ]]; then
        echo "Community stats disabled. Enable with 'nftban pro community enable'."
        return 0
    fi

    local url="${COMMUNITY_STATS_URL:-https://stats.nftban.com/api/v1/community}"
    # v1.238 BUG-PRIVACY-COMMUNITY-SUBMIT-SENDS-MACHINE-DERIVED-SERVER-ID (owner GO 2026-11-24): the daily
    # submit (nftban-community-stats.timer) sent the v2 payload, whose node_id is the PRO server_id
    # (first 16 chars of /etc/machine-id + suffix) — an opted-in community report was joinable to a PRO
    # account. Community is anonymous: send schema v3, whose only identifier is the random
    # anonymous_install_id generated at opt-in (COMMUNITY_STATS_ID).
    local payload
    payload=$(nftban_community_build_payload_v3)

    echo "Submitting anonymous community stats..."
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -X POST \
        -H "Content-Type: application/json" \
        -d "$payload" \
        --connect-timeout 10 \
        --max-time 30 \
        "$url" 2>/dev/null) || http_code="000"

    case "$http_code" in
        200|201|204)
            echo "Stats submitted successfully."
            return 0
            ;;
        000)
            echo "WARNING: Could not reach stats server (offline or network error)." >&2
            return 1
            ;;
        *)
            echo "WARNING: Stats submission returned HTTP $http_code." >&2
            return 1
            ;;
    esac
}

export -f nftban_pro_cmd_community
export -f nftban_community_enable
export -f nftban_community_disable
export -f nftban_community_show
export -f nftban_community_status
export -f nftban_community_build_payload
export -f nftban_community_build_payload_v3
export -f nftban_community_send_test
export -f nftban_community_show_v3
export -f _nftban_v3_module_state
export -f nftban_community_submit

export -f nftban_pro_ensure_server_id
export -f nftban_pro_get_server_id
export -f nftban_pro_collect_inventory
export -f _nftban_pro_root_write
export -f _nftban_pro_atomic_write
export -f nftban_pro_vmagent_config_is_pro
export -f nftban_pro_upgrade_pause_vmagent
export -f nftban_pro_vmagent_paused_notice
export -f nftban_pro_consent_effective
export -f nftban_pro_consent_message
export -f nftban_pro_save_inventory
export -f nftban_pro_inventory_changed
export -f nftban_pro_operator_disabled
export -f nftban_pro_clear_operator_disabled
export -f nftban_pro_consent_state
export -f nftban_pro_consent_given
export -f nftban_pro_record_consent
export -f nftban_pro_submit_inventory
export -f _nftban_pro_health_snapshot
export -f _nftban_pro_health_profile
export -f nftban_pro_health_report
export -f nftban_pro_health_report_ok
export -f _nftban_pro_health_url_ok
export -f nftban_pro_health_field
export -f _nftban_pro_health_record
export -f nftban_pro_health_text
export -f nftban_pro_health_next
export -f nftban_pro_health_send
export -f nftban_pro_check_license
export -f nftban_pro_license_field
export -f _nftban_pro_license_dir_write
export -f nftban_pro_is_enabled
export -f nftban_pro_disable_remote
export -f nftban_pro_enable_remote
export -f nftban_pro_license_check_timer

# Export paths
export NFTBAN_PRO_TOKEN_FILE
export NFTBAN_PRO_SERVER_ID_FILE
export NFTBAN_PRO_DATA_DIR
export NFTBAN_PRO_INVENTORY_FILE
export NFTBAN_PRO_REMOTE_WRITE_URL
export NFTBAN_PRO_INVENTORY_URL
export NFTBAN_PRO_HEALTH_URL
export NFTBAN_PRO_HEALTH_RESULT_FILE
