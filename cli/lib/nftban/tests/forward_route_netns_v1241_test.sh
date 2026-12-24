#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - unified forwarding S2: route rows in the kernel (netns, v4 + v6)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_route_netns_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 unified forwarding S2 in the kernel (20_ FINAL §3, owner N1 GO 2026-12-14). Throwaway namespaces: internet (two links, uplinks eth0 + eth1; targets T and T2 with TCP echo servers on 8443 and 8444), router (bridge docker0 = legacy egress allow; bridge br-app0 = route rows only), container 1 on docker0, container 2 on br-app0. The router loads the ruleset rendered by the REAL _firewall_substitute_placeholders from the REAL template and a store with: egress docker0, uplinks eth0 + eth1, route br-app0 any -> any T tcp 8443 accept, route docker0 any -> any any tcp 8443 drop (both families). Precondition P without any filter: every probe connects and the spoofed source gets out (each arm can discriminate). Per family: A1 the allowed tuple passes; A2 another port is dropped; A3 another destination is dropped; A4 icmp (no row) is dropped; B1 the DROP row beats the legacy egress allow for its tuple (owner N1); B2 the legacy egress allow still passes other tuples (8444, icmp); C1 a spoofed source from the route in-interface br-app0 is dropped by the extended anti-spoof check (0 SYNs reach the internet, the antispoof counter grows); E1 the allowed tuple leaves by the second uplink; E2 asymmetric return (replies arrive by the other uplink) works. D (IPv4 + IPv6): D1 a connection established BEFORE the drop row is loaded keeps working after the reload (established/related is accepted before the rows); D2 a new connection for that tuple is dropped. H1/H2/H3 host guard. Root + nftables + python3 required; lab only. Documentation addresses only; namespaces only, no host traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nftban_forward.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,ip,nft,ping,python3,mktemp,sleep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="forward_route_netns_v1241_test"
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

echo "=== v1.241 S2: route rows in the kernel (netns, v4 + v6) ==="
[[ "$(id -u)" -eq 0 ]] || ne "requires root"
for b in nft ip ping python3; do command -v "$b" >/dev/null 2>&1 || ne "$b not available"; done
[[ -f "$LIBDIR/cli/cmd_firewall.sh" && -f "$TPL" ]] || ne "subject missing"

