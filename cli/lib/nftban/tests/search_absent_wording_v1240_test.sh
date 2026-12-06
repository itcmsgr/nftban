#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban search: an absent address never prints "found in" (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="search_absent_wording_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-SEARCH-NOT-FOUND-WORDING-MATCHES-FOUND-IN: cmd_search.sh _display_results for an address in no set printed 'Not found in nftables sets:', so a reader doing grep -i 'found in' got a false hit. Drives the real _display_results with a not-found result (reserved documentation IPs, in-memory, no nft call) and asserts the text has no 'found in' and says 'Absent from nftables sets:'; a found address still prints 'Found in nftables sets:'. The port branch heading is checked in the source."
#
# meta:inventory.files="search_absent_wording_v1240_test.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="search_absent_wording_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="search"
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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"; export NFTBAN_LIB_DIR
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
NFTBAN_CONFIG_DIR="$tmp/etc"; export NFTBAN_CONFIG_DIR; mkdir -p "$NFTBAN_CONFIG_DIR"
NFTBAN_LOG_DIR="$tmp/log"; export NFTBAN_LOG_DIR
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_search.sh"
set +e +u; trap - ERR
mkdir -p "$tmp/bin"; printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/nft"; chmod 755 "$tmp/bin/nft"
PATH="$tmp/bin:$PATH"; export PATH

# v1.240: NOT_FOUND is the verdict after every set was read; an empty result is no verdict
# (search_ban_status_unavailable_v1240_test.sh).
out=$(_display_results "203.0.113.9" "NOT_FOUND" "" 2>&1)
grep -q "STATUS: NOT BANNED" <<< "$out" || fail "absent: status line missing: $out"
n=$(grep -ci "found in" <<< "$out") || true
[[ "${n:-0}" -eq 0 ]] || fail "absent address output contains 'found in' ($n line(s)): $(grep -i 'found in' <<< "$out")"
grep -q "Absent from nftables sets:" <<< "$out" || fail "absent: heading missing"
pass "absent address: no 'found in' text"

out=$(_display_results "198.51.100.7" $'FOUND\nnftban:whitelist' "" 2>&1)
grep -q "Found in nftables sets:" <<< "$out" || fail "found address lost its heading: $out"
pass "found address keeps 'Found in nftables sets:'"

grep -q 'echo "Not found in' "$NFTBAN_LIB_DIR/cli/cmd_search.sh" && fail "cmd_search.sh still prints 'Not found in'"
pass "no 'Not found in' heading left in cmd_search.sh (port branch included)"
echo "ALL PASS"
