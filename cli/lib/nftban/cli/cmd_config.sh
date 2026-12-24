#!/usr/bin/env bash
# =============================================================================
# NFTBan - Config CLI Handler
# =============================================================================

# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Configuration management CLI interface
#
# meta:name="cmd_config"
# meta:type="cli"
# meta:header="Configuration CLI Handler"
# meta:version="1.51.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="CLI interface for configuration management with schema validation"
# meta:inventory.files=""
# meta:inventory.binaries="jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="user"
#
# meta:created_date="2025-11-15"
# meta:updated_date="2026-01-11"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# =============================================================================
# CONFIGURATION
# =============================================================================

: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"

# Load JSON helper for --json support
JSON_HELPER="${NFTBAN_LIB_DIR}/helpers/json_output.sh"
if [[ -f "$JSON_HELPER" ]]; then
    # shellcheck source=/dev/null
    source "$JSON_HELPER" || return 1
fi

# =============================================================================
# DEPENDENCIES
# =============================================================================

# Load config module
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_config.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_config.sh" || return 1
else
    echo "ERROR: Configuration module not found" >&2
    return 1
fi

# Load schema validation module
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_config_schema.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_config_schema.sh" || return 1
fi

# Load config doctor module (v1.51.0)
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_config_doctor.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/core/nftban_config_doctor.sh" || return 1
fi

# Load config local (read-only .conf.local diagnostics) module — CONFIG_LOCAL_RECOVERY IMPL-2
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_config_local.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/core/nftban_config_local.sh" || return 1
fi

