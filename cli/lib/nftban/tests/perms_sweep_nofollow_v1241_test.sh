#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 FS-NOFOLLOW: permissions enforce never repairs through a link in a service directory
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="perms_sweep_nofollow_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 FS-NOFOLLOW-001. The REAL nftban_permissions.sh sweeps of /var/lib/nftban, /var/cache/nftban and the Suricata log directory, sourced in a sandbox with recording chown, chmod and runuser on PATH. C: chown runs with -h on ./name inside the directory, never on a full path. M: chmod runs only as the owning account (through runuser). R: when the account switch is refused, nothing is changed as root, the row is reported as not applied with the command for a root shell and counted. Q: without drift a refused switch reports nothing and returns 0. H: a hard-linked file is reported, not re-owned. D: spec directories: a link as last component, a link as parent, a dangling link and a name swapped during the walk are refused, named and counted, nothing changes behind them; real directories are created and corrected, only on the directory that was entered. A: the auditor report mode is checked, not changed, and the installer repair is named. L: the audit log line is not written through a link. Sandbox only; no firewall change."
# meta:input="cli/lib/nftban/core/nftban_permissions.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,find,grep,sed,stat,dd"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,find,grep,sed,stat,dd"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="perms_sweep_nofollow_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="permissions"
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
LIBDIR="${PSN_SUBJECT_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
umask 022
V="$W/var"; K="$W/cache"; L="$W/log"
ME=$(id -un); GR=$(id -gn)
getent passwd daemon >/dev/null && getent group daemon >/dev/null || { echo "NOT_EXECUTED: no daemon account (precondition, not a verdict)"; exit 2; }
mkdir -p "$W/bin"
# chown only records (an unprivileged test cannot chown); chmod records and acts; runuser records the
# account for its child, or refuses when REFUSE=1
cat > "$W/bin/chown" <<EOF
#!/bin/bash
echo "chown \$* cwd=\$PWD as=\${AS:-root}" >> "$W/calls"
EOF
cat > "$W/bin/chmod" <<EOF
#!/bin/bash
echo "chmod \$* cwd=\$PWD as=\${AS:-root}" >> "$W/calls"
exec $(command -v chmod) "\$@"
EOF
cat > "$W/bin/runuser" <<'EOF'
#!/bin/bash
[[ "${REFUSE:-0}" != 1 ]] || { echo "runuser: cannot set user id: Operation not permitted" >&2; exit 1; }
[[ "$1" == -u && "$3" == -- ]] || exit 2
u="$2"; shift 3; AS="$u" exec "$@"
EOF
/bin/chmod 755 "$W/bin/"*
reset() {
    rm -rf "$V" "$K" "$L" "$W/calls"; mkdir -p "$V/banned" "$V/reports/auditors" "$K/health" "$L"; : > "$W/calls"
    echo a > "$V/banned/list.txt"; echo c > "$K/health/s.json"
    /bin/chmod 0644 "$V/banned/list.txt" "$K/health/s.json"
}
# run <account:group that stands in for nftban> <function>
run() {
    local a="${1%:*}" g="${1#*:}" fn="$2"
    sed -e "s/nftban:nftban/$a:$g/g" -e "s/-user nftban /-user $a /g" -e "s/-group nftban /-group $g /g" \
        -e "s/root:nftban-auditor/$a:$g/g" -e "s/-user root -o ! -group nftban-auditor/-user $a -o ! -group $g/g" \
        -e "s#PERMS_CACHE=\"/var/cache/nftban\"#PERMS_CACHE=\"$K\"#" "$LIBDIR/core/nftban_permissions.sh" > "$W/subject.sh"
    PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_VAR_DIR="$V" NFTBAN_DATA_DIR="$V" NFTBAN_LOG_DIR="$L" bash -c '
        source "$1" >/dev/null 2>&1 || true
        rc=0; "$2" || rc=$?
        echo "FAILS=${_PERMS_RUN_FAILS:-0} RC=$rc VAR=$PERMS_VAR"' _ "$W/subject.sh" "$fn" > "$W/out" 2>&1
}

