#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: PortScan classic SYN log limiter is measurable (named counters)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_syn_log_counter_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="INSTR-PORTSCAN-SYN-LOG-COUNTER (v1.239, owner GO 2026-11-28; instrumentation only). The classic SYN log rule (cli/lib/nftban/lib/nft_fragment.sh) has one limiter per family shared by every source. Renders the REAL fragment (standalone render-portscan, sandbox fragment dir) and checks two arms. A: in BOTH families (ip, ip6) the named counters portscan_syn_eligible and portscan_syn_logged are declared, eligible sits right before the limiter and logged right after it (before the log statement). B: with only those counter declarations and counter statements removed, the rendering is byte-identical to the pre-change (origin/main) rendering pinned below — same rules, same order, same limits, prefixes and verdicts — and the difference is not empty. Non-vacuity: set PSC_SUBJECT_ROOT to an origin/main tree: A and B must FAIL there. Renders text only; no nft call, no traffic, no firewall change."
# meta:input="cli/lib/nftban/lib/nft_fragment.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,sed,diff"
# meta:inventory.files="cli/lib/nftban/lib/nft_fragment.sh"
# meta:inventory.binaries="bash,mktemp,grep,sed,diff"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_FRAGMENT_DIR,PSC_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_syn_log_counter_v1239_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan"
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
REPO="${PSC_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/lib/nft_fragment.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
echo "subject: $REPO"

FAILS=0
pass() { echo "  PASS  $1"; }
fail() { echo "  FAIL  $1"; FAILS=$((FAILS + 1)); }

TMPD="$(mktemp -d)" || { echo "NOT_EXECUTED: mktemp failed" >&2; exit 2; }
trap 'rm -rf "$TMPD"' EXIT

# Render with the shipped defaults (no PORTSCAN_* override from the caller's environment).
path=$(env -u PORTSCAN_NFT_TABLE_IPV4 -u PORTSCAN_NFT_TABLE_IPV6 -u PORTSCAN_NFT_CHAIN \
           -u PORTSCAN_CLASSIC_LOG_PREFIX -u PORTSCAN_CLASSIC_LOG_RATE -u PORTSCAN_CLASSIC_LOG_BURST \
           NFTBAN_LIB_DIR="$LIB" NFTBAN_FRAGMENT_DIR="$TMPD/rules.d" \
           bash "$LIB/lib/nft_fragment.sh" render-portscan 2>"$TMPD/err") || true
if [[ -z "$path" || ! -f "$path" ]]; then
    echo "NOT_EXECUTED: render-portscan produced no fragment: $(cat "$TMPD/err")" >&2
    exit 2
fi
# The timestamp line is the only run-dependent line.
grep -v '^# Generated: ' "$path" > "$TMPD/branch.nft"

# Pre-change rendering (origin/main 7aab896a, shipped defaults), timestamp line removed.
cat > "$TMPD/baseline.nft" <<'BASE'
#!/usr/sbin/nft -f
# NFTBan Portscan Classic Detection
# Managed by nftband - DO NOT EDIT MANUALLY

# --- IPv4 ---
add chain ip nftban portscan_detection
flush chain ip nftban portscan_detection

add rule ip nftban portscan_detection tcp flags syn / syn,ack,fin,rst ct state new limit rate 10/second burst 50 packets log prefix "NFTBAN_PORTSCAN:SYN " level info

add rule ip nftban portscan_detection udp dport != { 53, 123, 443 } ct state new limit rate 10/second burst 50 packets log prefix "NFTBAN_PORTSCAN:UDP " level info

# --- IPv6 ---
add chain ip6 nftban portscan_detection
flush chain ip6 nftban portscan_detection

add rule ip6 nftban portscan_detection tcp flags syn / syn,ack,fin,rst ct state new limit rate 10/second burst 50 packets log prefix "NFTBAN_PORTSCAN:SYN " level info

add rule ip6 nftban portscan_detection udp dport != { 53, 123, 443 } ct state new limit rate 10/second burst 50 packets log prefix "NFTBAN_PORTSCAN:UDP " level info
BASE

# --- Arm A: both counters declared in both families, eligible before the limiter, logged after it
a_ok=1
for fam in ip ip6; do
    for name in portscan_syn_eligible portscan_syn_logged; do
        if ! grep -qxF "add counter $fam nftban $name" "$TMPD/branch.nft"; then
            echo "        missing: add counter $fam nftban $name"; a_ok=0
        fi
    done
    syn_rule=$(grep -F "add rule $fam nftban portscan_detection tcp flags syn / syn,ack,fin,rst " "$TMPD/branch.nft" || true)
    if [[ $(grep -c . <<<"$syn_rule") -ne 1 ]]; then
        echo "        $fam: expected exactly one SYN log rule"; a_ok=0; continue
    fi
    [[ "$syn_rule" == *" ct state new counter name portscan_syn_eligible limit rate "* ]] \
        || { echo "        $fam: portscan_syn_eligible is not right before the limiter"; a_ok=0; }
    [[ "$syn_rule" == *" packets counter name portscan_syn_logged log prefix "* ]] \
        || { echo "        $fam: portscan_syn_logged is not right after the limiter"; a_ok=0; }
done
(( a_ok )) && pass "A counters exist with the expected names (ip + ip6), eligible before / logged after the limiter" \
           || fail "A counters exist with the expected names (ip + ip6), eligible before / logged after the limiter"

# --- Arm B: counters removed -> byte-identical to the pre-change rendering; the change is not empty
sed -E -e '/^add counter (ip|ip6) nftban portscan_syn_(eligible|logged)$/d' \
       -e 's/ counter name portscan_syn_(eligible|logged)//g' "$TMPD/branch.nft" > "$TMPD/stripped.nft"
if ! diff -u "$TMPD/baseline.nft" "$TMPD/stripped.nft" > "$TMPD/b.diff"; then
    sed 's/^/        /' "$TMPD/b.diff"
    fail "B rules, order, limits and verdicts identical to the pre-change rendering apart from the counters"
elif cmp -s "$TMPD/baseline.nft" "$TMPD/branch.nft"; then
    echo "        no counter statement in the rendering (nothing was instrumented)"
    fail "B rules, order, limits and verdicts identical to the pre-change rendering apart from the counters"
else
    pass "B rules, order, limits and verdicts identical to the pre-change rendering apart from the counters"
fi

echo "=== portscan_syn_log_counter_v1239: FAILS=$FAILS ==="
(( FAILS == 0 ))
