#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - selftest expectations match current product behaviour
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="selftest_expectations_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 BUG-SELFTEST-STALE-EXPECTATIONS-11-FALSE-FAILS-INCL-FALSE-LOCKOUT-RISK. Sources the REAL tests/selftest.sh (its main() is guarded) and drives the changed sections over PATH stubs for nftban, nft and ip, an nftban-core stub and fixture files. Asserts: (1) a ban of a documentation address is a PASS only when it is REFUSED (non-zero exit, 'non-bannable address' in the output, address not in the kernel set) and a FAIL when it enters the set or fails for another reason; the ban/unban lifecycle is NOT EXECUTED (skipped), never PASS; (2) 'ban whitelisted IP' needs the whitelist add to reach the kernel set and a 'whitelisted' refusal, and a class refusal does not count as the whitelist guard; (3) 'whitelist removes ban' is skipped, not passed, when the ban never happened; (4) host-owned addresses PASS when whitelisted (kernel lookup, interval-aware, no substring match) or on the daemon never-ban list (exact or IPv4 CIDR), FAIL with RISK OF LOCKOUT when on neither, and are skipped when the list is unreadable; (5) feeds are validated only when the feeds switch is on with a selected feed, and an empty set then FAILS; (6) geoban countries come from geoban.d <NN>-ban-<CC>.conf and a short set FAILS. Every PASS arm has a planted-failure arm. In-memory/hermetic: documentation IPs only, stubs only, no traffic, no firewall change."
#
# meta:input="Fixture sets, never-ban list, feeds JSON and geoban.d files in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq,grep,sed"
# meta:inventory.files="cli/lib/nftban/tests/selftest.sh"
# meta:inventory.binaries="bash,jq,grep,sed"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_EXEMPT_LIST"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="selftest_expectations_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="selftest"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ST="$SCRIPT_DIR/selftest.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
[[ -r "$ST" ]] || { echo "PRECONDITION_MISSING: $ST" >&2; exit 1; }
for f in smoke_ban_refusal _never_ban_covers _host_ip_protection_row run_lifecycle_tests \
         run_whitelist_safety_tests run_feeds_nft_validation run_geoban_nft_validation; do
    grep -q "^${f}() {" "$ST" || { echo "PRECONDITION_MISSING: ${f}() in $ST" >&2; exit 1; }
done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/selftest_truth.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/lib/bin" "$T/log" "$T/conf/geoban.d"

# --- nft stub: sets are files $T/sets/<set> (one element per line). `get element`
# answers like the kernel: exact element, or an IPv4 address inside a 127.0.0.0/8 line.
# `-j list set` reports $T/count/<set> elements (absent file = the set does not exist).
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
S="$FX/sets"
if [[ "$1" == "get" && "$2" == "element" ]]; then
    set_name="$5"; el="${6//[\{\} ]/}"
    [[ -f "$S/$set_name" ]] || exit 1
    grep -qxF -- "$el" "$S/$set_name" && exit 0
    [[ "$el" == 127.* ]] && grep -qxF "127.0.0.0/8" "$S/$set_name" && exit 0
    exit 1
fi
if [[ "$1" == "-j" && "$2" == "list" && "$3" == "set" ]]; then
    c="$FX/count/$6"; [[ -f "$c" ]] || exit 1
    n=$(cat "$c"); jq -cn --argjson n "$n" '{nftables:[{set:{elem:[range($n)]}}]}'; exit 0
fi
if [[ "$1" == "list" && "$2" == "set" ]]; then
    [[ -f "$S/$5" ]] && { echo "set $5 {"; sed 's/^/\t/' "$S/$5"; echo "}"; }; exit 0
