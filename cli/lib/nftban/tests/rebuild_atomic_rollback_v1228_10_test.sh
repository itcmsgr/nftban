#!/usr/bin/env bash
# =============================================================================
# NFTBan - atomic rollback (v1.228.10 A1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rebuild_atomic_rollback_v1228_10_test"
# meta:type="test"
# meta:version="1.2.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-08-10"
# meta:description="INV-P0-02: rollback must never create a standalone unfiltered interval, and must never mutate foreign tables. Extracts the REAL _rebuild_rollback() from cmd_firewall.sh and drives it with a recording nft shim. Proves rollback eligibility consumes the A2 snapshot_state contract exactly as merged (VALID eligible; EMPTY_VERIFIED and FAILED refused with ZERO mutation), that the commit is ONE nft -f over an NFTBan-scoped self-resetting candidate, that no global flush is ever issued, that foreign tables are never named, and that a commit failure leaves the prior ruleset active. Includes the ATOMIC_ROLLBACK_NOT_INERT positive control so refusing everything cannot masquerade as safety."
# meta:input="None (sandbox fixtures)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:inventory.binaries="bash,awk,grep,sed,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rebuild_atomic_rollback_v1228_10_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-rebuild"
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

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
SRC="$REPO_ROOT/cli/lib/nftban/cli/cmd_firewall.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== rebuild_atomic_rollback_v1228_10 ==="
[[ -f "$SRC" ]] || { echo "  FATAL: $SRC not found"; exit 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
# v1.236: the extracted code writes through the write boundary; load the real helper, sandboxed.
export NFTBAN_RUN_DIR="$WORK/run" NFTBAN_WRITERS_DIR="$WORK/run"
# shellcheck source=/dev/null
source "$(dirname "$SRC")/../lib/nft_writers.sh"

# v1.241: a recording nftban-core in the sandbox, never the installed one.
export NFTBAN_LIB_DIR="$WORK/lib" NFTBAN_CONFIG_DIR="$WORK/etc" CORE_LOG="$WORK/core.log"; mkdir -p "$WORK/lib/bin"; : > "$CORE_LOG"
printf '#!/bin/bash\necho "$*" >> "$CORE_LOG"; [[ -z "${CORE_FAIL:-}" ]] || { echo "no netlink"; exit 1; }\n[[ "$2" != content || ! -f "${CORE_BANS:-}" ]] || { cat "$CORE_BANS"; echo "RULESET_CONTENT elements=2" >&2; }\n[[ "$3" != --rendered-at ]] || cat > "$CORE_LOG.exact"\n' > "$WORK/lib/bin/nftban-core"; chmod +x "$WORK/lib/bin/nftban-core"
FN="$WORK/fn.sh"
awk '/^_rebuild_rollback\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "$SRC" > "$FN"
# v1.241: the rollback feeds nft through the product's _fw_nft_stdin (real code, extracted too).
awk '/^_fw_nft_stdin\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "$SRC" >> "$FN"
grep -q '^_fw_nft_stdin()' "$FN" || { no "could not extract _fw_nft_stdin()"; echo "FAIL=$FAIL"; exit 1; }
grep -q '_rebuild_rollback()' "$FN" && ok "extracted _rebuild_rollback() from cmd_firewall.sh" \
    || { no "could not extract _rebuild_rollback()"; echo "FAIL=$FAIL"; exit 1; }

# A snapshot as the product actually captures it: the COMPLETE HOST ruleset, so it
# contains foreign tables the rollback must never touch.
mk_snapshot() { # $1=dir  $2=state
    mkdir -p "$1"
    cat > "$1/ruleset.nft" <<'EOF'
table inet docker {
	chain forward {
		type filter hook forward priority 0;
	}
}
table ip nftban {
	set blacklist_ipv4 {
		type ipv4_addr
	}
	chain input {
		type filter hook input priority 0; policy drop;
	}
}
table ip6 nftban {
	set blacklist_ipv6 {
		type ipv6_addr
	}
}
table ip panelfw {
	chain input {
		type filter hook input priority 10;
	}
}
EOF
    printf 'state=%s\nreason=fixture\n' "$2" > "$1/snapshot_state"
}

# Recording nft shim. NFT_FAIL controls which invocation fails.
run_rollback() { # $1=snapshot dir ; env NFT_FAIL=none|check|commit ; FN_OVERRIDE=path -> echoes rc
    local d="$1"
    : > "$d/nft.log"
    (
        # cmd_firewall.sh:28 runs under `set -Eeuo pipefail`. pipefail is what turned
        # an awk SIGPIPE into a false "no nftban table", so the harness MUST reproduce
        # it or the large-snapshot arm below measures nothing.
        set -o pipefail
        IFS=$'\n\t' # as the loaded product files set it: an unquoted list with spaces is ONE word there
        NFT_LOG="$d/nft.log"; export NFT_LOG
        nft() {
            local IFS=' '
            printf '%s\n' "$*" >> "$NFT_LOG"
            # v1.241: the product feeds the candidate on stdin (`nft -f -`); real nft reads its
            # whole input, so the shim does too (a shim that ignored stdin would SIGPIPE the feeder).
            [[ " $* " == *" -f - "* ]] && cat > /dev/null
            case "${NFT_FAIL:-none}" in
                check)  [[ "$1" == "-c" ]] && return 1 ;;
                commit) [[ "$1" == "-f" ]] && return 1 ;;
            esac
            return 0
        }
        # shellcheck source=/dev/null
        . "${FN_OVERRIDE:-$FN}"
        _rebuild_rollback "$d"
    ) >/dev/null 2>&1
    echo $?
}

