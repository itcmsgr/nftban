#!/usr/bin/env bash
# =============================================================================
# NFTBan - Metrics Management (Prometheus)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Enable/disable Prometheus metrics collection
#
# meta:name="cmd_metrics"
# meta:type="cli"
# meta:header="Metrics Management"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="Manage Prometheus metrics collection"
# meta:inventory.files=""
# meta:inventory.binaries="prometheus,node_exporter"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units="prometheus.service,node_exporter.service"
# meta:inventory.network="127.0.0.1:9090,127.0.0.1:9100"
# meta:inventory.privileges="root"
#
# meta:created_date="2025-11-28"
# meta:updated_date="2026-01-25"
# =============================================================================

set -Eeuo pipefail

# Bootstrap paths (nftban.conf will make them readonly)
: "${NFTBAN_LIB_DIR:=/usr/lib/nftban}"
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"
: "${NFTBAN_DATA_DIR:=/var/lib/nftban}"

# Load main config (sets readonly paths)
if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
    # shellcheck source=/dev/null
    source "${NFTBAN_CONFIG_DIR}/nftban.conf" || true
fi

# Metrics endpoint defaults (use config or fallback)
: "${NFTBAN_METRICS_PROMETHEUS_ADDR:=localhost:9090}"
: "${NFTBAN_METRICS_NODE_EXPORTER_ADDR:=localhost:9100}"

# Load helper functions
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_distro.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_distro.sh" || return 1
fi

# Load shared metrics library
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_metrics.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_metrics.sh" || return 1
fi

# Load pipeline validation library
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_pipeline_validation.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_pipeline_validation.sh" || return 1
fi

# Load Pro library
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_pro.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_pro.sh" || return 1
fi

# Load metrics helpers (config helpers, validation)
if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_metrics_helpers.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/lib/nftban_metrics_helpers.sh" || return 1
fi

# ==============================================================================
# Command: nftban metrics enable [options]
# ==============================================================================
# Options:
#   --pro                                 Enable NFTBan Pro submission
#   --remote                              Enable remote submission to user's backend
#   --url URL                             Remote write URL (for --remote)
#   --token FILE                          Token file path (optional)
#   --labels KEY=VAL,KEY=VAL              External labels (optional)
#   --force|-f                            Force enable even if already running
# ==============================================================================
# ==============================================================================
# Remote-submission wrappers (v1.229.10)
# ==============================================================================
# `nftban metrics enable --pro` and `--remote` dispatched to
# _metrics_enable_pro / _metrics_enable_remote_user, which were CALLED but never
# DEFINED anywhere in the tree — both advertised flags exited 127
# ("command not found"). The shipping implementation itself was never missing:
# setup/install_vmagent.sh already provides install / config-pro / config-user /
# start / validate. Only the wrapper was absent.
#
#   AN ADVERTISED FLAG THAT DISPATCHES TO NOTHING IS A BROKEN CONTRACT,
#   NOT AN UNIMPLEMENTED FEATURE.
#
# These wrappers GATE BEFORE THEY MUTATE. A shipper pointed at a target that
# serves nothing would report success and deliver no metrics — the fail-open
# shape this project rejects. Every precondition is proven, never assumed.
# ==============================================================================

# The address the vmagent config will actually scrape. Kept as one constant so
# the precondition subject IS the configured input (GUARD SUBJECT == GUARD INPUT).
# setup/install_vmagent.sh writes `targets: ['localhost:9100']` — the
# node_exporter textfile surface, which is this CLI's canonical local export
# (Prometheus text format, node_exporter textfile; see nftban_metrics_status).
: "${NFTBAN_METRICS_SCRAPE_TARGET:=localhost:9100}"

_metrics_vmagent_script() {
    # Resolve the shipper installer. ENOENT != absence of the capability, so we
    # report the exact path we looked for instead of guessing an alternative.
    local script="${NFTBAN_LIB_DIR}/setup/install_vmagent.sh"
    if [[ ! -f "$script" ]]; then
        echo "ERROR: metrics shipper installer not found" >&2
        echo "  expected: $script" >&2
        echo "  This is an installation defect — reinstall the nftban-core package." >&2
        return 1
    fi
    printf '%s\n' "$script"
}

_metrics_scrape_target_serves() {
    # CAPABILITY, NOT PRESENCE: a running unit is not proof that the endpoint
    # serves metrics. We require an actual exposition response.
    local target="$1" body=""

    if ! command -v curl >/dev/null 2>&1; then
        # TOOL ABSENCE != EMPTY PASS. We cannot establish the fact, so we must
        # not claim it either way.
        echo "ERROR: curl is required to verify the scrape target and is not installed" >&2
        return 2
    fi

    body=$(curl -fsS --max-time 5 "http://${target}/metrics" 2>/dev/null) || return 1
    [[ -n "$body" ]] || return 1
    grep -qE '^[#a-zA-Z_]' <<<"$body" || return 1
    return 0
}

