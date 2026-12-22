#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D22: R-6 of check-artifact-class-authority.sh fails a root-owned
# directory left under a recursive service-account file rule
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="class_authority_r6_root_dir_sweep_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D22 class gate. The REAL scripts/ci/check-artifact-class-authority.sh runs in a fixture tree (copies of the script, build/fhs-spec.yaml and internal/logretention/inventory.go). C: the repository spec passes R-6. N1: the generated/ exclusion removed from the recursive /var/lib/nftban rule -> R-6 FAILS naming /var/lib/nftban/generated and generated/logrotate, overall FAIL. N2: the trust/ exclusion removed -> R-6 FAILS naming trust and trust/cache. N3: an exclusion of a nftban-owned directory removed (none exists; a root-owned one is re-owned to nftban) -> R-6 passes (D13 directories are out of scope by design). Static; no host access."
# meta:input="scripts/ci/check-artifact-class-authority.sh,build/fhs-spec.yaml,internal/logretention/inventory.go (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,python3,mktemp,sed,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,python3,mktemp,sed,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="class_authority_r6_root_dir_sweep_v1241_test"
# meta:ta.owner="packaging"
# meta:ta.module="install-update-package"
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
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
fixture() { # fixture <name> -> tree path; spec copied unchanged
    local t="$W/$1"
    mkdir -p "$t/scripts/ci" "$t/build" "$t/internal/logretention"
    cp "$REPO/scripts/ci/check-artifact-class-authority.sh" "$t/scripts/ci/"
    cp "$REPO/build/fhs-spec.yaml" "$t/build/"
    cp "$REPO/internal/logretention/inventory.go" "$t/internal/logretention/"
    printf '%s' "$t"
}
RC=0; out=""
r6() { # r6 <tree>: R-6 section + RESULT line in $out, rc of the check in $RC (current shell)
    bash "$1/scripts/ci/check-artifact-class-authority.sh" > "$W/check.out" 2>&1; RC=$?
    out=$(sed -n '/=== R-6/,$p' "$W/check.out")
}
drop_exclude() { # drop_exclude <tree> <path>: remove that line from the exclude list
    local n
    n=$(grep -c "^      - \"$2\"$" "$1/build/fhs-spec.yaml")
    [[ "$n" == 1 ]] || { echo "fixture: exclude line for $2 found $n times" >&2; return 1; }
    sed -i "\\#^      - \"$2\"\$#d" "$1/build/fhs-spec.yaml"
}

echo "=== C. repository spec ==="
t=$(fixture c); r6 "$t"
if grep -q "^  \[PASS\] no root-owned directory under the" <<<"$out"; then ok "R-6 passes on the repository spec"
else no "R-6 on the repository spec" "$(head -n 4 <<<"$out" | tr '\n' '|')"; fi

echo "=== N1. generated/ exclusion removed ==="
t=$(fixture n1); drop_exclude "$t" /var/lib/nftban/generated || no "fixture"
r6 "$t"
if grep -q "^  \[FAIL\] 2 root-owned directories" <<<"$out" && grep -q "/var/lib/nftban/generated  <-" <<<"$out" \
   && grep -q "/var/lib/nftban/generated/logrotate  <-" <<<"$out" && [[ $RC -ne 0 ]]; then
    ok "R-6 fails naming generated and generated/logrotate; the check exits non-zero"
else no "N1" "rc=$RC $(head -n 4 <<<"$out" | tr '\n' '|')"; fi

echo "=== N2. trust/ exclusion removed ==="
t=$(fixture n2); drop_exclude "$t" /var/lib/nftban/trust || no "fixture"
r6 "$t"
if grep -q "/var/lib/nftban/trust  <-" <<<"$out" && grep -q "/var/lib/nftban/trust/cache  <-" <<<"$out" && [[ $RC -ne 0 ]]; then
    ok "R-6 fails naming trust and trust/cache; the check exits non-zero"
else no "N2" "rc=$RC $(head -n 4 <<<"$out" | tr '\n' '|')"; fi

echo "=== N3. scope: a service-account-owned directory is not judged (D13) ==="
# generated/ exclusion removed AND both generated directories re-owned to nftban in the fixture:
# nothing root-owned remains under the rule, so R-6 must pass.
t=$(fixture n3); drop_exclude "$t" /var/lib/nftban/generated || no "fixture"
python3 - "$t/build/fhs-spec.yaml" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
for d in ("/var/lib/nftban/generated", "/var/lib/nftban/generated/logrotate"):
    s, n = re.subn(r'(    - path: ' + re.escape(d) + r'\n(?:      .*\n)*?      owner: )root', r'\1nftban', s, count=1)
    assert n == 1, d
open(p, "w").write(s)
PY
r6 "$t"
if grep -q "^  \[PASS\] no root-owned directory under the" <<<"$out"; then ok "R-6 does not judge nftban-owned directories"
else no "N3" "$(head -n 4 <<<"$out" | tr '\n' '|')"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
