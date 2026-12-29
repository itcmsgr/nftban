#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D18: user-named exports are rejected or written to the approved directory
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="export_output_names_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 owner decision D18. The REAL nftban stats export and nftban report generate commands in a sandbox. N: a bad name (space, other extension, leading dot or hyphen, newline, over 128 characters), a path outside the approved directory, a parent path, an existing file and an existing link are each rejected with a reason, exit non-zero, and no file appears or changes. U: --unsafe-allow-tmp is refused by both commands. P: a good name, a full path in the approved directory and an empty name are written there, 0640. S: two runs in the same second write two files. L: the report writer never writes through a link: a link at the final name is replaced and its target keeps its content, a reports directory that is a link is refused in a log directory that other accounts can write, and a failed build leaves the previous report and no temporary file. A: the audit line never follows a link. Sandbox only; no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_stats.sh,cli/lib/nftban/cli/cmd_report.sh,cli/lib/nftban/core/nftban_path_security.sh,cli/lib/nftban/core/nftban_stats_format.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,find,grep,sha256sum,stat"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,find,grep,sha256sum,stat"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="export_output_names_v1241_test"
# meta:ta.owner="metrics"
# meta:ta.module="stats"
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
LIBDIR="${EON_SUBJECT_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
umask 022
D="$W/data"; L="$W/log"; E="$D/exports"; R="$L/reports"; V="$W/victim"
reset() {
    rm -rf "$D" "$L" "$V"
    mkdir -p "$E" "$R" "$V" "$W/run" "$W/state"
    echo "keep" > "$V/file"
    printf '2026-12-01 10:00:00|1|manual|192.0.2.10|test|ban|0\n' > "$L/bans.log"
}
# run <stats|report> args...: the real command function, the real JSON/CSV writers replaced only in
# their data (no nft, no daemon)
run() {
    local cmd="$1"; shift
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$D" NFTBAN_LOG_DIR="$L" NFTBAN_RUN_DIR="$W/run" \
    NFTBAN_STATE_DIR="$W/state" STATS_REPORTS_DIR="" EON_FAIL="${EON_FAIL:-}" EON_CMD="$cmd" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_$EON_CMD.sh" >/dev/null 2>&1 || true
        nftban_stats_export_json() { [[ -z "$EON_FAIL" ]] || return 1; echo "{\"report\":{}}" > "$1"; }
        nftban_stats_export_csv() { echo "Timestamp,ID" > "$1"; echo "x,1" >> "$1"; }
        if [[ "$EON_CMD" == stats ]]; then nftban_stats_cmd_export "$@"; else nftban_report_cmd_generate "$@"; fi
    ' _ "$@" > "$W/out" 2>&1
}
# every regular file and link below the sandbox with its content, without the audit log
snap() { (cd "$W" && find data log victim \( -type f -o -type l \) ! -name security-audit.log -printf '%y %p %l\n' | sort; cd "$W" && find data log victim -type f ! -name security-audit.log -exec sha256sum {} + | sort); }

echo "=== N. bad names and paths are rejected; nothing is written ==="
long=$(printf 'a%.0s' {1..125})
for cmd in stats report; do
    dir="$E"; [[ "$cmd" == report ]] && dir="$R"
    reset; echo "old" > "$dir/taken.json"; ln -s "$V/file" "$dir/link.json"; ln -s "$V/new" "$dir/dangling.json"
    before=$(snap)
    for n in 'my export.json' 'export.txt' 'export' '.json' '.hidden.json' '-x.json' $'a\nb.json' "$long.json" 'a;b.json' \
             "$W/victim/out.json" '/tmp/eon-v1241-never.json' '../out.json' "$dir/../out.json" "$dir/sub/out.json" 'sub/out.json' \
             'taken.json' "$dir/taken.json" 'link.json' 'dangling.json'; do
        run "$cmd" --format json --output "$n"; rc=$?
        if (( rc != 0 )) && grep -q '^  Reason: ' "$W/out" && [[ "$(snap)" == "$before" ]]; then ok "N $cmd rejects $(printf '%q' "$n")"
        elif (( rc != 0 )) && [[ "$(snap)" == "$before" ]]; then no "N $cmd rejects $(printf '%q' "$n") without a reason line"
        else no "N $cmd accepted or changed something for $(printf '%q' "$n")" "rc=$rc"; reset; echo "old" > "$dir/taken.json"; ln -s "$V/file" "$dir/link.json"; ln -s "$V/new" "$dir/dangling.json"; before=$(snap); fi
    done
    run "$cmd" --format json --output out.csv && no "N $cmd wrote a .csv name for --format json" || ok "N $cmd rejects the extension of another format"
