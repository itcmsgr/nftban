#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban enable|disable|restart timers` never act on all timers (v1.241 row 511)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="system_timers_target_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="Row 511, owner rule applied to cmd_system.sh: `nftban enable timers` ran `systemctl enable` + `start` on 14 timers including opt-in ones (update-apply, update-check, PRO); `nftban disable timers` disabled all of them; `nftban restart timers` ran `systemctl restart` on every installed timer, which STARTS a disabled one (a disabled update-apply or PRO timer then runs until reboot). Runs the REAL nftban_system_enable/disable/restart with a recording systemctl stub on PATH (enabled set held in a file). Pins: enable timers and disable timers delegate to `nftban timers enable|disable` without a timer: zero enable/disable/start/stop calls, the class list is printed, rc 1; restart timers (_nftban_timers_control restart; the dispatcher arm needs root) restarts only enabled timers and never a disabled opt-in timer. In-memory sandbox, no real systemd."
# meta:input="cli/lib/nftban/cli/cmd_system.sh, cli/lib/nftban/cli/cmd_timers.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,mkdir,cat,chmod,grep,rm"
# meta:inventory.files="cli/lib/nftban/cli/cmd_system.sh,cli/lib/nftban/cli/cmd_timers.sh"
# meta:inventory.binaries="bash,mktemp,mkdir,cat,chmod,grep,rm"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_NO_BANNER"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="system_timers_target_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="timers"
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
LIB="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ST/calls"
args=("$@"); unit=""
for a in "${args[@]}"; do [[ "$a" == *.timer ]] && unit="$a"; done
case "$1" in
    list-unit-files) [[ -n "$unit" ]] && { echo "$unit enabled enabled"; exit 0; }; exit 1 ;;
    is-enabled) grep -qx "$unit" "$ST/enabled" && { [[ " $* " == *" --quiet "* ]] || echo enabled; exit 0; }
                [[ " $* " == *" --quiet "* ]] || echo disabled; exit 1 ;;
    is-active)  grep -qx "$unit" "$ST/enabled" && { [[ " $* " == *" --quiet "* ]] || echo active; exit 0; }
                [[ " $* " == *" --quiet "* ]] || echo inactive; exit 3 ;;
esac
exit 0
STUB
chmod 755 "$W/bin/systemctl"

run() { # run <case> <snippet>
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d/etc"
    printf 'nftban-maintenance.timer\nnftban-health.timer\n' > "$d/enabled"; : > "$d/calls"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$d" ST="$d" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$d/etc" \
        NFTBAN_NO_BANNER=1 SNIP="$2" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_system.sh" >/dev/null 2>&1
        set +e +u +o pipefail; trap - ERR
        eval "$SNIP"' 2>&1
}
mut() { grep -cE "^(enable|disable|start|stop)( |$)" "$W/$1/calls" 2>/dev/null || true; }

echo "=== system_timers_target_v1241 ==="

out="$(run e1 '( nftban_system_enable timers </dev/null ); echo "rc=$?"')"
[[ "$(mut e1)" == 0 ]] && ok "E1 enable timers: no enable/start call" || no "E1 calls: $(tr '\n' ';' < "$W/e1/calls")"
grep -qx "rc=1" <<<"$out" && grep -q "Opt-in (off unless you enable it):" <<<"$out" \
    && ok "E1 enable timers: class list, rc 1" || no "E1: ${out//$'\n'/|}"

out="$(run d1 '( nftban_system_disable timers </dev/null ); echo "rc=$?"')"
[[ "$(mut d1)" == 0 ]] && grep -qx "rc=1" <<<"$out" && ok "D1 disable timers: no disable/stop call, rc 1" \
    || no "D1 calls=$(tr '\n' ';' < "$W/d1/calls"): ${out//$'\n'/|}"

out="$(run r1 '( _nftban_timers_control restart ); echo "rc=$?"')"
grep -qx "restart nftban-maintenance.timer" "$W/r1/calls" && ok "R1 restart timers restarts an enabled timer" || no "R1 no restart of an enabled timer: $(tr '\n' ';' < "$W/r1/calls")"
grep -qE "^restart nftban-(update-apply|update-check|pro-license|pro-inventory)\.timer" "$W/r1/calls" \
    && no "R1 restart started a disabled opt-in timer: $(grep '^restart' "$W/r1/calls" | tr '\n' ';')" \
    || ok "R1 restart never touches a disabled opt-in timer"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
