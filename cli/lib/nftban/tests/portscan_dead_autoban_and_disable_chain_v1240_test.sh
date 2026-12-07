#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: PortScan help/config no longer present PORTSCAN_AUTO_BAN; disable removes the chain
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="portscan_dead_autoban_and_disable_chain_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 BUG-PORTSCAN-AUTO-BAN-KEY-UNREAD-HELP-SAYS-MONITORING-MODE: H the REAL portscan help no longer offers PORTSCAN_AUTO_BAN as a switch (no 'PORTSCAN_AUTO_BAN=\"false\" # Monitoring mode') and documents PORTSCAN_CLASSIC_ACTION=alert as monitoring mode; C the REAL _nftban_portscan_config --json takes auto_ban from the detector (ACTION=alert + dead PORTSCAN_AUTO_BAN=true -> false) and lists PORTSCAN_AUTO_BAN under not_applied. BUG-PORTSCAN-DISABLE-LEAVES-DETECTION-CHAIN-AND-JUMP: the REAL nftban_portscan_classic_remove_rules against a modelled kernel (observe/delete/apply hooks stubbed over an in-memory chain+jump state): D1 chain with rules + input jump in ip and ip6 -> rc 0 and chain+jump ABSENT in both families; D2 delete has no effect (residue) -> rc 1 with 'not removed'; D3 already absent -> rc 0 and no write. In-memory unit test; no traffic, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_portscan.sh,cli/lib/nftban/core/nftban_portscan.sh,cli/lib/nftban/core/nftban_portscan_classic.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,jq"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep,jq"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="portscan_dead_autoban_and_disable_chain_v1240_test"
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
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/log" "$W/etc/conf.d/portscan" "$W/bin" "$W/data" "$W/cache"
# PATH without systemctl / nft / suricata: nothing live.
for b in bash date awk sort tr grep wc cat mkdir dirname tail head sed cut stat jq mktemp rm; do
    p=$(command -v "$b") && ln -s "$p" "$W/bin/$b"
