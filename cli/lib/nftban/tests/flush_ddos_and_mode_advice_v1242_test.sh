#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: flush ddos, the mode advice and the release notes say the truth
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="flush_ddos_and_mode_advice_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="BUG-FLUSH-DDOS-TARGETS-NONEXISTENT-DDOS-BLOCKED-SET, BUG-DDOS-MODE-SET-ADVISES-RESTARTING-WRONG-UNIT, RELEASE-NOTES-EXTRACT. Runs the real _flush_ddos with an nft stub that has no ddos_blocked set: it must say where the DDoS bans are and return 1 (0 with dry run). The mode advice must name an installed unit. The awk program of the release workflow must return the text of one version only. On v1.241.1 F1, F2, M1 and R1 fail."
# meta:input="cli/cmd_flush.sh, helpers/nftban_mode.sh, .github/workflows/release.yml, install/systemd (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,grep,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/helpers/nftban_mode.sh"
# meta:inventory.binaries="bash,awk,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="flush_ddos_and_mode_advice_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="cross-cutting"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; REPO="$(cd "$LIB/../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ -- $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

awk '/^_flush_ddos\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$LIB/cli/cmd_flush.sh" > "$W/f.sh"
run() { bash -c 'NFTBAN_TABLE_IPV4="ip nftban"; NFTBAN_TABLE_IPV6="ip6 nftban"; timeout() { shift; "$@"; }; nft() { return 1; }; source "$1"; shift; _flush_ddos "$@"' _ "$W/f.sh" "$@" 2>&1; }
out=$(run true false); rc=$?
[[ $rc -eq 1 && "$out" == *"nftban unban"* && "$out" == *"nftban flush blacklist manual"* ]] && ok "F1 flush ddos says where the bans are, exit 1" || no "F1" "rc=$rc $out"
[[ "$out" != *"may not be active"* ]] && ok "F2 a missing list is not called missing protection" || no "F2" "$out"
out=$(run true true); rc=$?
[[ $rc -eq 0 ]] && ok "F3 dry run ends with 0" || no "F3" "rc=$rc"

unit=$(grep -oE 'systemctl restart [a-z-]+' "$LIB/helpers/nftban_mode.sh" | awk 'NR==1{print $3}')
[[ -n "$unit" && -f "$REPO/install/systemd/$unit.service" ]] && ok "M1 the mode advice names an installed unit ($unit)" || no "M1" "unit '$unit'"

printf '# Log\n\n## [v9.9.2] - x\n\nnew text\n\n## [v9.9.1] - y\n\nold text\n' > "$W/c.md"
prog=$(grep -oE "'index\\(.*p'" "$REPO/.github/workflows/release.yml" | tr -d "'")
out=$([[ -n "$prog" ]] && awk -v h="## [v9.9.2]" "$prog" "$W/c.md")
[[ "$out" == *"new text"* && "$out" != *"old text"* ]] && ok "R1 release notes hold the text of one version" || no "R1" "'$out'"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
