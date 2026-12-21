#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L1 U11 - whitelist text states the mechanism, not "never"
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="whitelist_mechanism_wording_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 UX-L1 U11 (UX-WHITELIST-ABSOLUTE-NEVER-BLOCKED-CLAIM). M1-M2: the claim's ground truth in install/nftables/nftables.conf: in the ip and the ip6 nftban input chain the whitelist accept comes before the ban-set drops, and only the loopback accept and the invalid-state drop come before it. W1-W4: cmd_list.sh, cmd_search.sh, cmd_ban.sh and nftban_system_ip.sh no longer say NEVER blocked / cannot be banned / NEVER banned; W1-W3 carry the exempt wording main uses (the ban paths skip exempt entries), W4 says host input is accepted before any ban, rate limit or port rule. Static read of the shipped files. Set PRP_SUBJECT_ROOT to an older tree: W1-W4 FAIL there."
# meta:inventory.files="install/nftables/nftables.conf,cli/lib/nftban/cli/cmd_list.sh,cli/lib/nftban/cli/cmd_search.sh,cli/lib/nftban/cli/cmd_ban.sh,cli/lib/nftban/core/nftban_system_ip.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="whitelist_mechanism_wording_v1241_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist"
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
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241 U11: whitelist wording = rule order ==="
TPL="$ROOT/install/nftables/nftables.conf"
[[ -f "$TPL" ]] || { echo "  NOT_EXECUTED: $TPL missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

# rules_before_whitelist <family>: in "table <family> nftban { chain input { ... } }", print the
# verdict rules before the whitelist accept, then "WL", then the first ban-set drop.
order(){
    local fam="$1" in_table=0 in_input=0 seen_wl=0 line
    while IFS= read -r line; do
        [[ "$line" =~ ^table[[:space:]]+${fam}[[:space:]]+nftban ]] && { in_table=1; continue; }
        [[ "$line" =~ ^table[[:space:]] ]] && in_table=0
        (( in_table )) || continue
        [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+input[[:space:]] ]] && { in_input=1; continue; }
        (( in_input )) || continue
        [[ "$line" =~ ^[[:space:]]*\}[[:space:]]*$ ]] && break
        [[ "$line" =~ ^[[:space:]]*# || ! "$line" =~ (accept|drop)([[:space:]]|$) || "$line" =~ policy ]] && continue
        if [[ "$line" =~ saddr[[:space:]]+@whitelist_ipv[46][[:space:]].*accept ]]; then echo WL; seen_wl=1; continue; fi
        if (( seen_wl )); then
            [[ "$line" =~ @blacklist ]] && { echo BAN; break; }
            continue
        fi
        if [[ "$line" =~ iif[[:space:]]+\"lo\" ]]; then echo LO
        elif [[ "$line" =~ ct[[:space:]]+state[[:space:]]+invalid ]]; then echo INVALID
        else echo "OTHER:$line"; fi
    done < "$TPL"
}
for fam in ip ip6; do
    o="$(order "$fam" | tr '\n' ' ')"
    [[ "$o" == "LO INVALID WL BAN " ]] && ok "M ${fam} nftban input: loopback, invalid, WHITELIST accept, then ban sets" || no "M ${fam} order" "$o"
done

# The four strings (ux_reconciliation_v1241.md U11). W1-W3 carry the shared exempt wording that main
# took for cmd_ban/list/search (exempt_wording_mechanism_v1241_test.sh); W4 uses the same terms.
chk(){ # <label> <file> <old phrase> <new phrase>
    local f="$ROOT/$2" body
    [[ -f "$f" ]] || { no "$1 file missing" "$2"; return; }
    body="$(<"$f")"
    [[ "$body" != *"$3"* && "$body" == *"$4"* ]] && ok "$1 $2: no '$3'; says '$4'" || no "$1 $2" "old present or mechanism absent"
}
chk W1 cli/lib/nftban/cli/cmd_list.sh "will NEVER be blocked" "Exempt entries: the ban paths skip them"
chk W2 cli/lib/nftban/cli/cmd_search.sh "(cannot be banned)" "Exempt: the ban paths skip it"
chk W3 cli/lib/nftban/cli/cmd_ban.sh "Whitelisted IPs cannot be banned" "A whitelisted IP is refused: the ban paths skip exempt entries"
chk W4 cli/lib/nftban/core/nftban_system_ip.sh "You will NEVER be banned" "host input: NFTBan accepts it before any ban, rate limit or port rule"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
