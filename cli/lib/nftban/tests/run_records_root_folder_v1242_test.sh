#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 the records of update and rebuild runs are in a folder of root
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="run_records_root_folder_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="Records of update, install and rebuild runs are written and cleaned below the data folder only; the support bundle and the forensic report read the old place too and say when one cannot be read. Sandbox; no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,find,python3,sort"
# meta:inventory.files=""
# meta:inventory.binaries="bash,find,python3,sort"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="run_records_root_folder_v1242_test"
# meta:ta.owner="update"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'chmod -R u+rwx "$W"; rm -rf -- "$W"' EXIT
umask 022
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '${2:0:300}', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:400})"; fi; }
hasno(){ if [[ "$2" != *"$3"* ]]; then ok "$1"; else no "$1 ('$3' in: ${2:0:400})"; fi; }
export NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_LOG_DIR="$W/log" NFTBAN_STATE_DIR="$W/data/state"
N="$NFTBAN_DATA_DIR/update-runs"; O="$NFTBAN_LOG_DIR/update-runs"
fresh(){ chmod -R u+rwx "$W/data" "$W/log" 2>/dev/null; rm -rf -- "$W/data" "$W/log"; mkdir -p "$W/etc" "$W/data/state" "$W/log"; }
list(){ ( cd "$1" 2>/dev/null && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | paste -sd' ' ); }
u(){ bash -c 'set +e; source "$NFTBAN_LIB_DIR/cli/cmd_update_helpers.sh" 2>/dev/null; trap - ERR; set +eE; _fx_redact(){ cat; }; '"$1" 2>&1; }

echo "== 1. a run is written below the data folder"
fresh; mkdir -p "$O/20260101T000000Z-1"
o="$(u '_forensic_begin 20260102T000000Z-2 update 1 2; echo "$FORENSIC_RUN_DIR"')"
is "the path of the run" "$(tail -1 <<<"$o")" "$N/20260102T000000Z-2"
is "its three files" "$(list "$N/20260102T000000Z-2")" "human.log installer.log run.jsonl"
is "nothing new in the log folder" "$(list "$O")" "20260101T000000Z-1"
is "the folder is closed for others" "$(stat -c %a "$N" | tail -c 2)" "0"
is "the files are not open for others" "$(stat -c %a "$N/20260102T000000Z-2/run.jsonl")" 640
fresh; u '_forensic_begin ../../x/y update 1 2' >/dev/null; is "a run id is one name" "$(list "$N") $(ls -d "$W/x" "$W/data/x" 2>/dev/null)" "______x_y "

echo "== 1b. only a folder of root; a record never decides the result"
b(){ u '_update_log(){ echo "LOG $*"; }; _forensic_begin 20260102T000000Z-2 update 1 2; echo "rc=$? dir=[$FORENSIC_RUN_DIR]"; _forensic_event x y; _forensic_end x COMMITTED 0; echo "rc=$?"'; }
one(){ is "$1: no record there" "$(list "$2")" ""; is "$1: said once" "$(grep -c 'WARN The record of this run' <<<"$3")" 1; has "$1: the run goes on" "$3" "rc=0 dir=[]"; is "$1: at the end too" "$(tail -1 <<<"$3")" "rc=0"; }
fresh; mkdir "$W/data/else"; ln -s "$W/data/else" "$N"; one "a link" "$W/data/else" "$(b)"
fresh; mkdir "$N"; chmod 777 "$N"; one "others can write" "$N" "$(b)"
fresh; mkdir -p "$N/20260102T000000Z-2"; chmod 775 "$N"; o="$(b)"; is "the group can write: nothing written" "$(list "$N/20260102T000000Z-2")" ""
fresh; mkdir "$N"; chmod 777 "$W/data"; one "the folder above is open" "$N" "$(b)"; chmod 755 "$W/data"
fresh; b >/dev/null; is "a folder that is missing is made" "$(stat -c %a "$N")" 2750
if [[ $EUID -eq 0 ]]; then fresh; mkdir "$N"; chown nobody "$N"; one "the folder is another account's" "$N" "$(b)"; else echo "  [NOT_EXECUTED] folder of another account (needs root)"; fi
fresh; b >/dev/null; echo first >> "$N/20260102T000000Z-2/human.log"; b >/dev/null
has "the same run id again: the first record stays" "$(cat "$N/20260102T000000Z-2/human.log")" "first"; is "and the second has its own" "$(list "$N" | wc -w)" 2
if [[ -e /dev/full ]]; then fresh; o="$(u '_update_log(){ echo "LOG $*"; }; _forensic_begin 20260102T000000Z-2 update 1 2; FORENSIC_JSONL=/dev/full; _forensic_event x y; _forensic_event x z; echo "rc=$?"')"; is "full disk: said once" "$(grep -c 'LOG WARN' <<<"$o")" 1; is "full disk: the run goes on" "$(tail -1 <<<"$o")" "rc=0"; fi

