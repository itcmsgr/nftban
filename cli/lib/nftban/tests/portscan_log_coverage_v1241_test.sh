#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 S2: nftban portscan status shows the SYN log coverage (kernel named counters)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_log_coverage_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 S2 (owner GO 2026-12-21; BUG-PORTSCAN-CLASSIC-GLOBAL-SYN-LOG-LIMIT-SPENT-BY-WEB-VISITORS): the REAL nftban_portscan_status (text and --json) gets a 'PortScan — Log Coverage' block read from the named counters portscan_syn_eligible / portscan_syn_logged / input_syn_rate_exceeded with one nft -j list counters (table nftban, per family). A stub nft prints the fixture fixtures/portscan/log_coverage_counters.json. A: totals, per-family table, coverage %, closed-port rate exceeded separate, decoy counters of another table ignored. B: nft fails -> UNKNOWN / null, never 0. C: eligible 0 -> coverage N/A; a missing family -> UNKNOWN and totals UNKNOWN. D: scope and since lines. Fresh bash per run; mode resolver stubbed. In-memory unit test; no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan.sh (repo, read-only); cli/lib/nftban/tests/fixtures/portscan/log_coverage_counters.json; temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,jq"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep,jq"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_log_coverage_v1241_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan-classic"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAIN="$LIBDIR/core/nftban_portscan.sh"
FIX="$LIBDIR/tests/fixtures/portscan/log_coverage_counters.json"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION: jq not installed — NOT_EXECUTED"; exit 3; }
[[ -f "$FIX" ]] || { echo "PRECONDITION: fixture $FIX missing — NOT_EXECUTED"; exit 3; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/log" "$W/etc/conf.d/portscan" "$W/bin" "$W/data" "$W/cache"
for b in bash date awk sort tr grep wc cat mkdir dirname tail head sed cut stat jq; do
    p=$(command -v "$b") && ln -s "$p" "$W/bin/$b"
done
printf 'PORTSCAN_ENABLED="true"\nPORTSCAN_MODE="classic"\n' > "$W/etc/conf.d/portscan/main.conf"
printf 'PORTSCAN_CLASSIC_ACTION="block"\n' > "$W/etc/conf.d/portscan/classic.conf"
# Stub nft: only `nft -j list counters` answers, from $W/counters.json; $W/nft_fail -> exit 1.
cat > "$W/bin/nft" <<EOF
#!$(command -v bash)
[[ -e "$W/nft_fail" ]] && { echo "Error: Operation not permitted" >&2; exit 1; }
[[ "\$*" == "-j list counters" ]] && exec cat "$W/counters.json"
exit 1
EOF
chmod +x "$W/bin/nft"

status() { # $1 = text|json
    env -i PATH="$W/bin" HOME="$W" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" bash -c '
        source "$1" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
        nftban_module_report_modes() { echo "NFTBAN_REPORT_EFFECTIVE_MODE=classic"; }
        _nftban_portscan_suricata_is_available() { return 1; }
        if [[ "$2" == json ]]; then nftban_portscan_status true 2>/dev/null; else nftban_portscan_status 2>&1; fi' _ "$MAIN" "$1"
}
jv() { jq -c "$1" <<< "$J" 2>/dev/null; }
has() { grep -qF -- "$1" <<< "$T"; }

echo "=== A. fixture: totals, per-family table, coverage, closed-port separate ==="
cp "$FIX" "$W/counters.json"
J=$(status json); T=$(status text)
[[ "$(jv '.log_coverage.ipv4 | [.eligible,.logged,.closed_port_rate_exceeded,.coverage_pct]')" == "[14300,2733,637,19.1]" ]] \
    && ok "json ipv4 = 14300 / 2733 / 637 / 19.1%" || no "json ipv4" "$(jv '.log_coverage.ipv4')"
[[ "$(jv '.log_coverage.ipv6 | [.eligible,.logged,.closed_port_rate_exceeded,.coverage_pct]')" == "[400,400,12,100]" ]] \
    && ok "json ipv6 = 400 / 400 / 12 / 100%" || no "json ipv6" "$(jv '.log_coverage.ipv6')"
[[ "$(jv '.log_coverage.total | [.eligible,.logged,.closed_port_rate_exceeded,.coverage_pct]')" == "[14700,3133,649,21.3]" ]] \
    && ok "json total = 14700 / 3133 / 21.3%; closed-port 649 kept apart (decoy table 'other' ignored)" || no "json total" "$(jv '.log_coverage.total')"
[[ "$(jv '.module')" == '"portscan"' && "$(jv '.auto_ban')" == "true" ]] && ok "json: existing fields unchanged" || no "json existing fields" "$J"
has "PortScan — Log Coverage" && ok "text: block title" || no "text title" "$T"
grep -qE '^  Eligible SYN packets: +14700$' <<< "$T" && ok "text: Eligible SYN packets 14700" || no "text eligible" "$(grep Eligible <<< "$T")"
grep -qE '^  Logged SYN packets: +3133$' <<< "$T" && ok "text: Logged SYN packets 3133" || no "text logged" "$(grep Logged <<< "$T")"
grep -qE '^  Kernel logging coverage: +21\.3%$' <<< "$T" && ok "text: coverage 21.3%" || no "text coverage" "$(grep 'logging coverage:' <<< "$T")"
grep -qE '^  Closed-port SYN rate exceeded: +649 ' <<< "$T" && ok "text: closed-port rate exceeded 649 (separate)" || no "text closed-port" "$(grep 'Closed-port SYN' <<< "$T")"
grep -qE '^ +IPv4 +IPv6$' <<< "$T" && ok "text: IPv4 | IPv6 table header" || no "text table header" "$T"
grep -qE '^  Eligible +14300 +400$' <<< "$T" && ok "text table: Eligible 14300 | 400" || no "table eligible" "$(grep '  Eligible  ' <<< "$T")"
grep -qE '^  Logged +2733 +400$' <<< "$T" && ok "text table: Logged 2733 | 400" || no "table logged" "$(grep '  Logged  ' <<< "$T")"
grep -qE '^  Coverage +19\.1% +100%$' <<< "$T" && ok "text table: Coverage 19.1% | 100%" || no "table coverage" "$(grep '  Coverage  ' <<< "$T")"
grep -qE '^  Closed-port rate exceeded +637 +12$' <<< "$T" && ok "text table: Closed-port rate exceeded 637 | 12" || no "table closed-port" "$(grep 'Closed-port rate' <<< "$T")"

echo "=== B. counters unreadable -> UNKNOWN / null, never 0 ==="
: > "$W/nft_fail"
J=$(status json); T=$(status text)
[[ "$(jv '[.log_coverage.total[], .log_coverage.ipv4[], .log_coverage.ipv6[]] | unique')" == "[null]" ]] \
    && ok "json: every value null" || no "json unreadable" "$(jv '.log_coverage')"
grep -qE '^  Eligible SYN packets: +UNKNOWN$' <<< "$T" && grep -qE '^  Kernel logging coverage: +UNKNOWN$' <<< "$T" \
    && ok "text: UNKNOWN" || no "text unreadable" "$(grep -A12 'Log Coverage' <<< "$T")"
blk=$(grep -A10 'Log Coverage' <<< "$T" || true)
[[ "$blk" =~ \ 0($|[[:space:]]) ]] && no "text shows a 0 for an unreadable counter" "$blk" || ok "text: no 0 shown for unreadable counters"
rm -f "$W/nft_fail"

echo "=== C. eligible 0 -> N/A; family missing -> UNKNOWN, totals UNKNOWN ==="
jq -c '.nftables |= map(select((.counter.family? // "") != "ip6")
                        | if .counter.family? == "ip" and .counter.table? == "nftban"
                             and (.counter.name | startswith("portscan_syn_")) then .counter.packets = 0 else . end)' \
    "$FIX" > "$W/counters.json"
