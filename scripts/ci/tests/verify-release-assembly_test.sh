#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# meta:name="verify-release-assembly_test"
# meta:type="script"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Hermetic tests for verify-release-assembly.sh: both modes exit 0 on a well-formed assembly (regression guard for the v1.221.1 push-path failure), mode-specific asset counts (push=12, dry-run=13), and negative cases (missing asset, wrong count, push-with-premature-SHA256SUMS, bad mode) fail closed. Parity is stubbed via the script's source-guard so the harness needs no real packages; real parity is exercised by the CI dry-run against real packages. v1.240: --expect-source is required; verify_binary_identity fails a binary whose --version source or commit differs from the expectation (stub binaries with real-format version lines); the SBOM must record the source commit in a document annotation."
# meta:inventory.files=""
# meta:inventory.binaries="bash"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
# This is a TEST HARNESS: it deliberately runs cases that exit non-zero and
# records PASS/FAIL rather than aborting. Every assertion below is guarded
# (`… || RC=$?`, `{ … } && ok || bad`), so errexit stays on for real bugs while
# expected non-zero results are captured, not fatal.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../verify-release-assembly.sh"
PASS=0; FAIL=0
ok(){ echo "[PASS] $1"; PASS=$((PASS+1)); }
bad(){ echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

# Build a well-formed base assembly (13 touched files) in a fresh dir.
mkfixture() {
    local d; d="$(mktemp -d)"
    ( cd "$d" || exit 1
      for i in ubuntu22.04 ubuntu24.04 ubuntu26.04 debian12 debian13; do : > "nftban-${i}-amd64.deb"; done
      for i in el9 el10 suse16; do : > "nftban-${i}-x86_64.rpm"; done
      : > nftband-linux-amd64
      # v1.240: the SBOM must record the source commit (verify_sbom_source).
      printf '{"spdxVersion":"SPDX-2.3","packages":[{"name":"x"}],"annotations":[{"annotationType":"OTHER","annotator":"Tool: nftban-release-workflow","annotationDate":"2026-12-06T00:00:00Z","comment":"source_commit=%s source_ref=refs/tags/v1.240.0"}]}\n' \
          "0123456789abcdef0123456789abcdef01234567" > sbom.spdx.json
      : > SHA256SUMS.build; : > MANIFEST.txt; : > VERIFY.txt )
    echo "$d"
}

# v1.229.9: --expect-commit is now REQUIRED authority, so the harness must model the
# real contract. A harness that omits it would describe an invocation the production
# caller cannot make (release.yml always passes ${{ github.sha }}), and every existing
# case would fail on argument validation instead of on the property it tests.
#   THE HARNESS MUST MODEL THE CONTRACT, NOT AN IMPOSSIBLE SUBSET OF IT.
FIXTURE_COMMIT="0123456789abcdef0123456789abcdef01234567"
# v1.240: --expect-source is required authority too (tag:<tag> on a tag push).
FIXTURE_SOURCE="tag:v1.240.0"

# run_case MODE DISTDIR STUB_PARITY_RC [EXTRA_ARGS...]  → sets global RC / LAST_OUT
run_case() {
    local mode="$1" dir="$2" prc="$3"; shift 3
    RC=0
    out="$(
        # shellcheck disable=SC1090
        source "$SCRIPT" 2>/dev/null || true
        verify_parity() { echo "EVIDENCE_PARITY=STUBBED(rc=$prc)"; return "$prc"; }
        if [ "$#" -gt 0 ]; then
            main --mode "$mode" --dist-dir "$dir" "$@"
        else
            main --mode "$mode" --dist-dir "$dir" --expect-commit "$FIXTURE_COMMIT" --expect-source "$FIXTURE_SOURCE"
        fi
    )" || RC=$?
    LAST_OUT="$out"
}

# run_case_raw MODE DISTDIR ARGS...  → invoke with EXACTLY the given extra args
run_case_raw() {
    local mode="$1" dir="$2"; shift 2
    RC=0
    out="$(
        # shellcheck disable=SC1090
        source "$SCRIPT" 2>/dev/null || true
        verify_parity() { echo "EVIDENCE_PARITY=STUBBED(rc=0)"; return 0; }
        # ⛔ Capture stderr too. Argument-validation diagnostics are written to stderr,
        # so a stdout-only capture makes a correctly-failing run look silent and the
        # assertion tests the harness rather than the script.
        #   DIAGNOSTIC ON STDERR != NO DIAGNOSTIC
        main --mode "$mode" --dist-dir "$dir" "$@" 2>&1
    )" || RC=$?
    LAST_OUT="$out"
}

