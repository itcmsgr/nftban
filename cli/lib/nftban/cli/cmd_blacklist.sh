#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.23.0 - Blacklist Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="cmd_blacklist"
# meta:type="cli"
# meta:header="Blacklist IP management"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Add, remove, list, and flush blacklisted (banned) IPs"
# meta:inventory.files=""
# meta:inventory.binaries="nft,nftban-core"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files="blacklist.d/*.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2026-03-18"
# meta:updated_date="2026-03-18"

# =============================================================================
# CONFIGURATION
# =============================================================================

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    set -Eeuo pipefail
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# Load NFT schema (single source of truth for table/set names)
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" || return 1
fi

# Table/set names from central config
: "${NFTBAN_TABLE_IPV4:=ip nftban}"
: "${NFTBAN_TABLE_IPV6:=ip6 nftban}"
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"
: "${NFTBAN_BLACKLIST_DIR:=${NFTBAN_CONFIG_DIR}/blacklist.d}"

# =============================================================================
# COMMAND HANDLER
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_blacklist="add ban del delete remove rm unban"

nftban_cmd_blacklist() {
    local subcommand="${1:-help}"
    shift 2>/dev/null || true

    case "$subcommand" in
        add|ban)
            # Delegate to nftban ban (the canonical blacklist-add mechanism)
            if [[ -f "${NFTBAN_LIB_DIR}/cli/cmd_ban.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/cli/cmd_ban.sh" || return 1
                nftban_cmd_ban "$@"
            else
                echo "ERROR: cmd_ban.sh not found" >&2
                return 1
            fi
            ;;
        remove|rm|del|delete|unban)
            # Delegate to nftban unban (the canonical blacklist-remove mechanism)
            if [[ -f "${NFTBAN_LIB_DIR}/cli/cmd_unban.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/cli/cmd_unban.sh" || return 1
                nftban_cmd_unban "$@"
            else
                echo "ERROR: cmd_unban.sh not found" >&2
                return 1
            fi
            ;;
        list|show)
            nftban_blacklist_list "$@"
            ;;
        files|config)
            nftban_blacklist_files
            ;;
        count)
            nftban_blacklist_count "$@"
            ;;
        flush)
            # Delegate to nftban flush blacklist
            if [[ -f "${NFTBAN_LIB_DIR}/cli/cmd_flush.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_LIB_DIR}/cli/cmd_flush.sh" || return 1
                nftban_cmd_flush "blacklist" "$@"
            else
                echo "ERROR: cmd_flush.sh not found" >&2
                return 1
            fi
            ;;
        reconcile)
            # Trigger manual reconciliation via daemon IPC (v1.35.0)
            echo "Triggering blacklist reconciliation..."
            # v1.235 audit K12: helpers/ipc_client.sh never existed, so this always failed. Use the
            # shared IPC client (lib/nft_ipc.sh) and the daemon's "reconcile" method.
            if declare -F nft_ipc_request >/dev/null 2>&1 \
               || source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null; then
                local result
                result=$(nft_ipc_request "reconcile" 2>&1) || true
                if [[ "$result" == *'"success":true'* ]]; then
                    echo "Reconciliation completed successfully"
                    echo "$result" | grep -o '"data":"[^"]*"' | sed 's/"data":"//;s/"//'
                else
                    echo "ERROR: Reconciliation failed" >&2
                    echo "$result" >&2
                    return 1
                fi
            else
                echo "ERROR: ${NFTBAN_LIB_DIR}/lib/nft_ipc.sh not found (IPC client)" >&2
                return 1
            fi
            ;;
        help|--help|-h|"")
            nftban_blacklist_usage
            ;;
        *)
            echo "ERROR: Unknown blacklist command: $subcommand" >&2
            nftban_blacklist_usage
            return 1
            ;;
    esac
}

# =============================================================================
# LIST - Show blacklisted IPs from nftables sets
# =============================================================================

