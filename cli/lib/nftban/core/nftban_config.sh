#!/usr/bin/env bash
# =============================================================================
# NFTBan - Configuration Management
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Unified configuration file management with .conf.local override support
#
# meta:name="nftban_config"
# meta:type="core"
# meta:header="Configuration Management"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="Read and write configuration files with .conf.local override support"
# meta:input="Configuration module name (portscan, ddos, etc.)"
# meta:output="Merged configuration or write status"
# meta:depends="nftban_file_ops.sh"
# meta:created_date="2025-11-15"
# meta:updated_date="2026-01-22"
#
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_CONFD_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# =============================================================================
# SOURCE GUARD - prevent re-sourcing
# =============================================================================
[[ -n "${_NFTBAN_CONFIG_SH_LOADED:-}" ]] && return 0
readonly _NFTBAN_CONFIG_SH_LOADED=1

# =============================================================================
# CONFIGURATION
# =============================================================================
# NOTE: NFTBAN_CONFIG_DIR is defined as readonly in /etc/nftban/nftban.conf
# Only set defaults here if not already defined (for standalone testing)

if [[ -z "${NFTBAN_CONFIG_DIR:-}" ]]; then
    readonly NFTBAN_CONFIG_DIR="/etc/nftban"
fi
if [[ -z "${NFTBAN_CONFD_DIR:-}" ]]; then
    readonly NFTBAN_CONFD_DIR="/etc/nftban/conf.d"
fi
readonly NFTBAN_LOCAL_CONF="${NFTBAN_LOCAL_CONF:-${NFTBAN_CONFIG_DIR}/nftban.conf.local}"

