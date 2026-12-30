#!/usr/bin/env bash
# =============================================================================
# NFTBan - Port Report View
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: What the port report says about each port, and the terminal screen of it
#
# meta:name="nftban_port_view"
# meta:type="core"
# meta:header="Port Report View"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
# meta:description="v1.243 (owner decision 2026-12-30). Reads the maps that nftban_report_port.sh has collected once and starts no program per port. Every port/protocol entry belongs to exactly one group, so the numbers of the overview add up to the total. A run of allowed ports is one row; a port in it that listens keeps its own row. SERVICE is taken from the process, or from the port number in parentheses. ORIGIN is named only when a configuration file lists the port, or a DNAT rule of Docker or Podman publishes it. Nothing here tests from outside. Changes nothing."
# meta:input="NFTBAN_PORT_* maps of nftban_report_port.sh"
# meta:output="terminal screen; _PV_* values for the JSON report"
# meta:depends="nftban_report_port.sh"
# meta:created_date="2026-12-30"
# meta:inventory.files="/etc/services"
# meta:inventory.binaries="sort,sed,stty"
# meta:inventory.env_vars="NFTBAN_PORT_WIDTH,NFTBAN_PORT_FULL,NFTBAN_PANEL_STATE_FILE,NFTBAN_PORT_FTP_ROOT"
# meta:inventory.config_files="/etc/nftban/ports.d/*.conf,/etc/nftban/conf.d/panels/*/main.conf,/etc/pure-ftpd.conf,/etc/proftpd.conf,/etc/vsftpd.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================

set -Eeuo pipefail

NFTBAN_PORT_FULL="${NFTBAN_PORT_FULL:-0}"
_PV_RANGE_MIN=10          # so many allowed ports in a row are shown as one range

declare -gA _PV_ETC=()    # port_proto -> name in /etc/services
declare -g  _PV_ETC_READ=0
declare -gA _PV_ORIGIN=() # port_proto -> SYSTEM ADMIN DIRECTADMIN ... (a space between)
declare -ga _PV_FTP=()    # "min max server"
declare -ga _PV_RANGES=() # "from to proto count listening purpose|firewall|origin"
declare -gA _PV_IN_RANGE=() _PV_GROUP=() _PV_CNT=()
declare -ga _PV_KEYS=()
declare -gA _PV_SEEN_STATE=()

# Name | processes that prove it. A process that is not in the list does not get the name.
declare -gA _PV_KNOWN=(
    [20_tcp]="FTP data|" [21_tcp]="FTP|pure-ftpd proftpd vsftpd xinetd" [22_tcp]="SSH|sshd systemd"
    [25_tcp]="SMTP|exim exim4 master postfix sendmail" [465_tcp]="SMTPS|exim exim4 master postfix sendmail"
    [587_tcp]="Submission|exim exim4 master postfix sendmail"
    [53_tcp]="DNS|named systemd-resolve dnsmasq unbound pdns_server coredns" [53_udp]="DNS|named systemd-resolve dnsmasq unbound pdns_server coredns"
    [68_udp]="DHCP client|systemd-network NetworkManager dhclient dhcpcd"
    [80_tcp]="HTTP|nginx apache2 httpd litespeed openlitespeed lshttpd caddy haproxy" [443_tcp]="HTTPS|nginx apache2 httpd litespeed openlitespeed lshttpd caddy haproxy"
    [443_udp]="HTTPS (QUIC)|nginx litespeed openlitespeed lshttpd caddy haproxy"
    [106_tcp]="Poppassd|xinetd poppassd" [110_tcp]="POP3|dovecot pop3-login" [995_tcp]="POP3S|dovecot pop3-login"
    [143_tcp]="IMAP|dovecot imap-login" [993_tcp]="IMAPS|dovecot imap-login" [4190_tcp]="Sieve|dovecot managesieve-log managesieve-login"
    [123_udp]="NTP|ntpd chronyd systemd-timesyn" [161_udp]="SNMP|snmpd" [323_udp]="Chrony|chronyd" [953_tcp]="DNS control|named"
    [2082_tcp]="cPanel|cpsrvd" [2083_tcp]="cPanel HTTPS|cpsrvd" [2086_tcp]="WHM|cpsrvd" [2087_tcp]="WHM HTTPS|cpsrvd"
    [2095_tcp]="Webmail|cpsrvd" [2096_tcp]="Webmail HTTPS|cpsrvd" [2222_tcp]="DirectAdmin|directadmin"
    [3306_tcp]="MySQL|mysqld mariadbd" [33060_tcp]="MySQL X|mysqld" [5432_tcp]="PostgreSQL|postgres postmaster" [6379_tcp]="Redis|redis-server valkey-server"
    [8443_tcp]="Plesk HTTPS|sw-cp-server sw-cp-serverd" [8880_tcp]="Plesk HTTP|sw-cp-server sw-cp-serverd" [8447_tcp]="Plesk Installer|autoinstaller sw-cp-server"
    [9090_tcp]="Prometheus|prometheus" [9100_tcp]="Node exporter|node_exporter prometheus-node" [10050_tcp]="Zabbix agent|zabbix_agent2 zabbix_agentd" [10051_tcp]="Zabbix server|zabbix_server zabbix_proxy"
    [11234_tcp]="Imunify360|imunify360-agen" [27017_tcp]="MongoDB|mongod" [853_tcp]="DNS over TLS|named unbound"
    [5355_tcp]="LLMNR|systemd-resolve" [5355_udp]="LLMNR|systemd-resolve"
)
# A process on another port: the name of the program, not of a protocol.
declare -gA _PV_PROC=(
    [nftband]="NFTBan" [sshd]="SSH" [docker-proxy]="Docker port" [rootlessport]="Podman port" [rootlessport-ch]="Podman port" [conmon]="Podman port"
    [pasta]="Podman port" [pasta.avx2]="Podman port" [slirp4netns]="Podman port" [containerd]="containerd" [dockerd]="Docker" [node]="Node.js app"
    [python3]="Python app" [java]="Java app" [php-fpm]="PHP-FPM" [nginx]="nginx" [apache2]="Apache" [httpd]="Apache" [litespeed]="LiteSpeed" [named]="BIND"
    [rspamd]="Rspamd" [mysqld]="MySQL" [mariadbd]="MariaDB" [postgres]="PostgreSQL" [redis-server]="Redis" [master]="Postfix" [exim]="Exim" [dovecot]="Dovecot"
    [prometheus-node]="Node exporter" [node_exporter]="Node exporter" [psa-pc-remote]="Plesk service" [sw-cp-serverd]="Plesk" [directadmin]="DirectAdmin" [memcached]="Memcached"
)