fi
exit 1
EOF
# --- nftban stub: behaviour chosen per arm through $FX/mode.
cat > "$T/bin/nftban" <<'EOF'
#!/bin/bash
S="$FX/sets"; mode=$(cat "$FX/mode" 2>/dev/null)
setv4() { [[ "$1" == *:* ]] && echo "$2_ipv6" || echo "$2_ipv4"; }
case "$1" in
  ban)
    ip="$2"
    if grep -qxF -- "$ip" "$S/$(setv4 "$ip" whitelist)" 2>/dev/null && [[ "$mode" != class_only ]]; then
        echo "WARNING: IP $ip is currently whitelisted!" >&2; exit 1
    fi
    case "$mode" in
      refuse|class_only) echo "Step 1: Validating IP address..."; echo "Error: failed to persist ban: refusing to persist non-public/non-bannable address $ip to blacklist (reserved-doc-or-cgnat)" >&2; exit 1 ;;
      enter|wl_keeps_ban) echo "$ip" >> "$S/$(setv4 "$ip" blacklist_manual)"; echo "IP $ip banned"; exit 0 ;;
      other)  echo "Error: failed to ban via IPC: daemon not reachable" >&2; exit 1 ;;
    esac ;;
  unban)
    f="$S/$(setv4 "$2" blacklist_manual)"; [[ -f "$f" ]] && { grep -vxF -- "$2" "$f" > "$f.n"; mv "$f.n" "$f"; }; exit 0 ;;
  whitelist)
    f="$S/$(setv4 "$3" whitelist)"
    case "$2" in
      add) [[ "$mode" == wl_broken ]] && exit 0
           echo "$3" >> "$f"
           if [[ "$mode" != wl_keeps_ban ]]; then b="$S/$(setv4 "$3" blacklist_manual)"; [[ -f "$b" ]] && { grep -vxF -- "$3" "$b" > "$b.n"; mv "$b.n" "$b"; }; fi
           exit 0 ;;
      remove) [[ -f "$f" ]] && { grep -vxF -- "$3" "$f" > "$f.n"; mv "$f.n" "$f"; }; exit 0 ;;
    esac ;;
esac
exit 0
EOF
# --- ip stub: host addresses from $FX/host4 / $FX/host6.
cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
case "$*" in
  "-4 addr show") echo "    inet 127.0.0.1/8 scope host lo"; while read -r a; do echo "    inet $a/24 brd x scope global eth0"; done < "$FX/host4" ;;
  "-6 addr show scope global") while read -r a; do echo "    inet6 $a/64 scope global"; done < "$FX/host6" ;;
  route) echo "default via 192.0.2.1 dev eth0" ;;
esac
EOF
# --- nftban-core stub: `feeds status --json` = $FX/feeds.json.
cat > "$T/lib/bin/nftban-core" <<'EOF'
#!/bin/bash
[[ "$1 $2 $3" == "feeds status --json" && -f "$FX/feeds.json" ]] && cat "$FX/feeds.json" && exit 0
exit 1
EOF
chmod +x "$T/bin/"* "$T/lib/bin/nftban-core"

# reset <mode>: fresh fixture state.
reset() {
    rm -rf "$T/fx"; mkdir -p "$T/fx/sets" "$T/fx/count"
    echo "$1" > "$T/fx/mode"
    : > "$T/fx/sets/blacklist_manual_ipv4"; : > "$T/fx/sets/blacklist_manual_ipv6"
    printf '127.0.0.0/8\n' > "$T/fx/sets/whitelist_ipv4"; printf '::1\n' > "$T/fx/sets/whitelist_ipv6"
    : > "$T/fx/host4"; : > "$T/fx/host6"
    rm -f "$T/conf/geoban.d/"*
}
# run <function...>: source the REAL selftest.sh in a child and run the named sections.
# Prints the section output (colour stripped) and a final COUNTS line.
run() {
    env PATH="$T/bin:$PATH" FX="$T/fx" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/conf" \
        NFTBAN_LOG_DIR="$T/log" NFTBAN_EXEMPT_LIST="${EXEMPT:-$T/fx/exempt.list}" \
        bash -c '
        source "$1" || exit 90
        set +e
        sleep() { :; }
        systemctl() { return 0; }
        shift
        for f in "$@"; do "$f"; done
        echo "COUNTS total=$TESTS_TOTAL pass=$TESTS_PASSED fail=$TESTS_FAILED skip=$TESTS_SKIPPED timeout=$TESTS_TIMEOUT"
        rm -f -- "$SMOKE_LOG"
    ' _ "$ST" "$@" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'
}
has()  { grep -qF -- "$2" <<<"$1"; }
cnt()  { sed -n 's/.*COUNTS \(.*\)/\1/p' <<<"$1"; }

