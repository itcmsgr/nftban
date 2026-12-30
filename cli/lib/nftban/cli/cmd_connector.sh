#!/usr/bin/env bash
# =============================================================================
# NFTBan - Generic Connector CLI
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cmd_connector"
# meta:type="cli"
# meta:header="Connector Management"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="Manage generic metric and event connectors"
# meta:created_date="2026-01-22"
# meta:updated_date="2026-01-22"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_CONNECTORS_DIR"
# meta:inventory.config_files="/etc/nftban/connectors/*.yaml"
# meta:inventory.systemd_units=""
# meta:inventory.network="9200/tcp,9092/tcp"
# meta:inventory.privileges="root"
# =============================================================================

set -Eeuo pipefail

# Bootstrap paths (nftban.conf will make them readonly)
: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"

# Load main config (sets readonly paths)
if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_CONFIG_DIR}/nftban.conf" || true
fi

# Connector-specific path
readonly NFTBAN_CONNECTORS_DIR="${NFTBAN_CONFIG_DIR}/connectors"

# Load output module for banner and styling
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
    # v1.230.0 PR-5c-A: single set-or-append authority (exactly-once + post-write verify)
    source "${NFTBAN_LIB_DIR}/lib/nftban_config_kv.sh" || return 1
    source "${NFTBAN_LIB_DIR}/lib/nftban_secret.sh" || return 1
fi

# =============================================================================
# SUPPORTED CONNECTOR TYPES
# =============================================================================
readonly CONNECTOR_TYPES="elasticsearch kafka syslog webhook file"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

