#!/usr/bin/env bash
# =============================================================================
# NFTBan - botscan status and stats count the same patterns; status refuses --json (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_status_stats_agree_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="CLI audit 2026-12-06: with the same packaged config `botscan status` said 139/154 enabled and `botscan stats` 119/154, and `botscan status --json` printed text with exit 0. stats split each record on '|' and read field 7 (wrong for the shipped patterns whose regex contains '|') and ignored override.local; status uses the record parser and the override. Drives the real nftban_cmd_botscan with the shipped pattern files, the packaged config and an override.local that flips one enabled and one disabled pattern: stats --json patterns_enabled/patterns_total must equal the 'Patterns: N enabled / M total' line of status, and status --json (and check/patterns --json) must exit 2 with 'has no JSON output' on stderr and nothing on stdout. Config files in a temp dir; systemctl is a PATH stub; no traffic or firewall change."
#
# meta:inventory.files="botscan_status_stats_agree_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="botscan_status_stats_agree_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="botscan"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"; export NFTBAN_LIB_DIR
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/etc" "$tmp/log" "$tmp/data" "$tmp/bin"
cp -a "$REPO/etc/nftban/conf.d" "$REPO/etc/nftban/patterns.d" "$tmp/etc/"
NFTBAN_CONFIG_DIR="$tmp/etc"; export NFTBAN_CONFIG_DIR
NFTBAN_LOG_DIR="$tmp/log"; export NFTBAN_LOG_DIR
NFTBAN_DATA_DIR="$tmp/data"; export NFTBAN_DATA_DIR
NFTBAN_NO_BANNER=1; export NFTBAN_NO_BANNER
printf '#!/bin/sh\necho inactive\nexit 3\n' > "$tmp/bin/systemctl"; chmod 0755 "$tmp/bin/systemctl"
PATH="$tmp/bin:$PATH"; export PATH
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# One enabled and one disabled shipped pattern flipped by override.local (the operator file).
first_on=""; first_off=""
for f in "$NFTBAN_LIB_DIR"/data/botscan_*.patterns; do
    while IFS= read -r l; do
        [[ -z "$l" || "$l" == \#* ]] && continue
        r="${l%|*}"; en="${r##*|}"; n="${l%%|*}"
        [[ -z "$first_on" && "$en" == true ]] && first_on="$n"
        [[ -z "$first_off" && "$en" == false ]] && first_off="$n"
    done < "$f"
done
[[ -n "$first_on" ]] || fail "fixture: no enabled shipped pattern found"
printf '%s|false\n' "$first_on" > "$tmp/etc/patterns.d/botscan/override.local"
[[ -n "$first_off" ]] && printf '%s|true\n' "$first_off" >> "$tmp/etc/patterns.d/botscan/override.local"
piped=$(cat "$NFTBAN_LIB_DIR"/data/botscan_*.patterns | awk -F'|' '!/^#/ && NF > 8 { n++ } END { print n + 0 }')

run() { bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_botscan.sh" >/dev/null 2>&1; set +e +u; trap - ERR; nftban_cmd_botscan "$@"' _ "$@"; }

st=$(run status 2>/dev/null) || true
line=$(grep -E '^Patterns: +[0-9]+ enabled / [0-9]+ total' <<< "$st") || fail "status has no Patterns line: $st"
s_en=$(sed -E 's/^Patterns: +([0-9]+) enabled \/ ([0-9]+) total.*/\1/' <<< "$line")
s_tot=$(sed -E 's/^Patterns: +([0-9]+) enabled \/ ([0-9]+) total.*/\2/' <<< "$line")
js=$(run stats --json 2>/dev/null) || fail "stats --json exited non-zero"
j_en=$(jq -r '.data.botscan.patterns_enabled' <<< "$js") || fail "stats --json not JSON: $js"
j_tot=$(jq -r '.data.botscan.patterns_total' <<< "$js")
echo "  status: $s_en/$s_tot enabled  stats: $j_en/$j_tot enabled  (records whose regex has '|': $piped; override.local flips $first_on off${first_off:+, $first_off on})"
[[ "$s_tot" -gt 0 ]] || fail "status counted no patterns"
[[ "$j_en" == "$s_en" && "$j_tot" == "$s_tot" ]] || fail "stats ($j_en/$j_tot) and status ($s_en/$s_tot) count different patterns"
pass "stats --json and status count the same patterns ($s_en enabled / $s_tot total) with '|'-bearing records and override.local"

for verb in status check patterns; do
    rc=0; out=$(run "$verb" --json 2>"$tmp/err") || rc=$?
    [[ "$rc" -eq 2 ]] || fail "botscan $verb --json: exit $rc, want 2"
    [[ -z "$out" ]] || fail "botscan $verb --json printed to stdout: ${out:0:200}"
    grep -q "has no JSON output" "$tmp/err" || fail "botscan $verb --json: no 'has no JSON output' message: $(cat "$tmp/err")"
done
pass "status/check/patterns --json: exit 2, message on stderr, nothing on stdout"
run config --json 2>/dev/null | jq -e '.data.config_file' >/dev/null || fail "config --json no longer JSON"
pass "config --json and stats --json still JSON"
echo "ALL PASS"
