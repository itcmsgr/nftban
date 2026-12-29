#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: nftban status names another active firewall
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_other_firewall_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_other_firewall_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="STATUS-OTHER-FIREWALL. When NFTBan is confirmed not active, nftban status and status --json name the other active firewall and do not say that it protects the host. ufw.service is active also when ufw is switched off, so ufw itself is asked, in the C locale. When NFTBan is active nothing is looked up. Real cmd_status.sh and nftban_firewall_conflicts.sh with stub commands; no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh"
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
mkdir -p "$W/etc/forward.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs"
printf '#!/bin/sh\nexit 1\n' > "$W/stubs/nft"
cat > "$W/stubs/systemctl" <<'EOF'
#!/bin/sh
case "$*" in *--quiet*) exec >/dev/null ;; esac
for a in "$@"; do case "$a" in firewalld*) [ -e "$HOME/firewalld" ] && { [ "$1" = is-active ] && echo active; exit 0; } ;; ufw*) echo active; exit 0 ;; esac; done
[ "$1" = is-active ] && echo inactive
exit 3
EOF
# A translated ufw, as on a host with another language: only the C locale prints "Status: active".
cat > "$W/stubs/ufw" <<'EOF'
#!/bin/sh
case "$(cat "$HOME/ufw")" in
  refused) echo "ERROR: You need to be root to run this script" >&2; exit 1 ;;
  on)  [ "$LC_ALL" = C ] && echo "Status: active" || echo "Κατάσταση: ενεργό" ;;
  off) [ "$LC_ALL" = C ] && echo "Status: inactive" || echo "Κατάσταση: ανενεργό" ;;