echo "=== 1. ban of a documentation address: refusal is the PASS; the lifecycle is NOT EXECUTED ==="
reset refuse; out=$(run run_lifecycle_tests)
has "$out" "[PASS] IPv4 ban refusal — 198.51.100.99 refused" && ok "1a IPv4 refusal PASS" || bad "1a IPv4 refusal: $(grep 'ban refusal' <<<"$out" | head -2)"
has "$out" "[PASS] IPv6 ban refusal — 2001:db8::dead:beef refused" && ok "1b IPv6 refusal PASS" || bad "1b IPv6 refusal"
has "$out" "ban → unban lifecycle: NOT EXECUTED" && ok "1c lifecycle reported NOT EXECUTED" || bad "1c lifecycle not reported"
has "$out" "command failed: nftban ban" && bad "1d old false FAIL still present" || ok "1d no 'command failed: nftban ban' false FAIL"
[[ "$(cnt "$out")" == *"fail=0"* ]] && ok "1e no FAIL on a correct product: $(cnt "$out")" || bad "1e counts: $(cnt "$out")"
reset enter; out=$(run run_lifecycle_tests)
has "$out" "[FAIL] IPv4 ban refusal — 198.51.100.99 ENTERED blacklist_manual_ipv4" && ok "1f planted: an address that enters the set FAILS" || bad "1f planted enter: $(grep 'ban refusal' <<<"$out" | head -1)"
[[ ! -s "$T/fx/sets/blacklist_manual_ipv4" ]] && ok "1g the entered address is removed again" || bad "1g residue: $(cat "$T/fx/sets/blacklist_manual_ipv4")"
reset other; out=$(run run_lifecycle_tests)
has "$out" "[FAIL] IPv4 ban refusal — expected a non-bannable-class refusal, got exit=1: Error: failed to ban via IPC" && ok "1h planted: a failure for another reason FAILS with the real message" || bad "1h planted other: $(grep 'ban refusal' <<<"$out" | head -1)"

echo "=== 2. ban of a whitelisted IP ==="
reset refuse; out=$(run run_lifecycle_tests)
has "$out" "[PASS] Ban correctly rejected whitelisted IP with warning" && ok "2a whitelist guard PASS" || bad "2a: $(grep -i 'whitelisted' <<<"$out" | head -2)"
reset wl_broken; out=$(run run_lifecycle_tests)
has "$out" "[FAIL] Ban-whitelisted precondition — 'nftban whitelist add 198.51.100.77' did not reach whitelist_ipv4" && ok "2b planted: whitelist add that never reaches the set FAILS as a precondition" || bad "2b: $(grep -i 'whitelist' <<<"$out" | head -3)"
reset class_only; out=$(run run_lifecycle_tests)
has "$out" "[FAIL] Ban did not refuse the whitelisted IP (exit=1)" && ok "2c planted: a class refusal is not the whitelist guard" || bad "2c: $(grep -i 'whitelisted' <<<"$out" | head -2)"

echo "=== 3. whitelist removes a ban: skipped (not passed) when the ban never happened ==="
reset refuse; out=$(run run_lifecycle_tests)
has "$out" "Whitelist-removes-ban: NOT EXECUTED — precondition not met" && ok "3a reported NOT EXECUTED" || bad "3a"
has "$out" "[PASS] Whitelist correctly removed IP from blacklist" && bad "3b vacuous PASS still reported" || ok "3b no vacuous PASS"
reset enter; out=$(run run_lifecycle_tests)
has "$out" "[PASS] Whitelist correctly removed IP from blacklist" && ok "3c ban present + whitelist removes it = PASS" || bad "3c"
reset wl_keeps_ban
out=$(run run_lifecycle_tests)
has "$out" "[FAIL] IP still in blacklist after whitelisting" && ok "3d planted: whitelist that keeps the ban FAILS" || bad "3d: $(grep -i 'blacklist' <<<"$out" | head -3)"

