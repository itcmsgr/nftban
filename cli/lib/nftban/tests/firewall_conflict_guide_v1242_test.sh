#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - guidance and backup beside another firewall or Fail2ban
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="firewall_conflict_guide_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-29"
# meta:description="Runs the real library with stub systemctl, nft and installer: the guidance names what was found with its real state, gives commands only for the programs found, and never says that everything went well when a part of the backup failed. The backup is complete, partial or failed with exit 0, 1 or 2, readable only for its owner, and older backups stay. Nothing is stopped or changed."
#
# meta:inventory.files="cli/lib/nftban/lib/firewall_conflict_guide.sh,cli/lib/nftban/lib/nftban_immutable_owned.sh,cli/lib/nftban/lib/nftban_backup_provenance.sh"
# meta:inventory.binaries="bash,grep,sha256sum,diff"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="firewall_conflict_guide_v1242_test"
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

mkdir -p "$SB/bin" "$SB/data/backup" "$SB/r/root" "$SB/r/etc/ufw" "$SB/r/etc/default" "$SB/r/etc/firewalld/zones" "$SB/r/etc/csf" "$SB/r/etc/fail2ban"
echo 'ENABLED=no' > "$SB/r/etc/ufw/ufw.conf"; echo d > "$SB/r/etc/default/ufw"; echo x > "$SB/r/etc/firewalld/firewalld.conf"; echo z > "$SB/r/etc/firewalld/zones/public.xml"
ln -s /nowhere "$SB/r/etc/fail2ban/link"; echo j > "$SB/r/etc/fail2ban/jail.local"
cat > "$SB/bin/systemctl" << 'EOF'
#!/bin/sh
echo "$*" >> "$SB/calls"
case "$1" in
    show) case "${ALIAS:-}:$*" in 1:*ip*tables.service) echo netfilter-persistent.service ;; esac; exit 0 ;;
    is-active)  for a; do case " $ACTIVE " in *" $a "*) echo active; exit 0 ;; esac; done; [ -z "${CHROOT:-}" ] || exit 0; echo inactive; exit 3 ;;
    is-enabled) for a; do case " $MASKED " in *" $a "*) echo masked; exit 1 ;; esac; case " $ENABLED_U " in *" $a "*) echo enabled; exit 0 ;; esac; done; echo disabled; exit 1 ;;
esac
EOF
cat > "$SB/bin/nft" << 'EOF'
#!/bin/sh
echo "nft $*" >> "$SB/calls"
[ -z "$NFT_FAIL" ] || exit 1
case "$1 $2" in "list tables") echo "table ip x"; [ -z "$NFT_ACTIVE" ] || echo "table ip nftban"; exit 0 ;; esac
echo "table ip x {}"
EOF
cat > "$SB/bin/installer" << 'EOF'
#!/bin/sh
printf '{\n  "active": [\n%s  ],\n  "verdict": "%s"\n}\n' "$DX_ACTIVE" "$DX"
EOF
for c in ufw iptables-save; do printf '#!/bin/sh\necho "%s $*" >> "$SB/calls"\n' "$c" > "$SB/bin/$c"; done
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/ip6tables-save"
printf '#!/bin/sh\necho "iptables $*" >> "$SB/calls"\nexit 1\n' > "$SB/bin/iptables"
chmod 755 "$SB/bin/"*
: > "$SB/calls"
# run <code> VAR=value...: under the strictest shell options of the callers
run(){ local c=$1; shift; o=$(env PATH="$SB/bin:$PATH" ACTIVE= ENABLED_U= MASKED= NFT_FAIL= NFT_ACTIVE= DX=none DX_ACTIVE= NFTBAN_XF_ROOT="$SB/r" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LIB_DIR="$LIB" \
    NFTBAN_INSTALLER_BIN="$SB/bin/installer" "$@" bash -c 'set -Eeuo pipefail; IFS=$'"'\n\t'"'; source "$LIB/lib/firewall_conflict_guide.sh"; '"$c" 2>&1); rc=$?; }
