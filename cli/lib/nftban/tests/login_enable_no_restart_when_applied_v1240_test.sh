#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 `nftban login enable` does not restart nftband when already applied
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_enable_no_restart_when_applied_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-INSTALLER-LOGIN-ENABLE-EXIT-MINUS1-DURING-UPGRADE-WARNING: the installer runs `nftban login enable` right after it (re)started nftband; the command restarted nftband again and waited for the confirmation, exceeding the installer's 30 s command timeout (exit -1 warning). When the running nftband already reports loginmon enabled=<want> running=<want>, _nftban_login_apply_daemon_state must verify and return 0 WITHOUT a restart. When the daemon state differs, it still restarts and verifies. Stubs: systemctl (records restart; restart derives the fake daemon state from the config files), socat (modules IPC); real jq. No firewall change."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,awk,jq,python3"
# meta:inventory.files="cli/lib/nftban/cli/cmd_login.sh"
# meta:inventory.binaries="bash,grep,awk,jq,python3"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_RUN_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="login_enable_no_restart_when_applied_v1240_test"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
CMD="$REPO_ROOT/cli/lib/nftban/cli/cmd_login.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null && command -v python3 >/dev/null || { echo "SKIP: jq/python3 missing"; exit 0; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/etc/conf.d/login" "$W/run"
cat > "$W/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  is-active) [[ "$(cat "$W/active" 2>/dev/null)" == yes ]] ;;
  restart)
    echo restart >> "$W/calls"
    v=""; for f in "$W/etc/conf.d/login/main.conf" "$W/etc/conf.d/login/main.conf.local" "$W/etc/nftban.conf.local"; do
      [[ -f "$f" ]] || continue; l=$(grep -E '^LOGIN_ENABLED=' "$f" | tail -n1 || true); [[ -n "$l" ]] && v="${l#*=}"; done
    v="${v//\"/}"
    echo "$v" > "$W/daemon_state" ;;
  *) exit 0 ;;
esac
EOF
cat > "$W/bin/socat" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
s=$(cat "$W/daemon_state" 2>/dev/null || echo true)
printf '{"success":true,"data":[{"name":"loginmon","enabled":%s,"running":%s}]}\n' "$s" "$s"
EOF
chmod 755 "$W/bin/systemctl" "$W/bin/socat"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$W/run/nftband.sock"
export W NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_RUN_DIR="$W/run"

fns=$(awk '/^(_nftban_login_set_config|_nftban_login_effective_enabled|_nftban_login_apply_daemon_state|_loginmon_ipc_call)\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' "$CMD")
run(){ PATH="$W/bin:$PATH" bash -c 'eval "$1"; shift; _nftban_login_apply_daemon_state "$@"' _ "$fns" "$@" 2>&1; }
reset(){ rm -f "$W/etc/conf.d/login/main.conf.local" "$W/etc/nftban.conf.local" "$W/calls"
         printf 'LOGIN_ENABLED="true"\n' > "$W/etc/conf.d/login/main.conf"; echo yes > "$W/active"; }

echo "=== installer case: nftband just started with LoginMon enabled and running ==="
reset; echo true > "$W/daemon_state"; rc=0; out=$(run true) || rc=$?
[[ $rc -eq 0 ]] && ok "enable rc 0" || no "enable rc $rc" "$out"
[[ ! -f "$W/calls" ]] && ok "no nftband restart" || no "nftband restarted although loginmon was already enabled+running"
[[ "$out" == *"verified: nftband already reports loginmon enabled=true running=true"* ]] && ok "success is verified from the daemon answer" || no "no verified line" "$out"

echo "=== disable when the daemon already runs LoginMon disabled ==="
reset; printf 'LOGIN_ENABLED="false"\n' > "$W/etc/conf.d/login/main.conf"; echo false > "$W/daemon_state"; rc=0; out=$(run false) || rc=$?
[[ $rc -eq 0 && ! -f "$W/calls" && "$out" == *"enabled=false running=false"* ]] && ok "disable already applied: verified, no restart" || no "disable already applied" "rc=$rc out=$out"

echo "=== state differs: restart still happens and is verified ==="
reset; echo false > "$W/daemon_state"; rc=0; out=$(run true) || rc=$?
[[ $rc -eq 0 && "$(cat "$W/calls" 2>/dev/null)" == restart && "$out" == *"verified: nftband reports loginmon enabled=true running=true"* ]] \
  && ok "daemon had LoginMon off: restarted and verified" || no "state change path" "rc=$rc out=$out"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
