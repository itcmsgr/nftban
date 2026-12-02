#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: PortScan status Auto-Ban reports what the running detector does
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_autoban_truth_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 (owner 2026-11-30 'fix autoban', CONFIG-DEAD-KEYS-001): nftban portscan status printed Auto-Ban and the json auto_ban from PORTSCAN_AUTO_BAN, which no detection path reads. The REAL nftban_portscan_status, classic mode: A classic.conf PORTSCAN_CLASSIC_ACTION=alert with main.conf PORTSCAN_AUTO_BAN=true -> text Auto-Ban OFF, json auto_ban false; B ACTION=block with PORTSCAN_AUTO_BAN=false -> ON / true (the dead key has no effect). W: the REAL _wizard_write_config writes no PORTSCAN_* key (none has a reader). Fresh bash per run; mode resolver stubbed. In-memory unit test; no traffic, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_portscan.sh,cli/lib/nftban/core/nftban_portscan_classic.sh,cli/lib/nftban/cli/cmd_wizard.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,awk,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,awk,grep"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_CONFIG_LOCAL,NFTBAN_PROFILE_CURRENT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_autoban_truth_v1239_test"
# meta:ta.owner="portscan"
# meta:ta.module="portscan-classic"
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
MAIN="$LIBDIR/core/nftban_portscan.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/log" "$W/etc/conf.d/portscan" "$W/bin" "$W/data" "$W/cache"
# PATH without systemctl / nft / suricata: nothing live.
for b in bash date awk sort tr grep wc cat mkdir dirname tail head sed cut stat jq; do
    p=$(command -v "$b") && ln -s "$p" "$W/bin/$b"
done

# status <text|json>: the REAL nftban_portscan_status in a fresh shell, classic mode
status() {
    env -i PATH="$W/bin" HOME="$W" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" bash -c '
        source "$1" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
        nftban_module_report_modes() { echo "NFTBAN_REPORT_EFFECTIVE_MODE=classic"; }
        _nftban_portscan_suricata_is_available() { return 1; }
        if [[ "$2" == json ]]; then nftban_portscan_status true 2>/dev/null; else nftban_portscan_status 2>&1; fi' _ "$MAIN" "$1"
}
# arm <CLASSIC_ACTION> <dead PORTSCAN_AUTO_BAN> <expected text ON|OFF> <expected json true|false>
arm() {
    printf 'PORTSCAN_ENABLED="true"\nPORTSCAN_MODE="classic"\nPORTSCAN_AUTO_BAN="%s"\n' "$2" > "$W/etc/conf.d/portscan/main.conf"
    printf 'PORTSCAN_CLASSIC_ACTION="%s"\n' "$1" > "$W/etc/conf.d/portscan/classic.conf"
    local t j
    t=$(status text); j=$(status json)
    if grep -qE "Auto-Ban: .* $3 .*PORTSCAN_CLASSIC_ACTION=$1," <<< "$t"; then
        ok "text: Auto-Ban $3 (ACTION=$1; PORTSCAN_AUTO_BAN=$2 ignored)"
    else
        no "text Auto-Ban for ACTION=$1" "$(grep 'Auto-Ban' <<< "$t")"
    fi
    if [[ "$j" =~ \"auto_ban\":\ ?(true|false|null) && "${BASH_REMATCH[1]}" == "$4" ]]; then
        ok "json: auto_ban $4 (ACTION=$1)"
    else
        no "json auto_ban for ACTION=$1" "[$j]"
    fi
}

echo "=== A. ACTION=alert, dead PORTSCAN_AUTO_BAN=true -> no ban ==="
arm alert true OFF false
echo "=== B. ACTION=block, dead PORTSCAN_AUTO_BAN=false -> ban ==="
arm block false ON true

echo "=== W. wizard writes no PORTSCAN_* key (none has a reader) ==="
fn=$(awk '/^_wizard_write_config\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' "$LIBDIR/cli/cmd_wizard.sh")
env -i PATH="$PATH" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_LOCAL="$W/nftban.conf.local" \
    NFTBAN_PROFILE_CURRENT="$W/profile.current" bash -c 'chown(){ :; }
    # Hermetic: the wizard first runs "mkdir -p /etc/nftban /var/lib/nftban" (cmd_wizard.sh). On a host
    # without NFTBan (the CI runner, non-root) that fails and the wizard returns before writing, so the
    # case measured host state, not the wizard. Only that exact system-dir call is skipped here.
    mkdir(){ [[ "$*" == "-p /etc/nftban /var/lib/nftban" ]] && return 0; command mkdir "$@"; }
    PROFILE_ENV=web PROFILE_SECURITY_LEVEL=strict PROFILE_TRAFFIC_LEVEL=low ENABLE_DDOS=1 ENABLE_PORTSCAN=1
    ENABLE_LOGIN_MONITOR=1 ENABLE_FEEDS=0 ENABLE_GEOBAN=0 ENABLE_IDS_INTEGRATION=0 ENABLE_GUI=0 ENABLE_METRICS=0
    SSH_PROTECT_LEVEL=2 SSH_PORTS=22 WEB_TCP_PORTS="80 443" MAIL_TCP_PORTS="" DB_TCP_PORTS=""
    DDOS_SYNFLOOD_RATE=50/s DDOS_SYNFLOOD_BURST=100 DDOS_CONN_LIMIT_PER_IP=100
    LOGIN_MAX_ATTEMPTS=5 LOGIN_BAN_DURATION_SECONDS=3600
    eval "$1"; _wizard_write_config' _ "$fn" >/dev/null 2>&1
if [[ ! -s "$W/nftban.conf.local" ]] || ! grep -q '^ENABLE_PORTSCAN=' "$W/nftban.conf.local"; then
    no "wizard did not write its config" "$(head -c 300 "$W/nftban.conf.local" 2>/dev/null)"
elif grep -q '^PORTSCAN_' "$W/nftban.conf.local"; then
    no "wizard still writes unread portscan keys" "$(grep '^PORTSCAN_' "$W/nftban.conf.local" | tr '\n' ' ')"
else
    ok "wizard: no PORTSCAN_* key written (ENABLE_PORTSCAN kept)"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
