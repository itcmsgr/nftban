#!/usr/bin/env bash
# =============================================================================
# NFTBan - three feeds removed from the catalogue: ABUSECH_SSL, FIREHOL_PROXIES, FIREHOL_ANONYMOUS (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="feeds_removed_catalogue_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="Owner decision 2026-12-06 (v1.240): ABUSECH_SSL (retired by its provider 2025-01-03), FIREHOL_PROXIES and FIREHOL_ANONYMOUS (~3.0 M entries, never reached the kernel on any host profile) leave the feed catalogue. Drives the real nftban_feeds_discover_all / nftban_feeds_list / nftban_feeds_select / nftban_feeds_enable / nftban_feeds_status / nftban_feeds_status_json (functions extracted from the repo files) on a sandbox whose feeds.conf was kept from an older release (still defines the three) and whose nftban.conf.local still selects two of them, with an old firehol_proxies snapshot on disk: the catalogue (discovery, list text and --json, select menu, 'all', the anonymity category) no longer offers them; enabling one is refused with 'removed from the feed catalogue in v1.240' and nothing is written (also against the shipped feeds.conf, which no longer defines them); the selection is ignored (not in the enabled list) and feeds status (text and JSON removed_from_catalogue) says 'removed from catalogue in v1.240'; the old snapshot is left on disk. The shipped install/config/feeds.conf has no key of the three. Sandbox only; documentation IPs; no network, no firewall change."
#
# meta:inventory.files="feeds_removed_catalogue_v1240_test.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR,NFTBAN_FEEDS_CONFIG,NFTBAN_FEEDS_STORAGE_DIR"
# meta:inventory.config_files="install/config/feeds.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="feeds_removed_catalogue_v1240_test"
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
CMD="$LIB/cli/cmd_feeds.sh"
CORE="$LIB/core/nftban_feeds.sh"
SHIPPED="$REPO/install/config/feeds.conf"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
RM_RE='ABUSECH_SSL|FIREHOL_PROXIES|FIREHOL_ANONYMOUS'

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc" "$W/data/feeds" "$W/lib/bin"
# feeds.conf kept from an older release: still defines the three removed feeds
cat > "$W/etc/feeds.conf" <<'EOF'
FEED_ABUSECH_FEODO_URL="https://feodo.example.invalid/list"
FEED_ABUSECH_FEODO_ENABLED="false"
FEED_ABUSECH_FEODO_CATEGORY="protection"
FEED_ABUSECH_SSL_URL="https://ssl.example.invalid/list"
FEED_ABUSECH_SSL_ENABLED="false"
FEED_ABUSECH_SSL_CATEGORY="protection"
FEED_ABUSECH_SSL_SIZE="~3,000 IPs"
FEED_SPAMHAUS_DROP_URL="https://drop.example.invalid/drop.txt"
FEED_SPAMHAUS_DROP_ENABLED="false"
FEED_SPAMHAUS_DROP_CATEGORY="protection"
FEED_TOR_EXITS_URL="https://tor.example.invalid/tor.txt"
FEED_TOR_EXITS_ENABLED="false"
FEED_TOR_EXITS_CATEGORY="anonymity"
FEED_FIREHOL_PROXIES_URL="https://proxies.example.invalid/p.netset"
FEED_FIREHOL_PROXIES_ENABLED="false"
FEED_FIREHOL_PROXIES_CATEGORY="anonymity"
FEED_FIREHOL_PROXIES_SIZE="~1,350,000 IPs"
FEED_FIREHOL_ANONYMOUS_URL="https://anon.example.invalid/a.netset"
FEED_FIREHOL_ANONYMOUS_ENABLED="false"
FEED_FIREHOL_ANONYMOUS_CATEGORY="anonymity"
EOF
printf 'NFTBAN_FEEDS_ENABLED="true"\n' > "$W/etc/nftban.conf"
cat > "$W/lib/bin/nftban-core" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "feeds effective") echo '{"state":"CONSISTENT","master":true,"enforced":["spamhaus_drop"],"removed":["firehol_proxies"],"reasons":[],"texts":[]}' ;;
  "feeds status --json") echo '{"feeds":[]}' ;;
