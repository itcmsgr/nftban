#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_config_kv"
# meta:type="lib"
# meta:version="1.230.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="v1.230.0 PR-5c-A. Single set-or-append authority for shell KEY=\"value\" configuration files. Replaces the `sed -i \"s|^KEY=.*|...|\"` idiom, which substitutes ONLY when the key already exists and otherwise changes nothing while still exiting 0 — so the caller reports success for a request that was never written (CONFIG-MUTATION-SILENT-DROP-WHEN-KEY-ABSENT). Enforces exactly-once cardinality, validates the candidate before publishing, publishes atomically, and VERIFIES the persisted value before returning success. SCOPE: persistence only. It does NOT prove the value wins at runtime — that is PR-5c-B (CONFIG-SHELL-CENTRAL-OVERRIDE-OVERWRITTEN-BY-LATE-BASE). v1.241 NO_SOURCE_NONROOT_PATH: nftban_config_kv_read is the READ side — parses a KEY=\"value\" file as data with a closed key allowlist, never sources it; for files another account than root can change."
# meta:inventory.files=""
# meta:inventory.binaries="mktemp,grep,chmod,chown,mv"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"

# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${_NFTBAN_CONFIG_KV_LOADED:-}" ]] \
    && declare -F nftban_config_kv_read nftban_kv_quote nftban_kv_unquote nftban_kv_value_ok >/dev/null && return 0
_NFTBAN_CONFIG_KV_LOADED=1

# Result vocabulary — a caller must be able to tell WHY a mutation did not happen.
: "${NFTBAN_KV_OK:=0}"
: "${NFTBAN_KV_BAD_KEY:=2}"
: "${NFTBAN_KV_NO_TARGET:=3}"
: "${NFTBAN_KV_AMBIGUOUS:=4}"
: "${NFTBAN_KV_IO_ERROR:=5}"
: "${NFTBAN_KV_CANDIDATE_INVALID:=6}"
: "${NFTBAN_KV_VERIFY_FAILED:=7}"

