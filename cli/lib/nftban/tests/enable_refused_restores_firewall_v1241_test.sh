#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 a refused 'nftban enable' starts the previous firewall again
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="enable_refused_restores_firewall_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241 row 1208: nftban enable disabled ufw, then refused because of the remaining iptables rules, and left the host without a firewall while it said that nothing was changed. Runs the real nftban_enable_all of service_control.sh from a private copy with the root gate opened; ufw, systemctl, nft and the installer are stubs with state in a temp dir. F: conflict, unknown and no verdict start ufw, firewalld or iptables again and do not say that nothing was changed; a firewall that does not start is named, never called restored; without another firewall the text stays; a declined question changes nothing; an install that was refused authority stops enable before anything changes. A: the advice for an unconfirmed activation prints one start command for each disabled firewall. No unit, firewall or network is touched."
# meta:input="cli/lib/nftban/lib/service_control.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,jq,mktemp,cp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,jq,mktemp,cp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="enable_refused_restores_firewall_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="service-control"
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
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; OUT=""; RC=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1 rc=$RC — $(tr '\n' '|' <<<"$OUT" | tail -c 600)"; }
command -v jq >/dev/null || { echo "NOT_EXECUTED: jq missing" >&2; exit 2; }
T=$(mktemp -d) || exit 2; trap 'rm -rf -- "$T"' EXIT
cp -r "$SRC" "$T/lib"; mkdir -p "$T/bin" "$T/etc" "$T/data" "$T/st"
sed -i -E 's/\[\[ \$EUID -ne 0 \]\]/[[ 1 -eq 0 ]]/' "$T/lib/lib/service_control.sh"
# st/<name> exists = that firewall is active; st/broken = nothing starts again
cat > "$T/bin/ufw" <<'EOF'
#!/bin/bash
case "$*" in
    status*) [[ -e "$T/st/ufw" ]] && echo "Status: active" || echo "Status: inactive" ;;
    disable) rm -f "$T/st/ufw" ;;
    "--force enable") [[ -e "$T/st/broken" ]] || touch "$T/st/ufw" ;;
esac
EOF
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
v="$1"; u="${*: -1}"; u="${u%.service}"
case "$v" in
    is-active) if [[ -e "$T/st/$u" ]]; then echo active; else echo inactive; exit 3; fi ;;
    is-enabled) echo disabled; exit 1 ;;
    stop) rm -f "$T/st/$u" ;;
    start) [[ -e "$T/st/broken" ]] || touch "$T/st/$u" ;;
