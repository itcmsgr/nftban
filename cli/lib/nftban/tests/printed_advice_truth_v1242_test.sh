#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: printed advice that is true and that works
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="printed_advice_truth_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="B2-056, B1-100, QA3-035, B1-039, B2-053. The mail on a changed SSH port says what happened with the old port: the shipped block of maintenance.sh runs with a stub for nftband. A failed rollback gives no advice to load the whole snapshot, the command for an older version has --force, the report does not advise to enforce the AppArmor profile, and the installer does not say that --mode=restore changes nothing."
# meta:input="cron/maintenance.sh, cli/cmd_firewall.sh, cli/cmd_update_backup.sh, lib/nftban_report_data.sh, cmd/nftban-installer/flags.go (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,grep,sed"
# meta:inventory.files="cli/lib/nftban/cron/maintenance.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/cli/cmd_update_backup.sh,cli/lib/nftban/lib/nftban_report_data.sh,cmd/nftban-installer/flags.go,docs/security/MAC_PROFILES_SELINUX_APPARMOR.md"
# meta:inventory.binaries="bash,awk,grep,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="printed_advice_truth_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="texts"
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
R="${NFTBAN_TEST_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"; L="$R/cli/lib/nftban"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ -- $2}"; }

echo "== the mail on a changed SSH port (B1-100)"
M="$L/cron/maintenance.sh"
decl="$(grep -m1 -E '^ +local _kernel_applied=false' "$M")"
body="$(awk '/# THEN: conservatively remove the OLD port/ {f=1} f && /^                else$/ {exit} f {print}' "$M")"
text="$(grep -E '^ +(local alert_msg=|\[\[ -n "\$OLD_SSH_PORT" \]\] && alert_msg)' "$M")"
note(){ # <answer of nftband> <ports that sshd listens on>...: the words of the mail on the old port 22
    DEL="$1" bash -c 'f(){ local OLD_SSH_PORT=22 SSH_PORT=2222; local -a SSH_PORTS; read -ra SSH_PORTS <<< "$4"; eval "$1"; eval "$2"; eval "$3"; printf "%s" "$alert_msg"; }
        log(){ :; }; nft_ipc_delete_element(){ return "$DEL"; }; NFTBAN_TABLE_IPV4="ip nftban"; NFTBAN_TABLE_IPV6="ip6 nftban"; unset SSH_CLIENT; f "$@"' _ "$decl" "$body" "$text" "${*:2}" 2>&1; }
if [[ -z "$decl" || -z "$body" || -z "$text" ]]; then no "the block of maintenance.sh was not found"; else
    o="$(note 0 2222 22)"; [[ "$o" == *", old port 22 is still open" ]] && ok "a port that was kept is still open" || no "kept port" "$o"
    o="$(note 0 2222)";    [[ "$o" == *", old port 22 removed" ]] && ok "a port that was removed" || no "removed port" "$o"
    o="$(note 1 2222)";    [[ "$o" == *", old port 22 was not removed everywhere" ]] && ok "nftband refused" || no "refused" "$o"
    o="$(bash -c 'f(){ local OLD_SSH_PORT=22 SSH_PORT=2222; eval "$1"; eval "$2"; printf "%s" "$alert_msg"; }; f "$@"' _ "$decl" "$text" 2>&1)"
    [[ "$o" == *", old port 22 was not removed" ]] && ok "nothing was applied" || no "nothing applied" "$o"
fi

echo "== the other texts"
b="$(awk '/FATAL: Rollback FAILED/ {f=1} f {print} f && /_rebuild_marker_write/ {exit}' "$L/cli/cmd_firewall.sh")"
[[ -n "$b" && "$b" != *"nft -f"* && "$b" == *"nftban firewall rebuild"* && "$b" == *"Do not load ruleset.nft by hand"* ]] && ok "failed rollback: no advice to load the whole snapshot (B2-056)" || no "B2-056" "$b"
n="$(grep -c 'nftban update github <version>' "$L/cli/cmd_update_backup.sh")"; f="$(grep -c 'nftban update github <version> --force' "$L/cli/cmd_update_backup.sh")"
[[ "$n" -ge 3 && "$n" == "$f" ]] && ok "every command for a chosen version has --force (QA3-035)" || no "QA3-035" "$f of $n"
if grep -q 'aa-enforce' "$L/lib/nftban_report_data.sh" "$R/docs/security/MAC_PROFILES_SELINUX_APPARMOR.md"; then no "B1-039 enforce mode is still advised"; else ok "no advice to enforce the AppArmor profile (B1-039)"; fi
g="$R/cmd/nftban-installer/flags.go"
# v1.242 (owner 2026-12-29): --mode=restore only reports, and the texts say so.
if grep -q 'starts CSF' "$g" || [[ "$(grep -c -- '--mode=restore only reports. It changes nothing.' "$g")" -lt 2 ]]; then no "B2-053 --mode=restore"; else ok "--mode=restore: says that it only reports (B2-053)"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
