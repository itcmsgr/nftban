#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 Directories are repaired where they were entered
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="directory_repair_entered_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. Directories are repaired where they were entered. The REAL directory loop of helpers/autoheal.sh, its log file loop, nftban_health_fix_directories, the fallback of nftban_health_fix_permissions and nftban_health_check_botguard run on a temp tree with the account of the test as owner. A missing directory is created and a wrong mode corrected; a link at the name of the directory or of its parent is refused, named, and what it points to stays as it was; the loop goes on. The log loop changes the mode of the opened file only. Without the account or the group the owner stays. The entries for auditors are set on the opened log and on the entered folder. The BotGuard check only reports. Hermetic: temp tree and stubs; no service, no firewall change."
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
# meta:ta.id="directory_repair_entered_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="filesystem"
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

ME="$(id -un)"; GR="$(id -gn)"
tree(){ # a tree below a directory named nftban, and a directory outside of it
    rm -rf "$W/t" "$W/outside"
    mkdir -p "$W/t/nftban/reports/daily" "$W/t/nftban/bad" "$W/outside/daily"
    chmod 0750 "$W/t/nftban" "$W/t/nftban/reports" "$W/t/nftban/reports/daily"; chmod 0777 "$W/t/nftban/bad"
    chmod 0711 "$W/outside" "$W/outside/daily"
}
spec(){ # shell text: the spec array for the given directories
    echo "declare -gA NFTBAN_FHS_DIRECTORIES=()"
    local d; for d in "$@"; do echo "NFTBAN_FHS_DIRECTORIES['$d']='0750|$ME|$GR|x'"; done
}
N="$W/t/nftban"
PRE="set -Eeuo pipefail; IFS=$'\n\t'; $(fn "$L/core/nftban_permissions.sh" _perms_fix_dir); $(fn "$L/core/nftban_permissions.sh" _perms_dirs_scan); $(fn "$L/core/nftban_permissions.sh" _perms_dir_right); perms_log_audit(){ :; }"

echo "== 1. autoheal, directories"
LOOP="$(sed -n '/^fixed_dirs=0/,/^log_info "Permission fixes complete/p' "$L/helpers/autoheal.sh" | sed '/^source .*nftban_permissions.sh/d')"
heal(){ bash -c "$PRE; log_info(){ echo \"I \$*\"; }; log_warn(){ echo \"W \$*\"; }; $(spec "$@"); $LOOP" 2>&1; }
tree; rm -rf "$N/reports/daily"; o="$(heal "$N/reports/daily" "$N/bad" "$N/reports")"
is "a missing directory is created" "$(stat -c %a "$N/reports/daily" 2>/dev/null)" 750
is "a wrong mode is corrected" "$(stat -c %a "$N/bad")" 750
has "both are reported" "$o" "Created missing directory: $N/reports/daily"
o="$(heal "$N/reports/daily" "$N/bad")"; [[ "$o" == *"Fixed"* || "$o" == *"W "* ]] && no "second pass: something to do: $o" || ok "a second pass has nothing to do"
tree; rmdir "$N/reports/daily"; ln -s "$W/outside" "$N/reports/daily"; o="$(heal "$N/reports/daily" "$N/bad")"
is "link at the name: its target keeps the mode" "$(stat -c %a "$W/outside")" 711
has "link at the name: named" "$o" "W Not corrected: $N/reports/daily"
is "link at the name: the loop goes on" "$(stat -c %a "$N/bad")" 750
tree; rm -rf "$N/reports"; ln -s "$W/outside" "$N/reports"; o="$(heal "$N/reports/daily" "$N/reports/weekly" "$N/bad")"
is "link at the parent, directory present: the target keeps the mode" "$(stat -c %a "$W/outside/daily")" 711
[[ -e "$W/outside/weekly" ]] && no "link at the parent, directory missing: created outside" || ok "link at the parent, directory missing: nothing is created outside"
is "link at the parent: both are named" "$(grep -c "^W Not corrected: $N/reports/" <<<"$o")" 2
is "link at the parent: the loop goes on" "$(stat -c %a "$N/bad")" 750

