#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_fragment" meta:type="lib" meta:version="1.61.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Fragment renderer for nftables rulesets"
# meta:inventory.files="/etc/nftban/rules.d"
# meta:inventory.binaries="nft"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"

set -Eeuo pipefail

# Source IPC library if not already loaded
if [[ -z "${_NFTBAN_NFT_IPC_LOADED:-}" ]]; then
    NFTBAN_LIB_DIR="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" 2>/dev/null || true
fi

# Prevent double sourcing
[[ -n "${_NFTBAN_NFT_FRAGMENT_LOADED:-}" ]] && return 0
declare -g _NFTBAN_NFT_FRAGMENT_LOADED=1

# v1.236: direct nft writes go through the write boundary. Functions that read a rule handle
# and then write at it run whole inside one section (nftban_writers_run, *_held bodies).
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/nft_writers.sh"

# =============================================================================
# CONFIGURATION
# =============================================================================

# Fragment directory - use /etc/nftban/rules.d for SELinux compatibility
# (nft with iptables_exec_t context can read etc_t but not var_lib_t)
NFTBAN_FRAGMENT_DIR="${NFTBAN_FRAGMENT_DIR:-/etc/nftban/rules.d}"

# =============================================================================
# CORE FUNCTIONS
# =============================================================================

# Ensure fragment directory exists
# v1.241 (BUG-NFT-FRAGMENT-SYNPROXY-SSH-STRIP-WARNING-USES-UNDEFINED-LOG): `log` exists only
# in cron/maintenance.sh. For every other caller the warning goes to stderr (terminal or journal).
_nft_fragment_warn() {
    if declare -F log >/dev/null 2>&1; then
        log "WARN" "$1" || true
    else
        echo "WARNING: $1" >&2
    fi
    return 0
}

nft_fragment_init() {
    if [[ ! -d "$NFTBAN_FRAGMENT_DIR" ]]; then
        mkdir -p "$NFTBAN_FRAGMENT_DIR" 2>/dev/null || {
            echo "ERROR: Cannot create fragment directory: $NFTBAN_FRAGMENT_DIR" >&2
            return 1
        }
    fi
    return 0
}

