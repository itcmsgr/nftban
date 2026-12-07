#!/usr/bin/env bash
# =============================================================================
# NFTBan - DDoS penalty ladder reads a real input and reports failure (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ddos_penalty_ladder_input_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-METER-NEVER-PENALISES: nftban_ddos_penalty_scan read the meter ddos_syn_flood, which nothing has created since v1.67.1, so the penalty ladder never penalised a source while maintenance logged OK. Locks: (R) the penalty renderers declare the ladder input ddos_syn_rate/ddos_syn_offenders in BOTH families (bounded) and the ddos_penalty chain's FIRST rule records only sources over DDOS_CLASSIC_SYN_RATE/BURST with no verdict; the cleanup declares-then-deletes them; (L) the REAL scan, run 12 times under the maintenance shell options, promotes a flooding source through limit_10s -> limit_5m -> drop_5m -> ban_1h in order (IPv4 and IPv6) and never touches a source that is not in the input set; (F) an absent or unreadable input returns 2 + NOT_WORKING + a reason, a daemon refusal returns 1 + DEGRADED naming the daemon's answer, no ladder returns 0 + NOT_DEPLOYED; (M) maintenance logs WARN, never OK, on a non-zero scan; (S) ddos status probes ddos_syn_offenders in both families and prints 'penalty ladder: NOT WORKING'. nft, the IPC add and date are shell-function stubs; documentation IPs only; with a real nft as root the composed base+ladder ruleset is also parsed with nft -c (no ruleset is loaded)."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,grep,sed"
# meta:inventory.files="cli/lib/nftban/core/nftban_ddos_classic.sh,cli/lib/nftban/lib/nft_fragment.sh,cli/lib/nftban/cron/maintenance.sh"
# meta:inventory.binaries="bash,jq,grep,sed"
# meta:inventory.env_vars="NFTBAN_FRAGMENT_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ddos_penalty_ladder_input_v1240_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos-penalty-ladder"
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
DDOS="$LIB/core/nftban_ddos_classic.sh"
FRAG="$LIB/lib/nft_fragment.sh"
MAINT="$LIB/cron/maintenance.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
for f in "$DDOS" "$FRAG" "$MAINT"; do [[ -f "$f" ]] || { echo "FATAL: $f not found" >&2; exit 2; }; done
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# =============================================================================
# (R) renderers
# =============================================================================
echo "--- (R) penalty ladder renderers ---"
export NFTBAN_FRAGMENT_DIR="$WORK/rules.d"; mkdir -p "$NFTBAN_FRAGMENT_DIR"
R_OUT="$(
    export DDOS_CLASSIC_SYN_RATE="123/second" DDOS_CLASSIC_SYN_BURST="321"
    # shellcheck source=/dev/null
    source "$FRAG" >/dev/null 2>&1 || exit 3
    s=$(nft_fragment_render_ddos_penalty_sets) || exit 4
    e=$(nft_fragment_render_ddos_penalty_enforce) || exit 5
    c=$(nft_fragment_render_ddos_penalty_cleanup) || exit 6
    printf '%s\n%s\n%s\n' "$s" "$e" "$c"
)" || no "renderers ran" "rc=$?"
SETS_F="$(sed -n 1p <<<"$R_OUT")"; ENF_F="$(sed -n 2p <<<"$R_OUT")"; CLN_F="$(sed -n 3p <<<"$R_OUT")"
strip() { grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null || true; }
SETS="$(strip "$SETS_F")"; ENF="$(strip "$ENF_F")"; CLN="$(strip "$CLN_F")"

for d in "ip nftban ddos_syn_rate { type ipv4_addr" "ip nftban ddos_syn_offenders { type ipv4_addr" \
         "ip6 nftban ddos_syn_rate6 { type ipv6_addr" "ip6 nftban ddos_syn_offenders6 { type ipv6_addr"; do
    line="$(grep -F "add set $d" <<<"$SETS" || true)"
    if [[ -n "$line" && "$line" == *"size 65535"* && "$line" == *"flags dynamic,timeout"* && "$line" == *"timeout 5m"* ]]; then
        ok "R1 sets fragment declares bounded '${d%% \{*}'"
    else
        no "R1 sets fragment lacks a bounded declaration of '${d%% \{*}'"
    fi