# Load IPC library for reload verification
if [[ -f "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/lib/nft_ipc.sh" || return 1
fi

# =============================================================================
# USAGE
# =============================================================================

show_usage() {
    cat <<'EOF'
Usage: nftban config <command> [module] [options]

WHICH COMMAND ANSWERS WHICH QUESTION:
  config local doctor    Which of MY settings (*.conf.local) has a problem? file:line, key, class
                         (UNKNOWN_KEY / DEPRECATED_KEY / BAD_VALUE); values are never printed
  config validate        Does the whole effective configuration pass the schema? (rc 0 / 1)
  config show            What values are in effect? (all sources merged; the source file of
                         each value is not shown)
  config status          Is what the services loaded the same as what is on disk? (reload state)

INTEGRITY COMMANDS:
  validate [--verbose] [--json] [--quiet]
                                   Validate config values against schema (--quiet: no output,
                                   same exit code)
  audit [--json]                   Semantic override analysis (dead/stale/unapplied)
  diff [--kernel] [--json]         Value-level diff (base<>local, config<>kernel)
  doctor [--module M] [--json]     Full system integrity audit (config+kernel+runtime)

CONFIGURATION COMMANDS:
  show                             Show effective merged configuration
  get <module> [--json]            Get module configuration
  defaults <module> [--json]       Show module default values
  overrides <module> [--json]      Show module local overrides
  set <module> KEY=VALUE           Set override in .conf.local
  reset <module> KEY               Remove single override
  reset-all <module>               Remove all module overrides

LOCAL OVERRIDE DIAGNOSTICS (read-only):
  local list [--json]              Enumerate *.conf.local (path/base/sha256/size/mtime/syntax)
  local validate [--json]          bash -n syntax-check each *.conf.local (never sources)
  local doctor [--json]            Syntax + schema KEY=VALUE lint (OK/UNKNOWN_KEY/DEPRECATED_KEY/BAD_VALUE)

SERVICE COMMANDS:
  apply [module]                   Apply config to running services
  status                           Show config reload status

MODULES: portscan, ddos, login, geoip, geoban, botguard, suricata, feeds, trust

  health = "Is my system running correctly RIGHT NOW?" (services, processes, perms)
  doctor = "Is my system CONFIGURED correctly?" (config<>kernel<>runtime alignment)

EXAMPLES:
  nftban config validate              # Schema validation
  nftban config doctor                # Full system integrity audit
  nftban config doctor --module ddos  # Audit single module
  nftban config diff                  # Base vs local overrides
  nftban config diff --kernel         # Config vs kernel state
  nftban config get portscan --json   # Module config in JSON
  nftban config set portscan PORTSCAN_CLASSIC_MIN_PORTS=10
  nftban config apply portscan   # Apply to running service
  nftban config local list            # List operator *.conf.local overrides
  nftban config local doctor --json   # Lint overrides against schema (read-only)

EXIT CODES:
  0   Success — command completed and (if applicable) data emitted
  1   Generic failure — module/config not found, parse error, missing arg
  3   Sensitive-data redaction failed; no values were printed

EOF
}

# =============================================================================
# COMMAND HANDLERS
# =============================================================================

# v1.241 P1 (BUG-PRIVACY-CONFIG-CLI-PRINTS-CREDENTIAL-VALUES): get / defaults / overrides /
# show / diff print credential values as [REDACTED], classified by the ONE shared registry
# (core/nftban_config_schema.sh -> lib/nftban_redact.sh). Any classifier failure: nothing is
# printed, a [SECURITY][ERROR] line goes to stderr, rc 3.
_config_redaction_failed() {
    echo "Config values withheld: sensitive-data redaction failed"
    echo "[SECURITY][ERROR] config redaction unavailable" >&2
    return 3
}

nftban_cmd_config_get() {
    # Get merged configuration (defaults + overrides)
    local module="$1"
    shift || true

    local json_mode="false"
    if [[ "${1:-}" == "--json" ]]; then
        json_mode="--json"
    fi

    local out rc=0 red
    out=$(nftban_config_get_merged "$module" "$json_mode") || rc=$?
    [[ $rc -eq 0 ]] || return "$rc"
    if ! declare -F nftban_config_redact_json >/dev/null 2>&1; then
        _config_redaction_failed; return 3
    fi
    if [[ "$json_mode" == "--json" ]]; then
        red=$(nftban_config_redact_json "$out" .data.defaults .data.overrides .data.merged) || { _config_redaction_failed; return 3; }
    else
        red=$(nftban_config_redact_json "$out") || { _config_redaction_failed; return 3; }
    fi
    printf '%s\n' "$red"
}

nftban_cmd_config_defaults() {
    # Get default configuration only
    local module="$1"

    local defaults rc=0
    defaults=$(nftban_config_get_defaults "$module") || rc=$?
    [[ $rc -eq 0 ]] || return "$rc"
    if ! declare -F nftban_config_redact_json >/dev/null 2>&1; then
        _config_redaction_failed; return 3
    fi
    defaults=$(nftban_config_redact_json "$defaults") || { _config_redaction_failed; return 3; }

    if [[ "${2:-}" == "--json" ]]; then
        echo "{\"success\": true, \"data\": $defaults}"
    else
        echo "Default Configuration for: $module"
        echo "════════════════════════════════════════════════════════════"
        echo "$defaults" | jq -r 'to_entries[] | "\(.key)=\(.value)"' | sort
    fi
}

nftban_cmd_config_overrides() {
    # Get local overrides only
    local module="$1"

    local overrides
    overrides=$(nftban_config_get_overrides "$module")
    if ! declare -F nftban_config_redact_json >/dev/null 2>&1; then
        _config_redaction_failed; return 3
    fi
    overrides=$(nftban_config_redact_json "$overrides") || { _config_redaction_failed; return 3; }

    if [[ "${2:-}" == "--json" ]]; then
        echo "{\"success\": true, \"data\": $overrides}"
    else
        echo "Local Overrides for: $module"
        echo "════════════════════════════════════════════════════════════"
        if [[ "$overrides" == "{}" ]]; then
            echo "(No local overrides - using all defaults)"
        else
            echo "$overrides" | jq -r 'to_entries[] | "\(.key)=\(.value)"' | sort
        fi
    fi
}

nftban_cmd_config_set() {
    # Set a configuration value
    # KEY=VALUE, or for a password, key, token or secret: KEY --value-file FILE, KEY -
    local module="$1"
    local key_value="$2"

    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_secret.sh" || return 1
    if [[ "$key_value" != *=* ]]; then
        local src="" value
        case "${3:-}" in
            -)              src="-" ;;
            --value-file)   src="${4:-}" ;;
            --value-file=*) src="${3#*=}" ;;
        esac
        if [[ -z "$src" ]]; then
            echo "ERROR: Use KEY=VALUE, KEY --value-file FILE, or KEY - (hidden prompt or standard input)" >&2
            return 1
        fi
        nftban_secret_read value "$src" "$key_value" || return 1
        key_value="$key_value=$value"
    elif [[ -n "${key_value#*=}" ]] && _nftban_config_value_is_secret "${key_value%%=*}"; then
        nftban_secret_argv_warn "config set ${key_value%%=*}=VALUE" \
            "nftban config set $module ${key_value%%=*} - (hidden prompt or standard input), or --value-file FILE"
    fi

    nftban_config_set "$module" "$key_value" || return $?
    _config_login_mode_apply_hint "${key_value%%=*}"
}

# v1.241 row 1127 (owner 2026-12-20): LOGIN_MODE is deprecated. The write is still accepted (old
# automation keeps working), but nftband's LoginMon reads the same sources for every value
# (internal/loginmon/module.go Start), so there is nothing to apply; only the legacy
# `nftban login run` reads it.
_config_login_mode_apply_hint() {
    [[ "${1:-}" == LOGIN_MODE ]] || return 0
    echo "  NOTE: LOGIN_MODE is deprecated (v1.241). nftband reads the same sources for every"
    echo "  value, so this changes nothing it detects or bans; no restart is needed. Only the"
    echo "  legacy foreground monitor 'nftban login run' reads it. See: nftban login status"
    return 0
}

