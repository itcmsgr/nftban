#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: ban/list/search state the whitelist mechanism, not "NEVER blocked" / "cannot be banned"
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="exempt-wording-mechanism-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="exempt_wording_mechanism_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="whitelist"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="UX-WHITELIST-ABSOLUTE-NEVER-BLOCKED-CLAIM (CI-A009), the cmd_ban.sh / cmd_list.sh / cmd_search.sh part (the nftban_system_ip.sh part is system_ip_whitelist_claim_scope_v1241_test). The texts said a whitelisted IP 'will NEVER be blocked' / 'cannot be banned' / bypasses all ban rules. The template (install/nftables/nftables.conf.tpl) accepts a whitelisted source in the INPUT chain before the ban sets, rate limits and service ports, and in the FORWARD chain only exempts it from the ban drops (port/route rows still apply); the ban paths refuse exempt entries. Asserts the absolute claims are gone and each text names that mechanism; also asserts the template order the wording relies on (input whitelist accept before the input ban drop; forward ban drops carry 'saddr != @whitelist'). Read-only, no traffic/firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_ban.sh,cli/lib/nftban/cli/cmd_list.sh,cli/lib/nftban/cli/cmd_search.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
TPL="$ROOT/install/nftables/nftables.conf.tpl"
PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
no(){ echo "  [FAIL] $1${2:+ — $2}"; FAIL=$((FAIL+1)); }
for f in cmd_ban.sh cmd_list.sh cmd_search.sh; do [[ -f "$LIB_DIR/cli/$f" ]] || { echo "NOT_EXECUTED: $f missing"; exit 1; }; done
[[ -f "$TPL" ]] || { echo "NOT_EXECUTED: template missing"; exit 1; }

# The mechanism the wording relies on (template order).
wl=$(grep -n 'ip saddr @whitelist_ipv4 .* accept' "$TPL" | head -1 | cut -d: -f1)
bl=$(grep -n 'ip saddr @blacklist_ipv4 counter name input_blacklist_drop' "$TPL" | head -1 | cut -d: -f1)
if [[ -n "$wl" && -n "$bl" && "$wl" -lt "$bl" ]] && grep -q 'ip saddr != @whitelist_ipv4 ip saddr @blacklist_ipv4 counter drop comment "nftban:fwd:ban"' "$TPL"; then
    ok "T0 template: input accepts the whitelist before the ban drop; forward only exempts it from the ban drop"
else no "T0 template order" "wl=$wl bl=$bl"; fi

flat(){ tr -s ' \n' '  ' < "$LIB_DIR/cli/$1" | sed 's/" *echo "/ /g; s/" *echo *"/ /g' | tr -s ' '; }
for f in cmd_ban.sh cmd_list.sh cmd_search.sh; do
    if grep -qiE 'NEVER be blocked|cannot be banned|bypass all ban rules' "$LIB_DIR/cli/$f"; then
        no "W0 $f: absolute claim still present" "$(grep -niE 'NEVER be blocked|cannot be banned|bypass all ban rules' "$LIB_DIR/cli/$f" | head -2 | tr '\n' '|')"
    else ok "W0 $f: no absolute 'never blocked' / 'cannot be banned' claim"; fi
done
t=$(flat cmd_ban.sh)
[[ "$t" == *"the ban paths skip exempt entries"* && "$t" == *"accepts a whitelisted source before any ban, rate limit or port rule"* && "$t" == *"exempt from bans only; forward port/route rows still apply"* ]] \
    && ok "W1 ban help names the mechanism (ban paths skip; host input accepted first; forward: bans only)" || no "W1 ban help"
t=$(flat cmd_list.sh)
[[ "$t" == *"the ban paths skip them"* && "$t" == *"before any ban, rate limit or port rule"* && "$t" == *"exempt from bans only; forward port/route rows still apply"* ]] \
    && ok "W2 list header names the mechanism" || no "W2 list header"
t=$(flat cmd_search.sh)
[[ "$t" == *"Exempt: the ban paths skip it; host input is accepted before any ban, rate limit or port rule; forwarded traffic: exempt from bans only"* ]] \
    && ok "W3 search names the mechanism" || no "W3 search"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
