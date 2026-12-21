#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1127: LOGIN_MODE deprecated; old configs still load and validate
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_mode_deprecated_validate_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 row 1127 (owner 2026-12-20: LOGIN_MODE deprecated as an active daemon option; nftband runs the same LoginMon sources for every value). V1-V3: the REAL nftban_configtest (repo schema, sandbox config) reports LOGIN_MODE as DEPRECATED with the deprecation note and 0 errors for a legacy value (hybrid) and for an unrecognised one (turbo, analysis D4), and says nothing about it when unset. V4 (D1): with Suricata detected, login auto scopes as hybrid (LOGIN_CLASSIC_* and LOGIN_SURICATA_* both validated), as nftband and the legacy monitor resolve it; portscan auto still scopes as suricata. V5: both schema copies mark LOGIN_MODE deprecated and drop the old auto rule from login_classic. V6: shipped conffiles are left as in v1.240 (no conffile migration); the shipped main.conf LOGIN_MODE line validates as a notice only. V7: `config set login LOGIN_MODE=...` prints the deprecation note, not a restart instruction. V8: login help states the deprecation, not Configured/Active Mode. V9: the real `nftban login help` marks `run` DEPRECATED (v1.241); its dispatch and nftban_login_cmd_run are kept. V10 (lead 2026-12-20, update preflight PF6): with only LOGIN_MODE=classic the real `nftban config validate` returns rc 0 and shows the deprecation as a notice (text and --json stats.notices), so PF6 (`nftban config validate --quiet`) passes; control: LOGIN_WHITELIST_FILE, an ordinary deprecated key, still returns rc 1. V11 (owner 2026-12-20): with only LOGIN_ACTION_MODE=turbo validate returns rc 0 with a NOTICE naming the valid values and the alert-only fallback (text and --json), PF6 passes; control: a valid value gives no message. Sandbox only: temp NFTBAN_CONFIG_DIR, no daemon, no root, no traffic or firewall change."
# meta:input="cli/lib/nftban (repo, read-only); etc/nftban/conf.d/login; install/config/schema; temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,grep,awk"
# meta:inventory.files="cli/lib/nftban/core/nftban_config_schema.sh,cli/lib/nftban/data/config-schema.json,install/config/schema/config-schema.json,cli/lib/nftban/data/config-registry.json,cli/lib/nftban/cli/cmd_config.sh,cli/lib/nftban/cli/cmd_login.sh,cli/lib/nftban/cli/cmd_update.sh,etc/nftban/conf.d/login/main.conf,etc/nftban/conf.d/login/services.conf"
# meta:inventory.binaries="bash,jq,grep,awk"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="login_mode_deprecated_validate_v1241_test"
# meta:ta.owner="core"
# meta:ta.module="login"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
SUBJ="${LMD_SUBJECT_ROOT:-$REPO_ROOT}"
export NFTBAN_LIB_DIR="$SUBJ/cli/lib/nftban"
_tmp="$(mktemp -d)"; export NFTBAN_CONFIG_DIR="$_tmp/etc/nftban"
trap 'rm -rf "$_tmp"' EXIT
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "NOT_EXECUTED: jq missing"; exit 2; }
echo "subject: $SUBJ"
unset LOGIN_MODE

source "$NFTBAN_LIB_DIR/lib/env.sh" 2>/dev/null || true
source "$NFTBAN_LIB_DIR/core/nftban_config_schema.sh"
SURI=1
# shellcheck disable=SC2329  # stub overrides the library after source
nftban_detect_suricata() { return "$SURI"; }
set +e

conf(){  # $1 = LOGIN_MODE line ("" = none)
  rm -rf "$NFTBAN_CONFIG_DIR"; mkdir -p "$NFTBAN_CONFIG_DIR/conf.d/login"
  { printf 'LOGIN_ENABLED="true"\n'; [[ -n "$1" ]] && printf '%s\n' "$1"; } > "$NFTBAN_CONFIG_DIR/conf.d/login/main.conf"
}
login_msgs(){ jq -r '.messages[] | select(test("LOGIN_MODE"))' <<<"$1" 2>/dev/null; }

