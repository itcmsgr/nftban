#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - `nftban services` lists nftband; "operational" only when true
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="services_nftband_operational_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 BUG-SERVICES-OMITS-NFTBAND-AND-SAYS-ALL-OPERATIONAL. Sources the REAL core/nftban_report_services.sh and the REAL nftban_services_check_health from cli/cmd_services.sh in strict child shells (set -Eeuo pipefail, IFS newline/tab) over a systemctl stub. Unit state helper: no systemctl or an answer that is not a unit state is UNKNOWN; not-found is NOT_FOUND; active RUNNING; enabled-but-inactive ENABLED; otherwise STOPPED. The scan lists nftband. Negative arm: nftables running + nftband stopped never prints 'All services operational!' and shows the nftband row; an UNKNOWN nftband is shown as unknown and blocks the message; summary returns 1 on an unknown unit; services check fails when nftband is not running. Positive arm: both running prints the message. In-memory/hermetic: stubs and fixtures only, no traffic, no firewall change."
#
# meta:input="systemctl stub in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sed"
# meta:inventory.files="cli/lib/nftban/core/nftban_report_services.sh,cli/lib/nftban/cli/cmd_services.sh"
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="services_nftband_operational_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="services"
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
CORE="$LIB/core/nftban_report_services.sh"
CMD="$LIB/cli/cmd_services.sh"
[[ -r "$CORE" && -r "$CMD" ]] || { echo "PRECONDITION_MISSING: $CORE / $CMD" >&2; exit 1; }
grep -q '^_nftban_services_unit_state() {' "$CORE" || { echo "PRECONDITION_MISSING: _nftban_services_unit_state in $CORE" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/svc_nftband.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/nosys" "$T/u" "$T/conf"
# A PATH without systemctl (every other tool of the host PATH stays reachable).
IFS=: read -ra _pd <<<"$PATH"
for _d in "${_pd[@]}"; do for _f in "$_d"/*; do
    _b="${_f##*/}"; [[ "$_b" == systemctl || -e "$T/nosys/$_b" || ! -x "$_f" ]] || ln -s "$_f" "$T/nosys/$_b"
done; done
sed -n '/^nftban_services_check_health() {/,/^}/p' "$CMD" > "$T/check.sh"
grep -q 'nftband' "$T/check.sh" || { echo "PRECONDITION_MISSING: nftband in nftban_services_check_health" >&2; exit 1; }

# systemctl stub: per-unit answers from $U/<unit>.load|.active|.enabled (builtins only).
BASH_BIN="$(command -v bash)"
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
u="${!#}"
case "$1" in
  show)       [[ -f "$U/$u.load" ]] && echo "$(<"$U/$u.load")" || echo "not-found" ;;
  is-active)  s="inactive"; [[ -f "$U/$u.active" ]] && s="$(<"$U/$u.active")"; echo "$s"; [[ "$s" == active ]] ;;
  is-enabled) s="disabled"; [[ -f "$U/$u.enabled" ]] && s="$(<"$U/$u.enabled")"; echo "$s"; [[ "$s" == enabled ]] ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/systemctl"
unit() { echo "$2" > "$T/u/$1.load"; echo "$3" > "$T/u/$1.active"; echo "$4" > "$T/u/$1.enabled"; }

# strict <path> <code>: source the real core module in a strict child and run <code>.
strict() {
    local p="$1"; shift
    env PATH="$p" U="$T/u" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" "$BASH_BIN" -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        source "$1"; source "$2"; eval "$3"' _ "$CORE" "$T/check.sh" "$*" 2>&1
}
HP="$T/bin:$PATH"

echo "=== unit-state helper ==="
out=$(strict "$T/nosys" '_nftban_services_unit_state nftband.service')
[[ "$out" == UNKNOWN ]] && ok "H1 no systemctl: UNKNOWN" || bad "H1 '$out'"
rm -f "$T/u/"*
out=$(strict "$HP" '_nftban_services_unit_state nftband.service')
[[ "$out" == NOT_FOUND ]] && ok "H2 not-found: NOT_FOUND" || bad "H2 '$out'"
unit nftband.service loaded active enabled
out=$(strict "$HP" '_nftban_services_unit_state nftband.service')
[[ "$out" == RUNNING ]] && ok "H3 active: RUNNING" || bad "H3 '$out'"
unit nftband.service loaded inactive enabled
out=$(strict "$HP" '_nftban_services_unit_state nftband.service')
[[ "$out" == ENABLED ]] && ok "H4 enabled+inactive: ENABLED" || bad "H4 '$out'"
unit nftband.service loaded failed disabled
out=$(strict "$HP" '_nftban_services_unit_state nftband.service')
[[ "$out" == STOPPED ]] && ok "H5 failed+disabled: STOPPED" || bad "H5 '$out'"
unit nftband.service loaded "Access denied" disabled
out=$(strict "$HP" '_nftban_services_unit_state nftband.service')
[[ "$out" == UNKNOWN ]] && ok "H6 unreadable active state: UNKNOWN" || bad "H6 '$out'"
unit nftband.service "" active enabled
out=$(strict "$HP" '_nftban_services_unit_state nftband.service')
[[ "$out" == UNKNOWN ]] && ok "H7 empty LoadState: UNKNOWN" || bad "H7 '$out'"

