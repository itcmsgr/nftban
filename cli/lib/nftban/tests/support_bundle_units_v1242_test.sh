#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 v1
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="support_bundle_units_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. v1.242. The support bundle asks the journal only for units that NFTBan ships: every unit name in a journalctl call of cmd_support.sh has a unit file in install/systemd, and the bundle contains the service itself and the feeds job. Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="support_bundle_units_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="support"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"
S="$L/cli/cmd_support.sh"
names="$(grep -E '^[^#]*journalctl .*-u ' "$S" | grep -oE -- '-u [^ ]+' | cut -c4- | tr -d "'" | sort -u)"
[[ -n "$names" ]] && ok "unit names found" || no "no unit name found in $S"
while IFS= read -r u; do
    if [[ "$u" == *'*' ]]; then has "pattern $u" "nftband.service" "${u%'*'}"
    elif [[ -f "$R/install/systemd/$u.service" ]]; then ok "$u is shipped"
    else no "$u is not shipped: the journal has nothing for it"; fi
done <<< "$names"
b="$(fn "$S" _collect_logs | grep 'journalctl .*-u')"
has "the bundle contains the service" "$b" "-u nftband "
has "the bundle contains the feeds job" "$b" "-u nftban-core-feeds "
echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
