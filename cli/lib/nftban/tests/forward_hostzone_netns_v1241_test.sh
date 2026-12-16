#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - unified forwarding S4: host destination (INPUT projection, netns, v4 + v6)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_hostzone_netns_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="v1.241 unified forwarding S4 in the kernel (32_ plan, owner decision 4 2026-12-15). Throwaway namespaces: wan (client W on uplink eth0), host H (bridge br-app0, listeners tcp 2222/2223/8080 and udp 5353 dual stack), container C on br-app0. H loads the ruleset rendered by the REAL _firewall_substitute_placeholders from the REAL template; the service ports (tcp 2222, 8080; udp 5353) are added to tcp_ports_in/udp_ports_in as a rebuild would. Precondition P without any filter: every probe connects. Per family: Z0 no zone, no host row: C reaches the service ports as any source (today's behaviour). Z1 zone ON, no row: C -> host 2222/8080 dropped (the hostzone-drop counter grows), W -> host 2222 still answered. Z2 zone + accept rows tcp 8080 and udp 5353: those answer, 2222 dropped. Z3 no zone + a host DROP row tcp 2222: C -> 2222 dropped, 8080 still answered, W -> 2222 answered. Z4 zone ON: a connection the host opens to C keeps working (replies return through ct). Z5 zone + accept 8080: a spoofed source from C is dropped by hostzone-antispoof (the accept row counter does not move). Z6 (IPv6) zone ON: C's neighbour cache flushed, C -> host 8080 (accept row) still works (neighbour discovery accepted before anti-spoof). Z7 zone + accept 8080: C in the ban set -> still answered (owner FINAL 2026-12-16, row 1294: internal networks get port/route policy only; the INPUT ban matches skip fwd_antispoof_ifaces). Z8 per-IP port access for C on 2223 answers without a zone and is dropped with the zone (cannot reopen). Z9 zone, no row: C in the whitelist -> answered (documented precedence). Z10 zone: ping from C dropped without an icmp row, answered with one. Z11 Docker userland-proxy hairpin: NOT_EXECUTED here (Docker VM). H1/H2 host guard. FWD_REF_ROOT=<tree> runs against another tree (negative control: on the S3 tree Z1/Z3 fail). Root + nftables + python3 required; lab only. Documentation addresses only; namespaces only, no host traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nftban_forward.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,ip,nft,ping,python3,mktemp,sleep"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="forward_hostzone_netns_v1241_test"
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
REPO="${FWD_REF_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIBDIR="$REPO/cli/lib/nftban"
TPL="$REPO/install/nftables/nftables.conf.tpl"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
ne(){ echo "  NOT_EXECUTED: $1"; echo "RESULT: NOT_EXECUTED"; exit 3; }

echo "=== v1.241 S4: host destination rows in the kernel (netns, v4 + v6) ==="
[[ -n "${FWD_REF_ROOT:-}" ]] && echo "  (reference tree: $REPO)"
[[ "$(id -u)" -eq 0 ]] || ne "requires root"
for b in nft ip ping python3; do command -v "$b" >/dev/null 2>&1 || ne "$b not available"; done
[[ -f "$LIBDIR/cli/cmd_firewall.sh" && -f "$TPL" ]] || ne "subject missing"

