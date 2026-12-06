#!/usr/bin/env bash
# =============================================================================
# NFTBan - do not rewrite an UNBOUNDED nft payload (G2, v1.240 extension)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-unbounded-payload-rewrite"
# meta:type="ci-guard"
# meta:version="2.0.0"
# meta:created_date="2026-09-03"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="BLOCKING for NEW sites. Two rules over every parameter expansion that copies its operand (${v//p/r}, ${v/p/r}, ${v%p}, ${v%%p}, ${v#p}, ${v##p}). Rule A (predicate): ${v//[[:space:]]/} or ${v//[[:blank:]]/} inside [[ ]] where v was captured from ANY nft invocation, direct or through _nftban_capture3 / printf -v; the bounded predicate nftban_has_non_whitespace costs nothing, so payload size is not argued. Rule B (rewrite): any of the forms above where v holds an UNBOUNDED nft payload: a contents subcommand (list ruleset/table/set/sets/map/maps/meter/meters/chain/flowtable; -t/--terse makes set/map/meter listings bounded), an nft call whose arguments come from \"$@\" (origin NFT_ARGS), or nft set-dump text (a capture that extracts 'elements = ', e.g. from a dump file). A capture whose output is reduced in the same command (| wc, | head, | tail, grep -c) is bounded. The taint follows self-derived assignments (v=$(printf '%s' \"$v\" | sed ...), v=\"${v// /}\") back to the original capture. Sites present when v2 landed are recorded in scripts/ci/data/unbounded-payload-rewrite-baseline.tsv (count per file/function/variable/form/origin): a count above the baseline or an unlisted key FAILS; a count below it is reported STALE (non-blocking) so the row can be removed."
# meta:input="every *.sh under cli/lib/nftban excluding tests/; scripts/ci/data/unbounded-payload-rewrite-baseline.tsv"
# meta:output="one line per site above the baseline; exit 1 if any. --print-baseline prints the current detection as a baseline file."
# meta:inventory.files="cli/lib/nftban/lib/shell_predicates.sh,scripts/ci/data/unbounded-payload-rewrite-baseline.tsv"
# meta:inventory.privileges="none"
#
# WHY v2 (PERF_SIMILAR_PATTERNS_SWEEP_2026_12_03, P-03). v1 PASSED on 9544de95
# with known sites present, because:
#   1. it treated PLURAL `list sets` / `list maps` as "names only". On nft 1.0.9
#      they print every element: `nft list sets ip` 417 471 B vs `nft -t list
#      sets ip` 1 162 B. The premise was false for sets, maps and meters;
#   2. it only saw a literal `VAR=$(nft ... list ...)` line. A capture through a
#      helper (`_nftban_capture3 _out _err _rc "$_nft" list sets ...`) or through
#      "$@" arguments (`out=$(nft -j "$@")`) was invisible;
#   3. it only matched the `[[ ${v//[[:space:]]/} ]]` test form. Literal-pattern
#      substitutions (`${blob// /}`, `${blob//[^,]/}`) and `%`/`#` trims on the
#      same payload have the same per-byte cost (cmd_firewall.sh
#      _fw_count_dump_elems: 21 s per call at 3 482 elements, inside the rebuild
#      write lock).
#
# BASELINE, NOT ALLOW-LIST. v1 shipped without an allow-list because every match
# it could see had been remediated. v2 widens the class and finds sites that are
# still open (some fixed by separate PRs), so it carries a ratchet: the baseline
# records how many sites each (file, function, variable, form, origin) key had
# when v2 landed. NEW keys and HIGHER counts fail. LOWER counts are STALE and do
# not fail: a fix that removes a site must not turn CI red for an unrelated PR
# that merges after it. Drop the row in the fixing PR or the next one.
# Regenerate: scripts/ci/check-unbounded-payload-rewrite.sh --print-baseline
# =============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 2

BASELINE="${UNBOUNDED_PAYLOAD_BASELINE:-scripts/ci/data/unbounded-payload-rewrite-baseline.tsv}"
SELF="$(realpath "${BASH_SOURCE[0]}")"
MODE="check"
[[ "${1:-}" == "--print-baseline" ]] && MODE="print"

