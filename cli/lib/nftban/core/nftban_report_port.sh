#!/usr/bin/env bash
# =============================================================================
# NFTBan - Port Report Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Port scanning and nftables firewall status analysis
#
# meta:name="nftban_report_port"
# meta:type="core"
# meta:header="Port Report Core"
# meta:version="1.50.1"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="Scans listening services and analyzes nftables firewall status per port"
# meta:input="Port filters, output format options"
# meta:output="Port report: overview, inbound, ranges, outbound, per-IP; JSON, md, csv, HTML"
# meta:depends="bash,ss,nft"
# meta:created_date="2025-11-05"
# meta:updated_date="2026-03-28"
# meta:inventory.files=""
# meta:inventory.binaries="ss,nft"
# meta:inventory.env_vars="NFTBAN_TABLE_IPV4,NFTBAN_TABLE_IPV6"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# =============================================================================
# TABLE DEFAULTS (must be set before any nft commands)
# =============================================================================
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"
: "${NFTBAN_TABLE_IPV4:=ip nftban}"
: "${NFTBAN_TABLE_IPV6:=ip6 nftban}"

# v1.241 Y1-b: published ports (native dnat AND Docker's iptables-nft xt DNAT) come from the ONE
# shared reader nftban_forward_published_dnat (lib/nftban_forward.sh, also used by
# `nftban firewall forward status`). Missing reader = the published-port check is UNKNOWN.
if ! declare -F nftban_forward_published_dnat >/dev/null 2>&1 \
    && [[ -f "${BASH_SOURCE[0]%/*}/../lib/nftban_forward.sh" ]]; then
    # shellcheck source=cli/lib/nftban/lib/nftban_forward.sh
    source "${BASH_SOURCE[0]%/*}/../lib/nftban_forward.sh" || true
fi

# v1.243: what is said about each port, and the terminal screen
if ! declare -F _pv_classify >/dev/null 2>&1; then
    # shellcheck source=cli/lib/nftban/core/nftban_port_view.sh
    source "${BASH_SOURCE[0]%/*}/nftban_port_view.sh" || return 1
fi

# =============================================================================
# GLOBALS
# =============================================================================

declare -g -A NFTBAN_PORT_LISTEN_MAP=()    # key: proto_port_family -> "proc:pid"
declare -g -A NFTBAN_PORT_BIND_ADDR=()     # key: proto_port_family -> local address (the widest one)
# v1.243: one port can have many sockets (named: one per address). Every address is kept here.
declare -g -A NFTBAN_PORT_BINDS=()         # key: port_proto -> all local addresses, separated by a space
declare -g -A NFTBAN_PORT_PROCS=()         # key: port_proto -> all process names, separated by |
declare -g -A NFTBAN_PORT_GRANTS=()        # key: port_proto -> addresses for which alone it is open
declare -g -A NFTBAN_PORT_DNAT_BY=()       # key: port_proto -> table and bridge of its DNAT rules
declare -g -A NFTBAN_PORT_NFT_RULES=()     # key: port_proto_chain_family -> action
declare -g -A NFTBAN_PORT_NFT_GENERIC=()   # key: port_proto_chain -> action
# v1.235 (PORT-REPORT-MISLABELS-DOCKER): published ports and the NFTBan forward verdict,
# read from `nft -j list ruleset` (never from text, never by probing).
declare -g -A NFTBAN_PORT_DNAT=()          # key: port_proto -> "family table" lines of foreign DNAT rules
declare -g -A NFTBAN_PORT_FWD=()           # key: ip|ip6 -> "policy accepts" of the nftban forward chain (accepts = UNMANAGED only)
declare -g -A NFTBAN_PORT_FWD_PUB=()       # key: ip|ip6 -> " tcp 5432 udp 53 " NFTBan publish allows (fwd_publish_* sets)
declare -g NFTBAN_PORT_RULESET_STATE="unread"   # read | unreadable (text ruleset)
declare -g NFTBAN_PORT_DNAT_STATE="unread"      # read | unreadable (JSON ruleset)
# v1.241 S4: read once ss (or a fallback) ran; unreadable = no listener source could run, so a
# caller says UNKNOWN, never "nothing listens".
declare -g NFTBAN_PORT_LISTEN_STATE="unread"    # read | unreadable (ss / netstat / lsof)
declare -g -A NFTBAN_PORT_SEEN=()          # key: port_proto -> 1
declare -g -A NFTBAN_PORT_SERVICE_NAME=()  # key: port_proto -> service name
# v1.229.15: this array had eight writes and zero reads. Its only reader sat inside
# the HTML generator's table loop, which never ran because that loop iterated an
# array that was never declared -- a dead loop concealing a dead array. The HTML
# generator now populates and reads it, which is what "populated in caller" always
# intended: the state survives the call so a caller can inspect it.
declare -g -A NFTBAN_PORT_STATUS=()        # key: port/proto/family/direction -> status (populated in caller, not subshell)

# shellcheck disable=SC2034  # Reserved for report headers
NFTBAN_PORT_TIMESTAMP="$(date --iso-8601=seconds)"
NFTBAN_PORT_DETAILED="${NFTBAN_PORT_DETAILED:-0}"
NFTBAN_PORT_OUTPUT_FORMAT="${NFTBAN_PORT_OUTPUT_FORMAT:-table}"
NFTBAN_PORT_FILTER_PORTS="${NFTBAN_PORT_FILTER_PORTS:-}"
NFTBAN_PORT_ACTIVE_ONLY="${NFTBAN_PORT_ACTIVE_ONLY:-0}"  # Only show ports with active services (hides passive FTP ranges)

# Color symbols (use nftban_output.sh if available)
if type -t nftban_render_banner >/dev/null 2>&1; then
    # nftban_output.sh loaded, use its colors
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_PORT_SYM_OK="✔"
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_PORT_SYM_KO="✖"
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_PORT_SYM_QUEST="−"
else
    # Fallback colors
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_PORT_SYM_OK="✔"
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_PORT_SYM_KO="✖"
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_PORT_SYM_QUEST="−"
    C_RESET="\e[0m"
    # shellcheck disable=SC2034  # also for callers
    C_RED="\e[31m"
    C_GREEN="\e[32m"
    C_YELLOW="\e[33m"
    # shellcheck disable=SC2034  # Reserved for future formatting
    C_BOLD="\e[1m"
fi

# =============================================================================
# HOSTING SERVICE NAME MAPPING
# =============================================================================
# Override IANA /etc/services with actual names used in modern hosting environments
# Format: NFTBAN_HOSTING_SERVICES["port_proto"]="ServiceName"

declare -g -A NFTBAN_HOSTING_SERVICES=(
    # Mail services (correct names)
    ["25_tcp"]="SMTP"
    ["465_tcp"]="SMTPS"           # NOT "urd"
    ["587_tcp"]="Submission"
    ["993_tcp"]="IMAPS"
    ["995_tcp"]="POP3S"
    ["110_tcp"]="POP3"
    ["143_tcp"]="IMAP"
    ["4190_tcp"]="Sieve"          # Dovecot mail filtering

    # cPanel/WHM
    ["2077_tcp"]="WebDAV"         # NOT "tsrmagt"
    ["2078_tcp"]="WebDAV-SSL"     # NOT "tpcsrvr"
    ["2079_tcp"]="CalDAV"         # NOT "idware-router"
    ["2080_tcp"]="CalDAV-SSL"
    ["2082_tcp"]="cPanel"         # NOT "infowave"
    ["2083_tcp"]="cPanel-SSL"     # NOT "radsec"
    ["2086_tcp"]="WHM"            # NOT "gnunet"
    ["2087_tcp"]="WHM-SSL"        # NOT "eli"
    ["2095_tcp"]="Webmail"        # NOT "nbx-ser"
    ["2096_tcp"]="Webmail-SSL"    # NOT "nbx-dir"

    # DirectAdmin
    ["2222_tcp"]="DirectAdmin"

    # Plesk
    ["8443_tcp"]="Plesk"
    ["8447_tcp"]="Plesk-Update"
    ["8880_tcp"]="Plesk-HTTP"

    # Web servers
    ["80_tcp"]="HTTP"
    ["443_tcp"]="HTTPS"
    ["8080_tcp"]="HTTP-Alt"
    ["8443_tcp"]="HTTPS-Alt"

    # DNS
    ["53_tcp"]="DNS"
    ["53_udp"]="DNS"
    ["953_tcp"]="DNS-RNDC"        # NOT generic "rndc"

    # Databases
    ["3306_tcp"]="MySQL"
    ["5432_tcp"]="PostgreSQL"
    ["6379_tcp"]="Redis"
    ["27017_tcp"]="MongoDB"

    # Security/Monitoring
    ["783_tcp"]="SpamAssassin"    # NOT "vopied"
    ["11234_tcp"]="Imunify360"
    ["8428_tcp"]="VictoriaMetrics"
    ["9090_tcp"]="Prometheus"
    ["9100_tcp"]="NodeExporter"

    # FTP
    ["20_tcp"]="FTP-Data"
    ["21_tcp"]="FTP"
    ["990_tcp"]="FTPS"

    # SSH/Remote
    ["22_tcp"]="SSH"
    ["3389_tcp"]="RDP"

    # Monitoring agents
    ["10050_tcp"]="Zabbix-Agent"
    ["10051_tcp"]="Zabbix-Trap"

    # Time sync
    ["123_udp"]="NTP"
    ["323_udp"]="Chrony"          # NOT "brcd"
)

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

