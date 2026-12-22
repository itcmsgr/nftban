#!/usr/bin/env bash
# =============================================================================
# NFTBan - the unit-context /tmp class gate detects what it claims (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="unit_tmp_class_gate_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-UNIT-RUN-CLI-IN-NFTBAND-T-TMP-AND-CAPS-CLASS. Runs the REAL detector of the ARM 4 arm of scripts/ci/check-pipefail-epipe-shortcircuit.sh (detect_unit_tmp, _ut_big_producer) on fixtures. P1-P9 must be flagged: bare mktemp, mktemp -d, mktemp -t, ${TMPDIR:-/tmp} and /tmp templates, -p /tmp, a here-string of a variable filled from nft / journalctl / a log, a here-string of such a command substitution, a heredoc body expanding such a variable. N1-N8 must not: directed templates, the nftban_mktemp helper, a process substitution, a here-string of a small variable, a message mentioning mktemp, a commented site, a quoted heredoc. S1 the arm is BLOCKING (its count is part of the exit status). S2-S8 the helper's directory decision (_nftban_scratch_pick, euid as an argument, no root needed): root + root-owned boundary dir -> /run/nftban-writers; root never uses the run dir; the owner of the run dir (service account), real dir, not group/other-writable -> the run dir; a symlink, a group- or other-writable run dir, or another account -> TMPDIR; real mktemp keeps the suffix, 0600 files, 0700 dirs. P11-P12 a bare mktemp behind a redirection; N9-N11 a directed template with a redirection, the boundary dir, a mktemp() stub. R1-R3 mktemp into the service account's /run/nftban is UNIT_TMP_RUN_DIR; R4 that rule is REPORT mode until #1758 lands."
#
# meta:inventory.files="unit_tmp_class_gate_v1241_test.sh,scripts/ci/check-pipefail-epipe-shortcircuit.sh,cli/lib/nftban/lib/nft_writers.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="unit_tmp_class_gate_v1241_test"
# meta:ta.owner="test-infra"
# meta:ta.module="epipe-guard"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CHK="$ROOT/scripts/ci/check-pipefail-epipe-shortcircuit.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

fns=$(awk '/^_ut_big_producer\(\) \{/{f=1} /^detect_unit_tmp\(\) \{/{f=1} f{print} f && /^\}/{f=0}' "$CHK")
[[ "$fns" == *"detect_unit_tmp()"* && "$fns" == *"_ut_big_producer()"* ]] || { echo "FAIL: detector functions not found in $CHK"; exit 1; }

check() { # check <P|N> <label> <fixture text>
    printf '%s\n' "$3" > "$W/f.sh"
    local out
    out=$(bash -c 'eval "$1"; detect_unit_tmp "$2"' _ "$fns" "$W/f.sh" 2>&1)
    if [[ "$1" == P ]]; then
        [[ -n "$out" ]] && ok "flagged: $2" || no "NOT flagged: $2"
    else
        [[ -z "$out" ]] && ok "clean: $2" || no "false positive: $2" "[$out]"
    fi
}

echo "=== P. must be flagged ==="
check P "P1 bare \$(mktemp)"            'f=$(mktemp) || return 1'
check P "P2 \$(mktemp -d)"              'd=$(mktemp -d)'
check P "P3 mktemp -t"                  'f=$(mktemp -t nftban-x-XXXXXX.txt)'
check P "P4 \${TMPDIR:-/tmp} template"  'f=$(mktemp "${TMPDIR:-/tmp}/nftban.XXXXXX")'
check P "P5 /tmp template"              'd=$(mktemp -d /tmp/nftban-update.XXXXXX)'
check P "P6 -p /tmp"                    'f=$(mktemp -p /tmp x.XXXXXX)'
check P "P7 here-string of an nft listing" $'js=$(nft -j list ruleset 2>/dev/null)\njq -r . <<<"$js"'
check P "P8 here-string of journalctl"  $'out="$(journalctl -u nftband --since -1h)"\nwhile read -r l; do :; done <<< "$out"'
check P "P9 here-string of a substitution" 'grep -c x <<< "$(nft list ruleset)"'
check P "P10 heredoc body of a log read" $'lines=$(tail -n 5000 "$NFTBAN_BAN_LOG")\ncat <<EOF\n$lines\nEOF'
check P "P11 bare mktemp behind a redirection" 'serr="$(mktemp 2>/dev/null || echo /dev/null)"'
check P "P12 bare mktemp, stderr redirected"  'f=$(mktemp 2> /dev/null) || return 1'

