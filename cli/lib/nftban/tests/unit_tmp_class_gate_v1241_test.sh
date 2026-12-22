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
# meta:description="BUG-UNIT-RUN-CLI-IN-NFTBAND-T-TMP-AND-CAPS-CLASS. Runs the REAL detector of the ARM 4 arm of scripts/ci/check-pipefail-epipe-shortcircuit.sh (detect_unit_tmp, _ut_big_producer) on fixtures. P1-P9 must be flagged: bare mktemp, mktemp -d, mktemp -t, ${TMPDIR:-/tmp} and /tmp templates, -p /tmp, a here-string of a variable filled from nft / journalctl / a log, a here-string of such a command substitution, a heredoc body expanding such a variable. N1-N8 must not: directed templates, the nftban_mktemp helper, a process substitution, a here-string of a small variable, a message mentioning mktemp, a commented site, a quoted heredoc. S1 the arm is BLOCKING (its count is part of the exit status). S2 the helper never chooses /run/nftban."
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

echo "=== N. must be clean ==="
check N "N1 template next to its destination" 'tmp=$(mktemp "${dest}.XXXXXX") || return 1'
check N "N2 directed by a substitution"       'f=$(mktemp "$(_dir)/x.XXXXXX")'
check N "N3 the helper"                       $'f=$(nftban_mktemp nftban-x)\nd=$(nftban_mktemp_dir)'
check N "N4 process substitution"             $'js=$(nft -j list ruleset)\njq -r . < <(printf \'%s\\n\' "$js" 2>/dev/null)'
check N "N5 here-string of a small variable"  $'n=$(wc -l < f)\nread -r a <<< "$n"'
check N "N6 message mentioning mktemp"        'echo "ERROR: (mktemp failed)" >&2'
check N "N7 commented site"                   '    # f=$(mktemp)'
check N "N8 quoted heredoc"                   $'lines=$(journalctl -b)\ncat <<\'EOF\'\n$lines\nEOF'

echo "=== S. gate wiring and helper ==="
blk=$(awk '/^# ARM 4/{f=1} f' "$CHK")
if grep -qE '^exit .*unit_tmp' <<<"$blk"; then ok "S1 the arm's count is part of the exit status (blocking)"; else no "S1 the arm is not blocking"; fi
hlp=$(awk '/^_nftban_scratch_dir\(\) \{/{f=1} f{print} f && /^\}/{f=0}' "$ROOT/cli/lib/nftban/lib/nft_writers.sh")
if [[ -n "$hlp" && "$hlp" == *"/run/nftban-writers"* && "$hlp" != *'/run/nftban}'* && "$hlp" != *'/run/nftban"'* ]]; then
    ok "S2 the helper uses /run/nftban-writers, never /run/nftban"
else
    no "S2 helper directory" "[$hlp]"
fi
out=$(NFTBAN_WRITERS_DIR="$W/nope" TMPDIR="$W" bash -c 'source "$1/cli/lib/nftban/lib/nft_writers.sh"; f=$(nftban_mktemp t .json); d=$(nftban_mktemp_dir t); printf "%s|%s|%s" "${f%/*}" "${f##*.}" "$(stat -c %a "$d")"' _ "$ROOT" 2>&1)
[[ "$out" == "$W|json|700" ]] && ok "S3 non-root/absent boundary dir: TMPDIR, suffix kept, dir 0700" || no "S3 helper fallback" "[$out]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
