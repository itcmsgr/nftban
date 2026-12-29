#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 v1
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="running_job_age_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. v1.242 QA3-059. How long a job of a oneshot unit is running comes from InactiveExitTimestamp, asked and read in UTC: systemd leaves ActiveEnterTimestamp empty while it runs. The REAL maintenance check, the timer part of the installation check and the module times of the watchdog run with a stub systemctl: 31 minutes = warning, 5 minutes = none, no readable time = UNKNOWN and no warning, a local time zone that date does not know changes nothing. Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="running_job_age_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="health"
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
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"
# The stub answers like systemd: a local time zone in the times unless TZ=UTC, ActiveEnterTimestamp empty.
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
[[ "$1" == show ]] || { [[ "$1" == list-unit-files ]] && echo "$2 enabled"; [[ "$1" != is-failed && "$1" != is-enabled ]]; exit; }
fmt="+%a %Y-%m-%d %H:%M:%S UTC"; [[ "$TZ" == UTC ]] || fmt="+%a %Y-%m-%d %H:%M:%S QQQT"
case "$AGO" in ''|bad) t="${AGO:+not a time 9}" ;; *) t="$(TZ=UTC date -d "@$(( $(date +%s) - AGO ))" "$fmt")" ;; esac
u="$2"; shift 2; val=0; [[ " $* " != *" --value "* ]] || val=1
[[ "$u" != *.timer ]] || { echo "Unit=${u%.timer}.service"; exit 0; }
for a in "$@"; do case "$a" in
  ActiveState) v=activating ;; Result) v=success ;; LoadState) v=loaded ;; ActiveEnterTimestamp) v= ;; InactiveExitTimestamp) v="$t" ;;
  -p|--value) continue ;; *) v= ;; esac
  if [[ $val == 1 ]]; then echo "$v"; else echo "$a=$v"; fi; done
EOF
chmod 755 "$W/bin/systemctl"
echo "== 1. maintenance check"
mnt(){ AGO="$1" TZ="${2:-}" bash -c 'set -uo pipefail; HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_UNKNOWN=6; declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=(); NFTBAN_HEALTH_WARNINGS=()
  '"$(fn "$L/core/nftban_health_checks_services.sh" nftban_health_check_maintenance_lock)"'
  nftban_health_check_maintenance_lock 0; echo "rc=$? result=${NFTBAN_HEALTH_RESULTS[maintenance_lock]} warnings=${#NFTBAN_HEALTH_WARNINGS[@]} ${NFTBAN_HEALTH_ISSUES[maintenance_lock]:-}"' 2>&1; }
has "31 minutes: warning" "$(mnt 1860)" "rc=1 result=1 warnings=1 Maintenance running for 18"
is "5 minutes: no warning" "$(mnt 300)" "rc=0 result=0 warnings=0 "
has "31 minutes, local time zone that date does not know: warning" "$(mnt 1860 Europe/Athens)" "rc=1 result=1 warnings=1"
for a in "" bad; do o="$(mnt "$a")"; has "start time '$a': UNKNOWN" "$o" "rc=6 result=6 warnings=0"; has "start time '$a': it is said" "$o" "UNKNOWN"; done
has "a start in the future: UNKNOWN" "$(mnt -4000)" "rc=6 result=6 warnings=0"
has "the caller counts UNKNOWN not as a warning" "$(grep -E '^ +nftban_health_check_maintenance_lock ' "$L/core/nftban_health.sh")" "-eq 6"
echo "== 2. timer part of the installation check"
mkdir -p "$W/e/whitelist.d" "$W/e/ports.d"
ver(){ AGO="$1" NFTBAN_CONFIG_DIR="$W/e" NFTBAN_LIB_DIR="$W/l" NFTBAN_DATA_DIR="$W/d" NFTBAN_LOG_DIR="$W/g" NFTBAN_RUN_DIR="$W/r" bash -c 'declare -A DISTRO_PATHS=([systemctl]=systemctl)
  '"$(fn "$L/core/nftban_health.sh" _nftban_health_fmt_age; fn "$L/core/nftban_health.sh" nftban_health_verify_installation)"'
  nftban_health_verify_installation 0' 2>&1 | grep -F 'nftban-maintenance.service'; }
has "running for 31 minutes: the time is shown" "$(ver 1860)" "is running now, for 31"
has "no readable start time: UNKNOWN" "$(ver bad)" "for how long is UNKNOWN"
echo "== 3. watchdog"
wd(){ AGO="$1" TZ="${2:-}" bash -c 'declare -A WATCHDOG_RESULTS=()
  '"$(fn "$L/core/nftban_watchdog.sh" nftban_watchdog_collect_module_resources)"'
  NFTBAN_JSON_CACHE_DIR='"$W"'/none nftban_watchdog_collect_module_resources >/dev/null 2>&1; echo "${WATCHDOG_RESULTS[module_rbl_last_run]:-absent}"'; }
o="$(wd 600 Europe/Athens)"; [[ "$o" =~ ^[0-9]+$ && $(( $(date +%s) - o )) -ge 599 && $(( $(date +%s) - o )) -le 660 ]] && ok "the start of the last run" || no "the start of the last run (got '$o')"
is "a time that cannot be read is not 0" "$(wd bad)" unknown
echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
