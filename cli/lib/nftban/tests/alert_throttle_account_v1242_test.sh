#!/usr/bin/env bash
# =============================================================================
# NFTBan - alert_throttle_account_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="alert_throttle_account_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="SEC-NFTBAN-OWNED-STATE-LEFTOVERS-UPDATE-FAILED-AND-THROTTLE-FILES. An alert that a service of the nftban account sends is sent once per period: its time is kept in alerts/, which that account owns, and root keeps its own in state/. A file of another account and a time in the future do not hold an alert. The state files that root writes and reads are declared in the FHS specification, so a copy from before v1.237 gets its owner back. Hermetic: sandbox data directory."
# meta:inventory.files="cli/lib/nftban/lib/nftban_alert_throttle.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/sbin/nftban-service-alert,build/fhs-spec.yaml,cli/lib/nftban/setup/fhs-state-policy.sh"
# meta:inventory.binaries="bash,grep,sed,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="none"
# meta:inventory.privileges="none"
#
# meta:ta.id="alert_throttle_account_v1242_test"
# meta:ta.owner="health"
# meta:ta.module="alert-throttle"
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
LIB="$ROOT/cli/lib/nftban"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
SB="$(mktemp -d)" || exit 1; trap 'chmod -R u+w "$SB" 2>/dev/null; rm -rf "$SB"' EXIT
D="$SB/data"; mkdir -p "$D/state" "$D/alerts" "$SB/log"
mine="$D/alerts"; other="$D/state"; [[ $EUID -eq 0 ]] && { mine="$D/state"; other="$D/alerts"; }
chmod 0550 "$other"     # the directory of the other account: not writable (no effect for root)
export NFTBAN_DATA_DIR="$D" NFTBAN_LOG_DIR="$SB/log"
echo "=== one alert per period, also for the service account (uid $EUID) ==="
# shellcheck source=/dev/null
source "$LIB/lib/nftban_alert_throttle.sh"; set +e
twice() { local a b; "$@"; a=$?; "$@"; b=$?; echo "$a$b"; }

r="$(twice nftban_should_alert k 3600)"; [[ "$r" == 01 ]] && ok "A1 second alert in the period is held" || bad "A1 $r"
[[ -f "$mine/alert_throttle_k.state" && ! -e "$other/alert_throttle_k.state" ]] && ok "A2 the time is kept in $(basename "$mine")/" || bad "A2 $(find "$D" -type f)"
t="$(nftban_get_alert_last_time k)"; [[ $(( $(date +%s) - t )) -le 5 ]] && ok "A3 last time is read back" || bad "A3 $t"
nftban_clear_alert_throttle k; [[ "$(nftban_get_alert_last_time k)" == 0 ]] && nftban_should_alert k 3600 && ok "A4 cleared: sent again" || bad "A4"
f="$mine/alert_throttle_k.state"
rm -f "$f"; echo $(( $(date +%s) + 86400 )) > "$f"
r="$(twice nftban_should_alert k 3600)"; [[ "$r" == 01 ]] && ok "A5 a time in the future: sent once, then held" || bad "A5 $r"
rm -f "$f"; echo 'x1' > "$f"; r="$(twice nftban_should_alert k 3600)"; [[ "$r" == 01 ]] && ok "A6 not a number: sent once, then held" || bad "A6 $r"
rm -f "$f"; echo $(( $(date +%s) - 7200 )) > "$f"; r="$(twice nftban_should_alert k 3600)"; [[ "$r" == 01 ]] && ok "A7 period is over: sent once, then held" || bad "A7 $r"
echo keep > "$SB/target"; rm -f "$f"; ln -s "$SB/target" "$f"; nftban_should_alert k 3600
[[ "$(cat "$SB/target")" == keep ]] && ok "A8 a link at the name is not written through" || bad "A8"
if [[ $EUID -eq 0 ]]; then
    rm -f "$f"; date +%s > "$f"; chown 65534 "$f"; r="$(twice nftban_should_alert k 3600)"
    [[ "$r" == 01 && "$(stat -c %u "$f")" == 0 ]] && ok "A9 a file of another account does not hold root's alert" || bad "A9 $r"
else grep -q -- '-O "\$1"' "$LIB/lib/nftban_alert_throttle.sh" && ok "A9 the owner of the file is checked (run as root to see it)" || bad "A9"; fi

# B: callers do not choose the directory themselves
for f in core/nftban_health_checks_core.sh core/nftban_watchdog_checks.sh core/nftban_rbl.sh core/nftban_login_alert.sh core/nftban_portscan_classic.sh; do
    c="$(grep -E '^[^#]*nftban_should_alert ' "$LIB/$f")"
    [[ -n "$c" && "$c" != *state_dir* && "$c" != */state* ]] && ok "B $f" || bad "B $f: $c"
done

# C: the firewall-conflict alert of the health service
rm -rf "$D"; mkdir -p "$D/state" "$D/alerts"; [[ $EUID -eq 0 ]] || chmod 0550 "$D" "$D/state"
n="$( # shellcheck source=/dev/null
  source "$LIB/core/nftban_firewall_conflicts.sh" >/dev/null 2>&1; set +e
  # shellcheck disable=SC2034  # read by the function below
  { NFTBAN_FIREWALL_SEVERITY="$CONFLICT_WARNING"; NFTBAN_FIREWALL_CONFLICTS=("UFW: active"); }
  NFTBAN_LOG_DIR="$SB/log" NFTBAN_DATA_DIR="$D"
  nftban_emit_firewall_conflict_alerts; nftban_emit_firewall_conflict_alerts
  grep -c 'service=ufw' "$SB/log/service-alerts.log" )"
[[ "$n" == 1 ]] && ok "C1 written once in two runs" || bad "C1 lines: $n"
chmod 0750 "$D" "$D/state"

# D: root's state files are declared, so the repair gives them back to root
P="$LIB/setup/fhs-state-policy.sh"
for e in 'file root:nftban 0640 "/var/lib/nftban/state/update_failed"' 'file root:root 0600 "/var/lib/nftban/state/lifecycle-reconcile.jsonl"' \
    'file root:nftban 0640 "/var/lib/nftban/state/disable-units.state"' 'file root:nftban 0640 "/var/lib/nftban/state/ssh_port_alert.state"' \
    'file root:nftban 0644 "/var/lib/nftban/state/protection.json"' 'file root:nftban 0640 "/var/lib/nftban/state/ddos_penalty_strikes.json"' \
    'file root:nftban 0640 "/var/lib/nftban/state/prior_authority.json"' 'dir root:root 0700 "/var/lib/nftban/state/csf-cron-backup"'; do
    grep -qF "_nftban_fhs_exact $e" "$P" && ok "D ${e##*/}" || bad "D not declared: $e"
done
grep -qF "_nftban_fhs_glob root nftban 0640 \"/var/lib/nftban/state\" 'alert_throttle_*.state'" "$P" && ok "D alert_throttle_*.state" || bad "D alert_throttle glob"
grep -q 'rebuild_recovery.json' "$P" && bad "D2 the recovery marker must not be given to root (its reader checks the owner)" || ok "D2 the recovery marker is left as it is"
echo "----------------------------------------"
[[ $FAILS -eq 0 ]] && { echo "RESULT: PASS"; exit 0; }
echo "RESULT: FAIL ($FAILS)"; exit 1
