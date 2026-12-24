#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - CI step G4: the built DEB upgrades the oldest supported release
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="package_upgrade_step"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="update"
# meta:description="Installs a published release, upgrades it to the built package with apt-get, and compares the installed version before and after. A refused or failed upgrade is FAIL (rc 1); a missing package or a prior release that cannot be installed is NOT RUN (rc 3), never PASS."
# meta:input="argv1 = built .deb; argv2 = .deb of the prior release"
# meta:inventory.files="/etc/nftban"
# meta:inventory.binaries="bash,apt-get,dpkg-deb,dpkg-query,stat"
# meta:inventory.env_vars="GITHUB_STEP_SUMMARY"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="package mirrors (dependencies)"
# meta:inventory.privileges="root; disposable machine only"
# =============================================================================
# real_update_gate.sh proves `nftban update` from the previous release on a snapshot-backed VM.
# This step is the other end: the package itself, from the OLDEST release that may upgrade
# directly (packaging/deb/preinst refuses older ones), on the disposable CI runner.
set -Eeuo pipefail

say(){ echo "$1"; [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n\n' "$1" >> "$GITHUB_STEP_SUMMARY"; }
not_run(){ say "G4 NOT RUN: $1"; echo "::error::G4 NOT RUN: $1"; exit 3; }
fail(){ say "G4 FAIL: $1"; echo "::error::G4 FAIL: $1"; exit 1; }
installed(){ dpkg-query -W -f '${Status} ${Version}' nftban-core 2>/dev/null | sed -n 's/^install ok installed //p' || true; }

[[ "$(id -u)" -eq 0 ]] || not_run "needs root"
NEW="${1:-}"; PRIOR="${2:-}"
[[ -n "$NEW" && -s "$NEW" ]] || not_run "the built package is missing: '${NEW}'"
[[ -n "$PRIOR" && -s "$PRIOR" ]] || not_run "the package of the prior release is missing: '${PRIOR}'"
NEW="$(readlink -f "$NEW")"; PRIOR="$(readlink -f "$PRIOR")"
WANT="$(dpkg-deb -f "$NEW" Version)" || not_run "the built package cannot be read"
FROM="$(dpkg-deb -f "$PRIOR" Version)" || not_run "the prior package cannot be read"
dpkg --compare-versions "$FROM" lt "$WANT" || not_run "prior $FROM is not older than the built $WANT"

export DEBIAN_FRONTEND=noninteractive
rc=0; apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$PRIOR" </dev/null || rc=$?
BEFORE="$(installed)"
[[ "$BEFORE" == "$FROM" ]] || not_run "prior release $FROM is not installed (apt rc=$rc, installed: '${BEFORE:-none}')"

rc=0; apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$NEW" </dev/null || rc=$?
AFTER="$(installed)"
say "G4 installed version: before $BEFORE, after ${AFTER:-none}, built $WANT (apt rc=$rc)"
[[ "$AFTER" == "$WANT" ]] || fail "the upgrade did not happen: installed '${AFTER:-none}', built $WANT (apt rc=$rc)"
[[ $rc -eq 0 ]] || fail "version $WANT is installed, but apt returned $rc"
PERM="$(stat -c '%a %U:%G' /etc/nftban 2>/dev/null || echo missing)"
[[ "$PERM" == "750 root:nftban" ]] || fail "/etc/nftban is '$PERM', expected '750 root:nftban'"
say "G4 PASS: $BEFORE -> $AFTER, /etc/nftban 750 root:nftban"