# _pv_etc_name <port> <proto>: _PV_REPLY = name in /etc/services, "" = none. The file is read once.
_pv_etc_name() {
    local n p _r
    if [[ $_PV_ETC_READ -eq 0 ]]; then
        _PV_ETC_READ=1
        if [[ -r /etc/services ]]; then
            while IFS=$' \t' read -r n p _r; do
                [[ "$n" == "#"* || "$p" != */* ]] && continue
                p="${p%%/*}_${p#*/}"
                [[ -n "${_PV_ETC[$p]:-}" ]] || _PV_ETC[$p]="$n"
            done < /etc/services
        fi
    fi
    _PV_REPLY="${_PV_ETC["$1_$2"]:-}"
}

# --- origin -------------------------------------------------------------------------------------
_pv_origin_add() { # <port> <proto> <origin>
    local k="$1_$2"
    [[ " ${_PV_ORIGIN[$k]:-} " == *" $3 "* ]] || _PV_ORIGIN[$k]="${_PV_ORIGIN[$k]:+${_PV_ORIGIN[$k]} }$3"
}

# _pv_origin_list <text "22,80,35000-35999"> <proto> <origin>
_pv_origin_list() {
    local t i
    local -a l=()
    IFS=', ' read -r -a l <<<"$1"
    for t in "${l[@]}"; do
        [[ "$t" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]] || continue
        for (( i=10#${BASH_REMATCH[1]}; i<=10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}} && i<=65535; i++ )); do _pv_origin_add "$i" "$2" "$3"; done
    done
}

# Which configuration lists each inbound port. The files are read as text, never run: what they are
# for the firewall load is in internal/ports (ports.d, enabled panels, the web port floor).
_pv_load_origins() {
    local d="${NFTBAN_CONFIG_DIR:-/etc/nftban}" f line o p r v pn up floor="80,443" fo="SYSTEM"
    _PV_ORIGIN=()
    for f in "$d"/ports.d/*.conf; do
        [[ -r "$f" ]] || continue
        case "${f##*/}" in
            00-ssh.conf|02-essential.conf) o=SYSTEM ;;      # written by NFTBan from what it detects
            01-panel.conf) o="${NFTBAN_DETECTED_PANEL:-none}"; o="${o^^}"; [[ "$o" != NONE ]] || o=PANEL ;;
            *) o=ADMIN ;;
        esac
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"; line="${line%%=*}"
            [[ "$line" =~ ^[[:space:]]*([0-9]{1,5})[/|]([A-Za-z]+)([/|]([A-Za-z]+))?[[:space:]]*$ ]] || continue
            p="${BASH_REMATCH[1]}"; r="${BASH_REMATCH[2],,}"; v="${BASH_REMATCH[4]:-I}"
            [[ "${v^^}" != O && "${v^^}" != OUT && "${v^^}" != OUTPUT ]] || continue
            [[ "$r" != @(t|tcp|b|both) ]] || _pv_origin_add "$p" tcp "$o"
            [[ "$r" != @(u|udp|b|both) ]] || _pv_origin_add "$p" udp "$o"
        done < "$f"
    done
    f="${NFTBAN_PANEL_STATE_FILE:-/var/lib/nftban/panels/enabled.conf}"
    if [[ -r "$f" ]]; then
        while IFS='=' read -r pn v || [[ -n "$pn" ]]; do
            pn="${pn//[[:space:]]/}"; v="${v//[[:space:]]/}"
            [[ "$pn" =~ ^[a-z0-9]+$ && "${v,,}" == enabled && -r "$d/conf.d/panels/$pn/main.conf" ]] || continue
            up="${pn^^}"
            while IFS= read -r line; do
                if [[ "$line" =~ ^[[:space:]]*NFTBAN_${up}_(TCP|UDP)_IN=[\"\']?([0-9][0-9,\ -]*) ]]; then
                    r="${BASH_REMATCH[1],,}"; _pv_origin_list "${BASH_REMATCH[2]}" "$r" "$up"
                fi
            done < "$d/conf.d/panels/$pn/main.conf"
        done < "$f"
    fi
    for f in "$d/nftban.conf" "$d/nftban.conf.local"; do
        [[ -r "$f" ]] || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*NFTBAN_BASELINE_TCP_IN=[\"\']?([^\"\'#]*) ]] && { floor="${BASH_REMATCH[1]}"; fo=ADMIN; }
        done < "$f"
    done
    _pv_origin_list "$floor" tcp "$fo"
    # Published by a DNAT rule: the bridge or the table names the program.
    for p in "${!NFTBAN_PORT_DNAT[@]}"; do
        o=""
        case "${NFTBAN_PORT_DNAT_BY[$p]:-}" in
            *netavark*|*podman*) o=PODMAN ;;
            *docker*|*" br-"*) o=DOCKER ;;
        esac
        [[ -z "$o" ]] || _pv_origin_add "${p%%_*}" "${p##*_}" "$o"
    done
}

# --- passive FTP --------------------------------------------------------------------------------
# The passive port range that the FTP server has in its own configuration. Text only.
_pv_load_ftp_ranges() {
    local r="${NFTBAN_PORT_FTP_ROOT:-}/etc" f line a="" b=""
    _PV_FTP=()
    for f in "$r/pure-ftpd.conf" "$r/pure-ftpd/pure-ftpd.conf" "$r/pure-ftpd/conf/PassivePortRange"; do
        [[ -r "$f" ]] || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*(PassivePortRange[[:space:]]+)?([0-9]{4,5})[[:space:]]+([0-9]{4,5})[[:space:]]*$ ]] && _pv_ftp_add "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" Pure-FTPd
        done < "$f"
    done
    for f in "$r/proftpd.conf" "$r/proftpd/proftpd.conf" "$r"/proftpd.d/*.conf "$r"/proftpd/conf.d/*.conf; do
        [[ -r "$f" ]] || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*PassivePorts[[:space:]]+([0-9]{4,5})[[:space:]]+([0-9]{4,5}) ]] && _pv_ftp_add "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" ProFTPD
        done < "$f"
    done
    for f in "$r/vsftpd.conf" "$r/vsftpd/vsftpd.conf"; do
        [[ -r "$f" ]] || continue
        a=""; b=""
        while IFS= read -r line; do
            [[ "$line" =~ ^pasv_min_port=([0-9]{4,5}) ]] && a="${BASH_REMATCH[1]}"
            [[ "$line" =~ ^pasv_max_port=([0-9]{4,5}) ]] && b="${BASH_REMATCH[1]}"
        done < "$f"
        [[ -z "$a" || -z "$b" ]] || _pv_ftp_add "$a" "$b" vsftpd
    done
    return 0
}
_pv_ftp_add() {
    local e="$1 $2 $3" x
    (( 10#$1 <= 10#$2 && 10#$2 <= 65535 )) || return 0
    for x in "${_PV_FTP[@]}"; do [[ "$x" != "$e" ]] || return 0; done
    _PV_FTP+=("$e")
}

# --- one port -----------------------------------------------------------------------------------
# _pv_binds <port> <proto>: _PV_BIND LOCAL|NETWORK|MIXED|NONE|UNVERIFIED, _PV_WHERE short text,
# _PV_ADDRS every address.
_pv_binds() {
    local a lo=0 net=0 any=0 a4=0 a6=0 n4=0 n6=0 t=""
    _PV_ADDRS="${NFTBAN_PORT_BINDS["$1_$2"]:-}"
    [[ -n "$_PV_ADDRS" ]] || _PV_ADDRS="${NFTBAN_PORT_BIND_ADDR["$2_$1_ipv4"]:-} ${NFTBAN_PORT_BIND_ADDR["$2_$1_ipv6"]:-}"
    local -a l=()
    if [[ -z "${_PV_ADDRS// /}" ]]; then # no listener: most ports of a range
        _PV_BIND=NONE; _PV_WHERE="-"; _PV_ADDRS=""
        [[ "$NFTBAN_PORT_LISTEN_STATE" != unreadable ]] || _PV_BIND=UNVERIFIED
        return 0
    fi
    IFS=' ' read -r -a l <<<"$_PV_ADDRS"
    for a in "${l[@]}"; do
        if nftban_port_is_loopback "$a"; then lo=1; continue; fi
        net=1
        case "$a" in
            '*') any=1 ;; 0.0.0.0) a4=1 ;; ::) a6=1 ;; *:*) n6=$((n6 + 1)) ;; *) n4=$((n4 + 1)) ;;
        esac
    done
    if (( lo && net )); then _PV_BIND=MIXED; elif (( net )); then _PV_BIND=NETWORK; elif (( lo )); then _PV_BIND=LOCAL
    elif [[ "$NFTBAN_PORT_LISTEN_STATE" == unreadable ]]; then _PV_BIND=UNVERIFIED; else _PV_BIND=NONE; fi
    if (( any || (a4 && a6) )); then t="all addresses"
    else
        (( ! a4 )) || t="all IPv4"
        (( ! a6 )) || t="${t:+$t, }all IPv6"
        (( ! n4 )) || t="${t:+$t, }$n4 IPv4"
        (( ! n6 )) || t="${t:+$t, }$n6 IPv6"
    fi
    if (( lo && net )); then t="$t, lo"; elif (( lo )); then t="loopback"; fi
    _PV_WHERE="${t:--}"
}

# _pv_identity <port> <proto>: _PV_SVC name, _PV_BY "port+process" | process | "port number" | -,
# _PV_PROCESS the process of the widest address, with +N when others listen too.
_pv_identity() {
    local k="$1_$2" name="" procs="" p="" n=0 x
    x="${NFTBAN_PORT_LISTEN_MAP["$2_$1_ipv4"]:-}"
    if [[ -z "$x" ]] || { nftban_port_is_loopback "${NFTBAN_PORT_BIND_ADDR["$2_$1_ipv4"]:-}" && [[ -n "${NFTBAN_PORT_LISTEN_MAP["$2_$1_ipv6"]:-}" ]] && ! nftban_port_is_loopback "${NFTBAN_PORT_BIND_ADDR["$2_$1_ipv6"]:-}"; }; then
        x="${NFTBAN_PORT_LISTEN_MAP["$2_$1_ipv6"]:-$x}"
    fi
    p="${x%:*}"; [[ "$p" =~ ^[0-9]*$ ]] && p=""
    _PV_PROC_NAME="$p"
    local -a pl=(); IFS='|' read -r -a pl <<<"${NFTBAN_PORT_PROCS[$k]:-}"
    for x in "${pl[@]}"; do [[ -z "$x" || "$x" == "$p" ]] || n=$((n + 1)); done
    _PV_PROCESS="${p:0:14}"; [[ $n -eq 0 ]] || _PV_PROCESS="${p:0:12} +$n"
    if [[ -n "${_PV_KNOWN[$k]:-}" ]]; then name="${_PV_KNOWN[$k]%%|*}"; procs=" ${_PV_KNOWN[$k]#*|} "; fi
    if [[ -n "$p" ]]; then
        if [[ -n "$name" && "$procs" == *" $p "* ]]; then _PV_SVC="$name"; _PV_BY="port+process"
        else _PV_SVC="${_PV_PROC[$p]:-$p}"; _PV_BY="process"; fi
        # systemd holds the socket for another program: the name comes from the port alone.
        if [[ "$p" == systemd ]]; then _PV_SVC="${name:+($name)}"; _PV_SVC="${_PV_SVC:-systemd socket}"; [[ "$_PV_SVC" != \(* ]] || _PV_BY="port number"; fi
        return 0
    fi
    if [[ -z "$name" ]]; then _pv_etc_name "$1" "$2"; name="$_PV_REPLY"; fi
    if [[ -n "$name" ]]; then _PV_SVC="($name)"; _PV_BY="port number"; else _PV_SVC="-"; _PV_BY="-"; fi
    if [[ "$_PV_BIND" == @(NONE|UNVERIFIED) ]]; then _PV_PROCESS="-"; else _PV_PROCESS="not shown"; fi
}

# _pv_state <port> <proto>: the group of the entry and the words of its row. Needs _pv_binds.
_pv_state() {
    # No listener and no DNAT: the answer depends only on the rules, so it is worked out once.
    local sig=""
    if [[ "$_PV_BIND" == @(NONE|UNVERIFIED) && -z "${NFTBAN_PORT_DNAT["$1_$2"]:-}${NFTBAN_PORT_GRANTS["$1_$2"]:-}" ]]; then
        sig="$_PV_BIND|${NFTBAN_PORT_NFT_GENERIC["$1_$2_input"]-}|${NFTBAN_PORT_NFT_RULES["$1_$2_input_ipv4"]-}|${NFTBAN_PORT_NFT_RULES["$1_$2_input_ipv6"]-}"
        if [[ -n "${_PV_SEEN_STATE[$sig]:-}" ]]; then
            local s="${_PV_SEEN_STATE[$sig]}"
            _PE_EXP="${s%%|*}"; s="${s#*|}"; _PE_FW="${s%%|*}"; s="${s#*|}"; _PE_ICON="${s%%|*}"; s="${s#*|}"
            _PE_DET="${s%%|*}"; s="${s#*|}"; _PV_FW="${s%%|*}"; s="${s#*|}"; _PV_GRP="${s%%|*}"; _PV_ST="${s#*|}"
            return 0
        fi
    fi
    _pv_state_new "$1" "$2"
    [[ -z "$sig" ]] || _PV_SEEN_STATE[$sig]="$_PE_EXP|$_PE_FW|$_PE_ICON|$_PE_DET|$_PV_FW|$_PV_GRP|$_PV_ST"
}

_pv_state_new() {
    _nftban_port_exposure "$1" "$2"
    _PV_FW="$_PE_FW"; [[ "$_PV_FW" != NO-RULE ]] || { _PV_FW="NO RULE"; [[ "$_PV_BIND" == LOCAL ]] || _PV_FW=BLOCKED; }
    [[ "$_PV_FW" != BLOCKED || -z "${NFTBAN_PORT_GRANTS["$1_$2"]:-}" ]] || _PV_FW="PER-IP"
    if [[ -n "${NFTBAN_PORT_DNAT["$1_$2"]:-}" ]]; then
        case "$_PE_EXP" in
            EXPOSED) _PV_GRP=published; _PV_ST=PUBLISHED ;;
            BLOCKED) _PV_GRP=filtered; _PV_ST=FILTERED ;;
            *)       _PV_GRP=unknown; _PV_ST=UNKNOWN ;;
        esac
        [[ "$_PV_BIND" != NONE ]] || { _PV_BIND=FORWARD; _PV_WHERE="container"; }
        return 0
    fi
    case "$_PE_EXP" in
        EXPOSED)     _PV_GRP=service;  _PV_ST=LISTENING ;;
        INTERNAL)    _PV_GRP=local;    _PV_ST="LOCAL ONLY" ;;
        BLOCKED|MISCONFIG) _PV_GRP=filtered; _PV_ST=FILTERED ;;
        UNUSED-RULE) _PV_GRP=idle;     _PV_ST="NO LISTENER" ;;
        NOT-RUNNING) _PV_GRP=closed;   _PV_ST=CLOSED ;;
        *)           _PV_GRP=unknown;  _PV_ST=UNKNOWN ;;
    esac
}

# --- all ports ----------------------------------------------------------------------------------
# Puts every inbound port/protocol entry into one group. Fills _PV_KEYS, _PV_GROUP, _PV_CNT, _PV_RANGES.
_pv_classify() {
    local k p r x a b n l pur fw o f from to
    local -A all=()
    local -a run=() e=()
    _PV_KEYS=(); _PV_GROUP=(); _PV_CNT=([service]=0 [published]=0 [filtered]=0 [local]=0 [range]=0 [idle]=0 [closed]=0 [unknown]=0 [total]=0 [hidden]=0)
    _PV_RANGES=(); _PV_IN_RANGE=(); _PV_SEEN_STATE=()
    for k in "${!NFTBAN_PORT_LISTEN_MAP[@]}"; do x="${k#*_}"; all["${x%%_*}_${k%%_*}"]=1; done
    for k in "${!NFTBAN_PORT_NFT_GENERIC[@]}"; do [[ "$k" != *_input ]] || all["${k%_input}"]=1; done
    for k in "${!NFTBAN_PORT_NFT_RULES[@]}"; do [[ "$k" != *_input_* ]] || all["${k%_input_*}"]=1; done
    for k in "${!NFTBAN_PORT_DNAT[@]}"; do all["$k"]=1; done
    if [[ -n "${NFTBAN_PORT_FILTER_PORTS:-}" ]]; then
        for k in "${!all[@]}"; do [[ ",${NFTBAN_PORT_FILTER_PORTS//[[:space:]]/}," == *",${k%%_*},"* ]] || unset "all[$k]"; done
    fi
    (( ${#all[@]} > 0 )) || return 0
    if (( ${#all[@]} > 3000 )) && [[ -t 2 ]]; then echo "Working on ${#all[@]} port entries, this takes some seconds ..." >&2; fi
    mapfile -t _PV_KEYS < <(printf '%s\n' "${!all[@]}" | LC_ALL=C sort -t_ -k1,1n -k2,2)
    for k in "${_PV_KEYS[@]}"; do
        p="${k%%_*}"; r="${k##*_}"
        _pv_binds "$p" "$r"; _pv_state "$p" "$r"
        _PV_GROUP[$k]="$_PV_GRP"
        [[ "$_PE_FW" == ALLOWED && "$_PV_GRP" != @(published|unknown) ]] && run+=("$r $p")
    done
    # Runs of allowed ports, per protocol. A last entry that fits nowhere ends the last run.
    a=""; b=""; r=""
    while IFS=' ' read -r x p; do
        if [[ "$x" == "$r" && -n "$b" && "$p" -eq $((b + 1)) ]]; then b="$p"; continue; fi
        if [[ -n "$a" ]] && (( b - a + 1 >= _PV_RANGE_MIN )); then e+=("$a $b $r"); fi
        r="$x"; a="$p"; b="$p"
    done < <( (( ${#run[@]} == 0 )) || printf '%s\n' "${run[@]}" | LC_ALL=C sort -k1,1 -k2,2n; echo "end 0")
    for x in "${e[@]}"; do
        IFS=' ' read -r a b r <<<"$x"
        l=0
        for (( n=a; n<=b; n++ )); do
            _PV_IN_RANGE["$n""_$r"]=1
            if [[ "${_PV_GROUP["$n""_$r"]}" == idle ]]; then _PV_GROUP["$n""_$r"]=range; else l=$((l + 1)); fi
        done
        pur="not known"
        if [[ "$r" == tcp ]]; then for f in "${_PV_FTP[@]}"; do
            IFS=' ' read -r from to o <<<"$f"
            if (( a <= to && b >= from )); then pur="Passive FTP"; [[ "$NFTBAN_PORT_WIDE" != 1 ]] || pur+=" ($o)"; fi
        done; fi
        _PV_RANGES+=("$a $b $r $((b - a + 1)) $l $pur|ALLOWED|${_PV_ORIGIN["$a""_$r"]:-UNKNOWN}")
    done
    # The FTP server wants a range that the firewall does not allow, or allows in part.
    [[ -n "${NFTBAN_PORT_FILTER_PORTS:-}" || "$NFTBAN_PORT_RULESET_STATE" != read ]] || for f in "${_PV_FTP[@]}"; do
        IFS=' ' read -r from to o <<<"$f"; n=0
        for (( x=10#$from; x<=10#$to; x++ )); do
            [[ "${NFTBAN_PORT_NFT_GENERIC["$x""_tcp_input"]:-}" != accept ]] || n=$((n + 1))
        done
        x=$((10#$to - 10#$from + 1))
        [[ $n -ne $x ]] || continue
        fw="NOT ALLOWED"; [[ $n -eq 0 ]] || fw="$n of $x"
        pur="Passive FTP"; [[ "$NFTBAN_PORT_WIDE" != 1 ]] || pur+=" ($o)"
        _PV_RANGES+=("$from $to tcp $x 0 $pur|$fw|$o")
    done
    for k in "${_PV_KEYS[@]}"; do
        x="${_PV_GROUP[$k]}"
        _PV_CNT[$x]=$(( _PV_CNT[$x] + 1 )); _PV_CNT[total]=$(( _PV_CNT[total] + 1 ))
    done
}

# --- the screen ---------------------------------------------------------------------------------
_pv_sec() { local l; printf -v l '%*s' "$_PV_W" ""; printf '\n%s\n%s\n' "$1" "${l// /─}"; }

# _pv_wrap <first column> <comma list>: breaks a long list at the width of the screen.
_pv_wrap() {
    local cur="$1" x pad
    local -a l=()
    printf -v pad '%*s' "${#1}" ""
    IFS=',' read -r -a l <<<"$2"
    for x in "${l[@]}"; do
        if (( ${#cur} + ${#x} + 1 > _PV_W )); then printf '%s\n' "$cur"; cur="$pad"; fi
        cur+="$x,"
    done
    printf '%s\n' "${cur%,}"
}

# _pv_list <group> <proto>: _PV_REPLY = the ports of a group, three or more in a row as a-b.
_pv_list() {
    local k p a="" b="" out=""
    for k in "${_PV_KEYS[@]}" "0_$2"; do
        p="${k%%_*}"
        if [[ "$p" != 0 ]]; then
            [[ "${k##*_}" == "$2" && "${_PV_GROUP[$k]}" == "$1" ]] || continue
            if [[ -n "$b" && "$p" -eq $((b + 1)) ]]; then b="$p"; continue; fi
        fi
        if [[ -n "$a" ]]; then
            if (( b - a >= 2 )); then out+="$a-$b,"; elif (( b > a )); then out+="$a,$b,"; else out+="$a,"; fi
        fi
        a="$p"; b="$p"
    done
    _PV_REPLY="${out%,}"
}

_pv_row() { # port proto service process firewall bind status origin by where
    local c="" z="" s="$7"
    [[ -t 1 && -z "${NO_COLOR:-}" ]] && case "$s" in UNKNOWN) c="${C_YELLOW:-}" ;; LISTENING|PUBLISHED) c="${C_GREEN:-}" ;; esac
    [[ -z "$c" ]] || z="${C_RESET:-}"
    if [[ "$NFTBAN_PORT_WIDE" == 1 ]]; then
        printf '%-7s%-6s%-14s%-16s%-9s%-11s%b%-12s%b%-14s%-13s%s\n' "$1" "$2" "${3:0:13}" "${4:0:15}" "$5" "$6" "$c" "$s" "$z" "$8" "$9" "${10}"
    else
        printf '%-7s%-6s%-16s%-17s%-10s%-11s%b%s%b\n' "$1" "$2" "${3:0:15}" "${4:0:16}" "$5" "$6" "$c" "$s" "$z"
    fi
}

_pv_origin_short() { # <port_proto>: first origin, +N for more; "-" without an allow rule
    local -a o=()
    IFS=' ' read -r -a o <<<"${_PV_ORIGIN[$1]:-}"
    if [[ "$_PV_FW" != ALLOWED && -z "${NFTBAN_PORT_DNAT[$1]:-}" ]]; then _PV_REPLY="-"
    elif (( ${#o[@]} == 0 )); then _PV_REPLY=UNKNOWN
    elif (( ${#o[@]} == 1 )); then _PV_REPLY="${o[0]}"
    else _PV_REPLY="${o[0]}+$(( ${#o[@]} - 1 ))"; fi
}

_pv_screen_init() {
    local w="${NFTBAN_PORT_WIDTH:-}"
    if [[ -z "$w" ]]; then
        w=80
        if [[ -t 1 ]]; then w=$(stty size 2>/dev/null </dev/tty) || w="0 80"; w="${w##* }"; fi
    fi
    NFTBAN_PORT_WIDE=0; _PV_W=80
    if [[ "$w" =~ ^[0-9]+$ ]] && (( w >= 120 )) || [[ "$NFTBAN_PORT_FULL" == 1 ]]; then NFTBAN_PORT_WIDE=1; _PV_W=120; fi
}

# The overview, the inbound table, the ranges and the ports without a listener.
nftban_port_render_section_exposure() {
    local k p r o x t shown=0 full="$NFTBAN_PORT_FULL"
    local -A row_notes=()
    _pv_screen_init; _pv_load_origins; _pv_load_ftp_ranges; _pv_classify
    _pv_overview
    _pv_sec "INBOUND SERVICES"
    _pv_row PORT PROTO SERVICE PROCESS FIREWALL BIND STATUS ORIGIN "KNOWN FROM" "LISTENS ON"
    for k in "${_PV_KEYS[@]}"; do
        x="${_PV_GROUP[$k]}"
        if [[ "$x" == @(range|idle|closed) ]]; then
            if (( NFTBAN_PORT_ACTIVE_ONLY )); then _PV_CNT[hidden]=$(( _PV_CNT[hidden] + 1 )); continue; fi
            [[ "$full" == 1 ]] || continue
        fi
        p="${k%%_*}"; r="${k##*_}"
        _pv_binds "$p" "$r"; _pv_state "$p" "$r"; _pv_identity "$p" "$r"; _pv_origin_short "$k"; o="$_PV_REPLY"
        x="$_PV_BIND"; [[ "$x" != NONE ]] || x="-"
        _pv_row "$p" "${r^^}" "$_PV_SVC" "$_PV_PROCESS" "$_PV_FW" "$x" "$_PV_ST" "$o" "$_PV_BY" "$_PV_WHERE"
        shown=$((shown + 1))
        if [[ "$full" == 1 ]]; then
            t="${_PV_ADDRS# }"; [[ "${t% }" != *" "* ]] || printf '%13saddresses: %s\n' "" "${t// /, }"
            [[ "${_PV_ORIGIN[$k]:-}" != *" "* || "$o" == - ]] || printf '%13sorigins: %s\n' "" "${_PV_ORIGIN[$k]// /, }"
        fi
        [[ "$_PV_FW" != PER-IP ]] || row_notes["open only for the addresses under PER-IP ACCESS RULES"]+="${row_notes["open only for the addresses under PER-IP ACCESS RULES"]:+, }$p/$r"
        if [[ "$_PV_GRP" == @(unknown|published) || -n "${NFTBAN_PORT_DNAT[$k]:-}" || "$_PE_EXP" == MISCONFIG ]]; then
            row_notes["$_PE_DET"]="${row_notes["$_PE_DET"]:+${row_notes["$_PE_DET"]}, }$p/$r"
        fi
    done
    [[ $shown -gt 0 ]] || echo "No port to show."
    for x in "${!row_notes[@]}"; do printf '%s: %s\n' "${row_notes[$x]}" "$x"; done | fold -s -w "$_PV_W"
    # UX-13d (v1.241): a rebuild re-applies only ports that are already configured; it never opens
    # a port nobody configured, so it is not the fix for a filtered listener.
    if (( _PV_CNT[filtered] > 0 )); then
        echo "FILTERED: ${_PV_CNT[filtered]}. If that is intended, nothing to do."
        echo "If not, open it (as root): nftban port add <port> <tcp|udp|both> in"
    fi
    (( ! NFTBAN_PORT_ACTIVE_ONLY )) || { echo "Hidden: ${_PV_CNT[hidden]} (no listener; --active)"; return 0; }
    _pv_ranges_section
    [[ "$full" != 1 ]] || return 0
    _pv_sec "ALLOWED, NO LISTENER NOW"
    x=0
    for r in tcp udp; do _pv_list idle "$r"; [[ -z "$_PV_REPLY" ]] || { _pv_wrap "${r^^}     " "$_PV_REPLY"; x=1; }; done
    [[ $x -eq 1 ]] || echo "None."
    (( _PV_CNT[closed] == 0 )) || { _pv_sec "BLOCKED BY A RULE, NO LISTENER"; for r in tcp udp; do _pv_list closed "$r"; [[ -z "$_PV_REPLY" ]] || _pv_wrap "${r^^}     " "$_PV_REPLY"; done; }
}

_pv_overview() {
    local x l
    _pv_sec "PORT OVERVIEW"
    x="read from the running firewall"; [[ "$NFTBAN_PORT_RULESET_STATE" == read ]] || x="UNKNOWN, could not be read"
    printf '%-20s%s\n' "Firewall rules" "$x"
    case "$NFTBAN_PORT_LISTEN_STATE" in unreadable) printf '%-20s%s\n' "Listening sockets" "UNVERIFIED, could not be read" ;; esac
    [[ -z "${NFTBAN_PORT_FILTER_PORTS:-}" ]] || printf '%-20s%s\n' "Only these ports" "$NFTBAN_PORT_FILTER_PORTS"
    echo "Inbound entries     (one entry is a port with its protocol)"
    while IFS='|' read -r x l; do
        [[ "$x" == @(published|closed|unknown) && "${_PV_CNT[$x]}" -eq 0 ]] || printf '  %-28s%6s\n' "$l" "${_PV_CNT[$x]}"
    done <<'EOF'
service|listening and allowed
published|published by a container
filtered|filtered
local|local only
range|in a port range, no listener
idle|allowed, no listener
closed|blocked, no listener
unknown|UNKNOWN
total|total
EOF
    printf '%-20s%s\n' "External check" "NOT VERIFIED (this report looks from inside the server)"
}

_pv_ranges_section() {
    local x a b r n l pur fw o bad=""
    _pv_sec "CONFIGURED PORT RANGES"
    if (( ${#_PV_RANGES[@]} == 0 )); then echo "None."; return 0; fi
    if [[ "$NFTBAN_PORT_WIDE" == 1 ]]; then printf '%-15s%-7s%-24s%-9s%-12s%-15s%s\n' RANGE PROTO PURPOSE PORTS LISTENING FIREWALL ORIGIN
    else printf '%-15s%-7s%-14s%-9s%-12s%s\n' RANGE PROTO PURPOSE PORTS LISTENING FIREWALL; fi
    for x in "${_PV_RANGES[@]}"; do
        IFS=' ' read -r a b r n l pur <<<"${x%%|*}"; fw="${x#*|}"; o="${fw#*|}"; fw="${fw%%|*}"
        [[ "$fw" == ALLOWED ]] || { bad=1; o="${o}-config"; }
        if [[ "$NFTBAN_PORT_WIDE" == 1 ]]; then printf '%-15s%-7s%-24s%-9s%-12s%-15s%s\n' "$a-$b" "${r^^}" "$pur" "$n" "$l" "$fw" "${o// /, }"
        else printf '%-15s%-7s%-14s%-9s%-12s%s\n' "$a-$b" "${r^^}" "$pur" "$n" "$l" "$fw"; fi
    done
    [[ "${_PV_RANGES[*]}" != *"Passive FTP"*"|ALLOWED"* ]] || echo "FTP opens these ports for each transfer. No listener now is normal."
    [[ -z "$bad" ]] || printf '%s\n' "The FTP server uses a range that the firewall does not fully allow. Passive" "transfers can fail. NFTBan opened nothing."
}

# Outbound policy, grants, exports and the words, short. --outbound and --full have the long form.
_pv_rest() {
    local f="${NFTBAN_CONFIG_DIR:-/etc/nftban}/access.d/port_allow.conf" l n=0 ex=""
    _pv_sec "OUTBOUND POLICY"
    _nftban_port_egress_read
    printf 'Mode    %-13sIPv4  %-11sIPv6  %s\n' "${_PG_MODE^^}" "${_PG_V4^^}" "${_PG_V6^^}"
    _pv_wrap "TCP     " "${_PG_TCP:-none}"; _pv_wrap "UDP     " "${_PG_UDP:-none}"
    case "$_PG_MODE" in
        Learning) echo "The listed ports are counted, not enforced. Audit: nftban egress audit" ;;
        Enforced) echo "Only the listed ports are allowed." ;;
        Partial)  echo "IPv4 and IPv6 have different policies." ;;
        *)        echo "The nftban output chain could not be read: no outbound verdict is given." ;;
    esac
    _pv_sec "PER-IP ACCESS RULES"
    if [[ -r "$f" ]]; then
        while IFS='|' read -r p a r t c d; do
            [[ "$p" =~ ^[0-9]+$ ]] || continue
            [[ $n -gt 0 ]] || printf '%-7s%-6s%-42s%s\n' PORT PROTO "FROM ADDRESS" COMMENT
            printf '%-7s%-6s%-42s%s\n' "$p" "${r^^}" "$a" "${c:0:$((_PV_W - 55))}"; n=$((n + 1))
        done < "$f"
    fi
    _pv_kernel_grants; n=$((n + _PV_KG))
    [[ $n -gt 0 ]] || echo "None. Add one: nftban port allow add <port> from <ip>"
    _pv_sec "EXPORTS"
    while IFS= read -r l; do
        [[ "$l" =~ ^[[:space:]]+(Prometheus|Zabbix|Portal):[^A-Za-z]*(.*)$ ]] && ex+="${BASH_REMATCH[1]}: ${BASH_REMATCH[2]}"$'\n'
    done < <(nftban_port_render_active_exports)
    printf '%s' "$ex" | fold -s -w "$_PV_W"
}

# Grants that the running firewall has and the file does not. _PV_KG = how many.
_pv_kernel_grants() {
    local f="${NFTBAN_CONFIG_DIR:-/etc/nftban}/access.d/port_allow.conf" p a r _x k have="|"
    local -a l=()
    _PV_KG=0
    if [[ -r "$f" ]]; then
        while IFS='|' read -r p a r _x; do
            [[ "$p" =~ ^[0-9]+$ ]] || continue
            [[ "${r,,}" == udp ]] || have+="${p}_tcp ${a%/32}|"
            [[ "${r,,}" == tcp ]] || have+="${p}_udp ${a%/32}|"
        done < "$f"
    fi
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        IFS=' ' read -r -a l <<<"${NFTBAN_PORT_GRANTS[$k]}"
        for a in "${l[@]}"; do
            [[ "$have" != *"|$k ${a%/32}|"* ]] || continue
            r="${k##*_}"; _PV_KG=$((_PV_KG + 1))
            printf '%-7s%-6s%-42s%s\n' "${k%%_*}" "${r^^}" "$a" "firewall only, not in file"
        done
    done < <((( ${#NFTBAN_PORT_GRANTS[@]} == 0 )) || printf '%s\n' "${!NFTBAN_PORT_GRANTS[@]}" | LC_ALL=C sort -n)
}

_pv_words() {
    _pv_sec "NOTES"
    while IFS='|' read -r g w t; do
        case "$g" in
            always) ;;
            mixed|name) ;;
            *) (( ${_PV_CNT[$g]:-0} > 0 )) || continue ;;
        esac
        printf '%-12s%s\n' "$w" "$t"
    done <<'EOF'
service|LISTENING|allowed by the firewall, and a process listens on the network
published|PUBLISHED|a container port that the NFTBan forward rules allow
filtered|FILTERED|a process listens on the network, the firewall does not allow it
local|LOCAL ONLY|only programs on this server can connect
local|NO RULE|no allow rule; not needed for loopback
always|MIXED|listens on network addresses and on loopback
always|(name)|taken from the port number only, not from the process
EOF
    [[ "$NFTBAN_PORT_WIDE" != 1 ]] || printf '%-12s%s\n' "ORIGIN" "SYSTEM: NFTBan itself. ADMIN: nftban port add. A panel: its port list. UNKNOWN: in no file. +1: see --full"
    echo ""
    echo "Sources: nft (running firewall), ss (sockets)"
    [[ "$NFTBAN_PORT_FULL" == 1 ]] || echo "Every entry and address: nftban port status --full"
}

_pv_took() { # the time of the whole report
    local t=$(( ${EPOCHREALTIME/[.,]/} - _NFTBAN_PORT_T0 ))
    printf 'Report time: %d.%d s\n' "$(( t / 1000000 ))" "$(( t % 1000000 / 100000 ))"
}
