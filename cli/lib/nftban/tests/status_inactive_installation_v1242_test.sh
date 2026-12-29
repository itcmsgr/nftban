#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: an inactive installation is a normal state, not a failure
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_inactive_installation_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_inactive_installation_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="300"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="v1.242 (owner 2026-12-29). With NFTBAN_ENABLED=false, no rules and no daemon, nftban status prints the facts of an inactive installation: installed, firewall inactive, protection not active, modules inactive, activation blocked with the names of the other firewalls, or possible with 'nftban enable'. No module is FAILED, no line asks to start a unit by hand, and status --json says INACTIVE with the same keys. Controls: the same host with NFTBan switched on is FAILED, and a running daemon is not called switched off. nftban validate does not say that all checks passed. Real cmd_status.sh, nftban_output.sh, service_control.sh and nftban_ip_and_stats.sh with stub commands."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/core/nftban_ip_and_stats.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/forward.d" "$W/etc/conf.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs" "$W/run"
printf '#!/bin/sh\nexit 1\n' > "$W/stubs/nft"
# The kernel of the test: forwarding off. On a host with Docker it is on, and forwarding has its own verdict.
mkdir -p "$W/net/ipv4" "$W/net/ipv6/conf/all"; echo 0 > "$W/net/ipv4/ip_forward"; echo 0 > "$W/net/ipv6/conf/all/forwarding"
cat > "$W/stubs/systemctl" <<'EOF'
#!/bin/sh
case "$*" in *--quiet*|*" -q "*) exec >/dev/null ;; esac
case "$*" in *nftband*) [ -e "$HOME/daemon" ] && [ "$1" = is-active ] && { echo active; exit 0; } ;; esac
[ "$1" = is-active ] && echo inactive
exit 3
EOF
# The validator of a switched-off host (exit 2 = DOWN, one INFO finding).
cat > "$W/validate" <<'EOF'
#!/bin/sh
echo '{"status":"down","findings":[{"code":"VAL-INACTIVE-001","severity":"info","component":"service","message":"NFTBan is switched off (NFTBAN_ENABLED=false)"}]}'
exit 2
EOF
chmod 755 "$W/stubs/"* "$W/validate"; mkdir -p "$W/lib/bin"; cp -r "$LIB/cli" "$LIB/core" "$LIB/lib" "$W/lib/"; mv "$W/validate" "$W/lib/bin/nftban-validate"
G='nftban_fw_guide_load() { return 0; }; nftban_fw_conflicts() { [[ "$FWL" != unread ]] || return 1; printf "%s" "$FWL"; }; nftban_fw_conflict_names() { [[ "$FWL" != unread ]] || return 1; printf "%s" "$FWL" | cut -d"|" -f1; }; nftban_fw_conflict_summary() { [[ -z "$FWL" ]] || echo "Also on this server: fail2ban (running, starts at boot), ufw (running). Details: nftban health conflicts"; }'
box() { # FWL SWITCH(true|false) CODE
    printf 'NFTBAN_ENABLED="%s"\nNFTBAN_LOGIN_MONITOR_ENABLED="true"\n' "$2" > "$W/etc/conf.d/services.conf"
    env -i HOME="$W" FWL="$1" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_PROC_SYS_NET="$W/net" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 timeout 120 bash -c '
    source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; source "$NFTBAN_LIB_DIR/core/nftban_output.sh"; source "$NFTBAN_LIB_DIR/lib/service_control.sh"; set +e +u; trap - ERR
    '"$G"'
    nftban_nft_count_set() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }; _nftban_count_rules() { echo 0; }
    _check_config_divergence() { :; }; _nftban_csf_activity() { echo absent; }; _nftban_protection_state() { echo DOWN; }
    nftban_status_enforcement() { echo UNPROTECTED; }
    '"$3" 2>/dev/null </dev/null || true
}
two='fail2ban|running+boot|fail2ban
ufw|running|ufw'
row() { sed -n "/^  $1\.* /{s/^  $1\.* \(.*\)/\1/p;q;}" "$W/text"; }
text() { box "$1" "$2" output_terminal > "$W/text"; }

echo "=== A. another firewall is active ==="
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=ABORT\nCONFLICTS=fail2ban\nINSTALL_TIMESTAMP=2026-12-29T10:00:00Z\n' > "$W/state/install_state"
text "$two" false
is "A1 Installation" "$(row Installation)" INSTALLED
is "A2 Firewall" "$(row Firewall)" "INACTIVE — no NFTBan rules are loaded"
is "A3 Protection" "$(row Protection)" "NOT ACTIVE — NFTBan does not protect this server"
is "A4 Modules" "$(row Modules)" INACTIVE
is "A5 Activation" "$(row Activation)" BLOCKED
is "A6 Reason, with the names" "$(row Reason)" "Existing firewall conflict: fail2ban (running, starts at boot), ufw (running)"
is "A7 the action" "$(row 'Administrator action')" "REQUIRED — solve the conflict (nftban health conflicts), then as root: nftban enable"
grep -q 'System Status — NOT ACTIVE' "$W/text" && ok "A8 the headline" || bad "A8 $(grep -m1 'System Status' "$W/text")"
quiet() { if grep -nE 'FAILED|DEGRADED|systemctl (start|enable|restart)|CRITICAL' "$W/text"; then bad "$1"; else ok "$1"; fi; }
quiet "A9 no FAILED, no advice that starts a unit by hand"
is "A10 the login monitor is configured and not running" "$(row 'Login Monitor')" "INACTIVE — not running: NFTBan is switched off"

