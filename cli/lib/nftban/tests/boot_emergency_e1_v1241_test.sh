#!/usr/bin/env bash
# =============================================================================
# NFTBan - emergency ruleset E1: render, publication, boot-content load (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="boot_emergency_e1_v1241_test"
# meta:type="test"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="BOOT-RULESET-LOAD-FAILURE stage c. A: E1 is rendered from the rendered canonical schema (ssh_ports + whitelist set blocks copied verbatim, both families): marker rule, input/forward policy drop, output accept, ICMPv6 ND + DHCP client, no ban sets, no service ports; nft -c accepts it. B: a projection without a whitelist set renders no E1. C: publication writes E1 right after the projection (a failed projection publication changes neither; a failed E1 install keeps the previous E1 and returns 1); an inert publication writes no E1; an E1 that cannot be rendered publishes NOTHING (the previous projection survives). D (real kernel, root inside a private netns, NFTBAN_NETNS_TEST=1 and NFTBAN_TEST_VALIDATE=<nftban-validate>): boot-content with the real validator: nothing loaded / hookless / one family absent -> E1 loaded, whitelist element in the kernel, validator EMERGENCY, foreign table preserved, BOOT_LOAD_FAILED marker; E1 already loaded -> emergency-active; full projection -> contents loaded (READY); E1 with forward accept -> emergency-failed (never EMERGENCY). Documentation IPs, no traffic. v1.241 crash consistency: (C8) the projection and E1 carry one equal generation line derived from the candidate (re-publication byte-identical); (C9) a failure between the two publications leaves generations that differ; (D13) boot-content does not load such a stale E1 (it may admit an obsolete SSH port): emergency-failed, UNPROTECTED, marker; (D14) control: matching generations load; (D15) projection absent: E1 loads. Row 1309: (A) every E1 forward rule carries the nftban:fwd: owner tag; (D1b) the upgrade consent gate reader finds no unmanaged forward rule in a loaded E1."
# meta:inventory.files="boot_emergency_e1_v1241_test.sh"
# meta:inventory.binaries="bash,nft,unshare"
# meta:inventory.env_vars="NFTBAN_NETNS_TEST,NFTBAN_TEST_VALIDATE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-boot-content.service"
# meta:inventory.network=""
# meta:inventory.privileges="A-C none; D root inside a private network namespace"
# Pipes into `grep -q` are avoided on purpose: under pipefail an early-exiting grep makes the
# writer die of SIGPIPE and the pipeline fail at random.
# meta:ta.id="boot_emergency_e1_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="boot"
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

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="$ROOT/cli/lib/nftban/lib/boot_projection.sh"
TPL="$ROOT/install/nftables/nftables.conf.tpl"
HELPER="$ROOT/install/helpers/nftban-boot-early.sh"

FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
inf() { printf '  [INFO] %s\n' "$1"; }

SB=$(mktemp -d) || exit 1
trap 'rm -rf "$SB"' EXIT
export NFTBAN_CONFIG_DIR="$SB/conf"
mkdir -p "$SB/conf/generated"
# shellcheck source=/dev/null
source "$LIB"

# The test stands in for the render authority only to produce a fully rendered schema: SSH
# port 2222, numeric CT limits, empty forward stores (the authority drops those lines too).
sed -e '/^__FWD_[A-Z0-9_]*__$/d' -e 's/__SSH_PORT__/2222/g' -e 's/__CT_LIMIT_[A-Z]*__/10/g' "$TPL" > "$SB/rendered.nft"

# Can validity be established here (nft -c, directly or in a user+net namespace)?
CAN_CHECK=0
if command -v nft >/dev/null 2>&1; then
    if nft -c -f "$SB/rendered.nft" >/dev/null 2>&1 || unshare -rn nft -c -f "$SB/rendered.nft" >/dev/null 2>&1; then CAN_CHECK=1; fi
fi
nftc() { nft -c -f "$1" >/dev/null 2>&1 || unshare -rn nft -c -f "$1" >/dev/null 2>&1; }

