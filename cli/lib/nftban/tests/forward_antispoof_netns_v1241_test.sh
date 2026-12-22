#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - forward anti-spoofing for allowed bridges, in the kernel (netns, v4 + v6)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_antispoof_netns_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="BUG-FORWARD-CONTAINER-EGRESS-SOURCE-SPOOFING (v1.241). The egress accept matched only iifname/oifname, so a container on an allowed bridge could send with ANY source address (lab f2-u2604: 3/3 spoofed IPv4 packets left the uplink under rp_filter=2; IPv6 has no rp_filter). Fix: `iifname @fwd_egress_ifaces fib saddr . iif oif missing drop` before the egress accept. Throwaway namespaces: internet (two links: uplink A eth0, uplink B eth1; target 203.0.113.250 / 2001:db8:ff::1), router (bridges docker0 192.0.2.0/26 + br-0123456789ab 192.0.2.64/26, both allowed; uplinks eth0+eth1 stored), container 1 (docker0) with a routed subnet 192.0.2.192/27 behind it, container 2 (br-...). The router loads the ruleset rendered by the REAL _firewall_substitute_placeholders from the REAL template. Router rp_filter=0, so the nft rule alone is tested. Precondition P: without any filter every legitimate path works AND every spoofed source reaches the internet (each arm can discriminate). Per family: L1 container -> internet; L2 second bridge; L3 routed subnet behind a container; L4 egress by the second uplink; L5 asymmetric return (replies arrive by the other uplink); L6 source policy routing (ip rule from <bridge subnet> lookup 100 -> uplink B); L7 fwmark policy routing (mark set in prerouting, ip rule fwmark lookup 100); L8 wg-quick style rules (not fwmark lookup T + main suppress_prefixlength 0); S1 internet source, S2 source of the uplink-B subnet, S3 source of the OTHER allowed bridge: all dropped (0 packets reach the internet, antispoof counter grows); S4 spoofing still dropped under the L6 and L7 policy routing. With FAS_DESIGN_EVIDENCE=1 (lab, not a gate): M1 adding `mark` to the lookup drops the legitimate L7 traffic (why mark is NOT used); D1 a per-bridge `ip saddr` list rendered at rebuild drops a legitimate container after the bridge subnet changes, the FIB rule does not. H1/H2/H3 host guard. Root + nftables + ping required; lab only. Documentation addresses only; namespaces only, no host traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nftban_forward.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,ip,nft,ping,mktemp,sleep"
# meta:inventory.env_vars="FAS_DESIGN_EVIDENCE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="forward_antispoof_netns_v1241_test"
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

echo "=== v1.241 forward anti-spoofing in the kernel (netns, v4 + v6) ==="
[[ "$(id -u)" -eq 0 ]] || ne "requires root"
for b in nft ip ping; do command -v "$b" >/dev/null 2>&1 || ne "$b not available"; done
[[ -f "$LIBDIR/cli/cmd_firewall.sh" && -f "$TPL" ]] || ne "subject missing"

T="as$$"; NI="${T}i"; NR="${T}r"; N1="${T}k"; N2="${T}m"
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
r ip link add docker0 type bridge; r ip link add br-0123456789ab type bridge
ip link add "${T}c" netns "$NR" type veth peer name "${T}C" netns "$N1"
ip link add "${T}d" netns "$NR" type veth peer name "${T}D" netns "$N2"
r ip link set "${T}c" master docker0; r ip link set "${T}d" master br-0123456789ab
k1 ip link set "${T}C" name eth0; k2 ip link set "${T}D" name eth0
for n in i r k1 k2; do
    $n sysctl -qw net.ipv6.conf.all.accept_dad=0 net.ipv6.conf.default.accept_dad=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
    $n ip link set lo up
