#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban search: a permanent ban escalated from temporary bans (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="search_escalated_permanent_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="srv4 CLI review 2026-12-06 F7: a permanent kernel element whose bans.log history has only timed bans (the daemon escalates repeat offenders to permanent without a ledger line) printed 'Banned: unknown (no matching ban record in bans.log)'. Drives the real _display_results and nftban_cmd_search --json against a PATH-stub nft (permanent element, nftables 1.0.9 JSON shape), a bans.log with 10 timed BANNED lines and a permanent_bans.json: no tracking record -> 'Permanent ban (escalated)' with the count, the last timed ban and its source, ban_note in --json; a v1.237+ tracking record (age_source ban-time-v1237) -> its time is the ban time; a pre-v1.237 record -> its date is shown as tracking date, not as the ban time. The kernel element alone decides 'permanent'. In-memory test, reserved documentation IPs, no traffic or firewall change."
#
# meta:inventory.files="search_escalated_permanent_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="search_escalated_permanent_v1240_test"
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
NFTBAN_DATA_DIR="$tmp/data"; export NFTBAN_DATA_DIR; mkdir -p "$NFTBAN_DATA_DIR/state"
NFTBAN_NO_BANNER=1; export NFTBAN_NO_BANNER
NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT=1; export NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
command -v jq >/dev/null 2>&1 || fail "jq is required"

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_search.sh"
set +e +u; trap - ERR

IP=192.0.2.50
mkdir -p "$tmp/bin"
cat > "$tmp/bin/nft" <<STUB
#!/usr/bin/env bash
case "\$*" in
    "-j list set ip nftban blacklist_manual_ipv4")
        echo '{"nftables": [{"metainfo": {"version": "1.0.9", "json_schema_version": 1}}, {"set": {"family": "ip", "name": "blacklist_manual_ipv4", "table": "nftban", "type": "ipv4_addr", "flags": ["timeout"], "elem": ["$IP"]}}]}' ;;
esac
exit 0
STUB
chmod 755 "$tmp/bin/nft"; PATH="$tmp/bin:$PATH"; export PATH

# 10 timed loginmon bans, 15 minutes apart, the last one 2 days ago; no permanent line.
now=$(date +%s); last=$((now - 172800))
: > "$NFTBAN_LOG_DIR/bans.log"
for i in 9 8 7 6 5 4 3 2 1 0; do
    t=$((last - i * 900))
    echo "$(date -d "@$t" '+%Y-%m-%d|%H:%M:%S')|login|$IP|UNK|BANNED|ssh_invalid_user|id$i|900|temp" >> "$NFTBAN_LOG_DIR/bans.log"
done
last_txt=$(date -d "@$last" '+%Y-%m-%d %H:%M:%S')

_search_nftables() { printf 'FOUND\nnftban:blacklist:manual\n'; }
_search_feeds() { return 1; }
_search_feeds_cidr() { return 1; }
_geoip_lookup() { return 1; }

# 1. no tracking record: escalation named from the ledger
out=$(_display_results "$IP" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Type: Permanent ban (escalated)" <<< "$out" || fail "escalated: type not shown: $out"
grep -qF "escalated to permanent after 10 temporary ban(s), last $last_txt (source: login)" <<< "$out" || fail "escalated: history not shown: $out"
grep -qF "no matching ban record in bans.log" <<< "$out" && fail "escalated: still 'Banned: unknown (no matching ban record...)'"
grep -qF "Expires: never (permanent)" <<< "$out" || fail "escalated: expiry: $out"
js=$(nftban_cmd_search "$IP" --json 2>/dev/null)
jq -e '.data.permanent == true and (.data.ban_note | startswith("escalated to permanent after 10"))' <<< "$js" >/dev/null || fail "escalated --json: $js"
pass "escalated permanent ban: type, count, last timed ban and source shown (text and --json ban_note)"

# 2. v1.237+ tracking record: its time is the ban time
p_at=$((last + 60))
jq -n --arg ip "$IP" --arg at "$(date -u -d "@$p_at" '+%Y-%m-%dT%H:%M:%SZ')" \
    '{updated_at: $at, bans: {($ip): {ip: $ip, added_at: $at, source: "login", protected: false, age_source: "ban-time-v1237"}}}' \
    > "$NFTBAN_DATA_DIR/state/permanent_bans.json"
out=$(_display_results "$IP" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Banned:  $(date -d "@$p_at" '+%Y-%m-%d %H:%M:%S')" <<< "$out" || fail "tracked: ban time not from permanent_bans.json: $out"
pass "v1.237+ tracking record: its added_at is shown as the ban time"

# 3. pre-v1.237 tracking record: shown as tracking date, not as ban time
jq -n --arg ip "$IP" --arg at "$(date -u -d "@$p_at" '+%Y-%m-%dT%H:%M:%SZ')" \
    '{updated_at: $at, bans: {($ip): {ip: $ip, added_at: $at, source: "login", protected: false}}}' \
    > "$NFTBAN_DATA_DIR/state/permanent_bans.json"
out=$(_display_results "$IP" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Banned:  time not recorded" <<< "$out" || fail "legacy: ban time claimed from a legacy record: $out"
grep -qF "not the ban time" <<< "$out" || fail "legacy: tracking date not qualified: $out"
pass "pre-v1.237 tracking record: date shown as tracking date, not as ban time"
echo "ALL PASS"