echo "=== N. must be clean ==="
check N "N1 template next to its destination" 'tmp=$(mktemp "${dest}.XXXXXX") || return 1'
check N "N2 directed by a substitution"       'f=$(mktemp "$(_dir)/x.XXXXXX")'
check N "N3 the helper"                       $'f=$(nftban_mktemp nftban-x)\nd=$(nftban_mktemp_dir)'
check N "N4 process substitution"             $'js=$(nft -j list ruleset)\njq -r . < <(printf \'%s\\n\' "$js" 2>/dev/null)'
check N "N5 here-string of a small variable"  $'n=$(wc -l < f)\nread -r a <<< "$n"'
check N "N6 message mentioning mktemp"        'echo "ERROR: (mktemp failed)" >&2'
check N "N7 commented site"                   '    # f=$(mktemp)'
check N "N8 quoted heredoc"                   $'lines=$(journalctl -b)\ncat <<\'EOF\'\n$lines\nEOF'
check N "N9 directed template plus a redirection" 'f=$(mktemp "${dest}.XXXXXX" 2>/dev/null) || return 1'
check N "N10 the boundary dir is not the run dir" 'f=$(mktemp -p /run/nftban-writers x.XXXXXX)'
check N "N11 a mktemp() stub definition"      '        mktemp() { echo /dev/null; }'

echo "=== R. UNIT_TMP_RUN_DIR (root scratch in the service account's /run/nftban) ==="
rcheck() { # rcheck <label> <fixture>: the finding must be UNIT_TMP_RUN_DIR
    printf '%s\n' "$2" > "$W/f.sh"
    local out
    out=$(bash -c 'eval "$1"; detect_unit_tmp "$2"' _ "$fns" "$W/f.sh" 2>&1)
    [[ "$out" == *$'\tUNIT_TMP_RUN_DIR\t'* ]] && ok "run dir: $1" || no "run dir NOT flagged: $1" "[$out]"
}
rcheck "R1 \${NFTBAN_RUN_DIR:-/run/nftban} template" 'f=$(mktemp "${NFTBAN_RUN_DIR:-/run/nftban}/nftban_x_XXXXXX")'
rcheck "R2 mktemp -d into the run dir"            'd=$(mktemp -d "${NFTBAN_RUN_DIR}/x.XXXXXX")'
rcheck "R3 literal /run/nftban with -p"           'f=$(mktemp -p /run/nftban x.XXXXXX)'
blk2=$(awk '/^# ARM 4/{f=1} f' "$CHK")
if grep -qE '^printf .UNIT_TMP_RUN_DIR_SITES' <<<"$blk2" && ! grep -qE '^exit .*unit_run_dir' <<<"$blk2"; then
    ok "R4 UNIT_TMP_RUN_DIR is counted in REPORT mode (not in the exit status until #1758 lands)"
else
    no "R4 UNIT_TMP_RUN_DIR mode"
fi

