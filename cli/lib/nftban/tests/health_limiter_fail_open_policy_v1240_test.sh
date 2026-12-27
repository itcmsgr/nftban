#!/usr/bin/env bash
# =============================================================================
# NFTBan - limiter capacity health follows the set's at-capacity policy (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_limiter_fail_open_policy_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="BUG-HEALTH-LIMITER-CAPACITY-IGNORES-FAIL-OPEN-POLICY-SAYS-FALLTHROUGH: nftban_health_check_limiter_capacity printed CRITICAL 'new sources take the fallthrough verdict' for every saturated limiter, also for FAIL_OPEN_VISIBLE sets (lab VM 2026-12-07: ip ddos_syn_rate 65535/65535, where traffic is not affected). Locks: a saturated FAIL_OPEN set -> WARNING 'coverage reduced ... traffic is not affected', never CRITICAL/fallthrough; a saturated FAIL_CLOSED set keeps CRITICAL + today's fallthrough text; 80-94 % stays 'near capacity'; the check's FAIL_OPEN list equals the FAIL_OPEN rows of scripts/ci/data/nft-limiter-capacity-policy.tsv. The real function runs on nft -j fixtures (nft is a shell-function stub); no host or nft change."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,python3,jq"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_security.sh,scripts/ci/data/nft-limiter-capacity-policy.tsv"
# meta:inventory.binaries="bash,python3,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_limiter_fail_open_policy_v1240_test"
# meta:ta.owner="health"
# meta:ta.module="limiter-capacity"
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
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
LIB="$REPO_ROOT/cli/lib/nftban"
HC="$LIB/core/nftban_health_checks_security.sh"
MANIFEST="$REPO_ROOT/scripts/ci/data/nft-limiter-capacity-policy.tsv"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
[[ -f "$HC" && -f "$MANIFEST" ]] || { echo "FATAL: subject files missing" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { echo "SKIP: python3/jq not installed"; exit 0; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# set <name> <count> <size> -> one nft -j set object with <count> elements
setobj() {
    jq -n -c --arg n "$1" --argjson c "$2" --argjson s "$3" \
        '{set: {family: "ip", name: $n, table: "nftban", type: "ipv4_addr", size: $s,
                flags: ["dynamic", "timeout"], timeout: 300,
                elem: [range(0; $c) | {elem: {val: "10.0.\(. / 256 | floor).\(. % 256)", expires: 200}}]}}'
}
{
    printf '{"nftables": [{"metainfo": {"version": "1.0.9"}}, '
    setobj ddos_syn_rate 65535 65535;  printf ', '   # FAIL_OPEN, full
    setobj ddos_udp_flood 65535 65535; printf ', '   # FAIL_CLOSED, full
    setobj http_bot_meter 900 1000;    printf ', '   # FAIL_OPEN, 90 %
    setobj ddos_icmp_flood 10 65535                  # FAIL_CLOSED, low
    printf ']}\n'
} > "$WORK/ip.json"
printf '{"nftables": [{"metainfo": {"version": "1.0.9"}}, {"table": {"family": "ip6", "name": "nftban"}}]}\n' > "$WORK/ip6.json"

OUT="$(bash -c '
    set -uo pipefail
    export NFTBAN_LIB_DIR="$1"
    W="$2"
    # shellcheck source=/dev/null
    source "$3" >/dev/null 2>&1 || { echo "SOURCE_FAILED"; exit 1; }
    HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3
    declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
    NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()
    nft() { [[ "$1 $2 $3" == "-j list table" ]] && { cat "$W/$4.json"; return 0; }; return 1; }
    rc=0; nftban_health_check_limiter_capacity || rc=$?
    echo "RC=$rc"
    printf "ISSUE %s\n" "${NFTBAN_HEALTH_ISSUES[limiter_capacity]:-}"
    printf "ERR %s\n" "${NFTBAN_HEALTH_ERRORS[@]:-}"
    printf "WARN %s\n" "${NFTBAN_HEALTH_WARNINGS[@]:-}"
' _ "$LIB" "$WORK" "$HC" 2>&1)"
ISS="$(sed -n 's/^ISSUE //p' <<<"$OUT")"

if grep -q 'WARNING: ip ddos_syn_rate at 65535/65535 (100%) — coverage reduced — new sources are not recorded until entries expire; traffic is not affected' <<<"$ISS"; then
    ok "P1 saturated FAIL_OPEN set (ddos_syn_rate): WARNING, coverage reduced, traffic not affected"
