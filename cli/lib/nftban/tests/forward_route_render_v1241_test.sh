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
# meta:description="v1.241 unified forwarding S2 (20_ FINAL §3, owner N1 GO 2026-12-14). Drives the REAL lib/nftban_forward.sh and the REAL _firewall_substitute_placeholders over the REAL template. R0 empty store: no route rule, empty anti-spoof set, no placeholder left. R0b no store file: rc 0 (row 1287: the rebuild stops on a non-zero render, so this must stay 0). R1 legacy store (egress/uplink/publish only): no route rule, the anti-spoof set holds exactly the egress interfaces, the legacy rules are unchanged. R2 exact rule text per row shape (tcp port list, udp single port with a destination, icmp v4 and v6, proto any, in-interface any, out-interface any, a port range, an uplink as in-interface). R3 order in each family: antispoof, every DROP row, every ACCEPT row, then the legacy egress/publish accepts (owner N1: an explicit drop beats a legacy allow; deny before accept). R4 `forward list` shows each row's id and label (rule identity, owner GO 2026-12-15: tag nftban:fwd:route:<id>[:<label>], id = r- + 12 hex of the SHA-256 of the tuple key, computed independently by the test). R5 anti-spoof set per family = egress interfaces + non-uplink route in-interfaces, each once. R6 a host accept row on an interface without a host zone is not rendered. R7 the row comment never reaches nft. R8 an invalid route line REFUSES the render (a skipped drop row would silently widen), while an invalid legacy line is still only skipped. R9 cap: 257 IPv4 rows refuse the render, 256 render 256 rules. R10 nft -c parses the R2 render (only where nft can validate; otherwise NOT_EXECUTED). R11 the boot projection, generated through the same render authority, carries the same route rules and anti-spoof elements (render-boot diff). R12 CLI wording: list and allow say a rebuild applies forward rows; a host accept row without a zone is stored only until a zone exists. R13 ids stay the same when another row is removed and the rest reordered. R14 --label is the 12th field after the date; allow prints the tag; remove and egress refuse --label. R15 the label does not change the id. R16 label charset (upper case, space, '|', 25 characters, control, non-ASCII refused; 24 accepted; a hand-edited bad label refuses the render). R17 the same tuple twice and a forced id collision (stub sha256sum) each refuse the render naming the rows. R18 the longest tag is 56 characters and parses (R10). R19 one sha256sum process hashes every row of a render (60 rows). R20 (S4) host rows go to chain fwd_hostzone (ct return, ICMP, anti-spoof, DROP, ACCEPT on zone interfaces only, final drop), sets fwd_hostzone_ifaces/fwd_hostrow_ifaces per family, the jump in input after the bans and before per-IP port access and established, host interfaces in the anti-spoof set; R20b nft -c parses it. R21 the render is refused for a host zone or host row on an uplink, an invalid hostzone line and a host row with in-interface any. Set FWD_REF_ROOT=<tree> to run the arms against another tree (negative control: most arms fail on the S1 tree). Documentation addresses only; no traffic, no firewall change."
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
# rid <key> : the expected rule id, computed here independently of the library: r- + the first
# 12 hex digits of the SHA-256 of the row key (route|fam|in|src|out|dst|proto|ports).
rid() { local h; h=$(printf '%s' "$1" | sha256sum); printf 'r-%s' "${h:0:12}"; }
tags() { grep -oE 'comment "nftban:fwd:[a-z0-9:.-]+"' <<<"$1" | sed 's/.*fwd:\([a-z0-9:.-]*\)"/\1/' | paste -sd' ' -; }

# --- R0b no store at all (row 1287): the rebuild now STOPS when the render returns non-zero,
# so a host without forward rows and without forward.conf must still render with rc 0 ---------
rm -f "$STORE"; rc=0; render "$SB/r0b.nft" 2>"$SB/r0b.err" || rc=$?
if [[ $rc -eq 0 && -s "$SB/r0b.nft" ]] && ! grep -q '__[A-Z0-9_]*__' "$SB/r0b.nft"; then
    ok "R0b no forward store file: the render succeeds (rc 0, no placeholder left), so a valid rebuild without forward rows is not stopped"