nftban_port_trim() {
    local s="${*-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

nftban_port_is_loopback() {
    local a="${1-}"
    [[ -z "$a" ]] && return 1
    [[ "$a" == "127.0.0.1" || "$a" == "::1" || "$a" == "localhost" ]] && return 0
    [[ "$a" =~ ^127\. || "$a" == ::ffff:127.* || "$a" == *%lo ]] && return 0
    return 1
}

nftban_port_bind_scope() {
    # Returns: wildcard | loopback | specific
    local a="${1-}"
    if nftban_port_is_loopback "$a"; then echo "loopback"; return; fi
    [[ "$a" == "0.0.0.0" || "$a" == "::" || "$a" == "*" ]] && { echo "wildcard"; return; }
    echo "specific"
}

# _nftban_port_note_listener <proto> <port> <family> <address> <process>: records one socket.
# v1.243: the last socket used to overwrite the others, so a DNS server on public addresses and
# on 127.0.0.1 was shown as "localhost only". BIND_ADDR keeps the widest address (any address,
# then a specific one, then loopback) with its process; BINDS keeps them all.
_nftban_port_note_listener() {
    local key="$1_$2_$3" pp="$2_$1" addr="$4" proc="$5" old new=2 was=0
    [[ "$addr" == "0.0.0.0" || "$addr" == "::" || "$addr" == "*" ]] && new=3
    nftban_port_is_loopback "$addr" && new=1
    if [[ -n "${NFTBAN_PORT_BIND_ADDR[$key]+x}" ]]; then
        old="${NFTBAN_PORT_BIND_ADDR[$key]}"; was=2
        [[ "$old" == "0.0.0.0" || "$old" == "::" || "$old" == "*" ]] && was=3
        nftban_port_is_loopback "$old" && was=1
    fi
    if (( new > was )) || [[ $new -eq $was && -z "${NFTBAN_PORT_LISTEN_MAP[$key]:-}" ]]; then
        NFTBAN_PORT_LISTEN_MAP["$key"]="$proc"
        NFTBAN_PORT_BIND_ADDR["$key"]="$addr"
    fi
    if [[ " ${NFTBAN_PORT_BINDS[$pp]:-} " != *" $addr "* ]]; then
        NFTBAN_PORT_BINDS["$pp"]="${NFTBAN_PORT_BINDS[$pp]:+${NFTBAN_PORT_BINDS[$pp]} }$addr"
    fi
    old="${proc%:*}"
    if [[ -n "$old" && "$old" != "$proc" && "|${NFTBAN_PORT_PROCS[$pp]:-}|" != *"|$old|"* ]]; then
        NFTBAN_PORT_PROCS["$pp"]="${NFTBAN_PORT_PROCS[$pp]:+${NFTBAN_PORT_PROCS[$pp]}|}$old"
    fi
    NFTBAN_PORT_SEEN["$pp"]=1
}

# nftban_port_bind_class <port> <proto>: where the port listens.
# LOCAL = loopback only, NETWORK = no loopback address, MIXED = both, NONE = no socket,
# UNVERIFIED = the sockets could not be read.
nftban_port_bind_class() {
    local a loc=0 net=0
    local -a all=()
    IFS=' ' read -r -a all <<<"${NFTBAN_PORT_BINDS["$1_$2"]:-}"
    for a in "${all[@]}"; do
        if nftban_port_is_loopback "$a"; then loc=1; else net=1; fi
    done
    if (( loc && net )); then echo MIXED
    elif (( net )); then echo NETWORK
    elif (( loc )); then echo LOCAL
    elif [[ "$NFTBAN_PORT_LISTEN_STATE" == unreadable ]]; then echo UNVERIFIED
    else echo NONE; fi
}

# _nftban_port_forward_verdict <port> <proto>: for a port published by a foreign DNAT
# rule, prints "EXPOSURE|FIREWALL|ICON|DETAIL" with NFTBan's forward verdict (never
# "reachable": other tables are evaluated too). Prints nothing when no DNAT is known for
# the port. NOT a rule evaluator: any accept rule in the nftban forward chain (including
# `ct state established,related accept`) makes the verdict UNKNOWN.
_nftban_port_forward_verdict() {
    local port="$1" proto="$2" entries fam tbl tables="" st pol acc unknown="" accepts=0
    entries="${NFTBAN_PORT_DNAT["${port}_${proto}"]:-}"
    [[ -n "$entries" ]] || return 0
    # IFS=' ' explicitly: this module runs with IFS=$'\n\t' (line 31).
    while IFS=' ' read -r fam tbl; do
        [[ -n "$fam" ]] || continue
        [[ ", ${tables}, " == *", ${fam} ${tbl}, "* ]] || tables="${tables:+$tables, }${fam} ${tbl}"
        local -a fams=("$fam"); [[ "$fam" == inet ]] && fams=(ip ip6)
        local f
        for f in "${fams[@]}"; do
            st="${NFTBAN_PORT_FWD[$f]:-UNREADABLE}"
            pol=""; acc=""
            IFS=' ' read -r pol acc <<<"$st"
            if [[ "$st" == UNREADABLE || ! "$acc" =~ ^[0-9]+$ ]]; then unknown="nftban forward chain (${f}) unreadable"
            elif [[ "$pol" == MISSING ]]; then unknown="no nftban forward chain (${f})"
            elif [[ "$pol" != drop ]]; then unknown="nftban forward chain (${f}) policy ${pol}"
            elif (( acc > accepts )); then accepts="$acc"; fi
        done
    done <<<"$entries"
    if [[ -n "$unknown" ]]; then
        printf '%s|%s|%s|%s\n' UNKNOWN UNKNOWN "?" "published by ${tables} DNAT -> UNKNOWN (${unknown})"
    elif (( accepts > 0 )); then
        printf '%s|%s|%s|%s\n' UNKNOWN UNKNOWN "?" "published by ${tables} DNAT -> NFTBan verdict UNKNOWN: the nftban forward chain has ${accepts} accept rule(s) not managed by this report (not evaluated)"
    elif [[ "${NFTBAN_PORT_FWD_PUB[ip]:-} ${NFTBAN_PORT_FWD_PUB[ip6]:-}" == *" ${proto} ${port} "* ]]; then
        printf '%s|%s|%s|%s\n' EXPOSED ALLOWED "!" "published by ${tables} DNAT -> allowed by an NFTBan forward publish allow (see: nftban firewall forward list)"
    else
        printf '%s|%s|%s|%s\n' BLOCKED BLOCKED x "published by ${tables} DNAT -> blocked by the NFTBan forward policy (drop; no accept rule for this port in the nftban forward chain)"
    fi
}

# nftban_port_compute_exposure <port> <proto>: prints "EXPOSURE|FIREWALL|ICON|DETAIL".
nftban_port_compute_exposure() {
    _nftban_port_exposure "$1" "$2"
    printf '%s|%s|%s|%s\n' "$_PE_EXP" "$_PE_FW" "$_PE_ICON" "$_PE_DET"
}

# v1.243: the same in the variables _PE_EXP, _PE_FW, _PE_ICON and _PE_DET. No program and no
# subshell for each port: with 1000 ports they took 16 s.
_nftban_port_exposure() {
    # Correlate listener + firewall + bind → exposure state
    # Args: $1=port $2=proto
    # Output: "EXPOSURE|FIREWALL|ICON|DETAIL"
    #   EXPOSURE: EXPOSED, BLOCKED, INTERNAL, UNUSED-RULE, MISCONFIG, NOT-RUNNING
    #   FIREWALL: ALLOWED, BLOCKED, NO-RULE
    #   ICON: visual indicator
    #   DETAIL: human explanation
    local port="$1" proto="$2"

    # 0. Published by a foreign DNAT rule: its traffic takes the FORWARD path, where the
    #    input-chain rules below do not apply. Report NFTBan's forward verdict instead.
    local fwd_verdict=""
    if [[ -n "${NFTBAN_PORT_DNAT["${port}_${proto}"]:-}" ]]; then fwd_verdict="$(_nftban_port_forward_verdict "$port" "$proto")"; fi
    if [[ -n "$fwd_verdict" ]]; then IFS='|' read -r _PE_EXP _PE_FW _PE_ICON _PE_DET <<<"$fwd_verdict"; return 0; fi

    # 1. Is it listening?
    local listening="no"
    local bind_scope="none"
    local k4="${proto}_${port}_ipv4" k6="${proto}_${port}_ipv6"
    local b4="${NFTBAN_PORT_BIND_ADDR[$k4]:-}" b6="${NFTBAN_PORT_BIND_ADDR[$k6]:-}"

    # v1.243: a socket without process information is a listener too.
    if [[ -n "${NFTBAN_PORT_LISTEN_MAP[$k4]:-}${NFTBAN_PORT_LISTEN_MAP[$k6]:-}$b4$b6" ]]; then
        listening="yes"
        # Loopback only when no other address is there (the widest address is kept per family)
        bind_scope="network"
        if { [[ -z "$b4" ]] || nftban_port_is_loopback "$b4"; } && { [[ -z "$b6" ]] || nftban_port_is_loopback "$b6"; } && [[ -n "$b4$b6" ]]; then bind_scope="loopback"; fi
    fi

    # 2. Is it allowed in firewall?
    local fw_status="NO-RULE"
    if [[ "${NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_input"]:-}" == "accept" ]] || \
       [[ "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_input_ipv4"]:-}" == "accept" ]] || \
       [[ "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_input_ipv6"]:-}" == "accept" ]]; then
        fw_status="ALLOWED"
    elif [[ -n "${NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_input"]+x}" ]] || \
         [[ -n "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_input_ipv4"]+x}" ]] || \
         [[ -n "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_input_ipv6"]+x}" ]]; then
        fw_status="BLOCKED"
    fi

    # 3. Correlate: exposure = listening AND firewall AND bind
    local exposure="" icon="" detail=""

    if [[ "$listening" == "yes" ]]; then
        if [[ "$bind_scope" == "loopback" ]]; then
            # Bound to localhost — never externally reachable
            exposure="INTERNAL"
            icon="~"
            detail="Bound to localhost only"
        elif [[ "$fw_status" == "ALLOWED" ]]; then
            # Listening + allowed + not loopback = EXPOSED (a local inference: v1.241 U7)
            exposure="EXPOSED"
            icon="!"
            detail="Listening on a non-loopback address, allowed by NFTBan (local view; external reachability not tested)"
        elif [[ "$fw_status" == "BLOCKED" ]]; then
            # Listening but firewall blocks — MISCONFIG or intentional
            exposure="MISCONFIG"
            icon="?"
            detail="Listening but firewall blocks traffic"
        elif [[ "$NFTBAN_PORT_RULESET_STATE" != read || "$NFTBAN_PORT_DNAT_STATE" != read ]]; then
            # "No rule" would be a guess: the ruleset was not read, or the published-port
            # (DNAT) check could not run, so the port may be on the forward path.
            exposure="UNKNOWN"; fw_status="UNKNOWN"
            icon="?"
            if [[ "$NFTBAN_PORT_RULESET_STATE" != read ]]; then detail="UNKNOWN (nft ruleset unreadable)"
            else detail="UNKNOWN (nft -j ruleset unreadable: published-port check not done)"; fi
        else
            # Listening but no firewall rule — default DROP policy blocks
            exposure="BLOCKED"
            icon="x"
            detail="No firewall rule (default drop)"
        fi
    else
        # Not listening
        if [[ "$NFTBAN_PORT_LISTEN_STATE" == unreadable ]]; then
            # v1.243: not read is not "no service".
            exposure="UNKNOWN"
            icon="?"
            detail="UNKNOWN (listening sockets unreadable)"
        elif [[ "$fw_status" == "ALLOWED" ]]; then
            exposure="UNUSED-RULE"
            icon="-"
            detail="Firewall allows but no service running"
        elif [[ "$fw_status" == "BLOCKED" ]]; then
            exposure="NOT-RUNNING"
            icon="."
            detail="Not running, blocked"
        else
            exposure="NOT-RUNNING"
            icon="."
            detail="Not running"
        fi
    fi

    _PE_EXP="$exposure"; _PE_FW="$fw_status"; _PE_ICON="$icon"; _PE_DET="$detail"
}

# =============================================================================
# PORT SCANNING FUNCTIONS
# =============================================================================

