#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.4.0 - Firewall Management Command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Firewall validation, conflicts, stats, logs, and atomic rollback
#
# meta:name="cmd_firewall"
# meta:type="cli"
# meta:header="NFTBan Firewall Command"
# meta:version="1.78.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Firewall management: validate --strict, conflicts, restore, rebuild, reset"
# meta:inventory.files=""
# meta:inventory.binaries="nft,journalctl,systemctl"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/fwlog.conf"
# meta:inventory.systemd_units="fail2ban.service,firewalld.service,ufw.service,lfd.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-13"
# meta:updated_date="2026-02-20"
# =============================================================================

set -Eeuo pipefail

# v1.236: the write boundary (_fw_atomic_load and every direct nft write here). Loaded here as
# well as by env.sh, because this file is also sourced directly (commit-confirm boot path).
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh"


# =============================================================================
# CONFIGURATION
# =============================================================================

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf" 2>/dev/null || true

: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
# v1.240: follows NFTBAN_LIB_DIR (was a fixed /usr/lib/nftban/cli, so a tree run from another
# lib dir loaded the installed health/logs modules, or none: 'firewall conflicts' failed).
: "${NFTBAN_CLI_DIR:=${NFTBAN_LIB_DIR}/cli}"

# Load strict mode library
# shellcheck source=/usr/lib/nftban/lib/strict.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/strict.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/strict.sh" || return 1
else
    # Fallback to manual strict mode
    set -Eeuo pipefail
fi

# Load version library
# shellcheck source=/usr/lib/nftban/lib/version.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/version.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/version.sh" || return 1
fi

# v1.228.7: the module-enablement authority — the rebuild/reload DDoS and
# PortScan re-apply gates below call nftban_module_effective_enabled, so it must
# be loaded here rather than assumed from the dispatcher chain. Idempotent.
# shellcheck source=/usr/lib/nftban/lib/module_authority.sh
if ! declare -F nftban_module_effective_enabled >/dev/null 2>&1 && \
   [[ -f "${NFTBAN_LIB_DIR}/lib/module_authority.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/module_authority.sh" || return 1
fi


# Load NFT schema (single source of truth for table/set names)
# shellcheck source=/usr/lib/nftban/lib/nft_schema.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" || return 1
    source "${NFTBAN_LIB_DIR}/lib/whitelist_members.sh" || return 1
fi

# Load timestamp library (unified timestamp generation)
# shellcheck source=/usr/lib/nftban/lib/nftban_timestamp.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_timestamp.sh" || return 1
fi

# Load service control library (systemd service/timer primitives)
# shellcheck source=/usr/lib/nftban/lib/nftban_service_control.sh
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_service_control.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_service_control.sh" || return 1
fi

# Load JSON helper for --json support
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"

# v1.229.13 Lane 2B-1a: bounded non-whitespace predicate.
# Loaded soft, matching this file's existing tolerance for an absent lib file
# (every source here is already wrapped in a presence test). The fallback body is
# BYTE-IDENTICAL to the canonical definition in lib/shell_predicates.sh, so an
# absent helper degrades to nothing at all. Without the fallback an absent helper
# would return 127, and a readable ruleset would be silently reported UNKNOWN --
# the exact false-negative class this file exists to prevent.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }

if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# =============================================================================
# HELPERS
# =============================================================================


# _rebuild_run_module_reapply <module> <human_label>
#
# v1.229.12 B-LANE. Runs a module re-apply and PRESERVES ITS EVIDENCE.
#
# ⛔ WHY THIS EXISTS. These calls used to be `nftban <mod> reload 2>/dev/null`. On
# 2026-08-26 three production hosts recorded:
#     PRE state: protected (chains: 16)   POST state: degraded (chains: 6)
# 6 chains is base input/forward/output x2 families, i.e. every module chain absent.
# The rebuild had loaded the base ruleset fine; the MODULE RE-APPLY had failed. But the
# reason was gone: stderr went to /dev/null and the "Warning: ... reload failed" line went
# to the rebuild's own stdout, which the installer never captured. The operator — and this
# lane, months later — got a degraded verdict with no cause. The mechanism was reproducible;
# the TRIGGER was not recoverable from any surviving evidence.
#
# ⛔ NOT MERELY `2>/dev/null` REMOVED. Module stderr can carry secret material, and this
# record is collected into support bundles that are emailed to third parties. Everything
# captured here goes through the canonical redactor (lib/nftban_redact.sh) and is BOUNDED.
# Un-suppressing without redacting would fix diagnosability by creating disclosure — the
# exact trade this project already refused once in the support collector.
#
# Emits one bounded record per module:
#   step / command / start / end / duration / exit / stdout / stderr / result
_rebuild_module_evidence_file() {
    local d="${NFTBAN_DATA_DIR:-/var/lib/nftban}/rebuild-modules"   # v1.242: a folder of root
    declare -F nftban_root_dir >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/log_append.sh" 2>/dev/null || true
    nftban_root_dir "$d" 2>/dev/null || {
        echo "WARNING: no record of the module steps is kept: $d cannot be made or does not belong to root only. The rebuild goes on." >&2
        echo ""; return 0
    }
    echo "$d/reapply-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
}

_rebuild_run_module_reapply() {
    local module="$1" label="$2"
    local ev; ev="${_REBUILD_MODULE_EVIDENCE:-}"
    local out_f err_f rc start end
    out_f=$(nftban_mktemp nftban-mre-out 2>/dev/null) || out_f=""
    err_f=$(nftban_mktemp nftban-mre-err 2>/dev/null) || err_f=""
    start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ -n "$out_f" && -n "$err_f" ]]; then
        nftban "$module" reload >"$out_f" 2>"$err_f"; rc=$?
    else
        nftban "$module" reload >/dev/null 2>&1; rc=$?
    fi
    end=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    # v1.241 P1: a redaction failure is RECORDED in the artifact (<sect>_redaction=FAILED,
    # the lib marker instead of the capture) and reported on stderr. The module rc and the
    # rebuild outcome are unchanged by design: evidence never changes what it records.
    local redact_failed=0
    if [[ -n "$ev" ]]; then
        {
            echo "step=${module}_reload"
            echo "command=nftban $module reload"
            echo "start=$start"
            echo "end=$end"
            echo "exit=$rc"
            echo "result=$([[ $rc -eq 0 ]] && echo SUCCESS || echo FAILED)"
            # Bounded + redacted. An UNAVAILABLE capture is stated, never rendered as empty
            # (an empty stderr and a stderr we failed to capture are different facts).
            local sect
            for sect in stdout:"$out_f" stderr:"$err_f"; do
                local name="${sect%%:*}" path="${sect#*:}" src=0
                if [[ -z "$path" || ! -r "$path" ]]; then
                    echo "${name}=UNAVAILABLE (capture file could not be created)"
                elif [[ ! -s "$path" ]]; then
                    echo "${name}=<empty>"
                else
                    echo "${name}_excerpt<<END"
                    head -c 4096 "$path" | _rebuild_redact_stream || src=$?
                    echo "END"
                    if [[ $src -ne 0 ]]; then
                        echo "${name}_redaction=FAILED"
                        redact_failed=1
                    fi
                fi
            done
            echo
        } >> "$ev" 2>/dev/null
        # the record block ran in this shell; carry its verdict to the operator
    fi

    # Always surface the failure reason to the operator, not just the fact of failure.
    if [[ $rc -ne 0 && "${quiet:-false}" == "false" && -n "$err_f" && -s "$err_f" ]]; then
        local line lrc=0
        line=$(head -c 300 "$err_f" | _rebuild_redact_stream 2>/dev/null) || lrc=$?
        [[ $lrc -eq 0 ]] || redact_failed=1
        echo "    $label reload failed (exit $rc): $(printf '%s' "$line" | tr '\n' ' ')" >&2
    fi
    if [[ $redact_failed -eq 1 ]]; then
        echo "[SECURITY][ERROR] $label re-apply capture could not be redacted; capture withheld" >&2
    fi
    rm -f -- "$out_f" "$err_f" 2>/dev/null
    return $rc
}

# _rebuild_redact_stream — canonical redactor, FAIL CLOSED. If the redactor cannot be
# loaded we emit a marker rather than raw text: an unredactable capture must never reach a
# bundle that gets emailed.
# v1.241 P1: readiness = all three IN THIS SHELL (_NFTBAN_REDACT_LOADED, never exported;
# the function; a non-empty pattern array), so an inherited (possibly stale v1.240
# `|| cat`) function is replaced by re-sourcing. rc 3 + the lib marker on any failure.
_rebuild_redact_stream() {
    if [[ -z "${_NFTBAN_REDACT_LOADED:-}" || -z "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       || ! declare -F nftban_redact_stream >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null || true
    fi
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_stream >/dev/null 2>&1; then
        local rc=0
        nftban_redact_stream || rc=$?
        [[ $rc -eq 0 ]] || return 3
        return 0
    fi
    cat >/dev/null 2>&1
    echo "[REDACTION-UNAVAILABLE: do not share]"
    return 3
}

_firewall_substitute_placeholders() {
    # Substitute __SSH_PORT__ and __CT_LIMIT_*__ placeholders in nftables.conf
    # Usage: _firewall_substitute_placeholders <input_file> <output_file>
    # v1.49.0 FIX-F: CT limits unified with DDoS module config
    # v1.59.0 BUG-2: Fixed SSH port detection priority (sshd_config first, not nft set)
    # v1.59.0 BUG-3: Added input/output guard checks
    local input="$1" output="$2"

    # BUG-3: Guard — verify input exists and output dir is writable
    if [[ ! -f "$input" ]]; then
        echo "[NFTBan ERROR] Template file not found: $input" >&2
        return 1
    fi
    if [[ ! -r "$input" ]]; then
        echo "[NFTBan ERROR] Template file not readable: $input" >&2
        return 1
    fi
    local _output_dir
    _output_dir="$(dirname "$output")"
    if [[ ! -d "$_output_dir" || ! -w "$_output_dir" ]]; then
        echo "[NFTBan ERROR] Output directory not writable: $_output_dir" >&2
        return 1
    fi

    # v1.145 lockout fix (HOLD_V145_AND_FIX_SHELL_RENDER_PORTSD_UNION):
    # __SSH_PORT__ appears ONLY inside `elements = { ... }` for ssh_ports and
    # tcp_ports_in (both ip and ip6) — there is NO single-value context. So we
    # substitute the FULL detected SSH union (comma-separated), NOT just the
    # primary. This keeps EVERY detected SSH listener port in BOTH sets on every
    # reload/rebuild, so a multi-port host can never collapse to primary-only
    # and `nftban firewall reload` can never drop an operator connected on a
    # secondary SSH port. Fallback chain: live union -> ports.d union -> primary
    # -> 22 (never empty, never primary-only when more ports are live).
    local _ssh_port="" _ssh_ports_csv=""
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_port_detect.sh" 2>/dev/null || true
    if declare -f nftban_detect_ssh_ports >/dev/null 2>&1; then
        _ssh_ports_csv=$(nftban_detect_ssh_ports | grep -E '^[0-9]+$' | paste -sd, - 2>/dev/null) || true
    fi
    if declare -f nftban_detect_ssh_primary_port >/dev/null 2>&1; then
        _ssh_port=$(nftban_detect_ssh_primary_port 2>/dev/null) || true
    fi
    [[ -z "$_ssh_port" || ! "$_ssh_port" =~ ^[0-9]+$ ]] && _ssh_port=22
    # Fallback to the persisted ports.d SSH union if live detection returned nothing.
    if [[ -z "$_ssh_ports_csv" ]]; then
        local _portsd="${NFTBAN_CONFIG_DIR:-/etc/nftban}/ports.d/00-ssh.conf"
        if [[ -f "$_portsd" ]]; then
            _ssh_ports_csv=$(grep -oE '^[0-9]+' "$_portsd" 2>/dev/null | sort -un | paste -sd, - 2>/dev/null) || true
        fi
    fi
    # Final fallback: primary (then 22 via the guard above).
    [[ -z "$_ssh_ports_csv" ]] && _ssh_ports_csv="$_ssh_port"
    # Template style: "22, 2222, 55000"
    _ssh_ports_csv=$(printf '%s' "$_ssh_ports_csv" | sed 's/,/, /g')

    # CT limits — use DDoS config when available, else sensible defaults
    # v1.229.13 Lane 3D.2: these are the FALLBACKS used only when
    # conf.d/ddos/classic.conf is absent. They were 15/150/150 while the SHIPPED
    # classic.conf carries 15/200/30 — measured live on lab2/lab3/lab4. Aligned so
    # the fallback renders what a normal install actually enforces. NOT a policy
    # change: A02-3 owns whether these caps should exist at all.
    local _ct_ssh=15 _ct_http=200 _ct_mail=30
    local _ddos_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/ddos/classic.conf"
    local _ddos_local="${_ddos_conf}.local"
    # Source DDoS config (defaults then overrides) to get tuned limits
    # shellcheck disable=SC1090  # dynamic config path
    [[ -f "$_ddos_conf" ]] && source "$_ddos_conf" 2>/dev/null || true
    # shellcheck disable=SC1090  # dynamic config path
    # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
    declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
    _source_local "$_ddos_local"
    # Use DDoS limits if defined, keeping base defaults as fallback
    [[ -n "${DDOS_CLASSIC_SSH_CONN_LIMIT:-}" ]] && _ct_ssh="$DDOS_CLASSIC_SSH_CONN_LIMIT"
    [[ -n "${DDOS_CLASSIC_HTTP_CONN_LIMIT:-}" ]] && _ct_http="$DDOS_CLASSIC_HTTP_CONN_LIMIT"
    [[ -n "${DDOS_CLASSIC_SMTP_CONN_LIMIT:-}" ]] && _ct_mail="$DDOS_CLASSIC_SMTP_CONN_LIMIT"

    # v1.235 forwarding allows (owner D1-D4): project /etc/nftban/forward.d/forward.conf into
    # the fwd_* set placeholders, in the SAME render (one transaction with the rules, and the
    # boot projection). A store that exists but cannot be read REFUSES the render: loading
    # empty allows would silently cut every approved forwarded flow.
    # v1.241 S2: the route rows are projected here too (rule placeholders + the anti-spoof set).
    # A route row that cannot be projected (invalid line, over the cap) also REFUSES the render:
    # a skipped drop row would silently widen what is forwarded (owner N1).
    # Exported function-locals: the awk below reads them through ENVIRON (no -v escape processing).
    local -x FWD_EL_EGRESS="" FWD_EL_UPLINK="" FWD_EL_PUB_TCP4="" FWD_EL_PUB_UDP4="" FWD_EL_PUB_TCP6="" FWD_EL_PUB_UDP6=""
    local -x FWD_EL_ANTISPOOF4="" FWD_EL_ANTISPOOF6="" FWD_RT_DROP4="" FWD_RT_ACCEPT4="" FWD_RT_DROP6="" FWD_RT_ACCEPT6=""
    local -x FWD_EL_HOSTZONE4="" FWD_EL_HOSTZONE6="" FWD_EL_HOSTROW4="" FWD_EL_HOSTROW6=""
    local -x FWD_HZ_DROP4="" FWD_HZ_ACCEPT4="" FWD_HZ_DROP6="" FWD_HZ_ACCEPT6=""
    if declare -F nftban_forward_render_elements >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh"; then
        local _fwd_rc=0
        nftban_forward_render_elements || _fwd_rc=$?
        if [[ $_fwd_rc -eq 3 ]]; then
            echo "[NFTBan ERROR] forwarding route rows cannot be applied: render refused (the running rules are kept)" >&2
            return 1
        elif [[ $_fwd_rc -ne 0 ]]; then
            echo "[NFTBan ERROR] forwarding store unreadable: render refused (the running rules are kept)" >&2
            return 1
        fi
    else
        echo "[NFTBan ERROR] lib/nftban_forward.sh not available: render refused" >&2
        return 1
    fi

    # v1.241: a kernel that refuses the source check refuses the entire ruleset, and the host would
    # have no firewall. There the check is left out; without container interfaces it matches nothing.
    local _nofib=""
    if ! _nftban_fwd_fib_supported; then
        _nofib='/^[[:space:]]*iifname @fwd_antispoof_ifaces fib saddr \. iif oif missing counter drop /d'
        [[ -z "${FWD_EL_ANTISPOOF4}${FWD_EL_ANTISPOOF6}" ]] || echo "[NFTBan WARN] this kernel does not support the source check for container traffic: the rules are loaded without it (see: nftban firewall forward status)" >&2
    fi

    sed -e "s/__SSH_PORT__/${_ssh_ports_csv}/g" \
        -e "$_nofib" \
        -e "s/__CT_LIMIT_SSH__/${_ct_ssh}/g" \
        -e "s/__CT_LIMIT_HTTP__/${_ct_http}/g" \
        -e "s/__CT_LIMIT_MAIL__/${_ct_mail}/g" \
        "$input" \
    | awk '
        /^__FWD_EGRESS_ELEMENTS__$/       { if (ENVIRON["FWD_EL_EGRESS"]   != "") print ENVIRON["FWD_EL_EGRESS"];   next }
        /^__FWD_UPLINK_ELEMENTS__$/       { if (ENVIRON["FWD_EL_UPLINK"]   != "") print ENVIRON["FWD_EL_UPLINK"];   next }
        /^__FWD_PUBLISH_TCP4_ELEMENTS__$/ { if (ENVIRON["FWD_EL_PUB_TCP4"] != "") print ENVIRON["FWD_EL_PUB_TCP4"]; next }
        /^__FWD_PUBLISH_UDP4_ELEMENTS__$/ { if (ENVIRON["FWD_EL_PUB_UDP4"] != "") print ENVIRON["FWD_EL_PUB_UDP4"]; next }
        /^__FWD_PUBLISH_TCP6_ELEMENTS__$/ { if (ENVIRON["FWD_EL_PUB_TCP6"] != "") print ENVIRON["FWD_EL_PUB_TCP6"]; next }
        /^__FWD_PUBLISH_UDP6_ELEMENTS__$/ { if (ENVIRON["FWD_EL_PUB_UDP6"] != "") print ENVIRON["FWD_EL_PUB_UDP6"]; next }
        /^__FWD_ANTISPOOF4_ELEMENTS__$/   { if (ENVIRON["FWD_EL_ANTISPOOF4"] != "") print ENVIRON["FWD_EL_ANTISPOOF4"]; next }
        /^__FWD_ANTISPOOF6_ELEMENTS__$/   { if (ENVIRON["FWD_EL_ANTISPOOF6"] != "") print ENVIRON["FWD_EL_ANTISPOOF6"]; next }
        /^__FWD_ROUTE4_DROP_RULES__$/     { if (ENVIRON["FWD_RT_DROP4"]   != "") print ENVIRON["FWD_RT_DROP4"];   next }
        /^__FWD_ROUTE4_ACCEPT_RULES__$/   { if (ENVIRON["FWD_RT_ACCEPT4"] != "") print ENVIRON["FWD_RT_ACCEPT4"]; next }
        /^__FWD_ROUTE6_DROP_RULES__$/     { if (ENVIRON["FWD_RT_DROP6"]   != "") print ENVIRON["FWD_RT_DROP6"];   next }
        /^__FWD_ROUTE6_ACCEPT_RULES__$/   { if (ENVIRON["FWD_RT_ACCEPT6"] != "") print ENVIRON["FWD_RT_ACCEPT6"]; next }
        /^__FWD_HOSTZONE4_ELEMENTS__$/    { if (ENVIRON["FWD_EL_HOSTZONE4"] != "") print ENVIRON["FWD_EL_HOSTZONE4"]; next }
        /^__FWD_HOSTZONE6_ELEMENTS__$/    { if (ENVIRON["FWD_EL_HOSTZONE6"] != "") print ENVIRON["FWD_EL_HOSTZONE6"]; next }
        /^__FWD_HOSTROW4_ELEMENTS__$/     { if (ENVIRON["FWD_EL_HOSTROW4"] != "") print ENVIRON["FWD_EL_HOSTROW4"]; next }
        /^__FWD_HOSTROW6_ELEMENTS__$/     { if (ENVIRON["FWD_EL_HOSTROW6"] != "") print ENVIRON["FWD_EL_HOSTROW6"]; next }
        /^__FWD_HOST4_DROP_RULES__$/      { if (ENVIRON["FWD_HZ_DROP4"]   != "") print ENVIRON["FWD_HZ_DROP4"];   next }
        /^__FWD_HOST4_ACCEPT_RULES__$/    { if (ENVIRON["FWD_HZ_ACCEPT4"] != "") print ENVIRON["FWD_HZ_ACCEPT4"]; next }
        /^__FWD_HOST6_DROP_RULES__$/      { if (ENVIRON["FWD_HZ_DROP6"]   != "") print ENVIRON["FWD_HZ_DROP6"];   next }
        /^__FWD_HOST6_ACCEPT_RULES__$/    { if (ENVIRON["FWD_HZ_ACCEPT6"] != "") print ENVIRON["FWD_HZ_ACCEPT6"]; next }
        { print }
      ' > "$output"
}

# _firewall_set_elements <conf_file> <set_name> <csv>
# v1.192.1 inc7: DECLARATIVELY set the `elements = { ... }` of a named set inside
# the rendered nft config (both the ip and ip6 `nftban` table blocks). Non-empty
# csv → replace the existing elements line, or insert one if the set has none
# (e.g. udp_ports_in). Empty csv → remove any elements line (canonical empty set
# `set X { type ... }` — never `elements = { }`). This is declarative
# substitution INSIDE the table block, NOT a post-table imperative `flush set`/
# `add element` fragment (that segfaults `nft -c -f` when combined with the
# declarative table render — lab-confirmed inc6 on nftables v1.0.x).
# _firewall_publish_conf <tmp> <final>
#
# v1.228.5 — BUG-SELINUX-RPM-NFTABLES-CROSS-DOMAIN-CONSUMER-DENIAL
#
# Publishes a rendered ruleset atomically AND establishes its canonical SELinux type.
# The rename PRESERVES the temp file's type, and the temp file is created inside
# /etc/nftban, inheriting nftban_conf_t from the directory. Without an explicit
# restorecon on the FINAL path the published file therefore carries nftban_conf_t —
# which the distro nftables.service (nft in iptables_t) cannot read, producing a
# misleading "File not found" and a FAILED_NO_FIREWALL install. Proven on Rocky 9.7:
# a deliberately-set etc_t label returned to nftban_conf_t after a rebuild, so the
# file-context declaration ALONE is not sufficient.
#
# The published type is checked against the loaded file contexts (matchpathcon), so a
# host whose policy module failed to load expects the distro type and still renders.
_firewall_restorecon_nolock() {
    # v1.240 (BUG-RPM-POST-RESTORECON-INHERITS-NFT-OPERATIONS-LOCK-FD): the publish runs
    # under the rebuild's nft_operations.lock (fd 8, opened for append) and the plan /
    # commit-confirm locks; restorecon (setfiles_t) inherited them and SELinux logged
    # `denied { append }` on nftban_var_run_t (v1.239.1 RC upgrade). The child gets
    # stdio only; the locks stay held by this shell (lib/nft_writers.sh, shared since v1.241).
    nftban_exec_stdio_only restorecon -- "$1" 2>/dev/null
}

_firewall_publish_conf() {
    local _tmp="$1" _final="$2"
    local _selinux=0 _prev="${2}.prev" _have_prev=0
    if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
        _selinux=1
    fi

    # v1.241 row 1307: keep the previous file (hard link, same inode and label) until
    # the new one is proven readable, so a wrong label cannot replace a good file.
    if [[ $_selinux -eq 1 && -f "$_final" ]] && ln -f -- "$_final" "$_prev" 2>/dev/null; then
        _have_prev=1
    fi

    mv -- "$_tmp" "$_final" || {
        echo "ERROR: failed to publish rendered nftables configuration to $_final" >&2
        [[ $_have_prev -eq 1 ]] && rm -f -- "$_prev"
        return 1
    }
    chmod 640 "$_final" 2>/dev/null || true
    chown root:nftban "$_final" 2>/dev/null || true

    [[ $_selinux -eq 1 ]] || return 0

    if command -v restorecon >/dev/null 2>&1; then
        _firewall_restorecon_nolock "$_final" \
            || echo "Warning: restorecon failed on $_final; checking its SELinux type" >&2
    fi

    # v1.241 row 1307: ALWAYS verify when SELinux is enabled. The old gate
    # (`semodule -l` lists nftban) could not read the module store from nftband_t, so
    # a unit-started rebuild skipped this check and published nftban_conf_t (EL9
    # v1.240.0 boot failure). The expected type comes from the loaded file contexts;
    # when they cannot be read it is the type our policy assigns.
    local _want _t
    _want=$(matchpathcon -n -- "$_final" 2>/dev/null | awk -F: '{print $3}')
    [[ -n "$_want" ]] || _want="nftban_nftables_conf_t"
    _t=$(stat -c '%C' "$_final" 2>/dev/null | awk -F: '{print $3}')
    if [[ "$_t" != "$_want" ]]; then
        echo "ERROR: $_final has SELinux type '${_t:-unknown}', expected '$_want' — NOT published" >&2
        echo "  The distro nftables.service (iptables_t) cannot read that type; the next" >&2
        echo "  boot would fail to load the firewall with a misleading 'File not found'." >&2
        if [[ $_have_prev -eq 1 ]] && mv -f -- "$_prev" "$_final"; then
            echo "  The previous $_final was restored unchanged." >&2
        else
            echo "  No previous file could be restored; repair with: restorecon -v $_final" >&2
        fi
        return 1
    fi
    [[ $_have_prev -eq 1 ]] && rm -f -- "$_prev"
    return 0
}

# =============================================================================
# firewall render-boot — P12-FPA Phase 2 render-only entry point
# =============================================================================
# Produces the persistent boot projection and NOTHING ELSE. It renders the
# canonical package-owned schema through the existing substitution authority,
# validates it with nft -c, and publishes it atomically through the existing
# publication authority (which owns mode, ownership and the SELinux type).
#
# ⛔ IT MUST NEVER `nft -f`. That is the whole reason it exists. The installer
# needs a valid boot projection ON DISK before IntegrateSystemConf may point the
# distro include at it, and that moment is inside phasePrepare — before nftables
# is enabled and before the SSH-safety invariants of `rebuild` are established.
# `rebuild` renders AND loads, so it cannot be moved there; this can.
#
# ⛔ IT IS NOT A SECOND RENDER AUTHORITY. Every step delegates:
#   substitution -> _firewall_substitute_placeholders
#   publication  -> _firewall_publish_conf
#   orchestration-> nftban_boot_projection_generate (lib/boot_projection.sh)
# which is why it is ~20 lines rather than a parallel implementation.
# v1.235 R-DEC: every verb that loads, replaces or publishes NFTBan rules refuses
# while the per-boot emergency bypass (kernel parameter nftban=disabled) is
# active. Fail closed: if the shared library cannot be loaded, the exact-word
# check is done here, so a missing library can never skip the bypass.
# v1.235 D10: while a commit-confirm rollback has FAILED, no other path may load or
# publish rules (the kernel state is kept for recovery). Retrying the rollback is exempt.
_fw_cc_guard() {
    local _hf="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/commit-confirm.rollback-failed"
    [[ -e "$_hf" || -L "$_hf" ]] || return 0
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null || { echo "REFUSED: $1: a commit-confirm rollback FAILED" >&2; return 1; }
    cc_refuse_if_rollback_failed "$1"
}

# v1.235 K9 (owner 2026-10-08, same cause as C20): every path that REPLACES the nftban forward
# chain runs the SAME preflight as the package (lib/nftban_immutable_owned.sh): hand-added forward
# rules STOP it before any change unless their migration plan was approved (UNKNOWN also STOPS;
# --force is not an approval). No second implementation.
_fw_forward_guard() {
    if ! declare -F nftban_forward_unmanaged_preflight >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_immutable_owned.sh" 2>/dev/null \
            || { echo "REFUSED: $1: the forward-rule check could not be loaded (lib/nftban_immutable_owned.sh)" >&2; return 1; }
    fi
    nftban_forward_unmanaged_preflight "nftban $1"
}

_fw_bypass_guard() {
    if ! declare -F nftban_refuse_under_bypass >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
    fi
    if declare -F nftban_refuse_under_bypass >/dev/null 2>&1; then
        nftban_refuse_under_bypass "$1"
        return
    fi
    local -a _w=()
    local _x
    IFS=" " read -r -a _w < /proc/cmdline 2>/dev/null || return 0
    for _x in "${_w[@]}"; do
        if [[ "$_x" == "nftban=disabled" ]]; then
            echo "REFUSED: $1 — EMERGENCY BYPASS ACTIVE for this boot (kernel parameter nftban=disabled)." >&2
            return 1
        fi
    done
    return 0
}

# v1.235 (owner 2026-10-10): every verb that loads or replaces NFTBan rules runs only with
# granted firewall authority (lib/service_control.sh nftban_firewall_authority, the twin of
# the Go state.FirewallAuthority). Refused: a refused/interrupted/failed install, a DISABLED
# NFTBan (rebuild/init/reload/reset/restore: 'nftban enable' first), the bypass. Fail closed:
# a library that cannot be loaded refuses. `firewall takeover` is the documented recovery
# transaction and is not gated here.
_fw_authority_guard() {
    # Help is inert (v1.141 B5): `<verb> --help` prints and changes nothing, so it is never refused.
    # ONLY -h/--help and ONLY as the verb's FIRST argument (found by the nftban-7c review):
    # firewall_restore treats only $1 as help (`restore <file> --help` would restore), and
    # render-boot does not know a bare `help` (it would publish the projection). A bare `help`
    # without authority is refused, which changes nothing.
    case "${2:-}" in -h|--help) return 0 ;; esac
    if ! declare -F nftban_refuse_without_authority >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
    fi
    if ! declare -F nftban_refuse_without_authority >/dev/null 2>&1; then
        echo "REFUSED: $1 — the firewall-authority check could not be loaded (lib/service_control.sh)" >&2
        return 1
    fi
    nftban_refuse_without_authority "$1"
}

_firewall_render_boot() {
    local quiet="false" arg inert="false"
    for arg in "$@"; do
        case "$arg" in
            --quiet|-q) quiet="true" ;;
            --inert) inert="true" ;;
            --help|-h)
                cat <<'RBHELP'
Usage: nftban firewall render-boot [--quiet] [--inert]

Generate the persistent boot projection from the canonical NFTBan firewall
schema and publish it atomically. Does NOT load the ruleset into the kernel.

  renders   /usr/lib/nftban/templates/nftables.conf.tpl
  publishes /etc/nftban/generated/nftban-boot.nft

  --inert   publish the INERT projection (no NFTBan table; used while NFTBan
            is disabled — v1.235). `nftban enable` re-publishes the active one.

Use `nftban firewall rebuild` to render AND apply a ruleset.
RBHELP
                return 0 ;;
        esac
    done

    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/boot_projection.sh" 2>/dev/null || true
    if ! declare -F nftban_boot_projection_generate >/dev/null 2>&1; then
        echo "ERROR: boot projection authority not available (lib/boot_projection.sh)" >&2
        return 1
    fi

    local schema="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/templates/nftables.conf.tpl"
    local target; target="$(nftban_boot_projection_path)"

    # v1.235 row 486 (owner U1): while the STORED choice is disabled, every publication
    # is inert, including the installer's render-boot, so an upgrade of a disabled NFTBan
    # can never make it load at the next boot.
    # Fail closed: if the stored choice cannot be read, nothing is published (an active
    # projection published while disabled would undo `disable` at the next boot).
    if [[ "$inert" != "true" ]]; then
        if ! declare -F nftban_master_switch_on >/dev/null 2>&1; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" || true
        fi
        if ! declare -F nftban_master_switch_on >/dev/null 2>&1; then
            echo "ERROR: the stored enable/disable choice cannot be read (lib/service_control.sh) — boot projection NOT published; the previous boot path is unchanged" >&2
            return 1
        fi
        local _ms_rc=0
        nftban_master_switch_on || _ms_rc=$?
        if [[ $_ms_rc -eq 2 ]]; then
            # v1.235 K2: neither active nor inert is published; the last published projection stays.
            echo "ERROR: NFTBan master switch is $(nftban_master_switch_invalid_text) — boot projection NOT published; the previous boot path is unchanged." >&2
            return 1
        elif [[ $_ms_rc -ne 0 ]]; then
            inert="true"
            [[ "$quiet" == "false" ]] && echo "NFTBan is disabled (stored choice): publishing the INERT projection"
        fi
    fi

    if [[ "$inert" == "true" ]]; then
        [[ "$quiet" == "false" ]] && echo "Publishing INERT boot projection (no NFTBan table at boot)..."
        if ! nftban_boot_projection_publish_inert "$target"; then
            echo "ERROR: inert boot projection was NOT published — the previous boot path is unchanged" >&2
            return 1
        fi
        [[ "$quiet" == "false" ]] && echo "  published (inert): $target"
        return 0
    fi

    [[ "$quiet" == "false" ]] && echo "Rendering boot projection from canonical schema..."
    if ! nftban_boot_projection_generate "$schema" "$target"; then
        echo "ERROR: boot projection was NOT published — the previous boot path is unchanged" >&2
        return 1
    fi
    [[ "$quiet" == "false" ]] && echo "  published: $target"
    return 0
}

# _firewall_rebuild_refresh_boot_projection <source_file> <loaded_conf> <quiet>
# v1.234 R-11 (BUG-BOOT-PROJECTION-CARRIES-ONLY-TEMPLATE-PORTS). Called by the
# rebuild after a successful atomic load. Prints exactly ONE state word on stdout:
#   refreshed | not-established | failed
# Since v1.229.13 (#1366) nftables.service includes generated/nftban-boot.nft,
# which was written once by the installer with the template ports only, while the
# rebuild rendered the complete ports into /etc/nftban/nftables.conf — a file
# nothing loads any more. Every reboot and every `systemctl restart nftables`
# therefore came up with the panel/service ports closed until the daemon's delayed
# sync, and an administrator's removal of 80/443 was reversed at boot.
# One render, two consumers: the projection is published from the SAME file the
# kernel was given (no second render path) through the same publication authority
# (nftban_boot_projection_publish -> _firewall_publish_conf, SELinux-aware).
# REFRESH ONLY: the projection is CREATED by `firewall render-boot` (the installer
# gates the include transition on that); a rebuild never establishes boot
# authority that the installer did not.
_firewall_rebuild_refresh_boot_projection() {
    local source_file="$1" loaded="$2" quiet="${3:-false}" bp
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/boot_projection.sh" 2>/dev/null || true
    if ! declare -F nftban_boot_projection_publish >/dev/null 2>&1; then
        if [[ -s "${NFTBAN_CONFIG_DIR:-/etc/nftban}/generated/nftban-boot.nft" ]]; then
            # A projection exists but its authority cannot be loaded: it can no
            # longer be kept in step with the rebuild. Never a silent pass.
            echo "ERROR: boot projection authority (lib/boot_projection.sh) not available — boot projection NOT refreshed" >&2
            echo failed; return 0
        fi
        echo not-established; return 0
    fi
    bp="$(nftban_boot_projection_path)"
    if [[ ! -s "$bp" ]]; then
        echo not-established; return 0
    fi
    if [[ -z "$source_file" ]]; then
        # Pre-template legacy config: nothing was rendered, so there is no complete
        # render to publish. Reported, never silently skipped.
        echo "WARNING: boot projection NOT refreshed — legacy pre-template config has no rendered ruleset" >&2
        echo failed; return 0
    fi
    # v1.235 row 486 (owner U1): while the STORED choice is disabled, the projection
    # stays INERT, so nothing can make NFTBan come back by itself at the next boot.
    # Since 2026-10-10 (contract D11) the firewall verbs REFUSE while disabled, so this
    # branch is a backstop for any other path that reaches the rebuild core.
    # Fail closed, as in render-boot: an unreadable stored choice never publishes.
    if ! declare -F nftban_master_switch_on >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >&2 || true
    fi
    if ! declare -F nftban_master_switch_on >/dev/null 2>&1; then
        echo "ERROR: the stored enable/disable choice cannot be read (lib/service_control.sh) — boot projection NOT refreshed" >&2
        echo failed; return 0
    fi
    local _ms_rc=0
    nftban_master_switch_on || _ms_rc=$?
    if [[ $_ms_rc -eq 2 ]]; then
        # v1.235 K2: an INVALID choice publishes nothing (the last published projection stays).
        echo "ERROR: NFTBan master switch is $(nftban_master_switch_invalid_text) — boot projection NOT refreshed" >&2
        echo failed; return 0
    fi
    if [[ $_ms_rc -ne 0 ]]; then
        if nftban_boot_projection_publish_inert "$bp" >&2; then
            echo "WARNING: NFTBan is DISABLED (stored choice): the rules just loaded apply until the next reboot only; boot projection kept INERT. Run 'nftban enable' to make them persistent." >&2
            echo refreshed; return 0
        fi
        echo "ERROR: NFTBan is disabled but the INERT boot projection could not be published" >&2
        echo failed; return 0
    fi
    if nftban_boot_projection_publish "$loaded" "$bp" >&2; then
        [[ "$quiet" == "false" ]] && echo "    Boot projection refreshed: $bp" >&2
        echo refreshed; return 0
    fi
    echo "ERROR: boot projection could NOT be refreshed — the next boot or nftables.service restart would load stale ports" >&2
    echo failed
    return 0
}

_firewall_set_elements() {
    local conf="$1" name="$2" csv="$3"
    # v1.228.5: fail with the ACTUAL cause. Previously a missing interpreter surfaced
    # as "ensure nftban-core is present and SSH port is detectable", which names the
    # wrong subject entirely. Checked here so the diagnostic precedes any rendering.
    if ! command -v perl >/dev/null 2>&1; then
        echo "ERROR: required runtime dependency 'perl' is unavailable — service-port" >&2
        echo "  element rendering cannot be completed. Existing firewall preserved." >&2
        echo "  Install it (EL: dnf install perl-interpreter) then retry: nftban firewall rebuild" >&2
        return 1
    fi
    csv="${csv#"${csv%%[![:space:]]*}"}"; csv="${csv%"${csv##*[![:space:]]}"}"  # trim
    # Defense-in-depth: element list must be only digits/commas/spaces.
    if [[ -n "$csv" && ! "$csv" =~ ^[0-9,\ ]+$ ]]; then
        echo "ERROR: invalid element list for set $name: '$csv'" >&2
        return 1
    fi
    NFTBAN_SET="$name" NFTBAN_VAL="$csv" perl -0pi -e '
        my $n = $ENV{NFTBAN_SET}; my $v = $ENV{NFTBAN_VAL};
        if (length $v) {
            unless (s/(set \Q$n\E \{[^{}]*?)elements = \{[^}]*\}/$1elements = { $v }/g) {
                # Empty set (no elements line, e.g. udp_ports_in which carries
                # only a `comment` line in the template): insert elements on its
                # OWN line before the closing brace, indented one level deeper
                # than the brace. Merging onto the preceding (comment) line
                # produces `comment "..."  elements = {...}` — an nft syntax error.
                s/(set \Q$n\E \{[^{}]*?)\n([ \t]*)\}/$1\n$2\telements = { $v }\n$2}/g;
            }
        } else {
            s/(set \Q$n\E \{[^{}]*?)\n[ \t]*elements = \{[^}]*\}/$1/g;
        }
    ' "$conf" || { echo "ERROR: failed to set elements for $name in $conf" >&2; return 1; }
    return 0
}

# _firewall_complete_service_ports <conf_file>
# v1.192.1 (D-V192-RESIDUAL-REBUILD-DROP): make the four service-port sets COMPLETE
# in the rendered config — DECLARATIVELY, inside the table blocks — using the
# config authority (the SAME ports.LoadAllPorts daemon sync uses). So the single
# atomic `nft -f` installs complete tcp_ports_in/out + udp_ports_in/out (ip AND
# ip6); no post-load gap; durable config complete before any daemon sync.
#
# FAIL-CLOSED: returns non-zero on ANY failure (authority binary missing, render
# error, empty output, no SSH-port authority, empty tcp_ports_in, or substitution
# failure). The caller MUST abort before `nft -f` — never apply a skeletal
# {SSH,80,443} ruleset (the residual bug class). No silent skeletal fallback.
_firewall_complete_service_ports() {
    local conf="$1"
    local _bin="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core"
    if [[ ! -x "$_bin" ]]; then
        echo "ERROR: $_bin missing — cannot render complete service-port sets (refusing skeletal apply)" >&2
        return 1
    fi

    # SSH-port authority (fail-closed if none — never render service ports w/o SSH).
    local _ssh_csv="" _ssh_primary=""
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_port_detect.sh" 2>/dev/null || true
    if declare -f nftban_detect_ssh_ports >/dev/null 2>&1; then
        _ssh_csv=$(nftban_detect_ssh_ports | grep -E '^[0-9]+$' | paste -sd, - 2>/dev/null) || true
    fi
    if declare -f nftban_detect_ssh_primary_port >/dev/null 2>&1; then
        _ssh_primary=$(nftban_detect_ssh_primary_port 2>/dev/null) || true
    fi
    [[ -z "$_ssh_csv" && -n "$_ssh_primary" ]] && _ssh_csv="$_ssh_primary"
    if [[ -z "$_ssh_csv" ]]; then
        local _portsd="${NFTBAN_CONFIG_DIR:-/etc/nftban}/ports.d/00-ssh.conf"
        [[ -f "$_portsd" ]] && _ssh_csv=$(grep -oE '^[0-9]+' "$_portsd" 2>/dev/null | sort -un | paste -sd, - 2>/dev/null) || true
    fi
    if [[ -z "$_ssh_csv" ]]; then
        echo "ERROR: no SSH-port authority — refusing to render service ports (lockout guard)" >&2
        return 1
    fi

    # Per-set effective element CSVs from the config authority (KEY=CSV lines).
    local _elems=""
    if ! _elems=$(NFTBAN_EFFECTIVE_SSH_PORTS="$_ssh_csv" "$_bin" ports render-effective 2>/dev/null); then
        echo "ERROR: effective service-port render failed (nftban-core ports render-effective) — existing firewall preserved" >&2
        return 1
    fi
    if [[ -z "$_elems" ]]; then
        echo "ERROR: effective service-port render produced empty output — refusing skeletal apply" >&2
        return 1
    fi
    local _tin _tout _uin _uout
    _tin=$(printf '%s\n' "$_elems"  | sed -n 's/^NFTBAN_SVC_TCP_IN=//p')
    _tout=$(printf '%s\n' "$_elems" | sed -n 's/^NFTBAN_SVC_TCP_OUT=//p')
    _uin=$(printf '%s\n' "$_elems"  | sed -n 's/^NFTBAN_SVC_UDP_IN=//p')
    _uout=$(printf '%s\n' "$_elems" | sed -n 's/^NFTBAN_SVC_UDP_OUT=//p')
    # tcp_ports_in must be non-empty (baseline + SSH) — lockout guard.
    if [[ -z "${_tin// /}" ]]; then
        echo "ERROR: effective tcp_ports_in is empty — refusing (lockout guard)" >&2
        return 1
    fi

    _firewall_set_elements "$conf" tcp_ports_in  "$_tin"  || return 1
    _firewall_set_elements "$conf" tcp_ports_out "$_tout" || return 1
    _firewall_set_elements "$conf" udp_ports_in  "$_uin"  || return 1
    _firewall_set_elements "$conf" udp_ports_out "$_uout" || return 1
    return 0
}

# _firewall_record_transition_health <trigger> <t0_ms>
# v1.192.1 PR-B: after a SUCCESSFUL transition, record harm-keyed transition
# health (service-port / floor / table-absent breaches; never cadence). Best
# effort — must NEVER fail or slow the firewall path.
_firewall_record_transition_health() {
    local trigger="${1:-rebuild}" t0="${2:-0}"
    local helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_transition_health.sh"
    [[ -r "$helper" ]] || return 0
    # shellcheck source=/dev/null
    source "$helper" 2>/dev/null || return 0
    declare -f fth_record_transition >/dev/null 2>&1 || return 0
    local t1 dur=0
    t1=$(date +%s%3N 2>/dev/null || echo 0)
    if [[ "$t0" =~ ^[0-9]+$ && "$t1" =~ ^[0-9]+$ && "$t1" -ge "$t0" && "$t0" -gt 0 ]]; then
        dur=$((t1 - t0))
    fi
    fth_record_transition "$trigger" "$dur" >/dev/null 2>&1 || true
    return 0
}

# _firewall_reset_transition_health [reason]
# v1.198.2 PR-A (BUG-FW-TRANSITION-HEALTH-COUNTER-STICKY-NO-RESET): after a CLEAN
# rebuild (post_status protected|idle, all checks passed ⇒ floor intact + atomic
# + tables present + baseline re-recorded), clear any STALE cumulative
# transition-health counters via the gated official reset. fth_reset_transition_health
# self-verifies there is NO CURRENT breach before zeroing (no masking) and touches
# ONLY the state JSON (no ban/nft mutation, no reset --force). Best effort — must
# NEVER fail or slow the firewall path.
_firewall_reset_transition_health() {
    local reason="${1:-firewall rebuild: clean re-baseline}"
    local helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_transition_health.sh"
    [[ -r "$helper" ]] || return 0
    # shellcheck source=/dev/null
    source "$helper" 2>/dev/null || return 0
    declare -f fth_reset_transition_health >/dev/null 2>&1 || return 0
    fth_reset_transition_health "$reason" >/dev/null 2>&1 || true
    return 0
}

# _firewall_transition_health_cmd [status|ack|reset]
# v1.198.2 PR-A: operator surface for the firewall-transition health alarm.
#   status (default) — print the current CODE|reason from fth_eval_health.
#   ack|reset        — clear a RESOLVED alarm via the gated fth_reset (refuses if a
#                      CURRENT breach remains — no masking; state-JSON only, no ban loss).
_firewall_transition_health_cmd() {
    local action="${1:-status}"
    local helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_transition_health.sh"
    if [[ ! -r "$helper" ]]; then echo "ERROR: transition-health module not found" >&2; return 1; fi
    # shellcheck source=/dev/null
    source "$helper" 2>/dev/null || { echo "ERROR: cannot load transition-health module" >&2; return 1; }
    case "$action" in
        status|"")
            local res code reason
            res=$(fth_eval_health 2>/dev/null || echo "0|"); code="${res%%|*}"; reason="${res#*|}"
            case "$code" in
                0) if fth_kernel_readable; then echo "Firewall transition health: OK"
                   else echo "Firewall transition health: no recorded breach; current state not checked (the kernel ruleset could not be read)"; fi ;;
                1) echo "Firewall transition health: WARNING — ${reason}" ;;
                2) echo "Firewall transition health: ERROR — ${reason}" ;;
                3) echo "Firewall transition health: CRITICAL — ${reason}" ;;
                *) echo "Firewall transition health: unknown" ;;
            esac
            ;;
        ack|reset|clear)
            if ! declare -f fth_reset_transition_health >/dev/null 2>&1; then
                echo "ERROR: reset path unavailable in this build" >&2; return 1
            fi
            fth_reset_transition_health "operator ack via 'nftban firewall transition-health $action'"
            local rc=$?
            case "$rc" in
                0) echo "✓ Firewall-transition health alarm cleared (counters reset; live floor verified intact; audit history preserved)." ;;
                2) echo "✗ Refused: a CURRENT firewall-transition breach still exists — restore the floor first with 'nftban firewall rebuild', then retry." >&2; return 2 ;;
                *) echo "✗ Reset failed (state-write error)." >&2; return 1 ;;
            esac
            ;;
        *)
            echo "Usage: nftban firewall transition-health [status|ack]" >&2; return 1 ;;
    esac
    return 0
}

# =============================================================================
# MAIN COMMAND HANDLER
# =============================================================================

# v1.234 help routing (cli/sbin/nftban _nftban_verb_help_requested): these
# verbs print their OWN help for `<verb> --help|-h|help` before acting, so the
# router passes the help token through to them. Every other verb of this module
# gets the module help. Each listed verb is swept as root for inertness by
# cli_help_inertness_universal_test.sh (Part B); list a verb here only if its
# handler checks for help before any mutation.
# shellcheck disable=SC2034  # read by cli/sbin/nftban via indirect expansion
_NFTBAN_HELP_OWNED_VERBS_firewall="check conflicts record reload render-boot reset restore stats takeover validate whitelist-session"

nftban_cmd_firewall() {
    # Main firewall command handler
    # Usage: nftban firewall <subcommand> [options]

    local subcommand="${1:-help}"

    # Check for --json flag in all args (suppress banner for JSON output)
    local json_mode=false
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode=true && break || true
    done

    # Show banner (skip for JSON output to avoid polluting machine-readable output)
    if [[ "$json_mode" == "false" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
            if [[ $(type -t nftban_banner) == "function" ]]; then
                nftban_banner
            fi
        fi
        echo ""
    fi

    # OBS-SSHPORT-55000-FAMILY: external admin SSH-port warn-only + lockout-net guard.
    # Defines nftban_ssh_pre_rebuild_lockout_guard + nftban_ssh_admin_port_audit; safe no-op
    # when not in an SSH session / on opt-out. shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_admin_port_guard.sh" 2>/dev/null || true

    # v1.240 (CLI audit 2026-12-06, BUG-CLI-HELP-NOT-INERT-RESIDUAL-AT-V1235-1): a help flag
    # after a guarded verb prints that verb's help BEFORE the bypass/authority/commit-confirm/
    # forward guards. `firewall reset|restore|takeover --help` ran the kernel forward-chain
    # preflight and exited 1; `firewall restore csf --help` re-armed csf; `whitelist-session
    # remove --help` checked write authority. Nothing below runs on a help request.
    local _fw_ha
    for _fw_ha in "${@:2}"; do
        case "$_fw_ha" in
            --) break ;;
            -h|--help)
                case "$subcommand" in
                    reset)             show_reset_help; return 0 ;;
                    restore)           show_restore_help; return 0 ;;
                    record)            show_record_help; return 0 ;;
                    takeover)          firewall_takeover --help; return 0 ;;
                    render-boot)       _firewall_render_boot --help; return 0 ;;
                    whitelist-session) firewall_whitelist_session --help; return 0 ;;
                    init|rebuild|confirm|rollback) show_firewall_help; return 0 ;;
                esac
                break
                ;;
        esac
    done

    case "$subcommand" in
        help|-h|--help)
            show_firewall_help
            return 0
            ;;
        status)
            shift
            firewall_status "$@"
            ;;
        init)
            # v1.38.0: BUG-002 — alias to rebuild (firewall init was never implemented)
            # v1.235 audit H4: an alias loads rules exactly like rebuild, so it carries the same
            # guards (R-DEC bypass, D10 rollback-failed).
            shift
            _fw_bypass_guard "firewall init" || return 1
            _fw_authority_guard "firewall init" "$@" || return 1
            _fw_cc_guard "firewall init" || return 1
            _fw_forward_guard "firewall init" || return 1
            nftban_ssh_pre_rebuild_lockout_guard init "$@" || true
            firewall_rebuild "$@"
            ;;
        validate)
            shift
            firewall_validate "$@"
            ;;
        check)
            shift
            firewall_check "$@"
            ;;
        stats)
            shift
            firewall_stats "$@"
            ;;
        logs)
            shift
            # Load logs command on-demand
            if [[ -f "${NFTBAN_CLI_DIR}/cmd_firewall_logs.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_CLI_DIR}/cmd_firewall_logs.sh" || return 1
                nftban_cmd_firewall_logs "$@"
            else
                echo "ERROR: Firewall logs module not found" >&2
                return 1
            fi
            ;;
        reload)
            shift
            # Help stays inert (v1.141 B5, help-owned verb): firewall_reload prints its own help
            # before acting, so a help token skips the guards. The K9 forward guard runs nft.
            local _ra
            for _ra in "$@"; do
                case "$_ra" in
                    --) break ;;
                    -h|--help|help) firewall_reload "$@"; return ;;
                esac
            done
            _fw_bypass_guard "firewall reload" || return 1
            _fw_authority_guard "firewall reload" "$@" || return 1
            _fw_cc_guard "firewall reload" || return 1
            _fw_forward_guard "firewall reload" || return 1
            nftban_ssh_pre_rebuild_lockout_guard reload "$@" || true
            firewall_reload "$@"
            ;;
        rebuild)
            shift
            _fw_bypass_guard "firewall rebuild" || return 1
            _fw_authority_guard "firewall rebuild" "$@" || return 1
            _fw_cc_guard "firewall rebuild" || return 1
            _fw_forward_guard "firewall rebuild" || return 1
            nftban_ssh_pre_rebuild_lockout_guard rebuild "$@" || true
            firewall_rebuild "$@"
            ;;
        render-boot)
            # P12-FPA: render + publish the boot projection WITHOUT loading it.
            shift
            _fw_bypass_guard "firewall render-boot" || return 1
            # An INERT projection (what disable publishes) is always allowed; an ACTIVE one
            # would load NFTBan rules at the next boot, so it needs firewall authority.
            local _rb_a _rb_inert=0
            for _rb_a in "$@"; do [[ "$_rb_a" == "--inert" ]] && _rb_inert=1; done
            if [[ $_rb_inert -eq 0 ]]; then
                _fw_authority_guard "firewall render-boot" "$@" || return 1
            fi
            _fw_cc_guard "firewall render-boot" || return 1
            _firewall_render_boot "$@"
            ;;
        reset)
            shift
            _fw_bypass_guard "firewall reset" || return 1
            _fw_authority_guard "firewall reset" "$@" || return 1
            _fw_cc_guard "firewall reset" || return 1
            _fw_forward_guard "firewall reset" || return 1
            firewall_reset "$@"
            ;;
        conflicts)
            # Delegate to health conflicts (single implementation)
            shift
            if [[ -f "${NFTBAN_CLI_DIR}/cmd_health_analysis.sh" ]]; then
                # shellcheck source=/dev/null
                source "${NFTBAN_CLI_DIR}/cmd_health_analysis.sh" || return 1
                nftban_health_cmd_conflicts "$@"
            else
                echo "ERROR: Health analysis module not found" >&2
                return 1
            fi
            ;;
        restore)
            shift
            _fw_bypass_guard "firewall restore" || return 1
            _fw_authority_guard "firewall restore" "$@" || return 1
            _fw_cc_guard "firewall restore" || return 1
            _fw_forward_guard "firewall restore" || return 1
            firewall_restore "$@"
            ;;
        confirm)
            # v1.235 commit-confirm: confirm the pending `rebuild --confirm` apply.
            shift
            _fw_bypass_guard "firewall confirm" || return 1
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" || return 1
            cc_confirm "${1:-}"
            ;;
        rollback)
            # v1.235 commit-confirm: roll back the pending apply now (--auto: deadline unit;
            # --boot: boot unit; --abandon: operator clears a FAILED rollback after recovery).
            shift
            _fw_bypass_guard "firewall rollback" || return 1
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" || return 1
            local _cc_id="" _cc_mode="manual" _cc_a
            for _cc_a in "$@"; do
                case "$_cc_a" in
                    --auto|--boot) _cc_mode="$_cc_a" ;;
                    --abandon)     _cc_mode="abandon" ;;
                    *)             _cc_id="$_cc_a" ;;
                esac
            done
            # v1.235 audit H2: --boot (the boot unit) is cc_boot: it re-raises the D10 alarm and
            # keeps a failed rollback held; only a PENDING apply is rolled back at boot.
            if [[ "$_cc_mode" == "abandon" ]]; then cc_abandon "$_cc_id"
            elif [[ "$_cc_mode" == "--boot" ]]; then cc_boot
            else cc_rollback "$_cc_id" "$_cc_mode"; fi
            ;;
        record)
            shift
            firewall_record "$@"
            ;;
        transition-health|fw-transition-health)
            # v1.198.2 PR-A: report or ACK/reset the firewall-transition health alarm.
            shift
            _firewall_transition_health_cmd "$@"
            ;;
        takeover)
            shift
            _fw_bypass_guard "firewall takeover" || return 1
            _fw_cc_guard "firewall takeover" || return 1
            _fw_forward_guard "firewall takeover" || return 1
            nftban_ssh_pre_rebuild_lockout_guard takeover "$@" || true
            firewall_takeover "$@"
            ;;
        whitelist-session)
            shift
            firewall_whitelist_session "$@"
            ;;
        forward)
            # v1.235 forwarding policy (owner D1-D5; bans Q1/Q2 2026-10-08).
            shift
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_forward.sh" || return 1
            nftban_forward_cli "$@"
            ;;
        ssh-audit|ssh-port-audit)
            # OBS-SSHPORT-55000-FAMILY: read-only report of sshd listeners vs ssh_ports
            # vs declared external admin ports (NFTBAN_EXTERNAL_ADMIN_SSH_PORTS).
            shift
            nftban_ssh_admin_port_audit "$@"
            ;;
        *)
            echo "ERROR: Unknown firewall subcommand: $subcommand" >&2
            echo "Try 'nftban firewall help' for more information." >&2
            return 1
            ;;
    esac
}

# =============================================================================
# SUBCOMMAND: WHITELIST-SESSION (v1.120 — D-UPDATE-OPERATOR-SELF-BAN-GAP-001)
# =============================================================================
# Manage time-bounded operator-session whitelist entries in
# /etc/nftban/whitelist.d/00-session.conf. Each entry carries an inline
# `# EXPIRES_AT=<RFC3339>` marker; the whitelist loader (v1.119 CIDR-aware,
# extended in v1.120) skips expired entries at load time.
#
# v1.120 ships text-mode only. The `--json` flag is REJECTED with an
# operator-actionable error message per V120_OPERATOR_TEMP_WHITELIST_
# SCHEMA_IMPACT_DECISION.md §4 amendment (deferred to v1.121 pending the
# Q2 schema-envelope question).
firewall_whitelist_session() {
    local action="${1:-}"
    [[ -n "$action" ]] && shift

    # V120 §4 amendment: reject --json early at every entry point.
    # The loop below checks ALL remaining args for --json or -j and refuses.
    # v1.241 HD-08: the refusal states the reason and the alternative, not internal
    # decision documents (V120 schema decision; still text-only).
    local arg
    for arg in "$@"; do
        case "$arg" in
            --json|-j)
                cat >&2 <<'JSON_REFUSE_EOF'
ERROR: --json is not supported by `nftban firewall whitelist-session` (text output only).

For machine-readable data, read /etc/nftban/whitelist.d/00-session.conf
(one entry per line, inline `# EXPIRES_AT=<RFC3339>  REASON=<...>  ADDED_BY=<...>`
markers), or parse the text output of: nftban firewall whitelist-session list
JSON_REFUSE_EOF
                return 2
                ;;
        esac
    done

    case "$action" in
        add)        _whitelist_session_add "$@" ;;
        list)       _whitelist_session_list "$@" ;;
        remove|rm)  _whitelist_session_remove "$@" ;;
        cleanup)    _whitelist_session_cleanup "$@" ;;
        -h|--help|help|"")
            cat <<'HELP_EOF'
Usage: nftban firewall whitelist-session <action> [args]

Manage time-bounded operator-session whitelist entries.

Actions:
  add <ip-or-cidr> --ttl <duration> [--reason <text>]
      Add a temporary whitelist entry with EXPIRES_AT = now + ttl.
      Duration format: 30m, 1h, 1h30m, 24h, etc. (Go's time.ParseDuration).
      Re-adding the same IP REFRESHES the entry (does not duplicate).
      Calls `nftban firewall reload` to make the entry effective immediately.

  list
      Show all non-expired session entries: IP | TTL remaining | Reason | Added-By.
      Text output only (no --json).

  remove <ip-or-cidr>
      Delete the entry for the given IP from 00-session.conf and reload.

  cleanup
      Manually remove all expired entries from 00-session.conf.
      (The loader skips expired entries at load time regardless; this is
      file-hygiene only.)

Notes:
  - This file is machine-managed: do NOT hand-edit /etc/nftban/whitelist.d/00-session.conf.
  - Permanent operator entries belong in 99-manual.conf (NOT this file).
  - Static host-interface entries belong in 00-system.conf (NOT this file).
  - Requires a root shell (writes /etc/nftban/whitelist.d/); membership of the nftban group is not enough.

An install, an update, a firewall takeover and `nftban enable` keep the SSH address of
your session in this file for 30 minutes, also through sudo. When the connection cannot
be identified (console, tmux, automation) they add nothing and this command adds it.

HELP_EOF
            return 0
            ;;
        *)
            echo "ERROR: Unknown whitelist-session action: $action" >&2
            echo "Try 'nftban firewall whitelist-session help' for usage." >&2
            return 1
            ;;
    esac
}

# Internal helper: 00-session.conf path (overridable for hermetic tests)
_NFTBAN_SESSION_WHITELIST_PATH="${_NFTBAN_SESSION_WHITELIST_PATH:-/etc/nftban/whitelist.d/00-session.conf}"

# §4.1: cross-process / cross-language advisory lock shared with the Go installer
# (internal/installer/safety/session_whitelist.go). Both sides flock(2) this SAME
# path to serialize the read-modify-write of 00-session.conf so a concurrent
# `nftban update` (Go) and a CLI add/remove/cleanup can't lose an update (atomic
# rename only prevents torn reads, not lost updates). Volatile /run, on-demand;
# overridable for hermetic tests.
# v1.238: in the root-only writers dir (fhs-spec). v1.239: this is the only session-whitelist
# lock (the v1.237 copy in /run/nftban is no longer taken; upgrade bridge = v1.238).
_NFTBAN_SESSION_WL_LOCK="${_NFTBAN_SESSION_WL_LOCK:-${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/session_whitelist.lock}"

# Ensure the shared lock file exists at mode 0600 BEFORE the `9>` redirect opens
# it — the redirect itself honors the process umask (root umask 027 → 0640), so
# without this the shell would create the lock 0640 while the Go side opens 0600
# (whichever creates it first wins). Forcing 0600 here gives exact cross-language
# parity (root-only; matches internal/installer/safety/session_whitelist.go).
_whitelist_session_ensure_lock() {
    local _swl_dir
    _swl_dir="$(dirname "$_NFTBAN_SESSION_WL_LOCK")"
    # parent exists (/run, or a test sandbox); -m without -p so the mode applies to this dir
    [[ -d "$_swl_dir" ]] || mkdir -m 0700 -- "$_swl_dir" 2>/dev/null || true
    [[ -e "$_NFTBAN_SESSION_WL_LOCK" ]] || ( umask 0177; : > "$_NFTBAN_SESSION_WL_LOCK" ) 2>/dev/null || true
    chmod 0600 "$_NFTBAN_SESSION_WL_LOCK" 2>/dev/null || true
}

# Internal helper: validate IP or CIDR. Returns 0 if valid, 1 otherwise.
# Uses basic bash regex; not as strict as Go's net.ParseIP but catches
# obvious garbage. Real validation happens at whitelist-load time.
_whitelist_session_validate_ip() {
    local v="$1"
    # IPv4: a.b.c.d optionally /N
    [[ "$v" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] && return 0
    # IPv6: very loose pattern (full validation is the loader's job)
    [[ "$v" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ && "$v" == *:* ]] && return 0
    return 1
}

# Internal helper: convert TTL like "30m" / "1h" / "1h30m" to seconds.
# Returns the integer count of seconds on stdout, or 1 on parse error.
_whitelist_session_ttl_seconds() {
    local ttl="$1"
    if [[ -z "$ttl" ]]; then
        echo "0"; return 1
    fi
    local total=0
    local rest="$ttl"
    while [[ -n "$rest" ]]; do
        if [[ "$rest" =~ ^([0-9]+)h(.*)$ ]]; then
            total=$(( total + ${BASH_REMATCH[1]} * 3600 ))
            rest="${BASH_REMATCH[2]}"
        elif [[ "$rest" =~ ^([0-9]+)m(.*)$ ]]; then
            total=$(( total + ${BASH_REMATCH[1]} * 60 ))
            rest="${BASH_REMATCH[2]}"
        elif [[ "$rest" =~ ^([0-9]+)s(.*)$ ]]; then
            total=$(( total + ${BASH_REMATCH[1]} ))
            rest="${BASH_REMATCH[2]}"
        elif [[ "$rest" =~ ^([0-9]+)$ ]]; then
            # bare integer = seconds
            total=$(( total + ${BASH_REMATCH[1]} ))
            rest=""
        else
            echo "0"; return 1
        fi
    done
    echo "$total"
    return 0
}

# Internal: ensure 00-session.conf has the canonical header on first write.
_whitelist_session_ensure_header() {
    [[ -f "$_NFTBAN_SESSION_WHITELIST_PATH" ]] && return 0
    mkdir -p "$(dirname "$_NFTBAN_SESSION_WHITELIST_PATH")"
    cat > "$_NFTBAN_SESSION_WHITELIST_PATH" <<'SESSION_HEADER_EOF'
# =============================================================================
# NFTBan Session Whitelist (managed by nftban; do not hand-edit)
# =============================================================================
#
# Time-bounded operator-session entries with inline EXPIRES_AT TTL.
# Expired entries are skipped at whitelist-load time. Use:
#   nftban firewall whitelist-session add <ip> --ttl 30m
#   nftban firewall whitelist-session list
#   nftban firewall whitelist-session remove <ip>
#   nftban firewall whitelist-session cleanup
#
# Permanent operator entries: 99-manual.conf  (NOT this file)
# Static host-interface entries: 00-system.conf  (NOT this file)
#
# =============================================================================

SESSION_HEADER_EOF
    chmod 0640 "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
    chown root:nftban "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
}

# v1.242: the one way 'nftban enable', maintenance and 'whitelist-system sync --protect-session' keep
# the administrator's address: a session line of 30 minutes, never a permanent one (owner 2026-12-13).
# Args: <reason> [--no-reload]. Prints one result line. Returns 0 = the address is in the whitelist
# files, 3 = the SSH address of this session is not known (nothing is written), 1/2 = the add failed.
_whitelist_session_protect_admin() {
    local reason="$1" ip d f line now left until rc=0
    shift
    # shellcheck source=/usr/lib/nftban/lib/ssh_admin_port_guard.sh
    declare -F nftban_ssh_active_admin_ip >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/ssh_admin_port_guard.sh" 2>/dev/null || true
    ip="$(nftban_ssh_active_admin_ip 2>/dev/null)" || ip=""
    if ! _whitelist_session_validate_ip "$ip" || [[ "$ip" == 127.* || "$ip" == ::1 ]]; then
        echo "  ℹ️  The SSH address of this session is not known, so no address was kept. To keep yours: nftban whitelist add --static <IP>"
        return 3
    fi
    d="${_NFTBAN_SESSION_WHITELIST_PATH%/*}"
    for f in "$d"/*.conf; do
        [[ -f "$f" ]] || continue
        while IFS= read -r line || [[ -n "$line" ]]; do
            local tok; IFS=$' \t' read -r tok _ <<< "${line%%#*}" || true; tok="${tok%/32}"; tok="${tok%/128}"
            [[ -n "$tok" && "${tok,,}" == "${ip,,}" ]] || continue
            if [[ "$line" != *EXPIRES_AT=* ]]; then
                echo "  ✅ Your SSH address $ip is already whitelisted without an end time (${f##*/})"
                return 0
            fi
            until="${line#*EXPIRES_AT=}"; until="${until%%[[:space:]]*}"
            now=$(date -u +%s); left=$(( $(date -u -d "$until" +%s 2>/dev/null || echo 0) - now ))
            if (( left > 1800 )); then
                echo "  ✅ Your SSH address $ip is already whitelisted until $until. To keep it: nftban whitelist add --static $ip"
                return 0
            fi
        done < "$f"
    done
    _whitelist_session_add "$ip" --ttl 30m --reason "$reason" "$@" >/dev/null || rc=$?
    if (( rc == 1 )); then
        echo "  ⚠️  Your SSH address $ip could not be stored. To keep it: nftban whitelist add --static $ip" >&2
        return 1
    fi
    until="$(awk -v ip="$ip" '$1 == ip { sub(/.*EXPIRES_AT=/, ""); print $1 }' "$_NFTBAN_SESSION_WHITELIST_PATH")"
    echo "  ✅ Your SSH address $ip is whitelisted for 30 minutes, until $until. To keep it: nftban whitelist add --static $ip"
    return "$rc"
}

_whitelist_session_add() {
    local ip=""
    local ttl=""
    local reason="operator-explicit"
    local _reload=1

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ttl)     ttl="$2"; shift 2 ;;
            --reason)  reason="$2"; shift 2 ;;
            --no-reload) _reload=0; shift ;;   # internal: the caller loads the firewall itself
            -h|--help) _whitelist_session_add_help; return 0 ;;
            -*)        echo "ERROR: Unknown flag: $1" >&2; return 1 ;;
            *)
                if [[ -z "$ip" ]]; then
                    ip="$1"; shift
                else
                    echo "ERROR: Unexpected argument: $1" >&2
                    return 1
                fi
                ;;
        esac
    done

    if [[ -z "$ip" || -z "$ttl" ]]; then
        echo "ERROR: <ip> and --ttl are required" >&2
        _whitelist_session_add_help
        return 1
    fi

    if ! _whitelist_session_validate_ip "$ip"; then
        echo "ERROR: Invalid IP or CIDR: $ip" >&2
        return 1
    fi
    # v1.241: also behind 'nftban whitelist add --ttl'
    if [[ "$ip" =~ /0+$ ]]; then
        echo "ERROR: refusing over-broad whitelist entry '$ip' — a /0 (whole-internet) whitelist would exempt every source from banning. Nothing was changed." >&2
        return 1
    fi

    local ttl_sec
    ttl_sec=$(_whitelist_session_ttl_seconds "$ttl") || {
        echo "ERROR: Invalid --ttl value: $ttl (use formats like 30m, 1h, 1h30m)" >&2
        return 1
    }
    if [[ "$ttl_sec" -le 0 ]]; then
        echo "ERROR: --ttl must be > 0" >&2
        return 1
    fi

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges to write $_NFTBAN_SESSION_WHITELIST_PATH" >&2
        return 1
    fi

    local expires_at
    expires_at=$(date -u -d "@$(( $(date -u +%s) + ttl_sec ))" '+%Y-%m-%dT%H:%M:%SZ')

    # §4.1: serialize the whole read-modify-write under the cross-process /
    # cross-language advisory lock shared with the Go installer (both flock(2)
    # $_NFTBAN_SESSION_WL_LOCK). ensure_header + awk-read + append + rename all
    # run while the lock is held.
    _whitelist_session_ensure_lock
    (
        flock 9 || { echo "ERROR: could not acquire session-whitelist lock" >&2; exit 1; }

        _whitelist_session_ensure_header

        # Remove any prior entry for the same IP (refresh semantics).
        local tmp
        tmp=$(mktemp "${_NFTBAN_SESSION_WHITELIST_PATH}.XXXXXX")
        # shellcheck disable=SC2016
        awk -v ip="$ip" '
            # Drop entry lines whose first token equals ip
            {
                t = $0
                # Strip leading whitespace
                gsub(/^[ \t]+/, "", t)
                # If line starts with # or is empty, keep as-is
                if (t == "" || substr(t, 1, 1) == "#") { print; next }
                # Take first whitespace-delimited token; strip trailing comment
                split(t, a, "#")
                n = split(a[1], b, /[ \t]+/)
                if (n >= 1 && b[1] == ip) next   # drop
                print
            }
        ' "$_NFTBAN_SESSION_WHITELIST_PATH" > "$tmp"

        # Append the new entry.
        printf '%s  # EXPIRES_AT=%s  REASON=%s  ADDED_BY=nftban-firewall-whitelist-session\n' \
            "$ip" "$expires_at" "$reason" >> "$tmp"

        # Atomic rename.
        mv "$tmp" "$_NFTBAN_SESSION_WHITELIST_PATH"
        chmod 0640 "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
        chown root:nftban "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
    ) 9>"$_NFTBAN_SESSION_WL_LOCK" || return 1

    echo "Added: $ip  (expires $expires_at, reason=$reason)"

    # Trigger reload so the daemon picks up the new entry immediately.
    # v1.235 audit K9-a: a refused reload (e.g. the forward-rule STOP) is SAID, never swallowed.
    if (( _reload )) && command -v nftban >/dev/null 2>&1; then
        local _rl_err
        if ! _rl_err=$(nftban firewall reload 2>&1 >/dev/null); then
            echo "  Stored, but NOT active now: the firewall reload was refused:" >&2
            printf '    %s\n' "${_rl_err:-(no reason given)}" >&2
            return 2
        fi
    fi
    return 0
}

_whitelist_session_add_help() {
    cat <<'HELP_EOF'
Usage: nftban firewall whitelist-session add <ip-or-cidr> --ttl <duration> [--reason <text>]

Add a time-bounded whitelist entry for the operator-session.

Required:
  <ip-or-cidr>           IPv4 or IPv6 address, optionally with CIDR suffix.
  --ttl <duration>       Time-to-live: 30m, 1h, 1h30m, 24h, 3600s, etc.

Optional:
  --reason <text>        Short description (default: "operator-explicit").

Examples:
  nftban firewall whitelist-session add 192.0.2.122 --ttl 30m
  nftban firewall whitelist-session add 192.168.1.0/24 --ttl 1h --reason "office VPN"
HELP_EOF
}

_whitelist_session_list() {
    if [[ ! -f "$_NFTBAN_SESSION_WHITELIST_PATH" ]]; then
        echo "(no session whitelist entries — file absent)"
        return 0
    fi
    if [[ ! -r "$_NFTBAN_SESSION_WHITELIST_PATH" ]]; then
        echo "UNKNOWN: $_NFTBAN_SESSION_WHITELIST_PATH cannot be read; run from a root shell." >&2
        return 2
    fi

    local now_unix
    now_unix=$(date -u +%s)

    local count=0
    printf '%-22s %-12s %-30s %s\n' "IP/CIDR" "TTL-LEFT" "REASON" "ADDED-BY"
    printf '%-22s %-12s %-30s %s\n' "----------------------" "------------" "------------------------------" "--------"

    local line
    while IFS= read -r line; do
        # Skip blank and comment lines (header)
        local trimmed="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$trimmed" ]] && continue
        [[ "$trimmed" =~ ^# ]] && continue

        # Extract IP token (first whitespace-delimited field before #)
        local before_hash="${line%%#*}"
        local ip
        # shellcheck disable=SC2086
        ip=$(echo $before_hash | awk '{print $1}')
        [[ -z "$ip" ]] && continue

        # Extract EXPIRES_AT, REASON, ADDED_BY from the comment portion
        local expires_at="" reason="-" added_by="-"
        if [[ "$line" == *EXPIRES_AT=* ]]; then
            expires_at=$(echo "$line" | grep -oE 'EXPIRES_AT=[^ ]+' | head -1 | cut -d= -f2)
        fi
        if [[ "$line" == *REASON=* ]]; then
            reason=$(echo "$line" | grep -oE 'REASON=[^ ]+' | head -1 | cut -d= -f2)
        fi
        if [[ "$line" == *ADDED_BY=* ]]; then
            added_by=$(echo "$line" | grep -oE 'ADDED_BY=[^ ]+' | head -1 | cut -d= -f2)
        fi

        if [[ -z "$expires_at" ]]; then
            continue
        fi

        # Compute TTL remaining
        local expires_unix
        expires_unix=$(date -u -d "$expires_at" +%s 2>/dev/null) || continue
        local ttl_left=$(( expires_unix - now_unix ))
        if [[ "$ttl_left" -le 0 ]]; then
            continue  # skip expired
        fi

        local ttl_pretty
        if [[ "$ttl_left" -ge 3600 ]]; then
            ttl_pretty="$(( ttl_left / 3600 ))h$(( (ttl_left % 3600) / 60 ))m"
        elif [[ "$ttl_left" -ge 60 ]]; then
            ttl_pretty="$(( ttl_left / 60 ))m$(( ttl_left % 60 ))s"
        else
            ttl_pretty="${ttl_left}s"
        fi

        printf '%-22s %-12s %-30s %s\n' "$ip" "$ttl_pretty" "$reason" "$added_by"
        count=$(( count + 1 ))
    done < "$_NFTBAN_SESSION_WHITELIST_PATH"

    echo ""
    echo "($count active session whitelist entries)"
}

_whitelist_session_remove() {
    local ip="${1:-}"
    if [[ -z "$ip" ]]; then
        echo "ERROR: <ip-or-cidr> is required" >&2
        echo "Usage: nftban firewall whitelist-session remove <ip-or-cidr>" >&2
        return 1
    fi

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges to write $_NFTBAN_SESSION_WHITELIST_PATH" >&2
        return 1
    fi

    if [[ ! -f "$_NFTBAN_SESSION_WHITELIST_PATH" ]]; then
        echo "(no session whitelist file — nothing to remove)"
        return 0
    fi

    # §4.1: serialize the read-modify-write under the shared cross-process /
    # cross-language advisory lock (same path the Go installer flock(2)s).
    _whitelist_session_ensure_lock
    (
        flock 9 || { echo "ERROR: could not acquire session-whitelist lock" >&2; exit 1; }
        grep -qE "^[[:space:]]*${ip//./\\.}([[:space:]#]|$)" "$_NFTBAN_SESSION_WHITELIST_PATH" || { echo "(nothing removed: $ip is not in $_NFTBAN_SESSION_WHITELIST_PATH)"; exit 0; }

    local tmp
    tmp=$(mktemp "${_NFTBAN_SESSION_WHITELIST_PATH}.XXXXXX")
    local removed=0
    # SC2016: single-quoted awk script (intentional — awk variable references,
    # not bash expansion). SC2327/SC2328: the awk capture is dead-code by design
    # — stdout goes to "$tmp" via `> "$tmp"`, stderr is process-substituted
    # through `tail -1`, and the outer command-substitution captures the empty
    # stdout. The real "removed" count is computed via the IP-presence re-check
    # below (see "Re-count removed by diffing against the original" block).
    # Kept as-is to avoid behavior churn in v1.124.1 hotfix; the cleaner
    # refactor (drop the dead capture and the END block) is deferred to V125+.
    # shellcheck disable=SC2016,SC2327,SC2328
    removed=$(awk -v ip="$ip" '
        {
            t = $0
            gsub(/^[ \t]+/, "", t)
            if (t == "" || substr(t, 1, 1) == "#") { print; next }
            split(t, a, "#")
            n = split(a[1], b, /[ \t]+/)
            if (n >= 1 && b[1] == ip) { count++; next }
            print
        }
        END { print count > "/dev/stderr" }
    ' "$_NFTBAN_SESSION_WHITELIST_PATH" 2> >(tail -1) > "$tmp")

    if [[ ! -s "$tmp" ]]; then
        # awk produced no output (file was effectively empty)
        : > "$tmp"
    fi

    mv "$tmp" "$_NFTBAN_SESSION_WHITELIST_PATH"
    chmod 0640 "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
    chown root:nftban "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true

    # Re-count removed by diffing against the original (simpler & reliable)
    # We approximate count by re-checking presence of the IP.
    if grep -qE "^[[:space:]]*${ip//./\\.}[[:space:]]" "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null; then
        echo "(no entries removed — $ip not found)"
    else
        echo "Removed: $ip"
    fi
    ) 9>"$_NFTBAN_SESSION_WL_LOCK" || return 1

    # v1.235 audit K9-a: a refused reload is SAID, never swallowed.
    if command -v nftban >/dev/null 2>&1; then
        local _rl_err
        if ! _rl_err=$(nftban firewall reload 2>&1 >/dev/null); then
            echo "  Removed from the store, but the live entry may REMAIN until a reload succeeds: the firewall reload was refused:" >&2
            printf '    %s\n' "${_rl_err:-(no reason given)}" >&2
            return 2
        fi
    fi
    return 0
}

_whitelist_session_cleanup() {
    if [[ ! -f "$_NFTBAN_SESSION_WHITELIST_PATH" ]]; then
        echo "(no session whitelist file — nothing to clean up)"
        return 0
    fi

    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges to write $_NFTBAN_SESSION_WHITELIST_PATH" >&2
        return 1
    fi

    # §4.1: serialize the read-modify-write under the shared cross-process /
    # cross-language advisory lock (same path the Go installer flock(2)s). The
    # subshell prints the removed-count on stdout so the caller acts on it AFTER
    # the lock is released (the reload runs unlocked).
    _whitelist_session_ensure_lock
    local removed
    removed=$(
        # v1.226.0 (PR-E1): open the lock fd INSIDE this command substitution. A
        # `) 9>LOCK` redirect on the enclosing `removed=$(...)` ASSIGNMENT is applied
        # to the assignment's environment, not to this substitution subshell — so
        # `flock 9` here ran with fd 9 unopened ("Bad file descriptor") and cleanup
        # could never acquire the lock (broken since v1.173/#822: expired session
        # entries were never pruned). Opening fd 9 with `exec` in the same shell
        # execution context that flocks and closes it (on subshell exit) fixes it,
        # matching the plain-subshell `( ... ) 9>LOCK` form used by add/remove.
        exec 9>"$_NFTBAN_SESSION_WL_LOCK" || { echo "ERROR: could not open session-whitelist lock" >&2; exit 1; }
        flock 9 || { echo "ERROR: could not acquire session-whitelist lock" >&2; exit 1; }

        local now_unix
        now_unix=$(date -u +%s)
        local tmp
        tmp=$(mktemp "${_NFTBAN_SESSION_WHITELIST_PATH}.XXXXXX")

        local _rm=0
        local line
        while IFS= read -r line; do
            local trimmed="${line#"${line%%[![:space:]]*}"}"
            if [[ -z "$trimmed" || "${trimmed:0:1}" == "#" ]]; then
                printf '%s\n' "$line" >> "$tmp"
                continue
            fi

            # Entry line — check EXPIRES_AT
            if [[ "$line" == *EXPIRES_AT=* ]]; then
                local expires_at
                expires_at=$(echo "$line" | grep -oE 'EXPIRES_AT=[^ ]+' | head -1 | cut -d= -f2)
                local expires_unix
                expires_unix=$(date -u -d "$expires_at" +%s 2>/dev/null)
                if [[ -z "$expires_unix" ]]; then
                    # Unparseable — drop conservatively
                    _rm=$(( _rm + 1 ))
                    continue
                fi
                if [[ "$expires_unix" -le "$now_unix" ]]; then
                    # Expired — drop
                    _rm=$(( _rm + 1 ))
                    continue
                fi
            fi
            # No EXPIRES_AT marker OR not expired — keep
            printf '%s\n' "$line" >> "$tmp"
        done < "$_NFTBAN_SESSION_WHITELIST_PATH"

        mv "$tmp" "$_NFTBAN_SESSION_WHITELIST_PATH"
        chmod 0640 "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
        chown root:nftban "$_NFTBAN_SESSION_WHITELIST_PATH" 2>/dev/null || true
        echo "$_rm"
    ) || return 1
    removed=${removed//[^0-9]/}; removed=${removed:-0}

    if [[ "$removed" -gt 0 ]]; then
        echo "Removed $removed expired entries"
        # v1.235 audit K9-a: a refused reload is SAID, never swallowed.
        if command -v nftban >/dev/null 2>&1; then
            local _rl_err
            if ! _rl_err=$(nftban firewall reload 2>&1 >/dev/null); then
                echo "  Expired entries removed from the store, but they may stay live until a reload succeeds: the firewall reload was refused:" >&2
                printf '    %s\n' "${_rl_err:-(no reason given)}" >&2
                return 2
            fi
        fi
    else
        echo "(no expired entries — nothing to remove)"
    fi
    return 0
}

# =============================================================================
# SUBCOMMAND: TAKEOVER (v1.117 — registry-backed discoverability)
# =============================================================================
# Forwards to the installer's panel-auto-takeover flow. The mechanism is
# unchanged from PR-22B; this is a discoverability surface only. The actual
# disarm logic lives in cmd/nftban-installer + internal/installer/switchop.
firewall_takeover() {
    local panel_auto=false
    local dry_run=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --panel-auto-takeover) panel_auto=true; shift ;;
            --dry-run|-n) dry_run=true; shift ;;
            -h|--help|help)
                cat <<'HELP_EOF'
Usage: nftban firewall takeover [--panel-auto-takeover] [--dry-run]

Disarm conflicting external firewalls (CSF/iptables/firewalld) so nftban
can become the sole authority on this host. There is no automatic undo.

Options:
  --panel-auto-takeover   Allow detected control-panel presence
                          (cPanel/Plesk/DirectAdmin) to auto-approve
                          takeover. Default OFF (PR-22B gate).
                          This is a PERMISSION flag — it permits
                          panel-aware conflict handling.
                          The flag does NOT itself authorize takeover.
                          The wrapper supplies the real takeover
                          authorization (--takeover) internally when
                          this flag is set on a real (non-dry-run) call.
  --dry-run, -n           Preview the takeover wrapper path only. Uses
                          an upgrade-mode preview because the installer
                          does not implement an honest install-mode
                          dry-run orchestrator (v1.100 PR-22B scope).
                          --dry-run does NOT perform conflict disarm or
                          authority transition, and is NOT an exact
                          simulation of the install-mode takeover phases.

What this wrapper does for a real (non-dry-run) call:
  nftban firewall takeover --panel-auto-takeover  ← supported takeover
  is the public CLI for source-install or RPM hosts where install_state
  AUTHORITY=AMBIGUOUS or CONFLICTS!=(empty). The wrapper invokes the
  installer with takeover authorization to disarm detected panel /
  external-firewall conflicts so nftban becomes the sole authority.

Underlying invocation (v1.124+):
  Real:    nftban-installer --mode=install --takeover --force [--panel-auto-takeover]
  Dry-run: nftban-installer --mode=upgrade --dry-run [--panel-auto-takeover]

Why two modes:
  --takeover is the authorizer (cmd/nftban-installer/main.go:104-106;
  sets NFTBAN_TAKEOVER=1; reaches switchop.DisableConflicts via the
  authority classifier's takeover branch at phases.go:259).
  --panel-auto-takeover (flags.go:127-128) only opts panel presence
  into auto-approval; it does NOT itself initiate the takeover branch.
  Both flags are passed on real runs.

What disarm does:
  - Backup first: rules, configuration and unit states, in
    /var/lib/nftban/backup/conflicts_fix_<UTC>_takeover/
  - Service stopped, disabled and masked
  - CSF: csf and lfd renamed to <name>.disabled, their cron jobs removed;
    /etc/csf is kept. Stopping CSF can also remove other iptables rules.

To undo it by hand:
  Read the RESTORE file in that backup directory. It holds the commands that
  put the rules, the configuration and the services back. For CSF also rename
  /usr/sbin/csf.disabled and lfd.disabled back.
  'nftban firewall restore csf' does not do this: it refuses.

Env mirror:
  NFTBAN_PANEL_AUTO_TAKEOVER=1   useful for cloud-init / Ansible /
                                 package %post hooks.

Requires a root shell (membership of the nftban group is not enough).
HELP_EOF
                return 0
                ;;
            *)
                echo "ERROR: Unknown takeover argument: $1" >&2
                echo "Try 'nftban firewall takeover --help' for more information." >&2
                return 2
                ;;
        esac
    done

    if [[ "$panel_auto" == "false" && "$dry_run" == "false" ]]; then
        echo "ERROR: nftban firewall takeover requires --panel-auto-takeover or --dry-run." >&2
        echo "  --panel-auto-takeover : opt into auto-approve on detected panel hosts (PR-22B gate)" >&2
        echo "  --dry-run             : preview without changes" >&2
        echo "Reference: nftban firewall takeover --help" >&2
        return 2
    fi

    if [[ $EUID -ne 0 && "$dry_run" == "false" ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (nftban firewall takeover changes the kernel firewall: run it from a root shell; membership of the nftban group is not enough)." >&2
        return 1
    fi

    local installer="${NFTBAN_INSTALLER_BIN:-/usr/lib/nftban/bin/nftban-installer}"
    if [[ ! -x "$installer" ]]; then
        echo "ERROR: nftban-installer not found at $installer" >&2
        echo "       Set NFTBAN_INSTALLER_BIN to override path." >&2
        return 1
    fi

    # v1.124 fix (BUG-C / V124_TAKEOVER_CLI_GUIDANCE_AND_WRAPPER_FIX):
    # Real takeover requires --mode=install --takeover. The --panel-auto-takeover
    # flag is a permission (cmd/nftban-installer/flags.go:127-128), not an
    # authorizer; the authorizer is --takeover which sets NFTBAN_TAKEOVER=1
    # (main.go:104-106) and reaches the authority classifier's takeover branch
    # (phases.go:259 → switchop.DisableConflicts).
    # --force is needed because hosts arriving here typically have
    # install_state INSTALL_STATE=COMMITTED (terminal).
    # --mode=install --dry-run is explicitly rejected by the installer
    # ("an honest install dry-run orchestrator is out of scope for v1.100
    # PR-22B"), so --dry-run preview falls back to --mode=upgrade --dry-run
    # which exercises the same preflight/plan code path.
    # dns2 migration evidence:
    # AUDIT_190_LIFECYCLE/DNS2_MIGRATION_EXECUTED_CLOSURE.md §4.4.
    local args
    if [[ "$dry_run" == "true" ]]; then
        args=(--mode=upgrade --dry-run)
    else
        args=(--mode=install --takeover --force)
    fi
    [[ "$panel_auto" == "true" ]] && args+=(--panel-auto-takeover)

    echo "Invoking installer: $installer ${args[*]}"
    exec "$installer" "${args[@]}"
}

# =============================================================================
# SUBCOMMAND: STATUS (v1.38.0 — BUG-001 fix)
# =============================================================================

firewall_status() {
    # Quick situational awareness: tables, sets, services, conflicts
    # Usage: nftban firewall status [--json]

    local json_mode=false
    for arg in "$@"; do
        [[ "$arg" == "--json" ]] && json_mode=true || true
    done

    # --- 1. Tables ---
    local ipv4_table="${NFTBAN_TABLE_IPV4:-ip nftban}"
    local ipv6_table="${NFTBAN_TABLE_IPV6:-ip6 nftban}"
    local v4_ok=false v6_ok=false

    nft list table $ipv4_table &>/dev/null 2>&1 && v4_ok=true
    nft list table $ipv6_table &>/dev/null 2>&1 && v6_ok=true

    if [[ "$json_mode" == "true" ]]; then
        # Collect stats for JSON
        local v4_sets=0 v6_sets=0 v4_chains=0 v6_chains=0 v4_elements=0 v6_elements=0
        # v1.87.2: Use `nft list table` — plural `list sets/chains` with table filter
        # is broken on nftables v1.0.x-v1.1.x.
        if [[ "$v4_ok" == "true" ]]; then
            local _v4_dump
            _v4_dump=$(nft list table $ipv4_table 2>/dev/null || true)
            v4_sets=$(echo "$_v4_dump" | grep -c "set " || true)
            v4_sets=${v4_sets:-0}
            v4_chains=$(echo "$_v4_dump" | grep -c "chain " || true)
            v4_chains=${v4_chains:-0}
            v4_elements=$(echo "$_v4_dump" | grep -oP 'elements\s*=\s*\K\d+' | paste -sd+ | bc 2>/dev/null || echo 0)
        fi
        if [[ "$v6_ok" == "true" ]]; then
            local _v6_dump
            _v6_dump=$(nft list table $ipv6_table 2>/dev/null || true)
            v6_sets=$(echo "$_v6_dump" | grep -c "set " || true)
            v6_sets=${v6_sets:-0}
            v6_chains=$(echo "$_v6_dump" | grep -c "chain " || true)
            v6_chains=${v6_chains:-0}
            v6_elements=$(echo "$_v6_dump" | grep -oP 'elements\s*=\s*\K\d+' | paste -sd+ | bc 2>/dev/null || echo 0)
        fi

        local daemon_active=false
        systemctl is-active nftband &>/dev/null 2>&1 && daemon_active=true

        cat <<ENDJSON
{
  "tables": {"ipv4": $v4_ok, "ipv6": $v6_ok},
  "sets": {"ipv4": $v4_sets, "ipv6": $v6_sets},
  "chains": {"ipv4": $v4_chains, "ipv6": $v6_chains},
  "elements": {"ipv4": ${v4_elements:-0}, "ipv6": ${v6_elements:-0}},
  "daemon": $daemon_active
}
ENDJSON
        return 0
    fi

    # --- Text output ---
    echo "Firewall Status"
    echo "==============="
    echo ""

    # Tables
    echo "Tables:"
    if [[ "$v4_ok" == "true" ]]; then
        echo "  IPv4 ($ipv4_table): ACTIVE"
    else
        echo "  IPv4 ($ipv4_table): MISSING"
    fi
    if [[ "$v6_ok" == "true" ]]; then
        echo "  IPv6 ($ipv6_table): ACTIVE"
    else
        echo "  IPv6 ($ipv6_table): MISSING"
    fi

    # Sets summary
    echo ""
    echo "Sets:"
    if [[ "$v4_ok" == "true" ]]; then
        local set_count
        set_count=$(nft list table $ipv4_table 2>/dev/null | grep -c "set " || true)
        set_count=${set_count:-0}
        echo "  IPv4: ${set_count} sets"
    fi
    if [[ "$v6_ok" == "true" ]]; then
        local set_count6
        set_count6=$(nft list table $ipv6_table 2>/dev/null | grep -c "set " || true)
        set_count6=${set_count6:-0}
        echo "  IPv6: ${set_count6} sets"
    fi

    # Services
    echo ""
    echo "Services:"
    local services=("nftband" "nftban-maintenance.timer" "nftban-health.timer" "nftban-watchdog.timer")
    for svc in "${services[@]}"; do
        local state
        state=$(systemctl is-active "$svc" 2>/dev/null || echo "inactive")
        printf "  %-30s %s\n" "$svc" "$state"
    done

    # Conflicts
    echo ""
    echo "Firewall Conflicts:"
    local has_conflict=false
    for fw in fail2ban firewalld ufw csf lfd; do
        if systemctl is-active "${fw}.service" &>/dev/null 2>&1 || systemctl is-active "${fw}d.service" &>/dev/null 2>&1; then
            echo "  WARNING: $fw is ACTIVE (conflicts with NFTBan)"
            has_conflict=true
        fi
    done
    [[ "$has_conflict" == "false" ]] && echo "  None detected"

    echo ""
    echo "For details: nftban firewall validate --strict"
    echo "For stats:   nftban firewall stats"

    return 0
}

# =============================================================================
# SUBCOMMAND: VALIDATE
# =============================================================================

# Exit codes for strict mode (Single Firewall Authority)
readonly VALIDATE_OK=0
readonly VALIDATE_STRUCTURE_ERROR=1
readonly VALIDATE_POLICYKIT_MISSING=10
readonly VALIDATE_FIREWALL_CONFLICT=20
readonly VALIDATE_NFT_COLLISION=30
readonly VALIDATE_ENV_ERROR=40
# A verification that could not be PERFORMED is not a verification that PASSED,
# and it is not the same finding as a collision that was observed. Callers that
# gate on "no collision" must be able to tell "looked, found none" apart from
# "could not look" — collapsing them is how an unreadable ruleset came to be
# reported as a clean one.
readonly VALIDATE_NFT_COLLISION_UNKNOWN=31

firewall_validate() {
    # Validate nftables structure against NFTBan specification
    # Args: [--strict] [--json] [--quiet]
    #
    # --strict: Enforce Single Firewall Authority
    #   - policykit-1 MANDATORY on Debian/Ubuntu
    #   - No competing firewalls (fail2ban, ufw, firewalld, csf)
    #   - No non-NFTBan active input hooks

    local output_json=false
    local strict_mode=false
    local quiet_mode=false
    # v1.167 PR-2 (D) UX-INFO: by default the human-readable validate output
    # drops INFO-severity findings (mirrors the `nftban health` text filter at
    # cmd_health.sh:~581-605) so an idle host does not surface alarming-but-
    # useless "[INFO]" lines. Opt back in with --verbose or NFTBAN_VALIDATE_VERBOSE=1.
    # JSON output (--json) is unaffected: consumers always see the full findings
    # array straight from the validator. SHELL-SIDE filter only — no Go change.
    local verbose_mode=false
    [[ "${NFTBAN_VALIDATE_VERBOSE:-0}" == "1" ]] && verbose_mode=true

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json)
                output_json=true
                shift
                ;;
            --strict|-s)
                strict_mode=true
                shift
                ;;
            --quiet|-q)
                quiet_mode=true
                shift
                ;;
            --verbose|-v)
                verbose_mode=true
                shift
                ;;
            -h|--help)
                show_validate_help
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                echo "Try 'nftban firewall validate --help' for more information." >&2
                return 1
                ;;
        esac
    done

    # v1.84 A2-2: Go validator is the sole structural authority.
    # Shell validate_structure removed — no dual-authority path.
    local _go_validator="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"
    if [[ ! -x "$_go_validator" ]]; then
        [[ "$quiet_mode" != "true" ]] && echo "ERROR: Go validator not found at $_go_validator" >&2
        return $VALIDATE_ENV_ERROR
    fi

    # V130 PR-A Option C closure for D6.A: when running as a non-root operator,
    # route the validator through the polkit-authorized
    # nftban-firewall-validate.service (oneshot, root+CAP_NET_ADMIN). The
    # nftban-group members get authorized via the allowedUnits[] whitelist in
    # 10-nftban-systemd.rules. This preserves the v1.0.19 "no pkexec / no nft
    # polkit" boundary while making `nftban firewall validate` JustWork without
    # sudo. If the unit is missing (e.g. partially-upgraded host pre-v1.130),
    # fall through to direct invocation (which will surface the permission
    # error with the v1.129 PR-C D6.B polkit-aware Remediation).
    #
    # v1.237: the routing lives in lib/nftban_service_control.sh nftban_validator_json_routed (moved
    # there unchanged), the single authority shared with `nftban status`
    # (BUG-STATUS-BRIEF-NONROOT-OPERATOR-REPORTS-DOWN-WHILE-PROTECTED).
    # Helper: emit validator JSON to stdout, set _validator_exit to the validator's exit code.
    _invoke_validator_json() {
        _validator_exit=0
        nftban_validator_json_routed
        _validator_exit=$?
        return $_validator_exit
    }

    local validation_result=$VALIDATE_OK
    local _validator_exit=0
    local go_exit=0

    if [[ "$quiet_mode" == "true" ]]; then
        _invoke_validator_json >/dev/null
        go_exit=$_validator_exit
    elif [[ "$output_json" == "true" ]]; then
        _invoke_validator_json
        go_exit=$_validator_exit
    else
        # Human-readable: render validator JSON as text
        local _val_json
        # v1.241: the exit code comes from the substitution. _validator_exit is set in its subshell
        # and is lost here, so the text form returned 0 for a firewall that is DOWN.
        _val_json=$(_invoke_validator_json) || go_exit=$?
        if [[ -n "$_val_json" ]] && command -v jq >/dev/null 2>&1; then
            local _val_status
            _val_status=$(echo "$_val_json" | jq -r '.status' 2>/dev/null)
            echo "Validator Status: $(echo "$_val_status" | tr '[:lower:]' '[:upper:]')"
            # v1.167 PR-2 (D): shell-side INFO filter (mirrors cmd_health.sh).
            # Default drops info-severity findings; --verbose / NFTBAN_VALIDATE_VERBOSE=1
            # shows them. Count hidden INFO so the operator knows they exist.
            if [[ "$verbose_mode" == "true" ]]; then
                echo "$_val_json" | jq -r '.findings[] | "  [\(.severity | ascii_upcase)] \(.code): \(.message)"' 2>/dev/null || true
            else
                echo "$_val_json" | jq -r '.findings[] | select((.severity | ascii_downcase) != "info") | "  [\(.severity | ascii_upcase)] \(.code): \(.message)"' 2>/dev/null || true
                local _info_hidden
                _info_hidden=$(echo "$_val_json" | jq '[.findings[] | select((.severity | ascii_downcase) == "info")] | length' 2>/dev/null || echo 0)
                if [[ "${_info_hidden:-0}" -gt 0 ]]; then
                    echo "  (${_info_hidden} INFO finding(s) hidden — use --verbose to show)"
                fi
            fi
        elif [[ -n "$_val_json" ]]; then
            echo "$_val_json"
        fi
    fi

    if [[ $go_exit -ne 0 ]]; then
        validation_result=$VALIDATE_STRUCTURE_ERROR
    fi

    # If strict mode, run additional checks
    if [[ "$strict_mode" == "true" ]]; then
        local strict_exit=$VALIDATE_OK
        # V129 PR-C D8: tell strict mode whether the structural validator passed
        # so its footer label matches the exit code we'll return.
        local _struct_ok="true"
        [[ $validation_result -ne $VALIDATE_OK ]] && _struct_ok="false"
        if [[ "$quiet_mode" == "true" ]]; then
            _firewall_validate_strict "$output_json" "$_struct_ok" >/dev/null 2>&1 || strict_exit=$?
        else
            _firewall_validate_strict "$output_json" "$_struct_ok" || strict_exit=$?
        fi

        # Return the more severe exit code
        if [[ $strict_exit -ne $VALIDATE_OK ]]; then
            return $strict_exit
        fi
    fi

    return $validation_result
}

# =============================================================================
# STRICT MODE VALIDATION (Single Firewall Authority)
# =============================================================================

_firewall_validate_strict() {
    # Enforce Single Firewall Authority
    # Returns: 0=OK, 10=policykit, 20=conflict, 30=collision, 40=env
    # V129 PR-C D8: 2nd arg `structural_ok` ("true"/"false") tells strict mode
    # whether the structural validator passed. When false, the strict-mode
    # footer MUST NOT say PASSED — the operator must see a UX-consistent
    # report that matches the nonzero exit code from the caller.
    local json_mode="${1:-false}"
    local structural_ok="${2:-true}"

    [[ "$json_mode" == "false" ]] && echo ""
    [[ "$json_mode" == "false" ]] && echo "STRICT MODE: Single Firewall Authority Check"
    [[ "$json_mode" == "false" ]] && echo "=============================================="

    # Check 1: policykit-1 on Debian/Ubuntu
    if ! _check_policykit "$json_mode"; then
        return $VALIDATE_POLICYKIT_MISSING
    fi

    # Check 2: Firewall authority conflicts
    if ! _check_firewall_conflicts "$json_mode"; then
        return $VALIDATE_FIREWALL_CONFLICT
    fi

    # Check 3: NFTables hook collisions (non-NFTBan active input hooks)
    _check_nft_collisions "$json_mode"
    case $? in
        0) : ;;
        2) return $VALIDATE_NFT_COLLISION_UNKNOWN ;;
        *) return $VALIDATE_NFT_COLLISION ;;
    esac

    [[ "$json_mode" == "false" ]] && echo ""
    if [[ "$structural_ok" == "true" ]]; then
        [[ "$json_mode" == "false" ]] && echo "STRICT PREFLIGHT: PASSED"
        [[ "$json_mode" == "false" ]] && echo "NFTBan is sole firewall authority - enforce mode OK"
    else
        # V129 PR-C D8: structural validator did NOT pass. Strict-mode conflict
        # checks all passed, but we can NOT say PASSED because the caller will
        # return a nonzero rc reflecting the structural failure. Operator must
        # see a label that matches the exit code.
        [[ "$json_mode" == "false" ]] && echo "STRICT PREFLIGHT: NOT VERIFIED (see Validator Status above)"
        [[ "$json_mode" == "false" ]] && echo "Conflict checks passed, but the structural validator could not confirm ruleset truth."
    fi

    return $VALIDATE_OK
}

_check_policykit() {
    # Check policykit-1 on Debian/Ubuntu (MANDATORY)
    local json_mode="${1:-false}"

    # Detect distro
    local distro_id=""
    local distro_like=""
    if [[ -r /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release || true
        distro_id="${ID:-}"
        distro_like="${ID_LIKE:-}"
    fi

    # Only check on Debian/Ubuntu family
    local is_debian_ubuntu=false
    case "$distro_id" in
        debian|ubuntu) is_debian_ubuntu=true ;;
    esac
    [[ "$distro_like" == *debian* ]] && is_debian_ubuntu=true
    [[ "$distro_like" == *ubuntu* ]] && is_debian_ubuntu=true

    if [[ "$is_debian_ubuntu" == "false" ]]; then
        [[ "$json_mode" == "false" ]] && echo "[OK] policykit-1: Not required (non-Debian/Ubuntu)"
        return 0
    fi

    # Check polkit package (Debian 13+ renamed policykit-1 to polkitd)
    if command -v dpkg-query &>/dev/null; then
        if dpkg-query -W -f='${Status}\n' policykit-1 2>/dev/null | grep -q "install ok installed" || \
           dpkg-query -W -f='${Status}\n' polkitd 2>/dev/null | grep -q "install ok installed"; then
            [[ "$json_mode" == "false" ]] && echo "[OK] polkit: Installed"
            return 0
        else
            [[ "$json_mode" == "false" ]] && echo "[FAIL] polkit: MISSING (required on Debian/Ubuntu)"
            [[ "$json_mode" == "false" ]] && echo "       Fix: apt-get install -y polkitd  (or policykit-1 on older releases)"
            return 1
        fi
    else
        [[ "$json_mode" == "false" ]] && echo "[WARN] polkit: Cannot verify (dpkg-query missing)"
        return 1
    fi
}

_check_firewall_conflicts() {
    # Check for competing firewall authorities
    local json_mode="${1:-false}"

    # Load firewall conflicts library
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_firewall_conflicts.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_firewall_conflicts.sh" || return 1
    else
        [[ "$json_mode" == "false" ]] && echo "[WARN] Cannot load conflict detection library"
        return 0  # Don't fail if library missing
    fi

    # Run all conflict detection
    nftban_detect_all_conflicts
    local severity=$?

    # CRITICAL (3) = hard fail, WARNING (2) = fail in strict mode
    # v1.150 (16.2): the conflicts library now always declares CONFLICT_*
    # above its load-guard, but reference them with defaults here so a
    # missing/partly-loaded library can never abort under `set -u`.
    if [[ $severity -ge ${CONFLICT_WARNING:-2} ]]; then
        [[ "$json_mode" == "false" ]] && echo "[FAIL] Firewall authority conflict detected"
        for conflict in "${NFTBAN_FIREWALL_CONFLICTS[@]}"; do
            [[ "$json_mode" == "false" ]] && echo "       $conflict" || true
        done
        [[ "$json_mode" == "false" ]] && echo ""
        [[ "$json_mode" == "false" ]] && echo "       Remediation:"
        for fix in "${NFTBAN_FIREWALL_FIXES[@]}"; do
            [[ "$json_mode" == "false" ]] && echo "       $fix" || true
        done
        return 1
    elif [[ $severity -eq ${CONFLICT_INFO:-1} ]]; then
        [[ "$json_mode" == "false" ]] && echo "[OK] Firewall conflicts: Minor (non-blocking)"
        return 0
    else
        [[ "$json_mode" == "false" ]] && echo "[OK] Firewall conflicts: None detected"
        return 0
    fi
}

# =============================================================================
# DERIVED-STATE RECONCILE AUTHORITIES (v1.228.8 PR2 Step 0)
# =============================================================================
# A rebuild renders the ruleset from `delete table` upward, so every derived
# set element — feed CIDRs, GeoBan country ranges — is wiped and must be
# restored from its DURABLE authority on disk. These two functions are the
# only place the rebuild/reset lanes may express that restore.
#
# INVARIANT: the rebuild does NOT invent module verbs. Each function calls the
# module's own canonical restore entrypoint, and each RETURNS ITS RESULT so a
# caller can tell a restore that happened from one that did not.
#
# WHAT WAS WRONG (both measured 2026-08-08):
#   GeoBan   the lanes called `nftban geoban sync`. `sync` is not in the geoban
#            dispatch (ban|unban|whitelist|unwhitelist|list|update|status|
#            refresh), so it hit the unknown-command branch and its non-zero
#            exit was swallowed by `2>/dev/null || true`. A convergence step
#            wired to a nonexistent interface, silently doing nothing.
#   Feeds    the lanes called `nftban-core feeds sync`, which short-circuits on
#            an unchanged feeds-config mtime and prints "config unchanged, no
#            sync needed" while returning SUCCESS. After a rebuild the config
#            has not changed — so it reported success and restored nothing.
#            `feeds load` is the restore-from-disk path (no re-download).

_nftban_dsr_load() {
    declare -f nftban_dsr_reconcile_one >/dev/null 2>&1 && return 0
    local _l="${NFTBAN_LIB_DIR}/lib/derived_state_reconcile.sh"
    # shellcheck source=/dev/null
    [[ -r "$_l" ]] && source "$_l" 2>/dev/null || return 1
    declare -f nftban_dsr_reconcile_one >/dev/null 2>&1
}

# The rebuild lane knows only a producer NAME. Discovery, planning, plan
# validation, the stale-plan check, the restore call and the kernel-side
# verification all live behind the reconciler, so this lane cannot drift into
# knowing how feeds or GeoBan store their state.

# =============================================================================
# _fw_recover_producer <producer> <indent> — ONE reporting contract for every
# dataset-recovery call site (threat feeds, GeoBan).
# =============================================================================
# Three call sites re-applied these producers and disagreed about the result.
# Two of them ran `nftban_feeds_sync_to_nftables 2>/dev/null || true` followed by
# `_nftban_reconcile_geoban || true`: stderr discarded, status discarded, and NO
# outcome printed at all — the operator saw "Re-syncing threat feeds..." and then
# silence, which reads as success. The third reported honestly but collapsed
# FAILED and UNAVAILABLE into one message.
#
# ⛔ NO AFFIRMATIVE WORDING WITHOUT PROOF. Only SYNCED — an effective intent
#    proven present in live kernel state by the producer-attributable oracle —
#    licenses a success message. UNKNOWN and FAILED must read as such.
# ⛔ DISABLED IS NOT EMPTY. "The operator turned this off" and "this produced no
#    data" are different facts. Both may legitimately require no work, but they
#    must not be reported as the same thing, and neither is SYNCED.
#
# Rebuild policy for .12: recovery outcomes are REPORTED, and only a genuine
# apply failure marks the run degraded. Feed/GeoBan recovery does not abort a
# rebuild that has already published a valid ruleset — but it may never claim a
# restoration it cannot prove.
# =============================================================================
_fw_recover_producer() {
    local producer="$1" ind="${2:-    }" state rc reason=""

    # Enablement is asked FIRST and separately, so "turned off" never masquerades
    # as "nothing to restore" and never reaches the apply path at all.
    if declare -f nftban_module_effective_enabled >/dev/null 2>&1; then
        if ! nftban_module_effective_enabled "$producer" >/dev/null 2>&1; then
            echo "${ind}${producer}: DISABLED (operator configuration; no synchronization required)"
            return 0
        fi
    else
        echo "${ind}${producer}: UNAVAILABLE — enablement authority unreachable; recovery NOT attempted" >&2
        return 0
    fi

    if ! declare -f nftban_dsr_reconcile_one >/dev/null 2>&1; then
        echo "${ind}${producer}: UNAVAILABLE — reconciler unreachable; state NOT verified" >&2
        return 0
    fi

    # ⛔ TWO TRAPS, BOTH MEASURED ON lab4 2026-08-31.
    #
    # 1. `state=$(cmd); rc=$?` ABORTS under the `set -Eeuo pipefail` that
    #    nftban_dataset_cidr.sh imposes on everything that sources it: a failing
    #    reconcile kills the caller before rc is ever read, so FAILED and
    #    UNAVAILABLE produced NO OUTPUT AT ALL — the worst possible outcome for a
    #    reporting function. The `if !` form is exempt from set -e.
    # 2. The producers log to STDOUT ("[INFO] FEEDS: Syncing feeds..."), so the
    #    captured text is verdict PLUS noise. Parsing it loosely reported a
    #    correct RECONCILED as an unrecognised state. Extract only a token from
    #    the frozen vocabulary, and take the LAST one — the verdict is emitted
    #    after any producer chatter.
    local raw=""
    rc=0
    if ! raw="$(nftban_dsr_reconcile_one "$producer" 2>/dev/null)"; then rc=1; fi
    state="$(printf '%s\n' "$raw" | grep -oE '^(RECONCILED|PARTIAL|FAILED|EMPTY|UNKNOWN)$' | tail -n1)"

    case "$state" in
        RECONCILED)
            echo "${ind}${producer}: SYNCED (intended coverage verified present in the kernel)" ;;
        PARTIAL)
            echo "${ind}${producer}: PARTIAL — some intended coverage present, less than intended." \
                 "NOT a proven restoration; investigate before relying on it." >&2 ;;
        EMPTY)
            # Enabled, but nothing effective to apply. Distinct from DISABLED, and
            # emphatically not SYNCED: nothing was intended, so nothing is proven.
            echo "${ind}${producer}: DISABLED (enabled, but no effective intent — nothing to restore)" ;;
        FAILED)
            echo "${ind}${producer}: FAILED — recovery did not establish the intended state (rc=${rc})" >&2
            return 1 ;;
        UNKNOWN|"")
            # Empty also covers "no vocabulary token could be extracted". An
            # unreadable verdict is UNAVAILABLE — never assumed successful.
            echo "${ind}${producer}: UNAVAILABLE — result could not be established (rc=${rc});" \
                 "this is NOT a clean result" >&2 ;;
        *)
            echo "${ind}${producer}: UNAVAILABLE — unrecognised reconciler state '${state}' (rc=${rc})" >&2 ;;
    esac
    return 0
}

_nftban_reconcile_feeds()  { _nftban_dsr_load || return 1; nftban_dsr_reconcile_one feeds; }
_nftban_reconcile_geoban() { _nftban_dsr_load || return 1; nftban_dsr_reconcile_one geoban; }

_check_nft_collisions() {
    # Check for non-NFTBan tables with active input hooks
    local json_mode="${1:-false}"

    # Get current ruleset. A ruleset we cannot read proves NOTHING about
    # collisions: returning 0 here reported "no conflicting hooks" on a host
    # whose ruleset was never examined, which is the strongest possible claim
    # made from the weakest possible evidence. Unreadable is its own outcome.
    local ruleset
    ruleset=$(nft -a list ruleset 2>/dev/null) || {
        [[ "$json_mode" == "false" ]] &&
            echo "[UNKNOWN] Cannot read nftables ruleset — hook collisions NOT verified (this is not a clean result)"
        return 2
    }
    # rc=0 with no output is equally unreadable: nft always emits at least the
    # tables it can see, so an empty document is a failed observation, not an
    # empty ruleset.
    if ! nftban_has_non_whitespace "$ruleset"; then
        [[ "$json_mode" == "false" ]] &&
            echo "[UNKNOWN] nftables ruleset read returned no output — hook collisions NOT verified"
        return 2
    fi

    # Parse for non-nftban active input hooks
    # Active = has policy != accept OR has actual rules
    local collisions
    collisions=$(echo "$ruleset" | awk '
        BEGIN { family=""; table=""; chain=""; in_chain=0; has_hook=0; policy=""; rule_count=0; }
        /^table / { family=$2; table=$3; gsub(/{.*/, "", table); next }
        /^[[:space:]]*chain / {
            chain=$2; gsub(/{.*/, "", chain);
            in_chain=1; has_hook=0; policy=""; rule_count=0;
            next
        }
        in_chain && /hook[[:space:]]+input/ {
            has_hook=1
            if (match($0, /policy[[:space:]]+([a-zA-Z]+)/, m)) policy=m[1]
            next
        }
        in_chain && /^[[:space:]]+/ {
            line=$0
            if (index(line, "hook ") > 0) next
            if (index(line, "type ") > 0) next
            if (match(line, /^[[:space:]]*policy[[:space:]]/)) next
            if (match(line, /(saddr|daddr|sport|dport|tcp|udp|icmp|ct |counter|drop|reject|accept|log|meta|iif|oif)/)) {
                rule_count++
            }
            next
        }
        /^[[:space:]]*}[[:space:]]*$/ {
            if (in_chain && has_hook) {
                is_nftban = (table == "nftban") ? 1 : 0
                if (!is_nftban) {
                    is_active = 0
                    if (policy != "" && policy != "accept") is_active = 1
                    if (rule_count > 0) is_active = 1
                    if (is_active) {
                        printf "%s %s|%s|policy=%s|rules=%d\n", family, table, chain, policy, rule_count
                    }
                }
            }
            in_chain=0
            next
        }
    ')

    if [[ -n "$collisions" ]]; then
        [[ "$json_mode" == "false" ]] && echo "[FAIL] Non-NFTBan active input hooks detected:"
        echo "$collisions" | while IFS= read -r line; do
            [[ "$json_mode" == "false" ]] && echo "       $line" || true
        done
        [[ "$json_mode" == "false" ]] && echo ""
        # v1.235 audit K14: never advise `nft flush ruleset` (it deletes EVERY table, Docker's and
        # other managers' included; see the same warning in the rebuild path).
        if [[ "$json_mode" == "false" ]]; then
            echo "       Fix: find the owner (manager) of each table above and reconcile it"
            echo "            with its manager; CSF/iptables/firewalld: nftban firewall takeover (backup first)."
            echo "            Then: nftban firewall rebuild. Do NOT run 'nft flush ruleset': it deletes every table."
        fi
        return 1
    else
        [[ "$json_mode" == "false" ]] && echo "[OK] NFTables hooks: No conflicting input hooks"
        return 0
    fi
}

# =============================================================================
# SUBCOMMAND: CHECK
# =============================================================================

firewall_check() {
    # Check if IP or port is blocked/allowed
    # Args: <ip|port> [--json]

    local value=""
    local output_json=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json)
                output_json=true
                shift
                ;;
            -h|--help)
                show_check_help
                return 0
                ;;
            -*)
                echo "ERROR: Unknown option: $1" >&2
                echo "Try 'nftban firewall check --help' for more information." >&2
                return 1
                ;;
            *)
                value="$1"
                shift
                ;;
        esac
    done

    # Validate value provided
    if [[ -z "$value" ]]; then
        echo "ERROR: No IP or port specified" >&2
        echo "Try 'nftban firewall check --help' for more information." >&2
        return 1
    fi

    # Load core validator
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_ip_and_stats.sh" ]]; then
        # shellcheck source=/dev/null
        # v1.82: relocated to nftban_ip_and_stats.sh (nftban_validator.sh deleted)
        source "${NFTBAN_LIB_DIR}/core/nftban_ip_and_stats.sh" || return 1
    else
        echo "ERROR: Cannot find nftban_ip_and_stats.sh" >&2
        return 1
    fi

    # Run check
    if [[ "$output_json" == "true" ]]; then
        check_ip_or_port "$value" "true"
    else
        check_ip_or_port "$value" "false"
    fi
}

# =============================================================================
# SUBCOMMAND: STATS
# =============================================================================

firewall_stats() {
    # Display firewall statistics
    # Args: [--json]

    local output_json=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json)
                output_json=true
                shift
                ;;
            -h|--help)
                show_stats_help
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                echo "Try 'nftban firewall stats --help' for more information." >&2
                return 1
                ;;
        esac
    done

    # Load core validator
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_ip_and_stats.sh" ]]; then
        # shellcheck source=/dev/null
        # v1.82: relocated to nftban_ip_and_stats.sh (nftban_validator.sh deleted)
        source "${NFTBAN_LIB_DIR}/core/nftban_ip_and_stats.sh" || return 1
    else
        echo "ERROR: Cannot find nftban_ip_and_stats.sh" >&2
        return 1
    fi

    # Get statistics
    if [[ "$output_json" == "true" ]]; then
        get_firewall_stats "true"
    else
        get_firewall_stats "false"
    fi
}

# =============================================================================
# SUBCOMMAND: RELOAD
# =============================================================================

# =============================================================================
# v1.228.5 — BUG-REBUILD-DISCARDS-FAILED-WHITELIST-RECONCILE
# =============================================================================
# Single shared authority for projecting the durable whitelist.d/blacklist.d
# layer into the running sets, with an EXPLICIT execution-context mode.
#
# The defect it closes: both callers previously ran
#     "$core" sync --quick >/dev/null 2>&1 || true
# which DISCARDS rc and stderr. `sync --quick` reaches the daemon over
# /run/nftban/nftband.sock; when the daemon is unavailable it exits 1 with
# "daemon not running: ... connection refused". A runtime rebuild swallowed that
# and still reported rc=0 / "all checks passed" while the durable whitelist.d
# layer — including 00-session.conf, which holds the ACTIVE ADMIN SSH IP — was
# never projected. MEASURED: daemon down -> rebuild rc=0 with the admin IP absent.
#
# ⛔ CONTEXT IS PASSED, NEVER INFERRED. `systemctl is-active` cannot distinguish
# "operator deliberately stopped the daemon" from "installer has not started it
# yet". Both look identical and mean opposite things:
#
#     EXPECTED_UNAVAILABLE  != FAILURE
#     UNEXPECTED_UNAVAILABLE = FAILURE
#     DEFERRED              != SUCCESS
#
# Modes:
#   runtime-required  daemon is expected to be reachable. Bounded retry, then a
#                     member-level convergence check. Non-convergence => rc 1.
#   install-deferred  the installer runs rebuild BEFORE services.StartDaemon by
#                     design (cmd/nftban-installer/phases.go: Rebuild at step 7,
#                     StartDaemon in phaseConfigure). Worse, AddSessionWhitelist
#                     writes 00-session.conf AFTER that rebuild, so a pre-daemon
#                     rebuild CANNOT truthfully verify the final configured
#                     whitelist even if the daemon happened to be reachable.
#                     Attempt opportunistically; otherwise report DEFERRED (rc 2)
#                     and NEVER claim convergence. services.SyncWhitelist is the
#                     sole installer convergence authority, after daemon start.
#
# Members, not counts: equal counts with different members is a false pass.
# IPv4 and IPv6 are compared INDEPENDENTLY.
#
# Args: $1 = mode (runtime-required | install-deferred)
#       $2 = retry budget in seconds
#       $3 = quiet ("true"/"false")
# Returns: 0 converged · 1 required-but-failed · 2 deferred (non-fatal)
_nftban_whitelist_reconcile_and_verify() {
    local _mode="${1:-runtime-required}"
    local _retry_budget="${2:-0}"
    local _q="${3:-false}"
    local _core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core"
    local _cfg_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d"
    local _rc=1 _err="" _waited=0

    if [[ ! -x "$_core" ]]; then
        if [[ "$_mode" == "install-deferred" ]]; then
            [[ "$_q" == "false" ]] && echo "    Whitelist projection DEFERRED: core binary not yet available."
            return 2
        fi
        echo "    ERROR: whitelist reconcile FAILED: core binary not executable ($_core)" >&2
        return 1
    fi

    while :; do
        _err="$("$_core" sync --quick 2>&1 >/dev/null)"; _rc=$?
        [[ $_rc -eq 0 ]] && break
        (( _waited >= _retry_budget )) && break
        sleep 2; _waited=$(( _waited + 2 ))
        [[ "$_q" == "false" ]] && echo "    Whitelist reconcile: daemon not ready, retrying (${_waited}s/${_retry_budget}s)..."
    done

    if [[ $_rc -ne 0 ]]; then
        if [[ "$_mode" == "install-deferred" ]]; then
            # Expected during install: the daemon is intentionally not started yet.
            # Name the deferral explicitly — a deferred projection is NOT a success.
            [[ "$_q" == "false" ]] && echo "    Whitelist projection DEFERRED to daemon start (installer owns convergence)."
            return 2
        fi
        echo "    ERROR: whitelist reconcile FAILED (rc=$_rc) after ${_waited}s" >&2
        [[ -n "$_err" ]] && echo "           $_err" >&2
        echo "           The durable whitelist.d layer is NOT projected into the running set." >&2
        echo "           Fix: start the daemon (systemctl start nftband), then: nftban firewall reload" >&2
        return 1
    fi

    # Member-level convergence, per family, independently.
    #
    # v1.228.5 CONSOLIDATION. This previously assembled members itself and compared them
    # with `comm -23`. That was a DUPLICATE of the operator verify path AND it was WRONG:
    # nft coalesces adjacent CIDRs into intervals, so a STRING comparison reports drift
    # for identical coverage — e.g. configured 192.0.2.0/25 + 192.0.2.128/25 against a
    # kernel interval 192.0.2.0-192.0.2.255 is CONVERGED, not missing. The runtime path
    # would have returned rc=1 forever on any host using adjacent CIDRs. The EL9 fixture
    # never exposed it because it holds only single addresses.
    #
    # Coverage comparison is owned by the Go oracle `nftban-core whitelist-coverage`
    # (cmd/nftban-core/main.go:168); member assembly and expiry are owned by the shared
    # readers in lib/whitelist_members.sh. This function now only ORCHESTRATES.
    local _fam _set _tbl _missing_all="" _unreadable_all=""
    for _fam in 4 6; do
        if [[ "$_fam" == "4" ]]; then
            _set="whitelist_ipv4"; _tbl="ip nftban"
        else
            _set="whitelist_ipv6"; _tbl="ip6 nftban"
        fi
        local _kraw _krc=0
        _kraw="$(_nftban_wl_read_kernel_set "$_tbl" "$_set")" || _krc=$?
        if [[ "$_krc" -ne 0 ]]; then
            # UNREADABLE is a MEASUREMENT failure, not convergence and not drift.
            # Treating it as clean would manufacture success; treating it as drift would
            # blame the whitelist for an nft/daemon outage. Retry owns this case.
            _missing_all+="${_set}: UNREADABLE (kernel set could not be measured)"$'\n'
            continue
        fi
        local _base _sess _base_rc=0 _sess_rc=0
        _base="$(_nftban_wl_read_baseline "$_fam")" || _base_rc=$?
        _sess="$(_nftban_wl_read_sessions "$_fam")" || _sess_rc=$?
        # OBSERVATION FAILURE MUST NEVER BE INTERPRETED AS DESIRED SECURITY STATE EMPTY.
        # rc 3 = UNREADABLE: the configured source exists and could not be read, so the
        # desired whitelist is UNKNOWN. Reporting convergence here is what let a rebuild
        # empty whitelist_ipv4 and still print "verified" (measured, lab4, v1.228.9).
        if [[ $_base_rc -eq 3 || $_sess_rc -eq 3 ]]; then
            _unreadable_all+="${_set}: durable whitelist source UNREADABLE (desired state UNKNOWN, not empty)"$'\n'
            continue
        fi
        # Nothing configured for this family => nothing to converge. This is now
        # reachable only after a SUCCESSFUL read, so it means READ_OK_EMPTY (data).
        [[ -z "$_base$_sess" ]] && continue

        local _req _out _m
        # shellcheck disable=SC2046
        _req="{\"baseline\":$(_nftban_wl_json_arr $_base),\"kernel\":$(_nftban_wl_json_arr $_kraw),\"sessions\":$(_nftban_wl_json_arr $_sess)}"
        _out="$(printf '%s' "$_req" | "$_core" whitelist-coverage 2>/dev/null)"
        if [[ -z "$_out" ]] || ! printf '%s' "$_out" | jq -e . >/dev/null 2>&1; then
            _missing_all+="${_set}: COVERAGE ORACLE UNAVAILABLE (nftban-core whitelist-coverage)"$'\n'
            continue
        fi
        # Only missing-from-kernel blocks convergence. Extra kernel members are an
        # operator-verify concern (possible injection), NOT a rebuild-projection failure.
        while IFS= read -r _m; do
            [[ -z "$_m" ]] && continue
            _missing_all+="${_set}: ${_m}"$'\n'
        done < <(printf '%s' "$_out" | jq -r '.missing_from_kernel[]?' 2>/dev/null)
    done

    if [[ -n "$_unreadable_all" ]]; then
        if [[ "$_mode" == "install-deferred" ]]; then
            [[ "$_q" == "false" ]] && echo "    Whitelist source UNREADABLE — DEFERRED to installer convergence gate."
            return 2
        fi
        echo "    ERROR: whitelist source could NOT be read — reconcile status is UNKNOWN:" >&2
        printf '           %s\n' "$_unreadable_all" >&2
        echo "           The effective whitelist was left as-is; it was NOT reconciled." >&2
        echo "           Refusing to report success for a source that could not be observed." >&2
        return 1
    fi

    if [[ -n "$_missing_all" ]]; then
        if [[ "$_mode" == "install-deferred" ]]; then
            [[ "$_q" == "false" ]] && echo "    Whitelist projection INCOMPLETE — DEFERRED to installer convergence gate."
            return 2
        fi
        echo "    ERROR: whitelist did NOT converge — configured members absent from the running set:" >&2
        printf '           %s\n' "$_missing_all" >&2
        echo "           Refusing to report success with an unprojected whitelist." >&2
        return 1
    fi

    [[ "$_q" == "false" ]] && echo "    Whitelist reconcile verified (configured members present)."
    return 0
}

firewall_reload() {
    # v1.229.7 PR-3A: BUMP THE CONVERGENCE GENERATION FIRST.
    # Every root that re-renders must advance the binding, so any module plan
    # this run fails to re-resolve is left behind at an older generation and
    # reads as STALE -> UNKNOWN instead of as a usable expectation.
    #   EVERY TRANSACTION ROOT THAT RESOLVES A PLAN MUST PUBLISH THAT SAME PLAN.
    # ⛔ v1.229.11 LANE 6A: OPEN A TRANSACTION — DO NOT ADVANCE THE GENERATION.
    # This line used to be `nftban_plan_generation_bump`, which made generation
    # N+1 authoritative HERE, hundreds of lines before the module re-apply that
    # republishes the plan records. Every reader in between saw bound=N against
    # gen=N+1 and resolved UNKNOWN — a window entered on EVERY convergence, 453
    # seconds wide on srv3, and made permanent whenever the rebuild was killed.
    #     THE GENERATION IS COMMITTED AT THE END, OR NOT AT ALL.
    # ⛔ A REFUSED TRANSACTION MUST ABORT THE MUTATION. The `|| true` here was
    # inherited from the generation bump it replaced, where a failure was
    # genuinely non-fatal. For a transaction OPEN it is not: swallowing the
    # refusal let the whole convergence proceed with NO transaction open and NO
    # lock held — i.e. exactly the unserialized mutation lane 7 exists to prevent.
    #     AN ERROR-TOLERANT IDIOM INHERITED ACROSS A SEMANTIC CHANGE IS A DEFECT.
    # v1.228.5: whitelist convergence gate (see _nftban_whitelist_reconcile_and_verify)
    local _reload_whitelist_converged="true"
    # Reload nftables ruleset AND re-apply NFTBan rules
    # v1.23.0 FIX (P1-17): reload now re-applies NFTBan schema + syncs whitelist
    local quiet=false
    # v1.192.1 PR-B: transition-health timing.
    local _fth_t0; _fth_t0=$(date +%s%3N 2>/dev/null || echo 0)

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h|help)
                # v1.141 PR-A (BUG-B5): help-guard. Prior to v1.141, this parser
                # had only --quiet|-q and *) → ERROR; `nftban firewall reload --help`
                # returned rc=1 with "Unknown option". help is now inert (no nft,
                # systemctl, daemon IPC, or filesystem mutation).
                cat <<'FIREWALL_RELOAD_HELP'
nftban firewall reload — atomic rebuild of nftables ruleset

Usage:
    nftban firewall reload                Reload + re-apply NFTBan schema + whitelist sync
    nftban firewall reload --quiet        Reload silently (script-friendly; rc indicates result)
    nftban firewall reload --help         Show this help text

What it does:
  * Re-renders the NFTBan schema and loads it TOGETHER with the set contents
    (whitelist.d, blacklist.d, feeds, geoban, and the live timed bans with
    their remaining time) in one nft transaction, so the ban sets are never
    empty. Tables other than ip/ip6 nftban are not touched (/etc/nftables.conf
    is no longer re-loaded).
  * Re-applies the enabled protection modules afterwards.

Exit codes:
    0    Reload committed
    1    Reload failed; previous ruleset retained (or other error)
    2    Conflict with another firewall manager (UFW, firewalld, etc.)

Privilege: root required (operations on /etc/nftables.conf + nft kernel writes).
FIREWALL_RELOAD_HELP
                return 0
                ;;
            --quiet|-q)
                quiet=true
                shift
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    # ⛔ v1.229.11: THE TRANSACTION OPENS ONLY AFTER ARGUMENTS ARE PARSED.
    # It used to sit at the top of the function, where the generation bump had
    # been. That was harmless while the bump ended in `|| true`; once a refused
    # transaction correctly became `return 7`, it broke a contract this file
    # already had: `nftban firewall reload --help` returned rc=7 with
    # "convergence transaction NOT opened" instead of printing help.
    #     HELP MUST BE INERT — NO LOCK, NO TRANSACTION, NO RUNTIME STATE.
    # v1.141 PR-A made help inert (see the help-guard above); moving this line
    # below the parser restores that, and the transaction still opens before any
    # convergence work begins.
    if declare -f nftban_plan_txn_begin >/dev/null 2>&1; then
        nftban_plan_txn_begin ddos portscan || return 7
    fi

    # Step 1 (`nft -f /etc/nftables.conf`) is REMOVED in v1.236 (plan §11.2; writer map
    # "provably redundant"): it re-loaded the boot projection, which replaced the NFTBan
    # tables with EMPTY sets one transaction BEFORE step 2 replaced them again, and that
    # gap admitted banned sources (lab2 2026-10-19: 50 connections on v1.235.1).

    # Step 2: Re-apply NFTBan schema — v1.236: schema + set contents in ONE transaction
    # (_fw_atomic_load), so no set is ever empty in the kernel during a reload.
    # v1.50.0: Render from template if available, otherwise use live config
    local nftban_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftables.conf"
    local _template="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/templates/nftables.conf.tpl"
    if [[ -f "$_template" ]]; then
        [[ "$quiet" == "false" ]] && echo "Re-applying NFTBan schema from template..."
        local _tmp_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/.nftables.conf.tmp"
        _firewall_substitute_placeholders "$_template" "$_tmp_conf"
        # v1.192.1 inc4 (D-V192-RESIDUAL-REBUILD-DROP): complete the service-port
        # sets INSIDE this atomic reload (config authority). FAIL-CLOSED — if the
        # effective-port render fails we do NOT apply a skeletal ruleset; the
        # existing live ruleset is kept (reload becomes a safe no-op).
        if ! _firewall_complete_service_ports "$_tmp_conf"; then
            echo "Warning: effective service-port render failed — NOT applying skeletal reload; existing ruleset kept. Try: nftban firewall rebuild" >&2
            rm -f "$_tmp_conf"
        elif nft -c -f "$_tmp_conf" 2>/dev/null; then
            # v1.228.5: publish + establish the canonical SELinux type. A raw mv here
            # left the file as nftban_conf_t, unreadable by nftables.service.
            if ! _firewall_publish_conf "$_tmp_conf" "$nftban_conf"; then
                echo "Warning: rendered ruleset could not be published safely — existing ruleset kept." >&2
                rm -f "$_tmp_conf" 2>/dev/null || true
                return 1
            fi
            local _al_rc=0
            _fw_atomic_load "$nftban_conf" "$quiet" || _al_rc=$?
            if [[ $_al_rc -ne 0 ]]; then
                # v1.236: a reload that applied nothing (1 rejected, 3 refused) or whose outcome is
                # unknown (2) is a FAILED reload, never rc 0 (lab2: an oversize refusal exited 0).
                echo "ERROR: reload did not apply the NFTBan ruleset (atomic load rc=$_al_rc: 1=rejected/unchanged 2=unknown 3=refused before change)" >&2
                _fw_reload_next >&2
                return 1
            fi
        else
            echo "Warning: Template validation failed, loading live config" >&2
            rm -f "$_tmp_conf"
            if [[ -f "$nftban_conf" ]] && ! _fw_atomic_load "$nftban_conf" "$quiet"; then
                _fw_reload_next >&2
                return 1
            fi
        fi
    elif [[ -f "$nftban_conf" ]]; then
        [[ "$quiet" == "false" ]] && echo "Re-applying NFTBan schema..."
        if grep -qE '__SSH_PORT__|__CT_LIMIT_' "$nftban_conf" 2>/dev/null; then
            # Legacy: live config has placeholders, no template — render in place
            local _tmp_conf
            _tmp_conf=$(nftban_mktemp) || { echo "ERROR: mktemp failed" >&2; return 1; }
            _firewall_substitute_placeholders "$nftban_conf" "$_tmp_conf"
            # v1.192.1 inc4: complete service-port sets (fail-closed — no skeletal apply).
            if ! _firewall_complete_service_ports "$_tmp_conf"; then
                echo "Warning: effective service-port render failed — NOT applying skeletal reload. Try: nftban firewall rebuild" >&2
            elif ! _fw_atomic_load "$_tmp_conf" "$quiet"; then
                # v1.236: one transaction with the set contents, as the template branch above.
                echo "ERROR: reload did not apply the NFTBan ruleset" >&2
                _fw_reload_next >&2
                rm -f "$_tmp_conf"
                return 1
            fi
            rm -f "$_tmp_conf"
        else
            if ! _fw_atomic_load "$nftban_conf" "$quiet"; then
                echo "ERROR: reload did not apply the NFTBan ruleset" >&2
                _fw_reload_next >&2
                return 1
            fi
        fi
    fi

    # Step 3: Re-sync system whitelist (ensures admin IPs are protected)
    # v1.59.1 BUG-5: Removed --quick — firewall reload is interactive, not postinst.
    # --quick skipped public IP detection AND atomic reload → server IPs not in nft set → lockout risk.
    [[ "$quiet" == "false" ]] && echo "Syncing whitelist..."
    nftban whitelist sync 2>/dev/null || true

    # Step 3b (v1.149 BUG-2): the reload above flushed the whitelist/blacklist sets, and
    # `nftban whitelist sync` re-applies only auto-detected SYSTEM IPs — NOT the durable
    # whitelist.d entries (operator `--static` admin IPs) or manual blacklist entries.
    # Those would stay dropped until the next periodic sync — a transient lockout window
    # that breaks the WL-STATIC durability promise. Reconcile them from config now via
    # the daemon. Use the core binary directly with --quick (whitelist/blacklist only,
    # no feeds/geoban) — calling `nftban sync` here would recurse back into firewall_reload.
    # No-op if the daemon/core binary is unavailable. (This is NOT the v1.59.1 system-IP
    # --quick path; it is the daemon LoadWhitelists/LoadBlacklists reconcile from files.)
    # v1.228.5: rc and stderr are NO LONGER discarded. Shared authority with rebuild.
    [[ "$quiet" == "false" ]] && echo "Reconciling durable whitelist.d/blacklist.d entries..."
    if ! _nftban_whitelist_reconcile_and_verify runtime-required 10 "$quiet"; then
        _reload_whitelist_converged="false"
        echo "WARNING: reload completed but the durable whitelist did not converge (see above)." >&2
    fi

    # Step 4 (v1.34.0): Re-apply DDoS protection if it was enabled.
    # firewall reload destroys DDoS chains (synproxy, portscan, ddos_protection).
    # Without this step, reload leaves the server unprotected.
    # v1.228.7: canonical effective-config authority (base main.conf + .local
    # override), replacing a .local-ONLY read that skipped re-apply on hosts
    # with DDOS_ENABLED="true" in main.conf.
    local _ddos_enabled="false"
    nftban_module_effective_enabled ddos DDOS_ENABLED && _ddos_enabled="true"
    if [[ "$_ddos_enabled" == "true" ]]; then
        [[ "$quiet" == "false" ]] && echo "Re-applying DDoS protection rules..."
        nftban ddos reload 2>/dev/null || {
            [[ "$quiet" == "false" ]] && echo "Warning: Failed to re-apply DDoS rules. Run: nftban ddos reload" || true
        }
    fi

    # Step 4b (v1.50.1): Re-apply portscan if enabled — reload destroys jump rules
    # v1.228.7: canonical effective-config authority (fixes the case the old
    # .local-then-main read could not express: main=true + .local=false = off).
    local _portscan_enabled="false"
    nftban_module_effective_enabled portscan PORTSCAN_ENABLED && _portscan_enabled="true"
    if [[ "$_portscan_enabled" == "true" ]]; then
        [[ "$quiet" == "false" ]] && echo "Re-applying portscan detection rules..."
        nftban portscan reload 2>/dev/null || {
            [[ "$quiet" == "false" ]] && echo "Warning: Failed to re-apply portscan rules. Run: nftban portscan reload" || true
        }
    fi

    # Step 4c (v1.50.1, v1.81.0 key fix): Re-apply botguard if enabled — reload
    # destroys nft rules. Reuses cmd_botguard's enable path which calls
    # nft_fragment_enable_module "botguard" (idempotent: recreates sets, chain,
    # jump rule) and restarts nftband.
    if _firewall_botguard_is_enabled; then
        [[ "$quiet" == "false" ]] && echo "Re-applying BotGuard rules..."
        # v1.238 D1/D2: apply, never write the operator's choice
        # stderr stays suppressed (support-bundle redaction is P12-R02-B); `nftban botguard apply` shows the reason.
        nftban botguard apply >/dev/null 2>/dev/null || {
            [[ "$quiet" == "false" ]] && echo "Warning: Failed to re-apply BotGuard rules. Run: nftban botguard apply (shows the reason)" || true
        }
    fi

    # Step 4d (v1.126): Re-apply trust providers if any enabled — reload destroys
    # whitelist_ipv4/6 elements added by `nftban trust enable <PROVIDER>`.
    # Without this step, any reload (incl. via V120 whitelist-session add/remove
    # which calls firewall_reload internally) erases trust ranges from the kernel
    # sets and they don't auto-re-apply — they stay gone until the operator
    # manually runs `nftban trust enable <PROVIDER>` or `nftban trust update --all`.
    # Closes D-FIREWALL-RELOAD-DOES-NOT-REMERGE-TRUST-PROVIDERS (fleet-wide latent;
    # surfaced by V125 srv3 validation 2026-05-22; scope at
    # AUDIT_190_LIFECYCLE/V126_TRUST_WHITELIST_RELOAD_MERGE_SCOPE.md).
    # Uses `nftban trust load` CLI subprocess (idempotent over enabled providers;
    # reads from on-disk /var/lib/nftban/trust/*.txt cache; no network re-fetch).
    local _any_trust_enabled="false"
    local _trust_packaged="${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/trust.conf"
    local _trust_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"
    local _trust_file
    for _trust_file in "$_trust_packaged" "$_trust_local"; do
        if [[ -f "$_trust_file" ]] && \
           grep -qE '^TRUST_[A-Z]+_ENABLED="true"' "$_trust_file" 2>/dev/null; then
            _any_trust_enabled="true"
            break
        fi
    done
    if [[ "$_any_trust_enabled" == "true" ]]; then
        [[ "$quiet" == "false" ]] && echo "Re-applying trust provider rules..."
        # v1.126.1 (D-NFTBAN-TRUST-LOAD-SILENT-NOOP-WHEN-PROVIDER-ENABLED-VIA-LOCAL-OVERRIDE):
        # nftban trust load now returns rc=2 when a provider is enabled in config
        # but its generated whitelist file is missing (per V126_1_LANE_C_HOTFIX_SCOPE.md
        # §4.6.1). Surface trust load's stderr (instead of `2>&1` swallowing it) so
        # the operator sees the per-provider "Run: nftban trust enable X" lines
        # directly. The warning message below references the canonical repair
        # (`nftban trust enable <PROVIDER>`) instead of the v1.126.0 no-op advice
        # ("Run: nftban trust load") that would have just re-triggered the same
        # silent skip.
        nftban trust load >/dev/null || {
            [[ "$quiet" == "false" ]] && echo "Warning: trust providers enabled but not loadable. Run: nftban trust enable <PROVIDER> (see 'nftban trust load' output for which providers)" || true
        }
    fi

    # Step 5 (v1.50.1): Re-sync feeds — reload destroys sets (delete table + recreate)
    # Was `nftban_feeds_sync_to_nftables 2>/dev/null || true`: stderr discarded,
    # status discarded, no outcome printed. Silence after "Re-syncing..." reads as
    # success. Now every outcome is named, and only SYNCED claims a restoration.
    [[ "$quiet" == "false" ]] && echo "Re-syncing threat feeds..."
    _nftban_dsr_load 2>/dev/null || true
    _fw_recover_producer feeds "  " || true

    # Step 6 (v1.50.1): Re-sync geoban
    [[ "$quiet" == "false" ]] && echo "Re-syncing GeoBan..."
    _fw_recover_producer geoban "  " || true

    # ⛔ v1.229.11 LANE 6A: COMMIT LAST. Every module has been re-applied and its
    # record staged for the target generation; only now does that generation
    # become authoritative, and only if the staged set is complete and valid.
    if declare -f nftban_plan_txn_commit >/dev/null 2>&1; then
        nftban_plan_txn_commit || {
            [[ "$quiet" == "false" ]] && echo "Warning: convergence NOT committed — generation unchanged. Run: nftban firewall rebuild" >&2 || true
        }
    fi

    # v1.192.1 PR-B: record transition health (harm-keyed; never cadence).
    _firewall_record_transition_health reload "$_fth_t0"

    if [[ "$quiet" == "false" ]]; then
        echo ""
        echo "═══════════════════════════════════════════════════════"
        echo "Firewall rules reloaded successfully"
    fi
}

# =============================================================================
# REBUILD TRANSACTION HELPERS (v1.78.0)
# =============================================================================
# Safe rebuild with PRE/POST validation and rollback capability.
# Exit codes: 0=PROTECTED, 1=DEGRADED, 2=FAILED (rolled back), 3=FATAL

# Validator binary path
_REBUILD_VALIDATOR_BIN="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"

# v1.81.0 BOTGUARD-REBUILD-UX fix:
# Returns 0 if BotGuard is enabled in config, 1 otherwise.
#
# This is a *gating* fix, not a sequencing fix. Step 10 of firewall_rebuild
# (Re-apply BotGuard) was already correctly placed before POST-rebuild
# validation. The bug was that all three module-restore sites
# (firewall_reload, firewall_rebuild Step 10, firewall_reset Step 8) read the
# wrong config key `BOTGUARD_ENABLED` instead of the canonical
# `HTTP_BOTGUARD_ENABLED` used everywhere else in the codebase
# (cmd_botguard.sh, cmd_status.sh, health checks, exporter, doctor,
# config-schema). The grep returned empty, the local var fell through to
# "false", the re-init silently no-op'd, BotGuard chains stayed missing,
# and the existing PROTECTED→degraded rollback fired unnecessarily on srv1.
#
# This helper centralises the read of the canonical key so the wrong-key bug
# cannot recur in any of the three call sites.
_firewall_botguard_is_enabled() {
    # v1.238 D1/D2: the shared module rule (base < module .local < central nftban.conf.local; truth
    # table nftban_bool_is_true). Before, a "false" in the .local fell back to the base, so an edited
    # base could re-enable BotGuard over the operator's choice (and the rebuild then wrote "true").
    nftban_module_effective_enabled botguard >/dev/null 2>&1
}

_rebuild_get_validator_state() {
    # Call Go validator and return status (protected/degraded/down)
    # Also outputs chain count for relative comparison
    # Returns: "status:chain_count" e.g. "protected:16"
    #
    # v1.229.12 P12-A01 — PARALLEL STRUCTURED CAPTURE.
    # The scalar return contract above is UNCHANGED; every existing caller keeps working.
    # In addition, when the caller sets _REBUILD_VALIDATOR_JSON_SINK to a writable path, the
    # COMPLETE validator JSON from THE SAME INVOCATION is written there.
    #
    # ⛔ WHY A FILE AND NOT A GLOBAL: this function is invoked as
    #       post_state=$(_rebuild_get_validator_state)
    #    which runs in a COMMAND-SUBSTITUTION SUBSHELL. A variable assigned here would be
    #    discarded on return. The sink file crosses that boundary.
    #
    # ⛔ ONE OBSERVATION, TWO REPRESENTATIONS — never a second validator call. Two invocations
    #    would let the scalar and the structured facts describe DIFFERENT MOMENTS, and the
    #    classifier would reason over an inconsistent pair (TOCTOU).
    local json_output

    if [[ ! -x "$_REBUILD_VALIDATOR_BIN" ]]; then
        [[ -n "${_REBUILD_VALIDATOR_JSON_SINK:-}" ]] && : > "$_REBUILD_VALIDATOR_JSON_SINK" 2>/dev/null || true
        echo "down:0"
        return
    fi

    # v1.241: a rebuild cannot change the SELinux domain of nftband, so here VAL-SERVICE-002 is a warning.
    json_output=$(NFTBAN_VALIDATE_IN_REBUILD=1 "$_REBUILD_VALIDATOR_BIN" --json 2>/dev/null) || true

    # Publish the raw observation BEFORE deriving the legacy scalar, so the sink always
    # reflects exactly what this call saw -- including the empty case below.
    if [[ -n "${_REBUILD_VALIDATOR_JSON_SINK:-}" ]]; then
        printf '%s' "$json_output" > "$_REBUILD_VALIDATOR_JSON_SINK" 2>/dev/null || true
    fi

    if [[ -z "$json_output" ]]; then
        echo "down:0"
        return
    fi

    local status chain_count
    if command -v jq >/dev/null 2>&1; then
        status=$(echo "$json_output" | jq -r '.status' 2>/dev/null || echo "down")
        chain_count=$(echo "$json_output" | jq -r '.chain_counts.total_chains' 2>/dev/null || echo "0")
    else
        status=$(echo "$json_output" | grep -oP '"status"\s*:\s*"\K[^"]+' || echo "down")
        chain_count=$(echo "$json_output" | grep -oP '"total_chains"\s*:\s*\K[0-9]+' || echo "0")
    fi

    echo "${status}:${chain_count}"
}

_rebuild_snapshot_full() {
    # Create full ruleset snapshot for rollback
    # Args: $1 = snapshot directory
    #
    # v1.228.10 PR-1 (A2) — SNAPSHOT ACQUISITION IS A HARD GATE.
    # INV-P0-01: failure to capture a VALID rollback snapshot must abort before
    # any firewall mutation. INV-P0-03: a failed observation is NOT an empty one.
    #
    # Before this change every capture was `2>/dev/null || true`, so a failed or
    # truncated `nft list ruleset` produced a zero-byte ruleset.nft that later
    # "rolled back" the host to nothing. The capture rc is now load-bearing.
    #
    # Three states are distinguished and written to <snapshot_dir>/snapshot_state
    # so the rollback lane can refuse to act on a snapshot that was never proven:
    #   VALID           text ruleset captured and non-empty
    #   EMPTY_VERIFIED  capture succeeded and the kernel genuinely holds no
    #                   ruleset — corroborated by the JSON read. Legitimate on a
    #                   bare host and during `--repair`, so it must NOT be an
    #                   error, but it is recorded distinctly from VALID.
    #   FAILED          capture failed, timed out, was truncated, or could not be
    #                   corroborated. Caller must abort before mutating.
    # Return: 0 for VALID/EMPTY_VERIFIED, 1 for FAILED.
    local snapshot_dir="$1"
    mkdir -p "$snapshot_dir" || return 1

    local _snap_state="FAILED" _snap_reason="" _rc=0 _json_rc=0 _has_nftban="no"

    # Snapshot 1: Full nft ruleset (nft format for easy reload). AUTHORITATIVE
    # rollback artifact — its rc decides whether the rebuild may proceed at all.
    # v1.241 row 1281 (EL10 Enforcing): nft started from a unit runs in iptables_t, which may not
    # read or write NFTBan files (nftban_var_lib_t), not even through a descriptor this shell
    # opened. nft therefore only ever reads/writes PIPES here; the shell owns every file.
    _rc=0
    local _snap_err=""
    _snap_err=$( { timeout 30s nft list ruleset | cat > "$snapshot_dir/ruleset.nft"; } 2>&1 ) || _rc=$?
    printf '%s' "$_snap_err" > "$snapshot_dir/ruleset.err" 2>/dev/null || true

    # Snapshot 2: JSON format for inspection, and the corroborating read that
    # separates "kernel is genuinely empty" from "text capture was truncated".
    _json_rc=0
    { timeout 30s nft -j list ruleset 2>/dev/null | cat > "$snapshot_dir/ruleset.json"; } || _json_rc=$?

    if [[ $_rc -ne 0 ]]; then
        # These diagnostics deliberately do not spell the read verb: the
        # parser-contract gate discovers read sites by raw-source grep, so a
        # message string naming the command would be counted as a read site and
        # would have to be classified in the registry as if it were one. The
        # message text is not load-bearing; a fabricated registry row would be.
        _snap_reason="ruleset capture failed (rc=$_rc)"
        [[ $_rc -eq 124 ]] && _snap_reason="ruleset capture timed out after 30s"
    elif [[ -s "$snapshot_dir/ruleset.nft" ]]; then
        _snap_state="VALID"
    elif [[ $_json_rc -ne 0 ]]; then
        _snap_reason="text ruleset empty and JSON corroboration failed (rc=$_json_rc)"
    elif grep -q '"table"' "$snapshot_dir/ruleset.json" 2>/dev/null; then
        # JSON sees tables the text capture did not: truncation, not an empty kernel.
        _snap_reason="text ruleset empty while JSON reports live tables (truncated capture)"
    elif grep -q '"nftables"' "$snapshot_dir/ruleset.json" 2>/dev/null; then
        _snap_state="EMPTY_VERIFIED"
        _snap_reason="kernel ruleset is genuinely empty (corroborated by JSON read)"
    else
        _snap_reason="JSON ruleset unparseable; empty text capture not corroborated"
    fi

    # Record whether the snapshot carries an nftban table identity. This is NOT a
    # validity condition — a repair run on a host with no nftban table must not be
    # blocked — but the rollback lane needs to know what the snapshot promised.
    if [[ "$_snap_state" == "VALID" ]] &&
       grep -qE '^[[:space:]]*table[[:space:]]+(ip|ip6|inet)[[:space:]]+nftban[[:space:]]*\{' \
            "$snapshot_dir/ruleset.nft" 2>/dev/null; then
        _has_nftban="yes"
    fi

    {
        printf 'state=%s\n' "$_snap_state"
        printf 'reason=%s\n' "$_snap_reason"
        printf 'nftban_table=%s\n' "$_has_nftban"
        printf 'list_rc=%s\n' "$_rc"
        printf 'json_rc=%s\n' "$_json_rc"
        printf 'captured_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$snapshot_dir/snapshot_state" 2>/dev/null || true

    if [[ "$_snap_state" == "FAILED" ]]; then
        return 1
    fi

    # Snapshot 3: Validator state
    if [[ -x "$_REBUILD_VALIDATOR_BIN" ]]; then
        "$_REBUILD_VALIDATOR_BIN" --json > "$snapshot_dir/validator_state.json" 2>/dev/null || true
    fi

    # Snapshot 4: Individual sets (for granular restore)
    mkdir -p "$snapshot_dir/sets"
    for family in ip ip6; do
        for set in whitelist blacklist blacklist_manual; do
            local set_name="${set}_ipv${family#ip}"
            [[ "$family" == "ip" ]] && set_name="${set}_ipv4"
            [[ "$family" == "ip6" ]] && set_name="${set}_ipv6"
            # v1.241 row 1289 A1: a failed dump is 0 elements ONLY when the typed probe positively
            # sees the table or the set ABSENT; otherwise it is marked .unread and the L2c "had
            # bans before" count is UNKNOWN, never 0. Pipe: see _rebuild_snapshot_full.
            nft list set $family nftban "$set_name" 2>/dev/null | cat > "$snapshot_dir/sets/${set_name}.nft" || {
                declare -F nftban_nft_probe_table >/dev/null 2>&1 \
                    || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" 2>/dev/null || true
                if declare -F nftban_nft_probe_set >/dev/null 2>&1 \
                   && nftban_nft_probe_table "$family" nftban rebuild-snapshot \
                   && { [[ "$NFTBAN_NFT_PROBE_VERDICT" == "$NFTBAN_NFT_PROBE_ABSENT" ]] \
                        || { nftban_nft_probe_set "$family" nftban "$set_name" rebuild-snapshot \
                             && [[ "$NFTBAN_NFT_PROBE_VERDICT" == "$NFTBAN_NFT_PROBE_ABSENT" ]]; }; }; then
                    : > "$snapshot_dir/sets/${set_name}.nft"
                else
                    : > "$snapshot_dir/sets/${set_name}.nft.unread"
                fi
            }
        done
    done

    echo "$snapshot_dir"
}

# _fw_too_many_entries REFUSAL: when the load was refused for its number of entries, says what that means
# and what helps; sets _FW_TOO_MANY=1, so that the caller does not advise a rebuild that is refused as well.
_fw_too_many_entries() {
    _FW_TOO_MANY=0
    [[ "$1" =~ ([0-9]+)\ entries,\ limit\ ([0-9]+) ]] || return 0
    _FW_TOO_MANY=1
    local again="dpkg --configure -a"
    command -v dpkg >/dev/null 2>&1 || again="dnf reinstall <the nftban .rpm file>"
    echo "Too many entries for one load: ${BASH_REMATCH[1]}, the limit is ${BASH_REMATCH[2]} (bans, feeds and countries together)."
    echo "The old rules stay active. Do not restart the server first: after a restart the lists are empty until this is repaired."
    echo "What helps: use fewer countries (nftban geoban) or feeds (nftban feeds), then: nftban firewall rebuild"
    echo "If an update or installation stopped here, new bans are not applied until it is finished. As root:"
    echo "  env NFTBAN_RULESET_MAX_ELEMENTS=<number above ${BASH_REMATCH[1]}> $again"
    echo "  The number counts for this one command. The next rebuild and the next start have the limit ${BASH_REMATCH[2]} again."
}

# _fw_reload_next: the next step after a reload that applied nothing
_fw_reload_next() {
    [[ "${_FW_TOO_MANY:-0}" == 1 ]] || echo "Try: nftban firewall rebuild"
}

# _fw_atomic_load <schema-file> [quiet]
# v1.236 safety lane Stage 2, step A (design V1236_STAGE2_DESIGN_DRAFT.md §9.6/§9.7).
# The rendered schema starts with `delete table ip/ip6 nftban` and declares every set
# EMPTY; loading it alone emptied every ban and feed set until later steps refilled
# them (lab2 2026-10-22: banned sources admitted during update, reload and rebuild).
# This loads ONE file = the schema + a generation marker + the set contents rendered by
# `nftban-core ruleset content` (durable sources, plus the live timed / kernel-only
# elements with their remaining TTL), so the kernel goes from the old complete state to
# the new complete state in one commit. The schema file itself is not changed (it stays
# the published, boot-safe /etc/nftban/nftables.conf).
# Returns: 0 APPLIED (marker read back) | 1 REJECTED (nft refused; marker unchanged =
# kernel positively unchanged) | 2 UNKNOWN (no positive readback either way) |
# 3 REFUSED before mutation (content not rendered: oversized, memory, error).
# There is no schema-only fallback: a refusal leaves the existing ruleset in place.
# v1.241 row 1281 (EL10 Enforcing): nft started from a unit runs in iptables_t, which may not
# open NFTBan files, not even through a descriptor this shell opened (the inherited fd is checked
# against the file label). nft therefore reads stdin only. The file is read COMPLETELY first and
# only then fed: a failed or short read never reaches nft (no partial or empty transaction), and
# a check (-c) and a load of the same buffer see identical bytes. Size is bounded upstream
# (nftban-core ruleset content refuses above NFTBAN_RULESET_MAX_ELEMENTS, default 300000).
# Usage: _fw_nft_stdin <file> <nft-or-wrapper> <args...> (args end with "-f -").
# Returns: 1 when the file cannot be read or is empty (nft NOT run); otherwise nft's own rc.
_fw_nft_stdin() {
    local _f="$1" _buf=""
    shift
    _buf="$(cat -- "$_f" && printf x)" || { echo "ERROR: cannot read $_f: nothing fed to nft" >&2; return 1; }
    _buf="${_buf%x}"
    [[ -n "$_buf" ]] || { echo "ERROR: $_f is empty: nothing fed to nft" >&2; return 1; }
    printf '%s' "$_buf" | "$@"
}

_fw_atomic_load() {
    local schema="$1" quiet="${2:-true}"
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core"
    local work out err nonce crc=0 rc=0 marker readable t0 wl_exact

    # The rendered ruleset is written, then loaded by root, from a PRIVATE directory (root, 0700) inside the
    # root-owned data dir (fhs-spec: /var/lib/nftban 0750 root:nftban). Never under /run/nftban: that directory
    # belongs to the nftban service user, which could replace the file between render and load
    # (SEC-WRITE-BOUNDARY-LOCK-IN-NFTBAN-OWNED-RUN-DIR, part A). A directory left behind by a killed run stays
    # root-only and is never read again (unique name).
    work="$(mktemp -d "${NFTBAN_DATA_DIR:-/var/lib/nftban}/.atomic-load.XXXXXX")" || return 3
    out="$work/ruleset.nft"; err="$work/ruleset.err"
    nonce="$(date +%s%N)-$$"
    # Step B (design §2.1): the live objects of the ENABLED modules are carried into the load.
    # Enablement comes from the module authority, decided here, before the boundary (config
    # reads only). Undecidable = refused: carrying or dropping a module blindly is not safe.
    local _mods="" _m _var
    if ! declare -F nftban_module_effective_enabled >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/module_authority.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null || true
    fi
    if ! declare -F nftban_module_effective_enabled >/dev/null 2>&1; then
        rm -rf -- "$work"
        echo "ERROR: module authority unavailable — cannot decide which module objects to keep; NOTHING applied" >&2
        return 3
    fi
    for _m in ddos:DDOS_ENABLED portscan:PORTSCAN_ENABLED; do
        _var="${_m#*:}"; _m="${_m%%:*}"
        nftban_module_effective_enabled "$_m" "$_var" && _mods="${_mods:+$_mods,}$_m"
    done
    declare -F _firewall_botguard_is_enabled >/dev/null 2>&1 && _firewall_botguard_is_enabled \
        && _mods="${_mods:+$_mods,}botguard"
    # Snapshot/commit boundary (design §3): from the kernel read below until the marker
    # readback, no other nft write may land. nftban_writers_acquire publishes the intent and
    # takes nft_writers.lock EXCLUSIVE — granted only once every in-flight daemon write has
    # finished (drain). Nothing here calls the daemon. If this shell dies, its nft child keeps
    # the lock until it exits; a stale intent (dead pid) is ignored by the daemon.
    if ! nftban_writers_acquire; then
        rm -rf -- "$work"
        echo "ERROR: daemon writes did not drain within ${NFTBAN_BOUNDARY_WAIT:-60}s — NOTHING applied, the existing ruleset is untouched" >&2
        return 3
    fi

    t0="$(date +%s)"   # before the render: the lifetimes in it count from here
    if [[ -x "$core" ]]; then
        # One render: schema + marker + carried module objects (+ jumps at their anchors) +
        # set contents, read from the kernel under the boundary.
        "$core" ruleset content --schema "$schema" --nonce "$nonce" --modules "$_mods" > "$out" 2> "$err" || crc=$?
    else
        crc=1
        echo "nftban-core not found at $core" > "$err"
    fi
    if [[ $crc -ne 0 ]]; then
        nftban_writers_release
        echo "ERROR: ruleset content not rendered (rc=$crc): $(tail -1 "$err" 2>/dev/null) — NOTHING applied, the existing ruleset is untouched" >&2
        _fw_too_many_entries "$(tail -1 "$err" 2>/dev/null)" >&2
        rm -rf -- "$work"
        return 3
    fi
    [[ "$quiet" == "false" ]] && echo "    $(grep -m1 '^RULESET_CONTENT' "$err" 2>/dev/null)" && grep '^RULESET_MODULES' "$err" 2>/dev/null | sed 's/^/    /'
    local _unread
    _unread="$(sed -n 's/^RULESET_UNREAD //p' "$err" 2>/dev/null)" || _unread=""
    [[ -z "$_unread" ]] || echo "WARNING: a ban source could not be read (${_unread}); the network bans that are in the firewall now are kept. Correct the file, then run: nftban sync" >&2

    # v1.241 row 1281: fed on stdin by _fw_nft_stdin (read completely first; nothing fed on a failed read).
    _fw_nft_stdin "$out" nft -f - 2>&1 || rc=$? # nftban:held

    # v1.236.1: the generation is read by the shared reader (lib/nft_probe.sh): JSON, and the
    # text listing where this nftables omits table comments from JSON (1.0.2 / 1.0.6). Only an
    # exact match of the expected generation counts as applied; unreadable stays UNKNOWN.
    readable=0; marker=""
    if ! declare -F nftban_nft_generation_read >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/nft_probe.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" 2>/dev/null || true
    fi
    if declare -F nftban_nft_generation_read >/dev/null 2>&1 && nftban_nft_generation_read ip nftban; then
        readable=1; marker="$NFTBAN_NFT_GEN_VALUE"
    fi
    # v1.241: nft joined neighbouring whitelist entries into one range with one lifetime. The
    # whitelist part of the same content is written once more, exactly, still inside the boundary,
    # so a stored entry does not depend on the sync that follows. A failure keeps the loaded
    # content and does not change the outcome: the sync is the second chance.
    if [[ "$marker" == "nftban-gen=$nonce" ]]; then
        wl_exact="$(_fw_nft_stdin "$out" "$core" ruleset whitelist-exact --rendered-at "$t0" 2>&1)" \
            || echo "WARNING: whitelist not written exactly after the load (${wl_exact##*$'\n'}); the loaded entries stay, the next 'nftban sync' corrects them" >&2
    fi
    rm -rf -- "$work"
    # Boundary ends here: queued daemon writes now apply onto the new ruleset.
    nftban_writers_release
    if [[ "$marker" == "nftban-gen=$nonce" ]]; then
        [[ $rc -ne 0 ]] && echo "WARNING: nft exited $rc but the new generation is in the kernel (APPLIED)" >&2
        return 0
    fi
    if [[ $rc -ne 0 && $readable -eq 1 ]]; then
        echo "ERROR: nft REJECTED the replacement (rc=$rc); generation marker unchanged — the previous ruleset is still loaded" >&2
        return 1
    fi
    if [[ $readable -eq 1 ]]; then
        echo "ERROR: outcome UNKNOWN (nft rc=$rc, generation readback: '${marker:-no marker}', expected 'nftban-gen=$nonce') — not claiming applied or unchanged" >&2
    else
        echo "ERROR: outcome UNKNOWN (nft rc=$rc, generation readback: unreadable) — not claiming applied or unchanged" >&2
    fi
    return 2
}

# _fw_restore_timed_set — restore a blacklist set from a `nft list set` dump,
# preserving REMAINING ttl (expires) for timeout-bearing elements. Multiline-safe.
# Skips expired/unparseable elements with a WARN rather than emitting invalid nft.
# Args: $1=dump_file  $2=table_family ("ip nftban"|"ip6 nftban")  $3=set_name  $4=quiet
# Echoes: "<restored> <skipped> <expired>"
_fw_restore_timed_set() {
    local dump_file="$1" table_family="$2" set_name="$3" quiet="${4:-true}"
    local restored=0 skipped=0 expired=0
    [[ -f "$dump_file" ]] || { echo "0 0 0"; return 0; }

    # Flatten newlines/tabs, then extract the single `elements = { ... }` block.
    # The block has no nested braces, so [^}]+ is safe once flattened — this is the
    # fix for the pre-L2a per-line grep that silently dropped wrapped nft output.
    local blob
    blob=$(tr '\n\t' '  ' < "$dump_file" 2>/dev/null | grep -oP 'elements = \{\s*\K[^}]+' || true)
    [[ -z "${blob// /}" ]] && { echo "0 0 0"; return 0; }

    local -a re_add=()
    local raw addr rest expires
    local old_ifs="$IFS"
    IFS=','
    for raw in $blob; do
        raw="${raw#"${raw%%[![:space:]]*}"}"   # ltrim
        raw="${raw%"${raw##*[![:space:]]}"}"    # rtrim
        [[ -z "$raw" ]] && continue
        addr="${raw%% *}"                        # first token = ip / ip6 / cidr / range
        # ⛔ THE RANGE FORM IS NFTBAN'S OWN OUTPUT — it must round-trip.
        # blacklist_ipv4/_ipv6 are declared `flags interval, timeout` with `auto-merge`
        # (install/nftables/nftables.conf), so the KERNEL merges adjacent bans and
        # `nft list set` prints them as `a-b`. This parser reads exactly that dump during
        # rebuild step 7. Rejecting `a-b` meant NFTBan could not consume its own
        # serialisation: MEASURED on lab2 via the genuine feed path, one rebuild took the
        # set from 750 elements to 700 — 717 individual addresses silently stopped being
        # blocked — and the only guard fires when the restored total is exactly ZERO, so a
        # partial loss was invisible. Production snapshot at the time: srv3 held 172
        # range-form elements covering ~840k addresses.
        # The rejection protected nothing: nftables accepts `a-b` in these sets natively,
        # and the Go feed parser already supports the form (internal/feeds/parser.go).
        # Structure only is validated here. A semantically impossible range (reversed
        # bounds) cannot occur in a kernel dump, and nft itself rejects one on add — so
        # this stays a structural check and does not reimplement address arithmetic.
        if ! [[ "$addr" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?(-[0-9a-fA-F:.]+(/[0-9]{1,3})?)?$ ]]; then
            skipped=$((skipped + 1))
            [[ "$quiet" == "false" ]] && echo "      WARN: $set_name: skip unparseable element '$raw'" >&2
            continue
        fi
        if [[ "$raw" == *" expires "* ]]; then
            # timeout-bearing → re-apply with REMAINING ttl (expires), not original timeout
            rest="${raw##* expires }"
            expires="${rest%% *}"                # drop any trailing comment "..."
            if [[ -z "$expires" || "$expires" == "0s" || "$expires" == "expired" ]]; then
                expired=$((expired + 1)); continue
            fi
            re_add+=("$addr timeout $expires")
        else
            re_add+=("$addr")                    # permanent (no timeout) element
        fi
        restored=$((restored + 1))
    done
    IFS="$old_ifs"

    if [[ ${#re_add[@]} -gt 0 ]]; then
        local joined
        joined=$(IFS=','; echo "${re_add[*]}")
        # one batched add; on failure fall back per-element so a single bad element
        # cannot drop the whole set
        # shellcheck disable=SC2086  # table_family is intentionally two words
        if ! nftban_nft_write add element $table_family "$set_name" "{ $joined }" 2>/dev/null; then
            restored=0
            local e
            for e in "${re_add[@]}"; do
                # shellcheck disable=SC2086
                if nftban_nft_write add element $table_family "$set_name" "{ $e }" 2>/dev/null; then
                    restored=$((restored + 1))
                else
                    skipped=$((skipped + 1))
                fi
            done
        fi
    fi
    echo "$restored $skipped $expired"
}

# _fw_count_dump_elems <nft-set-dump-file> — count elements in a `nft list set`
# dump (multiline-safe). Echoes an integer (0 if file missing/empty). Used by the
# L2c blacklist-empty-during-refresh fail-open detector.
_fw_count_dump_elems() {
    local f="$1" n
    [[ -f "$f" ]] || { echo 0; return 0; }
    # Ignore nft element comments (may contain commas) BEFORE stripping spaces,
    # so `comment "a,b,c"` is not miscounted as 3 elements.
    # v1.240 (perf): the space strip, trailing-comma strip and comma count run in
    # ONE awk pass. They used to be bash substitutions over the whole elements
    # blob (`${blob// /}`, `${blob%,}`, `${blob//[^,]/}`), whose cost grows
    # quadratically with the dump (21 s at 3,482 elements, 172 s at 10,000) inside
    # the rebuild write boundary (step 7). Same rules, same count: trailing
    # newlines dropped, spaces dropped, ONE trailing comma tolerated, empty -> 0,
    # else commas + 1.
    n=$(tr '\n\t' '  ' < "$f" 2>/dev/null \
        | grep -oP 'elements = \{\s*\K[^}]+' \
        | sed 's/comment "[^"]*"//g' \
        | LC_ALL=C awk '{ s = (NR > 1 ? s "\n" : "") $0 }
            END { sub(/\n+$/, "", s); gsub(/ /, "", s); sub(/,$/, "", s)
                  if (s == "") print 0; else print gsub(/,/, "", s) + 1 }' \
        || true)
    echo "${n:-0}"
}

_rebuild_rollback() {
    # Restore NFTBan enforcement from a snapshot — atomically, and scoped to the
    # tables NFTBan owns.
    # Args: $1 = snapshot directory
    #
    # v1.228.10 A1 (INV-P0-02): rollback must never create a standalone unfiltered
    # interval. This previously did:
    #
    #     nft flush ruleset            <- destroyed EVERY table on the host
    #     nft -f "$ruleset_file"       <- separate transaction; may fail
    #
    # with `nft -c` pre-validation deliberately skipped. That is a single-fault chain
    # to an empty ruleset: flush succeeds, load fails, host is left default-accept with
    # no firewall — and every foreign table (Docker/panel/operator) is gone too.
    #
    # TWO THINGS MAKE THE REPLACEMENT SAFE, AND BOTH MATTER:
    #
    # 1. SCOPE. ruleset.nft is a COMPLETE HOST ruleset (`nft list ruleset`), not an
    #    NFTBan-only artifact. Replaying it wholesale would recreate foreign tables
    #    from a stale snapshot — restoring another service's old rules, or colliding
    #    with one that legitimately changed since. So the candidate is built from the
    #    NFTBan tables ONLY; foreign tables are never named and never touched.
    #
    # 2. ATOMICITY. The candidate uses the same self-resetting idiom the forward apply
    #    lane already uses (see V-NFT-REBUILD-ATOMICITY): `table … nftban { }`
    #    idempotent create, then `delete table … nftban`, then the snapshot's full
    #    definition — all in ONE `nft -f`. nft applies the file as a single
    #    transaction, so there is no interval in which enforcement is absent. On
    #    failure nothing commits and the CURRENT ruleset stays active.
    #
    # ROLLBACK ELIGIBILITY consumes the A2 contract at <snapshot_dir>/snapshot_state
    # exactly as merged; it does NOT re-derive snapshot validity:
    #     VALID          -> eligible
    #     EMPTY_VERIFIED -> trustworthy observation, but NO restorable security state.
    #                       Restoring "empty" is operationally indistinguishable from
    #                       the catastrophic flush this change exists to remove.
    #     FAILED         -> untrustworthy/unavailable observation.
    # Anything other than VALID: refuse BEFORE nft -c and BEFORE nft -f, mutate nothing.
    local snapshot_dir="$1"
    local ruleset_file="$snapshot_dir/ruleset.nft"
    local state_file="$snapshot_dir/snapshot_state"

    if [[ ! -f "$ruleset_file" ]]; then
        echo "ERROR: Snapshot not found: $ruleset_file" >&2
        return 1
    fi

    # --- eligibility gate (zero mutation before this passes) -------------------
    local _state="MISSING"
    if [[ -r "$state_file" ]]; then
        _state=$(sed -n 's/^state=//p' "$state_file" 2>/dev/null | head -1)
        _state="${_state:-MISSING}"
    fi
    if [[ "$_state" != "VALID" ]]; then
        echo "ERROR: rollback REFUSED — snapshot is not rollback-eligible (state=$_state)" >&2
        case "$_state" in
            EMPTY_VERIFIED)
                echo "       The snapshot is trustworthy but holds NO enforcement state to restore." >&2
                echo "       Restoring it would empty the ruleset, which is the failure mode this" >&2
                echo "       guard exists to prevent." >&2 ;;
            FAILED)
                echo "       Snapshot acquisition failed, so its contents cannot be trusted." >&2 ;;
            *)
                echo "       No snapshot_state record found beside the snapshot." >&2 ;;
        esac
        echo "       The firewall was NOT modified; current enforcement is unchanged." >&2
        return 1
    fi

    # --- build an NFTBan-scoped, self-resetting candidate ----------------------
    local candidate="$snapshot_dir/rollback_candidate.nft"
    local _fams=() _f
    local -A _tbl=()
    : > "$candidate"
    #
    # Extraction is captured, NEVER piped. The earlier `awk ... | grep -q .` form
    # was a latent refusal: `grep -q` exits at the first line, awk then dies of
    # SIGPIPE (141), and this file runs under `set -o pipefail` (see the header),
    # so the pipeline reported FAILURE for a table that was present and intact.
    # It surfaces when grep leaves before awk has finished writing AND exiting.
    # This is NOT bounded by the 64K pipe buffer: a 4195-byte producer was measured
    # returning 141 on lab4. Output size only makes the race more likely, which is
    # why small fixtures pass and real hosts fail. Refusing here is fail-closed, but
    # an inert rollback is still a broken recovery path, so the pipe is gone rather
    # than worked around.
    #
    # A read failure and an absent table are also kept distinct: awk exiting
    # non-zero means we could not READ the snapshot, which is not the same fact as
    # "this family has no nftban table" and must not be reported as one.
    for _f in ip ip6 inet; do
        if ! _tbl["$_f"]=$(awk -v F="$_f" '
            $0 ~ "^[[:space:]]*table[[:space:]]+"F"[[:space:]]+nftban[[:space:]]*[{]" {f=1}
            f {print}
            f && /^[}]/ {exit}
        ' "$ruleset_file"); then
            echo "ERROR: rollback REFUSED — could not read the snapshot ($_f family)" >&2
            echo "       This is a READ failure, not an empty snapshot." >&2
            echo "       The firewall was NOT modified." >&2
            rm -f "$candidate"
            return 1
        fi
        [[ -n "${_tbl["$_f"]}" ]] && _fams+=("$_f")
    done
    if [[ ${#_fams[@]} -eq 0 ]]; then
        echo "ERROR: rollback REFUSED — snapshot contains no nftban table to restore" >&2
        echo "       The firewall was NOT modified." >&2
        rm -f "$candidate"
        return 1
    fi
    # Idempotent create + delete for exactly the NFTBan families present in the
    # snapshot, then their captured definitions. Foreign tables are never named.
    for _f in "${_fams[@]}"; do
        printf 'table %s nftban { }
delete table %s nftban
' "$_f" "$_f" >> "$candidate"
    done
    # Reuse the text captured above -- re-running awk here would re-read the
    # snapshot and could disagree with the families we just committed to.
    for _f in "${_fams[@]}"; do
        printf '%s\n' "${_tbl["$_f"]}" >> "$candidate"
    done

    # --- pre-validate; a failure here must not mutate anything -----------------
    # v1.241 row 1281: nft is fed on stdin by _fw_nft_stdin (in iptables_t it may not open NFTBan files).
    if ! _fw_nft_stdin "$candidate" nft -c -f - 2>&1; then
        echo "ERROR: rollback REFUSED — snapshot candidate failed validation (nft -c)" >&2
        echo "       The firewall was NOT modified; current enforcement is unchanged." >&2
        echo "       Rejected candidate kept for inspection: $candidate" >&2
        return 1
    fi

    # --- commit as ONE transaction --------------------------------------------
    if _fw_nft_stdin "$candidate" nftban_nft_write -f - 2>&1; then
        local _wl_why
        _wl_why="$(nftban_whitelist_exact_stored)" \
            || echo "WARNING: whitelist not written exactly after the rollback ($_wl_why); the loaded entries stay, the next 'nftban sync' corrects them" >&2
        echo "Rollback successful from: $snapshot_dir (families: ${_fams[*]})"
        rm -f "$candidate"
        return 0
    fi

    # Commit failed => nothing was applied; the pre-rollback ruleset is still live.
    echo "ERROR: Rollback FAILED to commit — no changes were applied." >&2
    echo "       The ruleset active before this attempt is still active." >&2
    echo "       Recover with: nftban firewall rebuild   (atomic, validated)" >&2
    echo "       Do NOT run a standalone 'nft flush ruleset' — that is the very" >&2
    echo "       failure mode this recovery path was changed to eliminate." >&2
    echo "       Candidate kept for inspection: $candidate" >&2
    return 1
}

# =============================================================================
# SUBCOMMAND: REBUILD
# =============================================================================

# v1.235 section 4.1: the applied baseline = the configuration that produced the rules now running.
# Called by the plain (non --confirm) rebuild after a successful load.
_firewall_rebuild_record_baseline() {
    # v1.235 audit H1: while an apply is PENDING confirmation, a plain rebuild (and enable,
    # the installer, autoheal: all reach this line) must NOT re-record the baseline, or the
    # timed rollback would "restore" the unconfirmed change. Checked and written under the
    # shared commit-confirm lock, so a confirm/rollback cannot interleave.
    # shellcheck source=/dev/null
    if source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" 2>/dev/null; then
        if cc_lock; then
            if [[ "$(cc_status)" == "pending" ]]; then
                echo "NOTE: apply $(cc_get apply_id) is pending confirmation: the applied baseline is kept, and its rollback still returns to it" >&2
            else
                cc_record_applied_baseline "$1" || echo "WARNING: applied baseline not recorded (rebuild --confirm will refuse until a rebuild records one)" >&2
            fi
            cc_unlock
        else
            echo "WARNING: applied baseline not recorded: commit-confirm lock busy (rebuild --confirm will refuse until a rebuild records one)" >&2
        fi
    fi
    return 0
}

firewall_rebuild() {
    # v1.96: Retry wrapper around core rebuild.
    # Calls _firewall_rebuild_core(), then checks if result is retryable.
    # At most 1 immediate retry for transient failures (INV-RR-006).
    # No retry for PREVALIDATION_FAILED or structural failures (INV-RR-005).
    local _rebuild_exit=0

    _firewall_rebuild_serialized "$@"
    _rebuild_exit=$?

    # Exit 0 = success, no retry needed
    if [[ $_rebuild_exit -eq 0 ]]; then
        # SEC-RULEFP (v1.138): capture the ruleset fingerprint baseline ONLY after a
        # successful rebuild (we are inside the exit-0 branch — never on failure).
        # Best-effort: a capture failure must not fail the rebuild. Same rulefp
        # baseline format as the daemon apply hook (nftban-core owns the write).
        local _rulefp_core="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
        if [[ -x "$_rulefp_core" ]]; then
            "$_rulefp_core" verify-rules --capture >/dev/null 2>&1 || \
                echo "  ⚠️  ruleset fingerprint baseline capture failed (non-fatal)" >&2
        fi
        return 0
    fi

    # Exit 1 with no marker = PREVALIDATION_FAILED or pre-existing DEGRADED → no retry
    # Exit 3 = FATAL → never retry
    if [[ $_rebuild_exit -eq 3 ]]; then
        return 3
    fi

    # Check if classification library is available and marker was written
    if ! declare -f _rebuild_marker_exists &>/dev/null; then
        return $_rebuild_exit  # no classification available, pass through
    fi

    if ! _rebuild_marker_exists; then
        return $_rebuild_exit  # no marker = prevalidation or non-retryable, pass through
    fi

    # Read failure class from marker
    local _fail_class
    _fail_class=$(_rebuild_marker_get_class)

    # Check retry eligibility — never-retry classes pass through immediately
    case "$_fail_class" in
        PREVALIDATION_FAILED|SNAPSHOT_FAILED|POSTVALIDATION_HARD_FAIL|ROLLBACK_FAILED|AUTHORITY_CONFLICT|BACKUP_MISSING|RETRY_EXHAUSTED)
            return $_rebuild_exit
            ;;
        POSTVALIDATION_REGRESSION)
            # Retry only if daemon-related (INV-RR-005 tightening)
            if [[ "$_REBUILD_DAEMON_WAS_DOWN" != "true" ]]; then
                return $_rebuild_exit
            fi
            ;;
    esac

    # Eligible for immediate retry — attempt once
    echo "" >&2
    echo "  [RETRY] Transient failure detected ($_fail_class) — retrying rebuild (attempt 2/2)..." >&2
    echo "" >&2

    _firewall_rebuild_serialized "$@"
    _rebuild_exit=$?

    if [[ $_rebuild_exit -eq 0 ]]; then
        echo "  [RETRY] Rebuild succeeded on retry" >&2
        # Marker already cleared by success path in _firewall_rebuild_core
    else
        echo "  [RETRY] Rebuild still failed after retry (exit $_rebuild_exit)" >&2
        # Update marker: increment retry count, mark deferred if eligible
        if _rebuild_marker_exists; then
            local _marker_file="$REBUILD_RECOVERY_MARKER"
            local _current_count
            _current_count=$(jq -r '.retry_count // 0' "$_marker_file" 2>/dev/null || echo "0")
            local _new_count=$((_current_count + 1))
            local _max=3
            local _exhausted_val="false"
            [[ $_new_count -ge $_max ]] && _exhausted_val="true"
            # Update in-place via jq
            local _tmp="${_marker_file}.tmp"
            jq --argjson count "$_new_count" --argjson exhausted "$_exhausted_val" \
                '.retry_count = $count | .exhausted = $exhausted | .deferred_retry_pending = (if $exhausted then false else .deferred_retry_pending end)' \
                "$_marker_file" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$_marker_file" || rm -f "$_tmp"
        fi
    fi

    return $_rebuild_exit
}

# v1.229.3 0B — REBUILD TRANSACTION TERMINAL DISCRIMINATOR.
#
# <rebuild_dir>/snapshot_state already carries the A2 SNAPSHOT CAPTURE contract
# (state=VALID|EMPTY_VERIFIED|FAILED). That answers "did the capture succeed", NOT
# "has the rebuild transaction finished" -- the snapshot is step 0 of 12, so a
# VALID capture says nothing about whether the rebuild that owns it is still in
# flight. Retention cannot reason about a snapshot without that second fact:
#
#     SNAPSHOT_CAPTURE_STATE  !=  REBUILD_TRANSACTION_STATE
#
# A separate transaction lifecycle is therefore recorded in the SAME file, as an
# append-only transition log. VALID is never overloaded to mean "completed".
#
#     tx_state=ACTIVE            snapshot exists; the owning rebuild is in flight
#     tx_state=TERMINAL_SUCCESS  the rebuild reached its successful terminal path
#     tx_state=TERMINAL_FAILURE  failure handling/rollback reached its terminal point
#
# Append-only rather than rewrite: a single-line append needs no temp file or
# rename, cannot truncate the existing capture contract, and preserves the
# transition history. Readers take the LAST tx_state line.
#
# This module records state only. It prunes nothing and reads no historical
# snapshot -- legacy migration is a separate lane (0C).
# v1.229.3 P0-3: path-local storage safety authority (bytes + entries/inodes).
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_backup_capacity.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_backup_capacity.sh" 2>/dev/null || true
fi

_rebuild_tx_state_write() {
    local _dir="$1" _state="$2"
    [[ -n "$_dir" && -d "$_dir" ]] || return 1
    # A failed append must never be able to read as "completed": eligibility below
    # requires positively observing a terminal value, so a missing line stays
    # NON-PRUNABLE rather than defaulting to done.
    printf 'tx_state=%s\ntx_state_at=%s\n' "$_state" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        >> "$_dir/snapshot_state" 2>/dev/null || return 1
    return 0
}

# _rebuild_tx_last_state — the last recorded transaction state, or non-zero.
# Needed because TERMINAL_SUCCESS and TERMINAL_FAILURE are both terminal but are
# NOT interchangeable for disposal: only the ordinary successful path is disposable
# (v1.229.3 P0-2A). TERMINAL_FAILURE is deliberately left alone -- equating it with
# "deletable" would require proving the recovery contract permits it, which P0-2A
# does not attempt.
_rebuild_tx_last_state() {
    local _dir="$1"
    [[ -n "$_dir" && -r "$_dir/snapshot_state" ]] || return 1
    sed -n 's/^tx_state=//p' "$_dir/snapshot_state" 2>/dev/null | tail -1
}

# _rebuild_is_update_lifecycle — v1.229.3 P0-2B.
#
# The installer passes --install-context explicitly (switchop/rebuild.go), and the
# in-tree doctrine for it is already "Context is passed, never inferred" -- because
# `systemctl is-active` cannot distinguish "operator stopped it" from "installer
# has not started it yet". The same reasoning applies here: whether a rebuild
# belongs to the update lifecycle is a fact the caller knows and we must not guess.
_rebuild_is_update_lifecycle() {
    local _a
    for _a in "$@"; do [[ "$_a" == "--install-context" ]] && return 0; done
    return 1
}

# =============================================================================
# UPDATE-HISTORY PRUNE — plan OUTSIDE the lock, verify + mutate INSIDE it (v1.234.0 RBLD)
# =============================================================================
#   POLICY (lifecycle, not capacity-derived): MIN 1, MAX 2 completed generations.
#   CAPACITY (P0-3) may only answer "can 1..2 safely fit here?" -- free space never
#   authorizes MORE history, and pressure never removes the mandatory floor.
#
# Ordinary successful rebuilds are disposed at once (P0-2A), so every surviving
# TERMINAL_SUCCESS generation IS update history; no separate marking is needed.
# Ordering is the directory NAME (rebuild_YYYYMMDD_HHMMSS is fixed-width, so a
# lexicographic sort is chronological, total and touch(1)-proof), matching 0C.
#
# ⛔ MEASURED (v1.234 RBLD recon, lab4): the previous prune walked EVERY rebuild_* dir
#    under nft_operations.lock, one `basename` exec per dir, so an install-context
#    rebuild went 2.45 s -> 144 s from 12 to 40,000 dirs, holding the convergence lock
#    throughout (98.5 % of it in the prune). Only dirs that HAVE a snapshot_state can
#    ever be history, and deciding which ones are needs no lock. So:
#      PLAN   (before the lock, constant processes): positive discovery of the
#             state-bearing dirs, classification, a bounded batch, identity witnesses;
#      CHECK  (first thing under the rebuild's EXISTING lock, before its own snapshot):
#             O(1) parent-directory witness -- no rebuild_* created/removed since the plan;
#      VERIFY + MUTATE (after TERMINAL_SUCCESS, same lock window): re-witness the batch and
#             the boundary, then delete at most _RBP_MAX_PRUNE_BATCH, oldest first.
#    No population-wide operation runs under the lock, and no new lock acquisition is made.
#
#     A PATHNAME IS NOT A SNAPSHOT IDENTITY -- AND NEITHER IS AN INODE.
#    A same-second rebuild re-enters the same path with `mkdir -p` and truncate-rewrites
#    snapshot_state in place: dir inode, file inode, size and even sha256 can all survive
#    a full ACTIVE -> TERMINAL_SUCCESS cycle (measured on DEB + RPM). The file's ctime
#    cannot be preserved by a rewrite, so it is part of the witness. Any mismatch,
#    missing path or read error aborts the WHOLE batch; nothing is deleted on a name.
#
# Pruning is housekeeping of recovery history: every outcome is reported on one
# NFTBAN_PRUNE line and NONE of them changes the rebuild's exit code (call site: `|| true`).

# One rebuild deletes at most this many history dirs; later install-context rebuilds
# continue. ⛔ PROVISIONAL -- frozen with the incremental in-lock ceiling from measured
#    DEB + RPM cost (V1_234_0_RBLD_DESIGN.md §7).
_RBP_MAX_PRUNE_BATCH=32

_RBP_STATUS=""      # "" | PLANNED | SKIPPED | ABORTED
_RBP_REASON=""
_RBP_PW=""          # parent witness of backup/ at plan time
_RBP_BOUNDARY=""    # newest pre-existing history dir: floor if K=2, deletable if K=1
_RBP_BATCH=()       # oldest-first base candidates (deletable under either K)
_RBP_HIST_N=0
_RBP_CAND_N=0
_RBP_PLAN_MS=0
# -g: global even if this file is sourced inside a function (an indexed array would
# silently evaluate a path as an arithmetic subscript).
declare -gA _RBP_W=()

_rbp_ms_into() {
    local _t="${EPOCHREALTIME/[.,]/}"
    printf -v "$1" '%d' "$(( _t / 1000 ))"
}

# _rbp_parent_witness DIR — dev:inode|mtime_ns|ctime_ns of the backup directory itself.
# Creating or removing a direct child changes it; rewriting a child in place does not.
_rbp_parent_witness() {
    stat -c '%d:%i|%.9Y|%.9Z' -- "$1" 2>/dev/null
}

# _rbp_witness DIR... — one line per dir, constant processes (stat, sha256sum, awk):
#   dir|dir dev:inode|file dev:inode|size|mtime_ns|ctime_ns|sha256|last tx_state
# Non-zero if ANY component of ANY dir cannot be observed.
_rbp_witness() {
    (( $# > 0 )) || return 0
    local _d _files=() _st _sh _tx _l _k _v
    for _d in "$@"; do _files+=("$_d/snapshot_state"); done
    _st=$(stat -c '%n|%d:%i|%s|%.9Y|%.9Z' -- "$@" "${_files[@]}" 2>/dev/null) || return 1
    _sh=$(sha256sum -- "${_files[@]}" 2>/dev/null) || return 1
    # last tx_state, byte-equivalent to `sed -n 's/^tx_state=//p' | tail -1` (see tests)
    _tx=$(awk 'FNR==1{f=FILENAME; l[f]=""} /^tx_state=/{l[f]=substr($0,10)} END{for(f in l) print f "|" l[f]}' \
          "${_files[@]}" 2>/dev/null) || return 1
    local -A _dirid=() _fmeta=() _fsha=() _ftx=()
    while IFS='|' read -r _k _v _l; do
        [[ -n "$_k" ]] || continue
        if [[ "$_k" == */snapshot_state ]]; then _fmeta[${_k%/snapshot_state}]="$_v|$_l"; else _dirid[$_k]="$_v"; fi
    done <<< "$_st"
    # sha256sum separates hash and name with SPACES. The rebuild runs under lib/strict.sh
    # (IFS=$'\n\t', no space), so the split must name its own separator.
    while IFS=$' \t' read -r _v _k; do [[ -n "$_k" ]] && _fsha[${_k%/snapshot_state}]="$_v"; done <<< "$_sh"
    while IFS='|' read -r _k _v; do [[ -n "$_k" ]] && _ftx[${_k%/snapshot_state}]="$_v"; done <<< "$_tx"
    for _d in "$@"; do
        [[ -n "${_dirid[$_d]:-}" && -n "${_fmeta[$_d]:-}" && -n "${_fsha[$_d]:-}" ]] || return 1
        printf '%s|%s|%s|%s|%s\n' "$_d" "${_dirid[$_d]}" "${_fmeta[$_d]}" "${_fsha[$_d]}" "${_ftx[$_d]:-}"
    done
}

_rbp_emit() {   # $1 status  $2 reason  [removed] [keep] [verify_ms] [mutate_ms]
    printf 'NFTBAN_PRUNE=%s reason=%s history=%d candidates=%d batch=%d removed=%d keep=%s plan_ms=%d verify_ms=%d mutate_ms=%d prune_in_lock_ms=%d\n' \
        "$1" "$2" "$_RBP_HIST_N" "$_RBP_CAND_N" "${#_RBP_BATCH[@]}" "${3:-0}" "${4:-NA}" "$_RBP_PLAN_MS" \
        "${5:-0}" "${6:-0}" "$(( ${5:-0} + ${6:-0} ))" >&2
}

# _rebuild_prune_plan — BEFORE the lock. Never fails the rebuild: any observation
# problem leaves _RBP_STATUS=SKIPPED with a reason, and the prune then does nothing.
_rebuild_prune_plan() {
    _RBP_STATUS=SKIPPED; _RBP_REASON=""; _RBP_PW=""; _RBP_BOUNDARY=""; _RBP_BATCH=()
    _RBP_HIST_N=0; _RBP_CAND_N=0; _RBP_PLAN_MS=0; declare -gA _RBP_W=()
    local _bk="${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup" _t0 _t1 _list _d _tx _k _v _w
    _rbp_ms_into _t0
    [[ -d "$_bk" && -r "$_bk" && -x "$_bk" ]] || { _RBP_REASON=backup_unobservable; return 0; }
    _RBP_PW=$(_rbp_parent_witness "$_bk") && [[ -n "$_RBP_PW" ]] || { _RBP_REASON=parent_unobservable; return 0; }
    # Positive discovery: only dirs that HAVE a snapshot_state can be history.
    _list=$( set -o pipefail
             find "$_bk" -mindepth 2 -maxdepth 2 -path "$_bk/rebuild_*/snapshot_state" -type f -printf '%h\n' 2>/dev/null \
               | LC_ALL=C sort ) || { _RBP_REASON=discovery_failed; return 0; }
    local _cand=() _files=()
    while IFS= read -r _d; do
        [[ -n "$_d" ]] || continue
        [[ "${_d##*/}" =~ ^rebuild_[0-9]{8}_[0-9]{6}$ && "${_d%/*}" == "$_bk" ]] || continue
        [[ -r "$_d/snapshot_state" ]] || continue          # unreadable: never history (as before)
        _cand+=("$_d"); _files+=("$_d/snapshot_state")
    done <<< "$_list"
    local _hist=()
    if (( ${#_files[@]} > 0 )); then
        _tx=$(awk 'FNR==1{f=FILENAME; l[f]=""} /^tx_state=/{l[f]=substr($0,10)} END{for(f in l) print f "|" l[f]}' \
              "${_files[@]}" 2>/dev/null) || { _RBP_REASON=classify_failed; return 0; }
        local -A _last=()
        while IFS='|' read -r _k _v; do [[ -n "$_k" ]] && _last[${_k%/snapshot_state}]="$_v"; done <<< "$_tx"
        for _d in "${_cand[@]}"; do [[ "${_last[$_d]:-}" == "TERMINAL_SUCCESS" ]] && _hist+=("$_d"); done
    fi
    _RBP_HIST_N=${#_hist[@]}
    if (( _RBP_HIST_N > 0 )); then
        _RBP_BOUNDARY="${_hist[$((_RBP_HIST_N-1))]}"
        _RBP_CAND_N=$(( _RBP_HIST_N - 1 ))
        local _i _n=$(( _RBP_CAND_N < _RBP_MAX_PRUNE_BATCH ? _RBP_CAND_N : _RBP_MAX_PRUNE_BATCH ))
        for (( _i = 0; _i < _n; _i++ )); do _RBP_BATCH+=("${_hist[$_i]}"); done
        _w=$(_rbp_witness "${_RBP_BATCH[@]}" "$_RBP_BOUNDARY") || { _RBP_REASON=witness_unobservable; _RBP_BATCH=(); return 0; }
        while IFS= read -r _v; do
            [[ -n "$_v" ]] || continue
            [[ "${_v##*|}" == "TERMINAL_SUCCESS" ]] || { _RBP_REASON=plan_inconsistent; _RBP_BATCH=(); return 0; }
            _RBP_W[${_v%%|*}]="$_v"
        done <<< "$_w"
    fi
    _rbp_ms_into _t1; _RBP_PLAN_MS=$(( _t1 - _t0 ))
    _RBP_STATUS=PLANNED; _RBP_REASON=planned
    return 0
}

# _rebuild_prune_parent_check — the FIRST thing under the rebuild's existing lock, BEFORE
# the rebuild creates its own snapshot dir. O(1): one stat of backup/. A changed parent
# means a rebuild_* child was created or removed since the plan (another rebuild, 9c):
# the plan no longer describes the population, so it is dropped. The rebuild continues.
_rebuild_prune_parent_check() {
    [[ "$_RBP_STATUS" == PLANNED ]] || return 0
    local _now
    _now=$(_rbp_parent_witness "${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup") || _now=""
    if [[ -z "$_now" ]]; then _RBP_STATUS=ABORTED; _RBP_REASON=parent_unobservable
    elif [[ "$_now" != "$_RBP_PW" ]]; then _RBP_STATUS=ABORTED; _RBP_REASON=population_changed
    fi
    return 0
}

# _rebuild_update_history_prune — UNDER the lock, after this rebuild's TERMINAL_SUCCESS.
# Consumes the plan; never walks the population. Bounded: one witness pass over at most
# _RBP_MAX_PRUNE_BATCH + 1 dirs and at most _RBP_MAX_PRUNE_BATCH deletions.
_rebuild_update_history_prune() {
    local _bk="${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup" _t0 _t1 _t2 _vms=0 _mms=0
    _rbp_ms_into _t0
    if [[ "$_RBP_STATUS" != PLANNED ]]; then _rbp_emit "${_RBP_STATUS:-SKIPPED}" "${_RBP_REASON:-no_plan}"; return 0; fi

    # The live rollback snapshot: this rebuild's own, the newest, and always kept.
    local _newest="${_REBUILD_SNAPSHOT_DIR:-}"
    if [[ -z "$_newest" || "$(_rebuild_tx_last_state "$_newest" 2>/dev/null)" != "TERMINAL_SUCCESS" ]]; then
        _rbp_emit ABORTED own_snapshot_not_terminal; return 0
    fi

    # MANDATORY FLOOR: the newest completed generation (own) is never removable.
    local _keep=2
    local _cost _cb _ce _verdict
    if _cost=$(_bcap_object_cost "$_newest"); then
        _cb=$(awk '{print $1}' <<<"$_cost"); _ce=$(awk '{print $2}' <<<"$_cost")
        # Can a SECOND generation of comparable actual cost also fit? Measured from
        # a real object, never from a fleet mean.
        _verdict=$(_bcap_verdict "$_bk" "$_cb" "$_ce" "${NFTBAN_LOG_DIR:-/var/log/nftban}")
        case "$_verdict" in
            FITS)    _keep=2 ;;
            NO_FIT)  _keep=1 ;;   # degrade to the floor -- never below it
            *)       _keep=1      # UNKNOWN: keep the floor, take no optimistic action
                     echo "NFTBAN_BACKUP_CAPACITY=UNKNOWN (retaining mandatory floor only)" >&2 ;;
        esac
        if [[ "$_verdict" == "NO_FIT" ]]; then
            # REFUSE + REPORT rather than silently shrinking recovery safety.
            echo "NFTBAN_BACKUP_CAPACITY=NO_FIT — retaining only the mandatory recovery generation; add capacity" >&2
        fi
    else
        _keep=1
        echo "NFTBAN_BACKUP_CAPACITY=UNKNOWN (cost unreadable; retaining mandatory floor only)" >&2
    fi

    # Exact capacity policy: K=2 keeps own + boundary; K=1 keeps own only, so the boundary
    # joins the deletion set -- unless the batch bound is full, then it is DEFERRED (reported).
    local _del=("${_RBP_BATCH[@]}") _note=""
    if [[ -n "$_RBP_BOUNDARY" ]] && (( _keep == 1 )); then
        if (( ${#_del[@]} < _RBP_MAX_PRUNE_BATCH )); then _del+=("$_RBP_BOUNDARY"); else _note="+boundary_deferred_batch_bound"; fi
    fi
    if (( ${#_del[@]} == 0 )); then _rbp_emit NONE "nothing_to_prune$_note" 0 "$_keep"; return 0; fi

    # The live snapshot can never be a planned object: a collision means the path was re-entered.
    local _x
    for _x in "${_del[@]}" "$_RBP_BOUNDARY"; do
        [[ "$_x" == "$_newest" ]] && { _rbp_emit ABORTED own_snapshot_collision 0 "$_keep"; return 0; }
    done

    # Re-witness EVERY planned object (batch + boundary, whatever its role). Whole-batch abort.
    local _w _l _seen=0
    _w=$(_rbp_witness "${_RBP_BATCH[@]}" "$_RBP_BOUNDARY") || { _rbp_ms_into _t1; _vms=$(( _t1 - _t0 )); _rbp_emit ABORTED witness_unobservable 0 "$_keep" "$_vms"; return 0; }
    while IFS= read -r _l; do
        [[ -n "$_l" ]] || continue
        [[ "${_RBP_W[${_l%%|*}]:-}" == "$_l" ]] || { _rbp_ms_into _t1; _vms=$(( _t1 - _t0 )); _rbp_emit ABORTED witness_mismatch 0 "$_keep" "$_vms"; return 0; }
        _seen=$(( _seen + 1 ))
    done <<< "$_w"
    (( _seen == ${#_RBP_W[@]} )) || { _rbp_ms_into _t1; _vms=$(( _t1 - _t0 )); _rbp_emit ABORTED witness_incomplete 0 "$_keep" "$_vms"; return 0; }
    _rbp_ms_into _t1; _vms=$(( _t1 - _t0 ))

    # Mutate: oldest first (batch is name-sorted; the boundary, when included, is newest).
    local _removed=0 _st=DONE _why="pruned$_note"
    for _x in "${_del[@]}"; do
        [[ "${_x##*/}" =~ ^rebuild_[0-9]{8}_[0-9]{6}$ && "${_x%/*}" == "$_bk" ]] || { _st=PARTIAL; _why=namespace_recheck_failed; break; }
        if rm -rf -- "$_x" 2>/dev/null; then _removed=$(( _removed + 1 )); else _st=PARTIAL; _why=rm_failed; break; fi
    done
    _rbp_ms_into _t2; _mms=$(( _t2 - _t1 ))
    _rbp_emit "$_st" "$_why" "$_removed" "$_keep" "$_vms" "$_mms"
    return 0
}

# _rebuild_dispose_ordinary_success — v1.229.3 P0-2A.
#
#     NORMAL REBUILD MAY USE RECOVERY STATE, BUT MUST NOT TURN EVERY SUCCESSFUL
#     REBUILD INTO PERMANENT BACKUP HISTORY.
#
# An ordinary rebuild that SUCCEEDED has nothing left to roll back to, so retaining
# its recovery directory converts transactional safety material into permanent
# history -- ~93 generations/day/host on the maintenance cadence. This disposes of
# exactly that, and nothing else.
#
# It is NOT the legacy migration (0C, a one-time authority over the pre-0B
# population) and must never be implemented by calling it: conflating the two would
# make a one-time migration authority part of the ordinary lifecycle.
#
# Fail-closed. Disposal requires POSITIVELY reading TERMINAL_SUCCESS back from the
# state file, which also means a terminal write that failed leaves the artifact in
# place -- consistent with 0B, where a failed metadata write can never promote an
# artifact to disposable.
_rebuild_dispose_ordinary_success() {
    local _dir="$1" _st _base
    [[ -n "$_dir" && -d "$_dir" ]] || return 1
    _base=$(basename -- "$_dir")
    [[ "$_base" =~ ^rebuild_[0-9]{8}_[0-9]{6}$ ]] || return 1
    _st=$(_rebuild_tx_last_state "$_dir") || return 1
    # ONLY the ordinary successful path. ACTIVE, TERMINAL_FAILURE, malformed,
    # unknown, unreadable and observation failure all keep the artifact.
    [[ "$_st" == "TERMINAL_SUCCESS" ]] || return 1
    rm -rf -- "$_dir" 2>/dev/null || return 1
    return 0
}

# _rebuild_tx_is_terminal — FAIL-CLOSED eligibility read.
#
#     PENDING != COMPLETE      UNKNOWN != COMPLETE
#
# Returns 0 ONLY when a terminal value is positively observed. Absent, malformed,
# unknown, unreadable, still-ACTIVE and observation failure all return non-zero,
# so a caller that cannot prove termination must treat the artifact as active.
_rebuild_tx_is_terminal() {
    local _dir="$1" _last
    [[ -n "$_dir" && -r "$_dir/snapshot_state" ]] || return 1
    _last=$(sed -n 's/^tx_state=//p' "$_dir/snapshot_state" 2>/dev/null | tail -1)
    case "$_last" in
        TERMINAL_SUCCESS|TERMINAL_FAILURE) return 0 ;;
        *) return 1 ;;
    esac
}

# v1.229.3 P0-J — SHELL REBUILD JOINS THE CANONICAL nft SERIALIZATION AUTHORITY.
#
# internal/nftlock declares /run/nftban-writers/nft_operations.lock as "the canonical lock
# file for all nft operations" and states that Go and shell use the SAME file. The
# Go side honours it (daemon_reconciliation.go, opqueue/queue.go take
# AcquireExclusive; botguard/suspect.go takes AcquireShared). The shell rebuild did
# NOT: it mutated the kernel directly -- `nft delete table` and the atomic
# `nft -f "$load_conf"` -- while holding nothing, so a rebuild could interleave with
# daemon reconciliation and the OpQueue drain.
#
# This wrapper closes that gap by participating in the EXISTING authority. It is
# deliberately NOT a resurrection of cli/lib/nftban/lib/nft_lock.sh, which was
# deleted as an orphan in v1.167 PR-3 and is guarded against reintroduction by
# no_reintroduced_orphan_modules_v167_test.sh; no new lock path, module or
# migration-specific mechanism is introduced.
#
# Preconditions proven at v1.229.2 (b62ecf53) before writing this:
#   J1 canonical path  internal/nftlock/lock.go:44 (dir 0750 root:nftban, file 0640)
#   J2 semantics       flock LOCK_EX, canonical timeout constants.ReconciliationLockTimeout = 30s
#   J3 flock(1)        already a de-facto dependency: 13 shipped shell files invoke it,
#                      including this file's session-whitelist lock
#   J4 no recursion    every mutating helper reached from the core
#                      (_fw_restore_timed_set, _nftban_reconcile_feeds,
#                      _nftban_reconcile_geoban, _rebuild_rollback) acquires NO lock,
#                      and the rebuild never touches the session-whitelist lock, whose
#                      owner (installer/safety/session_whitelist.go) never takes nftlock
#                      -- so there is no nested acquisition and no ABBA ordering inversion.
#
# The wrapper is a SEPARATE function rather than a rename of the core: three existing
# guards bind to `_firewall_rebuild_core` and two extract its BODY, so the core keeps its
# name and only the two call sites move. The wrapper form guarantees release on EVERY exit
# path of a 731-line function with many `return` sites, without restructuring it. Uses fd 8: this file's
# session-whitelist critical sections use fd 9, and although those are subshell-scoped
# a distinct descriptor removes any doubt.
# =============================================================================
# v1.230.0 Gate 6R — REFUSAL PRODUCES A CONTRACT, NOT A SENTENCE
# =============================================================================
# ⛔ THE DEFECT THIS CLOSES (dns1, v1.229.13 -> v1.229.14, installer log):
#
#     [CMD] FAIL nftban firewall rebuild --install-context (exit=1)
#     stderr=ERROR: convergence already in progress — this rebuild was REFUSED.
#
# The convergence lock was held, so the rebuild was refused BEFORE any firewall
# mutation. Enforcement was unchanged. But refusal happens in the wrapper, ABOVE
# the core that owns result publication, so NO result record was published — and
# the installer, which treats a missing record as fatal by design, collapsed
# ABSENCE OF CONTRACT into FAILED_REBUILD.
#
#     REFUSED  the rebuild NEVER STARTED, the firewall was NOT modified
#     FAILED   the rebuild EXECUTED and failed
#     TIMEOUT  the rebuild EXECUTED and did not finish in budget
#
# These three must never collapse into one another. The fix is a MACHINE-READABLE
# refusal record; the stderr text above is kept for operators and is NOT an
# interface. ⛔ NOTHING MAY PARSE IT.

# _rebuild_optval <flag> "$@" — value of <flag> in the rebuild argv, or empty.
#
# The wrapper runs ABOVE the core's own option parser and must not duplicate it;
# it needs exactly two values (where to publish, and which operation this is) and
# reads only those. Unknown options stay the core's business.
_rebuild_optval() {
    local _want="$1"; shift
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "$_want" ]]; then printf '%s' "${2:-}"; return 0; fi
        shift
    done
    return 1
}

# _rebuild_write_execution_witness <path> <operation_id>
#
# ⛔ WHY A WITNESS EXISTS AT ALL: "no result record" has TWO root causes with
# OPPOSITE safety meanings —
#
#     the rebuild never started        -> the firewall was NOT touched
#     the rebuild started and aborted  -> the firewall MAY have been touched
#
# Reading both as FAILED_REBUILD is the same category error as the refusal defect.
# The witness is written ONLY after the convergence lock is HELD and immediately
# before the core is entered, so its PRESENCE proves execution began and its
# ABSENCE proves nothing downstream of the lock ran.
#
# ⛔ IT IS NOT A PROVISIONAL RESULT RECORD. It carries no disposition, is a
# different artifact from the result contract, and is never rewritten. The
# one-operation/one-final-record rule is untouched.
#
# It carries the operation id so the consumer can bind it to THIS operation
# instead of trusting a bare file's existence.
#     EXISTENCE IS NOT IDENTITY.
_rebuild_write_execution_witness() {
    local _path="${1:-}" _opid="${2:-}"
    [[ -n "$_path" ]] || return 0
    local _dir; _dir=$(dirname "$_path")
    mkdir -p "$_dir" 2>/dev/null || true
    printf 'operation_id=%s\n' "$_opid" > "$_path" 2>/dev/null || {
        # Non-fatal, and deliberately so: a witness that cannot be written makes the
        # consumer MORE conservative (execution not established -> retry required),
        # never less. It must not itself abort a rebuild that is about to run.
        echo "WARNING: could not write the rebuild execution witness ($_path)" >&2
        return 1
    }
    return 0
}

# _rebuild_have_emitter — is the single result emitter loaded in this shell?
#
# A PREDICATE, NOT A CALL SITE. The wrapper runs above the point where the core
# sources the classification library, so it must ask before it publishes. Kept as a
# named predicate so the structural guard that requires every emit site to be
# immediately terminal (tools/check-rebuild-result-authority.sh) sees exactly one
# emit site in this file's refusal path, not three textual matches.
_rebuild_have_emitter() {
    declare -f _rebuild_emit_result >/dev/null 2>&1
    return $?
}

# _rebuild_publish_refusal "$@" — publish the REFUSED contract for this operation.
#
# Runs in the wrapper, so the classification library the core normally sources has
# NOT been loaded yet; it is sourced here. If it cannot be sourced there is no
# emitter, and the caller is left with exactly the pre-v1.230.0 behaviour (rc only)
# rather than a half-formed record.
_rebuild_publish_refusal() {
    local _NFTBAN_REBUILD_RESULT_FILE _NFTBAN_REBUILD_OPERATION_ID _NFTBAN_REBUILD_CONTEXT
    _NFTBAN_REBUILD_RESULT_FILE=$(_rebuild_optval --result-file "$@") || _NFTBAN_REBUILD_RESULT_FILE=""
    [[ -n "$_NFTBAN_REBUILD_RESULT_FILE" ]] || return 0     # no contract requested
    _NFTBAN_REBUILD_OPERATION_ID=$(_rebuild_optval --operation-id "$@") || _NFTBAN_REBUILD_OPERATION_ID=""
    _NFTBAN_REBUILD_CONTEXT="runtime-required"
    _rebuild_is_update_lifecycle "$@" && _NFTBAN_REBUILD_CONTEXT="install-deferred"

    if ! _rebuild_have_emitter; then
        local _lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_rebuild_classify.sh"
        # ⛔ SOURCING MUST NOT CHANGE THE CALLER'S SHELL OPTIONS.
        # nftban_rebuild_classify.sh sets `-Eeuo pipefail` at FILE scope. The core can
        # live with that because it sources the library on its own execution path and
        # runs under it deliberately. The refusal path cannot: it returns non-zero by
        # design, and leaving errexit armed would make that `return 1` terminate the
        # CLI process at `_firewall_rebuild_serialized "$@"` in firewall_rebuild —
        # before its caller ever reads the exit status.
        #     A DIAGNOSTIC PATH MUST NOT REWRITE THE EXECUTION SEMANTICS AROUND IT.
        local _saved_opts; _saved_opts="$(set +o)"
        # shellcheck source=/dev/null
        [[ -f "$_lib" ]] && source "$_lib" 2>/dev/null
        eval "$_saved_opts" 2>/dev/null || true
    fi
    if ! _rebuild_have_emitter; then
        echo "WARNING: cannot publish the REFUSED result contract — classification library unavailable" >&2
        return 1
    fi

    # pre_status/post_status are read from the caller's scope by the emitter. A refusal
    # OBSERVED NEITHER, and must not imply it did.
    local pre_status="not-observed" post_status="not-observed"
    # modified=false / enforcement_unchanged=true are PROVEN here, not assumed: the
    # convergence lock was never acquired, so no code path that touches nft ran.
    _rebuild_emit_result "$RD_REFUSED" "$CR_CONVERGENCE_LOCK_HELD" "false" "false" "REFUSED_CONVERGENCE_LOCK" "false" "true"
    return $?
}

_firewall_rebuild_serialized() {
    # v1.234.0 RBLD: plan the update-history prune BEFORE the lock (population work never
    # runs under it). Plain rebuilds never prune and never plan.
    _RBP_STATUS=""
    if _rebuild_is_update_lifecycle "$@"; then _rebuild_prune_plan; fi
    # v1.238: canonical path in the root-only writers dir (+ one-release legacy lock below).
    local _nftlock_path
    _nftlock_path="$(nftban_root_lock_path nft_operations.lock)"
    # ⛔ v1.229.11 LANE 7: THE POLICY LIVES HERE TOO, OR IT DOES NOT EXIST.
    # Making nftban_plan_txn_begin fail-fast changed NOTHING for `firewall
    # rebuild`: this wrapper takes the SAME lock FIRST, and a 30s wait here means
    # a second operator still queues, still succeeds, and is still never told
    # they collided. Measured on lab2 AFTER the primitive was made fail-fast —
    # two concurrent rebuilds, A rc=0 B rc=0, generation 36 -> 38.
    #     A POLICY APPLIED AT THE INNER LOCK IS UNREACHABLE IF AN OUTER LOCK
    #     ALREADY DECIDED THE OUTCOME.
    #
    # Interactive CLI is fail-fast. Internal lifecycle may queue, but only by
    # SAYING SO: --install-context sets an explicit bounded wait, because a
    # package upgrade contending with a daemon reconciliation is not an operator
    # collision and must not fail the install.
    local _nftlock_wait="${NFTBAN_PLAN_LOCK_WAIT:-}"
    if [[ -z "$_nftlock_wait" ]] && _rebuild_is_update_lifecycle "$@"; then
        # Canonical constants.ReconciliationLockTimeout. Not an arbitrary value.
        _nftlock_wait="${NFTBAN_TIMEOUT_NFT_LOCK:-30}"
    fi

    nftban_root_lock_dir_ready
    if ! exec 8>>"$_nftlock_path"; then
        echo "ERROR: cannot open nft operations lock: $_nftlock_path" >&2
        echo "       The firewall was NOT modified." >&2
        return 1
    fi
    local _nftlock_got=0
    if [[ -n "$_nftlock_wait" ]]; then
        flock -w "$_nftlock_wait" 8 && _nftlock_got=1     # declared lifecycle policy
    else
        flock -n 8 && _nftlock_got=1                      # interactive: refuse now
    fi
    if (( _nftlock_got == 0 )); then
        # REFUSE, never proceed unserialized: a rebuild that cannot serialize could
        # interleave with reconciliation/OpQueue. Nothing has been mutated here.
        echo "ERROR: convergence already in progress — this rebuild was REFUSED." >&2
        echo "       Another nft operation (reconciliation, queue drain or rebuild) holds it." >&2
        echo "       The firewall was NOT modified; existing enforcement is unchanged." >&2
        exec 8>&-
        # ⛔ v1.230.0 Gate 6R: PUBLISH THE REFUSAL AS A CONTRACT. The three lines above
        # are for a human; the record below is the interface. Publication failure is
        # reported by the helper and leaves NO record, which the consumer already
        # treats fail-closed — it must not change the refusal verdict itself.
        _rebuild_publish_refusal "$@" || true
        # rc STAYS 1. A dedicated code is at most secondary here and would change the
        # rc-only consumers of `firewall rebuild` (service_control.sh, autoheal.sh)
        # in ways nothing in this lane has proven.
        #     THE CONTRACT IS THE AUTHORITY; rc IS PROCESS EVIDENCE.
        return 1
    fi
    # ⛔ v1.229.11 LANE 7: DECLARE THE HOLD. nftban_plan_txn_begin now takes this
    # SAME canonical lock at the transaction chokepoint, and this wrapper calls
    # into the transaction while already holding it on fd 8. Without this marker
    # the transaction would flock the same file against its own holder, block for
    # the full timeout, and REFUSE a rebuild that was already correctly
    # serialized — the recorded dual-lock failure shape.
    #     A LOCK THAT DEADLOCKS AGAINST ITS OWN HOLDER IS NOT SERIALIZATION.
    # EXPORTED because the lane converges modules via `nftban <mod> reload`
    # SUBPROCESSES, which own transactions of their own and must also stand down.
    export NFTBAN_NFTLOCK_HELD=1
    # v1.234.0 RBLD: O(1) population-stability check, BEFORE this rebuild creates its own
    # snapshot dir (which legitimately changes backup/).
    _rebuild_prune_parent_check

    # ⛔ v1.230.0 Gate 6R: THE EXECUTION BOUNDARY IS RECORDED HERE, AND ONLY HERE.
    # Past this line the rebuild has STARTED. Everything before it — including the
    # refusal above — provably touched nothing. See _rebuild_write_execution_witness.
    local _rebuild_witness
    _rebuild_witness=$(_rebuild_optval --execution-witness "$@") || _rebuild_witness=""
    if [[ -n "$_rebuild_witness" ]]; then
        local _rebuild_witness_opid
        _rebuild_witness_opid=$(_rebuild_optval --operation-id "$@") || _rebuild_witness_opid=""
        _rebuild_write_execution_witness "$_rebuild_witness" "$_rebuild_witness_opid" || true
    fi

    _REBUILD_SNAPSHOT_DIR=""
    _firewall_rebuild_core "$@"
    local _rebuild_rc=$?
    # v1.241 row 1281: no attempt leaves its convergence transaction open. A failed attempt that
    # returned without aborting made the next attempt in this shell (the immediate retry) refuse
    # with "a transaction is already open" (exit 7). Abort = only the uncommitted target
    # artifacts are removed; the committed generation is untouched.
    if [[ -n "${NFTBAN_PLAN_TARGET_GENERATION:-}" ]] && declare -f nftban_plan_txn_abort >/dev/null 2>&1; then
        echo "  rebuild: attempt ended (exit $_rebuild_rc) with convergence transaction ${NFTBAN_PLAN_TARGET_GENERATION} open: aborted" >&2
        nftban_plan_txn_abort || true
    fi

    # v1.229.3 0B — TERMINAL TRANSITION.
    #
    # This is the only point that executes after EVERY exit path of the core, so it
    # is structurally impossible to stamp terminal early: rollback and failure
    # classification both run inside the core and have already finished by the time
    # control returns here. That matters because
    #
    #     REBUILD_FAILED  !=  REBUILD_TRANSACTION_TERMINATED
    #
    # -- a forward rebuild that failed is not terminal until its rollback has
    # reached its own defined end.
    #
    # Recorded while the lock is still held, so no concurrent reader can observe a
    # half-transitioned artifact. A write failure here cannot promote the snapshot
    # to prunable: eligibility requires positively reading a terminal value.
    if [[ -n "${_REBUILD_SNAPSHOT_DIR:-}" ]]; then
        if [[ $_rebuild_rc -eq 0 ]]; then
            _rebuild_tx_state_write "$_REBUILD_SNAPSHOT_DIR" TERMINAL_SUCCESS || true
            # v1.229.3 P0-2A — ordinary no-history disposal.
            #
            # STRICTLY AFTER the terminal transition, and still under the lock. The
            # ordering is load-bearing: rollback runs INSIDE the core, so disposing
            # here cannot race it, and disposal re-reads TERMINAL_SUCCESS rather
            # than trusting the rc it just handled. Only the successful ordinary
            # path is disposed -- the failure branch below deliberately keeps its
            # artifact.
            if _rebuild_is_update_lifecycle "$@"; then
                # v1.229.3 P0-2B — UPDATE lifecycle: this generation is RETAINED as
                # recovery history rather than disposed, then history is bounded to
                # the policy max. Capacity (P0-3) may reduce 2 -> 1 under pressure
                # but never removes the mandatory floor.
                _rebuild_update_history_prune || true
            else
                _rebuild_dispose_ordinary_success "$_REBUILD_SNAPSHOT_DIR" || true
            fi
        else
            _rebuild_tx_state_write "$_REBUILD_SNAPSHOT_DIR" TERMINAL_FAILURE || true
            # No disposal on failure. TERMINAL_FAILURE != DELETABLE: proving that
            # would require the recovery contract to permit it, which is out of
            # P0-2A's scope.
        fi
    fi

    # Closing the descriptor releases the flock -- on success, validation failure,
    # rollback and every error return alike.
    # ⛔ v1.229.11 LANE 7: clear the hold marker WITH the descriptor. If it
    # outlived the lock, the next transaction in this process would believe an
    # ancestor still held it and converge UNSERIALIZED — a stale marker is worse
    # than no marker, because it fails open and says nothing.
    #     THE MARKER'S LIFETIME MUST EQUAL THE LOCK'S LIFETIME.
    exec 8>&-
    unset NFTBAN_NFTLOCK_HELD
    return "$_rebuild_rc"
}

_firewall_rebuild_core() {
    # v1.229.7 PR-3A: BUMP THE CONVERGENCE GENERATION FIRST.
    # Every root that re-renders must advance the binding, so any module plan
    # this run fails to re-resolve is left behind at an older generation and
    # reads as STALE -> UNKNOWN instead of as a usable expectation.
    #   EVERY TRANSACTION ROOT THAT RESOLVES A PLAN MUST PUBLISH THAT SAME PLAN.
    # ⛔ v1.229.11 LANE 6A: OPEN A TRANSACTION — DO NOT ADVANCE THE GENERATION.
    # This line used to be `nftban_plan_generation_bump`, which made generation
    # N+1 authoritative HERE, hundreds of lines before the module re-apply that
    # republishes the plan records. Every reader in between saw bound=N against
    # gen=N+1 and resolved UNKNOWN — a window entered on EVERY convergence, 453
    # seconds wide on srv3, and made permanent whenever the rebuild was killed.
    #     THE GENERATION IS COMMITTED AT THE END, OR NOT AT ALL.
    # ⛔ A REFUSED TRANSACTION MUST ABORT THE MUTATION. The `|| true` here was
    # inherited from the generation bump it replaced, where a failure was
    # genuinely non-fatal. For a transaction OPEN it is not: swallowing the
    # refusal let the whole convergence proceed with NO transaction open and NO
    # lock held — i.e. exactly the unserialized mutation lane 7 exists to prevent.
    #     AN ERROR-TOLERANT IDIOM INHERITED ACROSS A SEMANTIC CHANGE IS A DEFECT.
    # v1.228.5: whitelist convergence gate (see _nftban_whitelist_reconcile_and_verify)
    local _rebuild_whitelist_converged="true"
    # Rebuild nftables schema from scratch (keeps existing IPs in sets)
    # This is the correct way to fix corrupted schema
    #
    # v1.78.0: Safe transaction with PRE/POST validation and rollback
    # v1.47.0 DEPLOY-001: Atomic rebuild — validate BEFORE flushing
    # v1.47.0 DEPLOY-002: Detect .rpmnew files from RPM upgrades
    # v1.50.0: Template-based rebuild — render from .tpl, validate, atomic-write
    local force=false
    local quiet=false
    local use_new=false
    # v1.235 commit-confirm (row 486 section 4): --confirm[=SECONDS] arms an automatic rollback
    # BEFORE the load and publishes the boot projection only at confirm.
    local _cc_mode=false _cc_grace=""
    # v1.228.5: execution context for the durable whitelist reconcile. PASSED by the
    # caller, never inferred. The installer runs rebuild BEFORE services.StartDaemon
    # by design, and AddSessionWhitelist writes 00-session.conf AFTER that rebuild —
    # so a pre-daemon rebuild cannot truthfully verify the final configured whitelist.
    local _NFTBAN_REBUILD_CONTEXT="runtime-required"
    local _NFTBAN_REBUILD_RESULT_FILE="" _NFTBAN_REBUILD_OPERATION_ID=""
    # v1.192.1 PR-B: transition-health timing (ms epoch; harmless if date lacks %N).
    local _fth_t0; _fth_t0=$(date +%s%3N 2>/dev/null || echo 0)

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force|-f)
                force=true
                shift
                ;;
            --confirm)
                _cc_mode=true; shift ;;
            --confirm=*)
                _cc_mode=true; _cc_grace="${1#--confirm=}"; shift ;;
            --quiet|-q)
                quiet=true
                shift
                ;;
            --result-file)
                # v1.229.12 P12-A01: the CALLER allocates a unique per-operation path and
                # passes it in. ⛔ Never a fixed global path — a shared name reintroduces the
                # stale-result / concurrency hazards this project spent releases removing.
                _NFTBAN_REBUILD_RESULT_FILE="${2:-}"
                shift 2
                ;;
            --operation-id)
                _NFTBAN_REBUILD_OPERATION_ID="${2:-}"
                shift 2
                ;;
            --execution-witness)
                # v1.230.0 Gate 6R. CONSUMED BY THE WRAPPER, which writes the witness
                # once the convergence lock is held. Accepted (and ignored) here so the
                # core's parser does not reject an argv the wrapper legitimately reads.
                shift 2
                ;;
            --install-context)
                # v1.228.5: installer pre-daemon phase. Durable whitelist projection is
                # DEFERRED to services.SyncWhitelist (the sole installer convergence
                # authority, which runs after StartDaemon + AddSessionWhitelist).
                _NFTBAN_REBUILD_CONTEXT="install-deferred"
                shift
                ;;
            --use-new)
                # v1.47.0 DEPLOY-002: Prefer .rpmnew config over existing
                use_new=true
                shift
                ;;
            --help|-h)
                show_rebuild_help
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    # ⛔ v1.229.11: OPENS ONLY AFTER ARGUMENTS ARE PARSED — see firewall_reload.
    # A transaction above the parser makes `--help` return rc=7 instead of help.
    #     HELP MUST BE INERT — NO LOCK, NO TRANSACTION, NO RUNTIME STATE.
    if declare -f nftban_plan_txn_begin >/dev/null 2>&1; then
        nftban_plan_txn_begin ddos portscan || return 7
    fi

    [[ "$quiet" == "false" ]] && echo "Rebuilding NFTBan firewall schema..."

    # v1.96: Load rebuild failure classification library
    local _classify_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_rebuild_classify.sh"
    if [[ -f "$_classify_lib" ]]; then
        # shellcheck source=/dev/null
        source "$_classify_lib" 2>/dev/null || true
    fi
    # Reset classification state for this rebuild
    if declare -f _rebuild_classify_reset &>/dev/null; then
        _rebuild_classify_reset
    fi

    # v1.241 BUG-HEALTH-FIX-CHOWNS-ROOT-BOOT-CONTENT-STATE: a host where a pre-v1.241 health fix
    # re-owned /run/nftban/boot-content.state fails every rebuild (and so every upgrade) on
    # VAL-BOOT-002 until a reboot. Replace that untrusted record fail-closed BEFORE the PRE/POST
    # validation: the validator then passes only on kernel evidence (lib/boot_projection.sh).
    # No-op when the file is absent or root-owned.
    if declare -F nftban_boot_content_state_repair >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/boot_projection.sh" 2>/dev/null; then
        if [[ "$quiet" == "false" ]]; then
            nftban_boot_content_state_repair || true
        else
            nftban_boot_content_state_repair quiet || true
        fi
    fi

    # v1.78.0: PRE-REBUILD VALIDATION — Capture state before changes
    local pre_state pre_status pre_chains
    [[ "$quiet" == "false" ]] && echo "  [PRE] Capturing pre-rebuild state..."
    pre_state=$(_rebuild_get_validator_state)
    pre_status="${pre_state%%:*}"
    pre_chains="${pre_state##*:}"
    [[ "$quiet" == "false" ]] && echo "    PRE state: $pre_status (chains: $pre_chains)"

    # Step 0: Create full snapshot for rollback (v1.78.0)
    local backup_dir="/var/lib/nftban/backup"
    mkdir -p "$backup_dir" || return 1
    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)
    local snapshot_dir="$backup_dir/rebuild_$timestamp"
    # v1.229.3 0B: published so the serialization wrapper -- which is the only place
    # that runs after EVERY exit path of this function, rollback included -- can
    # record the terminal transition. Set before the capture attempt so a rebuild
    # that aborts at the snapshot gate is still stamped terminal.
    _REBUILD_SNAPSHOT_DIR="$snapshot_dir"

    [[ "$quiet" == "false" ]] && echo "  [0/12] Creating full ruleset snapshot..."
    # v1.228.10 PR-1 (A2) — INV-P0-01: the snapshot is a HARD GATE. A rebuild that
    # cannot prove it captured a restorable snapshot must abort BEFORE it mutates
    # the firewall, because the rollback lane it would depend on has nothing to
    # restore from. The previous `|| true` made a failed capture indistinguishable
    # from a successful one. Nothing has been mutated at this point in the rebuild.
    local _snap_rc=0
    _rebuild_snapshot_full "$snapshot_dir" >/dev/null || _snap_rc=$?
    if [[ $_snap_rc -ne 0 ]]; then
        local _snap_why="unknown"
        if [[ -r "$snapshot_dir/snapshot_state" ]]; then
            _snap_why=$(sed -n 's/^reason=//p' "$snapshot_dir/snapshot_state" 2>/dev/null | head -1)
        fi
        echo "ERROR: rollback snapshot could not be captured — rebuild ABORTED" >&2
        echo "       reason: ${_snap_why:-unknown}" >&2
        echo "       The firewall was NOT modified; existing enforcement is unchanged." >&2
        echo "       Snapshot dir: $snapshot_dir" >&2
        # INV-P0-05: the failure must be recorded truthfully and must not be
        # retried (SNAPSHOT_FAILED is a never-retry class, internal/rebuild/policy.go).
        # The operation failed; system health is whatever it was before — no
        # rollback ran and nothing was destroyed, so this is never FAILED_FATAL.
        if declare -f _rebuild_marker_write &>/dev/null; then
            local _snap_result="$OR_FAILED_DEGRADED"
            if [[ "$pre_status" == "protected" || "$pre_status" == "idle" || "$pre_status" == "converging" ]]; then
                _snap_result="$OR_FAILED_RECOVERED"
            fi
            _rebuild_marker_write "$FC_SNAPSHOT_FAILED" "$_snap_result" "$snapshot_dir" "$pre_status"
        fi
        return 1
    fi

    # v1.228.10 A3-DIR — INV-P0-03/04: a SECOND hard gate, same doctrine as the
    # snapshot gate above. The rebuild recreates the nftban table wholesale and
    # repopulates the whitelist sets from the durable source, so if that source
    # cannot be READ the rebuild would render an EMPTY whitelist as though the
    # operator had configured one. Verifying after the fact is too late: the set
    # is already empty by then.
    #
    #   OBSERVATION FAILURE MUST NEVER BE INTERPRETED AS DESIRED SECURITY STATE EMPTY.
    #
    # MEASURED on lab4 (real RPM v1.228.9): a dangling symlink at whitelist.d made
    # the rebuild flush whitelist_ipv4 to EMPTY -- losing 127.0.0.1 and the host's
    # own address -- and still exit 0 reporting the reconcile "verified".
    #
    # A legitimately ABSENT whitelist.d is NOT caught here: absence is the
    # first-install shape and is data, matching internal/whitelist/loader.go and
    # TestA3_AbsentWhitelistDir_IsEmptyNotError. Only present-but-unenumerable aborts.
    if declare -f _nftban_wl_dir_status &>/dev/null && ! _nftban_wl_dir_status; then
        echo "ERROR: durable whitelist source could not be read — rebuild ABORTED" >&2
        echo "       path: ${_NFTBAN_WHITELIST_CONF_DIR:-/etc/nftban/whitelist.d}" >&2
        echo "       The desired whitelist is UNKNOWN, not empty. Rebuilding now would" >&2
        echo "       project an empty whitelist over your effective one." >&2
        echo "       The firewall was NOT modified; the effective whitelist is preserved." >&2
        if declare -f _rebuild_marker_write &>/dev/null; then
            local _wl_result="$OR_FAILED_DEGRADED"
            if [[ "$pre_status" == "protected" || "$pre_status" == "idle" || "$pre_status" == "converging" ]]; then
                _wl_result="$OR_FAILED_RECOVERED"
            fi
            _rebuild_marker_write "${FC_SNAPSHOT_FAILED:-SNAPSHOT_FAILED}" "$_wl_result" "$snapshot_dir" "$pre_status"
        fi
        return 1
    fi
    [[ "$quiet" == "false" ]] && echo "    Snapshot: $snapshot_dir"
    # v1.229.3 0B: a snapshot now exists and its owning rebuild is in flight.
    _rebuild_tx_state_write "$snapshot_dir" ACTIVE || true

    # Step 1: Backup current IPs from sets (preserve bans/whitelist)
    [[ "$quiet" == "false" ]] && echo "  [1/12] Backing up current sets..."
    # v1.229.3 P0-2A — the four {white,black}list_ipv{4,6}_$timestamp.txt dumps that
    # used to be written here are REMOVED. They were write-only: nothing read them
    # back. Rollback consumes <snapshot_dir>/ruleset.nft and snapshot_state
    # (_rebuild_rollback), never these; no restore path, support bundle or forensic
    # contract referenced them. Four files per rebuild at the 15-minute cadence is
    # ~370/day/host of data with no consumer, so the writer is stopped rather than
    # given retention. The live sets remain fully recoverable from ruleset.nft,
    # which is a COMPLETE host ruleset.

    # v1.50.0: Template-based rebuild architecture
    # Source: /usr/lib/nftban/templates/nftables.conf.tpl (package-owned template)
    # Target: /etc/nftban/nftables.conf (rendered, boot-safe live config)
    local nftban_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftables.conf"
    local template_file="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/templates/nftables.conf.tpl"
    local rpmnew_conf="${nftban_conf}.rpmnew"
    local tmp_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/.nftables.conf.tmp"
    local source_file=""

    # Determine source: --use-new → .rpmnew, else template, else legacy fallback
    if [[ "$use_new" == "true" && -f "$rpmnew_conf" ]]; then
        [[ "$quiet" == "false" ]] && echo "  [INFO] Using new config from $rpmnew_conf (--use-new)"
        source_file="$rpmnew_conf"
    elif [[ -f "$template_file" ]]; then
        source_file="$template_file"
    else
        # Legacy migration: template not installed yet (pre-v1.50.0 package)
        if [[ -f "$nftban_conf" ]]; then
            if grep -qE '__SSH_PORT__|__CT_LIMIT_' "$nftban_conf" 2>/dev/null; then
                echo "WARNING: [COMPAT] Using live config as template source — run 'dnf reinstall nftban' to install template" >&2
                source_file="$nftban_conf"
            else
                # Pre-v1.49.0 hardcoded config, no placeholders → load directly
                [[ "$quiet" == "false" ]] && echo "  [INFO] Pre-template config detected, loading directly"
                source_file=""
            fi
        else
            echo "ERROR: Template not found: $template_file — reinstall nftban package" >&2
            return 1
        fi
    fi

    # .rpmnew advisory warning (when not using --use-new)
    if [[ "$use_new" != "true" && -f "$rpmnew_conf" ]]; then
        echo "" >&2
        echo "WARNING: New config available at $rpmnew_conf" >&2
        echo "  RPM upgrade created a new config but your existing one was modified." >&2
        echo "  Options:" >&2
        echo "    1. Review and merge: diff $nftban_conf $rpmnew_conf" >&2
        echo "    2. Use new config:   nftban firewall rebuild --use-new" >&2
        echo "" >&2
    fi

    # Render: substitute placeholders → temp file → validate → atomic write
    [[ "$quiet" == "false" ]] && echo "  [2/12] Rendering schema from template..."
    local load_conf="$nftban_conf"

    if [[ -n "$source_file" ]]; then
        if grep -qE '__SSH_PORT__|__CT_LIMIT_' "$source_file" 2>/dev/null; then
            # v1.241 C4 (row 1287): a refused render (e.g. an invalid forward row, named on
            # stderr above) stops here; it used to continue and fail at the dry-run naming a
            # missing temp file instead of the cause. No kernel mutation.
            if ! _firewall_substitute_placeholders "$source_file" "$tmp_conf"; then
                echo "ERROR: schema render REFUSED (cause above) — existing firewall preserved" >&2
                rm -f "$tmp_conf"; return 1
            fi
            [[ "$quiet" == "false" ]] && echo "    Substituted placeholders (SSH port + CT limits)"
        else
            cp "$source_file" "$tmp_conf"
        fi

        # v1.192.1 (D-V192-RESIDUAL-REBUILD-DROP): complete the service-port sets
        # INSIDE the atomic load (config authority). FAIL-CLOSED — if the
        # effective-port render fails we ABORT before nft -f and preserve the
        # existing firewall; we MUST NOT apply skeletal {SSH,80,443} sets (that
        # is the exact residual bug class). No silent skeletal success path.
        if ! _firewall_complete_service_ports "$tmp_conf"; then
            echo "ERROR: effective service-port render FAILED — existing firewall preserved (refusing skeletal apply)!" >&2
            # v1.228.5: do NOT append a remediation that names the wrong subject. When
            # the cause is a missing interpreter the callee has already reported it
            # precisely; repeating "ensure nftban-core is present and SSH port is
            # detectable" here sent operators after entirely the wrong thing.
            if command -v perl >/dev/null 2>&1; then
                echo "  Fix: ensure ${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core is present and SSH port is detectable, then retry: nftban firewall rebuild" >&2
            else
                echo "  Fix: install the missing 'perl' interpreter (EL: dnf install perl-interpreter), then retry: nftban firewall rebuild" >&2
            fi
            # PREVALIDATION_FAILED-class: no kernel mutation, no recovery marker.
            rm -f "$tmp_conf"
            return 1
        fi

        # Validate rendered config BEFORE writing to live config
        [[ "$quiet" == "false" ]] && echo "  [3/12] Validating new schema (dry-run)..."
        local validate_output
        if ! validate_output=$(_fw_nft_stdin "$tmp_conf" nft -c -f - 2>&1); then   # stdin only: v1.241 row 1281 (iptables_t)
            echo "ERROR: Schema validation FAILED — existing firewall preserved!" >&2
            echo "  Source: $source_file" >&2
            echo "  Error:  $validate_output" >&2
            echo "" >&2
            echo "  Fix the config file and retry: nftban firewall rebuild" >&2
            # v1.96: PREVALIDATION_FAILED — no kernel mutation, no recovery marker (INV-RR-005)
            rm -f "$tmp_conf"
            return 1
        fi
        [[ "$quiet" == "false" ]] && echo "    Schema validation: PASSED"

        # Atomic write: mv on same filesystem = atomic.
        # v1.228.5: publication ALSO has to establish the canonical SELinux type —
        # the rename preserves the temp file's inherited nftban_conf_t, which the
        # distro nftables.service (iptables_t) cannot read. Failure is fatal here:
        # applying a ruleset the system service cannot subsequently load would leave
        # the host firewall-less after the next boot with no visible error.
        if ! _firewall_publish_conf "$tmp_conf" "$nftban_conf"; then
            echo "ERROR: rendered ruleset could not be published — existing firewall preserved!" >&2
            rm -f "$tmp_conf" 2>/dev/null || true
            return 1
        fi
        load_conf="$nftban_conf"
    else
        # No template, no placeholders — validate live config directly
        [[ "$quiet" == "false" ]] && echo "  [3/12] Validating schema (dry-run)..."
        local validate_output
        if ! validate_output=$(_fw_nft_stdin "$load_conf" nft -c -f - 2>&1); then   # stdin only: v1.241 row 1281 (iptables_t)
            echo "ERROR: Schema validation FAILED — existing firewall preserved!" >&2
            echo "  Config: $load_conf" >&2
            echo "  Error:  $validate_output" >&2
            echo "" >&2
            echo "  Fix the config file and retry: nftban firewall rebuild" >&2
            # v1.96: PREVALIDATION_FAILED — no kernel mutation, no recovery marker (INV-RR-005)
            return 1
        fi
        [[ "$quiet" == "false" ]] && echo "    Schema validation: PASSED" || true
    fi

    # Step 4: Classify and clean ghost tables (PR26.6 / 6A).
    # TAKEOVER-PRESERVES-NON-NFTBAN-AUTHORITY-001 — replaces prior
    # allowlist-sweep that silently deleted operator-retained tables
    # such as `inet ssh_safety`. Default policy is WARN-and-preserve
    # for OPERATOR_SAFETY; only EXTERNAL_AUTHORITY_GHOST is deleted.
    [[ "$quiet" == "false" ]] && echo "  [4/12] Classifying nft tables (preserve operator safety)..."
    local _classify_lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_table_classify.sh"
    if [[ -f "$_classify_lib" ]]; then
        # shellcheck source=/dev/null
        source "$_classify_lib" 2>/dev/null || true
    fi

    local ALL_TABLES
    ALL_TABLES=$(nft list tables 2>/dev/null || true)

    while IFS= read -r table_line; do
        [[ -z "$table_line" ]] && continue
        local TABLE_SPEC="${table_line#table }"
        local _class=""
        if declare -f nftban_classify_table_line &>/dev/null; then
            _class="$(nftban_classify_table_line "$table_line")"
        fi
        case "$_class" in
            "$TC_EXTERNAL_AUTHORITY_GHOST")
                # v1.228.11 (OPEN_FIREWALL_REBUILD_DELETES_POPULATED_FOREIGN_NFT_TABLES):
                # identity is NOT ownership. This branch previously deleted on the
                # name classification alone, so `nftban firewall rebuild` destroyed
                # a POPULATED operator-owned table (rc=0, no install, no takeover,
                # no CSF) — isolated to this exact nft invocation by command-boundary
                # tracing. Content now gates the delete, matching the Go
                # CleanGhostTables posture and nftban_cleanup_ghost_tables.
                local _cclass="$TC_CONTENT_UNREADABLE"
                if declare -f nftban_table_content_class &>/dev/null; then
                    _cclass="$(nftban_table_content_class "${TABLE_SPEC%% *}" "${TABLE_SPEC#* }")"
                fi
                case "$_cclass" in
                    "$TC_CONTENT_EMPTY")
                        if nftban_nft_write delete table "$TABLE_SPEC" 2>/dev/null; then
                            [[ "$quiet" == "false" ]] && echo "    Deleted external-authority ghost table: $TABLE_SPEC (empty skeleton)" || true
                        fi
                        ;;
                    "$TC_CONTENT_POPULATED")
                        echo "    WARNING: Populated '$TABLE_SPEC' NOT removed — foreign or unattributed ownership." >&2
                        echo "             Remove deliberately if unwanted: nft delete table $TABLE_SPEC" >&2
                        ;;
                    "$TC_CONTENT_UNREADABLE")
                        echo "    WARNING: Could not classify '$TABLE_SPEC' — PRESERVED; cleanup safety UNVERIFIED." >&2
                        ;;
                    *) : ;;
                esac
                ;;
            "$TC_OPERATOR_SAFETY")
                # PR26.6 invariant — preserve operator-retained tables.
                # Emit warning to stderr so it lands in install logs.
                echo "WARNING: preserving non-nftban operator table: $TABLE_SPEC (TAKEOVER-PRESERVES-NON-NFTBAN-AUTHORITY-001)" >&2
                ;;
            "$TC_NFTBAN_OWNED"|"$TC_KERNEL_DEFAULT")
                # nftban-owned: flushed in step 5 below.
                # kernel default (ip raw / ip6 raw): preserve silently.
                : ;;
            *)
                # Classifier unavailable (lib missing) — preserve, do
                # not silently delete. Better to leave a foreign table
                # than to wipe operator state.
                echo "WARNING: table classifier unavailable; preserving: $TABLE_SPEC" >&2
                ;;
        esac
    done < <(printf '%s\n' "$ALL_TABLES" 2>/dev/null)

    # Step 5: Atomic load (safe — we validated above).
    # V-NFT-REBUILD-ATOMICITY: the rendered $load_conf self-resets within a
    # SINGLE transaction — it begins with `table ip/ip6 nftban { }` (idempotent
    # create) then `delete table ip/ip6 nftban` (clears any orphan chains/sets)
    # then the full table definition. `nft -f` applies the whole file as ONE
    # atomic transaction, so packets never observe an empty/partial active
    # ruleset. The prior standalone `nft flush table ip/ip6 nftban` here emptied
    # the live table in a SEPARATE transaction before this reload, opening a
    # fail-CLOSED drop window (D-NFTBAN-REBUILD-FLUSH-WINDOW: input chain
    # collapsed to policy-drop with no accepts, 19→1 rules, until the reload
    # completed). Do NOT reintroduce a standalone flush/delete of the active
    # nftban table before this load — see scripts/ci/check-nft-atomicity.sh.
    [[ "$quiet" == "false" ]] && echo "  [5/12] Loading new schema (atomic single transaction)..."

    if [[ "$_cc_mode" == "true" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh" || { echo "ERROR: commit-confirm engine not available" >&2; return 1; }
        [[ -n "$_cc_grace" ]] || _cc_grace="$(cc_grace_default)"
        if ! [[ "$_cc_grace" =~ ^[0-9]+$ && "$_cc_grace" -ge 30 ]]; then
            echo "ERROR: --confirm=SECONDS must be an integer >= 30" >&2; return 1
        fi
        cc_apply_begin "$_cc_grace" || return 1
    fi
    # v1.236 Stage 2 step A: the schema AND the set contents in ONE transaction
    # (_fw_atomic_load) — the schema alone loaded every ban/feed set empty and the
    # restore steps below refilled them seconds later (lab2 2026-10-22: banned sources
    # admitted during rebuild). Steps 6-12 stay; they are now idempotent top-ups.
    local _al_rc=0
    _fw_atomic_load "$load_conf" "$quiet" || _al_rc=$?
    if [[ $_al_rc -eq 3 ]]; then
        # Refused before any change (oversized / memory / content error): same class as
        # a pre-validation failure — nothing mutated, no recovery marker.
        echo "ERROR: rebuild refused before any change — existing firewall preserved" >&2
        [[ "$_cc_mode" == "true" ]] && cc_apply_abort
        return 1
    fi
    if [[ $_al_rc -ne 0 ]]; then
        echo "ERROR: Failed to load NFTBan schema from $load_conf (atomic load rc=$_al_rc: 1=rejected, kernel unchanged; 2=outcome unknown)" >&2
        [[ "$_cc_mode" == "true" ]] && cc_apply_abort
        echo "Try: nftban firewall reset --force" >&2
        # v1.96: APPLY_FAILED — validated config failed to load (may be transient)
        if declare -f _rebuild_marker_write &>/dev/null; then
            _rebuild_marker_write "$FC_APPLY_FAILED" "$OR_FAILED_DEGRADED" "$snapshot_dir" "degraded"
        fi
        return 1
    fi

    # Step 6: Re-sync system whitelist
    [[ "$quiet" == "false" ]] && echo "  [6/12] Re-syncing system whitelist..."
    nftban whitelist sync >/dev/null 2>&1 || true

    # Step 6b (v1.193.0 BUG-REBUILD-DROPS-MANUAL-WHITELIST): the atomic load above
    # recreated the whitelist_* sets and `nftban whitelist sync` re-applies only
    # auto-detected SYSTEM IPs — NOT the durable manual whitelist.d entries
    # (operator `--static` admin IPs, e.g. 99-manual.conf) or manual blacklist
    # entries. Without this, an explicit `firewall rebuild` dropped manual
    # whitelist.d IPs from the live set until the next periodic sync (a transient
    # lockout window that breaks the WL-STATIC durability promise). Reconcile them
    # now via the daemon LoadWhitelists/LoadBlacklists path — the SAME core
    # `sync --quick` (whitelist/blacklist only, no feeds/geoban) that firewall_reload
    # uses (Step 3b), so rebuild and reload converge. No-op if the core binary is
    # unavailable. Does NOT touch system/trust whitelist behaviour or feed/geoban.
    # v1.228.5 BUG-REBUILD-DISCARDS-FAILED-WHITELIST-RECONCILE: rc and stderr are NO
    # LONGER discarded. A rebuild that cannot project the durable whitelist.d layer —
    # which includes the ACTIVE ADMIN SSH IP in 00-session.conf — must NOT report
    # success. The daemon may legitimately be transitioning during a package upgrade,
    # so a bounded retry is allowed before failing visibly.
    # Mode is PASSED by the caller (see _NFTBAN_REBUILD_CONTEXT), never inferred from
    # `systemctl is-active` — an operator-stopped daemon and a not-yet-started daemon
    # look identical and mean opposite things.
    [[ "$quiet" == "false" ]] && echo "    Reconciling durable whitelist.d/blacklist.d entries..."
    local _wl_mode="${_NFTBAN_REBUILD_CONTEXT:-runtime-required}"
    local _wl_budget=30
    [[ "$_wl_mode" == "install-deferred" ]] && _wl_budget=0
    _nftban_whitelist_reconcile_and_verify "$_wl_mode" "$_wl_budget" "$quiet"
    case $? in
        0) _rebuild_whitelist_converged="true" ;;
        2) _rebuild_whitelist_converged="deferred" ;;   # installer owns convergence
        *) _rebuild_whitelist_converged="false" ;;
    esac

    # Step 6c (v1.235 PORT-ALLOW-NOT-REPLAYED-AFTER-REBUILD): the atomic load
    # recreated port_allow_{tcp,udp}_{ipv4,ipv6} EMPTY, and nothing re-read
    # access.d/port_allow.conf, so every per-IP `port allow` grant on a non-SSH
    # port was lost (measured lab3 2026-10-03: absent after rebuild and still absent
    # 17 min later across maintenance and watchdog). Replay the live grants now with
    # their REMAINING lifetime. A failure is reported, never hidden; the maintenance
    # cycle replays again within 15 minutes.
    if declare -F nftban_port_allow_replay >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_port_allow.sh" 2>/dev/null; then
        local _pa_out="" _pa_rc=0
        _pa_out=$(nftban_port_allow_replay 2>&1) || _pa_rc=$?
        [[ "$quiet" == "false" ]] && echo "    ${_pa_out}"
        [[ $_pa_rc -eq 1 ]] && echo "    WARNING: some per-IP port grants were not re-applied (${_pa_out}); maintenance retries within 15 min" >&2
    else
        echo "    WARNING: port-allow replay library missing; per-IP port grants NOT re-applied" >&2
    fi

    # Step 7 (L2a, v1.236): blacklist + blacklist_manual hold detector TTL bans
    # (LoginMon/Portscan/DDoS/Suricata + manual). Until v1.235 this step restored them from
    # the pre-rebuild snapshot after a schema-only load; the atomic load now carries them.
    # v1.236 (design §9.1a): the atomic load in step 5 already carried every live timed and
    # kernel-only ban, read under the write boundary. Re-adding from the step-0 snapshot here
    # would RESURRECT an IP unbanned during the rebuild, so step 7 no longer restores: it
    # counts the same sets in the kernel after the load (the L2c detector below).
    [[ "$quiet" == "false" ]] && echo "  [7/12] Checking blacklist + manual bans after the atomic load..."
    local _rs_total=0 _bl_before=0 _n _rs_unread=0 _bl_unknown=0 _bl_note=""
    local _set _fam _dump
    for _set in blacklist_ipv4 blacklist_ipv6 blacklist_manual_ipv4 blacklist_manual_ipv6; do
        case "$_set" in
            *_ipv4) _fam="ip nftban" ;;
            *_ipv6) _fam="ip6 nftban" ;;
        esac
        _dump="$snapshot_dir/sets/${_set}.nft"
        # L2c: pre-rebuild element count (from the snapshot) = "had bans before".
        # A dump that could not be taken is UNKNOWN, never 0 (v1.241 row 1289 A1).
        if [[ -e "$_dump.unread" ]]; then
            _bl_unknown=$((_bl_unknown + 1))
        else
            _bl_before=$((_bl_before + $(_fw_count_dump_elems "$_dump")))
        fi
        # A failed read is UNKNOWN, never "0 elements" (it must not raise the empty alarm).
        # shellcheck disable=SC2086  # $_fam is "<family> <table>"
        # v1.241 row 1281: nft writes a pipe; the shell writes the file (nft in iptables_t may not).
        if nft list set $_fam "$_set" 2>/dev/null | cat > "$snapshot_dir/sets/${_set}.after.nft"; then
            _n=$(_fw_count_dump_elems "$snapshot_dir/sets/${_set}.after.nft")
            _rs_total=$((_rs_total + _n))
        else
            _rs_unread=$((_rs_unread + 1))
        fi
    done
    if [[ "$_rs_unread" -gt 0 ]]; then
        echo "    WARNING: $_rs_unread blacklist set(s) could not be read after the load — count UNKNOWN" >&2
    fi
    [[ "$quiet" == "false" ]] && echo "    Blacklist after load: $_rs_total elements in readable sets (had $_bl_before before$([[ $_bl_unknown -gt 0 ]] && echo ", $_bl_unknown set(s) UNKNOWN: snapshot dump failed"))"

    # L2c (TRANSITION-FAIL-OPEN-UNOBSERVED): if the blacklist held bans before the
    # rebuild but is completely empty after restore, a fail-open window persisted —
    # record it as a harm-keyed CRITICAL in the transition-health counter (the
    # function self-guards before>0). With L2a working this should never fire; it is
    # a regression detector for any future break of the snapshot-restore path.
    # An UNKNOWN before-count with an empty blacklist after is not proof of "no harm": it is
    # recorded as the same CRITICAL (v1.241 row 1289 A1), never suppressed.
    if [[ "$_rs_unread" -eq 0 && "$_bl_before" -gt 0 && "$_rs_total" -eq 0 ]]; then
        _bl_note="$_bl_before"
    elif [[ "$_rs_unread" -eq 0 && "$_bl_unknown" -gt 0 && "$_rs_total" -eq 0 ]]; then
        _bl_note="unknown"
    fi
    if [[ -n "$_bl_note" ]]; then
        local _fth_helper="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_firewall_transition_health.sh"
        if [[ -f "$_fth_helper" ]]; then
            # shellcheck source=/dev/null
            source "$_fth_helper" 2>/dev/null || true
            declare -f fth_note_blacklist_empty >/dev/null 2>&1 && fth_note_blacklist_empty "$_bl_note" || true
        fi
        [[ "$quiet" == "false" ]] && echo "    WARNING: blacklist empty after rebuild (had $_bl_note before) — recorded transition-health CRITICAL"
    fi

    # Step 8 (v1.50.1): Re-apply DDoS protection if enabled
    # Preflight: module re-enable requires daemon IPC. If daemon is down
    # (e.g. start-limit-hit from update cycles), attempt recovery first.
    # Without this, module commands fail silently and POST validation sees
    # missing chains → DEGRADED → installer treats as FAILED.
    [[ "$quiet" == "false" ]] && echo "  [8/12] Re-applying protection modules..."
    if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
        [[ "$quiet" == "false" ]] && echo "    Daemon not running — attempting recovery..."
        # Clear start-limit-hit then try to start (v1.242: or activate it through its socket)
        if declare -F nftban_daemon_start >/dev/null 2>&1; then
            nftban_daemon_start 2>/dev/null || true
        else
            systemctl reset-failed nftband.service 2>/dev/null || true
            systemctl reset-failed nftband.socket 2>/dev/null || true
            systemctl start nftband.service 2>/dev/null || true
        fi
        sleep 2
        if systemctl is-active --quiet nftband.service 2>/dev/null; then
            [[ "$quiet" == "false" ]] && echo "    Daemon recovered — proceeding with module re-enable"
        else
            echo "    WARNING: Daemon still down — module re-enable will fail." >&2
            echo "    Module chains will be absent. POST validation may report DEGRADED." >&2
            echo "    After install: systemctl reset-failed nftband && systemctl start nftband" >&2
            # v1.96: Track daemon-down for failure classification
            declare -f _rebuild_classify_daemon_down &>/dev/null && _rebuild_classify_daemon_down
        fi
    fi
    # v1.228.7: canonical effective-config authority (base main.conf + .local
    # override), replacing a .local-ONLY read that skipped re-apply on hosts
    # with DDOS_ENABLED="true" in main.conf.
    # v1.229.12 B-LANE: one bounded evidence record per rebuild, opened before the first
    # module re-apply so a failure at ANY step is attributable to a named command.
    _REBUILD_MODULE_EVIDENCE=$(_rebuild_module_evidence_file)
    if [[ -n "$_REBUILD_MODULE_EVIDENCE" ]]; then
        {
            echo "# nftban module re-apply evidence"
            echo "rebuild_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            echo "host=$(hostname -s 2>/dev/null)"
            echo "nftban_version=$(cat "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/VERSION" 2>/dev/null || echo UNKNOWN)"
            echo "# Module chains exist ONLY after these steps succeed. A rebuild whose base"
            echo "# ruleset loaded fine but whose module re-apply failed leaves the live"
            echo "# topology at the 6 BASE chains, which post-rebuild validation correctly"
            echo "# reports as degraded. Without this record the CAUSE of that is unknowable."
            echo
        } > "$_REBUILD_MODULE_EVIDENCE" 2>/dev/null
    fi

    local _ddos_enabled="false"
    nftban_module_effective_enabled ddos DDOS_ENABLED && _ddos_enabled="true"
    if [[ "$_ddos_enabled" == "true" ]]; then
        [[ "$quiet" == "false" ]] && echo "    DDoS protection: re-applying..."
        if _rebuild_run_module_reapply ddos "DDoS"; then
            declare -f _rebuild_classify_module_result &>/dev/null && _rebuild_classify_module_result "ddos" "$MR_OK"
        else
            [[ "$quiet" == "false" ]] && echo "    Warning: DDoS reload failed. Run: nftban ddos reload" || true
            declare -f _rebuild_classify_module_result &>/dev/null && _rebuild_classify_module_result "ddos" "$MR_FAILED"
        fi
    fi

    # Step 9 (v1.50.1): Re-apply portscan if enabled
    [[ "$quiet" == "false" ]] && echo "  [9/12] Re-applying portscan detection..."
    # v1.228.7: canonical effective-config authority (fixes the case the old
    # .local-then-main read could not express: main=true + .local=false = off).
    local _portscan_enabled="false"
    nftban_module_effective_enabled portscan PORTSCAN_ENABLED && _portscan_enabled="true"
    if [[ "$_portscan_enabled" == "true" ]]; then
        if _rebuild_run_module_reapply portscan "Portscan"; then
            declare -f _rebuild_classify_module_result &>/dev/null && _rebuild_classify_module_result "portscan" "$MR_OK"
        else
            [[ "$quiet" == "false" ]] && echo "    Warning: Portscan reload failed. Run: nftban portscan reload" || true
            declare -f _rebuild_classify_module_result &>/dev/null && _rebuild_classify_module_result "portscan" "$MR_FAILED"
        fi
    else
        [[ "$quiet" == "false" ]] && echo "    Portscan: not enabled, skipped" || true
    fi

    # Step 10 (v1.50.1, v1.81.0 key fix): Re-apply botguard if enabled.
    # Sequencing was already correct (this step runs before [POST] validation
    # so the validator does not see a transient missing-helper-chain state).
    # The v1.81.0 fix is to the *gating*: Step 10 was previously checked
    # against the wrong config key and silently skipped on BotGuard hosts.
    [[ "$quiet" == "false" ]] && echo "  [10/12] Re-applying BotGuard..."
    if _firewall_botguard_is_enabled; then
        # v1.238 D1/D2: re-apply without writing the operator's choice (was `botguard enable`, which
        # wrote HTTP_BOTGUARD_ENABLED="true"); the failure reason is shown, not discarded.
        # stderr stays suppressed (support-bundle redaction is P12-R02-B); `nftban botguard apply` shows the reason.
        if nftban botguard apply >/dev/null 2>/dev/null; then
            declare -f _rebuild_classify_module_result &>/dev/null && _rebuild_classify_module_result "botguard" "$MR_OK"
        else
            [[ "$quiet" == "false" ]] && echo "    Warning: BotGuard apply failed. Run: nftban botguard apply (shows the reason)" || true
            declare -f _rebuild_classify_module_result &>/dev/null && _rebuild_classify_module_result "botguard" "$MR_FAILED"
        fi
    else
        [[ "$quiet" == "false" ]] && echo "    BotGuard: not enabled, skipped" || true
    fi

    # Step 11: Re-sync feeds (v1.50.1: auto-restore, was manual-only)
    [[ "$quiet" == "false" ]] && echo "  [11/12] Re-syncing threat feeds..."
    # Was a two-way if/else printing "FAILED or unavailable" — truthful about not
    # being a success, but collapsing a proven failure and an undetermined result
    # into one message, and unable to say DISABLED at all.
    _nftban_dsr_load 2>/dev/null || true
    _fw_recover_producer feeds "    " || true

    # Step 12: Re-sync geoban (v1.50.1: auto-restore, was manual-only)
    [[ "$quiet" == "false" ]] && echo "  [12/12] Re-syncing GeoBan..."
    if command -v nftban &>/dev/null; then
        _fw_recover_producer geoban "    " || true
    else
        [[ "$quiet" == "false" ]] && echo "    GeoBan sync skipped (nftban not available)" || true
    fi

    # Step 12b (v1.234 R-11, BUG-BOOT-PROJECTION-CARRIES-ONLY-TEMPLATE-PORTS):
    # refresh the boot projection from the ruleset validated and loaded at step 5.
    # Placed AFTER steps 6-12 on purpose: the nft -c of the candidate must not
    # lengthen the post-load window in which bans/whitelist are re-added.
    local _boot_proj_state
    if [[ "$_cc_mode" == "true" ]]; then
        # Pending candidate: the boot projection is published only at confirm.
        _boot_proj_state="pending-confirm"
        # Row 1316: a candidate that cannot be staged can never be confirmed. It is rolled back
        # now and the rebuild fails (same handling as the failed SSH probe below), instead of a
        # WARNING and a PENDING change without an apply ID that only the deadline rolls back.
        if ! cc_apply_loaded "$load_conf"; then
            echo "ERROR: the candidate boot projection could not be staged (cause above); apply ${CC_APPLY_ID} cannot be confirmed." >&2
            echo "  Rolling back apply ${CC_APPLY_ID} immediately." >&2
            cc_rollback "${CC_APPLY_ID}" --auto || true
            return 3
        fi
        # recovery.conf NFTBAN_SSH_TEST_BEFORE_APPLY (pre-v1.235 nftban-apply behaviour):
        # a failed local SSH probe rolls the pending change back at once.
        if ! cc_ssh_probe; then
            echo "  Rolling back apply ${CC_APPLY_ID} immediately (SSH probe failed)." >&2
            cc_rollback "${CC_APPLY_ID}" --auto || true
            return 3
        fi
    else
    _boot_proj_state=$(_firewall_rebuild_refresh_boot_projection "$source_file" "$load_conf" "$quiet")
        _firewall_rebuild_record_baseline "$load_conf"   # v1.235 §4.1 + audit H1
    fi

    # Handle .rpmnew: if --use-new consumed it, delete the .rpmnew (already rendered into live config)
    if [[ "$use_new" == "true" && -f "$rpmnew_conf" ]]; then
        rm -f "$rpmnew_conf" 2>/dev/null || true
        [[ "$quiet" == "false" ]] && echo "  Consumed .rpmnew and rendered into live config" || true
    fi

    # ─────────────────────────────────────────────────────────────────────────
    # v1.96: Post-module-restore verification (INV-RR-007)
    # Level 1: Structure presence (chains + sets exist in kernel)
    # Level 2: Wiring correctness (jumps in correct anchor positions)
    # Level 3 deferred — requires traffic (WARNING only if missing)
    # ─────────────────────────────────────────────────────────────────────────
    if declare -f _rebuild_classify_module_result &>/dev/null; then
        [[ "$quiet" == "false" ]] && echo ""
        [[ "$quiet" == "false" ]] && echo "  [VERIFY] Module restore verification..."

        # DDoS: check for ddos helper chains in ip nftban
        # Actual chain names: ddos_protection, ddos_sanity, ddos_prefix, ddos_penalty
        if [[ "$_ddos_enabled" == "true" && "$_REBUILD_MODULE_DDOS" == "$MR_OK" ]]; then
            if nft list chain ip nftban ddos_protection &>/dev/null; then
                # Level 1+2: chain exists and is reachable (nft validates jump targets)
                [[ "$quiet" == "false" ]] && echo "    DDoS: chain verified (Level 1+2)"
            else
                _rebuild_classify_module_result "ddos" "$MR_INCOMPLETE"
                [[ "$quiet" == "false" ]] && echo "    DDoS: chain MISSING after enable (downgraded to INCOMPLETE)"
            fi
        fi

        # Portscan: check for portscan helper chain
        # Actual chain name: portscan_detection
        if [[ "$_portscan_enabled" == "true" && "$_REBUILD_MODULE_PORTSCAN" == "$MR_OK" ]]; then
            if nft list chain ip nftban portscan_detection &>/dev/null; then
                [[ "$quiet" == "false" ]] && echo "    Portscan: chain verified (Level 1+2)"
            else
                _rebuild_classify_module_result "portscan" "$MR_INCOMPLETE"
                [[ "$quiet" == "false" ]] && echo "    Portscan: chain MISSING after enable (downgraded to INCOMPLETE)"
            fi
        fi

        # BotGuard: check for botguard helper chain
        # L2d: the real rendered chain is http_bot_guard (BOTGUARD_NFT_CHAIN override,
        # nft_fragment.sh:1641); the previous `botguard_filter` name never exists, so
        # this check always downgraded an enabled BotGuard to INCOMPLETE.
        local _bg_chain="${BOTGUARD_NFT_CHAIN:-http_bot_guard}"
        if _firewall_botguard_is_enabled 2>/dev/null && [[ "$_REBUILD_MODULE_BOTGUARD" == "$MR_OK" ]]; then
            if nft list chain ip nftban "$_bg_chain" &>/dev/null; then
                [[ "$quiet" == "false" ]] && echo "    BotGuard: chain verified (Level 1+2)"
            else
                _rebuild_classify_module_result "botguard" "$MR_INCOMPLETE"
                [[ "$quiet" == "false" ]] && echo "    BotGuard: chain MISSING after enable (downgraded to INCOMPLETE)"
            fi
        fi
    fi

    # v1.78.0: POST-REBUILD VALIDATION — Compare with PRE state
    [[ "$quiet" == "false" ]] && echo ""
    [[ "$quiet" == "false" ]] && echo "  [POST] Validating post-rebuild state..."
    local post_state post_status post_chains
    # v1.229.12 P12-A01: capture the STRUCTURED observation from THE SAME validator call
    # that produces the legacy scalar. One observation, two representations.
    # v1.241 row 1281: a rebuild started by a unit runs in nftband_t, which may not create files
    # in /tmp (Rocky 9 Enforcing: avc denied { create } comm="mktemp" name="nftban-postval.*"
    # tcontext=tmp_t). The empty path made the verdict VALIDATOR_SCHEMA_UNUSABLE -> REGRESSION
    # -> rollback of a good rebuild. The scratch file comes from nftban_mktemp (root:
    # /run/nftban-writers). It no longer goes to /run/nftban first: the nftban service account
    # owns that directory, and a root temporary there is the CWE-59 class.
    local _post_vjson; _post_vjson=$(nftban_mktemp nftban-postval 2>/dev/null || echo "")
    _REBUILD_VALIDATOR_JSON_SINK="$_post_vjson"
    post_state=$(_rebuild_get_validator_state)
    _REBUILD_VALIDATOR_JSON_SINK=""
    post_status="${post_state%%:*}"
    post_chains="${post_state##*:}"
    [[ "$quiet" == "false" ]] && echo "    POST state: $post_status (chains: $post_chains)"

    # ═══════════════════════════════════════════════════════════════════════════════
    # v1.229.12 P12-A01/A01b — INSTALLER CONTINUATION VERDICT. COMPUTED EXACTLY ONCE.
    # ═══════════════════════════════════════════════════════════════════════════════
    # ⛔ WRITE-ONCE. `_disposition` is assigned HERE and NOWHERE ELSE. Every later branch
    # CONSUMES it. Before this, three sites independently re-derived a verdict from the same
    # facts (pre/post comparison, `case post_status`, and a late _REBUILD_DAEMON_WAS_DOWN
    # branch) — which is how an EXPECTED pre-daemon degradation became a fatal rollback while
    # a FAILED GENERATION COMMIT became a tolerated "DEGRADED".
    #
    # ⛔ THE ONLY CLASS PERMITTED TO COMMIT THE GENERATION IS COMPLETE.
    # ⛔ NO ROLLBACK != COMMIT GENERATION. DEFERRED_RUNTIME performs no rollback AND does not
    #    advance the generation: per LANE 6A, G becomes authoritative only after ALL required
    #    convergence for G completed, and deferred module projection means it did not.
    #    The convergence debt stays explicit and is discharged by the deferred retry.
    local _disposition _disposition_reasons _cline
    _cline=$(_rebuild_disposition_classify \
                "${_NFTBAN_REBUILD_CONTEXT:-runtime-required}" \
                "$_post_vjson" \
                "${_REBUILD_FATAL_STAGE:-}" \
                "$post_status" 2>/dev/null || printf 'REGRESSION\tCLASSIFIER_UNAVAILABLE\n')
    _disposition="${_cline%%$'\t'*}"
    _disposition_reasons="${_cline#*$'\t'}"
    [[ "$_disposition" == "$_cline" ]] && _disposition_reasons=""
    # Fail closed if the classifier produced nothing intelligible.
    case "$_disposition" in
        COMPLETE|DEFERRED_RUNTIME|REGRESSION|FATAL) : ;;
        *) _disposition="REGRESSION"; _disposition_reasons="CLASSIFIER_UNINTELLIGIBLE" ;;
    esac
    # ⛔ WRITE-ONCE IS A STRUCTURAL RULE, NOT A BASH RUNTIME TRAP.
    # `readonly _disposition` was tried and REMOVED: reassigning a readonly local in
    # non-interactive bash ABORTS THE FUNCTION AND RETURNS 1 — which the legacy contract
    # read as "DEGRADED, install continues". The guard's own failure mode was the defect
    # it existed to prevent. NEVER enforce an invariant with a construct whose violation
    # itself alters control flow.
    # The invariant is enforced by tools/check-disposition-write-once.sh (CI) and made SAFE
    # at runtime by the result contract: an aborted shell writes no result, and a missing
    # result is FATAL to the installer.
    # ⛔ v1.229.14: PRESERVE THE POST-APPLY OBSERVATION BEFORE DISCARDING IT.
    # This mktemp file is the ONLY record of which module was structurally missing after
    # apply. Deleting it unconditionally is why the v1.229.13 production REGRESSION could not
    # be root-caused: the rollback was correct, but the decisive evidence was gone.
    # FORENSIC ONLY — never an authority (see _rebuild_preserve_regression_evidence).
    if declare -f _rebuild_preserve_regression_evidence >/dev/null 2>&1; then
        _rebuild_preserve_regression_evidence \
            "$_post_vjson" "$_disposition" "$_disposition_reasons" "$post_status" || true
    fi
    rm -f "$_post_vjson" 2>/dev/null || true
    [[ "$quiet" == "false" ]] && echo "    CONTINUATION: $_disposition${_disposition_reasons:+ (${_disposition_reasons})}"

    # ⛔ DEFERRED: no regression to restore, but convergence is INCOMPLETE.
    # No rollback, no commit, retry owed. This branch must precede the regression check.
    if [[ "$_disposition" == "DEFERRED_RUNTIME" ]]; then
        [[ "$quiet" == "false" ]] && echo "  Post-validation DEFERRED: ${_disposition_reasons}"
        [[ "$quiet" == "false" ]] && echo "  Module projection requires the daemon; it is not running in this phase."
        [[ "$quiet" == "false" ]] && echo "  Generation NOT advanced — convergence debt remains and is owed to the retry."
        if declare -f _rebuild_marker_write &>/dev/null; then
            _rebuild_marker_write "$FC_DAEMON_RESTART_FAILED" "$OR_FAILED_DEGRADED" "$snapshot_dir" "$post_status"
        fi
        # 6A: do NOT commit. The staged set is discarded; the host keeps its last completed generation.
        declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
        _firewall_record_transition_health rebuild "$_fth_t0" 2>/dev/null || true
        # FINAL RECORD — emitted after the abort, so it reports what actually happened.
        _rebuild_emit_result "$RD_DEFERRED_RUNTIME" "$_disposition_reasons" "false" "false" "DEFERRED_CONVERGENCE"
        return 1
    fi

    # v1.78.0: CRITICAL SAFETY CHECK — Rollback if degraded from PROTECTED
    # v1.96: 'idle' is structurally equivalent to 'protected' (all checks pass,
    # just no traffic observed yet after rebuild). Do not treat idle as regression.
    # v1.229.12: the verdict is now the authority; the pre/post shape is retained only as a
    # guard against a classifier that says CONTINUE while the state visibly regressed.
    # v1.232.0: 'converging' joins 'idle' as a NON-REGRESSION post state. A
    # rebuild is itself what opens a convergence window, so without this a
    # perfectly good rebuild would satisfy the regression shape and trigger an
    # automatic rollback from snapshot. CONVERGING is "not settled yet", never
    # "protection lost".
    if [[ "$_disposition" == "REGRESSION" || "$_disposition" == "FATAL" ]] \
       || [[ "$pre_status" == "protected" && "$post_status" != "protected" && "$post_status" != "idle" && "$post_status" != "converging" ]]; then
        echo "" >&2
        echo "═══════════════════════════════════════════════════════════════════" >&2
        echo "REBUILD FAILED: Post-rebuild validation returned $post_status" >&2
        echo "  PRE state:  $pre_status (chains: $pre_chains)" >&2
        echo "  POST state: $post_status (chains: $post_chains)" >&2
        echo "" >&2
        echo "Attempting rollback from snapshot..." >&2
        echo "═══════════════════════════════════════════════════════════════════" >&2

        if _rebuild_rollback "$snapshot_dir"; then
            echo "Rollback successful — firewall restored to pre-rebuild state" >&2
            # v1.96: Classify regression. Determine restored health for marker.
            local _restored_state _restored_status
            if declare -f _rebuild_get_validator_state &>/dev/null; then
                _restored_state=$(_rebuild_get_validator_state)
                _restored_status="${_restored_state%%:*}"
            else
                _restored_status="unknown"
            fi
            if declare -f _rebuild_marker_write &>/dev/null; then
                if [[ "$_restored_status" == "protected" ]]; then
                    _rebuild_marker_write "$FC_POSTVALIDATION_REGRESSION" "$OR_FAILED_RECOVERED" "$snapshot_dir" "$_restored_status"
                else
                    _rebuild_marker_write "$FC_POSTVALIDATION_REGRESSION" "$OR_FAILED_DEGRADED" "$snapshot_dir" "$_restored_status"
                fi
            fi
            # v1.241 row 1281: the staged generation is discarded (as on the DEFERRED branch);
            # returning with the transaction open made the retry fail "already open" (exit 7).
            declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
            # FINAL RECORD — rollback ACTUALLY succeeded before this point.
            _rebuild_emit_result "$RD_REGRESSION" "$_disposition_reasons" "true" "false" "FAILURE_RECOVERY"
            return 2  # FAILED (rolled back)
        else
            echo "FATAL: Rollback FAILED — manual intervention required!" >&2
            echo "  Snapshot location: $snapshot_dir" >&2
            # v1.96: Enhanced exit 3 recovery instructions (INV-RR-010). v1.242 (B2-056): not the whole
            # snapshot by hand; _rebuild_rollback says why.
            echo "  The rules that are loaded now stay." >&2
            echo "  Recovery procedure:" >&2
            echo "    1. nftban status" >&2
            echo "    2. nftban firewall rebuild" >&2
            echo "  Do not load ruleset.nft by hand: it holds the tables of all programs." >&2
            if declare -f _rebuild_marker_write &>/dev/null; then
                _rebuild_marker_write "$FC_ROLLBACK_FAILED" "$OR_FAILED_FATAL" "$snapshot_dir" "down"
            fi
            # ⛔ THE CLASSIFICATION WAS REGRESSION, BUT THE ROLLBACK FAILED — so the FINAL
            # disposition is FATAL. The record reports the resulting state, not the intent.
            declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true   # v1.241 row 1281
            _rebuild_emit_result "$RD_FATAL" "ROLLBACK_FAILED" "true" "false" "NONE"
            return 3  # FATAL (rollback failed)
        fi
    fi

    # v1.78.0: Chain count regression check (relative comparison)
    if [[ "$post_chains" -lt "$pre_chains" ]]; then
        echo "" >&2
        echo "WARNING: Chain count decreased (PRE: $pre_chains → POST: $post_chains)" >&2
        echo "  Some helper chains may be missing. Run: nftban ddos enable" >&2
    fi

    [[ "$quiet" == "false" ]] && echo ""
    [[ "$quiet" == "false" ]] && echo "Schema rebuilt successfully!"
    [[ "$quiet" == "false" ]] && echo "Snapshot saved to: $snapshot_dir"

    # Final validation summary
    [[ "$quiet" == "false" ]] && echo ""
    # v1.228.5 BUG-REBUILD-DISCARDS-FAILED-WHITELIST-RECONCILE: a rebuild that could not
    # project the durable whitelist.d layer MUST NOT report "all checks passed". The
    # firewall structure may be intact while the ACTIVE ADMIN SSH IP is absent from the
    # running whitelist — reporting success there is exactly the false-success class this
    # codebase already closed for the CLI router and the nft probe.
    if [[ "${_rebuild_whitelist_converged:-true}" == "deferred" ]]; then
        # Installer pre-daemon phase: the daemon is intentionally not running yet and
        # 00-session.conf may not exist. Deferral is EXPECTED here and is NOT a failure
        # — but it is also NOT convergence, so it is named rather than implied.
        [[ "$quiet" == "false" ]] && echo "Note: durable whitelist projection DEFERRED to daemon start (installer convergence gate owns it)."
    elif [[ "${_rebuild_whitelist_converged:-true}" != "true" ]]; then
        [[ "$quiet" == "false" ]] && echo ""
        echo "Final status: DEGRADED (whitelist did not converge)" >&2
        echo "  The firewall schema was rebuilt, but the durable whitelist.d layer is NOT" >&2
        echo "  projected into the running set. Configured management IPs may be unenforced." >&2
        echo "  Fix: systemctl start nftband && nftban firewall reload" >&2
        _firewall_record_transition_health rebuild "$_fth_t0" 2>/dev/null || true
        return 1
    fi

    # v1.234 R-11: the running ruleset converged, but the boot projection did not
    # follow it. Reporting success here would be exactly the false success R-11
    # measured: the next boot or nftables.service restart silently reverts ports.
    # Anything other than the two known-good words (including an empty answer from
    # a helper that died) is a failure, never a pass.
    if [[ "${_boot_proj_state:-}" != "refreshed" && "${_boot_proj_state:-}" != "not-established" && "${_boot_proj_state:-}" != "pending-confirm" ]]; then
        echo "Final status: DEGRADED (boot projection not refreshed: ${_boot_proj_state:-no answer})" >&2
        echo "  The running firewall was rebuilt, but the boot projection" >&2
        echo "  still holds the previous ruleset; a reboot would load it." >&2
        echo "  Fix the error above, then retry: nftban firewall rebuild" >&2
        _firewall_record_transition_health rebuild "$_fth_t0" 2>/dev/null || true
        return 1
    fi

    # v1.234.0 installer lifecycle: the classifier (PRECEDENCE 5b) may return COMPLETE for a
    # post_status of "degraded" in install context when the SOLE error finding is
    # VAL-TIMER-001 — the core timers are started by the installer's Configure phase, which
    # runs AFTER this rebuild, and the installer re-asserts timer liveness afterwards. The
    # write-once verdict is CONSUMED here, never re-derived: only that exact
    # (COMPLETE, TIMER_LIVENESS_DEFERRED_TO_INSTALLER) pair reaches the commit branch.
    local _final_case="$post_status"
    if [[ "$_disposition" == "COMPLETE" && "$_disposition_reasons" == "${CR_TIMER_LIVENESS_DEFERRED:-TIMER_LIVENESS_DEFERRED_TO_INSTALLER}" && "$post_status" == "degraded" ]]; then
        _final_case="protected"
        [[ "$quiet" == "false" ]] && echo "Note: timer liveness (VAL-TIMER-001) DEFERRED to the installer — core timers start in its Configure phase and are validated after it."
    fi
    # v1.238.2 (owner 2026-11-28): module re-applies that FAILED in this rebuild. Measured on EL9
    # enforcing: "Portscan reload failed (exit 1) … rules for mode 'suricata' were NOT applied",
    # then "Final status: IDLE (all checks passed)" and rc 0. A failed required reload stays in
    # the final line, and in runtime context in the rc (see REBUILD INCOMPLETE below).
    local _rebuild_failed_modules=""
    [[ "${_REBUILD_MODULE_DDOS:-}" == "${MR_FAILED:-RESTORE_FAILED}" ]] && _rebuild_failed_modules+=" ddos"
    [[ "${_REBUILD_MODULE_PORTSCAN:-}" == "${MR_FAILED:-RESTORE_FAILED}" ]] && _rebuild_failed_modules+=" portscan"
    [[ "${_REBUILD_MODULE_BOTGUARD:-}" == "${MR_FAILED:-RESTORE_FAILED}" ]] && _rebuild_failed_modules+=" botguard"
    _rebuild_failed_modules="${_rebuild_failed_modules# }"

    case "$_final_case" in
        protected|idle)
            # v1.228.5: "all checks passed" is reserved for ACTUAL convergence. A deferred
            # projection printed its Note above and then fell through to this line, so the
            # summary contradicted it — and the summary is what an operator reads. DEFERRED
            # is not a failure, but it is not "all checks passed" either.
            if [[ "$_final_case" != "$post_status" ]]; then
                # v1.234.0: validator status is DEGRADED only by VAL-TIMER-001 (see above).
                [[ "$quiet" == "false" ]] && echo "Final status: ${post_status^^} validator status; firewall checks passed; timer liveness DEFERRED to the installer${_rebuild_whitelist_converged:+ (whitelist: ${_rebuild_whitelist_converged})}"
            elif [[ "${_rebuild_whitelist_converged:-true}" == "deferred" ]]; then
                [[ "$quiet" == "false" ]] && echo "Final status: ${post_status^^} (schema checks passed; whitelist projection DEFERRED)"
            elif [[ -n "$_rebuild_failed_modules" ]]; then
                [[ "$quiet" == "false" ]] && echo "Final status: ${post_status^^} (firewall checks passed; module re-apply FAILED: ${_rebuild_failed_modules})"
            else
                [[ "$quiet" == "false" ]] && echo "Final status: ${post_status^^} (all checks passed)"
            fi
            # v1.96: SUCCESS — clear any stale recovery marker
            # idle = structurally equivalent to protected (no traffic observed yet)
            declare -f _rebuild_marker_clear &>/dev/null && _rebuild_marker_clear
            # v1.192.1 PR-B: record transition health (harm-keyed; never cadence).
            _firewall_record_transition_health rebuild "$_fth_t0"
            # v1.198.2 PR-A: a clean rebuild restored the floor + re-recorded the
            # baseline atomically — clear any STALE cumulative transition-health
            # alarm. Gated: fth_reset refuses if a CURRENT breach remains (no mask),
            # touches only the state JSON (no ban loss).
            _firewall_reset_transition_health "firewall rebuild: clean re-baseline (floor intact, atomic, baseline re-recorded)"
            # ⛔ v1.229.11 LANE 6A: COMMIT LAST, AND ONLY AFTER POST-VALIDATION.
            # The generation advances here or nowhere. If the staged set is
            # incomplete — the signature of a rebuild killed part-way through —
            # the commit refuses and the host keeps the last generation it
            # actually completed.
            # ⛔ STRUCTURAL: THE COMMIT IS REACHABLE ONLY FROM COMPLETE.
            # This assertion is the mechanical form of the policy — it prevents any FUTURE
            # continuation class from accidentally falling through into a generation commit.
            if [[ "${_disposition:-}" != "COMPLETE" ]]; then
                echo "REBUILD FAILED: internal invariant — generation commit reached with" >&2
                echo "  continuation='${_disposition:-unset}' (only COMPLETE may commit)." >&2
                declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
                return 2
            fi
            if declare -f nftban_plan_txn_commit >/dev/null 2>&1; then
                if ! nftban_plan_txn_commit; then
                    # ⛔ v1.229.12 P12-A01b: THIS RETURNED 1, AND switchop/rebuild.go MAPS 1 TO
                    # "DEGRADED — install continues". A generation that could not become
                    # authoritative is NOT a tolerable degradation; it is a failed transaction.
                    # It must dominate daemon-down, post_status=degraded and every other
                    # deferred-looking signal. FATAL.
                    echo "REBUILD FAILED: convergence could not be committed — generation NOT advanced." >&2
                    echo "  This is a TRANSACTION FAILURE, not a deferred lifecycle condition." >&2
                    if declare -f _rebuild_marker_write &>/dev/null; then
                        _rebuild_marker_write "$FC_COMMIT_FAILED" "$OR_FAILED_FATAL" "$snapshot_dir" "$post_status"
                    fi
                    _rebuild_emit_result "$RD_FATAL" "COMMIT_FAILED" "false" "false" "NONE"
                    return 2
                fi
            fi
            # FINAL RECORD — the generation is committed at this point, not merely intended.
            # ⛔ v1.229.14: publication is part of the contract, not a courtesy. The Go
            # installer establishes COMMITTED from this artifact alone; if it cannot be
            # published, this operation MUST NOT exit 0, or the caller reads success from a
            # record that does not exist. The apply itself already succeeded here, so the
            # message deliberately does not claim otherwise.
            if ! _rebuild_emit_result "$RD_COMPLETE" "${_disposition_reasons:-}" "false" "true" "NONE"; then
                echo "  Generation was committed to the kernel, but its transaction record" >&2
                echo "  could not be published; this operation cannot be reported as complete." >&2
                return 2
            fi
            # v1.238 (owner GO 2026-11-23, option "runtime only"): a BotGuard re-apply that failed
            # is a failed rebuild for the operator — name it and return non-zero. Scope: runtime
            # context WITHOUT a result-file consumer only. Installer and `update apply` read the
            # record, where COMPLETE must pair with rc 0 (switchop ContradictsExitCode); they keep
            # rc 0 and the step-10 warning. Generation and record above are unchanged.
            # v1.238.2 (owner 2026-11-28): the same rule for the DDoS and PortScan re-applies
            # (steps 8/9). BotGuard wording and behaviour are unchanged. No nested if/fi in this
            # statement: rebuild_probe_constants_botguard_rc_v1238_test extracts it to its first fi.
            if [[ -z "${_NFTBAN_REBUILD_RESULT_FILE:-}" && "${_NFTBAN_REBUILD_CONTEXT:-runtime-required}" == "runtime-required" \
                  && ( "${_REBUILD_MODULE_BOTGUARD:-}" == "${MR_FAILED:-RESTORE_FAILED}" \
                    || "${_REBUILD_MODULE_PORTSCAN:-}" == "${MR_FAILED:-RESTORE_FAILED}" \
                    || "${_REBUILD_MODULE_DDOS:-}" == "${MR_FAILED:-RESTORE_FAILED}" ) ]]; then
                # v1.238 group g2 (owner wording): state the failure, do not assume which rules remain.
                [[ "${_REBUILD_MODULE_BOTGUARD:-}" == "${MR_FAILED:-RESTORE_FAILED}" ]] \
                    && { echo "REBUILD INCOMPLETE: BotGuard rule re-apply failed." >&2
                         echo "  Run: nftban botguard apply   (shows the reason)" >&2; }
                # The operator hints are printed with %s: mode_plan_exclusivity_v1229_7_test locates the
                # module CONVERGENCE calls by the literal "nftban <ddos|portscan> reload", and a hint
                # after the generation commit is not a convergence.
                [[ "${_REBUILD_MODULE_PORTSCAN:-}" == "${MR_FAILED:-RESTORE_FAILED}" ]] \
                    && { echo "REBUILD INCOMPLETE: PortScan re-apply failed; its rules for the effective mode were not applied." >&2
                         printf '  Run: nftban %s reload   (shows the reason)\n' portscan >&2; }
                [[ "${_REBUILD_MODULE_DDOS:-}" == "${MR_FAILED:-RESTORE_FAILED}" ]] \
                    && { echo "REBUILD INCOMPLETE: DDoS re-apply failed; its rules for the effective mode were not applied." >&2
                         printf '  Run: nftban %s reload   (shows the reason)\n' ddos >&2; }
                return 1
            fi
            return 0
            ;;
        degraded)
            [[ "$quiet" == "false" ]] && echo "Final status: DEGRADED (some checks failed)"
            [[ "$quiet" == "false" ]] && echo "  Run 'nftban status' for details"
            # v1.96: Classify DEGRADED — determine if module-related
            if declare -f _rebuild_marker_write &>/dev/null; then
                if _rebuild_classify_has_module_failure 2>/dev/null; then
                    _rebuild_marker_write "$FC_MODULE_RESTORE_FAILED" "$OR_FAILED_DEGRADED" "$snapshot_dir" "degraded"
                elif _rebuild_classify_has_module_incomplete 2>/dev/null; then
                    _rebuild_marker_write "$FC_MODULE_RESTORE_INCOMPLETE" "$OR_FAILED_DEGRADED" "$snapshot_dir" "degraded"
                elif [[ "${_disposition:-}" == "DEFERRED_RUNTIME" ]]; then
                    # ⛔ v1.229.12: CONSUMES the verdict; it does NOT re-decide whether the
                    # degradation was acceptable. Previously this branch reasoned independently
                    # from _REBUILD_DAEMON_WAS_DOWN — a second verdict authority formed AFTER
                    # the rollback decision had already been taken on other grounds.
                    _rebuild_marker_write "$FC_DAEMON_RESTART_FAILED" "$OR_FAILED_DEGRADED" "$snapshot_dir" "degraded"
                fi
                # If DEGRADED but no module/daemon issue, don't write marker
                # (could be a pre-existing DEGRADED state, not caused by this rebuild)
            fi
            # ⛔ FAILURE BEFORE COMMIT: discard the staged set. The generation
            # stays where it was, and that generation remains fully readable.
            declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
            _rebuild_emit_result "$RD_REGRESSION" "${_disposition_reasons:-post_status:degraded}" "false" "false" "FAILURE_RECOVERY"
            return 1
            ;;
        *)
            [[ "$quiet" == "false" ]] && echo "Final status: $post_status"
            # v1.96: Unknown/down post-state without regression from PROTECTED
            if declare -f _rebuild_marker_write &>/dev/null; then
                _rebuild_marker_write "$FC_POSTVALIDATION_HARD_FAIL" "$OR_FAILED_DEGRADED" "$snapshot_dir" "$post_status"
            fi
            declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
            return 1
            ;;
    esac
}

# =============================================================================
# SUBCOMMAND: RESET
# =============================================================================

firewall_reset() {
    # v1.229.7 PR-3A: BUMP THE CONVERGENCE GENERATION FIRST.
    # Every root that re-renders must advance the binding, so any module plan
    # this run fails to re-resolve is left behind at an older generation and
    # reads as STALE -> UNKNOWN instead of as a usable expectation.
    #   EVERY TRANSACTION ROOT THAT RESOLVES A PLAN MUST PUBLISH THAT SAME PLAN.
    # ⛔ v1.229.11 LANE 6A: OPEN A TRANSACTION — DO NOT ADVANCE THE GENERATION.
    # This line used to be `nftban_plan_generation_bump`, which made generation
    # N+1 authoritative HERE, hundreds of lines before the module re-apply that
    # republishes the plan records. Every reader in between saw bound=N against
    # gen=N+1 and resolved UNKNOWN — a window entered on EVERY convergence, 453
    # seconds wide on srv3, and made permanent whenever the rebuild was killed.
    #     THE GENERATION IS COMMITTED AT THE END, OR NOT AT ALL.
    # ⛔ A REFUSED TRANSACTION MUST ABORT THE MUTATION. The `|| true` here was
    # inherited from the generation bump it replaced, where a failure was
    # genuinely non-fatal. For a transaction OPEN it is not: swallowing the
    # refusal let the whole convergence proceed with NO transaction open and NO
    # lock held — i.e. exactly the unserialized mutation lane 7 exists to prevent.
    #     AN ERROR-TOLERANT IDIOM INHERITED ACROSS A SEMANTIC CHANGE IS A DEFECT.
    # Complete firewall reset - flush everything and rebuild clean
    # WARNING: This will remove all bans, whitelists, and geoban data!
    local force=false
    local quiet=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force|-f)
                force=true
                shift
                ;;
            --quiet|-q)
                quiet=true
                shift
                ;;
            --help|-h)
                show_reset_help
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                return 1
                ;;
        esac
    done

    # ⛔ v1.229.11: OPENS ONLY AFTER ARGUMENTS ARE PARSED — see firewall_reload.
    # A transaction above the parser makes `--help` return rc=7 instead of help.
    #     HELP MUST BE INERT — NO LOCK, NO TRANSACTION, NO RUNTIME STATE.
    if declare -f nftban_plan_txn_begin >/dev/null 2>&1; then
        nftban_plan_txn_begin ddos portscan || return 7
    fi

    if [[ "$force" == "false" ]]; then
        echo "WARNING: This will completely reset the firewall!"
        echo ""
        echo "The following will be DELETED:"
        echo "  - All banned IPs"
        echo "  - All whitelisted IPs (will be re-synced)"
        echo "  - All GeoBan entries"
        echo "  - All threat feed entries"
        echo ""
        echo "Use --force to confirm, or Ctrl+C to cancel."
        return 1
    fi

    # v1.235 (owner 2026-10-07, contract 8.1): reset is ONE kernel transaction. The schema
    # resets the NFTBan tables INSIDE the loaded file, so a failed load leaves the previous
    # NFTBan tables exactly as they were; foreign tables are never touched; nothing is
    # deleted on failure, and the services return to the state they had before.
    local nftban_conf="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftables.conf"
    local _rs_err
    if [[ ! -r "$nftban_conf" ]]; then
        echo "REFUSED: firewall reset: the NFTBan schema $nftban_conf is missing or unreadable; nothing was changed." >&2
        echo "  Run 'nftban firewall rebuild' to render it." >&2
        declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
        return 1
    fi
    if ! grep -qxE '[[:space:]]*delete table ip nftban' "$nftban_conf" \
       || ! grep -qxE '[[:space:]]*delete table ip6 nftban' "$nftban_conf"; then
        echo "REFUSED: firewall reset: $nftban_conf does not reset the NFTBan tables inside the file" >&2
        echo "  (legacy pre-template schema); loading it would merge into the live tables. Nothing was changed." >&2
        echo "  Run 'nftban firewall rebuild' to render the current schema." >&2
        declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
        return 1
    fi
    if ! _rs_err=$(nft -c -f "$nftban_conf" 2>&1); then
        echo "REFUSED: firewall reset: the NFTBan schema does not validate (nft -c); nothing was changed:" >&2
        printf '  %s\n' "$_rs_err" >&2
        declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
        return 1
    fi

    [[ "$quiet" == "false" ]] && echo "Performing complete firewall reset..."

    # Step 1: Stop nftban services temporarily, remembering which were active.
    local _rs_timer_was="inactive" _rs_daemon_was="inactive"
    systemctl is-active --quiet nftban-maintenance.timer 2>/dev/null && _rs_timer_was="active"
    systemctl is-active --quiet nftband 2>/dev/null && _rs_daemon_was="active"
    [[ "$quiet" == "false" ]] && echo "  [1/11] Stopping NFTBan services..."
    systemctl stop nftban-maintenance.timer 2>/dev/null || true
    systemctl stop nftband 2>/dev/null || true

    # Step 2: Backup current ruleset
    local backup_dir="/var/lib/nftban/backup"
    mkdir -p "$backup_dir" || return 1
    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)
    [[ "$quiet" == "false" ]] && echo "  [2/11] Backing up current ruleset..."
    # v1.241 row 1289 A5: a failed backup is said, never silent. The partial file is removed
    # so it is not listed as a backup; the reset itself proceeds as before.
    local _rs_backup="$backup_dir/ruleset_$timestamp.nft"
    if ! nft list ruleset > "$_rs_backup" 2>/dev/null; then
        rm -f -- "$_rs_backup"
        _rs_backup=""
        echo "WARNING: firewall reset: ruleset backup FAILED; reset continues without a backup" >&2
    fi

    # Step 3 (v1.235): no separate delete. The schema replaces the NFTBan tables inside
    # the one transaction of step 4 (check-nft-atomicity.sh no longer exempts reset).
    [[ "$quiet" == "false" ]] && echo "  [3/11] NFTBan tables are replaced inside the step-4 transaction"

    # Step 4: Load the clean NFTBan schema (one transaction)
    [[ "$quiet" == "false" ]] && echo "  [4/11] Loading clean NFTBan schema..."
    if ! nftban_nft_write -f "$nftban_conf" 2>&1; then
        echo "ERROR: firewall reset: the NFTBan schema failed to load. The transaction was not committed:" >&2
        echo "  the previous NFTBan tables are unchanged and no table was deleted." >&2
        local _rs_tables
        if _rs_tables=$(nft list tables 2>&1); then
            echo "  Kernel now: ip nftban $(grep -qx 'table ip nftban' < <(printf '%s\n' "$_rs_tables" 2>/dev/null) && echo present || echo ABSENT), ip6 nftban $(grep -qx 'table ip6 nftban' < <(printf '%s\n' "$_rs_tables" 2>/dev/null) && echo present || echo ABSENT)" >&2
        else
            echo "  Kernel now: UNKNOWN (the kernel table listing failed)" >&2
        fi
        [[ "$_rs_timer_was" == "active" ]] && { systemctl start nftban-maintenance.timer 2>/dev/null || true; }
        [[ "$_rs_daemon_was" == "active" ]] && { systemctl start nftband 2>/dev/null || true; }
        echo "  Services returned to their previous state (nftband: ${_rs_daemon_was}, maintenance timer: ${_rs_timer_was})." >&2
        if [[ -n "$_rs_backup" ]]; then
            echo "  The pre-reset ruleset dump is kept for inspection only (never loaded automatically): $_rs_backup" >&2
        else
            echo "  No pre-reset ruleset dump exists: the backup FAILED at step 2." >&2
        fi
        declare -f nftban_plan_txn_abort >/dev/null 2>&1 && nftban_plan_txn_abort || true
        return 1
    fi

    # Step 5: Re-sync system whitelist (lockout protection)
    [[ "$quiet" == "false" ]] && echo "  [5/11] Re-syncing system whitelist..."
    nftban whitelist sync >/dev/null 2>&1 || true

    # Step 6 (v1.50.1): Re-apply DDoS protection if enabled
    [[ "$quiet" == "false" ]] && echo "  [6/11] Re-applying protection modules..."
    # v1.228.7: canonical effective-config authority.
    local _ddos_enabled="false"
    nftban_module_effective_enabled ddos DDOS_ENABLED && _ddos_enabled="true"
    if [[ "$_ddos_enabled" == "true" ]]; then
        nftban ddos reload 2>/dev/null || {
            [[ "$quiet" == "false" ]] && echo "    Warning: DDoS reload failed" || true
        }
    fi

    # Step 7 (v1.50.1): Re-apply portscan if enabled
    [[ "$quiet" == "false" ]] && echo "  [7/11] Re-applying portscan detection..."
    # v1.228.7: canonical effective-config authority (fixes the case the old
    # .local-then-main read could not express: main=true + .local=false = off).
    local _portscan_enabled="false"
    nftban_module_effective_enabled portscan PORTSCAN_ENABLED && _portscan_enabled="true"
    if [[ "$_portscan_enabled" == "true" ]]; then
        nftban portscan reload 2>/dev/null || {
            [[ "$quiet" == "false" ]] && echo "    Warning: Portscan reload failed" || true
        }
    fi

    # Step 8 (v1.50.1, v1.81.0 key fix): Re-apply botguard if enabled
    [[ "$quiet" == "false" ]] && echo "  [8/11] Re-applying BotGuard..."
    if _firewall_botguard_is_enabled; then
        # v1.238 D1/D2: apply, never write the operator's choice
        # stderr stays suppressed (support-bundle redaction is P12-R02-B); `nftban botguard apply` shows the reason.
        nftban botguard apply >/dev/null 2>/dev/null || {
            [[ "$quiet" == "false" ]] && echo "    Warning: BotGuard apply failed. Run: nftban botguard apply (shows the reason)" || true
        }
    fi

    # Step 9: Re-sync feeds (v1.50.1: auto-restore)
    # See _fw_recover_producer: this site also discarded stderr and status and
    # printed no outcome at all.
    [[ "$quiet" == "false" ]] && echo "  [9/11] Re-syncing threat feeds..."
    _nftban_dsr_load 2>/dev/null || true
    _fw_recover_producer feeds "    " || true

    # Step 10: Re-sync geoban (v1.50.1: auto-restore)
    [[ "$quiet" == "false" ]] && echo "  [10/11] Re-syncing GeoBan..."
    _fw_recover_producer geoban "    " || true

    # ⛔ v1.229.11 LANE 6A: COMMIT LAST — see firewall_reload.
    if declare -f nftban_plan_txn_commit >/dev/null 2>&1; then
        nftban_plan_txn_commit || {
            [[ "$quiet" == "false" ]] && echo "  Warning: convergence NOT committed — generation unchanged." >&2 || true
        }
    fi

    # Step 11: Restart services
    # Back to the state they had before the reset; never an unrequested start.
    [[ "$quiet" == "false" ]] && echo "  [11/11] Restoring NFTBan services to their previous state..."
    [[ "$_rs_timer_was" == "active" ]] && { systemctl start nftban-maintenance.timer 2>/dev/null || true; }
    [[ "$_rs_daemon_was" == "active" ]] && { systemctl start nftband 2>/dev/null || true; }

    # v1.235 PORT-ALLOW-NOT-REPLAYED-AFTER-REBUILD: reset loaded a clean schema, so
    # the port_allow_* sets are empty. Grants go through the daemon, which was just
    # started: wait briefly for its socket, then replay. If it is not up yet the
    # replay reports UNMEASURED and the maintenance cycle applies them.
    if declare -F nftban_port_allow_replay >/dev/null 2>&1 \
       || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_port_allow.sh" 2>/dev/null; then
        local _pa_try=0 _pa_out="" _pa_rc=0
        while [[ $_pa_try -lt 10 ]] && ! nft_ipc_is_daemon_running 2>/dev/null; do
            sleep 1; _pa_try=$(( _pa_try + 1 ))
        done
        _pa_out=$(nftban_port_allow_replay 2>&1) || _pa_rc=$?
        [[ "$quiet" == "false" ]] && echo "    ${_pa_out}"
        [[ $_pa_rc -eq 1 ]] && echo "    WARNING: some per-IP port grants were not re-applied (${_pa_out}); maintenance retries within 15 min" >&2
    fi

    [[ "$quiet" == "false" ]] && echo ""
    [[ "$quiet" == "false" ]] && echo "Firewall reset complete!"
    if [[ -n "$_rs_backup" ]]; then
        [[ "$quiet" == "false" ]] && echo "Backup saved to: $_rs_backup"
    else
        echo "WARNING: no backup was saved: the ruleset backup FAILED at step 2" >&2
    fi

    return 0
}

# =============================================================================
# SUBCOMMAND: RESTORE (Enterprise Rollback)
# =============================================================================

firewall_restore() {
    # Enterprise rollback - restore previous firewall state
    # Usage: nftban firewall restore <action>
    # Actions:
    #   list      - Show available backups
    #   backup    - Create manual backup
    #   <file>    - Restore from specific backup file
    #   fail2ban  - Re-enable fail2ban
    #   csf       - Re-enable CSF
    #   ufw       - Re-enable UFW
    #   firewalld - Re-enable firewalld

    local action="${1:-list}"
    shift 2>/dev/null || true

    case "$action" in
        -h|--help|help)
            show_restore_help
            return 0
            ;;
        list)
            _restore_list_backups
            ;;
        backup)
            _restore_create_backup "$@"
            ;;
        fail2ban|csf|ufw|firewalld)
            _restore_previous_firewall "$action"
            ;;
        *)
            # Assume it's a backup file path
            if [[ -f "$action" ]]; then
                _restore_from_file "$action"
            elif [[ -f "/var/lib/nftban/backup/$action" ]]; then
                _restore_from_file "/var/lib/nftban/backup/$action"
            else
                echo "ERROR: Unknown action or backup file not found: $action" >&2
                show_restore_help
                return 1
            fi
            ;;
    esac
}

_restore_list_backups() {
    local backup_dir="/var/lib/nftban/backup"

    echo "Available NFTBan Backups"
    echo "========================"
    echo ""

    if [[ ! -d "$backup_dir" ]]; then
        echo "No backup directory found: $backup_dir"
        return 0
    fi

    local count=0
    for f in "$backup_dir"/ruleset_*.nft; do
        [[ -f "$f" ]] || continue
        local fname
        fname=$(basename "$f")
        local fsize
        fsize=$(stat -c%s "$f" 2>/dev/null || echo "?")
        local fdate
        fdate=$(stat -c%y "$f" 2>/dev/null | cut -d. -f1 || echo "?")
        printf "  %-40s %8s bytes  %s\n" "$fname" "$fsize" "$fdate"
        count=$((count + 1))
    done

    if [[ $count -eq 0 ]]; then
        echo "  No backups found"
    fi

    echo ""
    echo "To restore: nftban firewall restore <filename>"
}

_restore_create_backup() {
    local backup_dir="/var/lib/nftban/backup"
    local label="${1:-manual}"

    mkdir -p "$backup_dir" || return 1

    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)
    local backup_file="$backup_dir/ruleset_${label}_$timestamp.nft"

    echo "Creating backup..."
    if nft list ruleset > "$backup_file" 2>/dev/null; then
        echo "Backup saved: $backup_file"
        return 0
    else
        echo "ERROR: Failed to create backup" >&2
        return 1
    fi
}

# _restore_extract_nftban_txn <backup_file> <txn_out>
#
# v1.235 RESTORE-FROM-FILE-FLUSHES-FOREIGN-TABLES (A1). A backup is a full
# `nft list ruleset` and `firewall restore <path>` accepts any file, so restore must
# never apply the file itself. This extracts ONLY `table ip nftban` and
# `table ip6 nftban`, refuses anything that is not a plain table block, and writes
# the exact transaction restore will validate and load:
#
#   table ip nftban {}      <- idempotent create, so the delete below cannot fail
#   delete table ip nftban
#   <the backup's ip nftban block>
#   (same for ip6)
#
# Top level may hold only blank lines, `#` comments and `table <family> <name> {…}`
# blocks; any other statement (flush/delete/add/include/define/…, a bare rule, an
# unterminated block) is REFUSED. Braces inside double-quoted strings and after a
# `#` comment are not counted; an unbalanced quote is REFUSED. Inside the kept
# blocks, include/define/flush/delete/destroy/reset and `$variable` references are
# REFUSED. Both nftban families must be present exactly once. Foreign tables are
# reported on stderr and never applied.
# Returns 0 on success (txn written), 2 when the backup is refused.
_restore_extract_nftban_txn() {
    local backup_file="$1" txn_out="$2"
    awk -v txn="$txn_out" '
        function refuse(msg) { printf "REFUSED: %s (line %d)\n", msg, NR > "/dev/stderr"; bad = 1; exit 2 }
        # Count braces on one line, outside double quotes and before a # comment.
        # Sets the global `delta`; refuses an unbalanced quote.
        function scan(s,    i, c, inq, esc) {
            delta = 0; inq = 0; esc = 0
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (inq) {
                    if (esc) { esc = 0; continue }
                    if (c == "\\") { esc = 1; continue }
                    if (c == "\"") inq = 0
                    continue
                }
                if (c == "\"") { inq = 1; continue }
                if (c == "#") break
                if (c == "{") delta++
                else if (c == "}") delta--
                else if (c == "$" && keep) refuse("variable reference inside an nftban table")
            }
            if (inq) refuse("unbalanced double quote")
        }
        BEGIN { depth = 0; keep = 0; bad = 0 }
        {
            line = $0
            sub(/\r$/, "", line)
            t = line; sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
            if (depth == 0) {
                if (t == "" || substr(t, 1, 1) == "#") next
                if (t !~ /^table[ \t]+[A-Za-z0-9_]+[ \t]+[A-Za-z0-9_.-]+[ \t]*\{$/)
                    refuse("unexpected top-level statement: " t)
                split(t, f, /[ \t]+/); fam = f[2]; name = f[3]; sub(/\{$/, "", name)
                keep = ((fam == "ip" || fam == "ip6") && name == "nftban")
                if (keep) {
                    if (seen[fam]) refuse("duplicate table " fam " nftban")
                    seen[fam] = 1; cur = fam; buf[cur] = ""
                } else {
                    foreign[++nf] = fam " " name
                }
                scan(line); depth = delta
                if (keep) buf[cur] = buf[cur] line "\n"
                if (depth <= 0) refuse("table block opened and closed on one line")
                next
            }
            if (keep && t ~ /^(include|define|flush|delete|destroy|reset)([ \t]|$)/)
                refuse("forbidden statement inside an nftban table: " t)
            scan(line); depth += delta
            if (depth < 0) refuse("unbalanced closing brace")
            if (keep) buf[cur] = buf[cur] line "\n"
            if (depth == 0) keep = 0
        }
        END {
            if (bad) exit 2
            if (depth != 0) { printf "REFUSED: unterminated table block\n" > "/dev/stderr"; exit 2 }
            if (!seen["ip"] || !seen["ip6"]) {
                printf "REFUSED: backup must contain both table ip nftban and table ip6 nftban\n" > "/dev/stderr"; exit 2
            }
            for (i = 1; i <= nf; i++) printf "  foreign table in backup — NOT restored: %s\n", foreign[i] > "/dev/stderr"
            printf "table ip nftban {}\ndelete table ip nftban\n%s", buf["ip"] > txn
            printf "table ip6 nftban {}\ndelete table ip6 nftban\n%s", buf["ip6"] > txn
            close(txn)
        }
    ' "$backup_file"
}

_restore_from_file() {
    local backup_file="$1"

    echo "Restoring from: $backup_file"
    echo ""

    # v1.235 A1: the backup is never applied as a whole. Only the nftban tables are
    # extracted into one transaction, that exact transaction is validated, and it is
    # loaded atomically. Foreign tables (Docker, ip raw, operator, panel) are left as
    # they are live: there is no `flush ruleset` on this path any more.
    local _txn_dir _txn
    # mktemp -d creates it 0700; no chmod afterwards (no fsetid in nftband_t).
    _txn_dir=$(nftban_mktemp_dir nftban-restore) || { echo "ERROR: cannot create a private work directory" >&2; return 1; }
    _txn="$_txn_dir/restore-nftban.nft"

    echo "[1/4] Extracting the nftban tables from the backup..."
    if ! _restore_extract_nftban_txn "$backup_file" "$_txn"; then
        echo "ERROR: backup refused — nothing was changed" >&2
        rm -rf "$_txn_dir"
        return 1
    fi

    echo "[2/4] Validating the restore transaction..."
    if ! nft -c -f "$_txn" 2>&1; then
        echo "ERROR: restore transaction failed validation — nothing was changed" >&2
        rm -rf "$_txn_dir"
        return 1
    fi

    # Stop NFTBan services only once the transaction is known to be valid.
    echo "[3/4] Stopping NFTBan services and applying the transaction..."
    systemctl stop nftban-maintenance.timer 2>/dev/null || true
    systemctl stop nftband 2>/dev/null || true

    local _rc=0
    if ! nftban_nft_write -f "$_txn" 2>&1; then
        # One atomic transaction: on failure the kernel keeps the pre-restore ruleset.
        echo "ERROR: restore transaction failed to load — the previous ruleset is still active" >&2
        _rc=1
    else
        local _wl_why
        _wl_why="$(nftban_whitelist_exact_stored)" \
            || echo "WARNING: whitelist not written exactly after the restore ($_wl_why); the loaded entries stay, the next 'nftban sync' corrects them" >&2
    fi
    rm -rf "$_txn_dir"

    echo "[4/4] Restarting NFTBan services..."
    systemctl start nftban-maintenance.timer 2>/dev/null || true
    systemctl start nftband 2>/dev/null || true

    [[ $_rc -eq 0 ]] || return 1
    echo ""
    echo "Restore complete! (nftban tables restored; other tables untouched)"
}

_restore_previous_firewall() {
    # =========================================================================
    # v1.229.x R2 (decision O1) — LEGACY RESTORE AUTHORITY NEUTRALIZED
    # =========================================================================
    # This path previously ran, for ALL FOUR targets, an unconditional prefix:
    #
    #   [1/4] systemctl stop/disable nftban-maintenance.timer , nftband
    #   [2/4] nft delete table ip nftban ; nft delete table ip6 nftban
    #   [3/4] <attempt to start the replacement firewall>
    #
    # NFTBan's kernel authority was destroyed at step 2 BEFORE the replacement
    # was proven able to start. When step 3 could not succeed — target
    # uninstalled, unit masked, or the binary renamed by takeover — the host
    # was left with no NFTBan tables AND no working replacement:
    #
    #   REPLACEMENT_NOT_PROVEN + NFTBAN_AUTHORITY_ALREADY_DESTROYED
    #     = FAILED_NO_FIREWALL
    #
    # That ordering is unsafe for every target, which is why all four are
    # neutralized rather than only the ones lacking a successor. It was also
    # ungated (no confirmation, dry-run or refusal), untested, and duplicated a
    # safer Go restore authority that refuses ufw/firewalld outright and gates
    # csf behind typed preconditions.
    #
    # The commands are deliberately KEPT so operator UX and scripts do not
    # silently change shape — they now refuse. This function MUST NOT:
    #   mutate NFTBan services · delete nft tables · start a foreign service ·
    #   execute a foreign vendor binary.
    # It returns non-zero so callers cannot mistake refusal for success.
    #
    # Successor status differs per target and is stated honestly below rather
    # than papered over as generic cleanup.
    # =========================================================================
    local firewall="$1"

    echo "Legacy restore path DISABLED for safety: $firewall" >&2
    echo "" >&2
    echo "  The legacy rollback deleted NFTBan's nftables tables BEFORE proving the" >&2
    echo "  replacement firewall could start. A failure after that point left the host" >&2
    echo "  with no firewall at all, so the path has been withdrawn for every target." >&2
    echo "" >&2

    case "$firewall" in
        csf)
            echo "  CSF: an evidence-gated restore engine exists in the installer, but it is" >&2
            echo "  intentionally not releasable until its safety verification is complete." >&2
            ;;
        ufw)
            echo "  UFW: automatic restore is not currently authorized." >&2
            ;;
        firewalld)
            echo "  firewalld: automatic restore is not currently authorized." >&2
            ;;
        fail2ban)
            echo "  Fail2Ban: legacy automatic restore has been withdrawn because no" >&2
            echo "  evidence-gated replacement currently exists. This is a deliberate" >&2
            echo "  capability withdrawal, not an oversight." >&2
            ;;
    esac

    echo "" >&2
    echo "  No changes were made. NFTBan services, nftables tables and $firewall" >&2
    echo "  were all left exactly as they were." >&2
    echo "" >&2
    echo "  To hand the firewall back manually, consult the runbook for your" >&2
    echo "  platform — an operator-driven transition can verify each step before" >&2
    echo "  the previous authority is removed, which this automated path could not." >&2

    return 1
}

# =============================================================================
# SUBCOMMAND: RECORD (Schema Snapshot for Audit/Comparison)
# =============================================================================

firewall_record() {
    # Snapshot current live nft schema to JSON for audit/comparison.
    # Usage: nftban firewall record [--output <path>] [--json] [--diff <path>]

    local output_file="/var/lib/nftban/schema/schema_record.json"
    local to_stdout=false
    local diff_file=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --output|-o)
                shift
                if [[ $# -eq 0 || "$1" == -* ]]; then
                    echo "ERROR: --output requires a file path" >&2
                    return 1
                fi
                output_file="$1"
                shift
                ;;
            --json)
                to_stdout=true
                shift
                ;;
            --diff|-d)
                shift
                if [[ $# -eq 0 || "$1" == -* ]]; then
                    echo "ERROR: --diff requires a file path" >&2
                    return 1
                fi
                diff_file="$1"
                shift
                ;;
            -h|--help)
                show_record_help
                return 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                echo "Try 'nftban firewall record --help' for more information." >&2
                return 1
                ;;
        esac
    done

    # Diff mode: compare current schema against a previously recorded file
    if [[ -n "$diff_file" ]]; then
        _firewall_record_diff "$diff_file"
        return $?
    fi

    # Ensure jq is available (required for JSON generation)
    if ! command -v jq &>/dev/null; then
        echo "ERROR: jq is required for schema recording. Install with: apt install jq" >&2
        return 1
    fi

    # Ensure nft_schema.sh is loaded
    if [[ -z "${NFTBAN_NFT_SCHEMA_LOADED:-}" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/lib/nft_schema.sh" || {
                echo "ERROR: Cannot load nft_schema.sh" >&2
                return 1
            }
        fi
    fi

    # Get nftban version
    local nftban_version="unknown"
    if [[ -f /VERSION ]]; then
        nftban_version=$(cat /VERSION 2>/dev/null | tr -d '[:space:]')
    fi

    # ── Collect table information ──
    local tables_json="[]"
    local existing_tables
    existing_tables=$(nft list tables 2>/dev/null || true)
    local table_arr=()
    if echo "$existing_tables" | grep -q "^table ${NFTBAN_TABLE_IPV4}$"; then
        table_arr+=("\"${NFTBAN_TABLE_IPV4}\"")
    fi
    if echo "$existing_tables" | grep -q "^table ${NFTBAN_TABLE_IPV6}$"; then
        table_arr+=("\"${NFTBAN_TABLE_IPV6}\"")
    fi
    if [[ ${#table_arr[@]} -gt 0 ]]; then
        tables_json=$(printf '%s\n' "${table_arr[@]}" | jq -s '.')
    fi

    # ── Collect set information (IPv4) ──
    local ipv4_sets_json="{}"
    local ipv4_set_entries=""
    for set_name in "${!NFTBAN_IPV4_SETS[@]}"; do
        local set_spec="${NFTBAN_IPV4_SETS[$set_name]}"
        local _expected_type _expected_flags
        IFS='|' read -r _expected_type _expected_flags _ <<< "$set_spec"

        # A snapshot is evidence, so it must record what was OBSERVED, not a
        # default that looks like an observation. Reading the set can end three
        # ways and they are not interchangeable: read-and-present, read-and-
        # absent, and could-not-read. The old form collapsed the last two into
        # type="missing" with empty flags and 0 elements, so a snapshot taken
        # while nft was unreadable became durable evidence that the sets did
        # not exist — and later drift comparisons trusted it.
        local count=0 set_info="" read_state="absent"
        local actual_type="" actual_flags=""
        if set_info=$(nft list set ip nftban "$set_name" 2>/dev/null); then
            if nftban_has_non_whitespace "$set_info"; then
                read_state="present"
                count=$(nftban_nft_count_set ip nftban "$set_name" 2>/dev/null || echo 0)
                # Parsed from TEXT output, which carries the full flag list on
                # every supported nft version (the omission that hid limiters
                # on 1.0.2 is specific to the -j JSON representation).
                actual_type=$(printf '%s\n' "$set_info" | grep -oP 'type \K[a-z0-9_]+' | head -1 || true)
                actual_flags=$(printf '%s\n' "$set_info" | grep -oP 'flags \K[a-z,]+' | head -1 || true)
            else
                read_state="unknown"   # rc=0, no output: nothing was established
            fi
        elif declare -f nftban_nft_probe_set >/dev/null 2>&1 &&
             nftban_nft_probe_set ip nftban "$set_name" firewall_snapshot 2>/dev/null &&
             [[ "$NFTBAN_NFT_PROBE_VERDICT" == "$NFTBAN_NFT_PROBE_ABSENT" ]]; then
            read_state="absent"        # positively proven absent
        else
            read_state="unknown"       # read failed; existence NOT established
        fi

        local entry
        if [[ "$read_state" == "unknown" ]]; then
            entry=$(jq -n '{type: "unknown", flags: null, elements: null, read_state: "unknown"}')
        else
            entry=$(jq -n \
                --arg type "${actual_type:-missing}" \
                --arg flags "${actual_flags:-}" \
                --argjson elements "${count:-0}" \
                --arg state "$read_state" \
                '{type: $type, flags: $flags, elements: $elements, read_state: $state}')
        fi
        ipv4_set_entries="${ipv4_set_entries}$(jq -n --arg k "$set_name" --argjson v "$entry" '{($k): $v}')"$'\n'
    done
    if [[ -n "$ipv4_set_entries" ]]; then
        ipv4_sets_json=$(echo "$ipv4_set_entries" | jq -s 'add')
    fi

    # ── Collect set information (IPv6) ──
    local ipv6_sets_json="{}"
    local ipv6_set_entries=""
    for set_name in "${!NFTBAN_IPV6_SETS[@]}"; do
        local set_spec="${NFTBAN_IPV6_SETS[$set_name]}"
        local _expected_type _expected_flags
        IFS='|' read -r _expected_type _expected_flags _ <<< "$set_spec"

        # A snapshot is evidence, so it must record what was OBSERVED, not a
        # default that looks like an observation. Reading the set can end three
        # ways and they are not interchangeable: read-and-present, read-and-
        # absent, and could-not-read. The old form collapsed the last two into
        # type="missing" with empty flags and 0 elements, so a snapshot taken
        # while nft was unreadable became durable evidence that the sets did
        # not exist — and later drift comparisons trusted it.
        local count=0 set_info="" read_state="absent"
        local actual_type="" actual_flags=""
        if set_info=$(nft list set ip6 nftban "$set_name" 2>/dev/null); then
            if nftban_has_non_whitespace "$set_info"; then
                read_state="present"
                count=$(nftban_nft_count_set ip6 nftban "$set_name" 2>/dev/null || echo 0)
                # Parsed from TEXT output, which carries the full flag list on
                # every supported nft version (the omission that hid limiters
                # on 1.0.2 is specific to the -j JSON representation).
                actual_type=$(printf '%s\n' "$set_info" | grep -oP 'type \K[a-z0-9_]+' | head -1 || true)
                actual_flags=$(printf '%s\n' "$set_info" | grep -oP 'flags \K[a-z,]+' | head -1 || true)
            else
                read_state="unknown"   # rc=0, no output: nothing was established
            fi
        elif declare -f nftban_nft_probe_set >/dev/null 2>&1 &&
             nftban_nft_probe_set ip6 nftban "$set_name" firewall_snapshot 2>/dev/null &&
             [[ "$NFTBAN_NFT_PROBE_VERDICT" == "$NFTBAN_NFT_PROBE_ABSENT" ]]; then
            read_state="absent"        # positively proven absent
        else
            read_state="unknown"       # read failed; existence NOT established
        fi

        local entry
        if [[ "$read_state" == "unknown" ]]; then
            entry=$(jq -n '{type: "unknown", flags: null, elements: null, read_state: "unknown"}')
        else
            entry=$(jq -n \
                --arg type "${actual_type:-missing}" \
                --arg flags "${actual_flags:-}" \
                --argjson elements "${count:-0}" \
                --arg state "$read_state" \
                '{type: $type, flags: $flags, elements: $elements, read_state: $state}')
        fi
        ipv6_set_entries="${ipv6_set_entries}$(jq -n --arg k "$set_name" --argjson v "$entry" '{($k): $v}')"$'\n'
    done
    if [[ -n "$ipv6_set_entries" ]]; then
        ipv6_sets_json=$(echo "$ipv6_set_entries" | jq -s 'add')
    fi

    # ── Collect chain information ──
    local ipv4_chains_json="{}"
    local ipv4_chain_entries=""
    for chain_name in "${!NFTBAN_IPV4_CHAINS[@]}"; do
        local chain_spec="${NFTBAN_IPV4_CHAINS[$chain_name]}"
        local chain_type chain_hook chain_priority _chain_policy
        IFS='|' read -r chain_type chain_hook chain_priority _chain_policy _ <<< "$chain_spec"

        local actual_policy=""
        if nft list chain ip nftban "$chain_name" &>/dev/null; then
            local chain_info
            chain_info=$(nft list chain ip nftban "$chain_name" 2>/dev/null || true)
            chain_info=$(echo "$chain_info" | head -3)
            actual_policy=$(echo "$chain_info" | grep -oP 'policy \K[a-z]+' || true)
        fi

        local entry
        entry=$(jq -n \
            --arg type "$chain_type" \
            --arg hook "$chain_hook" \
            --argjson priority "$chain_priority" \
            --arg policy "${actual_policy:-missing}" \
            '{type: $type, hook: $hook, priority: $priority, policy: $policy}')
        ipv4_chain_entries="${ipv4_chain_entries}$(jq -n --arg k "$chain_name" --argjson v "$entry" '{($k): $v}')"$'\n'
    done
    if [[ -n "$ipv4_chain_entries" ]]; then
        ipv4_chains_json=$(echo "$ipv4_chain_entries" | jq -s 'add')
    fi

    local ipv6_chains_json="{}"
    local ipv6_chain_entries=""
    for chain_name in "${!NFTBAN_IPV6_CHAINS[@]}"; do
        local chain_spec="${NFTBAN_IPV6_CHAINS[$chain_name]}"
        local chain_type chain_hook chain_priority _chain_policy
        IFS='|' read -r chain_type chain_hook chain_priority _chain_policy _ <<< "$chain_spec"

        local actual_policy=""
        if nft list chain ip6 nftban "$chain_name" &>/dev/null; then
            local chain_info
            chain_info=$(nft list chain ip6 nftban "$chain_name" 2>/dev/null || true)
            chain_info=$(echo "$chain_info" | head -3)
            actual_policy=$(echo "$chain_info" | grep -oP 'policy \K[a-z]+' || true)
        fi

        local entry
        entry=$(jq -n \
            --arg type "$chain_type" \
            --arg hook "$chain_hook" \
            --argjson priority "$chain_priority" \
            --arg policy "${actual_policy:-missing}" \
            '{type: $type, hook: $hook, priority: $priority, policy: $policy}')
        ipv6_chain_entries="${ipv6_chain_entries}$(jq -n --arg k "$chain_name" --argjson v "$entry" '{($k): $v}')"$'\n'
    done
    if [[ -n "$ipv6_chain_entries" ]]; then
        ipv6_chains_json=$(echo "$ipv6_chain_entries" | jq -s 'add')
    fi

    # ── Collect rule order validation ──
    local rule_order_json="{}"
    local ip_wl_before_bl=false ip_bl_before_est=false
    local ip6_wl_before_bl=false ip6_bl_before_est=false

    for family in ip ip6; do
        local wl_set="whitelist_ipv4" bl_set="blacklist_ipv4"
        [[ "$family" == "ip6" ]] && wl_set="whitelist_ipv6" && bl_set="blacklist_ipv6"

        local rules
        rules=$(nft -a list chain "$family" nftban input 2>/dev/null || true)
        [[ -z "$rules" ]] && continue

        local wl_h bl_h est_h
        wl_h=$(echo "$rules" | grep -E "@${wl_set}.*accept" | grep -oP 'handle \K[0-9]+' | head -1 || true)
        bl_h=$(echo "$rules" | grep -E "@${bl_set}.*drop" | grep -oP 'handle \K[0-9]+' | head -1 || true)
        est_h=$(echo "$rules" | grep -E 'ct state.*established' | grep -oP 'handle \K[0-9]+' | head -1 || true)

        wl_h=${wl_h:-0}; bl_h=${bl_h:-0}; est_h=${est_h:-0}

        local wl_bl=false bl_est=false
        [[ $wl_h -gt 0 && $bl_h -gt 0 && $wl_h -lt $bl_h ]] && wl_bl=true
        [[ $bl_h -gt 0 && $est_h -gt 0 && $bl_h -lt $est_h ]] && bl_est=true

        if [[ "$family" == "ip" ]]; then
            ip_wl_before_bl=$wl_bl
            ip_bl_before_est=$bl_est
        else
            ip6_wl_before_bl=$wl_bl
            ip6_bl_before_est=$bl_est
        fi
    done

    rule_order_json=$(jq -n \
        --argjson ip_wl "$ip_wl_before_bl" \
        --argjson ip_bl "$ip_bl_before_est" \
        --argjson ip6_wl "$ip6_wl_before_bl" \
        --argjson ip6_bl "$ip6_bl_before_est" \
        '{ip: {whitelist_before_blacklist: $ip_wl, blacklist_before_established: $ip_bl}, ip6: {whitelist_before_blacklist: $ip6_wl, blacklist_before_established: $ip6_bl}}')

    # ── Run validation checks ──
    local tables_ok=false sets_ok=false chains_ok=false types_ok=false rule_order_ok=false
    nftban_nft_validate_tables &>/dev/null && tables_ok=true
    nftban_nft_validate_sets &>/dev/null && sets_ok=true
    nftban_nft_validate_chains &>/dev/null && chains_ok=true
    nftban_nft_validate_set_flags &>/dev/null && types_ok=true
    nftban_nft_validate_rule_order &>/dev/null && rule_order_ok=true

    local overall="PASS"
    if [[ "$tables_ok" != "true" || "$sets_ok" != "true" || "$chains_ok" != "true" || "$types_ok" != "true" || "$rule_order_ok" != "true" ]]; then
        overall="FAIL"
    fi

    local validation_json
    validation_json=$(jq -n \
        --argjson tables_ok "$tables_ok" \
        --argjson sets_ok "$sets_ok" \
        --argjson chains_ok "$chains_ok" \
        --argjson types_ok "$types_ok" \
        --argjson rule_order_ok "$rule_order_ok" \
        --arg overall "$overall" \
        '{tables_ok: $tables_ok, sets_ok: $sets_ok, chains_ok: $chains_ok, types_ok: $types_ok, rule_order_ok: $rule_order_ok, overall: $overall}')

    # ── Assemble final JSON ──
    local recorded_at
    recorded_at=$(date -Is 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S%z')

    local final_json
    final_json=$(jq -n \
        --arg recorded_at "$recorded_at" \
        --arg nftban_version "$nftban_version" \
        --argjson tables "$tables_json" \
        --argjson ipv4_sets "$ipv4_sets_json" \
        --argjson ipv6_sets "$ipv6_sets_json" \
        --argjson ipv4_chains "$ipv4_chains_json" \
        --argjson ipv6_chains "$ipv6_chains_json" \
        --argjson rule_order "$rule_order_json" \
        --argjson validation "$validation_json" \
        '{
            recorded_at: $recorded_at,
            nftban_version: $nftban_version,
            schema: {
                tables: $tables,
                sets: {
                    "ip nftban": $ipv4_sets,
                    "ip6 nftban": $ipv6_sets
                },
                chains: {
                    "ip nftban": $ipv4_chains,
                    "ip6 nftban": $ipv6_chains
                },
                rule_order: $rule_order,
                validation: $validation
            }
        }')

    # ── Output ──
    if [[ "$to_stdout" == "true" ]]; then
        echo "$final_json"
    else
        # Write to file
        local output_dir
        output_dir=$(dirname "$output_file")
        if [[ ! -d "$output_dir" ]]; then
            mkdir -p "$output_dir" 2>/dev/null || {
                echo "ERROR: Cannot create directory: $output_dir" >&2
                return 1
            }
        fi
        echo "$final_json" > "$output_file" || {
            echo "ERROR: Cannot write to: $output_file" >&2
            return 1
        }
        echo "Schema recorded to: $output_file"
        echo "Version: $nftban_version"
        echo "Validation: $overall"
        echo "Tables: $(echo "$tables_json" | jq -r 'length') | Sets: $((${#NFTBAN_IPV4_SETS[@]} + ${#NFTBAN_IPV6_SETS[@]})) | Chains: $((${#NFTBAN_IPV4_CHAINS[@]} + ${#NFTBAN_IPV6_CHAINS[@]}))"
    fi

    return 0
}

_firewall_record_diff() {
    # Compare current live schema against a previously recorded JSON file
    local baseline_file="$1"

    if [[ ! -f "$baseline_file" ]]; then
        echo "ERROR: Baseline file not found: $baseline_file" >&2
        return 1
    fi

    if ! command -v jq &>/dev/null; then
        echo "ERROR: jq is required for schema diff. Install with: apt install jq" >&2
        return 1
    fi

    # Validate JSON
    if ! jq empty "$baseline_file" 2>/dev/null; then
        echo "ERROR: Invalid JSON in baseline file: $baseline_file" >&2
        return 1
    fi

    # Record current state to temp file
    local current_file
    current_file=$(nftban_mktemp nftban_schema_current .json) || return 1

    # Capture current schema to stdout
    firewall_record --json > "$current_file" 2>/dev/null || {
        echo "ERROR: Failed to record current schema" >&2
        rm -f "$current_file"
        return 1
    }

    local baseline_time baseline_version
    baseline_time=$(jq -r '.recorded_at // "unknown"' "$baseline_file")
    baseline_version=$(jq -r '.nftban_version // "unknown"' "$baseline_file")
    local current_version
    current_version=$(jq -r '.nftban_version // "unknown"' "$current_file")

    echo "NFTBan Schema Diff"
    echo "==================="
    echo ""
    echo "Baseline: $baseline_file"
    echo "  Recorded: $baseline_time"
    echo "  Version:  $baseline_version"
    echo ""
    echo "Current:"
    echo "  Version:  $current_version"
    echo ""

    local changes=0

    # Compare tables
    local baseline_tables current_tables
    baseline_tables=$(jq -r '.schema.tables // [] | sort | .[]' "$baseline_file" 2>/dev/null)
    current_tables=$(jq -r '.schema.tables // [] | sort | .[]' "$current_file" 2>/dev/null)

    if [[ "$baseline_tables" != "$current_tables" ]]; then
        echo "Tables: CHANGED"
        local added removed
        added=$(comm -13 <(echo "$baseline_tables" | sort) <(echo "$current_tables" | sort) 2>/dev/null || true)
        removed=$(comm -23 <(echo "$baseline_tables" | sort) <(echo "$current_tables" | sort) 2>/dev/null || true)
        [[ -n "$added" ]] && echo "  Added: $added"
        [[ -n "$removed" ]] && echo "  Removed: $removed"
        changes=$((changes + 1))
    else
        echo "Tables: unchanged"
    fi

    # Compare sets (count changes)
    echo ""
    echo "Set Element Counts:"
    for table_key in "ip nftban" "ip6 nftban"; do
        local jq_key="$table_key"
        local baseline_sets current_sets
        baseline_sets=$(jq -r --arg t "$jq_key" '.schema.sets[$t] // {} | keys[]' "$baseline_file" 2>/dev/null | sort)
        current_sets=$(jq -r --arg t "$jq_key" '.schema.sets[$t] // {} | keys[]' "$current_file" 2>/dev/null | sort)

        for set_name in $(echo -e "${baseline_sets}\n${current_sets}" | sort -u); do
            local b_count c_count
            b_count=$(jq -r --arg t "$jq_key" --arg s "$set_name" '.schema.sets[$t][$s].elements // 0' "$baseline_file" 2>/dev/null)
            c_count=$(jq -r --arg t "$jq_key" --arg s "$set_name" '.schema.sets[$t][$s].elements // 0' "$current_file" 2>/dev/null)
            nftban_uint_vars b_count c_count
            if [[ "$b_count" != "$c_count" ]]; then
                local delta=$((c_count - b_count))
                local sign="+"
                [[ $delta -lt 0 ]] && sign=""
                echo "  ${table_key} ${set_name}: ${b_count} -> ${c_count} (${sign}${delta})"
                changes=$((changes + 1))
            fi
        done
    done

    # Compare validation results
    echo ""
    local baseline_overall current_overall
    baseline_overall=$(jq -r '.schema.validation.overall // "unknown"' "$baseline_file" 2>/dev/null)
    current_overall=$(jq -r '.schema.validation.overall // "unknown"' "$current_file" 2>/dev/null)
    if [[ "$baseline_overall" != "$current_overall" ]]; then
        echo "Validation: ${baseline_overall} -> ${current_overall}"
        changes=$((changes + 1))
    else
        echo "Validation: ${current_overall} (unchanged)"
    fi

    echo ""
    if [[ $changes -eq 0 ]]; then
        echo "Result: No differences detected"
    else
        echo "Result: ${changes} change(s) detected"
    fi

    rm -f "$current_file"
    return 0
}

# =============================================================================
# HELP FUNCTIONS
# =============================================================================

show_firewall_help() {
    cat <<'EOF'
Usage: nftban firewall <subcommand> [options]

Firewall structure validation, IP/port checking, and management.

Overview:
  status        Quick overview (tables, sets, services, conflicts)
  stats         Show firewall statistics (tables, chains, sets, IPs)

Validation & Diagnostics:
  validate      Validate nftables structure (use --strict for full check)
  conflicts     Detect conflicting firewalls (fail2ban, ufw, etc.)
  check         Check if IP or port is blocked/allowed
  logs          View and filter firewall logs
  record        Snapshot current nft schema to JSON for audit/comparison
  ssh-audit     Report sshd listeners vs ssh_ports vs declared external admin ports
  transition-health  Report (status) or acknowledge (ack) the firewall-transition
                health alarm; 'ack' clears a RESOLVED alarm (refuses if breached)

Operations:
  init          Initialize firewall tables (alias for rebuild)
  reload        Reload nftables ruleset from config
  rebuild       Rebuild schema (fix corruption, keeps IPs)
  reset         Complete reset (flush all, rebuild clean)
  restore       Restore the NFTBan rules from a backup file (list | backup | <file>)
  takeover      Disarm conflicting external firewalls (CSF/iptables/firewalld); backup first
  forward       Forwarding allows for routed/container traffic
                (status | list | allow egress|uplink|publish|route|hostzone |
                remove | migrate)
  whitelist-session  Time-bounded operator whitelist entries (add | list | remove | cleanup)
  render-boot   Publish the boot projection without loading it (--inert: no NFTBan table)

Safe change (automatic rollback):
  rebuild --confirm[=SECONDS]
                Apply as a PENDING change (default 300 s, at least 30); it rolls back
                at the deadline unless you keep it
  confirm [<apply_id>]
                Keep the pending change (test a NEW connection first)
  rollback [<apply_id>] [--abandon]
                Roll the pending change back now; --abandon (as root) clears the hold of a
                FAILED rollback after you recovered the ruleset by hand, or a hold without
                a record. It refuses while parts of an apply are there and says the way out

Firewall authority (v1.235):
  init, reload, rebuild, reset, restore and an active render-boot run only when NFTBan
  holds firewall authority: a completed, authorized installation, NFTBan enabled, and no
  emergency bypass. They REFUSE and change nothing when:
    - NFTBan is disabled (NFTBAN_ENABLED=false) .... run 'nftban enable' first
    - the installation was refused (another firewall is active)
                     ... as root: NFTBAN_TAKEOVER=1 /usr/lib/nftban/bin/nftban-installer --repair
    - the last install/upgrade was interrupted or failed
                     ... as root: /usr/lib/nftban/bin/nftban-installer --repair
    - the kernel parameter nftban=disabled is set for this boot
  'nftban status' shows the reason. 'takeover' is the approval path and is not refused.

Examples:
  # Validate with strict mode (recommended before enabling)
  nftban firewall validate --strict

  # Check for conflicting firewalls
  nftban firewall conflicts

  # Quick checks
  nftban firewall check 192.0.2.10
  nftban firewall stats

  # Schema audit
  nftban firewall record               # Snapshot schema to JSON
  nftban firewall record --json        # Output to stdout
  nftban firewall record --diff file   # Compare against baseline

  # SSH admin-port audit (external :55000->:22 redirect class)
  nftban firewall ssh-audit            # sshd listeners vs ssh_ports vs declared

  # Firewall-transition health alarm (v1.198.2)
  nftban firewall transition-health        # show current verdict
  nftban firewall transition-health ack    # clear a RESOLVED alarm (gated; no ban loss)

  # Forwarding (routed / Docker hosts)
  nftban firewall forward status       # read-only: policy, unmanaged rules, bridges, uplinks
  nftban firewall forward migrate      # show the migration plan for hand-added forward rules

  # Recovery operations
  nftban firewall rebuild              # Fix corruption
  nftban firewall reset --force        # Full reset
  nftban firewall restore list         # Show backups
  nftban firewall restore backup       # Make a backup now

Global options:
  --json        Output results as JSON (for scripts/API integration)
  -h, --help    Show help for specific subcommand

EXTERNAL ADMIN SSH PORT (lockout-net):
  If admin SSH arrives on a port that is an EXTERNAL redirect/NAT to the real
  sshd listener (e.g. :55000 -> :22 via firewalld/iptables-nft/provider/panel),
  nftban does NOT own that redirect: ssh_ports stays the real listener set and a
  rebuild/takeover may transiently disrupt the external port. Before rebuild /
  reload / takeover, nftban session-whitelists your active SSH source IP (via the
  IPC whitelist-session path) so SSH survives by IP regardless of the port.
    - Declare the external port for a precise warning:
        export NFTBAN_EXTERNAL_ADMIN_SSH_PORTS=55000
    - Opt out of the pre-rebuild lockout-net:  NFTBAN_NO_PREREBUILD_LOCKOUT=1
    - Lockout-net TTL (default 1h):            NFTBAN_PREREBUILD_LOCKOUT_TTL=2h
  nftban will NOT import the external port into ssh_ports and will NOT recreate
  the NAT — keep the redirect in the host firewall layer.

CTRL+C / INTERRUPTION:
  Do NOT interrupt rebuild, reset, restore, reload, or takeover with
  Ctrl+C once execution has started. These operations apply nft rulesets
  in stages; an interrupted run can leave the kernel between rulesets
  with partial protection. If a recovery is needed after an interruption,
  run 'nftban firewall reload' or 'nftban firewall rebuild' from a stable
  shell to converge back to config.

REQUIRES:
  Elevated privileges for mutating subcommands:
    rebuild, reset, restore, reload, takeover, record --write.

  Users in the nftban group may be authorized through PolicyKit/polkit
  rules for supported NFTBan operations.

  Read-only subcommands do not require elevated privileges:
    status, stats, validate, conflicts, check, logs, record without --write.

Exit codes (validate --strict):
  0   OK - NFTBan is sole firewall authority
  10  policykit-1 missing (Debian/Ubuntu)
  20  Firewall conflict (fail2ban/ufw/firewalld/csf active)
  30  NFTables collision (non-NFTBan input hooks)
  1   Structural validation failed (Go validator reported errors)
  40  Validator binary missing or environment error

Exit codes (other subcommands):
  0   Success
  1   General error (nft failure, IPC failure)
  2   PolicyKit/polkit authorization failed or insufficient privileges

For detailed help:
  nftban firewall validate --help
  nftban firewall restore --help

EOF
}

show_restore_help() {
    cat <<'EOF'
Usage: nftban firewall restore <action>

List, make or restore a backup of the NFTBan rules.

Actions:
  list              Show available backup files
  backup [label]    Create manual backup with optional label
  <filename>        Restore from specific backup file
  csf | fail2ban | ufw | firewalld
                    Refused, nothing changes (see below)

Examples:
  # List available backups
  nftban firewall restore list

  # Create manual backup
  nftban firewall restore backup pre-upgrade

  # Restore from backup file
  nftban firewall restore ruleset_20260220_143000.nft

Backup location: /var/lib/nftban/backup/

What 'restore <firewall>' does (as of v1.229.x):
  REFUSES. All four targets are disabled for safety and make NO changes.

  The legacy implementation deleted NFTBan's nftables tables BEFORE proving the
  replacement firewall could start; a failure after that point left the host
  with no firewall at all. The commands remain so scripts fail loudly with a
  non-zero exit rather than silently changing behaviour.

  To go back to another firewall by hand, use the RESTORE file of the backup
  that the takeover wrote: /var/lib/nftban/backup/conflicts_fix_*_takeover/RESTORE

EOF
}

show_validate_help() {
    cat <<'EOF'
Usage: nftban firewall validate [OPTIONS]

Validate nftables structure against NFTBan specification.

Standard Checks:
  - Required tables exist (ip nftban, ip6 nftban)
  - Forbidden tables don't exist (inet filter - bypasses NFTBan!)
  - Required sets exist (whitelist_ipv4, blacklist_ipv4, tcp_ports_in, etc.)
  - Chain policies are correct (input=drop, output=accept)
  - Priority order is correct (-10, -5, 0)

Strict Mode (--strict): Single Firewall Authority
  - policykit-1 MANDATORY on Debian/Ubuntu
  - No competing firewalls (fail2ban, ufw, firewalld, csf, iptables)
  - No non-NFTBan active input hooks in nftables

Options:
  --strict, -s   Enforce Single Firewall Authority (recommended)
  --json         Output results as JSON
  --verbose, -v  Show INFO-severity findings (hidden by default; same effect
                 as NFTBAN_VALIDATE_VERBOSE=1)
  -h, --help     Show this help message

Exit codes:
  0   All validation checks passed (OK)
  1   Structure validation errors
  10  policykit-1 missing (Debian/Ubuntu only)
  20  Firewall authority conflict (fail2ban/ufw/firewalld/csf active)
  30  NFTables hook collision (non-NFTBan active input hooks)
  40  Environment error (missing commands/libraries)

Examples:
  # Standard validation
  nftban firewall validate

  # Strict mode - enforce single firewall authority
  nftban firewall validate --strict

  # JSON output for automation
  nftban firewall validate --strict --json

  # Use in scripts
  if nftban firewall validate --strict; then
    nftban enable all
  else
    echo "Fix issues before enabling NFTBan"
    exit $?
  fi

See also:
  nftban health conflicts    - Detect and fix conflicting firewalls
  nftban firewall rebuild    - Rebuild schema (keeps bans; whitelist reloaded from whitelist.d, runtime-only entries dropped)
  nftban firewall reset      - Complete reset (flush all data)

EOF
}

show_check_help() {
    cat <<'EOF'
Usage: nftban firewall check <IP|PORT> [OPTIONS]

Check if IP address or port is blocked or allowed in nftables.

The command:
  1. Detects if value is an IP (contains . or :) or port (numeric)
  2. Checks nftables processing path (priority -10 → -5 → 0)
  3. Shows which rule matched (table, chain, set, verdict)
  4. Displays available actions (block, unblock, whitelist, etc.)

Arguments:
  IP|PORT       IP address (192.0.2.10 or 2001:db8::1) or port number (22)

Options:
  --json        Output results as JSON
  -h, --help    Show this help message

Exit codes:
  0   Check completed successfully
  1   Error (invalid input, nftables error)

Examples:
  # Check if IP is blocked
  nftban firewall check 192.0.2.10

  # Check if port is allowed
  nftban firewall check 22

  # JSON output (for scripts/API)
  nftban firewall check 192.0.2.10 --json

Processing Path:
  Priority: ip/ip6 nftban input_temp_whitelist (temp whitelist)
  Priority: ip/ip6 nftban input_tempban (temp bans)
  Priority: ip/ip6 nftban input (whitelist, blacklist, ports, default deny)

Output includes:
  - Status: allowed / blocked / unknown
  - Matched rule: table, chain, set/rule, verdict
  - Processing path: shows which chains were checked
  - Available actions: block, unblock, whitelist, etc.

EOF
}

show_stats_help() {
    cat <<'EOF'
Usage: nftban firewall stats [OPTIONS]

Display firewall statistics (tables, chains, sets, rules, IP counts).

Statistics include:
  - Summary: total tables, chains, sets, rules
  - Per-set counts: number of IPs in whitelist, blacklist, temp bans, etc.
  - Per-table breakdown: main table vs runtime table

Options:
  --json        Output results as JSON
  -h, --help    Show this help message

Exit codes:
  0   Statistics retrieved successfully
  1   Error (nftables error, permission denied)

Examples:
  # Display statistics
  nftban firewall stats

  # JSON output (for scripts/API)
  nftban firewall stats --json

Output includes:
  - Total counts (tables, chains, sets, rules)
  - ip/ip6 nftban: whitelist, blacklist, tcp_ports_in/out, udp_ports_in/out
  - ip/ip6 nftban: temp_whitelist, temp_ban (with auto-expire)

EOF
}

show_rebuild_help() {
    cat <<'EOF'
Usage: nftban firewall rebuild [OPTIONS]

Rebuild nftables schema from scratch. Bans are kept; the whitelist is reloaded
from /etc/nftban/whitelist.d, so runtime-only whitelist entries
('nftban whitelist add <ip>' without --static) are dropped.

Use this when:
  - Schema is corrupted (validation errors)
  - After manual nft commands broke the structure
  - After RPM upgrade when .rpmnew config exists

What it does:
  1. Snapshots the current ruleset (used for rollback)
  2. Renders template with SSH port + CT limits (from DDoS config)
  3. Validates rendered schema (dry-run) BEFORE the load
  4. Atomic-writes rendered config to /etc/nftban/nftables.conf
  5. Deletes only EMPTY leftover tables of known other firewalls; every other
     table that is not NFTBan's is kept
  6. Replaces the ip/ip6 nftban tables in one transaction (rules added to them
     outside NFTBan are removed)
  7. Re-syncs the system whitelist and the durable whitelist.d/blacklist.d entries
     (live bans are carried by the atomic load; runtime-only whitelist entries are not)

Safety: Schema is validated with 'nft -c -f' before any changes.
If validation fails, existing firewall is preserved (no lockout).
Source: /usr/lib/nftban/templates/nftables.conf.tpl (v1.50.0+)

Options:
  --force, -f   Skip confirmation prompts
  --quiet, -q   Suppress progress output
  --use-new     Prefer .rpmnew config over existing (after RPM upgrade)
  --confirm[=SECONDS]
                Apply as a PENDING change (commit-confirm, default 300 s,
                NFTBAN_CONFIRM_GRACE_SECONDS). An automatic rollback to the last
                applied configuration is armed BEFORE the change; run
                `nftban firewall confirm <apply_id>` after testing a NEW connection,
                or it rolls back at the deadline. Only this option has automatic
                rollback: a plain rebuild, reload, restore, port change or upgrade
                does not.
  -h, --help    Show this help message

Examples:
  nftban firewall rebuild
  nftban firewall rebuild --force
  nftban firewall rebuild --use-new   # Use RPM-provided new config

Note: For complete reset (lose all data), use:
  nftban firewall reset --force

EOF
}

show_reset_help() {
    cat <<'EOF'
Usage: nftban firewall reset [OPTIONS]

Complete firewall reset - flush everything and rebuild clean.

WARNING: This DELETES all:
  - Banned IPs
  - Whitelisted IPs (auto-resynced after)
  - GeoBan entries
  - Threat feed entries

Use this when:
  - Schema is completely broken
  - Need to start fresh
  - firewall rebuild fails

What it does:
  1. Stops NFTBan services
  2. Backs up current ruleset
  3. Flushes ALL nftables rules
  4. Loads clean NFTBan schema
  5. Re-syncs system whitelist (lockout protection)
  6. Restarts NFTBan services

Options:
  --force, -f   Required to confirm the reset
  --quiet, -q   Suppress progress output
  -h, --help    Show this help message

Examples:
  nftban firewall reset --force

After reset, restore data with:
  nftban firewall rebuild        (reconciles feeds + GeoBan from durable state)

EOF
}

show_record_help() {
    cat <<'EOF'
Usage: nftban firewall record [OPTIONS]

Snapshot the current live nft schema to a JSON file for audit/comparison.
Creates a "known good" baseline that can later be diffed against.

Options:
  --output, -o <path>   Where to save (default: /var/lib/nftban/schema/schema_record.json)
  --json                Output to stdout instead of file (for piping)
  --diff, -d <path>     Compare current schema against a previously recorded file
  -h, --help            Show this help message

What it records:
  - Tables present (ip nftban, ip6 nftban)
  - All sets with types, flags, and element counts
  - All chains with types, hooks, priorities, and policies
  - Rule order validation (whitelist -> blacklist -> established)
  - Overall validation result (PASS/FAIL)

Examples:
  # Record current schema to default location
  nftban firewall record

  # Record to custom path
  nftban firewall record --output /tmp/schema_before_upgrade.json

  # Output JSON to stdout (for piping)
  nftban firewall record --json | jq .schema.validation

  # Compare current schema against a baseline
  nftban firewall record --diff /var/lib/nftban/schema/schema_record.json

Workflow:
  # Before upgrade: record baseline
  nftban firewall record --output /var/lib/nftban/schema/pre_upgrade.json

  # After upgrade: compare
  nftban firewall record --diff /var/lib/nftban/schema/pre_upgrade.json

Output location: /var/lib/nftban/schema/

EOF
}

# Export functions
export -f nftban_cmd_firewall