done
E=(env -i PATH="$W/bin" HOME="$W" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc"
   NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache")

echo "=== H. help text ==="
help=$("${E[@]}" bash -c 'source "$1/cli/cmd_portscan.sh" >/dev/null 2>&1; nftban_banner(){ :; }; _nftban_portscan_help 2>&1' _ "$LIBDIR")
if grep -qE 'PORTSCAN_AUTO_BAN="(true|false)"' <<<"$help"; then
    no "help still offers PORTSCAN_AUTO_BAN as a setting" "$(grep -m2 PORTSCAN_AUTO_BAN <<<"$help")"
else
    ok "help offers no PORTSCAN_AUTO_BAN setting"
fi
if grep -qE 'PORTSCAN_CLASSIC_ACTION="alert".*[Mm]onitoring' <<<"$help"; then
    ok "help documents PORTSCAN_CLASSIC_ACTION=alert as monitoring mode"
else
    no "help does not document PORTSCAN_CLASSIC_ACTION=alert as monitoring mode"
fi

echo "=== C. config --json auto_ban from the detector ==="
printf 'PORTSCAN_ENABLED="true"\nPORTSCAN_MODE="classic"\nPORTSCAN_AUTO_BAN="true"\n' > "$W/etc/conf.d/portscan/main.conf"
printf 'PORTSCAN_CLASSIC_ACTION="alert"\nPORTSCAN_CLASSIC_MIN_PORTS="7"\nPORTSCAN_CLASSIC_TIME_WINDOW="90"\n' > "$W/etc/conf.d/portscan/classic.conf"
cj=$("${E[@]}" bash -c '
    source "$1/core/nftban_portscan.sh" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
    source "$1/cli/cmd_portscan.sh" >/dev/null 2>&1
    nftban_module_report_modes() { echo "NFTBAN_REPORT_EFFECTIVE_MODE=classic"; }
    json_output() { printf "{\"success\":%s,\"data\":%s}\n" "$1" "$2"; }
    _nftban_portscan_config true 2>/dev/null' _ "$LIBDIR")
if [[ "$(jq -r '.data.settings.auto_ban' <<<"$cj" 2>/dev/null)" == "false" ]]; then
    ok "config json auto_ban=false (ACTION=alert; dead PORTSCAN_AUTO_BAN=true ignored)"
else
    no "config json auto_ban" "[$cj]"
fi
if [[ "$(jq -r '.data.settings.threshold, .data.settings.time_window' <<<"$cj" 2>/dev/null | tr '\n' ' ')" == "7 90 " ]]; then
    ok "config json threshold/time_window from classic.conf (7/90)"
else
    no "config json threshold/time_window" "[$cj]"
fi
if jq -e '.data.not_applied | index("PORTSCAN_AUTO_BAN")' >/dev/null 2>&1 <<<"$cj"; then
    ok "config json lists PORTSCAN_AUTO_BAN as not applied"
else
    no "config json not_applied missing PORTSCAN_AUTO_BAN" "[$cj]"
fi

echo "=== D. disable removes chain and input jump ==="
# disable_arm <initial: rules|absent> <delete works: yes|no> -> prints "rc=<n> state=<..> writes=<n>"
disable_arm() {
    "${E[@]}" ARM_INIT="$1" ARM_DEL="$2" bash -c '
        source "$1/core/nftban_portscan_classic.sh" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
        set +e
        declare -A CH=() RU=() JU=()
        for f in ip ip6; do
            if [[ $ARM_INIT == rules ]]; then CH[$f]=1; RU[$f]=2; JU[$f]=1; else CH[$f]=0; RU[$f]=0; JU[$f]=0; fi
        done
        WR=0
        nft_fragment_observe_chain() {
            if (( CH[$1] )); then NFT_FRAGMENT_OBS_STATE=PRESENT; NFT_FRAGMENT_OBS_RULES=${RU[$1]}
            else NFT_FRAGMENT_OBS_STATE=ABSENT; NFT_FRAGMENT_OBS_RULES=0; fi
            NFT_FRAGMENT_OBS_REASON=model; return 0; }
        nft_fragment_observe_jumps() { NFT_FRAGMENT_OBS_JUMPS=${JU[$1]}; NFT_FRAGMENT_OBS_REASON=measured; return 0; }
        nft_fragment_render_portscan_classic_cleanup() { echo "$NFTBAN_CACHE_DIR/cleanup.nft"; }
        nft_fragment_apply() { WR=$((WR+1)); RU[ip]=0; RU[ip6]=0; return 0; }
        nft_fragment_delete_object() { WR=$((WR+1)); [[ $ARM_DEL == yes ]] || return 0
            JU[ip]=0; JU[ip6]=0; CH[$1]=0; return 0; }
        nftban_portscan_classic_remove_rules 2>&1; rc=$?
        echo "rc=$rc state=ip:${CH[ip]}/${JU[ip]},ip6:${CH[ip6]}/${JU[ip6]} writes=$WR"' _ "$LIBDIR"
}
out=$(disable_arm rules yes)
if [[ "$out" == *"rc=0 state=ip:0/0,ip6:0/0"* ]]; then
    ok "D1 chain with rules + jump -> rc 0, chain and jump absent in ip and ip6"
else
    no "D1 chain/jump left after disable" "$(tail -n 2 <<<"$out" | tr '\n' ' ')"
fi
out=$(disable_arm rules no)
if [[ "$out" == *"rc=1 "* && "$out" == *"not removed"* ]]; then
    ok "D2 residue after delete -> rc 1 with the reason"
else
    no "D2 residue reported as success" "$(tail -n 2 <<<"$out" | tr '\n' ' ')"
fi
out=$(disable_arm absent yes)
if [[ "$out" == *"rc=0 state=ip:0/0,ip6:0/0 writes=0"* ]]; then
    ok "D3 already absent -> rc 0, no write"
else
    no "D3 absent chain" "$(tail -n 2 <<<"$out" | tr '\n' ' ')"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
