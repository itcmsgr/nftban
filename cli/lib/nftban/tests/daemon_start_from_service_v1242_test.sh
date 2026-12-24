#!/usr/bin/env bash
# =============================================================================
# NFTBan - a service that may not start units still gets the daemon back (v1.242)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="daemon_start_from_service_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-REBUILD-STEP8-DAEMON-RESTART-DENIED-IN-NFTBAND-T-EL9. On Enterprise Linux with SELinux the CLI inside a service may not start units (Access denied). A: nftban_daemon_start asks the daemon through its socket when systemctl start is denied, and only then; when both fail it fails. B: rebuild step 8 uses nftban_daemon_start. C: nftban-health-fix.service starts stopped units that are enabled before the health fix runs, leaves disabled and running ones alone, and its list is the list of the health fix. Hermetic: systemctl is a stub, no service is touched."
# meta:inventory.files="cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/cli/cmd_firewall.sh,install/systemd/nftban-health-fix.service,cli/lib/nftban/core/nftban_health_fixes.sh"
# meta:inventory.binaries="bash,sh,sed,awk,grep,sort,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="daemon_start_from_service_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="rebuild"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SC="$ROOT/cli/lib/nftban/lib/service_control.sh"
CMD="$ROOT/cli/lib/nftban/cli/cmd_firewall.sh"
UNIT="$ROOT/install/systemd/nftban-health-fix.service"
FIXES="$ROOT/cli/lib/nftban/core/nftban_health_fixes.sh"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
SB="$(mktemp -d)" || exit 1; trap 'rm -rf "$SB"' EXIT
echo "=== the daemon is started again from a service that may not start units ==="

fbody() { awk -v f="$1" '$0 ~ "^"f"\\(\\) *\\{" {p=1} p {print} p && /^}/ {exit}' "$2"; }
fn="$(fbody nftban_service_clear_failed "$SC"; fbody nftban_daemon_start "$SC")"
# case_a <systemctl start rc> <ping rc> -> "rc=<n> ping=<asked times>"
case_a() (
    : > "$SB/ping"
    systemctl() { case "$1" in start) return "$START_RC" ;; show) echo inactive ;; esac; return 0; }
    nft_ipc_is_daemon_running() { echo x >> "$SB/ping"; return "$PING_RC"; }
    START_RC=$1; PING_RC=$2
    eval "$fn"
    nftban_daemon_start; rc=$?
    echo "rc=$rc ping=$(grep -c . "$SB/ping")"
)
r="$(case_a 4 0)"; [[ "$r" == "rc=0 ping=1" ]] && ok "A1 start denied, socket answers: daemon is back" || bad "A1 $r"
r="$(case_a 0 0)"; [[ "$r" == "rc=0 ping=0" ]] && ok "A2 start allowed: the socket is not asked" || bad "A2 $r"
r="$(case_a 4 1)"; [[ "$r" == "rc=1 ping=1" ]] && ok "A3 start denied, socket dead: reported as failed" || bad "A3 $r"

step8="$(awk '/# Step 8 \(v1.50.1\): Re-apply DDoS/{p=1} /_REBUILD_MODULE_EVIDENCE=\$\(/{exit} p' "$CMD" | sed 's/^[[:space:]]*#.*//')"
grep -qE '^[[:space:]]*nftban_daemon_start ' <<<"$step8" && ok "B1 rebuild step 8 uses nftban_daemon_start" || bad "B1 step 8 does not use nftban_daemon_start"

pre="$(sed -n "s/^ExecStartPre=-\/bin\/sh -c '\(.*\)'$/\1/p" "$UNIT")"
if [[ -z "$pre" ]]; then bad "C0 the unit does not start stopped units before the health fix"
else
    [[ "$(sed 's/\$\$//g' <<<"$pre")" != *'$'* ]] && ok "C0 every \$ is doubled, so systemd passes it to the shell" || bad "C0 a single \$ in ExecStartPre is replaced by systemd"
    mkdir -p "$SB/bin"
    cat > "$SB/bin/systemctl" <<'EOF'
#!/bin/sh
[ "$1" = "-q" ] && shift
case "$1 $2" in
    "is-enabled nftban-queue.timer") exit 1 ;;
    "is-enabled "*) exit 0 ;;
    "is-active nftband.service"|"is-active nftban-queue.timer"|"is-active nftban-watchdog.timer") exit 3 ;;
    "is-active "*) exit 0 ;;
    "start nftban-watchdog.timer") echo "$2" >> "$CALLS"; exit 1 ;;
    "start "*) echo "$2" >> "$CALLS"; exit 0 ;;
esac
EOF
    chmod 755 "$SB/bin/systemctl"; : > "$SB/calls"
    out="$(CALLS="$SB/calls" PATH="$SB/bin:$PATH" /bin/sh -c "$(sed 's/\$\$/$/g' <<<"$pre")" 2>&1)"
    [[ "$(paste -sd' ' "$SB/calls")" == "nftband.service nftban-watchdog.timer" ]] \
        && ok "C1 only enabled and stopped units are started" || bad "C1 started: $(paste -sd' ' "$SB/calls")"
    [[ "$out" == *"nftband.service was not running: started"* && "$out" == *"nftban-watchdog.timer did not start"* ]] \
        && ok "C2 the journal says what was started and what was not" || bad "C2 $out"
    want="$( { echo nftband.service; awk '/local timers=\(/{p=1; next} p && /\)/{exit} p' "$FIXES" | tr -d ' "'; } | sort)"
    have="$(sed 's/^for u in \([^;]*\);.*/\1/' <<<"$pre" | tr ' ' '\n' | sort)"
    [[ -n "$want" && "$want" == "$have" ]] && ok "C3 same units as the health fix" || bad "C3 unit: $have / health fix: $want"
fi
echo "=== daemon_start_from_service: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
