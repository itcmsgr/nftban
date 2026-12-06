#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# meta:name="verify-release-assembly"
# meta:type="script"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Shared, mode-aware verifier for the assembled Release Packages directory (the PRE-SLSA asset set). Invoked by BOTH the dry-run and the tag-push paths of release.yml with an explicit --mode so the two paths run identical verification logic. Never publishes."
# meta:inventory.files=""
# meta:inventory.binaries="bash, ls, sha256sum, ar, tar, rpm2cpio, cpio, grep, awk, sed, python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
#
# WHY THIS SCRIPT EXISTS (v1.221.2):
#   v1.221.1 published-release FAILED because the inline "Verify assembled
#   release directory" step's LAST statement was `[ "$IS_DRYRUN" = 1 ] && echo …`.
#   On a tag push IS_DRYRUN=0 → the test returns 1 → the AND-list (being the
#   block's final command) makes the step exit 1. The dry-run (IS_DRYRUN=1)
#   never exercised that branch. This script removes the whole class of bug:
#     - one code path verifies the assembly for BOTH modes (no push-only branch);
#     - only SHA256SUMS handling differs by mode, via explicit `if`;
#     - it ALWAYS ends in `exit 0` after assertions (no trailing conditional);
#     - it is unit-tested in both modes in CI, without publishing anything.
#
# ASSET MODEL (proven from release.yml, v1.221.2):
#   base assembly (both modes): 5 DEB + 2 RPM + nftband-linux-amd64 + sbom.spdx.json
#     + SHA256SUMS.build + MANIFEST.txt + VERIFY.txt                       = 12
#   --mode dry-run: additionally generate SHA256SUMS locally to prove the set = 13
#   --mode push:    SHA256SUMS is added downstream by verify-release          = 12 here
#   published pre-SLSA (after verify-release adds SHA256SUMS)                  = 13
#   final (after SLSA appends nftban-core-linux-amd64 + .intoto.jsonl)         = 15
#
# This script covers ONLY the pre-SLSA assembly it is handed. It never uploads,
# tags, publishes, or contacts a registry.
# =============================================================================
set -Eeuo pipefail

MODE=""
DIST_DIR=""
# ⛔ RELEASE IDENTITY IS REQUIRED AUTHORITY, NOT AN OPTIONAL ENHANCEMENT.
# This was annotated "optional" and its consumer was wrapped in
# `if [ -n "$EXPECT_COMMIT" ]`, so an absent value skipped the identity binding with
# NO error and NO evidence line -- the run simply looked clean.
#   EMPTY EXPECT_COMMIT != "CHECK NOT REQUESTED"
# BOTH modes are release-candidate assembly verification: dry-run is deliberately the
# pre-publication witness on the SAME candidate SHA, so a dry-run permitted to omit
# identity would be weaker than the publication gate it exists to exercise. Required
# in dry-run exactly as in push. Set by parse_args; never defaulted.
EXPECT_COMMIT=""
# v1.240 (OPEN-RELEASE-TAG-PATH-DOES-NOT-AUTOMATICALLY-VERIFY-BUILD-SOURCE).
# The source kind every shipped binary must declare in `--version`
# (`source <kind>`). On a tag push the caller passes tag:<tag>. Before v1.240
# nothing on the tag path read this field: check-build-provenance-source.sh runs
# in Policy Gates, which does not trigger on tags. Required in both modes, like
# EXPECT_COMMIT: an absent value would let the check skip itself without a word.
EXPECT_SOURCE=""

usage() { echo "usage: verify-release-assembly.sh --mode {dry-run|push} --dist-dir DIR --expect-commit SHA --expect-source KIND" >&2; }

