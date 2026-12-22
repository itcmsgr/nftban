#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (report): space-separated input under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="report_time_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), report. lib/nftban_report_data.sh runs inside `nftban report` and health (IFS=$'\n\t', no space). The REAL _nftban_time_posture reads the chrony offset from 'System time : <num> seconds <fast|slow> of NTP time'; under the CLI IFS the whole text went into <num>, which failed the numeric check, so the offset was never reported. T: with stub timedatectl/systemctl/chronyc (chronyd active, 0.000012345 s slow) the offset field is -0.000012345; F: 'fast' gives +; N: a non-numeric answer gives an empty offset. Stubs on PATH only; no clock or service change."
# meta:input="cli/lib/nftban/lib/nftban_report_data.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,timeout"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,timeout"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="report_time_ifs_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="report"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"
cat > "$W/bin/timedatectl" <<'S'
#!/bin/sh
echo yes
S
cat > "$W/bin/systemctl" <<'S'
#!/bin/sh
[ "$1" = is-active ] && [ "$3" = chronyd ] && exit 0
exit 3
S
cat > "$W/bin/chronyc" <<'S'
#!/bin/sh
echo "Reference ID    : C0000201 (192.0.2.1)"
echo "System time     : $CHRONY_SYS"
S
chmod +x "$W/bin/"*
posture() { # posture <System time value>
    env PATH="$W/bin:$PATH" CHRONY_SYS="$1" LIB="$LIBDIR/lib/nftban_report_data.sh" bash -c '
        IFS=$'"'"'\n\t'"'"'; source "$LIB" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
        IFS=$'"'"'\n\t'"'"'; _nftban_time_posture' 2>&1
}
echo "=== T/F/N. _nftban_time_posture chrony offset under IFS=\$'\\n\\t' ==="
r=$(posture "0.000012345 seconds slow of NTP time")
[[ "$r" == "yes|chrony|chronyd|yes|-0.000012345" ]] && ok "slow -> -0.000012345" || no "slow offset" "[$r]"
r=$(posture "0.25 seconds fast of NTP time")
[[ "$r" == "yes|chrony|chronyd|yes|+0.25" ]] && ok "fast -> +0.25" || no "fast offset" "[$r]"
r=$(posture "unavailable")
[[ "$r" == "yes|chrony|chronyd|yes|" ]] && ok "(negative) non-numeric -> empty offset" || no "non-numeric" "[$r]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
