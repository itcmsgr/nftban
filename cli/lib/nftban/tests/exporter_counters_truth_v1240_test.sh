#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: exporter counters read the sources that hold the truth
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="exporter_counters_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 BUG-EXPORTER-COUNTERS-WRONG-SOURCES-X1-X11. The REAL _build_legacy_dynamic (combined.json/dynamic.json) against fixtures: a fake nft returning nft -j documents (named counters, manual sets with timed and untimed elements), stats.json with an inflated interval-set permanent count, current.json, persistent-offenders files and a fake nftban-core feeds status. X1 packets_blocked_ipv4/_ipv6 = the named counters input_blacklist_manual_drop + input_blacklist_drop of ip/ip6 nftban (was 0: inline counters, chain input6); an unreadable counter -> null. X2 persistent_offenders_total = addresses in blacklist.d/30-persistent-offenders.conf (was permanent.list). X3 escalations_total = bans_by_source.persistent, successful escalations (was hard-coded 0). X4 .bans.permanent = untimed elements of blacklist_manual_* (feeds excluded). X5 bans_by_source has botscan/botguard/persistent; the REAL _nftban_exporter_bans_by_source_extra counts botscan (incl. botscan-404), botguard and persistent BANNED rows of bans.log (persistent-offenders.log is not read). A the REAL _nftban_exporter_active_bans_by_source attributes current kernel elements (manual + interval sets, both families) to one source each from blacklist.d and the newest bans.log row; an unreadable family drops its samples. X6 feed_health from the feeds authority (2 enabled, 1 enforced, 1 stale); authority absent -> null. X7 the REAL _nftban_exporter_feeds_status: enforced -> 1, master off -> 0, failing -> -1, no answer -> empty. X8 throughput.bans_total from stats/current.json. X9 set_elements lists blacklist_manual_ipv4/6. X10 registry meaning of nftban_protection_active is memory protection. Reserved documentation IPs; in-memory unit test; no traffic, no firewall change."
# meta:input="cli/lib/nftban/exporters/nftban_exporter_json_compat.sh,cli/lib/nftban/exporters/nftban_unified_exporter_collect.sh,cli/lib/nftban/data/metrics-registry.json (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,jq,awk,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,jq,awk,grep"
# meta:inventory.env_vars="NFTBAN_LOG_DIR,NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_RUN_DIR,NFTBAN_CACHE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="exporter_counters_truth_v1240_test"
# meta:ta.owner="metrics"
# meta:ta.module="exporter"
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
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq missing (precondition, not a verdict)"; exit 2; }
umask 022
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W"/{bin,lib/bin,etc/blacklist.d,log,data/stats,run,cache/metrics,fx}

# ---- fixtures: nft -j documents -------------------------------------------
ctr() { printf '{"nftables":[{"metainfo":{"json_schema_version":1}},{"counter":{"family":"%s","name":"%s","table":"nftban","handle":9,"packets":%s,"bytes":%s}}]}\n' "$1" "$2" "$3" "$(( $3 * 60 ))"; }
ctr ip  input_blacklist_manual_drop 7 > "$W/fx/ip.input_blacklist_manual_drop"
ctr ip  input_blacklist_drop        2 > "$W/fx/ip.input_blacklist_drop"
ctr ip6 input_blacklist_manual_drop 3 > "$W/fx/ip6.input_blacklist_manual_drop"
ctr ip6 input_blacklist_drop        0 > "$W/fx/ip6.input_blacklist_drop"
# manual v4: 2 untimed + 1 timed; manual v6: 1 untimed
cat > "$W/fx/ip.blacklist_manual_ipv4" <<'J'
{"nftables":[{"metainfo":{"json_schema_version":1}},{"set":{"family":"ip","name":"blacklist_manual_ipv4","table":"nftban","type":"ipv4_addr","handle":4,"flags":["timeout"],"elem":["192.0.2.10","192.0.2.11",{"elem":{"val":"198.51.100.7","timeout":7200,"expires":7100}}]}}]}
J
cat > "$W/fx/ip6.blacklist_manual_ipv6" <<'J'
{"nftables":[{"metainfo":{"json_schema_version":1}},{"set":{"family":"ip6","name":"blacklist_manual_ipv6","table":"nftban","type":"ipv6_addr","handle":4,"flags":["timeout"],"elem":["2001:db8::5"]}}]}
J
cat > "$W/bin/nft" <<'N'
#!/usr/bin/env bash
# fake nft: -j list counter|set <fam> nftban <name> -> fixture file
[[ "$1" == "-j" && "$2" == "list" ]] || exit 1
f="$FX/$4.$6"
[[ -f "$f" ]] || { echo "Error: No such file or directory" >&2; exit 1; }
cat "$f"
N
chmod +x "$W/bin/nft"

