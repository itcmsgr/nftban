#!/usr/bin/env bash
# =============================================================================
# NFTBan - Configuration Schema and Validation
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_config_schema"
# meta:type="core"
# meta:header="Configuration schema, validation, and audit system"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Schema-driven config validation, merge, and upgrade drift detection"
# meta:inventory.files=""
# meta:inventory.binaries="jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="user"
#
# meta:created_date="2026-01-11"
# meta:updated_date="2026-01-11"
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${NFTBAN_CONFIG_SCHEMA_LOADED:-}" ]] && return 0
readonly NFTBAN_CONFIG_SCHEMA_LOADED=1

# =============================================================================
# SHARED LIBRARY DEPENDENCIES
# =============================================================================

# Source shared libraries with graceful fallback
_NFTBAN_LIB_PATH="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib"

# shellcheck source=/dev/null
if [[ -f "${_NFTBAN_LIB_PATH}/nftban_timestamp.sh" ]]; then
    source "${_NFTBAN_LIB_PATH}/nftban_timestamp.sh" || return 1
fi

# shellcheck source=/dev/null
if [[ -f "${_NFTBAN_LIB_PATH}/nftban_file_utils.sh" ]]; then
    source "${_NFTBAN_LIB_PATH}/nftban_file_utils.sh" || return 1
fi

# =============================================================================
# CONSTANTS
# =============================================================================

# shellcheck disable=SC2034  # Used by external callers for API versioning
readonly NFTBAN_SCHEMA_VERSION=1
readonly NFTBAN_SCHEMA_FILE="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/data/config-schema.json"
# shellcheck disable=SC2034  # Used by external callers for registry operations
readonly NFTBAN_REGISTRY_FILE="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/data/config-registry.json"
readonly NFTBAN_CONFIG_STATE_FILE="${NFTBAN_DATA_DIR:-/var/lib/nftban}/config/schema-state.json"

# Exit codes for configtest
readonly CONFIG_OK=0
readonly CONFIG_WARNING=1
readonly CONFIG_ERROR=2
readonly CONFIG_CRITICAL=3

# =============================================================================
# MODE DETECTION (Smart Validation)
# =============================================================================

# Detect if Suricata is available and running
# Returns: 0 if suricata detected, 1 otherwise
nftban_detect_suricata() {
    local service_ok=false
    local binary_ok=false
    local eve_ok=false

    # Service check
    if systemctl is-active --quiet suricata 2>/dev/null; then
        service_ok=true
    fi

    # Binary check (v1.239.1 O3: shared rule, finds EPEL's /usr/sbin/suricata)
    declare -F nftban_suricata_binary >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/suricata_binary.sh" 2>/dev/null || true
    if nftban_suricata_binary >/dev/null 2>&1; then
        binary_ok=true
    fi

    # EVE freshness check (if file exists and is recent)
    local eve_file="${NFTBAN_LOG_DIR:-/var/log/nftban}/suricata/eve-alerts.json"
    local threshold=300  # 5 minutes
    if [[ -f "$eve_file" ]]; then
        # Use shared library if available, otherwise fallback to inline logic
        if declare -f nftban_file_is_fresh &>/dev/null; then
            if nftban_file_is_fresh "$eve_file" "$threshold"; then
                eve_ok=true
            fi
        else
            # Fallback: inline age calculation
            local now file_mtime
            now=$(date +%s)
            file_mtime=$(stat -c %Y "$eve_file" 2>/dev/null || stat -f %m "$eve_file" 2>/dev/null || echo 0)
            if (( now - file_mtime < threshold )); then
                eve_ok=true
            fi
        fi
    fi

    # All checks must pass for full suricata detection
    if $service_ok && $binary_ok && $eve_ok; then
        return 0
    fi

    # Partial detection (binary exists but not running)
    if $binary_ok; then
        return 2  # Installed but not running
    fi

    return 1  # Not detected
}

# Get effective mode for a module
# Args: $1 = module (portscan, ddos, login)
# Returns: effective mode (classic, suricata, hybrid)
nftban_get_effective_mode() {
    local module="$1"
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local mode_key="${module^^}_MODE"  # e.g., PORTSCAN_MODE
    local mode=""

    # Read from main.conf
    local main_conf="$config_dir/conf.d/$module/main.conf"
    local local_conf="$config_dir/conf.d/$module/main.conf.local"

    # v1.239.1 §3d(d): LOGIN_MODE through THE shared reader (lib/module_authority.sh
    # nftban_login_mode_resolve: the daemon's files and order, central nftban.conf.local last);
    # the module-file lookup below missed `nftban config set login LOGIN_MODE=…`.
    if [[ "$module" == login ]] && { declare -F nftban_login_mode_resolve >/dev/null 2>&1 \
         || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1; }; then
        local _lm_r=""
        _lm_r="$(NFTBAN_CONFIG_DIR="$config_dir" nftban_login_mode_resolve)" || _lm_r=""
        mode="${_lm_r%%$'\t'*}"
    fi

    # Check local override first
    if [[ -z "$mode" && -f "$local_conf" ]]; then
        mode=$(grep -E "^${mode_key}=" "$local_conf" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '"' | tr -d "'")
    fi

    # Fall back to main conf
    if [[ -z "$mode" && -f "$main_conf" ]]; then
        mode=$(grep -E "^${mode_key}=" "$main_conf" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '"' | tr -d "'")
    fi

    # Default to auto
    mode="${mode:-auto}"

    # If auto, detect based on suricata availability
    if [[ "$mode" == "auto" ]]; then
        # v1.243: ddos and portscan auto is classic, as lib/module_authority.sh resolves it
        if [[ "$module" != ddos && "$module" != portscan ]] && nftban_detect_suricata; then
            # v1.241 row 1127 (D1): login auto + Suricata is hybrid, as nftband (detectMode) and
            # the legacy monitor (core/nftban_login.sh nftban_login_detect_mode) resolve it; it
            # said suricata and skipped the LOGIN_CLASSIC_* keys that monitor still reads.
            [[ "$module" == login ]] && { echo "hybrid"; return 0; }
            echo "suricata"
        else
            echo "classic"
        fi
    else
        echo "$mode"
    fi
}

