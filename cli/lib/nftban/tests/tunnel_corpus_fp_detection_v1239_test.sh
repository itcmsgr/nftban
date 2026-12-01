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
# meta:description="TEST-TUNNEL-SUSPICION-COVERAGE-GAP items 3+4 (v1.239). Shipped default weights/thresholds, the REAL engine (core/nftban_tunnel.sh). RECORD LEVEL (normalized SOURCE_IP|QNAME|QTYPE|RCODE records carrying the RCODE a resolver answers): FP1-FP5 every category of fixtures/tunnel/fp_corpus.txt (DKIM selectors, _acme-challenge TXT, ELB/CloudFront/Azure-style CDN hashes, DNSSEC/TLSA and long hashed labels, IPv4/IPv6 mail RBL lookups mostly NXDOMAIN) scored as ONE busy client at 200 queries per window (2x the volume threshold) stays BELOW High (score < 80). DT1-DT2 detection corpus generated deterministically (Park-Miller LCG, fixed seeds): base32 and hex labels, 4 payload labels + 1 (depth 5), TXT burst, NXDOMAIN answers, 200 queries per client reaches High; DT3 ablations (same corpus as A queries / as NOERROR / at 40 queries) each drop below High, proving each arm can fail; DT4 the FP checker applied to the detection corpus reports High (the 'below High' assertion can fail). SCAN LEVEL (the REAL nftban_tunnel_scan over an Unbound log with fresh [epoch] lines; mktemp is stubbed into the sandbox so nothing is written outside it): S1 FP corpus, default config: every category client is scored and saved, none HIGH, summary HIGH=0, no alert; S2 the pipeline marks a base32 TXT-burst client HIGH (state file, HIGH log line, one alert) while the FP clients stay below High — run with NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO=0 (written when the parsers never reported NXDOMAIN; kept unchanged — SN1/SN2 below run the same pipeline with the shipped defaults); S3 NFTBAN_TUNNEL_EXCLUDE_IPS and NFTBAN_TUNNEL_EXCLUDE_DOMAINS remove the HIGH client; S4 control: NFTBAN_TUNNEL_ENABLED=NO writes no state. v1.239 detector fixes (each FAILS on the coverage branch cbf8e10e unless named a control): FP6/FP7 generated IPv6 / IPv4 DNSBL lookups (documentation addresses, every 3rd a TXT reason lookup, 9/10 NXDOMAIN, x200) stay below High — the reversed-address guard in nftban_tunnel_compute_signals (a LEADING reversed IPv4/IPv6 address adds no depth or entropy); FP8 control: the same names behind one payload label still reach High. SN1 dnsmasq log (query + answer lines) and SN2 Unbound log-queries + log-replies, SHIPPED defaults, no weight override: base32 and hex TXT tunnels reach HIGH with NXDOMAIN taken from the answer lines while every FP/RBL client stays below High; SN3 a BIND log: scan output and tunnel log say 'NXDOMAIN signal unavailable for bind logs'. SM1 missing / SM2 unreadable (non-root) DNS log: rc 1, 'ERROR: DNS log unavailable: PATH (not found|not readable)' on stderr also with --quiet and an ERROR line in the tunnel log, no '0 queries'; SM3 control: an empty readable log is a true '0 queries', rc 0. Set TUN_CORPUS_SUBJECT_ROOT to another tree to run the same arms against it."
# meta:inventory.files="tunnel_corpus_fp_detection_v1239_test.sh,fixtures/tunnel/fp_corpus.txt,cli/lib/nftban/core/nftban_tunnel.sh,cli/lib/nftban/core/nftban_tunnel_parsers.sh"
# meta:inventory.binaries="bash,gawk,awk,mktemp,date,grep,sort,cut,chmod,find"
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

