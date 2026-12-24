#!/usr/bin/env bash
# =============================================================================
# NFTBan - System IP Auto-Detection Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_system_ip"
# meta:type="core"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-11-05"
# meta:description="Automatic detection and protection of system IPs with atomic operations"
# meta:input="Network interfaces and current connections"
# meta:output="Auto-whitelisted system IPs and synchronization to nftables"
# meta:depends="ip,hostname,nftban_file_ops.sh,nft"
# meta:platform="linux"
# meta:inventory.files="/etc/nftban/whitelist.d/00-system.conf"
# meta:inventory.binaries="ip,hostname,nft"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/whitelist.d/00-system.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

# Strict mode for production-grade security
set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# Prevent double-loading
[[ -n "${NFTBAN_SYSTEM_IP_LOADED:-}" ]] && return 0
readonly NFTBAN_SYSTEM_IP_LOADED=1

# Default paths (may be overridden by caller)
: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"

# Load dependencies
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_file_ops.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_file_ops.sh" || return 1
fi
# v1.236: direct nft writes go through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh"
# v1.220.0: shared host-address inventory authority — the whitelist discovery source
# routes through its whitelist projection (DISCOVER ONCE). No behavior change.
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_hostaddr.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_hostaddr.sh" || return 1
fi
# v1.18.0: IPC library for daemon communication
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true

: "${NFTBAN_WHITELIST_SYSTEM:=/etc/nftban/whitelist.d/00-system.conf}"

# =============================================================================
# PUBLIC IP DETECTION
# =============================================================================

