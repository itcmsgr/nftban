#!/usr/bin/env bash
# =============================================================================
# NFTBan - pro community disable claims "No data will be sent" only when verified (v1.241 row 516)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="community_disable_verified_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="Row 516 (BUG-PRO-COMMUNITY-DISABLE-CLAIMS-NO-DATA-SENT-UNCHECKED): `nftban pro community disable` printed 'Community stats DISABLED. No data will be sent.' and returned 0 whatever happened; the config edit and `systemctl disable --now` errors were discarded. Runs the REAL nftban_community_disable with a recording systemctl stub on PATH (state held in files: is-enabled, is-active of the timer and of the service, list-unit-files). Pins: disable that takes effect (config no, timer disabled + inactive) prints the claim and returns 0; a timer that stays enabled/active, a config that still says yes, or a submission service still running gives no claim, names what is still on and returns non-zero; a timer that is not installed (is-enabled prints not-found or nothing, list-unit-files empty) is not an obstacle. In-memory sandbox, no network, no real systemd."
# meta:input="cli/lib/nftban/lib/nftban_pro.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,mkdir,cat,chmod,grep,rm"
# meta:inventory.files="cli/lib/nftban/lib/nftban_pro.sh"
# meta:inventory.binaries="bash,mktemp,mkdir,cat,chmod,grep,rm"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="community_disable_verified_v1241_test"
# meta:ta.owner="privacy"
# meta:ta.module="pro"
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
LIB="$(cd "$HERE/.." && pwd)/lib/nftban_pro.sh"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
# systemctl stub. State files in $SD: en (is-enabled text, empty file = prints nothing),
# act (timer is-active), svc (service is-active), luf (list-unit-files output),
# dis_ok (present = `disable --now` takes effect).
cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
rd() { cat "$SD/$1" 2>/dev/null; }
case "$1" in
    disable)
        if [[ -f "$SD/dis_ok" ]]; then echo disabled > "$SD/en"; echo inactive > "$SD/act"; exit 0; fi
        echo "Failed to disable unit: Access denied" >&2; exit 1 ;;
    is-enabled)
        v="$(rd en)"; [[ -n "$v" ]] && echo "$v"; [[ "$v" == enabled ]] && exit 0; exit 1 ;;
    is-active)
        if [[ "$2" == *.service ]]; then v="$(rd svc)"; else v="$(rd act)"; fi
        echo "${v:-inactive}"; [[ "$v" == active ]] && exit 0; exit 3 ;;
    list-unit-files)
        v="$(rd luf)"; [[ -n "$v" ]] && { echo "$v"; exit 0; }; exit 1 ;;
esac
exit 0
STUB
chmod 755 "$W/bin/systemctl"
# Recording curl: one file per call, never sends.
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
n=$(find "$SD" -name 'curl.*' | wc -l)
printf '%s\n' "$@" > "$SD/curl.$((n + 1))"
echo -n 200
STUB
chmod 755 "$W/bin/curl"

run() { # run <case> <conf yes|no|none> <en> <act> <svc> <luf> <dis_ok 0|1> [snippet-before]
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d/etc/conf.d" "$d/sd"
    [[ "$2" != none ]] && printf 'COMMUNITY_STATS_ENABLED=%s\nCOMMUNITY_STATS_ID="0f2e0f2e-1111-4222-8333-944445555666"\n' "$2" > "$d/etc/conf.d/community_stats.conf"
    printf '%s' "$3" > "$d/sd/en"; printf '%s' "$4" > "$d/sd/act"; printf '%s' "$5" > "$d/sd/svc"; printf '%s' "$6" > "$d/sd/luf"
    [[ "$7" == 1 ]] && : > "$d/sd/dis_ok"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$d" SD="$d/sd" NFTBAN_CONFIG_DIR="$d/etc" PRE="${8:-}" FN="${FN:-}" \
        bash -c 'source "$1" >/dev/null 2>&1
                 NFTBAN_COMMUNITY_CONF="$NFTBAN_CONFIG_DIR/conf.d/community_stats.conf"
                 eval "$PRE"
                 rc=0; "${FN:-nftban_community_disable}" || rc=$?; echo "rc=$rc"' _ "$LIB" 2>&1
}
CLAIM="No data will be sent"
LUF="nftban-community-stats.timer enabled enabled"

echo "=== community_disable_verified_v1241 ==="

