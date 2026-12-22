#!/usr/bin/env bash
# =============================================================================
# NFTBan - Logs Command (log-retention visibility)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Operator-facing, READ-ONLY visibility into the effective log-retention
#          policy. Delegates to `nftban-core logretention status`, which reports
#          the authoritative generated-state + live filesystem/usage/override
#          facts. Mutating retention (regeneration) is not exposed here — it is an
#          install/timer/config-change action.
#
# meta:name="cmd_logs"
# meta:type="cli"
# meta:header="Logs Command"
# meta:version="1.222.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Read-only log-retention visibility: nftban logs retention status [--json]"
# meta:inventory.files="/etc/nftban/conf.d/logs.conf"
# meta:inventory.binaries="nftban-core"
# meta:inventory.env_vars="NFTBAN_CORE_BIN,NFTBAN_LIB_DIR"
# meta:inventory.config_files="/etc/nftban/conf.d/logs.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (read-only)"
#
# meta:created_date="2026-07-19"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

# Prevent double-loading
if [[ -n "${_NFTBAN_CMD_LOGS_LOADED:-}" ]]; then
    return 0 2>/dev/null || true
fi
_NFTBAN_CMD_LOGS_LOADED=1

_nftban_logs_core_bin() {
    printf '%s' "${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
}

_nftban_logs_help() {
    cat <<'EOF'
Usage: nftban logs [subcommand]

Subcommands:
  status                      NFTBan log files: path, size, last write (default; read-only).
  retention status [--json]   Show the effective log-retention policy (read-only).

The effective policy is derived from the /var/log filesystem capacity and host
profile, with operator overrides in /etc/nftban/conf.d/logs.conf. The generated
logrotate file (/etc/logrotate.d/nftban) is derived state — do not edit it.
EOF
}

_nftban_logs_retention() {
    local action="${1:-status}"; shift || true
    local core_bin; core_bin="$(_nftban_logs_core_bin)"
    case "$action" in
        status)
            if [[ ! -x "$core_bin" ]]; then
                echo "ERROR: nftban-core not found at $core_bin" >&2
                return 1
            fi
            "$core_bin" logretention status "$@"
            ;;
        help|--help|-h)
            echo "Usage: nftban logs retention status [--json]"
            ;;
        *)
            echo "Unknown 'logs retention' action: $action" >&2
            echo "Usage: nftban logs retention status [--json]" >&2
            return 2
            ;;
    esac
}

# v1.241 (UX-LOGS-COMMAND-ONLY-RETENTION-NO-STATUS-NO-BANNER): `nftban logs status` answers
# "where are the NFTBan logs, how big, which are written now". Read-only: it lists the
# regular files under the NFTBan log directory (two levels) with size and last write, counts
# rotated copies, and names the retention command. No new state; rotation policy stays with
# the existing reader (`nftban logs retention status`).
_nftban_logs_status() {
    case "${1:-}" in
        help|--help|-h) echo "Usage: nftban logs status   (read-only: NFTBan log files, size, last write)"; return 0 ;;
    esac
    local dir="${NFTBAN_LOG_DIR:-/var/log/nftban}"
    # v1.241 row 1219: the same banner as the other commands (suppressed by NFTBAN_NO_BANNER /
    # NFTBAN_QUIET, as everywhere).
    declare -F nftban_banner >/dev/null 2>&1 && nftban_banner
    echo "NFTBan log files ($dir)"
    if [[ ! -d "$dir" ]]; then
        echo "  UNKNOWN: $dir does not exist"
        echo ""
        echo "Retention policy: nftban logs retention status"
        return 1
    fi
    local listing hidden="" d
    # v1.241: one closed subdirectory is named; it no longer makes the whole listing UNKNOWN.
    for d in "$dir"/*/; do
        [[ -d "$d" && ( ! -r "$d" || ! -x "$d" ) ]] && { d="${d%/}"; hidden="${hidden:+$hidden, }${d##*/}"; }
    done
    listing=$(find "$dir" -maxdepth 2 -type f -printf '%P\t%s\t%TY-%Tm-%Td %TH:%TM\n' 2>/dev/null) || [[ -n "$hidden" ]] || listing=UNREADABLE
    if [[ "$listing" == UNREADABLE || ! -r "$dir" || ! -x "$dir" ]]; then
        echo "  UNKNOWN: $dir cannot be read by this user (readable by the root account and the nftban group)"
        echo ""
        echo "Retention policy: nftban logs retention status"
        return 1
    fi
    if [[ -z "$listing" ]]; then
        echo "  (no log files)"
    else
        # Active logs first, then rotated copies (name.1, name-YYYYMMDD, .gz) counted per file.
        LC_ALL=C sort <<<"$listing" | awk -F'\t' '
            function hs(b) { if (b >= 1048576) return sprintf("%.1f MiB", b / 1048576)
                             if (b >= 1024) return sprintf("%.1f KiB", b / 1024); return b " B" }
            $1 ~ /(\.gz|\.[0-9]+|-[0-9]{8})$/ { rot++; rotb += $2; next }
            { printf "  %-44s %10s  last write %s\n", $1, hs($2), $3; n++; tb += $2 }
            END {
                printf "  %d active file(s), %s", n, hs(tb + 0)
                if (rot) printf "; %d rotated/compressed cop%s, %s", rot, (rot == 1 ? "y" : "ies"), hs(rotb)
                printf "\n"
            }'
    fi
    [[ -n "$hidden" ]] && echo "  Not shown, this user cannot read: $hidden"
    echo ""
    echo "Retention policy: nftban logs retention status"
    return 0
}

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_logs="retention status"

nftban_cmd_logs() {
    # v1.241: bare `nftban logs` runs the read-only status (it printed the usage only).
    local sub="${1:-status}"; shift || true
    case "$sub" in
        status)
            _nftban_logs_status "$@"
            ;;
        retention)
            _nftban_logs_retention "$@"
            ;;
        help|--help|-h)
            _nftban_logs_help
            ;;
        *)
            echo "Unknown 'logs' subcommand: $sub" >&2
            _nftban_logs_help
            return 2
            ;;
    esac
}