parse_args() {
    MODE=""; DIST_DIR=""; EXPECT_COMMIT=""; EXPECT_SOURCE=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode)          MODE="${2:-}"; shift 2 ;;
            --dist-dir)      DIST_DIR="${2:-}"; shift 2 ;;
            --expect-commit) EXPECT_COMMIT="${2:-}"; shift 2 ;;
            --expect-source) EXPECT_SOURCE="${2:-}"; shift 2 ;;
            -h|--help)       usage; exit 0 ;;
            *) echo "::error::unknown argument: $1" >&2; usage; exit 2 ;;
        esac
    done
    if [ "$MODE" != "dry-run" ] && [ "$MODE" != "push" ]; then
        echo "::error::--mode must be 'dry-run' or 'push' (got '${MODE}')" >&2; exit 2
    fi
    if [ -z "$DIST_DIR" ] || [ ! -d "$DIST_DIR" ]; then
        echo "::error::--dist-dir must be an existing directory (got '${DIST_DIR}')" >&2; exit 2
    fi
    # ⛔ REQUIRED AUTHORITY FIELD VALIDATED BEFORE RELEASE-ASSEMBLY VERIFICATION
    #    CONTINUES -- not at the point of use, where a skip is invisible.
    # An explicitly-supplied empty string fails identically to omission: both mean the
    # caller never established the release identity.
    if [ -z "$EXPECT_COMMIT" ]; then
        echo "::error::--expect-commit is REQUIRED (mode=${MODE}). Release identity is required authority, not an optional enhancement; refusing to verify a release assembly whose expected source commit was never established." >&2
        exit 2
    fi
    case "$EXPECT_COMMIT" in
        *[!0-9a-fA-F]*) echo "::error::--expect-commit must be a hex commit SHA (got '${EXPECT_COMMIT}')" >&2; exit 2 ;;
    esac
    if [ "${#EXPECT_COMMIT}" -lt 7 ]; then
        echo "::error::--expect-commit too short (${#EXPECT_COMMIT} chars); refusing an ambiguous identity" >&2; exit 2
    fi
    if [ -z "$EXPECT_SOURCE" ]; then
        echo "::error::--expect-source is REQUIRED (mode=${MODE}). The source kind the binaries must declare (tag:vX.Y.Z on a tag push) was never established." >&2
        exit 2
    fi
    # Same charset the build embeds (packaging/lib/provenance.sh sanitises to it).
    case "$EXPECT_SOURCE" in
        *[!A-Za-z0-9._:/-]*) echo "::error::--expect-source has characters a build never embeds (got '${EXPECT_SOURCE}')" >&2; exit 2 ;;
    esac
    # "unknown" is what an UNINJECTED binary reports; it can never be the expectation.
    if [ "$EXPECT_SOURCE" = "unknown" ]; then
        echo "::error::--expect-source 'unknown' is the uninjected default, not a source" >&2; exit 2
    fi
    # Absolutize: verify_parity cd's into a temp workdir and then extracts packages
    # by "$DIST_DIR/<pkg>". A RELATIVE --dist-dir (how release.yml invokes it:
    # `--dist-dir dist/packages`) would break after that cd. Resolve to an absolute
    # path once, up front, so every later reference survives an inner cd.
    DIST_DIR="$(cd "$DIST_DIR" && pwd)"
}