spec1(){ echo "declare -gA NFTBAN_FHS_DIRECTORIES=(['$1']='0750|$2|$3|x')"; }
heal1(){ bash -c "$PRE; log_info(){ echo \"I \$*\"; }; log_warn(){ echo \"W \$*\"; }; $(spec1 "$@"); $LOOP" 2>&1; }
for who in "no_such_user $GR" "$ME no_such_group"; do
    tree; own="$(stat -c %U:%G "$N/bad")"; o="$(IFS=' '; heal1 "$N/bad" $who)"
    is "without the account or group ($who): owner stays, mode is corrected" "$(stat -c '%U:%G %a' "$N/bad")" "$own 750"
    has "without the account or group ($who): it is said" "$o" "does not exist, skipping ownership fix"
    o="$(IFS=' '; heal1 "$N/absent" $who)"; [[ -e "$N/absent" ]] && no "without the account or group ($who): a missing directory is created" || has "without the account or group ($who): a missing directory is not created" "$o" "not created"
done

echo "== 2. autoheal, log files"
CH="$(fn "$L/core/nftban_permissions.sh" perms_opened_file)"
LL="$(sed -n '/^if \[ -d "\${NFTBAN_LOG_DIR}" \]; then/,/^fi/p' "$L/helpers/autoheal.sh" | sed '/-execdir chown/s/.*/        -print 2>\/dev\/null || true/')"
mkdir -p "$W/lg/sub"; for f in a.log b.log-1 c.gz d.log-2.gz keep.txt; do echo x > "$W/lg/$f"; chmod 0604 "$W/lg/$f"; done
echo x > "$W/lg/one.log"; ln "$W/lg/one.log" "$W/lg/two.log"; chmod 0604 "$W/lg/one.log"
timeout 60 bash -c "set -Eeuo pipefail; log_info(){ :; }; log_warn(){ echo \"W \$*\"; }; NFTBAN_LOG_DIR=$W/lg AUDIT_GROUP=$GR; $CH
$LL" > "$W/o" 2>&1
is "log and rotated log: 640" "$(stat -c %a "$W/lg/a.log" "$W/lg/b.log-1" | tr '\n' ' ')" "640 640 "
is "packed logs: 440, also with a date in the name" "$(stat -c %a "$W/lg/c.gz" "$W/lg/d.log-2.gz" | tr '\n' ' ')" "440 440 "
is "another file stays" "$(stat -c %a "$W/lg/keep.txt")" 604
is "a file with two names stays" "$(stat -c %a "$W/lg/one.log")" 604
if [[ -n "$CH" ]]; then
    eval "$CH"; echo s > "$W/secret"; chmod 0600 "$W/secret"
    ln -s "$W/secret" "$W/lg/l.log"; perms_opened_file "$W/lg/l.log" chmod 640; is "a link that came in between is refused" "$? $(stat -c %a "$W/secret")" "2 600"
    ln -s "$W" "$W/lg/dir"; perms_opened_file "$W/lg/dir/secret" chmod 640; is "a directory that became a link is refused" "$? $(stat -c %a "$W/secret")" "2 600"
    mkfifo "$W/lg/f.log"; SECONDS=0; perms_opened_file "$W/lg/f.log" chmod 640; rc=$?
    if [[ $rc -ne 0 && $SECONDS -lt 12 ]]; then ok "a FIFO ends after a few seconds"; else no "FIFO (rc=$rc, $SECONDS s)"; fi
else no "autoheal changes the mode of a log by its name"; fi