T="rt$$"; NI="${T}i"; NR="${T}r"; N1="${T}k"; N2="${T}m"
WORK="$(mktemp -d)"
cleanup(){
    local n p
    for n in "$NI" "$NR" "$N1" "$N2"; do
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
for n in "$NI" "$NR" "$N1" "$N2"; do ip netns add "$n" || ne "cannot create namespace $n"; done
i(){ ip netns exec "$NI" "$@"; }
r(){ ip netns exec "$NR" "$@"; }
k1(){ ip netns exec "$N1" "$@"; }
k2(){ ip netns exec "$N2" "$@"; }

# --- topology -----------------------------------------------------------------
ip link add "${T}a" netns "$NR" type veth peer name "${T}A" netns "$NI"
ip link add "${T}b" netns "$NR" type veth peer name "${T}B" netns "$NI"
r ip link set "${T}a" name eth0; r ip link set "${T}b" name eth1
i ip link set "${T}A" name ia; i ip link set "${T}B" name ib
r ip link add docker0 type bridge; r ip link add br-app0 type bridge
ip link add "${T}c" netns "$NR" type veth peer name "${T}C" netns "$N1"
ip link add "${T}d" netns "$NR" type veth peer name "${T}D" netns "$N2"
r ip link set "${T}c" master docker0; r ip link set "${T}d" master br-app0
k1 ip link set "${T}C" name eth0; k2 ip link set "${T}D" name eth0
for n in i r k1 k2; do
    $n sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
    $n ip link set lo up
done
r sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
for d in eth0 eth1 docker0 br-app0 "${T}c" "${T}d"; do r ip link set "$d" up; r sysctl -qw "net.ipv4.conf.${d}.rp_filter=0" 2>/dev/null; done
# EL creates links with rp_filter=1; the simulated internet must accept the asymmetric paths too.
i sysctl -qw net.ipv4.conf.ia.rp_filter=0 net.ipv4.conf.ib.rp_filter=0
i ip link set ia up; i ip link set ib up; k1 ip link set eth0 up; k2 ip link set eth0 up
r ip addr add 198.51.100.1/25 dev eth0;   r ip -6 addr add 2001:db8:1::1/64 dev eth0 nodad
r ip addr add 198.51.100.129/26 dev eth1; r ip -6 addr add 2001:db8:2::1/64 dev eth1 nodad
r ip addr add 192.0.2.1/26 dev docker0;   r ip -6 addr add 2001:db8:17::1/64 dev docker0 nodad
r ip addr add 192.0.2.65/26 dev br-app0;  r ip -6 addr add 2001:db8:17:1::1/64 dev br-app0 nodad
i ip addr add 198.51.100.2/25 dev ia;     i ip -6 addr add 2001:db8:1::2/64 dev ia nodad
i ip addr add 198.51.100.130/26 dev ib;   i ip -6 addr add 2001:db8:2::2/64 dev ib nodad
i ip addr add 203.0.113.250/32 dev lo;    i ip -6 addr add 2001:db8:ff::1/128 dev lo
i ip addr add 203.0.113.251/32 dev lo;    i ip -6 addr add 2001:db8:ff::2/128 dev lo
k1 ip addr add 192.0.2.2/26 dev eth0;     k1 ip -6 addr add 2001:db8:17::2/64 dev eth0 nodad
k2 ip addr add 192.0.2.66/26 dev eth0;    k2 ip -6 addr add 2001:db8:17:1::2/64 dev eth0 nodad
k1 ip route add default via 192.0.2.1;    k1 ip -6 route add default via 2001:db8:17::1
k2 ip route add default via 192.0.2.65;   k2 ip -6 route add default via 2001:db8:17:1::1
r ip route add default via 198.51.100.2 dev eth0; r ip -6 route add default via 2001:db8:1::2 dev eth0
i ip route add 192.0.2.0/24 via 198.51.100.1; i ip -6 route add 2001:db8:17::/48 via 2001:db8:1::1
# spoofed source owned by container 2 (so its kernel sends it; only the router decides)
k2 ip addr add 203.0.113.9/32 dev eth0;   k2 ip -6 addr add 2001:db8:ff::9/128 dev eth0 nodad
i nft -f - <<'EOF' || ne "internet counter table did not load"
table inet f2cnt {
	chain pre {
		type filter hook prerouting priority -300; policy accept;
		ip saddr 203.0.113.9 tcp dport 8443 counter comment "SP-4"
		ip6 saddr 2001:db8:ff::9 tcp dport 8443 counter comment "SP-6"
	}
}
EOF
# TCP echo servers on both targets (dual stack), 8443 and 8444
cat > "$WORK/srv.py" <<'EOF'
import socket, threading, sys
def serve(port):
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::", port)); s.listen(64)
    while True:
        c, _ = s.accept()
        threading.Thread(target=echo, args=(c,), daemon=True).start()
def echo(c):
    try:
        while True:
            d = c.recv(64)
            if not d: break
            c.sendall(d)
    except OSError: pass
    finally: c.close()
for p in (8443, 8444): threading.Thread(target=serve, args=(p,), daemon=True).start()
threading.Event().wait()
EOF
# cli.py <src> <dst> <port> [rounds] : connect from src, echo `rounds` times (0.2 s apart); rc 0 = every round echoed
cat > "$WORK/cli.py" <<'EOF'
import socket, sys, time
src, dst, port = sys.argv[1], sys.argv[2], int(sys.argv[3]); rounds = int(sys.argv[4]) if len(sys.argv) > 4 else 1
fam = socket.AF_INET6 if ":" in dst else socket.AF_INET
s = socket.socket(fam, socket.SOCK_STREAM); s.settimeout(1.5)
try:
    s.bind((src, 0)); s.connect((dst, port))
    for n in range(rounds):
        s.sendall(b"x");
        if s.recv(1) != b"x": sys.exit(1)
        if rounds > 1: time.sleep(0.2)
except OSError:
    sys.exit(1)
sys.exit(0)
EOF
i python3 "$WORK/srv.py" &
sleep 1
tcpc(){ local ns="$1"; shift; "$ns" python3 "$WORK/cli.py" "$@" >/dev/null 2>&1; }
pg(){ local ns="$1" fam="$2" src="$3" dst="$4"; "$ns" ping "-$fam" -c 2 -i 0.2 -W 1 -I "$src" "$dst" >/dev/null 2>&1; }
icnt(){ i nft list chain inet f2cnt pre 2>/dev/null | grep "comment \"$1\"" | grep -oE 'packets [0-9]+' | awk '{print $2}'; }
acnt(){ r nft list chain "$1" nftban forward 2>/dev/null | grep 'nftban:fwd:antispoof' | grep -oE 'packets [0-9]+' | awk '{print $2}'; }
spoof(){ local b a; b=$(icnt "SP-$1"); tcpc k2 "$2" "$3" 8443; a=$(icnt "SP-$1"); echo $(( ${a:-0} - ${b:-0} )); }
txp(){ r cat "/sys/class/net/$1/statistics/tx_packets"; }
fam_vars(){
    if [[ $1 == 4 ]]; then F=ip; C1=192.0.2.2; C2=192.0.2.66; D=203.0.113.250; D2=203.0.113.251; SP=203.0.113.9
    else F=ip6; C1=2001:db8:17::2; C2=2001:db8:17:1::2; D=2001:db8:ff::1; D2=2001:db8:ff::2; SP=2001:db8:ff::9; fi
}

# --- precondition P: no filter -> every probe connects, the spoofed source gets out ---------
for f in 4 6; do
    fam_vars $f
    tcpc k2 "$C2" "$D" 8443 && tcpc k2 "$C2" "$D" 8444 && tcpc k2 "$C2" "$D2" 8443 && pg k2 $f "$C2" "$D" \
        && tcpc k1 "$C1" "$D" 8443 && tcpc k1 "$C1" "$D" 8444 && pg k1 $f "$C1" "$D" || ne "P v$f a probe fails even without a filter"
    [[ "$(spoof $f "$SP" "$D")" -gt 0 ]] || ne "P v$f spoofed SYNs do not get out even without a filter (arm cannot discriminate)"
done
echo "  precondition: without a filter every probe connects and the spoofed source gets out (v4 + v6)"

# --- subject: the REAL render of the REAL template --------------------------------------
render(){ # <store lines...> -> $WORK/<name>.nft
    local name="$1"; shift
    mkdir -p "$WORK/$name/forward.d"; printf '%s\n' "$@" > "$WORK/$name/forward.d/forward.conf"
    env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK" NFTBAN_CONFIG_DIR="$WORK/$name" NFTBAN_LIB_DIR="$LIBDIR" \
        bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$WORK/$name.nft" \
        2>"$WORK/$name.err" || ne "render $name failed: $(sed -n 1p "$WORK/$name.err")"
}
BASE=('egress|docker0|t|d' 'uplink|eth0|t|d' 'uplink|eth1|t|d'
      'route|4|br-app0|any|any|203.0.113.250|tcp|8443|accept|t|d'
      'route|6|br-app0|any|any|2001:db8:ff::1|tcp|8443|accept|t|d')
DROPS=('route|4|docker0|any|any|any|tcp|8443|drop|t|d' 'route|6|docker0|any|any|any|tcp|8443|drop|t|d')
render pre "${BASE[@]}"
render full "${BASE[@]}" "${DROPS[@]}"
r nft -f "$WORK/pre.nft" 2>"$WORK/load.err" || ne "rendered ruleset (no drop rows) did not load: $(sed -n 1p "$WORK/load.err")"
grep -q "nftban:fwd:route:" "$WORK/full.nft" && ok "S0 the render carries the route rules" || no "S0 the render has no route rule (subject without S2)"

# --- D: a connection established before the drop row survives the reload -------------------
DPIDS=()
for f in 4 6; do
    fam_vars $f
    ( tcpc k1 "$C1" "$D" 8443 25; echo $? > "$WORK/d1.$f" ) &
    DPIDS+=($!)
done
sleep 1
# The rendered file replaces its own tables atomically (add + delete + define, template head),
# as a rebuild loads it; conntrack is not touched.
r nft -f "$WORK/full.nft" 2>"$WORK/reload.err" || ne "reload with the drop rows failed: $(sed -n 1p "$WORK/reload.err")"
wait "${DPIDS[@]}"   # not a bare wait: the echo server runs in the background too
for f in 4 6; do
    fam_vars $f
    [[ "$(cat "$WORK/d1.$f" 2>/dev/null)" == 0 ]] && ok "D1 v$f a connection established before the drop row keeps working after the reload (25 echoes over 5 s)" \
        || no "D1 v$f established connection broken by the reload" "rc=$(cat "$WORK/d1.$f" 2>/dev/null)"
    tcpc k1 "$C1" "$D" 8443 && no "D2 v$f a NEW connection for the dropped tuple got through" || ok "D2 v$f a new connection for the dropped tuple is dropped"
done

# --- per family --------------------------------------------------------------------------
for f in 4 6; do
    fam_vars $f
    echo "--- IPv$f ---"
    tcpc k2 "$C2" "$D" 8443 && ok "A1 v$f allowed tuple br-app0 -> $D tcp 8443 passes" || no "A1 v$f allowed tuple blocked"
    tcpc k2 "$C2" "$D" 8444 && no "A2 v$f other port 8444 got through" || ok "A2 v$f other port (8444) dropped"
    tcpc k2 "$C2" "$D2" 8443 && no "A3 v$f other destination got through" || ok "A3 v$f other destination ($D2) dropped"
    pg k2 $f "$C2" "$D" && no "A4 v$f icmp without a row got through" || ok "A4 v$f icmp (no row) dropped"
    tcpc k1 "$C1" "$D" 8443 && no "B1 v$f the drop row did NOT beat the legacy egress allow" || ok "B1 v$f drop row beats the legacy egress allow for tcp 8443 (owner N1)"
    tcpc k1 "$C1" "$D" 8444 && pg k1 $f "$C1" "$D" && ok "B2 v$f legacy egress allow still passes other tuples (tcp 8444, icmp)" || no "B2 v$f legacy egress narrowed beyond the drop row"
    a0=$(acnt $F); n=$(spoof $f "$SP" "$D"); a1=$(acnt $F)
    [[ $n -eq 0 && $(( ${a1:-0} - ${a0:-0} )) -ge 1 ]] && ok "C1 v$f spoofed source from br-app0: 0 SYNs got out, antispoof counter ${a0:-?} -> ${a1:-?}" \
        || no "C1 v$f spoof" "got out=$n antispoof ${a0:-none} -> ${a1:-none}"
    if [[ $f == 4 ]]; then r ip route add 203.0.113.250/32 via 198.51.100.130 dev eth1; else r ip -6 route add 2001:db8:ff::1/128 via 2001:db8:2::2 dev eth1; fi
    t0=$(txp eth1); tcpc k2 "$C2" "$D" 8443; rc=$?; t1=$(txp eth1)
    [[ $rc -eq 0 && $t1 -gt $t0 ]] && ok "E1 v$f allowed tuple leaves by the second uplink (eth1)" || no "E1 v$f second uplink" "rc=$rc tx $t0->$t1"
    if [[ $f == 4 ]]; then r ip route del 203.0.113.250/32; i ip route replace 192.0.2.0/24 via 198.51.100.129
    else r ip -6 route del 2001:db8:ff::1/128; i ip -6 route replace 2001:db8:17::/48 via 2001:db8:2::1; fi
    tcpc k2 "$C2" "$D" 8443 && ok "E2 v$f asymmetric: out by eth0, replies back by eth1" || no "E2 v$f asymmetric return blocked"
    if [[ $f == 4 ]]; then i ip route replace 192.0.2.0/24 via 198.51.100.1; else i ip -6 route replace 2001:db8:17::/48 via 2001:db8:1::1; fi
done

echo "--- host guard ---"
[[ "$(host_shape)" == "$H_SHAPE0" ]] && ok "H1 host ruleset shape unchanged" || no "H1 host ruleset shape CHANGED during the test"
[[ "$(host_sysctl)" == "$H_SYS0" ]] && ok "H2 host forwarding + rp_filter sysctls unchanged" || no "H2 host sysctls CHANGED"
cleanup
_left="$(ip netns list 2>/dev/null | grep -cE "^($NI|$NR|$N1|$N2)( |$)" || true)"
[[ "$_left" -eq 0 ]] && ok "H3 cleanup: test namespaces deleted" || no "H3 cleanup residue" "namespaces=$_left"

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