# D1: disable takes effect -> claim + rc 0, config now no
out="$(run d1 yes enabled active inactive "$LUF" 1)"
grep -qx "rc=0" <<<"$out" && grep -q "$CLAIM" <<<"$out" && ok "D1 effective disable: claim and rc 0" || no "D1: ${out//$'\n'/|}"
grep -qx "COMMUNITY_STATS_ENABLED=no" "$W/d1/etc/conf.d/community_stats.conf" && ok "D1 config set to no" || no "D1 config not no"

# D2: systemctl disable refused -> timer still enabled + active
out="$(run d2 yes enabled active inactive "$LUF" 0)"
grep -qx "rc=0" <<<"$out" && no "D2 refused timer disable returned 0" || ok "D2 refused timer disable returns non-zero"
grep -q "$CLAIM" <<<"$out" && no "D2 claims no data while the timer is still on" || ok "D2 no claim"
grep -q "nftban-community-stats.timer is enabled" <<<"$out" && grep -q "nftban-community-stats.timer is active" <<<"$out" \
    && ok "D2 names the timer that is still enabled and active" || no "D2 timer not named: ${out//$'\n'/|}"

# D3: config edit fails (sed fails) -> config still yes, timer off
out="$(run d3 yes enabled active inactive "$LUF" 1 'sed() { return 1; }')"
grep -qx "rc=0" <<<"$out" && no "D3 config still yes returned 0" || ok "D3 config still yes returns non-zero"
grep -q "$CLAIM" <<<"$out" && no "D3 claims no data while the config says yes" || ok "D3 no claim"
grep -q "COMMUNITY_STATS_ENABLED=yes" <<<"$out" && ok "D3 names the config value" || no "D3 config not named: ${out//$'\n'/|}"

# D4: a submission is running now
out="$(run d4 yes enabled active active "$LUF" 1)"
grep -qx "rc=0" <<<"$out" && no "D4 running submission returned 0" || ok "D4 running submission returns non-zero"
grep -q "nftban-community-stats.service is active" <<<"$out" && ok "D4 names the running service" || no "D4: ${out//$'\n'/|}"

# D5: timer not installed (newer systemd: is-enabled prints not-found) -> claim, rc 0
out="$(run d5 yes not-found inactive inactive "" 0)"
grep -qx "rc=0" <<<"$out" && grep -q "$CLAIM" <<<"$out" && ok "D5 timer not installed (not-found): claim and rc 0" || no "D5: ${out//$'\n'/|}"

# D6: timer not installed (older systemd: is-enabled prints nothing, list-unit-files empty)
out="$(run d6 none "" inactive inactive "" 0)"
grep -qx "rc=0" <<<"$out" && grep -q "$CLAIM" <<<"$out" && ok "D6 timer not installed (no output), never configured: claim and rc 0" || no "D6: ${out//$'\n'/|}"

# D7: timer listed but its state cannot be read -> no claim
out="$(run d7 yes "" inactive inactive "$LUF" 0)"
grep -qx "rc=0" <<<"$out" && no "D7 unreadable timer state returned 0" || ok "D7 unreadable timer state returns non-zero"
grep -q "$CLAIM" <<<"$out" && no "D7 claims no data with an unreadable timer state" || ok "D7 no claim"

# S1: the SEND paths refuse once the opt-in says no. The service runs
# `nftban pro community submit` (ExecStart), so a manual service start reaches the same
# function; send-test is the only other sender. Recording curl: zero calls expected.
pre_disable='nftban_community_disable >/dev/null 2>&1 || true'
out="$(FN=nftban_community_submit run s1 yes enabled active inactive "$LUF" 1 "$pre_disable")"
calls="$(find "$W/s1/sd" -name 'curl.*' | wc -l)"
[[ "$calls" == 0 ]] && grep -q "Community stats disabled" <<<"$out" \
    && ok "S1 submit after disable: refuses, 0 send attempts" || no "S1 submit sent $calls: ${out//$'\n'/|}"
out="$(FN=nftban_community_send_test run s2 yes enabled active inactive "$LUF" 1 "$pre_disable")"
calls="$(find "$W/s2/sd" -name 'curl.*' | wc -l)"
[[ "$calls" == 0 ]] && grep -q "Nothing sent" <<<"$out" \
    && ok "S2 send-test after disable: refuses, 0 send attempts" || no "S2 send-test sent $calls: ${out//$'\n'/|}"
# Non-vacuity: with the opt-in still yes, submit does reach curl.
out="$(FN=nftban_community_submit run s3 yes enabled active inactive "$LUF" 1)"
calls="$(find "$W/s3/sd" -name 'curl.*' | wc -l)"
[[ "$calls" -ge 1 ]] && ok "S3 non-vacuity: opted-in submit reaches the (recording) curl" || no "S3 opted-in submit made no call: ${out//$'\n'/|}"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