nftban_port_gather_listeners() {
    # Gather listening ports using ss (preferred) or lsof (fallback)
    # Populates: NFTBAN_PORT_LISTEN_MAP, NFTBAN_PORT_BIND_ADDR, NFTBAN_PORT_SEEN

    # Prefer ss. v1.241 S4: a socket without process info (another user's process when not
    # root, a kernel socket) is still a listener: it is kept, with an empty process. An ss that
    # cannot run leaves NFTBAN_PORT_LISTEN_STATE=unreadable unless a fallback runs.
    local _ss_out=""
    NFTBAN_PORT_LISTEN_STATE="unreadable"
    if _ss_out=$(ss -tunlp -H 2>/dev/null); then NFTBAN_PORT_LISTEN_STATE="read"; else _ss_out=""; fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue

        local proto local_ap port addr family cmd pid proto_norm

        # The local address:port is the 5th field
        IFS=$' \t' read -r proto _ _ _ local_ap _ <<<"$line"

        # Ensure it's an address:port pair
        [[ "$local_ap" =~ : ]] || continue

        port="${local_ap##*:}"
        addr="${local_ap%:*}"
        # Normalize IPv6 [::] / [::ffff:...] -> ::... (strip brackets, also in [addr]%dev)
        addr="${addr#[}"; addr="${addr/]/}"
        family="ipv4"; [[ "$addr" =~ : ]] && family="ipv6"

        cmd=""; pid=""
        if [[ "$line" =~ \"([^\"]+)\"[,[:space:]]*pid=([0-9]+) ]]; then
            cmd="${BASH_REMATCH[1]}"; pid="${BASH_REMATCH[2]}"
        fi

        proto_norm="tcp"; [[ "$proto" =~ udp ]] && proto_norm="udp"
        _nftban_port_note_listener "$proto_norm" "$port" "$family" "$addr" "${cmd:+$cmd:}${pid}"
    done < <(printf '%s\n' "$_ss_out" 2>/dev/null)

    # Fallback 1: netstat (if ss found nothing)
    if (( ${#NFTBAN_PORT_LISTEN_MAP[@]} == 0 )) && command -v netstat >/dev/null 2>&1; then
        local _ns_out=""
        if _ns_out=$(netstat -tulnp 2>/dev/null); then NFTBAN_PORT_LISTEN_STATE="read"; else _ns_out=""; fi
        while IFS= read -r line; do
            # Parse netstat output: tcp/tcp6/udp/udp6  0  0  0.0.0.0:22  0.0.0.0:*  LISTEN  1234/sshd
            [[ "$line" =~ ^(tcp|tcp6|udp|udp6)[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+([^\ :]+):([0-9]+)[[:space:]]+[^\ ]+[[:space:]]+(LISTEN)?[[:space:]]*([0-9]+)/([^\ ]+) ]] || continue

            local proto_raw="${BASH_REMATCH[1]}"
            local addr="${BASH_REMATCH[2]}"
            local port="${BASH_REMATCH[3]}"
            local pid="${BASH_REMATCH[5]}"
            local cmd="${BASH_REMATCH[6]}"

            # Normalize protocol and family
            local proto_norm="tcp"
            local family="ipv4"

            case "$proto_raw" in
                tcp)  proto_norm="tcp"; family="ipv4" ;;
                tcp6) proto_norm="tcp"; family="ipv6" ;;
                udp)  proto_norm="udp"; family="ipv4" ;;
                udp6) proto_norm="udp"; family="ipv6" ;;
            esac

            # Normalize address (strip brackets from IPv6)
            addr="${addr#[}"; addr="${addr%]}"
            [[ "$addr" == ":::" ]] && addr="::"

            _nftban_port_note_listener "$proto_norm" "$port" "$family" "$addr" "${cmd:+$cmd:}${pid}"
        done <<<"$_ns_out"
    fi

    # Fallback 2: lsof (only if ss and netstat found nothing)
    if (( ${#NFTBAN_PORT_LISTEN_MAP[@]} == 0 )) && command -v lsof >/dev/null 2>&1; then
        while IFS= read -r l; do
            # mysqld 1234 ... TCP 0.0.0.0:3306 (LISTEN)  OR TCP [::]:22 (LISTEN)
            [[ "$l" =~ ^([[:alnum:]._-]+)[[:space:]]+([0-9]+).*TCP[[:space:]]+(\[::\]|[^\ :]+):([0-9]+)[[:space:]]+\(LISTEN\) ]] || continue
            local cmd2 pid2 addr2 port2 family2
            cmd2="${BASH_REMATCH[1]}"; pid2="${BASH_REMATCH[2]}"; addr2="${BASH_REMATCH[3]}"; port2="${BASH_REMATCH[4]}"
            addr2="${addr2#[}"; addr2="${addr2%]}"
            family2="ipv4"; [[ "$addr2" =~ : ]] && family2="ipv6"
            _nftban_port_note_listener tcp "$port2" "$family2" "$addr2" "${cmd2:+$cmd2:}${pid2}"
        done < <(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null || true)
    fi
}

# _nftban_port_set_ports <elements of a port set>: _PS_PORTS = the single ports.
# v1.243: "35000-35999" is a thousand ports. Before, only its two ends were read.
_nftban_port_set_ports() {
    local t i
    local -a l=()
    _PS_PORTS=()
    IFS=',' read -r -a l <<<"$1"
    for t in "${l[@]}"; do
        [[ "$t" =~ ^[[:space:]]*([0-9]{1,5})(-([0-9]{1,5}))? ]] || continue
        for (( i=10#${BASH_REMATCH[1]}; i<=10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}; i++ )); do _PS_PORTS+=("$i"); done
    done
}

nftban_port_gather_nft_rules() {
    # Parse nftables ruleset and populate NFT_RULES/NFT_GENERIC
    # Populates: NFTBAN_PORT_NFT_RULES, NFTBAN_PORT_NFT_GENERIC, NFTBAN_PORT_SEEN

    local RULESET_RAW
    RULESET_RAW="$(nft list ruleset 2>/dev/null || true)"
    if [[ -z "$RULESET_RAW" ]]; then NFTBAN_PORT_RULESET_STATE="unreadable"; return; fi
    NFTBAN_PORT_RULESET_STATE="read"

    # Published ports (foreign DNAT) and the nftban forward chain, from the JSON ruleset.
    # A DNAT whose dport is not a plain number or a set of numbers is not attributed.
    local rs_json="" dl fam tbl pr pt
    NFTBAN_PORT_DNAT_STATE="unreadable"
    # v1.243: the addresses in the ban and feed sets are not needed here and are dropped at once
    # (400 KB on a busy server, read again by each question below).
    if command -v jq >/dev/null 2>&1 && rs_json="$(set -o pipefail; nft -j list ruleset 2>/dev/null | jq -ce '
            if (.nftables | type) == "array" then .nftables |= map(
                if type == "object" and (.set | type) == "object" and ((.set.name | tostring) | test("^(fwd_publish|port_allow)_") | not) and (.set.type != "inet_service")
                then del(.set.elem) else . end) else error("no ruleset") end' 2>/dev/null)"; then
        NFTBAN_PORT_DNAT_STATE="read"
        # v1.241 Y1-b: the shared reader (native dnat + iptables-nft xt DNAT). Its failure, or
        # its absence, makes the published-port check UNKNOWN (never "no DNAT").
        local dnat_lines="" _br _tgt
        if declare -F nftban_forward_published_dnat >/dev/null 2>&1 \
            && dnat_lines="$(nftban_forward_published_dnat < <(printf '%s\n' "$rs_json" 2>/dev/null))"; then
            while IFS=$'\t' read -r fam tbl pr pt _br _tgt; do
                [[ "$pt" =~ ^[0-9]+$ ]] || continue
                NFTBAN_PORT_DNAT["${pt}_${pr}"]+="${fam} ${tbl}"$'\n'
                NFTBAN_PORT_DNAT_BY["${pt}_${pr}"]+=" ${tbl} ${_br}"
                NFTBAN_PORT_SEEN["${pt}_${pr}"]=1
            done <<<"$dnat_lines"
        else
            NFTBAN_PORT_DNAT_STATE="unreadable"
        fi
        # v1.243: ports open for single addresses only (sets of "address . port"). Before, every
        # number of such a set was taken for a port that is open for all.
        while IFS=$'\t' read -r pt pr dl; do
            [[ "$pt" =~ ^[0-9]+$ ]] || continue
            NFTBAN_PORT_GRANTS["${pt}_${pr}"]+="${NFTBAN_PORT_GRANTS["${pt}_${pr}"]:+ }$dl"
        done < <(jq -r '.nftables[] | select(type == "object" and has("set")) | .set
            | select(.table == "nftban" and (.name | tostring | test("^port_allow_(tcp|udp)_ipv[46]$")))
            | (.name | capture("^port_allow_(?<p>tcp|udp)_").p) as $p | (.elem // [])[]
            | (if type == "object" and has("elem") then .elem.val else . end)
            | select(type == "object" and has("concat")) | .concat
            | [(.[1] | tostring), $p, (.[0] | if type == "object" and has("prefix") then "\(.prefix.addr)/\(.prefix.len)" else tostring end)] | @tsv' < <(printf '%s\n' "$rs_json" 2>/dev/null) 2>/dev/null || true)
        for fam in ip ip6; do
            # v1.235 audit K13: accept rules NFTBan manages (comment "nftban:fwd:...": return path,
            # egress, publish) are not "unknown"; only UNMANAGED accepts make the verdict UNKNOWN.
            # The publish allows are read from the fwd_publish_* sets (port . source).
            dl="$(jq -r --arg f "$fam" '
                ([.nftables[] | select(.chain) | .chain | select(.family == $f and .table == "nftban" and .name == "forward") | .policy][0] // "MISSING") as $pol
                | ([.nftables[] | select(.rule) | .rule | select(.family == $f and .table == "nftban" and .chain == "forward")
                    | select(any(.expr[]?; type == "object" and has("accept")))
                    | select(((.comment // "") | startswith("nftban:fwd:")) | not)] | length) as $acc
                | "\($pol) \($acc)"' < <(printf '%s\n' "$rs_json" 2>/dev/null) 2>/dev/null)" || dl=""
            NFTBAN_PORT_FWD["$fam"]="${dl:-UNREADABLE}"
            NFTBAN_PORT_FWD_PUB["$fam"]=" $(jq -r --arg f "$fam" '
                [.nftables[] | select(.set) | .set
                  | select(.family == $f and .table == "nftban" and (.name | test("^fwd_publish_(tcp|udp)_ipv[46]$")))
                  | (.name | capture("^fwd_publish_(?<p>tcp|udp)_").p) as $p
                  | (.elem // [])[]
                  | (if type == "object" and has("concat") then .concat[0]
                     elif type == "object" and has("elem") then (.elem.val.concat[0]? // empty) else empty end)
                  | select(type == "number") | "\($p) \(.)"] | join(" ")' < <(printf '%s\n' "$rs_json" 2>/dev/null) 2>/dev/null) "
        done
    fi

    # v1.243: only the lines that the two loops below look at, not every banned address
    RULESET_RAW="$(grep -E '^[[:space:]]*chain[[:space:]]|dport' < <(printf '%s\n' "$RULESET_RAW" 2>/dev/null) || true)"

    # First, gather set-based rules (tcp dport @tcp_ports_in, etc.)
    local set_rules=()
    local line cur_chain=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+([[:alnum:]_-]+) ]]; then
            cur_chain="${BASH_REMATCH[1]}"; continue
        fi
        # PR-G (v1.145): skip conditional rules (rate-limits / ct count) in the
        # set-rule scan too, so the set-driven SSH brute-force rule
        # `... tcp dport @ssh_ports ct count over N ... drop` is NOT recorded as a
        # base BLOCK on the SSH port (it would surface as fw=BLOCKED / MISCONFIG).
        # It is expected SSH brute-force protection, not a closed service. Mirrors
        # the direct-rule guard below (BUG FIX v1.19.23).
        [[ "$line" =~ ct[[:space:]]+count[[:space:]]+over ]] && continue
        [[ "$line" =~ limit[[:space:]]+rate ]] && continue
        # "ip saddr . tcp dport @set": open for single addresses, not for all (NFTBAN_PORT_GRANTS)
        [[ "$line" =~ saddr[[:space:]]+\.[[:space:]]+(tcp|udp)[[:space:]]+dport ]] && continue
        # Detect set-based rules: tcp dport @tcp_ports_in accept
        # Note: May have 'counter' between set and action
        if [[ "$line" =~ (tcp|udp)[[:space:]]+dport[[:space:]]+@([[:alnum:]_-]+)[[:space:]].*(accept|drop|reject) ]]; then
            local proto="${BASH_REMATCH[1]}" set_name="${BASH_REMATCH[2]}" action="${BASH_REMATCH[3]}"
            set_rules+=("${proto}|${set_name}|${cur_chain}|${action}")
        fi
    done < <(printf '%s\n' "$RULESET_RAW")

    # v1.243: several rules use the same set with the same result (IPv4, IPv6, SYN limits). Only
    # the last of the equal ones is worked out; the outcome is the same.
    local -A last_rule=()
    local ri
    for ri in "${!set_rules[@]}"; do last_rule["${set_rules[$ri]}"]="$ri"; done

    # Parse sets and expand them to individual ports
    for ri in "${!set_rules[@]}"; do
        local rule="${set_rules[$ri]}"
        [[ "${last_rule[$rule]}" == "$ri" ]] || continue
        IFS='|' read -r proto set_name chain action <<< "$rule"
        # Normalize chain name: services_in→input, services_out→output, input_*→input, etc.
        local norm_chain="$chain"
        [[ "$chain" =~ input|_in$ ]] && norm_chain="input"
        [[ "$chain" =~ output|_out$ ]] && norm_chain="output"

        # Get set contents (v0.7.3: check IPv4 table, could also check IPv6)
        # Note: elements may span multiple lines, so we use tr to join lines first
        # BUG B10 FIX (v1.19.20): Use sed instead of grep -P for:
        #   1. Whitespace tolerance: nft outputs "elements = { 22, 80 }" with space after brace
        #   2. Portability: grep -P not available on Alpine, older RHEL, BusyBox
        local set_contents
        set_contents=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV4} "$set_name" 2>/dev/null | \
            tr '\n' ' ' | \
            sed -n 's/.*elements[[:space:]]*=[[:space:]]*{[[:space:]]*\([^}]*\).*/\1/p' || true)
        if [[ -n "$set_contents" ]]; then
            # Parse ports from set (handles: 22, 80, 443, etc.)
            local port
            _nftban_port_set_ports "$set_contents"; for port in "${_PS_PORTS[@]}"; do
                NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_${norm_chain}"]="$action"
                NFTBAN_PORT_SEEN["${port}_${proto}"]=1
            done
        fi
    done

    # v1.19.24: Also parse NFTBan standard sets directly (even without rules referencing them)
    # This ensures configured ports appear in status even if rules aren't active
    local -a standard_sets=(
        "tcp_ports_in|tcp|input"
        "tcp_ports_out|tcp|output"
        "udp_ports_in|udp|input"
        "udp_ports_out|udp|output"
    )

    for set_def in "${standard_sets[@]}"; do
        IFS='|' read -r set_name proto norm_chain <<< "$set_def"

        local set_contents
        set_contents=$(timeout 10s nft list set ${NFTBAN_TABLE_IPV4} "$set_name" 2>/dev/null | \
            tr '\n' ' ' | \
            sed -n 's/.*elements[[:space:]]*=[[:space:]]*{[[:space:]]*\([^}]*\).*/\1/p' || true)

        if [[ -n "$set_contents" ]]; then
            local port
            _nftban_port_set_ports "$set_contents"; for port in "${_PS_PORTS[@]}"; do
                # Only add if not already set (rule-based takes priority)
                if [[ -z "${NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_${norm_chain}"]:-}" ]]; then
                    NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_${norm_chain}"]="accept"
                fi
                NFTBAN_PORT_SEEN["${port}_${proto}"]=1
            done
        fi
    done

    # Then, gather direct port rules (tcp dport 22 accept)
    # BUG FIX (v1.19.23): Skip conditional rules (rate-limits, ct count, limit) that
    # would overwrite base allow/block status with their conditional drop.
    # Also skip rules that would overwrite existing "accept" with "drop" (set rules take priority).
    cur_chain=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*chain[[:space:]]+([[:alnum:]_-]+) ]]; then
            cur_chain="${BASH_REMATCH[1]}"; continue
        fi
        if [[ "$line" =~ (tcp|udp)[[:space:]]+dport[[:space:]]+([0-9]+) ]]; then
            # Capture proto/port IMMEDIATELY — subsequent regex matches overwrite BASH_REMATCH
            local proto port family="generic" action="unknown"
            proto="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"

            # Skip conditional rules - these are rate-limits/abuse prevention, not base policy:
            # - "ct count over N" = connection count limit
            # - "limit rate" = rate limiting
            # Example: "ct state new tcp dport 22 ct count over 15 drop"
            [[ "$line" =~ ct[[:space:]]+count[[:space:]]+over ]] && continue
            [[ "$line" =~ limit[[:space:]]+rate ]] && continue
            [[ "$line" =~ nfproto[[:space:]]+ipv6 ]] && family="ipv6"
            [[ "$line" =~ nfproto[[:space:]]+ipv4 ]] && family="ipv4"
            if [[ "$line" =~ (accept|drop|reject) ]]; then action="${BASH_REMATCH[1]}"; fi

            # Don't overwrite "accept" with "drop" - set-based rules (parsed first) take priority
            local key
            if [[ "$family" == "generic" ]]; then
                key="${port}_${proto}_${cur_chain}"
                if [[ "${NFTBAN_PORT_NFT_GENERIC[$key]:-}" != "accept" ]]; then
                    NFTBAN_PORT_NFT_GENERIC["$key"]="$action"
                fi
            else
                key="${port}_${proto}_${cur_chain}_${family}"
                if [[ "${NFTBAN_PORT_NFT_RULES[$key]:-}" != "accept" ]]; then
                    NFTBAN_PORT_NFT_RULES["$key"]="$action"
                fi
            fi
            NFTBAN_PORT_SEEN["${port}_${proto}"]=1
        fi
    done < <(printf '%s\n' "$RULESET_RAW")
}

# =============================================================================
# STATUS DETERMINATION FUNCTIONS
# =============================================================================

nftban_port_determine_status() {
    # Determine firewall status for a port/proto
    # Args: $1 = port, $2 = proto
    # Output: "v4in|v4out|v6in|v6out|notes"

    local port="$1" proto="$2"
    local in="input" out="output"
    local notes=()

    _res() {
        local p="$1" r="$2" c="$3" f="$4"
        if [[ -n "${NFTBAN_PORT_NFT_RULES["${p}_${r}_${c}_${f}"]+x}" ]]; then
            printf '%s' "${NFTBAN_PORT_NFT_RULES["${p}_${r}_${c}_${f}"]}"; return
        fi
        if [[ -n "${NFTBAN_PORT_NFT_GENERIC["${p}_${r}_${c}"]+x}" ]]; then
            printf '%s_generic' "${NFTBAN_PORT_NFT_GENERIC["${p}_${r}_${c}"]}"; return
        fi
        printf 'no-rule'
    }

    local v4i v4o v6i v6o
    v4i="$(_res "$port" "$proto" "$in" "ipv4")"
    v4o="$(_res "$port" "$proto" "$out" "ipv4")"
    v6i="$(_res "$port" "$proto" "$in" "ipv6")"
    v6o="$(_res "$port" "$proto" "$out" "ipv6")"

    [[ "$v4i" == *_generic ]] && notes+=("ipv4-in:generic")
    [[ "$v4o" == *_generic ]] && notes+=("ipv4-out:generic")
    [[ "$v6i" == *_generic ]] && notes+=("ipv6-in:generic")
    [[ "$v6o" == *_generic ]] && notes+=("ipv6-out:generic")

    map_action() {
        case "$1" in
            accept|accept_generic) echo "Allowed" ;;
            drop|reject|drop_generic|reject_generic) echo "Blocked" ;;
            no-rule) echo "No-rule" ;;
            *) echo "Unknown" ;;
        esac
    }

    # NOTE: Array population moved to caller scope (BUG-005 FIX)
    # Command substitution runs in subshell - array changes were lost here

    printf "%s|%s|%s|%s|%s\n" \
        "$(map_action "${v4i%%_*}")" "$(map_action "${v4o%%_*}")" \
        "$(map_action "${v6i%%_*}")" "$(map_action "${v6o%%_*}")" \
        "$(printf '%s; ' "${notes[@]-}" | sed 's/; $//')"
}

nftban_port_detect_service() {
    # Detect service name and running status
    # Args: $1 = port, $2 = proto
    # Output: "NAME|RUNNING|PROCSTR|BIND|SCOPE"

    local port="$1" proto="$2"
    local k4="${proto}_${port}_ipv4" k6="${proto}_${port}_ipv6"
    local p4="${NFTBAN_PORT_LISTEN_MAP[$k4]:-}" p6="${NFTBAN_PORT_LISTEN_MAP[$k6]:-}"
    local b4="${NFTBAN_PORT_BIND_ADDR[$k4]:-}" b6="${NFTBAN_PORT_BIND_ADDR[$k6]:-}"

    local running="no" proc="" bind="" scope=""
    if [[ -n "$p4$b4$p6$b6" ]]; then
        running="yes"
        proc="$(nftban_port_trim "${p4:-}${p4:+ / }${p6:-}")"
        bind="$(nftban_port_trim "${b4:-}${b4:+ / }${b6:-}")"
        local sc4=""; [[ -n "$b4" ]] && sc4="$(nftban_port_bind_scope "$b4")"
        local sc6=""; [[ -n "$b6" ]] && sc6="$(nftban_port_bind_scope "$b6")"
        if [[ "$sc4" == "wildcard" || "$sc6" == "wildcard" || "$sc4" == "specific" || "$sc6" == "specific" ]]; then scope="network"; else scope="loopback"; fi
    fi

    local sname="${NFTBAN_PORT_SERVICE_NAME["${port}_${proto}"]-}"

    # Priority 1: Check hosting-specific service names (overrides IANA)
    if [[ -z "$sname" ]]; then
        sname="${NFTBAN_HOSTING_SERVICES["${port}_${proto}"]-}"
    fi

    # Priority 2: Fallback to /etc/services (IANA names)
    if [[ -z "$sname" && -r /etc/services ]]; then
        _pv_etc_name "$port" "$proto"; sname="$_PV_REPLY"
    fi

    [[ -z "$sname" ]] && sname="UNKNOWN"

    printf "%s|%s|%s|%s|%s\n" "$sname" "$running" "$proc" "$bind" "$scope"
}

# =============================================================================
# REPORT RENDERING FUNCTIONS
# =============================================================================

# v1.19.21 FIX: Active exports (E1)
nftban_port_render_active_exports() {
    # Render active export status section
    # Checks config files for Prometheus, Zabbix, and Portal exports

    local prometheus_status="❌ Disabled"
    local zabbix_status="❌ Disabled"
    local portal_status="❌ Disabled"

    # --- Prometheus Export ---
    # Check metrics.conf and metrics.conf.local
    local prom_enabled="false"
    local prom_dir=""
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf.local" ]]; then
        prom_enabled="$(grep -E '^NFTBAN_EXPORT_PROMETHEUS=' ${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf.local 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
        prom_dir="$(grep -E '^NFTBAN_PROMETHEUS_TEXTFILE_DIR=' ${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf.local 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ -z "$prom_enabled" ]] && [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf" ]]; then
        prom_enabled="$(grep -E '^NFTBAN_EXPORT_PROMETHEUS=' ${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ -z "$prom_dir" ]] && [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf" ]]; then
        prom_dir="$(grep -E '^NFTBAN_PROMETHEUS_TEXTFILE_DIR=' ${NFTBAN_CONFIG_DIR}/conf.d/metrics.conf 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ "$prom_enabled" == "true" ]]; then
        prometheus_status="✅ Enabled (${prom_dir:-/var/lib/node_exporter/textfile_collector})"
    fi

    # --- Zabbix Export ---
    # Check zabbix.conf and zabbix.conf.local
    local zabbix_enabled="false"
    local zabbix_server=""
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf.local" ]]; then
        zabbix_enabled="$(grep -E '^NFTBAN_ZABBIX_ENABLED=' ${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf.local 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
        zabbix_server="$(grep -E '^NFTBAN_ZABBIX_SERVER=' ${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf.local 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ -z "$zabbix_enabled" ]] && [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf" ]]; then
        zabbix_enabled="$(grep -E '^NFTBAN_ZABBIX_ENABLED=' ${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ -z "$zabbix_server" ]] && [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf" ]]; then
        zabbix_server="$(grep -E '^NFTBAN_ZABBIX_SERVER=' ${NFTBAN_CONFIG_DIR}/conf.d/zabbix.conf 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ "$zabbix_enabled" == "true" ]]; then
        if [[ -n "$zabbix_server" ]]; then
            zabbix_status="✅ Enabled (${zabbix_server})"
        else
            zabbix_status="⚠️  Enabled (no server configured)"
        fi
    fi

    # --- Portal Export ---
    # Check portal.conf and portal.conf.local
    local portal_enabled="false"
    local portal_url=""
    if [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/portal.conf.local" ]]; then
        portal_enabled="$(grep -E '^NFTBAN_PORTAL_ENABLED=' ${NFTBAN_CONFIG_DIR}/conf.d/portal.conf.local 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
        portal_url="$(grep -E '^NFTBAN_PORTAL_URL=' ${NFTBAN_CONFIG_DIR}/conf.d/portal.conf.local 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ -z "$portal_enabled" ]] && [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/portal.conf" ]]; then
        portal_enabled="$(grep -E '^NFTBAN_PORTAL_ENABLED=' ${NFTBAN_CONFIG_DIR}/conf.d/portal.conf 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ -z "$portal_url" ]] && [[ -f "${NFTBAN_CONFIG_DIR}/conf.d/portal.conf" ]]; then
        portal_url="$(grep -E '^NFTBAN_PORTAL_URL=' ${NFTBAN_CONFIG_DIR}/conf.d/portal.conf 2>/dev/null | tail -1 | cut -d'=' -f2 | tr -d '"' || echo "")"
    fi
    if [[ "$portal_enabled" == "true" ]]; then
        # v1.239: the portal sender is retired (privacy; see export_portal) — the key is not applied.
        portal_status="⚠️  NFTBAN_PORTAL_ENABLED=true is not applied: portal export retired in v1.239 (nothing is sent)"
    fi

    # Render the section
    echo "ACTIVE EXPORTS"
    echo "───────────────────────────────────────────────────────────────────────────────────"
    printf "  Prometheus:  %s\n" "$prometheus_status"
    printf "  Zabbix:      %s\n" "$zabbix_status"
    printf "  Portal:      %s\n" "$portal_status"
    echo
}

