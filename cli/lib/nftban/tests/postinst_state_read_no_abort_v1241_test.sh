#!/usr/bin/env bash
# =============================================================================
# NFTBan - the DEB postinst "FIREWALL NOT ACTIVATED" banner survives a missing install_state (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="postinst_state_read_no_abort_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="packaging/deb/postinst runs under `set -Eeuo pipefail`. Its banner for an installer exit other than 0/1/14 read the state with `_nb_st=$(sed -n ... install_state 2>/dev/null | head -1)`. When install_state is missing, sed exits 2, the pipeline fails under pipefail, and the assignment's failure stops the script under errexit, before the banner and the recovery lines. Extracts the REAL `case \"$INSTALLER_EXIT\" in` block from the postinst, points the state path at a sandbox, and runs it with the postinst's shell options. Pins: with the file absent the block runs to the end and prints the banner with INSTALL_STATE=unknown; with the file present the real state is printed. Also runs the RPM %post twin (packaging/build_nftban.sh, /bin/sh without errexit) with the file absent: it must print the same banner. No package, no system path."
# meta:input="packaging/deb/postinst, packaging/build_nftban.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,sh,awk,sed,head,mktemp,rm,grep"
# meta:inventory.files="packaging/deb/postinst,packaging/build_nftban.sh"
# meta:inventory.binaries="bash,sh,awk,sed,head,mktemp,rm,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="postinst_state_read_no_abort_v1241_test"
# meta:ta.owner="packaging"
# meta:ta.module="postinst"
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../../.." && pwd)"
POSTINST="$ROOT/packaging/deb/postinst"
SPEC="$ROOT/packaging/build_nftban.sh"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
STATE="$W/state/install_state"

# The real block: from `case "$INSTALLER_EXIT" in` to its `esac`, state path redirected.
deb_blk="$(awk '/case "\$INSTALLER_EXIT" in/ {f=1} f {print} f && /^ *esac$/ {exit}' "$POSTINST")"
rpm_blk="$(awk '/case "\\\$INSTALLER_EXIT" in/ {f=1} f {print} f && /^ *esac$/ {exit}' "$SPEC" | sed 's/\\\$/$/g')"
deb_blk="${deb_blk//\/var\/lib\/nftban\/state\/install_state/$STATE}"
rpm_blk="${rpm_blk//\/var\/lib\/nftban\/state\/install_state/$STATE}"

echo "=== postinst_state_read_no_abort_v1241 ==="
[[ "$deb_blk" == *"_nb_st="*"FIREWALL NOT ACTIVATED"* && "$deb_blk" == *"$STATE"* ]] \
    && ok "X0 DEB block extracted (state read + banner)" || no "X0 DEB block not found in $POSTINST"
[[ "$rpm_blk" == *"_nb_st="*"FIREWALL NOT ACTIVATED"* && "$rpm_blk" == *"$STATE"* ]] \
    && ok "X0 RPM %post block extracted (state read + banner)" || no "X0 RPM block not found in $SPEC"

deb_run() { # the postinst's own options; log_error as in the postinst (stderr)
    bash -c 'set -Eeuo pipefail
        log_error() { echo "ERROR: $*" >&2; }
        INSTALLER_EXIT=3
        eval "$1"
        echo "BLOCK_END"' _ "$deb_blk" 2>&1
}

out="$(deb_run)"
[[ "$out" == *"FIREWALL NOT ACTIVATED (INSTALL_STATE=unknown, installer exit 3)"* && "$out" == *"BLOCK_END"* ]] \
    && ok "D1 install_state absent: the banner prints (unknown) and postinst continues" || no "D1: ${out//$'\n'/|}"

mkdir -p "$W/state"; printf 'INSTALL_STATE=FAILED_PREFLIGHT\n' > "$STATE"
out="$(deb_run)"
[[ "$out" == *"INSTALL_STATE=FAILED_PREFLIGHT, installer exit 3"* && "$out" == *"BLOCK_END"* ]] \
    && ok "D2 install_state present: the real state is printed" || no "D2: ${out//$'\n'/|}"
# the record of an earlier install: the banner must not say that the firewall is off
printf 'INSTALL_STATE=COMMITTED\n' > "$STATE"
for fam in DEB RPM; do
    if [[ $fam == DEB ]]; then out="$(deb_run)"; else out="$(sh -c 'INSTALLER_EXIT=3; eval "$1"; echo BLOCK_END' _ "$rpm_blk" 2>&1)"; fi
    [[ "$out" == *"DID NOT FINISH (installer exit 3)"* && "$out" == *"record of an earlier install"* && "$out" != *"NOT ACTIVATED"* && "$out" != *"no firewall authority"* && "$out" == *"BLOCK_END"* ]] \
        && ok "D3 $fam, record COMMITTED of an earlier install: no false 'not activated'" || no "D3 $fam: ${out//$'\n'/|}"
done
rm -f "$STATE"

out="$(sh -c 'INSTALLER_EXIT=3; eval "$1"; echo BLOCK_END' _ "$rpm_blk" 2>&1)"
[[ "$out" == *"FIREWALL NOT ACTIVATED (INSTALL_STATE=unknown, installer exit 3)"* && "$out" == *"BLOCK_END"* ]] \
    && ok "R1 RPM %post (no errexit), install_state absent: banner prints" || no "R1: ${out//$'\n'/|}"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
