#!/usr/bin/env bash
# =============================================================================
# NFTBan - mail enabled: one reader for status, health and the PRO payload (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="mail_enabled_one_reader_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="OPEN_DIRECT_COMMUNICATION_BYPASS_RETIREMENT (remaining half). (1) nftban_mail_enabled_effective (lib/module_authority.sh): shipped NFTBAN_MAIL_ENABLED=NO + mail.conf.local YES (what 'nftban mail setup' writes) -> enabled; legacy MAIL_ENABLED=true still enabled; an explicit .local false wins; absent -> disabled. (2) REAL health communication check (nftban_health_check_communication + _health_eval_communication_component extracted from core/nftban_health_checks_modules.sh): the 'mail setup' shape with no recipient is a counted producer (CODE=1 WARN); before the fix the literal 'MAIL_ENABLED=true' grep missed it (CODE=0). (3) cmd_status.sh, nftban_health_checks_modules.sh and nftban_pro.sh no longer grep the literal. (4) login_alert.sh calls the mail resolver that exists (nftban_mail_resolve_recipient), not the undefined nftban_mail_get_recipient. Hermetic: temp config dir, no mail sent."
# meta:input="cli/lib/nftban/lib/module_authority.sh, cli/lib/nftban/core/nftban_health_checks_modules.sh, cli/lib/nftban/core/nftban_mail.sh, cli/lib/nftban/cli/cmd_status.sh, cli/lib/nftban/lib/nftban_pro.sh, cli/lib/nftban/core/nftban_login_alert.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,mktemp"
# meta:inventory.files="cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/core/nftban_mail.sh,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/core/nftban_login_alert.sh"
# meta:inventory.binaries="bash,awk,grep,mktemp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR,NFTBAN_DATA_DIR,NFTBAN_RUN_DIR,NFTBAN_LOG_DIR,NFTBAN_MAIL_RECIPIENT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="mail_enabled_one_reader_v1240_test"
# meta:ta.owner="comms"
# meta:ta.module="comms"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
LIBDIR="$REPO/cli/lib/nftban"
AUTH="$LIBDIR/lib/module_authority.sh"
MAIL="$LIBDIR/core/nftban_mail.sh"
MODULES="$LIBDIR/core/nftban_health_checks_modules.sh"
STATUS="$LIBDIR/cli/cmd_status.sh"
PRO="$LIBDIR/lib/nftban_pro.sh"
LOGINA="$LIBDIR/core/nftban_login_alert.sh"
for f in "$AUTH" "$MAIL" "$MODULES" "$STATUS" "$PRO" "$LOGINA"; do
    [[ -f "$f" ]] || { echo "NOT_EXECUTED: missing $f" >&2; exit 1; }
done

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d"

# reader <mail.conf content> <mail.conf.local content or ''> -> "on" / "off"
reader(){
    printf '%s\n' "$1" > "$W/etc/conf.d/mail.conf"
    rm -f "$W/etc/conf.d/mail.conf.local"
    [[ -n "$2" ]] && printf '%s\n' "$2" > "$W/etc/conf.d/mail.conf.local"
    NFTBAN_CONFIG_DIR="$W/etc" bash -c 'source "$1"; if nftban_mail_enabled_effective; then echo on; else echo off; fi' _ "$AUTH" 2>&1
}

echo "=== (1) the shared reader ==="
[[ "$(reader 'NFTBAN_MAIL_ENABLED="NO"' 'NFTBAN_MAIL_ENABLED="YES"')" == on ]] && ok "shipped NO + mail setup YES in .local -> enabled" || no "mail setup shape" "off"
[[ "$(reader 'NFTBAN_MAIL_ENABLED="NO"' '')" == off ]] && ok "shipped NO alone -> disabled" || no "shipped default" "on"
[[ "$(reader 'MAIL_ENABLED=true' '')" == on ]] && ok "legacy MAIL_ENABLED=true -> enabled (kept)" || no "legacy key" "off"
[[ "$(reader 'NFTBAN_MAIL_ENABLED="YES"' 'NFTBAN_MAIL_ENABLED="false"')" == off ]] && ok "explicit .local false wins" || no ".local override" "on"
rm -f "$W/etc/conf.d/mail.conf" "$W/etc/conf.d/mail.conf.local"
r=$(NFTBAN_CONFIG_DIR="$W/etc" bash -c 'source "$1"; if nftban_mail_enabled_effective; then echo on; else echo off; fi' _ "$AUTH" 2>&1)
[[ "$r" == off ]] && ok "no mail.conf -> disabled" || no "absent" "$r"