else no "R0b no store" "rc=$rc $(sed -n 1p "$SB/r0b.err")"; fi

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
    'route|4|wan0|any|br-app0|any|tcp|8080|accept|t|d' \
    'route|4|br-app0|any|wan0|any|udp|123|accept|t|d|abcdefghijklmnopqrstuv.x' > "$STORE"
T1=$(rid 'route|4|br-app0|198.51.100.0/24|wan0|any|tcp|80,443'); T2=$(rid 'route|6|br-app0|2001:db8:1::/64|wan0|2001:db8:ff::/48|udp|53')
T3=$(rid 'route|4|br-app0|any|any|203.0.113.0/24|icmp|any'); T4=$(rid 'route|4|any|any|wan0|any|any|any')
T5=$(rid 'route|6|br-app1|any|wan0|any|icmp|any'); T6=$(rid 'route|4|br-app1|any|host|any|tcp|22')
T7=$(rid 'route|4|br-app0|any|wan0|any|tcp|1000-2000'); T8=$(rid 'route|4|wan0|any|br-app0|any|tcp|8080')
T9=$(rid 'route|4|br-app0|any|wan0|any|udp|123'); L9="abcdefghijklmnopqrstuv.x"
rc=0; render "$SB/r2.nft" 2>"$SB/r2.err" || rc=$?
c4=$(chain "$SB/r2.nft" ip); c6=$(chain "$SB/r2.nft" ip6)
declare -A WANT=(
    [1]="        iifname \"br-app0\" ip saddr 198.51.100.0/24 oifname \"wan0\" tcp dport { 80, 443 } counter accept comment \"nftban:fwd:route:$T1\""
    [2]="        iifname \"br-app0\" ip6 saddr 2001:db8:1::/64 oifname \"wan0\" ip6 daddr 2001:db8:ff::/48 udp dport 53 counter accept comment \"nftban:fwd:route:$T2\""
    [3]="        iifname \"br-app0\" ip daddr 203.0.113.0/24 meta l4proto icmp counter drop comment \"nftban:fwd:route:$T3\""
    [4]="        oifname \"wan0\" counter accept comment \"nftban:fwd:route:$T4\""
    [5]="        iifname \"br-app1\" oifname \"wan0\" meta l4proto ipv6-icmp counter drop comment \"nftban:fwd:route:$T5\""
    [7]="        iifname \"br-app0\" oifname \"wan0\" tcp dport 1000-2000 counter drop comment \"nftban:fwd:route:$T7\""
    [9]="        iifname \"br-app0\" oifname \"wan0\" udp dport 123 counter accept comment \"nftban:fwd:route:$T9:$L9\""
    [8]="        iifname \"wan0\" oifname \"br-app0\" tcp dport 8080 counter accept comment \"nftban:fwd:route:$T8\""
)
r2ok=1
for n in 1 3 4 7 8 9; do grep -qxF -- "${WANT[$n]}" <<<"$c4" || { r2ok=0; echo "      IPv4 rule #$n missing or different; want: ${WANT[$n]}"; }; done
for n in 2 5; do grep -qxF -- "${WANT[$n]}" <<<"$c6" || { r2ok=0; echo "      IPv6 rule #$n missing or different; want: ${WANT[$n]}"; }; done
[[ $rc -eq 0 && $r2ok -eq 1 ]] && ok "R2 exact rule text: port list, single port + destination, icmp v4/v6, proto any, in any, out any, port range, uplink as in-interface" \
    || no "R2 rule text" "rc=$rc $(sed -n 1p "$SB/r2.err")"