done

for fam in "ip|ip saddr|" "ip6|ip6 saddr|6"; do
    IFS='|' read -r t sa sfx <<<"$fam"
    first="$(grep -E "^add rule $t nftban ddos_penalty " <<<"$ENF" | sed -n 1p)"
    want="tcp flags syn ct state new update @ddos_syn_rate${sfx} { ${sa} limit rate over 123/second burst 321 packets } update @ddos_syn_offenders${sfx} { ${sa} }"
    if [[ "$first" == *"$want"* ]]; then
        ok "R2 $t: the ladder chain's FIRST rule records sources over DDOS_CLASSIC_SYN_RATE/BURST"
    else
        no "R2 $t: first ddos_penalty rule is not the input rule" "${first:0:160}"
    fi
    # No verdict on the input rule: it must not drop, accept, return or jump.
    v="${first%% comment *}"
    if [[ -n "$first" && ! "$v" =~ (^|[[:space:]])(drop|accept|reject|return|jump|goto)([[:space:]]|$) ]]; then
        ok "R3 $t: the input rule carries no verdict (records only)"
    else
        no "R3 $t: the input rule carries a verdict" "$v"
    fi
done

# Cleanup: chain flushed first, then each input set declared (no-op when present) and deleted.
for t in "ip nftban|" "ip6 nftban|6"; do
    IFS='|' read -r tb sfx <<<"$t"
    fl=$(grep -nF "flush chain $tb ddos_penalty" <<<"$CLN" | cut -d: -f1 | sed -n 1p)
    ok_all=1
    for s in "ddos_syn_rate${sfx}" "ddos_syn_offenders${sfx}"; do
        a=$(grep -nF "add set $tb $s {" <<<"$CLN" | cut -d: -f1 | sed -n 1p)
        d=$(grep -nxF "delete set $tb $s" <<<"$CLN" | cut -d: -f1 | sed -n 1p)
        if [[ -z "$fl" || -z "$a" || -z "$d" ]] || (( a < fl || d < a )); then ok_all=0; fi
    done
    [[ $ok_all -eq 1 ]] && ok "R4 cleanup ($tb): flush, then declare + delete each input set" \
                        || no "R4 cleanup ($tb): input sets not removed safely"
done

# Real parser (only where nft can open netlink: a lab as root). Nothing is loaded.
if command -v nft >/dev/null 2>&1 && [[ "$(id -u)" -eq 0 ]] && [[ -f "$REPO_ROOT/install/nftables/nftables.conf" ]]; then
    C="$WORK/composed.nft"
    sed -e 's/__SSH_PORT__/22/g' -e 's/__CT_LIMIT_SSH__/15/g' -e 's/__CT_LIMIT_HTTP__/150/g' \
        -e 's/__CT_LIMIT_MAIL__/150/g' -e '/^__FWD_EGRESS_ELEMENTS__$/d' -e '/^__FWD_UPLINK_ELEMENTS__$/d' \
        "$REPO_ROOT/install/nftables/nftables.conf" > "$C"
    cat "$SETS_F" "$ENF_F" >> "$C"
    if out=$(nft -c -f "$C" 2>&1); then
        ok "R5 nft -c parses base + ladder sets + ladder chain ($(nft --version | awk '{print $2}'))"
    else
        no "R5 nft -c rejected the composed ruleset" "$(sed -n 1,3p <<<"$out" | tr '\n' ' ')"
    fi
else
    echo "  [SKIP] R5 nft -c needs a real nft as root (lab)"
fi

