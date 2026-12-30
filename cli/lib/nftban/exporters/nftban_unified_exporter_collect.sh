#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_unified_exporter_collect"
# meta:type="exporter"
# meta:version="1.56.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Main metrics collection function (collect_all_metrics)"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_UNIFIED_EXPORTER_COLLECT_LOADED:-}" ]] && return 0
_UNIFIED_EXPORTER_COLLECT_LOADED="true"

# v1.240 rotation: bans.log window counters read the rotated copies too (functions only)
if ! declare -F nftban_banlog_window_rotated_events >/dev/null 2>&1; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_banlog_history.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_banlog_history.sh" 2>/dev/null || true
fi

# =============================================================================
# METRIC COLLECTION (Single collection for all targets)
# =============================================================================
# Groups: live, extended, inventory
# - live:      daemon, bans, memory, nftables, connections (every run)
# - extended:  module_status, feed_health, watchdog, eventbus (every 5 runs)
# - inventory: kernel, geoip, server_info, static config (every 60 runs)
# =============================================================================
# v1.238 (BUG-PROMETHEUS-MODULE-STATUS-READS-NONEXISTENT-MODULES-DIR, VM pass 2026-11-23): LoginMon runs
# inside nftband, and /etc/nftban/modules does not exist, so nftban_module_login_status was always 0.
# Its confirmed state comes from nftband's own read-only `modules` answer (permitted for the nftban
# service account), as `nftban login status` uses since v1.238: running -> 1; disabled -> 0;
# enabled but not running with an error -> -1, without an error -> 0. No answer -> empty (the metric
# is omitted and JSON is null: unknown is never published as 0).
_nftban_exporter_loginmon_status() {
    local raw="" st=""
    if raw=$(echo '{"method":"modules","params":{}}' | \
            timeout 5 socat -t 5 - "UNIX-CONNECT:${NFTBAN_RUN_DIR:-/run/nftban}/nftband.sock" 2>/dev/null) \
       && command -v jq >/dev/null 2>&1; then
        st=$(jq -r '.data[]? | select(.name=="loginmon") | "\(.enabled) \(.running) \(.last_error // "" | length)"' <<<"$raw" 2>/dev/null) || st=""
    fi
    case "$st" in
        "true true "*)  echo 1 ;;
        "false "*)      echo 0 ;;
        "true false 0") echo 0 ;;
        "true false "*) echo -1 ;;
        *)              echo "" ;;
    esac
}

# v1.240 X5 (BUG-EXPORTER-COUNTERS-WRONG-SOURCES-X1-X11): nftban_bans_by_source left out botscan and
# botguard (srv4: ~44k of 110k bans attributed to no source) and persistent.
# _nftban_exporter_bans_by_source_extra <bans.log> -> "botscan botguard persistent"
#   BANNED rows of the live bans.log, the same scope as the other sources; the label family before
#   ':' (botscan-404 -> botscan). persistent = rows with source "persistent": from v1.240 a
#   successful escalation writes one BANNED row (timeout 0) and only on success (#1655).
#   persistent-offenders.log is NOT read here: it is written before the ban, so it also holds
#   refused / exempt promotions. bans.log unreadable -> "0 0 0" is never printed: the caller sees
#   empty fields and keeps its own defaults (the block runs only when bans.log exists).
_nftban_exporter_bans_by_source_extra() {
    local bl="$1"
    [[ -r "$bl" ]] || return 0
    awk -F'|' '$6 == "BANNED" { s = $3; sub(/:.*/, "", s)
            if (s ~ /^botscan/) b++; else if (s == "botguard") g++; else if (s == "persistent") p++ }
        END { printf "%d %d %d\n", b, g, p }' "$bl" 2>/dev/null || true
}

# v1.240 (portal contract row nftban_active_bans_by_source, lead 2026-12-06):
# _nftban_exporter_active_bans_by_source <bans.log> <blacklist.d dir>
#   -> lines "<source> <ipv4|ipv6> <count>": CURRENT elements of the kernel ban sets
#   (blacklist_manual_ipv4/6 and blacklist_ipv4/6), each attributed to ONE source:
#     1. listed in blacklist.d/30-persistent-offenders.conf          -> persistent
#     2. the newest BANNED row for that exact element in bans.log   -> its label family:
#          login (loginmon, login-monitor, nftban-sshd, sshd, ssh, dovecot, exim, postfix, vsftpd,
#          proftpd, pureftpd, directadmin, cpanel), portscan*, ddos*, botscan*, botguard, suricata,
#          persistent, feeds (feeds, feed, blacklist, threat-intel, geoban); any other label is an
#          operator label -> manual (bansource.Resolve: an operator command may use any label)
#     3. listed in another blacklist.d/*.conf                        -> manual
#     4. an interval-set element with no record                      -> feeds (the interval sets
#          hold feed and blacklist.d CIDR content; blacklist.d was matched in 1/3)
#     5. a manual-set element with no record                         -> unknown
#   Every source of the closed enum is printed for a family whose two sets were read (a measured
#   0 is 0). A family whose sets could not be read prints nothing (the samples are dropped).
#   The daemon's source index is not used: backend.Ban (module and CLI bans) records no
#   provenance there, so it labels nearly every element "unknown" (lab2: 3840 of 3841).
#   v1.242: bans.log (when it exists), the folder and every *.conf file are read before anything is
#   printed. When one of them cannot be read, no sample is printed (never 0, never another source)
#   and one warning on stderr names it; nftban_active_bans does not depend on these files.
#   Limits: bans.log is the live file only (an element banned before the last rotation and not in
#   blacklist.d counts as unknown / feeds); a row written with an expanded IPv6 form (PortScan before
#   v1.240) does not match the kernel's compressed form.
_NFTBAN_ACTIVE_SOURCES="login portscan ddos botscan botguard suricata persistent manual feeds unknown"
_nftban_exporter_active_bans_by_source() {
    local bl="$1" bdir="$2" spec lab f st kind raw els="" okfam=" " recs="" bad="" names="" c part
    command -v nft >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
    for lab in ipv4 ipv6; do
        local ok=1 part=""
        for spec in "blacklist_manual hash" "blacklist interval"; do
            IFS=$' \t\n' read -r st kind <<<"$spec"
            f=ip; [[ "$lab" == ipv6 ]] && f=ip6
            raw=$(nft -j list set "$f" nftban "${st}_${lab}" 2>/dev/null) || { ok=0; break; }
            part+=$(jq -r --arg l "$lab" --arg k "$kind" '
                [.nftables[]?.set? | select(. != null)] | if length != 1 then error("no set") else .[0] end
                | .elem[]?
                | (if type == "object" and has("elem") then .elem.val else . end)
                | (if type == "string" then .
                   elif type == "object" and has("prefix") then "\(.prefix.addr)/\(.prefix.len)"
                   elif type == "object" and has("range") then "\(.range[0])-\(.range[1])"
                   else tostring end)
                | "E \($l) \($k) \(.)"' < <(printf '%s\n' "$raw" 2>/dev/null) 2>/dev/null) || { ok=0; break; }
            part+=$'\n'
        done
        (( ok )) || continue
        okfam+="$lab "
        els+="$part"
    done
    [[ "$okfam" == " " ]] && return 0
    if [[ -e "$bl" || -L "$bl" || ! -x "${bl%/*}" ]]; then
        recs=$(awk -F'|' '$6 == "BANNED" { print "B " $4 " " $3 }' "$bl" 2>/dev/null) || bad="$bl"
    fi
    names=$(ls -1 -- "$bdir" 2>/dev/null) || bad="$bdir"
    while [[ -z "$bad" ]] && IFS= read -r c; do
        [[ "$c" == *.conf ]] || continue
        part=$(awk -v k="$([[ "$c" == 30-persistent-offenders.conf ]] && echo P || echo M)" \
            '$1 !~ /^#/ && NF { print k " " $1 }' "$bdir/$c" 2>/dev/null) || bad="$bdir/$c"
        recs+=$'\n'"$part"
    done <<< "$names"
    if [[ -n "$bad" ]]; then
        echo "WARN: nftban_active_bans_by_source is left out of this run: $bad cannot be read" >&2
        return 0
    fi
    printf '%s\n%s\n' "$recs" "$els" | awk -v fams="$okfam" -v srcs="$_NFTBAN_ACTIVE_SOURCES" '
        function family(s) {
            sub(/:.*/, "", s); s = tolower(s)
            if (s ~ /^(login|loginmon|login-monitor|nftban-sshd|sshd|ssh|dovecot|exim|postfix|vsftpd|proftpd|pureftpd|directadmin|cpanel)$/) return "login"
            if (s ~ /^portscan/) return "portscan"
            if (s ~ /^ddos/) return "ddos"
            if (s ~ /^botscan/) return "botscan"
            if (s == "botguard" || s == "suricata" || s == "persistent") return s
            if (s ~ /^(feeds|feed|blacklist|threat-intel|geoban)$/) return "feeds"
            return "manual"
        }
        $1 == "B" { last[$2] = $3; next }
        $1 == "P" { pers[$2] = 1; next }
        $1 == "M" { man[$2] = 1; next }
        $1 == "E" {
            e = $4
            if (e in pers) src = "persistent"
            else if (e in last) src = family(last[e])
            else if (e in man) src = "manual"
            else if ($3 == "interval") src = "feeds"
            else src = "unknown"
            n[src " " $2]++
        }
        END {
            ns = split(srcs, S, " "); nf = split(fams, F, " ")
            for (i = 1; i <= nf; i++) for (j = 1; j <= ns; j++) printf "%s %s %d\n", S[j], F[i], n[S[j] " " F[i]] + 0
        }'
}

# v1.240 (BUG-EXPORTER-MODULE-STATUS-READS-NONEXISTENT-ETC-MODULES-ALWAYS-0): nftban_module_{portscan,
# ddos,suricata,geoban,watchdog}_status read ${NFTBAN_CONFIG_DIR}/modules/<m>.conf and nftban-<m>.timer;
# neither exists, so every value was 0. _nftban_exporter_module_status <module> -> 1 | 0 | "" uses the
# shared module rule (lib/module_authority.sh nftban_module_effective_enabled) with the mapping the
# portal payload uses (nftban_unified_exporter_export.sh): 1 = enabled, 0 = disabled (configured state).
# Empty (no sample, JSON null, never 0): an applicable config file exists but cannot be read, the rule
# is unavailable or answers unknown, or watchdog (two runtime authorities,
# CONFIG-WATCHDOG-DUAL-RUNTIME-AUTHORITY-SPLIT).
_nftban_exporter_module_status() {
    local m="$1" key="" rc=0 f cfg="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    [[ "$m" == watchdog ]] && return 0
    declare -F nftban_module_effective_enabled >/dev/null 2>&1 || return 0
    for f in "$cfg/conf.d/$m/main.conf" "$cfg/conf.d/$m/main.conf.local" "$cfg/nftban.conf.local"; do
        [[ -e "$f" && ! -r "$f" ]] && return 0
    done
    [[ "$m" == suricata ]] && key="SURICATA_ENABLED"
    # shellcheck disable=SC2086  # empty key = omit the argument
    nftban_module_effective_enabled "$m" $key >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) echo 1 ;; 1) echo 0 ;; esac
    return 0
}