echo "=== scan lists nftband ==="
unit nftables.service loaded active enabled
unit nftband.service loaded inactive disabled
out=$(strict "$HP" 'nftban_services_scan; echo "NFTBAND=${NFTBAN_SERVICE_STATUS[nftband]%%|*}"; IFS=" "; echo "SYSTEMD=${NFTBAN_SERVICE_SYSTEMD[*]}"')
grep -q '^NFTBAND=STOPPED$' <<<"$out" && ok "S1 scan: nftband STOPPED" || bad "S1 $(grep -m1 NFTBAND <<<"$out")"
grep -qE '^SYSTEMD=nftables.nftband' <<<"$out" && ok "S2 nftband is a listed core unit" || bad "S2 $(grep -m1 SYSTEMD <<<"$out")"

# table <nftables> <nftband>: render the real table over a fixed status map (no host probes).
table() {
    strict "$HP" "NFTBAN_SERVICE_SYSTEMD=(nftables nftband); NFTBAN_SERVICE_STATUS=(
        [nftables]='$1|1.0|required|x' [nftband]='$2|1.241|required|x' [curl]='INSTALLED|8|required|x')
        nftban_services_report_table now"
}
summary() {
    strict "$HP" "NFTBAN_SERVICE_SYSTEMD=(nftables nftband); NFTBAN_SERVICE_BINARIES=(curl); NFTBAN_SERVICE_STATUS=(
        [nftables]='$1|1.0|required|x' [nftband]='$2|1.241|required|x' [curl]='INSTALLED|8|required|x')
        rc=0; nftban_services_report_summary || rc=\$?; echo RC=\$rc"
}
check() {
    strict "$HP" "nftban_services_scan() { NFTBAN_SERVICE_STATUS=([nftables]='$1|1|required|x' [nftband]='$2|1|required|x'); }
        rc=0; nftban_services_check_health || rc=\$?; echo RC=\$rc"
}

echo "=== negative arm: nftband stopped ==="
out=$(table RUNNING STOPPED)
grep -qE '^nftband +.*Stopped' <<<"$out" && ok "N1 nftband row shown as Stopped" || bad "N1 no nftband row"
grep -q 'All services operational' <<<"$out" && bad "N2 says operational with nftband stopped" || ok "N2 no 'All services operational!'"
grep -q "Required service(s) not running: nftband " <<<"$out" && ok "N4 the warning names nftband" || bad "N4 warning"
out=$(check RUNNING STOPPED)
grep -q 'RC=1' <<<"$out" && grep -q 'nftband is not running' <<<"$out" && ok "N3 services check: rc 1, nftband not running" || bad "N3 $out"

echo "=== unknown arm ==="
out=$(table RUNNING UNKNOWN)
grep -qE '^nftband +\? Unknown' <<<"$out" && ok "U1 nftband row shown as Unknown" || bad "U1 row"
grep -q 'All services operational' <<<"$out" && bad "U2 says operational with an unknown state" || ok "U2 no 'All services operational!'"
grep -q 'could not be read' <<<"$out" && ok "U3 unknown is named" || bad "U3 unknown not named"
out=$(summary RUNNING UNKNOWN)
grep -q 'RC=1' <<<"$out" && grep -q '1 unknown' <<<"$out" && ok "U4 summary: 1 unknown, rc 1" || bad "U4 $out"
out=$(check RUNNING UNKNOWN)
grep -q 'RC=1' <<<"$out" && grep -q 'UNKNOWN' <<<"$out" && ok "U5 services check: UNKNOWN, rc 1" || bad "U5 $out"

echo "=== positive arm: both running ==="
out=$(table RUNNING RUNNING)
grep -q 'All services operational' <<<"$out" && ok "P1 operational when nftables and nftband run" || bad "P1 $out"
grep -qE '^Systemd Services: 2 total \| 2 running' <<<"$out" && ok "P2 counts 2 units" || bad "P2 counts"
out=$(summary RUNNING RUNNING)
grep -q 'RC=0' <<<"$out" && grep -q '2/2 running' <<<"$out" && ok "P3 summary 2/2, rc 0" || bad "P3 $out"
out=$(check RUNNING RUNNING)
grep -q 'RC=0' <<<"$out" && ok "P4 services check rc 0" || bad "P4 $out"

echo "=== optional unit not installed does not decide ==="
out=$(strict "$HP" "NFTBAN_SERVICE_SYSTEMD=(nftables nftband nftban-suricata); NFTBAN_SERVICE_STATUS=(
    [nftables]='RUNNING|1|required|x' [nftband]='RUNNING|1|required|x' [nftban-suricata]='NOT_FOUND|n/a|optional|x' [curl]='INSTALLED|8|required|x')
    nftban_services_report_table now")
grep -q "All services operational" <<<"$out" && grep -qE "^nftban-suricata +.*Not installed" <<<"$out" && ok "O1 optional not installed: listed, still operational" || bad "O1 $out"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
