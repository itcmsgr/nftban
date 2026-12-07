#!/usr/bin/env bash
# =============================================================================
# NFTBan - feed catalogue text: ABUSECH_SSL gone, Feodo size, AbuseIPDB quota text (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="feeds_retired_upstream_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="Shipped install/config/feeds.conf text (v1.240). FEED-ABUSECH-SSL-RETIRED-UPSTREAM-2025-01-03: ABUSECH_SSL is no longer in the shipped catalogue (removed in v1.240; the behaviour for hosts that still select it is in feeds_removed_catalogue_v1240_test.sh). FEED-ABUSECH-FEODO-NEAR-EMPTY-AND-STALE and DOC-ABUSEIPDB-FEEDS-CONF-SAYS-5-BLACKLIST-REQUESTS-ACCOUNT-SHOWS-10: the shipped feeds.conf no longer says '~5,000 IPs' for Feodo nor '5 blacklist requests/day', and states the 10/day per-account limit. File read only; no network, no firewall change."
#
# meta:inventory.files="feeds_retired_upstream_v1240_test.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files="install/config/feeds.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="feeds_retired_upstream_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="feeds"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$TEST_DIR/.." && pwd)"
REPO="$(cd "$LIB/../../.." && pwd)"
SHIPPED="$REPO/install/config/feeds.conf"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== shipped catalogue text ==="
grep -q '^FEED_ABUSECH_SSL_' "$SHIPPED" && no "ABUSECH_SSL still in the shipped catalogue" || ok "ABUSECH_SSL removed from the shipped catalogue (v1.240)"
grep -q '^FEED_ABUSECH_FEODO_SIZE="~5,000' "$SHIPPED" && no "Feodo still advertised as ~5,000 IPs" || ok "Feodo no longer advertised as ~5,000 IPs"
grep -q '5 blacklist requests/day' "$SHIPPED" && no "AbuseIPDB comment still says 5 requests/day" || ok "no '5 blacklist requests/day'"
grep -q '10 blacklist requests/day' "$SHIPPED" && grep -q 'AbuseIPDB ACCOUNT and shared by every key' "$SHIPPED" \
  && ok "10/day, per account, shared by every key" || no "quota text" "$(grep -n -A4 'Free plan' "$SHIPPED")"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