# v1.19.24: Outbound enforcement status display
_nftban_port_egress_read() {
    # Determines: mode (learning vs enforced), policy, configured ports. Results in _PG_*.

    # Check output chain policy
    local ipv4_policy="unknown"
    local ipv6_policy="unknown"
    local rules_active="no"

    # Get IPv4 output policy
    local ipv4_output
    ipv4_output=$(timeout 5s nft list chain ${NFTBAN_TABLE_IPV4} output 2>/dev/null || true)
    if [[ "$ipv4_output" =~ policy[[:space:]]+(accept|drop) ]]; then
        ipv4_policy="${BASH_REMATCH[1]}"
    fi

    # Get IPv6 output policy
    local ipv6_output
    ipv6_output=$(timeout 5s nft list chain ${NFTBAN_TABLE_IPV6} output 2>/dev/null || true)
    if [[ "$ipv6_output" =~ policy[[:space:]]+(accept|drop) ]]; then
        ipv6_policy="${BASH_REMATCH[1]}"
    fi

    # Check if outbound rules reference the sets
    if [[ "$ipv4_output" =~ @tcp_ports_out ]] || [[ "$ipv4_output" =~ @udp_ports_out ]]; then
        rules_active="yes"
    fi

    # Determine mode
    local mode="Learning"
    local mode_icon="📊"
    if [[ "$ipv4_policy" == "drop" ]] && [[ "$ipv6_policy" == "drop" ]]; then
        mode="Enforced"
        mode_icon="🔒"
    elif [[ "$ipv4_policy" == "drop" ]] || [[ "$ipv6_policy" == "drop" ]]; then
        mode="Partial"
        mode_icon="⚠️"
    elif [[ "$ipv4_policy" == "unknown" || "$ipv6_policy" == "unknown" ]]; then
        # An unread output chain is not "Learning" (unknown never becomes a known state).
        mode="UNKNOWN (output chain unreadable)"
        mode_icon="?"
    fi

    # Get configured outbound ports from sets
    local tcp_out_ports=""
    local udp_out_ports=""

    tcp_out_ports=$(timeout 5s nft list set ${NFTBAN_TABLE_IPV4} tcp_ports_out 2>/dev/null | \
        tr '\n' ' ' | \
        sed -n 's/.*elements[[:space:]]*=[[:space:]]*{[[:space:]]*\([^}]*\).*/\1/p' | \
        tr -d '[:space:]' || true)

    udp_out_ports=$(timeout 5s nft list set ${NFTBAN_TABLE_IPV4} udp_ports_out 2>/dev/null | \
        tr '\n' ' ' | \
        sed -n 's/.*elements[[:space:]]*=[[:space:]]*{[[:space:]]*\([^}]*\).*/\1/p' | \
        tr -d '[:space:]' || true)

    _PG_MODE="$mode"; _PG_ICON="$mode_icon"; _PG_V4="$ipv4_policy"; _PG_V6="$ipv6_policy"
    _PG_ACTIVE="$rules_active"; _PG_TCP="$tcp_out_ports"; _PG_UDP="$udp_out_ports"
}

