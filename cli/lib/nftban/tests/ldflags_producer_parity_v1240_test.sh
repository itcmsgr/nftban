#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 ldflags producer parity (build.sh vs SLSA builder configs)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="ldflags_producer_parity_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 OPEN-RELEASE-BUILD-PRODUCER-ENUMERATION-INCOMPLETE. v1.232.0 injected pkg/version.BuildSource in build.sh only; .github/slsa/nftban-core.yml is a second, independent producer with its own -X list, so the published standalone nftban-core read 'source unknown'. Runs the real scripts/ci/check-ldflags-target-authority.sh against throwaway fixture trees (a copy of the script under <fixture>/scripts/ci, so ROOT resolves to the fixture) and against the repository itself. Asserts: the repository passes; an SLSA config missing a target that build.sh sets FAILS (the v1.232.0 shape, reproduced); an SLSA-only target FAILS; a -X that appears only in a comment does not count; the declared BuildDate exemption passes; no SLSA config at all FAILS. Negative control: the same fixture with BuildSource added to the SLSA config passes."
# meta:input="None (fixture trees under TMPDIR)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,grep,sed,sort,mktemp,cp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep,sed,sort,mktemp,cp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ldflags_producer_parity_v1240_test"
# meta:ta.owner="release"
# meta:ta.module="build-provenance"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
CHECK="$REPO_ROOT/scripts/ci/check-ldflags-target-authority.sh"

