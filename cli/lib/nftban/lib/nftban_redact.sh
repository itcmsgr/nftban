#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan - Shared redaction authority (SEC-P1-2 P2a)
# =============================================================================
# meta:name="nftban_redact"
# meta:type="library"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-07-07"
# meta:description="Single source-of-truth redactor for secret material in any operator-facing output (support bundles, comms/delivery logs, forensics, future webhook/RBLMON evidence). Declarative pattern registry covers *_PASS/*_PASSWORD/*_SECRET/*_TOKEN/*_API_KEY/*_AUTH/*_LICENSE_KEY/*_SASL_PASS assignments, Bearer tokens, URL credentials (scheme://user:pass@host), netrc password material, SMTP Auth User, and the Recipient: local-part. The sensitive key-suffix must be the whole key or a _-delimited segment so benign keys (KAFKA_PARTITION_KEY, bypass=, surpass=) survive; forensic identifiers (attacker IPs, usernames) are never redacted. APIs: nftban_redact_string / nftban_redact_stream / nftban_redact_file / nftban_redact_ensure / nftban_redact_key_is_credential. v1.241 P1: fails CLOSED (rc 3 + marker, never raw input), MAXMIND_KEY, JSON-quoted keys, complete quoted values, byte-wise matching, no export -f. Coverage may only GROW — never weaken a call site when migrating to this lib."
# meta:inventory.files=""
# meta:inventory.binaries="sed,mktemp,mv,cat"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/nft_writers.sh" || true

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_REDACT_LOADED:-}" ]] && return 0
readonly _NFTBAN_REDACT_LOADED=1

# -----------------------------------------------------------------------------
# v1.241 P1 (BUG-PRIVACY-REDACTOR-FAIL-OPEN-CAT-PASSTHROUGH): FAIL CLOSED.
# Up to v1.240 nftban_redact_stream ran `sed … || cat`: a sed that failed after
# loading passed the RAW input through with rc 0, and every caller reported
# success. Now:
#   * the stream is redacted into a private temp file and emitted only when sed
#     exits 0, so a mid-stream failure can never emit a redacted prefix followed
#     by a raw tail;
#   * on any failure (registry not loaded, mktemp, sed) the output is ONLY the
#     marker below, the cause goes to stderr, and the return code is 3.
# Callers propagate rc 3 or record it; none may fall back to raw content.
# Markers start a line so a census can grep them:
#   [REDACTION-UNAVAILABLE: do not share]                lib missing (callers)
#   [REDACTION-FAILED: content withheld - do not share]  execution failure (here)
# -----------------------------------------------------------------------------
readonly NFTBAN_REDACT_MARKER_FAILED='[REDACTION-FAILED: content withheld - do not share]'
# shellcheck disable=SC2034  # the shared marker literal for callers (support/debug/firewall/update/connector)
readonly NFTBAN_REDACT_MARKER_UNAVAILABLE='[REDACTION-UNAVAILABLE: do not share]'

# THE credential key class: the ONE list. The KEY=VALUE sed programs below are
# built from it, and the config CLI classifier (core/nftban_config_schema.sh)
# reads it through nftban_redact_key_is_credential / this string, so there is no
# second pattern registry. MAXMIND_KEY is an explicit segment (bare KEY stays
# excluded: KAFKA_PARTITION_KEY is not a credential). WEBHOOK_URL and WEBHOOK_HEADERS
# (v1.241): chat and alert services put the secret in the URL path or in a header, so the
# whole value is a credential.
readonly NFTBAN_REDACT_KEY_CLASS='PASSWORD|PASS|SECRET|TOKEN|API_?KEY|APIKEY|AUTH|LICENSE_KEY|MAXMIND_KEY|SASL_PASSWORD|SASL_PASS|WEBHOOK_URL|WEBHOOK_HEADERS'

