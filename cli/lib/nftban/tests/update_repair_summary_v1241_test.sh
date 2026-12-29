#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 'nftban update repair' reports a clean result only after a firewall check
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_repair_summary_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241: the steps of 'nftban update repair' are about packages. The function _update_repair_summary of cmd_update.sh runs here with a stub nftban: validator exit 0 gives the clean line and return 0; exit 1, 2 and a missing nftban give no clean line, name the next commands and return 1. W: _cmd_update_repair ends through that function and the unchecked success sentence is gone. Hermetic: temp dir, stub, no root, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_update.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,grep,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_repair_summary_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="update"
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
SUBJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../cli" && pwd)/cmd_update.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"
sed -n '/^_update_repair_summary() {/,/^}/p' "$SUBJECT" > "$W/fn.sh"
# v1.242: and the installation record.
fns() { local f="$1" n; shift; for n in "$@"; do sed -n "/^$n() {/,/^}/p" "$f"; done; }
fns "$SUBJECT" _update_repair_record >> "$W/fn.sh"
fns "${SUBJECT%/*}/cmd_update_backup.sh" _install_package_step >> "$W/fn.sh"
fns "${SUBJECT%/*}/../core/nftban_output.sh" nftban_install_state_is_committed nftban_install_state_field nftban_install_state_classify nftban_install_recovery_class >> "$W/fn.sh"
ln -s "$(command -v grep)" "$W/bin/grep"
mkdir -p "$W/data/state"; REC="$W/data/state/install_state"; printf 'INSTALL_STATE=COMMITTED\nINSTALL_VERSION=1.242.0\n' > "$REC"
[[ -s "$W/fn.sh" ]] && ok "the summary function exists" || no "the summary function is missing"

run_with() { # $1 = exit code of the validator, or "missing"
    rm -f "$W/bin/nftban" "$W/args"
    if [[ "$1" != missing ]]; then
        printf '#!/bin/bash\necho "$*" >> "%s/args"\nexit %s\n' "$W" "$1" > "$W/bin/nftban"
        chmod +x "$W/bin/nftban"
    fi
    local sh; sh=$(command -v bash)
    out=$(PATH="$W/bin" NFTBAN_DATA_DIR="$W/data" _IC_MGR="${MGR-dpkg}" _IC_RECORD=1.242.0 "$sh" -c 'source "$1"; _update_repair_summary $2' _ "$W/fn.sh" "${FLAG-}" 2>&1); rc=$?
}

echo "=== S. the result follows the firewall check ==="
run_with 0
[[ $rc -eq 0 && "$out" == *"The firewall check passed."* ]] && ok "check passed: clean result, exit 0" || no "check passed" "rc=$rc $out"
[[ "$(cat "$W/args" 2>/dev/null)" == "firewall validate" ]] && ok "the validator was asked" || no "the validator was not asked"
for code in 1 2 missing; do
    run_with "$code"
    [[ $rc -eq 1 && "$out" != *"check passed"* ]] && ok "validator $code: no success, exit 1" || no "validator $code" "rc=$rc $out"
    [[ "$out" == *"nftban status"* && "$out" == *"nftban-installer --repair"* ]] && ok "validator $code: names the next commands" || no "validator $code: next commands missing"
done