# Check if a config file is active based on mode
# Args: $1 = file path (relative), $2 = module
# Returns: 0 if active, 1 if inactive
nftban_is_config_active() {
    local file_path="$1"
    local effective_mode=""

    # Determine module from path
    local module=""
    case "$file_path" in
        *portscan*) module="portscan" ;;
        *ddos*) module="ddos" ;;
        *login*) module="login" ;;
        *) return 0 ;;  # Non-module files are always active
    esac

    effective_mode=$(nftban_get_effective_mode "$module")

    # Check file type and compare with mode
    case "$file_path" in
        *classic.conf*)
            [[ "$effective_mode" == "classic" || "$effective_mode" == "hybrid" ]] && return 0
            return 1
            ;;
        *suricata.conf*)
            [[ "$effective_mode" == "suricata" || "$effective_mode" == "hybrid" ]] && return 0
            return 1
            ;;
        *)
            return 0  # main.conf and other files always active
            ;;
    esac
}

# Get key prefix activation based on mode
# Args: $1 = key name
# Returns: 0 if key should be validated, 1 if should be skipped
nftban_is_key_active() {
    local key="$1"

    # Check module-specific prefixes
    case "$key" in
        PORTSCAN_CLASSIC_*)
            local mode
            mode=$(nftban_get_effective_mode "portscan")
            [[ "$mode" == "classic" || "$mode" == "hybrid" ]] && return 0
            return 1
            ;;
        PORTSCAN_SURICATA_*)
            local mode
            mode=$(nftban_get_effective_mode "portscan")
            [[ "$mode" == "suricata" || "$mode" == "hybrid" ]] && return 0
            return 1
            ;;
        DDOS_CLASSIC_*)
            local mode
            mode=$(nftban_get_effective_mode "ddos")
            [[ "$mode" == "classic" || "$mode" == "hybrid" ]] && return 0
            return 1
            ;;
        DDOS_SURICATA_*)
            local mode
            mode=$(nftban_get_effective_mode "ddos")
            [[ "$mode" == "suricata" || "$mode" == "hybrid" ]] && return 0
            return 1
            ;;
        LOGIN_CLASSIC_*)
            local mode
            mode=$(nftban_get_effective_mode "login")
            [[ "$mode" == "classic" || "$mode" == "hybrid" ]] && return 0
            return 1
            ;;
        LOGIN_SURICATA_*)
            local mode
            mode=$(nftban_get_effective_mode "login")
            [[ "$mode" == "suricata" || "$mode" == "hybrid" ]] && return 0
            return 1
            ;;
        *)
            return 0  # All other keys are active
            ;;
    esac
}

# =============================================================================
# SCHEMA LOADING
# =============================================================================

# Load schema from JSON file
# Returns: JSON schema on stdout
nftban_schema_load() {
    local schema_file="${1:-$NFTBAN_SCHEMA_FILE}"

    if [[ ! -f "$schema_file" ]]; then
        echo '{"error": "Schema file not found"}' >&2
        return 1
    fi

    if ! jq -e '.' "$schema_file" 2>/dev/null; then
        echo '{"error": "Invalid JSON in schema file"}' >&2
        return 1
    fi
}

# Get schema property definition
# Args: $1 = key name
# Returns: JSON property definition
nftban_schema_get_property() {
    local key="$1"
    local schema_file="${2:-$NFTBAN_SCHEMA_FILE}"

    jq -r --arg key "$key" '.properties[$key] // empty' "$schema_file" 2>/dev/null || true
}

# Get all known keys from schema
# Returns: newline-separated list of keys
nftban_schema_get_keys() {
    local schema_file="${1:-$NFTBAN_SCHEMA_FILE}"
    jq -r '.properties | keys[]' "$schema_file" 2>/dev/null || true
}

# Get deprecated keys
# Returns: JSON object of deprecated keys
nftban_schema_get_deprecated() {
    local schema_file="${1:-$NFTBAN_SCHEMA_FILE}"
    jq -r '.deprecated // {}' "$schema_file" 2>/dev/null || true
}

# Get renamed keys
# Returns: JSON object of renamed keys
nftban_schema_get_renamed() {
    local schema_file="${1:-$NFTBAN_SCHEMA_FILE}"
    jq -r '.renamed // {}' "$schema_file" 2>/dev/null || true
}

# v1.227 MAIL-F3 / v1.241 P1 (BUG-PRIVACY-CONFIG-CLI-PRINTS-CREDENTIAL-VALUES):
# secret-value classification for redaction in `config show/get/defaults/overrides/diff`.
# ONE classifier, ONE registry: a key is sensitive when
#   schema "sensitive": true
#   OR its name is credential-class by the SHARED redactor (lib/nftban_redact.sh,
#      NFTBAN_REDACT_KEY_CLASS / nftban_redact_key_is_credential: the same list the
#      support bundle uses — MaxMind keys included),
#   EXCEPT a key with an explicit schema "sensitive": false (a reviewed, per-key
#   exemption for non-credential keys whose names look like one, e.g.
#   NFTBAN_COLLECT_LOG_SINGLE_PASS). The former local suffix regex is gone.
# FAIL CLOSED: when the shared redactor cannot be loaded, or jq fails, the functions
# print nothing and return 3; callers print no values.