echo "=== A. E1 render ==="
GEN="$(nftban_boot_generation "$SB/rendered.nft")"
if nftban_boot_emergency_render "$SB/rendered.nft" "$SB/e1.nft" "$GEN" 2>"$SB/a.err"; then
    E1="$SB/e1.nft"
    [[ "$(grep -c 'comment "nftban:emergency"' "$E1")" == 2 ]] && ok "marker rule in both families" || bad "marker count $(grep -c 'nftban:emergency' "$E1")"
    [[ "$(grep -cE 'elements = \{ 2222 \}' "$E1")" == 2 ]] && ok "ssh_ports carries the rendered SSH port (both families)" || bad "ssh_ports elements: $(grep -n 'elements' "$E1")"
    [[ "$(grep -c 'set whitelist_ipv4 {' "$E1")" == 1 && "$(grep -c 'set whitelist_ipv6 {' "$E1")" == 1 ]] && ok "whitelist set definitions copied" || bad "whitelist sets missing"
    [[ "$(grep -cE 'type filter hook (input|forward) priority 0; policy drop;' "$E1")" == 4 ]] && ok "input/forward policy drop (both families)" || bad "drop policies"
    [[ "$(grep -c 'type filter hook output priority 0; policy accept;' "$E1")" == 2 ]] && ok "output policy accept" || bad "output policy"
    # Row 1309: every rule E1 puts in a forward chain carries the owner tag the upgrade consent
    # gate filters on (nftban_forward_unmanaged_rules: grep -vF 'comment "nftban:fwd:'); an
    # untagged rule stopped the next upgrade as a hand-added forward rule.
    fwd_rules="$(awk '/chain forward \{/{f=1;next} f&&/^[[:space:]]*\}/{f=0} f&&!/^[[:space:]]*type filter hook/' "$E1")"
    fwd_untagged="$(grep -vF 'comment "nftban:fwd:' <<<"$fwd_rules")"
    if [[ "$(grep -c . <<<"$fwd_rules")" == 2 && -z "$fwd_untagged" ]]; then
        ok "row 1309: E1 forward rules (both families) carry the nftban:fwd: owner tag"
    else bad "row 1309: untagged E1 forward rule(s): ${fwd_untagged//$'\n'/ | }"; fi
    grep -q 'nd-neighbor-solicit' "$E1" && grep -q 'udp dport 546 accept' "$E1" && grep -q 'udp dport 68 accept' "$E1" && ok "ICMPv6 ND + DHCPv4/v6 client admitted" || bad "ND/DHCP"
    grep -q 'ip saddr @whitelist_ipv4 accept' "$E1" && grep -q 'ip6 saddr @whitelist_ipv6 accept' "$E1" && [[ "$(grep -c 'tcp dport @ssh_ports accept' "$E1")" == 2 ]] && ok "whitelist + SSH ports admitted" || bad "access contract rules"
    ! grep -qE 'blacklist|tcp_ports_in|feed|geoban' "$E1" && ok "no ban sets, no service ports" || bad "E1 carries ban/service objects"
    ! grep -qE '__[A-Z0-9_]+__' "$E1" && ok "fully rendered" || bad "placeholders left"
    # A projection the kernel refuses after a kernel update (a missing nft module) fails on its
    # extension expressions. E1 uses none of the projection's extension expressions: only
    # iif, ct state, set lookups, tcp/udp ports and icmp types, plus the copied set blocks.
    ext=$(grep -oE 'ct count|limit rate|meter |log prefix|counter name|fib |synproxy|quota|numgen|flowtable|ct helper' "$E1" | sort -u | paste -sd, -)
    [[ -z "$ext" ]] && ok "E1 uses no extension expression the projection uses (ct count, limit, meter, log, named counters, fib, ...)" || bad "E1 uses: $ext"
    if [[ $CAN_CHECK == 1 ]]; then nftc "$E1" && ok "nft -c accepts E1" || { unshare -rn nft -c -f "$E1" > "$SB/a-nft.err" 2>&1; bad "nft -c rejects E1: $(head -3 "$SB/a-nft.err")"; }
    else inf "nft -c cannot run here: E1 syntax not checked in this arm"; fi
else
    bad "E1 render failed: $(cat "$SB/a.err")"
fi

echo "=== B. no whitelist set -> no E1 ==="
awk '/set whitelist_ipv6 \{/ {skip=1} skip && /^    \}/ {skip=0; next} !skip' "$SB/rendered.nft" > "$SB/nowl.nft"
if nftban_boot_emergency_render "$SB/nowl.nft" "$SB/e1-bad.nft" 2>"$SB/b.err"; then bad "rendered E1 without a whitelist_ipv6 set"
else grep -q 'no whitelist_ipv6 set in the ip6 projection' "$SB/b.err" && ok "refused: no whitelist_ipv6 set" || bad "refusal reason: $(cat "$SB/b.err")"; fi