nftban_port_render_egress_status() {
    # Show outbound/egress enforcement state, the long form
    echo ""
    echo "OUTBOUND ENFORCEMENT"
    echo "───────────────────────────────────────────────────────────────────────────────────"
    _nftban_port_egress_read
    local mode="$_PG_MODE" mode_icon="$_PG_ICON" ipv4_policy="$_PG_V4" ipv6_policy="$_PG_V6"
    local rules_active="$_PG_ACTIVE" tcp_out_ports="$_PG_TCP" udp_out_ports="$_PG_UDP"

    # Display status
    printf "  Mode:        %s %s\n" "$mode_icon" "$mode"
    printf "  IPv4 Policy: %s\n" "$ipv4_policy"
    printf "  IPv6 Policy: %s\n" "$ipv6_policy"
    printf "  Rules Active: %s\n" "$rules_active"
    echo ""
    # v1.241 UX-L1 U3: with an accept policy the out sets are a list, not a policy; say so.
    local _cfg_note=""
    [[ "$mode" == "Learning" ]] && _cfg_note=" (not enforced: policy accept)"
    printf "  Configured TCP Out%s: %s\n" "$_cfg_note" "${tcp_out_ports:-none}"
    printf "  Configured UDP Out%s: %s\n" "$_cfg_note" "${udp_out_ports:-none}"
    echo ""

    # Phase indicator
    if [[ "$mode" == "Learning" ]]; then
        echo "  ℹ️  Phase 1: Infrastructure ready. Rules reference sets but policy=accept."
        echo "     Traffic is allowed but counters track set-matched egress."
        echo "     To audit: nftban egress audit (new outbound connections to ports outside the sets are logged, rate-limited, as NFTBAN_EGRESS_AUDIT)"
    elif [[ "$mode" == "Enforced" ]]; then
        echo "  🔒 Phase 3: Full enforcement active. Only set-matched egress allowed."
    elif [[ "$mode" == "Partial" ]]; then
        echo "  ⚠️  Mixed state: IPv4 and IPv6 have different policies."
    else
        echo "  ?  The nftban output chain could not be read: no outbound verdict is given."
    fi
    echo ""
}

_nftban_port_json_text() { # escapes one value: _PJ = the text between the quotes
    _PJ="$1"
    [[ "$1" == *[\\\"[:cntrl:]]* ]] || return 0
    _PJ="${1//\\/\\\\}"; _PJ="${_PJ//\"/\\\"}"; _PJ="${_PJ//[[:cntrl:]]/ }"
}

# _nftban_port_json_action <port> <proto> <input|output> <ipv4|ipv6>: _PJ = the word of the rule
_nftban_port_json_action() {
    local a="${NFTBAN_PORT_NFT_RULES["$1_$2_$3_$4"]-${NFTBAN_PORT_NFT_GENERIC["$1_$2_$3"]-none}}"
    case "$a" in accept) _PJ="Allowed" ;; drop|reject) _PJ="Blocked" ;; none) _PJ="No-rule" ;; *) _PJ="Unknown" ;; esac
}

nftban_port_render_json() {
    # Render port report as JSON
    # Uses: NFTBAN_PORT_SEEN, NFTBAN_PORT_FILTER_PORTS
    # v1.243: starts no program and no subshell per port (103 s with 1000 ports before). The
    # earlier fields keep their names and meaning; process, service_name, identified_by, group,
    # origin, bind_scope and bind_addresses are added, and overview and ranges at the top.
    local k port proto svc running status direction b list x o
    local v4in v4out v6in v6out lis outonly=0 sig head name by
    local -A tails=()
    local -a keys=() items=() l=()
    # shellcheck disable=SC2034 # read by the view
    NFTBAN_PORT_WIDE=1; _pv_load_origins; _pv_load_ftp_ranges; _pv_classify

    (( ${#NFTBAN_PORT_SEEN[@]} == 0 )) || mapfile -t keys < <(printf '%s\n' "${!NFTBAN_PORT_SEEN[@]}" | LC_ALL=C sort -t_ -k1,1n -k2,2)
    for k in "${keys[@]}"; do
        port="${k%%_*}"; proto="${k##*_}"
        [[ -z "$NFTBAN_PORT_FILTER_PORTS" || ",${NFTBAN_PORT_FILTER_PORTS//[[:space:]]/}," == *",$port,"* ]] || continue

        running=no
        [[ -z "${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv4"]+x}${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv6"]+x}" ]] || running=yes
        (( ! NFTBAN_PORT_ACTIVE_ONLY )) || [[ "$running" == yes ]] || continue

        _nftban_port_json_action "$port" "$proto" input ipv4;  v4in="$_PJ"
        _nftban_port_json_action "$port" "$proto" output ipv4; v4out="$_PJ"
        _nftban_port_json_action "$port" "$proto" input ipv6;  v6in="$_PJ"
        _nftban_port_json_action "$port" "$proto" output ipv6; v6out="$_PJ"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv4/in"]="$v4in"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv4/out"]="$v4out"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv6/in"]="$v6in"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv6/out"]="$v6out"

        direction=IN
        if [[ "$v4out" == Allowed || "$v6out" == Allowed ]]; then
            direction=OUT
            [[ "$v4in" != Allowed && "$v6in" != Allowed ]] || direction="IN/OUT"
        fi
        status=Open
        if [[ "$running" == yes && "$v4in" != Allowed && "$v6in" != Allowed ]]; then status=Listening
        elif [[ "$running" == no && "$v4in$v4out$v6in$v6out" == No-ruleNo-ruleNo-ruleNo-rule ]]; then status=Closed; fi

        svc="${NFTBAN_PORT_SERVICE_NAME[$k]:-${NFTBAN_HOSTING_SERVICES[$k]:-}}"
        if [[ -z "$svc" ]]; then _pv_etc_name "$port" "$proto"; svc="${_PV_REPLY:-UNKNOWN}"; fi

        # A port without a listener or DNAT: all but its number and name is the same as for the
        # other ports with the same rules, group and origin. Written once, then reused.
        sig=""
        if [[ "$running" == no && -z "${NFTBAN_PORT_DNAT[$k]:-}${NFTBAN_PORT_GRANTS[$k]:-}" ]]; then
            sig="$proto|$v4in|$v4out|$v6in|$v6out|${_PV_GROUP[$k]:-}|${_PV_ORIGIN[$k]:-}"
            if [[ -n "${tails[$sig]:-}" ]]; then
                [[ -n "${_PV_GROUP[$k]:-}" ]] || outonly=$((outonly + 1))
                b="${_PV_KNOWN[$k]:-}"; b="${b%%|*}"
                if [[ -z "$b" ]]; then _pv_etc_name "$port" "$proto"; b="$_PV_REPLY"; fi
                by="port number"; [[ -n "$b" ]] || by=none
                _nftban_port_json_text "$svc"; x="{\"port\":$port,\"protocol\":\"${proto^^}\",\"direction\":\"$direction\",\"service\":\"$_PJ\","
                _nftban_port_json_text "$b"
                items+=("$x${tails[$sig]/@NAME@/\"service_name\":\"$_PJ\",\"identified_by\":\"$by\"}")
                continue
            fi
        fi

        _pv_binds "$port" "$proto"; _pv_state "$port" "$proto"; _pv_identity "$port" "$proto"
        list=""
        if [[ -n "${_PV_ADDRS// /}" ]]; then
            IFS=' ' read -r -a l <<<"$_PV_ADDRS"
            for b in "${l[@]}"; do _nftban_port_json_text "$b"; list+="${list:+,}\"$_PJ\""; done
        fi
        o=""
        if [[ "$_PE_FW" == ALLOWED || -n "${NFTBAN_PORT_DNAT[$k]:-}" ]]; then
            o="${_PV_ORIGIN[$k]:-UNKNOWN}"; o="\"${o// /\",\"}\""
        fi
        lis=true; [[ "$running" == yes ]] || lis=false
        x="{\"port\":$port,\"protocol\":\"${proto^^}\",\"direction\":\"$direction\","
        _nftban_port_json_text "$svc"; head="$x\"service\":\"$_PJ\","; x=""
        x+="\"status\":\"$status\",\"listening\":${lis},"
        _nftban_port_json_text "$_PE_DET"
        x+="\"exposure\":\"$_PE_EXP\",\"firewall\":\"$_PE_FW\",\"exposure_detail\":\"$_PJ\","
        x+="\"ipv4_in\":\"$v4in\",\"ipv4_out\":\"$v4out\",\"ipv6_in\":\"$v6in\",\"ipv6_out\":\"$v6out\","
        [[ "$_PV_BIND" != FORWARD ]] || _PV_BIND=NONE
        x+="\"bind_scope\":\"$_PV_BIND\",\"bind_addresses\":[$list],"
        _nftban_port_json_text "$_PV_PROC_NAME"; x+="\"process\":\"$_PJ\","
        [[ "$_PV_SVC" != - ]] || _PV_SVC=""
        b="$_PV_SVC"; [[ "$_PV_BY" != "port number" ]] || { b="${b#(}"; b="${b%)}"; }
        _nftban_port_json_text "$b"; name="\"service_name\":\"$_PJ\",\"identified_by\":\"${_PV_BY/#-/none}\""; x+="@NAME@,"
        [[ -n "${_PV_GROUP[$k]:-}" ]] || outonly=$((outonly + 1))
        IFS=' ' read -r -a l <<<"${NFTBAN_PORT_GRANTS[$k]:-}"
        x+="\"per_ip_grants\":${#l[@]},"
        x+="\"group\":\"${_PV_GROUP[$k]:-outbound}\",\"origin\":[$o]}"
        [[ -z "$sig" ]] || tails[$sig]="$x"
        items+=("$head${x/@NAME@/$name}")
    done

    # Build per-IP access rules JSON
    local per_ip_json="" per_ip_config="${NFTBAN_CONFIG_DIR:-/etc/nftban}/access.d/port_allow.conf"
    local pa_port pa_ip pa_proto pa_timeout pa_comment pa_date
    if [[ -s "$per_ip_config" ]]; then
        while IFS='|' read -r pa_port pa_ip pa_proto pa_timeout pa_comment pa_date; do
            [[ "$pa_port" =~ ^[0-9]+$ ]] || continue
            _nftban_port_json_text "$pa_comment"
            per_ip_json+="${per_ip_json:+,}{\"port\":${pa_port},\"ip\":\"${pa_ip}\",\"protocol\":\"${pa_proto}\",\"timeout\":${pa_timeout:-0},\"comment\":\"$_PJ\",\"added\":\"${pa_date}\"}"
        done < "$per_ip_config"
    fi

    local ov="" rg="" a c n li pur fw
    for k in service published filtered local range idle closed unknown total; do ov+="${ov:+,}\"$k\":${_PV_CNT[$k]}"; done
    ov+=",\"outbound_only\":$outonly"   # total + outbound_only = the entries of "ports"
    for x in "${_PV_RANGES[@]}"; do
        IFS=' ' read -r a c b n li pur <<<"${x%%|*}"; fw="${x#*|}"; o="${fw#*|}"; fw="${fw%%|*}"
        _nftban_port_json_text "$pur"
        rg+="${rg:+,}{\"from\":$a,\"to\":$c,\"protocol\":\"${b^^}\",\"ports\":$n,\"listening\":$li,\"purpose\":\"$_PJ\",\"firewall\":\"$fw\",\"origin\":\"$o\"}"
    done

    echo "{"
    echo "  \"timestamp\":\"$(date --iso-8601=seconds)\","
    echo "  \"total\":${#items[@]},"
    (IFS=','; printf '  "ports":[%s],\n' "${items[*]}")
    echo "  \"per_ip_access\":[$per_ip_json],"
    echo "  \"overview\":{$ov},"
    echo "  \"ranges\":[$rg],"
    echo "  \"external_check\":\"NOT_VERIFIED\""
    echo "}"

    return 0
}

