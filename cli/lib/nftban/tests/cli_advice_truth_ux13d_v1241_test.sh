#!/usr/bin/env bash
# =============================================================================
# NFTBan - CLI advice names commands that exist, with the real privilege and scope
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli-advice-truth-ux13d-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="cli_advice_truth_ux13d_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-advice"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="v1.241 UX-13d whole-CLI advice inventory. F1: advice named commands that the dispatcher does not have: 'nftban geoban block' (the verb is 'ban'), 'nftban suricata iface list' / 'suricata profile' / 'suricata rules update' (nftban suricata has only status and help since v1.228.2), 'nftban setup suricata' (no such setup target), 'nftban firewall repair-conflicts' (ghost tables are removed by 'health conflicts --fix', which also disables the listed firewalls). Each arm asserts the wrong command is gone from executable lines of the changed files AND that the replacement command really has a dispatch arm, so a later rename fails here too. F2: no sudo hints (polkit model): installer --repair and unit enable say 'as root', start of a polkit-allowlisted unit is the operator's. F3: no bare 'nftban health fix' (target all also disables other firewalls): each line names the narrow target, and the targets are asserted to exist. F4: the readiness pointer that offers 'firewall rebuild' names what the rebuild removes. F6: 'firewall rebuild' is not advised where it cannot fix the cause (installer verdict: points to the state-accurate install-transaction block of 'nftban status'; blocked listener: 'port add ... in'), and the rebuild help no longer claims it preserves every IP. F7: argument syntax: no 'profile enable' (no such verb; 'nftban wizard'), 'port add' advice carries the required direction, 'geoban ban' not 'geoban add', 'geoip update' not 'geoip download'. F8: runs the real nftban_cmd_setup with 'nftban' stubbed: no safety promise, a failed enable is reported as failed, every printed two-word command is dispatched. The matching lines of cmd_status.sh and cmd_login.sh are not covered here (other lanes)."
# meta:inventory.files="cli/lib/nftban/cli/cmd_selftest.sh,cli/lib/nftban/cli/cmd_system.sh,cli/lib/nftban/core/nftban_portscan.sh,cli/lib/nftban/core/nftban_watchdog_checks.sh,cli/lib/nftban/core/nftban_health_checks_services.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/cli/cmd_geoban.sh,cli/lib/nftban/cli/cmd_suricata.sh,cli/lib/nftban/cli/cmd_health_analysis.sh,cli/lib/nftban/lib/nftban_pipeline_validation.sh,cli/lib/nftban/core/nftban_geoip_download.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/cli/cmd_version.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/core/nftban_report_port.sh,cli/lib/nftban/cli/cmd_setup.sh,cli/lib/nftban/cli/cmd_search.sh,cli/lib/nftban/core/nftban_report_services.sh,cli/lib/nftban/cli/cmd_profile.sh,cli/lib/nftban/cli/cmd_geoip.sh,cli/lib/nftban/cli/cmd_port.sh,commands.registry.yml,packaging/polkit-1/rules.d/10-nftban-systemd.rules"
# meta:inventory.binaries="bash,grep,sed"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
L="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
echo "=== cli_advice_truth_ux13d_v1241 ==="

# Executable lines only (comments may quote the old wording to explain the change).
code(){ sed 's/^[[:space:]]*#.*$//' "$1"; }
# absent <label> <fixed-string> <file...>
absent(){
    local label="$1" s="$2"; shift 2
    local f hits=""
    for f in "$@"; do
        [[ -f "$f" ]] || { no "$label" "missing subject file $f"; return; }
        if code "$f" | grep -F -- "$s" >/dev/null; then hits+="${f#"$ROOT"/} "; fi
    done
    [[ -z "$hits" ]] && ok "$label" || no "$label" "'$s' still in: $hits"
}
# arm <label> <file> <ERE for a case arm>
arm(){ grep -E -- "$3" "$2" >/dev/null && ok "$1" || no "$1" "no dispatch arm /$3/ in ${2#"$ROOT"/}"; }

echo "--- F1. advice names only commands that exist ---"
absent "F1a no 'nftban geoban block' advice" "nftban geoban block" "$L/cli/cmd_selftest.sh"
arm    "F1b the replacement 'geoban ban' is dispatched" "$L/cli/cmd_geoban.sh" '^[[:space:]]+(\(?|[a-z|-]*\|)ban(\||\))'
absent "F1c no 'nftban suricata iface' advice" "nftban suricata iface" "$L/core/nftban_health_checks_services.sh"
absent "F1d no 'nftban suricata profile' advice" "nftban suricata profile" "$L/core/nftban_health_checks_services.sh"
absent "F1e no 'nftban suricata rules update' advice" "Run 'nftban suricata rules" "$L/core/nftban_watchdog_checks.sh"
if grep -E '^[[:space:]]+(iface|profile|rules)[|)]' "$L/cli/cmd_suricata.sh" >/dev/null; then
    no "F1f contract: nftban suricata gained iface/profile/rules — re-check F1c-F1e"
