#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.243 - openSUSE Leap 16 and SLES 16: profile, package name, zypper
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="suse_support_v1243_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-31"
# meta:description="Both SUSE systems get their own profile and the suse16 package; an EL package is refused there and a SUSE package on EL; the update installs with zypper, never dnf"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update_detection.sh,cli/lib/nftban/cli/cmd_update_methods.sh,cli/lib/nftban/lib/nftban_distro_config.sh,etc/nftban/distros/opensuse-leap-16.conf,etc/nftban/distros/sles-16.conf"
# meta:inventory.binaries="bash,grep,mktemp"
# meta:inventory.env_vars="NFTBAN_DISTRO_AUTO_INIT,NFTBAN_DISTRO_CONF_DIR"
# meta:inventory.config_files="etc/nftban/distros/*.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="suse_support_v1243_test"
# meta:ta.owner="cross-cutting"
# meta:ta.module="distro"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# The functions read /etc/os-release; each is declared again from its own text with only that path replaced.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
W="$(mktemp -d)" || exit 2; trap 'rm -rf "$W"' EXIT
P=0; F=0
is() { if [[ "$2" == "$3" ]]; then echo "  [PASS] $1"; P=$((P+1)); else echo "  [FAIL] $1: got '$2', want '$3'"; F=$((F+1)); fi; }

_update_log() { echo "$1 ${*:2}"; }
nftban_mktemp_dir() { mktemp -d "$W/dl.XXXX"; }
export NFTBAN_DISTRO_AUTO_INIT=false NFTBAN_DISTRO_CONF_DIR="$ROOT/etc/nftban/distros"
# shellcheck disable=SC1091
source "$ROOT/cli/lib/nftban/lib/nftban_distro_config.sh"
# shellcheck disable=SC1091
source "$ROOT/cli/lib/nftban/cli/cmd_update_detection.sh"
# shellcheck disable=SC1091
source "$ROOT/cli/lib/nftban/cli/cmd_update_methods.sh"
set +e # the sourced files switch it on; this test reads return codes
for fn in nftban_distro_detect _detect_distro; do
    old="$(declare -f "$fn")"; new="${old//\/etc\/os-release/$W/os}"
    [[ "$new" != "$old" ]] || { echo "PRECONDITION: $fn does not read /etc/os-release"; exit 2; }
    eval "$new"
done
os() { printf 'ID="%s"\nID_LIKE="%s"\nVERSION_ID="%s"\n' "$@" > "$W/os"; }

for s in "opensuse-leap:suse opensuse:16.1" "sles:suse:16.1"; do
    IFS=: read -r id like ver <<<"$s"; os "$id" "$like" "$ver"
    is "$id: profile" "$(basename "$(nftban_distro_find_config "$(nftban_distro_detect)")")" "$id-16.conf"
    is "$id: package" "$(_get_distro_package_name)" "nftban-suse16-x86_64.rpm"
    nftban_distro_parse_config "$NFTBAN_DISTRO_CONF_DIR/$id-16.conf"
    is "$id: package manager" "$(nftban_distro_get_pkgmgr_cmd type)" "zypper"
    is "$id: file of nftables.service" "$(nftban_distro_get_path nftables_conf)" "/etc/nftables/rules/main.nft"
done
_nftban_package_published nftban-suse16-x86_64.rpm; is "the package is one that a release publishes" "$?" 0

_detect_system_pkg_manager() { echo rpm; }
: > "$W/nftban-el10-x86_64.rpm"; : > "$W/nftban-suse16-x86_64.rpm"; : > "$W/nftban-suse15-x86_64.rpm"
_validate_package_for_system "$W/nftban-el10-x86_64.rpm" >/dev/null; is "SLES refuses the EL10 package" "$?" 1
_validate_package_for_system "$W/nftban-suse16-x86_64.rpm" >/dev/null; is "SLES accepts the suse16 package" "$?" 0
os almalinux "rhel centos fedora" 10.1
_validate_package_for_system "$W/nftban-suse16-x86_64.rpm" >/dev/null; is "EL10 refuses the suse16 package" "$?" 1
_validate_package_for_system "$W/nftban-el10-x86_64.rpm" >/dev/null; is "EL10 accepts its own package" "$?" 0
is "EL10: package" "$(_get_distro_package_name)" "nftban-el10-x86_64.rpm"