# scan_file <file> : one line per site
#   SITE<TAB>file<TAB>line<TAB>function<TAB>var<TAB>form<TAB>origin<TAB>rule<TAB>use<TAB>capture
scan_file() {
    local f="$1"
    [[ "$(realpath "$f")" == "$SELF" ]] && return 0
    LC_ALL=C awk -v file="$f" '
    function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); gsub(/\t/, " ", s); return s }
    # logical line starting at m (follows trailing backslashes)
    function joined(m,   s, k) {
        s = line[m]; k = m
        while (s ~ /\\[[:space:]]*$/ && k < NR) { sub(/\\[[:space:]]*$/, " ", s); k++; s = s line[k] }
        return s
    }
    function is_nft(c) {
        return (c ~ /(^|[^A-Za-z0-9_.\/-])nft[[:space:]"]/ || c ~ /\$\{?_*nft\}?["[:space:]]/ || c ~ /NFTBAN_NFT_BIN|\$\{?NFT_BIN/)
    }
    # origin class of a capture command text
    function classify(c) {
        # output reduced inside the capture (| wc, | head/tail -n, grep -c): bounded
        reduced = (c ~ /\|[[:space:]]*(wc|head|tail)[[:space:]]/ || c ~ /grep[[:space:]]+-[A-Za-z]*c/)
        if (is_nft(c)) {
            if (reduced) return "NFT_BOUNDED"
            if (c ~ /(^|[[:space:]"])(-t|--terse)[[:space:]"]/ && c ~ /list[[:space:]"]+(set|sets|map|maps|meter|meters)([[:space:]"]|\)|$)/) return "NFT_BOUNDED"
            if (c ~ /list[[:space:]"]+(ruleset|table|set|sets|map|maps|meter|meters|chain|flowtable)([[:space:]"]|\)|$)/) return "NFT_DUMP"
            if (c ~ /list[[:space:]"]+[a-z]+/) return "NFT_BOUNDED"
            if (c ~ /"\$@"|\$@|\$\*/) return "NFT_ARGS"
            return "NFT_BOUNDED"
        }
        if (c ~ /elements = / && !reduced) return "NFT_DUMP_TEXT"
        return ""
    }
    { line[NR] = $0 }
    END {
        fn = "-"
        for (n = 1; n <= NR; n++) {
            l = line[n]
            if (l ~ /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_:]*[[:space:]]*\(\)[[:space:]]*(\{[[:space:]]*)?$/ ||
                l ~ /^[A-Za-z_][A-Za-z0-9_:]*[[:space:]]*\(\)[[:space:]]*\{/) {
                fs = l; sub(/^[[:space:]]*(function[[:space:]]+)?/, "", fs); sub(/[[:space:]]*\(.*$/, "", fs)
                fn = fs; fstart[n] = 1
            }
            if (l ~ /^[[:space:]]*#/) continue
            rest = l
            while (match(rest, /\$\{[A-Za-z_][A-Za-z0-9_]*(\/\/|\/|%%|%|##|#)/)) {
                tok = substr(rest, RSTART + 2, RLENGTH - 2)
                after = substr(rest, RSTART + RLENGTH)
                rest = after
                v = tok; sub(/(\/\/|\/|%%|%|##|#)$/, "", v)
                op = substr(tok, length(v) + 1)
                form = (op == "//" || op == "/") ? "subst" : "trim"
                ws = 0
                if (op == "//" && after ~ /^\[\[:(space|blank):\]\]\/\}/ && l ~ /\[\[/) { ws = 1; form = "ws-test" }
                # walk back to the capture of v, through self-derived assignments
                cls = ""; cap = ""
                lo = (n > 400) ? n - 400 : 1
                for (m = n; m >= lo; m--) {
                    if (m < n && fstart[m]) break
                    p = joined(m)
                    hit = 0; rhs = ""
                    if (match(p, "(^|[^A-Za-z0-9_$])" v "\\+?=")) { hit = 1; rhs = substr(p, RSTART + RLENGTH) }
                    else if (match(p, "_nftban_capture3[[:space:]]+" v "[[:space:]]")) { hit = 1; rhs = substr(p, RSTART + RLENGTH) }
                    else if (match(p, "printf[[:space:]]+-v[[:space:]]+\"?" v "\"?[[:space:]]")) { hit = 1; rhs = substr(p, RSTART + RLENGTH) }
                    if (!hit) continue
                    if (m == n) {
                        # same line as the use: only what precedes the use can be the capture
                        # (`if v=$(nft ...) && [[ ${v//...} ]]`); `v="${v// /}"` is self-derived
                        k = index(rhs, "${" v)
                        if (k > 0) rhs = substr(rhs, 1, k - 1)
                        if (rhs !~ /\$\(|_nftban_capture3/) continue
                    }
                    # self-derived (v=... "$v" ...): keep walking to the original capture
                    if (rhs ~ ("\\$\\{?" v "([^A-Za-z0-9_]|$)")) continue
                    cls = classify(rhs); cap = trim(p)
                    break
                }
                if (cls == "") continue
                rule = ""
                if (ws) rule = "A"
                else if (cls == "NFT_DUMP" || cls == "NFT_ARGS" || cls == "NFT_DUMP_TEXT") rule = "B"
                if (rule == "") continue
                printf "SITE\t%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", file, n, fn, v, form, cls, rule, trim(l), cap
            }
        }
    }
    ' "$f"
}

SITES_FILE="$(mktemp)"
[[ -n "$SITES_FILE" ]] || { echo "FAIL: mktemp"; exit 2; }
trap 'rm -f -- "$SITES_FILE"' EXIT
while IFS= read -r f; do
    scan_file "$f"
done < <(find cli/lib/nftban -name '*.sh' -not -path '*/tests/*' | LC_ALL=C sort) > "$SITES_FILE"

# key = file|function|var|form|origin
declare -A DET=() BASE=()
while IFS=$'\t' read -r _tag file _ln fn v form cls _rest; do
    [[ "$_tag" == "SITE" ]] || continue
    k="$file|$fn|$v|$form|$cls"
    DET[$k]=$(( ${DET[$k]:-0} + 1 ))
done < "$SITES_FILE"

if [[ "$MODE" == "print" ]]; then
    printf '# Baseline for scripts/ci/check-unbounded-payload-rewrite.sh (G2 v2).\n'
    printf '# One row per (file, function, variable, form, origin): sites present when recorded.\n'
    printf '# A count ABOVE a row, or a key not listed, FAILS CI. A count BELOW is STALE: lower/remove the row.\n'
    printf '# Do not add rows to make a new site pass: fix the site.\n'
    printf '# Regenerate: scripts/ci/check-unbounded-payload-rewrite.sh --print-baseline\n'
    printf '# file\tfunction\tvar\tform\torigin\tcount\n'
    for k in "${!DET[@]}"; do
        IFS='|' read -r file fn v form cls <<< "$k"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$file" "$fn" "$v" "$form" "$cls" "${DET[$k]}"
    done | LC_ALL=C sort
    exit 0
fi

echo "=== check-unbounded-payload-rewrite (G2 v2, BLOCKING for new sites; baseline $BASELINE) ==="
if [[ ! -f "$BASELINE" ]]; then
    echo "FAIL [G2_BASELINE_MISSING] $BASELINE absent — cannot ratchet an unrecorded population"
    exit 1
fi
bad_rows=0
while IFS=$'\t' read -r file fn v form cls cnt; do
    [[ -z "$file" || "$file" == \#* ]] && continue
    if [[ ! "${cnt:-}" =~ ^[1-9][0-9]*$ ]]; then
        echo "FAIL [G2_BASELINE_SCHEMA] $file $fn $v — count=${cnt:-}"; bad_rows=$((bad_rows + 1)); continue
    fi
    BASE["$file|$fn|$v|$form|$cls"]="$cnt"
done < "$BASELINE"

new=0
while IFS=$'\t' read -r _tag file ln fn v form cls rule use cap; do
    [[ "$_tag" == "SITE" ]] || continue
    k="$file|$fn|$v|$form|$cls"
    b="${BASE[$k]:-0}"
    if [[ "${DET[$k]}" -gt "$b" ]]; then
        printf '%s:%s: [rule %s] %s on $%s captured from %s (function %s: %d site(s), baseline %d)\n' \
            "$file" "$ln" "$rule" "$form" "$v" "$cls" "$fn" "${DET[$k]}" "$b"
        printf '    %s\n    captured by: %s\n' "$use" "$cap"
        new=$((new + 1))
    fi
done < "$SITES_FILE"

stale=0
for k in "${!BASE[@]}"; do
    n="${DET[$k]:-0}"
    if [[ "$n" -lt "${BASE[$k]}" ]]; then
        printf 'STALE [G2_BASELINE_STALE] %s — %d site(s) detected, baseline records %d; lower/remove the row\n' \
            "${k//|/ }" "$n" "${BASE[$k]}"
        stale=$((stale + 1))
    fi
done

total=$(grep -c '^SITE' "$SITES_FILE" || true)
echo "G2_SITES_DETECTED=$total G2_BASELINE_KEYS=${#BASE[@]} G2_NEW_SITES=$new G2_STALE_ROWS=$stale"
if (( new == 0 && bad_rows == 0 )); then
    echo "PASS: no unbounded nft payload rewrite beyond the recorded baseline"
    exit 0
fi
echo "FAIL: $new site(s) beyond the baseline. Rule A: use nftban_has_non_whitespace"
echo "      (lib/shell_predicates.sh). Rule B: do not copy the payload in bash; bound the"
echo "      read (nft -t, nft -j | jq, one awk/sed/tr pipeline) instead."
exit 1