nftban_get_public_ip() {
    local ip_type="$1"  # ipv4 or ipv6
    local ip=""

    # Primary method: Use ip command (fast, reliable, no network dependency)
    if command -v ip &>/dev/null; then
        if [[ "$ip_type" == "ipv4" ]]; then
            # Get first global IPv4 (excluding loopback)
            ip=$(nftban_exec_stdio_only ip -4 addr show scope global 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -1)
        else
            # Get first global IPv6 (excluding link-local fe80::)
            ip=$(nftban_exec_stdio_only ip -6 addr show scope global 2>/dev/null | grep -oP '(?<=inet6\s)[0-9a-f:]+' | grep -v '^fe80:' | head -1)
        fi

        # Return if found via ip command
        if [[ -n "$ip" ]]; then
            echo "$ip"
            return 0
        fi
    fi

    # v1.242: a service on Enterprise Linux with SELinux may not run `ip`: read the kernel's own
    # list before asking an external service.
    if declare -F _nftban_hostaddr_scan >/dev/null 2>&1; then
        ip=$(_nftban_hostaddr_scan | awk -F'\t' -v f="$ip_type" '
            $2 == f && $3 != "loopback" && $3 != "link-local" && !d { print $1; d = 1 }')
        if [[ -n "$ip" ]]; then
            echo "$ip"
            return 0
        fi
    fi

    # Fallback method: External services (if ip command unavailable or no result)
    local services=(
        "https://api.ipify.org"
        "https://icanhazip.com"
        "https://ident.me"
        "https://ifconfig.me/ip"
    )

    for service in "${services[@]}"; do
        if command -v curl &>/dev/null; then
            if [[ "$ip_type" == "ipv4" ]]; then
                ip=$(curl -4 -s --connect-timeout 3 "$service" 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1)
            else
                # Fixed IPv6 regex - more strict to avoid matching timestamps
                ip=$(curl -6 -s --connect-timeout 3 "$service" 2>/dev/null | grep -Eo '(([0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,7}:|([0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,5}(:[0-9a-fA-F]{1,4}){1,2}|([0-9a-fA-F]{1,4}:){1,4}(:[0-9a-fA-F]{1,4}){1,3}|([0-9a-fA-F]{1,4}:){1,3}(:[0-9a-fA-F]{1,4}){1,4}|([0-9a-fA-F]{1,4}:){1,2}(:[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:((:[0-9a-fA-F]{1,4}){1,6})|:((:[0-9a-fA-F]{1,4}){1,7}|:))' | head -1)
            fi
            [[ -n "$ip" ]] && break
        elif command -v wget &>/dev/null; then
            if [[ "$ip_type" == "ipv4" ]]; then
                ip=$(wget -4 -q -O - --timeout=3 "$service" 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1)
            else
                # Fixed IPv6 regex - more strict to avoid matching timestamps
                ip=$(wget -6 -q -O - --timeout=3 "$service" 2>/dev/null | grep -Eo '(([0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,7}:|([0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,5}(:[0-9a-fA-F]{1,4}){1,2}|([0-9a-fA-F]{1,4}:){1,4}(:[0-9a-fA-F]{1,4}){1,3}|([0-9a-fA-F]{1,4}:){1,3}(:[0-9a-fA-F]{1,4}){1,4}|([0-9a-fA-F]{1,4}:){1,2}(:[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:((:[0-9a-fA-F]{1,4}){1,6})|:((:[0-9a-fA-F]{1,4}){1,7}|:))' | head -1)
            fi
            [[ -n "$ip" ]] && break
        fi
    done

    echo "$ip"
}

# =============================================================================
# CURRENT USER IP DETECTION
# =============================================================================

nftban_get_current_user_ip() {
    # Try SSH_CLIENT first (most reliable for SSH connections)
    local ssh_client="${SSH_CLIENT:-}"; ssh_client="${ssh_client%% *}"
    if [[ -n "$ssh_client" ]]; then
        echo "$ssh_client"
        return 0
    fi

    # Try SSH_CONNECTION
    if [[ -n "${SSH_CONNECTION}" ]]; then
        echo "${SSH_CONNECTION%% *}"
        return 0
    fi

    # Try who command
    local who_output
    who_output=$(who -u 2>/dev/null | awk '{print $NF}' | tr -d '()' | head -1)
    if [[ -n "$who_output" && "$who_output" != "0.0.0.0" && "$who_output" != ":0" ]]; then
        echo "$who_output"
        return 0
    fi

    # Try last command
    local last_ip
    last_ip=$(last -i 2>/dev/null | grep "still logged in" | awk '{print $3}' | head -1)
    if [[ -n "$last_ip" && "$last_ip" != "0.0.0.0" ]]; then
        echo "$last_ip"
        return 0
    fi

    # No remote connection detected
    return 1
}

# =============================================================================
# INTERFACE IP DETECTION
# =============================================================================

nftban_get_interface_ips() {
    # Get all IPv4 and IPv6 addresses from all interfaces (excludes loopback).
    # v1.220.0: DISCOVER ONCE — delegate to the host-address inventory authority's
    # whitelist projection (never-ban/server-identity: every interface address except
    # loopback, including private/ULA/link-local, deduped, deterministic). Behavior is
    # byte-identical to the legacy `ip -o addr show | awk … | grep -v 127/::1 | sort -u`
    # (parity-locked by test). Loopback + session are added by the caller, as before.
    if declare -F nftban_hostaddr_project_whitelist >/dev/null 2>&1; then
        nftban_hostaddr_project_whitelist
        return
    fi
    # Fallback (authority unavailable): legacy inline discovery, unchanged.
    ip -o addr show 2>/dev/null | \
        awk '/inet/ {gsub(/\/.*/, "", $4); print $4}' | \
        grep -v "^127\." | \
        grep -v "^::1$" | \
        sort -u
}

# =============================================================================
# CHECK IF IP ALREADY WHITELISTED
# =============================================================================
# v1.79.0 BUG-1 FIX: Split file/nft predicates for truth-domain separation
# Invariant: A predicate must answer only one truth-domain question.
# See: BUGFIX_v1.79_IDEMPOTENCY_PREDICATES.md
# =============================================================================

# Check FILE truth only (v1.79.0)
# Returns: 0 if IP exists in whitelist file, 1 otherwise
nftban_is_ip_in_whitelist_file() {
    local ip="$1"
    [[ -f "$NFTBAN_WHITELIST_SYSTEM" ]] || return 1
    grep -E "^${ip}([[:space:]]|/|$)" "$NFTBAN_WHITELIST_SYSTEM" >/dev/null 2>&1
}

# Check NFT SET truth only (v1.79.0)
# Returns: 0 if IP exists in nftables whitelist set, 1 otherwise
nftban_is_ip_in_whitelist_set() {
    local ip="$1"
    if [[ "$ip" =~ : ]]; then
        nft get element ip6 nftban whitelist_ipv6 "{ $ip }" &>/dev/null
    else
        nft get element ip nftban whitelist_ipv4 "{ $ip }" &>/dev/null
    fi
}

# Composite helper: OR semantics for idempotency (v1.79.0)
# Use for status/query paths where cross-domain answer is valid.
# For write/sync paths, use split helpers directly.
nftban_is_ip_whitelisted() {
    local ip="$1"
    # Returns TRUE if IP is in file OR nft set (either domain)
    # This prevents skipping nft add when file has IP but set is empty (reboot)
    # and prevents skipping file append when set has IP but file is missing
    nftban_is_ip_in_whitelist_file "$ip" || nftban_is_ip_in_whitelist_set "$ip"
}

# =============================================================================
# ADD IP TO SYSTEM WHITELIST (ATOMIC)
# =============================================================================

nftban_add_system_ip() {
    local ip="$1"
    local comment="$2"
    local _file_added="false" _new="false"   # _new: this run stored the address or put it in the set
    local _nft_added="false"

    # v1.79.0 BUG-1 FIX: Use split helpers for truth-domain separation
    # File append decision uses file-only check
    # NFT add decision uses set-only check
    # This prevents duplicates after reboot (file has IP but nft set empty)

    # Ensure whitelist file exists
    if [[ ! -f "$NFTBAN_WHITELIST_SYSTEM" ]]; then
        mkdir -p "$(dirname "$NFTBAN_WHITELIST_SYSTEM")" || return 1
        cat > "$NFTBAN_WHITELIST_SYSTEM" <<'HEADER' || return 1
# NFTBan System Whitelist - Auto-Generated
# DO NOT EDIT MANUALLY - Use: nftban whitelist-system sync
# This file contains auto-detected system IPs (localhost, interfaces, public IPs)
HEADER
    fi

    # DECISION 1: Should I append to file? (file-only truth)
    if nftban_is_ip_in_whitelist_file "$ip"; then
        _file_added="true"  # Already in file, no append needed
    else
        # Add IP using atomic append. v1.241: a refused write is a failure; it was reported as
        # "Whitelisted ... file only" although no file had changed.
        local _wrc=0
        if declare -f nftban_atomic_append >/dev/null 2>&1; then
            echo "$ip  # $comment (added: $(date -u +'%Y-%m-%d %H:%M:%S UTC'))" | \
                nftban_atomic_append "$NFTBAN_WHITELIST_SYSTEM" || _wrc=1
        else
            # Fallback to regular append if atomic not available
            echo "$ip  # $comment (added: $(date -u +'%Y-%m-%d %H:%M:%S UTC'))" >> "$NFTBAN_WHITELIST_SYSTEM" || _wrc=1
        fi
        if (( _wrc != 0 )); then
            echo "[FAIL] Not whitelisted: $ip ($comment): $NFTBAN_WHITELIST_SYSTEM could not be written" >&2
            return 1
        fi
        _file_added="true"; _new="true"
    fi

    # v1.238.2: an address recorded only because the host owns it keeps self-ban protection (the
    # file above; every guard reads the files) but is NOT added to the kernel accept set.
    if declare -F nftban_whitelist_line_is_ownership_only >/dev/null 2>&1 \
       && nftban_whitelist_line_is_ownership_only "${NFTBAN_WHITELIST_SYSTEM##*/}" "$ip  # $comment"; then
        if [[ "$_new" == "true" ]]; then echo "[ADD] Recorded: $ip ($comment) [self-ban protection; no INPUT accept]"
        else echo "[SKIP] Already recorded: $ip ($comment) [self-ban protection; no INPUT accept]"; fi
        return 0
    fi

    # DECISION 2: Should I add to nft set? (set-only truth)
    if nftban_is_ip_in_whitelist_set "$ip"; then
        _nft_added="true"  # Already in set, no add needed
    else
        # Add to nftables immediately via IPC (v1.18.0: IPC-only writes)
        # v1.51.0 FIX: Check daemon is running before IPC — blocks forever if daemon
        # stopped (e.g. during RPM upgrade). Fallback to direct nft add element.
        # See: srv2 lockout 2026-03-28 (CSF disable + custom SSH port + IPC hang)
        if declare -f nft_ipc_add_element &>/dev/null && systemctl is-active nftband.service &>/dev/null; then
            if [[ "$ip" =~ : ]]; then
                timeout 10s nft_ipc_add_element "ip6 nftban" "whitelist_ipv6" "$ip" 2>/dev/null && _nft_added="true"
            else
                timeout 10s nft_ipc_add_element "ip nftban" "whitelist_ipv4" "$ip" 2>/dev/null && _nft_added="true"
            fi
        fi
        # Fallback: direct nft if IPC failed or daemon down
        if [[ "$_nft_added" == "false" ]] && nft list tables 2>/dev/null | grep -q 'nftban'; then
            if [[ "$ip" =~ : ]]; then
                nftban_nft_write add element ip6 nftban whitelist_ipv6 "{ $ip }" 2>/dev/null && _nft_added="true"
            else
                nftban_nft_write add element ip nftban whitelist_ipv4 "{ $ip }" 2>/dev/null && _nft_added="true"
            fi
        fi
        # v1.59.1 BUG-6: Log warning when both IPC and direct nft paths fail
        if [[ "$_nft_added" == "false" ]]; then
            echo "[WARN] Failed to add $ip to nft set (stored in the file, nft pending next reload)" >&2
        else
            _new="true"
        fi
    fi

    # Report result
    if [[ "$_file_added" == "true" ]] && nftban_is_ip_in_whitelist_file "$ip"; then
        if [[ "$_new" == "false" ]]; then   # v1.241: "[ADD]" only for what this run changed
            if [[ "$_nft_added" == "true" ]]; then echo "[SKIP] Already whitelisted: $ip"
            else echo "[SKIP] Already stored: $ip ($comment) [file only, nft pending]"; fi
        elif nftban_is_ip_in_whitelist_set "$ip"; then
            echo "[ADD] Whitelisted: $ip ($comment)"
        else
            echo "[ADD] Whitelisted: $ip ($comment) [file only, nft pending]"
        fi
    else
        echo "[ADD] Whitelisted: $ip ($comment)"
    fi
}

# =============================================================================
# REMOVE IP FROM BLACKLISTS
# =============================================================================

nftban_remove_from_blacklists() {
    local ip="$1"
    local removed=0
    # v1.241: only the address itself, plain or as /32 (/128 for IPv6). A network that starts with
    # it ("<own address>/24") is another ban and stays; a dot is a dot.
    local own="${ip//./\\.}(/32)?"
    [[ "$ip" == *:* ]] && own="${ip}(/128)?"

    # Find all blacklist files
    local blacklist_files=(
        /etc/nftban/blacklist.d/*.conf
    )

    for file in "${blacklist_files[@]}"; do
        [[ ! -f "$file" ]] && continue

        # Check if IP exists in this blacklist
        if grep -qE "^${own}([[:space:]]|$)" "$file" 2>/dev/null; then
            echo "  [REMOVE] Removing $ip from $(basename "$file")"

            # Remove IP using atomic operation
            if declare -f nftban_atomic_write >/dev/null 2>&1; then
                grep -vE "^${own}([[:space:]]|$)" "$file" | nftban_atomic_write "$file"
            else
                # Fallback to temp file
                local tmpfile
                tmpfile=$(nftban_mktemp)
                grep -vE "^${own}([[:space:]]|$)" "$file" > "$tmpfile"
                mv "$tmpfile" "$file"
            fi

            removed=$((removed + 1)) || true
        fi
    done

    # v1.241 row 1248: rc 0 = the address was removed from at least one file, rc 1 = it was in
    # none. Every caller counts on `if nftban_remove_from_blacklists`; the old `return $removed`
    # gave rc 0 when NOTHING was removed, so "Removed N IP(s) from blacklists" counted the
    # addresses checked.
    (( removed > 0 ))
}

# =============================================================================
# AUTO-DETECT AND WHITELIST ALL SYSTEM IPS
# =============================================================================

nftban_whitelist_system_sync() {
    # Args: Parsed from command line flags
    #   --quick           Skip public IP detection (faster install)
    #   --protect-session Protect current SSH session IP (for upgrades/rebuilds)
    #
    # v1.19.22: Session protection is EXPLICIT via flag, not auto-detected

    local quick_mode="false"
    local protect_session="false"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quick) quick_mode="true"; shift ;;
            --protect-session) protect_session="true"; shift ;;
            true|false) quick_mode="$1"; shift ;;  # Legacy positional arg
            --json|--plain|--quiet) shift ;;   # output flags the router leaves in argv
            *)
                # v1.241: '--dry-run' was dropped here and the whitelist was written.
                echo "ERROR: Unexpected argument '${1//[^[:print:]]/?}' for 'nftban whitelist-system sync'." >&2
                echo "No changes were made. Supported: --quick, --protect-session. There is no dry run;" >&2
                echo "'nftban whitelist-system show' prints the current list." >&2
                return 1
                ;;
        esac
    done

    # v1.241: an operator cannot write the file or the live set. It printed "[ADD]" and "Protected: N"
    # for addresses that were already in the file, exit 0.
    local _wl_target="$NFTBAN_WHITELIST_SYSTEM"
    [[ -e "$_wl_target" ]] || _wl_target="$(dirname "$_wl_target")"
    if [[ $EUID -ne 0 && ! -w "$_wl_target" ]]; then
        echo "ERROR: nothing was changed: $NFTBAN_WHITELIST_SYSTEM can be written only from a root shell." >&2
        return 1
    fi

    echo "═══════════════════════════════════════════════════════"
    echo "NFTBan System IP Auto-Detection"
    [[ "$quick_mode" == "true" ]] && echo "(Quick mode - skipping public IP detection)"
    [[ "$protect_session" == "true" ]] && echo "(Session protection enabled)"
    echo "═══════════════════════════════════════════════════════"
    echo ""

    local protected=0
    local failed=0
    local removed_from_blacklist=0
    local steps=5
    [[ "$quick_mode" == "true" ]] && steps=3

    # 0. Session Protection (ONLY when --protect-session flag is passed)
    # v1.19.22: Explicit flag-based protection, not auto-detected from nft state
    # Supports both IPv4 and IPv6
    if [[ "${protect_session:-false}" == "true" ]]; then
        echo "[0/${steps}] Session protection enabled..."
        local session_ip
        session_ip=$(nftban_get_current_user_ip 2>/dev/null || true)

        if [[ -n "$session_ip" && "$session_ip" != "127.0.0.1" && "$session_ip" != "::1" ]]; then
            # Detect IP family
            local ip_family="unknown"
            if [[ "$session_ip" =~ : ]]; then
                ip_family="ipv6"
            elif [[ "$session_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                ip_family="ipv4"
            fi

            echo "  Detected session IP: $session_ip ($ip_family)"

            if [[ "$ip_family" == "ipv4" || "$ip_family" == "ipv6" ]]; then
                if nftban_add_system_ip "$session_ip" "Admin session (--protect-session)"; then
                    protected=$((protected + 1)) || true
                    echo "  Added to whitelist_${ip_family}: $session_ip"
                else
                    failed=$((failed + 1)) || true
                fi
                if nftban_remove_from_blacklists "$session_ip"; then
                    removed_from_blacklist=$((removed_from_blacklist + 1)) || true
                fi
            else
                echo "  [WARN] Invalid IP format: $session_ip - skipping"
            fi
        else
            echo "  No SSH session IP detected; session protection skipped"
        fi
        echo ""
    fi

    # 1. Localhost IPs
    echo "[1/${steps}] Protecting localhost..."
    for ip in "127.0.0.1" "::1"; do
        if nftban_add_system_ip "$ip" "Localhost (critical)"; then
            protected=$((protected + 1)) || true
        else
            failed=$((failed + 1)) || true
        fi
        # Ensure not in blacklist
        if nftban_remove_from_blacklists "$ip"; then
            removed_from_blacklist=$((removed_from_blacklist + 1)) || true
        fi
    done
    echo ""

    # 2. Interface IPs
    echo "[2/${steps}] Protecting server interface IPs..."
    while IFS= read -r ip; do
        [[ -z "$ip" ]] && continue
        if nftban_add_system_ip "$ip" "Server interface (auto-detected)"; then
            protected=$((protected + 1)) || true
        else
            failed=$((failed + 1)) || true
        fi
        # Ensure not in blacklist
        if nftban_remove_from_blacklists "$ip"; then
            removed_from_blacklist=$((removed_from_blacklist + 1)) || true
        fi
    done < <(nftban_get_interface_ips)
    echo ""

    # 3. Public IPs (skip in quick mode - HTTP calls are slow)
    if [[ "$quick_mode" != "true" ]]; then
        echo "[3/${steps}] Detecting public IPs..."

        # Public IPv4
        local public_ipv4
        public_ipv4=$(nftban_get_public_ip "ipv4")
        if [[ -n "$public_ipv4" ]]; then
            if nftban_add_system_ip "$public_ipv4" "Server public IPv4 (auto-detected)"; then
                protected=$((protected + 1)) || true
            else
                failed=$((failed + 1)) || true
            fi
            # Ensure not in blacklist
            if nftban_remove_from_blacklists "$public_ipv4"; then
                removed_from_blacklist=$((removed_from_blacklist + 1)) || true
            fi
        else
            echo "[SKIP] No public IPv4 detected"
        fi

        # Public IPv6
        local public_ipv6
        public_ipv6=$(nftban_get_public_ip "ipv6")
        if [[ -n "$public_ipv6" ]]; then
            if nftban_add_system_ip "$public_ipv6" "Server public IPv6 (auto-detected)"; then
                protected=$((protected + 1)) || true
            else
                failed=$((failed + 1)) || true
            fi
            # Ensure not in blacklist
            if nftban_remove_from_blacklists "$public_ipv6"; then
                removed_from_blacklist=$((removed_from_blacklist + 1)) || true
            fi
        else
            echo "[SKIP] No public IPv6 detected"
        fi
        echo ""
    fi

    # Step N-1: Cleanup blacklists summary
    local step_cleanup=$((steps - 1))
    echo "[${step_cleanup}/${steps}] Ensuring system IPs not in blacklists..."
    if [[ $removed_from_blacklist -gt 0 ]]; then
        echo "  Removed $removed_from_blacklist IP(s) from blacklists"
    else
        echo "  No conflicts found"
    fi
    echo ""

    # Step N: Summary
    echo "[${steps}/${steps}] Summary"
    echo "  Protected: $protected system IP(s)"
    [[ $failed -gt 0 ]] && echo "  NOT protected: $failed system IP(s), named above"
    echo "  Removed from blacklists: $removed_from_blacklist IP(s)"
    [[ "$quick_mode" == "true" ]] && echo "  Note: Run 'nftban whitelist-system sync' later for public IP detection"
    echo ""
    echo "═══════════════════════════════════════════════════════"

    # Reload nftables if atomic reload available
    # v1.51.0 FIX: Skip reload in quick mode (postinst) — daemon may be stopped,
    # reload would wipe emergency SSH protection rules before whitelist is complete.
    # See: srv2 lockout 2026-03-28 (atomic_reload wiped emergency rules during postinst)
    if [[ "$quick_mode" != "true" ]] && declare -f nftban_atomic_reload >/dev/null 2>&1; then
        echo "" && echo "Syncing to nftables..."
        nftban_atomic_reload 2>/dev/null || true
    fi
    if (( failed > 0 )); then
        echo "ERROR: $failed address(es) were not whitelisted. Run 'nftban whitelist-system sync' from a root shell." >&2
        return 1
    fi
    return 0
}

# =============================================================================
# WHITELIST CURRENT USER (whitelistme)
# =============================================================================

nftban_whitelistme() {
    echo "═══════════════════════════════════════════════════════"
    echo "NFTBan: Whitelist Current User"
    echo "═══════════════════════════════════════════════════════"
    echo ""

    # Detect current user IP
    local current_ip
    current_ip=$(nftban_get_current_user_ip)

    if [[ -z "$current_ip" ]]; then
        echo "❌ ERROR: Could not detect your IP address"
        echo ""
        echo "Possible reasons:"
        echo "  • You are on the local console (not SSH)"
        echo "  • Connection info not available"
        echo ""
        echo "To manually whitelist your IP:"
        echo "  nftban whitelist add --static <YOUR_IP>   (permanent, from a root shell)"
        echo "  nftban whitelist add <YOUR_IP>            (until the next sync or rebuild)"
        echo ""
        return 1
    fi

    echo "Detected your IP: $current_ip"
    echo ""

    # Check if already whitelisted
    if nftban_is_ip_whitelisted "$current_ip"; then
        echo "✓ Your IP is already whitelisted!"
        echo ""
        return 0
    fi

    # Ask for confirmation
    echo "⚠️  This will add your IP to the system whitelist"
    # v1.241 (UX-WHITELIST-ABSOLUTE-NEVER-BLOCKED-CLAIM): state the mechanism per path, not an
    # absolute. install/nftables/nftables.conf.tpl: the input chains ACCEPT @whitelist_ipv4/6
    # (Phase 1 TRUSTED) before the ban sets, rate limits and the port rules; the forward chains only exempt
    # it from the ban drops (ip saddr != @whitelist_*) and accept nothing for it. Other
    # firewalls are not covered.
    echo "   (Host input: NFTBan accepts it before any ban, rate limit or port rule;"
    echo "    forwarded traffic: exempt from bans only)"
    echo ""
    read -p "Type 'YES' to confirm: " confirm

    if [[ "$confirm" != "YES" ]]; then
        echo "Cancelled."
        return 1
    fi

    # Add to whitelist
    if nftban_add_system_ip "$current_ip" "Current user (whitelistme on $(date +'%Y-%m-%d'))"; then
        echo ""
        echo "✓ SUCCESS! Your IP has been whitelisted"
        echo ""
        echo "IP: $current_ip"
        echo "Status: Protected from all bans"
        echo ""

        # Reload nftables if available
        if declare -f nftban_atomic_reload >/dev/null 2>&1; then
            echo "Syncing to nftables..."
            nftban_atomic_reload
            echo ""
        fi

        echo "═══════════════════════════════════════════════════════"
        return 0
    else
        echo ""
        echo "❌ ERROR: Failed to whitelist your IP"
        return 1
    fi
}

# =============================================================================
# SHOW SYSTEM WHITELIST
# =============================================================================

nftban_show_system_whitelist() {
    # Check for --json flag
    local json_output=false
    if [[ "${1:-}" == "--json" ]]; then
        json_output=true
    fi

    if [[ ! -f "$NFTBAN_WHITELIST_SYSTEM" ]]; then
        if [[ "$json_output" == true ]]; then
            json_output_error "System whitelist not found: $NFTBAN_WHITELIST_SYSTEM"
        else
            echo "❌ System whitelist not found: $NFTBAN_WHITELIST_SYSTEM"
            echo ""
            echo "Run: nftban whitelist-system sync"
        fi
        return 1
    fi

    # Extract IPs
    local ipv4_list ipv6_list
    ipv4_list=$(grep -E "^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+" "$NFTBAN_WHITELIST_SYSTEM" 2>/dev/null | awk '{print $1}' || true)
    ipv6_list=$(grep -E "^[0-9a-fA-F]*:[0-9a-fA-F:]*" "$NFTBAN_WHITELIST_SYSTEM" 2>/dev/null | awk '{print $1}' || true)

    if [[ "$json_output" == true ]]; then
        # JSON output
        local ipv4_json ipv6_json
        if [[ -n "$ipv4_list" ]]; then
            ipv4_json=$(echo "$ipv4_list" | jq -R -s -c 'split("\n") | map(select(length > 0))')
        else
            ipv4_json="[]"
        fi

        if [[ -n "$ipv6_list" ]]; then
            ipv6_json=$(echo "$ipv6_list" | jq -R -s -c 'split("\n") | map(select(length > 0))')
        else
            ipv6_json="[]"
        fi

        cat <<EOF
{
  "success": true,
  "data": {
    "file": "$NFTBAN_WHITELIST_SYSTEM",
    "ipv4": $ipv4_json,
    "ipv6": $ipv6_json,
    "total": $(echo "$ipv4_list $ipv6_list" | wc -w)
  }
}
EOF
    else
        # Human-readable output
        echo "═══════════════════════════════════════════════════════"
        echo "NFTBan System Whitelist"
        echo "═══════════════════════════════════════════════════════"
        echo ""
        echo "File: $NFTBAN_WHITELIST_SYSTEM"
        echo ""

        # Count IPs
        local ipv4_count ipv6_count
        ipv4_count=$(echo "$ipv4_list" | wc -w)
        ipv6_count=$(echo "$ipv6_list" | wc -w)

        echo "IPv4: $ipv4_count entries"
        echo "IPv6: $ipv6_count entries"
        echo ""

        echo "Protected IPs:"
        echo ""

        # Show all IPs with comments
        grep -vE "^[[:space:]]*#|^[[:space:]]*$" "$NFTBAN_WHITELIST_SYSTEM" | \
            awk '{
                ip = $1
                comment = ""
                for(i=3; i<=NF; i++) comment = comment $i " "
                printf "  %-40s %s\n", ip, comment
            }' || echo "  (empty)"

        echo ""
        echo "═══════════════════════════════════════════════════════"
    fi
}

# =============================================================================
# EXPORT FUNCTIONS
# =============================================================================
export -f nftban_get_public_ip
export -f nftban_get_current_user_ip
export -f nftban_get_interface_ips
# v1.79.0: Split helpers for truth-domain separation (BUG-1 fix)
export -f nftban_is_ip_in_whitelist_file
export -f nftban_is_ip_in_whitelist_set
export -f nftban_is_ip_whitelisted
export -f nftban_add_system_ip
export -f nftban_whitelist_system_sync
export -f nftban_whitelistme
export -f nftban_show_system_whitelist
