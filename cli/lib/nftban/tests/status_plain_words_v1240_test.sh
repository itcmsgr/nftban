#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: `nftban status` speaks plain words (owner 2026-12-06)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_plain_words_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="Owner 2026-12-06 (srv4 status block: 'I understand nothing from this'). Sources the REAL cli/lib/nftban/cli/cmd_status.sh in a sandbox (fixture config, BotScan run-state, install_state, /proc/uptime fixture via NFTBAN_STATUS_PROC_UPTIME, systemctl stub) and renders the SYSTEM, FIREWALL and PROTECTION sections. Owner acceptance arm A: uptime 4 min, last recorded BotScan scan 12m52s ago (before boot), action=alert, health DEGRADED_BACKLOG_GROWING -> Firewall PROTECTED in words, BotScan 'ON · Alerts only · Timer active', 'Current boot ... Awaiting first recorded scan', 'Before reboot', coverage Partial, the health token printed once, no enforcement/UNPROVEN wording and no Bans row next to alert mode, no unlabelled counters. Arms B (scan after boot, full coverage 31 of 31), C (action=ban, durable ban evidence -> Bans recorded Yes), C2 (action=ban, no evidence file -> UNKNOWN since v1.242, an empty file -> None recorded, not a fault), D (disabled -> OFF), E (BotGuard OFF in words), F (Local ban set, admin and module bans), G (Last install/upgrade 'Completed successfully' at minute precision UTC; Installed version CONSISTENT in words). FAILS on origin/main before v1.240 (old labels), PASSES on the fix. Sandbox only; no traffic, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_status.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp,grep,sed,jq,timeout"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/core/nftban_output.sh"
# meta:inventory.binaries="bash,mktemp,grep,sed,jq,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_STATE_DIR,NFTBAN_STATUS_PROC_UPTIME,PLAIN_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_plain_words_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${PLAIN_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_status.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq not installed" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }
has(){ [[ "$1" == *"$2"* ]]; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# systemctl stub: only nftban-botscan.timer can be active (TIMER=active); everything else inactive.
mkdir -p "$W/bin"
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/sh
[ "$1" = "is-active" ] && [ "$2" = "nftban-botscan.timer" ] && [ "${TIMER:-}" = "active" ] && exit 0
exit 3
EOF
chmod 0755 "$W/bin/systemctl"

# fixture <name> <enabled> <action|-> <health_state|-> <seconds since last scan|-> <uptime seconds>
#         <files scanned> <files deferred> <ban evidence: yes|no>  -> sandbox path
fixture(){
    local sb="$W/$1" now; now=$(date +%s)
    mkdir -p "$sb/etc/conf.d/botscan" "$sb/data/botscan" "$sb/data/state" "$sb/state" "$sb/log" "$sb/cache" "$sb/run"
    printf 'BOTSCAN_ENABLED="%s"\n' "$2" > "$sb/etc/conf.d/botscan/main.conf"
    [[ "$3" != - ]] && printf 'BOTSCAN_ACTION_MODE="%s"\n' "$3" >> "$sb/etc/conf.d/botscan/main.conf"
    if [[ "$4" != - ]]; then
        # The srv4 counters are in the fixture on purpose: the summary must not print them unlabelled.
        printf '{"enabled":true,"last_run_ts":%s,"last_duration_sec":34,"budget_hit_total":499,"bans_emitted_total":9914,"signals_emitted_total":0,"vhosts_scanned":%s,"vhosts_deferred":%s,"health_state":"%s"}\n' \
            "$(( now - $5 ))" "$7" "$8" "$4" > "$sb/data/botscan/runstate.json"
    fi
    [[ "$9" == yes ]] && printf '{"ip":"192.0.2.10","source":"botscan"}\n' > "$sb/data/state/botscan_ban_evidence.jsonl"
    printf '%s.42 1000.00\n' "$6" > "$sb/uptime"
    printf 'INSTALL_STATE=COMMITTED\nINSTALL_VERSION=1.239.2\nINSTALL_TIMESTAMP=2026-12-05T11:24:07.123456789Z\n' > "$sb/state/install_state"
    printf '%s' "$sb"
}

# render <sandbox> <timer: active|stopped> -> the SYSTEM + FIREWALL + PROTECTION sections
render(){
    env -u BOTSCAN_ACTION_MODE -u BOTSCAN_ENABLED TIMER="$2" NFTBAN_CONFIG_DIR="$1/etc" NFTBAN_LIB_DIR="$LIB" \
        NFTBAN_LOG_DIR="$1/log" NFTBAN_DATA_DIR="$1/data" NFTBAN_CACHE_DIR="$1/cache" NFTBAN_RUN_DIR="$1/run" \
        NFTBAN_STATE_DIR="$1/state" NFTBAN_STATUS_PROC_UPTIME="$1/uptime" PATH="$W/bin:$PATH" timeout 180 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/cli/cmd_status.sh' 2>/dev/null || true
        source '$LIB/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        nft(){ return 1; }
        nftban_nft_count_set(){ case \"\$3\" in blacklist_manual_ipv4) echo 3374 ;; *) echo 0 ;; esac; }
        _status_section_system PROTECTED PROTECTED 'CONSISTENT|nftban-core 1.239.2 (rpm), installed files 1.239.2|-'
        _status_section_firewall 1
        _status_section_protection 1" 2>&1
}
row(){ sed -n "/^ *$2\.\.\./p" <<<"$1"; }   # row <output> <label prefix>

echo "=== A (owner acceptance): uptime 4 min, last scan 12m52s ago (before boot), action=alert ==="
sb=$(fixture A true alert DEGRADED_BACKLOG_GROWING 772 240 12 19 no); out=$(render "$sb" active)
has "$(row "$out" Firewall)" "PROTECTED — rules loaded, nftband active" && ok "A firewall works (plain words)" || no "A firewall row" "$(row "$out" Firewall)"
has "$(row "$out" BotScan)" "DEGRADED · Alerts only · Timer active" && ok "A BotScan: DEGRADED (status --json verdict, v1.241 U16) · Alerts only · Timer active" || no "A BotScan header" "$(row "$out" BotScan)"
has "$(row "$out" Action)" "Alerts only — BotScan records detections and is not set to ban" && ok "A action explained" || no "A action row" "$(row "$out" Action)"
has "$(row "$out" 'Current boot')" "Awaiting first recorded scan" && ok "A first result of this boot is pending" || no "A Current boot row" "$(row "$out" 'Current boot')"
lr=$(sed -n '/^    Last recorded scan/p' <<<"$out")
has "$lr" "Before reboot · 12m 5" && has "$lr" "duration 34s" && ok "A last recorded scan: before reboot, 12m5Xs ago, duration 34s" || no "A last recorded scan" "$lr"
has "$(row "$out" 'Scan coverage')" "Partial — log lines were left unread [DEGRADED_BACKLOG_GROWING]" && ok "A coverage: Partial, with the cause (v1.242)" || no "A coverage" "$(row "$out" 'Scan coverage')"
n=$(grep -o 'DEGRADED_BACKLOG_GROWING' <<<"$out" | wc -l)
[[ "$n" -eq 1 ]] && ok "A the health token appears once" || no "A health token count" "$n"
bs=$(sed -n '/^  BotScan\.\.\./,/^    Details\.\.\./p' <<<"$out")
[[ -n "$bs" ]] || no "A BotScan block not found"
if has "$bs" "UNPROVEN" || has "$bs" "enforcement" || has "$bs" "Bans recorded"; then no "A ban/enforcement wording next to alert mode" "$bs"; else ok "A no ban/enforcement wording next to alert mode"; fi
if has "$bs" "9914" || has "$bs" "budget-hits" || has "$bs" "signals"; then no "A unlabelled counters still in the summary" "$bs"; else ok "A counters moved out of the summary"; fi
has "$(row "$out" Details)" "nftban botscan status" && ok "A details command" || no "A details row"

echo "=== B: scan after boot, full coverage ==="
sb=$(fixture B true alert OK_SCANNED_NO_BOTS 300 86400 31 0 no); out=$(render "$sb" active)
has "$out" "Current boot" && no "B Current boot row shown for a scan after boot" || ok "B no Current boot row (scan is from this boot)"
lr=$(sed -n '/^    Last recorded scan/p' <<<"$out")
has "$lr" "ago · duration 34s" && ! has "$lr" "Before reboot" && ok "B last recorded scan this boot" || no "B last recorded scan" "$lr"
has "$(row "$out" 'Scan coverage')" "Full — read 31 of 31 log file(s); nothing suspicious found [OK_SCANNED_NO_BOTS]" && ok "B coverage Full 31 of 31, nothing suspicious" || no "B coverage" "$(row "$out" 'Scan coverage')"

echo "=== C: action=ban with confirmed bans ==="
sb=$(fixture C true ban OK_SCANNED_BOTS_FOUND 120 86400 5 0 yes); out=$(render "$sb" active)
has "$(row "$out" BotScan)" "ACTIVE · Bans · Timer active" && ok "C BotScan: ACTIVE · Bans" || no "C header" "$(row "$out" BotScan)"
has "$(row "$out" Action)" "(action=ban)" && ok "C raw mode kept (action=ban)" || no "C action row" "$(row "$out" Action)"
has "$(row "$out" 'Bans recorded')" "Yes — BotScan bans are on record" && ok "C bans confirmed" || no "C bans row" "$(row "$out" 'Bans recorded')"

echo "=== C2: action=ban, no ban recorded ==="
sb=$(fixture C2 true ban OK_SCANNED_NO_BOTS 120 86400 5 0 no); out=$(render "$sb" active)
# v1.242 STATUS-BANS-RECORDED: no record file is UNKNOWN (this arm wanted "None recorded"); an empty one is None.
has "$(row "$out" 'Bans recorded')" "UNKNOWN — there is no ban record yet" && ok "C2 no record file = UNKNOWN" || no "C2 bans row, no file" "$(row "$out" 'Bans recorded')"
: > "$sb/data/state/botscan_ban_evidence.jsonl"; out=$(render "$sb" active)
has "$(row "$out" 'Bans recorded')" "None recorded — normal when no attack has needed a ban" && ok "C2 no ban = not a fault" || no "C2 bans row" "$(row "$out" 'Bans recorded')"

echo "=== D: BotScan disabled ==="
sb=$(fixture D false - - - 86400 0 0 no); out=$(render "$sb" stopped)
has "$(row "$out" BotScan)" "DISABLED — periodic web access-log scanning · turned off in the configuration" && ok "D BotScan DISABLED in words" || no "D header" "$(row "$out" BotScan)"
has "$out" "Last recorded scan" && no "D scan rows shown while disabled" || ok "D no scan rows while disabled"

echo "=== E/F/G: BotGuard, Local ban set, install rows (from arm D's render) ==="
# v1.241 U16: the sandbox has no validator document, so the status --json verdict is UNKNOWN (never ACTIVE/ON).
has "$(row "$out" BotGuard)" "UNKNOWN — live HTTP request protection · validator document unavailable" && ok "E BotGuard UNKNOWN without its evidence, in words" || no "E BotGuard" "$(row "$out" BotGuard)"
has "$(row "$out" 'Local ban set')" "3374 entries — admin and module bans" && ok "F Local ban set: admin and module bans" || no "F local ban set" "$(row "$out" 'Local ban set')"
has "$out" "Manual (admin)" && no "F the set is still attributed to the admin alone" || ok "F no 'Manual (admin)' label"
has "$(sed -n '/^  Last install\/upgrade/p' <<<"$out")" "Completed successfully · 2026-12-05 11:24 UTC" && ok "G last install/upgrade in words, minute precision UTC" || no "G install row" "$(sed -n '/^  Last install/p' <<<"$out")"
has "$(row "$out" 'Installed version')" "CONSISTENT — package and installed files match (1.239.2)" && ok "G installed version in words" || no "G installed version" "$(row "$out" 'Installed version')"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
