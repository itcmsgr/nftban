#!/usr/bin/env bash
# =============================================================================
# NFTBan - L2c+L2d guard: transition fail-open counter wiring + BotGuard chain name
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="fw_l2cd_transition_counter_botguard_chain_test"
# meta:type="test"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-07-06"
# meta:description="Guards the L2c+L2d shell fixes. L2c: the firewall rebuild wires the existing transition-health blacklist-empty fail-open counter (fth_note_blacklist_empty) — fires only when the blacklist held bans before the rebuild but is empty after restore; also unit-tests the _fw_count_dump_elems element counter (multiline-safe). L2d: the BotGuard rebuild check uses the real chain name (http_bot_guard / BOTGUARD_NFT_CHAIN), not the nonexistent botguard_filter. Hermetic: greps the shipped source + extracts one function; no host/nft/IPC/daemon."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="fw_l2cd_transition_counter_botguard_chain_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-transition-counter"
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
IFS=$'\n\t'

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
FW="$REPO_ROOT/cli/lib/nftban/cli/cmd_firewall.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
[[ -f "$FW" ]] || { echo "FATAL: $FW not found" >&2; exit 2; }

# ---- L2d: BotGuard chain-name drift ----
grep -qE 'nft list chain ip nftban botguard_filter' "$FW" \
  && no "L2d: stale botguard_filter chain check still present" \
  || ok "L2d: stale botguard_filter chain check removed"
grep -qE 'BOTGUARD_NFT_CHAIN:-http_bot_guard' "$FW" \
  && ok "L2d: BotGuard check uses real chain (BOTGUARD_NFT_CHAIN:-http_bot_guard)" \
  || no "L2d: real BotGuard chain name not referenced in rebuild check"

# ---- L2c: fail-open counter wiring ----
grep -qE 'fth_note_blacklist_empty "\$_bl_note"' "$FW" \
  && ok "L2c: fth_note_blacklist_empty wired into rebuild" \
  || no "L2c: fth_note_blacklist_empty not called from rebuild"
# fires only on had-bans-before AND empty-after (not 'currently empty')
grep -qE '\$_bl_before" -gt 0 && "\$_rs_total" -eq 0' "$FW" \
  && ok "L2c: guard is (before>0 && restored==0) — harm-keyed, not 'currently empty'" \
  || no "L2c: fail-open condition not (before>0 && restored==0)"

# v1.241 row 1289 A1: a set whose snapshot dump failed (.unread) is UNKNOWN, never counted as 0,
# and an UNKNOWN before-count with an empty blacklist after is recorded (not suppressed).
grep -qF 'if [[ -e "$_dump.unread" ]]; then' "$FW" \
  && ok "L2c: a failed snapshot dump is not counted as 0 (.unread -> UNKNOWN)" \
  || no "L2c: snapshot dump failure still counted as 0 elements"
grep -qE '"\$_bl_unknown" -gt 0 && "\$_rs_total" -eq 0' "$FW" && grep -qF '_bl_note="unknown"' "$FW" \
  && ok "L2c: UNKNOWN before + empty after is recorded as CRITICAL" \
  || no "L2c: UNKNOWN before-count still suppresses the empty-after CRITICAL"

# ---- L2c: _fw_count_dump_elems correctness (extract + run) ----
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
FN="$WORK/fn.sh"
awk '/^_fw_count_dump_elems\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$FW" > "$FN"
grep -q '_fw_count_dump_elems()' "$FN" && ok "extracted _fw_count_dump_elems()" || no "could not extract _fw_count_dump_elems()"
# shellcheck source=/dev/null
source "$FN"

# cnt <label> <expected> <printf-body> — count the dumped elements block and assert.
cnt() { local lbl="$1" exp="$2" body="$3" got; printf '%b' "$body" > "$WORK/c.nft"; got=$(_fw_count_dump_elems "$WORK/c.nft"); [[ "$got" == "$exp" ]] && ok "count: $lbl = $exp" || no "count: $lbl" "got=$got want=$exp"; }

# IPv4
cnt "IPv4 host single-line x3"   3 'elements = { 1.2.3.4, 5.6.7.8, 9.9.9.9 }'
cnt "IPv4 wrapped/multiline x3"  3 'elements = { 1.2.3.4 timeout 1h expires 59m,\n\t5.6.7.8 timeout 2h expires 1h,\n\t9.9.9.9 timeout 30m expires 5m }'
cnt "IPv4 CIDR/interval x1"      1 'elements = { 10.0.0.0/8 }'
# IPv6 (was the coverage gap)
cnt "IPv6 host x2"               2 'elements = { 2001:db8::1, 2001:db8::2 }'
cnt "IPv6 CIDR/interval x2"      2 'elements = { 2001:db8::/32, fe80::/10 }'
cnt "IPv6 timeout+expires x2"    2 'elements = { 2001:db8::1 timeout 1h expires 55m,\n\tfd00::5 timeout 30m expires 12m }'
cnt "IPv6 range (dash) x1"       1 'elements = { 2001:db8::1-2001:db8::ff }'
cnt "mixed v4+v6 x3"             3 'elements = { 1.2.3.4, 2001:db8::1, 10.0.0.0/8 }'
# empty / missing
cnt "empty braces { }"          0 'elements = { }'
cnt "empty braces {}"           0 'elements = {}'
cnt "no elements block"         0 'type ipv4_addr\n\tflags interval,timeout'
[[ "$(_fw_count_dump_elems "$WORK/does_not_exist.nft")" == "0" ]] && ok "count: missing file = 0" || no "count: missing file"
# hardening: comments (may hold commas) + trailing comma must not inflate the count
cnt "comment with comma x1"     1 'elements = { 1.2.3.4 comment "a,b,c" }'
cnt "comment no comma x1"       1 'elements = { 1.2.3.4 comment "loginmon" }'
cnt "timed elem + comment x2"   2 'elements = { 1.2.3.4 timeout 1h expires 5m comment "x,y", 5.6.7.8 }'
cnt "trailing comma tolerated"  2 'elements = { 1.2.3.4, 5.6.7.8, }'

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
