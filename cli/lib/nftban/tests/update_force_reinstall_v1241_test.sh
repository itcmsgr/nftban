#!/usr/bin/env bash
# =============================================================================
# NFTBan - `update --force` on the installed version really reinstalls (v1.241 row 502)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_force_reinstall_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="Row 502 (BUG-UPDATE-FORCE-DOES-NOT-REINSTALL): `nftban update --force` on the installed version ran `apt-get install` / `dnf install`, which for the same version do nothing and return 0, and printed 'DEB/RPM installed successfully'. Runs the REAL _update_via_deb and _update_via_rpm with stubbed download/validation helpers and PATH stubs for dpkg-deb, dpkg-query, apt-get, rpm, dnf that behave like the real tools: a plain install of the installed version changes nothing; `apt-get install --reinstall` / `dnf reinstall` replace the probe file (new inode). Pins: force + same version asks for a reinstall and reports success only when the probe file was replaced; a package manager that returns 0 without replacing it is reported as NOT reinstalled with rc 1; force + a different version keeps the plain install. In-memory sandbox; no package manager runs."
# meta:input="cli/lib/nftban/cli/cmd_update_methods.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,mkdir,cat,chmod,grep,cp,mv,stat,rm"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update_methods.sh"
# meta:inventory.binaries="bash,mktemp,mkdir,cat,chmod,grep,cp,mv,stat,rm"
# meta:inventory.env_vars="_UPDATE_REINSTALL_PROBE,_NFTBAN_UPDATE_FORCE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_force_reinstall_v1241_test"
# meta:ta.owner="update"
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
METHODS="$(cd "$HERE/.." && pwd)/cli/cmd_update_methods.sh"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
# Package-manager stubs. $PKGV = version in the package file, $INSTV = installed version,
# $PROBE = the shipped file; $NOOP_REINSTALL=1 makes a reinstall return 0 without writing.
cat > "$W/bin/dpkg-deb" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == "--info" ]] && exit 0
[[ "$1" == "-f" && "$3" == Package ]] && { echo nftban-core; exit 0; }
[[ "$1" == "-f" && "$3" == Version ]] && { echo "$PKGV"; exit 0; }
exit 1
STUB
cat > "$W/bin/dpkg-query" <<'STUB'
#!/usr/bin/env bash
printf '%s' "$INSTV"
STUB
cat > "$W/bin/rpm" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "-qp "*"%{NAME}"*) echo -n nftban-core ;;
    "-qp "*"%{VERSION}-%{RELEASE}"*) echo -n "$PKGV" ;;
    "-q "*"%{VERSION}-%{RELEASE}"*) echo -n "$INSTV" ;;
    "-qp "*) exit 0 ;;
esac
exit 0
STUB
replace_probe='cp "$PROBE" "$PROBE.new" && mv -f "$PROBE.new" "$PROBE"'
cat > "$W/bin/apt-get" <<STUB
#!/usr/bin/env bash
echo "apt-get \$*" >> "\$REC"
if [[ " \$* " == *" --reinstall "* ]]; then
    [[ "\${NOOP_REINSTALL:-0}" == 1 ]] || { $replace_probe; }
    echo "Reinstall done"; exit 0
fi
[[ "\$PKGV" == "\$INSTV" ]] && { echo "nftban-core is already the newest version (\$INSTV)."; exit 0; }
$replace_probe; exit 0
STUB
cat > "$W/bin/dnf" <<STUB
#!/usr/bin/env bash
echo "dnf \$*" >> "\$REC"
if [[ "\$1" == reinstall ]]; then
    [[ "\${NOOP_REINSTALL:-0}" == 1 ]] || { $replace_probe; }
    echo "Complete!"; exit 0
fi
[[ "\$PKGV" == "\$INSTV" ]] && { echo "Nothing to do."; exit 0; }
$replace_probe; exit 0
STUB
chmod 755 "$W/bin/"*

run() { # run <case> <deb|rpm> <pkg-version> <installed-version> [NOOP_REINSTALL]
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d"
    echo "cli v1" > "$d/probe"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$d" REC="$d/rec" PROBE="$d/probe" PKGV="$3" INSTV="$4" \
        NOOP_REINSTALL="${5:-0}" _UPDATE_REINSTALL_PROBE="$d/probe" KIND="$2" TMPDIR="$d" \
        bash -c '
        source "$1" >/dev/null 2>&1 || { echo "LOAD FAILED"; exit 9; }
        set +e +o pipefail
        _NFTBAN_UPDATE_FORCE=1
        _update_log() { echo "[$1] ${*:2}"; }
        _detect_system_pkg_manager() { echo "$KIND"; }
        _get_package_url() { echo "https://example.invalid/pkg"; }
        _get_distro_package_name() { echo "nftban-core.pkg"; }
        _download_package() { : > "$2"; }
        _validate_package_for_system() { return 0; }
        _remove_immutable_flags() { return 0; }
        _fix_broken_dpkg() { return 0; }
        before=$(stat -c %i "$PROBE")
        rc=0; "_update_via_$KIND" "$PKGV" || rc=$?
        echo "rc=$rc"
        [[ "$(stat -c %i "$PROBE")" != "$before" ]] && echo "PROBE=replaced" || echo "PROBE=same"' _ "$METHODS" 2>&1
}

echo "=== update_force_reinstall_v1241 ==="

for kind in deb rpm; do
    K="${kind^^}"
    # same version, force -> reinstall, file replaced, success
    out="$(run "${kind}1" "$kind" 1.241.0 1.241.0)"
    if [[ "$kind" == deb ]]; then
        grep -q -- "--reinstall" "$W/${kind}1/rec" && ok "$K same version: package manager asked to reinstall" || no "$K no reinstall: $(cat "$W/${kind}1/rec" 2>/dev/null)"
    else
        grep -q "^dnf reinstall" "$W/${kind}1/rec" && ok "$K same version: package manager asked to reinstall" || no "$K no reinstall: $(cat "$W/${kind}1/rec" 2>/dev/null)"
    fi
    grep -qx "PROBE=replaced" <<<"$out" && grep -qx "rc=0" <<<"$out" && grep -q "installed successfully" <<<"$out" \
        && ok "$K same version: files replaced, success claimed" || no "$K same version: ${out//$'\n'/|}"

    # same version, package manager returns 0 but writes nothing -> no success claim
    out="$(run "${kind}2" "$kind" 1.241.0 1.241.0 1)"
    grep -qx "rc=1" <<<"$out" && ! grep -q "installed successfully" <<<"$out" && grep -q "did NOT reinstall" <<<"$out" \
        && ok "$K no-op reinstall: reported as NOT reinstalled, rc 1" || no "$K no-op reinstall: ${out//$'\n'/|}"

    # different version, force -> plain install (no reinstall verb)
    out="$(run "${kind}3" "$kind" 1.241.1 1.241.0)"
    if grep -qE -- "--reinstall|^dnf reinstall" "$W/${kind}3/rec"; then no "$K new version used reinstall"
    else grep -qx "rc=0" <<<"$out" && ok "$K new version: plain install, rc 0" || no "$K new version: ${out//$'\n'/|}"; fi
done

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
