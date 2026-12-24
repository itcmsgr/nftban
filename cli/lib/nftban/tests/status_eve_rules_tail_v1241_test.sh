#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status reads rules_loaded from the EVE tail only
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_eve_rules_tail_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 UX-STATUS-GREPS-WHOLE-SURICATA-EVE-FILE-26S. Extracts the REAL _status_eve_rules_loaded helper (lib/nftban_file_utils.sh since v1.242) and the REAL Suricata status mapping block from cli/cmd_status.sh and runs them in a strict child shell (set -Eeuo pipefail, IFS newline/tab) over EVE fixtures larger than the 4 MiB window. In window: the newest value is reported (an older value before the window is ignored). Outside the window: nothing is reported and the status reads 'rules count not in recent EVE data', never BROKEN. Missing file: the same unknown wording, never BROKEN (the old whole-file loop printed BROKEN). An explicit rules_loaded 0 in the window is still BROKEN. A threaded eve-alerts.N.json is read when the main file has no value. Unreadable file (non-root run only): unknown. H (v1.242 UPDATE-10): the rule-count block of the Suricata health check uses the same helper: it never reads the whole EVE file, an explicit 0 is an error, an unknown count falls back to suricata.rules and is UNKNOWN (warning) without it. In-memory/hermetic: fixture files only, no traffic, no firewall change."
#
# meta:input="EVE JSON fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sed,grep,tail"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,sed,grep,tail"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_eve_rules_tail_v1241_test"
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
HLP="$(cd "$SCRIPT_DIR/.." && pwd)/lib/nftban_file_utils.sh"   # v1.242: the helper is shared
SVC="$(cd "$SCRIPT_DIR/.." && pwd)/core/nftban_health_checks_services.sh"
for f in "$SRC" "$HLP" "$SVC"; do [[ -r "$f" ]] || { echo "PRECONDITION_MISSING: $f" >&2; exit 1; }; done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_evetail.XXXXXX")"; trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/eve"

# The helper and the status mapping block exactly as shipped.
sed -n '/^# EVE RULES_LOADED TAIL READ/,/^}/p' "$HLP" > "$T/helper.sh"
grep -q '^_status_eve_rules_loaded() {' "$T/helper.sh" || { echo "PRECONDITION_MISSING: _status_eve_rules_loaded in $HLP" >&2; exit 1; }
{
    echo 'map() {'
    echo '    local suricata_status=""'
    sed -n '/# v1.241: last 4 MiB per file only/,/suricata_status="ACTIVE (IDS only, ${_rules_txt})"/p' "$SRC"
    echo '    fi'
    echo '    echo "$suricata_status"'
    echo '}'
} > "$T/map.sh"
grep -q 'rules count not in recent EVE data' "$T/map.sh" || { echo "PRECONDITION_MISSING: status mapping block in $SRC" >&2; exit 1; }

# 1 MiB of padding: one EVE-like line without the key. Written 5 times = beyond the 4 MiB window.
PAD="$(printf '%*s' 1048000 '')"
pad5() { local n=0; while (( n++ < 5 )); do printf '{"event_type":"flow","x":"%s"}\n' "$PAD"; done; }
stats() { printf '{"event_type":"stats","stats":{"detect":{"engines":[{"rules_loaded":%s}]}}}\n' "$1"; }

# helper <files...>: run the helper in a strict child.
helper() {
    bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; shift; _status_eve_rules_loaded "$@"' _ "$T/helper.sh" "$@" 2>&1
}
# status_line: run the real mapping block in a strict child; eve_file/eve_dir from $T/eve.
status_line() {
    bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; source "$2"
             _unit_is_active() { return 1; }
             eve_dir="$3"; eve_file="$3/eve-alerts.json"; map' _ "$T/helper.sh" "$T/map.sh" "$T/eve" 2>&1
}

echo "=== W: value inside the 4 MiB window ==="
{ stats 111; pad5; stats 52000; printf '{"event_type":"alert"}\n'; stats 53098; printf '{"event_type":"flow"}\n'; } > "$T/eve/eve-alerts.json"
(( $(stat -c %s "$T/eve/eve-alerts.json") > 4194304 )) && ok "W0 fixture is larger than the window" || bad "W0 fixture too small"
out=$(helper "$T/eve/eve-alerts.json")
[[ "$out" == "53098" ]] && ok "W1 newest in-window value: 53098" || bad "W1 got '$out'"
out=$(status_line)
[[ "$out" == "ACTIVE (IDS only, 53098 rules)" ]] && ok "W2 status: $out" || bad "W2 status '$out'"

echo "=== O: value only outside the window (unknown, never BROKEN) ==="
{ stats 111; pad5; } > "$T/eve/eve-alerts.json"
# Declared inversion: the old whole-file read finds the stale 111 here.
_old=$(grep -o '"rules_loaded":[0-9]*' "$T/eve/eve-alerts.json" | tail -1 | cut -d: -f2)
[[ "$_old" == 111 ]] && ok "O0 the old whole-file read sees the stale value (fixture non-vacuous)" || bad "O0 fixture '$_old'"
out=$(helper "$T/eve/eve-alerts.json")
[[ -z "$out" ]] && ok "O1 helper prints nothing (unknown)" || bad "O1 got '$out'"
out=$(status_line)
[[ "$out" == "ACTIVE (IDS only, rules count not in recent EVE data)" ]] && ok "O2 status: $out" || bad "O2 status '$out'"
[[ "$out" != BROKEN* ]] && ok "O3 not BROKEN" || bad "O3 BROKEN for an unknown count"

