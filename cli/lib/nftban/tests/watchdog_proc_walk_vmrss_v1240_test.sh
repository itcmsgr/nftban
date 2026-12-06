#!/usr/bin/env bash
# =============================================================================
# NFTBan - watchdog /proc walk: VmRSS parsed, no fork per process (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="watchdog_proc_walk_vmrss_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="Pins TUNE-008 / BUG-WATCHDOG-DUPLICATE-BATTERY-AND-FORK-STORM (fork per PID in the /proc walk) and the TAB defect in /proc/PID/status parsing (IFS=': ' left the TAB as the value: top_mem always empty, daemon memory always 0). Runs the real top_cpu/top_mem functions and the real daemon VmRSS loop under set -Eeuo pipefail against a generated /proc tree with TAB-separated status files, kernel threads without VmRSS, a vanished PID and a comm containing spaces."
# meta:ta.id="watchdog_proc_walk_vmrss_v1240_test"
# meta:ta.owner="health"
# meta:ta.module="watchdog-proc-walk"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_systemd="false"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/core/nftban_watchdog_checks.sh,cli/lib/nftban/core/nftban_watchdog.sh"
# meta:inventory.binaries="bash,awk,sed,sort,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (read-only, generated tree under mktemp)"
#
# Harness: the subject functions are extracted verbatim and every "/proc/" in
# them is rewritten to the generated tree. The test asserts the rewrite touched
# the subject (non-vacuous) and left no "/proc/" behind, so the real /proc is
# never read. The same harness run against the pre-fix source reports
# top_mem_count=0 and daemon memory 0 (the defect).
# =============================================================================
set -Eeuo pipefail

ROOT="${NFTBAN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
CHECKS="$ROOT/cli/lib/nftban/core/nftban_watchdog_checks.sh"
MAIN="$ROOT/cli/lib/nftban/core/nftban_watchdog.sh"
FAILURES=0
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL  $1"; }
ok()   { echo "  ok    $1"; }
# want <description> <actual> <expected>
want() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1: got [$2] want [$3]"; fi; }

