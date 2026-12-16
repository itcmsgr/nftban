#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 R3: help texts say what the code and timers do
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli-help-truth-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="cli_help_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-help"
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
# meta:description="DOC-CLI-HELP-CONTRADICTS-CODE-V1241-BATCH (CI-A059 security, CI-A050, CI-A053, CI-A039). Up to v1.240 `nftban port --help` labelled `port add 3306 tcp in` as 'database (internal only)' although it opens 3306 to every source, and labelled `443 both inout` as 'inbound only'; queue help said every 2 minutes (timer: 5 min), rbl help said daily (timer: 02:00 + 14:00), report help said /var/lib/nftban/reports (code: NFTBAN_LOG_DIR/reports). Each check reads the help text AND its authority (the per-IP grant verb, install/systemd timers, the reports-dir default in cmd_report.sh). Negative arms replay the v1.240 wording and must FAIL. Static, hermetic; the example source IP is a documentation address."
# meta:inventory.files="cli/lib/nftban/cli/cmd_port.sh,cli/lib/nftban/cli/cmd_queue.sh,cli/lib/nftban/cli/cmd_rbl.sh,cli/lib/nftban/cli/cmd_report.sh,install/systemd/nftban-queue.timer,install/systemd/nftban-rbl-check.timer"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

# --- checks: each takes the file to judge, rc 0 = truthful ---------------------
# CI-A059: an example labelled as restricted ("internal", "only", "from one") must use the
# per-IP grant; a bare `port add <p> <proto> in|inout` under such a label opens to all sources.
port_restricted_examples_ok() {
    awk '/echo "  # /{lab=tolower($0); next}
         /echo "  nftban port add [0-9]+ [a-z]+ (in|inout)/{
             if (lab ~ /internal|from one|only from|restricted|private/) {bad=1; print "  open-to-all under: " lab}
         }
         END{exit bad}' "$1"
}
# an "inbound only" label must not carry an outbound/inout example
port_inbound_label_ok() {
    awk '/echo "  # /{lab=tolower($0); next}
         /echo "  nftban port add /{ if (lab ~ /inbound only/ && $0 ~ / (inout|out|io|both)"?[ #]/ && $0 !~ /both in /) {bad=1; print "  outbound under: " lab} }
         /^$/{lab=""} END{exit bad}' "$1"
}
queue_interval_ok() {
    local t m
    t=$(sed -n 's/^OnUnitActiveSec=\([0-9]*\)min$/\1/p' "$ROOT/install/systemd/nftban-queue.timer")
    m=$(sed -n 's/.*nftban-queue.timer runs every \([0-9]*\) minutes.*/\1/p' "$1")
    [[ -n "$t" && "$m" == "$t" ]]
}
rbl_schedule_ok() {
    local c; c=$(grep -c '^OnCalendar=' "$ROOT/install/systemd/nftban-rbl-check.timer")
    ! grep -q 'Enable daily checks' "$1" && { [[ $c -lt 2 ]] || grep -q '02:00 and 14:00' "$1"; }
}
report_dir_ok() {
    grep -q 'NFTBAN_REPORTS_DIR="${STATS_REPORTS_DIR:-${NFTBAN_LOG_DIR:-/var/log/nftban}/reports}"' "$LIB_DIR/cli/cmd_report.sh" \
      && grep -q 'Reports are saved to: /var/log/nftban/reports/' "$1" && ! grep -q 'saved to: /var/lib/nftban/reports' "$1"
}

echo "=== CI-A059 port examples (security) ==="
P="$LIB_DIR/cli/cmd_port.sh"
port_restricted_examples_ok "$P" && ok "no restricted-labelled example opens a port to every source" || bad "restricted label over an open-to-all example"
port_inbound_label_ok "$P" && ok "'inbound only' examples are inbound" || bad "'inbound only' label over an outbound example"
grep -q 'echo "  nftban port allow add 3306 from 192.0.2.10"' "$P" && ok "database example uses the per-IP grant" || bad "per-IP database example missing"
# the grant verb the example names exists and parses `<port> from <ip>`
grep -q '^nftban_port_allow_add() {' "$P" && grep -q 'from) shift; ip=' "$P" && ok "example syntax matches nftban_port_allow_add" || bad "allow add syntax drifted"
echo "  -- negative: the v1.240 wording must FAIL"
printf '    echo "  # Allow a database (internal only)"\n    echo "  nftban port add 3306 tcp in"\n' > "$W/neg1.sh"
port_restricted_examples_ok "$W/neg1.sh" >/dev/null && bad "NEG v1.240 database example not detected" || ok "NEG v1.240 database example detected"
printf '    echo "  # Web server (inbound only)"\n    echo "  nftban port add 443 both inout   # x"\n' > "$W/neg2.sh"
port_inbound_label_ok "$W/neg2.sh" >/dev/null && bad "NEG v1.240 web example not detected" || ok "NEG v1.240 web example detected"

echo "=== CI-A053 queue / CI-A050 rbl / CI-A039 report ==="
queue_interval_ok "$LIB_DIR/cli/cmd_queue.sh" && ok "queue help interval == nftban-queue.timer OnUnitActiveSec" || bad "queue help interval differs from the timer"
rbl_schedule_ok "$LIB_DIR/cli/cmd_rbl.sh" && ok "rbl help schedule == nftban-rbl-check.timer" || bad "rbl help schedule differs from the timer"
report_dir_ok "$LIB_DIR/cli/cmd_report.sh" && ok "report help dir == NFTBAN_REPORTS_DIR default" || bad "report help dir differs from the code"
echo "  -- negative: the v1.240 wording must FAIL"
printf '  Timer: nftban-queue.timer runs every 2 minutes\n' > "$W/q.sh"; queue_interval_ok "$W/q.sh" && bad "NEG queue 2 min not detected" || ok "NEG queue 2 min detected"
printf '  # Enable daily checks\n' > "$W/r.sh"; rbl_schedule_ok "$W/r.sh" && bad "NEG rbl daily not detected" || ok "NEG rbl daily detected"
printf '    Reports are saved to: /var/lib/nftban/reports/\n' > "$W/p.sh"; report_dir_ok "$W/p.sh" && bad "NEG report dir not detected" || ok "NEG report dir detected"

echo
echo "=== cli_help_truth_v1241: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