t4=$(tags "$c4"); t6=$(tags "$c6")
[[ "$t4" == "ban-manual ban ct invalid antispoof route:$T3 route:$T7 route:$T1 route:$T4 route:$T8 route:$T9:$L9 egress publish-tcp publish-udp" \
   && "$t6" == "ban-manual ban ct invalid antispoof route:$T5 route:$T2 egress publish-tcp publish-udp" ]] \
    && ok "R3 order per family: antispoof, DROP rows, ACCEPT rows, then the legacy egress/publish accepts" \
    || no "R3 order" "ip: $t4 | ip6: $t6"

lst=$(lib "nftban_forward_list" 2>&1)
if grep -qF "route $T4  -  IPv4  any any -> wan0 any  any any  accept" <<<"$lst" && grep -qF "route $T8  -  IPv4  wan0 any -> br-app0 any  tcp 8080  accept" <<<"$lst" \
   && grep -qF "route $T5  -  IPv6  br-app1 any -> wan0 any  icmp any  drop" <<<"$lst" && grep -qF "route $T9  $L9  IPv4  br-app0 any -> wan0 any  udp 123  accept" <<<"$lst"; then
    ok "R4 forward list shows each row's id (the rule tag) and label ('-' when none)"
else no "R4 list ids" "$(grep -F '  route ' <<<"$lst" | paste -sd'|' -)"; fi

s4=$(setblk "$SB/r2.nft" ip fwd_antispoof_ifaces); s6=$(setblk "$SB/r2.nft" ip6 fwd_antispoof_ifaces)
[[ "$s4" == *'elements = { "docker0", "br-app0" }'* && "$s6" == *'elements = { "docker0", "br-app0", "br-app1" }'* ]] \
    && ok "R5 anti-spoof set: egress + non-uplink route in-interfaces per family, once each (wan0 uplink and the host-only br-app1 row excluded from ip)" \
    || no "R5 anti-spoof set" "ip=[${s4//$'\n'/ }] ip6=[${s6//$'\n'/ }]"

! grep -q "nftban:fwd:route:$T6" "$SB/r2.nft" && [[ $rc -eq 0 ]] && ok "R6 a host ACCEPT row (#6) on an interface without a host zone is not rendered (it would open nothing; S4)" || no "R6 host row rendered"
! grep -q 'zz-comment-marker' "$SB/r2.nft" && [[ $rc -eq 0 ]] && ok "R7 the row comment never reaches nft" || no "R7 comment copied into nft"

# --- R8 invalid lines --------------------------------------------------------------
printf '%s\n' 'egress|docker0|t|d' 'route|4|br-app0|any|wan0|any|tcp|80|drop|t|d' 'route|4|br-app0|any|wan0|any|tcp|0|drop|t|d' > "$STORE"
rm -f "$SB/r8.nft"; rc=0; render "$SB/r8.nft" 2>"$SB/r8.err" || rc=$?
r8a=0; [[ $rc -ne 0 ]] && grep -q 'invalid route row' "$SB/r8.err" && grep -q 'render refused' "$SB/r8.err" && [[ ! -s "$SB/r8.nft" ]] && r8a=1
printf '%s\n' 'egress|docker0|t|d' 'nonsense|x' 'route|4|br-app0|any|wan0|any|tcp|80|drop|t|d' > "$STORE"
rc2=0; render "$SB/r8b.nft" 2>"$SB/r8b.err" || rc2=$?
r8b=0; [[ $rc2 -eq 0 ]] && grep -q 'invalid record skipped' "$SB/r8b.err" && grep -qF "nftban:fwd:route:$(rid 'route|4|br-app0|any|wan0|any|tcp|80')\"" "$SB/r8b.nft" && r8b=1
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
   && grep -qF 'Stored only until br-app0 has a host zone (nftban firewall forward allow hostzone br-app0 --confirm)' <<<"$o2" \
   && grep -qF 'Route rows are applied at rebuild: drop rows first, then accept rows' <<<"$lst" \
   && grep -qF 'Route rows with out-interface host apply to traffic to this host: drop rows always, accept rows only on an interface with a host zone.' <<<"$lst"; then
    ok "R12 CLI: a forward row says rebuild applies it; a host accept row without a zone says stored only until a zone exists; list says both"