# _nftban_local_conf_own FILE — give FILE the fhs-spec mode of /etc/nftban "*.local"
# (build/fhs-spec.yaml file_permissions: 0640 root:nftban). Every writer below builds a
# temp file as root and mv's it over nftban.conf.local; mv keeps the temp's root:root, so
# User=nftban readers (BotScan's BOTSCAN_ACTION_MODE resolver since #1550) could not read
# the file → "BotScan enforcement paused" (v1.239.1 B1, v1.239.0 RC R1/R2). Applied to the
# temp file BEFORE the mv, so the final file never exists with the wrong group.
_nftban_local_conf_own() {
    local f="$1" ok=true
    chmod 0640 "$f" 2>/dev/null || ok=false
    chgrp nftban "$f" 2>/dev/null || ok=false
    [[ "$ok" == true ]] || echo "WARNING: could not set 0640 root:nftban on $f; nftban services (BotScan) may not be able to read it. Check: ls -l $f" >&2
    return 0
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

# The shared key/value writer, beside this file. A process that only got the exported functions
# loads it from the installed directory.
# shellcheck source=/usr/lib/nftban/lib/nftban_config_kv.sh
source "${BASH_SOURCE[0]%/*}/../lib/nftban_config_kv.sh" 2>/dev/null || true
_nftban_config_kv_ready() {
    declare -F nftban_kv_value_ok nftban_kv_quote nftban_kv_unquote nftban_config_kv_set >/dev/null 2>&1 && return 0
    # shellcheck source=/usr/lib/nftban/lib/nftban_config_kv.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_config_kv.sh"
}

# _nftban_config_plain TEXT: the value of the right side TEXT of KEY=... Values that
# nftban_kv_quote wrote in another form than "VALUE" are read back with nftban_kv_unquote.
_nftban_config_plain() {
    local value="$1"
    if [[ "$value" == \'* || "$value" == \"*\\* ]] && _nftban_config_kv_ready 2>/dev/null; then
        nftban_kv_unquote "$value"
        return 0
    fi
    value="${value#\"}"
    printf '%s' "${value%\"}"
}

# _nftban_local_conf_publish TEMP: put TEMP in the place of nftban.conf.local. A file that the
# shell cannot read is refused (every reader would skip it) and the current file stays.
_nftban_local_conf_publish() {
    if ! bash -n "$1" 2>/dev/null; then
        rm -f -- "$1"
        echo "ERROR: $NFTBAN_LOCAL_CONF has a line that the shell cannot read (see: bash -n $NFTBAN_LOCAL_CONF); nothing was changed" >&2
        return 1
    fi
    _nftban_local_conf_own "$1"
    mv -f "$1" "$NFTBAN_LOCAL_CONF"
}

# =============================================================================
# INI PARSER - Parse INI-style config files with [section] headers
# =============================================================================
# Exports variables as: NFTBAN_<SECTION>_<KEY>=value
# Example: [global] mode=strict → NFTBAN_GLOBAL_MODE=strict

nftban_config_is_ini() {
    # Check if file is INI format (has [section] headers)
    # Args: $1 = file path
    # Returns: 0 if INI, 1 if not
    local file="$1"
    [[ -f "$file" ]] && grep -q '^\[' "$file" 2>/dev/null
}

nftban_config_parse_ini() {
    # Parse INI-style config file and export as NFTBAN_<SECTION>_<KEY> variables
    # Args: $1 = file path, $2 = optional prefix (default: NFTBAN)
    # Output: Exports variables to current shell

    local file="$1"
    local prefix="${2:-NFTBAN}"
    local section="GLOBAL"

    [[ ! -f "$file" ]] && return 1

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Trim whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"

        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^[#\;] ]] && continue

        # Section header: [section_name]
        if [[ "$line" =~ ^\[([^\]]+)\]$ ]]; then
            section="${BASH_REMATCH[1]}"
            # Normalize: uppercase, replace - with _
            section="${section^^}"
            section="${section//-/_}"
            continue
        fi

        # Key-value pair: key = value
        if [[ "$line" =~ ^([^=]+)=(.*)$ ]]; then
            local key="${BASH_REMATCH[1]}"
            local value="${BASH_REMATCH[2]}"

            # Trim whitespace from key and value
            key="${key#"${key%%[![:space:]]*}"}"
            key="${key%"${key##*[![:space:]]}"}"
            value="${value#"${value%%[![:space:]]*}"}"
            value="${value%"${value##*[![:space:]]}"}"

            # Remove surrounding quotes from value
            value="${value#\"}"
            value="${value%\"}"
            value="${value#\'}"
            value="${value%\'}"

            # Normalize key: uppercase, replace - with _
            key="${key^^}"
            key="${key//-/_}"

            # Export variable (declare -gx creates global exported variable)
            local varname="${prefix}_${section}_${key}"
            declare -gx "$varname=$value"
        fi
    done < "$file"
}

nftban_config_load() {
    # Auto-detect config format and load appropriately
    # Args: $1 = file path
    # Returns: 0 on success, 1 on failure

    local file="$1"

    [[ ! -f "$file" ]] && return 1

    if nftban_config_is_ini "$file"; then
        # INI format - use parser
        nftban_config_parse_ini "$file"
    else
        # Bash format - source it
        # config file path determined by format detection
        # shellcheck disable=SC1090
        source "$file" || true
    fi
}

nftban_config_parse_file() {
    # Parse a config file and extract KEY=VALUE pairs
    # Args: $1 = file path
    # Output: KEY=VALUE lines (one per line)

    local file="$1"

    [[ ! -f "$file" ]] && return 0

    # Extract lines that look like KEY="VALUE" or KEY=VALUE
    # Skip comments and empty lines
    grep -E '^[A-Z_][A-Z0-9_]*=' "$file" 2>/dev/null || true
}

nftban_config_get_value() {
    # Get a specific config value from a file
    # Args: $1 = file path, $2 = key name
    # Output: value (without quotes)

    local file="$1"
    local key="$2"

    [[ ! -f "$file" ]] && return 0

    local line
    line=$(grep -E "^${key}=" "$file" 2>/dev/null | tail -n1 || true)

    if [[ -n "$line" ]]; then
        # Extract value, remove quotes
        printf '%s\n' "$(_nftban_config_plain "${line#*=}")"
    fi
}

# =============================================================================
# MAIN FUNCTIONS
# =============================================================================

nftban_config_get_defaults() {
    # Get default configuration for a module
    # Args: $1 = module name (portscan, ddos, etc.)
    # Output: JSON object with all default config values

    local module="$1"
    local conf_file=""

    # Check for config in subdirectory structure (e.g., conf.d/portscan/main.conf)
    if [[ -f "${NFTBAN_CONFD_DIR}/${module}/main.conf" ]]; then
        conf_file="${NFTBAN_CONFD_DIR}/${module}/main.conf"
    # Fallback to flat file structure (e.g., conf.d/portscan.conf)
    elif [[ -f "${NFTBAN_CONFD_DIR}/${module}.conf" ]]; then
        conf_file="${NFTBAN_CONFD_DIR}/${module}.conf"
    else
        # V127 UX-1 item 1.9: emit plain ERROR to stderr (was: JSON to stdout).
        # Stream separation matters for operators scripting against `nftban config get`:
        # stdout = data, stderr = diagnostics. Returns 1 (unchanged) for nonzero rc.
        # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.9)
        echo "ERROR: Configuration file not found for module: ${module}" >&2
        echo "       Searched: ${NFTBAN_CONFD_DIR}/${module}/main.conf and ${NFTBAN_CONFD_DIR}/${module}.conf" >&2
        return 1
    fi

    # Parse config file and build JSON
    local json="{"
    local first=true

    while IFS='=' read -r key value; do
        [[ -z "$key" ]] && continue

        # Remove quotes from value
        value="${value#\"}"
        value="${value%\"}"

        # Escape JSON special characters
        value="${value//\\/\\\\}"
        value="${value//\"/\\\"}"

        if [[ "$first" == true ]]; then
            first=false
        else
            json+=","
        fi

        json+="\"${key}\": \"${value}\""
    done < <(nftban_config_parse_file "$conf_file")

    json+="}"
    echo "$json"
}

nftban_config_get_overrides() {
    # Get override configuration for a module from .conf.local
    # Args: $1 = module name (portscan, ddos, etc.)
    # Output: JSON object with override config values

    local module="$1"

    if [[ ! -f "$NFTBAN_LOCAL_CONF" ]]; then
        echo "{}"
        return 0
    fi

    # Find section for this module in .conf.local
    # Format: # --- MODULE_NAME Configuration ---
    local section_marker="# --- ${module^^} Configuration ---"
    local in_section=false
    local json="{"
    local first=true

    while IFS= read -r line; do
        # Check if we're entering the section
        if [[ "$line" == *"$section_marker"* ]]; then
            in_section=true
            continue
        fi

        # Check if we're leaving the section (next section marker or EOF)
        if [[ "$in_section" == true ]] && [[ "$line" == "# --- "* ]] && [[ "$line" != *"$section_marker"* ]]; then
            break
        fi

        # If in section, parse KEY=VALUE
        if [[ "$in_section" == true ]] && [[ "$line" =~ ^[A-Z_][A-Z0-9_]*=.* ]]; then
            local key="${line%%=*}"
            local value
            value=$(_nftban_config_plain "${line#*=}")

            # Escape JSON special characters
            value="${value//\\/\\\\}"
            value="${value//\"/\\\"}"

            if [[ "$first" == true ]]; then
                first=false
            else
                json+=","
            fi

            json+="\"${key}\": \"${value}\""
        fi
    done < "$NFTBAN_LOCAL_CONF"

    json+="}"
    echo "$json"
}

nftban_config_get_merged() {
    # Get merged configuration (defaults + overrides)
    # Args: $1 = module name, $2 = --json flag (optional)
    # Output: JSON object with merged config

    local module="$1"
    local json_mode="${2:-false}"

    # V127 UX-1 item 1.9: propagate errors from nftban_config_get_defaults instead of
    # swallowing them and emitting success-like JSON. If the inner function fails
    # (e.g., module not found), the stderr ERROR has already been emitted and we
    # return the same rc so the caller exits nonzero.
    # (Scope: AUDIT_190_LIFECYCLE/V127_FULL_UX_CORRECTION_UMBRELLA_SCOPE.md UX-1 item 1.9)
    local defaults overrides
    defaults=$(nftban_config_get_defaults "$module") || return $?
    overrides=$(nftban_config_get_overrides "$module")

    # Merge JSON objects (overrides take precedence) - use -c for compact output
    local merged
    # on standard input: the values can be secrets, and jq arguments are visible to local users
    merged=$(printf '%s\n%s\n' "$defaults" "$overrides" | jq -c -s '.[0] + .[1]')

    if [[ "$json_mode" == "--json" ]]; then
        echo "{\"success\": true, \"data\": {\"defaults\": $defaults, \"overrides\": $overrides, \"merged\": $merged}}"
    else
        echo "$merged"
    fi
}

# _nftban_config_value_is_secret KEY: 0 when the value of KEY must not be printed (classes of the
# schema and the shared redactor). When that cannot be decided the answer is 0.
_nftban_config_value_is_secret() {
    local rc=0
    if declare -F nftban_config_key_is_sensitive >/dev/null 2>&1; then
        nftban_config_key_is_sensitive "$1" || rc=$?
    else
        declare -F nftban_redact_key_is_credential >/dev/null 2>&1 \
            || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null || return 0
        nftban_redact_key_is_credential "$1" || rc=$?
    fi
    [[ $rc -ne 1 ]]
}

nftban_config_set() {
    # Set a configuration value in .conf.local
    # Args: $1 = module name, $2 = KEY=VALUE
    # Output: success/error message

    local module="$1"
    local key_value="$2"

    # Validate KEY=VALUE format
    if [[ ! "$key_value" =~ ^[A-Z_][A-Z0-9_]*= ]]; then
        echo "ERROR: Invalid format. Use KEY=VALUE"
        return 1
    fi

    local key="${key_value%%=*}"
    local value="${key_value#*=}"

    # Every value is stored so that the readers get it back unchanged, or is refused before the
    # file is touched. A secret is not printed.
    local shown="$value" rhs form=""
    _nftban_config_kv_ready || return 1
    if [[ -n "$value" ]] && _nftban_config_value_is_secret "$key"; then
        form="literal"
        shown="[REDACTED]"
    fi
    nftban_kv_value_ok "$key" "$value" "$form" || return 1
    rhs=$(nftban_kv_quote "$value")
    if [[ "$module" == *[[:cntrl:]]* ]]; then
        echo "ERROR: invalid module name; nothing was changed" >&2
        return 1
    fi

    # Ensure .conf.local exists
    # v1.59.1 TOCTOU: Atomic create — temp+chmod+mv (prevents window with wrong perms)
    if [[ ! -f "$NFTBAN_LOCAL_CONF" ]]; then
        {
            echo "# NFTBan Local Configuration Overrides"
            echo "# Auto-generated by nftban config command"
            echo ""
        } > "${NFTBAN_LOCAL_CONF}.tmp"
        _nftban_local_conf_own "${NFTBAN_LOCAL_CONF}.tmp"
        mv -f "${NFTBAN_LOCAL_CONF}.tmp" "$NFTBAN_LOCAL_CONF"
    fi

    local section_marker="# --- ${module^^} Configuration ---"
    local temp_file="${NFTBAN_LOCAL_CONF}.tmp"

    # Check if section exists
    if ! grep -q "$section_marker" "$NFTBAN_LOCAL_CONF" 2>/dev/null; then
        # Add new section at end
        {
            cat "$NFTBAN_LOCAL_CONF"
            echo ""
            echo "$section_marker"
            printf '%s\n' "${key}=${rhs}"
            echo ""
        } > "$temp_file"
        _nftban_local_conf_publish "$temp_file" || return 1
        echo "✓ Configuration saved: ${key}=${shown}"
        return 0
    fi

    # Section exists, update or add key
    local in_section=false
    local key_found=false

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Entering section
        if [[ "$line" == *"$section_marker"* ]]; then
            in_section=true
            echo "$line"
            continue
        fi

        # Leaving section
        if [[ "$in_section" == true ]] && [[ "$line" == "# --- "* ]] && [[ "$line" != *"$section_marker"* ]]; then
            # If key wasn't found, add it before leaving section
            if [[ "$key_found" == false ]]; then
                printf '%s\n' "${key}=${rhs}"
            fi
            in_section=false
            echo "$line"
            continue
        fi

        # In section, check if this is our key
        if [[ "$in_section" == true ]] && [[ "$line" =~ ^${key}= ]]; then
            printf '%s\n' "${key}=${rhs}"
            key_found=true
            continue
        fi

        echo "$line"
    done < "$NFTBAN_LOCAL_CONF" > "$temp_file"

    # If we reached EOF while in section and key not found, add it
    if [[ "$in_section" == true ]] && [[ "$key_found" == false ]]; then
        printf '%s\n' "${key}=${rhs}"
        echo ""
    fi >> "$temp_file"

    _nftban_local_conf_publish "$temp_file" || return 1
    echo "✓ Configuration saved: ${key}=${shown}"
}

nftban_config_reset() {
    # Reset a configuration value (remove from .conf.local)
    # Args: $1 = module name, $2 = KEY
    # Output: success/error message

    local module="$1"
    local key="$2"

    if [[ ! -f "$NFTBAN_LOCAL_CONF" ]]; then
        echo "✓ No local overrides to reset"
        return 0
    fi

    local section_marker="# --- ${module^^} Configuration ---"
    local temp_file="${NFTBAN_LOCAL_CONF}.tmp"
    local in_section=false
    local key_found=false

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Entering section
        if [[ "$line" == *"$section_marker"* ]]; then
            in_section=true
            echo "$line"
            continue
        fi

        # Leaving section
        if [[ "$in_section" == true ]] && [[ "$line" == "# --- "* ]] && [[ "$line" != *"$section_marker"* ]]; then
            in_section=false
            echo "$line"
            continue
        fi

        # In section, skip our key
        if [[ "$in_section" == true ]] && [[ "$line" =~ ^${key}= ]]; then
            key_found=true
            continue
        fi

        echo "$line"
    done < "$NFTBAN_LOCAL_CONF" > "$temp_file"

    _nftban_local_conf_own "$temp_file"
    mv "$temp_file" "$NFTBAN_LOCAL_CONF"

    if [[ "$key_found" == true ]]; then
        echo "✓ Configuration reset: ${key} (using default value)"
    else
        echo "✓ Key not found in overrides: ${key}"
    fi
}

nftban_config_reset_all() {
    # Reset all configuration for a module (remove entire section from .conf.local)
    # Args: $1 = module name
    # Output: success/error message

    local module="$1"

    if [[ ! -f "$NFTBAN_LOCAL_CONF" ]]; then
        echo "✓ No local overrides to reset"
        return 0
    fi

    local section_marker="# --- ${module^^} Configuration ---"
    local temp_file="${NFTBAN_LOCAL_CONF}.tmp"
    local in_section=false

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Entering section - skip it
        if [[ "$line" == *"$section_marker"* ]]; then
            in_section=true
            continue
        fi

        # Leaving section
        if [[ "$in_section" == true ]] && [[ "$line" == "# --- "* ]] && [[ "$line" != *"$section_marker"* ]]; then
            in_section=false
            echo "$line"
            continue
        fi

        # Skip lines in section
        if [[ "$in_section" == true ]]; then
            continue
        fi

        echo "$line"
    done < "$NFTBAN_LOCAL_CONF" > "$temp_file"

    _nftban_local_conf_own "$temp_file"
    mv "$temp_file" "$NFTBAN_LOCAL_CONF"
    echo "✓ All ${module} configuration reset to defaults"
}

# =============================================================================
# SIMPLE CONFIG GET/SET (for global settings like GUI_MODE)
# =============================================================================

nftban_config_get() {
    # Get a global config value
    # Args: $1 = key name (e.g., NFTBAN_GUI_MODE)
    # Output: value (without quotes), or empty if not found
    # v1.19.0: Check .local override first, then fall back to base config (R12)

    local key="$1"
    local conf_file="${NFTBAN_CONFIG_DIR}/nftban.conf"
    local local_file="${NFTBAN_CONFIG_DIR}/nftban.conf.local"

    # Check .local override first (user overrides take precedence)
    if [[ -f "$local_file" ]]; then
        local local_val
        local_val=$(nftban_config_get_value "$local_file" "$key")
        if [[ -n "$local_val" ]]; then
            echo "$local_val"
            return 0
        fi
    fi

    # Fall back to main config file
    if [[ -f "$conf_file" ]]; then
        nftban_config_get_value "$conf_file" "$key"
        return 0
    fi

    # Default: return empty (false)
    echo ""
}

nftban_config_set_global() {
    # Set a global config value in nftban.conf.local (user overrides)
    # Package defaults in nftban.conf are NEVER modified by user operations
    # Args: $1 = key name, $2 = value

    local key="$1"
    local value="$2"
    local conf_file="${NFTBAN_CONFIG_DIR}/nftban.conf.local"
    _nftban_config_kv_ready || return 1
    nftban_kv_value_ok "$key" "$value" || return 1

    # Create config directory if needed
    mkdir -p "${NFTBAN_CONFIG_DIR}" || return 1

    # Create local override file if it doesn't exist
    if [[ ! -f "$conf_file" ]]; then
        cat > "$conf_file" << 'EOF'
# NFTBan Local Configuration Overrides
# User-changed values — survives package upgrades
# Package defaults are in nftban.conf (never edit directly)
EOF
        _nftban_local_conf_own "$conf_file"
    fi

    # Update or add the key
    nftban_config_kv_set "$conf_file" "$key" "$value" every
}

# =============================================================================
# EXPORTS
# =============================================================================

export -f _nftban_local_conf_own _nftban_local_conf_publish _nftban_config_plain _nftban_config_kv_ready
export -f nftban_config_get_defaults
export -f nftban_config_get_overrides
export -f nftban_config_get_merged
export -f nftban_config_set
export -f nftban_config_set_global
export -f nftban_config_reset
export -f nftban_config_reset_all
export -f nftban_config_get
