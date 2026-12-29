#!/usr/bin/env bash
# =============================================================================
# NFTBan - Flush CLI Handler
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Emergency flush/reset commands for nftables sets
#
# shellcheck disable=SC2086
# NOTE: SC2086 disabled because NFTBAN_TABLE_IPV4/IPV6 variables contain
# space-separated values like "ip nftban" that MUST be word-split when
# passed to nft commands (e.g., nft list set $NFTBAN_TABLE_IPV4 blacklist_ipv4
# expands to: nft list set ip nftban blacklist_ipv4). This is intentional.
#
# meta:name="cmd_flush"
# meta:type="cli"
# meta:header="Flush CLI"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI handler for flush/reset commands"
# meta:input="Command line arguments (blacklist, whitelist, feeds, geoban, all)"
# meta:output="Flush operation results"
# meta:depends="bash,nft_ipc.sh"
#
# meta:inventory.files="nft_ipc.sh,cmd_common.sh"
# meta:inventory.binaries="nft"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2026-01-04"
# meta:updated_date="2026-02-23"
# =============================================================================

set -Eeuo pipefail

# v1.236: emergency direct nft writes go through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh"

# Load common CLI helpers (provides cmd_init, cmd_error, cmd_is_json_mode, etc.)
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/cmd_common.sh" || return 1

# Initialize CLI environment (loads config, sets paths, enables strict mode)
cmd_init

# Load IPC library for nftables operations
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true

# v1.241 RAT-046 part 3: canonical set counter (nftban_nft_count_set, nftban_count_sum).
# cmd_init does not load it; without it every preview count would read UNKNOWN.
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" 2>/dev/null || true
# shellcheck source=/usr/lib/nftban/lib/nft_probe.sh
source "${NFTBAN_LIB_DIR}/lib/nft_probe.sh" || return 1

# =============================================================================
# CONFIGURATION
# =============================================================================

# Table/set names from central config
: "${NFTBAN_TABLE_IPV4:=ip nftban}"
: "${NFTBAN_TABLE_IPV6:=ip6 nftban}"

# File locations
: "${NFTBAN_FEEDS_DIR:=/var/lib/nftban/feeds}"
: "${NFTBAN_GEOBAN_DIR:=/etc/nftban/geoban.d}"
: "${NFTBAN_WHITELIST_DIR:=/etc/nftban/whitelist.d}"
: "${NFTBAN_BLACKLIST_DIR:=/etc/nftban/blacklist.d}"

# System whitelist file (anti-lockout)
: "${NFTBAN_SYSTEM_WHITELIST:=${NFTBAN_WHITELIST_DIR}/00-system.conf}"
# v1.239 (BUG-FLUSH-RESTORE-…): the restore source was 00-system-ip.conf, which holds only the host's
# default-route address (host-owned, never re-added since #1542), so localhost, ::1, the admin session and
# the whitelistme entries in 00-system.conf were not restored. Unexpired installer/operator session
# entries (00-session.conf) are restored with their remaining time.
: "${NFTBAN_SESSION_WHITELIST:=${NFTBAN_WHITELIST_DIR}/00-session.conf}"

# =============================================================================
# HELP TEXT
# =============================================================================

