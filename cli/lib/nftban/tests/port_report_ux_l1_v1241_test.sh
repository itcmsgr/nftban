#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L1 - port report says what the code knows (U3 U4 U5 U7 U15)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="port_report_ux_l1_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 UX-L1 (ux_reconciliation_v1241.md). Drives the REAL core/nftban_report_port.sh (its own IFS=$'\\n\\t' plane) against a stub nft that joins its arguments like the real nft (documentation data only). U3: the configured out-port list has no TAB, is headed 'not enforced: policy accept' in learning mode, the advice names 'nftban egress audit' and no longer says to uncomment log lines, and an unreadable output chain is UNKNOWN, not Learning. U7: an EXPOSED row says 'local view; external reachability not tested', never 'Publicly reachable' / 'Effective Reachability'. U15: a row with no listener shows the registered name in parentheses (PROCESS '-' stays the authority). U5: sections are numbered in the order shown (1,2,3 by default; outbound alone = 1) and counts say port/protocol entries, not rules. U4: --active omits rows with no listener from the exposure section with a 'Hidden: N' footer; NFTBAN_PORT_COLLAPSE_RANGES (no reader) is removed. Set PRP_SUBJECT_ROOT to an older tree: the U3, U7, U15a, U5a-c and U4a,b,d arms FAIL there."
# meta:inventory.files="cli/lib/nftban/core/nftban_report_port.sh"
# meta:inventory.binaries="bash,mktemp"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="port_report_ux_l1_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="port-report"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
ROOT="${PRP_SUBJECT_ROOT:-$REPO}"
MOD="$ROOT/cli/lib/nftban/core/nftban_report_port.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241 UX-L1: port report wording and scope ==="
[[ -f "$MOD" ]] || { echo "  NOT_EXECUTED: $MOD missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
# Stub nft: answers "list chain|set <family> nftban <name>" from $FIX/<family>.<name>. Like the
# real nft (measured, nftables 1.0.9), it joins its arguments with spaces before parsing, so
# "ip nftban" passed as one argument works.
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-j" ]]; then [[ -f "$FIX/json" ]] && { cat "$FIX/json"; exit 0; }; exit 1; fi
if [[ "$1 $2" == "list ruleset" ]]; then [[ -f "$FIX/text" ]] && { cat "$FIX/text"; exit 0; }; exit 1; fi
IFS=' ' read -r -a a <<<"$*"; set -- "${a[@]}"
[[ "$1" == list && ( "$2" == chain || "$2" == set ) && "$4" == nftban && $# -eq 5 ]] || exit 1
f="$FIX/$3.$5"; [[ -f "$f" ]] || exit 1
cat "$f"
EOF
chmod 0755 "$SB/bin/nft"

# egress <fixture dir>: the OUTBOUND ENFORCEMENT section, as the port report prints it.
egress(){
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$1" MOD="$MOD" NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban" bash -c '
        # shellcheck source=/dev/null
        source "$MOD"
        nftban_port_render_egress_status
    ' 2>&1 || echo "RC=$?"
}
mk(){ local d="$SB/$1"; mkdir -p "$d"; printf '%s' "$d"; }
chain(){ printf 'table %s nftban {\n\tchain output {\n\t\ttype filter hook output priority filter; policy %s;\n\t\tmeta l4proto tcp tcp dport @tcp_ports_out ct state new counter accept\n\t}\n}\n' "$1" "$2"; }

echo "[U3] outbound enforcement"
d="$(mk u3-learn)"
chain ip accept > "$d/ip.output"; chain ip6 accept > "$d/ip6.output"
# nft prints set elements wrapped and TAB-indented.
printf 'table ip nftban {\n\tset tcp_ports_out {\n\t\ttype inet_service\n\t\telements = { 22, 25, 53,\n\t\t\t     80, 443 }\n\t}\n}\n' > "$d/ip.tcp_ports_out"
printf 'table ip nftban {\n\tset udp_ports_out {\n\t\ttype inet_service\n\t\telements = { 53,\n\t\t\t     123 }\n\t}\n}\n' > "$d/ip.udp_ports_out"
o="$(egress "$d")"
[[ "$o" == *"IPv4 Policy: accept"* && "$o" == *"IPv6 Policy: accept"* ]] && ok "U3a output chains read (policy accept, not unknown)" || no "U3a policies not read" "$o"
[[ "$o" == *"Configured TCP Out (not enforced: policy accept): 22,25,53,80,443"* ]] && ok "U3b TCP list: no TAB, headed 'not enforced: policy accept'" || no "U3b TCP list" "$o"
[[ "$o" == *"Configured UDP Out (not enforced: policy accept): 53,123"* ]] && ok "U3c UDP list: no TAB, headed" || no "U3c UDP list" "$o"
[[ "$o" != *"uncomment"* && "$o" == *"To audit: nftban egress audit"* ]] && ok "U3d advice = nftban egress audit, no 'uncomment log lines'" || no "U3d advice" "$o"
[[ "$o" != *$'\t'* ]] && ok "U3e no TAB anywhere in the section" || no "U3e TAB in output"

d="$(mk u3-enf)"
chain ip drop > "$d/ip.output"; chain ip6 drop > "$d/ip6.output"
printf 'table ip nftban {\n\tset tcp_ports_out {\n\t\ttype inet_service\n\t\telements = { 22, 443 }\n\t}\n}\n' > "$d/ip.tcp_ports_out"
o="$(egress "$d")"
[[ "$o" == *"Enforced"* && "$o" == *"Configured TCP Out: 22,443"* && "$o" != *"not enforced"* ]] && ok "U3f drop policy: Enforced, list without the 'not enforced' head" || no "U3f enforced" "$o"

d="$(mk u3-unread)"
o="$(egress "$d")"
[[ "$o" == *"UNKNOWN (output chain unreadable)"* && "$o" != *"Learning"* ]] && ok "U3g unreadable output chain: UNKNOWN, not Learning" || no "U3g unreadable" "$o"

echo "[U7] exposure is a local view"
# Input chain allows tcp 22; the nftban forward chain exists with policy drop (no DNAT).
RS="$(mk ruleset)"
printf 'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 22 accept\n\t}\n}\n' > "$RS/text"
printf '{"nftables":[{"metainfo":{"json_schema_version":1}},{"chain":{"family":"ip","table":"nftban","name":"forward","handle":3,"type":"filter","hook":"forward","prio":0,"policy":"drop"}}]}\n' > "$RS/json"
# table <fixture dir> <listener setup>: the full table view with the given listeners.
table(){
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$1" MOD="$MOD" SETUP="$2" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_TABLE_IPV4="ip nftban" NFTBAN_TABLE_IPV6="ip6 nftban" bash -c '
        # shellcheck source=/dev/null
        source "$MOD"
        nftban_port_gather_nft_rules
        eval "$SETUP"
        nftban_port_render_table
    ' 2>&1 || echo "RC=$?"
}
LISTEN22='NFTBAN_PORT_LISTEN_MAP["tcp_22_ipv4"]="sshd"; NFTBAN_PORT_BIND_ADDR["tcp_22_ipv4"]="0.0.0.0"'
t="$(table "$RS" "$LISTEN22")"
row="$(grep -E '^22 ' <<<"$t" || true)"
[[ "$row" == *EXPOSED* && "$row" == *"external reachability not tested"* ]] && ok "U7a EXPOSED row: local view, external reachability not tested" || no "U7a row" "${row:-<no 22 row>}"
[[ "$t" != *"Publicly reachable"* && "$t" != *"Effective Reachability"* ]] && ok "U7b no 'Publicly reachable' / 'Effective Reachability' anywhere" || no "U7b reachability wording still present"
[[ "$t" == *"SERVICE EXPOSURE (local view)"* ]] && ok "U7c section 1 is titled 'local view'" || no "U7c title"

echo "[U15] service name without a listener"
# tcp 22 allowed, nothing listening: the name is the registered one, not an installed service.
t="$(table "$RS" ":")"
row="$(grep -E '^22 ' <<<"$t" || true)"
IFS=' ' read -r -a f <<<"$row" || true
[[ "${f[2]:-}" == "(SSH)" || "${f[2]:-}" == "(ssh)" ]] && ok "U15a no listener: SERVICE shows '(registered name)'" || no "U15a service column" "${row:-<no 22 row>}"
[[ "${f[3]:-}" == "-" ]] && ok "U15b PROCESS stays '-'" || no "U15b process column" "${row:-<no 22 row>}"
t="$(table "$RS" "$LISTEN22")"
row="$(grep -E '^22 ' <<<"$t" || true)"
IFS=' ' read -r -a f <<<"$row" || true
[[ "${f[2]:-}" != \(* && "${f[3]:-}" == sshd ]] && ok "U15c with a listener: plain service name, PROCESS sshd" || no "U15c listener row" "$row"

echo "[U5] section numbers follow what is shown; entries, not rules"
t="$(table "$RS" ":")"
s="$(grep -oE 'SECTION [0-9]+: [A-Z -]+' <<<"$t" | sed 's/ *$//' | tr '\n' ';' || true)"
[[ "$s" == "SECTION 1: SERVICE EXPOSURE;SECTION 2: OUTBOUND FIREWALL POLICY;SECTION 3: PER-IP ACCESS RULES;" ]] \
    && ok "U5a default view numbered 1,2,3 (no gap for the hidden inbound section)" || no "U5a numbering" "$s"
[[ "$t" == *"1 port/protocol entries are allowed by NFTBan with no running service"* && "$t" != *"firewall rule(s) allow ports"* ]] \
    && ok "U5b UNUSED note counts port/protocol entries, not rules" || no "U5b note" "$(grep -E 'NOTE' <<<"$t" || true)"
t="$(table "$RS" "NFTBAN_PORT_SECTION=outbound")"
[[ "$t" == *"SECTION 1: OUTBOUND FIREWALL POLICY"* && "$t" == *"Total outbound port/protocol entries allowed: 0"* ]] \
    && ok "U5c outbound-only view: SECTION 1, total counts entries" || no "U5c outbound view" "$(grep -E 'SECTION|Total' <<<"$t" || true)"
box="$(grep -E '^│  SECTION' <<<"$t" || true)"
top="$(grep -m1 -E '^┌' <<<"$t" || true)"
w="$(LC_ALL=C.UTF-8 bash -c 'printf "%s/%s" "${#1}" "${#2}"' _ "$box" "$top")"
[[ "${w%/*}" == "${w#*/}" && -n "$box" ]] && ok "U5d header box line as wide as its border ($w chars)" || no "U5d box width $w" "$box"

echo "[U4] --active applies to the exposure section"
R2="$(mk ruleset2)"
printf 'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 22 accept\n\t\ttcp dport 8080 accept\n\t}\n}\n' > "$R2/text"
cp "$RS/json" "$R2/json"
t="$(table "$R2" "$LISTEN22; NFTBAN_PORT_ACTIVE_ONLY=1")"
[[ -n "$(grep -E '^22 ' <<<"$t" || true)" && -z "$(grep -E '^8080 ' <<<"$t" || true)" ]] && ok "U4a --active: listener row kept, UNUSED 8080 row omitted" || no "U4a rows" "$(grep -E '^(22|8080) ' <<<"$t" || true)"
[[ "$t" == *"Hidden: 1 (no listener; --active)"* ]] && ok "U4b footer: Hidden: 1" || no "U4b footer" "$(grep -E 'Total:' <<<"$t" || true)"
t="$(table "$R2" "$LISTEN22")"
[[ -n "$(grep -E '^8080 ' <<<"$t" || true)" && "$t" != *"Hidden:"* ]] && ok "U4c default view: 8080 shown, no Hidden footer" || no "U4c default" "$(grep -E '^(22|8080) |Total:' <<<"$t" || true)"
c="$(env -i PATH="/usr/bin:/bin" MOD="$MOD" bash -c 'source "$MOD"; declare -p NFTBAN_PORT_COLLAPSE_RANGES >/dev/null 2>&1 && echo defined || echo absent' 2>/dev/null || true)"
[[ "$c" == absent ]] && ok "U4d NFTBAN_PORT_COLLAPSE_RANGES (no reader) is gone" || no "U4d dead key still defined" "$c"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