# =============================================================================
# (L)/(F) the REAL scan under the maintenance shell options
# =============================================================================
# scenario dir: in4 / in6 = addresses in the input sets (one per line);
# mode = normal | absent | unreadable | noladder | ipcrefuse.
# clock = fake epoch (advanced by STEP seconds, default 300 = the maintenance
# cadence, before each scan). refresh (optional) = the epoch at which the kernel
# last refreshed the input entries (one exceedance episode); without it every
# entry was refreshed 1 s before the scan (a flood still going on). noexpiry
# (optional) = nft reports no expiry for the elements.
run_scan() {
    local sc="$1" c
    mkdir -p "$sc/state" "$sc/log"; : >> "$sc/ipc.log"
    c=$(cat "$sc/clock" 2>/dev/null || echo 1800000000); echo $((c + ${STEP:-300})) > "$sc/clock"
    bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        sc="$1"
        export NFTBAN_LIB_DIR="$2" NFTBAN_CONFIG_DIR="$sc/etc" NFTBAN_DATA_DIR="$sc"
        export NFTBAN_LOG_DIR="$sc/log" DDOS_CLASSIC_LOG_FILE="$sc/log/ddos-classic.log"
        # shellcheck source=/dev/null
        if [[ -f "$sc/env" ]]; then source "$sc/env"; fi
        # shellcheck source=/dev/null
        source "$3"
        mode=$(cat "$sc/mode")
        _clock=$(cat "$sc/clock")
        date() { if [[ "${1:-}" == "+%s" ]]; then echo "$_clock"; else command date "$@"; fi; }
        _exp=299
        if [[ -f "$sc/refresh" ]]; then _exp=$(( 300 - (_clock - $(cat "$sc/refresh")) )); fi
        _js() {
            if [[ -f "$sc/noexpiry" ]]; then
                { cat "$1" 2>/dev/null || true; } \
                  | jq -R -s -c "split(\"\n\") | map(select(length > 0)) | {nftables: [{metainfo: {}}, {set: {name: \"x\", elem: .}}]}"
                return 0
            fi
            # An entry whose timeout ran out is gone from the kernel set.
            { if (( _exp > 0 )); then cat "$1" 2>/dev/null || true; fi; } \
              | jq -R -s -c --argjson e "$_exp" "split(\"\n\") | map(select(length > 0)) | {nftables: [{metainfo: {}}, {set: {name: \"x\", timeout: 300, elem: map({elem: {val: ., expires: \$e}})}}]}"
        }
        nft() {
            local a; printf -v a "%s " "$@"; a="${a% }"
            case "$mode:$a" in
                noladder:"-j list set ip nftban ddos_limit_10s")
                    echo "Error: No such file or directory; did you mean set ddos_x" >&2; return 1 ;;
                *:"-j list set ip nftban ddos_limit_10s")
                    echo "{\"nftables\": [{\"set\": {\"name\": \"ddos_limit_10s\"}}]}"; return 0 ;;
                absent:"-j list set ip nftban ddos_syn_offenders"|absent:"-j list set ip6 nftban ddos_syn_offenders6")
                    echo "Error: No such file or directory" >&2; return 1 ;;
                unreadable:"-j list set ip6 nftban ddos_syn_offenders6")
                    echo "Error: Operation not permitted" >&2; return 1 ;;
                *:"-j list set ip nftban ddos_syn_offenders")   _js "$sc/in4"; return 0 ;;
                *:"-j list set ip6 nftban ddos_syn_offenders6") _js "$sc/in6"; return 0 ;;
                *:"get element "*) return 1 ;;   # nothing whitelisted
            esac
            echo "UNEXPECTED nft $a" >> "$sc/ipc.log"; return 1
        }
        nft_ipc_add_element() {
            if [[ "$mode" == ipcrefuse ]]; then echo "ERROR: invalid set: $2" >&2; return 1; fi
            printf "%s|%s|%s|%s\n" "$1" "$2" "$3" "$4" >> "$sc/ipc.log"
        }
        rc=0; nftban_ddos_penalty_scan || rc=$?
        printf "%s|%s|%s\n" "$rc" "${NFTBAN_DDOS_PENALTY_SCAN_STATE:-}" "${NFTBAN_DDOS_PENALTY_SCAN_REASON:-}" > "$sc/result"
    ' _ "$sc" "$LIB" "$DDOS"
}

