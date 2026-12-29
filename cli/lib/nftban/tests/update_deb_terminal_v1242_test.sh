#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: apt-get must not get the terminal as its input during an update
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_deb_terminal_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="UPDATE-06: apt puts the terminal it finds on its standard input in raw mode while dpkg runs, and the progress lines of the update then run down the screen as a staircase. The real update function runs on a pseudo terminal with an apt-get that does the same as apt; every line on the screen must end with carriage return and line feed."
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
# meta:ta.id="update_deb_terminal_v1242_test"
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

cat > "$T/bin/apt-get" <<'EOF'
#!/usr/bin/env python3
# As apt's pkgDPkgPM::StartPtyMagic: raw mode on the terminal of standard input while dpkg runs.
import os, sys, termios, time, tty
n = os.path.join(os.environ["T"], "apt")
calls = len(open(n).readlines()) if os.path.exists(n) else 0
with open(n, "a") as f:
    f.write("tty\n" if os.isatty(0) else "no-tty\n")
if os.isatty(0):
    old = termios.tcgetattr(0)
    tty.setraw(0)
    time.sleep(2)
    termios.tcsetattr(0, termios.TCSANOW, old)
else:
    time.sleep(2)
print("Setting up nftban-core")
sys.exit(100 if calls < int(os.environ.get("APT_FAILS", "0")) else 0)
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/dpkg-deb"; chmod 0755 "$T/bin/"*
cat > "$T/screen.py" <<'EOF'
import os, pty, sys
raw = b""
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", sys.argv[1]])
while True:
    try:
        b = os.read(fd, 65536)
    except OSError:
        break
    if not b:
        break
    raw += b
os.waitpid(pid, 0)
lines = raw.split(b"\n")[:-1]
bad = [l for l in lines if not l.endswith(b"\r")]
print("lines=%d stair=%d running=%d" % (len(lines), len(bad), raw.count(b"still running")))
for l in bad[:5]:
    print(repr(l[:120]))
EOF
ACT='_download_package(){ echo package > "$2"; }; _update_same_version_installed(){ return 1; }; _fix_broken_dpkg(){ return 0; }
( while sleep 0.3; do echo "  still running"; done ) & hb=$!; _update_via_deb 1.242.0; kill $hb'
for arm in "normal 0 0" "force 1 0" "retry-after-failure 0 1"; do
    read -r name force fails <<< "$arm"
    rm -f "$T/apt"
    out=$(APT_FAILS="$fails" ACTION="_NFTBAN_UPDATE_FORCE=$force; $ACT" python3 "$T/screen.py" "$T/run.sh" 2>&1)
    if [[ "$out" == *" stair=0 "* && "$out" != *"running=0"* && "$out" == *running=* ]]; then ok "$name: every line starts at the left edge ($out)"
    else no "$name: staircase" "$out"; fi
    [[ -s "$T/apt" ]] && ! grep -qx tty "$T/apt" && ok "$name: no apt-get call has the terminal as input" || no "$name: apt-get input" "$(cat "$T/apt" 2>/dev/null)"
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
