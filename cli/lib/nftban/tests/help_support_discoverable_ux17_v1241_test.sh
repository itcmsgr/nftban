#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - help: `nftban support` is on the first help page (UX-17)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="help_support_discoverable_ux17_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 UX-17 (first-day audit: the first 'nftban help' page did not list support; it was only under 'help --all'). Sources the real nftban_help.sh in a strict shell and checks that the essential page (_nftban_help_essential) and the minimal fallback list support, that its marker on the essential page equals the one 'help --all' derives from commands.registry.yml (risk core, mutates conditional: the default writes an archive), that support is still a registry command, and that the line's wording is backed by the command's own help (cmd_support.sh documents --quick as terminal output with no file). Hermetic: text and function calls only; no host, no nft, no IPC."
#
# meta:input="cli/lib/nftban/nftban_help.sh, commands.registry.yml, cli/lib/nftban/cli/cmd_support.sh (read as text)"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,awk,grep"
# meta:inventory.files="cli/lib/nftban/nftban_help.sh,commands.registry.yml,cli/lib/nftban/cli/cmd_support.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="help_support_discoverable_ux17_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="help"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT="$(cd "$LIB/../../.." && pwd)"
HELP="$LIB/nftban_help.sh"; REG="$ROOT/commands.registry.yml"; SUP="$LIB/cli/cmd_support.sh"
for f in "$HELP" "$REG" "$SUP"; do [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

page() {
    env -i PATH="/usr/bin:/bin" bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        source "$1"; "$2"' _ "$HELP" "$1" 2>&1
}

ess=$(page _nftban_help_essential)
line=$(grep -m1 -E '^ +(⚡ )?support +' <<<"$ess" || true)
[[ -n "$line" ]] && ok "E1 the first help page lists support: '${line}'" || bad "E1 support missing from the first help page"
# Marked: the default writes a support archive, so the registry says mutates: conditional.
[[ "$line" =~ ^\ \ ⚡\ support\ +[A-Z] ]] && ok "E2 support has the marker that 'help --all' derives from the registry" || bad "E2 marker/format: '$line'"
sys=$(awk '/^SYSTEM:/{f=1;next} f && /^$/{exit} f' <<<"$ess")
grep -qE '^ +(⚡ )?support ' <<<"$sys" && ok "E3 support is in the SYSTEM block" || bad "E3 not under SYSTEM: $sys"

# Registry: support exists with risk core and mutates conditional (generate-help.sh _marker_for -> ⚡).
reg=$(awk '/^support:/{f=1;next} f && /^[^ #]/{exit} f' "$REG")
if grep -qE '^  risk: core$' <<<"$reg" && grep -qE '^  mutates: conditional$' <<<"$reg"; then
    ok "R1 registry: support risk core, mutates conditional (same marker in both views)"
else bad "R1 registry entry changed: $reg"; fi

# The wording is backed by the command's own help.
grep -qE -- '--quick +Quick diagnostics to terminal \(no file\)' "$SUP" \
    && ok "S1 cmd_support.sh documents --quick as terminal output with no file" || bad "S1 support --quick wording not found in cmd_support.sh"

min=$(page _nftban_help_minimal)
grep -qE '^ +support +' <<<"$min" && ok "M1 the minimal fallback page lists support" || bad "M1 support missing from the minimal page"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
