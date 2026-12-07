#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban check: every ban-bearing set is checked (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="check_ban_sets_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="srv4 CLI review 2026-12-06 F1: check_ip_or_port looked only at whitelist_* and blacklist_*, so an address with a permanent manual/loginmon ban (blacklist_manual_ipv4/ipv6) printed 'BLOCKED ... default policy ... No match in sets', identical to an address in no set, and offered no unban. Drives the real nftban_cmd_check (text and --json) against a PATH-stub nft (nftables 1.0.9 shapes): manual permanent (IPv4 and IPv6) -> BLOCKED, set blacklist_manual_*, 'permanent', remove_from_blacklist and 'nftban unban <ip>'; manual timed -> 'timed, expires in'; feed set -> blacklist_*; campaign prefix only -> HTTP/HTTPS only, no unban hint; whitelist -> ALLOWED; absent -> 'NOT IN ANY BAN SET' (status not_banned, never 'No match in sets'); a set lookup refused -> unavailable with the cause, exit 3. In-memory test, reserved documentation IPs, no traffic or firewall change."
#
# meta:inventory.files="check_ban_sets_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="check_ban_sets_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="check"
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
NFTBAN_CONFIG_DIR="$tmp/etc"; export NFTBAN_CONFIG_DIR; mkdir -p "$NFTBAN_CONFIG_DIR" "$tmp/bin"
NFTBAN_NO_BANNER=1; export NFTBAN_NO_BANNER
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# mkstub <set that holds the address|none> [element text] [set that refuses the lookup]
mkstub() {
    cat > "$tmp/bin/nft" <<EOF
#!/bin/bash
hit='$1'; elem='${2:-}'; refuse='${3:-}'
if [[ "\$1" == "-j" && "\$2" == "list" ]]; then echo '{"nftables":[]}'; exit 0; fi
if [[ "\$1" == "get" ]]; then
    s="\$5"
    if [[ -n "\$refuse" && "\$s" == "\$refuse" ]]; then echo "Error: Could not process rule: Operation not permitted" >&2; exit 1; fi
    if [[ "\$s" == "\$hit" ]]; then printf 'table %s nftban {\n\tset %s {\n\t\telements = { %s }\n\t}\n}\n' "\$3" "\$s" "\${elem:-x}"; exit 0; fi
    if [[ "\$s" == campaign_prefix_ipv4 && "\$hit" == nocampaign ]]; then echo "Error: No such file or directory; did you mean set 'blacklist_ipv4'?" >&2; exit 1; fi
    echo "Error: Could not process rule: No such file or directory" >&2; exit 1
fi
exit 0
EOF
    chmod 0755 "$tmp/bin/nft"
}

chk() {   # chk <ip> [--json] -> OUT, RC
    RC=0
    OUT=$(PATH="$tmp/bin:$PATH" bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_check.sh" >/dev/null 2>&1; set +e +u; trap - ERR; nftban_cmd_check "$@"' _ "$@" 2>&1) || RC=$?
}

# 1. permanent manual ban (the srv4 case), IPv4 and IPv6
for ip in 192.0.2.10 2001:db8::10; do
    sfx=ipv4; [[ "$ip" == *:* ]] && sfx=ipv6
    mkstub "blacklist_manual_${sfx}" "$ip"
    chk "$ip"
    [[ "$RC" -eq 0 ]] || fail "manual $sfx: exit $RC: $OUT"
    grep -q "Status: ❌ BLOCKED" <<< "$OUT" || fail "manual $sfx: not BLOCKED: $OUT"
    grep -q "Set:      blacklist_manual_${sfx}" <<< "$OUT" || fail "manual $sfx: matched set not named: $OUT"
    grep -q "permanent" <<< "$OUT" || fail "manual $sfx: permanent not said: $OUT"
    grep -q "No match in sets" <<< "$OUT" && fail "manual $sfx: still 'No match in sets'"
    grep -q "nftban unban $ip" <<< "$OUT" || fail "manual $sfx: no unban hint: $OUT"
    chk "$ip" --json
    [[ "$(jq -r '.matched_rule.set' <<< "$OUT")" == "blacklist_manual_${sfx}" ]] || fail "manual $sfx --json: set=$(jq -r '.matched_rule.set' <<< "$OUT")"
    jq -e '.actions | index("remove_from_blacklist")' <<< "$OUT" >/dev/null || fail "manual $sfx --json: no remove_from_blacklist: $OUT"
done
pass "manual ban (IPv4 + IPv6): BLOCKED, set blacklist_manual_*, permanent, unban hint (text and --json)"

# 2. timed manual ban
mkstub blacklist_manual_ipv4 "192.0.2.11 timeout 15m expires 14m3s"
chk 192.0.2.11
grep -q "timed, expires in 14m3s" <<< "$OUT" || fail "timed: expiry not shown: $OUT"
pass "timed manual ban: 'timed, expires in 14m3s'"

# 3. feed/GeoBan interval set
mkstub blacklist_ipv4 "198.51.100.0/24"
chk 198.51.100.20 --json
[[ "$(jq -r '.status + " " + .matched_rule.set' <<< "$OUT")" == "blocked blacklist_ipv4" ]] || fail "feed set: $OUT"
pass "feed/GeoBan set: blocked, blacklist_ipv4"

# 4. campaign prefix only: HTTP/HTTPS only, no unban hint
mkstub campaign_prefix_ipv4 "203.0.113.0/24"
chk 203.0.113.30
grep -q "HTTP/HTTPS ports only" <<< "$OUT" || fail "campaign: scope not said: $OUT"
grep -q "nftban unban" <<< "$OUT" && fail "campaign: unban hint for a campaign prefix"
pass "campaign prefix: DROP on HTTP/HTTPS only, no unban hint"

# 5. whitelist
mkstub whitelist_ipv4 "192.0.2.12"
chk 192.0.2.12 --json
[[ "$(jq -r .status <<< "$OUT")" == "allowed" ]] || fail "whitelist: $OUT"
pass "whitelist: allowed"

# 6. absent everywhere (campaign set missing on this host): not banned, not 'No match'
mkstub nocampaign
chk 192.0.2.13
[[ "$RC" -eq 0 ]] || fail "absent: exit $RC"
grep -q "Status: NOT IN ANY BAN SET" <<< "$OUT" || fail "absent: status: $OUT"
grep -q "No match in sets" <<< "$OUT" && fail "absent: still 'No match in sets'"
grep -q "service ports" <<< "$OUT" || fail "absent: service-port note missing: $OUT"
chk 192.0.2.13 --json
[[ "$(jq -r .status <<< "$OUT")" == "not_banned" ]] || fail "absent --json: status=$(jq -r .status <<< "$OUT")"
pass "absent: NOT IN ANY BAN SET / not_banned, service ports accepted"

# 7. a ban set refuses the lookup: unavailable, cause, exit 3
mkstub none "" blacklist_manual_ipv4
chk 192.0.2.14
[[ "$RC" -eq 3 ]] || fail "refused: exit $RC, want 3: $OUT"
grep -q "unavailable — Error: Could not process rule: Operation not permitted" <<< "$OUT" || fail "refused: cause not shown: $OUT"
grep -q "BLOCKED\|NOT IN ANY BAN SET" <<< "$OUT" && fail "refused: a verdict was printed: $OUT"
pass "lookup refused: unavailable with the cause, exit 3"
echo "ALL PASS"