# ---- fixtures: files -------------------------------------------------------
cat > "$W/etc/blacklist.d/30-persistent-offenders.conf" <<'C'
# NFTBan persistent offenders
# >=3 bans in 24h0m0s from loginmon
192.0.2.50  # >=3 bans in 24h0m0s from loginmon
2001:db8::50  # >=3 bans in 24h0m0s from loginmon
C
printf '%s\n' "2026-12-06T10:00:00Z 192.0.2.50 loginmon 3 bans - escalated to permanent" \
              "2026-12-06T11:00:00Z 2001:db8::50 loginmon 3 bans - escalated to permanent" \
              "2026-12-06T12:00:00Z 192.0.2.51 portscan 3 bans - escalated to permanent" > "$W/log/persistent-offenders.log"
printf '%s\n' '{"throughput":{"bans_total":24,"unbans_total":1,"events_total":40,"bans_per_min":0.25},"runtime":{"goroutines":12},"daemon":{"mode":"normal"},"server":{"region":"lab"}}' > "$W/data/stats/current.json"
# stats.json: interval-set permanent inflated by feed elements (17834), history sources incl. botscan
STATS='{"blacklist":{"total":17900,"ipv4":{"permanent":17800},"ipv6":{"permanent":34}},"bans_by_source":{"login":31,"botscan":4,"botguard":1,"persistent":3},"module_status":{"feeds":1},"feeds":{"enabled":3,"loaded":3}}'
cat > "$W/lib/bin/nftban-core" <<'F'
#!/usr/bin/env bash
cat "$FEEDS_FX"
F
chmod +x "$W/lib/bin/nftban-core"
cat > "$W/fx/feeds_on.json" <<'J'
{"master":true,"feeds":[
 {"feed":"spamhaus_drop","enabled":true,"state":"fresh","last_success_at":"2026-12-06T10:00:00.123Z","entries":1200,"consecutive_failures":0,"enforcement":"enforced"},
 {"feed":"blocklistde_ssh","enabled":true,"state":"stale","last_success_at":"2026-12-03T10:00:00Z","entries":800,"consecutive_failures":2,"enforcement":"not_enforced"},
 {"feed":"tor_exits","enabled":false,"state":"disabled","last_success_at":null,"consecutive_failures":0,"enforcement":"not_enforced"}]}
J
printf '{"master":false,"feeds":[{"feed":"spamhaus_drop","enabled":true,"state":"fresh","enforcement":"not_enforced"}]}\n' > "$W/fx/feeds_off.json"
printf '{"master":true,"feeds":[{"feed":"spamhaus_drop","enabled":true,"state":"expired","consecutive_failures":3,"enforcement":"not_enforced"}]}\n' > "$W/fx/feeds_fail.json"

E=(env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FX="$W/fx" FEEDS_FX="$W/fx/feeds_on.json" NFTBAN_LIB_DIR="$W/lib"
   NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" NFTBAN_DATA_DIR="$W/data" NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache")
