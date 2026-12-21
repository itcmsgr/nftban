#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: module depends "Most Common Dependencies" is sorted by count
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="module-depends-top-sort-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="module_depends_top_sort_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="module-report"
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
# meta:description="BUG-MODULE-DEPENDS-TOP-LIST-SORT-KEY-WRONG (CI-A027). Up to v1.240 nftban_module_analyze_dependencies sorted the 'Most Common Dependencies' lines with sort -t'(' -k2 -rn: field 2 starts with 'used by', so every numeric key was 0 and the list came out in reverse name order. Runs the REAL function on an in-memory inventory (12 dependencies, counts chosen so name order and count order differ) and checks the printed top 10 is highest count first, name as tie-break. NFTBAN_TEST_SUBJECT can point at another copy of the module (used for the BEFORE run). Hermetic: no files read but the subject."
# meta:inventory.files="cli/lib/nftban/core/nftban_report_module.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_report_module.sh}"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

# dependency -> number of modules using it (name order and count order differ on purpose)
declare -A WANT=([alpha]=1 [bravo]=7 [charlie]=3 [delta]=12 [echo]=2 [foxtrot]=9
                 [golf]=4 [hotel]=7 [india]=5 [juliet]=11 [kilo]=6 [lima]=8)
EXPECTED=$'delta 12\njuliet 11\nfoxtrot 9\nlima 8\nbravo 7\nhotel 7\nkilo 6\nindia 5\ngolf 4\ncharlie 3'

# shellcheck disable=SC2034  # NFTBAN_MODULE_INVENTORY is read by the sourced subject's function
run_subject() {
    (
        # shellcheck source=/dev/null
        source "$1" >/dev/null 2>&1 || exit 97
        set +e
        NFTBAN_MODULE_INVENTORY=()
        local d i
        for d in "${!WANT[@]}"; do
            for ((i = 1; i <= WANT[$d]; i++)); do
                NFTBAN_MODULE_INVENTORY["/x/${d}_${i}.sh"]="m_${d}_${i}|1.0|core|2026-01-01|${d}|o|h|d"
            done
        done
        nftban_module_analyze_dependencies 2>/dev/null
    )
}
# the lines under "Most Common Dependencies:" up to the first blank line, as "name count"
top_list() {
    awk '/^Most Common Dependencies:/{f=1; next} f && /^$/{exit}
         f { n=$0; sub(/^ +/, "", n); split(n, a, " "); c=$0; sub(/.*used by /, "", c); sub(/ modules\).*/, "", c); print a[1], c }'
}

echo "=== module depends top-10 sort (subject: ${SUBJECT#"$LIB_DIR"/}) ==="
out=$(run_subject "$SUBJECT"); rc=$?
[[ $rc -ne 97 ]] && ok "M0 subject sources and the function runs" || bad "M0 subject could not be sourced"
got=$(top_list <<<"$out")
if [[ "$got" == "$EXPECTED" ]]; then
    ok "M1 top 10 is highest count first, name as tie-break"
else
    bad "M1 top 10 order wrong; got: $(tr '\n' ',' <<<"$got")"
fi
[[ $(grep -c '' <<<"$got") -eq 10 ]] && ok "M2 exactly 10 lines (12 dependencies)" || bad "M2 not 10 lines"

# Negative arm: the v1.240 pipeline on the same lines must NOT give the expected order
# (proves M1 can fail and the fixture separates the two orders).
old=$(for d in "${!WANT[@]}"; do printf "  %-20s (used by %d modules)\n" "$d" "${WANT[$d]}"; done \
      | sort -t'(' -k2 -rn)
old_top=$(printf 'Most Common Dependencies:\n%s\n\n' "$(awk 'NR<=10' <<<"$old")" | top_list)
[[ "$old_top" != "$EXPECTED" ]] && ok "N1 the v1.240 sort key gives a different order (fixture discriminates)" \
    || bad "N1 fixture does not separate the v1.240 order"

echo "=== module_depends_top_sort: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
