#!/usr/bin/env bash
# =============================================================================
# NFTBan - watchdog run does no metrics-pipeline probe (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="watchdog_no_pipeline_probe_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="Pins BUG-NFTBAND-T-GETATTR-NODE-EXPORTER-TEXTFILE: every 120 s `watchdog run` (nftband_t) computed the nftban_watchdog_capability gauge through the pipeline validation library, which stats the node_exporter textfile and curls the agent ports; on SELinux Enforcing every probe was denied, so the gauge was a constant 0, and no collector read it. Runs the real nftban_watchdog_metrics_export with probe sentinels defined (as when the library was loaded) and asserts no probe ran, no capability gauge is written, the module no longer loads the library, and the registry no longer lists the gauge."
# meta:ta.id="watchdog_no_pipeline_probe_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="watchdog-metrics"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_systemd="false"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/core/nftban_watchdog.sh,cli/lib/nftban/data/metrics-registry.json"
# meta:inventory.binaries="bash,awk,grep,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (writes only under mktemp)"
#
# Harness: nftban_watchdog_metrics_export is extracted verbatim from the module. The pipeline
# functions it used to call are defined as sentinels that record a call. Against the pre-fix
# source the sentinel records a call and the gauge is written (the defect).
# =============================================================================
set -Eeuo pipefail

ROOT="${NFTBAN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
MAIN="$ROOT/cli/lib/nftban/core/nftban_watchdog.sh"
REG="$ROOT/cli/lib/nftban/data/metrics-registry.json"
FAILURES=0
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL  $1"; }
ok()   { echo "  ok    $1"; }

for f in "$MAIN" "$REG"; do
    [[ -f "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }
done

WORK="$(mktemp -d)"
[[ -n "$WORK" && -d "$WORK" ]] || { echo "::error::mktemp failed"; exit 1; }
trap 'rm -rf -- "$WORK"' EXIT

body=$(awk '/^nftban_watchdog_metrics_export\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "$MAIN")
[[ "$body" == *"nftban_watchdog_last_check_timestamp"* ]] || { echo "::error::SUBJECT_NOT_EXTRACTED"; exit 1; }

PROBES="$WORK/probes"
: > "$PROBES"
(
    for fn in nftban_get_capability_metric_value nftban_pipeline_status nftban_validate_metrics_endpoint \
              nftban_validate_agent_scrape nftban_validate_remote_write nftban_detect_watchdog_capability; do
        eval "$fn() { echo $fn >> \"\$PROBES\"; echo 0; return 0; }"
    done
    eval "$body"
    # shellcheck disable=SC2034  # read by the extracted function
    declare -A WATCHDOG_RESULTS=([check_timestamp]=1700000000)
    # shellcheck disable=SC2034
    WATCHDOG_ALERTS=()
    # shellcheck disable=SC2034  # read by the extracted function
    NFTBAN_WATCHDOG_METRICS_ENABLED=true
    # shellcheck disable=SC2034
    NFTBAN_WATCHDOG_METRICS_FILE="$WORK/metrics/watchdog.prom"
    nftban_watchdog_metrics_export
)
out="$WORK/metrics/watchdog.prom"

if [[ -s "$out" ]] && grep -q '^nftban_watchdog_last_check_timestamp 1700000000$' "$out"; then
    ok "export ran and wrote watchdog.prom (non-vacuous)"
else
    fail "export did not write the expected watchdog.prom"
fi
if [[ ! -s "$PROBES" ]]; then
    ok "no pipeline probe called by the export"
else
    fail "pipeline probe(s) called: $(tr '\n' ' ' < "$PROBES")"
fi
if ! grep -q 'nftban_watchdog_capability' "$out" 2>/dev/null; then
    ok "no nftban_watchdog_capability gauge written"
else
    fail "nftban_watchdog_capability still written"
fi
if ! grep -qE '^[[:space:]]*(source|\.)[[:space:]].*nftban_pipeline_validation\.sh' "$MAIN"; then
    ok "the watchdog module does not load the pipeline validation library"
else
    fail "the watchdog module still loads nftban_pipeline_validation.sh"
fi
if [[ "$(jq -r '.. | objects | has("nftban_watchdog_capability")' "$REG" | grep -c true || true)" == 0 ]]; then
    ok "metrics registry no longer lists nftban_watchdog_capability"
else
    fail "metrics registry still lists nftban_watchdog_capability"
fi

if [[ $FAILURES -gt 0 ]]; then
    echo "FAIL: $FAILURES check(s) failed"
    exit 1
fi
echo "PASS: watchdog_no_pipeline_probe_v1241_test"