# The package step of an update, with recording stand-ins for the package managers.
mkdir "$W/bin"
for c in zypper dnf rpm; do printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$c" "$W" > "$W/bin/$c"; chmod +x "$W/bin/$c"; done
_get_package_url() { echo "https://example.invalid/p.rpm"; }
_download_package() { : > "$2"; }
_remove_immutable_flags() { return 0; }
_update_same_version_installed() { return 0; }
_update_probe_inode() { echo 1; }
_update_reinstall_happened() { return 0; }
run() { : > "$W/calls"; ( PATH="$W/bin:$PATH"; _NFTBAN_UPDATE_FORCE="$1"; _update_via_rpm 1.243.0 ) >/dev/null 2>&1; echo "$?" > "$W/rc"; grep -v '^rpm -qp' "$W/calls" | sed -E 's#/[^ ]*/##'; }
os sles suse 16.1
is "SLES: update with zypper" "$(run 0)" "zypper --non-interactive install --allow-unsigned-rpm --oldpackage nftban-suse16-x86_64.rpm"
is "SLES: repair of the same version" "$(run 1)" "zypper --non-interactive install --allow-unsigned-rpm --oldpackage --force nftban-suse16-x86_64.rpm"
os almalinux "rhel centos fedora" 10.1
is "EL10: dnf as before" "$(run 0)" "dnf install -y nftban-el10-x86_64.rpm"
is "EL10: reinstall as before" "$(run 1)" "dnf reinstall -y nftban-el10-x86_64.rpm"
# SUSE's nftables.service has Conflicts=firewalld.service: its start would stop a running firewalld.
printf '#!/bin/bash\necho "$*" >> "%s/sc"\ncase "$*" in show*) cat "%s/conflicts" ;; is-active*firewalld*) [[ -e "%s/firewalld" ]] ;; is-active*) exit 3 ;; is-enabled*firewalld*) cat "%s/fwd_enabled" ;; is-enabled*nftables*) echo disabled ;; is-enabled*) echo enabled ;; esac\n' "$W" "$W" "$W" "$W" > "$W/bin/systemctl"; chmod +x "$W/bin/systemctl"
start() { : > "$W/sc"; ( IFS=$'\n\t'; PATH="$W/bin:$PATH"; # the IFS of the CLI
     source "$ROOT/cli/lib/nftban/lib/service_control.sh"; nftban_nftables_start ) >/dev/null 2>&1; echo "$? $(grep -c '^start nftables.service' "$W/sc")"; }
echo "shutdown.target firewalld.service" > "$W/conflicts"; : > "$W/firewalld"; : > "$W/tables"
is "SUSE, firewalld runs: nftables.service is not started" "$(start)" "1 0"
cn() { : > "$W/sc"; ( IFS=$'\n\t'; PATH="$W/bin:$PATH"; export NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTABLES_SERVICE=nftables.service; source "$ROOT/cli/lib/nftban/cli/cmd_nftables.sh"; _nftban_nftables_converge() { return 0; }; "$1" ) >/dev/null 2>&1; echo "$? $(grep -cE '^(start|enable) nftables' "$W/sc")"; }
printf '#!/bin/bash\ncat "%s/tables"\n' "$W" > "$W/bin/nft"; chmod +x "$W/bin/nft"; : > "$W/tables"
is "nftban nftables start is refused" "$(cn _nftban_nftables_cmd_start)" "1 0"
is "nftban nftables enable is refused" "$(cn _nftban_nftables_cmd_enable)" "1 0"
is "nftban nftables reload converges without the unit" "$(cn _nftban_nftables_cmd_reload)" "0 0"
rm "$W/firewalld"; echo "table ip nat" > "$W/tables"
is "rules of Docker are loaded: converge, but do not start the unit that clears them" "$(cn _nftban_nftables_cmd_start)" "0 0"; is "the same for the start function" "$(start)" "0 0"
: > "$W/tables"; is "nftban nftables start, firewalld stopped" "$(cn _nftban_nftables_cmd_start)" "0 1"
is "SUSE, firewalld stopped: it is started" "$(start)" "0 1"
echo "shutdown.target" > "$W/conflicts"; : > "$W/firewalld"; is "EL and Debian: as before" "$(start)" "0 1"
# At boot nftban-boot-content.service starts nftables.service on SUSE, only while NFTBan is on and no
# other firewall is enabled (an enabled nftables.service keeps firewalld from starting at boot).
boot() { : > "$W/sc"; echo "NFTBAN_ENABLED=\"$1\"" > "$W/services.conf"; ( PATH="$W/bin:$PATH"; 
    NFTBAN_SERVICES_CONF="$W/services.conf" NFTBAN_BOOT_STATE_DIR="$W/st" NFTBAN_BOOT_PROJECTION="$W/none" NFTBAN_VALIDATE="$W/none" bash "$ROOT/install/helpers/nftban-boot-early.sh" content ) >/dev/null 2>&1; grep -c '^start nftables.service' "$W/sc"; }