else
    no "P1 FAIL_OPEN wording" "$ISS"
fi
# One issue per line (the issues are joined with spaces in the result map).
ISS_LINES="$(sed -E 's/ (WARNING|CRITICAL|UNKNOWN): /\n\1: /g' <<<"$ISS")"
SR_LINE="$(grep -E 'ip ddos_syn_rate ' <<<"$ISS_LINES" || true)"
if [[ "$SR_LINE" =~ CRITICAL|fallthrough ]]; then
    no "P2 FAIL_OPEN set still reported CRITICAL/fallthrough"
else
    ok "P2 FAIL_OPEN set never reported CRITICAL or 'fallthrough verdict'"
fi
if grep -q 'CRITICAL: ip ddos_udp_flood at 65535/65535 (100%) — SATURATED: new sources take the fallthrough verdict until entries expire' <<<"$ISS"; then
    ok "P3 saturated FAIL_CLOSED set (ddos_udp_flood) keeps CRITICAL + the fallthrough text"
else
    no "P3 FAIL_CLOSED wording changed" "$ISS"
fi
grep -q 'WARNING: ip http_bot_meter at 900/1000 (90%) — near capacity' <<<"$ISS" \
    && ok "P4 80-94 % stays 'near capacity'" || no "P4 near-capacity line" "$ISS"
grep -q 'ddos_icmp_flood' <<<"$ISS" && no "P5 a low-fill limiter was reported" || ok "P5 low fill not reported"
grep -q '^RC=3' <<<"$OUT" && ok "P6 status CRITICAL because a FAIL_CLOSED set is saturated" || no "P6 status" "$(grep '^RC=' <<<"$OUT")"

# Only a FAIL_OPEN set saturated -> WARNING, not CRITICAL.
{
    printf '{"nftables": [{"metainfo": {"version": "1.0.9"}}, '
    setobj ddos_syn_offenders 65535 65535
    printf ']}\n'
} > "$WORK/ip.json"
OUT2="$(bash -c '
    set -uo pipefail
    export NFTBAN_LIB_DIR="$1"; W="$2"
    # shellcheck source=/dev/null
    source "$3" >/dev/null 2>&1 || exit 1
    HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3
    declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
    NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()
    nft() { [[ "$1 $2 $3" == "-j list table" ]] && { cat "$W/$4.json"; return 0; }; return 1; }
    rc=0; nftban_health_check_limiter_capacity || rc=$?
    echo "RC=$rc ERRS=${#NFTBAN_HEALTH_ERRORS[@]} WARNS=${#NFTBAN_HEALTH_WARNINGS[@]}"
' _ "$LIB" "$WORK" "$HC" 2>&1)"
[[ "$OUT2" == *"RC=1 ERRS=0 WARNS=1"* ]] && ok "P7 only a FAIL_OPEN set full: WARNING (rc 1), no error entry" || no "P7 FAIL_OPEN-only severity" "$OUT2"

# The check's list must equal the manifest's FAIL_OPEN rows (no second authority drift).
list="$(sed -n 's/^_NFTBAN_LIMITER_FAIL_OPEN="\(.*\)"$/\1/p' "$HC" | tr ' ' '\n' | sort)"
man="$(grep -vE '^[[:space:]]*(#|$)' "$MANIFEST" | awk -F'\t' '$4 == "FAIL_OPEN_VISIBLE" {print $1}' | sort)"
if [[ -n "$list" && "$list" == "$man" ]]; then
    ok "P8 FAIL_OPEN list == nft-limiter-capacity-policy.tsv FAIL_OPEN rows ($(wc -l <<<"$man") sets)"
else
    no "P8 FAIL_OPEN list drifted from the manifest" "$(diff <(echo "$list") <(echo "$man") | tr '\n' ' ')"
fi

# v1.242 (B1-075): the per-address SYN table keeps an entry for 15 s, in IPv4 and IPv6, in both files.
for f in nftables.conf.tpl nftables.conf; do for s in syn_meter_v4 syn_meter_v6; do
    got="$(awk -v s="set $s {" 'index($0, s) {c=1} c && /^        (size|flags|timeout) / {sub(/^ +/, ""); printf "%s;", $0} c && /^    }/ {exit}' "$REPO_ROOT/install/nftables/$f")"
    [[ "$got" == "size 65535;flags dynamic,timeout;timeout 15s;" ]] && ok "P9 $f $s: 15 s, size unchanged" || no "P9 $f $s" "$got"
done; done

echo ""
echo "=== health_limiter_fail_open_policy_v1240: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
