#!/usr/bin/env bash
# =============================================================================
# NFTBan - heredoc-safety gate covers shipped product shell code (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="heredoc_safety_product_scope_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="V1239 §1.2: scripts/ci/test-heredoc-safety.sh scanned only build/CI scripts, so the v1.238 BotGuard fragment heredoc (a backticked word on a comment line ran accept as root on every render) passed it. T1 every fixture under scripts/ci/fixtures/heredoc-safety/ gives its declared exit code and class. T2 the parser fixture has exactly one heredoc and no UNCLOSED_HEREDOC (comment markers, quoted <<, arithmetic shifts, here-strings are not openers). T3 the default scan of this checkout PASSES and its records include cli/lib/nftban, cli/sbin and the allowlisted product findings, and nothing under cli/lib/nftban/tests. T4 NON-VACUITY: a temp copy of nft_fragment.sh with the v1.238 backticks re-introduced FAILS with UNESCAPED_BACKTICK_IN_UNQUOTED_HEREDOC, also when an allowlist names that opener (a backtick is never allowlistable). T5 Policy Gates runs the gate with its default scope. Hermetic: temp files under TMPDIR only."
# meta:input="scripts/ci/test-heredoc-safety.sh, scripts/ci/data/heredoc-safety-allowlist.txt, scripts/ci/fixtures/heredoc-safety/*, cli/lib/nftban/lib/nft_fragment.sh, .github/workflows/ci-architecture.yml"
# meta:output="PASS/FAIL per assertion; exit 1 on any failure"
# meta:depends="bash,awk,find,grep,sed,sort,mktemp"
# meta:ta.id="heredoc_safety_product_scope_v1239_test"
# meta:ta.owner="cross-cutting"
# meta:ta.module="heredoc-safety"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="scripts/ci/test-heredoc-safety.sh,scripts/ci/data/heredoc-safety-allowlist.txt"
# meta:inventory.binaries="bash,awk,find,grep,sed,sort,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
#
# errexit is deliberately NOT armed: the subject is expected to exit 1; every
# call captures rc explicitly. The subject always runs as a child process.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
GATE="$REPO_ROOT/scripts/ci/test-heredoc-safety.sh"
FIX_DIR="$REPO_ROOT/scripts/ci/fixtures/heredoc-safety"
FRAGMENT="$REPO_ROOT/cli/lib/nftban/lib/nft_fragment.sh"
WORKFLOW="$REPO_ROOT/.github/workflows/ci-architecture.yml"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/heredoc_v1239.XXXXXX") || { echo "FAIL mktemp"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

for f in "$GATE" "$FRAGMENT" "$WORKFLOW"; do
    [[ -f "$f" ]] || { echo "FAIL missing subject: $f"; exit 1; }
done

# --- T1: every fixture gives its declared exit code and class ---------------
n_fix=0
for f in "$FIX_DIR"/*.sh "$FIX_DIR"/*.shfix; do
    [[ -f "$f" ]] || continue
    n_fix=$((n_fix + 1))
    want_rc=$(sed -n '/^# expected-exit: /{s/^# expected-exit: //p;q;}' "$f")
    want_sub=$(sed -n '/^# expected-substr: /{s/^# expected-substr: //p;q;}' "$f")
    rc=0
    out=$(bash "$GATE" scan --paths="$f" --allowlist=/dev/null --verbose 2>&1) || rc=$?
    name=${f##*/}
    if [[ -z "$want_rc" ]]; then
        fail "T1 $name declares no expected-exit"
    elif [[ "$rc" != "$want_rc" ]]; then
        fail "T1 $name rc=$rc want $want_rc"
    elif [[ -n "$want_sub" && "$out" != *"$want_sub"* ]]; then
        fail "T1 $name output lacks '$want_sub'"
    else
        pass "T1 $name rc=$rc ${want_sub:+($want_sub)}"
    fi
done
if [[ $n_fix -ge 11 ]]; then pass "T1 fixture count $n_fix >= 11"; else fail "T1 fixture count $n_fix < 11"; fi

# --- T2: parser fixture: one heredoc, no UNCLOSED ---------------------------
rc=0
out=$(bash "$GATE" scan --paths="$FIX_DIR/pass-comment-marker-lt.sh" --allowlist=/dev/null --verbose 2>&1) || rc=$?
n_rec=$(grep -c 'pass-comment-marker-lt.sh:[0-9]*|' <<< "$out")
if [[ "$out" == *UNCLOSED_HEREDOC* ]]; then
    fail "T2 parser reported UNCLOSED_HEREDOC on a non-opener"
