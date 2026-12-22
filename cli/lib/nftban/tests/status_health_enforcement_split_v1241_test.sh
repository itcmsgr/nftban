#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status: health is health, enforcement is enforcement (SB1, SB2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_health_enforcement_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 owner SB1/SB2 (2026-12-13), recovered from lane/v1241-status-sb (70de1183b, 70f5f33c0). Runs the REAL cmd_status.sh code in strict child shells (set -Eeuo pipefail, IFS newline/tab): output_brief (sourced) and the status Health line (extracted). No health result, UNKNOWN or an unrecognised value is unknown, never derived from the enforcement state; a health ERROR while the firewall is PROTECTED is shown as an error. Exit codes of status --brief are unchanged. Hermetic: fixture files and function stubs only, no traffic, no firewall change."
#
# meta:input="health cache fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sed,awk"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,sed,awk"
# meta:inventory.env_vars="NFTBAN_CACHE_DIR,NFTBAN_STATE_DIR,NFTBAN_LIB_DIR,NFTBAN_TEST_SUBJECT_LIB"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_health_enforcement_split_v1241_test"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="${NFTBAN_TEST_SUBJECT_LIB:-$LIB}/cli/cmd_status.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_sb.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cache/health" "$T/state" "$T/empty" "$T/lib/core"
BASH_BIN="$(command -v bash)"
STRICT='set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"

cache() { if [[ -n "$1" ]]; then printf '%s\n' "$1" > "$T/cache/health/health_status.cache"; else rm -f "$T/cache/health/health_status.cache"; fi; }

# ---------------------------------------------------------------------------
echo "=== SB1/SB2: status --brief 5th word = health only; rc from enforcement ==="
# brief <enforcement>: the real output_brief from the sourced cmd_status.sh.
brief() {
    env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIB" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" \
        NFTBAN_CONFIG_DIR="$T/empty" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.241.0 FX_STATE="$1" \
        "$BASH_BIN" -c '
        set +e; source "$1" >/dev/null 2>&1; trap - ERR
        _nftban_protection_state() { echo "$FX_STATE"; }
        _status_package_consistency() { echo ""; }
        _status_overall_state() { echo "$1"; }
        nftban_stats_count_active_bans() { echo 7; }; nftban_stats_count_whitelist() { echo 3; }
        '"$STRICT"'
        rc=0; out=$(output_brief) || rc=$?
        echo "$out RC=$rc"' _ "$SRC" 2>&1
}
cache ERROR;     out=$(brief PROTECTED)
[[ "$out" == "PROTECTED | v"*" | 7 banned | 3 whitelisted | errors RC=0" ]] && ok "B1 health ERROR while PROTECTED: 'errors', rc 0 (was 'info')" || bad "B1: $out"
cache CRITICAL;  out=$(brief PROTECTED)
[[ "$out" == *"| errors RC=0" ]] && ok "B2 CRITICAL while PROTECTED: errors" || bad "B2: $out"
cache WARNING;   out=$(brief PROTECTED)
[[ "$out" == *"| info RC=0" ]] && ok "B3 WARNING: info (Option B keeps info for warnings)" || bad "B3: $out"
cache PROTECTED; out=$(brief PROTECTED)
[[ "$out" == *"| protected RC=0" ]] && ok "B4 cache PROTECTED (health check writer): protected" || bad "B4: $out"
cache OK;        out=$(brief PROTECTED)
[[ "$out" == *"| protected RC=0" ]] && ok "B5 cache OK (banner writer): protected" || bad "B5: $out"
cache "";        out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B6 no health result while PROTECTED: unknown, not derived 'protected'" || bad "B6: $out"
cache UNKNOWN;   out=$(brief DOWN)
[[ "$out" == "DOWN | "*"| unknown RC=2" ]] && ok "B7 UNKNOWN cache while DOWN: unknown (not derived 'errors'), rc 2 unchanged" || bad "B7: $out"
cache "garbled"; out=$(brief PROTECTED)
[[ "$out" == *"| unknown RC=0" ]] && ok "B8 unrecognised cache value: unknown (was 'protected')" || bad "B8: $out"
cache PROTECTED; out=$(brief DEGRADED)
[[ "$out" == "DEGRADED | "*"| protected RC=1" ]] && ok "B9 DEGRADED with a clean health result: rc 1 unchanged" || bad "B9: $out"

# ---------------------------------------------------------------------------
echo "=== SB1/SB2: status Health roll-up line ==="
# The roll-up exactly as shipped: from the cache read in _status_section_health to its nftban_kv line.
awk '/^_status_section_health\(\) \{/{f=1} f && /local health_cache=/{p=1} p{print} p && /nftban_kv "Health"/{exit}' "$SRC" > "$T/hl_body.sh"
grep -q 'nftban_kv "Health"' "$T/hl_body.sh" || { echo "PRECONDITION_MISSING: Health roll-up in $SRC" >&2; exit 1; }
{ echo '_hl() {'; cat "$T/hl_body.sh"; echo '}'; } > "$T/hl.sh"
hl() {
    env -i PATH="/usr/bin:/bin" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_STATE_DIR="$T/state" protection_state=PROTECTED "$BASH_BIN" -c '
        '"$STRICT"'
        nftban_kv() { printf "%s=%s\n" "$1" "$2"; }
        source "$1"; _hl' _ "$T/hl.sh" 2>&1
}
cache ERROR;     out=$(hl)
[[ "$out" == "Health=ERROR" ]] && ok "H1 health ERROR: Health line says ERROR (was 'OK (info notices)' while PROTECTED)" || bad "H1: $out"
cache "";        out=$(hl)
[[ "$out" == "Health=UNKNOWN (no health check result recorded)" ]] && ok "H2 no health result: UNKNOWN, not derived from the State" || bad "H2: $out"
cache PROTECTED; out=$(hl)
[[ "$out" == "Health=PROTECTED" ]] && ok "H3 clean result unchanged" || bad "H3: $out"
grep -q 'info notices' "$T/hl_body.sh" && bad "H4 the 'OK (info notices)' relabel is still in the roll-up" || ok "H4 no relabel left in the roll-up"

# ---------------------------------------------------------------------------
echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