esac
exit 0
EOF
# v1.242: "restored" needs the rules of that firewall in the kernel, so the stubs show them while it is active.
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
[[ "$*" == "list tables" && -e "$T/st/firewalld" ]] && echo "table inet firewalld"
exit 0
EOF
cat > "$T/bin/iptables" <<'EOF'
#!/bin/bash
[[ -e "$T/st/ufw" ]] && echo "-A INPUT -j ufw-before-input"
[[ -e "$T/st/iptables" || -e "$T/st/ip6tables" ]] && echo "-A INPUT -j ACCEPT"
exit 0
EOF
cp "$T/bin/iptables" "$T/bin/ip6tables"
printf '#!/bin/bash\nexit 0\n' | tee "$T/bin/firewall-cmd" "$T/bin/iptables-save" "$T/bin/ip6tables-save" "$T/bin/nftban" >/dev/null
printf '#!/bin/bash\n[[ -n "$VERDICT" ]] || exit 1\nprintf "{\\"verdict\\":\\"%%s\\",\\"conflict_tables\\":[\\"ip filter\\"]}" "$VERDICT"\n' > "$T/bin/installer"
chmod 755 "$T"/bin/*
run() { # run <verdict> <answer> <active firewall>...
    # v1.242: a "y" from a pipe is no approval any more; the explicit option is the way without a terminal.
    local v="$1" a="$2" f take=""; shift 2
    [[ "$a" != y ]] || take=1
    rm -f "$T/st/ufw" "$T/st/firewalld" "$T/st/iptables" "$T/st/ip6tables"
    for f in "$@"; do touch "$T/st/$f"; done
    OUT="$(env -i PATH="$T/bin:/usr/bin:/bin" T="$T" HOME="$T" VERDICT="$v" NFTBAN_TAKEOVER="$take" NFTBAN_INSTALLER_BIN="$T/bin/installer" NFTBAN_LIB_DIR="$T/lib" \
        NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/data" timeout 60 bash -c '
            source "$NFTBAN_LIB_DIR/lib/service_control.sh" || exit 99
            nftban_refuse_under_bypass() { return 0; }
            nftban_master_switch_on() { return 1; }
            nftban_master_switch_state() { echo off; }
            cc_record_applied_baseline() { return 0; }
            nftban_enable_all' <<<"$a" 2>&1)"
    RC=$?
}
says() { [[ "$OUT" == *"$1"* ]]; }

echo "=== F. enable refuses after another firewall was disabled ==="
for v in conflict unknown ""; do
    run "$v" y ufw
    if [[ $RC -eq 1 && -e "$T/st/ufw" ]] && says "Previous firewall restored: ufw" && ! says "Nothing was changed"; then ok "F1 ufw, verdict '${v:-none}': ufw is active again"; else no "F1 ufw, verdict '${v:-none}'"; fi
done
run conflict y firewalld
if [[ $RC -eq 1 && -e "$T/st/firewalld" ]] && says "Previous firewall restored: firewalld"; then ok "F2 firewalld is active again"; else no "F2 firewalld"; fi
run conflict y iptables ip6tables
if [[ $RC -eq 1 && -e "$T/st/iptables" && -e "$T/st/ip6tables" ]]; then ok "F3 iptables and ip6tables are active again"; else no "F3 iptables"; fi
touch "$T/st/broken"; run conflict y ufw; rm -f "$T/st/broken"
if [[ $RC -eq 1 ]] && says "NOT restored: ufw" && says "ufw enable" && ! says "Previous firewall restored"; then ok "F4 ufw does not start: named, never called restored"; else no "F4 ufw does not start"; fi
run conflict y
if [[ $RC -eq 1 ]] && says "Nothing was changed" && ! says "Restoring"; then ok "F5 no other firewall: refused, nothing changed"; else no "F5 no other firewall"; fi
run conflict n ufw
if [[ $RC -eq 1 && -e "$T/st/ufw" ]] && ! says "Restoring"; then ok "F6 the operator declines: ufw stays active"; else no "F6 declined"; fi

printf 'INSTALL_STATE=FAILED_AUTHORITY_ABORT\nAUTHORITY=ABORT\n' > "$T/data/install_state"
run "" y ufw; rm -f "$T/data/install_state"
if [[ $RC -eq 1 && -e "$T/st/ufw" ]] && says "NFTBAN_TAKEOVER=1 /usr/lib/nftban/bin/nftban-installer --repair" && says "Nothing was changed" && ! says "Disabling" && ! says "Restoring"; then ok "F7 the install was refused authority: enable stops first and names the commands"; else no "F7 refused install"; fi

for s in "COMMITTED ABORT" "FAILED_REBUILD FRESH" "SWITCH_COMPLETE FRESH"; do
    printf 'INSTALL_STATE=%s\nAUTHORITY=%s\n' ${s% *} "${s#* }" > "$T/data/install_state"
    run "" y ufw
    if [[ $RC -eq 1 && -e "$T/st/ufw" ]] && says "nftban-installer --repair" && ! says "Disabling"; then ok "F8 $s: enable stops first and names the commands"; else no "F8 $s"; fi
done
rm -f "$T/data/install_state"

echo "=== A. the advice for an activation that is not confirmed ==="
OUT=$(env -i PATH=/usr/bin:/bin NFTBAN_LIB_DIR="$SRC" bash -c 'source "$1/lib/service_control.sh" >/dev/null 2>&1; IFS=$'"'\\n\\t'"'; _NFTBAN_FW_DISABLED=(ufw iptables ip6tables); _nftban_pending_firewall_advice' _ "$SRC" 2>&1); RC=$?
n=$(grep -cE '^ +(ufw enable|systemctl enable --now iptables|systemctl enable --now ip6tables)$' <<<"$OUT")
if [[ $RC -eq 0 && "$n" == 3 ]]; then ok "A1 one complete command for each disabled firewall"; else no "A1 advice"; fi

echo "=== D. disable all on an installation that was never active ==="
unit() { # unit <record text>: what enable does with nftband.service
    mkdir -p "$T/data/state"; printf "$1" > "$T/data/state/disable-units.state"
    OUT="$(env -i PATH="$T/bin:/usr/bin:/bin" T="$T" HOME="$T" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" bash -c '
        source "$NFTBAN_LIB_DIR/lib/service_control.sh" || exit 99
        systemctl() { case "$1" in list-unit-files) echo "$3 disabled" ;; is-enabled) echo disabled; return 1 ;; esac; return 0; }
        _nftban_restore_unit nftband.service core; _nftban_restore_unit nftban-health.timer core' 2>&1)"; RC=$?
}
unit 'nftband.socket\tdisabled\tinactive\nnftband.service\tdisabled\tinactive\nnftban-health.timer\tdisabled\tinactive\n'
if says "Enabled & started: nftband.service" && says "Enabled & started: nftban-health.timer"; then ok "D1 the daemon was never enabled: enable starts the core units"; else no "D1 never active"; fi
unit 'nftband.socket\tenabled\tactive\nnftband.service\tenabled\tactive\nnftban-health.timer\tdisabled\tinactive\n'
if says "Enabled & started: nftband.service" && says "left disabled (recorded as disabled before disable): nftban-health.timer"; then ok "D2 an active installation: the operator's choice per unit is kept"; else no "D2 choice kept"; fi
rm -f "$T/data/state/disable-units.state"

echo "=== C. confirm without a loaded firewall ==="
printf 'apply_id=t1\nstatus=pending\ndeadline_epoch=%s\n' "$(( $(date +%s) + 600 ))" > "$T/data/state/commit-confirm.state"
OUT="$(env -i PATH="$T/bin:/usr/bin:/bin" T="$T" HOME="$T" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" bash -c '
    source "$NFTBAN_LIB_DIR/lib/commit_confirm.sh" || exit 99; cc_confirm' 2>&1)"; RC=$?
if [[ $RC -eq 1 ]] && says "no NFTBan firewall table" && ! says "CONFIRMED: rules kept" && [[ "$(sed -n 's/^status=//p' "$T/data/state/commit-confirm.state")" == pending ]]; then ok "C1 no table in the kernel: confirm is refused"; else no "C1 confirm without tables"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
