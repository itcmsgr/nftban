#!/usr/bin/env bash
# =============================================================================
# NFTBan - typed nftables probe authority
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_probe"
# meta:type="library"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-07-29"
# meta:description="v1.228.4 PR-3. Single typed authority for 'does an nftables table exist'. Returns PRESENT, ABSENT or CANNOT_READ and preserves the evidence that distinguishes them: exit code, error class, bounded and redacted stderr, exact argv, address family and calling component. Replaces the binary collapse in which every non-zero nft exit became 'table absent' - a collapse that produced a false firewall-absent verdict on 11/11 measured hosts while systemd still reported Result=success, drove ~900 futile rebuild attempts per host and emitted ~900 destructive 'reset --force' recommendations against intact firewalls. The critical invariant is that ONLY a verified ABSENT may authorise a rebuild; CANNOT_READ must never mutate, never recommend mutation, and must propagate non-zero. Readability is established POSITIVELY by a successful `nft list tables` rather than by parsing error strings, so absence is a positive finding rather than an inference from failure."
# meta:input="family+table name; the nft binary"
# meta:output="probe verdict on stdout; details in NFTBAN_NFT_PROBE_* variables"
# meta:depends="bash,nft"
# meta:inventory.files=""
# meta:inventory.binaries="nft"
# meta:inventory.env_vars="NFTBAN_NFT_BIN,NFTBAN_NFT_PROBE_STDERR_MAX"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="requires AF_NETLINK in the caller's sandbox; read-only"
# =============================================================================

# -----------------------------------------------------------------------------
# VERDICTS
# -----------------------------------------------------------------------------
#   PRESENT      the ruleset was read successfully AND the table exists
#   ABSENT       the ruleset was read successfully AND the table does not exist
#   CANNOT_READ  the read itself failed; existence is UNKNOWN
#
# ⛔ ONLY `ABSENT` MAY AUTHORISE A REBUILD. `CANNOT_READ` is not a weaker
#    `ABSENT` — it is a different fact, and acting on it is how a healthy
#    firewall gets rebuilt (or an operator gets told to reset one).
#
# WHY READABILITY IS ESTABLISHED POSITIVELY
#   `nft list table ip nftban` exits non-zero for BOTH "no such table" and
#   "cannot talk to the kernel". Distinguishing them by parsing stderr text is
#   fragile across nft versions and locales. Instead we first run
#   `nft list tables`, which succeeds whenever netlink is usable regardless of
#   which tables exist. If THAT fails, the answer is CANNOT_READ and we never
#   claim anything about the table. If it succeeds, absence is a positive
#   observation: the name is genuinely not in a list we successfully read.
# -----------------------------------------------------------------------------

# Initialised so `set -u` callers can reference them before the first probe.
NFTBAN_NFT_PROBE_VERDICT=""; NFTBAN_NFT_PROBE_RC=""; NFTBAN_NFT_PROBE_CLASS=""
NFTBAN_NFT_PROBE_STDERR=""; NFTBAN_NFT_PROBE_ARGV=""; NFTBAN_NFT_PROBE_FAMILY=""
NFTBAN_NFT_PROBE_TABLE=""; NFTBAN_NFT_PROBE_COMPONENT=""
# ⛔ THERE IS DELIBERATELY NO NFTBAN_NFT_PROBE_MAY_REBUILD VARIABLE.
# A stored rebuild boolean is dual authority: it can go stale, be overwritten, or
# be consumed without ever checking the verdict it was supposed to mirror. Rebuild
# permission is derived LIVE from VERDICT by nftban_nft_probe_may_rebuild().

# -----------------------------------------------------------------------------
# MONOTONIC COMPONENT LATCH
# -----------------------------------------------------------------------------
# Every probe RESETS NFTBAN_NFT_PROBE_VERDICT on entry. So a sequence like
#     table probe -> CANNOT_READ
#     set   probe -> PRESENT
# leaves VERDICT=PRESENT, and a caller reading VERDICT afterwards would silently
# RECOVER to healthy despite an earlier unreadable probe. That is the same
# lost-evidence class this library exists to remove, reintroduced by ordering.
#
# This latch is set by ANY CANNOT_READ and is never cleared except by an explicit
# nftban_nft_probe_session_reset(). Component-level verdicts MUST consult it
# rather than the last VERDICT, so monotonicity is a property of the LIBRARY and
# not of each caller remembering to be careful.
NFTBAN_NFT_PROBE_SESSION_DEGRADED=0