echo ""
echo "--- (L) a flooding source climbs the ladder in order; a normal source is never touched ---"
SC="$WORK/ladder"; mkdir -p "$SC"; echo normal > "$SC/mode"
printf '%s\n' 203.0.113.66 > "$SC/in4"; printf '%s\n' 2001:db8::66 > "$SC/in6"
for _ in $(seq 1 12); do run_scan "$SC"; done
r="$(cat "$SC/result" 2>/dev/null)"
[[ "${r%%|*}" == 0 && "$r" == *"|OK|"* ]] && ok "L0 12 scans return 0 / OK" || no "L0 scan result" "$r"
for f in "ip nftban||203.0.113.66" "ip6 nftban|6|2001:db8::66"; do
    IFS='|' read -r tb sfx ip <<<"$f"
    seq_got="$(grep -F "|$ip|" "$SC/ipc.log" | cut -d'|' -f2 | uniq | tr '\n' ' ')"
    want="ddos_limit_10s${sfx} ddos_limit_5m${sfx} ddos_drop_5m${sfx} ddos_ban_1h${sfx} "
    [[ "$seq_got" == "$want" ]] && ok "L1 $tb: $ip promoted limit_10s -> limit_5m -> drop_5m -> ban_1h" \
                                || no "L1 $tb: ladder order" "got: $seq_got"
    first=$(grep -nF "|$ip|" "$SC/ipc.log" | sed -n 1p | cut -d: -f1)
    nb=$(grep -cF "${tb}|ddos_ban_1h${sfx}|${ip}|3600" "$SC/ipc.log" || true)
    [[ "$nb" -ge 1 ]] && ok "L2 $tb: ban tier written with its 1h timeout (3600 s)" || no "L2 $tb: no 1h ban add"
    [[ -n "$first" ]] || no "L1b $tb: no promotion at all"
done
n10=$(grep -cF "|ddos_limit_10s|203.0.113.66|" "$SC/ipc.log" || true)
[[ "$n10" -eq 3 ]] && ok "L3 tier 1 from strike 3 (threshold 3): 3 adds at strikes 3-5" || no "L3 tier-1 adds" "$n10"
grep -q UNEXPECTED "$SC/ipc.log" && no "L4 unexpected nft call" "$(grep UNEXPECTED "$SC/ipc.log" | sed -n 1p)" \
                                 || ok "L4 the scan made no nft call outside the ladder's read set"

echo ""
echo "--- (E) one exceedance episode = one strike, however often its entry is re-read (owner 2026-12-07) ---"
# Threshold 1 so every strike is visible as a promotion. One exceedance at T0;
# the entry stays in the kernel set for its 5 min timeout and four scans 60 s
# apart read it. It must be struck ONCE (limit_10s), never climb to limit_5m.
SC="$WORK/episode"; mkdir -p "$SC"; echo normal > "$SC/mode"
echo "DDOS_CLASSIC_ESCALATE_THRESHOLD=1" > "$SC/env"
printf '%s\n' 203.0.113.77 > "$SC/in4"; printf '%s\n' 2001:db8::77 > "$SC/in6"
echo 1800000000 > "$SC/clock"; echo 1800000010 > "$SC/refresh"
for _ in 1 2 3 4; do STEP=60 run_scan "$SC"; done
s4=$(jq -r '."203.0.113.77".strikes' "$SC/state/ddos_penalty_strikes.json" 2>/dev/null)
s6=$(jq -r '."2001:db8::77".strikes' "$SC/state/ddos_penalty_strikes.json" 2>/dev/null)
p4="$(grep -F '|203.0.113.77|' "$SC/ipc.log" | cut -d'|' -f2 | tr '\n' ' ')"
p6="$(grep -F '|2001:db8::77|' "$SC/ipc.log" | cut -d'|' -f2 | tr '\n' ' ')"
if [[ "$s4" == 1 && "$s6" == 1 && "$p4" == "ddos_limit_10s " && "$p6" == "ddos_limit_10s6 " ]]; then
    ok "E1 4 reads of one episode (v4 + v6): strikes 1, one promotion (limit_10s), no climb"
else
    no "E1 one episode climbed" "strikes v4=$s4 v6=$s6; adds v4=[$p4] v6=[$p6]"
fi
# A NEW exceedance refreshes the kernel entry: that is new evidence, struck again.
echo 1800000250 > "$SC/refresh"; STEP=10 run_scan "$SC"
s4=$(jq -r '."203.0.113.77".strikes' "$SC/state/ddos_penalty_strikes.json" 2>/dev/null)
[[ "$s4" == 2 ]] && grep -qF '|ddos_limit_5m|203.0.113.77|' "$SC/ipc.log" \
    && ok "E2 a second exceedance episode is struck (strikes 2 -> limit_5m)" \
    || no "E2 second episode" "strikes=$s4"