echo "=== S. gate wiring and helper ==="
blk=$(awk '/^# ARM 4/{f=1} f' "$CHK")
if grep -qE '^exit .*unit_tmp' <<<"$blk"; then ok "S1 the arm's count is part of the exit status (blocking)"; else no "S1 the arm is not blocking"; fi
# The helper's decision, all three branches, without root: _nftban_scratch_pick takes the euid.
# "/" stands in for a root-owned directory; $W/run is owned by the test's own account.
NW="$ROOT/cli/lib/nftban/lib/nft_writers.sh"
me=$(id -u); T="$W/tmpdir"; mkdir -p "$T" "$W/run"; chmod 0755 "$W/run"; ln -s "$W/run" "$W/runlink"
pick() { # pick <euid> <writers dir> <run dir>
    NFTBAN_WRITERS_DIR="$2" NFTBAN_RUN_DIR="$3" TMPDIR="$T" bash -c 'source "$1"; _nftban_scratch_pick "$2"' _ "$NW" "$1" 2>&1
}
o=$(pick 0 / "$W/run");          [[ "$o" == / ]]   && ok "S2 root + root-owned boundary dir: the boundary dir" || no "S2 root branch" "[$o]"
o=$(pick 0 "$W/nope" /);         [[ "$o" == "$T" ]] && ok "S3 root never uses the run dir, even a root-owned one: TMPDIR" || no "S3 root and the run dir" "[$o]"
if [[ "$me" != 0 ]]; then
    o=$(pick 0 "$W/run" "$W/nope"); [[ "$o" == "$T" ]] && ok "S3b root + boundary dir owned by another account: TMPDIR" || no "S3b boundary dir owner" "[$o]"
fi
o=$(pick "$me" "$W/nope" "$W/run")
if [[ "$me" == 0 ]]; then
    [[ "$o" == "$T" ]] && ok "S4 (euid 0 here: the owner branch is the root branch)" || no "S4 root owner" "[$o]"
else
    [[ "$o" == "$W/run" ]] && ok "S4 run dir owner (service account), 0755, real dir: the run dir" || no "S4 owner branch" "[$o]"
fi
o=$(pick "$me" "$W/nope" "$W/runlink"); [[ "$o" == "$T" ]] && ok "S5 run dir is a symlink: TMPDIR" || no "S5 symlink" "[$o]"
chmod 0775 "$W/run"; o=$(pick "$me" "$W/nope" "$W/run"); [[ "$o" == "$T" ]] && ok "S5b run dir group-writable: TMPDIR" || no "S5b group-writable" "[$o]"
chmod 0757 "$W/run"; o=$(pick "$me" "$W/nope" "$W/run"); [[ "$o" == "$T" ]] && ok "S5c run dir other-writable: TMPDIR" || no "S5c other-writable" "[$o]"
chmod 0755 "$W/run"
o=$(pick $((me + 1)) "$W/nope" "$W/run"); [[ "$o" == "$T" ]] && ok "S6 another account (not the owner): TMPDIR" || no "S6 other user" "[$o]"
# The real mktemp through the helper: suffix kept, dir 0700, file 0600, in the dir the decision chose.
out=$(NFTBAN_WRITERS_DIR="$W/nope" NFTBAN_RUN_DIR="$W/nope" TMPDIR="$T" bash -c 'source "$1"; f=$(nftban_mktemp t .json); d=$(nftban_mktemp_dir t); printf "%s|%s|%s|%s" "${f%/*}" "${f##*.}" "$(stat -c %a "$d")" "$(stat -c %a "$f")"' _ "$NW" 2>&1)
[[ "$out" == "$T|json|700|600" ]] && ok "S7 fallback: TMPDIR, suffix kept, dir 0700, file 0600" || no "S7 helper fallback" "[$out]"
if [[ "$me" != 0 ]]; then
    out=$(NFTBAN_WRITERS_DIR="$W/nope" NFTBAN_RUN_DIR="$W/run" TMPDIR="$T" bash -c 'source "$1"; f=$(nftban_mktemp t); printf "%s|%s" "${f%/*}" "$(stat -c %a "$f")"' _ "$NW" 2>&1)
    [[ "$out" == "$W/run|600" ]] && ok "S8 the owner's real mktemp lands in its run dir, 0600" || no "S8 owner mktemp" "[$out]"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
