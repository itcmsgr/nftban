#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - source-install whitelist seed: spoofed host IPv6 not accepted from WAN (netns)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="whitelist_seed_spoof_netns_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 RC1 blocker (owner GO 2026-12-20). The source-install seed (internal/installer/safety/whitelist.go) writes every interface address into 99-manual.conf as '<ip>   # Interface <if> IP (auto-detected)'. As a trusted entry, a WAN-side packet spoofing the host's IPv6 or a Docker bridge's IPv6 gateway was accepted on INPUT before every ban, limit and port rule (the kernel drops a local IPv4 source itself; NFTBan's fib anti-spoof covers only fwd_antispoof_ifaces). Fix: the seed's exact comment is ownership-only (self-ban protection, no INPUT accept), in both twins. Throwaway namespaces (same harness as whitelist_scope_netns_v1241_test): WAN W, host H (eth0 uplink, bridge docker0 with 172.17.0.1/16 and 2001:db8:17::1/64, listener on closed tcp 2223). H loads the REAL render of the REAL template; the seeded 99-manual.conf (two seed lines + one operator IPv6 line) is projected into whitelist_ipv4/6 through the REAL classifier nftban_whitelist_line_is_ownership_only, as every set writer does (Go twin pinned by internal/whitelist/loader_ownership_v1238_2_test). Assertions by counters (prerouting observer, input_whitelist_accept, total_input_drop): S1 IPv6 spoof = bridge gateway: reaches INPUT and is dropped by the closed-port policy, input_whitelist_accept unchanged. S2 IPv4 spoof = docker0 gateway: never reaches INPUT (kernel), unchanged. S3 operator-whitelisted IPv6 source: accepted by the whitelist. S0 classifier: seed lines ownership-only, operator line trusted. FWD_REF_ROOT=<tree> runs against another tree (on the pre-fix tree S0 and S1 fail). Root + nftables + python3 required; lab only. Documentation addresses only; namespaces only, no host traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nft_ipc.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,ip,nft,python3,mktemp,sleep,ping"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:ta.id="whitelist_seed_spoof_netns_v1241_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist"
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

echo "=== v1.241 seed spoof: a spoofed host IPv6 from 99-manual.conf's seed is not accepted (netns) ==="
[[ -n "${FWD_REF_ROOT:-}" ]] && echo "  (reference tree: $REPO)"
[[ "$(id -u)" -eq 0 ]] || ne "requires root"
for b in nft ip python3 ping; do command -v "$b" >/dev/null 2>&1 || ne "$b not available"; done
[[ -f "$LIBDIR/cli/cmd_firewall.sh" && -f "$LIBDIR/lib/nft_ipc.sh" && -f "$TPL" ]] || ne "subject missing"

T="ws$$"; NW="${T}w"; NH="${T}h"
WORK="$(mktemp -d)"
cleanup(){
    local n p
    for n in "$NW" "$NH"; do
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
H_SHAPE0="$(host_shape)"
for n in "$NW" "$NH"; do ip netns add "$n" || ne "cannot create namespace $n"; done
w(){ ip netns exec "$NW" "$@"; }
h(){ ip netns exec "$NH" "$@"; }

ip link add "${T}a" netns "$NH" type veth peer name "${T}A" netns "$NW"
h ip link set "${T}a" name eth0; w ip link set "${T}A" name eth0
h ip link add docker0 type bridge
for n in w h; do
    $n sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
    $n ip link set lo up
done
for d in eth0 docker0; do h ip link set "$d" up; h sysctl -qw "net.ipv4.conf.${d}.rp_filter=0"; done
w ip link set eth0 up
h ip addr add 198.51.100.1/25 dev eth0;  h ip -6 addr add 2001:db8:1::1/64 dev eth0 nodad
h ip addr add 172.17.0.1/16 dev docker0; h ip -6 addr add 2001:db8:17::1/64 dev docker0 nodad
w ip addr add 198.51.100.2/25 dev eth0;  w ip -6 addr add 2001:db8:1::2/64 dev eth0 nodad
# W owns the spoofed sources locally so it can bind them; 2001:db8:ff::88 is the operator's address
w ip addr add 172.17.0.1/32 dev lo; w ip -6 addr add 2001:db8:17::1/128 dev lo nodad
w ip -6 addr add 2001:db8:ff::88/128 dev lo nodad
w ip route add default via 198.51.100.1; w ip -6 route add default via 2001:db8:1::1

cat > "$WORK/srv.py" <<'EOF'
import socket, threading
s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::", 2223)); s.listen(64)
threading.Event().wait()
EOF
cat > "$WORK/syn.py" <<'EOF'
import socket, sys
src, dst = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_INET6 if ":" in dst else socket.AF_INET, socket.SOCK_STREAM); s.settimeout(1.2)
try:
    s.bind((src, 0)); s.connect((dst, 2223))
except OSError:
    pass
EOF
h python3 "$WORK/srv.py" & disown
sleep 0.5
w ping -c1 -W1 198.51.100.1 >/dev/null 2>&1; w ping -6 -c1 -W1 2001:db8:1::1 >/dev/null 2>&1

