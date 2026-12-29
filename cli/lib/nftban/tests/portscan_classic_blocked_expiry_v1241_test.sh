#!/usr/bin/env bash
# =============================================================================
# NFTBan - PortScan classic: a BLOCKED entry expires with its ban (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan-classic-blocked-expiry-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="portscan_classic_blocked_expiry_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="portscan-classic"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-PORTSCAN-CLASSIC-BLOCKED-STATE-NEVER-EXPIRES: the classic state recorded BLOCKED with a timestamp only and analyze_all skipped any BLOCKED address forever, so a repeat scanner was never banned again after a timed ban expired and progressive banning never applied. Asserts: skip only while the recorded ban is in force; re-ban after expiry with the progressive duration (capped at PROGRESSIVE_MAX); legacy ts-only entries use BAN_DEFAULT; load drops expired and malformed entries. Real functions extracted from nftban_portscan_classic.sh; ban IPC and clock stubbed; documentation-range IP; no traffic or firewall change."
# meta:inventory.files="cli/lib/nftban/core/nftban_portscan_classic.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
# In-memory unit test, reserved documentation IP, no traffic or firewall change.
SRC="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_portscan_classic.sh}"
IP=203.0.113.7
echo "=== portscan classic BLOCKED expiry ==="

funcs() {
    awk '/^(_nftban_portscan_classic_block_active|nftban_portscan_classic_save_state|nftban_portscan_classic_load_state|nftban_portscan_classic_analyze_all|nftban_portscan_classic_block_ip)\(\) \{/ { cap=1 }
         cap { print } cap && /^\}/ { cap=0 }' "$SRC"
}
FUNCS="$(funcs)"

# cycle <now> : one detection cycle in a fresh process, state persisted in $W/state.db.
# The scanner is always present with strobe evidence; prints the ban calls.
# The config variables are read by the eval'd functions.
# shellcheck disable=SC2034
cycle() {
    : > "$W/bans"
    ( set +e
      PORTSCAN_CLASSIC_STATE_FILE="$W/state.db"
      PORTSCAN_CLASSIC_MIN_PORTS=5
      PORTSCAN_CLASSIC_ACTION=block
      PORTSCAN_CLASSIC_BAN_STROBE=600
      PORTSCAN_CLASSIC_BAN_DEFAULT=1800
      PORTSCAN_CLASSIC_PROGRESSIVE_BAN=true
      PORTSCAN_CLASSIC_PROGRESSIVE_MULTIPLIER=2
      PORTSCAN_CLASSIC_PROGRESSIVE_MAX=86400
      FAKE_NOW="$1"
      declare -gA _PORTSCAN_CLASSIC_IP_PORTS=() _PORTSCAN_CLASSIC_IP_BLOCKED=() _PORTSCAN_CLASSIC_IP_BAN_COUNT=()
      _nftban_portscan_classic_log() { :; }
      nftban_timestamp_unix() { echo "$FAKE_NOW"; }
      nftban_portscan_classic_detect_scan_type() { echo strobe; }
      nftban_portscan_classic_handle_detection() { nftban_portscan_classic_block_ip "$1" "$2"; }
      nft_ipc_ban() { echo "BAN $1 $2" >> "$W/bans"; }
      # daemon check request: 0 banned, 1 not in any ban set, 2 no answer
      nft_ipc_check() { echo "CHECK $1" >> "$W/checks"; return "${CHECK_RC:-0}"; }
      # shellcheck source=/dev/null
      source "$LIB_DIR/lib/nft_writers.sh"
      eval "$FUNCS"
      nftban_portscan_classic_load_state
      _PORTSCAN_CLASSIC_IP_PORTS["$IP"]="9 13 17 19 37"
      nftban_portscan_classic_analyze_all
      nftban_portscan_classic_save_state ) >/dev/null 2>&1
    cat "$W/bans"
}
st() { grep -E "^$1\|$IP\|" "$W/state.db" 2>/dev/null | cut -d'|' -f3; }

