#!/usr/bin/env bash
# =============================================================================
# NFTBan - feed catalogue truth: retired ABUSECH_SSL, Feodo size, AbuseIPDB quota text (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="feeds_retired_upstream_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="FEED-ABUSECH-SSL-RETIRED-UPSTREAM-2025-01-03: the SSL blacklist URL answers with an empty 'deprecated on 2025-01-03' list, yet feeds.conf offered it (~3,000 IPs). Drives the real nftban_feeds_enable / nftban_feeds_select / nftban_feeds_status / nftban_feeds_status_json (functions extracted from the repo files, sandbox feeds.conf and nftban.conf.local, nftban-core stub): enabling ABUSECH_SSL is refused with the retirement date and nothing is written; 'all' and the protection category skip it (Skipped line) while the other feeds are still enabled; selecting only it fails; a host that selected it before sees 'Retired upstream on 2025-01-03' in feeds status and retired_upstream in the JSON (null for other feeds). FEED-ABUSECH-FEODO-NEAR-EMPTY-AND-STALE and DOC-ABUSEIPDB-FEEDS-CONF-SAYS-5-BLACKLIST-REQUESTS-ACCOUNT-SHOWS-10: the shipped install/config/feeds.conf no longer says '~5,000 IPs' for Feodo nor '5 blacklist requests/day', and states the 10/day per-account limit. Sandbox only; no network, no firewall change."
#
# meta:inventory.files="feeds_retired_upstream_v1240_test.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR,NFTBAN_FEEDS_CONFIG,NFTBAN_FEEDS_STORAGE_DIR"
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
CMD="$LIB/cli/cmd_feeds.sh"
CORE="$LIB/core/nftban_feeds.sh"
SHIPPED="$REPO/install/config/feeds.conf"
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
FEED_ABUSECH_SSL_URL="https://ssl.example.invalid/list"
FEED_ABUSECH_SSL_ENABLED="false"
FEED_ABUSECH_SSL_CATEGORY="protection"
FEED_SPAMHAUS_DROP_URL="https://drop.example.invalid/drop.txt"
FEED_SPAMHAUS_DROP_ENABLED="false"
FEED_SPAMHAUS_DROP_CATEGORY="protection"
EOF
printf 'NFTBAN_FEEDS_ENABLED="true"\n' > "$W/etc/nftban.conf"
: > "$W/etc/nftban.conf.local"
cat > "$W/lib/bin/nftban-core" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "feeds effective") echo '{"state":"OK","master":true,"enforced":["abusech_ssl"],"reasons":[],"texts":[]}' ;;
  "feeds status --json") echo '{"feeds":[]}' ;;
esac
exit 0
EOF
chmod 755 "$W/lib/bin/nftban-core"
export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_LIB_DIR="$W/lib" NFTBAN_FEEDS_CONFIG="$W/etc/feeds.conf" \
       NFTBAN_FEEDS_STORAGE_DIR="$W/data/feeds" W

