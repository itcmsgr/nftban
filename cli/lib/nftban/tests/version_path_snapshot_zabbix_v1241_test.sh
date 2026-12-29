#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: snapshot and zabbix read the packaged VERSION file
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="version-path-snapshot-zabbix-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="version_path_snapshot_zabbix_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="version"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-SNAPSHOT-ZABBIX-READ-NONEXISTENT-VERSION-FILE (v1.241). `nftban snapshot create` read /usr/share/nftban/VERSION and the zabbix basic push read /etc/nftban/VERSION; neither file is packaged, so both always reported version unknown. The packaged file is ${NFTBAN_LIB_DIR}/VERSION (lib/version.sh reads the same). Runs the REAL nftban_snapshot_create and the REAL _cmd_zabbix_push fallback (exporter absent, zabbix_sender stub records its argv) against a temp lib dir: VERSION 9.8.7 -> snapshot version 9.8.7 and nftban.version 9.8.7; no VERSION file -> unknown (negative arm). Static: neither old path is read. Run against the R4+R7 tree the checks FAIL (negative control). Hermetic; writes only to a temp dir."
# meta:inventory.files="cli/lib/nftban/cli/cmd_snapshot.sh,cli/lib/nftban/cli/cmd_zabbix.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/lib" "$W/data" "$W/bin"
fn() { awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^}/{exit}' "$1"; }
{ printf 'source %q\n' "$LIB_DIR/lib/nft_writers.sh"; fn "$LIB_DIR/cli/cmd_snapshot.sh" nftban_snapshot_create; } > "$W/snap.sh"
fn "$LIB_DIR/cli/cmd_zabbix.sh" _cmd_zabbix_push > "$W/zbx.sh"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >> "$ZBX_ARGS"\n' > "$W/bin/zabbix_sender"; chmod +x "$W/bin/zabbix_sender"

stubs='
nftban_nft_ban_entries() { echo "1 2 - 3"; }
nftban_count_sum() { echo 6; }; nftban_count_is_known() { [[ "$1" =~ ^[0-9]+$ ]]; }
nftban_count_json() { echo "$1"; }
_zabbix_print_info() { :; }; _zabbix_print_warning() { :; }; _zabbix_print_error() { :; }; _zabbix_print_success() { :; }
_zabbix_config_get() { case "$1" in NFTBAN_ZABBIX_SERVER) echo 192.0.2.50;; NFTBAN_ZABBIX_ENABLED) echo true;; *) echo "$2";; esac; }
'
snap_version() {
    rm -f -- "$W"/data/snapshots/*.json
    NFTBAN_LIB_DIR="$W/lib" NFTBAN_DATA_DIR="$W/data" PATH="$W/bin:/usr/bin:/bin" \
        bash -c "$stubs"'source "$1"; nftban_snapshot_create >/dev/null 2>&1' _ "$W/snap.sh"
    local -a fs=("$W"/data/snapshots/snapshot-*.json)
    local f="${fs[0]}"
    [[ -f "$f" ]] && sed -n 's/.*"version": "\([^"]*\)".*/\1/p' "$f"
}
zbx_version() {
    : > "$W/zargs"
    NFTBAN_LIB_DIR="$W/lib" ZBX_ARGS="$W/zargs" PATH="$W/bin:/usr/bin:/bin" \
        bash -c "$stubs"'source "$1"; _cmd_zabbix_push >/dev/null 2>&1' _ "$W/zbx.sh"
    awk 'p{print; exit} $0=="nftban.version"{getline; if ($0=="-o") p=1}' "$W/zargs"
}

echo "[1] packaged VERSION present"
printf '9.8.7\n' > "$W/lib/VERSION"
v=$(snap_version); [[ "$v" == 9.8.7 ]] && ok "snapshot version = 9.8.7" || bad "snapshot version '$v'"
v=$(zbx_version);  [[ "$v" == 9.8.7 ]] && ok "zabbix nftban.version = 9.8.7" || bad "zabbix version '$v'"

echo "[2] negative arm: no VERSION file -> unknown"
rm -f -- "$W/lib/VERSION"
v=$(snap_version); [[ "$v" == unknown ]] && ok "snapshot version = unknown" || bad "snapshot version '$v'"
v=$(zbx_version);  [[ "$v" == unknown ]] && ok "zabbix nftban.version = unknown" || bad "zabbix version '$v'"

echo "[3] static: the unpackaged paths are not read"
for f in cli/cmd_snapshot.sh cli/cmd_zabbix.sh; do
    grep -vE '^[[:space:]]*#' "$LIB_DIR/$f" > "$W/code.txt"
    if grep -qE '/usr/share/nftban/VERSION|/etc/nftban/VERSION' "$W/code.txt"; then
        bad "$f still reads an unpackaged VERSION path"
    else
        ok "$f reads no unpackaged VERSION path"
    fi
done

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