echo "=== V1-V3: config validate accepts a legacy LOGIN_MODE with a deprecation note ==="
for v in hybrid turbo; do
  conf "LOGIN_MODE=\"$v\""
  j=$(nftban_configtest 0 1 2>/dev/null); m=$(login_msgs "$j"); e=$(jq -r '.stats.errors' <<<"$j" 2>/dev/null)
  if [[ "$m" == "DEPRECATED: LOGIN_MODE - no effect on nftband"* && "$e" == 0 ]] && ! grep -q INVALID <<<"$m"; then
    ok "LOGIN_MODE=$v: DEPRECATED note, 0 errors (still loads, no hard error)"
  else
    no "LOGIN_MODE=$v" "errors=$e msg='$m'"
  fi
done
conf ""
j=$(nftban_configtest 0 1 2>/dev/null)
[[ -z "$(login_msgs "$j")" ]] && ok "LOGIN_MODE unset: no LOGIN_MODE message" || no "unset" "$(login_msgs "$j")"

echo "=== V4 (D1): login auto with Suricata scopes as hybrid ==="
conf 'LOGIN_MODE="auto"'; SURI=0
lm=$(nftban_get_effective_mode login); pm=$(nftban_get_effective_mode portscan)
c=0; nftban_is_key_active LOGIN_CLASSIC_SSH_ENABLED || c=$?
s=0; nftban_is_key_active LOGIN_SURICATA_EVE_FILE || s=$?
[[ "$lm" == hybrid && $c -eq 0 && $s -eq 0 ]] && ok "login auto + Suricata → hybrid; LOGIN_CLASSIC_* and LOGIN_SURICATA_* validated" \
  || no "login auto + Suricata" "mode=$lm classic_rc=$c suricata_rc=$s"
[[ "$pm" == suricata ]] && ok "portscan auto + Suricata unchanged (suricata)" || no "portscan auto" "got $pm"
SURI=1
[[ "$(nftban_get_effective_mode login)" == classic ]] && ok "login auto without Suricata → classic (unchanged)" || no "login auto no Suricata"

echo "=== V5: schema copies ==="
for f in "$SUBJ/cli/lib/nftban/data/config-schema.json" "$SUBJ/install/config/schema/config-schema.json"; do
  d=$(jq -r '.properties.LOGIN_MODE.deprecated' "$f" 2>/dev/null)
  grep -q '!suricata_detected' <(jq -r '.. | objects | .login_classic? // empty' "$f" 2>/dev/null) && old=1 || old=0
  [[ "$d" == true && $old -eq 0 ]] && ok "${f#"$SUBJ"/}: LOGIN_MODE deprecated, login_classic without the old auto rule" \
    || no "${f#"$SUBJ"/}" "deprecated=$d old_rule=$old"
done
grep -q '!suricata_detected' <(jq -r '.. | objects | .login_classic? // empty' "$SUBJ/cli/lib/nftban/data/config-registry.json" 2>/dev/null) \
  && no "config-registry.json login_classic keeps the old auto rule" || ok "config-registry.json login_classic matches the schema"

echo "=== V6: shipped conffiles unchanged since v1.240 (no conffile migration); the shipped LOGIN_MODE line is a notice only ==="
# Variant without conffile edits (owner choice pending): main.conf keeps LOGIN_MODE="auto" and
# services.conf keeps its v1.240 text (analysis D3 stays open there). What must hold: the shipped
# main.conf, unchanged, validates with the deprecation as a NOTICE (no warning), so PF6 passes.
if grep -qE '^[[:space:]]*LOGIN_MODE=' "$SUBJ/etc/nftban/conf.d/login/main.conf"; then
  rm -rf "$NFTBAN_CONFIG_DIR"; mkdir -p "$NFTBAN_CONFIG_DIR/conf.d/login"
  cp "$SUBJ/etc/nftban/conf.d/login/main.conf" "$NFTBAN_CONFIG_DIR/conf.d/login/main.conf"
  j=$(nftban_configtest 0 1 2>/dev/null)
  [[ "$(login_msgs "$j")" == *"notice only"* ]] && ! jq -e '.messages[] | select(test("LOGIN_MODE")) | select(test("notice only") | not)' <<<"$j" >/dev/null 2>&1 \
    && ok "shipped main.conf: its LOGIN_MODE line is reported as a notice only" || no "shipped main.conf LOGIN_MODE" "$(login_msgs "$j")"