else no "R12 CLI wording" "${o1//$'\n'/ | } || ${o2//$'\n'/ | }"; fi

# --- R13-R18 rule identity (owner GO 2026-12-15, 20_ FINAL §12) ---------------------------
KX='route|4|br-app0|any|wan0|any|tcp|25'; KY='route|4|br-app0|any|wan0|any|tcp|26'; KZ='route|6|br-app0|any|wan0|any|tcp|27'
printf '%s\n' 'uplink|wan0|t|d' "$KX|drop|t|d" "$KY|accept|t|d" "$KZ|accept|t|d" > "$STORE"
rc=0; render "$SB/r13a.nft" 2>/dev/null || rc=$?
printf '%s\n' 'uplink|wan0|t|d' "$KZ|accept|t|d" "$KX|drop|t|d" > "$STORE"
rcb=0; render "$SB/r13b.nft" 2>/dev/null || rcb=$?
ta=$(grep -oE 'nftban:fwd:route:[a-z0-9:.-]+' "$SB/r13a.nft" | sort | paste -sd' ' -)
tb=$(grep -oE 'nftban:fwd:route:[a-z0-9:.-]+' "$SB/r13b.nft" | sort | paste -sd' ' -)
want_b=$(printf 'nftban:fwd:route:%s\n' "$(rid "$KX")" "$(rid "$KZ")" | sort | paste -sd' ' -)
[[ $rc -eq 0 && $rcb -eq 0 && "$tb" == "$want_b" && "$ta" == *"$(rid "$KX")"* && "$ta" == *"$(rid "$KZ")"* ]] \
    && ok "R13 ids are stable: removing a row and reordering the others leaves their tags unchanged" || no "R13 id stability" "a=[$ta] b=[$tb]"

: > "$STORE"
o1=$(lib "nftban_forward_cli allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 25 --action drop --label mail.block-1 --comment c" 2>&1)
line=$(grep -F "$KX|" "$STORE")
IFS='|' read -r -a lf <<<"$line"
o2=$(lib "nftban_forward_cli remove route --family 4 --in br-app0 --out wan0 --proto tcp --port 25 --label x" 2>&1); rr=$?
o3=$(lib "nftban_forward_cli allow egress docker0 --label x" 2>&1); re=$?
[[ "${#lf[@]}" -eq 12 && "${lf[8]}" == drop && "${lf[9]}" == c && "${lf[11]}" == mail.block-1 && "$o1" == *"(rule nftban:fwd:route:$(rid "$KX"):mail.block-1)"* \
   && $rr -ne 0 && "$o2" == *"no --label"* && $re -ne 0 && "$(grep -c . "$STORE")" -eq 1 ]] \
    && ok "R14 serialization: --label is the 12th field after the date; allow prints the tag; remove and egress refuse --label" \
    || no "R14 serialization" "fields=${#lf[@]} line=$line | $o1 | rr=$rr $o2 | re=$re $o3"

rc=0; render "$SB/r15a.nft" 2>/dev/null || rc=$?
lib "nftban_forward_cli remove route --family 4 --in br-app0 --out wan0 --proto tcp --port 25" >/dev/null 2>&1
lib "nftban_forward_cli allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 25 --action drop" >/dev/null 2>&1
rcb=0; render "$SB/r15b.nft" 2>/dev/null || rcb=$?
[[ $rc -eq 0 && $rcb -eq 0 ]] && grep -qF "comment \"nftban:fwd:route:$(rid "$KX"):mail.block-1\"" "$SB/r15a.nft" \
   && grep -qF "comment \"nftban:fwd:route:$(rid "$KX")\"" "$SB/r15b.nft" \
    && ok "R15 the label is metadata: the same tuple keeps its id with and without the label" || no "R15 label vs id" "rc=$rc rcb=$rcb"

