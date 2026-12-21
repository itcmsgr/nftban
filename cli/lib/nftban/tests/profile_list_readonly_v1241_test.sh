#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1284: `nftban profile list` is read-only
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="profile_list_readonly_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 row 1284. `nftban profile list` was routed with select/apply to _nftban_profile_redirect_to_wizard, which sources cmd_wizard.sh and runs cmd_wizard_install: a listing command started the install wizard. list now runs the profile reader (_nftban_profile_show). Hermetic: cmd_profile.sh is sourced with NFTBAN_LIB_DIR pointing at a TMPDIR whose cli/cmd_wizard.sh is a recorder (it would also rewrite the config); NFTBAN_CONFIG_LOCAL is a sandbox file. Asserts: list and list --json do not reach the wizard and leave the config byte-identical, and show the configuration; positive control: select still reaches the wizard (so the recorder is live)."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,sha256sum,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_profile.sh,cli/lib/nftban/lib/strict.sh"
# meta:inventory.binaries="bash,mktemp,sha256sum,grep"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_LOCAL,NFTBAN_CONFIG_MAIN"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="profile_list_readonly_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="profile"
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

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE="$TEST_DIR/../cli/cmd_profile.sh"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/lib/cli" "$SB/lib/lib"
# The shipped strict mode, as the installed CLI loads it (a copy; the module's fallback differs).
cp "$TEST_DIR/../lib/strict.sh" "$SB/lib/lib/strict.sh"
CONF="$SB/nftban.conf.local"; MARK="$SB/wizard.ran"
printf '# Configured by: NFTBan Wizard\n# Timestamp: 2026-01-01\nLOGIN_MONITOR_ENABLED="yes"\nPORTSCAN_ENABLED="no"\n' > "$CONF"
cat > "$SB/lib/cli/cmd_wizard.sh" <<SHIM
cmd_wizard_install() { echo ran >> "$MARK"; echo 'PORTSCAN_ENABLED="yes"' >> "$CONF"; }
SHIM

run_profile() {   # $@ = profile args; each run in a fresh shell (readonly vars in the module)
    env -i PATH="$PATH" HOME="$SB" NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_LOCAL="$CONF" \
        NFTBAN_CONFIG_MAIN="$SB/nftban.conf" bash -c 'source "$1" && shift && nftban_cmd_profile "$@"' _ "$PROFILE" "$@" </dev/null 2>&1
}

before=$(sha256sum < "$CONF")

echo "=== profile list"
out=$(run_profile list); rc=$?
[ ! -e "$MARK" ] && ok "list does not start the wizard" || no "list started the wizard"
[ "$(sha256sum < "$CONF")" = "$before" ] && ok "config unchanged" || no "config changed by list"
[ $rc -eq 0 ] && ok "rc=0" || no "rc=$rc"
grep -q "Login Monitor: yes" <<<"$out" && ok "shows the current configuration" || no "no configuration shown" "$out"

echo "=== profile list --json"
if command -v jq >/dev/null 2>&1; then
    out=$(run_profile list --json)
    [ ! -e "$MARK" ] && ok "list --json does not start the wizard" || no "list --json started the wizard"
    jq -e '.settings.login_monitor == "yes"' >/dev/null 2>&1 <<<"$out" && ok "JSON configuration" || no "no JSON configuration" "$out"
else
    ok "SKIP: jq not installed (JSON arm)"
fi
[ "$(sha256sum < "$CONF")" = "$before" ] && ok "config still unchanged" || no "config changed"

echo "=== positive control: profile select still reaches the wizard"
run_profile select >/dev/null
[ -e "$MARK" ] && ok "select reached the wizard (recorder is live)" || no "recorder not reached: the arms above prove nothing"

echo ""
echo "Result: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