# _nftban_config_redactor_ready — the shared redactor is ready IN THIS SHELL
# (marker, function, non-empty pattern array), else (re)source it. rc 0 / 3.
_nftban_config_redactor_ready() {
    if [[ -n "${_NFTBAN_REDACT_LOADED:-}" && -n "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       && declare -F nftban_redact_key_is_credential >/dev/null 2>&1; then
        return 0
    fi
    local lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh"
    # shellcheck source=/dev/null
    [[ -f "$lib" ]] && source "$lib" 2>/dev/null
    declare -F nftban_redact_ensure >/dev/null 2>&1 && nftban_redact_ensure \
        && declare -F nftban_redact_key_is_credential >/dev/null 2>&1 \
        && [[ -n "${NFTBAN_REDACT_KEY_CLASS:-}" ]] && return 0
    return 3
}

# Returns 0 (sensitive) / 1 (not) / 3 (classifier unavailable: treat as a failure).
nftban_config_key_is_sensitive() {
    local key="$1"
    local schema_file="${2:-$NFTBAN_SCHEMA_FILE}"
    _nftban_config_redactor_ready || return 3
    if [[ -f "$schema_file" ]]; then
        local flagged
        flagged=$(jq -r --arg k "$key" '.properties[$k].sensitive | if . == null then "unset" else tostring end' "$schema_file" 2>/dev/null) \
            || return 3
        [[ "$flagged" == "true" ]] && return 0
        [[ "$flagged" == "false" ]] && return 1   # explicit, reviewed exemption
    fi
    nftban_redact_key_is_credential "$key" && return 0
    return 1
}

# Emit the JSON array of keys to redact for a given effective-config JSON object,
# so text AND --json share ONE classification (no drift).
# = (schema sensitive:true) ∪ (effective keys credential-class by the shared registry,
#   minus explicit sensitive:false). With no argument: just the schema sensitive keys.
# rc 3 with NOTHING printed when the redactor or jq is unavailable (no fallback list).
nftban_config_sensitive_keys_json() {
    local effective_json="${1:-}"
    local schema_file="${2:-$NFTBAN_SCHEMA_FILE}"
    local schema_sensitive="[]" schema_exempt="[]" out
    _nftban_config_redactor_ready || return 3
    if [[ -f "$schema_file" ]]; then
        schema_sensitive=$(jq -c '[.properties | to_entries[] | select(.value.sensitive == true) | .key]' "$schema_file" 2>/dev/null) || return 3
        schema_exempt=$(jq -c '[.properties | to_entries[] | select(.value.sensitive == false) | .key]' "$schema_file" 2>/dev/null) || return 3
    fi
    [[ -n "$effective_json" ]] || effective_json='{}'
    out=$(printf '%s' "$effective_json" | jq -c \
        --argjson sens "$schema_sensitive" \
        --argjson exempt "$schema_exempt" \
        --arg cls "$NFTBAN_REDACT_KEY_CLASS" '
        ([keys[] | select(
            test("^([A-Za-z0-9_]*_)?(" + $cls + ")$"; "i") and
            (. as $k | $exempt | index($k) | not)
        )]) as $byname
        | ($sens + $byname) | unique
    ' 2>/dev/null) || return 3
    [[ -n "$out" ]] || return 3
    printf '%s' "$out"
}

# nftban_config_redact_json <json> [jq-path ...] — replace the value of every sensitive
# key in the object at each path (default `.`) with "[REDACTED]". Prints the compact
# JSON; rc 3 with NOTHING printed on any failure.
nftban_config_redact_json() {
    local json="${1:-}"; shift || true
    local paths=("$@") p obj sens
    [[ ${#paths[@]} -gt 0 ]] || paths=(.)
    [[ -n "$json" ]] || return 3
    for p in "${paths[@]}"; do
        obj=$(printf '%s' "$json" | jq -c "$p // {}" 2>/dev/null) || return 3
        sens=$(nftban_config_sensitive_keys_json "$obj") || return 3
        json=$(printf '%s' "$json" | jq -c --argjson s "$sens" \
            "if ($p | type) == \"object\" then $p |= with_entries(if (.key as \$k | \$s | index(\$k)) then .value = \"[REDACTED]\" else . end) else . end" \
            2>/dev/null) || return 3
    done
    [[ -n "$json" ]] || return 3
    printf '%s\n' "$json"
}

# =============================================================================
# CONFIG LOADING AND MERGING
# =============================================================================

# Parse KEY=VALUE config file to JSON
# Args: $1 = config file path
# Returns: JSON object on stdout
# -----------------------------------------------------------------------------
# _nftban_config_is_simple_assignment_subject <file> -> 0 if this parser may read it
#
# Mirrors the deterministic classifier used to census all 82 shipped config
# subjects. Executable-shell constructs disqualify a subject even when most of its
# lines look like assignments: install/config/nftban.conf carries 98 bare
# assignments AND a re-entry guard plus `: "${VAR:=default}"` declarations, so
# extracting the 98 and calling it complete would present partial evidence as the
# whole subject.
# -----------------------------------------------------------------------------
_nftban_config_is_simple_assignment_subject() {
    local f="$1" body
    # ⛔ `grep -v` EXITS 1 WHEN IT SELECTS NO LINES. A comments-only file is EMPTY
    #    AND VALID, not unsupported -- treating that exit as failure would have
    #    classified every shipped .conf.local template as an unreadable subject.
    body="$(grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null || true)"
    [[ -z "$body" ]] && return 0                      # comments only: empty but valid
    grep -qE '^[[:space:]]*(\[\[|if |fi$|then$|else$|: "\$\{|export |source |\. |return )' <<< "$body" && return 1
    grep -qE '^[[:space:]]*\[[A-Za-z_][A-Za-z0-9_]*\][[:space:]]*$' <<< "$body" && return 1
    grep -qvE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=' <<< "$body" && return 1
    return 0
}

# v1.230.0 result vocabulary. An observation failure must be distinguishable from
# an empty observation -- these are different facts and callers may treat them
# differently. Exit 0 still means the JSON on stdout is trustworthy, so the 16
# existing call sites keep working unchanged.
: "${NFTBAN_CONFIG_PARSE_OK:=0}"                 # PARSED / EMPTY_VALID
: "${NFTBAN_CONFIG_PARSE_UNPARSEABLE:=2}"        # content cannot be represented
: "${NFTBAN_CONFIG_PARSE_UNSUPPORTED_FORMAT:=3}" # not a simple-assignment subject
: "${NFTBAN_CONFIG_PARSE_IO_ERROR:=4}"           # absent or unreadable

nftban_config_parse_to_json() {
    local config_file="$1"

    # ABSENT/UNREADABLE IS NOT EMPTY. A caller asking about a file it cannot read
    # has learned nothing; it must not be told the file has no keys.
    if [[ ! -e "$config_file" ]]; then
        printf '{}\n'
        return "$NFTBAN_CONFIG_PARSE_IO_ERROR"
    fi
    if [[ ! -f "$config_file" || ! -r "$config_file" ]]; then
        printf 'nftban: config parse IO_ERROR: %s (not a readable regular file)\n' "$config_file" >&2
        printf '{}\n'
        return "$NFTBAN_CONFIG_PARSE_IO_ERROR"
    fi

    # FORMAT GATE. This parser understands ONE family: simple KEY=VALUE assignment
    # subjects. Presented with an INI, pipe-delimited, colon-delimited, bare-token
    # or executable-shell subject it previously produced a confident wrong answer
    # -- an INI distro profile yielded 70 bogus "keys", a pipe-record file yielded
    # zero. Refuse the subject instead of mis-describing it.
    if ! _nftban_config_is_simple_assignment_subject "$config_file"; then
        printf 'nftban: config parse UNSUPPORTED_FORMAT: %s (not a simple-assignment subject)\n' "$config_file" >&2
        printf '{}\n'
        return "$NFTBAN_CONFIG_PARSE_UNSUPPORTED_FORMAT"
    fi

    local _p2j_raw
    _p2j_raw="$(nftban_mktemp)" || { printf '{}\n'; return "$NFTBAN_CONFIG_PARSE_IO_ERROR"; }

    # Parse KEY=VALUE format, handle quotes, skip comments
    awk -F= '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*$/ { next }
        NF >= 2 {
            key = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)

            # Get value (everything after first =)
            idx = index($0, "=")
            val = substr($0, idx + 1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)

            # Handle quoted values with potential inline comments
            if (val ~ /^"/) {
                # Find closing quote
                match(val, /^"[^"]*"/)
                if (RSTART > 0) {
                    val = substr(val, 2, RLENGTH - 2)
                }
            } else if (val ~ /^'"'"'/) {
                # Single quoted - find closing quote
                match(val, /^'"'"'[^'"'"']*'"'"'/)
                if (RSTART > 0) {
                    val = substr(val, 2, RLENGTH - 2)
                }
            } else {
                # Unquoted - strip inline comment
                sub(/[[:space:]]*#.*$/, "", val)
            }

            # Escape for JSON
            gsub(/\\/, "\\\\", val)
            gsub(/"/, "\\\"", val)
            gsub(/\t/, "\\t", val)
            gsub(/\n/, "\\n", val)

            print "\"" key "\": \"" val "\","
        }
    ' "$config_file" | sed '$ s/,$//' | { echo "{"; cat; echo "}"; } > "$_p2j_raw" 2>/dev/null

    # v1.230.0: the tail of this function used to be
    #     | jq -c '.' 2>/dev/null || echo "{}"
    # so ANY failure -- a shell construct the awk cannot key, a quoting shape that
    # produces invalid JSON, an unreadable file -- emitted an EMPTY OBJECT and
    # returned success. MEASURED on the shipped install/config/nftban.conf: 98 bare
    # assignments and 107 awk-matching lines produced {} because three
    # `: "${VAR:=default}"` lines yield a key containing an unescaped quote. Every
    # caller then reported zero keys as a valid empty configuration.
    #
    # ⛔ {} MAY ONLY MEAN "parsed successfully, genuinely no keys".
    #    An observation failure is not an empty result.
    if jq -c '.' "$_p2j_raw" 2>/dev/null; then
        rm -f "$_p2j_raw"
        return 0                      # PARSED or EMPTY_VALID
    fi
    rm -f "$_p2j_raw"
    printf 'nftban: config parse UNPARSEABLE: %s (contains syntax the assignment parser cannot represent; refusing to report it as empty)\n' \
        "$config_file" >&2
    printf '{}\n'
    return "$NFTBAN_CONFIG_PARSE_UNPARSEABLE"
}

# Merge two JSON config objects (second wins)
# Args: $1 = base JSON, $2 = override JSON
# Returns: merged JSON on stdout
nftban_config_merge_json() {
    local base="$1"
    local override="$2"

    echo "$base" "$override" | jq -s '.[0] * .[1]' 2>/dev/null || echo "{}"
}

# Load and merge config with local overrides
# Args: $1 = base config file (e.g., nftban.conf)
# Returns: merged JSON config
nftban_config_load_merged() {
    local base_file="$1"
    local local_file="${base_file%.conf}.conf.local"

    local base_json
    local local_json

    base_json=$(nftban_config_parse_to_json "$base_file")

    if [[ -f "$local_file" ]]; then
        local_json=$(nftban_config_parse_to_json "$local_file")
        nftban_config_merge_json "$base_json" "$local_json"
    else
        echo "$base_json"
    fi
}

# The files the effective config is built from, in load order (later overrides earlier):
# nftban.conf, nftban.conf.local, then each conf.d/*.conf and conf.d/*/*.conf followed by
# its .conf.local. One list for the loader and for configtest's scope line (v1.241).
_nftban_config_effective_files() {
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    [[ -f "$config_dir/nftban.conf" ]] && printf '%s\n' "$config_dir/nftban.conf"
    [[ -f "$config_dir/nftban.conf.local" ]] && printf '%s\n' "$config_dir/nftban.conf.local"
    local conf_file
    for conf_file in "$config_dir"/conf.d/*.conf "$config_dir"/conf.d/*/*.conf; do
        [[ -f "$conf_file" ]] || continue
        printf '%s\n' "$conf_file"
        [[ -f "${conf_file%.conf}.conf.local" ]] && printf '%s\n' "${conf_file%.conf}.conf.local"
    done
    return 0
}

# Load effective config from all sources
# Returns: merged JSON with full config
# OPTIMIZED: Collect all JSON then merge once (instead of per-file merge)
nftban_config_load_effective() {
    local all_json=()
    local conf_file

    while IFS= read -r conf_file; do
        all_json+=("$(nftban_config_parse_to_json "$conf_file")")
    done < <(_nftban_config_effective_files)

    # Single jq merge of all collected JSON (instead of N individual merges)
    if [[ ${#all_json[@]} -eq 0 ]]; then
        echo "{}"
    elif [[ ${#all_json[@]} -eq 1 ]]; then
        echo "${all_json[0]}"
    else
        # Merge all JSON objects: later values override earlier
        printf '%s\n' "${all_json[@]}" | jq -s 'reduce .[] as $item ({}; . * $item)' 2>/dev/null || echo "{}"
    fi
}

# =============================================================================
# VALIDATION
# =============================================================================

# Validate a single config value against schema
# Args: $1 = key, $2 = value, $3 = schema_file
# Returns: 0=OK, 1=warning, 2=error
# Outputs validation messages to stdout
nftban_config_validate_value() {
    local key="$1"
    local value="$2"
    local schema_file="${3:-$NFTBAN_SCHEMA_FILE}"

    local prop_def
    prop_def=$(nftban_schema_get_property "$key" "$schema_file")

    if [[ -z "$prop_def" ]]; then
        # Check if deprecated
        local deprecated
        deprecated=$(jq -r --arg key "$key" '.deprecated[$key] // empty' "$schema_file" 2>/dev/null || true)
        if [[ -n "$deprecated" ]]; then
            local msg
            msg=$(echo "$deprecated" | jq -r '.message // "This option is deprecated"' || echo "Deprecated")
            echo "DEPRECATED: $key - $msg"
            return 1
        fi

        # Check if renamed
        local renamed
        renamed=$(jq -r --arg key "$key" '.renamed[$key].renamed_to // empty' "$schema_file" 2>/dev/null || true)
        if [[ -n "$renamed" ]]; then
            echo "RENAMED: $key -> $renamed (update your config)"
            return 1
        fi

        # v1.238: custom feed keys (same pattern as the batch validator)
        if jq -e --arg key "$key" '(.patternProperties // {} | keys) | any(.[]; . as $re | $key | test($re))' "$schema_file" >/dev/null 2>&1; then
            return 0
        fi
        if [[ "$key" == FEED_* ]]; then
            echo "UNKNOWN: $key (not a feed setting; a feed key is FEED_<NAME>_ followed by one of: URL, ENABLED, CATEGORY, DESCRIPTION, INTERVAL, SIZE, FORMAT, MIN_INTERVAL, CONFIDENCE_MINIMUM, LIMIT, MAX_AGE)"
            return 1
        fi
        # Unknown key
        echo "UNKNOWN: $key (not in schema)"
        return 1
    fi

    # Type validation (reserved for future type checking)
    local prop_type
    # reserved for future type-checking validation
    # shellcheck disable=SC2034
    prop_type=$(echo "$prop_def" | jq -r '.type // "string"' || echo "string")

    # Enum validation
    local enum_values
    enum_values=$(echo "$prop_def" | jq -r '.enum // empty | @json' || true)
    if [[ -n "$enum_values" && "$enum_values" != "null" ]]; then
        if ! echo "$enum_values" | jq -e --arg val "$value" 'index($val) != null' >/dev/null 2>&1; then
            echo "INVALID: $key='$value' (must be one of: $(echo "$enum_values" | jq -r 'join(", ")' || true))"
            return 2
        fi
    fi

    # Pattern validation (for boolean_string, positive_integer, etc.)
    local ref_type
    ref_type=$(echo "$prop_def" | jq -r '."$ref" // empty' 2>/dev/null | sed 's|#/definitions/||' || true)

    case "$ref_type" in
        boolean_string)
            # Case-insensitive check for boolean values
            local lower_value="${value,,}"  # Bash 4+ lowercase
            if ! [[ "$lower_value" =~ ^(true|false|yes|no|1|0|on|off)$ ]]; then
                echo "INVALID: $key='$value' (must be true/false/yes/no/1/0/on/off)"
                return 2
            fi
            ;;
        positive_integer)
            if ! [[ "$value" =~ ^[0-9]+$ ]]; then
                echo "INVALID: $key='$value' (must be a positive integer)"
                return 2
            fi
            # Check min/max
            local min max
            min=$(echo "$prop_def" | jq -r '.minimum // empty' || true)
            max=$(echo "$prop_def" | jq -r '.maximum // empty' || true)
            if [[ -n "$min" && "$value" -lt "$min" ]]; then
                echo "INVALID: $key=$value (minimum is $min)"
                return 2
            fi
            if [[ -n "$max" && "$value" -gt "$max" ]]; then
                echo "INVALID: $key=$value (maximum is $max)"
                return 2
            fi
            ;;
        path)
            if [[ ! "$value" =~ ^/ ]]; then
                echo "INVALID: $key='$value' (must be an absolute path)"
                return 2
            fi
            ;;
    esac

    return 0
}

# Validate conditional requirements
# Args: $1 = effective config JSON, $2 = schema_file
# Returns: 0=OK, 1=warning, 2=error
# OPTIMIZED: Single jq call instead of ~5000 jq spawns
nftban_config_validate_conditionals() {
    local config_json="$1"
    local schema_file="${2:-$NFTBAN_SCHEMA_FILE}"

    # OPTIMIZED: Single jq call for all conditional validation
    # Was: ~1000 keys × 5 jq calls = ~5000 jq spawns causing timeout
    # Now: 1 jq call completing in <0.1 second
    local result
    result=$(jq -r --slurpfile schema "$schema_file" '
        # Normalize boolean values for comparison
        def normalize_bool:
            if type == "string" then
                (. | ascii_downcase) as $v |
                if ($v == "true" or $v == "yes" or $v == "1" or $v == "on") then "true"
                elif ($v == "false" or $v == "no" or $v == "0" or $v == "off") then "false"
                else .
                end
            elif type == "boolean" then
                if . then "true" else "false" end
            elif type == "number" then
                if . != 0 then "true" else "false" end
            else .
            end;

        . as $config |
        $schema[0].properties as $props |

        # Find all keys with required_when conditions
        [
            ($props | to_entries[]) |
            select(.value.required_when != null) |
            .key as $key |
            .value.required_when as $rw |
            $rw.key as $cond_key |
            ($rw.value | normalize_bool) as $cond_value |
            ($config[$cond_key] // "" | tostring | normalize_bool) as $actual_value |

            # Check if condition is met
            select($actual_value == $cond_value) |

            # Check if required key is missing or empty
            ($config[$key] // null) as $key_value |
            select($key_value == null or $key_value == "") |

            "MISSING: \($key) is required when \($cond_key)=\($rw.value)"
        ] |
        {
            messages: .,
            has_errors: (length > 0)
        }
    ' <<< "$config_json" 2>/dev/null) || result='{"messages":[],"has_errors":false}'

    local status=0

    # Output messages
    local msg
    while IFS= read -r msg; do
        [[ -n "$msg" ]] && echo "$msg" && status=2
    done < <(echo "$result" | jq -r '.messages[]? // empty')

    return $status
}

# Normalize boolean value
nftban_normalize_boolean() {
    local val="${1,,}"  # lowercase
    case "$val" in
        true|yes|1|on) echo "true" ;;
        false|no|0|off) echo "false" ;;
        *) echo "$val" ;;
    esac
}

# =============================================================================
# CONFIGTEST COMMAND
# =============================================================================

# Check all settings at once. Reads {"KEY": "value"} on stdin; prints the counts, the messages and, under
# "keys", each setting that is not plainly right (names only, no value). Used by nftban_configtest and by
# nftban_config_local_summary. Args: $1 = schema_file
nftban_config_check_keys() {
    # OPTIMIZED: Single jq call for batch validation
    # Was: ~1000 keys × 5 jq calls = ~5000 jq spawns causing 30+ second timeout
    # Now: 1 jq call completing in <1 second
    jq -c --slurpfile schema "${1:-$NFTBAN_SCHEMA_FILE}" '
        # The type rules of nftban_config_validate_value. They do not change the counts: configtest
        # does not judge them. An empty value, or one built from another setting, is not judged.
        def type_ok($p): tostring | . as $v | (($p["$ref"] // "") | sub("^#/definitions/"; "")) as $t |
            if $v == "" or ($v | contains("$")) then true
            elif $t == "boolean_string" then $v | ascii_downcase | test("^(true|false|yes|no|1|0|on|off)$")
            elif $t == "positive_integer" then ($v | test("^[0-9]+$"))
                and ($v | tonumber | . >= ($p.minimum // .) and . <= ($p.maximum // .))
            elif $t == "path" then $v | startswith("/")
            else true end;
        . as $config |
        $schema[0] as $s |
        ($config | keys) as $config_keys |
        ($s.properties // {}) as $props |
        ($s.deprecated // {}) as $deprecated |
        ($s.renamed // {}) as $renamed |
        ($s.patternProperties // {} | keys) as $patterns |

        [
            $config_keys[] | . as $key |
            select(startswith("_") | not) |
            $config[$key] as $value |

            if $props[$key] then
                $props[$key] as $prop |
                # v1.238: a property marked deprecated is reported, not counted OK
                # (13 of 14 deprecated properties read OK before; doctor already flagged them).
                # v1.241 row 1127: deprecation_level "notice" (LOGIN_MODE) is reported but does
                # not change the result or the exit code: a kept old config must not fail the
                # `nftban update` preflight (PF6 treats any non-zero validate rc as FAIL).
                if ($prop.deprecated // false) and ($prop.deprecation_level // "") == "notice" then
                    {key: $key, status: "notice", msg: "DEPRECATED: \($key) - \($prop.deprecation_notice // $prop.description // "This option is deprecated") (notice only; does not change the result)"}
                elif ($prop.deprecated // false) then
                    {key: $key, status: "warning", msg: "DEPRECATED: \($key) - \($prop.deprecation_notice // $prop.description // "This option is deprecated")"}
                elif ($prop.enum // null) then
                    if ($prop.enum | index($value)) then
                        {key: $key, status: "ok", value: $value}
                    # v1.241 (owner 2026-12-20): invalid_level "notice" (LOGIN_ACTION_MODE) reports an
                    # out-of-enum value without changing the result or rc (PF6 stays PASS); the
                    # runtime has a safe fallback for it, named in invalid_notice.
                    elif ($prop.invalid_level // "") == "notice" then
                        {key: $key, status: "notice", msg: "NOTICE: \($key)=\($value) is invalid (must be one of: \($prop.enum | join(", "))) - \($prop.invalid_notice // "the default applies") (notice only; does not change the result)"}
                    else
                        {key: $key, status: "error", msg: "INVALID: \($key)=\($value) (must be one of: \($prop.enum | join(", ")))"}
                    end
                else
                    {key: $key, status: "ok", value: $value, bad_type: ($value | type_ok($prop) | not)}
                end
            elif $deprecated[$key] then
                {key: $key, status: "warning", msg: "DEPRECATED: \($key) - \($deprecated[$key].message // "This option is deprecated")"}
            elif $renamed[$key] then
                {key: $key, status: "warning", msg: "RENAMED: \($key) -> \($renamed[$key].renamed_to) (update your config)"}
            # v1.238: custom feeds (FEED_<NAME>_<suffix read by nftban-core / the feeds CLI>)
            elif any($patterns[]; . as $re | $key | test($re)) then
                {key: $key, status: "ok", value: $value}
            elif ($key | startswith("FEED_")) then
                {key: $key, status: "unknown", msg: "UNKNOWN: \($key) (not a feed setting; a feed key is FEED_<NAME>_ followed by one of: URL, ENABLED, CATEGORY, DESCRIPTION, INTERVAL, SIZE, FORMAT, MIN_INTERVAL, CONFIDENCE_MINIMUM, LIMIT, MAX_AGE)"}
            else
                {key: $key, status: "unknown", msg: "UNKNOWN: \($key) (not in schema)"}
            end
        ] |
        {
            validated: (map(select(.status == "ok" or .status == "error" or .status == "warning" or .status == "notice")) | length),
            errors: (map(select(.status == "error")) | length),
            warnings: (map(select(.status == "warning" or .status == "unknown")) | length),
            notices: (map(select(.status == "notice")) | length),
            messages: (map(select(.msg) | .msg)),
            keys: map(select(.status != "ok" or .bad_type) | {key, status: (if .bad_type then "bad_type"
                elif .status == "notice" and (.msg | startswith("DEPRECATED:")) then "kept" else .status end)})
        }
    ' 2>/dev/null
}

# Main configtest function
# Returns: 0=OK, 1=warnings, 2=errors
nftban_configtest() {
    # shellcheck disable=SC2034  # verbose reserved for future use
    local verbose="${1:-0}"
    local json_output="${2:-0}"
    local schema_file="${3:-$NFTBAN_SCHEMA_FILE}"

    local errors=0
    local warnings=0
    local notices=0
    local skipped=0
    local validated=0
    local messages=()

    # Check schema exists
    if [[ ! -f "$schema_file" ]]; then
        echo "ERROR: Schema file not found: $schema_file" >&2
        return $CONFIG_CRITICAL
    fi

    # Detect runtime environment
    local suricata_status="not detected"
    declare -F nftban_suricata_binary >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/suricata_binary.sh" 2>/dev/null || true
    if nftban_detect_suricata; then
        suricata_status="running"
    elif nftban_suricata_binary >/dev/null 2>&1; then
        suricata_status="installed (not running)"
    fi

    # Get effective modes
    local portscan_mode ddos_mode login_mode
    portscan_mode=$(nftban_get_effective_mode "portscan")
    ddos_mode=$(nftban_get_effective_mode "ddos")
    login_mode=$(nftban_get_effective_mode "login")

    # Load effective config
    local effective_config
    effective_config=$(nftban_config_load_effective)

    if [[ -z "$effective_config" || "$effective_config" == "{}" ]]; then
        echo "ERROR: Could not load configuration" >&2
        return $CONFIG_CRITICAL
    fi

    # v1.241 (UX-VALIDATE-PASS-WITHOUT-SCOPE-DISCLOSURE): a file that is not a KEY=VALUE
    # subject is refused by the parser (UNSUPPORTED_FORMAT) and contributes no keys, so its
    # content is not checked. Count those files so the summary and RESULT state the scope.
    local -a unchecked_files=()
    local _cf
    while IFS= read -r _cf; do
        [[ -r "$_cf" ]] || continue
        _nftban_config_is_simple_assignment_subject "$_cf" || unchecked_files+=("$_cf")
    done < <(_nftban_config_effective_files)
    local unchecked=${#unchecked_files[@]}

    local validation_result
    validation_result=$(nftban_config_check_keys "$schema_file" <<< "$effective_config") || validation_result='{"validated":0,"errors":0,"warnings":0,"notices":0,"messages":[]}'

    # Parse batch results
    validated=$(echo "$validation_result" | jq -r '.validated // 0')
    errors=$(echo "$validation_result" | jq -r '.errors // 0')
    warnings=$(echo "$validation_result" | jq -r '.warnings // 0')
    notices=$(echo "$validation_result" | jq -r '.notices // 0')

    # Collect messages
    while IFS= read -r msg; do
        [[ -n "$msg" ]] && messages+=("$msg")
    done < <(echo "$validation_result" | jq -r '.messages[]? // empty')

    # Validate conditional requirements
    local cond_result
    cond_result=$(nftban_config_validate_conditionals "$effective_config" "$schema_file") || true

    if [[ -n "$cond_result" ]]; then
        while IFS= read -r line; do
            messages+=("$line")
            if [[ "$line" == "MISSING:"* ]]; then
                # v1.19.20 FIX
                ((errors++)) || true
            fi
        done <<< "$cond_result"
    fi

    # Output results
    if [[ $json_output -eq 1 ]]; then
        jq -n \
            --argjson errors "$errors" \
            --argjson warnings "$warnings" \
            --argjson notices "$notices" \
            --argjson validated "$validated" \
            --argjson skipped "$skipped" \
            --argjson unchecked "$(printf '%s\n' "${unchecked_files[@]}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            --arg suricata "$suricata_status" \
            --arg portscan_mode "$portscan_mode" \
            --arg ddos_mode "$ddos_mode" \
            --arg login_mode "$login_mode" \
            --argjson messages "$(printf '%s\n' "${messages[@]}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            '{
                status: (if $errors > 0 then "error" elif $warnings > 0 then "warning" else "ok" end),
                runtime: {
                    suricata: $suricata,
                    modes: { portscan: $portscan_mode, ddos: $ddos_mode, login: $login_mode }
                },
                stats: { validated: $validated, skipped: $skipped, errors: $errors, warnings: $warnings, notices: $notices,
                         files_not_checked: ($unchecked | length) },
                files_not_checked: $unchecked,
                messages: $messages
            }'
    else
        echo ""
        echo "NFTBan Configuration Test"
        echo "========================="
        echo ""

        # Runtime status
        echo "[RUNTIME DETECTION]"
        echo "  Suricata: $suricata_status"
        echo ""

        # Module modes
        echo "[MODULE STATUS]"
        echo "  portscan: MODE=$portscan_mode"
        echo "  ddos:     MODE=$ddos_mode"
        # v1.241 row 1127: LOGIN_MODE is deprecated; it scopes only keys of the legacy monitor.
        echo "  login:    MODE=$login_mode (LOGIN_MODE deprecated: scopes the legacy 'nftban login run' keys only)"
        echo ""

        # Messages
        if [[ ${#messages[@]} -gt 0 ]]; then
            echo "[VALIDATION RESULTS]"
            for msg in "${messages[@]}"; do
                case "$msg" in
                    "ERROR:"*|"INVALID:"*|"MISSING:"*)
                        echo -e "  \033[0;31m$msg\033[0m"
                        ;;
                    "DEPRECATED:"*|"RENAMED:"*|"UNKNOWN:"*)
                        echo -e "  \033[0;33m$msg\033[0m"
                        ;;
                    "OK:"*)
                        echo -e "  \033[0;32m$msg\033[0m"
                        ;;
                    "SKIPPED:"*)
                        echo -e "  \033[0;90m$msg\033[0m"
                        ;;
                    *)
                        echo "  $msg"
                        ;;
                esac
            done
            echo ""
        fi

        # Summary
        echo "[SUMMARY]"
        echo "  Keys validated: $validated"
        echo "  Keys skipped:   $skipped (inactive mode)"
        echo "  Errors:         $errors"
        echo "  Warnings:       $warnings"
        if [[ $notices -gt 0 ]]; then
            echo "  Notices:        $notices (deprecated keys that do not change the result)"
        fi
        echo "  Files not checked: $unchecked (not KEY=VALUE format)"
        local _uf
        for _uf in "${unchecked_files[@]}"; do
            echo "    - $_uf"
        done
        echo ""

        # Scope: RESULT covers the KEY=VALUE files only; name the unchecked count.
        local _scope=""
        [[ $unchecked -gt 0 ]] && _scope=" (scope: KEY=VALUE files; $unchecked file(s) not checked)"
        if [[ $errors -gt 0 ]]; then
            echo -e "\033[0;31mRESULT: FAIL ($errors errors)${_scope}\033[0m"
        elif [[ $warnings -gt 0 ]]; then
            echo -e "\033[0;33mRESULT: PASS with $warnings warnings${_scope}\033[0m"
        else
            echo -e "\033[0;32mRESULT: PASS${_scope}\033[0m"
        fi
    fi

    # Return appropriate exit code
    if [[ $errors -gt 0 ]]; then
        return $CONFIG_ERROR
    elif [[ $warnings -gt 0 ]]; then
        return $CONFIG_WARNING
    fi
    return $CONFIG_OK
}

# =============================================================================
# CONFIGAUDIT COMMAND
# =============================================================================

# Save current schema state for drift detection
nftban_config_save_state() {
    local schema_file="${1:-$NFTBAN_SCHEMA_FILE}"
    local state_file="${2:-$NFTBAN_CONFIG_STATE_FILE}"

    local state_dir
    state_dir=$(dirname "$state_file")
    mkdir -p "$state_dir" 2>/dev/null || return 1

    local schema_version
    schema_version=$(jq -r '.metadata.schema_version // 1' "$schema_file" 2>/dev/null)

    local known_keys
    known_keys=$(nftban_schema_get_keys "$schema_file" | jq -R -s 'split("\n") | map(select(. != ""))')

    # Use shared library if available, otherwise fallback
    local timestamp
    if declare -f nftban_timestamp_local &>/dev/null; then
        timestamp=$(nftban_timestamp_local)
    else
        timestamp=$(date -Iseconds)
    fi

    jq -n \
        --argjson schema_version "$schema_version" \
        --argjson known_keys "$known_keys" \
        --arg timestamp "$timestamp" \
        --arg nftban_version "${NFTBAN_VERSION:-unknown}" \
        '{
            schema_version: $schema_version,
            known_keys: $known_keys,
            saved_at: $timestamp,
            nftban_version: $nftban_version
        }' > "$state_file"
}

# Detect new keys since last state
nftban_config_detect_new_keys() {
    local schema_file="${1:-$NFTBAN_SCHEMA_FILE}"
    local state_file="${2:-$NFTBAN_CONFIG_STATE_FILE}"

    if [[ ! -f "$state_file" ]]; then
        echo "[]"
        return 0
    fi

    local current_keys old_keys
    current_keys=$(nftban_schema_get_keys "$schema_file" | jq -R -s 'split("\n") | map(select(. != ""))')
    old_keys=$(jq -r '.known_keys' "$state_file" 2>/dev/null)

    # Find keys in current but not in old
    echo "$current_keys" "$old_keys" | jq -s '.[0] - .[1]'
}

# Main configaudit function
nftban_configaudit() {
    local json_output="${1:-0}"
    local schema_file="${2:-$NFTBAN_SCHEMA_FILE}"
    local state_file="${3:-$NFTBAN_CONFIG_STATE_FILE}"
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"

    # 1. Load configs
    local defaults_json local_json

    if [[ -f "$config_dir/nftban.conf" ]]; then
        defaults_json=$(nftban_config_parse_to_json "$config_dir/nftban.conf")
    else
        defaults_json="{}"
    fi

    if [[ -f "$config_dir/nftban.conf.local" ]]; then
        local_json=$(nftban_config_parse_to_json "$config_dir/nftban.conf.local")
    else
        local_json="{}"
    fi

    # 2. Find overridden keys (in .local)
    local overridden_keys=()
    local local_keys
    local_keys=$(echo "$local_json" | jq -r 'keys[]' 2>/dev/null)

    while IFS= read -r key; do
        [[ -z "$key" ]] && continue
        local local_val default_val
        local_val=$(echo "$local_json" | jq -r --arg k "$key" '.[$k]')
        default_val=$(echo "$defaults_json" | jq -r --arg k "$key" '.[$k] // empty')

        if [[ "$local_val" != "$default_val" ]]; then
            overridden_keys+=("$key: '$default_val' -> '$local_val'")
        fi
    done <<< "$local_keys"

    # 3. Find unknown/deprecated keys in .local
    local unknown_keys=()
    local deprecated_keys=()
    local renamed_keys=()

    while IFS= read -r key; do
        [[ -z "$key" ]] && continue

        local prop_def
        prop_def=$(nftban_schema_get_property "$key" "$schema_file")

        if [[ -z "$prop_def" ]]; then
            # Check deprecated
            local deprecated
            deprecated=$(jq -r --arg key "$key" '.deprecated[$key] // empty' "$schema_file" 2>/dev/null)
            if [[ -n "$deprecated" ]]; then
                deprecated_keys+=("$key")
                continue
            fi

            # Check renamed
            local renamed_to
            renamed_to=$(jq -r --arg key "$key" '.renamed[$key].renamed_to // empty' "$schema_file" 2>/dev/null)
            if [[ -n "$renamed_to" ]]; then
                renamed_keys+=("$key -> $renamed_to")
                continue
            fi

            unknown_keys+=("$key")
        fi
    done <<< "$local_keys"

    # 4. Find new keys since last upgrade
    local new_keys=()
    if [[ -f "$state_file" ]]; then
        local new_keys_json
        new_keys_json=$(nftban_config_detect_new_keys "$schema_file" "$state_file")

        while IFS= read -r key; do
            [[ -z "$key" || "$key" == "null" ]] && continue
            local introduced
            introduced=$(jq -r --arg k "$key" '.properties[$k].introduced_in // "unknown"' "$schema_file" 2>/dev/null)
            new_keys+=("$key (introduced in v$introduced)")
        done < <(echo "$new_keys_json" | jq -r '.[]')
    fi

    # 5. Find defaults not overridden (for transparency)
    local defaults_in_effect=()
    local all_defaults_keys
    all_defaults_keys=$(echo "$defaults_json" | jq -r 'keys[]' 2>/dev/null)

    while IFS= read -r key; do
        [[ -z "$key" ]] && continue
        local in_local
        in_local=$(echo "$local_json" | jq -r --arg k "$key" 'has($k)')

        if [[ "$in_local" != "true" ]]; then
            local val
            val=$(echo "$defaults_json" | jq -r --arg k "$key" '.[$k]')
            defaults_in_effect+=("$key=$val")
        fi
    done <<< "$all_defaults_keys"

    # Output
    if [[ $json_output -eq 1 ]]; then
        jq -n \
            --argjson overridden "$(printf '%s\n' "${overridden_keys[@]:-}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            --argjson unknown "$(printf '%s\n' "${unknown_keys[@]:-}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            --argjson deprecated "$(printf '%s\n' "${deprecated_keys[@]:-}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            --argjson renamed "$(printf '%s\n' "${renamed_keys[@]:-}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            --argjson new_keys "$(printf '%s\n' "${new_keys[@]:-}" | jq -R -s 'split("\n") | map(select(. != ""))')" \
            '{
                overridden: $overridden,
                unknown: $unknown,
                deprecated: $deprecated,
                renamed: $renamed,
                new_since_upgrade: $new_keys
            }'
    else
        echo ""
        echo "NFTBan Configuration Audit"
        echo "=========================="
        echo ""

        echo "OVERRIDDEN IN .local (${#overridden_keys[@]} keys):"
        if [[ ${#overridden_keys[@]} -gt 0 ]]; then
            for item in "${overridden_keys[@]}"; do
                echo "  - $item"
            done
        else
            echo "  (none)"
        fi
        echo ""

        if [[ ${#unknown_keys[@]} -gt 0 ]]; then
            echo -e "\033[0;33mUNKNOWN KEYS in .local (${#unknown_keys[@]}):\033[0m"
            for item in "${unknown_keys[@]}"; do
                echo "  - $item"
            done
            echo ""
        fi

        if [[ ${#deprecated_keys[@]} -gt 0 ]]; then
            echo -e "\033[0;33mDEPRECATED KEYS in .local (${#deprecated_keys[@]}):\033[0m"
            for item in "${deprecated_keys[@]}"; do
                local msg
                msg=$(jq -r --arg k "$item" '.deprecated[$k].message // "Deprecated"' "$schema_file" 2>/dev/null)
                echo "  - $item: $msg"
            done
            echo ""
        fi

        if [[ ${#renamed_keys[@]} -gt 0 ]]; then
            echo -e "\033[0;33mRENAMED KEYS in .local (${#renamed_keys[@]}):\033[0m"
            for item in "${renamed_keys[@]}"; do
                echo "  - $item"
            done
            echo ""
        fi

        if [[ ${#new_keys[@]} -gt 0 ]]; then
            echo -e "\033[0;36mNEW KEYS since last upgrade (${#new_keys[@]}):\033[0m"
            for item in "${new_keys[@]}"; do
                echo "  - $item"
            done
            echo ""
        fi

        echo "DEFAULTS IN EFFECT (not overridden): ${#defaults_in_effect[@]} keys"
        echo "  (run with --verbose to see all)"
    fi
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f nftban_detect_suricata
export -f nftban_get_effective_mode
export -f nftban_is_config_active
export -f nftban_is_key_active
export -f nftban_schema_load
export -f nftban_schema_get_property
export -f nftban_schema_get_keys
export -f nftban_schema_get_deprecated
export -f nftban_schema_get_renamed
export -f nftban_config_parse_to_json
export -f nftban_config_merge_json
export -f nftban_config_load_merged
export -f nftban_config_load_effective
export -f nftban_config_validate_value
export -f nftban_config_validate_conditionals
export -f nftban_normalize_boolean
export -f nftban_configtest
export -f nftban_config_save_state
export -f nftban_config_detect_new_keys
export -f nftban_configaudit
