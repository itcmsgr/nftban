#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (login): space-separated input under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), login. `nftban login` runs under the CLI IFS=$'\n\t' (no space). nftban_login_get_detected_services joins the detected services with spaces; its three `for service in $(...)` consumers (status, services, test) saw ONE service named 'ssh dovecot'. cmd_login.sh's run banner looped over a space-separated literal once. nftban_login_is_whitelisted compared the IP with the WHOLE space-separated NFTBAN_LOGIN_WHITELIST, so only a one-entry list matched. D: the REAL `nftban_login_main services` (library sourced, init stubbed to fill the detection map) lists ssh and dovecot on separate lines; B: the REAL banner block from cmd_login.sh iterates 12 services; W: the REAL nftban_login_is_whitelisted matches the second entry of a two-entry list (documentation IPs) and (negative) not an unlisted IP. Hermetic: temp config/data dirs, no daemon, no root, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_login.sh,cli/lib/nftban/cli/cmd_login.sh,cli/lib/nftban/core/nftban_login_alert.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,mktemp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_CACHE_DIR,NFTBAN_LOG_DIR,NFTBAN_LOGIN_WHITELIST"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="login_ifs_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="login"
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
mkdir -p "$W/etc"
export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_LOG_DIR="$W/log"

echo "=== D. nftban_login_main services ==="
out=$(LIB="$LIBDIR/core/nftban_login.sh" bash -c '
    IFS=$'"'"'\n\t'"'"'
    _source_local() { :; }
    source "$LIB" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
    IFS=$'"'"'\n\t'"'"'
    nftban_login_init() { _LOGIN_DETECTED_SERVICES=([ssh]=1 [dovecot]=1); }
    nftban_login_log() { :; }
    nftban_login_main services' 2>&1)
if grep -qx "  - ssh" <<<"$out" && grep -qx "  - dovecot" <<<"$out" && [[ $(grep -c "^  - " <<<"$out") -eq 2 ]]; then
    ok "two services, one per line"; else no "detected services list" "[$(tr '\n' '|' <<<"$out")]"; fi
n=$(grep -cF 'for service in $(nftban_login_get_detected_services)' "$LIBDIR/core/nftban_login.sh")
[[ "$n" -eq 0 ]] && ok "no consumer loops over the space-joined list unsplit" || no "unsplit consumer loops left: $n"

echo "=== B. cmd_login.sh run banner list ==="
blk=$(sed -n '/^[[:space:]]*local all_services="/,/^[[:space:]]*for svc in /p' "$LIBDIR/cli/cmd_login.sh")
if [[ $(grep -c 'all_services="' <<<"$blk") -ne 1 ]]; then no "banner block not found once"; else
    out=$(bash -c 'IFS=$'"'"'\n\t'"'"'; eval "f() { $1
        n=\$((n+1)); done; echo \$n; }"; n=0; f' _ "$blk" 2>&1)
    [[ "$out" == "12" ]] && ok "12 services iterated" || no "banner iteration" "[$out]"
fi

echo "=== W. nftban_login_is_whitelisted ==="
wl() { # wl <ip> : rc of the real function under the CLI IFS
    NFTBAN_LOGIN_WHITELIST="192.0.2.5 198.51.100.7" LIB="$LIBDIR/core/nftban_login_alert.sh" bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$LIB" >/dev/null 2>&1 || exit 9
        IFS=$'"'"'\n\t'"'"'
        unset -f nftban_is_whitelisted 2>/dev/null
        nftban_login_is_whitelisted "$1"' _ "$1" >/dev/null 2>&1
}
wl 198.51.100.7; r=$?; [[ $r -eq 0 ]] && ok "second entry of a two-entry list matches" || no "whitelist match" "rc=$r"
wl 203.0.113.9; r=$?; [[ $r -eq 1 ]] && ok "(negative) unlisted IP not whitelisted" || no "unlisted IP" "rc=$r"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
