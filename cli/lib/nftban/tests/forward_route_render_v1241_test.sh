#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - unified forwarding S2: route rows projected into the forward chain
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_route_render_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 unified forwarding S2 (20_ FINAL §3, owner N1 GO 2026-12-14). Drives the REAL lib/nftban_forward.sh and the REAL _firewall_substitute_placeholders over the REAL template. R0 empty store: no route rule, empty anti-spoof set, no placeholder left. R1 legacy store (egress/uplink/publish only): no route rule, the anti-spoof set holds exactly the egress interfaces, the legacy rules are unchanged. R2 exact rule text per row shape (tcp port list, udp single port with a destination, icmp v4 and v6, proto any, in-interface any, out-interface any, a port range, an uplink as in-interface). R3 order in each family: antispoof, every DROP row, every ACCEPT row, then the legacy egress/publish accepts (owner N1: an explicit drop beats a legacy allow; deny before accept). R4 the rule tag number is the row number `forward list` shows. R5 anti-spoof set per family = egress interfaces + non-uplink route in-interfaces, each once. R6 out-interface host rows are not rendered (S4). R7 the row comment never reaches nft. R8 an invalid route line REFUSES the render (a skipped drop row would silently widen), while an invalid legacy line is still only skipped. R9 cap: 257 IPv4 rows refuse the render, 256 render 256 rules. R10 nft -c parses the R2 render (only where nft can validate; otherwise NOT_EXECUTED). R11 the boot projection, generated through the same render authority, carries the same route rules and anti-spoof elements (render-boot diff). R12 CLI wording: list and allow say a rebuild applies forward rows; host rows stay stored only. Set FWD_REF_ROOT=<tree> to run the arms against another tree (negative control: most arms fail on the S1 tree). Documentation addresses only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/boot_projection.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,awk,grep,sed,mktemp,nft"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_route_render_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward-policy"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${FWD_REF_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIBDIR="$REPO/cli/lib/nftban"
TPL="$REPO/install/nftables/nftables.conf.tpl"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
ne(){ echo "  NOT_EXECUTED: $1"; }

echo "=== v1.241 S2: route rows in the forward chain (render) ==="
[[ -n "${FWD_REF_ROOT:-}" ]] && echo "  (reference tree: $REPO)"
[[ -f "$LIBDIR/lib/nftban_forward.sh" && -f "$TPL" ]] || { echo "  NOT_EXECUTED: subject missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/etc/forward.d" "$SB/bin"
cat > "$SB/bin/id" <<'EOF'
#!/bin/sh
[ "$1" = "-u" ] && { echo 0; exit 0; }
exec /usr/bin/id "$@"
EOF
chmod +x "$SB/bin/id"
STORE="$SB/etc/forward.d/forward.conf"
lib() { env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$LIBDIR" bash -c 'source "$1/lib/nftban_forward.sh"; shift; eval "$*"' _ "$LIBDIR" "$@"; }
render() { env -i PATH="/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$LIBDIR" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$1"; }
# chain <file> <ip|ip6> : the forward chain of that family's nftban table
chain() { awk -v t="table $2 nftban {" '$0==t{p=1} p&&/^    chain forward \{/{c=1} c{print} c&&/^    \}/{exit}' "$1"; }
# setblk <file> <ip|ip6> <set> : that set's block
setblk() { awk -v t="table $2 nftban {" -v s="    set $3 {" '$0==t{p=1} p&&$0==s{c=1} c{print} c&&/^    \}/{exit}' "$1"; }
# tags <chain text> : the nftban:fwd:<id> sequence of the rules
tags() { grep -oE 'comment "nftban:fwd:[a-z0-9:-]+"' <<<"$1" | sed 's/.*fwd:\([a-z0-9:-]*\)"/\1/' | paste -sd' ' -; }

# --- R0 empty store ------------------------------------------------------------
: > "$STORE"; rc=0; render "$SB/r0.nft" 2>"$SB/r0.err" || rc=$?
c4=$(chain "$SB/r0.nft" ip); s4=$(setblk "$SB/r0.nft" ip fwd_antispoof_ifaces)
if [[ $rc -eq 0 && -s "$SB/r0.nft" ]] && ! grep -q '__[A-Z0-9_]*__' "$SB/r0.nft" && ! grep -q 'nftban:fwd:route' "$SB/r0.nft" \
   && [[ -n "$s4" && "$s4" != *elements* && "$c4" == *'iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment "nftban:fwd:antispoof"'* ]]; then
    ok "R0 empty store: no route rule, empty fwd_antispoof_ifaces, no placeholder left"
else no "R0 empty store" "rc=$rc set=[${s4//$'\n'/ }] $(sed -n 1p "$SB/r0.err")"; fi

# --- R1 legacy store -------------------------------------------------------------
printf '%s\n' 'egress|docker0|t|d' 'egress|br-938df9175c79|t|d' 'uplink|eth0|t|d' 'publish|tcp|18080|4|any|t|d' 'publish|udp|5353|6|2001:db8::/32|t|d' > "$STORE"
rc=0; render "$SB/r1.nft" 2>"$SB/r1.err" || rc=$?
r1ok=1
for fam in ip ip6; do
    c=$(chain "$SB/r1.nft" "$fam"); s=$(setblk "$SB/r1.nft" "$fam" fwd_antispoof_ifaces)
    [[ "$s" == *'elements = { "docker0", "br-938df9175c79" }'* ]] || { r1ok=0; echo "      $fam antispoof set: ${s//$'\n'/ }"; }
    [[ "$(tags "$c")" == "ban-manual ban ct invalid antispoof egress publish-tcp publish-udp" ]] || { r1ok=0; echo "      $fam tags: $(tags "$c")"; }
    [[ "$c" == *'iifname @fwd_egress_ifaces oifname @fwd_uplink_ifaces counter accept comment "nftban:fwd:egress"'* ]] || { r1ok=0; echo "      $fam egress rule changed"; }
done
[[ $rc -eq 0 && $r1ok -eq 1 ]] && ok "R1 legacy store: no route rule; anti-spoof set = the egress interfaces (both families); egress/publish rules unchanged" || no "R1 legacy store" "rc=$rc"

# --- R2..R7 one store with every row shape -----------------------------------------
printf '%s\n' \
    'egress|docker0|t|d' \
    'uplink|wan0|t|d' \
    'route|4|br-app0|198.51.100.0/24|wan0|any|tcp|80,443|accept|zz-comment-marker|d' \
    'route|6|br-app0|2001:db8:1::/64|wan0|2001:db8:ff::/48|udp|53|accept|t|d' \
    'route|4|br-app0|any|any|203.0.113.0/24|icmp|any|drop|t|d' \
    'route|4|any|any|wan0|any|any|any|accept|t|d' \
    'route|6|br-app1|any|wan0|any|icmp|any|drop|t|d' \
    'route|4|br-app1|any|host|any|tcp|22|accept|t|d' \
    'route|4|br-app0|any|wan0|any|tcp|1000-2000|drop|t|d' \
    'route|4|wan0|any|br-app0|any|tcp|8080|accept|t|d' > "$STORE"
rc=0; render "$SB/r2.nft" 2>"$SB/r2.err" || rc=$?
c4=$(chain "$SB/r2.nft" ip); c6=$(chain "$SB/r2.nft" ip6)
declare -A WANT=(
    [1]='        iifname "br-app0" ip saddr 198.51.100.0/24 oifname "wan0" tcp dport { 80, 443 } counter accept comment "nftban:fwd:route:1"'
    [2]='        iifname "br-app0" ip6 saddr 2001:db8:1::/64 oifname "wan0" ip6 daddr 2001:db8:ff::/48 udp dport 53 counter accept comment "nftban:fwd:route:2"'
    [3]='        iifname "br-app0" ip daddr 203.0.113.0/24 meta l4proto icmp counter drop comment "nftban:fwd:route:3"'
    [4]='        oifname "wan0" counter accept comment "nftban:fwd:route:4"'
    [5]='        iifname "br-app1" oifname "wan0" meta l4proto ipv6-icmp counter drop comment "nftban:fwd:route:5"'
    [7]='        iifname "br-app0" oifname "wan0" tcp dport 1000-2000 counter drop comment "nftban:fwd:route:7"'
    [8]='        iifname "wan0" oifname "br-app0" tcp dport 8080 counter accept comment "nftban:fwd:route:8"'
)
r2ok=1
for n in 1 3 4 7 8; do grep -qxF -- "${WANT[$n]}" <<<"$c4" || { r2ok=0; echo "      IPv4 rule #$n missing or different; got: $(grep -F "route:$n\"" <<<"$c4")"; }; done
for n in 2 5; do grep -qxF -- "${WANT[$n]}" <<<"$c6" || { r2ok=0; echo "      IPv6 rule #$n missing or different; got: $(grep -F "route:$n\"" <<<"$c6")"; }; done
[[ $rc -eq 0 && $r2ok -eq 1 ]] && ok "R2 exact rule text: port list, single port + destination, icmp v4/v6, proto any, in any, out any, port range, uplink as in-interface" \
    || no "R2 rule text" "rc=$rc $(sed -n 1p "$SB/r2.err")"

t4=$(tags "$c4"); t6=$(tags "$c6")
[[ "$t4" == "ban-manual ban ct invalid antispoof route:3 route:7 route:1 route:4 route:8 egress publish-tcp publish-udp" \
   && "$t6" == "ban-manual ban ct invalid antispoof route:5 route:2 egress publish-tcp publish-udp" ]] \
    && ok "R3 order per family: antispoof, DROP rows, ACCEPT rows, then the legacy egress/publish accepts" \
    || no "R3 order" "ip: $t4 | ip6: $t6"

lst=$(lib "nftban_forward_list" 2>&1)
if grep -qF 'route #4  IPv4  any any -> wan0 any  any any  accept' <<<"$lst" && grep -qF 'route #8  IPv4  wan0 any -> br-app0 any  tcp 8080  accept' <<<"$lst" \
   && grep -qF 'route #5  IPv6  br-app1 any -> wan0 any  icmp any  drop' <<<"$lst"; then
    ok "R4 rule tag nftban:fwd:route:<n> = the row number forward list shows (#4, #5, #8)"
else no "R4 numbering" "$(grep -F 'route #' <<<"$lst" | paste -sd'|' -)"; fi

s4=$(setblk "$SB/r2.nft" ip fwd_antispoof_ifaces); s6=$(setblk "$SB/r2.nft" ip6 fwd_antispoof_ifaces)
[[ "$s4" == *'elements = { "docker0", "br-app0" }'* && "$s6" == *'elements = { "docker0", "br-app0", "br-app1" }'* ]] \
    && ok "R5 anti-spoof set: egress + non-uplink route in-interfaces per family, once each (wan0 uplink and the host-only br-app1 row excluded from ip)" \
    || no "R5 anti-spoof set" "ip=[${s4//$'\n'/ }] ip6=[${s6//$'\n'/ }]"

! grep -q 'nftban:fwd:route:6"' "$SB/r2.nft" && [[ $rc -eq 0 ]] && ok "R6 out-interface host row (#6) is not rendered (INPUT projection is S4)" || no "R6 host row rendered"
! grep -q 'zz-comment-marker' "$SB/r2.nft" && [[ $rc -eq 0 ]] && ok "R7 the row comment never reaches nft" || no "R7 comment copied into nft"

# --- R8 invalid lines --------------------------------------------------------------
printf '%s\n' 'egress|docker0|t|d' 'route|4|br-app0|any|wan0|any|tcp|80|drop|t|d' 'route|4|br-app0|any|br-app0|any|tcp|80|drop|t|d' > "$STORE"
rm -f "$SB/r8.nft"; rc=0; render "$SB/r8.nft" 2>"$SB/r8.err" || rc=$?
r8a=0; [[ $rc -ne 0 ]] && grep -q 'invalid route row' "$SB/r8.err" && grep -q 'render refused' "$SB/r8.err" && [[ ! -s "$SB/r8.nft" ]] && r8a=1
printf '%s\n' 'egress|docker0|t|d' 'nonsense|x' 'route|4|br-app0|any|wan0|any|tcp|80|drop|t|d' > "$STORE"
rc2=0; render "$SB/r8b.nft" 2>"$SB/r8b.err" || rc2=$?
r8b=0; [[ $rc2 -eq 0 ]] && grep -q 'invalid record skipped' "$SB/r8b.err" && grep -q 'nftban:fwd:route:1"' "$SB/r8b.nft" && r8b=1
[[ $r8a -eq 1 && $r8b -eq 1 ]] && ok "R8 an invalid route line refuses the render (nothing written); an invalid legacy line is still only skipped" \
    || no "R8 invalid lines" "route: rc=$rc $(sed -n 1p "$SB/r8.err") | legacy: rc=$rc2"

# --- R9 cap -------------------------------------------------------------------------
{ for p in $(seq 1 256); do echo "route|4|br-app0|any|wan0|any|tcp|$p|accept|t|d"; done; echo 'route|6|br-app0|any|wan0|any|tcp|1|accept|t|d'; } > "$STORE"
rc=0; render "$SB/r9a.nft" 2>"$SB/r9a.err" || rc=$?
n9=$(grep -c 'nftban:fwd:route:' "$SB/r9a.nft" 2>/dev/null || true)
echo 'route|4|br-app0|any|wan0|any|tcp|257|accept|t|d' >> "$STORE"
rm -f "$SB/r9b.nft"; rcb=0; render "$SB/r9b.nft" 2>"$SB/r9b.err" || rcb=$?
[[ $rc -eq 0 && "$n9" -eq 257 && $rcb -ne 0 && ! -s "$SB/r9b.nft" ]] && grep -q 'limit of 256 per family (IPv4 257, IPv6 1)' "$SB/r9b.err" \
    && ok "R9 cap: 256 IPv4 rows (+1 IPv6) render 257 rules; a 257th IPv4 row refuses the render" \
    || no "R9 cap" "rc=$rc rules=$n9 rc257=$rcb $(sed -n 1p "$SB/r9b.err")"

# --- R10 nft -c on the R2 render ------------------------------------------------------
can=0
if command -v nft >/dev/null 2>&1; then
    printf 'table ip f2a1probe {\n}\n' > "$SB/probe.nft"
    if [[ "$(id -u)" -eq 0 ]] && nft -c -f "$SB/probe.nft" >/dev/null 2>&1; then can=1; NFTC=(nft -c -f)
    elif command -v unshare >/dev/null 2>&1 && unshare -rn nft -c -f "$SB/probe.nft" >/dev/null 2>&1; then can=1; NFTC=(unshare -rn nft -c -f); fi
fi
if [[ $can -eq 1 && -s "$SB/r2.nft" ]]; then
    if out=$("${NFTC[@]}" "$SB/r2.nft" 2>&1); then ok "R10 nft -c parses the render with every row shape ($(nft --version 2>/dev/null))"
    else no "R10 nft -c" "$(sed -n 1,3p <<<"$out")"; fi
else ne "R10 nft -c (nft cannot validate here)"; fi

# --- R11 boot projection carries the same rows -----------------------------------------
# Same store as R2. The boot projection is generated through the same render authority with a
# deterministic stand-in for `nftban-core ports render-effective` (boot_projection_v1229_13
# precedent). Where nft cannot validate, the validator is replaced: validity is R10's subject.
printf '%s\n' \
    'egress|docker0|t|d' 'uplink|wan0|t|d' \
    'route|4|br-app0|198.51.100.0/24|wan0|any|tcp|80,443|accept|t|d' \
    'route|6|br-app0|2001:db8:1::/64|wan0|2001:db8:ff::/48|udp|53|accept|t|d' \
    'route|4|br-app0|any|any|203.0.113.0/24|icmp|any|drop|t|d' \
    'route|6|br-app1|any|wan0|any|icmp|any|drop|t|d' > "$STORE"
mkdir -p "$SB/blib/lib" "$SB/blib/bin" "$SB/etc/ports.d"
cp "$LIBDIR/lib/nftban_forward.sh" "$LIBDIR/lib/validation.sh" "$LIBDIR/lib/env.sh" "$SB/blib/lib/" 2>/dev/null
printf '22/T/I\n' > "$SB/etc/ports.d/00-ssh.conf"
cat > "$SB/blib/bin/nftban-core" <<'CORE'
#!/usr/bin/env bash
[[ "$1 $2" == "ports render-effective" ]] || exit 2
echo "NFTBAN_SVC_TCP_IN=${NFTBAN_EFFECTIVE_SSH_PORTS:-22}, 80, 443"
echo "NFTBAN_SVC_TCP_OUT=53, 80, 443"
echo "NFTBAN_SVC_UDP_IN="
echo "NFTBAN_SVC_UDP_OUT=53, 123"
CORE
chmod +x "$SB/blib/bin/nftban-core"
BOOT="$SB/etc/generated/nftban-boot.nft"; mkdir -p "$SB/etc/generated"
# Called in a conditional, as firewall rebuild calls it (cmd_firewall.sh `if ! nftban_boot_projection_generate`):
# the sourced CLI runs under errexit, and an unconditional call would stop at the first rc-1 grep.
rc=0
env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$SB/blib" CAN="$can" \
    bash -c 'source "$1/lib/boot_projection.sh"; source "$2" >/dev/null 2>&1
             [[ "$CAN" == 1 ]] || nftban_boot_projection_validate() { return 0; }
             if nftban_boot_projection_generate "$3" "$4"; then exit 0; else exit 1; fi' _ "$LIBDIR" "$LIBDIR/cli/cmd_firewall.sh" "$TPL" "$BOOT" >"$SB/boot.out" 2>&1 || rc=$?
rc_r=0; render "$SB/r11.nft" 2>/dev/null || rc_r=$?
pick() { grep -E 'nftban:fwd:route:|^[[:space:]]*elements = ' "$1" | grep -E 'nftban:fwd:route:|"docker0"' ; }
if [[ $rc -eq 0 && $rc_r -eq 0 && -s "$BOOT" ]] && [[ "$(grep -c 'nftban:fwd:route:' "$BOOT")" -eq 4 ]] \
   && diff <(pick "$SB/r11.nft") <(pick "$BOOT") >/dev/null \
   && diff <(setblk "$SB/r11.nft" ip fwd_antispoof_ifaces) <(setblk "$BOOT" ip fwd_antispoof_ifaces) >/dev/null \
   && diff <(setblk "$SB/r11.nft" ip6 fwd_antispoof_ifaces) <(setblk "$BOOT" ip6 fwd_antispoof_ifaces) >/dev/null; then
    ok "R11 boot projection carries the same 4 route rules and anti-spoof elements as the rebuild render$([[ $can -eq 1 ]] || echo ' (validator stubbed: nft cannot validate here)')"
else no "R11 render-boot diff" "gen rc=$rc render rc=$rc_r boot rules=$(grep -c 'nftban:fwd:route:' "$BOOT" 2>/dev/null) $(grep -m3 -iE "error|refus" "$SB/boot.out" | paste -sd"|" -)"; fi

# --- R12 CLI wording ---------------------------------------------------------------------
: > "$STORE"
o1=$(lib "nftban_forward_cli allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 443 --action accept" 2>&1)
o2=$(lib "nftban_forward_cli allow route --family 4 --in br-app0 --out host --proto tcp --port 22 --action accept" 2>&1)
lst=$(lib "nftban_forward_list" 2>&1)
if grep -qF 'Not applied yet. Apply with: nftban firewall rebuild --confirm' <<<"$o1" && ! grep -qF 'Stored only' <<<"$o1" \
   && grep -qF 'Stored only: this version does not apply route rows with out-interface host' <<<"$o2" \
   && grep -qF 'Route rows are applied at rebuild: drop rows first, then accept rows' <<<"$lst" \
   && grep -qF 'Route rows with out-interface host are stored only' <<<"$lst"; then
    ok "R12 CLI: a forward row says rebuild applies it; a host row says stored only; list says both"
else no "R12 CLI wording" "${o1//$'\n'/ | } || ${o2//$'\n'/ | }"; fi

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
