#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (health/report checks): /proc and df fields under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="checks_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), health/report checks. lib/nftban_checks.sh runs inside `nftban health` and `nftban report` (both set IFS=$'\n\t', no space). Under that IFS: L: the REAL nftban_check_load_average reports numeric load_1m/5m/15m from /proc/loadavg; D: the REAL nftban_check_disk_usage /tmp reports a mount point and a numeric total; S: the REAL nftban_check_system_resources reports numeric load; I: the REAL iowait reads (both statements from the file) take the iowait column of a fixture /proc/stat cpu line; E: the REAL report_email.sh fallback load read takes the 5-minute load. Old code put the whole line in the first variable. Reads /proc/loadavg and df of /tmp only; no change to the host."
# meta:input="cli/lib/nftban/lib/nftban_checks.sh,cli/lib/nftban/core/nftban_report_email.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,df,nproc,grep"
# meta:inventory.files="/proc/loadavg,/proc/meminfo"
# meta:inventory.binaries="bash,awk,df,nproc,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="checks_ifs_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

call() { # call <function args...> under the CLI IFS, output on stdout
    NFTBAN_LIB_DIR="$LIBDIR" bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/lib/nftban_checks.sh" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
        IFS=$'"'"'\n\t'"'"'
        "$@"' _ "$@" 2>&1
}
stmt() { # stmt <file> <fixed string>: the one non-comment line holding it
    grep -F -- "$2" "$1" | grep -v '^[[:space:]]*#'
}

echo "=== L. nftban_check_load_average ==="
out=$(call nftban_check_load_average)
[[ "$out" =~ \"load_1m\":[0-9.]+,\"load_5m\":[0-9.]+,\"load_15m\":[0-9.]+, ]] && ok "numeric load_1m/5m/15m" || no "load average" "[$out]"

echo "=== D. nftban_check_disk_usage /tmp ==="
out=$(call nftban_check_disk_usage /tmp)
[[ "$out" =~ \"filesystem\":\"[^\"\ ]+\",\"mount_point\":\"/[^\"\ ]*\",\"total_gb\":[0-9.]+, ]] && ok "filesystem, mount point and total are separate fields" || no "disk usage" "[$out]"

echo "=== S. nftban_check_system_resources ==="
out=$(call nftban_check_system_resources)
[[ "$out" =~ \"load\":\{\"1m\":[0-9.]+,\"5m\":[0-9.]+,\"15m\":[0-9.]+, ]] && ok "numeric load in the resources summary" || no "system resources" "[$out]"

echo "=== I. iowait reads (fixture cpu line) ==="
s1=$(stmt "$LIBDIR/lib/nftban_checks.sh" 'read -r _ user1 nice1 system1 idle1 iowait1 _ <<< "$cpu_line1"')
s2=$(stmt "$LIBDIR/lib/nftban_checks.sh" 'read -r _ user2 nice2 system2 idle2 iowait2 _ <<< "$cpu_line2"')
if [[ $(grep -c . <<<"$s1") -ne 1 || $(grep -c . <<<"$s2") -ne 1 ]]; then
    no "iowait read statements not found once each"
else
    out=$(bash -c 'IFS=$'"'"'\n\t'"'"'; cpu_line1="cpu  10 20 30 40 50 6 7 8 9 10"; cpu_line2="cpu  11 21 31 41 55 6 7 8 9 10"
        eval "$1"; eval "$2"; printf "%s|%s|%s|%s" "$user1" "$iowait1" "$idle2" "$iowait2"' _ "$s1" "$s2")
    [[ "$out" == "10|50|41|55" ]] && ok "user/iowait/idle columns split" || no "iowait split" "[$out]"
fi

echo "=== E. report_email.sh fallback load read ==="
s=$(stmt "$LIBDIR/core/nftban_report_email.sh" 'read -r _ load_5m _ < /proc/loadavg')
if [[ $(grep -c . <<<"$s") -ne 1 ]]; then
    no "report_email load read not found once"
else
    out=$(bash -c 'IFS=$'"'"'\n\t'"'"'; eval "$1"; printf "%s" "$load_5m"' _ "$s")
    [[ "$out" =~ ^[0-9]+\.[0-9]+$ ]] && ok "load_5m=$out" || no "report_email load_5m" "[$out]"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
