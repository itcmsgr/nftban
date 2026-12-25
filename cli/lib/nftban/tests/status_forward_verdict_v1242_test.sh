#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: nftban status shows the forward verdict
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_forward_verdict_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_forward_verdict_v1242_test"
# meta:ta.owner="status"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="STATUS-PROTECTED-IGNORES-FORWARD. nftban status and status --json give the verdict of the forward reader next to the protection word: nothing when the host does not forward, a WARNING with the port names when the forward policy blocks a published port, a WARNING when the forward chain does not drop, UNKNOWN when something could not be read. The State word never changes. Real cmd_status.sh and nftban_forward.sh; nft and the forwarding switches come from a sandbox, no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/nftban_forward.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/forward.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs"
mkdir -p "$W/net/ipv4" "$W/net/ipv6/conf/all"
printf '#!/bin/sh\nexit 3\n' > "$W/stubs/systemctl"
cat > "$W/stubs/nft" <<'EOF'
#!/bin/sh
case "$*" in
  "list chain ip nftban forward"|"list chain ip6 nftban forward")
      p=$(cat "$HOME/policy.$3" 2>/dev/null)
      case "$p" in
        absent) echo "Error: No such file or directory" >&2; exit 1 ;;
        refused) echo "Error: Operation not permitted" >&2; exit 1 ;;
      esac
      printf 'table %s nftban {\n\tchain forward {\n\t\ttype filter hook forward priority filter; policy %s;\n\t}\n}\n' "$3" "$p" ;;
  "-j list ruleset") [ -e "$HOME/noruleset" ] && exit 1; cat "$HOME/ruleset.json" ;;
  *) exit 0 ;;
esac
EOF
chmod 755 "$W/stubs/"*
dnat() { # <port>... : a foreign NAT table that publishes these TCP ports
    local p r=""
    for p in "$@"; do r+=",{\"rule\":{\"family\":\"ip\",\"table\":\"app\",\"chain\":\"pre\",\"handle\":$p,\"expr\":[{\"match\":{\"op\":\"==\",\"left\":{\"payload\":{\"protocol\":\"tcp\",\"field\":\"dport\"}},\"right\":$p}},{\"dnat\":{\"addr\":\"192.0.2.66\",\"port\":80}}]}}"; done
    printf '{"nftables":[{"metainfo":{"json_schema_version":1}},{"table":{"family":"ip","name":"app","handle":1}},{"chain":{"family":"ip","table":"app","name":"pre","handle":1,"type":"nat","hook":"prerouting","prio":-100,"policy":"accept"}}%s]}' "$r" > "$W/ruleset.json"
}
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 NFTBAN_PROC_SYS_NET="$W/net" timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
set4() { echo "$1" > "$W/net/ipv4/ip_forward"; echo 0 > "$W/net/ipv6/conf/all/forwarding"; echo "$2" > "$W/policy.ip"; echo drop > "$W/policy.ip6"; rm -f "$W/noruleset"; }
store() { printf '%s\n' "$@" > "$W/etc/forward.d/forward.conf"; }
text() { box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
    _status_install_txn_summary() { echo COMMITTED; }; _check_config_divergence() { :; }
    _status_section_system PROTECTED PROTECTED "CONSISTENT|package and installed files match|-"' > "$W/text"; }
row() { sed -n 's/^  Forwarding\.\.\.\.\.\.\.\.\.\. //p' "$W/text"; }
json() { box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
    _unit_is_active() { return 1; }; nftban_nft_count_set() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }; _nftban_count_rules() { echo 1; }
    nftban_health_check_all() { return 0; }; _nftban_protection_state() { echo PROTECTED; }
    output_json' > "$W/json"; jq -c '[.status, .forwarding.verdict, .forwarding.published, .forwarding.blocked, .forwarding.blocked_ports]' "$W/json" 2>&1; }

echo "=== text ==="
dnat; store "# empty"
set4 0 drop; text
grep -q '^  Firewall\.* PROTECTED' "$W/text" && ok "T0 the system section is rendered" || bad "T0 no Firewall row"
is "T1 no forwarding: no row" "$(row)" ""
set4 1 drop; text; is "T2 forwarding, nothing stored" "$(row)" "ON — all forwarded traffic is dropped (no allow is stored)"
dnat 8080 8443; store "egress|br-app|4|any"; text
is "T3 two published ports without an allow" "$(row)" "WARNING — the NFTBan forward policy blocks published port(s): 8080/tcp, 8443/tcp (2 of 2 published)"
grep -q '^  State\.* PROTECTED$' "$W/text" && ok "T3 the protection word stays" || bad "T3 State row: $(grep State "$W/text")"
grep -q 'nftban firewall forward status' "$W/text" && ok "T3 names the command with the details" || bad "T3 no command"
store "publish|tcp|8080|4|any" "publish|tcp|8443|4|any"; text
is "T4 both allowed" "$(row)" "ON — forwarded traffic is dropped unless allowed (2 allow row(s) stored; each of the 2 published port(s) has one)"
store "publish|tcp|8080|6|any" "publish|tcp|8443|4|any"; text
is "T5 an IPv6 allow does not open an IPv4 port" "$(row)" "WARNING — the NFTBan forward policy blocks published port(s): 8080/tcp (1 of 2 published)"
set4 1 accept; text; [[ "$(row)" == "WARNING — NFTBan does not filter forwarded traffic"* ]] && ok "T6 forward policy accept: $(row)" || bad "T6 $(row)"
set4 1 absent; text; [[ "$(row)" == "WARNING — NFTBan does not filter forwarded traffic"* ]] && ok "T7 no forward chain" || bad "T7 $(row)"
set4 1 refused; text; [[ "$(row)" == UNKNOWN* ]] && ok "T8 chain not readable: UNKNOWN" || bad "T8 $(row)"
set4 1 drop; touch "$W/noruleset"; store "publish|tcp|8080|4|any"; text; [[ "$(row)" == UNKNOWN* ]] && ok "T9 published ports not readable: UNKNOWN" || bad "T9 $(row)"

echo "=== json ==="
set4 1 drop; store "publish|tcp|8443|4|any"
is "J1 one blocked port" "$(json)" '["PROTECTED","blocked",2,1,["8080/tcp"]]'
set4 0 drop; is "J2 off" "$(json)" '["PROTECTED","off",null,null,[]]'
set4 1 drop; touch "$W/noruleset"; is "J3 not readable" "$(json)" '["PROTECTED","unknown",null,null,[]]'

echo "=== status_forward_verdict_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
