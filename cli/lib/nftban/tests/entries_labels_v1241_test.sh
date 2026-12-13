#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 CI-A008: set-entry counts are labelled entries, not IPs
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="entries-labels-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="entries_labels_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-ux"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="30"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="CI-A008 / COUNT-MECH-INDEPENDENT-PARSERS-DISAGREE (v1.241, wording only). Counts of kernel set or feed-file entries were labelled as IP counts (Total IPs, Blocked IPs (live), IPs Blocked, IPv4 addresses from, feed table IPs) although a prefix or range counts once. Static checks on the shipped text: list summary, feeds stats, stats FIREWALL block and summary line, flush confirm, report e-mail template and stats e-mail feed table say entries; the old labels are gone; data and metric names are unchanged (feeds JSON total_ips, template placeholders {{BLOCKED_IPS}} / {{WHITELIST_COUNT}}). Run against the v1.240 tree the label checks FAIL (negative control)."
# meta:inventory.files="cli/lib/nftban/cli/cmd_list.sh,cli/lib/nftban/cli/cmd_feeds.sh,cli/lib/nftban/core/nftban_stats_format.sh,cli/lib/nftban/cli/cmd_flush.sh,install/share/nftban/templates/email/report_template.html,install/share/nftban/templates/mail/stats_email.html"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
has()  { grep -qF -- "$2" "$ROOT/$1" && ok "$1: '$2'" || bad "$1 lacks '$2'"; }
lacks() { grep -qF -- "$2" "$ROOT/$1" && bad "$1 still has '$2'" || ok "$1: no '$2'"; }
C=cli/lib/nftban

echo "[1] entry labels"
has   $C/cli/cmd_list.sh 'Entries: ${#all_ips[*]} (a prefix or range counts once)'
lacks $C/cli/cmd_list.sh 'Total IPs:'
has   $C/cli/cmd_feeds.sh 'Total entries:  $total_ips'
lacks $C/cli/cmd_feeds.sh '"  Total IPs:'
has   $C/core/nftban_stats_format.sh '"Ban entries (live).."'
has   $C/core/nftban_stats_format.sh '"Whitelist entries..."'
lacks $C/core/nftban_stats_format.sh '"Blocked IPs (live).."'
lacks $C/core/nftban_stats_format.sh 'IPs blocked in firewall'
has   $C/cli/cmd_flush.sh 'IPv4 entries from $target'
lacks $C/cli/cmd_flush.sh 'IPv4 addresses from $target'
has   install/share/nftban/templates/email/report_template.html '>Ban entries</div>'
has   install/share/nftban/templates/email/report_template.html '>Whitelist entries</div>'
lacks install/share/nftban/templates/email/report_template.html '>IPs Blocked</div>'
has   install/share/nftban/templates/mail/stats_email.html '<th>Entries</th>'

echo "[2] data and metric names unchanged"
has $C/cli/cmd_feeds.sh 'total_ips: $total_ips'
has install/share/nftban/templates/email/report_template.html '{{BLOCKED_IPS}}'
has install/share/nftban/templates/email/report_template.html '{{WHITELIST_COUNT}}'

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