logged()     { grep -qF -- "$2" "$1/nft.log" 2>/dev/null; }
# grep -c PRINTS 0 and EXITS 1 on no-match, so `|| echo 0` would emit a second zero.
# That defect made every "zero mutation" assertion compare against "0\n0" and fail.
mutations()  { grep -cE '^-f |^-c -f ' "$1/nft.log" 2>/dev/null; true; }
commits()    { grep -cE '^-f ' "$1/nft.log" 2>/dev/null; true; }

echo "--- W. v1.241: the stored whitelist is written exactly after a committed rollback ---"
WX="ruleset whitelist-exact --stored $WORK/etc"
D="$WORK/s_wl"; mk_snapshot "$D" VALID; RC=$(run_rollback "$D")
[[ "$RC" == "0" && "$(grep -v '^ruleset content$' "$CORE_LOG")" == "$WX" ]] && ok "committed rollback: exact whitelist write, once" || no "exact write after a committed rollback" "rc=$RC $(tr '\n' ' ' < "$CORE_LOG")"
RC=$(CORE_FAIL=1 run_rollback "$D"); [[ "$RC" == "0" ]] && ok "its failure does not fail the rollback" || no "failed exact write failed the rollback" "rc=$RC"
: > "$CORE_LOG"; RC=$(NFT_FAIL=commit run_rollback "$D"); [[ "$RC" != "0" && -z "$(grep -v '^ruleset content$' "$CORE_LOG")" ]] && ok "refused commit: no exact write" || no "exact write after a refused commit" "rc=$RC"

# ---------------------------------------------------------------- eligibility
echo "--- A. rollback eligibility consumes the A2 snapshot_state contract ---"
for st in FAILED EMPTY_VERIFIED; do
    D="$WORK/s_$st"; mk_snapshot "$D" "$st"
    RC=$(run_rollback "$D")
    [[ "$RC" != "0" ]] && ok "$st: refused (rc=$RC)" || no "$st: rollback proceeded"
    [[ "$(mutations "$D")" == "0" ]] && ok "$st: ZERO nft invocation — refused before -c and -f" \
        || no "$st: nft was invoked" "$(head -1 "$D/nft.log")"
done
D="$WORK/s_missing"; mk_snapshot "$D" X; rm -f "$D/snapshot_state"
RC=$(run_rollback "$D")
[[ "$RC" != "0" && "$(mutations "$D")" == "0" ]] && ok "missing snapshot_state: refused, zero mutation" \
    || no "missing snapshot_state: not refused cleanly"