echo "=== C. chown: inside the directory, on the name itself ==="
reset; run daemon:daemon perms_enforce_var_files
grep -q "VAR=$V$" "$W/out" || no "the sandbox directory is not the subject: the results below prove nothing" "$(tail -n 1 "$W/out")"
grep -qF "chown -h daemon:daemon ./list.txt cwd=$V/banned as=root" "$W/calls" && ok "C1 var: chown -h ./list.txt inside banned/" || no "C1 var" "$(grep chown "$W/calls" | head -n 2)"
grep -qE '^chown .* /' <(grep -v 'chown -h daemon:daemon [^ ]*/permissions_audit.log ' "$W/calls") && no "C2 a chown got a full path" "$(grep -E '^chown .* /' "$W/calls" | grep -v permissions_audit.log | head -n 1)" || ok "C2 var: no chown on a full path"
reset; run daemon:daemon perms_enforce_cache_files
grep -qF "chown -h daemon:daemon ./s.json cwd=$K/health" "$W/calls" && grep -qF "chown -h daemon:daemon ./health cwd=$K " "$W/calls" && ok "C3 cache: files and directories" || no "C3 cache" "$(grep chown "$W/calls" | head -n 3)"

echo "=== M. chmod: only as the owning account ==="
for p in "var $V/banned/list.txt" "cache $K/health/s.json"; do
    reset; run "$ME:$GR" "perms_enforce_${p%% *}_files"
    f="${p#* }"
    [[ "$(stat -c %a "$f")" == 640 ]] && grep -q '^chmod .* as=nftban$' "$W/calls" && ! grep -q '^chmod .* as=root$' "$W/calls" \
        && ok "M ${p%% *}: 0640 set, as nftban" || no "M ${p%% *}" "mode=$(stat -c %a "$f") $(grep chmod "$W/calls" | head -n 2)"
done

echo "=== R. refused account switch: nothing as root, reported and counted ==="
reset; REFUSE=1 run "$ME:$GR" perms_enforce_var_files
[[ "$(stat -c %a "$V/banned/list.txt")" == 644 ]] && ! grep -q '^chmod' "$W/calls" && ok "R1 no fallback to root" || no "R1 changed as root" "$(grep chmod "$W/calls" | head -n 1)"
grep -q "not applied: 1 entry(ies) need 0640, first: $V/banned/list.txt .*Run: nftban permissions enforce" "$W/out" && ok "R2 row and command named" || no "R2 no not-applied line" "$(tail -n 3 "$W/out")"
grep -q 'FAILS=1 ' "$W/out" && ok "R3 counted once" || no "R3 count" "$(tail -n 1 "$W/out")"

echo "=== W. started in a directory the account cannot enter (root's home) ==="
if [[ $EUID -ne 0 ]]; then
    reset; mkdir -p "$W/home"; ( cd "$W/home" && /bin/chmod 0000 "$W/home" && run "$ME:$GR" perms_enforce_var_files ); /bin/chmod 0700 "$W/home"
    [[ "$(stat -c %a "$V/banned/list.txt")" == 640 ]] && ok "W the mode is still repaired" || no "W not repaired" "$(tail -n 2 "$W/out")"
else echo "  - W needs an unprivileged account (precondition, not a verdict)"; fi

echo "=== Q. no drift: a refused switch is not an alarm ==="
reset; /bin/chmod 0640 "$V/banned/list.txt"; REFUSE=1 run "$ME:$GR" perms_enforce_var_files
grep -q 'FAILS=0 ' "$W/out" && ! grep -q 'not applied' "$W/out" && ok "Q nothing reported, nothing counted" || no "Q" "$(tail -n 2 "$W/out")"