# --- subject: the REAL render of the REAL template --------------------------------------------
mkdir -p "$WORK/c/whitelist.d"
env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK" NFTBAN_CONFIG_DIR="$WORK/c" NFTBAN_LIB_DIR="$LIBDIR" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$WORK/r.nft" \
    2>"$WORK/r.err" || ne "render failed: $(sed -n 1p "$WORK/r.err")"
h nft -f "$WORK/r.nft" 2>"$WORK/r.load" || ne "render did not load: $(sed -n 1p "$WORK/r.load")"

# --- the seeded 99-manual.conf, exactly as the seed writes it ("%s   # %s") ---------------------
cat > "$WORK/c/whitelist.d/99-manual.conf" <<'EOF'
172.17.0.1   # Interface docker0 IP (auto-detected)
2001:db8:17::1   # Interface docker0 IP (auto-detected)
2001:db8:ff::88   # ops
EOF
# projection through the REAL classifier (lib/nft_ipc.sh), as every set writer does
cls(){ env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$LIBDIR" bash -c '
    source "$1/lib/nft_ipc.sh" >/dev/null 2>&1
    declare -F nftban_whitelist_line_is_ownership_only >/dev/null || { echo absent; exit 0; }
    nftban_whitelist_line_is_ownership_only 99-manual.conf "$2" "" && echo own || echo trust' _ "$LIBDIR" "$1"; }
declare -A CLS=()
while IFS= read -r line; do
    ip="${line%%[[:space:]]*}"; CLS[$ip]=$(cls "$line")
    [[ "${CLS[$ip]}" == trust ]] || continue
    if [[ "$ip" == *:* ]]; then h nft add element ip6 nftban whitelist_ipv6 "{ $ip }"; else h nft add element ip nftban whitelist_ipv4 "{ $ip }"; fi
done < "$WORK/c/whitelist.d/99-manual.conf"
[[ "${CLS[2001:db8:17::1]}" == own && "${CLS[172.17.0.1]}" == own && "${CLS[2001:db8:ff::88]}" == trust ]] \
    && ok "S0 classifier: the seed's interface lines are ownership-only, the operator line stays trusted" \
    || no "S0 classifier" "172.17.0.1=${CLS[172.17.0.1]} 2001:db8:17::1=${CLS[2001:db8:17::1]} 2001:db8:ff::88=${CLS[2001:db8:ff::88]}"

h nft -f - <<'EOF' || ne "observer table did not load"
table inet f2obs {
  chain pre {
    type filter hook prerouting priority -300; policy accept;
    tcp dport 2223 ip saddr 172.17.0.1 counter comment "P4-gw"
    tcp dport 2223 ip6 saddr 2001:db8:17::1 counter comment "P6-gw"
    tcp dport 2223 ip6 saddr 2001:db8:ff::88 counter comment "P6-op"
  }
}
EOF
pc(){ h nft list chain inet f2obs pre | grep "comment \"$1\"" | grep -oE 'packets [0-9]+' | awk '{print $2}'; }
nc(){ h nft list counter "$1" nftban "$2" | grep -oE 'packets [0-9]+' | awk '{print $2}'; }
probe(){ # <fam> <src> <dst> <obs> -> sets P0 P1 A0 A1 D0 D1
    P0=$(pc "$4"); A0=$(nc "$1" input_whitelist_accept); D0=$(nc "$1" total_input_drop)
    w python3 "$WORK/syn.py" "$2" "$3"
    P1=$(pc "$4"); A1=$(nc "$1" input_whitelist_accept); D1=$(nc "$1" total_input_drop)
}
probe ip6 2001:db8:17::1 2001:db8:1::1 P6-gw
[[ ${P1:-0} -gt ${P0:-0} && "$A1" == "$A0" && ${D1:-0} -gt ${D0:-0} ]] \
    && ok "S1 IPv6 spoof = bridge gateway: reaches INPUT, dropped by the closed-port policy (whitelist_accept unchanged $A0; total_input_drop $D0 -> $D1)" \
    || no "S1 IPv6 spoofed host address" "prerouting ${P0:-?}->${P1:-?} whitelist_accept ${A0:-?}->${A1:-?} total_input_drop ${D0:-?}->${D1:-?}"
probe ip 172.17.0.1 198.51.100.1 P4-gw
[[ ${P1:-0} -gt ${P0:-0} && "$A1" == "$A0" && "$D1" == "$D0" ]] \
    && ok "S2 IPv4 spoof = docker0 gateway: received, never reaches INPUT (kernel), unchanged" \
    || no "S2 IPv4 spoof" "prerouting ${P0:-?}->${P1:-?} whitelist_accept ${A0:-?}->${A1:-?} total_input_drop ${D0:-?}->${D1:-?}"
probe ip6 2001:db8:ff::88 2001:db8:1::1 P6-op
[[ ${A1:-0} -gt ${A0:-0} ]] \
    && ok "S3 operator-whitelisted IPv6 source: accepted by the whitelist ($A0 -> $A1)" \
    || no "S3 operator whitelist" "whitelist_accept ${A0:-?}->${A1:-?}"

echo "--- host guard ---"
[[ "$(host_shape)" == "$H_SHAPE0" ]] && ok "H1 host ruleset shape unchanged" || no "H1 host ruleset shape CHANGED during the test"
cleanup
echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
