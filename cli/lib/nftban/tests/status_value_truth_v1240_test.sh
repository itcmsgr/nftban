#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: `nftban status` / `nftban health` report the right VALUES (srv4 review)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_value_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="Owner read-only CLI review on a production host (2026-12-06, findings F2-F6). Sources the REAL cmd_status.sh (with core/nftban_stats.sh, as the dispatcher loads it) and the REAL health renderer in a sandbox: stubbed nft JSON (reserved documentation addresses), set counts, bans.log, config and cache dir. F2: status --json enforcement_events_24h and the text Bans (24h) count only records of the last 24 hours (date AND time), not the whole bans.log (an epoch used to be compared with a date string), and nothing is written to the stats cache. F3: --json feed_ips is the number of addresses in the feed sets (prefixes and ranges expanded), not a hard-coded 0, and the text row says entries and addresses. F4: the headline says set entries, and campaign_prefix_ipv4 (own drop rule) is part of the total. F5: --json login_monitor.enabled is read the way nftband reads LOGIN_ENABLED (absent = enabled; last file wins), and the text row word is the --json login_monitor.verdict (v1.241 U16, one reader). F6: health shows no ban counter next to alert mode; in ban mode the cumulative counter is labelled lifetime. FAILS on the plain-status head before this change, PASSES after. No traffic, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_status.sh, cli/lib/nftban/core/nftban_stats.sh, cli/lib/nftban/core/nftban_health_checks_modules.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp,grep,jq,date,timeout"
# meta:inventory.files="cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/core/nftban_stats.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/tests/health_strict_harness.sh"
# meta:inventory.binaries="bash,mktemp,grep,jq,date,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LOG_DIR,NFTBAN_CACHE_DIR,VALUE_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="status_value_truth_v1240_test"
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
REPO="${VALUE_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
[[ -r "$LIB/cli/cmd_status.sh" ]] || { echo "NOT_EXECUTED: subject missing: $LIB" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq not installed" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ok   $1"; }; no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ — $2}"; }
has(){ [[ "$1" == *"$2"* ]]; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

# --- sandbox ---------------------------------------------------------------------------------
SB="$W/sb"
mkdir -p "$SB/etc/conf.d/login" "$SB/etc/conf.d/botscan" "$SB/data/botscan" "$SB/log" "$SB/cache/stats" "$SB/run" "$SB/state" "$SB/nft"
printf '# shipped default: no LOGIN_ENABLED key (nftband default = enabled)\nLOGIN_MODE="ban"\n' > "$SB/etc/conf.d/login/main.conf"

# bans.log: DATE|TIME|SOURCE|IP|COUNTRY|BANNED|REASON (local time, as the writers use)
now=$(date +%s)
rec(){ printf '%s|%s|login|%s|--|%s|test\n' "$(date -d "@$(( now - $1 ))" '+%Y-%m-%d')" "$(date -d "@$(( now - $1 ))" '+%H:%M:%S')" "$2" "$3"; }
{
    rec 3600  192.0.2.1   BANNED      # 1 h ago      -> in window
    rec 7200  192.0.2.2   BANNED      # 2 h ago      -> in window
    rec 82800 192.0.2.3   BANNED      # 23 h ago     -> in window
    rec 1800  192.0.2.1   UNBANNED    # 30 min ago   -> in window (unban)
    rec 90000 192.0.2.4   BANNED      # 25 h ago     -> outside
    rec 172800 192.0.2.5  BANNED      # 2 days ago   -> outside
    rec 864000 192.0.2.6  BANNED      # 10 days ago  -> outside
} > "$SB/log/bans.log"

# Kernel set JSON as `nft -j list set` prints it. blacklist_ipv4: 4 entries = 1 + /28 (16)
# + range of 10 + one timed element = 28 addresses. blacklist_ipv6: 2 entries = 2 addresses.
cat > "$SB/nft/blacklist_ipv4.json" <<'EOF'
{"nftables":[{"metainfo":{"version":"1.1.5","json_schema_version":1}},{"set":{"family":"ip","name":"blacklist_ipv4","table":"nftban","type":"ipv4_addr","flags":["interval","timeout"],"elem":["198.51.100.1",{"prefix":{"addr":"198.51.100.64","len":28}},{"range":["203.0.113.10","203.0.113.19"]},{"elem":{"val":"192.0.2.5","timeout":3600,"expires":1200}}]}}]}
EOF
cat > "$SB/nft/blacklist_ipv6.json" <<'EOF'
{"nftables":[{"metainfo":{"version":"1.1.5","json_schema_version":1}},{"set":{"family":"ip6","name":"blacklist_ipv6","table":"nftban","type":"ipv6_addr","flags":["interval"],"elem":["2001:db8::1","2001:db8::2"]}}]}
EOF

# run <invocation> : the REAL cmd_status.sh, loaded the way the dispatcher loads it
run(){
    env -u LOGIN_ENABLED NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$SB/log" \
        NFTBAN_DATA_DIR="$SB/data" NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_RUN_DIR="$SB/run" \
        NFTBAN_STATE_DIR="$SB/state" STATS_BAN_LOG="$SB/log/bans.log" FIX="$SB/nft" timeout 180 bash -c "
        source '$LIB/lib/env.sh' 2>/dev/null || true
        source '$LIB/core/nftban_stats.sh' 2>/dev/null || true
        source '$LIB/cli/cmd_status.sh' 2>/dev/null || true
        source '$LIB/core/nftban_output.sh' 2>/dev/null || true
        set +e +u +o pipefail; trap - ERR
        nft(){ local IFS=' '; case \"\$*\" in   # env.sh sets IFS=\$'\\n\\t'; join on spaces
                 '-j list set ip nftban blacklist_ipv4')  cat \"\$FIX/blacklist_ipv4.json\" ;;
                 '-j list set ip6 nftban blacklist_ipv6') cat \"\$FIX/blacklist_ipv6.json\" ;;
                 *) return 1 ;; esac; }
        nftban_nft_count_set(){ case \"\$1 \$3\" in
                 'ip blacklist_ipv4') echo 4 ;; 'ip blacklist_manual_ipv4') echo 5 ;;
                 'ip6 blacklist_ipv6') echo 2 ;; 'ip6 blacklist_manual_ipv6') echo 1 ;;
                 'ip campaign_prefix_ipv4') echo 3 ;; *) echo UNKNOWN ;; esac; }
        nftban_stats_count_active_bans(){ echo 15; }
        nftban_stats_count_whitelist(){ echo 0; }
        nftban_stats_unified_available(){ return 1; }
        _nftban_count_rules(){ echo 50; }
        _nftban_protection_state(){ echo PROTECTED; }
        _check_config_divergence(){ return 0; }
        _unit_is_active(){ return 0; }
        nftban_render_banner(){ :; }; nftban_banner(){ :; }
        $1" 2>&1
}