esac
EOF
printf '#!/bin/sh\n[ -e "$HOME/firewalld" ] && echo running && exit 0\necho not running; exit 252\n' > "$W/stubs/firewall-cmd"
chmod 755 "$W/stubs/"*; echo 'ENABLED=yes' > "$W/ufw.conf"
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 ST="$ST" NFTBAN_UFW_CONF="$W/ufw.conf" timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
text() { ST="$1"; box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
    _status_install_txn_summary() { echo COMMITTED; }; _check_config_divergence() { :; }; _nftban_csf_activity() { echo absent; }
    _status_section_system "$ST" "$ST" "CONSISTENT|package and installed files match|-"' > "$W/text"; }
row() { sed -n 's/^  Other firewall\.\.\.\.\.\. //p' "$W/text"; }
fw() { sed -n 's/^  Firewall\.\.\.\.\.\.\.\.\.\.\.\. //p' "$W/text"; }
json() { ST="$1"; box 'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; set +e +u; trap - ERR
    _unit_is_active() { return 1; }; nftban_nft_count_set() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }; _nftban_count_rules() { echo 1; }
    nftban_health_check_all() { return 0; }; _nftban_protection_state() { echo "$ST"; }
    output_json' | jq -c '.firewall | if has("other_active") then .other_active else "no key" end' 2>&1; }
OLD="DOWN — UNPROTECTED: this host is not protected (check: nftban health check)"
NEW="DOWN — UNPROTECTED: NFTBan does not protect this host (check: nftban health check)"

echo off > "$W/ufw"; text DOWN
is "A1 ufw.service active, ufw switched off: no row" "$(row)" ""
is "A2 the old sentence stays without another firewall" "$(fw)" "$OLD"
is "A3 json: looked up, none" "$(json DOWN)" "[]"
echo on > "$W/ufw"; text DOWN
is "B1 ufw on" "$(row)" "ufw is active. NFTBan did not check what it blocks."
is "B2 Firewall row" "$(fw)" "$NEW"
grep -qiE 'protected by|ufw protects' "$W/text" && bad "B3 claims protection by ufw" || ok "B3 no claim that ufw protects the host"
is "B4 json" "$(json DOWN)" '[{"name":"ufw","active":true}]'
touch "$W/firewalld"; text DOWN
is "C1 two firewalls" "$(row)" "firewalld, ufw is active. NFTBan did not check what it blocks."
rm -f "$W/firewalld"; echo refused > "$W/ufw"; text DOWN
is "D1 ufw does not answer, its switch is on" "$(row)" "ufw is switched on in its configuration; UNKNOWN whether it is active (not readable by this account)"
is "D2 json: active is null" "$(json DOWN)" '[{"name":"ufw","active":null}]'
echo 'ENABLED=no' > "$W/ufw.conf"; text DOWN; is "D3 its switch is off" "$(row)" ""
echo on > "$W/ufw"; text PROTECTED
is "E1 NFTBan active: no row" "$(row)" ""
is "E2 json: null, not looked up" "$(json PROTECTED)" "null"

# --- the conflict facts of lib/firewall_conflict_guide.sh (a stub with its contract), in every state
G='nftban_fw_conflicts() { printf "%s" "$FWL"; }; nftban_fw_conflict_names() { printf "%s" "$FWL" | cut -d"|" -f1 | paste -sd, -; }; nftban_fw_conflict_summary() { [[ -z "$FWL" ]] || echo "Also on this server: $(nftban_fw_conflict_names). Details: nftban health conflicts"; }'
two='ufw|running+boot|ufw
fail2ban|boot|fail2ban'
cf() { ST="$2"; box "FWL='$1'; $3; "'source "$NFTBAN_LIB_DIR/cli/cmd_status.sh"; source "$NFTBAN_LIB_DIR/core/nftban_output.sh"; set +e +u; trap - ERR
    _unit_is_active() { return 1; }; nftban_nft_count_set() { echo 0; }; nftban_stats_count_whitelist() { echo 0; }; _nftban_count_rules() { echo 1; }
    _status_install_txn_summary() { echo COMMITTED; }; _check_config_divergence() { :; }; _nftban_csf_activity() { echo absent; }
    nftban_health_check_all() { return 0; }; _nftban_protection_state() { echo "$ST"; }
    '"$4"; }
J='output_json'; B='output_brief'; S='_status_section_system "$ST" "$ST" "CONSISTENT|package and installed files match|-"'
for st in PROTECTED DOWN; do
    is "F1 json, $st: name, unit, running, starts_at_boot" "$(cf "$two" $st "$G" "$J" | jq -c .firewall.current_conflicts 2>&1)" '[{"name":"ufw","unit":"ufw","running":true,"starts_at_boot":true},{"name":"fail2ban","unit":"fail2ban","running":false,"starts_at_boot":true}]'
    is "F2 json, $st: none" "$(cf "" $st "$G" "$J" | jq -c .firewall.current_conflicts 2>&1)" "[]"
    is "F3 text, $st: the summary line" "$(cf "$two" $st "$G" "$S" | sed -n 's/^  Conflict\.\.\.\.\.\.\.\.\.\.\.\. //p')" "Also on this server: ufw,fail2ban. Details: nftban health conflicts"
    is "F4 text, $st: no row without a conflict" "$(cf "" $st "$G" "$S" | grep -c '^  Conflict\.')" 0
    o="$(cf "$two" $st "$G" "$B")"; is "F5 brief, $st: one line, the names at the end" "$(wc -l <<<"$o") ${o##* | }" "1 CONFLICT: ufw,fail2ban"
    hasnt="$(cf "" $st "$G" "$B")"; [[ -n "$hasnt" && "$hasnt" != *CONFLICT* ]] && ok "F6 brief, $st: nothing without a conflict" || bad "F6 '$hasnt'"
done
is "F7 json: not checked is null" "$(cf "" PROTECTED 'nftban_fw_conflicts() { return 1; }; nftban_fw_conflict_names() { return 1; }' "$J" | jq -c .firewall.current_conflicts 2>&1)" null
# As installed: the functions come only when the loader runs (found on a real package installation: an empty row).
lazy="nftban_fw_guide_load() { $G; }; $S"
is "F8 text: the summary line, functions loaded on demand" "$(cf "$two" DOWN : "$lazy" | sed -n 's/^  Conflict\.\.\.\.\.\.\.\.\.\.\.\. //p')" "Also on this server: ufw,fail2ban. Details: nftban health conflicts"

echo "=== status_other_firewall_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