else
  ok "main.conf: no active LOGIN_MODE line"
fi

echo "=== V7: config set hint ==="
hfn=$(awk '/^_config_login_mode_apply_hint\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' "$NFTBAN_LIB_DIR/cli/cmd_config.sh")
eval "$hfn"
h=$(_config_login_mode_apply_hint LOGIN_MODE 2>&1)
[[ "$h" == *"LOGIN_MODE is deprecated"* && "$h" != *"systemctl restart nftband"* ]] \
  && ok "config set LOGIN_MODE prints the deprecation note, no restart instruction" || no "config set hint" "$h"

echo "=== V8: login help ==="
grep -q 'LOGIN_MODE is deprecated (v1.241)' "$NFTBAN_LIB_DIR/cli/cmd_login.sh" && ! grep -q 'Configured Mode comes from' "$NFTBAN_LIB_DIR/cli/cmd_login.sh" \
  && ok "login help states the deprecation" || no "login help"

echo "=== V9: legacy 'nftban login run' kept, marked deprecated in its help ==="
mkdir -p "$_tmp/log" "$_tmp/run" "$_tmp/cache" "$_tmp/data"
hl=$(env -u LOGIN_MODE NFTBAN_LIB_DIR="$NFTBAN_LIB_DIR" NFTBAN_CONFIG_DIR="$NFTBAN_CONFIG_DIR" NFTBAN_LOG_DIR="$_tmp/log" \
     NFTBAN_RUN_DIR="$_tmp/run" NFTBAN_CACHE_DIR="$_tmp/cache" NFTBAN_DATA_DIR="$_tmp/data" NFTBAN_NO_BANNER=1 \
     timeout 60 bash "$SUBJ/cli/sbin/nftban" login help 2>&1)
grep -qE '^ +run +DEPRECATED \(v1\.241\): run the legacy shell login monitor' <<<"$hl" \
  && ok "nftban login help: run is marked DEPRECATED (v1.241)" || no "login help run line" "$(grep -m1 -E '^ +run ' <<<"$hl")"
grep -qE '^ +run\)$' "$NFTBAN_LIB_DIR/cli/cmd_login.sh" && grep -q '^nftban_login_cmd_run()' "$NFTBAN_LIB_DIR/cli/cmd_login.sh" \
  && ok "login run dispatch and nftban_login_cmd_run kept (controlled retirement later)" || no "login run dispatch removed"

echo "=== V10: the LOGIN_MODE deprecation is a NOTICE: validate rc 0, so the nftban update preflight PF6 passes ==="
# PF6 (cmd_update.sh) runs exactly `nftban config validate --quiet` and treats any non-zero rc as FAIL.
grep -qF 'if nftban config validate --quiet 2>/dev/null; then' "$NFTBAN_LIB_DIR/cli/cmd_update.sh" \
  && ok "PF6 still runs 'nftban config validate --quiet' (the command checked below)" || no "PF6 command changed; re-bind V10"
cli_validate(){ env -u LOGIN_MODE NFTBAN_LIB_DIR="$NFTBAN_LIB_DIR" NFTBAN_CONFIG_DIR="$NFTBAN_CONFIG_DIR" NFTBAN_LOG_DIR="$_tmp/log" \
  NFTBAN_RUN_DIR="$_tmp/run" NFTBAN_CACHE_DIR="$_tmp/cache" NFTBAN_DATA_DIR="$_tmp/data" NFTBAN_NO_BANNER=1 \
  timeout 120 bash "$SUBJ/cli/sbin/nftban" config validate "$@" 2>"$_tmp/validate.err"; }  # stderr apart: --json stays parseable