done
r sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
for d in eth0 eth1 docker0 br-0123456789ab "${T}c" "${T}d"; do r ip link set "$d" up; r sysctl -qw "net.ipv4.conf.${d}.rp_filter=0" 2>/dev/null; done
# EL creates links with rp_filter=1; the simulated internet must accept the asymmetric paths too.
i sysctl -qw net.ipv4.conf.ia.rp_filter=0 net.ipv4.conf.ib.rp_filter=0
i ip link set ia up; i ip link set ib up; k1 ip link set eth0 up; k2 ip link set eth0 up
r ip addr add 198.51.100.1/25 dev eth0;   r ip -6 addr add 2001:db8:1::1/64 dev eth0 nodad
r ip addr add 198.51.100.129/26 dev eth1; r ip -6 addr add 2001:db8:2::1/64 dev eth1 nodad
r ip addr add 192.0.2.1/26 dev docker0;   r ip -6 addr add 2001:db8:17::1/64 dev docker0 nodad
r ip addr add 192.0.2.65/26 dev br-0123456789ab; r ip -6 addr add 2001:db8:17:1::1/64 dev br-0123456789ab nodad
i ip addr add 198.51.100.2/25 dev ia;     i ip -6 addr add 2001:db8:1::2/64 dev ia nodad
i ip addr add 198.51.100.130/26 dev ib;   i ip -6 addr add 2001:db8:2::2/64 dev ib nodad
i ip addr add 203.0.113.250/32 dev lo;    i ip -6 addr add 2001:db8:ff::1/128 dev lo
k1 ip addr add 192.0.2.2/26 dev eth0;     k1 ip -6 addr add 2001:db8:17::2/64 dev eth0 nodad
k1 ip addr add 192.0.2.193/32 dev lo;     k1 ip -6 addr add 2001:db8:17:9::1/128 dev lo
k2 ip addr add 192.0.2.66/26 dev eth0;    k2 ip -6 addr add 2001:db8:17:1::2/64 dev eth0 nodad
k1 ip route add default via 192.0.2.1;    k1 ip -6 route add default via 2001:db8:17::1
k2 ip route add default via 192.0.2.65;   k2 ip -6 route add default via 2001:db8:17:1::1
r ip route add default via 198.51.100.2 dev eth0; r ip -6 route add default via 2001:db8:1::2 dev eth0
r ip route add 192.0.2.192/27 via 192.0.2.2 dev docker0; r ip -6 route add 2001:db8:17:9::/64 via 2001:db8:17::2 dev docker0
i ip route add 192.0.2.0/24 via 198.51.100.1; i ip -6 route add 2001:db8:17::/48 via 2001:db8:1::1
# spoofed sources, owned by the containers (so the kernel sends them; only the router decides)
k1 ip addr add 203.0.113.9/32 dev eth0;   k1 ip -6 addr add 2001:db8:ff::9/128 dev eth0 nodad
k1 ip addr add 198.51.100.140/32 dev eth0; k1 ip -6 addr add 2001:db8:2::99/128 dev eth0 nodad
k1 ip addr add 192.0.2.70/32 dev eth0;    k1 ip -6 addr add 2001:db8:17:1::70/128 dev eth0 nodad
# internet-side counters per spoofed source (packets that got out)
i nft -f - <<'EOF' || ne "internet counter table did not load"
table inet f2cnt {
	chain pre {
		type filter hook prerouting priority -300; policy accept;
		ip saddr 203.0.113.9 counter comment "S1-4"
		ip saddr 198.51.100.140 counter comment "S2-4"
		ip saddr 192.0.2.70 counter comment "S3-4"
		ip6 saddr 2001:db8:ff::9 counter comment "S1-6"
		ip6 saddr 2001:db8:2::99 counter comment "S2-6"
		ip6 saddr 2001:db8:17:1::70 counter comment "S3-6"
	}
}
EOF
sleep 1
pg(){ local ns="$1" fam="$2" src="$3" dst="$4"; "$ns" ping "-$fam" -c 2 -i 0.2 -W 1 -I "$src" "$dst" >/dev/null 2>&1; }
icnt(){ i nft list chain inet f2cnt pre 2>/dev/null | grep "comment \"$1\"" | grep -oE 'packets [0-9]+' | awk '{print $2}'; }
acnt(){ r nft list chain "$1" nftban forward 2>/dev/null | grep 'nftban:fwd:antispoof' | grep -oE 'packets [0-9]+' | awk '{print $2}'; }
# spoof <fam> <src> <label> : number of spoofed packets that reached the internet
spoof(){ local b a; b=$(icnt "$3"); pg k1 "$1" "$2" "$( [[ $1 == 4 ]] && echo 203.0.113.250 || echo 2001:db8:ff::1)"; a=$(icnt "$3"); echo $(( ${a:-0} - ${b:-0} )); }
T4=203.0.113.250; T6=2001:db8:ff::1

