#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban search: "NOT BANNED" only after the kernel sets were read (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="search_ban_status_unavailable_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="CLI audit 2026-12-06 priority 1: with the same input `check 192.0.2.1` said it could not read the kernel sets while `search 192.0.2.1` printed 'STATUS: NOT BANNED' with exit 0, because `nft get element` exits 1 both for an absent element and for an unreadable set. Drives the real nftban_cmd_search (text and --json) against PATH-stub nft binaries that reproduce the nftables 1.0.9 shapes read in a throwaway netns: no nft at all, 'Operation not permitted (you must be root)' on read, missing table/set, readable sets with the element absent (ENOENT), the element present, a readable set whose lookup fails with another error, and a prefix against a hash set ('flags interval'). Asserts NOT BANNED + exit 0 only for the readable-and-absent cases, 'Current ban status: unavailable — <cause>' + exit 3 + ban_status=unavailable otherwise, and BANNED for a present element. In-memory test, reserved documentation IPs, no traffic or firewall change."
#
# meta:inventory.files="search_ban_status_unavailable_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="search_ban_status_unavailable_v1240_test"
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
NFTBAN_LOG_DIR="$tmp/log"; export NFTBAN_LOG_DIR; mkdir -p "$NFTBAN_LOG_DIR"
NFTBAN_DATA_DIR="$tmp/data"; export NFTBAN_DATA_DIR; mkdir -p "$NFTBAN_DATA_DIR"
NFTBAN_NO_BANNER=1; export NFTBAN_NO_BANNER
NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT=1; export NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_search.sh"
set +e +u; trap - ERR
BASE_PATH="/usr/bin:/bin"

# mkstub <mode>: an nft stub for one scenario (shapes from nftables 1.0.9).
mkstub() {
    rm -rf "${tmp:?}/bin"; mkdir -p "$tmp/bin"
    case "$1" in
        none) return 0 ;;
        eperm) cat > "$tmp/bin/nft" <<'EOF'
#!/bin/bash
echo "Operation not permitted (you must be root)" >&2
echo "netlink: Error: cache initialization failed: Operation not permitted" >&2
exit 1
EOF
            ;;
        notable) cat > "$tmp/bin/nft" <<'EOF'
#!/bin/bash
echo "Error: No such file or directory" >&2
echo "list set ip nftban whitelist_ipv4" >&2
exit 1
EOF
            ;;
        absent|present|lookuperr|hashprefix|campaign|campaignerr) cat > "$tmp/bin/nft" <<EOF
#!/bin/bash
mode='$1'
if [[ "\$1" == "-t" && "\$2" == "list" ]]; then exit 0; fi
if [[ "\$1" == "get" ]]; then
    set_name="\$5"
    case "\$mode" in
        present) [[ "\$set_name" == blacklist_manual_* ]] && { echo "table ip nftban { }"; exit 0; } ;;
        lookuperr) [[ "\$set_name" == blacklist_ipv* ]] && { echo "netlink: Error: Could not receive: Message too long" >&2; exit 1; } ;;
        campaign) [[ "\$set_name" == campaign_prefix_ipv4 ]] && { echo "table ip nftban { }"; exit 0; } ;;
        campaignerr) [[ "\$set_name" == campaign_prefix_ipv4 ]] && { echo "netlink: Error: Could not receive: Message too long" >&2; exit 1; } ;;
        hashprefix) [[ "\$set_name" == blacklist_manual_* ]] && { echo "Error: You must add 'flags interval' to your set declaration if you want to add prefix elements" >&2; exit 1; } ;;
    esac
    echo "Error: Could not process rule: No such file or directory" >&2
    echo "get element ip nftban \$set_name { x }" >&2
    exit 1
fi
exit 0
EOF
            ;;
    esac
    chmod 0755 "$tmp/bin/nft"
}

# search <ip> [--json] -> sets OUT and RC
search() {
    RC=0
    OUT=$(PATH="$tmp/bin:$BASE_PATH" nftban_cmd_search "$@" --no-interactive 2>&1) || RC=$?
}

expect_unavailable() {
    local label="$1" cause_re="$2" ip="${3:-192.0.2.1}"
    search "$ip"
    [[ "$RC" -eq 3 ]] || fail "$label: exit $RC, want 3: $OUT"
    grep -q "NOT BANNED" <<< "$OUT" && fail "$label: printed NOT BANNED without a kernel read: $OUT"
    grep -q "Current ban status: unavailable — " <<< "$OUT" || fail "$label: no 'Current ban status: unavailable — ' line: $OUT"
    grep -Eq "$cause_re" <<< "$OUT" || fail "$label: cause not shown (want /$cause_re/): $OUT"
    grep -q "Quick Actions" <<< "$OUT" && fail "$label: quick actions offered without a verdict"
    RC=0; OUT=$(PATH="$tmp/bin:$BASE_PATH" nftban_cmd_search "$ip" --json 2>/dev/null) || RC=$?
    [[ "$RC" -eq 3 ]] || fail "$label --json: exit $RC, want 3"
    [[ "$(jq -r '.data.ban_status' <<< "$OUT")" == "unavailable" ]] || fail "$label --json: ban_status is not unavailable: $OUT"
    [[ -n "$(jq -r '.data.ban_status_cause // empty' <<< "$OUT")" ]] || fail "$label --json: no ban_status_cause: $OUT"
    pass "$label: unavailable, cause shown, exit 3 (text and --json)"
}