: > "$STORE"; bad=0
for l in 'Mail' 'a b' 'x|y' 'abcdefghijklmnopqrstuvwxy' 'tab'$'\t''x' 'é'; do
    if lib "nftban_forward_cli allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 25 --action drop --label '$l'" >/dev/null 2>&1; then bad=1; echo "      label accepted: [$l]"; fi
done
lib "nftban_forward_cli allow route --family 4 --in br-app0 --out wan0 --proto tcp --port 25 --action drop --label abcdefghijklmnopqrstuvwx" >/dev/null 2>&1 || { bad=1; echo "      24-char label refused"; }
printf '%s\n' "$KX|drop|t|d|Bad_Label" > "$STORE"
rc=0; rm -f "$SB/r16.nft"; render "$SB/r16.nft" 2>"$SB/r16.err" || rc=$?
[[ $bad -eq 0 && $rc -ne 0 && ! -s "$SB/r16.nft" ]] && grep -q "invalid label 'Bad_Label'" "$SB/r16.err" \
    && ok "R16 charset: upper case, space, '|', 25 characters, control and non-ASCII refused; 24 accepted; a hand-edited bad label refuses the render" \
    || no "R16 charset" "rc=$rc $(sed -n 1p "$SB/r16.err")"

printf '%s\n' "$KX|drop|t|d" "$KX|accept|t|d" > "$STORE"
rc=0; rm -f "$SB/r17a.nft"; render "$SB/r17a.nft" 2>"$SB/r17a.err" || rc=$?
# A sha256sum that answers one fixed digest for every input, in both modes (stdin, and the batch
# form with one file per key), so two different tuples collide on the batch path too.
mkdir -p "$SB/coll"; cat > "$SB/coll/sha256sum" <<'STUB'
#!/bin/sh
H=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
if [ "$#" -eq 0 ]; then cat >/dev/null; echo "$H  -"; exit 0; fi
for a in "$@"; do [ "$a" = "--" ] && continue; echo "$H  $a"; done
STUB
chmod +x "$SB/coll/sha256sum"
printf '%s\n' "$KX|drop|t|d" "$KY|accept|t|d" > "$STORE"
rcb=0; rm -f "$SB/r17b.nft"
env -i PATH="$SB/coll:/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$LIBDIR" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$SB/r17b.nft" 2>"$SB/r17b.err" || rcb=$?
[[ $rc -ne 0 && ! -s "$SB/r17a.nft" && $rcb -ne 0 && ! -s "$SB/r17b.nft" ]] && grep -qF "two route rows have the id $(rid "$KX")" "$SB/r17a.err" \
   && grep -qF "two route rows have the id r-0123456789ab ($KX and $KY)" "$SB/r17b.err" \
    && ok "R17 duplicates: the same tuple twice, and two tuples with a forced id collision, each refuse the render naming the rows" \
    || no "R17 duplicates" "rc=$rc $(sed -n 1p "$SB/r17a.err") | rcb=$rcb $(sed -n 1p "$SB/r17b.err")"

# R19 one hashing process for all rows: a logging sha256sum wrapper counts the processes of one
# render of 60 route rows (batch = 1; one per row would be 60). Ids are R2/R13's subject.
mkdir -p "$SB/cnt"; printf '#!/bin/sh\necho x >> "%s"\nexec /usr/bin/sha256sum "$@"\n' "$SB/cnt/calls" > "$SB/cnt/sha256sum"; chmod +x "$SB/cnt/sha256sum"
{ echo 'uplink|wan0|t|d'; for p in $(seq 1 60); do echo "route|4|br-app0|any|wan0|any|tcp|$p|accept|t|d"; done; } > "$STORE"
: > "$SB/cnt/calls"; rc=0
env -i PATH="$SB/cnt:/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$LIBDIR" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIBDIR" "$TPL" "$SB/r19.nft" 2>/dev/null || rc=$?
n19=$(grep -c . "$SB/cnt/calls"); r19=$(grep -c 'nftban:fwd:route:r-' "$SB/r19.nft" 2>/dev/null || true)
[[ $rc -eq 0 && "$n19" -eq 1 && "$r19" -eq 60 ]] && grep -qF "nftban:fwd:route:$(rid 'route|4|br-app0|any|wan0|any|tcp|37')\"" "$SB/r19.nft" \
    && ok "R19 60 route rows: one sha256sum process for all ids (was one per row); ids unchanged" || no "R19 batch hashing" "rc=$rc processes=$n19 rules=$r19"

