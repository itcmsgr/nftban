#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - status Auto-Reports reads the producer, not a directory (R9)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="status_auto_reports_producer_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 R9 BUG-STATUS-AUTO-REPORTS-ENABLED-FROM-DIRECTORY-EXISTENCE. Extracts the REAL _status_auto_reports_state helper from cli/cmd_status.sh by its section header and runs it in a strict child shell (set -Eeuo pipefail, IFS newline/tab, as the dispatcher runs it) over a systemctl stub, a fixture cron file and fixture report directories. Negative arm: a populated ${NFTBAN_DATA_DIR}/reports with no timer and no schedule is DISABLED, never ENABLED (the old check reported ENABLED from that directory). ENABLED only from the producer: nftban-report-daily.timer active, or a non-comment 'nftban report run <freq>' line in the cron file; the report count and the printed directory come from ${NFTBAN_LOG_DIR}/reports. An enabled timer that is not active is DISABLED with that reason; an unreadable timer state (no systemctl, or an answer that is not a unit state) or an unreadable cron file is UNKNOWN. In-memory/hermetic: fixtures and stubs only, no traffic, no firewall change."
#
# meta:input="systemctl stub, cron and report-directory fixtures in a mktemp sandbox"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,NFTBAN_CRON_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_auto_reports_producer_v1241_test"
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

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/status_autorep.XXXXXX")"; trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/empty" "$T/log/reports" "$T/data/reports"

# The helper exactly as shipped: from its section header to the closing brace.
sed -n '/^# AUTO-REPORTS PRODUCER STATE/,/^}/p' "$SRC" > "$T/helper.sh"
grep -q '^_status_auto_reports_state() {' "$T/helper.sh" || { echo "PRECONDITION_MISSING: _status_auto_reports_state in $SRC" >&2; exit 1; }

# systemctl stub: is-active / is-enabled answer from $AR/active and $AR/enabled.
BASH_BIN="$(command -v bash)"
# The stub uses builtins only: the child PATH holds nothing but the stub directory.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active)  s=$(<"$AR/active"); echo "$s"; [[ "$s" == active ]] ;;
  is-enabled) s=$(<"$AR/enabled"); echo "$s"; [[ "$s" == enabled ]] ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/systemctl"

# state <active> <enabled>: run the helper in a strict child; prints its one line.
state() {
    echo "$1" > "$T/active"; echo "$2" > "$T/enabled"
    env PATH="${P:-$T/bin}" AR="$T" NFTBAN_LOG_DIR="$T/log" NFTBAN_DATA_DIR="$T/data" NFTBAN_CRON_FILE="$T/cron" \
        "$BASH_BIN" -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; _status_auto_reports_state' _ "$T/helper.sh" 2>&1
}

echo "=== negative arm: a populated directory is not a producer ==="
touch "$T/data/reports/a.html" "$T/data/reports/b.json"; rm -f "$T/cron"
# Declared inversion: the pre-v1.241 check (directory exists => ENABLED) on this fixture.
_old="DISABLED"; [[ -d "$T/data/reports" ]] && _old="ENABLED"
[[ "$_old" == ENABLED ]] && ok "N0 the fixture reproduces the old false ENABLED (non-vacuous)" || bad "N0 fixture does not trigger the old defect"
out=$(state inactive not-found)
[[ "$out" == DISABLED\|* ]] && ok "N1 data/reports with files, no timer, no schedule: DISABLED ($out)" || bad "N1: $out"
[[ "$out" == *"$T/log/reports" ]] && ok "N2 printed dir is \${NFTBAN_LOG_DIR}/reports" || bad "N2: $out"
[[ "$out" != *"$T/data/reports"* ]] && ok "N3 the data dir is not shown" || bad "N3: $out"

echo "=== producer: timer ==="
touch "$T/log/reports/report-1.html" "$T/log/reports/report-2.html" "$T/log/reports/x.txt"
out=$(state active enabled)
[[ "$out" == "ENABLED|daily timer; 2 reports|$T/log/reports" ]] && ok "P1 active timer: ENABLED, counts html/json in log/reports" || bad "P1: $out"
out=$(state inactive enabled)
[[ "$out" == "DISABLED|daily timer enabled but inactive|$T/log/reports" ]] && ok "P2 enabled but inactive timer: DISABLED with the reason" || bad "P2: $out"
out=$(state failed enabled)
[[ "$out" == DISABLED\|"daily timer enabled but failed"* ]] && ok "P3 failed timer: DISABLED with the reason" || bad "P3: $out"

echo "=== producer: cron schedules ==="
printf '# 0 6 * * * root /usr/sbin/nftban report run daily\n\n30 7 * * 1 root /usr/sbin/nftban report run weekly\n' > "$T/cron"
out=$(state inactive not-found)
[[ "$out" == "ENABLED|cron weekly; 2 reports|$T/log/reports" ]] && ok "C1 weekly schedule counts, commented daily does not" || bad "C1: $out"
out=$(state active enabled)
[[ "$out" == "ENABLED|daily timer,cron weekly; 2 reports|$T/log/reports" ]] && ok "C2 timer and schedule both listed" || bad "C2: $out"
printf '# nothing scheduled\n' > "$T/cron"
out=$(state inactive not-found)
[[ "$out" == DISABLED\|* ]] && ok "C3 cron file with comments only: DISABLED" || bad "C3: $out"

echo "=== unreadable producer = UNKNOWN, never ENABLED ==="
rm -f "$T/cron"
out=$(P="$T/empty" state active enabled)
[[ "$out" == "UNKNOWN|timer state unreadable|$T/log/reports" ]] && ok "U1 no systemctl: UNKNOWN" || bad "U1: $out"
out=$(state "Failed to connect to bus" "")
[[ "$out" == UNKNOWN\|* ]] && ok "U2 systemctl answer that is not a unit state: UNKNOWN" || bad "U2: $out"
if [[ $EUID -ne 0 ]]; then
    printf '0 6 * * * root /usr/sbin/nftban report run daily\n' > "$T/cron"; chmod 000 "$T/cron"
    out=$(state inactive not-found)
    [[ "$out" == UNKNOWN\|*"unreadable"* ]] && ok "U3 unreadable cron file: UNKNOWN" || bad "U3: $out"
    chmod 644 "$T/cron"; rm -f "$T/cron"
    chmod 000 "$T/log/reports"
    out=$(state active enabled)
    [[ "$out" == "ENABLED|daily timer; report count unknown|$T/log/reports" ]] && ok "U4 unreadable reports dir: count unknown, not 0" || bad "U4: $out"
    chmod 755 "$T/log/reports"
else
    echo "NOTE: U3/U4 (unreadable files) need a non-root user; run as nobody to cover them"
fi

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