pf6(){ cli_validate --quiet >/dev/null && echo PASS || echo FAIL; }
only(){ rm -rf "$NFTBAN_CONFIG_DIR"; mkdir -p "$NFTBAN_CONFIG_DIR/conf.d/login"; printf '%s\n' "$1" > "$NFTBAN_CONFIG_DIR/conf.d/login/main.conf"; }
only 'LOGIN_MODE="classic"'
rc=0; t=$(cli_validate) || rc=$?
j=$(cli_validate --json); n=$(jq -r '.stats.notices' <<<"$j" 2>/dev/null); w=$(jq -r '.stats.warnings' <<<"$j" 2>/dev/null)
[[ $rc -eq 0 && "$t" == *"DEPRECATED: LOGIN_MODE - no effect on nftband"*"notice only"* && "$t" == *"Notices:        1"* ]] \
  && ok "only LOGIN_MODE=classic: validate rc 0, text shows the deprecation notice" || no "text validate" "rc=$rc $(grep -m1 LOGIN_MODE <<<"$t")"
[[ "$n" == 1 && "$w" == 0 && "$(jq -r '.status' <<<"$j")" == ok && -n "$(login_msgs "$j")" ]] \
  && ok "--json: status ok, notices 1, warnings 0, the deprecation message listed" || no "--json" "notices=$n warnings=$w status=$(jq -r '.status' <<<"$j")"
[[ "$(pf6)" == PASS ]] && ok "PF6 path (nftban config validate --quiet): PASS" || no "PF6 path FAILs on a kept LOGIN_MODE line"
# Control: an ordinary deprecated key keeps its warning and rc 1 (the notice level is not a blanket change).
only 'LOGIN_WHITELIST_FILE="/etc/nftban/whitelist.d/login-whitelist.conf"'
rc=0; cli_validate --quiet >/dev/null || rc=$?
[[ $rc -eq 1 ]] && ok "control: LOGIN_WHITELIST_FILE (deprecated, warning level) still rc 1" || no "control rc" "got $rc"

echo "=== V11: an invalid LOGIN_ACTION_MODE is a NOTICE (owner 2026-12-20): validate rc 0, PF6 passes; runtime alert-only ==="
# The runtime half (invalid -> alert-only, no ban) is internal/loginmon action_mode_v1241_test.
only 'LOGIN_ACTION_MODE="turbo"'
rc=0; t=$(cli_validate) || rc=$?
j=$(cli_validate --json); am=$(jq -r '.messages[] | select(test("LOGIN_ACTION_MODE"))' <<<"$j" 2>/dev/null)
[[ $rc -eq 0 && "$t" == *'NOTICE: LOGIN_ACTION_MODE=turbo is invalid (must be one of: alert, ban, both) - nftband runs LoginMon alert-only'*"notice only"* ]] \
  && ok "only LOGIN_ACTION_MODE=turbo: validate rc 0, text shows the invalid-value notice (alert-only)" || no "invalid action mode text" "rc=$rc $(grep -m1 LOGIN_ACTION_MODE <<<"$t")"
[[ "$(jq -r '.status' <<<"$j")" == ok && "$(jq -r '.stats.errors' <<<"$j")" == 0 && "$(jq -r '.stats.notices' <<<"$j")" == 1 && "$am" == NOTICE:* ]] \
  && ok "--json: status ok, errors 0, notices 1, the notice listed" || no "invalid action mode --json" "$(jq -c '[.status,.stats]' <<<"$j" 2>/dev/null)"
[[ "$(pf6)" == PASS ]] && ok "PF6 path with an invalid LOGIN_ACTION_MODE: PASS" || no "PF6 FAILs on an invalid LOGIN_ACTION_MODE"
only 'LOGIN_ACTION_MODE="ban"'
j=$(cli_validate --json)
[[ -z "$(jq -r '.messages[] | select(test("LOGIN_ACTION_MODE"))' <<<"$j" 2>/dev/null)" && "$(jq -r '.stats.notices' <<<"$j")" == 0 ]] \
  && ok "control: LOGIN_ACTION_MODE=ban (valid) gives no message" || no "valid action mode" "$(jq -c '.messages' <<<"$j")"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
