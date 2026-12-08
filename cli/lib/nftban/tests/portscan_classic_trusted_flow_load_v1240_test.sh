#!/usr/bin/env bash
# =============================================================================
# NFTBan - portscan classic loads its trusted-flow filter (v1.240 missing-lib-loads sweep)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_classic_trusted_flow_load_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-08"
# meta:description="v1.240 missing-lib-loads sweep: nftban_portscan_classic_process_logs consults nftban_portscan_trusted_flow_suppress (core/nftban_portscan_trusted_flow.sh) behind a type -t guard, but only the module loader in core/nftban_portscan.sh loaded that file. cron/maintenance.sh step 7 (the ingest path when the daemon plane is not running classic) sources core/nftban_portscan_classic.sh alone, so the filter was never defined there and declared trusted monitoring flows emitted portscan events. portscan_trusted_flow_test loads the filter module directly, so it never saw the gap. This test sources the REAL cron/maintenance.sh (sourcing only defines its functions) and then core/nftban_portscan_classic.sh exactly as step 7 does, in a child bash under set -Eeuo pipefail and the CLI IFS, with no stub of the filter. Pins: the filter is defined; the REAL filter suppresses a declared within-rate tuple (rc 0) and leaves an undeclared tuple visible (rc 1); process_logs still calls it before the event emit; with the filter file absent the classic module still loads and the filter stays undefined (previous behaviour). With PORTSCAN_CLASSIC_REF_SRC=<previous nftban_portscan_classic.sh> the filter must be MISSING on that file (negative control). Reserved documentation IPs, in-memory decision only: no traffic, no nft, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan_classic.sh, cli/lib/nftban/core/nftban_portscan_trusted_flow.sh, cli/lib/nftban/cron/maintenance.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir"
# meta:inventory.files="cli/lib/nftban/core/nftban_portscan_classic.sh,cli/lib/nftban/core/nftban_portscan_trusted_flow.sh,cli/lib/nftban/cron/maintenance.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,PORTSCAN_CLASSIC_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_classic_trusted_flow_load_v1240_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan-classic"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/etc/conf.d/portscan" "$SB/log" "$SB/data/state"
# One declared trusted flow (reserved documentation addresses).
printf '%s\n' '192.0.2.10/32|tcp|10050|192.0.2.20|30/min' > "$SB/etc/conf.d/portscan/trusted-flows.conf"

# mk_tree <dir> <classic src> <with_filter yes|no>: lib/, cron/, core/ with the given classic file
mk_tree() {
    mkdir -p "$1"
    cp -r "$LIB/lib" "$1/lib"
    cp -r "$LIB/cron" "$1/cron"
    cp -r "$LIB/core" "$1/core"
    cp "$2" "$1/core/nftban_portscan_classic.sh"
    [[ "$3" == yes ]] || rm -f "$1/core/nftban_portscan_trusted_flow.sh"
    return 0
}

# run_case <lib dir>: maintenance.sh (functions only), then classic as step 7 does, then the REAL filter
run_case() {
    NFTBAN_LIB_DIR="$1" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" \
    NFTBAN_DATA_DIR="$SB/data" NFTBAN_STATE_DIR="$SB/data/state" \
    NFTBAN_PTF_STATE_FILE="$SB/data/state/ptf.state.$RANDOM" \
    PORTSCAN_CLASSIC_MODULE_LOG=/dev/null bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/cron/maintenance.sh" >/dev/null 2>&1 || true
        source "$NFTBAN_LIB_DIR/core/nftban_portscan_classic.sh" 2>/dev/null || true
        echo "classic=$(type -t nftban_portscan_classic_process_logs || echo MISSING)"
        echo "filter=$(type -t nftban_portscan_trusted_flow_suppress || echo MISSING)"
        if [[ "$(type -t nftban_portscan_trusted_flow_suppress || true)" == function ]]; then
            set +e
            nftban_portscan_trusted_flow_suppress 192.0.2.10 192.0.2.20 10050 tcp; echo "declared=$?"
            nftban_portscan_trusted_flow_suppress 198.51.100.77 192.0.2.20 10050 tcp; echo "undeclared=$?"
        fi
        exit 0
    ' 2>&1
}

echo "=== portscan_classic_trusted_flow_load_v1240 ==="
SRC="$LIB/core/nftban_portscan_classic.sh"
mk_tree "$SB/full" "$SRC" yes
mk_tree "$SB/nofilter" "$SRC" no

out="$(run_case "$SB/full")"
if grep -qx "classic=function" <<<"$out" && grep -qx "filter=function" <<<"$out"; then
    ok "maintenance step-7 load path: classic module defines the trusted-flow filter"
else no "filter not defined on the step-7 path: $(tr '\n' '|' <<<"$out")"; fi
if grep -qx "declared=0" <<<"$out"; then
    ok "REAL filter suppresses the declared within-rate tuple (rc 0)"
else no "declared tuple not suppressed: $(tr '\n' '|' <<<"$out")"; fi
if grep -qx "undeclared=1" <<<"$out"; then
    ok "REAL filter leaves an undeclared tuple visible (rc 1)"
else no "undeclared tuple: $(tr '\n' '|' <<<"$out")"; fi
if ! grep -qE "command not found|unbound variable" <<<"$out"; then
    ok "no 'command not found' / unbound variable on the step-7 load path"
else no "errors on load: $(tr '\n' '|' <<<"$out")"; fi

# process_logs still consults the filter before the event emit (the call this load serves)
body="$(NFTBAN_LIB_DIR="$SB/full" bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_portscan_classic.sh" >/dev/null 2>&1; declare -f nftban_portscan_classic_process_logs' 2>/dev/null)"
if grep -q "nftban_portscan_trusted_flow_suppress" <<<"$body" && grep -q "_nftban_portscan_emit_event" <<<"$body"; then
    ok "process_logs calls the filter and the event emit"
else no "process_logs no longer references the filter"; fi

out="$(run_case "$SB/nofilter")"
if grep -qx "classic=function" <<<"$out" && grep -qx "filter=MISSING" <<<"$out" \
   && ! grep -qE "command not found|unbound variable" <<<"$out"; then
    ok "filter file absent: classic still loads, filter undefined (previous behaviour)"
else no "no-filter case: $(tr '\n' '|' <<<"$out")"; fi

if [[ -n "${PORTSCAN_CLASSIC_REF_SRC:-}" ]]; then
    mk_tree "$SB/ref" "$PORTSCAN_CLASSIC_REF_SRC" yes
    out="$(run_case "$SB/ref")"
    if grep -qx "filter=MISSING" <<<"$out"; then
        ok "negative control: on the reference file the filter is MISSING on the step-7 path"
    else no "negative control did not reproduce on the reference file: $(tr '\n' '|' <<<"$out")"; fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