_nftban_flush_help() {
    # V127 UX-6 D-1: banner suppressed in help dispatch (the no-args dashboard
    # banner is rendered separately). nftban_output.sh is no longer sourced
    # here because nftban_banner is the only symbol it provided to this path.

    cat <<'HELP'

USAGE:
    nftban flush <target> [options]

TARGETS:
    blacklist [SCOPE]   Flush blacklist bans. SCOPE: all (default; feed+GeoBan AND
                        manual+botscan) | feeds (blacklist_ipv4/ipv6) | manual
                        (blacklist_manual_ipv4/ipv6). Whitelist preserved.
    whitelist           Flush whitelist sets (system whitelist auto-restored)
    feeds               Flush only feed-sourced IPs from blacklist
    geoban              Flush only geoban-sourced IPs from blacklist
    ddos                No list of its own: names where the DDoS bans are
    all                 EMERGENCY: Flush everything (system whitelist restored)

OPTIONS:
    --yes               Skip confirmation prompt
    --dry-run           Show what would be flushed without executing

EXAMPLES:
    nftban flush blacklist              # Flush all blacklist IPs (with prompt)
    nftban flush feeds --yes            # Flush feed IPs without prompt
    nftban flush all --dry-run          # Show what SOS mode would flush
    nftban flush geoban                 # Flush only geoban country IPs

SOURCE DISCRIMINATION:
    This command can selectively flush IPs by source because:

    - Feeds:  Stored in /var/lib/nftban/feeds/*.list
    - GeoBan: Stored in /etc/nftban/geoban.d/50-ban-*.conf
    - Manual: Stored in /etc/nftban/blacklist.d/*.conf
    - Temp:   DDoS/Portscan have nftables timeout (auto-expire)

    Flush reads the source files and deletes ONLY those IPs.

SAFETY:
    - System whitelist is ALWAYS preserved (anti-lockout mechanism)
    - Even "flush all" immediately restores system whitelist
    - Current SSH connection IP is protected

WARNING:
    Flushing blacklist removes protection! Use only for:
    - Emergency recovery (broken config)
    - Debugging firewall issues
    - Starting fresh after misconfiguration

CTRL+C / INTERRUPTION:
    Do NOT interrupt this command with Ctrl+C once flush has started.
    nftables set mutations are not transactional from the CLI's perspective;
    an interrupted flush can leave the kernel set partially emptied while
    the source files still claim those IPs are banned. Recovery requires
    'nftban firewall reload' to re-sync from config.

REQUIRES:
    Elevated privileges for mutating subcommands:
      all flush targets (blacklist, whitelist, feeds, geoban, ddos, all).

    Users in the nftban group may be authorized through PolicyKit/polkit
    rules for supported NFTBan operations.

    Read-only modes do not require elevated privileges:
      --dry-run.

EXIT CODES:
    0   Flush completed (or dry-run completed)
    1   General error (IPC failure, nft command failure)
    2   Unsupported target / invalid argument

HELP
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Count IPs in files
_count_file_ips() {
    local dir="$1"
    local pattern="$2"
    local count=0

    for file in "$dir"/$pattern; do
        [[ -f "$file" ]] || continue
        # Count non-comment, non-empty lines
        # V131 PR-A.2: hoist the grep -c out of the arithmetic. Inline
        # `$((count + $(grep -c ... || echo 0)))` would feed "0\n0" straight
        # into arithmetic on no-match (grep -c prints "0" + exits 1, then
        # `|| echo 0` appends a second 0) — a hard syntax-error crash. Capture
        # first with `|| true` + numeric fallback, then add.
        local _fc
        _fc=$(grep -cE '^[0-9a-fA-F]' "$file" 2>/dev/null || true)
        count=$((count + ${_fc:-0}))
    done

    echo "$count"
}

# _flush_wl_ip <line>: the address of a whitelist line (first field before '#'), or nothing when the
# field is not a plain IPv4/IPv6 address or CIDR.
_flush_wl_ip() {
    local f="${1%%#*}"
    f="${f#"${f%%[![:space:]]*}"}"
    f="${f%%[[:space:]]*}"
    [[ -n "$f" && "$f" =~ ^[0-9a-fA-F:./]+$ ]] && printf '%s' "$f"
    return 0
}

# _flush_wl_remaining <line> <now>: seconds left for a line with EXPIRES_AT=<ISO time>; 0 = no expiry;
# -1 = expired or unreadable (the entry is not restored).
_flush_wl_remaining() {
    local line="$1" now="$2" exp ts
    [[ "$line" == *EXPIRES_AT=* ]] || { echo 0; return 0; }
    exp="${line#*EXPIRES_AT=}"; exp="${exp%%[[:space:]]*}"
    ts=$(date -d "$exp" +%s 2>/dev/null) || { echo -1; return 0; }
    if (( ts > now )); then echo $(( ts - now )); else echo -1; fi
}

# Restore system whitelist after flush (anti-lockout).
# v1.239 (BUG-FLUSH-RESTORE-SYSTEM-WHITELIST-APPENDS-COMMENT-AND-COLON-MEANS-IPV6, owner spec 2026-11-29):
#   - restores what flush promises: the system whitelist (00-system.conf, except host-owned lines, which
#     keep self-ban protection through the file and never enter the accept set since #1542), unexpired
#     session entries (00-session.conf, with their remaining time) and the current SSH address;
#   - the SSH address is optional: sudo, the console and automation have no SSH_CLIENT (the old code
#     stopped under set -u after both sets were already flushed, leaving them empty);
#   - every address goes to the set of its own family (an IPv6 admin went to whitelist_ipv4 before);
#   - only the address field is used (the old code sent the whole line, comment included);
#   - returns non-zero when an entry could not be restored, so the caller never reports RESTORED falsely.
_restore_system_whitelist() {
    local dry_run="${1:-false}"
    local -a r_ip=() r_to=()
    local seen=" " line prev ip rem f now base
    now=$(date +%s)

    echo "Restoring system whitelist (anti-lockout)..."

    for f in "$NFTBAN_SYSTEM_WHITELIST" "$NFTBAN_SESSION_WHITELIST"; do
        [[ -f "$f" && -r "$f" ]] || continue
        base="${f##*/}"; prev=""
        while IFS= read -r line || [[ -n "$line" ]]; do
            local _wl_p="$prev"; prev="$line"
            [[ "${line#"${line%%[![:space:]]*}"}" == \#* || -z "${line//[[:space:]]/}" ]] && continue
            # v1.238.2: a host-owned line is not put back into the kernel accept set.
            if declare -F nftban_whitelist_line_is_ownership_only >/dev/null 2>&1 \
               && nftban_whitelist_line_is_ownership_only "$base" "$line" "$_wl_p"; then
                continue
            fi
            ip=$(_flush_wl_ip "$line"); [[ -n "$ip" ]] || continue
            rem=$(_flush_wl_remaining "$line" "$now"); (( rem >= 0 )) || continue
            [[ "$seen" == *" ${ip,,} "* ]] && continue
            seen+="${ip,,} "; r_ip+=("$ip"); r_to+=("$rem")
        done < "$f"
    done

    # Current SSH address (anti-lockout). Optional: absent under sudo, on the console or in automation.
    local ssh_src="${SSH_CONNECTION:-${SSH_CLIENT:-}}"
    ip=$(_flush_wl_ip "${ssh_src%% *}")
    if [[ -n "$ip" && "$seen" != *" ${ip,,} "* ]]; then
        seen+="${ip,,} "; r_ip+=("$ip"); r_to+=(0)
    fi

    local i n4=0 n6=0 failed=0 failed_list="" table set ok
    for i in "${!r_ip[@]}"; do
        ip="${r_ip[$i]}"
        if [[ "$ip" == *:* ]]; then table="$NFTBAN_TABLE_IPV6"; set="whitelist_ipv6"; else table="$NFTBAN_TABLE_IPV4"; set="whitelist_ipv4"; fi
        if [[ "$dry_run" == "true" ]]; then
            if (( r_to[i] > 0 )); then
                echo "  [DRY-RUN] Would restore $ip to $set (timeout ${r_to[$i]}s)"
            else
                echo "  [DRY-RUN] Would restore $ip to $set"
            fi
            continue
        fi
        if declare -F nft_ipc_add_element >/dev/null 2>&1; then
            nft_ipc_add_element "$table" "$set" "$ip" "${r_to[$i]}" >/dev/null 2>&1 && ok=1 || ok=0
        else
            # Emergency fallback: direct nft (rarely used). The address was validated by _flush_wl_ip.
            local elem="$ip"; (( r_to[i] > 0 )) && elem="$ip timeout ${r_to[$i]}s"
            nftban_nft_write add element "$table" "$set" "{ $elem }" >/dev/null 2>&1 && ok=1 || ok=0
        fi
        if (( ok )); then
            [[ "$set" == whitelist_ipv6 ]] && n6=$((n6 + 1)) || n4=$((n4 + 1))
        else
            failed=$((failed + 1)); failed_list+=" $ip"
        fi
    done
    [[ "$dry_run" == "true" ]] && return 0

    echo "  Restored $n4 IPv4 and $n6 IPv6 entries"
    if (( failed > 0 )); then
        echo "  [WARN] $failed entries could not be restored:$failed_list" >&2
        echo "  To reload the whole whitelist from /etc/nftban/whitelist.d: nftban firewall rebuild" >&2
        return 1
    fi
    return 0
}

# _flush_incomplete <target> <what...>: v1.241, one closing message for a flush that did not remove
# everything. It used to say "complete" with the full count and exit 0.
_flush_incomplete() {
    local target="$1"; shift
    echo ""
    echo "ERROR: ${target} flush INCOMPLETE. Not removed: $*. These entries may still be in force." >&2
    echo "Check: nftban status. Run the command from a root shell." >&2
}

# Prompt user for confirmation
_confirm_flush() {
    local target="$1"
    local count_v4="$2"
    local count_v6="$3"
    local skip_confirm="${4:-false}"

    if [[ "$skip_confirm" == "true" ]]; then
        return 0
    fi

    echo ""
    echo "This will remove:"
    echo "  - $count_v4 IPv4 entries from $target"
    echo "  - $count_v6 IPv6 entries from $target"
    echo ""
    read -r -p "Proceed? [y/N] " response

    case "$response" in
        [yY][eE][sS]|[yY])
            return 0
            ;;
        *)
            echo "Aborted."
            return 1
            ;;
    esac
}

