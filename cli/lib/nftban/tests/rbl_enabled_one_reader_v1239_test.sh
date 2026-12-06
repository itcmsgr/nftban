#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: "is RBL enabled" has ONE reader (helper == status == health == runtime)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rbl_enabled_one_reader_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-RBL-ENABLED-HAS-FIVE-READERS-DIFFERENT-SOURCES-AND-DEFAULTS + BUG-HEALTH-RBL-READS-NONEXISTENT-KEY-RBL_ENABLED-STALE-SHOWN-PROTECTED (v1.239). Before: nftban health rbl grepped ^RBL_ENABLED (a key that does not exist; always NO, so it never warned and showed PROTECTED), the health check and the HTML report read conf.d/rbl/main.conf only, nftban status and nftban rbl status compared the sourced value to exactly YES, and nftban rbl config defaulted to YES. Now every surface asks nftban_module_effective_enabled rbl (main.conf < main.conf.local < nftban.conf.local, nftban_bool_is_true; absent main.conf or an unreadable applicable file = UNKNOWN, never enabled/disabled). Drives the REAL surfaces on one sandbox config per arm: the helper, nftban status (RBL row), nftban health rbl, the health check, nftban rbl status (text/brief/json), nftban rbl config, the report collector. Arms (one per changed behaviour; every arm sets the real key NFTBAN_RBL_ENABLED): A central wins; B main.conf.local over main.conf; D main.conf absent -> UNKNOWN (health not PROTECTED); E main.conf.local unreadable -> UNKNOWN (skipped as root); F value on (the shared truth table) agrees everywhere. Non-vacuity: set RBL1_SUBJECT_ROOT to an origin/main tree: every arm must FAIL there. Sandbox only; no network, no firewall change, systemctl stubbed."
# meta:input="cli/lib/nftban/lib/module_authority.sh, cli/lib/nftban/cli/cmd_status.sh, cli/lib/nftban/cli/cmd_health_analysis.sh, cli/lib/nftban/core/nftban_health_checks_modules.sh, cli/lib/nftban/cli/cmd_rbl.sh, cli/lib/nftban/core/nftban_rbl.sh, cli/lib/nftban/lib/nftban_report_data.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,timeout"
# meta:inventory.files="cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/cli/cmd_health_analysis.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/cli/cmd_rbl.sh,cli/lib/nftban/core/nftban_rbl.sh,cli/lib/nftban/lib/nftban_report_data.sh"
# meta:inventory.binaries="bash,mktemp,grep,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,RBL1_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rbl_enabled_one_reader_v1239_test"
# meta:ta.owner="rbl"
# meta:ta.module="rbl"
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
REPO="${RBL1_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/lib/module_authority.sh" && -r "$LIB/core/nftban_rbl.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
has(){ [[ "$1" == *"$2"* ]]; }
W=$(mktemp -d); trap 'chmod -R u+rwX "${W:?}" 2>/dev/null; rm -rf "${W:?}"' EXIT
unset NFTBAN_RBL_ENABLED NFTBAN_CONFIG_LOADED
mkdir -p "$W/bin"
printf '#!/bin/sh\nexit 3\n' > "$W/bin/systemctl"; chmod 0755 "$W/bin/systemctl"   # timer: inactive

# fixture <name> <main.conf value|-|ABSENT> <main.conf.local value|-> <central value|-> -> sandbox
fixture(){
    local sb="$W/$1"
    mkdir -p "$sb/etc/conf.d/rbl" "$sb/log/rbl" "$sb/cache/rbl" "$sb/data" "$sb/run"
    case "$2" in
        ABSENT) ;;
        -) printf '# rbl\n' > "$sb/etc/conf.d/rbl/main.conf" ;;
        *) printf 'NFTBAN_RBL_ENABLED="%s"\n' "$2" > "$sb/etc/conf.d/rbl/main.conf" ;;
    esac
    [[ "$3" != - ]] && printf 'NFTBAN_RBL_ENABLED="%s"\n' "$3" > "$sb/etc/conf.d/rbl/main.conf.local"
    [[ "$4" != - ]] && printf '# NFTBan Local Configuration Overrides\nNFTBAN_RBL_ENABLED="%s"\n' "$4" > "$sb/etc/nftban.conf.local"
    printf '%s' "$sb"
}