echo "=== N. a file that appears while the sweep runs ==="
# chmod creates one more 0644 file after its first call, as an exporter does with its temporary file
reset; cp "$W/bin/chmod" "$W/chmod.keep"
cat > "$W/bin/chmod" <<EOF
#!/bin/bash
echo "chmod \$* cwd=\$PWD as=\${AS:-root}" >> "$W/calls"
$(command -v chmod) "\$@"; rc=\$?
[[ -e "$V/banned/new.tmp" ]] || { echo n > "$V/banned/new.tmp"; $(command -v chmod) 0644 "$V/banned/new.tmp"; }
exit \$rc
EOF
run "$ME:$GR" perms_enforce_var_files; mv "$W/chmod.keep" "$W/bin/chmod"
[[ "$(stat -c %a "$V/banned/new.tmp" 2>/dev/null)" == 640 ]] && grep -q 'FAILS=0 ' "$W/out" && ok "N repaired in the same run, not counted as a failure" || no "N late file" "mode=$(stat -c %a "$V/banned/new.tmp" 2>&1) $(tail -n 1 "$W/out")"

echo "=== H. hard link ==="
reset; ln "$V/banned/list.txt" "$W/second-name"; run daemon:daemon perms_enforce_var_files
! grep -q '^chown .*list.txt' "$W/calls" && grep -q "need daemon:daemon, first: $V/banned/list.txt" "$W/out" && ok "H not re-owned, reported" || no "H hard link" "$(grep chown "$W/calls" | head -n 1)"
rm -f "$W/second-name"

echo "=== A. auditor reports: mode checked, not changed ==="
reset; /bin/chmod 0640 "$V/banned/list.txt"; echo r > "$V/reports/auditors/r.txt"; /bin/chmod 0600 "$V/reports/auditors/r.txt"; run "$ME:$GR" perms_enforce_var_files
[[ "$(stat -c %a "$V/reports/auditors/r.txt")" == 600 ]] && ! grep -q '^chmod' "$W/calls" && ok "A1 not changed by name" || no "A1 changed" "$(grep chmod "$W/calls" | head -n 1)"
grep -q "not applied: 1 entry(ies) need 0660, first: $V/reports/auditors/r.txt. Run: /usr/lib/nftban/bin/nftban-installer --repair" "$W/out" && grep -q 'FAILS=1 ' "$W/out" && ok "A2 reported with the installer repair, counted" || no "A2" "$(tail -n 2 "$W/out")"

