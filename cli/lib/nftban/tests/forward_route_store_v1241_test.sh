#!/usr/bin/env bash
# =============================================================================
# NFTBan - forwarding store: the generic route row (v1.241 S1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="forward_route_store_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 unified forwarding S1 (owner GO 2026-12-14): the route row route|<4|6>|<in-if|any>|<src>|<out-if|host|any>|<dst>|<tcp|udp|icmp|any>|<ports|any>|<accept|drop>|<comment>|<date> in /etc/nftban/forward.d/forward.conf. Store and CLI (S2 projects the forward rows: forward_route_render_v1241_test). Sources the REAL lib/nftban_forward.sh + lib/validation.sh + lib/nftban_immutable_owned.sh in a child bash; the store lives in a temp dir; `id -u` is stubbed to 0. Arms: V valid shapes accepted; F field errors refused (route and hostzone); R1-R5 each refusal rule with its reason and the store unchanged (R2/R2b/R2c, row 1288: in = out refused on a non-bridge, an absent interface and a declared uplink), SB1-SB7 (row 1288, owner Option A): same-bridge rows on a verified bridge (fake /sys/class/net) are stored with all route semantics, rendered iif = oif, a hand-edited one on a non-bridge or uplink refuses the render while an absent bridge does not, the read-only status names the DROPPED bridge and the command (IPv4 call=1), reports call=0 and an unloaded br_netfilter as not passing NFTBan hooks, and counts a stored row, R6 the 256-per-family cap (the other family still accepted); U0 the 5th egress field accepted by _nfw_store_valid; K1-K6 key/duplicate rules (same tuple+action = already present, other action = refused, canonical ports, comment not in the key, remove by key whatever the action, remove of an absent key rc 4); L legacy rows untouched by route add/remove; N (v1.241 S4) a host accept row without a host zone is not projected (render identical without it), a host drop row is; Z1-Z5 (S4 CLI) allow hostzone without --confirm previews the uncovered host listeners from a stub ss and writes nothing, ss failure -> listeners UNKNOWN, Z6 the preview uses the shared reader nftban_port_gather_listeners (no ss of its own), Z7 that reader reports STATE=unreadable when no source runs and keeps sockets without process info, --confirm writes the record, refusals (zone or host row on an uplink, an uplink that has a zone, --in any --out host) leave the store unchanged, remove hostzone; O list/CLI text: a forward row is applied at rebuild; U _nfw_store_valid accepts route rows and refuses a malformed one; C v1.240.0 reader compatibility: a frozen copy of the v1.240.0 reader skips route rows with a stderr line and rc 0 and returns the legacy rows (when the v1.240.0 tag is reachable the frozen copy is checked byte-equal to it), and the v1.240.0 _nfw_store_valid refuses them (known downgrade limit: only `forward migrate` / an approved upgrade migration STOPs). WR1-WR11 (row 1294, lead GO 2026-12-16; stubbed `ip route show default`): a route/hostzone in-interface carrying the default route is refused unless it is a declared uplink (accepted after `allow uplink`), a pre-existing row on it is a WARNING in forward status and health (none once declared), an unreadable default route refuses the CLI and is UNKNOWN in status and health. WN1-WN6 (row 1294, owner FINAL 2026-12-16): the `nftban ban <CIDR>` note names the fwd_antispoof_ifaces interfaces (stub nft -j); the live bash `nftban emulate` predicts allow (internal network, route policy) for an address whose route leaves by an internal interface and block with the scope note for a WAN address, on both ban sets and input/forward only; an unreadable set or route is Scope UNKNOWN, never assumed external. With FWD_REF_ROOT=<older tree> the route arms must FAIL there (negative control). In-memory, documentation addresses only, no nft, no traffic/firewall change."
# meta:input="cli/lib/nftban/lib/nftban_forward.sh, cli/lib/nftban/lib/nftban_immutable_owned.sh, cli/lib/nftban/lib/validation.sh, cli/lib/nftban/cli/cmd_firewall.sh, install/nftables/nftables.conf.tpl"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,grep,sed,awk,sort,paste,cmp,git"
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/lib/nftban_immutable_owned.sh,cli/lib/nftban/lib/validation.sh,cli/lib/nftban/cli/cmd_firewall.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,mktemp,grep,sed,awk,sort,paste,cmp,git"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files="/etc/nftban/forward.d/forward.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_route_store_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1${2:+ — $2}"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
cat > "$SB/bin/id" <<'EOF'
#!/bin/sh
[ "$1" = "-u" ] && { echo 0; exit 0; }
exec /usr/bin/id "$@"
EOF
chmod +x "$SB/bin/id"
# v1.241 row 1294: `ip route show default` stub. The default route leaves by the interface named
# in $SB/defroute (wan9 unless changed); $SB/ip.fail makes the routing table unreadable.
printf 'wan9\n' > "$SB/defroute"
cat > "$SB/bin/ip" <<EOF
#!/bin/sh
[ -e "$SB/ip.fail" ] && { echo "RTNETLINK answers: Operation not permitted" >&2; exit 2; }
case "\$*" in
    "-o route show default") echo "default via 192.0.2.1 dev \$(cat "$SB/defroute") proto static" ;;
    "-6 -o route show default") : ;;
    *) exec /usr/bin/false ;;
esac
EOF
chmod +x "$SB/bin/ip"
# Fake /sys/class/net (row 1288): br-app0 is a bridge with 3 ports, br-one a bridge with 1 port,
# eth9 a plain interface, eth0 (a declared uplink in LEGACY) shaped like a bridge.
mkdir -p "$SB/sys/br-app0/bridge" "$SB/sys/br-app0/brif/veth1" "$SB/sys/br-app0/brif/veth2" "$SB/sys/br-app0/brif/veth3" \
         "$SB/sys/br-one/bridge" "$SB/sys/br-one/brif/veth9" "$SB/sys/eth9" "$SB/sys/eth0/bridge" "$SB/procbr"
printf '1\n' > "$SB/procbr/bridge-nf-call-iptables"; printf '0\n' > "$SB/procbr/bridge-nf-call-ip6tables"

# lib <root> <etc dir> <shell code> : run code with the root's forward lib sourced.
lib() {
    local root="$1" etc="$2"; shift 2
    env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" LANG=C NFTBAN_CONFIG_DIR="$etc" NFTBAN_LIB_DIR="$root/cli/lib/nftban" \
        NFTBAN_SYS_CLASS_NET="$SB/sys" NFTBAN_PROC_BRIDGE="$SB/procbr" \
        bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_forward.sh"; eval "$1"' _ "$*"
}
newetc() { local d="$SB/etc.$1"; mkdir -p "$d/forward.d"; printf '%s' "$d"; }
store() { printf '%s/forward.d/forward.conf' "$1"; }

LEGACY=$'# operator store\negress|docker0|legacy|2026-01-01T00:00:00Z\nuplink|eth0||2026-01-01T00:00:00Z\npublish|tcp|443|4|any|web|2026-01-01T00:00:00Z\negress|br-0123456789ab|pinned|2026-01-02T00:00:00Z|docker:p:n:n'

# CLI: nftban firewall forward allow|remove route ... on a fresh store with the legacy rows.
cli() { local root="$1" etc="$2"; shift 2; lib "$root" "$etc" "nftban_forward_cli $(printf '%q ' "$@")"; }

