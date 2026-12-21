#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - whitelist scope, INPUT vs FORWARD, at packet level (netns, v4 + v6)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="whitelist_scope_netns_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 owner item: the whitelist means different things on INPUT and FORWARD; preserve it, prove it with packets and kernel counters. Throwaway namespaces (same topology and helpers as forward_hostzone_netns_v1241_test): wan W on uplink eth0, host H (bridge br-app0, forwarding on, listeners tcp 2222 (service port) and 2223 (closed)), container C on br-app0 (listeners tcp 9000/9001), W listens tcp 9100/9101 for C. H loads the ruleset rendered by the REAL _firewall_substitute_placeholders from the REAL template; store: uplink eth0, egress br-app0, route rows (in any -> br-app0) tcp 9000 accept and tcp 9001 drop, route row br-app0 -> any tcp 9101 drop. Per family, asserted with the named counters input_whitelist_accept / input_blacklist_drop and the forward rule counters nftban:fwd:ban / nftban:fwd:route:<id>:<label> (never CLI output): (a) W whitelisted -> host closed port 2223 is ACCEPTED (input_whitelist_accept grows; control: W not whitelisted -> 2223 refused). (b) W whitelisted AND in the ban set: input -> accepted (whitelist counter grows, input_blacklist_drop does not); forward W -> C 9000 (accept row) passes and nftban:fwd:ban does not grow; forward W -> C 9001 is still denied by the drop row (its counter grows). (c) W banned, not whitelisted: input -> host service port 2222 dropped (input_blacklist_drop grows); forward W -> C 9000 dropped (nftban:fwd:ban grows, the accept row does not). (d) C (internal interface br-app0) in the ban set: input -> host 2222 answered and input_blacklist_drop does not grow; forward C -> W 9100 (egress) passes and nftban:fwd:ban does not grow; C -> W 9101 denied by its route drop row (counter grows): port/route policy only. H1/H2 host guard. Root + nftables + python3 required; lab only. Documentation addresses only; namespaces only, no host traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nftban_forward.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,ip,nft,python3,mktemp,sleep"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:ta.id="whitelist_scope_netns_v1241_test"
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

echo "=== v1.241 whitelist scope: INPUT accept vs FORWARD ban exemption (netns, v4 + v6) ==="
[[ "$(id -u)" -eq 0 ]] || ne "requires root"
for b in nft ip python3; do command -v "$b" >/dev/null 2>&1 || ne "$b not available"; done
[[ -f "$LIBDIR/cli/cmd_firewall.sh" && -f "$TPL" ]] || ne "subject missing"

T="wl$$"; NW="${T}w"; NH="${T}h"; NC="${T}c"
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

# --- topology (forward_hostzone_netns_v1241_test, plus forwarding on H) ----------------------
ip link add "${T}a" netns "$NH" type veth peer name "${T}A" netns "$NW"
h ip link set "${T}a" name eth0; w ip link set "${T}A" name eth0
h ip link add br-app0 type bridge
ip link add "${T}b" netns "$NH" type veth peer name "${T}B" netns "$NC"
h ip link set "${T}b" master br-app0; c ip link set "${T}B" name eth0
for n in w h c; do
    $n sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
    $n ip link set lo up
done
h sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
for d in eth0 br-app0 "${T}b"; do h ip link set "$d" up; h sysctl -qw "net.ipv4.conf.${d}.rp_filter=0" 2>/dev/null; done
w ip link set eth0 up; c ip link set eth0 up
h ip addr add 198.51.100.1/25 dev eth0;   h ip -6 addr add 2001:db8:1::1/64 dev eth0 nodad
h ip addr add 192.0.2.65/26 dev br-app0;  h ip -6 addr add 2001:db8:17:1::1/64 dev br-app0 nodad
w ip addr add 198.51.100.2/25 dev eth0;   w ip -6 addr add 2001:db8:1::2/64 dev eth0 nodad
c ip addr add 192.0.2.66/26 dev eth0;     c ip -6 addr add 2001:db8:17:1::2/64 dev eth0 nodad
c ip route add default via 192.0.2.65;    c ip -6 route add default via 2001:db8:17:1::1
w ip route add 192.0.2.64/26 via 198.51.100.1; w ip -6 route add 2001:db8:17:1::/64 via 2001:db8:1::1

cat > "$WORK/srv.py" <<'EOF'
import socket, threading, sys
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
for p in sys.argv[1:]:
    threading.Thread(target=tcp, args=(int(p),), daemon=True).start()
threading.Event().wait()
EOF
cat > "$WORK/cli.py" <<'EOF'
import socket, sys
src, dst, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
fam = socket.AF_INET6 if ":" in dst else socket.AF_INET
s = socket.socket(fam, socket.SOCK_STREAM); s.settimeout(1.5)
try:
    s.bind((src, 0)); s.connect((dst, port)); s.sendall(b"x"); ok = s.recv(1) == b"x"
