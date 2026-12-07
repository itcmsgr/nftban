#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 truth smalls: module status, escalations, login stats, legacy login help
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="truth_smalls_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="v1.240 truth smalls. M BUG-EXPORTER-MODULE-STATUS-READS-NONEXISTENT-ETC-MODULES-ALWAYS-0: the REAL _nftban_exporter_module_status uses the shared module rule (module_authority.sh): portscan enabled in conf.d -> 1, ddos .local false over base true -> 0, geoban unset -> 0, suricata SURICATA_ENABLED=true -> 1, an unreadable portscan main.conf.local -> empty (no sample), watchdog -> empty. E BUG-EXPORTER-ESCALATIONS-TOTAL-COUNTS-REFUSED-PROMOTIONS: the REAL _build_legacy_dynamic gives escalations_total = bans_by_source.persistent (bans.log BANNED rows, success only), not the 5 lines of persistent-offenders.log. L BUG-LOGIN-STATS-SUCCESSFUL-READS-RETIRED-LOGIN-ALERT-LOG: the REAL nftban login stats prints 'Successful: Not recorded by NFTBan' although login_alert.log has a SUCCESS line; --json gives events.success null with success_reason. H: login help labels run, test, mode, alert-mode, digest 'legacy shell monitor — not started by any service'. Reserved documentation IPs; in-memory unit test; no traffic, no firewall change."
# meta:input="cli/lib/nftban/exporters/nftban_unified_exporter_collect.sh,cli/lib/nftban/exporters/nftban_exporter_json_compat.sh,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/cli/cmd_login.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,jq,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,jq,grep"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_RUN_DIR,NFTBAN_CACHE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="truth_smalls_v1240_test"
# meta:ta.owner="metrics"
# meta:ta.module="exporter"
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
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq missing (precondition, not a verdict)"; exit 2; }
W=$(mktemp -d); trap 'chmod -R u+rwX "$W" 2>/dev/null; rm -rf "${W:?}"' EXIT
mkdir -p "$W"/{bin,etc/conf.d/portscan,etc/conf.d/ddos,etc/conf.d/geoban,etc/conf.d/suricata,log,data/stats,run,cache}
printf '#!/bin/sh\nexit 1\n' > "$W/bin/nft"; chmod +x "$W/bin/nft"
E=(env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc"
   NFTBAN_LOG_DIR="$W/log" NFTBAN_DATA_DIR="$W/data" NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache")

echo "=== M. module status through the shared module rule ==="
printf 'PORTSCAN_ENABLED="true"\n' > "$W/etc/conf.d/portscan/main.conf"
printf 'DDOS_ENABLED="true"\n' > "$W/etc/conf.d/ddos/main.conf"
printf 'DDOS_ENABLED="false"\n' > "$W/etc/conf.d/ddos/main.conf.local"
printf '# nothing set\n' > "$W/etc/conf.d/geoban/main.conf"
printf 'SURICATA_ENABLED="true"\n' > "$W/etc/conf.d/suricata/main.conf"
ms() { "${E[@]}" bash -c 'source "$1/lib/module_authority.sh" >/dev/null 2>&1
    source "$1/exporters/nftban_unified_exporter_collect.sh" >/dev/null 2>&1; set +e
    for m in portscan ddos geoban suricata watchdog; do printf "%s=%s;" "$m" "$(_nftban_exporter_module_status "$m")"; done' _ "$LIBDIR"; }
r=$(ms)
[[ "$r" == "portscan=1;ddos=0;geoban=0;suricata=1;watchdog=;" ]] && ok "portscan 1, ddos 0 (.local false wins), geoban 0, suricata 1, watchdog no sample" || no "module status" "[$r]"
printf 'PORTSCAN_ENABLED="false"\n' > "$W/etc/conf.d/portscan/main.conf.local"; chmod 000 "$W/etc/conf.d/portscan/main.conf.local"
if [[ -r "$W/etc/conf.d/portscan/main.conf.local" ]]; then
    echo "  - unreadable-file arm skipped: running as root reads mode 000 (precondition, not a verdict)"
else
    r=$(ms)
    [[ "$r" == "portscan=;"* ]] && ok "unreadable portscan main.conf.local -> no sample (never 0)" || no "unreadable config" "[$r]"
fi
chmod 644 "$W/etc/conf.d/portscan/main.conf.local"

echo "=== E. escalations_total = successful escalations (bans.log persistent rows) ==="
printf '%s\n' "2026-12-06T10:00:00Z 192.0.2.50 loginmon 3 bans - escalated to permanent" \
    "2026-12-06T10:01:00Z 192.0.2.51 loginmon 3 bans - escalated to permanent" \
    "2026-12-06T10:02:00Z 192.0.2.52 loginmon 3 bans - escalated to permanent" \
    "2026-12-06T10:03:00Z 192.0.2.53 loginmon 3 bans - escalated to permanent" \
    "2026-12-06T10:04:00Z 192.0.2.54 loginmon 3 bans - escalated to permanent" > "$W/log/persistent-offenders.log"
STATS='{"bans_by_source":{"persistent":2},"blacklist":{"total":0}}'
dyn=$("${E[@]}" bash -c 'log_warn(){ :; }; log_error(){ :; }; log_debug(){ :; }
    source "$1/exporters/nftban_exporter_json_compat.sh" || exit 9; set +e
    _build_legacy_dynamic "$2" 1796570000' _ "$LIBDIR" "$STATS")
got=$(jq -c '[.ban_details.escalations_total, .ban_details.bans_by_source.persistent]' <<<"$dyn" 2>/dev/null)
[[ "$got" == "[2,2]" ]] && ok "escalations_total 2 = bans_by_source.persistent (not 5 log lines)" || no "escalations_total" "[$got]"
dyn=$("${E[@]}" bash -c 'log_warn(){ :; }; log_error(){ :; }; log_debug(){ :; }
    source "$1/exporters/nftban_exporter_json_compat.sh" || exit 9; set +e
    _build_legacy_dynamic "{\"blacklist\":{\"total\":0}}" 1796570000' _ "$LIBDIR")
got=$(jq -c '.ban_details.escalations_total' <<<"$dyn" 2>/dev/null)
[[ "$got" == "null" ]] && ok "persistent count unknown -> escalations_total null (never 0)" || no "escalations unknown" "[$got]"

echo "=== L. login stats: Successful is not recorded ==="
printf '%s\n' "[$(date '+%Y-%m-%d') 10:00:00] SUCCESS user=root ip=192.0.2.9" \
    "[$(date '+%Y-%m-%d') 10:01:00] FAILED user=root ip=192.0.2.10" > "$W/log/login_alert.log"
ls_run() { "${E[@]}" NFTBAN_LOGIN_ALERT_LOG="$W/log/login_alert.log" NFTBAN_DISTRO_CONFIG_LOADED=1 \
    NFTBAN_LOGIN_ALERT_LOADED=1 NFTBAN_LOGIN_LOADED=1 NFTBAN_TEST_MODE=1 bash -c '
    json_output() { printf "%s\n" "$2"; }; systemctl() { return 1; }
    source "$1/cli/cmd_login.sh" >/dev/null 2>&1
    NFTBAN_LOGIN_ALERT_LOG="$2"
    set +e
    _loginmon_ipc_call() { return 1; }
    if [[ "$3" == json ]]; then _nftban_login_cmd_stats_json true; else nftban_login_cmd_stats; fi' _ "$LIBDIR" "$W/log/login_alert.log" "$1" 2>&1; }
t=$(ls_run text)
if grep -qE '^  Successful: +Not recorded by NFTBan$' <<<"$t"; then ok "text: 'Successful: Not recorded by NFTBan'"; else no "text Successful row" "$(grep -m1 Successful <<<"$t")"; fi
j=$(ls_run json)
got=$(jq -c '(.data.events // .events) | [.success, (.success_reason | type)]' <<<"$j" 2>/dev/null)
[[ "$got" == '[null,"string"]' ]] && ok "json: events.success null + success_reason" || no "json success" "[$got] $(head -c 300 <<<"$j")"

echo "=== H. login help labels the legacy shell monitor commands ==="
h=$("${E[@]}" NFTBAN_DISTRO_CONFIG_LOADED=1 NFTBAN_LOGIN_ALERT_LOADED=1 NFTBAN_LOGIN_LOADED=1 NFTBAN_TEST_MODE=1 bash -c '
    source "$1/cli/cmd_login.sh" >/dev/null 2>&1; nftban_banner() { :; }; set +e; nftban_login_cmd_help 2>&1' _ "$LIBDIR")
for c in "test " "run " "alert-mode " "mode " "digest "; do
    blk=$(awk -v c="    $c" 'index($0, c) == 1 {f=1; print; next} f && /^                        / {print; next} {f=0}' <<<"$h")
    if grep -q "legacy shell monitor — not started by any service" <<<"$blk"; then ok "help: ${c% } labelled legacy"; else no "help: ${c% } not labelled" "$blk"; fi
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
