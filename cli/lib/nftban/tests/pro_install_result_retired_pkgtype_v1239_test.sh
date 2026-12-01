#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 install-result send retired; package_type never "source" for a package
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_install_result_retired_pkgtype_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 BUG-INSTALL-RESULT-STILL-SENT-TO-RETIRED-ENDPOINT + BUG-COMMUNITY-PACKAGE-TYPE-SOURCE-ON-EL9-SELINUX-SERVICE. I1: the RPM spec rendered from the REAL generator (packaging/build_nftban.sh) and the DEB postinst (copied verbatim into the package) contain no install-result send, and the shipped lib defines no sender. P1-P4: the REAL nftban_community_build_payload_v3 with rpm and dpkg stubbed to fail (as under the EL9 SELinux service domain), against a fake root: BUILD_TARGET + RPM %license LICENSE -> rpm; BUILD_TARGET + DEB doc copyright -> deb; BUILD_TARGET without a family file -> not source; VERSION without BUILD_TARGET -> source. In-memory, no network, no real send; the SELinux real-service run is a separate RC row."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,awk,sed,grep"
# meta:inventory.files="cli/lib/nftban/lib/nftban_pro.sh,packaging/build_nftban.sh,packaging/deb/postinst"
# meta:inventory.binaries="bash,jq,awk,sed,grep"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_COMMUNITY_CONF"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="pro_install_result_retired_pkgtype_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="telemetry"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PRO="$REPO/cli/lib/nftban/lib/nftban_pro.sh"
BUILD="$REPO/packaging/build_nftban.sh"
POSTINST="$REPO/packaging/deb/postinst"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "  NOT_EXECUTED: jq missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

echo "=== v1.239: install-result send retired ==="
# Render the REAL RPM spec from the REAL generator (same extraction as remove_retires_install_state_v1235_test).
awk '/^create_rpm_spec_nftban_core\(\) *\{/{n=1}
     n && /<<EOF$/{h=1}
     n && h && /^EOF$/{h=0; print; next}
     n{print}
     n && !h && /^\}$/{exit}' "$BUILD" > "$W/gen.sh"
mkdir -p "$W/SPECS"
(
    set +e
    export BUILD_DIR="$W" PROJECT_ROOT="$REPO"
    export PKG_VERSION="0.0.0-test" PKG_RELEASE="1" PKG_VERSION_DATE="2026-01-01"
    log_info(){ :; }; log_error(){ :; }; log_warn(){ :; }; log_success(){ :; }
    # shellcheck disable=SC1091
    . "$W/gen.sh"
    create_rpm_spec_nftban_core
) >/dev/null 2>&1
SPEC="$W/SPECS/nftban-core.spec"
PAT='nftban_send_install_result|install[-_]result'
if [[ ! -s "$SPEC" ]]; then
    no "I1 RPM spec not rendered — the scriptlet arm would be vacuous"
elif grep -En "$PAT" "$SPEC" "$POSTINST" >"$W/hits" 2>/dev/null || grep -En '^nftban_send_install_result\(\)' "$PRO" >>"$W/hits"; then
    no "I1 a scriptlet or the lib still carries the install-result sender" "$(head -n 3 "$W/hits" | tr '\n' ' ')"
else
    ok "I1 rendered RPM spec + DEB postinst send no install-result; lib defines no sender"
fi

echo "=== v1.239: package_type when the package query fails ==="
# rpm/dpkg present but failing, as in the EL9 SELinux-enforcing service domain.
mkdir -p "$W/bin"
printf '#!/bin/sh\nexit 1\n' > "$W/bin/rpm"; cp "$W/bin/rpm" "$W/bin/dpkg"; chmod 755 "$W/bin/rpm" "$W/bin/dpkg"
# The REAL builder, with its absolute install paths pointed at a per-arm fake root.
FN=$(awk '/^nftban_community_build_payload_v3\(\) *\{/{f=1} f{print} f && /^\}/{exit}' "$PRO")
[[ -n "$FN" ]] || { no "P0 nftban_community_build_payload_v3 not found"; echo "RESULT: FAIL"; exit 1; }

pkgtype(){  # <fake root>
    local r="$1" fn
    fn=$(printf '%s\n' "$FN" | sed -e "s#/usr/lib/nftban/#$r/usr/lib/nftban/#g" \
        -e "s#/usr/share/licenses/#$r/usr/share/licenses/#g" -e "s#/usr/share/doc/nftban-core/#$r/usr/share/doc/nftban-core/#g")
    PATH="$W/bin:$PATH" NFTBAN_CONFIG_DIR="$r/etc" NFTBAN_COMMUNITY_CONF="$r/etc/community.conf" \
        bash -c 'source "$1" >/dev/null 2>&1; nftban_pro_get_server_id(){ echo x; }; eval "$2"; nftban_community_build_payload_v3' \
        _ "$PRO" "$fn" 2>/dev/null | jq -r '.package_type // "MISSING"' 2>/dev/null || echo "ERROR"
}
mkroot(){ mkdir -p "$W/$1/usr/lib/nftban" "$W/$1/etc"; echo "0.0.0" > "$W/$1/usr/lib/nftban/VERSION"; }
mkroot rpm; echo "almalinux:9" > "$W/rpm/usr/lib/nftban/BUILD_TARGET"
mkdir -p "$W/rpm/usr/share/licenses/nftban-core"; : > "$W/rpm/usr/share/licenses/nftban-core/LICENSE"
mkroot deb; echo "ubuntu:24.04" > "$W/deb/usr/lib/nftban/BUILD_TARGET"
mkdir -p "$W/deb/usr/share/doc/nftban-core"; : > "$W/deb/usr/share/doc/nftban-core/copyright"
mkroot pkg; echo "unknown:0" > "$W/pkg/usr/lib/nftban/BUILD_TARGET"
mkroot src

got=$(pkgtype "$W/rpm"); [[ "$got" == rpm ]] && ok "P1 BUILD_TARGET + %license LICENSE -> rpm" || no "P1 expected rpm" "got $got"
got=$(pkgtype "$W/deb"); [[ "$got" == deb ]] && ok "P2 BUILD_TARGET + doc copyright -> deb" || no "P2 expected deb" "got $got"
got=$(pkgtype "$W/pkg"); [[ "$got" != source && "$got" != ERROR && "$got" != MISSING ]] \
    && ok "P3 packaged, family file absent -> $got (never source)" || no "P3 packaged tree reported as $got"
got=$(pkgtype "$W/src"); [[ "$got" == source ]] && ok "P4 VERSION without BUILD_TARGET -> source" || no "P4 expected source" "got $got"

echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
