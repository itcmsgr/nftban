#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 FS-NOFOLLOW gate: the named safe writers' arguments are classified at the caller
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="fs_nofollow_helper_boundary_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 FS-NOFOLLOW-001 shell engine (scripts/ci/fs_nofollow_shell_scan.py). The engine resolved a function's positional arguments from every call site, so a caller's nftban_atomic_write into a controlled directory was re-reported inside the helper body (its internal mv -T) as an unresolved write into that directory. Now only the positional arguments of the named safe writers (SAFE_WRITER_FNS: nftban_atomic_write, nftban_atomic_append, each with its own refusal tests in file_ops_nofollow_v1241_test.sh) stop at the caller. Hermetic fixture root (the real build/fhs-spec.yaml, the real core/nftban_file_ops.sh plus one appended raw function, one caller file). G1 the caller's helper call is its own row (helper kind). G2 a raw by-name mv into the same directory in the caller file is still a finding. G3 the helper body is not re-reported with the caller's directory. G4 a new function in nftban_file_ops.sh that does a raw mv on its first argument, called with a controlled directory, is still reported (fails on a scanner that skips the whole file). Set FNB_SCANNER to another scanner file to test a variant."
# meta:input="scripts/ci/fs_nofollow_shell_scan.py, build/fhs-spec.yaml, cli/lib/nftban/core/nftban_file_ops.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,python3,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,python3,grep"
# meta:inventory.env_vars="FNB_SCANNER"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="fs_nofollow_helper_boundary_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="fs-nofollow"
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
REPO="$(cd "$HERE/../../../.." && pwd)"
SCANNER="${FNB_SCANNER:-$REPO/scripts/ci/fs_nofollow_shell_scan.py}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }
command -v python3 >/dev/null 2>&1 && [[ -f "$SCANNER" ]] || { echo "NOT_EXECUTED: python3 or the scanner is missing (precondition, not a verdict)"; exit 2; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/build" "$W/cli/lib/nftban/core" "$W/cli/x"
cp "$REPO/build/fhs-spec.yaml" "$W/build/"
cp "$REPO/cli/lib/nftban/core/nftban_file_ops.sh" "$W/cli/lib/nftban/core/"
# G4 subject: a new, non-helper function in the helper file.
cat >> "$W/cli/lib/nftban/core/nftban_file_ops.sh" <<'FX'

fnb_raw_publish() {
    mv -f "$1.tmp" "$1"
}
FX
cat > "$W/cli/x/caller.sh" <<'FX'
viahelper() {
    printf 'v\n' | nftban_atomic_write "$1"
}
rawwrite() {
    echo v > "$1.tmp" && mv -f "$1.tmp" "$1"
}
viahelper /var/cache/nftban/stats/a.cache
rawwrite /var/cache/nftban/stats/b.cache
fnb_raw_publish /var/cache/nftban/stats/c.cache
FX
rows=$(python3 "$SCANNER" "$W" 2>/dev/null)
[[ -n "$rows" ]] || { echo "NOT_EXECUTED: the scanner produced no rows"; exit 2; }
H="cli/lib/nftban/core/nftban_file_ops.sh"

echo "=== FS-NOFOLLOW shell engine: safe-writer boundary ==="
grep -qP '^R\tcli/x/caller.sh\t2\tnftban_atomic_write\t/var/cache/nftban/stats/a.cache' <<<"$rows" \
    && ok "G1 the caller's helper call is its own row (helper kind)" || no "G1 caller helper row missing"
grep -qP '^R\tcli/x/caller.sh\t5\tcp/mv/install/ln dest\t/var/cache/nftban/stats/b.cache' <<<"$rows" \
    && ok "G2 a raw by-name mv in the caller file is still a finding" || no "G2 raw mv not reported"
n=$(grep -P "^[RU]\t$H\t" <<<"$rows" | grep -E '/var/cache/nftban/stats/a\.cache|IN-SCOPE-PREFIX' | grep -vc 'c\.cache')
[[ $n -eq 0 ]] && ok "G3 the helper body is not re-reported with the caller's directory" || no "G3 reported $n time(s)"
grep -qP "^R\t$H\t[0-9]+\tcp/mv/install/ln dest\t/var/cache/nftban/stats/c.cache" <<<"$rows" \
    && ok "G4 a raw mv in a new non-helper function of the helper file is still reported" || no "G4 not reported"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