# verify_inventory DIR MODE  — file/count/mode assertions over the assembled dir.
# Prints EVIDENCE_* lines. Returns non-zero on any missing/miscount.
verify_inventory() {
    local dir="$1" mode="$2" f deb_count rpm_count
    ( # subshell so `cd` does not leak to the caller
      cd "$dir"
      deb_count=$(ls -1 ./*.deb 2>/dev/null | wc -l | tr -d ' ')
      rpm_count=$(ls -1 ./*.rpm 2>/dev/null | wc -l | tr -d ' ')
      echo "EVIDENCE_DEB_COUNT=$deb_count"
      echo "EVIDENCE_RPM_COUNT=$rpm_count"
      echo "EVIDENCE_PACKAGE_COUNT=$((deb_count + rpm_count))"
      if [ "$deb_count" != 5 ]; then echo "::error::expected DEB_COUNT=5, got $deb_count"; exit 1; fi
      if [ "$rpm_count" != 2 ]; then echo "::error::expected RPM_COUNT=2, got $rpm_count"; exit 1; fi

      # Standalone binary: create-release owns ONLY nftband; nftban-core is a
      # downstream SLSA asset, NOT produced here by design.
      if [ -f nftband-linux-amd64 ]; then echo "EVIDENCE_NFTBAND_PRESENT=YES"; else echo "::error::nftband-linux-amd64 missing"; exit 1; fi
      echo "EVIDENCE_NFTBAN_CORE_PRESENT=NOT_APPLICABLE_DOWNSTREAM_SLSA"
      echo "EVIDENCE_PRE_SLSA_BINARY_COUNT=1"

      for f in sbom.spdx.json SHA256SUMS.build MANIFEST.txt VERIFY.txt; do
          if [ -f "$f" ]; then echo "EVIDENCE_${f}_PRESENT=YES"; else echo "::error::$f MISSING"; exit 1; fi
      done

      # Mode-specific SHA256SUMS handling + count. Explicit branches; NEVER a
      # trailing bare conditional.
      local base_count=$((deb_count + rpm_count + 1 + 4))   # packages + nftband + (sbom,build,MANIFEST,VERIFY)
      if [ "$mode" = "dry-run" ]; then
          # Prove the pre-SLSA checksum inventory is generatable over the
          # checksummed release assets (packages + nftband) — mirrors what
          # verify-release publishes. This local SHA256SUMS is dry-run evidence only.
          sha256sum ./*.rpm ./*.deb nftband-linux-amd64 > SHA256SUMS
          echo "EVIDENCE_SHA256SUMS_GENERATED=YES (covers $(wc -l < SHA256SUMS | tr -d ' ') release assets: packages + nftband)"
          echo "EVIDENCE_ASSEMBLY_ASSET_COUNT=$((base_count + 1))"    # 13
          echo "EVIDENCE_EXPECTED_ASSEMBLY_COUNT=13"
      else
          # push: SHA256SUMS is produced downstream by verify-release (Gate 3),
          # so it is NOT expected in the assembled dir at this stage.
          if [ -f SHA256SUMS ]; then echo "::error::SHA256SUMS must NOT be pre-present on the push path (verify-release generates it)"; exit 1; fi
          echo "EVIDENCE_SHA256SUMS_DEFERRED_TO_VERIFY_RELEASE=YES"
          echo "EVIDENCE_ASSEMBLY_ASSET_COUNT=$base_count"           # 12
          echo "EVIDENCE_EXPECTED_ASSEMBLY_COUNT=12"
      fi
      echo "EVIDENCE_PUBLISHED_PRE_SLSA_ASSET_COUNT=13"
      echo "EVIDENCE_FINAL_POST_SLSA_ASSET_COUNT=15"
    )
}

# verify_binary_identity LABEL BIN — BIN's `--version` must declare the expected
# commit AND the expected source kind. Format (pkg/version.Line):
#   "<component> v<ver> (git <COMMIT>, build <DATE>, source <SOURCE>)"
# Prints EVIDENCE_* lines; returns non-zero on any mismatch.
verify_binary_identity() {
    local label="$1" bin="$2" line emb src rc=0
    line="$("$bin" --version 2>/dev/null || true)"
    # Here-strings and `p;q`, not `| head`: no short-circuiting reader after a pipe.
    emb="$(sed -n 's/.*(git \([0-9a-f]\{7,40\}\),.*/\1/p;q' <<< "$line")"
    src="$(sed -n 's/.*, source \([^)]*\))[[:space:]]*$/\1/p;q' <<< "$line")"
    echo "EVIDENCE_${label}_EMBEDDED_COMMIT=${emb:-unknown}"
    echo "EVIDENCE_${label}_EMBEDDED_SOURCE=${src:-absent}"
    if [ -z "$emb" ] || [ "${EXPECT_COMMIT#"$emb"}" = "$EXPECT_COMMIT" ]; then
        echo "::error::${label}: embedded commit ${emb:-unknown} does not match expected $EXPECT_COMMIT"; rc=1
    else
        echo "EVIDENCE_${label}_COMMIT_MATCH=YES"
    fi
    if [ "$src" != "$EXPECT_SOURCE" ]; then
        echo "::error::${label}: declares source '${src:-absent}', expected '${EXPECT_SOURCE}'. A release artifact must name the source it was built from."; rc=1
    else
        echo "EVIDENCE_${label}_SOURCE_MATCH=YES"
    fi
    return "$rc"
}

# verify_sbom_source DIR — sbom.spdx.json must record the source commit
# (OPEN-RELEASE-SBOM-DOES-NOT-RECORD-SOURCE-COMMIT). release.yml adds a
# document-level SPDX annotation "source_commit=<sha> source_ref=<ref>" after
# syft runs. Without it, an SBOM reader that does not also process the SLSA
# attestation cannot tell which source commit the release came from.
verify_sbom_source() {
    local dir="$1"
    python3 - "$dir/sbom.spdx.json" "$EXPECT_COMMIT" <<'PY'
import json, sys
path, commit = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
except Exception as e:
    print("::error::SBOM %s is not readable JSON (%s)" % (path, e))
    sys.exit(1)
want = "source_commit=%s " % commit
hits = [a for a in (doc.get("annotations") or [])
        if isinstance(a, dict) and str(a.get("comment", "")).startswith(want)]
if not hits:
    print("::error::SBOM has no document annotation recording source_commit=%s" % commit)
    sys.exit(1)
print("EVIDENCE_SBOM_SOURCE_COMMIT=%s" % commit)
PY
}

# verify_parity DIR  — DEB and RPM must carry byte-identical daemon binaries
# (same build-binaries artifact). Extracts nftban-core AND nftband from a DEB and
# an RPM and compares. Uses ar+tar for the DEB (portable) and rpm2cpio for the RPM.
# Overridable in tests by redefining this function after sourcing.
verify_parity() {
    local dir="$1" work deb rpm b dsha rsha
    work="$(mktemp -d)"
    deb="$dir/nftban-ubuntu24.04-amd64.deb"
    rpm="$dir/nftban-el9-x86_64.rpm"
    if [ ! -f "$deb" ]; then echo "::error::parity: missing $deb"; rm -rf "$work"; return 1; fi
    if [ ! -f "$rpm" ]; then echo "::error::parity: missing $rpm"; rm -rf "$work"; return 1; fi
    mkdir -p "$work/deb" "$work/rpm"
    ( cd "$work/deb" && ar x "$deb" && mkdir -p x && tar -xf data.tar.* -C x )
    ( cd "$work/rpm" && rpm2cpio "$rpm" | cpio -idm --quiet )
    local ok=0
    for b in nftban-core nftband; do
        dsha=$(sha256sum "$work/deb/x/usr/lib/nftban/bin/$b" 2>/dev/null | awk '{print $1}')
        rsha=$(sha256sum "$work/rpm/usr/lib/nftban/bin/$b" 2>/dev/null | awk '{print $1}')
        echo "EVIDENCE_DEB_${b}_SHA=${dsha:-MISSING}"
        echo "EVIDENCE_RPM_${b}_SHA=${rsha:-MISSING}"
        if [ -z "$dsha" ] || [ -z "$rsha" ]; then echo "::error::parity: $b not found in a package"; ok=1
        elif [ "$dsha" != "$rsha" ]; then echo "::error::DEB_RPM_${b}_BYTE_IDENTICAL=NO"; ok=1
        else echo "EVIDENCE_DEB_RPM_${b}_BYTE_IDENTICAL=YES"; fi
    done
    # ⛔ UNCONDITIONAL BY CONSTRUCTION. This assertion must NOT be dominated by a
    # presence test on its own input. EXPECT_COMMIT is validated in parse_args, so
    # control cannot reach here with it empty; re-introducing `if [ -n "$EXPECT_COMMIT" ]`
    # would restore the silent-skip defect this change removes.
    # v1.240: commit AND source, for every binary in this assembly that build.sh
    # produced: the packaged nftband + nftban-core (the RPM copies are
    # byte-identical, asserted above) and the standalone nftband. The SLSA-built
    # nftban-core does not exist yet at this point; verify-release checks it.
    verify_binary_identity DEB_NFTBAND "$work/deb/x/usr/lib/nftban/bin/nftband" || ok=1
    verify_binary_identity DEB_NFTBAN_CORE "$work/deb/x/usr/lib/nftban/bin/nftban-core" || ok=1
    verify_binary_identity STANDALONE_NFTBAND "$dir/nftband-linux-amd64" || ok=1
    rm -rf "$work"
    return "$ok"
}

main() {
    parse_args "$@"
    echo "verify-release-assembly: mode=$MODE dist-dir=$DIST_DIR"
    # Explicit return-code checks — do NOT rely on `set -e` to propagate a
    # function's failure (bash does not exit the caller when a function's body
    # is a subshell that returns non-zero; that implicit-exit fragility is the
    # very class of bug this script replaces).
    if ! verify_inventory "$DIST_DIR" "$MODE"; then
        echo "::error::release assembly inventory verification FAILED (mode=$MODE)"; exit 1
    fi
    if ! verify_sbom_source "$DIST_DIR"; then
        echo "::error::release assembly SBOM source-commit verification FAILED"; exit 1
    fi
    if ! verify_parity "$DIST_DIR"; then
        echo "::error::release assembly DEB/RPM parity verification FAILED"; exit 1
    fi
    echo "verify-release-assembly: PASS (mode=$MODE) — assembly verified, nothing published"
    exit 0
}

# Source-guard: allow tests to `source` this file and exercise/redefine the
# individual functions without running main().
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    main "$@"
fi
