#!/usr/bin/env bash
# =============================================================================
# NFTBan - watchdog: an unreadable file-descriptor count is "not checked" (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="watchdog_fd_not_checked_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="An unreadable /proc/sys/fs/file-nr does not raise the watchdog result and the report says that it was not checked; a real high value still gives WARNING. Runs the shipped check function and report section against fixture files."
# meta:ta.id="watchdog_fd_not_checked_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="watchdog-checks"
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
# meta:inventory.files="cli/lib/nftban/core/nftban_watchdog.sh,cli/lib/nftban/core/nftban_watchdog_checks.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (read-only)"
# =============================================================================
set -Eeuo pipefail

ROOT="${NFTBAN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
CHECKS="$ROOT/cli/lib/nftban/core/nftban_watchdog_checks.sh"
REPORT="$ROOT/cli/lib/nftban/core/nftban_watchdog.sh"
FAILURES=0
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL  $1"; }
ok()   { echo "  ok    $1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fn="$(awk '/^nftban_watchdog_check_fd\(\) \{/{i=1} i{print} i&&/^\}/{exit}' "$CHECKS")"
section="$(awk '/^    # File Descriptors$/{i=1} /^    # Module Resources/{exit} i{print}' "$REPORT")"
if [[ "$fn" != *"/proc/sys/fs/file-nr"* || "$section" != *"FILE DESCRIPTORS"* ]]; then
    echo "::error::SUBJECT_NOT_FOUND"; exit 1
fi

# run <source> -- prints "rc=<n> alerts=<n>" and the report section.
run() {
    bash --noprofile --norc -c '
        set -uo pipefail
        WATCHDOG_OK=0; WATCHDOG_WARNING=1
        declare -gA WATCHDOG_RESULTS=(); alerts=0
        watchdog_should_alert() { return 0; }
        watchdog_alert() { alerts=$((alerts + 1)); }
        eval "${1//\/proc\/sys\/fs\/file-nr/$3}"
        eval "section() { $2
        }"
        nftban_watchdog_check_fd && rc=0 || rc=$?
        echo "rc=$rc alerts=$alerts"
        section
    ' _ "$fn" "$section" "$1" 2>&1
}

# expect <name> <source> <first line> <report line>
expect() {
    local out; out="$(run "$2")"
    if [[ "${out%%$'\n'*}" == "$3" ]] && grep -qxF "$4" <<< "$out"; then ok "$1"; else fail "$1: $out"; fi
}

printf '1000\t0\t100000\n' > "$WORK/low"
printf '90000\t0\t100000\n' > "$WORK/high"
mkdir "$WORK/dir"

expect "source cannot be opened: not checked, result not raised" "$WORK/absent" "rc=0 alerts=0" "FILE DESCRIPTORS: not checked (no access)"
expect "source cannot be read: not checked, result not raised"   "$WORK/dir"    "rc=0 alerts=0" "FILE DESCRIPTORS: not checked (no access)"
expect "normal value: OK"                                        "$WORK/low"    "rc=0 alerts=0" "FILE DESCRIPTORS: [OK]"
expect "high value: still WARNING, with an alert"                "$WORK/high"   "rc=1 alerts=1" "FILE DESCRIPTORS: [WARNING]"

[[ $FAILURES -eq 0 ]] || { echo "FAILED: $FAILURES"; exit 1; }
echo "PASS"