echo "== 1c. the installer log is in a folder of the service account: root reads it only as a real file"
G="$NFTBAN_LOG_DIR/installer.log"; SEC='[ERROR] text of another file'
slice(){ u '_forensic_begin 20260102T000000Z-2 update 1 2; '"$1"'; _forensic_installer_slice 20260102T000000Z-2; echo "rc=$?"'; cat "$N/20260102T000000Z-2/installer.log"; }
cls(){ u '_update_classify_warnings "$NFTBAN_LOG_DIR/installer.log" 0; echo "$_NFTBAN_WARN_SOURCE ${_NFTBAN_WARN_REAL} ${_NFTBAN_WARN_REAL_LINES[*]:-}"'; }
fresh; echo "old line" > "$G"; o="$(slice 'printf "%s\n" "=====" "[RUN] nftban-installer x" "a" "b run_id=20260102T000000Z-2" "WARN new line" >> "$NFTBAN_LOG_DIR/installer.log"')"
has "a real file: the part of this run is copied" "$o" "WARN new line"; hasno "a real file: not the older part" "$o" "old line"; is "a real file: read for the warnings" "$(cls)" "READABLE 1 WARN new line"
is "the working copy is gone" "$(find "$W" -name 'nftban_update_ilog*' | wc -l)" 0
echo "$SEC" > "$W/else.txt"
fresh; ln -s "$W/else.txt" "$G"; o="$(slice :)"; is "a link: nothing is copied, the update goes on" "$o" "rc=0"; has "a link: the record says it" "$(cat "$N/20260102T000000Z-2/run.jsonl")" "installer_log_not_read"
is "a link: warnings not known, not zero" "$(cls)" "UNREADABLE 0 "
is "a link: no phase from it" "$(echo '[PHASE] secret start' > "$W/else.txt"; u '_update_installer_phase')" ""
has "a link: the summary says unknown" "$(u '_update_classify_warnings "$NFTBAN_LOG_DIR/installer.log" 0; _update_final_summary OK 1 2 3 0 | grep Warnings:')" "unknown (the installer log could not be read)"
printf '%s\n' one two three "$SEC" > "$W/else.txt"; fresh; echo one > "$G"
o="$(slice 'rm -f "$NFTBAN_LOG_DIR/installer.log"; ln -s "'"$W"'/else.txt" "$NFTBAN_LOG_DIR/installer.log"')"; is "a link made during the run: nothing is copied" "$o" "rc=0"
fresh; mkfifo "$G"; is "a pipe: no waiting, nothing is copied" "$(slice :)" "rc=0"
fresh; is "no log: nothing is copied" "$(slice :)" "rc=0"; has "no log: the record says it" "$(cat "$N/20260102T000000Z-2/run.jsonl")" "installer_log_absent"
fresh; echo x > "$W/data/else.log"; is "nftban_log_read: content and status" "$(bash -c 'source "$NFTBAN_LIB_DIR/lib/log_append.sh"; nftban_log_read "$1"; echo "$?"; nftban_log_read "$1.no"; echo "$?"' _ "$W/data/else.log" | paste -sd' ')" "x 0 1"
mkdir -p "$W/nftban/real"; echo x > "$W/nftban/real/a.log"; ln -s real "$W/nftban/sub"; is "nftban_log_read: a folder that is a link is refused" "$(bash -c 'source "$NFTBAN_LIB_DIR/lib/log_append.sh"; nftban_log_read "$1"; echo "$?"' _ "$W/nftban/sub/a.log")" 1

