#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 ICMP echo-request is accepted after the DDoS jump (ruleset text)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="icmp_echo_after_ddos_jump_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="v1.240 BUG-DDOS-ICMP-ECHO-ACCEPT-BEFORE-DDOS-JUMP-LIMITER-UNREACHABLE (owner GO 2026-12-07, option A). In install/nftables/nftables.conf and nftables.conf.tpl, per family (ip / ip6 input chain): the early ICMP accept no longer lists echo-request; ICMP errors (destination-unreachable, time-exceeded, parameter-problem; v6 packet-too-big) and echo-reply stay in it, before ANCHOR_DETECT; NDP rules unchanged; the ESTABLISHED/RELATED accept never accepts an echo-request (a continuous ping is ESTABLISHED after its first reply) and is split into a non-ICMP rule and an ICMP-not-echo-request rule with the same counters; exactly one echo-request accept, placed after ANCHOR_SERVICE (the DDoS jump is inserted just before ANCHOR_SERVICE) and before ANCHOR_FINAL; no other input rule accepts ICMP without excluding echo-request. The changed lines are identical in the shipped conf and the template. Text-only: the kernel behaviour is proven by icmp_echo_ddos_limiter_netns_v1240_test.sh (root lab) and the VM acceptance."
# meta:input="install/nftables/nftables.conf, install/nftables/nftables.conf.tpl (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,grep"
# meta:inventory.files="install/nftables/nftables.conf,install/nftables/nftables.conf.tpl"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="icmp_echo_after_ddos_jump_v1240_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos-icmp"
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
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
CONF="$REPO_ROOT/install/nftables/nftables.conf"
TPL="$REPO_ROOT/install/nftables/nftables.conf.tpl"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