echo "=== (2) health communication check counts the 'mail setup' producer ==="
CFN="$W/comps.sh"
awk '/^nftban_health_check_communication\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MODULES" >  "$CFN"
awk '/^_health_eval_communication_component\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MODULES" >> "$CFN"
r=$(W="$W" LIBDIR="$LIBDIR" MAIL="$MAIL" CFN="$CFN" bash -c '
export NFTBAN_DATA_DIR="$W/data" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_RUN_DIR="$W/run" NFTBAN_LOG_DIR="$W/log" NFTBAN_LIB_DIR="$LIBDIR"
mkdir -p "$NFTBAN_DATA_DIR" "$NFTBAN_CONFIG_DIR/conf.d" "$NFTBAN_RUN_DIR" "$NFTBAN_LOG_DIR"
declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; declare -a NFTBAN_HEALTH_ERRORS
HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2
source "$MAIL" >/dev/null 2>&1 || true
source "$CFN" >/dev/null 2>&1 || true
systemctl() { return 1; }
set +e; set +o pipefail
unset NFTBAN_MAIL_RECIPIENT STATS_EMAIL_ENABLED STATS_EMAIL_RECIPIENTS NFTBAN_RBL_ALERT_EMAIL NFTBAN_TUNNEL_ALERT_EMAIL NFTBAN_ALERT_EMAIL
printf "NFTBAN_MAIL_ENABLED=\"NO\"\n" > "$NFTBAN_CONFIG_DIR/conf.d/mail.conf"
printf "NFTBAN_MAIL_ENABLED=\"YES\"\n" > "$NFTBAN_CONFIG_DIR/conf.d/mail.conf.local"
nftban_mail_detect_mta() { echo sendmail; }
_health_eval_communication_component c l r; echo "CODE=$c"; printf "%s\n" "$l"' 2>&1)
[[ "$r" == *"CODE=1"* && "$r" == *"WARN"* ]] && ok "mail setup shape, no recipient -> producer counted, CODE=1 WARN" || no "producer missed" "$r"

echo "=== (3) no reader greps the literal any more ==="
for f in "$STATUS" "$MODULES" "$PRO"; do
    if grep -nE "grep -q ['\"]MAIL_ENABLED=true['\"]" "$f" >/dev/null 2>&1; then
        no "${f#"$REPO"/} still greps 'MAIL_ENABLED=true'" "$(grep -nE "grep -q ['\"]MAIL_ENABLED=true" "$f")"
    else
        ok "${f#"$REPO"/}: literal grep gone"
    fi
    grep -q 'nftban_mail_enabled_effective' "$f" && ok "${f#"$REPO"/} uses the shared reader" || no "${f#"$REPO"/} reader" "not routed"
done

echo "=== (4) login_alert calls a resolver that exists ==="
if grep -qE '\$\(nftban_mail_get_recipient|declare -f nftban_mail_get_recipient' "$LOGINA"; then
    no "login_alert.sh still calls nftban_mail_get_recipient" "$(grep -n 'nftban_mail_get_recipient' "$LOGINA")"
else
    ok "no call to the undefined nftban_mail_get_recipient"
fi
grep -q '^nftban_mail_resolve_recipient() {' "$MAIL" && grep -q 'nftban_mail_resolve_recipient ""' "$LOGINA" \
    && ok "login_alert.sh calls nftban_mail_resolve_recipient (defined in core/nftban_mail.sh)" || no "resolver call" "missing"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