route_suite() {
    local root="$1" e out rc before
    # V — valid shapes (store + CLI)
    e=$(newetc "v$RANDOM"); printf '%s\n' "$LEGACY" > "$(store "$e")"
    rc=0
    cli "$root" "$e" allow route --family 4 --in br-app0 --from 198.51.100.0/24 --out wan0 --to 203.0.113.10 --proto tcp --port 443,80 --action accept >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 6 --in br-app0 --from 2001:db8:a1::/64 --out wan0 --proto udp --port 53 --action accept >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 4 --in wan0 --out br-app0 --to 198.51.100.2 --proto tcp --port 5432 --action drop >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 4 --in br-app0 --from 198.51.100.0/24 --out host --proto udp --port 53 --action accept >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 6 --in any --out br-app0 --proto icmp --action accept >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 4 --in br-a --out br-b --proto tcp --port 8000-8100,9000 --action accept >/dev/null 2>&1 || rc=1
    if [[ $rc -eq 0 && "$(grep -c '^route|' "$(store "$e")")" == 6 ]] \
       && grep -q '^route|4|br-app0|198.51.100.0/24|wan0|203.0.113.10|tcp|80,443|accept||' "$(store "$e")"; then
        ok "V six valid route rows stored (v4/v6, in any, out host, icmp, ranges); ports stored canonical (443,80 -> 80,443)"
    else no "V valid rows" "rc=$rc store=$(tr '\n' '|' < "$(store "$e")")"; fi

    # R — the refusal rules: reason text, rc 1, store unchanged
    local -a cases=(
        "R1 in any + out any|--family 4 --in any --out any --proto tcp --port 22 --action accept|open router"
        "R2 same interface, not a bridge|--family 4 --in eth9 --out eth9 --proto tcp --port 5432 --action accept|eth9 is not a Linux bridge"
        "R2b same interface, absent now|--family 4 --in br-gone --out br-gone --proto tcp --port 5432 --action accept|not a Linux bridge on this host now"
        "R2c same interface, declared uplink|--family 4 --in eth0 --out eth0 --proto any --action accept|declared uplink"
        "R3 source with in any|--family 4 --in any --from 192.0.2.7 --out br-app0 --proto tcp --port 22 --action accept|needs a named in-interface"
        "R4 out host with a destination|--family 4 --in br-app0 --out host --to 192.0.2.1 --proto udp --port 53 --action accept|destination must be any"
        "R5 ports with icmp|--family 4 --in br-app0 --out wan0 --proto icmp --port 8 --action accept|ports need protocol tcp or udp"
        "R5b ports with proto any|--family 4 --in br-app0 --out wan0 --proto any --port 443 --action accept|ports need protocol tcp or udp"
    )
    local c name args why
    for c in "${cases[@]}"; do
        IFS='|' read -r name args why <<<"$c"
        e=$(newetc "r$RANDOM"); printf '%s\n' "$LEGACY" > "$(store "$e")"; before=$(cat "$(store "$e")")
        rc=0; read -r -a av <<<"$args"; out=$(cli "$root" "$e" allow route "${av[@]}" 2>&1) || rc=$?
        if [[ $rc -eq 1 && "$out" == *"$why"* && "$(cat "$(store "$e")")" == "$before" ]]; then ok "$name refused ($why), store unchanged"
        else no "$name" "rc=$rc out=$out"; fi
    done

    # SB — row 1288 (owner Option A): a same-bridge row on a verified bridge is stored with all
    # route semantics (scope, drop, family); the render projects iif = oif; a hand-edited
    # same-interface row on a non-bridge or an uplink refuses the render; an absent bridge does not.
    e=$(newetc "sb$RANDOM"); printf '%s\n' "$LEGACY" > "$(store "$e")"
    rc=0
    cli "$root" "$e" allow route --family 4 --in br-app0 --from 192.0.2.64/26 --out br-app0 --to 192.0.2.66 --proto tcp --port 5432 --action accept >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 4 --in br-app0 --out br-app0 --proto tcp --port 6379 --action drop >/dev/null 2>&1 || rc=1
    cli "$root" "$e" allow route --family 6 --in br-app0 --out br-app0 --proto any --action accept >/dev/null 2>&1 || rc=1
    if [[ $rc -eq 0 && "$(grep -c '^route|[46]|br-app0|[^|]*|br-app0|' "$(store "$e")")" == 3 ]]; then ok "SB1 three same-bridge rows stored on a verified bridge (scoped accept, drop, IPv6 any)"
    else no "SB1 same-bridge rows" "rc=$rc store=$(tr '\n' '|' < "$(store "$e")")"; fi
    out=$(lib "$root" "$e" 'nftban_forward_render_elements >/dev/null 2>&1; printf "%s\n--\n%s\n--\n%s\n" "$FWD_RT_ACCEPT4" "$FWD_RT_DROP4" "$FWD_RT_ACCEPT6"' 2>&1)
    if [[ "$out" == *'iifname "br-app0" ip saddr 192.0.2.64/26 oifname "br-app0" ip daddr 192.0.2.66 tcp dport 5432 counter accept'* \
          && "$out" == *'iifname "br-app0" oifname "br-app0" tcp dport 6379 counter drop'* \
          && "$out" == *'iifname "br-app0" oifname "br-app0" counter accept'* ]]; then ok "SB2 render: iif = oif rules for the scoped accept, the drop and the IPv6 row"
    else no "SB2 render" "$out"; fi
    local se
    for se in 'eth9|not a Linux bridge' 'eth0|declared uplink'; do
        e=$(newetc "sbr$RANDOM"); { printf '%s\n' "$LEGACY"; printf 'route|4|%s|any|%s|any|any|any|accept||\n' "${se%%|*}" "${se%%|*}"; } > "$(store "$e")"
        out=$(lib "$root" "$e" '_nftban_fwd_route_store_problem' 2>&1); rc=$?
        [[ $rc -eq 0 && "$out" == *"${se#*|}"* ]] && ok "SB3 hand-edited same-interface row on ${se%%|*} refuses the render (${se#*|})" || no "SB3 ${se%%|*}" "rc=$rc $out"
    done
    e=$(newetc "sba$RANDOM"); { printf '%s\n' "$LEGACY"; printf 'route|4|br-gone|any|br-gone|any|any|any|accept||\n'; } > "$(store "$e")"
    rc=0; out=$(lib "$root" "$e" '_nftban_fwd_route_store_problem' 2>&1) || rc=$?
    [[ $rc -eq 1 ]] && ok "SB4 a same-bridge row whose bridge is absent (Compose down) does not refuse the render" || no "SB4 absent bridge" "rc=$rc $out"
    e=$(newetc "sbs$RANDOM"); printf '%s\n' "$LEGACY" > "$(store "$e")"
    # Inactive (no nftban forward chain: the nft stub says it is absent): the line speaks of activation (C5).
    printf '#!/bin/sh\necho "Error: No such file or directory" >&2\nexit 1\n' > "$SB/bin/nft"; chmod +x "$SB/bin/nft"
    out=$(lib "$root" "$e" '_nftban_fwd_same_bridge_check "$(nftban_forward_records 2>/dev/null)"' 2>&1)
    [[ "$out" == *"br-app0 IPv4: 3 ports; traffic between them WOULD BE CUT at activation"* ]] && ok "SB5a inactive: same-bridge traffic reported as WOULD BE CUT at activation (preview)" || no "SB5a" "$out"
    # The forward chain cannot be read (any other nft failure): UNKNOWN, never "inactive" (parser contract).
    printf '#!/bin/sh\necho "Error: Operation not permitted" >&2\nexit 1\n' > "$SB/bin/nft"
    out=$(lib "$root" "$e" '_nftban_fwd_same_bridge_check "$(nftban_forward_records 2>/dev/null)"' 2>&1)
    [[ "$out" == *"br-app0 IPv4: 3 ports; no same-bridge row; UNKNOWN whether the NFTBan forward policy is active"* && "$out" != *"WOULD BE CUT"* && "$out" != *DROPPED* ]] \
        && ok "SB5u forward chain unreadable: UNKNOWN, neither WOULD BE CUT nor DROPPED" || no "SB5u" "$out"
    printf '#!/bin/sh\nexit 0\n' > "$SB/bin/nft"
    out=$(lib "$root" "$e" '_nftban_fwd_same_bridge_check "$(nftban_forward_records 2>/dev/null)"' 2>&1)
    rm -f "$SB/bin/nft"
    if [[ "$out" == *"br-app0 IPv4: 3 ports; traffic between them is DROPPED"*"--in br-app0 --out br-app0"* && "$out" == *"br-app0 IPv6: 3 ports; bridge-nf-call=0"* \
          && "$out" != *br-one* && "$out" != *eth9* && "$(cat "$(store "$e")")" == "$(printf '%s\n' "$LEGACY")" ]]; then
        ok "SB5 status: a 3-port bridge reports DROPPED + the command (IPv4, call=1), not filtered (IPv6, call=0); 1-port bridge and non-bridge silent; nothing written"
    else no "SB5 status" "$out"; fi
    printf 'route|4|br-app0|any|br-app0|any|any|any|accept||\n' >> "$(store "$e")"
    out=$(lib "$root" "$e" '_nftban_fwd_same_bridge_check "$(nftban_forward_records 2>/dev/null)"' 2>&1)
    [[ "$out" == *"br-app0 IPv4: 3 ports; same-bridge accept rows: 1"* ]] && ok "SB6 status counts the same-bridge accept row" || no "SB6" "$out"
    rm -f "$SB/procbr/bridge-nf-call-iptables" "$SB/procbr/bridge-nf-call-ip6tables"
    out=$(lib "$root" "$e" '_nftban_fwd_same_bridge_check ""' 2>&1)
    [[ "$out" == *"br_netfilter not loaded"*"not filtered by NFTBan"* ]] && ok "SB7 br_netfilter unloaded: reported as not passing NFTBan's hook (no enforcement claimed)" || no "SB7" "$out"
    printf '1\n' > "$SB/procbr/bridge-nf-call-iptables"; printf '0\n' > "$SB/procbr/bridge-nf-call-ip6tables"

    # UE — `allow uplink` on an EMPTY store (fresh container host): the S4 clash loop read an
    # empty line with set -u and died "_uf[0]: unbound variable" (Debian 13 VM, 2026-12-16).
    e=$(newetc "ue$RANDOM"); : > "$(store "$e")"
    rc=0; out=$(env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" LANG=C NFTBAN_CONFIG_DIR="$e" NFTBAN_LIB_DIR="$root/cli/lib/nftban" \
        bash -uc 'source "$NFTBAN_LIB_DIR/lib/nftban_forward.sh"; nftban_forward_cli allow uplink enp1s0' 2>&1) || rc=$?
    [[ $rc -eq 0 && "$(cat "$(store "$e")")" == "uplink|enp1s0|"* ]] && ok "UE allow uplink on an empty store (set -u) is recorded" || no "UE" "rc=$rc $out"

    # PV — v1.241 C5 preview: Docker's xt DNAT target decoded from the text listing (one
    # distinct target), UNKNOWN (empty) when two targets serve the same port.
    cat > "$SB/bin/nft" <<'NFT'
#!/bin/sh
case "$*" in
  "list table ip nat") printf '%s\n' 'table ip nat {' '	chain DOCKER {' '		iifname != "br-app0" tcp dport 8181 counter packets 0 bytes 0 dnat to 192.0.2.66:80' '		tcp dport 81810 counter packets 0 bytes 0 dnat to 192.0.2.70:80' '		tcp dport 9000 dnat to 192.0.2.66:90' '		tcp dport 9000 dnat to 192.0.2.67:90' '	}' '}' ;;
  *) exit 1 ;;