echo "=== D. directories of the spec ==="
# dirs <path mode>...: perms_enforce_from_fhs_spec with these rows only, owner = this account
dirs() {
    PATH="$W/bin:$PATH" PERMS_DRYRUN="${DRY:-0}" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_VAR_DIR="$V" NFTBAN_DATA_DIR="$V" NFTBAN_LOG_DIR="$L" OG="$ME|$GR" bash -c '
        source "$1" >/dev/null 2>&1 || true; shift
        NFTBAN_FHS_DIRECTORIES=()
        while [[ $# -gt 0 ]]; do NFTBAN_FHS_DIRECTORIES["$1"]="$2|$OG|x"; shift 2; done
        rc=0; perms_enforce_from_fhs_spec || rc=$?
        echo "RC=$rc"; rc=0; nftban_permissions_check >/dev/null 2>&1 || rc=$?; echo "CHECK=$rc"' _ "$LIBDIR/core/nftban_permissions.sh" "$@" > "$W/out" 2>&1
}
R="$W/tree/var/log/nftban"; DEST="$W/rootonly"
tree() { rm -rf "$W/tree" "$DEST"; mkdir -p "$R" "$DEST/daily"; /bin/chmod 0700 "$DEST" "$DEST/daily"; : > "$W/calls"; }
same() { [[ "$(stat -c %a "$DEST")" == 700 && "$(stat -c %a "$DEST/daily")" == 700 && "$(ls "$DEST")" == daily ]]; }
tree; ln -s "$DEST" "$R/reports"; dirs "$R/reports" 0770
same && ok "D1 link as last component: destination unchanged" || no "D1 destination changed" "$(stat -c %a "$DEST")"
grep -q "not applied: .*first: $R/reports (refused: $R/reports is a link)" "$W/out" && grep -q '^RC=1' "$W/out" && ok "D1b named, not OK" || no "D1b not reported" "$(tail -n 3 "$W/out")"
grep -q '^CHECK=1' "$W/out" && ok "D1c permissions check reports the link" || no "D1c check says OK"
tree; ln -s "$DEST" "$R/reports"; dirs "$R/reports/daily" 0750 "$R/reports/weekly" 0750
same && ok "D2 link as parent: nothing changed or created behind it" || no "D2 changed behind the link" "daily=$(stat -c %a "$DEST/daily") $(ls "$DEST")"
[[ "$(grep -c "not applied: .*$R/reports is a link" "$W/out")" == 2 ]] && ok "D2b both rows named" || no "D2b" "$(tail -n 3 "$W/out")"
tree; ln -s "$W/absent" "$R/reports"; dirs "$R/reports" 0750
[[ ! -e "$W/absent" && -L "$R/reports" ]] && grep -q "is a link" "$W/out" && ok "D3 dangling link: nothing created, refused" || no "D3 dangling link" "$(ls -d "$W/absent" 2>&1) $(tail -n 2 "$W/out")"
tree; mkdir -m 0700 "$R/reports"; dirs "$R/reports" 0750 "$R/a b/new" 2750
[[ "$(stat -c %a "$R/reports")" == 750 && "$(stat -c %a "$R/a b/new")" == 2750 ]] && grep -q '^RC=0' "$W/out" && ok "D4 real directories corrected and created (parent of this account)" || no "D4" "$(stat -c '%a %n' "$R"/* "$R/a b/new" 2>&1) $(tail -n 3 "$W/out")"
grep -qE '^(chmod|chown) .*/' <(sed 's/ cwd=.*//' "$W/calls" | grep -v permissions_audit) && no "D5 a path name reached chown/chmod" "$(grep -E '^ch' "$W/calls" | head -n 1)" || ok "D5 chown and chmod act on . only"
tree; mkdir -m 2750 "$R/reports"; /bin/chmod 2750 "$R/reports"; dirs "$R/reports" 0750
[[ "$(stat -c %a "$R/reports")" == 750 ]] && ok "D6 a setgid bit the spec does not have is removed" || no "D6 setgid kept" "$(stat -c %a "$R/reports")"
: > "$W/calls"; dirs "$R/reports" 0750; [[ ! -s "$W/calls" ]] && grep -q '^RC=0' "$W/out" && ok "D7 nothing to do: no chown, no chmod" || no "D7" "$(head -n 2 "$W/calls")"
tree; echo f > "$R/reports"; dirs "$R/reports" 0750; grep -q "is not a directory" "$W/out" && [[ -f "$R/reports" ]] && ok "D8 a file at the name is refused" || no "D8" "$(tail -n 2 "$W/out")"
tree; DRY=1 dirs "$R/reports" 0750; [[ ! -e "$R/reports" ]] && grep -q "DRYRUN: create" "$W/out" && ok "D9 dry run creates nothing" || no "D9" "$(tail -n 2 "$W/out")"
# D10 the name is swapped for a link between lstat and chdir (a stat on PATH does it at that moment)
tree; mkdir -m 0700 "$R/reports"
cat > "$W/bin/stat" <<EOF
#!/bin/bash
o="\$($(command -v stat) "\$@")"; rc=\$?
[[ "\${@: -1}" == ./reports && ! -L "$R/reports" ]] && { mv "$R/reports" "$R/old"; ln -s "$DEST" "$R/reports"; }
printf '%s\n' "\$o"; exit \$rc
EOF
/bin/chmod 755 "$W/bin/stat"; dirs "$R/reports" 0770; rm -f "$W/bin/stat"
same && [[ -L "$R/reports" ]] && grep -q "changed while it was opened" "$W/out" && ok "D10 swapped during the walk: refused, destination unchanged" || no "D10 swap" "$(stat -c %a "$DEST") $(tail -n 3 "$W/out")"

echo "=== L. audit log ==="
reset; echo keep > "$W/victim"; ln -s "$W/victim" "$L/permissions_audit.log"; run "$ME:$GR" perms_enforce_var_files
[[ "$(cat "$W/victim")" == keep ]] && ok "L1 a link is not written through" || no "L1 written through a link"
reset; run "$ME:$GR" perms_enforce_var_files
grep -q 'EXEC' "$L/permissions_audit.log" 2>/dev/null && ok "L2 the audit log is still written" || no "L2 no audit log"
echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
