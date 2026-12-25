#!/usr/bin/env bash
# =============================================================================
# NFTBan - secrets: read them, hand them to curl, sign with them
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_secret"
# meta:type="lib"
# meta:version="1.242.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="One way for every command to take a password, key, token or secret (file, standard input, hidden prompt) and one way to hand it to curl (option file on a pipe, curl -K). No function here starts a program with a secret in its arguments."
# meta:inventory.files=""
# meta:inventory.binaries="stat,od,sha256sum"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# Rule for callers: an option that takes a secret as OPTION VALUE has a safe form beside it,
# OPTION - (prompt or standard input) and OPTION-file FILE, and warns when the value itself is
# given. An external program never gets a secret as an argument; printf and read are builtins.

# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${_NFTBAN_SECRET_LOADED:-}" ]] \
    && declare -F nftban_secret_read nftban_secret_argv_warn nftban_curl_opt \
        nftban_urlencode nftban_hmac_sha256 >/dev/null && return 0
_NFTBAN_SECRET_LOADED=1

# nftban_secret_read VAR SOURCE LABEL: read one secret into VAR. SOURCE is a file, or "-" for a
# hidden prompt on a terminal and one line of standard input otherwise. The value is kept as it
# is (spaces, quotes, backslashes). Returns 1, with the reason and never the value, if it cannot.
nftban_secret_read() {
    local _ns_src="$2" _ns_label="$3" _ns_val="" _ns_more="" _ns_mode
    if [[ "$_ns_src" == "-" ]]; then
        if [[ -t 0 ]]; then
            IFS= read -rs -p "$_ns_label (input hidden): " _ns_val || true
            echo >&2
        else
            IFS= read -r _ns_val || true
        fi
    else
        if [[ ! -f "$_ns_src" || ! -r "$_ns_src" ]]; then
            echo "ERROR: $_ns_label: cannot read the file $_ns_src" >&2
            return 1
        fi
        _ns_mode=$(stat -L -c %a -- "$_ns_src" 2>/dev/null) || _ns_mode=""
        if [[ -n "$_ns_mode" ]] && (( 8#$_ns_mode & 8#007 )); then
            echo "WARNING: every local user can access $_ns_src (mode $_ns_mode). Protect it: chmod 600 $_ns_src" >&2
        fi
        { IFS= read -r _ns_val || true; IFS= read -r _ns_more || true; } < "$_ns_src"
        if [[ -n "$_ns_more" ]]; then
            echo "ERROR: $_ns_label: $_ns_src must hold the value alone, on one line" >&2
            return 1
        fi
    fi
    _ns_val="${_ns_val%$'\r'}"
    if [[ -z "$_ns_val" ]]; then
        echo "ERROR: $_ns_label is empty; nothing was changed" >&2
        return 1
    fi
    printf -v "$1" '%s' "$_ns_val"
}

# nftban_secret_argv_warn OPTION SAFE-FORMS: the value was given on the command line.
nftban_secret_argv_warn() {
    echo "WARNING: $1: a value on the command line is visible to other local users (process list) and stays in the shell history." >&2
    echo "         Safe form: $2" >&2
}

# nftban_curl_opt OPTION VALUE: one line of a curl option file. Use it on a pipe, so that neither
# the command line nor a file holds the value:   curl -K <(nftban_curl_opt user "$u:$p") ...
nftban_curl_opt() {
    local v="$2"
    v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
    v="${v//$'\n'/\\n}"; v="${v//$'\r'/\\r}"; v="${v//$'\t'/\\t}"
    printf '%s = "%s"\n' "$1" "$v"
}

# nftban_urlencode VALUE: percent-encode everything except letters, digits and - . _ ~
nftban_urlencode() {
    local LC_ALL=C s="$1" out="" c h i
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]) out+="$c" ;;
            *) printf -v h '%d' "'$c"; printf -v h '%%%02X' "$(( h & 255 ))"; out+="$h" ;;
        esac
    done
    printf '%s' "$out"
}

# nftban_hmac_sha256 KEY: HMAC-SHA256 (RFC 2104) of standard input, lower case hex. The key stays
# in this shell; the programs here get it on their standard input only.
nftban_hmac_sha256() {
    local LC_ALL=C hex ipad="" opad="" i b inner
    hex=$(printf '%s' "$1" | od -An -v -tx1) || return 1
    hex="${hex//[[:space:]]/}"
    if (( ${#hex} > 128 )); then
        hex=$(printf '%s' "$1" | sha256sum) || return 1
        hex="${hex%% *}"
    fi
    while (( ${#hex} < 128 )); do hex+="00"; done
    for (( i = 0; i < 128; i += 2 )); do
        b=$(( 16#${hex:i:2} ))
        printf -v ipad '%s\\x%02x' "$ipad" "$(( b ^ 0x36 ))"
        printf -v opad '%s\\x%02x' "$opad" "$(( b ^ 0x5c ))"
    done
    inner=$({ printf '%b' "$ipad"; cat; } | sha256sum) || return 1
    inner="${inner%% *}"
    b=""
    for (( i = 0; i < 64; i += 2 )); do b+="\\x${inner:i:2}"; done
    inner=$(printf '%b' "$opad$b" | sha256sum) || return 1
    printf '%s\n' "${inner%% *}"
}
