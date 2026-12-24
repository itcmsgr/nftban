#!/usr/bin/env bash
# =============================================================================
# NFTBan - health render: one finding is printed once; continuation lines are indented
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health-render-dedupe-continuation-ux13c-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_render_dedupe_continuation_ux13c_v1241_test"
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
# meta:description="v1.241 UX-13c (classification of 'nftban health diagnostics' rc 2 on a lab host). (1) The ERRORS section printed the same validator finding twice: anchor_integrity adds 'Anchor integrity: <issues>' to NFTBAN_HEALTH_ERRORS, and the de-duplication loop only looked for the check KEY ('anchor_integrity') inside the existing entries, so it also printed '- anchor_integrity: <issues>'. (2) Checks that join their issues with \"\${arr[*]}\" join with the first IFS character, a newline under the CLI IFS, so lines 2..n were printed flush-left (the auditor-ACL block read as unrelated output). Drives nftban_health_render_terminal from source with controlled inputs, under the default IFS and the CLI newline IFS."
# meta:inventory.files="cli/lib/nftban/core/nftban_health_render.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
cnt(){ grep -c -F -- "$2" <<<"$1" || true; }
echo "=== health_render_dedupe_continuation_ux13c_v1241 ==="

HR="$ROOT/cli/lib/nftban/core/nftban_health_render.sh"
[[ -f "$HR" ]] || { echo "  FATAL: $HR missing"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

fn(){ awk -v f="$2" '$0 ~ "^[[:space:]]*"f"\\(\\)[[:space:]]*\\{"{d=1}
      d{print; n=gsub(/\{/,"{"); m=gsub(/\}/,"}"); depth+=n-m; if(depth<=0&&NR>1)exit}' "$1"; }

# ⛔ SUBJECT-EXECUTION GUARD
if fn "$HR" nftban_health_render_terminal | grep -F 'QUICK COMMANDS' >/dev/null; then
    ok "V0 subject extracted from source (arms below are not vacuous)"
else
    echo "  FATAL: could not extract the render function"; exit 2
fi

# render <ifs-mode: default|nl>  — state comes from $WORK/state.sh
render(){
    {
        [[ "$1" == nl ]] && echo "IFS=\$'\\n'"
        echo 'declare -A NFTBAN_HEALTH_RESULTS; declare -A NFTBAN_HEALTH_ISSUES'
        echo 'NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()'
        cat "$WORK/state.sh"
        fn "$HR" nftban_health_render_terminal
        echo 'nftban_health_render_terminal'
    } > "$WORK/r.sh"
    bash "$WORK/r.sh" 2>&1
}

FINDING='VAL-NFT-001: Failed to load nftables ruleset: example finding'
cat > "$WORK/state.sh" <<EOF
NFTBAN_HEALTH_RESULTS[anchor_integrity]=2
NFTBAN_HEALTH_ISSUES[anchor_integrity]='$FINDING'
NFTBAN_HEALTH_ERRORS+=('Anchor integrity: $FINDING')
NFTBAN_HEALTH_RESULTS[daemon]=2
NFTBAN_HEALTH_ISSUES[daemon]='daemon-only-issue-text'
NFTBAN_HEALTH_RESULTS[auditor_acls]=1
NFTBAN_HEALTH_ISSUES[auditor_acls]=\$'/etc/x missing auditor ACL\n/var/log/x missing auditor ACL\nFIX: acl-fix'
NFTBAN_HEALTH_WARNINGS+=(\$'Auditor ACL issues: /etc/x missing auditor ACL\n/var/log/x missing auditor ACL\nFIX: acl-fix')
NFTBAN_HEALTH_RESULTS[timers]=1
NFTBAN_HEALTH_ISSUES[timers]=\$'first timer line\n     preformatted-second'
NFTBAN_HEALTH_ERROR_COUNT=2
NFTBAN_HEALTH_WARNING_COUNT=1
EOF

for mode in default nl; do
    echo "--- IFS mode: $mode ---"
    out=$(render "$mode")
    errs=$(awk '/^ERRORS$/{e=1;next} /^WARNINGS$/{e=0} e' <<<"$out")
    n=$(cnt "$errs" "$FINDING")
    [[ "$n" == 1 ]] && ok "D1[$mode] the validator finding is printed once in ERRORS (was twice)" \
                    || no "D1[$mode] the finding appears $n times in ERRORS" "$errs"
    n=$(cnt "$errs" "daemon-only-issue-text")
    [[ "$n" == 1 ]] && ok "D2[$mode] an ERROR check without an ERRORS entry is still shown once" \
                    || no "D2[$mode] ERROR-status issue shown $n times (dedupe must not hide it)" "$errs"
    flush=$(grep -n -E '^(/var/log/x missing|FIX: acl-fix)' <<<"$out" || true)
    [[ -z "$flush" ]] && ok "I1[$mode] no continuation line is printed flush-left" \
                      || no "I1[$mode] continuation lines printed flush-left" "$flush"
    n=$(cnt "$out" "           /var/log/x missing auditor ACL")
    [[ "$n" -ge 1 ]] && ok "I2[$mode] Issue: continuation is indented under the check" \
                     || no "I2[$mode] Issue: continuation not indented" "$out"
    n=$(cnt "$out" "    FIX: acl-fix")
    [[ "$n" -ge 2 ]] && ok "I3[$mode] WARNINGS continuation is indented" \
                     || no "I3[$mode] WARNINGS continuation not indented" "$out"
    if grep -F -x -- "     preformatted-second" <<<"$out" >/dev/null; then
        ok "I4[$mode] a pre-formatted continuation line is kept as is (not double-indented)"
    else
        no "I4[$mode] pre-formatted continuation changed" "$(grep -F preformatted <<<"$out")"
    fi
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
