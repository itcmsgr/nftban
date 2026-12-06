#!/usr/bin/env bash
# =============================================================================
# NFTBan - BotGuard explain keeps its time budget and says when it ran out (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botguard_explain_timeout_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="BUG-SEARCH-BOTGUARD-EXPLAIN-EXCEEDS-2S-TIMEOUT: NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT bounded only the socat step inside nft_ipc_request; the firewall-authority check before it walked the kernel lock table in a bash loop (here-string per line), so nftban search waited 3.6-7.3 s on busy hosts. T1 a request slower than the budget (stub nft_ipc_request that sleeps 6 s) returns within budget + 1 s with state timed_out, and its sleeping child is stopped. T2 search's render says 'timed out' with the budget, never a partial answer and never 'safe'. T3 the emulate note says 'timed out' too. T4 a fast answer is unchanged (all fields rendered, one jq). T5 an invalid budget falls back to 2 s. T6 _nftban_installer_lock_held finds a held FLOCK at the end of a 200000-line lock table within 3 s and refuses non-matching PID/inode/type. Stubbed IPC and temp files only, reserved documentation IPs, no daemon, no traffic or firewall change."
#
# meta:inventory.files="botguard_explain_timeout_v1240_test.sh"
# meta:inventory.binaries="bash,jq,awk"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT,NFTBAN_PROC_LOCKS"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="botguard_explain_timeout_v1240_test"
# meta:ta.owner="botguard"
# meta:ta.module="botguard-explain-client"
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
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not present"; exit 0; }

# Source ONLY the explain client so the stub nft_ipc_request below controls the IPC step.
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/lib/nftban_botguard_explain.sh"
set +e; trap - ERR
export NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT

STUB_DELAY=0
MARK="$tmp/slow-child-finished"
nft_ipc_request() {
    if [[ "$STUB_DELAY" != 0 ]]; then
        # A child that outlives the budget: it must be stopped, not left to finish.
        sleep "$STUB_DELAY"; : > "$MARK"
    fi
    printf '%s' '{"success":true,"data":{"ip":"192.0.2.7","family":"ipv4","request_class":"scanner","state":"blocked_temporarily","temporary":true,"present":true,"reason":"batch_signal:ban","evidence_summary":"404 flood","ttl_remaining_ms":3600000,"first_seen":"2026-12-06T10:00:00Z","cache_available":true,"durable_authority":"not_evaluated","source":"botguard_decision_cache"}}'
}
ms() { local t="$EPOCHREALTIME"; echo $(( 10#${t%.*} * 1000 + 10#${t#*.} / 1000 )); }

# --- T1: slower than the budget -> back within budget + 1 s, state timed_out --------------
NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT=1; STUB_DELAY=6
t0=$(ms); j=$(nftban_botguard_explain_json 192.0.2.7); t1=$(ms)
(( t1 - t0 < 2000 )) || fail "T1 explain took $(( t1 - t0 )) ms with a 1 s budget"
[[ "$(jq -r '.state' <<< "$j")" == "timed_out" ]] || fail "T1 state must be timed_out: $j"
[[ "$(jq -r '.cache_available' <<< "$j")" == "false" ]] || fail "T1 cache_available must be false: $j"
[[ "$(jq -r '.timeout_seconds' <<< "$j")" == "1" ]] || fail "T1 timeout_seconds must be 1: $j"
pass "T1 slow request: back in $(( t1 - t0 )) ms (budget 1 s), state timed_out"

# --- T2: search render says timed out, nothing partial, never safe ------------------------
t0=$(ms); out=$(nftban_botguard_explain_render 192.0.2.7); t1=$(ms)
(( t1 - t0 < 2000 )) || fail "T2 render took $(( t1 - t0 )) ms with a 1 s budget"
grep -qF "no answer within 1 s (explain timed out" <<< "$out" || fail "T2 timed-out line missing: $out"
grep -qF "does NOT imply this IP is safe" <<< "$out" || fail "T2 safety line missing: $out"
if grep -qE "State:|Reason:|blocked_temporarily" <<< "$out"; then fail "T2 partial answer printed: $out"; fi
pass "T2 search render: 'no answer within 1 s (explain timed out ...)', no partial fields"

# --- T3: emulate note says timed out ------------------------------------------------------
out=$(nftban_botguard_explain_emulate_note 192.0.2.7)
grep -qF "no answer within 1 s (explain timed out" <<< "$out" || fail "T3 emulate note: $out"
pass "T3 emulate note: timed out stated"

# The stopped child must not finish its work after the budget (it was killed, not orphaned).
[[ ! -e "$MARK" ]] || fail "T1-T3 the slow child ran to completion"
pass "T1-T3 the slow IPC child was stopped"

# --- T4: a fast answer is unchanged ---------------------------------------------------------
STUB_DELAY=0; NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT=2
out=$(nftban_botguard_explain_render 192.0.2.7)
for want in "State:             blocked_temporarily (temporary)" "Request class:     scanner" \
            "Family:            ipv4" "Reason:            batch_signal:ban" "Evidence:          404 flood" \
            "TTL remaining:     3600000 ms" "First seen:        2026-12-06T10:00:00Z" \
            "Durable authority: not_evaluated"; do
    grep -qF "$want" <<< "$out" || fail "T4 missing '$want': $out"
done
if grep -qE "Last seen:|Expires at:" <<< "$out"; then fail "T4 empty fields must not be printed: $out"; fi
pass "T4 fast answer: every field rendered as before"

# --- T5: an invalid budget falls back to 2 s -------------------------------------------------
NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT="abc"; STUB_DELAY=6
t0=$(ms); j=$(nftban_botguard_explain_json 192.0.2.7); t1=$(ms)
(( t1 - t0 < 3000 )) || fail "T5 invalid budget: $(( t1 - t0 )) ms"
[[ "$(jq -r '.timeout_seconds' <<< "$j")" == "2" ]] || fail "T5 fallback budget must be 2: $j"
pass "T5 invalid budget -> 2 s"

# --- T6: the installer-lock probe is one bounded pass ---------------------------------------
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/lib/service_control.sh" >/dev/null 2>&1 || true
set +e; trap - ERR
declare -F _nftban_installer_lock_held >/dev/null || fail "T6 _nftban_installer_lock_held not defined"
sd="$tmp/state"; mkdir -p "$sd"; echo 4242 > "$sd/installer.lock"
ino=$(stat -c %i "$sd/installer.lock")
L="$tmp/locks"
awk 'BEGIN { for (i = 1; i <= 200000; i++) printf "%d: POSIX  ADVISORY  WRITE %d fd:00:%d 0 EOF\n", i, 100000 + i, 300000 + i }' > "$L"
echo "200001: FLOCK  ADVISORY  WRITE 4242 fd:00:${ino} 0 EOF" >> "$L"
export NFTBAN_PROC_LOCKS="$L"
t0=$(ms); _nftban_installer_lock_held "$sd"; rc=$?; t1=$(ms)
(( rc == 0 )) || fail "T6 held lock at the end of the table not found"
(( t1 - t0 < 3000 )) || fail "T6 200001-line lock table took $(( t1 - t0 )) ms"
pass "T6 held FLOCK found in $(( t1 - t0 )) ms over 200001 lock lines"
printf '1: FLOCK  ADVISORY  WRITE 4243 fd:00:%s 0 EOF\n2: POSIX  ADVISORY  WRITE 4242 fd:00:%s 0 EOF\n3: FLOCK  ADVISORY  WRITE 4242 fd:00:%s9 0 EOF\n4: -> FLOCK  ADVISORY  WRITE 4242 fd:00:%s 0 EOF\n' "$ino" "$ino" "$ino" "$ino" > "$L"
_nftban_installer_lock_held "$sd" && fail "T6 other PID / POSIX lock / other inode / waiting lock must not count"
pass "T6 other PID, POSIX type, other inode and a waiting (->) lock are not the installer lock"
echo "ALL PASS"
