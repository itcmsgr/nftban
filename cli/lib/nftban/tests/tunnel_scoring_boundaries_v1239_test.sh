#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239 - Tunnel suspicion scoring: weights, thresholds, config readers
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="tunnel_scoring_boundaries_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="TEST-TUNNEL-SUSPICION-COVERAGE-GAP item 2 (v1.239). Drives the REAL nftban_tunnel_compute_signals, nftban_tunnel_score_ip and nftban_tunnel_score_level (core/nftban_tunnel.sh) with the shipped defaults (entropy 25, TXT 20, depth 20, volume 20, NXDOMAIN 15; thresholds 3.5 / 0.15 / 4 / 100 / 0.20; levels 30/60/80). C1-C6 signal extraction from records: TXT and NXDOMAIN ratios, max depth (trailing dot ignored), query count, Shannon entropy of the subdomain labels (0 bits for 'aaaa', 1 for 'ab', 2 for 'abcd'), empty file -> 0:0:0:0:0; C7 (v1.239 RBL guard, FAILS on the coverage branch cbf8e10e) a LEADING reversed address (32 nibble labels / 4 decimal labels: DNSBL, in-addr.arpa) adds no depth and no entropy, C7d control: behind a payload label it is not collapsed. W1-W7 each weight in isolation: one signal at (or above) 2x its threshold and the rest 0 gives exactly that weight, at 1x its threshold half of it (truncated); clamp at 100. B1-B3 composite scores at 29/30, 59/60, 79/80 map to NONE/LOW, LOW/MEDIUM, MEDIUM/HIGH; L1 the level boundaries directly, non-numeric score -> NONE. K1-K13 every scoring/level config key is read: setting it changes the result of the same input (a key without a reader FAILS its arm); K14 the keys set in conf.d/tunnel/main.conf reach the engine through nftban_tunnel_load_config. Values chosen with x.25-x.75 margins so %d truncation never depends on float noise. Each arm compares an exact value, so a changed weight, a moved boundary or an ignored key fails. Set TUN_SCORE_SUBJECT_ROOT to another tree to run the same arms against it."
# meta:inventory.files="tunnel_scoring_boundaries_v1239_test.sh,cli/lib/nftban/core/nftban_tunnel.sh,cli/lib/nftban/core/nftban_tunnel_parsers.sh"
# meta:inventory.binaries="bash,gawk,awk,mktemp"
# meta:inventory.env_vars="TUN_SCORE_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="tunnel_scoring_boundaries_v1239_test"
# meta:ta.owner="tunnel"
# meta:ta.module="tunnel-dns-parsers"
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
ROOT="${TUN_SCORE_SUBJECT_ROOT:-$REPO}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.239: tunnel suspicion scoring — weights, boundaries, config readers ==="
command -v gawk >/dev/null 2>&1 || { echo "  NOT_EXECUTED: gawk not installed"; echo "RESULT: NOT_EXECUTED"; exit 3; }
[[ -f "$LIB/core/nftban_tunnel.sh" ]] || { echo "  NOT_EXECUTED: subject missing under $ROOT"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT

# eng [VAR=value ...] -- <function> <args...> : the real engine, clean environment, no config file
eng() {
    local -a envs=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do envs+=("$1"); shift; done
    shift
    env -i PATH="/usr/bin:/bin" LC_ALL=C NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/noconf" "${envs[@]}" \
        bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_tunnel.sh"; "$@"' _ "$@"
}
score() { eng "${@:2}" -- nftban_tunnel_score_ip "$1"; }
level() { eng "${@:2}" -- nftban_tunnel_score_level "$1"; }
eq() { local name="$1" got="$2" want="$3"; if [[ "$got" == "$want" ]]; then ok "$name (= $want)"; else no "$name" "got=[$got] want=[$want]"; fi; }

# ---- C: signal extraction (records: SOURCE_IP|QNAME|QTYPE|RCODE)
{ echo "192.0.2.1|ab.x.example.com.|TXT|NXDOMAIN"
  echo "192.0.2.1|ab.example.com|A|NOERROR"
  echo "192.0.2.1|a.b.c.d.e.example.com|A|NOERROR"
  echo "192.0.2.1|example.com|txt|nxdomain"; } > "$SB/rec1"
eq "C1 signals: TXT 2/4 (case-insensitive), NXDOMAIN 2/4, max depth 5, count 4" \
   "$(eng -- nftban_tunnel_compute_signals "$SB/rec1" | cut -d: -f2-5)" "0.5000:5:4:0.5000"
printf '192.0.2.2|aaaa.example.com|A|NOERROR\n' > "$SB/e0"
printf '192.0.2.2|ab.example.com|A|NOERROR\n' > "$SB/e1"
printf '192.0.2.2|ab.cd.example.com|A|NOERROR\n' > "$SB/e2"
eq "C2 entropy 'aaaa' = 0 bits/char" "$(eng -- nftban_tunnel_compute_signals "$SB/e0" | cut -d: -f1)" "0.00"
eq "C3 entropy 'ab' = 1 bit/char" "$(eng -- nftban_tunnel_compute_signals "$SB/e1" | cut -d: -f1)" "1.00"
eq "C4 entropy of all subdomain labels joined ('abcd') = 2 bits/char, domain.tld excluded" \
   "$(eng -- nftban_tunnel_compute_signals "$SB/e2" | cut -d: -f1)" "2.00"
# C7 (v1.239 RBL guard): a LEADING reversed address (4 decimal labels / 32 nibble labels) adds no
# depth and no entropy; the zone labels after it still count
v6n="1.2.3.4.5.6.7.8.9.0.a.b.c.d.e.f.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2"
printf '192.0.2.3|%s.zen.rbl.example.org|A|NXDOMAIN\n' "$v6n" > "$SB/r6"
printf '192.0.2.3|33.2.0.192.bl.example.net|TXT|NXDOMAIN\n' > "$SB/r4"
printf '192.0.2.3|33.2.0.192.in-addr.arpa|PTR|NOERROR\n' > "$SB/rp"
printf '192.0.2.3|x.%s.zen.rbl.example.org|A|NXDOMAIN\n' "$v6n" > "$SB/rx"
eq "C7a IPv6 nibble DNSBL name (starts with 4 digit nibbles): depth 2 (zen.rbl), entropy log2(6) of 'zenrbl'" \
   "$(eng -- nftban_tunnel_compute_signals "$SB/r6" | cut -d: -f1,3)" "2.58:2"
eq "C7b IPv4 DNSBL name: depth 1 (bl), entropy of 'bl' = 1" "$(eng -- nftban_tunnel_compute_signals "$SB/r4" | cut -d: -f1,3)" "1.00:1"
eq "C7c in-addr.arpa PTR name: depth 0, no entropy sample" "$(eng -- nftban_tunnel_compute_signals "$SB/rp" | cut -d: -f1,3)" "0.00:0"
eq "C7d control: the same IPv6 name behind a leading payload label is NOT collapsed (depth 35)" \
   "$(eng -- nftban_tunnel_compute_signals "$SB/rx" | cut -d: -f3)" "35"
printf '192.0.2.2|q.example.com.|A|NOERROR\n' > "$SB/dot"
eq "C5 trailing dot does not add a label (depth 1)" "$(eng -- nftban_tunnel_compute_signals "$SB/dot" | cut -d: -f3)" "1"
: > "$SB/empty"
eq "C6 empty records file -> 0:0:0:0:0" "$(eng -- nftban_tunnel_compute_signals "$SB/empty")" "0:0:0:0:0"

# ---- W: each weight in isolation (signal string AVG_ENTROPY:TXT_RATIO:MAX_DEPTH:QUERY_COUNT:NXDOMAIN_RATIO)
eq "W0 all signals 0 -> score 0" "$(score 0:0:0:0:0)" "0"
eq "W1 entropy alone at 2x threshold (7.0) -> 25" "$(score 7.0:0:0:0:0)" "25"
eq "W1b entropy alone at threshold (3.5) -> 12 (12.5 truncated)" "$(score 3.5:0:0:0:0)" "12"
eq "W2 TXT ratio alone above 2x threshold (0.31, clamped) -> 20" "$(score 0:0.31:0:0:0)" "20"
eq "W2b TXT ratio alone at threshold (0.15) -> 10" "$(score 0:0.15:0:0:0)" "10"
eq "W3 depth alone at 2x threshold (8) -> 20" "$(score 0:0:8:0:0)" "20"
eq "W3b depth alone at threshold (4) -> 10" "$(score 0:0:4:0:0)" "10"
eq "W4 volume alone at 2x threshold (200) -> 20" "$(score 0:0:0:200:0)" "20"
eq "W4b volume alone at threshold (100) -> 10" "$(score 0:0:0:100:0)" "10"
eq "W5 NXDOMAIN ratio alone at 2x threshold (0.40) -> 15" "$(score 0:0:0:0:0.40)" "15"
eq "W5b NXDOMAIN ratio alone at threshold (0.20) -> 7 (7.5 truncated)" "$(score 0:0:0:0:0.20)" "7"
eq "W6 each signal clamps at 100 (10x thresholds -> 100, not more)" "$(score 35:1.5:40:1000:1.0)" "100"
eq "W7 all five at 2x threshold -> 100 (weights sum to 100)" "$(score 7.0:0.31:8:200:0.40)" "100"

# ---- B: composite boundaries (TXT+depth+volume maxed = 60, entropy sets the rest)
#  entropy e -> 25 * (e/3.5*50)/100 (0.07 bits = 0.25 points); x.25-x.75 margins keep %d truncation away from float noise
b() { local s; s=$(score "$1"); echo "$s $(level "$s")"; }
eq "B1 composite 29.5 -> 29 NONE" "$(b 2.66:0.31:0:0:0)" "29 NONE"
eq "B1 composite 30.25 -> 30 LOW" "$(b 2.87:0.31:0:0:0)" "30 LOW"
eq "B2 composite 59.5 -> 59 LOW" "$(b 0:0.31:9:195:0)" "59 LOW"
eq "B2 composite 60.36 -> 60 MEDIUM" "$(b 0.1:0.31:9:201:0)" "60 MEDIUM"
eq "B3 composite 79.75 -> 79 MEDIUM" "$(b 1.33:0.31:9:201:0.41)" "79 MEDIUM"
eq "B3 composite 80.25 -> 80 HIGH" "$(b 1.47:0.31:9:201:0.41)" "80 HIGH"

# ---- L: level boundaries directly
for p in "0 NONE" "29 NONE" "30 LOW" "59 LOW" "60 MEDIUM" "79 MEDIUM" "80 HIGH" "100 HIGH" "x NONE" " NONE"; do
    s="${p% *}"; want="${p##* }"
    eq "L1 level($s)" "$(level "$s")" "$want"
done

# ---- K: every scoring/level key has a reader (same input, key set -> different exact result)
base="3.5:0.15:4:100:0.20"   # every signal exactly at its default threshold -> 50
eq "K0 baseline: every signal at its threshold -> 50" "$(score "$base")" "50"
eq "K1 NFTBAN_TUNNEL_ENTROPY_THRESHOLD=7 halves the entropy part -> 43"        "$(score "$base" NFTBAN_TUNNEL_ENTROPY_THRESHOLD=7)" "43"
eq "K2 NFTBAN_TUNNEL_TXT_RATIO_THRESHOLD=0.075 doubles the TXT part -> 60"     "$(score "$base" NFTBAN_TUNNEL_TXT_RATIO_THRESHOLD=0.075)" "60"
eq "K3 NFTBAN_TUNNEL_SUBDOMAIN_DEPTH_THRESHOLD=2 doubles the depth part -> 60" "$(score "$base" NFTBAN_TUNNEL_SUBDOMAIN_DEPTH_THRESHOLD=2)" "60"
eq "K4 NFTBAN_TUNNEL_QUERY_VOLUME_THRESHOLD=50 doubles the volume part -> 60"  "$(score "$base" NFTBAN_TUNNEL_QUERY_VOLUME_THRESHOLD=50)" "60"
eq "K5 NFTBAN_TUNNEL_NXDOMAIN_RATIO_THRESHOLD=0.10 doubles the NX part -> 57"  "$(score "$base" NFTBAN_TUNNEL_NXDOMAIN_RATIO_THRESHOLD=0.10)" "57"
eq "K6 NFTBAN_TUNNEL_WEIGHT_ENTROPY=0 (only entropy at 2x) -> 0"           "$(score 7.0:0:0:0:0 NFTBAN_TUNNEL_WEIGHT_ENTROPY=0)" "0"
eq "K7 NFTBAN_TUNNEL_WEIGHT_TXT_FREQ=80 (only TXT above 2x) -> 50"          "$(score 0:0.31:0:0:0 NFTBAN_TUNNEL_WEIGHT_TXT_FREQ=80)" "50"
eq "K8 NFTBAN_TUNNEL_WEIGHT_SUBDOMAIN_DEPTH=80 (only depth at 2x) -> 50"   "$(score 0:0:8:0:0 NFTBAN_TUNNEL_WEIGHT_SUBDOMAIN_DEPTH=80)" "50"
eq "K9 NFTBAN_TUNNEL_WEIGHT_QUERY_VOLUME=80 (only volume at 2x) -> 50"     "$(score 0:0:0:200:0 NFTBAN_TUNNEL_WEIGHT_QUERY_VOLUME=80)" "50"
eq "K10 NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=95 (only NX at 2x) -> 95/180 = 52" "$(score 0:0:0:0:0.40 NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=95)" "52"
eq "K11 NFTBAN_TUNNEL_THRESHOLD_LOW=40: 35 -> NONE"     "$(level 35 NFTBAN_TUNNEL_THRESHOLD_LOW=40)" "NONE"
eq "K12 NFTBAN_TUNNEL_THRESHOLD_MEDIUM=70: 65 -> LOW"   "$(level 65 NFTBAN_TUNNEL_THRESHOLD_MEDIUM=70)" "LOW"
eq "K13 NFTBAN_TUNNEL_THRESHOLD_HIGH=90: 85 -> MEDIUM"  "$(level 85 NFTBAN_TUNNEL_THRESHOLD_HIGH=90)" "MEDIUM"
# the same keys from the shipped config file path (nftban_tunnel_load_config reads conf.d/tunnel/main.conf)
mkdir -p "$SB/conf/conf.d/tunnel"
printf 'NFTBAN_TUNNEL_THRESHOLD_HIGH="90"\nNFTBAN_TUNNEL_WEIGHT_TXT_FREQ="80"\n' > "$SB/conf/conf.d/tunnel/main.conf"
got=$(env -i PATH="/usr/bin:/bin" LC_ALL=C NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/conf" bash -c '
    source "$NFTBAN_LIB_DIR/core/nftban_tunnel.sh"; nftban_tunnel_load_config || true
    echo "$(nftban_tunnel_score_ip 0:0.31:0:0:0) $(nftban_tunnel_score_level 85)"' 2>/dev/null) || got="engine failed rc=$?"
eq "K14 keys loaded from conf.d/tunnel/main.conf reach the engine (TXT weight 80, HIGH 90)" "$got" "50 MEDIUM"

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