done

echo "=== U. --unsafe-allow-tmp is gone ==="
for cmd in stats report; do
    reset; before=$(snap)
    run "$cmd" --format json --unsafe-allow-tmp --output "ok.json"; rc=$?
    (( rc != 0 )) && grep -q 'removed in v1.241' "$W/out" && [[ "$(snap)" == "$before" ]] && ok "U $cmd refuses --unsafe-allow-tmp" || no "U $cmd --unsafe-allow-tmp" "rc=$rc"
done

echo "=== P. good names are written to the approved directory ==="
for cmd in stats report; do
    dir="$E"; [[ "$cmd" == report ]] && dir="$R"
    for f in json csv; do
        reset
        run "$cmd" --format "$f" --output "good-1.$f"; rc=$?
        [[ $rc -eq 0 && -s "$dir/good-1.$f" && "$(stat -c %a "$dir/good-1.$f")" == 640 ]] && ok "P $cmd $f: name" || no "P $cmd $f: name" "rc=$rc $(tail -n 2 "$W/out" | tr '\n' '|')"
        run "$cmd" --format "$f" --output "$dir/good-2.$f"; rc=$?
        [[ $rc -eq 0 && -s "$dir/good-2.$f" ]] && ok "P $cmd $f: full path in the directory" || no "P $cmd $f: full path" "rc=$rc"
        run "$cmd" --format "$f"; rc=$?
        [[ $rc -eq 0 ]] && compgen -G "$dir/report-*.$f" >/dev/null && ok "P $cmd $f: empty name" || no "P $cmd $f: empty name" "rc=$rc"
        [[ -z "$(find "$dir" -name '.*' -type f)" ]] && ok "P $cmd $f: no temporary left" || no "P $cmd $f: temporary left"
    done
done

echo "=== S. v1.242: two runs in the same second give two files, no refusal and no overwrite ==="
mkdir -p "$W/clock"; printf '#!/bin/sh\n[ "$*" = "+%%Y%%m%%d-%%H%%M%%S" ] && { echo 20260101-000000; exit 0; }\nexec "%s" "$@"\n' "$(command -v date)" > "$W/clock/date"; chmod 755 "$W/clock/date"
OLD_PATH="$PATH"; export PATH="$W/clock:$PATH"
for cmd in stats report; do
    dir="$E"; [[ "$cmd" == report ]] && dir="$R"
    reset; run "$cmd" --format json; r1=$?; run "$cmd" --format json; r2=$?
    n=$(find "$dir" -maxdepth 1 -name 'report-20260101-000000*.json' | wc -l)
    [[ "$r1 $r2 $n" == "0 0 2" ]] && ok "S $cmd: both runs written" || no "S $cmd: both runs written" "rc=$r1,$r2 files=$n $(head -n 2 "$W/out" | tr '\n' '|')"
done
export PATH="$OLD_PATH"

