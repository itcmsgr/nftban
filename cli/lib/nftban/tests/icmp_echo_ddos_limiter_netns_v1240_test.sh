#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 the DDoS ICMP limiter sees every echo-request (kernel, netns)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="icmp_echo_ddos_limiter_netns_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="v1.240 BUG-DDOS-ICMP-ECHO-ACCEPT-BEFORE-DDOS-JUMP-LIMITER-UNREACHABLE. Loads the SHIPPED install/nftables/nftables.conf into a private host netns, adds a ddos_protection chain with the ICMP/ICMPv6 limiter rules in the shape lib/nft_fragment.sh renders (per-source meter, rate ICMP_RATE/second burst ICMP_BURST, default 10/20; return when in rate, counter+drop over it) and inserts the jump before ANCHOR_SERVICE as the DDoS jump renderer does. A peer netns (veth; 192.0.2.0/24 and 2001:db8:61::/64 documentation addresses) then pings, v4 and v6: DDoS off -> a 3000-packet flood is fully answered (ping as before); DDoS on -> 5 normal pings from a second address are answered; a 3000-packet continuous flood with ONE ICMP id (ESTABLISHED in conntrack after the first reply) is limited: the ICMP drop counter rises and replies stay near burst + rate x duration; a second address keeps normal ping during the flood. Negative control: the same conf with the previous single ESTABLISHED accept restored (echo-request taken early once ESTABLISHED) lets the continuous flood through (drop counter ~0), proving the split is what makes the limiter reachable. With ICMP_LIMITER_REF_CONF=<previous nftables.conf> the reference is also run and reported (expected: drop counter 0). Root only; runs in network namespaces, no host firewall change."
# meta:input="install/nftables/nftables.conf (repo, read-only); ICMP_RATE, ICMP_BURST, ICMP_LIMITER_REF_CONF"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure, 3 not executed (not root / no nft / no ip netns)"
# meta:depends="bash,nft,ip,ping,sed,grep"
# meta:inventory.files="install/nftables/nftables.conf"
# meta:inventory.binaries="bash,nft,ip,ping,sed,grep"
# meta:inventory.env_vars="ICMP_RATE,ICMP_BURST,ICMP_LIMITER_REF_CONF"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="netns"
# meta:inventory.privileges="root"
# meta:ta.id="icmp_echo_ddos_limiter_netns_v1240_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos-icmp"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="true"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
CONF="$REPO_ROOT/install/nftables/nftables.conf"
REF_CONF="${ICMP_LIMITER_REF_CONF:-}"
RATE="${ICMP_RATE:-10}"; BURST="${ICMP_BURST:-20}"

[[ $EUID -eq 0 ]] || { echo "NOT_EXECUTED: needs root"; exit 3; }
for b in nft ip ping; do command -v "$b" >/dev/null || { echo "NOT_EXECUTED: $b missing"; exit 3; }; done

H="f2icmpH$$"; P="f2icmpP$$"; W="$(mktemp -d)"
cleanup() { ip netns del "$H" 2>/dev/null || true; ip netns del "$P" 2>/dev/null || true; rm -rf -- "$W"; }
trap cleanup EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
h(){ ip netns exec "$H" "$@"; }
p(){ ip netns exec "$P" "$@"; }

netns_up() {
    ip netns del "$H" 2>/dev/null || true; ip netns del "$P" 2>/dev/null || true
    ip netns add "$H"; ip netns add "$P"
    ip link add f2icv0 netns "$H" type veth peer name f2icv1 netns "$P"
    h ip addr add 192.0.2.1/24 dev f2icv0; h ip -6 addr add 2001:db8:61::1/64 dev f2icv0 nodad
    p ip addr add 192.0.2.2/24 dev f2icv1; p ip addr add 192.0.2.3/24 dev f2icv1
    p ip -6 addr add 2001:db8:61::2/64 dev f2icv1 nodad; p ip -6 addr add 2001:db8:61::3/64 dev f2icv1 nodad
    h ip link set f2icv0 up; h ip link set lo up; p ip link set f2icv1 up; p ip link set lo up
}

ddos_on() {
    h nft -f - <<EOF
add chain ip nftban ddos_protection
add set ip nftban ddos_icmp_flood { type ipv4_addr; size 65535; flags dynamic,timeout; timeout 5m; }
add rule ip nftban ddos_protection ip protocol icmp update @ddos_icmp_flood { ip saddr limit rate ${RATE}/second burst ${BURST} packets } return comment "ICMP: rate OK"
add rule ip nftban ddos_protection ip protocol icmp counter name total_input_drop counter drop comment "ICMP flood: rate exceeded"
add rule ip nftban ddos_protection return
add chain ip6 nftban ddos_protection
add set ip6 nftban ddos_icmp_flood6 { type ipv6_addr; size 65535; flags dynamic,timeout; timeout 5m; }
add rule ip6 nftban ddos_protection meta l4proto icmpv6 update @ddos_icmp_flood6 { ip6 saddr limit rate ${RATE}/second burst ${BURST} packets } return comment "ICMPv6: rate OK"
add rule ip6 nftban ddos_protection meta l4proto icmpv6 counter name total_input_drop counter drop comment "ICMPv6 flood: rate exceeded"
add rule ip6 nftban ddos_protection return
EOF
    local f hd
    for f in ip ip6; do
        hd="$(h nft -a list chain "$f" nftban input | awk '/NFTBAN_ANCHOR:ANCHOR_SERVICE/ {for (i = 1; i <= NF; i++) if ($i == "handle") print $(i+1)}')"
        h nft insert rule "$f" nftban input position "$hd" jump ddos_protection comment '"DDoS classic protection"'
    done
}

