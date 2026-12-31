#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.243 - a slow command says that it works
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="slow_command_notice_v1243_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-30"
# meta:description="Owner rule 2026-12-30: a user must never think that a slow command hangs. The waiting line of core/nftban_output.sh appears after 2 s on the terminal only, counts, is cleared, never enters captured output and does not delay it; health check all and the status upkeep checks use it; the CLI error log check counts as before and reads a large log quickly."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/core/nftban_health_checks_config.sh,cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,awk,date,touch"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_PROGRESS_TTY,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="slow_command_notice_v1243_test"
# meta:ta.owner="cli"
# meta:ta.module="progress"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
is() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1: got '$2', expected '$3'"; fi; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1: '$3' not in: ${2:0:300}"; fi; }
T="$W/tty"
# r <script>: the real functions, a file in the place of the terminal
r() { : > "$T"; NFTBAN_LIB_DIR="$LIB" NFTBAN_PROGRESS_TTY="${TT:-$T}" NFTBAN_LOG_DIR="$W/log" TERM=dumb bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; set +eE; trap - ERR
        '"$1" 2>&1 || true; }

echo "=== A the waiting line ==="
o=$(r 'nftban_progress_start "health checks"; sleep 3.6; nftban_progress_end; echo RESULT')
is "A1 nothing of it in the output" "$o" "RESULT"
has "A2 it says what runs and for how long" "$(cat "$T")" "Working: health checks, 2 s. Please wait (Ctrl+C stops it)."
has "A2 the seconds count up" "$(cat "$T")" "health checks, 3 s."
is "A3 the end clears the line" "$(tail -c 4 "$T")" $'\r\033[K'
r 'nftban_progress_start x; nftban_progress_end' > /dev/null
is "A4 a quick step shows nothing" "$(cat "$T")" ""
s=$SECONDS; o=$(r 'x=$(nftban_progress_start x; echo VALUE); echo "$x"')
is "A5 captured value" "$o" "VALUE"; (( SECONDS - s <= 2 )) && ok "A5 the capture does not wait for it" || no "A5 waited $((SECONDS - s)) s"
is "A6 no terminal: no line, rc 1, the command goes on" "$(TT=/nonexistent/tty r 'nftban_progress_start x; echo "rc=$?"; nftban_progress_end; echo go')" $'rc=1\ngo'
is "A7 a second start keeps the first" "$(r 'nftban_progress_start a; p=$_NFTBAN_PROGRESS_PID; nftban_progress_start b; echo "rc=$?"; [[ $p == "$_NFTBAN_PROGRESS_PID" ]] && echo same; nftban_progress_end')" $'rc=1\nsame'
p=$(r 'nftban_progress_start x; echo "$_NFTBAN_PROGRESS_PID"'); sleep 2.5
kill -0 "$p" 2>/dev/null && no "A8 it outlives its command" || ok "A8 it ends with its command, also without an end call"

echo "=== B who uses it ==="
o=$(r 'source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; set +eE; trap - ERR
    for f in $(compgen -A function nftban_health_check_) _nftban_health_run_if_on; do [[ $f == nftban_health_check_all ]] || eval "$f() { return 0; }"; done
    nftban_health_check_binaries() { sleep 3; }
    nftban_health_check_all 0 >/dev/null 2>&1; echo "rc=$?"')
is "B1 all health checks: result unchanged" "$o" "rc=0"
has "B1 all health checks: the user is told, also with the output switched off" "$(cat "$T")" "Working: health checks"
grep -A3 'out="" level=WARNING' "$LIB/cli/cmd_status.sh" | grep 'nftban_progress_start "upkeep checks"' >/dev/null && ok "B2 status: upkeep checks" || no "B2 status"

o=$(r 'source "$NFTBAN_LIB_DIR/core/nftban_config_doctor.sh" >/dev/null 2>&1; set +eE; trap - ERR
    for f in core_integrity override_analysis global_drift all_modules security_gaps; do eval "_doctor_$f() { return 0; }"; done
    _doctor_gather_data() { sleep 3; }; _doctor_render_json() { echo "{}"; }
    nftban_cmd_config_doctor --json')
is "B3 config doctor: JSON unchanged" "$o" "{}"
has "B3 config doctor: the user is told" "$(cat "$T")" "Working: configuration and firewall audit"
grep -B3 'nftban health check --cache-status &>/dev/null || _health_exit' "$LIB/cli/cmd_update.sh" | grep 'nftban_progress_start "health check"' >/dev/null && ok "B4 update verify: health check" || no "B4 update verify"
mkdir -p "$W/bin"; printf '#!/bin/sh\n[ "$1" = -f ] && exec sleep 15\necho short\n' > "$W/bin/hostname"; chmod 755 "$W/bin/hostname"
s=$SECONDS; o=$(PATH="$W/bin:$PATH" r 'source "$NFTBAN_LIB_DIR/cli/cmd_zabbix.sh" >/dev/null 2>&1; set +eE; trap - ERR; _cmd_zabbix_status --json')
has "B5 zabbix status without DNS: the short name" "$o" '"hostname": "short"'
(( SECONDS - s <= 5 )) && ok "B5 and in $((SECONDS - s)) s" || no "B5 $((SECONDS - s)) s"
n=$(grep -rnE '\$\(hostname -f' "$LIB" --include='*.sh' --exclude-dir=tests --exclude-dir=setup | grep -vcE ':[0-9]+:[[:space:]]*#' || true)
is "B6 no name lookup without a time limit" "$n" 0

echo "=== C the CLI error log ==="
mkdir -p "$W/log"; L="$W/log/cli-errors.log"
c() { r 'source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; set +eE; trap - ERR; declare -gA NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
    nftban_health_check_cli_errors >/dev/null 2>&1; echo "${NFTBAN_HEALTH_RESULTS[cli_errors]}|${NFTBAN_HEALTH_ISSUES[cli_errors]}"'; }
old=$(date -d '3 days ago' '+%F %T'); new=$(date -d '1 hour ago' '+%F %T')
printf 'ERROR: %s\nLine: 1\n' "$old" > "$L";                 is "C1 only old errors" "$(c | cut -d'|' -f1)" 0
printf 'ERROR: %s\nLine: 1\n' "$new" "$new" >> "$L";          has "C2 two new ones" "$(c)" "Found 2 CLI error(s)"
for _ in {1..5}; do printf 'ERROR: %s\n' "$new"; done >> "$L"; has "C3 seven" "$(c)" "Found 7 CLI errors"
printf 'ERROR: not a date\n' >> "$L";                         has "C4 a line without a date does not count" "$(c)" "Found 7 CLI errors"
if (( EUID != 0 )); then
    chmod 000 "$L"; o=$(c); chmod 644 "$L"
    has "C5 not readable is said" "$o" "could not be read"
    [[ "$o" != *"No recent CLI errors"* ]] && ok "C5 and is not 'no errors'" || no "C5 $o"
fi
awk -v d="$old" 'BEGIN { for (i = 0; i < 400000; i++) print (i % 13 ? "Function: some_function_name_here_for_the_size" : "ERROR: " d) }' > "$L"
s=$SECONDS; o=$(c); (( SECONDS - s <= 5 )) && ok "C6 400000 lines in $((SECONDS - s)) s" || no "C6 $((SECONDS - s)) s"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" == 0 ]]