# ---------------------------------------------------------------- valid path
echo "--- B. VALID: one transaction, NFTBan-scoped, pre-validated ---"
D="$WORK/s_valid"; mk_snapshot "$D" VALID
RC=$(run_rollback "$D")
[[ "$RC" == "0" ]] && ok "VALID: rollback succeeded (rc=0)" || no "VALID: rc=$RC"
[[ "$(commits "$D")" == "1" ]] && ok "exactly ONE commit transaction (nft -f)" \
    || no "commit count = $(commits "$D"), expected 1"
logged "$D" "-c -f" && ok "pre-validation ran (nft -c -f) before commit" || no "no nft -c pre-validation"
grep -qE '^flush ruleset|^-f$' "$D/nft.log" && no "a global flush was issued" \
    || ok "NO global 'nft flush ruleset' anywhere"

# The candidate is retained on failure (operator forensics), so inspect that sandbox.
D2="$WORK/s_valid2"; mk_snapshot "$D2" VALID; NFT_FAIL=commit run_rollback "$D2" >/dev/null
CAND="$D2/rollback_candidate.nft"
if [[ -f "$CAND" ]]; then
    grep -q "docker" "$CAND" && no "FOREIGN table 'docker' appears in the candidate" \
        || ok "foreign table 'docker' never named in the candidate"
    grep -q "panelfw" "$CAND" && no "FOREIGN table 'panelfw' appears in the candidate" \
        || ok "foreign table 'panelfw' never named in the candidate"
    grep -q "table ip nftban { }" "$CAND" && ok "self-resetting idiom present (idempotent create)" \
        || no "no idempotent create in the candidate"
    grep -q "^delete table ip nftban" "$CAND" && ok "delete precedes the definition, inside the same file" \
        || no "no scoped delete in the candidate"
    grep -q "blacklist_ipv4" "$CAND" && ok "the snapshot's nftban content IS restored" \
        || no "nftban content missing from the candidate"
else
    no "candidate file not produced for inspection"
fi

# ---------------------------------------------------------------- failures
echo "--- C. failure paths mutate nothing / leave prior ruleset active ---"
D="$WORK/s_badsyntax"; mk_snapshot "$D" VALID
RC=$(NFT_FAIL=check run_rollback "$D")
[[ "$RC" != "0" ]] && ok "validation failure: rc!=0" || no "validation failure returned 0"
[[ "$(commits "$D")" == "0" ]] && ok "validation failure: NO commit attempted — zero mutation" \
    || no "a commit was attempted after failed validation"

D="$WORK/s_commitfail"; mk_snapshot "$D" VALID
RC=$(NFT_FAIL=commit run_rollback "$D")
[[ "$RC" != "0" ]] && ok "commit failure: rc!=0 (INV-P0-05 truthful failure)" || no "commit failure returned 0"
grep -qE '^flush ruleset' "$D/nft.log" && no "a flush preceded the failed commit — unfiltered interval" \
    || ok "commit failure: no preceding flush, so no standalone unfiltered interval"

D="$WORK/s_nonftban"; mkdir -p "$D"
printf 'table inet docker {\n\tchain forward {\n\t}\n}\n' > "$D/ruleset.nft"
printf 'state=VALID\n' > "$D/snapshot_state"
RC=$(run_rollback "$D")
[[ "$RC" != "0" && "$(mutations "$D")" == "0" ]] && ok "snapshot with no nftban table: refused, zero mutation" \
    || no "foreign-only snapshot was acted upon"

# ---------------------------------------------------------------- not inert
echo "--- D. ATOMIC_ROLLBACK_NOT_INERT (refusing everything is not safety) ---"
D="$WORK/s_notinert"; mk_snapshot "$D" VALID
RC=$(run_rollback "$D")
if [[ "$RC" == "0" && "$(commits "$D")" == "1" ]]; then
    ok "a VALID snapshot IS actually restored — the fix is not 'refuse everything'"
else
    no "VALID snapshot did not restore" "rc=$RC commits=$(commits "$D")"
fi