esac
NFT
    chmod +x "$SB/bin/nft"
    local t1 t2
    t1=$(lib "$root" "$SB" '_nftban_fwd_xt_target ip nat tcp 8181' 2>&1); t2=$(lib "$root" "$SB" '_nftban_fwd_xt_target ip nat tcp 9000' 2>&1)
    rm -f "$SB/bin/nft"
    [[ "$t1" == "192.0.2.66:80" && -z "$t2" ]] && ok "PV xt DNAT target decoded (8181 -> 192.0.2.66:80, not the 81810 rule); two targets for one port -> UNKNOWN" || no "PV" "t1=$t1 t2=$t2"

    # F — field errors (validator, direct)
    local bad=0 r
    for r in 'route|5|br-a|any|wan0|any|tcp|80|accept' 'route|4|bad name|any|wan0|any|tcp|80|accept' 'route|4|host|any|wan0|any|tcp|80|accept' \
             'route|4|br-a|2001:db8::1|wan0|any|tcp|80|accept' 'route|6|br-a|any|wan0|192.0.2.1|tcp|80|accept' 'route|4|br-a|any|wan0|any|sctp|80|accept' \
             'route|4|br-a|any|wan0|any|tcp|0|accept' 'route|4|br-a|any|wan0|any|tcp|65536|accept' 'route|4|br-a|any|wan0|any|tcp|90-80|accept' \
             'route|4|br-a|any|wan0|any|tcp|080|accept' 'route|4|br-a|any|wan0|any|tcp|1,,2|accept' 'route|4|br-a|any|wan0|any|tcp|1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17|accept' \
             'route|4|br-a|any|wan0|any|tcp|80|reject' 'route|4|br-a|any|wan0|any|tcp|80' 'route|4|br-a|192.0.2.0/33|wan0|any|tcp|80|accept' \
             'route|4|any|any|host|any|tcp|22|drop' 'hostzone' 'hostzone|any' 'hostzone|host' 'hostzone|bad name' 'hostzone|br-a|c|d|e'; do
        lib "$root" "$SB" "nftban_forward_valid_record '$r'" >/dev/null 2>&1 && { bad=$((bad + 1)); echo "      accepted (wrong): $r"; }
    done
    [[ $bad -eq 0 ]] && ok "F 21 malformed rows refused (route: family, ifname, in-if host, family/address mismatch, proto, ports 0/65536/reversed/leading zero/empty item/17 items, action, missing action, prefix, S4 in-if any to host; hostzone: no interface, any, host, bad name, too many fields)" || no "F field errors" "$bad accepted"

    # R6 — cap 256 per family; the other family is still accepted
    e=$(newetc "c$RANDOM")
    { printf '%s\n' "$LEGACY"; for r in $(seq 1 256); do printf 'route|4|br-a|any|wan0|any|tcp|%s|accept||\n' "$((1000 + r))"; done; } > "$(store "$e")"
    rc=0; out=$(cli "$root" "$e" allow route --family 4 --in br-a --out wan0 --proto tcp --port 9999 --action accept 2>&1) || rc=$?
    local rc6=0; cli "$root" "$e" allow route --family 6 --in br-a --out wan0 --proto tcp --port 9999 --action accept >/dev/null 2>&1 || rc6=$?
    if [[ $rc -eq 1 && "$out" == *"limit 256 per family"* && $rc6 -eq 0 ]]; then ok "R6 257th IPv4 row refused (limit 256 per family); an IPv6 row is still accepted"
    else no "R6 cap" "rc=$rc rc6=$rc6 out=$out"; fi

    # K — key and duplicate rules
    e=$(newetc "k$RANDOM"); printf '%s\n' "$LEGACY" > "$(store "$e")"
    cli "$root" "$e" allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 443,80 --action accept --comment first >/dev/null 2>&1
    before=$(cat "$(store "$e")")
    rc=0; out=$(cli "$root" "$e" allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 443,80 --action accept 2>&1) || rc=$?
    [[ $rc -eq 3 && "$out" == *"already present"* && "$(cat "$(store "$e")")" == "$before" ]] && ok "K1 same tuple + same action -> already present (rc 3), store unchanged" || no "K1" "rc=$rc $out"
    rc=0; out=$(cli "$root" "$e" allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 80,443 --action drop 2>&1) || rc=$?
    [[ $rc -eq 3 && "$out" == *"stored with action accept; remove it first"* && "$(cat "$(store "$e")")" == "$before" ]] && ok "K2 same tuple + other action -> refused (one tuple has one action)" || no "K2" "rc=$rc $out"
    rc=0; out=$(cli "$root" "$e" allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 80,443,80 --action accept --comment other 2>&1) || rc=$?
    [[ $rc -eq 3 && "$(cat "$(store "$e")")" == "$before" ]] && ok "K3/K4 canonical ports (80,443,80 = 443,80) and a different comment -> the same key" || no "K3/K4" "rc=$rc $out"
    rc=0; out=$(cli "$root" "$e" remove route --family 4 --in br-app0 --out wan0 --proto tcp --port 443,80 --action accept 2>&1) || rc=$?
    [[ $rc -eq 1 && "$out" == *"no --action"* ]] && ok "K5a remove with --action refused (the key is the tuple)" || no "K5a" "rc=$rc $out"
    rc=0; cli "$root" "$e" remove route --family 4 --in br-app0 --out wan0 --proto tcp --port 80,443 >/dev/null 2>&1 || rc=$?
    if [[ $rc -eq 0 && "$(grep -c '^route|' "$(store "$e")")" == 0 && "$(grep -v '^route|' "$(store "$e")")" == "$LEGACY" ]]; then ok "K5 remove by key removes the row whatever its action; legacy rows byte-identical (L)"
    else no "K5" "rc=$rc store=$(tr '\n' '|' < "$(store "$e")")"; fi
    rc=0; cli "$root" "$e" remove route --family 4 --in br-app0 --out wan0 --proto tcp --port 80,443 >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 4 ]] && ok "K6 remove of an absent key -> rc 4" || no "K6" "rc=$rc"

    # O — list and CLI text. v1.241 S2: a forward row is applied at rebuild (S1 said "stored only").
    e=$(newetc "o$RANDOM"); printf '%s\n' "$LEGACY" > "$(store "$e")"
    out=$(cli "$root" "$e" allow route --family 4 --in br-app0 --from 198.51.100.0/24 --out wan0 --proto tcp --port 443 --action accept 2>&1)
    local lst; lst=$(cli "$root" "$e" list 2>&1)
    if [[ "$out" == *"Apply with: nftban firewall rebuild --confirm"* && "$out" != *"Stored only"* \
          && "$lst" =~ \ \ route\ r-[0-9a-f]{12}\ \ -\ \ IPv4\ \ br-app0\ 198\.51\.100\.0/24\ -\>\ wan0\ any\ \ tcp\ 443\ \ accept && "$lst" == *"Route rows are applied at rebuild"* ]]; then
        ok "O allow prints the rebuild advice (S2 applies forward rows); list shows 'route r-<id>  -  … accept' + the applied-at-rebuild note"
    else no "O text" "out=$out | list=$lst"; fi
}