else
    ok "F1f contract: nftban suricata still has no iface/profile/rules verb"
fi
absent "F1g no 'nftban setup suricata' advice" "nftban setup suricata" "$L/cli/cmd_system.sh" "$L/core/nftban_portscan.sh"
absent "F1h no 'nftban firewall repair-conflicts' advice" "firewall repair-conflicts" "$L/core/nftban_firewall_conflicts.sh"
if code "$L/core/nftban_firewall_conflicts.sh" | grep -F "nftban health conflicts --fix (also disables the conflicting firewalls it lists" >/dev/null; then
    ok "F1i ghost-table advice names 'health conflicts --fix' AND its consequence"
else
    no "F1i ghost-table advice lacks the command or its consequence"
fi

echo "--- F2. privilege: polkit operator vs root, never sudo ---"
F2_FILES=("$L/lib/nftban_pipeline_validation.sh" "$L/core/nftban_geoip_download.sh" "$L/cli/cmd_firewall.sh"
          "$L/lib/service_control.sh" "$L/cli/cmd_version.sh")
absent "F2a no 'sudo systemctl' advice" "sudo systemctl" "${F2_FILES[@]}"
absent "F2b no 'sudo …nftban-installer' advice" "sudo NFTBAN_TAKEOVER" "${F2_FILES[@]}"
absent "F2c no 'sudo /usr/lib/nftban/bin/nftban-installer' advice" "sudo /usr/lib/nftban/bin/nftban-installer" "${F2_FILES[@]}"
absent "F2d no '| sudo bash' install advice" "| sudo bash" "${F2_FILES[@]}"
# Row 1279: get.nftban.com does not resolve; the update advice names the real paths.
absent "F2g no 'get.nftban.com' install endpoint in update advice" "get.nftban.com" "$L/cli/cmd_version.sh"
arm    "F2h the advised 'nftban update' is dispatched" "$ROOT/cli/sbin/nftban" '^[[:space:]]+update\)'
if code "$L/lib/nftban_pipeline_validation.sh" | grep -F 'Enable unified exporter timer (as root)' >/dev/null \
   && code "$L/lib/nftban_pipeline_validation.sh" | grep -F 'Trigger immediate collection (allowed for the nftban group)' >/dev/null; then
    ok "F2e enable is 'as root', start of an allowlisted unit is the operator's"
else
    no "F2e pipeline advice does not separate enable (root) from start (operator)"
fi
POLKIT="$ROOT/packaging/polkit-1/rules.d/10-nftban-systemd.rules"
if awk '/var allowedUnits/,/\];/' "$POLKIT" | grep -F '"nftban-unified-exporter.service"' >/dev/null; then
    ok "F2f contract: nftban-unified-exporter.service is polkit-allowlisted (F2e operator wording valid)"
else
    no "F2f exporter service left the polkit allowlist: F2e wording is now wrong"
fi

echo "--- F3. no bare 'nftban health fix' (target all also disables other firewalls) ---"
absent "F3c install-incomplete advice is per kind" 'echo "  nftban health fix"' "$L/core/nftban_health.sh"
absent "F3d NOT PROTECTED advice is per part" "Run 'nftban health fix' to attempt repair" "$L/lib/service_control.sh"
for t in services directories; do
    if awk '/case "\$what" in/,/esac/' "$L/cli/cmd_health_core.sh" | grep -E "^[[:space:]]+${t}\)" >/dev/null; then
        ok "F3e contract: 'health fix $t' is a real target"
    else
        no "F3e 'health fix $t' is not a target in cmd_health_core.sh"
    fi
done

echo "--- F4. rebuild advice names its consequence ---"
if code "$L/core/nftban_output.sh" | grep -F 'clear: nftban firewall rebuild — recreates the nftban tables; rules added to them outside NFTBan are removed' >/dev/null; then
    ok "F4a readiness pointer names what the rebuild removes"
else
    no "F4a readiness pointer offers a rebuild without its consequence"
fi

echo "--- F5. 'health conflicts --fix' advice names what it disables ---"
absent "F5a preflight names the consequence" 'Fix: nftban health conflicts --fix"' "$L/cli/cmd_preflight.sh"
absent "F5b iptables-service fix names the consequence" 'nftban health conflicts --fix")' "$L/core/nftban_firewall_conflicts.sh"