echo "=== C. publication ==="
if [[ $CAN_CHECK == 1 ]]; then
    _firewall_publish_conf() { mv -- "$1" "$2"; }
    OUT="$SB/conf/generated/nftban-boot.nft"
    if nftban_boot_projection_publish "$SB/rendered.nft" "$OUT" 2>"$SB/c.err"; then
        [[ -s "$OUT" && -s "$SB/conf/generated/nftban-emergency.nft" ]] && ok "projection + E1 published together" || bad "E1 not published: $(ls "$SB/conf/generated")"
        cmp -s "$SB/conf/generated/nftban-emergency.nft" "$SB/e1.nft" && ok "published E1 = render of the same candidate" || bad "published E1 differs from the render"
    else bad "publish failed: $(cat "$SB/c.err")"; fi
    cp "$OUT" "$SB/proj.before"
    if nftban_boot_projection_publish "$SB/nowl.nft" "$OUT" 2>"$SB/c2.err"; then bad "published although E1 could not be rendered"
    else cmp -s "$OUT" "$SB/proj.before" && ok "E1 render failure: nothing published, previous projection kept" || bad "projection changed"; fi
    # C4 (B03): invalid syntax OUTSIDE the copied set blocks -> nothing published; the last good
    #     E1 and projection stay byte-identical.
    E1OUT="$SB/conf/generated/nftban-emergency.nft"; cp "$E1OUT" "$SB/e1.before"
    awk '{print} /^table ip nftban \{$/ && !done {print "    chain f2a2_broken { this is not nft }"; done=1}' "$SB/rendered.nft" > "$SB/bad-outside.nft"
    if nftban_boot_projection_publish "$SB/bad-outside.nft" "$OUT" 2>"$SB/c4.err"; then bad "C4 published a candidate with a syntax error"
    else cmp -s "$OUT" "$SB/proj.before" && cmp -s "$E1OUT" "$SB/e1.before" && ok "C4 syntax error outside the copied sets: nothing published, last good E1 + projection kept" || bad "C4 artifacts changed"; fi
    # C5 E1 gets its OWN nft -c: a candidate whose projection is valid but whose E1 is not
    #    (the whitelist block uses a define that only the projection carries) -> nothing published.
    { echo 'define f2a2_admin = 198.51.100.9'; sed '/set whitelist_ipv4 {/,/^    }/ s/127\.0\.0\.1/$f2a2_admin/' "$SB/rendered.nft"; } > "$SB/define.nft"
    if nftc "$SB/define.nft"; then
        if nftban_boot_projection_publish "$SB/define.nft" "$OUT" 2>"$SB/c5.err"; then bad "C5 published although E1 fails nft -c"
        else grep -q 'emergency ruleset REJECTED' "$SB/c5.err" && cmp -s "$OUT" "$SB/proj.before" && cmp -s "$E1OUT" "$SB/e1.before" \
            && ok "C5 projection valid, E1 invalid: E1 checked on its own, nothing published, last good kept" || bad "C5 $(head -3 "$SB/c5.err")"; fi
    else bad "C5 precondition: the projection candidate itself should pass nft -c"; fi
    # C6 a bad element INSIDE a copied set (ssh_ports) -> E1 and projection both rejected, nothing published.
    sed 's/elements = { 2222 }/elements = { 2222, 70000 }/' "$SB/rendered.nft" > "$SB/bad-inside.nft"
    if nftban_boot_projection_publish "$SB/bad-inside.nft" "$OUT" 2>"$SB/c6.err"; then bad "C6 published a bad ssh_ports element"
    else cmp -s "$OUT" "$SB/proj.before" && cmp -s "$E1OUT" "$SB/e1.before" && ok "C6 bad element in a copied set: nothing published, last good E1 kept" || bad "C6 artifacts changed"; fi
    # C7 order: the projection is published first, E1 after it. A projection publication
    #    failure changes neither file; an E1 install failure after it leaves the previous E1.
    sed 's/elements = { 2222 }/elements = { 2223 }/' "$SB/rendered.nft" > "$SB/port2223.nft"
    cp "$OUT" "$SB/c7.proj"; cp "$E1OUT" "$SB/c7.e1"
    _firewall_publish_conf() { return 1; }
    if nftban_boot_projection_publish "$SB/port2223.nft" "$OUT" 2>"$SB/c7.err"; then bad "C7a publish reported success with a failing publication"
    else cmp -s "$OUT" "$SB/c7.proj" && cmp -s "$E1OUT" "$SB/c7.e1" && ok "C7a projection publication fails: projection and E1 both unchanged (E1 never ahead)" || bad "C7a E1 or projection changed"; fi
    _firewall_publish_conf() { mv -- "$1" "$2"; }
    eval "_c7_saved_$(declare -f _nftban_boot_emergency_install)"
    _nftban_boot_emergency_install() { return 1; }
    if nftban_boot_projection_publish "$SB/port2223.nft" "$OUT" 2>"$SB/c7b.err"; then bad "C7b publish reported success with a failing E1 install"
    else grep -q 'elements = { 2223 }' "$OUT" && cmp -s "$E1OUT" "$SB/c7.e1" && grep -q 'previous emergency ruleset stays' "$SB/c7b.err" \
        && ok "C7b E1 install fails after the projection: rc 1, previous E1 kept, reported" || bad "C7b $(head -2 "$SB/c7b.err")"; fi
    eval "$(declare -f _c7_saved__nftban_boot_emergency_install | sed '1s/_c7_saved_//')"
    if nftban_boot_projection_publish "$SB/port2223.nft" "$OUT" 2>"$SB/c7c.err" && grep -q 'elements = { 2223 }' "$E1OUT"; then ok "C7c next publication brings E1 level with the projection"
    else bad "C7c $(head -2 "$SB/c7c.err")"; fi
    # C8 (v1.241 crash consistency) one generation line, the same in both files, derived from the
    #    candidate: a re-publication of the same candidate is byte-identical.
    g2223="$(nftban_boot_generation "$SB/port2223.nft")"
    gp="$(grep -m1 -oE '^# NFTBAN-GENERATION: [0-9a-f]{16}$' "$OUT")"; ge="$(grep -m1 -oE '^# NFTBAN-GENERATION: [0-9a-f]{16}$' "$E1OUT")"
    cp "$OUT" "$SB/c8.proj"; cp "$E1OUT" "$SB/c8.e1"
    if [[ -n "$gp" && "$gp" == "$ge" && "${gp##* }" == "$g2223" && "$(grep -c '^# NFTBAN-GENERATION: ' "$OUT")" == 1 ]] \
       && nftban_boot_projection_publish "$SB/port2223.nft" "$OUT" 2>/dev/null && cmp -s "$OUT" "$SB/c8.proj" && cmp -s "$E1OUT" "$SB/c8.e1"; then
        ok "C8 projection and E1 carry one, equal generation line (${gp##* }); re-publication byte-identical"
    else bad "C8 generation: projection '${gp}' E1 '${ge}' candidate ${g2223}"; fi
    # C9 the crash window: a failure between the two publications leaves the projection of the
    #    NEW candidate next to the E1 of the previous one, and their generations differ (this is
    #    what boot-content checks, arm D13).
    cp "$OUT" "$SB/c9.proj.prev"; cp "$E1OUT" "$SB/c9.e1.prev"
    sed 's/elements = { 2222 }/elements = { 2224 }/' "$SB/rendered.nft" > "$SB/port2224.nft"
    _nftban_boot_emergency_install() { return 1; }
    nftban_boot_projection_publish "$SB/port2224.nft" "$OUT" 2>/dev/null
    eval "$(declare -f _c7_saved__nftban_boot_emergency_install | sed '1s/_c7_saved_//')"
    gp="$(grep -m1 -oE '^# NFTBAN-GENERATION: [0-9a-f]{16}$' "$OUT")"; ge="$(grep -m1 -oE '^# NFTBAN-GENERATION: [0-9a-f]{16}$' "$E1OUT")"
    if grep -q 'elements = { 2224 }' "$OUT" && grep -q 'elements = { 2223 }' "$E1OUT" && [[ -n "$gp" && -n "$ge" && "$gp" != "$ge" ]]; then
        ok "C9 failure between the publications: new projection (2224) + previous E1 (2223), generations differ"
        cp "$OUT" "$SB/stale.proj"; cp "$E1OUT" "$SB/stale.e1"
    else bad "C9 window: projection gen '$gp' E1 gen '$ge'"; fi
    nftban_boot_projection_publish "$SB/rendered.nft" "$OUT" 2>/dev/null || bad "C9 restore publication failed"
    mkdir -p "$SB/inert"
    if nftban_boot_projection_publish_inert "$SB/inert/nftban-boot.nft" 2>"$SB/c3.err"; then
        [[ ! -e "$SB/inert/nftban-emergency.nft" ]] && ok "inert publication writes no E1" || bad "inert publication wrote E1"
    else bad "inert publish failed: $(cat "$SB/c3.err")"; fi