echo "=== 4. host-owned addresses: whitelisted or never-ban list; otherwise RISK OF LOCKOUT ==="
reset refuse; echo 203.0.113.10 > "$T/fx/host4"; echo 2001:db8::10 > "$T/fx/host6"
printf '# NFTBan never-ban exemption list\n203.0.113.10\n2001:db8::10\n127.0.0.0/8\n' > "$T/fx/exempt.list"
out=$(run run_whitelist_safety_tests)
has "$out" "[PASS] Loopback 127.0.0.1 is whitelisted" && ok "4a 127.0.0.1 inside 127.0.0.0/8 counts as whitelisted (interval lookup)" || bad "4a: $(grep -i loopback <<<"$out")"
has "$out" "[PASS] Server IPv4 203.0.113.10 is protected by the never-ban guard" && ok "4b host v4 on never-ban list PASS" || bad "4b"
has "$out" "[PASS] Server IPv6 2001:db8::10 is protected by the never-ban guard" && ok "4c host v6 on never-ban list PASS" || bad "4c"
[[ "$(cnt "$out")" == *"fail=0"* ]] && ok "4d no lockout FAIL on a correct host: $(cnt "$out")" || bad "4d: $(cnt "$out")"
has "$out" "[WARN] Default gateway 192.0.2.1 NOT in whitelist" && ok "4d2 gateway on neither list keeps its WARN" || bad "4d2: $(grep -i gateway <<<"$out")"
echo 192.0.2.1 >> "$T/fx/exempt.list"; out=$(run run_whitelist_safety_tests)
has "$out" "[PASS] Default gateway 192.0.2.1 is protected by the never-ban guard" && ok "4d3 gateway on the never-ban list PASS" || bad "4d3: $(grep -i gateway <<<"$out")"
printf '# list\n198.51.100.0/24\n' > "$T/fx/exempt.list"; echo 198.51.100.20 > "$T/fx/host4"; : > "$T/fx/host6"
out=$(run run_whitelist_safety_tests)
has "$out" "[PASS] Server IPv4 198.51.100.20 is protected by the never-ban guard" && ok "4e IPv4 CIDR line on never-ban list covers the address" || bad "4e"
printf '# list\n203.0.113.10\n' > "$T/fx/exempt.list"; echo 203.0.113.10 > "$T/fx/host4"; echo 2001:db8::10 > "$T/fx/host6"
out=$(run run_whitelist_safety_tests)
has "$out" "[FAIL] Server IPv6 2001:db8::10 is neither whitelisted nor on the never-ban list - RISK OF LOCKOUT" && ok "4f planted: an unprotected host address FAILS" || bad "4f: $(grep 'IPv6' <<<"$out")"
has "$out" "nftban whitelist-system --dry-run" && ok "4g advice names a real command (preview first)" || bad "4g"
printf '# list\n203.0.113.100\n' > "$T/fx/exempt.list"; : > "$T/fx/host6"; echo 203.0.113.10 > "$T/fx/host4"; echo 203.0.113.100 >> "$T/fx/sets/whitelist_ipv4"
out=$(run run_whitelist_safety_tests)
has "$out" "[FAIL] Server IPv4 203.0.113.10 is neither" && ok "4h no substring match (203.0.113.100 does not cover 203.0.113.10)" || bad "4h: $(grep 'Server IPv4' <<<"$out")"
reset refuse; echo 203.0.113.10 > "$T/fx/host4"
out=$(EXEMPT="$T/fx/does-not-exist" run run_whitelist_safety_tests)
has "$out" "[WARN] Server IPv4 203.0.113.10 — cannot verify" && [[ "$(cnt "$out")" == *"skip=1"* ]] && ok "4i unreadable list = cannot verify (skipped, not PASS)" || bad "4i: $(grep 'Server IPv4' <<<"$out") $(cnt "$out")"
printf '127.0.0.1\n' > "$T/fx/sets/whitelist_ipv4"; : > "$T/fx/sets/whitelist_ipv6"; printf '# list\n' > "$T/fx/exempt.list"; : > "$T/fx/host4"
out=$(run run_whitelist_safety_tests)
has "$out" "[FAIL] IPv6 loopback ::1 NOT in whitelist - CRITICAL" && ok "4j planted: loopback missing from the whitelist still FAILS" || bad "4j"