echo "=== F2: last-24h enforcement events, read-only ==="
JSON=$(run "output_json")
DOC=$(jq -c . <<<"$JSON" 2>/dev/null || true)
[[ -n "$DOC" ]] && ok "status --json parses" || no "status --json does not parse" "$(printf '%s' "$JSON" | tail -3)"
ev=$(jq -r '.firewall.enforcement_events_24h' <<<"$DOC" 2>/dev/null)
[[ "$ev" == "3" ]] && ok "F2 enforcement_events_24h = 3 (only the last 24 h)" || no "F2 enforcement_events_24h" "got '$ev', want 3 (bans.log holds 6 BANNED records)"
n=$(find "$SB/cache" -type f | wc -l)
[[ "$n" -eq 0 ]] && ok "F2 status --json wrote nothing to the cache dir" || no "F2 a read verb wrote cache files" "$(find "$SB/cache" -type f -printf '%f ')"
ACT=$(run "_status_section_activity 1")
has "$ACT" "Bans (24h).......... 3" && ok "F2 text Bans (24h) = 3" || no "F2 text Bans (24h)" "$(grep 'Bans (24h)' <<<"$ACT")"
has "$ACT" "Unbans (24h)........ 1" && ok "F2 text Unbans (24h) = 1" || no "F2 text Unbans (24h)" "$(grep 'Unbans' <<<"$ACT")"

echo "=== F3/F4: feed addresses, entries, campaign set ==="
fi_=$(jq -r '.firewall.feed_ips' <<<"$DOC" 2>/dev/null)
[[ "$fi_" == "30" ]] && ok "F3 feed_ips = 30 addresses (28 v4 incl. /28 and range + 2 v6)" || no "F3 feed_ips" "got '$fi_', want 30"
bi=$(jq -r '.firewall.banned_ips' <<<"$DOC" 2>/dev/null)
[[ "$bi" == "15" ]] && ok "F4 banned_ips = 15 entries incl. 3 campaign /24s" || no "F4 banned_ips" "got '$bi', want 15"
FW=$(run "_status_section_firewall 1")
has "$FW" "Ban entries......... 15 set entries" && ok "F4 headline says set entries (15)" || no "F4 headline" "$(grep -m2 -E 'Ban|Banned' <<<"$FW")"
has "$FW" "Automatic (feeds). 6 entries · 30 addresses" && ok "F3 feed row: entries and addresses" || no "F3 feed row" "$(grep Automatic <<<"$FW")"
has "$FW" "Campaign /24s..... 3 entries" && ok "F4 campaign set listed" || no "F4 campaign row" "$(grep -i campaign <<<"$FW")"
has "$FW" "Banned IPs" && no "F4 'Banned IPs' label still printed" || ok "F4 no 'Banned IPs' label"

