#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.243 - one definition for each supported hosting panel
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="panel_definitions_v1243_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-30"
# meta:description="Owner directive 2026-12-30. The folder of each supported panel is the same in the installer, memory sizing, login coverage, panel library, banner, exporter and firewall conflict check. The ports of the help and of the fallback list agree with the port file. HestiaCP is found in its own folder and gets its port. Plesk TCP 8447 is optional: not in a port list, never a failure, an existing port file is kept. NFTBan does not promise to whitelist license servers."
#
# meta:inventory.files="cli/lib/nftban/lib/nftban_panel_common.sh,cli/lib/nftban/lib/nftban_panel_plesk.sh,cli/lib/nftban/lib/nftban_panel_cpanel.sh,cli/lib/nftban/lib/nftban_panel_directadmin.sh,cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/exporters/nftban_unified_exporter_collect.sh,internal/installer/detect/panel.go,internal/safety/mem.go,internal/loginmon/coverage.go,etc/nftban/conf.d/panels"
# meta:inventory.binaries="bash,grep,sed,sort,tr"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="panel_definitions_v1243_test"
# meta:ta.owner="cli"
# meta:ta.module="panel"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$LIB/../../.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
has() { grep -qF -- "$2" <<<"$1"; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
P="$ROOT/etc/nftban/conf.d/panels"
[[ -f "$ROOT/internal/installer/detect/panel.go" && -d "$P" ]] || { echo "SKIP: needs the source tree"; exit 0; }

# panel id | folder | port file
PANELS="directadmin|/usr/local/directadmin|directadmin
cpanel|/usr/local/cpanel|cpanel
plesk|/usr/local/psa|plesk
cyberpanel|/usr/local/CyberCP|cyberpanel
hestia|/usr/local/hestia|vesta
vesta|/usr/local/vesta|vesta
cwp|/usr/local/cwpsrv|cwp
interworx|/usr/local/interworx|interworx"

# Run a panel function on a copy of the library whose /usr/local is $W/local.
mkdir -p "$W/lib"; cp "$LIB"/lib/*.sh "$W/lib/"; for f in "$LIB"/lib/nftban_panel_*.sh; do sed "s#/usr/local/#$W/local/#g" "$f" > "$W/lib/$(basename "$f")"; done
run() { # panel library name or "", then the command; OPEN = ports that the firewall has open
    env -i PATH="/usr/bin:/bin" HOME="$W" W="$W" OPEN="${OPEN:-}" NFTBAN_CONFIG_DIR="$ROOT/etc/nftban" NFTBAN_DATA_DIR="$W/data" NFTBAN_LIB_DIR="$W" bash -c '
        source "$W/lib/nftban_panel_common.sh"; [[ -z "$1" ]] || source "$W/lib/nftban_panel_$1.sh"; set +e; trap - ERR
        _nftban_panel_check_port() { [[ " $OPEN " == *" $1 "* ]]; }
        ss() { :; }; systemctl() { return 3; }; nftban() { return 0; }; plesk() { return 1; }
        shift; "$@"' _ "$@" 2>&1 </dev/null
}
ports() { tr ' ,' '\n\n' <<<"$1" | grep -E '^[0-9]' | while IFS=-: read -r a b; do
    if [[ -n "$b" && $((b-a)) -lt 10 ]]; then seq "$a" "$b"; else echo "$a${b:+-$b}"; fi; done | sort -u; }
conf() { bash -c 'source "$1"; echo "${!2:-}"' _ "$P/$1/main.conf" "$2"; }

echo "=== A: the same folder everywhere ==="
while IFS='|' read -r id dir pf; do
    miss=""
    for f in internal/installer/detect/panel.go internal/safety/mem.go internal/loginmon/coverage.go cli/lib/nftban/lib/nftban_panel_common.sh \
             cli/lib/nftban/core/nftban_output.sh cli/lib/nftban/core/nftban_firewall_conflicts.sh cli/lib/nftban/exporters/nftban_unified_exporter_collect.sh; do
        grep -qE "$dir(\"|'|/|\]| |\$)" "$ROOT/$f" || miss+=" $f"
    done
    [[ -z "$miss" ]] && ok "A $id: $dir in all lists" || bad "A $id: $dir is missing in:$miss"
    mkdir -p "$W/local/$(basename "$dir")"
    d=$(run "" nftban_panel_detect); q=$(run "" _get_panel_info "$id" path); n=$(run "" _get_panel_info "$id" ports)
    [[ "$d" == "$id" && "$q" == "$W/local/$(basename "$dir")" ]] && ok "A $id: found, with its own path" || bad "A $id: detect '$d', path '$q'"
    not=$(comm -23 <(ports "$n") <(ports "$(conf "$pf" "NFTBAN_${pf^^}_TCP_IN")"))
    [[ -n "$n" && -z "$not" ]] && ok "A $id: fallback ports $n are in the port file" || bad "A $id: fallback '$n', not in the port file: $not"
    rm -rf "$W/local"
done <<<"$PANELS"

echo "=== B: the help shows the ports of the port file ==="
for id in directadmin cpanel plesk; do
    h=$(run "$id" "nftban_panel_${id}_help")
    for x in "TCP INPUT|TCP_IN" "TCP OUTPUT|TCP_OUT" "UDP INPUT|UDP_IN" "UDP OUTPUT|UDP_OUT"; do
        shown=$(grep -m1 "${x%|*}:" <<<"$h" | cut -d: -f2-); want=$(conf "$id" "NFTBAN_${id^^}_${x#*|}")
        # the SSH port is added by NFTBan and is not in the port file
        df=$(diff <(ports "$shown" | grep -vx 22) <(ports "$want" | sed 's/:/-/') | grep '^[<>]' | tr '\n' ' ')
        [[ -z "$df" ]] && ok "B $id ${x%|*}" || bad "B $id ${x%|*}: $df"
    done
done

echo "=== C: Plesk TCP 8447 is optional ==="
for v in TCP_IN TCP_OUT TCP6_IN TCP6_OUT; do ports "$(conf plesk NFTBAN_PLESK_$v)" | grep -x 8447 >/dev/null && bad "C1 8447 in $v" || ok "C1 8447 not in $v"; done
mkdir -p "$W/local/psa"; all="8443 8880 80 443 25 587 465"
for a in status report repair test; do
    o=$(OPEN="$all" run plesk "nftban_panel_plesk_$a")
    has "$o" "Port 8447: OPTIONAL, CLOSED to the internet (default). No action needed." && has "$o" "plesk installer" && ! grep -qE '(✗|FAIL|Open Plesk).*8447|8447.*(✗|FAIL)' <<<"$o" \
        && ok "C2 $a, closed: optional, explained, not a fault" || bad "C2 $a: $(grep -n 8447 <<<"$o")"
    o=$(OPEN="$all 8447" run plesk "nftban_panel_plesk_$a")
    has "$o" "Port 8447: OPTIONAL, OPEN. NFTBan keeps it as it is." && ok "C3 $a, open: kept" || bad "C3 $a: $(grep -n 8447 <<<"$o")"
done
o=$(OPEN="$all" run plesk nftban_panel_plesk_repair); has "$o" "No repairs needed" && ok "C4 closed 8447 needs no repair" || bad "C4 $(tail -5 <<<"$o")"
grep -A1 'panel_port_file=.*01-panel.conf' "$LIB/lib/service_control.sh" | grep -F 'if [[ ! -f "$panel_port_file" ]]' >/dev/null && ok "C5 nftban enable keeps an existing 01-panel.conf" || bad "C5 existing port file is not kept"

echo "=== D: license servers ==="
for id in plesk cpanel; do
    s="$LIB/lib/nftban_panel_$id.sh"
    grep -qiE 'implementation pending|whitelist will be enabled|read -r response|AUTO-ENABLE' "$s" && bad "D $id still promises a whitelist" || ok "D $id: no promise and no question"
    has "$(run "$id" "nftban_panel_${id}_help")" "NFTBan does not whitelist them" && ok "D $id: the help says it" || bad "D $id help"
    grep -qE "^NFTBAN_${id^^}_AUTO_LICENSE_WHITELIST=" "$P/$id/main.conf" && ok "D $id: the setting is not deleted" || bad "D $id: setting removed"
done

echo "=== E: HestiaCP ==="
rm -rf "$W/local"; mkdir -p "$W/local/hestia"
o=$(run "" nftban_panel_vesta_status); has "$o" "Installation: DETECTED" && has "$o" "local/hestia" && ok "E1 status finds HestiaCP" || bad "E1 $(head -8 <<<"$o")"
rm -rf "$W/local"; mkdir -p "$W/local/vesta"
o=$(run "" nftban_panel_vesta_status); has "$o" "Installation: DETECTED" && has "$o" "local/vesta" && ok "E2 status finds VestaCP" || bad "E2 $(head -8 <<<"$o")"

echo "=== F: custom port settings that are not applied ==="
S="$W/etc"; mkdir -p "$S/conf.d"; cp -r "$P" "$S/conf.d/"
ign() { NFTBAN_CONFIG_DIR="$S" bash -c 'source "$1"; nftban_panel_custom_ports_ignored' _ "$LIB/lib/nftban_panel_common.sh" 2>&1; }
[[ -z "$(ign)" ]] && ok "F1 shipped files: silent" || bad "F1 $(ign)"
before=$(cat "$S"/conf.d/panels/*/main.conf | cksum)
printf '%s\n' '#NFTBAN_PLESK_CUSTOM_TCP_IN="1"' '  export NFTBAN_PLESK_CUSTOM_TCP_IN="3306,5432"' "NFTBAN_PLESK_CUSTOM_UDP6_OUT='53'" 'NFTBAN_PLESK_CUSTOM_TCP_OUT="$(touch '"$W"'/ran)"' > "$S/nftban.conf.local"
o=$(ign); has "$o" "NFTBAN_PLESK_CUSTOM_TCP_IN=3306,5432 (nftban.conf.local)" && has "$o" "NFTBAN_PLESK_CUSTOM_UDP6_OUT=53 (nftban.conf.local)" && [[ $(wc -l <<<"$o") -eq 2 ]] \
    && ok "F2 each filled setting is named with its file, a comment is not" || bad "F2 $o"
[[ ! -e "$W/ran" && "$before" == "$(cat "$S"/conf.d/panels/*/main.conf | cksum)" ]] && ok "F3 read as text: nothing runs, nothing changes" || bad "F3 the file was executed or changed"
o=$(NFTBAN_CONFIG_DIR="$S" bash -c 'source "$1"; _nftban_panel_custom_ports_lines' _ "$LIB/lib/nftban_panel_common.sh" 2>&1)
has "$o" "NOT applied by the firewall" && has "$o" "nftban port add <port> tcp in" && ok "F4 the status says it, with the command" || bad "F4 $o"
grep -qF 'nftban_panel_custom_ports_ignored' "$LIB/core/nftban_health_checks_config.sh" && ok "F5 the health check uses it" || bad "F5 health"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