T="hz$$"; NW="${T}w"; NH="${T}h"; NC="${T}c"
WORK="$(mktemp -d)"
cleanup(){
    local n p
    for n in "$NW" "$NH" "$NC"; do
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
for n in "$NW" "$NH" "$NC"; do ip netns add "$n" || ne "cannot create namespace $n"; done
w(){ ip netns exec "$NW" "$@"; }
h(){ ip netns exec "$NH" "$@"; }
c(){ ip netns exec "$NC" "$@"; }

# --- topology -----------------------------------------------------------------
ip link add "${T}a" netns "$NH" type veth peer name "${T}A" netns "$NW"
h ip link set "${T}a" name eth0; w ip link set "${T}A" name eth0
h ip link add br-app0 type bridge
ip link add "${T}b" netns "$NH" type veth peer name "${T}B" netns "$NC"
h ip link set "${T}b" master br-app0; c ip link set "${T}B" name eth0
for n in w h c; do
    $n sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
    $n ip link set lo up
done
# rp_filter off on every H interface (the bridge was created before the defaults were set): the
# kernel's reverse-path filter would drop the Z5 spoofed source before the input hook, and the arm
# could not tell whether NFTBan's check drops it.
for d in eth0 br-app0 "${T}b"; do h ip link set "$d" up; h sysctl -qw "net.ipv4.conf.${d}.rp_filter=0" 2>/dev/null; done
w ip link set eth0 up; c ip link set eth0 up
h ip addr add 198.51.100.1/25 dev eth0;   h ip -6 addr add 2001:db8:1::1/64 dev eth0 nodad
h ip addr add 192.0.2.65/26 dev br-app0;  h ip -6 addr add 2001:db8:17:1::1/64 dev br-app0 nodad
w ip addr add 198.51.100.2/25 dev eth0;   w ip -6 addr add 2001:db8:1::2/64 dev eth0 nodad
c ip addr add 192.0.2.66/26 dev eth0;     c ip -6 addr add 2001:db8:17:1::2/64 dev eth0 nodad
c ip route add default via 192.0.2.65;    c ip -6 route add default via 2001:db8:17:1::1
c ip addr add 203.0.113.9/32 dev eth0;    c ip -6 addr add 2001:db8:ff::9/128 dev eth0 nodad   # spoof sources (Z5)

cat > "$WORK/srv.py" <<'EOF'
import socket, threading
def tcp(port):
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::", port)); s.listen(64)
    while True:
        k, _ = s.accept()
        try:
            d = k.recv(8)
            if d: k.sendall(d)
        except OSError: pass
        finally: k.close()
def udp(port):
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("::", port))
    while True:
        d, a = s.recvfrom(64); s.sendto(d, a)
import sys
ports = [int(p) for p in sys.argv[1:]]
for p in ports:
    threading.Thread(target=tcp, args=(p,), daemon=True).start()
threading.Thread(target=udp, args=(5353,), daemon=True).start()
threading.Event().wait()
EOF
cat > "$WORK/cli.py" <<'EOF'
import socket, sys
proto, src, dst, port = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
fam = socket.AF_INET6 if ":" in dst else socket.AF_INET
s = socket.socket(fam, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM); s.settimeout(1.5)
try:
    s.bind((src, 0))
    if proto == "tcp":
        s.connect((dst, port)); s.sendall(b"x"); ok = s.recv(1) == b"x"
    else:
        s.sendto(b"x", (dst, port)); ok = s.recvfrom(8)[0] == b"x"
except OSError:
    sys.exit(1)
sys.exit(0 if ok else 1)
EOF
h python3 "$WORK/srv.py" 2222 2223 8080 &
c python3 "$WORK/srv.py" 9000 &
sleep 1
pr(){ local ns="$1"; shift; "$ns" python3 "$WORK/cli.py" "$@" >/dev/null 2>&1; }
pg(){ local ns="$1" fam="$2" src="$3" dst="$4"; "$ns" ping "-$fam" -c 2 -i 0.2 -W 1 -I "$src" "$dst" >/dev/null 2>&1; }
fam_vars(){
    if [[ $1 == 4 ]]; then F=ip; HB=192.0.2.65; HW=198.51.100.1; CA=192.0.2.66; WA=198.51.100.2; SP=203.0.113.9; SFX=ipv4
    else F=ip6; HB=2001:db8:17:1::1; HW=2001:db8:1::1; CA=2001:db8:17:1::2; WA=2001:db8:1::2; SP=2001:db8:ff::9; SFX=ipv6; fi
}
# cnt <family> <comment> : packets of the first rule with that comment in fwd_hostzone
cnt(){ h nft list chain "$1" nftban fwd_hostzone 2>/dev/null | grep -F "comment \"$2" | grep -oE 'packets [0-9]+' | awk 'NR==1{print $2}'; }

