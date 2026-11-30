#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239 - Tunnel suspicion: false-positive corpus and detection corpus
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="tunnel_corpus_fp_detection_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="TEST-TUNNEL-SUSPICION-COVERAGE-GAP items 3+4 (v1.239). Shipped default weights/thresholds, the REAL engine (core/nftban_tunnel.sh). RECORD LEVEL (normalized SOURCE_IP|QNAME|QTYPE|RCODE records carrying the RCODE a resolver answers): FP1-FP5 every category of fixtures/tunnel/fp_corpus.txt (DKIM selectors, _acme-challenge TXT, ELB/CloudFront/Azure-style CDN hashes, DNSSEC/TLSA and long hashed labels, IPv4/IPv6 mail RBL lookups mostly NXDOMAIN) scored as ONE busy client at 200 queries per window (2x the volume threshold) stays BELOW High (score < 80). DT1-DT2 detection corpus generated deterministically (Park-Miller LCG, fixed seeds): base32 and hex labels, 4 payload labels + 1 (depth 5), TXT burst, NXDOMAIN answers, 200 queries per client reaches High; DT3 ablations (same corpus as A queries / as NOERROR / at 40 queries) each drop below High, proving each arm can fail; DT4 the FP checker applied to the detection corpus reports High (the 'below High' assertion can fail). SCAN LEVEL (the REAL nftban_tunnel_scan over an Unbound log with fresh [epoch] lines; mktemp is stubbed into the sandbox so nothing is written outside it): S1 FP corpus, default config: every category client is scored and saved, none HIGH, summary HIGH=0, no alert; S2 the pipeline marks a base32 TXT-burst client HIGH (state file, HIGH log line, one alert) while the FP clients stay below High — run with NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=0 because the shipped parsers never report NXDOMAIN (reported defect: with defaults this client stays MEDIUM through the parser path); S3 NFTBAN_TUNNEL_EXCLUDE_IPS and NFTBAN_TUNNEL_EXCLUDE_DOMAINS remove the HIGH client; S4 control: NFTBAN_TUNNEL_ENABLED=NO writes no state. Set TUN_CORPUS_SUBJECT_ROOT to another tree to run the same arms against it."
# meta:inventory.files="tunnel_corpus_fp_detection_v1239_test.sh,fixtures/tunnel/fp_corpus.txt,cli/lib/nftban/core/nftban_tunnel.sh,cli/lib/nftban/core/nftban_tunnel_parsers.sh"
# meta:inventory.binaries="bash,gawk,awk,mktemp,date,grep,sort"
# meta:inventory.env_vars="TUN_CORPUS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="tunnel_corpus_fp_detection_v1239_test"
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
ROOT="${TUN_CORPUS_SUBJECT_ROOT:-$REPO}"
LIB="$ROOT/cli/lib/nftban"
CORPUS="$TEST_DIR/fixtures/tunnel/fp_corpus.txt"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.239: tunnel suspicion — false-positive corpus and detection corpus ==="
command -v gawk >/dev/null 2>&1 || { echo "  NOT_EXECUTED: gawk not installed"; echo "RESULT: NOT_EXECUTED"; exit 3; }
[[ -f "$LIB/core/nftban_tunnel.sh" && -f "$CORPUS" ]] || { echo "  NOT_EXECUTED: subject or corpus missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
VOL=200   # queries per client per window: 2x the default volume threshold (100)

# category -> client (documentation range 192.0.2.0/24)
declare -A CLIENT=([dkim]=192.0.2.101 [acme]=192.0.2.102 [cdn]=192.0.2.103 [dnssec]=192.0.2.104 [rbl]=192.0.2.105)
CATS=(dkim acme cdn dnssec rbl)

# fp_records <category> <ip> <n> : the category's corpus lines repeated cyclically to n records
fp_records() {
    awk -F'|' -v c="$1" -v ip="$2" -v n="$3" '
        /^#/ || NF != 4 { next }
        $1 == c { q[k++] = $2 "|" $3 "|" $4 }
        END { if (k == 0) exit 1; for (i = 0; i < n; i++) print ip "|" q[i % k] }' "$CORPUS"
}
# tunnel_records <ip> <alphabet> <n> <qtype> <rcode> <seed> : 4 payload labels of 50 chars + t.example.com
tunnel_records() {
    awk -v ip="$1" -v a="$2" -v n="$3" -v qt="$4" -v rc="$5" -v seed="$6" '
        function rnd() { seed = (seed * 16807) % 2147483647; return seed }
        BEGIN { L = length(a)
            for (i = 0; i < n; i++) { q = ""
                for (l = 0; l < 4; l++) { s = ""; for (c = 0; c < 50; c++) s = s substr(a, rnd() % L + 1, 1); q = q s "." }
                print ip "|" q "t.example.com|" qt "|" rc } }'
}
B32="abcdefghijklmnopqrstuvwxyz234567"
HEX="0123456789abcdef"

# score_file <records> -> "SIGNALS SCORE LEVEL" through the real engine, defaults only
score_file() {
    env -i PATH="/usr/bin:/bin" LC_ALL=C NFTBAN_LIB_DIR="$LIB" "${@:2}" bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_tunnel.sh"
        s=$(nftban_tunnel_compute_signals "$1"); n=$(nftban_tunnel_score_ip "$s")
        echo "$s $n $(nftban_tunnel_score_level "$n")"' _ "$1"
}
# below_high <records> : prints "SIGNALS SCORE LEVEL"; succeeds only when the level is not HIGH and score < 80
below_high() {
    local r sc
    r=$(score_file "$1"); echo "$r"
    sc="${r% *}"; sc="${sc##* }"
    [[ "${r##* }" != "HIGH" && "$sc" =~ ^[0-9]+$ && "$sc" -lt 80 ]]
}

# ---------------------------------------------------------------- record level: FP corpus
i=0
for c in "${CATS[@]}"; do
    i=$((i+1))
    fp_records "$c" "${CLIENT[$c]}" "$VOL" > "$SB/fp_$c" || { no "FP$i $c" "category missing from fp_corpus.txt"; continue; }
    if r=$(below_high "$SB/fp_$c"); then ok "FP$i $c x$VOL stays below High (signals score level: $r)"
    else no "FP$i $c x$VOL reaches High" "$r"; fi
done

# ---------------------------------------------------------------- record level: detection corpus
tunnel_records 192.0.2.201 "$B32" "$VOL" TXT NXDOMAIN 12345 > "$SB/dt_b32"
tunnel_records 192.0.2.202 "$HEX" "$VOL" TXT NXDOMAIN 67890 > "$SB/dt_hex"
r=$(score_file "$SB/dt_b32"); [[ "${r##* }" == HIGH ]] && ok "DT1 base32 depth-5 TXT burst, NXDOMAIN, x$VOL -> High ($r)" || no "DT1 base32 tunnel" "$r"
r=$(score_file "$SB/dt_hex"); [[ "${r##* }" == HIGH ]] && ok "DT2 hex depth-5 TXT burst, NXDOMAIN, x$VOL -> High ($r)" || no "DT2 hex tunnel" "$r"
tunnel_records 192.0.2.203 "$B32" "$VOL" A NXDOMAIN 12345 > "$SB/ab_a"
tunnel_records 192.0.2.204 "$B32" "$VOL" TXT NOERROR 12345 > "$SB/ab_ok"
tunnel_records 192.0.2.205 "$B32" 40 TXT NXDOMAIN 12345 > "$SB/ab_low"
for ab in "a:as A queries (no TXT)" "ok:answered NOERROR (no NXDOMAIN)" "low:at 40 queries (low volume)"; do
    f="${ab%%:*}"; d="${ab#*:}"
    if r=$(below_high "$SB/ab_$f"); then ok "DT3 ablation: base32 corpus $d drops below High ($r)"
    else no "DT3 ablation $d still High" "$r"; fi
done
if below_high "$SB/dt_b32" >/dev/null; then no "DT4 control: FP checker did not flag the detection corpus"
else ok "DT4 control: the 'below High' check fails on the detection corpus"; fi

# ---------------------------------------------------------------- scan level (real nftban_tunnel_scan)
now=$(date +%s)
# unbound_log <records...> : records -> Unbound log-queries lines stamped inside the scan window
unbound_log() { awk -F'|' -v t="$((now - 30))" '{ print "[" t "] unbound[4242:0] info: " $1 " " $2 ". " $3 " IN" }' "$@"; }
# scan <dir> <VAR=value...> : runs the scan in <dir>; prints the scan rc
scan() {
    local d="$1"; shift
    mkdir -p "$d/state" "$d/tmp"
    env -i PATH="/usr/bin:/bin" LC_ALL=C D="$d" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$d/noconf" \
        NFTBAN_TUNNEL_ENABLED=YES NFTBAN_TUNNEL_DNS_SOURCE=unbound NFTBAN_TUNNEL_UNBOUND_LOG="$d/unbound.log" \
        NFTBAN_TUNNEL_STATE_DIR="$d/state" NFTBAN_TUNNEL_LOG="$d/tunnel.log" "$@" bash -c '
            mktemp() { command mktemp -d "$D/tmp/scan.XXXXXX"; }
            nftban_mail_alert() { echo "$1" >> "$D/alerts"; }
            source "$NFTBAN_LIB_DIR/core/nftban_tunnel.sh"
            rc=0; nftban_tunnel_scan --quiet || rc=$?; echo "$rc"' 2>"$d/stderr"
}
lvl_of() { local f="$1/state/$2.state"; [[ -f "$f" ]] && cut -d'|' -f3 "$f" || echo ABSENT; }

S1="$SB/s1"; mkdir -p "$S1"
for c in "${CATS[@]}"; do cat "$SB/fp_$c"; done > "$S1/records"
unbound_log "$S1/records" > "$S1/unbound.log"
rc=$(scan "$S1")
bad=""; for c in "${CATS[@]}"; do l=$(lvl_of "$S1" "${CLIENT[$c]}"); [[ "$l" == ABSENT || "$l" == HIGH ]] && bad+=" $c=$l"; done
if [[ "$rc" == 0 && -z "$bad" ]] && grep -q 'HIGH=0 ' "$S1/tunnel.log" && [[ ! -s "$S1/alerts" ]]; then
    ok "S1 scan over the FP corpus (default config): $((${#CATS[@]} * VOL)) queries, every client saved, none HIGH, no alert"
else
    no "S1 FP scan" "rc=$rc bad=[$bad] log=[$(tr '\n' ' ' < "$S1/tunnel.log" 2>/dev/null)]"
fi

S2="$SB/s2"; mkdir -p "$S2"
cat "$S1/records" "$SB/dt_b32" > "$S2/records"
unbound_log "$S2/records" > "$S2/unbound.log"
rc=$(scan "$S2" NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=0)
bad=""; for c in "${CATS[@]}"; do l=$(lvl_of "$S2" "${CLIENT[$c]}"); [[ "$l" == HIGH || "$l" == ABSENT ]] && bad+=" $c=$l"; done
na=$(grep -c . "$S2/alerts" 2>/dev/null || true)
if [[ "$rc" == 0 && "$(lvl_of "$S2" 192.0.2.201)" == HIGH && -z "$bad" && "$na" == 1 ]] \
   && grep -q '|HIGH|ip=192.0.2.201 ' "$S2/tunnel.log" && grep -q 'HIGH=1 ' "$S2/tunnel.log"; then
    ok "S2 scan pipeline: base32 TXT-burst client -> HIGH state + HIGH log line + 1 alert; FP clients not HIGH (NX weight 0, see header)"
else
    no "S2 scan HIGH pipeline" "rc=$rc tunnel=$(lvl_of "$S2" 192.0.2.201) bad=[$bad] alerts=$na"
fi
if [[ -z "$(ls -A "$S2/tmp" 2>/dev/null)" ]]; then ok "S2b scan removed its work dir (RETURN trap)"; else no "S2b scan work dir left" "$(ls "$S2/tmp")"; fi

S3="$SB/s3"; mkdir -p "$S3"; cp "$S2/unbound.log" "$S3/"
rc=$(scan "$S3" NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=0 NFTBAN_TUNNEL_EXCLUDE_IPS="198.51.100.9, 192.0.2.201")
l=$(lvl_of "$S3" 192.0.2.201)
[[ "$rc" == 0 && "$l" == ABSENT && ! -s "$S3/alerts" ]] && ok "S3a NFTBAN_TUNNEL_EXCLUDE_IPS: excluded client not scored, no alert" || no "S3a exclude IP" "rc=$rc level=$l"
S3b="$SB/s3b"; mkdir -p "$S3b"; cp "$S2/unbound.log" "$S3b/"
rc=$(scan "$S3b" NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=0 NFTBAN_TUNNEL_EXCLUDE_DOMAINS="*.t.example.com.")
l=$(lvl_of "$S3b" 192.0.2.201)
[[ "$rc" == 0 && "$l" == ABSENT && ! -s "$S3b/alerts" ]] && ok "S3b NFTBAN_TUNNEL_EXCLUDE_DOMAINS: matching queries filtered, client not scored, no alert" || no "S3b exclude domain" "rc=$rc level=$l"

S4="$SB/s4"; mkdir -p "$S4"; cp "$S2/unbound.log" "$S4/"
rc=$(scan "$S4" NFTBAN_TUNNEL_ENABLED=NO)
n=$(find "$S4/state" -name '*.state' | grep -c . || true)
[[ "$rc" == 0 && "$n" == 0 ]] && ok "S4 control: NFTBAN_TUNNEL_ENABLED=NO -> no state written" || no "S4 disabled control" "rc=$rc states=$n"

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
