#!/usr/bin/env bash
# =============================================================================
# NFTBan - Firewall Conflict Detection Library
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Detect and report conflicting firewall systems
#
# meta:name="nftban_firewall_conflicts"
# meta:type="lib"
# meta:header="Firewall Conflict Detection"
# meta:version="1.52.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# **Description & Purpose**
# meta:description="Detects fail2ban, iptables-nft, firewalld, ufw and other conflicts"
# meta:input="System state"
# meta:output="Conflict report"
#
# **Inventory & Requirements**
# meta:depends=""
# meta:inventory.files=""
# meta:inventory.binaries="nft,systemctl,iptables"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/fail2ban/jail.conf,/etc/fail2ban/jail.local"
# meta:inventory.systemd_units="fail2ban.service,firewalld.service,iptables.service,ufw.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2026-01-18"
# meta:updated_date="2026-01-18"
# =============================================================================

set -Eeuo pipefail

# =============================================================================
# CONFLICT SEVERITY LEVELS
# =============================================================================
# v1.150 (15.10/16.2): these constants are declared BEFORE the load-guard
# return so they are always bound. The load-guard skips re-running the function
# definitions on a re-source, but if `_NFTBAN_FIREWALL_CONFLICTS_LOADED` is
# inherited (e.g. exported into a child shell that re-sources this file under
# `set -u`), an early return would otherwise leave CONFLICT_* unbound and abort
# the first bare reference (`$CONFLICT_NONE`). Keeping the declares above the
# guard makes double-sourcing safe.
declare -g CONFLICT_NONE=0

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
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/log_append.sh" || true