# ---------------------------------------------------------------- v1.239 RBL guard (record level)
# rbl_records <ip> <v4|v6> <n> <seed> : mail-server DNSBL lookups of documentation addresses,
# every 3rd a TXT reason lookup, 9 in 10 NXDOMAIN (not listed), two list zones. With NXDOMAIN
# counted, the IPv6 form (32 nibble labels) scored High before the reversed-address guard.
rbl_records() {
    awk -v ip="$1" -v fam="$2" -v n="$3" -v seed="$4" '
        function rnd() { seed = (seed * 16807) % 2147483647; return seed }
        BEGIN { H = "0123456789abcdef"; split("192.0.2 198.51.100 203.0.113", v4p, " ")
            for (i = 0; i < n; i++) {
                if (fam == "v6") { a = ""; for (c = 0; c < 24; c++) a = a substr(H, rnd() % 16 + 1, 1) "."; a = a "8.b.d.0.1.0.0.2" }
                else { split(v4p[rnd() % 3 + 1], o, "."); a = (rnd() % 254 + 1) "." o[3] "." o[2] "." o[1] }
                z = (i % 2) ? "bl.example.net" : "zen.rbl.example.org"
                print ip "|" a "." z "|" ((i % 3 == 2) ? "TXT" : "A") "|" ((i % 10 == 0) ? "NOERROR" : "NXDOMAIN") } }'
}
rbl_records 192.0.2.106 v6 "$VOL" 4242 > "$SB/fp_rbl6txt"
rbl_records 192.0.2.107 v4 "$VOL" 4343 > "$SB/fp_rbl4txt"
if r=$(below_high "$SB/fp_rbl6txt"); then ok "FP6 IPv6 RBL lookups, 1/3 TXT, 9/10 NXDOMAIN x$VOL stay below High ($r)"
else no "FP6 IPv6 RBL + TXT reaches High" "$r"; fi
if r=$(below_high "$SB/fp_rbl4txt"); then ok "FP7 IPv4 RBL lookups, 1/3 TXT, 9/10 NXDOMAIN x$VOL stay below High ($r)"
else no "FP7 IPv4 RBL + TXT reaches High" "$r"; fi
# FP8 control: the guard collapses only a LEADING reversed address; nibble-shaped labels
# behind a payload label are still payload (depth/entropy counted)
awk -F'|' '{ print $1 "|x." $2 "|" $3 "|" $4 }' "$SB/fp_rbl6txt" > "$SB/fp_rbl6_shifted"
r=$(score_file "$SB/fp_rbl6_shifted")
[[ "${r##* }" == HIGH ]] && ok "FP8 control: the same names behind one extra leading label are not collapsed -> High ($r)" \
    || no "FP8 control: guard collapsed a non-leading address" "$r"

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
            rc=0
            if [[ -n "${LOUD:-}" ]]; then nftban_tunnel_scan > "$D/out" || rc=$?
            else nftban_tunnel_scan --quiet > "$D/out" || rc=$?; fi
            echo "$rc"' 2>"$d/stderr"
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

# ---------------------------------------------------------------- v1.239 scan level, SHIPPED defaults
# NXDOMAIN now reaches the score through the parsers: no weight override in these arms.
iso_now=$(date -u -d "@$((now - 30))" '+%Y-%m-%dT%H:%M:%S+00:00')
# dnsmasq_log <records...> : query line + its answer line (NXDOMAIN, or an address / <TXT>)
dnsmasq_log() { awk -F'|' -v t="$iso_now" '{
    print t " r1 dnsmasq[777]: query[" $3 "] " $2 " from " $1
    print t " r1 dnsmasq[777]: reply " $2 " is " (($4 == "NXDOMAIN") ? "NXDOMAIN" : (($3 == "TXT") ? "<TXT>" : "203.0.113.80")) }' "$@"; }
# unbound_log_replies <records...> : log-queries + log-replies lines
unbound_log_replies() { awk -F'|' -v t="$((now - 30))" '{
    print "[" t "] unbound[4242:0] info: " $1 " " $2 ". " $3 " IN"
    print "[" t "] unbound[4242:0] info: " $1 " " $2 ". " $3 " IN " $4 " 0.010000 0 80" }' "$@"; }