echo "--- F6. 'firewall rebuild' is advised only where it fixes the cause ---"
# A rebuild never rewrites install_state, so it cannot clear the installer verdict.
absent "F6a installer-verdict FAIL does not advise a rebuild" "Recover with: nftban firewall rebuild" "$L/cli/cmd_update.sh"
if code "$L/cli/cmd_update.sh" | grep -F "'nftban status' shows the recovery for this state ('Install transaction' block)" >/dev/null; then
    ok "F6b installer-verdict FAIL points to the state-accurate recovery block"
else
    no "F6b installer-verdict FAIL does not point to the state-accurate recovery block"
fi
if grep -E '^[[:space:]]+_status_section_install_transaction$' "$L/cli/cmd_status.sh" >/dev/null \
   && grep -F 'nftban_render_install_transaction_truth "$(_status_install_state_file)"' "$L/cli/cmd_status.sh" >/dev/null; then
    ok "F6c contract: 'nftban status' renders the install-transaction recovery block"
else
    no "F6c 'nftban status' no longer renders the INSTALL TRANSACTION block: F6b advice is now wrong"
fi
# A rebuild drops runtime-only whitelist entries; it does not preserve every IP.
absent "F6d rebuild see-also does not claim '(preserves IPs)'" "Rebuild schema (preserves IPs)" "$L/cli/cmd_firewall.sh"
absent "F6e rebuild help does not claim it preserves IP data" "from scratch while preserving IP data" "$L/cli/cmd_firewall.sh"
absent "F6h rebuild help does not claim it removes every other table" "Removes rogue tables (non-NFTBan tables)" "$L/cli/cmd_firewall.sh"
if grep -F '"$TC_OPERATOR_SAFETY")' "$L/cli/cmd_firewall.sh" >/dev/null && grep -F '"$TC_CONTENT_EMPTY")' "$L/cli/cmd_firewall.sh" >/dev/null; then
    ok "F6i contract: the rebuild deletes a foreign table only when it is a known empty leftover"
else
    no "F6i the table classification of the rebuild changed: re-check the help text"
fi
# A rebuild never opens a port nobody configured.
absent "F6f blocked-listener warning does not advise a rebuild" "If not: nftban firewall rebuild" "$L/core/nftban_report_port.sh"
if code "$L/core/nftban_report_port.sh" | grep -F 'If not, open it (as root): nftban port add <port> <tcp|udp|both> in' >/dev/null; then
    ok "F6g blocked-listener warning names 'port add' with a direction"
else
    no "F6g blocked-listener warning does not name 'port add <port> <proto> in'"
fi

echo "--- F7. argument syntax of advised commands ---"
absent "F7a no 'nftban profile enable' advice" "nftban profile enable" "$L/cli/cmd_setup.sh"
if grep -E '^[[:space:]]+([a-z|-]*\|)?enable(\||\))' "$L/cli/cmd_profile.sh" >/dev/null; then
    no "F7b contract: nftban profile gained 'enable' — re-check F7a"
else
    ok "F7b contract: nftban profile still has no 'enable' verb"
fi
if [[ -f "$L/cli/cmd_wizard.sh" ]] && grep -E '^wizard:' "$ROOT/commands.registry.yml" >/dev/null; then
    ok "F7c the advised 'nftban wizard' exists"
else
    no "F7c 'nftban wizard' is not a registered command"
fi
# 'port add' takes <port> <protocol> <direction>; two-argument advice fails with "All arguments required".
for f in "$L/cli/cmd_setup.sh" "$L/cli/cmd_search.sh"; do
    if code "$f" | grep -E 'nftban port add [^ ]+ (tcp|udp|both)[[:space:]]+(\(|#)' >/dev/null; then
        no "F7d 'port add' advice without a direction in ${f#"$ROOT"/}"
    else
        ok "F7d 'port add' advice carries a direction in ${f#"$ROOT"/}"
    fi
done
if grep -F 'Usage: nftban port add <port> <protocol> <direction>' "$L/cli/cmd_port.sh" >/dev/null; then
    ok "F7e contract: 'port add' still requires a direction"
else
    no "F7e 'port add' usage changed: re-check F6g/F7d"