_connector_print_header() {
    local title="$1"
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  $title"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

_connector_print_success() {
    echo "✅ $1"
}

_connector_print_error() {
    echo "❌ $1" >&2
}

_connector_print_warning() {
    echo "⚠️  $1"
}

_connector_print_info() {
    echo "ℹ️  $1"
}

# _connector_url_public URL: the URL without a user and password in it.
_connector_url_public() {
    if [[ "$1" =~ ^([A-Za-z]+://)[^/@]*@(.*)$ ]]; then echo "${BASH_REMATCH[1]}${BASH_REMATCH[2]}"; else echo "$1"; fi
}

_connector_config_path() {
    local name="$1"
    echo "${NFTBAN_CONNECTORS_DIR}/${name}.conf"
}

_connector_exists() {
    local name="$1"
    [[ -f "$(_connector_config_path "$name")" ]]
}

_connector_load() {
    local name="$1"
    local config_file
    config_file=$(_connector_config_path "$name")

    if [[ ! -f "$config_file" ]]; then
        return 1
    fi

    # H23 fix: Validate config file contains only safe variable assignments before sourcing.
    # A complete quoted value (the forms of nftban_kv_quote) cannot run anything, so a password
    # or a URL may hold & ; | ( and so on, but only if EVERY line of the file is complete.
    local complete
    complete="^[[:space:]]*(#.*)?\$|^[A-Za-z_][A-Za-z0-9_]*=('[^']*'|\"([^\"\\\$\`]|\\\\.)*\"|[A-Za-z0-9_./:@%+,-]*)[[:space:]]*\$"
    if grep -qE '^[^#]*[;|&`\(]' "$config_file" 2>/dev/null \
        && grep -qvE "$complete" "$config_file" 2>/dev/null; then
        _connector_print_error "Connector config contains unsafe content: $config_file"
        return 1
    fi

    # shellcheck source=/dev/null
    source "$config_file" || true
}

_connector_save() {
    local name="$1"
    local type="$2"
    shift 2

    # Ensure directory exists
    mkdir -p "${NFTBAN_CONNECTORS_DIR}" || return 1

    local config_file tmp_file
    config_file=$(_connector_config_path "$name")

    # v1.238 BUG-CONNECTOR-CONFIG-UNREADABLE-BY-EXPORTER (owner GO 2026-11-23): the file holds
    # credentials (e.g. CONNECTOR_ES_PASS) and is read by the unified exporter, which runs as the
    # nftban service account. Canonical policy (build/fhs-spec.yaml /etc/nftban/connectors 0750
    # root:nftban): file 0640 root:nftban, created private and renamed into place — before v1.238
    # it was root:root (unreadable by the exporter, so nothing was exported) and briefly 0644.
    tmp_file=$(umask 077; mktemp "${NFTBAN_CONNECTORS_DIR}/.${name}.conf.XXXXXX") || return 1

    cat > "$tmp_file" << EOF || { rm -f "$tmp_file"; return 1; }
# NFTBan Connector Configuration
# Name: $name
# Type: $type
# Generated: $(date -Iseconds)

CONNECTOR_NAME="$name"
CONNECTOR_TYPE="$type"
CONNECTOR_ENABLED="true"
EOF

    # Add type-specific options
    while [[ $# -gt 0 ]]; do
        printf '%s\n' "$1" >> "$tmp_file" || { rm -f "$tmp_file"; return 1; }
        shift
    done

    chmod 640 "$tmp_file"
    if ! chgrp nftban "$tmp_file" 2>/dev/null; then
        rm -f "$tmp_file"
        _connector_print_error "Could not give group nftban read access to the connector file; nothing saved"
        return 1
    fi
    mv -f "$tmp_file" "$config_file"
}

# =============================================================================
# Command: nftban connector list
# =============================================================================
# v1.240 BUG-CONNECTOR-LIST-ENABLED-WITHOUT-EXPORT-SWITCH: the exporter timer sends connectors
# only when NFTBAN_EXPORT_CONNECTORS=true (nftban_unified_exporter.sh main). Read it the way the
# exporter does: metrics.conf < metrics.conf.local < connectors.conf < connectors.conf.local <
# nftban.conf.local. Prints true or false.
_connector_export_switch() {
    (
        source "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf" 2>/dev/null || true
        source "${NFTBAN_LIB_DIR}/lib/env.sh" 2>/dev/null || true
        if declare -F _source_local >/dev/null 2>&1; then
            _source_local "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf.local"
            source "${NFTBAN_CONFIG_DIR}/conf.d/connectors.conf" 2>/dev/null || true
            _source_local "${NFTBAN_CONFIG_DIR}/conf.d/connectors.conf.local"
        fi
        declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
            && nftban_config_apply_final_operator_overlay
        [[ "${NFTBAN_EXPORT_CONNECTORS:-false}" == "true" ]] && echo true || echo false
    ) 2>/dev/null || echo false
}

_cmd_connector_list() {
    local json="false"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) json="true"; shift ;;
            *)      shift ;;
        esac
    done

    local export_switch
    export_switch=$(_connector_export_switch)

    if [[ "$json" == "true" ]]; then
        echo "{\"periodic_export\":${export_switch},\"connectors\":["
        local first=true
        if [[ -d "${NFTBAN_CONNECTORS_DIR}" ]]; then
            for conf in "${NFTBAN_CONNECTORS_DIR}"/*.conf; do
                [[ -f "$conf" ]] || continue
                local name type enabled
                name=$(basename "$conf" .conf)
                # No value may carry over from the previous connector file.
                unset CONNECTOR_TYPE CONNECTOR_ENABLED
                # shellcheck source=/dev/null
                source "$conf" || true
                type="${CONNECTOR_TYPE:-unknown}"
                enabled=false
                [[ "${CONNECTOR_ENABLED:-false}" == "true" ]] && enabled=true

                [[ "$first" != "true" ]] && echo ","
                echo "{\"name\":\"$name\",\"type\":\"$type\",\"enabled\":$enabled}"
                first=false
            done
        fi
        echo ']}'
        return 0
    fi

    _connector_print_header "NFTBan Connectors"

    printf "%-20s %-15s %-10s %-30s\n" "NAME" "TYPE" "STATUS" "TARGET"
    echo "────────────────────────────────────────────────────────────────────────────"

    local count=0
    if [[ -d "${NFTBAN_CONNECTORS_DIR}" ]]; then
        for conf in "${NFTBAN_CONNECTORS_DIR}"/*.conf; do
            [[ -f "$conf" ]] || continue
            local name type enabled target
            name=$(basename "$conf" .conf)
            # No value may carry over from the previous connector file.
            unset CONNECTOR_TYPE CONNECTOR_ENABLED CONNECTOR_ES_URL CONNECTOR_KAFKA_BROKERS \
                  CONNECTOR_SYSLOG_HOST CONNECTOR_SYSLOG_PORT CONNECTOR_WEBHOOK_URL CONNECTOR_FILE_PATH
            # shellcheck source=/dev/null
            source "$conf" || true
            type="${CONNECTOR_TYPE:-unknown}"
            enabled="${CONNECTOR_ENABLED:-false}"

            # Get target based on type
            case "$type" in
                elasticsearch) target=$(_connector_url_public "${CONNECTOR_ES_URL:-not set}") ;;
                kafka)         target="${CONNECTOR_KAFKA_BROKERS:-not set}" ;;
                syslog)        target="${CONNECTOR_SYSLOG_HOST:-not set}:${CONNECTOR_SYSLOG_PORT:-514}" ;;
                webhook)       # the path can hold the secret of the service: server only (v1.241)
                               target="${CONNECTOR_WEBHOOK_URL:-not set}"
                               [[ "$target" =~ ^([A-Za-z]+://)([^/?#]*@)?([^/?#]+)[/?#] ]] && target="${BASH_REMATCH[1]}${BASH_REMATCH[3]}/..." ;;
                file)          target="${CONNECTOR_FILE_PATH:-not set}" ;;
                *)             target="unknown" ;;
            esac

            local status="disabled"
            if [[ "$enabled" == "true" ]]; then
                status="enabled"
                [[ "$export_switch" != "true" ]] && status="not sent"
            fi

            printf "%-20s %-15s %-10s %-30s\n" "$name" "$type" "$status" "$target"
            # v1.19.20 FIX
            ((count++)) || true
        done
    fi

    if [[ $count -gt 0 ]]; then
        echo ""
        if [[ "$export_switch" == "true" ]]; then
            echo "Periodic export: ON (NFTBAN_EXPORT_CONNECTORS=true); enabled connectors are sent by nftban-unified-exporter.timer."
        else
            echo "Periodic export: OFF (NFTBAN_EXPORT_CONNECTORS=false); the timer sends no connector (\"not sent\")."
            echo "Turn on: nftban config set metrics NFTBAN_EXPORT_CONNECTORS=true"
        fi
    fi

    if [[ $count -eq 0 ]]; then
        echo "No connectors configured."
        echo ""
        echo "Add a connector:"
        echo "  nftban connector add myconnector --type elasticsearch --url https://es.example.com"
        echo "  nftban connector add kafka-prod --type kafka --brokers kafka1:9092,kafka2:9092"
    fi
    echo ""
}

# =============================================================================
# Command: nftban connector add
# =============================================================================
# _connector_opt KEY VALUE: one line of the connector file; the value is read back unchanged.
_connector_opt() {
    [[ "$1" == CONNECTOR_ES_URL && "$2" =~ ://[^/@]*:[^/@]*@ ]] \
        && nftban_secret_argv_warn "--url with a password in it" "--user USER with --pass-file FILE"
    options+=("$1=$(nftban_kv_quote "$2")")
}

# _connector_secret_opt KEY LABEL OPTION "$@": OPTION-file FILE, OPTION - or, with a warning,
# OPTION VALUE. Sets _secret_args to the number of arguments used (both are the caller's).
_connector_secret_opt() {
    local key="$1" label="$2" opt="$3" arg value
    shift 3
    if [[ "$1" == *=* ]]; then
        arg="${1#*=}"; _secret_args=1
    elif [[ $# -ge 2 ]]; then
        arg="$2"; _secret_args=2
    else
        _connector_print_error "$1 needs a value"
        return 1
    fi
    if [[ "$1" == "$opt-file"* || "$arg" == "-" ]]; then
        nftban_secret_read value "$arg" "$label" || return 1
    else
        nftban_secret_argv_warn "$opt" "$opt-file FILE, or $opt - (hidden prompt or standard input)"
        value="$arg"
    fi
    _connector_opt "$key" "$value"
}

_cmd_connector_add() {
    local name="${1:-}"
    shift || true

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        echo "Usage: nftban connector add NAME --type TYPE [options]"
        return 1
    fi

    if _connector_exists "$name"; then
        # v1.144.0 PR-C D-UXV-14: drop the misleading 'nftban connector edit'
        # hint. The connector dispatch (this file's nftban_cmd_connector at
        # the bottom) has NO 'edit' arm — only list/add/remove|delete|rm/
        # enable/disable/test/show/push/help. Following the old hint hit
        # the catch-all "Unknown command: edit" rc=1. Replace with the
        # canonical idempotent recreate pattern.
        _connector_print_error "Connector '$name' already exists"
        echo "  nftban connector show $name                                       # inspect"
        echo "  nftban connector remove $name && nftban connector add $name [...] # recreate"
        return 1
    fi

    local type=""
    local options=() _secret_args=1

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --type)    type="$2"; shift 2 ;;
            --type=*)  type="${1#*=}"; shift ;;
            # Elasticsearch options
            --url)     _connector_opt CONNECTOR_ES_URL "$2"; shift 2 ;;
            --url=*)   _connector_opt CONNECTOR_ES_URL "${1#*=}"; shift ;;
            --index)   _connector_opt CONNECTOR_ES_INDEX "$2"; shift 2 ;;
            --index=*) _connector_opt CONNECTOR_ES_INDEX "${1#*=}"; shift ;;
            --user)    _connector_opt CONNECTOR_ES_USER "$2"; shift 2 ;;
            --user=*)  _connector_opt CONNECTOR_ES_USER "${1#*=}"; shift ;;
            --pass|--pass=*|--pass-file|--pass-file=*)
                _connector_secret_opt CONNECTOR_ES_PASS "Connector password" --pass "$@" || return 1
                shift "$_secret_args" ;;
            # Kafka options
            --brokers)   _connector_opt CONNECTOR_KAFKA_BROKERS "$2"; shift 2 ;;
            --brokers=*) _connector_opt CONNECTOR_KAFKA_BROKERS "${1#*=}"; shift ;;
            --topic)     _connector_opt CONNECTOR_KAFKA_TOPIC "$2"; shift 2 ;;
            --topic=*)   _connector_opt CONNECTOR_KAFKA_TOPIC "${1#*=}"; shift ;;
            # Syslog options
            --host)    _connector_opt CONNECTOR_SYSLOG_HOST "$2"; shift 2 ;;
            --host=*)  _connector_opt CONNECTOR_SYSLOG_HOST "${1#*=}"; shift ;;
            --port)    _connector_opt CONNECTOR_SYSLOG_PORT "$2"; shift 2 ;;
            --port=*)  _connector_opt CONNECTOR_SYSLOG_PORT "${1#*=}"; shift ;;
            --proto)   _connector_opt CONNECTOR_SYSLOG_PROTO "$2"; shift 2 ;;
            --proto=*) _connector_opt CONNECTOR_SYSLOG_PROTO "${1#*=}"; shift ;;
            # Webhook options
            # The URL of a chat or alert service holds its secret in the path.
            --webhook-url|--webhook-url=*|--webhook-url-file|--webhook-url-file=*)
                _connector_secret_opt CONNECTOR_WEBHOOK_URL "Webhook URL" --webhook-url "$@" || return 1
                shift "$_secret_args" ;;
            --secret|--secret=*|--secret-file|--secret-file=*)
                _connector_secret_opt CONNECTOR_WEBHOOK_SECRET "Webhook signing secret" --secret "$@" || return 1
                shift "$_secret_args" ;;
            # File options
            --path)    _connector_opt CONNECTOR_FILE_PATH "$2"; shift 2 ;;
            --path=*)  _connector_opt CONNECTOR_FILE_PATH "${1#*=}"; shift ;;
            --format)  _connector_opt CONNECTOR_FILE_FORMAT "$2"; shift 2 ;;
            --format=*) _connector_opt CONNECTOR_FILE_FORMAT "${1#*=}"; shift ;;
            # Common options
            --filter)  _connector_opt CONNECTOR_FILTER "$2"; shift 2 ;;
            --filter=*) _connector_opt CONNECTOR_FILTER "${1#*=}"; shift ;;
            *)         shift ;;
        esac
    done

    # Validate type
    if [[ -z "$type" ]]; then
        _connector_print_error "--type required"
        echo "Valid types: $CONNECTOR_TYPES"
        return 1
    fi

    if ! echo "$CONNECTOR_TYPES" | grep -w >/dev/null "$type"; then
        _connector_print_error "Invalid type: $type"
        echo "Valid types: $CONNECTOR_TYPES"
        return 1
    fi

    # Add default options based on type
    case "$type" in
        elasticsearch)
            # Set defaults if not provided
            grep -q "CONNECTOR_ES_INDEX" <<< "${options[*]}" || options+=("CONNECTOR_ES_INDEX=\"nftban-events\"")
            ;;
        kafka)
            grep -q "CONNECTOR_KAFKA_TOPIC" <<< "${options[*]}" || options+=("CONNECTOR_KAFKA_TOPIC=\"nftban\"")
            ;;
        syslog)
            grep -q "CONNECTOR_SYSLOG_PORT" <<< "${options[*]}" || options+=("CONNECTOR_SYSLOG_PORT=\"514\"")
            grep -q "CONNECTOR_SYSLOG_PROTO" <<< "${options[*]}" || options+=("CONNECTOR_SYSLOG_PROTO=\"udp\"")
            ;;
        file)
            grep -q "CONNECTOR_FILE_FORMAT" <<< "${options[*]}" || options+=("CONNECTOR_FILE_FORMAT=\"json\"")
            ;;
    esac

    # Each value is one complete line of the file, or nothing is written.
    local opt
    nftban_kv_value_ok name "$name" && nftban_kv_value_ok type "$type" || return 1
    for opt in "${options[@]}"; do
        nftban_kv_value_ok "${opt%%=*}" "$opt" literal || return 1
    done
    if [[ "$name$type" == *[\"\\\$\`/]* ]]; then
        _connector_print_error "Invalid connector name or type; nothing saved"
        return 1
    fi

    # Save connector
    if ! _connector_save "$name" "$type" "${options[@]}"; then
        _connector_print_error "Connector '$name' was not created"
        return 1
    fi

    _connector_print_success "Connector '$name' created"
    echo ""
    echo "Configuration: $(_connector_config_path "$name")"
    echo ""
    echo "Test connection: nftban connector test $name"
    echo "Enable:          nftban connector enable $name"
}

# =============================================================================
# Command: nftban connector remove
# =============================================================================
_cmd_connector_remove() {
    local name="${1:-}"
    local force="false"

    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force|-f) force="true"; shift ;;
            *)          shift ;;
        esac
    done

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        return 1
    fi

    if ! _connector_exists "$name"; then
        _connector_print_error "Connector '$name' not found"
        return 1
    fi

    local config_file
    config_file=$(_connector_config_path "$name")

    if [[ "$force" != "true" ]]; then
        read -rp "Remove connector '$name'? [y/N]: " confirm
        [[ ! "$confirm" =~ ^[Yy] ]] && return 0 || true
    fi

    rm -f "$config_file"
    _connector_print_success "Connector '$name' removed"
}

# =============================================================================
# Command: nftban connector enable/disable
# =============================================================================
_cmd_connector_enable() {
    local name="${1:-}"

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        return 1
    fi

    if ! _connector_exists "$name"; then
        _connector_print_error "Connector '$name' not found"
        return 1
    fi

    local config_file
    config_file=$(_connector_config_path "$name")

    # v1.230.0 PR-5c-A: the bare sed substituted ONLY when CONNECTOR_ENABLED already
    # existed; on a connector config without that key it changed nothing, exited 0, and the
    # success line below still printed. _connector_exists proves the FILE exists, never the KEY.
    if ! nftban_config_kv_set "$config_file" CONNECTOR_ENABLED "true"; then
        _connector_print_error "Connector '$name' NOT enabled — configuration was not updated"
        return 1
    fi
    _connector_print_success "Connector '$name' enabled"
}

_cmd_connector_disable() {
    local name="${1:-}"

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        return 1
    fi

    if ! _connector_exists "$name"; then
        _connector_print_error "Connector '$name' not found"
        return 1
    fi

    local config_file
    config_file=$(_connector_config_path "$name")

    # v1.230.0 PR-5c-A: the bare sed substituted ONLY when CONNECTOR_ENABLED already
    # existed; on a connector config without that key it changed nothing, exited 0, and the
    # success line below still printed. _connector_exists proves the FILE exists, never the KEY.
    if ! nftban_config_kv_set "$config_file" CONNECTOR_ENABLED "false"; then
        _connector_print_error "Connector '$name' NOT disabled — configuration was not updated"
        return 1
    fi
    _connector_print_success "Connector '$name' disabled"
}

# =============================================================================
# Command: nftban connector test
# =============================================================================
# v1.240 BUG-CONNECTOR-TEST-RUNS-AS-ROOT-NOT-EXPORTER: `connector test` ran its checks as the
# caller (normally root) and passed for files the exporter cannot use: the unified exporter runs as
# the nftban service account (nftban-unified-exporter.service User=nftban). When the CLI process is
# uid 0 the check switches to nftban with runuser; otherwise it runs as the caller and says so.
# Args: test-operator (-r|-w) path. Returns the test result.
_connector_test_as_exporter() {
    if [[ $EUID -eq 0 ]] && id -u nftban >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1; then
        runuser -u nftban -- test "$1" "$2"
    else
        test "$1" "$2"
    fi
}

_connector_exporter_identity() {
    if [[ $EUID -eq 0 ]] && id -u nftban >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1; then
        echo "nftban (the exporter account)"
    else
        echo "$(id -un 2>/dev/null || echo "uid $EUID") (not the exporter account nftban; the result may differ for the exporter)"
    fi
}

_cmd_connector_test() {
    local name="${1:-}"
    local verbose="false"

    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --verbose) verbose="true"; shift ;;
            *)         shift ;;
        esac
    done

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        return 1
    fi

    if ! _connector_exists "$name"; then
        _connector_print_error "Connector '$name' not found"
        return 1
    fi

    _connector_load "$name"

    _connector_print_info "Testing connector '$name' (type: $CONNECTOR_TYPE)..."
    echo "Checks run as: $(_connector_exporter_identity)"
    echo ""

    # The exporter skips a connector file it cannot read.
    local config_file
    config_file=$(_connector_config_path "$name")
    if ! _connector_test_as_exporter -r "$config_file"; then
        _connector_print_error "The exporter cannot read $config_file (expected mode 0640, group nftban)"
        return 1
    fi

    case "$CONNECTOR_TYPE" in
        elasticsearch)
            [[ "$verbose" == "true" ]] && echo "[1/3] Checking URL: $(_connector_url_public "$CONNECTOR_ES_URL")"
            if ! curl -sf -K <(nftban_curl_opt url "${CONNECTOR_ES_URL}/_cluster/health") -o /dev/null --connect-timeout "${NFTBAN_TIMEOUT_FAST:-5}"; then
                _connector_print_error "Cannot connect to Elasticsearch"
                return 1
            fi
            [[ "$verbose" == "true" ]] && echo "      ✅ OK"

            [[ "$verbose" == "true" ]] && echo "[2/3] Checking index: $CONNECTOR_ES_INDEX"
            # Index may not exist yet, that's OK
            [[ "$verbose" == "true" ]] && echo "      ✅ OK (will be created on first write)"

            [[ "$verbose" == "true" ]] && echo "[3/3] Test complete"
            _connector_print_success "Elasticsearch connector test passed"
            ;;

        kafka)
            [[ "$verbose" == "true" ]] && echo "[1/2] Checking brokers: $CONNECTOR_KAFKA_BROKERS"
            local broker
            broker=$(echo "$CONNECTOR_KAFKA_BROKERS" | cut -d',' -f1)
            local host port
            host=$(echo "$broker" | cut -d':' -f1)
            port=$(echo "$broker" | cut -d':' -f2)
            port="${port:-9092}"

            if ! timeout "${NFTBAN_TIMEOUT_FAST:-5}" bash -c "echo >/dev/tcp/$host/$port" 2>/dev/null; then
                _connector_print_error "Cannot connect to Kafka broker $host:$port"
                return 1
            fi
            [[ "$verbose" == "true" ]] && echo "      ✅ OK"

            # The periodic exporter sends with kcat (or its old name kafkacat).
            if ! command -v kcat >/dev/null 2>&1 && ! command -v kafkacat >/dev/null 2>&1; then
                _connector_print_error "kcat (kafkacat) is not installed; the exporter cannot send to Kafka"
                return 1
            fi

            [[ "$verbose" == "true" ]] && echo "[2/2] Test complete"
            _connector_print_success "Kafka connector test passed"
            ;;

        syslog)
            local host="${CONNECTOR_SYSLOG_HOST:-localhost}"
            local port="${CONNECTOR_SYSLOG_PORT:-514}"
            local proto="${CONNECTOR_SYSLOG_PROTO:-udp}"

            [[ "$verbose" == "true" ]] && echo "[1/2] Checking $proto://$host:$port"

            if [[ "$proto" == "tcp" ]]; then
                if ! timeout "${NFTBAN_TIMEOUT_FAST:-5}" bash -c "echo >/dev/tcp/$host/$port" 2>/dev/null; then
                    _connector_print_error "Cannot connect to syslog server"
                    return 1
                fi
            fi
            # UDP doesn't have connection test
            [[ "$verbose" == "true" ]] && echo "      ✅ OK"

            [[ "$verbose" == "true" ]] && echo "[2/2] Test complete"
            _connector_print_success "Syslog connector test passed"
            ;;

        webhook)
            local url="${CONNECTOR_WEBHOOK_URL:-}"
            [[ "$verbose" == "true" ]] && echo "[1/2] Checking the webhook URL"

            if ! curl -sf -K <(nftban_curl_opt url "$url") -o /dev/null --connect-timeout "${NFTBAN_TIMEOUT_FAST:-5}" -X HEAD 2>/dev/null; then
                # Try GET if HEAD fails
                if ! curl -sf -K <(nftban_curl_opt url "$url") -o /dev/null --connect-timeout "${NFTBAN_TIMEOUT_FAST:-5}" 2>/dev/null; then
                    _connector_print_warning "Cannot reach webhook URL (may require POST)"
                fi
            fi
            [[ "$verbose" == "true" ]] && echo "      ✅ OK (reachable)"

            [[ "$verbose" == "true" ]] && echo "[2/2] Test complete"
            _connector_print_success "Webhook connector test passed"
            ;;

        file)
            # Same default as export_connectors (nftban_unified_exporter_export.sh).
            local path="${CONNECTOR_FILE_PATH:-${NFTBAN_LOG_DIR:-/var/log/nftban}/metrics.json}"
            local dir
            dir=$(dirname "$path")

            [[ "$verbose" == "true" ]] && echo "[1/2] Checking that the exporter can write: $path"
            # The exporter appends to the file, or creates it (mkdir -p for missing directories).
            local probe="$path"
            if [[ ! -e "$probe" ]]; then
                probe="$dir"
                while [[ ! -e "$probe" && "$probe" != "/" ]]; do probe=$(dirname "$probe"); done
                [[ "$probe" != "$dir" ]] && _connector_print_warning "Directory does not exist: $dir (the exporter creates it under $probe)"
            fi
            if ! _connector_test_as_exporter -w "$probe"; then
                _connector_print_error "The exporter cannot write $probe — the file connector would fail"
                return 1
            fi
            [[ "$verbose" == "true" ]] && echo "      ✅ OK" || true

            [[ "$verbose" == "true" ]] && echo "[2/2] Test complete"
            _connector_print_success "File connector test passed"
            ;;

        *)
            _connector_print_error "Unknown connector type: $CONNECTOR_TYPE"
            return 1
            ;;
    esac
}

# =============================================================================
# Command: nftban connector show
# =============================================================================
_cmd_connector_show() {
    local name="${1:-}"

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        return 1
    fi

    if ! _connector_exists "$name"; then
        _connector_print_error "Connector '$name' not found"
        return 1
    fi

    _connector_print_header "Connector: $name"

    local config_file
    config_file=$(_connector_config_path "$name")

    # SEC-P1-2 P2b-1: this printed the RAW connector config — including WEBHOOK_TOKEN/SECRET/
    # PASS/API_KEY. Route the display through the shared redactor so credentials are masked
    # (non-secret fields — URL/index/brokers/type — remain visible). Display-only; runtime
    # unchanged.
    # v1.241 P1 (BUG-PRIVACY-REDACTOR-FAIL-OPEN-CAT-PASSTHROUGH): the raw fallback is REMOVED.
    # Readiness = all three IN THIS SHELL (_NFTBAN_REDACT_LOADED, never exported; the function;
    # a non-empty pattern array), so an inherited function is replaced by re-sourcing. Not
    # ready, or the redaction fails -> marker + [SECURITY][ERROR], rc 3, no values.
    if [[ -z "${_NFTBAN_REDACT_LOADED:-}" || -z "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       || ! declare -F nftban_redact_stream >/dev/null 2>&1; then
        if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_redact.sh" 2>/dev/null || true
        fi
    fi
    if [[ -z "${_NFTBAN_REDACT_LOADED:-}" || -z "${_NFTBAN_REDACT_SED_ARGS[0]+x}" ]] \
       || ! declare -F nftban_redact_stream >/dev/null 2>&1; then
        printf '%s\n' '[REDACTION-UNAVAILABLE: do not share]'
        echo '[SECURITY][ERROR] nftban_redact.sh unavailable — connector values withheld' >&2
        return 3
    fi
    local rrc=0
    { grep -v "^#" "$config_file" | grep -v "^$" || true; } | nftban_redact_stream || rrc=$?
    if [[ $rrc -ne 0 ]]; then
        echo '[SECURITY][ERROR] connector values withheld: redaction failed' >&2
        return 3
    fi
    echo ""
}

# =============================================================================
# Command: nftban connector push
# =============================================================================
_cmd_connector_push() {
    local name="${1:-}"
    local event_type="${2:-test}"

    if [[ -z "$name" ]]; then
        _connector_print_error "Connector name required"
        return 1
    fi

    if ! _connector_exists "$name"; then
        _connector_print_error "Connector '$name' not found"
        return 1
    fi

    _connector_load "$name"

    # Create test event
    local timestamp
    timestamp=$(date -Iseconds)
    local event_json
    event_json=$(cat <<EOF
{
  "timestamp": "$timestamp",
  "event_type": "$event_type",
  "source": "nftban",
  "hostname": "$(hostname)",
  "version": "1.2.3",
  "message": "Test event from NFTBan connector"
}
EOF
)

    _connector_print_info "Pushing test event to '$name'..."

    case "$CONNECTOR_TYPE" in
        elasticsearch)
            local url="${CONNECTOR_ES_URL}/${CONNECTOR_ES_INDEX}/_doc"
            # URL (it can hold credentials), user and password go to curl on a pipe, never as
            # arguments. A netrc file cannot carry a password with a space on every curl version.
            if curl -sf -X POST -H "Content-Type: application/json" -d "$event_json" -o /dev/null -K <(
                nftban_curl_opt url "$url"
                [[ -z "${CONNECTOR_ES_USER:-}" ]] || nftban_curl_opt user "${CONNECTOR_ES_USER}:${CONNECTOR_ES_PASS:-}"
            ); then
                _connector_print_success "Event pushed to Elasticsearch"
            else
                _connector_print_error "Failed to push event"
                return 1
            fi
            ;;

        kafka)
            if command -v kafka-console-producer.sh &>/dev/null; then
                # v1.242: success only when the producer succeeded; its error text stays visible.
                if echo "$event_json" | kafka-console-producer.sh \
                    --broker-list "$CONNECTOR_KAFKA_BROKERS" \
                    --topic "$CONNECTOR_KAFKA_TOPIC"; then
                    _connector_print_success "Event pushed to Kafka"
                else
                    _connector_print_error "Failed to push event to Kafka"
                    return 1
                fi
            else
                _connector_print_warning "kafka-console-producer.sh not found"
                echo "Install Kafka tools or use kafkacat"
                return 1
            fi
            ;;

        syslog)
            local host="${CONNECTOR_SYSLOG_HOST:-localhost}"
            local port="${CONNECTOR_SYSLOG_PORT:-514}"
            local proto="${CONNECTOR_SYSLOG_PROTO:-udp}"
            local msg
            msg="<14>1 $timestamp $(hostname) nftban - - - $event_json"

            # v1.242: nc is not installed by default, and its result was not checked.
            if ! command -v nc &>/dev/null; then
                _connector_print_error "Nothing was sent: the 'nc' command is not installed (package nmap-ncat or netcat-openbsd)"
                return 1
            fi
            local -a nc_args=(-w1)
            local udp_note=""
            if [[ "$proto" == "udp" ]]; then
                nc_args=(-u -w1)
                udp_note=" (UDP: the receiver does not confirm it)"
            fi
            if echo "$msg" | nc "${nc_args[@]}" "$host" "$port"; then
                _connector_print_success "Event pushed to syslog${udp_note}"
            else
                _connector_print_error "Failed to push event to syslog at ${host}:${port}/${proto}"
                return 1
            fi
            ;;

        webhook)
            local url="${CONNECTOR_WEBHOOK_URL}"
            local secret="${CONNECTOR_WEBHOOK_SECRET:-}"
            local -a curl_args=(-sf -X POST -H "Content-Type: application/json")

            if [[ -n "$secret" ]]; then
                local sig
                sig=$(printf '%s' "$event_json" | nftban_hmac_sha256 "$secret") || return 1
                curl_args+=(-H "X-NFTBan-Signature: sha256=$sig")
            fi

            if curl "${curl_args[@]}" -d "$event_json" -o /dev/null -K <(nftban_curl_opt url "$url"); then
                _connector_print_success "Event pushed to webhook"
            else
                _connector_print_error "Failed to push event"
                return 1
            fi
            ;;

        file)
            local path="${CONNECTOR_FILE_PATH}"
            local format="${CONNECTOR_FILE_FORMAT:-json}"
            local dir
            dir=$(dirname "$path")

            mkdir -p "$dir" || return 1

            local line="$event_json"
            [[ "$format" == "json" ]] || line="$timestamp,test,nftban,$(hostname),Test event"   # CSV
            if ! echo "$line" >> "$path"; then
                _connector_print_error "Failed to write event to $path"
                return 1
            fi
            _connector_print_success "Event written to $path"
            ;;
    esac
}

# =============================================================================
# Command: nftban connector help
# =============================================================================
_cmd_connector_help() {
    cat <<EOF
NFTBan Connector Management

USAGE:
    nftban connector <command> [options]

COMMANDS:
    list                List all connectors
    add NAME            Add a new connector
    remove NAME         Remove a connector
    enable NAME         Enable a connector
    disable NAME        Disable a connector
    test NAME           Test connector connectivity
    show NAME           Show connector configuration
    push NAME           Push a test event
    help                Show this help

CONNECTOR TYPES:
    elasticsearch       Elasticsearch/OpenSearch
    kafka               Apache Kafka
    syslog              Syslog (RFC 5424)
    webhook             HTTP webhook (POST)
    file                Local file (JSON/CSV)

ADD OPTIONS:
    --type TYPE         Connector type (required)

    Elasticsearch:
    --url URL           Elasticsearch URL
    --index NAME        Index name (default: nftban-events)
    --user USER         Username (optional)
    --pass-file FILE    Read the password from FILE (one line, mode 600)
    --pass -            Ask for the password (hidden), or read it from standard input

    Kafka:
    --brokers LIST      Broker list (host1:port,host2:port)
    --topic NAME        Topic name (default: nftban)

    Syslog:
    --host HOST         Syslog server host
    --port PORT         Syslog port (default: 514)
    --proto tcp|udp     Protocol (default: udp)

    Webhook:
    --webhook-url-file FILE   Read the webhook URL from FILE
    --webhook-url -           Ask for the URL (hidden), or read it from standard input
    --secret-file FILE        Read the HMAC signing secret from FILE
    --secret -                Ask for the secret (hidden), or read it from standard input

    A password, secret or webhook URL given as a value (--pass VALUE) still works in
    v1.242 with a warning: other local users can see it and the shell history keeps it.

    File:
    --path PATH         Output file path
    --format json|csv   Output format (default: json)

    Common:
    --filter EXPR       Event filter expression

EXAMPLES:
    # Add Elasticsearch connector
    nftban connector add es-prod --type elasticsearch \\
        --url https://es.example.com:9200 --index nftban-events

    # Add Kafka connector
    nftban connector add kafka-logs --type kafka \\
        --brokers kafka1:9092,kafka2:9092 --topic security-events

    # Add syslog connector
    nftban connector add siem --type syslog \\
        --host siem.example.com --port 514 --proto tcp

    # Add webhook connector
    nftban connector add slack --type webhook \\
        --webhook-url-file /root/slack-webhook.url

    # Add file connector
    nftban connector add backup --type file \\
        --path ${NFTBAN_LOG_DIR}/events.json --format json

    # Test a connector
    nftban connector test es-prod --verbose

    # Push test event
    nftban connector push es-prod

    # List all connectors
    nftban connector list
    nftban connector list --json

EXIT CODES:
    0   Success
    1   Usage error, or the connector does not exist
    3   show: sensitive-data redaction failed; no values were printed

EOF
}

# =============================================================================
# Main Command Handler
# =============================================================================
nftban_cmd_connector() {
    local subcommand="${1:-list}"
    shift || true

    # Show banner
    if [[ $(type -t nftban_banner) == "function" ]]; then
        nftban_banner "connector"
    fi

    case "$subcommand" in
        list)    _cmd_connector_list "$@" ;;
        add)     _cmd_connector_add "$@" ;;
        remove|delete|rm) _cmd_connector_remove "$@" ;;
        enable)  _cmd_connector_enable "$@" ;;
        disable) _cmd_connector_disable "$@" ;;
        test)    _cmd_connector_test "$@" ;;
        show)    _cmd_connector_show "$@" ;;
        push)    _cmd_connector_push "$@" ;;
        help|--help|-h) _cmd_connector_help ;;
        *)
            _connector_print_error "Unknown command: $subcommand"
            _cmd_connector_help
            return 1
            ;;
    esac
}

# Export main handler
export -f nftban_cmd_connector
