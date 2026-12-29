#!/usr/bin/env bash
# =============================================================================
# NFTBan - Forensic foundation (F1): read-only per-IP investigation with an evidence contract
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="nftban_forensic"
# meta:type="core"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="nftban forensic status / forensic ip (v1.241 F1, FEAT-FORENSIC-INDEPENDENT-READ-ONLY-MODULE): collectors S1-S14, presence rules R0-R5, coverage classes INACTIVITY / PROVEN_GAP / POTENTIAL_INTERRUPTION / UNKNOWN_COVERAGE (conditions C1-C7, continuity signals K1-K3), the three exemption concepts, one aggregate read budget with max-min fair share and a second pass, human and JSON renderers. READ-ONLY: no firewall write, no mutating IPC, no cursor/spool change, no file, no lock."
# meta:inventory.files="/usr/lib/nftban/core/nftban_forensic.sh"
# meta:inventory.binaries="nft,jq,gzip,journalctl,systemctl,uptime,awk,stat,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,NFTBAN_FORENSIC_MAX_READ_BYTES,NFTBAN_FORENSIC_MAX_WALL_S"
# meta:inventory.config_files="/etc/nftban/whitelist.d/*.conf,/etc/nftban/conf.d/*/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (sources this identity cannot read are UNAVAILABLE)"
#
# Design: NFTBAN_ROADMAP/v1241_planning/GA_RECONCILIATION_2026_12_13/06_FORENSIC_HLD_F0_F1.md rev 4.
# Rule T0: incomplete evidence is never classified as clean. ABSENT only with FULL coverage.
# Sourcing this file defines functions and constants only.
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

[[ -n "${_NFTBAN_FORENSIC_LOADED:-}" ]] && return 0
_NFTBAN_FORENSIC_LOADED=1

# -----------------------------------------------------------------------------
# Constants (design constants, not config keys; HLD §2.7.1, §9.2)
# -----------------------------------------------------------------------------
readonly FX_SCHEMA="nftban.forensic.ip/1"
readonly FX_W_MAX=604800            # 7d, inclusive
readonly FX_W_LONG_MAX=2592000      # 30d, inclusive (--long-window)
readonly FX_B_STD=67108864          # 64 MiB aggregate read budget
readonly FX_B_LONG=268435456        # 256 MiB (--long-window)
readonly FX_T_STD=60                # wall time, seconds
readonly FX_T_LONG=120
readonly FX_RESERVE_S=2             # rendering reserve, never given to a reader
readonly FX_KEEP=500                # kept matching lines per reader (+ exact count)
readonly FX_MAX_MEMBERS=32          # rotated members per source
readonly FX_TAU_BOTSCAN=1800        # 3 x 10 min (nftban-botscan.timer)
readonly FX_TAU_MAINT=2700          # 3 x 15 min (nftban-maintenance.timer)
readonly FX_TAU_HEARTBEAT=900       # 3 x 5 min (LoginMon heartbeat in the nftband journal)
readonly FX_NFT_TIMEOUT=10          # per nft call (as cmd_search.sh)
readonly FX_JOURNAL_SLICE_MAX=20    # journal slice cap (40 with --long-window)

# Historical readers (HLD §9.2.2); fixed tie order S6, S4, S7, S9, S10, S8.
readonly FX_TIE_ORDER="journal banlog botscan portscan ddos loginmon"

# Suppression points (HLD §1.3): sources that drop exempt addresses before recording.
declare -gA FX_SUPP_POINT=(
    [botscan]="nftban_botscan.sh:1710"
    [portscan]="nftban_portscan_classic.sh:1192"
    [ddos]="nftban_ddos_classic.sh:1640"
)
declare -gA FX_LABEL=(
    [kernel]="kernel sets" [banlog]="bans.log + rotated" [permanent]="permanent record"
    [journal]="nftband journal" [botscan]="BotScan records" [portscan]="PortScan records"
    [ddos]="DDoS ladder records" [loginmon]="LoginMon records" [botguard]="BotGuard cache"
    [feeds]="feeds / country" [raw_http]="raw HTTP log analysis" [app]="application layer"
)
declare -gA FX_SRC_ID=(
    [kernel]="kernel.sets" [banlog]="banlog" [permanent]="permanent.record" [journal]="journal.nftband"
    [botscan]="detector.botscan" [portscan]="detector.portscan" [ddos]="detector.ddos"
    [loginmon]="detector.loginmon" [botguard]="botguard.cache" [feeds]="feeds.country"
    [raw_http]="http.raw_access_logs" [app]="app.layer"
)

# -----------------------------------------------------------------------------
# Small helpers
# -----------------------------------------------------------------------------
_fx_iso() { [[ "${1:-}" =~ ^-?[0-9]+$ ]] && date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s' ""; }
_fx_dur() {
    local s="${1:-0}" out=""
    [[ "$s" =~ ^[0-9]+$ ]] || { printf '?'; return 0; }
    if (( s >= 86400 )); then out+="$((s / 86400))d"; s=$((s % 86400)); fi
    if (( s >= 3600 )); then out+="$((s / 3600))h"; s=$((s % 3600)); fi
    if (( s >= 60 )); then out+="$((s / 60))m"; s=$((s % 60)); fi
    if (( s > 0 )) || [[ -z "$out" ]]; then out+="${s}s"; fi
    printf '%s' "$out"
}
_fx_mib() { awk -v b="${1:-0}" 'BEGIN { printf "%.1f", b / 1048576 }'; }
_fx_now() { date +%s; }
_fx_same_family() { [[ "$1" == *:* ]] && [[ "$2" == *:* ]] && return 0; [[ "$1" != *:* && "$2" != *:* ]]; }
# Prints the first ancestor directory of <path> that exists but is not searchable by this
# identity ("/var/lib/nftban/") and returns 0; returns 1 when every ancestor is searchable.
# A path under such a directory cannot be tested, so "-e false" is never read as "absent".
_fx_denied_ancestor() {
    local p="${1%/}" acc="" part
    local -a segs=()
    IFS='/' read -r -a segs <<< "${p#/}"
    for part in "${segs[@]}"; do
        acc+="/$part"
        [[ "$acc" == "$p" ]] && break
        if [[ -d "$acc" && ! -x "$acc" ]]; then printf '%s/' "$acc"; return 0; fi
    done
    return 1
}
# _fx_addl <assoc-name> <key> <line>: append a line to a newline-separated list value.
_fx_addl() {
    local -n _a="$1"
    if [[ -n "${_a[$2]:-}" ]]; then _a[$2]+=$'\n'"$3"; else _a[$2]="$3"; fi
}
# _forensic_open_stream <path> <op> [offset] [count]
# THE single file reader of this module (HLD §9.6 P2: a test replaces it to return EACCES).
#   op all   : the whole member (.gz decompressed)
#   op range : bytes [offset, offset+count) of a plain member (seek; no buffering)
# rc 13 + "Permission denied" on stderr when this identity cannot read the path; the timeout
# is the reader's time slice (_FX_TL); rc 124 = deadline.
_forensic_open_stream() {
    local p="$1" op="${2:-all}" off="${3:-0}" cnt="${4:-0}" tl="${_FX_TL:-60}"
    if [[ ! -r "$p" ]]; then echo "Permission denied: $p" >&2; return 13; fi
    (( tl < 1 )) && tl=1
    case "$op:$p" in
        all:*.gz) timeout "$tl" gzip -dc -- "$p" ;;
        all:*)    timeout "$tl" cat -- "$p" ;;
        # One process, no pipe: `tail | head -c` relied on SIGPIPE to stop tail. Where SIGPIPE is
        # ignored (systemd services by default, CI runners) tail failed with EPIPE (rc 1) and a
        # complete budgeted read was reported as a Read failure.
        range:*)  timeout "$tl" dd if="$p" iflag=skip_bytes,count_bytes skip="$off" count="$cnt" bs=65536 status=none ;;
    esac
}

# -----------------------------------------------------------------------------
# The one-pass record reader (awk). Formats:
#   banlog  YYYY-MM-DD|HH:MM:SS|SOURCE|IP|...      (local time; subject = field 4)
#   botscan ISO-8601 with offset|component|IP|...   (subject = field 3)
#   bracket [YYYY-MM-DD HH:MM:SS] message           (local time; subject = address token)
#   journal <epoch.usec> host ident[pid]: message   (journalctl -o short-unix; subject = ip=<addr>)
# Output: M (kept matching line), X (refusal point), C/G (continuity chunk / gap), J (clock jump),
# S (summary), Q (partial first line of a range read). O(1) state except the bounded outputs.
# -----------------------------------------------------------------------------
_fx_awk_prog() {
    cat <<'AWK'
function e(x) { return (x == "") ? "-" : x }   # empty field marker (tab is IFS whitespace in bash read)
function dfc(y, m, d,   era, yoe, doy, doe) {
    y -= (m <= 2); era = int((y >= 0 ? y : y - 399) / 400); yoe = y - era * 400
    doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    return era * 146097 + doe - 719468
}
function civ(s, o) { # "YYYY-MM-DD?HH:MM:SS" at offset o -> epoch (UTC civil arithmetic)
    if (substr(s, 5, 1) != "-" || substr(s, 8, 1) != "-" || substr(s, 14, 1) != ":" || substr(s, 17, 1) != ":") return -1
    return dfc(substr(s, 1, 4) + 0, substr(s, 6, 2) + 0, substr(s, 9, 2) + 0) * 86400 + substr(s, 12, 2) * 3600 + substr(s, 15, 2) * 60 + substr(s, 18, 2) - o
}
function ts(line,   t, z, sg) {
    if (fmt == "journal") { t = line; sub(/[ .].*/, "", t); return (t ~ /^[0-9]+$/) ? t + 0 : -1 }
    if (fmt == "banlog") { if (substr(line, 11, 1) != "|") return -1; return civ(line, tz) }
    if (fmt == "bracket") { if (substr(line, 1, 1) != "[") return -1; return civ(substr(line, 2), tz) }
    if (fmt == "botscan") {
        if (substr(line, 11, 1) != "T") return -1
        z = substr(line, 20, 1)
        if (z == "Z" || z == "|") return civ(line, 0)
        if (z != "+" && z != "-") return -1
        sg = (z == "-") ? -1 : 1
        return civ(line, sg * (substr(line, 21, 2) * 3600 + substr(line, 24, 2) * 60))
    }
    return -1
}
function tok(line,   p, rest, b, a, off) { # address token match (no neighbouring address chars)
    rest = line; off = 0
    while ((p = index(rest, ip)) > 0) {
        b = (off + p > 1) ? substr(line, off + p - 1, 1) : ""
        a = substr(line, off + p + length(ip), 1)
        if (b !~ /[0-9A-Fa-f:.]/ && a !~ /[0-9A-Fa-f:.]/) return 1
        off += p; rest = substr(line, off + 1)
    }
    return 0
}
function subj(line,   f) {
    if (ip == "") return 0
    if (fmt == "banlog") { split(line, f, "|"); return f[4] == ip }
    if (fmt == "botscan") { split(line, f, "|"); return f[3] == ip }
    if (fmt == "journal") return index(line, "ip=" ip) > 0 && tokj(line)
    return tok(line)
}
function tokj(line,   p, a) { p = index(line, "ip=" ip); a = substr(line, p + 3 + length(ip), 1); return a !~ /[0-9A-Fa-f:.]/ }
BEGIN { n = 0; first = ""; last = ""; anchor = ""; total = 0; inw = 0; kept = 0; nb = ""; oa = ""
        jumps = 0; prev = ""; unp = 0; bytes = 0; cf = ""; cl = ""; ng = 0; done = 0; partial = "" }
{
    bytes += length($0) + 1
    if (skipfirst && NR == 1) { partial = $0; next }
    if (skipbytes > 0 && bytes <= skipbytes) next
    t = ts($0)
    if (t < 0) { unp++; next }
    n++
    if (first == "" || t < first) first = t
    if (last == "" || t > last) last = t
    if (prev != "" && t < prev - 60 && t <= until && prev >= since) { jumps++; if (jumps <= 20) print "J\t" prev "\t" t }
    prev = t
    if (t <= since && (anchor == "" || t > anchor)) anchor = t
    if (contre != "" && $0 ~ contre && t >= ptlo && t <= until) {
        if (cf == "") cf = t
        if (cl != "" && t - cl > tau && ng < 500) { print "G\t" cl "\t" t; ng++ }
        if (cl == "" || t > cl) cl = t
    }
    if (subj($0)) {
        if (t >= since && t <= until) {
            inw++
            if (kept < keep) { print "M\t" t "\t" $0; kept++ }
            if (refre != "" && $0 ~ refre) print "X\t" t
        } else if (t < since) { if (nb == "" || t > nb) nb = t }
        else { if (oa == "" || t < oa) oa = t }
    }
}
END {
    if (cf != "") print "C\t" cf "\t" cl
    if (partial != "") print "Q\t" partial
    print "S\t" n "\t" e(first) "\t" e(last) "\t" e(anchor) "\t" inw "\t" kept "\t" e(nb) "\t" e(oa) "\t" jumps "\t" unp "\t" bytes
}
AWK
}

# -----------------------------------------------------------------------------
# Global run state (reset per run by _fx_reset)
# -----------------------------------------------------------------------------
_fx_reset() {
    declare -gA FX_PRES=() FX_PRES_REASON=() FX_COV=() FX_CLASSES=() FX_REASONS=() FX_INTERVALS=()
    declare -gA FX_EVENTS=() FX_COUNT=() FX_KEPT=() FX_NB=() FX_OA=() FX_ANCHOR=() FX_ANCHOR_MEM=()
    declare -gA FX_FIRST=() FX_LAST=() FX_NREC=() FX_RF=() FX_JUMPS=() FX_BOUND=() FX_CHUNKS=() FX_GAPS=()
    declare -gA FX_STYLE=() FX_MISSING=() FX_MEMREAD=() FX_MEMNOT=() FX_SIGNALS=() FX_TAU=()
    declare -gA FX_COVFROM=() FX_COVTO=() FX_INTERR=() FX_PGAPS=() FX_DETAIL=() FX_NOTE=()
    declare -gA R_MEMBERS=() R_DEMAND=() R_ALLOC=() R_PASS2=() R_READ=() R_STOP=() R_STARTED=() R_NEXT=()
    declare -gA R_CUTKIND=() R_CUTOFF=() R_CUTTAKEN=() R_PARTIAL=() R_SLICE=() R_DONE=() R_LIVE=() R_FMT=()
    declare -gA R_CONTRE=() R_KIND=() R_REFUSALS=() R_UNREADABLE=() R_NMEM=() R_DENIED=()
    declare -ga FX_EXEC_REASONS=() FX_CAPS=() FX_ORDER=() FX_CHANGES=() FX_INCOMPLETE=()
    FX_TOTAL_USED=0; FX_DEADLINE=0; FX_B=0; FX_WALL=0
    FX_K3_STATE=""; FX_K3_REASON=""; FX_NFTBAND_START=""; FX_BOOT=""; FX_JOURNAL_OK=""; FX_JOURNAL_WHY=""
    FX_CHANGES_STATE=""; FX_SUPPRESSED=""
    FX_CUR_MEMBER=""; FX_LAST_FIRST=""; FX_LAST_LAST=""; FX_PREV_FIRST=""; FX_RC_OPEN=0; FX_LAST_BYTES=0; FX_TZCHANGE=0
}

