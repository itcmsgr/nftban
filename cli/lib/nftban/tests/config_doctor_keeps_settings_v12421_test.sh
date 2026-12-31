#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242.1 config doctor --fix changes no setting
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="config_doctor_keeps_settings_v12421_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-30"
# meta:description="v1.242.1. The REAL nftban_cmd_config_doctor with --fix, --json, --brief and without an option runs on a temp configuration as uid 0 (the EUID test of the file is replaced in a copy). Local files hold a valid setting that the shipped file does not name, an explicit false, a setting equal to the default, an unknown one, a secret, export and indented forms and comments. Every local file stays byte-identical with the same owner, mode and time; --fix names the settings it kept with file and line and shows no secret value; the firewall rebuild on kernel drift is still called once. Hermetic: temp files and stubs."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,jq,sed,stat,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,sed,stat,sha256sum"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="config_doctor_keeps_settings_v12421_test"
# meta:ta.owner="core"
# meta:ta.module="config-doctor"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq required"; exit 1; }
E="$W/etc"; D="$E/conf.d"
mkdir -p "$W/bin" "$D/login" "$D/geoip"
printf '#!/bin/sh\necho "$*" >> "%s/calls"\n' "$W" > "$W/bin/nftban"; chmod 755 "$W/bin/nftban"
printf 'NFTBAN_ENABLED="true"\n' > "$E/nftban.conf"
printf 'LOGIN_ENABLED="true"\nLOGIN_MODE="auto"\n' > "$D/login/main.conf"
printf 'NFTBAN_ENABLED="true"\n' > "$D/services.conf"
printf 'NFTBAN_SMTP_HOST="mail.example.invalid"\n' > "$D/mail.conf"
printf '# decision of the administrator\nLOGIN_ENABLED="true"\n\nPIPELINE_ENABLED="true"\n' > "$D/login/main.conf.local"
printf '# no GeoIP here\nNFTBAN_GEOIP_ENABLED="false"\n' > "$D/services.conf.local"
printf 'export MY_UNKNOWN_KEY="1"\n  NFTBAN_ENABLED="true"\n' > "$E/nftban.conf.local"
printf 'NFTBAN_SMTP_PASS="s3cret-marker"\nNFTBAN_SMTP_HOST="mail.example.invalid"\n' > "$D/mail.conf.local"
# the same name in another local file: v1.242.0 deleted it there too
printf 'PIPELINE_ENABLED="false"\n' > "$D/geoip/main.conf.local"; printf 'GEOIP_PROVIDER="dbip"\n' > "$D/geoip/main.conf"
find "$E" -name '*.local' -exec touch -d '2026-06-05 12:00:00' {} +
state(){ find "$E" -type f | sort | while IFS= read -r f; do echo "$(sha256sum < "$f") $(stat -c '%a %u:%g %Y %n' "$f")"; done; find "$E" | wc -l; }
S="$L/core/nftban_config_doctor.sh"
sed 's/\$EUID/0/g' "$S" > "$W/doctor.sh"
# doc DRIFT ARGS...: the real command; gathering and the kernel parts are stubs, DRIFT=1 reports a missing module
doc(){
    local drift="$1"; shift; : > "$W/calls"
    env PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$E" DRIFT="$drift" bash -c '
        set -Eeuo pipefail
        source "$NFTBAN_LIB_DIR/core/nftban_config_schema.sh"; source "$1"; shift
        _doctor_gather_data(){ :; }; _doctor_core_integrity(){ :; }; _doctor_global_drift(){ :; }; _doctor_security_gaps(){ :; }
        _doctor_all_modules(){ [[ "$DRIFT" != 1 ]] || _doctor_finding "$_SEV_WARN" module_missing "a module is missing in the kernel" nft; }
        nftban_cmd_config_doctor "$@"' _ "$W/doctor.sh" "$@" > "$W/out" 2>&1
}
B="$(state)"
echo "== 1. --fix"
doc 0 --fix; o="$(cat "$W/out")"
is "every file is unchanged: content, mode, owner, time, number" "$(state)" "$B"
has "a valid setting that the shipped file does not name is kept and named" "$o" "KEPT: PIPELINE_ENABLED in $D/login/main.conf.local:4 (not in the shipped file)"
has "an explicit false is kept and named" "$o" "KEPT: NFTBAN_GEOIP_ENABLED in $D/services.conf.local:2 (not in the shipped file)"
has "a setting equal to the default is kept and named" "$o" "KEPT: LOGIN_ENABLED in $D/login/main.conf.local:2 (same as the default)"
has "the way to check them is named" "$o" "nftban config local doctor"
[[ "$o" == *s3cret-marker* ]] && no "a secret value is shown" || ok "no secret value is shown"
[[ "$o" == *"FIXED: removed"* || "$o" == *"not in schema"* ]] && no "an old text is left" || ok "nothing is called removed or not in schema"
is "without drift the firewall is not rebuilt" "$(cat "$W/calls")" ""
echo "== 2. --fix with kernel drift"
doc 1 --fix
is "the firewall rebuild is still called, once" "$(cat "$W/calls")" "firewall rebuild"
is "every file is unchanged" "$(state)" "$B"
echo "== 3. again, and the reading forms"
for a in "--fix" "--fix --brief" "--fix --module login" "--json" "--brief" ""; do
    IFS=' ' read -ra av <<< "$a"; doc 0 "${av[@]}"; is "config doctor $a: every file is unchanged" "$(state)" "$B"
done
echo "== 4. the file holds no other writer of settings"
is "no in-place edit in the code of the doctor" "$(grep -vE '^[[:space:]]*#' "$S" | grep -cE 'sed -i|nftban_config_kv_set|> *"?\$conf_local')" 0
echo "== 5. v1.243: the state of login and GeoBan, with the real module check"
# mod MODULE ELEMENTS: "<state> <status>" with nftband running and ELEMENTS addresses in the blacklist set
mod(){ env NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$E" bash -c '
        IFS=$'"'\\n\\t'"'; source "$1"; _doctor_config_val(){ [[ "$1" != LOGIN_ENABLED ]] || echo "$LOGINV"; }
        _doctor_nft_set_elements(){ echo "$N"; }; _doctor_nft_port_set_values(){ echo 22; }; _DOCTOR_SYSTEMD_UNITS="nftband.service loaded active running"
        N="$3"; _doctor_module_audit "$2" >/dev/null; jq -r "[.state,.status]|join(\" \")" <<< "${_DOCTOR_MODULE_RESULTS[$2]}"' _ "$W/doctor.sh" "$1" "$2" 2>&1; }
export LOGINV=true; is "login on, nftband runs" "$(mod login 0)" "EFFECTIVE ok"
export LOGINV=false; is "login off, nftband runs" "$(mod login 0)" "ORPHAN-ACTIVE warning"
mkdir -p "$D/geoban" "$E/geoban.d"; echo 'GEOBAN_ENABLED="true"' > "$D/geoban/main.conf"
is "GeoBan of a new installation: no error" "$(mod geoban 0)" "NO-COUNTRY ok"
is "GeoBan without a country: addresses of the feeds are not counted" "$(mod geoban 500)" "NO-COUNTRY ok"
: > "$E/geoban.d/50-ban-XX.conf"; is "a country is listed and loaded" "$(mod geoban 500)" "EFFECTIVE ok"
is "a country is listed, nothing is loaded" "$(mod geoban 0)" "MISSING error"
echo 'GEOBAN_ENABLED="false"' > "$D/geoban/main.conf.local"; is "GeoBan off" "$(mod geoban 500)" "DISABLED ok"
echo; echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
