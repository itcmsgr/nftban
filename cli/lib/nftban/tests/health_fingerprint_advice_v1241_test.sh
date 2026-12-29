#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - fingerprint MISMATCH advice names what a rebuild removes
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_fingerprint_advice_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="HEALTH-FINGERPRINT-ADVICE-ERASES-UNMANAGED-RULES (v1.241 WI-05, register row 589). nftban_health_check_ruleset_fingerprint (core/nftban_health_checks_security.sh) advised 'nftban firewall rebuild' on a MISMATCH without saying that a rebuild replaces the nftban tables. Drives the REAL check with a stub nftban-core. Arms: F1 verify-rules exit 2 -> one WARNING that keeps 'Inspect first with nftban-core verify-rules', says 'rules NFTBan did not create are removed' and names 'nftban firewall forward status' + 'nftban firewall forward migrate'; F2 (negative) exit 0 -> OK, no warning; F3 exit 0 + BASELINE_MISSING -> the baseline warning, unchanged; F4 (negative) exit 3 -> no finding; F6 (v1.242, FLEET-01) exit 4 + BASELINE_OUTDATED -> one WARNING 'baseline must be captured again', not verified, no MISMATCH; F5 read-only: the stub records only 'verify-rules' (no --capture, no rebuild). Negative control: on a reference tree with the old text (FP_REF_ROOT), F1 fails. In-memory/hermetic, no traffic/firewall change."
# meta:input="cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:inventory.binaries="bash,mktemp"
# meta:inventory.env_vars="FP_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_fingerprint_advice_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="health"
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
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 health: fingerprint MISMATCH advice ==="
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
# stub nftban-core: exit code and output from the fixture; every call is logged
cat > "$SB/nftban-core" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$SB/calls"
cat "$SB/out" 2>/dev/null
exit "$(cat "$SB/rc")"
EOF
chmod 0755 "$SB/nftban-core"

# fp <root> <rc> <stdout> : runs the REAL check of <root>; prints "RES=<r> NW=<n>" then the warnings
fp(){
    printf '%s' "$2" > "$SB/rc"; printf '%s\n' "$3" > "$SB/out"
    env -i PATH="/usr/bin:/bin" SB="$SB" NFTBAN_CORE_BIN="$SB/nftban-core" ROOT="$1" bash -c '
        set -uo pipefail
        IFS=$'"'"'\n\t'"'"'
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_UNKNOWN=6
        declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        # shellcheck source=/dev/null
        source "$ROOT/cli/lib/nftban/core/nftban_health_checks_security.sh" >/dev/null 2>&1
        rc=0; nftban_health_check_ruleset_fingerprint >/dev/null 2>&1 || rc=$?
        echo "RC=$rc RES=${NFTBAN_HEALTH_RESULTS[ruleset_fingerprint]:-unset} NW=${#NFTBAN_HEALTH_WARNINGS[@]}"
        printf "W: %s\n" "${NFTBAN_HEALTH_WARNINGS[@]+"${NFTBAN_HEALTH_WARNINGS[@]}"}"' 2>&1
}

f1(){ # the arm that must fail on the old text
    local r; r="$(fp "$1" 2 "MISMATCH")"
    if [[ "$r" == *"RES=1 NW=1"* && "$r" == *"W: SECURITY: nftban ruleset fingerprint MISMATCH"* \
          && "$r" == *"Inspect first with 'nftban-core verify-rules'"* \
          && "$r" == *"rules NFTBan did not create are removed"* \
          && "$r" == *"'nftban firewall forward status', then 'nftban firewall forward migrate'"* ]]; then
        ok "F1 MISMATCH -> one WARNING naming what a rebuild removes and the forward migrate path"
    else no "F1" "$(tr '\n' '|' <<<"$r")"; fi
}

f1 "$REPO"

r="$(fp "$REPO" 0 "OK")"
[[ "$r" == *"RES=0 NW=0"* ]] && ok "F2 (negative) verify-rules OK -> no warning" || no "F2" "$(tr '\n' '|' <<<"$r")"

r="$(fp "$REPO" 0 "BASELINE_MISSING")"
[[ "$r" == *"RES=1 NW=1"* && "$r" == *"Ruleset fingerprint baseline not captured yet"* ]] \
    && ok "F3 BASELINE_MISSING -> the baseline warning, unchanged" || no "F3" "$(tr '\n' '|' <<<"$r")"

r="$(fp "$REPO" 3 "NFT_UNAVAILABLE")"
[[ "$r" == *"RES=0 NW=0"* ]] && ok "F4 (negative) NFT_UNAVAILABLE -> no finding" || no "F4" "$(tr '\n' '|' <<<"$r")"

r="$(fp "$REPO" 4 "BASELINE_OUTDATED")"
[[ "$r" == *"RES=1 NW=1"* && "$r" == *"baseline must be captured again"*"were NOT verified"*"rules NFTBan did not create are removed"* && "$r" != *MISMATCH* && "$r" != *"rule injection"* ]] \
    && ok "F6 (v1.242) BASELINE_OUTDATED -> one WARNING: capture again, nothing verified, no MISMATCH" || no "F6" "$(tr '\n' '|' <<<"$r")"

calls="$(sort -u "$SB/calls" 2>/dev/null)"
[[ "$calls" == "verify-rules" ]] && ok "F5 read-only: only 'verify-rules' was called" || no "F5" "calls: $(tr '\n' '|' <<<"$calls")"

if [[ -n "${FP_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FP_REF_ROOT (expect F1 to FAIL there)"
    before=$FAIL; f1 "$FP_REF_ROOT" >/dev/null
    if (( FAIL > before )); then FAIL=$before; ok "control: F1 fails on the reference tree"
    else no "control" "F1 passed on the reference tree (the test does not discriminate)"; fi
fi

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
