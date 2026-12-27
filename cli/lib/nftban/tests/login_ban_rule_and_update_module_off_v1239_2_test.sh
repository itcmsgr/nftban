#!/usr/bin/env bash
# =============================================================================
# NFTBan - login status shows nftband's ban rule; nftban update shows the module-off INFO (v1.239.2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_ban_rule_and_update_module_off_v1239_2_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="v1.239.2 (owner 2026-12-05). Part C: `nftban login alert-mode` and the old name `nftban login mode` show and save the same email delivery mode; help marks mode as the old name and points detection to login status. Part A: NFTBAN_LOGIN_FAILED_THRESHOLD/WINDOW are read only by the legacy shell monitor (nftban login run); nftband bans on the score rule (THRESHOLD_TEMP_BAN, TEMP_BAN_DURATION, SCORE_DECAY_AMOUNT from the files LoginMon reads). Runs the REAL CLI entry `nftban login status` on a sandbox config tree: the Ban rule block shows the configured threshold (scorer.conf.local wins over scorer.conf), duration and decay, the measured SSH points (v1.242) and the example count (mail ceil(threshold/9), 9 points per mail login failure, owner 2026-12-09: 5 attempts at the default 45), the v1.240 mail-auth cap line (20 mail login bans in 24 h → one 24 h ban, all ports, never permanent), and the legacy keys are labelled as the email alert threshold of the legacy shell monitor; nftban_login_key_resolve follows the daemon's file order. Part B: cmd_update.sh _update_render_module_off_info renders the installer's INFO_PREEXISTING_MODULE_OFF line of THIS run only (lines before the run are ignored) in plain words with the reset-failed hint. Hermetic: sandbox dirs, fake systemctl/socat, no daemon, no root."
# meta:input="cli/sbin/nftban,cli/lib/nftban/cli/cmd_login.sh,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/cli/cmd_update.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,python3"
# meta:ta.id="login_ban_rule_and_update_module_off_v1239_2_test"
# meta:ta.owner="loginmon"
# meta:ta.module="login-status-ban-rule"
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
PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s%s\n' "$1" "${2:+ — $2}"; FAIL=$((FAIL+1)); }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CLI="$ROOT/cli/sbin/nftban"
for t in jq python3; do command -v "$t" >/dev/null 2>&1 || { echo "  FATAL: $t needed"; exit 2; }; done

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d/login" "$W/bin" "$W/log" "$W/run" "$W/cache" "$W/data"
printf 'NFTBAN_LOGIN_ALERT_ENABLED=true\nNFTBAN_LOGIN_FAILED_THRESHOLD="10"\nNFTBAN_LOGIN_FAILED_WINDOW="300"\n' > "$W/etc/conf.d/login_alert.conf"
printf 'LOGIN_MODE="classic"\n' > "$W/etc/conf.d/login/main.conf"
printf 'THRESHOLD_TEMP_BAN="45"\nTEMP_BAN_DURATION="15m"\nSCORE_DECAY_AMOUNT="5"\n' > "$W/etc/conf.d/login/scorer.conf"
printf 'THRESHOLD_TEMP_BAN="30"\n' > "$W/etc/conf.d/login/scorer.conf.local"
: > "$W/etc/nftban.conf"
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active) for a in "$@"; do [[ "$a" == nftband* ]] && exit 0; done; exit 3 ;;
  show) echo "LoadState=not-found"; exit 0 ;;