# cli <sandbox> <consumer file> <invocation> — loaded the way the dispatcher loads them (env.sh first)
cli(){
    env -u NFTBAN_RBL_ENABLED NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$1/log" \
        NFTBAN_DATA_DIR="$1/data" NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RUN_DIR="$1/run" \
        NFTBAN_RBL_CACHE_DIR="$1/cache/rbl" PATH="$W/bin:$PATH" timeout 180 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/$2' 2>/dev/null || true
        source '$LIB/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        $3" 2>&1
}

# hcheck <sandbox> — the health check on the strict dispatcher plane -> "rc|issue"
hcheck(){
    # v1.240: the check reads the RBL writer dir (NFTBAN_RBL_CACHE_DIR); keep it in the sandbox.
    env -u NFTBAN_RBL_ENABLED NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$1/log" \
        NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RBL_CACHE_DIR="$1/cache/rbl" \
        NFTBAN_ENABLE_ERROR_LOGGING=0 PATH="$W/bin:$PATH" timeout 120 bash -c '
set -Eeuo pipefail
source "$NFTBAN_LIB_DIR/lib/strict.sh"
IFS=$'"'"'\n\t'"'"'
declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES
readonly HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2
source "$NFTBAN_LIB_DIR/core/nftban_health_checks_modules.sh"
st=0; nftban_health_check_rbl >/dev/null || st=$?
printf "%s|%s\n" "$st" "${NFTBAN_HEALTH_ISSUES[rbl]:-}"' 2>/dev/null
}

# run_arm <sandbox> -> HELPER STATUS HEALTH HCHECK RUNTIME BRIEF JSON CONFIG REPORT
run_arm(){
    local sb="$1" o
    HELPER=$(env NFTBAN_CONFIG_DIR="$sb/etc" bash -c "source '$LIB/lib/module_authority.sh'; nftban_module_effective_enabled rbl >/dev/null 2>&1; echo \$?")
    o=$(cli "$sb" cli/cmd_status.sh "_status_section_protection false")
    STATUS=$(grep -m1 'RBL Monitoring' <<<"$o" || true)
    HEALTH=$(cli "$sb" cli/cmd_health_analysis.sh "nftban_health_cmd_rbl")
    HCHECK=$(hcheck "$sb")
    o=$(cli "$sb" cli/cmd_rbl.sh "nftban_rbl_get_public_ips(){ :; }; nftban_rbl_status text; echo '#BRIEF'; nftban_rbl_status brief; echo '#JSON'; nftban_rbl_status json; echo '#CONFIG'; nftban_cmd_rbl_config")
    RUNTIME=$(grep -m1 '^  Enabled:      ' <<<"$o" || true)
    BRIEF=$(grep -m1 '^RBL: ' <<<"$o" || true)
    JSON=$(grep -m1 -E '"enabled": ' <<<"$o" || true)
    CONFIG=$(grep -m1 '^  Enabled:        ' <<<"$o" || true)
    o=$(cli "$sb" lib/nftban_report_data.sh 'declare -A d=(); _collect_rbl_info d; echo "RPT=${d[MODULE_RBL_STATUS]:-}"')
    REPORT=$(grep -m1 '^RPT=' <<<"$o" || true)
}