# --- R20 S4: host rows -> chain fwd_hostzone; sets; the jump in input; anti-spoof -----------
printf '%s\n' 'uplink|wan0|t|d' 'hostzone|br-app0|t|d' \
    'route|4|br-app0|198.51.100.0/24|host|any|udp|53|accept|t|d' 'route|6|br-app0|any|host|any|tcp|22|drop|t|d' \
    'route|4|br-app1|any|host|any|tcp|22|drop|t|d|ssh-block' 'route|4|br-app1|any|host|any|tcp|80|accept|t|d' > "$STORE"
H1=$(rid 'route|4|br-app0|198.51.100.0/24|host|any|udp|53'); H2=$(rid 'route|6|br-app0|any|host|any|tcp|22')
H3=$(rid 'route|4|br-app1|any|host|any|tcp|22'); H4=$(rid 'route|4|br-app1|any|host|any|tcp|80')
rc=0; render "$SB/r20.nft" 2>"$SB/r20.err" || rc=$?
hzc() { awk -v t="table $2 nftban {" '$0==t{p=1} p&&/^    chain fwd_hostzone \{/{c=1} c{print} c&&/^    \}/{exit}' "$1"; }
inp() { awk -v t="table $2 nftban {" '$0==t{p=1} p&&/^    chain input \{/{c=1} c{print} c&&/^    \}/{exit}' "$1"; }
z4=$(hzc "$SB/r20.nft" ip); z6=$(hzc "$SB/r20.nft" ip6); i4=$(inp "$SB/r20.nft" ip); i6=$(inp "$SB/r20.nft" ip6)
r20=1
[[ "$(tags "$z4")" == "hostzone-ct hostzone-icmp hostzone-antispoof route:$H3:ssh-block route:$H1 hostzone-drop" ]] || { r20=0; echo "      ip fwd_hostzone tags: $(tags "$z4")"; }
[[ "$(tags "$z6")" == "hostzone-ct hostzone-icmp hostzone-antispoof route:$H2 hostzone-drop" ]] || { r20=0; echo "      ip6 fwd_hostzone tags: $(tags "$z6")"; }
grep -qxF "        iifname \"br-app0\" ip saddr 198.51.100.0/24 udp dport 53 counter accept comment \"nftban:fwd:route:$H1\"" <<<"$z4" || { r20=0; echo "      H1 text"; }
grep -qxF "        iifname \"br-app1\" tcp dport 22 counter drop comment \"nftban:fwd:route:$H3:ssh-block\"" <<<"$z4" || { r20=0; echo "      H3 text"; }
grep -q "nftban:fwd:route:$H4" "$SB/r20.nft" && { r20=0; echo "      H4 (accept, no zone) rendered"; }
grep -q 'oifname "host"' "$SB/r20.nft" && { r20=0; echo "      oifname host rendered"; }
[[ "$(setblk "$SB/r20.nft" ip fwd_hostzone_ifaces)" == *'elements = { "br-app0" }'* && "$(setblk "$SB/r20.nft" ip6 fwd_hostzone_ifaces)" == *'elements = { "br-app0" }'* \
   && "$(setblk "$SB/r20.nft" ip fwd_hostrow_ifaces)" == *'elements = { "br-app0", "br-app1" }'* && "$(setblk "$SB/r20.nft" ip6 fwd_hostrow_ifaces)" == *'elements = { "br-app0" }'* \
   && "$(setblk "$SB/r20.nft" ip fwd_antispoof_ifaces)" == *'elements = { "br-app0", "br-app1" }'* && "$(setblk "$SB/r20.nft" ip6 fwd_antispoof_ifaces)" == *'elements = { "br-app0" }'* ]] \
    || { r20=0; echo "      sets: $(grep -A4 -E 'set fwd_(hostzone|hostrow|antispoof)_ifaces' "$SB/r20.nft" | grep -E 'set |elements' | tr -s ' ' | paste -sd'|' -)"; }