echo "== 2. cleaning: only run ids, only in the new folder"
fresh; for i in 1 2 3 4 5; do mkdir -p "$N/2026010${i}T000000Z-$i/sub" "$O/2026010${i}T000000Z-$i"; touch -d "2026-01-0$i" "$N/2026010${i}T000000Z-$i" "$O/2026010${i}T000000Z-$i"; done
mkdir -p "$N/keep me" "$N/"$'a\n20260101T000000Z-9' "$N/rebuild-1-2-20260101T000001Z" "$W/other"; touch -d 2026-01-01 "$N/keep me" "$N/"$'a\n20260101T000000Z-9' "$N/rebuild-1-2-20260101T000001Z"
touch "$W/other/file"; ln -s "$W/other" "$N/20260101T000000Z-7"
o="$(NFTBAN_FORENSIC_RETAIN=2 u '_forensic_prune')"; r="$(list "$N")"
has "the newest two stay" "$r" "20260104T000000Z-4 20260105T000000Z-5"; hasno "the others go" "$r" "20260103T000000Z-3"
hasno "a rebuild record counts too" "$r" "rebuild-1-2"
has "another name stays" "$r" "keep me"; is "a name with a line break stays" "$(find "$N" -maxdepth 1 -name $'a\n*' -printf x)" x
is "a link and its target stay" "$([[ -L "$N/20260101T000000Z-7" && -e "$W/other/file" ]] && echo yes)" yes
is "the old place is not cleaned" "$(list "$O" | wc -w)" 5
fresh; mkdir -p "$O"/2026010{1,2,3}T000000Z-1; NFTBAN_FORENSIC_RETAIN=1 u '_forensic_begin 20260109T000000Z-1 update 1 2' >/dev/null; is "nor by a new run" "$(list "$O" | wc -w)" 3

