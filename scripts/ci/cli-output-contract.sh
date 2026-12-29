#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan v1.242 - output contract of every registered command, on the INSTALLED package
# =============================================================================
# meta:name="cli-output-contract"
# meta:type="script"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-CLI-BANNER-CONTRACT-INCONSISTENT-AND-MACHINE-OUTPUT-CONTAMINATED. Generated from the installed commands.registry.yml: every path needs an output_class (own or inherited) and the same class in data/command_output_classes.tsv. Read-only paths (mutates: false) run for real, all others only with --help. CLASS; TTY: exactly one banner at the top with the registered label for text for a person, none for the other classes; HEAD: no second product heading; PIPE: no banner without a terminal; CAPTURE: NFTBAN_BANNER_MODE=capture gives one banner and an exit code line that equals the exit code; RUN: no timeout, no signal, no exit code 125 or higher and no crash text in any of the runs; JSON: with --json the standard output is one valid JSON document, or empty when the exit code is not 0; JSONTTY and QUIET: no banner on a terminal with --json / --quiet; SRC: no own product box outside core/nftban_output.sh. Known exceptions: scripts/ci/data/cli-output-contract-exceptions.tsv, at most MAX_EXCEPTIONS lines."
# meta:inventory.files=""
# meta:inventory.binaries="bash,timeout,grep,jq,yq,mktemp,sed,awk,script,stty,xargs"
# meta:inventory.env_vars="NFTBAN_BIN,NFTBAN_CONTRACT_REGISTRY,NFTBAN_CONTRACT_ONLY,NFTBAN_CONTRACT_JOBS,NFTBAN_CONTRACT_OUT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="only the read-only commands that ask it themselves (update check, geoip config test-download)"
# meta:inventory.privileges="root"
# =============================================================================
# Usage: cli-output-contract.sh            all paths
#        NFTBAN_CONTRACT_ONLY='^feeds'     only the paths that match this expression
#        NFTBAN_CONTRACT_OUT=<dir>         keep the captured outputs there
# errexit is off on purpose: every check records its own verdict.
set -uo pipefail
export LC_ALL=C.UTF-8
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export NFTBAN="${NFTBAN_BIN:-/usr/sbin/nftban}"
LIB=/usr/lib/nftban
REG="${NFTBAN_CONTRACT_REGISTRY:-/etc/nftban/commands.registry.yml}"
EXC="$HERE/data/cli-output-contract-exceptions.tsv"
MAX_EXCEPTIONS=91
YQ="$LIB/bin/yq"; [[ -x "$YQ" ]] || YQ=yq
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export OUT="${NFTBAN_CONTRACT_OUT:-$W/out}"
mkdir -p "$OUT"
unset NFTBAN_BANNER_DONE NFTBAN_BANNER_MODE NFTBAN_NO_BANNER NFTBAN_QUIET NO_COLOR

for b in jq script timeout "$YQ" "$NFTBAN"; do
    command -v "$b" >/dev/null 2>&1 || { echo "[FAIL] SETUP $b is missing: nothing was checked"; exit 1; }
done