# =============================================================================
# PORT STATUS DISPLAY (v1.50.1 — Exposure View)
# =============================================================================
# Inbound part — correlated kernel (nft) + runtime (ss) state
#            Computes: EXPOSED, BLOCKED, INTERNAL, MISCONFIG, UNUSED-RULE
# Section 2: OUTBOUND FIREWALL POLICY — egress dependencies
# Section 3: PER-IP ACCESS RULES — per-IP port grants
# Legacy:    Section 2 (inbound) kept for backward compat, not shown by default
# =============================================================================

# Global config for section filtering
NFTBAN_PORT_SECTION="${NFTBAN_PORT_SECTION:-all}"  # all, exposure, outbound
NFTBAN_PORT_SECTION_NO=0  # v1.241 U5: running section number, reset by nftban_port_render_table

# nftban_port_render_section_exposure: core/nftban_port_view.sh (v1.243)

nftban_port_render_section_inbound() {
    # Section 2: Inbound Firewall Policy
    # Shows what ports are allowed in nftables INPUT chains (tcp_ports_in, udp_ports_in)

    echo ""
    echo "┌──────────────────────────────────────────────────────────────────────────────────┐"
    NFTBAN_PORT_SECTION_NO=$((${NFTBAN_PORT_SECTION_NO:-0} + 1))
    printf '│  %-80s│\n' "SECTION ${NFTBAN_PORT_SECTION_NO}: INBOUND FIREWALL POLICY"
    echo "│  What ports are allowed for incoming connections (regardless of listeners)       │"
    echo "└──────────────────────────────────────────────────────────────────────────────────┘"
    echo ""
    printf "%-10s %-10s %-18s %-10s %-10s %-14s %-12s\n" \
        "PORT" "PROTO" "SERVICE" "IPv4" "IPv6" "LISTENING?" "ACCESS"
    echo "──────────────────────────────────────────────────────────────────────────────────"

    local count=0
    local -A seen_ports=()

    # Collect ports from input chains
    for key in "${!NFTBAN_PORT_NFT_GENERIC[@]}"; do
        # Key format: port_proto_chain (e.g., 22_tcp_input)
        [[ "$key" != *_input ]] && continue

        local port="${key%%_*}"
        local rest="${key#*_}"
        local proto="${rest%%_*}"
        local action="${NFTBAN_PORT_NFT_GENERIC[$key]}"

        [[ "$action" != "accept" ]] && continue

        local unique_key="${port}_${proto}"
        [[ -n "${seen_ports[$unique_key]:-}" ]] && continue
        seen_ports["$unique_key"]=1

        # Get service name
        local svc="${NFTBAN_HOSTING_SERVICES["${port}_${proto}"]:-}"
        if [[ -z "$svc" ]] && [[ -r /etc/services ]]; then
            _pv_etc_name "$port" "$proto"; svc="$_PV_REPLY"
        fi
        [[ -z "$svc" ]] && svc="Unknown"

        # Check if listening
        local listening="No"
        if [[ -n "${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv4"]+x}${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv6"]+x}" ]]; then
            listening="Yes"
        elif [[ "$NFTBAN_PORT_LISTEN_STATE" == unreadable ]]; then
            listening="?"
        fi

        # IPv4/IPv6 status (generic rules apply to both)
        local v4_badge v6_badge
        v4_badge="${C_GREEN:-}✔${C_RESET:-}"
        v6_badge="${C_GREEN:-}✔${C_RESET:-}"

        # Compute exposure for inbound display
        local exp_result
        exp_result="$(nftban_port_compute_exposure "$port" "$proto")"
        local _exposure _fw _icon _detail
        IFS='|' read -r _exposure _fw _icon _detail <<< "$exp_result"

        printf "%-10s %-10s %-18s %-10b %-10b %-14s %-12s\n" \
            "$port" "${proto^^}" "$svc" "$v4_badge" "$v6_badge" "$listening" "$_exposure"

        count=$((count + 1))
    done

    # Also check family-specific rules
    for key in "${!NFTBAN_PORT_NFT_RULES[@]}"; do
        # Key format: port_proto_chain_family (e.g., 22_tcp_input_ipv4)
        [[ "$key" != *_input_* ]] && continue

        local port="${key%%_*}"
        local rest="${key#*_}"
        local proto="${rest%%_*}"
        rest="${rest#*_}"
        local chain="${rest%%_*}"
        local family="${rest##*_}"
        local action="${NFTBAN_PORT_NFT_RULES[$key]}"

        [[ "$action" != "accept" ]] && continue

        local unique_key="${port}_${proto}"
        [[ -n "${seen_ports[$unique_key]:-}" ]] && continue
        seen_ports["$unique_key"]=1

        # Get service name
        local svc="${NFTBAN_HOSTING_SERVICES["${port}_${proto}"]:-}"
        if [[ -z "$svc" ]] && [[ -r /etc/services ]]; then
            _pv_etc_name "$port" "$proto"; svc="$_PV_REPLY"
        fi
        [[ -z "$svc" ]] && svc="Unknown"

        # Check if listening
        local listening="No"
        if [[ -n "${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv4"]+x}${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv6"]+x}" ]]; then
            listening="Yes"
        elif [[ "$NFTBAN_PORT_LISTEN_STATE" == unreadable ]]; then
            listening="?"
        fi

        # IPv4/IPv6 status (family-specific)
        local v4_badge v6_badge
        if [[ "$family" == "ipv4" ]]; then
            v4_badge="${C_GREEN:-}✔${C_RESET:-}"
            v6_badge="${C_YELLOW:-}−${C_RESET:-}"
        else
            v4_badge="${C_YELLOW:-}−${C_RESET:-}"
            v6_badge="${C_GREEN:-}✔${C_RESET:-}"
        fi

        # Compute exposure for inbound display
        local exp_result
        exp_result="$(nftban_port_compute_exposure "$port" "$proto")"
        local _exposure _fw _icon _detail
        IFS='|' read -r _exposure _fw _icon _detail <<< "$exp_result"

        printf "%-10s %-10s %-18s %-10b %-10b %-14s %-12s\n" \
            "$port" "${proto^^}" "$svc" "$v4_badge" "$v6_badge" "$listening" "$_exposure"

        count=$((count + 1))
    done

    if [[ $count -eq 0 ]]; then
        echo "  (No inbound ports allowed in firewall)"
    fi
    echo ""
    echo "Total inbound port/protocol entries allowed: $count"
    echo ""
}

nftban_port_render_section_outbound() {
    # Section 3: Outbound Firewall Policy
    # Shows what ports are allowed in nftables OUTPUT chains (tcp_ports_out, udp_ports_out)

    echo ""
    echo "┌──────────────────────────────────────────────────────────────────────────────────┐"
    NFTBAN_PORT_SECTION_NO=$((${NFTBAN_PORT_SECTION_NO:-0} + 1))
    printf '│  %-80s│\n' "SECTION ${NFTBAN_PORT_SECTION_NO}: OUTBOUND FIREWALL POLICY"
    echo "│  What ports are allowed for outgoing connections (egress dependencies)           │"
    echo "└──────────────────────────────────────────────────────────────────────────────────┘"
    echo ""
    printf "%-10s %-10s %-18s %-10s %-10s %-20s\n" \
        "PORT" "PROTO" "SERVICE" "IPv4" "IPv6" "ACCESS"
    echo "──────────────────────────────────────────────────────────────────────────────────"

    local count=0
    local -A seen_ports=()

    # Collect ports from output chains
    for key in $(printf '%s\n' "${!NFTBAN_PORT_NFT_GENERIC[@]}" | LC_ALL=C sort -n); do
        # Key format: port_proto_chain (e.g., 10051_tcp_output)
        [[ "$key" != *_output ]] && continue

        local port="${key%%_*}"
        local rest="${key#*_}"
        local proto="${rest%%_*}"
        local action="${NFTBAN_PORT_NFT_GENERIC[$key]}"

        [[ "$action" != "accept" ]] && continue

        local unique_key="${port}_${proto}"
        [[ -n "${seen_ports[$unique_key]:-}" ]] && continue
        seen_ports["$unique_key"]=1

        # Get service name
        local svc="${NFTBAN_HOSTING_SERVICES["${port}_${proto}"]:-}"
        if [[ -z "$svc" ]] && [[ -r /etc/services ]]; then
            _pv_etc_name "$port" "$proto"; svc="$_PV_REPLY"
        fi
        [[ -z "$svc" ]] && svc="Unknown"

        # IPv4/IPv6 status (generic rules apply to both)
        local v4_badge v6_badge
        v4_badge="${C_GREEN:-}✔${C_RESET:-}"
        v6_badge="${C_GREEN:-}✔${C_RESET:-}"

        printf "%-10s %-10s %-18s %-10b %-10b %-20s\n" \
            "$port" "${proto^^}" "$svc" "$v4_badge" "$v6_badge" "Egress allowed"

        count=$((count + 1))
    done

    # Also check family-specific rules
    for key in "${!NFTBAN_PORT_NFT_RULES[@]}"; do
        # Key format: port_proto_chain_family (e.g., 10051_tcp_output_ipv4)
        [[ "$key" != *_output_* ]] && continue

        local port="${key%%_*}"
        local rest="${key#*_}"
        local proto="${rest%%_*}"
        rest="${rest#*_}"
        local chain="${rest%%_*}"
        local family="${rest##*_}"
        local action="${NFTBAN_PORT_NFT_RULES[$key]}"

        [[ "$action" != "accept" ]] && continue

        local unique_key="${port}_${proto}"
        [[ -n "${seen_ports[$unique_key]:-}" ]] && continue
        seen_ports["$unique_key"]=1

        # Get service name
        local svc="${NFTBAN_HOSTING_SERVICES["${port}_${proto}"]:-}"
        if [[ -z "$svc" ]] && [[ -r /etc/services ]]; then
            _pv_etc_name "$port" "$proto"; svc="$_PV_REPLY"
        fi
        [[ -z "$svc" ]] && svc="Unknown"

        # IPv4/IPv6 status (family-specific)
        local v4_badge v6_badge access_label
        if [[ "$family" == "ipv4" ]]; then
            v4_badge="${C_GREEN:-}✔${C_RESET:-}"
            v6_badge="${C_YELLOW:-}−${C_RESET:-}"
            access_label="Egress (IPv4 only)"
        else
            v4_badge="${C_YELLOW:-}−${C_RESET:-}"
            v6_badge="${C_GREEN:-}✔${C_RESET:-}"
            access_label="Egress (IPv6 only)"
        fi

        printf "%-10s %-10s %-18s %-10b %-10b %-20s\n" \
            "$port" "${proto^^}" "$svc" "$v4_badge" "$v6_badge" "$access_label"

        count=$((count + 1))
    done

    if [[ $count -eq 0 ]]; then
        echo "  (No outbound ports explicitly allowed - default policy applies)"
    fi
    echo ""
    echo "Total outbound port/protocol entries allowed: $count"
    echo ""
}

nftban_port_render_section_per_ip_access() {
    # Section 4: Per-IP Access Rules (v1.45.0)
    # Shows per-IP port access rules from port_allow.conf

    local config_file="${NFTBAN_CONFIG_DIR:-/etc/nftban}/access.d/port_allow.conf"

    echo ""
    echo "┌──────────────────────────────────────────────────────────────────────────────────┐"
    NFTBAN_PORT_SECTION_NO=$((${NFTBAN_PORT_SECTION_NO:-0} + 1))
    printf '│  %-80s│\n' "SECTION ${NFTBAN_PORT_SECTION_NO}: PER-IP ACCESS RULES"
    echo "│  Per-IP port access grants (nftban port allow)                                   │"
    echo "└──────────────────────────────────────────────────────────────────────────────────┘"
    echo ""

    if [[ ! -f "$config_file" ]] || [[ ! -s "$config_file" ]]; then
        echo "  (No per-IP port access rules configured)"
        echo ""
        echo "  Add rules with: nftban port allow add <port> from <ip>"
        echo ""
        return 0
    fi

    printf "%-7s %-8s %-40s %-12s %-24s %s\n" \
        "PORT" "PROTO" "IP" "EXPIRES" "ADDED" "COMMENT"
    echo "──────────────────────────────────────────────────────────────────────────────────"

    local count=0
    while IFS='|' read -r port ip proto timeout comment date; do
        [[ -z "$port" || "$port" == "#"* ]] && continue

        local expires="permanent"
        if [[ "${timeout:-0}" -gt 0 ]]; then
            # Convert seconds to human-readable
            if [[ "$timeout" -ge 86400 ]]; then
                expires="$((timeout / 86400))d"
            elif [[ "$timeout" -ge 3600 ]]; then
                expires="$((timeout / 3600))h"
            elif [[ "$timeout" -ge 60 ]]; then
                expires="$((timeout / 60))m"
            else
                expires="${timeout}s"
            fi
        fi

        # Truncate date to just date portion if ISO format
        local short_date="${date%%T*}"

        printf "%-7s %-8s %-40s %-12s %-24s %s\n" \
            "$port" "${proto^^}" "$ip" "$expires" "${short_date:-unknown}" "${comment:--}"

        count=$((count + 1))
    done < "$config_file"

    echo ""
    echo "Total per-IP rules: $count"
    echo ""
}

