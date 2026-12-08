#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 the shipped SELinux module is built at a format every EL accepts
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="selinux_module_format_pinned_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="SEL-EL10-1-POLICY-PP-VERSION-24-NOT-LOADABLE. MEASURED 2026-12-07: the el10 package's nftban.pp (built in almalinux:10, libsepol 3.11) is module format 24; stock Rocky 10.1 (libsepol 3.9) accepts 4-23 and stock Rocky 9.7 (3.6) 4-21, so semodule -i failed, nftband ran as init_t, NoNewPrivileges blocked exec of /usr/sbin/nft and every 10.1 install ended DEGRADED (v1.239.3 identical). Static checks on packaging/build_nftban.sh: the %install compiles nftban.pp through the devel Makefile with its own CHECKMODULE plus -c NFTBAN_SELINUX_MODULE_VERSION; the pinned version is <= 20 (libsepol 3.3 on EL9.0 accepts up to 20); the build reads the compiled module's format version back (semodule_unpackage + the u32 after 'SE Linux Module') and is FATAL on any other value; the %post keeps the host-compile fallback and its WARNING now carries the semodule cause. Lab proof (fresh Rocky 10.1 / 10.x / 9.x VMs, no selinux-policy-devel) is in the PR."
# meta:input="packaging/build_nftban.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,awk,sed"
# meta:inventory.files="packaging/build_nftban.sh"
# meta:inventory.binaries="bash,grep,awk,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="selinux_module_format_pinned_v1240_test"
# meta:ta.owner="security"
# meta:ta.module="selinux-el10-module-portable"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
SPEC="$REPO_ROOT/packaging/build_nftban.sh"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

echo "=== %install: nftban.pp module format pinned and verified ==="
inst="$(awk '/compile the policy module \(\.pp\) at build/{f=1} f{print} f&&/^# Validator spec file/{exit}' "$SPEC")"
[[ -n "$inst" ]] || { no "SELinux %install block not found"; echo "RESULTS: PASS=$PASS FAIL=$FAIL"; exit 1; }

v=""
[[ "$inst" =~ NFTBAN_SELINUX_MODULE_VERSION=([0-9]+) ]] && v="${BASH_REMATCH[1]}"
[[ -n "$v" ]] && ok "module format version is pinned (NFTBAN_SELINUX_MODULE_VERSION=$v)" || no "module format version is not pinned"
[[ -n "$v" ]] && (( v >= 19 && v <= 20 )) && ok "pinned version $v is accepted by EL9.0 libsepol 3.3 (max 20)" || no "pinned version '$v' is not <= 20"

re='make -f /usr/share/selinux/devel/Makefile CHECKMODULE="\\\$_nftban_cm -c \\\$NFTBAN_SELINUX_MODULE_VERSION" nftban\.pp'
[[ "$inst" =~ $re ]] && ok "compile passes -c <version> on top of the Makefile's own CHECKMODULE" || no "compile does not pass -c <version>"
grep -qF "sed -n 's/^CHECKMODULE := //p'" <<<"$inst" && ok "CHECKMODULE (incl. -M) is read from the devel Makefile, not hard-coded" || no "CHECKMODULE not read from the devel Makefile"
n_plain="$(grep -c 'make -f /usr/share/selinux/devel/Makefile nftban\.pp' <<<"$inst" || true)"
[[ "$n_plain" == 0 ]] && ok "no unpinned compile left in %install" || no "$n_plain unpinned compile(s) left in %install"
grep -qF 'semodule_unpackage install/selinux/nftban.pp' <<<"$inst" && ok "the built module is unpacked for a version check" || no "no read-back of the built module"
grep -qF 'od -An -tu4 -j 27 -N 4' <<<"$inst" && ok "format version read from the .mod header (u32 after 'SE Linux Module' and the policy type)" || no "format version not read"
grep -qE 'FATAL: nftban\.pp module format version is' <<<"$inst" && ok "a different format version is FATAL" || no "format version mismatch is not fatal"

echo "=== %post: fallback kept, cause printed ==="
post="$(awk '/Prefer the build-shipped nftban.pp/{f=1} f{print} f&&/^fi$/{exit}' "$SPEC")"
grep -qF 'make -f /usr/share/selinux/devel/Makefile nftban.pp' <<<"$post" && ok "host-compile fallback kept" || no "host-compile fallback removed"
grep -qE '_nftban_sel_err=\\\$\(semodule -i "\\\$_nftban_sel/nftban\.pp" 2>&1\)' <<<"$post" && ok "semodule error output is kept for the warning" || no "semodule error output discarded"
grep -qF 'semodule -i failed\${_nftban_sel_why:+: \$_nftban_sel_why}' <<<"$post" && ok "WARNING carries the cause" || no "WARNING does not carry the cause"
# OBS-GEOIP-DOWNLOAD-CONNECT-PERMISSION-DENIED-IN-UPGRADE-WINDOW: after the module loads and
# restorecon ran, a GeoIP refresh that failed while running as init_t is cleared and re-run.
geo="$(awk '/restorecon -R \/usr\/sbin\/nftban/{f=1} f{print}' <<<"$post")"
grep -qF 'systemctl is-failed --quiet nftban-core-geoip.service' <<<"$geo" \
    && grep -qF 'systemctl reset-failed nftban-core-geoip.service' <<<"$geo" \
    && grep -qF 'systemctl start --no-block nftban-core-geoip.service' <<<"$geo" \
    && ok "GeoIP refresh that failed without the module is re-run AFTER restorecon" || no "failed GeoIP refresh not re-run after the module load"
grep -qE '_nftban_sel_ok" = yes \] && systemctl is-failed' <<<"$geo" && ok "re-run only when the module did load" || no "GeoIP re-run not gated on the module load"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
