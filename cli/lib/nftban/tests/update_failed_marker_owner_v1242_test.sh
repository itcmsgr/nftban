#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: only a failed update recorded by root stops automatic updates
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_failed_marker_owner_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="SEC-NFTBAN-OWNED-STATE-LEFTOVERS-UPDATE-FAILED-AND-THROTTLE-FILES: state/update_failed stops automatic updates for the cooldown time. The real update auto run and update preflight accept the file only when root owns it and its date is not in the future; a failed update replaces the file instead of writing into the old one."
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_helpers.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_TEST_REPO_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="none"
# meta:inventory.privileges="none"
# meta:ta.id="update_failed_marker_owner_v1242_test"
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
REPO="${NFTBAN_TEST_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/         | /'; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
M="$T/data/state/update_failed"

# The owner that the code sees is OWNER (the test does not run as root); everything else is the real stat.
cat > "$T/bin/stat" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *'%u %Y'*update_failed ]]; then set -- "${@/'%u %Y'/$OWNER %Y}"; fi
PATH="${PATH#"$T/bin:"}" exec stat "$@"
EOF
printf '#!/usr/bin/env bash\nexit 100\n' > "$T/bin/apt-get"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/dpkg-deb"
printf '#!/usr/bin/env bash\nexit 1\n' | tee "$T/bin/nft" > "$T/bin/nftban"
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" url=""
while [[ $# -gt 0 ]]; do case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
[[ -n "$out" ]] || exit 6
if [[ "$url" == */SHA256SUMS ]]; then
    sum=$(printf 'package' | sha256sum); printf '%s  nftban-test-amd64.deb\n' "${sum%% *}" > "$out"
else printf 'package' > "$out"; fi
EOF
chmod 0755 "$T/bin/"*
mkdir -p "$T/etc/conf.d" "$T/data/state" "$T/log" "$T/run" "$T/cache"
echo 'NFTBAN_UPDATE_AUTO_ENABLED=true' > "$T/etc/conf.d/update.conf"
# The real update commands; only the host (package tools, services) is a stub.
cat > "$T/run.sh" <<'EOF'
export NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" NFTBAN_DATA_DIR="$T/data" NFTBAN_LOG_DIR="$T/log" \
       NFTBAN_RUN_DIR="$T/run" NFTBAN_WRITERS_DIR="$T/run" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_CACHE_DIR="$T/cache"
source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" || exit 90
_update_log(){ printf '[%s] %s\n' "$1" "${*:2}"; }
nftban_panel_get_admin_email(){ :; }
_update_detect_ssh_port(){ echo 22; }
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
_update_write_history(){ :; }
eval "$ACTION"
EOF
export REPO T PATH="$T/bin:$PATH"
run(){ RC=0; OUT=$(OWNER="$1" ACTION="$2" bash "$T/run.sh" 2>&1) || RC=$?; }

check(){ # check <text> <owner> <date> <stops: yes|no>
    local a p
    rm -f "$M"; [[ -z "$3" ]] || { echo x > "$M"; touch -d "$3" "$M"; }
    run "$2" _cmd_update_preflight; p=$(grep 'Circuit breaker' <<< "$OUT")
    run "$2" _cmd_update_auto_run; a="$OUT"
    if [[ "$4" == yes ]]; then
        [[ "$p" == *"[FAIL]"*"Circuit breaker active"* ]] && ok "$1: preflight stops" || no "$1: preflight does not stop" "$p"
        [[ "$a" == *"Circuit breaker active"* ]] && ok "$1: automatic update stops" || no "$1: automatic update does not stop" "$a"
    else
        [[ "$p" == *"[PASS]"* ]] && ok "$1: preflight goes on" || no "$1: preflight stops" "$p"
        [[ "$a" == *"requires notification email"* && "$a" != *"Circuit breaker active"* ]] && ok "$1: automatic update goes on" || no "$1: automatic update stops" "$a"
    fi
}
echo "=== which record stops the automatic update ==="
check "no record"                     0    ""          no
check "root, one hour ago"            0    "-1 hour"   yes
check "root, 8 days ago"              0    "-8 days"   no
check "root, date in the future"      0    "+300 days" no
check "other account, one hour ago"   4242 "-1 hour"   no
check "other account, in the future"  4242 "+300 days" no

echo "=== a failed update replaces an old file ==="
echo keep > "$T/other"; rm -f "$M"; ln -s "$T/other" "$M"
run 0 "_cmd_update_main_locked github 1.242.0"
[[ $RC -ne 0 && -f "$M" && ! -L "$M" && "$(cat "$M")" =~ ^20[0-9-]+T[0-9:]+Z$ ]] && ok "the new record is a file of its own" || no "record not replaced (rc=$RC)" "$(ls -l "$M")
$OUT"
[[ "$(cat "$T/other")" == keep ]] && ok "the other file is unchanged" || no "the other file was written"
[[ "$(command stat -c %a "$M")" == 640 ]] && ok "mode 0640, as in setup/fhs-state-policy.sh" || no "mode $(command stat -c %a "$M")"
run 0 _cmd_update_auto_run
[[ "$OUT" == *"Circuit breaker active"* ]] && ok "the new record stops the next automatic update" || no "the new record does not count" "$OUT"
n=$(grep -c 'nftban_put_line "$_fail_marker"' "$REPO/cli/lib/nftban/cli/cmd_update.sh")
w=$(grep -c '> "$_fail_marker"' "$REPO/cli/lib/nftban/cli/cmd_update.sh")
[[ $n -eq 3 && $w -eq 0 ]] && ok "all three writers replace the file" || no "writers: $n replace, $w write into the old file"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