nftban_port_render_table() {
    # Render port report as terminal table or JSON
    # Uses: NFTBAN_PORT_OUTPUT_FORMAT, NFTBAN_PORT_DETAILED, NFTBAN_PORT_FILTER_PORTS, NFTBAN_PORT_SECTION

    # Handle JSON output first (early return)
    if [[ "$NFTBAN_PORT_OUTPUT_FORMAT" == "json" ]]; then
        nftban_port_render_json
        return $?
    fi

    local section="${NFTBAN_PORT_SECTION:-all}"

    if [[ "$NFTBAN_PORT_OUTPUT_FORMAT" == "table" ]]; then
        # v1.243: the screen is in core/nftban_port_view.sh. --full has every entry and the long
        # outbound form.
        printf 'PORT STATUS   %(%Y-%m-%d %H:%M)T\n' -1
        NFTBAN_PORT_SECTION_NO=0
        case "$section" in
            outbound)
                nftban_port_render_section_outbound
                nftban_port_render_egress_status
                ;;
            listening|inbound|exposure)
                nftban_port_render_section_exposure
                _pv_words
                ;;
            *)
                nftban_port_render_section_exposure
                if [[ "$NFTBAN_PORT_FULL" == 1 ]]; then
                    nftban_port_render_section_outbound
                    nftban_port_render_egress_status
                    nftban_port_render_section_per_ip_access
                    _pv_kernel_grants
                    nftban_port_render_active_exports
                else
                    _pv_rest
                fi
                _pv_words
                ;;
        esac
        [[ -z "${_NFTBAN_PORT_T0:-}" ]] || _pv_took
        return 0
    fi

    # Legacy table rendering for md/csv formats (unchanged)
    if [[ "$NFTBAN_PORT_OUTPUT_FORMAT" == "md" ]]; then
        if (( NFTBAN_PORT_DETAILED )); then
            echo "| SERVICE | PORT | PROTO | RUNNING | BIND | PROCESS | IPv4 IN | IPv4 OUT | IPv6 IN | IPv6 OUT | NOTES |"
            echo "|---:|---:|:---:|:---:|:---|:---|:---:|:---:|:---:|:---:|:---|"
        else
            echo "| SERVICE | PORT | PROTO | RUNNING | IPv4 IN | IPv4 OUT | IPv6 IN | IPv6 OUT | NOTES |"
            echo "|---:|---:|:---:|:---:|:---:|:---:|:---:|:---:|:---|"
        fi
    elif [[ "$NFTBAN_PORT_OUTPUT_FORMAT" == "csv" ]]; then
        if (( NFTBAN_PORT_DETAILED )); then
            echo "SERVICE,PORT,PROTO,RUNNING,BIND,PROCESS,IPv4 IN,IPv4 OUT,IPv6 IN,IPv6 OUT,NOTES"
        else
            echo "SERVICE,PORT,PROTO,RUNNING,IPv4 IN,IPv4 OUT,IPv6 IN,IPv6 OUT,NOTES"
        fi
    fi

    # Parse filter ports if provided
    local -a filter_ports_arr=()
    if [[ -n "$NFTBAN_PORT_FILTER_PORTS" ]]; then
        IFS=',' read -ra filter_ports_arr <<< "$NFTBAN_PORT_FILTER_PORTS"
    fi

    # Sorted iteration
    local -a keys=()
    local k
    for k in "${!NFTBAN_PORT_SEEN[@]}"; do keys+=("$k"); done
    IFS=$'\n' read -r -d '' -a sorted < <(printf '%s\n' "${keys[@]}" | sort -t_ -k1n -k2 && printf '\0') || true

    local entry
    for entry in "${sorted[@]}"; do
        local port="${entry%%_*}" proto="${entry##*_}"

        # Filter (if any)
        if [[ ${#filter_ports_arr[@]} -gt 0 ]]; then
            local match=0 pf
            for pf in "${filter_ports_arr[@]}"; do
                [[ "$pf" == "$port" ]] && match=1
            done
            (( match == 1 )) || continue
        fi

        local svcinfo
        svcinfo="$(nftban_port_detect_service "$port" "$proto")"
        local svc running procinfo bind scope
        svc="$(cut -d'|' -f1 <<<"$svcinfo")"
        running="$(cut -d'|' -f2 <<<"$svcinfo")"
        procinfo="$(cut -d'|' -f3 <<<"$svcinfo")"
        bind="$(cut -d'|' -f4 <<<"$svcinfo")"
        scope="$(cut -d'|' -f5 <<<"$svcinfo")"

        # Show port if EITHER: (1) service is listening, OR (2) port is in firewall rules
        local in_firewall=false
        if [[ -n "${NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_input"]+x}" ]] || \
           [[ -n "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_input_ipv4"]+x}" ]] || \
           [[ -n "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_input_ipv6"]+x}" ]] || \
           [[ -n "${NFTBAN_PORT_NFT_GENERIC["${port}_${proto}_output"]+x}" ]] || \
           [[ -n "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_output_ipv4"]+x}" ]] || \
           [[ -n "${NFTBAN_PORT_NFT_RULES["${port}_${proto}_output_ipv6"]+x}" ]]; then
            in_firewall=true
        fi

        # Skip only if: NOT listening AND NOT in firewall
        if [[ "$running" != "yes" ]] && [[ "$in_firewall" == "false" ]]; then
            continue
        fi

        # If --active flag set, skip ports without active services
        if (( NFTBAN_PORT_ACTIVE_ONLY )) && [[ "$running" != "yes" ]]; then
            continue
        fi

        local status_line
        status_line="$(nftban_port_determine_status "$port" "$proto")"
        local v4in v4out v6in v6out notes
        v4in="$(cut -d'|' -f1 <<< "$status_line")"
        v4out="$(cut -d'|' -f2 <<< "$status_line")"
        v6in="$(cut -d'|' -f3 <<< "$status_line")"
        v6out="$(cut -d'|' -f4 <<< "$status_line")"
        notes="$(cut -d'|' -f5 <<< "$status_line")"
        # Compute exposure for legacy formats (v1.50.1)
        local exp_result_legacy
        exp_result_legacy="$(nftban_port_compute_exposure "$port" "$proto")"
        local _exp_label=""
        IFS='|' read -r _exp_label _ _ _ <<< "$exp_result_legacy"
        [[ -n "$_exp_label" ]] && notes="$(nftban_port_trim "$notes $_exp_label")"

        # Populate array in caller scope
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv4/in"]="$v4in"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv4/out"]="$v4out"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv6/in"]="$v6in"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv6/out"]="$v6out"

        # Add note if port is open but not listening
        if [[ "$running" != "yes" ]] && [[ "$in_firewall" == "true" ]]; then
            notes="$(nftban_port_trim "$notes OPEN-NO-LISTENER")"
        fi

        if [[ "$NFTBAN_PORT_OUTPUT_FORMAT" == "md" ]]; then
            if (( NFTBAN_PORT_DETAILED )); then
                printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n" \
                    "$svc" "$port" "$proto" "$running" "${bind:-?}" "${procinfo:-?}" \
                    "$v4in" "$v4out" "$v6in" "$v6out" "$(nftban_port_trim "$notes")"
            else
                printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n" \
                    "$svc" "$port" "$proto" "$running" "$v4in" "$v4out" "$v6in" "$v6out" "$(nftban_port_trim "$notes")"
            fi
        else # csv
            if (( NFTBAN_PORT_DETAILED )); then
                printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
                    "$svc" "$port" "$proto" "$running" "\"${bind:-}\"" "\"${procinfo:-}\"" \
                    "$v4in" "$v4out" "$v6in" "$v6out" "\"$(nftban_port_trim "$notes")\""
            else
                printf "%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
                    "$svc" "$port" "$proto" "$running" "$v4in" "$v4out" "$v6in" "$v6out" "\"$(nftban_port_trim "$notes")\""
            fi
        fi
    done
}

# =============================================================================
# HTML REPORT GENERATION
# =============================================================================


# -----------------------------------------------------------------------------
# _nftban_report_esc <value> -- HTML-escape one interpolated value.
#
# All report HTML is built by shell string substitution, so nothing escapes by
# default and every interpolated field is a potential sink.
#
# ⛔ THIS MUST NOT FAIL OPEN. An earlier form of this helper delegated to
#    nftban_sanitize_html and silently returned the value UNESCAPED when
#    lib/validation.sh could not be sourced -- a missing dependency would have
#    quietly disabled escaping across every report. Escaping is done inline so it
#    cannot degrade, and report_generator_content_truth asserts this produces
#    output IDENTICAL to nftban_sanitize_html, so the two cannot drift apart.
#
# Order matters: & FIRST. Escaping it after the others would re-escape the
# ampersands they introduce and "<" would render as "&amp;lt;".
# -----------------------------------------------------------------------------
_nftban_report_esc() {
    local v="${1-}"
    # ⛔ THE BACKSLASHES ARE LOAD-BEARING. In bash 5.2+ an unescaped & in the
    # replacement of ${var//pat/repl} expands to the MATCHED TEXT, exactly as in
    # sed -- so "${v//</&lt;}" yields "<lt;", silently emitting a raw "<" into the
    # document while looking like it escapes. \& forces a literal ampersand and is
    # correct on older bash too. This is why the sed-based authority was written
    # the way it was; the equivalence assertion in the test binds the two forms.
    v="${v//&/\&amp;}"
    v="${v//</\&lt;}"
    v="${v//>/\&gt;}"
    v="${v//\"/\&quot;}"
    v="${v//\'/\&#39;}"
    printf '%s' "$v"
}

# -----------------------------------------------------------------------------
# _nftban_report_lit <varname>... -- make each named variable safe to use as the
# REPLACEMENT half of ${doc//placeholder/value}.
#
# ⛔ PRE-EXISTING DEFECT, not introduced by escaping. In bash 5.2+ an unescaped &
#    in the replacement expands to the MATCHED TEXT, so a value containing "&"
#    injects the PLACEHOLDER NAME into the operator's data. Measured at v1.229.14:
#    a module declaring depends="curl&jq" rendered as "curl{DEPENDENCY_SECTION}jq".
#    Any report value containing an ampersand has always corrupted the document.
#    HTML-escaping makes every escaped character produce an "&", so the fault goes
#    from occasional to constant -- it must be fixed alongside, not after.
# -----------------------------------------------------------------------------
_nftban_report_lit() {
    # v1.235: only where & IS special. bash < 5.2 has no patsub_replacement: an
    # & in the replacement is already literal there and the added backslash was
    # PRINTED (measured EL9 bash 5.1.8: every escaped value rendered as
    # "\&amp;", "\&lt;" -- the v1.229.15 escaping assertions fail on EL9). The
    # same check covers bash 5.2 with the option switched off.
    shopt -q patsub_replacement 2>/dev/null || return 0
    local _n
    for _n in "$@"; do
        local -n _ref="$_n"
        _ref="${_ref//&/\\&}"
    done
}

