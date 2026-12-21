#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status Threat Feeds line follows the master switch and enforcement
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_threat_feeds_switch_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 BUG-STATUS-THREAT-FEEDS-ACTIVE-COUNTS-SELECTED-WHILE-SWITCH-OFF. Extracts the REAL _status_threat_feeds_line helper from cli/cmd_status.sh and runs it in a strict child shell (set -Eeuo pipefail, IFS newline/tab) over nftban-core feeds status --json fixtures. Negative arm: master switch off with 3 selected feeds prints "master switch off" with 0 enforced, never 'Active'. Master on: enforced of selected, plus pending sync / pending removal / unknown counts; no feed selected prints the list/enable hint. Empty, unparseable or incomplete documents and a missing master value say so in the detail (v1.241 U16: the row state word is the status --json verdict, not this helper). Static: the status call site prints the helper text and the old 'N Active' file-count line is gone. In-memory/hermetic: fixtures only, no traffic, no firewall change."
#
# meta:input="feeds status JSON fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sed,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,sed,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_threat_feeds_switch_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
SRC="$(cd "$SCRIPT_DIR/.." && pwd)/cli/cmd_status.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "PRECONDITION_MISSING: jq" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_feeds.XXXXXX")"; trap 'rm -rf "$T"' EXIT
sed -n '/^# THREAT FEEDS LINE/,/^}/p' "$SRC" > "$T/helper.sh"
grep -q '^_status_threat_feeds_line() {' "$T/helper.sh" || { echo "PRECONDITION_MISSING: _status_threat_feeds_line in $SRC" >&2; exit 1; }

line() {
    bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; _status_threat_feeds_line "$2"' _ "$T/helper.sh" "$1" 2>&1
}
# doc <master> <feed:enabled:enforcement>...
doc() {
    local m="$1" f n e x sep=""; shift
    printf '{"master":%s,"worst_state":"fresh","attention":[],"feeds":[' "$m"
    for f in "$@"; do
        IFS=: read -r n e x <<<"$f"
        printf '%s{"feed":"%s","enabled":%s,"enforcement":"%s"}' "$sep" "$n" "$e" "$x"; sep=","
    done
    printf ']}\n'
}

echo "=== negative arm: master switch off, 3 selected ==="
out=$(line "$(doc false a:true:not_enforced b:true:not_enforced c:true:not_enforced d:false:not_enforced)")
[[ "${out%%|*}" == "master switch off; 3 selected, 0 enforced" ]] && ok "N1 ${out%%|*}" || bad "N1 '$out'"
[[ "$out" != *Active* ]] && ok "N2 never 'Active' while the switch is off" || bad "N2 says Active"
[[ "${out#*|}" == *"nftban feeds enable"* ]] && ok "N3 hint names the switch command" || bad "N3 hint '${out#*|}'"
out=$(line "$(doc false a:false:pending_removal b:true:not_enforced)")
[[ "${out%%|*}" == "master switch off; 1 selected, 0 enforced, 1 pending removal" ]] && ok "N4 ${out%%|*}" || bad "N4 '$out'"

echo "=== master switch on ==="
out=$(line "$(doc true a:true:enforced b:true:enforced c:true:enforced)")
[[ "$out" == "master switch on; 3 of 3 selected enforced|" ]] && ok "P1 ${out%%|*}" || bad "P1 '$out'"
out=$(line "$(doc true a:true:enforced b:true:enforced c:true:pending_sync)")
[[ "${out%%|*}" == "master switch on; 2 of 3 selected enforced, 1 pending sync" ]] && ok "P2 ${out%%|*}" || bad "P2 '$out'"
out=$(line "$(doc true a:true:enforced b:true:unknown)")
[[ "${out%%|*}" == "master switch on; 1 of 2 selected enforced, 1 unknown" ]] && ok "P3 ${out%%|*}" || bad "P3 '$out'"
out=$(line "$(doc true a:false:not_enforced)")
[[ "${out%%|*}" == "master switch on, no feed selected" && "${out#*|}" == *"nftban feeds list"* ]] && ok "P4 no feed selected + list hint" || bad "P4 '$out'"

echo "=== unreadable: the detail says so (the row state is the verdict) ==="
out=$(line "")
[[ "${out%%|*}" == "feeds status could not be read" ]] && ok "U1 empty document" || bad "U1 '$out'"
out=$(line "not json")
[[ "${out%%|*}" == "feeds status could not be read" ]] && ok "U2 unparseable document" || bad "U2 '$out'"
out=$(line '{"feeds":[{"feed":"a","enabled":true,"enforcement":"enforced"}]}')
[[ "${out%%|*}" == "master switch not reported" ]] && ok "U3 master missing" || bad "U3 '$out'"
out=$(line '{"master":true}')
[[ "${out%%|*}" == "feeds status incomplete" ]] && ok "U4 feeds list missing" || bad "U4 '$out'"

echo "=== call site ==="
grep -qF '"Threat Feeds........" "${_v_st} — ${_fs_text}"' "$SRC" && ok "C1 status prints the verdict word and the helper text" || bad "C1 call site does not use the helper"
grep -q '%s Active\\n" "Threat Feeds' "$SRC" && bad "C2 old 'N Active' line still present" || ok "C2 old 'N Active' line removed"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
