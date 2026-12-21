#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - published port 8181 -> container 80 and foreign forward chains (netns, v4 + v6)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_publish_coexist_netns_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="v1.241 external-developer items C2 and C3 (28_ lead assessment) in the kernel. Throwaway namespaces: internet (allowed client A and other client B), router (uplink eth0, bridge br-app0, a Docker-style DNAT host port 8181 -> container port 80 in its own nat table), container with a TCP server on 80. The router loads the ruleset rendered by the REAL _firewall_substitute_placeholders from the REAL template. Precondition P without NFTBan: A and B both reach 8181 (arms can discriminate). C3 (store: uplink eth0 + publish 8181/tcp from A only): C3-1 A reaches host 8181 (matched on ct original proto-dst = the host port, and the real client source); C3-2 B is dropped; C3-3 A to the container address on port 80 without DNAT is dropped (publish needs ct status dnat); C3-4 discrimination: a publish row for the CONTAINER port 80 does not open 8181; C3-5 route-row precedence trap: a route drop row for tcp 80 (the container port, post-DNAT) out to br-app0 drops the published 8181 traffic; C3-6 a route drop row for tcp 8181 (the host port) does not. C2 (a foreign table with a forward base chain at priority filter, policy drop, like the iptables-nft FORWARD chain): C2-1 NFTBan accepts A but the foreign chain drops it -> A blocked; C2-2 the foreign chain accepts everything -> A passes, B is still dropped by NFTBan (reachable only if both accept); C2-3 the foreign chain accepts only B -> neither passes. H1-H3 host guard. Root + nftables + python3; lab only. Documentation addresses only; namespaces only."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nftban_forward.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,ip,nft,python3,mktemp,sleep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="forward_publish_coexist_netns_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward-policy"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="true"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
LIBDIR="$REPO/cli/lib/nftban"
TPL="$REPO/install/nftables/nftables.conf.tpl"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
ne(){ echo "  NOT_EXECUTED: $1"; echo "RESULT: NOT_EXECUTED"; exit 3; }

echo "=== v1.241 C2/C3: published 8181 -> 80 and foreign forward chains (netns, v4 + v6) ==="
[[ "$(id -u)" -eq 0 ]] || ne "requires root"
for b in nft ip python3; do command -v "$b" >/dev/null 2>&1 || ne "$b not available"; done
[[ -f "$LIBDIR/cli/cmd_firewall.sh" && -f "$TPL" ]] || ne "subject missing"