nftban_blacklist_list() {
    local json_mode=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j) json_mode=true; shift ;;
            *) shift ;;
        esac
    done

    if [[ "$json_mode" == "true" ]]; then
        # Delegate to nftban list banned --json
        if [[ -f "${NFTBAN_LIB_DIR}/cli/cmd_list.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/cli/cmd_list.sh" || return 1
            nftban_cmd_list banned --json
        fi
        return $?
    fi

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan Blacklist - Banned IPs"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # V119 D2: query BOTH blacklist_ipv4 (interval set — CIDRs from feeds/
    # geoban) AND blacklist_manual_ipv4 (hash set — single-IP manual bans),
    # mirroring the canonical cmd_list.sh pattern. Pre-V119 this command
    # queried only blacklist_ipv4 and silently missed all
    # blacklist_manual_ipv4 entries — closes D2 per V116 §3.

    # Helper to extract `elements = { ... }` entries from `nft list set` output.
    _nftban_blacklist_extract_elements() {
        local raw="$1"
        echo "$raw" | tr '\n' ' ' | sed -n 's/.*elements = { *\([^}]*\).*/\1/p' | tr ',' '\n' | sed 's/^[[:space:]]*//' | grep -v '^[[:space:]]*$'
    }

    # IPv4 blacklist from nftables — merged from both sets, deduplicated.
    echo "IPv4 Blacklist (nftables):"
    echo "──────────────────────────"
    local ipv4_interval_raw ipv4_manual_raw ipv4_interval_elems ipv4_manual_elems ipv4_merged
    # $NFTBAN_TABLE_IPV4 must word-split (e.g. "ip nftban")
    # shellcheck disable=SC2086
    ipv4_interval_raw=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV4} blacklist_ipv4 2>/dev/null) || true
    # shellcheck disable=SC2086
    ipv4_manual_raw=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV4} blacklist_manual_ipv4 2>/dev/null) || true
    ipv4_interval_elems=$(_nftban_blacklist_extract_elements "$ipv4_interval_raw" || true)
    ipv4_manual_elems=$(_nftban_blacklist_extract_elements "$ipv4_manual_raw" || true)
    ipv4_merged=$(printf '%s\n%s\n' "$ipv4_interval_elems" "$ipv4_manual_elems" | grep -v '^[[:space:]]*$' | sort -u | sed 's/^/  /' || true)
    if [[ -z "$ipv4_interval_raw" && -z "$ipv4_manual_raw" ]]; then
        echo "  (not available)"
    elif [[ -z "$ipv4_merged" ]]; then
        echo "  (empty)"
    else
        echo "$ipv4_merged"
    fi

    echo ""

    # IPv6 blacklist from nftables — merged from both sets, deduplicated.
    echo "IPv6 Blacklist (nftables):"
    echo "──────────────────────────"
    local ipv6_interval_raw ipv6_manual_raw ipv6_interval_elems ipv6_manual_elems ipv6_merged
    # $NFTBAN_TABLE_IPV6 must word-split (e.g. "ip6 nftban")
    # shellcheck disable=SC2086
    ipv6_interval_raw=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV6} blacklist_ipv6 2>/dev/null) || true
    # shellcheck disable=SC2086
    ipv6_manual_raw=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV6} blacklist_manual_ipv6 2>/dev/null) || true
    ipv6_interval_elems=$(_nftban_blacklist_extract_elements "$ipv6_interval_raw" || true)
    ipv6_manual_elems=$(_nftban_blacklist_extract_elements "$ipv6_manual_raw" || true)
    ipv6_merged=$(printf '%s\n%s\n' "$ipv6_interval_elems" "$ipv6_manual_elems" | grep -v '^[[:space:]]*$' | sort -u | sed 's/^/  /' || true)
    if [[ -z "$ipv6_interval_raw" && -z "$ipv6_manual_raw" ]]; then
        echo "  (not available)"
    elif [[ -z "$ipv6_merged" ]]; then
        echo "  (empty)"
    else
        echo "$ipv6_merged"
    fi

    echo ""

    # Count from config files
    local config_count=0
    if [[ -d "$NFTBAN_BLACKLIST_DIR" ]]; then
        config_count=$(grep -vhE '^\s*(#|$)' "${NFTBAN_BLACKLIST_DIR}"/*.conf 2>/dev/null | grep -cE '.' || true)
        config_count=${config_count:-0}
    fi
    echo "Config files: ${config_count} persistent entries in ${NFTBAN_BLACKLIST_DIR}/"
    echo ""
    echo "Use 'nftban blacklist files' to see config file details."
}

# =============================================================================
# FILES - Show blacklist config file contents
# =============================================================================

nftban_blacklist_files() {
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan Blacklist Config Files"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "Directory: ${NFTBAN_BLACKLIST_DIR}/"
    echo ""

    if [[ ! -d "$NFTBAN_BLACKLIST_DIR" ]]; then
        echo "  (directory not found)"
        return 0
    fi

    local found=false
    local total_ips=0

    for conf_file in "${NFTBAN_BLACKLIST_DIR}"/*.conf; do
        [[ -f "$conf_file" ]] || continue
        found=true
        local basename
        basename=$(basename "$conf_file")
        local count
        # V131 PR-A CB-1 fix: `grep -c ... 2>/dev/null || echo "0"` produced
        # "0\n0" when grep matched zero lines — grep -c prints "0" + exits 1,
        # then `|| echo "0"` ALSO fires concatenating its "0" to grep's
        # output. The newline then broke `$((total_ips + count))` with a
        # syntax error. The OLD pattern was also serving as errexit
        # suppression for `set -e` (sourced from cli/sbin/nftban). Correct
        # fix: replace `|| echo "0"` with `|| true` — suppresses errexit
        # without producing concat output; grep -c's own "0" output is
        # preserved; parameter-default handles file-vanished edge case.
        count=$(grep -cvE '^\s*(#|$)' "$conf_file" 2>/dev/null || true)
        count=${count:-0}
        total_ips=$((total_ips + count))

        echo "──────────────────────────────────────────────────────────────"
        printf "  %-40s %d IPs\n" "$basename" "$count"
        echo "──────────────────────────────────────────────────────────────"

        # Show IPs (first 20, with truncation notice)
        local ips
        ips=$(grep -vE '^\s*(#|$)' "$conf_file" 2>/dev/null | head -20 || true)
        if [[ -n "$ips" ]]; then
            echo "$ips" | sed 's/^/    /'
            local actual_count
            actual_count=$(grep -cvE '^\s*(#|$)' "$conf_file" 2>/dev/null || true)
            actual_count=${actual_count:-0}
            if [[ "$actual_count" -gt 20 ]]; then
                echo "    ... and $((actual_count - 20)) more"
            fi
        else
            echo "    (empty)"
        fi
        echo ""
    done

    if [[ "$found" == "false" ]]; then
        echo "  (no config files found)"
    else
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "Total: ${total_ips} persistent blacklist entries"
    fi
}

# =============================================================================
# COUNT - Quick IP count
# =============================================================================

nftban_blacklist_count() {
    local json_mode=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json|-j) json_mode=true; shift ;;
            *) shift ;;
        esac
    done

    # v1.241 R4/R7 (COUNT-MECH-INDEPENDENT-PARSERS-DISAGREE): the canonical reader, with
    # the set list `nftban status` uses. The old text parser read the feed sets only
    # (blacklist_manual_* and campaign_prefix_ipv4 were never counted) and coerced an
    # unreadable set to 0. Counts are set entries; UNKNOWN when a set cannot be read.
    local f4 m4 c4 t4 f6 m6 t6 _c6
    # IFS=' ': lib/strict.sh sets IFS=$'\n\t', which would put all four fields in f4.
    IFS=' ' read -r f4 m4 c4 t4 <<< "$(nftban_nft_ban_entries ipv4)"
    IFS=' ' read -r f6 m6 _c6 t6 <<< "$(nftban_nft_ban_entries ipv6)"
    local nft_total
    nft_total=$(nftban_count_sum "$t4" "$t6")
    local feeds_total manual_total
    feeds_total=$(nftban_count_sum "$f4" "$f6")
    manual_total=$(nftban_count_sum "$m4" "$m6")

    # Count from config files
    local config_count=0
    if [[ -d "$NFTBAN_BLACKLIST_DIR" ]]; then
        config_count=$(grep -vhE '^\s*(#|$)' "${NFTBAN_BLACKLIST_DIR}"/*.conf 2>/dev/null | grep -cE '.' || true)
        config_count=${config_count:-0}
    fi

    if [[ "$json_mode" == "true" ]]; then
        local _cj="null"; [[ "$c4" == "-" ]] || _cj=$(nftban_count_json "$c4")
        printf '{"success":true,"nftables":{"ipv4":%s,"ipv6":%s,"total":%s,"feeds":%s,"manual":%s,"campaign":%s,"unit":"set_entries"},"config":{"total":%s}}\n' \
            "$(nftban_count_json "$t4")" "$(nftban_count_json "$t6")" "$(nftban_count_json "$nft_total")" \
            "$(nftban_count_json "$feeds_total")" "$(nftban_count_json "$manual_total")" "$_cj" "$config_count"
    else
        echo "Blacklist count (kernel set entries; a prefix or range counts once):"
        echo "  nftables: ${nft_total} (IPv4: ${t4}, IPv6: ${t6})"
        local _camp=""; [[ "$c4" == "-" ]] || _camp=" · campaign /24: ${c4}"
        echo "    feeds: ${feeds_total} · local ban set: ${manual_total} (admin and module bans)${_camp}"
        echo "  config:   ${config_count} persistent entries"
        if ! nftban_count_is_known "$nft_total"; then
            echo "  UNKNOWN: a ban set could not be read (run: nftban health)"
        fi
    fi
}

# =============================================================================
# USAGE
# =============================================================================

nftban_blacklist_usage() {
    cat <<'EOF'
Usage: nftban blacklist <command> [options]

COMMANDS:
  add <IP> [opts]     Ban IP (alias for 'nftban ban')
                      Options: --reason "TEXT" --timeout SECS --source SRC
  remove <IP>         Unban IP (alias for 'nftban unban')
  list [--json]       Show all blacklisted IPs from nftables
  files               Show persistent blacklist config files
  count [--json]      Quick count of blacklisted IPs
  flush [--yes]       Flush all blacklist sets (alias for 'nftban flush blacklist')
  reconcile           Re-read the kernel ban sets into the daemon's counters and source
                      index, and prune expired source-index entries (changes daemon
                      state only; no firewall rule or set is changed)

ALIASES:
  add, ban            → nftban ban <IP>
  remove, unban, del  → nftban unban <IP>
  list, show          → list from nftables sets
  flush               → nftban flush blacklist

EXAMPLES:
  nftban blacklist list                          List all banned IPs
  nftban blacklist add 192.0.2.10                Ban IP permanently
  nftban blacklist add 192.0.2.7 --timeout 3600  Ban IP for 1 hour
  nftban blacklist remove 192.0.2.10             Unban IP
  nftban blacklist files                         Show config files
  nftban blacklist count --json                  Get count as JSON
  nftban blacklist flush --yes                   Flush all bans

CONFIG FILES:
  /etc/nftban/blacklist.d/99-manual.conf           Manual bans
  /etc/nftban/blacklist.d/30-persistent-offenders.conf  Auto-escalated
  /etc/nftban/blacklist.d/login-auto.conf          SSH brute-force
  /etc/nftban/blacklist.d/portscan-auto.conf       Port scan bans
  /etc/nftban/blacklist.d/ddos-auto.conf           DDoS bans

SEE ALSO:
  nftban ban <IP>           Direct ban command
  nftban unban <IP>         Direct unban command
  nftban list banned        List banned IPs (alternative)
  nftban search <IP>        Check if IP is banned
  nftban flush blacklist    Emergency flush

EOF
}

# =============================================================================
# EXPORTS
# =============================================================================

# Exit marker for testing validation
command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "blacklist"

export -f nftban_cmd_blacklist

# =============================================================================
# DIRECT EXECUTION SUPPORT
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_blacklist "$@"
fi