echo "=== R. v1.242: the record decides when the firewall check passed ==="
rec() { # NAME MGR WANT NOT_WANT RECORD_LINE...
    local n="$1" want="$3" not="$4"; MGR="$2"; shift 4
    if [[ $# -eq 0 ]]; then rm -f "$REC"; else printf '%s\n' "$@" > "$REC"; fi
    run_with 0
    [[ $rc -eq 1 && "$out" == *"$want"* && "$out" != *"$not"* && "$out" != *"Package repair finished"* ]] && ok "$n" || no "$n" "rc=$rc $out"
}
PKG="dpkg -i <the nftban 1.242.0 .deb file>"; RPM="rpm -Uvh --replacepkgs --oldpackage <the nftban 1.242.0 .rpm file>"
rec "not confirmed: finished in part" dpkg "Finished in part: the firewall works, the update was not confirmed." "Not finished" INSTALL_STATE=APPLIED_UNVERIFIED RECOVERY_CLASS=RETRY_FULL_TRANSACTION
rec "not confirmed: the class of the record wins, DEB" dpkg "$PKG" "installer --repair" INSTALL_STATE=APPLIED_UNVERIFIED RECOVERY_CLASS=RETRY_FULL_TRANSACTION
rec "not confirmed: RPM" rpm "$RPM" "dpkg" INSTALL_STATE=APPLIED_UNVERIFIED RECOVERY_CLASS=RETRY_FULL_TRANSACTION
rec "warnings: finished in part, with the reason" dpkg "Reason: some check" "Not finished" INSTALL_STATE=DEGRADED RECOVERY_CLASS=REPAIR "FAILURE_REASON=some check"
rec "warnings: the class of the record wins" dpkg "nftban-installer --repair" "dpkg -i" INSTALL_STATE=DEGRADED RECOVERY_CLASS=REPAIR
rec "stopped: not finished" dpkg "Not finished: the firewall check passed, but the last installation or update stopped (FAILED_REBUILD)" "in part" INSTALL_STATE=FAILED_REBUILD RECOVERY_CLASS=RETRY_FULL_TRANSACTION
rec "no record: not known, with a step that makes one" dpkg "$PKG" "in part"
rec "no record: it is said" rpm "Not known:" "Not finished"
rec "no record and no package: the source" "" "from the source" "dpkg"
rec "a record that contradicts itself: not known" dpkg "Not known:" "in part" INSTALL_STATE=COMMITTED "FAILURE_REASON=x"
for m in rpm dpkg; do
    rec "a finished record of an older version, $m: not known" $m "the last finished installation is NFTBan 1.241.1, the package is 1.242.0" "Not finished" INSTALL_STATE=COMMITTED INSTALL_VERSION=1.241.1
done
rec "the same: the next step is the package" rpm "$RPM" "installer --repair" INSTALL_STATE=COMMITTED INSTALL_VERSION=1.241.1
rec "a finished record without a version: not known" rpm "Not known:" "in part" INSTALL_STATE=COMMITTED
printf 'INSTALL_STATE=COMMITTED\nINSTALL_VERSION=v1.242.0-1\n' > "$REC"; MGR=rpm; run_with 0
[[ $rc -eq 0 ]] && ok "the same version in another spelling is a success" || no "spelling of the version" "rc=$rc $out"
printf 'INSTALL_STATE=COMMITTED\nINSTALL_VERSION=1.242.0\n' > "$REC"; MGR=dpkg; run_with 0
[[ $rc -eq 0 && "$out" == *"Package repair finished"* ]] && ok "control: a finished installation is a success" || no "control" "rc=$rc $out"

echo "=== N. every record that is not finished: state, reason and exactly one way, whatever the firewall check and the flags say ==="
ways() { local n=0; [[ "$out" == *"$PKG"* ]] && n=$((n+1)); [[ "$out" == *"nftban-installer --repair"* ]] && n=$((n+1)); [[ "$out" == *"from the source"* ]] && n=$((n+1)); echo "$n"; }
MGR=dpkg
for st in APPLIED_UNVERIFIED DEGRADED FAILED_REBUILD FAILED_RENDER FAILED_NO_FIREWALL FAILED_AUTHORITY_ABORT REBUILD_REFUSED_BUSY FAILED_CONFIG_INVALID SWITCH_COMPLETE; do
    bad=""
    for cl in REPAIR RETRY_FULL_TRANSACTION NONE ""; do for v in 0 1 2; do for FLAG in 0 1; do
        printf 'INSTALL_STATE=%s\nRECOVERY_CLASS=%s\nFAILURE_REASON=too many entries: set NFTBAN_RULESET_MAX_ELEMENTS\n' "$st" "$cl" > "$REC"; run_with "$v"
        way="$PKG"; [[ "$cl" != REPAIR ]] || way="nftban-installer --repair"
        [[ $rc -eq 1 && "$out" == *"$st"* && "$out" == *"Reason: too many entries: set NFTBAN_RULESET_MAX_ELEMENTS"* && "$out" == *"$way"* && "$(ways)" == 1 ]] || bad+=" [$cl check=$v flag=$FLAG rc=$rc ways=$(ways)]"
        [[ $v -eq 0 || "$out" != *"firewall works"* && "$out" != *"check passed"* ]] || bad+=" [$cl check=$v: says that the firewall works]"
        [[ $FLAG -eq 0 || "$out" == *"not set again"* ]] || bad+=" [$cl flag not named]"
    done; done; done
    [[ -z "$bad" ]] && ok "$st: 24 cases" || no "$st" "$bad"
done
printf 'INSTALL_STATE=COMMITTED\nINSTALL_VERSION=1.242.0\n' > "$REC"
FLAG=1; run_with 0; [[ $rc -eq 1 && "$out" == *"not set again"* && "$out" == *"chattr above"* && "$(ways)" == 0 ]] && ok "finished, but a flag is missing: exit 1, the reason is named" || no "finished with a missing flag" "rc=$rc $out"
FLAG=0; run_with 0; [[ $rc -eq 0 ]] && ok "finished, flags set again: success" || no "finished, flags set again" "rc=$rc $out"
rm -f "$REC"; for v in 0 1; do run_with "$v"; [[ $rc -eq 1 && "$out" == *"Not known"* && "$(ways)" == 1 ]] && ok "no record, firewall check $v: one way" || no "no record, check $v" "rc=$rc $out"; done
unset FLAG

echo "=== W. 'update repair' uses it ==="
body=$(sed -n '/^_cmd_update_repair() {/,/^}/p' "$SUBJECT")
grep -q '_update_repair_summary "$flag" || repair_status=1' <<<"$body" && ok "the summary decides the exit code" || no "the summary is not used"
grep -q 'Repair completed successfully' <<<"$body" && no "unchecked success sentence" || ok "no unchecked success sentence"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