# --- precondition P -----------------------------------------------------------------
for f in 4 6; do
    fam_vars $f
    pr c tcp "$CA" "$HB" 2222 && pr c tcp "$CA" "$HB" 8080 && pr c udp "$CA" "$HB" 5353 && pr w tcp "$WA" "$HW" 2222 \
        && pr h tcp "$HB" "$CA" 9000 && pg c $f "$CA" "$HB" || ne "P v$f a probe fails even without a filter"
done
echo "  precondition: without a filter every probe connects (v4 + v6)"

# --- subject: the REAL render of the REAL template --------------------------------------
load(){ # <name> <store lines...> : render, load into H (replaces the nftban tables), add service ports
    local name="$1"; shift
    mkdir -p "$WORK/$name/forward.d"; printf '%s\n' "$@" > "$WORK/$name/forward.d/forward.conf"
    env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK" NFTBAN_CONFIG_DIR="$WORK/$name" NFTBAN_LIB_DIR="$LIBDIR" \
        bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$WORK/$name.nft" \
        2>"$WORK/$name.err" || ne "render $name failed: $(sed -n 1p "$WORK/$name.err")"
    h nft -f "$WORK/$name.nft" 2>"$WORK/$name.load" || ne "render $name did not load: $(sed -n 1p "$WORK/$name.load")"
    local fm
    for fm in ip ip6; do
        h nft add element "$fm" nftban tcp_ports_in '{ 2222, 8080 }' && h nft add element "$fm" nftban udp_ports_in '{ 5353 }' \
            || ne "cannot add the service ports ($fm)"
    done
}
UP='uplink|eth0|t|d'; ZN='hostzone|br-app0|t|d'
A8=('route|4|br-app0|any|host|any|tcp|8080|accept|t|d' 'route|6|br-app0|any|host|any|tcp|8080|accept|t|d')
A53=('route|4|br-app0|any|host|any|udp|5353|accept|t|d' 'route|6|br-app0|any|host|any|udp|5353|accept|t|d')

load z0 "$UP"
for f in 4 6; do
    fam_vars $f
    pr c tcp "$CA" "$HB" 2222 && pr c tcp "$CA" "$HB" 8080 && pr w tcp "$WA" "$HW" 2222 \
        && ok "Z0 v$f no zone, no host row: the container reaches the service ports like any source (today's behaviour)" || no "Z0 v$f baseline"
    h nft add element $F nftban "port_allow_tcp_$SFX" "{ $CA . 2223 }"
    pr c tcp "$CA" "$HB" 2223 && ok "Z8a v$f no zone: per-IP port access for the container on 2223 answers" || no "Z8a v$f per-IP access without a zone"
done

load z1 "$UP" "$ZN"
grep -q 'chain fwd_hostzone' "$WORK/z1.nft" || no "S0 the render has no fwd_hostzone chain (subject without S4)"
for f in 4 6; do
    fam_vars $f
    d0=$(cnt $F nftban:fwd:hostzone-drop)
    pr c tcp "$CA" "$HB" 2222; r1=$?; pr c tcp "$CA" "$HB" 8080; r2=$?; d1=$(cnt $F nftban:fwd:hostzone-drop)
    [[ $r1 -ne 0 && $r2 -ne 0 && ${d1:-0} -gt ${d0:-0} ]] && pr w tcp "$WA" "$HW" 2222 \
        && ok "Z1 v$f zone ON, no row: container -> host 2222/8080 dropped (hostzone-drop ${d0:-?} -> ${d1:-?}); wan -> host 2222 still answered" \
        || no "Z1 v$f zone" "2222 rc=$r1 8080 rc=$r2 drop ${d0:-none}->${d1:-none}"
    pr h tcp "$HB" "$CA" 9000 && ok "Z4 v$f zone ON: a connection the host opens to the container works (replies return through ct)" || no "Z4 v$f host -> container"
    h nft add element $F nftban "port_allow_tcp_$SFX" "{ $CA . 2223 }"
    pr c tcp "$CA" "$HB" 2223 && no "Z8 v$f per-IP port access reopened a port the zone closes" || ok "Z8 v$f zone ON: per-IP port access for the container on 2223 does not reopen it"
    h nft add element $F nftban "whitelist_$SFX" "{ $CA }"
    pr c tcp "$CA" "$HB" 2222 && ok "Z9 v$f a whitelisted container address is accepted before the zone (documented precedence)" || no "Z9 v$f whitelist precedence"
    h nft delete element $F nftban "whitelist_$SFX" "{ $CA }"
    pg c $f "$CA" "$HB" && no "Z10a v$f ping from the container answered without an icmp row" || ok "Z10a v$f zone ON: ping from the container dropped without an icmp row"
