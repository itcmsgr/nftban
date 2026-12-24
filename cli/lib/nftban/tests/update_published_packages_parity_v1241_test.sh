#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - `update status` names only packages a release publishes (UX-01)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="update_published_packages_parity_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 UX-01: `nftban update status` listed debian11 and ubuntu20.04 packages that no release publishes. P1 parity: _nftban_published_packages (cmd_update_detection.sh) equals the *.rpm/*.deb names in .github/workflows/release.yml ASSETS_TO_REPLACE; P3: and the build matrix. Runs the REAL _cmd_update_status text with detection stubbed: the compatibility lines come from that list, and a host whose expected package is not published (debian 11, ubuntu 20.04) is told so; a published one is not. Hermetic, no network, no package change."
# meta:input="repo files; stubbed detection"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,awk"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_detection.sh,.github/workflows/release.yml"
# meta:inventory.binaries="bash,awk"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_published_packages_parity_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="update"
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
LIB="$(cd "$HERE/.." && pwd)"
ROOT="$(cd "$LIB/../../.." && pwd)"
UPD="$LIB/cli/cmd_update.sh"
DET="$LIB/cli/cmd_update_detection.sh"
REL="$ROOT/.github/workflows/release.yml"
BASH_BIN="$(command -v bash)"
PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
for f in "$UPD" "$DET" "$REL"; do [[ -r "$f" ]] || { echo "PRECONDITION: $f not readable"; exit 2; }; done

T=$(mktemp -d "${TMPDIR:-/tmp}/upd_pub.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
fn() { awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}' "$2"; }
{ fn _nftban_published_packages "$DET"; fn _nftban_package_published "$DET"; fn _nftban_published_targets "$DET"
  fn _cmd_update_status "$UPD"; } > "$T/fns.sh"
grep -q '^_cmd_update_status() {' "$T/fns.sh" || { echo "PRECONDITION: _cmd_update_status not found"; exit 2; }

echo "=== P1 parity with the release publish step ==="
rel=$(awk '/ASSETS_TO_REPLACE=\(/{f=1; next} f&&/\)/{exit} f' "$REL" | grep -oE 'nftban-[A-Za-z0-9._-]+\.(rpm|deb)' | sort | tr '\n' ' ')
cli=$(env -i PATH=/usr/bin:/bin "$BASH_BIN" -c 'source "$1"; _nftban_published_packages' _ "$T/fns.sh" | sort | tr '\n' ' ')
[[ -n "$rel" && "$rel" == "$cli" ]] && ok "P1 published list == release.yml ASSETS_TO_REPLACE packages ($cli)" || bad "P1 release=[$rel] cli=[$cli]"
grep -qE 'debian11|ubuntu20\.04' <<< "$cli" && bad "P2 an unpublished target is in the list" || ok "P2 debian11 / ubuntu20.04 are not in the list"

status() {  # distro version family expected-package
    env -i PATH=/usr/bin:/bin D="$1" V="$2" F="$3" E="$4" "$BASH_BIN" -c '
        set -Eeuo pipefail
        _load_config() { :; }; _update_banner() { :; }; _detect_install_type() { echo "$F"; }
        _get_current_version() { echo 1.241.0; }; _detect_system_pkg_manager() { echo "$F"; }
        _detect_distro() { echo "$F:$D:$V"; }; _get_distro_package_name() { echo "$E"; }
        dpkg-query() { echo "nftban-core 1.241.0"; }; rpm() { echo "nftban-core-1.241.0"; }
        source "$1"; _cmd_update_status' _ "$T/fns.sh" 2>&1
}

mat=$(awk '/^  build-rpm:/{k="rpm"} /^  build-deb:/{k="deb"} /^  [a-z]/&&!/^  build-(rpm|deb):/{k=""}
           k!="" && $1=="-" && $2=="distro:" {print "nftban-" $3 (k=="rpm" ? "-x86_64.rpm" : "-amd64.deb")}' "$REL" | sort | tr '\n' ' ')
[[ -n "$mat" && "$mat" == "$cli" ]] && ok "P3 published list == release.yml build matrix (rpm and deb jobs)" || bad "P3 matrix=[$mat] cli=[$cli]"

echo "=== real _cmd_update_status ==="
out=$(status ubuntu 24.04 deb nftban-ubuntu24.04-amd64.deb); rc=$?
[[ $rc -eq 0 ]] && ok "S0 runs under strict mode (rc 0)" || bad "S0 rc=$rc: $out"
grep -q '• Debian packages: debian12, debian13$' <<< "$out" && grep -q '• Ubuntu packages: ubuntu22.04, ubuntu24.04, ubuntu26.04$' <<< "$out" \
    && ok "S1 compatibility lines list only published targets" || bad "S1: $(grep -E 'packages:' <<< "$out")"
! grep -q 'NOT published' <<< "$out" && ok "S2 published host: no warning" || bad "S2: $out"
out=$(status debian 11 deb nftban-debian11-amd64.deb)
grep -q 'nftban-debian11-amd64.deb is NOT published: NFTBan ships no package for debian 11' <<< "$out" \
    && ok "S3 debian 11 host: told its package is not published (negative arm)" || bad "S3: $out"
out=$(status ubuntu 20.04 deb nftban-ubuntu20.04-amd64.deb)
grep -q 'nftban-ubuntu20.04-amd64.deb is NOT published' <<< "$out" && ok "S4 ubuntu 20.04 host: not published" || bad "S4: $out"
out=$(status el 9 rpm nftban-el9-x86_64.rpm)
! grep -q 'NOT published' <<< "$out" && grep -q 'el9 packages work on' <<< "$out" && ok "S5 el9 host: published, rpm notes unchanged" || bad "S5: $out"

grep -q 'Fedora 39+' <<< "$out" && bad "S6 still says that el10 packages work on Fedora" || ok "S6 no untested Fedora promise"
want=$(awk '$1=="go"{print $2}' "$ROOT/go.mod")
grep -qF "**Go ${want}+**" "$ROOT/README.md" && ok "G1 README Go version == go.mod ($want)" || bad "G1 README Go version differs from go.mod ($want)"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && echo "ALL PASS"
[[ $FAIL -eq 0 ]]