# --- Positive: push mode exits 0 (THE v1.221.1 regression) ---
d="$(mkfixture)"
run_case push "$d" 0
{ [ "$RC" = 0 ] && grep -q 'EVIDENCE_ASSEMBLY_ASSET_COUNT=13' <<<"$LAST_OUT" && grep -q 'PASS (mode=push)' <<<"$LAST_OUT"; } \
  && ok "push mode: exit 0 (regression), assembly count 13" || bad "push mode positive (RC=$RC)"
grep -q 'EVIDENCE_SHA256SUMS_DEFERRED_TO_VERIFY_RELEASE=YES' <<<"$LAST_OUT" \
  && ok "push mode: SHA256SUMS deferred to verify-release" || bad "push mode SHA256SUMS deferral"
rm -rf "$d"

# --- Positive: dry-run mode exits 0, count 14, generates SHA256SUMS ---
d="$(mkfixture)"
run_case dry-run "$d" 0
{ [ "$RC" = 0 ] && grep -q 'EVIDENCE_ASSEMBLY_ASSET_COUNT=14' <<<"$LAST_OUT" && grep -q 'EVIDENCE_SHA256SUMS_GENERATED=YES' <<<"$LAST_OUT"; } \
  && ok "dry-run mode: exit 0, assembly count 14, SHA256SUMS generated" || bad "dry-run mode positive (RC=$RC)"
[ -f "$d/SHA256SUMS" ] && ok "dry-run mode: SHA256SUMS actually written" || bad "dry-run SHA256SUMS not written"
rm -rf "$d"

# --- Positive: RELATIVE --dist-dir (how release.yml invokes it) must work ---
# (regression guard: verify_parity cd's into a temp dir; a relative dist-dir would
#  break package extraction after that cd. The workflow passes `--dist-dir dist/packages`.)
d="$(mkfixture)"
parent="$(dirname "$d")"; sub="$(basename "$d")"
RC=0
out="$(
    cd "$parent" || exit 3
    # shellcheck disable=SC1090
    source "$SCRIPT" 2>/dev/null || true
    verify_parity() { echo "EVIDENCE_PARITY=STUBBED"; return 0; }
    main --mode push --dist-dir "$sub" --expect-commit "$FIXTURE_COMMIT" --expect-source "$FIXTURE_SOURCE"
)" || RC=$?
{ [ "$RC" = 0 ] && grep -q 'PASS (mode=push)' <<<"$out"; } \
  && ok "relative --dist-dir resolves (regression: parity path survives inner cd)" || bad "relative --dist-dir (RC=$RC)"
rm -rf "$d"

# --- Negative: missing asset (drop a DEB) ---
d="$(mkfixture)"; rm -f "$d/nftban-debian12-amd64.deb"
run_case push "$d" 0
{ [ "$RC" != 0 ] && grep -q 'expected DEB_COUNT=5' <<<"$LAST_OUT"; } \
  && ok "negative: missing DEB fails closed" || bad "negative missing DEB (RC=$RC)"
rm -rf "$d"

# --- Negative: wrong count (extra RPM) ---
d="$(mkfixture)"; : > "$d/nftban-el11-x86_64.rpm"
run_case push "$d" 0
{ [ "$RC" != 0 ] && grep -q 'expected RPM_COUNT=3' <<<"$LAST_OUT"; } \
  && ok "negative: extra RPM fails closed" || bad "negative extra RPM (RC=$RC)"
rm -rf "$d"

# --- Negative: missing metadata file (MANIFEST) ---
d="$(mkfixture)"; rm -f "$d/MANIFEST.txt"
run_case push "$d" 0
{ [ "$RC" != 0 ] && grep -q 'MANIFEST.txt MISSING' <<<"$LAST_OUT"; } \
  && ok "negative: missing MANIFEST fails closed" || bad "negative missing MANIFEST (RC=$RC)"
rm -rf "$d"