# =============================================================================
# v1.19.0: IPC/EMERGENCY GATE HELPER (R20)
# =============================================================================

# Check daemon or emergency gate before flush operations
# Sets _FLUSH_IPC_MODE: 0=IPC, 1=emergency direct, 2=error
_flush_check_daemon() {
    nftban_ipc_check_or_emergency
    _FLUSH_IPC_MODE=$?
    if [[ $_FLUSH_IPC_MODE -eq 2 ]]; then
        return 1   # the gate printed why (daemon down, or refused by the daemon's role check)
    fi
    return 0
}

# v1.19.0: Flush a set through IPC or emergency direct access
# Usage: _flush_set_via_ipc <table> <set_name>
_flush_set_via_ipc() {
    local table="$1"
    local set_name="$2"

    if [[ ${_FLUSH_IPC_MODE:-2} -eq 0 ]]; then
        nft_ipc_flush_set "$table" "$set_name" 2>/dev/null
    else
        # Emergency direct nft access
        nftban_nft_write flush set $table "$set_name" 2>/dev/null
    fi
}

# v1.19.0: Apply ruleset file through IPC or emergency direct access
# Usage: _apply_file_via_ipc <file_path>
# v1.241 (firewall integrity, RC1): the fragments are written in the root-only
# /run/nftban-writers (not /run/nftban, which the service account owns and where it could swap
# the name before the load). The daemon reads the file once from the descriptor it verified.
# The emergency path pipes the content (the shell reads it; nft started from a shell runs in
# iptables_t on EL and is not allowed to open files in nftban_var_run_t by name).
_apply_file_via_ipc() {
    local file_path="$1"

    if [[ ${_FLUSH_IPC_MODE:-2} -eq 0 ]]; then
        nft_ipc_apply_ruleset "$file_path" 2>/dev/null
    else
        # Emergency direct nft access
        cat -- "$file_path" | nftban_nft_write -f - 2>/dev/null
    fi
}

# =============================================================================
# FLUSH IMPLEMENTATIONS
# =============================================================================

