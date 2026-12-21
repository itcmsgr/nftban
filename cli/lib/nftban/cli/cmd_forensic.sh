#!/usr/bin/env bash
# =============================================================================
# NFTBan - Forensic CLI Handler (v1.241 F1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: nftban forensic status | nftban forensic ip <IP> — read-only per-IP investigation
#
# meta:name="cmd_forensic"
# meta:type="cli"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
#
# meta:description="Read-only forensic report for one address with an evidence contract (FEAT-FORENSIC-INDEPENDENT-READ-ONLY-MODULE, F1): presence per source, temporal coverage, exemption now and in the window, current/historical/predicted enforcement. Never a threat verdict."
# meta:input="status | ip <IP> [--since <Nm|Nh|Nd|ISO>] [--until <ISO>] [--long-window] [--json]"
# meta:output="Forensic report (text or JSON schema nftban.forensic.ip/1)"
# meta:depends="bash,nft,jq,journalctl,gzip,awk"
#
# meta:inventory.files=""
# meta:inventory.binaries="nft,jq,journalctl,systemctl,gzip"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files="/etc/nftban/whitelist.d/*.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none required; sources this identity cannot read are reported UNAVAILABLE"
# =============================================================================

# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true
[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    set -Eeuo pipefail
fi

# The per-IP readers shared with `nftban search` (whitelist CIDR matcher, permanent record, feeds).
# shellcheck source=/usr/lib/nftban/lib/nftban_ip_evidence.sh
source "${NFTBAN_LIB_DIR}/lib/nftban_ip_evidence.sh" || return 1
# shellcheck source=/usr/lib/nftban/core/nftban_forensic.sh
source "${NFTBAN_LIB_DIR}/core/nftban_forensic.sh" || return 1

_nftban_forensic_help() {
    cat <<'EOF'
Usage: nftban forensic <command> [options]

Read-only investigation of one address. Forensic reports what the evidence sources on this
host hold for the address in a time window, how completely each source covers that window,
and what is exempt and enforced now. It changes nothing: no firewall change, no ban, no
whitelist change, no file written.

Commands:
  status                 Evidence sources: reader, readable by this identity, oldest record,
                         detector enabled and action mode. No per-address data.
  ip <IP>                Report for one IPv4 or IPv6 address.
  help                   Show this help.

Further families are planned and not available in this version.

Options for ip:
  --since <T>            Start of the window: Nm, Nh, Nd (before --until) or ISO-8601 UTC
                         (2026-12-12T08:00:00Z). Default: 24h before --until.
  --until <T>            End of the window, ISO-8601 UTC, not in the future. Default: now.
  --long-window          Allow a window above 7d, up to 30d (larger read budget: 256 MiB, 120 s).
  --json                 JSON output (schema nftban.forensic.ip/1).

Window bounds (inclusive): up to 7d (604800 s); with --long-window up to 30d (2592000 s).
A wider window is refused (exit 4).

Evidence states per source:
  PRESENT                at least one record for the address in the window
  ABSENT                 no record in a window the source demonstrably covers
  SUPPRESSION_POSSIBLE   the source does not record exempt addresses, and the address is exempt
                         now or was exempt in the window
  INDETERMINATE(reason)  no record, but the coverage of the window is not proved
  UNAVAILABLE(reason)    the source could not be read (permission, tool missing, daemon down)
  NOT_COLLECTED(phase)   the source is not part of this version

ABSENT means no recorded event in a demonstrably covered window; it does not mean no activity,
no threat or no exemption. Every report states: Investigation INCOMPLETE, Threat assessment
NOT AVAILABLE, Actual activity NOT ESTABLISHED.

BotScan, PortScan (classic) and the DDoS ladder do not record exempt sources. `nftban forensic ip`
reports this as SUPPRESSION_POSSIBLE. Raw HTTP log analysis is not part of this version
(NOT_COLLECTED, phase F2); the investigation of an exempt source is therefore incomplete.

Exemption suppresses enforcement, not investigation: an exempt address is investigated like any other.
The predicted enforcement line is a prediction of the current policy (emulate), not evidence of the past.

Exit codes:
  0  SUCCESS   report produced; every collector ran to the end
  3  PARTIAL   report produced; a collector was unavailable, a member could not be read, or the
               read budget / wall time stopped a reader (the report names it)
  2  FAILED    internal failure, no report
  1  usage     unknown option, invalid address or time
  4  REFUSED   window outside the bounds
rc 0 means the command ran; read the report for the evidence.

For a member of the nftban group, a source this account cannot read is reported UNAVAILABLE
with the reason: the kernel sets (read by the root account only) and the system journal
(readable with the systemd-journal group). The root account reads every source.

Examples:
  nftban forensic status
  nftban forensic ip 192.0.2.10
  nftban forensic ip 192.0.2.10 --since 7d
  nftban forensic ip 2001:db8::10 --since 2026-12-10T00:00:00Z --until 2026-12-11T00:00:00Z --json
EOF
}

# Structured refusal / failure objects for --json (HLD §2.2).
_fx_json_min() { # <status> <key> <text>
    printf '{"schema":"nftban.forensic.ip/1","execution_status":"%s","%s":%s}\n' "$1" "$2" "$(_fx_js "$3")"
}

# R11 (UX-CLI-ELAPSED-TIME-HUMAN-TTY): stderr only, human text mode, stdout and stderr both
# TTYs, elapsed >= 1.0 s; never with --json; nothing is added to stdout.
_fx_r11_timing() {
    local json="$1" t0="$2" t1 ms
    [[ "$json" == true ]] && return 0
    [[ -t 1 && -t 2 ]] || return 0
    t1=$(date +%s%N 2>/dev/null) || return 0
    [[ "$t0" =~ ^[0-9]+$ && "$t1" =~ ^[0-9]+$ ]] || return 0
    ms=$(( (t1 - t0) / 1000000 ))
    (( ms >= 1000 )) || return 0
    printf 'Completed in %d.%ds\n' "$((ms / 1000))" "$(((ms % 1000) / 100))" >&2
}

_fx_cmd_ip() {
    local ip="" since="" until="" long=false json=false a
    while [[ $# -gt 0 ]]; do
        a="$1"
        case "$a" in
            --json) json=true; shift ;;
            --long-window) long=true; shift ;;
            --since|--until)
                [[ $# -ge 2 && -n "$2" ]] || { echo "Error: $a needs a value" >&2; return 1; }
                if [[ "$a" == --since ]]; then since="$2"; else until="$2"; fi
                shift 2 ;;
            --since=*) since="${a#*=}"; shift ;;
            --until=*) until="${a#*=}"; shift ;;
            -h|--help|help) _nftban_forensic_help; return 0 ;;
            -*) echo "Error: unknown option '$a' (see: nftban forensic help)" >&2; return 1 ;;
            *) if [[ -z "$ip" ]]; then ip="$a"; shift
               else echo "Error: unexpected argument '$a' (one address per report)" >&2; return 1; fi ;;
        esac
    done
    if [[ -z "$ip" ]]; then
        echo "Error: missing address. Usage: nftban forensic ip <IP> [--since T] [--until T] [--long-window] [--json]" >&2
        return 1
    fi
    local canon
    canon=$(_fx_canon_ip "$ip") || { echo "Error: invalid IP address '$ip'" >&2; return 1; }
    local wrc=0
    _fx_window "$since" "$until" "$long" || wrc=$?
    if (( wrc == 4 )); then
        if [[ "$json" == true ]]; then _fx_json_min REFUSED reason "$FX_ERR"; else echo "REFUSED: $FX_ERR" >&2; fi
        return 4
    elif (( wrc != 0 )); then
        echo "Error: $FX_ERR" >&2; return 1
    fi
    local t0; t0=$(date +%s%N 2>/dev/null) || t0=""
    # Lower priority for the read work (best effort; no effect on what is read).
    renice -n 10 -p "$BASHPID" >/dev/null 2>&1 || true
    if command -v ionice >/dev/null 2>&1; then ionice -c3 -p "$BASHPID" >/dev/null 2>&1 || true; fi
    nftban_forensic_ip_collect "$canon" || {
        if [[ "$json" == true ]]; then _fx_json_min FAILED error "internal failure while collecting"; else echo "FAILED: internal failure while collecting" >&2; fi
        return 2
    }
    if [[ "$json" == true ]]; then nftban_forensic_render_json; else nftban_forensic_render_text; fi
    _fx_r11_timing "$json" "$t0"
    [[ "$FX_EXEC" == PARTIAL ]] && return 3
    return 0
}

nftban_cmd_forensic() {
    local sub="${1:-help}" rc=0
    [[ $# -gt 0 ]] && shift
    case "$sub" in
        help|-h|--help) _nftban_forensic_help; return 0 ;;
        status|ip) ;;
        *) echo "Error: unknown forensic command '$sub' (see: nftban forensic help)" >&2; return 1 ;;
    esac
    # The collectors run in a child shell with plain shell semantics: no errexit / ERR trap,
    # default word splitting, C locale. The caller's shell options are not changed.
    (
        set +eEu +o pipefail
        trap - ERR
        IFS=$' \t\n'
        export LC_ALL=C
        case "$sub" in
            status)
                local json=false a
                for a in "$@"; do
                    case "$a" in
                        --json) json=true ;;
                        -h|--help|help) _nftban_forensic_help; exit 0 ;;
                        *) echo "Error: unknown option '$a' for forensic status" >&2; exit 1 ;;
                    esac
                done
                nftban_forensic_status "$json"; exit $? ;;
            ip) _fx_cmd_ip "$@"; exit $? ;;
        esac
    ) || rc=$?
    command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "forensic"
    return "$rc"
}

export -f nftban_cmd_forensic

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_forensic "$@"
fi