# --- Negative: push path must reject a premature SHA256SUMS ---
d="$(mkfixture)"; : > "$d/SHA256SUMS"
run_case push "$d" 0
{ [ "$RC" != 0 ] && grep -q 'SHA256SUMS must NOT be pre-present on the push path' <<<"$LAST_OUT"; } \
  && ok "negative: premature SHA256SUMS on push fails closed" || bad "negative premature SHA256SUMS (RC=$RC)"
rm -rf "$d"

# --- Negative: parity failure propagates (stub returns 1) ---
d="$(mkfixture)"
run_case push "$d" 1
[ "$RC" != 0 ] && ok "negative: parity failure propagates to non-zero exit" || bad "negative parity propagation (RC=$RC)"
rm -rf "$d"

# --- Negative: bad --mode ---
d="$(mkfixture)"
run_case bogus "$d" 0
[ "$RC" = 2 ] && ok "negative: invalid --mode exits 2" || bad "negative bad mode (RC=$RC)"
rm -rf "$d"

# --- Negative: missing --dist-dir ---
RC=0
# shellcheck disable=SC1090
out="$( source "$SCRIPT" 2>/dev/null || true; main --mode push --dist-dir /nonexistent/xyz )" || RC=$?
[ "$RC" = 2 ] && ok "negative: nonexistent dist-dir exits 2" || bad "negative nonexistent dist-dir (RC=$RC)"

echo "----------------------------------------"
# =============================================================================
# v1.229.9 — OPEN_RELEASE_IDENTITY_ASSERTION_IS_OPTIONAL_AND_SILENTLY_SKIPS
# Release identity is REQUIRED authority. It was previously optional and its
# consumer was dominated by `if [ -n "$EXPECT_COMMIT" ]`, so an absent value
# skipped the binding with no error and no evidence line.
#   EMPTY EXPECT_COMMIT != "CHECK NOT REQUESTED"
# =============================================================================
d="$(mkfixture)"

# N1 — required release mode with NO --expect-commit must fail, with a diagnostic.
run_case_raw push "$d"
{ [ "$RC" != 0 ] && grep -qi 'expect-commit is REQUIRED' <<<"$LAST_OUT"; } \
    && ok "N1 push without --expect-commit fails with an explicit diagnostic" \
    || bad "N1 push without --expect-commit did not fail loudly (rc=$RC)"

# N1b — dry-run is the PRE-PUBLICATION WITNESS on the same candidate SHA, so it must
# be exactly as strict. A dry-run allowed to omit identity would be weaker than the
# gate it exercises.
run_case_raw dry-run "$d"
{ [ "$RC" != 0 ] && grep -qi 'expect-commit is REQUIRED' <<<"$LAST_OUT"; } \
    && ok "N1b dry-run without --expect-commit fails identically to push" \
    || bad "N1b dry-run without --expect-commit was permitted (rc=$RC) — weaker than push"

# N3 — an explicitly-supplied EMPTY string must fail exactly like omission.
run_case_raw push "$d" --expect-commit ""
{ [ "$RC" != 0 ] && grep -qi 'expect-commit is REQUIRED' <<<"$LAST_OUT"; } \
    && ok "N3 explicit empty --expect-commit fails identically to omission" \
    || bad "N3 explicit empty --expect-commit was accepted (rc=$RC)"

# Non-hex and too-short identities are refused rather than silently compared.
run_case_raw push "$d" --expect-commit "not-a-sha"
[ "$RC" != 0 ] && ok "N3b non-hex --expect-commit refused" || bad "N3b non-hex accepted"
run_case_raw push "$d" --expect-commit "abc"
[ "$RC" != 0 ] && ok "N3c too-short --expect-commit refused" || bad "N3c too-short accepted"

# P1/P2 — with a well-formed identity, BOTH modes still pass (parity stubbed here;
# the real embedded-commit comparison runs against real packages in CI).
run_case push "$d" 0
[ "$RC" = 0 ] && ok "P2 push with --expect-commit passes" || bad "P2 push regressed (rc=$RC)"
run_case dry-run "$d" 0
[ "$RC" = 0 ] && ok "P1 dry-run with --expect-commit passes" || bad "P1 dry-run regressed (rc=$RC)"

