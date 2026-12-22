#!/usr/bin/env bash
# =============================================================================
# lint-update-safety_test.sh: the U1/U2 gate rejects known-bad postinsts
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="lint_update_safety_test"
# meta:type="ci"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="Negative fixtures for scripts/lint-update-safety.sh (v1.241 D10)"
# meta:input="None"
# meta:output="PASS/FAIL per fixture to stdout"
# meta:depends="scripts/lint-update-safety.sh"
# meta:inventory.files="scripts/ci/tests/lint-update-safety_test.sh"
# meta:inventory.binaries="sed mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# Each fixture is a copy of the shipped postinst with ONE contract break. A gate
# that is never shown bad input is an unverified claim: until v1.241 U2 checked
# a variable nothing set and passed on every input.
# Unprivileged, file-only: no package, service or firewall is touched.
# =============================================================================

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
LINT="$ROOT/scripts/lint-update-safety.sh"
RPM="$ROOT/packaging/build_nftban.sh"
DEB="$ROOT/packaging/deb/postinst"

W=$(mktemp -d)
trap 'rm -rf -- "$W"' EXIT

pass=0
fail=0

# expect NAME WANT_RC WANT_TEXT RPM_FILE DEB_FILE
expect() {
    local name=$1 want=$2 text=$3 out rc=0
    out=$(bash "$LINT" "$4" "$5" 2>&1) || rc=$?
    if [[ $rc -eq $want ]] && { [[ -z "$text" ]] || grep -qF -- "$text" <<< "$out"; }; then
        echo "PASS: $name (rc=$rc)"
        pass=$((pass + 1))
    else
        echo "FAIL: $name: want rc=$want${text:+ and \"$text\"}, got rc=$rc"
        sed 's/^/    | /' <<< "$out"
        fail=$((fail + 1))
    fi
}

# mutate SRC DST SED_EXPR: the copy must differ from the source (the edit landed)
mutate() {
    sed -e "$3" "$1" > "$2"
    if cmp -s "$1" "$2"; then
        echo "FAIL: fixture $(basename "$2"): edit did not apply ($3)"
        fail=$((fail + 1))
    fi
}

# T0: the shipped files pass.
expect "T0 shipped postinsts" 0 "PASS: All update safety checks passed" "$RPM" "$DEB"

# T1: a missing file is a FAIL, not a silent skip.
expect "T1 missing DEB postinst" 1 "postinst source not found" "$RPM" "$W/absent"

# T2: a file without any installer block (the vacuous-pass shape).
: > "$W/empty"
expect "T2 no installer call" 1 "no installer call" "$RPM" "$W/empty"

# T3: installer exit not captured.
mutate "$DEB" "$W/t3" 's/ || INSTALLER_EXIT=\$?$//'
expect "T3 DEB exit not captured" 1 "does not capture its exit" "$RPM" "$W/t3"

# T4: an installer failure (exit 2) counted as activated.
mutate "$DEB" "$W/t4" 's/^\([[:space:]]*\)0|1|14) ;;/\10|1|2|14) ;;/'
expect "T4 DEB exit 2 treated as activated" 1 "exactly '0|1|14) ;;'" "$RPM" "$W/t4"

# T5: the not-activated banner removed.
mutate "$DEB" "$W/t5" '/FIREWALL NOT ACTIVATED/d'
expect "T5 DEB banner removed" 1 "must print 'FIREWALL NOT ACTIVATED'" "$RPM" "$W/t5"

# T6: RPM prints COMMITTED for a non-zero exit (heredoc spelling \$).
mutate "$RPM" "$W/t6" 's/if \[ \\\$INSTALLER_EXIT -eq 0 \]/if [ \\$INSTALLER_EXIT -le 2 ]/'
expect "T6 RPM COMMITTED outside exit 0" 1 "outside the 'if [ \$INSTALLER_EXIT -eq 0 ]' branch" "$W/t6" "$DEB"

# T7: fallback reload in the FAILED branch.
mutate "$DEB" "$W/t7" 's/^\([[:space:]]*\)log_error " NFTBan — FAILED"$/&\n\1systemctl reload nftables/'
expect "T7 DEB fallback reload" 1 "U1 VIOLATION" "$RPM" "$W/t7"

# T8: the same fallback as a commented line is not a violation.
mutate "$DEB" "$W/t8" 's/^\([[:space:]]*\)log_error " NFTBan — FAILED"$/&\n\1# systemctl reload nftables/'
expect "T8 DEB commented reload" 0 "PASS: All update safety checks passed" "$RPM" "$W/t8"

echo "Summary: PASS=$pass FAIL=$fail"
[[ $fail -eq 0 ]]