nftban_cmd_config_reset() {
    # Reset a single key
    local module="$1"
    local key="$2"

    nftban_config_reset "$module" "$key" || return $?
    _config_login_mode_apply_hint "$key"
}

nftban_cmd_config_reset_all() {
    # Reset all configuration for module
    local module="$1"

    nftban_config_reset_all "$module"
}

nftban_cmd_config_test() {
    # Validate configuration against schema
    local verbose=0
    local json_mode=0
    local quiet=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --verbose|-v) verbose=1 ;;
            --json) json_mode=1 ;;
            # v1.238: --quiet was accepted and ignored (nftban update preflight passes it).
            # It now suppresses the report; the exit code is the same for the same result.
            --quiet|-q) quiet=1 ;;
            *) ;;
        esac
        shift
    done

    # Check if schema module is loaded
    if ! command -v nftban_configtest >/dev/null 2>&1; then
        echo "ERROR: Schema validation module not available" >&2
        return 1
    fi

    if [[ $quiet -eq 1 ]]; then
        nftban_configtest 0 0 >/dev/null 2>&1
        return $?
    fi
    nftban_configtest "$verbose" "$json_mode"
}

nftban_cmd_config_audit() {
    # Audit configuration for drift, deprecated keys, etc.
    local json_mode=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) json_mode=1 ;;
            *) ;;
        esac
        shift
    done

    # Check if schema module is loaded
    if ! command -v nftban_configaudit >/dev/null 2>&1; then
        echo "ERROR: Schema validation module not available" >&2
        return 1
    fi

    nftban_configaudit "$json_mode"
}

nftban_cmd_config_show() {
    # Show effective merged configuration
    local json_mode="${1:-0}"

    # Check if schema module is loaded
    if ! command -v nftban_config_load_effective >/dev/null 2>&1; then
        echo "ERROR: Schema validation module not available" >&2
        return 1
    fi

    local effective
    effective=$(nftban_config_load_effective)

    # v1.227 MAIL-F3: redact credential VALUES. ONE classification drives both renders so
    # text and --json never diverge. Non-sensitive keys — including *_SINGLE_PASS (explicit
    # schema exemption) — render their real value.
    # v1.241 P1: the classifier is the shared registry (MaxMind keys, WEBHOOK_PASS/TOKEN
    # included). Missing or failing classifier = FAIL CLOSED: no values, rc 3. Never "[]".
    local _sensitive_keys="" _src=0
    if ! command -v nftban_config_sensitive_keys_json >/dev/null 2>&1; then
        _config_redaction_failed; return 3
    fi
    _sensitive_keys=$(nftban_config_sensitive_keys_json "$effective") || _src=$?
    if [[ $_src -ne 0 || -z "$_sensitive_keys" ]]; then
        _config_redaction_failed; return 3
    fi

    if [[ "$json_mode" == "--json" || "$json_mode" == "1" ]]; then
        echo "$effective" | jq --argjson s "$_sensitive_keys" \
            'with_entries(if (.key as $k | $s | index($k)) then .value = "[REDACTED]" else . end)'
    else
        echo "Effective Configuration (all sources merged)"
        echo "════════════════════════════════════════════════════════════"
        echo ""

        # OPTIMIZED: Single jq call, sorted alphabetically
        # Category grouping removed for performance (was causing 100+ jq calls)
        echo "$effective" | jq -r --argjson s "$_sensitive_keys" '
            to_entries | sort_by(.key) | .[] |
            "  \(.key)\("                                   "[0:35-(.key|length)]) = \((.key as $k | $s | index($k)) as $sec | if $sec then "[REDACTED]" else .value end)"
        '

        # v1.43.0 P3-35: Divergence explanation footer
        echo ""
        echo "────────────────────────────────────────────────────────"
        echo "NOTE: Config values above reflect files on disk."
        echo "The running nftables ruleset may differ if:"
        echo "  1. Config was changed but daemon not reloaded"
        echo "  2. Manual nft commands were run outside NFTBan"
        echo "  3. A health fix or rebuild is in progress"
        echo ""
        echo "To compare:  nftban config diff"
        echo "To reload:   nftban config reload"
        echo "To verify:   nftban validate"
    fi
}

# =============================================================================
# CONFIG RELOAD - Smart reload for all NFTBan services
# =============================================================================
# Module -> Service mapping (persistent daemons only)
declare -A _CONFIG_MODULE_SERVICE=(
    ["portscan"]="nftband"
    ["ddos"]="nftband"
    ["login"]="nftban-login-monitor"
    ["geoban"]="nftband"
    ["suricata"]="nftban-suricata"
    ["daemon"]="nftband"
)