dyn=$("${E[@]}" bash -c '
    log_warn(){ :; }; log_error(){ :; }; log_debug(){ :; }
    nftban_nft_count_set_elements() { nft -j list set "$1" "$2" "$3" 2>/dev/null | jq "[.nftables[]?.set?.elem? // empty | .[]] | length"; }
    source "$1/exporters/nftban_exporter_json_compat.sh" || { echo SOURCE_FAILED; exit 9; }
    set +e
    _build_legacy_dynamic "$2" 1796570000' _ "$LIBDIR" "$STATS")
if ! jq -e . >/dev/null 2>&1 <<<"$dyn"; then
    no "dynamic.json is not valid JSON" "$(head -c 400 <<<"$dyn")"
fi
q() { jq -c "$1" <<<"$dyn" 2>/dev/null; }

echo "=== X1 packets blocked (named counters, chain input) ==="
[[ "$(q '.nftables.packets_blocked_ipv4')" == "9" ]] && ok "packets_blocked_ipv4 = 7 + 2 = 9" || no "packets_blocked_ipv4" "$(q '.nftables.packets_blocked_ipv4')"
[[ "$(q '.nftables.packets_blocked_ipv6')" == "3" ]] && ok "packets_blocked_ipv6 = 3 (ip6 nftban, chain input)" || no "packets_blocked_ipv6" "$(q '.nftables.packets_blocked_ipv6')"

echo "=== X2/X3 persistent offenders and escalations ==="
[[ "$(q '.ban_details.persistent_offenders_total')" == "2" ]] && ok "persistent_offenders_total = 2 (30-persistent-offenders.conf)" || no "persistent_offenders_total" "$(q '.ban_details.persistent_offenders_total')"
[[ "$(q '.ban_details.escalations_total')" == "3" ]] && ok "escalations_total = 3 (= bans_by_source.persistent, successful escalations)" || no "escalations_total" "$(q '.ban_details.escalations_total')"

echo "=== X4 permanent excludes feeds ==="
[[ "$(q '.bans.permanent')" == "3" ]] && ok ".bans.permanent = 3 untimed manual-set elements (not 17834)" || no ".bans.permanent" "$(q '.bans.permanent')"

echo "=== X5 bans_by_source ==="
[[ "$(q '.ban_details.bans_by_source | [.botscan, .botguard, .persistent]')" == "[4,1,3]" ]] && ok "bans_by_source has botscan 4, botguard 1, persistent 3" || no "bans_by_source" "$(q '.ban_details.bans_by_source')"
cat > "$W/log/bans.log" <<'L'
2026-12-06|10:00:01|botscan|192.0.2.60|XX|BANNED|exploit|a|86400|temp
2026-12-06|10:00:02|botscan-404|192.0.2.61|XX|BANNED|404 flood|b|86400|temp
2026-12-06|10:00:03|botguard|192.0.2.62|XX|BANNED|bot|c|3600|temp
2026-12-06|10:00:04|botscan|192.0.2.60|XX|UNBANNED|expired|a|0|unban
2026-12-06|10:00:05|login|192.0.2.63|XX|BANNED|ssh|d|600|temp
2026-12-06|10:00:06|persistent|192.0.2.70|XX|BANNED|>=3 bans in 24h0m0s from loginmon|e|0|permanent
2026-12-06|10:00:07|customer-rule|192.0.2.91|XX|BANNED|operator|f|3600|temp
2026-12-06|10:00:08|portscan|2001:db8::beef|XX|BANNED|block scan|g|7200|escalated
L
# persistent-offenders.log (3 lines, incl. refused promotions) must NOT be counted any more
extra=$("${E[@]}" bash -c 'source "$1/exporters/nftban_unified_exporter_collect.sh" >/dev/null 2>&1; set +e
    _nftban_exporter_bans_by_source_extra "$2/log/bans.log"' _ "$LIBDIR" "$W")
[[ "$extra" == "2 1 1" ]] && ok "collect: botscan 2 (incl. botscan-404), botguard 1, persistent 1 (bans.log rows, not persistent-offenders.log)" || no "collect bans_by_source extra" "[$extra]"

echo "=== X6 feed_health from the feeds authority ==="
[[ "$(q '.feed_health | [.total_feeds, .active_feeds, .stale_feeds]')" == "[2,1,1]" ]] && ok "feed_health total 2 / active 1 / stale 1" || no "feed_health counts" "$(q '.feed_health')"
[[ "$(q '.feed_health.last_sync_timestamp')" == "1796551200" ]] && ok "feed_health last_sync = newest enabled last_success_at" || no "feed_health last_sync" "$(q '.feed_health.last_sync_timestamp')"
[[ "$(q '.feed_health.feeds.spamhaus_drop.ips_loaded')" == "1200" ]] && ok "feed_health per-feed entries" || no "per-feed" "$(q '.feed_health.feeds')"

echo "=== X7 module_status.feeds ==="
fs() { "${E[@]}" FEEDS_FX="$1" bash -c 'source "$1/exporters/nftban_unified_exporter_collect.sh" >/dev/null 2>&1; set +e; _nftban_exporter_feeds_status' _ "$LIBDIR"; }
r="$(fs "$W/fx/feeds_on.json")|$(fs "$W/fx/feeds_off.json")|$(fs "$W/fx/feeds_fail.json")|$(fs "$W/fx/none.json")"
[[ "$r" == "1|0|-1|" ]] && ok "feeds status: enforced 1, master off 0, failing -1, no answer empty" || no "feeds status" "[$r]"

echo "=== X8 throughput from current.json ==="
[[ "$(q '.throughput.bans_total')" == "24" ]] && ok "throughput.bans_total = 24 (stats/current.json)" || no "throughput.bans_total" "$(q '.throughput')"

echo "=== X9 set_elements lists the manual sets ==="
[[ "$(q '.nftables_perf.set_elements | [.blacklist_manual_ipv4, .blacklist_manual_ipv6]')" == "[3,1]" ]] && ok "set_elements.blacklist_manual_ipv4/6 = 3/1" || no "set_elements" "$(q '.nftables_perf.set_elements')"

echo "=== unknown is never 0 ==="
rm -f "$W/fx/ip.input_blacklist_drop"; rm -f "$W/lib/bin/nftban-core"
dyn=$("${E[@]}" bash -c 'log_warn(){ :; }; log_error(){ :; }; log_debug(){ :; }
    source "$1/exporters/nftban_exporter_json_compat.sh"; set +e; _build_legacy_dynamic "$2" 1796570000' _ "$LIBDIR" "$STATS")
[[ "$(q '.nftables.packets_blocked_ipv4')" == "null" ]] && ok "unreadable counter -> packets_blocked_ipv4 null" || no "unreadable counter" "$(q '.nftables.packets_blocked_ipv4')"
[[ "$(q '.feed_health.total_feeds')" == "null" ]] && ok "no feeds authority -> feed_health null" || no "feeds authority absent" "$(q '.feed_health')"

echo "=== A. nftban_active_bans_by_source: current kernel entries by source ==="
cat > "$W/fx/ip.blacklist_manual_ipv4" <<'J'
{"nftables":[{"metainfo":{"json_schema_version":1}},{"set":{"family":"ip","name":"blacklist_manual_ipv4","table":"nftban","type":"ipv4_addr","flags":["timeout"],"elem":["192.0.2.50","192.0.2.60","192.0.2.61","192.0.2.63","192.0.2.70","192.0.2.80","192.0.2.90",{"elem":{"val":"192.0.2.91","timeout":3600,"expires":3000}}]}}]}
J
cat > "$W/fx/ip.blacklist_ipv4" <<'J'
{"nftables":[{"metainfo":{"json_schema_version":1}},{"set":{"family":"ip","name":"blacklist_ipv4","table":"nftban","type":"ipv4_addr","flags":["interval"],"elem":[{"prefix":{"addr":"203.0.113.0","len":24}},{"prefix":{"addr":"198.51.100.0","len":24}}]}}]}
J
cat > "$W/fx/ip6.blacklist_manual_ipv6" <<'J'
{"nftables":[{"metainfo":{"json_schema_version":1}},{"set":{"family":"ip6","name":"blacklist_manual_ipv6","table":"nftban","type":"ipv6_addr","elem":["2001:db8::50","2001:db8::beef"]}}]}
J
printf '{"nftables":[{"set":{"family":"ip6","name":"blacklist_ipv6","table":"nftban","type":"ipv6_addr","flags":["interval"]}}]}\n' > "$W/fx/ip6.blacklist_ipv6"
printf '%s\n' "# operator" "192.0.2.80  # manual" "198.51.100.0/24" > "$W/etc/blacklist.d/10-manual.conf"
ab() { "${E[@]}" bash -c 'source "$1/exporters/nftban_unified_exporter_collect.sh" >/dev/null 2>&1; set +e
    _nftban_exporter_active_bans_by_source "$2/log/bans.log" "$2/etc/blacklist.d"' _ "$LIBDIR" "$W" | sort | tr '\n' ';'; }
got=$(ab)
want="botguard ipv4 0;botguard ipv6 0;botscan ipv4 2;botscan ipv6 0;ddos ipv4 0;ddos ipv6 0;feeds ipv4 1;feeds ipv6 0;login ipv4 1;login ipv6 0;manual ipv4 3;manual ipv6 0;persistent ipv4 2;persistent ipv6 1;portscan ipv4 0;portscan ipv6 1;suricata ipv4 0;suricata ipv6 0;unknown ipv4 1;unknown ipv6 0;"
[[ "$got" == "$want" ]] && ok "v4: persistent 2 (file + bans.log row), botscan 2, login 1, manual 3 (blacklist.d IP + CIDR + operator label), feeds 1, unknown 1; v6: persistent 1, portscan 1" || no "active bans by source" "[$got]"
rm -f "$W/fx/ip6.blacklist_ipv6"
got=$(ab)
[[ "$got" != *ipv6* && "$got" == *"persistent ipv4 2;"* ]] && ok "an unreadable ipv6 set drops every ipv6 sample (never 0); ipv4 still emitted" || no "unreadable family" "[$got]"

echo "=== A2. v1.242: an input that cannot be read gives no sample and one warning, in the exporter's strict mode ==="
as=(); [[ $EUID -ne 0 ]] || { as=(setpriv --reuid=65534 --regid=65534 --clear-groups); chmod 755 "$W"; }
abs() { "${as[@]}" "${E[@]}" bash -c 'source "$1/exporters/nftban_unified_exporter_collect.sh" >/dev/null 2>&1; set -Eeuo pipefail; trap "echo ERR-TRAP >&2" ERR
    _nftban_exporter_active_bans_by_source "$2/log/bans.log" "$2/etc/blacklist.d"; echo went-on >&2' _ "$LIBDIR" "$W" 2>"$W/err" | sort | tr '\n' ';'; }
base=$(abs); [[ "$base" == *"manual ipv4 3;"* && "$(cat "$W/err")" == went-on ]] && ok "all inputs readable: the same values, no warning" || no "strict mode, readable" "[$base] $(cat "$W/err")"
for i in etc/blacklist.d/10-manual.conf etc/blacklist.d log/bans.log; do
    m=$(stat -c %a "$W/$i"); chmod 000 "$W/$i"; got=$(abs); chmod "$m" "$W/$i"
    [[ -z "$got" && "$(cat "$W/err")" == "WARN: nftban_active_bans_by_source is left out of this run: $W/$i cannot be read"$'\n'went-on ]] \
        && ok "$i not readable: no sample, one warning with its name, the run goes on" || no "$i not readable" "[$got] $(cat "$W/err")"
done
[[ "$(abs)" == "$base" ]] && ok "readable again: the same values as before" || no "after the repair" "[$(abs)]"
mv "$W/log/bans.log" "$W/log/b"; got=$(abs); mv "$W/log/b" "$W/log/bans.log"
[[ "$got" == *"manual ipv4"* && "$(cat "$W/err")" == went-on ]] && ok "no bans.log yet: no warning, samples stay" || no "no bans.log" "[$got] $(cat "$W/err")"

echo "=== A3. v1.242: nftban unban puts the group of a file that was written again back ==="
if [[ $EUID -eq 0 ]] && getent group nftban >/dev/null; then
    mkdir -p "$W/u/blacklist.d"; U="$W/u/blacklist.d"; echo 192.0.2.1 > "$U/99-manual.conf"; echo 192.0.2.2 > "$U/30-persistent-offenders.conf"; echo x > "$U/note.txt"
    printf '#!/bin/sh\nchgrp root "%s"/*; chmod 600 "%s"/*\n' "$U" "$U" > "$W/core"; chmod +x "$W/core"
    NFTBAN_CONFIG_DIR="$W/u" NFTBAN_LIB_DIR="$LIBDIR" bash -c 'source "$1/lib/cmd_common.sh"; source "$1/cli/cmd_unban.sh"; trap - ERR; set +eEu
        eval "cmd_get_core_binary() { echo $2; }"; nftban_cmd_unban 45.33.32.51; echo "rc=$?"' _ "$LIBDIR" "$W/core" > "$W/u.out" 2>&1
    got="$(stat -c '%U:%G %a' "$U/99-manual.conf" "$U/30-persistent-offenders.conf" "$U/note.txt" | paste -sd' ') $(tail -1 "$W/u.out")"
    [[ "$got" == "root:nftban 640 root:nftban 640 root:root 600 rc=0" ]] && ok "both lists are root:nftban 640 again, another file is left alone" || no "group after unban" "$got $(head -3 "$W/u.out")"
else echo "  [NOT_EXECUTED] group after unban (works only as root with the group nftban)"; fi

echo "=== X11 a missing value does not move the values after it (B2-003) ==="
blk() { sed -n "/^    # Pre-fill $1 variables from previous cache/,/^    fi\$/p" "$LIBDIR/exporters/nftban_unified_exporter_collect.sh"; }
prev() { # <variables to print>: the two shipped blocks on a cache with missing values
    _prev='{"firewall":{"sets_total":61,"elements_total":900},"modules":{"enabled":5,"active":4,"failed":0},"module_status":{"login":"1","portscan":"","ddos":"1","suricata":null,"feeds":"1","geoban":"0","watchdog":null,"botguard":2},"feed_health":{"sync_errors_total":3,"stale_count":1},"geoban":{"countries_blocked":7},"server":{"cpu_cores":8,"memory_total_bytes":1000,"memory_available_bytes":400,"memory_used_pct":60,"uptime_seconds":99,"disk_total_bytes":5000,"disk_used_bytes":1000,"disk_used_pct":20,"hostname":"h1","fqdn":"h1.example","os":"An OS 1","os_release":"An OS","kernel":"6.1","arch":"x86_64","cpu_model":"cpu","type":"virtual","vendor":"","model":null,"serial":"","primary_ip":"192.0.2.9","mac_address":"00:00:5e:00:53:01","subnet_mask":"24","networks":"","location":null,"nftban_version":"1.242.0"}}' \
    bash -c 'group_active() { return 1; }; f() { eval "$1"; eval "$2"; shift 2; for v in "$@"; do printf "%s=%s;" "$v" "${!v-}"; done; }; f "$@"' _ "$(blk extended)" "$(blk inventory)" "$@"; }
if [[ -z "$(blk extended)" || -z "$(blk inventory)" ]]; then no "X11 the blocks were not found in the exporter"; else
    got="$(prev module_portscan_status module_ddos_status module_suricata_status module_feeds_status module_watchdog_status module_botguard_status feeds_sync_errors cpu_cores disk_used_pct)"
    want="module_portscan_status=;module_ddos_status=1;module_suricata_status=;module_feeds_status=1;module_watchdog_status=;module_botguard_status=2;feeds_sync_errors=3;cpu_cores=8;disk_used_pct=20;"
    [[ "$got" == "$want" ]] && ok "module and server values keep their names" || no "module and server values" "$got"
    got="$(prev server_type server_vendor server_model server_serial server_primary_ip server_networks server_location nftban_version)"
    want="server_type=virtual;server_vendor=;server_model=;server_serial=;server_primary_ip=192.0.2.9;server_networks=;server_location=;nftban_version=1.242.0;"
    [[ "$got" == "$want" ]] && ok "inventory values keep their names" || no "inventory values" "$got"
fi

echo "=== X10 registry meaning ==="
d=$(jq -r '.metrics.nftban_protection_active.description // empty' "$LIBDIR/data/metrics-registry.json" 2>/dev/null)
[[ -z "$d" ]] && d=$(jq -r '.. | objects | .nftban_protection_active? // empty | .description' "$LIBDIR/data/metrics-registry.json" 2>/dev/null | sed -n 1p)
[[ "$d" == *"MEMORY protection"* ]] && ok "nftban_protection_active described as memory protection" || no "protection_active description" "$d"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
