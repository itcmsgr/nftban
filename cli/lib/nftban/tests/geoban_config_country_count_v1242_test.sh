#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - geoban config counts the countries
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="geoban_config_country_count_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-GEOBAN-CONFIG-COUNTRY-COUNT-ALWAYS-ZERO. Country files as the writer makes them (50-ban-CC.conf, 40-whitelist-CC.conf, no MODE= line). 'geoban config' must give the same counts as 'geoban stats', in text and in --json, and 0 only for an empty directory. Reserved documentation networks; no firewall change."
#
# meta:inventory.files="cli/lib/nftban/cli/cmd_geoban.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="geoban_config_country_count_v1242_test"
# meta:ta.owner="geoban"
# meta:ta.module="geoban"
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
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
mkdir -p "$SB/etc/geoban.d" "$SB/cache" "$SB/log" "$SB/run"
cli(){ NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB" NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_LOG_DIR="$SB/log" NFTBAN_RUN_DIR="$SB/run" \
    bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_geoban.sh" >/dev/null 2>&1 || exit 97; set +e; "$@"' _ "$@" 2>/dev/null; }
counts(){ local t j s
    t=$(cli nftban_geoban_config); j=$(cli nftban_geoban_config --json); s=$(cli nftban_geoban_stats --json)
    eq "$(awk '/^  Banned:/ {print $2}' <<<"$t")/$(awk '/^  Exceptions:/ {print $2}' <<<"$t")" "$1" "$2: text"
    eq "$(jq -r '[.. | objects | select(has("banned") and has("whitelisted"))][0] | "\(.banned)/\(.whitelisted)"' <<<"$j" 2>/dev/null)" "$1" "$2: --json"
    eq "$(jq -r '[.. | objects | select(has("banned_countries"))][0] | "\(.banned_countries)/\(.whitelisted_countries)"' <<<"$s" 2>/dev/null)" "$1" "$2: stats agree"; }
counts 0/0 "no country"
for c in ZZ ZY ZX; do printf '# Country: %s\n# Action: ban\n192.0.2.0/24\n' "$c" > "$SB/etc/geoban.d/50-ban-$c.conf"; done
printf '# Country: ZW\n198.51.100.0/24\n' > "$SB/etc/geoban.d/40-whitelist-ZW.conf"
echo "# notes" > "$SB/etc/geoban.d/README.conf"
counts 3/1 "three banned countries and one exception"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
