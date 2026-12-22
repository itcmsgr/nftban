#!/usr/bin/env bash
# =============================================================================
# NFTBan - health fix polkit: a missing copy source is named, not "privileges" (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_fix_polkit_source_missing_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-HEALTH-FIX-POLKIT-DEB-SAYS-ELEVATED-PRIVILEGES-WHEN-SOURCE-MISSING: nftban_health_fix_polkit copies a missing rule file from NFTBAN_LIB_DIR/packaging/polkit-1/rules.d, which the DEB does not ship; it printed 'Source not found' and then '... could not be fixed (requires elevated privileges)', which sends the operator to sudo for a problem sudo does not solve. The REAL function is cut from core/nftban_health_fixes.sh (NFTBAN_TEST_SUBJECT can name another copy for the BEFORE run) and run with stub pkaction/systemctl and a stub nftban_distro_get_pkgmgr_cmd. T1 apt host, source missing: names the missing source, prints 'apt-get install --reinstall nftban-core', no 'elevated privileges', rc 1. T2 dnf host: 'dnf reinstall nftban-core'. T3 source present, rules dir writable: the rule is installed into the same rules dir as before (write target unchanged), rc 0. T4 (non-root only) source present, rules dir not writable: still 'requires elevated privileges'. Temp dirs only; nothing on the host is called."
# meta:input="cli/lib/nftban/core/nftban_health_fixes.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,mktemp,mkdir,chmod,grep,rm"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_fixes.sh"
# meta:inventory.binaries="bash,awk,mktemp,mkdir,chmod,grep,rm"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_POLKIT_RULES_DIR,NFTBAN_TEST_SUBJECT,PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_fix_polkit_source_missing_v1241_test"
# meta:ta.owner="health"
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$(cd "$HERE/.." && pwd)/core/nftban_health_fixes.sh}"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

body=$(awk '/^nftban_health_fix_polkit\(\) \{/ {p=1} p {print} p && /^\}/ {exit}' "$SUBJECT")
[[ -n "$body" ]] || { echo "FAIL: nftban_health_fix_polkit not found in $SUBJECT"; exit 1; }

T=$(mktemp -d); trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/bin"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/pkaction"
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls"\nexit 0\n' "$T" > "$T/bin/systemctl"
chmod +x "$T/bin/pkaction" "$T/bin/systemctl"

# run_fix PM-TYPE LIB-DIR RULES-DIR -> output, then "rc=N"
run_fix() {
    PM="$1" NFTBAN_LIB_DIR="$2" NFTBAN_POLKIT_RULES_DIR="$3" PATH="$T/bin:$PATH" BODY="$body" bash -c '
        nftban_distro_get_pkgmgr_cmd() { [[ "$1" == type ]] && echo "$PM"; }
        nftban_distro_get_polkit_dir() { echo "$NFTBAN_POLKIT_RULES_DIR"; }
        eval "$BODY"
        nftban_health_fix_polkit; echo "rc=$?"
    ' 2>&1
}

mkdir -p "$T/nolib" "$T/rules1" "$T/rules2"
echo "T1: apt host, rules missing, no copy source"
out=$(run_fix apt "$T/nolib" "$T/rules1")
if [[ "$out" == *"copy source is not installed on this host ($T/nolib/packaging/polkit-1/rules.d/10-nftban-systemd.rules)"* ]]; then
    ok "T1 the missing source is named"; else no "T1 missing source not named: [$out]"; fi
if [[ "$out" == *"restore with: apt-get install --reinstall nftban-core"* ]]; then
    ok "T1 the apt reinstall command is printed"; else no "T1 no apt reinstall command: [$out]"; fi
if [[ "$out" != *"elevated privileges"* ]]; then ok "T1 no 'elevated privileges'"; else no "T1 still says elevated privileges"; fi
if [[ "$out" == *"rc=1" ]]; then ok "T1 rc 1 (not fixed)"; else no "T1 rc: [$out]"; fi

echo "T2: dnf host"
out=$(run_fix dnf "$T/nolib" "$T/rules2")
if [[ "$out" == *"restore with: dnf reinstall nftban-core"* ]]; then ok "T2 the dnf reinstall command is printed"; else no "T2: [$out]"; fi

echo "T3: source present, rules dir writable (write target unchanged)"
mkdir -p "$T/lib/packaging/polkit-1/rules.d" "$T/rules3"
echo '// test rule' > "$T/lib/packaging/polkit-1/rules.d/10-nftban-systemd.rules"
echo '// test rule' > "$T/lib/packaging/polkit-1/rules.d/20-nftban-auditor.rules"
out=$(run_fix apt "$T/lib" "$T/rules3")
if [[ -f "$T/rules3/10-nftban-systemd.rules" && -f "$T/rules3/20-nftban-auditor.rules" && "$out" == *"rc=0" ]]; then
    ok "T3 installed into the rules dir, rc 0"; else no "T3: [$out]"; fi

if [[ $(id -u) -ne 0 ]]; then
    echo "T4: source present, rules dir not writable"
    mkdir -p "$T/rules4"; chmod 0555 "$T/rules4"
    out=$(run_fix apt "$T/lib" "$T/rules4")
    if [[ "$out" == *"requires elevated privileges"* && "$out" != *"restore with:"* && "$out" == *"rc=1" ]]; then
        ok "T4 a real permission failure still says elevated privileges"; else no "T4: [$out]"; fi
else
    echo "T4: skipped (root can write any directory)"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
