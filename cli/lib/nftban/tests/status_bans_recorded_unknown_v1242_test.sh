#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: BotScan Bans recorded is UNKNOWN without evidence
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_bans_recorded_unknown_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_bans_recorded_unknown_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="STATUS-BANS-RECORDED. nftband creates the ban record with the first ban, and v1.241 moved it to another directory. A missing or unreadable record is UNKNOWN with the reason, an older record is named, an existing empty record is None, a filled one is Yes. Real cmd_status.sh in a sandbox."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
umask 022
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT; chmod 755 "$W"   # as root the subject reads as another account
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/forward.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs"
printf '#!/bin/sh\nexit 0\n' > "$W/stubs/systemctl"; printf '#!/bin/sh\nexit 1\n' > "$W/stubs/nft"; chmod 755 "$W/stubs/"*
mkdir -p "$W/etc/conf.d/botscan"
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
mode() { printf 'BOTSCAN_ENABLED="true"\nBOTSCAN_ACTION_MODE="%s"\n' "$1" > "$W/etc/conf.d/botscan/main.conf"; }
row() { box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR; nft() { return 1; }; nftban_nft_count_set() { echo 0; }; _status_section_protection 1' | sed -n 's/^    Bans recorded\.* //p'; }
NEW="$W/data/state/botscan_ban_evidence.jsonl"; OLD="$W/data/botguard/botscan_ban_evidence.jsonl"
mode ban
is "A no record at all" "$(row)" "UNKNOWN — there is no ban record yet (it starts with the first BotScan ban)"
echo '{"ip":"192.0.2.10"}' > "$OLD"
is "B only the record from before v1.241" "$(row)" "UNKNOWN — no ban record since the update to v1.241; the older record is $OLD"
: > "$NEW"
is "C an existing empty record" "$(row)" "None recorded — normal when no attack has needed a ban"
echo '{"ip":"192.0.2.10"}' > "$NEW"
is "D a filled record" "$(row)" "Yes — BotScan bans are on record"
if [[ $EUID -ne 0 ]]; then
    : > "$NEW"; chmod 000 "$NEW"
    is "E the record cannot be read" "$(row)" "UNKNOWN — this account cannot read the ban record ($NEW)"
    chmod 600 "$NEW"; chmod 000 "$W/data/state"
    is "F its directory cannot be entered" "$(row)" "UNKNOWN — this account cannot read the ban record ($NEW)"
    chmod 700 "$W/data/state"
else echo "  [SKIP] E F: root can read everything"; fi
mode alert; is "G alert mode has no row" "$(row)" ""

echo "=== status_bans_recorded_unknown_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