# -----------------------------------------------------------------------------
# _nftban_report_publish <report_file> <html_content> -- validate, then publish.
#
# Mirrors the discipline cmd_report.sh already documents, which was the only
# generator that had it:
#
#   mktemp IN THE DESTINATION DIRECTORY  rename(2) is atomic only within one
#                                        filesystem, and an unpredictable name
#                                        cannot be pre-created as a symlink in a
#                                        directory writable by the nftban user
#   chmod BEFORE publish                 mktemp creates 0600; the previous
#                                        `echo >` form produced 0640 under this
#                                        file's umask 027. Setting the mode
#                                        explicitly keeps publication from
#                                        depending on how the temporary happened
#                                        to be created.
#   VALIDATE BEFORE RENAME               success must mean the document is
#                                        semantically complete, not that a file
#                                        appeared. `[[ -f ]]` is what let three
#                                        generators ship wrong content for
#                                        releases.
#
# On any failure the temporary is removed and the PREVIOUS report is left intact:
# a stale-but-valid report beats a truncated one presented as current.
# -----------------------------------------------------------------------------
_nftban_report_publish() {
    local report_file="$1" content="$2"
    local report_dir; report_dir="$(dirname "$report_file")"
    local tmp
    tmp="$(mktemp "${report_dir}/.nftban-report.XXXXXX" 2>/dev/null)" || {
        echo "ERROR: cannot create a temporary in $report_dir" >&2
        return 1
    }
    chmod 0640 "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "ERROR: cannot set mode on $tmp" >&2; return 1; }
    printf '%s\n' "$content" > "$tmp" || { rm -f "$tmp"; echo "ERROR: write failed: $tmp" >&2; return 1; }

    [[ -s "$tmp" ]] || { rm -f "$tmp"; echo "ERROR: refusing to publish an empty report" >&2; return 1; }
    if grep -qE '\{[A-Z_][A-Z0-9_]*\}' "$tmp"; then
        echo "ERROR: refusing to publish, unresolved placeholder(s): $(grep -oE '\{[A-Z_][A-Z0-9_]*\}' "$tmp" | sort -u | tr '\n' ' ')" >&2
        rm -f "$tmp"; return 1
    fi
    grep -qi '</html>' "$tmp" || { rm -f "$tmp"; echo "ERROR: refusing to publish an unterminated document" >&2; return 1; }

    mv -f "$tmp" "$report_file" || { rm -f "$tmp"; echo "ERROR: publish failed: $report_file" >&2; return 1; }
    return 0
}

nftban_port_generate_html_report() {
    # Generate HTML report from port data
    # Returns: Path to generated HTML file

    local template_path="${NFTBAN_TEMPLATE_DIR:-/usr/share/nftban/templates}/reports/port_report.html"
    local report_dir="${NFTBAN_REPORT_DIR:-/var/log/nftban/reports}"
    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)
    local report_file="${report_dir}/port_report_${timestamp}.html"

    # Ensure report directory exists
    mkdir -p "$report_dir" 2>/dev/null || true

    # Check if template exists
    if [[ ! -f "$template_path" ]]; then
        echo "ERROR: Template not found: $template_path" >&2
        return 1
    fi

    # v1.229.15: this function previously read NFTBAN_PORT_LISTENERS and
    # NFTBAN_PORT_SERVICE_MAP. Neither array is declared or assigned anywhere in
    # the tree -- six reads, all inside this one function, no writer. Because this
    # file sets `set -Eeuo pipefail` at line 30, dereferencing them did not yield an
    # empty table: it raised "unbound variable" and ABORTED the function before it
    # wrote anything. Measured at v1.229.14: `nftban port html-report` produced no
    # artifact at all, so this report has been entirely non-functional rather than
    # silently wrong.
    #
    # The gathered data lives in NFTBAN_PORT_SEEN (key: port_proto),
    # NFTBAN_PORT_LISTEN_MAP / NFTBAN_PORT_BIND_ADDR (key: proto_port_family) and
    # is resolved per port by nftban_port_detect_service. Rather than re-derive
    # any of that here, this mirrors nftban_port_render_table, the renderer that
    # works, and uses the same two resolvers it does.
    if [[ ${#NFTBAN_PORT_SEEN[@]} -eq 0 ]]; then
        nftban_port_gather_listeners
        nftban_port_gather_nft_rules
    fi

    # Sorted iteration over the canonical key set, matching the terminal renderer.
    local -a _seen_keys=() _sorted_keys=()
    local _k
    for _k in "${!NFTBAN_PORT_SEEN[@]}"; do _seen_keys+=("$_k"); done
    if [[ ${#_seen_keys[@]} -gt 0 ]]; then
        IFS=$'\n' read -r -d '' -a _sorted_keys \
            < <(printf '%s\n' "${_seen_keys[@]}" | sort -t_ -k1n -k2 && printf '\0') || true
    fi

    local total_ports=${#_sorted_keys[@]}
    local running_services=0
    local public_ports=0
    local local_ports=0
    local table_rows=""

    local entry _w
    local -A _sym=()
    for _w in Allowed Blocked No-rule Unknown; do _sym[$_w]="$(nftban_port_status_symbol "$_w")"; done
    for entry in "${_sorted_keys[@]}"; do
        local port="${entry%%_*}" proto="${entry##*_}"

        # v1.243: no program and no subshell per port (152 s with 1000 ports before).
        local service running=no process bind p4 p6
        p4="${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv4"]:-}"; p6="${NFTBAN_PORT_LISTEN_MAP["${proto}_${port}_ipv6"]:-}"
        process="${p4}${p4:+${p6:+ / }}${p6}"
        _pv_binds "$port" "$proto"
        bind="${_PV_ADDRS# }"; bind="${bind% }"; bind="${bind// /, }"
        [[ "$_PV_BIND" == @(NONE|UNVERIFIED) ]] || running=yes
        service="${NFTBAN_PORT_SERVICE_NAME[$entry]:-${NFTBAN_HOSTING_SERVICES[$entry]:-}}"
        if [[ -z "$service" ]]; then _pv_etc_name "$port" "$proto"; service="${_PV_REPLY:-UNKNOWN}"; fi

        [[ "$running" == "yes" ]] && running_services=$((running_services + 1)) || true
        # v1.243: these two compared words that nothing returns; both counters were always 0.
        local bind_badge="-"
        case "$_PV_BIND" in
            NETWORK|MIXED) public_ports=$((public_ports + 1)); bind_badge="<span class=\"badge badge-public\">$_PV_BIND</span>" ;;
            LOCAL)         local_ports=$((local_ports + 1));   bind_badge="<span class=\"badge badge-local\">LOCAL</span>" ;;
            *)             : ;;
        esac

        local ipv4_in ipv4_out ipv6_in ipv6_out
        _nftban_port_json_action "$port" "$proto" input ipv4;  ipv4_in="$_PJ"
        _nftban_port_json_action "$port" "$proto" output ipv4; ipv4_out="$_PJ"
        _nftban_port_json_action "$port" "$proto" input ipv6;  ipv6_in="$_PJ"
        _nftban_port_json_action "$port" "$proto" output ipv6; ipv6_out="$_PJ"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv4/in"]="$ipv4_in"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv4/out"]="$ipv4_out"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv6/in"]="$ipv6_in"
        NFTBAN_PORT_STATUS["${port}/${proto}/ipv6/out"]="$ipv6_out"

        local status_badge="<span class=\"badge badge-stopped\">Stopped</span>"
        [[ "$running" == "yes" ]] && status_badge="<span class=\"badge badge-running\">Running</span>"

        local ipv4_in_html ipv4_out_html ipv6_in_html ipv6_out_html
        ipv4_in_html="<span class=\"status-${ipv4_in,,}\">${_sym[$ipv4_in]}</span>"
        ipv4_out_html="<span class=\"status-${ipv4_out,,}\">${_sym[$ipv4_out]}</span>"
        ipv6_in_html="<span class=\"status-${ipv6_in,,}\">${_sym[$ipv6_in]}</span>"
        ipv6_out_html="<span class=\"status-${ipv6_out,,}\">${_sym[$ipv6_out]}</span>"

        # Externally influenced: service name comes from /etc/services, process
        # name and bind address from ss/netstat/lsof. A process can choose its own
        # name, so these are attacker-influenceable on a compromised host and are
        # interpolated into HTML with no escaping engine anywhere in the path.
        # Port and protocol are digits and tcp or udp by now.
        local e_service e_process="" e_bind="" e_port="$port" e_proto="$proto"
        e_service="$service"
        [[ "$service" == *[!A-Za-z0-9_-]* ]] && e_service="$(_nftban_report_esc "$service")"
        [[ -z "$process" ]] || e_process="$(_nftban_report_esc "$process")"
        [[ -z "$bind" ]] || e_bind="$(_nftban_report_esc "$bind")"

        table_rows+="                <tr>
                    <td>${e_service}</td>
                    <td><strong>${e_port}</strong></td>
                    <td>${e_proto}</td>
                    <td>${status_badge}</td>
                    <td>${ipv4_in_html}</td>
                    <td>${ipv4_out_html}</td>
                    <td>${ipv6_in_html}</td>
                    <td>${ipv6_out_html}</td>
                    <td>${bind_badge}</td>
                    <td class=\"perm-text\">${e_process:-N/A}</td>
                    <td>${e_bind:--}</td>
                </tr>
"
    done

    # Read template
    local html_content
    html_content=$(cat "$template_path")

    # Get system info
    local hostname
    hostname=$(timeout 2 hostname -f 2>/dev/null || hostname)
    local server_ip
    server_ip=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "N/A")
    local current_date
    current_date=$(date +%Y-%m-%d)
    local current_time
    current_time=$(date +%H:%M:%S)

    # Substitute placeholders
    # v1.235 (residual of BUG-REPORT-AMPERSAND-INJECTS-PLACEHOLDER-NAME /
    # BUG-REPORT-HTML-NO-ESCAPING-SANITIZER-DEFINED-BUT-UNUSED): the operator's
    # company name and the version string were the last values substituted raw,
    # so "Smith & Co" rendered as "Smith {COMPANY_NAME} Co" and markup in it
    # reached the document. Both now go through the same escape + literal path.
    local company_name version_str
    company_name="$(_nftban_report_esc "${NFTBAN_COMPANY_NAME:-}")"
    version_str="$(_nftban_report_esc "${NFTBAN_VERSION:-unknown}")"
    # v1.242: kernel, OS and a run identifier in the report file.
    local run_identity=""
    if declare -F nftban_run_identity >/dev/null 2>&1; then
        run_identity="<p>$(_nftban_report_esc "$(nftban_run_identity)")</p>"
    fi
    _nftban_report_lit table_rows hostname server_ip current_date current_time company_name version_str run_identity
    html_content="${html_content//\{HOSTNAME\}/$hostname}"
    html_content="${html_content//\{SERVER_IP\}/$server_ip}"
    html_content="${html_content//\{DATE\}/$current_date}"
    html_content="${html_content//\{TIME\}/$current_time}"
    html_content="${html_content//\{NFTBAN_VERSION\}/$version_str}"
    html_content="${html_content//\{COMPANY_NAME\}/$company_name}"
    html_content="${html_content//\{LOGO_HTML\}/}"
    html_content="${html_content//\{VERSION_HTML\}/<p>Version: <strong>$version_str</strong></p>$run_identity}"

    # Statistics
    html_content="${html_content//\{TOTAL_PORTS\}/$total_ports}"
    html_content="${html_content//\{RUNNING_SERVICES\}/$running_services}"
    html_content="${html_content//\{PUBLIC_PORTS\}/$public_ports}"
    html_content="${html_content//\{LOCAL_PORTS\}/$local_ports}"

    # Table rows
    html_content="${html_content//\{PORT_TABLE_ROWS\}/$table_rows}"

    # Warnings section (empty for now)
    html_content="${html_content//\{WARNINGS_SECTION\}/}"

    # Write HTML file
    _nftban_report_publish "$report_file" "$html_content" || return 1

    # Set permissions
    # mode is set on the temporary before publish by _nftban_report_publish

    echo "$report_file"
}

nftban_port_status_symbol() {
    # Convert status to symbol for HTML. v1.243: "Allowed" and "allowed" are the same word.
    case "${1,,}" in
        allowed) echo "✔ Allowed" ;;
        blocked) echo "✖ Blocked" ;;
        no-rule) echo "? No-Rule" ;;
        *) echo "? Unknown" ;;
    esac
}

# =============================================================================
# MAIN REPORT FUNCTION
# =============================================================================

nftban_port_report_status() {
    # Main function to generate port status report
    # Called by CLI handler

    # Gather data
    _NFTBAN_PORT_T0="${EPOCHREALTIME/[.,]/}"
    nftban_port_gather_listeners
    nftban_port_gather_nft_rules
    _pv_etc_name 0 tcp   # reads /etc/services once, also for the md, csv and HTML reports

    # Render report
    nftban_port_render_table

    # Explicitly return success
    return 0
}

# =============================================================================
# MODULE FOOTER
# =============================================================================

# Module loaded notification (only in debug mode)
if [[ "${NFTBAN_DEBUG_MODE:-false}" == "true" ]]; then
    if type -t nftban_module_loaded >/dev/null 2>&1; then
        nftban_module_loaded "nftban_report_port" "1.0.0" "Port Report Core" "core" "bash,ss,nft"
    fi
fi