[[ -r "$CHECK" ]] || { echo "NOT_EXECUTED: missing $CHECK" >&2; exit 2; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

PASS=0; FAIL=0; FAILED_TESTS=()
ok()  { printf "  [PASS] %s\n" "$1"; PASS=$((PASS + 1)); }
bad() { printf "  [FAIL] %s\n         %s\n" "$1" "${2:-}"; FAIL=$((FAIL + 1)); FAILED_TESTS+=("$1"); }

M="github.com/itcmsgr/nftban"

# mkroot DIR SLSA_BODY — a minimal tree the check can resolve: go.mod, the four
# pkg/version string vars, a build.sh with the four -X targets, and one SLSA
# config whose ldflags block is SLSA_BODY ("" = no SLSA config at all).
mkroot() {
    local d="$1" slsa="$2"
    mkdir -p "$d/scripts/ci" "$d/pkg/version"
    cp "$CHECK" "$d/scripts/ci/"
    printf 'module %s\n\ngo 1.26\n' "$M" > "$d/go.mod"
    printf 'package version\n\nvar Version = "dev"\nvar GitCommit = "dev"\nvar BuildDate = "unknown"\nvar BuildSource = "unknown"\n' \
        > "$d/pkg/version/version.go"
    {
        printf 'LDFLAGS="-s -w \\\n'
        printf '  -X %s/pkg/version.Version=$VERSION \\\n' "$M"
        printf '  -X %s/pkg/version.GitCommit=$GIT_COMMIT \\\n' "$M"
        printf '  -X %s/pkg/version.BuildDate=$BUILD_DATE \\\n' "$M"
        printf '  -X %s/pkg/version.BuildSource=$BUILD_SOURCE"\n' "$M"
    } > "$d/build.sh"
    if [[ -n "$slsa" ]]; then
        mkdir -p "$d/.github/slsa"
        printf 'version: 1\nldflags:\n  - -s -w\n%s\n' "$slsa" > "$d/.github/slsa/nftban-core.yml"
    fi
}
X_VER="  - -X $M/pkg/version.Version={{ .Env.VERSION }}"
X_GIT="  - -X $M/pkg/version.GitCommit={{ .Env.GIT_COMMIT }}"
X_SRC="  - -X $M/pkg/version.BuildSource={{ .Env.SOURCE_KIND }}:{{ .Env.SOURCE_REF }}"
X_DATE="  - -X $M/pkg/version.BuildDate={{ .Env.DATE }}"

# run_check DIR → RC / OUT
run_check() {
    RC=0
    OUT="$(bash "$1/scripts/ci/check-ldflags-target-authority.sh" 2>&1)" || RC=$?
}

echo "=== A. the repository itself ==="
RC=0; OUT="$(bash "$CHECK" 2>&1)" || RC=$?
if [[ "$RC" -eq 0 && "$OUT" == *"=== ldflags producer parity ==="* ]]; then
    ok "A1 the current tree passes, parity section ran"
else
    bad "A1 the current tree passes, parity section ran" "rc=$RC; tail: ${OUT: -400}"
fi

echo "=== B. the v1.232.0 shape: SLSA config without BuildSource ==="
R="$SANDBOX/b"; mkroot "$R" "$X_VER"$'\n'"$X_GIT"
run_check "$R"
if [[ "$RC" -ne 0 && "$OUT" == *"build.sh sets $M/pkg/version.BuildSource but .github/slsa/nftban-core.yml does not"* ]]; then
    ok "B1 a target build.sh sets but the SLSA config does not FAILS"
else
    bad "B1 a target build.sh sets but the SLSA config does not FAILS" "rc=$RC"
fi

echo "=== C. negative control: same tree with BuildSource added ==="
R="$SANDBOX/c"; mkroot "$R" "$X_VER"$'\n'"$X_GIT"$'\n'"$X_SRC"
run_check "$R"
if [[ "$RC" -eq 0 && "$OUT" == *"does not set $M/pkg/version.BuildDate (declared exemption)"* ]]; then
    ok "C1 full parity passes; BuildDate absence is the declared exemption"
else
    bad "C1 full parity passes; BuildDate absence is the declared exemption" "rc=$RC; tail: ${OUT: -400}"
fi

echo "=== D. a -X only in a comment does not count ==="
R="$SANDBOX/d"; mkroot "$R" "$X_VER"$'\n'"$X_GIT"$'\n'"  # -X $M/pkg/version.BuildSource=x"
run_check "$R"
if [[ "$RC" -ne 0 && "$OUT" == *"BuildSource but .github/slsa/nftban-core.yml does not"* ]]; then
    ok "D1 a commented-out -X is not an injection"
else
    bad "D1 a commented-out -X is not an injection" "rc=$RC"
fi

echo "=== E. an SLSA-only target ==="
R="$SANDBOX/e"; mkroot "$R" "$X_VER"$'\n'"$X_GIT"$'\n'"$X_SRC"
# drop BuildSource from build.sh: now the SLSA config sets a target build.sh does not
sed -i '/BuildSource/d; s/BUILD_DATE \\$/BUILD_DATE"/' "$R/build.sh"
run_check "$R"
if [[ "$RC" -ne 0 && "$OUT" == *"nftban-core.yml sets $M/pkg/version.BuildSource but build.sh does not"* ]]; then
    ok "E1 a target only the SLSA config sets FAILS"
else
    bad "E1 a target only the SLSA config sets FAILS" "rc=$RC; tail: ${OUT: -400}"
fi

echo "=== F. no SLSA config at all ==="
R="$SANDBOX/f"; mkroot "$R" ""
run_check "$R"
if [[ "$RC" -ne 0 && "$OUT" == *"no SLSA builder config"* ]]; then
    ok "F1 a missing second producer FAILS (never an empty pass)"
else
    bad "F1 a missing second producer FAILS (never an empty pass)" "rc=$RC"
fi

echo "=== G. the exemption is for BuildDate in that config only ==="
R="$SANDBOX/g"; mkroot "$R" "$X_VER"$'\n'"$X_GIT"$'\n'"$X_SRC"$'\n'"$X_DATE"
mv "$R/.github/slsa/nftban-core.yml" "$R/.github/slsa/other.yml"
sed -i '/BuildDate/d' "$R/.github/slsa/other.yml"
run_check "$R"
if [[ "$RC" -ne 0 && "$OUT" == *"BuildDate but .github/slsa/other.yml does not"* ]]; then
    ok "G1 the BuildDate exemption does not extend to another SLSA config"
else
    bad "G1 the BuildDate exemption does not extend to another SLSA config" "rc=$RC"
fi

echo ""
echo "============================================================"
printf "Passed: %d  Failed: %d\n" "$PASS" "$FAIL"
if (( FAIL > 0 )); then
    printf "Failed tests:\n"; for t in "${FAILED_TESTS[@]}"; do printf "  - %s\n" "$t"; done
    exit 1
fi
exit 0
