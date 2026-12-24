#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.153 PR-B: banner discipline + --no-banner/--plain/--quiet
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="banner_nobanner_v153_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-06-06"
# meta:description="Locks v1.153 PR-B banner discipline: (1) NOBANNER-CONSIST — the dispatcher (cli/sbin/nftban) maps --plain and --quiet to the universal banner-suppression env (NFTBAN_NO_BANNER/NFTBAN_QUIET) the same way --no-banner does, and leaves them in argv so per-subcommand semantics still see them; (2) one banner path — nftban_banner_unified obeys _v141_banner_suppressed and prints the full banner for every subcommand (v1.242; up to v1.241.1 this test demanded a one-line header for all but version/status/hello). Hermetic: sources nftban_output.sh and greps the dispatcher. No host/nft/IPC."
# meta:input="cli/lib/nftban/core/nftban_output.sh + cli/sbin/nftban"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep,mktemp"
# meta:inventory.files="cli/lib/nftban/core/nftban_output.sh,cli/sbin/nftban"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_NO_BANNER,NFTBAN_QUIET,NFTBAN_BANNER_MODE,NFTBAN_SUBCOMMAND"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="banner_nobanner_v153_test"
# meta:ta.owner="cli"
# meta:ta.module="banner"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
SBIN="$REPO/cli/sbin/nftban"
OUTPUT="$REPO/cli/lib/nftban/core/nftban_output.sh"
export NFTBAN_LIB_DIR="$REPO/cli/lib/nftban"
export NFTBAN_NONINTERACTIVE=1

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

# route <env assignments> <subcommand>: BANNER or NONE from the real nftban_banner_unified.
route() {
    bash -c "
        set +e
        $1
        export NFTBAN_LIB_DIR='$NFTBAN_LIB_DIR' NFTBAN_TTY=true NFTBAN_COLOR=false NFTBAN_SUBCOMMAND='${2:-}'
        source '$OUTPUT' 2>/dev/null || true
        o=\$(nftban_banner_unified 2>&1)
        [[ \"\$o\" == *'| Open-source Linux Firewall'* ]] && echo BANNER || echo NONE
    "
}

echo "=== NOBANNER-CONSIST: dispatcher maps --plain/--quiet to suppression env ==="
grep -qE '\-\-plain\|--quiet\)' "$SBIN" \
    && ok "dispatcher argv scan handles --plain|--quiet" || no "--plain/--quiet not handled in dispatcher"
grep -q 'export NFTBAN_SUBCOMMAND=' "$SBIN" \
    && ok "dispatcher exports NFTBAN_SUBCOMMAND (Cmd: truth source)" || no "NFTBAN_SUBCOMMAND not exported"
# --plain/--quiet must NOT be consumed (left in argv like --json)
awk '/--plain\|--quiet\)/,/;;/' "$SBIN" | grep -q '_filtered+=' \
    && ok "--plain/--quiet left in argv (subcommand still sees them)" \
    || no "--plain/--quiet consumed (would break status --quiet)"

echo "=== one banner path: suppression env wins (any subcommand) ==="
for env in 'export NFTBAN_NO_BANNER=1' 'export NFTBAN_QUIET=1' 'export NFTBAN_BANNER_MODE=none'; do
    out="$(route "$env" status)"
    [[ "$out" == NONE ]] \
        && ok "suppressed ($env) → no banner path fired" \
        || no "suppression failed for $env" "$out"
done

# v1.242 (owner): the full banner for every command that prints text for a person. This replaces the
# v1.153 rule (full box only for version/status/hello), which this test demanded up to v1.241.1.
echo "=== every subcommand gets the full banner ==="
for m in version status list firewall feeds ban portscan; do
    out="$(route 'unset NFTBAN_NO_BANNER NFTBAN_QUIET NFTBAN_BANNER_MODE NFTBAN_BANNER_DONE' "$m")"
    [[ "$out" == BANNER ]] && ok "subcommand '$m' prints the full banner" || no "subcommand '$m': no full banner" "$out"
done

echo ""
echo "================================================================"
echo "banner_nobanner_v153: PASS=$PASS FAIL=$FAIL"
echo "================================================================"
[[ $FAIL -eq 0 ]]