_metrics_require_scrape_target() {
    local target="$1" rc=0
    _metrics_scrape_target_serves "$target" || rc=$?
    case "$rc" in
        0) return 0 ;;
        2) return 1 ;;   # message already printed; do not restate a cause we did not establish
    esac

    echo "ERROR: the metrics scrape target is not serving metrics" >&2
    echo "  target: http://${target}/metrics" >&2
    echo "" >&2
    echo "  vmagent would be configured to scrape this address and would ship" >&2
    echo "  nothing. Refusing to configure a shipper over a dead target." >&2
    echo "" >&2
    echo "  Enable the local export surface first:" >&2
    echo "    nftban metrics enable" >&2
    echo "  Then re-run this command." >&2
    return 1
}

_metrics_run_vmagent() {
    # Single execution point for the installer, so every stage failure is
    # attributed to the stage that produced it.
    local script="$1" stage="$2"; shift 2
    if ! bash "$script" "$stage" "$@"; then
        echo "ERROR: metrics shipper stage failed: $stage" >&2
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# nftban metrics enable --pro
# ------------------------------------------------------------------------------
_metrics_enable_pro() {
    local script server_id="" token_file="${NFTBAN_PRO_TOKEN_FILE:-/etc/nftban/pro.token}"

    script=$(_metrics_vmagent_script) || return 1

    # ---- PRECONDITION: enrolment. Asserted BEFORE any capability work. --------
    if ! declare -F nftban_pro_get_server_id >/dev/null 2>&1; then
        echo "ERROR: the Pro library is not loaded (nftban_pro_get_server_id undefined)" >&2
        echo "  expected: ${NFTBAN_LIB_DIR}/lib/nftban_pro.sh" >&2
        return 1
    fi

    # READ-ONLY accessor by design: enabling metrics must not mint an identity.
    server_id=$(nftban_pro_get_server_id)
    if [[ -z "$server_id" ]]; then
        echo "ERROR: this host is not enrolled with NFTBan Pro" >&2
        echo "  no server_id at ${NFTBAN_PRO_SERVER_ID_FILE:-/etc/nftban/server_id}" >&2
        echo "" >&2
        echo "  Enrol first:  nftban pro enroll" >&2
        return 1
    fi

    if [[ ! -s "$token_file" ]]; then
        echo "ERROR: no NFTBan Pro token present" >&2
        echo "  expected a non-empty file at: $token_file" >&2
        echo "" >&2
        echo "  Enrol first:  nftban pro enroll" >&2
        return 1
    fi

    _metrics_require_scrape_target "$NFTBAN_METRICS_SCRAPE_TARGET" || return 1

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Enabling NFTBan Pro metrics submission"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  Server ID:     $server_id"
    echo "  Scrape target: http://${NFTBAN_METRICS_SCRAPE_TARGET}/metrics"
    echo "  Destination:   ${NFTBAN_PRO_REMOTE_WRITE_URL:-https://pro.nftban.com/api/v1/write}"
    echo ""

    # v1.241 (row 516): the documented re-enable after `pro disable` is explicit re-consent.
    # v1.241 D23: recorded in the root-owned consent record (also clears a legacy mark).
    nftban_pro_record_consent on "metrics enable --pro" || return 1

    echo "Step 1/4: Installing the metrics shipper..."
    _metrics_run_vmagent "$script" install || return 1

    echo "Step 2/4: Writing the Pro submission config..."
    _metrics_run_vmagent "$script" config-pro "$server_id" || return 1

    echo "Step 3/4: Starting the shipper..."
    _metrics_run_vmagent "$script" start || return 1

    echo "Step 4/4: Validating..."
    if ! _metrics_run_vmagent "$script" validate; then
        echo "" >&2
        echo "  The shipper was configured but did not validate." >&2
        echo "  Metrics submission is NOT confirmed. Inspect: nftban metrics status" >&2
        return 1
    fi

    echo ""
    echo "NFTBan Pro metrics submission enabled."
    echo "  Verify: nftban metrics status"
    echo ""
    return 0
}

# ------------------------------------------------------------------------------
# nftban metrics enable --remote --url URL [--token FILE] [--labels K=V,...]
# ------------------------------------------------------------------------------
_metrics_enable_remote_user() {
    local remote_url="$1" token_file="$2" external_labels="$3"
    local script

    script=$(_metrics_vmagent_script) || return 1

    if [[ -z "$remote_url" ]]; then
        echo "ERROR: --remote requires a remote-write URL" >&2
        echo "  usage: nftban metrics enable --remote --url <URL> [--token FILE] [--labels K=V,...]" >&2
        return 1
    fi

    case "$remote_url" in
        http://*|https://*) : ;;
        *)
            echo "ERROR: --url must be an http:// or https:// remote-write endpoint" >&2
            echo "  got: $remote_url" >&2
            return 1
            ;;
    esac

    # A token was NAMED, so it must exist. A named-but-absent token is an error,
    # never a silent downgrade to unauthenticated submission.
    if [[ -n "$token_file" && ! -s "$token_file" ]]; then
        echo "ERROR: token file named but not readable or empty: $token_file" >&2
        return 1
    fi

    _metrics_require_scrape_target "$NFTBAN_METRICS_SCRAPE_TARGET" || return 1

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Enabling remote metrics submission"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  Scrape target: http://${NFTBAN_METRICS_SCRAPE_TARGET}/metrics"
    echo "  Destination:   $remote_url"
    echo "  Token:         ${token_file:-(none)}"
    echo "  Labels:        ${external_labels:-(none)}"
    echo ""

    echo "Step 1/4: Installing the metrics shipper..."
    _metrics_run_vmagent "$script" install || return 1

    echo "Step 2/4: Writing the remote submission config..."
    _metrics_run_vmagent "$script" config-user "$remote_url" "$token_file" "$external_labels" || return 1

    echo "Step 3/4: Starting the shipper..."
    _metrics_run_vmagent "$script" start || return 1

    echo "Step 4/4: Validating..."
    if ! _metrics_run_vmagent "$script" validate; then
        echo "" >&2
        echo "  The shipper was configured but did not validate." >&2
        echo "  Metrics submission is NOT confirmed. Inspect: nftban metrics status" >&2
        return 1
    fi

    echo ""
    echo "Remote metrics submission enabled."
    echo "  Verify: nftban metrics status"
    echo ""
    return 0
}

