#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban ddos stats` packets dropped = every DDoS drop rule (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ddos_stats_drop_counters_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="Phase E2 lab finding (v1.240 ddos-ladder lane): nftban ddos stats reported Packets Dropped 0 during a UDP flood because cli/cmd_ddos.sh took the FIRST counter of ip nftban ddos_protection (the DNS concurrency rule) and ignored the drop rules below it, ip6 and the other DDoS chains. Locks, on nft -j fixtures: the total is the sum of the anonymous counters of every DROP rule in ddos_sanity/ddos_prefix/ddos_protection/ddos_penalty for ip and ip6; counters of non-drop rules (return) and the shared named counter are not counted; an absent chain adds nothing; an unreadable chain or unparseable JSON gives UNKNOWN, never 0; the stats function uses this helper and no longer parses the first text counter. nft is a shell-function stub; no host or nft change."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,awk"
# meta:inventory.files="cli/lib/nftban/cli/cmd_ddos.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ddos_stats_drop_counters_v1240_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos-stats"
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
CMD="$REPO_ROOT/cli/lib/nftban/cli/cmd_ddos.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
[[ -f "$CMD" ]] || { echo "FATAL: $CMD not found" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

FN="$(awk '/^_nftban_ddos_drop_counters\(\) \{/,/^}/' "$CMD")"
if [[ -n "$FN" ]]; then ok "helper _nftban_ddos_drop_counters exists"; else no "helper _nftban_ddos_drop_counters missing"; fi

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
FX="$WORK/fx"; mkdir -p "$FX"

# nft -j fixtures in the shape nft 1.0.9 prints (named counter = string,
# anonymous counter = object, verdict = {"drop": null}).
rule() {  # <packets> <bytes> <verdict> [named]
    local named=""; [[ "${4:-}" == named ]] && named='{"counter": "total_input_drop"}, '
    printf '{"rule": {"family": "ip", "table": "nftban", "chain": "c", "handle": 1, "expr": [%s{"counter": {"packets": %s, "bytes": %s}}, {"%s": null}]}}' \
        "$named" "$1" "$2" "$3"
}
chain() { printf '{"nftables": [{"metainfo": {"version": "1.0.9"}}, {"chain": {"name": "c"}}%s]}\n' "$1"; }
# ip ddos_protection: DNS concurrency drop FIRST (0 packets), DNS/UDP 500, ICMP 120, UDP 30000,
# plus a rate-OK rule with a counter and a RETURN verdict that must not be counted.
chain ", $(rule 0 0 drop named), $(rule 999 99900 return), $(rule 500 30000 drop named), $(rule 120 7200 drop named), $(rule 30000 1800000 drop named)" > "$FX/ip_ddos_protection"
chain ", $(rule 70 4200 drop named)" > "$FX/ip6_ddos_protection"
chain ", $(rule 0 0 drop named)" > "$FX/ip_ddos_prefix"
chain ", $(rule 0 0 drop named)" > "$FX/ip6_ddos_prefix"
chain ", $(rule 5 300 drop named), $(rule 40 2400 return)" > "$FX/ip_ddos_penalty"
chain "" > "$FX/ip6_ddos_penalty"
# ddos_sanity absent in both families.

run() {  # <mode>
    bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        FX="$1" mode="$2"
        nft() {
            local fam="$4" ch="$6"
            [[ "$1 $2 $3" == "-j list chain" ]] || { echo "unexpected" >&2; return 1; }
            if [[ "$mode" == unreadable && "$fam" == ip6 && "$ch" == ddos_protection ]]; then
                echo "Error: Operation not permitted" >&2; return 1
            fi
            if [[ "$mode" == garbage && "$ch" == ddos_penalty ]]; then echo "not json"; return 0; fi
            if [[ -f "$FX/${fam}_${ch}" ]]; then cat "$FX/${fam}_${ch}"; return 0; fi
            echo "Error: No such file or directory; did you mean chain input" >&2; return 1
        }
        eval "$3"
        _nftban_ddos_drop_counters
    ' _ "$FX" "$1" "$FN"
}

out="$(run normal)"
read -r p b st <<<"$out"
[[ "$p" == 30695 && "$b" == 1841700 ]] \
    && ok "T1 total = every DROP rule, ip + ip6, all DDoS chains (30695 packets; old code: first counter = 0)" \
    || no "T1 total" "$out"
if [[ "$(jq -c . <<<"$st" 2>/dev/null)" == '{"ddos_sanity":{"packets":0,"bytes":0},"ddos_prefix":{"packets":0,"bytes":0},"ddos_protection":{"packets":30690,"bytes":1841400},"ddos_penalty":{"packets":5,"bytes":300}}' ]]; then
    ok "T2 per-stage breakdown; RETURN-rule counters and the shared named counter not counted"
else
    no "T2 per-stage breakdown" "$st"
fi
out="$(run unreadable)"
[[ "$out" == "UNKNOWN UNKNOWN {}" ]] && ok "T3 an unreadable chain gives UNKNOWN, not 0" || no "T3 unreadable" "$out"
out="$(run garbage)"
[[ "$out" == "UNKNOWN UNKNOWN {}" ]] && ok "T4 unparseable nft JSON gives UNKNOWN, not 0" || no "T4 garbage" "$out"

# The stats function uses the helper and keeps UNKNOWN out of tonumber.
SB="$(awk '/^_nftban_ddos_stats_json\(\) \{/,/^}/' "$CMD" | grep -vE '^[[:space:]]*#')"
if grep -q '_nftban_ddos_drop_counters' <<<"$SB" && ! grep -q "counter packets" <<<"$SB"; then
    ok "S1 stats reads the helper, not the first text counter"
else
    no "S1 stats still parses the first text counter"
fi
grep -q 'if \$packets == "UNKNOWN" then null' <<<"$SB" && ok "S2 JSON publishes UNKNOWN as null" || no "S2 JSON UNKNOWN handling"
# S3: the stats function's split of the helper line under the CLI's IFS ($'\n\t'
# from cmd_init). Lab VM 2026-12-06: an unpinned `read` put the whole line into
# packets_dropped and printed 4149973753295200000041499737532952.
RL="$(grep -E "^[[:space:]]*(IFS=' ' )?read -r packets_dropped bytes_dropped dropped_by_stage" "$CMD" | sed -n 1p)"
got="$(bash -c 'IFS=$'"'"'\n\t'"'"'; _dc="30695 1841700 {\"ddos_penalty\":{\"packets\":5}}"; eval "$1"; printf "%s|%s|%s" "${packets_dropped:-}" "${bytes_dropped:-}" "${dropped_by_stage:-}"' _ "$RL")"
[[ -n "$RL" && "$got" == '30695|1841700|{"ddos_penalty":{"packets":5}}' ]] \
    && ok "S3 the helper line splits into packets/bytes/stages under IFS=\$'\\n\\t'" \
    || no "S3 field split under the CLI IFS" "got: $got"

echo ""
echo "=== ddos_stats_drop_counters_v1240: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