expect_not_banned() {
    local label="$1" ip="${2:-192.0.2.1}"
    search "$ip"
    [[ "$RC" -eq 0 ]] || fail "$label: exit $RC, want 0: $OUT"
    grep -q "STATUS: NOT BANNED" <<< "$OUT" || fail "$label: no NOT BANNED after a successful read: $OUT"
    grep -q "unavailable" <<< "$OUT" && grep -q "Current ban status" <<< "$OUT" && fail "$label: unavailable printed after a successful read"
    RC=0; OUT=$(PATH="$tmp/bin:$BASE_PATH" nftban_cmd_search "$ip" --json 2>/dev/null) || RC=$?
    [[ "$RC" -eq 0 && "$(jq -r '.data.ban_status' <<< "$OUT")" == "not_banned" ]] || fail "$label --json: rc=$RC ban_status=$(jq -r '.data.ban_status' <<< "$OUT")"
    pass "$label: NOT BANNED only after reading every set, exit 0 (text and --json)"
}

# 1. the audit case: no nft binary at all
mkstub none
if PATH="$tmp/bin:$BASE_PATH" command -v nft >/dev/null 2>&1; then
    echo "SKIP: no-nft case (an nft binary is on $BASE_PATH on this host)"
else
    expect_unavailable "no nft binary" "nft command not found"
fi
# 2. non-root: the kernel refuses the read
mkstub eperm;      expect_unavailable "nft read refused (non-root)" "Operation not permitted"
# 3. table/set missing
mkstub notable;    expect_unavailable "set missing" "No such file or directory"
# 4. readable sets, lookup fails with a different error
mkstub lookuperr;  expect_unavailable "lookup error on a readable set" "Message too long"
# 5. readable sets, address absent everywhere (IPv4 and IPv6)
mkstub absent;     expect_not_banned "readable, absent (IPv4)"
expect_not_banned "readable, absent (IPv6)" "2001:db8::7"
search 192.0.2.1
grep -q "blacklist_manual_ipv4" <<< "$OUT" || fail "absent list does not name the sets that were read: $OUT"
# 6. a prefix against the hash set: the set cannot hold it -> absent, not an error
mkstub hashprefix; expect_not_banned "prefix vs hash set" "198.51.100.0/24"
# 7. present in the manual blacklist
mkstub present
search 203.0.113.9
[[ "$RC" -eq 0 ]] || fail "present: exit $RC"
grep -q "STATUS: BANNED" <<< "$OUT" || fail "present: not BANNED: $OUT"
RC=0; OUT=$(PATH="$tmp/bin:$BASE_PATH" nftban_cmd_search 203.0.113.9 --json 2>/dev/null) || RC=$?
[[ "$(jq -r '.data.ban_status' <<< "$OUT")" == "banned" ]] || fail "present --json: ban_status=$(jq -r '.data.ban_status' <<< "$OUT")"
pass "present: BANNED (text and --json)"
# 8. v1.241: inside a BotScan campaign range: blocked on HTTP/HTTPS only, never plain NOT BANNED
for mode in campaign campaignerr; do
    want_text="BLOCKED on HTTP/HTTPS ports only"; want_json=true
    [[ "$mode" == campaignerr ]] && { want_text="could not be read"; want_json=null; }
    mkstub "$mode"; search 192.0.2.1
    [[ "$RC" -eq 0 ]] || fail "$mode: exit $RC: $OUT"
    grep -q "STATUS: .*$want_text" <<< "$OUT" || fail "$mode: no '$want_text': $OUT"
    grep -q "STATUS: NOT BANNED" <<< "$OUT" && fail "$mode: printed NOT BANNED: $OUT"
    OUT=$(PATH="$tmp/bin:$BASE_PATH" nftban_cmd_search 192.0.2.1 --json 2>/dev/null)
    [[ "$(jq -c '.data | [has("http_campaign_block"), .http_campaign_block, .ban_status]' <<< "$OUT")" == "[true,$want_json,\"not_banned\"]" ]] || fail "$mode --json: $OUT"
done
mkstub campaign; expect_not_banned "IPv6 has no campaign set" "2001:db8::7"
pass "campaign range: named, text and --json"
echo "ALL PASS"