T="pc$$"; NI="${T}i"; NR="${T}r"; NK="${T}k"
WORK="$(mktemp -d)"
cleanup(){
    local n p
    for n in "$NI" "$NR" "$NK"; do
        for p in $(ip netns pids "$n" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
        ip netns del "$n" 2>/dev/null || true
    done
    rm -rf "$WORK"
}
trap cleanup EXIT
host_shape(){
    nft list ruleset 2>/dev/null | sed -E 's/(counter )?packets [0-9]+ bytes [0-9]+//g; s/ expires [0-9a-z.]+//g' \
        | awk '/elements = \{/{skip=1} !skip{print} skip && /\}/{skip=0}'
}
host_sysctl(){ cat /proc/sys/net/ipv4/ip_forward /proc/sys/net/ipv6/conf/all/forwarding /proc/sys/net/ipv4/conf/all/rp_filter 2>/dev/null; }
H_SHAPE0="$(host_shape)"; H_SYS0="$(host_sysctl)"
for n in "$NI" "$NR" "$NK"; do ip netns add "$n" || ne "cannot create namespace $n"; done
i(){ ip netns exec "$NI" "$@"; }
r(){ ip netns exec "$NR" "$@"; }
k(){ ip netns exec "$NK" "$@"; }

# --- topology: internet (A, B) -- eth0 [router, DNAT 8181 -> 80] br-app0 -- container ---------
ip link add "${T}a" netns "$NR" type veth peer name "${T}A" netns "$NI"
r ip link set "${T}a" name eth0; i ip link set "${T}A" name ia
r ip link add br-app0 type bridge
ip link add "${T}c" netns "$NR" type veth peer name "${T}C" netns "$NK"
r ip link set "${T}c" master br-app0; k ip link set "${T}C" name eth0
for n in i r k; do
    $n sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
    $n ip link set lo up
done
r sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
for d in eth0 br-app0 "${T}c"; do r ip link set "$d" up; done
i ip link set ia up; k ip link set eth0 up
r ip addr add 198.51.100.1/24 dev eth0;  r ip -6 addr add 2001:db8:1::1/64 dev eth0 nodad
r ip addr add 192.0.2.1/24 dev br-app0;  r ip -6 addr add 2001:db8:17::1/64 dev br-app0 nodad
i ip addr add 198.51.100.2/24 dev ia;    i ip -6 addr add 2001:db8:1::2/64 dev ia nodad
i ip addr add 198.51.100.3/24 dev ia;    i ip -6 addr add 2001:db8:1::3/64 dev ia nodad
k ip addr add 192.0.2.2/24 dev eth0;     k ip -6 addr add 2001:db8:17::2/64 dev eth0 nodad
k ip route add default via 192.0.2.1;    k ip -6 route add default via 2001:db8:17::1
i ip route add 192.0.2.0/24 via 198.51.100.1; i ip -6 route add 2001:db8:17::/64 via 2001:db8:1::1
# Docker-style published port: host 8181 -> container 80, in its own nat table (not NFTBan's).
r nft -f - <<'EOF' || ne "DNAT table did not load"
table ip f2nat {
	chain pre { type nat hook prerouting priority dstnat; policy accept;
		iifname "eth0" tcp dport 8181 dnat to 192.0.2.2:80
	}
}
table ip6 f2nat {
	chain pre { type nat hook prerouting priority dstnat; policy accept;
		iifname "eth0" tcp dport 8181 dnat to [2001:db8:17::2]:80
	}
}
EOF
cat > "$WORK/srv.py" <<'EOF'
import socket, threading
s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::", 80)); s.listen(64)
def echo(c):
    try:
        d = c.recv(64)
        if d: c.sendall(d)
    except OSError: pass
    finally: c.close()
while True:
    c, _ = s.accept()
    threading.Thread(target=echo, args=(c,), daemon=True).start()
EOF
cat > "$WORK/cli.py" <<'EOF'
import socket, sys
src, dst, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
fam = socket.AF_INET6 if ":" in dst else socket.AF_INET
s = socket.socket(fam, socket.SOCK_STREAM); s.settimeout(1.5)
try:
    s.bind((src, 0)); s.connect((dst, port)); s.sendall(b"x")
    sys.exit(0 if s.recv(1) == b"x" else 1)
except OSError:
    sys.exit(1)
EOF
k python3 "$WORK/srv.py" &
SPID=$!
sleep 1
tcpc(){ i python3 "$WORK/cli.py" "$@" >/dev/null 2>&1; }
fam_vars(){
    if [[ $1 == 4 ]]; then A=198.51.100.2; B=198.51.100.3; H=198.51.100.1; C=192.0.2.2
    else A=2001:db8:1::2; B=2001:db8:1::3; H=2001:db8:1::1; C=2001:db8:17::2; fi
}

# --- precondition: without NFTBan both clients reach 8181 and the container directly --------
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && tcpc "$B" "$H" 8181 && tcpc "$A" "$C" 80 || ne "P v$f a probe fails without NFTBan"
done
echo "  precondition: without NFTBan, A and B reach host 8181 and the container on 80 (v4 + v6)"

render(){ # <name> <store lines...>
    local name="$1"; shift
    mkdir -p "$WORK/$name/forward.d"; printf '%s\n' "$@" > "$WORK/$name/forward.d/forward.conf"
    env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK" NFTBAN_CONFIG_DIR="$WORK/$name" NFTBAN_LIB_DIR="$LIBDIR" \
        bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$WORK/$name.nft" \
        2>"$WORK/$name.err" || ne "render $name failed: $(sed -n 1p "$WORK/$name.err")"
}
load(){ r nft -f "$WORK/$1.nft" 2>"$WORK/$1.load" || ne "ruleset $1 did not load: $(sed -n 1p "$WORK/$1.load")"; }
PUB=('uplink|eth0|t|d' 'publish|tcp|8181|4|198.51.100.2|t|d' 'publish|tcp|8181|6|2001:db8:1::2|t|d')
render pub "${PUB[@]}"
render pub80 'uplink|eth0|t|d' 'publish|tcp|80|4|198.51.100.2|t|d' 'publish|tcp|80|6|2001:db8:1::2|t|d'
render rd80 "${PUB[@]}" 'route|4|eth0|any|br-app0|any|tcp|80|drop|t|d' 'route|6|eth0|any|br-app0|any|tcp|80|drop|t|d'
render rd8181 "${PUB[@]}" 'route|4|eth0|any|br-app0|any|tcp|8181|drop|t|d' 'route|6|eth0|any|br-app0|any|tcp|8181|drop|t|d'
echo "  publish rule as rendered: $(grep -m1 -F 'nftban:fwd:publish-tcp' "$WORK/pub.nft" | sed 's/^ *//')"

# --- C3 ------------------------------------------------------------------------------------
load pub
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && ok "C3-1 v$f A reaches host 8181 -> container 80 (publish 8181 from A)" || no "C3-1 v$f A blocked"
    tcpc "$B" "$H" 8181 && no "C3-2 v$f B got through" || ok "C3-2 v$f B (not in the publish row) dropped"
    tcpc "$A" "$C" 80 && no "C3-3 v$f A reached the container directly on 80" || ok "C3-3 v$f A to the container address on 80 without DNAT dropped"
done
load pub80
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && no "C3-4 v$f a publish row for the container port 80 opened 8181" \
        || ok "C3-4 v$f a publish row for the CONTAINER port (80) does not open host 8181 (the row is keyed on the host port)"
done
load rd80
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && no "C3-5 v$f a route drop for tcp 80 did not stop the published 8181 traffic" \
        || ok "C3-5 v$f route drop row 'tcp 80' (container port, post-DNAT) drops the published 8181 traffic (route rows run first)"
done
load rd8181
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && ok "C3-6 v$f route drop row 'tcp 8181' (host port) does not match the forwarded packet; 8181 still reachable" \
        || no "C3-6 v$f a route drop for tcp 8181 blocked the forwarded traffic"
done

# --- C2: a foreign forward base chain at the same priority -----------------------------------
load pub
foreign(){ # <rule text, the same for both families; may be empty>
    r nft delete table ip f2filter 2>/dev/null; r nft delete table ip6 f2filter 2>/dev/null
    r nft -f - <<EOF || ne "foreign table did not load"
table ip f2filter {
	chain FORWARD { type filter hook forward priority filter; policy drop;
		${1}
	}
}
table ip6 f2filter {
	chain FORWARD { type filter hook forward priority filter; policy drop;
		${1}
	}
}
EOF
}
foreign ""
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && no "C2-1 v$f A passed although the foreign chain drops everything" \
        || ok "C2-1 v$f NFTBan accepts A, the foreign chain (priority filter, policy drop) drops it: blocked"
done
foreign "accept"
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 && ok "C2-2 v$f both chains accept A: passes" || no "C2-2 v$f A blocked with both accepting"
    tcpc "$B" "$H" 8181 && no "C2-2 v$f B passed: the foreign accept overrode NFTBan's drop" \
        || ok "C2-2 v$f foreign accepts B, NFTBan drops it: blocked (a foreign accept cannot override)"
done
r nft delete table ip f2filter 2>/dev/null; r nft delete table ip6 f2filter 2>/dev/null
r nft -f - <<'EOF' || ne "foreign table (B only) did not load"
table ip f2filter {
	chain FORWARD { type filter hook forward priority filter; policy drop;
		ct state established,related accept
		ip saddr 198.51.100.3 accept
	}
}
table ip6 f2filter {
	chain FORWARD { type filter hook forward priority filter; policy drop;
		ct state established,related accept
		ip6 saddr 2001:db8:1::3 accept
	}
}
EOF
for f in 4 6; do
    fam_vars $f
    tcpc "$A" "$H" 8181 || tcpc "$B" "$H" 8181 || { ok "C2-3 v$f NFTBan accepts only A, the foreign chain only B: neither passes"; continue; }
    no "C2-3 v$f a client passed with only one chain accepting it"
done
hk=$(r nft list chain ip f2filter FORWARD | grep -oE 'hook forward priority [a-z0-9-]+' | awk 'NR == 1')
nk=$(r nft list chain ip nftban forward | grep -oE 'hook forward priority [a-z0-9-]+' | awk 'NR == 1')
echo "  hooks: foreign '$hk', nftban '$nk'"

echo "--- host guard ---"
kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null
[[ "$(host_shape)" == "$H_SHAPE0" ]] && ok "H1 host ruleset shape unchanged" || no "H1 host ruleset shape CHANGED during the test"
[[ "$(host_sysctl)" == "$H_SYS0" ]] && ok "H2 host forwarding + rp_filter sysctls unchanged" || no "H2 host sysctls CHANGED"
cleanup
_left="$(ip netns list 2>/dev/null | grep -cE "^($NI|$NR|$NK)( |$)" || true)"
[[ "$_left" -eq 0 ]] && ok "H3 cleanup: test namespaces deleted" || no "H3 cleanup residue" "namespaces=$_left"

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
