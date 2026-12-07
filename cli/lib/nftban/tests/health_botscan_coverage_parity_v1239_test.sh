#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: BotScan coverage has ONE verdict (health == status == botscan logs)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_botscan_coverage_parity_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-HEALTH-BOTSCAN-COVERAGE-DISAGREES-WITH-BOTSCAN-LOGS-VERDICT (v1.239, measured dns3 v1.238.4 DirectAdmin + LiteSpeed). The domain access logs are unreadable by the nftban account and nftban-botscan-collector feeds them through the spool; the scanner reaps each spool file after reading it, so on a quiet host the spool is empty at scan time. Before: the scanner then recorded NO_INPUT_DISCOVERED, so nftban health and nftban status said COVERAGE DEGRADED while nftban botscan logs said OK (served via collector spool). Drives the REAL scanner run-state writer (nftban_botscan_process_logs in a fresh process; service-account discovery stubbed to 'nothing readable'), then the REAL readers on the same sandbox: the nftban health BotScan check (shared strict harness), the nftban status BotScan row (_status_section_protection) and nftban botscan logs (_nftban_botscan_cmd_logs; readability as the service account via NFTBAN_BOTSCAN_READ_TEST_HOOK). Arm A (dns3): fresh collector record for this spool, sources=2, empty spool -> all three say covered; then a new spool file appears (the measured dns3 moment) -> still all three covered. Arm B (truly uncovered): logs unreadable, no collector record, empty spool -> all three say degraded. Non-vacuity: set HBS_SUBJECT_ROOT to the #1579 head / v1.238.4 tree: arm A must FAIL there. Sandbox only; no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_botscan.sh, cli/lib/nftban/core/nftban_botscan_adaptive.sh, cli/lib/nftban/cli/cmd_botscan.sh, cli/lib/nftban/cli/cmd_status.sh, cli/lib/nftban/core/nftban_health_checks_modules.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,timeout,jq"
# meta:inventory.files="cli/lib/nftban/core/nftban_botscan.sh,cli/lib/nftban/core/nftban_botscan_adaptive.sh,cli/lib/nftban/cli/cmd_botscan.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh"
# meta:inventory.binaries="bash,mktemp,grep,timeout,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,BOTSCAN_SPOOL_DIR,NFTBAN_BOTSCAN_READ_TEST_HOOK,HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_botscan_coverage_parity_v1239_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/core/nftban_botscan.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq missing" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
has(){ [[ "$1" == *"$2"* ]]; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# Readability AS THE SERVICE ACCOUNT: every candidate is unreadable (the dns3 fact).
mkdir -p "$W/bin"
printf '#!/bin/sh\nexit 1\n' > "$W/bin/unreadable_hook"; chmod 0755 "$W/bin/unreadable_hook"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/systemctl"; chmod 0755 "$W/bin/systemctl"   # timers active

# --- the scanner's run-state writer: fresh process, real process_logs -----------------------------
cat > "$W/scan.sh" <<'SCAN'
set -Eeuo pipefail
LIB="$1"; SB="$2"
export NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LOG_DIR="$SB/log" \
       NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_RUN_DIR="$SB/run" BOTSCAN_LOG_FILE="$SB/botscan.log" \
       BOTSCAN_STATE_FILE="$SB/state.db" BOTSCAN_SPOOL_DIR="$SB/data/botscan/spool" \
       BOTSCAN_LOG_NGINX="$SB/none" BOTSCAN_LOG_APACHE="$SB/none" BOTSCAN_LOG_APACHE_ALT="$SB/none"
# shellcheck source=/dev/null
source "$LIB/core/nftban_botscan.sh"
nftban_botscan_load_config
# The scanner runs as nftban and cannot read the domain logs: service-account discovery finds nothing.
nftban_http_discover_access_logs() { return 1; }
rc=0; nftban_botscan_process_logs "" || rc=$?
echo "PROCESS_RC=$rc"
SCAN

cli(){ # <sandbox> <consumer file> <invocation>
    NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$1/log" NFTBAN_DATA_DIR="$1/data" \
        NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RUN_DIR="$1/run" BOTSCAN_SPOOL_DIR="$1/data/botscan/spool" \
        NFTBAN_BOTSCAN_READ_TEST_HOOK="$W/bin/unreadable_hook" PATH="$W/bin:$PATH" timeout 180 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/$2' 2>/dev/null || true
        source '$LIB/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        $3" 2>&1
}

# shellcheck source=cli/lib/nftban/tests/health_strict_harness.sh
source "$TEST_DIR/health_strict_harness.sh"
hs_init "$W" || { echo "NOT_EXECUTED: health harness: subject files missing" >&2; exit 2; }

# fixture <name> <collector record: fresh|none> -> sandbox path
fixture(){
    local sb="$W/$1"
    mkdir -p "$sb/etc/conf.d/botscan" "$sb/data/botscan/spool" "$sb/log" "$sb/cache" "$sb/run" "$sb/logs"
    printf 'BOTSCAN_ENABLED="true"\nBOTSCAN_LOG_PATHS="%s/logs/*.log"\n' "$sb" > "$sb/etc/conf.d/botscan/main.conf"
    # Two domain access logs (content valid; unreadable as the service account via the hook).
    local d
    for d in a.example.com b.example.com; do
        printf '192.0.2.10 - - [30/Nov/2026:10:00:00 +0000] "GET / HTTP/1.1" 200 10 "-" "Mozilla/5.0"\n' > "$sb/logs/$d.log"
    done
    if [[ "$2" == fresh ]]; then
        # Exactly the keys nftban-botscan-collector writes each cycle (v1.239 adds sources=).
        printf 'total_bytes=0\nfile_count=0\noldest_age_sec=0\ncap_bytes=1073741824\ncap_pct=0\nbackpressure=0\nspool_dir=%s\nts=%s\nsources=2\n' \
            "$sb/data/botscan/spool" "$(date +%s)" > "$sb/data/botscan/spool.status"
    fi
    printf '%s' "$sb"
}

# readers <sandbox> -> sets HS_STATE HCHECK STATUS_ROW LOGS
readers(){
    local sb="$1"
    HCHECK=$(NFTBAN_CONFIG_DIR="$sb/etc" NFTBAN_DATA_DIR="$sb/data" BOTSCAN_SPOOL_DIR="$sb/data/botscan/spool" \
             HS_TIMER=active hs_call _hs_check_botscan 2>&1)
    local _st; _st=$(cli "$sb" cli/cmd_status.sh "_status_section_protection false")
    # v1.240 plain-status: BotScan is a block of rows; coverage is the "Scan coverage" row.
    STATUS_ROW=$(sed -n '/^    Scan coverage\.\.\./p' <<<"$_st")
    LOGS=$(cli "$sb" cli/cmd_botscan.sh "_nftban_botscan_cmd_logs")
    LOGS_VERDICT=$(grep -m1 'Verdict:' <<<"$LOGS" || true)
}

expect_covered(){ # <arm>
    local a="$1"
    [[ "${HCHECK%%|*}" == "0" ]] && ! has "$HCHECK" "COVERAGE DEGRADED" \
        && ok "$a nftban health: BotScan OK (covered)" || no "$a nftban health: expected OK (covered)" "$HCHECK"
    has "$STATUS_ROW" "Full —" \
        && ok "$a nftban status: Scan coverage Full" || no "$a nftban status: expected covered" "${STATUS_ROW:-<no Scan coverage row>}"
    has "$LOGS_VERDICT" "Verdict: OK (served via collector spool)" \
        && ok "$a nftban botscan logs: OK (served via collector spool)" || no "$a nftban botscan logs: expected OK via spool" "${LOGS_VERDICT:-<no verdict>}"
}
expect_degraded(){ # <arm>
    local a="$1"
    [[ "${HCHECK%%|*}" == "1" ]] && has "$HCHECK" "COVERAGE DEGRADED" \
        && ok "$a nftban health: COVERAGE DEGRADED (WARNING)" || no "$a nftban health: expected COVERAGE DEGRADED" "$HCHECK"
    [[ -n "$STATUS_ROW" ]] && ! has "$STATUS_ROW" "Full —" \
        && ok "$a nftban status: Scan coverage not Full" || no "$a nftban status: expected degraded coverage" "${STATUS_ROW:-<no Scan coverage row>}"
    has "$LOGS_VERDICT" "Verdict: DEGRADED" \
        && ok "$a nftban botscan logs: DEGRADED" || no "$a nftban botscan logs: expected DEGRADED" "${LOGS_VERDICT:-<no verdict>}"
}

echo "=== A: dns3 — logs unreadable by nftban, collector feeding, spool empty at scan time ==="
sb=$(fixture A fresh)
SCAN=$(PATH="$W/bin:$PATH" timeout 180 bash "$W/scan.sh" "$LIB" "$sb" 2>&1)
echo "  run-state: $(jq -r .health_state "$sb/data/botscan/runstate.json" 2>/dev/null || echo NONE) ($(grep -m1 PROCESS_RC <<<"$SCAN"))"
readers "$sb"; expect_covered A
echo "=== A2: the collector then appends new requests (the measured dns3 moment) ==="
printf '192.0.2.11 - - [30/Nov/2026:10:05:00 +0000] "GET / HTTP/1.1" 200 10 "-" "Mozilla/5.0"\n' \
    > "$sb/data/botscan/spool/_logs_a.example.com.log"
readers "$sb"; expect_covered A2

echo "=== B: truly uncovered — logs unreadable by nftban, no collector record, spool empty ==="
sb=$(fixture B none)
SCAN=$(PATH="$W/bin:$PATH" timeout 180 bash "$W/scan.sh" "$LIB" "$sb" 2>&1)
echo "  run-state: $(jq -r .health_state "$sb/data/botscan/runstate.json" 2>/dev/null || echo NONE) ($(grep -m1 PROCESS_RC <<<"$SCAN"))"
readers "$sb"; expect_degraded B

echo
echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