echo "=== F5: LoginMon enabled — text and --json agree, nftband's rule ==="
lj=$(jq -r '.protection.login_monitor.enabled' <<<"$DOC" 2>/dev/null)
PR=$(run "_status_section_protection 1")
[[ "$lj" == "true" ]] && ok "F5 absent LOGIN_ENABLED -> json enabled=true" || no "F5 json login_monitor.enabled (key absent)" "got '$lj'"
# v1.241 U16: the text row word is the status --json verdict (same reader), not a second Bash rule.
lv=$(jq -r '.protection.login_monitor.verdict' <<<"$DOC" 2>/dev/null)
[[ -n "$lv" && "$lv" != null ]] && has "$PR" "Login Monitor....... $lv — " && ok "F5 text row word = json verdict ($lv)" || no "F5 text row (key absent)" "json verdict '$lv', $(grep 'Login Monitor' <<<"$PR")"
printf 'LOGIN_ENABLED="true"\n' > "$SB/etc/conf.d/login/main.conf.local"
printf 'LOGIN_ENABLED="false"\n' > "$SB/etc/nftban.conf.local"     # central file is read last: wins
DOC2=$(run "output_json"); lj=$(jq -r '.protection.login_monitor.enabled' <<<"$DOC2" 2>/dev/null)
lv=$(jq -r '.protection.login_monitor.verdict' <<<"$DOC2" 2>/dev/null)
PR=$(run "_status_section_protection 1")
[[ "$lj" == "false" ]] && ok "F5 central LOGIN_ENABLED=false wins -> json false" || no "F5 json (central false)" "got '$lj'"
[[ -n "$lv" && "$lv" != null && "$lv" != ACTIVE ]] && has "$PR" "Login Monitor....... $lv — " && ok "F5 central false -> text row word = json verdict ($lv), never ACTIVE" || no "F5 text (central false)" "json verdict '$lv', $(grep 'Login Monitor' <<<"$PR")"
rm -f "$SB/etc/nftban.conf.local" "$SB/etc/conf.d/login/main.conf.local"

echo "=== F6: health BotScan block — no ban counter next to alert mode ==="
# shellcheck source=cli/lib/nftban/tests/health_strict_harness.sh
source "$TEST_DIR/health_strict_harness.sh"
if hs_init "$W/hs"; then
    printf 'BOTSCAN_ENABLED="true"\nBOTSCAN_ACTION_MODE="alert"\n' > "$SB/etc/conf.d/botscan/main.conf"
    printf '{"health_state":"OK_SCANNED_BOTS_FOUND","last_run_ts":%s,"bans_emitted_total":9924}\n' "$now" > "$SB/data/botscan/runstate.json"
    H=$(NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" HS_TIMER=active hs_call _nftban_health_render_botscan 2>&1)
    has "$H" "Runtime:" || no "F6 health render produced no Runtime row" "$H"
    if has "$H" "9924" || has "$H" "bans_emitted"; then no "F6 ban counter shown next to alert mode" "$(grep -E '9924|bans_emitted' <<<"$H")"; else ok "F6 alert mode: no ban counter"; fi
    printf 'BOTSCAN_ENABLED="true"\nBOTSCAN_ACTION_MODE="ban"\n' > "$SB/etc/conf.d/botscan/main.conf"
    H=$(NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" HS_TIMER=active hs_call _nftban_health_render_botscan 2>&1)
    has "$H" "Lifetime:" && has "$H" "ban decisions=9924 (all recorded scans" && ok "F6 ban mode: counter labelled lifetime" || no "F6 ban mode lifetime row" "$(grep -E 'Runtime|Lifetime' <<<"$H")"
    rt=$(sed -n '/^ *Runtime:/p' <<<"$H")
    has "$rt" "9924" && no "F6 lifetime counter still on the last-scan row" || ok "F6 last-scan row carries no lifetime counter"
else
    no "F6 health harness could not start"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