esac
exit 0
EOF
printf '#!/bin/sh\nexit 1\n' > "$W/bin/pgrep"
chmod 0755 "$W/bin"/*

echo "--- A. login status: the ban rule nftband applies ---"
r=$(env -u THRESHOLD_TEMP_BAN NFTBAN_CONFIG_DIR="$W/etc" bash -c "source '$ROOT/cli/lib/nftban/lib/module_authority.sh' >/dev/null 2>&1; nftban_login_key_resolve THRESHOLD_TEMP_BAN" 2>&1)
[[ "$r" == 30 ]] && ok "A1 nftban_login_key_resolve: scorer.conf.local (30) wins over scorer.conf (45)" || no "A1 key resolve" "got '$r'"
out=$(env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" login status 2>&1)
grep -q '^Configured ban rule (nftband LoginMon):$' <<<"$out" && ok "A2 subject executed: Configured ban rule block present" || no "A2 Ban rule block missing" "$(head -c 300 <<<"$out")"
grep -qF 'An IP is banned when its score reaches 30 points (THRESHOLD_TEMP_BAN); first ban: 15m.' <<<"$out" \
  && ok "A3 threshold 30 and first ban 15m shown" || no "A3 threshold line" "$(grep -m1 'score reaches' <<<"$out")"
grep -qF 'the score drops by 5 points every 5 minutes.' <<<"$out" && ok "A4 decay shown" || no "A4 decay" "$(grep -m1 'drops by' <<<"$out")"
grep -qF 'Repeated mail login bans: 20 bans of one IP within 24 h → one 24 h ban (all ports,' <<<"$out" \
  && grep -qF 'Mail login bans never make a ban permanent.' <<<"$out" \
  && ok "A4b v1.240 mail-auth cap stated (20 in 24 h → 24 h, all ports, never permanent)" || no "A4b mail-auth cap line" "$(grep -m1 -A1 'Repeated mail' <<<"$out")"
# v1.242 (QA3-077): the measured points of one SSH attempt; no sentence says that five are needed.
grep -qF 'one wrong password in a connection 30, three in one connection 50, one with an' <<<"$out" \
  && grep -qF 'the first SSH ban can come at the first or second connection, also after one single attempt.' <<<"$out" \
  && ! grep -qF 'wrong SSH passwords from one IP' <<<"$out" \
  && ok "A5 SSH: the measured points, and no number of attempts that is too high" || no "A5 SSH points" "$(grep -m3 'SSH' <<<"$out")"
grep -qE 'x 5 attempts|with 5 failed passwords' "$ROOT/etc/nftban/conf.d/login/scorer.conf" && no "A5a scorer.conf still says five" || ok "A5a scorer.conf does not say that five are needed"
# v1.240 (owner 2026-12-09): mail logins get 5 attempts at the default 45 (9 points each).
grep -qF 'mail login failure 9, HTTP 401 naming the user tried 8' <<<"$out" \
  && ok "A5b mail login failure scores 9" || no "A5b mail points" "$(grep -m1 'mail login failure' <<<"$out")"
grep -qF 'Example: 4 wrong mail passwords (IMAP, POP3, SMTP login) from one IP within a few minutes → ban.' <<<"$out" \
  && ok "A5c mail example: ceil(30/9)=4 wrong mail passwords" || no "A5c mail example" "$(grep 'Example' <<<"$out")"
grep -qF "Email alert threshold (legacy shell monitor 'nftban login run' only; nftband does not use it):" <<<"$out" \
  && grep -qF '  10 attempts in 300 seconds' <<<"$out" \
  && ok "A6 legacy keys labelled as the legacy shell monitor's email alert threshold" || no "A6 legacy label" "$(grep -A2 -m1 'Email alert' <<<"$out")"
grep -q '^Failed Attempts:' <<<"$out" && no "A7 old unlabelled 'Failed Attempts' block still printed" || ok "A7 old unlabelled block gone"
# v1.241 row 1127: the sentence moved to the input-sources block (LOGIN_MODE deprecated).
grep -qF 'LOGIN_MODE is deprecated (v1.241): nftband reads the same sources for every value.' <<<"$out" \
  && ok "A8 status says nftband reads the same sources for every LOGIN_MODE value" || no "A8 same-sources sentence missing"

echo "--- C. email delivery: alert-mode and the old name mode ---"
cli() { env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" bash "$CLI" "$@" 2>&1; }
a=$(cli login alert-mode); m=$(cli login mode)
grep -q '^Current Mode: ' <<<"$a" && [[ "$a" == "$m" ]] && ok "C1 'login alert-mode' and 'login mode' (no argument) print the same email-mode page" \
  || no "C1 alert-mode vs mode" "$(diff <(echo "$a") <(echo "$m") | sed -n '1,5p')"
cli login alert-mode digest >/dev/null; c1=$(cli login alert-mode | grep '^Current Mode:')
cli login mode realtime >/dev/null; c2=$(cli login alert-mode | grep '^Current Mode:')
[[ "$c1" == "Current Mode: digest" && "$c2" == "Current Mode: realtime" ]] \
  && ok "C2 'alert-mode digest' and the old 'mode realtime' both save the email mode" || no "C2 set" "after alert-mode digest: '$c1'; after mode realtime: '$c2'"
h=$(cli login help)
grep -qE '^ +alert-mode \[MODE\] +Show email delivery mode' <<<"$h" && grep -qF 'Old name of alert-mode (email delivery only).' <<<"$h" \
  && grep -qF 'For LoginMon detection and bans, see: nftban login status' <<<"$h" \
  && ok "C3 help lists alert-mode, marks mode as its old name and points detection to login status" || no "C3 help" "$(grep -nE 'alert-mode|mode \[MODE\]' <<<"$h")"

echo "--- B. nftban update: the installer's module-off INFO, this run only ---"
fn=$(awk '/^_update_render_module_off_info\(\) \{/,/^}/' "$ROOT/cli/lib/nftban/cli/cmd_update.sh")
[[ -n "$fn" ]] || { no "B0 _update_render_module_off_info not found in cmd_update.sh"; echo "=== PASS=$PASS FAIL=$FAIL ==="; exit 1; }
LOG="$W/installer.log"
printf '%s\n' "2026-12-04T01:00:00Z INFO INFO_PREEXISTING_MODULE_OFF unit=nftban-rbl-check.service key=NFTBAN_RBL_ENABLED: older run" > "$LOG"
before=$(wc -l < "$LOG")
printf '%s\n' "2026-12-05T01:32:53Z INFO INFO_PREEXISTING_MODULE_OFF unit=nftban-tunnel.service key=NFTBAN_TUNNEL_ENABLED: this unit was already failed before this upgrade started; its module is switched off" >> "$LOG"
b=$(bash -c "set -Eeuo pipefail; source '$ROOT/cli/lib/nftban/lib/log_append.sh'; $fn"$'\n'"_update_render_module_off_info '$LOG' $before" 2>&1)
grep -qF 'nftban-tunnel.service was already failed before this upgrade started.' <<<"$b" \
  && grep -qF '(NFTBAN_TUNNEL_ENABLED)' <<<"$b" && grep -qF 'systemctl reset-failed nftban-tunnel.service' <<<"$b" \
  && ok "B1 this run's INFO rendered in plain words with key and reset-failed hint (strict mode)" || no "B1 render" "$b"
grep -q 'nftban-rbl-check' <<<"$b" && no "B2 a previous run's line was rendered" || ok "B2 lines before this run are ignored"
e=$(bash -c "set -Eeuo pipefail; source '$ROOT/cli/lib/nftban/lib/log_append.sh'; $fn"$'\n'"_update_render_module_off_info '$W/none.log' 0; echo rc=\$?" 2>&1)
[[ "$e" == "rc=0" ]] && ok "B3 no installer log → no output, rc 0" || no "B3 missing log" "$e"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
