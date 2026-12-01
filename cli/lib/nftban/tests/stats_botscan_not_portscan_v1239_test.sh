#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 BUG-STATS-BOTSCAN-BANS-COUNTED-AS-PORTSCAN
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="stats_botscan_not_portscan_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 BUG-STATS-BOTSCAN-BANS-COUNTED-AS-PORTSCAN. The stats source breakdown (nftban_stats_ban_sources, log path) and the email report (bans_portscan) classified bans.log SOURCE by /portscan|scan/, so botscan and botscan-campaign bans were counted as PortScan. One fixture bans.log (documentation IPs) with 2 portscan, 2 botscan and 1 botscan-campaign BANNED rows; PortScan must be 2 and the BotScan category 3 (botscan + botscan-*) on both surfaces. In-memory/hermetic: reserved documentation IPs, no traffic, no firewall change, no root."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,sed,grep,date"
# meta:inventory.files="cli/lib/nftban/core/nftban_stats_collect.sh,cli/lib/nftban/core/nftban_report_email.sh,install/share/nftban/templates/email/report_template.html"
# meta:inventory.binaries="bash,awk,sed,grep,date"
# meta:inventory.env_vars="NFTBAN_BAN_LOG"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="stats_botscan_not_portscan_v1239_test"
# meta:ta.owner="metrics"
# meta:ta.module="stats"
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
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
STATS_SRC="$REPO_ROOT/cli/lib/nftban/core/nftban_stats_collect.sh"
MAIL_SRC="$REPO_ROOT/cli/lib/nftban/core/nftban_report_email.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — got: $2}"; }

SBOX="$(mktemp -d)"; trap 'rm -rf "$SBOX"' EXIT

# Fixture: bans.log format DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS
# Documentation IPs only (RFC 5737). Expected PortScan = 2 (only the portscan rows),
# BotScan = 3 (2 botscan + 1 botscan-campaign).
TODAY="$(date +%Y-%m-%d)"
BANLOG="$SBOX/bans.log"
cat > "$BANLOG" <<EOF
${TODAY}|10:00:01|portscan|192.0.2.10|UNK|BANNED|ports|id1|3600|temp
${TODAY}|10:00:02|portscan|192.0.2.11|UNK|BANNED|ports|id2|3600|temp
${TODAY}|10:00:03|botscan|198.51.100.20|UNK|BANNED|404 flood|id3|3600|temp
${TODAY}|10:00:04|botscan|198.51.100.21|UNK|BANNED|404 flood|id4|3600|temp
${TODAY}|10:00:05|botscan-campaign|203.0.113.30|UNK|BANNED|campaign|id5|3600|temp
${TODAY}|10:00:06|portscan|192.0.2.10|UNK|UNBANNED|expired|id1|0|temp
EOF

echo "=== Arm 1: stats source breakdown (nftban_stats_ban_sources, bans.log path) ==="
export NFTBAN_BAN_LOG="$BANLOG"
# shellcheck disable=SC1090
source "$STATS_SRC" 2>/dev/null || true
if ! declare -f nftban_stats_ban_sources >/dev/null 2>&1; then
    no "nftban_stats_ban_sources loaded from subject"
else
    # Force the bans.log path: no unified cache, no local cache.
    nftban_stats_unified_available() { return 1; }
    nftban_stats_get_cache() { return 1; }
    nftban_stats_set_cache() { return 0; }
    nftban_feed_ips_total() { echo 0; }
    J="$(nftban_stats_ban_sources "1970-01-01" "$TODAY")"
    ps="$(sed -n 's/.*"portscan":\([0-9]*\).*/\1/p' <<<"$J")"
    if [[ "$ps" == "2" ]]; then ok "stats PortScan = 2 (portscan rows only)"; else no "stats PortScan = 2" "$J"; fi
    bs="$(sed -n 's/.*"botscan":\([0-9]*\).*/\1/p' <<<"$J")"
    if [[ "$bs" == "3" ]]; then ok "stats BotScan = 3 (botscan + botscan-campaign)"; else no "stats BotScan = 3" "$J"; fi
fi

echo "=== Arm 2: email report bans_portscan / bans_botscan (subject's own awk lines) ==="
# shellcheck disable=SC2034  # read by the eval'd subject lines
ban_log="$BANLOG" yesterday="$TODAY" tomorrow="9999-12-31"
email_count() { # var name -> evaluates the subject's "<var>=$(awk ...)" line, prints the value
    local v="$1" l
    l="$(grep -E "^[[:space:]]*${v}=\\\$\\(awk " "$MAIL_SRC" || true)"
    [[ -n "$l" ]] || { echo "absent"; return 0; }
    eval "$l"
    echo "${!v}"
}
got="$(email_count bans_portscan)"
if [[ "$got" == "2" ]]; then ok "email PortScan = 2 (portscan rows only)"; else no "email PortScan = 2" "$got"; fi
got="$(email_count bans_botscan)"
if [[ "$got" == "3" ]]; then ok "email BotScan = 3 (botscan + botscan-campaign)"; else no "email BotScan = 3" "$got"; fi
if grep -q '{{BOTSCAN_BANS}}' "$REPO_ROOT/install/share/nftban/templates/email/report_template.html" \
   && grep -q 'BOTSCAN_BANS' "$MAIL_SRC"; then
    ok "email template has the BotScan row and the generator fills it"
else
    no "email template BotScan row + substitution"
fi

echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