fi
absent "F7g no 'nftban geoip download' advice" "run: nftban geoip download" "$L/core/nftban_report_services.sh"
arm    "F7h the advised 'geoip update' is dispatched" "$L/cli/cmd_geoip.sh" '^[[:space:]]+update\)'
if grep -E '^[[:space:]]+([a-z|-]*\|)?download(\||\))' "$L/cli/cmd_geoip.sh" >/dev/null; then
    no "F7i contract: nftban geoip gained 'download' — re-check F7g"
else
    ok "F7i contract: nftban geoip still has no 'download' verb"
fi

echo "--- F12. the last old texts that named install.sh, sudo or a missing verb (v1.242 OLD-ADVICE-TEXTS) ---"
absent "F12a missing-binary error does not send to install.sh" "./install.sh" "$L/lib/cmd_common.sh"
absent "F12b missing-timer log line does not send to install.sh" "install.sh" "$L/helpers/autoheal.sh"
absent "F12c exporter lock error does not advise sudo" "sudo " "$L/exporters/nftban_unified_exporter_helpers.sh"
absent "F12d GeoIP help does not name 'nftban geoip download'" "nftban geoip download" "$L/core/nftban_geoip_download.sh"
MISSING_BIN="$(NFTBAN_LIB_DIR="$L" bash -c 'source "$1/lib/cmd_common.sh"; cmd_require_binary /nonexistent/nftban-core nftban-core false' _ "$L" 2>&1 || true)"
if [[ "$MISSING_BIN" == *"dnf reinstall nftban-core"* && "$MISSING_BIN" == *"apt install --reinstall nftban-core"* ]]; then
    ok "F12e the printed error names the package reinstall for both families"
else
    no "F12e the printed error lacks the package reinstall" "$MISSING_BIN"
fi
if grep -E '^(Name|Package):[[:space:]]+(nftban-core|%\{name\})' "$ROOT/packaging/build_nftban.sh" >/dev/null || grep -F 'nftban-core_${PKG_VERSION}' "$ROOT/packaging/build_nftban.sh" >/dev/null; then
    ok "F12f contract: the package is named nftban-core"
else
    no "F12f the package name changed: re-check F12e"
fi

echo "--- F8. the last screen of 'nftban setup' (the real function, 'nftban' stubbed) ---"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"
cat > "$W/bin/nftban" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == enable ]] && exit "${STUB_ENABLE_RC:-0}"
exit 0
STUB
chmod 0755 "$W/bin/nftban"
# setup_screen <rc of nftban enable> <answer to "Enable now?">
setup_screen(){
    printf 'y\n\n%s\n' "$2" | STUB_ENABLE_RC="$1" PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$L" \
        bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_setup.sh"; nftban_cmd_setup' 2>&1
}
OK_SCREEN="$(setup_screen 0 y)"; BAD_SCREEN="$(setup_screen 1 y)"; SKIP_SCREEN="$(setup_screen 0 n)"
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1" "missing: $3"; fi; }
hasnt(){ if [[ "$2" != *"$3"* ]]; then ok "$1"; else no "$1" "still printed: $3"; fi; }
has   "F8a the enabled screen points to 'nftban status'" "$OK_SCREEN" "NFTBan is enabled. To see what is in force now:"
for s in "now PROTECTED" "You're safe" "can't break in" "sleep well"; do
    hasnt "F8b no safety promise after a successful enable: '$s'" "$OK_SCREEN" "$s"
    hasnt "F8c no safety promise after a FAILED enable: '$s'" "$BAD_SCREEN" "$s"
done
has   "F8d a failed enable is reported as failed" "$BAD_SCREEN" "'nftban enable' did not finish"
hasnt "F8e a failed enable does not say enabled" "$BAD_SCREEN" "NFTBan is enabled."
has   "F8f a skipped enable says so" "$SKIP_SCREEN" "this setup did not enable it"
hasnt "F8g the documentation line names no path the package does not ship" "$OK_SCREEN" "/usr/share/nftban/docs"
# Every two-word command on the final screen must have a dispatch arm in its own handler.
n=0
while IFS=' ' read -r _ verb sub; do
    n=$((n + 1))
    if [[ -f "$L/cli/cmd_$verb.sh" ]] && grep -E "^[[:space:]]+([a-z|-]+\\|)?$sub(\\||\\))" "$L/cli/cmd_$verb.sh" >/dev/null; then
        ok "F8h 'nftban $verb $sub' is dispatched"
    else
        no "F8h 'nftban $verb $sub' is printed but has no dispatch arm"
    fi
done < <(printf '%s\n' "${OK_SCREEN##*Setup }" | grep -oE 'nftban (profile|port|geoban|login|portscan|feeds|firewall) [a-z][a-z-]*' | sort -u)
[[ "$n" -ge 5 ]] && ok "F8i the final screen was read ($n two-word commands)" || no "F8i only $n commands found on the final screen"

