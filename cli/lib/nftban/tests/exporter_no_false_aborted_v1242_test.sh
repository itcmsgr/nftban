#!/usr/bin/env bash
# =============================================================================
# NFTBan - the exporter says aborted only when a command failed (v1.242)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="exporter_no_false_aborted_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="FLEET-04: 'nftban-unified-exporter aborted rc=1' was printed on every run of a host whose newest rotated bans.log copy is older than 30 days. The last command of the loop in nftban_banlog_window_files was a comparison, the function returned 1 after all its work, and it runs in a process substitution that inherits the ERR trap of the exporter. E: the REAL exporter entrypoint on rotation layouts (old only, old and new, just rotated with an empty live log, empty copies, no copies): no 'aborted' line and the window counters equal the rows of the files. C: every function that the exporter modules and the bans.log reader call in a process substitution (list read from the source), under the exporter's own trap, with nothing to report: no 'aborted'. N (negative): a command that really fails is still reported, in a process substitution and in the main run. Temp dirs, fake nft/ip/hostname, reserved documentation IPs, no traffic or firewall change."
# meta:input="cli/lib/nftban/exporters/*.sh, cli/lib/nftban/lib/nftban_banlog_history.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,gzip,stat,awk,date,jq"
# meta:inventory.files="cli/lib/nftban/exporters/nftban_unified_exporter.sh,cli/lib/nftban/lib/nftban_banlog_history.sh"
# meta:inventory.binaries="bash,gzip,stat,awk,date,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="exporter_no_false_aborted_v1242_test"
# meta:ta.owner="metrics"
# meta:ta.module="unified-exporter"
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
LIBDIR="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }
W="$(mktemp -d)"; trap 'rm -rf "${W:?}"' EXIT
EXP="$LIBDIR/exporters/nftban_unified_exporter.sh"
HIST="$LIBDIR/lib/nftban_banlog_history.sh"
for t in gzip stat awk date jq; do command -v "$t" >/dev/null 2>&1 || { echo "FATAL: $t needed" >&2; exit 2; }; done
now=$(date +%s); D=86400

