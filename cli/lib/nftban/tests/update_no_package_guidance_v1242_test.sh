#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: an update that got no package has not failed an installation
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_no_package_guidance_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-UPDATE-DOWNLOAD-FAILURE-FALSE-RECOVERY-GUIDANCE: when the download, the checksum or the version lookup fails, nothing was installed. The real update function must then write no install_fail row and no update_failed marker (it stops automatic updates for 7 days), and must not advise repair, rollback or force. A real package manager failure keeps all of them."
# meta:input="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_methods.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,python3"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_methods.sh"
# meta:inventory.binaries="bash,python3"
# meta:inventory.env_vars="NFTBAN_TEST_REPO_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_no_package_guidance_v1242_test"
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
REPO="${NFTBAN_TEST_REPO_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/         | /'; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# The real update command from the repository; only the host (package tools, services) is a stub.
cat > "$T/run.sh" <<'EOF'
export NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" NFTBAN_DATA_DIR="$T/data" NFTBAN_LOG_DIR="$T/log" \
       NFTBAN_RUN_DIR="$T/run" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_CACHE_DIR="$T/cache"
mkdir -p "$NFTBAN_DATA_DIR/state" "$NFTBAN_LOG_DIR" "$NFTBAN_RUN_DIR" "$NFTBAN_CONFIG_DIR" "$NFTBAN_CACHE_DIR"
nftban_mktemp_dir(){ mktemp -d "$T/dl.XXXXXX"; }
source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" || exit 90
_update_log(){ printf '[%s] %s\n' "$1" "${*:2}"; }
_detect_install_type(){ echo deb; }
_detect_system_pkg_manager(){ echo deb; }
_get_current_version(){ echo 1.241.1; }
_get_distro_package_name(){ echo nftban-test-amd64.deb; }
_validate_package_for_system(){ return 0; }
_remove_immutable_flags(){ return 0; }
_restore_owned_immutable_flags(){ return 0; }
_update_fs_restriction_preflight(){ return 0; }
_create_backup(){ return 0; }
_update_inhibit_cadence_timers(){ return 0; }
_update_restore_cadence_timers(){ return 0; }
_forensic_begin(){ :; }; _forensic_event(){ :; }; _forensic_snapshot(){ :; }
_forensic_end(){ :; }; _forensic_installer_slice(){ :; }
_update_write_history(){ printf '%s\n' "$*" >> "$T/history"; }
eval "$ACTION"
EOF
export REPO T PATH="$T/bin:$PATH"

cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" url=""
while [[ $# -gt 0 ]]; do case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
[[ "$CASE" == no-network || -z "$out" ]] && exit 6
if [[ "$url" == */SHA256SUMS ]]; then
    sum=$(printf 'package' | sha256sum); sum="${sum%% *}"
    [[ "$CASE" == bad-checksum ]] && sum="${sum//[0-9]/0}"
    printf '%s  nftban-test-amd64.deb\n' "$sum" > "$out"
else printf 'package' > "$out"; fi
EOF
printf '#!/usr/bin/env bash\n[[ "$CASE" != bad-package ]]\n' > "$T/bin/dpkg-deb"
printf '#!/usr/bin/env bash\necho run >> "$T/apt"; exit 100\n' > "$T/bin/apt-get"
chmod 0755 "$T/bin/"*

run(){ # run <case> <version argument>
    rm -f "$T/history" "$T/apt" "$T/data/state/update_failed"
    RC=0; OUT=$(CASE="$1" ACTION="_cmd_update_main_locked github '$2'" bash "$T/run.sh" 2>&1) || RC=$?
}

for c in no-network bad-checksum bad-package; do
    echo "=== $c ==="
    run "$c" 1.242.0
    [[ $RC -eq 1 ]] && ok "exit code 1" || no "exit code $RC, expected 1" "$OUT"
    [[ "$OUT" != *"completed in"* ]] && ok "does not say that the installation completed" || no "says completed" "$OUT"
    [[ ! -e "$T/apt" ]] && ok "the package manager was not started" || no "apt-get was started"
    [[ ! -e "$T/history" ]] && ok "no install_fail row" || no "history row written" "$(cat "$T/history")"
    [[ ! -e "$T/data/state/update_failed" ]] && ok "no marker that stops automatic updates" || no "update_failed written"
    if [[ "$OUT" == *"nothing was installed or changed"* && "$OUT" == *"run the same update command again"* \
          && "$OUT" != *"update rollback"* && "$OUT" != *"update repair"* && "$OUT" != *"update force"* ]]; then
        ok "says that nothing changed and what to do next"
    else no "guidance" "$OUT"; fi
done

echo "=== latest version not known ==="
run no-network ""
[[ $RC -eq 1 && ! -e "$T/history" && ! -e "$T/data/state/update_failed" ]] && ok "no row, no marker" || no "rc=$RC" "$OUT"

echo "=== the package manager ran and failed ==="
run apt-fails 1.242.0
[[ $RC -ne 0 && -e "$T/apt" ]] && ok "apt-get ran and failed (rc=$RC)" || no "rc=$RC" "$OUT"
[[ "$(cat "$T/history" 2>/dev/null)" == *install_fail* ]] && ok "install_fail row kept" || no "no install_fail row"
[[ -e "$T/data/state/update_failed" ]] && ok "marker kept" || no "no marker"
[[ "$OUT" == *"nftban update repair"* && "$OUT" != *"nftban update rollback"* && "$OUT" != *"nftban update force"* ]] \
    && ok "only repair is named (rollback or force could mix two versions)" || no "guidance" "$OUT"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
