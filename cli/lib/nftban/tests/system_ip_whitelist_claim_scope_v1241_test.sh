#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: the system-whitelist prompt states the mechanism, not "NEVER banned"
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="system-ip-whitelist-claim-scope-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="system_ip_whitelist_claim_scope_v1241_test"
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
# meta:description="UX-WHITELIST-ABSOLUTE-NEVER-BLOCKED-CLAIM (CI-A009), the nftban_system_ip.sh part. Up to v1.240 the add-my-IP prompt said '(You will NEVER be banned from this server)', an absolute that other firewalls, invalid-state drops and lost runtime entries do not honour. The prompt now states the mechanism. Authority: in BOTH input chains of install/nftables/nftables.conf.tpl the whitelist accept comes before every ban-set drop and port rule; in BOTH forward chains the whitelist is only exempt from the ban drops and is never accepted. The prompt says exactly that, per path. Checks the authority, the new wording, and that no absolute NEVER claim is left in the file; a negative arm replays the v1.240 line. NFTBAN_TEST_SUBJECT can point at another copy of nftban_system_ip.sh (BEFORE run). Static, hermetic."
# meta:inventory.files="cli/lib/nftban/core/nftban_system_ip.sh,install/nftables/nftables.conf.tpl"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_system_ip.sh}"
TPL="$ROOT/install/nftables/nftables.conf.tpl"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

# rc 0 when, in every `chain input` of the template, the whitelist accept line precedes the
# first ban-set drop (blacklist*) and the first per-IP port rule.
order_ok() {
    awk '/chain input \{/{inch=1; wl=0; ban=0; n++; next}
         inch && /^    \}/{ if (!(wl && ban && wl < ban)) bad=1; inch=0; next }
         inch && /saddr @whitelist_ipv[46] .* accept/ && !wl {wl=NR}
         inch && /saddr @blacklist[a-z_]*ipv[46] .* drop/ && !ban {ban=NR}
         inch && /@port_allow_(tcp|udp)_ipv[46]/ && !pa {pa=NR; if (!(wl && wl < pa)) bad=1}
         END{ exit (bad || n < 2) }' "$1"
}
# rc 0 when every `chain forward` drops bans only for non-whitelisted sources and never
# accepts the whitelist (exempt, not accepted).
forward_ok() {
    awk '/chain forward \{/{inch=1; ex=0; n++; next}
         inch && /^    \}/{ if (!ex) bad=1; inch=0; next }
         inch && /saddr != @whitelist_ipv[46] .*@blacklist[a-z_]*ipv[46] .*drop/ {ex=1}
         inch && /saddr @whitelist_ipv[46] .*accept/ {bad=1}
         END{ exit (bad || n < 2) }' "$1"
}
claim_ok() {
    ! grep -qE 'echo .*NEVER be (banned|blocked)' "$1" \
      && grep -q 'Traffic from it to this host is accepted before NFTBan bans and port rules;' "$1" \
      && grep -q 'traffic from it forwarded through this host is only exempt from NFTBan bans)' "$1"
}

echo "=== system whitelist claim states its scope ==="
order_ok "$TPL" && ok "A1 authority: both input chains accept the whitelist before any ban-set drop" \
    || bad "A1 template order changed: re-read nftables.conf.tpl before trusting the wording"
forward_ok "$TPL" && ok "A2 authority: both forward chains only exempt the whitelist from ban drops (no accept)" \
    || bad "A2 forward whitelist handling changed: re-read nftables.conf.tpl before trusting the wording"
claim_ok "$SUBJECT" && ok "C1 prompt states the mechanism; no absolute NEVER claim" \
    || bad "C1 prompt: $(grep -n 'NEVER\|accepts it before' "$SUBJECT" | head -2)"
printf '%s\n' '    echo "   (You will NEVER be banned from this server)"' > "$W/old.sh"
claim_ok "$W/old.sh" && bad "N1 the v1.240 line passed (check is blind)" || ok "N1 the v1.240 line fails the check"

echo "=== system_ip_whitelist_claim_scope: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
