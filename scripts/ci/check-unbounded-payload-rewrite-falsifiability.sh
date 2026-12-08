#!/usr/bin/env bash
# =============================================================================
# NFTBan - falsifiability control for the unbounded-payload-rewrite guard (G2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-unbounded-payload-rewrite-falsifiability"
# meta:type="ci-guard"
# meta:version="2.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-09-03"
# meta:description="Proves check-unbounded-payload-rewrite.sh (G2 v2) is DISCRIMINATING rather than merely quiet. With a baseline in place, a PASS on the tree says nothing about whether the matcher can see a site, so each blind spot v1 had is injected as a fixture that must FAIL: plural `list sets` (elements included), a capture through _nftban_capture3, `nft -j \"$@\"`, a literal-pattern substitution and a %-trim on set-dump text reached through self-derived reassignments, a %% trim on `list ruleset`. Lookalikes that must PASS (`nft -t list sets`, a count reduced by `| wc -l`, a substitution on `list tables`, the bounded predicate) each have a CONTROL: the same fixture at the same position changed only in the discriminating token, which must FAIL, so the PASS is proved to come from the discriminator and not from an unreachable injection point. The baseline ratchet is exercised too: one more site under an existing baseline key FAILS; removing a recorded site PASSES and reports STALE. Every mutation is restored and the tree verified byte-identical. Static only — mutates files in place, invokes no host."
# meta:input="scripts/ci/check-unbounded-payload-rewrite.sh, its baseline and the sources it reads"
# meta:output="PASS/FAIL per injection; exit 0 when the guard discriminates on every case"
# meta:depends="bash,grep,sed,cmp,python3"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep,sed,cmp,python3"
# meta:inventory.privileges="none"
# =============================================================================
# shellcheck disable=SC2016  # every fixture below is literal shell source, not an expansion
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 1
GUARD="scripts/ci/check-unbounded-payload-rewrite.sh"
SUBJECT="cli/lib/nftban/core/nftban_ddos_classic.sh"
RATCHET="cli/lib/nftban/cli/cmd_firewall.sh"
# v1.240: _fw_count_dump_elems no longer carries recorded sites (perf: one awk pass), so the
# ratchet arms use _fw_restore_timed_set, which keeps one recorded site (blob subst).
RATCHET_FN="_fw_restore_timed_set"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }
echo "=== check-unbounded-payload-rewrite-falsifiability (G2 v2) ==="
[[ -x "$GUARD"   ]] || { echo "  FATAL: $GUARD missing/not executable"; exit 2; }
for f in "$SUBJECT" "$RATCHET"; do [[ -f "$f" ]] || { echo "  FATAL: $f missing"; exit 2; }; done

BAK="$(mktemp)"; BAK2="$(mktemp)"
[[ -n "$BAK" && -n "$BAK2" ]] || { echo "  FATAL: mktemp"; exit 2; }
cp "$SUBJECT" "$BAK"; cp "$RATCHET" "$BAK2"
restore(){ cp "$BAK" "$SUBJECT"; cp "$BAK2" "$RATCHET"; }
trap 'restore; rm -f -- "$BAK" "$BAK2"' EXIT

# inject <file> <body> [function] — after the header of <function> (default: the
# first top-level function), and PROVE it landed. An injection that silently
# no-ops turns every subsequent assertion into a vacuous pass.
inject(){
    python3 - "$1" "$2" "${3:-}" <<'PY'
import sys, re
path, body, fn = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path).read()
pat = (r'^' + re.escape(fn) + r'\(\)\s*\{\s*$') if fn else r'^[A-Za-z_][A-Za-z0-9_]*\(\)\s*\{\s*$'
m = re.search(pat, s, re.M)
if not m:
    sys.exit("INJECTION_FAILED: function header not found")
open(path, 'w').write(s[:m.end()] + "\n" + body + s[m.end():])
PY
}
GUARD_OUT=""
guard_fails(){ if GUARD_OUT="$(bash "$GUARD" 2>&1)"; then return 1; fi; return 0; }

