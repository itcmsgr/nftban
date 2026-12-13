#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - benchmark is read-only and says NOT MEASURED
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="benchmark_readonly_not_measured_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 UX-BENCHMARK-BAN-LATENCY-NEVER-MEASURED-WRITES-LIVE-WHITELIST-NO-VERDICT (unsafe part). Sources the REAL cli/cmd_benchmark.sh with the daemon element writers (nft_ipc_add_element / nft_ipc_delete_element) replaced by recorders and nft / nft_ipc_status stubbed. Asserts: no target (all, nft, ipc, sets; text and --json) calls a set writer, also when the run is interrupted (SIGINT) or killed by a timeout mid-way, so there is nothing to clean up; a value that was not measured is JSON null and NOT MEASURED in the text with its reason (ban latency, add/delete, and status/list when every call failed), never a number or '0 ms'; a value that was measured is still a number; the JSON keys are unchanged apart from the new ipc.ban_latency_ms. The recorder is proven non-decorative by a declared-inversion call. In-memory/hermetic: stubs only, no daemon, no traffic, no firewall change."
#
# meta:input="Stubs for nft and the IPC helpers in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,jq,timeout"
# meta:inventory.files="cli/lib/nftban/cli/cmd_benchmark.sh,cli/lib/nftban/lib/cmd_common.sh"
# meta:inventory.binaries="bash,jq,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="benchmark_readonly_not_measured_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="benchmark"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$LIB/cli/cmd_benchmark.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
[[ -r "$SRC" && -r "$LIB/lib/cmd_common.sh" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/bench_ro.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/conf"
# nft stub: `list ruleset` succeeds unless $T/nft_fail exists (sleeps $T/nft_sleep s);
# `-j list sets` returns two sets.
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
[[ -f "$BT/nft_sleep" ]] && sleep "$(cat "$BT/nft_sleep")"
case "$*" in
  "list ruleset") [[ -f "$BT/nft_fail" ]] && exit 1; echo "table ip nftban {}"; exit 0 ;;
  "-j list sets") echo '{"nftables":[{"set":{"family":"ip","table":"nftban","name":"whitelist_ipv4"}},{"set":{"family":"ip","table":"nftban","name":"blacklist_ipv4","elem":["198.51.100.0/24"]}}]}'; exit 0 ;;
esac
exit 1
EOF
chmod +x "$T/bin/nft"

# bench <args...>: source the REAL command in a strict child and run it. The set
# writers are recorders: any call is appended to $T/writes.
bench() {
    env PATH="$T/bin:$PATH" BT="$T" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" bash -c '
        nft_ipc_add_element()    { echo "add $*" >> "$BT/writes"; return 0; }
        nft_ipc_delete_element() { echo "del $*" >> "$BT/writes"; return 0; }
        nft_ipc_status()         { [[ -f "$BT/ipc_fail" ]] && return 1; return 0; }
        source "$1" || exit 90
        shift
        nftban_cmd_benchmark "$@"
    ' _ "$SRC" "$@" 2>&1
}
writes() { [[ -s "$T/writes" ]] && wc -l < "$T/writes" || echo 0; }

echo "=== 0. the write recorder is not decorative (declared inversion) ==="
env BT="$T" bash -c 'nft_ipc_add_element() { echo "add $*" >> "$BT/writes"; }; nft_ipc_add_element "ip nftban" whitelist_ipv4 198.51.100.99'
[[ "$(writes)" == 1 ]] && ok "0a a set write IS recorded" || bad "0a recorder did not record"
rm -f "$T/writes"

echo "=== 1. no target writes a set ==="
for args in "all" "all --json" "nft" "nft --json" "ipc --json" "sets --json"; do
    rm -f "$T/writes"
    # shellcheck disable=SC2086  # args are intentionally split
    out=$(bench $args -n 3); rc=$?
    [[ "$(writes)" == 0 ]] && ok "1 '$args': no set write (rc=$rc)" || bad "1 '$args': $(cat "$T/writes" | head -2)"
done

echo "=== 2. JSON: not measured = null; measured = number; keys unchanged (+ipc.ban_latency_ms) ==="
j=$(bench all --json -n 3)
jq -e . >/dev/null 2>&1 <<<"$j" && ok "2a valid JSON" || bad "2a not JSON: $j"
[[ "$(jq -c '[.ipc.ban_latency_ms, .nft.add_element_ms, .nft.delete_element_ms]' <<<"$j")" == "[null,null,null]" ]] \
    && ok "2b ban/add/delete are null (not measured)" || bad "2b: $(jq -c '{ipc,nft}' <<<"$j")"