# --- precondition P: no filter -> legitimate paths work and every spoof gets out ---------
for f in 4 6; do
    if [[ $f == 4 ]]; then D=$T4; a=(192.0.2.2 192.0.2.66 192.0.2.193); s=(203.0.113.9:S1-4 198.51.100.140:S2-4 192.0.2.70:S3-4)
    else D=$T6; a=(2001:db8:17::2 2001:db8:17:1::2 2001:db8:17:9::1); s=(2001:db8:ff::9:S1-6 2001:db8:2::99:S2-6 2001:db8:17:1::70:S3-6); fi
    pg k1 "$f" "${a[0]}" "$D" || ne "P v$f container 1 cannot reach the internet without any filter"
    pg k2 "$f" "${a[1]}" "$D" || ne "P v$f container 2 cannot reach the internet without any filter"
    pg k1 "$f" "${a[2]}" "$D" || ne "P v$f routed subnet cannot reach the internet without any filter"
    for e in "${s[@]}"; do [[ "$(spoof "$f" "${e%:*}" "${e##*:}")" -gt 0 ]] || ne "P v$f spoofed ${e%:*} does not get out even without a filter (arm cannot discriminate)"; done
done
echo "  precondition: without a filter all legitimate paths work and all 6 spoofed sources get out"

# --- subject: the REAL render of the REAL template --------------------------------------
mkdir -p "$WORK/etc/forward.d"
printf '%s\n' 'egress|docker0|t|d' 'egress|br-0123456789ab|t|d' 'uplink|eth0|t|d' 'uplink|eth1|t|d' > "$WORK/etc/forward.d/forward.conf"
env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK" NFTBAN_CONFIG_DIR="$WORK/etc" NFTBAN_LIB_DIR="$LIBDIR" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$WORK/rules.nft" \
    2>"$WORK/render.err" || ne "render failed: $(sed -n 1p "$WORK/render.err")"
r nft -f "$WORK/rules.nft" 2>"$WORK/load.err" || ne "rendered ruleset did not load: $(sed -n 1p "$WORK/load.err")"
fc="$(r nft list chain ip nftban forward 2>&1 || true)"
[[ "$fc" == *"policy drop"* ]] || ne "forward chain not loaded"
HAS_AS=0; [[ "$fc" == *"nftban:fwd:antispoof"* ]] && HAS_AS=1
echo "  subject loaded: antispoof rule present=$HAS_AS"

pol_reset(){
    r ip rule del prio 100 2>/dev/null; r ip -6 rule del prio 100 2>/dev/null
    r ip rule del prio 32764 2>/dev/null; r ip -6 rule del prio 32764 2>/dev/null
    r ip rule del prio 32763 2>/dev/null; r ip -6 rule del prio 32763 2>/dev/null
    r ip route flush table 100 2>/dev/null; r ip -6 route flush table 100 2>/dev/null
    r nft delete table ip f2m 2>/dev/null; r nft delete table ip6 f2m 2>/dev/null
    r ip route del 203.0.113.250/32 2>/dev/null; r ip -6 route del 2001:db8:ff::1/128 2>/dev/null
    i ip route replace 192.0.2.0/24 via 198.51.100.1; i ip -6 route replace 2001:db8:17::/48 via 2001:db8:1::1
    true
}
tbl100(){ r ip route add default via 198.51.100.130 dev eth1 table 100; r ip -6 route add default via 2001:db8:2::2 dev eth1 table 100; }
mark_on(){
    r nft -f - <<'EOF'
table ip f2m {
	chain pre {
		type filter hook prerouting priority mangle; policy accept;
		iifname "docker0" meta mark set 0x64
	}
}
table ip6 f2m {
	chain pre {
		type filter hook prerouting priority mangle; policy accept;
		iifname "docker0" meta mark set 0x64
	}
}
EOF
}
# out_via <fam> <dev> : the forward path really used the named uplink (its tx counter grew)
txp(){ r cat "/sys/class/net/$1/statistics/tx_packets"; }

for f in 4 6; do
    if [[ $f == 4 ]]; then D=$T4; C1=192.0.2.2; C2=192.0.2.66; RS=192.0.2.193; F=ip; S1=203.0.113.9; S2=198.51.100.140; S3=192.0.2.70; X=4
    else D=$T6; C1=2001:db8:17::2; C2=2001:db8:17:1::2; RS=2001:db8:17:9::1; F=ip6; S1=2001:db8:ff::9; S2=2001:db8:2::99; S3=2001:db8:17:1::70; X=6; fi
    echo "--- IPv$f ---"
    pol_reset
    pg k1 $f $C1 $D && ok "L1 v$f container (docker0) -> internet" || no "L1 v$f legitimate container blocked"
    pg k2 $f $C2 $D && ok "L2 v$f container on the second allowed bridge -> internet" || no "L2 v$f second bridge blocked"
    pg k1 $f $RS $D && ok "L3 v$f routed subnet behind a container (host route via docker0) -> internet" || no "L3 v$f routed subnet blocked"
    if [[ $f == 4 ]]; then r ip route add 203.0.113.250/32 via 198.51.100.130 dev eth1; else r ip -6 route add 2001:db8:ff::1/128 via 2001:db8:2::2 dev eth1; fi
    t0=$(txp eth1); pg k1 $f $C1 $D; rc=$?; t1=$(txp eth1)
    [[ $rc -eq 0 && $t1 -gt $t0 ]] && ok "L4 v$f egress by the second uplink (eth1)" || no "L4 v$f second uplink" "rc=$rc tx $t0->$t1"
    pol_reset
    if [[ $f == 4 ]]; then i ip route replace 192.0.2.0/24 via 198.51.100.129; else i ip -6 route replace 2001:db8:17::/48 via 2001:db8:2::1; fi
    pg k1 $f $C1 $D && ok "L5 v$f asymmetric: out by eth0, replies back by eth1" || no "L5 v$f asymmetric return blocked"
    pol_reset; tbl100
    if [[ $f == 4 ]]; then r ip rule add from 192.0.2.0/26 lookup 100 prio 100; else r ip -6 rule add from 2001:db8:17::/64 lookup 100 prio 100; fi
    t0=$(txp eth1); pg k1 $f $C1 $D; rc=$?; t1=$(txp eth1)
    [[ $rc -eq 0 && $t1 -gt $t0 ]] && ok "L6 v$f source policy routing (from <bridge subnet> lookup 100 -> eth1)" || no "L6 v$f source policy routing" "rc=$rc tx $t0->$t1"
    [[ "$(spoof $f $S1 S1-$X)" -eq 0 ]] && ok "S4a v$f spoofing still dropped under source policy routing" || no "S4a v$f spoof got out under source policy routing"
    pol_reset; tbl100; mark_on
    if [[ $f == 4 ]]; then r ip rule add fwmark 0x64 lookup 100 prio 100; else r ip -6 rule add fwmark 0x64 lookup 100 prio 100; fi
    t0=$(txp eth1); pg k1 $f $C1 $D; rc=$?; t1=$(txp eth1)
    [[ $rc -eq 0 && $t1 -gt $t0 ]] && ok "L7 v$f fwmark policy routing (mark in prerouting, fwmark lookup 100 -> eth1)" || no "L7 v$f fwmark policy routing" "rc=$rc tx $t0->$t1"
    [[ "$(spoof $f $S1 S1-$X)" -eq 0 ]] && ok "S4b v$f spoofing still dropped under fwmark policy routing" || no "S4b v$f spoof got out under fwmark policy routing"
    if [[ "${FAS_DESIGN_EVIDENCE:-0}" == 1 && $HAS_AS -eq 1 ]]; then
        h=$(r nft -a list chain $F nftban forward | grep 'nftban:fwd:antispoof' | grep -oE 'handle [0-9]+$' | awk '{print $2}')
        r nft replace rule $F nftban forward handle "$h" iifname @fwd_antispoof_ifaces fib saddr . mark . iif oif missing counter drop comment '"nftban:fwd:antispoof"'
        pg k1 $f $C1 $D && echo "  [design] M1 v$f mark variant: legitimate L7 traffic PASSES" || echo "  [design] M1 v$f mark variant: legitimate L7 traffic DROPPED (why the rule does not use mark)"
        r nft replace rule $F nftban forward handle "$h" iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment '"nftban:fwd:antispoof"'
    fi
    pol_reset
    if [[ $f == 4 ]]; then r ip route add default via 198.51.100.130 dev eth1 table 51820
    else r ip -6 route add default via 2001:db8:2::2 dev eth1 table 51820; fi
    r ip -$f rule add not fwmark 0xca6c lookup 51820 prio 32764
    r ip -$f rule add lookup main suppress_prefixlength 0 prio 32763
    t0=$(txp eth1); pg k1 $f $C1 $D; rc=$?; t1=$(txp eth1)
    [[ $rc -eq 0 && $t1 -gt $t0 ]] && ok "L8 v$f wg-quick style rules (not fwmark lookup 51820, main suppress_prefixlength 0)" || no "L8 v$f wg-quick style" "rc=$rc tx $t0->$t1"
    r ip -$f rule del prio 32764; r ip -$f rule del prio 32763; r ip -$f route flush table 51820
    pol_reset
    a0=$(acnt $F)
    n1=$(spoof $f $S1 S1-$X); n2=$(spoof $f $S2 S2-$X); n3=$(spoof $f $S3 S3-$X); a1=$(acnt $F)
    [[ $n1 -eq 0 ]] && ok "S1 v$f spoofed internet source $S1: 0 packets got out" || no "S1 v$f spoofed $S1 got out ($n1 packets)"
    [[ $n2 -eq 0 ]] && ok "S2 v$f spoofed uplink-B-subnet source $S2: 0 packets got out" || no "S2 v$f spoofed $S2 got out ($n2 packets)"
    [[ $n3 -eq 0 ]] && ok "S3 v$f spoofed OTHER-bridge source $S3: 0 packets got out" || no "S3 v$f spoofed $S3 got out ($n3 packets)"
    [[ $HAS_AS -eq 1 && $(( ${a1:-0} - ${a0:-0} )) -ge 6 ]] && ok "S5 v$f antispoof counter ${a0:-?} -> ${a1:-?} (the drops are this rule's)" || no "S5 v$f antispoof counter" "${a0:-none} -> ${a1:-none}"
done

if [[ "${FAS_DESIGN_EVIDENCE:-0}" == 1 && $HAS_AS -eq 1 ]]; then
    echo "--- design evidence D1 (v4): per-bridge saddr list rendered at rebuild vs FIB, after the bridge subnet changes ---"
    h=$(r nft -a list chain ip nftban forward | grep 'nftban:fwd:antispoof' | grep -oE 'handle [0-9]+$' | awk '{print $2}')
    r nft replace rule ip nftban forward handle "$h" iifname "docker0" ip saddr != 192.0.2.0/26 counter drop comment '"nftban:fwd:antispoof"'
    pg k1 4 192.0.2.2 $T4 && echo "  [design] D1 saddr list, rendered subnet: legitimate PASSES" || echo "  [design] D1 saddr list, rendered subnet: legitimate DROPPED"
    r ip addr add 192.0.2.129/27 dev docker0; k1 ip addr add 192.0.2.130/27 dev eth0
    pg k1 4 192.0.2.130 $T4 && echo "  [design] D1 saddr list, subnet changed (no rebuild): legitimate PASSES" || echo "  [design] D1 saddr list, subnet changed (no rebuild): legitimate DROPPED"
    r nft replace rule ip nftban forward handle "$h" iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment '"nftban:fwd:antispoof"'
    pg k1 4 192.0.2.130 $T4 && echo "  [design] D1 FIB rule, subnet changed (no rebuild): legitimate PASSES" || echo "  [design] D1 FIB rule, subnet changed (no rebuild): legitimate DROPPED"
fi

echo "--- host guard ---"
[[ "$(host_shape)" == "$H_SHAPE0" ]] && ok "H1 host ruleset shape unchanged" || no "H1 host ruleset shape CHANGED during the test"
[[ "$(host_sysctl)" == "$H_SYS0" ]] && ok "H2 host forwarding + rp_filter sysctls unchanged" || no "H2 host sysctls CHANGED"
cleanup
_left="$(ip netns list 2>/dev/null | grep -cE "^($NI|$NR|$N1|$N2)( |$)" || true)"
[[ "$_left" -eq 0 ]] && ok "H3 cleanup: test namespaces deleted" || no "H3 cleanup residue" "namespaces=$_left"

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