# -----------------------------------------------------------------------------
# Window parsing (HLD §4.2). Sets FX_SINCE FX_UNTIL FX_NOW FX_W FX_LONG. Returns 0, 1 (usage)
# or 4 (refused); FX_ERR holds the message.
# -----------------------------------------------------------------------------
_fx_parse_time() { # <text> -> epoch on stdout; rc 1 if not ISO-8601 UTC
    local t="$1"
    [[ "$t" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z$ ]] || return 1
    date -u -d "${t%Z}Z" +%s 2>/dev/null || return 1
}
# shellcheck disable=SC2034  # FX_ERR, FX_SINCE, FX_UNTIL, FX_W are read by cmd_forensic.sh and the renderers
_fx_window() {
    local since_arg="$1" until_arg="$2" long="$3" u s
    FX_NOW=$(_fx_now); FX_LONG="$long"; FX_ERR=""
    if [[ -n "$until_arg" ]]; then
        u=$(_fx_parse_time "$until_arg") || { FX_ERR="invalid --until '$until_arg' (ISO-8601 UTC, e.g. 2026-12-12T08:00:00Z)"; return 1; }
        (( u <= FX_NOW )) || { FX_ERR="--until is in the future: $until_arg"; return 1; }
    else
        u=$FX_NOW
    fi
    if [[ -z "$since_arg" ]]; then
        s=$((u - 86400))
    elif [[ "$since_arg" =~ ^([0-9]+)([mhd])$ ]]; then
        local n="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}" mul=60
        [[ "$unit" == h ]] && mul=3600
        [[ "$unit" == d ]] && mul=86400
        s=$((u - 10#$n * mul))
    else
        s=$(_fx_parse_time "$since_arg") || { FX_ERR="invalid --since '$since_arg' (Nm, Nh, Nd or ISO-8601 UTC)"; return 1; }
    fi
    (( u > s )) || { FX_ERR="the window is empty: --until must be after --since"; return 1; }
    FX_SINCE=$s; FX_UNTIL=$u; FX_W=$((u - s))
    if (( FX_W > FX_W_LONG_MAX )); then
        FX_ERR="window $(_fx_dur "$FX_W") ($FX_W s) is above the hard ceiling of 30d (2592000 s), even with --long-window"; return 4
    fi
    if (( FX_W > FX_W_MAX )) && [[ "$long" != "true" ]]; then
        FX_ERR="window $(_fx_dur "$FX_W") ($FX_W s) is above 7d (604800 s); use --long-window for up to 30d"; return 4
    fi
    return 0
}

# _fx_canon_ip <text> -> canonical address on stdout (IPv4-mapped IPv6 -> IPv4); rc 1 if invalid.
_fx_canon_ip() {
    local a="$1" o
    a="${a,,}"
    if [[ "$a" =~ ^::ffff:([0-9]{1,3}(\.[0-9]{1,3}){3})$ ]]; then a="${BASH_REMATCH[1]}"; fi
    if [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        local IFS=. ; local -a q
        read -r -a q <<< "$a"
        for o in "${q[@]}"; do (( 10#$o <= 255 )) || return 1; done
        printf '%d.%d.%d.%d' "$((10#${q[0]}))" "$((10#${q[1]}))" "$((10#${q[2]}))" "$((10#${q[3]}))"
        return 0
    fi
    if [[ "$a" == *:* && "$a" =~ ^[0-9a-f:.]+$ ]]; then
        if command -v python3 >/dev/null 2>&1; then
            o=$(python3 -c 'import ipaddress,sys
try:
    a=ipaddress.ip_address(sys.argv[1])
    m=getattr(a,"ipv4_mapped",None)
    print(m if m else a.compressed)
except Exception:
    sys.exit(1)' "$a" 2>/dev/null) || return 1
            printf '%s' "$o"; return 0
        fi
        printf '%s' "$a"; return 0
    fi
    return 1
}

# -----------------------------------------------------------------------------
# Point-in-time collectors (S1-S3, S5, S11-S14)
# -----------------------------------------------------------------------------
_fx_set_class() { # <set name> -> ban | exempt | state
    case "$1" in
        whitelist_*|http_bot_allow*) echo exempt ;;
        blacklist_*|campaign_prefix_*|http_bot_ban*) echo ban ;;
        *) echo state ;;
    esac
}
# S1: every address-typed set of the nftban table of the subject's family.
_fx_collect_kernel() {
    local ip="$1" fam="ip" typ="ipv4_addr" out err rc=0 s
    [[ "$ip" == *:* ]] && { fam="ip6"; typ="ipv6_addr"; }
    FX_KERNEL_SETS=""; FX_KERNEL_STATE=""; FX_KERNEL_WL=""; FX_KERNEL_EXPIRY=""
    if ! command -v nft >/dev/null 2>&1; then
        FX_PRES[kernel]="UNAVAILABLE"; FX_PRES_REASON[kernel]="nft not found"; FX_KERNEL_STATE="UNAVAILABLE(nft not found)"; return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        FX_PRES[kernel]="UNAVAILABLE"; FX_PRES_REASON[kernel]="jq missing"; FX_KERNEL_STATE="UNAVAILABLE(jq missing)"; return 0
    fi
    # stdout is the JSON payload (unbounded: every element); stderr is captured apart so the
    # error line is read from it, never cut out of the payload (G2 rule B).
    local errf; errf=$(nftban_mktemp) || errf=/dev/null
    out=$(timeout "$FX_NFT_TIMEOUT" nft -j list sets "$fam" 2>"$errf") || rc=$?
    err=""; [[ "$errf" != /dev/null ]] && { IFS= read -r err < "$errf" || true; rm -f -- "$errf"; }
    if (( rc != 0 )); then
        err="${err#Error: }"
        [[ $rc -eq 124 ]] && err="timed out after ${FX_NFT_TIMEOUT} s"
        FX_PRES[kernel]="UNAVAILABLE"; FX_PRES_REASON[kernel]="${err:-nft exit $rc}"
        FX_KERNEL_STATE="UNAVAILABLE(${err:-nft exit $rc})"; return 0
    fi
    local -a sets=()
    mapfile -t sets < <(printf '%s' "$out" | jq -r --arg t "$typ" '.nftables[]? | .set? // empty | select(.table == "nftban" and .type == $t) | .name' 2>/dev/null)
    if (( ${#sets[@]} == 0 )) || [[ -z "${sets[0]}" ]]; then
        FX_PRES[kernel]="UNAVAILABLE"; FX_PRES_REASON[kernel]="no nftban table (family $fam)"
        FX_KERNEL_STATE="UNAVAILABLE(no nftban table)"; return 0
    fi
    local member=() unread=() cls
    FX_KERNEL_UNREAD=""
    for s in "${sets[@]}"; do
        [[ -n "$s" ]] || continue
        rc=0; err=$(timeout "$FX_NFT_TIMEOUT" nft get element "$fam" nftban "$s" "{ $ip }" 2>&1 >/dev/null) || rc=$?
        if (( rc == 0 )); then member+=("$s")
        elif [[ "$err" == *"No such file or directory"* ]]; then :
        elif [[ "$(_fx_set_class "$s")" == state ]]; then FX_KERNEL_UNREAD+="${s} "   # state set: noted, no verdict
        else unread+=("$s: ${err%%$'\n'*}"); fi
    done
    local enforced=0 exempt=0
    for s in "${member[@]}"; do
        cls=$(_fx_set_class "$s")
        FX_KERNEL_SETS+="${s}|${cls}"$'\n'
        [[ "$cls" == ban ]] && enforced=1
        [[ "$cls" == exempt ]] && { exempt=1; FX_KERNEL_WL+="${s} "; }
    done
    if (( ${#member[@]} > 0 )); then FX_PRES[kernel]="PRESENT"; else FX_PRES[kernel]="ABSENT"; fi
    FX_COV[kernel]="POINT_IN_TIME"
    if (( ${#unread[@]} > 0 )); then
        # A set that was not read: no NOT_ENFORCED verdict can be given.
        FX_KERNEL_UNREAD+="$(printf "%s; " "${unread[@]}")"
        if (( enforced == 0 )); then
            FX_PRES[kernel]="UNAVAILABLE"; FX_PRES_REASON[kernel]="set not read: ${unread[0]}"
            FX_KERNEL_STATE="UNAVAILABLE(set not read: ${unread[0]})"; return 0
        fi
    fi
    if (( enforced )); then
        FX_KERNEL_STATE="ENFORCED"
        # expiry of the element in a timed ban set (nft -j shape of nftables 1.0.9)
        for s in "${member[@]}"; do
            [[ "$(_fx_set_class "$s")" == ban ]] || continue
            local e
            e=$(timeout "$FX_NFT_TIMEOUT" nft -j list set "$fam" nftban "$s" 2>/dev/null | jq -r --arg ip "$ip" '
                [ .nftables[]? | (.set? // empty) | .elem[]?
                  | if type == "string" then {val: .} elif (.elem.val? | type) == "string" then .elem else empty end
                  | select(.val == $ip) ] | first | if . == null then "range" else "\(.timeout // 0)|\(.expires // "")" end' 2>/dev/null) || e=""
            case "$e" in
                "") FX_KERNEL_EXPIRY+="${s}: expiry unknown (set not read); " ;;
                range) FX_KERNEL_EXPIRY+="${s}: covered by a range entry; " ;;
                0\|*) FX_KERNEL_EXPIRY+="${s}: permanent; " ;;
                *) local tmo="${e%%|*}" ex="${e#*|}"
                   if [[ "$ex" =~ ^[0-9]+$ ]]; then FX_KERNEL_EXPIRY+="${s}: timed ${tmo}s, expires $(_fx_iso $((FX_NOW + ex))); "
                   else FX_KERNEL_EXPIRY+="${s}: timed ${tmo}s; "; fi ;;
            esac
        done
    else
        FX_KERNEL_STATE="NOT_ENFORCED"
    fi
    : "$exempt"
    return 0
}

# S2: whitelist.d entries that cover the subject (file:line:entry). Uses _ip_in_cidr of
# lib/nftban_ip_evidence.sh (the search engine).
_fx_collect_configured() {
    local ip="$1" d="${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d" f n line entry
    FX_CONF_MATCHES=""; FX_CONF_STATE="ABSENT"
    local den
    if den=$(_fx_denied_ancestor "$d"); then FX_CONF_STATE="UNAVAILABLE(permission denied: $den)"; return 0; fi
    if [[ ! -d "$d" ]]; then FX_CONF_STATE="ABSENT"; return 0; fi
    if [[ ! -r "$d" || ! -x "$d" ]]; then FX_CONF_STATE="UNAVAILABLE(permission denied: $d)"; return 0; fi
    local unr_files=""
    for f in "$d"/*.conf; do
        [[ -e "$f" ]] || continue
        [[ -r "$f" ]] || { unr_files+="${f##*/} "; continue; }
        n=0
        while IFS= read -r line || [[ -n "$line" ]]; do
            n=$((n + 1))
            entry="${line%%#*}"; entry="${entry//[[:space:]]/}"; entry="${entry%%|*}"
            [[ -n "$entry" ]] || continue
            [[ "$entry" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] || continue
            if [[ "$entry" == "$ip" ]] || { [[ "$entry" == */* ]] && _fx_same_family "$ip" "$entry" && _ip_in_cidr "$ip" "$entry"; }; then
                FX_CONF_MATCHES+="whitelist.d/${f##*/}:${n}|${entry}"$'\n'
            fi
        done < <(_FX_TL=5 _forensic_open_stream "$f" all)
    done
    if [[ -n "$FX_CONF_MATCHES" ]]; then FX_CONF_STATE="PRESENT"
    elif [[ -n "$unr_files" ]]; then FX_CONF_STATE="UNAVAILABLE(permission denied: ${unr_files% })"
    fi
    return 0
}

# S3: the daemon's published never-ban list (membership only; class not exposed).
_fx_collect_daemon_list() {
    local ip="$1" f="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/exempt.list" line
    FX_DAEMON_LIST="not member"
    local den
    if den=$(_fx_denied_ancestor "$f"); then FX_DAEMON_LIST="UNAVAILABLE(permission denied: ${den})"; return 0; fi
    if [[ ! -e "$f" ]]; then FX_DAEMON_LIST="UNAVAILABLE(no list published: ${f})"; return 0; fi
    if [[ ! -r "$f" ]]; then FX_DAEMON_LIST="UNAVAILABLE(permission denied)"; return 0; fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"; line="${line//[[:space:]]/}"
        [[ -n "$line" ]] || continue
        if [[ "$line" == "$ip" ]] || { [[ "$line" == */* ]] && _fx_same_family "$ip" "$line" && _ip_in_cidr "$ip" "$line"; }; then
            FX_DAEMON_LIST="member"; return 0
        fi
    done < <(_FX_TL=5 _forensic_open_stream "$f" all)
    return 0
}

# S5: permanent-ban tracking record (now). _search_permanent_record is silent on an unreadable
# file, so readability is checked here first (an unread file is never "no record").
_fx_collect_permanent() {
    local ip="$1" f="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state/permanent_bans.json" rec
    FX_COV[permanent]="POINT_IN_TIME"
    local den
    if den=$(_fx_denied_ancestor "$f"); then FX_PRES[permanent]="UNAVAILABLE"; FX_PRES_REASON[permanent]="permission denied: $den"; return 0; fi
    if [[ ! -e "$f" ]]; then FX_PRES[permanent]="ABSENT"; FX_DETAIL[permanent]="no permanent-ban state file"; return 0; fi
    if [[ ! -r "$f" ]]; then FX_PRES[permanent]="UNAVAILABLE"; FX_PRES_REASON[permanent]="permission denied"; return 0; fi
    if ! command -v jq >/dev/null 2>&1; then FX_PRES[permanent]="UNAVAILABLE"; FX_PRES_REASON[permanent]="jq missing"; return 0; fi
    rec=$(_search_permanent_record "$ip")
    if [[ -n "$rec" ]]; then
        local at src age
        IFS='|' read -r at src age <<< "$rec"
        FX_PRES[permanent]="PRESENT"; FX_DETAIL[permanent]="tracked${at:+ since $(_fx_iso "$at")}${src:+ (source: $src)}${age:+ [$age]}"
    else
        FX_PRES[permanent]="ABSENT"
    fi
}

# S11: BotGuard temporary decision cache via IPC explain_ip (the only IPC method F1 uses).
_fx_collect_botguard() {
    local ip="$1" data
    FX_COV[botguard]="POINT_IN_TIME"
    if ! command -v jq >/dev/null 2>&1; then FX_PRES[botguard]="UNAVAILABLE"; FX_PRES_REASON[botguard]="jq missing"; return 0; fi
    # The explain client and the IPC library set strict shell options when sourced: they are
    # loaded and called in a child shell so the options of this module do not change.
    data=$(
        if ! declare -F nftban_botguard_explain_json >/dev/null 2>&1; then
            # shellcheck source=/usr/lib/nftban/lib/nftban_botguard_explain.sh
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_botguard_explain.sh" 2>/dev/null || exit 0
        fi
        if ! declare -F nft_ipc_request >/dev/null 2>&1; then
            # shellcheck source=/usr/lib/nftban/lib/nft_ipc.sh
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" 2>/dev/null || exit 0
        fi
        set +eEu +o pipefail
        # HLD §9.2.1 "Temp files: none in F1" (RO-L1 a/b): nft_ipc_request keeps socat's stderr in
        # a scratch file (lib/nft_ipc.sh, nftban_mktemp since v1.241). In this child shell only,
        # the helper answers /dev/null (the fallback nft_ipc_request already has), so no file is
        # created; the answer is unchanged.
        nftban_mktemp() { echo /dev/null; }
        nftban_botguard_explain_json "$ip" 2>/dev/null
    ) || data=""
    if [[ -z "$data" ]]; then
        FX_PRES[botguard]="UNAVAILABLE"; FX_PRES_REASON[botguard]="explain client gave no answer"; return 0
    fi
    if [[ "$(printf '%s' "$data" | jq -r '.cache_available // false' 2>/dev/null)" != "true" ]]; then
        local st; st=$(printf '%s' "$data" | jq -r '.state // "unavailable"' 2>/dev/null) || st="unavailable"
        FX_PRES[botguard]="UNAVAILABLE"; FX_PRES_REASON[botguard]="daemon cache ${st}"; return 0
    fi
    if [[ "$(printf '%s' "$data" | jq -r '.present // false' 2>/dev/null)" == "true" ]]; then
        FX_PRES[botguard]="PRESENT"
        FX_DETAIL[botguard]=$(printf '%s' "$data" | jq -r '"state \(.state // "-") (temporary), class \(.request_class // "-"), reason \(.reason // "-")"' 2>/dev/null)
    else
        FX_PRES[botguard]="ABSENT"
    fi
}

# S12: feeds (exact + CIDR containment) and country/GeoBan, now.
_fx_collect_feeds() {
    local ip="$1" ex="" ci="" cc="" core
    FX_COV[feeds]="POINT_IN_TIME"
    local fd="${NFTBAN_FEEDS_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/feeds}"
    local den
    if den=$(_fx_denied_ancestor "$fd/."); then FX_PRES[feeds]="UNAVAILABLE"; FX_PRES_REASON[feeds]="permission denied: $den"; return 0; fi
    if [[ -d "$fd" && ! -r "$fd" ]]; then FX_PRES[feeds]="UNAVAILABLE"; FX_PRES_REASON[feeds]="permission denied: feeds"; return 0; fi
    ex=$(NFTBAN_FEEDS_DIR="$fd" _search_feeds "$ip" 2>/dev/null) || ex=""
    ci=$(NFTBAN_FEEDS_DIR="$fd" _search_feeds_cidr "$ip" 2>/dev/null) || ci=""
    core="${NFTBAN_CORE_BIN:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core}"
    [[ -x "$core" ]] || core=$(command -v nftban-core 2>/dev/null) || core=""
    if [[ -n "$core" ]] && command -v jq >/dev/null 2>&1; then
        cc=$(timeout 5 "$core" geoip lookup "$ip" --json 2>/dev/null | jq -r '.country_code // empty' 2>/dev/null) || cc=""
        [[ "$cc" == "Unknown" || "$cc" == "null" ]] && cc=""
    fi
    local det=""
    [[ -n "$ex" ]] && det+="feeds (exact): ${ex//$'\n'/, }; "
    [[ -n "$ci" ]] && det+="feeds (CIDR): ${ci//$'\n'/, }; "
    if [[ -n "$cc" ]]; then
        det+="country ${cc}"
        [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/geoban.d/50-ban-${cc}.conf" ]] && det+=" (GeoBan: banned)"
        det+="; "
    else
        det+="country: not looked up (GeoIP unavailable); "
    fi
    FX_DETAIL[feeds]="${det%; }"
    if [[ -n "$ex" || -n "$ci" || "$det" == *"GeoBan: banned"* ]]; then FX_PRES[feeds]="PRESENT"; else FX_PRES[feeds]="ABSENT"; fi
}

# S13: prediction of CURRENT policy (emulate). Never evidence of the past. Runs in a child shell
# (nftban_emulate.sh defines its own _ip_in_cidr and sets shell options).
_forensic_predict() {
    local ip="$1" out dec
    # nftban-core emulate (preferred by nftban_emulate_packet) lives in <lib>/bin, which is not on
    # the operator PATH; the bash fallback of the emulate library runs only without it.
    local tl=15; [[ "${FX_DEADLINE:-0}" -gt 0 ]] && (( FX_DEADLINE - $(_fx_now) < 15 )) && tl=$(( FX_DEADLINE - $(_fx_now) - FX_RESERVE_S ))
    (( tl < 1 )) && { printf 'UNAVAILABLE(no time left)'; return 0; }
    # shellcheck disable=SC2016  # $1/$2 expand in the child shell
    out=$(timeout "$tl" env PATH="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin:$PATH" \
        NFTBAN_LIB_DIR="${NFTBAN_LIB_DIR:-/usr/lib/nftban}" NFTBAN_CONFIG_DIR="${NFTBAN_CONFIG_DIR:-/etc/nftban}" \
        NFTBAN_DATA_DIR="${NFTBAN_DATA_DIR:-/var/lib/nftban}" NFTBAN_LOG_DIR="${NFTBAN_LOG_DIR:-/var/log/nftban}" \
        bash -c 'source "$1/core/nftban_emulate.sh" >/dev/null 2>&1 || exit 3; set +eEu +o pipefail; nftban_emulate_packet "$2"' _ \
        "${NFTBAN_LIB_DIR:-/usr/lib/nftban}" "$ip" 2>/dev/null) || out=""
    [[ -n "$out" ]] || { printf 'UNAVAILABLE(emulate did not answer)'; return 0; }
    local mod=""
    if command -v jq >/dev/null 2>&1; then
        dec=$(printf '%s' "$out" | jq -r '.result.decision // .decision // empty' 2>/dev/null) || dec=""
        mod=$(printf '%s' "$out" | jq -r '.result.reason.module // empty' 2>/dev/null) || mod=""
    else
        dec=$(printf '%s' "$out" | grep -m1 -oE '"decision"[[:space:]]*:[[:space:]]*"[a-z]+"' | grep -oE '"[a-z]+"$' | tr -d '"') || dec=""
    fi
    case "$dec" in
        allow) printf 'allow%s' "${mod:+ ($mod)}" ;;
        block|drop|deny) printf 'drop%s' "${mod:+ ($mod)}" ;;
        *) printf 'UNAVAILABLE(no decision in the emulate answer)' ;;
    esac
}

# S14 (+ C4 b): package changes recorded by nftban update (update-runs/<run_id>, run_id starts
# with the UTC start time). v1.242: they are below the data folder; those of v1.241 and before are still
# in the log folder. A place that cannot be read is said (FX_CHANGES_GAP), never "none".
_fx_changes_dirs() { printf '%s\n' "${NFTBAN_DATA_DIR:-/var/lib/nftban}/update-runs" "${NFTBAN_LOG_DIR:-/var/log/nftban}/update-runs"; }
# JSON part for a place that could not be read, although the other one had changes
_fx_changes_gap_json() { [[ "$FX_CHANGES_STATE" != PRESENT || -z "$FX_CHANGES_GAP" ]] || printf ',"incomplete":%s' "$(_fx_js "$FX_CHANGES_GAP")"; }
_fx_collect_changes() {
    local d e t den
    FX_CHANGES=(); FX_CHANGES_GAP=""
    while IFS= read -r d; do
        if den=$(_fx_denied_ancestor "$d"); then FX_CHANGES_GAP="permission denied: $den"; continue; fi
        [[ -e "$d" || -L "$d" ]] || continue
        if [[ -L "$d" ]]; then FX_CHANGES_GAP="a link, not followed: $d"; continue; fi
        if [[ ! -r "$d" || ! -x "$d" ]]; then FX_CHANGES_GAP="permission denied: $d"; continue; fi
        for e in "$d"/*; do
            [[ -e "$e" ]] || continue
            e="${e##*/}"
            [[ "$e" =~ ^([0-9]{8})T([0-9]{6})Z ]] || continue
            local ds="${BASH_REMATCH[1]}" hs="${BASH_REMATCH[2]}"
            t=$(date -u -d "${ds:0:4}-${ds:4:2}-${ds:6:2}T${hs:0:2}:${hs:2:2}:${hs:4:2}Z" +%s 2>/dev/null) || continue
            (( t >= FX_SINCE && t <= FX_UNTIL )) && FX_CHANGES+=("$t")
        done
    done < <(_fx_changes_dirs)
    if (( ${#FX_CHANGES[@]} > 0 )); then
        mapfile -t FX_CHANGES < <(printf '%s\n' "${FX_CHANGES[@]}" | sort -n)
        FX_CHANGES_STATE="PRESENT"
    elif [[ -n "$FX_CHANGES_GAP" ]]; then
        FX_CHANGES_STATE="UNAVAILABLE($FX_CHANGES_GAP)"
    else
        FX_CHANGES_STATE="ABSENT"
    fi
}

# -----------------------------------------------------------------------------
# Writer liveness (K3) and host events (C4 a, c)
# -----------------------------------------------------------------------------
_fx_collect_liveness() {
    local v act boot
    FX_K3_STATE="unavailable"; FX_K3_REASON="writer continuity not verifiable"
    v=$(timeout 5 systemctl show nftband -p ActiveEnterTimestamp --value 2>/dev/null) || v=""
    act=$(timeout 5 systemctl is-active nftband 2>/dev/null) || true
    boot=$(timeout 5 uptime -s 2>/dev/null) || boot=""
    [[ -n "$boot" ]] && FX_BOOT=$(date -d "$boot" +%s 2>/dev/null) || FX_BOOT=""
    if [[ -n "$v" && "$v" != "n/a" ]]; then
        FX_NFTBAND_START=$(date -d "$v" +%s 2>/dev/null) || FX_NFTBAND_START=""
    fi
    if [[ -z "$FX_NFTBAND_START" ]]; then
        FX_K3_REASON="writer continuity not verifiable (systemctl show nftband gave no start time)"; return 0
    fi
    if [[ "$act" != "active" ]]; then
        FX_K3_STATE="no"; FX_K3_REASON="nftband is not active now (${act:-unknown})"; return 0
    fi
    if (( FX_NFTBAND_START > FX_UNTIL )); then
        FX_K3_STATE="no"; FX_K3_REASON="nftband started after the window ($(_fx_iso "$FX_NFTBAND_START")): continuity not provable by K3"; return 0
    fi
    if (( FX_NFTBAND_START > FX_SINCE )); then
        FX_K3_STATE="partial"; FX_K3_REASON="writer restart at $(_fx_iso "$FX_NFTBAND_START"): coverage may be interrupted"; return 0
    fi
    if [[ -n "$FX_BOOT" ]] && (( FX_BOOT > FX_SINCE )); then
        FX_K3_STATE="partial"; FX_K3_REASON="reboot at $(_fx_iso "$FX_BOOT"): coverage may be interrupted"; return 0
    fi
    FX_K3_STATE="yes"
    FX_K3_REASON="K3 nftband active since $(_fx_iso "$FX_NFTBAND_START"), boot $(_fx_iso "${FX_BOOT:-}")"
}

# Journal access for this identity (HLD §2.4): root, or a journal-reading group.
_fx_journal_access() {
    FX_JOURNAL_OK="no"; FX_JOURNAL_WHY=""
    if ! command -v journalctl >/dev/null 2>&1; then FX_JOURNAL_WHY="journalctl not found"; return 0; fi
    if [[ "$(id -u)" == "0" ]]; then FX_JOURNAL_OK="yes"; return 0; fi
    local g
    g=" $(id -nG 2>/dev/null) "
    case "$g" in *" systemd-journal "*|*" adm "*|*" wheel "*) FX_JOURNAL_OK="yes"; return 0 ;; esac
    FX_JOURNAL_WHY="permission: the system journal is readable by the root account or the systemd-journal group"
}

# -----------------------------------------------------------------------------
# Historical readers: member enumeration, demand estimate, budgeted streaming read
# -----------------------------------------------------------------------------
# _fx_members <live path>: newest first, one per line: kind<TAB>num<TAB>path<TAB>size<TAB>mtime<TAB>isize
#   kind live | num | dated ; unreadable members are listed (their read fails visibly).
_fx_members() {
    local live="$1" f sfx sz mt isz
    local -a num=() dat=()
    if [[ -e "$live" ]]; then
        IFS=$' \t\n' read -r sz mt < <(stat -c '%s %Y' -- "$live" 2>/dev/null || echo "0 0")
        printf 'live\t0\t%s\t%s\t%s\t%s\n' "$live" "$sz" "$mt" "$sz"
    fi
    for f in "$live".* "$live"-*; do
        [[ -f "$f" ]] || continue
        sfx="${f#"$live"}"; sfx="${sfx%.gz}"
        if [[ "$sfx" =~ ^\.([0-9]+)$ ]]; then num+=("${BASH_REMATCH[1]}"$'\t'"$f")
        elif [[ "$sfx" =~ ^-([0-9][0-9-]{7,})$ ]]; then dat+=("${BASH_REMATCH[1]//-/}"$'\t'"$f"); fi
    done
    {
        (( ${#num[@]} )) && printf '%s\n' "${num[@]}" | sort -t $'\t' -k1,1n | sed 's/^/num\t/'
        (( ${#dat[@]} )) && printf '%s\n' "${dat[@]}" | sort -t $'\t' -k1,1nr | sed 's/^/dated\t/'
    } | head -n "$FX_MAX_MEMBERS" | while IFS=$'\t' read -r k n f; do
        IFS=$' \t\n' read -r sz mt < <(stat -c '%s %Y' -- "$f" 2>/dev/null || echo "0 0")
        isz="$sz"
        if [[ "$f" == *.gz ]]; then
            isz=$(gzip -l -- "$f" 2>/dev/null | awk 'NR == 2 { print $2 }') || isz=""
            # ISIZE is modulo 2^32: a value below the compressed size is unknown -> 4x estimate.
            [[ "$isz" =~ ^[0-9]+$ ]] && (( isz >= sz )) || isz=$((sz * 4))
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$k" "$n" "$f" "$sz" "$mt" "$isz"
    done
    return 0
}

# _fx_plan_file <reader> <live> <fmt> <kind> <contre>: record members + demand estimate.
# Members that cannot hold an in-window record (mtime < since) are skipped by mtime EXCEPT the
# newest of them (it holds the anchor); a skipped member is never counted as covered.
_fx_plan_file() {
    local r="$1" live="$2" fmt="$3" kind="$4" contre="${5:-}" lo="${6:-$FX_SINCE}"
    R_LIVE[$r]="$live"; R_FMT[$r]="$fmt"; R_KIND[$r]="$kind"; R_CONTRE[$r]="$contre"
    R_DENIED[$r]=""
    local dir="${live%/*}"
    if [[ -d "$dir" && ! -x "$dir" ]] || [[ -d "$dir" && ! -r "$dir" ]]; then R_DENIED[$r]="$dir/"; fi
    R_MEMBERS[$r]="$(_fx_members "$live")"
    local d=0 k n p sz mt isz older=0 cnt=0
    while IFS=$'\t' read -r k n p sz mt isz; do
        [[ -n "$p" ]] || continue
        cnt=$((cnt + 1))
        if (( mt >= lo )) || [[ "$k" == live ]]; then d=$((d + isz))
        elif (( older == 0 )); then d=$((d + isz)); older=1; fi
    done <<< "${R_MEMBERS[$r]}"
    R_NMEM[$r]=$cnt
    R_DEMAND[$r]=$d; R_NEXT[$r]=0; R_READ[$r]=0; R_PASS2[$r]=0; R_STOP[$r]=""; R_DONE[$r]=0
}

# _fx_merge <reader> <src-id> <awk output>: fold one read into the source's evidence.
_fx_merge() {
    local r="$1" id="$2" out="$3" tag a b rest
    while IFS= read -r line; do
        tag="${line%%$'\t'*}"; rest="${line#*$'\t'}"
        case "$tag" in
            M) FX_KEPT[$id]=$(( ${FX_KEPT[$id]:-0} + 1 ))
               if (( ${FX_KEPT[$id]} <= FX_KEEP )); then _fx_addl FX_EVENTS "$id" "$rest"; fi ;;
            X) _fx_addl R_REFUSALS "$id" "${rest%%$'\t'*}" ;;
            C) _fx_addl FX_CHUNKS "$id" "$rest" ;;
            G) _fx_addl FX_GAPS "$id" "$rest" ;;
            J) a="${rest%%$'\t'*}"; b="${rest#*$'\t'}"; _fx_addl FX_JUMPS "$id" "$a|$b" ;;
            Q) R_PARTIAL[$r]="$rest" ;;
            S) local n f l an inw nb oa bytes
               IFS=$'\t' read -r n f l an inw _ nb oa _ _ bytes <<< "$rest"
               [[ "$f" == - ]] && f=""; [[ "$l" == - ]] && l=""; [[ "$an" == - ]] && an=""; [[ "$nb" == - ]] && nb=""; [[ "$oa" == - ]] && oa=""
               FX_NREC[$id]=$(( ${FX_NREC[$id]:-0} + ${n:-0} ))
               FX_COUNT[$id]=$(( ${FX_COUNT[$id]:-0} + ${inw:-0} ))
               if [[ -n "$f" ]] && { [[ -z "${FX_FIRST[$id]:-}" ]] || (( f < ${FX_FIRST[$id]} )); }; then FX_FIRST[$id]=$f; fi
               if [[ -n "$l" ]] && { [[ -z "${FX_LAST[$id]:-}" ]] || (( l > ${FX_LAST[$id]} )); }; then FX_LAST[$id]=$l; fi
               if [[ -n "$an" ]] && { [[ -z "${FX_ANCHOR[$id]:-}" ]] || (( an > ${FX_ANCHOR[$id]} )); }; then FX_ANCHOR[$id]=$an; FX_ANCHOR_MEM[$id]="$FX_CUR_MEMBER"; fi
               if [[ -n "$nb" ]] && { [[ -z "${FX_NB[$id]:-}" ]] || (( nb > ${FX_NB[$id]} )); }; then FX_NB[$id]=$nb; fi
               if [[ -n "$oa" ]] && { [[ -z "${FX_OA[$id]:-}" ]] || (( oa < ${FX_OA[$id]} )); }; then FX_OA[$id]=$oa; fi
               FX_LAST_BYTES=${bytes:-0}; FX_LAST_FIRST="$f"; FX_LAST_LAST="$l" ;;
        esac
    done < <(printf '%s\n' "$out" 2>/dev/null)
    # The exact total stays in FX_COUNT; FX_KEPT counts kept lines (bounded).
    if (( ${FX_KEPT[$id]:-0} > FX_KEEP )); then FX_KEPT[$id]=$FX_KEEP; fi
}

# _fx_run_awk <reader> <src-id> <fmt> <contre> <tau> <ptlo> <skipfirst> <skipbytes> <producer...>
# Runs "<producer> | awk" and folds the result. Sets FX_RC_OPEN (producer rc) and FX_LAST_BYTES.
_fx_run_awk() {
    local r="$1" id="$2" fmt="$3" contre="$4" tau="$5" ptlo="$6" skf="$7" skb="$8"; shift 8
    local refre="" out ps
    [[ "$id" == journal ]] && refre='REFUSED [(]never-ban exempt'
    local sip="$FX_IP"; [[ "$id" == maint || "$id" == k2botscan ]] && sip=""
    out=$(set +e +o pipefail; trap - ERR
        "$@" 2>"/dev/null" | LC_ALL=C awk -v fmt="$fmt" -v ip="$sip" -v since="$FX_SINCE" -v until="$FX_UNTIL" \
            -v tz="$FX_TZOFF" -v keep="$FX_KEEP" -v skipfirst="$skf" -v skipbytes="$skb" -v contre="$contre" \
            -v tau="$tau" -v ptlo="$ptlo" -v refre="$refre" "$(_fx_awk_prog)"
        printf 'PS\t%s\n' "${PIPESTATUS[0]}")
    ps="${out##*PS$'\t'}"; FX_RC_OPEN="${ps%%$'\n'*}"
    FX_LAST_BYTES=0
    _fx_merge "$r" "$id" "${out%PS$'\t'*}"
}

# Record a read failure / stop on a source.
_fx_read_failure() { _fx_addl FX_RF "$1" "$2"; }

# _fx_read_file <reader> <alloc> <slice_end> : budgeted newest-first read of a file reader.
# Pass 1 and pass 2 share this function; a cut member is resumed (plain: its unread head, the
# line at the cut joined; .gz: re-read only when it fits, already-read bytes skipped).
_fx_read_file() {
    local r="$1" alloc="$2" slice_end="$3" used=0
    local id="$r"
    # maint = maintenance.log step lines: the DDoS K2 continuity signal (own id, no subject match)
    local fmt="${R_FMT[$r]}" contre="${R_CONTRE[$r]}" tau=0 ptlo=$FX_SINCE
    case "$r" in portscan) tau=$FX_TAU_MAINT; ptlo=$((FX_SINCE - FX_TAU_MAINT)) ;;
                 maint) tau=$FX_TAU_MAINT; ptlo=$((FX_SINCE - FX_TAU_MAINT)) ;; esac
    local -a mem=()
    mapfile -t mem <<< "${R_MEMBERS[$r]}"
    local i="${R_NEXT[$r]}" k n p sz mt isz rem tl
    local lo=$FX_SINCE; [[ "$r" == maint ]] && lo=$ptlo
    while (( i < ${#mem[@]} )); do
        IFS=$'\t' read -r k n p sz mt isz <<< "${mem[$i]}"
        [[ -n "$p" ]] || { i=$((i + 1)); continue; }
        rem=$((alloc - used)); (( rem > 0 )) || { R_STOP[$r]="share"; break; }
        (( rem > FX_B - FX_TOTAL_USED )) && rem=$((FX_B - FX_TOTAL_USED))
        (( rem > 0 )) || { R_STOP[$r]="total"; break; }
        tl=$((slice_end - $(_fx_now))); (( tl > 0 )) || { R_STOP[$r]="deadline"; break; }
        _FX_TL=$tl; FX_CUR_MEMBER="${p##*/}"
        local cut=0 consumed=0
        if [[ -n "${R_CUTKIND[$r]:-}" ]]; then
            # resume a member cut in pass 1
            if [[ "${R_CUTKIND[$r]}" == tail ]]; then
                local off=${R_CUTOFF[$r]} cnt
                if (( off <= rem )); then cnt=$off; off=0; else cnt=$rem; off=$((off - rem)); cut=1; fi
                local part="${R_PARTIAL[$r]:-}"; R_PARTIAL[$r]=""
                _fx_run_awk "$r" "$id" "$fmt" "$contre" "$tau" "$ptlo" "$cut" 0 \
                    _fx_stream_join "$p" "$off" "$cnt" "$part"
                consumed=$cnt
                if (( cut )); then R_CUTOFF[$r]=$off; else R_CUTKIND[$r]=""; fi
            else # gz cut: re-read whole only if it fits; the read part is skipped
                if (( isz <= rem )); then
                    _fx_run_awk "$r" "$id" "$fmt" "$contre" "$tau" "$ptlo" 0 "${R_CUTTAKEN[$r]}" _forensic_open_stream "$p" all
                    consumed=$FX_LAST_BYTES; R_CUTKIND[$r]=""
                else
                    R_STOP[$r]="share"; _fx_addl FX_NOTE "$id" "budget cut inside ${p##*/}"; break
                fi
            fi
        elif [[ "$p" == *.gz ]]; then
            _fx_run_awk "$r" "$id" "$fmt" "$contre" "$tau" "$ptlo" 0 0 _fx_stream_head "$p" "$rem"
            consumed=$FX_LAST_BYTES
            # gzip is stopped by head at the cap. Where SIGPIPE is ignored (systemd services, CI
            # runners) it exits with EPIPE instead of 141; the reader got its full count, so that
            # status is the same budget stop, not a read failure. Timeout and EACCES keep theirs.
            if (( FX_RC_OPEN != 0 && FX_RC_OPEN != 124 && FX_RC_OPEN != 13 && consumed >= rem )); then FX_RC_OPEN=141; fi
            if (( FX_RC_OPEN == 141 || (FX_RC_OPEN == 0 && consumed >= rem && isz > rem) )); then
                cut=1; R_CUTKIND[$r]="gz"; R_CUTTAKEN[$r]=$consumed
            fi
        else
            if (( sz > rem )); then
                _fx_run_awk "$r" "$id" "$fmt" "$contre" "$tau" "$ptlo" 1 0 _forensic_open_stream "$p" range $((sz - rem)) "$rem"
                consumed=$rem; cut=1; R_CUTKIND[$r]="tail"; R_CUTOFF[$r]=$((sz - rem))
            else
                _fx_run_awk "$r" "$id" "$fmt" "$contre" "$tau" "$ptlo" 0 0 _forensic_open_stream "$p" all
                consumed=$FX_LAST_BYTES
            fi
        fi
        (( consumed < 0 )) && consumed=0
        used=$((used + consumed)); FX_TOTAL_USED=$((FX_TOTAL_USED + consumed))
        case "$FX_RC_OPEN" in
            0|141) ;;
            13) _fx_read_failure "$id" "${p##*/}|permission denied"; R_UNREADABLE[$r]=$(( ${R_UNREADABLE[$r]:-0} + 1 )); cut=0; R_CUTKIND[$r]="" ;;
            124) R_STOP[$r]="deadline"; _fx_addl FX_MEMNOT "$id" "${p##*/}"; break ;;
            *) _fx_read_failure "$id" "${p##*/}|read error (rc ${FX_RC_OPEN})"; cut=0; R_CUTKIND[$r]="" ;;
        esac
        # copytruncate boundary (C5): the rotation instant lies between this (older) member's last
        # record and the newer member's first record (now when the newer members hold none). It is
        # inside the window when that interval meets [since, until]; shown at its newer end.
        if [[ "${R_KIND[$r]}" == copytruncate && "$k" != live ]]; then
            local b_lo="${FX_LAST_LAST:-0}" b_hi="${FX_PREV_FIRST:-$FX_NOW}"
            [[ -n "$b_lo" ]] || b_lo=0
            if (( b_hi > FX_SINCE && b_lo <= FX_UNTIL )); then
                (( b_hi > FX_UNTIL )) && b_hi=$FX_UNTIL
                _fx_addl FX_BOUND "$id" "$b_hi"
            fi
        fi
        [[ -n "$FX_LAST_FIRST" ]] && FX_PREV_FIRST="$FX_LAST_FIRST"
        _fx_addl FX_MEMREAD "$id" "${p##*/}"
        if (( cut )); then R_STOP[$r]="share"; break; fi
        i=$((i + 1)); R_NEXT[$r]=$i
        # anchor reached: older members are not needed
        if [[ -n "${FX_ANCHOR[$id]:-}" && "$r" != maint ]]; then R_DONE[$r]=1; break; fi
        if [[ "$r" == maint && -n "$FX_LAST_FIRST" ]] && (( FX_LAST_FIRST <= lo )); then R_DONE[$r]=1; break; fi
    done
    (( i >= ${#mem[@]} )) && R_DONE[$r]=1
    R_NEXT[$r]=$i
    R_READ[$r]=$(( ${R_READ[$r]:-0} + used ))
    return 0
}
_fx_stream_head() { _forensic_open_stream "$1" all | head -c "$2"; return "${PIPESTATUS[0]}"; }
_fx_stream_join() { # <path> <offset> <count> <partial line>: the head part + the line cut in pass 1
    local rc=0
    _forensic_open_stream "$1" range "$2" "$3" || rc=$?
    [[ -n "$4" ]] && printf '%s\n' "$4"
    return "$rc"
}

# Journal reader (S6): nftband unit, bounded, exact ip= token.
_fx_read_journal() {
    local alloc="$1" slice_end="$2" tl rc an
    if [[ "$FX_JOURNAL_OK" != yes ]]; then R_DONE[journal]=1; return 0; fi
    tl=$((slice_end - $(_fx_now))); (( tl > FX_JOURNAL_SLICE_CAP )) && tl=$FX_JOURNAL_SLICE_CAP
    (( tl > 0 )) || { R_STOP[journal]="deadline"; return 0; }
    # C1 anchor: one entry at or before since
    an=$(timeout 5 journalctl -u nftband -U "@${FX_SINCE}" -n 1 -o short-unix -q --no-pager 2>/dev/null | awk 'NR == 1 { sub(/[ .].*/, ""); print }') || an=""
    [[ "$an" =~ ^[0-9]+$ ]] && { FX_ANCHOR[journal]=$an; FX_ANCHOR_MEM[journal]="journal"; }
    _FX_TL=$tl; FX_CUR_MEMBER="journal"
    _fx_run_awk journal journal journal '[[]LOGINMON[]] loginmon_source_binding_heartbeat' "$FX_TAU_HEARTBEAT" $((FX_SINCE - FX_TAU_HEARTBEAT)) 0 0 \
        _fx_journal_stream nftband $((FX_SINCE - FX_TAU_HEARTBEAT)) "$FX_UNTIL" "$alloc" "$tl"
    rc=$FX_RC_OPEN
    R_READ[journal]=$FX_LAST_BYTES; FX_TOTAL_USED=$((FX_TOTAL_USED + FX_LAST_BYTES))
    [[ -n "${FX_ANCHOR[journal]:-}" ]] || unset 'FX_ANCHOR[journal]'
    if (( rc == 124 )); then R_STOP[journal]="deadline"
    elif (( FX_LAST_BYTES >= alloc )); then R_STOP[journal]="share"; fi
    R_DONE[journal]=1
    [[ -n "${R_STOP[journal]}" ]] && R_DONE[journal]=0
}
_fx_journal_stream() { # <unit> <from> <to> <bytes> <timeout>
    timeout "$5" journalctl -u "$1" -S "@$2" -U "@$3" -o short-unix -q --no-pager 2>/dev/null | head -c "$4"
    local -a ps=("${PIPESTATUS[@]}")
    (( ps[0] == 124 )) && return 124
    return 0
}

# Continuity reader: K2 points of nftban-botscan (journal), maintenance.log step lines (file),
# journald suppression lines. Every byte counts against its allocation.
_fx_read_continuity() {
    local alloc="$1" slice_end="$2" used=0 tl
    tl=$((slice_end - $(_fx_now))); (( tl > 0 )) || { R_STOP[continuity]="deadline"; return 0; }
    if [[ "$FX_JOURNAL_OK" == yes ]]; then
        local half=$((alloc / 4))
        _FX_TL=$tl
        _fx_run_awk continuity k2botscan journal '[[]botscan-processor[]]' "$FX_TAU_BOTSCAN" $((FX_SINCE - FX_TAU_BOTSCAN)) 0 0 \
            _fx_journal_stream nftban-botscan $((FX_SINCE - FX_TAU_BOTSCAN)) "$FX_UNTIL" "$half" "$tl"
        used=$((used + FX_LAST_BYTES))
        (( FX_RC_OPEN == 124 )) && R_STOP[continuity]="deadline"
        # journald rate limiting of the writing units (C4 j)
        local sup
        sup=$(set +o pipefail; timeout "$tl" journalctl -u systemd-journald -S "@${FX_SINCE}" -U "@${FX_UNTIL}" -o short-unix -q --no-pager 2>/dev/null \
            | head -c "$half" | LC_ALL=C awk '/Suppressed [0-9]+ messages from (nftband|nftban-botscan)/ { t = $1; sub(/\..*/, "", t); m = $0; sub(/.*Suppressed /, "", m); print t "\t" m }' | head -n 50)
        used=$((used + ${#sup}))
        FX_SUPPRESSED="$sup"
    fi
    FX_TOTAL_USED=$((FX_TOTAL_USED + used))
    R_READ[continuity]=$used
    if [[ -n "${R_MEMBERS[maint]:-}" ]]; then
        R_NEXT[maint]=0; FX_PREV_FIRST=""
        _fx_read_file maint $((alloc - used)) "$slice_end"
        R_READ[continuity]=$(( R_READ[continuity] + ${R_READ[maint]:-0} ))
        [[ -n "${R_STOP[maint]:-}" ]] && R_STOP[continuity]="${R_STOP[maint]}"
    fi
    [[ -n "${R_STOP[continuity]:-}" ]] || R_DONE[continuity]=1
}

# -----------------------------------------------------------------------------
# Budget planner (HLD §9.2.2): max-min fair share, continuity first, ascending allocation,
# time slices, second pass for readers stopped at their share.
# -----------------------------------------------------------------------------
_fx_waterfill() { # <budget> <readers...> -> "reader alloc" lines (unbounded demand = journal)
    local B="$1"; shift
    local -a left=("$@") next=()
    local s r d changed=1
    declare -A al=()
    while (( ${#left[@]} > 0 && changed )); do
        changed=0; s=$((B / ${#left[@]})); next=()
        for r in "${left[@]}"; do
            d="${R_DEMAND[$r]:--1}"
            if (( d >= 0 && d <= s )); then al[$r]=$d; B=$((B - d)); changed=1; else next+=("$r"); fi
        done
        left=("${next[@]}")
    done
    if (( ${#left[@]} > 0 )); then s=$((B / ${#left[@]})); for r in "${left[@]}"; do al[$r]=$s; done; fi
    for r in "${!al[@]}"; do printf '%s %s\n' "$r" "${al[$r]}"; done
}

_fx_run_readers() {
    local -a rs=(journal banlog botscan portscan ddos loginmon)
    local r line
    # pass 1 allocation over all seven readers (continuity included)
    while IFS=$' \t\n' read -r r line; do R_ALLOC[$r]=$line; done < <(_fx_waterfill "$FX_B" continuity "${rs[@]}")
    # reading order: continuity first, then ascending allocation, ties S6 S4 S7 S9 S10 S8
    FX_ORDER=(continuity)
    local ord
    ord=$(for r in "${rs[@]}"; do
        local t=0; local -a _tie=(); IFS=' ' read -ra _tie <<<"$FX_TIE_ORDER"; for x in "${_tie[@]}"; do [[ "$x" == "$r" ]] && break; t=$((t + 1)); done
        printf '%020d %02d %s\n' "${R_ALLOC[$r]}" "$t" "$r"; done | sort | awk '{ print $3 }')
    mapfile -t -O 1 FX_ORDER <<< "$ord"
    local nleft=${#FX_ORDER[@]} now slice_end
    for r in "${FX_ORDER[@]}"; do
        now=$(_fx_now)
        if (( now >= FX_DEADLINE - FX_RESERVE_S )); then
            R_STOP[$r]="not_started"; R_STARTED[$r]="false"; nleft=$((nleft - 1)); continue
        fi
        R_SLICE[$r]=$(( (FX_DEADLINE - FX_RESERVE_S - now) / nleft ))
        slice_end=$((now + R_SLICE[$r])); R_STARTED[$r]="true"
        FX_PREV_FIRST=""
        case "$r" in
            continuity) _fx_read_continuity "${R_ALLOC[$r]}" "$slice_end" ;;
            journal) _fx_read_journal "${R_ALLOC[$r]}" "$slice_end" ;;
            *) [[ -n "${R_MEMBERS[$r]}" ]] && _fx_read_file "$r" "${R_ALLOC[$r]}" "$slice_end" || R_DONE[$r]=1 ;;
        esac
        nleft=$((nleft - 1))
    done
    # pass 2: unused budget to readers stopped at their share (file readers)
    local U=$((FX_B - FX_TOTAL_USED))
    local -a p2=()
    for r in "${FX_ORDER[@]}"; do
        [[ "${R_STOP[$r]:-}" == share && "$r" != journal && "$r" != continuity ]] && p2+=("$r")
    done
    if (( U > 0 && ${#p2[@]} > 0 )); then
        local -A saved=()
        for r in "${p2[@]}"; do saved[$r]="${R_DEMAND[$r]}"; R_DEMAND[$r]=$(( R_DEMAND[$r] > R_READ[$r] ? R_DEMAND[$r] - R_READ[$r] : 1 )); done
        local -A a2=()
        while IFS=$' \t\n' read -r r line; do a2[$r]=$line; done < <(_fx_waterfill "$U" "${p2[@]}")
        nleft=${#p2[@]}
        for r in "${p2[@]}"; do
            R_DEMAND[$r]="${saved[$r]}"
            now=$(_fx_now)
            (( now < FX_DEADLINE - FX_RESERVE_S )) || { R_STOP[$r]="deadline"; continue; }
            slice_end=$(( now + (FX_DEADLINE - FX_RESERVE_S - now) / nleft )); nleft=$((nleft - 1))
            local before=${R_READ[$r]}
            R_STOP[$r]=""
            _fx_read_file "$r" "${a2[$r]}" "$slice_end"
            R_PASS2[$r]=$(( R_READ[$r] - before ))
        done
    fi
    # final stop kinds: total exhausted
    for r in "${FX_ORDER[@]}"; do
        if [[ -z "${R_STOP[$r]:-}" && "${R_DONE[$r]:-0}" != 1 ]] && (( FX_TOTAL_USED >= FX_B )); then R_STOP[$r]="total"; fi
    done
}

# -----------------------------------------------------------------------------
# Coverage (HLD §2.7) and presence (§2.3) per historical source
# -----------------------------------------------------------------------------
# _fx_points_uncovered <id> <tau>: uncovered intervals "a|b" from the K1/K2 chunks and gaps.
_fx_points_uncovered() {
    local id="$1" tau="$2" chunks gaps
    chunks="${FX_CHUNKS[$id]:-}"; gaps="${FX_GAPS[$id]:-}"
    if [[ -z "$chunks" ]]; then printf '%s|%s\n' "$FX_SINCE" "$FX_UNTIL"; return 0; fi
    { printf '%s\n' "$chunks" | sort -n -k1,1 | awk -v s="$FX_SINCE" -v u="$FX_UNTIL" -v tau="$tau" -F'\t' '
        { if (NR == 1) { if ($1 > s) print s "|" $1; pl = $2; next }
          if ($1 - pl > tau) print pl "|" $1; if ($2 > pl) pl = $2 }
        END { if (u - pl > tau) print pl "|" u }'
      [[ -n "$gaps" ]] && printf '%s\n' "$gaps" | tr '\t' '|'; } | sort -n -t'|' -k1,1 | uniq
}

_fx_classify() {
    local id="$1" exempt_signal="$2"
    local -a cls=() rs=() iv=()
    local proof="" sig="" tau="" x
    # C6 read failures + budget stops, whole-source unavailability
    local reader="$id" nmem="${R_NMEM[$id]:-0}" nunread="${R_UNREADABLE[$id]:-0}"
    if [[ "$id" == journal && "$FX_JOURNAL_OK" != yes ]]; then
        FX_PRES[$id]="UNAVAILABLE"; FX_PRES_REASON[$id]="${FX_JOURNAL_WHY}"; FX_COV[$id]="NONE"; FX_CLASSES[$id]=""; return 0
    fi
    if [[ "$id" != journal ]]; then
        if [[ -n "${R_DENIED[$id]:-}" ]]; then
            FX_PRES[$id]="UNAVAILABLE"; FX_PRES_REASON[$id]="permission denied: ${R_DENIED[$id]}"; FX_COV[$id]="NONE"; FX_CLASSES[$id]=""; return 0
        fi
        if (( nmem == 0 )); then
            FX_PRES[$id]="INDETERMINATE"; FX_PRES_REASON[$id]="no log file: ${R_LIVE[$id]##*/}"; FX_COV[$id]="NONE"
            FX_CLASSES[$id]="UNKNOWN_COVERAGE"; _fx_addl FX_REASONS "$id" "no log file: ${R_LIVE[$id]##*/}"
            (( ${FX_COUNT[$id]:-0} > 0 )) || true; return 0
        fi
        local nread; nread=$(printf "%s\n" "${FX_MEMREAD[$id]:-}" | awk "NF" | wc -l)
        if (( nunread > 0 && nunread >= nread )); then
            FX_PRES[$id]="UNAVAILABLE"; FX_PRES_REASON[$id]="permission denied"; FX_COV[$id]="NONE"; FX_CLASSES[$id]=""; return 0
        fi
        # live file unreadable but older members read: still a failure of the newest member
    fi
    if [[ -n "${FX_RF[$id]:-}" ]]; then
        cls+=(PROVEN_GAP)
        while IFS='|' read -r x rest; do [[ -n "$x" ]] && rs+=("read failure: $x ($rest)"); done <<< "${FX_RF[$id]}"
    fi
    local stop="${R_STOP[$reader]:-}"
    [[ "$id" == ddos && -z "$stop" ]] && true
    if [[ -n "$stop" ]]; then
        cls+=(PROVEN_GAP); rs+=("Resource limit reached: ${reader} ${stop}")
        [[ -n "${FX_NOTE[$id]:-}" ]] && rs+=("${FX_NOTE[$id]//$'\n'/; }")
    fi
    # C1 anchor
    if [[ -z "${FX_ANCHOR[$id]:-}" ]]; then
        cls+=(UNKNOWN_COVERAGE); rs+=("retention: no record at or before since")
        iv+=("${FX_SINCE}|${FX_FIRST[$id]:-$FX_UNTIL}|UNKNOWN_COVERAGE|retention: no record at or before since")
    fi
    # C2 chain
    local style="" k n p sz mt isz lastnum=0 needed_dated=0 mixed=0 hasnum=0 hasdat=0
    local -a readm=()
    mapfile -t readm <<< "${FX_MEMREAD[$id]:-}"
    if [[ "$id" != journal ]]; then
        while IFS=$'\t' read -r k n p sz mt isz; do
            [[ -n "$p" ]] || continue
            [[ "$k" == num ]] && hasnum=1
            [[ "$k" == dated ]] && hasdat=1
        done <<< "${R_MEMBERS[$id]}"
        (( hasnum && hasdat )) && mixed=1
        style="numbered"; (( hasdat && !hasnum )) && style="dated"; (( mixed )) && style="mixed"
        local m
        for m in "${readm[@]}"; do
            [[ -n "$m" ]] || continue
            if [[ "$m" =~ \.([0-9]+)(\.gz)?$ ]]; then
                n="${BASH_REMATCH[1]}"
                if (( n > lastnum + 1 )); then
                    local q; for (( q = lastnum + 1; q < n; q++ )); do _fx_addl FX_MISSING "$id" ".$q"; done
                    cls+=(PROVEN_GAP); rs+=("rotation: member .$((lastnum + 1)) missing")
                fi
                lastnum=$n
            elif [[ "$m" =~ -[0-9]{8} ]]; then needed_dated=1; fi
        done
        if (( needed_dated )); then cls+=(UNKNOWN_COVERAGE); rs+=("rotation naming: order not provable"); fi
        (( mixed && needed_dated )) && rs+=("mixed rotation naming")
        FX_STYLE[$id]="$style"
        # C5 copytruncate boundaries
        if [[ -n "${FX_BOUND[$id]:-}" ]]; then
            while IFS= read -r x; do
                [[ -n "$x" ]] || continue
                cls+=(UNKNOWN_COVERAGE); rs+=("copytruncate boundary at $(_fx_iso "$x")")
                iv+=("${x}|${x}|UNKNOWN_COVERAGE|copytruncate boundary")
            done <<< "${FX_BOUND[$id]}"
        fi
    fi
    # C7 clock
    if [[ -n "${FX_JUMPS[$id]:-}" ]]; then
        while IFS='|' read -r a b; do [[ -n "$a" ]] && { cls+=(PROVEN_GAP); rs+=("clock jump at $(_fx_iso "$a")"); _fx_addl FX_PGAPS "$id" "clock jump at $(_fx_iso "$a")"; }; done <<< "${FX_JUMPS[$id]}"
    fi
    if [[ "${FX_TZCHANGE:-0}" == 1 && "$id" != journal && "$id" != botscan ]]; then
        cls+=(PROVEN_GAP); rs+=("clock: local time offset changed in the window (DST/timezone)")
    fi
    # C4 writer events
    local ev
    for ev in "${FX_CHANGES[@]}"; do
        cls+=(POTENTIAL_INTERRUPTION); rs+=("package change at $(_fx_iso "$ev"): coverage may be interrupted")
        _fx_addl FX_INTERR "$id" "package change|$ev"
    done
    if [[ -n "$FX_BOOT" ]] && (( FX_BOOT > FX_SINCE && FX_BOOT <= FX_UNTIL )); then
        cls+=(POTENTIAL_INTERRUPTION); rs+=("reboot at $(_fx_iso "$FX_BOOT"): coverage may be interrupted")
        _fx_addl FX_INTERR "$id" "reboot|$FX_BOOT"
    fi
    # C3 continuity per source (HLD §2.7.1)
    local uncov=""
    case "$id" in
        banlog|journal|portscan)
            sig="K3"
            case "$FX_K3_STATE" in
                yes) proof="$FX_K3_REASON" ;;
                partial)
                    if [[ "$FX_K3_REASON" == writer\ restart* ]]; then
                        cls+=(POTENTIAL_INTERRUPTION); rs+=("$FX_K3_REASON")
                        _fx_addl FX_INTERR "$id" "restart|$FX_NFTBAND_START"
                        iv+=("${FX_SINCE}|${FX_NFTBAND_START}|POTENTIAL_INTERRUPTION|$FX_K3_REASON")
                    fi
                    proof="K3 from $(_fx_iso "$FX_NFTBAND_START")" ;;
                *)  cls+=(UNKNOWN_COVERAGE); rs+=("no continuity proof $(_fx_iso "$FX_SINCE") -> $(_fx_iso "$FX_UNTIL") (${FX_K3_REASON})")
                    iv+=("${FX_SINCE}|${FX_UNTIL}|UNKNOWN_COVERAGE|${FX_K3_REASON}"); sig="" ;;
            esac
            if [[ "$id" == journal && -n "${FX_CHUNKS[journal]:-}" ]]; then
                tau=$FX_TAU_HEARTBEAT; sig+="${sig:+,}K2"
                uncov=$(_fx_points_uncovered journal "$tau")
            fi
            if [[ "$id" == portscan ]]; then
                tau=$FX_TAU_MAINT; sig="K1${sig:+,$sig}"
                uncov=$(_fx_points_uncovered portscan "$tau")
            fi
            if [[ "$id" == journal && -n "$FX_SUPPRESSED" ]]; then
                while IFS=$'\t' read -r a b; do
                    [[ -n "$a" && "$b" == *nftband* ]] || continue
                    cls+=(PROVEN_GAP); rs+=("journald suppressed ${b%% *} messages at $(_fx_iso "$a")")
                    _fx_addl FX_PGAPS "$id" "journald suppressed at $(_fx_iso "$a")"
                done <<< "$FX_SUPPRESSED"
            fi ;;
        botscan)
            tau=$FX_TAU_BOTSCAN
            if [[ "$FX_JOURNAL_OK" != yes ]]; then
                cls+=(UNKNOWN_COVERAGE); rs+=("no continuity proof: the nftban-botscan journal is not readable by this identity (${FX_JOURNAL_WHY})")
                iv+=("${FX_SINCE}|${FX_UNTIL}|UNKNOWN_COVERAGE|continuity signal unreadable")
            else
                sig="K2"; uncov=$(_fx_points_uncovered k2botscan "$tau")
            fi ;;
        ddos)
            tau=$FX_TAU_MAINT; sig="K2"; uncov=$(_fx_points_uncovered maint "$tau") ;;
        loginmon)
            cls+=(UNKNOWN_COVERAGE); rs+=("no continuity signal for login-monitor.log (HLD §2.7.1)")
            iv+=("${FX_SINCE}|${FX_UNTIL}|UNKNOWN_COVERAGE|no continuity signal for login-monitor.log") ;;
    esac
    if [[ -n "$uncov" ]]; then
        while IFS='|' read -r a b; do
            [[ -n "$a" ]] || continue
            cls+=(UNKNOWN_COVERAGE); rs+=("no continuity proof $(_fx_iso "$a") -> $(_fx_iso "$b") ($(_fx_dur $((b - a))) > tau $(_fx_dur "$tau"))")
            iv+=("${a}|${b}|UNKNOWN_COVERAGE|no continuity proof ($(_fx_dur $((b - a))))")
        done <<< "$uncov"
    fi
    FX_SIGNALS[$id]="$sig"; FX_TAU[$id]="$tau"
    # status
    local u="" c
    for c in "${cls[@]}"; do [[ " $u " == *" $c "* ]] || u+="${u:+ }$c"; done
    local status="FULL"
    [[ -n "$u" ]] && status="PARTIAL"
    if [[ -z "${FX_MEMREAD[$id]:-}" && "$id" != journal ]] || [[ "$id" == journal && "${R_READ[journal]:-0}" == 0 && -z "${FX_ANCHOR[journal]:-}" ]]; then
        [[ -n "$u" ]] && status="NONE"
    fi
    if [[ "$status" == FULL ]]; then
        u="INACTIVITY"
        local pre="no records; "; (( ${FX_COUNT[$id]:-0} > 0 )) && pre=""
        iv=("${FX_SINCE}|${FX_UNTIL}|INACTIVITY|${pre}writer continuity proved by ${sig:-?}${proof:+ ($proof)}")
    elif [[ -n "$sig" ]] && (( $(printf "%s\n" "$uncov" | awk -F"|" "NF == 2 { s += \$2 - \$1 } END { print s + 0 }") < FX_W )); then
        # some stretch is covered by a positive continuity proof
        u="INACTIVITY $u"
    fi
    FX_COV[$id]="$status"; FX_CLASSES[$id]="$u"
    FX_REASONS[$id]="$(printf '%s\n' "${rs[@]}" | awk 'NF && !seen[$0]++')"
    FX_INTERVALS[$id]="$(printf '%s\n' "${iv[@]}" | awk 'NF')"
    FX_COVFROM[$id]="$FX_SINCE"; FX_COVTO[$id]="$FX_UNTIL"
    if [[ -z "${FX_ANCHOR[$id]:-}" ]]; then FX_COVFROM[$id]="${FX_FIRST[$id]:-}"; fi
    # presence (R1 > R3 > R4 > R2)
    if (( ${FX_COUNT[$id]:-0} > 0 )); then FX_PRES[$id]="PRESENT"
    elif [[ -n "${FX_SUPP_POINT[$id]:-}" && "$exempt_signal" == 1 ]]; then
        FX_PRES[$id]="SUPPRESSION_POSSIBLE"; FX_PRES_REASON[$id]="${FX_SUPP_POINT[$id]}"
    elif [[ "$status" != FULL ]]; then
        local top="UNKNOWN_COVERAGE"
        [[ " $u " == *" POTENTIAL_INTERRUPTION "* ]] && top="POTENTIAL_INTERRUPTION"
        [[ " $u " == *" UNKNOWN_COVERAGE "* ]] && top="UNKNOWN_COVERAGE"
        [[ " $u " == *" PROVEN_GAP "* ]] && top="PROVEN_GAP"
        FX_PRES[$id]="INDETERMINATE"; FX_PRES_REASON[$id]="${top}: $(printf '%s' "${FX_REASONS[$id]}" | head -1)"
    else
        FX_PRES[$id]="ABSENT"
    fi
}

# -----------------------------------------------------------------------------
# Main collector for `forensic ip`
# -----------------------------------------------------------------------------
# nftban_forensic_ip <ip> <since> <until> <long> : fills the run state; rc 0
nftban_forensic_ip_collect() {
    local ip="$1"
    _fx_reset
    FX_IP="$ip"
    FX_B=$FX_B_STD; FX_WALL=$FX_T_STD; FX_JOURNAL_SLICE_CAP=$FX_JOURNAL_SLICE_MAX
    if [[ "$FX_LONG" == true ]]; then FX_B=$FX_B_LONG; FX_WALL=$FX_T_LONG; FX_JOURNAL_SLICE_CAP=40; fi
    # Lower-only test seams: they can reduce the caps, never raise them.
    if [[ "${NFTBAN_FORENSIC_MAX_READ_BYTES:-}" =~ ^[0-9]+$ ]] && (( NFTBAN_FORENSIC_MAX_READ_BYTES < FX_B )); then FX_B=$NFTBAN_FORENSIC_MAX_READ_BYTES; fi
    if [[ "${NFTBAN_FORENSIC_MAX_WALL_S:-}" =~ ^[0-9]+$ ]] && (( NFTBAN_FORENSIC_MAX_WALL_S < FX_WALL )); then FX_WALL=$NFTBAN_FORENSIC_MAX_WALL_S; fi
    FX_START=$(_fx_now); FX_DEADLINE=$((FX_START + FX_WALL))
    # local time offset for the local-time logs; a change in the window is a clock anomaly
    local o1 o2
    o1=$(date -d "@$FX_SINCE" +%z 2>/dev/null) || o1="+0000"; o2=$(date -d "@$FX_UNTIL" +%z 2>/dev/null) || o2="$o1"
    FX_TZOFF=$(( (${o2:0:1}1) * (10#${o2:1:2} * 3600 + 10#${o2:3:2} * 60) ))
    FX_TZCHANGE=0; [[ "$o1" != "$o2" ]] && FX_TZCHANGE=1
    FX_UID=$(id -u 2>/dev/null || echo "?"); FX_USER=$(id -un 2>/dev/null || echo "?")

    # Point-in-time collectors (S1-S3, S5, S11-S14)
    _fx_collect_kernel "$ip"
    _fx_collect_configured "$ip"
    _fx_collect_daemon_list "$ip"
    _fx_collect_permanent "$ip"
    _fx_collect_botguard "$ip"
    _fx_collect_feeds "$ip"
    FX_PREDICT=$(_forensic_predict "$ip")
    _fx_collect_changes
    _fx_collect_liveness
    _fx_journal_access

    # Historical readers (S4, S6-S10) + continuity
    local L="${NFTBAN_LOG_DIR:-/var/log/nftban}"
    _fx_plan_file banlog "$L/bans.log" banlog rename
    _fx_plan_file botscan "$L/botscan.log" botscan copytruncate
    _fx_plan_file portscan "$L/portscan-classic.log" bracket copytruncate 'Starting stealth aggregation|aggregate input:|aggregate coverage:' $((FX_SINCE - FX_TAU_MAINT))
    _fx_plan_file ddos "$L/ddos-classic.log" bracket copytruncate
    _fx_plan_file loginmon "$L/login-monitor.log" bracket copytruncate
    _fx_plan_file maint "$L/maintenance.log" bracket copytruncate '[[]9/10[]] DDoS penalty ladder scan' $((FX_SINCE - FX_TAU_MAINT))
    R_DEMAND[journal]=-1
    R_DEMAND[continuity]=$(( ${R_DEMAND[maint]:-0} + 1048576 ))
    _fx_run_readers

    # Exemption (three concepts) — the signal for rule R3
    FX_HIST_EXEMPT=""
    local x
    if [[ -n "${R_REFUSALS[journal]:-}" ]]; then
        FX_HIST_EXEMPT="$(printf '%s\n' "${R_REFUSALS[journal]}" | sort -n | uniq)"
    fi
    FX_EXEMPT_SIGNAL=0
    [[ "$FX_CONF_STATE" == PRESENT ]] && FX_EXEMPT_SIGNAL=1
    [[ -n "${FX_KERNEL_WL:-}" ]] && FX_EXEMPT_SIGNAL=1
    [[ "$FX_DAEMON_LIST" == member ]] && FX_EXEMPT_SIGNAL=1
    [[ -n "$FX_HIST_EXEMPT" ]] && FX_EXEMPT_SIGNAL=1
    (( ${#FX_CHANGES[@]} > 0 )) && FX_EXEMPT_SIGNAL=1

    for x in banlog journal botscan portscan ddos loginmon; do _fx_classify "$x" "$FX_EXEMPT_SIGNAL"; done
    FX_PRES[raw_http]="NOT_COLLECTED"; FX_PRES_REASON[raw_http]="phase F2"
    FX_PRES[app]="NOT_COLLECTED"; FX_PRES_REASON[app]="out of scope"

    _fx_summarise
}

_fx_summarise() {
    local x
    # execution status + reasons
    FX_EXEC="SUCCESS"; FX_EXEC_REASONS=(); FX_CAPS=()
    local unavailable=0 readfail=0 limit=0
    for x in kernel permanent botguard feeds banlog journal botscan portscan ddos loginmon; do
        [[ "${FX_PRES[$x]:-}" == UNAVAILABLE ]] && unavailable=1
        [[ -n "${FX_RF[$x]:-}" && "${FX_PRES[$x]}" != UNAVAILABLE ]] && readfail=1
    done
    for x in "${FX_ORDER[@]}"; do
        if [[ -n "${R_STOP[$x]:-}" ]]; then
            limit=1
            FX_CAPS+=("${x}|${R_STOP[$x]}|${R_ALLOC[$x]:-0}|${R_READ[$x]:-0}|$(printf '%s' "${FX_MEMNOT[$x]:-}" | awk 'NF' | wc -l)")
        fi
    done
    (( limit )) && FX_EXEC_REASONS+=("Resource limit reached")
    (( unavailable )) && FX_EXEC_REASONS+=("Collector unavailable")
    (( readfail )) && FX_EXEC_REASONS+=("Read failure")
    (( ${#FX_EXEC_REASONS[@]} > 0 )) && FX_EXEC="PARTIAL"
    # evidence coverage over executed historical sources
    local full=1 none=1
    for x in banlog journal botscan portscan ddos loginmon; do
        [[ "${FX_COV[$x]:-NONE}" == FULL ]] || full=0
        [[ "${FX_COV[$x]:-NONE}" == NONE ]] || none=0
    done
    FX_EVCOV="PARTIAL"; (( full )) && FX_EVCOV="FULL"; (( none )) && FX_EVCOV="NONE"
    # detection summary (HLD §2.8)
    local any_p=0 any_s=0 any_i=0
    for x in banlog journal botscan portscan ddos loginmon; do
        case "${FX_PRES[$x]}" in PRESENT) any_p=1 ;; SUPPRESSION_POSSIBLE) any_s=1 ;; INDETERMINATE|UNAVAILABLE) any_i=1 ;; esac
    done
    FX_RECDET="ABSENT"
    if (( any_p )); then FX_RECDET="PRESENT"; elif (( any_s )); then FX_RECDET="SUPPRESSION_POSSIBLE"; elif (( any_i )); then FX_RECDET="INDETERMINATE"; fi
    if [[ -n "$FX_HIST_EXEMPT" ]]; then FX_HISTEX="PRESENT"; else FX_HISTEX="INDETERMINATE"; fi
    # investigation completeness (always INCOMPLETE in F1)
    FX_INCOMPLETE=("raw_http NOT_COLLECTED (F2)")
    local ns=0
    for x in banlog journal botscan portscan ddos loginmon; do [[ "${FX_PRES[$x]}" == SUPPRESSION_POSSIBLE ]] && ns=$((ns + 1)); done
    (( ns )) && FX_INCOMPLETE+=("$ns sources SUPPRESSION_POSSIBLE")
    for x in kernel permanent botguard feeds banlog journal botscan portscan ddos loginmon; do
        case "${FX_PRES[$x]}" in
            INDETERMINATE) FX_INCOMPLETE+=("${FX_SRC_ID[$x]} INDETERMINATE (coverage ${FX_COV[$x]:-NONE})") ;;
            UNAVAILABLE) FX_INCOMPLETE+=("${FX_SRC_ID[$x]} UNAVAILABLE (${FX_PRES_REASON[$x]:-})") ;;
        esac
    done
    return 0
}

# -----------------------------------------------------------------------------
# Rendering
# -----------------------------------------------------------------------------
readonly FX_HIST_IDS="banlog journal botscan portscan ddos loginmon"
readonly FX_ROW_IDS="kernel banlog permanent journal botscan portscan ddos loginmon botguard feeds raw_http app"
declare -gA FX_READER_FILE=( [banlog]="bans.log" [journal]="journal" [botscan]="botscan.log" [portscan]="portscan-classic.log"
    [ddos]="ddos-classic.log" [loginmon]="login-monitor.log" [continuity]="continuity" )

# JSON string (quotes included). Control characters other than \t \n \r are dropped.
_fx_js() {
    local s="${1-}"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\t'/\\t}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"
    s="${s//[$'\x01'-$'\x08'$'\x0b'$'\x0c'$'\x0e'-$'\x1f'$'\x7f']/}"
    printf '"%s"' "$s"
}
_fx_jn() { [[ "${1-}" =~ ^-?[0-9]+$ ]] && printf '%s' "$1" || printf 'null'; }   # number or null
_fx_jt() { [[ -n "${1-}" ]] && _fx_js "$(_fx_iso "$1")" || printf 'null'; }       # epoch -> ISO or null
# _fx_jarr <lines>: JSON array of strings from newline-separated text.
_fx_jarr() {
    local l first=1
    printf '['
    while IFS= read -r l; do
        [[ -n "$l" ]] || continue
        (( first )) || printf ','
        _fx_js "$l"; first=0
    done <<< "${1-}"
    printf ']'
}

# Execution reason text (human Reason line and JSON execution_reason_detail).
_fx_reason_text() {
    local out="" parts="" c r stop alloc used _notread lim="" have_dl=0 have_b=0
    for c in "${FX_CAPS[@]}"; do
        IFS='|' read -r r stop alloc used _notread <<< "$c"
        case "$stop" in
            share) have_b=1; parts+="${parts:+; }${FX_READER_FILE[$r]:-$r} stopped at its share $(_fx_mib "$alloc") MiB, $(( ${R_NMEM[$r]:-0} - ${R_NEXT[$r]:-0} )) of ${R_NMEM[$r]:-0} members not read" ;;
            total) have_b=1; parts+="${parts:+; }${FX_READER_FILE[$r]:-$r} stopped: read budget exhausted" ;;
            deadline) have_dl=1; parts+="${parts:+; }${FX_READER_FILE[$r]:-$r} stopped at deadline" ;;
            not_started) have_dl=1; parts+="${parts:+; }${FX_READER_FILE[$r]:-$r} not started" ;;
        esac
    done
    (( have_b )) && lim="read budget $(( FX_B / 1048576 )) MiB total"
    (( have_dl )) && lim+="${lim:+; }wall time ${FX_WALL} s"
    local x
    for x in "${FX_EXEC_REASONS[@]}"; do
        case "$x" in
            "Resource limit reached") out+="${out:+; }Resource limit reached (${lim}${parts:+; $parts})" ;;
            "Collector unavailable")
                local u="" id
                for id in kernel permanent botguard feeds banlog journal botscan portscan ddos loginmon; do
                    [[ "${FX_PRES[$id]:-}" == UNAVAILABLE ]] && u+="${u:+, }${FX_LABEL[$id]}: ${FX_PRES_REASON[$id]:-}"
                done
                out+="${out:+; }Collector unavailable (${u})" ;;
            "Read failure")
                local u="" id m
                for id in banlog journal botscan portscan ddos loginmon; do
                    [[ -n "${FX_RF[$id]:-}" && "${FX_PRES[$id]}" != UNAVAILABLE ]] || continue
                    while IFS='|' read -r m _; do [[ -n "$m" ]] && u+="${u:+, }$m"; done <<< "${FX_RF[$id]}"
                done
                out+="${out:+; }Read failure (${u})" ;;
        esac
    done
    printf '%s' "$out"
}

# Coverage cell of a Sources row.
_fx_cov_cell() {
    local id="$1"
    local cov="${FX_COV[$id]:-}" top="" first
    case "${FX_PRES[$id]:-}" in
        NOT_COLLECTED) printf '(%s)' "${FX_PRES_REASON[$id]}"; return 0 ;;
    esac
    if [[ "$cov" == POINT_IN_TIME ]]; then printf 'now'; return 0; fi
    if [[ "${FX_PRES[$id]}" == UNAVAILABLE ]]; then printf 'NONE'; return 0; fi
    local reader="$id"
    if [[ -n "${R_STOP[$reader]:-}" ]]; then printf '%s (resource limit: %s)' "$cov" "${R_STOP[$reader]}"; return 0; fi
    if [[ "$cov" == FULL ]]; then
        if (( ${FX_COUNT[$id]:-0} == 0 )); then printf 'FULL (no records; writer continuity proved by %s)' "${FX_SIGNALS[$id]:-?}"
        else printf 'FULL'; fi
        return 0
    fi
    [[ " ${FX_CLASSES[$id]} " == *" POTENTIAL_INTERRUPTION "* ]] && top="POTENTIAL_INTERRUPTION"
    [[ " ${FX_CLASSES[$id]} " == *" UNKNOWN_COVERAGE "* ]] && top="UNKNOWN_COVERAGE"
    [[ " ${FX_CLASSES[$id]} " == *" PROVEN_GAP "* ]] && top="PROVEN_GAP"
    first=$(printf '%s\n' "${FX_REASONS[$id]:-}" | awk -v t="$top" '
        NF && t == "PROVEN_GAP" && /^(read failure|Resource limit|rotation: member|clock|journald)/ { print; exit }
        NF && t == "UNKNOWN_COVERAGE" && /^(retention|no continuity|copytruncate|rotation naming|no log file)/ { print; exit }
        NF && t == "POTENTIAL_INTERRUPTION" && /(restart|package change|reboot)/ { print; exit }')
    [[ -n "$first" ]] || first=$(printf '%s\n' "${FX_REASONS[$id]:-}" | awk 'NF { print; exit }')
    printf '%s (%s: %s)' "$cov" "$top" "$first"
}

_fx_presence_cell() {
    local id="$1"
    local p="${FX_PRES[$id]:-}"
    case "$p" in
        UNAVAILABLE) printf 'UNAVAILABLE(%s)' "${FX_PRES_REASON[$id]:-}" ;;
        *) printf '%s' "$p" ;;
    esac
}

_fx_current_text() {
    case "$FX_KERNEL_STATE" in
        ENFORCED)
            local s c names=""
            while IFS='|' read -r s c; do [[ "$c" == ban ]] && names+="${names:+, }$s"; done <<< "$FX_KERNEL_SETS"
            printf 'ENFORCED   %s%s' "$names" "${FX_KERNEL_EXPIRY:+ (${FX_KERNEL_EXPIRY%; })}" ;;
        NOT_ENFORCED)
            printf 'NOT_ENFORCED   no ban set membership'
            [[ -n "${FX_KERNEL_WL:-}" ]] && printf '; %s member' "${FX_KERNEL_WL% }" ;;
        *) printf '%s' "$FX_KERNEL_STATE" ;;
    esac
    return 0
}

_fx_effective_text() {
    local fam="ipv4"; [[ "$FX_IP" == *:* ]] && fam="ipv6"
    local k
    case "$FX_KERNEL_STATE" in
        UNAVAILABLE*) k="${FX_KERNEL_STATE}" ;;
        *) if [[ -n "${FX_KERNEL_WL:-}" ]]; then k="member (${FX_KERNEL_WL% })"; else k="not member"; fi ;;
    esac
    local d="$FX_DAEMON_LIST"; [[ "$d" == member ]] && d="member (class not exposed)"
    printf 'kernel whitelist_%s: %s · daemon never-ban list: %s' "$fam" "$k" "$d"
}

_fx_any_exemption_match() {
    [[ "$FX_CONF_STATE" == PRESENT || -n "${FX_KERNEL_WL:-}" || "$FX_DAEMON_LIST" == member || -n "$FX_HIST_EXEMPT" ]]
}

nftban_forensic_render_text() {
    local fam="IPv4"; [[ "$FX_IP" == *:* ]] && fam="IPv6"
    local who="$FX_USER"; [[ "$FX_UID" == 0 ]] && who="root"
    local out t
    out=$(
    printf 'Forensic report: %s (%s)\n' "$FX_IP" "$fam"
    printf '  observed %s · window %s → %s (%s) · as %s\n' "$(_fx_iso "$FX_NOW")" "$(_fx_iso "$FX_SINCE")" "$(_fx_iso "$FX_UNTIL")" "$(_fx_dur "$FX_W")" "$who"
    [[ "$FX_LONG" == true ]] && printf '  long window: read budget %s MiB, wall time %s s\n' "$((FX_B / 1048576))" "$FX_WALL"
    case "$FX_CHANGES_STATE" in
        PRESENT) for t in "${FX_CHANGES[@]}"; do printf '  package change in window at %s: exemption and policy inputs may have changed at %s\n' "$(_fx_iso "$t")" "$(_fx_iso "$t")"; done
            [[ -z "$FX_CHANGES_GAP" ]] || printf '  package changes: the list can be incomplete (%s)\n' "$FX_CHANGES_GAP" ;;
        ABSENT) printf '  package changes in window: none recorded (update-runs)\n' ;;
        *) printf '  package changes in window: %s (update-runs)\n' "$FX_CHANGES_STATE" ;;
    esac
    printf '\n'
    printf 'Execution status..... %s\n' "$FX_EXEC"
    [[ "$FX_EXEC" == PARTIAL ]] && printf 'Reason............... %s\n' "$(_fx_reason_text)"
    printf 'Evidence coverage.... %s\n' "$FX_EVCOV"
    printf 'Investigation........ INCOMPLETE\n'
    printf 'Threat assessment.... NOT AVAILABLE\n'
    printf '\nDetection summary\n'
    printf '  Recorded detections: %s\n' "$FX_RECDET"
    printf '  Historical exemption: %s\n' "$FX_HISTEX"
    printf '  Actual activity: NOT ESTABLISHED\n'
    printf '\nEnforcement\n'
    printf '  Current (kernel now)........... %s\n' "$(_fx_current_text)"
    local h="${FX_PRES[banlog]} in bans.log (${FX_COV[banlog]:-NONE}) · journal ${FX_PRES[journal]} (${FX_COV[journal]:-NONE}) · permanent record ${FX_PRES[permanent]}"
    printf '  Historical (records)........... %s\n' "$h"
    printf '  Predicted (emulate, not evidence) %s\n' "$FX_PREDICT"
    printf '\nExemption\n'
    case "$FX_CONF_STATE" in
        PRESENT) local first=1 m e
                 while IFS='|' read -r m e; do
                     [[ -n "$m" ]] || continue
                     if (( first )); then printf '  Configured now................. %s  %s\n' "$m" "$e"; first=0
                     else printf '                                 %s  %s\n' "$m" "$e"; fi
                 done <<< "$FX_CONF_MATCHES" ;;
        *) printf '  Configured now................. %s\n' "$FX_CONF_STATE" ;;
    esac
    printf '  Effective now.................. %s\n' "$(_fx_effective_text)"
    if [[ -n "$FX_HIST_EXEMPT" ]]; then
        local pts=""; while IFS= read -r t; do [[ -n "$t" ]] && pts+="${pts:+, }$(_fx_iso "$t")"; done <<< "$FX_HIST_EXEMPT"
        printf '  Historical..................... PRESENT  daemon refusal (never-ban exempt) at %s\n' "$pts"
    elif [[ "${FX_PRES[journal]}" == UNAVAILABLE ]]; then
        printf '  Historical..................... INDETERMINATE  journal not readable (%s)\n' "${FX_PRES_REASON[journal]}"
    else
        printf '  Historical..................... INDETERMINATE  no historical exemption records exist for this window\n'
    fi
    _fx_any_exemption_match && printf '  Exemption suppresses enforcement, not investigation.\n'
    printf '\n%-32s%-22s%s\n' "Sources" "presence" "coverage"
    local id cell
    local -a _row_ids=(); IFS=' ' read -ra _row_ids <<<"$FX_ROW_IDS"   # IFS-independent split (CLI IFS has no space)
    for id in "${_row_ids[@]}"; do
        cell="$(_fx_cov_cell "$id")"
        [[ "${FX_PRES[$id]}" == SUPPRESSION_POSSIBLE ]] && cell+="  (${FX_SUPP_POINT[$id]})"
        if [[ "${FX_PRES[$id]}" == ABSENT && -n "${FX_SUPP_POINT[$id]:-}" && "$FX_HISTEX" == INDETERMINATE ]]; then
            cell+="  historical exemption: INDETERMINATE"
        fi
        local pc; pc="$(_fx_presence_cell "$id")"
        (( ${#pc} >= 22 )) && pc+="  "
        printf '  %-30s%-22s%s\n' "${FX_LABEL[$id]}" "$pc" "$cell"
    done
    # details: records in the window and point-in-time details
    local any=0 line ts rest
    local -a _hist_ids=(); IFS=' ' read -ra _hist_ids <<<"$FX_HIST_IDS"   # IFS-independent split (CLI IFS has no space)
    for id in "${_hist_ids[@]}"; do
        [[ "${FX_PRES[$id]}" == PRESENT ]] || continue
        (( any )) || printf '\nRecords in window (first %s kept per source; the count is exact)\n' "$FX_KEEP"
        any=1
        printf '  %s: %s record(s) in window\n' "${FX_LABEL[$id]}" "${FX_COUNT[$id]}"
        local n=0
        while IFS=$'\t' read -r ts rest; do
            [[ -n "$ts" ]] || continue
            n=$((n + 1)); (( n > 20 )) && { printf '    ... (%s more kept, see --json)\n' "$(( ${FX_KEPT[$id]:-0} - 20 ))"; break; }
            printf '    %s  %s\n' "$(_fx_iso "$ts")" "${rest:0:200}"
        done <<< "$(printf '%s\n' "${FX_EVENTS[$id]:-}" | sort -n -k1,1)"
    done
    local ow=""
    local -a _hist_ids=(); IFS=' ' read -ra _hist_ids <<<"$FX_HIST_IDS"   # IFS-independent split (CLI IFS has no space)
    for id in "${_hist_ids[@]}"; do
        [[ -n "${FX_NB[$id]:-}${FX_OA[$id]:-}" ]] || continue
        ow+="  ${FX_LABEL[$id]}:${FX_NB[$id]:+ newest before the window $(_fx_iso "${FX_NB[$id]}")}${FX_OA[$id]:+ oldest after the window $(_fx_iso "${FX_OA[$id]}")}"$'\n'
    done
    [[ -n "$ow" ]] && printf '\nRecords outside the window (not evidence of coverage)\n%s' "$ow"
    local det=""
    for id in permanent botguard feeds; do
        [[ -n "${FX_DETAIL[$id]:-}" ]] && det+="  ${FX_LABEL[$id]}: ${FX_DETAIL[$id]}"$'\n'
    done
    [[ -n "${FX_KERNEL_UNREAD:-}" ]] && det+="  kernel sets not read (state sets, no verdict): ${FX_KERNEL_UNREAD% }"$'\n'
    [[ -n "$det" ]] && printf '\nDetails (now)\n%s' "$det"
    printf '\nInvestigation incomplete: %s.\n' "$(IFS=';'; printf '%s' "${FX_INCOMPLETE[*]}" | sed 's/;/; /g')"
    )
    printf '%s\n' "$out"
    [[ "$out" == *ABSENT* ]] && printf 'ABSENT means no recorded event in a demonstrably covered window; it does not mean no activity, no threat or no exemption.\n'
    printf 'rc 0 means the command ran; read the report for the evidence.\n'
    return 0
}

# JSON object for one historical source (temporal_coverage with evidence{}).
_fx_json_hist_source() {
    local id="$1" r="$1"
    printf '{"id":%s,"evidence_presence":%s' "$(_fx_js "${FX_SRC_ID[$id]}")" "$(_fx_js "${FX_PRES[$id]}")"
    [[ -n "${FX_PRES_REASON[$id]:-}" ]] && printf ',"reason":%s' "$(_fx_js "${FX_PRES_REASON[$id]}")"
    [[ -n "${FX_SUPP_POINT[$id]:-}" && "${FX_PRES[$id]}" == SUPPRESSION_POSSIBLE ]] && printf ',"suppression_point":%s' "$(_fx_js "${FX_SUPP_POINT[$id]}")"
    printf ',"records_in_window":%s,"kept":%s' "$(if [[ "${FX_PRES[$id]}" == UNAVAILABLE ]]; then printf null; else _fx_jn "${FX_COUNT[$id]:-0}"; fi)" "$(_fx_jn "${FX_KEPT[$id]:-0}")"
    printf ',"outside_window":{"newest_before":%s,"oldest_after":%s}' "$(_fx_jt "${FX_NB[$id]:-}")" "$(_fx_jt "${FX_OA[$id]:-}")"
    local cfrom="${FX_COVFROM[$id]:-}" covered="null"
    if [[ "${FX_COV[$id]:-NONE}" != NONE && -n "$cfrom" ]]; then covered="{\"from\":$(_fx_jt "$cfrom"),\"to\":$(_fx_jt "${FX_COVTO[$id]}")}"; fi
    printf ',"temporal_coverage":{"requested":{"since":%s,"until":%s},"covered":%s,"status":%s' \
        "$(_fx_jt "$FX_SINCE")" "$(_fx_jt "$FX_UNTIL")" "$covered" "$(_fx_js "${FX_COV[$id]:-NONE}")"
    printf ',"classes":'; local cl; cl=$(printf "%s" "${FX_CLASSES[$id]:-}" | tr " " "\n"); _fx_jarr "$cl"
    printf ',"reasons":'; _fx_jarr "${FX_REASONS[$id]:-}"
    printf ',"intervals":['
    local a b c why f=1
    while IFS='|' read -r a b c why; do
        [[ -n "$a" ]] || continue
        (( f )) || printf ','; f=0
        if [[ "$c" == INACTIVITY ]]; then
            printf '{"from":%s,"to":%s,"class":"INACTIVITY","proof":%s}' "$(_fx_jt "$a")" "$(_fx_jt "$b")" "$(_fx_js "$why")"
        else
            printf '{"from":%s,"to":%s,"class":%s,"reason":%s}' "$(_fx_jt "$a")" "$(_fx_jt "$b")" "$(_fx_js "$c")" "$(_fx_js "$why")"
        fi
    done <<< "${FX_INTERVALS[$id]:-}"
    printf ']'
    # evidence{}
    local anchor="null"
    [[ -n "${FX_ANCHOR[$id]:-}" ]] && anchor="{\"ts\":$(_fx_jt "${FX_ANCHOR[$id]}"),\"member\":$(_fx_js "${FX_ANCHOR_MEM[$id]:-}")}"
    local bk="rename_create"; [[ "${R_KIND[$id]:-}" == copytruncate ]] && bk="copytruncate"; [[ "$id" == journal ]] && bk="journal"
    printf ',"evidence":{"anchor":%s' "$anchor"
    printf ',"chain":{"style":%s,"members":' "$(_fx_js "${FX_STYLE[$id]:-$( [[ $id == journal ]] && echo journal || echo none)}")"
    _fx_jarr "${FX_MEMREAD[$id]:-}"
    printf ',"missing":'; _fx_jarr "${FX_MISSING[$id]:-}"
    printf ',"boundary_gaps":['; f=1
    while IFS= read -r a; do [[ -n "$a" ]] || continue; (( f )) || printf ','; f=0; _fx_jt "$a"; done <<< "${FX_BOUND[$id]:-}"
    printf '],"boundary_kind":%s}' "$(_fx_js "$bk")"
    local sigs; sigs=$(printf '%s' "${FX_SIGNALS[$id]:-}" | tr ',' '\n')
    printf ',"continuity":{"signals":'; _fx_jarr "$sigs"
    printf ',"tolerance_s":%s,"uncovered":[' "$(_fx_jn "${FX_TAU[$id]:-}")"; f=1
    while IFS='|' read -r a b c why; do
        [[ -n "$a" && "$c" == UNKNOWN_COVERAGE && "$why" == "no continuity proof"* ]] || continue
        (( f )) || printf ','; f=0; printf '{"from":%s,"to":%s}' "$(_fx_jt "$a")" "$(_fx_jt "$b")"
    done <<< "${FX_INTERVALS[$id]:-}"
    printf '],"mtime_corroboration":"not used as proof"}'
    printf ',"proven_gaps":'; _fx_jarr "${FX_PGAPS[$id]:-}"
    printf ',"interruptions":['; f=1
    while IFS='|' read -r a b; do [[ -n "$a" ]] || continue; (( f )) || printf ','; f=0; printf '{"kind":%s,"at":%s}' "$(_fx_js "$a")" "$(_fx_jt "$b")"; done <<< "${FX_INTERR[$id]:-}"
    printf '],"writer_check":{"method":"systemctl show nftband ActiveEnterTimestamp","last_start":%s}' "$(_fx_jt "${FX_NFTBAND_START:-}")"
    printf ',"read_failures":['; f=1
    while IFS='|' read -r a b; do [[ -n "$a" ]] || continue; (( f )) || printf ','; f=0; printf '{"member":%s,"error":%s}' "$(_fx_js "$a")" "$(_fx_js "$b")"; done <<< "${FX_RF[$id]:-}"
    printf '],"clock_anomalies":['; f=1
    while IFS='|' read -r a b; do [[ -n "$a" ]] || continue; (( f )) || printf ','; f=0; printf '{"at":%s,"to":%s}' "$(_fx_jt "$a")" "$(_fx_jt "$b")"; done <<< "${FX_JUMPS[$id]:-}"
    printf ']'
    local st="${R_STOP[$r]:-}"
    printf ',"budget":{"share_bytes":%s,"pass2_bytes":%s,"bytes_read":%s,"hit":%s,"stop":%s}}}' \
        "$(_fx_jn "${R_ALLOC[$r]:-0}")" "$(_fx_jn "${R_PASS2[$r]:-0}")" "$(_fx_jn "${R_READ[$r]:-0}")" \
        "$( [[ -n "$st" ]] && echo true || echo false)" "$( [[ -n "$st" ]] && _fx_js "$st" || echo null)"
    # events (kept lines)
    printf ',"events":['; f=1
    while IFS=$'\t' read -r a b; do
        [[ -n "$a" ]] || continue; (( f )) || printf ','; f=0
        printf '{"ts":%s,"line":%s}' "$(_fx_jt "$a")" "$(_fx_js "$b")"
    done <<< "$(printf '%s\n' "${FX_EVENTS[$id]:-}" | sort -n -k1,1)"
    printf ']}'
}

_fx_json_pit_source() {
    local id="$1"
    printf '{"id":%s,"evidence_presence":%s' "$(_fx_js "${FX_SRC_ID[$id]}")" "$(_fx_js "${FX_PRES[$id]}")"
    [[ -n "${FX_PRES_REASON[$id]:-}" ]] && printf ',"reason":%s' "$(_fx_js "${FX_PRES_REASON[$id]}")"
    [[ -n "${FX_DETAIL[$id]:-}" ]] && printf ',"detail":%s' "$(_fx_js "${FX_DETAIL[$id]}")"
    if [[ "${FX_PRES[$id]}" == NOT_COLLECTED ]]; then printf '}'; return 0; fi
    printf ',"temporal_coverage":{"status":"POINT_IN_TIME"}'
    case "$id" in kernel|feeds) printf ',"reader":"lib/nftban_ip_evidence.sh"' ;; esac
    printf '}'
}

nftban_forensic_render_json() {
    local fam="ipv4"; [[ "$FX_IP" == *:* ]] && fam="ipv6"
    local role="operator"; [[ "$FX_UID" == 0 ]] && role="root"
    local id f t
    {
    printf '{"schema":"%s"' "$FX_SCHEMA"
    printf ',"subject":{"ip":%s,"family":"%s"}' "$(_fx_js "$FX_IP")" "$fam"
    printf ',"observed_at":%s' "$(_fx_jt "$FX_NOW")"
    printf ',"window":{"since":%s,"until":%s,"width_s":%s,"long_window":%s}' "$(_fx_jt "$FX_SINCE")" "$(_fx_jt "$FX_UNTIL")" "$FX_W" "$( [[ "$FX_LONG" == true ]] && echo true || echo false)"
    printf ',"identity":{"uid":%s,"user":%s,"role":"%s"}' "$(_fx_jn "$FX_UID")" "$(_fx_js "$FX_USER")" "$role"
    printf ',"execution_status":"%s"' "$FX_EXEC"
    if (( ${#FX_EXEC_REASONS[@]} == 0 )); then printf ',"execution_reason":null'
    elif (( ${#FX_EXEC_REASONS[@]} == 1 )); then printf ',"execution_reason":%s' "$(_fx_js "${FX_EXEC_REASONS[0]}")"
    else printf ',"execution_reason":'; _fx_jarr "$(printf '%s\n' "${FX_EXEC_REASONS[@]}")"; fi
    if [[ "$FX_EXEC" == PARTIAL ]]; then printf ',"execution_reason_detail":%s' "$(_fx_js "$(_fx_reason_text)")"; fi
    printf ',"evidence_coverage":"%s"' "$FX_EVCOV"
    printf ',"investigation_completeness":{"state":"INCOMPLETE","reasons":'; _fx_jarr "$(printf '%s\n' "${FX_INCOMPLETE[@]}")"; printf '}'
    printf ',"threat_assessment":"NOT AVAILABLE"'
    printf ',"detection_summary":{"recorded_detections":"%s","historical_exemption":"%s","actual_activity":"NOT ESTABLISHED"}' "$FX_RECDET" "$FX_HISTEX"
    # current enforcement
    local st="${FX_KERNEL_STATE%%(*}" why=""
    [[ "$FX_KERNEL_STATE" == UNAVAILABLE* ]] && why="${FX_PRES_REASON[kernel]:-}"
    printf ',"current_enforcement":{"state":"%s"' "$st"
    [[ -n "$why" ]] && printf ',"reason":%s' "$(_fx_js "$why")"
    printf ',"sets":['; f=1
    local s c
    while IFS='|' read -r s c; do [[ -n "$s" ]] || continue; (( f )) || printf ','; f=0; printf '{"name":%s,"class":"%s"}' "$(_fx_js "$s")" "$c"; done <<< "${FX_KERNEL_SETS:-}"
    printf '],"expiry":%s,"observed_at":%s}' "$( [[ -n "${FX_KERNEL_EXPIRY:-}" ]] && _fx_js "${FX_KERNEL_EXPIRY%; }" || echo null)" "$(_fx_jt "$FX_NOW")"
    # historical enforcement evidence
    printf ',"historical_enforcement_evidence":{"by_source":['
    _fx_json_hist_source banlog; printf ','; _fx_json_pit_source permanent; printf ','; _fx_json_hist_source journal
    printf ']}'
    printf ',"predicted_enforcement":{"source":"emulate","label":"prediction of current policy, not evidence","decision":%s}' "$(_fx_js "$FX_PREDICT")"
    # exemption
    printf ',"exemption":{"configured_now":{"state":%s,"matches":[' "$(_fx_js "${FX_CONF_STATE%%(*}")"
    f=1; local m e
    while IFS='|' read -r m e; do
        [[ -n "$m" ]] || continue; (( f )) || printf ','; f=0
        printf '{"file":%s,"line":%s,"entry":%s}' "$(_fx_js "${m%:*}")" "$(_fx_jn "${m##*:}")" "$(_fx_js "$e")"
    done <<< "${FX_CONF_MATCHES:-}"
    printf ']'
    [[ "$FX_CONF_STATE" == UNAVAILABLE* ]] && printf ',"reason":%s' "$(_fx_js "$FX_CONF_STATE")"
    printf '}'
    local kw
    case "$FX_KERNEL_STATE" in UNAVAILABLE*) kw="$FX_KERNEL_STATE" ;; *) [[ -n "${FX_KERNEL_WL:-}" ]] && kw="member" || kw="not member" ;; esac
    printf ',"effective_now":{"kernel_whitelist":%s,"daemon_never_ban_list":%s,"class":"not exposed in F1"}' "$(_fx_js "$kw")" "$(_fx_js "$FX_DAEMON_LIST")"
    if [[ -n "$FX_HIST_EXEMPT" ]]; then
        printf ',"historical":{"state":"PRESENT","points":['; f=1
        while IFS= read -r t; do [[ -n "$t" ]] || continue; (( f )) || printf ','; f=0; _fx_jt "$t"; done <<< "$FX_HIST_EXEMPT"
        printf ']}'
    else
        local hr="no historical exemption records"
        [[ "${FX_PRES[journal]}" == UNAVAILABLE ]] && hr="journal not readable: ${FX_PRES_REASON[journal]}"
        printf ',"historical":{"state":"INDETERMINATE","reason":%s,"points":[]}' "$(_fx_js "$hr")"
    fi
    printf ',"suppresses":"enforcement, not investigation"}'
    printf ',"host_changes_in_window":{"presence":%s,"source":%s%s,"events":[' "$(_fx_js "${FX_CHANGES_STATE%%(*}")" "$(_fx_js "$(_fx_changes_dirs | paste -sd' ')")" "$(_fx_changes_gap_json)"
    f=1; for t in "${FX_CHANGES[@]}"; do (( f )) || printf ','; f=0; printf '{"kind":"package change","at":%s,"note":"exemption and policy inputs may have changed"}' "$(_fx_jt "$t")"; done
    printf ']}'
    # sources
    printf ',"sources":['; f=1
    local -a _row_ids=(); IFS=' ' read -ra _row_ids <<<"$FX_ROW_IDS"   # IFS-independent split (CLI IFS has no space)
    for id in "${_row_ids[@]}"; do
        (( f )) || printf ','; f=0
        case "$id" in
            banlog|journal|botscan|portscan|ddos|loginmon) _fx_json_hist_source "$id" ;;
            *) _fx_json_pit_source "$id" ;;
        esac
    done
    printf ']'
    # limits
    local n=0; for id in "${FX_ORDER[@]}"; do n=$((n + 1)); done
    printf ',"limits":{"wall_time_s":%s,"read_bytes_total":%s,"read_bytes_used":%s,"readers":%s,"journal_timeout_s":%s,"allocation":[' \
        "$FX_WALL" "$FX_B" "$FX_TOTAL_USED" "$n" "$FX_JOURNAL_SLICE_CAP"
    f=1
    for id in "${FX_ORDER[@]}"; do
        (( f )) || printf ','; f=0
        local dem="${R_DEMAND[$id]:-}"; [[ "$dem" == -1 ]] && dem=""
        local sp="${R_STOP[$id]:-}"
        printf '{"reader":%s,"demand_est":%s,"share":%s,"pass2":%s,"read":%s,"slice_s":%s,"started":%s,"stop":%s}' \
            "$(_fx_js "$id")" "$(_fx_jn "$dem")" "$(_fx_jn "${R_ALLOC[$id]:-0}")" "$(_fx_jn "${R_PASS2[$id]:-0}")" "$(_fx_jn "${R_READ[$id]:-0}")" \
            "$(_fx_jn "${R_SLICE[$id]:-}")" "${R_STARTED[$id]:-false}" "$( [[ -n "$sp" ]] && _fx_js "$sp" || echo null)"
    done
    printf '],"caps_hit":['; f=1
    local r stop alloc used
    for c in "${FX_CAPS[@]}"; do
        IFS='|' read -r r stop alloc used _ <<< "$c"
        (( f )) || printf ','; f=0
        local lim="$alloc"; [[ "$stop" == deadline || "$stop" == not_started ]] && lim="$FX_WALL"
        printf '{"reader":%s,"stop":%s,"limit":%s,"used":%s,"members_not_read":%s}' "$(_fx_js "$r")" "$(_fx_js "$stop")" "$(_fx_jn "$lim")" "$(_fx_jn "$used")" \
            "$(_fx_jn "$(( ${R_NMEM[$r]:-0} - ${R_NEXT[$r]:-0} ))")"
    done
    printf ']}'
    printf '}\n'
    }
    return 0
}

# -----------------------------------------------------------------------------
# forensic status: evidence-source inventory for this identity (no per-IP data)
# -----------------------------------------------------------------------------
_fx_oldest_record() { # <live path> -> ISO of the first line of the oldest readable member, or ""
    local live="$1" m line t oldest="" fmt="$2"
    local -a ms=()
    mapfile -t ms < <(_fx_members "$live" | awk -F'\t' '{ print $3 }')
    local i
    for (( i = ${#ms[@]} - 1; i >= 0; i-- )); do
        m="${ms[$i]}"; [[ -n "$m" && -r "$m" ]] || continue
        _FX_TL=5
        line=$(_forensic_open_stream "$m" all 2>/dev/null | head -n 1) || true
        [[ -n "$line" ]] || continue
        t=$(printf '%s\n' "$line" | LC_ALL=C awk -v fmt="$fmt" -v ip="" -v since=0 -v until=0 -v tz="${FX_TZOFF:-0}" -v keep=0 \
            -v skipfirst=0 -v skipbytes=0 -v contre="" -v tau=0 -v ptlo=0 -v refre="" "$(_fx_awk_prog)" | awk -F'\t' '$1 == "S" && $3 != "-" { print $3 }')
        [[ -n "$t" ]] && { oldest="$t"; break; }
    done
    [[ -n "$oldest" ]] && _fx_iso "$oldest"
    return 0
}

nftban_forensic_status() {
    local json="${1:-false}" L="${NFTBAN_LOG_DIR:-/var/log/nftban}" D="${NFTBAN_DATA_DIR:-/var/lib/nftban}" C="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
    _fx_reset
    FX_NOW=$(_fx_now); FX_SINCE=$FX_NOW; FX_UNTIL=$FX_NOW
    local o; o=$(date +%z 2>/dev/null) || o="+0000"; FX_TZOFF=$(( (${o:0:1}1) * (10#${o:1:2} * 3600 + 10#${o:3:2} * 60) ))
    _fx_journal_access
    local mods
    # shellcheck disable=SC2016  # the script text expands in the child shell
    # The library path travels as NFTBAN_LIB_DIR (not $1), so the source target is a
    # provable root-owned path (fhs-spec NO_SOURCE_NONROOT_PATH, artifact-class gate R-7).
    mods=$(timeout 10 env NFTBAN_CONFIG_DIR="$C" NFTBAN_LIB_DIR="${NFTBAN_LIB_DIR:-/usr/lib/nftban}" bash -c '
        source "${NFTBAN_LIB_DIR}/lib/module_authority.sh" >/dev/null 2>&1 || exit 0
        for m in portscan ddos; do r=$(nftban_module_enable_resolve "$m" 2>/dev/null) || r=""; printf "%s\t%s\n" "$m" "${r%%$'"'"'\t'"'"'*}"; done
        for p in "botscan BOTSCAN_ENABLED" "login LOGIN_ENABLED"; do
            set -- $p; v=""
            for f in "$NFTBAN_CONFIG_DIR/conf.d/$1/main.conf" "$NFTBAN_CONFIG_DIR/conf.d/$1/main.conf.local"; do
                x=$(_nftban_module_read_key "$f" "$2" 2>/dev/null) || x=""; [[ -n "$x" ]] && v="$x"
            done
            printf "%s\t%s\n" "$1" "$v"
        done
        r=$(nftban_botscan_action_mode_resolve 2>/dev/null) || r=""; printf "botscan_mode\t%s\n" "${r%%$'"'"'\t'"'"'*}"
    ' _ 2>/dev/null) || mods=""
    declare -A en=()
    local k v
    while IFS=$'\t' read -r k v; do [[ -n "$k" ]] && en[$k]="${v:-unset}"; done <<< "$mods"
    _fx_rd() {
        local d="${1%/*}" den
        if den=$(_fx_denied_ancestor "$1"); then echo "no (permission denied: $den)"
        elif [[ -d "$d" && ! -x "$d" ]]; then echo "no (permission denied: $d/)"
        elif [[ -e "$1" ]]; then if [[ -r "$1" ]]; then echo yes; else echo "no (permission denied)"; fi
        else echo "no (absent)"; fi
    }
    # update-runs has two places: "yes" when each one that exists can be read
    _fx_rd_changes() {
        local d r all="no (absent)"
        while IFS= read -r d; do
            r="$(_fx_rd "$d")"
            case "$r" in yes*) all="$r" ;; "no (absent)") ;; *) printf '%s' "$r"; return 0 ;; esac
        done < <(_fx_changes_dirs)
        printf '%s' "$all"
    }
    local nftr="no (nft not found)"
    if command -v nft >/dev/null 2>&1; then
        local e; e=$(timeout "$FX_NFT_TIMEOUT" nft list tables 2>&1 >/dev/null) && nftr="yes" || nftr="no (${e:-nft failed})"
    fi
    local jr="yes"; [[ "$FX_JOURNAL_OK" == yes ]] || jr="no (${FX_JOURNAL_WHY})"
    local jold=""
    if [[ "$FX_JOURNAL_OK" == yes ]]; then
        jold=$(set +o pipefail; timeout 5 journalctl -u nftband -o short-unix -q --no-pager 2>/dev/null | head -n 1 | awk '{ sub(/[ .].*/, ""); print }')
        [[ "$jold" =~ ^[0-9]+$ ]] && jold=$(_fx_iso "$jold") || jold=""
    fi
    local sock="${NFTBAN_DAEMON_SOCKET:-/run/nftban/nftband.sock}" bg="no (daemon socket absent)"
    [[ -S "$sock" ]] && bg="via IPC explain_ip (socket present)"
    # rows: id|label|reader|readable|retention|detector
    local -a rows=(
        "kernel.sets|kernel sets|kernel set lookup (nft, read only)|$nftr|now|-"
        "exemption.configured|whitelist.d|$C/whitelist.d|$(_fx_rd "$C/whitelist.d")|now|-"
        "exemption.daemon_list|daemon never-ban list|$D/state/exempt.list|$(_fx_rd "$D/state/exempt.list")|now|-"
        "banlog|bans.log + rotated|$L/bans.log|$(_fx_rd "$L/bans.log")|$(_fx_oldest_record "$L/bans.log" banlog)|-"
        "permanent.record|permanent record|$D/state/permanent_bans.json|$(_fx_rd "$D/state/permanent_bans.json")|now|-"
        "journal.nftband|nftband journal|journalctl -u nftband|$jr|${jold}|-"
        "detector.botscan|BotScan records|$L/botscan.log|$(_fx_rd "$L/botscan.log")|$(_fx_oldest_record "$L/botscan.log" botscan)|enabled=${en[botscan]:-unknown} action_mode=${en[botscan_mode]:-unknown}"
        "detector.portscan|PortScan records|$L/portscan-classic.log|$(_fx_rd "$L/portscan-classic.log")|$(_fx_oldest_record "$L/portscan-classic.log" bracket)|enabled=${en[portscan]:-unknown}"
        "detector.ddos|DDoS ladder records|$L/ddos-classic.log|$(_fx_rd "$L/ddos-classic.log")|$(_fx_oldest_record "$L/ddos-classic.log" bracket)|enabled=${en[ddos]:-unknown}"
        "detector.loginmon|LoginMon records|$L/login-monitor.log|$(_fx_rd "$L/login-monitor.log")|$(_fx_oldest_record "$L/login-monitor.log" bracket)|enabled=${en[login]:-unknown}"
        "continuity.maintenance|maintenance.log (continuity)|$L/maintenance.log|$(_fx_rd "$L/maintenance.log")|$(_fx_oldest_record "$L/maintenance.log" bracket)|-"
        "botguard.cache|BotGuard cache|IPC explain_ip|$bg|now (temporary)|-"
        "feeds.country|feeds / country|${NFTBAN_FEEDS_DIR:-$D/feeds}|$(_fx_rd "${NFTBAN_FEEDS_DIR:-$D/feeds}")|now|-"
        "host.update_runs|update-runs|$D/update-runs $L/update-runs|$(_fx_rd_changes)|-|-"
    )
    local id lab rd rb ret det
    if [[ "$json" == true ]]; then
        printf '{"schema":"nftban.forensic.status/1","observed_at":%s,"identity":{"uid":%s,"user":%s},"sources":[' \
            "$(_fx_jt "$FX_NOW")" "$(_fx_jn "$(id -u)")" "$(_fx_js "$(id -un 2>/dev/null)")"
        local f=1
        for o in "${rows[@]}"; do
            IFS='|' read -r id lab rd rb ret det <<< "$o"
            (( f )) || printf ','; f=0
            printf '{"id":%s,"reader":%s,"readable":%s,"oldest_record":%s,"detector":%s}' "$(_fx_js "$id")" "$(_fx_js "$rd")" "$(_fx_js "$rb")" \
                "$( [[ -n "$ret" ]] && _fx_js "$ret" || echo null)" "$(_fx_js "$det")"
        done
        printf ',{"id":"http.raw_access_logs","evidence_presence":"NOT_COLLECTED","reason":"phase F2"},{"id":"app.layer","evidence_presence":"NOT_COLLECTED","reason":"out of scope"}]}\n'
        return 0
    fi
    printf 'Forensic evidence sources (as %s, uid %s; observed %s)\n\n' "$(id -un 2>/dev/null)" "$(id -u)" "$(_fx_iso "$FX_NOW")"
    printf '  %-30s %-28s %-22s %s\n' "source" "readable by this identity" "oldest record" "detector"
    for o in "${rows[@]}"; do
        IFS='|' read -r id lab rd rb ret det <<< "$o"
        [[ -n "$ret" ]] || ret="not established"
        printf '  %-30s %-28s %-22s %s\n' "$lab" "$rb" "$ret" "$det"
    done
    printf '  %-30s %s\n' "raw HTTP log analysis" "NOT_COLLECTED (phase F2)"
    printf '  %-30s %s\n' "application layer" "NOT_COLLECTED (out of scope)"
    printf '\nA source this identity cannot read is reported UNAVAILABLE by forensic ip, never as an empty result.\n'
    return 0
}