I6="ip6tables-save"; ok6(){ printf '#!/bin/sh\necho ok\n' > "$SB/bin/$I6"; chmod 755 "$SB/bin/$I6"; }; bad6(){ printf '#!/bin/sh\nexit 1\n' > "$SB/bin/$I6"; chmod 755 "$SB/bin/$I6"; }

echo "facts"
run 'nftban_fw_conflicts; nftban_fw_conflict_names; nftban_fw_conflict_summary'; eq "$rc:$o" "0:" "nothing found: no line, no name, no summary"
F2="fail2ban.service"; FD="firewalld.service"
run nftban_fw_conflict_names ACTIVE="$F2" ENABLED_U="$FD"; eq "$rc:$o" "0:firewalld,fail2ban" "names, comma separated"
run nftban_fw_conflict_summary ACTIVE="$F2" ENABLED_U="$FD"
eq "$o" "Also on this server: firewalld (not running now, starts at boot), fail2ban (running, does not start at boot). Details: nftban health conflicts" "summary in one line"

echo "a check that cannot run is never 'no conflict'"
mkdir -p "$SB/half/lib"; cp "$LIB/lib/firewall_conflict_guide.sh" "$SB/half/lib/"
half(){ local c=$1; o=$(env PATH="$SB/bin:$PATH" ACTIVE="$F2" NFTBAN_XF_ROOT="$SB/r" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LIB_DIR="$SB/half" bash -c 'source "$NFTBAN_LIB_DIR/lib/firewall_conflict_guide.sh"; '"$c" 2>&1); rc=$?; }
half nftban_fw_conflicts; eq "$rc" 1 "helper file missing: exit 1"; has "$o" "could not run" "and a message"
half nftban_fw_conflict_names; eq "$rc" 1 "names: exit 1"
half nftban_fw_conflict_summary; eq "$rc:$o" "1:Other firewalls could not be checked." "summary says so"
run nftban_fw_conflicts CHROOT=1; eq "$rc" 1 "systemctl gives no answer (chroot): exit 1"; has "$o" "could not run" "and a message"
run 'nftban_fw_conflict_names 2>/dev/null' CHROOT=1; eq "$rc:$o" "1:" "and no name is invented"
half 'nftban_fw_conflict_guide install'; eq "$rc" 1 "guidance: exit 1"; has "$o" "could not check" "and says so"; hasnt "$o" "No other firewall" "not 'no other firewall'"
rm -rf "${SB:?}/data/backup"; mkdir -p "$SB/data/backup"; half nftban_fw_conflict_backup; has "$o" "failed|configuration of other firewalls" "backup: a failed part"; rm -rf "${SB:?}/data/backup"; mkdir -p "$SB/data/backup"

