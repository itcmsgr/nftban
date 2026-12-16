#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 R11: elapsed time for a person at a terminal only
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli-elapsed-time-tty-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="cli_elapsed_time_tty_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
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
# meta:description="UX-CLI-ELAPSED-TIME-HUMAN-TTY (v1.241 R11, owner decided): 'Completed in 2.4s' on stderr, human TTY only, threshold 1 s; JSON/CSV/quiet/non-TTY output unchanged. Extracts the REAL _nftban_elapsed_wanted / _nftban_elapsed_text from cli/sbin/nftban. Asserts the text format and the 1 s threshold (0.999999 s prints nothing), comma decimal separators, that a non-TTY run never asks for the line, and (under a pseudo-terminal from script(1), when available) that a TTY run asks for it unless --json, -j, --csv, --format, -q, --quiet, --silent or NFTBAN_QUIET is present. Also pins that the dispatcher keeps the exit status of main and prints only on success. Run against the v1.240 tree the functions are absent and the checks FAIL (negative control). Hermetic."
# meta:inventory.files="cli/sbin/nftban"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
ROUTER="$ROOT/cli/sbin/nftban"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

extract() { awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}' "$ROUTER"; }
{ extract _nftban_elapsed_wanted; extract _nftban_elapsed_text; } > "$W/fn.sh"
[[ -s "$W/fn.sh" ]] || bad "elapsed functions not found in cli/sbin/nftban"

txt() { bash -c 'source "$1"; _nftban_elapsed_text "$2" "$3"' _ "$W/fn.sh" "$1" "$2" 2>&1; }

echo "[1] text and threshold"
[[ "$(txt 100.000000 102.400000)" == "Completed in 2.4s" ]] && ok "2.4 s -> 'Completed in 2.4s'" || bad "2.4 s gave '$(txt 100.000000 102.400000)'"
[[ "$(txt 100.000000 101.000000)" == "Completed in 1.0s" ]] && ok "exactly 1 s prints" || bad "1 s gave '$(txt 100.000000 101.000000)'"
[[ -z "$(txt 100.000000 100.999999)" ]] && ok "0.999999 s prints nothing" || bad "under 1 s printed '$(txt 100.000000 100.999999)'"
[[ "$(txt 99.950000 165.050000)" == "Completed in 65.1s" ]] && ok "carry across the second boundary (65.1 s)" || bad "65.1 s gave '$(txt 99.950000 165.050000)'"
[[ "$(txt 100,000000 103,500000)" == "Completed in 3.5s" ]] && ok "comma decimal separator accepted" || bad "comma locale gave '$(txt 100,000000 103,500000)'"
[[ -z "$(txt "" 103.500000)" ]] && ok "no start time -> nothing" || bad "empty start printed"

echo "[2] non-TTY never asks for the line"
r=$(bash -c 'source "$1"; _nftban_elapsed_wanted status && echo yes || echo no' _ "$W/fn.sh" </dev/null 2>/dev/null | cat)
[[ "$r" == "no" ]] && ok "piped stdout/stderr -> no elapsed line" || bad "non-TTY asked for the line ($r)"

echo "[3] TTY: asked for, unless a machine or quiet format is requested"
if command -v script >/dev/null 2>&1; then
    tty_try() {  # tty_try <env-assignment-or-empty> <args...>
        local envs="$1"; shift
        script -qec "env $envs bash -c 'source \"$W/fn.sh\"; _nftban_elapsed_wanted \"\$@\" && echo ANSWER=yes || echo ANSWER=no' _ $*" /dev/null 2>/dev/null \
            | tr -d '\r' | sed -n 's/^ANSWER=//p'
    }
    [[ "$(tty_try "" status)" == "yes" ]] && ok "TTY 'status' -> elapsed line" || bad "TTY 'status' did not ask ($(tty_try "" status))"
    for a in --json -j --csv --format=json -q --quiet --silent; do
        [[ "$(tty_try "" status "$a")" == "no" ]] && ok "TTY with $a -> no line" || bad "TTY with $a asked for the line"
    done
    [[ "$(tty_try "NFTBAN_QUIET=1" status)" == "no" ]] && ok "TTY with NFTBAN_QUIET=1 -> no line" || bad "NFTBAN_QUIET ignored"
else
    echo "  [SKIP] script(1) not installed: TTY arms not executed"
fi

echo "[4] dispatcher contract"
tailblk=$(awk '/^_nftban_t0=/{f=1} f' "$ROUTER")
grep -q 'main "\$@" || _nftban_rc=\$?' <<<"$tailblk" && ok "main's exit status is captured" || bad "main invocation changed"
grep -q '^exit "\$_nftban_rc"' <<<"$tailblk" && ok "the script exits with main's status" || bad "exit status not propagated"
grep -q '(( _nftban_rc == 0 )) && _nftban_elapsed_wanted' <<<"$tailblk" && ok "elapsed line only after success" || bad "elapsed printed regardless of status"
grep -q '>&2' <<<"$tailblk" && ok "elapsed line goes to stderr" || bad "elapsed line not on stderr"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