echo "=== B. no conflict ==="
text "" false
is "B1 Activation" "$(row Activation)" POSSIBLE
is "B2 Reason after an installation beside another firewall" "$(row Reason)" "NFTBan was installed inactive because of another firewall; there is no conflict now"
is "B3 the action" "$(row 'Administrator action')" "To activate, as root: nftban enable"
quiet "B4 no FAILED, no advice that starts a unit by hand"
sed -i 's/AUTHORITY=ABORT/AUTHORITY=UPDATE/' "$W/state/install_state"; text "" false
is "B5 switched off by choice" "$(row Reason)" "NFTBan is switched off by choice (NFTBAN_ENABLED=false)"
cp "$W/state/install_state" "$W/rec"
sed -i 's/=COMMITTED/=RESTORE_EXECUTED/' "$W/state/install_state"; text "" false
is "B7 the record of a restore: not called possible" "$(row Activation)|$(row Reason)" "BLOCKED|The recorded installation state is RESTORE_EXECUTED"
sed -i 's/=RESTORE_EXECUTED/=FAILED_REBUILD/' "$W/state/install_state"; text "" false
is "B8 an interrupted installation: the repair, then enable" "$(row 'Administrator action')" "REQUIRED — as root: /usr/lib/nftban/bin/nftban-installer --repair, then nftban enable"
cp "$W/rec" "$W/state/install_state"
text unread false
is "B6 the check could not run: not called possible" "$(row Activation)" "UNKNOWN — other firewalls could not be checked"

echo "=== C. status --json: the same keys, INACTIVE ==="
printf 'nftban_health_check_all() { NFTBAN_HEALTH_SWITCHED_OFF=$OFF; NFTBAN_HEALTH_ERROR_COUNT=$ERR; return $((ERR * 2)); }\n_NFTBAN_HOUSEKEEPING_CHECKS=()\n' > "$W/lib/core/nftban_health.sh"
j() { box "$1" "$2" 'NFTBAN_LIB_DIR="$HOME/lib"; OFF='"$3 ERR=$4"'; output_json' > "$W/json"; }
j "$two" false 1 0; jq -r 'paths | map(tostring) | join(".")' "$W/json" | grep -vE '\.[0-9]+(\.|$)' | sort -u > "$W/k.off"
is "C1 status, health, verdict" "$(jq -r '[.status, .health.status, ([.. | objects | .verdict? | strings] | unique | map(select(. != "DISABLED" and . != "NOT APPLICABLE" and . != "off")) | join(","))] | join("|")' "$W/json")" "DOWN|inactive|INACTIVE"
j "$two" true 0 1; jq -r 'paths | map(tostring) | join(".")' "$W/json" | grep -vE '\.[0-9]+(\.|$)' | sort -u > "$W/k.on"
if [[ -s "$W/k.off" ]] && cmp -s "$W/k.off" "$W/k.on"; then ok "C2 the same keys as with NFTBan switched on ($(wc -l < "$W/k.off"))"; else bad "C2 keys differ: $(diff "$W/k.off" "$W/k.on")"; fi

is "C3 switched on: errors stay errors" "$(jq -r .health.status "$W/json")" errors
j "$two" false 1 1; is "C4 off, with a real error" "$(jq -r .health.status "$W/json")" errors

echo "=== D. controls: a real failure stays a failure ==="
text "$two" true
fil() { box "" "$1" '_status_verdict_switched_off <<<"loginmon|FAILED|the module did not start|look"' | cut -d'|' -f2; }
is "D1 a FAILED module: on stays FAILED, off is INACTIVE" "$(fil true) $(fil false)" "FAILED INACTIVE"
[[ -z "$(row Activation)" && "$(row Firewall)" == DOWN* ]] && ok "D2 switched on and down: Firewall DOWN" || bad "D2 '$(row Firewall)' '$(row Activation)'"
is "D3 off, but nftband runs: not called switched off" "$(touch "$W/daemon"; box "" false 'nftban_is_switched_off; echo $?'; rm -f "$W/daemon")" 1
is "D4 off and nftband stopped" "$(box "" false 'nftban_is_switched_off; echo $?')" 0

echo "=== E. nftban validate ==="
v() { box "" false 'source "$NFTBAN_LIB_DIR/core/nftban_ip_and_stats.sh"; set +e +u; trap - ERR; NFTBAN_LIB_DIR="$HOME/lib"; validate_structure '"$1"'; echo "rc=$?"'; }
v false > "$W/v"
if grep -q '^Status: NOT ACTIVE' "$W/v" && grep -q 'rc=2' "$W/v" && ! grep -q 'checks passed' "$W/v"; then ok "E1 text: NOT ACTIVE, exit 2"; else bad "E1 $(tr '\n' '~' < "$W/v")"; fi
is "E2 json: not OK" "$(v true | grep -v '^rc=' | jq -r '[.status, (.errors | length), (.warnings | length)] | join(",")' 2>&1)" "WARNING,0,1"

echo "=== status_inactive_installation_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
