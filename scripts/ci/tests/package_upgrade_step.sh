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
# meta:description="Installs a published release, upgrades it to the built package with apt-get, and compares the installed version before and after. The prior release must be the active firewall first. A refused or failed upgrade is FAIL (rc 1); a missing package or a prior release that cannot be installed or is not active is NOT RUN (rc 3), never PASS."
# meta:input="argv1 = built .deb; argv2 = .deb of the prior release"
# meta:inventory.files="/etc/nftban,/var/lib/nftban/state/install_state"
# meta:inventory.binaries="bash,apt-get,dpkg-deb,dpkg-query,iptables-save,nft,stat,systemctl"
# meta:inventory.env_vars="GITHUB_STEP_SUMMARY"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="ufw.service,docker.service,docker.socket,containerd.service"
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
# NFTBan is the active firewall: installation COMMITTED, daemon running, table in the kernel.
active(){
    local s d t=no
    s="$(sed -n 's/^INSTALL_STATE=//p' /var/lib/nftban/state/install_state 2>/dev/null || true)"
    d="$(systemctl is-active nftband.service 2>/dev/null || true)"
    if nft list table ip nftban >/dev/null 2>&1; then t=yes; fi
    STATE="INSTALL_STATE=${s:-none}, nftband ${d:-unknown}, table ip nftban: $t"
    [[ "$s" == COMMITTED && "$d" == active && "$t" == yes ]]
}

[[ "$(id -u)" -eq 0 ]] || not_run "needs root"
NEW="${1:-}"; PRIOR="${2:-}"
[[ -n "$NEW" && -s "$NEW" ]] || not_run "the built package is missing: '${NEW}'"
[[ -n "$PRIOR" && -s "$PRIOR" ]] || not_run "the package of the prior release is missing: '${PRIOR}'"
NEW="$(readlink -f "$NEW")"; PRIOR="$(readlink -f "$PRIOR")"
WANT="$(dpkg-deb -f "$NEW" Version)" || not_run "the built package cannot be read"
FROM="$(dpkg-deb -f "$PRIOR" Version)" || not_run "the prior package cannot be read"
dpkg --compare-versions "$FROM" lt "$WANT" || not_run "prior $FROM is not older than the built $WANT"

export DEBIAN_FRONTEND=noninteractive
# The CI machine has ufw, Docker and iptables rules of its own. NFTBan does not take such a machine
# over by itself, and since v1.242 the package step fails while NFTBan is not active. This step is
# about the upgrade, so the prior release must own the firewall first. needrestart would start the
# stopped services again. The rules are printed first: they are the reason for the conflict.
export NEEDRESTART_SUSPEND=1
unset NFTBAN_TAKEOVER NFTBAN_TAKEOVER_CONFIRM
echo "=== firewall rules of the CI machine before the step ==="
iptables-save 2>&1 || true
nft list tables 2>&1 || true
systemctl disable --now ufw.service docker.socket docker.service containerd.service >/dev/null 2>&1 || true
nft flush ruleset || not_run "the firewall rules of the CI machine cannot be removed"
rc=0; apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$PRIOR" </dev/null || rc=$?
BEFORE="$(installed)"
[[ "$BEFORE" == "$FROM" ]] || not_run "prior release $FROM is not installed (apt rc=$rc, installed: '${BEFORE:-none}')"
active || not_run "prior release $FROM is installed, but it is not the active firewall ($STATE)"
echo "prior release $FROM: $STATE"

rc=0; apt-get install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$NEW" </dev/null || rc=$?
AFTER="$(installed)"
say "G4 installed version: before $BEFORE, after ${AFTER:-none}, built $WANT (apt rc=$rc)"
[[ "$AFTER" == "$WANT" ]] || fail "the upgrade did not happen: installed '${AFTER:-none}', built $WANT (apt rc=$rc)"
[[ $rc -eq 0 ]] || fail "version $WANT is installed, but apt returned $rc"
active || fail "version $WANT is installed, but it is not the active firewall ($STATE)"
PERM="$(stat -c '%a %U:%G' /etc/nftban 2>/dev/null || echo missing)"
[[ "$PERM" == "750 root:nftban" ]] || fail "/etc/nftban is '$PERM', expected '750 root:nftban'"
say "G4 PASS: $BEFORE -> $AFTER, /etc/nftban 750 root:nftban"
