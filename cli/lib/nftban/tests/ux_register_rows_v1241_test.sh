#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - small UX register rows (510, 1248, 1219, 1226)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ux_register_rows_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 small UX register rows. T: every timer `nftban timers` lists is a shipped unit in install/systemd (row 510: the retired nftban-suricata-update.timer always read NOT INSTALLED and was counted as missing). R: the system-IP blacklist cleanup reports an address as removed only when it was in a blacklist file (row 1248(b): 'Removed N IP(s)' counted the addresses checked). Each row is checked against the source tree P: health fix step [8/9] takes the panel from nftban_detect_panel; `nftban panel detect` is not a verb and printed the banner plus an error as the panel name (row 1248(d)). B: `nftban logs status` and the text `nftban benchmark` print the common banner, --json does not (rows 1219, 1226). Each row is checked against the source tree (R and B run the real functions over documentation-range fixtures in a temp dir); in-memory test, no traffic, no firewall change."
#
# meta:input="the repository source tree"
# meta:output="ok/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,grep,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_timers.sh,cli/lib/nftban/core/nftban_system_ip.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/cli/cmd_logs.sh,cli/lib/nftban/cli/cmd_benchmark.sh"
# meta:inventory.binaries="bash,grep,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ux_register_rows_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_timers.sh" && -d "$REPO/install/systemd" ]] || { echo "NOT_EXECUTED: subject missing: $REPO" >&2; exit 2; }
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }

echo "=== T row 510: nftban timers lists shipped units only ==="
mapfile -t TL < <(sed -n '/^readonly NFTBAN_TIMERS=(/,/^)/p' "$LIB/cli/cmd_timers.sh" | grep -o '"nftban-[^"]*\.timer"' | tr -d '"')
(( ${#TL[@]} >= 10 )) && ok "T0 timer list read (${#TL[@]} entries)" || no "T0 timer list not found" "${#TL[@]}"
miss=""
for t in "${TL[@]}"; do [[ -f "$REPO/install/systemd/$t" ]] || miss+="$t "; done
[[ -z "$miss" ]] && ok "T1 every listed timer is shipped in install/systemd" || no "T1 listed but not shipped" "$miss"
printf '%s\n' "${TL[@]}" | grep -qx 'nftban-suricata-update.timer' && no "T2 the retired Suricata update timer is listed" || ok "T2 the retired Suricata update timer is not listed"

echo "=== R row 1248(b): the blacklist cleanup counts removals, not checks ==="
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bl"
sed -n '/^nftban_remove_from_blacklists() {/,/^}/p' "$LIB/core/nftban_system_ip.sh" | sed "s#/etc/nftban/blacklist.d#$W/bl#" > "$W/f.sh"
grep -q '^nftban_remove_from_blacklists' "$W/f.sh" || no "R0 function not found"
printf '203.0.113.5\n198.51.100.7 # comment\n' > "$W/bl/50-test.conf"
rr(){ bash -c 'source "$3/lib/nft_writers.sh"; source "$1"; nftban_remove_from_blacklists "$2" >/dev/null' _ "$W/f.sh" "$1" "$LIB"; echo $?; }
[[ "$(rr 192.0.2.44)" != 0 ]] && ok "R1 an address in no blacklist file is not counted as removed (rc != 0)" || no "R1 absent address reported as removed (rc 0)"
[[ "$(rr 198.51.100.7)" == 0 ]] && ok "R2 an address in a blacklist file is removed and reported (rc 0)" || no "R2 present address not reported as removed"
grep -q '198.51.100.7' "$W/bl/50-test.conf" && no "R3 the address is still in the file" || ok "R3 the address left the file; 203.0.113.5 kept: $(grep -c 203.0.113.5 "$W/bl/50-test.conf")"

printf '%s\n' '192.0.2.10/24 # lab' '192.0.2.10' '192.0.2.10/32 # x' '192.0.2.100' '192.0.2110' '2001:db8::5/64' '2001:db8::5/128' '2001:db8::5 # y' > "$W/bl/50-test.conf"
rr 192.0.2.10 >/dev/null; rr 2001:db8::5 >/dev/null
[[ "$(tr '\n' '|' < "$W/bl/50-test.conf")" == '192.0.2.10/24 # lab|192.0.2.100|192.0.2110|2001:db8::5/64|' ]] && ok "R4 only the address itself is removed; a network that starts with it stays" || no "R4 wrong lines removed" "$(cat "$W/bl/50-test.conf")"
[[ "$(rr 192.0.2.10)" != 0 ]] && ok "R5 with only the network left nothing is counted as removed" || no "R5 a network was counted as the address"

echo "=== P row 1248(d): health fix reads the panel from the detector, not a missing verb ==="
HC="$LIB/cli/cmd_health_core.sh"
grep -qE '^[^#]*nftban panel detect' "$HC" && no "P1 health fix still runs \`nftban panel detect\` (not a verb)" || ok "P1 health fix does not run \`nftban panel detect\`"
grep -qE '^[^#]*nftban panel "\$detected_panel" enable' "$HC" && no "P2 health fix still enables a panel from that text" || ok "P2 health fix does not pass detector text to \`nftban panel ... enable\`"
grep -q 'detected_panel="$(nftban_detect_panel' "$HC" && ok "P3 step [8/9] uses nftban_detect_panel (the step 1 detector)" || no "P3 step [8/9] detector"
grep -qE '^\s+detect\)' "$LIB/cli/cmd_panel.sh" && no "P4 cmd_panel.sh gained a detect verb: re-check P1" || ok "P4 cmd_panel.sh has no detect verb (P1 premise holds)"

echo "=== B rows 1219/1226: logs status and benchmark print the common banner (text only) ==="
bn(){ # bn <cmd file> <function> <args...>: banner lines printed by the REAL function, with a stub banner
    local f="$1"; shift
    NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$W/log" bash -c '
        f="$1"; shift; source "$f" >/dev/null 2>&1; nftban_banner(){ echo "@@BANNER@@"; }
        nft(){ return 1; }; nft_ipc_status(){ return 1; }
        "$@" 2>/dev/null' _ "$f" "$@" | grep -c "@@BANNER@@"
}
mkdir -p "$W/log"; : > "$W/log/bans.log"
[[ "$(bn "$LIB/cli/cmd_logs.sh" _nftban_logs_status)" == 1 ]] && ok "B1 nftban logs status prints the banner once" || no "B1 logs status banner"
[[ "$(bn "$LIB/cli/cmd_benchmark.sh" nftban_cmd_benchmark sets)" == 1 ]] && ok "B2 nftban benchmark (text) prints the banner once" || no "B2 benchmark banner"
[[ "$(bn "$LIB/cli/cmd_benchmark.sh" nftban_cmd_benchmark sets --json)" == 0 ]] && ok "B3 nftban benchmark --json prints no banner" || no "B3 benchmark --json banner"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