# N — v1.241 S4: a host ACCEPT row on an interface without a host zone is not projected (it would
# open nothing); a host DROP row is (fwd_hostzone). Full shapes: forward_route_render_v1241 R20.
render() {
    env -i PATH="/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$1" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" \
        bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$1" "$2"' _ "$REPO/install/nftables/nftables.conf.tpl" "$2"
}

echo "=== forward_route_store_v1241 (S1) ==="
route_suite "$REPO"

e1=$(newetc n1); printf '%s\n' "$LEGACY" > "$(store "$e1")"
e2=$(newetc n2); { printf '%s\n' "$LEGACY"; printf '%s\n' 'route|4|br-app0|any|host|any|tcp|443|accept||'; } > "$(store "$e2")"
e3=$(newetc n3); { printf '%s\n' "$LEGACY"; printf '%s\n' 'route|6|br-app0|any|host|any|any|any|drop||'; } > "$(store "$e3")"
render "$e1" "$SB/n1.nft" 2>/dev/null; render "$e2" "$SB/n2.nft" 2>/dev/null; render "$e3" "$SB/n3.nft" 2>/dev/null
if [[ -s "$SB/n1.nft" ]] && cmp -s "$SB/n1.nft" "$SB/n2.nft" && ! grep -q 'nftban:fwd:route' "$SB/n2.nft" \
   && grep -q 'iifname "br-app0" counter drop comment "nftban:fwd:route:r-' "$SB/n3.nft"; then
    ok "N host ACCEPT row without a host zone: render identical to the store without it; a host DROP row is projected (S4)"
else no "N projection" "$(diff "$SB/n1.nft" "$SB/n2.nft" | sed -n '1,5p' | tr '\n' '|') n3=$(grep -c 'nftban:fwd:route' "$SB/n3.nft" 2>/dev/null)"; fi

