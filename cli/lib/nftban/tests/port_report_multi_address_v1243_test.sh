#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.243 - port_report_multi_address_v1243_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="port_report_multi_address_v1243_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-30"
# meta:description="v1.243: one port with several sockets keeps every address, in any order of the ss lines; loopback never hides a network address. LOCAL, NETWORK, MIXED, NONE and UNVERIFIED are told apart, a socket without process information is a listener, and unreadable sockets are UNKNOWN, never 'no service running'. JSON keeps its fields and gets bind_scope and bind_addresses. Runs the real module with stub ss and nft (documentation addresses). Set PRP_SUBJECT_ROOT to an older tree: it fails there."
# meta:inventory.files="cli/lib/nftban/core/nftban_report_port.sh"
# meta:inventory.binaries="bash,mktemp,jq"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="port_report_multi_address_v1243_test"
# meta:ta.owner="firewall"
# meta:ta.module="port-report"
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
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${PRP_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
MOD="$ROOT/cli/lib/nftban/core/nftban_report_port.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/etc"
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-j" ]]; then cat "$FIX/json"; exit 0; fi
if [[ "$1 $2" == "list ruleset" ]]; then cat "$FIX/text"; exit 0; fi
exit 1
EOF
cat > "$SB/bin/ss" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FIX/ss" ]] || exit 1
cat "$FIX/ss"
EOF
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/netstat"; cp "$SB/bin/netstat" "$SB/bin/lsof"
chmod 0755 "$SB"/bin/*
mk(){
    mkdir -p "$SB/$1"
    printf 'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 53 accept\n\t\tudp dport 53 accept\n\t\ttcp dport 80 accept\n\t\ttcp dport 2049 accept\n\t\ttcp dport 9000 accept\n\t}\n}\n' > "$SB/$1/text"
    printf '{"nftables":[{"chain":{"family":"ip","table":"nftban","name":"forward","handle":3,"type":"filter","hook":"forward","prio":0,"policy":"drop"}}]}\n' > "$SB/$1/json"
}
run(){ # run <fixture> <code>
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$SB/$1" MOD="$MOD" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban" bash -c '
        source "$MOD"; nftban_port_gather_listeners; nftban_port_gather_nft_rules; '"$2" 2>&1 || echo "RC=$?"
}
s(){ printf '%s UNCONN 0 10 %s 0.0.0.0:* %s\n' "$1" "$2" "${3:-}"; }
N='users:(("named",pid=2373,fd=81))'
lines(){
    s tcp 192.0.2.53:53 "$N"; s tcp 198.51.100.53:53 "$N"; s tcp '[2001:db8::53]:53' "$N"; s tcp '[fe80::1]%eth0:53' "$N"
    s tcp 127.0.0.1:53 "$N"; s tcp 127.0.0.1:53 "$N"; s tcp '[::1]:53' "$N"
    s udp 127.0.0.53%lo:53 'users:(("systemd-resolve",pid=9,fd=1))'
    s tcp 0.0.0.0:80 'users:(("nginx",pid=80,fd=1))'; s tcp 127.0.0.1:80 'users:(("other",pid=81,fd=1))'
    s tcp 0.0.0.0:2049
    s tcp '[::ffff:127.0.0.1]:9000' 'users:(("java",pid=90,fd=1))'
}
mk a; lines > "$SB/a/ss"
mk b; lines | tac > "$SB/b/ss"
mk c   # ss, netstat and lsof fail
mk d; : > "$SB/d/ss"

for f in a b; do
    echo "[$f] $([[ $f == a ]] && echo 'loopback last' || echo 'loopback first')"
    o="$(run "$f" 'nftban_port_render_section_exposure')"
    row="$(grep -E '^53 +TCP' <<<"$o" || true)"
    [[ "$row" == *MIXED*LISTENING* && "$row" != *"LOCAL ONLY"* ]] && ok "M1$f tcp 53 on network and loopback is not 'localhost only'" || no "M1$f" "$row"
    row="$(grep -E '^53 +UDP' <<<"$o" || true)"
    [[ "$row" == *"LOCAL ONLY"* ]] && ok "M2$f udp 53 on loopback only is LOCAL ONLY" || no "M2$f" "$row"
    row="$(grep -E '^80 ' <<<"$o" || true)"
    [[ "$row" == *nginx* ]] && ok "M3$f the process belongs to the widest address" || no "M3$f" "$row"
    row="$(grep -E '^2049 ' <<<"$o" || true)"
    [[ "$row" == *"not shown"*LISTENING* ]] && ok "M4$f a socket without process information is a listener" || no "M4$f" "$row"
    o="$(run "$f" 'for p in "53 tcp" "53 udp" "80 tcp" "2049 tcp" "9000 tcp" "81 tcp"; do IFS=" " read -r a b <<<"$p"; printf "%s;" "$(nftban_port_bind_class "$a" "$b")"; done')"
    [[ "$o" == "MIXED;LOCAL;MIXED;NETWORK;LOCAL;NONE;" ]] && ok "M5$f LOCAL, NETWORK, MIXED and NONE" || no "M5$f" "$o"
    o="$(run "$f" 'NFTBAN_PORT_OUTPUT_FORMAT=json; nftban_port_render_table')"
    j="$(jq -r '.ports[] | select(.port==53 and .protocol=="TCP") | "\(.exposure) \(.bind_scope) \(.bind_addresses | sort | join(","))"' <<<"$o" 2>&1 || true)"
    [[ "$j" == "EXPOSED MIXED 127.0.0.1,192.0.2.53,198.51.100.53,2001:db8::53,::1,fe80::1%eth0" ]] && ok "M6$f JSON has every address once" || no "M6$f" "$j"
    j="$(jq -r '(["port","protocol","direction","service","status","listening","exposure","firewall","exposure_detail","ipv4_in","ipv4_out","ipv6_in","ipv6_out"] - (.ports[0] | keys)) | length' <<<"$o" 2>&1 || true)"
    [[ "$j" == 0 ]] && ok "M7$f JSON keeps all earlier fields" || no "M7$f" "$j"
done
echo "[c] sockets unreadable"
o="$(run c 'nftban_port_render_section_exposure; nftban_port_bind_class 80 tcp')"
row="$(grep -E '^80 ' <<<"$o" || true)"
[[ "$row" == *UNKNOWN* && "$(tr -s ' \n' ' ' <<<"$o")" == *"80/tcp"*"UNKNOWN (listening sockets unreadable)"* && "$o" != *"no service running"* ]] && ok "M8 not read is UNKNOWN, not unused" || no "M8" "$row"
[[ "$(tail -1 <<<"$o")" == UNVERIFIED ]] && ok "M9 bind is UNVERIFIED" || no "M9" "$(tail -1 <<<"$o")"
echo "[d] sockets read, none listens"
o="$(run d 'nftban_port_render_section_exposure')"
row="$(grep -E '^TCP ' <<<"$o" || true)"
[[ "$row" == *"53,80,2049,9000"* ]] && ok "M10 read and empty: allowed, no listener" || no "M10" "$row"
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
