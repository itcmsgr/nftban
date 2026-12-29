#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the check for another firewall or Fail2ban (package scripts, CLI)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="exclusive_firewall_preflight_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-28"
# meta:description="Runs the real check with a stub systemctl: ufw, firewalld, CSF, the iptables services and Fail2ban, running or set to start at boot, are listed with state and unit, all of them at once; nothing is stopped or disabled. Switched-off tools, left-over CSF files and Docker are no conflict. Neither package script stops because of a conflict (owner 2026-12-29)."
#
# meta:inventory.files="cli/lib/nftban/lib/nftban_immutable_owned.sh,packaging/deb/preinst,packaging/build_nftban.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="exclusive_firewall_preflight_v1242_test"
# meta:ta.owner="packaging"
# meta:ta.module="packaging"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if grep -F -- "$2" <<< "$1" > /dev/null; then eq y y "$3"; else eq "$1" "$2" "$3"; fi; }
hasnt(){ if grep -F -- "$2" <<< "$1" > /dev/null; then eq "found: $2" "" "$3"; else eq y y "$3"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT
export LIB SB

mkdir -p "$SB/bin" "$SB/r/etc/ufw" "$SB/r/etc/csf" "$SB/r/etc/fail2ban"
echo 'ENABLED=no' > "$SB/r/etc/ufw/ufw.conf"; echo 'TESTING="0"' > "$SB/r/etc/csf/csf.conf"
cat > "$SB/bin/systemctl" << 'EOF'
#!/bin/sh
echo "$*" >> "$SB/calls"
case "$1" in
    is-active)  for a; do case " $ACTIVE " in *" $a "*) echo active; exit 0 ;; esac; done; [ -z "${CHROOT:-}" ] || exit 0; echo inactive; exit 3 ;;
    is-enabled) for a; do case " $MASKED " in *" $a "*) echo masked; exit 1 ;; esac; case " $ENABLED_U " in *" $a "*) echo enabled; exit 0 ;; esac; done; echo disabled; exit 1 ;;
esac
EOF
printf '#!/bin/sh\necho "ufw $*" >> "$SB/calls"\n' > "$SB/bin/ufw"
printf '#!/bin/sh\necho "iptables $*" >> "$SB/calls"\n[ -n "$UFW_LOADED" ] || exit 1\necho "Chain ufw-user-input (1 references)"\n' > "$SB/bin/iptables"
chmod 755 "$SB/bin/"*
SH="sh"; ! command -v dash >/dev/null 2>&1 || SH="dash"
: > "$SB/calls"
# run VAR=value...: the real check, as the package scripts run it
run(){ o=$(env PATH="$SB/bin:$PATH" ACTIVE= ENABLED_U= MASKED= UFW_LOADED= NFTBAN_XF_ROOT="$SB/r" "$@" \
    $SH -c 'set -e; . "$LIB/lib/nftban_immutable_owned.sh"; nftban_exclusive_firewall_conflicts' 2>&1); rc=$?; }

run; eq "$rc:$o" "0:" "all tools installed but switched off, left-over CSF files: no conflict"
run CHROOT=1; eq "$rc:$o" "1:" "systemctl ends with 0 and says nothing, as in a chroot: no program is invented, and it is 'not checked'"
run CHROOT=1 ENABLED_U="fail2ban.service"; eq "$rc:$o" "1:fail2ban|boot|fail2ban.service" "there, a unit that is set to start at boot is still named"
run ACTIVE="docker.service nftables.service ufw.service" ENABLED_U="docker.service nftables.service ufw.service"
eq "$rc:$o" "0:" "Docker, nftables and the idle ufw unit are no conflict"
for u in firewalld:firewalld csf:csf lfd:csf iptables:iptables ip6tables:ip6tables netfilter-persistent:netfilter-persistent fail2ban:fail2ban; do
    s="${u%%:*}.service"; n="${u#*:}"
    run ACTIVE="$s";                 eq "$rc:$o" "0:$n|running|$s" "$s running, not set to start at boot"
    run ENABLED_U="$s";              eq "$rc:$o" "0:$n|boot|$s" "$s stopped, but starts at boot"
    run ACTIVE="$s" ENABLED_U="$s";  eq "$rc:$o" "0:$n|running+boot|$s" "$s running and starts at boot"
