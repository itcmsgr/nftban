#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rhel-distro-config-v1239"
# meta:type="test"
# meta:description="v1.239 RHEL-DISTRO-CONFIG. On RHEL 9.9 / 10.3 (os-release ID=rhel) every CLI, watchdog and maintenance call printed 'No configuration file found for rhel 9.9 / 10.3': no etc/nftban/distros/rhel-*.conf existed. Drives the REAL loader chain (nftban_distro_detect -> nftban_distro_find_config -> nftban_distro_parse_config via nftban_distro_init) against a fake os-release and the shipped distros directory, and asserts the rhel-N.conf profile is found, the diagnostic is absent, and every loaded value equals the rocky-N.conf profile except [distro] id/name/version_codename. A falsifier (ID=rhel VERSION_ID=11.0) proves the harness sees the diagnostic when no profile matches."
# meta:ta.id="rhel_distro_config_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="distro-config"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/lib/nftban_distro_config.sh,etc/nftban/distros/rhel-9.conf,etc/nftban/distros/rhel-10.conf,etc/nftban/distros/rocky-9.conf,etc/nftban/distros/rocky-10.conf"
# meta:inventory.binaries="bash,sed,sort,mktemp"
# meta:inventory.env_vars="NFTBAN_DISTRO_AUTO_INIT,NFTBAN_DISTRO_CONF_DIR,NFTBAN_DISTRO_CUSTOM_CONF"
# meta:inventory.config_files="etc/nftban/distros/*.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# HARNESS NOTE: nftban_distro_detect reads the literal path /etc/os-release. The
# probe re-declares that function from its own `declare -f` text with ONLY that
# path literal substituted (fake os-release), and refuses to run if the
# substitution did not happen. No other production code is altered.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PARSER="$ROOT/cli/lib/nftban/lib/nftban_distro_config.sh"
DISTROS="$ROOT/etc/nftban/distros"
P=0; F=0
ok(){ printf '  [PASS] %s\n' "$1"; P=$((P+1)); }
bad(){ printf '  [FAIL] %s\n' "$1"; F=$((F+1)); }

[[ -r "$PARSER" ]] || { echo "PRECONDITION: parser not readable: $PARSER"; exit 2; }
[[ -d "$DISTROS" ]] || { echo "PRECONDITION: distros dir missing: $DISTROS"; exit 2; }

WORK="$(mktemp -d)" || { echo "PRECONDITION: mktemp failed"; exit 2; }
trap 'rm -rf "$WORK"' EXIT

# Probe: real init chain on a fake os-release; prints RC/DETECT/FILE then a sorted dump.
cat > "$WORK/probe.sh" <<'PROBE'
set -uo pipefail
fake="$1"; parser="$2"
export NFTBAN_DISTRO_AUTO_INIT=false
# shellcheck disable=SC1090
source "$parser"
def="$(declare -f nftban_distro_detect)"
new="${def//\/etc\/os-release/$fake}"
[[ "$new" != "$def" && "$new" == *"$fake"* ]] || { echo "PRECONDITION: os-release path substitution failed"; exit 2; }
eval "$new"
if nftban_distro_init; then echo "RC=0"; else echo "RC=1"; fi
det="$(nftban_distro_detect)"; echo "DETECT=$det"
file="$(nftban_distro_find_config "$det" 2>/dev/null)" || file="none"; echo "FILE=${file##*/}"
dump(){ local -n a="$1"; local k; for k in "${!a[@]}"; do printf '%s.%s=%s\n' "$1" "$k" "${a[$k]}"; done; }
for arr in DISTRO_INFO DISTRO_PKGMGR DISTRO_PACKAGES DISTRO_SERVICES DISTRO_PATHS DISTRO_REPOSITORY DISTRO_FEATURES; do
    dump "$arr"
done | sort > "$3"
PROBE

# Reference: parse the rocky profile directly with the same parser.
cat > "$WORK/ref.sh" <<'REF'
set -uo pipefail
export NFTBAN_DISTRO_AUTO_INIT=false
# shellcheck disable=SC1090
source "$1"
nftban_distro_parse_config "$2"
dump(){ local -n a="$1"; local k; for k in "${!a[@]}"; do printf '%s.%s=%s\n' "$1" "$k" "${a[$k]}"; done; }
for arr in DISTRO_INFO DISTRO_PKGMGR DISTRO_PACKAGES DISTRO_SERVICES DISTRO_PATHS DISTRO_REPOSITORY DISTRO_FEATURES; do
    dump "$arr"
done | sort > "$3"
REF

line_of(){ local key="$1" text="$2" l; while IFS= read -r l; do [[ "$l" == "$key="* ]] && { printf '%s' "${l#*=}"; return 0; }; done <<<"$text"; printf '%s' "<absent>"; }
val_of(){ local key="$1" file="$2" l; while IFS= read -r l; do [[ "$l" == "$key="* ]] && { printf '%s' "${l#*=}"; return 0; }; done < "$file"; printf '%s' "<absent>"; }

