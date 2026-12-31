#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: restart, enable and services fix report a unit that failed
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="enable_restart_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="nftban restart printed failures and ended with 'Done.' and exit 0; enable nftables and enable suricata said 'enabled' when the unit did not start; services fix exited 0 after a failed start; two messages advised 'nftban setup suricata', which runs the general wizard; health fix called unreadable nftban tables 'not found' and advised a rebuild. Runs the REAL handlers of cmd_system.sh, cmd_services.sh and nftban_health_fixes.sh from a private copy with the root gates opened. R: restart names the failed unit, exits 1 and has no 'Done.'; a unit that was switched off or is not installed is named and not started. E: enable. S: services fix. T: tables that cannot be read, that are absent, and an empty list. A: the Suricata advice. systemctl, nft and nftban are stubs in a temp dir; no unit, firewall or network is touched."
# meta:input="cli/lib/nftban/cli/cmd_system.sh, cli/lib/nftban/cli/cmd_services.sh, cli/lib/nftban/core/nftban_health_fixes.sh, cli/lib/nftban/core/nftban_portscan.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,sed,awk,mktemp,cp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_system.sh,cli/lib/nftban/cli/cmd_services.sh,cli/lib/nftban/core/nftban_health_fixes.sh,cli/lib/nftban/core/nftban_portscan.sh"
# meta:inventory.binaries="bash,grep,sed,awk,mktemp,cp"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="enable_restart_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="service-control"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
SRC="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1: $(tr '\n' '|' <<<"$OUT" | tail -c 420)"; }
for f in cli/cmd_system.sh cli/cmd_services.sh core/nftban_health_fixes.sh core/nftban_portscan.sh; do
    [[ -r "$SRC/$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
cp -r "$SRC" "$T/lib"; mkdir -p "$T/bin" "$T/etc/conf.d" "$T/state" "$T/log" "$T/data"
sed -i -E 's/"?\$\{?EUID\}?"? -ne 0/1 -eq 0/' "$T/lib/cli/cmd_system.sh" "$T/lib/lib/service_control.sh"
if grep -qE 'EUID\}?"? -ne 0' "$T/lib/cli/cmd_system.sh"; then echo "NOT_EXECUTED: root gate not opened" >&2; exit 2; fi

# systemctl: "$T/units" has one line per unit: <unit> <active|inactive|failed> <enabled|disabled|masked>.
# A unit without a line is not installed. "$T/broken" lists the units that do not start.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$T/calls"
u=""; for a in "$@"; do [[ "$a" == *.service || "$a" == *.timer || "$a" == *.socket ]] && u="$a"; done
q=0; [[ " $* " == *" --quiet "* ]] && q=1
line="$(awk -v u="$u" '$1==u' "$T/units")"; set -- "$1" $line
say() { [[ $q -eq 1 ]] || echo "$1"; }
case "$1" in
    show)            if [[ -n "${2:-}" ]]; then echo loaded; else echo not-found; fi ;;
    list-unit-files) [[ -n "${2:-}" ]] ;;
    is-active)       say "${3:-inactive}"; [[ "${3:-}" == active ]] ;;
    is-enabled)      say "${4:-not-found}"; [[ "${4:-}" == enabled ]] ;;
    start|restart)   [[ -n "${2:-}" ]] && ! grep -qx "$2" "$T/broken" ;;
    *) exit 0 ;;
esac
EOF
printf '#!/bin/bash\necho "nftban $*" >> "$T/calls"\nexit "${REBUILD_RC:-0}"\n' > "$T/bin/nftban"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/suricata"
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
echo "nft $*" >> "$T/calls"
case "$NFT_MODE" in
    denied) echo "Operation not permitted (you must be root)" >&2; exit 1 ;;
    absent) [[ "$*" == "list tables" ]] && { echo "table inet other"; exit 0; }; exit 1 ;;
    empty)  [[ "$*" == "list tables" ]] && exit 0; exit 1 ;;
