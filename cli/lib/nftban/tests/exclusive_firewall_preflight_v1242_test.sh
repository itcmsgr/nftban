#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - a new installation stops beside another firewall
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="exclusive_firewall_preflight_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-28"
# meta:description="Runs the real check of the package scripts with a stub systemctl: ufw, firewalld, CSF and the iptables services, running or set to start at boot, stop with the message and a verified backup; nothing is stopped or disabled. Switched-off tools, left-over CSF files and Docker are no conflict. A failed backup stops all the same. Both package scripts call it only for a new installation."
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
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT
export LIB SB

mkdir -p "$SB/bin" "$SB/root" "$SB/r/etc/ufw" "$SB/r/etc/firewalld" "$SB/r/etc/csf"
echo 'ENABLED=no' > "$SB/r/etc/ufw/ufw.conf"; echo x > "$SB/r/etc/firewalld/firewalld.conf"; echo 'TESTING="0"' > "$SB/r/etc/csf/csf.conf"
cat > "$SB/bin/systemctl" << 'EOF'
#!/bin/sh
echo "$*" >> "$SB/calls"
case "$1" in
    is-active)  for a; do case " $ACTIVE " in *" $a "*) exit 0 ;; esac; done; exit 3 ;;
    is-enabled) for a; do case " $MASKED " in *" $a "*) echo masked; exit 1 ;; esac; case " $ENABLED_U " in *" $a "*) exit 0 ;; esac; done; exit 1 ;;
esac
EOF
printf '#!/bin/sh\necho "$*" >> "$SB/calls"\n[ -z "$NFT_FAIL" ] || exit 1\necho "table ip x {}"\n' > "$SB/bin/nft"
for c in ufw iptables-save ip6tables-save; do printf '#!/bin/sh\necho "%s $*" >> "$SB/calls"\n' "$c" > "$SB/bin/$c"; done
chmod 755 "$SB/bin/"*
SH="sh"; ! command -v dash >/dev/null 2>&1 || SH="dash"
# run VAR=value...: the real check, as the package scripts run it
run(){ rm -rf "$SB/root" "$SB/calls"; mkdir "$SB/root"; o=$(env PATH="$SB/bin:$PATH" ACTIVE= ENABLED_U= MASKED= NFT_FAIL= NFTBAN_XF_ROOT="$SB/r" NFTBAN_XF_BACKUP_BASE="$SB/root" "$@" \
    $SH -c 'set -e; . "$LIB/lib/nftban_immutable_owned.sh"; if ! nftban_exclusive_firewall_preflight Installation; then exit 1; fi' 2>&1); rc=$?; }
has(){ if grep -F -- "$2" <<< "$1" > /dev/null; then eq y y "$3"; else eq "$1" "$2" "$3"; fi; }

run; eq "$rc:$o" "0:" "all tools installed but switched off, left-over CSF files: the installation goes on"
run ACTIVE="docker.service nftables.service ufw.service" ENABLED_U="docker.service nftables.service ufw.service"
eq "$rc:$o" "0:" "Docker, nftables and the idle ufw unit are no conflict"
for u in firewalld:firewalld csf:CSF lfd:CSF iptables:iptables netfilter-persistent:iptables; do
    run ACTIVE="${u%%:*}.service"
    eq "$rc" 1 "${u%%:*} active: stopped"; has "$o" "Conflicting firewall detected: ${u#*:}" "${u%%:*}: named"
    has "$o" "Your existing firewall remains active." "${u%%:*}: remains active"
done
run ENABLED_U="firewalld.service"
eq "$rc" 1 "firewalld set to start at boot: stopped"; has "$o" "set to start at the next boot: firewalld" "and said so"
eq "$(grep -c 'remains active' <<< "$o")" 0 "no word that it is active"
echo 'ENABLED=yes' > "$SB/r/etc/ufw/ufw.conf"
run ACTIVE="ufw.service" ENABLED_U="ufw.service"; eq "$rc" 1 "ufw switched on: stopped"
has "$o" "Conflicting firewall detected: ufw" "ufw: named"; has "$o" "Existing configuration backup: SUCCESS" "backup written"
d=$(sed -n 's/^Backup location: //p' <<< "$o")
eq "$(stat -c %a "$d")" 700 "backup folder only for its owner"
eq "$(diff -r "$SB/r/etc" "$d/files/etc" > /dev/null; echo $?)" 0 "the backup holds the configuration of the other firewall"
eq "$(cat "$d/nft-ruleset.txt")" "table ip x {}" "and the loaded rules"
eq "$(grep -vE '^(is-active|is-enabled) |^list ruleset$|^ip6?tables-save ' "$SB/calls")" "" "only read commands ran: nothing stopped, disabled or changed"
run ACTIVE="ufw.service" MASKED="ufw.service"; eq "$rc:$o" "0:" "ufw masked: no conflict"
run ACTIVE="firewalld.service" NFT_FAIL=1
eq "$rc" 1 "backup not possible: stopped all the same"; has "$o" "Existing configuration backup: FAILED" "and FAILED is said"

eq "$(grep -c '\[ "$1" = install \] && \[ ! -e /usr/lib/nftban/VERSION \] && ! nftban_exclusive_firewall_preflight Installation' "$REPO/packaging/deb/preinst")" 1 "DEB: called for a new installation only"
eq "$(grep -A1 -F '"\$1" -eq 1 ] 2>/dev/null && [ ! -e /usr/lib/nftban/VERSION ]' "$REPO/packaging/build_nftban.sh" | grep -c 'nftban_exclusive_firewall_preflight Installation || exit 1')" 1 "RPM: called for a new installation only"
eq "$(grep -cE 'press Ctrl\+C now|To proceed anyway' "$REPO/packaging/deb/preinst" "$REPO/packaging/build_nftban.sh" | paste -sd ' ')" "$REPO/packaging/deb/preinst:0 $REPO/packaging/build_nftban.sh:0" "no text offers to go on beside another firewall"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
