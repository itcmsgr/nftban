#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1248: on a panel host CSF goes only through the takeover
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts-csf-panel-takeover-only-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="conflicts_csf_panel_takeover_only_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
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
# meta:description="v1.242 (owner 2026-12-28 and 2026-12-29): NFTBan never changes another firewall or fail2ban. P: the real nftban health conflicts --fix with recording stubs names CSF and firewalld with and without a control panel; no command runs. M: the real policy arms of cron/maintenance.sh: alert and auto only log, quarantine asks systemd only for nftban and reports whether that worked, alert is the shipped default. S: no command that stops, disables, masks or removes another firewall or fail2ban is left in the CLI. Hermetic."
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/cron/maintenance.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_firewall_conflicts.sh}"
MAINT="${NFTBAN_TEST_MAINT:-$LIB_DIR/cron/maintenance.sh}"
export W
mkdir -p "$W/bin"; printf '#!/bin/sh\necho "csf $*" >> "$W/calls"\n' > "$W/bin/csf"; chmod +x "$W/bin/csf"
HA="${NFTBAN_TEST_HEALTH:-$LIB_DIR/cli/cmd_health_analysis.sh}"
# run <panel>: nftban health conflicts --fix --yes beside csf and firewalld
run() {
    : > "$W/calls"; rm -rf "$W/data"; mkdir -p "$W/data"
    NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_DATA_DIR="$W/data" PATH="$W/bin:$PATH" bash -c '
        source "$1" >/dev/null 2>&1; set +eEu; trap - ERR; source "$3"
        set +eEu; trap - ERR
        systemctl(){ case "$1" in is-*) return 0 ;; esac; echo "systemctl $*" >> "$W/calls"; }
        nft(){ return 0; }; nftban_nft_write(){ echo "write $*" >> "$W/calls"; }
        nftban_detect_panel(){ echo "$P"; }; nftban_detect_distro(){ echo rhel; }; nftban_detect_all_conflicts(){ return 0; }
        nftban_fw_conflicts(){ printf "%s\n" "csf|running+boot|csf,lfd" "firewalld|running|firewalld"; }
        nftban_fw_conflict_guide(){ echo "GUIDE $1"; }
        P="$2"; nftban_health_cmd_conflicts --fix --yes || r=$?; echo "rc=${r:-0}"' _ "$SUBJECT" "$1" "$HA" 2>&1
}
echo "=== conflicts --fix: CSF is named, never changed ==="
for p in directadmin cpanel none; do
    out=$(run $p)
    [[ ! -s "$W/calls" && "$out" == *"STILL PRESENT: csf, firewalld"* && "$out" == *"resolve the conflict manually"* && "$out" != *"takeover"* && "$out" != *"has sole authority"* && "$out" == *"rc=1"* ]] \
        && ok "P1 panel '$p': CSF and firewalld named, no command" || bad "P1 '$p': $out / $(tr '\n' ' ' < "$W/calls")"
done

echo "=== maintenance: the drift policies ==="
blk=$(awk '/case "\$drift_policy" in/{f=1} f{print} f&&/^ *esac$/{exit}' "$MAINT")
[[ -n "$blk" ]] || bad "M0 the policy arms were not found in maintenance.sh"
drift() { # drift <policy> <rc of systemctl>
    : > "$W/calls"; : > "$W/log.txt"
    # shellcheck disable=SC2034  # read by the evaluated block
    ( drift_policy="$1"; RCS="$2"; log(){ echo "$*" >> "$W/log.txt"; }; systemctl(){ echo "systemctl $*" >> "$W/calls"; return "$RCS"; }; nftban_mail_send(){ :; }
      nftban_remove_fail2ban(){ echo "remove fail2ban" >> "$W/calls"; }; conflicts="fail2ban CSF"; eval "$blk" ) >/dev/null 2>&1
}
for p in auto alert something; do
    drift $p 0; [[ ! -s "$W/calls" && -s "$W/log.txt" ]] && ok "M1 $p: only logged" || bad "M1 $p: $(tr '\n' ' ' < "$W/calls")"
done
drift auto 0; grep -q "nothing was changed" "$W/log.txt" && ok "M2 auto says that nothing was changed" || bad "M2 $(cat "$W/log.txt")"
drift quarantine 5
[[ "$(cat "$W/calls")" == "systemctl stop nftban" ]] && grep -q "NFTBan was NOT stopped" "$W/log.txt" && ok "M3 quarantine touches only NFTBan and says that the stop failed" || bad "M3 $(cat "$W/calls" "$W/log.txt")"
drift quarantine 0
grep -q "nftban.service was stopped" "$W/log.txt" && ! grep -qiE "protected|protects" "$W/log.txt" && ok "M4 quarantine, stopped: said, no protection claimed" || bad "M4 $(cat "$W/log.txt")"
CONF="$LIB_DIR/../../../install/config/nftban.conf"
grep -qE '^NFTBAN_DRIFT_POLICY="?alert"?' "$CONF" && ok "M5 the shipped default is alert" || bad "M5 default"
# Comments, printed texts and the guidance itself are no commands.
hits=$(find "$LIB_DIR" "$LIB_DIR/../../sbin" -type f \( -name '*.sh' -o -name nftban \) ! -path '*/tests/*' ! -name firewall_conflict_guide.sh -exec grep -nHE \
    'nftban_remove_(ufw|firewalld|iptables|csf|fail2ban)|(stop|disable|disable --now|mask|kill) +"?(firewalld|ufw|csf|lfd|fail2ban|iptables|ip6tables|netfilter-persistent)|csf -x|ufw (--force )?disable|(remove|purge|erase) +(-y +)?(ufw|firewalld|fail2ban)' {} + \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|echo |printf |log "|(FIXES|CONFLICTS)\+=') || true
[[ -z "$hits" ]] && ok "S1 no command that switches another firewall or fail2ban off" || bad "S1 $hits"

echo "=== conflicts_csf_panel_takeover_only: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