# expect <arm> <on|off|unknown> — every surface gives the same answer
expect(){
    local a="$1" w="$2" hrc yn
    case "$w" in on) hrc=0; yn=YES ;; off) hrc=1; yn=NO ;; *) hrc=3; yn=UNKNOWN ;; esac
    [[ "$HELPER" == "$hrc" ]] && ok "$a helper: rc $hrc" || no "$a helper: rc $hrc" "got rc $HELPER"
    case "$w" in
        on)  has "$STATUS" "ENABLED" && ! has "$STATUS" "DISABLED" && ok "$a nftban status: ENABLED" || no "$a nftban status: ENABLED" "$STATUS" ;;
        off) has "$STATUS" "DISABLED" && ok "$a nftban status: DISABLED" || no "$a nftban status: DISABLED" "$STATUS" ;;
        *)   has "$STATUS" "UNKNOWN" && ok "$a nftban status: UNKNOWN" || no "$a nftban status: UNKNOWN" "$STATUS" ;;
    esac
    has "$HEALTH" "RBL Enabled:     $yn" && ok "$a nftban health rbl: Enabled $yn" || no "$a nftban health rbl: Enabled $yn" "$(grep -m1 'RBL Enabled' <<<"$HEALTH")"
    case "$w" in
        on)  [[ "$HCHECK" != *"monitoring disabled"* && "$HCHECK" != *UNKNOWN* && -n "$HCHECK" ]] && ok "$a health check: enabled path" || no "$a health check: enabled path" "$HCHECK" ;;
        off) [[ "$HCHECK" == "0|"*"monitoring disabled"* ]] && ok "$a health check: disabled (OK)" || no "$a health check: disabled (OK)" "$HCHECK" ;;
        *)   [[ "$HCHECK" == "1|"*UNKNOWN* ]] && ok "$a health check: WARNING UNKNOWN" || no "$a health check: WARNING UNKNOWN" "$HCHECK" ;;
    esac
    has "$RUNTIME" "Enabled:      $yn" && ok "$a nftban rbl status: Enabled $yn" || no "$a nftban rbl status: Enabled $yn" "$RUNTIME"
    case "$w" in
        on)  has "$BRIEF" "RBL: ENABLED" && ok "$a rbl status brief: ENABLED" || no "$a rbl status brief: ENABLED" "$BRIEF"
             has "$JSON" '"enabled": true' && ok "$a rbl status json: true" || no "$a rbl status json: true" "$JSON"
             has "$REPORT" "RPT=Active" && ok "$a report: Active" || no "$a report: Active" "$REPORT" ;;
        off) has "$BRIEF" "RBL: DISABLED" && ok "$a rbl status brief: DISABLED" || no "$a rbl status brief: DISABLED" "$BRIEF"
             has "$JSON" '"enabled": false' && ok "$a rbl status json: false" || no "$a rbl status json: false" "$JSON"
             has "$REPORT" "RPT=Disabled" && ok "$a report: Disabled" || no "$a report: Disabled" "$REPORT" ;;
        *)   has "$BRIEF" "RBL: UNKNOWN" && ok "$a rbl status brief: UNKNOWN" || no "$a rbl status brief: UNKNOWN" "$BRIEF"
             has "$JSON" '"enabled": null' && ok "$a rbl status json: null" || no "$a rbl status json: null" "$JSON"
             has "$REPORT" "RPT=Unknown" && ok "$a report: Unknown" || no "$a report: Unknown" "$REPORT"
             ! has "$(grep -m1 'Status:' <<<"$HEALTH")" "PROTECTED" && ok "$a nftban health rbl: Status is not PROTECTED" \
                 || no "$a nftban health rbl: Status is not PROTECTED" "$(grep -m1 'Status:' <<<"$HEALTH")" ;;
    esac
    has "$CONFIG" "Enabled:        $yn" && ok "$a nftban rbl config: Enabled $yn" || no "$a nftban rbl config: Enabled $yn" "$CONFIG"
}

echo "=== A: central nftban.conf.local YES wins over main.conf + main.conf.local NO ==="
run_arm "$(fixture A NO NO YES)"; expect A on

echo "=== B: main.conf.local YES over main.conf NO ==="
run_arm "$(fixture B NO YES -)"; expect B on

echo "=== D: conf.d/rbl/main.conf absent -> UNKNOWN, health never PROTECTED ==="
run_arm "$(fixture D ABSENT - -)"; expect D unknown

echo "=== E: main.conf.local exists but is unreadable -> UNKNOWN ==="
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "  - E skipped: running as root (file permissions do not bind root); run as an unprivileged user"
else
    sb=$(fixture E NO YES -); chmod 000 "$sb/etc/conf.d/rbl/main.conf.local"
    run_arm "$sb"; expect E unknown
fi

echo "=== F: main.conf \"on\" -> enabled on every surface (the shared truth table, not exact YES) ==="
run_arm "$(fixture F on - -)"; expect F on

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
