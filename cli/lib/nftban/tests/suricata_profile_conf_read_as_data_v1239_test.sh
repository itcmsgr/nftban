#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: Suricata profile.conf is read as DATA, never sourced
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="suricata_profile_conf_read_as_data_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="SEC-ROOT-SOURCES-SERVICE-WRITABLE-SURICATA-PROFILE-CONF (v1.239). /etc/nftban/suricata/config/profile.conf ships 664 root:nftban (the watchdog rewrites it as the service account), but helpers/suricata_effective_config.sh::_suricata_ensure_profile_selected and the watchdog Suricata check SOURCED it, so a root `nftban watchdog` executed a file the service account can write. Drives the REAL _suricata_ensure_profile_selected in a fresh process on sandbox fixtures (NFTBAN_SURICATA_DIR in a temp dir, the shipped profiles/*.yaml copied in). Arms: A a value with a command substitution plus a separate command line -> no marker file is created, the profile resolves like auto-detection, one WARN; B a pinned value with an appended command -> no marker, WARN, standard; C pinned minimal -> minimal, no WARN; D pinned unknown name -> ignored (standard) + WARN; E last definition wins, single quotes and a trailing comment are data; F no shell `source` of profile.conf remains in the helper or the watchdog check. Non-vacuity: set SPC_SUBJECT_ROOT to an origin/main tree: A, B, D and F must FAIL there (the markers are created). Sandbox only; no Suricata, no firewall change."
# meta:input="cli/lib/nftban/helpers/suricata_effective_config.sh, cli/lib/nftban/core/nftban_watchdog_checks.sh, etc/nftban/suricata/profiles/*.yaml (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,cp"
# meta:inventory.files="cli/lib/nftban/helpers/suricata_effective_config.sh,cli/lib/nftban/core/nftban_watchdog_checks.sh"
# meta:inventory.binaries="bash,mktemp,grep,cp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_SURICATA_DIR,SPC_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="suricata_profile_conf_read_as_data_v1239_test"
# meta:ta.owner="suricata"
# meta:ta.module="suricata"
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
REPO="${SPC_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
HELPER="$LIB/helpers/suricata_effective_config.sh"
[[ -r "$HELPER" ]] || { echo "NOT_EXECUTED: subject missing: $HELPER" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# fixture: sandbox Suricata dir with the shipped profiles
mkdir -p "$W/sur/config" "$W/sur/profiles"
cp "$REPO"/etc/nftban/suricata/profiles/*.yaml "$W/sur/profiles/"

# run the REAL selector in a fresh process; stdout -> $W/out, stderr -> $W/err
select_profile() {
    : > "$W/out"; : > "$W/err"
    NFTBAN_LIB_DIR="$LIB" NFTBAN_SURICATA_DIR="$W/sur" SURICATA_CONFIG_DIR="$W/etc-suricata" \
        bash -c 'source "$1" && _suricata_ensure_profile_selected' _ "$HELPER" >"$W/out" 2>"$W/err"
    OUT="$(<"$W/out")"; ERR="$(<"$W/err")"
}
detected="$(NFTBAN_LIB_DIR="$LIB" NFTBAN_SURICATA_DIR="$W/sur" bash -c 'source "$1" && _suricata_detect_optimal_profile' _ "$HELPER" 2>/dev/null)"
echo "auto-detection on this host: $detected"
conf="$W/sur/config/profile.conf"
nowarn(){ [[ "$ERR" != *WARN* ]]; }

echo "A: command substitution in a value + a separate command line"
printf '%s\n' '# hostile' "NFTBAN_SURICATA_PROFILE=\$(touch $W/pwned)" "touch $W/pwned2" > "$conf"
select_profile
[[ ! -e "$W/pwned" ]] && ok "A: \$(...) in the value did not execute" || no "A: \$(...) executed" "marker $W/pwned created"
[[ ! -e "$W/pwned2" ]] && ok "A: the separate command line did not execute" || no "A: command line executed" "marker $W/pwned2 created"
[[ "$OUT" == "$detected" ]] && ok "A: resolves like auto ($OUT)" || no "A: resolved '$OUT'" "expected $detected"
[[ "$ERR" == *WARN* ]] && ok "A: one WARN" || no "A: no WARN" "stderr: $ERR"

echo "B: pinned value with an appended command"
printf '%s\n' 'NFTBAN_SURICATA_PROFILE_MODE=pinned' "NFTBAN_SURICATA_PROFILE=minimal; touch $W/pwned3" > "$conf"
select_profile
[[ ! -e "$W/pwned3" ]] && ok "B: the appended command did not execute" || no "B: appended command executed" "marker $W/pwned3 created"
[[ "$OUT" == "standard" ]] && ok "B: invalid value ignored -> standard" || no "B: resolved '$OUT'" "expected standard"
[[ "$ERR" == *WARN* ]] && ok "B: WARN" || no "B: no WARN" "stderr: $ERR"

echo "C: valid pinned minimal"
printf '%s\n' 'NFTBAN_SURICATA_PROFILE_MODE="pinned"' 'NFTBAN_SURICATA_PROFILE="minimal"' > "$conf"
select_profile
[[ "$OUT" == "minimal" ]] && ok "C: minimal" || no "C: resolved '$OUT'" "expected minimal"
nowarn && ok "C: no WARN" || no "C: unexpected WARN" "$ERR"

echo "D: pinned unknown profile name"
printf '%s\n' 'NFTBAN_SURICATA_PROFILE_MODE="pinned"' 'NFTBAN_SURICATA_PROFILE="bogus"' > "$conf"
select_profile
[[ "$OUT" == "standard" ]] && ok "D: unknown name ignored -> standard" || no "D: resolved '$OUT'" "expected standard"
[[ "$ERR" == *WARN* ]] && ok "D: WARN" || no "D: no WARN" "stderr: $ERR"

echo "E: last definition wins; single quotes and a trailing comment are data"
printf '%s\n' 'NFTBAN_SURICATA_PROFILE_MODE="pinned"' 'NFTBAN_SURICATA_PROFILE="minimal"' \
    "  NFTBAN_SURICATA_PROFILE='maximum'   # operator choice" > "$conf"
select_profile
[[ "$OUT" == "maximum" ]] && ok "E: maximum" || no "E: resolved '$OUT'" "expected maximum"
nowarn && ok "E: no WARN" || no "E: unexpected WARN" "$ERR"

echo "F: no shell source of profile.conf remains"
src_hits=""
for f in "$HELPER" "$LIB/core/nftban_watchdog_checks.sh"; do
    if grep -nE '^[[:space:]]*(source|\.)[[:space:]]+"?\$\{?profile_conf' "$f" >/dev/null 2>&1; then src_hits+=" ${f#"$REPO"/}"; fi
done
[[ -z "$src_hits" ]] && ok "F: helper + watchdog check read profile.conf as data" || no "F: source of profile.conf in" "$src_hits"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