echo "=== 5. feeds: validated only when switched on with a selected feed ==="
reset refuse
echo '{"master":false,"worst_state":"fresh","feeds":[{"name":"a","enabled":true}]}' > "$T/fx/feeds.json"
out=$(run run_feeds_nft_validation)
has "$out" "Feeds are switched off" && [[ "$(cnt "$out")" == "total=0 "* ]] && ok "5a switch off: no rows, says why" || bad "5a: $out"
has "$out" "/etc/nftban/feeds" && bad "5b pre-FHS path still read" || ok "5b pre-FHS /etc/nftban/feeds no longer read"
echo '{"master":true,"worst_state":"fresh","feeds":[{"name":"a","enabled":false}]}' > "$T/fx/feeds.json"
out=$(run run_feeds_nft_validation)
has "$out" "no feed is selected" && ok "5c on + none selected: skipped with reason" || bad "5c"
echo '{"master":true,"worst_state":"fresh","feeds":[{"name":"a","enabled":true}]}' > "$T/fx/feeds.json"
echo 0 > "$T/fx/count/blacklist_ipv4"; echo 0 > "$T/fx/count/blacklist_ipv6"
out=$(run run_feeds_nft_validation)
has "$out" "[FAIL] Feeds IPv4 in nft — 0 elements in blacklist_ipv4" && ok "5d planted: feeds on and selected but the set is empty FAILS" || bad "5d: $out"
echo 3860 > "$T/fx/count/blacklist_ipv4"
out=$(run run_feeds_nft_validation)
has "$out" "[PASS] Feeds IPv4 in nft — 3860 elements" && ok "5e loaded set PASS" || bad "5e"
rm -f "$T/fx/feeds.json"; out=$(run run_feeds_nft_validation)
has "$out" "Feeds status could not be read" && ok "5f unreadable feeds status: skipped with reason" || bad "5f"

echo "=== 6. geoban countries from geoban.d <NN>-ban-<CC>.conf ==="
reset refuse; out=$(run run_geoban_nft_validation)
has "$out" "No blocked country in $T/conf/geoban.d" && ok "6a none: skipped with reason" || bad "6a: $out"
has "$out" "geoban/geoban.conf" && bad "6b stale geoban.conf path still read" || ok "6b stale geoban.conf path no longer read"
echo "198.51.100.0/24" > "$T/conf/geoban.d/50-ban-CN.conf"; echo "x" > "$T/conf/geoban.d/40-whitelist-GR.conf"
echo 50 > "$T/fx/count/blacklist_ipv4"; echo 20 > "$T/fx/count/blacklist_ipv6"
out=$(run run_geoban_nft_validation)
has "$out" "Geoban countries configured: CN" && ok "6c CN detected, whitelist file ignored" || bad "6c: $(grep -i countries <<<"$out")"
has "$out" "[FAIL] Geoban IPv4 in nft — 50 elements" && ok "6d planted: short geoban set FAILS" || bad "6d"
echo 5000 > "$T/fx/count/blacklist_ipv4"; out=$(run run_geoban_nft_validation)
has "$out" "[PASS] Geoban IPv4 in nft — 5000 elements" && ok "6e loaded geoban set PASS" || bad "6e"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
