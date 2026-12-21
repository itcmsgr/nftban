#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L3 - failed-enable rebuild excerpt prints each line once
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="enable_rebuild_excerpt_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 UX-L3: when nftban enable fails at [4/10], service_control.sh prints a bounded excerpt of the rebuild output. It used to print the first 5 cause lines (REFUSED/refused/invalid/ERROR) AND the last 5 lines, so a short failure output printed the same cause lines twice. Now one pass: the first 5 cause lines, or the last 5 lines when none matches, in order, each once. The test evaluates the REAL excerpt expression taken from service_control.sh (the here-string after `done <<<` in the [4/10] block) on fixed outputs: E1 4 cause lines -> 4 lines once; E2 12 plain lines -> the last 5 in order; E3 8 cause lines -> the first 5; E4 3 plain lines -> 3 lines. In-memory, no command run."
# meta:input="cli/lib/nftban/lib/service_control.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,sed"
# meta:inventory.files="cli/lib/nftban/lib/service_control.sh"
# meta:inventory.binaries="bash,awk,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="enable_rebuild_excerpt_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="service-control"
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
LIB="$TEST_DIR/../lib/service_control.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 UX-L3: failed-enable rebuild excerpt ==="
# The excerpt expression: from `done <<< ` (the rebuild-line loop) to the line closing it.
expr_txt="$(awk '/done <<< "\$\(printf .%s\\n. "\$_fw_out"/ { on = 1; sub(/^.*done <<< /, "") } on { print } on && /\)"[[:space:]]*$/ { exit }' "$LIB")"
if [[ -z "$expr_txt" ]]; then
    no "E0 excerpt expression found in service_control.sh"
    echo "RESULT: FAIL"; exit 1
fi
excerpt(){ local _fw_out="$1" out; eval "out=$expr_txt"; printf '%s\n' "$out"; }

cause=$'Error: invalid set element\nREFUSED: ruleset check failed\nERROR: nft -c rc=1\nrebuild refused: previous ruleset kept'
r="$(excerpt "$cause")"
[[ "$r" == "$cause" ]] && ok "E1 4 cause lines are printed once each, in order" \
    || no "E1" "$(tr '\n' '|' <<<"$r")"

plain="$(printf 'line %s\n' 1 2 3 4 5 6 7 8 9 10 11 12)"
r="$(excerpt "$plain")"
[[ "$r" == "$(printf 'line %s\n' 8 9 10 11 12)" ]] && ok "E2 no cause line -> the last 5 lines in order" \
    || no "E2" "$(tr '\n' '|' <<<"$r")"

many="$(printf 'ERROR: %s\n' 1 2 3 4 5 6 7 8)"
r="$(excerpt "$many")"
[[ "$r" == "$(printf 'ERROR: %s\n' 1 2 3 4 5)" ]] && ok "E3 8 cause lines -> the first 5" \
    || no "E3" "$(tr '\n' '|' <<<"$r")"

r="$(excerpt $'a\nb\nc')"
[[ "$r" == $'a\nb\nc' ]] && ok "E4 3 plain lines -> 3 lines once" || no "E4" "$(tr '\n' '|' <<<"$r")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
