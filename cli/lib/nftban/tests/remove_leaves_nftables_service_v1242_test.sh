#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - package removal does not touch nftables.service
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="remove_leaves_nftables_service_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="BUG-PACKAGE-REMOVE-RELOADS-NFTABLES-CLEARS-FOREIGN-RULES. On Enterprise Linux a reload, restart or stop of nftables.service clears the whole ruleset, so the complete removal of the package also removed the rules of Docker and of the administrator. The removal deletes the NFTBan tables itself and needs no reload. R0 the RPM spec is rendered from the REAL generator; S1-S4 no removal script (DEB prerm and postrm, RPM %preun and %postun) reloads, restarts, stops or kills nftables; T1 the removal still releases the NFTBan tables; C1 control: the matcher finds each form when it is added. Set RMNFT_SUBJECT_ROOT to an older tree (e.g. v1.241.1): S2 and S4 must FAIL there."
# meta:inventory.files="remove_leaves_nftables_service_v1242_test.sh"
# meta:inventory.binaries="bash,awk,grep,sed,mktemp"
# meta:inventory.env_vars="RMNFT_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="remove_leaves_nftables_service_v1242_test"
# meta:ta.owner="packaging"
# meta:ta.module="package-remove-state"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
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
ROOT="${RMNFT_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
BUILD="$ROOT/packaging/build_nftban.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.242: package removal does not touch nftables.service ==="
for f in "$BUILD" "$ROOT/packaging/deb/prerm" "$ROOT/packaging/deb/postrm"; do
    [[ -f "$f" ]] || { echo "  NOT_EXECUTED: $f missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
done
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

# ---- R0 · render the REAL RPM spec from the REAL generator -------------------------
awk '/^create_rpm_spec_nftban_core\(\) *\{/{n=1}
     n && /<<EOF$/{h=1}
     n && h && /^EOF$/{h=0; print; next}
     n{print}
     n && !h && /^\}$/{exit}' "$BUILD" > "$W/gen.sh"
mkdir -p "$W/SPECS"
(
    set +e
    export BUILD_DIR="$W" PROJECT_ROOT="$ROOT"
    export PKG_VERSION="0.0.0-test" PKG_RELEASE="1" PKG_VERSION_DATE="2026-01-01"
    log_info(){ :; }; log_error(){ :; }; log_warn(){ :; }; log_success(){ :; }
    # shellcheck disable=SC1091
    . "$W/gen.sh"
    create_rpm_spec_nftban_core
) >"$W/gen.out" 2>"$W/gen.err" || true
SPEC="$W/SPECS/nftban-core.spec"
scriptlet(){ awk -v s="%$1" '$0==s{n=1;next} n && /^%[a-z]+( |$)/{exit} n{print}' "$SPEC"; }
if [[ -s "$SPEC" ]]; then
    scriptlet preun > "$W/rpm_preun"; scriptlet postun > "$W/rpm_postun"
fi
if [[ -s "$W/rpm_preun" && -s "$W/rpm_postun" ]]; then
    ok "R0 RPM %preun and %postun rendered from packaging/build_nftban.sh"
else
    no "R0 RPM scripts not rendered — the RPM arms would be vacuous"
    echo "Results: $PASS passed, $FAIL failed"; echo "RESULT: FAIL"; exit 1
fi
cp "$ROOT/packaging/deb/prerm" "$W/deb_prerm"; cp "$ROOT/packaging/deb/postrm" "$W/deb_postrm"

# Code lines that change nftables.service. Comments do not count; continued lines are joined.
VERB='(reload|restart|stop|kill|try-restart|reload-or-restart|try-reload-or-restart|condrestart)'
hits(){
    sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ta' -e '}' "$1" | grep -vE '^[[:space:]]*#' \
        | grep -E "(systemctl|deb-systemd-invoke)[^;&|#]*[[:space:]]${VERB}[[:space:]][^;&|#]*nftables|service[[:space:]]+nftables[[:space:]]+${VERB}|systemctl[^;&|#]*[[:space:]](disable|mask)[[:space:]][^;&|#]*--now[^;&|#]*nftables" || true
}
# ---- S1-S4 · no removal script does it --------------------------------------------
n=0
for s in deb_prerm deb_postrm rpm_preun rpm_postun; do
    n=$((n+1)); h="$(hits "$W/$s")"
    [[ -z "$h" ]] && ok "S$n $s leaves nftables.service alone" || no "S$n $s changes nftables.service" "$h"
done
# ---- T1 · the NFTBan tables are still removed by the script itself -----------------
for s in deb_postrm rpm_postun; do
    if grep -qE '^[[:space:]]+_nftban_release_tables[[:space:]]*$' "$W/$s"; then ok "T1 $s releases the NFTBan tables itself"
    else no "T1 $s does not release the NFTBan tables"; fi
done
# ---- C1 · control: the matcher sees each form --------------------------------------
c=0; bad=""
while IFS= read -r l; do
    c=$((c+1)); { cat "$W/rpm_postun"; printf '%b\n' "$l"; } > "$W/mut"
    [[ -n "$(hits "$W/mut")" || -z "$l" ]] || bad="$bad [$l]"
done <<'FORMS'
    systemctl reload nftables.service 2>/dev/null || true
    systemctl --no-block restart nftables
    systemctl stop nftband.service nftables.service
    systemctl disable --now nftables
    service nftables restart
    systemctl try-restart \\\n        nftables.service
FORMS
printf '    # systemctl reload nftables.service\n' > "$W/mut"
[[ -z "$(hits "$W/mut")" ]] || bad="$bad [comment]"
[[ "$c" -eq 6 && -z "$bad" ]] && ok "C1 the matcher finds all $c forms and ignores a comment" || no "C1 matcher control" "forms=$c missed:$bad"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