# --------------------------------------------------- large snapshot / SIGPIPE
# REGRESSION (found on lab4, Rocky 9.8, real RPM): the family probe was
#   awk '...' "$ruleset_file" | grep -q .
# `grep -q` exits at the FIRST line, so awk dies of SIGPIPE (141); cmd_firewall.sh
# runs under `set -o pipefail`, so the pipeline reported FAILURE for a table that
# was present and intact -> "snapshot contains no nftban table" -> rollback refused
# on every host whose nftban table was big enough that awk was still writing when
# grep left. Every fixture above is ~18 lines, so awk always finished first and the
# whole suite passed green against a rollback that was inert in production.
#
# This arm pins BOTH halves: the pipeline semantics directly, and the real function
# against a snapshot large enough to lose the race.
echo "--- D2. large snapshot must not be misread as 'no nftban table' (SIGPIPE) ---"

# The bug is only observable with pipefail ON, which is what the product sets.
sigpipe_demo() { # proves the harness can see the prohibited behaviour
    ( set -o pipefail
      awk 'BEGIN{for(i=0;i<20000;i++) print "x"}' | grep -q . ) >/dev/null 2>&1
    echo $?
}
[[ "$(sigpipe_demo)" != "0" ]] \
    && ok "harness CAN observe the defect (piped probe returns non-zero under pipefail)" \
    || no "harness cannot observe SIGPIPE — this arm would be vacuous"

D="$WORK/s_large"; mkdir -p "$D"
{
    printf 'table inet docker {\n\tchain forward {\n\t}\n}\n'
    printf 'table ip nftban {\n\tset blacklist_ipv4 {\n\t\ttype ipv4_addr\n\t\telements = {'
    for i in $(seq 1 20000); do printf ' 10.%d.%d.%d,' $((i/65536%256)) $((i/256%256)) $((i%256)); done
    printf ' }\n\t}\n}\n'
    printf 'table ip panelfw {\n\tchain input {\n\t}\n}\n'
} > "$D/ruleset.nft"
printf 'state=VALID\n' > "$D/snapshot_state"
# NOT a pipe-buffer threshold. Measured on lab4, `nft list set | grep -q` returned 141
# for a 4195-byte producer -- far below the 64K buffer -- while a 1445-byte producer on
# lab2 returned 0. SIGPIPE fires when grep exits before the producer has finished writing
# AND exiting; output size only makes that more likely, it is not a bound. The fixture is
# large to make the race reliable in CI, not because a threshold exists.
SZ=$(wc -c < "$D/ruleset.nft")
[[ "$SZ" -gt 65536 ]] && ok "fixture is large enough (${SZ} bytes) to make the race reliable" \
    || no "fixture too small (${SZ} bytes) to exercise the regression reliably"

# FALSIFIABILITY: run the pre-fix probe VERBATIM against this exact fixture and prove
# it fails. Without this, "large snapshot passes" cannot distinguish a fixed product
# from a fixture that is too small or a harness that lost pipefail.
prefix_probe() { # the shipped pre-fix family detection, unmodified
    local ruleset_file="$1" _f _fams=()
    for _f in ip ip6 inet; do
        if awk -v F="$_f" '
            $0 ~ "^[[:space:]]*table[[:space:]]+"F"[[:space:]]+nftban[[:space:]]*\{" {f=1}
            f {print}
            f && /^\}/ {exit}
        ' "$ruleset_file" | grep -q .; then
            _fams+=("$_f")
        fi
    done
    echo "${#_fams[@]}"
}
PRE_N=$( set -o pipefail; prefix_probe "$D/ruleset.nft" 2>/dev/null )
[[ "$PRE_N" == "0" ]] \
    && ok "MUTATION CONTROL: pre-fix piped probe finds 0 families on this fixture — it IS detectable" \
    || no "MUTATION CONTROL: pre-fix probe found $PRE_N families — fixture cannot detect the regression" "VACUOUS"

POST_N=0
for _pf in ip ip6 inet; do
    _out=$(awk -v F="$_pf" '
        $0 ~ "^[[:space:]]*table[[:space:]]+"F"[[:space:]]+nftban[[:space:]]*[{]" {f=1}
        f {print}
        f && /^[}]/ {exit}
    ' "$D/ruleset.nft") || _out=""
    [[ -n "$_out" ]] && POST_N=$((POST_N+1))