# v1.61.0: Remove stale append-based *-jump.nft fragments from pre-v1.61.0
# These files used "add rule ... jump" which APPENDS (wrong position).
# Jump renderers now use inline "nft insert position" (correct position).
# Called once per enable/rebuild cycle — safe and idempotent.
nft_fragment_cleanup_stale_jumps() {
    local stale
    for stale in "${NFTBAN_FRAGMENT_DIR}"/*-jump.nft; do
        [[ -e "$stale" ]] || continue
        rm -f "$stale" 2>/dev/null || true
    done
}

# Write fragment atomically (temp + rename)
# Usage: _nft_fragment_write <path> <content>
_nft_fragment_write() {
    local path="$1"
    local content="$2"
    local tmp_path="${path}.tmp.$$"

    echo "$content" > "$tmp_path" || {
        rm -f "$tmp_path" 2>/dev/null
        return 1
    }

    mv "$tmp_path" "$path" || {
        rm -f "$tmp_path" 2>/dev/null
        return 1
    }

    return 0
}

# Apply a fragment via IPC
# Usage: nft_fragment_apply <path> [check_only]
nft_fragment_apply() {
    local path="$1"
    local check_only="${2:-0}"

    # Jump renderers return /dev/null (rules applied inline via nft insert)
    [[ "$path" == "/dev/null" ]] && return 0

    if [[ ! -f "$path" ]]; then
        echo "ERROR: Fragment not found: $path" >&2
        return 1
    fi

    # Use IPC to apply
    if type -t nft_ipc_apply_ruleset &>/dev/null; then
        nft_ipc_apply_ruleset "$path" "$check_only"
    else
        echo "ERROR: IPC library not loaded" >&2
        return 1
    fi
}

# =============================================================================
# PORTSCAN CLASSIC FRAGMENTS
# =============================================================================

# Render portscan classic detection fragment
# Writes to: /var/lib/nftban/rules.d/10-portscan-classic.nft
#
# v1.239 INSTR-PORTSCAN-SYN-LOG-COUNTER (owner GO 2026-11-28): instrumentation only.
# The SYN log rule has ONE limiter per family, shared by every source (not per IP).
# Two named counters per family measure it; neither changes a verdict or the order:
#   portscan_syn_eligible  before the limiter: every new SYN that reaches the limiter
#   portscan_syn_logged    after the limiter: SYNs it admitted to the log statement
# eligible - logged = SYNs the limiter kept out of the log (never seen by PortScan).
# What PortScan consumed is a reader count (journal lines it parsed), not kernel state.
# Read: nft list counter ip nftban portscan_syn_eligible   (same for ip6 / _logged)
# Names start with portscan_ so a rebuild carries them with the module (ruleset/modules.go).
nft_fragment_render_portscan_classic() {
    local table_ipv4="${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${PORTSCAN_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${PORTSCAN_NFT_CHAIN:-portscan_detection}"
    local log_prefix="${PORTSCAN_CLASSIC_LOG_PREFIX:-NFTBAN_PORTSCAN:}"
    local log_rate="${PORTSCAN_CLASSIC_LOG_RATE:-10/second}"
    local log_burst="${PORTSCAN_CLASSIC_LOG_BURST:-50}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/10-portscan-classic.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    # Note: Rules on single lines to avoid heredoc backslash issues
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan Portscan Classic Detection
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY

# --- IPv4 ---
add counter ${table_ipv4} portscan_syn_eligible
add counter ${table_ipv4} portscan_syn_logged
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

add rule ${table_ipv4} ${chain} tcp flags syn / syn,ack,fin,rst ct state new counter name portscan_syn_eligible limit rate ${log_rate} burst ${log_burst} packets counter name portscan_syn_logged log prefix "${log_prefix}SYN " level info

add rule ${table_ipv4} ${chain} udp dport != { 53, 123, 443 } ct state new limit rate ${log_rate} burst ${log_burst} packets log prefix "${log_prefix}UDP " level info

# --- IPv6 ---
add counter ${table_ipv6} portscan_syn_eligible
add counter ${table_ipv6} portscan_syn_logged
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

add rule ${table_ipv6} ${chain} tcp flags syn / syn,ack,fin,rst ct state new counter name portscan_syn_eligible limit rate ${log_rate} burst ${log_burst} packets counter name portscan_syn_logged log prefix "${log_prefix}SYN " level info

add rule ${table_ipv6} ${chain} udp dport != { 53, 123, 443 } ct state new limit rate ${log_rate} burst ${log_burst} packets log prefix "${log_prefix}UDP " level info
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render portscan classic jump rules fragment
# These are kept separate because they need idempotent handling
# v1.19.20 FIX: Implements PORTSCAN_NFT_JUMP_POSITION for correct rule ordering
nft_fragment_render_portscan_classic_jump() { nftban_writers_run _nft_fragment_render_portscan_classic_jump_held; }
_nft_fragment_render_portscan_classic_jump_held() {
    local chain="${PORTSCAN_NFT_CHAIN:-portscan_detection}"

    # v1.60.6: Rewritten — direct nft insert (mirrors DDoS classic pattern).
    # Previous code used fragment files with "add rule position $handle" after
    # established, which placed the jump AFTER the SYN rate meter. The SYN meter
    # accepts all slow TCP SYN traffic, so TCP portscan detection was dead.
    #
    # New strategy: insert BEFORE the SYN meter rule so portscan sees all new
    # TCP SYN packets before any broad accept path.

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"

        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_DETECT' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" \
                comment "\"Portscan detection\"" 2>/dev/null || {
                echo "WARNING: Failed to insert portscan jump at ANCHOR_DETECT in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_DETECT not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return dummy path for API compatibility (no fragment file written)
    echo "/dev/null"
}

# Render portscan classic cleanup fragment (for disable)
# Usage: nft_fragment_render_portscan_classic_cleanup [table-spec ...]
#
# v1.233.1: the flush is rendered ONLY for the tables the caller names (e.g.
# "ip nftban"). With no argument both families are rendered, as before.
#
# ⛔ WHY. `flush chain` on a chain that does not exist is an nft ERROR, and the
# whole `nft -f` transaction is rejected. The fragment used to flush both
# families unconditionally, so disabling on a host where the chain was never
# projected FAILED ("flush chain ip nftban portscan_detection: No such file or
# directory") — witnessed on dns4 and lab3 (v1.233.0). Teardown must be
# idempotent: an already-absent chain is the requested end state.
# The caller (nftban_portscan_classic_remove_rules) decides which tables need a
# flush from a SUCCESSFUL kernel query (nft_fragment_observe_chain) — never
# from a failed one: absent != unobservable.
# shellcheck disable=SC2120  # callers in core/nftban_portscan_classic.sh pass table specs
nft_fragment_render_portscan_classic_cleanup() {
    local table_ipv4="${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${PORTSCAN_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${PORTSCAN_NFT_CHAIN:-portscan_detection}"
    local -a tables=("$@")
    if (( ${#tables[@]} == 0 )); then
        tables=("$table_ipv4" "$table_ipv6")
    fi

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-portscan-classic-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local flush_lines="" t
    for t in "${tables[@]}"; do
        flush_lines="${flush_lines}flush chain ${t} ${chain}"$'\n'
    done

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan Portscan Classic - CLEANUP
# Generated: ${timestamp}
# Managed by nftband

# Flush chains (removes all rules but keeps chain for reference safety)
${flush_lines}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Check if jump rule already exists for a chain
# Usage: nft_fragment_has_jump <table> <chain>
# Returns: 0 if jump exists, 1 if not
nft_fragment_has_jump() {
    local table="$1"
    local chain="$2"

    nft list chain ${table} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1
}

# v1.65.0: Remove jump rule(s) from input chain for a module
# Usage: nft_fragment_remove_jump <chain_name>
# Removes jump from both ip and ip6 tables. Idempotent — no error if jump absent.
nft_fragment_remove_jump() { nftban_writers_run _nft_fragment_remove_jump_held "$@"; }
_nft_fragment_remove_jump_held() {
    local chain_name="$1"
    local table_fam handle

    for table_fam in "ip nftban" "ip6 nftban"; do
        # Find all handle(s) for this jump in the input chain
        while IFS= read -r handle; do
            [[ -z "$handle" ]] && continue
            nft delete rule ${table_fam} input handle "$handle" 2>/dev/null || true
        done < <(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep "jump ${chain_name}" \
            | grep -oE 'handle [0-9]+' \
            | awk '{print $2}' || true)
        # `|| true`: no matching jump (already removed, or never projected) is the normal
        # "nothing to remove" answer; under pipefail + the inherited ERR trap it printed a false
        # "ERROR: Script failed" on every cross-mode teardown (lab2 classic -> suricata, x6).
    done
}

# v1.229.7: structural removal of ONE module object.
# Usage: nft_fragment_delete_object <family> <chain|set> <name>
#
# The cleanup fragments deliberately only `flush`, documented as "keeps chain for
# reference safety" -- a chain that is still jumped to cannot be deleted. That is
# right for the operator-facing disable paths and wrong for a CROSS-MODE
# TRANSITION, where the contract is that the other mode's projection is ABSENT:
#     FLUSHED != ABSENT
# An empty helper chain that is still a jump target is what the validator reports
# as VAL-CHAIN-004 "no-op jump target", and it left `nftban ddos reload` DEGRADED
# after a mode switch.
#
# ⛔ THIS LIVES IN THE FRAGMENT AUTHORITY ON PURPOSE.
# nft writes must go through a sanctioned writer (ARCHITECTURE-NFT-POLICY.md);
# this file already owns fragment application and jump removal. The alternative
# -- writing nft directly from the ddos module and adding that module to the
# policy allowlist -- would have silenced the check instead of satisfying it.
#   AN ALLOWLIST ENTRY IS NOT A COMPLIANCE ARGUMENT.
#
# Best-effort per object: a host that never ran the other mode has nothing to
# remove. The CALLER is responsible for verifying absence afterwards, because a
# tolerated failure here must never be mistaken for a removal that happened.
nft_fragment_delete_object() { nftban_writers_run _nft_fragment_delete_object_held "$@"; }
_nft_fragment_delete_object_held() {
    local family="$1" kind="$2" name="$3"

    case "$kind" in
        chain)
            # Jumps first: deleting a referenced chain fails, which is exactly
            # why the shipped cleanup could only flush.
            nft_fragment_remove_jump "$name"
            nft delete chain "$family" nftban "$name" 2>/dev/null || true
            ;;
        set)
            nft delete set "$family" nftban "$name" 2>/dev/null || true
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# =============================================================================
# v1.233.1 — TYPED READ-SIDE OBSERVATION OF A MODULE CHAIN
# =============================================================================
# The disable/enable transaction must PROVE its kernel postcondition, and an
# idempotent teardown must know whether there is anything to remove. Both need
# the same three-valued answer:
#
#     ABSENT      the ruleset was read successfully and the chain is not there
#     PRESENT     the chain was read successfully (rule count is exact)
#     UNMEASURED  the read failed, timed out, was refused, or was unparseable
#
# ⛔ UNOBSERVABLE != ABSENT · UNAVAILABLE != ZERO · TIMEOUT != SUCCESS.
# A failed `nft list chain` exits non-zero for BOTH "no such chain" and "cannot
# talk to the kernel", so absence is never inferred from a failure. Readability
# is established POSITIVELY instead, exactly as lib/nft_probe.sh does for
# tables: the table is probed through the typed authority, and the chain's
# absence is then read from a chain LISTING that succeeded.
#
# Results are returned in variables, never on stdout: a caller that captured the
# answer with $(...) would run the probe in a subshell and lose the evidence
# (the same rule nft_probe.sh documents).
# shellcheck disable=SC2034  # result variables, read by callers in other files
NFT_FRAGMENT_OBS_STATE=""; NFT_FRAGMENT_OBS_RULES=""; NFT_FRAGMENT_OBS_TEXT=""
# shellcheck disable=SC2034
NFT_FRAGMENT_OBS_REASON=""; NFT_FRAGMENT_OBS_JUMPS=""
# shellcheck disable=SC2034
NFT_FRAGMENT_OBS_ELEMENTS=""

# _nft_fragment_obs_probe_ready — make the typed table probe available.
_nft_fragment_obs_probe_ready() {
    if ! declare -F nftban_nft_probe_table >/dev/null 2>&1 \
       && [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" ]]; then
        # shellcheck source=/usr/lib/nftban/lib/nft_probe.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh" || return 1
    fi
    declare -F nftban_nft_probe_table >/dev/null 2>&1
}

# _nft_fragment_obs_errclass <stderr-file> <rc> — bounded, redacted evidence.
_nft_fragment_obs_errclass() {
    # v1.238.2: $1 is the captured stderr TEXT (no capture file any more).
    local _e="$1" _rc="$2"
    if [[ "$_rc" -eq 124 ]]; then printf 'TIMEOUT'; return 0; fi
    if declare -F nftban_nft_probe_error_class >/dev/null 2>&1; then
        nftban_nft_probe_error_class "$_e" "$_rc"
    else
        printf 'rc=%s' "$_rc"
    fi
}

# nft_fragment_observe_chain <family> <table> <chain>
# Sets NFT_FRAGMENT_OBS_STATE / _RULES / _TEXT / _REASON.
# Returns 0 when a determination was made (ABSENT or PRESENT), 1 when UNMEASURED.
# shellcheck disable=SC2034  # sets NFT_FRAGMENT_OBS_* for callers in other files
nft_fragment_observe_chain() {
    local fam="$1" tbl="$2" chain="$3"
    NFT_FRAGMENT_OBS_STATE="UNMEASURED"; NFT_FRAGMENT_OBS_RULES=""
    NFT_FRAGMENT_OBS_TEXT=""; NFT_FRAGMENT_OBS_REASON=""

    if ! _nft_fragment_obs_probe_ready; then
        NFT_FRAGMENT_OBS_REASON="probe_authority_unavailable"; return 1
    fi
    # STEP 1 — the table, through the typed authority (readability proven
    # positively by a successful `nft list tables`).
    if ! nftban_nft_probe_table "$fam" "$tbl" "nft_fragment_observe_chain"; then
        NFT_FRAGMENT_OBS_REASON="table_unreadable:${NFTBAN_NFT_PROBE_CLASS:-UNKNOWN}"; return 1
    fi
    if [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" == "ABSENT" ]]; then
        NFT_FRAGMENT_OBS_STATE="ABSENT"; NFT_FRAGMENT_OBS_RULES=0
        NFT_FRAGMENT_OBS_REASON="table_absent"; return 0
    fi
    if [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" != "PRESENT" ]]; then
        NFT_FRAGMENT_OBS_REASON="table_verdict_unrecognised"; return 1
    fi

    local ef out rc=0 line in_tbl=0 seen_tbl=0 found=0
    # v1.238.2: captured WITHOUT a file (lib/nft_probe.sh _nftban_capture3). A capture FILE was
    # first denied in /tmp (nftband_t, PrivateTmp) and then, in /run/nftban-writers, to nft running
    # in iptables_t (boot units). A capture failure is a failed observation, never an absence.
    if ! declare -F _nftban_capture3 >/dev/null 2>&1; then
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1
    fi

    # STEP 2 — chain membership, from a listing that SUCCEEDED.
    _nftban_capture3 out ef rc nft list chains "$fam" || {
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1; }
    if (( rc != 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_chains_failed:$(_nft_fragment_obs_errclass "$ef" "$rc")"
        return 1
    fi
    while IFS= read -r line; do
        if [[ "$line" =~ ^table[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]*\{ ]]; then
            in_tbl=0
            if [[ "${BASH_REMATCH[1]}" == "$fam" && "${BASH_REMATCH[2]}" == "$tbl" ]]; then
                in_tbl=1; seen_tbl=1
            fi
            continue
        fi
        if (( in_tbl )) && [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]*\{ ]]; then
            [[ "${BASH_REMATCH[1]}" == "$chain" ]] && found=1
        fi
    done <<<"$out"
    if (( seen_tbl == 0 )); then
        # The table was proven present a moment ago but the listing does not
        # show it: the listing is not a recognisable answer. Parser uncertainty
        # is not a finding.
        NFT_FRAGMENT_OBS_REASON="list_chains_malformed"; return 1
    fi
    if (( found == 0 )); then
        NFT_FRAGMENT_OBS_STATE="ABSENT"; NFT_FRAGMENT_OBS_RULES=0
        NFT_FRAGMENT_OBS_REASON="chain_absent"; return 0
    fi

    # STEP 3 — the chain's rules. Depth-tracked so a rule printed across several
    # lines (a long anonymous set) is counted once.
    rc=0
    _nftban_capture3 out ef rc nft list chain "$fam" "$tbl" "$chain" || {
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1; }
    if (( rc != 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_chain_failed:$(_nft_fragment_obs_errclass "$ef" "$rc")"
        return 1
    fi
    local hdr=0 closed=0 depth=0 opens closes stripped n=0 text=""
    while IFS= read -r line; do
        if (( hdr == 0 )); then
            if [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]*\{ ]] \
               && [[ "${BASH_REMATCH[1]}" == "$chain" ]]; then
                hdr=1; depth=1
            fi
            continue
        fi
        stripped="${line//[[:space:]]/}"
        if (( depth == 1 )) && [[ "$stripped" == "}" ]]; then closed=1; break; fi
        if (( depth == 1 )) && [[ -n "$stripped" ]] \
           && [[ ! "$line" =~ ^[[:space:]]*(type|policy)[[:space:]] ]]; then
            n=$((n + 1)); text="${text}${line}"$'\n'
        fi
        opens="${line//[^\{]/}"; closes="${line//[^\}]/}"
        depth=$(( depth + ${#opens} - ${#closes} ))
        if (( depth < 1 )); then closed=1; break; fi
    done <<<"$out"
    if (( hdr == 0 || closed == 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_chain_malformed"; return 1
    fi
    NFT_FRAGMENT_OBS_STATE="PRESENT"; NFT_FRAGMENT_OBS_RULES="$n"
    NFT_FRAGMENT_OBS_TEXT="$text"; NFT_FRAGMENT_OBS_REASON="chain_present"
    return 0
}

# nft_fragment_observe_jumps <family> <table> <target-chain>
# Sets NFT_FRAGMENT_OBS_JUMPS (count of `jump <target>` in <table>'s input chain)
# and NFT_FRAGMENT_OBS_REASON. Returns 0 measured, 1 UNMEASURED.
# shellcheck disable=SC2034  # sets NFT_FRAGMENT_OBS_* for callers in other files
nft_fragment_observe_jumps() {
    local fam="$1" tbl="$2" target="$3"
    NFT_FRAGMENT_OBS_JUMPS=""; NFT_FRAGMENT_OBS_REASON=""
    if ! _nft_fragment_obs_probe_ready; then
        NFT_FRAGMENT_OBS_REASON="probe_authority_unavailable"; return 1
    fi
    if ! nftban_nft_probe_table "$fam" "$tbl" "nft_fragment_observe_jumps"; then
        NFT_FRAGMENT_OBS_REASON="table_unreadable:${NFTBAN_NFT_PROBE_CLASS:-UNKNOWN}"; return 1
    fi
    if [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" == "ABSENT" ]]; then
        NFT_FRAGMENT_OBS_JUMPS=0; NFT_FRAGMENT_OBS_REASON="table_absent"; return 0
    fi
    local ef out rc=0 line hdr=0 closed=0 n=0 depth=0 opens closes
    # v1.238.2: captured WITHOUT a file (lib/nft_probe.sh _nftban_capture3). A capture FILE was
    # first denied in /tmp (nftband_t, PrivateTmp) and then, in /run/nftban-writers, to nft running
    # in iptables_t (boot units). A capture failure is a failed observation, never an absence.
    if ! declare -F _nftban_capture3 >/dev/null 2>&1; then
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1
    fi
    _nftban_capture3 out ef rc nft list chain "$fam" "$tbl" input || {
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1; }
    if (( rc != 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_input_failed:$(_nft_fragment_obs_errclass "$ef" "$rc")"
        return 1
    fi
    while IFS= read -r line; do
        if (( hdr == 0 )); then
            if [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+input[[:space:]]*\{ ]]; then
                hdr=1; depth=1
            fi
            continue
        fi
        if (( depth == 1 )) && [[ "${line//[[:space:]]/}" == "}" ]]; then closed=1; break; fi
        if (( depth == 1 )) \
           && [[ "$line" =~ (^|[[:space:]])jump[[:space:]]+${target}([[:space:]]|$) ]]; then
            n=$((n + 1))
        fi
        opens="${line//[^\{]/}"; closes="${line//[^\}]/}"
        depth=$(( depth + ${#opens} - ${#closes} ))
        if (( depth < 1 )); then closed=1; break; fi
    done <<<"$out"
    if (( hdr == 0 || closed == 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_input_malformed"; return 1
    fi
    NFT_FRAGMENT_OBS_JUMPS="$n"; NFT_FRAGMENT_OBS_REASON="measured"
    return 0
}

# nft_fragment_observe_set <family> <table> <set>
# v1.233.1 (DDoS enable/disable transaction). Sets NFT_FRAGMENT_OBS_STATE
# (ABSENT | PRESENT), NFT_FRAGMENT_OBS_ELEMENTS (0 = the set holds no element,
# 1 = it holds at least one) and NFT_FRAGMENT_OBS_REASON.
# Returns 0 when a determination was made, 1 when UNMEASURED.
# Existence comes from the typed set probe (readability proven positively by a
# successful `nft list sets <family>`); the element state from a `nft list set`
# whose rc is captured separately and whose listing must carry the set header
# and its closing brace. A failed, timed-out or unparseable read is UNMEASURED —
# never ABSENT and never "no elements".
# shellcheck disable=SC2034  # sets NFT_FRAGMENT_OBS_* for callers in other files
nft_fragment_observe_set() {
    local fam="$1" tbl="$2" set="$3"
    NFT_FRAGMENT_OBS_STATE="UNMEASURED"; NFT_FRAGMENT_OBS_ELEMENTS=""; NFT_FRAGMENT_OBS_REASON=""
    if ! _nft_fragment_obs_probe_ready || ! declare -F nftban_nft_probe_set >/dev/null 2>&1; then
        NFT_FRAGMENT_OBS_REASON="probe_authority_unavailable"; return 1
    fi
    if ! nftban_nft_probe_set "$fam" "$tbl" "$set" "nft_fragment_observe_set"; then
        NFT_FRAGMENT_OBS_REASON="sets_unreadable:${NFTBAN_NFT_PROBE_CLASS:-UNKNOWN}"; return 1
    fi
    if [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" == "ABSENT" ]]; then
        NFT_FRAGMENT_OBS_STATE="ABSENT"; NFT_FRAGMENT_OBS_ELEMENTS=0
        NFT_FRAGMENT_OBS_REASON="set_absent"; return 0
    fi
    if [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" != "PRESENT" ]]; then
        NFT_FRAGMENT_OBS_REASON="set_verdict_unrecognised"; return 1
    fi
    local ef out rc=0 line hdr=0 closed=0 depth=0 opens closes elems=0
    # v1.238.2: captured WITHOUT a file (lib/nft_probe.sh _nftban_capture3). A capture FILE was
    # first denied in /tmp (nftband_t, PrivateTmp) and then, in /run/nftban-writers, to nft running
    # in iptables_t (boot units). A capture failure is a failed observation, never an absence.
    if ! declare -F _nftban_capture3 >/dev/null 2>&1; then
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1
    fi
    _nftban_capture3 out ef rc nft list set "$fam" "$tbl" "$set" || {
        NFT_FRAGMENT_OBS_REASON="capture_failed"; return 1; }
    if (( rc != 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_set_failed:$(_nft_fragment_obs_errclass "$ef" "$rc")"
        return 1
    fi
    while IFS= read -r line; do
        if (( hdr == 0 )); then
            if [[ "$line" =~ ^[[:space:]]*set[[:space:]]+([A-Za-z0-9_-]+)[[:space:]]*\{ ]] \
               && [[ "${BASH_REMATCH[1]}" == "$set" ]]; then
                hdr=1; depth=1
            fi
            continue
        fi
        if (( depth == 1 )) && [[ "$line" =~ ^[[:space:]]*elements[[:space:]]*= ]]; then elems=1; fi
        opens="${line//[^\{]/}"; closes="${line//[^\}]/}"
        depth=$(( depth + ${#opens} - ${#closes} ))
        if (( depth < 1 )); then closed=1; break; fi
    done <<<"$out"
    if (( hdr == 0 || closed == 0 )); then
        NFT_FRAGMENT_OBS_REASON="list_set_malformed"; return 1
    fi
    NFT_FRAGMENT_OBS_STATE="PRESENT"; NFT_FRAGMENT_OBS_ELEMENTS="$elems"
    NFT_FRAGMENT_OBS_REASON="set_present"
    return 0
}

# =============================================================================
# DDOS SANITY FRAGMENTS (Packet Validation - Stage 3)
# =============================================================================

# Render DDoS sanity check fragment for packet validation
# Drops invalid/malformed packets BEFORE rate limiting
# Writes to: /etc/nftban/rules.d/12-ddos-sanity.nft
nft_fragment_render_ddos_sanity() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"

    # Logging options
    local log_invalid="${DDOS_SANITY_LOG_INVALID:-false}"
    local log_prefix="${DDOS_SANITY_LOG_PREFIX:-NFTBAN_SANITY:}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/12-ddos-sanity.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    # Build optional logging rules
    local log_xmas_ipv4=""
    local log_null_ipv4=""
    local log_nonsyn_ipv4=""
    local log_frag_ipv4=""
    local log_xmas_ipv6=""
    local log_null_ipv6=""
    local log_nonsyn_ipv6=""

    if [[ "$log_invalid" == "true" ]]; then
        log_xmas_ipv4="add rule ${table_ipv4} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == fin|syn|rst|psh|ack|urg limit rate 5/second burst 10 packets log prefix \"${log_prefix}XMAS \" level warn"
        log_null_ipv4="add rule ${table_ipv4} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == 0x0 limit rate 5/second burst 10 packets log prefix \"${log_prefix}NULL \" level warn"
        log_nonsyn_ipv4="add rule ${table_ipv4} ${chain} tcp flags & syn != syn ct state new limit rate 5/second burst 10 packets log prefix \"${log_prefix}NONSYN \" level warn"
        log_frag_ipv4="add rule ${table_ipv4} ${chain} ip frag-off & 0x1fff != 0 tcp dport >= 1024 limit rate 5/second burst 10 packets log prefix \"${log_prefix}FRAG \" level warn"
        log_xmas_ipv6="add rule ${table_ipv6} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == fin|syn|rst|psh|ack|urg limit rate 5/second burst 10 packets log prefix \"${log_prefix}XMAS \" level warn"
        log_null_ipv6="add rule ${table_ipv6} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == 0x0 limit rate 5/second burst 10 packets log prefix \"${log_prefix}NULL \" level warn"
        log_nonsyn_ipv6="add rule ${table_ipv6} ${chain} tcp flags & syn != syn ct state new limit rate 5/second burst 10 packets log prefix \"${log_prefix}NONSYN \" level warn"
    fi

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Sanity Check - Packet Validation (Stage 3)
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# PURPOSE: Drop invalid/malformed packets BEFORE rate limiting
# This runs BEFORE SYNPROXY to filter out garbage traffic early.
#
# Rules:
#   - Drop Christmas tree packets (all TCP flags set)
#   - Drop NULL packets (no TCP flags)
#   - Drop new connections that aren't SYN
#   - Drop packets with invalid conntrack state
#   - Drop fragmented packets to high ports (amplification)

# --- IPv4 Sanity Checks ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# 1. Drop Christmas tree packets (all flags set - scan/attack signature)
${log_xmas_ipv4:+${log_xmas_ipv4}
}add rule ${table_ipv4} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == fin|syn|rst|psh|ack|urg counter name total_input_drop counter drop comment "SANITY: Xmas tree packet"

# 2. Drop NULL packets (no flags - scan signature)
${log_null_ipv4:+${log_null_ipv4}
}add rule ${table_ipv4} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == 0x0 counter name total_input_drop counter drop comment "SANITY: NULL packet"

# 3. Drop new connections that aren't SYN (stateful bypass attempt)
${log_nonsyn_ipv4:+${log_nonsyn_ipv4}
}add rule ${table_ipv4} ${chain} tcp flags & syn != syn ct state new counter name total_input_drop counter drop comment "SANITY: new non-SYN"

# v1.67.1: Removed duplicate ct state invalid drop — base input HYGIENE phase
# already drops ct state invalid before ddos_sanity runs.

# 4. Drop fragmented packets to high ports (common in amplification attacks)
${log_frag_ipv4:+${log_frag_ipv4}
}add rule ${table_ipv4} ${chain} ip frag-off & 0x1fff != 0 tcp dport >= 1024 counter name total_input_drop counter drop comment "SANITY: frag to high port"
add rule ${table_ipv4} ${chain} ip frag-off & 0x1fff != 0 udp dport >= 1024 counter name total_input_drop counter drop comment "SANITY: frag to high port"

# Return to continue processing
add rule ${table_ipv4} ${chain} return

# --- IPv6 Sanity Checks ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

# 1. Drop Christmas tree packets
${log_xmas_ipv6:+${log_xmas_ipv6}
}add rule ${table_ipv6} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == fin|syn|rst|psh|ack|urg counter name total_input_drop counter drop comment "SANITY: Xmas tree packet"

# 2. Drop NULL packets
${log_null_ipv6:+${log_null_ipv6}
}add rule ${table_ipv6} ${chain} tcp flags & (fin|syn|rst|psh|ack|urg) == 0x0 counter name total_input_drop counter drop comment "SANITY: NULL packet"

# 3. Drop new connections that aren't SYN
${log_nonsyn_ipv6:+${log_nonsyn_ipv6}
}add rule ${table_ipv6} ${chain} tcp flags & syn != syn ct state new counter name total_input_drop counter drop comment "SANITY: new non-SYN"

# v1.67.1: Removed duplicate ct state invalid drop — base input HYGIENE phase
# already drops ct state invalid before ddos_sanity runs.

# 4. IPv6 fragmentation (handled via extension headers)
# Fragment header detection for IPv6
add rule ${table_ipv6} ${chain} exthdr frag exists tcp dport >= 1024 counter name total_input_drop counter drop comment "SANITY: IPv6 frag to high port"
add rule ${table_ipv6} ${chain} exthdr frag exists udp dport >= 1024 counter name total_input_drop counter drop comment "SANITY: IPv6 frag to high port"

# Return to continue processing
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render DDoS sanity jump rules fragment
# v1.61.0: Insert BEFORE @whitelist_ip (not append) so sanity sees all traffic
# including service-port xmas/null/frag packets that were previously missed.
nft_fragment_render_ddos_sanity_jump() { nftban_writers_run _nft_fragment_render_ddos_sanity_jump_held; }
_nft_fragment_render_ddos_sanity_jump_held() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"
        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_TRUSTED' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" \
                comment "\"Sanity check (Stage 3)\"" 2>/dev/null || {
                echo "WARNING: Failed to insert sanity jump at ANCHOR_TRUSTED in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_TRUSTED not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return dummy path for API compatibility (no fragment file written)
    echo "/dev/null"
}

# Render DDoS sanity cleanup fragment (for disable)
# v1.233.1: optional [table-spec ...] (e.g. "ip nftban") limits the flush to the
# tables the caller names; with no argument both families are rendered, as
# before. `flush chain` on a chain that does not exist is an nft ERROR that
# rejects the whole `nft -f`, so an idempotent teardown flushes only the tables a
# SUCCESSFUL typed query (nft_fragment_observe_chain) showed holding rules —
# same contract as nft_fragment_render_portscan_classic_cleanup.
# shellcheck disable=SC2120  # core/nftban_ddos_classic.sh passes table specs
nft_fragment_render_ddos_sanity_cleanup() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"
    local -a tables=("$@")
    if (( ${#tables[@]} == 0 )); then
        tables=("$table_ipv4" "$table_ipv6")
    fi
    local flush_lines="" t
    for t in "${tables[@]}"; do
        flush_lines="${flush_lines}flush chain ${t} ${chain}"$'\n'
    done

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-ddos-sanity-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Sanity - CLEANUP
# Generated: ${timestamp}
# Managed by nftband

# Flush chains (removes all rules but keeps chain for reference safety)
${flush_lines}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# SYNPROXY FRAGMENTS
# =============================================================================

# Render SYNPROXY fragment for SYN flood protection
# SYNPROXY handles TCP handshake at kernel level before passing to services
# Writes to: /etc/nftban/rules.d/15-ddos-synproxy.nft
nft_fragment_render_synproxy() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"

    # SYNPROXY options
    local mss="${DDOS_SYNPROXY_MSS:-1460}"
    local wscale="${DDOS_SYNPROXY_WSCALE:-7}"
    local sack="${DDOS_SYNPROXY_SACK:-true}"
    local tstamp="${DDOS_SYNPROXY_TSTAMP:-true}"
    local ports="${DDOS_SYNPROXY_PORTS:-80,443,25,587,993,995,3306,5432,6379,27017}"

    # v1.34.0 SECURITY FIX: Force-strip SSH port from SYNPROXY — notrack on SSH
    # breaks conntrack for whitelisted IPs, causing SSH lockout under attack.
    # The raw table fires before filter, so whitelisted IPs' SYN gets notracked,
    # then subsequent ACK arrives as ct state INVALID and gets dropped.
    local _ssh_port="${SSH_PORT:-22}"
    [[ -f "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/ssh_port_active.state" ]] && \
        _ssh_port=$(cat "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/ssh_port_active.state" 2>/dev/null) || true
    [[ -z "$_ssh_port" || ! "$_ssh_port" =~ ^[0-9]+$ ]] && _ssh_port=22
    local _stripped_ports
    _stripped_ports=$(echo "$ports" | tr ',' '\n' | grep -vxF "$_ssh_port" | tr '\n' ',' | sed 's/,$//')
    if [[ "$_stripped_ports" != "$ports" ]]; then
        _nft_fragment_warn "SYNPROXY: Stripped SSH port ${_ssh_port} from SYNPROXY ports (lockout prevention)"
        ports="$_stripped_ports"
    fi
    local log_prefix="${DDOS_SYNPROXY_LOG_PREFIX:-NFTBAN_SYNPROXY:}"

    # Build SYNPROXY options string
    local synproxy_opts="mss ${mss} wscale ${wscale}"
    [[ "$sack" == "true" ]] && synproxy_opts="${synproxy_opts} sack-perm"
    [[ "$tstamp" == "true" ]] && synproxy_opts="${synproxy_opts} timestamp"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/15-ddos-synproxy.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan SYNPROXY Protection
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# SYNPROXY: Kernel-level TCP handshake proxy for SYN flood mitigation
# Options: ${synproxy_opts}
# Protected ports: ${ports}
#
# IMPORTANT: SYNPROXY requires notrack for incoming SYNs and proper
# conntrack for the proxied connection. The raw table rules handle this.

# --- IPv4 SYNPROXY ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# Mark packets that have completed SYNPROXY handshake (invalid from server's view)
add rule ${table_ipv4} ${chain} ct state invalid,untracked tcp dport { ${ports} } tcp flags syn / syn,ack,fin,rst synproxy ${synproxy_opts} counter comment "SYNPROXY: handle SYN"

# Accept packets from valid SYNPROXY-completed connections
add rule ${table_ipv4} ${chain} ct state established,related counter return comment "SYNPROXY: pass established"

# Return for other traffic (not handled by SYNPROXY)
add rule ${table_ipv4} ${chain} return

# --- IPv6 SYNPROXY ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

# Mark packets that have completed SYNPROXY handshake
add rule ${table_ipv6} ${chain} ct state invalid,untracked tcp dport { ${ports} } tcp flags syn / syn,ack,fin,rst synproxy ${synproxy_opts} counter comment "SYNPROXY: handle SYN"

# Accept packets from valid SYNPROXY-completed connections
add rule ${table_ipv6} ${chain} ct state established,related counter return comment "SYNPROXY: pass established"

# Return for other traffic
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render SYNPROXY raw table rules (for notrack on incoming SYNs)
# These MUST be applied to the raw table prerouting chain
nft_fragment_render_synproxy_raw() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local ports="${DDOS_SYNPROXY_PORTS:-80,443,25,587,993,995,3306,5432,6379,27017}"

    # v1.34.0 SECURITY FIX: Force-strip SSH port from SYNPROXY notrack rules.
    # notrack in raw table fires BEFORE filter chain. Whitelisted IPs' SYN gets
    # notracked → subsequent ACK arrives as ct state INVALID → DROPPED by first
    # rule in input chain. This causes SSH lockout even for whitelisted IPs.
    local _ssh_port="${SSH_PORT:-22}"
    [[ -f "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/ssh_port_active.state" ]] && \
        _ssh_port=$(cat "${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/ssh_port_active.state" 2>/dev/null) || true
    [[ -z "$_ssh_port" || ! "$_ssh_port" =~ ^[0-9]+$ ]] && _ssh_port=22
    local _stripped_ports
    _stripped_ports=$(echo "$ports" | tr ',' '\n' | grep -vxF "$_ssh_port" | tr '\n' ',' | sed 's/,$//')
    if [[ "$_stripped_ports" != "$ports" ]]; then
        _nft_fragment_warn "SYNPROXY: Stripped SSH port ${_ssh_port} from notrack rules (lockout prevention)"
        ports="$_stripped_ports"
    fi

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/14-ddos-synproxy-raw.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan SYNPROXY Raw Table Rules
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# These rules mark SYN packets as NOTRACK so SYNPROXY can intercept them.
# Without notrack, the kernel would drop untracked SYN packets.

# --- IPv4 Raw Table (NOTRACK for SYNs) ---
add table ip raw
add chain ip raw prerouting { type filter hook prerouting priority raw; policy accept; }

# Don't track SYN packets to SYNPROXY-protected ports (let SYNPROXY handle them)
# v1.46.0 FIX-H: Comment-based rule replacement instead of flush chain
# Old: flush chain ip raw prerouting — destroyed Docker/K8s rules
# New: Pre-cleanup via _nft_cleanup_synproxy_raw() deletes only our rules by comment
add rule ip raw prerouting tcp dport { ${ports} } tcp flags syn / syn,ack,fin,rst notrack comment "SYNPROXY: notrack SYN"

# --- IPv6 Raw Table (NOTRACK for SYNs) ---
add table ip6 raw
add chain ip6 raw prerouting { type filter hook prerouting priority raw; policy accept; }

# Don't track SYN packets to SYNPROXY-protected ports
add rule ip6 raw prerouting tcp dport { ${ports} } tcp flags syn / syn,ack,fin,rst notrack comment "SYNPROXY: notrack SYN"
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render SYNPROXY jump rules fragment
nft_fragment_render_synproxy_jump() { nftban_writers_run _nft_fragment_render_synproxy_jump_held; }
_nft_fragment_render_synproxy_jump_held() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"

    # v1.33.0: SYNPROXY jump MUST be positioned BEFORE 'ct state established,related'
    # because notrack (raw table) breaks conntrack for synproxied ports.
    # If the jump is appended at the end (old behavior), untracked packets are
    # dropped by policy before reaching the SYNPROXY chain → SSH lockout.
    #
    # Strategy: Find the handle of 'ct state established,related accept' in each
    # input chain and insert the jump BEFORE it. Fall back to 'add rule' if the
    # handle is not found (new install without stateful rule).

    local family handle
    for family in ip ip6; do
        local table_fam="${family} nftban"
        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_ESTABLISHED' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" comment "\"SYNPROXY protection\"" 2>/dev/null || {
                echo "WARNING: Failed to insert SYNPROXY jump at ANCHOR_ESTABLISHED in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_ESTABLISHED not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return a dummy path for API compatibility (no file written)
    echo "/dev/null"
}

# Remove only nftban-managed rules from raw prerouting chains
# Uses comment-based matching to avoid destroying Docker/K8s rules
# Usage: _nft_cleanup_synproxy_raw
_nft_cleanup_synproxy_raw() { nftban_writers_run _nft_cleanup_synproxy_raw_held; }
_nft_cleanup_synproxy_raw_held() {
    local family
    for family in ip ip6; do
        nft -a list chain "$family" raw prerouting 2>/dev/null | \
            grep -i 'comment.*"SYNPROXY:' | \
            grep -oP 'handle \K\d+' | \
            while read -r handle; do
                nft delete rule "$family" raw prerouting handle "$handle" 2>/dev/null || true
            done
    done
}

# Render SYNPROXY cleanup fragment (for disable)
# v1.233.1: optional [table-spec ...] (e.g. "ip nftban") limits the flush to the
# tables the caller names; with no argument both families are rendered, as
# before. `flush chain` on a chain that does not exist is an nft ERROR that
# rejects the whole `nft -f`, so an idempotent teardown flushes only the tables a
# SUCCESSFUL typed query (nft_fragment_observe_chain) showed holding rules —
# same contract as nft_fragment_render_portscan_classic_cleanup.
# shellcheck disable=SC2120  # core/nftban_ddos_classic.sh passes table specs
nft_fragment_render_synproxy_cleanup() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"
    local -a tables=("$@")
    if (( ${#tables[@]} == 0 )); then
        tables=("$table_ipv4" "$table_ipv6")
    fi
    local flush_lines="" t
    for t in "${tables[@]}"; do
        flush_lines="${flush_lines}flush chain ${t} ${chain}"$'\n'
    done

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-ddos-synproxy-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan SYNPROXY - CLEANUP
# Generated: ${timestamp}
# Managed by nftband

# Flush SYNPROXY chains (nftban-owned, safe to flush entirely)
${flush_lines}
# NOTE: Raw prerouting cleanup is handled by _nft_cleanup_synproxy_raw()
# which deletes only nftban-managed rules (matching comment "SYNPROXY:")
# to avoid destroying Docker/K8s/other rules in the raw prerouting chain.
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# DDOS PREFIX AGGREGATION FRAGMENTS
# =============================================================================

# Render DDoS prefix aggregation fragment for distributed attack detection
# Tracks by /24 (IPv4) and /64 (IPv6) prefixes to detect botnets
# Writes to: /etc/nftban/rules.d/18-ddos-prefix.nft
nft_fragment_render_ddos_prefix() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"

    # Rate limits for prefix aggregation (higher than per-IP)
    local syn_rate="${DDOS_PREFIX_SYN_RATE:-100/second}"
    local syn_burst="${DDOS_PREFIX_SYN_BURST:-200}"
    local conn_rate="${DDOS_PREFIX_CONN_RATE:-500/second}"
    local conn_burst="${DDOS_PREFIX_CONN_BURST:-1000}"

    # Meter names
    local syn_meter="${DDOS_PREFIX_METER_SYN:-ddos_prefix_syn}"
    local conn_meter="${DDOS_PREFIX_METER_CONN:-ddos_prefix_conn}"

    # Network masks
    local ipv4_mask="${DDOS_PREFIX_IPV4_MASK:-/24}"
    local ipv6_mask="${DDOS_PREFIX_IPV6_MASK:-/64}"

    # Convert CIDR to nftables bitmask for IPv4
    local ipv4_bitmask
    case "$ipv4_mask" in
        /24) ipv4_bitmask="255.255.255.0" ;;
        /16) ipv4_bitmask="255.255.0.0" ;;
        /8)  ipv4_bitmask="255.0.0.0" ;;
        *)   ipv4_bitmask="255.255.255.0" ;;  # default to /24
    esac

    # Convert CIDR to nftables bitmask for IPv6
    local ipv6_bitmask
    case "$ipv6_mask" in
        /64) ipv6_bitmask="ffff:ffff:ffff:ffff::" ;;
        /48) ipv6_bitmask="ffff:ffff:ffff::" ;;
        /32) ipv6_bitmask="ffff:ffff::" ;;
        *)   ipv6_bitmask="ffff:ffff:ffff:ffff::" ;;  # default to /64
    esac

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/18-ddos-prefix.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Prefix Aggregation Protection
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# PURPOSE: Detect distributed botnets by aggregating traffic by network prefix.
# A single IP might stay under rate limits, but many IPs from the same /24
# subnet will trigger this protection.
#
# IPv4 Prefix: ${ipv4_mask} (${ipv4_bitmask})
# IPv6 Prefix: ${ipv6_mask} (${ipv6_bitmask})
# SYN Rate: ${syn_rate} burst ${syn_burst}
# Conn Rate: ${conn_rate} burst ${conn_burst}

# v1.228.6: the nft meter shorthand created an implicit dynamic set —
# 65535 cap, NO timeout, monotonic growth, inline (unflushable) on nft <= 1.0.9.
# Measured outcome: at capacity a NEW key cannot insert, the rule does not
# match, and traffic takes the unconditional drop below. Explicit named dynamic
# sets bound the state by activity (timeout expires idle keys), keep ONE
# addressable runtime form on every supported nft, and declare size/timeout
# for audit and health. Prefix keys aggregate many hosts (lower cardinality,
# longer-lived behaviour): timeout 10m. Declarations precede the rules that
# reference them; sets persist across fragment re-application (flush chain does
# not touch them) and converge on full rebuild (table delete + recreate).

# --- IPv4 Prefix Aggregation ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}
add set ${table_ipv4} ${syn_meter} { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 10m; comment "v1.228.6 bounded prefix SYN rate state"; }
add set ${table_ipv4} ${conn_meter} { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 10m; comment "v1.228.6 bounded prefix conn rate state"; }

# SYN flood protection by /24 prefix
add rule ${table_ipv4} ${chain} tcp flags syn update @${syn_meter} { ip saddr & ${ipv4_bitmask} limit rate ${syn_rate} burst ${syn_burst} packets } return comment "Prefix SYN: rate OK"
add rule ${table_ipv4} ${chain} tcp flags syn counter name total_input_drop counter drop comment "Prefix SYN flood: ${ipv4_mask} rate exceeded"

# Connection rate by /24 prefix
add rule ${table_ipv4} ${chain} ct state new update @${conn_meter} { ip saddr & ${ipv4_bitmask} limit rate ${conn_rate} burst ${conn_burst} packets } return comment "Prefix conn: rate OK"
add rule ${table_ipv4} ${chain} ct state new counter name total_input_drop counter drop comment "Prefix conn flood: ${ipv4_mask} rate exceeded"

# Return to input chain for remaining traffic
add rule ${table_ipv4} ${chain} return

# --- IPv6 Prefix Aggregation ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}
add set ${table_ipv6} ${syn_meter}6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 10m; comment "v1.228.6 bounded prefix SYN rate state"; }
add set ${table_ipv6} ${conn_meter}6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 10m; comment "v1.228.6 bounded prefix conn rate state"; }

# SYN flood protection by /64 prefix
add rule ${table_ipv6} ${chain} tcp flags syn update @${syn_meter}6 { ip6 saddr & ${ipv6_bitmask} limit rate ${syn_rate} burst ${syn_burst} packets } return comment "Prefix SYN: rate OK"
add rule ${table_ipv6} ${chain} tcp flags syn counter name total_input_drop counter drop comment "Prefix SYN flood: ${ipv6_mask} rate exceeded"

# Connection rate by /64 prefix
add rule ${table_ipv6} ${chain} ct state new update @${conn_meter}6 { ip6 saddr & ${ipv6_bitmask} limit rate ${conn_rate} burst ${conn_burst} packets } return comment "Prefix conn: rate OK"
add rule ${table_ipv6} ${chain} ct state new counter name total_input_drop counter drop comment "Prefix conn flood: ${ipv6_mask} rate exceeded"

# Return to input chain
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render DDoS prefix aggregation jump rules fragment
# v1.61.0: Insert BEFORE @tcp_ports_in (not append) so prefix sees service-port floods.
# Same proven anchor as DDoS classic (lines 1030-1032).
nft_fragment_render_ddos_prefix_jump() { nftban_writers_run _nft_fragment_render_ddos_prefix_jump_held; }
_nft_fragment_render_ddos_prefix_jump_held() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"
        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_SERVICE' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" \
                comment "\"Prefix aggregation protection\"" 2>/dev/null || {
                echo "WARNING: Failed to insert prefix jump at ANCHOR_SERVICE in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_SERVICE not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return dummy path for API compatibility (no fragment file written)
    echo "/dev/null"
}

# Render DDoS prefix aggregation cleanup fragment (for disable)
# v1.233.1: optional [table-spec ...] (e.g. "ip nftban") limits the flush to the
# tables the caller names; with no argument both families are rendered, as
# before. `flush chain` on a chain that does not exist is an nft ERROR that
# rejects the whole `nft -f`, so an idempotent teardown flushes only the tables a
# SUCCESSFUL typed query (nft_fragment_observe_chain) showed holding rules —
# same contract as nft_fragment_render_portscan_classic_cleanup.
# shellcheck disable=SC2120  # core/nftban_ddos_classic.sh passes table specs
nft_fragment_render_ddos_prefix_cleanup() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"
    local -a tables=("$@")
    if (( ${#tables[@]} == 0 )); then
        tables=("$table_ipv4" "$table_ipv6")
    fi
    local flush_lines="" t
    for t in "${tables[@]}"; do
        flush_lines="${flush_lines}flush chain ${t} ${chain}"$'\n'
    done

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-ddos-prefix-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Prefix Aggregation - CLEANUP
# Generated: ${timestamp}
# Managed by nftband

# Flush prefix aggregation chains
${flush_lines}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# DDOS CLASSIC FRAGMENTS
# =============================================================================

# Render DDoS classic fragment with full protection rules
nft_fragment_render_ddos_classic() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_NFT_CHAIN:-ddos_protection}"

    # Rate limits and bursts
    # v1.67.1: Removed syn_rate/syn_burst (SYN flood deduped to base input)
    local icmp_rate="${DDOS_CLASSIC_ICMP_RATE:-10/second}"
    local icmp_burst="${DDOS_CLASSIC_ICMP_BURST:-20}"
    local icmpv6_rate="${DDOS_CLASSIC_ICMPV6_RATE:-10/second}"
    local icmpv6_burst="${DDOS_CLASSIC_ICMPV6_BURST:-20}"
    local udp_rate="${DDOS_CLASSIC_UDP_RATE:-100/second}"
    local udp_burst="${DDOS_CLASSIC_UDP_BURST:-200}"

    # Connection limits per service
    # v1.67.1: Removed ssh_limit, http_limit, https_limit (deduped to base input)
    # v1.233.0: Removed smtp_limit — the SMTP:25 fragment rule was deduped to the
    #           base MAIL rule, leaving this producer with no consumer.
    local dns_limit="${DDOS_CLASSIC_DNS_CONN_LIMIT:-50}"

    # v1.67.1: Removed SSH port detection — no longer needed (SSH ct count deduped to base)

    # Meter names
    # v1.67.1: Removed syn_meter (SYN flood deduped to base input)
    local icmp_meter="${DDOS_CLASSIC_ICMP_METER:-ddos_icmp_flood}"
    local udp_meter="${DDOS_CLASSIC_UDP_METER:-ddos_udp_flood}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/20-ddos-classic.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Classic Protection
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# v1.67.1: Removed duplicate SYN/SSH/HTTP/HTTPS rules (base input handles these).
# Remaining unique thresholds (v1.233.0: every ct count below is PER SOURCE IP —
# keyed with ip saddr / ip6 saddr into a named dynamic set; ESTABLISHED counts
# toward that source's own cap; over-cap DROPs silently):
#   DNS Conn: max ${dns_limit} concurrent PER SOURCE (TCP+UDP, no base equivalent)
# SMTP/25 is NOT emitted here: the unconditional base MAIL rule {25,465,587} is
# the sole connlimit authority for TCP/25 (FSI-DUPLICATE-ENFORCEMENT).
#   ICMP Rate: ${icmp_rate} burst ${icmp_burst}
#   UDP Rate: ${udp_rate} burst ${udp_burst}

# --- IPv4 DDoS Protection ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# v1.228.6: nft meter shorthand converted to explicit named dynamic
# sets (size + timeout declared). The shorthand's implicit set was capped at
# 65535 with NO expiry: ddos_dns_udp SATURATED on four production resolvers
# (2026-08-04) and every NEW source's DNS/UDP fell through to the drop below —
# a measured outage, silent, unflushable on nft <= 1.0.9 (inline meter form).
# timeout 5m bounds state to the recently-active source population; a source
# idle > ~2s already has a full token bucket, so expiry changes no enforcement
# outcome for any source active within the window. AT CAPACITY the fallthrough
# drop remains (FAIL_CLOSED under >65535 concurrently-active sources — genuine
# flood conditions), now self-healing via expiry and visible to health checks.
add set ${table_ipv4} ddos_dns_udp { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded DNS/UDP rate state"; }
add set ${table_ipv4} ${icmp_meter} { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded ICMP rate state"; }
add set ${table_ipv4} ${udp_meter} { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded UDP rate state"; }

# v1.67.1: Removed duplicate SYN flood meter + SSH/HTTP/HTTPS conn limits.
# Base input DETECT phase already enforces:
#   - SYN rate (syn_meter_v4, 25/sec) — tighter, fires first, terminal accept
#   - SSH ct count (base __CT_LIMIT_SSH__) — same threshold, fires first
#   - HTTP/HTTPS ct count (base __CT_LIMIT_HTTP__) — same threshold, fires first
#     (cmd_firewall.sh substitutes DDOS_CLASSIC_HTTP_CONN_LIMIT into that
#      placeholder, so the base cap and the classic cap are one value)
# Only unique protections remain below.

# DNS Protection (unique — no base schema equivalent)
# >>> NFTBAN-GENERATED connlimit fragment (family 4) — regenerate with scripts/ci/gen-connlimit-projection.sh
add set ${table_ipv4} connlimit_dns_v4 { type ipv4_addr; size 65535; flags dynamic; }
add rule ${table_ipv4} ${chain} ct state new tcp dport 53 add @connlimit_dns_v4 { ip saddr ct count over ${dns_limit} } counter name total_input_drop counter drop comment "DNS: max ${dns_limit} concurrent PER SOURCE"
# <<< NFTBAN-GENERATED connlimit fragment (family 4)
add rule ${table_ipv4} ${chain} udp dport 53 update @ddos_dns_udp { ip saddr limit rate ${dns_limit}/second burst ${dns_limit} packets } return comment "DNS/UDP: rate OK"
add rule ${table_ipv4} ${chain} udp dport 53 counter name total_input_drop counter drop comment "DNS/UDP flood: rate exceeded"

# ICMP Rate Limiting (unique — base allows ICMP without rate limit)
add rule ${table_ipv4} ${chain} ip protocol icmp update @${icmp_meter} { ip saddr limit rate ${icmp_rate} burst ${icmp_burst} packets } return comment "ICMP: rate OK"
add rule ${table_ipv4} ${chain} ip protocol icmp counter name total_input_drop counter drop comment "ICMP flood: rate exceeded"

# UDP Flood Protection (unique — generic UDP rate limit)
add rule ${table_ipv4} ${chain} ip protocol udp update @${udp_meter} { ip saddr limit rate ${udp_rate} burst ${udp_burst} packets } return comment "UDP: rate OK"
add rule ${table_ipv4} ${chain} ip protocol udp counter name total_input_drop counter drop comment "UDP flood: rate exceeded"

# Return to input chain
add rule ${table_ipv4} ${chain} return

# --- IPv6 DDoS Protection ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

# v1.228.6: same conversion as IPv4 — parity is mandatory (ddos_dns_udp6
# measured at 70-71% occupancy on two resolvers; a v4-only fix leaves the
# outage latent on v6).
add set ${table_ipv6} ddos_dns_udp6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded DNS/UDP rate state"; }
add set ${table_ipv6} ${icmp_meter}6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded ICMPv6 rate state"; }
add set ${table_ipv6} ${udp_meter}6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded UDP rate state"; }

# v1.67.1: Same deduplication as IPv4 — removed SYN meter + SSH/HTTP/HTTPS conn limits.

# DNS Protection (unique)
# >>> NFTBAN-GENERATED connlimit fragment (family 6) — regenerate with scripts/ci/gen-connlimit-projection.sh
add set ${table_ipv6} connlimit_dns_v6 { type ipv6_addr; size 65535; flags dynamic; }
add rule ${table_ipv6} ${chain} ct state new tcp dport 53 add @connlimit_dns_v6 { ip6 saddr ct count over ${dns_limit} } counter name total_input_drop counter drop comment "DNS: max ${dns_limit} concurrent PER SOURCE"
# <<< NFTBAN-GENERATED connlimit fragment (family 6)
add rule ${table_ipv6} ${chain} meta l4proto udp udp dport 53 update @ddos_dns_udp6 { ip6 saddr limit rate ${dns_limit}/second burst ${dns_limit} packets } return comment "DNS/UDP: rate OK"
add rule ${table_ipv6} ${chain} meta l4proto udp udp dport 53 counter name total_input_drop counter drop comment "DNS/UDP flood: rate exceeded"

# ICMPv6 Rate Limiting (unique)
add rule ${table_ipv6} ${chain} meta l4proto icmpv6 update @${icmp_meter}6 { ip6 saddr limit rate ${icmpv6_rate} burst ${icmpv6_burst} packets } return comment "ICMPv6: rate OK"
add rule ${table_ipv6} ${chain} meta l4proto icmpv6 counter name total_input_drop counter drop comment "ICMPv6 flood: rate exceeded"

# UDP Flood Protection (unique)
add rule ${table_ipv6} ${chain} meta l4proto udp update @${udp_meter}6 { ip6 saddr limit rate ${udp_rate} burst ${udp_burst} packets } return comment "UDP: rate OK"
add rule ${table_ipv6} ${chain} meta l4proto udp counter name total_input_drop counter drop comment "UDP flood: rate exceeded"

# Return to input chain
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render DDoS classic jump rules fragment
# v1.46.0 FIX-A: Insert BEFORE service port accept rules (was append → bypassed)
# Uses same position-aware strategy as SYNPROXY jump (line 642)
nft_fragment_render_ddos_classic_jump() { nftban_writers_run _nft_fragment_render_ddos_classic_jump_held; }
_nft_fragment_render_ddos_classic_jump_held() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_NFT_CHAIN:-ddos_protection}"

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"
        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_SERVICE' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" \
                comment "\"DDoS classic protection\"" 2>/dev/null || {
                echo "WARNING: Failed to insert DDoS jump at ANCHOR_SERVICE in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_SERVICE not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return a dummy path for API compatibility (no file written)
    echo "/dev/null"
}

# Render DDoS classic cleanup fragment (for disable)
# v1.233.1: optional [table-spec ...] (e.g. "ip nftban") limits the flush to the
# tables the caller names; with no argument both families are rendered, as
# before. `flush chain` on a chain that does not exist is an nft ERROR that
# rejects the whole `nft -f`, so an idempotent teardown flushes only the tables a
# SUCCESSFUL typed query (nft_fragment_observe_chain) showed holding rules —
# same contract as nft_fragment_render_portscan_classic_cleanup.
# shellcheck disable=SC2120  # core/nftban_ddos_classic.sh passes table specs
nft_fragment_render_ddos_classic_cleanup() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_NFT_CHAIN:-ddos_protection}"
    local -a tables=("$@")
    if (( ${#tables[@]} == 0 )); then
        tables=("$table_ipv4" "$table_ipv6")
    fi
    local flush_lines="" t
    for t in "${tables[@]}"; do
        flush_lines="${flush_lines}flush chain ${t} ${chain}"$'\n'
    done

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-ddos-classic-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Classic - CLEANUP
# Generated: ${timestamp}
# Managed by nftband

# Flush chains (removes all rules but keeps chain for reference safety)
${flush_lines}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# DDOS BAN SET FRAGMENTS (Stage 4 - High Attribution Bans)
# =============================================================================

# Render DDoS ban set fragment - creates sets with timeout
# These sets hold high-attribution banned IPs (proven real, not spoofed)
# Writes to: /etc/nftban/rules.d/03-ddos-ban-set.nft
nft_fragment_render_ddos_ban_set() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local ban_set="${DDOS_BAN_SET:-ddos_banned}"
    local ban_timeout="${DDOS_BAN_TIMEOUT:-1h}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/03-ddos-ban-set.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Ban Set - High Attribution Bans (Stage 4)
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# PURPOSE: Create sets for banned IPs with automatic timeout expiry
# These sets are populated programmatically when high-attribution
# criteria are met (completed handshakes, repeated violations, etc.)
#
# Ban criteria (require at least one):
#   1. Completed TCP handshakes + sustained abuse (proves real IP)
#   2. Repeated SYNPROXY failures (failed to complete handshake)
#   3. Persistence across time windows (not just a burst)

# --- IPv4 Ban Set ---
add set ${table_ipv4} ${ban_set} { type ipv4_addr; flags timeout; timeout ${ban_timeout}; comment "High-attribution banned IPs"; }

# --- IPv6 Ban Set ---
add set ${table_ipv6} ${ban_set}6 { type ipv6_addr; flags timeout; timeout ${ban_timeout}; comment "High-attribution banned IPs"; }
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render DDoS ban enforcement fragment - drops traffic from banned IPs
# Checked very early in input chain (after sanity, before rate limiting)
# Writes to: /etc/nftban/rules.d/04-ddos-ban-enforce.nft
nft_fragment_render_ddos_ban_enforce() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local ban_set="${DDOS_BAN_SET:-ddos_banned}"
    local ban_log="${DDOS_BAN_LOG:-true}"
    local log_prefix="${DDOS_BAN_LOG_PREFIX:-NFTBAN_BAN:}"
    local chain="ddos_ban_enforce"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/04-ddos-ban-enforce.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    # Build optional logging rules
    local log_rule_ipv4=""
    local log_rule_ipv6=""
    if [[ "$ban_log" == "true" ]]; then
        log_rule_ipv4="add rule ${table_ipv4} ${chain} ip saddr @${ban_set} limit rate 1/second burst 5 packets log prefix \"${log_prefix}DROP \" level warn"
        log_rule_ipv6="add rule ${table_ipv6} ${chain} ip6 saddr @${ban_set}6 limit rate 1/second burst 5 packets log prefix \"${log_prefix}DROP \" level warn"
    fi

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Ban Enforcement - High Attribution Bans (Stage 4)
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# PURPOSE: Drop all traffic from IPs in the ban set
# This chain runs EARLY in the input chain for efficiency.

# --- IPv4 Ban Enforcement ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# Log banned IP traffic (rate-limited to avoid log flood)
${log_rule_ipv4:+${log_rule_ipv4}
}
# Drop all traffic from banned IPs
add rule ${table_ipv4} ${chain} ip saddr @${ban_set} counter name total_input_drop counter drop comment "DDoS banned IP"

# Return for non-banned traffic
add rule ${table_ipv4} ${chain} return

# --- IPv6 Ban Enforcement ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

# Log banned IP traffic (rate-limited)
${log_rule_ipv6:+${log_rule_ipv6}
}
# Drop all traffic from banned IPs
add rule ${table_ipv6} ${chain} ip6 saddr @${ban_set}6 counter name total_input_drop counter drop comment "DDoS banned IP"

# Return for non-banned traffic
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render DDoS ban jump rules fragment
# v1.61.0: Insert BEFORE @blacklist_manual (not append) so DDoS-banned IPs get
# DDoS-specific attribution. After whitelist so admin trust overrides automated ban.
nft_fragment_render_ddos_ban_jump() { nftban_writers_run _nft_fragment_render_ddos_ban_jump_held; }
_nft_fragment_render_ddos_ban_jump_held() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="ddos_ban_enforce"

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"
        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_BAN' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" \
                comment "\"DDoS ban check (Stage 4)\"" 2>/dev/null || {
                echo "WARNING: Failed to insert ban jump at ANCHOR_BAN in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_BAN not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return dummy path for API compatibility (no fragment file written)
    echo "/dev/null"
}

# Render DDoS ban cleanup fragment (for disable)
nft_fragment_render_ddos_ban_cleanup() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local ban_set="${DDOS_BAN_SET:-ddos_banned}"
    local chain="ddos_ban_enforce"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-ddos-ban-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Ban - CLEANUP
# Generated: ${timestamp}
# Managed by nftband
#
# NOTE: This flushes the enforcement chain and clears ban sets.
# Use with caution - all banned IPs will be immediately unbanned.

# Flush enforcement chains
flush chain ${table_ipv4} ${chain}
flush chain ${table_ipv6} ${chain}

# Flush ban sets (unban all IPs)
flush set ${table_ipv4} ${ban_set}
flush set ${table_ipv6} ${ban_set}6
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# DDOS PENALTY LADDER FRAGMENTS
# =============================================================================

# _nft_fragment_ddos_penalty_input_sets <table-spec> — v1.240
# (BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-METER-NEVER-PENALISES).
# Prints the declarations of the penalty ladder's INPUT for one family: the
# sources whose new-SYN rate went OVER DDOS_CLASSIC_SYN_RATE/_BURST. Since
# v1.67.1 the scan read a meter (ddos_syn_flood) that nothing created, so no
# source was ever penalised. The base SYN meter (syn_meter_v4/v6) cannot be read
# instead: it holds EVERY source that opened a connection in the last 5 minutes
# and nft does not show a bucket's state, so reading it would strike every
# normal client.
#   ddos_syn_rate[6]       per-source SYN rate state (the limiter)
#   ddos_syn_offenders[6]  only the sources over that rate (what the scan reads)
# Bounded like every v1.228.6 limiter (size + timeout). The rule that fills them
# (nft_fragment_render_ddos_penalty_enforce) has NO verdict: it records and does
# not drop. At capacity an insert fails, the rule does not match, and traffic is
# unaffected (FAIL_OPEN_VISIBLE, scripts/ci/data/nft-limiter-capacity-policy.tsv).
_nft_fragment_ddos_penalty_input_sets() {
    local t="$1"
    # Literal names per family: the bounded-limiter guard reads declarations
    # from this source by name.
    if [[ "${t%% *}" == "ip6" ]]; then
        printf '%s\n' \
            "add set ${t} ddos_syn_rate6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment \"v1.240 penalty input SYN rate state\"; }" \
            "add set ${t} ddos_syn_offenders6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment \"v1.240 penalty input SYN flood sources\"; }"
    else
        printf '%s\n' \
            "add set ${t} ddos_syn_rate { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment \"v1.240 penalty input SYN rate state\"; }" \
            "add set ${t} ddos_syn_offenders { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment \"v1.240 penalty input SYN flood sources\"; }"
    fi
}

# Render penalty ladder sets with auto-expiry timeouts
# Writes to: /etc/nftban/rules.d/06-ddos-penalty-sets.nft
nft_fragment_render_ddos_penalty_sets() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"

    # Set names
    local set_limit_10s="${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}"
    local set_limit_5m="${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m}"
    local set_drop_5m="${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m}"
    local set_ban_1h="${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h}"

    # Timeouts
    local timeout_10s="${DDOS_PENALTY_TIMEOUT_10S:-10s}"
    local timeout_5m="${DDOS_PENALTY_TIMEOUT_5M:-5m}"
    local timeout_1h="${DDOS_PENALTY_TIMEOUT_1H:-1h}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/06-ddos-penalty-sets.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Penalty Ladder Sets
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# Penalty ladder progression:
#   1. ${set_limit_10s} -> Light rate limiting (${timeout_10s} auto-clear)
#   2. ${set_limit_5m}  -> Moderate rate limiting (${timeout_5m} auto-clear)
#   3. ${set_drop_5m}   -> Packet drop (${timeout_5m} auto-clear)
#   4. ${set_ban_1h}    -> Full ban (${timeout_1h} auto-clear)
#
# IPs are added programmatically and auto-expire after timeout.

# --- IPv4 Penalty Sets ---
add set ${table_ipv4} ${set_limit_10s} { type ipv4_addr; flags timeout; timeout ${timeout_10s}; comment "Light rate limit"; }
add set ${table_ipv4} ${set_limit_5m} { type ipv4_addr; flags timeout; timeout ${timeout_5m}; comment "Moderate rate limit"; }
add set ${table_ipv4} ${set_drop_5m} { type ipv4_addr; flags timeout; timeout ${timeout_5m}; comment "Packet drop"; }
add set ${table_ipv4} ${set_ban_1h} { type ipv4_addr; flags timeout; timeout ${timeout_1h}; comment "Full ban"; }

# --- IPv6 Penalty Sets ---
add set ${table_ipv6} ${set_limit_10s}6 { type ipv6_addr; flags timeout; timeout ${timeout_10s}; comment "Light rate limit"; }
add set ${table_ipv6} ${set_limit_5m}6 { type ipv6_addr; flags timeout; timeout ${timeout_5m}; comment "Moderate rate limit"; }
add set ${table_ipv6} ${set_drop_5m}6 { type ipv6_addr; flags timeout; timeout ${timeout_5m}; comment "Packet drop"; }
add set ${table_ipv6} ${set_ban_1h}6 { type ipv6_addr; flags timeout; timeout ${timeout_1h}; comment "Full ban"; }

# --- Ladder input (v1.240): sources over the SYN flood rate ---
$(_nft_fragment_ddos_penalty_input_sets "$table_ipv4")
$(_nft_fragment_ddos_penalty_input_sets "$table_ipv6")
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render penalty ladder enforcement rules
# Writes to: /etc/nftban/rules.d/07-ddos-penalty-enforce.nft
nft_fragment_render_ddos_penalty_enforce() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PENALTY_CHAIN:-ddos_penalty}"

    # Set names
    local set_limit_10s="${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}"
    local set_limit_5m="${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m}"
    local set_drop_5m="${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m}"
    local set_ban_1h="${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h}"

    # Rate limits for penalty levels
    local limit_10s_rate="${DDOS_PENALTY_LIMIT_10S_RATE:-50/second}"
    local limit_10s_burst="${DDOS_PENALTY_LIMIT_10S_BURST:-100}"
    local limit_5m_rate="${DDOS_PENALTY_LIMIT_5M_RATE:-10/second}"
    local limit_5m_burst="${DDOS_PENALTY_LIMIT_5M_BURST:-20}"

    # v1.240: the ladder input threshold is the configured per-source SYN flood
    # rate (existing keys and defaults; see _nft_fragment_ddos_penalty_input_sets).
    local syn_rate="${DDOS_CLASSIC_SYN_RATE:-100/second}"
    local syn_burst="${DDOS_CLASSIC_SYN_BURST:-200}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/07-ddos-penalty-enforce.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Penalty Ladder Enforcement
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# Enforcement order (most severe first):
#   1. Ban set     -> drop immediately
#   2. Drop set    -> drop
#   3. Limit 5m    -> severe rate limit
#   4. Limit 10s   -> moderate rate limit

# --- IPv4 Enforcement Chain ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# Ladder input (v1.240): record a source whose new-SYN rate is OVER the SYN
# flood rate. No verdict: every packet continues to the rules below unchanged.
add rule ${table_ipv4} ${chain} tcp flags syn ct state new update @ddos_syn_rate { ip saddr limit rate over ${syn_rate} burst ${syn_burst} packets } update @ddos_syn_offenders { ip saddr } comment "Penalty input: SYN flood source"

# Level 4: Full ban - drop all packets immediately
add rule ${table_ipv4} ${chain} ip saddr @${set_ban_1h} counter name total_input_drop counter drop comment "Penalty: 1h ban"

# Level 3: Drop set - drop all packets
add rule ${table_ipv4} ${chain} ip saddr @${set_drop_5m} counter name total_input_drop counter drop comment "Penalty: 5m drop"

# Level 2: Severe rate limit (5m)
add rule ${table_ipv4} ${chain} ip saddr @${set_limit_5m} limit rate ${limit_5m_rate} burst ${limit_5m_burst} packets counter return comment "Penalty: 5m rate limit OK"
add rule ${table_ipv4} ${chain} ip saddr @${set_limit_5m} counter name total_input_drop counter drop comment "Penalty: 5m rate exceeded"

# Level 1: Light rate limit (10s)
add rule ${table_ipv4} ${chain} ip saddr @${set_limit_10s} limit rate ${limit_10s_rate} burst ${limit_10s_burst} packets counter return comment "Penalty: 10s rate limit OK"
add rule ${table_ipv4} ${chain} ip saddr @${set_limit_10s} counter name total_input_drop counter drop comment "Penalty: 10s rate exceeded"

# Return for non-penalized traffic
add rule ${table_ipv4} ${chain} return

# --- IPv6 Enforcement Chain ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

# Ladder input (v1.240): same as IPv4.
add rule ${table_ipv6} ${chain} tcp flags syn ct state new update @ddos_syn_rate6 { ip6 saddr limit rate over ${syn_rate} burst ${syn_burst} packets } update @ddos_syn_offenders6 { ip6 saddr } comment "Penalty input: SYN flood source"

# Level 4: Full ban - drop all packets immediately
add rule ${table_ipv6} ${chain} ip6 saddr @${set_ban_1h}6 counter name total_input_drop counter drop comment "Penalty: 1h ban"

# Level 3: Drop set - drop all packets
add rule ${table_ipv6} ${chain} ip6 saddr @${set_drop_5m}6 counter name total_input_drop counter drop comment "Penalty: 5m drop"

# Level 2: Severe rate limit (5m)
add rule ${table_ipv6} ${chain} ip6 saddr @${set_limit_5m}6 limit rate ${limit_5m_rate} burst ${limit_5m_burst} packets counter return comment "Penalty: 5m rate limit OK"
add rule ${table_ipv6} ${chain} ip6 saddr @${set_limit_5m}6 counter name total_input_drop counter drop comment "Penalty: 5m rate exceeded"

# Level 1: Light rate limit (10s)
add rule ${table_ipv6} ${chain} ip6 saddr @${set_limit_10s}6 limit rate ${limit_10s_rate} burst ${limit_10s_burst} packets counter return comment "Penalty: 10s rate limit OK"
add rule ${table_ipv6} ${chain} ip6 saddr @${set_limit_10s}6 counter name total_input_drop counter drop comment "Penalty: 10s rate exceeded"

# Return for non-penalized traffic
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render penalty ladder jump rules
# v1.61.0: Insert BEFORE established,related (not append) so penalized IPs cannot
# benefit from stateful bypass. After port_allow so admin per-IP grants override penalty.
nft_fragment_render_ddos_penalty_jump() { nftban_writers_run _nft_fragment_render_ddos_penalty_jump_held; }
_nft_fragment_render_ddos_penalty_jump_held() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PENALTY_CHAIN:-ddos_penalty}"

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"
        # Skip if jump already exists
        if nft -a list chain ${table_fam} input 2>/dev/null | grep "jump ${chain}" >/dev/null 2>&1; then
            continue
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_ESTABLISHED' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            nft insert rule ${table_fam} input position "$handle" jump "${chain}" \
                comment "\"DDoS penalty ladder\"" 2>/dev/null || {
                echo "WARNING: Failed to insert penalty jump at ANCHOR_ESTABLISHED in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: No fallback — anchor is required (health check validates presence)
        echo "ERROR: ANCHOR_ESTABLISHED not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return dummy path for API compatibility (no fragment file written)
    echo "/dev/null"
}

# Render penalty ladder cleanup fragment (for disable)
# v1.233.1: optional [table-spec ...] (e.g. "ip nftban") limits the flush (and that family's penalty-set deletion) to the
# tables the caller names; with no argument both families are rendered, as
# before. `flush chain` on a chain that does not exist is an nft ERROR that
# rejects the whole `nft -f`, so an idempotent teardown flushes only the tables a
# SUCCESSFUL typed query (nft_fragment_observe_chain) showed holding rules —
# same contract as nft_fragment_render_portscan_classic_cleanup.
# shellcheck disable=SC2120  # core/nftban_ddos_classic.sh passes table specs
nft_fragment_render_ddos_penalty_cleanup() {
    local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${DDOS_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${DDOS_PENALTY_CHAIN:-ddos_penalty}"

    # Set names
    local set_limit_10s="${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}"
    local set_limit_5m="${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m}"
    local set_drop_5m="${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m}"
    local set_ban_1h="${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h}"
    local -a tables=("$@")
    if (( ${#tables[@]} == 0 )); then
        tables=("$table_ipv4" "$table_ipv6")
    fi
    local body="" t sfx
    for t in "${tables[@]}"; do
        body="${body}flush chain ${t} ${chain}"$'\n'
    done
    for t in "${tables[@]}"; do
        sfx=""; [[ "${t%% *}" == "ip6" ]] && sfx="6"
        body="${body}delete set ${t} ${set_limit_10s}${sfx}"$'\n'
        body="${body}delete set ${t} ${set_limit_5m}${sfx}"$'\n'
        body="${body}delete set ${t} ${set_drop_5m}${sfx}"$'\n'
        body="${body}delete set ${t} ${set_ban_1h}${sfx}"$'\n'
        # v1.240 ladder input sets. A ladder deployed before v1.240 has none,
        # and `delete set` of an absent set rejects the whole transaction, so
        # each one is declared first (a no-op when it exists) and then deleted.
        body="${body}$(_nft_fragment_ddos_penalty_input_sets "$t")"$'\n'
        body="${body}delete set ${t} ddos_syn_rate${sfx}"$'\n'
        body="${body}delete set ${t} ddos_syn_offenders${sfx}"$'\n'
    done

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-ddos-penalty-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan DDoS Penalty Ladder - CLEANUP
# Generated: ${timestamp}
# Managed by nftband
#
# Flushes penalty chain and deletes penalty sets

# Flush enforcement chains
${body}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# PORT CONFIGURATION FRAGMENTS
# =============================================================================

# Render port configuration fragment
# Usage: nft_fragment_render_ports <allowed_tcp_ports> <allowed_udp_ports>
nft_fragment_render_ports() {
    local tcp_ports="${1:-22,80,443}"
    local udp_ports="${2:-53,123}"
    local table_ipv4="${PORT_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${PORT_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${PORT_NFT_CHAIN:-port_filter}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/30-port-config.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan Port Configuration
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# TCP Ports: ${tcp_ports}
# UDP Ports: ${udp_ports}

# --- IPv4 ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# Allow specified TCP ports
add rule ${table_ipv4} ${chain} tcp dport { ${tcp_ports} } accept

# Allow specified UDP ports
add rule ${table_ipv4} ${chain} udp dport { ${udp_ports} } accept

# --- IPv6 ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

add rule ${table_ipv6} ${chain} tcp dport { ${tcp_ports} } accept
add rule ${table_ipv6} ${chain} udp dport { ${udp_ports} } accept
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# HTTP BOT GUARD FRAGMENTS (v1.21.0, sets v1.21.4)
# =============================================================================

# Ensure HTTP Bot Guard nft sets exist (idempotent)
# Since v1.21.4 these sets are in the base schema (nftables.conf).
# This function is for systems that haven't rebuilt their schema yet.
# Writes to: /etc/nftban/rules.d/14-http-botguard-sets.nft
nft_fragment_render_http_botguard_sets() {
    local table_ipv4="${BOTGUARD_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${BOTGUARD_NFT_TABLE_IPV6:-ip6 nftban}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/14-http-botguard-sets.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    # v1.236: declare only the sets that are missing. Once the chain's packet-path rule
    # has added to http_bot_suspect, the kernel reports it as "size 65535; flags
    # dynamic,timeout"; re-adding it as "flags timeout" was refused (File exists), so
    # every re-apply of an enabled BotGuard (enable, reload step 4c) failed here.
    local spec base comment ver name table type adds=""
    for spec in \
        "http_bot_suspect|Kernel-populated HTTP bot suspects" \
        "http_bot_pending|Awaiting bot classification" \
        "http_bot_allow|Verified allowed crawlers" \
        "http_bot_grey|Suspicious bots, throttled" \
        "http_bot_ban|Denied/malicious bots" \
        "http_bot_emergency|Emergency pressure blocks"; do
        base="${spec%%|*}"
        comment="${spec#*|}"
        for ver in 4 6; do
            if [[ "$ver" == 4 ]]; then
                name="$base" table="$table_ipv4" type="ipv4_addr"
            else
                name="${base}6" table="$table_ipv6" type="ipv6_addr"
            fi
            # Typed presence probe: only a verified PRESENT skips the declaration; a set that
            # cannot be observed refuses the render instead of being read as absent.
            if ! _nft_fragment_obs_probe_ready || ! declare -F nftban_nft_probe_set >/dev/null 2>&1; then
                echo "ERROR: typed set probe unavailable — BotGuard sets NOT rendered" >&2
                return 1
            fi
            if ! nftban_nft_probe_set "${table%% *}" "${table#* }" "$name" botguard_sets; then
                echo "ERROR: cannot observe ${table} ${name} (${NFTBAN_NFT_PROBE_CLASS:-UNKNOWN}) — BotGuard sets NOT rendered" >&2
                return 1
            fi
            [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" == "PRESENT" ]] && continue
            adds+="add set ${table} ${name} { type ${type}; flags timeout; comment \"${comment}\"; }"$'\n'
        done
    done

    # Every set already exists: nothing to apply.
    if [[ -z "$adds" ]]; then
        echo "/dev/null"
        return 0
    fi

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan HTTP Bot Guard - Set Definitions
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# These sets are always present (cost nothing when empty).
# Since v1.21.4 they are also in the base nftables.conf schema.
# This fragment declares only the sets missing on this system.

${adds}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render HTTP Bot Guard enforcement chain fragment
# Order: allow(bypass) → ban(drop) → emergency(drop) → grey(throttle) → pending(light throttle) → suspect meter → return
# Writes to: /etc/nftban/rules.d/15-http-botguard.nft
nft_fragment_render_http_botguard() {
    local table_ipv4="${BOTGUARD_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${BOTGUARD_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${BOTGUARD_NFT_CHAIN:-http_bot_guard}"

    # Suspect marking meter config
    # v1.191 (8B FP fix): raised the blind L4 suspect meter from 30/s burst 60 to a
    # browser-burst-safe default (100/s burst 200) so a legitimate retina/e-shop/gallery/
    # WooCommerce page-load asset fan-out no longer auto-suspects (the confirmed FP class).
    # The meter stays as fast gross-connection protection; BotScan does the slow
    # request-class refinement. Lab-tuned; operator-overridable via HTTP_BOT_SUSPECT_RATE.
    local suspect_rate="${HTTP_BOT_SUSPECT_RATE:-100/second}"
    local suspect_burst="${HTTP_BOT_SUSPECT_BURST:-200}"
    local suspect_timeout="${HTTP_BOT_SUSPECT_TIMEOUT:-5m}"

    # Grey throttle config (v1.191: raised 5/s→25/s so a greyed browser-like client is
    # not throttled to 5/s; sustained abuse still constrained well below normal browsing)
    local grey_rate="${HTTP_BOT_GREY_RATE:-25/second}"
    local grey_burst="${HTTP_BOT_GREY_BURST:-50}"

    # Pending throttle config (v1.191: raised 15/s→50/s so an awaiting-verify real client
    # is not crippled while pending)
    local pending_rate="${HTTP_BOT_PENDING_RATE:-50/second}"
    local pending_burst="${HTTP_BOT_PENDING_BURST:-100}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/15-http-botguard.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan HTTP Bot Guard - Enforcement Chain
# Generated: ${timestamp}
# Managed by nftband - DO NOT EDIT MANUALLY
#
# Architecture: Kernel DETECTS, Go DECIDES, Kernel ENFORCES
# Set ownership: suspect=kernel, allow/ban/grey/emergency/pending=Go
#
# v1.236 (BUG-BOTGUARD-JUMP-AFTER-SYN-RATE-ACCEPT-BAN-NEVER-ENFORCED): the jump now sits before
# ANCHOR_DETECT, ahead of the base SYN-rate "accept" that used to take every new HTTP(S)
# connection before BotGuard saw it. Because the chain now runs BEFORE the DDoS / connlimit /
# SYN-rate checks, its pass verdicts are return (exempt from the rest of BotGuard only), not
# accept — verified crawlers and in-rate grey/pending sources still go through the DDoS
# checks and the service-port accept, exactly as when the chain ran after them.
#
# Chain order (most permissive → most restrictive):
#   1. Allow set: bypass throttle (verified crawlers)
#   2. Ban set: full drop (denied/malicious bots)
#   3. Emergency set: immediate drop (pressure mode)
#   4. Grey set: heavy throttle (suspicious bots)
#   5. Pending set: light throttle (awaiting classification)
#   6. Suspect meter: mark new suspects for Go classification
#   7. Return: back to input chain

# --- IPv4 HTTP Bot Guard ---
add chain ${table_ipv4} ${chain}
flush chain ${table_ipv4} ${chain}

# v1.228.6: throttle/suspect meters converted from the meter shorthand to
# explicit named dynamic sets — bounded (timeout expires idle sources),
# addressable on every nft version, size/timeout declared. Throttle-state
# cardinality is already bounded by the grey/pending membership sets; the
# suspect meter is a rate-over marker: at capacity a NEW source cannot
# insert, the rule does not match, and NO suspect marking happens —
# FAIL_OPEN (bounded protection loss, no availability impact).
add set ${table_ipv4} http_bot_grey_meter { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded grey-throttle rate state"; }
add set ${table_ipv4} http_bot_pending_meter { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded pending-throttle rate state"; }
add set ${table_ipv4} http_bot_meter { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded suspect-marking rate state"; }

# 1. Allow set: verified crawlers bypass throttle
add rule ${table_ipv4} ${chain} ip saddr @http_bot_allow return comment "BotGuard: verified crawler allow"

# 2. Ban set: denied/malicious bots get dropped
add rule ${table_ipv4} ${chain} ip saddr @http_bot_ban counter name total_input_drop counter drop comment "BotGuard: denied bot ban"

# 3. Emergency set: pressure mode immediate drop
add rule ${table_ipv4} ${chain} ip saddr @http_bot_emergency counter name total_input_drop counter drop comment "BotGuard: emergency drop"

# 4. Grey set: suspicious bots get heavy throttle
add rule ${table_ipv4} ${chain} ip saddr @http_bot_grey tcp dport {80, 443} ct state new update @http_bot_grey_meter { ip saddr limit rate ${grey_rate} burst ${grey_burst} packets } return comment "BotGuard: grey throttle OK"
add rule ${table_ipv4} ${chain} ip saddr @http_bot_grey tcp dport {80, 443} counter name total_input_drop counter drop comment "BotGuard: grey throttle exceeded"

# 5. Pending set: awaiting classification, light throttle
add rule ${table_ipv4} ${chain} ip saddr @http_bot_pending tcp dport {80, 443} ct state new update @http_bot_pending_meter { ip saddr limit rate ${pending_rate} burst ${pending_burst} packets } return comment "BotGuard: pending throttle OK"
add rule ${table_ipv4} ${chain} ip saddr @http_bot_pending tcp dport {80, 443} counter name total_input_drop counter drop comment "BotGuard: pending throttle exceeded"

# 6. Suspect meter: mark IPs exceeding rate for Go classification
add rule ${table_ipv4} ${chain} tcp dport {80, 443} ct state new update @http_bot_meter { ip saddr limit rate over ${suspect_rate} burst ${suspect_burst} packets } add @http_bot_suspect { ip saddr timeout ${suspect_timeout} } comment "BotGuard: suspect marking"

# 7. Return to input chain
add rule ${table_ipv4} ${chain} return

# --- IPv6 HTTP Bot Guard ---
add chain ${table_ipv6} ${chain}
flush chain ${table_ipv6} ${chain}

# v1.228.6: same conversion as IPv4 (v4/v6 parity mandatory).
add set ${table_ipv6} http_bot_grey_meter6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded grey-throttle rate state"; }
add set ${table_ipv6} http_bot_pending_meter6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded pending-throttle rate state"; }
add set ${table_ipv6} http_bot_meter6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; comment "v1.228.6 bounded suspect-marking rate state"; }

# 1. Allow set
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_allow6 return comment "BotGuard: verified crawler allow"

# 2. Ban set
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_ban6 counter name total_input_drop counter drop comment "BotGuard: denied bot ban"

# 3. Emergency set
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_emergency6 counter name total_input_drop counter drop comment "BotGuard: emergency drop"

# 4. Grey set
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_grey6 tcp dport {80, 443} ct state new update @http_bot_grey_meter6 { ip6 saddr limit rate ${grey_rate} burst ${grey_burst} packets } return comment "BotGuard: grey throttle OK"
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_grey6 tcp dport {80, 443} counter name total_input_drop counter drop comment "BotGuard: grey throttle exceeded"

# 5. Pending set
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_pending6 tcp dport {80, 443} ct state new update @http_bot_pending_meter6 { ip6 saddr limit rate ${pending_rate} burst ${pending_burst} packets } return comment "BotGuard: pending throttle OK"
add rule ${table_ipv6} ${chain} ip6 saddr @http_bot_pending6 tcp dport {80, 443} counter name total_input_drop counter drop comment "BotGuard: pending throttle exceeded"

# 6. Suspect meter
add rule ${table_ipv6} ${chain} tcp dport {80, 443} ct state new update @http_bot_meter6 { ip6 saddr limit rate over ${suspect_rate} burst ${suspect_burst} packets } add @http_bot_suspect6 { ip6 saddr timeout ${suspect_timeout} } comment "BotGuard: suspect marking"

# 7. Return
add rule ${table_ipv6} ${chain} return
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# Render HTTP Bot Guard jump rules fragment
# v1.61.0: Insert BEFORE @tcp_ports_in (not append) so botguard classifies HTTP
# traffic before service accept. Port-scoped to 80/443 only.
# v1.236: before ANCHOR_DETECT, not ANCHOR_SERVICE — the base "SYN rate OK" rule between them
# accepts every new connection to a service port, so at ANCHOR_SERVICE no new HTTP(S)
# connection ever reached the ban set (lab2: banned source admitted 1438/1438).
nft_fragment_render_http_botguard_jump() { nftban_writers_run _nft_fragment_render_http_botguard_jump_held; }
_nft_fragment_render_http_botguard_jump_held() {
    local table_ipv4="${BOTGUARD_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${BOTGUARD_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${BOTGUARD_NFT_CHAIN:-http_bot_guard}"

    local family handle table_fam
    for family in ip ip6; do
        table_fam="${family} nftban"
        # Skip if the jump already exists BEFORE ANCHOR_DETECT. A jump left at the pre-v1.236
        # position (after the SYN-rate accept, where it never saw a new connection) is removed
        # and re-inserted, so an upgraded host is corrected the next time BotGuard is applied.
        local _bg_rules _bg_j _bg_a _bg_h
        if ! _bg_rules=$(nft -a list chain ${table_fam} input 2>/dev/null); then
            # UNKNOWN is not "no jump" (nft parser contract): leave the jump as it is.
            echo "ERROR: cannot read ${table_fam} input — BotGuard jump not changed" >&2
            continue
        fi
        _bg_j=$(grep -n "jump ${chain}" < <(printf '%s\n' "$_bg_rules" 2>/dev/null) | head -1 | cut -d: -f1 || true)
        _bg_a=$(grep -n 'NFTBAN_ANCHOR:ANCHOR_DETECT' < <(printf '%s\n' "$_bg_rules" 2>/dev/null) | head -1 | cut -d: -f1 || true)
        if [[ -n "$_bg_j" ]]; then
            if [[ -n "$_bg_a" && "$_bg_j" -lt "$_bg_a" ]]; then
                continue
            fi
            while IFS= read -r _bg_h; do
                [[ -n "$_bg_h" ]] && nft delete rule ${table_fam} input handle "$_bg_h" 2>/dev/null
            done < <(grep "jump ${chain}" < <(printf '%s\n' "$_bg_rules" 2>/dev/null) | grep -oP 'handle \K\d+' || true)
        fi

        # v1.62.1: Primary anchor — NFTBAN_ANCHOR comment marker
        handle=$(nft -a list chain ${table_fam} input 2>/dev/null \
            | grep 'NFTBAN_ANCHOR:ANCHOR_DETECT' \
            | grep -oP 'handle \K\d+' | head -1) || true

        if [[ -n "$handle" ]]; then
            # shellcheck disable=SC1083 # Braces are nft syntax, not shell
            nft insert rule ${table_fam} input position "$handle" \
                tcp dport {80, 443} jump "${chain}" \
                comment "\"HTTP Bot Guard\"" 2>/dev/null || {
                echo "WARNING: Failed to insert botguard jump at ANCHOR_DETECT in ${table_fam}" >&2
                continue
            }
            continue
        fi

        # v1.63.0: Legacy fallback removed — anchor is required
        echo "ERROR: ANCHOR_DETECT not found in ${table_fam} — run: nftban firewall rebuild" >&2
    done

    # Return dummy path for API compatibility (no fragment file written)
    echo "/dev/null"
}

# Render HTTP Bot Guard cleanup fragment (for disable)
nft_fragment_render_http_botguard_cleanup() {
    local table_ipv4="${BOTGUARD_NFT_TABLE_IPV4:-ip nftban}"
    local table_ipv6="${BOTGUARD_NFT_TABLE_IPV6:-ip6 nftban}"
    local chain="${BOTGUARD_NFT_CHAIN:-http_bot_guard}"

    nft_fragment_init || return 1

    local fragment_path="${NFTBAN_FRAGMENT_DIR}/99-http-botguard-cleanup.nft"
    local timestamp
    timestamp=$(date -Iseconds)

    local content
    content=$(cat <<EOF
#!/usr/sbin/nft -f
# NFTBan HTTP Bot Guard - CLEANUP
# Generated: ${timestamp}
# Managed by nftband

# Flush chains (removes all rules but keeps chain for reference safety)
flush chain ${table_ipv4} ${chain}
flush chain ${table_ipv6} ${chain}
EOF
    )

    _nft_fragment_write "$fragment_path" "$content" || {
        echo "ERROR: Failed to write fragment: $fragment_path" >&2
        return 1
    }

    echo "$fragment_path"
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# Enable a module by rendering and applying its fragment
# Usage: nft_fragment_enable_module <module_name>
nft_fragment_enable_module() {
    local module="$1"
    local fragment_path

    # v1.61.0: Clean stale *-jump.nft files from pre-v1.61.0 on first call
    nft_fragment_cleanup_stale_jumps

    case "$module" in
        portscan-classic|portscan_classic)
            fragment_path=$(nft_fragment_render_portscan_classic) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${PORTSCAN_NFT_TABLE_IPV4:-ip nftban}"
            local chain="${PORTSCAN_NFT_CHAIN:-portscan_detection}"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_portscan_classic_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        ddos-sanity|ddos_sanity)
            fragment_path=$(nft_fragment_render_ddos_sanity) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
            local chain="${DDOS_SANITY_CHAIN:-ddos_sanity}"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_ddos_sanity_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        ddos-synproxy|ddos_synproxy|synproxy)
            # SYNPROXY requires raw table rules first
            # v1.60.2 FIX: Clean stale notrack rules BEFORE adding to prevent duplicates
            _nft_cleanup_synproxy_raw
            local raw_path
            raw_path=$(nft_fragment_render_synproxy_raw) || return 1
            nft_fragment_apply "$raw_path" || return 1

            fragment_path=$(nft_fragment_render_synproxy) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
            local chain="${DDOS_SYNPROXY_CHAIN:-ddos_synproxy}"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_synproxy_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        ddos-prefix|ddos_prefix)
            fragment_path=$(nft_fragment_render_ddos_prefix) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
            local chain="${DDOS_PREFIX_CHAIN:-ddos_prefix}"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_ddos_prefix_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        ddos-classic|ddos_classic)
            fragment_path=$(nft_fragment_render_ddos_classic) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
            local chain="${DDOS_NFT_CHAIN:-ddos_protection}"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_ddos_classic_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        ddos-ban|ddos_ban)
            # Create ban sets first
            local set_path
            set_path=$(nft_fragment_render_ddos_ban_set) || return 1
            nft_fragment_apply "$set_path" || return 1

            # Then create enforcement chain
            fragment_path=$(nft_fragment_render_ddos_ban_enforce) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
            local chain="ddos_ban_enforce"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_ddos_ban_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        ddos-penalty|ddos_penalty)
            # Create penalty ladder sets first
            local set_path
            set_path=$(nft_fragment_render_ddos_penalty_sets) || return 1
            nft_fragment_apply "$set_path" || return 1

            # Then create enforcement chain
            fragment_path=$(nft_fragment_render_ddos_penalty_enforce) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Add jump if not present
            local table_ipv4="${DDOS_NFT_TABLE_IPV4:-ip nftban}"
            local chain="${DDOS_PENALTY_CHAIN:-ddos_penalty}"
            if ! nft_fragment_has_jump "$table_ipv4" "$chain"; then
                local jump_path
                jump_path=$(nft_fragment_render_ddos_penalty_jump) || return 1
                nft_fragment_apply "$jump_path" || return 1
            fi
            ;;
        http-botguard|http_botguard|botguard)
            # Create sets first (idempotent — no-op if sets already in schema)
            local set_path
            set_path=$(nft_fragment_render_http_botguard_sets) || return 1
            nft_fragment_apply "$set_path" || return 1

            # Clean up stale meters from previous enable before re-applying rules
            # Meters are stored as sets — must flush referencing rules first
            local bg_table_v4="${BOTGUARD_NFT_TABLE_IPV4:-ip nftban}"
            local bg_table_v6="${BOTGUARD_NFT_TABLE_IPV6:-ip6 nftban}"
            local bg_chain="${BOTGUARD_NFT_CHAIN:-http_bot_guard}"
            # v1.236: only when a live meter is NOT in the bounded v1.228.6 shape the fragment
            # declares. The fragment itself flushes and refills the chain in ONE transaction;
            # this separate flush left the jump pointing at an empty chain until the fragment
            # landed (lab2: a BotGuard-banned source admitted once per reload/rebuild/upgrade).
            local bg_stale=0 bg_m bg_def
            for bg_m in "$bg_table_v4 http_bot_grey_meter" "$bg_table_v4 http_bot_pending_meter" \
                        "$bg_table_v4 http_bot_meter" "$bg_table_v6 http_bot_grey_meter6" \
                        "$bg_table_v6 http_bot_pending_meter6" "$bg_table_v6 http_bot_meter6"; do
                # shellcheck disable=SC2086 # "<family> <table> <set>"
                bg_def=$(nft -t list set $bg_m 2>/dev/null) || continue # absent: the fragment adds it (-t: no elements)
                [[ "$bg_def" == *'comment "v1.228.6 bounded'* ]] || bg_stale=1
            done
            if (( bg_stale )); then
                nftban_nft_write flush chain $bg_table_v4 "$bg_chain" 2>/dev/null || true
                nftban_nft_write delete set $bg_table_v4 http_bot_grey_meter 2>/dev/null || true
                nftban_nft_write delete set $bg_table_v4 http_bot_pending_meter 2>/dev/null || true
                nftban_nft_write delete set $bg_table_v4 http_bot_meter 2>/dev/null || true
                nftban_nft_write flush chain $bg_table_v6 "$bg_chain" 2>/dev/null || true
                nftban_nft_write delete set $bg_table_v6 http_bot_grey_meter6 2>/dev/null || true
                nftban_nft_write delete set $bg_table_v6 http_bot_pending_meter6 2>/dev/null || true
                nftban_nft_write delete set $bg_table_v6 http_bot_meter6 2>/dev/null || true
            fi

            # Then create enforcement chain + rules
            fragment_path=$(nft_fragment_render_http_botguard) || return 1
            nft_fragment_apply "$fragment_path" || return 1

            # Jump: always rendered (v1.236). The renderer is idempotent and moves a jump
            # left at the pre-v1.236 position to before ANCHOR_DETECT.
            local jump_path
            jump_path=$(nft_fragment_render_http_botguard_jump) || return 1
            nft_fragment_apply "$jump_path" || return 1
            ;;
        *)
            echo "ERROR: Unknown module: $module" >&2
            return 1
            ;;
    esac

    return 0
}

# Disable a module by applying its cleanup fragment
# Usage: nft_fragment_disable_module <module_name>
nft_fragment_disable_module() {
    local module="$1"
    local fragment_path
    local chain_name=""

    case "$module" in
        portscan-classic|portscan_classic)
            chain_name="portscan_detection"
            fragment_path=$(nft_fragment_render_portscan_classic_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        ddos-sanity|ddos_sanity)
            chain_name="ddos_sanity"
            fragment_path=$(nft_fragment_render_ddos_sanity_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        ddos-synproxy|ddos_synproxy|synproxy)
            chain_name="ddos_synproxy"
            _nft_cleanup_synproxy_raw
            fragment_path=$(nft_fragment_render_synproxy_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        ddos-prefix|ddos_prefix)
            chain_name="ddos_prefix"
            fragment_path=$(nft_fragment_render_ddos_prefix_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        ddos-classic|ddos_classic)
            chain_name="ddos_protection"
            fragment_path=$(nft_fragment_render_ddos_classic_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        ddos-ban|ddos_ban)
            chain_name="ddos_ban_enforce"
            fragment_path=$(nft_fragment_render_ddos_ban_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        ddos-penalty|ddos_penalty)
            chain_name="ddos_penalty"
            fragment_path=$(nft_fragment_render_ddos_penalty_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        http-botguard|http_botguard|botguard)
            chain_name="http_bot_guard"
            fragment_path=$(nft_fragment_render_http_botguard_cleanup) || return 1
            nft_fragment_apply "$fragment_path" || return 1
            ;;
        *)
            echo "ERROR: Unknown module: $module" >&2
            return 1
            ;;
    esac

    # v1.65.0: Remove jump rule from input chain (H-02 audit fix)
    # Previous behavior: flush chain only → stale jump to empty chain remained
    if [[ -n "$chain_name" ]]; then
        nft_fragment_remove_jump "$chain_name"
        # v1.191 (BUG-BOTGUARD-DISABLE-ORPHAN-CHAIN): the cleanup fragment only
        # FLUSHES the chain; combined with the jump removal above that leaves an
        # empty, jumpless ORPHAN chain that nftban-validate flags (exit 1 → health
        # DOWN) until a manual `nftban firewall rebuild`. Now that the jump is gone
        # (chain no longer referenced), delete the chain in both families so the
        # validator stays PASS with no manual rebuild. Safe: delete fails gracefully
        # (|| true) if the chain is still referenced elsewhere — never worse than before.
        local _del_fam
        for _del_fam in "ip nftban" "ip6 nftban"; do
            if nft list chain ${_del_fam} "$chain_name" >/dev/null 2>&1; then
                nftban_nft_write delete chain ${_del_fam} "$chain_name" 2>/dev/null || true
            fi
        done
    fi

    return 0
}

# List all fragments
nft_fragment_list() {
    if [[ -d "$NFTBAN_FRAGMENT_DIR" ]]; then
        ls -la "${NFTBAN_FRAGMENT_DIR}"/*.nft 2>/dev/null || echo "No fragments found"
    else
        echo "Fragment directory not found: $NFTBAN_FRAGMENT_DIR"
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export NFTBAN_FRAGMENT_DIR
export -f nft_fragment_init
export -f nft_fragment_cleanup_stale_jumps
export -f nft_fragment_apply
export -f nft_fragment_render_portscan_classic
export -f nft_fragment_render_portscan_classic_jump
export -f nft_fragment_render_portscan_classic_cleanup
export -f nft_fragment_render_ddos_sanity
export -f nft_fragment_render_ddos_sanity_jump
export -f nft_fragment_render_ddos_sanity_cleanup
export -f nft_fragment_render_synproxy
export -f nft_fragment_render_synproxy_raw
export -f nft_fragment_render_synproxy_jump
export -f _nft_cleanup_synproxy_raw
export -f nft_fragment_render_synproxy_cleanup
export -f nft_fragment_render_ddos_prefix
export -f nft_fragment_render_ddos_prefix_jump
export -f nft_fragment_render_ddos_prefix_cleanup
export -f nft_fragment_render_ddos_classic
export -f nft_fragment_render_ddos_classic_jump
export -f nft_fragment_render_ddos_classic_cleanup
export -f nft_fragment_render_ddos_ban_set
export -f nft_fragment_render_ddos_ban_enforce
export -f nft_fragment_render_ddos_ban_jump
export -f nft_fragment_render_ddos_ban_cleanup
export -f nft_fragment_render_ddos_penalty_sets
export -f nft_fragment_render_ddos_penalty_enforce
export -f nft_fragment_render_ddos_penalty_jump
export -f nft_fragment_render_ddos_penalty_cleanup
export -f nft_fragment_render_http_botguard_sets
export -f nft_fragment_render_http_botguard
export -f nft_fragment_render_http_botguard_jump
export -f nft_fragment_render_http_botguard_cleanup
export -f nft_fragment_render_ports
export -f nft_fragment_has_jump
export -f nft_fragment_enable_module
export -f nft_fragment_disable_module
export -f nft_fragment_list

# =============================================================================
# STANDALONE EXECUTION (for testing)
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        render-portscan)
            nft_fragment_render_portscan_classic
            ;;
        render-sanity)
            nft_fragment_render_ddos_sanity
            ;;
        render-synproxy)
            nft_fragment_render_synproxy_raw
            nft_fragment_render_synproxy
            ;;
        render-prefix)
            nft_fragment_render_ddos_prefix
            ;;
        render-ddos)
            nft_fragment_render_ddos_classic
            ;;
        render-ban)
            nft_fragment_render_ddos_ban_set
            nft_fragment_render_ddos_ban_enforce
            ;;
        render-penalty)
            nft_fragment_render_ddos_penalty_sets
            nft_fragment_render_ddos_penalty_enforce
            ;;
        render-botguard)
            nft_fragment_render_http_botguard
            ;;
        enable)
            nft_fragment_enable_module "${2:-}"
            ;;
        disable)
            nft_fragment_disable_module "${2:-}"
            ;;
        list)
            nft_fragment_list
            ;;
        *)
            echo "Usage: $0 {render-portscan|render-sanity|render-synproxy|render-prefix|render-ddos|render-ban|render-penalty|render-botguard|enable <module>|disable <module>|list}"
            exit 1
            ;;
    esac
fi
