#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 health install: the work behind each required timer
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_timer_work_result_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 BUG-HEALTH-REQUIRED-TIMERS-CHECKS-UNIT-STATE-ONLY. nftban_health_verify_installation reads the service each required timer triggers. Four arms with systemctl stubbed (every timer ACTIVE): failed last run is a WARNING with the journalctl next command; never run is not a failure; a last run older than 3x the timer's own interval is a WARNING (monotonic span and calendar next-last); an unreadable systemctl show is UNKNOWN with rc 1, never OK. Real systemd is a lab check, not this test."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,date"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,date"
# meta:inventory.env_vars="HEALTH_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_timer_work_result_v1239_test"
# meta:ta.owner="health"
# meta:ta.module="health-timers"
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

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HEALTH_SRC="${HEALTH_SRC:-$SCRIPT_DIR/../core/nftban_health.sh}"

SB=$(mktemp -d)
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/etc/whitelist.d" "$SB/etc/ports.d" "$SB/lib" "$SB/data" "$SB/log" "$SB/run"
: > "$SB/etc/nftban.conf"; : > "$SB/etc/whitelist.d/00-system.conf"; : > "$SB/etc/ports.d/00-ssh.conf"

PASS=0
FAIL=0
check() {
    local out="$1" needle="$2" name="$3" want="${4:-yes}" got=no
    if [[ "$out" == *"$needle"* ]]; then got=yes; fi
    if [[ "$got" == "$want" ]]; then
        printf '  [PASS] %s\n' "$name"; PASS=$((PASS + 1))
    else
        printf '  [FAIL] %s (expected %s: %s)\n' "$name" "$([[ $want == yes ]] && echo present || echo absent)" "$needle"
        FAIL=$((FAIL + 1))
    fi
}

extract_func() {
    awk -v f="^${2}\\\\(\\\\)" '$0 ~ f {c=1} c {print} c && /^}/ {exit}' "$1"
}

utc() { LC_ALL=C TZ=UTC date -d "@$1" '+%a %Y-%m-%d %H:%M:%S UTC'; }
NOW=$(date +%s)

# run_verify <scenario>: every required timer is installed + ACTIVE; `systemctl
# show` answers per scenario. Prints the verify output and VERIFY_RC=<rc>.
run_verify() {
    (
        set +eu
        SCENARIO="$1"
        export NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$SB/lib" NFTBAN_DATA_DIR="$SB/data" \
               NFTBAN_LOG_DIR="$SB/log" NFTBAN_RUN_DIR="$SB/run"
        # shellcheck disable=SC2034  # consumed by the eval'd verify function
        declare -A DISTRO_PATHS=([nftban]=/bin/true [nft]=/bin/true [jq]=/bin/true [curl]=/bin/true [systemctl]=/bin/true)
        systemctl() {
            local cmd="$1"; shift
            case "$cmd" in
                list-unit-files) printf '%s\n' "$1"; return 0 ;;
                is-failed) return 1 ;;
                is-active) return 0 ;;
                is-enabled) return 0 ;;
                show)
                    local unit="$1"
                    [[ "$SCENARIO" == unknown ]] && return 1
                    case "$unit" in
                        nftban-health.timer)   # calendar: daily (next - last = 1 d)
                            printf 'Unit=nftban-health.service\nNextElapseUSecRealtime=%s\nLastTriggerUSec=%s\n' \
                                "$(utc $((NOW + 43200)))" "$(utc $((NOW - 43200)))" ;;
                        *.timer)               # monotonic: every 5 min
                            printf 'Unit=%s.service\nTimersMonotonic={ OnUnitActiveUSec=5min ; next_elapse=1d 2h }\n' "${unit%.timer}" ;;
                        *.service)
                            case "$SCENARIO" in
                                failed)   printf 'LoadState=loaded\nActiveState=failed\nResult=exit-code\nExecMainStatus=2\nExecMainStartTimestamp=%s\n' "$(utc $((NOW - 60)))" ;;
                                neverrun) printf 'LoadState=loaded\nActiveState=inactive\nResult=success\nExecMainStatus=0\nExecMainStartTimestamp=\n' ;;
                                stale)    printf 'LoadState=loaded\nActiveState=inactive\nResult=success\nExecMainStatus=0\nExecMainStartTimestamp=%s\n' "$(utc $((NOW - 4 * 86400)))" ;;
                            esac ;;
                    esac
                    return 0 ;;
            esac
            return 1
        }
        eval "$(extract_func "$HEALTH_SRC" _nftban_health_fmt_age)"
        eval "$(extract_func "$HEALTH_SRC" nftban_health_verify_installation)"
        nftban_health_verify_installation 0
        echo "VERIFY_RC=$?"
    ) 2>&1
}

echo "[A1] the triggered service's last run failed -> WARNING + next command"
OUT=$(run_verify failed) || true
check "$OUT" "nftban-queue.service last run FAILED (result exit-code, exit status 2)" "A1.1 failed run named"
check "$OUT" "Check: journalctl -u nftban-queue.service -n 20" "A1.2 one next command"
check "$OUT" "VERIFY_RC=1" "A1.3 rc 1 (warning), not 0"

echo "[A2] never ran yet (fresh start) -> not a failure"
OUT=$(run_verify neverrun) || true
check "$OUT" "nftban-queue.service not run yet" "A2.1 says not run yet"
check "$OUT" "Timer work:" "A2.2 no timer-work warning" no
check "$OUT" "VERIFY_RC=0" "A2.3 rc 0"

echo "[A3] last run older than 3x the timer's own interval -> WARNING"
OUT=$(run_verify stale) || true
check "$OUT" "nftban-queue.service last ran 4d 0h ago (runs every 5min)" "A3.1 monotonic interval: stale"
check "$OUT" "nftban-health.service last ran 4d 0h ago (runs every 1d 0h)" "A3.2 calendar interval: stale"
check "$OUT" "VERIFY_RC=1" "A3.3 rc 1"

echo "[A4] systemctl show unreadable -> UNKNOWN, never OK"
OUT=$(run_verify unknown) || true
check "$OUT" "nftban-queue.service last run: UNKNOWN" "A4.1 UNKNOWN shown"
check "$OUT" "VERIFY_RC=1" "A4.2 rc 1, not OK"

echo "Results: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
