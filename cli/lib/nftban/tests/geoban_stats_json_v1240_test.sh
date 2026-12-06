#!/usr/bin/env bash
# =============================================================================
# NFTBan - GeoBan stats counts the real country files; list/status honour --json (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="geoban_stats_json_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-GEOBAN-STATS-ALWAYS-ZERO: nftban_geoban_stats classified geoban.d files by a ^MODE= line no writer produces, so banned/exceptions/ranges were always 0; it now reads the writer's file names (50-ban-<CC>.conf, 40-whitelist-<CC>.conf) and counts the IPv4 data lines of the ban files. BUG-GEOBAN-GEOIP-STATUS-IGNORE-JSON-FLAG: geoban/geoip list printed text for --json (nftban_geoip_cmd_list dropped the arguments), and geoip status did not pass --json to nftban-core. BUG-GEOBAN-COUNTRY-DATA-IPV4-ONLY (truth part): list states IPv4-only coverage (text and JSON). Uses the real cmd_geoban.sh / cmd_geoip.sh / nftban_geoban.sh with a temp NFTBAN_CONFIG_DIR, country files written by the test from reserved documentation ranges, and an nftban-core stub that records its arguments. No network, no firewall change."
#
# meta:inventory.files="geoban_stats_json_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_CACHE_DIR,NFTBAN_LOG_DIR,NFTBAN_CORE_BIN"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="geoban_stats_json_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="geoban"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$TEST_DIR/.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/etc/geoban.d" "$W/data" "$W/cache" "$W/log" "$W/run"
cat > "$W/bin/nftban-core" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$W/core_args"
if [[ "$*" == "geoip status --json" ]]; then echo '{"ok":true,"found":true}'; else echo "text status"; fi
EOF
chmod 755 "$W/bin/nftban-core"
export W PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
       NFTBAN_CACHE_DIR="$W/cache" NFTBAN_LOG_DIR="$W/log" NFTBAN_RUN_DIR="$W/run" GEOBAN_ENABLED=true \
       NFTBAN_CORE_BIN="$W/bin/nftban-core"

# Country files in the shape nftban_geoban_fetch_bash writes (header comments + IPv4 CIDRs).
hdr(){ printf '# NFTBan GeoBan - Country: %s\n# Action: %s\n# Source: IPDENY (bash fallback mode)\n# IP Ranges: %s\n#\n# Coverage: IPv4 only (IPv6 not downloaded)\n' "$1" "$2" "$3"; }
{ hdr ZZ ban 3; printf '192.0.2.0/24\n198.51.100.0/25\n203.0.113.0/26\n'; } > "$W/etc/geoban.d/50-ban-ZZ.conf"
{ hdr ZY ban 2; printf '192.0.2.128/25\n203.0.113.128/25\n'; } > "$W/etc/geoban.d/50-ban-ZY.conf"
{ hdr ZX whitelist 1; printf '198.51.100.128/25\n'; } > "$W/etc/geoban.d/40-whitelist-ZX.conf"

cli(){ bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_geoban.sh" >/dev/null 2>&1 || exit 97
                source "$NFTBAN_LIB_DIR/cli/cmd_geoip.sh" >/dev/null 2>&1 || exit 98
                set +e
                "$@"' _ "$@" 2>/dev/null; }

echo "=== stats (BUG-GEOBAN-STATS-ALWAYS-ZERO) ==="
out=$(cli nftban_geoban_stats --json) || true
js=$(jq -c '.data.geoban // .geoban' <<<"$out" 2>/dev/null) || js=""
[[ "$(jq -r '.banned_countries' <<<"$js" 2>/dev/null)" == "2" ]] && ok "2 banned countries" || no "banned count" "$out"
[[ "$(jq -r '.whitelisted_countries' <<<"$js" 2>/dev/null)" == "1" ]] && ok "1 exception" || no "exception count" "$js"
[[ "$(jq -r '.total_blocked_ips' <<<"$js" 2>/dev/null)" == "5" ]] && ok "5 ranges counted from the ban files" || no "range count" "$js"
[[ "$(jq -c '.countries_banned | sort' <<<"$js" 2>/dev/null)" == '["ZY","ZZ"]' ]] && ok "country codes, not file names" || no "codes" "$js"
out=$(cli nftban_geoban_stats) || true
[[ "$out" == *"Banned Countries:   2"* && "$out" == *"Blocked ranges:     5"* ]] && ok "text stats agree" || no "text stats" "$out"

echo "=== geoban/geoip list --json (BUG-GEOBAN-GEOIP-STATUS-IGNORE-JSON-FLAG) ==="
out=$(cli nftban_cmd_geoip list --json) || true
jq -e . >/dev/null 2>&1 <<<"$out" && ok "geoip list --json is JSON" || no "list --json is not JSON" "$(printf '%s' "$out" | sed -n '1,3p')"
[[ "$(jq -r '.summary.banned, .summary.exceptions' <<<"$out" 2>/dev/null | tr '\n' ' ')" == "2 1 " ]] && ok "summary 2 banned / 1 exception" || no "list summary" "$out"
[[ "$(jq -r '[.banned[] | select(.country == "ZZ")][0].ipv4_ranges' <<<"$out" 2>/dev/null)" == "3" ]] && ok "ZZ: 3 IPv4 ranges" || no "ZZ ranges" "$out"
[[ "$(jq -r '.coverage' <<<"$out" 2>/dev/null)" == "ipv4" ]] && ok "coverage ipv4 in JSON" || no "coverage field" "$out"
out=$(cli nftban_cmd_geoban list --json) || true
jq -e '.summary.banned == 2' >/dev/null 2>&1 <<<"$out" && ok "geoban list --json is JSON (same data)" || no "geoban list --json" "$(printf '%s' "$out" | sed -n '1,3p')"

echo "=== list text states IPv4-only coverage (BUG-GEOBAN-COUNTRY-DATA-IPV4-ONLY) ==="
out=$(cli nftban_cmd_geoip list) || true
[[ "$out" == *"Coverage: IPv4 only"* ]] && ok "text list names the IPv4-only coverage" || no "coverage line" "$out"

echo "=== geoip/geoban status --json reaches nftban-core ==="
: > "$W/core_args"
out=$(cli nftban_cmd_geoip status --json) || true
[[ "$(cat "$W/core_args")" == "geoip status --json" ]] && ok "geoip status passes --json" || no "core args" "$(cat "$W/core_args")"
jq -e '.ok' >/dev/null 2>&1 <<<"$out" && ok "geoip status --json output is the core JSON" || no "status output" "$out"
: > "$W/core_args"
cli nftban_cmd_geoban status --json >/dev/null || true
[[ "$(cat "$W/core_args")" == "geoip status --json" ]] && ok "geoban status passes --json" || no "geoban status core args" "$(cat "$W/core_args")"
: > "$W/core_args"
cli nftban_cmd_geoip status >/dev/null || true
[[ "$(cat "$W/core_args")" == "geoip status" ]] && ok "text status unchanged (no --json added)" || no "text status args" "$(cat "$W/core_args")"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