for f in "$CHECKS" "$MAIN"; do
    [[ -f "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }
done

WORK="$(mktemp -d)"
[[ -n "$WORK" && -d "$WORK" ]] || { echo "::error::mktemp failed"; exit 1; }
trap 'rm -rf -- "$WORK"' EXIT
FAKE="$WORK/fakeproc"   # must not itself contain "/proc/"

# mkproc <pid> <comm> <utime> <stime> <vmrss_kb|-> ; "-" = kernel thread (no VmRSS)
mkproc() {
    local pid="$1" comm="$2" ut="$3" st="$4" rss="$5" d="$FAKE/$1"
    mkdir -p "$d"
    printf '%s\n' "$comm" > "$d/comm"
    printf '%s (%s) S 1 %s %s 0 -1 4194560 100 0 0 0 %s %s 0 0 20 0 1 0 100 1000 50 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n' \
        "$pid" "$comm" "$pid" "$pid" "$ut" "$st" > "$d/stat"
    {
        printf 'Name:\t%s\n' "$comm"
        printf 'State:\tS (sleeping)\n'
        printf 'Pid:\t%s\n' "$pid"
        if [[ "$rss" != "-" ]]; then
            printf 'VmPeak:\t  999999 kB\n'
            printf 'VmRSS:\t%8s kB\n' "$rss"
        fi
        printf 'Threads:\t1\n'
    } > "$d/status"
}
mkproc 1    systemd        50   30   13712
mkproc 2    kthreadd       0    0    -
mkproc 17   "kworker/0:1"  900  100  -
mkproc 300  "tmux: server" 4000 1000 2048
mkproc 412  nftband        700  60   80444
mkproc 555  sshd           5    5    6000
mkproc 900  big            10   10   1600000
# vanished during the walk: directory still listed, files gone
mkdir -p "$FAKE/777"

# Extract the subjects verbatim, then redirect every "/proc/" to the tree.
# extract <file> <start-ERE> <stop-ERE> : prints start..stop inclusive
# (patterns via ENVIRON: awk -v would rewrite the backslash escapes)
extract() { XS="$2" XE="$3" awk '$0 ~ ENVIRON["XS"] {i=1} i {print} i && $0 ~ ENVIRON["XE"] {exit}' "$1"; }
SUB_CHECKS="$(extract "$CHECKS" '^(_nftban_watchdog_proc_rows|nftban_watchdog_get_top_cpu)\(\) \{' '^# EXPORTS')"
# shellcheck disable=SC2016  # literal source pattern, not an expansion
SUB_LOOP="$(extract "$MAIN" 'if \[\[ -r "/proc/\$daemon_pid/status" \]\]; then' '^        fi$')"
VACUOUS=""
for v in SUB_CHECKS SUB_LOOP; do
    grep -q '/proc/' <<< "${!v}" || VACUOUS+="$v:no_proc_path "
done
SUB_CHECKS="${SUB_CHECKS//\/proc\//$FAKE/}"
SUB_LOOP="${SUB_LOOP//\/proc\//$FAKE/}"
for v in SUB_CHECKS SUB_LOOP; do
    if grep -q '/proc/' <<< "${!v}"; then VACUOUS+="$v:proc_left "; fi
done
printf '%s\n' "$SUB_CHECKS" > "$WORK/checks.sh"
printf '%s\n' "$SUB_LOOP" > "$WORK/loop.sh"

# harness: runs the subjects under the watchdog shell options; KEY=VALUE lines
harness() {
    bash --noprofile --norc -c '
        set -Eeuo pipefail
        # shellcheck disable=SC1090
        source "$1"
        declare -gA WATCHDOG_RESULTS=()
        ALERTS=0
        watchdog_should_alert() { return 0; }
        watchdog_alert() { ALERTS=$((ALERTS + 1)); }
        NFTBAN_WATCHDOG_PROC_ENABLED=true
        NFTBAN_WATCHDOG_PROC_TOP_COUNT=3
        NFTBAN_WATCHDOG_PROC_MEM_ALERT=1024
        nftban_watchdog_get_top_cpu
        nftban_watchdog_get_top_mem
        for k in "${!WATCHDOG_RESULTS[@]}"; do
            printf "%s=%s\n" "$k" "${WATCHDOG_RESULTS[$k]}"
        done
        echo "ALERTS=$ALERTS"
        daemon_pid=412; vmrss=0
        # shellcheck disable=SC1090
        source "$2"
        echo "DAEMON_MEM_BYTES=$((vmrss * 1024))"
    ' _ "$WORK/checks.sh" "$WORK/loop.sh"
}

OUT="$(harness)"
get() { sed -n "s/^$1=//p" <<< "$OUT"; }

echo "== subject: $CHECKS"
if [[ -n "$VACUOUS" || -z "$SUB_CHECKS" || -z "$SUB_LOOP" ]]; then
    fail "harness did not reach the subject: ${VACUOUS:-empty extraction}"
else
    ok "subject extracted, every /proc/ path redirected to the generated tree"
fi

# --- top_mem: VmRSS parsed through the TAB ---------------------------------
want "top_mem_count (TOP_COUNT=3; 0 = TAB parsed as the value)" "$(get top_mem_count)" "3"
want "top_mem_0 pid comm kB MB" \
    "$(get top_mem_0_pid) $(get top_mem_0_comm) $(get top_mem_0_mem_kb) $(get top_mem_0_mem_mb)" "900 big 1600000 1562"
want "top_mem_1/2 pid:kB" \
    "$(get top_mem_1_pid):$(get top_mem_1_mem_kb) $(get top_mem_2_pid):$(get top_mem_2_mem_kb)" "412:80444 1:13712"
want "one high-memory alert for top_mem_0 (threshold 1024 MB)" "$(get ALERTS)" "1"

# --- top_cpu: ordering, numeric mem_kb, kernel threads, comm with spaces ----
want "top_cpu_count" "$(get top_cpu_count)" "3"
want "top_cpu_0 (comm with a space; ticks from after the last ') ')" \
    "$(get top_cpu_0_pid)|$(get top_cpu_0_comm)|$(get top_cpu_0_cpu_ticks)|$(get top_cpu_0_mem_kb)" "300|tmux: server|5000|2048"
want "top_cpu_1 (kernel thread, no VmRSS line -> mem_kb 0)" \
    "$(get top_cpu_1_pid)|$(get top_cpu_1_comm)|$(get top_cpu_1_cpu_ticks)|$(get top_cpu_1_mem_kb)" "17|kworker/0:1|1000|0"
want "top_cpu_2 pid|mem_kb" "$(get top_cpu_2_pid)|$(get top_cpu_2_mem_kb)" "412|80444"
want "vanished PID 777 not reported" "$(grep -c '_pid=777$' <<< "$OUT" || true)" "0"

# --- daemon memory (nftban_watchdog.sh) -------------------------------------
want "daemon memory bytes (0 = TAB parsed as the value)" "$(get DAEMON_MEM_BYTES)" "$((80444 * 1024))"

# --- no fork per process: no $(...) / cat / echo|awk inside the walk ---------
walk="$(awk '/^(_nftban_watchdog_proc_rows|nftban_watchdog_get_top_cpu|nftban_watchdog_get_top_mem)\(\) \{/{i=1} i{print} i&&/^\}/{i=0}' "$CHECKS")"
# shellcheck disable=SC2016  # literal source patterns, not expansions
if grep -qE 'for proc_dir in|\$\(cat |echo "\$stat_line"' <<< "$walk"; then
    fail "per-PID fork pattern still in the walk"
else
    ok "walk has no per-PID \$(cat)/echo|awk"
fi

echo
if [[ $FAILURES -eq 0 ]]; then echo "PASS: watchdog_proc_walk_vmrss_v1240_test"; exit 0; fi
echo "FAIL: watchdog_proc_walk_vmrss_v1240_test ($FAILURES failure(s))"; exit 1