J=$(status json); T=$(status text)
[[ "$(jv '.log_coverage.ipv4 | [.eligible,.logged,.coverage_pct]')" == "[0,0,null]" ]] && ok "json ipv4: eligible 0 -> coverage null" || no "json ipv4 zero" "$(jv '.log_coverage.ipv4')"
[[ "$(jv '.log_coverage.ipv6 | [.eligible,.logged,.closed_port_rate_exceeded]')" == "[null,null,null]" ]] && ok "json ipv6 absent -> null" || no "json ipv6 absent" "$(jv '.log_coverage.ipv6')"
[[ "$(jv '.log_coverage.total.eligible')" == "null" ]] && ok "json total unknown when a family is unknown" || no "json total" "$(jv '.log_coverage.total')"
grep -qE '^  Coverage +N/A +UNKNOWN$' <<< "$T" && ok "text table: Coverage N/A | UNKNOWN" || no "text N/A" "$(grep '  Coverage  ' <<< "$T")"

echo "=== D. scope and since lines ==="
cp "$FIX" "$W/counters.json"
T=$(status text); J=$(status json)
has "Kernel logging coverage (module path), not detection effectiveness." && ok "text: scope line" || no "scope line" "$T"
has "Counters count since the last ruleset build or boot. Not exported to Prometheus in this release." && ok "text: since line + not-exported line" || no "since line" "$T"
[[ "$(jv '.log_coverage.scope')" == '"kernel logging coverage (module path), not detection effectiveness"' ]] && ok "json: scope" || no "json scope" "$J"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