# N4 — STRUCTURAL: the identity assertion must not be dominated by a presence test on
# its own input. Comments are stripped first: this file and the script both DISCUSS
# that pattern, and matching prose would make the control pass on prose alone.
#   MENTION != CODE
code_only="$(sed 's/[[:space:]]*#.*$//' "$SCRIPT")"
if grep -qE 'if \[ -n "\$EXPECT_COMMIT" \]' <<<"$code_only"; then
    bad "N4 the identity assertion is dominated by a presence test on its own input — the silent-skip defect is back"
else
    ok "N4 identity assertion is not dominated by a presence test on its own input"
fi
if grep -qE '^[[:space:]]*if \[ -z "\$EXPECT_COMMIT" \]' <<<"$code_only"; then
    ok "N4b required-field validation present in argument parsing"
else
    bad "N4b no required-field validation for EXPECT_COMMIT — absence would be silent again"
fi

rm -rf "$d"

# =============================================================================
# v1.240 — OPEN-RELEASE-TAG-PATH-DOES-NOT-AUTOMATICALLY-VERIFY-BUILD-SOURCE
# Every build.sh-produced binary in the assembly must declare the expected
# source kind (tag:vX.Y.Z on a tag push) as well as the expected commit.
# verify_binary_identity is exercised directly against stub binaries that print
# a real-format --version line (pkg/version.Line).
# =============================================================================
d="$(mkfixture)"
mkstub() {   # mkstub PATH VERSION_LINE
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q\n' "$2" > "$1"; chmod +x "$1"
}
mkstub "$d/good" "nftband v1.240.0 (git $FIXTURE_COMMIT, build 2026-12-06T00:00:00Z, source $FIXTURE_SOURCE)"
mkstub "$d/branch" "nftband v1.240.0 (git $FIXTURE_COMMIT, build 2026-12-06T00:00:00Z, source main)"
mkstub "$d/unknown" "nftband v1.240.0 (git $FIXTURE_COMMIT, build 2026-12-06T00:00:00Z, source unknown)"
mkstub "$d/nosource" "nftband v1.240.0 (git $FIXTURE_COMMIT, build 2026-12-06T00:00:00Z)"
mkstub "$d/othercommit" "nftband v1.240.0 (git fedcba9876543210fedcba9876543210fedcba98, build 2026-12-06T00:00:00Z, source $FIXTURE_SOURCE)"

# id_case BIN → RC / LAST_OUT from verify_binary_identity with the fixture expectations
id_case() {
    RC=0
    LAST_OUT="$(
        # shellcheck disable=SC1090
        source "$SCRIPT" 2>/dev/null || true
        # Both are read by the sourced verify_binary_identity.
        # shellcheck disable=SC2034
        EXPECT_COMMIT="$FIXTURE_COMMIT"
        # shellcheck disable=SC2034
        EXPECT_SOURCE="$FIXTURE_SOURCE"
        verify_binary_identity T "$1"
    )" || RC=$?
}
id_case "$d/good"
{ [ "$RC" = 0 ] && grep -q 'EVIDENCE_T_SOURCE_MATCH=YES' <<<"$LAST_OUT" && grep -q 'EVIDENCE_T_COMMIT_MATCH=YES' <<<"$LAST_OUT"; } \
    && ok "S1 a binary declaring the expected tag source and commit passes" || bad "S1 good binary rejected (rc=$RC)"
id_case "$d/branch"
{ [ "$RC" != 0 ] && grep -q "declares source 'main'" <<<"$LAST_OUT"; } \
    && ok "S2 a non-tag source on the tag path FAILS (the register's D1 gap)" || bad "S2 non-tag source accepted (rc=$RC)"
id_case "$d/unknown"
[ "$RC" != 0 ] && ok "S3 an uninjected 'source unknown' binary FAILS (the v1.232.0 SLSA shape)" || bad "S3 'unknown' accepted"
id_case "$d/nosource"
{ [ "$RC" != 0 ] && grep -q 'EMBEDDED_SOURCE=absent' <<<"$LAST_OUT"; } \
    && ok "S4 a binary with no source field FAILS" || bad "S4 missing source field accepted (rc=$RC)"
id_case "$d/othercommit"
[ "$RC" != 0 ] && ok "S5 a commit mismatch still FAILS" || bad "S5 commit mismatch accepted"
id_case "$d/does-not-exist"
[ "$RC" != 0 ] && ok "S6 a missing binary FAILS (no output is not a pass)" || bad "S6 missing binary accepted"