esac
exit 0
EOF
chmod 755 "$W/lib/bin/nftban-core"
export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_LIB_DIR="$W/lib" NFTBAN_FEEDS_CONFIG="$W/etc/feeds.conf" \
       NFTBAN_FEEDS_STORAGE_DIR="$W/data/feeds" W

pick(){ awk -v re="$2" '$0 ~ "^("re")\\(\\) \\{" {f=1} f {print} f && /^\}/ {f=0}' "$1"; }
fns="$(pick "$CORE" '_nftban_feeds_conf_value|nftban_feeds_get_property|nftban_feeds_property_source|nftban_feeds_discover_all|nftban_feeds_list_enabled|nftban_feeds_get_stats|_nftban_feeds_selection_readback|nftban_feeds_get_by_category|nftban_feeds_get_categories|nftban_feeds_removed_in|nftban_feeds_removed_why|nftban_feeds_enable')
$(pick "$CMD" '_nftban_feeds_master_effective|_nftban_feeds_enforcement_text|_nftban_feeds_removed_present|_nftban_feeds_removed_json|nftban_feeds_status|nftban_feeds_status_json|nftban_feeds_list|_nftban_feeds_status_json|_nftban_feeds_refresh_short|_nftban_feeds_refresh_long|nftban_feeds_select')"
run(){ local stub="$1"; shift
       bash -c 'nftban_feeds_log(){ :; }; json_output(){ printf "%s\n" "$2"; }
                nftban_feeds_set_property(){ echo "SET $*" >> "$W/writes"; }
                eval "$1"; eval "$2"; shift 2; "$@"' _ "$fns" "$stub" "$@" 2>&1; }

# host state: two removed feeds still selected, an old snapshot of one on disk
printf 'FEED_FIREHOL_PROXIES_ENABLED="true"\nFEED_ABUSECH_SSL_ENABLED="true"\nFEED_SPAMHAUS_DROP_ENABLED="true"\n' > "$W/etc/nftban.conf.local"
printf '192.0.2.10\n198.51.100.0/24\n' > "$W/data/feeds/firehol_proxies.txt"
printf '203.0.113.0/24\n' > "$W/data/feeds/spamhaus_drop.txt"
SNAP_SHA=$(sha256sum "$W/data/feeds/firehol_proxies.txt")

echo "=== catalogue ==="
out=$(run ':' nftban_feeds_discover_all)
[[ ! "$out" =~ $RM_RE ]] && [[ "$out" == *SPAMHAUS_DROP* && "$out" == *TOR_EXITS* ]] && ok "discovery: removed feeds absent, others present" || no "discovery" "$out"
out=$(run ':' nftban_feeds_list)
[[ ! "$out" =~ $RM_RE ]] && [[ "$out" == *TOR_EXITS* ]] && ok "feeds list (text) does not offer them" || no "list text" "$out"
j=$(run ':' nftban_feeds_list --json)
[[ "$(jq -r '[.feeds[].name] | join(" ")' <<<"$j")" =~ $RM_RE ]] && no "feeds list --json still lists one" "$j" || ok "feeds list --json does not list them"
out=$(printf 'q\n' | run ':' nftban_feeds_select)
[[ ! "$out" =~ $RM_RE ]] && ok "select menu does not offer them" || no "menu" "$out"
ENSTUB='nftban_feeds_enable(){ echo "ENABLE $1" >> "$W/enabled"; }'
: > "$W/enabled"; printf 'all\n' | run "$ENSTUB" nftban_feeds_select >/dev/null || true
en=$(cat "$W/enabled")
[[ ! "$en" =~ $RM_RE ]] && [[ "$en" == *"ENABLE ABUSECH_FEODO"* && "$en" == *"ENABLE TOR_EXITS"* ]] && ok "'all' enables only catalogue feeds" || no "'all'" "$en"
: > "$W/enabled"; printf 'anonymity\n' | run "$ENSTUB" nftban_feeds_select >/dev/null || true
en=$(cat "$W/enabled")
[[ "$en" == "ENABLE TOR_EXITS" ]] && ok "anonymity category = TOR_EXITS only" || no "anonymity" "$en"

echo "=== enable is refused ==="
for f in FIREHOL_PROXIES firehol_anonymous ABUSECH_SSL; do
  : > "$W/writes"; rc=0; out=$(run ':' nftban_feeds_enable "$f") || rc=$?
  case "${f^^}" in ABUSECH_SSL) why="retired upstream 2025-01-03" ;; *) why="exceeds the supported capacity of this version (the upstream list is still active)" ;; esac
  [[ $rc -ne 0 && "$out" == *"${f^^} was removed from the feed catalogue in v1.240: $why; not enabled"* && ! -s "$W/writes" ]] \
    && ok "enable $f refused, nothing written" || no "enable $f rc=$rc" "$out $(cat "$W/writes")"