elif [[ "$n_rec" != 1 ]]; then
    fail "T2 parser found $n_rec heredocs, want exactly 1 (the \"\$(cat <<EOF\" one)"
else
    pass "T2 parser: 1 heredoc, 0 false openers"
fi

# --- T3: default scan of this checkout covers product code and PASSES -------
rc=0
out=$(bash "$GATE" scan --verbose 2>&1) || rc=$?
if [[ $rc -eq 0 ]]; then pass "T3 default scan rc=0"; else
    fail "T3 default scan rc=$rc"
    grep -m 20 -E '\[(FAIL|ERROR)\]' <<< "$out"
fi
for want in 'cli/lib/nftban/lib/nft_fragment.sh:' 'cli/lib/nftban/cron/maintenance.sh:' \
            'cli/sbin/nftban:75|EOF|unquoted|UNESCAPED_CMD_SUBST_IN_UNQUOTED_HEREDOC|PASS_ALLOWLISTED' \
            'cli/lib/nftban/core/nftban_health_fixes.sh:834|EOF|unquoted|CMD_SUBST_IN_HEREDOC_COMMENT_LINE|PASS_ALLOWLISTED' \
            'packaging/build_nftban.sh:'; do
    if [[ "$out" == *"$want"* ]]; then pass "T3 record present: $want"; else fail "T3 record missing: $want"; fi
done
if [[ "$out" == *cli/lib/nftban/tests/* ]]; then
    fail "T3 default scan includes cli/lib/nftban/tests/"
else
    pass "T3 cli/lib/nftban/tests/ excluded"
fi
if [[ "$out" == *"allowlist entry matched no finding"* ]]; then
    fail "T3 stale allowlist entry"
    grep -m 10 'allowlist entry matched no finding' <<< "$out"
else
    pass "T3 every allowlist entry matched a finding"
fi

# --- T4: NON-VACUITY — the v1.238 BotGuard bug re-introduced ----------------
bad="$TMP/nft_fragment.sh"
sed -e 's/its pass verdicts are return (exempt/its pass verdicts are `return` (exempt/' \
    -e 's/^# accept — verified crawlers/# `accept` — verified crawlers/' "$FRAGMENT" > "$bad"
n_bt=$(grep -c '`accept` — verified crawlers\|`return` (exempt' "$bad" || true)
if [[ "$n_bt" != 2 ]]; then
    fail "T4 precondition: could not re-introduce both v1.238 backticks (got $n_bt lines); fragment text moved"
else
    rc=0
    out=$(bash "$GATE" scan --paths="$bad" --allowlist=/dev/null 2>&1) || rc=$?
    bt_rec=$(grep -m 1 'UNESCAPED_BACKTICK_IN_UNQUOTED_HEREDOC' <<< "$out")
    if [[ $rc -eq 1 && -n "$bt_rec" ]]; then
        pass "T4 re-introduced BotGuard backticks FAIL the gate"
    else
        fail "T4 re-introduced BotGuard backticks: rc=$rc (want 1, UNESCAPED_BACKTICK_IN_UNQUOTED_HEREDOC)"
    fi
    key=${bt_rec%%|*}
    key=${key##*\] }
    printf '%s:test-only allowlist entry\n' "$key" > "$TMP/allow.txt"
    rc=0
    out=$(bash "$GATE" scan --paths="$bad" --allowlist="$TMP/allow.txt" 2>&1) || rc=$?
    if [[ $rc -eq 1 && "$out" == *UNESCAPED_BACKTICK_IN_UNQUOTED_HEREDOC* && "$out" != *"was: UNESCAPED_BACKTICK"* ]]; then
        pass "T4 backtick finding is not allowlistable ($key)"
    else
        fail "T4 an allowlist entry hid the backtick finding (rc=$rc key=$key)"
    fi
    # control: the unmodified fragment passes the same invocation
    rc=0
    bash "$GATE" scan --paths="$FRAGMENT" --allowlist=/dev/null >/dev/null 2>&1 || rc=$?
    if [[ $rc -eq 0 ]]; then pass "T4 control: unmodified nft_fragment.sh PASSES"; else fail "T4 control: unmodified nft_fragment.sh rc=$rc"; fi
fi

# --- T5: Policy Gates runs the gate with its default (product) scope --------
if grep -qE '^[[:space:]]*bash scripts/ci/test-heredoc-safety\.sh scan[[:space:]]*$' "$WORKFLOW"; then
    pass "T5 ci-architecture.yml runs 'test-heredoc-safety.sh scan' (default scope)"
else
    fail "T5 ci-architecture.yml does not run the gate with its default scope"
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