FPCL=("${CATS[@]}"); declare -A FPIP; for c in "${CATS[@]}"; do FPIP[$c]="${CLIENT[$c]}"; done
FPCL+=(rbl6txt rbl4txt); FPIP[rbl6txt]=192.0.2.106; FPIP[rbl4txt]=192.0.2.107
fp_not_high() { local d="$1" b="" c l; for c in "${FPCL[@]}"; do l=$(lvl_of "$d" "${FPIP[$c]}"); [[ "$l" == HIGH || "$l" == ABSENT ]] && b+=" $c=$l"; done; echo "$b"; }

SN1="$SB/sn1"; mkdir -p "$SN1"
cat "$S1/records" "$SB/fp_rbl6txt" "$SB/fp_rbl4txt" "$SB/dt_b32" "$SB/dt_hex" > "$SN1/records"
dnsmasq_log "$SN1/records" > "$SN1/dnsmasq.log"
rc=$(scan "$SN1" NFTBAN_TUNNEL_DNS_SOURCE=dnsmasq NFTBAN_TUNNEL_DNSMASQ_LOG="$SN1/dnsmasq.log")
bad=$(fp_not_high "$SN1")
if [[ "$rc" == 0 && "$(lvl_of "$SN1" 192.0.2.201)" == HIGH && "$(lvl_of "$SN1" 192.0.2.202)" == HIGH && -z "$bad" ]] \
   && grep -q 'HIGH=2 ' "$SN1/tunnel.log" && ! grep -q 'NXDOMAIN signal unavailable' "$SN1/tunnel.log"; then
    ok "SN1 dnsmasq log, defaults: base32 ($(cut -d'|' -f2 "$SN1/state/192.0.2.201.state")) and hex ($(cut -d'|' -f2 "$SN1/state/192.0.2.202.state")) tunnels HIGH with NXDOMAIN from the reply lines; FP + RBL v4/v6+TXT clients not HIGH (rbl6txt=$(cut -d'|' -f2-3 "$SN1/state/192.0.2.106.state" 2>/dev/null))"
else
    no "SN1 dnsmasq defaults" "rc=$rc b32=$(lvl_of "$SN1" 192.0.2.201) hex=$(lvl_of "$SN1" 192.0.2.202) bad=[$bad]"
fi
SN2="$SB/sn2"; mkdir -p "$SN2"
cat "$SB/fp_rbl6txt" "$SB/dt_b32" "$SB/dt_hex" > "$SN2/records"
unbound_log_replies "$SN2/records" > "$SN2/unbound.log"
rc=$(scan "$SN2")
if [[ "$rc" == 0 && "$(lvl_of "$SN2" 192.0.2.201)" == HIGH && "$(lvl_of "$SN2" 192.0.2.202)" == HIGH && "$(lvl_of "$SN2" 192.0.2.106)" != HIGH && "$(lvl_of "$SN2" 192.0.2.106)" != ABSENT ]]; then
    ok "SN2 Unbound log-queries + log-replies, defaults: base32 and hex tunnels HIGH, IPv6 RBL+TXT client $(lvl_of "$SN2" 192.0.2.106)"
else
    no "SN2 Unbound replies defaults" "rc=$rc b32=$(lvl_of "$SN2" 192.0.2.201) hex=$(lvl_of "$SN2" 192.0.2.202) rbl6=$(lvl_of "$SN2" 192.0.2.106)"