r=$(cycle 1000)
[[ "$r" == "BAN $IP 600" && "$(st BLOCKED)" == "1000:600" ]] && ok "E1 first scan: banned 600 s; BLOCKED records ts:duration (1000:600)" || bad "E1: '$r' state '$(st BLOCKED)'"
r=$(cycle 1300)
[[ -z "$r" ]] && ok "E2 rescan while the ban is in force (t+300): skipped, no second ban" || bad "E2: '$r'"
r=$(cycle 1700)
[[ "$r" == "BAN $IP 1200" && "$(st BAN_COUNT)" == "2" ]] && ok "E3 rescan after the ban expired (t+700): banned again, progressive 600x2x1=1200, BAN_COUNT 2" || bad "E3: '$r' count '$(st BAN_COUNT)'"
r=$(cycle 2800)
[[ -z "$r" ]] && ok "E4 rescan inside the 1200 s ban (expires 2900): skipped" || bad "E4: '$r'"
r=$(cycle 2900)
[[ "$r" == "BAN $IP 2400" ]] && ok "E5 rescan exactly at expiry: banned, progressive 600x2x2=2400" || bad "E5: '$r'"
printf 'BLOCKED|%s|%s\nBAN_COUNT|%s|100\n' "$IP" "1000:600" "$IP" > "$W/state.db"
r=$(cycle 5000)
[[ "$r" == "BAN $IP 86400" ]] && ok "E6 progressive duration capped at PROGRESSIVE_MAX (86400)" || bad "E6: '$r'"

# Manual unban before expiry: the daemon check says "not banned" -> detection resumes.
printf 'BLOCKED|%s|1000:600\nBAN_COUNT|%s|1\n' "$IP" "$IP" > "$W/state.db"
r=$(CHECK_RC=1 cycle 1300)
[[ "$r" == "BAN $IP 1200" && "$(st BLOCKED)" == "1300:1200" ]] && ok "U1 manual unban inside the ban (check rc 1): banned again on rescan, progressive 1200" || bad "U1: '$r' state '$(st BLOCKED)'"
printf 'BLOCKED|%s|1000:600\n' "$IP" > "$W/state.db"
r=$(CHECK_RC=2 cycle 1300)
[[ -z "$r" && "$(st BLOCKED)" == "1000:600" ]] && ok "U2 daemon check unanswered (rc 2): entry kept, no duplicate ban" || bad "U2: '$r' state '$(st BLOCKED)'"
: > "$W/checks"; printf 'BLOCKED|%s|1000:600\nBLOCKED|198.51.100.11|1000:600\n' "$IP" > "$W/state.db"
r=$(CHECK_RC=0 cycle 1300)
[[ -z "$r" ]] && [[ "$(grep -c . "$W/checks")" == 1 ]] && grep -q "CHECK $IP" "$W/checks" \
    && ok "U3 still banned (rc 0): skipped; the daemon is asked only for the address with new evidence, not at load" \
    || bad "U3: '$r' checks: $(tr '\n' ' ' < "$W/checks")"

# Legacy entry (ts only, pre-v1.241): BAN_DEFAULT (1800) applies.
printf 'BLOCKED|%s|1000\n' "$IP" > "$W/state.db"
r=$(cycle 2000)
[[ -z "$r" && "$(st BLOCKED)" == "1000" ]] && ok "L1 legacy ts-only entry inside BAN_DEFAULT (t+1000): skipped, kept as is" || bad "L1: '$r' state '$(st BLOCKED)'"
r=$(cycle 2800)
[[ "$r" == "BAN $IP 600" && "$(st BLOCKED)" == "2800:600" ]] && ok "L2 legacy entry past BAN_DEFAULT (t+1800): banned again, rewritten as 2800:600" || bad "L2: '$r' state '$(st BLOCKED)'"

# Load drops expired and malformed entries (they are not saved again).
printf 'BLOCKED|198.51.100.9|100:60\nBLOCKED|198.51.100.10|junk\nBLOCKED|%s|9000:600\n' "$IP" > "$W/state.db"
r=$(cycle 9100)
if [[ -z "$r" ]] && ! grep -q '198.51.100.9|' "$W/state.db" && ! grep -q '198.51.100.10|' "$W/state.db" && [[ "$(st BLOCKED)" == "9000:600" ]]; then
    ok "P1 load drops an expired and a malformed entry; the active one stays and still suppresses"
else bad "P1: '$r' $(tr '\n' ' ' < "$W/state.db")"; fi

# Negative arm: the BLOCKED skip still holds for a real, active ban (no double ban on replay).
printf 'BLOCKED|%s|%s\n' "$IP" "4000:7200" > "$W/state.db"
r=$(cycle 4001)
[[ -z "$r" ]] && ok "N1 replayed batch one second after a ban: no second ban (v1.239 replay guard kept)" || bad "N1: '$r'"

echo "=== portscan_classic_blocked_expiry: PASS=$PASS FAIL=$FAIL ==="
(( FAIL == 0 ))