echo "== 3. health fix, as root"
root(){ sed 's/\$EUID/0/g; s/${EUID}/0/g'; }
FD="$(fn "$L/core/nftban_health_fixes.sh" nftban_health_fix_directories | root)"
HC="nftban_fhs_load_spec(){ :; }; _nftban_hf_usr_drift(){ :; }; _nftban_hf_usr_check(){ :; }; _nftban_hf_reinstall_cmd(){ echo REINSTALL; }; nftban_health_fix_auditor_acls(){ :; }"
fixd(){ bash -c "$PRE; $HC; $(spec "$@"); $FD
nftban_health_fix_directories" 2>&1; }
tree; rmdir "$N/reports/daily"; o="$(fixd "$N/reports/daily")"; rc=$?
is "a missing directory is created, rc 0" "$rc $(stat -c %a "$N/reports/daily" 2>/dev/null)" "0 750"
tree; rm -rf "$N/reports"; ln -s "$W/outside" "$N/reports"; o="$(fixd "$N/reports/weekly")"; rc=$?
[[ -e "$W/outside/weekly" ]] && no "link at the parent: created outside" || ok "link at the parent: nothing is created outside"
is "link at the parent: rc 1" "$rc" 1
has "link at the parent: the reason is said" "$o" "is a link"
FP="$(fn "$L/core/nftban_health_fixes.sh" nftban_health_fix_permissions | root)"
mkdir -p "$W/nolib/core" "$W/cfg"
fixp(){ bash -c "set -Eeuo pipefail; IFS=$'\n\t'; $HC; NFTBAN_LIB_DIR=$W/nolib NFTBAN_CONFIG_DIR=$W/cfg NFTBAN_LOG_DIR=$W/nolog; $(spec "$@"); $FP
nftban_health_fix_permissions" 2>&1; }
tree; rmdir "$N/reports/daily"; ln -s "$W/outside" "$N/reports/daily"; o="$(fixp "$N/reports/daily")"; rc=$?
is "without the permissions module root changes nothing by name" "$(stat -c %a "$W/outside")" 711
has "it is named, with the way to repair it" "$o" "REINSTALL"
is "and the result is not good" "$rc" 1

echo "== 3b. auditor access, as root"
printf '#!/bin/sh\necho "$2 $(readlink -f "$3")" >> "%s/acl"\n' "$W" > "$W/bin/setfacl"; chmod 755 "$W/bin/setfacl"
AC="$(fn "$L/core/nftban_health_fixes.sh" nftban_health_fix_auditor_acls)"
LA2="[[ ! -r '$L/lib/log_append.sh' ]] || source '$L/lib/log_append.sh'"
acl(){ : > "$W/acl"; bash -c "$LA2; set -Eeuo pipefail; IFS=$'\n\t'; ${CH:-:}; getent(){ :; }; NFTBAN_LOG_DIR=$W/a/nftban_log NFTBAN_DATA_DIR=$W/a/nftban NFTBAN_CONFIG_DIR=$W/a/none; $AC
nftban_health_fix_auditor_acls" 2>&1; }
atree(){ rm -rf "$W/a"; mkdir -p "$W/a/nftban_log" "$W/a/nftban/reports/auditors" "$W/a/out/auditors"; echo x > "$W/a/nftban_log/bans.log"; echo s > "$W/a/secret"; }
atree; acl >/dev/null
is "normal: logs and folders get their entry" "$(sort "$W/acl" | sed "s|$W/a/||" | tr '\n' ';')" "g:nftban-auditor:r nftban_log/bans.log;g:nftban-auditor:rx nftban/reports/auditors;g:nftban-auditor:x nftban;g:nftban-auditor:x nftban/reports;g:nftban-auditor:x nftban_log;"
atree; ln -s "$W/a/secret" "$W/a/nftban_log/ddos.log"; o="$(acl)"; grep -q "a/secret" "$W/acl" && no "link in place of a log: the entry goes to its target" || ok "link in place of a log: its target gets nothing"
has "link in place of a log: it is named" "$o" "ddos.log"
atree; rm -rf "$W/a/nftban/reports"; ln -s "$W/a/out" "$W/a/nftban/reports"; o="$(acl)"; grep -q "a/out" "$W/acl" && no "link in place of reports: the entry goes to its target" || ok "link in place of reports: its target gets nothing"
has "link in place of reports: it is counted" "$o" "2 auditor ACL(s) could not be set"

echo "== 3c. a child process finds no half of the library"
o="$(bash -c "NFTBAN_LIB_DIR='$L' source '$L/core/nftban_permissions.sh' >/dev/null 2>&1; declare -F nftban_permissions_enforce_all >/dev/null && echo loaded; bash -c 'declare -F nftban_permissions_enforce_all nftban_permissions_check >/dev/null && echo inherited; :'" 2>&1)"
is "the function is there after loading, and not in a child without the file" "$o" "loaded"

echo "== 4. BotGuard check, as root"
BG="$(fn "$L/core/nftban_health_checks_modules.sh" nftban_health_check_botguard | root)"
mkdir -p "$W/b/etc/conf.d/botguard" "$W/b/var" "$W/b/log"; touch "$W/b/etc/conf.d/botguard/"{main,allowed_crawlers,denied_crawlers}.conf
o="$(bash -c "HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2; declare -A NFTBAN_HEALTH_ISSUES NFTBAN_HEALTH_RESULTS; NFTBAN_HEALTH_WARNINGS=(); NFTBAN_CONFIG_DIR=$W/b/etc NFTBAN_DATA_DIR=$W/b/var NFTBAN_LOG_DIR=$W/b/log
nftban_module_effective_enabled(){ return 1; }; chown(){ :; }
$BG
nftban_health_check_botguard; echo \"rc=\$? \${NFTBAN_HEALTH_ISSUES[botguard]}\"" 2>&1)"
[[ -e "$W/b/var/botguard" || -e "$W/b/log/botguard" ]] && no "the check created a directory" || ok "the check creates nothing"
has "it is a warning" "$o" "rc=1"
has "with the command that repairs it" "$o" "nftban health fix directories"

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