# After the entry expires (no new exceedance) nothing more happens.
for _ in 1 2; do STEP=300 run_scan "$SC"; done
s4=$(jq -r '."203.0.113.77".strikes' "$SC/state/ddos_penalty_strikes.json" 2>/dev/null)
[[ "$s4" == 2 ]] && ok "E3 expired entry: no further strike" || no "E3 expired entry struck" "strikes=$s4"
# nft without element expiry: struck at most once per input timeout (300 s).
SC="$WORK/noexp"; mkdir -p "$SC"; echo normal > "$SC/mode"; : > "$SC/noexpiry"
echo "DDOS_CLASSIC_ESCALATE_THRESHOLD=1" > "$SC/env"
printf '%s\n' 198.51.100.77 > "$SC/in4"; : > "$SC/in6"
for _ in 1 2 3 4; do STEP=60 run_scan "$SC"; done
s4=$(jq -r '."198.51.100.77".strikes' "$SC/state/ddos_penalty_strikes.json" 2>/dev/null)
[[ "$s4" == 1 ]] && ok "E4 no expiry from nft: 4 reads in 4 min = 1 strike" || no "E4 no-expiry reads" "strikes=$s4"
STEP=120 run_scan "$SC"
s4=$(jq -r '."198.51.100.77".strikes' "$SC/state/ddos_penalty_strikes.json" 2>/dev/null)
[[ "$s4" == 2 ]] && ok "E5 no expiry from nft: next strike after the 300 s input timeout" || no "E5 no-expiry after timeout" "strikes=$s4"

SC="$WORK/quiet"; mkdir -p "$SC"; echo normal > "$SC/mode"; : > "$SC/in4"; : > "$SC/in6"
# A normal-rate source is not in the input set (the kernel rule records only
# sources OVER the rate); it is never promoted however often the scan runs.
for _ in $(seq 1 12); do run_scan "$SC"; done
if [[ ! -s "$SC/ipc.log" ]] && [[ "$(cat "$SC/result")" == "0|OK|" ]]; then
    ok "L5 empty input: 12 scans, 0 promotions, rc 0"
else
    no "L5 empty input" "$(cat "$SC/result") / $(sed -n 1p "$SC/ipc.log")"
fi

echo ""
echo "--- (F) every failure is visible: return code + state + reason ---"
fcase() {  # <name> <mode> <want rc> <want state> <reason substring>
    local sc="$WORK/f_$1"; mkdir -p "$sc"; echo "$2" > "$sc/mode"
    echo 192.0.2.7 > "$sc/in4"; : > "$sc/in6"
    echo "DDOS_CLASSIC_ESCALATE_THRESHOLD=1" > "$sc/env"
    run_scan "$sc"
    local r; r="$(cat "$sc/result" 2>/dev/null)"
    if [[ "${r%%|*}" == "$3" && "$r" == *"|$4|"* && "$r" == *"$5"* ]]; then
        ok "F $1: rc $3 / $4 / reason names '$5'"
    else
        no "F $1" "got: $r"
    fi
}
fcase absent     absent     2 NOT_WORKING  "ddos_syn_offenders does not exist"
fcase unreadable unreadable 2 NOT_WORKING  "Operation not permitted"
fcase noladder   noladder   0 NOT_DEPLOYED "not deployed"
fcase ipcrefuse  ipcrefuse  1 DEGRADED     "invalid set: ddos_limit_10s"
if grep -q "WARN.*NOT WORKING.*ddos_syn_offenders" "$WORK/f_absent/log/ddos-classic.log" 2>/dev/null; then
    ok "F log: the module log carries the NOT WORKING reason"
else
    no "F log: no NOT WORKING line in ddos-classic.log"
fi

