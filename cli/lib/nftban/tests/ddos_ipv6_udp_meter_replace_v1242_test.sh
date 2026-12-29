#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - switching DDoS on again replaces the IPv6 UDP limiter
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="ddos_ipv6_udp_meter_replace_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-DDOS-IPV6-UDP-METER-CLEANUP-MISSING. Runs the real setup function with a stub nft that lists the sets of both tables and captures the transaction. The transaction must delete the SYN, ICMP and UDP limiter of BOTH families before it creates them, and nothing else. In-memory unit test: no firewall change."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_ddos_classic.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="ddos_ipv6_udp_meter_replace_v1242_test"
# meta:ta.owner="ddos"
# meta:ta.module="ddos-classic"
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
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

mkdir -p "$SB/bin"
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
s=""; [[ "$*" == *ip6* ]] && s=6
if [[ "$*" == *"list table"* ]]; then
    echo "table x nftban {"
    for n in ddos_syn_flood ddos_icmp_flood ddos_udp_flood ddos_syn_offenders whitelist_ip blacklist_ip; do printf '\tset %s%s {\n\t}\n' "$n" "$s"; done
    echo "}"
fi
EOF
chmod 755 "$SB/bin/nft"
txn=$( export PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB" NFTBAN_DATA_DIR="$SB" NFTBAN_RUN_DIR="$SB"
  # shellcheck source=/dev/null
  source "$LIB/core/nftban_ddos_classic.sh" >/dev/null 2>&1
  set +eu
  nft_fragment_render_ddos_classic(){ echo "# rendered" > "$SB/f.nft"; echo "$SB/f.nft"; }
  nft_fragment_apply(){ cat "$1" > "$SB/applied"; }
  _nftban_ddos_classic_jump_exists(){ return 0; }
  _nftban_ddos_classic_log(){ :; }
  _nftban_ddos_classic_setup_via_ipc >/dev/null 2>&1
  grep '^delete' "$SB/applied" | sort )
want=$(printf '%s\n' "delete set ip nftban ddos_icmp_flood" "delete set ip nftban ddos_syn_flood" "delete set ip nftban ddos_udp_flood" \
    "delete set ip6 nftban ddos_icmp_flood6" "delete set ip6 nftban ddos_syn_flood6" "delete set ip6 nftban ddos_udp_flood6" | sort)
eq "$txn" "$want" "both families: the three limiters are replaced, no other set is touched"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