else
    inf "nft -c cannot run here: publication arms need a decidable validator (skipped)"
fi

echo "=== D. boot-content, real kernel (private netns) ==="
if [[ "${NFTBAN_NETNS_TEST:-}" != 1 || $(id -u) != 0 || -z "${NFTBAN_TEST_VALIDATE:-}" ]]; then
    inf "skipped: needs root inside a private netns, NFTBAN_NETNS_TEST=1 and NFTBAN_TEST_VALIDATE"
elif [[ "$(readlink /proc/self/ns/net)" == "$(readlink /proc/1/ns/net)" ]]; then
    bad "REFUSING: not in a private network namespace (would touch the host firewall)"
else
    D="$SB/d"; mkdir -p "$D/run" "$D/data" "$D/writers" "$D/bin"
    cp "$SB/e1.nft" "$D/e1.nft"
    cat > "$D/bin/nftban-core" <<'S'
#!/usr/bin/env bash
echo 'add element ip nftban blacklist_manual_ipv4 { 192.0.2.10 }'
echo 'add element ip nftban whitelist_ipv4 { 198.51.100.7 }'
echo 'add element ip6 nftban whitelist_ipv6 { 2001:db8::7 }'
echo "RULESET_CONTENT elements=3" >&2
S
    chmod 755 "$D/bin/nftban-core"
    echo 'NFTBAN_ENABLED="true"' > "$D/services.conf"
    printf '#!/usr/sbin/nft -f\n# NFTBAN-GENERATION: %s\ntable ip nftban { }\n' "$GEN" > "$D/proj.nft"
    dc() { rm -f "$D/run/boot-content.state" "$D/marker.json"
           NFTBAN_BOOT_STATE_DIR="$D/run" NFTBAN_SERVICES_CONF="$D/services.conf" NFTBAN_CORE="$D/bin/nftban-core" \
           NFTBAN_DATA_DIR="$D/data" NFTBAN_WRITERS_DIR="$D/writers" NFTBAN_VALIDATE="$NFTBAN_TEST_VALIDATE" \
           NFTBAN_BOOT_PROJECTION="$D/proj.nft" NFTBAN_BOOT_EMERGENCY="$D/e1.nft" NFTBAN_RECOVERY_MARKER="$D/marker.json" \
           bash "$HELPER" content >/dev/null 2>&1; sed -n 's/^outcome=//p' "$D/run/boot-content.state"; }
    foreign() { nft flush ruleset; nft add table inet f2a2foreign; nft add chain inet f2a2foreign c '{ type filter hook input priority 10; policy accept; }'; }
    e1_in_kernel() {
        local f
        for f in ip ip6; do
            grep -q 'policy drop' <<<"$(nft list chain "$f" nftban input 2>/dev/null)" || return 1
            grep -q 'nftban:emergency' <<<"$(nft list chain "$f" nftban input 2>/dev/null)" || return 1
            grep -q 'policy drop' <<<"$(nft list chain "$f" nftban forward 2>/dev/null)" || return 1
        done
        grep -q 198.51.100.7 <<<"$(nft list set ip nftban whitelist_ipv4 2>/dev/null)" && grep -q 2001:db8::7 <<<"$(nft list set ip6 nftban whitelist_ipv6 2>/dev/null)"
    }
    vstat() { local j; j="$("$NFTBAN_TEST_VALIDATE" --json 2>/dev/null)"; j="$(grep -oE '"status"[[:space:]]*:[[:space:]]*"[a-z]+"' <<<"$j")"; j="${j%%$'\n'*}"; j="${j%\"}"; printf '%s' "${j##*\"}"; }

    foreign; o=$(dc)
    if [[ "$o" == emergency-loaded ]] && e1_in_kernel && [[ "$(vstat)" == emergency ]] && nft list table inet f2a2foreign >/dev/null 2>&1 \
       && grep -q '"failure_class":"BOOT_LOAD_FAILED"' "$D/marker.json" && ! nft list set ip nftban blacklist_manual_ipv4 >/dev/null 2>&1; then
        ok "D1 nothing loaded -> E1 + whitelist in the kernel, validator EMERGENCY, foreign table kept, marker, no ban set"
    else bad "D1 outcome=$o vstat=$(vstat) $(cat "$D/run/boot-content.state" 2>/dev/null)"; fi
    # Row 1309, real kernel: the upgrade consent gate's own reader finds no unmanaged forward rule
    # in a loaded E1.
    um=$( (source "$ROOT/cli/lib/nftban/lib/nftban_immutable_owned.sh" >/dev/null 2>&1; nftban_forward_unmanaged_rules) 2>&1 ); um_rc=$?
    [[ $um_rc -eq 0 && -z "$um" ]] && ok "D1b row 1309: loaded E1 -> the consent gate sees no unmanaged forward rule" || bad "D1b gate rc=$um_rc saw: $um"

    o=$(dc); [[ "$o" == emergency-active ]] && ok "D2 E1 already loaded -> emergency-active" || bad "D2 outcome=$o"

    foreign; nft -f - <<'N'
