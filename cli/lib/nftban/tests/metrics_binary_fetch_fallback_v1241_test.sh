#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - metrics binary install downloads with curl when wget is absent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="metrics_binary_fetch_fallback_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="v1.241: nftban_metrics_install_from_binaries called wget only, so 'nftban metrics enable' failed on a host without wget (Rocky 9 cloud image: 'wget: command not found', rc 1). Sources the REAL lib/nftban_metrics.sh with PATH restricted to a sandbox bin dir (stub downloaders record their argv and fail, so nothing is downloaded or installed). Asserts: without wget, curl -fsSLO is called with the Prometheus release URL; with wget present, wget -q is still used (unchanged behaviour); with neither, a clear message names both tools and the re-run command, and no downloader runs. Hermetic: no network, no install, no firewall change."
#
# meta:input="sandbox bin dir with stub wget/curl"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,mktemp,ln"
# meta:inventory.files="cli/lib/nftban/lib/nftban_metrics.sh"
# meta:inventory.binaries="bash,mktemp,ln"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,TMPDIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="metrics_binary_fetch_fallback_v1241_test"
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

T="$(mktemp -d "${TMPDIR:-/tmp}/metrics_fetch.XXXXXX")"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/conf" "$T/tmp"
BASH_BIN="$(command -v bash)"

# mkbin <dir> <tools...> : a bin dir with the basic tools plus the named downloader stubs
mkbin() {
    local d="$1" t p; shift
    mkdir -p "$d"
    for t in mktemp mkdir rm cat grep cut tr; do p=$(command -v "$t") && ln -sf "$p" "$d/$t"; done
    for t in "$@"; do
        printf '#!%s\necho "%s $*" >> "%s/calls"\nexit 22\n' "$BASH_BIN" "$t" "$T" > "$d/$t"; chmod +x "$d/$t"
    done
}
run() {   # run <bin dir>
    : > "$T/calls"
    env -i PATH="$1" TMPDIR="$T/tmp" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" "$BASH_BIN" -c '
        source "$1" >/dev/null 2>&1 || exit 90
        set +e
        nftban_metrics_install_from_binaries true; echo "rc=$?"' _ "$SRC" 2>&1
}

echo "=== 1. no wget: curl is used ==="
mkbin "$T/b1" curl
out=$(run "$T/b1")
grep -q '^curl -fsSLO https://github.com/prometheus/prometheus/releases/download/' "$T/calls" && ok "1a curl -fsSLO <Prometheus release URL>" || bad "1a calls: $(cat "$T/calls"); out: $out"
[[ "$out" == *"Failed to download Prometheus"* && "$out" == *"rc=1"* ]] && ok "1b the stub's failure is reported (rc 1)" || bad "1b: $out"
[[ "$out" == *"command not found"* ]] && bad "1c 'command not found'" || ok "1c no 'command not found'"

echo "=== 2. wget present: wget is still used ==="
mkbin "$T/b2" wget curl
out=$(run "$T/b2")
grep -q '^wget -q https://github.com/prometheus/prometheus/releases/download/' "$T/calls" && ! grep -q '^curl' "$T/calls" && ok "2a wget -q, curl not called" || bad "2a calls: $(cat "$T/calls")"

echo "=== 3. neither: clear message, no downloader ==="
mkbin "$T/b3"
out=$(run "$T/b3")
[[ "$out" == *"neither wget nor curl is installed"* && "$out" == *"nftban metrics enable"* && "$out" == *"rc=1"* ]] && ok "3a message names both tools and the re-run command" || bad "3a: $out"
[[ ! -s "$T/calls" ]] && ok "3b no downloader ran" || bad "3b calls: $(cat "$T/calls")"

echo "=== 4. an archive that cannot be unpacked leaves nothing behind ==="
mkbin "$T/b4"; ln -sf "$(command -v tar)" "$T/b4/tar"; ln -sf "$(command -v gzip)" "$T/b4/gzip"
printf '#!%s\necho broken > "${!###*/}"\n' "$BASH_BIN" > "$T/b4/curl"; chmod +x "$T/b4/curl"
out=$(env -i PATH="$T/b4" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" "$BASH_BIN" -c '
    source "$1" >/dev/null 2>&1 || exit 90
    set +e
    eval "nftban_mktemp_dir() { mktemp -d -p \"$2\" x.XXXXXX; }"
    nftban_metrics_install_from_binaries true; echo "rc=$?"' _ "$SRC" "$T/tmp" 2>&1)
[[ "$out" == *"rc=1"* && "$out" == *"Could not unpack"* ]] && ok "4a the failure is reported" || bad "4a: $out"
[[ -z "$(ls -A "$T/tmp")" ]] && ok "4b the download directory is removed" || bad "4b left: $(ls "$T/tmp")"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]] && { echo "ALL PASS"; exit 0; }
exit 1