done
[[ "$POST_N" -ge 1 ]] \
    && ok "the same fixture DOES contain $POST_N nftban family/families — the pre-fix 0 was a lie" \
    || no "fixture genuinely has no nftban table — the control above proves nothing"

RC=$(run_rollback "$D")
[[ "$RC" == "0" ]] && ok "large snapshot: rollback PROCEEDS (rc=0), not refused as empty" \
    || no "large snapshot: refused" "rc=$RC — SIGPIPE regression is back"
[[ "$(commits "$D")" == "1" ]] && ok "large snapshot: exactly ONE commit transaction" \
    || no "large snapshot: commit count = $(commits "$D")"

# and the restored content must be the real table, not a truncated prefix
D3="$WORK/s_large_keep"; mkdir -p "$D3"; cp "$D/ruleset.nft" "$D3/"; cp "$D/snapshot_state" "$D3/"
NFT_FAIL=commit run_rollback "$D3" >/dev/null
C3="$D3/rollback_candidate.nft"
if [[ -f "$C3" ]]; then
    grep -q "blacklist_ipv4" "$C3" && ok "large snapshot: nftban set content present in the candidate" \
        || no "large snapshot: candidate lost the set content"
    grep -q "panelfw\|docker" "$C3" && no "large snapshot: a FOREIGN table leaked into the candidate" \
        || ok "large snapshot: foreign tables still never named"
else
    no "large snapshot: no candidate produced for inspection"
fi

# The product must not reintroduce a pipe on this probe. The guard reads CODE only:
# an earlier version of this check matched the comment that DESCRIBES the bug, so the
# comment both documented and violated the assertion. Strip comments, don't reword them.
#
# BOUNDARY (owner ruling): this stripper is NOT quote-aware -- a '#' inside a quoted
# shell string is data, not a comment. It is acceptable ONLY because it is scoped to
# this one extracted function, which is asserted below to contain no quoted '#', and
# because the injection control proves it can still fail. Do NOT lift this regex out
# as a general shell comment parser; that needs real parsing.
grep -qE "[\"'][^\"']*#" "$FN" \
    && no "_rebuild_rollback contains a quoted '#' — the naive stripper is unsafe here" \
    || ok "scope precondition: no quoted '#' in the function, stripper is sound for it"
CODE_ONLY="$WORK/fn_code_only.sh"
sed -e 's/[[:space:]]*#.*$//' "$FN" > "$CODE_ONLY"
grep -qE "awk .*\|[[:space:]]*grep -q" "$CODE_ONLY" \
    && no "_rebuild_rollback still pipes an awk extraction into 'grep -q'" \
    || ok "no 'awk | grep -q' probe remains in _rebuild_rollback (comments excluded)"
# prove that stripper cannot simply blind the check
printf 'x() { awk foo | grep -q . ; }\n' > "$WORK/inject.sh"
grep -qE "awk .*\|[[:space:]]*grep -q" <(sed -e 's/[[:space:]]*#.*$//' "$WORK/inject.sh") \
    && ok "comment-stripping guard still detects a REAL piped probe (injection control)" \
    || no "guard is blind after comment stripping — it cannot fail"

# ---------------------------------------------------------------- bans in force
echo "--- F. v1.242: the bans of now go into the rollback, not those of the snapshot ---"
export CORE_BANS="$WORK/bans"
printf 'add element ip nftban whitelist_ipv4 { 192.0.2.1 }\nadd element ip nftban blacklist_ipv4 { 11.1.0.0/24 timeout 50s }\n' > "$CORE_BANS"
D="$WORK/s_bans"; mk_snapshot "$D" VALID
# a snapshot as nft lists it: elements over several lines, a set after the ban set that must stay
bset() { printf '\tset %s {\n\t\ttype %s_addr\n\t\tflags interval,timeout\n\t\tauto-merge\n\t\telements = { %s,\n\t\t\t     %s }\n\t}\n\n' "$@"; }
{ echo "table ip nftban {"; bset blacklist_ipv4 ipv4 11.9.1.0/24 "11.9.2.0/24 timeout 1h expires 59m"; bset whitelist_ipv4 ipv4 192.0.2.8 192.0.2.9; echo "}"
  echo "table ip6 nftban {"; bset blacklist_ipv6 ipv6 2001:db8:9::/64 2001:db8:a::/64; echo "}"; } > "$D/ruleset.nft"