pick(){ awk -v re="$2" '$0 ~ "^("re")\\(\\) \\{" {f=1} f {print} f && /^\}/ {f=0}' "$1"; }
fns="$(pick "$CORE" '_nftban_feeds_conf_value|nftban_feeds_get_property|nftban_feeds_property_source|nftban_feeds_discover_all|nftban_feeds_get_stats|_nftban_feeds_selection_readback|nftban_feeds_get_by_category|nftban_feeds_get_categories|nftban_feeds_retired_since|nftban_feeds_enable')
$(pick "$CMD" '_nftban_feeds_master_effective|_nftban_feeds_enforcement_text|nftban_feeds_status|nftban_feeds_status_json|_nftban_feeds_status_json|_nftban_feeds_refresh_long|nftban_feeds_select')"
# run [stub-snippet] fn args...: stubs for writes; the real readers.
run(){ local stub="$1"; shift
       bash -c 'nftban_feeds_log(){ :; }; json_output(){ printf "%s\n" "$2"; }
                nftban_feeds_set_property(){ echo "SET $*" >> "$W/writes"; }
                eval "$1"; eval "$2"; shift 2; "$@"' _ "$fns" "$stub" "$@" 2>&1; }

echo "=== enable a retired feed ==="
: > "$W/writes"
rc=0; out=$(run ':' nftban_feeds_enable ABUSECH_SSL) || rc=$?
[[ $rc -ne 0 ]] && ok "enable ABUSECH_SSL fails (rc $rc)" || no "enable of a retired feed succeeded" "$out"
[[ "$out" == *"retired by its provider on 2025-01-03"* ]] && ok "error names the retirement date" || no "message" "$out"
[[ ! -s "$W/writes" ]] && ok "nothing written" || no "selection written" "$(cat "$W/writes")"

echo "=== select: 'all' and the category skip it, others still enabled ==="
ENSTUB='nftban_feeds_enable(){ echo "ENABLE $1" >> "$W/enabled"; }'
: > "$W/enabled"
rc=0; out=$(printf 'all\n' | run "$ENSTUB" nftban_feeds_select) || rc=$?
grep -q 'ENABLE ABUSECH_SSL' "$W/enabled" && no "'all' enabled the retired feed" || ok "'all' skips ABUSECH_SSL"
grep -q 'ENABLE ABUSECH_FEODO' "$W/enabled" && grep -q 'ENABLE SPAMHAUS_DROP' "$W/enabled" && ok "the other feeds are enabled" || no "others" "$(cat "$W/enabled")"
[[ "$out" == *"Skipped: ABUSECH_SSL (retired by its provider on 2025-01-03"* && $rc -eq 0 ]] && ok "skip reported, rc 0" || no "skip line / rc=$rc" "$(grep -m1 Skipped <<<"$out")"
: > "$W/enabled"
out=$(printf 'protection\n' | run "$ENSTUB" nftban_feeds_select) || true
grep -q 'ENABLE ABUSECH_SSL' "$W/enabled" && no "category enabled the retired feed" || ok "category skips ABUSECH_SSL"
: > "$W/enabled"
idx=$(printf 'q\n' | run "$ENSTUB" nftban_feeds_select | sed -n 's/^ *\([0-9]\+\)\. .*ABUSECH_SSL.*/\1/p') || true
rc=0; out=$(printf '%s\n' "$idx" | run "$ENSTUB" nftban_feeds_select) || rc=$?
[[ -n "$idx" && $rc -ne 0 && ! -s "$W/enabled" ]] && ok "selecting only the retired feed (#$idx) fails, nothing enabled" || no "only-retired selection" "idx=$idx rc=$rc $(cat "$W/enabled")"

echo "=== status for a host that selected it before ==="
printf 'FEED_ABUSECH_SSL_ENABLED="true"\n' > "$W/etc/nftban.conf.local"
: > "$W/data/feeds/abusech_ssl.txt"
out=$(run ':' nftban_feeds_status)
grep -q 'Retired upstream on 2025-01-03: the list is empty and contributes nothing; remove it with: nftban feeds disable ABUSECH_SSL' <<<"$out" \
  && ok "status explains the prior selection" || no "status note" "$(grep -A3 ABUSECH_SSL <<<"$out")"
printf 'FEED_ABUSECH_SSL_ENABLED="true"\nFEED_ABUSECH_FEODO_ENABLED="true"\n' > "$W/etc/nftban.conf.local"
j=$(run ':' nftban_feeds_status_json true)
[[ "$(jq -r '.enabled_feeds[] | select(.name == "ABUSECH_SSL") | .retired_upstream' <<<"$j" 2>/dev/null)" == "2025-01-03" ]] && ok "JSON retired_upstream for ABUSECH_SSL" || no "json retired" "$j"
[[ "$(jq -r '.enabled_feeds[] | select(.name == "ABUSECH_FEODO") | .retired_upstream' <<<"$j" 2>/dev/null)" == "null" ]] && ok "JSON retired_upstream null for a live feed" || no "json feodo" "$j"

echo "=== shipped catalogue text ==="
grep -q '^FEED_ABUSECH_SSL_DESCRIPTION=".*RETIRED upstream 2025-01-03' "$SHIPPED" && ok "SSL description says retired" || no "SSL description" "$(grep '^FEED_ABUSECH_SSL_DESCRIPTION' "$SHIPPED")"
grep -q '^FEED_ABUSECH_SSL_SIZE="~3,000' "$SHIPPED" && no "SSL still advertised as ~3,000 IPs" || ok "SSL no longer advertised as ~3,000 IPs"
grep -q '^FEED_ABUSECH_FEODO_SIZE="~5,000' "$SHIPPED" && no "Feodo still advertised as ~5,000 IPs" || ok "Feodo no longer advertised as ~5,000 IPs"
grep -q '5 blacklist requests/day' "$SHIPPED" && no "AbuseIPDB comment still says 5 requests/day" || ok "no '5 blacklist requests/day'"
grep -q '10 blacklist requests/day' "$SHIPPED" && grep -q 'per AbuseIPDB' "$SHIPPED" && grep -q 'ACCOUNT and shared by every key' "$SHIPPED" \
  && ok "10/day, per account, shared by every key" || no "quota text" "$(grep -n -A4 'Free plan' "$SHIPPED")"
grep -q '^FEED_ABUSECH_SSL_URL=' "$SHIPPED" && grep -q '^FEED_ABUSECH_SSL_ENABLED="false"' "$SHIPPED" && ok "SSL keys still present (no conffile breakage)" || no "SSL keys removed"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