# v1.239.1 PERF (PERF-NFT-PROBE-WHITESPACE-SUBSTITUTION-17S-PER-MAINTENANCE-RUN): the
# empty-output tests below use the bounded predicate instead of building a
# whitespace-stripped copy of the whole nft listing. Loader pair (lib/shell_predicates.sh
# convention, scripts/ci/check-predicate-loader-authority.sh): soft source of the canonical
# helper + a `declare -F` fallback with the byte-identical body, so every caller of this
# library (CLI, maintenance, sandboxed units, boot-early) resolves it.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }

# True if ANY probe in this session could not read. Never recovers.
nftban_nft_probe_session_degraded() {
    [[ "${NFTBAN_NFT_PROBE_SESSION_DEGRADED:-0}" -ne 0 ]]
}

# Explicit, deliberate reset. Call only when starting a genuinely new session.
nftban_nft_probe_session_reset() {
    NFTBAN_NFT_PROBE_SESSION_DEGRADED=0
}

NFTBAN_NFT_PROBE_PRESENT="PRESENT"
NFTBAN_NFT_PROBE_ABSENT="ABSENT"
NFTBAN_NFT_PROBE_CANNOT_READ="CANNOT_READ"

# Bounded stderr capture. nft error output can contain rule and set content —
# addresses, ports, set members — so it is capped and redacted before it is ever
# logged or surfaced. The machine-readable signal is the CLASS, not the text.
: "${NFTBAN_NFT_PROBE_STDERR_MAX:=512}"
# v1.238 (owner GO 2026-11-23): the functions below are exported (export -f, end of file), so a
# child nftban started by the rebuild inherits them. Their constants must travel with them:
# unexported, the child failed under set -u ("environment: line N: NFTBAN_NFT_PROBE_PRESENT:
# unbound variable") — lab4: PortScan reload on 1.237.0, BotGuard re-apply inside the rebuild.
export NFTBAN_NFT_PROBE_PRESENT NFTBAN_NFT_PROBE_ABSENT NFTBAN_NFT_PROBE_CANNOT_READ NFTBAN_NFT_PROBE_STDERR_MAX

# -----------------------------------------------------------------------------
# nftban_nft_probe_error_class <stderr-text> <rc>
#
# Maps raw nft failure output to a stable, machine-readable class. The class is
# what may influence control flow; the text is human context only.
# -----------------------------------------------------------------------------
nftban_nft_probe_error_class() {
    local _err="$1" _rc="${2:-0}"
    case "$_err" in
        *"Address family not supported"*|*"EAFNOSUPPORT"*)
            printf 'NETLINK_FAMILY_BLOCKED' ;;          # sandbox: AF_NETLINK missing
        *"Operation not permitted"*|*"must be root"*|*"EPERM"*)
            printf 'PERMISSION_DENIED' ;;
        *"No such file or directory"*|*"ENOENT"*)
            printf 'NOT_FOUND' ;;
        *"Device or resource busy"*|*"EBUSY"*|*"No buffer space"*|*"ENOBUFS"*)
            printf 'KERNEL_BUSY' ;;
        *"command not found"*|*"not found"*)
            printf 'NFT_BINARY_MISSING' ;;
        "")
            if [[ "$_rc" -eq 0 ]]; then printf 'NONE'; else printf 'UNKNOWN_NO_STDERR'; fi ;;
        *)
            printf 'UNCLASSIFIED' ;;
    esac
}