# Services that support SIGHUP reload
declare -a _CONFIG_SIGHUP_SERVICES=(
    "nftband"
    "nftban-login-monitor"
    "nftban-suricata"
)

# Timer-based services (no reload needed - pick up config on next run)
declare -a _CONFIG_TIMER_SERVICES=(
    "feeds"
    "metrics"
    "zabbix"
    "geoip"
)

# Config tracking directory
readonly _CONFIG_TRACK_DIR="${NFTBAN_CONFIG_TRACK_DIR:-/run/nftban/config-loaded}"  # test seam: NFTBAN_CONFIG_TRACK_DIR

# Check if daemon supports IPC reload (returns config_hash in status)
# Returns: 0 if supports reload, 1 if not
_config_daemon_supports_reload() {
    local service="$1"
    # Only nftband has IPC socket
    [[ "$service" != "nftband" ]] && return 1

    # Check if daemon responds to status with config_hash
    # Use the helper function from nft_ipc.sh
    nft_ipc_supports_reload 2>/dev/null
}

# Request reload via IPC and verify
# Returns: 0 if reload confirmed, 1 if failed
_config_ipc_reload() {
    local service="$1"
    [[ "$service" != "nftband" ]] && return 1

    local response
    response=$(nft_ipc_reload 2>/dev/null) || return 1
    # v1.229.2 TRACK B: keep the payload so the caller can report the daemon's own
    # reload semantics instead of asserting unqualified success.
    _CONFIG_LAST_RELOAD_RESPONSE="$response"
    nft_ipc_success "$response"
}

# v1.229.2 TRACK B: true when the daemon reported that a restart may be needed for
# the change to take effect. Substring form matches the existing nft_ipc_success
# idiom in lib/nft_ipc.sh (no jq dependency).
_config_reload_restart_may_be_required() {
    [[ "${_CONFIG_LAST_RELOAD_RESPONSE:-}" == *'"restart_may_be_required":true'* ]]
}

_config_service_running() {
    systemctl is-active "${1}.service" &>/dev/null
}

_config_send_sighup() {
    local service="$1"
    local pid
    pid=$(systemctl show "${service}.service" -p MainPID --value 2>/dev/null)
    [[ -z "$pid" || "$pid" == "0" ]] && return 1
    kill -HUP "$pid" 2>/dev/null
}

_config_get_checksum() {
    # Get SHA256 checksum of config file
    local file="$1"
    if [[ -f "$file" ]]; then sha256sum "$file" 2>/dev/null | cut -d' ' -f1; else echo "missing"; fi
}

# _config_track_put <name> <value> — write one cache entry in _CONFIG_TRACK_DIR.
# v1.241 FS-RUN-ROOT (e): the directory is under /run/nftban, which the nftban service account
# owns, and this runs as root. The former fixed `<name>.tmp` was opened by name (`>` follows a
# planted symlink and truncates its target). Now: a random temp created with O_EXCL (noclobber)
# and written through that one open, then renamed over the entry (rename never follows a link).
# Same pattern as the #1754 PID-file fix (_nftban_health_fix_stale_pid_file).
# Names are relative: _config_save_loaded calls this from inside the verified directory, so a
# later swap of the directory's NAME does not redirect the writes.
_config_track_put() {
    local tmp=".${1}.$$.${RANDOM}${RANDOM}"
    if ( set -C; umask 022; printf '%s\n' "$2" > "./$tmp" ) 2>/dev/null && mv -f -- "./$tmp" "./$1" 2>/dev/null; then
        return 0
    fi
    rm -f -- "./$tmp" 2>/dev/null
    return 1
}