# v1.240 (RC arm C, C4): nftban_delete_ghost_table_if_empty and nftban_cleanup_ghost_tables
# need nftban_table_content_class and the TC_CONTENT_* values from nftban_table_classify.sh.
# Only the firewall rebuild and autoheal loaded it, so `nftban health conflicts --fix`
# aborted under set -u (TC_CONTENT_EMPTY unbound) in the iptables and firewalld removal
# steps, after the disable and before the remaining conflicts and the summary.
if ! declare -F nftban_table_content_class >/dev/null 2>&1 \
    && [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_table_classify.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/core/nftban_table_classify.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_table_classify.sh" 2>/dev/null || true
fi
: "${TC_CONTENT_ABSENT:=TC_CONTENT_ABSENT}"
: "${TC_CONTENT_EMPTY:=TC_CONTENT_EMPTY}"
: "${TC_CONTENT_POPULATED:=TC_CONTENT_POPULATED}"
: "${TC_CONTENT_UNREADABLE:=TC_CONTENT_UNREADABLE}"

declare -g CONFLICT_INFO=1
declare -g CONFLICT_WARNING=2
declare -g CONFLICT_CRITICAL=3

# Prevent double-loading (functions/arrays below are re-initialised only once)
# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${_NFTBAN_FIREWALL_CONFLICTS_LOADED:-}" ]] \
    && declare -F _nftban_detect_external_load >/dev/null && return 0
_NFTBAN_FIREWALL_CONFLICTS_LOADED=1

# v1.236: direct nft writes go through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh"

# Global arrays to store detected conflicts
declare -ga NFTBAN_FIREWALL_CONFLICTS=()
declare -ga NFTBAN_FIREWALL_FIXES=()
declare -g NFTBAN_FIREWALL_SEVERITY=$CONFLICT_NONE

# =============================================================================
# FAIL2BAN DETECTION
# =============================================================================

nftban_detect_fail2ban() {
    # Detect fail2ban installation and configuration
    # Returns: 0=not found, 1=found inactive, 2=found active, 3=active with nftables conflict

    local status=0
    local backend=""
    local jail_count=0

    # Check if fail2ban is installed
    if ! command -v fail2ban-client &>/dev/null; then
        return 0
    fi

    # Check if service is active
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        status=2

        # Get active jails count
        jail_count=$(fail2ban-client status 2>/dev/null | grep "Number of jail" | awk '{print $NF}' || echo "0")

        # Detect backend type
        if [[ -f /etc/fail2ban/jail.conf ]] || [[ -f /etc/fail2ban/jail.local ]]; then
            # Check for banaction configuration
            for conf in /etc/fail2ban/jail.local /etc/fail2ban/jail.conf /etc/fail2ban/jail.d/*.conf; do
                [[ -f "$conf" ]] || continue
                if grep -q "banaction.*=.*nftables" "$conf" 2>/dev/null; then
                    backend="nftables"
                    break
                elif grep -q "banaction.*=.*iptables" "$conf" 2>/dev/null; then
                    backend="iptables"
                    break
                fi
            done

            # Fallback: check default action
            if [[ -z "$backend" ]]; then
                backend=$(fail2ban-client get sshd banaction 2>/dev/null | head -1 || echo "unknown")
                case "$backend" in
                    *nftables*) backend="nftables" ;;
                    *iptables*) backend="iptables" ;;
                    *) backend="unknown" ;;
                esac
            fi
        fi

        # Check for iptables-nft (translation layer creating nftables rules)
        if [[ "$backend" == "iptables" ]] || [[ "$backend" == "unknown" ]]; then
            # Check if iptables is actually iptables-nft
            local ipt_version
            ipt_version=$(iptables --version 2>/dev/null || echo "")
            if [[ "$ipt_version" == *"nf_tables"* ]]; then
                backend="iptables-nft"
                status=3  # Critical conflict
            fi
        elif [[ "$backend" == "nftables" ]]; then
            status=3  # Direct nftables conflict
        fi

        # Store detection info
        NFTBAN_FIREWALL_CONFLICTS+=("FAIL2BAN: Active with $jail_count jail(s), backend=$backend")

        if [[ $status -eq 3 ]]; then
            NFTBAN_FIREWALL_CONFLICTS+=("  CRITICAL: fail2ban creates conflicting nftables rules")
            NFTBAN_FIREWALL_CONFLICTS+=("  └─ Creates 'ip filter' table that conflicts with nftban")
            NFTBAN_FIREWALL_FIXES+=("Disable fail2ban — NFTBan's native login monitoring replaces it:")
            NFTBAN_FIREWALL_FIXES+=("  systemctl stop fail2ban && systemctl disable fail2ban")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
        else
            NFTBAN_FIREWALL_FIXES+=("Consider disabling fail2ban in favor of nftban:")
            NFTBAN_FIREWALL_FIXES+=("  systemctl stop fail2ban && systemctl disable fail2ban")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_WARNING ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_WARNING
        fi
    elif systemctl is-enabled --quiet fail2ban 2>/dev/null; then
        status=1
        NFTBAN_FIREWALL_CONFLICTS+=("FAIL2BAN: Enabled but not running")
        NFTBAN_FIREWALL_FIXES+=("Disable fail2ban to prevent future conflicts:")
        NFTBAN_FIREWALL_FIXES+=("  systemctl disable fail2ban")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
    fi

    return $status
}

# =============================================================================
# IPTABLES-NFT DETECTION (Translation Layer) - REQUIRED FOR CPANEL
# =============================================================================

nftban_detect_iptables_nft() {
    # Detect if iptables is using nf_tables backend (iptables-nft)
    # This creates shadow nftables rules that conflict with native nftables
    # Used by cPanel detection - DO NOT REMOVE
    # Returns: 0=not found, 1=iptables-nft detected, 2=active rules found

    local status=0

    # Check if iptables exists
    if ! command -v iptables &>/dev/null; then
        return 0
    fi

    # Check iptables backend
    local ipt_version
    ipt_version=$(iptables --version 2>/dev/null || echo "")

    if [[ "$ipt_version" == *"nf_tables"* ]]; then
        status=1

        # Check for active iptables rules that create nftables tables
        local rule_count
        rule_count=$(iptables -S 2>/dev/null | grep -cv "^-P" 2>/dev/null || true)
        rule_count="${rule_count//[^0-9]/}"
        [[ -z "$rule_count" ]] && rule_count=0

        # Check if all policies are ACCEPT (passthrough mode - harmless)
        local drop_policies
        drop_policies=$(iptables -S 2>/dev/null | grep -c "^-P.*DROP\|^-P.*REJECT" 2>/dev/null || true)
        drop_policies="${drop_policies//[^0-9]/}"
        [[ -z "$drop_policies" ]] && drop_policies=0

        if [[ $rule_count -gt 0 ]]; then
            status=2
            # Only log INFO - actual conflict severity determined by priority check
            # in nftban_detect_conflicting_tables which assesses if NFTBan runs first
            NFTBAN_FIREWALL_CONFLICTS+=("IPTABLES-NFT: $rule_count rules (priority check determines safety)")

            # Don't set severity here - let nftban_detect_conflicting_tables handle it
            # That function checks if NFTBan's priority (-100) runs before filter (0)
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO

            NFTBAN_FIREWALL_FIXES+=("Flush iptables-nft: iptables -F && iptables -X && ip6tables -F && ip6tables -X")
        elif [[ $drop_policies -eq 0 ]]; then
            # Only default ACCEPT policies, no rules - this is harmless passthrough
            # Don't even report as conflict, just note it exists
            status=1
            # No severity increase - iptables-nft with ACCEPT policies is harmless
        fi
    fi

    return $status
}

# =============================================================================
# IPTABLES SERVICE DETECTION (iptables.service / ip6tables.service)
# =============================================================================

nftban_detect_iptables_service() {
    # Detect if iptables.service or ip6tables.service is active
    # These are systemd services that manage iptables rules
    # Returns: 0=not active, 1=service active

    local status=0 _u

    # v1.240: same unit set as the --fix arm (adds netfilter-persistent); the fix hint points at
    # --fix, which backs up first and does not stop the service live when a container runtime
    # is active (on EL `systemctl disable --now iptables` flushes Docker NAT too).
    while IFS= read -r _u; do
        if systemctl is-active --quiet "$_u" 2>/dev/null; then
            status=1
            NFTBAN_FIREWALL_CONFLICTS+=("IPTABLES: ${_u}.service is ACTIVE")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
            NFTBAN_FIREWALL_FIXES+=("Disable ${_u}: nftban health conflicts --fix (backs up first, then disables ${_u} and the other firewalls it lists; asks first unless --yes)")
        fi
    done < <(_nftban_iptables_units)

    return $status
}

# =============================================================================
# XTABLES COMPAT DETECTION (xt target rules in live nftables)
# =============================================================================

nftban_detect_xt_compat() {
    # Detect xtables compatibility rules in the live nftables ruleset
    # These are created when iptables-nft translates iptables rules to nftables
    # and indicate active iptables-nft usage that may conflict with NFTBan
    # Returns: 0=not found, 1=xt compat rules detected

    local status=0

    # Check if nft command exists
    if ! command -v nft &>/dev/null; then
        return 0
    fi

    # Check live ruleset for xt target or xtables compat markers
    #
    # v1.231.0 (Lane H): NO PIPELINE. `nft list ruleset | grep -q` under
    # `set -o pipefail` yields 141 on a MATCH -- grep exits at the first hit,
    # nft keeps writing, fills the 64 KiB pipe buffer and takes SIGPIPE -- and
    # the if-TRUE branch below IS the detection, so a MATCH read as no-match.
    # Measured against this function with a stubbed `nft`: 30/30 false "no
    # conflict" at 131 KB and at 193 KB (fleet ruleset size) with the marker on
    # line 3; correct at <=64 KB. This is the same ruling already recorded at
    # the CSF and cPHulk detectors below -- the sweep had not reached here.
    local _xt_ruleset
    _xt_ruleset=$(nft list ruleset 2>/dev/null) || _xt_ruleset=""
    if [[ "$_xt_ruleset" == *"xt target"* || "$_xt_ruleset" == *"xtables compat"* ]]; then
        status=1
        NFTBAN_FIREWALL_CONFLICTS+=("XT-COMPAT: iptables-nft compatibility rules detected in live ruleset")
        NFTBAN_FIREWALL_CONFLICTS+=("  └─ These rules are created by iptables-nft and may conflict with NFTBan")
        NFTBAN_FIREWALL_FIXES+=("Flush iptables-nft rules to remove xt compat entries:")
        NFTBAN_FIREWALL_FIXES+=("  iptables -F && iptables -X && ip6tables -F && ip6tables -X")
        NFTBAN_FIREWALL_FIXES+=("  nft delete table ip filter 2>/dev/null; nft delete table ip6 filter 2>/dev/null")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_WARNING ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_WARNING
    fi

    return $status
}

# =============================================================================
# CONFLICTING NFTABLES TABLES DETECTION
# =============================================================================

nftban_detect_conflicting_tables() {
    # Detect nftables tables that may conflict with nftban
    # Known conflicts: ip filter (iptables-nft), firewalld tables
    # Returns: 0=none, 1=warning, 2=critical

    local status=0

    if ! command -v nft &>/dev/null; then
        return 0
    fi

    # List all nftables tables
    local tables
    tables=$(nft list tables 2>/dev/null || echo "")

    # Get NFTBan's input chain priority (v1.18.0: standardized to 0)
    # shellcheck disable=SC2034  # nftban_priority documents expected default
    local nftban_priority=0
    local actual_nftban_prio
    # `// 0` plus a fallback of 0 made an unreadable chain indistinguishable
    # from a chain at priority 0 — and priority is what the conflict verdict
    # compares. UNKNOWN is carried so the comparison can refuse instead.
    local _prio_raw
    _prio_raw=$(nft -j list chain ip nftban input 2>/dev/null) || _prio_raw=""
    if nftban_has_non_whitespace "$_prio_raw"; then
        actual_nftban_prio=$(printf '%s' "$_prio_raw" | jq -r '.nftables[]? | select(.chain?) | .chain.prio // 0' 2>/dev/null | head -1)
        [[ "$actual_nftban_prio" =~ ^-?[0-9]+$ ]] || actual_nftban_prio="UNKNOWN"
    else
        actual_nftban_prio="UNKNOWN"
    fi

    # Check for known conflicting tables with PRIORITY-BASED SAFETY

    # 1. ip filter (created by iptables-nft, Plesk, CSF, etc.)
    #
    # v1.231.0 (Lane H) -- SHAPE ELIMINATION, not a reproduced defect.
    # The three table-presence tests below and the ghost-table test in
    # nftban_cleanup_ghost_tables were `echo "$tables" | grep -q ...`, the same
    # short-circuit shape this file already banned at the CSF/cPHulk detectors.
    # Their producer is `nft list tables` -- one short line per table -- so the
    # 32 KB where that shape first misses (measured: 6/20 at 32 KB, 14/20 at
    # 64 KB, 20/20 at 96 KB) needs ~1,100 tables and is not production-
    # plausible. They are de-pipelined so the shape does not survive the sweep,
    # NOT because a miss was observed here.
    #
    # `$'\n'"$tables"` + a leading-newline needle reproduces grep's `^` anchor
    # exactly: a prefix match at the start of some line. Semantics unchanged.
    if [[ $'\n'"$tables" == *$'\n'"table ip filter"* ]]; then
        # v1.53.0: Check if table has an INPUT chain before checking priority.
        # Empty tables (no chains) are INFO, not CRITICAL — iptables-nft creates
        # empty tables on any iptables invocation but they have no hooks.
        if nft list chain ip filter INPUT &>/dev/null; then
            local filter_prio
            filter_prio=$(nft -j list chain ip filter INPUT 2>/dev/null | jq -r '.nftables[]? | select(.chain?) | .chain.prio // 0' 2>/dev/null | head -1)
            [[ "$filter_prio" =~ ^-?[0-9]+$ ]] || filter_prio="UNKNOWN"

            if [[ ! "$actual_nftban_prio" =~ ^-?[0-9]+$ || ! "$filter_prio" =~ ^-?[0-9]+$ ]]; then
                # Priority ordering decides whether a foreign table shadows us.
                # With either priority unread that ordering is unknown, and a
                # numeric compare against UNKNOWN would error rather than decide.
                NFTBAN_FIREWALL_CONFLICTS+=("UNKNOWN: 'ip filter' present but a chain priority was unreadable (nftban=$actual_nftban_prio, foreign=$filter_prio) — shadowing NOT ruled out")
            elif [[ "$filter_prio" -le "$actual_nftban_prio" ]]; then
                # CRITICAL: filter table has INPUT hook at competing priority
                status=2
                NFTBAN_FIREWALL_CONFLICTS+=("CRITICAL: 'ip filter' table (priority $filter_prio) runs before NFTBan (priority $actual_nftban_prio)")
                [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
            else
                status=1
                NFTBAN_FIREWALL_CONFLICTS+=("INFO: 'ip filter' table exists (priority $filter_prio) - NFTBan has higher priority")
                [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
            fi
        else
            # Table exists but has no INPUT chain — harmless artifact from iptables-nft
            [[ $status -eq 0 ]] && status=1
            NFTBAN_FIREWALL_CONFLICTS+=("INFO: 'ip filter' table exists but has no hooks (iptables-nft artifact, harmless)")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
        fi
    fi

    # 2. ip6 filter  (see the shape note at the `ip filter` test above)
    if [[ $'\n'"$tables" == *$'\n'"table ip6 filter"* ]]; then
        if nft list chain ip6 filter INPUT &>/dev/null; then
            local filter6_prio
            filter6_prio=$(nft -j list chain ip6 filter INPUT 2>/dev/null | jq -r '.nftables[]? | select(.chain?) | .chain.prio // 0' 2>/dev/null | head -1)
            [[ "$filter6_prio" =~ ^-?[0-9]+$ ]] || filter6_prio="UNKNOWN"

            if [[ ! "$actual_nftban_prio" =~ ^-?[0-9]+$ || ! "$filter6_prio" =~ ^-?[0-9]+$ ]]; then
                # Priority ordering decides whether a foreign table shadows us.
                # With either priority unread that ordering is unknown, and a
                # numeric compare against UNKNOWN would error rather than decide.
                NFTBAN_FIREWALL_CONFLICTS+=("UNKNOWN: 'ip6 filter' present but a chain priority was unreadable (nftban=$actual_nftban_prio, foreign=$filter6_prio) — shadowing NOT ruled out")
            elif [[ "$filter6_prio" -le "$actual_nftban_prio" ]]; then
                status=2
                NFTBAN_FIREWALL_CONFLICTS+=("CRITICAL: 'ip6 filter' table (priority $filter6_prio) runs before NFTBan")
                [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
            else
                status=1
                NFTBAN_FIREWALL_CONFLICTS+=("INFO: 'ip6 filter' table exists (priority $filter6_prio) - NFTBan runs first (safe)")
                [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
            fi
        else
            [[ $status -eq 0 ]] && status=1
            NFTBAN_FIREWALL_CONFLICTS+=("INFO: 'ip6 filter' table exists but has no hooks (harmless)")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
        fi
    fi

    # 3. firewalld tables (always critical - it manages the entire firewall)
    if [[ $'\n'"$tables" == *$'\n'"table inet firewalld"* ]]; then
        status=2
        NFTBAN_FIREWALL_CONFLICTS+=("CRITICAL: firewalld table exists - conflicts with NFTBan")
        NFTBAN_FIREWALL_CONFLICTS+=("  └─ FIX: systemctl stop firewalld && systemctl disable firewalld")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
    fi

    # 4. Check for INPUT chain priority conflicts (non-nftban chains only)
    # v1.18.0: nftban uses priority 0 for input in both ip/ip6 nftban tables
    # We need to detect if OTHER tables have INPUT chains that might conflict
    local non_nftban_input_chains
    non_nftban_input_chains=""

    # Get tables and check each one for input chains
    local table_line
    while IFS= read -r table_line; do
        [[ -z "$table_line" ]] && continue
        # Skip nftban tables (ip nftban, ip6 nftban)
        if [[ "$table_line" == *"nftban"* ]]; then
            continue
        fi
        # Check if this non-nftban table has an input chain
        local table_input
        table_input=$(nft list table $table_line 2>/dev/null | grep -E "hook input.*priority" || true)
        if [[ -n "$table_input" ]]; then
            non_nftban_input_chains+="$table_line: $table_input"$'\n'
        fi
    done < <(echo "$tables" | sed 's/^table //' 2>/dev/null || true)

    if [[ -n "$non_nftban_input_chains" ]]; then
        local other_priorities
        other_priorities=$(echo "$non_nftban_input_chains" | grep -oE "priority [^;]+" | sort -u || echo "")
        if [[ -n "$other_priorities" ]]; then
            NFTBAN_FIREWALL_CONFLICTS+=("INPUT CHAINS: Non-nftban tables have input hooks")
            NFTBAN_FIREWALL_CONFLICTS+=("  └─ Tables: $(echo "$non_nftban_input_chains" | cut -d: -f1 | tr '\n' ' ')")
            [[ $status -eq 0 ]] && status=1
            # Only WARNING if priority could conflict (>= 0)
            local high_prio
            high_prio=$(echo "$other_priorities" | grep -oE '[-0-9]+' | awk '$1 >= 0' | head -1 || true)
            if [[ -n "$high_prio" ]]; then
                [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_WARNING ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_WARNING
            else
                [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
            fi
        fi
    fi

    return $status
}

# =============================================================================
# FIREWALLD DETECTION
# =============================================================================

nftban_detect_firewalld() {
    # Detect firewalld status
    # Returns: 0=not found, 1=enabled, 2=active

    local status=0

    if ! command -v firewall-cmd &>/dev/null; then
        return 0
    fi

    if systemctl is-active --quiet firewalld 2>/dev/null; then
        status=2
        NFTBAN_FIREWALL_CONFLICTS+=("FIREWALLD: ACTIVE - Critical conflict with nftban")
        NFTBAN_FIREWALL_FIXES+=("Disable firewalld:")
        NFTBAN_FIREWALL_FIXES+=("  systemctl stop firewalld && systemctl disable firewalld")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
    elif systemctl is-enabled --quiet firewalld 2>/dev/null; then
        status=1
        NFTBAN_FIREWALL_CONFLICTS+=("FIREWALLD: Enabled but not running")
        NFTBAN_FIREWALL_FIXES+=("Disable firewalld to prevent future conflicts:")
        NFTBAN_FIREWALL_FIXES+=("  systemctl disable firewalld")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_WARNING ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_WARNING
    fi

    return $status
}

# =============================================================================
# UFW DETECTION
# =============================================================================

nftban_detect_ufw() {
    # Detect ufw status
    # Returns: 0=not found, 1=installed inactive, 2=active
    # v1.23.0 FIX (P0-4): Use systemctl is-active as primary check (matches postinst behavior)
    # `command -v ufw` finds the binary even when UFW is completely disabled/inactive

    local status=0

    # Primary check: is the service actually running?
    if systemctl is-active ufw.service &>/dev/null; then
        status=2
        NFTBAN_FIREWALL_CONFLICTS+=("UFW: ACTIVE - Critical conflict with nftban")
        NFTBAN_FIREWALL_FIXES+=("Disable ufw:")
        NFTBAN_FIREWALL_FIXES+=("  ufw disable")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
        return $status
    fi

    # Secondary check: binary installed but not active (INFO only)
    if command -v ufw &>/dev/null; then
        status=1
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
    fi

    return $status
}

# =============================================================================
# CPANEL / CPHULK DETECTION (SPECIAL CASE)
# =============================================================================

nftban_is_cpanel_environment() {
    # Detect if this is a cPanel server
    # Returns: 0=yes (cPanel), 1=no

    if [[ -d /usr/local/cpanel ]] && [[ -f /usr/local/cpanel/cpanel ]]; then
        return 0
    fi
    return 1
}

nftban_detect_cphulk() {
    # Detect cPHulk (cPanel's brute force protection)
    # NOTE: cPHulk is an EXCEPTION - it's tightly integrated with cPanel
    # and designed to coexist. We report it as INFO, not CRITICAL.
    # Returns: 0=not found, 1=found inactive, 2=found active

    local status=0

    # Only check on cPanel systems
    if ! nftban_is_cpanel_environment; then
        return 0
    fi

    # Check if cPHulk is enabled
    local cphulk_enabled=0
    if [[ -f /var/cpanel/cphulkd.conf ]]; then
        if grep -q "^enable_cphulk=1" /var/cpanel/cphulkd.conf 2>/dev/null; then
            cphulk_enabled=1
        fi
    fi

    # Check if cphulkd is running
    if pgrep -x cphulkd &>/dev/null || systemctl is-active --quiet cphulkd 2>/dev/null; then
        status=2
        NFTBAN_FIREWALL_CONFLICTS+=("CPHULK: Active (cPanel brute-force protection)")
        NFTBAN_FIREWALL_CONFLICTS+=("  └─ INFO: cPHulk is designed to coexist with nftban")
        NFTBAN_FIREWALL_CONFLICTS+=("  └─ NFTBan monitors cPHulk logs at: /usr/local/cpanel/logs/cphulkd.log")
        # INFO only - not a conflict requiring action
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
    elif [[ $cphulk_enabled -eq 1 ]]; then
        status=1
        NFTBAN_FIREWALL_CONFLICTS+=("CPHULK: Enabled but not running")
        [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
    fi

    return $status
}

# =============================================================================
# CSF / OTHER SECURITY TOOLS
# =============================================================================

# _nftban_csf_activity — PURE observation of CSF activity. v1.229.0 R0.
#
# Emits exactly one of: active | not-active | cannot-verify
#
# INVARIANT (release-blocking): this function MUST NOT execute `csf`, `lfd`, or
# any other vendor firewall binary. `csf -s` STARTS CSF — using it as a probe
# re-armed a competing firewall from `nftban firewall conflicts`, `nftban
# health`, and the maintenance/health TIMERS (unattended root).
#
# Empty output from BOTH queries means systemctl/D-Bus is unusable (container,
# degraded host) — that is cannot-verify, NOT "disabled". Modern systemd prints
# `inactive` for a not-found unit, which is correctly not-active.
#
# No pipelines: `producer | grep -q` under `set -o pipefail` yields 141 on a
# MATCH and silently reads as no-match.
_nftban_csf_activity() {
    local out unit saw_output=0
    for unit in csf.service lfd.service; do
        out=$(systemctl is-active "$unit" 2>/dev/null)
        [[ -n "$out" ]] && saw_output=1
        [[ "$out" == "active" ]] && { echo "active"; return 0; }
    done
    [[ $saw_output -eq 0 ]] && { echo "cannot-verify"; return 0; }
    echo "not-active"
}

nftban_detect_csf() {
    # Detect ConfigServer Firewall (CSF)
    # Returns: 0=not found, 1=installed but disabled, 2=active

    local status=0

    if [[ -f /etc/csf/csf.conf ]] || command -v csf &>/dev/null; then
        status=1

        # v1.229.0 R0 SITE 1 — CSF OBSERVATION PURITY.
        #
        # REMOVED: `csf -s 2>&1 | grep -q "csf is enabled"`. `csf -s` is CSF's
        # START command, not a status query: it installed 129 kernel rules on a
        # host where CSF was inactive (measured 0 -> 129, el9-clean 2026-08-11).
        # An observation path must never execute a vendor firewall binary.
        #
        # CORRECTED: activity is `csf.service` OR `lfd.service`. The old test
        # asked only about `lfd`, so a host with csf.service active and lfd
        # failed was reported "disabled (no conflict)" while enforcing.
        #
        # No pipelines here: `producer | grep -q` under `set -o pipefail`
        # returns 141 on match and reads as NOT-FOUND.
        local csf_activity
        csf_activity="$(_nftban_csf_activity)"

        if [[ "$csf_activity" == "cannot-verify" ]]; then
            # Observation failed — assert neither ACTIVE nor DISABLED. UNKNOWN
            # must never cross the observation -> mutation boundary, so severity
            # is capped at INFO: destructive drift consumers key on CRITICAL.
            NFTBAN_FIREWALL_CONFLICTS+=("CSF: Installed — state CANNOT-VERIFY (systemd unavailable)")
            NFTBAN_FIREWALL_CONFLICTS+=("  └─ CSF activity could not be observed; no safety claim is made")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_INFO ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_INFO
        elif [[ "$csf_activity" == "active" ]]; then
            # CSF is actually running
            status=2
            if grep -q "^TESTING = \"0\"" /etc/csf/csf.conf 2>/dev/null; then
                NFTBAN_FIREWALL_CONFLICTS+=("CSF: ACTIVE (production mode)")
            else
                NFTBAN_FIREWALL_CONFLICTS+=("CSF: ACTIVE (testing mode)")
            fi
            NFTBAN_FIREWALL_CONFLICTS+=("  └─ CSF uses iptables which conflicts with nftban")
            NFTBAN_FIREWALL_FIXES+=("Disable CSF:")
            NFTBAN_FIREWALL_FIXES+=("  csf -x")
            [[ $NFTBAN_FIREWALL_SEVERITY -lt $CONFLICT_CRITICAL ]] && NFTBAN_FIREWALL_SEVERITY=$CONFLICT_CRITICAL
        else
            # CSF installed but disabled - no conflict
            NFTBAN_FIREWALL_CONFLICTS+=("CSF: Installed but DISABLED (no conflict)")
            # Don't change severity - disabled CSF is not a conflict
        fi
    fi

    return $status
}

# =============================================================================
# MAIN DETECTION FUNCTION
# =============================================================================

nftban_detect_all_conflicts() {
    # Run all conflict detection and return overall severity
    # Returns: CONFLICT_NONE(0), CONFLICT_INFO(1), CONFLICT_WARNING(2), CONFLICT_CRITICAL(3)

    # Reset global state
    NFTBAN_FIREWALL_CONFLICTS=()
    NFTBAN_FIREWALL_FIXES=()
    NFTBAN_FIREWALL_SEVERITY=$CONFLICT_NONE

    # Run all detectors (order matters for reporting)
    nftban_detect_fail2ban || true
    nftban_detect_iptables_nft || true
    nftban_detect_iptables_service || true
    nftban_detect_xt_compat || true
    nftban_detect_conflicting_tables || true
    nftban_detect_firewalld || true
    nftban_detect_ufw || true
    nftban_detect_csf || true
    nftban_detect_cphulk || true  # INFO level only - cPHulk coexists with nftban

    return $NFTBAN_FIREWALL_SEVERITY
}

# nftban_other_firewalls_active — the other firewalls that are ACTIVE on this host, one per line:
# "<name>" or "<name>|unknown" when it is configured on but its state could not be read. Read-only,
# from the detectors above (run in a subshell: their report arrays stay out of the caller).
# v1.242: used by `nftban status` when NFTBan itself is not active. It says nothing about what the
# other firewall blocks.
nftban_other_firewalls_active() (
    declare -a NFTBAN_FIREWALL_CONFLICTS=() NFTBAN_FIREWALL_FIXES=()
    NFTBAN_FIREWALL_SEVERITY=0
    local rc=0 o u
    nftban_detect_firewalld >/dev/null || rc=$?
    [[ $rc -eq 2 ]] && echo firewalld
    # ufw.service is "active" also when ufw itself is switched off, so ufw is asked; without root it
    # does not answer and its own switch (ufw.conf) is the best evidence.
    if command -v ufw >/dev/null 2>&1; then
        o=$(LC_ALL=C ufw status 2>/dev/null) || o=""
        if [[ "$o" == "Status: active"* ]]; then echo ufw
        elif [[ "$o" != "Status: "* ]] && grep -qE '^ENABLED="?yes' "${NFTBAN_UFW_CONF:-/etc/ufw/ufw.conf}" 2>/dev/null; then echo "ufw|unknown"; fi
    fi
    while IFS= read -r u; do
        systemctl is-active --quiet "$u" 2>/dev/null && echo "$u"
    done < <(_nftban_iptables_units)
    if [[ -f /etc/csf/csf.conf ]] || command -v csf >/dev/null 2>&1; then
        case "$(_nftban_csf_activity)" in active) echo csf ;; cannot-verify) echo "csf|unknown" ;; esac
    fi
    return 0
)

# =============================================================================
# REPORTING FUNCTIONS
# =============================================================================

nftban_report_conflicts() {
    # Print conflict report to stdout
    # Usage: nftban_report_conflicts [--quiet]

    local quiet="${1:-}"

    if [[ ${#NFTBAN_FIREWALL_CONFLICTS[@]} -eq 0 ]]; then
        [[ "$quiet" != "--quiet" ]] && echo "No firewall conflicts detected"
        return 0
    fi

    echo "=============================================="
    echo "FIREWALL CONFLICT REPORT"
    echo "=============================================="
    echo ""

    # Print conflicts
    for conflict in "${NFTBAN_FIREWALL_CONFLICTS[@]}"; do
        echo "$conflict"
    done

    # Print fixes if any
    if [[ ${#NFTBAN_FIREWALL_FIXES[@]} -gt 0 ]]; then
        echo ""
        echo "RECOMMENDED FIXES:"
        echo "------------------"
        for fix in "${NFTBAN_FIREWALL_FIXES[@]}"; do
            echo "$fix"
        done
    fi

    echo ""
    echo "Severity: $(nftban_severity_to_string $NFTBAN_FIREWALL_SEVERITY)"

    return $NFTBAN_FIREWALL_SEVERITY
}

nftban_severity_to_string() {
    local severity="${1:-0}"
    case $severity in
        0) echo "NONE (OK)" ;;
        1) echo "INFO" ;;
        2) echo "WARNING" ;;
        3) echo "CRITICAL" ;;
        *) echo "UNKNOWN" ;;
    esac
}

# =============================================================================
# SERVICE-ALERTS EMISSION (v1.138 PR-B, SEC-BYPASS-ALERT)
# =============================================================================
# Emit firewall conflict/bypass alerts to service-alerts.log when severity is
# WARNING (2) or CRITICAL (3). No emission for NONE (0) or INFO (1) — INFO is
# the deliberate cPHulk-coexists state and is not a real alert.
#
# Reads (no detector logic here, no kernel reads): the existing globals
#   NFTBAN_FIREWALL_CONFLICTS[]  ("TAG: detail" primary lines + indented
#                                 "  └─ …" sub-lines from nftban_detect_*)
#   NFTBAN_FIREWALL_SEVERITY     CONFLICT_NONE|INFO|WARNING|CRITICAL
#
# Writes (best-effort, never aborts the caller):
#   ${NFTBAN_LOG_DIR}/service-alerts.log              — one deterministic line
#                                                       per primary entry
#   ${NFTBAN_DATA_DIR}/alert_throttle_firewall_<svc>  — last-emit unix timestamp
#   ${NFTBAN_DATA_DIR}/alert_throttle_firewall_<svc>.sev  — last-emit severity
#                                                            (R3 escalation gate)
#   ${NFTBAN_DATA_DIR}/alert_throttle_firewall_<svc>.lock — per-service flock
#                                                            (R1 parallel safety)
#
# Throttle: default 3600s; override via NFTBAN_ALERT_THROTTLE_SECONDS.
# Namespace: `alert_throttle_firewall_<svc>` — distinct from the OnFailure
# worker's `alert_throttle_<unit>` so the two cannot collide.
#
# Audit residuals R1–R7 from V1_138_PR_B_DUPLICATE_ALERT_LOGS_THIRD_AUDIT.md
# are closed in this implementation:
#   R1 — per-service flock around the read/check/emit/write critical section,
#        so two concurrent invocations (timer + manual `nftban health`) cannot
#        both observe a stale throttle and both emit. Falls back lock-free if
#        the `flock` binary is unavailable.
#   R2 — corrupt/non-numeric throttle file content is treated as stale (0).
#   R3 — severity escalation (WARNING→CRITICAL) inside the throttle window
#        re-emits exactly once and stamps the higher severity. The reverse
#        (CRITICAL stays CRITICAL, or CRITICAL→WARNING) stays throttled.
#   R4 — future-dated throttle timestamps (clock skew) are clamped to 0 so
#        the alert is not silently suppressed forever.
#   R5 — same TAG appearing twice in one array is correctly deduped within
#        the run (first entry stamps throttle; second entry hits fresh
#        throttle). Documented + tested.
#   R6 — non-writable log path: the function exits 0 cleanly (best-effort
#        contract preserved).
#   R7 — sanitizer rule below is **firewall-namespace-specific**: it accepts
#        [a-zA-Z0-9_] and collapses everything else (including '-') to '_'.
#        This deliberately differs from the OnFailure worker's regex (which
#        collapses '_' too); both remain namespace-correct because the prefix
#        `alert_throttle_firewall_` already disambiguates from the worker's
#        `alert_throttle_`.
#
# Line format (deterministic, grep-testable, non-metric):
#   [YYYY-MM-DD HH:MM:SS] [SEVERITY] [FW-CONFLICT] service=<name> detail=<short>
nftban_emit_firewall_conflict_alerts() {
    # Guard: severity below WARNING → no alert (INFO covers cPHulk coexists).
    local severity="${NFTBAN_FIREWALL_SEVERITY:-0}"
    [[ "$severity" -ge "${CONFLICT_WARNING:-2}" ]] || return 0
    [[ "${#NFTBAN_FIREWALL_CONFLICTS[@]}" -gt 0 ]] || return 0

    local log_dir data_dir alert_log throttle_secs
    log_dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
    data_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}"
    # v1.242: only root can write there. The health unit runs as the nftban account, so it could not take the
    # lock below and never wrote the alert; it keeps these files in alerts/ (nftban-owned, build/fhs-spec.yaml).
    [[ "${EUID:-$(id -u)}" -eq 0 ]] || data_dir="${data_dir}/alerts"
    alert_log="${log_dir}/service-alerts.log"
    throttle_secs="${NFTBAN_ALERT_THROTTLE_SECONDS:-3600}"

    local severity_str now timestamp
    severity_str="$(nftban_severity_to_string "$severity")"
    now="$(date +%s)"
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # R6: soft-fail mkdirs — non-writable log/data dir returns 0 (the contract
    # is "never abort the health check on emitter trouble"). Lab-tested by
    # pointing NFTBAN_LOG_DIR at a read-only /proc/sys path.
    mkdir -p "$log_dir" 2>/dev/null || return 0
    mkdir -p "$data_dir" 2>/dev/null || return 0

    # Detect flock once per invocation. If absent, fall back to lock-free
    # best-effort emission (race-prone — accepted for hosts without util-linux).
    local _have_flock=0
    if command -v flock >/dev/null 2>&1; then
        _have_flock=1
    fi

    local entry tag detail svc key throttle_file sev_file
    for entry in "${NFTBAN_FIREWALL_CONFLICTS[@]}"; do
        # Skip indented sub-entries ("  └─ …", "  CRITICAL: …" produced by
        # detectors as continuation lines) — only primary "TAG: detail" lines.
        [[ "$entry" =~ ^[[:space:]] ]] && continue

        # Primary line shape: "TAG: detail" where TAG is uppercase + [-_0-9].
        if [[ "$entry" =~ ^([A-Z][A-Z0-9_-]*):[[:space:]]+(.+)$ ]]; then
            tag="${BASH_REMATCH[1]}"
            detail="${BASH_REMATCH[2]}"
        else
            continue
        fi

        svc="${tag,,}"
        # R7: firewall-namespace sanitizer (keeps underscore; see header).
        key="${svc//[^a-zA-Z0-9_]/_}"
        throttle_file="${data_dir}/alert_throttle_firewall_${key}"
        sev_file="${throttle_file}.sev"

        # R1: critical section under per-service flock. Subshell so `exit`
        # cleanly releases the lock (FD 9 closes on subshell end). Errors are
        # swallowed by the outer `|| true` so one bad service can't break others.
        (
            if (( _have_flock )); then
                # Non-blocking: another invocation holds this service's lock
                # → skip this service in this run.
                flock -n 9 || exit 2
            fi

            # R2: parse last-emit timestamp; non-numeric / unreadable → stale (0).
            # R4: future-dated last_alert (clock skew) → clamp to 0 (stale).
            local last_alert=0 raw_ts age
            if [[ -f "$throttle_file" && -O "$throttle_file" ]]; then
                raw_ts="$(cat "$throttle_file" 2>/dev/null || true)"
                if [[ "$raw_ts" =~ ^[0-9]+$ ]]; then
                    last_alert=$raw_ts
                fi
            fi
            if (( last_alert > now )); then
                last_alert=0
            fi

            # R3: parse prior severity; non-numeric / missing → 0.
            local prior_sev=0 raw_sev
            if [[ -f "$sev_file" && -O "$sev_file" ]]; then
                raw_sev="$(cat "$sev_file" 2>/dev/null || true)"
                if [[ "$raw_sev" =~ ^[0-9]+$ ]]; then
                    prior_sev=$raw_sev
                fi
            fi

            # Emit decision:
            #   - if age >= throttle_secs: emit (window expired).
            #   - else if severity > prior_sev: emit (escalation override).
            #   - else: throttle (in-window, no escalation).
            age=$(( now - last_alert ))
            if (( age < throttle_secs )) && (( severity <= prior_sev )); then
                exit 3
            fi

            # Deterministic, grep-testable, non-metric line.
            nftban_log_line "$alert_log" "[$timestamp] [$severity_str] [FW-CONFLICT] service=$svc detail=$detail" || true
            [[ "$NFTBAN_LOG_WRITTEN" == 1 ]] || exit 4

            # Stamp throttle + severity. Failure here is non-fatal — the worst
            # case is a duplicate on the next run.
            nftban_put_line "$throttle_file" "$now" 027 || true
            nftban_put_line "$sev_file" "$severity" 027 || true
            exit 0
        ) 9>>"${throttle_file}.lock" 2>/dev/null || true
    done

    return 0
}

nftban_report_conflicts_json() {
    # Output conflict report as JSON
    # Useful for API integration

    local json="{"
    json+="\"severity\":$NFTBAN_FIREWALL_SEVERITY,"
    json+="\"severity_string\":\"$(nftban_severity_to_string $NFTBAN_FIREWALL_SEVERITY)\","

    # Conflicts array
    json+="\"conflicts\":["
    local first=true
    for conflict in "${NFTBAN_FIREWALL_CONFLICTS[@]}"; do
        [[ "$first" == "true" ]] || json+=","
        json+="\"$(echo "$conflict" | sed 's/"/\\"/g')\""
        first=false
    done
    json+="],"

    # Fixes array
    json+="\"fixes\":["
    first=true
    for fix in "${NFTBAN_FIREWALL_FIXES[@]}"; do
        [[ "$first" == "true" ]] || json+=","
        json+="\"$(echo "$fix" | sed 's/"/\\"/g')\""
        first=false
    done
    json+="]"

    json+="}"
    echo "$json"
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_detect_fail2ban
export -f nftban_detect_iptables_nft
export -f nftban_detect_iptables_service
export -f nftban_detect_conflicting_tables
export -f nftban_detect_firewalld
export -f nftban_detect_ufw
export -f nftban_detect_csf
# =============================================================================
# DISTRO DETECTION
# =============================================================================

nftban_detect_distro() {
    # Detect Linux distribution
    # Returns: rhel, debian, arch, unknown

    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release || true
        case "${ID:-}" in
            rhel|centos|rocky|alma|fedora|ol)
                echo "rhel"
                ;;
            debian|ubuntu|linuxmint|pop)
                echo "debian"
                ;;
            arch|manjaro)
                echo "arch"
                ;;
            *)
                # Check ID_LIKE for derivatives
                case "${ID_LIKE:-}" in
                    *rhel*|*fedora*|*centos*)
                        echo "rhel"
                        ;;
                    *debian*|*ubuntu*)
                        echo "debian"
                        ;;
                    *)
                        echo "unknown"
                        ;;
                esac
                ;;
        esac
    else
        echo "unknown"
    fi
}

# shellcheck disable=SC2120  # Function accepts optional args with defaults
nftban_get_pkg_manager() {
    # Get package manager for current distro
    # Returns: dnf, apt, pacman, unknown

    local distro="${1:-$(nftban_detect_distro)}"

    case "$distro" in
        rhel)
            if command -v dnf &>/dev/null; then
                echo "dnf"
            elif command -v yum &>/dev/null; then
                echo "yum"
            else
                echo "unknown"
            fi
            ;;
        debian)
            echo "apt"
            ;;
        arch)
            echo "pacman"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

# =============================================================================
# PANEL DETECTION
# =============================================================================

nftban_detect_panel() {
    # Detect which control panel is installed
    # Returns: cpanel, plesk, directadmin, cwp, cyberpanel, hestia, none

    # cPanel
    if [[ -d /usr/local/cpanel ]] && [[ -f /usr/local/cpanel/cpanel ]]; then
        echo "cpanel"
        return 0
    fi

    # Plesk
    if [[ -d /usr/local/psa ]] && command -v plesk &>/dev/null; then
        echo "plesk"
        return 0
    fi

    # DirectAdmin
    if [[ -d /usr/local/directadmin ]] && [[ -f /usr/local/directadmin/directadmin ]]; then
        echo "directadmin"
        return 0
    fi

    # CWP (CentOS Web Panel / Control Web Panel)
    if [[ -d /usr/local/cwpsrv ]]; then
        echo "cwp"
        return 0
    fi

    # CyberPanel
    if [[ -d /usr/local/CyberCP ]]; then
        echo "cyberpanel"
        return 0
    fi

    # HestiaCP
    if [[ -d /usr/local/hestia ]]; then
        echo "hestia"
        return 0
    fi

    # VestaCP
    if [[ -d /usr/local/vesta ]]; then
        echo "vesta"
        return 0
    fi

    echo "none"
    return 0
}

# =============================================================================
# PANEL-SPECIFIC CONFLICT MAPPING (Panel + Distro aware)
# =============================================================================

# Conflict registry: panel_distro -> "firewall1 firewall2 ..."
# Format: CONFLICT_REGISTRY[panel:distro]="fw1 fw2"
declare -gA NFTBAN_CONFLICT_REGISTRY=(
    # Plesk conflicts per distro
    ["plesk:rhel"]="fail2ban firewalld iptables"
    ["plesk:debian"]="fail2ban ufw iptables"
    ["plesk:default"]="fail2ban ufw firewalld iptables"

    # DirectAdmin conflicts per distro
    ["directadmin:rhel"]="csf firewalld iptables"
    ["directadmin:debian"]="csf ufw iptables"
    ["directadmin:default"]="csf firewalld iptables"

    # cPanel conflicts (cPHulk coexists, don't remove)
    ["cpanel:rhel"]="csf firewalld iptables"
    ["cpanel:debian"]="csf ufw iptables"
    ["cpanel:default"]="csf firewalld iptables"

    # CWP conflicts
    ["cwp:rhel"]="csf firewalld iptables"
    ["cwp:debian"]="csf ufw iptables"
    ["cwp:default"]="csf firewalld iptables"

    # CyberPanel conflicts
    ["cyberpanel:rhel"]="firewalld iptables"
    ["cyberpanel:debian"]="ufw iptables"
    ["cyberpanel:default"]="firewalld ufw iptables"

    # HestiaCP conflicts
    ["hestia:rhel"]="firewalld iptables"
    ["hestia:debian"]="ufw iptables"
    ["hestia:default"]="firewalld ufw iptables"

    # VestaCP conflicts
    ["vesta:rhel"]="firewalld iptables"
    ["vesta:debian"]="ufw iptables"
    ["vesta:default"]="firewalld ufw iptables"

    # Generic server (no panel)
    ["none:rhel"]="firewalld fail2ban csf iptables"
    ["none:debian"]="ufw fail2ban csf iptables"
    ["none:default"]="ufw firewalld fail2ban csf iptables"
)

nftban_get_panel_conflicts() {
    # Get list of conflicting firewalls for panel+distro combination
    # Usage: nftban_get_panel_conflicts [panel] [distro]
    # Returns: Space-separated list of conflicting firewalls

    local panel="${1:-$(nftban_detect_panel)}"
    local distro="${2:-$(nftban_detect_distro)}"

    # Try panel:distro first, then panel:default
    local key="${panel}:${distro}"
    if [[ -n "${NFTBAN_CONFLICT_REGISTRY[$key]:-}" ]]; then
        echo "${NFTBAN_CONFLICT_REGISTRY[$key]}"
    else
        key="${panel}:default"
        echo "${NFTBAN_CONFLICT_REGISTRY[$key]:-}"
    fi
}

# =============================================================================
# FIREWALL REMOVAL FUNCTIONS (Distro-aware)
# =============================================================================

# nftban_delete_ghost_table_if_empty — the ONLY sanctioned way to remove a
# known ghost-table identity. v1.228.11: five independent call sites previously
# ran a bare `nft delete table <name>`; this centralises the content gate so a
# sixth cannot reintroduce the defect by copying the old one-liner.
#
#   EMPTY      -> deleted (rc 0)
#   POPULATED  -> preserved, warned (rc 0 — not an error, a deliberate refusal)
#   UNREADABLE -> preserved, warned (observation failure is never permission)
#   ABSENT     -> no-op (rc 0)
nftban_delete_ghost_table_if_empty() {
    local family="$1" name="$2" quiet="${3:-false}" cclass
    # Without the classifier the content is unknown: preserve (same rule as nftban_cleanup_ghost_tables).
    if declare -F nftban_table_content_class >/dev/null 2>&1; then
        cclass="$(nftban_table_content_class "$family" "$name")"
    else
        cclass="$TC_CONTENT_UNREADABLE"
    fi
    case "$cclass" in
        "$TC_CONTENT_EMPTY")
            nftban_nft_write delete table "$family" "$name" 2>/dev/null || return 0
            [[ "$quiet" == "true" ]] || echo "  Removed ghost table: $family $name (empty skeleton)"
            ;;
        "$TC_CONTENT_POPULATED")
            echo "  WARNING: Populated '$family $name' NOT removed — foreign or unattributed ownership." >&2
            ;;
        "$TC_CONTENT_UNREADABLE")
            echo "  WARNING: Could not classify '$family $name' — PRESERVED; cleanup safety UNVERIFIED." >&2
            ;;
    esac
    return 0
}

# shellcheck disable=SC2120  # Function accepts optional --uninstall flag
nftban_remove_fail2ban() {
    # Remove/disable fail2ban (distro-aware)
    # Usage: nftban_remove_fail2ban [--uninstall]
    # Returns: 0=success, 1=not installed, 2=failed

    local uninstall=false
    [[ "${1:-}" == "--uninstall" ]] && uninstall=true

    if ! command -v fail2ban-client &>/dev/null; then
        return 1
    fi

    echo "Disabling fail2ban..."

    # Flush any bans first
    fail2ban-client unban --all 2>/dev/null || true

    # Stop and disable service
    systemctl stop fail2ban 2>/dev/null || true
    systemctl disable fail2ban 2>/dev/null || true

    # Uninstall if requested
    if [[ "$uninstall" == true ]]; then
        local pkg_mgr
        pkg_mgr=$(nftban_get_pkg_manager)
        case "$pkg_mgr" in
            dnf|yum)
                $pkg_mgr remove -y fail2ban fail2ban-server 2>/dev/null || true
                ;;
            apt)
                apt-get remove -y fail2ban 2>/dev/null || true
                ;;
            pacman)
                pacman -R --noconfirm fail2ban 2>/dev/null || true
                ;;
        esac
        echo "  ✓ fail2ban uninstalled"
    else
        echo "  ✓ fail2ban disabled"
    fi

    return 0
}

# shellcheck disable=SC2120  # Function accepts optional --uninstall flag
nftban_remove_ufw() {
    # Remove/disable ufw (distro-aware)
    # Usage: nftban_remove_ufw [--uninstall]
    # Returns: 0=success, 1=not installed, 2=failed

    local uninstall=false
    [[ "${1:-}" == "--uninstall" ]] && uninstall=true

    if ! command -v ufw &>/dev/null; then
        return 1
    fi

    echo "Disabling ufw..."

    # Disable ufw (flushes rules)
    ufw disable 2>/dev/null || true
    systemctl stop ufw 2>/dev/null || true
    systemctl disable ufw 2>/dev/null || true

    # Uninstall if requested
    if [[ "$uninstall" == true ]]; then
        local pkg_mgr
        pkg_mgr=$(nftban_get_pkg_manager)
        case "$pkg_mgr" in
            apt)
                apt-get remove -y ufw 2>/dev/null || true
                ;;
            pacman)
                pacman -R --noconfirm ufw 2>/dev/null || true
                ;;
        esac
        echo "  ✓ ufw uninstalled"
    else
        echo "  ✓ ufw disabled"
    fi

    return 0
}

# =============================================================================
# CENTRALIZED GHOST TABLE CLEANUP (v1.48.0)
# =============================================================================
# Single shared function for removing non-NFTBan nftables tables.
# Based on LIVE nft state (not package/service detection).
# Idempotent — safe to call from install, update, rebuild, conflict removal.
# =============================================================================

# Known ghost tables left by iptables-nft, firewalld, CSF, fail2ban, etc.
# These are the tables we know are NOT ours and safe to remove.
# v1.228.11: derived from the canonical identity list in nftban_table_classify.sh
# (was an independent copy). Falls back to a literal only if the classifier is
# unavailable, and that fallback is drift-guarded by CI.
# (readonly: set once also when the library runs again under the load-mark rule)
if declare -p _NFTBAN_KNOWN_GHOST_TABLES &>/dev/null; then
    :
elif declare -p _NFTBAN_GHOST_TABLE_IDENTITIES &>/dev/null; then
    readonly -a _NFTBAN_KNOWN_GHOST_TABLES=("${_NFTBAN_GHOST_TABLE_IDENTITIES[@]}")
else
    readonly -a _NFTBAN_KNOWN_GHOST_TABLES=(
        "ip filter" "ip6 filter" "ip nat" "ip6 nat" "ip mangle" "ip6 mangle"
        "ip security" "ip6 security" "inet firewalld" "inet filter"
    )
fi

nftban_cleanup_ghost_tables() {
    # Remove known ghost nftables tables left by other firewalls.
    # Uses LIVE nft state as source of truth.
    # Args: [--quiet] [--report-only]
    # Returns: 0=clean (nothing found or all removed), 1=tables remain (report-only)
    #
    # v1.48.0: Centralized, idempotent ghost table cleanup.
    # Called from: conflict removal, install, update, rebuild, health repair.

    local quiet=false report_only=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quiet|-q) quiet=true; shift ;;
            --report-only) report_only=true; shift ;;
            *) shift ;;
        esac
    done

    if ! command -v nft &>/dev/null; then
        [[ "$quiet" == "false" ]] && echo "  nft not found — skipping ghost table cleanup"
        return 0
    fi

    local live_tables removed=0 found=0
    live_tables=$(nft list tables 2>/dev/null) || return 0

    # v1.228.11 (OPEN_FIREWALL_REBUILD_DELETES_POPULATED_FOREIGN_NFT_TABLES):
    # a name match is NOT ownership evidence. This loop previously ran
    # `nft delete table $ghost` on a bare `grep -qx` name match, so a POPULATED
    # operator-owned table was destroyed by `nftban firewall rebuild` (rc=0) and
    # by `nftban health --fix` — no install, no takeover, no CSF required.
    # Identity now comes from the canonical classifier and CONTENT gates the
    # delete, matching the Go CleanGhostTables posture exactly.
    local preserved=0 unreadable=0
    for ghost in "${_NFTBAN_KNOWN_GHOST_TABLES[@]}"; do
        # v1.231.0 (Lane H) -- SHAPE ELIMINATION (see the note in
        # nftban_detect_conflicting_tables). `grep -qx` is a WHOLE-LINE match,
        # so both the leading and the trailing newline are part of the needle;
        # the trailing $'\n' appended to $live_tables makes the final line
        # matchable after command substitution stripped its newline.
        if [[ $'\n'"$live_tables"$'\n' == *$'\n'"table $ghost"$'\n'* ]]; then
            ((found++)) || true
            if [[ "$report_only" == "true" ]]; then
                [[ "$quiet" == "false" ]] && echo "  Ghost table found: $ghost"
                continue
            fi
            local _fam="${ghost%% *}" _nm="${ghost#* }" _content
            if declare -f nftban_table_content_class &>/dev/null; then
                _content="$(nftban_table_content_class "$_fam" "$_nm")"
            else
                # Canonical classifier unavailable => cannot establish content.
                # Fail CLOSED: preserve. Never delete on unestablished evidence.
                _content="$TC_CONTENT_UNREADABLE"
            fi
            case "$_content" in
                "$TC_CONTENT_EMPTY")
                    if nftban_nft_write delete table $ghost 2>/dev/null; then
                        ((removed++)) || true
                        [[ "$quiet" == "false" ]] && echo "  Removed ghost table: $ghost (empty skeleton)"
                    else
                        [[ "$quiet" == "false" ]] && echo "  WARNING: Failed to remove ghost table: $ghost"
                    fi
                    ;;
                "$TC_CONTENT_POPULATED")
                    ((preserved++)) || true
                    echo "  WARNING: Populated '$ghost' table present — NOT removed (foreign or unattributed ownership)." >&2
                    echo "           It holds rules NFTBan did not create and cannot attribute." >&2
                    echo "           To remove it deliberately: nft delete table $ghost" >&2
                    ;;
                "$TC_CONTENT_UNREADABLE")
                    ((unreadable++)) || true
                    echo "  WARNING: Could not classify '$ghost' — PRESERVED; cleanup safety UNVERIFIED." >&2
                    ;;
                *) : ;;  # ABSENT — raced away between listing and classification
            esac
        fi
    done

    if [[ "$found" -eq 0 ]]; then
        [[ "$quiet" == "false" ]] && echo "  No ghost tables found"
    elif [[ "$report_only" == "true" ]]; then
        # v1.241 UX-13d: `firewall repair-conflicts` does not exist. Ghost tables are removed by
        # `health conflicts --fix` (cmd_health_analysis.sh), which also disables the
        # conflicting firewalls it lists (asks first unless --yes).
        [[ "$quiet" == "false" ]] && echo "  Found $found ghost table(s) — to remove: nftban health conflicts --fix (also disables the conflicting firewalls it lists; asks first unless --yes)"
        return 1
    else
        [[ "$quiet" == "false" ]] && echo "  Cleaned $removed ghost table(s)"
    fi
    return 0
}

# shellcheck disable=SC2120  # Function accepts optional --quiet flag
nftban_validate_hook_authority() {
    # =========================================================================
    # CANONICAL FIREWALL AUTHORITY CLASSIFIER
    # =========================================================================
    # Single source of truth for hook authority validation.
    # Consumers: postinst, health, CLI status, config doctor.
    # Callers MUST NOT implement separate hook detection — use this function.
    #
    # Inspects LIVE kernel nftables state only. No file/package assumptions.
    #
    # v1.241 N-5 (owner rules; HOOK-AUTHORITY-CRITICAL-ON-DOCKER): in nftables a DROP in any
    # base chain is final and an ACCEPT only ends its own chain, so a foreign table hooked at
    # input/forward cannot override NFTBan's policy drop. Foreign hook PRESENCE is therefore
    # not a violation (it was CRITICAL on every Docker host). What decides:
    #   CRITICAL (2): NFTBan's OWN ip/ip6 input or forward chain is missing, not hooked at
    #                  its hook, or not policy drop; or an actual bypass in a foreign table
    #                  (`fwd to` / `dup to`: packets leave without the IP forward hook).
    #   UNKNOWN  (1): something could not be read (unverified is not protected).
    #   WARN     (1): a foreign flowtable (offloaded flows skip the forward hook) or a
    #                  foreign source rewrite (`saddr set`) before NFTBan's checks.
    #   INFO     (0): foreign tables/hooks that coexist; br_netfilter loaded.
    #   OK       (0): only NFTBan tables.
    # br_netfilter and flowtables are never CRITICAL by themselves.
    #
    # Args: [--quiet] [--json]
    # Returns: 0=OK/INFO, 1=WARN/UNKNOWN, 2=CRITICAL
    # Globals set: NFTBAN_HOOK_AUTHORITY_LEVEL (ok|info|warn|unknown|critical)
    #              NFTBAN_HOOK_AUTHORITY_DETAILS (array of detail strings)
    #
    # v1.48.0: Post-cleanup validation step (table-existence only).
    # v1.53.0: Hook-aware rewrite — inspects actual base chain hooks.

    local quiet=false json=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --quiet|-q) quiet=true ;;
            --json) json=true ;;
        esac
        shift
    done

    # Export globals for callers that need structured results
    # shellcheck disable=SC2034  # Consumed by postinst, health, config doctor
    NFTBAN_HOOK_AUTHORITY_LEVEL="unknown"
    NFTBAN_HOOK_AUTHORITY_DETAILS=()

    local critical=0 warn=0 info=0 unknown=0
    local -a critical_details=() warn_details=() info_details=() unknown_details=()

    if ! command -v nft &>/dev/null; then
        ((unknown++)) || true
        unknown_details+=("UNKNOWN: nft not found: hook authority NOT verified")
    fi

    # The shared bypass scanner (pure text) lives with the forward store reader.
    if ! declare -F nftban_forward_bypass_scan >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/nftban_forward.sh
        source "${BASH_SOURCE[0]%/*}/../lib/nftban_forward.sh" 2>/dev/null || true
    fi

    local live_tables="" fam ch own_out own_err
    if [[ $unknown -eq 0 ]]; then
        # NFTBan's own input/forward chains: hooked at their hook and policy drop.
        for fam in ip ip6; do
            for ch in input forward; do
                if ! own_out=$(nft list chain "$fam" nftban "$ch" 2>&1); then
                    # Failure: only nft's error text was captured. Read its first line (bounded; G2).
                    own_err=""; read -r own_err < <(printf '%s\n' "$own_out" 2>/dev/null) || true
                    case "$own_out" in
                        *"No such file or directory"*)
                            ((critical++)) || true
                            critical_details+=("CRITICAL: NFTBan's own $fam $ch chain is missing. Fix: nftban firewall rebuild") ;;
                        *)
                            ((unknown++)) || true
                            unknown_details+=("UNKNOWN: NFTBan's own $fam $ch chain could not be read: $own_err") ;;
                    esac
                    continue
                fi
                if [[ ! "$own_out" =~ hook[[:space:]]+${ch}[[:space:]] ]]; then
                    ((critical++)) || true
                    critical_details+=("CRITICAL: NFTBan's own $fam $ch chain is not hooked at $ch. Fix: nftban firewall rebuild")
                elif [[ ! "$own_out" =~ policy[[:space:]]+drop\; ]]; then
                    ((critical++)) || true
                    critical_details+=("CRITICAL: NFTBan's own $fam $ch chain is not policy drop. Fix: nftban firewall rebuild")
                fi
            done
        done
        if ! live_tables=$(nft list tables 2>/dev/null); then
            ((unknown++)) || true
            unknown_details+=("UNKNOWN: listing the nftables tables failed: foreign tables NOT inspected")
            live_tables=""
        fi
    fi

    local table_line tspec table_content hooks bl lvl txt
    while IFS= read -r table_line; do
        [[ -z "$table_line" ]] && continue
        tspec="${table_line#table }"

        # Skip NFTBan-owned tables (nftban + SYNPROXY raw tables)
        case "$tspec" in
            "ip nftban"|"ip6 nftban"|"ip raw"|"ip6 raw") continue ;;
        esac

        # Foreign table found — inspect its actual base chains
        # shellcheck disable=SC2086  # tspec is "<family> <name>": two words on purpose
        if ! table_content=$(nft list table $tspec 2>/dev/null); then
            ((unknown++)) || true
            unknown_details+=("UNKNOWN: '${tspec}' could not be read: not inspected")
            continue
        fi

        # v1.231.0 (Lane H): NO PIPELINE. `echo "$var" | grep -q` short-circuits and takes
        # SIGPIPE on a large foreign table (a competing firewall's hook was reported CLEAR
        # 0/20 at 128 KB). Bash regex on the variable only.
        hooks=""
        [[ "$table_content" =~ hook[[:space:]]+input ]] && hooks+="input "
        [[ "$table_content" =~ hook[[:space:]]+forward ]] && hooks+="forward "
        [[ "$table_content" =~ hook[[:space:]]+output ]] && hooks+="output "
        [[ "$table_content" =~ hook[[:space:]]+prerouting ]] && hooks+="prerouting "
        [[ "$table_content" =~ hook[[:space:]]+postrouting ]] && hooks+="postrouting "
        [[ "$table_content" =~ hook[[:space:]]+ingress ]] && hooks+="ingress "
        if [[ -n "$hooks" ]]; then
            ((info++)) || true
            info_details+=("INFO: '${tspec}' hooks: ${hooks}(coexists: NFTBan's drop is final; an accept here cannot override it)")
        else
            ((info++)) || true
            info_details+=("INFO: '${tspec}' exists, no hooks (harmless residue)")
        fi

        # Actual bypass paths in this foreign table.
        if declare -F nftban_forward_bypass_scan >/dev/null 2>&1; then
            bl=$(nftban_forward_bypass_scan "$table_content")
            while IFS=$'\t' read -r lvl txt; do
                [[ -n "$lvl" ]] || continue
                case "$lvl" in
                    CRITICAL) ((critical++)) || true; critical_details+=("CRITICAL: bypass: $txt") ;;
                    WARN)     ((warn++)) || true;     warn_details+=("WARN: $txt") ;;
                esac
            done <<< "$bl"
        else
            ((unknown++)) || true
            unknown_details+=("UNKNOWN: bypass scan unavailable (lib/nftban_forward.sh): '${tspec}' fwd/dup/flowtable NOT checked")
        fi
    done < <(printf '%s\n' "$live_tables" 2>/dev/null)

    if [[ -r /proc/sys/net/bridge/bridge-nf-call-iptables ]]; then
        ((info++)) || true
        info_details+=("INFO: br_netfilter loaded (bridge-nf-call-iptables=$(cat /proc/sys/net/bridge/bridge-nf-call-iptables 2>/dev/null || echo '?')): bridged traffic can pass the ip forward hook")
    fi

    NFTBAN_HOOK_AUTHORITY_DETAILS=("${critical_details[@]}" "${unknown_details[@]}" "${warn_details[@]}" "${info_details[@]}")

    # Determine overall level
    local level="ok" retcode=0
    if [[ "$critical" -gt 0 ]]; then
        level="critical"; retcode=2
    elif [[ "$unknown" -gt 0 ]]; then
        level="unknown"; retcode=1
    elif [[ "$warn" -gt 0 ]]; then
        level="warn"; retcode=1
    elif [[ "$info" -gt 0 ]]; then
        level="info"; retcode=0
    fi
    # shellcheck disable=SC2034  # Consumed by postinst, health, config doctor
    NFTBAN_HOOK_AUTHORITY_LEVEL="$level"

    # JSON output
    if [[ "$json" == "true" ]]; then
        echo -n "{\"authority\":\"${level}\",\"critical\":${critical},\"unknown\":${unknown},\"warn\":${warn},\"info\":${info}"
        if [[ ${#NFTBAN_HOOK_AUTHORITY_DETAILS[@]} -gt 0 ]]; then
            echo -n ",\"details\":["
            local first=true d
            for d in "${NFTBAN_HOOK_AUTHORITY_DETAILS[@]}"; do
                [[ "$first" == "true" ]] && first=false || echo -n ","
                d="${d//\\/\\\\}"; d="${d//\"/\\\"}"
                echo -n "\"$d\""
            done
            echo -n "]"
        fi
        echo "}"
        return $retcode
    fi

    # Text output
    if [[ "$quiet" == "false" ]]; then
        local d
        for d in "${NFTBAN_HOOK_AUTHORITY_DETAILS[@]}"; do echo "  $d"; done
        case "$level" in
            critical) echo "  Hook authority: VIOLATED ($critical finding(s); the fix is on each line above)" ;;
            unknown)  echo "  Hook authority: UNKNOWN ($unknown item(s) not verified; not reported as protected)" ;;
            warn)     echo "  Hook authority: CLEAR with warnings ($warn bypass-capable item(s))" ;;
            info)     echo "  Hook authority: CLEAR (NFTBan input/forward chains are policy drop; foreign tables coexist)" ;;
            ok)       echo "  Hook authority: CLEAR (NFTBan is sole firewall)" ;;
        esac
    fi

    return $retcode
}

# shellcheck disable=SC2120  # Function accepts optional --uninstall flag
nftban_remove_firewalld() {
    # Remove/disable firewalld (distro-aware)
    # Usage: nftban_remove_firewalld [--uninstall]
    # Returns: 0=success, 1=not installed, 2=failed

    local uninstall=false
    [[ "${1:-}" == "--uninstall" ]] && uninstall=true

    if ! command -v firewall-cmd &>/dev/null; then
        return 1
    fi

    echo "Disabling firewalld..."

    systemctl stop firewalld 2>/dev/null || true
    systemctl disable firewalld 2>/dev/null || true
    systemctl mask firewalld 2>/dev/null || true

    # Flush any nftables tables created by firewalld
    # v1.228.11: content-gated (OPEN_FIREWALL_REBUILD_DELETES_POPULATED_FOREIGN_NFT_TABLES)
    nftban_delete_ghost_table_if_empty inet firewalld || true

    # Uninstall if requested
    if [[ "$uninstall" == true ]]; then
        local pkg_mgr
        pkg_mgr=$(nftban_get_pkg_manager)
        case "$pkg_mgr" in
            dnf|yum)
                $pkg_mgr remove -y firewalld 2>/dev/null || true
                ;;
            pacman)
                pacman -R --noconfirm firewalld 2>/dev/null || true
                ;;
        esac
        echo "  ✓ firewalld uninstalled"
    else
        echo "  ✓ firewalld disabled"
    fi

    return 0
}

# v1.240 (OPEN_DUPLICATE_AUTHORITY_LOCKOUT_P1S part a, owner decision 2026-12-06: "there must be
# no other firewall authorities"). An iptables SERVICE that loads a rule set at boot is a competing
# authority: iptables.service / ip6tables.service (EL iptables-services) and
# netfilter-persistent.service (Debian iptables-persistent). iptables-nft RULES alone (Docker,
# panels) are NOT an authority and never trigger this.
# (a function, not an array: these helpers are export -f'd and arrays do not cross exec)
_nftban_iptables_units() { printf 'iptables\nip6tables\nnetfilter-persistent\n'; }

# _nftban_iptables_services_active — print the active iptables service units, one per line.
_nftban_iptables_services_active() {
    local u
    while IFS= read -r u; do
        if systemctl is-active --quiet "$u" 2>/dev/null; then echo "$u"; fi
    done < <(_nftban_iptables_units)
    return 0
}

# _nftban_podman_netavark_active — rootful Podman has no daemon (podman.service and
# podman.socket are inactive while its containers run), so a unit check misses it.
# netavark keeps one entry per network whose firewall rules are in the kernel under
# /run/containers/networks/firewall/networks (tmpfs; emptied when the network's last container
# stops). rc 0 = an active netavark network, OR the state cannot be read (a runtime may be
# present: never flush); rc 1 = no state directory, or an empty one.
# NFTBAN_NETAVARK_STATE_DIR overrides the path for hermetic tests only.
_nftban_podman_netavark_active() {
    local d="${NFTBAN_NETAVARK_STATE_DIR:-/run/containers/networks/firewall/networks}" e
    [[ -e "$d" ]] || return 1
    [[ -d "$d" && -r "$d" && -x "$d" ]] || return 0
    for e in "$d"/* "$d"/.[!.]*; do
        [[ -e "$e" || -L "$e" ]] && return 0
    done
    return 1
}

# _nftban_container_runtime_active — print the first active container runtime (docker,
# containerd, podman), rc 1 when none. Their NAT/filter chains live in the same kernel tables.
# v1.241: rootful Podman is detected by netavark state, not by a unit (it has no daemon).
_nftban_container_runtime_active() {
    local r
    for r in docker containerd podman; do
        if systemctl is-active --quiet "$r" 2>/dev/null; then
            echo "$r"
            return 0
        fi
    done
    if _nftban_podman_netavark_active; then
        echo "podman"
        return 0
    fi
    return 1
}

# _nftban_detect_external_load — v1.241 C2: load the installer's external-firewall classification
# (extfw.Detect, the ONE classifier: `nftban-installer --detect-external --json`, read-only) into
# _NFTBAN_DETECT_JSON once per process. rc 1 when it cannot be obtained: the binary is missing,
# it fails, or its output is not the expected document. Callers then report UNKNOWN; nothing
# is ever classified here.
_nftban_detect_external_load() {
    [[ -n "${_NFTBAN_DETECT_JSON:-}" ]] && return 0
    local bin="${NFTBAN_INSTALLER_BIN:-/usr/lib/nftban/bin/nftban-installer}" out
    _NFTBAN_DETECT_ERR=""
    if [[ ! -x "$bin" ]]; then _NFTBAN_DETECT_ERR="$bin not found"; return 1; fi
    if ! out="$("$bin" --detect-external --json 2>/dev/null)"; then
        _NFTBAN_DETECT_ERR="$bin --detect-external failed"; return 1
    fi
    if ! jq -e '.verdict | strings' >/dev/null 2>&1 <<<"$out"; then
        _NFTBAN_DETECT_ERR="$bin --detect-external: unexpected output"; return 1
    fi
    _NFTBAN_DETECT_JSON="$out"
}

# nftban_table_docker_managed <family> <name> — whether a live table is a container runtime's own
# (Docker, Podman, containerd), as classified by extfw.Detect (v1.241 C2: a thin reader; until
# v1.241 this was a second, shell content parser). rc 0 = runtime-managed; rc 1 = not (foreign,
# empty, or not a runtime-candidate table); rc 2 = UNKNOWN (the classification is unavailable or
# the table could not be read): unknown is never "Docker-managed".
# Read-only. Attribution is for REPORTING (the health verdict) only; it never authorizes or
# prevents a delete: removal stays gated by nftban_table_content_class alone.
nftban_table_docker_managed() {
    local family="$1" name="$2" class
    _nftban_detect_external_load || return 2
    class="$(jq -r --arg t "$family $name" '[.result.tables[]? | select(.table == $t) | .class][0] // ""' \
        <<<"$_NFTBAN_DETECT_JSON" 2>/dev/null)" || return 2
    case "$class" in
        runtime:*) return 0 ;;
        unknown)   return 2 ;;
    esac
    return 1
}

# nftban_table_netavark_associated <family> <name> — rc 0 when the LIVE table is rootful Podman's
# netavark nftables table, rc 1 otherwise (v1.241 F3, the Y1-e pattern; owner GO QP3 2026-12-14).
# Recognition is by CONTENT only (no runtime-active check). Associated means ALL of:
#   - the table is `inet netavark` and can be read (non-empty);
#   - at least one chain named NETAVARK-*;
#   - every chain is NETAVARK-*, nv_* or a built-in (INPUT FORWARD PREROUTING OUTPUT POSTROUTING);
#   - no base chain with policy drop;
#   - no set, map or flowtable;
#   - every INPUT rule is netavark's DNS accept: `<ip|ip6> saddr <subnet> meta l4proto { tcp, udp }
#     th dport 53 accept`. Any other INPUT rule is another authority and is NOT attributed.
# A table that cannot be read is NOT attributed (rc 1). The legacy iptables backend
# (NETAVARK_* chains inside ip filter / ip nat) is out of scope until lab verification.
# Read-only. Attribution is for REPORTING (the health verdict) only; it never authorizes or
# prevents a delete: removal stays gated by nftban_table_content_class alone.
nftban_table_netavark_associated() {
    local family="$1" name="$2" out line chain="" netavark=0
    [[ "$family" == inet && "$name" == netavark ]] || return 1
    out="$(nft list table "$family" "$name" 2>/dev/null)" || return 1
    nftban_has_non_whitespace "$out" || return 1
    local dns_re='^ip6? saddr [0-9A-Fa-f:./]+ meta l4proto \{ tcp, udp \} th dport 53 accept$'
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            "chain "*)
                chain="${line#chain }"; chain="${chain%% *}"
                case "$chain" in
                    NETAVARK-*) netavark=1 ;;
                    nv_*|PREROUTING|INPUT|FORWARD|OUTPUT|POSTROUTING) ;;
                    *) return 1 ;;
                esac
                ;;
            "set "*|"map "*|"flowtable "*) return 1 ;;
            "type "*"policy drop"*) return 1 ;;
            ""|"table "*|"type "*|"policy "*|"}"*|"#"*) ;;
            *) if [[ "$chain" == INPUT && ! "$line" =~ $dns_re ]]; then return 1; fi ;;
        esac
    done < <(printf '%s\n' "$out" 2>/dev/null)
    [[ $netavark -eq 1 ]]
}

# shellcheck disable=SC2120  # Function accepts optional --uninstall flag
nftban_remove_iptables() {
    # Disable the iptables service authority (never the rules other software writes)
    # Usage: nftban_remove_iptables [--uninstall]
    # Returns: 0=success, 1=not installed, 2=failed
    #
    # v1.240 (owner 2026-12-06):
    #   - no container runtime active: stop + disable the iptables service units; then flush the
    #     FILTER table rules that service loaded (iptables -F/-X, ip6tables -F/-X).
    #   - a container runtime active: disable only (it no longer loads at boot), do NOT stop it:
    #     on EL `systemctl stop iptables` flushes ALL tables, including Docker's NAT. Nothing is
    #     flushed; the operator finishes with a reboot or the explicit command printed below.
    #   - nat and mangle are never flushed (they carry Docker / panel NAT).

    local uninstall=false
    [[ "${1:-}" == "--uninstall" ]] && uninstall=true

    echo "Disabling iptables..."

    local _u _active="" _runtime=""
    while IFS= read -r _u; do _active+="${_active:+ }$_u"; done < <(_nftban_iptables_services_active)
    _runtime="$(_nftban_container_runtime_active)" || _runtime=""

    if [[ -n "$_runtime" ]]; then
        while IFS= read -r _u; do
            systemctl disable "$_u" 2>/dev/null || true
        done < <(_nftban_iptables_units)
        echo "  ✓ iptables service(s) disabled: they will not load at the next boot"
        echo "  ⚠ NOT stopped now: the container runtime '${_runtime}' is active, and on EL"
        echo "    'systemctl stop iptables' flushes ALL tables, including Docker NAT."
        echo "    The rules the service loaded stay in the kernel until you finish with ONE of:"
        echo "      - reboot"
        if [[ "$_runtime" == podman ]]; then
            # Rootful Podman has no daemon to restart: netavark re-creates its rules on reload.
            echo "      - systemctl stop ${_active:-iptables}; podman network reload --all"
            echo "        (the reload makes netavark recreate its firewall rules)"
        else
            echo "      - systemctl stop ${_active:-iptables}; systemctl restart ${_runtime}"
            echo "        (the restart makes ${_runtime} recreate its NAT rules)"
        fi
    else
        while IFS= read -r _u; do
            systemctl stop "$_u" 2>/dev/null || true
            systemctl disable "$_u" 2>/dev/null || true
        done < <(_nftban_iptables_units)

        # FILTER table only: the rules the iptables service loaded. nat/mangle are left alone.
        if command -v iptables &>/dev/null; then
            iptables -F 2>/dev/null || true
            iptables -X 2>/dev/null || true
        fi
        if command -v ip6tables &>/dev/null; then
            ip6tables -F 2>/dev/null || true
            ip6tables -X 2>/dev/null || true
        fi
        if command -v iptables-legacy &>/dev/null; then
            iptables-legacy -F 2>/dev/null || true
            iptables-legacy -X 2>/dev/null || true
        fi
        echo "  ✓ iptables service(s) stopped and disabled; filter rules flushed (nat/mangle untouched)"
    fi

    # Remove shadow nftables tables created by iptables-nft
    # v1.228.11: these four were unconditional deletes reached by `nftban health --fix`
    # via nftban_remove_iptables(); a populated operator table was destroyed. Content-gated.
    nftban_delete_ghost_table_if_empty ip filter  || true
    nftban_delete_ghost_table_if_empty ip6 filter || true
    nftban_delete_ghost_table_if_empty ip nat     || true
    nftban_delete_ghost_table_if_empty ip mangle  || true

    # Uninstall if requested
    if [[ "$uninstall" == true ]]; then
        local pkg_mgr
        pkg_mgr=$(nftban_get_pkg_manager)
        case "$pkg_mgr" in
            dnf|yum)
                $pkg_mgr remove -y iptables-services 2>/dev/null || true
                ;;
            apt)
                apt-get remove -y iptables-persistent 2>/dev/null || true
                ;;
        esac
        echo "  ✓ iptables services uninstalled"
    fi

    return 0
}

# shellcheck disable=SC2120  # Function accepts optional --uninstall flag
nftban_remove_csf() {
    # Remove/disable CSF (ConfigServer Firewall)
    # Usage: nftban_remove_csf [--uninstall]
    # Returns: 0=success, 1=not installed, 2=failed
    #
    # v1.48.0: Handles ALL CSF states (production, testing, disabled-but-installed).
    #          Cleans ghost iptables-nft tables left by CSF regardless of mode.

    local uninstall=false
    [[ "${1:-}" == "--uninstall" ]] && uninstall=true

    if ! command -v csf &>/dev/null && [[ ! -f /etc/csf/csf.conf ]]; then
        return 1
    fi

    echo "Disabling CSF..."

    # Disable CSF (flushes all iptables rules)
    csf -x 2>/dev/null || true

    # Stop lfd (Login Failure Daemon) — regardless of TESTING mode
    systemctl stop lfd 2>/dev/null || true
    systemctl disable lfd 2>/dev/null || true
    systemctl stop csf 2>/dev/null || true
    systemctl disable csf 2>/dev/null || true

    # v1.48.0: Clean ghost nftables tables left by CSF's iptables-nft backend.
    # CSF uses iptables which on modern systems is iptables-nft, creating
    # shadow tables (ip filter, ip nat, etc.) that persist after CSF is disabled.
    echo "  Cleaning ghost nftables tables from CSF..."
    nftban_cleanup_ghost_tables --quiet

    # Uninstall if requested (CSF has its own uninstaller)
    if [[ "$uninstall" == true ]]; then
        if [[ -x /etc/csf/uninstall.sh ]]; then
            /etc/csf/uninstall.sh 2>/dev/null || true
            echo "  ✓ CSF uninstalled"
        else
            echo "  ✓ CSF disabled (uninstall script not found)"
        fi
    else
        echo "  ✓ CSF disabled"
    fi

    return 0
}

# =============================================================================
# PRE-DISARM BACKUP (v1.240, owner 2026-12-06)
# =============================================================================
# Before --fix disables or stops ANY competing firewall, its state is saved: iptables-save /
# ip6tables-save (all tables), the firewall's own rule/config files, and the enabled/active state
# of its units. Location: the FHS-declared firewall backup dir (build/fhs-spec.yaml
# /var/lib/nftban/backup, 0750 root:nftban), one 0700 directory per --fix run named
# conflicts_fix_<UTC timestamp>_<pid>. This code never deletes it (the rebuild pruner and the
# legacy-backup migration only touch rebuild_* dirs). If ANY part of the backup fails, nothing is
# disabled.

# _nftban_conflict_units <fw> / _nftban_conflict_paths <fw>: what is saved per firewall.
_nftban_conflict_units() {
    case "$1" in
        fail2ban)  echo fail2ban ;;
        ufw)       echo ufw ;;
        firewalld) echo firewalld ;;
        csf)       printf 'csf\nlfd\n' ;;
        iptables)  _nftban_iptables_units ;;
    esac
}
_nftban_conflict_paths() {
    case "$1" in
        fail2ban)  echo /etc/fail2ban ;;
        ufw)       echo /etc/ufw ;;
        firewalld) echo /etc/firewalld ;;
        csf)       echo /etc/csf ;;
        iptables)  printf '%s\n' /etc/sysconfig/iptables /etc/sysconfig/ip6tables /etc/iptables/rules.v4 /etc/iptables/rules.v6 ;;
    esac
}

# v1.240: nftban_backup_verify / nftban_backup_unverified live in lib/nftban_backup_provenance.sh
# (shared with nftban permissions enforce and nftban health).
if ! declare -F nftban_backup_verify >/dev/null 2>&1; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_backup_provenance.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_backup_provenance.sh" 2>/dev/null || true
fi

# _nftban_conflicts_backup <fw>... — sets NFTBAN_CONFLICTS_BACKUP_DIR; rc 1 + reason on stderr.
_nftban_conflicts_backup() {
    local base="${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup"
    local dir fw u p st en act restore=()
    NFTBAN_CONFLICTS_BACKUP_DIR=""
    if [[ ! -d "$base" ]]; then
        echo "backup location $base does not exist (FHS directory missing; check: nftban fhs)" >&2
        return 1
    fi
    dir="$base/conflicts_fix_$(date -u +%Y%m%d_%H%M%S)_$$"
    if ! ( umask 077 && mkdir -m 0700 -- "$dir" ) 2>/dev/null; then
        echo "cannot create $dir" >&2
        return 1
    fi

    # 1. Kernel rules, all tables (iptables-nft or legacy, whichever the binary is).
    for p in iptables-save ip6tables-save; do
        command -v "$p" >/dev/null 2>&1 || { echo "$p: not installed" >> "$dir/MANIFEST"; continue; }
        if ! ( umask 077 && "$p" > "$dir/$p.rules" ) 2>"$dir/$p.err"; then
            echo "$p failed: $(cat "$dir/$p.err" 2>/dev/null)" >&2
            return 1
        fi
        echo "$p: $dir/$p.rules" >> "$dir/MANIFEST"
        if [[ "$p" == iptables-save ]]; then
            restore+=("iptables-restore < $dir/$p.rules")
        else
            restore+=("ip6tables-restore < $dir/$p.rules")
        fi
    done

    # 2. Each firewall's own files and 3. its units' state.
    for fw in "$@"; do
        while IFS= read -r p; do
            [[ -n "$p" && -e "$p" ]] || continue
            # Relative to /: cp of coreutils 9.1 (Debian 12) ends with 1 for the first absolute path with
            # -a --parents. The parent directories keep the mode of the originals.
            if ! { { [[ -d "$dir/files" ]] || mkdir -m 0700 -- "$dir/files"; } && ( cd / && cp -a --parents -- "${p#/}" "$dir/files/" ); } 2>/dev/null; then
                echo "cannot copy $p into $dir/files" >&2
                return 1
            fi
            echo "file ($fw): $p" >> "$dir/MANIFEST"
            restore+=("cp -a $dir/files$p ${p%/*}/")
        done < <(_nftban_conflict_paths "$fw")
        while IFS= read -r u; do
            [[ -n "$u" ]] || continue
            en=$(systemctl is-enabled "$u" 2>/dev/null) || true
            act=$(systemctl is-active "$u" 2>/dev/null) || true
            st="${en:-unknown} ${act:-unknown}"
            echo "unit ($fw): $u enabled=${en:-unknown} active=${act:-unknown}" >> "$dir/MANIFEST"
            if [[ "$st" == enabled* || "$act" == active ]]; then
                # nftban_remove_firewalld masks it; a masked unit cannot be enabled.
                [[ "$u" != firewalld ]] || restore+=("systemctl unmask $u")
                restore+=("systemctl enable --now $u")
            fi
        done < <(_nftban_conflict_units "$fw")
    done

    ( umask 077 && printf '%s\n' "${restore[@]}" > "$dir/RESTORE" ) || { echo "cannot write $dir/RESTORE" >&2; return 1; }
    # v1.240 (BUG-FHS-PERMISSIONS-REOWNS-CONFLICT-BACKUP-FILES): the writer's own files are
    # root:root 0600 (MANIFEST was appended under the caller's umask).
    chmod 0600 "$dir/MANIFEST" "$dir/RESTORE" 2>/dev/null || true
    # v1.240 (owner 2026-12-07): the checksum list is the provenance record, then the backup is
    # VERIFIED before anything is disabled: complete, every entry root-owned and not writable by
    # the nftban account. A failure disables nothing.
    if ! ( umask 077 && find "$dir" -type f ! -name SHA256SUMS -exec sha256sum {} + > "$dir/SHA256SUMS" ); then
        echo "cannot checksum $dir" >&2; return 1
    fi
    local _vbad
    # the writer's own account (root in production: conflicts --fix needs root)
    _vbad=$(nftban_backup_verify "$dir" "$(id -un)") || { echo "backup $dir not verified: $_vbad" >&2; return 1; }
    NFTBAN_CONFLICTS_BACKUP_DIR="$dir"
    echo "Backup saved: $dir"
    echo "To restore:"
    printf '  %s\n' "${restore[@]}"
    return 0
}

# =============================================================================
# MAIN CONFLICT REMOVAL FUNCTION
# =============================================================================

nftban_remove_conflicts() {
    # Remove all conflicting firewalls based on detected panel
    # Usage: nftban_remove_conflicts [--yes] [--panel <panel>]
    # Returns: 0=success, 1=nothing to remove, 2=failed

    local auto_yes=false
    local panel=""
    local removed_count=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --yes|-y)
                auto_yes=true
                shift
                ;;
            --panel)
                panel="$2"
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    # Detect panel if not specified
    if [[ -z "$panel" ]]; then
        panel=$(nftban_detect_panel)
    fi

    # Get conflicts for this panel
    local conflicts
    conflicts=$(nftban_get_panel_conflicts "$panel")

    echo "=============================================="
    echo "NFTBan Conflict Removal"
    echo "=============================================="
    echo ""
    echo "Detected panel: $panel"
    echo "Conflicts to check: $conflicts"
    echo ""

    # Check what's actually installed and active
    local to_remove=()
    local _csf_via_takeover=0

    # v1.240 (OPEN_IFS_WORD_SPLIT_ENFORCEMENT_HOTFIX): the registry value is SPACE-separated,
    # but callers run under strict.sh IFS=$'\n\t', where `for fw in $conflicts` gave ONE word
    # ("csf firewalld iptables"), no case arm matched and --fix disabled nothing. Split on ' '.
    local fw _conflict_list=()
    IFS=' ' read -r -a _conflict_list <<< "$conflicts"

    for fw in "${_conflict_list[@]}"; do
        case "$fw" in
            fail2ban)
                if systemctl is-active --quiet fail2ban 2>/dev/null; then
                    to_remove+=("fail2ban")
                fi
                ;;
            ufw)
                if command -v ufw &>/dev/null; then
                    local status
                    status=$(ufw status 2>/dev/null | head -1 || echo "")
                    if [[ -n "$status" && "$status" != *"inactive"* ]]; then
                        to_remove+=("ufw")
                    fi
                fi
                ;;
            firewalld)
                if systemctl is-active --quiet firewalld 2>/dev/null; then
                    to_remove+=("firewalld")
                fi
                ;;
            csf)
                # v1.48.0: Trigger on ANY installed CSF — not just TESTING="0".
                # CSF in any mode (production, testing, disabled) leaves ghost
                # iptables-nft tables that conflict with NFTBan.
                if [[ -f /etc/csf/csf.conf ]] || command -v csf &>/dev/null; then
                    # v1.241 row 1248 (owner 2026-12-20): on a control-panel host CSF goes only
                    # through the reversible, panel-aware takeover (installer switchop: DirectAdmin
                    # `build set csf no`, csf -> csf.disabled, restore record). Disabling it here
                    # writes no restore record and the panel can re-arm it.
                    if [[ -n "$panel" && "$panel" != none ]]; then
                        _csf_via_takeover=1
                    else
                        to_remove+=("csf")
                    fi
                fi
                ;;
            iptables)
                # v1.240 (P1S part a, owner 2026-12-06): an ACTIVE iptables service unit
                # (iptables / ip6tables / netfilter-persistent) is a competing authority.
                # iptables-nft rules written by Docker or a panel are NOT: rules alone never trigger.
                if [[ -n "$(_nftban_iptables_services_active)" ]]; then
                    to_remove+=("iptables")
                fi
                ;;
        esac
    done

    if [[ $_csf_via_takeover -eq 1 ]]; then
        echo "CSF on this $panel host is NOT disabled here (the panel can re-arm it; this path keeps"
        echo "no restore record). Use the panel-aware takeover (backup first; undo by hand, see the RESTORE file in the backup that the takeover prints):"
        echo "  nftban firewall takeover --panel-auto-takeover"
        echo ""
    fi

    if [[ ${#to_remove[@]} -eq 0 ]]; then
        if [[ $_csf_via_takeover -eq 1 ]]; then
            echo "No other active conflicting firewalls found."
        else
            echo "No active conflicting firewalls found."
        fi
        return 1
    fi

    echo "Active conflicts found:"
    for fw in "${to_remove[@]}"; do
        echo "  - $fw"
    done
    echo ""

    # v1.241: with NFTBan installed but not active, nothing protects the host after this step.
    local _act_steps="nftban enable"
    if [[ "$(nftban_check_firewall_authority)" != nftban ]]; then
        declare -F nftban_activation_steps >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
        if declare -F nftban_activation_steps >/dev/null 2>&1; then _act_steps="$(nftban_activation_steps)" || true; fi
        echo "WARNING: NFTBan is NOT active on this host. After this step the host has NO active firewall"
        echo "         until NFTBan is activated, as root:"
        printf '%s\n' "$_act_steps" | sed 's/^/           /'
        echo ""
    fi

    # Confirm unless --yes
    if [[ "$auto_yes" != true ]]; then
        echo "These firewalls will be DISABLED (not uninstalled), after a backup of their state."
        echo ""
        read -p "Continue? (yes/no) [no]: " confirm
        if [[ "$confirm" != "yes" && "$confirm" != "y" ]]; then
            echo "Aborted."
            return 0
        fi
    fi

    # v1.240 (owner 2026-12-06): back up every firewall's state BEFORE anything is disabled.
    # A failed backup disables nothing.
    echo ""
    echo "Backing up firewall state before any change..."
    if ! _nftban_conflicts_backup "${to_remove[@]}"; then
        echo "ERROR: backup failed (reason above). NOTHING was disabled." >&2
        return 2
    fi
    echo ""
    echo "Removing conflicts..."
    echo ""

    # v1.19.20 FIX: Added || true to prevent set -e failures
    # Remove each conflict
    for fw in "${to_remove[@]}"; do
        case "$fw" in
            fail2ban) nftban_remove_fail2ban && { ((removed_count++)) || true; } ;;
            ufw) nftban_remove_ufw && { ((removed_count++)) || true; } ;;
            firewalld) nftban_remove_firewalld && { ((removed_count++)) || true; } ;;
            iptables) nftban_remove_iptables && { ((removed_count++)) || true; } ;;
            csf) nftban_remove_csf && { ((removed_count++)) || true; } ;;
        esac
    done

    # v1.48.0: Centralized ghost table cleanup after all service removals.
    # Even after services are stopped, ghost nft tables may persist.
    # Source of truth is LIVE nft state, not service/package detection.
    echo ""
    echo "Cleaning ghost nftables tables..."
    nftban_cleanup_ghost_tables

    echo ""
    echo "Validating hook authority..."
    nftban_validate_hook_authority || true
    # v1.241 Y1-e: tells `health conflicts --fix` that the ghost/hook pass already ran,
    # so it does not run a second time (the summary below stays the last pass output).
    # shellcheck disable=SC2034  # read by nftban_health_cmd_conflicts (cli/cmd_health_analysis.sh)
    NFTBAN_CONFLICTS_GHOST_PASS_DONE=1

    echo ""
    echo "=============================================="
    echo "Removed $removed_count conflicting firewall(s)"
    echo "Backup of their state: ${NFTBAN_CONFLICTS_BACKUP_DIR:-none} (restore commands in RESTORE)"
    echo "=============================================="
    echo ""
    if [[ "$(nftban_check_firewall_authority)" == nftban ]]; then
        echo "NFTBan is now the primary firewall."
        echo "Run 'nftban health' to verify."
    else
        echo "WARNING: NFTBan is NOT active: the firewall(s) above are off and NFTBan does not protect this host."
        echo "  Activate NFTBan now, as root:"
        printf '%s\n' "$_act_steps" | sed 's/^/    /'
        echo "  Or go back: run the commands in ${NFTBAN_CONFLICTS_BACKUP_DIR:-the backup directory}/RESTORE"
    fi
    echo ""

    return 0
}

# =============================================================================
# FIREWALL AUTHORITY (v1.52.0)
# =============================================================================

# Authority state file path
declare -g _NFTBAN_AUTHORITY_FILE="/etc/nftban/.firewall_authority"

nftban_check_firewall_authority() {
    # Check if NFTBan has live firewall authority (hook chain + table + authority file).
    # Returns: "nftban" if authoritative, "" otherwise.
    # This checks LIVE state — not just file presence.

    # NFTBan table must exist (either IPv4 or IPv6)
    if ! nft list table ip nftban &>/dev/null && ! nft list table ip6 nftban &>/dev/null; then
        echo ""
        return 0
    fi

    # NFTBan input hook chain must exist (table alone is not enough — could be half-loaded)
    if ! nft list chain ip nftban input &>/dev/null && ! nft list chain ip6 nftban input &>/dev/null; then
        echo ""
        return 0
    fi

    # Both table + chain exist — NFTBan is authoritative
    # (authority file is secondary confirmation, not required for pre-v1.52 installs)
    echo "nftban"
    return 0
}

nftban_write_authority() {
    # Write the firewall authority state file.
    # Called ONLY after successful firewall activation + verification.
    local _authority="${1:-nftban}"
    local _dir
    _dir=$(dirname "$_NFTBAN_AUTHORITY_FILE")
    [[ -d "$_dir" ]] || mkdir -p "$_dir" 2>/dev/null || true
    local _tmp_auth="${_NFTBAN_AUTHORITY_FILE}.tmp"
    echo "$_authority" > "$_tmp_auth" 2>/dev/null || true
    chmod 644 "$_tmp_auth" 2>/dev/null || true
    mv -f "$_tmp_auth" "$_NFTBAN_AUTHORITY_FILE" 2>/dev/null || true
}

# =============================================================================
# EXPORTS
# =============================================================================

# Distro detection
export -f nftban_detect_distro
export -f nftban_get_pkg_manager

# Panel detection
export -f nftban_detect_panel
export -f nftban_get_panel_conflicts

# Cleanup functions (v1.48.0)
export -f nftban_cleanup_ghost_tables
export -f nftban_validate_hook_authority

# Authority functions (v1.52.0)
export -f nftban_check_firewall_authority
export -f nftban_write_authority

# Removal functions
export -f nftban_remove_fail2ban
export -f nftban_remove_ufw
export -f nftban_remove_firewalld
export -f nftban_remove_iptables
export -f _nftban_iptables_units _nftban_iptables_services_active _nftban_container_runtime_active _nftban_podman_netavark_active
export -f nftban_table_docker_managed nftban_table_netavark_associated _nftban_detect_external_load
export -f _nftban_conflict_units _nftban_conflict_paths _nftban_conflicts_backup
export -f nftban_remove_csf
export -f nftban_remove_conflicts

# Detection functions
export -f nftban_detect_fail2ban
export -f nftban_detect_iptables_nft
export -f nftban_detect_iptables_service
export -f nftban_detect_xt_compat
export -f nftban_detect_conflicting_tables
export -f nftban_detect_firewalld
export -f nftban_detect_ufw
export -f nftban_detect_csf
export -f nftban_is_cpanel_environment
export -f nftban_detect_cphulk
export -f nftban_detect_all_conflicts

# Reporting functions
export -f nftban_report_conflicts
export -f nftban_report_conflicts_json
export -f nftban_severity_to_string