arm(){ # name, expect(fail|pass), marker, body
    local name="$1" expect="$2" marker="$3" body="$4"
    restore
    if ! inject "$SUBJECT" "$body"; then no "$name" "fixture could not be injected"; return; fi
    if ! grep -q "$marker" "$SUBJECT"; then no "$name" "fixture absent after injection — assertion would be vacuous"; restore; return; fi
    if guard_fails; then
        if [[ "$expect" == fail ]]; then
            # the FAIL must name the fixture, not some unrelated site
            if grep -q "\$$marker captured" <<< "$GUARD_OUT"; then ok "$name"; else no "$name" "guard failed but did not name \$$marker"; fi
        else
            no "$name" "guard FAILED on a construct it must tolerate"
        fi
    else
        if [[ "$expect" == pass ]]; then ok "$name"; else no "$name" "guard PASSED on a construct it must reject"; fi
    fi
    restore
}

# --- v1 blind spots: each must now FAIL --------------------------------------
arm "v1 kept: singular \`list ruleset\` whitespace test -> FAIL" fail '_fx_viol' \
'    local _fx_viol
    _fx_viol=$(nft list ruleset 2>/dev/null) || _fx_viol=""
    [[ -z "${_fx_viol//[[:space:]]/}" ]] && return 2'

arm "v1 kept: the [[:blank:]] variant -> FAIL" fail '_fx_blank' \
'    local _fx_blank
    _fx_blank=$(nft list ruleset 2>/dev/null) || _fx_blank=""
    [[ -z "${_fx_blank//[[:blank:]]/}" ]] && return 2'

arm "blind spot 1: PLURAL \`list sets\` carries every element -> FAIL" fail '_fx_plural' \
'    local _fx_plural
    _fx_plural=$(nft list sets ip 2>/dev/null) || _fx_plural=""
    _fx_plural="${_fx_plural//$'"'"'\n'"'"'/ }"'

arm "blind spot 2: capture through _nftban_capture3 -> FAIL" fail '_fx_c3' \
'    local _fx_c3 _fx_e _fx_r
    _nftban_capture3 _fx_c3 _fx_e _fx_r "$_nft" list sets "$_family" \
        || return 1
    [[ -z "${_fx_c3//[[:space:]]/}" ]] && return 2'

arm "blind spot 2: nft arguments from \"\$@\" -> FAIL" fail '_fx_args' \
'    local _fx_args
    _fx_args=$(nft -j "$@" 2>/dev/null) || return 1
    [[ -n "${_fx_args//[[:space:]]/}" ]] || return 1'

arm "blind spot 3: literal substitution on set-dump text via self-derived reassignment -> FAIL" fail '_fx_blob' \
'    local _fx_blob
    _fx_blob=$(tr '"'"'\n'"'"' '"'"' '"'"' < "$1" | grep -oP '"'"'elements = \{\s*\K[^}]+'"'"' || true)
    _fx_blob=$(printf '"'"'%s'"'"' "$_fx_blob" | sed '"'"'s/x//'"'"')
    _fx_blob="${_fx_blob// /}"'

arm "blind spot 3: %% trim on \`list ruleset\` -> FAIL" fail '_fx_trim' \
'    local _fx_trim
    _fx_trim=$(nft list ruleset 2>&1) || true
    echo "${_fx_trim%%x*}"'

# --- lookalikes (PASS) and their controls (same fixture, one token, FAIL) -----
arm "lookalike: \`nft -t list sets\` (terse, no elements) -> PASS" pass '_fx_terse' \
'    local _fx_terse
    _fx_terse=$(nft -t list sets ip 2>/dev/null) || _fx_terse=""
    _fx_terse="${_fx_terse%%x*}"'
arm "control: same fixture without -t -> FAIL" fail '_fx_terse' \
'    local _fx_terse
    _fx_terse=$(nft list sets ip 2>/dev/null) || _fx_terse=""
    _fx_terse="${_fx_terse%%x*}"'