_config_save_loaded() {
    # Save checksums of currently loaded config (called after reload)
    # v1.241: the cache directory must be a real directory: a symlink (or another type) planted
    # at its name is refused, never written through.
    if [[ -L "$_CONFIG_TRACK_DIR" ]] || { [[ -e "$_CONFIG_TRACK_DIR" ]] && [[ ! -d "$_CONFIG_TRACK_DIR" ]]; }; then
        echo "  ⚠ $_CONFIG_TRACK_DIR is not a directory (symlink or other type): reload cache not written" >&2
        return 1
    fi
    mkdir -p "$_CONFIG_TRACK_DIR" || return 1
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}" id
    config_dir="$(cd -P -- "$config_dir" 2>/dev/null && pwd -P)" || config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    id="$(stat -c '%d:%i' -- "$_CONFIG_TRACK_DIR" 2>/dev/null)" || return 1
    [[ -L "$_CONFIG_TRACK_DIR" ]] && return 1
    # Work inside the directory: verify that the directory entered is the one checked (same
    # device:inode), so a swap of the name between the check and the cd is refused.
    (
        cd -P -- "$_CONFIG_TRACK_DIR" 2>/dev/null || exit 1
        [[ "$(stat -c '%d:%i' . 2>/dev/null)" == "$id" ]] || { echo "  ⚠ $_CONFIG_TRACK_DIR changed while being opened: reload cache not written" >&2; exit 1; }

        # Main config
        _config_track_put nftban.conf.sha256 "$(_config_get_checksum "$config_dir/nftban.conf")"
        [[ -f "$config_dir/nftban.conf.local" ]] && \
            _config_track_put nftban.conf.local.sha256 "$(_config_get_checksum "$config_dir/nftban.conf.local")"

        # Module configs
        for conf in "$config_dir"/conf.d/*/*.conf "$config_dir"/conf.d/*.conf; do
            [[ -f "$conf" ]] || continue
            name=$(basename "$conf")
            _config_track_put "${name}.sha256" "$(_config_get_checksum "$conf")"
            [[ -f "${conf}.local" ]] && \
                _config_track_put "${name}.local.sha256" "$(_config_get_checksum "${conf}.local")"
        done

        _config_track_put .timestamp "$(date +%s)"
    )
}

_config_check_changes() {
    # Check if config files changed since last load
    # Returns: 0 if changed, 1 if same
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    local changed=1

    [[ ! -d "$_CONFIG_TRACK_DIR" ]] && return 0  # Never loaded = changed

    # Check main config
    local current loaded
    current=$(_config_get_checksum "$config_dir/nftban.conf")
    loaded=$(cat "$_CONFIG_TRACK_DIR/nftban.conf.sha256" 2>/dev/null || echo "none")
    [[ "$current" != "$loaded" ]] && changed=0

    # Check .conf.local
    if [[ -f "$config_dir/nftban.conf.local" ]]; then
        current=$(_config_get_checksum "$config_dir/nftban.conf.local")
        loaded=$(cat "$_CONFIG_TRACK_DIR/nftban.conf.local.sha256" 2>/dev/null || echo "none")
        [[ "$current" != "$loaded" ]] && changed=0 || true
    fi

    return $changed
}

nftban_cmd_config_reload() {
    # Smart reload: prefers IPC reload with verification, falls back to SIGHUP
    # Timer-based services auto-reload on next run (no action needed)
    local module="${1:-all}"
    local reloaded=0
    local signaled=0
    local failed=0
    local needs_restart=0

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan Configuration Reload"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # Check for timer-based module (no reload needed)
    local timer_module=""
    for tm in "${_CONFIG_TIMER_SERVICES[@]}"; do
        if [[ "$module" == "$tm" ]]; then
            timer_module="$tm"
            break
        fi
    done
    if [[ -n "$timer_module" ]]; then
        echo "Module '$timer_module' is timer-based."
        echo "Config changes take effect on next scheduled run."
        echo ""
        echo "To force immediate update: nftban $timer_module update"
        return 0
    fi

    # Step 1: Validate config
    echo "[1/2] Validating configuration..."
    local conf_local="${NFTBAN_CONFIG_DIR:-/etc/nftban}/nftban.conf.local"
    if [[ -f "$conf_local" ]] && ! bash -n "$conf_local" 2>/dev/null; then
        echo "  ERROR: Syntax error in $conf_local"
        return 1
    fi
    echo "  Config syntax: OK"
    echo ""

    # Step 2: Reload services
    echo "[2/2] Reloading services..."

    # Helper to reload a single service
    _reload_service() {
        local svc="$1"
        printf "  %-30s " "$svc"

        # Try IPC reload first (only nftband supports this)
        if _config_daemon_supports_reload "$svc"; then
            _CONFIG_LAST_RELOAD_RESPONSE=""
            if _config_ipc_reload "$svc"; then
                # v1.229.2 TRACK B: an IPC reload refreshes the daemon's configuration
                # view; it does NOT reconfigure running components. Reporting it as
                # complete success was the operator-truthfulness defect.
                if _config_reload_restart_may_be_required; then
                    echo "[CONFIG RELOADED via IPC - restart may be required]"
                    ((needs_restart++)) || true
                else
                    echo "[CONFIG RELOADED via IPC - no change]"
                fi
                # v1.19.20 FIX
                ((reloaded++)) || true
                return 0
            else
                echo "[IPC FAILED]"
                # v1.19.20 FIX
                ((failed++)) || true
                return 1
            fi
        fi

        # Fall back to SIGHUP (signal sent, but daemon may not reload)
        if _config_send_sighup "$svc"; then
            echo "[SIGHUP sent - restart required]"
            # v1.19.20 FIX
            ((signaled++)) || true
            ((needs_restart++)) || true
            return 0
        else
            echo "[FAILED]"
            # v1.19.20 FIX
            ((failed++)) || true
            return 1
        fi
    }

    if [[ "$module" == "all" || "$module" == "--all" ]]; then
        # Reload all running SIGHUP-capable services
        local svc
        for svc in "${_CONFIG_SIGHUP_SERVICES[@]}"; do
            if _config_service_running "$svc"; then
                _reload_service "$svc"
            fi
        done
    else
        # Reload specific module's service
        local service="${_CONFIG_MODULE_SERVICE[$module]:-}"
        if [[ -z "$service" ]]; then
            echo "  Unknown module: $module"
            echo "  Valid modules: ${!_CONFIG_MODULE_SERVICE[*]}"
            return 1
        fi

        if ! _config_service_running "$service"; then
            printf "  %-30s " "$service"
            echo "[NOT RUNNING]"
        else
            _reload_service "$service"
        fi
    fi

    # Save checksums of loaded config (only if IPC confirmed reload)
    if [[ $reloaded -gt 0 ]]; then
        _config_save_loaded 2>/dev/null || true
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    if [[ $reloaded -gt 0 ]]; then
        # v1.229.2 TRACK B: "verified via IPC" described the transport, not the effect.
        echo "  Config reloaded: $reloaded (configuration view refreshed via IPC)"
    fi
    if [[ $signaled -gt 0 ]]; then
        echo "  Signaled: $signaled (SIGHUP sent)"
    fi
    if [[ $failed -gt 0 ]]; then
        echo "  Failed: $failed"
    fi
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Warning if services need restart.
    # v1.229.2 TRACK B: this now covers BOTH paths — a service that only received
    # SIGHUP, and a daemon that accepted an IPC reload but does not reconfigure
    # running components. The previous text asserted the SIGHUP cause for every case.
    if [[ $needs_restart -gt 0 ]]; then
        echo ""
        echo "⚠ Running components are not automatically reconfigured."
        echo "  Some changes may require a restart to take effect:"
        echo ""
        for svc in "${_CONFIG_SIGHUP_SERVICES[@]}"; do
            if _config_service_running "$svc" && ! _config_daemon_supports_reload "$svc"; then
                echo "    systemctl restart $svc"
            fi
        done
        if _config_reload_restart_may_be_required; then
            echo "    systemctl restart nftband"
        fi
    fi

    echo ""
    echo "Note: Timer-based services (feeds, metrics, zabbix, geoip) auto-reload"
    echo "      on their next scheduled run."

    [[ $failed -eq 0 ]]
}

nftban_cmd_config_status() {
    # Show config status: what's loaded vs what's on disk (only for enabled modules)
    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan Configuration Status"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # Show last reload time
    if [[ -f "$_CONFIG_TRACK_DIR/.timestamp" ]]; then
        local ts
        ts=$(cat "$_CONFIG_TRACK_DIR/.timestamp" 2>/dev/null)
        echo "Last reload: $(date -d "@$ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$ts")"
    else
        echo "Last reload: Never (services using startup config)"
    fi
    echo ""

    # Check which services are running (only check those)
    printf "%-25s %-12s %-15s\n" "SERVICE" "STATUS" "CONFIG"
    echo "─────────────────────────────────────────────────────"

    local needs_reload=0
    for svc in "${_CONFIG_SIGHUP_SERVICES[@]}"; do
        local status="stopped"
        local config_status="-"

        if _config_service_running "$svc"; then
            status="running"

            # Check if config changed since load
            if [[ -f "$_CONFIG_TRACK_DIR/.timestamp" ]]; then
                if _config_check_changes; then
                    config_status="CHANGED"
                    needs_reload=1
                else
                    config_status="current"
                fi
            else
                config_status="not tracked"
            fi
        fi

        printf "%-25s %-12s %-15s\n" "$svc" "$status" "$config_status"
    done

    echo ""
    if [[ $needs_reload -eq 1 ]]; then
        echo "Config has changed. Run: nftban config reload"
    else
        echo "All running services have current config."
    fi
    echo ""
}

nftban_cmd_config_diff() {
    # Show differences between defaults and local overrides
    # v1.51.0: --kernel mode compares config vs kernel state
    local json_mode="0"
    local kernel_mode="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) json_mode="1" ;;
            --kernel) kernel_mode="1" ;;
            *) ;;
        esac
        shift
    done

    # --kernel mode: config vs kernel state
    if [[ "$kernel_mode" == "1" ]]; then
        if command -v _doctor_diff_kernel >/dev/null 2>&1; then
            _doctor_diff_kernel "$json_mode"
        else
            echo "ERROR: Config doctor module not loaded (required for --kernel)" >&2
            return 1
        fi
        return $?
    fi

    local config_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}"

    echo "═══ Config Diff: BASE ↔ LOCAL ═══"
    echo ""

    local has_diff=0

    # Check main config
    if [[ -f "$config_dir/nftban.conf.local" ]]; then
        local local_json defaults_json
        local_json=$(nftban_config_parse_to_json "$config_dir/nftban.conf.local" 2>/dev/null || echo "{}")
        defaults_json=$(nftban_config_parse_to_json "$config_dir/nftban.conf" 2>/dev/null || echo "{}")

        local local_keys
        local_keys=$(echo "$local_json" | jq -r 'keys[]' 2>/dev/null)

        if [[ -n "$local_keys" ]]; then
            echo "[nftban.conf.local]"
            while IFS= read -r key; do
                [[ -z "$key" ]] && continue
                local local_val default_val
                local_val=$(echo "$local_json" | jq -r --arg k "$key" '.[$k]')
                default_val=$(echo "$defaults_json" | jq -r --arg k "$key" '.[$k] // "<not in defaults>"')

                if [[ "$local_val" != "$default_val" ]]; then
                    # v1.241 P1: credential values are never printed (shared classifier).
                    local _ks=0
                    nftban_config_key_is_sensitive "$key" || _ks=$?
                    if [[ $_ks -eq 0 ]]; then
                        [[ "$default_val" == "<not in defaults>" ]] || default_val="[REDACTED]"
                        local_val="[REDACTED]"
                    elif [[ $_ks -ne 1 ]]; then
                        _config_redaction_failed; return 3
                    fi
                    printf "  %-30s: %s -> %s\n" "$key" "$default_val" "$local_val"
                    has_diff=1
                fi
            done <<< "$local_keys"
            echo ""
        fi
    fi

    # Check conf.d/*.conf.local files
    local local_file
    for local_file in "$config_dir"/conf.d/*.conf.local "$config_dir"/conf.d/*/*.conf.local; do
        [[ -f "$local_file" ]] || continue

        local base_file="${local_file%.local}"
        local module_name
        module_name=$(basename "$local_file" .conf.local)

        local local_json defaults_json
        local_json=$(nftban_config_parse_to_json "$local_file" 2>/dev/null || echo "{}")
        defaults_json=$(nftban_config_parse_to_json "$base_file" 2>/dev/null || echo "{}")

        local local_keys
        local_keys=$(echo "$local_json" | jq -r 'keys[]' 2>/dev/null)

        if [[ -n "$local_keys" ]]; then
            echo "[${module_name}.conf.local]"
            while IFS= read -r key; do
                [[ -z "$key" ]] && continue
                local local_val default_val
                local_val=$(echo "$local_json" | jq -r --arg k "$key" '.[$k]')
                default_val=$(echo "$defaults_json" | jq -r --arg k "$key" '.[$k] // "<not in defaults>"')

                if [[ "$local_val" != "$default_val" ]]; then
                    # v1.241 P1: credential values are never printed (shared classifier).
                    local _ks=0
                    nftban_config_key_is_sensitive "$key" || _ks=$?
                    if [[ $_ks -eq 0 ]]; then
                        [[ "$default_val" == "<not in defaults>" ]] || default_val="[REDACTED]"
                        local_val="[REDACTED]"
                    elif [[ $_ks -ne 1 ]]; then
                        _config_redaction_failed; return 3
                    fi
                    printf "  %-30s: %s -> %s\n" "$key" "$default_val" "$local_val"
                    has_diff=1
                fi
            done <<< "$local_keys"
            echo ""
        fi
    done

    if [[ $has_diff -eq 0 ]]; then
        echo "No local overrides found. Using all defaults."
    fi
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
_NFTBAN_HELP_OWNED_VERBS_config="defaults doctor get overrides reset reset-all set"

nftban_cmd_config() {
    # Main command handler for config
    # Args: subcommand, module, and options

    local subcommand="${1:-help}"
    shift || true

    # Show banner
    if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
        if [[ $(type -t nftban_banner) == "function" ]]; then
            nftban_banner
        fi
    fi
    echo ""

    # v1.141 PR-A (BUG-B11/B12 + sweep-all): every config sub-arm now intercepts
    # --help|-h|help as $1 BEFORE the "Module name required" check. Prior to
    # v1.141, `nftban config get --help` etc. returned rc=1 with "Module name
    # required" because --help was treated as the module name positional.
    _v141_config_subarg_is_help() {
        case "${1:-}" in -h|--help|help) return 0 ;; *) return 1 ;; esac
    }

    case "$subcommand" in
        get)
            if _v141_config_subarg_is_help "${1:-}"; then
                echo "nftban config get <module> [--json] — read effective module config"
                echo ""
                echo "Usage:"
                echo "    nftban config get <module>            Print KEY=VALUE lines"
                echo "    nftban config get <module> --json     Print as JSON"
                echo "    nftban config get --help              Show this help text"
                return 0
            fi
            if [[ -z "${1:-}" ]]; then
                echo "ERROR: Module name required" >&2
                echo "Usage: nftban config get <module> [--json]" >&2
                return 1
            fi
            nftban_cmd_config_get "$@"
            ;;

        defaults)
            if _v141_config_subarg_is_help "${1:-}"; then
                echo "nftban config defaults <module> [--json] — show schema-default module config"
                echo "Usage: nftban config defaults <module> [--json]"
                return 0
            fi
            if [[ -z "${1:-}" ]]; then
                echo "ERROR: Module name required" >&2
                echo "Usage: nftban config defaults <module> [--json]" >&2
                return 1
            fi
            nftban_cmd_config_defaults "$@"
            ;;

        overrides)
            if _v141_config_subarg_is_help "${1:-}"; then
                echo "nftban config overrides <module> [--json] — show operator overrides over defaults"
                echo "Usage: nftban config overrides <module> [--json]"
                return 0
            fi
            if [[ -z "${1:-}" ]]; then
                echo "ERROR: Module name required" >&2
                echo "Usage: nftban config overrides <module> [--json]" >&2
                return 1
            fi
            nftban_cmd_config_overrides "$@"
            ;;

        set)
            if _v141_config_subarg_is_help "${1:-}"; then
                echo "nftban config set <module> KEY=VALUE — set an operator override"
                echo ""
                echo "Usage:"
                echo "    nftban config set <module> KEY=VALUE  Set override KEY to VALUE for module"
                echo "    nftban config set <module> KEY -      Ask for the value (hidden), or read standard input"
                echo "    nftban config set <module> KEY --value-file FILE"
                echo "                                          Read the value from FILE"
                echo "  For a password, key, token or secret use one of the last two forms."
                echo "    nftban config set --help              Show this help text"
                return 0
            fi
            if [[ -z "${1:-}" ]] || [[ -z "${2:-}" ]]; then
                echo "ERROR: Module name and KEY=VALUE required" >&2
                echo "Usage: nftban config set <module> KEY=VALUE" >&2
                return 1
            fi
            nftban_cmd_config_set "$@"
            ;;

        reset)
            if _v141_config_subarg_is_help "${1:-}"; then
                echo "nftban config reset <module> KEY — remove a single operator override"
                echo "Usage: nftban config reset <module> KEY"
                return 0
            fi
            if [[ -z "${1:-}" ]] || [[ -z "${2:-}" ]]; then
                echo "ERROR: Module name and KEY required" >&2
                echo "Usage: nftban config reset <module> KEY" >&2
                return 1
            fi
            nftban_cmd_config_reset "$@"
            ;;

        reset-all)
            if _v141_config_subarg_is_help "${1:-}"; then
                echo "nftban config reset-all <module> — remove ALL operator overrides for module"
                echo "Usage: nftban config reset-all <module>"
                return 0
            fi
            if [[ -z "${1:-}" ]]; then
                echo "ERROR: Module name required" >&2
                echo "Usage: nftban config reset-all <module>" >&2
                return 1
            fi
            nftban_cmd_config_reset_all "$@"
            ;;

        validate|test)
            nftban_cmd_config_test "$@"
            ;;

        audit)
            nftban_cmd_config_audit "$@"
            ;;

        doctor)
            nftban_cmd_config_doctor "$@"
            ;;

        local)
            # CONFIG_LOCAL_RECOVERY IMPL-2 — read-only *.conf.local diagnostics
            nftban_cmd_config_local "$@"
            ;;

        show)
            nftban_cmd_config_show "$@"
            ;;

        diff)
            nftban_cmd_config_diff "$@"
            ;;

        status)
            nftban_cmd_config_status "$@"
            ;;

        apply|reload)
            nftban_cmd_config_reload "$@"
            ;;

        help|-h|--help|"")
            show_usage
            return 0
            ;;

        *)
            # v1.144.0 PR-B UX-C2: 3-line ERROR/Hint/Run replaces the
            # show_usage wall-of-text on the unknown-subcommand parse error
            # path. The `nftban config help` path (above) still renders the
            # full show_usage block — explicit user request, not error.
            _v144_error_with_hint \
                "Unknown command: $subcommand" \
                "Valid subcommands: get, set, defaults, overrides, reset, reset-all, audit, validate, doctor, local, show, diff, status, apply" \
                "nftban config help"
            return $?
            ;;
    esac
}

# =============================================================================
# EXPORTS
# =============================================================================

# Exit marker for testing validation
command -v nftban_cmd_exit >/dev/null 2>&1 && nftban_cmd_exit "config"

export -f nftban_cmd_config

# =============================================================================
# DIRECT EXECUTION SUPPORT
# =============================================================================

# If executed directly (not sourced), run the command handler
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    nftban_cmd_config "$@"
fi