for fam in 4 6; do
    ib=$([[ $fam == 4 ]] && echo "$i4" || echo "$i6")
    jl=$(grep -n 'jump fwd_hostzone comment "nftban:fwd:hostzone-jump"' <<<"$ib" | cut -d: -f1); bl=$(grep -n 'input_blacklist_drop counter name total_input_drop drop' <<<"$ib" | tail -1 | cut -d: -f1)
    pl=$(grep -n 'per-IP TCP access' <<<"$ib" | cut -d: -f1); el=$(grep -n 'input_established_accept' <<<"$ib" | awk -F: 'NR == 1 {print $1}')
    [[ -n "$jl" && -n "$bl" && -n "$pl" && -n "$el" ]] && (( jl > bl && jl < pl && jl < el )) || { r20=0; echo "      IPv$fam jump line=$jl ban=$bl portallow=$pl est=$el"; }
done
[[ $rc -eq 0 && $r20 -eq 1 ]] && ok "R20 S4 host rows: fwd_hostzone = ct return, ICMP, anti-spoof, DROP rows, ACCEPT rows (zone interfaces only), final drop; no oifname; sets per family; the jump after the bans, before per-IP port access and established; host interfaces are anti-spoof interfaces" \
    || no "R20 host rows" "rc=$rc $(sed -n 1p "$SB/r20.err")"
if [[ $can -eq 1 && -s "$SB/r20.nft" ]]; then
    if out=$("${NFTC[@]}" "$SB/r20.nft" 2>&1); then ok "R20b nft -c parses the S4 render (fwd_hostzone, sets, jump)"
    else no "R20b nft -c" "$(sed -n 1,3p <<<"$out")"; fi
else ne "R20b nft -c (nft cannot validate here)"; fi

# --- R21 S4 refusals at render: a host zone or host row on an uplink, an invalid hostzone line --
r21=1
for bad in 'hostzone|wan0|t|d' 'route|4|wan0|any|host|any|tcp|22|drop|t|d' 'hostzone|bad name|t|d' 'route|4|any|any|host|any|tcp|22|drop|t|d'; do
    printf '%s\n' 'uplink|wan0|t|d' 'egress|docker0|t|d' "$bad" > "$STORE"
    rc=0; rm -f "$SB/r21.nft"; render "$SB/r21.nft" 2>"$SB/r21.err" || rc=$?
    [[ $rc -ne 0 && ! -s "$SB/r21.nft" ]] && grep -q 'render refused' "$SB/r21.err" || { r21=0; echo "      not refused: $bad (rc=$rc) $(sed -n 1p "$SB/r21.err")"; }
done
[[ $r21 -eq 1 ]] && ok "R21 render refused (running rules kept): host zone on an uplink, host row on an uplink, an invalid hostzone line, a host row with --in any" || no "R21 refusals"

t9="nftban:fwd:route:$T9:$L9"
[[ ${#t9} -eq 56 ]] && grep -qF "\"$t9\"" "$SB/r2.nft" && ok "R18 the longest tag (24-character label) is 56 characters and is in the R2 render (R10 parses it)" \
    || no "R18 tag length" "len=${#t9}"

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
