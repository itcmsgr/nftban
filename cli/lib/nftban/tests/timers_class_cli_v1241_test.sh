#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban timers` acts per timer and reports opt-in timers by class (v1.241 row 511)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="timers_class_cli_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="Row 511 (owner model: per-timer management): `nftban timers enable` with no timer ran `systemctl enable --now` on EVERY shipped timer, opt-in ones included (update-apply, community-stats, PRO, soak); `timers disable` with no timer disabled all; `timers status` and `nftban status` ended with the generic 'To enable all timers: nftban timers enable'. Runs the REAL cmd_timers.sh and the REAL _status_section_timers with a recording systemctl stub on PATH (enabled set held in a file). Pins: enable/disable without a timer change nothing (zero enable/disable calls), return 1 and list the timers grouped by class (core / panel / opt-in / other); per-timer enable still works; status shows an opt-in timer that is off as 'off (opt-in)' and names only a core timer that is off ('nftban timers enable <timer>'); no 'enable all' hint anywhere; `nftban status` timers section does the same. Class map: cmd_timers.sh TIMER_CLASS (parity with the Go lists: internal/installer/services/timers_class_parity_v1241_test.go). In-memory sandbox, no real systemd."
# meta:input="cli/lib/nftban/cli/cmd_timers.sh, cli/lib/nftban/cli/cmd_status.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,mkdir,cat,chmod,grep,rm"
# meta:inventory.files="cli/lib/nftban/cli/cmd_timers.sh,cli/lib/nftban/cli/cmd_status.sh"
# meta:inventory.binaries="bash,mktemp,mkdir,cat,chmod,grep,rm"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_NO_BANNER"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="timers_class_cli_v1241_test"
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
# systemctl stub: every shipped timer exists; "$ST/enabled" lists the enabled (and active) ones.
cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ST/calls"
args=("$@"); unit=""
for a in "${args[@]}"; do [[ "$a" == *.timer || "$a" == *.service ]] && unit="$a"; done
case "$1" in
    list-unit-files) # one line per named timer, as systemd answers
        [[ "$unit" == *.timer ]] || exit 1
        for a in "${args[@]:1}"; do [[ "$a" != *.timer ]] || echo "$a enabled enabled"; done; exit 0 ;;
    is-enabled|is-active)
        rc=0; q=0
        for a in "${args[@]:1}"; do
            [[ "$a" == --quiet ]] && { q=1; continue; }
            [[ "$a" == -* ]] && continue
            if grep -qx "$a" "$ST/enabled"; then
                [[ $q == 1 ]] || { [[ "$1" == is-enabled ]] && echo enabled || echo active; }
            else
                rc=1; [[ $q == 1 ]] || { [[ "$1" == is-enabled ]] && echo disabled || echo inactive; }
            fi
        done
        exit $rc ;;
    show) echo ""; exit 0 ;;
    list-timers) exit 0 ;;
    enable|disable) exit 0 ;;
esac
exit 0
STUB
chmod 755 "$W/bin/systemctl"

CORE_ON='nftban-maintenance.timer
nftban-unified-exporter.timer
nftban-core-geoip.timer
nftban-core-feeds.timer
nftban-watchdog.timer
nftban-queue.timer
nftban-geoban-refresh.timer'   # nftban-health.timer is OFF on purpose

run() { # run <case> <snippet>
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d"
    printf '%s\n' "$CORE_ON" > "$d/enabled"; : > "$d/calls"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$d" ST="$d" NFTBAN_LIB_DIR="$LIB" NFTBAN_NO_BANNER=1 \
        NFTBAN_QUIET=1 SNIP="$2" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_timers.sh" >/dev/null 2>&1 || { echo "LOAD FAILED"; exit 9; }
        set +e +o pipefail
        eval "$SNIP"' 2>&1
}
calls() { grep -cE "^(enable|disable)( |$)" "$W/$1/calls" 2>/dev/null || true; }

echo "=== timers_class_cli_v1241 ==="

# E1: enable without a timer -> nothing enabled, rc 1, list by class
out="$(run e1 'nftban_cmd_timers enable </dev/null; echo "rc=$?"')"
[[ "$(calls e1)" == 0 ]] && ok "E1 enable without a timer enables nothing" || no "E1 enable calls: $(calls e1)"
grep -qx "rc=1" <<<"$out" && ok "E1 returns 1" || no "E1 rc: ${out//$'\n'/|}"
grep -q "Opt-in (off unless you enable it):" <<<"$out" && grep -q "Core (enabled by the installer):" <<<"$out" \
    && ok "E1 lists the timers by class" || no "E1 no class list: ${out//$'\n'/|}"

# D1: disable without a timer -> nothing disabled (no prompt either)
out="$(run d1 'nftban_cmd_timers disable </dev/null; echo "rc=$?"')"
[[ "$(calls d1)" == 0 ]] && grep -qx "rc=1" <<<"$out" && ok "D1 disable without a timer disables nothing, rc 1" \
    || no "D1 calls=$(calls d1): ${out//$'\n'/|}"

# E2: per-timer enable still works
out="$(run e2 'nftban_cmd_timers enable nftban-update-check.timer </dev/null; echo "rc=$?"')"
grep -q "^enable --now nftban-update-check.timer" "$W/e2/calls" && grep -qx "rc=0" <<<"$out" \
    && ok "E2 per-timer enable enables exactly that timer" || no "E2: ${out//$'\n'/|} calls=$(tr '\n' ';' < "$W/e2/calls")"
[[ "$(calls e2)" == 1 ]] && ok "E2 one enable call" || no "E2 enable calls: $(calls e2)"

# S1: timers status -> opt-in off labelled, core off named, no enable-all hint
out="$(run s1 'cmd_timers_status; echo "rc=$?"')"
[[ "$(grep -A2 "nftban-update-apply.timer" <<<"$out")" == *"off (opt-in)"* ]] && ok "S1 opt-in timer off shows 'off (opt-in)'" \
    || no "S1 opt-in label missing: $(grep -A2 update-apply <<<"$out" | tr '\n' '|')"
grep -q "nftban timers enable nftban-health.timer" <<<"$out" && ok "S1 names the core timer that is off" || no "S1 core hint missing"
grep -qE "nftban timers enable nftban-(update|community|pro|soak)" <<<"$out" && no "S1 hints an opt-in timer" || ok "S1 no hint for an opt-in timer"
grep -qiE "enable all|nftban timers enable$" <<<"$out" && no "S1 still has an enable-all hint" || ok "S1 no enable-all hint"

# N1: nftban status timers section
out="$(run n1 '
    source "$NFTBAN_LIB_DIR/cli/cmd_status.sh" >/dev/null 2>&1
    nftban_kv() { printf "%s: %s\n" "$1" "$2"; }
    _status_section_timers 0; echo "rc=$?"')"
grep -qiE "To enable all timers" <<<"$out" && no "N1 status still says 'To enable all timers'" || ok "N1 no enable-all hint in nftban status"
[[ "$(grep "update-apply" <<<"$out")" == *"off (opt-in)"* ]] \
    && ok "N1 nftban status shows update-apply as off (opt-in)" || no "N1 update-apply line: $(grep update-apply <<<"$out")"
grep -q "To enable: nftban timers enable nftban-health.timer" <<<"$out" && ok "N1 names the core timer that is off" \
    || no "N1 core hint: ${out//$'\n'/|}"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