run_case() {
    local version="$1" major="$2" rocky="$3"
    echo "=== ID=rhel VERSION_ID=$version -> expect rhel-$major.conf (values mirror $rocky) ==="
    local fake="$WORK/os-release-$version"
    printf 'NAME="Red Hat Enterprise Linux"\nID="rhel"\nID_LIKE="fedora"\nVERSION_ID="%s"\n' "$version" > "$fake"
    local out err rc
    out="$(NFTBAN_DISTRO_CONF_DIR="$DISTROS" NFTBAN_DISTRO_CUSTOM_CONF="$WORK/no-custom.conf" \
        bash "$WORK/probe.sh" "$fake" "$PARSER" "$WORK/got-$major" 2>"$WORK/err-$major")"; rc=$?
    err="$(cat "$WORK/err-$major")"
    [[ "$rc" -eq 0 ]] || { bad "probe rc=$rc (${out//$'\n'/ | })"; return; }
    [[ "$(line_of RC "$out")" == "0" ]] && ok "nftban_distro_init rc=0" || bad "nftban_distro_init failed"
    [[ "$err" != *"No configuration file found"* ]] && ok "no 'No configuration file found' diagnostic" \
        || bad "diagnostic present: ${err%%$'\n'*}"
    [[ "$(line_of DETECT "$out")" == "rhel:$version" ]] && ok "detect = rhel:$version" || bad "detect = $(line_of DETECT "$out")"
    [[ "$(line_of FILE "$out")" == "rhel-$major.conf" ]] && ok "config = rhel-$major.conf" || bad "config = $(line_of FILE "$out")"

    local got="$WORK/got-$major"
    [[ "$(val_of DISTRO_INFO.id "$got")" == "rhel" ]] && ok "[distro] id = rhel" || bad "[distro] id = $(val_of DISTRO_INFO.id "$got")"
    [[ "$(val_of DISTRO_INFO.version "$got")" == "$major" ]] && ok "[distro] version = $major" || bad "[distro] version = $(val_of DISTRO_INFO.version "$got")"
    [[ "$(val_of DISTRO_INFO.family "$got")" == "rhel" ]] && ok "[distro] family = rhel" || bad "[distro] family"
    [[ "$(val_of DISTRO_PATHS.auth_log "$got")" == "/var/log/secure" ]] && ok "auth_log = /var/log/secure" || bad "auth_log = $(val_of DISTRO_PATHS.auth_log "$got")"
    [[ "$(val_of DISTRO_PATHS.nftables_conf "$got")" == "/etc/sysconfig/nftables.conf" ]] && ok "nftables_conf = /etc/sysconfig/nftables.conf" || bad "nftables_conf"
    [[ "$(val_of DISTRO_SERVICES.cron "$got")" == "crond" ]] && ok "services.cron = crond" || bad "services.cron"
    [[ "$(val_of DISTRO_PKGMGR.install_cmd "$got")" == "dnf install -y" ]] && ok "install_cmd = dnf install -y" || bad "install_cmd"
    if [[ "$major" == "10" ]]; then
        [[ "$(val_of DISTRO_SERVICES.sshd_session "$got")" == "sshd-session" ]] && ok "services.sshd_session = sshd-session (EL10)" || bad "services.sshd_session"
    fi

    # Parity with the downstream profile: everything except [distro] id/name/version_codename.
    bash "$WORK/ref.sh" "$PARSER" "$DISTROS/$rocky" "$WORK/ref-$major" 2>/dev/null || { bad "reference parse of $rocky failed"; return; }
    local a b
    a="$(sed -E '/^DISTRO_INFO\.(id|name|version_codename)=/d' "$got")"
    b="$(sed -E '/^DISTRO_INFO\.(id|name|version_codename)=/d' "$WORK/ref-$major")"
    local n; n="$(printf '%s\n' "$a" | wc -l)"
    if [[ "$a" == "$b" && "$n" -ge 60 ]]; then ok "all $n other loaded values identical to $rocky"
    else bad "loaded values differ from $rocky (or population $n < 60)"; fi
}

run_case "9.9" "9" "rocky-9.conf"
run_case "10.3" "10" "rocky-10.conf"

echo "=== FALSIFIER: ID=rhel VERSION_ID=11.0 (no profile) -> diagnostic must be seen ==="
printf 'ID="rhel"\nVERSION_ID="11.0"\n' > "$WORK/os-release-11"
NFTBAN_DISTRO_CONF_DIR="$DISTROS" NFTBAN_DISTRO_CUSTOM_CONF="$WORK/no-custom.conf" \
    bash "$WORK/probe.sh" "$WORK/os-release-11" "$PARSER" "$WORK/got-11" >"$WORK/out-11" 2>"$WORK/err-11"
err11="$(cat "$WORK/err-11")"
[[ "$err11" == *"No configuration file found for rhel 11.0"* ]] && ok "harness detects the diagnostic when no rhel profile matches" \
    || bad "falsifier did not surface the diagnostic — harness cannot see the defect"

echo ""
echo "RESULT: PASS=$P FAIL=$F"
[[ "$F" -eq 0 && "$P" -gt 0 ]]
