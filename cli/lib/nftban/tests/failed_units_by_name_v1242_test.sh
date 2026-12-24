#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - failed NFTBan units are counted by unit name
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="failed_units_by_name_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-COMMUNITY-V3-FAILED-UNITS-COUNT-MATCHES-ANY-LINE-CONTAINING-NFTBAN. A stub systemctl prints failed units with real column layout and honours the unit pattern. The community payload and the update summary must count only units named nftban*, not a foreign unit with nftban in its description. The field name and the number format stay."
#
# meta:inventory.files="cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/cli/cmd_update_helpers.sh"
# meta:inventory.binaries="bash,grep,jq"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="failed_units_by_name_v1242_test"
# meta:ta.owner="community"
# meta:ta.module="community-stats"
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

command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
mkdir -p "$SB/bin" "$SB/etc/conf.d" "$SB/cache/metrics" "$SB/validate"
cat > "$SB/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in *--failed*) ;; is-active*) echo inactive; exit 3 ;; *) exit 0 ;; esac
plain=0; pat='*'; [[ "$*" == *--plain* ]] && plain=1; [[ "$*" == *'nftban*'* ]] && pat='nftban*'
while IFS='|' read -r u d; do
    # shellcheck disable=SC2053
    [[ -n "$u" && "$u" == $pat ]] || continue
    if (( plain )); then echo "$u loaded failed failed $d"; else echo "● $u loaded failed failed $d"; fi
done < "$FAILED_UNITS"
EOF
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/nft"; chmod 755 "$SB/bin/"*
printf 'COMMUNITY_STATS_ENABLED=yes\nCOMMUNITY_STATS_ID="00000000-0000-4000-8000-000000000001"\n' > "$SB/etc/conf.d/community_stats.conf"
export FAILED_UNITS="$SB/failed" PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_CACHE_DIR="$SB/cache" \
       NFTBAN_VALIDATE_DIR="$SB/validate" NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" NFTBAN_RUN_DIR="$SB" NFTBAN_COMMUNITY_CONF="$SB/etc/conf.d/community_stats.conf"
payload(){ bash -c 'C="$NFTBAN_COMMUNITY_CONF"; source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +eu; trap - ERR; NFTBAN_COMMUNITY_CONF="$C"; nftban_community_build_payload_v3' 2>/dev/null \
    | jq -c '[.. | objects | .failed_nftban_units_count? // empty][0]'; }
summary(){ bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_update_helpers.sh" >/dev/null 2>&1; set +eu; trap - ERR; _update_final_summary OK 1 2 3' 2>/dev/null | awk '/Failed units:/ {print $4}'; }
foreign='backup.service|copies files for nftban'
for c in "0||no failed unit" "0|$foreign|one foreign unit that mentions nftban" "2|$foreign"$'\n''nftband.service|NFTBan Daemon'$'\n''nftban-queue.service|NFTBan Task Queue|one foreign and two NFTBan units'; do
    want=${c%%|*}; name=${c##*|}; list=${c#*|}; list=${list%|*}
    printf '%s\n' "$list" > "$FAILED_UNITS"
    eq "$(payload)" "$want" "community payload: $name"
    eq "$(summary)" "$want" "update summary: $name"
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