# S7/S8 — --expect-source is required authority, like --expect-commit.
run_case_raw push "$d" --expect-commit "$FIXTURE_COMMIT"
{ [ "$RC" = 2 ] && grep -qi 'expect-source is REQUIRED' <<<"$LAST_OUT"; } \
    && ok "S7 push without --expect-source fails with an explicit diagnostic" || bad "S7 missing --expect-source accepted (rc=$RC)"
run_case_raw dry-run "$d" --expect-commit "$FIXTURE_COMMIT" --expect-source ""
{ [ "$RC" = 2 ] && grep -qi 'expect-source is REQUIRED' <<<"$LAST_OUT"; } \
    && ok "S7b dry-run with an empty --expect-source fails like omission" || bad "S7b empty --expect-source accepted (rc=$RC)"
run_case_raw push "$d" --expect-commit "$FIXTURE_COMMIT" --expect-source "unknown"
[ "$RC" = 2 ] && ok "S8 --expect-source unknown is refused" || bad "S8 'unknown' expectation accepted (rc=$RC)"
run_case_raw push "$d" --expect-commit "$FIXTURE_COMMIT" --expect-source 'tag:v1 x'
[ "$RC" = 2 ] && ok "S8b --expect-source with a space is refused" || bad "S8b bad charset accepted (rc=$RC)"

# S9 — STRUCTURAL: verify_parity must call the identity check for all three
# build.sh-produced binaries in the assembly (comments stripped: MENTION != CODE).
code_only="$(sed 's/[[:space:]]*#.*$//' "$SCRIPT")"
for b in 'DEB_NFTBAND "$work/deb/x/usr/lib/nftban/bin/nftband"' \
         'DEB_NFTBAN_CORE "$work/deb/x/usr/lib/nftban/bin/nftban-core"' \
         'STANDALONE_NFTBAND "$dir/nftband-linux-amd64"'; do
    if grep -qF "verify_binary_identity $b" <<<"$code_only"; then
        ok "S9 verify_parity checks ${b%% *}"
    else
        bad "S9 verify_parity does not check ${b%% *}"
    fi
done
rm -rf "$d"

# =============================================================================
# v1.240 — OPEN-RELEASE-SBOM-DOES-NOT-RECORD-SOURCE-COMMIT
# The SBOM must carry a document annotation "source_commit=<expected sha> ...".
# =============================================================================
d="$(mkfixture)"
run_case push "$d" 0
{ [ "$RC" = 0 ] && grep -q "EVIDENCE_SBOM_SOURCE_COMMIT=$FIXTURE_COMMIT" <<<"$LAST_OUT"; } \
    && ok "B1 an SBOM annotated with the expected commit passes" || bad "B1 annotated SBOM rejected (rc=$RC)"
# B2 — syft's raw output shape: no annotations at all (the pre-v1.240 shape).
printf '{"spdxVersion":"SPDX-2.3","packages":[{"name":"x"}]}\n' > "$d/sbom.spdx.json"
run_case push "$d" 0
{ [ "$RC" != 0 ] && grep -q 'no document annotation recording source_commit' <<<"$LAST_OUT"; } \
    && ok "B2 an SBOM that does not record the source commit FAILS" || bad "B2 un-annotated SBOM accepted (rc=$RC)"
# B3 — annotated, but with a DIFFERENT commit.
printf '{"spdxVersion":"SPDX-2.3","packages":[{"name":"x"}],"annotations":[{"comment":"source_commit=fedcba9876543210fedcba9876543210fedcba98 source_ref=refs/heads/main"}]}\n' > "$d/sbom.spdx.json"
run_case push "$d" 0
[ "$RC" != 0 ] && ok "B3 an SBOM recording a different commit FAILS" || bad "B3 wrong-commit SBOM accepted (rc=$RC)"
# B4 — not JSON.
printf 'not json\n' > "$d/sbom.spdx.json"
run_case push "$d" 0
[ "$RC" != 0 ] && ok "B4 an unreadable SBOM FAILS" || bad "B4 unreadable SBOM accepted (rc=$RC)"
rm -rf "$d"

echo "verify-release-assembly tests: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ] || exit 1
