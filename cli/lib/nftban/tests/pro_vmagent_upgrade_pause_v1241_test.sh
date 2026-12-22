#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23 (decision B): the upgrade pauses a PRO vmagent that has no consent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_vmagent_upgrade_pause_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23, owner decision B (2026-12-22). Before, an upgraded host whose vmagent was configured for PRO kept sending without a recorded consent (the running process, Restart=always and boot start it directly). The REAL nftban_pro_upgrade_pause_vmagent (called by the DEB postinst and the RPM %post, twins) with a recording systemctl on sandbox files. A: PRO config, no consent -> the config is moved to vmagent.yml.pro-paused-upgrade.* with its content, vmagent stopped and disabled, the paused line printed. R (re-run): nothing more happens (no systemctl call, one moved file). I (interrupted after the move, before stop/disable): no live PRO config is left, so a restart or reboot has nothing to send with; a re-run does nothing. B (reboot): the REAL start_vmagent after the pause does not start a PRO config. N: a non-PRO vmagent config, no vmagent config, consent=on, and a non-root caller -> no action, no systemctl call. O: an operator opt-out also moves the PRO config aside, with the opt-out wording. S: `pro status` and health show the paused line while the pause is in effect, and not after consent=on. P: both package scripts call it. Root only for A-S (consent records are root's). Set PVU_SUBJECT_ROOT/PVU_REPO_ROOT to an older tree: every arm must FAIL there. Sandbox only."
# meta:input="cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh,cli/lib/nftban/setup/install_vmagent.sh,packaging/deb/postinst,packaging/build_nftban.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,find"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep,find"
# meta:inventory.env_vars="PVU_SUBJECT_ROOT,PVU_REPO_ROOT,NFTBAN_PRO_VMAGENT_CONFIG,NFTBAN_PRO_CONSENT_FILE,NFTBAN_PRO_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the behaviour arms run only as root)"
# meta:ta.id="pro_vmagent_upgrade_pause_v1241_test"
# meta:ta.owner="cli"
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
LIBDIR="${PVU_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
REPO="${PVU_REPO_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }; sk(){ SKIP=$((SKIP+1)); echo "  [SKIP] $1"; }
LINE='PRO metrics paused after upgrade: consent not recorded — run: nftban metrics enable --pro'

echo "=== P. both package scripts call the pause ==="
for f in packaging/deb/postinst packaging/build_nftban.sh; do
    n=$(grep -c "nftban_pro_upgrade_pause_vmagent" "$REPO/$f" 2>/dev/null)
    [[ "$n" == 1 ]] && ok "P $f calls it once" || no "P $f calls it ${n:-0} times"
done
if [[ $EUID -ne 0 ]]; then
    sk "A-S need root (root-owned consent records)"
    echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"; [[ $FAIL -eq 0 ]]; exit
fi

W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
chmod 755 "$W"; mkdir -p "$W/bin" "$W/etc" "$W/vm" "$W/pro/license"
chown root:root "$W/etc"; chmod 0755 "$W/etc"
cat > "$W/bin/systemctl" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$W/systemctl.log"
exit 3
STUB
chmod 755 "$W/bin/systemctl"
printf 'F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000' > "$W/etc/pro.token"; chmod 0640 "$W/etc/pro.token"
printf '{"status":"active","plan":"t","expires_at":"2099-01-01"}\n' > "$W/pro/license/license.json"
PRO_CFG='# Managed by nftban
# vmagent Configuration - NFTBan Pro (Case B)
remote_write:
  - url: https://pro.nftban.com/api/v1/write
    bearer_token_file: /etc/nftban/pro.token'
USER_CFG='# Managed by nftban
remote_write:
  - url: https://metrics.example.invalid/api/v1/write'
