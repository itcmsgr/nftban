#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - G3: one symlink so the distro node exporter serves nftban.prom
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="metrics_distro_textfile_link_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241 G3 (row 1327). Sources the REAL lib/nftban_metrics.sh. A fake prometheus-node-exporter main process (a sleeping bash whose argv carries --collector.textfile.directory=<sandbox distro dir>) and a systemctl stub (MainPID) stand in for the Debian unit. Asserts: the textfile directory is read from the running process; link adds ONE symlink <distro dir>/nftban.prom -> <NFTBan textfile dir>/nftban.prom and is idempotent; the other files of the distro dir and its mode stay byte-identical (sha256 before/after link and unlink); an nftban.prom there that is not NFTBan's link (a file, or a link elsewhere) is refused with a message and left unchanged, and unlink leaves it too; unlink removes only NFTBan's link; another unit name (node_exporter) or a unit that reads NFTBan's own directory gets no link; a writer cycle (mktemp+mv of the real file) keeps the link pointing at the new file. Hermetic: mktemp sandbox, stubs only, no network, no firewall change."
#
# meta:input="sandbox dirs, a systemctl stub, a sleeping fake node exporter process"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sha256sum,stat,readlink,mktemp"
# meta:inventory.files="cli/lib/nftban/lib/nftban_metrics.sh"
# meta:inventory.binaries="bash,sha256sum,stat,readlink,mktemp,sleep"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_PROMETHEUS_TEXTFILE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="metrics_distro_textfile_link_v1241_test"
# meta:ta.owner="metrics"
# meta:ta.module="metrics"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$LIB/lib/nftban_metrics.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/metrics_link.XXXXXX")"
FAKE_PID=""
cleanup() { [[ -n "$FAKE_PID" ]] && kill "$FAKE_PID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/bin" "$T/conf" "$T/own" "$T/distro"
printf 'node_apt_upgrades_pending 0\n' > "$T/distro/apt.prom"
printf 'nvme_x 1\n' > "$T/distro/nvme.prom"
printf 'nftban_daemon_up 1\n' > "$T/own/nftban.prom"

# fake distro node exporter main process: argv carries the textfile directory
bash -c 'sleep 300; :' fake-node-exporter "--collector.textfile.directory=$T/distro" &
FAKE_PID=$!
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
[[ "$1" == show && " $* " == *" MainPID "* ]] && { cat "$MT/pid"; exit 0; }
exit 1
EOF
chmod +x "$T/bin/systemctl"
echo "$FAKE_PID" > "$T/pid"

run() {   # run <shell code using the lib functions>
    env PATH="$T/bin:$PATH" MT="$T" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" \
        NFTBAN_PROMETHEUS_TEXTFILE_DIR="$T/own" bash -c '
        source "$1" >/dev/null 2>&1 || exit 90
        set +e   # the lib sets -e; the snippets report rc themselves
        eval "$2"' _ "$SRC" "$1" 2>&1
}
snap() { (cd "$T/distro" && sha256sum apt.prom nvme.prom; stat -c '%a %U %G' .); }
L="$T/distro/nftban.prom"

echo "=== 1. directory read from the running process ==="
out=$(run '_nftban_metrics_distro_textfile_dir prometheus-node-exporter')
[[ "$out" == "$T/distro" ]] && ok "1a dir = the process's --collector.textfile.directory" || bad "1a: '$out'"
out=$(run '_nftban_metrics_distro_textfile_dir node_exporter')
[[ -z "$out" ]] && ok "1b another unit name (node_exporter): no distro dir" || bad "1b: '$out'"

echo "=== 2. link: one symlink, idempotent, other files byte-identical ==="
before=$(snap)
out=$(run '_nftban_metrics_link_distro_textfile prometheus-node-exporter true; echo rc=$?')
[[ -L "$L" && "$(readlink "$L")" == "$T/own/nftban.prom" ]] && ok "2a $L -> NFTBan's nftban.prom" || bad "2a: $(ls -l "$T/distro"); $out"
[[ "$out" == *"rc=0"* && "$out" == *"linked"* ]] && ok "2b rc 0, says linked" || bad "2b: $out"
out=$(run '_nftban_metrics_link_distro_textfile prometheus-node-exporter true; echo rc=$?')
[[ "$out" == *"rc=0"* && -L "$L" ]] && ok "2c second run: rc 0, same link" || bad "2c: $out"
[[ "$(snap)" == "$before" ]] && ok "2d apt.prom, nvme.prom and the dir mode/owner unchanged" || bad "2d: $(snap)"
[[ "$(cat "$L")" == "nftban_daemon_up 1" ]] && ok "2e read through the link" || bad "2e"

echo "=== 3. writer cycle (mktemp + mv of the real file) keeps the link valid ==="
tmp=$(mktemp "$T/own/nftban.prom.XXXXXX"); printf 'nftban_daemon_up 0\n' > "$tmp"; mv -f "$tmp" "$T/own/nftban.prom"
[[ "$(cat "$L")" == "nftban_daemon_up 0" ]] && ok "3a the link serves the replaced file" || bad "3a"

echo "=== 4. unlink removes only NFTBan's link ==="
out=$(run '_nftban_metrics_unlink_distro_textfile true; echo rc=$?')
[[ ! -e "$L" && ! -L "$L" && "$out" == *"rc=0"* ]] && ok "4a our link removed" || bad "4a: $out"
[[ "$(snap)" == "$before" ]] && ok "4b apt.prom, nvme.prom and the dir unchanged after unlink" || bad "4b"

echo "=== 5. a foreign nftban.prom is refused and kept ==="
printf 'someone else\n' > "$L"; f_before=$(sha256sum "$L")
out=$(run '_nftban_metrics_link_distro_textfile prometheus-node-exporter true; echo rc=$?')
[[ "$out" == *"rc=1"* && "$out" == *"not NFTBan's link, left unchanged"* && ! -L "$L" ]] && ok "5a regular file: refused with a message" || bad "5a: $out"
run '_nftban_metrics_unlink_distro_textfile true' >/dev/null
[[ "$(sha256sum "$L")" == "$f_before" ]] && ok "5b unlink leaves the foreign file byte-identical" || bad "5b"
rm -f "$L"; ln -s /dev/null "$L"
out=$(run '_nftban_metrics_link_distro_textfile prometheus-node-exporter true; echo rc=$?')
[[ "$out" == *"rc=1"* && "$(readlink "$L")" == /dev/null ]] && ok "5c a link elsewhere: refused, unchanged" || bad "5c: $out"
run '_nftban_metrics_unlink_distro_textfile true' >/dev/null
[[ "$(readlink "$L")" == /dev/null ]] && ok "5d unlink leaves a link elsewhere" || bad "5d"
rm -f "$L"

echo "=== 6. a unit that reads NFTBan's own directory gets no link ==="
kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null
bash -c 'sleep 300; :' fake-node-exporter "--collector.textfile.directory=$T/own" &
FAKE_PID=$!; echo "$FAKE_PID" > "$T/pid"
out=$(run '_nftban_metrics_link_distro_textfile prometheus-node-exporter true; echo rc=$?')
[[ "$out" == "rc=0" && ! -e "$T/own/nftban.prom.lnk" && ! -L "$T/own/nftban.prom" ]] && ok "6a no link when it already reads NFTBan's dir" || bad "6a: $out"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