# =============================================================================
# (M) maintenance and (S) status wording
# =============================================================================
echo ""
echo "--- (M) maintenance / (S) status ---"
mb="$(awk '/\[9\/10\] DDoS penalty ladder scan/,/9b\. Log-retention/' "$MAINT" | grep -vE '^[[:space:]]*#')"
if grep -qF 'nftban_ddos_penalty_scan 2>/dev/null || true' <<<"$mb"; then
    no "M1 maintenance still discards the scan result (|| true)"
else
    ok "M1 maintenance keeps the scan's return code"
fi
if grep -qE '1:\*\).*log "WARN".*DEGRADED' <<<"$mb" && grep -qE '\*\).*log "WARN".*NOT WORKING' <<<"$mb" \
   && grep -qE '0:\*\).*log "INFO" "DDoS penalty scan: OK"' <<<"$mb"; then
    ok "M2 OK only on rc 0; WARN DEGRADED on rc 1; WARN NOT WORKING otherwise"
else
    no "M2 maintenance result mapping"
fi
sb="$(awk '/^    echo "Penalty Ladder:"/,/^    echo "Configuration:"/' "$DDOS" | grep -vE '^[[:space:]]*#')"
if grep -q 'ddos_syn_offenders|' <<<"$sb" && grep -q 'ddos_syn_offenders6|' <<<"$sb" \
   && ! grep -q 'DDOS_CLASSIC_SYN_METER' <<<"$sb"; then
    ok "S1 status probes ddos_syn_offenders in both families (not the dead meter name)"
else
    no "S1 status readiness probe"
fi
grep -q 'penalty ladder: NOT WORKING — ' <<<"$sb" && ok "S2 status prints 'penalty ladder: NOT WORKING — <cause>'" \
                                              || no "S2 no NOT WORKING line in status"
grep -qxF '        echo "  UDP rate limiting active · excess packets dropped · no source-IP escalation"' "$DDOS" \
    && ok "S4 status prints the owner's UDP line verbatim" || no "S4 UDP line missing or reworded"

# (C) saturation: a full input set is reported as REDUCED coverage (owner 2026-12-07).
cov() {  # <n elements in ip ddos_syn_rate>; the other 3 input sets are empty
    N="$1" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        export NFTBAN_LIB_DIR="$1"
        # shellcheck source=/dev/null
        source "$2"
        nft() {   # nft joins its argv: match the joined command line
            local a; printf -v a "%s " "$@"; a="${a% }"
            if [[ "$a" == "-j list set ip nftban ddos_syn_rate" ]]; then
                jq -n -c --argjson n "$N" "{nftables: [{set: {name: \"ddos_syn_rate\", timeout: 300, elem: [range(0; \$n) | {elem: {val: \"10.\(. / 65536 | floor).\(. / 256 % 256 | floor).\(. % 256)\", expires: 200}}]}}]}"
                return 0
            fi
            echo "{\"nftables\": [{\"set\": {\"name\": \"${a##* }\"}}]}"
        }
        _nftban_ddos_penalty_input_coverage "ip nftban" "ip6 nftban"
    ' _ "$LIB" "$DDOS"
}
c_full="$(cov 65535)"; c_95="$(cov 62259)"; c_low="$(cov 1000)"
[[ "$c_full" == "ip ddos_syn_rate 65535/65535" ]] && ok "C1 full input set reported (ip ddos_syn_rate 65535/65535)" || no "C1 full set" "$c_full"
[[ "$c_95" == "ip ddos_syn_rate 62259/65535" ]] && ok "C2 >= 95 % reported" || no "C2 95 %" "$c_95"
[[ -z "$c_low" ]] && ok "C3 1000 entries: coverage full, nothing reported" || no "C3 low fill reported" "$c_low"
grep -q 'penalty ladder input coverage: REDUCED' <<<"$sb" && ok "C4 ddos status prints REDUCED coverage" || no "C4 no REDUCED line in status"

sc_body="$(awk '/^nftban_ddos_penalty_scan\(\) \{/,/^}/' "$DDOS" | grep -vE '^[[:space:]]*#')"
if grep -qE 'list meter|ddos_syn_flood' <<<"$sc_body"; then
    no "S3 the scan still reads the dead meter"
else
    ok "S3 the scan no longer reads ddos_syn_flood"
fi

echo ""
echo "=== ddos_penalty_ladder_input_v1240: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
