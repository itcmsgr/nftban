#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban timers` reads each timer's systemd enablement (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="timers_enabled_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="cmd_timers.sh asked nftban_service_is_enabled whether a TIMER was enabled. That is the module-switch reader: for any name it does not know (every timer) it returns 0. So `nftban timers status` reported every timer as enabled and `nftban timers enable <timer>` printed 'already enabled' and enabled nothing (installed v1.240.0: nftban-soak.timer and nftban-update-apply.timer disabled in systemd, \"enabled\": true in `timers status --json`). Runs the REAL cmd_timers.sh with a recording systemctl stub (enabled set held in a file). Pins: status --json reports a disabled timer as enabled:false and an enabled one as enabled:true; text status says Disabled for a disabled timer; `timers enable <disabled timer>` runs `systemctl enable --now <timer>`; `timers disable <enabled timer>` runs `systemctl disable --now <timer>`. In-memory sandbox, no real systemd."
# meta:input="cli/lib/nftban/cli/cmd_timers.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,mkdir,cat,chmod,grep,jq,rm"
# meta:inventory.files="cli/lib/nftban/cli/cmd_timers.sh"
# meta:inventory.binaries="bash,mktemp,mkdir,cat,chmod,grep,jq,rm"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_NO_BANNER"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="timers_enabled_truth_v1241_test"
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
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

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
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d"
    printf 'nftban-maintenance.timer\nnftban-health.timer\n' > "$d/enabled"; : > "$d/calls"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$d" ST="$d" NFTBAN_LIB_DIR="$LIB" NFTBAN_NO_BANNER=1 SNIP="$2" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_timers.sh" >/dev/null 2>&1 || { echo "LOAD FAILED"; exit 9; }
        set +e +o pipefail
        eval "$SNIP"' 2>&1
}

echo "=== timers_enabled_truth_v1241 ==="

js="$(run j1 'cmd_timers_status_json')"
[[ "$(jq -r '.timers[] | select(.name=="nftban-soak.timer") | .enabled' <<<"$js")" == false ]] \
    && ok "J1 --json: a disabled timer is enabled:false" || no "J1 soak: $(jq -c '.timers[] | select(.name=="nftban-soak.timer")' <<<"$js" 2>&1)"
[[ "$(jq -r '.timers[] | select(.name=="nftban-maintenance.timer") | .enabled' <<<"$js")" == true ]] \
    && ok "J1 --json: an enabled timer is enabled:true" || no "J1 maintenance: $(jq -c '.timers[] | select(.name=="nftban-maintenance.timer")' <<<"$js" 2>&1)"

out="$(run t1 'cmd_timers_status')"
st="$(grep -A2 "nftban-update-apply.timer" <<<"$out")"
[[ "$st" == *"Status:"* && "$st" != *"Status:      Enabled"* ]] \
    && ok "T1 text status: a disabled timer is not shown as Enabled" || no "T1: $(grep -A2 update-apply <<<"$out" | tr '\n' '|')"

out="$(run e1 'cmd_timers_enable nftban-soak.timer; echo "rc=$?"')"
grep -qx "enable --now nftban-soak.timer" "$W/e1/calls" && ok "E1 enable <disabled timer> runs systemctl enable --now" \
    || no "E1: ${out//$'\n'/|} calls=$(tr '\n' ';' < "$W/e1/calls")"

out="$(run d1 'cmd_timers_disable nftban-health.timer <<<"y"; echo "rc=$?"')"
grep -qx "disable --now nftban-health.timer" "$W/d1/calls" && ok "D1 disable <enabled timer> runs systemctl disable --now" \
    || no "D1: ${out//$'\n'/|} calls=$(tr '\n' ';' < "$W/d1/calls")"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