except OSError:
    sys.exit(1)
sys.exit(0 if ok else 1)
EOF
h python3 "$WORK/srv.py" 2222 2223 & disown
c python3 "$WORK/srv.py" 9000 9001 & disown
w python3 "$WORK/srv.py" 9100 9101 & disown
sleep 1
pr(){ local ns="$1"; shift; "$ns" python3 "$WORK/cli.py" "$@" >/dev/null 2>&1; }
BAN='comment "nftban:fwd:ban"'
fam_vars(){
    if [[ $1 == 4 ]]; then F=ip; HW=198.51.100.1; HB=192.0.2.65; CA=192.0.2.66; WA=198.51.100.2; SFX=ipv4
    else F=ip6; HW=2001:db8:1::1; HB=2001:db8:17:1::1; CA=2001:db8:17:1::2; WA=2001:db8:1::2; SFX=ipv6; fi
}
# named counter (input chain) and forward rule counter by comment
ncnt(){ h nft list counter "$1" nftban "$2" 2>/dev/null | grep -oE 'packets [0-9]+' | awk 'NR==1{print $2}'; }
fcnt(){ h nft list chain "$1" nftban forward 2>/dev/null | grep -F -- "$2" | grep -oE 'packets [0-9]+' | awk 'NR==1{print $2}'; }
up(){ [[ ${2:-0} -gt ${1:-0} ]]; }   # <before> <after> : the counter grew

# --- precondition P: without a filter every probe connects ------------------------------------
for f in 4 6; do
    fam_vars $f
    pr w "$WA" "$HW" 2222 && pr w "$WA" "$HW" 2223 && pr w "$WA" "$CA" 9000 && pr w "$WA" "$CA" 9001 \
        && pr c "$CA" "$HB" 2222 && pr c "$CA" "$WA" 9100 && pr c "$CA" "$WA" 9101 || ne "P v$f a probe fails even without a filter"
done
echo "  precondition: without a filter every probe connects (v4 + v6)"

# --- subject: the REAL render of the REAL template --------------------------------------------
mkdir -p "$WORK/s/forward.d"
printf '%s\n' 'uplink|eth0|t|d' 'egress|br-app0|t|d' \
    'route|4|any|any|br-app0|any|tcp|9000|accept|t|d|wl-acc' 'route|6|any|any|br-app0|any|tcp|9000|accept|t|d|wl-acc' \
    'route|4|any|any|br-app0|any|tcp|9001|drop|t|d|wl-deny' 'route|6|any|any|br-app0|any|tcp|9001|drop|t|d|wl-deny' \
    'route|4|br-app0|any|any|any|tcp|9101|drop|t|d|int-deny' 'route|6|br-app0|any|any|any|tcp|9101|drop|t|d|int-deny' \
    > "$WORK/s/forward.d/forward.conf"
env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK" NFTBAN_CONFIG_DIR="$WORK/s" NFTBAN_LIB_DIR="$LIBDIR" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$WORK/s.nft" \
    2>"$WORK/s.err" || ne "render failed: $(sed -n 1p "$WORK/s.err")"
h nft -f "$WORK/s.nft" 2>"$WORK/s.load" || ne "render did not load: $(sed -n 1p "$WORK/s.load")"
for fm in ip ip6; do h nft add element "$fm" nftban tcp_ports_in '{ 2222 }' || ne "cannot add the service port ($fm)"; done