# -----------------------------------------------------------------------------
# PATTERN REGISTRY — one authoritative set. Each entry is a GNU-sed -E program.
# The `I` (case-insensitive) flag is used where key names vary in case.
# Design rules:
#   * KEY=VALUE / KEY: VALUE — the sensitive word must be the WHOLE key or a
#     `_`-delimited segment of it (prefix, if any, ends in `_`) AND start at a
#     token boundary (^|[^A-Za-z0-9_]). So `bypass=`/`surpass=` (…ends in "pass"
#     but not a `_`-segment) and `KAFKA_PARTITION_KEY=` (bare KEY excluded; only
#     API_KEY/APIKEY/LICENSE_KEY/MAXMIND_KEY qualify) do NOT match, while
#     `SMTP_PASS=` does. The key may be followed by a `"` (JSON: "api_key":"v").
#   * Value rules, in order (v1.241 P1): a COMPLETE double-quoted value (escapes
#     honoured) -> "[REDACTED]"; a complete single-quoted value -> '[REDACTED]';
#     a config line `KEY=unquoted,value` -> consumed to whitespace (commas
#     included); otherwise the inline form stops at space, comma or quote (log
#     prose such as `token=x,keep=1`). The opening quote is preserved.
#   * Matching is byte-wise (LC_ALL=C in nftban_redact_stream), so an invalid
#     UTF-8 byte inside a value no longer stops the match.
#   * Every rule maps [REDACTED] to itself (idempotent).
#   * Residual: a secret value that spans lines is out of reach of a line-based
#     redactor.
#   * URL creds redact the password only, keeping scheme://user@host readable.
#   * Recipient redaction is context-anchored to a "Recipient:" label (won't
#     touch arbitrary operational emails elsewhere).
# -----------------------------------------------------------------------------
_nftban_redact_k='(^|[^A-Za-z0-9_])([A-Za-z0-9_]*_)?('"$NFTBAN_REDACT_KEY_CLASS"')("?[[:space:]]*[=:][[:space:]]*)'
# shellcheck disable=SC2016  # single-quoted sed programs are intentional
readonly -a NFTBAN_REDACT_PATTERNS=(
    # sensitive KEY = "complete double-quoted value" (escapes honoured)
    's/'"$_nftban_redact_k"'"([^"\\]|\\.)*"/\1\2\3\4"[REDACTED]"/Ig'
    # sensitive KEY = 'complete single-quoted value'
    's/'"$_nftban_redact_k""'"'[^'"'"']*'"'"'/\1\2\3\4'"'"'[REDACTED]'"'"'/Ig'
    # config line: [export] KEY=unquoted value -> consume to whitespace (commas included)
    's/^([[:space:]]*(export[[:space:]]+)?)([A-Za-z0-9_]*_)?('"$NFTBAN_REDACT_KEY_CLASS"')([[:space:]]*=[[:space:]]*)[^"'"'"'[:space:]][^[:space:]]*/\1\3\4\5[REDACTED]/Ig'
    # inline / unterminated: KEY = value up to space, comma or quote (log prose)
    's/'"$_nftban_redact_k"'(["'"'"']?)[^"'"'"'[:space:],]*/\1\2\3\4\5[REDACTED]/Ig'
    # Bearer <token>
    's/(Bearer[[:space:]]+)[A-Za-z0-9._~+/=-]+/\1[REDACTED]/Ig'
    # URL credentials: scheme://user:PASS@host  ->  scheme://user:[REDACTED]@host
    's|(://[^/:@[:space:]]+:)[^/@[:space:]]+@|\1[REDACTED]@|g'
    # netrc/keyword: "password <x>" — the netrc secret. (SEC-P1-2 P2b-1: the netrc
    # "login <x>" pattern is intentionally NOT included — in free-text journals "login"
    # is followed by a USERNAME [forensic evidence, must survive] or filler text, so
    # redacting it would destroy identifiers. netrc passwords remain covered here.)
    's/(\bpassword[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig'
    # A command line in a journal (sudo, audit): the value after an option that takes a secret, or
    # after set-key, up to the end of the line (a password can hold spaces; quotes are not logged).
    # In a line of JSON only up to the end of that string. "-" and the OPTION-file forms are
    # no secret.
    '/^[[:space:]]*["{[]/!s/((--(pass|secret|token|webhook-url)|\bset-key)[[:space:]]+)([^-[:space:]]|-[^[:space:]]).*/\1[REDACTED]/I'
    's/((--(pass|secret|token|webhook-url)|\bset-key)[[:space:]]+)([^-"\[:space:]]|-[^"\[:space:]])([^"\]|\\.)*/\1[REDACTED]/Ig'
    # SMTP "Auth User: <x>"
    's/(Auth User:[[:space:]]*)[^[:space:]]+/\1[REDACTED]/Ig'
    # Recipient: local@domain  ->  [redacted]@domain (context-anchored)
    's/(Recipient:[[:space:]]*)[^@[:space:]]+@([^[:space:]]+)/\1[redacted]@\2/g'
)
unset _nftban_redact_k

# Precompute the sed -e argument list once.
_NFTBAN_REDACT_SED_ARGS=()
for _p in "${NFTBAN_REDACT_PATTERNS[@]}"; do _NFTBAN_REDACT_SED_ARGS+=(-e "$_p"); done
unset _p

# _nftban_redact_fail <cause> — drain stdin, emit the marker, report the cause. rc 3.
_nftban_redact_fail() {
    cat >/dev/null 2>&1 || true
    printf '%s\n' "$NFTBAN_REDACT_MARKER_FAILED"
    printf '[SECURITY][ERROR] redaction failed: %s\n' "${1:-unknown}" >&2
    return 3
}