echo "backup"
ok6
run nftban_fw_conflict_backup ACTIVE="$FD $F2"; full="$o"
eq "$rc" 0 "complete: exit 0"; d=$(sed -n 's/^dir|//p' <<< "$o")
eq "$(sed 1d <<< "$o" | sort | paste -sd ' ')" "copied|/etc/fail2ban copied|/etc/firewalld copied|ip6tables-save copied|iptables-save copied|nftables rules verified|/etc/fail2ban verified|/etc/firewalld verified|ip6tables-save verified|iptables-save verified|nftables rules" "each part: copied and verified"
eq "$(stat -c %a "$d")" 700 "only for its owner"
eq "$(diff -r --no-dereference "$SB/r/etc/fail2ban" "$d/files/etc/fail2ban" > /dev/null; echo $?)" 0 "the copy is the original, links included"
eq "$(cat "$d/nft-ruleset.txt")" "table ip x {}" "the loaded rules"
eq "$(cat "$d/RESULT")" "$full" "the result is kept in the folder"
run "source '$LIB/lib/nftban_backup_provenance.sh'; nftban_backup_verify '$d' $(id -un)"; eq "$rc" 0 "the existing check of backups accepts it"
bad6; run nftban_fw_conflict_backup ACTIVE="$FD"; eq "$rc" 1 "one part failed: exit 1"; has "$o" "failed|ip6tables-save" "and it is named"; has "$o" "verified|/etc/firewalld" "the rest is still copied"
hasnt "$o" "verified|ip6tables-save" "the failed part is not called verified"
run nftban_fw_conflict_backup ACTIVE="$FD" NFT_FAIL=1; eq "$rc" 1 "the loaded rules could not be read: exit 1"
rm "$SB/bin/ip6tables-save"; run nftban_fw_conflict_backup ACTIVE="csf.service iptables.service"
eq "$rc" 1 "the configuration is missing: exit 1"; has "$o" "unavailable|/etc/sysconfig/iptables (does not exist)" "missing is not called copied"
ok6
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/mktemp"; chmod 755 "$SB/bin/mktemp"
run nftban_fw_conflict_backup ACTIVE="$FD"; eq "$rc" 2 "no folder: exit 2"; has "$o" "failed|" "with the reason"; hasnt "$o" "verified|" "nothing is called verified"
rm "$SB/bin/mktemp"
eq "$([[ -d "$d" ]] && find "$SB/data/backup" -mindepth 1 -maxdepth 1 | wc -l)" 4 "older backups stay"