# input_chain <file> <ip|ip6> : the input chain of that family's nftban table, one rule
# per line (multi-line set literals joined), comments and blank lines removed.
input_chain() {
    awk -v fam="$2" '
        /^table / { t = ($0 ~ "^table " fam " nftban[[:space:]]*\\{") }
        t && /^[[:space:]]*chain input[[:space:]]*\{/ { c = 1; next }
        c && /^[[:space:]]*}[[:space:]]*$/ && depth == 0 { exit }
        c {
            line = $0; sub(/^[[:space:]]+/, "", line)
            if (line ~ /^#/ || line == "") next
            buf = buf (buf == "" ? "" : " ") line
            n = gsub(/\{/, "{", line); m = gsub(/\}/, "}", line); depth += n - m
            if (depth == 0) { print buf; buf = "" }
        }' "$1"
}

check_family() { # check_family <file> <ip|ip6>
    local f="$1" fam="$2" label chain
    label="$(basename "$f")/$fam"
    chain="$(input_chain "$f" "$fam")"
    [[ -n "$chain" ]] || { no "$label: input chain not found"; return; }
    local icmp_kw="icmp type"
    local -a errors=(destination-unreachable time-exceeded parameter-problem echo-reply)
    if [[ "$fam" == ip6 ]]; then icmp_kw="icmpv6 type"; errors+=(packet-too-big); fi

    local n_detect n_service n_final i=0 line
    local -a rules=()
    mapfile -t rules <<<"$chain"
    n_detect=-1; n_service=-1; n_final=-1
    for line in "${rules[@]}"; do
        [[ "$line" == *"NFTBAN_ANCHOR:ANCHOR_DETECT\""* ]] && n_detect=$i
        [[ "$line" == *"NFTBAN_ANCHOR:ANCHOR_SERVICE\""* ]] && n_service=$i
        [[ "$line" == *"NFTBAN_ANCHOR:ANCHOR_FINAL\""* ]] && n_final=$i
        i=$((i + 1))
    done
    (( n_detect >= 0 && n_service > n_detect && n_final > n_service )) \
        && ok "$label: anchors DETECT < SERVICE < FINAL" || { no "$label: anchors not found in order"; return; }

    # 1. ESTABLISHED never accepts echo-request.
    local est_ok=0 est_bad=0 echo_acc=0 echo_pos=-1 early_set="" e
    i=0
    for line in "${rules[@]}"; do
        if [[ "$line" == *"ct state established,related"* && "$line" == *" accept"* ]]; then
            if [[ "$line" == *"!= icmp "* || "$line" == *"!= ipv6-icmp "* || "$line" == *"type != echo-request "* ]]; then
                est_ok=$((est_ok + 1))
            else
                est_bad=$((est_bad + 1))
            fi
        fi
        # an accept of echo-request (explicit)
        if [[ "$line" == "$icmp_kw echo-request "*" accept"* ]]; then
            echo_acc=$((echo_acc + 1)); echo_pos=$i
        fi
        # the early ICMP set accept (before DETECT)
        if (( i < n_detect )) && [[ "$line" == *"$icmp_kw {"* && "$line" == *" accept"* && "$line" != *hoplimit* ]]; then
            early_set="$line"
        fi
        i=$((i + 1))
    done
    (( est_bad == 0 )) && ok "$label: no ESTABLISHED accept that takes echo-request" || no "$label: $est_bad ESTABLISHED accept rule(s) without the echo-request exclusion"
    (( est_ok == 2 )) && ok "$label: ESTABLISHED split into non-ICMP + ICMP-not-echo-request (2 rules)" || no "$label: $est_ok split ESTABLISHED rules (want 2)"

    # 2. Early ICMP set: errors + echo-reply, no echo-request.
    if [[ -z "$early_set" ]]; then
        no "$label: early ICMP accept set not found"
    else
        [[ "$early_set" != *echo-request* ]] && ok "$label: early ICMP accept has no echo-request" || no "$label: early ICMP accept still lists echo-request"
        for e in "${errors[@]}"; do
            [[ "$early_set" == *"$e"* ]] && ok "$label: early ICMP accept keeps $e" || no "$label: early ICMP accept lost $e"
        done
    fi

    # 3. Exactly one echo-request accept, after ANCHOR_SERVICE, before ANCHOR_FINAL.
    (( echo_acc == 1 )) && ok "$label: one echo-request accept" || no "$label: $echo_acc echo-request accept rules (want 1)"
    (( echo_pos > n_service && echo_pos < n_final )) && ok "$label: echo-request accept is after ANCHOR_SERVICE (after the DDoS jump)" \
        || no "$label: echo-request accept at rule $echo_pos, ANCHOR_SERVICE $n_service, FINAL $n_final"

    # 4. NDP unchanged (v6): still accepted early, hop-limit 255.
    if [[ "$fam" == ip6 ]]; then
        local ndp=0
        i=0
        for line in "${rules[@]}"; do
            (( i < n_detect )) && [[ "$line" == "ip6 hoplimit 255 "*"nd-neighbor-solicit"*" accept"* || "$line" == "ip6 hoplimit 255 "*"nd-router-advert"*" accept"* ]] && ndp=$((ndp + 1))
            i=$((i + 1))
        done
        (( ndp == 2 )) && ok "$label: NDP accepts (NS/NA/RS and RA) still before ANCHOR_DETECT" || no "$label: NDP accepts found $ndp (want 2)"
    fi
}

echo "=== v1.240 ICMP echo-request after the DDoS jump (ruleset text) ==="
for f in "$CONF" "$TPL"; do
    for fam in ip ip6; do check_family "$f" "$fam"; done
done

# The changed lines are the same in the shipped conf and the template.
for pat in 'ct state established,related ip protocol != icmp ' 'ct state established,related icmp type != echo-request ' \
           'ct state established,related meta l4proto != ipv6-icmp ' 'ct state established,related icmpv6 type != echo-request ' \
           'icmp type echo-request counter' 'icmpv6 type echo-request counter'; do
    a="$(grep -F -- "$pat" "$CONF")" || a=""
    b="$(grep -F -- "$pat" "$TPL")" || b=""
    [[ -n "$a" && "$a" == "$b" ]] && ok "conf == tpl: $pat" || no "conf/tpl differ or missing: $pat"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
