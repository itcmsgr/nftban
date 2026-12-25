#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - a saved setting reads back unchanged, or is refused
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="config_values_plain_data_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="B1-001. config set, zabbix, rbl critical, firewall logs, connector, port allow and the shared key/value writer store free text so that it reads back identical and as plain data, or refuse it with a message and a non-zero exit code before the file is touched. The other settings in the file stay in effect. Recorded systemctl, nft and chgrp; temporary directories only."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_config.sh,cli/lib/nftban/lib/nftban_config_kv.sh,cli/lib/nftban/cli/cmd_config.sh,cli/lib/nftban/cli/cmd_zabbix.sh,cli/lib/nftban/cli/cmd_geoip.sh,cli/lib/nftban/cli/cmd_rbl.sh,cli/lib/nftban/cli/cmd_firewall_logs.sh,cli/lib/nftban/cli/cmd_connector.sh,cli/lib/nftban/cli/cmd_port.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="config_values_plain_data_v1242_test"
# meta:ta.owner="core"
# meta:ta.module="config"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="120"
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
# A locale that is not installed prints a warning in every program: use C then.
[[ -z "$(bash -c : 2>&1)" ]] || export LC_ALL=C
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

mkdir -p "$SB/bin" "$SB/etc/conf.d/geoip" "$SB/etc/conf.d/rbl" "$SB/run"; E="$SB/etc"
for c in systemctl nft chgrp nc curl; do printf '#!/bin/sh\nexit 0\n' > "$SB/bin/$c"; chmod 755 "$SB/bin/$c"; done
: > "$E/nftban.conf"; cp "$REPO/etc/nftban/conf.d/zabbix.conf" "$E/conf.d/"
# A copy in which the root check passes for a normal user (every version under test).
cp -r "$LIB" "$SB/lib"; sed -i 's/\[\[ \$EUID -ne 0 \]\]/[[ 0 -ne 0 ]]/' "$SB/lib/cli/cmd_rbl.sh" "$SB/lib/cli/cmd_firewall_logs.sh" "$SB/lib/cli/cmd_port.sh"
run(){ # <file> <function> <args>
    PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$E" NFTBAN_CONFD_DIR="$E/conf.d" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LOG_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/$1" >/dev/null 2>&1; set +eu; shift; "$@"' _ "$@" > "$SB/out" 2>&1 < /dev/null; }
# load <file> <key>...: the values, one per line, as every nftban command loads an override file
load(){ NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/none" bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; set +eu; _source_local "$1"; shift; for k in "$@"; do printf "%s\n" "${!k-UNSET}"; done' _ "$@" 2>&1; }
# trim <file> <key>: the value as the readers in nftband take it (text without its outer quotation marks)
trim(){ local l; l=$(grep "^$2=" "$1" | tail -1); l="${l#*=}"; l="${l#[\"\']}"; printf '%s' "${l%[\"\']}"; }

TAB=$'\t'; NL=$'\n'
STORED=('plain-1' 'two words' '' 'a#b #c' 'a|b&c;d' 'cost $5' 'plain $(date) text' 'a`b' 'a"b' 'dir\name' 'end\' "it's" 'host/path?x=1&y=2' 'Ελλάδα' '50%' 'a=b')
REFUSED=("one${NL}two" "one${TAB}two" '"quoted"' "'quoted'" "it's \$5" "it's \"x\"" "it's \\")

L="$E/nftban.conf.local"
echo "== config set"
for v in "${STORED[@]}"; do
    printf '# mine\nMY_FIRST="1"\n# --- WATCHDOG Configuration ---\nMY_NOTE="old"\nMY_LAST="2"\n' > "$L"
    run cmd_config.sh nftban_cmd_config set watchdog "MY_NOTE=$v"; rc=$?
    eq "$rc|$(load "$L" MY_FIRST MY_NOTE MY_LAST | tr '\n' '~')" "0|1~$v~2~" "stored and read back by the shell: [$v]"
    eq "$(trim "$L" MY_NOTE)" "$v" "the same text for the readers in nftband: [$v]"
    eq "$(run cmd_config.sh nftban_config_get_overrides watchdog; jq -r .MY_NOTE "$SB/out" 2>&1)" "$v" "the same value in config overrides: [$v]"
done
for v in "${REFUSED[@]}"; do
    printf 'MY_FIRST="1"\n# --- WATCHDOG Configuration ---\nMY_NOTE="old"\n' > "$L"; before=$(cat "$L")
    run cmd_config.sh nftban_cmd_config set watchdog "MY_NOTE=$v"; rc=$?
    eq "$((rc != 0))|$(cat "$L")|$(grep -c 'nothing was changed' "$SB/out")" "1|$before|1" "refused, file unchanged, reason shown: [$(printf %q "$v")]"
done
rm -f "$L"; run cmd_config.sh nftban_cmd_config set watchdog "MY_NOTE=one${NL}two"; [[ ! -e "$L" ]]; eq $? 0 "refused: no file is created"
printf 'MY_FIRST="1\n# --- WATCHDOG Configuration ---\n' > "$L"; before=$(cat "$L")
run cmd_config.sh nftban_cmd_config set watchdog MY_NOTE=x; rc=$?; eq "$((rc != 0))|$(cat "$L")" "1|$before" "a file that the shell cannot read: not reported as saved, unchanged"
printf 'MY_FIRST="1"\n# --- WATCHDOG Configuration ---\nMY_LAST="2"' > "$L"
run cmd_config.sh nftban_cmd_config set watchdog MY_NOTE=x; eq "$(load "$L" MY_FIRST MY_NOTE MY_LAST | tr '\n' '~')" "1~x~2~" "a last line without a line end is kept"
eq "$(find "$E" -maxdepth 1 -name '*.tmp*' | wc -l)" 0 "no temporary file is left"

echo "== config set of a password, geoip set-key"
v="p'a\"s\$s\\w"; : > "$L"; run cmd_config.sh nftban_cmd_config set mail "NFTBAN_SMTP_PASS=$v"; eq "$?|$(load "$L" NFTBAN_SMTP_PASS)|$(grep -cF "$v" "$SB/out")" "0|$v|0" "a password with every special character is stored and not printed"
g="$E/conf.d/geoip/main.conf.local"; run cmd_geoip.sh nftban_geoip_cmd_config set-key "$v"; eq "$?|$(load "$g" GEOIP_MAXMIND_LICENSE_KEY)" "0|$v" "geoip set-key: read back unchanged"
printf 'GEOIP_DB_SOURCE="dbip"\n' > "$g"; chmod 640 "$g"; run cmd_geoip.sh nftban_geoip_cmd_config set-key "one${NL}two"; rc=$?
eq "$((rc != 0))|$(cat "$g")|$(stat -c %a "$g")" '1|GEOIP_DB_SOURCE="dbip"|640' "geoip set-key: a key with a line break is refused, file and mode unchanged"

echo "== zabbix"
z="$E/conf.d/zabbix.conf.local"
for v in 'cost $5' 'a"b' 'a|b&c' 'dir\name' 'end\'; do
    printf '# mine\nMY_FIRST="1"\nNFTBAN_ZABBIX_HOSTNAME="old"\nMY_LAST="2"\n' > "$z"
    run cmd_zabbix.sh _cmd_zabbix_config set HOSTNAME "$v"; eq "$?|$(load "$z" MY_FIRST NFTBAN_ZABBIX_HOSTNAME MY_LAST | tr '\n' '~')" "0|1~$v~2~" "zabbix config set: read back unchanged: [$v]"
done
before=$(cat "$z"); run cmd_zabbix.sh _cmd_zabbix_config set HOSTNAME "one${NL}two"; rc=$?; eq "$((rc != 0))|$(cat "$z")" "1|$before" "zabbix config set: refused, file unchanged"
run cmd_zabbix.sh _cmd_zabbix_config set 'BAD KEY' x; rc=$?; eq "$((rc != 0))|$(cat "$z")" "1|$before" "zabbix config set: a wrong key name is refused, file unchanged"
run cmd_zabbix.sh _cmd_zabbix_targets add site --server host.example --filter "one${NL}two"; rc=$?; eq "$((rc != 0))|$(cat "$z")" "1|$before" "zabbix targets add: one refused value, nothing is written"
run cmd_zabbix.sh _cmd_zabbix_setup --non-interactive --server host.example --hostname "one${NL}two"; rc=$?; eq "$((rc != 0))|$(cat "$z")" "1|$before" "zabbix setup: one refused value, nothing is written"
printf 'NFTBAN_ZABBIX_ENABLED="false"\nNFTBAN_ZABBIX_ENABLED="false"\n' > "$z"; run cmd_zabbix.sh _cmd_zabbix_config set ENABLED true; eq "$?|$(grep -c true "$z")" "0|2" "a key written twice gets the value in both lines, as before"

echo "== other writers"
r="$E/conf.d/rbl/main.conf.local"; printf 'MY_FIRST="1"\nNFTBAN_RBL_CRITICAL_IPS=""\n' > "$r"; before=$(cat "$r")
run cmd_rbl.sh nftban_cmd_rbl_critical add 45.33.32.51 'a"b'; rc=$?; eq "$((rc != 0))|$(cat "$r")" "1|$before" "rbl critical add: a tag with a quotation mark is refused"
run cmd_rbl.sh nftban_cmd_rbl_critical add 45.33.32.51 mail; eq "$?|$(load "$r" MY_FIRST NFTBAN_RBL_CRITICAL_IPS | tr '\n' '~')" "0|1~45.33.32.51:mail~" "rbl critical add: a normal tag is stored"
run cmd_firewall_logs.sh _fwlog_enable --reason 'a"b'; rc=$?; [[ ! -e "$E/conf.d/fwlog.conf" ]]; eq "$((rc != 0))|$?" "1|0" "firewall logs enable: a reason that is no name is refused, no file"
run cmd_connector.sh _cmd_connector_add 'a"b' --type file --path /tmp/x; rc=$?; eq "$((rc != 0))|$(find "$E/connectors" -type f 2>/dev/null | wc -l)" "1|0" "connector add: a name with a quotation mark is refused, no file"
run cmd_connector.sh _cmd_connector_add ok --type file --path "/tmp/x${NL}y"; rc=$?; eq "$((rc != 0))|$(find "$E/connectors" -type f 2>/dev/null | wc -l)" "1|0" "connector add: a value with a line break is refused, no file"
run cmd_connector.sh _cmd_connector_add ok --type file --path '/tmp/x $5'; eq "$?|$(load "$E/connectors/ok.conf" CONNECTOR_FILE_PATH)" '0|/tmp/x $5' "connector add: a normal value is stored"
run cmd_port.sh nftban_port_allow_add 3306 from 198.51.100.7 --comment 'a|b'; rc=$?; eq "$((rc != 0))|$(cat "$SB"/etc/access.d/* 2>/dev/null | wc -l)|$(grep -c 'Nothing was changed' "$SB/out")" "1|0|1" "port allow add: a comment with a field separator is refused, no entry"

w="$SB/watchlist"; : > "$w"
run ../core/nftban_rbl.sh eval 'NFTBAN_RBL_WATCHLIST_FILE='"$w"'; nftban_rbl_watchlist_add 45.33.32.51 note "mail|web"'; rc=$?; eq "$((rc != 0))|$(cat "$w")" "1|" "rbl watchlist add: a tag with a field separator is refused, no entry"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
