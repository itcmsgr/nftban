#!/usr/bin/env bash
# =============================================================================
# NFTBan - units_run_dir_closed_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="units_run_dir_closed_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="SEC-UNITS-PROTECTSYSTEM-STRICT-LEAVES-RUN-WRITABLE-FIX-ONLY-IN-ONE-UNIT. Every shipped service has ProtectSystem=strict and ReadOnlyPaths=/run, opens only named directories below /run (never /run itself), and says in a comment why each of them is open. A service whose scripts use the scratch helper opens the scratch directory of its account. A service without this names the reason; the list of these is fixed here."
# meta:inventory.files="install/systemd/*.service"
# meta:inventory.binaries="bash,grep,sed,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="none"
# meta:inventory.privileges="none"
#
# meta:ta.id="units_run_dir_closed_v1242_test"
# meta:ta.owner="packaging"
# meta:ta.module="systemd-units"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
UD="$ROOT/install/systemd"
# Boot units whose bind mount must reach the host, or that run before the network (reason in each unit).
OPEN="nftban-boot-bypass nftban-boot-bypass-guard nftban-boot-normal nftban-boot-content nftban-commit-confirm-boot"
echo "=== /run is closed in every service ==="
# paths of one directive, without the - and + prefixes
paths() { sed -n "s/^$1=//p" "$2" | tr ' ' '\n' | sed 's/^[-+]*//' | grep . ; }
n=0
for f in "$UD"/*.service; do
    u="$(basename "$f" .service)"; n=$((n+1))
    if [[ " $OPEN " == *" $u "* ]]; then
        if grep -q '^ProtectSystem=' "$f"; then bad "$u: now has ProtectSystem=, take it off the list in this test"
        elif grep -q '^# v1.242: no ProtectSystem=' "$f"; then ok "$u: open, the unit says why"
        else bad "$u: no ProtectSystem= and no reason"; fi
        continue
    fi
    why=""
    grep -qx 'ProtectSystem=strict' "$f" || why+=" no ProtectSystem=strict;"
    grep -qx /run <<< "$(paths ReadOnlyPaths "$f")" || why+=" no ReadOnlyPaths=/run;"
    while read -r p; do
        case "$p" in
            /run|/run/|/run/systemd*|/var/run*) why+=" opens $p;" ;;
            /run/*) grep -qE "^#.*$p( |:|,|\)|\.|$)" "$f" || why+=" no reason for $p;" ;;
        esac
    done < <(paths ReadWritePaths "$f")
    # the scratch helper: /run/nftban-writers for root, /run/nftban for the service account
    if grep -q 'nftban_mktemp' "$f"; then
        need=/run/nftban-writers; grep -qx 'User=nftban' "$f" && need=/run/nftban
        grep -qx "$need" <<< "$(paths ReadWritePaths "$f")" || why+=" scratch directory $need is closed;"
    fi
    [[ -z "$why" ]] && ok "$u" || bad "$u:$why"
done
# The health fix repairs a missing directory below /run: created before the command, outside the sandbox.
hf="$UD/nftban-health-fix.service"
pre="$(grep -nE '^ExecStartPre=(-\+|\+-?)/usr/bin/systemd-tmpfiles --create /usr/lib/tmpfiles\.d/nftban\.conf$' "$hf" | cut -d: -f1)"
run="$(grep -n '^ExecStart=' "$hf" | cut -d: -f1)"
[[ -n "$pre" && "$pre" -lt "$run" ]] && ok "health fix: missing runtime directories are created first" \
    || bad "health fix: a missing directory below /run cannot be created"
[[ $n -ge 25 ]] && ok "$n services read" || bad "only $n services read"
echo "----------------------------------------"
[[ $FAILS -eq 0 ]] && { echo "RESULT: PASS"; exit 0; }
echo "RESULT: FAIL ($FAILS)"; exit 1