# path TAB class TAB label TAB real|help
"$YQ" -o=json '.' "$REG" | jq -r '
  def w($p; $canon; $class; $mut):
    (.output_class // $class) as $c
    | ((if has("mutates") then .mutates else $mut end)) as $m
    | ([$p, $c, $canon, (if $m == false then "real" else "help" end)] | join("\t")),
      ((.subcommands // {}) | to_entries[] | .key as $k | (.value // {}) as $v
        | ($k, ($v.aliases // [])[]) as $n
        | $v | w($p + " " + $n; $canon + " " + $k; $c; "unknown"));
  to_entries[] | select(.key | IN("_metadata", "global_options", "standard_params") | not)
  | select(.value | type == "object") | .key as $k | .value as $v
  | ($k, ($v.aliases // [])[]) as $n | $v | w($n; $k; "none"; "unknown")
' > "$W/paths" || { echo "[FAIL] SETUP registry not readable: $REG"; exit 1; }
[[ -s "$W/paths" ]] || { echo "[FAIL] SETUP no command in $REG"; exit 1; }

# the crash text of installed-cli-readonly-checks.sh
FATAL='ERROR: Script failed|unbound variable|command not found|syntax error|bad array subscript|panic:|nil pointer dereference|SIGSEGV'
TAGLINE='^[^A-Za-z]*\| Open-source Linux Firewall & IPS for nftables'
strip(){ sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' -e 's/\r//g' "$1"; }
banners(){ strip "$1" | grep -cE "$TAGLINE" || true; }
first_line(){ awk -v re="$1" '!d && $0 ~ re {print; d=1}'; }   # reads to the end: no broken pipe
say(){ printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}"; }   # verdict, check, path, detail
broken(){ # <exit code> <outfile>: prints why the run did not end by itself, nothing when it did
    if (( $1 == 124 || $1 == 137 )); then echo "timeout (exit code $1)"; return; fi
    if (( $1 >= 125 )); then echo "exit code $1"; return; fi
    strip "$2" | grep -E "$FATAL" | awk 'NR == 1 {print "crash text: " substr($0, 1, 100)}'
}
on_tty(){ # <outfile> <args>: a terminal of 80 columns
    local f="$1" q; shift; printf -v q '%q ' "$NFTBAN" "$@"
    TERM=xterm-256color timeout -k 5 90 script -qefc "stty cols 80 rows 40 2>/dev/null; exec $q" /dev/null \
        < /dev/null > "$f" 2>&1
}

check_path(){
    local path="$1" class="$2" label="$3" how="$4" id want n first rc crc trc why=""
    local -a a; read -r -a a <<< "$path"
    [[ "$how" == real && "$class" != stream ]] || { how=help; a+=(--help); }
    id="$OUT/${path// /_}"
    want=0; [[ "$class" == human || "$how" == help ]] && want=1

    trc=0; on_tty "$id.tty" "${a[@]}" || trc=$?
    n=$(banners "$id.tty")
    first=$(strip "$id.tty" | first_line '[^[:space:]]')
    if [[ "$n" != "$want" ]]; then say FAIL TTY "$path" "$n banners on a terminal, expected $want"
    elif [[ "$want" == 1 && "$first" != "+---"* ]]; then say FAIL TTY "$path" "the banner is not at the top: ${first:0:60}"
    elif [[ "$want" == 1 ]] && ! strip "$id.tty" | grep -E "^\| Command: nftban $label +\|" > /dev/null; then
        say FAIL TTY "$path" "label is not 'nftban $label': $(strip "$id.tty" | first_line 'Command:')"
    else say PASS TTY "$path"; fi

    first=$(strip "$id.tty" | grep -vE '^\| ' | first_line 'NFTBan v[0-9]+[.][0-9]|Open-source Linux IPS|NFTBan Update [(]current')
    if [[ -n "$first" ]]; then say FAIL HEAD "$path" "second product heading: ${first:0:80}"; else say PASS HEAD "$path"; fi

    rc=0; timeout -k 5 90 "$NFTBAN" "${a[@]}" < /dev/null > "$id.pipe" 2>&1 || rc=$?
    n=$(banners "$id.pipe")
    if [[ "$n" != 0 ]]; then say FAIL PIPE "$path" "$n banners without a terminal"; else say PASS PIPE "$path"; fi

    crc=0; NFTBAN_BANNER_MODE=capture timeout -k 5 90 "$NFTBAN" "${a[@]}" < /dev/null > "$id.capture" 2>&1 || crc=$?
    n=$(banners "$id.capture")
    if [[ "$n" != "$want" ]]; then say FAIL CAPTURE "$path" "$n banners in capture mode, expected $want"
    elif [[ "$want" == 1 && "$(tail -n 1 "$id.capture")" != "Exit code: $crc" ]]; then
        say FAIL CAPTURE "$path" "last line is not 'Exit code: $crc'"
    elif [[ "$rc" != "$crc" ]]; then say FAIL CAPTURE "$path" "exit code $crc in capture mode, $rc without"
    else say PASS CAPTURE "$path"; fi

    why=$(broken "$trc" "$id.tty"); [[ -n "$why" ]] || why=$(broken "$rc" "$id.pipe"); [[ -n "$why" ]] || why=$(broken "$crc" "$id.capture")
    if [[ "$how" != real || "$path" != "$label" ]]; then   # an alias runs the same command
        if [[ -n "$why" ]]; then say FAIL RUN "$path" "$why"; else say PASS RUN "$path"; fi
        return 0
    fi
    trc=0; on_tty "$id.jsontty" "${a[@]}" --json || trc=$?
    [[ -n "$why" ]] || why=$(broken "$trc" "$id.jsontty")
    n=$(banners "$id.jsontty")
    if [[ "$n" != 0 ]]; then say FAIL JSONTTY "$path" "$n banners with --json"; else say PASS JSONTTY "$path"; fi
    trc=0; on_tty "$id.quiet" "${a[@]}" --quiet || trc=$?
    [[ -n "$why" ]] || why=$(broken "$trc" "$id.quiet")
    n=$(banners "$id.quiet")
    if [[ "$n" != 0 ]]; then say FAIL QUIET "$path" "$n banners with --quiet"; else say PASS QUIET "$path"; fi
    rc=0; timeout -k 5 90 "$NFTBAN" "${a[@]}" --json < /dev/null > "$id.json" 2> "$id.jsonerr" || rc=$?
    [[ -n "$why" ]] || why=$(broken "$rc" "$id.jsonerr")
    if [[ -n "$why" ]]; then say FAIL RUN "$path" "$why"; else say PASS RUN "$path"; fi
    if [[ "$rc" != 0 ]] && ! grep -v '^# NFTBAN_CMD_EXIT' "$id.json" | grep '[^[:space:]]' > /dev/null; then say SKIP JSON "$path" "rc $rc, no output"
    elif grep -v '^# NFTBAN_CMD_EXIT' "$id.json" | jq -es 'length == 1' > /dev/null 2>&1; then say PASS JSON "$path"
    else say FAIL JSON "$path" "rc $rc with --json, but not one JSON document"; fi
}
export -f check_path on_tty broken banners strip first_line say
export TAGLINE FATAL

# --- CLASS -------------------------------------------------------------------
awk -F'\t' '$2 !~ /^(human|short|machine|raw|stream)$/ {print "FAIL\tCLASS\t" $1 "\tno output_class (" $2 ")"}' "$W/paths" > "$W/res"
awk -F'\t' '{print $1 "\t" $2}' "$W/paths" | sort > "$W/a"
grep -v '^#' "$LIB/data/command_output_classes.tsv" 2>/dev/null | cut -f1,2 | sort > "$W/b"
if [[ "$(< "$W/a")" == "$(< "$W/b")" ]]; then say PASS CLASS "(generated file)" >> "$W/res"
else say FAIL CLASS "(generated file)" "command_output_classes.tsv does not match the registry" >> "$W/res"; fi

# --- SRC ---------------------------------------------------------------------
src=$(grep -rnE '(NFTBan v\$|NFTBan v[0-9]|Open-source Linux IPS)' "$LIB/cli" "$LIB/core" --include='*.sh' \
    | grep -E ':[[:space:]]*((echo|printf) .*|[║|│].*)' | grep -v '/core/nftban_output\.sh:' || true)
if [[ -z "$src" ]]; then say PASS SRC "(library)" >> "$W/res"
else while IFS= read -r l; do say FAIL SRC "(library)" "own product box: ${l:0:140}"; done <<< "$src" >> "$W/res"; fi

# --- every path --------------------------------------------------------------
grep -E "${NFTBAN_CONTRACT_ONLY:-.}" "$W/paths" > "$W/run"
tr '\t\n' '\0\0' < "$W/run" | xargs -0 -n 4 -P "${NFTBAN_CONTRACT_JOBS:-$(( $(nproc) * 2 ))}" \
    bash -c 'check_path "$@" > "$OUT/.res.$$"' _
cat "$OUT"/.res.* >> "$W/res" 2>/dev/null; rm -f "$OUT"/.res.*

# --- exceptions --------------------------------------------------------------
grep -vE '^(#|$)' "$EXC" > "$W/exc" 2>/dev/null || true
awk -F'\t' -v OFS='\t' '
    FILENAME == ARGV[1] { ex[$1 FS $2] = $4; next }
    { k = $3 FS $2 }
    $1 == "FAIL" && (k in ex) { $1 = "KNOWN"; $4 = $4 " [" ex[k] "]" }
    $1 == "PASS" && (k in ex) { print "NOTE", $2, $3, "passes now: the exception can be removed" }
    { print }
' "$W/exc" "$W/res" > "$W/final"
[[ -n "${NFTBAN_CONTRACT_OUT:-}" ]] && cp "$W/final" "$OUT/RESULT.tsv"
nexc=$(grep -c . "$W/exc" || true)
bad=$(awk -F'\t' 'NF < 4 || $3 == "" || $4 == ""' "$W/exc")
[[ -z "$bad" ]] || printf 'FAIL\tEXCEPTIONS\t%s\tneeds path, check, reason and register row\n' "$bad" >> "$W/final"
(( nexc <= MAX_EXCEPTIONS )) || printf 'FAIL\tEXCEPTIONS\t(file)\t%s lines, at most %s allowed: the list may only get shorter\n' "$nexc" "$MAX_EXCEPTIONS" >> "$W/final"

grep -E '^(FAIL|NOTE)' "$W/final" | sort | awk -F'\t' '{printf "[%s] %-10s %-32s %s\n", $1, $2, $3, $4}'
awk -F'\t' '{c[$2 " " $1]++} END {for (k in c) print "  " k ": " c[k]}' "$W/final" | sort
grep -q '^PASS' "$W/final" || printf 'FAIL\tSETUP\t(run)\tno check passed: the run itself is broken\n' >> "$W/final"
fail=$(grep -c '^FAIL' "$W/final" || true)
echo "RESULT: paths=$(grep -c . "$W/run") real=$(awk -F'\t' '$4=="real"' "$W/run" | grep -c .) PASS=$(grep -c '^PASS' "$W/final" || true) KNOWN=$(grep -c '^KNOWN' "$W/final" || true) SKIP=$(grep -c '^SKIP' "$W/final" || true) FAIL=$fail"
[[ "$fail" == 0 ]]
