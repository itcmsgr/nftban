#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - verdict of a package install in a plain container
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# A plain CI container has no SSH server, so the NFTBan installer must stop there with exit 2 and
# INSTALL_STATE=FAILED_SSH_UNKNOWN. Since v1.242 the package reports that failure. This script
# accepts exactly that result. Every other result fails, a success too: then the expectation of
# the job is out of date.
#
# Usage: container-install-verdict.sh <deb|rpm> <package manager exit> <package manager output file>
# Exit:  0 = exactly the expected failure, 1 = anything else.
set -uo pipefail

fam="${1:-}"; rc="${2:-}"; log="${3:-}"
state_file="${NFTBAN_VERDICT_STATE_FILE:-/var/lib/nftban/state/install_state}"
fail=0
need() { if [ "$1" -eq 0 ]; then echo "  [OK]      $2"; else echo "  [MISSING] $2"; fail=1; fi; }
has() { grep -qE -- "$1" "$log" 2>/dev/null; }

case "$fam" in deb|rpm) ;; *) echo "[FAIL] container install: unknown family '$fam'"; exit 1 ;; esac
[ -s "$log" ] || { echo "[FAIL] container install: no package manager output in '$log'"; exit 1; }

echo "container install verdict ($fam):"
got=$(grep -aoE 'NFTBAN_PACKAGE_INSTALLER_EXIT=[0-9]+' "$log" | tail -n 1)
[ "$got" = "NFTBAN_PACKAGE_INSTALLER_EXIT=2" ]; need $? "installer exit 2 (got '${got:-not printed}')"
st=$(sed -n '/^INSTALL_STATE=/{s///p;q}' "$state_file" 2>/dev/null)
[ "$st" = "FAILED_SSH_UNKNOWN" ]; need $? "INSTALL_STATE=FAILED_SSH_UNKNOWN (got '${st:-none}')"
has 'PACKAGE STEP FAILED: the NFTBan installer ended with exit 2'; need $? "the package names the failure of its installer"
if [ "$fam" = deb ]; then
    case "$rc" in ''|*[!0-9]*|0) c=1 ;; *) c=0 ;; esac
    need "$c" "the package manager reports a failure (got exit '${rc:-unset}')"
    pkg=$(dpkg-query -W -f='${Status}' nftban-core 2>&1)
    [ "$pkg" = "install ok half-configured" ]; need $? "nftban-core is half-configured (got '$pkg')"
    others=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^i[^i]/ && $2 != "nftban-core" {print $2}' | tr '\n' ' ')
    [ -z "$others" ]; need $? "no other package is unfinished (got '${others:-none}')"
else
    # rpm and dnf can return 0 although the post scriptlet failed, so the exit is shown only.
    echo "  [INFO]    package manager exit ${rc:-unset}"
    has '(%post|POSTIN).*(scriptlet)'; need $? "rpm reports the failed post scriptlet"
    pkg=$(rpm -q nftban-core 2>&1); need $? "nftban-core is in the rpm database (got '$pkg')"
fi

if [ "$fail" -eq 0 ]; then
    echo "[PASS] container install: the expected failure and nothing else (no SSH server in this container)"
    exit 0
fi
echo "[FAIL] container install: not the expected result"
exit 1
