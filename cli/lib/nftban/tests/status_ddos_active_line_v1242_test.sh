#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: status prints DDoS Active only when the DDoS verdict is ACTIVE
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_ddos_active_line_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_ddos_active_line_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
# meta:description="BUG-STATUS-DDOS-ACTIVE-PRINTED-FROM-SWITCH-ONLY. The Detection Modes block of nftban status printed 'DDoS: Active (connection rate limiting + SYN flood protection)' from the configuration switch alone, under a DDoS row that said FAILED or UNKNOWN. Runs the REAL _status_section_protection, _status_verdict_validator_lines and _status_verdict_pick from cli/cmd_status.sh on validator documents: active, kernel objects missing, enforcement not read, daemon stopped, a module finding, switched off. Checks that the row and the block say the same. NFTBAN_TEST_SUBJECT can point at another copy of cmd_status.sh. Fixtures only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

SRC="${NFTBAN_TEST_SUBJECT:-$LIB/cli/cmd_status.sh}"
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
sed -n '/^_status_section_protection() {/,/^}/p; /^_status_verdict_pick() {/,/^}/p; /^_status_verdict_next_row() {/,/^}/p; /^_status_verdict_validator_lines() {/,/^}/p; /^_status_verdict_plain_words() {/,/^}/p' "$SRC" > "$W/f.sh"
grep -q '^_status_section_protection' "$W/f.sh" && grep -q '^_status_verdict_validator_lines' "$W/f.sh" \
    || { echo "PRECONDITION_MISSING: functions in $SRC" >&2; exit 1; }
# Args: ddos module JSON, findings JSON. Prints the DDoS lines of the section.
run() {
    jq -nc --argjson d "$1" --argjson f "${2:-[]}" '{modules:{ddos:$d,portscan:{config:"disabled"},loginmon:{config:"disabled"},botguard:{config:"disabled"}},findings:$f}' > "$W/v.json"
    env -i PATH="$PATH" HOME="$W" NFTBAN_CONFIG_DIR="$W/none" NFTBAN_LIB_DIR="$W/none" bash -c '
        source "$1"; _NFTBAN_VALIDATOR_CACHE="$(cat "$2")"; suricata_eve_ok=false
        _unit_is_active() { return 1; }
        _status_section_protection 0 "$(_status_verdict_validator_lines "$_NFTBAN_VALIDATOR_CACHE")"' _ "$W/f.sh" "$W/v.json" 2>/dev/null | grep -E '^ +DDoS'
}
on='"config":"enabled"'
o="$(run "{$on,\"structural\":\"present\",\"runtime\":\"running\",\"effective\":\"idle\"}")"
[[ "$o" == *"DDoS................ ACTIVE"*"    DDoS: Active (connection rate limiting + SYN flood protection)"* ]] && ok "A1 verdict ACTIVE: the Active line is printed" || bad "A1 $o"
# Args: LABEL STATE JSON [FINDINGS]
not_active() {
    local o; o="$(run "$3" "${4:-[]}")"
    [[ "$o" == *"DDoS................ $2 "* ]] || { bad "$1: the row is not $2: $o"; return; }
    if grep -q 'DDoS: Active' <<<"$o"; then bad "$1: row $2, but the block says Active"; return; fi
    grep -qE "^    DDoS: $2: .+ nftban ddos status" <<<"$o" && ok "$1: row and block say $2" || bad "$1: $o"
}
not_active "F1 kernel objects missing" FAILED "{$on,\"structural\":\"missing\",\"runtime\":\"running\",\"effective\":\"idle\"}"
not_active "F2 daemon stopped" FAILED "{$on,\"structural\":\"present\",\"runtime\":\"stopped\",\"effective\":\"idle\"}"
not_active "U1 enforcement not read" UNKNOWN "{$on,\"structural\":\"present\",\"runtime\":\"running\"}"
not_active "D1 a finding of the module" DEGRADED "{$on,\"structural\":\"present\",\"runtime\":\"running\",\"effective\":\"idle\"}" '[{"code":"VAL-MODULE-001","severity":"warn","message":"ddos: one family without a chain"}]'
o="$(run '{"config":"disabled"}')"
[[ "$o" == *"DISABLED"* && "$o" != *"DDoS:"* ]] && ok "O1 switched off: no line in the block" || bad "O1 $o"
echo "=== status_ddos_active_line_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