echo "guidance"
rm -rf "$SB/data/backup"/*
run 'nftban_fw_conflict_backup > "$SB/b"; nftban_fw_conflict_guide install "$SB/b"' ACTIVE="$FD $F2" ENABLED_U="$FD $F2"; g="$o"
eq "$rc" 0 "exit 0"
eq "$(sed -n 2p <<< "$g")" "NFTBan is installed, but NOT ACTIVE" "first the state"
has "$g" "  firewalld             running, starts at boot" "firewalld with its state"; has "$g" "  fail2ban              running, starts at boot" "fail2ban with its state"
has "$g" "NFTBan did not change them. NFTBan does not protect this server yet." "not changed, not protected"
has "$g" "firewall-cmd --list-all-zones" "how to see the rules"; has "$g" "systemctl disable --now firewalld fail2ban" "one command to switch both off"
has "$g" "the server has no firewall." "the gap is named"; has "$g" "nftban enable" "activation"; has "$g" "Your current firewall keeps working." "doing nothing is safe"
has "$g" "See this again: nftban health conflicts" "how to see it again"
hasnt "$g" "WARNING" "complete backup: no warning"; hasnt "$g" "ufw" "programs that are not there are not named"; hasnt "$g" "csf" "nor CSF"
eq "$(awk 'length > 80' <<< "$g")" "" "at most 80 columns"
hasnt "$g" "SUCCESS" "no unconditional SUCCESS"
run 'nftban_fw_conflict_guide show' ACTIVE="$FD $F2" ENABLED_U="$FD $F2"; eq "$o" "$g" "nftban health conflicts shows the same, with the same backup"
printf 'dir|/x\ncopied|/etc/firewalld\nfailed|/etc/firewalld (the copy differs from the original)\nverified|nftables rules\n' > "$SB/b"
run 'nftban_fw_conflict_guide install "$SB/b"' ACTIVE="$FD"
eq "$(sed -n 3p <<< "$o")" "WARNING: the backup is NOT COMPLETE. Make your own copy first (step 1)." "partial backup: directly below the state"
has "$o" "  1. Make your own copy:" "step 1 asks for an own copy"; has "$o" "cp -a --parents /etc/firewalld /root/firewall-copy/" "with the command"
echo 'failed|no folder could be made in /x' > "$SB/b"; run 'nftban_fw_conflict_guide install "$SB/b"' ACTIVE="$FD"
eq "$(sed -n 3p <<< "$o")" "WARNING: the backup FAILED. Make your own copy first (step 1)." "failed backup"
run 'nftban_fw_conflict_guide install' ACTIVE="$F2"; hasnt "$o" "has no firewall" "only fail2ban: no word about a missing firewall"; has "$o" "no attacker is banned" "but about the bans"
run 'nftban_fw_conflict_guide show' ENABLED_U="$FD"; has "$o" "not running now, starts at boot" "stopped, but starts at boot"; hasnt "$o" "keeps working" "a stopped firewall does not keep working"
has "$o" "firewall-offline-cmd" "the command that works while it is stopped"
echo 'ENABLED=yes' > "$SB/r/etc/ufw/ufw.conf"; run 'nftban_fw_conflict_guide enable' ACTIVE="ufw.service"; has "$o" "ufw disable" "ufw: its own command"
has "$o" "The activation was stopped before it changed anything." "enable: says so"; echo 'ENABLED=no' > "$SB/r/etc/ufw/ufw.conf"
run 'nftban_panel_detect(){ echo directadmin; }; nftban_fw_conflict_guide show' ACTIVE="csf.service"; has "$o" "CSF: use the guide of DirectAdmin to switch it off." "CSF on a panel: the guide of the panel"; hasnt "$o" "da build" "no command that was not run"; hasnt "$o" "csf -x" "nor one of CSF"; hasnt "$o" "disable --now csf" "nor of systemctl for it"
run 'nftban_panel_detect(){ echo cpanel; }; nftban_fw_conflict_guide show' ACTIVE="csf.service fail2ban.service"; has "$o" "CSF: use the guide of cPanel to switch it off." "another panel: its own guide"; has "$o" "systemctl disable --now fail2ban" "Fail2ban beside it: its command"
run 'nftban_panel_detect(){ echo none; }; nftban_fw_conflict_guide show' ACTIVE="csf.service"; has "$o" "CSF: use the guide of CSF to switch it off." "no panel: the guide of CSF"
run 'nftban_fw_conflict_guide show' ACTIVE="iptables.service ip6tables.service"; has "$o" "systemctl disable --now iptables ip6tables" "the iptables services"; has "$o" "still names iptables rules after this: reboot" "and the reboot that they can need"
run 'nftban_fw_conflict_guide show' ACTIVE="iptables.service ip6tables.service netfilter-persistent.service" ALIAS=1; has "$o" "systemctl disable --now netfilter-persistent" "Ubuntu: one product, not three"; has "$o" "netfilter-persistent flush" "and its rules go"; hasnt "$o" "ip6tables   " "the other names are not listed"
has "$o" "nftban port add 8443 tcp in" "prepare: the port command"; hasnt "$o" "whitelist add" "prepare: no whitelist command"; has "$o" "within 5 minutes" "the time to confirm"; eq "$(awk 'length > 80' <<< "$o")" "" "no line is longer than 80"
run 'nftban_fw_conflict_guide show' DX=conflict; has "$o" "NFTBan does not know the program that loaded these rules." "rules without a known service: no guessed command"; hasnt "$o" "systemctl disable" "nothing to disable is invented"
[[ $EUID -ne 0 ]] || { run 'nftban_fw_conflict_guide show' ACTIVE="$F2" NFT_ACTIVE=1; eq "$(sed -n 2p <<< "$o")" "NFTBan is active, but it is not alone" "on a working NFTBan"; hasnt "$o" "nftban enable" "no activation needed"; }
run 'nftban_fw_conflict_guide show'; has "$o" "No other firewall and no Fail2ban is running or starts at boot." "nothing found"; has "$o" "nftban enable" "then one command activates"
eq "$(grep -vE '^(is-active|is-enabled|show) |^nft list |^ip6?tables-save |^iptables -n -L ' "$SB/calls")" "" "only read commands ran: nothing stopped, disabled or changed"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
