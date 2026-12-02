#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban search: when was the address banned, when does the ban end (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="search_ban_window_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="Hermetic test for cmd_search.sh ban window: a timed ban shows Banned (time + source) and Expires (time + time left) taken from the kernel element (nft -j timeout/expires), a permanent ban shows its bans.log time and Expires never; --json carries banned_at, expires_at (null for permanent), permanent and source. nft is a PATH stub that returns the nftables 1.0.9 JSON shape; bans.log is a temp file. In-memory test, reserved documentation IPs, no traffic or firewall change."
#
# meta:inventory.files="search_ban_window_v1239_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="search_ban_window_v1239_test"
# meta:ta.owner="cli"
# meta:ta.module="search"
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
NFTBAN_CONFIG_DIR="$tmp/etc"; export NFTBAN_CONFIG_DIR; mkdir -p "$NFTBAN_CONFIG_DIR"
NFTBAN_LOG_DIR="$tmp/log"; export NFTBAN_LOG_DIR; mkdir -p "$NFTBAN_LOG_DIR"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
command -v jq >/dev/null 2>&1 || fail "jq is required"

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_search.sh"
set +e +u; trap - ERR

# nft stub on PATH (the code runs it through `timeout`): the manual set holds a timed element
# (1h, 50m left) and a permanent one, in the shape nftables 1.0.9 prints for `nft -j list set`.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/nft" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "-j list set ip nftban blacklist_manual_ipv4")
        echo '{"nftables": [{"metainfo": {"version": "1.0.9", "release_name": "Old Doc Yak #3", "json_schema_version": 1}}, {"set": {"family": "ip", "name": "blacklist_manual_ipv4", "table": "nftban", "type": "ipv4_addr", "handle": 1, "flags": ["timeout"], "elem": [{"elem": {"val": "192.0.2.10", "timeout": 3600, "expires": 3000}}, "192.0.2.11"]}}]}' ;;
    "list set ip nftban blacklist_manual_ipv4")
        echo "elements = { 192.0.2.10 timeout 1h expires 50m, 192.0.2.11 }" ;;
esac
exit 0
STUB
chmod 755 "$tmp/bin/nft"; PATH="$tmp/bin:$PATH"; export PATH

# bans.log (DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS, local time):
# the timed ban was logged when the element was added (10 minutes ago); the permanent one
# two days ago.
now=$(date +%s)
t_ban=$((now - 600)); p_ban=$((now - 172800))
{
    echo "$(date -d "@$p_ban" '+%Y-%m-%d|%H:%M:%S')|manual|192.0.2.11|UNK|BANNED|operator|id1|0|manual"
    echo "$(date -d "@$t_ban" '+%Y-%m-%d|%H:%M:%S')|login|192.0.2.10|UNK|BANNED|ssh failures|id2|3600|temp"
} > "$NFTBAN_LOG_DIR/bans.log"

# --- text view -------------------------------------------------------------------------
out=$(_display_results "192.0.2.10" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
want_b="Banned:  $(date -d "@$t_ban" '+%Y-%m-%d %H:%M')"
grep -qF "$want_b" <<< "$out" || fail "timed: ban time not shown (want '$want_b'): $out"
grep -qF "(source: login)" <<< "$out" || fail "timed: source not shown: $out"
grep -qE "Expires: [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} .*\(in (50m|49m[0-9]+s)\)" <<< "$out" || fail "timed: expiry not shown: $out"
pass "timed ban: Banned (time + source) and Expires (time + time left) shown"

out=$(_display_results "192.0.2.11" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Banned:  $(date -d "@$p_ban" '+%Y-%m-%d %H:%M')" <<< "$out" || fail "permanent: ban time not shown: $out"
grep -qF "(source: manual)" <<< "$out" || fail "permanent: source not shown: $out"
grep -qF "Expires: never (permanent)" <<< "$out" || fail "permanent: 'never' not shown: $out"
pass "permanent ban: Banned (time + source) and Expires never shown"

# --- --json ---------------------------------------------------------------------------------
# Only the set lookup, feeds and GeoIP are replaced (they need the live firewall / database).
_search_nftables() { printf 'FOUND\nnftban:blacklist:manual\n'; }
_search_feeds() { return 1; }
_search_feeds_cidr() { return 1; }
_geoip_lookup() { return 1; }

js=$(nftban_cmd_search 192.0.2.10 --json 2>/dev/null)
jq -e --arg b "$(date -u -d "@$t_ban" '+%Y-%m-%dT%H:%M')" '
    .data.permanent == false and .data.source == "login" and .data.timeout_seconds == 3600
    and (.data.banned_at | startswith($b)) and (.data.expires_at | type) == "string"
    and .data.expires_in_seconds > 2900 and .data.expires_in_seconds <= 3000' <<< "$js" >/dev/null \
    || fail "timed --json: $js"
pass "timed ban --json: banned_at, expires_at, expires_in_seconds, source"

js=$(nftban_cmd_search 192.0.2.11 --json 2>/dev/null)
jq -e --arg b "$(date -u -d "@$p_ban" '+%Y-%m-%dT%H:%M')" '
    .data.permanent == true and .data.expires_at == null and .data.source == "manual"
    and (.data.banned_at | startswith($b))' <<< "$js" >/dev/null \
    || fail "permanent --json: $js"
pass "permanent ban --json: expires_at null, permanent true"
echo "ALL PASS"
