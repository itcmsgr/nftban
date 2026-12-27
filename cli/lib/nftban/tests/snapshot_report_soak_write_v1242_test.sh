#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 v1
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="snapshot_report_soak_write_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. v1.242. The snapshot, the copy of an unreadable report section and the soak result are complete new files in the entered folder. The REAL nftban snapshot create, the REAL capture function of the mail report and the REAL soak script (its folder pointed at the temp tree) run with stubs. Normal: the file is there, complete, readable. With a link in place of the folder or of its parent nothing arrives where the link points to; snapshot and soak say it and end with 1, the report goes on. No temporary name matches the names that the readers list. Hermetic: temp tree and stubs; no service, no firewall change. Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="snapshot_report_soak_write_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="logging"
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
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"

export NFTBAN_LIB_DIR="$L"
D="$W/t/nftban"; O="$W/out"
new(){ rm -rf "$W/t" "$O"; mkdir -p "$D" "$O/dir"; echo marker > "$O/marker"; : > "$W/journal"; }
outside(){ find "$O" | sort | tr '\n' ' '; }
clean="$O $O/dir $O/marker "
for c in nft systemctl; do printf '#!/bin/sh\nexit 1\n' > "$W/bin/$c"; chmod 755 "$W/bin/$c"; done
printf '#!/bin/sh\necho 20261227-101010\n' > "$W/date.fixed"; chmod 755 "$W/date.fixed"

echo "== 1. snapshot"
snap(){ NFTBAN_DATA_DIR="$D" NFTBAN_CONFIG_DIR="$W/none" timeout 60 bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_snapshot.sh" && nftban_cmd_snapshot create' 2>&1; }
new; o="$(snap)"; is "normal: ends well" "$?" 0; f="$(ls "$D"/snapshots/snapshot-*.json 2>/dev/null)"
is "normal: first and last line are there" "$(sed -n '1p;$p' "$f" | tr '\n' ' ')" "{ } "
is "normal: nothing else is in the folder" "$(ls -A "$D/snapshots" | wc -l)" 1
is "normal: others can read it in the closed folder" "$(stat -c %a "$f")" 644
new; ln -s "$O/dir" "$D/snapshots"; o="$(snap)"; is "link in place of the folder: ends with 1" "$?" 1
is "link in place of the folder: nothing arrives outside" "$(outside)" "$clean"; has "link in place of the folder: it is said" "$o" "Snapshot not written"
new; mkdir "$D/snapshots"; cp "$W/date.fixed" "$W/bin/date"; ln -s "$O/marker" "$D/snapshots/snapshot-20261227-101010.json"; o="$(snap)"; rm -f "$W/bin/date"
is "link in place of the file: its target is unchanged, mode too" "$(cat "$O/marker") $(stat -c %a "$O/marker")" "marker $(stat -c %a "$W/date.ref" 2>/dev/null || echo 644)"

echo "== 2. copy of an unreadable report section"
CF="$(fn "$L/core/nftban_report_email.sh" _nftban_report_capture_unparseable)"
capt(){ NFTBAN_DATA_DIR="$D" timeout 20 bash -c "set -Eeuo pipefail; IFS=$'\n\t'; $CF
_nftban_report_capture_unparseable load 'broken text'; echo goes on" 2>&1; }
new; o="$(capt)"; is "normal: the report goes on" "$o" "goes on"; f="$(ls "$D"/reports/parse-failures/*-load.raw 2>/dev/null)"
is "normal: head line and text" "$(sed 's/ run_pid.*//' "$f" | tr '\n' ' ')" "# section=load broken text "
for how in reports reports/parse-failures; do
    new; mkdir -p "$D/reports" "$O/dir/parse-failures"; rm -rf "${D:?}/$how"; ln -s "$O/dir" "$D/$how"; o="$(capt)"
    is "link at $how: the report goes on" "$o" "goes on"; is "link at $how: nothing arrives outside" "$(find "$O" -type f | tr '\n' ' ')" "$O/marker "
done

echo "== 3. soak result"
S="$W/soak.sh"; sed "s#^OUT_DIR=.*#OUT_DIR=\"$D/soak\"#; s#/usr/sbin/nftban#$W/none/nftban#g; s#sleep 10#:#" "$R/scripts/nftban-soak-check.sh" > "$S"
for c in nftban curl ss journalctl; do printf '#!/bin/sh\necho {}\n' > "$W/bin/$c"; chmod 755 "$W/bin/$c"; done
soak(){ timeout 60 bash "$S" 2>&1; }
new; o="$(soak)"; is "normal: ends well" "$?" 0; f="$(ls "$D"/soak/soak-*.json 2>/dev/null)"
is "normal: first and last line are there" "$(sed -n '1p;$p' "$f" | tr '\n' ' ')" "{ } "
is "normal: nothing else is in the folder" "$(ls -A "$D/soak" | wc -l)" 1
new; ln -s "$O/dir" "$D/soak"; o="$(soak)"; is "link in place of the folder: ends with 1" "$?" 1
is "link in place of the folder: nothing arrives outside" "$(outside)" "$clean"
is "link in place of the folder: no check was run" "$(grep -c 'PASS:' <<< "$o")" 0

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