echo "=== L. the report writer never writes through a link ==="
html() { # html <output>: the real HTML writer with the shipped template
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$D" NFTBAN_LOG_DIR="$L" NFTBAN_RUN_DIR="$W/run" NFTBAN_STATE_DIR="$W/state" \
    NFTBAN_REPORT_TEMPLATE="$W/tmpl.html" EON_FAIL="${EON_FAIL:-}" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_report.sh" >/dev/null 2>&1 || true
        nftban_stats_export_json() { [[ -z "$EON_FAIL" ]] || return 1; printf "{\n\"report\":{\"hostname\":\"testhost\"}\n}\n" > "$1"; }
        nftban_report_generate_html "$1" "" "" dark' _ "$1" > "$W/out" 2>&1
}
printf '%s\n' '<html><body><script>' '        window.__NFTBAN_DATA__ = {' '            // Placeholder - will be replaced' '        };' '</script>' '</body></html>' > "$W/tmpl.html"
reset; ln -s "$V/file" "$R/r.html"
html "$R/r.html"; rc=$?
[[ $rc -eq 0 && ! -L "$R/r.html" && -s "$R/r.html" && "$(cat "$V/file")" == keep ]] && ok "L1 link at the final name is replaced; its target is unchanged" || no "L1 link at the final name" "rc=$rc $(tail -n 1 "$W/out")"
reset; chmod 0775 "$L"; rmdir "$R"; ln -s "$V" "$R"
html "$R/r.html"; rc=$?
[[ $rc -ne 0 && "$(find "$V" -mindepth 1 | wc -l)" -eq 1 ]] && ok "L2 reports directory that is a link: refused, nothing written behind it" || no "L2 reports directory link" "rc=$rc behind it: $(find "$V" -mindepth 1 -printf '%f ')"
reset; chmod 0775 "$L"; mkdir "$V/daily"; ln -s "$V/daily" "$R/daily"; chmod 0775 "$R"
html "$R/daily/r.html"; rc=$?
[[ $rc -ne 0 && -z "$(find "$V/daily" -mindepth 1)" ]] && ok "L3 linked subdirectory: refused" || no "L3 linked subdirectory" "rc=$rc"
reset; echo "previous" > "$R/r.html"
EON_FAIL=1 html "$R/r.html"; rc=$?
[[ $rc -ne 0 && "$(cat "$R/r.html")" == previous && -z "$(find "$R" -name '.nftban-report-*')" ]] && ok "L4 failed build: previous report kept, no temporary" || no "L4 failed build" "rc=$rc report=$(head -c 20 "$R/r.html") temporaries=$(find "$R" -name '.nftban-report-*' | wc -l)"
reset
html "$R/weekly/r.html"; rc=$?
[[ $rc -eq 0 && -s "$R/weekly/r.html" && "$(stat -c %a "$R/weekly/r.html")" == 640 && "$(stat -c %a "$R/weekly")" == 750 ]] && ok "L5 a missing subdirectory is created 0750, the report 0640" || no "L5 new subdirectory" "rc=$rc $(tail -n 1 "$W/out")"

reset
if NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$D" NFTBAN_LOG_DIR="$L" NFTBAN_RUN_DIR="$W/run" NFTBAN_STATE_DIR="$W/state" bash -c '
    source "$NFTBAN_LIB_DIR/cli/cmd_report.sh" >/dev/null 2>&1 || true
    for m in fhs module port; do source "$NFTBAN_LIB_DIR/core/nftban_report_$m.sh" >/dev/null 2>&1 || true; done
    declare -F _nftban_report_publish >/dev/null || exit 3
    nftban_stats_export_json() { echo "{}" > "$1"; }
    nftban_report_cmd_generate --format json --output after.json' > "$W/out" 2>&1 && [[ -s "$R/after.json" ]]
then ok "L6 the writer still works with the fhs/module/port report libraries loaded after it"; else no "L6 writer replaced by another report library" "$(tail -n 1 "$W/out")"; fi

echo "=== A. the audit line ==="
reset; run stats --format json --output 'bad name.json'
grep -q 'DENIED' "$L/security-audit.log" 2>/dev/null && ok "A1 a rejection is recorded" || no "A1 no audit line"
rm -f "$L/security-audit.log"; ln -s "$V/file" "$L/security-audit.log"
run stats --format json --output 'bad name.json'
[[ "$(cat "$V/file")" == keep ]] && ok "A2 a link at security-audit.log is not followed" || no "A2 audit line written through a link"
echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
