#!/usr/bin/env bash
# =============================================================================
# NFTBan - the shipped-conffile mutation gate must actually discriminate
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conffile-mutation-guard-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="conffile_mutation_guard_test"
# meta:ta.owner="packaging"
# meta:ta.module="release-safety-conffile"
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
# meta:description="Changing a shipped DEB conffile makes apt prompt, and an UNATTENDED upgrade then aborts or silently keeps the old file — the 71/74 incident. Before this gate there was no CI check for it: the only protection was a predicate inside tools/add-spdx-copyright.sh, constraining that one script and nothing else, while the places upgrades ARE exercised mask the hazard (lifecycle_deb_matrix.sh passes --force-confold --force-confdef, and ci-update-canonization.yml degrades a dpkg abort to ::warning::). A guard that cannot fail is worse than none, so this drives the REAL gate over synthetic git history and proves it detects a planted mutation, an addition, a removal, a vacuous source set, and the disappearance of the packaging authority it mirrors. v1.241 R1 (CI-RELEASE-CONFFILE-GATE-BASELINE-IS-THE-RELEASE-TAG-ITSELF): with HEAD carrying the release tag and no argument (the release.yml call) the baseline is the previous release, never the candidate; a missing baseline, a baseline equal to the candidate (same name or same commit), a draft-only baseline, a malformed or other-release ACK entry all fail; several baselines are each verified."
# meta:inventory.files="scripts/ci/check-conffile-mutation.sh,scripts/ci/data/conffile-ack.txt,packaging/build_nftban.sh,.github/workflows/release.yml"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
GATE="$REPO_ROOT/scripts/ci/check-conffile-mutation.sh"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
[[ -x "$GATE" ]] || { echo "  [FAIL] gate not found/executable: $GATE"; exit 1; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
R="$T/repo"; mkdir -p "$R"
git -C "$R" init -q 2>/dev/null
git -C "$R" config user.email t@example.com; git -C "$R" config user.name t
git -C "$R" config tag.gpgSign false; git -C "$R" config commit.gpgSign false

# Synthetic tree carrying BOTH the packaging authority marker and enough
# conffiles to clear the gate's own non-vacuity floor.
mkdir -p "$R/packaging" "$R/etc/nftban/conf.d" "$R/install/config" "$R/install/nftables" "$R/scripts/ci/data"
cat > "$R/packaging/build_nftban.sh" <<'EOS'
#!/bin/bash
# v1.227 MAIL-F8: GENERATE the DEB conffiles from the actually-staged config set instead
EOS
for i in 1 2 3 4 5 6; do echo "setting_$i=value" > "$R/etc/nftban/conf.d/mod$i.conf"; done
echo "profile: default" > "$R/etc/nftban/conf.d/prof.yaml"
echo "NFTBAN_X=1"      > "$R/install/config/nftban.conf"
echo "table ip nftban {}" > "$R/install/nftables/nftables.conf"
echo "ignored"         > "$R/etc/nftban/conf.d/sample.conf.default"
echo "ignored"         > "$R/etc/nftban/conf.d/user.conf.local"
printf '1.0.0' > "$R/VERSION"
cp "$GATE" "$R/scripts/ci/check-conffile-mutation.sh"; chmod +x "$R/scripts/ci/check-conffile-mutation.sh"
git -C "$R" add -A >/dev/null; git -C "$R" commit -qm base
git -C "$R" tag v1.0.0
# The next release cycle starts: VERSION bumped, no conffile touched yet.
printf '1.1.0' > "$R/VERSION"; git -C "$R" commit -qam bump
START="$(git -C "$R" rev-parse HEAD)"
gate() { ( cd "$R" && bash scripts/ci/check-conffile-mutation.sh "$@" 2>&1 ); }
run()  { gate v1.0.0 "${1:-HEAD}"; }
reset_start() { git -C "$R" tag -d v1.1.0 >/dev/null 2>&1; git -C "$R" reset -q --hard "$START"; }

echo "=== UNCHANGED candidate must PASS ==="
out="$(run HEAD)"
grep -q "conffile-mutation PASS" <<<"$out" && ok "no conffile change -> PASS" || { bad "unchanged candidate did not pass"; sed 's/^/      /' <<<"$out" | tail -6; }
# 8, not 9: install/nftables/nftables.conf is present in the fixture but is
# NOT a conffile source from v1.229.12 — it became a generated runtime artifact.
grep -qE "conffile sources: baseline=8 candidate=8" <<<"$out" \
    && ok "source set derived correctly (8: 6 .conf + 1 yaml + 1 install), .default/.local and nftables.conf excluded" \
    || { bad "unexpected source count"; grep "conffile sources" <<<"$out" | sed 's/^/      /'; }

# ⛔ PROVE THE EXCLUSION IS REAL, don't just accommodate the new number. The
#    fixture still SHIPS install/nftables/nftables.conf; mutating it must NOT be
#    reported, because it is no longer protected config. If this arm ever fails,
#    the gate and packaging disagree about who owns that file again.
echo "=== generated-runtime artifact is NOT protected config (v1.229.12) ==="
echo "table ip nftban { chain c {} }" > "$R/install/nftables/nftables.conf"
git -C "$R" commit -aqm mutate-generated-artifact
out="$(run HEAD)"
grep -q "conffile-mutation PASS" <<<"$out" \
    && ok "mutating the generated nftables.conf does NOT trip the gate (no ACK needed)" \
    || { bad "generated nftables.conf still treated as protected config"; sed 's/^/      /' <<<"$out" | tail -6; }
grep -qiE "NFTBAN_CONFFILE_ACK|conffile-ack.txt \(path" <<<"$out" \
    && bad "gate suggested an ACK for a file that is not protected config" \
    || ok "gate did not ask for an acknowledgement"
reset_start

echo "=== PLANTED MUTATION must FAIL and name the path ==="
echo "setting_3=CHANGED" > "$R/etc/nftban/conf.d/mod3.conf"
git -C "$R" commit -aqm mutate
MUT="$(git -C "$R" rev-parse HEAD)"
out="$(run HEAD)"
grep -q "conffile-mutation FAIL" <<<"$out" && ok "planted mutation -> FAIL" || bad "planted mutation NOT detected"
grep -q "etc/nftban/conf.d/mod3.conf" <<<"$out" && ok "names the exact mutated path" || bad "does not name the path"

echo "=== env ACK (ad-hoc) permits that one path only, and is reported as unrecorded ==="
out="$( cd "$R" && NFTBAN_CONFFILE_ACK="etc/nftban/conf.d/mod3.conf" bash scripts/ci/check-conffile-mutation.sh v1.0.0 HEAD 2>&1 )"
grep -q "conffile-mutation PASS" <<<"$out" && ok "explicit env ACK permits that one path" || bad "env ACK did not permit the path"
grep -q "not recorded" <<<"$out" && ok "env ACK is flagged as unrecorded" || bad "env ACK not flagged"
out="$( cd "$R" && NFTBAN_CONFFILE_ACK="etc/nftban/conf.d/other.conf" bash scripts/ci/check-conffile-mutation.sh v1.0.0 HEAD 2>&1 )"
grep -q "conffile-mutation FAIL" <<<"$out" && ok "an ACK for a DIFFERENT path does not excuse this one" || bad "ACK leaked across paths"

# =============================================================================
# v1.241 R1 — CI-RELEASE-CONFFILE-GATE-BASELINE-IS-THE-RELEASE-TAG-ITSELF
# =============================================================================
echo "=== R1: HEAD is the release tag, no argument (release.yml call) -> baseline = previous release ==="
git -C "$R" tag v1.1.0 "$MUT"
out="$(cd "$R" && bash scripts/ci/check-conffile-mutation.sh 2>&1)"; rc=$?
grep -q "baseline : v1.0.0 " <<<"$out" && ok "baseline resolved to the previous release v1.0.0, not the candidate tag" \
    || { bad "baseline not resolved to v1.0.0"; grep -E "baseline|candidate" <<<"$out" | sed 's/^/      /'; }
grep -q "release v1.1.0" <<<"$out" && ok "candidate release taken from the tag on HEAD" || bad "candidate release not v1.1.0"
git -C "$R" tag v1.1.0-rc1 "$MUT"     # a non-release tag on the same commit must not confuse it
out="$(gate)"; rc=$?
[[ $rc -eq 1 ]] && grep -q "release v1.1.0)" <<<"$out" && grep -q "baseline : v1.0.0 " <<<"$out" \
    && ok "a non-release tag (v1.1.0-rc1) on the candidate is ignored" \
    || { bad "non-release tag broke candidate resolution (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -3; }
git -C "$R" tag -d v1.1.0-rc1 >/dev/null
[[ $rc -eq 1 ]] && grep -q "conffile-mutation FAIL" <<<"$out" && grep -q "etc/nftban/conf.d/mod3.conf" <<<"$out" \
    && ok "tagged HEAD with a planted mutation -> FAIL rc=1 naming the path" \
    || { bad "tagged HEAD mutation not caught (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -5; }

echo "=== R1: baseline EQUALS the candidate -> FAIL ==="
out="$(gate v1.1.0 v1.1.0)"; rc=$?
[[ $rc -eq 2 ]] && grep -q "baseline equals the candidate" <<<"$out" && grep -q "conffile-mutation FAIL" <<<"$out" \
    && ok "same ref name -> FAIL rc=2" || { bad "same ref not refused (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -3; }
out="$(gate v1.1.0 HEAD)"; rc=$?
[[ $rc -eq 2 ]] && grep -q "is the candidate commit" <<<"$out" \
    && ok "different name, same commit -> FAIL rc=2" || { bad "same commit not refused (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -3; }

echo "=== R1: baseline MISSING -> FAIL ==="
out="$(gate v9.9.9 HEAD)"; rc=$?
[[ $rc -eq 2 ]] && grep -q "baseline ref does not exist: v9.9.9" <<<"$out" \
    && ok "non-existent baseline ref -> FAIL rc=2" || { bad "missing baseline ref not refused (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -3; }
out="$(gate --candidate v1.0.0)"; rc=$?
[[ $rc -eq 2 ]] && grep -q "no baseline" <<<"$out" \
    && ok "no release below the candidate -> FAIL rc=2 (never compares with itself)" || { bad "unresolvable baseline not refused (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -3; }

echo "=== R1: PUBLISHED list excludes drafts ==="
git -C "$R" tag v1.0.5 "$START"       # a DRAFT tag between the releases
printf 'v1.0.0\n' > "$T/published.txt"
out="$(gate --published-tags-file "$T/published.txt")"
grep -q "baseline : v1.0.0 " <<<"$out" && ok "draft v1.0.5 skipped; published v1.0.0 chosen" \
    || { bad "draft tag chosen as baseline"; grep baseline <<<"$out" | sed 's/^/      /'; }
out="$(gate)"
grep -q "baseline : v1.0.5 " <<<"$out" && ok "control: without the published list the nearest lower tag (v1.0.5) is chosen" \
    || { bad "control arm: unexpected baseline"; grep baseline <<<"$out" | sed 's/^/      /'; }
: > "$T/empty.txt"; out="$(gate --published-tags-file "$T/empty.txt")"; rc=$?
[[ $rc -eq 2 ]] && ok "empty published list -> FAIL rc=2" || bad "empty published list accepted (rc=$rc)"
git -C "$R" tag -d v1.0.5 >/dev/null

echo "=== R1: recorded ACK file (read from the candidate ref) ==="
printf 'etc/nftban/conf.d/mod3.conf\tv1.1.0\tdeliberate test change\tTEST-HANDLE\n' > "$R/scripts/ci/data/conffile-ack.txt"
git -C "$R" tag -d v1.1.0 >/dev/null; git -C "$R" add scripts/ci/data/conffile-ack.txt; git -C "$R" commit -qm ack
git -C "$R" tag v1.1.0
out="$(gate)"; rc=$?
[[ $rc -eq 0 ]] && grep -q "\[ACK \] acknowledged change: etc/nftban/conf.d/mod3.conf" <<<"$out" \
    && ok "acknowledged mutation for THIS release -> PASS with [ACK ]" || { bad "recorded ACK not honoured (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -5; }
git -C "$R" tag -d v1.1.0 >/dev/null
printf 'etc/nftban/conf.d/mod3.conf\tv1.0.0\tolder release entry\tTEST-HANDLE\n' > "$R/scripts/ci/data/conffile-ack.txt"
git -C "$R" commit -qam ack-old; git -C "$R" tag v1.1.0
out="$(gate)"; rc=$?
[[ $rc -eq 1 ]] && grep -q "UNEXPECTED" <<<"$out" \
    && ok "ACK recorded for another release does not carry over -> FAIL" || { bad "stale ACK carried over (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -5; }
git -C "$R" tag -d v1.1.0 >/dev/null
printf 'etc/nftban/conf.d/mod3.conf v1.1.0 spaces-not-tabs\n' > "$R/scripts/ci/data/conffile-ack.txt"
git -C "$R" commit -qam ack-bad; git -C "$R" tag v1.1.0
out="$(gate)"; rc=$?
[[ $rc -eq 2 ]] && grep -q "malformed" <<<"$out" \
    && ok "malformed ACK line -> FAIL rc=2" || { bad "malformed ACK accepted (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -3; }
reset_start

echo "=== R1: several baselines (historical check): every one is verified ==="
git -C "$R" tag v1.0.1 "v1.0.0^{commit}"   # a second name for the old release commit
echo "setting_5=CHANGED" > "$R/etc/nftban/conf.d/mod5.conf"; git -C "$R" commit -qam mutate5
git -C "$R" tag v1.0.2 "$START"
out="$(gate --candidate HEAD --baseline v1.0.1 --baseline v1.0.0)"; rc=$?
[[ $rc -eq 1 ]] && [[ "$(grep -c -- '^--- baseline' <<<"$out")" -eq 2 ]] \
    && ok "two baselines -> two comparisons, FAIL on the mutation" || { bad "multi-baseline run wrong (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -5; }
out="$(gate --candidate v1.0.2 --baseline v1.0.1 --baseline v1.0.0)"; rc=$?
[[ $rc -eq 0 ]] && ok "unchanged candidate against two baselines -> PASS" || { bad "clean multi-baseline run failed (rc=$rc)"; sed 's/^/      /' <<<"$out" | tail -5; }
git -C "$R" tag -d v1.0.1 v1.0.2 >/dev/null
reset_start

echo "=== R1: the gate no longer derives its baseline from git describe ==="
GATE_CODE="$(grep -v '^[[:space:]]*#' "$GATE")"
grep -q 'git[^|]*describe' <<<"$GATE_CODE" \
    && bad "gate still calls git describe (the tag-is-itself defect)" || ok "no git describe in the gate"

echo "=== ADDED conffile is reported but SAFE (installs without prompting) ==="
echo "new=1" > "$R/etc/nftban/conf.d/mod7.conf"; git -C "$R" add -A >/dev/null; git -C "$R" commit -qm add
out="$(run HEAD)"
grep -q "conffiles ADDED" <<<"$out" && ok "addition is reported" || bad "addition not reported"
grep -q "conffile-mutation PASS" <<<"$out" && ok "addition alone does not fail the gate" || bad "addition wrongly failed the gate"

echo "=== REMOVED conffile must FAIL (orphans the operator's file) ==="
reset_start
git -C "$R" rm -q "$R/etc/nftban/conf.d/mod4.conf"; git -C "$R" commit -qm remove
out="$(run HEAD)"
grep -q "conffile-mutation FAIL" <<<"$out" && ok "removal -> FAIL" || bad "removal not detected"

echo "=== ⛔ NON-VACUITY: an implausibly small source set must FAIL, not pass ==="
reset_start
git -C "$R" rm -q -r "$R/etc/nftban" >/dev/null 2>&1
git -C "$R" rm -q "$R/install/config/nftban.conf" "$R/install/nftables/nftables.conf" >/dev/null 2>&1
git -C "$R" commit -qm strip
out="$(run HEAD)"
grep -q "implausibly small" <<<"$out" && ok "empty source set refuses to pass vacuously" || bad "vacuous set was not caught"

echo "=== ⛔ the gate must FAIL if the packaging authority it mirrors disappears ==="
reset_start
echo "#!/bin/bash" > "$R/packaging/build_nftban.sh"   # marker removed
git -C "$R" commit -aqm drop-authority
out="$(run HEAD)"
grep -q "conffile-generation block was not found" <<<"$out" \
    && ok "missing packaging authority -> FAIL (cannot silently drift from what it mirrors)" \
    || bad "gate did not notice its authority vanished"

# =============================================================================
# ⛔ B3 — THE GUARD MUST BE INVOKED. Everything above proves the SCRIPT behaves.
#    None of it proves the release path CALLS it. The gate shipped with tests,
#    passed them all, and protected nothing: `git grep check-conffile-mutation`
#    over .github/ matched only its own meta:name line. Existence is not
#    enforcement — assert the call site, not just the callee.
# =============================================================================
echo "=== ⛔ B3 INTEGRATION EDGE: the release path actually invokes the gate ==="
WF="$REPO_ROOT/.github/workflows/release.yml"
if [[ ! -f "$WF" ]]; then
    bad "release.yml not found — the wiring assertions below would be vacuous"
else
    # ⛔ Strip comments first. These are STRUCTURAL assertions; a comment that
    #    merely NAMES continue-on-error or `|| true` must not satisfy or break an
    #    arm. (Measured: the explanatory comment added with this very step tripped
    #    the continue-on-error assertion.)
    PREFLIGHT="$(awk '/^  release-preflight:/{n=1;next} n && /^  [a-z][a-z-]*:$/{exit} n{print}' "$WF" \
                 | sed 's/[[:space:]]*#.*$//')"
    [[ -n "$PREFLIGHT" ]] \
        && ok "release-preflight job exists in release.yml" \
        || bad "no release-preflight job — nothing gates publication"

    INVOKE="$(printf '%s\n' "$PREFLIGHT" | grep -F 'check-conffile-mutation.sh' | grep -v '^ *#' || true)"
    [[ -n "$INVOKE" ]] \
        && ok "release-preflight INVOKES check-conffile-mutation.sh" \
        || bad "gate is never called from release-preflight — B3: tested but inert"

    # A call that cannot fail the job is not enforcement either.
    if printf '%s\n' "$INVOKE" | grep -qE '\|\| *true|\|\| *:'; then
        bad "the gate invocation swallows its exit status (|| true) — cannot fail the release"
    else
        ok "gate invocation does not suppress its exit status"
    fi
    printf '%s\n' "$PREFLIGHT" | grep -q 'continue-on-error' \
        && bad "release-preflight sets continue-on-error — a failing gate would not stop the release" \
        || ok "release-preflight does not set continue-on-error"

    # The gate resolves its baseline from the v* tags; a shallow checkout has
    # none and the gate exits 2 on every run.
    printf '%s\n' "$PREFLIGHT" | grep -q 'fetch-depth: 0' \
        && ok "release-preflight checkout is deep (baseline tag resolvable)" \
        || bad "shallow checkout — no tags, the gate cannot resolve a baseline"

    # v1.241 R1: the baseline must be the previous PUBLISHED release (drafts
    # excluded), handed to the gate through the env file both invocations read.
    grep -q -- '--exclude-drafts' <<<"$PREFLIGHT" \
        && grep -q 'NFTBAN_CONFFILE_PUBLISHED_TAGS_FILE=' <<<"$PREFLIGHT" \
        && ok "release-preflight resolves PUBLISHED releases (drafts excluded) for the baseline" \
        || bad "release-preflight does not hand the published-release list to the gate"

    # And the guard must gate PUBLICATION, not merely exist alongside it.
    grep -q 'needs: release-preflight' "$WF" \
        && ok "a build/publish job declares needs: release-preflight" \
        || bad "no job depends on release-preflight — it gates nothing"

    # NEGATIVE CONTROL: the detector must actually see a suppressed invocation.
    SUPPRESSED='        run: ./scripts/ci/check-conffile-mutation.sh || true'
    printf '%s\n' "$SUPPRESSED" | grep -qE '\|\| *true|\|\| *:' \
        && ok "detector DOES flag a suppressed invocation — assertions non-vacuous" \
        || bad "detector blind to '|| true' — the suppression assertion proves nothing"
fi

echo
echo "=== conffile_mutation_guard: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