mkdir -p "$W/etc/conf.d" "$W/bin" "$W/badbin"
printf '#!/bin/bash\ncase "$*" in *"list ruleset"*|*"list set"*|*"list table"*) echo "{\\"nftables\\":[]}";; esac\nexit 0\n' > "$W/bin/nft"
printf '#!/bin/bash\n[[ "$(basename "$0")" == hostname ]] && echo testhost\nexit 0\n' > "$W/bin/ip"
cp "$W/bin/ip" "$W/bin/hostname"
printf '#!/bin/bash\nexit 7\n' > "$W/badbin/date"
chmod 0755 "$W/bin"/* "$W/badbin"/*

# run <log dir> <run number before> [extra PATH dir]: output in $W/out, metrics in $W/metrics
run() {
    local c="$W/cache"; rm -rf "$c"; mkdir -p "$c"; echo "$2" > "$c/collection.run_count"
    env -i PATH="${3:+$3:}$W/bin:/usr/sbin:/usr/bin:/bin" HOME="$W" \
        NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIBDIR" _NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_RUN_DIR="$W/run" \
        NFTBAN_LOG_DIR="$1" NFTBAN_CACHE_DIR="$c" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_JSON_CACHE_DIR="$c/metrics" NFTBAN_EXPORT_PROMETHEUS=false \
        NFTBAN_PROMETHEUS_TEXTFILE_DIR="$W/prom" NFTBAN_COLLECT_JITTER_ENABLED=false \
        bash "$EXP" > "$W/out" 2>&1; RC=$?
    cp "$c/metrics.cache" "$W/metrics" 2>/dev/null || : > "$W/metrics"
}
val() { awk -v k="$1" '$1 == k { v = $2 } END { print v }' "$W/metrics"; }

# rows <seconds ago> <count>: BANNED rows, one second apart, oldest first
rows() { local i; for (( i = $2; i > 0; i-- )); do
    printf '%s|login|192.0.2.%d|UNK|BANNED|r|id%s-%s|900|temp\n' "$(date -d "@$(( now - $1 - i ))" '+%Y-%m-%d|%H:%M:%S')" "$i" "$1" "$i"; done; }
put() { # <file> <mtime seconds ago> <text>
    if [[ "$1" == *.gz ]]; then printf '%s' "$3" | gzip -c > "$1"; else printf '%s' "$3" > "$1"; fi
    touch -d "@$(( now - $2 ))" "$1"; }
day() { date -d "@$(( now - $1 ))" +%Y%m%d; }
layout() {
    local d="$W/log"; rm -rf "$d"; mkdir -p "$d"
    local nl=$'\n' old new live
    old="$(rows $((40*D)) 9)$nl"; new="$(rows $((3*D)) 7)$nl"; live="$(rows 7200 5)$nl"
    put "$d/bans.log" 0 "$live"
    case "$1" in
        none)         ;;
        old-only)     put "$d/bans.log-$(day $((40*D))).gz" $((40*D)) "$old" ;;
        old-numbered) put "$d/bans.log.2.gz" $((70*D)) "$old"; put "$d/bans.log.1" $((40*D)) "$old" ;;
        old-and-new)  put "$d/bans.log-$(day $((40*D))).gz" $((40*D)) "$old"; put "$d/bans.log-$(day $((3*D)))" $((3*D)) "$new" ;;
        just-rotated) put "$d/bans.log.2.gz" $((40*D)) "$old"; put "$d/bans.log.1" 0 "$new$live"; put "$d/bans.log" 0 "" ;;
        empty-copies) put "$d/bans.log.2.gz" $((40*D)) ""; put "$d/bans.log.1" $((3*D)) "" ;;
        no-newline)   put "$d/bans.log.1" $((3*D)) "${new%"$nl"}"; put "$d/bans.log.2" $((40*D)) "$old" ;;
    esac
}

echo "--- E. the real exporter ---"
# layout, expected 24 h, expected 30 d (rows younger than 30 days in ALL files)
while read -r lay h24 d30; do
    layout "$lay"
    # run 59 -> 60: live, extended and inventory groups
    run "$W/log" 59
    if grep -q 'aborted' "$W/out"; then no "E $lay: false 'aborted' line" "$(grep -m1 aborted "$W/out")"
    elif [[ $RC -ne 0 || "$(val nftban_bans_last_24h)" != "$h24" || "$(val nftban_bans_30d)" != "$d30" ]]; then
        no "E $lay: counters" "rc=$RC 24h=$(val nftban_bans_last_24h) want $h24, 30d=$(val nftban_bans_30d) want $d30; $(tail -1 "$W/out")"
    else ok "E $lay: no 'aborted', 24h=$h24 30d=$d30 (every row counted once)"; fi
    [[ "$lay" == none ]] && cut -d' ' -f1 "$W/metrics" | sort -u > "$W/names.none"
    [[ "$lay" == old-only ]] && cut -d' ' -f1 "$W/metrics" | sort -u > "$W/names.old"
done <<'EOF'
none 5 5
old-only 5 5
old-numbered 5 5
old-and-new 5 12
just-rotated 5 12
empty-copies 5 5
no-newline 5 12
EOF
n=$(grep -c . "$W/names.none")
if (( n > 50 )) && cmp -s "$W/names.none" "$W/names.old"; then ok "E the metric list is complete with an old copy ($n names, same as without)"
else no "E metric list differs" "$(diff "$W/names.none" "$W/names.old" | tr '\n' ' ') n=$n"; fi

echo "--- C. functions called in a process substitution, nothing to report ---"
TRAP="$(grep -m1 "^trap 'rc=" "$EXP")"
[[ "$TRAP" == *aborted*ERR ]] || no "C the exporter trap was not found"
fns="$(grep -hoE '< <\([a-z_]+' "$EXP" "$LIBDIR"/exporters/nftban_unified_exporter_*.sh "$LIBDIR"/exporters/nftban_exporter_json_compat.sh "$HIST" |
       sed 's/< <(//' | sort -u | while read -r f; do grep -qE "^$f\(\)" "$LIBDIR"/exporters/*.sh "$HIST" && echo "$f"; done)"
[[ "$fns" == *nftban_banlog_window_files* ]] || no "C list of functions" "$fns"
# under_trap <shell code>: set -E and the exporter's trap, modules loaded, then the code
under_trap() {
    {
        printf '%s\n' 'set -Eeuo pipefail'
        printf '%s\n' 'for m in helpers collect; do source "$NFTBAN_LIB_DIR/exporters/nftban_unified_exporter_$m.sh" >/dev/null 2>&1; done'
        printf '%s\n' "$TRAP" "$1" 'echo END'
    } > "$W/under_trap.sh"
    env -i PATH="$W/bin:/usr/sbin:/usr/bin:/bin" HOME="$W" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIBDIR" _NFTBAN_LIB_DIR="$LIBDIR" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" L="$W/log" CUT=$(( now - 30*D )) bash "$W/under_trap.sh" 2>&1
}
for f in $fns; do
    case "$f" in
        nftban_banlog_window_files)   args='"$L/bans.log" "$CUT"' ;;
        *)                            args='"$L/bans.log" "$L"' ;;
    esac
    for lay in none old-only empty-copies; do
        layout "$lay"
        r="$(under_trap "while read -r _; do :; done < <($f $args)")"
        if [[ "$r" == END ]]; then ok "C $f, $lay: quiet"; else no "C $f, $lay" "$r"; fi
    done
done

echo "--- N. a real failure is still reported ---"
r="$(under_trap 'f() { cat /nonexistent/x 2>/dev/null; echo never; }; while read -r _; do :; done < <(f)')"
[[ "$r" == *"aborted rc=1"*"cmd=[cat /nonexistent/x"* && "$r" != *never* ]] && ok "N1 a failing command in a process substitution is reported" || no "N1" "$r"
layout old-only; run "$W/log" 0 "$W/badbin"
[[ $RC -ne 0 ]] && grep -q 'aborted rc=7' "$W/out" && ok "N2 a failing command of the run: 'aborted rc=7', exit $RC" || no "N2" "rc=$RC $(head -3 "$W/out")"

echo "=== PASS=$PASS FAIL=$FAIL ==="
(( FAIL == 0 ))