echo "--- F9. nftban wizard: catalogue feed names, a failed feed is shown ---"
WIZ="$L/cli/cmd_wizard.sh"; CAT="$ROOT/install/config/feeds.conf"
names="$(code "$WIZ" | grep -oE '(feeds enable|_wizard_enable_feed|feeds_suggest=.*[",} ])[ ]*[A-Z][A-Z0-9_]{3,}' | grep -oE '[A-Z][A-Z0-9_]{3,}$' | sort -u)"
[[ "$(grep -c . <<<"$names")" -ge 2 ]] && ok "F9a feed names found in the wizard" || no "F9a feed names found in the wizard" "$names"
while IFS= read -r nm; do
    grep -E "^FEED_${nm}_URL=" "$CAT" >/dev/null && ok "F9b wizard feed $nm is in the shipped catalogue" || no "F9b wizard feed $nm is not in the shipped catalogue"
done <<<"$names"
# The real _wizard_enable_modules with 'nftban' stubbed: one feed fails, the other works.
wizard_feeds(){
    bash -c 'set -Eeuo pipefail
        nftban(){ if [[ "$1 $2" == "feeds enable" ]]; then echo "asked:$3" >&2; [[ "$3" == SPAMHAUS_DROP ]] || { echo "ERROR: stub reason" >&2; return 1; }; fi; return 0; }
        eval "$(awk "/^_wizard_enable_(feed|modules)\\(\\) \\{/{f=1} f{print} f&&/^}/{f=0}" "$1")"
        ENABLE_DDOS=0 ENABLE_PORTSCAN=0 ENABLE_METRICS=0 ENABLE_FEEDS=1 ROLE_SSH=1 ROLE_WEB=1
        _wizard_enable_modules; echo "WENT_ON"' _ "$WIZ" 2>&1
}
WOUT="$(wizard_feeds)" || true
has "F9c a failed feed is reported with its reason" "$WOUT" "BLOCKLISTDE_SSH is not active: ERROR: stub reason"
has "F9d the next feed is still enabled" "$WOUT" "✓ SPAMHAUS_DROP"
has "F9e the wizard goes on after a failed feed" "$WOUT" "WENT_ON"
has "F9f the wizard names the feeds master switch" "$WOUT" "only while feeds are switched on: nftban feeds enable"

echo "--- F10. nftban enable: the GeoIP step runs a command that exists ---"
geo_step(){ # <rc of 'nftban geoip update'>
    local d; d="$(mktemp -d "$W/geo.XXXXXX")"
    STUB_RC="$1" NFTBAN_DATA_DIR="$d" bash -c '
        nftban(){ [[ "$1 $2" == "geoip update" ]] || { echo "unknown: $*" >&2; return 1; }; [[ "$STUB_RC" == 0 ]] || echo "stub download error" >&2; return "$STUB_RC"; }
        command(){ [[ "$1 ${2:-}" == "-v nftban" ]] && return 0; builtin command "$@"; }
        step(){ local _geo_sw=on; eval "$(sed -n "/echo \"\\[9\\/10\\]/,/# \\[10\\/10\\]/p" "$1")"; }
        step "$1"' _ "$L/lib/service_control.sh" 2>&1
}
GOK="$(geo_step 0)"; GBAD="$(geo_step 1)"
has   "F10a the download runs through 'nftban geoip update'" "$GOK" "GeoIP database installed"
has   "F10b a failed download is reported" "$GBAD" "GeoIP download failed"
has   "F10c the reason stays visible" "$GBAD" "stub download error"
hasnt "F10d a failed download is not reported as installed" "$GBAD" "GeoIP database installed"

echo "--- F11. remaining sudo, install.sh and unshipped-path advice ---"
F11=("$L/cli/cmd_polkit.sh" "$L/cli/cmd_nftables.sh" "$L/lib/nftban_metrics_helpers.sh" "$L/lib/nftban_prereq.sh" "$L/core/nftban_security.sh")
for s in "sudo usermod" "sudo dnf" "sudo systemctl" "sudo rm" 'sudo ${install_cmd}' "(sudo for runtime)" "install.sh" "/usr/share/nftban/docs"; do
    absent "F11a no '$s' advice" "$s" "${F11[@]}"
done
has "F11b group membership names root" "$(code "$L/cli/cmd_polkit.sh")" "To grant access (as root):"
has "F11c the install hint names root" "$(code "$L/lib/nftban_prereq.sh")" 'as root: ${install_cmd}'

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
