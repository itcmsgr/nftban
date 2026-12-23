#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 UX-13: the config divergence lines of nftban status name the module and the fact
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_advice_truth_ux13_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="UX-13, the config divergence lines of nftban status. Sources the REAL cmd_status.sh in a sandbox (stubbed systemctl, unit activity and validator JSON). D: config divergence names the module from the validator message (the finding component is the constant 'consistency'), prints the validator's own message (absent or cross-mode drift) and says that the rebuild removes rules added outside NFTBan; --json config_divergence lists the module. R: the takeover and resume lines say 'as root', not sudo. In-memory sandbox, no traffic, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_status.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp,grep,jq,timeout"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,mktemp,grep,jq,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LOG_DIR,NFTBAN_CACHE_DIR,ADVICE_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_advice_truth_ux13_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
REPO="${ADVICE_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_status.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq not installed" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }
has(){ [[ "$1" == *"$2"* ]]; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
SB="$W/sb"
mkdir -p "$SB/etc/geoban.d" "$SB/data" "$SB/log" "$SB/cache" "$SB/run" "$SB/state"

# run <ACTIVE timers> <ENABLED timers> <invocation> : the REAL cmd_status.sh. systemctl
# reports every timer as installed; a timer is active / enabled only when listed.
run(){
    ACT=" $1 " ENA=" $2 " NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$SB/log" \
        NFTBAN_DATA_DIR="$SB/data" NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_RUN_DIR="$SB/run" \
        NFTBAN_STATE_DIR="$SB/state" VCACHE="${VCACHE:-}" timeout 120 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/cli/cmd_status.sh' 2>/dev/null || true
        source '$LIB/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR; IFS=\$' \\t\\n'
        _unit_is_active(){ [[ \"\$ACT\" == *\" \$1 \"* ]]; }
        systemctl(){ case \"\$1\" in
                list-unit-files) echo \"\$2 enabled\" ;;
                is-enabled) [[ \"\$ENA\" == *\" \$2 \"* ]] ;;
                is-active)  [[ \"\$ACT\" == *\" \$2 \"* ]] ;;
                *) return 0 ;; esac; }
        hostname(){ echo host; }
        _status_install_txn_summary(){ echo COMMITTED; }
        nftban_render_banner(){ :; }; nftban_banner(){ :; }
        nftban_validator_json_routed(){ printf '%s' \"\$VCACHE\"; }
        _NFTBAN_VALIDATOR_CACHE=\"\$VCACHE\"
        $3" 2>&1
}

CORE="nftban-health.timer nftban-maintenance.timer nftban-watchdog.timer nftban-core-geoip.timer"

echo "=== D: config divergence names the module and the rebuild's consequence ==="
VCACHE='{"findings":[{"code":"VAL-CONS-001","severity":"error","component":"consistency","message":"ddos: enabled in config but the expected kernel objects are absent (config/kernel mismatch)","remediation":"Run: nftban ddos enable (or nftban firewall rebuild)"},{"code":"VAL-CONS-001","severity":"error","component":"consistency","message":"portscan: unexpected live kernel objects from the other mode are PRESENT while this mode is in force (cross-mode drift)"},{"code":"VAL-OTHER-001","component":"x","message":"botguard: unrelated"}]}'
DV=$(run "$CORE" "$CORE" "_check_config_divergence")
[[ "$DV" == $'ddos\nportscan' ]] && ok "D1 divergence lists the modules (ddos, portscan)" || no "D1 divergence module names" "got '$(tr '\n' ',' <<<"$DV")'"
SY=$(run "$CORE" "$CORE" "_status_section_system PROTECTED")
has "$SY" "consistency enabled in config" && no "D2 prints the component 'consistency' as a module" || ok "D2 no 'consistency' pseudo-module"
has "$SY" "Config divergence (ddos): enabled in config but the expected kernel objects are absent" \
    && ok "D3 absent-objects message shown for ddos" || no "D3 ddos divergence line" "$(grep -i divergence <<<"$SY")"
has "$SY" "Config divergence (portscan): unexpected live kernel objects from the other mode are PRESENT" \
    && ok "D4 cross-mode drift is not reported as 'not in kernel'" || no "D4 portscan drift line" "$(grep -i divergence <<<"$SY")"
n=$(grep -c "fix: nftban firewall rebuild (rebuilds the nftban tables from the configuration; rules added to them outside NFTBan are removed)" <<<"$SY")
[[ "$n" -eq 2 ]] && ok "D5 rebuild advice names its consequence (once per module)" || no "D5 rebuild consequence lines" "count=$n"
JS=$(run "$CORE" "$CORE" "output_json" | grep -m1 '"config_divergence"')
[[ "$JS" == '  "config_divergence": ["ddos", "portscan"],' ]] && ok "D6 --json config_divergence = [ddos, portscan]" || no "D6 --json config_divergence" "got '$JS'"
VCACHE=""
SY=$(run "$CORE" "$CORE" "_status_section_system PROTECTED")
has "$SY" "Config divergence" && no "D7 divergence printed with no validator data" || ok "D7 no divergence line without validator data"
grep -qF 'select(.code == "VAL-CONS-001")' "$LIB/cli/cmd_status.sh" && ok "D8 semantic findings selector kept" || no "D8 VAL-CONS-001 selector changed"

echo "=== R: the installer lines need root, not sudo ==="
grep -qE 'sudo (NFTBAN_TAKEOVER|/usr/lib/nftban/bin/nftban-installer)' "$LIB/cli/cmd_status.sh" && no "R1 sudo in an installer line" || ok "R1 installer lines say 'as root'"

echo ""
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]