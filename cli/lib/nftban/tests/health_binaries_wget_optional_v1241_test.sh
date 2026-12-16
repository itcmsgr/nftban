#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 UX-2: health does not require wget
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health-binaries-wget-optional-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_binaries_wget_optional_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-binaries"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-HEALTH-REQUIRES-WGET-NOT-A-PACKAGE-DEPENDENCY-FALSE-ERROR (v1.241 UX-2). Up to v1.240 nftban_health_check_binaries listed wget as required, so a stock EL10 host without wget got 'Missing required binaries: wget' and health summary rc 2, although neither the RPM Requires nor the DEB Depends name wget. Runs the REAL nftban_health_check_binaries with PATH limited to stub binaries: every required tool present and wget absent -> OK, no error; curl absent -> ERROR naming curl (negative arm: real detection kept). Authority check: wget is not a package dependency, and every package-provided tool in the required list (jq, curl, socat) is one. Run against the v1.240 tree the no-wget arm FAILS (negative control). Hermetic."
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_core.sh,packaging/build_nftban.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
SRC="$LIB_DIR/core/nftban_health_checks_core.sh"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

awk '/^nftban_health_check_binaries\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC" > "$W/fn.sh"
mkdir -p "$W/bin" "$W/lib/bin"
for b in nft systemctl journalctl awk sed grep jq curl socat; do printf '#!/bin/sh\n' > "$W/bin/$b"; chmod +x "$W/bin/$b"; done
for b in nftban-core nftband; do printf '#!/bin/sh\n' > "$W/lib/bin/$b"; chmod +x "$W/lib/bin/$b"; done
BASH_BIN="$(command -v bash)"

# run_check: prints "rc=<n> errors=<joined>" using only $W/bin on PATH
run_check() {
    env -i PATH="$W/bin" NFTBAN_LIB_DIR="$W/lib" "$BASH_BIN" -c '
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2
        declare -a NFTBAN_HEALTH_ERRORS=(); declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
        source "$1"
        rc=0; nftban_health_check_binaries || rc=$?
        echo "rc=$rc errors=${NFTBAN_HEALTH_ERRORS[*]:-}"
    ' _ "$W/fn.sh" 2>&1
}

echo "[1] no wget, every required tool present"
out=$(run_check)
[[ "$out" == "rc=0 errors=" ]] && ok "no wget -> OK, no error" || bad "no wget gave: $out"

echo "[2] negative arm: a real required tool missing is still an ERROR"
rm -f -- "$W/bin/curl"
out=$(run_check)
[[ "$out" == "rc=2 "*"Missing required binaries: curl"* ]] && ok "curl missing -> ERROR naming curl" || bad "curl missing gave: $out"
[[ "$out" != *wget* ]] && ok "the error does not name wget" || bad "error still names wget: $out"

echo "[3] authority: package dependencies"
deps=$(grep -E '^Requires:|^Depends:' "$ROOT/packaging/build_nftban.sh")
grep -qw wget <<<"$deps" && bad "wget IS a package dependency (then it may be required)" || ok "wget is not a package dependency"
for t in jq curl socat; do
    grep -qw "$t" <<<"$deps" && ok "$t is a package dependency" || bad "$t is required by health but not a package dependency"
done

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
