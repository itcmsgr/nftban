#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.243 - port_status_view_v1243_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="port_status_view_v1243_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-30"
# meta:description="v1.243 (owner decision 2026-12-30). Runs the REAL port report on stub nft, ss and configuration files. The numbers of the overview add up to the total. A range is one row, with every port counted also when nft prints it as a-b; a listener inside it keeps its row; a port that a rule blocks splits it. Origin is named only from a file or a DNAT rule, else UNKNOWN. Passive FTP that the firewall does not allow is told and nothing is opened. The JSON report keeps its fields and starts no program per port."
# meta:inventory.files="cli/lib/nftban/core/nftban_report_port.sh,cli/lib/nftban/core/nftban_port_view.sh"
# meta:inventory.binaries="bash,mktemp,jq"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="port_status_view_v1243_test"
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
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
eq(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "got [$2], expected [$3]"; fi; }
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/etc/ports.d" "$SB/etc/conf.d/panels/directadmin" "$SB/ftp/etc"
# Every start of nft, jq, ss, awk, cut, grep or sed is one line in $FIX/calls.
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "$FIX/calls"
if [[ "$1" == "-j" ]]; then cat "$FIX/json"; exit 0; fi
if [[ "$1 $2" == "list ruleset" ]]; then cat "$FIX/text"; exit 0; fi
IFS=' ' read -r -a a <<<"$*"
[[ -f "$FIX/${a[3]}.${a[4]}" ]] || exit 1
printf 'table ip nftban {\n\tset %s {\n\t\ttype inet_service\n\t\telements = { %s }\n\t}\n}\n' "${a[4]}" "$(cat "$FIX/${a[3]}.${a[4]}")"
EOF
sed -i 's/${a\[3\]}/${a[2]}/g' "$SB/bin/nft"
printf '#!/bin/sh\ncat "$FIX/ss"\n' > "$SB/bin/ss"
for c in jq awk cut grep sed tr; do printf '#!/bin/sh\necho %s >> "$FIX/calls"\nexec %s "$@"\n' "$c" "$(command -v "$c")" > "$SB/bin/$c"; done
chmod 0755 "$SB"/bin/*

printf '22/tcp # ssh\n' > "$SB/etc/ports.d/00-ssh.conf"
printf '8099|T|I\n9999/tcp/out\n' > "$SB/etc/ports.d/90-custom.conf"
printf 'NFTBAN_DIRECTADMIN_TCP_IN="21,22,2222,35000-35999"\n' > "$SB/etc/conf.d/panels/directadmin/main.conf"
printf '# state\ndirectadmin=enabled\n' > "$SB/enabled.conf"
printf 'PassivePortRange          35000 35999\n' > "$SB/ftp/etc/pure-ftpd.conf"

mk(){ # <name> <tcp_ports_in> [more rules]
    mkdir -p "$SB/$1"; : > "$SB/$1/calls"
    printf 'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport @tcp_ports_in counter accept\n%s\t}\n}\n' "${3:-}" > "$SB/$1/text"
    printf '%s' "$2" > "$SB/$1/ip.tcp_ports_in"
    printf '{"nftables":[{"metainfo":{"json_schema_version":1}},{"chain":{"family":"ip","table":"nftban","name":"forward","handle":3,"type":"filter","hook":"forward","prio":0,"policy":"drop"}}%s]}\n' "${4:-}" > "$SB/$1/json"
    {
        printf 'tcp LISTEN 0 10 0.0.0.0:21 0.0.0.0:* users:(("pure-ftpd",pid=1,fd=1))\n'
        printf 'tcp LISTEN 0 10 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=2,fd=1))\n'
        printf 'tcp LISTEN 0 10 0.0.0.0:35500 0.0.0.0:* users:(("pure-ftpd",pid=1,fd=2))\n'
        printf 'tcp LISTEN 0 10 0.0.0.0:3306 0.0.0.0:* users:(("mysqld",pid=3,fd=1))\n'
        printf 'tcp LISTEN 0 10 127.0.0.1:6379 0.0.0.0:* users:(("redis-server",pid=4,fd=1))\n'
        printf 'tcp LISTEN 0 10 0.0.0.0:7443 0.0.0.0:* users:(("node",pid=5,fd=1))\n'
    } > "$SB/$1/ss"
}
run(){ # <fixture> [setup]
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$SB/$1" LIB="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_PANEL_STATE_FILE="$SB/enabled.conf" \
        NFTBAN_PORT_FTP_ROOT="${FTP:-$SB/ftp}" NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban" bash -c '
        source "$LIB/lib/nftban_forward.sh" >/dev/null 2>&1 || true
        source "$LIB/core/nftban_report_port.sh"
        '"${2:-:}"'
        nftban_port_report_status' 2>&1 || echo "RC=$?"
}
cnt(){ awk -v L="$2" 'index($0, "  " L " ") == 1 {print $NF; exit}' <<<"$1"; }

mk one "21, 22, 2222, 8099, 7000, 35000-35999"
echo "[1] overview"
o="$(run one)"
eq "V1 total" "$(cnt "$o" total)" 1008
eq "V2 the groups add up to the total" "$(awk '/^PORT OVERVIEW/{f=1} /^External/{f=0} f && /^  / && !/^  total/{s+=$NF} END{print s}' <<<"$o")" 1008
eq "V3 range entries without a listener" "$(cnt "$o" "in a port range, no listener")" 999
echo "[2] ranges"
eq "V4 one row, all ports counted, one listens" "$(grep -E '^35000-35999' <<<"$o" | tr -s ' ')" "35000-35999 TCP Passive FTP 1000 1 ALLOWED"
[[ -n "$(grep -E '^35500 .*pure-ftpd.*LISTENING' <<<"$o" || true)" ]] && ok "V5 the listener in the range keeps its row" || no "V5"
eq "V6 allowed ports outside a range stay named" "$(grep -m1 -E '^TCP +[0-9]' <<<"$o" | tr -s ' ')" "TCP 2222,7000,8099"
[[ "$o" == *"No listener now is normal"* && "$o" != *UNUSED* ]] && ok "V7 an idle passive range is not called unused" || no "V7"
mk split "21, 22, 35000-35099, 35101-35199"
o="$(run split)"
eq "V8 a port that is not allowed splits the range" "$(grep -cE '^(35000-35099|35101-35199) .*ALLOWED$' <<<"$o")" 2
[[ "$(grep -E '^35000-35999' <<<"$o" | tr -s ' ')" == "35000-35999 TCP Passive FTP 1000 0 199 of 1000" ]] && ok "V9 the FTP range is allowed in part, and that is told" || no "V9" "$(grep -E '^35000-35999' <<<"$o" || true)"
echo "[3] passive FTP that the firewall does not allow"
mk plesk "21, 22"; mkdir -p "$SB/ftp2/etc/proftpd.d"; printf '<Global>\n  PassivePorts 49152 65535\n</Global>\n' > "$SB/ftp2/etc/proftpd.d/50-plesk.conf"
o="$(FTP="$SB/ftp2" run plesk)"
eq "V10 NOT ALLOWED" "$(grep -E '^49152-65535' <<<"$o" | tr -s ' ')" "49152-65535 TCP Passive FTP 16384 0 NOT ALLOWED"
[[ "$o" == *"NFTBan opened nothing"* && -z "$(grep -E '^nft (add|insert|create|delete|flush|replace)' "$SB/plesk/calls" || true)" ]] && ok "V11 told, and no write to the firewall" || no "V11"
echo "[4] words of a row"
o="$(run one)"
r(){ grep -m1 -E "^$1 " <<<"$o" | tr -s ' '; }
eq "V12 blocked, listens on the network" "$(r 3306)" "3306 TCP MySQL mysqld BLOCKED NETWORK FILTERED"
eq "V13 loopback only" "$(r 6379)" "6379 TCP Redis redis-server NO RULE LOCAL LOCAL ONLY"
eq "V14 an app gets the name of its process, not of the port" "$(r 7443)" "7443 TCP Node.js app node BLOCKED NETWORK FILTERED"
eq "V15 80 columns" "$(LC_ALL=C.UTF-8 awk 'length($0) > 80 {n++} END{print n+0}' <<<"$o")" 0
echo "[5] origin"
o="$(run one 'NFTBAN_PORT_WIDTH=120')"
[[ "$o" == *"FIREWALL BIND"* && -z "$(LC_ALL=C.UTF-8 awk 'length($0) > 120' <<<"$o")" ]] && ok "V15b 120 columns, headings apart" || no "V15b"
f(){ grep -m1 -E "^$1 " <<<"$o" | grep -oE '(LISTENING|FILTERED|LOCAL ONLY) +[A-Z+0-9-]+' | awk '{print $NF}'; }
eq "V16 two origins" "$(f 22)" "SYSTEM+1"
eq "V17 the panel" "$(f 21)" DIRECTADMIN
eq "V18 no rule, no origin" "$(f 3306)" "-"
printf '#!/bin/sh\n[ "$1 $2" = "ports inbound-floor" ] && echo ADMIN=21\n' > "$SB/bin/core"; chmod 0755 "$SB/bin/core"
o="$(run one "NFTBAN_PORT_WIDTH=120; NFTBAN_CORE_BIN='$SB/bin/core'")"
eq "V18b the web port floor is answered by nftban-core" "$(f 21)" "DIRECTADMIN+1"
o="$(run one 'NFTBAN_PORT_WIDTH=120')"
o="$(run one 'NFTBAN_PORT_FULL=1')"
[[ "$(grep -E '^7000 ' <<<"$o")" == *UNKNOWN* && "$(grep -E '^8099 ' <<<"$o")" == *ADMIN* ]] && ok "V19 ADMIN from the file; a port in no file is UNKNOWN" || no "V19" "$(grep -E '^(7000|8099) ' <<<"$o" || true)"
eq "V20 --full has a row for every entry" "$(grep -cE '^[0-9]+ +(TCP|UDP) ' <<<"$(sed -n '/^INBOUND SERVICES/,/^CONFIGURED/p' <<<"$o")")" 1008
D='{"rule":{"family":"ip","table":"nat","chain":"DOCKER","handle":7,"expr":[{"match":{"op":"!=","left":{"meta":{"key":"iifname"}},"right":"%s"}},{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":%s}},{"dnat":{"addr":"198.51.100.2","port":80}}]}}'
# shellcheck disable=SC2059
mk dnat "21, 22" "" ",$(printf "$D" br-0123456789ab 5432),$(printf "$D" podman0 5433),$(printf "$D" vmbr9 5434)"
j="$(run dnat 'NFTBAN_PORT_OUTPUT_FORMAT=json')"
eq "V21 DOCKER, PODMAN, and UNKNOWN for another bridge" "$(jq -r '[.ports[]|select(.port>=5432 and .port<=5434)|.origin[0]]|join(",")' <<<"$j")" "DOCKER,PODMAN,UNKNOWN"
echo "[6] open for single addresses only"
G=',{"set":{"family":"ip","name":"port_allow_tcp_ipv4","table":"nftban","type":["ipv4_addr","inet_service"],"handle":9,"elem":[{"concat":["192.0.2.10",3306]},{"elem":{"val":{"concat":["192.0.2.11",3306]},"timeout":60}},{"concat":["192.0.2.12",8447]}]}}'
mk grant "21, 22" $'\t\tip saddr . tcp dport @port_allow_tcp_ipv4 counter accept\n' "$G"; printf '192.0.2.10 . 3306, 192.0.2.11 . 3306, 192.0.2.12 . 8447' > "$SB/grant/ip.port_allow_tcp_ipv4"
o="$(run grant)"
eq "V22 the row says PER-IP" "$(r 3306)" "3306 TCP MySQL mysqld PER-IP NETWORK FILTERED"
eq "V23 no number of an address becomes a port, 8447 is not open for all" "$(cnt "$o" total)" 6
eq "V24 every grant is listed" "$(grep -c '192\.0\.2\.1[0-2] ' <<<"$o")" 3
j="$(run grant 'NFTBAN_PORT_OUTPUT_FORMAT=json')"
eq "V25 JSON" "$(jq -r '.ports[]|select(.port==3306)|"\(.exposure) \(.per_ip_grants)"' <<<"$j")" "BLOCKED 2"
echo "[7] JSON"
: > "$SB/one/calls"; j="$(run one 'NFTBAN_PORT_OUTPUT_FORMAT=json')"; a="$(wc -l < "$SB/one/calls")"
eq "V26 overview adds up; ports = total + outbound_only" "$(jq -r '(.overview|(.service+.published+.filtered+.local+.range+.idle+.closed+.unknown)==.total), (.total==.overview.total+.overview.outbound_only), (.total==(.ports|length))' <<<"$j" | tr '\n' ' ')" "true true true "
eq "V27 every port keeps the earlier fields" "$(jq '[.ports[]|select((["port","protocol","direction","service","status","listening","exposure","firewall","exposure_detail","ipv4_in","ipv4_out","ipv6_in","ipv6_out","bind_scope","bind_addresses"]-keys)|length>0)]|length' <<<"$j")" 0
eq "V28 the reused part belongs to the port" "$(jq -r '.ports[]|select(.port==35001 or .port==7000 or .port==35500)|"\(.port) \(.listening) \(.exposure) \(.group) \(.origin|join("+"))"' <<<"$j" | tr '\n' ';')" "7000 false UNUSED-RULE idle UNKNOWN;35001 false UNUSED-RULE range DIRECTADMIN;35500 true EXPOSED service DIRECTADMIN;"
mk few "21, 22"; run few 'NFTBAN_PORT_OUTPUT_FORMAT=json' >/dev/null; b="$(wc -l < "$SB/few/calls")"
eq "V29 as many programs for 1000 ports as for 2" "$a" "$b"
echo "[8] HTML report"
mkdir -p "$SB/rep"
h="$(run one 'export NFTBAN_TEMPLATE_DIR="'"$ROOT"'/install/share/nftban/templates" NFTBAN_REPORT_DIR="'"$SB"'/rep"; nftban_port_gather_listeners; nftban_port_gather_nft_rules; nftban_port_generate_html_report; exit 0' | tail -1)"
n(){ grep -B1 ">$1<" "$h" | grep -oE '>[0-9]+<' | tr -d '<>'; }
eq "V30 listeners on the network and local ones are counted" "$(n 'Network Listeners') $(n 'Local-Only Ports')" "5 1"
[[ -z "$(grep 'Unknown' "$h" || true)" && "$(grep -c 'status-allowed.*Allowed' "$h")" -gt 1000 ]] && ok "V31 the firewall state is written, not 'Unknown'" || no "V31"
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