drops() { # drops <ip|ip6> -> packets on the ICMP drop rule
    # awk reads to the end: with an early exit nft gets a closed pipe, and pipefail ends the test without a result
    h nft list chain "$1" nftban ddos_protection | awk '!d && /flood: rate exceeded/ && /ICMP/ {for (i = 1; i <= NF; i++) if ($i == "packets") {print $(i+1); d = 1; break}}'
}
received() { awk '/packets transmitted/ {for (i = 1; i <= NF; i++) if ($i ~ /^received/) print $(i-1)}'; }

# run_conf <conf> <label> <expect: limited|open>
run_conf() {
    local conf="$1" label="$2" expect="$3" r s d4
    netns_up
    h nft -f "$conf" || { no "$label: conf does not load"; return; }
    sleep 1
    if [[ "$expect" == limited ]]; then
        r="$(p ping -q -f -c 3000 -I 192.0.2.2 192.0.2.1 | received)"
        [[ "$r" == 3000 ]] && ok "$label DDoS off: v4 flood fully answered (3000/3000)" || no "$label DDoS off: v4 flood $r/3000"
        r="$(p ping -6 -q -f -c 3000 -I 2001:db8:61::2 2001:db8:61::1 | received)"
        [[ "$r" == 3000 ]] && ok "$label DDoS off: v6 flood fully answered (3000/3000)" || no "$label DDoS off: v6 flood $r/3000"
    fi
    ddos_on
    r="$(p ping -q -c 5 -i 0.3 -I 192.0.2.3 192.0.2.1 | received)"
    [[ "$r" == 5 ]] && ok "$label DDoS on: normal v4 ping 5/5" || no "$label DDoS on: normal v4 ping $r/5"
    r="$(p ping -6 -q -c 5 -i 0.3 -I 2001:db8:61::3 2001:db8:61::1 | received)"
    [[ "$r" == 5 ]] && ok "$label DDoS on: normal v6 ping 5/5" || no "$label DDoS on: normal v6 ping $r/5"

    local fam src dst six
    for fam in ip ip6; do
        if [[ "$fam" == ip ]]; then src=192.0.2.2; dst=192.0.2.1; six=""; else src=2001:db8:61::2; dst=2001:db8:61::1; six="-6"; fi
        s=$SECONDS
        r="$(p ping $six -q -f -c 3000 -I "$src" "$dst" | received)"
        s=$((SECONDS - s)); d4="$(drops "$fam")"
        echo "    $label $fam continuous flood (one id): replies $r/3000 in ${s}s, ICMP drop counter ${d4:-?}"
        if [[ "$expect" == limited ]]; then
            (( ${d4:-0} > 1000 )) && ok "$label $fam: ICMP drop counter rose (${d4})" || no "$label $fam: ICMP drop counter ${d4:-0}"
            # burst + rate x elapsed, with 2 s slack for timer granularity
            (( r <= BURST + RATE * (s + 2) )) && ok "$label $fam: replies $r <= burst $BURST + rate $RATE x $((s + 2)) s" \
                || no "$label $fam: replies $r exceed burst + rate x time"
        else
            (( ${d4:-0} < 100 )) && ok "$label $fam: flood NOT limited (drop counter ${d4:-0}) - limiter bypassed, as expected for this control" \
                || no "$label $fam: control was limited (${d4}) - the negative control did not show the bypass"
        fi
    done
    if [[ "$expect" == limited ]]; then
        p ping -q -f -c 3000 -I 192.0.2.2 192.0.2.1 >/dev/null 2>&1 &
        local bg=$!
        r="$(p ping -q -c 5 -i 0.3 -I 192.0.2.3 192.0.2.1 | received)"
        wait "$bg" || true
        [[ "$r" == 5 ]] && ok "$label: second address keeps normal ping during a flood (5/5)" || no "$label: second address $r/5 during flood"
    fi
}

echo "=== v1.240 DDoS ICMP limiter reachable (netns, rate ${RATE}/s burst ${BURST}) ==="
run_conf "$CONF" "shipped" limited

# Negative control: the shipped conf with the previous single ESTABLISHED accept restored.
sed -e '/^        ct state established,related icmp type != echo-request /d' \
    -e '/^        ct state established,related icmpv6 type != echo-request /d' \
    -e 's/^        ct state established,related ip protocol != icmp /        ct state established,related /' \
    -e 's/^        ct state established,related meta l4proto != ipv6-icmp /        ct state established,related /' \
    "$CONF" > "$W/ctl.nft"
if grep -q 'icmp type != echo-request' "$W/ctl.nft"; then no "control: could not restore the single ESTABLISHED rule"; else
    run_conf "$W/ctl.nft" "control(unsplit ESTABLISHED)" open
fi
rm -f "$W/ctl.nft"

if [[ -n "$REF_CONF" ]]; then
    run_conf "$REF_CONF" "reference" open
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
