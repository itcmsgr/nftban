#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (botguard): space-separated input under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="botguard_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), botguard. `nftban botguard list` runs under the CLI IFS=$'\n\t' (no space). The REAL _nftban_botguard_list (extracted from cli/cmd_botguard.sh) iterated `for set_name in $sets` over a space-separated literal, so --set=all queried ONE set named 'http_bot_suspect http_bot_pending ...' (JSON: one entry). A: text mode with --set=all queries the 6 IPv4 and 6 IPv6 sets by name (stub nft records calls); J: JSON mode lists 6 entries; S: --set=ban queries exactly http_bot_ban and http_bot_ban6. Stub nft on PATH; no kernel or firewall access."
# meta:input="cli/lib/nftban/cli/cmd_botguard.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="botguard_ifs_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="botguard"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
SRC="$LIBDIR/cli/cmd_botguard.sh"
awk '/^_nftban_botguard_list\(\) \{/{c=1} c{print} c&&/^}$/{exit}' "$SRC" > "$W/fn.sh"
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/nft.calls"\nexit 1\n' "$W" > "$W/bin/nft"; chmod +x "$W/bin/nft"
run() { # run <args...> : the real function under the CLI IFS; nft calls in $W/nft.calls
    rm -f "$W/nft.calls"
    env PATH="$W/bin:$PATH" FN="$W/fn.sh" bash -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        cmd_error() { echo "ERR $*"; }
        source "$FN"; _nftban_botguard_list "$@"' _ "$@" 2>&1
}
if [[ ! -s "$W/fn.sh" ]]; then no "_nftban_botguard_list not found in cmd_botguard.sh"; else
echo "=== A. text mode, --set=all ==="
run --set=all false >/dev/null
want="list set ip nftban http_bot_suspect
list set ip6 nftban http_bot_suspect6
list set ip nftban http_bot_pending
list set ip6 nftban http_bot_pending6
list set ip nftban http_bot_allow
list set ip6 nftban http_bot_allow6
list set ip nftban http_bot_grey
list set ip6 nftban http_bot_grey6
list set ip nftban http_bot_ban
list set ip6 nftban http_bot_ban6
list set ip nftban http_bot_emergency
list set ip6 nftban http_bot_emergency6"
got=$(cat "$W/nft.calls" 2>/dev/null)
[[ "$got" == "$want" ]] && ok "12 set queries, one per set and family" || no "text --set=all queries" "[$(tr '\n' '|' <<<"$got")]"
echo "=== J. JSON mode, --set=all ==="
out=$(run --set=all true)
n=$(grep -o '"name":"[a-z_]*"' <<<"$out" | wc -l)
[[ "$n" -eq 6 && "$out" == '{"sets":[{"name":"http_bot_suspect",'* ]] && ok "6 JSON entries" || no "JSON entries" "[$out]"
echo "=== S. single set ==="
run --set=ban false >/dev/null
got=$(cat "$W/nft.calls" 2>/dev/null)
[[ "$got" == "list set ip nftban http_bot_ban"$'\n'"list set ip6 nftban http_bot_ban6" ]] && ok "(negative) --set=ban queries only http_bot_ban/6" || no "single set" "[$(tr '\n' '|' <<<"$got")]"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