table ip nftban {
  set whitelist_ipv4 { type ipv4_addr; flags interval; }
  set ssh_ports { type inet_service; }
}
table ip6 nftban {
  set whitelist_ipv6 { type ipv6_addr; flags interval; }
  set ssh_ports { type inet_service; }
}
N
    nft list table ip nftban >/dev/null 2>&1 && ! nft list chain ip nftban input >/dev/null 2>&1 || bad "D3 precondition: hookless tables not in place"
    o=$(dc); [[ "$o" == emergency-loaded ]] && e1_in_kernel && [[ "$(vstat)" == emergency ]] && ok "D3 hookless tables -> E1 replaces them" || bad "D3 outcome=$o vstat=$(vstat)"

    foreign
    if nft -f "$SB/rendered.nft" 2>"$SB/d4.err"; then
        o=$(dc)
        [[ "$o" == content-loaded ]] && grep -q 192.0.2.10 <<<"$(nft list set ip nftban blacklist_manual_ipv4 2>/dev/null)" && ! grep -q nftban:emergency <<<"$(nft list chain ip nftban input 2>/dev/null)" \
            && ok "D4 full projection (READY) -> contents loaded, no E1" || bad "D4 outcome=$o"
        nft delete table ip6 nftban
        o=$(dc); [[ "$o" == emergency-loaded ]] && e1_in_kernel && ok "D5 ip6 family absent -> E1 for both families" || bad "D5 outcome=$o"
    else bad "D4 could not load the rendered projection: $(head -3 "$SB/d4.err")"; fi

    # Boot-time failures of the NORMAL projection that E1 must survive (the projection load is
    # one transaction: when nft refuses it, nothing of it is in the kernel).
    bootfail() {  # <label> <projection file>
        foreign; cp "$SB/e1.nft" "$D/e1.nft"
        if nft -f "$2" >/dev/null 2>&1; then bad "$1 precondition: the broken projection loaded"; return; fi
        o=$(dc)
        [[ "$o" == emergency-loaded ]] && e1_in_kernel && [[ "$(vstat)" == emergency ]] && ok "$1 -> projection refused at boot, E1 loaded + verified" || bad "$1 outcome=$o vstat=$(vstat)"
    }
    awk '{print} /^table ip nftban \{$/ && !done {print "    set f2a2_conflict { type ipv4_addr; flags interval; elements = { 192.0.2.0/24, 192.0.2.5 } }"; done=1}' "$SB/rendered.nft" > "$D/p-conflict.nft"
    bootfail "D7 invalid element in a set E1 does not copy" "$D/p-conflict.nft"
    awk '{print} /^table ip nftban \{$/ && !done {print "    set f2a2_small { type ipv4_addr; size 1; elements = { 192.0.2.1, 192.0.2.2 } }"; done=1}' "$SB/rendered.nft" > "$D/p-full.nft"
    bootfail "D8 set over its size in a set E1 does not copy" "$D/p-full.nft"
    head -c "$(( $(wc -c < "$SB/rendered.nft") / 2 ))" "$SB/rendered.nft" > "$D/p-trunc.nft"
    bootfail "D9 truncated projection file" "$D/p-trunc.nft"
    awk '{print} /^table ip nftban \{$/ && !done {print "    chain f2a2_broken { this is not nft }"; done=1}' "$SB/rendered.nft" > "$D/p-syntax.nft"
    bootfail "D10 (B03) invalid syntax outside the copied sets" "$D/p-syntax.nft"

    # D11 failure INSIDE the access contract: a whitelist element the kernel refuses -> E1 is
    #     NOT loaded without it (U-7: never narrowed silently): nothing loaded, UNPROTECTED.
    foreign; cp "$SB/e1.nft" "$D/e1.nft"
    cp "$D/bin/nftban-core" "$D/core.good"
    printf '#!/usr/bin/env bash\necho "add element ip nftban whitelist_ipv4 { 198.51.100.7 }"\necho "add element ip nftban whitelist_ipv4 { 2001:db8::9 }"\n' > "$D/bin/nftban-core"
    o=$(dc)
    [[ "$o" == emergency-failed ]] && grep -q 'NO NFTBan filtering' "$D/run/boot-content.state" && ! nft list table ip nftban >/dev/null 2>&1 && [[ "$(vstat)" != emergency ]] \
        && grep -q '"last_health_state":"down"' "$D/marker.json" && ok "D11 bad whitelist element -> E1 not loaded without it: nothing loaded, UNPROTECTED" || bad "D11 outcome=$o"
    # D12 whitelist cannot be rendered -> same: no E1 without the access contract.
    printf '#!/usr/bin/env bash\necho "refused: whitelist.d unreadable" >&2\nexit 3\n' > "$D/bin/nftban-core"
    o=$(dc)
    [[ "$o" == emergency-failed ]] && grep -q 'whitelist could not be rendered' "$D/run/boot-content.state" && ! nft list table ip nftban >/dev/null 2>&1 \
        && ok "D12 whitelist not renderable -> E1 not loaded, UNPROTECTED" || bad "D12 outcome=$o"
    cp "$D/core.good" "$D/bin/nftban-core"

    # D13 (v1.241 crash consistency) the projection of a newer candidate next to the previous
    #     E1 (arm C9): E1 may admit an obsolete SSH port -> NOT loaded, UNPROTECTED, marker down.
    if [[ -s "$SB/stale.proj" && -s "$SB/stale.e1" ]]; then
        foreign; cp "$SB/stale.e1" "$D/e1.nft"; cp "$D/proj.nft" "$D/proj.keep"; cp "$SB/stale.proj" "$D/proj.nft"
        o=$(dc)
        [[ "$o" == emergency-failed ]] && grep -q 'from another publication' "$D/run/boot-content.state" && ! nft list table ip nftban >/dev/null 2>&1 \
            && grep -q '"last_health_state":"down"' "$D/marker.json" && nft list table inet f2a2foreign >/dev/null 2>&1 \
            && ok "D13 stale E1 (generation differs from the projection) -> not loaded, UNPROTECTED, marker" || bad "D13 outcome=$o $(cat "$D/run/boot-content.state" 2>/dev/null)"
        # D14 control: the same files with matching generations -> E1 loads.
        foreign; sed "s/^# NFTBAN-GENERATION: .*/$(grep -m1 '^# NFTBAN-GENERATION: ' "$SB/stale.proj")/" "$SB/stale.e1" > "$D/e1.nft"
        o=$(dc); [[ "$o" == emergency-loaded ]] && e1_in_kernel && ok "D14 control: same generation -> E1 loaded" || bad "D14 outcome=$o"
        # D15 projection absent: nothing to compare -> the last published E1 loads.
        foreign; rm -f "$D/proj.nft"; cp "$SB/stale.e1" "$D/e1.nft"
        o=$(dc); [[ "$o" == emergency-loaded ]] && e1_in_kernel && ok "D15 projection absent -> E1 loaded" || bad "D15 outcome=$o"
        cp "$D/proj.keep" "$D/proj.nft"; cp "$SB/e1.nft" "$D/e1.nft"
    else bad "D13 precondition: C9 did not produce the stale pair"; fi

    foreign; sed 's/hook forward priority 0; policy drop;/hook forward priority 0; policy accept;/' "$SB/e1.nft" > "$D/e1.nft"
    o=$(dc); [[ "$o" == emergency-failed ]] && grep -q 'NOT verified' "$D/run/boot-content.state" && [[ "$(vstat)" != emergency ]] \
        && ok "D6 E1 with forward accept -> emergency-failed, never EMERGENCY" || bad "D6 outcome=$o vstat=$(vstat)"
    nft flush ruleset
fi

echo "=== boot_emergency_e1: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
