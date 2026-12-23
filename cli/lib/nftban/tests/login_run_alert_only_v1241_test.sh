#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 legacy login monitor (nftban login run) is alert-only
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_run_alert_only_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241 (owner GO 2026-12-23): the deprecated foreground monitor 'nftban login run' reports and never bans. R: the REAL CLI entry (cli/sbin/nftban login run) with stub journalctl/systemctl and a genuine series of failed SSH logins (documentation IPs) prints the warning, records the threshold as ALERT ONLY and starts no ban, even with LOGIN_ACTION_MODE=ban and a LOGIN_BAN_COMMAND that would run. F: nftban_login_ban, called directly with normal word splitting, starts no ban. T: the fallback nftban_login_track_failed (nftban_login_alert.sh) sends its alert and starts no ban with a live daemon socket. S: no ban command, nft write or daemon call is left in the four legacy core files. Hermetic: temp dirs, stubs, no root, no firewall change."
# meta:input="cli/sbin/nftban,cli/lib/nftban/cli/cmd_login.sh,cli/lib/nftban/core/nftban_login*.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,bc,python3,mktemp,timeout"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,bc,python3,mktemp,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_CACHE_DIR,NFTBAN_LOG_DIR,NFTBAN_RUN_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="login_run_alert_only_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="login"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$(cd "$LIBDIR/../../sbin" && pwd)/nftban"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
for b in jq bc python3; do command -v "$b" >/dev/null 2>&1 || { echo "FAIL: $b is required"; exit 1; }; done
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/etc/conf.d/login" "$W/data" "$W/cache" "$W/log" "$W/run" "$W/bin"
PEER=203.0.113.50
# Every way to a ban ends in one of these stubs.
printf '#!/bin/bash\necho "$*" >> "%s/bans"\n' "$W" > "$W/bin/banstub"
printf '#!/bin/bash\n[[ "$1" == get ]] && exit 1\necho "nft $*" >> "%s/bans"\n' "$W" > "$W/bin/nft"
printf '#!/bin/bash\ncase "$*" in *_COMM=sshd*) cat "%s/lines";; esac\nexit 0\n' "$W" > "$W/bin/journalctl"
printf '#!/bin/bash\ncase "$*" in *suricata*) exit 3;; esac\nexit 0\n' > "$W/bin/systemctl"
printf '#!/bin/bash\nexit 0\n' > "$W/bin/logger"
cp "$W/bin/banstub" "$W/bin/nftban"
chmod +x "$W"/bin/*
for ((i=0;i<15;i++)); do jq -cn --arg m "Failed password for root from $PEER port 4242 ssh2" '{MESSAGE:$m,__CURSOR:"c"}'; done > "$W/lines"
printf 'NFTBAN_LOGIN_ALERT_ENABLED="true"\n' > "$W/etc/conf.d/login_alert.conf"
printf 'LOGIN_ENABLED="true"\nLOGIN_MODE="classic"\nLOGIN_ACTION_MODE="ban"\nLOGIN_BAN_COMMAND="%s/bin/banstub"\n' "$W" > "$W/etc/conf.d/login/main.conf"
export NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_CACHE_DIR="$W/cache" \
       NFTBAN_LOG_DIR="$W/log" NFTBAN_RUN_DIR="$W/run" NFTBAN_BIN="$W/bin/nftban" NFTBAN_NO_BANNER=1 PATH="$W/bin:$PATH"
bans(){ if [[ -f "$W/bans" ]]; then wc -l < "$W/bans"; else echo 0; fi; }

echo "=== R. real CLI entry: nftban login run ==="
rm -f "$W/bans"
timeout 90 bash "$CLI" login run >"$W/out" 2>"$W/err" </dev/null; rc=$?
[[ $rc -eq 0 ]] && ok "runs and ends with the input (rc 0)" || no "login run rc" "rc=$rc $(tail -n 2 "$W/err")"
grep -q "deprecated and operates in alert-only mode" "$W/err" && grep -q "Automatic IP blocking is disabled" "$W/err" \
  && ok "prints the deprecation and alert-only warning" || no "warning missing"
grep -qF "ALERT ONLY: login failure threshold reached by $PEER" "$W/log/login-monitor.log" 2>/dev/null \
  && ok "the failed logins are still detected and recorded" || no "no ALERT ONLY record" "$(tail -n 2 "$W/log/login-monitor.log" 2>/dev/null)"
[[ $(bans) -eq 0 ]] && ok "no ban started (LOGIN_ACTION_MODE=ban, runnable LOGIN_BAN_COMMAND)" || no "ban started" "$(bans) call(s)"

echo "=== F. nftban_login_ban, normal word splitting ==="
rm -f "$W/bans"
bash -c '_source_local(){ :; }; source "$NFTBAN_LIB_DIR/core/nftban_login.sh" >/dev/null 2>&1
  IFS=$'"'"' \t\n'"'"'; export LOGIN_ACTION_MODE=both LOGIN_BAN_COMMAND="$NFTBAN_BIN ban"
  nftban_login_ban "$1" x 900 ssh' _ "$PEER" >/dev/null 2>&1; rc=$?
[[ $rc -eq 0 && $(bans) -eq 0 ]] && ok "no ban started" || no "nftban_login_ban" "rc=$rc bans=$(bans)"

echo "=== T. fallback nftban_login_track_failed ==="
rm -f "$W/bans"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$W/run/nftband.sock"
bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_login_alert.sh" >/dev/null 2>&1
  export NFTBAN_BIN="$2/bin/nftban"; NFTBAN_LOGIN_FAILED_THRESHOLD=3; NFTBAN_LOGIN_FAILED_WINDOW=300
  W_DIR="$2"; nftban_login_send_alert(){ echo sent >> "$W_DIR/alerts"; }
  for n in 1 2 3 4; do nftban_login_track_failed user1 "$1" SSH; done' _ "$PEER" "$W" >/dev/null 2>&1
[[ -s "$W/alerts" ]] && ok "the alert is still sent" || no "no alert sent"
[[ $(bans) -eq 0 ]] && ok "no ban started" || no "ban started" "$(bans) call(s)"

echo "=== S. no enforcement call left in the legacy core files ==="
hit=$(grep -nE 'LOGIN_BAN_COMMAND|NFTBAN_BIN[^#]* ban|"\$nftban_cmd"|nftban ban |nft (add|insert|replace|create|-f)|nftban-core|socat' \
  "$LIBDIR"/core/nftban_login.sh "$LIBDIR"/core/nftban_login_alert.sh "$LIBDIR"/core/nftban_login_classic.sh "$LIBDIR"/core/nftban_login_suricata.sh \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
[[ -z "$hit" ]] && ok "none" || no "enforcement call" "$(head -n 3 <<<"$hit" | sed "s#$LIBDIR/##")"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