# nftban_redact_stream — stdin -> stdout, fully redacted. Idempotent.
# rc 0 = redacted output emitted; rc 3 = redaction failed, ONLY the marker was
# emitted (nothing of the input). The pattern-array check is repeated here so an
# inherited copy of this function (no array in the child) also fails closed.
nftban_redact_stream() {
    if [[ -z "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]]; then
        _nftban_redact_fail "pattern registry not loaded"; return 3
    fi
    # v1.242 UPDATE-01: a missing helper was reported as a temp-file problem.
    if ! declare -F nftban_mktemp >/dev/null 2>&1; then
        _nftban_redact_fail "helper nftban_mktemp is not loaded (lib/nft_writers.sh)"; return 3
    fi
    local tmp rc=0
    tmp=$(nftban_mktemp nftban-redact 2>/dev/null) \
        || { _nftban_redact_fail "cannot create a private temp file"; return 3; }
    LC_ALL=C sed -E "${_NFTBAN_REDACT_SED_ARGS[@]}" > "$tmp" 2>/dev/null || rc=$?
    if [[ $rc -ne 0 ]]; then
        rm -f -- "$tmp" 2>/dev/null || true
        _nftban_redact_fail "sed rc=$rc"; return 3
    fi
    cat -- "$tmp" || rc=$?
    rm -f -- "$tmp" 2>/dev/null || true
    [[ $rc -eq 0 ]] || return 1   # stdout itself failed (nothing raw was written)
    return 0
}

# nftban_redact_string "<text>" — print the redacted text; returns the stream's rc.
nftban_redact_string() {
    local rc=0
    printf '%s' "${1:-}" | nftban_redact_stream || rc=$?
    return "$rc"
}

# nftban_redact_file <src> <dst> — redact src into dst ATOMICALLY (temp + rename).
#   rc 0  dst holds the redacted content
#   rc 2  src missing / bad arguments; nothing created
#   rc 3  redaction failed; dst holds ONLY the marker (never a partial or raw copy)
# src == dst is allowed (src is read fully before the rename).
nftban_redact_file() {
    local src="${1:-}" dst="${2:-}" tmp rc=0
    [[ -f "$src" && -n "$dst" ]] || return 2
    tmp=$(mktemp "${dst}.redact.XXXXXX" 2>/dev/null) || {
        printf '[SECURITY][ERROR] redaction failed: cannot create a temp file next to %s\n' "$dst" >&2
        return 3
    }
    nftban_redact_stream < "$src" > "$tmp" || rc=$?
    if [[ $rc -ne 0 ]]; then
        # the stream already left ONLY the marker in $tmp (or nothing); never the input
        printf '%s\n' "$NFTBAN_REDACT_MARKER_FAILED" > "$tmp" 2>/dev/null || true
    fi
    if ! mv -f -- "$tmp" "$dst" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null || true
        printf '[SECURITY][ERROR] redaction failed: cannot publish %s\n' "$dst" >&2
        return 3
    fi
    [[ $rc -eq 0 ]] || return 3
    return 0
}

# nftban_redact_ensure — the redactor is READY in THIS shell, else (re)source it.
# Ready = all three: _NFTBAN_REDACT_LOADED set here (never exported, so an
# inherited function never counts), nftban_redact_stream defined, and a
# non-empty pattern array. Not ready -> source ${NFTBAN_LIB_DIR}/lib/nftban_redact.sh,
# which replaces any inherited (possibly stale v1.240 `|| cat`) body. Still not
# ready -> rc 3. Callers that may run before this lib is loaded use the same
# three-part check inline (they cannot call this function yet).
nftban_redact_ensure() {
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_stream >/dev/null 2>&1; then
        return 0
    fi
    local lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh"
    # shellcheck source=/dev/null
    [[ -f "$lib" ]] && source "$lib" 2>/dev/null
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_stream >/dev/null 2>&1; then
        return 0
    fi
    return 3
}

# nftban_redact_key_is_credential <KEY> — 0 when KEY is credential-class by name:
# the whole key or its `_`-delimited final segment is in NFTBAN_REDACT_KEY_CLASS
# (case-insensitive; the same rule as the KEY=VALUE programs above). 1 otherwise.
nftban_redact_key_is_credential() {
    local key="${1:-}" re
    re="^([A-Za-z0-9_]*_)?(${NFTBAN_REDACT_KEY_CLASS})\$"
    [[ -n "$key" ]] || return 1
    if [[ "${key^^}" =~ $re ]]; then return 0; fi
    return 1
}

# v1.241 P1: no `export -f`. An exported function reaches a child WITHOUT its
# pattern array (arrays are not exported), and across an upgrade a v1.240 parent
# could hand a v1.241 child the old `|| cat` body. Children source the lib.