[[ "$(jq -r '[.ipc.status_latency_ms, .nft.list_ruleset_ms] | map(type) | join(",")' <<<"$j")" == "number,number" ]] \
    && ok "2c measured values are numbers" || bad "2c: $(jq -c '{ipc,nft}' <<<"$j")"
[[ "$(jq -c '[(.ipc|keys), (.nft|keys)]' <<<"$j")" == '[["ban_latency_ms","iterations","status_latency_ms","success"],["add_element_ms","delete_element_ms","list_ruleset_ms"]]' ]] \
    && ok "2d key set unchanged apart from ipc.ban_latency_ms" || bad "2d: $(jq -c '[(.ipc|keys), (.nft|keys)]' <<<"$j")"
touch "$T/nft_fail" "$T/ipc_fail"
j=$(bench all --json -n 2)
[[ "$(jq -c '[.ipc.status_latency_ms, .nft.list_ruleset_ms, .ipc.success]' <<<"$j")" == "[null,null,0]" ]] \
    && ok "2e every call failed: null, not 0 ms" || bad "2e: $(jq -c '{ipc,nft}' <<<"$j")"

echo "=== 3. text: NOT MEASURED with its reason, never 'N/A ms' or '0 ms' ==="
out=$(bench all -n 2)
grep -q "Ban latency:     NOT MEASURED (no isolated test set; live sets are never written)" <<<"$out" && ok "3a ban latency NOT MEASURED" || bad "3a: $(grep -i 'ban latency' <<<"$out")"
grep -q "Status latency:  NOT MEASURED (no successful daemon status call)" <<<"$out" && ok "3b failed status calls: NOT MEASURED" || bad "3b: $(grep -i 'status latency' <<<"$out")"
grep -q "List ruleset:    NOT MEASURED" <<<"$out" && ok "3c failed list: NOT MEASURED" || bad "3c"
grep -qE "N/A ms| 0 ms" <<<"$out" && bad "3d a number/N-A was printed for an unmeasured value: $(grep -E 'N/A ms| 0 ms' <<<"$out")" || ok "3d no 'N/A ms' / '0 ms'"
out=$(bench nft -n 2)
grep -q "Add element:     NOT MEASURED" <<<"$out" && grep -q "Delete element:  NOT MEASURED" <<<"$out" && ok "3e nft target: add/delete NOT MEASURED" || bad "3e: $out"
out=$(bench ipc -n 2)
grep -q "Ban latency:     NOT MEASURED" <<<"$out" && ok "3g ipc target (text) prints its report" || bad "3g: $out"
out=$(bench sets)
grep -q "ip nftban blacklist_ipv4: 1 elements" <<<"$out" && ! grep -q '^{' <<<"$out" && ok "3h sets target (text): report shown, no JSON leaked" || bad "3h: $out"
rm -f "$T/nft_fail" "$T/ipc_fail"
out=$(bench all -n 2)
grep -qE "List ruleset:    [0-9]+ ms \(avg\)" <<<"$out" && ok "3f measured list is a number" || bad "3f: $(grep -i 'list ruleset' <<<"$out")"

echo "=== 4. interrupt (SIGINT) and timeout (SIGTERM) mid-run leave nothing behind ==="
echo 0.2 > "$T/nft_sleep"
for sig in INT TERM; do
    rm -f "$T/writes"
    timeout -s "$sig" 1 env PATH="$T/bin:$PATH" BT="$T" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" bash -c '
        nft_ipc_add_element()    { echo "add $*" >> "$BT/writes"; }
        nft_ipc_delete_element() { echo "del $*" >> "$BT/writes"; }
        nft_ipc_status() { return 0; }
        source "$1"; nftban_cmd_benchmark all -n 100' _ "$SRC" >/dev/null 2>&1; rc=$?
    [[ $rc -eq 124 ]] && ok "4 SIG$sig fired mid-run (rc=124)" || bad "4 SIG$sig did not interrupt the run: rc=$rc"
    [[ "$(writes)" == 0 ]] && ok "4 SIG$sig mid-run: no set write, nothing to clean up" || bad "4 SIG$sig: $(cat "$T/writes")"
done
rm -f "$T/nft_sleep"

echo "=== 5. the code carries no live-set writer ==="
grep -nE 'nft_ipc_(add|delete)_element|whitelist_ipv4|blacklist_' "$SRC" | grep -v '^\s*[0-9]*:\s*#' >/dev/null \
    && bad "5a a set writer or live set name is still in code: $(grep -nE 'nft_ipc_(add|delete)_element|whitelist_ipv4|blacklist_' "$SRC" | grep -v ':\s*#')" \
    || ok "5a no set writer / live set name outside comments"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