# Flush entire blacklist sets
# Count kernel elements in one set.
# _flush_setcount "<family> <table>" <set>: entries in one kernel set, or UNKNOWN.
# v1.241 RAT-046 part 3 (OPEN_NFT_TRUTH_AND_COUNT_SINGLE_AUTHORITY): canonical reader
# (lib/nft_schema.sh nftban_nft_count_set, nft -j). The text parse it replaces read an
# unreadable set as 0 ("${c:-0}"), so a flush preview could say 0 for a full set.
_flush_setcount() {
    local -a t=()
    IFS=' ' read -r -a t <<< "$1"
    if [[ ${#t[@]} -ne 2 ]] || ! declare -f nftban_nft_count_set >/dev/null 2>&1; then
        echo UNKNOWN; return 0
    fi
    nftban_nft_count_set "${t[0]}" "${t[1]}" "$2"
}

# v1.218.10 BLACKLIST_FLUSH_TRUTH: bare `flush blacklist` clears ALL 4 real blacklist
# sets, not just the feed interval sets. Scope ∈ {all(default),feeds,manual}.
#   feeds  = blacklist_ipv4/ipv6      (feed + GeoBan interval CIDRs — shared set)
#   manual = blacklist_manual_ipv4/ipv6 (admin + botscan + portscan/login/ddos-escalated)
#   all    = both (what "blacklist flush" means to an operator)
# No new sets. Whitelist/port-allow sets untouched. Kernel-only (blacklist.d re-adds on reconcile).
_flush_blacklist() {
    local skip_confirm="${1:-false}"
    local dry_run="${2:-false}"
    local scope="${3:-all}"
    [[ -z "$scope" ]] && scope="all"
    case "$scope" in
        feeds|manual|all) ;;
        *) echo "Unknown blacklist flush scope: '$scope' (valid: feeds | manual | all)"; return 2 ;;
    esac

    # Count all four real blacklist sets by authority.
    local fc4 fc6 mc4 mc6
    fc4=$(_flush_setcount "$NFTBAN_TABLE_IPV4" blacklist_ipv4)
    fc6=$(_flush_setcount "$NFTBAN_TABLE_IPV6" blacklist_ipv6)
    mc4=$(_flush_setcount "$NFTBAN_TABLE_IPV4" blacklist_manual_ipv4)
    mc6=$(_flush_setcount "$NFTBAN_TABLE_IPV6" blacklist_manual_ipv6)
    local feed_total manual_total grand removed=0
    feed_total=$(nftban_count_sum "$fc4" "$fc6"); manual_total=$(nftban_count_sum "$mc4" "$mc6")
    grand=$(nftban_count_sum "$feed_total" "$manual_total")

    echo "Flush target: blacklist (scope: $scope)"
    echo ""
    echo "Current blacklist (kernel sets):"
    echo "  Feed + GeoBan     IPv4: $fc4   IPv6: $fc6   (blacklist_ipv4/ipv6 — interval CIDRs)"
    echo "  Manual + BotScan  IPv4: $mc4   IPv6: $mc6   (blacklist_manual_ipv4/ipv6 — incl. portscan/login/ddos-escalated)"
    echo "  Total kernel:     $grand"
    echo ""

    # Sets to flush for this scope (existing sets only — no new sets created).
    local -a sets=()
    case "$scope" in
        feeds)  sets=("$NFTBAN_TABLE_IPV4|blacklist_ipv4" "$NFTBAN_TABLE_IPV6|blacklist_ipv6"); removed=$feed_total ;;
        manual) sets=("$NFTBAN_TABLE_IPV4|blacklist_manual_ipv4" "$NFTBAN_TABLE_IPV6|blacklist_manual_ipv6"); removed=$manual_total ;;
        all)    sets=("$NFTBAN_TABLE_IPV4|blacklist_ipv4" "$NFTBAN_TABLE_IPV6|blacklist_ipv6" \
                      "$NFTBAN_TABLE_IPV4|blacklist_manual_ipv4" "$NFTBAN_TABLE_IPV6|blacklist_manual_ipv6"); removed=$grand ;;
    esac

    echo "This will remove:"
    [[ "$scope" != manual ]] && echo "  - feed + GeoBan interval blacklist entries (blacklist_ipv4/ipv6)"
    [[ "$scope" != feeds  ]] && echo "  - manual/admin + botscan blacklist entries (blacklist_manual_ipv4/ipv6)"
    echo ""
    echo "WARNING:"
    echo "  - Flushes KERNEL blacklist sets only; persistent blacklist.d/*.conf entries"
    echo "    may be re-added on the next reconcile/reload."
    echo "  - Whitelist and port-allow sets are PRESERVED."
    [[ "$scope" != manual ]] && echo "  - feeds and GeoBan share the interval set — this also clears GeoBan country blocks (repopulate via feeds/geoban refresh)."

    if [[ "$dry_run" == "true" ]]; then
        echo ""
        echo "[DRY-RUN] Would flush:"
        local s
        for s in "${sets[@]}"; do echo "  - flush set ${s%%|*} ${s##*|}"; done
        return 0
    fi

    # Confirm
    if [[ "$skip_confirm" != "true" ]]; then
        echo ""
        read -r -p "Proceed? [y/N] " response
        case "$response" in [yY]|[yY][eE][sS]) ;; *) echo "Aborted."; return 1 ;; esac
    fi

    # v1.19.0: Check daemon or emergency gate (R20)
    _flush_check_daemon || return 1

    echo ""
    echo "Flushing blacklist sets (scope: $scope)..."
    local s tbl name
    local -a unflushed=()
    for s in "${sets[@]}"; do
        tbl="${s%%|*}"; name="${s##*|}"
        if _flush_set_via_ipc "$tbl" "$name"; then
            echo "  [OK] Flushed $name"
        else
            echo "  [FAIL] Failed to flush $name"
            unflushed+=("$name")
        fi
    done
    if (( ${#unflushed[@]} > 0 )); then
        _flush_incomplete blacklist "$(printf '%s ' "${unflushed[@]}")"
        return 1
    fi

    echo ""
    echo "Blacklist flush complete (scope: $scope):"
    echo "  - Removed ~$removed kernel entries (feed+geoban: $feed_total, manual+botscan: $manual_total)"
    echo "  - Whitelist: preserved"
    return 0
}

# Flush whitelist sets (with auto-restore of system whitelist)
_flush_whitelist() {
    local skip_confirm="${1:-false}"
    local dry_run="${2:-false}"

    echo "Flush target: whitelist (whitelist_ipv4 + whitelist_ipv6)"
    echo ""

    # Count current elements
    local count_v4 count_v6
    count_v4=$(_flush_setcount "$NFTBAN_TABLE_IPV4" whitelist_ipv4)
    count_v6=$(_flush_setcount "$NFTBAN_TABLE_IPV6" whitelist_ipv6)

    echo "Current whitelist:"
    echo "  IPv4: ~$count_v4 entries"
    echo "  IPv6: ~$count_v6 entries"
    echo ""
    echo "NOTE: System whitelist will be automatically restored after flush"

    if [[ "$dry_run" == "true" ]]; then
        echo ""
        echo "[DRY-RUN] Would flush:"
        echo "  - flush set $NFTBAN_TABLE_IPV4 whitelist_ipv4"
        echo "  - flush set $NFTBAN_TABLE_IPV6 whitelist_ipv6"
        echo "  - Then restore system whitelist IPs"
        _restore_system_whitelist true
        return 0
    fi

    # Confirm
    _confirm_flush "whitelist" "$count_v4" "$count_v6" "$skip_confirm" || return 1

    # v1.19.0: Check daemon or emergency gate (R20)
    _flush_check_daemon || return 1

    # Execute flush via IPC
    echo ""
    echo "Flushing whitelist sets..."

    local failed=""
    if _flush_set_via_ipc "$NFTBAN_TABLE_IPV4" "whitelist_ipv4"; then
        echo "  [OK] Flushed whitelist_ipv4"
    else
        echo "  [FAIL] Failed to flush whitelist_ipv4"
        failed+=" whitelist_ipv4"
    fi

    if _flush_set_via_ipc "$NFTBAN_TABLE_IPV6" "whitelist_ipv6"; then
        echo "  [OK] Flushed whitelist_ipv6"
    else
        echo "  [FAIL] Failed to flush whitelist_ipv6"
        failed+=" whitelist_ipv6"
    fi

    # Restore system whitelist (anti-lockout)
    echo ""
    local _restore_rc=0
    _restore_system_whitelist false || _restore_rc=$?

    if [[ -n "$failed" ]]; then
        _flush_incomplete whitelist "${failed# }"
        (( _restore_rc == 0 )) || echo "System whitelist: NOT fully restored. Run: nftban firewall rebuild" >&2
        return 1
    fi

    echo ""
    echo "Whitelist flush complete:"
    echo "  - Removed ~$count_v4 manual IPv4 entries"
    echo "  - Removed ~$count_v6 manual IPv6 entries"
    if (( _restore_rc != 0 )); then
        echo "  - System whitelist: NOT fully restored. Run: nftban firewall rebuild"
        return 1
    fi
    echo "  - System whitelist: RESTORED (anti-lockout)"

    return 0
}

# Flush only feed-sourced IPs
_flush_feeds() {
    local skip_confirm="${1:-false}"
    local dry_run="${2:-false}"

    echo "Flush target: feeds (IPs from threat feed files)"
    echo ""

    # Find all feed files
    local feed_files=()
    mapfile -t feed_files < <(find "$NFTBAN_FEEDS_DIR" -name "*.list" -o -name "*.txt" 2>/dev/null)

    if [[ ${#feed_files[@]} -eq 0 ]]; then
        echo "No feed files found in $NFTBAN_FEEDS_DIR"
        return 0
    fi

    # Count IPs in feed files
    local count_v4=0 count_v6=0
    local cidrs_v4=() cidrs_v6=()

    for file in "${feed_files[@]}"; do
        [[ -f "$file" ]] || continue
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            [[ "$line" =~ ^#.* ]] && continue

            if [[ "$line" =~ : ]]; then
                cidrs_v6+=("$line")
                # v1.19.20 FIX
                ((count_v6++)) || true
            else
                cidrs_v4+=("$line")
                # v1.19.20 FIX
                ((count_v4++)) || true
            fi
        done < "$file"
    done

    echo "Feed files found: ${#feed_files[@]}"
    echo "Feed IPs to remove:"
    echo "  IPv4: $count_v4 entries"
    echo "  IPv6: $count_v6 entries"

    if [[ $count_v4 -eq 0 ]] && [[ $count_v6 -eq 0 ]]; then
        echo ""
        echo "No feed IPs to flush."
        return 0
    fi

    if [[ "$dry_run" == "true" ]]; then
        echo ""
        echo "[DRY-RUN] Would delete $count_v4 IPv4 and $count_v6 IPv6 feed entries"
        return 0
    fi

    # Confirm
    _confirm_flush "feeds" "$count_v4" "$count_v6" "$skip_confirm" || return 1

    # v1.19.0: Check daemon or emergency gate (R20)
    _flush_check_daemon || return 1

    # Execute deletion via IPC (not flush - selective delete)
    echo ""
    echo "Removing feed IPs from blacklist..."
    local failed=""

    # IPv4 deletion
    # v1.240 (PERF-CMD-FLUSH-CIDR-LIST-JOIN-QUADRATIC): the list was built as
    # "${cidrs[*]}" then ${list// /, }. "${arr[*]}" joins with the FIRST CHARACTER
    # OF IFS, and cmd_init (strict.sh) sets IFS=$'\n\t', so the CIDRs were joined
    # with NEWLINES, the space substitution matched nothing, and nft rejected the
    # file ("expecting comma or '}'") whenever a feed held more than one entry of
    # a family. Under a default IFS the substitution made one match per CIDR over
    # the whole string (quadratic). printf joins with ", " under any IFS, in one pass.
    if [[ ${#cidrs_v4[@]} -gt 0 ]]; then
        local cidr_list
        printf -v cidr_list '%s, ' "${cidrs_v4[@]}"
        cidr_list="${cidr_list%, }"

        # v1.19.0: Use mktemp instead of PID-based temp files (R16)
        local tmp_file
        tmp_file=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_flush_feeds_v4.XXXXXX.nft") || {
            _flush_incomplete feeds "${failed:+${failed# }, }$count_v4 IPv4 feed entries (no temporary file)"
            return 1
        }
        echo "delete element $NFTBAN_TABLE_IPV4 blacklist_ipv4 { $cidr_list }" > "$tmp_file"

        if _apply_file_via_ipc "$tmp_file"; then
            echo "  [OK] Removed $count_v4 IPv4 feed entries"
        else
            # One delete with one unknown entry is refused as a whole: nothing was removed.
            echo "  [FAIL] IPv4 feed entries were not removed"
            failed+=" $count_v4 IPv4 feed entries"
        fi
        rm -f "$tmp_file"
    fi

    # IPv6 deletion
    if [[ ${#cidrs_v6[@]} -gt 0 ]]; then
        local cidr_list
        printf -v cidr_list '%s, ' "${cidrs_v6[@]}"
        cidr_list="${cidr_list%, }"

        # v1.19.0: Use mktemp instead of PID-based temp files (R16)
        local tmp_file
        tmp_file=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_flush_feeds_v6.XXXXXX.nft") || {
            _flush_incomplete feeds "${failed:+${failed# }, }$count_v6 IPv6 feed entries (no temporary file)"
            return 1
        }
        echo "delete element $NFTBAN_TABLE_IPV6 blacklist_ipv6 { $cidr_list }" > "$tmp_file"

        if _apply_file_via_ipc "$tmp_file"; then
            echo "  [OK] Removed $count_v6 IPv6 feed entries"
        else
            # One delete with one unknown entry is refused as a whole: nothing was removed.
            echo "  [FAIL] IPv6 feed entries were not removed"
            failed+=" $count_v6 IPv6 feed entries"
        fi
        rm -f "$tmp_file"
    fi

    if [[ -n "$failed" ]]; then
        _flush_incomplete feeds "${failed# }"
        return 1
    fi
    echo ""
    echo "Feed flush complete:"
    echo "  - Removed $count_v4 IPv4 feed entries"
    echo "  - Removed $count_v6 IPv6 feed entries"
    echo "  - Other sources preserved (geoban, manual)"

    return 0
}

# Flush only geoban-sourced IPs
_flush_geoban() {
    local skip_confirm="${1:-false}"
    local dry_run="${2:-false}"

    echo "Flush target: geoban (IPs from country block files)"
    echo ""

    # Find all geoban files
    local ban_files=()
    mapfile -t ban_files < <(find "$NFTBAN_GEOBAN_DIR" -name "50-ban-*.conf" 2>/dev/null)

    if [[ ${#ban_files[@]} -eq 0 ]]; then
        echo "No geoban files found in $NFTBAN_GEOBAN_DIR"
        return 0
    fi

    # Count IPs in geoban files
    local count_v4=0 count_v6=0
    local cidrs_v4=() cidrs_v6=()

    for file in "${ban_files[@]}"; do
        [[ -f "$file" ]] || continue
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            [[ "$line" =~ ^#.* ]] && continue

            if [[ "$line" =~ : ]]; then
                cidrs_v6+=("$line")
                # v1.19.20 FIX
                ((count_v6++)) || true
            else
                cidrs_v4+=("$line")
                # v1.19.20 FIX
                ((count_v4++)) || true
            fi
        done < "$file"
    done

    # List blocked countries
    local countries=()
    for file in "${ban_files[@]}"; do
        local cc
        cc=$(basename "$file" | sed -n 's/50-ban-\(.*\)\.conf/\1/p')
        countries+=("$cc")
    done

    echo "Blocked countries: ${countries[*]}"
    echo "GeoBan IPs to remove:"
    echo "  IPv4: $count_v4 entries"
    echo "  IPv6: $count_v6 entries"

    if [[ $count_v4 -eq 0 ]] && [[ $count_v6 -eq 0 ]]; then
        echo ""
        echo "No geoban IPs to flush."
        return 0
    fi

    if [[ "$dry_run" == "true" ]]; then
        echo ""
        echo "[DRY-RUN] Would delete $count_v4 IPv4 and $count_v6 IPv6 geoban entries"
        return 0
    fi

    # Confirm
    _confirm_flush "geoban" "$count_v4" "$count_v6" "$skip_confirm" || return 1

    # v1.19.0: Check daemon or emergency gate (R20)
    _flush_check_daemon || return 1

    # Execute deletion via IPC
    echo ""
    echo "Removing geoban IPs from blacklist..."
    local failed=""

    # IPv4 deletion (batch to avoid command line limit)
    if [[ ${#cidrs_v4[@]} -gt 0 ]]; then
        # v1.19.0: Use mktemp instead of PID-based temp files (R16)
        local tmp_file
        tmp_file=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_flush_geoban_v4.XXXXXX.nft") || {
            _flush_incomplete geoban "${failed:+${failed# }, }$count_v4 IPv4 geoban entries (no temporary file)"
            return 1
        }
        echo -n "delete element $NFTBAN_TABLE_IPV4 blacklist_ipv4 { " > "$tmp_file"
        local first=true
        for cidr in "${cidrs_v4[@]}"; do
            [[ "$first" == "true" ]] && first=false || echo -n ", " >> "$tmp_file"
            echo -n "$cidr" >> "$tmp_file"
        done
        echo " }" >> "$tmp_file"

        if _apply_file_via_ipc "$tmp_file"; then
            echo "  [OK] Removed $count_v4 IPv4 geoban entries"
        else
            # One delete with one unknown entry is refused as a whole: nothing was removed.
            echo "  [FAIL] IPv4 geoban entries were not removed"
            failed+=" $count_v4 IPv4 geoban entries"
        fi
        rm -f "$tmp_file"
    fi

    # IPv6 deletion
    if [[ ${#cidrs_v6[@]} -gt 0 ]]; then
        # v1.19.0: Use mktemp instead of PID-based temp files (R16)
        local tmp_file
        tmp_file=$(mktemp "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftban_flush_geoban_v6.XXXXXX.nft") || {
            _flush_incomplete geoban "${failed:+${failed# }, }$count_v6 IPv6 geoban entries (no temporary file)"
            return 1
        }
        echo -n "delete element $NFTBAN_TABLE_IPV6 blacklist_ipv6 { " > "$tmp_file"
        local first=true
        for cidr in "${cidrs_v6[@]}"; do
            [[ "$first" == "true" ]] && first=false || echo -n ", " >> "$tmp_file"
            echo -n "$cidr" >> "$tmp_file"
        done
        echo " }" >> "$tmp_file"

        if _apply_file_via_ipc "$tmp_file"; then
            echo "  [OK] Removed $count_v6 IPv6 geoban entries"
        else
            # One delete with one unknown entry is refused as a whole: nothing was removed.
            echo "  [FAIL] IPv6 geoban entries were not removed"
            failed+=" $count_v6 IPv6 geoban entries"
        fi
        rm -f "$tmp_file"
    fi

    if [[ -n "$failed" ]]; then
        _flush_incomplete geoban "${failed# }"
        return 1
    fi
    echo ""
    echo "GeoBan flush complete:"
    echo "  - Removed $count_v4 IPv4 country entries"
    echo "  - Removed $count_v6 IPv6 country entries"
    echo "  - Other sources preserved (feeds, manual)"

    return 0
}

# Flush DDoS blocked set
_flush_ddos() {
    local skip_confirm="${1:-false}"
    local dry_run="${2:-false}"

    echo "Flush target: ddos (ddos_blocked set)"
    echo ""

    # Check if DDoS set exists (IPv4 or IPv6)
    local _v4_exists=false _v6_exists=false
    timeout 10s nft list set "$NFTBAN_TABLE_IPV4" ddos_blocked &>/dev/null && _v4_exists=true
    timeout 10s nft list set "$NFTBAN_TABLE_IPV6" ddos_blocked &>/dev/null && _v6_exists=true
    if [[ "$_v4_exists" == "false" && "$_v6_exists" == "false" ]]; then
        # v1.242: nothing creates this set any more; it used to say that the protection may be off.
        echo "Nothing to flush: DDoS protection keeps no ban list of its own."
        echo "Its bans are in the local ban set, together with the manual, BotScan and login bans:"
        echo "  one address:              nftban unban <IP>"
        echo "  the whole local ban set:  nftban flush blacklist manual"
        [[ "$dry_run" == "true" ]] && return 0
        return 1
    fi

    # Count entries (IPv4 + IPv6)
    local count_v4=0 count_v6=0 count
    if [[ "$_v4_exists" == "true" ]]; then count_v4=$(_flush_setcount "$NFTBAN_TABLE_IPV4" ddos_blocked); fi
    if [[ "$_v6_exists" == "true" ]]; then count_v6=$(_flush_setcount "$NFTBAN_TABLE_IPV6" ddos_blocked); fi
    count=$(nftban_count_sum "$count_v4" "$count_v6")

    echo "DDoS blocked IPs: ~$count entries (IPv4: $count_v4, IPv6: $count_v6)"
    echo ""
    echo "NOTE: DDoS entries have timeouts and auto-expire"

    if [[ "$dry_run" == "true" ]]; then
        echo ""
        echo "[DRY-RUN] Would flush: ddos_blocked (IPv4 + IPv6)"
        return 0
    fi

    # Confirm
    _confirm_flush "ddos_blocked" "$count_v4" "$count_v6" "$skip_confirm" || return 1

    # v1.19.0: Check daemon or emergency gate (R20)
    _flush_check_daemon || return 1

    # Execute flush via IPC (IPv4 + IPv6)
    echo ""
    local failed=""
    if [[ "$_v4_exists" == "true" ]]; then
        if _flush_set_via_ipc "$NFTBAN_TABLE_IPV4" "ddos_blocked"; then
            echo "[OK] Flushed ddos_blocked (IPv4)"
        else
            echo "[FAIL] Failed to flush ddos_blocked (IPv4)"
            failed+=" ddos_blocked (IPv4)"
        fi
    fi
    if [[ "$_v6_exists" == "true" ]]; then
        if _flush_set_via_ipc "$NFTBAN_TABLE_IPV6" "ddos_blocked"; then
            echo "[OK] Flushed ddos_blocked (IPv6)"
        else
            echo "[FAIL] Failed to flush ddos_blocked (IPv6)"
            failed+=" ddos_blocked (IPv6)"
        fi
    fi

    if [[ -n "$failed" ]]; then
        _flush_incomplete ddos "${failed# }"
        return 1
    fi
    echo ""
    echo "DDoS flush complete:"
    echo "  - Removed ~$count blocked IPs (IPv4: $count_v4, IPv6: $count_v6)"

    return 0
}

# EMERGENCY: Flush ALL sets
_flush_all() {
    local skip_confirm="${1:-false}"
    local dry_run="${2:-false}"

    echo "=========================================="
    echo "  SOS EMERGENCY FLUSH - ALL SETS"
    echo "=========================================="
    echo ""
    echo "WARNING: This will flush:"
    echo "  - blacklist_ipv4 / blacklist_ipv6 (feed + GeoBan)"
    echo "  - blacklist_manual_ipv4 / blacklist_manual_ipv6 (manual + botscan)"
    echo "  - whitelist_ipv4 / whitelist_ipv6 (then restored)"
    echo "  NOTE: feeds, GeoBan countries and permanent bans (blacklist.d) return at the next sync."
    echo "        nftband also syncs by itself, the first time one minute after it starts."
    echo ""
    echo "System whitelist will be IMMEDIATELY restored after flush."
    echo ""

    if [[ "$dry_run" == "true" ]]; then
        echo "[DRY-RUN] Would flush all sets and restore system whitelist"
        return 0
    fi

    if [[ "$skip_confirm" != "true" ]]; then
        read -r -p "THIS IS A DESTRUCTIVE OPERATION. Type 'yes' to confirm: " response
        if [[ "$response" != "yes" ]]; then
            echo "Aborted."
            return 1
        fi
    fi

    # v1.19.0: Check daemon or emergency gate (R20)
    _flush_check_daemon || return 1

    echo ""
    echo "Executing emergency flush..."

    # v1.19.0: Flush all sets via IPC (batched sequential requests)
    # v1.241: a set that was not flushed is named, and the command then exits 1.
    local failed=""
    _flush_all_one() {
        if _flush_set_via_ipc "$1" "$2"; then echo "[OK] Flushed $2$3"
        else echo "[FAIL] Failed to flush $2$3"; failed+=" $2"; fi
    }
    _flush_all_one "$NFTBAN_TABLE_IPV4" "blacklist_ipv4" ""
    _flush_all_one "$NFTBAN_TABLE_IPV6" "blacklist_ipv6" ""

    # v1.218.10: manual/botscan bans live here — MUST be flushed by "all" too.
    _flush_all_one "$NFTBAN_TABLE_IPV4" "blacklist_manual_ipv4" ""
    _flush_all_one "$NFTBAN_TABLE_IPV6" "blacklist_manual_ipv6" ""

    # Flush whitelist
    _flush_all_one "$NFTBAN_TABLE_IPV4" "whitelist_ipv4" ""
    _flush_all_one "$NFTBAN_TABLE_IPV6" "whitelist_ipv6" ""

    # Sets of old versions: nothing creates them now, so only one that is there is flushed.
    local _t _s
    for _t in "$NFTBAN_TABLE_IPV4" "$NFTBAN_TABLE_IPV6"; do
        for _s in ddos_blocked portscan_blocked; do
            nftban_nft_probe_set "${_t%% *}" "${_t##* }" "$_s" flush || true
            [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" == "${NFTBAN_NFT_PROBE_ABSENT:-ABSENT}" ]] && continue
            _flush_all_one "$_t" "$_s" " ($_t)"
        done
    done
    unset -f _flush_all_one

    # CRITICAL: Restore system whitelist immediately
    echo ""
    local _restore_rc=0
    _restore_system_whitelist false || _restore_rc=$?

    if [[ -n "$failed" ]]; then
        _flush_incomplete all "${failed# }"
        (( _restore_rc == 0 )) || echo "System whitelist: NOT fully restored. Run: nftban firewall rebuild" >&2
        return 1
    fi

    echo ""
    echo "=========================================="
    echo "  EMERGENCY FLUSH COMPLETE"
    echo "=========================================="
    echo ""
    if (( _restore_rc != 0 )); then
        echo "All sets flushed. System whitelist NOT fully restored. Run: nftban firewall rebuild"
        return 1
    fi
    echo "All sets flushed. System whitelist restored."
    echo ""
    echo "To reload configuration:"
    echo "  nftban sync         # Reload all feeds, geoban, etc."

    return 0
}

# =============================================================================
# MAIN COMMAND HANDLER
# =============================================================================

nftban_cmd_flush() {
    local target="${1:-}"
    shift || true

    # Parse options
    local skip_confirm=false
    local dry_run=false
    local subtarget=""   # optional scope for 'blacklist' (feeds|manual|all)

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --yes|-y)
                skip_confirm=true
                ;;
            --dry-run|-n)
                dry_run=true
                ;;
            --help|-h)
                _nftban_flush_help
                return 0
                ;;
            --plain|--quiet) ;;   # output flags the router leaves in argv
            *)
                # First bare positional = subtarget (e.g. `flush blacklist manual`).
                if [[ -z "$subtarget" ]]; then
                    subtarget="$1"
                else
                    echo "Unknown option: $1"
                    _nftban_flush_help
                    return 2
                fi
                ;;
        esac
        shift
    done

    # v1.241: only 'blacklist' has a scope. For the other targets the extra word was dropped and
    # everything was flushed: 'flush geoban RU --yes' removed every country.
    if [[ -n "$subtarget" ]]; then
        local one=""
        case "$target" in
            geoban)    one="For one country: nftban geoban unban <CC>" ;;
            feeds)     one="For one feed: nftban feeds disable <feed>" ;;
            whitelist) one="For one address: nftban whitelist remove <IP>" ;;
            ddos|all)  one="Usage: nftban flush ${target} [--dry-run] [--yes]" ;;
        esac
        if [[ -n "$one" ]]; then
            {
                echo "ERROR: Unexpected argument '${subtarget//[^[:print:]]/?}' for 'nftban flush ${target}'."
                echo "No changes were made. 'flush ${target}' always flushes the whole target."
                echo ""
                echo "$one"
            } >&2
            return 2
        fi
    fi

    case "$target" in
        blacklist)
            _flush_blacklist "$skip_confirm" "$dry_run" "$subtarget"
            ;;
        whitelist)
            _flush_whitelist "$skip_confirm" "$dry_run"
            ;;
        feeds)
            _flush_feeds "$skip_confirm" "$dry_run"
            ;;
        geoban)
            _flush_geoban "$skip_confirm" "$dry_run"
            ;;
        ddos)
            _flush_ddos "$skip_confirm" "$dry_run"
            ;;
        all)
            _flush_all "$skip_confirm" "$dry_run"
            ;;
        help|--help|-h|"")
            _nftban_flush_help
            return 0
            ;;
        *)
            echo "Unknown target: $target"
            echo ""
            echo "Valid targets: blacklist, whitelist, feeds, geoban, ddos, all"
            return 2
            ;;
    esac
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_cmd_flush