loader() { ( IFS=$'\n\t'; PATH="$W/bin:$PATH"; source "$ROOT/cli/lib/nftban/lib/service_control.sh"; nftban_rules_boot_loader ) 2>/dev/null; }
rm -f "$W/firewalld"; echo "shutdown.target firewalld.service" > "$W/conflicts"; echo disabled > "$W/fwd_enabled"
is "SUSE boot, NFTBan on" "$(boot true)" 1; is "SUSE boot: who loads the rules" "$(loader)" nftban-boot-content.service
is "SUSE boot, NFTBan off: firewalld is left free" "$(boot false)" 0
echo "table ip nat" > "$W/tables"; is "SUSE, the boot helper runs later, rules are loaded" "$(boot true)" 0; : > "$W/tables"
echo enabled > "$W/fwd_enabled"; is "SUSE boot, firewalld enabled" "$(boot true)" 0; is "SUSE boot, firewalld enabled: loader" "$(loader)" nftban-boot-content.service
# There the helper loads the boot projection itself, not the emergency rules that close the public services.
printf '#!/bin/bash\nif [[ "$1" == -f ]]; then cat >> "%s/loaded"; else cat "%s/tables"; fi\n' "$W" "$W" > "$W/bin/nft"
printf '#!/bin/bash\n[[ -s "%s/loaded" ]] || exit 10\n' "$W" > "$W/validate"; printf '#!/bin/bash\nexit 0\n' > "$W/core"; chmod +x "$W/validate" "$W/core"
mkdir -p "$W/wr" "$W/data"; echo "# projection" > "$W/proj.nft"; echo "# emergency" > "$W/emerg.nft"; rm -f "$W/loaded"
( PATH="$W/bin:$PATH"; echo 'NFTBAN_ENABLED="true"' > "$W/services.conf"; NFTBAN_SERVICES_CONF="$W/services.conf" NFTBAN_BOOT_STATE_DIR="$W/st" NFTBAN_BOOT_PROJECTION="$W/proj.nft" NFTBAN_BOOT_EMERGENCY="$W/emerg.nft" \
    NFTBAN_VALIDATE="$W/validate" NFTBAN_CORE="$W/core" NFTBAN_WRITERS_DIR="$W/wr" NFTBAN_DATA_DIR="$W/data" bash "$ROOT/install/helpers/nftban-boot-early.sh" content ) >/dev/null 2>&1
is "SUSE boot, firewalld enabled: the normal rules are loaded" "$(grep -c '^# projection' "$W/loaded") $(grep -c '^# emergency' "$W/loaded") $(grep -c '^outcome=content-loaded' "$W/st/boot-content.state")" "1 0 1"
printf '#!/bin/bash\ncat "%s/tables"\n' "$W" > "$W/bin/nft"
echo "shutdown.target" > "$W/conflicts"; is "EL and Debian boot: the unit is not touched" "$(boot true)" 0
echo "RESULT: $P passed, $F failed"
[[ $F -eq 0 && $P -ge 35 ]]