# Z — v1.241 S4 CLI: allow hostzone previews (writes nothing) unless --confirm; refusals on uplinks.
e=$(newetc z1); printf '%s\n' "$LEGACY" 'route|4|br-app0|any|host|any|udp|53|accept||' > "$(store "$e")"
before=$(cat "$(store "$e")")
mkdir -p "$SB/zbin"; printf '#!/bin/sh\nprintf "%%s\\n" "udp UNCONN 0 0 0.0.0.0:53 0.0.0.0:*" "tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:*" "tcp LISTEN 0 128 127.0.0.1:631 0.0.0.0:*" "tcp LISTEN 0 128 [::]:8080 [::]:*"\n' > "$SB/zbin/ss"; chmod +x "$SB/zbin/ss"
zcli() { local etc="$1"; shift; env -i PATH="$SB/zbin:$SB/bin:/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$etc" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" \
    bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_forward.sh"; nftban_forward_cli "$@"' _ "$@"; }
out=$(zcli "$e" allow hostzone br-app0 2>&1); rc=$?
if [[ $rc -eq 0 && "$(cat "$(store "$e")")" == "$before" && "$out" == *"Preview: host zone on br-app0 (nothing written)"* \
      && "$out" == *"tcp 22 (bound to 0.0.0.0)"* && "$out" == *"tcp 8080 (bound to ::)"* && "$out" != *" 53 "* && "$out" != *"631"* \
      && "$out" == *"nftban firewall forward allow hostzone br-app0 --confirm"* ]]; then
    ok "Z1 allow hostzone without --confirm: preview lists uncovered listeners (22, 8080), not the covered udp 53 nor loopback 631; store unchanged"
else no "Z1 preview" "rc=$rc $(tr '\n' '|' <<<"$out")"; fi
printf '#!/bin/sh\nexit 1\n' > "$SB/zbin/ss"; for b in netstat lsof; do printf '#!/bin/sh\nexit 1\n' > "$SB/zbin/$b"; chmod +x "$SB/zbin/$b"; done
out=$(zcli "$e" allow hostzone br-app0 2>&1)
[[ "$out" == *"Listeners: UNKNOWN"* && "$(cat "$(store "$e")")" == "$before" ]] && ok "Z2 ss fails -> listeners UNKNOWN (never 'none'), store unchanged" || no "Z2" "$(tr '\n' '|' <<<"$out")"
FL="$REPO/cli/lib/nftban/lib/nftban_forward.sh"
if grep -qE '^[[:space:]]+nftban_port_gather_listeners >/dev/null 2>&1 \|\| exit 1$' "$FL" && ! grep -qE '(^|[^_a-z])ss -' "$FL"; then
    ok "Z6 the preview reads listeners through the shared reader nftban_port_gather_listeners; nftban_forward.sh runs no ss of its own"
else no "Z6 the preview does not use the shared listener reader (or calls ss itself)"; fi
zrd() { env -i PATH="$SB/zbin:/usr/bin:/bin" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" bash -c '
    source "$NFTBAN_LIB_DIR/core/nftban_report_port.sh" >/dev/null 2>&1; set +e
    nftban_port_gather_listeners; echo "STATE=$NFTBAN_PORT_LISTEN_STATE N=${#NFTBAN_PORT_BIND_ADDR[@]}"' 2>&1; }
z7a=$(zrd)
printf '#!/bin/sh\nprintf "%%s\\n" "tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:*" "udp UNCONN 0 0 0.0.0.0:53 0.0.0.0:* users:((\\"named\\",pid=7,fd=3))"\n' > "$SB/zbin/ss"
z7b=$(zrd)
[[ "$z7a" == *"STATE=unreadable N=0"* && "$z7b" == *"STATE=read N=2"* ]] \
    && ok "Z7 shared listener reader: ss/netstat/lsof fail -> STATE=unreadable; a socket without process info is kept (2 of 2)" || no "Z7" "fail: $z7a | read: $z7b"
printf '#!/bin/sh\nexit 1\n' > "$SB/zbin/ss"
out=$(zcli "$e" allow hostzone br-app0 --confirm 2>&1); rc=$?
[[ $rc -eq 0 ]] && grep -q '^hostzone|br-app0||' "$(store "$e")" && ok "Z3 allow hostzone --confirm writes hostzone|br-app0" || no "Z3" "rc=$rc $(tr '\n' '|' <<<"$out")"
out=$(zcli "$e" allow hostzone eth0 --confirm 2>&1); rc=$?
r1=$rc; o1="$out"
out=$(zcli "$e" allow route --family 4 --in eth0 --out host --proto tcp --port 22 --action drop 2>&1); r2=$?; o2="$out"
out=$(zcli "$e" allow uplink br-app0 2>&1); r3=$?; o3="$out"
out=$(zcli "$e" allow route --family 4 --in any --out host --proto tcp --port 22 --action drop 2>&1); r4=$?; o4="$out"
if [[ $r1 -eq 1 && $r2 -eq 1 && $r3 -eq 1 && $r4 -eq 1 && "$o1$o2$o3" == *"is an uplink"*"is an uplink"*"is an uplink"* && "$o4" == *"needs a named in-interface"* ]] \
   && ! grep -qE '^hostzone\|eth0|^route\|4\|eth0\||^uplink\|br-app0' "$(store "$e")"; then
    ok "Z4 refused: host zone on an uplink, host row on an uplink, an uplink that has a host zone, --in any --out host; store unchanged"
else no "Z4" "$r1/$r2/$r3/$r4 $(tr '\n' '|' <<<"$o1$o2$o3$o4")"; fi
out=$(zcli "$e" remove hostzone br-app0 2>&1); rc=$?
[[ $rc -eq 0 ]] && ! grep -q '^hostzone|' "$(store "$e")" && ok "Z5 remove hostzone br-app0" || no "Z5" "rc=$rc $out"

# U — the package/migration store validator
e=$(newetc u0); printf '%s\n' "$LEGACY" > "$(store "$e")"
u0=0; lib "$REPO" "$e" "source \"\$NFTBAN_LIB_DIR/lib/nftban_immutable_owned.sh\" >/dev/null 2>&1; _nfw_store_valid '$(store "$e")'" || u0=$?
printf '%s\n' 'egress|br-x|c|d|e|f' >> "$(store "$e")"
u0b=0; lib "$REPO" "$e" "source \"\$NFTBAN_LIB_DIR/lib/nftban_immutable_owned.sh\" >/dev/null 2>&1; _nfw_store_valid '$(store "$e")'" || u0b=$?
[[ $u0 -eq 0 && $u0b -ne 0 ]] && ok "U0 _nfw_store_valid accepts the read-and-ignored 5th egress field (a migration no longer STOPs on it); a 6th field is still refused" \
    || no "U0 5th egress field" "valid=$u0 six-field=$u0b"
e=$(newetc u); { printf '%s\n' "$LEGACY"; printf '%s\n' 'route|4|br-app0|198.51.100.0/24|wan0|any|tcp|80,443|accept|web|2026-12-14T00:00:00Z' 'route|6|any|any|br-app0|any|icmp|any|accept||' 'route|4|br-app0|any|wan0|any|tcp|25|drop|c|d|mail.block-1' 'hostzone|br-app0|zone|2026-12-15T00:00:00Z'; } > "$(store "$e")"
u1=0; lib "$REPO" "$e" "source \"\$NFTBAN_LIB_DIR/lib/nftban_immutable_owned.sh\" >/dev/null 2>&1; _nfw_store_valid '$(store "$e")'" || u1=$?
printf '%s\n' 'route|4|br-app0|any|wan0|any|tcp|80|maybe||' >> "$(store "$e")"
u2=0; lib "$REPO" "$e" "source \"\$NFTBAN_LIB_DIR/lib/nftban_immutable_owned.sh\" >/dev/null 2>&1; _nfw_store_valid '$(store "$e")'" || u2=$?
e=$(newetc u3); printf '%s\n' 'route|4|br-app0|any|wan0|any|tcp|25|drop|c|d|Bad Label' > "$(store "$e")"
u3=0; lib "$REPO" "$e" "source \"\$NFTBAN_LIB_DIR/lib/nftban_immutable_owned.sh\" >/dev/null 2>&1; _nfw_store_valid '$(store "$e")'" || u3=$?
[[ $u1 -eq 0 && $u2 -ne 0 && $u3 -ne 0 ]] && ok "U _nfw_store_valid accepts route rows (11 fields, and 12 with a label) and a hostzone row, refuses a malformed one (action 'maybe') and a bad label" || no "U store validator" "valid=$u1 malformed=$u2 badlabel=$u3"

# C — v1.240.0 compatibility (frozen copy of the v1.240.0 reader and store validator)
cat > "$SB/v1240_reader.sh" <<'V1240'
_nftban_fwd_valid_ifname() { [[ "$1" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]; }
_nftban_fwd_valid_source() {
    local fam="$1" src="$2" ip prefix
    [[ "$src" == "any" ]] && return 0
    _nftban_fwd_load_validation || return 1
    if [[ "$src" == */* ]]; then
        ip="${src%/*}"; prefix="${src##*/}"
        [[ "$prefix" =~ ^[0-9]{1,3}$ ]] || return 1
        if [[ "$fam" == 4 ]]; then nftban_validate_ipv4 "$ip" && (( prefix <= 32 )); else nftban_validate_ipv6 "$ip" && (( prefix <= 128 )); fi
    else
        if [[ "$fam" == 4 ]]; then nftban_validate_ipv4 "$src"; else nftban_validate_ipv6 "$src"; fi
    fi
}
nftban_forward_valid_record() {
    local line="$1" kind
    local -a f=()
    IFS='|' read -r -a f <<<"$line"
    kind="${f[0]:-}"
    case "$kind" in
        egress|uplink)
            [[ ${#f[@]} -ge 2 ]] || { echo "missing interface"; return 1; }
            _nftban_fwd_valid_ifname "${f[1]}" || { echo "invalid interface name '${f[1]}'"; return 1; } ;;
        publish)
            [[ ${#f[@]} -ge 5 ]] || { echo "publish needs proto|port|family|source"; return 1; }
            [[ "${f[1]}" == tcp || "${f[1]}" == udp ]] || { echo "protocol must be tcp or udp"; return 1; }
            [[ "${f[2]}" =~ ^[1-9][0-9]{0,4}$ ]] && (( f[2] <= 65535 )) || { echo "invalid port '${f[2]}'"; return 1; }
            [[ "${f[3]}" == 4 || "${f[3]}" == 6 ]] || { echo "family must be 4 or 6"; return 1; }
            _nftban_fwd_valid_source "${f[3]}" "${f[4]}" || { echo "invalid IPv${f[3]} source '${f[4]}'"; return 1; } ;;
        *) echo "unknown record type '${kind}'"; return 1 ;;
    esac
    return 0
}
nftban_forward_records() {
    local store n=0 line why
    store="$(nftban_forward_store_path)"
    [[ -e "$store" ]] || return 0
    [[ -r "$store" ]] || { echo "nftban: forward store unreadable: $store" >&2; return 2; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        [[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue
        if why=$(nftban_forward_valid_record "$line"); then
            printf '%s\n' "$line"
        else
            echo "nftban: $store:$n: invalid record skipped ($why): $line" >&2
        fi
    done < "$store"
    return 0
}
V1240
cat > "$SB/v1240_storevalid.sh" <<'V1240'
_nfw_store_valid() {
    [ -e "$1" ] || return 0
    [ -r "$1" ] || return 1
    # Whole-output capture (no early-exit reader): a non-empty remainder is an invalid line.
    _nfs_bad=$(grep -vE '^[[:space:]]*(#.*)?$' "$1" \
        | grep -vE '^(egress|uplink)\|[A-Za-z0-9_.:-]{1,15}(\|[^|]*){0,2}$' \
        | grep -vE '^publish\|(tcp|udp)\|[1-9][0-9]{0,4}\|[46]\|[0-9a-fA-F.:/]+(\|[^|]*){0,2}$|^publish\|(tcp|udp)\|[1-9][0-9]{0,4}\|[46]\|any(\|[^|]*){0,2}$') || :
    [ -z "$_nfs_bad" ]
}
V1240
if git -C "$REPO" cat-file -e v1.240.0 2>/dev/null; then
    t=$(git -C "$REPO" show v1.240.0:cli/lib/nftban/lib/nftban_forward.sh | sed -n '/^_nftban_fwd_valid_ifname()/p;/^_nftban_fwd_valid_source()/,/^}/p;/^nftban_forward_valid_record()/,/^}/p;/^nftban_forward_records()/,/^}/p')
    u=$(git -C "$REPO" show v1.240.0:cli/lib/nftban/lib/nftban_immutable_owned.sh | sed -n '/^_nfw_store_valid()/,/^}/p')
    [[ "$t" == "$(cat "$SB/v1240_reader.sh")" && "$u" == "$(cat "$SB/v1240_storevalid.sh")" ]] \
        && ok "C0 the frozen v1.240.0 fixtures are byte-equal to the v1.240.0 tag" || no "C0 frozen fixture differs from the v1.240.0 tag"
else
    echo "  [INFO] C0 v1.240.0 tag not reachable here (shallow clone): fixture integrity not re-checked"
fi
e=$(newetc c); { printf '%s\n' "$LEGACY"; printf '%s\n' 'route|4|br-app0|any|wan0|any|tcp|443|accept||' 'route|6|br-app0|any|wan0|any|any|any|drop||'; } > "$(store "$e")"
crc=0; cout=$(env -i PATH="/usr/bin:/bin" LANG=C NFTBAN_CONFIG_DIR="$e" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" \
    bash -c 'nftban_forward_store_path() { printf "%s" "$NFTBAN_CONFIG_DIR/forward.d/forward.conf"; }
             _nftban_fwd_load_validation() { declare -F nftban_validate_ipv4 >/dev/null 2>&1 || source "$NFTBAN_LIB_DIR/lib/validation.sh"; }
             source "$1"; nftban_forward_records 2>"$2"' _ "$SB/v1240_reader.sh" "$SB/c.err") || crc=$?
if [[ $crc -eq 0 && "$cout" == "$(printf '%s\n' "$LEGACY" | grep -v '^#')" && "$(grep -c "unknown record type 'route'" "$SB/c.err")" == 2 ]]; then
    ok "C1 v1.240.0 reader: route rows skipped with a stderr line each, rc 0, every legacy row returned (a downgrade never fails the store; route paths fall to the drop policy)"
else no "C1 v1.240.0 reader" "rc=$crc out=$(tr '\n' '|' <<<"$cout") err=$(tr '\n' '|' < "$SB/c.err")"; fi
c2=0; bash -c 'source "$1"; _nfw_store_valid "$2"' _ "$SB/v1240_storevalid.sh" "$(store "$e")" || c2=$?
[[ $c2 -ne 0 ]] && ok "C2 v1.240.0 _nfw_store_valid refuses route rows (known downgrade limit: forward migrate / an approved upgrade migration STOPs, nothing written)" \
    || no "C2 v1.240.0 store validator accepted route rows (fixture wrong?)"

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (V, R*, K1, K2, O must FAIL there) ---"
    p0=$PASS; f0=$FAIL
    route_suite "$FWD_REF_ROOT" >/dev/null 2>&1
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -ge 9 ]]; then ok "negative control: $nf route arms fail on the reference tree"
    else no "negative control: only $nf route arms failed on the reference tree"; fi
fi

# --- WR (v1.241 row 1294, lead GO 2026-12-16): a default-route (WAN) interface is never classified
# internal silently. (a) allow route/hostzone with it as in-interface is refused unless it is a
# declared uplink; (b) a pre-existing row is warned about in status and health; (c) an unreadable
# default route is UNKNOWN: status says so and the CLI refuses.
echo "--- WR default-route interface (row 1294) ---"
e=$(newetc wr); printf '%s\n' "$LEGACY" > "$(store "$e")"; before=$(cat "$(store "$e")")
rc=0; out=$(cli "$REPO" "$e" allow route --family 4 --in wan9 --out br-app0 --proto tcp --port 22 --action drop 2>&1) || rc=$?
if [[ $rc -ne 0 && "$out" == *"wan9 carries the default route and is not a declared uplink"* && "$out" == *"nftban firewall forward allow uplink wan9"* && "$(cat "$(store "$e")")" == "$before" ]]; then
    ok "WR1 (a) route --in <default-route interface> refused with the uplink command; store unchanged"
else no "WR1 (a) route on the default-route interface" "rc=$rc out=${out:0:200}"; fi
rc=0; out=$(cli "$REPO" "$e" allow hostzone wan9 --confirm 2>&1) || rc=$?
[[ $rc -ne 0 && "$out" == *"wan9 carries the default route"* && "$(cat "$(store "$e")")" == "$before" ]] \
    && ok "WR2 (a) hostzone on the default-route interface refused; store unchanged" || no "WR2 (a) hostzone on the default-route interface" "rc=$rc out=${out:0:200}"
rc=0; cli "$REPO" "$e" allow uplink wan9 >/dev/null 2>&1 || rc=$?
rc2=0; out=$(cli "$REPO" "$e" allow route --family 4 --in wan9 --out br-app0 --proto tcp --port 22 --action drop 2>&1) || rc2=$?
[[ $rc -eq 0 && $rc2 -eq 0 ]] && grep -q '^route|4|wan9|any|br-app0|any|tcp|22|drop|' "$(store "$e")" \
    && ok "WR3 (a) after 'allow uplink wan9' the same route row is accepted" || no "WR3 (a) accepted after the uplink declaration" "rc=$rc rc2=$rc2 out=${out:0:200}"
rc=0; out=$(cli "$REPO" "$e" allow route --family 4 --in br-app0 --out wan9 --proto tcp --port 443 --action accept 2>&1) || rc=$?
[[ $rc -eq 0 ]] && ok "WR3b a route whose in-interface is not the default-route interface is unaffected" || no "WR3b ordinary route refused" "rc=$rc out=${out:0:200}"
# (b) a pre-existing (hand-written / pre-v1.241) row on the default-route interface, no uplink.
e=$(newetc wrb); { printf '%s\n' 'egress|docker0|t|d'; printf '%s\n' 'route|4|wan9|any|br-app0|any|tcp|5432|accept||'; } > "$(store "$e")"
out=$(lib "$REPO" "$e" '_nftban_fwd_default_route_internal; echo "rc=$?"')
[[ "$out" == *"WARNING: default-route interface wan9 is classified internal: feed/CIDR bans do not apply to forwarded traffic from it; declare it an uplink: nftban firewall forward allow uplink wan9"* && "$out" == *"rc=0"* ]] \
    && ok "WR4 (b) a pre-existing row on the default-route interface is reported (WARNING naming wan9)" || no "WR4 (b) warning" "${out:0:300}"
out=$(lib "$REPO" "$e" 'nftban_forward_status' 2>&1)
[[ "$out" == *"Ban scope"* && "$out" == *"default-route interface wan9 is classified internal"* ]] \
    && ok "WR5 (b) forward status prints the warning under 'Ban scope'" || no "WR5 (b) status warning" "$(grep -n -A2 'Ban scope' <<<"$out" | sed -n 1,3p)"
hout=$(env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" LANG=C NFTBAN_CONFIG_DIR="$e" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" \
    bash -c 'declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; NFTBAN_HEALTH_WARNINGS=(); HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_UNKNOWN=6
             source "$NFTBAN_LIB_DIR/lib/nftban_forward.sh"; source "$NFTBAN_LIB_DIR/core/nftban_health_checks_security.sh" >/dev/null 2>&1
             rc=0; nftban_health_check_forward_wan_internal || rc=$?
             echo "rc=$rc res=${NFTBAN_HEALTH_RESULTS[forward_wan_internal]} warn=${NFTBAN_HEALTH_WARNINGS[*]}"' 2>&1)
[[ "$hout" == *"rc=1 res=1 warn=FWD-WAN-CLASSIFIED-INTERNAL: default-route interface wan9 is classified internal"* ]] \
    && ok "WR6 (b) health check forward_wan_internal = WARNING naming wan9" || no "WR6 (b) health warning" "${hout:0:300}"
out=$(lib "$REPO" "$e" "printf 'uplink|wan9||d\n' >> \"\$NFTBAN_CONFIG_DIR/forward.d/forward.conf\"; _nftban_fwd_default_route_internal; echo \"rc=\$?\"")
[[ "$out" == "rc=0" ]] && ok "WR7 (b) once wan9 is a declared uplink there is no warning" || no "WR7 no warning after uplink" "${out:0:200}"
# (c) the default route cannot be read.
: > "$SB/ip.fail"
e=$(newetc wrc); printf '%s\n' "$LEGACY" > "$(store "$e")"; before=$(cat "$(store "$e")")
rc=0; out=$(cli "$REPO" "$e" allow route --family 4 --in br-app0 --out wan9 --proto tcp --port 443 --action accept 2>&1) || rc=$?
[[ $rc -ne 0 && "$out" == *"default route could not be read (UNKNOWN)"* && "$(cat "$(store "$e")")" == "$before" ]] \
    && ok "WR8 (c) unreadable default route: allow route refused with the UNKNOWN reason; store unchanged" || no "WR8 (c) refusal" "rc=$rc out=${out:0:200}"
rc=0; cli "$REPO" "$e" allow route --family 4 --in any --out wan9 --proto tcp --port 443 --action accept >/dev/null 2>&1 || rc=$?
[[ $rc -eq 0 ]] && ok "WR8b --in any joins no classification: accepted with the route table unreadable" || no "WR8b --in any refused" "rc=$rc"
out=$(lib "$REPO" "$e" '_nftban_fwd_default_route_internal; echo "rc=$?"')
[[ "$out" == *"UNKNOWN (the default route could not be read"* && "$out" == *"rc=2"* ]] && ok "WR9 (c) the reader says UNKNOWN (rc 2), never 'no warning'" || no "WR9 (c) reader" "${out:0:200}"
out=$(lib "$REPO" "$e" 'nftban_forward_status' 2>&1)
[[ "$out" == *"Ban scope"* && "$out" == *"UNKNOWN (the default route could not be read"* ]] && ok "WR10 (c) forward status shows UNKNOWN under 'Ban scope'" || no "WR10 (c) status UNKNOWN" "$(grep -n -A2 'Ban scope' <<<"$out" | sed -n 1,3p)"
hout=$(env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" LANG=C NFTBAN_CONFIG_DIR="$e" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" \
    bash -c 'declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; NFTBAN_HEALTH_WARNINGS=(); HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_UNKNOWN=6
             source "$NFTBAN_LIB_DIR/lib/nftban_forward.sh"; source "$NFTBAN_LIB_DIR/core/nftban_health_checks_security.sh" >/dev/null 2>&1
             rc=0; nftban_health_check_forward_wan_internal || rc=$?
             echo "rc=$rc res=${NFTBAN_HEALTH_RESULTS[forward_wan_internal]} issue=${NFTBAN_HEALTH_ISSUES[forward_wan_internal]}"' 2>&1)
[[ "$hout" == *"res=6 issue=UNKNOWN (the default route could not be read"* ]] && ok "WR11 (c) health forward_wan_internal = UNKNOWN, never OK" || no "WR11 (c) health UNKNOWN" "${hout:0:300}"
rm -f "$SB/ip.fail"

# --- WN (v1.241 row 1294): the forward-scope notes of `nftban ban <CIDR>` and of `nftban emulate`
# (the live bash emulate path; nftban-core is not on the CLI PATH) name the internal interfaces
# from fwd_antispoof_ifaces, and say UNKNOWN when that set cannot be read (never "none").
echo "--- WN forward-scope notes (row 1294) ---"
mkdir -p "$SB/nbin"
cat > "$SB/nbin/nft" <<EOF
#!/bin/sh
[ -e "$SB/nft.fail" ] && { echo "Error: Could not process rule: Operation not permitted" >&2; exit 1; }
[ "\$*" = "-j list set ip nftban fwd_antispoof_ifaces" ] && { echo '{"nftables": [{"metainfo": {}}, {"set": {"family": "ip", "name": "fwd_antispoof_ifaces", "table": "nftban", "type": "ifname", "elem": ["br-app0", "docker0"]}}]}'; exit 0; }
[ "\$*" = "-j list set ip6 nftban fwd_antispoof_ifaces" ] && { echo '{"nftables": [{"metainfo": {}}, {"set": {"family": "ip6", "name": "fwd_antispoof_ifaces", "table": "nftban", "type": "ifname"}}]}'; exit 0; }
exit 1
EOF
chmod +x "$SB/nbin/nft"
wn(){ env -i PATH="$SB/nbin:/usr/bin:/bin" HOME="$SB" LANG=C NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" bash -c "$1" 2>&1; }
banfn='source <(sed -n "/^_nftban_ban_cidr_scope_note() {/,/^}/p" "$NFTBAN_LIB_DIR/cli/cmd_ban.sh")'
emufn='source <(sed -n -e "/^_nftban_emulate_scope() {/,/^}/p" -e "/^_nftban_emulate_ban_scope() {/,/^}/p" "$NFTBAN_LIB_DIR/core/nftban_emulate.sh")'
# ip route get stub: the container range routes to br-app0, the rest to wan9; $SB/iproute.fail = unreadable
cat > "$SB/nbin/ip" <<EOF
#!/bin/sh
[ -e "$SB/iproute.fail" ] && exit 2
case "\$*" in
    "-o route get 192.0.2.6"*) echo "192.0.2.67 dev br-app0 src 192.0.2.65 uid 0 \\    cache" ;;
    "-o route get "*) echo "\$4 via 192.0.2.1 dev wan9 src 192.0.2.2 uid 0 \\    cache" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$SB/nbin/ip"
out=$(wn "$banfn; _nftban_ban_cidr_scope_note 198.51.100.0/24")
[[ "$out" == "Note: bans do not apply to traffic entering from internal interfaces (br-app0, docker0); internal networks are governed by port/route policy: nftban firewall forward allow route --family 4 --in IF --from 198.51.100.0/24 --out any --proto any --action drop" ]] \
    && ok "WN1 ban CIDR note names the internal interfaces and the route drop command" || no "WN1" "$out"
out=$(wn "$banfn; _nftban_ban_cidr_scope_note 2001:db8::/48")
[[ "$out" == *"(none classified)"*"--family 6"* ]] && ok "WN2 empty IPv6 set = 'none classified', family 6" || no "WN2" "$out"
out=$(wn "$emufn; _nftban_emulate_ban_scope ip 198.51.100.7 blacklist_ipv4 198.51.100.0/24")
[[ "$out" == "block|The address 198.51.100.7 is part of 198.51.100.0/24, which is in blacklist_ipv4. Bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only; they do not apply to traffic entering from internal interfaces (br-app0, docker0)." ]] \
    && ok "WN3 emulate: a WAN address in a ban set = block, with the scope note naming the internal interfaces" || no "WN3" "$out"
out=$(wn "$emufn; _nftban_emulate_ban_scope ip 192.0.2.67 blacklist_manual_ipv4 192.0.2.67")
[[ "$out" == "allow|The address 192.0.2.67 is in blacklist_manual_ipv4 (192.0.2.67), but its traffic enters on internal interface br-app0: bans do not apply to internal networks; port/route policy governs it"* ]] \
    && ok "WN3a emulate: a container address in a ban set = allow (internal network), naming br-app0 and the route policy" || no "WN3a" "$out"
grep -q '_bsc=$(_nftban_emulate_ban_scope "$family" "$ip" "$manual_set" "$manual_match")' "$REPO/cli/lib/nftban/core/nftban_emulate.sh" \
    && grep -q '_bsc=$(_nftban_emulate_ban_scope "$family" "$ip" "$blacklist_set" "$bl_match")' "$REPO/cli/lib/nftban/core/nftban_emulate.sh" \
    && [[ $(grep -c 'if \[\[ -n "$\(manual\|bl\)_match" && "$chain" != output \]\]; then' "$REPO/cli/lib/nftban/core/nftban_emulate.sh") -eq 2 ]] \
    && ok "WN3b both ban-set branches (manual and blacklist) use the scope on input/forward, not on output" || no "WN3b emulate wiring"
grep -q '\[\[ $exit_code -eq 0 && "$ip" == \*/\* \]\] && _nftban_ban_cidr_scope_note "$ip"' "$REPO/cli/lib/nftban/cli/cmd_ban.sh" \
    && ok "WN3c the ban note is printed after a successful CIDR ban only" || no "WN3c ban wiring"
: > "$SB/nft.fail"
out=$(wn "$banfn; _nftban_ban_cidr_scope_note 198.51.100.0/24")
[[ "$out" == *"(UNKNOWN: the internal-interface classification could not be read)"* && "$out" != *"none classified"* ]] && ok "WN4 unreadable set: the ban note says UNKNOWN" || no "WN4" "$out"
out=$(wn "$emufn; _nftban_emulate_ban_scope ip 198.51.100.7 blacklist_ipv4 198.51.100.0/24")
[[ "$out" == "block|"*"Scope UNKNOWN: the internal-interface classification (fwd_antispoof_ifaces) could not be read"* ]] && ok "WN5 unreadable set: emulate keeps block and says Scope UNKNOWN (never assumed external)" || no "WN5" "$out"
rm -f "$SB/nft.fail"; : > "$SB/iproute.fail"
out=$(wn "$emufn; _nftban_emulate_ban_scope ip 192.0.2.67 blacklist_manual_ipv4 192.0.2.67")
[[ "$out" == "block|"*"Scope UNKNOWN: the route to 192.0.2.67 could not be read"* ]] && ok "WN6 unreadable route: emulate keeps block and says Scope UNKNOWN" || no "WN6" "$out"
rm -f "$SB/iproute.fail"
rm -f "$SB/nft.fail"

# Row 1317: help and status state the ban scope of the owner FINAL policy (bans apply to WAN
# ingress only; internal networks are governed by port/route rows), never "both directions".
e=$(newetc scope)
for fn in nftban_forward_usage nftban_forward_status; do
    out=$(lib "$REPO" "$e" "$fn" 2>&1 | tr -s ' \n' '  ')
    [[ "$out" == *"Bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only"* || "$out" == *"bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only"* ]] \
        && [[ "$out" == *"internal interfaces is governed by the port/route rows"* && "$out" != *"both directions"* ]] \
        && ok "SC1 $fn states WAN-ingress ban scope, never 'both directions'" || no "SC1 $fn scope wording" "$(grep -o '.\{0,40\}both directions.\{0,20\}\|[Bb]ans[^;.]*' <<<"$out" | sed -n 1,2p)"
done
# HD-05 (external validation review): help says rows are keyed by interface name and how to keep
# a Docker compose bridge stable (the new br-<id> does not inherit the rows).
out=$(lib "$REPO" "$e" nftban_forward_usage 2>&1 | tr -s ' \n' '  ')
[[ "$out" == *"Rows are keyed by interface name. Docker recreates br-<id> on compose down/up; pin the name (driver_opts com.docker.network.bridge.name) or re-add the rows"* ]] \
    && ok "SC2 help: rows keyed by interface name; pin the Docker bridge name or re-add the rows" || no "SC2 help dynamic bridge" "$(grep -o 'Rows are[^.]*' <<<"$out")"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
