#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 regression: file type names are read in the C locale
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="stat_type_locale_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="GNU stat translates the text of %F. A stat stub in PATH prints translated type names unless LC_ALL=C is set for the call. With it, nftban_atomic_write must replace an existing file and still refuse a link, and the report writer must write and replace a report. A static check over cli/ and install/ requires LC_ALL=C on every product stat with %F, on the call or exported earlier in the enclosing subshell function; planted controls prove that the check discriminates."
# meta:input="cli/lib/nftban/core/nftban_file_ops.sh, cli/lib/nftban/cli/cmd_report.sh, cli/ and install/ (read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,coreutils,awk,grep,sed"
# meta:inventory.files="cli/lib/nftban/core/nftban_file_ops.sh,cli/lib/nftban/cli/cmd_report.sh"
# meta:inventory.binaries="bash,mktemp,stat,awk,grep,sed,ln"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="stat_type_locale_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="fs-nofollow"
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
unset LC_ALL
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$LIBDIR/../../.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
PASS=0; FAIL=0
ok() { echo "  PASS $1"; PASS=$((PASS+1)); }
no() { echo "  FAIL $1 -- ${2:-}"; FAIL=$((FAIL+1)); }

# --- the stub: real stat, type names translated unless LC_ALL=C is in its environment
mkdir -p "$W/bin" "$W/run" "$W/state" "$W/data"; mkdir -m 0700 "$W/d"
cat > "$W/bin/stat" <<EOF
#!/bin/bash
[[ "\${LC_ALL:-}" != C && "\$*" == *%F* ]] || exec "$(command -v stat)" "\$@"
out=\$("$(command -v stat)" "\$@") || exit
printf '%s\n' "\$out" | sed -e 's/regular empty file/reguläre leere Datei/' -e 's/regular file/reguläre Datei/' -e 's/symbolic link/symbolische Verknüpfung/' -e 's/directory/Verzeichnis/'
EOF
chmod 0755 "$W/bin/stat"
export PATH="$W/bin:$PATH"
[[ "$(stat -c %F "$W/d")" == Verzeichnis && "$(LC_ALL=C stat -c %F "$W/d")" == directory ]] \
    && ok "S0 the stub translates, and not with LC_ALL=C" || no "S0 stub" "$(stat -c %F "$W/d")"

echo "=== W. nftban_atomic_write ==="
aw() { printf '%s\n' "$2" | bash -c 'source "$1"; nftban_atomic_write "$2"' _ "$LIBDIR/core/nftban_file_ops.sh" "$1" 2> "$W/err"; }
echo old > "$W/d/state"
aw "$W/d/state" new; rc=$?
[[ $rc -eq 0 && "$(cat "$W/d/state")" == new ]] && ok "W1 an existing file is replaced" || no "W1 existing file" "rc=$rc $(tail -n 1 "$W/err")"
: > "$W/d/empty"
aw "$W/d/empty" new; rc=$?
[[ $rc -eq 0 && "$(cat "$W/d/empty")" == new ]] && ok "W2 an existing empty file is replaced" || no "W2 empty file" "rc=$rc $(tail -n 1 "$W/err")"
echo keep > "$W/victim"; ln -s "$W/victim" "$W/d/link"
aw "$W/d/link" new; rc=$?
[[ $rc -ne 0 && "$(cat "$W/victim")" == keep ]] && grep -q 'is a symlink' "$W/err" && ok "W3 a link is refused as a link" || no "W3 link" "rc=$rc $(tail -n 1 "$W/err")"

echo "=== R. a report is written ==="
R="$W/log/reports"; mkdir -p "$R"
gen() {
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_DATA_DIR="$W/data" NFTBAN_LOG_DIR="$W/log" NFTBAN_RUN_DIR="$W/run" \
    NFTBAN_STATE_DIR="$W/state" STATS_REPORTS_DIR="" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_report.sh" >/dev/null 2>&1 || true
        nftban_stats_export_json() { echo "{\"report\":{}}" > "$1"; }
        nftban_report_cmd_generate --format json --output "$1"' _ "$1" > "$W/out" 2>&1
}
gen r.json; rc=$?
[[ $rc -eq 0 && "$(cat "$R/r.json" 2>/dev/null)" == '{"report":{}}' ]] && ok "R1 report written" || no "R1 report" "rc=$rc $(tail -n 1 "$W/out")"
[[ -z "$(find "$R" -name '.nftban-report-*')" ]] && ok "R2 no temporary left" || no "R2 temporary left"

echo "=== C. every product stat with %F runs in the C locale ==="
# Prints FILE:LINE of each call without LC_ALL=C. Backslash continuations are joined. An export
# counts only inside a "name() (" function, up to its closing ")" in the first column.
scan() {
    local f
    while IFS= read -r f; do
        awk -v F="${f#"$1"/}" '
            { if (buf == "") start = NR; buf = buf $0
              if (buf ~ /\\$/) { sub(/\\$/, " ", buf); next }
              line = buf; buf = "" }
            line ~ /^[ \t]*#/ { next }
            line ~ /^[A-Za-z_][A-Za-z0-9_]*\(\)[ \t]*\([ \t]*$/ { insub = 1; c = 0 }
            line ~ /^\)/ { insub = 0; c = 0 }
            insub && line ~ /^[ \t]*export LC_ALL=C([ \t]|$)/ { c = 1 }
            { rest = line; gsub(/LC_ALL=C stat /, "", rest)
              if (!c && rest ~ /(^|[^A-Za-z0-9_-])stat [^;]*%F/) print F ":" start
              if (line ~ /(^|[^A-Za-z0-9_-])stat [^;]*%F/) n++ }
            END { print n + 0 > "/dev/stderr" }' "$f"
    done < <(grep -rIlE 'stat .*(\\$|%F)' "$@" --exclude-dir=tests) 2>> "$W/count"
}
: > "$W/count"
hits=$(scan "$ROOT/cli" "$ROOT/install"); n=$(awk '{s += $1} END {print s + 0}' "$W/count")
[[ -z "$hits" ]] && ok "C1 no call without LC_ALL=C" || no "C1 calls without LC_ALL=C" "$(tr '\n' ' ' <<< "$hits")"
(( n > 0 )) && ok "C2 the check saw $n lines" || no "C2 the check saw no call at all"
mkdir "$W/fx"
printf '%s\n' 'a=$(stat -c %F x)' 'a=$(LC_ALL=C stat -c %F x)' 'a=$(stat \' '  -c %F x)' 'f() (' '    export LC_ALL=C' '    stat -c %F x' ')' 'stat -c %F y' '# stat -c %F z' > "$W/fx/x.sh"
[[ "$(scan "$W/fx" | tr '\n' ' ')" == "x.sh:1 x.sh:3 x.sh:9 " ]] && ok "C3 planted calls are found, correct ones are not" || no "C3 planted controls" "$(scan "$W/fx" | tr '\n' ' ')"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