# -----------------------------------------------------------------------------
# nftban_nft_probe_redact <text>
#
# Bound and redact captured stderr before it can be logged. IPv4/IPv6 literals
# are masked because nft error output may echo rule or set content, and this
# repository has already executed one privacy history rewrite.
# -----------------------------------------------------------------------------
# IPv6 boundary class note: ']' is deliberately NOT included. In a POSIX bracket
# expression '\]' is not an escape — it closes the set and leaves a stray ']',
# which silently disabled this whole substitution. It failed OPEN (no redaction
# at all), which is the dangerous direction for a privacy control.
#
# The {0,4} quantifier (not {1,4}) is required so the compressed '::' form
# matches, e.g. 2001:db8::1. The leading/trailing boundary classes are what keep
# 'src/mnl.c:61' and 'file.sh:148' intact — there the candidate is preceded by
# '.', which is not a boundary character.
nftban_nft_probe_redact() {
    local _t="$1"
    _t=$(printf '%s' "$_t" \
        | sed -E 's/[0-9]{1,3}(\.[0-9]{1,3}){3}(\/[0-9]{1,2})?/<ip4>/g' \
        | sed -E 's/(^|[[:space:]([])([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}(\/[0-9]{1,3})?([[:space:],)]|$)/\1<ip6>\4/g' \
        | tr '\n' ' ')
    if [[ ${#_t} -gt $NFTBAN_NFT_PROBE_STDERR_MAX ]]; then
        printf '%s…[truncated %s bytes]' "${_t:0:$NFTBAN_NFT_PROBE_STDERR_MAX}" "${#_t}"
    else
        printf '%s' "$_t"
    fi
}

# -----------------------------------------------------------------------------
# _probe_fail_closed <class> <detail>
#
# Every failure path routes through here so no path can accidentally leave a
# verdict of ABSENT or a MAY_REBUILD of YES.
# -----------------------------------------------------------------------------
# v1.238.1 F1 (owner 2026-11-25): where the probe's capture files live. nftband runs these probes
# (BotGuard kernel-layer apply at start) with PrivateTmp=true under SELinux nftband_t, which may not
# create files in /tmp (tmp_t): on EL9/EL10 Enforcing the mktemp was denied, the probe failed closed
# and BotGuard was not applied after a reboot. The captures now go to NFTBan's root-only runtime
# directory /run/nftban-writers (fhs-spec: root-written, 2710 root:nftban since v1.240; SELinux nftban_var_run_t, which nftband_t
# manages; in the unit's ReadWritePaths). NFTBAN_PROBE_TMPDIR overrides (tests). A caller that cannot
# write there (a non-root CLI) keeps the previous ${TMPDIR:-/tmp}, so nothing regresses for it.
# v1.238.2: the probes, nft_fragment_observe_* and the DDoS Suricata block-rule listing no longer
# use capture FILES at all (_nftban_capture3): nft run by nftban-boot-content.service executes in
# iptables_t, which may not write files in this directory. The remaining user is the PortScan
# journal batch, written by the daemon (nftband_t) only.
# Fallback visibility: ROOT falling back to TMPDIR means the writers dir is missing or unusable on a
# package host — the exact condition that produced the EL Enforcing denial — so it is said on stderr
# (the daemon's journal) with the directory chosen.
_nftban_probe_capture_dir() {
    if [[ -n "${NFTBAN_PROBE_TMPDIR:-}" ]]; then
        printf '%s' "$NFTBAN_PROBE_TMPDIR"
        return 0
    fi
    local _d="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}"
    if [[ -d "$_d" && ! -L "$_d" && -w "$_d" ]]; then
        printf '%s' "$_d"
    else
        if [[ "$(id -u 2>/dev/null)" == 0 ]]; then
            printf 'nftban: WARN capture dir fallback: %s unusable, using %s\n' "$_d" "${TMPDIR:-/tmp}" >&2
        fi
        printf '%s' "${TMPDIR:-/tmp}"
    fi
}

# -----------------------------------------------------------------------------
# _nftban_capture3 <outvar> <errvar> <rcvar> <command> [args...]
#
# v1.238.2 (owner 2026-11-26): run <command> and capture its stdout, stderr and exit status
# SEPARATELY, WITHOUT any file. v1.238.1 moved the probe's capture FILES from /tmp to
# /run/nftban-writers (nftban_var_run_t). nftband runs nft in its own domain and could write
# there, but nftban-boot-content.service runs nft in iptables_t, which may not write
# nftban_var_run_t files: SELinux replaced the inherited capture fds, nft's listing was lost,
# the probe read "EMPTY_OUTPUT_NO_ABSENCE_PROOF" and the durable bans/whitelist were not loaded
# at early boot on EL9/EL10 Enforcing. Pipes are inherited by every caller's domain the same way
# a command substitution's pipe is, so no directory, label or cleanup is involved.
#
# NOT the fd-swap idiom `_err=$( { _out=$(cmd 2>&1 1>&3); } 3>&1 )`, which assigns _out in a
# SUBSHELL (both captures empty — see nftban_nft_probe_table). Here the three values travel
# NUL-separated through ONE process substitution and are read by `read` in THIS shell:
#   stream = <stderr bytes> NUL <stdout> NUL <rc> NUL
# stderr is written while the command runs (fd 3 = the substitution's stdout); stdout and rc
# follow only after it exited, so the order is fixed. nft output contains no NUL bytes.
# Trailing newlines are stripped from both captures, as `$(cat file)` did before.
# Returns 0 with the three variables set; returns 1 (variables untouched) when the capture
# itself failed (no numeric rc read back) — callers treat that as CANNOT_READ, never ABSENT.
# -----------------------------------------------------------------------------
_nftban_capture3() {
    local __c3_ov="$1" __c3_ev="$2" __c3_rv="$3"
    shift 3
    local __c3_out="" __c3_err="" __c3_rc=""
    {
        IFS= read -r -d '' __c3_err || true
        IFS= read -r -d '' __c3_out || true
        IFS= read -r -d '' __c3_rc || true
    } < <(
        {
            __c3_so=""
            __c3_sr=0
            __c3_so=$("$@" 2>&3) || __c3_sr=$?
            printf '\0%s\0%s\0' "$__c3_so" "$__c3_sr"
        } 3>&1
    )
    [[ "$__c3_rc" =~ ^[0-9]+$ ]] || return 1
    while [[ "$__c3_err" == *$'\n' ]]; do __c3_err="${__c3_err%$'\n'}"; done
    printf -v "$__c3_ov" '%s' "$__c3_out"
    printf -v "$__c3_ev" '%s' "$__c3_err"
    printf -v "$__c3_rv" '%s' "$__c3_rc"
    return 0
}

_probe_fail_closed() {
    NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_CANNOT_READ"
    NFTBAN_NFT_PROBE_SESSION_DEGRADED=1
    NFTBAN_NFT_PROBE_CLASS="$1"
    NFTBAN_NFT_PROBE_RC="${NFTBAN_NFT_PROBE_RC:-1}"
    [[ -z "${NFTBAN_NFT_PROBE_RC}" ]] && NFTBAN_NFT_PROBE_RC=1
    NFTBAN_NFT_PROBE_STDERR=$(nftban_nft_probe_redact "$2")
}

# -----------------------------------------------------------------------------
# nftban_nft_probe_table <family> <table> [component]
#
# Sets NFTBAN_NFT_PROBE_VERDICT to PRESENT | ABSENT | CANNOT_READ.
# Returns 0 when a determination was made (PRESENT or ABSENT),
#         1 when it could not be made (CANNOT_READ).
#
# ⛔ DELIBERATELY WRITES NOTHING TO STDOUT.
#    An earlier revision echoed the verdict as well. That invites
#        verdict=$(nftban_nft_probe_table ip nftban)
#    which runs the probe in a SUBSHELL: the caller receives the verdict string
#    but EVERY diagnostic variable — rc, error class, stderr, argv, family,
#    component — is silently discarded when the subshell exits. A caller would
#    then log "CANNOT_READ" with no evidence attached, which is the exact
#    lost-evidence failure this PR exists to remove.
#    The verdict is read from $NFTBAN_NFT_PROBE_VERDICT, so that misuse is
#    unrepresentable rather than merely discouraged.
#
# The non-zero return on CANNOT_READ is deliberate: a caller that ignores the
# verdict string still cannot silently treat an unreadable firewall as a
# successful observation.
#
# Sets, for the caller to log or propagate:
#   NFTBAN_NFT_PROBE_VERDICT · NFTBAN_NFT_PROBE_RC · NFTBAN_NFT_PROBE_CLASS
#   NFTBAN_NFT_PROBE_STDERR (bounded+redacted) · NFTBAN_NFT_PROBE_ARGV
#   NFTBAN_NFT_PROBE_FAMILY · NFTBAN_NFT_PROBE_TABLE · NFTBAN_NFT_PROBE_COMPONENT
# -----------------------------------------------------------------------------
nftban_nft_probe_table() {
    local _family="$1" _table="$2" _component="${3:-${NFTBAN_COMPONENT:-unknown}}"
    # Reset every field first: a stale value from a previous probe must never be
    # read as evidence for this one.
    NFTBAN_NFT_PROBE_VERDICT=""; NFTBAN_NFT_PROBE_RC=""; NFTBAN_NFT_PROBE_CLASS=""
    NFTBAN_NFT_PROBE_STDERR=""
    local _nft="${NFTBAN_NFT_BIN:-nft}"
    local _out _err _rc=0

    NFTBAN_NFT_PROBE_FAMILY="$_family"
    NFTBAN_NFT_PROBE_TABLE="$_table"
    NFTBAN_NFT_PROBE_COMPONENT="$_component"
    # argv is recorded EXPLICITLY, one array element per argument. The historical
    # call sites expanded a two-word "ip nftban" variable unquoted under
    # IFS=$'\n\t', which does NOT split, so nft received ONE fused argument
    # instead of two. Passing the family and table separately makes that class of
    # defect unrepresentable here.
    NFTBAN_NFT_PROBE_ARGV="$_nft list tables"

    # STEP 1 — establish READABILITY positively. `nft list tables` succeeds
    # whenever netlink is usable, independently of which tables exist.
    #
    # Captured WITHOUT files (v1.238.2, _nftban_capture3): stdout, stderr and rc separately,
    # NOT the fd-swap idiom (subshell assignment left both captures empty, and an empty table
    # list made a PRESENT table read as ABSENT). A capture failure is CANNOT_READ — NEVER ABSENT.
    _nftban_capture3 _out _err _rc "$_nft" list tables \
        || { _probe_fail_closed "PROBE_CAPTURE_FAILED" "stdout/stderr/rc capture failed"; return 1; }
    if [[ $_rc -ne 0 ]]; then
        NFTBAN_NFT_PROBE_RC="$_rc"
        NFTBAN_NFT_PROBE_CLASS=$(nftban_nft_probe_error_class "$_err" "$_rc")
        NFTBAN_NFT_PROBE_STDERR=$(nftban_nft_probe_redact "$_err")
        NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_CANNOT_READ"
        NFTBAN_NFT_PROBE_SESSION_DEGRADED=1
        return 1
    fi

    # STEP 2 — FAIL-CLOSED. rc=0 alone does not license a conclusion.
    #
    # `rc=0 with EMPTY output` is NOT absence. It cannot be distinguished from a
    # broken read that exited zero, and treating it as ABSENT would authorise a
    # rebuild on no evidence. Cost of this choice, stated plainly: a host with
    # genuinely zero nft tables yields CANNOT_READ and will not auto-rebuild —
    # which is correct, because zero tables on an installed system is an
    # operator-visible anomaly, not something to silently rebuild through.
    if ! nftban_has_non_whitespace "$_out"; then
        _probe_fail_closed "EMPTY_OUTPUT_NO_ABSENCE_PROOF" \
            "nft exited 0 but listed no tables — absence is unproven"
        return 1
    fi
    # The output must look like a table listing at all. Unparseable output that
    # happens to exit 0 is parser uncertainty, not a finding.
    #
    # v1.233.1 — every match below is in-shell. `printf | grep -q` under the
    # caller's pipefail failed whenever grep quit before the writer finished (a
    # listing larger than a pipe buffer): SIGPIPE/EPIPE turned a valid listing
    # into MALFORMED_OUTPUT here and a listed table/set into ABSENT below.
    # Equivalence with the line-oriented grep: the subject is framed by
    # newlines, `^`/`$` become a newline, and whitespace/any-char are
    # restricted to one line (grep never lets them match a newline).
    local _nl=$'\n' _ws=$' \t\r\v\f' _re
    _re="${_nl}table[${_ws}]+[a-z0-9]+[${_ws}]+"
    if ! [[ "${_nl}${_out}${_nl}" =~ $_re ]]; then
        _probe_fail_closed "MALFORMED_OUTPUT" \
            "nft exited 0 but output is not a recognisable table listing"
        return 1
    fi

    NFTBAN_NFT_PROBE_RC=0
    NFTBAN_NFT_PROBE_CLASS="NONE"
    NFTBAN_NFT_PROBE_STDERR=""
    _re="${_nl}table[${_ws}]+${_family}[${_ws}]+${_table}([${_ws}]|${_nl})"
    if [[ "${_nl}${_out}${_nl}" =~ $_re ]]; then
        NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_PRESENT"
    else
        NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_ABSENT"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# nftban_nft_probe_set <family> <table> <set> [component]
#
# Same typed contract as nftban_nft_probe_table, for set existence. Readability is
# again established POSITIVELY — `nft list sets <family>` succeeds whenever netlink
# is usable — so a set's absence is an observation from a list we actually read,
# never an inference from a failed command.
#
# Sets NFTBAN_NFT_PROBE_VERDICT. Returns 0 for PRESENT/ABSENT, 1 for CANNOT_READ.
# -----------------------------------------------------------------------------
nftban_nft_probe_set() {
    local _family="$1" _table="$2" _set="$3" _component="${4:-${NFTBAN_COMPONENT:-unknown}}"
    NFTBAN_NFT_PROBE_VERDICT=""; NFTBAN_NFT_PROBE_RC=""; NFTBAN_NFT_PROBE_CLASS=""
    NFTBAN_NFT_PROBE_STDERR=""
    local _nft="${NFTBAN_NFT_BIN:-nft}" _out _err _rc=0

    NFTBAN_NFT_PROBE_FAMILY="$_family"
    NFTBAN_NFT_PROBE_TABLE="$_table/$_set"
    NFTBAN_NFT_PROBE_COMPONENT="$_component"
    NFTBAN_NFT_PROBE_ARGV="$_nft -t list sets $_family"

    # Captured WITHOUT files (v1.238.2): see nftban_nft_probe_table and _nftban_capture3.
    # v1.240 (PERF-NFT-PROBE-SET-FULL-LIST-SETS-WHERE-TERSE-SUFFICES): -t (terse)
    # leaves out set ELEMENTS only. Existence is read from the `table` and `set`
    # header lines, which -t prints unchanged, so the verdict is the same while the
    # capture no longer carries every element of every set in the family.
    _nftban_capture3 _out _err _rc "$_nft" -t list sets "$_family" \
        || { _probe_fail_closed "PROBE_CAPTURE_FAILED" "stdout/stderr/rc capture failed"; return 1; }

    if [[ $_rc -ne 0 ]]; then
        NFTBAN_NFT_PROBE_RC="$_rc"
        NFTBAN_NFT_PROBE_CLASS=$(nftban_nft_probe_error_class "$_err" "$_rc")
        NFTBAN_NFT_PROBE_STDERR=$(nftban_nft_probe_redact "$_err")
        NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_CANNOT_READ"
        NFTBAN_NFT_PROBE_SESSION_DEGRADED=1
        return 1
    fi
    if ! nftban_has_non_whitespace "$_out"; then
        _probe_fail_closed "EMPTY_OUTPUT_NO_ABSENCE_PROOF" \
            "nft exited 0 but listed no sets — absence is unproven"
        return 1
    fi
    # v1.233.1 — the output must look like a set listing at all (the same
    # MALFORMED_OUTPUT rule nftban_nft_probe_table applies). Garbage that exits 0
    # contains no set header, and was read as ABSENT: the DDoS transaction's
    # T1 model (UNMEASURED arm, malformed answer on the last query) turned it
    # into a CONVERGED disable. A listing of family <f> always names its tables,
    # so a missing table header is parser uncertainty, not a finding.
    # In-shell match (no pipe into grep -q: pipefail EPIPE rule).
    local _hdr_re=$'\n''table[[:space:]]+'"${_family}"'[[:space:]]'
    if ! [[ $'\n'"$_out" =~ $_hdr_re ]]; then
        _probe_fail_closed "MALFORMED_OUTPUT" \
            "nft exited 0 but output is not a recognisable set listing"
        return 1
    fi

    NFTBAN_NFT_PROBE_RC=0
    NFTBAN_NFT_PROBE_CLASS="NONE"
    NFTBAN_NFT_PROBE_STDERR=""
    # In-shell, framed and line-restricted exactly as in nftban_nft_probe_table.
    local _nl=$'\n' _ws=$' \t\r\v\f' _re_set _re_tab
    _re_set="${_nl}[${_ws}]*set[${_ws}]+${_set}[${_ws}]*[{]"
    _re_tab="table[${_ws}]+${_family}[${_ws}]+${_table}[^${_nl}]*${_set}"
    if [[ "${_nl}${_out}${_nl}" =~ $_re_set ]] \
       || [[ "${_nl}${_out}${_nl}" =~ $_re_tab ]]; then
        NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_PRESENT"
    else
        NFTBAN_NFT_PROBE_VERDICT="$NFTBAN_NFT_PROBE_ABSENT"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# nftban_nft_probe_diagnostic
#
# One bounded, redact-safe line describing the last probe. Intended for logs and
# operator output. Deliberately contains NO remediation advice: recommending a
# reset or rebuild from an unknown cause is what produced ~900 destructive
# `reset --force` recommendations per host against intact firewalls.
# -----------------------------------------------------------------------------
nftban_nft_probe_diagnostic() {
    printf 'nft probe %s: family=%s table=%s component=%s rc=%s class=%s argv=[%s] stderr=[%s]' \
        "${NFTBAN_NFT_PROBE_VERDICT:-UNSET}" "${NFTBAN_NFT_PROBE_FAMILY:-?}" \
        "${NFTBAN_NFT_PROBE_TABLE:-?}" "${NFTBAN_NFT_PROBE_COMPONENT:-?}" \
        "${NFTBAN_NFT_PROBE_RC:-?}" "${NFTBAN_NFT_PROBE_CLASS:-?}" \
        "${NFTBAN_NFT_PROBE_ARGV:-?}" "${NFTBAN_NFT_PROBE_STDERR:-}"
}

# -----------------------------------------------------------------------------
# nftban_nft_probe_may_rebuild
#
# The ONLY rebuild authority. Derived LIVE from VERDICT — there is no stored
# boolean to go stale.
#
# MEANING: "the probe verdict PERMITS CONSIDERING a rebuild."
# It does NOT mean "rebuild is authorised". Other policy constraints (snapshot
# availability, SSH lockout guard, prevalidation) still apply and are evaluated
# by the caller AFTER this predicate passes.
#
# ⛔ This is the invariant the whole PR exists to establish. A rebuild must never
#    be inferred from a generic command failure.
# -----------------------------------------------------------------------------
nftban_nft_probe_may_rebuild() {
    [[ "${NFTBAN_NFT_PROBE_VERDICT:-}" == "$NFTBAN_NFT_PROBE_ABSENT" ]]
}

# -----------------------------------------------------------------------------
# nftban_nft_generation_read <family> <table>
#
# v1.236.1: the ONE reader of the generation marker (the table comment the atomic
# load writes, internal/ruleset/modules.go). nftables 1.0.2 (Ubuntu 22.04) and 1.0.6
# (Debian 12) store a table comment but omit it from `nft -j` JSON (measured
# 2026-11-09); newer versions include it. So JSON first, and the text listing ONLY
# when the JSON was read, holds exactly this one table and has no comment field.
# Nothing is inferred: a failed read, malformed output, more or fewer than one
# matching table, a text header that is not exactly "table <family> <table> {", or
# more than one table-level comment is CANNOT_READ. A readable table without a
# comment reads as "" — never as the expected generation.
#
# Sets NFTBAN_NFT_GEN_VALUE (the comment; "" when the table has none) and
# NFTBAN_NFT_GEN_SOURCE (json | text). Returns 0 when the table was read, 1 when it
# could not be read. The caller compares the value with the generation it expects.
# -----------------------------------------------------------------------------
# shellcheck disable=SC2034  # NFTBAN_NFT_GEN_VALUE/SOURCE are the output, read by callers in other files
nftban_nft_generation_read() {
    local _fam="$1" _tbl="$2" _nft="${NFTBAN_NFT_BIN:-nft}" _json _text _n _has _line _first=1 _ncom=0 _val=""
    NFTBAN_NFT_GEN_VALUE=""; NFTBAN_NFT_GEN_SOURCE=""
    # v1.241 (BUG-EL9-REBUILD-RECOVERY-UNIT-FAILS-GENERATION-READBACK-UNREADABLE): the listing is
    # fed to jq through a pipe, never a here-string. bash writes a here-string larger than the
    # pipe buffer (64 KiB) to a temporary file in /tmp; from a unit the CLI runs in nftband_t,
    # which may not create files in /tmp (EL9: `denied { create } comm="bash" tcontext=tmp_t`),
    # so the read failed on every table bigger than 64 KiB of JSON and a successful load was
    # reported as outcome UNKNOWN. A pipe needs no file.
    _json="$("$_nft" -j list table "$_fam" "$_tbl" 2>/dev/null)" || return 1
    _n="$(printf '%s\n' "$_json" | jq -r --arg f "$_fam" --arg t "$_tbl" \
        '[.nftables[]? | .table? | select(.) | select(.family == $f and .name == $t)] | length' 2>/dev/null)" || return 1
    [[ "$_n" == 1 ]] || return 1
    _has="$(printf '%s\n' "$_json" | jq -r --arg f "$_fam" --arg t "$_tbl" \
        '.nftables[] | .table? | select(.) | select(.family == $f and .name == $t)
         | if has("comment") then (if (.comment | type) == "string" then "yes" else "bad" end) else "no" end' 2>/dev/null)" || return 1
    case "$_has" in
        yes)
            NFTBAN_NFT_GEN_VALUE="$(printf '%s\n' "$_json" | jq -r --arg f "$_fam" --arg t "$_tbl" \
                '.nftables[] | .table? | select(.) | select(.family == $f and .name == $t) | .comment' 2>/dev/null)" || return 1
            NFTBAN_NFT_GEN_SOURCE=json; return 0 ;;
        no) ;;
        *) return 1 ;;
    esac
    # The table-level attributes are the one-tab lines right after the header ("flags …",
    # "comment …"); set and chain comments are nested deeper and are never read here.
    local _re_comment=$'^\tcomment "([^"]*)"$' _re_flags=$'^\tflags [a-z,]+$'
    _text="$("$_nft" list table "$_fam" "$_tbl" 2>/dev/null)" || return 1
    while IFS= read -r _line; do
        if (( _first )); then
            [[ "$_line" == "table $_fam $_tbl {" ]] || return 1
            _first=0; continue
        fi
        if [[ "$_line" =~ $_re_comment ]]; then
            _ncom=$((_ncom + 1)); _val="${BASH_REMATCH[1]}"; continue
        fi
        [[ "$_line" =~ $_re_flags ]] && continue
        break
    # Same reason as above: a pipe, not a here-string (the text listing is also > 64 KiB). The loop
    # stops after the table attributes; the writer's EPIPE on the rest is discarded.
    done < <(printf '%s\n' "$_text" 2>/dev/null)
    (( _first == 0 && _ncom <= 1 )) || return 1
    NFTBAN_NFT_GEN_VALUE="$_val"; NFTBAN_NFT_GEN_SOURCE=text
    return 0
}

export -f nftban_nft_probe_session_degraded nftban_nft_probe_session_reset _nftban_probe_capture_dir _nftban_capture3 \
          nftban_nft_probe_table nftban_nft_probe_set nftban_nft_probe_error_class \
          nftban_nft_probe_redact nftban_nft_probe_diagnostic \
          nftban_nft_probe_may_rebuild nftban_nft_generation_read 2>/dev/null || true