CFG="$W/vm/vmagent.yml"
ENV=(env -i PATH="$W/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc"
     NFTBAN_PRO_DATA_DIR="$W/pro" NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token" NFTBAN_PRO_SERVER_ID_FILE="$W/etc/server_id"
     NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent" NFTBAN_PRO_VMAGENT_CONFIG="$CFG")
pause() { : > "$W/systemctl.log"; "${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_upgrade_pause_vmagent; echo "rc=$?"' 2>&1; }
reset() { rm -f "$W/vm/"* "$W/etc/pro.consent" "$W/pro/status.json"; [[ -n "${1:-}" ]] && printf '%s\n' "$1" > "$CFG"; }
moved() { find "$W/vm" -name 'vmagent.yml.pro-paused-upgrade.*' | wc -l; }
calls() { tr '\n' '|' < "$W/systemctl.log"; }

echo "=== A. PRO config, no consent ==="
reset "$PRO_CFG"; out=$(pause)
m=$(find "$W/vm" -name 'vmagent.yml.pro-paused-upgrade.*' -print -quit)
if [[ ! -e "$CFG" && -n "$m" ]] && grep -q 'pro.nftban.com' "$m" && [[ "$(calls)" == "stop vmagent|disable vmagent|" ]]; then
    ok "A config moved aside (content kept), vmagent stopped and disabled"
else
    no "A files=$(ls "$W/vm" | tr '\n' ' ') calls=$(calls)"
fi
grep -qF "$LINE" <<<"$out" && grep -qx 'rc=0' <<<"$out" && ok "A the paused line is printed (not silent), rc 0" || no "A out: $(tr '\n' '|' <<<"$out")"

echo "=== R. re-run ==="
out=$(pause)
[[ -z "$(calls)" && "$(moved)" == 1 && -z "$(grep -v '^rc=0$' <<<"$out")" ]] && ok "R re-run: no action, one moved file, no output" \
    || no "R calls=$(calls) moved=$(moved) out=$(tr '\n' '|' <<<"$out")"

echo "=== I. interrupted after the move, before stop/disable ==="
reset; printf '%s\n' "$PRO_CFG" > "$CFG.pro-paused-upgrade.20261222_000000"
out=$(pause)
[[ ! -e "$CFG" && -z "$(calls)" ]] && ok "I no live PRO config left; a re-run does nothing (a restart has nothing to send with)" \
    || no "I calls=$(calls)"

echo "=== B. reboot: start_vmagent after the pause ==="
: > "$W/systemctl.log"
"${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/setup/install_vmagent.sh" >/dev/null 2>&1; set +e; VMAGENT_CONFIG_DIR="$1"; start_vmagent >/dev/null 2>&1' _ "$W/vm"
if ! grep -rlqE 'pro\.nftban\.com' "$CFG" 2>/dev/null; then
    ok "B after the pause no live config sends to PRO, whatever starts vmagent"
else
    no "B a live PRO config is present"
fi
reset "$PRO_CFG"; : > "$W/systemctl.log"
"${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/setup/install_vmagent.sh" >/dev/null 2>&1; set +e; VMAGENT_CONFIG_DIR="$1"; start_vmagent >/dev/null 2>&1' _ "$W/vm"
grep -q '^restart vmagent' "$W/systemctl.log" && no "B start_vmagent started a PRO config without consent" || ok "B start_vmagent refuses a PRO config without consent"

echo "=== N. no action ==="
reset "$USER_CFG"; out=$(pause)
[[ -f "$CFG" && "$(moved)" == 0 && -z "$(calls)" ]] && ok "N non-PRO vmagent config: untouched, no systemctl call" || no "N user: calls=$(calls) moved=$(moved)"
reset; out=$(pause)
[[ "$(moved)" == 0 && -z "$(calls)" ]] && ok "N no vmagent config: no action" || no "N none: calls=$(calls)"
reset "$PRO_CFG"; printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 0644 "$W/etc/pro.consent"; out=$(pause)
[[ -f "$CFG" && "$(moved)" == 0 && -z "$(calls)" ]] && ok "N consent=on: PRO config untouched" || no "N on: calls=$(calls) moved=$(moved)"
reset "$PRO_CFG"; chmod 0755 "$W"; : > "$W/systemctl.log"; chmod 666 "$W/systemctl.log"
runuser -u nobody -- "${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_upgrade_pause_vmagent' >/dev/null 2>&1
[[ -f "$CFG" && "$(moved)" == 0 && -z "$(calls)" ]] && ok "N non-root caller: no action" || no "N nobody: calls=$(calls)"

echo "=== O. operator opt-out ==="
reset "$PRO_CFG"; printf '{"enabled": false, "reason": "user_disabled"}\n' > "$W/pro/status.json"; out=$(pause)
[[ ! -e "$CFG" && "$(moved)" == 1 ]] && grep -q 'PRO disabled by the operator' <<<"$out" \
    && ok "O opt-out: PRO config moved aside, opt-out wording" || no "O out=$(tr '\n' '|' <<<"$out")"

echo "=== S. status and health show the pause ==="
reset "$PRO_CFG"; pause >/dev/null
st=$("${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; . "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_cmd_status' 2>/dev/null)
js=$("${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; . "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_cmd_status --json' 2>/dev/null)
grep -qF "$LINE" <<<"$st" && grep -q '"vmagent_pro_paused": true' <<<"$js" && ok "S pro status: the paused line and vmagent_pro_paused true" || no "S status: $(grep -E 'Status|paused' <<<"$st" | tr '\n' '|')"
hl=$("${ENV[@]}" NFTBAN_PRO_ENABLED=true bash -c '
    declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_CRITICAL=3 HEALTH_NOT_INSTALLED=4
    . "$NFTBAN_LIB_DIR/core/nftban_health_checks_integrations.sh" >/dev/null 2>&1; set +e
    nftban_health_check_pro >/dev/null 2>&1; printf "%s\n" "${NFTBAN_HEALTH_ISSUES[pro]:-}"' 2>/dev/null)
grep -qF "$LINE" <<<"$hl" && ! grep -q FIX <<<"$hl" && ok "S health: the paused line, no FIX line" || no "S health: $(tr '\n' '|' <<<"$hl")"
printf 'consent=off\n' > "$W/etc/pro.consent"; chmod 0644 "$W/etc/pro.consent"
st=$("${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; . "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_cmd_status' 2>/dev/null)
grep -qF 'PRO disabled by the operator' <<<"$st" && ! grep -qF "$LINE" <<<"$st" && ok "S after an opt-out: the opt-out line, no invitation to re-enable" || no "S opt-out: $(grep -E 'Status|paused' <<<"$st" | tr '\n' '|')"
printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 0644 "$W/etc/pro.consent"
st=$("${ENV[@]}" bash -c '. "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; . "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_cmd_status' 2>/dev/null)
grep -qF "$LINE" <<<"$st" && no "S the paused line is still shown after consent=on" || ok "S after consent=on the paused line is gone"

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