done

load z2 "$UP" "$ZN" "${A8[@]}" "${A53[@]}" 'route|4|br-app0|any|host|any|icmp|any|accept|t|d' 'route|6|br-app0|any|host|any|icmp|any|accept|t|d'
for f in 4 6; do
    fam_vars $f
    pr c tcp "$CA" "$HB" 8080 && pr c udp "$CA" "$HB" 5353 && ! pr c tcp "$CA" "$HB" 2222 \
        && ok "Z2 v$f zone + accept rows: tcp 8080 and udp 5353 answer, 2222 dropped" || no "Z2 v$f accept rows"
    pg c $f "$CA" "$HB" && ok "Z10b v$f zone + icmp row: ping from the container answered" || no "Z10b v$f icmp row"
    a0=$(cnt $F "nftban:fwd:route:"); s0=$(cnt $F nftban:fwd:hostzone-antispoof)
    pr c tcp "$SP" "$HB" 8080; s1=$(cnt $F nftban:fwd:hostzone-antispoof)
    [[ ${s1:-0} -gt ${s0:-0} ]] && ok "Z5 v$f spoofed source from the container: dropped by hostzone-antispoof (${s0:-?} -> ${s1:-?})" \
        || no "Z5 v$f spoof" "antispoof ${s0:-none} -> ${s1:-none} route ${a0:-none}"
    if [[ $f == 6 ]]; then
        c ip -6 neigh flush dev eth0; h ip -6 neigh flush dev br-app0
        pr c tcp "$CA" "$HB" 8080 && ok "Z6 v6 zone ON: neighbour caches flushed, the container still reaches the host (ND accepted before anti-spoof)" || no "Z6 v6 neighbour discovery"
    fi
    # Owner FINAL 2026-12-16 (row 1294): internal networks get port/route ALLOW/DROP only, no IP
    # bans; the INPUT ban matches skip fwd_antispoof_ifaces (br-app0 here). A ban-set element on the
    # container no longer decides; the zone's rows do (Z3 shows a host DROP row cutting it).
    h nft add element $F nftban "blacklist_$SFX" "{ $CA }"
    pr c tcp "$CA" "$HB" 8080 && ok "Z7 v$f internal network: a ban-set element on the container does not decide, the zone's accept row does" || no "Z7 v$f a ban-set element on the container still cut the zone's accept row"
    h nft delete element $F nftban "blacklist_$SFX" "{ $CA }"
done

load z3 "$UP" 'route|4|br-app0|any|host|any|tcp|2222|drop|t|d' 'route|6|br-app0|any|host|any|tcp|2222|drop|t|d'
for f in 4 6; do
    fam_vars $f
    ! pr c tcp "$CA" "$HB" 2222 && pr c tcp "$CA" "$HB" 8080 && pr w tcp "$WA" "$HW" 2222 \
        && ok "Z3 v$f no zone + host DROP row tcp 2222: container -> 2222 dropped, 8080 still answered, wan -> 2222 answered" || no "Z3 v$f host drop row"
done
echo "  NOT_EXECUTED: Z11 Docker userland-proxy hairpin (container -> host-ip:published port via docker-proxy): Docker VM arm"

echo "--- host guard ---"
[[ "$(host_shape)" == "$H_SHAPE0" ]] && ok "H1 host ruleset shape unchanged" || no "H1 host ruleset shape CHANGED during the test"
[[ "$(host_sysctl)" == "$H_SYS0" ]] && ok "H2 host forwarding + rp_filter sysctls unchanged" || no "H2 host sysctls CHANGED"
cleanup
echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