# The export switches in effect, read the way the exporter reads them (nftban_unified_exporter.sh:
# metrics.conf < metrics.conf.local < nftban.conf.local; unset = on only if the node_exporter dir
# exists). A subshell: nothing stays in the caller. Prints four TAB-separated fields: Prometheus
# export true|false, textfile path, Zabbix true|false, Zabbix server.
_metrics_export_config() (
    source "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf" 2>/dev/null || true
    source "${NFTBAN_LIB_DIR}/lib/env.sh" 2>/dev/null || true
    declare -F _source_local >/dev/null 2>&1 && _source_local "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf.local"
    # v1.241 UX-METRICS-STATUS-VERDICT-IGNORES-ZABBIX-PATH: the Zabbix switch was read from
    # the caller's environment only, where it is never set, so "Remote" always said None.
    # Load it the way the exporter does (nftban_unified_exporter.sh: zabbix.conf <
    # zabbix.conf.local < nftban.conf.local).
    source "${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf" 2>/dev/null || true
    declare -F _source_local >/dev/null 2>&1 && _source_local "${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf.local"
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
    if [[ -z "${NFTBAN_EXPORT_PROMETHEUS:-}" ]]; then
        [[ -d /var/lib/node_exporter/textfile_collector ]] && NFTBAN_EXPORT_PROMETHEUS=true || NFTBAN_EXPORT_PROMETHEUS=false
    fi
    local z=false
    [[ "${NFTBAN_ZABBIX_ENABLED:-false}" =~ ^([Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1|[Oo][Nn])$ ]] && z=true
    printf '%s\t%s/%s\t%s\t%s\n' "$NFTBAN_EXPORT_PROMETHEUS" \
        "${NFTBAN_PROMETHEUS_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}" \
        "${NFTBAN_PROMETHEUS_OUTPUT_FILE:-nftban.prom}" "$z" "${NFTBAN_ZABBIX_SERVER:-}"
)

# Args: true|false. Sets the Prometheus textfile export like 'nftban config set metrics
# NFTBAN_EXPORT_PROMETHEUS=...' and proves that the exporter now reads that value.
_metrics_set_prometheus_export() {
    local cfg
    (
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_config.sh" || exit 1
        nftban_config_set metrics "NFTBAN_EXPORT_PROMETHEUS=$1" >/dev/null
    ) || return 1
    cfg=$(_metrics_export_config) || return 1
    [[ "${cfg%%$'\t'*}" == "$1" ]]
}

# Args: true|false. Writes the metrics master switch to nftban.conf.local.
_metrics_set_enabled() {
    local local_conf="${NFTBAN_CONFIG_DIR}/nftban.conf.local"

    # Source atomic file ops if not already loaded
    if ! declare -F nftban_atomic_write >/dev/null 2>&1; then
        # shellcheck source=../core/nftban_file_ops.sh
        source "${NFTBAN_LIB_DIR}/core/nftban_file_ops.sh" 2>/dev/null || true
    fi

    local content
    if [[ -f "$local_conf" ]] && grep -q "^NFTBAN_METRICS_ENABLED=" "$local_conf"; then
        content=$(sed 's/^NFTBAN_METRICS_ENABLED=.*/NFTBAN_METRICS_ENABLED="'"$1"'"/' "$local_conf")
    elif [[ -f "$local_conf" ]]; then
        content=$(cat "$local_conf")
        content="${content}"$'\n'"NFTBAN_METRICS_ENABLED=\"$1\""
    else
        content="NFTBAN_METRICS_ENABLED=\"$1\""
    fi

    if declare -F nftban_atomic_write >/dev/null 2>&1; then
        echo "$content" | nftban_atomic_write "$local_conf"
    else
        echo "$content" > "$local_conf"
        chmod 640 "$local_conf" 2>/dev/null || true
        chown root:nftban "$local_conf" 2>/dev/null || true
    fi
}

# Args: textfile path. Runs the exporter and waits for it; true when it wrote the file. A run that
# was already on the way can have read the old switch, so it is tried a second time.
_metrics_export_now() {
    local file="$1" since
    since=$(date +%s)
    for _ in 1 2; do
        timeout 120 systemctl start "${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}" &>/dev/null || true
        [[ -s "$file" && "$(stat -c %Y "$file" 2>/dev/null || echo 0)" -ge "$since" ]] && return 0
    done
    return 1
}

nftban_metrics_enable() {
    local force=false
    local remote_mode=""        # "user" or "pro" or ""
    local remote_url=""
    local token_file=""
    local external_labels=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --remote)
                remote_mode="user"
                shift
                ;;
            --pro)
                remote_mode="pro"
                shift
                ;;
            --url)
                remote_url="$2"
                shift 2
                ;;
            --token)
                token_file="$2"
                shift 2
                ;;
            --token=*)
                token_file="${1#*=}"
                shift
                ;;
            --labels)
                external_labels="$2"
                shift 2
                ;;
            --labels=*)
                external_labels="${1#*=}"
                shift
                ;;
            --force|-f)
                force=true
                shift
                ;;
            *)
                # v1.241: an unknown option was dropped and local Prometheus was set up instead.
                nftban_refuse_extra_args "metrics enable" \
                    "Usage: nftban metrics enable [--force] | --pro | --remote --url URL [--token FILE] [--labels KEY=VAL,...]" "$1" || return 1
                shift
                ;;
        esac
    done

    # ============================================================================
    # Remote: User's own backend (--remote)
    # ============================================================================
    if [[ "$remote_mode" == "user" ]]; then
        _metrics_enable_remote_user "$remote_url" "$token_file" "$external_labels"
        return $?
    fi

    # ============================================================================
    # Remote: NFTBan Pro (--pro)
    # ============================================================================
    if [[ "$remote_mode" == "pro" ]]; then
        _metrics_enable_pro
        return $?
    fi

    # ============================================================================
    # LOCAL MODE: Prometheus metrics
    # ============================================================================

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Enabling NFTBan Metrics Collection"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    local prom_on prom_file _rest
    IFS=$'\t' read -r prom_on prom_file _rest <<<"$(_metrics_export_config)" || true

    # Check if already enabled. v1.242: services that run while the export is off (every earlier
    # 'metrics enable') are not enabled metrics: go on and switch the export on.
    if [[ "$force" != "true" && "$prom_on" == "true" && -s "$prom_file" ]] && \
       systemctl is-active prometheus &>/dev/null && \
       systemctl is-active nftban-unified-exporter.timer &>/dev/null; then
        echo "Prometheus and the NFTBan exporter timer already run. Nothing changed."
        nftban_metrics_status
        return 0
    fi

    # Step 1: Check and install dependencies
    echo "Step 1/3: Checking Prometheus dependencies..."

    if ! nftban_metrics_check_deps; then
        echo "  Missing: ${NFTBAN_METRICS_MISSING[*]}"
        if ! nftban_metrics_install_deps; then
            return 1
        fi
    else
        echo "  All dependencies present"
    fi

    # Step 2: Start metrics stack
    echo ""
    echo "Step 2/3: Starting Prometheus stack..."

    # The library prepares this directory.
    local NFTBAN_PROMETHEUS_TEXTFILE_DIR="${prom_file%/*}"
    if ! nftban_metrics_start_stack; then
        echo "  Failed to start Prometheus stack"
        return 1
    fi

    # v1.143 PR-A (FS3-MUTATION): capture _set_metrics_backend rc instead
    # of discarding it. Pre-v1.143 a failed config update (file permission,
    # disk full, atomic-write race) silently fell through to the
    # 'Prometheus Metrics Enabled Successfully!' marker AND function rc=0.
    # Same FS3 family. The Prometheus stack is already running (Step 2
    # succeeded); the failure here is config-side only, but it must not
    # be hidden from the caller. (V1_143_0_PLAN.md §4 PR-A.)
    if ! _set_metrics_backend "prometheus"; then
        echo "  ⚠ Prometheus stack started but config write to nftban.conf.local failed" >&2
        echo "  Restore-on-restart behavior may revert NFTBAN_METRICS_ENABLED." >&2
        return 1
    fi

    # v1.242: metrics.conf ships NFTBAN_EXPORT_PROMETHEUS="false", so the services above ran and the
    # file they serve was never written. Switch the export on, and prove it by the written file.
    echo ""
    echo "Step 3/3: Switching the export on..."
    if ! _metrics_set_prometheus_export true || ! _metrics_set_enabled true; then
        echo "  ❌ The export could not be switched on in ${NFTBAN_CONFIG_DIR}/nftban.conf.local; no metrics are exported" >&2
        return 1
    fi
    if ! _metrics_export_now "$prom_file"; then
        echo "  ❌ The export is switched on, but the exporter did not write $prom_file" >&2
        echo "     The user nftban must be able to write in ${prom_file%/*} (now: $(stat -c '%U:%G %a' "${prom_file%/*}" 2>/dev/null || echo "not there"))" >&2
        echo "     See: journalctl -u nftban-unified-exporter.service -n 20" >&2
        nftban_metrics_status
        return 1
    fi
    echo "  ✓ The exporter wrote $prom_file"

    # Final output
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Metrics export is on. What it delivers now:"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    nftban_metrics_status
}

# ==============================================================================
# Command: nftban metrics disable
# ==============================================================================
# _metrics_stop_shipper — v1.241: stop the remote shipper (vmagent) that 'metrics enable --pro' or
# '--remote' started. 'metrics disable' said "disabled" while vmagent went on sending. A vmagent
# whose configuration NFTBan did not write is named and left alone. rc 1 = still running.
_metrics_stop_shipper() {
    local cfg="${NFTBAN_PRO_VMAGENT_CONFIG:-/etc/victoriametrics/vmagent.yml}"
    systemctl is-active vmagent &>/dev/null || systemctl is-enabled vmagent &>/dev/null || return 0
    if [[ -e "$cfg" && ! -r "$cfg" ]]; then
        echo "ERROR: vmagent runs and its configuration ($cfg) cannot be read; it was not stopped and can go on sending metrics" >&2
        return 1
    fi
    if ! grep -qE '^# vmagent Configuration - (User Backend|NFTBan Pro|Mode C2)' "$cfg" 2>/dev/null; then
        echo "  vmagent is not set up by NFTBan ($cfg): left as it is"
        return 0
    fi
    systemctl disable vmagent &>/dev/null || true
    systemctl stop vmagent &>/dev/null || true
    if systemctl is-active vmagent &>/dev/null || systemctl is-enabled vmagent &>/dev/null; then
        echo "ERROR: vmagent was not stopped and can go on sending metrics. Run: systemctl disable --now vmagent" >&2
        return 1
    fi
    echo "  ✓ Remote sending stopped (vmagent)"
}

nftban_metrics_disable() {
    local _ship_rc=0
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Disabling NFTBan Metrics Collection"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    _metrics_stop_shipper || _ship_rc=1

    local prom_on prom_file _rest
    IFS=$'\t' read -r prom_on prom_file _rest <<<"$(_metrics_export_config)" || true

    # Check if already disabled
    if [[ "$prom_on" != "true" ]] && ! systemctl is-active prometheus &>/dev/null; then
        echo "The Prometheus export is off and the local Prometheus is not running; nothing else to stop"
        return $_ship_rc
    fi

    # v1.242: switch off what 'metrics enable' switched on.
    if [[ "$prom_on" == "true" ]]; then
        if _metrics_set_prometheus_export false; then
            echo "  ✓ Prometheus textfile export switched off"
        else
            echo "  ❌ The export could not be switched off in ${NFTBAN_CONFIG_DIR}/nftban.conf.local" >&2
            _ship_rc=1
        fi
    fi

    # Stop NFTBan's own services; those of another application go on running.
    echo "Stopping metrics services..."
    nftban_metrics_stop_stack true || _ship_rc=1

    # A Node Exporter that goes on running would serve the last file for ever, as if it were current.
    # First let a run that is on the way end: it can still write the file.
    if [[ $_ship_rc -eq 0 && -f "$prom_file" ]]; then
        timeout 120 systemctl start "${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}" &>/dev/null || true
        rm -f -- "$prom_file" && echo "  ✓ Removed the last exported file: $prom_file"
    fi

    # Update config - disable metrics via ENABLED flag in nftban.conf.local
    # User overrides go to .conf.local — package defaults (.conf) are never modified
    _metrics_set_enabled false || _ship_rc=1

    echo ""
    [[ $_ship_rc -eq 0 ]] || return 1
    echo "Metrics collection disabled"
    echo ""
}

# ==============================================================================
# Command: nftban metrics status
# ==============================================================================
nftban_metrics_status() {
    # v1.240 BUG-METRICS-STATUS-LAST-RUN-AND-JSON: `status --json` printed this text report.
    # status has no JSON form; say so instead of printing text to a JSON reader.
    if [[ $# -gt 0 ]]; then
        if [[ "$1" == "--json" ]]; then
            echo "metrics status has no JSON output. For JSON use: nftban metrics pipeline --json" >&2
        else
            echo "Unknown option for metrics status: $1" >&2
        fi
        return 2
    fi

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  NFTBan Metrics Status"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    # v1.240 BUG-METRICS-STATUS-SHOWS-PROM-PATH-WHILE-OFF: the textfile path was printed whenever
    # the timer ran, also with NFTBAN_EXPORT_PROMETHEUS=false (file stale or absent). Read the
    # switch the way the exporter does (_metrics_export_config).
    local prom_on prom_file zbx_on zbx_server _cfg
    _cfg=$(_metrics_export_config)
    IFS=$'\t' read -r prom_on prom_file zbx_on zbx_server <<<"$_cfg" || true

    # Show export configuration
    # v1.240 BUG-METRICS-PROM-TEXTFILE-CLAIMS-OPENMETRICS-COMPLIANCE: the file is Prometheus text
    # format, not OpenMetrics.
    local local_export="Prometheus textfile export: off (NFTBAN_EXPORT_PROMETHEUS=false)"
    [[ "$prom_on" == "true" ]] && local_export="Prometheus text format (node_exporter textfile): $prom_file"
    local remote_export="None"

    if [[ "$zbx_on" == "true" ]]; then
        remote_export="Zabbix trapper (${zbx_server:-not configured})"
    fi

    echo "Local:  $local_export"
    echo "Remote: $remote_export"
    echo ""

    # ============================================================================
    # STATUS DISPLAY
    # ============================================================================
    # v1.241: the verdict counts the export PATHS this host uses (Prometheus textfile,
    # Zabbix trapper) and their producer, the NFTBan exporter timer. Prometheus and
    # node_exporter are consumers of the textfile path: when that path is off they are
    # "not used on this host", and a stopped optional consumer is not a stopped subsystem.
    local exporter_running=false vmagent_active=false
    local -a path_ok=() path_problem=()
    local next_cmd=""
    systemctl is-active nftban-unified-exporter.timer &>/dev/null && exporter_running=true
    systemctl is-active vmagent &>/dev/null && vmagent_active=true

    echo "Service Status:"

    # Check Prometheus (optional local consumer of the textfile path)
    local prometheus_service
    prometheus_service=$(nftban_distro_get_service prometheus 2>/dev/null || echo "prometheus")
    if systemctl is-active "$prometheus_service" &>/dev/null; then
        echo "  Prometheus:        Running"
        echo "   URL:               http://${NFTBAN_METRICS_PROMETHEUS_ADDR}/"
    elif [[ "$prom_on" == "true" ]]; then
        echo "  Prometheus:        Stopped (optional: a remote Prometheus can scrape this host)"
    else
        echo "  Prometheus:        Not used on this host (Prometheus textfile export is off)"
    fi

    echo ""

    # Check Node Exporter
    # Service name varies: node_exporter, node-exporter, prometheus-node-exporter
    local node_exporter_running=false
    if systemctl is-active node_exporter &>/dev/null || \
       systemctl is-active node-exporter &>/dev/null || \
       systemctl is-active prometheus-node-exporter &>/dev/null; then
        node_exporter_running=true
    fi

    if [[ "$node_exporter_running" == "true" ]]; then
        echo "  Node Exporter:     Running"
        echo "   URL:               http://${NFTBAN_METRICS_NODE_EXPORTER_ADDR}/metrics"
    elif [[ "$prom_on" == "true" ]]; then
        echo "  Node Exporter:     Stopped (it serves the textfile to scrapers)"
    else
        echo "  Node Exporter:     Not used on this host (Prometheus textfile export is off)"
    fi

    echo ""

    # Check NFTBan metrics exporter (the producer of every path)
    if [[ "$exporter_running" == "true" ]]; then
        echo "  NFTBan Exporter:   Running"
        # v1.240 BUG-METRICS-STATUS-LAST-RUN-AND-JSON: "Last run" was the timer's LastTriggerUSec
        # (when the timer fired), not when the exporter service last finished, and not whether
        # that run succeeded. Read the service's own exit time and result.
        local _k _v last_exit="" last_result=""
        while IFS='=' read -r _k _v; do
            case "$_k" in
                ExecMainExitTimestamp) last_exit="$_v" ;;
                Result) last_result="$_v" ;;
            esac
        done < <(systemctl show nftban-unified-exporter.service -p ExecMainExitTimestamp -p Result 2>/dev/null || true)
        if [[ -n "$last_exit" && "$last_exit" != "n/a" ]]; then
            echo "   Last run:          $(date -d "$last_exit" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$last_exit") (result: ${last_result:-unknown})"
        else
            echo "   Last run:          none recorded since boot"
        fi
        echo "   Interval:          60 seconds"
        if [[ "$prom_on" == "true" ]]; then
            if [[ -f "$prom_file" ]]; then
                echo "   Output:            $prom_file (updated $(date -d "@$(stat -c %Y "$prom_file" 2>/dev/null || echo 0)" '+%Y-%m-%d %H:%M:%S' 2>/dev/null))"
            else
                echo "   Output:            $prom_file (not written yet)"
            fi
        else
            echo "   Output:            no Prometheus textfile (NFTBAN_EXPORT_PROMETHEUS=false)"
            echo "   Turn on:           nftban config set metrics NFTBAN_EXPORT_PROMETHEUS=true"
        fi
    else
        echo "  NFTBan Exporter:   Stopped"
    fi

    echo ""

    # Four separate facts about the Prometheus path. A running node_exporter does not mean that it
    # reads the NFTBan file: the Debian/Ubuntu package reads its own directory. So ask the endpoint.
    local _served="" _series=0 _body=""
    if [[ "$prom_on" == "true" ]]; then
        echo "Prometheus Export:"
        echo "  Configured:        yes (NFTBAN_EXPORT_PROMETHEUS=true)"
        if [[ -f "$prom_file" ]]; then
            _series=$(grep -c '^nftban_' "$prom_file" 2>/dev/null) || true
            echo "  Generated:         ${_series:-0} NFTBan series, $(( $(date +%s) - $(stat -c %Y "$prom_file" 2>/dev/null || echo 0) ))s old: $prom_file"
        else
            echo "  Generated:         no file yet: $prom_file"
        fi
        if ! command -v curl &>/dev/null; then
            echo "  Local endpoint:    not measured (curl is not installed)"
        elif _body=$(curl -fsS --max-time 5 "http://${NFTBAN_METRICS_NODE_EXPORTER_ADDR}/metrics" 2>/dev/null); then
            _served=$(grep -c '^nftban_' <<<"$_body") || true
            echo "  Local endpoint:    ${_served:-0} NFTBan series at http://${NFTBAN_METRICS_NODE_EXPORTER_ADDR}/metrics (measured now)"
        else
            _served="none"
            echo "  Local endpoint:    no answer from http://${NFTBAN_METRICS_NODE_EXPORTER_ADDR}/metrics"
        fi
        echo "  Collection:        unknown (NFTBan does not check whether a Prometheus server collects these series)"
        echo ""
    fi

    # Per-path verdict. The textfile path is working when the producer runs and the file
    # was rewritten within 5 minutes (the timer runs every 60 s). A remote shipper (vmagent)
    # scrapes node_exporter, so on such a host node_exporter is part of the path.
    if [[ "$prom_on" == "true" ]]; then
        local _age=""
        [[ -f "$prom_file" ]] && _age=$(( $(date +%s) - $(stat -c %Y "$prom_file" 2>/dev/null || echo 0) ))
        if [[ -z "$_age" ]]; then
            path_problem+=("Prometheus textfile: $prom_file has not been written")
            next_cmd="${next_cmd:-nftban metrics pipeline}"
        elif (( _age > 300 )); then
            path_problem+=("Prometheus textfile: $prom_file not updated for ${_age}s")
            next_cmd="${next_cmd:-nftban metrics pipeline}"
        elif [[ "$vmagent_active" == "true" && "$node_exporter_running" != "true" ]]; then
            path_problem+=("Prometheus textfile: the remote shipper (vmagent) scrapes node_exporter, which is not running")
            next_cmd="${next_cmd:-nftban metrics enable}"
        elif [[ "$node_exporter_running" == "true" && "$_served" == "none" ]]; then
            path_problem+=("Prometheus textfile: Node Exporter runs but does not answer at ${NFTBAN_METRICS_NODE_EXPORTER_ADDR}")
            next_cmd="${next_cmd:-check its listen address, or set NFTBAN_METRICS_NODE_EXPORTER_ADDR}"
        elif [[ "$node_exporter_running" == "true" && "$_served" == "0" ]]; then
            path_problem+=("Prometheus textfile: written, but Node Exporter serves no NFTBan series")
            next_cmd="${next_cmd:-start Node Exporter with --collector.textfile.directory=${prom_file%/*} (this replaces its default directory; Debian/Ubuntu: ARGS in /etc/default/prometheus-node-exporter, then systemctl restart prometheus-node-exporter)}"
        else
            local _nolocal=""
            [[ "$_served" == "none" ]] && _nolocal="; no local exporter serves it now"
            path_ok+=("Prometheus textfile (updated ${_age}s ago${_nolocal})")
        fi
    fi
    # The Zabbix path: the exporter does not record the result of its sends, so this
    # status can show the path is configured and its producer runs, not that sends succeed.
    if [[ "$zbx_on" == "true" ]]; then
        if [[ -z "$zbx_server" ]]; then
            path_problem+=("Zabbix trapper: enabled but no server is configured (NFTBAN_ZABBIX_SERVER)")
            next_cmd="${next_cmd:-nftban zabbix status}"
        else
            path_ok+=("Zabbix trapper to ${zbx_server} (send results: nftban zabbix status)")
        fi
    fi

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    if [[ "$prom_on" != "true" && "$zbx_on" != "true" ]]; then
        echo "No metrics export path is configured"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "To export metrics for Prometheus:"
        echo ""
        echo "  nftban config set metrics NFTBAN_EXPORT_PROMETHEUS=true"
        echo "  nftban metrics enable"
        echo ""
    elif [[ "$exporter_running" != "true" ]]; then
        echo "NFTBan exporter stopped: no metrics are produced"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "Start it:"
        echo ""
        echo "  systemctl enable --now nftban-unified-exporter.timer"
        echo ""
    elif (( ${#path_problem[@]} > 0 )); then
        echo "Metrics export problem"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        local _p
        for _p in "${path_problem[@]}"; do echo "  - $_p"; done
        for _p in "${path_ok[@]}"; do echo "  OK: $_p"; done
        echo ""
        echo "Next: $next_cmd"
        echo ""
    else
        echo "Metrics export running"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        local _p
        for _p in "${path_ok[@]}"; do echo "  OK: $_p"; done
    fi

    echo ""
}

# ==============================================================================
# Main Command Handler
# ==============================================================================

nftban_cmd_metrics() {
    local subcommand="${1:-status}"
    shift || true

    # Show banner — not for machine output.
    # v1.237 (BUG-CLI-BANNER-CONTRACT-INCONSISTENT-AND-MACHINE-OUTPUT-CONTAMINATED, scoped to the
    # confirmed case only): `evidence-json` stdout must be the JSON alone; the banner and the blank
    # line before it made `| jq` fail (confirmed on v1.236.2). The wider banner contract is unchanged.
    if [[ "$subcommand" != "evidence-json" ]]; then
        if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_output.sh" ]]; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR}/core/nftban_output.sh" || return 1
            if [[ $(type -t nftban_banner) == "function" ]]; then
                nftban_banner
            fi
        fi
        echo ""
    fi

    case "$subcommand" in
        evidence)
            # v1.87: Kernel evidence snapshot (human-readable)
            "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" metrics evidence
            ;;
        evidence-json)
            # v1.87: Kernel evidence snapshot (canonical JSON)
            "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" metrics evidence-json
            ;;
        enable)
            nftban_metrics_enable "$@"
            ;;
        disable)
            (( $# == 0 )) || nftban_refuse_extra_args "metrics disable" \
                "Usage: nftban metrics disable. It stops and disables the metrics services." "$@" || return 1
            nftban_metrics_disable
            ;;
        status)
            nftban_metrics_status "$@"
            ;;
        pipeline)
            # Show pipeline validation report
            local json_flag=""
            [[ "${1:-}" == "--json" ]] && json_flag="--json"
            nftban_print_pipeline_report $json_flag
            ;;
        help|--help|-h)
            echo "Usage: nftban metrics {evidence|evidence-json|enable|disable|status|pipeline} [options]"
            echo ""
            echo "Commands:"
            echo "  evidence        Show kernel evidence snapshot (operator-first)"
            echo "  evidence-json   Show kernel evidence snapshot (canonical JSON)"
            echo "  enable          Enable Prometheus metrics collection"
            echo "  disable         Disable metrics collection"
            echo "  status          Show metrics services status"
            echo "  pipeline        Show pipeline validation report"
            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  ENABLE OPTIONS"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "  --pro                     Enable NFTBan Pro metrics submission"
            echo "  --remote                  Enable remote submission to your backend"
            echo "  --url URL                 Remote write URL (for --remote)"
            echo "  --token FILE              Token file path (optional)"
            echo "  --labels KEY=VAL,...      External labels (optional)"
            echo "  --force                   Force enable even if already running"
            echo ""
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  EXAMPLES"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo ""
            echo "  # Enable local Prometheus metrics"
            echo "  nftban metrics enable"
            echo ""
            echo "  # Enable NFTBan Pro subscription"
            echo "  nftban metrics enable --pro"
            echo ""
            echo "  # Send to remote backend (Grafana Cloud, Mimir, etc.)"
            echo "  nftban metrics enable --remote --url https://your-backend/api/v1/write"
            echo ""
            echo "  # Check status"
            echo "  nftban metrics status"
            echo ""
            echo "  # Show pipeline validation"
            echo "  nftban metrics pipeline --json"
            echo ""
            ;;
        *)
            echo "Unknown command: $subcommand"
            echo "Usage: nftban metrics {evidence|evidence-json|enable|disable|status|pipeline|help}"
            return 1
            ;;
    esac
}

# Export functions
export -f nftban_cmd_metrics
