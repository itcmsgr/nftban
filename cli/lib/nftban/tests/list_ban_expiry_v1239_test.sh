#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban list: when does each ban end (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="list_ban_expiry_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="Hermetic test for cmd_list.sh ban expiry: a timed element of blacklist_manual_ipv4 shows its end time and time left (kernel timeout/expires from nft -j), a permanent one shows never, a feed/geoban interval entry shows '-'; --json carries permanent, expires_at (UTC ISO, null for permanent), expires_in_seconds and timeout_seconds. nft is a PATH stub that returns the nftables 1.0.9 JSON shape (and the text form). In-memory test, reserved documentation IPs, no traffic or firewall change."
#
# meta:inventory.files="list_ban_expiry_v1239_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="list_ban_expiry_v1239_test"
# meta:ta.owner="cli"
# meta:ta.module="list"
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
NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"; export NFTBAN_LIB_DIR
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
command -v jq >/dev/null 2>&1 || fail "jq is required"

# nft stub on PATH (the code runs it through `timeout`): the manual set holds a timed element
# (1h, 50m left) and a permanent one, in the shape nftables 1.0.9 prints for `nft -j list set`;
# the interval set holds one range. Any other set: not found.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/nft" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "-j list set ip nftban blacklist_manual_ipv4")
        echo '{"nftables": [{"metainfo": {"version": "1.0.9", "release_name": "Old Doc Yak #3", "json_schema_version": 1}}, {"set": {"family": "ip", "name": "blacklist_manual_ipv4", "table": "nftban", "type": "ipv4_addr", "handle": 1, "flags": ["timeout"], "elem": [{"elem": {"val": "192.0.2.10", "timeout": 3600, "expires": 3000}}, "192.0.2.11"]}}]}' ;;
    "list set ip nftban blacklist_manual_ipv4")
        echo "elements = { 192.0.2.10 timeout 1h expires 50m, 192.0.2.11 }" ;;
    "list set ip nftban blacklist_ipv4")
        echo "elements = { 198.51.100.0/24 }" ;;
    *) exit 1 ;;
esac
exit 0
STUB
chmod 755 "$tmp/bin/nft"; PATH="$tmp/bin:$PATH"; export PATH

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_list.sh"
set +e +u; trap - ERR

now=$(date +%s)

# --- text view -------------------------------------------------------------------------
out=$(nftban_cmd_list banned 2>&1)
grep -qF "Expires" <<< "$out" || fail "no Expires column: $out"
grep -qE "192\.0\.2\.10 .* [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} .*\(in (50m|49m[0-9]+s)\)" <<< "$out" \
    || fail "timed: end time + time left not shown: $out"
grep -qE "192\.0\.2\.11 .* never$" <<< "$out" || fail "permanent: 'never' not shown: $out"
grep -qE "198\.51\.100\.0/24 .* -$" <<< "$out" || fail "interval entry: '-' not shown: $out"
pass "text: timed shows end time + time left, permanent never, range '-'"

# --- --json ---------------------------------------------------------------------------------
js=$(nftban_cmd_list banned --json 2>/dev/null)
jq -e --argjson now "$now" '
    (.ips[] | select(.ip == "192.0.2.10")) as $t
    | (.ips[] | select(.ip == "192.0.2.11")) as $p
    | (.ips[] | select(.ip == "198.51.100.0/24")) as $r
    | $t.permanent == false and $t.timeout_seconds == 3600 and $t.expires_in_seconds == 3000
      and (($t.expires_at | fromdate) - ($now + 3000) | fabs) <= 5
      and $p.permanent == true and $p.expires_at == null and $p.expires_in_seconds == null
      and $r.permanent == null and $r.expires_at == null' <<< "$js" >/dev/null \
    || fail "--json: $js"
pass "--json: timed expires_at/expires_in_seconds/timeout_seconds, permanent true + expires_at null"
echo "ALL PASS"