for f in 4 6; do
    fam_vars $f
    wl(){ h nft "$1" element $F nftban "whitelist_$SFX" "{ $2 }"; }
    bl(){ h nft "$1" element $F nftban "blacklist_$SFX" "{ $2 }"; }
    # (a) whitelisted source -> closed host port: accepted (input accept is before the ports)
    pr w "$WA" "$HW" 2223 && no "a0 v$f control: a non-whitelisted source reached the closed port 2223" || ok "a0 v$f control: closed host port 2223 refused for a non-whitelisted source"
    wl add "$WA"
    a0=$(ncnt $F input_whitelist_accept); pr w "$WA" "$HW" 2223; r=$?; a1=$(ncnt $F input_whitelist_accept)
    [[ $r -eq 0 ]] && up "$a0" "$a1" && ok "a v$f whitelisted source -> closed host port 2223 ACCEPTED (input_whitelist_accept $a0 -> $a1)" \
        || no "a v$f whitelist on input" "rc=$r counter ${a0:-none} -> ${a1:-none}"
    # (b) whitelisted AND banned
    bl add "$WA"
    a0=$(ncnt $F input_whitelist_accept); d0=$(ncnt $F input_blacklist_drop)
    pr w "$WA" "$HW" 2222; r=$?; a1=$(ncnt $F input_whitelist_accept); d1=$(ncnt $F input_blacklist_drop)
    [[ $r -eq 0 ]] && up "$a0" "$a1" && [[ "$d0" == "$d1" ]] \
        && ok "b-in v$f whitelisted + banned -> input accepted (input_whitelist_accept $a0 -> $a1; input_blacklist_drop unchanged $d0)" \
        || no "b-in v$f" "rc=$r wl ${a0:-none}->${a1:-none} drop ${d0:-none}->${d1:-none}"
    b0=$(fcnt $F "$BAN"); k0=$(fcnt $F ":wl-acc\"")
    pr w "$WA" "$CA" 9000; r=$?; b1=$(fcnt $F "$BAN"); k1=$(fcnt $F ":wl-acc\"")
    [[ $r -eq 0 && "$b0" == "$b1" ]] && up "$k0" "$k1" \
        && ok "b-fwd v$f whitelisted + banned -> forward to C 9000 passes by its accept row ($k0 -> $k1); nftban:fwd:ban unchanged ($b0)" \
        || no "b-fwd v$f exemption" "rc=$r ban ${b0:-none}->${b1:-none} accept ${k0:-none}->${k1:-none}"
    x0=$(fcnt $F ":wl-deny\""); pr w "$WA" "$CA" 9001; r=$?; x1=$(fcnt $F ":wl-deny\"")
    [[ $r -ne 0 ]] && up "$x0" "$x1" \
        && ok "b-deny v$f whitelisted + banned -> forward to C 9001 still DENIED by its route drop row ($x0 -> $x1)" \
        || no "b-deny v$f the forward drop row did not deny it" "rc=$r drop row ${x0:-none}->${x1:-none}"
    # (c) banned, not whitelisted
    wl delete "$WA"
    d0=$(ncnt $F input_blacklist_drop); pr w "$WA" "$HW" 2222; r=$?; d1=$(ncnt $F input_blacklist_drop)
    [[ $r -ne 0 ]] && up "$d0" "$d1" && ok "c-in v$f banned source -> host service port 2222 DROPPED (input_blacklist_drop $d0 -> $d1)" \
        || no "c-in v$f" "rc=$r drop ${d0:-none}->${d1:-none}"
    b0=$(fcnt $F "$BAN"); k0=$(fcnt $F ":wl-acc\"")
    pr w "$WA" "$CA" 9000; r=$?; b1=$(fcnt $F "$BAN"); k1=$(fcnt $F ":wl-acc\"")
    [[ $r -ne 0 && "$k0" == "$k1" ]] && up "$b0" "$b1" \
        && ok "c-fwd v$f banned source -> forward to C 9000 DROPPED by nftban:fwd:ban ($b0 -> $b1) before its accept row" \
        || no "c-fwd v$f" "rc=$r ban ${b0:-none}->${b1:-none} accept ${k0:-none}->${k1:-none}"
    bl delete "$WA"
    # (d) internal-interface source in the ban set: no ban, port/route policy only
    bl add "$CA"
    d0=$(ncnt $F input_blacklist_drop); pr c "$CA" "$HB" 2222; r=$?; d1=$(ncnt $F input_blacklist_drop)
    [[ $r -eq 0 && "$d0" == "$d1" ]] && ok "d-in v$f internal source in the ban set -> host 2222 answered (input_blacklist_drop unchanged $d0)" \
        || no "d-in v$f" "rc=$r drop ${d0:-none}->${d1:-none}"
    b0=$(fcnt $F "$BAN"); pr c "$CA" "$WA" 9100; r=$?; b1=$(fcnt $F "$BAN")
    [[ $r -eq 0 && "$b0" == "$b1" ]] && ok "d-fwd v$f internal source in the ban set -> forward C -> W 9100 (egress) passes; nftban:fwd:ban unchanged ($b0)" \
        || no "d-fwd v$f" "rc=$r ban ${b0:-none}->${b1:-none}"
    x0=$(fcnt $F ":int-deny\""); pr c "$CA" "$WA" 9101; r=$?; x1=$(fcnt $F ":int-deny\"")
    [[ $r -ne 0 ]] && up "$x0" "$x1" && ok "d-deny v$f internal source -> W 9101 denied by its route drop row ($x0 -> $x1): port/route policy decides" \
        || no "d-deny v$f" "rc=$r drop row ${x0:-none}->${x1:-none}"
    bl delete "$CA"
done

echo "--- host guard ---"
[[ "$(host_shape)" == "$H_SHAPE0" ]] && ok "H1 host ruleset shape unchanged" || no "H1 host ruleset shape CHANGED during the test"
[[ "$(host_sysctl)" == "$H_SYS0" ]] && ok "H2 host forwarding + rp_filter sysctls unchanged" || no "H2 host sysctls CHANGED"
cleanup
echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
