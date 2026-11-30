#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: Security Posture reports time synchronization (Time row)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="posture_time_sync_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 owner request 2026-11-30 'add ntp to checks'. Runs the REAL _collect_posture_info (cli/lib/nftban/lib/nftban_report_data.sh) under a hermetic PATH holding fake timedatectl/systemctl/chronyc. Arms: A synchronized + chronyd active -> POSTURE_TIME_SYNC=yes, SERVICE=chrony, offset read from chronyc tracking, row 'Time: synchronized (chrony)', NOT counted as an advisory; B NOT synchronized + no sync service active -> advisory count = arm A + 1, row 'Time: NOT synchronized (service: none)' in POSTURE_DETAILS, hint 'timedatectl status'; C timedatectl absent -> POSTURE_TIME_SYNC=unknown, UNKNOWN row, NOT counted (count = arm A). Non-vacuity: set NTP_SUBJECT_ROOT to an origin/main (pre-change) tree: arm B must FAIL there. Read-only; no service, clock, network or firewall contact."
# meta:input="cli/lib/nftban/lib/nftban_report_data.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,timeout,awk,grep"
# meta:inventory.files="cli/lib/nftban/lib/nftban_report_data.sh"
# meta:inventory.binaries="bash,mktemp,timeout,awk,grep"
# meta:inventory.env_vars="NTP_SUBJECT_ROOT,NFTBAN_AA_PROFILES_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="posture_time_sync_v1239_test"
# meta:ta.owner="security"
# meta:ta.module="posture"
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
REPO="${NTP_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban/lib/nftban_report_data.sh"
[[ -r "$LIB" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# Private PATH: real basic tools + per-arm fakes. Nothing else from the host.
REAL_TOOLS=(grep awk head tr cat sort id basename dirname env bash sed cut sha256sum stat date hostname timeout)
mkpath() {
    local d="$W/$1" t real; mkdir -p "$d"
    for t in "${REAL_TOOLS[@]}"; do
        real=$(command -v "$t" 2>/dev/null) || continue
        ln -sf "$real" "$d/$t"
    done
    printf '%s\n' "$d"
}
stub() { local d="$1" n="$2"; shift 2; { echo '#!/usr/bin/env bash'; printf '%s\n' "$@"; } >"$d/$n"; chmod +x "$d/$n"; }

# Run the REAL collector under PATH=$1; print KEY=VALUE lines.
collect() {
    (
        set +e
        export PATH="$1"
        export NFTBAN_AA_PROFILES_FILE="$1/.aa_profiles"   # hermetic MAC (absent)
        # shellcheck source=/dev/null
        source "$LIB" >/dev/null 2>&1
        declare -A P
        _collect_posture_info P 2>/dev/null
        local k
        for k in POSTURE_WARNINGS POSTURE_DETAILS POSTURE_TIME_SYNC POSTURE_TIME_SERVICE \
                 POSTURE_TIME_OFFSET_SEC POSTURE_TIME_SUMMARY POSTURE_TIME_HINT; do
            printf '%s=%s\n' "$k" "${P[$k]-__UNSET__}"
        done
    )
}
val() { local line; while IFS= read -r line; do [[ "$line" == "$2="* ]] && { printf '%s' "${line#*=}"; return; }; done <<<"$1"; }

# --- Arm A: synchronized, chronyd active, chronyc offset --------------------
DA=$(mkpath a)
stub "$DA" timedatectl 'case "$*" in *NTPSynchronized*) echo yes ;; *NTP*) echo yes ;; esac'
stub "$DA" systemctl '[[ "${3:-}" == chronyd ]] && exit 0; exit 3'
stub "$DA" chronyc 'echo "Reference ID    : 00000000 ()"' 'echo "System time     : 0.000012345 seconds slow of NTP time"'
RA=$(collect "$DA")
WA=$(val "$RA" POSTURE_WARNINGS)
if [[ "$(val "$RA" POSTURE_TIME_SYNC)" == yes && "$(val "$RA" POSTURE_TIME_SERVICE)" == chrony \
      && "$(val "$RA" POSTURE_TIME_SUMMARY)" == "Time: synchronized (chrony)" \
      && "$(val "$RA" POSTURE_TIME_OFFSET_SEC)" == "-0.000012345" \
      && "$(val "$RA" POSTURE_DETAILS)" != *"Time:"* && "$WA" =~ ^[0-9]+$ ]]; then
    ok "A synchronized+chrony -> OK row 'Time: synchronized (chrony)', offset -0.000012345, not in advisories"
else
    no "A synchronized+chrony -> OK" "$(printf '%s' "$RA" | tr '\n' ';')"
fi

# --- Arm B: NOT synchronized, no sync service active ------------------------
DB=$(mkpath b)
stub "$DB" timedatectl 'case "$*" in *NTPSynchronized*) echo no ;; *NTP*) echo no ;; esac'
stub "$DB" systemctl 'exit 3'
RB=$(collect "$DB")
WB=$(val "$RB" POSTURE_WARNINGS)
if [[ "$(val "$RB" POSTURE_TIME_SYNC)" == no && "$(val "$RB" POSTURE_TIME_SERVICE)" == none \
      && "$WB" =~ ^[0-9]+$ && "$WA" =~ ^[0-9]+$ && "$WB" -eq $((WA + 1)) \
      && "$(val "$RB" POSTURE_DETAILS)" == *"Time: NOT synchronized (service: none)"* \
      && "$(val "$RB" POSTURE_TIME_HINT)" == "timedatectl status" \
      && "$(val "$RB" POSTURE_TIME_OFFSET_SEC)" == "__UNSET__" ]]; then
    ok "B unsynchronized -> advisory +1 ($WA -> $WB), 'Time: NOT synchronized (service: none)', hint 'timedatectl status'"
else
    no "B unsynchronized -> advisory" "WA=$WA $(printf '%s' "$RB" | tr '\n' ';')"
fi

# --- Arm C: timedatectl absent -> UNKNOWN, not counted ----------------------
DC=$(mkpath c)
stub "$DC" systemctl '[[ "${3:-}" == chronyd ]] && exit 0; exit 3'
RC=$(collect "$DC")
WC=$(val "$RC" POSTURE_WARNINGS)
if [[ "$(val "$RC" POSTURE_TIME_SYNC)" == unknown && "$(val "$RC" POSTURE_TIME_SUMMARY)" == "Time: UNKNOWN"* \
      && "$WC" == "$WA" && "$(val "$RC" POSTURE_DETAILS)" != *"Time:"* ]]; then
    ok "C timedatectl absent -> UNKNOWN row, not counted ($WC == $WA)"
else
    no "C timedatectl absent -> UNKNOWN" "WA=$WA $(printf '%s' "$RC" | tr '\n' ';')"
fi

echo ""
echo "posture_time_sync_v1239: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