arm "lookalike: count reduced by | wc -l inside the capture -> PASS" pass '_fx_cnt' \
'    local _fx_cnt
    _fx_cnt=$(nft list set ip nftban blacklist_ipv4 2>/dev/null | wc -l)
    _fx_cnt=${_fx_cnt//[^0-9]/}'
arm "control: same fixture without | wc -l -> FAIL" fail '_fx_cnt' \
'    local _fx_cnt
    _fx_cnt=$(nft list set ip nftban blacklist_ipv4 2>/dev/null)
    _fx_cnt=${_fx_cnt//[^0-9]/}'

arm "lookalike: substitution (not a whitespace test) on \`list tables\` -> PASS" pass '_fx_tabs' \
'    local _fx_tabs
    _fx_tabs=$(nft list tables 2>/dev/null) || _fx_tabs=""
    _fx_tabs="${_fx_tabs//table /}"'
arm "control: same fixture on \`list table\` (contents) -> FAIL" fail '_fx_tabs' \
'    local _fx_tabs
    _fx_tabs=$(nft list table ip nftban 2>/dev/null) || _fx_tabs=""
    _fx_tabs="${_fx_tabs//table /}"'

# The predicate name is spliced in from a variable so THIS file holds the call only
# as fixture data: check-predicate-loader-authority.sh counts a literal
# `<predicate> "` invocation as a caller that must source lib/shell_predicates.sh.
# The injected product text still carries the literal call the guard must see.
_FX_PRED_FN=nftban_has_non_whitespace
arm "lookalike: bounded predicate ${_FX_PRED_FN} -> PASS" pass '_fx_pred' \
'    local _fx_pred
    _fx_pred=$(nft list ruleset 2>/dev/null) || _fx_pred=""
    '"${_FX_PRED_FN}"' "$_fx_pred" || return 2'
arm "control: rule A applies to a bounded listing too (\`list tables\` whitespace test) -> FAIL" fail '_fx_pred' \
'    local _fx_pred
    _fx_pred=$(nft list tables 2>/dev/null) || _fx_pred=""
    [[ -z "${_fx_pred//[[:space:]]/}" ]] && return 2'

# --- baseline ratchet --------------------------------------------------------
restore
if inject "$RATCHET" '    local _fx_extra; blob=$(tr " " " " < "$f" | grep -oP "elements = \{\K[^}]+"); _fx_extra="${blob// /}"' "$RATCHET_FN" \
   && grep -q '_fx_extra' "$RATCHET"; then
    if guard_fails && grep -q "function $RATCHET_FN: 2 site(s), baseline 1" <<< "$GUARD_OUT"; then
        ok "ratchet: one more site under an existing baseline key -> FAIL (2 > 1)"
    else
        no "ratchet: one more site under an existing baseline key" "guard did not report 2 > 1"
    fi
else
    no "ratchet" "fixture could not be injected into $RATCHET_FN"
fi
restore
if grep -qF '[[ -z "${blob// /}" ]] && { echo "0 0 0"; return 0; }' "$RATCHET"; then
    sed -i 's|\[\[ -z "\${blob// /}" \]\] && { echo "0 0 0"; return 0; }|[[ -z "$(printf %s "$blob" \| tr -d " ")" ]] \&\& { echo "0 0 0"; return 0; }|' "$RATCHET"
    if ! grep -qF '[[ -z "${blob// /}" ]] && { echo "0 0 0"; return 0; }' "$RATCHET" && ! guard_fails && grep -q '^STALE \[G2_BASELINE_STALE\]' <<< "$GUARD_OUT"; then
        ok "ratchet: a removed recorded site -> PASS, reported STALE"
    else
        no "ratchet: a removed recorded site" "expected PASS + STALE"
    fi
else
    echo "  [SKIP] ratchet STALE arm: the recorded site in $RATCHET_FN is already gone"
fi

restore
if cmp -s "$BAK" "$SUBJECT" && cmp -s "$BAK2" "$RATCHET"; then ok "tree restored byte-identical"; else no "tree NOT restored"; fi
if bash "$GUARD" >/dev/null 2>&1; then ok "guard PASSES on the restored tree (no site beyond the baseline)"
else no "guard FAILS on the restored tree"; fi

echo
echo "=== falsifiability: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