esac
EOF
chmod 755 "$T"/bin/*

run() {   # run <library file to source> <snippet>; OUT, RC, "$T/calls"
    : > "$T/calls"
    printf 'NFTBAN_ENABLED="%s"\nSURICATA_ENABLED="%s"\n' "${MASTER:-true}" "${SURICATA:-true}" > "$T/etc/conf.d/services.conf"
    rm -f "$T/etc/conf.d/services.conf.local"
    OUT="$(cd "$T" && env -i PATH="${BINPATH:-$T/bin:/usr/bin:/bin}" T="$T" HOME="$T" NFT_MODE="${NFT_MODE:-denied}" REBUILD_RC="${REBUILD_RC:-0}" \
        NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_LOG_DIR="$T/log" \
        NFTBAN_BIN="$T/bin/nftban" NFTBAN_NO_BANNER=1 timeout 60 bash -c '
            source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" || exit 99
            source "$NFTBAN_LIB_DIR/$1" || exit 99
            eval "$2" && exit 0 || exit $?' _ "$1" "$2" 2>&1)"
    RC=$?
}
units() { printf '%s\n' "$@" > "$T/units"; : > "$T/broken"; }
sysc() { run cli/cmd_system.sh "nftban_cmd_system $1"; }
called() { grep -qxF -- "$1" "$T/calls"; }
says() { grep -qF -- "$1" <<<"$OUT"; }

echo "restart"
units "nftband.service active enabled" "suricata.service active enabled" "nftban-health.timer active enabled" "nftban-update-apply.timer inactive disabled"
sysc "restart all"
if [[ $RC -eq 0 ]] && says "Done." && called "restart nftband.service" && called "nftban nftables restart" && called "restart suricata.service"; then ok "R1 all, everything restarts: Done., exit 0"; else no "R1 rc=$RC"; fi
echo nftband.service > "$T/broken"; sysc "restart all"
if [[ $RC -eq 1 ]] && says "FAILED, not restarted: nftband.service" && ! says "Done." && ! says "not running" && called "nftban nftables restart"; then ok "R2 all, nftband fails: named, exit 1, the other steps still run"; else no "R2 rc=$RC"; fi
: > "$T/broken"; REBUILD_RC=1 sysc "restart all"
if [[ $RC -eq 1 ]] && says "FAILED, not restarted: nftables" && ! says "Done."; then ok "R3 all, the rules do not converge: exit 1"; else no "R3 rc=$RC"; fi
printf 'nftband.service\nsuricata.service\n' > "$T/broken"; sysc "restart all"
if [[ $RC -eq 1 ]] && says "FAILED, not restarted: nftband.service suricata.service"; then ok "R4 all, two failures: both named"; else no "R4 rc=$RC"; fi
for t in login:nftband.service suricata:suricata.service; do
    echo "${t##*:}" > "$T/broken"; sysc "restart ${t%%:*}"
    if [[ $RC -eq 1 ]] && says "FAILED, not restarted: ${t##*:}" && ! says "Done."; then ok "R5 ${t%%:*} fails: exit 1, no Done."; else no "R5 ${t%%:*} rc=$RC"; fi
    : > "$T/broken"; sysc "restart ${t%%:*}"
    if [[ $RC -eq 0 ]] && says "Done." && called "restart ${t##*:}"; then ok "R6 ${t%%:*} restarts: exit 0"; else no "R6 ${t%%:*} rc=$RC"; fi
done
echo nftban-health.timer > "$T/broken"; sysc "restart timers"
if [[ $RC -eq 1 ]] && says "Not restarted: nftban-health.timer" && ! says "Done."; then ok "R7 a timer fails: named, exit 1"; else no "R7 rc=$RC"; fi
: > "$T/broken"; sysc "restart timers"
if [[ $RC -eq 0 ]] && says "Restarted: nftban-health.timer" && ! called "restart nftban-update-apply.timer"; then ok "R8 timers: exit 0, a disabled timer is not started"; else no "R8 rc=$RC"; fi

units "nftband.service inactive disabled" "suricata.service inactive disabled"
MASTER=false sysc "restart all"
if [[ $RC -eq 1 ]] && says "switched off" && says "Nothing was restarted." && ! grep -qE '^(start|restart) |nftables restart' "$T/calls"; then ok "R9 NFTBan switched off: nothing is started"; else no "R9 rc=$RC calls=$(tr '\n' ';' < "$T/calls")"; fi
MASTER=false sysc "restart login"
if [[ $RC -eq 1 ]] && says "switched off" && ! called "restart nftband.service"; then ok "R10 login, NFTBan switched off: nftband is not started"; else no "R10 rc=$RC"; fi
units "nftband.service active enabled" "suricata.service inactive enabled"
SURICATA=false sysc "restart suricata"
if [[ $RC -eq 1 ]] && says "switched off" && ! called "restart suricata.service"; then ok "R11 suricata switched off in the configuration: not started"; else no "R11 rc=$RC"; fi
units "nftband.service failed enabled"
sysc "restart all"
if [[ $RC -eq 0 ]] && called "restart nftband.service" && says "suricata.service is not installed" && ! called "restart suricata.service"; then ok "R12 a crashed nftband is restarted; suricata is named as not installed"; else no "R12 rc=$RC"; fi

echo "enable"
for t in nftables suricata; do
    units "$t.service inactive enabled"; echo "$t.service" > "$T/broken"; sysc "enable $t"
    if [[ $RC -eq 1 ]] && says "$t.service was not started" && ! says "management enabled"; then ok "E1 enable $t, the unit does not start: exit 1"; else no "E1 $t rc=$RC"; fi
    : > "$T/broken"; sysc "enable $t"
    if [[ $RC -eq 0 ]] && says "management enabled" && called "start $t.service"; then ok "E2 enable $t starts: exit 0"; else no "E2 $t rc=$RC"; fi
done
if [[ -x /usr/bin/suricata || -x /bin/suricata ]]; then echo "  [SKIP] E3 this host has Suricata"; else
    mv "$T/bin/suricata" "$T/suricata.away"; sysc "enable suricata"; mv "$T/suricata.away" "$T/bin/suricata"
    if [[ $RC -eq 1 ]] && says "not installed; nothing was changed" && ! grep -qs 'SURICATA_ENABLED' "$T/etc/conf.d/services.conf.local" && ! called "start suricata.service"; then ok "E3 Suricata is not installed: refused, the setting is not written"; else no "E3 rc=$RC"; fi
fi

echo "services fix"
fix() { run cli/cmd_services.sh 'nftban_services_scan() { declare -gA NFTBAN_SERVICE_STATUS=([nftables]="STOPPED|x"); }; nftban_services_fix'; }
units "nftables.service inactive enabled"; echo nftables.service > "$T/broken"; fix
if [[ $RC -eq 1 ]] && says "0 started, 1 failed"; then ok "S1 a start fails: exit 1"; else no "S1 rc=$RC"; fi
: > "$T/broken"; fix
if [[ $RC -eq 0 ]] && says "1 started, 0 failed"; then ok "S2 the start works: exit 0"; else no "S2 rc=$RC"; fi

echo "tables"
NFT_MODE=denied run core/nftban_health_fixes.sh nftban_health_fix_whitelist
if [[ $RC -eq 1 ]] && says "could not be read" && ! says "not found" && ! says "firewall rebuild"; then ok "T1 tables not readable: said so, no rebuild advice"; else no "T1 rc=$RC"; fi
for m in absent empty; do
    NFT_MODE=$m run core/nftban_health_fixes.sh nftban_health_fix_whitelist
    if [[ $RC -eq 1 ]] && says "tables not found" && says "Run: nftban firewall rebuild"; then ok "T2 $m: not found, rebuild advised"; else no "T2 $m rc=$RC"; fi
done
NFT_MODE=denied run core/nftban_health_fixes.sh 'nftban_health_fix_whitelist() { return 0; }; nftban_health_fix_nftables'
if [[ $RC -eq 2 ]] && says "could not be read" && ! says "missing table" && ! grep -q '^nft add' "$T/calls"; then ok "T3 structure fix, list not readable: nothing called missing, nothing created"; else no "T3 rc=$RC"; fi

echo "advice"
OUT="$(grep -rnF 'setup suricata' "$SRC" --include='*.sh' | grep -v '/tests/')"
if [[ -z "$OUT" ]]; then ok "A1 no message advises 'nftban setup suricata'"; else no "A1"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
