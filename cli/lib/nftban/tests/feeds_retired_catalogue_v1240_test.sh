#!/usr/bin/env bash
# =============================================================================
# NFTBan - feeds status: provider list date beside our last refresh (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="feeds_retired_catalogue_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="FEED-ABUSECH-FEODO-NEAR-EMPTY-AND-STALE: nftban feeds status prints 'Provider list date' (the provider's own date, from provider_generated_at of the refresh record) beside 'Last successful refresh'. Drives the real nftban_feeds_status (functions extracted from the repo files, sandbox config, nftban-core stub). The v1.240 retired-label checks for ABUSECH_SSL moved to feeds_removed_catalogue_v1240_test.sh (the feed left the catalogue). Sandbox only; no network, no firewall change."
#
# meta:inventory.files="feeds_retired_catalogue_v1240_test.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR,NFTBAN_FEEDS_CONFIG,NFTBAN_FEEDS_STORAGE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="feeds_retired_catalogue_v1240_test"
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
CMD="$LIB/cli/cmd_feeds.sh"
CORE="$LIB/core/nftban_feeds.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc" "$W/data/feeds" "$W/lib/bin"
cat > "$W/etc/feeds.conf" <<'EOF'
FEED_ABUSECH_FEODO_URL="https://feodo.example.invalid/list"
FEED_ABUSECH_FEODO_ENABLED="false"
FEED_ABUSECH_FEODO_CATEGORY="protection"
FEED_ABUSECH_FEODO_DESCRIPTION="Abuse.ch Feodo - Botnet C&C servers"
FEED_ABUSECH_FEODO_SIZE="few IPs"
EOF
printf 'NFTBAN_FEEDS_ENABLED="true"\n' > "$W/etc/nftban.conf"
printf 'FEED_ABUSECH_FEODO_ENABLED="true"\n' > "$W/etc/nftban.conf.local"
printf '192.0.2.10\n198.51.100.20\n' > "$W/data/feeds/abusech_feodo.txt"
cat > "$W/lib/bin/nftban-core" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "feeds effective") echo '{"state":"OK","master":true,"enforced":["abusech_feodo"],"reasons":[],"texts":[]}' ;;
  "feeds status --json") echo '{"feeds":[{"feed":"abusech_feodo","last_success_at":"2026-12-06T03:20:00Z","provider_generated_at":"2026-03-04 14:28:39 UTC","next_update_text":"2026-12-07 03:20 UTC"}]}' ;;
esac
exit 0
EOF
chmod 755 "$W/lib/bin/nftban-core"
export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_LIB_DIR="$W/lib" NFTBAN_FEEDS_CONFIG="$W/etc/feeds.conf" \
       NFTBAN_FEEDS_STORAGE_DIR="$W/data/feeds" W

pick(){ awk -v re="$2" '$0 ~ "^("re")\\(\\) \\{" {f=1} f {print} f && /^\}/ {f=0}' "$1"; }
fns="$(pick "$CORE" '_nftban_feeds_conf_value|nftban_feeds_get_property|nftban_feeds_property_source|nftban_feeds_discover_all|nftban_feeds_get_stats|nftban_feeds_get_by_category|nftban_feeds_get_categories|nftban_feeds_removed_in')
$(pick "$CMD" '_nftban_feeds_master_effective|_nftban_feeds_enforcement_text|_nftban_feeds_removed_present|nftban_feeds_status|_nftban_feeds_status_json|_nftban_feeds_refresh_long')"
run(){ bash -c 'nftban_feeds_log(){ :; }; json_output(){ printf "%s\n" "$2"; }
                nftban_feeds_set_property(){ :; }; nftban_feeds_enable(){ :; }
                eval "$1"; shift; "$@"' _ "$fns" "$@" 2>&1; }

echo "=== feeds status: provider list date beside our refresh ==="
out=$(run nftban_feeds_status)
blk=$(grep -A4 'ABUSECH_FEODO' <<<"$out" || true)
grep -q 'Last successful refresh: 2026-12-06 03:20 UTC' <<<"$blk" && ok "our last successful refresh" || no "refresh line" "$blk"
grep -q "Provider list date:      2026-03-04 14:28:39 UTC (the provider's own date for this list)" <<<"$blk" && ok "provider list date line" || no "provider line" "$blk"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