done
# with the shipped feeds.conf (no definition at all) the answer is the same, not "not found"
: > "$W/writes"; rc=0; out=$(NFTBAN_FEEDS_CONFIG="$SHIPPED" run ':' nftban_feeds_enable FIREHOL_PROXIES) || rc=$?
[[ $rc -ne 0 && "$out" == *"removed from the feed catalogue in v1.240"* ]] && ok "shipped feeds.conf: same refusal" || no "shipped refusal rc=$rc" "$out"

echo "=== a host selection is ignored and reported ==="
out=$(run ':' nftban_feeds_list_enabled)
[[ ! "$out" =~ $RM_RE ]] && [[ "$out" == *SPAMHAUS_DROP* ]] && ok "enabled list ignores the removed selections" || no "enabled" "$out"
out=$(run ':' nftban_feeds_status)
[[ "$out" == *"FIREHOL_PROXIES"*"removed from catalogue in v1.240: exceeds the supported capacity of this version (the upstream list is still active); the selection is ignored; nothing is downloaded or loaded"* ]] && ok "status text: FIREHOL_PROXIES removed" || no "status proxies" "$out"
[[ "$out" == *"Old snapshot not loaded; remove it with: nftban feeds disable FIREHOL_PROXIES"* ]] && ok "status text: old snapshot not loaded" || no "status snapshot" "$out"
[[ "$out" == *"ABUSECH_SSL"*"removed from catalogue in v1.240: retired upstream 2025-01-03"*"Clear the selection with: nftban feeds disable ABUSECH_SSL"* ]] && ok "status text: ABUSECH_SSL removed" || no "status ssl" "$out"
[[ "$out" == *"FIREHOL_ANONYMOUS"* ]] && no "an unselected removed feed without snapshot is shown" || ok "unselected removed feed not shown"
j=$(run ':' nftban_feeds_status_json true)
jq -e '.removed_from_catalogue | length == 2' <<<"$j" >/dev/null \
  && jq -e '.removed_from_catalogue[] | select(.name == "FIREHOL_PROXIES") | .removed_in == "v1.240" and .selected and .snapshot_on_disk' <<<"$j" >/dev/null \
  && jq -e '.removed_from_catalogue[] | select(.name == "ABUSECH_SSL") | .selected and (.snapshot_on_disk | not) and .reason == "removed in v1.240: retired upstream 2025-01-03"' <<<"$j" >/dev/null \
  && jq -e '.removed_from_catalogue[] | select(.name == "FIREHOL_PROXIES") | .reason == "removed in v1.240: exceeds the supported capacity of this version (the upstream list is still active)"' <<<"$j" >/dev/null \
  && ok "status JSON removed_from_catalogue" || no "json removed" "$j"
[[ "$(jq -r '[.enabled_feeds[].name] | join(" ")' <<<"$j")" =~ $RM_RE ]] && no "JSON enabled_feeds lists a removed feed" || ok "JSON enabled_feeds without removed feeds"
[[ "$(sha256sum "$W/data/feeds/firehol_proxies.txt")" == "$SNAP_SHA" ]] && ok "old snapshot left on disk, unchanged" || no "snapshot touched"

echo "=== shipped catalogue ==="
keys=$(grep -cE "^FEED_(${RM_RE})_" "$SHIPPED" || true)
[[ "$keys" == "0" ]] && ok "shipped feeds.conf has no key of the three" || no "shipped keys" "$keys"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