fi
# SN3: a BIND query log has no RCODE: the scan says the NXDOMAIN signal is unavailable
SN3="$SB/sn3"; mkdir -p "$SN3"
bts="$(TZ=UTC LC_ALL=C date -d "@$((now - 30))" '+%d-%b-%Y %H:%M:%S').000"
awk -F'|' -v t="$bts" '{ print t " queries: info: client @0x7f3a1c0010a0 " $1 "#53001 (" $2 "): query: " $2 " IN " $3 " +E(0) (198.51.100.53)" }' "$SB/dt_b32" > "$SN3/bind.log"
rc=$(scan "$SN3" TZ=UTC LOUD=1 NFTBAN_TUNNEL_DNS_SOURCE=bind NFTBAN_TUNNEL_BIND_LOG="$SN3/bind.log")
if [[ "$rc" == 0 ]] && grep -q 'NXDOMAIN signal unavailable for bind logs' "$SN3/out" \
   && grep -q '|WARN|NXDOMAIN signal unavailable for bind logs' "$SN3/tunnel.log" && [[ "$(lvl_of "$SN3" 192.0.2.201)" != ABSENT ]]; then
    ok "SN3 BIND log: scan output and tunnel log say 'NXDOMAIN signal unavailable for bind logs' (queries still scored)"
else
    no "SN3 BIND RCODE unavailable" "rc=$rc out=[$(tr '\n' ' ' < "$SN3/out")]"
fi
# SM: BUG-TUNNEL-MISSING-LOG-REPORTED-AS-ZERO-QUERIES
SM1="$SB/sm1"; mkdir -p "$SM1"
rc=$(scan "$SM1" NFTBAN_TUNNEL_UNBOUND_LOG="$SM1/absent.log")
if [[ "$rc" != 0 ]] && grep -qF "ERROR: DNS log unavailable: $SM1/absent.log (not found)" "$SM1/stderr" \
   && grep -qF "|ERROR|DNS log unavailable: $SM1/absent.log (not found)" "$SM1/tunnel.log" && ! grep -q '0 queries' "$SM1/tunnel.log"; then
    ok "SM1 missing DNS log: rc=$rc, 'DNS log unavailable: … (not found)' on stderr (--quiet) and in the tunnel log, no '0 queries'"
else
    no "SM1 missing log reported as 0" "rc=$rc err=[$(tr '\n' ' ' < "$SM1/stderr")] log=[$(tr '\n' ' ' < "$SM1/tunnel.log" 2>/dev/null)]"
fi
if [[ "$(id -u)" -ne 0 ]]; then
    SM2="$SB/sm2"; mkdir -p "$SM2"; cp "$S1/unbound.log" "$SM2/unbound.log"; chmod 000 "$SM2/unbound.log"
    rc=$(scan "$SM2")
    if [[ "$rc" != 0 ]] && grep -qF "DNS log unavailable: $SM2/unbound.log (not readable)" "$SM2/stderr" \
       && grep -qF "|ERROR|DNS log unavailable: $SM2/unbound.log (not readable)" "$SM2/tunnel.log"; then
        ok "SM2 unreadable DNS log (mode 000, non-root): rc=$rc, 'DNS log unavailable: … (not readable)'"
    else
        no "SM2 unreadable log" "rc=$rc err=[$(tr '\n' ' ' < "$SM2/stderr")]"
    fi
    chmod 600 "$SM2/unbound.log"
else
    echo "  - SM2 unreadable log: NOT_EXECUTED as root (root reads mode 000); run as an unprivileged user"
fi
SM3="$SB/sm3"; mkdir -p "$SM3"; : > "$SM3/unbound.log"
rc=$(scan "$SM3" LOUD=1)
if [[ "$rc" == 0 ]] && grep -q 'No DNS queries found in scan interval' "$SM3/out" \
   && grep -q '|INFO|Scan complete — 0 queries found' "$SM3/tunnel.log" && ! grep -q 'ERROR' "$SM3/tunnel.log" "$SM3/stderr"; then
    ok "SM3 control: empty READABLE log -> rc 0, true '0 queries', no error"
else
    no "SM3 empty readable log" "rc=$rc out=[$(tr '\n' ' ' < "$SM3/out")]"
fi

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