echo "=== M: missing file (unknown, never BROKEN) ==="
rm -f "$T/eve/eve-alerts.json"
out=$(helper "$T/eve/eve-alerts.json")
[[ -z "$out" ]] && ok "M1 helper prints nothing" || bad "M1 got '$out'"
out=$(status_line)
[[ "$out" == "ACTIVE (IDS only, rules count not in recent EVE data)" ]] && ok "M2 status: $out" || bad "M2 status '$out'"

echo "=== Z: explicit zero in the window stays BROKEN ==="
{ pad5; stats 0; } > "$T/eve/eve-alerts.json"
out=$(helper "$T/eve/eve-alerts.json")
[[ "$out" == "0" ]] && ok "Z1 helper prints 0" || bad "Z1 got '$out'"
out=$(status_line)
[[ "$out" == "BROKEN (0 rules loaded!)" ]] && ok "Z2 status: $out" || bad "Z2 status '$out'"

echo "=== T: threaded file is read when the main file has no value ==="
{ pad5; } > "$T/eve/eve-alerts.json"
{ stats 77; } > "$T/eve/eve-alerts.1.json"
out=$(status_line)
[[ "$out" == "ACTIVE (IDS only, 77 rules)" ]] && ok "T1 status: $out" || bad "T1 status '$out'"
rm -f "$T/eve/eve-alerts.1.json"

if [[ "$(id -u)" != 0 ]]; then
    echo "=== U: unreadable file (unknown) ==="
    { stats 53098; } > "$T/eve/eve-alerts.json"; chmod 000 "$T/eve/eve-alerts.json"
    out=$(status_line)
    [[ "$out" == "ACTIVE (IDS only, rules count not in recent EVE data)" ]] && ok "U1 status: $out" || bad "U1 status '$out'"
else
    echo "NOTE: U1 (unreadable file) needs a non-root user; run as nobody to cover it"
fi

echo "=== H: the Suricata health check uses the same helper (v1.242 UPDATE-10) ==="
{ echo 'hmap() { local suricata_issues=() status=0 HEALTH_WARNING=1 HEALTH_ERROR=2'
  sed -n '/# 4. CRITICAL: Check if rules are actually loaded/,/# 5. Check Suricata memory usage/p' "$SVC"
  echo '    printf "%s|%s\n" "$status" "${suricata_issues[*]:-}"'; echo '}'; } > "$T/hmap.sh"
grep -q 'NO PROTECTION' "$T/hmap.sh" || { echo "PRECONDITION_MISSING: rule-count block in $SVC" >&2; exit 1; }
mkdir -p "$T/rules" "$T/bin"
# grep shim: records every EVE file that grep opens by name (= a whole-file read).
printf '#!/bin/bash\nfor a in "$@"; do [[ "$a" == */eve-alerts* ]] && echo "$a" >> "%s/wholefile"; done\nexec %s "$@"\n' "$T" "$(command -v grep)" > "$T/bin/grep"; chmod 755 "$T/bin/grep"
health_line() {
    PATH="$T/bin:$PATH" bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; source "$2"
             systemctl() { return 0; }; declare -A DISTRO_PATHS=([suricata_rules_dir]="$4")
             eve_dir="$3"; eve_log="$3/eve-alerts.json"; hmap' _ "$T/helper.sh" "$T/hmap.sh" "$T/eve" "$T/rules" 2>&1
}
rm -f "$T"/eve/*
{ stats 111; pad5; stats 53098; } > "$T/eve/eve-alerts.json"
out=$(health_line); [[ "$out" == "0|" ]] && ok "H1 rules loaded: no issue" || bad "H1 '$out'"
[[ ! -e "$T/wholefile" ]] && ok "H2 no EVE file is read completely" || bad "H2 grep opened $(sort -u "$T/wholefile" | tr '\n' ' ')"
{ pad5; stats 0; } > "$T/eve/eve-alerts.json"; echo 'alert tcp any any -> any any (sid:1;)' > "$T/rules/suricata.rules"
out=$(health_line); [[ "$out" == "2|CRITICAL: Suricata running with 0 rules loaded"* ]] && ok "H3 explicit 0 is an error (status says BROKEN)" || bad "H3 '$out'"
{ stats 111; pad5; } > "$T/eve/eve-alerts.json"
out=$(health_line); [[ "$out" == "0|" ]] && ok "H4 count unknown: suricata.rules has rules" || bad "H4 '$out'"
: > "$T/rules/suricata.rules"
out=$(health_line); [[ "$out" == "2|CRITICAL"* ]] && ok "H5 count unknown and suricata.rules is empty: error" || bad "H5 '$out'"
rm -f "$T/rules/suricata.rules"
out=$(health_line); [[ "$out" == "1|UNKNOWN: number of loaded rules not known"* ]] && ok "H6 nothing known: UNKNOWN, not 0 and not OK" || bad "H6 '$out'"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
