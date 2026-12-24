#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_banlog_history" meta:type="lib" meta:version="1.240.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="bans.log history across log rotation: the rotated copies a host has (numbered or dated, plain or .gz), the copies that can hold a time window, and the window's events with each event counted once"
# meta:inventory.files="/usr/lib/nftban/lib/nftban_banlog_history.sh"
# meta:inventory.binaries="gzip,sort,cut,stat,date,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# v1.240: one reader of the rotation set for every bans.log consumer that needs history older
# than the last rotation (nftban search, portscan stats, the PortScan aggregate's last-ban gate,
# the unified exporter's window counts). The Go side (internal/escalation CountRecentBans) uses
# the same file grammar, the same mtime bound and the same dedup rule.
#
# Sourcing this file sets no shell option and runs nothing; it only defines functions.

# Prevent double-loading
[[ -n "${_NFTBAN_BANLOG_HISTORY_LOADED:-}" ]] && return 0
_NFTBAN_BANLOG_HISTORY_LOADED=1

# nftban_banlog_rotated_files <live log path> [max]: the rotated copies of a log that exist on
# this host, OLDEST first, one path per line, at most <max> (default 32) newest ones.
# v1.240 BUG-SEARCH-MISSES-DATE-NAMED-ROTATED-BANS-LOG: install/config/nftban.logrotate sets
# neither dateext nor nodateext, so the host's /etc/logrotate.conf decides the names:
#   numbered  bans.log.1, bans.log.2.gz, ...           (Debian/Ubuntu default; higher N = older)
#   dated     bans.log-20261115, bans.log-20260819.gz  (EL default dateext; later date = newer;
#             a dateformat with dashes, bans.log-2026-11-15, is read the same way)
# Either may be compressed (.gz). Readers that opened only "<log>.1" saw no rotated history on
# a dateext host. When both styles exist (dateext switched on or off later) the numbered
# copies are listed first. Other names (bans.log.lock, editor backups) are ignored.
nftban_banlog_rotated_files() {
    local live="$1" max="${2:-32}" f sfx
    local -a num=() dat=() all=()
    [[ "$max" =~ ^[0-9]+$ ]] || max=32
    (( max > 0 )) || return 0
    for f in "$live".* "$live"-*; do
        [[ -f "$f" && -r "$f" ]] || continue
        sfx="${f#"$live"}"; sfx="${sfx%.gz}"
        if [[ "$sfx" =~ ^\.([0-9]+)$ ]]; then
            num+=("${BASH_REMATCH[1]}"$'\t'"$f")
        elif [[ "$sfx" =~ ^-([0-9][0-9-]{7,})$ ]]; then
            dat+=("${BASH_REMATCH[1]//-/}"$'\t'"$f")
        fi
    done
    if (( ${#num[@]} > 0 )); then
        mapfile -t -O "${#all[@]}" all < <(printf '%s\n' "${num[@]}" | sort -t $'\t' -k1,1nr | cut -f2-)
    fi
    if (( ${#dat[@]} > 0 )); then
        mapfile -t -O "${#all[@]}" all < <(printf '%s\n' "${dat[@]}" | sort -t $'\t' -k1,1n | cut -f2-)
    fi
    (( ${#all[@]} > 0 )) || return 0
    if (( ${#all[@]} > max )); then all=("${all[@]: -max}"); fi
    printf '%s\n' "${all[@]}"
}

# nftban_banlog_history_cat <live log path> [max]: the rotated copies (oldest first, .gz
# decompressed) and then the live log, as one stream in time order. Unreadable files are
# skipped. Bounded by nftban_banlog_rotated_files.
nftban_banlog_history_cat() {
    local live="$1" max="${2:-32}" f
    local -a files=()
    mapfile -t files < <(nftban_banlog_rotated_files "$live" "$max")
    [[ -r "$live" ]] && files+=("$live")
    for f in "${files[@]}"; do
        [[ -n "$f" ]] || continue
        case "$f" in
            *.gz) gzip -dc -- "$f" 2>/dev/null || true ;;
            *)    cat -- "$f" 2>/dev/null || true ;;
        esac
    done
}

# nftban_banlog_window_files <live log path> <cutoff epoch> [max]: the rotated copies (oldest
# first) that can hold an event at or after <cutoff>. BOUND (v1.240 rotation): a copy is not
# written after its newest line (rename+create; logrotate's gzip writes the .gz later still),
# so mtime >= its newest event; a copy with mtime < <cutoff> holds nothing in the window and is
# not opened. One stat for the whole set.
nftban_banlog_window_files() {
    local live="$1" cutoff="$2" max="${3:-32}" m f
    local -a files=()
    [[ "$cutoff" =~ ^[0-9]+$ ]] || return 0
    mapfile -t files < <(nftban_banlog_rotated_files "$live" "$max")
    (( ${#files[@]} > 0 )) && [[ -n "${files[0]}" ]] || return 0
    while IFS=' ' read -r m f; do
        [[ "$m" =~ ^[0-9]+$ && -n "$f" ]] || continue
        # `if`, not `&&`: this is the last command of the loop, so a copy older than the window
        # made the function return 1 after all its work (stat order: a host whose newest rotated
        # copy is older than the window). It runs in a process substitution, where the ERR trap of
        # the unified exporter then printed a false "aborted rc=1" (v1.242, FLEET-04).
        if (( m >= cutoff )); then printf '%s\n' "$f"; fi
    done < <(stat -c '%Y %n' -- "${files[@]}" 2>/dev/null || true)
}

# nftban_banlog_window_rotated_events <live log path> <cutoff epoch> [max]
# The events of the ROTATED copies at or after <cutoff>, for a reader that reads the live log
# itself (so the live log keeps its own meaning for that reader). One line = one event
# (DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS, local time).
#
# DEDUP RULE (v1.240 rotation, same rule as the PortScan aggregate's journal+file merge and as
# internal/escalation CountRecentBans): an identical line found in more than one file (a copy
# kept both plain and .gz after an interrupted compression, the same rotation under both
# naming styles, a copytruncate copy whose truncate did not happen, an operator copy) is
# counted max(its count in each file) times; identical lines inside ONE file (two events in
# the same second) keep their count. Output: every in-window line of the rotated copies, minus
# the copies of lines the live log (or a newer rotated copy) already holds, so that
#   (this output) + (the live log) = each event once.
#
# Cost bound: only copies from nftban_banlog_window_files are opened; lines older than the
# cutoff are dropped while read. A line can be a duplicate only if its time is not before the
# first event of a NEWER file (files are appended in time order), so only those lines are kept
# in memory (normally the last second of each copy); every other line is printed as read. The
# live log is read only up to the newest kept line, and only when a line was kept.
# Lines without a BLC-1 date (pre-BLC-1 epoch format) are not read from rotated copies.
nftban_banlog_window_rotated_events() {
    local live="$1" cutoff="$2" max="${3:-32}" cut f
    local -a files=()
    [[ "$cutoff" =~ ^[0-9]+$ ]] || return 0
    mapfile -t files < <(nftban_banlog_window_files "$live" "$cutoff" "$max")
    (( ${#files[@]} > 0 )) && [[ -n "${files[0]}" ]] || return 0
    # The .gz copies are opened through awk's command pipe in single quotes: a path with a quote
    # is not read (the log directory never has one).
    for f in "${files[@]}"; do [[ "$f" == *\'* ]] && return 0; done
    cut=$(date -d "@$cutoff" '+%Y-%m-%d|%H:%M:%S' 2>/dev/null) || return 0
    # ts(): the line's "YYYY-MM-DD|HH:MM:SS" prefix (sorts as time), or "" for any other shape.
    # substr checks, not split/regex: this runs on every line of up to 30 days of history.
    awk -v cut="$cut" '
        function rl(i) { if (cmd[i] != "") return (cmd[i] | getline L); return (getline L < f[i]) }
        function cl(i) { if (cmd[i] != "") close(cmd[i]); else close(f[i]) }
        function ts(s) {
            if (substr(s, 5, 1) == "-" && substr(s, 8, 1) == "-" && substr(s, 11, 1) == "|" && substr(s, 14, 1) == ":" && substr(s, 17, 1) == ":" && substr(s, 20, 1) == "|") return substr(s, 1, 19)
            return ""
        }
        BEGIN {
            live = ARGV[ARGC - 1]; nr = ARGC - 2
            for (i = 1; i <= nr; i++) { f[i] = ARGV[i]; cmd[i] = (f[i] ~ /\.gz$/) ? ("gzip -dc -- \047" f[i] "\047 2>/dev/null") : "" }
            # first event time of every file (newer files bound which lines can be duplicates)
            for (i = 1; i <= nr; i++) { first[i] = ""; while (rl(i) > 0) { t = ts(L); if (t != "") { first[i] = t; break } } cl(i) }
            lf = ""; while ((getline L < live) > 0) { t = ts(L); if (t != "") { lf = t; break } } close(live)
            m = lf
            for (i = nr; i >= 1; i--) { lb[i] = m; if (first[i] != "" && (m == "" || first[i] < m)) m = first[i] }
            nk = 0; mx = ""
            for (i = 1; i <= nr; i++) {
                nc = 0
                while (rl(i) > 0) {
                    t = ts(L); if (t == "" || t < cut) continue
                    if ((lb[i] != "" && t >= lb[i]) || (nk > 0 && (L in M)) || (nc > 0 && (L in cur))) {
                        cur[L]++; nc++; if (mx == "" || t > mx) mx = t; continue
                    }
                    print L
                }
                cl(i)
                for (k in cur) { if (!(k in M)) { M[k] = 0; nk++ } if (cur[k] > M[k]) M[k] = cur[k] }
                split("", cur)
            }
            if (nk > 0) {
                while ((getline L < live) > 0) { t = ts(L); if (t != "" && t > mx) break; if (L in M) lc[L]++ }
                close(live)
                for (k in M) { e = M[k] - ((k in lc) ? lc[k] : 0); while (e-- > 0) print k }
            }
            exit 0
        }' "${files[@]}" "$live" 2>/dev/null || true
}

export -f nftban_banlog_rotated_files
export -f nftban_banlog_history_cat
export -f nftban_banlog_window_files
export -f nftban_banlog_window_rotated_events
