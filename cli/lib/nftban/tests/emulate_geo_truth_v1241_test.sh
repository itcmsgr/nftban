#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 P2: emulate GEO says what the lookup established
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="emulate-geo-truth-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="emulate_geo_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="emulate"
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
# meta:description="BUG-EMULATE-GEO-ALWAYS-UNKNOWN-LOOKUP-NOT-LOADED-AND-FIELD-NAMES (v1.241 P2). Up to v1.240 `nftban emulate` always printed 'Country unknown (unknown)': nftban_geoip_lookup_fast was never loaded on that path, the fallback looked for nftban-core on PATH, the fields read (.country/.city) are not the ones nftban-core returns (country_code/country_name), and geo_banned looked for a lower-case 50-ban-<cc>.conf while the writer creates upper case. Runs the REAL GeoIP block of nftban_emulate_packet (extracted between its markers) against a stub nftban-core (NFTBAN_CORE_BIN) and the REAL nftban_emulate_format_text. Asserts: a database hit gives the ISO code + name and geo_banned from 50-ban-<CC>.conf; a database 'Unknown' answer gives 'none' (not in database), never UNKNOWN; a missing binary or garbage answer gives UNKNOWN with the reason. Run against the v1.240 tree the hit arm FAILS (negative control). Reserved documentation addresses; no network, no nft."
# meta:inventory.files="cli/lib/nftban/core/nftban_emulate.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EMU="$LIB_DIR/core/nftban_emulate.sh"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

# The GeoIP block of nftban_emulate_packet, wrapped as a function that prints the result.
{
    echo 'geo_block() { local ip="$1"'
    awk '/# v1.39.0: GeoIP \+ geoban context lookup/{f=1} /# Build JSON output/{f=0} f' "$EMU"
    echo 'printf "%s|%s|%s|%s\n" "$geo_country" "${geo_country_name:-}" "${geo_lookup:-}" "$geo_banned"; }'
} > "$W/geo.sh"
awk '/^nftban_emulate_format_text\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$EMU" > "$W/fmt.sh"

mkdir -p "$W/etc/geoban.d"; : > "$W/etc/geoban.d/50-ban-ZZ.conf"
stub() {  # stub <json answer or empty for exit 1>
    printf '#!/usr/bin/env bash\n[[ "$1 $2" == "geoip lookup" ]] || exit 2\n%s\n' "$1" > "$W/core"; chmod +x "$W/core"
}
geo() { NFTBAN_CORE_BIN="$W/core" NFTBAN_CONFIG_DIR="$W/etc" bash -c 'source "$1"; geo_block "$2"' _ "$W/geo.sh" "$1" 2>&1; }

echo "[1] database hit: ISO code + name, geoban from 50-ban-<CC>.conf"
stub "echo '{\"ip\":\"\$3\",\"country_code\":\"ZZ\",\"country_name\":\"Testland\",\"database\":\"x.mmdb\"}'"
out=$(geo 198.51.100.7)
[[ "$out" == "ZZ|Testland|ok|true" ]] && ok "hit -> ZZ (Testland), lookup ok, geo-banned (upper-case file)" || bad "hit gave '$out'"
stub "echo '{\"ip\":\"\$3\",\"country_code\":\"QQ\",\"country_name\":\"Otherland\"}'"
out=$(geo 198.51.100.8)
[[ "$out" == "QQ|Otherland|ok|false" ]] && ok "hit without a ban file -> not geo-banned" || bad "no-ban hit gave '$out'"

echo "[2] database says Unknown -> none, not UNKNOWN"
stub "echo '{\"ip\":\"\$3\",\"country_code\":\"Unknown\",\"country_name\":\"Unknown\"}'"
out=$(geo 192.0.2.1)
[[ "$out" == "none||not_in_database|false" ]] && ok "reserved address -> none / not_in_database" || bad "not-in-db gave '$out'"

echo "[3] lookup could not run -> UNKNOWN"
rm -f -- "$W/core"
out=$(geo 192.0.2.1)
[[ "$out" == "unknown||unavailable|false" ]] && ok "missing binary -> unknown / unavailable" || bad "missing binary gave '$out'"
stub "echo 'not json'"
out=$(geo 192.0.2.1)
[[ "$out" == "unknown||unavailable|false" ]] && ok "garbage answer -> unknown / unavailable" || bad "garbage gave '$out'"
stub "exit 1"
out=$(geo 192.0.2.1)
[[ "$out" == "unknown||unavailable|false" ]] && ok "failing binary -> unknown / unavailable" || bad "failing binary gave '$out'"

echo "[4] text rendering (real formatter)"
fmt() {
    local js='{"query":{"ip":"192.0.2.1"},"result":{"decision":"allow","reason":{"module":"m","source":"s","list_type":"none","matching_cidr":null},"nftables":{"chain":"input","rule_handle":null},"explanation":"x","geo":'"$1"'}}'
    NFTBAN_COLOR_OUTPUT=false bash -c 'source "$1"; nftban_emulate_format_text "$2"' _ "$W/fmt.sh" "$js" 2>&1 | grep 'Country'
}
l=$(fmt '{"country":"ZZ","country_name":"Testland","city":"","lookup":"ok","geo_banned":true}')
[[ "$l" == *"ZZ (Testland)"* ]] && ok "text: 'ZZ (Testland)'" || bad "text hit: $l"
l=$(fmt '{"country":"none","country_name":"","city":"","lookup":"not_in_database","geo_banned":false}')
[[ "$l" == *"not in the GeoIP database"* && "$l" != *UNKNOWN* ]] && ok "text: not in database, no UNKNOWN" || bad "text not-in-db: $l"
l=$(fmt '{"country":"unknown","country_name":"","city":"","lookup":"unavailable","geo_banned":false}')
[[ "$l" == *"UNKNOWN (GeoIP lookup unavailable"* ]] && ok "text: UNKNOWN with reason" || bad "text unavailable: $l"
[[ "$l" != *"unknown (unknown)"* ]] && ok "the v1.240 'unknown (unknown)' text is gone" || bad "still 'unknown (unknown)'"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