NFT_FAIL=commit run_rollback "$D" >/dev/null
C="$D/rollback_candidate.nft"
[[ "$(tail -n 1 "$C")" == "add element ip nftban blacklist_ipv4 { 11.1.0.0/24 timeout 50s }" ]] && ok "the bans in force are added after the definitions" || no "bans in the candidate" "$(tail -n 4 "$C")"
grep -q '11\.9\.\|2001:db8' "$C" && no "bans of the snapshot are in the candidate" || ok "no ban of the snapshot is left, in both families"
grep -q '192.0.2.8' "$C" && grep -q '192.0.2.9 }' "$C" && ! grep -q '192.0.2.1 ' "$C" && ok "the whitelist of the snapshot is unchanged" || no "whitelist in the candidate"
[[ "$(grep -c 'set blacklist_ipv' "$C")" == 2 ]] && ! grep -q 'flush' "$C" && ok "the sets stay defined, no flush in the transaction (nft 1.1.5 crashes on it)" || no "definitions or a flush in the candidate"
if unshare -rn nft list ruleset >/dev/null 2>&1; then # the real nft in an empty network namespace
    unshare -rn nft -f - < "$C" 2>"$WORK/nft.err" && ok "the real nft takes the transaction" || no "the real nft refused the transaction" "$(head -3 "$WORK/nft.err")"
else
    echo "  - no network namespace with nft here: the transaction was not given to the real nft"
fi
[[ ! -e "$CORE_LOG.exact" ]] && ok "refused commit: no lifetimes written" || no "lifetimes written after a refused commit"
RC=$(run_rollback "$D"); [[ "$RC" == "0" && "$(commits "$D")" == "1" ]] && ok "still one transaction" || no "commits" "rc=$RC $(commits "$D")"
[[ "$(cat "$CORE_LOG.exact" 2>/dev/null)" == "add element ip nftban blacklist_ipv4 { 11.1.0.0/24 timeout 50s }" ]] \
    && ok "neighbouring bans get their own lifetime back (nft joins them): the ban ranges, and only they, are written exactly" || no "exact write of the ban ranges" "$(cat "$CORE_LOG.exact" 2>&1)"
[[ ! -e "$D/rollback_bans.nft" && ! -e "$WORK/run/nft_writers.intent" ]] && ok "nothing left behind, the write section is open again" || no "left behind" "$(ls "$D" "$WORK/run")"
for why in fail empty; do
    : > "$CORE_LOG"; D="$WORK/s_bans_$why"; mk_snapshot "$D" VALID
    if [[ $why == fail ]]; then RC=$(CORE_FAIL=1 run_rollback "$D"); else RC=$(CORE_BANS=/nonexistent run_rollback "$D"); fi
    [[ "$RC" == "0" && "$(commits "$D")" == "1" ]] && ! grep -q rendered-at "$CORE_LOG" && ok "content not available ($why): the rollback is done all the same" || no "rollback refused without content ($why)" "rc=$RC"
done
unset CORE_BANS

# ---------------------------------------------------------------- guard
echo "--- E. the atomicity guard now covers this lane ---"
G="$REPO_ROOT/scripts/ci/check-nft-atomicity.sh"
if [[ -f "$G" ]]; then
    grep -q "_rebuild_rollback" <(grep -E "^REBUILD_EXEMPT=" "$G") \
        && no "_rebuild_rollback is still exempt from the atomicity guard" \
        || ok "_rebuild_rollback is no longer exempt"
    grep -q "nft\[\[:space:\]\]+flush\[\[:space:\]\]+ruleset" "$G" \
        && ok "guard pattern detects the global 'nft flush ruleset' form" \
        || no "guard still blind to global flush"
else
    no "check-nft-atomicity.sh not found"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
