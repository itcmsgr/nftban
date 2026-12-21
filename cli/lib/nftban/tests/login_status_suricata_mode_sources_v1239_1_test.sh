#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban login status` says SSH comes from the journal in suricata/hybrid mode (v1.239.1 D2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_status_suricata_mode_sources_v1239_1_test"
# meta:type="test"
# meta:version="1.2.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 D2 (owner 2026-12-02 decision 2: an explicit LOGIN_MODE=suricata now also runs the SSH journal watcher; the existing status must say that SSH is monitored through the journal and that Suricata EVE feeds no LoginMon detection). Runs the REAL CLI entry (cli/sbin/nftban login status, its own set -Eeuo pipefail) with fake systemctl, a socket file and a fake socat answering the modules IPC with nftband's LoginMon extra. v1.241 row 1127 (owner 2026-12-20: LOGIN_MODE deprecated): the status prints no mode; it lists nftband's extra.input_sources (sorted, name: state) and the EVE line. S1/S2: the label suricata or hybrid changes nothing shown; S3: no input_sources → none reported yet; S4/S5: no answer → UNKNOWN and no Active/Configured Mode line; S6: a configured LOGIN_MODE is not shown. Hermetic: no root, no daemon, no Suricata. The real EL run (LOGIN_MODE=suricata with nftband) is an RC row."
# meta:input="cli/sbin/nftban,cli/lib/nftban/cli/cmd_login.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,python3"
# meta:ta.id="login_status_suricata_mode_sources_v1239_1_test"
# meta:ta.owner="loginmon"
# meta:ta.module="login-status-mode-sources"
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
[[ -f "$CLI" ]] || { echo "  FATAL: $CLI missing"; exit 2; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d/login" "$W/bin" "$W/log" "$W/run" "$W/cache" "$W/data"
printf 'NFTBAN_LOGIN_ALERT_ENABLED=true\n' > "$W/etc/conf.d/login_alert.conf"
printf 'LOGIN_MODE="classic"\n' > "$W/etc/conf.d/login/main.conf"
: > "$W/etc/nftban.conf"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$W/run/nftband.sock"
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active) for a in "$@"; do [[ "$a" == nftband* ]] && exit 0; done; exit 3 ;;
  show) echo "LoadState=not-found"; exit 0 ;;
esac
exit 0
EOF
cat > "$W/bin/socat" <<'EOF'
#!/bin/bash
cat >/dev/null
[[ -n "${FAKE_IPC:-}" ]] || exit 1
printf '%s\n' "$FAKE_IPC"
EOF
printf '#!/bin/sh\nexit 1\n' > "$W/bin/pgrep"
chmod 0755 "$W/bin"/*

status() {  # $1 = nftband LoginMon extra JSON ("" = no answer)
  local ipc=""
  [[ -n "$1" ]] && ipc=$(jq -cn --argjson e "$1" '{ok:true,data:[{name:"loginmon",enabled:true,running:true,extra:$e}]}')
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_IPC="$ipc" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" login status 2>&1
}
# v1.241 row 1127 (LOGIN_MODE deprecated): the block lists nftband's input sources, never a mode.
H='LoginMon input sources (reported by nftband):'
L2='Suricata EVE alerts: not read by LoginMon (no login detection uses them).'
blk() { sed -n "/^${H%%(*}/,/LOGIN_MODE is deprecated/p" <<<"$1"; }
SRC='"input_sources":{"journal":"OK","ftpauth":"WARN_NO_LOGS"}'

out=$(status "{\"mode\":\"suricata\",$SRC}")
grep -qF "$H" <<<"$out" && ok "S0 subject executed: login status reached the input-sources block" || no "S0 block missing" "$(head -c 300 <<<"$out")"
b1=$(blk "$out")
[[ "$(grep -E '^  (ftpauth|journal):' <<<"$b1" | tr '\n' '|')" == "  ftpauth: WARN_NO_LOGS|  journal: OK|" ]] && grep -qF "$L2" <<<"$b1" \
  && ok "S1 nftband labels suricata → its sources (ftpauth WARN_NO_LOGS, journal OK) + EVE not read by LoginMon" || no "S1" "$b1"
grep -qE 'Mode:|suricata mode|hybrid|classic' <<<"$b1" && no "S1b the block names a mode" || ok "S1b the block names no mode"
b2=$(blk "$(status "{\"mode\":\"hybrid\",$SRC}")")
[[ "$b2" == "$b1" ]] && ok "S2 nftband labels hybrid → the identical block (the label changes nothing shown)" || no "S2 hybrid" "$b2"
out=$(status '{"mode":"classic"}')
grep -q '^  none reported yet$' <<<"$(blk "$out")" && ok "S3 LoginMon answered without input_sources → 'none reported yet'" || no "S3" "$(blk "$out")"
out=$(status "")
grep -q '^  UNKNOWN (nftband did not answer)$' <<<"$(blk "$out")" && ok "S4 no answer → UNKNOWN (no CLI guess)" || no "S4 no answer" "$(blk "$out")"
grep -qE '^(Active|Configured) Mode' <<<"$out" && no "S5 an Active/Configured Mode line is still printed" || ok "S5 no Active/Configured Mode line"
# S6: a configured LOGIN_MODE no longer reaches the status (the resolver feeds legacy `login run` only).
printf 'LOGIN_MODE="hybrid"\n' > "$W/etc/conf.d/login/main.conf"
out=$(status "{\"mode\":\"classic\",$SRC}")
[[ "$(blk "$out")" == "$b1" ]] && ! grep -q 'Configured Mode' <<<"$out" \
  && ok "S6 configured LOGIN_MODE=hybrid → the same block, no configured mode shown" || no "S6" "$(blk "$out")"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