# v1.240 X7 (BUG-EXPORTER-COUNTERS-WRONG-SOURCES-X1-X11): feeds module status from the feeds
# authority, `nftban-core feeds status --json` (what `nftban feeds status` prints):
#   master off, or no feed enabled                         -> 0
#   master on and at least one enabled feed enforced       -> 1
#   master on, feeds enabled, none enforced, a feed failing -> -1
#   master on, feeds enabled, none enforced, none failing  -> 0 (e.g. waiting for the first sync)
# No answer / unparseable -> empty (the metric is omitted and JSON is null).
_nftban_exporter_feeds_status() {
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" raw=""
    [[ -x "$core" ]] && command -v jq >/dev/null 2>&1 || { echo ""; return 0; }
    raw=$(timeout 15 "$core" feeds status --json 2>/dev/null) || raw=""
    jq -r 'if (.master | type) != "boolean" or (.feeds | type) != "array" then ""
           elif .master == false then "0"
           else [.feeds[] | select(.enabled == true)] as $e
             | if ($e | length) == 0 then "0"
               elif ([$e[] | select(.enforcement == "enforced")] | length) > 0 then "1"
               elif ([$e[] | select((.consecutive_failures // 0) > 0 or .state == "expired" or .state == "missing" or .state == "damaged")] | length) > 0 then "-1"
               else "0" end
           end' < <(printf '%s\n' "$raw" 2>/dev/null) 2>/dev/null || echo ""
}

collect_all_metrics() {
    local collection_groups="${1:-live extended inventory}"
    log_debug "Collecting metrics (groups: $collection_groups)..."

    local metrics=""
    # v1.229.11 (BUG-EXPORTER-TEXTFILE-CLIENT-SIDE-TIMESTAMPS-REJECT-ENTIRE-FILE).
    #
    # $timestamp is still used for CALCULATIONS below (uptime, rate deltas, state
    # files). What was removed is the per-sample EXPOSITION TIMESTAMP that used to
    # be appended to every metric line:
    #
    #     metrics+="nftban_daemon_up $status $timestamp\n"     <- 211 lines did this
    #
    # PROVEN on lab2 with prometheus-node-exporter 1.7.0:
    #     node_textfile_scrape_error 1
    #     "contains unsupported client-side timestamps, SKIPPING ENTIRE FILE"
    # Control, same file without the suffix: metric served, scrape_error 0.
    #
    #   A REJECTED FILE IS NOT A DEGRADED FILE. IT IS NO DATA AT ALL.
    #
    # So every nftban metric was silently discarded at the collector on any host
    # using the canonical textfile surface.
    #
    # SECOND defect in the same construct: exposition timestamps are MILLISECONDS,
    # `date +%s` is SECONDS. Read as ms they land in 1970 — ~56 years stale, which
    # would make any freshness model classify everything STALE forever.
    # ⛔ Do NOT "fix" that by multiplying by 1000: the file stays rejected either way.
    #
    # Observation freshness must be an EXPLICIT metric VALUE (lane 4.2), never the
    # exposition timestamp field.
    #   THE OBSERVATION TIME IS DATA, NOT METADATA.
    local timestamp
    timestamp=$(date +%s)

    # Helper: check if a group is active
    # shellcheck disable=SC2076  # Literal match intended (not regex)
    group_active() { [[ " $collection_groups " =~ " $1 " ]]; }

    # =========================================================================
    # CACHE PRE-FILL: Preserve extended/inventory data across live-only runs
    # =========================================================================
    # On live-only runs, extended (firewall, modules, etc.) and inventory
    # (server hostname, version, etc.) variables would default to 0/"unknown".
    # Pre-fill from previous stats.json so the JSON cache stays accurate.
    # =========================================================================
    local _prev_cache="${NFTBAN_CACHE_DIR:-/var/cache/nftban}/metrics/stats.json"
    local _prev=""
    if [[ -f "$_prev_cache" ]]; then
        _prev=$(cat "$_prev_cache" 2>/dev/null) || _prev=""
    fi

    # =========================================================================
    # LIVE METRICS (every run - 60s)
    # =========================================================================
    local pid=0 status=0 uptime=0
    # Memory metrics (declared at function level for JSON cache access)
    local rss=0 fds=0 threads=0
    # Network metrics (declared at function level for JSON cache access)
    local total_rx_mbps=0 total_tx_mbps=0 peak_rx=0 peak_tx=0
    local conn_active=0 conn_established=0 conn_time_wait=0
    # Network totals for Zabbix compatibility
    local total_rx_bytes=0 total_tx_bytes=0 total_rx_packets=0 total_tx_packets=0
    local total_rx_errors=0 total_tx_errors=0 total_rx_dropped=0 total_tx_dropped=0
    local total_errors=0 total_dropped=0 bandwidth_in_bps=0 bandwidth_out_bps=0
    # Kernel metrics (declared at function level for JSON cache access)
    local conntrack_entries=0 conntrack_max=0 conntrack_utilization=0
    local softnet_drops_total=0 softnet_drops_rate=0
    # Whitelist metrics (declared at function level for JSON cache access - LIVE group)
    # v1.231.0: initialised UNKNOWN, not 0. When the LIVE group does not run,
    # these are values nobody measured; a 0 here was published as a measurement.
    local whitelist_v4=UNKNOWN whitelist_v6=UNKNOWN
    # Feeds metrics (declared at function level for JSON cache access - LIVE group)
    local feeds_enabled=0 feeds_loaded=0 feeds_failed=0
    local feeds_ips=0 feeds_ipv4_total=0 feeds_ipv6_total=0
    # Blacklist active counts (declared at function level for JSON cache and EXTENDED group)
    # v1.231.0: UNKNOWN until something establishes them — see the whitelist note.
    local active_v4=UNKNOWN active_v6=UNKNOWN active_total=UNKNOWN
    local blacklist_v4_perm=UNKNOWN blacklist_v4_temp=UNKNOWN
    local blacklist_v6_perm=UNKNOWN blacklist_v6_temp=UNKNOWN
    # v1.150 F3: manual hash-set subset (blacklist_manual_ipv4/_ipv6), exposed in
    # the cache so the cache-hit dashboard can surface it. IPv4 + IPv6 symmetric.
    # v1.231.0: UNKNOWN until measured, consistent with active_*/whitelist_*.
    local manual_v4=UNKNOWN manual_v6=UNKNOWN
    if group_active "live"; then

        # --- Daemon Metrics ---
        local version
        version=$(cat "${NFTBAN_LIB_DIR}/VERSION" 2>/dev/null | head -1 || echo "unknown")

        if systemctl is-active nftband.service &>/dev/null; then
            status=1
            pid=$(cat "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/nftband.pid" 2>/dev/null || echo "0")
            # v1.143.1 EXPORTER-PHASE-3 (Site B): bound the systemd dbus
            # query with `timeout 2s`. Pre-v1.143.1 the bare
            # `systemctl show … --value 2>/dev/null || echo ""` could not
            # survive a SIGTERM mid-systemctl-show — the `||` fallback
            # only triggers on non-zero exit, but SIGTERM kills the bash
            # subshell BEFORE `||` evaluates. The v1.139.1 ERR trap pinned
            # this exact line as rc=143 on ub2604 (Ubuntu 26.04 LTS)
            # during the v1.142.0 fleet rollout (`collect.sh:89`).
            # `timeout 2s` caps the dbus query at ~40× p99 healthy latency
            # so SIGTERM has time to land cleanly on `start_time=""` via
            # the `|| echo ""` fallback. Scope: V1_143_EXPORTER_EXIT2_
            # PHASE_3_SCOPE.md §4.2 Option (a) Site B; operator-selected
            # SELECT_V1_143_EXPORTER_PHASE_3_SITE_B = bounded-timeout,
            # SELECT_V1_143_EXPORTER_PHASE_3_TIMEOUT_SECONDS = 2.
            local start_time=""
            start_time=$(timeout 2s systemctl show nftband.service -p ActiveEnterTimestamp --value 2>/dev/null || echo "")
            if [[ -n "$start_time" ]]; then
                local start_epoch
                start_epoch=$(date -d "$start_time" +%s 2>/dev/null || echo "$timestamp")
                uptime=$((timestamp - start_epoch))
            fi
        fi
        local mode
        mode=$(cat "${NFTBAN_RUN_DIR}/mode" 2>/dev/null || echo "normal")

        metrics+="nftban_daemon_up $status\n"
        metrics+="nftban_version_info{version=\"$version\"} 1\n"
        metrics+="nftban_mode_info{mode=\"$mode\"} 1\n"
        # Zabbix-specific: send version and mode as string values (template expects these)
        metrics+="nftban.version.info |STRING|$version\n"
        metrics+="nftban.mode.info |STRING|$mode\n"
        metrics+="nftban_uptime_seconds $uptime\n"
        metrics+="nftban_pid $pid\n"

        # --- Panel Detection ---
        local panel="none"
        if [[ -d /usr/local/cpanel ]] && [[ -f /usr/local/cpanel/cpanel ]]; then
            panel="cpanel"
        elif [[ -d /usr/local/psa ]] && command -v plesk &>/dev/null; then
            panel="plesk"
        elif [[ -d /usr/local/directadmin ]] && [[ -f /usr/local/directadmin/directadmin ]]; then
            panel="directadmin"
        elif [[ -d /usr/local/cwpsrv ]]; then
            panel="cwp"
        elif [[ -d /usr/local/CyberCP ]]; then
            panel="cyberpanel"
        elif command -v hestia &>/dev/null || [[ -d /usr/local/hestia ]]; then
            panel="hestia"
        elif [[ -d /usr/local/vesta ]]; then
            panel="vesta"
        elif [[ -d /usr/local/interworx ]]; then
            panel="interworx"
        fi
        metrics+="nftban_panel_info{panel=\"$panel\"} 1\n"
        # Zabbix string metric for host inventory
        metrics+="nftban.server.panel |STRING|$panel\n"

        # --- Ban Metrics (SINGLE SOURCE OF TRUTH: nft_schema.sh centralized counting) ---
        # These metrics align with nftban_stats.sh dashboard requirements
        # Variables declared at function level: active_v4/v6, blacklist_v4/v6_perm/temp
        if declare -f nftban_nft_count_all_sets_cached >/dev/null 2>&1; then
            # v1.32.0: Use daemon cache (0 kernel calls), falls back to kernel
            local counts_json
            counts_json=$(nftban_nft_count_all_sets_cached 2>/dev/null || echo '{}')

            if [[ -n "$counts_json" ]] && command -v jq &>/dev/null; then
                # v1.32.0: Handle both daemon cache format and legacy kernel format
                if echo "$counts_json" | jq -e '.sets' &>/dev/null; then
                    # Daemon cache format: .sets.<setname>.count
                    # v1.33.0: Sum interval (feeds) + hash (manual) sets
                    # v1.231.0: `// 0` fires for an ABSENT or null field, so a
                    # set the daemon is not tracking was published as holding
                    # zero elements. Default to UNKNOWN and let the sample be
                    # withheld instead.
                    local bl_interval_v4 bl_manual_v4 bl_interval_v6 bl_manual_v6
                    bl_interval_v4=$(echo "$counts_json" | jq -r '.sets.blacklist_ipv4.count // "UNKNOWN"')
                    bl_manual_v4=$(echo "$counts_json" | jq -r '.sets.blacklist_manual_ipv4.count // "UNKNOWN"')
                    bl_interval_v6=$(echo "$counts_json" | jq -r '.sets.blacklist_ipv6.count // "UNKNOWN"')
                    bl_manual_v6=$(echo "$counts_json" | jq -r '.sets.blacklist_manual_ipv6.count // "UNKNOWN"')
                    active_v4=$(nftban_count_sum "$bl_interval_v4" "$bl_manual_v4")
                    active_v6=$(nftban_count_sum "$bl_interval_v6" "$bl_manual_v6")
                    # v1.150 F3: expose the manual subset (already summed into active_*).
                    manual_v4=$bl_manual_v4
                    manual_v6=$bl_manual_v6
                    # perm/temp: computed below for every source (v1.237)
                else
                    # Legacy kernel format: .blacklist.ipv4
                    # v1.231.0: nftban_nft_count_all_sets now renders an
                    # unestablished count as JSON null, and `// 0` treats null
                    # as absent — converting "could not read" straight back
                    # into "zero bans" one hop after the library refused to.
                    active_v4=$(echo "$counts_json" | jq -r '.blacklist.ipv4 // "UNKNOWN"')
                    active_v6=$(echo "$counts_json" | jq -r '.blacklist.ipv6 // "UNKNOWN"')
                    # v1.150 F3: legacy format omitted the manual hash set — fold it in for
                    # parity with the other branches (.blacklist.*.total = interval + manual)
                    # and expose the subset. IPv4 + IPv6 symmetric.
                    manual_v4=$(echo "$counts_json" | jq -r '.blacklist_manual.ipv4 // .sets.blacklist_manual_ipv4.count // "UNKNOWN"')
                    manual_v6=$(echo "$counts_json" | jq -r '.blacklist_manual.ipv6 // .sets.blacklist_manual_ipv6.count // "UNKNOWN"')
                    active_v4=$(nftban_count_sum "$active_v4" "$manual_v4")
                    active_v6=$(nftban_count_sum "$active_v6" "$manual_v6")
                    # v1.152 (13.10): the legacy `.blacklist.<fam>` format carries NO
                    # perm/temp split; `manual_v*` stays a labeled SUBSET of total
                    # (operator decision SELECT_V152_1310_MANUAL_SEMANTICS=subset-of-total).
                    # perm/temp: computed below for every source (v1.237)
                fi
            fi
        elif command -v nft &>/dev/null; then
            # Fallback: Use direct nft_schema.sh counting functions
            # v1.33.0: Sum interval (feeds) + hash (manual) sets
            # v1.231.0 (P1S-C): these helpers emit UNKNOWN when the kernel could
            # not be read. `|| echo 0` never fired for that case — the helper
            # exits 0 while printing UNKNOWN — and the sums below then resolved
            # UNKNOWN as a variable name, publishing 0 bans (or aborting the
            # exporter under `set -u`, which is in force here). Both outcomes
            # reach a dashboard as "this host is not blocking anything".
            local fb_interval_v4 fb_manual_v4 fb_interval_v6 fb_manual_v6
            fb_interval_v4=$(nftban_nft_count_set ip nftban blacklist_ipv4 2>/dev/null || echo UNKNOWN)
            fb_manual_v4=$(nftban_nft_count_set ip nftban blacklist_manual_ipv4 2>/dev/null || echo UNKNOWN)
            fb_interval_v6=$(nftban_nft_count_set ip6 nftban blacklist_ipv6 2>/dev/null || echo UNKNOWN)
            fb_manual_v6=$(nftban_nft_count_set ip6 nftban blacklist_manual_ipv6 2>/dev/null || echo UNKNOWN)
            active_v4=$(nftban_count_sum "$fb_interval_v4" "$fb_manual_v4")
            active_v6=$(nftban_count_sum "$fb_interval_v6" "$fb_manual_v6")
            # v1.150 F3: expose the manual subset (already summed into active_*).
            manual_v4=$fb_manual_v4
            manual_v6=$fb_manual_v6
        fi

        # v1.237 (BUG-STATS-TIMED-MANUAL-BANS-COUNTED-AS-PERMANENT): one perm/temp split for every
        # count source. The daemon-cache and legacy branches used to publish temp=0 / perm=total, and
        # the nft fallback counted timed elements in the interval set only. Timed bans live in the
        # manual sets (CLI --timeout, module bans) as well as the interval sets (timed CIDR bans).
        # temp = timed elements in the interval + manual set of each family, read from the kernel with
        # the streaming per-element count; perm = active - temp, only when both are established.
        # Measured cost (lab2): 6-19 ms per set, ~8 MB peak.
        if command -v nft &>/dev/null && declare -f nftban_nft_count_set_with_timeout >/dev/null 2>&1; then
            blacklist_v4_temp=$(nftban_count_sum \
                "$(nftban_nft_count_set_with_timeout ip nftban blacklist_ipv4 2>/dev/null || echo UNKNOWN)" \
                "$(nftban_nft_count_set_with_timeout ip nftban blacklist_manual_ipv4 2>/dev/null || echo UNKNOWN)")
            blacklist_v6_temp=$(nftban_count_sum \
                "$(nftban_nft_count_set_with_timeout ip6 nftban blacklist_ipv6 2>/dev/null || echo UNKNOWN)" \
                "$(nftban_nft_count_set_with_timeout ip6 nftban blacklist_manual_ipv6 2>/dev/null || echo UNKNOWN)")
        else
            blacklist_v4_temp=UNKNOWN
            blacklist_v6_temp=UNKNOWN
        fi
        # perm = active - temp, but only when BOTH operands are established. Subtracting an
        # unknown temp count from a known total would present every ban as permanent.
        if nftban_count_is_known "$active_v4" && nftban_count_is_known "$blacklist_v4_temp"; then
            blacklist_v4_perm=$((active_v4 - blacklist_v4_temp))
            [[ $blacklist_v4_perm -lt 0 ]] && blacklist_v4_perm=0
        else
            blacklist_v4_perm=UNKNOWN
        fi
        if nftban_count_is_known "$active_v6" && nftban_count_is_known "$blacklist_v6_temp"; then
            blacklist_v6_perm=$((active_v6 - blacklist_v6_temp))
            [[ $blacklist_v6_perm -lt 0 ]] && blacklist_v6_perm=0
        else
            blacklist_v6_perm=UNKNOWN
        fi
        active_total=$(nftban_count_sum "$active_v4" "$active_v6")

        # v1.231.0 (P1S-C): publish a sample ONLY for a count that was actually
        # established. An UNKNOWN sample is dropped, which in both Prometheus
        # and Zabbix means "no data for this interval" — a state both systems
        # already model, alert on, and distinguish from a real zero. Emitting 0
        # instead asserts a measurement that was never taken, and a `== 0` alert
        # on "host is not blocking anything" cannot then fire.
        _emit_count() { # $1=metric name  $2=value
            nftban_count_is_known "$2" || return 0
            metrics+="$1 $2\n"
        }

        _emit_count "nftban_active_count" "$active_total"
        # Zabbix-specific: nftban.blocks.total is what the template expects
        _emit_count "nftban_blocks_total" "$active_total"
        # Prometheus-style with labels (for Prometheus)
        _emit_count "nftban_active_bans{family=\"ipv4\"}" "$active_v4"
        _emit_count "nftban_active_bans{family=\"ipv6\"}" "$active_v6"
        # Zabbix-specific: separate keys without labels (template expects nftban.active.bans)
        _emit_count "nftban.active.bans" "$active_total"
        _emit_count "nftban.active.bans.ipv4" "$active_v4"
        _emit_count "nftban.active.bans.ipv6" "$active_v6"

        # Perm/temp breakdown (aligned with nftban stats dashboard)
        _emit_count "nftban_blacklist_ipv4_perm" "$blacklist_v4_perm"
        _emit_count "nftban_blacklist_ipv4_temp" "$blacklist_v4_temp"
        _emit_count "nftban_blacklist_ipv6_perm" "$blacklist_v6_perm"
        _emit_count "nftban_blacklist_ipv6_temp" "$blacklist_v6_temp"

        # --- Whitelist Metrics (moved to LIVE for real-time consistency with nftban stats) ---
        # Use fast JSON API for O(1) counting (same as blacklist)
        # v1.231.0 (P1S-C): the `=0` normalisations below were applied to the
        # SAME branch that catches UNKNOWN, so an unreadable whitelist was
        # published as "0 IPs are whitelisted" — a figure an operator may act
        # on by re-adding entries that are in fact already present.
        whitelist_v4=UNKNOWN
        whitelist_v6=UNKNOWN
        # v1.32.0: Prefer cached counting (0 kernel calls)
        if declare -f nftban_nft_count_set_cached >/dev/null 2>&1; then
            whitelist_v4=$(nftban_nft_count_set_cached whitelist_ipv4 2>/dev/null) || whitelist_v4=UNKNOWN
            whitelist_v6=$(nftban_nft_count_set_cached whitelist_ipv6 2>/dev/null) || whitelist_v6=UNKNOWN
        elif declare -f nftban_nft_count_set_elements >/dev/null 2>&1; then
            # v1.47.0: Use normalized wrapper for cross-distro nft JSON compatibility
            whitelist_v4=$(nftban_nft_count_set_elements ip nftban whitelist_ipv4) || whitelist_v4=UNKNOWN
            whitelist_v6=$(nftban_nft_count_set_elements ip6 nftban whitelist_ipv6) || whitelist_v6=UNKNOWN
        fi
        nftban_count_is_known "$whitelist_v4" || whitelist_v4=UNKNOWN
        nftban_count_is_known "$whitelist_v6" || whitelist_v6=UNKNOWN
        _emit_count "nftban_whitelist{family=\"ipv4\"}" "$whitelist_v4"
        _emit_count "nftban_whitelist{family=\"ipv6\"}" "$whitelist_v6"
        _emit_count "nftban_whitelist_total" "$(nftban_count_sum "$whitelist_v4" "$whitelist_v6")"

        # --- Botguard Metrics (LIVE - real-time bot classification set counts) ---
        # v1.231.0 (P1S-C / FU-5): these six started at 0 and were only ever
        # overwritten on a successful read, so an absent counts document, an
        # absent jq, an unrecognised shape or a jq call killed mid-pipeline all
        # published six zeros plus a zero total — an assertion that BotGuard
        # classified nothing, which is exactly what a healthy idle host reports.
        # They now start at UNKNOWN and the `// 0` defaults are gone: a field
        # that is null or missing in the counts document is an unestablished
        # count, not a measured zero.
        local bg_suspect=UNKNOWN bg_pending=UNKNOWN bg_allow=UNKNOWN
        local bg_grey=UNKNOWN bg_ban=UNKNOWN bg_emergency=UNKNOWN
        if [[ -n "${counts_json:-}" ]] && command -v jq &>/dev/null; then
            if echo "$counts_json" | jq -e '.sets' &>/dev/null; then
                # v1.32.0: Daemon cache format — .sets.http_bot_suspect.count
                # UNKNOWN is ABSORBING: if either family is unestablished the
                # pair total is unestablished, because a total that silently
                # omits one family is a fabricated total, not a partial one.
                bg_suspect=$(echo "$counts_json"   | jq -r '[.sets.http_bot_suspect.count,   .sets.http_bot_suspect6.count]   | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_suspect=UNKNOWN
                bg_pending=$(echo "$counts_json"   | jq -r '[.sets.http_bot_pending.count,   .sets.http_bot_pending6.count]   | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_pending=UNKNOWN
                bg_allow=$(echo "$counts_json"     | jq -r '[.sets.http_bot_allow.count,     .sets.http_bot_allow6.count]     | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_allow=UNKNOWN
                bg_grey=$(echo "$counts_json"      | jq -r '[.sets.http_bot_grey.count,      .sets.http_bot_grey6.count]      | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_grey=UNKNOWN
                bg_ban=$(echo "$counts_json"       | jq -r '[.sets.http_bot_ban.count,       .sets.http_bot_ban6.count]       | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_ban=UNKNOWN
                bg_emergency=$(echo "$counts_json" | jq -r '[.sets.http_bot_emergency.count, .sets.http_bot_emergency6.count] | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_emergency=UNKNOWN
            else
                # Legacy kernel format: .botguard.suspect.ipv4
                # v1.143.1 EXPORTER-PHASE-3 (Site A): validate the legacy-
                # kernel `.botguard` shape ONCE before reading the six
                # per-counter values, then put `|| <var>=0` belt-and-
                # suspenders on every individual jq call. Pre-v1.143.1 the
                # six bare `bg_X=$(echo "$counts_json" | jq -r '…')`
                # pipelines each opened a bash subshell that could die to
                # SIGTERM mid-pipeline. The v1.139.1 ERR trap pinned this
                # on srv1 (CentOS Stream 10) at `collect.sh:232` during
                # the v1.142.0 fleet rollout. The locals at the top of
                # this block initialize all six bg_* to 0, so if the
                # validity gate fails or any individual jq call is killed
                # by SIGTERM, the affected counter stays at the safe
                # default. Scope: V1_143_EXPORTER_EXIT2_PHASE_3_SCOPE.md
                # §4.1 Option (a); operator-selected
                # SELECT_V1_143_EXPORTER_PHASE_3_SITE_A =
                #   single-validity-gate-plus-belt-and-suspenders.
                # v1.231.0 (FU-5): the belt-and-suspenders fallback is still
                # here, but it now falls back to UNKNOWN. A jq killed by SIGTERM
                # mid-pipeline did not measure zero — it did not measure.
                if echo "$counts_json" | jq -e '.botguard' &>/dev/null; then
                    bg_suspect=$(echo "$counts_json"   | jq -r '[.botguard.suspect.ipv4,   .botguard.suspect.ipv6]   | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_suspect=UNKNOWN
                    bg_pending=$(echo "$counts_json"   | jq -r '[.botguard.pending.ipv4,   .botguard.pending.ipv6]   | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_pending=UNKNOWN
                    bg_allow=$(echo "$counts_json"     | jq -r '[.botguard.allow.ipv4,     .botguard.allow.ipv6]     | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_allow=UNKNOWN
                    bg_grey=$(echo "$counts_json"      | jq -r '[.botguard.grey.ipv4,      .botguard.grey.ipv6]      | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_grey=UNKNOWN
                    bg_ban=$(echo "$counts_json"       | jq -r '[.botguard.ban.ipv4,       .botguard.ban.ipv6]       | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_ban=UNKNOWN
                    bg_emergency=$(echo "$counts_json" | jq -r '[.botguard.emergency.ipv4, .botguard.emergency.ipv6] | if all(type=="number") then add else "UNKNOWN" end' 2>/dev/null) || bg_emergency=UNKNOWN
                fi
            fi
            # Validate numeric — anything else is an unestablished count, NOT 0.
            nftban_count_is_known "$bg_suspect"   || bg_suspect=UNKNOWN
            nftban_count_is_known "$bg_pending"   || bg_pending=UNKNOWN
            nftban_count_is_known "$bg_allow"     || bg_allow=UNKNOWN
            nftban_count_is_known "$bg_grey"      || bg_grey=UNKNOWN
            nftban_count_is_known "$bg_ban"       || bg_ban=UNKNOWN
            nftban_count_is_known "$bg_emergency" || bg_emergency=UNKNOWN
        fi
        # Publication decision is _emit_count's: an UNKNOWN sample is WITHHELD,
        # which Prometheus and Zabbix both model as no-data for the interval and
        # already alert on. Publishing 0 instead would assert a measurement that
        # was never taken, and a `== 0` alert could not then fire.
        _emit_count "nftban_botguard_set_count{category=\"suspect\"}" "$bg_suspect"
        _emit_count "nftban_botguard_set_count{category=\"pending\"}" "$bg_pending"
        _emit_count "nftban_botguard_set_count{category=\"allow\"}" "$bg_allow"
        _emit_count "nftban_botguard_set_count{category=\"grey\"}" "$bg_grey"
        _emit_count "nftban_botguard_set_count{category=\"ban\"}" "$bg_ban"
        _emit_count "nftban_botguard_set_count{category=\"emergency\"}" "$bg_emergency"
        _emit_count "nftban_botguard_total_tracked" \
            "$(nftban_count_sum "$bg_suspect" "$bg_pending" "$bg_allow" "$bg_grey" "$bg_ban" "$bg_emergency")"

        # --- Feeds Metrics (moved to LIVE for real-time consistency with nftban stats) ---
        # Check for feed data files in /var/lib/nftban/feeds/ (primary) or /var/cache/nftban/feeds/
        # Per-feed details: name, IP count, IPv4/IPv6 breakdown
        local feeds_json="["  # JSON array for Zabbix LLD/discovery
        local feeds_json_first=1
        if should_collect_component "feeds"; then
            local feeds_data_dir="${NFTBAN_DATA_DIR}/feeds"
            [[ ! -d "$feeds_data_dir" ]] && feeds_data_dir="${NFTBAN_CACHE_DIR}/feeds"

            if [[ -d "$feeds_data_dir" ]]; then
                for feed_file in "$feeds_data_dir"/*.txt "$feeds_data_dir"/*.list; do
                    [[ -f "$feed_file" ]] || continue
                    ((feeds_enabled++)) || true  # Prevent set -e failure when var starts at 0
                    ((feeds_loaded++)) || true
                    local total_count v4_count v6_count
                    total_count=$(wc -l < "$feed_file" 2>/dev/null || echo "0")
                    v4_count=$(grep -cE '^[0-9]+\.' "$feed_file" 2>/dev/null) || v4_count=0
                    v6_count=$(grep -cE '^[0-9a-fA-F]*:' "$feed_file" 2>/dev/null) || v6_count=0
                    feeds_ips=$((feeds_ips + total_count))
                    feeds_ipv4_total=$((feeds_ipv4_total + v4_count))
                    feeds_ipv6_total=$((feeds_ipv6_total + v6_count))

                    # Extract feed name from filename (e.g., sshblacklist.txt -> sshblacklist)
                    local feed_name
                    feed_name=$(basename "$feed_file" | sed 's/\.\(txt\|list\)$//')
                    # Per-feed Prometheus metrics
                    metrics+="nftban_feed_ips{name=\"$feed_name\"} $total_count\n"
                    metrics+="nftban_feed_ipv4{name=\"$feed_name\"} $v4_count\n"
                    metrics+="nftban_feed_ipv6{name=\"$feed_name\"} $v6_count\n"
                    # Build JSON for Zabbix discovery
                    [[ $feeds_json_first -eq 0 ]] && feeds_json+=","
                    feeds_json_first=0
                    feeds_json+="{\"name\":\"$feed_name\",\"ips\":$total_count,\"ipv4\":$v4_count,\"ipv6\":$v6_count}"
                done
            fi
        fi
        feeds_json+="]"
        metrics+="nftban_feeds_enabled $feeds_enabled\n"
        metrics+="nftban_feeds_loaded $feeds_loaded\n"
        metrics+="nftban_feeds_failed $feeds_failed\n"
        metrics+="nftban_feeds_ips_total $feeds_ips\n"
        metrics+="nftban_feeds_ipv4_total $feeds_ipv4_total\n"
        metrics+="nftban_feeds_ipv6_total $feeds_ipv6_total\n"
        # Zabbix: JSON with all feeds for LLD/dashboard
        metrics+="nftban.feeds.details |STRING|$feeds_json\n"

        # --- Time-based ban stats (from log) ---
        # Format: DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON
        # v1.240 rotation (owner GO 2026-12-06): the WINDOW counters (5m, 1h, 24h, 7d, 30d,
        # unique_ips_24h, *_24h by source and reason) read bans.log AND the rotated copies that
        # can hold the last 30 days (numbered or dated, plain or .gz; mtime bound), each event
        # once (dedup rule: lib/nftban_banlog_history.sh nftban_banlog_window_rotated_events).
        # They read only bans.log before, so every rotation dropped them toward 0.
        # The ALL-TIME counters keep their meaning: they count the LIVE bans.log only, i.e.
        # "since the last rotation of bans.log" (nftban_bans_total, nftban_unique_ips_total,
        # nftban_bans_by_source, and the event-bus fallback below). They drop at each rotation.
        local bans_log="${NFTBAN_LOG_DIR}/bans.log"
        if [[ -f "$bans_log" ]]; then
            # Single awk pass for time windows, source breakdown, reason breakdown, AND unique IPs.
            # Input 1 (rot=1): the rotated copies' in-window events (none when nothing rotated
            # in the last 30 days); input 2 (rot=0): the live bans.log.
            local stats
            stats=$( { if declare -F nftban_banlog_window_rotated_events >/dev/null 2>&1; then
                           nftban_banlog_window_rotated_events "$bans_log" "$((timestamp - 2592000))"
                       fi; } | awk -F'|' -v now="$timestamp" '
                BEGIN {
                    # Time window counters
                    h1=0; h24=0; d7=0; d30=0; m5=0; total=0
                    # Source counters (all time)
                    src_login=0; src_portscan=0; src_ddos=0
                    src_manual=0; src_feeds=0; src_suricata=0
                    # Source counters (24h)
                    src_login_24h=0; src_portscan_24h=0; src_ddos_24h=0
                    src_manual_24h=0; src_feeds_24h=0; src_suricata_24h=0
                    # Reason counters (24h) - common SSH reasons
                    rsn_ssh_invalid_user=0; rsn_ssh_preauth_disconnect=0
                    rsn_ssh_auth_failure=0; rsn_module_ban=0; rsn_other=0
                }
                {
                    # Parse date to epoch (DATE|TIME format)
                    if ($1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
                        # New format: 2026-01-25|14:30:45|source|ip|country|status|reason
                        # Pure awk: convert "YYYY-MM-DD" "HH:MM:SS" to epoch via mktime()
                        # v1.240 rotation (CPU: up to 30 days of rows per run): non-BANNED rows
                        # are skipped before the time is parsed, and mktime() runs once per
                        # minute (start of the minute + the seconds), not once per row.
                        if ($6 != "BANNED") next
                        mk = $1 " " substr($2, 1, 5)
                        if (!(mk in mkmin)) {
                            split($1, d, "-")
                            split($2, t, ":")
                            mkmin[mk] = mktime(d[1] " " d[2] " " d[3] " " t[1] " " t[2] " 0")
                        }
                        epoch = mkmin[mk] + substr($2, 7, 2)
                        source = $3
                        ip = $4
                        status = $6
                        reason = $7
                    } else if ($1 ~ /^[0-9]+$/) {
                        # Old format: epoch timestamp
                        epoch = $1
                        source = $2
                        ip = $3
                        status = "BANNED"
                        reason = ""
                    } else {
                        next
                    }

                    # Only count BANNED entries
                    if (status != "BANNED") next

                    age = now - epoch
                    if (age < 0) next  # Future timestamps

                    # Time windows
                    if (age <= 300)     m5++
                    if (age <= 3600)    h1++
                    if (age <= 86400)   { h24++; unique_24h[ip]=1 }
                    if (age <= 604800)  d7++
                    if (age <= 2592000) d30++

                    # All-time counters: the live bans.log only (since the last rotation)
                    if (!rot) {
                        total++
                        unique_all[ip]=1

                        # Source breakdown (all time)
                        if (source == "login")    src_login++
                        if (source == "portscan") src_portscan++
                        if (source == "ddos")     src_ddos++
                        if (source == "manual")   src_manual++
                        if (source == "feeds")    src_feeds++
                        if (source == "suricata") src_suricata++
                    }

                    # Source breakdown (24h)
                    if (age <= 86400) {
                        if (source == "login")    src_login_24h++
                        if (source == "portscan") src_portscan_24h++
                        if (source == "ddos")     src_ddos_24h++
                        if (source == "manual")   src_manual_24h++
                        if (source == "feeds")    src_feeds_24h++
                        if (source == "suricata") src_suricata_24h++

                        # Reason breakdown (24h only - for attack pattern analysis)
                        if (reason == "ssh_invalid_user")      rsn_ssh_invalid_user++
                        else if (reason == "ssh_preauth_disconnect") rsn_ssh_preauth_disconnect++
                        else if (reason == "ssh_auth_failure") rsn_ssh_auth_failure++
                        else if (reason == "module_ban")       rsn_module_ban++
                        else if (reason != "")                 rsn_other++
                    }
                }
                END {
                    # Output: time_stats | source_stats_total | source_stats_24h | unique_ips | reason_stats_24h
                    printf "%d %d %d %d %d %d ", m5, h1, h24, d7, d30, total
                    printf "%d %d %d %d %d %d ", src_login, src_portscan, src_ddos, src_manual, src_feeds, src_suricata
                    printf "%d %d %d %d %d %d ", src_login_24h, src_portscan_24h, src_ddos_24h, src_manual_24h, src_feeds_24h, src_suricata_24h
                    printf "%d %d ", length(unique_24h), length(unique_all)
                    printf "%d %d %d %d %d\n", rsn_ssh_invalid_user, rsn_ssh_preauth_disconnect, rsn_ssh_auth_failure, rsn_module_ban, rsn_other
                }
            ' rot=1 - rot=0 "$bans_log" 2>/dev/null || echo "0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0")

            # Parse all stats (including reason breakdown)
            IFS=$' \t\n' read -r bans_5m bans_1h bans_24h bans_7d bans_30d bans_total \
                     src_login src_portscan src_ddos src_manual src_feeds src_suricata \
                     src_login_24h src_portscan_24h src_ddos_24h src_manual_24h src_feeds_24h src_suricata_24h \
                     unique_ips_24h unique_ips_total \
                     rsn_ssh_invalid_user rsn_ssh_preauth_disconnect rsn_ssh_auth_failure rsn_module_ban rsn_other \
                     <<< "$stats"

            local rate
            rate=$(echo "scale=2; $bans_5m / 5" | bc 2>/dev/null || echo "0")
            [[ "$rate" == .* ]] && rate="0${rate}"  # JSON requires leading zero

            # Time window metrics
            metrics+="nftban_bans_last_1h $bans_1h\n"
            metrics+="nftban_bans_last_24h $bans_24h\n"
            metrics+="nftban_bans_7d $bans_7d\n"
            metrics+="nftban_bans_30d $bans_30d\n"
            metrics+="nftban_bans_total $bans_total\n"
            metrics+="nftban_throughput_bans_per_minute $rate\n"

            # Bans by source (total)
            metrics+="nftban_bans_by_source{source=\"login\"} $src_login\n"
            metrics+="nftban_bans_by_source{source=\"portscan\"} $src_portscan\n"
            metrics+="nftban_bans_by_source{source=\"ddos\"} $src_ddos\n"
            metrics+="nftban_bans_by_source{source=\"manual\"} $src_manual\n"
            metrics+="nftban_bans_by_source{source=\"feeds\"} $src_feeds\n"
            metrics+="nftban_bans_by_source{source=\"suricata\"} $src_suricata\n"
            # v1.240 X5: botscan, botguard, persistent (see _nftban_exporter_bans_by_source_extra)
            IFS=$' \t\n' read -r src_botscan src_botguard src_persistent \
                < <(_nftban_exporter_bans_by_source_extra "$bans_log") || true
            [[ "${src_botscan:-}" =~ ^[0-9]+$ ]] || src_botscan=0
            [[ "${src_botguard:-}" =~ ^[0-9]+$ ]] || src_botguard=0
            [[ "${src_persistent:-}" =~ ^[0-9]+$ ]] || src_persistent=0
            metrics+="nftban_bans_by_source{source=\"botscan\"} $src_botscan\n"
            metrics+="nftban_bans_by_source{source=\"botguard\"} $src_botguard\n"
            metrics+="nftban_bans_by_source{source=\"persistent\"} $src_persistent\n"

            # Bans by source (24h) - for trend analysis
            metrics+="nftban_bans_by_source_24h{source=\"login\"} $src_login_24h\n"
            metrics+="nftban_bans_by_source_24h{source=\"portscan\"} $src_portscan_24h\n"
            metrics+="nftban_bans_by_source_24h{source=\"ddos\"} $src_ddos_24h\n"
            metrics+="nftban_bans_by_source_24h{source=\"manual\"} $src_manual_24h\n"
            metrics+="nftban_bans_by_source_24h{source=\"feeds\"} $src_feeds_24h\n"
            metrics+="nftban_bans_by_source_24h{source=\"suricata\"} $src_suricata_24h\n"

            # Bans by reason (24h) - for attack pattern analysis
            # Common SSH ban reasons from nftband daemon
            metrics+="nftban_bans_by_reason_24h{reason=\"ssh_invalid_user\"} ${rsn_ssh_invalid_user:-0}\n"
            metrics+="nftban_bans_by_reason_24h{reason=\"ssh_preauth_disconnect\"} ${rsn_ssh_preauth_disconnect:-0}\n"
            metrics+="nftban_bans_by_reason_24h{reason=\"ssh_auth_failure\"} ${rsn_ssh_auth_failure:-0}\n"
            metrics+="nftban_bans_by_reason_24h{reason=\"module_ban\"} ${rsn_module_ban:-0}\n"
            metrics+="nftban_bans_by_reason_24h{reason=\"other\"} ${rsn_other:-0}\n"

            # Unique IPs (aligned with nftban_stats.sh)
            metrics+="nftban_unique_ips_24h ${unique_ips_24h:-0}\n"
            metrics+="nftban_unique_ips_total ${unique_ips_total:-0}\n"
        fi

        # --- Memory Metrics ---
        # Variables declared at function level for JSON cache access
        local goroutines=0
        if [[ -n "$pid" ]] && [[ "$pid" != "0" ]] && [[ -d "/proc/$pid" ]]; then
            rss=$(awk '/VmRSS/ {print $2 * 1024}' "/proc/$pid/status" 2>/dev/null || echo "0")
            fds=$(ls -1 "/proc/$pid/fd" 2>/dev/null | wc -l) || fds=0
            fds=${fds//[[:space:]]/}  # strip whitespace from wc -l
            threads=$(awk '/Threads/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo "0")

            metrics+="nftban_proc_rss_bytes $rss\n"
            metrics+="nftban_open_fds $fds\n"
            metrics+="nftban_threads $threads\n"

            # Daemon CPU and Memory percentage (from ps)
            local daemon_cpu_pct=0 daemon_mem_pct=0 daemon_vsz=0
            local ps_output
            ps_output=$(ps -p "$pid" -o %cpu,%mem,vsz --no-headers 2>/dev/null || echo "0 0 0")
            if [[ -n "$ps_output" ]]; then
                daemon_cpu_pct=$(echo "$ps_output" | awk '{print $1}')
                daemon_mem_pct=$(echo "$ps_output" | awk '{print $2}')
                daemon_vsz=$(echo "$ps_output" | awk '{print $3 * 1024}')  # VSZ in bytes
            fi
            metrics+="nftban.daemon.cpu_percent $daemon_cpu_pct\n"
            metrics+="nftban.daemon.mem_percent $daemon_mem_pct\n"
            metrics+="nftban.daemon.vsz_bytes $daemon_vsz\n"

            # Goroutines (for Go-based daemon)
            # Try to read from daemon stats file first, then estimate from threads
            local daemon_stats="${NFTBAN_RUN_DIR}/nftband.stats"
            if [[ -f "$daemon_stats" ]]; then
                goroutines=$(jq -r '.goroutines // 0' "$daemon_stats" 2>/dev/null || echo "0")
            fi
            # Fallback: use thread count as approximation if goroutines not available.
            # NOTE: this value feeds the JSON stats cache further below (the
            # "goroutines" field), NOT the Prometheus .prom output.
            [[ "$goroutines" == "0" || -z "$goroutines" ]] && goroutines=$threads
            # L1 fix (2026-07-06, EXPORTER-GOROUTINES-DUP): nftban_runtime_goroutines is
            # emitted EXACTLY ONCE, from the authoritative live-IPC path below
            # (`nftban watchdog stats --json` -> .runtime.goroutines). It is deliberately
            # NOT emitted here — on a healthy daemon this proc/stats-file path and the
            # live-IPC path both fired into the same .prom, producing a duplicate series
            # that node_exporter/promtool reject (blanking all NFTBan metrics).
            # nftban_threads (emitted above) already covers the thread-count use case.

            # --- Memory Leak Detection Metrics ---
            # Calculate memory growth rate (MB/hour) for leak detection
            local uptime_sec growth_rate_mb_h baseline_mb=15 memory_pressure=0
            uptime_sec=$(ps -p "$pid" -o etimes= 2>/dev/null | tr -d ' ' || echo "0")
            if [[ $uptime_sec -gt 3600 ]]; then
                local current_mb=$((rss / 1024 / 1024))
                local uptime_hours=$((uptime_sec / 3600))
                local growth_mb=$((current_mb - baseline_mb))
                [[ $growth_mb -lt 0 ]] && growth_mb=0
                growth_rate_mb_h=$((growth_mb / uptime_hours))
            else
                growth_rate_mb_h=0
            fi
            metrics+="nftban.daemon.memory_growth_rate $growth_rate_mb_h\n"
            metrics+="nftban.daemon.uptime_seconds $uptime_sec\n"

            # Cgroup memory pressure (cgroup v2)
            local pressure_file="/sys/fs/cgroup/system.slice/nftband.service/memory.pressure"
            if [[ -f "$pressure_file" ]]; then
                memory_pressure=$(awk '/^some/ {gsub(/avg10=/, ""); printf "%.0f", $2}' "$pressure_file" 2>/dev/null || echo "0")
            fi
            metrics+="nftban.daemon.memory_pressure $memory_pressure\n"

            # Memory health status (0=ok, 1=warning, 2=critical)
            local memory_health=0
            local rss_mb=$((rss / 1024 / 1024))
            if [[ $rss_mb -gt 300 ]] || [[ $growth_rate_mb_h -gt 50 ]] || [[ $memory_pressure -gt 80 ]]; then
                memory_health=2  # critical
            elif [[ $rss_mb -gt 100 ]] || [[ $memory_pressure -gt 50 ]]; then
                memory_health=1  # warning
            fi
            metrics+="nftban.daemon.memory_health $memory_health\n"
        fi

        # --- Event Bus Metrics (Phase 3) ---
        local eventbus_events_total=0
        local eventbus_events_ban=0 eventbus_events_unban=0 eventbus_events_login_fail=0
        # v1.239 (B14 G2): no ddos_detected / portscan_detected series. Nothing in the
        # daemon publishes eventbus.EventDDoSDetected or eventbus.EventPortscan (both are
        # subscribe-only), so those two values were ALWAYS 0 — a false zero a dashboard
        # reads as "no attacks". Not exported until a producer exists.
        local eventbus_events_suricata_alert=0 eventbus_events_feed_sync=0
        local eventbus_events_dropped_total=0
        local eventbus_queue_size=0
        local eventbus_handlers_total=0

        # Try to read from eventbus stats file first
        local eventbus_stats="${NFTBAN_RUN_DIR}/eventbus.stats"
        if [[ -f "$eventbus_stats" ]]; then
            # Read stats from eventbus.stats if available
            eventbus_events_total=$(jq -r '.events_total // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_events_ban=$(jq -r '.events_by_type.ban // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_events_unban=$(jq -r '.events_by_type.unban // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_events_login_fail=$(jq -r '.events_by_type.login_fail // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_events_suricata_alert=$(jq -r '.events_by_type.suricata_alert // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_events_feed_sync=$(jq -r '.events_by_type.feed_sync // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_events_dropped_total=$(jq -r '.events_dropped_total // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_queue_size=$(jq -r '.queue_size // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            eventbus_handlers_total=$(jq -r '.handlers_total // 0' "$eventbus_stats" 2>/dev/null || echo "0")
            nftban_uint_vars eventbus_events_total eventbus_events_ban eventbus_events_unban eventbus_events_login_fail \
                eventbus_events_suricata_alert eventbus_events_feed_sync eventbus_events_dropped_total \
                eventbus_queue_size eventbus_handlers_total
        else
            # Fallback: derive event counts from ban log
            if [[ -f "$bans_log" ]]; then
                # Count BANNED entries as ban events, UNBANNED as unban events.
                # v1.240 rotation: an all-time estimate, kept on the LIVE bans.log only ("since
                # the last rotation", like nftban_bans_total); it has no time window to complete.
                eventbus_events_ban=$(grep -c "|BANNED|" "$bans_log" 2>/dev/null) || eventbus_events_ban=0
                eventbus_events_unban=$(grep -c "|UNBANNED|" "$bans_log" 2>/dev/null) || eventbus_events_unban=0
                # Estimate total events from ban activity
                eventbus_events_total=$((eventbus_events_ban + eventbus_events_unban))
            fi

            # Fallback: check queue files for queue size
            local queue_total=0
            for queue_file in "${NFTBAN_RUN_DIR}"/*.queue; do
                [[ -f "$queue_file" ]] || continue
                local queue_count
                queue_count=$(wc -l < "$queue_file" 2>/dev/null | tr -d '[:space:]')
                [[ -z "$queue_count" || ! "$queue_count" =~ ^[0-9]+$ ]] && queue_count=0
                queue_total=$((queue_total + queue_count))
            done
            eventbus_queue_size=$queue_total
        fi

        # Export Event Bus metrics
        metrics+="nftban_eventbus_events_total $eventbus_events_total\n"
        metrics+="nftban_eventbus_events_by_type{type=\"ban\"} $eventbus_events_ban\n"
        metrics+="nftban_eventbus_events_by_type{type=\"unban\"} $eventbus_events_unban\n"
        metrics+="nftban_eventbus_events_by_type{type=\"login_fail\"} $eventbus_events_login_fail\n"
        metrics+="nftban_eventbus_events_by_type{type=\"suricata_alert\"} $eventbus_events_suricata_alert\n"
        metrics+="nftban_eventbus_events_by_type{type=\"feed_sync\"} $eventbus_events_feed_sync\n"
        metrics+="nftban_eventbus_events_dropped_total $eventbus_events_dropped_total\n"
        metrics+="nftban_eventbus_queue_size $eventbus_queue_size\n"
        metrics+="nftban_eventbus_handlers_total $eventbus_handlers_total\n"

        # --- nftables Performance Metrics (Phase 3) ---
        # Rule application latency, error tracking, and detailed set/rule metrics
        if command -v nft &>/dev/null; then
            # nftban_nftables_apply_latency_ms - rule application latency in milliseconds
            local nft_apply_latency=0
            local latency_file="${NFTBAN_CACHE_DIR}/stats/sync_latency"
            if [[ -f "$latency_file" ]]; then
                nft_apply_latency=$(cat "$latency_file" 2>/dev/null || echo "0")
                # Ensure it's a valid number
                [[ ! "$nft_apply_latency" =~ ^[0-9]+(\.[0-9]+)?$ ]] && nft_apply_latency=0
            fi
            metrics+="nftban_nftables_apply_latency_ms $nft_apply_latency\n"

            # nftban_nftables_apply_errors_total - count nft errors from log
            local nft_apply_errors=0
            local nftban_log="${NFTBAN_LOG_DIR}/nftban.log"
            if [[ -f "$nftban_log" ]]; then
                # Count lines containing nft command errors (case-insensitive)
                nft_apply_errors=$(grep -ciE '(nft.*error|nft.*failed|nft:.*Error)' "$nftban_log" 2>/dev/null) || nft_apply_errors=0
            fi
            metrics+="nftban_nftables_apply_errors_total $nft_apply_errors\n"

            # nftban_nft_rules_total - every rule in the ruleset, same meaning as the watchdog
            # gauge (v1.239.1 O2: counted from rule objects, not from guessed text lines).
            # Unreadable kernel → no sample (absent, never a false 0).
            local table_output _rc_total
            table_output=$(nft list table ${NFTBAN_TABLE_IPV4} 2>/dev/null || echo "")
            if IFS=$' \t\n' read -r _rc_total _ < <(nftban_exporter_rule_counts) \
               && [[ "$_rc_total" =~ ^[0-9]+$ ]]; then
                metrics+="nftban_nft_rules_total $_rc_total\n"
            fi

            # nftban_nftables_sets_total - count sets in nftban table
            local nft_sets_total=0
            if [[ -n "$table_output" ]]; then
                nft_sets_total=$(echo "$table_output" | grep -c "^\s*set " 2>/dev/null | tr -d '[:space:]') || true
                [[ -z "$nft_sets_total" || ! "$nft_sets_total" =~ ^[0-9]+$ ]] && nft_sets_total=0
            fi
            metrics+="nftban_nftables_sets_total $nft_sets_total\n"

            # nftban_nftables_set_elements - element count per set with set label
            # v1.32.0: Use cached counting (0 kernel calls) with kernel fallback
            for set_name in blacklist_ipv4 whitelist_ipv4 blacklist_ipv6 whitelist_ipv6; do
                local set_elem_count=0
                if declare -f nftban_nft_count_set_cached >/dev/null 2>&1; then
                    set_elem_count=$(nftban_nft_count_set_cached "$set_name" 2>/dev/null) || true
                elif declare -f nftban_nft_count_set_elements >/dev/null 2>&1; then
                    # v1.47.0: Use normalized wrapper for cross-distro nft JSON compatibility
                    local _fam="ip"
                    [[ "$set_name" == *"_ipv6" ]] && _fam="ip6"
                    set_elem_count=$(nftban_nft_count_set_elements "$_fam" nftban "$set_name") || true
                fi
                [[ -z "$set_elem_count" || ! "$set_elem_count" =~ ^[0-9]+$ ]] && set_elem_count=0
                metrics+="nftban_nftables_set_elements{set=\"${set_name}\"} $set_elem_count\n"
            done

            # v1.32.0: Scale-level metrics from daemon cache (0 kernel calls)
            local _scale_cache="/run/nftban/set_counts.json"
            if [[ -f "$_scale_cache" ]] && command -v jq &>/dev/null; then
                local _scale_age
                _scale_age=$(( $(date +%s) - $(stat -c %Y "$_scale_cache" 2>/dev/null || echo 0) ))
                if [[ "$_scale_age" -lt 120 ]]; then
                    # v1.136.1 (Phase 2): /run/nftban/set_counts.json is daemon-written
                    # and can be read mid-write (truncated/invalid JSON). jq then exits
                    # non-zero; under `set -Eeuo pipefail` the unguarded global-scale
                    # assignment below was the fatal exit-2 (pinned on monitor run
                    # #73565 by the v1.136.0 ERR trap). Validate the cache once; on a
                    # transient invalid read emit the safe default (global=NORMAL) and
                    # skip the per-set rows this cycle instead of aborting the run.
                    local _global_scale="NORMAL"
                    if jq -e . "$_scale_cache" >/dev/null 2>&1; then
                        # Per-set scale level (numeric: 0=NORMAL, 1=LARGE, ..., 5=CRITICAL_SCALE)
                        while IFS=$'\t' read -r _sname _snum; do
                            [[ -n "$_sname" ]] && metrics+="nftban_set_scale_level{set=\"${_sname}\"} $_snum\n"
                        done < <(jq -r '.sets | to_entries[] | [.key, (.value.scale_num | tostring)] | @tsv' "$_scale_cache" 2>/dev/null)

                        # Global scale mode (numeric). Belt-and-suspenders default in case
                        # the cache is rewritten between the validity check and this read.
                        _global_scale=$(jq -r '.scale_mode // "NORMAL"' "$_scale_cache" 2>/dev/null) || _global_scale="NORMAL"
                    fi
                    local _global_num=0
                    case "$_global_scale" in
                        LARGE) _global_num=1 ;; VERY_LARGE) _global_num=2 ;; HUGE) _global_num=3 ;;
                        EXTREME) _global_num=4 ;; CRITICAL_SCALE) _global_num=5 ;;
                    esac
                    metrics+="nftban_global_scale_level $_global_num\n"
                    metrics+="nftban_scale_cache_age_seconds $_scale_age\n"
                fi
            fi

            # nftban_nftables_commands_total - total nft commands executed
            local nft_commands_total=0
            local commands_file="${NFTBAN_CACHE_DIR}/stats/nft_commands_total"
            if [[ -f "$commands_file" ]]; then
                nft_commands_total=$(cat "$commands_file" 2>/dev/null || echo "0")
                [[ ! "$nft_commands_total" =~ ^[0-9]+$ ]] && nft_commands_total=0
            else
                # Fallback: count nft commands from log
                if [[ -f "$nftban_log" ]]; then
                    nft_commands_total=$(grep -ciE '(nft add|nft delete|nft flush|nft list)' "$nftban_log" 2>/dev/null) || nft_commands_total=0
                    [[ -z "$nft_commands_total" || ! "$nft_commands_total" =~ ^[0-9]+$ ]] && nft_commands_total=0
                fi
            fi
            metrics+="nftban_nftables_commands_total $nft_commands_total\n"
        fi

    fi  # end LIVE group

    # =========================================================================
    # EXTENDED METRICS (every 5 runs - 5min)
    # =========================================================================
    # Module status variables (declared at function level for JSON cache)
    local mod_enabled=0 mod_active=0 mod_failed=0
    local module_login_status="" module_portscan_status="" module_ddos_status=""
    local module_suricata_status="" module_feeds_status="" module_geoban_status=""
    local module_watchdog_status="" module_botguard_status=0
    # Feed health variables
    local feeds_sync_errors=0 feeds_stale_count=0
    # GeoBan variables
    local geoban_countries_blocked=0
    # Server metrics variables (declared at function level for JSON cache)
    local cpu_cores=1 memory_total=0 memory_available=0 memory_used_pct=0
    local server_uptime=0 disk_total=0 disk_used=0 disk_used_pct=0
    # Sets/elements totals
    local sets_count=0 elements_total=0

    # Pre-fill extended variables from previous cache when group is inactive
    if ! group_active "extended" && [[ -n "$_prev" ]]; then
        local _ext
        _ext=$(echo "$_prev" | jq -r '[
            .firewall.sets_total, .firewall.elements_total,
            .modules.enabled, .modules.active, .modules.failed,
            .module_status.login, .module_status.portscan, .module_status.ddos,
            .module_status.suricata, .module_status.feeds, .module_status.geoban,
            .module_status.watchdog, .module_status.botguard,
            .feed_health.sync_errors_total, .feed_health.stale_count,
            .geoban.countries_blocked,
            .server.cpu_cores, .server.memory_total_bytes, .server.memory_available_bytes,
            .server.memory_used_pct, .server.uptime_seconds,
            .server.disk_total_bytes, .server.disk_used_bytes, .server.disk_used_pct
        ] | map(if . == null then "" else (tostring | gsub("\n"; " ")) end) | join("\u001f")' 2>/dev/null) || _ext=""
        if [[ -n "$_ext" ]]; then
            # v1.242 (B2-003): the separator is not a blank. With a tab, read joined empty fields, and every
            # value after a missing one was stored under the wrong name.
            IFS=$'\x1f' read -r \
                sets_count elements_total \
                mod_enabled mod_active mod_failed \
                module_login_status module_portscan_status module_ddos_status \
                module_suricata_status module_feeds_status module_geoban_status \
                module_watchdog_status module_botguard_status \
                feeds_sync_errors feeds_stale_count \
                geoban_countries_blocked \
                cpu_cores memory_total memory_available \
                memory_used_pct server_uptime \
                disk_total disk_used disk_used_pct \
                <<< "$_ext"
        fi
    fi

    if group_active "extended"; then

        # --- Module Status Metrics ---
        for module in login portscan ddos feeds geoban suricata rbl botscan; do
            if [[ -f "${NFTBAN_CONFIG_DIR}/modules/${module}.conf" ]]; then
                # v1.19.20 FIX
                ((mod_enabled++)) || true
                if systemctl is-active "nftban-${module}.timer" &>/dev/null 2>&1; then
                    # v1.19.20 FIX
                    ((mod_active++)) || true
                elif systemctl is-failed "nftban-${module}.service" &>/dev/null 2>&1; then
                    # v1.19.20 FIX
                    ((mod_failed++)) || true
                fi
            fi
        done

        metrics+="nftban_modules_enabled $mod_enabled\n"
        metrics+="nftban_modules_active $mod_active\n"
        metrics+="nftban_modules_failed $mod_failed\n"

        if ! declare -F nftban_module_effective_enabled >/dev/null 2>&1; then
            # shellcheck source=/dev/null
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
        fi
        # --- Individual Module Status Metrics ---
        # Status values: login/feeds 1=active, 0=disabled, -1=failed; portscan/ddos/suricata/geoban
        # 1=enabled, 0=disabled (shared module rule); unknown -> no sample (see below)
        for module in login portscan ddos suricata feeds geoban watchdog; do
            local status_val=""

            # v1.238 (BUG-PROMETHEUS-MODULE-STATUS-READS-NONEXISTENT-MODULES-DIR, VM pass 2026-11-23):
            # /etc/nftban/modules does not exist, so login was always 0 while LoginMon ran. LoginMon runs
            # inside nftband: its confirmed state comes from nftband's own read-only `modules` answer
            # (permitted for the nftban service account), as `nftban login status` does since v1.238:
            # running -> 1, disabled -> 0, last_error with not running -> -1. No answer -> the metric is
            # omitted and JSON is null (unknown is never published as 0).
            if [[ "$module" == "login" ]]; then
                module_login_status=$(_nftban_exporter_loginmon_status)
                [[ -n "$module_login_status" ]] && metrics+="nftban_module_login_status $module_login_status\n"
                continue
            fi
            # v1.240 X7: feeds have no modules/feeds.conf and no nftban-feeds.timer either, so this
            # was always 0 while feeds were enforced. Same authority as `nftban feeds status`.
            if [[ "$module" == "feeds" ]]; then
                module_feeds_status=$(_nftban_exporter_feeds_status)
                [[ -n "$module_feeds_status" ]] && metrics+="nftban_module_feeds_status $module_feeds_status\n"
                continue
            fi

            status_val=$(_nftban_exporter_module_status "$module")

            # Assign to individual variables for JSON cache
            case "$module" in
                portscan) module_portscan_status=$status_val ;;
                ddos)     module_ddos_status=$status_val ;;
                suricata) module_suricata_status=$status_val ;;
                geoban)   module_geoban_status=$status_val ;;
                watchdog) module_watchdog_status=$status_val ;;
            esac

            [[ -n "$status_val" ]] && metrics+="nftban_module_${module}_status $status_val\n"
        done

        # Botguard module status (uses conf.d config, not modules/ config)
        local botguard_status_val=0
        local botguard_conf="${NFTBAN_CONFIG_DIR}/conf.d/botguard/main.conf"
        if [[ -f "$botguard_conf" ]]; then
            local bg_enabled
            bg_enabled=$(grep -m1 "^HTTP_BOTGUARD_ENABLED=" "$botguard_conf" 2>/dev/null | cut -d'=' -f2- | tr -d '"' || true)
            # Check .local override
            if [[ -f "${botguard_conf}.local" ]]; then
                local bg_local
                bg_local=$(grep -m1 "^HTTP_BOTGUARD_ENABLED=" "${botguard_conf}.local" 2>/dev/null | cut -d'=' -f2- | tr -d '"' || true)
                [[ -n "$bg_local" ]] && bg_enabled="$bg_local"
            fi
            if [[ "$bg_enabled" == "true" ]]; then
                # Check if daemon is running (botguard runs inside nftband)
                if systemctl is-active nftband &>/dev/null 2>&1; then
                    botguard_status_val=1  # active
                else
                    botguard_status_val=-1  # enabled but daemon not running
                fi
            fi
        fi
        module_botguard_status=$botguard_status_val
        metrics+="nftban_module_botguard_status $botguard_status_val\n"

        # v1.240: current kernel ban-set elements by source and family (_nftban_exporter_active_bans_by_source)
        local _ab_src _ab_fam _ab_n
        while IFS=$' \t\n' read -r _ab_src _ab_fam _ab_n; do
            [[ -n "$_ab_src" && "$_ab_n" =~ ^[0-9]+$ ]] || continue
            metrics+="nftban_active_bans_by_source{source=\"${_ab_src}\",family=\"${_ab_fam}\"} ${_ab_n}\n"
        done < <(_nftban_exporter_active_bans_by_source "${NFTBAN_LOG_DIR}/bans.log" "${NFTBAN_CONFIG_DIR:-/etc/nftban}/blacklist.d")

        # --- DDoS penalty ladder (v1.240, BUG-DDOS-PENALTY-SCAN-READS-NONEXISTENT-METER-NEVER-PENALISES) ---
        # The ladder read a meter that did not exist and no metric showed it.
        # Emitted only while the ladder is deployed (its first set is readable).
        #   input_readable    1 = both ddos_syn_offenders sets readable, else 0
        #   penalised_sources elements in the 8 penalty sets; omitted when any
        #                     count is unknown (unknown is never published as 0)
        if command -v nft &>/dev/null && declare -f nftban_nft_count_set >/dev/null 2>&1; then
            local _pl_first _pl_in=1 _pl_sum=0 _pl_known=1 _pl_c _pl_s _pl_f
            _pl_first=$(nftban_nft_count_set ip nftban "${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}" 2>/dev/null || echo UNKNOWN)
            if [[ "$_pl_first" =~ ^[0-9]+$ ]]; then
                for _pl_s in "ip ddos_syn_offenders" "ip6 ddos_syn_offenders6"; do
                    _pl_c=$(nftban_nft_count_set "${_pl_s%% *}" nftban "${_pl_s##* }" 2>/dev/null || echo UNKNOWN)
                    [[ "$_pl_c" =~ ^[0-9]+$ ]] || _pl_in=0
                done
                # v1.240 (owner 2026-12-07): input coverage. The fullest of the 4
                # input sets, in % of 65,535; >= 95 means new flooding sources are
                # no longer recorded. Omitted when any count is unknown.
                local _pl_fill=0 _pl_fk=1
                for _pl_s in "ip ddos_syn_rate" "ip ddos_syn_offenders" "ip6 ddos_syn_rate6" "ip6 ddos_syn_offenders6"; do
                    _pl_c=$(nftban_nft_count_set "${_pl_s%% *}" nftban "${_pl_s##* }" 2>/dev/null || echo UNKNOWN)
                    if [[ "$_pl_c" =~ ^[0-9]+$ ]]; then
                        if (( _pl_c * 100 / 65535 > _pl_fill )); then _pl_fill=$(( _pl_c * 100 / 65535 )); fi
                    else
                        _pl_fk=0
                    fi
                done
                if [[ $_pl_fk -eq 1 ]]; then
                    metrics+="nftban_ddos_penalty_ladder_input_fill_percent $_pl_fill\n"
                fi
                for _pl_f in ip ip6; do
                    local _pl_sfx=""
                    [[ "$_pl_f" == "ip6" ]] && _pl_sfx="6"
                    for _pl_s in "${DDOS_PENALTY_SET_LIMIT_10S:-ddos_limit_10s}" "${DDOS_PENALTY_SET_LIMIT_5M:-ddos_limit_5m}" \
                                 "${DDOS_PENALTY_SET_DROP_5M:-ddos_drop_5m}" "${DDOS_PENALTY_SET_BAN_1H:-ddos_ban_1h}"; do
                        _pl_c=$(nftban_nft_count_set "$_pl_f" nftban "${_pl_s}${_pl_sfx}" 2>/dev/null || echo UNKNOWN)
                        if [[ "$_pl_c" =~ ^[0-9]+$ ]]; then _pl_sum=$((_pl_sum + _pl_c)); else _pl_known=0; fi
                    done
                done
                metrics+="nftban_ddos_penalty_ladder_input_readable $_pl_in\n"
                if [[ $_pl_known -eq 1 ]]; then
                    metrics+="nftban_ddos_penalty_ladder_penalised_sources $_pl_sum\n"
                fi
            fi
        fi


        # --- nftables Extended Metrics (EXTENDED only - sets total, elements total) ---
        # Note: Core whitelist/blacklist counts moved to LIVE group for real-time consistency
        if command -v nft &>/dev/null; then
            # Count sets per family (nft list sets FAMILY, not "nft list sets FAMILY TABLE")
            local ipv4_family="${NFTBAN_TABLE_IPV4%% *}"  # "ip" from "ip nftban"
            local ipv6_family="${NFTBAN_TABLE_IPV6%% *}"  # "ip6" from "ip6 nftban"
            # v1.112.1 hotfix: split the compound arithmetic into separate steps to avoid
            # bash arithmetic syntax error when `grep -c` exits 1 on zero matches AND
            # `|| echo 0` then concatenates a second "0" into the captured stdout. The
            # captured `0\n0` is invalid inside `$(( ))` and exits the script with code 2
            # under `set -Eeuo pipefail`, breaking the entire extended-mode pipeline under
            # systemd. Discovered in lab4 (EL9) bash -x trace; EL10 (newer toolchain) does
            # not reproduce reliably. Per-step assignment + numeric validation makes the
            # arithmetic safe regardless of whether `nft list sets` finds 0 or N sets.
            local _v4_sets _v6_sets
            _v4_sets=$(nft list sets "$ipv4_family" 2>/dev/null | grep -c "set " 2>/dev/null) || _v4_sets=0
            _v6_sets=$(nft list sets "$ipv6_family" 2>/dev/null | grep -c "set " 2>/dev/null) || _v6_sets=0
            [[ "$_v4_sets" =~ ^[0-9]+$ ]] || _v4_sets=0
            [[ "$_v6_sets" =~ ^[0-9]+$ ]] || _v6_sets=0
            sets_count=$((_v4_sets + _v6_sets))
            # Total elements across all standard sets (use function-level whitelist_v4/v6 from LIVE)
            # v1.231.0: `${x:-0}` substitutes only when x is unset or EMPTY — it
            # does not fire for the string UNKNOWN, which then reached `$(( ))`
            # and resolved as a variable name. nftban_count_sum is UNKNOWN-
            # absorbing, and the sample is withheld rather than published as 0.
            elements_total=$(nftban_count_sum "${active_v4:-UNKNOWN}" "${active_v6:-UNKNOWN}" \
                                              "${whitelist_v4:-UNKNOWN}" "${whitelist_v6:-UNKNOWN}")
            metrics+="nftban_nft_sets_total $sets_count\n"
            nftban_count_is_known "$elements_total" \
                && metrics+="nftban_nft_elements_total $elements_total\n"
        fi

        # --- Feed Health Metrics (Phase 1) ---
        # Note: Basic feeds metrics (enabled, loaded, ips_total) moved to LIVE group for real-time consistency
        # Sync errors: count [ERROR] or [FAIL] entries from last 24 hours in feeds.log
        local feeds_log="${NFTBAN_LOG_DIR}/feeds.log"
        if [[ -f "$feeds_log" ]]; then
            local cutoff_time=$((timestamp - 86400))
            # POSIX-compatible: count errors in last 24h using grep (mawk doesn't support {n} quantifiers)
            feeds_sync_errors=$(grep -cE '\[(ERROR|FAIL)\]' "$feeds_log" 2>/dev/null) || feeds_sync_errors=0
        fi
        metrics+="nftban_feeds_sync_errors_total $feeds_sync_errors\n"

        # Stale feeds: count feeds with last_sync > 24 hours from .state files
        local feeds_state_dir="${NFTBAN_DATA_DIR:-/var/lib/nftban}/feeds"
        if [[ -d "$feeds_state_dir" ]]; then
            local cutoff_time=$((timestamp - 86400))
            for state_file in "$feeds_state_dir"/*.state; do
                [[ -f "$state_file" ]] || continue
                local last_sync
                last_sync=$(jq -r '.last_sync // 0' "$state_file" 2>/dev/null || echo "0")
                if [[ "$last_sync" =~ ^[0-9]+$ ]] && [[ $last_sync -gt 0 ]] && [[ $last_sync -lt $cutoff_time ]]; then
                    # v1.19.20 FIX
                    ((feeds_stale_count++)) || true
                fi
            done
        fi
        metrics+="nftban_feeds_stale_count $feeds_stale_count\n"

        # --- GeoBan Metrics (count blocked countries) ---
        # Count by 50-ban-*.conf files in geoban.d directory
        local geoban_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d"
        if [[ -d "$geoban_dir" ]]; then
            geoban_countries_blocked=$(ls -1 "$geoban_dir"/50-ban-*.conf 2>/dev/null | wc -l) || geoban_countries_blocked=0
        fi
        # v1.241: a switched-off GeoBan blocks no country, whatever files exist.
        # shellcheck source=/usr/lib/nftban/lib/module_authority.sh
        declare -F nftban_geoban_switched_off >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
        if declare -F nftban_geoban_switched_off >/dev/null 2>&1 && nftban_geoban_switched_off; then geoban_countries_blocked=0; fi
        metrics+="nftban_geoban_countries_blocked $geoban_countries_blocked\n"

        # --- Watchdog Metrics (component: watchdog) ---
        if should_collect_component "watchdog"; then
            # Pressure scores from watchdog.status file
            if [[ -f "${NFTBAN_RUN_DIR}/watchdog.status" ]]; then
                if head -1 "${NFTBAN_RUN_DIR}/watchdog.status" | grep -q "^{"; then
                    local cpu_score mem_score io_score net_score watchdog_mode
                    cpu_score=$(jq -r '.cpu_score // 0' "${NFTBAN_RUN_DIR}/watchdog.status" 2>/dev/null || echo "0")
                    mem_score=$(jq -r '.mem_score // 0' "${NFTBAN_RUN_DIR}/watchdog.status" 2>/dev/null || echo "0")
                    io_score=$(jq -r '.io_score // 0' "${NFTBAN_RUN_DIR}/watchdog.status" 2>/dev/null || echo "0")
                    net_score=$(jq -r '.net_score // 0' "${NFTBAN_RUN_DIR}/watchdog.status" 2>/dev/null || echo "0")
                    watchdog_mode=$(jq -r '.mode // "NORMAL"' "${NFTBAN_RUN_DIR}/watchdog.status" 2>/dev/null || echo "NORMAL")

                    metrics+="nftban_pressure_score{dim=\"cpu\"} $cpu_score\n"
                    metrics+="nftban_pressure_score{dim=\"mem\"} $mem_score\n"
                    metrics+="nftban_pressure_score{dim=\"io\"} $io_score\n"
                    metrics+="nftban_pressure_score{dim=\"net\"} $net_score\n"
                    # Mode as one-hot vector matching daemon nftban_operating_mode{mode=X}
                    local mode_normal=0 mode_degraded=0 mode_survival=0
                    case "$watchdog_mode" in
                        NORMAL)   mode_normal=1 ;;
                        DEGRADED) mode_degraded=1 ;;
                        SURVIVAL) mode_survival=1 ;;
                    esac
                    metrics+="nftban_operating_mode{mode=\"normal\"} $mode_normal\n"
                    metrics+="nftban_operating_mode{mode=\"degraded\"} $mode_degraded\n"
                    metrics+="nftban_operating_mode{mode=\"survival\"} $mode_survival\n"
                fi
                metrics+="nftban_watchdog_up 1\n"
            else
                metrics+="nftban_watchdog_up 0\n"
            fi

            # Daemon runtime stats via IPC (heap, gc, ipc, throughput)
            # Only collect if daemon is running (socket exists)
            if [[ -S "${NFTBAN_RUN_DIR}/nftband.sock" ]]; then
                local daemon_stats_json
                daemon_stats_json=$(timeout 5 nftban watchdog stats --json 2>/dev/null) || daemon_stats_json=""

                if [[ -n "$daemon_stats_json" ]] && echo "$daemon_stats_json" | jq -e '.daemon' &>/dev/null; then
                    # Extract all values in single jq call for efficiency
                    local stats_values
                    stats_values=$(echo "$daemon_stats_json" | jq -r '[
                        .daemon.uptime_seconds // 0,
                        .runtime.memory_heap_mb // 0,
                        .runtime.memory_sys_mb // 0,
                        .runtime.goroutines // 0,
                        .runtime.gc_cycles // 0,
                        .runtime.gc_pause_ms // 0,
                        .throughput.bans_total // 0,
                        .throughput.unbans_total // 0,
                        .throughput.events_total // 0,
                        .throughput.bans_per_min // 0,
                        .ipc.requests_total // 0,
                        .ipc.avg_latency_ms // 0,
                        .ipc.errors_total // 0
                    ] | @tsv' 2>/dev/null) || stats_values=""

                    if [[ -n "$stats_values" ]]; then
                        local d_uptime d_heap d_sys d_goroutines d_gc_cycles d_gc_pause
                        local d_bans d_unbans d_events d_bans_min d_ipc_req d_ipc_lat d_ipc_err
                        IFS=$'\t' read -r d_uptime d_heap d_sys d_goroutines d_gc_cycles d_gc_pause \
                            d_bans d_unbans d_events d_bans_min d_ipc_req d_ipc_lat d_ipc_err <<< "$stats_values"

                        # Daemon runtime metrics
                        metrics+="nftban_daemon_uptime_seconds $d_uptime\n"
                        metrics+="nftban_daemon_memory_heap_mb $d_heap\n"
                        metrics+="nftban_daemon_memory_sys_mb $d_sys\n"
                        metrics+="nftban_runtime_goroutines $d_goroutines\n"
                        metrics+="nftban_daemon_gc_cycles_total $d_gc_cycles\n"
                        metrics+="nftban_daemon_gc_pause_ms $d_gc_pause\n"

                        # Throughput metrics
                        metrics+="nftban_daemon_bans_total $d_bans\n"
                        metrics+="nftban_daemon_unbans_total $d_unbans\n"
                        metrics+="nftban_daemon_events_total $d_events\n"
                        metrics+="nftban_daemon_bans_per_minute $d_bans_min\n"

                        # IPC metrics
                        metrics+="nftban_daemon_ipc_requests_total $d_ipc_req\n"
                        metrics+="nftban_daemon_ipc_latency_avg_ms $d_ipc_lat\n"
                        metrics+="nftban_daemon_ipc_errors_total $d_ipc_err\n"
                    fi
                fi
            fi
        fi

        # --- Module Resource Metrics (ACTIVE modules only) ---
        # Timer modules: Read from systemd journal for last run stats
        # Embedded modules: Estimate from daemon CPU/memory using ban ratios

        # Timer modules: feeds, rbl
        # Read last run duration and exit status from systemd journal
        for timer_module in feeds rbl; do
            local timer_unit="nftban-${timer_module}"
            [[ "$timer_module" == "feeds" ]] && timer_unit="nftban-core-feeds"

            # Check if timer is active (only emit metrics for active modules)
            if systemctl is-active "${timer_unit}.timer" &>/dev/null 2>&1; then
                local run_duration=0 run_memory=0 run_status=0

                # Get last invocation stats from systemd (ExecMainExitTimestamp - ExecMainStartTimestamp)
                local start_ts end_ts
                start_ts=$(systemctl show "${timer_unit}.service" -p ExecMainStartTimestampMonotonic --value 2>/dev/null || echo "0")
                end_ts=$(systemctl show "${timer_unit}.service" -p ExecMainExitTimestampMonotonic --value 2>/dev/null || echo "0")
                if [[ "$start_ts" != "0" ]] && [[ "$end_ts" != "0" ]] && [[ "$end_ts" -gt "$start_ts" ]]; then
                    # Monotonic timestamps are in microseconds
                    run_duration=$(( (end_ts - start_ts) / 1000000 ))
                fi

                # Get exit status (0 = success)
                local exit_code
                exit_code=$(systemctl show "${timer_unit}.service" -p ExecMainStatus --value 2>/dev/null || echo "1")
                [[ "$exit_code" == "0" ]] && run_status=1

                # Memory: Get peak memory from systemd (MemoryPeak, requires systemd 250+)
                local mem_peak
                mem_peak=$(systemctl show "${timer_unit}.service" -p MemoryPeak --value 2>/dev/null || echo "")
                if [[ -n "$mem_peak" ]] && [[ "$mem_peak" != "[not set]" ]] && [[ "$mem_peak" =~ ^[0-9]+$ ]]; then
                    run_memory=$mem_peak
                fi

                metrics+="nftban_module_${timer_module}_last_run_duration_seconds $run_duration\n"
                metrics+="nftban_module_${timer_module}_last_run_memory_bytes $run_memory\n"
                metrics+="nftban_module_${timer_module}_last_run_status $run_status\n"
            fi
        done

        # Embedded modules: portscan, ddos, geoban
        # These run within the daemon, estimate resource usage from daemon stats + ban ratios
        # Get daemon CPU/memory (recalculate for EXTENDED - pid is from LIVE group)
        local daemon_cpu=0 daemon_mem=0
        if [[ -n "$pid" ]] && [[ "$pid" != "0" ]] && [[ -d "/proc/$pid" ]]; then
            local ps_stats
            ps_stats=$(ps -p "$pid" -o %cpu,%mem --no-headers 2>/dev/null || echo "0 0")
            daemon_cpu=$(echo "$ps_stats" | awk '{print $1}')
            daemon_mem=$(echo "$ps_stats" | awk '{print $2}')
        fi

        # Calculate ban ratios from src_* variables (collected in LIVE group)
        # Total bans across embedded module sources (portscan, ddos, geoban uses feeds)
        # shellcheck disable=SC2034  # Reserved for future use
        local embedded_total=$((${src_portscan:-0} + ${src_ddos:-0}))
        local all_src_total=$((${src_login:-0} + ${src_portscan:-0} + ${src_ddos:-0} + ${src_feeds:-0} + ${src_suricata:-0}))

        # Estimate resource allocation per embedded module based on ban contribution
        # Note: geoban is static (feed-based), minimal CPU; portscan/ddos are dynamic
        for embed_module in portscan ddos geoban; do
            local mod_cpu=0 mod_mem=0

            # Check if module config exists (active)
            if [[ -f "${NFTBAN_CONFIG_DIR}/modules/${embed_module}.conf" ]] || \
               [[ "$embed_module" == "geoban" && -d "${NFTBAN_CONFIG_DIR}/geoban.d" ]]; then

                if [[ "$embed_module" == "geoban" ]]; then
                    # GeoBan is static (feed-based rules), estimate ~5% of daemon overhead
                    if [[ -d "${NFTBAN_CONFIG_DIR}/geoban.d" ]] && \
                       ls "${NFTBAN_CONFIG_DIR}/geoban.d"/50-ban-*.conf &>/dev/null 2>&1; then
                        mod_cpu=$(awk -v d="$daemon_cpu" 'BEGIN {printf "%.2f", d * 0.05}')
                        mod_mem=$(awk -v d="$daemon_mem" 'BEGIN {printf "%.2f", d * 0.05}')
                    fi
                elif [[ $all_src_total -gt 0 ]]; then
                    # Estimate based on ban ratio
                    local mod_bans=0
                    [[ "$embed_module" == "portscan" ]] && mod_bans=${src_portscan:-0}
                    [[ "$embed_module" == "ddos" ]] && mod_bans=${src_ddos:-0}

                    # Allocate proportional CPU/mem based on ban contribution
                    # Cap embedded modules at 80% of daemon resources (login-monitor takes rest)
                    mod_cpu=$(awk -v d="$daemon_cpu" -v b="$mod_bans" -v t="$all_src_total" \
                        'BEGIN {printf "%.2f", (t > 0) ? (d * 0.8 * b / t) : 0}')
                    mod_mem=$(awk -v d="$daemon_mem" -v b="$mod_bans" -v t="$all_src_total" \
                        'BEGIN {printf "%.2f", (t > 0) ? (d * 0.8 * b / t) : 0}')
                fi

                metrics+="nftban_module_${embed_module}_cpu_percent_estimated $mod_cpu\n"
                metrics+="nftban_module_${embed_module}_memory_percent_estimated $mod_mem\n"
            fi
        done

        # --- Kernel Softnet Metrics (component: kernel) ---
        # Softnet drops indicate packet processing pressure on CPU
        # Variables declared at function level for JSON cache access
        if should_collect_component "kernel"; then
            if [[ -f /proc/net/softnet_stat ]]; then
                # Column 2 (0-indexed: col 1) is dropped packets, values are in hex
                softnet_drops_total=$(awk '{sum += strtonum("0x" $2)} END {print sum}' /proc/net/softnet_stat 2>/dev/null || echo "0")
            fi
            metrics+="nftban_softnet_drops $softnet_drops_total\n"

            # Calculate rate from previous value
            local softnet_state="${NFTBAN_RUN_DIR}/softnet_state.dat"
            if [[ -f "$softnet_state" ]]; then
                local prev_drops prev_ts
                IFS=$' \t\n' read -r prev_drops prev_ts < "$softnet_state" 2>/dev/null || { prev_drops=0; prev_ts=$timestamp; }
                nftban_uint_vars prev_drops prev_ts
                local drops_delta=$((softnet_drops_total - prev_drops))
                local time_delta=$((timestamp - prev_ts))
                [[ $drops_delta -lt 0 ]] && drops_delta=0  # Handle counter wrap
                if [[ $time_delta -gt 0 ]]; then
                    # Rate per minute = (drops_delta / time_delta) * 60
                    softnet_drops_rate=$(awk -v d="$drops_delta" -v t="$time_delta" 'BEGIN {printf "%.2f", (d/t)*60}')
                fi
            fi
            nftban_put_line "$softnet_state" "$softnet_drops_total $timestamp" || true
            metrics+="nftban_softnet_backlog_total $softnet_drops_rate\n"
        fi

        # --- Server Load Metrics ---
        local load1 load5 load15
        if [[ -f /proc/loadavg ]]; then
            IFS=$' \t\n' read -r load1 load5 load15 _ < /proc/loadavg
            metrics+="nftban.server.load_1m $load1\n"
            metrics+="nftban.server.load_5m $load5\n"
            metrics+="nftban.server.load_15m $load15\n"
        fi
        cpu_cores=$(nproc 2>/dev/null || echo "1")
        metrics+="nftban.server.cpu_cores $cpu_cores\n"

        # --- Server Memory Metrics ---
        if [[ -f /proc/meminfo ]]; then
            memory_total=$(awk '/^MemTotal:/ {printf "%.0f", $2 * 1024}' /proc/meminfo 2>/dev/null || echo "0")
            memory_available=$(awk '/^MemAvailable:/ {printf "%.0f", $2 * 1024}' /proc/meminfo 2>/dev/null || echo "0")
            if [[ $memory_total -gt 0 ]]; then
                local memory_used=$((memory_total - memory_available))
                memory_used_pct=$(awk -v used="$memory_used" -v total="$memory_total" 'BEGIN {printf "%.2f", (used/total)*100}')
            fi
        fi
        metrics+="nftban.server.memory_total $memory_total\n"
        metrics+="nftban.server.memory_available $memory_available\n"
        metrics+="nftban.server.mem_used_percent $memory_used_pct\n"

        # --- Server Uptime ---
        if [[ -f /proc/uptime ]]; then
            server_uptime=$(awk '{printf "%.0f", $1}' /proc/uptime 2>/dev/null || echo "0")
        fi
        metrics+="nftban.server.uptime $server_uptime\n"

        # --- Server Disk Metrics (root filesystem) ---
        if command -v df &>/dev/null; then
            local df_output
            df_output=$(df -B1 / 2>/dev/null | tail -1 || echo "")
            if [[ -n "$df_output" ]]; then
                disk_total=$(echo "$df_output" | awk '{print $2}')
                disk_used=$(echo "$df_output" | awk '{print $3}')
                disk_used_pct=$(echo "$df_output" | awk '{gsub(/%/, "", $5); print $5}')
            fi
        fi
        metrics+="nftban.server.disk_total $disk_total\n"
        metrics+="nftban.server.disk_used $disk_used\n"
        metrics+="nftban.server.disk_used_percent $disk_used_pct\n"

    fi  # end EXTENDED group

    # =========================================================================
    # INVENTORY METRICS (every 60 runs - 1 hour)
    # String metrics for Zabbix host inventory auto-population
    # =========================================================================
    # Server inventory variables (declared at function level for JSON cache)
    local server_hostname="" server_fqdn="" server_os="" server_os_release=""
    local server_kernel="" server_arch="" server_cpu_model="" server_type="physical"
    local server_vendor="" server_model="" server_serial=""
    local server_primary_ip="" server_mac="" server_subnet_mask="" server_networks=""
    local server_location="" nftban_version=""

    # Pre-fill inventory variables from previous cache when group is inactive
    if ! group_active "inventory" && [[ -n "$_prev" ]]; then
        local _inv
        _inv=$(echo "$_prev" | jq -r '[
            .server.hostname, .server.fqdn, .server.os, .server.os_release,
            .server.kernel, .server.arch, .server.cpu_model, .server.type,
            .server.vendor, .server.model, .server.serial,
            .server.primary_ip, .server.mac_address, .server.subnet_mask,
            .server.networks, .server.location, .server.nftban_version
        ] | map(if . == null then "" else (tostring | gsub("\n"; " ")) end) | join("\u001f")' 2>/dev/null) || _inv=""
        if [[ -n "$_inv" ]]; then
            IFS=$'\x1f' read -r \
                server_hostname server_fqdn server_os server_os_release \
                server_kernel server_arch server_cpu_model server_type \
                server_vendor server_model server_serial \
                server_primary_ip server_mac server_subnet_mask \
                server_networks server_location nftban_version \
                <<< "$_inv"
        fi
    fi

    if group_active "inventory"; then

        # --- Server Inventory Metrics (for Zabbix host inventory auto-population) ---
        # Hostname and FQDN
        server_hostname=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "unknown")
        server_fqdn=$(timeout 2 hostname -f 2>/dev/null || hostname 2>/dev/null || echo "unknown")
        metrics+="nftban_server_hostname_info{hostname=\"$server_hostname\"} 1\n"
        metrics+="nftban_server_fqdn_info{fqdn=\"$server_fqdn\"} 1\n"

        # OS information from /etc/os-release
        if [[ -f /etc/os-release ]]; then
            # PRETTY_NAME contains full name like "Fedora Linux 42 (Server Edition)"
            server_os=$(grep -E "^PRETTY_NAME=" /etc/os-release 2>/dev/null | cut -d'"' -f2 || echo "")
            # NAME contains just "Fedora Linux"
            server_os_release=$(grep -E "^NAME=" /etc/os-release 2>/dev/null | cut -d'"' -f2 || echo "")
        fi
        [[ -z "$server_os" ]] && server_os=$(uname -o 2>/dev/null || echo "Linux")
        [[ -z "$server_os_release" ]] && server_os_release=$(uname -o 2>/dev/null || echo "Linux")
        server_kernel=$(uname -r 2>/dev/null || echo "unknown")
        server_arch=$(uname -m 2>/dev/null || echo "unknown")
        metrics+="nftban_server_os_info{os=\"$server_os\"} 1\n"
        metrics+="nftban_server_os_release_info{release=\"$server_os_release\"} 1\n"
        metrics+="nftban_server_kernel_info{kernel=\"$server_kernel\"} 1\n"
        metrics+="nftban_server_arch_info{arch=\"$server_arch\"} 1\n"

        # CPU model name
        if [[ -f /proc/cpuinfo ]]; then
            server_cpu_model=$(grep -m1 "model name" /proc/cpuinfo 2>/dev/null | cut -d':' -f2 | sed 's/^[ \t]*//' || echo "")
        fi
        [[ -z "$server_cpu_model" ]] && server_cpu_model=$(uname -p 2>/dev/null || echo "unknown")
        metrics+="nftban_server_cpu_model_info{model=\"$server_cpu_model\"} 1\n"

        # Server type detection (physical, vm, container)
        server_type="physical"
        if [[ -f /.dockerenv ]] || grep -q 'docker\|lxc\|containerd' /proc/1/cgroup 2>/dev/null; then
            server_type="container"
        elif [[ -d /proc/vz ]] || grep -qiE 'hypervisor|vmware|virtualbox|kvm|qemu|xen|microsoft' /proc/cpuinfo 2>/dev/null; then
            server_type="vm"
        elif command -v systemd-detect-virt &>/dev/null; then
            local virt
            virt=$(systemd-detect-virt 2>/dev/null || echo "none")
            [[ "$virt" != "none" ]] && server_type="vm"
        fi
        metrics+="nftban_server_type_info{type=\"$server_type\"} 1\n"

        # Hardware vendor and model (from DMI if available)
        if [[ -f /sys/class/dmi/id/sys_vendor ]]; then
            server_vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo "")
        fi
        if [[ -f /sys/class/dmi/id/product_name ]]; then
            server_model=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo "")
        fi
        if [[ -f /sys/class/dmi/id/product_serial ]]; then
            server_serial=$(cat /sys/class/dmi/id/product_serial 2>/dev/null || echo "")
        fi
        [[ -z "$server_vendor" ]] && server_vendor="Unknown"
        [[ -z "$server_model" ]] && server_model="Unknown"
        [[ -z "$server_serial" ]] && server_serial="N/A"
        metrics+="nftban_server_vendor_info{vendor=\"$server_vendor\"} 1\n"
        metrics+="nftban_server_model_info{model=\"$server_model\"} 1\n"
        metrics+="nftban_server_serial_info{serial=\"$server_serial\"} 1\n"

        # Network information (primary IP, MAC, subnet mask)
        # Get primary interface (default route)
        local primary_iface
        primary_iface=$(ip route 2>/dev/null | awk '/^default/ {print $5; exit}' || echo "")
        if [[ -n "$primary_iface" ]]; then
            # Primary IP
            server_primary_ip=$(ip -4 addr show "$primary_iface" 2>/dev/null | awk '/inet / {print $2}' | cut -d'/' -f1 | head -1 || echo "")
            # Subnet mask (CIDR to dotted decimal)
            local cidr
            cidr=$(ip -4 addr show "$primary_iface" 2>/dev/null | awk '/inet / {print $2}' | cut -d'/' -f2 | head -1 || echo "24")
            case "$cidr" in
                8)  server_subnet_mask="255.0.0.0" ;;
                16) server_subnet_mask="255.255.0.0" ;;
                24) server_subnet_mask="255.255.255.0" ;;
                32) server_subnet_mask="255.255.255.255" ;;
                *)  server_subnet_mask="255.255.255.0" ;;  # Default fallback
            esac
            # MAC address
            server_mac=$(ip link show "$primary_iface" 2>/dev/null | awk '/link\/ether/ {print $2}' || echo "")
        fi
        [[ -z "$server_primary_ip" ]] && server_primary_ip="127.0.0.1"
        [[ -z "$server_mac" ]] && server_mac="00:00:00:00:00:00"

        # Collect all network interfaces with IPs
        server_networks=$(ip -4 addr 2>/dev/null | awk '/inet / {gsub(/\/.*/, "", $2); printf "%s:%s ", $NF, $2}' | sed 's/ $//' || echo "")
        [[ -z "$server_networks" ]] && server_networks="lo:127.0.0.1"

        metrics+="nftban_server_primary_ip_info{ip=\"$server_primary_ip\"} 1\n"
        metrics+="nftban_server_mac_info{mac=\"$server_mac\"} 1\n"
        metrics+="nftban_server_subnet_mask_info{mask=\"$server_subnet_mask\"} 1\n"
        metrics+="nftban_server_networks_info{networks=\"$server_networks\"} 1\n"

        # Location (from config or empty)
        server_location="${NFTBAN_SERVER_LOCATION:-}"
        [[ -z "$server_location" ]] && server_location="Not configured"
        metrics+="nftban_server_location_info{location=\"$server_location\"} 1\n"

        # NFTBan version
        nftban_version=$(cat "${NFTBAN_LIB_DIR}/VERSION" 2>/dev/null | head -1 || echo "unknown")
        metrics+="nftban_server_nftban_version_info{version=\"$nftban_version\"} 1\n"

        # NOTE: Memory, uptime, disk metrics moved to EXTENDED group (every 5 min)
        # See: "Server Load Metrics", "Server Memory Metrics", "Server Disk Metrics" in EXTENDED

        # --- Zabbix-compatible String Metrics ---
        # Zabbix trapper items expect the actual string value, not labels
        # These are formatted as: metric_name |STRING|value timestamp
        # The export_zabbix function handles the |STRING| marker specially
        # Using dot notation to match Zabbix template keys exactly
        metrics+="nftban.server.hostname |STRING|$server_hostname\n"
        metrics+="nftban.server.fqdn |STRING|$server_fqdn\n"
        metrics+="nftban.server.os |STRING|$server_os\n"
        metrics+="nftban.server.os_release |STRING|$server_os_release\n"
        metrics+="nftban.server.kernel |STRING|$server_kernel\n"
        metrics+="nftban.server.arch |STRING|$server_arch\n"
        metrics+="nftban.server.cpu_model |STRING|$server_cpu_model\n"
        metrics+="nftban.server.type |STRING|$server_type\n"
        metrics+="nftban.server.vendor |STRING|$server_vendor\n"
        metrics+="nftban.server.model |STRING|$server_model\n"
        metrics+="nftban.server.serial |STRING|$server_serial\n"
        metrics+="nftban.server.primary_ip |STRING|$server_primary_ip\n"
        metrics+="nftban.server.mac_address |STRING|$server_mac\n"
        metrics+="nftban.server.subnet_mask |STRING|$server_subnet_mask\n"
        metrics+="nftban.server.networks |STRING|$server_networks\n"
        metrics+="nftban.server.location |STRING|$server_location\n"
        metrics+="nftban.server.nftban_version |STRING|$nftban_version\n"

        # --- Kernel Conntrack Metrics (component: kernel) ---
        # Variables declared at function level for JSON cache access
        if should_collect_component "kernel"; then
            if [[ -f /proc/sys/net/netfilter/nf_conntrack_count ]]; then
                conntrack_entries=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo "0")
            fi
            if [[ -f /proc/sys/net/netfilter/nf_conntrack_max ]]; then
                conntrack_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo "0")
            fi
            if [[ $conntrack_max -gt 0 ]]; then
                conntrack_utilization=$(awk -v e="$conntrack_entries" -v m="$conntrack_max" 'BEGIN {printf "%.2f", (e/m)*100}')
            fi
            metrics+="nftban_conntrack_used $conntrack_entries\n"
            metrics+="nftban_conntrack_max $conntrack_max\n"
            metrics+="nftban_conntrack_utilization $conntrack_utilization\n"
        fi

    fi  # end INVENTORY group

    # =========================================================================
    # NETWORK METRICS (LIVE group, component: network)
    # =========================================================================
    if group_active "live" && should_collect_component "network"; then

        # --- Bandwidth Metrics ---
        # Variables declared at function level for JSON cache access
        mkdir -p "$(dirname "$BANDWIDTH_STATE")" || return 1

        # Read bandwidth state once before loop (avoids per-interface TOCTOU)
        local _bw_prev_state=""
        [[ -f "$BANDWIDTH_STATE" ]] && _bw_prev_state=$(cat "$BANDWIDTH_STATE" 2>/dev/null) || true
        local _bw_new_state=""

        # Get all physical interfaces (exclude lo, docker, veth, etc.)
        for iface_path in /sys/class/net/*; do
            [[ ! -d "$iface_path" ]] && continue
            local iface="${iface_path##*/}"
            # Skip virtual interfaces
            [[ "$iface" =~ ^(lo|docker[0-9]*|veth.*|br-.*|virbr.*)$ ]] && continue
            local stats
            stats=$(get_interface_stats "$iface") || continue
        local rx_bytes rx_packets rx_errs rx_drop tx_bytes tx_packets tx_errs tx_drop
        IFS=$' \t\n' read -r rx_bytes rx_packets rx_errs rx_drop tx_bytes tx_packets tx_errs tx_drop <<< "$stats"

        # Per-interface metrics
        metrics+="nftban_network_rx_bytes{interface=\"${iface}\"} $rx_bytes\n"
        metrics+="nftban_network_tx_bytes{interface=\"${iface}\"} $tx_bytes\n"
        metrics+="nftban_network_rx_packets{interface=\"${iface}\"} $rx_packets\n"
        metrics+="nftban_network_tx_packets{interface=\"${iface}\"} $tx_packets\n"
        metrics+="nftban_network_rx_errors{interface=\"${iface}\"} $rx_errs\n"
        metrics+="nftban_network_tx_errors{interface=\"${iface}\"} $tx_errs\n"
        metrics+="nftban_network_rx_dropped{interface=\"${iface}\"} $rx_drop\n"
        metrics+="nftban_network_tx_dropped{interface=\"${iface}\"} $tx_drop\n"

        # Accumulate totals for Zabbix compatibility
        total_rx_bytes=$((total_rx_bytes + rx_bytes))
        total_tx_bytes=$((total_tx_bytes + tx_bytes))
        total_rx_packets=$((total_rx_packets + rx_packets))
        total_tx_packets=$((total_tx_packets + tx_packets))
        total_rx_errors=$((total_rx_errors + rx_errs))
        total_tx_errors=$((total_tx_errors + tx_errs))
        total_rx_dropped=$((total_rx_dropped + rx_drop))
        total_tx_dropped=$((total_tx_dropped + tx_drop))

        # Calculate Mbps from previous state (read from snapshot, not file)
        if [[ -n "$_bw_prev_state" ]]; then
            local prev_data prev_ts prev_rx prev_tx
            prev_data=$(echo "$_bw_prev_state" | grep "^${iface} " || echo "")
            if [[ -n "$prev_data" ]]; then
                IFS=$' \t\n' read -r _ prev_rx prev_tx prev_ts <<< "$prev_data"
                nftban_uint_vars prev_rx prev_tx prev_ts
                local rx_delta=$((rx_bytes - prev_rx))
                local tx_delta=$((tx_bytes - prev_tx))
                local time_delta=$((timestamp - prev_ts))
                [[ $rx_delta -lt 0 ]] && rx_delta=0  # Handle counter wrap
                [[ $tx_delta -lt 0 ]] && tx_delta=0
                local rx_mbps tx_mbps
                rx_mbps=$(calculate_mbps $rx_delta $time_delta)
                tx_mbps=$(calculate_mbps $tx_delta $time_delta)
                metrics+="nftban_network_rx_mbps{interface=\"${iface}\"} $rx_mbps\n"
                metrics+="nftban_network_tx_mbps{interface=\"${iface}\"} $tx_mbps\n"
                total_rx_mbps=$(echo "$total_rx_mbps + $rx_mbps" | bc -l 2>/dev/null || echo "$total_rx_mbps")
                total_tx_mbps=$(echo "$total_tx_mbps + $tx_mbps" | bc -l 2>/dev/null || echo "$total_tx_mbps")
                [[ "$total_rx_mbps" == .* ]] && total_rx_mbps="0${total_rx_mbps}"
                [[ "$total_tx_mbps" == .* ]] && total_tx_mbps="0${total_tx_mbps}"
            fi
        fi

        # Accumulate new state entry (write once after loop)
        _bw_new_state+="${iface} ${rx_bytes} ${tx_bytes} ${timestamp}\n"
    done

        # Write all bandwidth state entries atomically (single write instead of per-interface)
        if [[ -n "$_bw_new_state" ]]; then
            printf '%b' "$_bw_new_state" > "${BANDWIDTH_STATE}.tmp" 2>/dev/null && \
                mv -f "${BANDWIDTH_STATE}.tmp" "$BANDWIDTH_STATE" || rm -f "${BANDWIDTH_STATE}.tmp"
        fi

    # Total bandwidth and peaks
    metrics+="nftban_network_total_rx_mbps $total_rx_mbps\n"
    metrics+="nftban_network_total_tx_mbps $total_tx_mbps\n"

    local peaks
    peaks=$(update_bandwidth_peaks "$total_rx_mbps" "$total_tx_mbps" "$timestamp")
    IFS=$' \t\n' read -r peak_rx peak_tx <<< "$peaks"
    metrics+="nftban_bandwidth_peak_rx_mbps $peak_rx\n"
    metrics+="nftban_bandwidth_peak_tx_mbps $peak_tx\n"

    # -------------------------------------------------------------------------
    # NETWORK TOTALS (Zabbix-compatible aggregated counters)
    # These metrics align with Zabbix template keys:
    #   nftban.network.bytes_in, nftban.network.bytes_out
    #   nftban.network.packets_in, nftban.network.packets_out
    #   nftban.network.errors, nftban.network.packets_dropped
    #   nftban.bandwidth.in, nftban.bandwidth.out
    # -------------------------------------------------------------------------
    # Total bytes (counters)
    metrics+="nftban_network_bytes_received_total $total_rx_bytes\n"
    metrics+="nftban_network_bytes_sent_total $total_tx_bytes\n"

    # Total packets (counters)
    metrics+="nftban_network_packets_received_total $total_rx_packets\n"
    metrics+="nftban_network_packets_sent_total $total_tx_packets\n"

    # Total errors (combined RX+TX errors)
    total_errors=$((total_rx_errors + total_tx_errors))
    metrics+="nftban_network_errors_total $total_errors\n"

    # Total dropped packets (combined RX+TX dropped)
    total_dropped=$((total_rx_dropped + total_tx_dropped))
    metrics+="nftban_network_packets_dropped_total $total_dropped\n"

    # Bandwidth rate in bits per second (for Zabbix nftban.bandwidth.in/out)
    # Convert Mbps to bps: Mbps * 1000000
    bandwidth_in_bps=$(awk -v m="$total_rx_mbps" 'BEGIN {printf "%.0f", m * 1000000}')
    bandwidth_out_bps=$(awk -v m="$total_tx_mbps" 'BEGIN {printf "%.0f", m * 1000000}')
    metrics+="nftban_bandwidth_in_bps $bandwidth_in_bps\n"
    metrics+="nftban_bandwidth_out_bps $bandwidth_out_bps\n"

        # --- Connection Metrics ---
        # Variables declared at function level for JSON cache access
        conn_active=$(get_connection_stats active)
        conn_established=$(get_connection_stats established)
        conn_time_wait=$(get_connection_stats time_wait)
        metrics+="nftban_connections_active $conn_active\n"
        metrics+="nftban_connections_established $conn_established\n"
        metrics+="nftban_connections_time_wait $conn_time_wait\n"

    fi  # end NETWORK group (live + network component)

    # =========================================================================
    # GEOIP METRICS (INVENTORY group, component: geoip)
    # =========================================================================
    if group_active "inventory" && should_collect_component "geoip"; then
        # Find GeoIP database (DBIP or GeoLite2)
        local geoip_db=""
        for path in "${NFTBAN_CACHE_DIR}/geoip/dbip-country-lite.mmdb" \
                    "${NFTBAN_CACHE_DIR}/geoip/GeoLite2-Country.mmdb" \
                    "/var/lib/nftban/geoip/dbip-country-lite.mmdb" \
                    "/var/lib/nftban/geoip/GeoLite2-Country.mmdb"; do
            [[ -f "$path" ]] && { geoip_db="$path"; break; }
        done
        if [[ -n "$geoip_db" ]]; then
            local db_age_days
            db_age_days=$(( (timestamp - $(stat -c %Y "$geoip_db" 2>/dev/null || echo "$timestamp")) / 86400 ))
            metrics+="nftban_geoip_database_age_days $db_age_days\n"
            metrics+="nftban_geoip_database_present 1\n"
        else
            metrics+="nftban_geoip_database_present 0\n"
        fi

        # Count blocked countries
        local countries_blocked=0
        if [[ -d "${NFTBAN_CONFIG_DIR}/geoban.d" ]]; then
            countries_blocked=$(ls -1 "${NFTBAN_CONFIG_DIR}/geoban.d/"50-ban-*.conf 2>/dev/null | wc -l) || countries_blocked=0
        fi
        # v1.241: a switched-off GeoBan blocks no country, whatever files exist.
        # shellcheck source=/usr/lib/nftban/lib/module_authority.sh
        declare -F nftban_geoban_switched_off >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
        if declare -F nftban_geoban_switched_off >/dev/null 2>&1 && nftban_geoban_switched_off; then countries_blocked=0; fi
        metrics+="nftban_geoip_countries_blocked $countries_blocked\n"
    fi  # end GEOIP group

    # =========================================================================
    # CACHE METRICS (Single Source of Truth)
    # =========================================================================
    mkdir -p "$(dirname "$METRICS_CACHE")" || return 1
    mkdir -p "${NFTBAN_JSON_CACHE_DIR:-/var/cache/nftban/metrics}" || return 1

    # 1. Raw metrics cache (for Prometheus/Zabbix export)
    echo -e "$metrics" > "$METRICS_CACHE"

    # 2. JSON cache (Single Source of Truth for nftban stats and API)
    # This structure EXACTLY matches what nftban_stats.sh dashboard needs
    local json_cache="${NFTBAN_JSON_CACHE_DIR:-/var/cache/nftban/metrics}/stats.json"
    # v1.139.1 hotfix (FHS / distro-compat): the original fallback
    # `hostname -f 2>/dev/null || hostname` called the SAME missing binary in
    # both branches — on hosts that ship no `hostname` binary (CentOS Stream 10
    # / RHEL 10 base install) the exporter would abort rc=127. The fallback
    # chain below adds three real fallbacks: hostnamectl --static (systemd-
    # native), uname -n (POSIX, always available), /etc/hostname (kernel-set
    # nodename source), plus a literal "unknown" last-resort guard so the
    # exporter never exits 127 on this line regardless of host shape.
    local hostname
    hostname=$(timeout 2 hostname -f 2>/dev/null \
        || hostname 2>/dev/null \
        || hostnamectl --static 2>/dev/null \
        || uname -n 2>/dev/null \
        || cat /etc/hostname 2>/dev/null \
        || echo unknown)

    # Build JSON from collected metrics - SINGLE SOURCE OF TRUTH
    # All fields align with nftban_stats.sh generate_dashboard() requirements
    cat > "${json_cache}.tmp" <<EOF
{
  "schema_version": "2.0",
  "generated_at": "$(date -Iseconds)",
  "generated_epoch": $timestamp,
  "hostname": "$hostname",
  "collection_groups": "$collection_groups",
  "run_count": $(cat "$RUN_COUNT_FILE" 2>/dev/null || echo 0),
  "daemon": {
    "status": $status,
    "pid": $pid,
    "uptime_seconds": $uptime
  },
  "blacklist": {
    "ipv4": {
      "total": $(nftban_count_json "${active_v4:-UNKNOWN}"),
      "permanent": $(nftban_count_json "${blacklist_v4_perm:-UNKNOWN}"),
      "temporary": $(nftban_count_json "${blacklist_v4_temp:-UNKNOWN}")
    },
    "ipv6": {
      "total": $(nftban_count_json "${active_v6:-UNKNOWN}"),
      "permanent": $(nftban_count_json "${blacklist_v6_perm:-UNKNOWN}"),
      "temporary": $(nftban_count_json "${blacklist_v6_temp:-UNKNOWN}")
    },
    "total": $(nftban_count_json "${active_total:-UNKNOWN}")
  },
  "blacklist_manual": {
    "ipv4": $(nftban_count_json "${manual_v4:-UNKNOWN}"),
    "ipv6": $(nftban_count_json "${manual_v6:-UNKNOWN}"),
    "total": $(nftban_count_json "$(nftban_count_sum "${manual_v4:-UNKNOWN}" "${manual_v6:-UNKNOWN}")")
  },
  "whitelist": {
    "ipv4": $(nftban_count_json "${whitelist_v4:-UNKNOWN}"),
    "ipv6": $(nftban_count_json "${whitelist_v6:-UNKNOWN}"),
    "total": $(nftban_count_json "$(nftban_count_sum "${whitelist_v4:-UNKNOWN}" "${whitelist_v6:-UNKNOWN}")")
  },
  "feeds": {
    "enabled": ${feeds_enabled:-0},
    "loaded": ${feeds_loaded:-0},
    "failed": ${feeds_failed:-0},
    "ipv4_total": ${feeds_ipv4_total:-0},
    "ipv6_total": ${feeds_ipv6_total:-0},
    "ips_total": ${feeds_ips:-0}
  },
  "feed_health": {
    "sync_errors_total": ${feeds_sync_errors:-0},
    "stale_count": ${feeds_stale_count:-0}
  },
  "geoban": {
    "countries_blocked": ${geoban_countries_blocked:-0}
  },
  "bans_by_source": {
    "login": ${src_login:-0},
    "portscan": ${src_portscan:-0},
    "ddos": ${src_ddos:-0},
    "manual": ${src_manual:-0},
    "feeds": ${src_feeds:-0},
    "suricata": ${src_suricata:-0},
    "botscan": ${src_botscan:-0},
    "botguard": ${src_botguard:-0},
    "persistent": ${src_persistent:-0}
  },
  "bans_by_source_24h": {
    "login": ${src_login_24h:-0},
    "portscan": ${src_portscan_24h:-0},
    "ddos": ${src_ddos_24h:-0},
    "manual": ${src_manual_24h:-0},
    "feeds": ${src_feeds_24h:-0},
    "suricata": ${src_suricata_24h:-0}
  },
  "bans_by_reason_24h": {
    "ssh_invalid_user": ${rsn_ssh_invalid_user:-0},
    "ssh_preauth_disconnect": ${rsn_ssh_preauth_disconnect:-0},
    "ssh_auth_failure": ${rsn_ssh_auth_failure:-0},
    "module_ban": ${rsn_module_ban:-0},
    "other": ${rsn_other:-0}
  },
  "activity": {
    "total_bans": ${bans_total:-0},
    "unique_ips": ${unique_ips_total:-0},
    "unique_ips_24h": ${unique_ips_24h:-0},
    "bans_1h": ${bans_1h:-0},
    "bans_24h": ${bans_24h:-0},
    "bans_7d": ${bans_7d:-0},
    "bans_30d": ${bans_30d:-0},
    "rate_per_minute": ${rate:-0}
  },
  "firewall": {
    "sets_total": ${sets_count:-0},
    "elements_total": $(nftban_count_json "${elements_total:-UNKNOWN}")
  },
  "modules": {
    "enabled": ${mod_enabled:-0},
    "active": ${mod_active:-0},
    "failed": ${mod_failed:-0}
  },
  "module_status": {
    "login": ${module_login_status:-null},
    "portscan": ${module_portscan_status:-null},
    "ddos": ${module_ddos_status:-null},
    "suricata": ${module_suricata_status:-null},
    "feeds": ${module_feeds_status:-null},
    "geoban": ${module_geoban_status:-null},
    "watchdog": ${module_watchdog_status:-null},
    "botguard": ${module_botguard_status:-0}
  },
  "botguard": {
    "suspect": $(nftban_count_json "${bg_suspect:-UNKNOWN}"),
    "pending": $(nftban_count_json "${bg_pending:-UNKNOWN}"),
    "allow": $(nftban_count_json "${bg_allow:-UNKNOWN}"),
    "grey": $(nftban_count_json "${bg_grey:-UNKNOWN}"),
    "ban": $(nftban_count_json "${bg_ban:-UNKNOWN}"),
    "emergency": $(nftban_count_json "${bg_emergency:-UNKNOWN}"),
    "total_tracked": $(nftban_count_json "$(nftban_count_sum "${bg_suspect:-UNKNOWN}" "${bg_pending:-UNKNOWN}" "${bg_allow:-UNKNOWN}" "${bg_grey:-UNKNOWN}" "${bg_ban:-UNKNOWN}" "${bg_emergency:-UNKNOWN}")")
  },
  "memory": {
    "rss_bytes": ${rss:-0},
    "open_fds": ${fds:-0},
    "threads": ${threads:-0},
    "goroutines": ${goroutines:-0}
  },
  "server": {
    "hostname": "${server_hostname:-unknown}",
    "fqdn": "${server_fqdn:-unknown}",
    "os": "${server_os:-Linux}",
    "os_release": "${server_os_release:-Linux}",
    "kernel": "${server_kernel:-unknown}",
    "arch": "${server_arch:-unknown}",
    "cpu_model": "${server_cpu_model:-unknown}",
    "cpu_cores": ${cpu_cores:-1},
    "type": "${server_type:-physical}",
    "vendor": "${server_vendor:-Unknown}",
    "model": "${server_model:-Unknown}",
    "serial": "${server_serial:-N/A}",
    "primary_ip": "${server_primary_ip:-127.0.0.1}",
    "mac_address": "${server_mac:-00:00:00:00:00:00}",
    "subnet_mask": "${server_subnet_mask:-255.255.255.0}",
    "networks": "${server_networks:-lo:127.0.0.1}",
    "location": "${server_location:-Not configured}",
    "nftban_version": "${nftban_version:-unknown}",
    "memory_total_bytes": ${memory_total:-0},
    "memory_available_bytes": ${memory_available:-0},
    "memory_used_pct": ${memory_used_pct:-0},
    "uptime_seconds": ${server_uptime:-0},
    "disk_total_bytes": ${disk_total:-0},
    "disk_used_bytes": ${disk_used:-0},
    "disk_used_pct": ${disk_used_pct:-0}
  },
  "network": {
    "connections_active": ${conn_active:-0},
    "connections_established": ${conn_established:-0},
    "connections_time_wait": ${conn_time_wait:-0},
    "rx_mbps": ${total_rx_mbps:-0},
    "tx_mbps": ${total_tx_mbps:-0},
    "total_rx_mbps": ${total_rx_mbps:-0},
    "total_tx_mbps": ${total_tx_mbps:-0},
    "peak_rx_mbps": ${peak_rx:-0},
    "peak_tx_mbps": ${peak_tx:-0},
    "bytes_received_total": ${total_rx_bytes:-0},
    "bytes_sent_total": ${total_tx_bytes:-0},
    "packets_received_total": ${total_rx_packets:-0},
    "packets_sent_total": ${total_tx_packets:-0},
    "errors_total": ${total_errors:-0},
    "packets_dropped_total": ${total_dropped:-0},
    "bandwidth_in_bps": ${bandwidth_in_bps:-0},
    "bandwidth_out_bps": ${bandwidth_out_bps:-0}
  },
  "kernel": {
    "conntrack_entries": ${conntrack_entries:-0},
    "conntrack_max": ${conntrack_max:-0},
    "conntrack_utilization_percent": ${conntrack_utilization:-0},
    "softnet_drops": ${softnet_drops_total:-0},
    "softnet_drops_rate_per_minute": ${softnet_drops_rate:-0}
  },
  "eventbus": {
    "events_total": ${eventbus_events_total:-0},
    "events_by_type": {
      "ban": ${eventbus_events_ban:-0},
      "unban": ${eventbus_events_unban:-0},
      "login_fail": ${eventbus_events_login_fail:-0},
      "suricata_alert": ${eventbus_events_suricata_alert:-0},
      "feed_sync": ${eventbus_events_feed_sync:-0}
    },
    "events_dropped_total": ${eventbus_events_dropped_total:-0},
    "queue_size": ${eventbus_queue_size:-0},
    "handlers_total": ${eventbus_handlers_total:-0}
  }
}
EOF

    # Atomic write
    mv "${json_cache}.tmp" "$json_cache"
    chmod 640 "$json_cache"

    log_debug "Collected $(echo -e "$metrics" | wc -l) metrics → $json_cache"
}