# nftban_kv_quote VALUE: the right side of KEY=... so that bash reads VALUE back unchanged.
# The form is "VALUE" as before; only a value with a double quote, backslash, dollar sign or
# backquote gets 'VALUE', or "..." with backslashes when it also has a single quote. The shared
# redactor (lib/nftban_redact.sh) and nftban-core know the three forms.
nftban_kv_quote() {
    local v="$1"
    if [[ "$v" != *[\"\\\$\`]* ]]; then
        printf '"%s"' "$v"
    elif [[ "$v" != *\'* ]]; then
        printf "'%s'" "$v"
    else
        v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//\$/\\\$}"; v="${v//\`/\\\`}"
        printf '"%s"' "$v"
    fi
}

# nftban_kv_value_ok KEY VALUE [literal]: 0 when every reader gets VALUE back unchanged after
# nftban_kv_quote; otherwise 1 with the reason (the value is not printed). The shell reads every
# form of nftban_kv_quote, the readers in nftband only plain quoted text. A value with "literal"
# (a password or key, read by the shell and by readers that know all forms) may hold any
# character except a line break.
nftban_kv_value_ok() {
    local LC_ALL=C v="$2" why=""
    if [[ "$v" == *$'\n'* ]]; then
        why="has a line break"
    elif [[ "${3:-}" == "literal" ]]; then
        return 0
    elif [[ "$v" == *[[:cntrl:]]* ]]; then
        why="has a control character"
    elif [[ "$v" == [\"\']* || "$v" == *[\"\'] ]]; then
        why="starts or ends with a quotation mark (write the value without quotation marks)"
    elif [[ "$v" == *\'* && "$v" == *[\"\\\$\`]* ]]; then
        why="has a single quotation mark together with a double one, a backslash, a dollar sign or a backquote"
    fi
    [[ -z "$why" ]] && return 0
    printf 'ERROR: the value for %q %s; nothing was changed\n' "$1" "$why" >&2
    return 1
}

# nftban_kv_unquote TEXT: the value of a right side, read as data (nothing in it runs).
nftban_kv_unquote() {
    local t="$1" out="" i c n
    if [[ "$t" == \'* ]]; then
        t="${t:1}"; printf '%s' "${t%%\'*}"; return 0
    fi
    if [[ "$t" != \"* ]]; then
        printf '%s' "${t%"${t##*[![:space:]]}"}"; return 0
    fi
    for (( i = 1; i < ${#t}; i++ )); do
        c="${t:i:1}"
        [[ "$c" == \" ]] && break
        if [[ "$c" == \\ ]]; then
            n="${t:i+1:1}"
            case "$n" in \"|\\|\$|\`) c="$n"; i=$((i + 1)) ;; esac
        fi
        out+="$c"
    done
    printf '%s' "$out"
}

# nftban_config_kv_set <file> <KEY> <value> [literal|every]
#
#   <value> is stored with nftban_kv_quote and read back unchanged, or refused
#   (nftban_kv_value_ok) before the file is touched. It is never printed.
#   literal                  -> for passwords, keys, tokens and secrets: only a line break is refused
#   every                    -> a key present >1 time gets <value> in each of its lines (for
#                               commands that always replaced every line of the key)
#   key present exactly once -> replaced exactly once
#   key absent               -> appended exactly once
#   key present >1 time      -> REFUSED (ambiguous authority; normalising silently could
#                               drop an operator's line)
#   any failure              -> non-zero, and the target is left untouched
#
# ⛔ Returns success ONLY after re-reading the file and confirming BOTH that the key now
#    appears exactly once AND that its value equals the request. rc=0 from mv is not proof.
nftban_config_kv_set() {
    local file="${1:-}" key="${2:-}" value="${3-}" literal="${4:-}" rhs
    nftban_kv_value_ok "$key" "$value" "$literal" || return "$NFTBAN_KV_CANDIDATE_INVALID"
    rhs=$(nftban_kv_quote "$value")

    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
        printf 'nftban: config-kv: refusing malformed key %q\n' "$key" >&2
        return "$NFTBAN_KV_BAD_KEY"; }
    [[ -n "$file" && -f "$file" ]] || {
        printf 'nftban: config-kv: target is not a regular file: %s\n' "$file" >&2
        return "$NFTBAN_KV_NO_TARGET"; }

    local before
    before=$(grep -cE "^[[:space:]]*${key}=" "$file" 2>/dev/null || true)
    if [[ "$before" -gt 1 && "$literal" != "every" ]]; then
        printf 'nftban: config-kv: REFUSING mutation — %s declares %s %s times; ambiguous authority, resolve by hand\n' \
            "$file" "$key" "$before" >&2
        return "$NFTBAN_KV_AMBIGUOUS"
    fi

    local tmp
    tmp=$(mktemp "${file}.nftban-kv.XXXXXX" 2>/dev/null) || return "$NFTBAN_KV_IO_ERROR"
    # Publish must not change the subject's metadata; mirror the original.
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 0640 "$tmp" 2>/dev/null || true
    chown --reference="$file" "$tmp" 2>/dev/null || true

    local line replaced=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ ( "$replaced" -eq 0 || "$literal" == "every" ) && "$line" =~ ^[[:space:]]*${key}= ]]; then
            printf '%s=%s\n' "$key" "$rhs" >> "$tmp" || { rm -f "$tmp"; return "$NFTBAN_KV_IO_ERROR"; }
            replaced=1
        else
            printf '%s\n' "$line" >> "$tmp" || { rm -f "$tmp"; return "$NFTBAN_KV_IO_ERROR"; }
        fi
    done < "$file"
    if [[ "$replaced" -eq 0 ]]; then
        printf '%s=%s\n' "$key" "$rhs" >> "$tmp" || { rm -f "$tmp"; return "$NFTBAN_KV_IO_ERROR"; }
    fi

    # VALIDATE BEFORE PUBLISH. A candidate that cannot be parsed must never replace a
    # working file — same discipline as _source_local's bash -n gate (env.sh:55).
    if ! bash -n "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        printf 'nftban: config-kv: candidate for %s failed syntax check; target left unchanged. It has a line that the shell cannot read, see: bash -n %s\n' "$file" "$file" >&2
        return "$NFTBAN_KV_CANDIDATE_INVALID"
    fi

    mv -f "$tmp" "$file" 2>/dev/null || { rm -f "$tmp"; return "$NFTBAN_KV_IO_ERROR"; }

    # POST-WRITE VERIFICATION — cardinality AND value. Never trust the write.
    local after_n
    after_n=$(grep -cE "^[[:space:]]*${key}=" "$file" 2>/dev/null || true)
    local want_n=1
    [[ "$literal" == "every" && "$before" -gt 1 ]] && want_n="$before"
    if [[ "$after_n" -ne "$want_n" ]]; then
        printf 'nftban: config-kv: post-write cardinality for %s in %s is %s, expected exactly %s\n' \
            "$key" "$file" "$after_n" "$want_n" >&2
        return "$NFTBAN_KV_VERIFY_FAILED"
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*${key}=(.*)$ ]] || continue
        [[ "$(nftban_kv_unquote "${BASH_REMATCH[1]}")" == "$value" ]] && continue
        printf 'nftban: config-kv: the stored value of %s in %s is not the requested one\n' "$key" "$file" >&2
        return "$NFTBAN_KV_VERIFY_FAILED"
    done < "$file"
    return "$NFTBAN_KV_OK"
}

# nftban_config_kv_read <file> <KEY>...
#
# v1.241 NO_SOURCE_NONROOT_PATH: the READ side of this authority. Parses a KEY="value"
# file as DATA. It never sources or evaluates the file, so nothing in a value runs.
#
#   - only the KEYs named by the caller are accepted (closed allowlist). Each of them is
#     reset to "" first, so a value from an earlier file cannot leak into this one.
#   - accepted line forms: blank, `# comment`, KEY="value" (no `"` inside), KEY=value
#     (no quote or whitespace). The value is taken literally: `$(...)`, backquotes, `;`
#     are characters, not code.
#   - anything else REFUSES the whole file: an unknown key, a malformed line, a
#     symlink, a non-regular file, more than 64 lines. On refusal the named KEYs stay "".
#
# Use it for any file in a directory another account than root can change (fhs-spec
# rule NO_SOURCE_NONROOT_PATH). The caller still validates every value it uses
# (digits for numbers, a fixed directory for paths).
nftban_config_kv_read() {
    local file="${1:-}"
    shift || true
    local -A _kv_allowed=()
    local k
    for k in "$@"; do
        [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return "$NFTBAN_KV_BAD_KEY"
        _kv_allowed[$k]=1
        printf -v "$k" '%s' ''
    done
    [[ -n "$file" && -f "$file" && ! -L "$file" ]] || return "$NFTBAN_KV_NO_TARGET"

    # One open; every byte is read through that descriptor and bounded there: at most 64
    # lines of at most 4096 characters each, refused before more is held in memory.
    local _kv_fd
    { exec {_kv_fd}< "$file"; } 2>/dev/null || return "$NFTBAN_KV_IO_ERROR"   # braces: the 2> is not made permanent
    local _kv_rc
    _nftban_config_kv_parse "$file" "$_kv_fd"
    _kv_rc=$?
    exec {_kv_fd}<&-
    return "$_kv_rc"
}

# Parser body of nftban_config_kv_read (reads the caller's descriptor $2; the caller's
# _kv_allowed and key variables are in scope).
_nftban_config_kv_parse() {
    local file="$1" fd="$2"
    local line n=0 _kv_k _kv_v
    local -a _kv_keys=() _kv_vals=()
    while IFS= read -r -n 4097 -u "$fd" line || [[ -n "$line" ]]; do
        n=$((n + 1))
        if [[ "$n" -gt 64 ]]; then
            printf 'nftban: config-kv: refusing %s: more than 64 lines\n' "$file" >&2
            return "$NFTBAN_KV_CANDIDATE_INVALID"
        fi
        if [[ "${#line}" -gt 4096 ]]; then
            printf 'nftban: config-kv: refusing %s: line %d is longer than 4096 characters\n' "$file" "$n" >&2
            return "$NFTBAN_KV_CANDIDATE_INVALID"
        fi
        [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=\"([^\"]*)\"[[:space:]]*$ ]] \
            || [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=([^\"\'[:space:]]*)$ ]]; then
            _kv_k="${BASH_REMATCH[1]}"
            _kv_v="${BASH_REMATCH[2]}"
        else
            printf 'nftban: config-kv: refusing %s: line %d is not KEY="value"\n' "$file" "$n" >&2
            return "$NFTBAN_KV_CANDIDATE_INVALID"
        fi
        if [[ -z "${_kv_allowed[$_kv_k]:-}" ]]; then
            printf 'nftban: config-kv: refusing %s: key %s is not accepted here\n' "$file" "$_kv_k" >&2
            return "$NFTBAN_KV_BAD_KEY"
        fi
        _kv_keys+=("$_kv_k")
        _kv_vals+=("$_kv_v")
    done

    # Publish only after the whole file parsed: a refused file sets nothing.
    local i
    for i in "${!_kv_keys[@]}"; do
        printf -v "${_kv_keys[$i]}" '%s' "${_kv_vals[$i]}"
    done
    return "$NFTBAN_KV_OK"
}