done
run ACTIVE="csf.service" ENABLED_U="csf.service lfd.service"; eq "$o" "csf|running+boot|csf.service,lfd.service" "csf and lfd are one program with two units"
echo 'ENABLED=yes' > "$SB/r/etc/ufw/ufw.conf"
run ACTIVE="ufw.service" ENABLED_U="ufw.service"; eq "$rc:$o" "0:ufw|running+boot|ufw.service" "ufw switched on"
run; eq "$rc:$o" "0:ufw|running|ufw.service" "ufw switched on, its unit off"
run ACTIVE="ufw.service" MASKED="ufw.service"; eq "$rc:$o" "0:" "ufw masked, its rules not loaded: no conflict"
run MASKED="ufw.service" UFW_LOADED=1; eq "$rc:$o" "0:ufw|running|ufw.service" "ufw masked, its rules loaded: it runs"
run ENABLED_U="ufw.service" UFW_LOADED=1; eq "$rc:$o" "0:ufw|running+boot|ufw.service" "'ufw enable' does not start the unit: it runs all the same"
echo 'ENABLED=no' > "$SB/r/etc/ufw/ufw.conf"
run ACTIVE="ufw.service" ENABLED_U="ufw.service" UFW_LOADED=1; eq "$rc:$o" "0:ufw|running|ufw.service" "its switch is off, its rules are loaded: it runs"
echo 'ENABLED=yes' > "$SB/r/etc/ufw/ufw.conf"
run ACTIVE="ufw.service fail2ban.service" ENABLED_U="firewalld.service fail2ban.service"
eq "$o" $'ufw|running|ufw.service\nfirewalld|boot|firewalld.service\nfail2ban|running+boot|fail2ban.service' "several programs: all are listed"
eq "$(grep -vE '^(is-active|is-enabled|show) |^iptables -n -L ' "$SB/calls")" "" "only read commands ran: nothing stopped, disabled or changed"

eq "$(grep -c 'exclusive_firewall_preflight' "$REPO/packaging/deb/preinst" "$REPO/packaging/deb/postinst" "$REPO/packaging/build_nftban.sh" | cut -d: -f2 | paste -sd ' ')" "0 0 0" "no package script stops because of another firewall"
# CHECK 4 of the package scripts, as it is, under 'set -e'; the RPM one is inside a here-document.
blk='/^# CHECK 4: Conflicting Firewall Services/,/^# CHECK 5/p'
sed -n "$blk" "$REPO/packaging/deb/preinst" > "$SB/deb.sh"; sed -n "$blk" "$REPO/packaging/build_nftban.sh" | sed 's/\\\$/$/g' > "$SB/rpm.sh"
echo 'ENABLED=no' > "$SB/r/etc/ufw/ufw.conf"
pkg(){ local s=$1 a=$2; shift 2; o=$(env PATH="$SB/bin:$PATH" ACTIVE= ENABLED_U= MASKED= UFW_LOADED= NFTBAN_XF_ROOT="$SB/r" "$@" \
    $SH -c 'set -e; . "$LIB/lib/nftban_immutable_owned.sh"; . "$0"' "$SB/$s.sh" "$a" 2>&1); rc=$?; }
said(){ local w=""; case "$o" in *"Also on this server: fail2ban"*) w="$w named" ;; esac; case "$o" in *"NOT CHECKED"*) w="$w unchecked" ;; esac
    case "$o" in *"installed, but NOT ACTIVE"*) w="$w inactive" ;; esac; case "$o" in *"does not change this"*) w="$w goes-on" ;; esac; case "$o" in *"No conflicting"*) w="$w ok" ;; esac; echo "$rc:$w"; }
if [[ -e /usr/lib/nftban/VERSION ]]; then new=goes-on; else new=inactive; fi   # the scripts look at the real file
for s in deb:install:upgrade rpm:1:2; do
    IFS=: read -r p i u <<< "$s"
    pkg "$p" "$i";                          eq "$(said)" "0: ok" "$p: nothing found"
    pkg "$p" "$i" ACTIVE="fail2ban.service"; eq "$(said)" "0: named $new" "$p: names it before the installation"
    pkg "$p" "$u" ACTIVE="fail2ban.service"; eq "$(said)" "0: named goes-on" "$p: names it before an update"
    pkg "$p" "$i" CHROOT=1;                 eq "$(said)" "0: unchecked $new" "$p: systemctl gives no answer: said, not called OK, and the package goes on"
    pkg "$p" "$u" CHROOT=1 ENABLED_U="fail2ban.service"; eq "$(said)" "0: named unchecked goes-on" "$p: not checked, but set to start at boot: both are said"
done
eq "$(grep -cE 'press Ctrl\+C now|To proceed anyway' "$REPO/packaging/deb/preinst" "$REPO/packaging/build_nftban.sh" | paste -sd ' ')" "$REPO/packaging/deb/preinst:0 $REPO/packaging/build_nftban.sh:0" "no text offers to go on beside another firewall"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