echo "== 3. rebuild"
fresh; echo '{"a":1}' > "$W/v.json"
NFTBAN_RUN_ID=20260102T000000Z-2 bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_rebuild_classify.sh" 2>/dev/null; trap - ERR; set +eE; _rebuild_preserve_regression_evidence "$1" REGRESSION X 1' _ "$W/v.json" >/dev/null 2>&1
is "the record of a rolled back rebuild" "$(list "$N/20260102T000000Z-2")" "regression-post-validator.json"
is "the group can read that record" "$(stat -c %a "$N/20260102T000000Z-2/regression-post-validator.json")" 640
pre(){ NFTBAN_RUN_ID=20260102T000000Z-2 bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_rebuild_classify.sh" 2>/dev/null; trap - ERR; set +eE; _rebuild_preserve_regression_evidence "$1" REGRESSION X 1; echo "rc=$?"' _ "$W/v.json" 2>&1; }
pre >/dev/null; is "a second one in the same run does not replace it" "$(list "$N/20260102T000000Z-2" | wc -w)" 2
fresh; mkdir "$W/data/else"; ln -s "$W/data/else" "$N"; o="$(pre)"; is "a link: nothing written" "$(list "$W/data/else")" ""; has "a link: said" "$o" "evidence not preserved"; is "a link: the rollback stands" "$(tail -1 <<<"$o")" "rc=0"
fresh; mkdir "$W/data/else"; ln -s "$W/data/else" "$NFTBAN_DATA_DIR/rebuild-modules"; o="$(bash -c 'eval "$(sed -n "/^_rebuild_module_evidence_file()/,/^}/p" "$NFTBAN_LIB_DIR/cli/cmd_firewall.sh")"; x="$(_rebuild_module_evidence_file)"; echo "rc=$? file=[$x]"' 2>&1)"; has "modules, a link: no file, rebuild goes on" "$o" "rc=0 file=[]"; has "modules, a link: said" "$o" "WARNING: no record of the module steps"
fresh
o="$(bash -c 'eval "$(sed -n "/^_rebuild_module_evidence_file()/,/^}/p" "$NFTBAN_LIB_DIR/cli/cmd_firewall.sh")"; _rebuild_module_evidence_file')"
has "the output of the modules" "$o" "$NFTBAN_DATA_DIR/rebuild-modules/reapply-"; is "nothing in the log folder" "$(list "$W/log")" ""

echo "== 4. support bundle: both places, newest first over both"
s(){ bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_support.sh" 2>/dev/null; trap - ERR; set +eE; journalctl(){ :; }; '"$1" 2>&1; }
fresh; o="$(s '_support_correlation_header T')"; has "no record at all: NONE" "$o" "latest_run_id=NONE"
mkdir -p "$O/20260101T000000Z-1" "$O/20260103T000000Z-3" "$N/20260102T000000Z-2"
for d in "$O/20260101T000000Z-1" "$O/20260103T000000Z-3" "$N/20260102T000000Z-2"; do echo '{"event":"x"}' > "$d/run.jsonl"; done
touch -d 2026-01-01 "$O/20260101T000000Z-1"; touch -d 2026-01-02 "$N/20260102T000000Z-2"; touch -d 2026-01-03 "$O/20260103T000000Z-3"
o="$(s '_support_correlation_header T')"; has "newest in the old place" "$o" "latest_run_id=20260103T000000Z-3"
touch -d 2026-01-04 "$N/20260102T000000Z-2"; o="$(s '_support_correlation_header T')"; has "newest in the new place" "$o" "latest_run_id=20260102T000000Z-2"
o="$(SUPPORT_UPDATE_RUNS_MAX=2 SUPPORT_LOG_HOURS=1 s '_collect_logs "'"$W/b"'"')"; is "the bundle has the newest two of three" "$(list "$W/b/logs/update-runs")" "20260102T000000Z-2 20260103T000000Z-3"
has "and says what it left out" "$o" "1 older run(s) omitted"
m(){ s 'd="'"$W"'"; eval "$(awk "/# ---- module re-apply evidence/{f=1} /# ---- C: parser/{f=0} f" "$NFTBAN_LIB_DIR/cli/cmd_support.sh" | sed "s/^        local /        declare /; s/^            local /            declare /")"' >/dev/null; cat "$W/module_reapply.txt"; }
fresh; o="$(m)"; has "modules: neither place exists" "$o" "do not exist"
mkdir -p "$NFTBAN_LOG_DIR/rebuild-modules"; echo old-text > "$NFTBAN_LOG_DIR/rebuild-modules/reapply-1.log"; o="$(m)"; has "modules: old place only" "$o" "old-text"
mkdir -p "$NFTBAN_DATA_DIR/rebuild-modules"; echo new-text > "$NFTBAN_DATA_DIR/rebuild-modules/reapply-2.log"; o="$(m)"; has "modules: both" "$o" "records_present=2"; has "modules: new text" "$o" "new-text"

echo "== 4b. no link is followed in the old place"
SAVE_L="$NFTBAN_LOG_DIR"; fresh; export NFTBAN_LOG_DIR="$W/log/nftban"; O="$NFTBAN_LOG_DIR/update-runs"; echo other-text > "$W/other-file"
mkdir -p "$O/20260101T000000Z-1" "$W/elsewhere/20260105T000000Z-5" "$NFTBAN_LOG_DIR/rebuild-modules"; ln -s "$W/other-file" "$O/20260101T000000Z-1/run.jsonl"; echo own-text > "$O/20260101T000000Z-1/human.log"; ln -s "$W/elsewhere/20260105T000000Z-5" "$O/20260105T000000Z-5"
ln -s "$W/other-file" "$NFTBAN_LOG_DIR/rebuild-modules/reapply-1.log"
s '_collect_logs "'"$W/b2"'"' >/dev/null; is "one record, only its real file" "$(list "$W/b2/logs/update-runs"):$(list "$W/b2/logs/update-runs/20260101T000000Z-1")" "20260101T000000Z-1:human.log"
is "nothing of the other file" "$(grep -rl other-text "$W/b2" | wc -l)" 0; hasno "modules: nothing of the other file" "$(m)" "other-text"
rm -rf "$O"; ln -s "$W/elsewhere" "$O"; o="$(s '_support_correlation_header T')"; has "the place itself is a link: UNAVAILABLE" "$o" "latest_run_id=UNAVAILABLE ($O is a link"
has "forensic: UNAVAILABLE too" "$(bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_forensic.sh" 2>/dev/null; trap - ERR; set +eE; FX_SINCE=0; FX_UNTIL=9999999999; _fx_collect_changes; echo "$FX_CHANGES_STATE"' 2>&1)" "UNAVAILABLE(a link, not followed: $O)"
mkdir "$NFTBAN_DATA_DIR/rebuild-modules"; head -c 200000 /dev/zero | tr '\0' x > "$NFTBAN_DATA_DIR/rebuild-modules/reapply-9.log"; hasno "a long record is cut, not called unreadable" "$(m)" "could not be read"
export NFTBAN_LOG_DIR="$SAVE_L"; O="$NFTBAN_LOG_DIR/update-runs"

echo "== 5. forensic report"
f(){ bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_forensic.sh" 2>/dev/null; trap - ERR; set +eE; FX_SINCE=$(date -u -d 2026-01-01 +%s); FX_UNTIL=$(date -u -d 2026-01-05 +%s); _fx_collect_changes; echo "$FX_CHANGES_STATE ${#FX_CHANGES[@]} gap=${FX_CHANGES_GAP-}"; [[ -z "${JS-}" ]] || _fx_changes_gap_json' 2>&1; }
fresh; is "no folder: ABSENT" "$(f)" "ABSENT 0 gap="
mkdir -p "$O/20260102T000000Z-1"; is "old place" "$(f)" "PRESENT 1 gap="
mkdir -p "$N/20260103T000000Z-1"; is "both" "$(f)" "PRESENT 2 gap="
if [[ $EUID -eq 0 ]]; then echo "  [NOT_EXECUTED] folders that cannot be read (root reads all)"; else
    chmod 000 "$O"; is "one cannot be read: said" "$(f)" "PRESENT 1 gap=permission denied: $O"
    has "and in the JSON" "$(JS=1 f)" ",\"incomplete\":\"permission denied: $O\""
    rmdir "$N/20260103T000000Z-1"; o="$(f)"; has "nothing found and one not readable: UNAVAILABLE" "$o" "UNAVAILABLE(permission denied: $O) 0"
    o="$(s '_support_correlation_header T')"; has "support: UNAVAILABLE, not NONE" "$o" "latest_run_id=UNAVAILABLE ($O is not readable)"
    chmod 755 "$O"
fi

echo "== 6. the folder in every list"
for d in update-runs rebuild-modules; do
    has "$d: tmpfiles" "$(cat "$R/install/systemd/tmpfiles.d/nftban.conf")" "d /var/lib/nftban/$d 2750 root nftban -"
    has "$d: shell spec" "$(cat "$L/core/nftban_fhs_spec.sh")" "[\"/var/lib/nftban/$d\"]=\"2750|root|nftban|"
    has "$d: installer" "$(cat "$R/internal/installer/fhs/paths.go")" "{DataDir + \"/$d\", 02750, \"root:nftban\"}"
    is "$d: left out of both sweeps by hand" "$(grep -cE 'perms_sweep (root|nftban) find "\$PERMS_VAR" .*-path "\$PERMS_VAR/'"$d"'" -prune' "$L/core/nftban_permissions.sh")" 2
    has "$d: left out of the sweep of the spec" "$(cat "$R/build/fhs-spec.yaml")" "      - \"/var/lib/nftban/$d\""
done
echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
