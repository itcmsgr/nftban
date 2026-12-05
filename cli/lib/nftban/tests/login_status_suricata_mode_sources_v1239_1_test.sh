#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban login status` says SSH comes from the journal in suricata/hybrid mode (v1.239.1 D2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_status_suricata_mode_sources_v1239_1_test"
# meta:type="test"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 D2 (owner 2026-12-02 decision 2: an explicit LOGIN_MODE=suricata now also runs the SSH journal watcher; the existing status must say that SSH is monitored through the journal and that Suricata EVE feeds no LoginMon detection). Runs the REAL CLI entry (cli/sbin/nftban login status, its own set -Eeuo pipefail) with fake systemctl, a socket file and a fake socat answering the modules IPC with nftband's LoginMon extra. Mode suricata and hybrid (from nftband) → the two lines; classic → neither; nftband gives no answer → neither, and Active Mode: Unavailable (v1.239.2). Configured auto + nftband classic → both modes shown separately (v1.239.1 RC O3). Hermetic: no root, no daemon, no Suricata. The real EL run (LOGIN_MODE=suricata with nftband) is an RC row."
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

status() {  # $1 = nftband LoginMon mode ("" = no answer)
  local ipc=""
  [[ -n "$1" ]] && ipc=$(jq -cn --arg m "$1" '{ok:true,data:[{name:"loginmon",enabled:true,running:true,extra:{mode:$m}}]}')
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_IPC="$ipc" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" login status 2>&1
}
L1='SSH logins: read from the systemd journal'
L2='Suricata EVE alerts: not read by LoginMon (no login detection uses them)'

out=$(status suricata)
grep -q '^Active Mode:' <<<"$out" && ok "S0 subject executed: login status reached the mode block" || no "S0 mode block missing" "$(head -c 300 <<<"$out")"
grep -qF "$L1 (also in suricata mode)" <<<"$out" && grep -qF "$L2" <<<"$out" \
  && ok "S1 nftband mode suricata → SSH from the journal + EVE not used by LoginMon" || no "S1 suricata" "$(sed -n '/^Active Mode/,+3p' <<<"$out")"
out=$(status hybrid)
grep -qF "$L1 (also in hybrid mode)" <<<"$out" && grep -qF "$L2" <<<"$out" \
  && ok "S2 nftband mode hybrid → the same two lines" || no "S2 hybrid" "$(sed -n '/^Active Mode/,+3p' <<<"$out")"
out=$(status classic)
grep -qF "$L1" <<<"$out" || grep -qF "$L2" <<<"$out" && no "S3 classic printed suricata-mode lines" || ok "S3 classic → no suricata-mode lines"
out=$(status "")
grep -qF "$L1" <<<"$out" || grep -qF "$L2" <<<"$out" && no "S4 no answer printed the lines" || ok "S4 nftband gives no answer → no source lines"
grep -q '^Active Mode: Unavailable (nftband did not answer)$' <<<"$out" && ok "S5 no answer → Active Mode: Unavailable (v1.239.2: no CLI guess)" \
  || no "S5 no answer" "$(grep -m1 'Active Mode' <<<"$out")"
# S6 (v1.239.1 RC O3): configured auto, nftband runs classic → shown separately, the daemon's mode wins.
printf 'LOGIN_MODE="auto"\n' > "$W/etc/conf.d/login/main.conf"
out=$(status classic)
grep -q '^Configured Mode: auto$' <<<"$out" && grep -q '^Active Mode: classic (reported by nftband)$' <<<"$out" \
  && ok "S6 configured auto + nftband classic → 'Configured Mode: auto' and 'Active Mode: classic (reported by nftband)'" \
  || no "S6 configured vs active" "$(grep -E '^(Configured|Active) Mode' <<<"$out" | tr '\n' '|')"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
