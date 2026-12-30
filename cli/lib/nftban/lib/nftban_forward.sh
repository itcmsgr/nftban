#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_forward" meta:type="lib" meta:version="1.235.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.235 forwarding policy store (owner D1-D5, 2026-10-06; bans Q1/Q2 2026-10-08). The single source of truth for NFTBan's forwarding allows is /etc/nftban/forward.d/forward.conf, written only by `nftban firewall forward allow|remove|migrate`. Every render projects it into the fwd_* sets of the nftban forward chain (same transaction as the rules, and the boot projection). Records: egress|<ifname>|<comment>|<date>, uplink|<ifname>|<comment>|<date>, publish|<tcp|udp>|<host port>|<4|6>|<addr|prefix|any>|<comment>|<date>, v1.241 S1: route|<4|6>|<in-if|any>|<src>|<out-if|host|any>|<dst>|<tcp|udp|icmp|any>|<ports|any>|<accept|drop>|<comment>|<date>[|<label>] (v1.241 S2: rows with a forward out-interface are projected as one rule each, tagged nftban:fwd:route:<id>[:<label>] with id = r- + 12 hex of the SHA-256 of the tuple key, drop rows before accept rows, before the legacy accepts; out-interface host rows are stored only). A bad line is reported and skipped, never guessed. Discovery never writes here."
# meta:inventory.files="/etc/nftban/forward.d/forward.conf"
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR"
# meta:inventory.config_files="/etc/nftban/forward.d/forward.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root to write the store"
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/nft_writers.sh" || true

# Guard: prevent double-loading. Sets no shell options (sourced into the CLI).
# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${_NFTBAN_FORWARD_LOADED:-}" ]] \
    && declare -F nftban_forward_bypass_scan nftban_forward_published_dnat \
        _nftban_fwd_egress_check _nftban_fwd_route_subnet_check \
        _nftban_fwd_default_route_internal _nftban_fwd_hostzone_wl_overlap >/dev/null && return 0
_NFTBAN_FORWARD_LOADED=1

nftban_forward_store_path() { printf '%s' "${NFTBAN_CONFIG_DIR:-/etc/nftban}/forward.d/forward.conf"; }

_nftban_fwd_load_validation() {
    declare -F nftban_validate_ipv4 >/dev/null 2>&1 && return 0
    # shellcheck source=/dev/null
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/validation.sh" 2>/dev/null || return 1
    declare -F nftban_validate_ipv4 >/dev/null 2>&1
}

_nftban_fwd_valid_ifname() { [[ "$1" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]; }

# _nftban_fwd_valid_source <4|6> <addr|prefix|any>
_nftban_fwd_valid_source() {
    local fam="$1" src="$2" ip prefix
    [[ "$src" == "any" ]] && return 0
    _nftban_fwd_load_validation || return 1
    if [[ "$src" == */* ]]; then
        ip="${src%/*}"; prefix="${src##*/}"
        [[ "$prefix" =~ ^[0-9]{1,3}$ ]] || return 1
        if [[ "$fam" == 4 ]]; then nftban_validate_ipv4 "$ip" && (( prefix <= 32 )); else nftban_validate_ipv6 "$ip" && (( prefix <= 128 )); fi
    else
        if [[ "$fam" == 4 ]]; then nftban_validate_ipv4 "$src"; else nftban_validate_ipv6 "$src"; fi
    fi
}

# _nftban_fwd_valid_ports <spec> : any | N | N-M (N < M) | a comma list of those, at most 16
# items, every port 1-65535, no leading zero.
_nftban_fwd_valid_ports() {
    local spec="$1" item a b n=0
    [[ "$spec" == any ]] && return 0
    [[ "$spec" =~ ^[0-9,-]+$ && "$spec" != *,, && "$spec" != ,* && "$spec" != *, ]] || return 1
    local -a items=()
    IFS=',' read -r -a items <<<"$spec"
    for item in "${items[@]}"; do
        n=$((n + 1))
        if [[ "$item" =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]]; then
            a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
            (( a <= 65535 && b <= 65535 && a < b )) || return 1
        elif [[ "$item" =~ ^[1-9][0-9]{0,4}$ ]]; then
            (( item <= 65535 )) || return 1
        else
            return 1
        fi
    done
    (( n >= 1 && n <= 16 ))
}

# _nftban_fwd_route_check <fields...> : the v1.241 S1 route row (20_ FINAL §2.1). One family
# per row; the tuple is SOURCE IF + SOURCE SUBNET -> DESTINATION -> PROTOCOL -> PORTS -> ACTION.
# Interface names are checked for syntax only: no engine lookup, no bridge-shape rule.
# Prints the refusal reason and returns 1 when the row is refused.
_nftban_fwd_route_check() {
    local -a f=("$@")
    local fam="${f[1]:-}" in="${f[2]:-}" src="${f[3]:-}" out="${f[4]:-}" dst="${f[5]:-}" proto="${f[6]:-}" ports="${f[7]:-}" action="${f[8]:-}"
    [[ ${#f[@]} -ge 9 ]] || { echo "route needs family|in-if|source|out-if|destination|protocol|ports|action"; return 1; }
    [[ ${#f[@]} -le 12 ]] || { echo "route has too many fields"; return 1; }
    [[ "$fam" == 4 || "$fam" == 6 ]] || { echo "family must be 4 or 6"; return 1; }
    [[ "$in" == any ]] || { [[ "$in" != host ]] && _nftban_fwd_valid_ifname "$in"; } || { echo "invalid in-interface '$in' (an interface name or any)"; return 1; }
    [[ "$out" == any || "$out" == host ]] || _nftban_fwd_valid_ifname "$out" || { echo "invalid out-interface '$out' (an interface name, host or any)"; return 1; }
    _nftban_fwd_valid_source "$fam" "$src" || { echo "invalid IPv${fam} source '$src'"; return 1; }
    _nftban_fwd_valid_source "$fam" "$dst" || { echo "invalid IPv${fam} destination '$dst'"; return 1; }
    case "$proto" in tcp|udp|icmp|any) ;; *) echo "protocol must be tcp, udp, icmp or any"; return 1 ;; esac
    _nftban_fwd_valid_ports "$ports" || { echo "invalid ports '$ports' (any, N, N-M or a list of up to 16, ports 1-65535)"; return 1; }
    [[ "$action" == accept || "$action" == drop ]] || { echo "action must be accept or drop"; return 1; }
    [[ -z "${f[11]:-}" ]] || _nftban_fwd_valid_label "${f[11]}" || { echo "invalid label '${f[11]}' (1-24 characters: a-z 0-9 . _ -)"; return 1; }
    # Refusals (20_ FINAL §2.1), each with its reason.
    if [[ "$in" == any && "$out" == any ]]; then
        echo "refused: in-interface and out-interface are both any (that would make this host an open router; name at least one interface)"; return 1
    fi
    # v1.241 row 1288 (owner Option A, 2026-12-16): in = out is a same-bridge row. With
    # br_netfilter (Docker loads it) traffic between ports of one bridge passes the forward hook
    # with iif = oif = the bridge, and the policy drop drops it unless a row allows it. Writing
    # such a row needs a verified Linux bridge (_nftban_fwd_same_if_problem, at allow and render);
    # the record itself is valid.
    if [[ "$in" == any && "$src" != any ]]; then
        echo "refused: a source address needs a named in-interface (a source is trusted only on an interface with the anti-spoof check)"; return 1
    fi
    if [[ "$out" == host && "$dst" != any ]]; then
        echo "refused: with out-interface host the destination must be any (this host's addresses change; the interface selects the traffic)"; return 1
    fi
    if [[ "$out" == host && "$in" == any ]]; then
        echo "refused: out-interface host needs a named in-interface (--in any would be a host-wide input rule; management access is not changed here)"; return 1
    fi
    if [[ "$ports" != any && "$proto" != tcp && "$proto" != udp ]]; then
        echo "refused: ports need protocol tcp or udp"; return 1
    fi
    return 0
}

# nftban_forward_route_key <record> : the identity of a route row = route + the 7 tuple fields
# (family .. ports). Action, comment and date are not part of it: one tuple has one action.
nftban_forward_route_key() {
    local -a f=()
    IFS='|' read -r -a f <<<"$1"
    printf 'route|%s|%s|%s|%s|%s|%s|%s' "${f[1]:-}" "${f[2]:-}" "${f[3]:-}" "${f[4]:-}" "${f[5]:-}" "${f[6]:-}" "${f[7]:-}"
}

# v1.241 rule identity (owner GO 2026-12-15, 20_ FINAL §12). The label is the optional 12th
# field (after the date), so an 11-field S1 row reads as "no label". Metadata only: it is not
# part of the key, the id or the match.
_nftban_fwd_valid_label() { [[ "$1" =~ ^[a-z0-9._-]{1,24}$ ]]; }

# nftban_forward_route_id <record> : r- + the first 12 hex digits of the SHA-256 of the row's key
# (nftban_forward_route_key). Derived, never stored: the same tuple has the same id on every host
# and after any reorder or removal of other rows; the action, label, comment and date do not
# change it. Two rows with one id (the same tuple twice, or a collision) refuse the render.
#   _nftban_fwd_ids_prime computes every id of a store in ONE sha256sum process and caches them
#   by key (content-addressed, so a cached id can never be stale); without it, one process per row.
nftban_forward_route_id() {
    local h key
    local -a f=()
    IFS='|' read -r -a f <<<"$1"
    key="route|${f[1]:-}|${f[2]:-}|${f[3]:-}|${f[4]:-}|${f[5]:-}|${f[6]:-}|${f[7]:-}"
    if declare -p _NFTBAN_FWD_IDCACHE >/dev/null 2>&1 && [[ -n "${_NFTBAN_FWD_IDCACHE[$key]:-}" ]]; then
        printf '%s' "${_NFTBAN_FWD_IDCACHE[$key]}"; return 0
    fi
    h=$(printf '%s' "$key" | sha256sum) || return 1
    [[ "$h" =~ ^[0-9a-f]{12} ]] || return 1
    printf 'r-%s' "${h:0:12}"
}

# _nftban_fwd_ids_prime <recs> : the ids of all route rows in one sha256sum process (one file per
# key in a private temporary directory), cached in _NFTBAN_FWD_IDCACHE[key]. rc 1 when the batch
# cannot run; nftban_forward_route_id then hashes one row at a time (same ids).
_nftban_fwd_ids_prime() {
    local recs="$1" d line key i=0 h p out
    local -a f=() keys=()
    declare -p _NFTBAN_FWD_IDCACHE >/dev/null 2>&1 || declare -gA _NFTBAN_FWD_IDCACHE=()
    while IFS= read -r line; do
        [[ "$line" == route\|* ]] || continue
        IFS='|' read -r -a f <<<"$line"
        key="route|${f[1]:-}|${f[2]:-}|${f[3]:-}|${f[4]:-}|${f[5]:-}|${f[6]:-}|${f[7]:-}"
        [[ -n "${_NFTBAN_FWD_IDCACHE[$key]:-}" ]] || keys+=("$key")
    done <<<"$recs"
    [[ ${#keys[@]} -gt 0 ]] || return 0
    d=$(nftban_mktemp_dir nftban-fwd-id 2>/dev/null) || return 1
    for key in "${keys[@]}"; do
        printf '%s' "$key" > "$d/$i" || { rm -rf "$d"; return 1; }
        i=$((i + 1))
    done
    out=$(sha256sum -- "$d"/*) || { rm -rf "$d"; return 1; }
    rm -rf "$d"
    while IFS=$' \t' read -r h p; do  # explicit: the CLI runs with IFS=$'\n\t'
        p="${p##*/}"
        [[ "$h" =~ ^[0-9a-f]{64}$ && "$p" =~ ^[0-9]+$ && -n "${keys[$p]:-}" ]] || return 1
        _NFTBAN_FWD_IDCACHE["${keys[$p]}"]="r-${h:0:12}"
    done <<<"$out"
    return 0
}

# nftban_forward_route_tag <record> : the nft rule comment, nftban:fwd:route:<id>[:<label>]
# (at most 17 + 14 + 1 + 24 = 56 characters; nft allows 128).
nftban_forward_route_tag() {
    local id lab
    local -a f=()
    id=$(nftban_forward_route_id "$1") || return 1
    IFS='|' read -r -a f <<<"$1"
    lab="${f[11]:-}"
    printf 'nftban:fwd:route:%s%s' "$id" "${lab:+:$lab}"
}

# Route rows per family (20_ FINAL §3.1 cap).
NFTBAN_FWD_ROUTE_CAP=256

# _nftban_fwd_same_if_problem <if> <uplinks...> : a same-interface route row (in = out) is
# only for a Linux bridge (row 1288). Prints the reason and rc 0 when the interface exists and
# is not a bridge, or is a declared uplink; rc 1 when there is no problem. An absent interface
# (Compose down) is no problem: the rule matches by name and matches nothing. The allow path
# additionally requires the bridge to exist (verified when the admin writes the row).
_nftban_fwd_same_if_problem() {
    local ifn="$1" net="${NFTBAN_SYS_CLASS_NET:-/sys/class/net}"; shift
    if _nftban_fwd_member "$ifn" "$@"; then echo "$ifn is a declared uplink (a same-interface row is only for a bridge)"; return 0; fi
    if [[ -e "$net/$ifn" && ! -d "$net/$ifn/bridge" ]]; then echo "$ifn is not a Linux bridge (a same-interface row is only for a bridge)"; return 0; fi
    return 1
}

# nftban_forward_valid_record <line> : 0 valid, 1 invalid (reason on stdout)
nftban_forward_valid_record() {
    local line="$1" kind
    local -a f=()
    IFS='|' read -r -a f <<<"$line"
    kind="${f[0]:-}"
    case "$kind" in
        egress|uplink)
            [[ ${#f[@]} -ge 2 ]] || { echo "missing interface"; return 1; }
            _nftban_fwd_valid_ifname "${f[1]}" || { echo "invalid interface name '${f[1]}'"; return 1; } ;;
        publish)
            [[ ${#f[@]} -ge 5 ]] || { echo "publish needs proto|port|family|source"; return 1; }
            [[ "${f[1]}" == tcp || "${f[1]}" == udp ]] || { echo "protocol must be tcp or udp"; return 1; }
            [[ "${f[2]}" =~ ^[1-9][0-9]{0,4}$ ]] && (( f[2] <= 65535 )) || { echo "invalid port '${f[2]}'"; return 1; }
            [[ "${f[3]}" == 4 || "${f[3]}" == 6 ]] || { echo "family must be 4 or 6"; return 1; }
            _nftban_fwd_valid_source "${f[3]}" "${f[4]}" || { echo "invalid IPv${f[3]} source '${f[4]}'"; return 1; } ;;
        route) _nftban_fwd_route_check "${f[@]}" || return 1 ;;
        hostzone)
            [[ ${#f[@]} -ge 2 ]] || { echo "missing interface"; return 1; }
            [[ ${#f[@]} -le 4 ]] || { echo "hostzone has too many fields"; return 1; }
            [[ "${f[1]}" != any && "${f[1]}" != host ]] && _nftban_fwd_valid_ifname "${f[1]}" \
                || { echo "invalid interface name '${f[1]}'"; return 1; } ;;
        *) echo "unknown record type '${kind}'"; return 1 ;;
    esac
    return 0
}

# nftban_forward_records : valid records on stdout (comments/blank skipped);
# invalid lines reported on stderr and skipped. rc 2 = store present but unreadable.
nftban_forward_records() {
    local store n=0 line why
    store="$(nftban_forward_store_path)"
    [[ -e "$store" ]] || return 0
    [[ -r "$store" ]] || { echo "nftban: forward store unreadable: $store" >&2; return 2; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        [[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue
        if why=$(nftban_forward_valid_record "$line"); then
            printf '%s\n' "$line"
        else
            echo "nftban: $store:$n: invalid record skipped ($why): $line" >&2
        fi
    done < "$store"
    return 0
}

# _nftban_fwd_join <element...> : one `elements = { a, b }` line, or nothing when empty.
_nftban_fwd_join() {
    [[ $# -gt 0 ]] || return 0
    local out="" e
    for e in "$@"; do out="${out:+$out, }$e"; done
    printf '        elements = { %s }' "$out"
}

# _nftban_fwd_member <item> <list...> : rc 0 when the item is one of the list.
_nftban_fwd_member() {
    local x="$1" e; shift
    for e in "$@"; do [[ "$e" == "$x" ]] && return 0; done
    return 1
}

# _nftban_fwd_lines <line...> : the lines joined with newlines, or nothing when empty.
_nftban_fwd_lines() {
    [[ $# -gt 0 ]] || return 0
    local IFS=$'\n'
    printf '%s' "$*"
}

# _nftban_fwd_route_rule <n> <record> : the one nft rule (20_ FINAL §3.1 shape A) for a
# forward route row. Every field that is not `any` becomes a match, so the rule is never
# broader than the row. The row's comment is never copied into nft; the rule carries only
# the tag nftban:fwd:route:<id>[:<label>] (nftban_forward_route_tag).
_nftban_fwd_route_rule() {
    local tag="$1" pf r=""
    local -a f=()
    IFS='|' read -r -a f <<<"$2"
    local fam="${f[1]}" in="${f[2]}" src="${f[3]}" out="${f[4]}" dst="${f[5]}" proto="${f[6]}" ports="${f[7]}" action="${f[8]}"
    pf=ip; [[ "$fam" == 6 ]] && pf=ip6
    [[ "$in" == any ]]  || r+="iifname \"$in\" "
    [[ "$src" == any ]] || r+="$pf saddr $src "
    [[ "$out" == any || "$out" == host ]] || r+="oifname \"$out\" "
    [[ "$dst" == any ]] || r+="$pf daddr $dst "
    case "$proto" in
        tcp|udp)
            if [[ "$ports" == any ]]; then r+="meta l4proto $proto "
            elif [[ "$ports" == *,* ]]; then r+="$proto dport { ${ports//,/, } } "
            else r+="$proto dport $ports "; fi ;;
        icmp) if [[ "$fam" == 6 ]]; then r+="meta l4proto ipv6-icmp "; else r+="meta l4proto icmp "; fi ;;
    esac
    printf '        %scounter %s comment "%s"' "$r" "$action" "$tag"
}

# _nftban_fwd_route_store_problem : prints why the route rows cannot be projected; rc 0 when
# there is a problem, rc 1 when there is none. The reader skips an invalid line, and a skipped
# DROP row would widen what is forwarded without anyone deciding it (owner N1: never silently
# widen). So an invalid route line, or more rows than the cap, refuses the whole render.
#   v1.241 S4: an invalid hostzone line refuses too (a skipped zone would leave the host open to
#   that interface), and so does a host row or a host zone on a declared uplink (a host-wide
#   input change with lockout risk: refused, 32_ C-5).
_nftban_fwd_route_store_problem() {
    local store line t n=0 why c4=0 c6=0
    local -a f=() ups=()
    store="$(nftban_forward_store_path)"
    [[ -r "$store" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == uplink\|* ]] || continue
        IFS='|' read -r -a f <<<"$line"; ups+=("${f[1]:-}")
    done < "$store"
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        t="${line#"${line%%[![:space:]]*}"}"
        [[ "$t" == route\|* || "$t" == hostzone\|* ]] || continue
        if ! why=$(nftban_forward_valid_record "$line"); then
            echo "$store:$n: invalid ${t%%|*} row ($why)"; return 0
        fi
        IFS='|' read -r -a f <<<"$line"
        if [[ "$t" == hostzone\|* ]]; then
            _nftban_fwd_member "${f[1]}" "${ups[@]}" && { echo "$store:$n: host zone on the uplink ${f[1]} (refused: a host-wide input change)"; return 0; }
            continue
        fi
        if [[ "${f[4]}" == host ]] && _nftban_fwd_member "${f[2]}" "${ups[@]}"; then
            echo "$store:$n: host row on the uplink ${f[2]} (refused: a host-wide input change)"; return 0
        fi
        if [[ "${f[2]}" == "${f[4]}" ]] && why=$(_nftban_fwd_same_if_problem "${f[2]}" "${ups[@]}"); then
            echo "$store:$n: same-interface row refused: $why"; return 0
        fi
        if [[ "${f[1]}" == 4 ]]; then c4=$((c4 + 1)); else c6=$((c6 + 1)); fi
    done < "$store"
    if (( c4 > NFTBAN_FWD_ROUTE_CAP || c6 > NFTBAN_FWD_ROUTE_CAP )); then
        echo "more route rows than the limit of $NFTBAN_FWD_ROUTE_CAP per family (IPv4 $c4, IPv6 $c6)"; return 0
    fi
    return 1
}

# v1.241 row 1294 (lead GO 2026-12-16): feed / GeoBan / CIDR bans skip forwarded traffic that
# enters from an interface of fwd_antispoof_ifaces (egress bridges + non-uplink route / host-zone
# in-interfaces). A default-route (WAN) interface in that set would silently lose them, so it is
# refused at configuration time and warned about for existing rows; never classified silently.
# _nftban_fwd_default_route_ifaces: the interfaces carrying a v4 or v6 default route, one per
# line. rc 2 = the routing table could not be read (UNKNOWN).
_nftban_fwd_default_route_ifaces() {
    local o4 o6
    # The same two reads as the "Uplink candidates" status lines, but a failure is UNKNOWN here.
    o4=$(ip -o route show default 2>/dev/null) || return 2
    o6=$(ip -6 -o route show default 2>/dev/null) || return 2
    printf '%s\n%s\n' "$o4" "$o6" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u
}

# _nftban_fwd_default_route_internal : one line per default-route interface that the render puts
# in fwd_antispoof_ifaces ("WARNING: ..."), or one "UNKNOWN (...)" line and rc 2.
_nftban_fwd_default_route_internal() {
    local dr rc=0 proj a4 a6 ifc
    dr=$(_nftban_fwd_default_route_ifaces) || rc=$?
    if [[ $rc -ne 0 ]]; then
        echo "UNKNOWN (the default route could not be read, so it is not known whether a WAN interface is classified internal)"
        return 2
    fi
    # The render's own projection, in a subshell (its FWD_EL_* globals stay there).
    if ! proj=$(nftban_forward_render_elements >/dev/null 2>&1 && printf '%s\n%s' "$FWD_EL_ANTISPOOF4" "$FWD_EL_ANTISPOOF6"); then
        echo "UNKNOWN (the forwarding store could not be projected, so the internal interfaces are not known)"
        return 2
    fi
    a4="${proj%%$'\n'*}"; a6="${proj#*$'\n'}"
    while IFS= read -r ifc; do
        [[ -n "$ifc" ]] || continue
        if [[ "$a4" == *"\"$ifc\""* || "$a6" == *"\"$ifc\""* ]]; then
            echo "WARNING: default-route interface $ifc is classified internal: feed/CIDR bans do not apply to forwarded traffic from it; declare it an uplink: nftban firewall forward allow uplink $ifc"
        fi
    done <<<"$dr"
    return 0
}

# nftban_forward_render_elements : sets FWD_EL_EGRESS FWD_EL_UPLINK FWD_EL_PUB_TCP4
# FWD_EL_PUB_UDP4 FWD_EL_PUB_TCP6 FWD_EL_PUB_UDP6 FWD_EL_ANTISPOOF4 FWD_EL_ANTISPOOF6 to an
# `elements = { ... }` line, or to empty when there is no record, and FWD_RT_DROP4
# FWD_RT_ACCEPT4 FWD_RT_DROP6 FWD_RT_ACCEPT6 to the route rules (one per line, or empty).
# rc 2 = the store could not be read; rc 3 = the route rows cannot be projected (reason on
# stderr). The caller refuses the render in both cases.
#   v1.241 S2 (20_ FINAL §3.2, owner N1 GO): a route row with a forward out-interface becomes
#   one shape A rule. Drop rows come before accept rows, and both come before the legacy
#   egress/publish accepts, so an explicit drop narrows a legacy allow for its tuple.
#   v1.241 S4: rows with out-interface `host` are the INPUT projection: FWD_HZ_DROP4/ACCEPT4/
#   DROP6/ACCEPT6 go into chain fwd_hostzone; FWD_EL_HOSTZONE4/6 = the host-zone interfaces
#   (final drop), FWD_EL_HOSTROW4/6 = the interfaces whose traffic to the host enters that chain
#   (a zone, or a host drop row). Their interfaces are anti-spoof interfaces too.
#   fwd_antispoof_ifaces = the egress interfaces (as before S2) plus the route in-interfaces
#   of that family that are not declared uplinks: a reverse-path check on a WAN with
#   asymmetric routing would drop legitimate traffic.
# shellcheck disable=SC2034  # the FWD_EL_*/FWD_RT_*/FWD_HZ_* assignments ARE the output (read by the caller's render)
nftban_forward_render_elements() {
    local recs rc=0 kind a b c d src line why rule q tag id key
    local -A seen=()
    local -a eg=() up=() t4=() u4=() t6=() u6=() f=() rd4=() ra4=() rd6=() ra6=() rin4=() rin6=() as4=() as6=()
    local -a hz=() hj4=() hj6=() hd4=() ha4=() hd6=() ha6=()
    recs=$(nftban_forward_records) || rc=$?
    [[ $rc -eq 2 ]] && return 2
    if why=$(_nftban_fwd_route_store_problem); then
        echo "nftban: forward store: $why: render refused, the running rules are kept (see: nftban firewall forward list)" >&2
        return 3
    fi
    _nftban_fwd_ids_prime "$recs" || true
    while IFS= read -r line; do
        [[ "$line" == hostzone\|* ]] || continue
        IFS='|' read -r -a f <<<"$line"
        _nftban_fwd_member "\"${f[1]}\"" "${hz[@]}" || hz+=("\"${f[1]}\"")
    done <<<"$recs"
    hj4=("${hz[@]}"); hj6=("${hz[@]}")
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        IFS='|' read -r -a f <<<"$line"
        kind="${f[0]}"
        case "$kind" in
            egress) eg+=("\"${f[1]}\"") ;;
            uplink) up+=("\"${f[1]}\"") ;;
            publish)
                a="${f[1]}"; b="${f[2]}"; c="${f[3]}"; d="${f[4]}"
                if [[ "$c" == 4 ]]; then src="$d"; [[ "$d" == any ]] && src="0.0.0.0/0"; [[ "$a" == tcp ]] && t4+=("$b . $src") || u4+=("$b . $src")
                else src="$d"; [[ "$d" == any ]] && src="::/0"; [[ "$a" == tcp ]] && t6+=("$b . $src") || u6+=("$b . $src"); fi ;;
            route)
                key="route|${f[1]}|${f[2]}|${f[3]}|${f[4]}|${f[5]}|${f[6]}|${f[7]}"
                id="${_NFTBAN_FWD_IDCACHE[$key]:-}"
                [[ -n "$id" ]] || id=$(nftban_forward_route_id "$line") || {
                    echo "nftban: forward store: cannot compute the id of a route row (sha256sum failed): render refused, the running rules are kept" >&2
                    return 3; }
                tag="nftban:fwd:route:$id${f[11]:+:${f[11]}}"
                if [[ -n "${seen[$id]:-}" ]]; then
                    echo "nftban: forward store: two route rows have the id $id (${seen[$id]} and $key): render refused, the running rules are kept (see: nftban firewall forward list)" >&2
                    return 3
                fi
                seen[$id]="$key"
                rule="$(_nftban_fwd_route_rule "$tag" "$line")"
                if [[ "${f[4]}" == host ]]; then
                    # v1.241 S4 (32_): the INPUT projection. A drop row always applies (it only
                    # narrows); an accept row applies only on an interface with a host zone,
                    # otherwise it is stored only (it would open nothing that is closed).
                    q="\"${f[2]}\""
                    if [[ "${f[8]}" == accept ]] && ! _nftban_fwd_member "$q" "${hz[@]}"; then continue; fi
                    if [[ "${f[1]}" == 4 ]]; then
                        if [[ "${f[8]}" == drop ]]; then hd4+=("$rule"); _nftban_fwd_member "$q" "${hj4[@]}" || hj4+=("$q"); else ha4+=("$rule"); fi
                        rin4+=("$q")
                    else
                        if [[ "${f[8]}" == drop ]]; then hd6+=("$rule"); _nftban_fwd_member "$q" "${hj6[@]}" || hj6+=("$q"); else ha6+=("$rule"); fi
                        rin6+=("$q")
                    fi
                    continue
                fi
                q="\"${f[2]}\""; [[ "${f[2]}" == any ]] && q=""
                if [[ "${f[1]}" == 4 ]]; then
                    if [[ "${f[8]}" == drop ]]; then rd4+=("$rule"); else ra4+=("$rule"); fi
                    [[ -z "$q" ]] || rin4+=("$q")
                else
                    if [[ "${f[8]}" == drop ]]; then rd6+=("$rule"); else ra6+=("$rule"); fi
                    [[ -z "$q" ]] || rin6+=("$q")
                fi ;;
        esac
    done <<<"$recs"
    # Anti-spoof interfaces: the egress interfaces first, then each non-uplink route
    # in-interface once, in store order.
    # (Membership by an explicit loop: "${a[*]}" joins with the caller's IFS, which the CLI sets
    # to newline+tab, so a space-joined pattern would not see the members.)
    as4=("${eg[@]}"); as6=("${eg[@]}")
    rin4+=("${hz[@]}"); rin6+=("${hz[@]}")
    for q in "${rin4[@]}"; do
        _nftban_fwd_member "$q" "${up[@]}" || _nftban_fwd_member "$q" "${as4[@]}" || as4+=("$q")
    done
    for q in "${rin6[@]}"; do
        _nftban_fwd_member "$q" "${up[@]}" || _nftban_fwd_member "$q" "${as6[@]}" || as6+=("$q")
    done
    FWD_EL_EGRESS="$(_nftban_fwd_join "${eg[@]}")"; FWD_EL_UPLINK="$(_nftban_fwd_join "${up[@]}")"
    FWD_EL_PUB_TCP4="$(_nftban_fwd_join "${t4[@]}")"; FWD_EL_PUB_UDP4="$(_nftban_fwd_join "${u4[@]}")"
    FWD_EL_PUB_TCP6="$(_nftban_fwd_join "${t6[@]}")"; FWD_EL_PUB_UDP6="$(_nftban_fwd_join "${u6[@]}")"
    FWD_EL_ANTISPOOF4="$(_nftban_fwd_join "${as4[@]}")"; FWD_EL_ANTISPOOF6="$(_nftban_fwd_join "${as6[@]}")"
    FWD_RT_DROP4="$(_nftban_fwd_lines "${rd4[@]}")"; FWD_RT_ACCEPT4="$(_nftban_fwd_lines "${ra4[@]}")"
    FWD_RT_DROP6="$(_nftban_fwd_lines "${rd6[@]}")"; FWD_RT_ACCEPT6="$(_nftban_fwd_lines "${ra6[@]}")"
    FWD_EL_HOSTZONE4="$(_nftban_fwd_join "${hz[@]}")"; FWD_EL_HOSTZONE6="$FWD_EL_HOSTZONE4"
    FWD_EL_HOSTROW4="$(_nftban_fwd_join "${hj4[@]}")"; FWD_EL_HOSTROW6="$(_nftban_fwd_join "${hj6[@]}")"
    FWD_HZ_DROP4="$(_nftban_fwd_lines "${hd4[@]}")"; FWD_HZ_ACCEPT4="$(_nftban_fwd_lines "${ha4[@]}")"
    FWD_HZ_DROP6="$(_nftban_fwd_lines "${hd6[@]}")"; FWD_HZ_ACCEPT6="$(_nftban_fwd_lines "${ha6[@]}")"
    return 0
}

# _nftban_fwd_write <content-file> : atomic replace of the store (root:nftban 0640).
_nftban_fwd_write() {
    local src="$1" store dir tmp
    store="$(nftban_forward_store_path)"; dir="$(dirname "$store")"
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "${store}.XXXXXX") || return 1
    cat "$src" > "$tmp" && chmod 0640 "$tmp" && { chgrp nftban "$tmp" 2>/dev/null || true; } && mv -f "$tmp" "$store" \
        || { rm -f "$tmp"; return 1; }
}

# nftban_forward_add <record-without-date> [comment] [label] : appends one validated record
# (the label, route rows only, is written as the 12th field after the date).
# rc 0 added, 1 invalid, 3 already present (same key), 2 store unreadable/unwritable.
#   v1.241 (owner 2026-12-13): no 5th field is written. A 5th field written by a v1.241
#   development build (docker:<project>:<compose network>:<network>) is still read and ignored:
#   no migration, no rewrite of stored records.
nftban_forward_add() {
    local rec="$1" comment="${2:-}" label="${3:-}" why key cur tmp
    why=$(nftban_forward_valid_record "$rec") || { echo "nftban: refused: $why" >&2; return 1; }
    if [[ -n "$label" ]]; then
        [[ "$rec" == route\|* ]] || { echo "nftban: refused: --label applies to route rows only" >&2; return 1; }
        _nftban_fwd_valid_label "$label" || { echo "nftban: refused: invalid label '$label' (1-24 characters: a-z 0-9 . _ -)" >&2; return 1; }
    fi
    comment="${comment//|/ }"; comment="${comment//$'\n'/ }"; comment="${comment:0:120}"
    key="$rec"
    cur=$(nftban_forward_records) || return 2
    if [[ "$rec" == route\|* ]]; then
        # v1.241 S1: a route row is identified by its tuple; the action is not part of the key.
        local line fam n=0
        local -a rf=()
        key=$(nftban_forward_route_key "$rec")
        IFS='|' read -r -a rf <<<"$rec"; fam="${rf[1]}"
        while IFS= read -r line; do
            [[ "$line" == route\|* ]] || continue
            if [[ "$(nftban_forward_route_key "$line")" == "$key" ]]; then
                IFS='|' read -r -a rf <<<"$line"
                if [[ "${rf[8]}" == "${rec##*|}" ]]; then echo "nftban: already present: $key|${rf[8]}" >&2
                else echo "nftban: refused: $key is stored with action ${rf[8]}; remove it first (one tuple has one action)" >&2; fi
                return 3
            fi
            IFS='|' read -r -a rf <<<"$line"
            [[ "${rf[1]}" == "$fam" ]] && n=$((n + 1))
        done <<<"$cur"
        if (( n >= NFTBAN_FWD_ROUTE_CAP )); then
            echo "nftban: refused: IPv${fam} already has ${n} route rows (limit ${NFTBAN_FWD_ROUTE_CAP} per family)" >&2; return 1
        fi
    elif [[ $'\n'"$cur"$'\n' == *$'\n'"$key"[$'|\n']* ]]; then
        echo "nftban: already present: $key" >&2; return 3
    fi
    tmp=$(nftban_mktemp) || return 2
    { [[ -e "$(nftban_forward_store_path)" ]] && cat "$(nftban_forward_store_path)"; printf '%s|%s|%s%s\n' "$rec" "$comment" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${label:+|$label}"; } > "$tmp"
    _nftban_fwd_write "$tmp" || { rm -f "$tmp"; return 2; }
    rm -f "$tmp"
}

# nftban_forward_remove <record-key> : removes every record whose key matches.
# rc 0 removed, 4 not present, 2 store unreadable/unwritable.
nftban_forward_remove() {
    local key="$1" store tmp
    store="$(nftban_forward_store_path)"
    [[ -e "$store" ]] || { echo "nftban: not present: $key" >&2; return 4; }
    [[ -r "$store" ]] || return 2
    tmp=$(nftban_mktemp) || return 2
    awk -F'|' -v k="$key" '{n=split(k,a,"|"); m=""; for(i=1;i<=n;i++) m=m (i>1?"|":"") $i; if (m==k) {gone++; next} print} END{exit gone?0:4}' "$store" > "$tmp"
    local rc=$?
    if [[ $rc -ne 0 ]]; then rm -f "$tmp"; echo "nftban: not present: $key" >&2; return 4; fi
    _nftban_fwd_write "$tmp" || { rm -f "$tmp"; return 2; }
    rm -f "$tmp"
}

# =============================================================================
# CLI: nftban firewall forward status|list|allow|remove   (owner D3/D4, v1.235)
# Writing commands change ONLY the store; applying is `nftban firewall rebuild
# [--confirm]` (no second apply mechanism). Discovery (status) never writes.
# =============================================================================

# D3: egress only for RECOGNISED and TESTED bridge shapes. v1.235 = Docker CE bridge
# driver (docker0, br-<12 hex>). No override: an unrecognised bridge is refused.
# _nftban_fwd_route_advice <bridge> : the row that lets one bridge out, with this host's uplink.
_nftban_fwd_route_advice() {
    local up
    up=$(_nftban_fwd_default_route_ifaces 2>/dev/null) || up=""
    [[ -n "$up" && "$up" != *$'\n'* ]] || up="<uplink>"
    echo "nftban firewall forward allow route --family 4 --in $1 --out $up --proto any --action accept"
}
nftban_forward_recognised_bridge() { [[ "$1" == docker0 || "$1" =~ ^br-[0-9a-f]{12}$ ]]; }

# -----------------------------------------------------------------------------
# v1.241 N-5 (FWD-BOUNDARY-BYPASS-PATHS-NOT-REPORTED, HOOK-AUTHORITY-CRITICAL-ON-DOCKER).
# In nftables a DROP in any base chain is final and an ACCEPT only ends its own chain, so a
# foreign table hooked at input/forward cannot override NFTBan's policy drop: its presence
# is not a violation. What CAN take packets past the nftban forward chain is listed here,
# from kernel facts only (ruleset text, /proc, /sys, ip), never from the Docker API.
# Read-only.
# -----------------------------------------------------------------------------

# nftban_forward_bypass_scan <ruleset text> : one "LEVEL<TAB>text" line per finding in a
# FOREIGN table (not ip/ip6 nftban, not the ip/ip6 raw tables NFTBan owns):
#   CRITICAL  `fwd to` / `dup to`: packets are sent out without passing the IP forward hook
#   WARN      a flowtable: flows offloaded to it skip the forward hook (a new ban does not
#             cut an offloaded established flow)
#   WARN      `saddr set`: a source address is rewritten before NFTBan's checks
# Pure text function (no nft call); the callers pass what they already read.
nftban_forward_bypass_scan() {
    printf '%s\n' "$1" | awk '
        function clean(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+# handle [0-9]+$/, "", s); return s }
        /^table / { t = $2 " " $3; own = (t ~ / nftban$/ || t == "ip raw" || t == "ip6 raw"); next }
        own { next }
        /^[[:space:]]*flowtable [^[:space:]]+ \{/ {
            print "WARN\t" t ": flowtable " $2 ": flows offloaded to it skip the forward hook (an established flow is not cut by a new ban)"; next }
        /(^|[[:space:]])(fwd|dup) to / {
            v = ($0 ~ /(^|[[:space:]])fwd to /) ? "fwd" : "dup"
            print "CRITICAL\t" t ": `" v " to` sends packets out without the IP forward hook: " clean($0); next }
        /(^|[[:space:]])ip6? saddr set / {
            print "WARN\t" t ": rewrites source addresses before NFTBan checks them: " clean($0) }'
}

# _nftban_fwd_same_bridge_check <records> : row 1288. Read-only, one line per bridge with at
# least two ports. With br_netfilter (bridge-nf-call-ip[6]tables=1) traffic between ports of
# one bridge passes the forward hook and the policy drop drops it unless a same-bridge accept
# row exists; without br_netfilter it never reaches NFTBan's hooks (no enforcement claimed).
# Discovery never writes a row: the line names the command the admin may run.
_nftban_fwd_same_bridge_check() {
    local recs="$1" net="${NFTBAN_SYS_CLASS_NET:-/sys/class/net}" pb="${NFTBAN_PROC_BRIDGE:-/proc/sys/net/bridge}"
    local d b n fam call v rows
    for d in "$net"/*/bridge; do
        [[ -d "$d" ]] || continue
        b="${d%/bridge}"; b="${b##*/}"
        n=$(find "$net/$b/brif" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
        (( n >= 2 )) || continue
        if [[ ! -r "$pb/bridge-nf-call-iptables" ]]; then
            echo "  $b: $n ports; br_netfilter not loaded: traffic between them does not pass NFTBan's forward hook (not filtered by NFTBan)"
            continue
        fi
        for fam in 4 6; do
            call="$pb/bridge-nf-call-iptables"; [[ $fam == 6 ]] && call="$pb/bridge-nf-call-ip6tables"
            v=$(cat "$call" 2>/dev/null || echo "?")
            if [[ "$v" == 0 ]]; then echo "  $b IPv$fam: $n ports; bridge-nf-call=0: traffic between them does not pass NFTBan's forward hook"; continue; fi
            if [[ "$v" != 1 ]]; then echo "  $b IPv$fam: $n ports; UNKNOWN (bridge-nf-call unreadable)"; continue; fi
            rows=$(printf '%s\n' "$recs" | awk -F'|' -v f="$fam" -v b="$b" '$1=="route" && $2==f && $3==b && $5==b && $9=="accept"' | wc -l)
            if (( rows > 0 )); then echo "  $b IPv$fam: $n ports; same-bridge accept rows: $rows (other traffic between them is dropped)"
            elif _nftban_fwd_enforcing; then echo "  $b IPv$fam: $n ports; traffic between them is DROPPED by the forward policy (no same-bridge row). To allow: nftban firewall forward allow route --family $fam --in $b --out $b --proto any --action accept"
            elif [[ $? -eq 2 ]]; then echo "  $b IPv$fam: $n ports; no same-bridge row; UNKNOWN whether the NFTBan forward policy is active (the forward chain could not be read)"
            else echo "  $b IPv$fam: $n ports; traffic between them WOULD BE CUT at activation (no same-bridge row). To allow: nftban firewall forward allow route --family $fam --in $b --out $b --proto any --action accept"; fi
        done
    done
}

# nftban_forward_boundary_facts : one "LEVEL<TAB>text" line per kernel fact about traffic
# the nftban forward chain does not see (LEVEL OUTSIDE | INFO | UNKNOWN):
#   - br_netfilter loaded: bridged traffic also passes the ip/ip6 forward hook (INFO)
#   - macvlan / ipvlan interfaces in other network namespaces: their traffic leaves by the
#     parent NIC at layer 2 and never reaches the host's IP hooks (OUTSIDE)
#   - container processes in the HOST network namespace (container cgroup, host netns):
#     their traffic is host input/output, not forwarded (OUTSIDE)
# Other namespaces can only be inspected as root: otherwise UNKNOWN, never "none".
nftban_forward_boundary_facts() {
    local v4 v6 host map ns pid links cg
    if [[ -r /proc/sys/net/bridge/bridge-nf-call-iptables ]]; then
        v4=$(cat /proc/sys/net/bridge/bridge-nf-call-iptables 2>/dev/null || echo "?")
        v6=$(cat /proc/sys/net/bridge/bridge-nf-call-ip6tables 2>/dev/null || echo "?")
        printf 'INFO\tbr_netfilter loaded (bridge-nf-call-iptables=%s, bridge-nf-call-ip6tables=%s): with 1, traffic between ports of the same bridge also passes the ip/ip6 forward hook\n' "$v4" "$v6"
    fi
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        printf 'UNKNOWN\tmacvlan/ipvlan interfaces and host-network containers were NOT checked (other network namespaces need root)\n'
        return 0
    fi
    host=$(readlink /proc/1/ns/net 2>/dev/null) || host=""
    # v1.241: find exits 1 whenever a process ends during the walk ("No such file or directory"
    # on /proc/<pid>), measured 25/30 runs on a quiet host; under the CLI's pipefail that
    # discarded the whole list ("could not be listed"). The listed pids are kept; an empty
    # list is still UNKNOWN below.
    map=$( { find /proc -mindepth 3 -maxdepth 3 -path '/proc/[0-9]*/ns/net' -printf '%h %l\n' 2>/dev/null || true; } \
          | awk '{sub(/^\/proc\//, "", $1); sub(/\/ns$/, "", $1); print $1, $2}') || map=""
    if [[ -z "$host" || -z "$map" ]]; then
        printf 'UNKNOWN\tnetwork namespaces could not be listed: macvlan/ipvlan interfaces and host-network containers were NOT checked\n'
        return 0
    fi
    # macvlan / ipvlan in every other namespace (first pid per namespace, at most 512).
    # v1.241: IFS=' ' — the CLI runs with IFS=$'\n\t' (strict mode), under which the
    # space-separated "ns pid" line landed whole in $ns and $pid stayed empty, so every
    # namespace was reported "(pid ) could not be inspected" and none was checked.
    while IFS=' ' read -r ns pid; do
        links=$(timeout 3 nsenter -t "$pid" -n ip -d -o link show 2>/dev/null) || {
            printf 'UNKNOWN\tnetwork namespace %s (pid %s) could not be inspected\n' "$ns" "$pid"; continue; }
        # container id (12 hex) from the cgroup leaf, e.g. docker-<64 hex>.scope -> docker 2e1d52116fe9
        cg=$(awk -F/ 'NR == 1 { l = $NF; r = (l ~ /libpod/) ? "podman" : (l ~ /containerd|crio/) ? "cri" : (l ~ /docker/) ? "docker" : ""
                 gsub(/^.*(docker-|\/docker\/|libpod-|cri-containerd-|crio-)/, "", l)
                 if (r != "" && l ~ /^[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]/) print r " container " substr(l, 1, 12) }' "/proc/$pid/cgroup" 2>/dev/null) || cg=""
        printf '%s\n' "$links" | awk -v ns="$ns" -v pid="$pid" -v cg="$cg" '
            / (macvlan|ipvlan) mode / {
                n = $2; sub(/:$/, "", n); sub(/@.*/, "", n)
                k = ($0 ~ / macvlan mode /) ? "macvlan" : "ipvlan"
                print "OUTSIDE\t" k " " n " in network namespace " ns " (pid " pid (cg != "" ? ", " cg : "") "): leaves by its parent NIC at layer 2, never through the host forward chain" }'
    done < <(printf '%s\n' "$map" | awk -v h="$host" '$2 != h && !seen[$2]++ && n++ < 512 {print $2, $1}')
    # Container processes in the host network namespace.
    local hostpids
    hostpids=$(printf '%s\n' "$map" | awk -v h="$host" '$2 == h {print "/proc/" $1 "/cgroup"}')
    [[ -n "$hostpids" ]] || return 0
    printf '%s\n' "$hostpids" | xargs -r grep -sHoE '(docker-[0-9a-f]{12,}\.scope|/docker/[0-9a-f]{12,}|libpod-[0-9a-f]{12,}\.scope|cri-containerd-[0-9a-f]{12,}\.scope|crio-[0-9a-f]{12,}\.scope)' 2>/dev/null \
        | awk -F: '{ id = $NF; gsub(/^.*(docker-|\/docker\/|libpod-|cri-containerd-|crio-)/, "", id); id = substr(id, 1, 12)
                     rt = ($NF ~ /libpod/) ? "podman" : ($NF ~ /containerd|crio/) ? "cri" : "docker"
                     if (!seen[rt id]++) { pid = $1; sub(/^\/proc\//, "", pid); sub(/\/cgroup$/, "", pid)
                       print "OUTSIDE\thost-network container " rt " " id " (pid " pid "): uses the host input/output path, not the forward chain (inbound is filtered by the nftban input chain)" } }'
    return 0
}

# -----------------------------------------------------------------------------
# v1.241 Y1-a (BUG-FWD-EGRESS-BOUND-TO-BRIDGE-NAME-COMPOSE-DOWN-UP-LOSES-EGRESS).
# Egress stays bound to an interface NAME (no subnet authorization, no project identity,
# no automatic migration). Option A: status checks every egress record against the live
# interfaces. Owner 2026-12-13: no Docker network identity is recorded, so a MISSING allow
# names no replacement bridge: the operator reviews (Docker bridges not allowed are listed
# under Bridges). A stored 5th field from a development build is ignored.
# Reduced Option A: MISSING detection remains. Automatic replacement-bridge identification,
# migration-command suggestions and OWNER CHANGED detection are not provided. The bridge
# lifecycle requirement stays OPEN for the unified forwarding design.
# -----------------------------------------------------------------------------

# _nftban_fwd_docker_bridges : read-only. One line per Docker bridge network:
#   <bridge ifname> TAB <network name> TAB <compose project|-> TAB <compose network|->
# rc 1 when Docker cannot be queried (no map: never "no Docker network").
_nftban_fwd_docker_bridges() {
    local ids out
    command -v docker >/dev/null 2>&1 || return 1
    ids=$(timeout 10 docker network ls -q --filter driver=bridge 2>/dev/null) || return 1
    [[ -n "$ids" ]] || return 0
    local -a idv=()
    IFS=$' \t\n' read -r -d '' -a idv <<<"$ids" || true
    out=$(timeout 10 docker network inspect "${idv[@]}" --format '{{.Id}}{{"\t"}}{{.Name}}{{"\t"}}{{index .Options "com.docker.network.bridge.name"}}{{"\t"}}{{index .Labels "com.docker.compose.project"}}{{"\t"}}{{index .Labels "com.docker.compose.network"}}' 2>/dev/null) || return 1
    printf '%s\n' "$out" | awk -F'\t' 'NF >= 2 {
        br = $3; if (br == "" || br == "<no value>") br = "br-" substr($1, 1, 12)
        p = $4; if (p == "" || p == "<no value>") p = "-"
        n = $5; if (n == "" || n == "<no value>") n = "-"
        print br "\t" $2 "\t" p "\t" n }'
}

# _nftban_fwd_ident_of <bridge> <docker map> : "docker:<project>:<compose network>:<network>"
# of the Docker network that owns <bridge>, or nothing.
_nftban_fwd_ident_of() {
    printf '%s\n' "$2" | awk -F'\t' -v b="$1" '$1 == b && !seen {print "docker:" $3 ":" $4 ":" $2; seen = 1}'
}

# _nftban_fwd_links : live interface names, one per line.
# rc 1 = `ip` failed (UNKNOWN, never "no interface").
_nftban_fwd_links() {
    local out
    out=$(ip -o link show 2>/dev/null) || return 1
    printf '%s\n' "$out" | awk -F': ' 'NF >= 2 {sub(/@.*/, "", $2); print $2}'
}

# _nftban_fwd_ident_text <ident> : "network N (compose project P)" for humans.
_nftban_fwd_ident_text() {
    local p c n rest="${1#docker:}"
    p="${rest%%:*}"; rest="${rest#*:}"; c="${rest%%:*}"; n="${rest#*:}"
    if [[ "$p" == "-" ]]; then printf 'network %s' "$n"; else printf 'network %s (compose project %s, network %s)' "$n" "$p" "$c"; fi
}

# _nftban_fwd_egress_check <recs> : Option A, read-only. One block per stored egress record:
# OK (present) / MISSING + Review. Never names a replacement, never writes. Fields after the
# 4th (a development-build Docker identity) are ignored.
_nftban_fwd_egress_check() {
    local recs="$1" map="" maprc=0 links line name cur
    local -a f=()
    links=$(_nftban_fwd_links) || { echo "  UNKNOWN (cannot list interfaces: ip -o link failed)"; return 0; }
    map=$(_nftban_fwd_docker_bridges) || maprc=$?
    while IFS= read -r line; do
        [[ "$line" == egress\|* ]] || continue
        IFS='|' read -r -a f <<<"$line"
        name="${f[1]}"
        if [[ $'\n'"$links"$'\n' == *$'\n'"$name"$'\n'* ]]; then
            cur=""; [[ $maprc -eq 0 ]] && cur=$(_nftban_fwd_ident_of "$name" "$map")
            if [[ -n "$cur" ]]; then echo "  egress $name: OK (present; $(_nftban_fwd_ident_text "$cur"))"
            else echo "  egress $name: OK (present)"; fi
            continue
        fi
        echo "  egress $name: MISSING (no interface named $name: this allow matches nothing; traffic from a new bridge is dropped)"
        echo "      Review: if the Docker network was recreated, its new bridge is listed under Bridges; allow that bridge and remove this allow, then rebuild"
    done <<<"$recs"
    return 0
}

# _nftban_fwd_int4 <a.b.c.d> : the address as an integer; rc 1 when it is not one.
_nftban_fwd_int4() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o v=0
    for o in "${BASH_REMATCH[@]:1}"; do
        (( 10#$o <= 255 )) || return 1
        v=$(( (v << 8) + 10#$o ))
    done
    printf '%s' "$v"
}

# _nftban_fwd_hex6 <ipv6> : the address as 32 hex digits; rc 1 when it is not a plain IPv6
# address (an embedded IPv4 tail is not read: the caller reports it UNKNOWN).
_nftban_fwd_hex6() {
    local a="${1,,}" g out="" i n=0
    local -a lg=() rg=()
    [[ "$a" =~ ^[0-9a-f:]+$ ]] || return 1
    if [[ "$a" == *::* ]]; then
        [[ "${a#*::}" != *::* ]] || return 1
        [[ -n "${a%%::*}" ]] && IFS=: read -r -a lg <<<"${a%%::*}"
        [[ -n "${a#*::}" ]] && IFS=: read -r -a rg <<<"${a#*::}"
        n=$(( 8 - ${#lg[@]} - ${#rg[@]} ))
        (( n >= 1 )) || return 1
    else
        IFS=: read -r -a lg <<<"$a"
        (( ${#lg[@]} == 8 )) || return 1
    fi
    for g in "${lg[@]}"; do [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || return 1; out+=$(printf '%04x' "0x$g"); done
    for (( i = 0; i < n; i++ )); do out+="0000"; done
    for g in "${rg[@]}"; do [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || return 1; out+=$(printf '%04x' "0x$g"); done
    printf '%s' "$out"
}

# _nftban_fwd_within <4|6> <addr/len> <addr[/len]> : rc 0 when the second prefix lies inside
# the first, rc 1 when it does not, rc 2 when either cannot be read. Exact to the bit.
_nftban_fwd_within() {
    local fam="$1" net="${2%/*}" nl="${2##*/}" a="${3%/*}" al="${3##*/}" x y m full rem
    [[ "$3" == */* ]] || al=$(( fam == 4 ? 32 : 128 ))
    [[ "$2" == */* && "$nl" =~ ^[0-9]{1,3}$ && "$al" =~ ^[0-9]{1,3}$ ]] || return 2
    if [[ "$fam" == 4 ]]; then
        x=$(_nftban_fwd_int4 "$net") && y=$(_nftban_fwd_int4 "$a") || return 2
        (( nl <= 32 && al <= 32 )) || return 2
        (( al >= nl )) || return 1
        (( nl > 0 )) || return 0
        m=$(( (0xFFFFFFFF << (32 - nl)) & 0xFFFFFFFF ))
        (( (x & m) == (y & m) )) && return 0
        return 1
    fi
    x=$(_nftban_fwd_hex6 "$net") && y=$(_nftban_fwd_hex6 "$a") || return 2
    (( nl <= 128 && al <= 128 )) || return 2
    (( al >= nl )) || return 1
    full=$(( nl / 4 )); rem=$(( nl % 4 ))
    [[ "${x:0:full}" == "${y:0:full}" ]] || return 1
    (( rem > 0 )) || return 0
    m=$(( (0xF << (4 - rem)) & 0xF ))
    (( (16#${x:full:1} & m) == (16#${y:full:1} & m) )) && return 0
    return 1
}

# _nftban_fwd_route_name <record> : "<id>" or "<id> (<label>)" for humans (rule identity).
_nftban_fwd_route_name() {
    local id
    local -a f=()
    id=$(nftban_forward_route_id "$1" 2>/dev/null) || id="r-UNKNOWN"
    IFS='|' read -r -a f <<<"$1"
    printf '%s%s' "$id" "${f[11]:+ (${f[11]})}"
}

# _nftban_fwd_route_counters <ip|ip6> : "<id>\t<packets>\t<bytes>" for each tagged route rule of
# that family's nftban forward chain. Read from `nft -j` only (never from text). rc 1 when it
# cannot be read (no jq, nft failed, JSON not parseable): the caller says counters UNKNOWN, never 0.
#   v1.241 S4: host rows live in chain fwd_hostzone; it is read the same way. That chain absent
#   (a ruleset from before S4) is not an error: it simply holds no host rows.
_nftban_fwd_route_counters() {
    local js out ch
    command -v jq >/dev/null 2>&1 || return 1
    for ch in forward fwd_hostzone; do
        if ! js=$(nft -j list chain "$1" nftban "$ch" 2>&1); then
            [[ "$ch" == fwd_hostzone && "$js" == *"No such file or directory"* ]] && continue
            return 1
        fi
        out=$(jq -r '.nftables[] | select(.rule) | .rule | select((.comment // "") | startswith("nftban:fwd:route:"))
            | [(.comment | sub("^nftban:fwd:route:"; "") | split(":")[0]),
               ([.expr[]? | select(.counter) | .counter.packets][0] // "?"),
               ([.expr[]? | select(.counter) | .counter.bytes][0] // "?")] | @tsv' < <(printf '%s\n' "$js" 2>/dev/null) 2>/dev/null) || return 1
        [[ -z "$out" ]] || printf '%s\n' "$out"
    done
    return 0
}

# _nftban_fwd_route_state <recs> <ip chain text|-> <ip6 chain text|-> [<ip counters|-> <ip6 counters|->] :
# one line per route row,
# Rule/Label | Policy | State (owner 2026-12-15), then one line per tagged kernel rule that no
# stored row has. Read-only. A chain given as "-" could not be read: its rows are UNKNOWN.
#   ACTIVE             the rule with this id is in the kernel and its named interfaces exist
#   INTERFACE MISSING  a named interface does not exist: the rule matches nothing. Its
#                      authorization is never moved to another interface (no name matching,
#                      no engine lookup); a new interface needs its own row
#   NOT APPLIED        stored, not in the kernel yet (rebuild pending)
#   STORED ONLY        a host accept row on an interface without a host zone (it opens nothing)
#   UNKNOWN            the chain or the interface list could not be read
# A row whose rule is in the kernel also shows its counter (packets, bytes since the last rebuild,
# 0 shown as 0), keyed by the same id; "counters UNKNOWN" when they cannot be read.
_nftban_fwd_route_state() {
    local recs="$1" k4="$2" k6="$3" c4="${4:--}" c6="${5:--}" links lrc=0 line id k st pol miss ifn kt cid cp cb cn
    local -a f=() la=() rowids=()
    local -A cnt=()
    for k in "$c4" "$c6"; do
        [[ "$k" == - ]] && continue
        while IFS=$'\t' read -r cid cp cb; do
            [[ -n "$cid" ]] && cnt[$cid]="$cp packets, $cb bytes since the last rebuild"
        done <<<"$k"
    done
    [[ $'\n'"$recs" == *$'\n'route\|* || "$recs" == route\|* ]] || return 0
    _nftban_fwd_ids_prime "$recs" || true
    links=$(_nftban_fwd_links) || lrc=1
    mapfile -t la <<<"$links"
    while IFS= read -r line; do
        [[ "$line" == route\|* ]] || continue
        IFS='|' read -r -a f <<<"$line"
        id=$(nftban_forward_route_id "$line" 2>/dev/null) || id="r-UNKNOWN"
        rowids+=("$id")
        pol="IPv${f[1]} ${f[2]} ${f[3]} -> ${f[4]} ${f[5]} ${f[6]} ${f[7]} ${f[8]}"
        if [[ "${f[1]}" == 4 ]]; then k="$k4"; else k="$k6"; fi
        miss=""
        for ifn in "${f[2]}" "${f[4]}"; do
            [[ "$ifn" == any || "$ifn" == host ]] && continue
            _nftban_fwd_member "$ifn" "${la[@]}" || miss+="${miss:+, }$ifn"
        done
        if [[ "${f[4]}" == host && "${f[8]}" == accept && $'\n'"$recs"$'\n' != *$'\n'"hostzone|${f[2]}"[$'|\n']* ]]; then
            st="STORED ONLY (no host zone on ${f[2]}: nftban firewall forward allow hostzone ${f[2]} --confirm)"
        elif [[ "$k" == - ]]; then st="UNKNOWN (the IPv${f[1]} nftban chains could not be read)"
        elif [[ $lrc -ne 0 ]]; then st="UNKNOWN (interfaces could not be listed)"
        elif [[ -n "$miss" ]]; then st="INTERFACE MISSING ($miss): matches nothing; not transferred to another interface"
        elif [[ "$k" == *"comment \"nftban:fwd:route:$id\""* || "$k" == *"comment \"nftban:fwd:route:$id:"* ]]; then st="ACTIVE"
        else st="NOT APPLIED (rebuild pending: nftban firewall rebuild --confirm)"; fi
        cn=""
        if [[ "$st" == ACTIVE || ( "$st" == "INTERFACE MISSING"* && ( "$k" == *"comment \"nftban:fwd:route:$id\""* || "$k" == *"comment \"nftban:fwd:route:$id:"* ) ) ]]; then
            if [[ "${f[1]}" == 4 ]]; then cn="$c4"; else cn="$c6"; fi
            if [[ "$cn" == - ]]; then cn=" | counters UNKNOWN (nft -j or jq not available, or not readable)"
            elif [[ -n "${cnt[$id]:-}" ]]; then cn=" | ${cnt[$id]}"
            else cn=" | counters UNKNOWN (the rule is not in the JSON listing)"; fi
        fi
        printf '  %s | %s | %s%s\n' "$(_nftban_fwd_route_name "$line")" "$pol" "$st" "$cn"
    done <<<"$recs"
    for k in "$k4" "$k6"; do
        [[ "$k" == - ]] && continue
        while IFS= read -r kt; do
            [[ -n "$kt" ]] || continue
            _nftban_fwd_member "${kt%%:*}" "${rowids[@]}" && continue
            id="${kt%%:*}"; st="${kt#*:}"
            printf '  %s%s | (no stored row) | IN KERNEL ONLY (removed from the store; rebuild pending)\n' "$id" "${st:+ ($st)}"
        done < <(grep -oE 'comment "nftban:fwd:route:r-[0-9a-f]{12}(:[a-z0-9._-]{1,24})?"' <<<"$k" | sed -E 's/^comment "nftban:fwd:route:(r-[0-9a-f]{12})(:([a-z0-9._-]+))?"$/\1:\3/')
    done
    return 0
}

# _nftban_fwd_route_subnet_check <recs> : 20_ FINAL §6 L2, read-only. v1.242: a row that names an
# interface which does not exist is MISSING, with or without a source. For each applied route
# row whose source is an address or prefix on a named in-interface, the source is compared with
# the interface's current addresses (scope link left out). One line per row, named by interface,
# subnet and ports only (C3): source inside / MISMATCH / MISSING / UNKNOWN. Never writes, never
# guesses: an address or interface list that cannot be read is UNKNOWN, never consistent.
_nftban_fwd_route_subnet_check() {
    local recs="$1" links addrs line tuple fam in src cur rc hit unk ifn kind addr rest
    local -a f=() la=()
    [[ $'\n'"$recs" == *$'\n'route\|* || "$recs" == route\|* ]] || return 0
    links=$(_nftban_fwd_links) || { echo "  UNKNOWN (cannot list interfaces: ip -o link failed)"; return 0; }
    addrs=$(ip -o addr show 2>/dev/null) || { echo "  UNKNOWN (cannot list addresses: ip -o addr failed)"; return 0; }
    mapfile -t la <<<"$links"
    _nftban_fwd_ids_prime "$recs" || true
    while IFS= read -r line; do
        [[ "$line" == route\|* ]] || continue
        IFS='|' read -r -a f <<<"$line"
        fam="${f[1]:-}" in="${f[2]:-}" src="${f[3]:-}"
        tuple="route $(_nftban_fwd_route_name "$line") IPv$fam $in $src -> ${f[4]:-} ${f[5]:-} ${f[6]:-} ${f[7]:-} ${f[8]:-}"
        for ifn in "$in" "${f[4]:-any}"; do
            [[ "$ifn" == any || "$ifn" == host ]] || _nftban_fwd_member "$ifn" "${la[@]}" || {
                echo "  $tuple: MISSING (no interface named $ifn: this row matches nothing)"
                continue 2
            }
        done
        [[ "$in" != any && "$src" != any && "${f[4]:-}" != host ]] || continue
        cur="" hit=0 unk=""
        while IFS=$' \t' read -r _ ifn kind addr rest; do
            [[ "${ifn%@*}" == "$in" && " $rest " != *" scope link "* ]] || continue
            [[ ( "$fam" == 4 && "$kind" == inet ) || ( "$fam" == 6 && "$kind" == inet6 ) ]] || continue
            cur+="${cur:+, }$addr"
            rc=0; _nftban_fwd_within "$fam" "$addr" "$src" || rc=$?
            if [[ $rc -eq 0 ]]; then hit=1; elif [[ $rc -eq 2 ]]; then unk="$addr"; fi
        done <<<"$addrs"
        if [[ $hit -eq 1 ]]; then echo "  $tuple: source inside $in ($cur)"
        elif [[ -n "$unk" ]]; then echo "  $tuple: UNKNOWN (address $unk on $in could not be compared)"
        elif [[ -z "$cur" ]]; then echo "  $tuple: MISMATCH: interface $in carries no IPv$fam address now; this row expects source $src"
        else echo "  $tuple: MISMATCH: interface $in now carries $cur; this row expects source $src"; fi
    done <<<"$recs"
    return 0
}

# _nftban_fwd_hostzone_wl_overlap <recs> : 32_ C-2, read-only. A whitelisted source is accepted
# before the host zone (the whitelist is trusted everywhere; OPEN-S4-1 keeps that order). For each
# host-zone interface, the kernel whitelist sets (read with the existing reader
# _nftban_wl_read_kernel_set, lib/whitelist_members.sh) are compared with the interface's current
# addresses (scope link left out). One line per whitelisted address or prefix that lies inside,
# or covers, the interface's subnet. Host-owned addresses are not loaded into the whitelist sets
# (v1.238.4), so the host's own bridge address does not show here. Never guesses: a set, the
# address list or a comparison that cannot be read is an UNKNOWN line, never "no overlap".
_nftban_fwd_hostzone_wl_overlap() {
    local recs="$1" zones z addrs w4="-" w6="-" wl fam mem m ifn kind addr rest r1 r2
    zones=$(printf '%s\n' "$recs" | awk -F'|' '$1 == "hostzone" && $2 != "" {print $2}' | LC_ALL=C sort -u)
    [[ -n "$zones" ]] || return 0
    if ! declare -F _nftban_wl_read_kernel_set >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/whitelist_members.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/whitelist_members.sh" 2>/dev/null || true
    fi
    if ! declare -F _nftban_wl_read_kernel_set >/dev/null 2>&1; then
        echo "  UNKNOWN (the whitelist reader could not be loaded)"; return 0
    fi
    addrs=$(ip -o addr show 2>/dev/null) || { echo "  UNKNOWN (cannot list addresses: ip -o addr failed)"; return 0; }
    # The reader splits "<family> <table>" on spaces; the CLI runs with IFS=$'\n\t'.
    w4=$(IFS=$' \t\n' _nftban_wl_read_kernel_set "ip nftban" whitelist_ipv4) || w4="-"
    w6=$(IFS=$' \t\n' _nftban_wl_read_kernel_set "ip6 nftban" whitelist_ipv6) || w6="-"
    while IFS= read -r z; do
        while IFS=$' \t' read -r _ ifn kind addr rest; do
            [[ "${ifn%@*}" == "$z" && " $rest " != *" scope link "* ]] || continue
            case "$kind" in
                inet) fam=4 wl="$w4" ;;
                inet6) fam=6 wl="$w6" ;;
                *) continue ;;
            esac
            if [[ "$wl" == - ]]; then
                echo "  host zone $z: UNKNOWN (the IPv$fam whitelist set could not be read)"; continue
            fi
            while IFS= read -r mem; do
                [[ -n "$mem" ]] || continue
                m="$mem"; [[ "$m" == */* ]] || m+="/$(( fam == 4 ? 32 : 128 ))"
                r1=0; _nftban_fwd_within "$fam" "$addr" "$m" || r1=$?
                r2=0; _nftban_fwd_within "$fam" "$m" "$addr" || r2=$?
                if [[ $r1 -eq 0 ]]; then
                    echo "  host zone $z: whitelisted $mem is inside $z ($addr): accepted before the zone"
                elif [[ $r2 -eq 0 ]]; then
                    echo "  host zone $z: whitelisted $mem covers $z ($addr): every source on $z is accepted before the zone"
                elif [[ $r1 -eq 2 || $r2 -eq 2 ]]; then
                    echo "  host zone $z: UNKNOWN (whitelisted $mem could not be compared with $addr)"
                fi
            done <<<"$wl"
        done <<<"$addrs"
    done <<<"$zones"
    return 0
}

# _nftban_fwd_has_arg <flag> <args...> : rc 0 when the flag is one of the args.
_nftban_fwd_has_arg() { local x="$1" a; shift; for a in "$@"; do [[ "$a" == "$x" ]] && return 0; done; return 1; }

# _nftban_fwd_port_in <port> <ports> : rc 0 when the port is in a row's ports (any, N, N-M, list).
# No shared equivalent exists (checked 2026-12-15: lib/ and core/ have no port-in-list matcher for
# the route-row ports syntax), so this stays local to the forward library.
_nftban_fwd_port_in() {
    local p="$1" item
    [[ "$2" == any ]] && return 0
    local IFS=,
    for item in $2; do
        if [[ "$item" == *-* ]]; then (( p >= ${item%-*} && p <= ${item#*-} )) && return 0
        elif [[ "$item" == "$p" ]]; then return 0; fi
    done
    return 1
}

# _nftban_fwd_hostzone_preview <if> <records> : 32_ §1 / 20_ §4 enable path. Lists the host's
# listeners that would stop answering from <if> (no accept row for <if> covers them), then
# says how to write the zone. Writes nothing.
_nftban_fwd_hostzone_preview() {
    local ifn="$1" recs="$2" ls line pr po ad cov n=0 k t
    local -a f=()
    echo "Preview: host zone on $ifn (nothing written)."
    echo "  With the zone ON, traffic from $ifn to this host's own addresses is accepted only by host"
    echo "  rows for $ifn (--in $ifn --out host); everything else from $ifn to the host is dropped."
    echo "  Established flows, ICMP errors and IPv6 neighbour discovery keep working; bans still apply;"
    echo "  a whitelisted source is accepted before the zone (the whitelist is trusted everywhere)."
    # Listeners come from the existing port-report reader (nftban_port_gather_listeners,
    # core/nftban_report_port.sh), run in a subshell so its strict mode and globals stay there.
    # Loopback-only listeners are left out (not reachable from a bridge). No reader, or no
    # listener source that could run = UNKNOWN, never "nothing listens".
    # shellcheck disable=SC1090,SC2030,SC2031
    if ! ls=$(
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_report_port.sh" >/dev/null 2>&1 || exit 1
            declare -F nftban_port_gather_listeners >/dev/null 2>&1 || exit 1
            nftban_port_gather_listeners >/dev/null 2>&1 || exit 1
            [[ "${NFTBAN_PORT_LISTEN_STATE:-}" == read ]] || exit 1
            for k in "${!NFTBAN_PORT_BIND_ADDR[@]}"; do
                ad="${NFTBAN_PORT_BIND_ADDR[$k]}"
                [[ "$ad" == 127.* || "$ad" == ::1 ]] && continue
                t="${k#*_}"; printf '%s %s %s\n' "${k%%_*}" "${t%%_*}" "$ad"
            done
            # v1.243: every address of a port with several sockets (sort -u below drops repeats)
            for k in "${!NFTBAN_PORT_BINDS[@]}"; do
                while IFS= read -r ad; do
                    [[ -z "$ad" || "$ad" == 127.* || "$ad" == ::1 ]] && continue
                    printf '%s %s %s\n' "${k##*_}" "${k%%_*}" "$ad"
                done < <(printf '%s\n' "${NFTBAN_PORT_BINDS[$k]}" | tr ' ' '\n')
            done
        ); then
        echo "  Listeners: UNKNOWN (the listener reader could not run ss or a fallback): check them before you confirm."
    else
        echo "  Host listeners that would STOP answering from $ifn:"
        # The listener lines are "<proto> <port> <addr>"; the CLI runs with IFS=$'\n\t'.
        while IFS=$' \t\n' read -r pr po ad; do
            [[ -n "$po" ]] || continue
            cov=0
            while IFS= read -r line; do
                [[ "$line" == route\|* ]] || continue
                IFS='|' read -r -a f <<<"$line"
                [[ "${f[2]}" == "$ifn" && "${f[4]}" == host && "${f[8]}" == accept ]] || continue
                [[ "${f[6]}" == any || "${f[6]}" == "$pr" ]] || continue
                _nftban_fwd_port_in "$po" "${f[7]}" && { cov=1; break; }
            done <<<"$recs"
            [[ $cov -eq 1 ]] && continue
            printf '    %s %s (bound to %s)\n' "$pr" "$po" "$ad"; n=$((n + 1))
        done < <(sort -u <<<"$ls")
        [[ $n -gt 0 ]] || echo "    none (every listener is covered by a host accept row for $ifn)"
    fi
    ls=$(_nftban_fwd_hostzone_wl_overlap "hostzone|$ifn")
    [[ -z "$ls" ]] || printf '%s\n' "$ls"
    echo "  To write it: nftban firewall forward allow hostzone $ifn --confirm"
    echo "  Then apply:  nftban firewall rebuild --confirm"
}

nftban_forward_usage() {
    cat <<'USAGE'
Usage: nftban firewall forward <command>

  status                         read-only: policy, stored allows, managed and UNMANAGED
                                 rules in the nftban forward chain, bridges, uplinks,
                                 published ports and NFTBan's verdict for each
  list                           print the stored allows (/etc/nftban/forward.d/forward.conf)
  allow egress <bridge>  [--comment TEXT]   let a Docker bridge (docker0, br-<12 hex>) reach the uplinks:
                                 every destination, protocol and port. A bridge with a name of
                                 your own takes a route row instead (allow route --in <bridge>)
  allow uplink <iface>   [--comment TEXT]   an interface container egress may leave by
  allow publish <port>/<tcp|udp> --from <addr|prefix|any> --family 4|6 [--comment TEXT]
                                 open one published host port to one source (per family)
  allow route --family 4|6 --in IF|any [--from SRC|any] --out IF|host|any [--to DST|any]
              --proto tcp|udp|icmp|any [--port PORTS|any] --action accept|drop
              [--label NAME] [--comment TEXT]
                                 v1.241: one generic row (in-interface + source -> out-interface +
                                 destination -> protocol -> ports -> action). PORTS: N, N-M or a
                                 list of up to 16. Refused: --in any with --out any; the same
                                 interface on both sides unless it is a Linux bridge (traffic between
                                 containers of one network, row 1288); --from with --in any;
                                 --to with --out host; ports without tcp/udp; more than 256 rows
                                 per family. A rebuild applies the rows: drop rows before accept
                                 rows, both before the egress/publish allows (an explicit drop
                                 narrows an egress allow). Established flows continue; a new drop
                                 row affects new flows. Rows with --out host (v1.241 S4) govern
                                 traffic from --in to this host itself: a drop row always applies;
                                 an accept row applies once --in has a host zone. Refused with
                                 --out host: --in any, and an uplink as --in. Each row has an id
                                 r-<12 hex> derived from its tuple (stable when other rows change);
                                 --label NAME (1-24 of a-z 0-9 . _ -) is shown next to it and in the
                                 nft rule tag nftban:fwd:route:<id>[:<label>]. To change a label:
                                 remove the row and allow it again (the id stays the same).
  allow hostzone <iface> [--confirm]
                                 v1.241: traffic from <iface> to this host is accepted only by host
                                 rows for <iface> (--out host); the rest is dropped. Without
                                 --confirm: a preview of the host listeners that would stop
                                 answering from <iface>; nothing is written. Refused on an uplink.
  remove egress|uplink|publish|hostzone ...  same keys as allow
  remove route --family … --in … [--from …] --out … [--to …] --proto … [--port …]
                                 the row's key (no --action: one key has one action)
  migrate [--confirm <plan id>]  map UNMANAGED forward rules to stored allows (shows every
                                 behaviour difference; writes only with the plan's id)

Writing commands only change the store. Apply with:
  nftban firewall rebuild --confirm      (pending change, rolled back unless confirmed)
Policy (v1.241): forwarded traffic is dropped unless allowed here. Bans (manual, CIDR, feed,
GeoBan) apply to WAN ingress only; traffic entering from internal interfaces is governed by
the port/route rows above.
Whitelist scope: on host input a whitelisted source is accepted before any ban, rate limit or
port rule. On forwarded traffic it is only exempt from the bans: it is never accepted here,
and a port/route row that denies it still denies it.
Rows are keyed by interface name. Docker recreates br-<id> on compose down/up; set a name of your
own (driver_opts com.docker.network.bridge.name) and allow it with a route row, or re-add the rows
for the new bridge:
  nftban firewall forward allow route --family 4 --in <bridge> --out <uplink> --proto any --action accept
USAGE
}

nftban_forward_list() {
    local recs rc=0
    recs=$(nftban_forward_records) || rc=$?
    [[ $rc -eq 2 ]] && return 2
    echo "Stored forwarding allows: $(nftban_forward_store_path)"
    if [[ -z "$recs" ]]; then echo "  (none: nothing is forwarded)"; return 0; fi
    printf '%s\n' "$recs" | awk -F'|' '
        $1=="egress"  {printf "  egress   %-16s %s\n", $2, $3}
        $1=="uplink"  {printf "  uplink   %-16s %s\n", $2, $3}
        $1=="publish" {printf "  publish  %s/%s from %s (IPv%s)  %s\n", $3, $2, $5, $4, $6}
        $1=="hostzone" {printf "  hostzone %-16s %s\n", $2, $3}
        '
    # v1.241 rule identity: each route row with its id (the nft rule tag) and label.
    local _rl _rt
    local -a _rf=()
    _nftban_fwd_ids_prime "$recs" || true
    while IFS= read -r _rl; do
        [[ "$_rl" == route\|* ]] || continue
        IFS='|' read -r -a _rf <<<"$_rl"
        _rt=$(nftban_forward_route_id "$_rl" 2>/dev/null) || _rt="r-UNKNOWN"
        printf '  route %s  %s  IPv%s  %s %s -> %s %s  %s %s  %s  %s\n' "$_rt" "${_rf[11]:--}" "${_rf[1]}" "${_rf[2]}" "${_rf[3]}" \
            "${_rf[4]}" "${_rf[5]}" "${_rf[6]}" "${_rf[7]}" "${_rf[8]}" "${_rf[9]:-}"
    done <<<"$recs"
    if [[ $'\n'"$recs" == *$'\n'route\|* ]]; then
        echo "  Route rows are applied at rebuild: drop rows first, then accept rows, both before the egress/publish allows."
        local _l _host=0
        local -a _lf=()
        while IFS= read -r _l; do
            IFS='|' read -r -a _lf <<<"$_l"
            [[ "${_lf[0]:-}" == route && "${_lf[4]:-}" == host ]] && { _host=1; break; }
        done <<<"$recs"
        if [[ $_host -eq 1 ]]; then
            echo "  Route rows with out-interface host apply to traffic to this host: drop rows always, accept rows only on an interface with a host zone."
        fi
    fi
}

# _nftban_fwd_parse_key <allow|remove> <args...> : prints the record key, rc 1 on bad args.
# Sets _FWD_COMMENT.
_nftban_fwd_parse_key() {
    local verb="$1" kind="${2:-}"; shift 2 2>/dev/null || true
    local from="" fam="" pp="" iface="" in="" out="" to="" proto="" port="" action=""
    _FWD_COMMENT=""
    case "$kind" in
        egress|uplink|hostzone) iface="${1:-}"; shift || true ;;
        publish) pp="${1:-}"; shift || true ;;
        route) ;;
        *) echo "nftban: forward $verb: expected egress|uplink|publish|route|hostzone" >&2; return 1 ;;
    esac
    while [[ $# -gt 0 ]]; do
        if [[ "$kind:$verb:$1" == hostzone:allow:--confirm ]]; then shift; continue; fi
        [[ "$1" == --* ]] || { echo "nftban: forward $verb: unknown argument '$1'" >&2; return 1; }
        [[ $# -ge 2 ]] || { echo "nftban: forward $verb: $1 needs a value" >&2; return 1; }
        case "$kind:$1" in
            *:--from) from="$2" ;;
            *:--family) fam="$2" ;;
            *:--comment) _FWD_COMMENT="$2" ;;
            route:--in) in="$2" ;;
            route:--out) out="$2" ;;
            route:--to) to="$2" ;;
            route:--proto) proto="$2" ;;
            route:--port) port="$2" ;;
            route:--action) action="$2" ;;
            route:--label) [[ "$verb" == allow ]] || { echo "nftban: forward remove route: no --label (the key is the tuple; the label is not part of it)" >&2; return 1; } ;;
            *) echo "nftban: forward $verb: unknown argument '$1'" >&2; return 1 ;;
        esac
        shift 2
    done
    if [[ "$kind" == route ]]; then
        [[ -n "$fam" && -n "$in" && -n "$out" && -n "$proto" ]] || { echo "nftban: forward $verb route: --family, --in, --out and --proto are required" >&2; return 1; }
        if [[ "$verb" == allow ]]; then
            [[ -n "$action" ]] || { echo "nftban: forward allow route: --action accept|drop is required" >&2; return 1; }
        else
            [[ -z "$action" ]] || { echo "nftban: forward remove route: no --action (the key is the tuple; one key has one action)" >&2; return 1; }
        fi
        # Canonical ports: items sorted by first port, duplicates dropped (one text per tuple).
        [[ -z "$port" || "$port" == any ]] || port=$(printf '%s\n' "${port//,/$'\n'}" | sort -t- -k1,1n -k2,2n -u | paste -sd, -)
        printf 'route|%s|%s|%s|%s|%s|%s|%s' "$fam" "$in" "${from:-any}" "$out" "${to:-any}" "$proto" "${port:-any}"
        [[ "$verb" == allow ]] && printf '|%s' "$action"
        return 0
    fi
    case "$kind" in
        egress|uplink|hostzone) [[ -n "$iface" ]] || { echo "nftban: forward $verb $kind: interface required" >&2; return 1; }
                       printf '%s|%s' "$kind" "$iface" ;;
        publish) [[ "$pp" =~ ^([0-9]+)/(tcp|udp)$ ]] || { echo "nftban: forward $verb publish: expected <port>/<tcp|udp>" >&2; return 1; }
                 [[ -n "$from" && -n "$fam" ]] || { echo "nftban: forward $verb publish: --from and --family are required" >&2; return 1; }
                 printf 'publish|%s|%s|%s|%s' "${BASH_REMATCH[2]}" "${BASH_REMATCH[1]}" "$fam" "$from" ;;
    esac
}

nftban_forward_allow_remove() {
    local verb="$1"; shift
    local key rc kind
    [[ $(id -u) -eq 0 ]] || { echo "nftban: forward $verb: root required (writes $(nftban_forward_store_path))" >&2; return 1; }
    key=$(_nftban_fwd_parse_key "$verb" "$@") || return 1
    # The parser runs in a command substitution, so its _FWD_COMMENT never reaches this shell
    # (v1.235 Docker lab: every `forward allow` without --comment died "_FWD_COMMENT: unbound
    # variable", and a given --comment was dropped). Read it here.
    local _FWD_COMMENT="" _FWD_LABEL="" _fa _fprev=""
    for _fa in "$@"; do
        [[ "$_fprev" == --comment ]] && _FWD_COMMENT="$_fa"
        [[ "$_fprev" == --label ]] && _FWD_LABEL="$_fa"
        _fprev="$_fa"
    done
    kind="${key%%|*}"
    if [[ "$verb" == allow && "$kind" == egress ]] && ! nftban_forward_recognised_bridge "${key#egress|}"; then
        echo "nftban: refused: '${key#egress|}' is not a recognised and tested bridge for an egress allow (docker0, br-<12 hex>)" >&2
        echo "  A bridge with another name (a name set in the compose file) is allowed with a route row:" >&2
        echo "  $(_nftban_fwd_route_advice "${key#egress|}")" >&2
        return 1
    fi
    if [[ "$verb" == allow ]]; then
        if [[ "$kind" == route ]]; then
            local why _rk=()
            why=$(nftban_forward_valid_record "$key") || { echo "nftban: $why" >&2; return 1; }
            IFS='|' read -r -a _rk <<<"$key"
            if [[ "${_rk[2]}" == "${_rk[4]}" ]]; then
                local _sups=() _sl
                while IFS= read -r _sl; do [[ "$_sl" == uplink\|* ]] && { _sl="${_sl#uplink|}"; _sups+=("${_sl%%|*}"); }; done \
                    <<<"$(nftban_forward_records 2>/dev/null || true)"
                if why=$(_nftban_fwd_same_if_problem "${_rk[2]}" "${_sups[@]}"); then echo "nftban: refused: $why" >&2; return 1; fi
                [[ -d "${NFTBAN_SYS_CLASS_NET:-/sys/class/net}/${_rk[2]}/bridge" ]] || {
                    echo "nftban: refused: ${_rk[2]} is not a Linux bridge on this host now (a same-interface row is written only for an existing bridge)" >&2; return 1; }
            fi
        fi
        # v1.241 S4 (32_ C-5): no host row or host zone on a declared uplink, and no uplink that
        # already has one (either way a host-wide input change; the render refuses it too).
        local _ups _l _hif="" _uf=() _clash=""
        _ups=$(nftban_forward_records 2>/dev/null) || _ups=""
        IFS='|' read -r -a _uf <<<"$key"
        # v1.241 row 1294 (lead GO 2026-12-16): a route in-interface or host zone joins the internal
        # classification unless it is a declared uplink; on the default-route (WAN) interface that
        # would silently exempt WAN traffic from feed/CIDR bans. Refused; never classified silently.
        local _ain="" _drs _drrc=0 _isup=0
        if [[ "$kind" == hostzone ]]; then _ain="${_uf[1]:-}"
        elif [[ "$kind" == route && "${_uf[2]:-}" != any ]]; then _ain="${_uf[2]:-}"; fi
        if [[ -n "$_ain" ]]; then
            while IFS= read -r _l; do [[ "$_l" == "uplink|$_ain|"* || "$_l" == "uplink|$_ain" ]] && _isup=1; done <<<"$_ups"
            if [[ $_isup -eq 0 ]]; then
                _drs=$(_nftban_fwd_default_route_ifaces) || _drrc=$?
                if [[ $_drrc -ne 0 ]]; then
                    echo "nftban: refused: the default route could not be read (UNKNOWN), so it is not known whether $_ain is the WAN interface; nothing was written" >&2
                    return 1
                fi
                if grep -qxF -- "$_ain" <<<"$_drs"; then
                    echo "nftban: refused: $_ain carries the default route and is not a declared uplink; as a route/host-zone in-interface it would be classified internal and feed/CIDR bans would not apply to forwarded traffic from it. Declare it first: nftban firewall forward allow uplink $_ain" >&2
                    return 1
                fi
            fi
        fi
        if [[ "$kind" == hostzone ]]; then _hif="${_uf[1]}"
        elif [[ "$kind" == route && "${_uf[4]:-}" == host ]]; then _hif="${_uf[2]}"; fi
        if [[ -n "$_hif" ]]; then
            [[ $'\n'"$_ups"$'\n' == *$'\n'"uplink|$_hif"[$'|\n']* ]] && _clash="$_hif"
        elif [[ "$kind" == uplink ]]; then
            while IFS= read -r _l; do
                IFS='|' read -r -a _uf <<<"$_l"
                # An empty store yields one empty line (no fields): read every field with a default.
                if [[ "${_uf[0]:-}" == hostzone && "${_uf[1]:-}" == "${key#uplink|}" ]] \
                   || [[ "${_uf[0]:-}" == route && "${_uf[4]:-}" == host && "${_uf[2]:-}" == "${key#uplink|}" ]]; then _clash="${key#uplink|}"; break; fi
            done <<<"$_ups"
        fi
        if [[ -n "$_clash" ]]; then
            echo "nftban: refused: $_clash is an uplink and would carry a host zone or host row (a host-wide input change with lockout risk; not supported)" >&2
            return 1
        fi
        if [[ "$kind" == hostzone ]] && ! _nftban_fwd_has_arg --confirm "$@"; then
            _nftban_fwd_hostzone_preview "${key#hostzone|}" "$_ups"
            return 0
        fi
        nftban_forward_add "$key" "$_FWD_COMMENT" "$_FWD_LABEL"; rc=$?
        if [[ $rc -eq 0 && "$kind" == route ]]; then
            echo "Recorded: $key (rule $(nftban_forward_route_tag "$key|||$_FWD_LABEL"))"
        elif [[ $rc -eq 0 ]]; then echo "Recorded: $key"; fi
        [[ $rc -eq 0 && "$kind" == publish ]] && _nftban_fwd_publish_path_note "$key"
    else
        nftban_forward_remove "$key"; rc=$?
        [[ $rc -eq 0 ]] && echo "Removed: $key"
    fi
    local _kf=()
    IFS='|' read -r -a _kf <<<"$key"
    if [[ $rc -eq 0 && "$verb" == allow && "$kind" == route && "${_kf[4]:-}" == host && "${_kf[8]:-}" == accept ]] \
       && [[ $'\n'"$(nftban_forward_records 2>/dev/null || true)"$'\n' != *$'\n'"hostzone|${_kf[2]}"[$'|\n']* ]]; then
        echo "Stored only until ${_kf[2]} has a host zone (nftban firewall forward allow hostzone ${_kf[2]} --confirm). Without a zone the host answers ${_kf[2]} like any other source; an accept row opens nothing."
    elif [[ $rc -eq 0 ]]; then
        echo "Not applied yet. Apply with: nftban firewall rebuild --confirm"
    fi
    return $rc
}

# nftban_forward_published_dnat — THE reader of published ports (foreign DNAT rules), shared by
# `nftban firewall forward status` and the port report (core/nftban_report_port.sh).
# v1.241 Y1-b: Docker with the iptables backend (iptables-nft) writes its DNAT target as an
# xtables-compat expression. `nft -j` shows it as {"xt":{"type":"target","name":"DNAT"}} with NO
# destination (the text listing decodes it through libxtables; JSON does not). Measured on
# nft 1.0.9 and 1.1.6, Docker 29: DOCKER chain rule = match(iifname != <bridge>),
# match(<proto> dport <port>), counter, xt(target DNAT). The native form is {"dnat":{...}}.
# Input (stdin): `nft -j list ruleset` JSON. Output: one TSV line per published port, unique:
#   <family> <table> <proto|?> <port|?> <bridge|-> <target>
#   port: one line per number of a numeric dport or anonymous set of numbers; "?" when the
#         dport is absent, a range or a named set (not attributable);
#   bridge: the `iifname != <name>` match (Docker's bridge), "-" when absent;
#   target: <addr>[:<port>] (native dnat), "unknown (xt)" (xt target), "unknown" (native dnat
#           whose address is not a literal).
# rc 0: parsed (no output = no DNAT rule in a foreign table). rc 1: UNKNOWN (no jq, input not an
# nft JSON ruleset, or a jq error): the caller prints UNKNOWN, never "none".
nftban_forward_published_dnat() {
    local js
    command -v jq >/dev/null 2>&1 || return 1
    js=$(cat) || return 1
    # Empty input is not "no DNAT": jq exits 0 with no output on an empty stream.
    [[ $js =~ [^[:space:]] ]] || return 1
    jq -r '
        def isdnat: type == "object" and (has("dnat")
            or (has("xt") and (.xt | type) == "object" and .xt.type == "target"
                and ((.xt.name // "") | ascii_upcase) == "DNAT"));
        def target: if has("dnat") then
                (.dnat | if type != "object" then "unknown" else
                    ((.addr // null) as $a | (.port // null) as $p
                    | if ($a | type) == "string" then
                        ($a | if test(":") then "[" + . + "]" else . end)
                        + (if ($p | type) == "number" then ":" + ($p | tostring) else "" end)
                      else "unknown" end) end)
            else "unknown (xt)" end;
        if (.nftables | type) != "array" then error("not an nft JSON ruleset") else . end
        | [ .nftables[] | select(type == "object" and has("rule")) | .rule
            | select(.table != "nftban") | select((.expr | type) == "array")
            | select(any(.expr[]; isdnat)) | . as $r
            | ([.expr[] | select(isdnat)][0] | target) as $t
            | ([.expr[] | select(type == "object" and has("match")) | .match
                | select(.op == "!=" and (.left | type) == "object" and .left.meta.key? == "iifname")
                | .right | select(type == "string")][0] // "-") as $br
            | ([.expr[] | select(type == "object" and has("match")) | .match
                | select((.left | type) == "object" and .left.payload.field? == "dport")][0]) as $m
            | if $m == null then [$r.family, $r.table, "?", "?", $br, $t]
              else ($m.left.payload.protocol // "?") as $p
                | ($m.right | if type == "number" then tostring
                    elif type == "object" and (.set | type) == "array" and all(.set[]; type == "number")
                    then (.set[] | tostring) else "?" end) as $port
                | [$r.family, $r.table, $p, $port, $br, $t] end
          ] | unique | .[] | map(tostring) | @tsv' < <(printf '%s\n' "$js" 2>/dev/null) 2>/dev/null
}

# _nftban_fwd_enforcing : rc 0 when the nftban forward chain is loaded (forwarding policy is
# enforced now), rc 1 when it is not (inactive install, disabled, flushed). v1.241 C5: the
# status then speaks of what activation WOULD do.
_nftban_fwd_enforcing() {
    local e
    e=$(nft list chain ip nftban forward 2>&1 >/dev/null) && return 0
    # rc 1 only for an ABSENT chain or table; any other read failure is UNKNOWN (rc 2), never
    # "not active" (nft-parser contract: unknown never becomes known absent).
    [[ "$e" == *"No such file or directory"* ]] && return 1
    return 2
}

# _nftban_fwd_xt_target <family> <table> <proto> <port> : v1.241 C5. Docker's iptables-nft DNAT
# is an xt target in JSON; the text listing decodes it ("dnat to 192.0.2.66:80"). Prints the
# target when the table's text shows exactly ONE distinct dnat target for "<proto> dport
# <port>"; prints nothing (UNKNOWN stays) otherwise. Read-only.
_nftban_fwd_xt_target() {
    nft list table "$1" "$2" 2>/dev/null | awk -v m="$3 dport $4" '
        index($0, m " ") || $0 ~ (m "$") {
            for (i = 1; i < NF; i++) if ($i == "dnat" && $(i+1) == "to") { t[$(i+2)] = 1 } }
        END { n = 0; for (k in t) { n++; v = k } if (n == 1) print v }'
}

# _nftban_fwd_target_subnet <addr> : v1.241 C5. The bridge and its kernel subnet that hold a
# DNAT target address ("br-app0 192.0.2.64/26"); nothing when it cannot be determined.
_nftban_fwd_target_subnet() {
    local a="${1%:*}" dev net fam=-4
    a="${a#[}"; a="${a%]}"
    [[ "$a" == *:* ]] && fam=-6
    [[ "$1" == \[* ]] && { a="${1#[}"; a="${a%%]*}"; fam=-6; }
    dev=$(ip "$fam" -o route get "$a" 2>/dev/null | awk '!d {for (i = 1; i < NF; i++) if ($i == "dev") {print $(i+1); d = 1; break}}') || dev=""
    [[ -n "$dev" ]] || return 0
    net=$(ip "$fam" -o route show dev "$dev" proto kernel 2>/dev/null | awk '!n && $1 !~ /^fe80/ {print $1; n = 1}') || net=""
    [[ -n "$net" ]] && printf '%s %s' "$dev" "$net"
    return 0
}

# v1.241 N-6 + Y1-b: the ONE read of published ports, parsed by the ONE reader above. Used by
# `forward status` and by `forward allow publish`. stdout = the reader's TSV.
# rc 0 = parsed; 2 = jq not available; 3 = JSON ruleset read failed; 4 = JSON could not be parsed.
_nftban_fwd_read_published() {
    local js
    command -v jq >/dev/null 2>&1 || return 2
    js=$(nft -j list ruleset 2>/dev/null) || return 3
    nftban_forward_published_dnat < <(printf '%s\n' "$js" 2>/dev/null) || return 4
}
_nftban_fwd_unknown_why() {
    case "$1" in 2) echo "jq not available" ;; 3) echo "JSON ruleset read failed" ;; *) echo "ruleset JSON could not be parsed" ;; esac
}

# v1.241 N-6 (FWD-PUBLISH-FAMILY6-ACCEPTED-BUT-INEFFECTIVE): one line per stored publish allow
# that has NO DNAT of its own family for its port: the forward allow then has no effect.
#   <records> <reader TSV: family table proto port bridge target>
_nftban_fwd_publish_without_dnat() {
    awk -F'|' -v dn="$2" '
        BEGIN { n = split(dn, L, "\n")
                for (i = 1; i <= n; i++) { split(L[i], c, "\t")
                    if (c[1] == "ip" || c[1] == "inet")  have["4|" c[3] "|" c[4]] = 1
                    if (c[1] == "ip6" || c[1] == "inet") have["6|" c[3] "|" c[4]] = 1 } }
        $1 == "publish" && !(($4 "|" $2 "|" $3) in have) {
            if ($4 == "6") print $3 "/" $2 " IPv6 allow from " $5 " has NO EFFECT: there is no IPv6 DNAT for this port. Docker serves IPv6 clients of a network without IPv6 through docker-proxy on the host input path, which a forward allow does not open."
            else print $3 "/" $2 " IPv4 allow from " $5 " has no effect now: there is no IPv4 DNAT for this port (no running container publishes it)." }' <<<"$1"
}

# After `allow publish`: say at once when the allow cannot take effect (never refuses: the
# container may be started later).
_nftban_fwd_publish_path_note() {
    local key="$1" dn drc=0 msg port proto fam from
    IFS='|' read -r _ proto port fam from <<<"$key"
    dn=$(_nftban_fwd_read_published) || drc=$?
    if [[ $drc -ne 0 ]]; then
        echo "Note: whether an IPv${fam} DNAT exists for ${port}/${proto} is UNKNOWN ($(_nftban_fwd_unknown_why "$drc"))."
        return 0
    fi
    msg=$(_nftban_fwd_publish_without_dnat "$key" "$dn")
    [[ -n "$msg" ]] || return 0
    echo "WARNING: $msg"
    if [[ "$fam" == 6 ]]; then
        echo "  To reach it over IPv6 through the forward policy: enable IPv6 on the Docker network (Docker then adds an IPv6 DNAT and this allow applies)."
        if [[ "$from" == any ]]; then echo "  Or open the host input path for every source instead: nftban port add ${port} ${proto} in"
        else echo "  Or open the host input path for this source instead: nftban port allow add ${port} from ${from} --proto ${proto}"; fi
    fi
}

# _nftban_fwd_fib_supported: v1.241. The anti-spoof rules look up the route back to the source
# (fib saddr . iif oif) in the forward chain and in a chain reached from input. Some kernels accept
# that lookup only in prerouting (measured: Ubuntu 22.04, 5.15) and then refuse the ENTIRE ruleset.
# Checked with nft -c (nothing is loaded). Returns 1 only when the kernel says "not supported"; an
# answer that could not be obtained keeps the rules, and the validation that follows decides.
_nftban_fwd_fib_supported() {
    if [[ -z "${_NFTBAN_FWD_FIB:-}" ]]; then
        local r='iifname "lo" fib saddr . iif oif missing counter drop' t f err=""
        for f in ip ip6; do
            t+="table $f nftban_fib_check { chain z { $r; }; chain i { type filter hook input priority 0; jump z; }; chain f { type filter hook forward priority 0; $r; }; }"$'\n'
        done
        _NFTBAN_FWD_FIB=yes
        if ! err=$(printf '%s' "$t" | LC_ALL=C nft -c -f - 2>&1); then
            if [[ "$err" == *"not permitted"* || "$err" == *ermission* ]] && command -v unshare >/dev/null 2>&1; then
                err=$(printf '%s' "$t" | LC_ALL=C unshare -rn nft -c -f - 2>&1) || true
            fi
            [[ "$err" == *"Operation not supported"* ]] && _NFTBAN_FWD_FIB=no
        fi
    fi
    [[ "$_NFTBAN_FWD_FIB" == yes ]]
}

# _nftban_fwd_publish_sources <records> <proto> <port> <nft family> : the sources with a stored
# publish allow for this published port (v1.241 N-6: only allows of the DNAT's own family; inet = both).
_nftban_fwd_publish_sources() {
    printf '%s\n' "$1" | awk -F'|' -v p="$2" -v n="$3" -v f="$4" '$1=="publish" && $2==p && $3==n && (f=="inet" || (f=="ip" && $4=="4") || (f=="ip6" && $4=="6")) {print $5" (IPv"$4")"}' | paste -sd, - || true
}

# nftban_forward_verdict : the short form of `nftban firewall forward status` for `nftban status`.
# Read-only, same readers. One line "key=value" each:
#   ipv4 / ipv6              on | off | unknown      (kernel forwarding switch)
#   policy_ipv4 / policy_ipv6  drop | accept | absent | unknown   (NFTBan forward chain)
#   allows                   stored allow rows that open forwarded traffic, or unknown
#   published / blocked      published ports, and those without a stored allow under a drop policy;
#                            numbers or unknown;  blocked_ports  their names (port/proto, by comma)
#   verdict                  off | ok | blocked | nothing_allowed | not_protected | unknown
nftban_forward_verdict() {
    local fam v sw on=0 unk=0 open=0 dn drc=0 recs rrc=0 allows=unknown pub=unknown nblk=unknown blk=""
    local f _t p port _r
    local -A sws=() pol=()
    for fam in ip ip6; do
        if [[ "$fam" == ip ]]; then sw="${NFTBAN_PROC_SYS_NET:-/proc/sys/net}/ipv4/ip_forward"
        else sw="${NFTBAN_PROC_SYS_NET:-/proc/sys/net}/ipv6/conf/all/forwarding"; fi
        v=""; [[ -r "$sw" ]] && read -r v < "$sw" || true
        case "$v" in 0) sws[$fam]=off ;; [1-9]*) sws[$fam]=on; on=1 ;; *) sws[$fam]=unknown ;; esac
        # No IPv6 in this kernel: nothing is forwarded.
        [[ "$fam" == ip6 && ! -e "${NFTBAN_PROC_SYS_NET:-/proc/sys/net}/ipv6" ]] && sws[$fam]=off
        [[ "${sws[$fam]}" == unknown ]] && unk=1
        if v=$(nft list chain "$fam" nftban forward 2>&1); then
            if [[ "$v" =~ policy\ ([a-z]+) ]]; then pol[$fam]="${BASH_REMATCH[1]}"; else pol[$fam]=unknown; fi
        elif [[ "$v" == *"No such file or directory"* ]]; then pol[$fam]=absent
        else pol[$fam]=unknown; fi
        [[ "${sws[$fam]}" == on ]] || continue
        case "${pol[$fam]}" in drop) ;; unknown) unk=1 ;; *) open=1 ;; esac
    done
    printf 'ipv4=%s\nipv6=%s\npolicy_ipv4=%s\npolicy_ipv6=%s\n' "${sws[ip]}" "${sws[ip6]}" "${pol[ip]}" "${pol[ip6]}"
    if (( on )); then
        recs=$(nftban_forward_records 2>/dev/null) || rrc=$?
        if (( rrc == 0 )); then
            allows=$(awk -F'|' '$1=="egress" || $1=="publish" || ($1=="route" && $9=="accept") {n++} END {print n+0}' <<<"$recs")
        else unk=1; fi
        dn=$(_nftban_fwd_read_published) || drc=$?
        if (( drc != 0 )); then unk=1
        else
            pub=0; nblk=0
            while IFS=$'\t' read -r f _t p port _r; do
                [[ -n "$f" ]] || continue
                pub=$((pub + 1))
                if [[ ! "$port" =~ ^[0-9]+$ ]] || (( rrc != 0 )); then unk=1; nblk=unknown; continue; fi
                [[ -n "$(_nftban_fwd_publish_sources "$recs" "$p" "$port" "$f")" ]] && continue
                # inet DNAT serves both families: judged by the IPv4 chain, as forward status does.
                [[ "$f" == ip6 ]] && v="${pol[ip6]}" || v="${pol[ip]}"
                [[ "$v" == drop ]] || continue
                [[ ",$blk," == *",$port/$p,"* ]] || blk+="${blk:+,}$port/$p"
                [[ "$nblk" == unknown ]] || nblk=$((nblk + 1))
            done <<<"$dn"
        fi
    fi
    printf 'allows=%s\npublished=%s\nblocked=%s\nblocked_ports=%s\n' "$allows" "$pub" "$nblk" "$blk"
    if (( ! on && ! unk )); then v=off
    elif (( open )); then v=not_protected
    elif [[ -n "$blk" ]]; then v=blocked
    elif (( unk )); then v=unknown
    elif [[ "$allows" == 0 ]]; then v=nothing_allowed
    else v=ok; fi
    printf 'verdict=%s\n' "$v"
}

nftban_forward_status() {
    local fam out rc tag untag recs _k4="-" _k6="-"
    echo "NFTBan forwarding (v1.241): forwarded traffic is dropped unless allowed below;"
    echo "  bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only; traffic entering from internal"
    echo "  interfaces is governed by the port/route rows; whitelisted sources are exempt from bans."
    echo ""
    nftban_forward_list || echo "  forward store: UNKNOWN (unreadable)"
    echo ""
    echo "Kernel (nftban forward chain):"
    for fam in ip ip6; do
        if ! out=$(nft -a list chain "$fam" nftban forward 2>&1); then
            case "$out" in
                *"No such file or directory"*) echo "  $fam: no nftban forward chain"
                    if [[ "$fam" == ip ]]; then _k4=""; else _k6=""; fi ;;
                *) echo "  $fam: UNKNOWN (read failed: ${out%%$'\n'*})";;
            esac
            continue
        fi
        if [[ "$fam" == ip ]]; then _k4="$out"; else _k6="$out"; fi
        # v1.241 S4: host rows are in chain fwd_hostzone; their state is read with the forward
        # chain's (absent chain = no host rows; any other read failure = UNKNOWN).
        local _hz _hzrc=0
        _hz=$(nft -a list chain "$fam" nftban fwd_hostzone 2>&1) || _hzrc=$?
        if [[ $_hzrc -eq 0 ]]; then
            if [[ "$fam" == ip ]]; then _k4+=$'\n'"$_hz"; else _k6+=$'\n'"$_hz"; fi
        elif [[ "$_hz" != *"No such file or directory"* ]]; then
            if [[ "$fam" == ip ]]; then _k4="-"; else _k6="-"; fi
        fi
        rc=""; [[ "$out" =~ policy\ ([a-z]+) ]] && rc="${BASH_REMATCH[1]}"
        tag=$(printf '%s\n' "$out" | grep -cF 'comment "nftban:fwd:' || true)
        untag=$(printf '%s\n' "$out" | grep -E '# handle [0-9]+$' | grep -vE '^[[:space:]]*(table|chain)[[:space:]]' | grep -vF 'comment "nftban:fwd:' || true)
        echo "  $fam: policy ${rc:-UNKNOWN}, ${tag} NFTBan rule(s)"
        # v1.241 N-5: unverified is not protected; a policy other than drop is a violation.
        if [[ -z "$rc" ]]; then echo "  $fam: forwarding protection UNKNOWN (policy not readable)"
        elif [[ "$rc" != drop ]]; then echo "  $fam: NOT PROTECTED: forwarded traffic is accepted unless a rule drops it (policy $rc, expected drop). Fix: nftban firewall rebuild --confirm"; fi
        if [[ -n "$untag" ]]; then
            echo "  $fam: UNMANAGED rule(s) (not created by NFTBan; rebuild/reset/reload/restore/takeover, update and package upgrade STOP until they are migrated: nftban firewall forward migrate):"
            printf '%s\n' "$untag" | sed 's/^[[:space:]]*/      /'
        fi
    done
    # v1.241 rule identity (owner 2026-12-15): each route row, Rule/Label | Policy | State.
    recs=$(nftban_forward_records 2>/dev/null || true)
    local _c4="-" _c6="-"
    if [[ $'\n'"$recs" == *$'\n'route\|* ]]; then
        [[ "$_k4" == - ]] || _c4=$(_nftban_fwd_route_counters ip) || _c4="-"
        [[ "$_k6" == - ]] || _c6=$(_nftban_fwd_route_counters ip6) || _c6="-"
    fi
    out=$(_nftban_fwd_route_state "$recs" "$_k4" "$_k6" "$_c4" "$_c6")
    if [[ -n "$out" ]]; then
        echo ""
        echo "Route rows (Rule/Label | Policy | State | Counters; read-only):"
        printf '%s\n' "$out"
    fi
    if [[ $'\n'"$recs" == *$'\n'hostzone\|* ]]; then
        echo ""
        echo "Host zones (traffic from these interfaces to this host: host rows only, the rest dropped):"
        printf '%s\n' "$recs" | awk -F'|' '$1=="hostzone" {print "  " $2}'
        echo "  A whitelisted source is accepted before the zone (the whitelist is trusted everywhere)."
        out=$(_nftban_fwd_hostzone_wl_overlap "$recs")
        [[ -z "$out" ]] || printf '%s\n' "$out"
    fi
    # v1.241: container interfaces are configured, but the loaded chain has no source check.
    if [[ $'\n'"$recs" =~ $'\n'(egress|route|hostzone)\| && "$_k4" == *'comment "nftban:fwd:'* && "$_k4" != *'"nftban:fwd:antispoof"'* ]]; then
        echo ""
        if _nftban_fwd_fib_supported; then echo "Source check for container traffic: NOT LOADED. Run: nftban firewall rebuild --confirm"
        else echo "Source check for container traffic: NOT AVAILABLE on this kernel ($(uname -r)). A container can send packets with a false source address; a newer kernel is needed for the check."; fi
    fi
    # v1.241 row 1294: a default-route interface in the internal classification (or UNKNOWN).
    out=$(_nftban_fwd_default_route_internal) || true   # rc 2 = UNKNOWN, printed below
    if [[ -n "$out" ]]; then
        echo ""
        echo "Ban scope (feed/CIDR bans apply to forwarded traffic from WAN interfaces only):"
        printf '  %s\n' "$out"
    fi
    echo ""
    echo "Forwarding sysctls (report only): ip_forward=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo UNKNOWN), ipv6 forwarding=$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo UNKNOWN)"
    local _rs
    if _rs=$(nft list ruleset 2>/dev/null); then
        out=$(printf '%s\n' "$_rs" | awk '/^table /{t=$2" "$3} /hook forward/ && t !~ / nftban$/ {print "  " t}' | sort -u)
        # v1.241: `${out:+\n$out}${out:-none}` printed a non-empty list TWICE (`:-` expands to
        # $out when it is set), e.g. "ip filter / ip6 filter  ip filter / ip6 filter".
        if [[ -n "$out" ]]; then printf 'Foreign forward-hook chains:\n%s\n' "$out"
        else echo "Foreign forward-hook chains: none"; fi
        [[ -n "$out" ]] && echo "  (they coexist: NFTBan's drop is final; an accept in another table cannot override it)"
        # v1.241 S3 (20_ FINAL §5): the converse, stated as a table fact whoever created the
        # table (Docker, netavark, an operator): a foreign forward chain with policy drop also
        # decides, so what NFTBan accepts can still be dropped there. Read-only.
        printf '%s\n' "$_rs" | awk '
            /^table / { t = $2 " " $3 }
            /^[[:space:]]*chain / { c = $2 }
            /hook forward/ && /policy drop/ && t !~ / nftban$/ {
                print "  " t " chain " c ": policy drop. Forwarded traffic that NFTBan accepts is still dropped there unless that chain accepts it (table fact; NFTBan does not change that table)." }'
    else
        _rs=""
        echo "Foreign forward-hook chains: UNKNOWN (ruleset read failed)"
    fi
    echo ""
    # v1.241 N-5 (FWD-BOUNDARY-BYPASS-PATHS-NOT-REPORTED): what can take traffic past the
    # nftban forward chain, from kernel facts. Read-only.
    echo "Paths outside the nftban forward chain (kernel facts; read-only):"
    local _bp
    if [[ -n "$_rs" ]]; then _bp=$(nftban_forward_bypass_scan "$_rs")
    else _bp=$'UNKNOWN\tforeign fwd/dup rules and flowtables were NOT checked (ruleset read failed)'; fi
    _bp="${_bp:+$_bp$'\n'}$(nftban_forward_boundary_facts)"
    if [[ -z "${_bp//[[:space:]]/}" ]]; then echo "  none found"
    else printf '%s\n' "$_bp" | awk -F'\t' 'NF >= 2 {print "  " $1 ": " $2}'; fi
    echo ""
    recs=$(nftban_forward_records 2>/dev/null || true)
    # v1.241 Y1-a option A: each stored egress allow checked against the live interfaces.
    if [[ $'\n'"$recs" == *$'\n'egress\|* || "$recs" == egress\|* ]]; then
        echo "Egress allows checked against live interfaces (read-only; nothing is changed):"
        _nftban_fwd_egress_check "$recs"
        echo "  Egress scope: UNRESTRICTED (every destination, protocol and port, through the allowed uplinks)."
        echo "  To limit it: add a route row with --action drop, or use route rows instead of the egress allow."
        echo ""
    fi
    # v1.241 S3 L2 (20_ FINAL §6): each route row's source checked against its in-interface.
    out=$(_nftban_fwd_route_subnet_check "$recs")
    if [[ -n "$out" ]]; then
        echo "Route rows checked against live interfaces (read-only; nothing is changed):"
        printf '%s\n' "$out"
        echo ""
    fi
    out=$(_nftban_fwd_same_bridge_check "$recs")
    if [[ -n "$out" ]]; then
        echo "Traffic between containers on one bridge (row 1288; read-only, nothing is written):"
        printf '%s\n' "$out"
        echo ""
    fi
    echo "Bridges (discovery informs; nothing is written):"
    local _bmap="" _bident _brt _bfe=0
    _bmap=$(_nftban_fwd_docker_bridges 2>/dev/null) || _bmap=""
    out=$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*//' || true)
    if [[ -z "$out" ]]; then echo "  none"; else
        while IFS= read -r b; do
            [[ -n "$b" ]] || continue
            _bident=$(_nftban_fwd_ident_of "$b" "$_bmap")
            _brt=$(printf '%s\n' "$recs" | awk -F'|' -v b="$b" '$1=="route" && $3==b && $5!=b && $5!="host" && $9=="accept"' | wc -l)
            if [[ $'\n'"$recs"$'\n' == *$'\n'"egress|${b}"[$'|\n']* ]]; then echo "  $b: egress ALLOWED (stored)"
            elif (( _brt > 0 )); then echo "  $b: forwarding out of it allowed by $_brt route row(s) (stored)"
            elif _nftban_fwd_enforcing; _bfe=$?; (( _bfe == 2 )); then echo "  $b: no egress or route allow; UNKNOWN whether the NFTBan forward policy is active (the forward chain could not be read)"
            elif (( _bfe == 1 )); then echo "  $b: no egress or route allow: forwarding out of it WOULD BE CUT at activation. To allow: $(_nftban_fwd_route_advice "$b")"
            elif nftban_forward_recognised_bridge "$b"; then echo "  $b: recognised (Docker bridge${_bident:+; $(_nftban_fwd_ident_text "$_bident")}); not allowed. To allow: nftban firewall forward allow egress $b"
            else echo "  $b: not allowed. To allow (a bridge with its own name takes a route row): $(_nftban_fwd_route_advice "$b")"; fi
        done < <(printf '%s\n' "$out" 2>/dev/null)
    fi
    echo "Uplink candidates (default routes):"
    out=$( { ip -o route show default 2>/dev/null; ip -6 -o route show default 2>/dev/null; } | awk '{for(i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}' | sort -u || true)
    if [[ -z "$out" ]]; then echo "  none"; else
        while IFS= read -r u; do
            [[ -n "$u" ]] || continue
            if [[ $'\n'"$recs"$'\n' == *$'\n'"uplink|${u}"[$'|\n']* ]]; then echo "  $u: uplink ALLOWED (stored)"
            else echo "  $u: not allowed. To allow: nftban firewall forward allow uplink $u"; fi
        done < <(printf '%s\n' "$out" 2>/dev/null)
    fi
    echo ""
    echo "Published ports (DNAT in foreign tables) and NFTBan's stored verdict:"
    # v1.241 Y1-b: the shared reader understands native dnat AND Docker's iptables-nft xt DNAT
    # target (the previous `has("dnat")` filter printed "none" on Docker hosts). A read or parse
    # failure prints UNKNOWN, never "none".
    local dnat drc=0
    dnat=$(_nftban_fwd_read_published) || drc=$?
    if [[ $drc -ne 0 ]]; then
        echo "  UNKNOWN ($(_nftban_fwd_unknown_why "$drc"))"
    else
        if [[ -z "$dnat" ]]; then
            echo "  none"
        else
            local f t p port br tgt what srcs _xt _sn _enf=0
            _nftban_fwd_enforcing && _enf=1 || _enf=$(( $? == 2 ? 2 : 0 ))
            while IFS=$'\t' read -r f t p port br tgt; do
                [[ -n "$f" ]] || continue
                what="$f $t DNAT"
                [[ "$br" == "-" ]] || what+=", bridge $br"
                # v1.241 C5: decode Docker's xt DNAT target from the text listing; UNKNOWN when
                # it cannot be decoded to exactly one address. Then the target's bridge subnet.
                if [[ "$tgt" == "unknown (xt)" && "$port" =~ ^[0-9]+$ ]]; then
                    # An unreadable text listing is UNKNOWN below; it must not end the status (set -e).
                    _xt=$(_nftban_fwd_xt_target "$f" "$t" "$p" "$port") || _xt=""
                    [[ -n "$_xt" ]] && tgt="$_xt" || tgt="UNKNOWN (xt target not decoded)"
                fi
                what+=", target: $tgt"
                if [[ "$tgt" != UNKNOWN* && "$tgt" != unknown* ]]; then
                    _sn=$(_nftban_fwd_target_subnet "$tgt")
                    if [[ -n "$_sn" ]]; then what+=" on ${_sn% *} ${_sn#* }"; else what+=" (subnet UNKNOWN)"; fi
                fi
                [[ "$port" =~ ^[0-9]+$ ]] || { echo "  $port/$p ($what): UNKNOWN (port not a single number)"; continue; }
                srcs=$(_nftban_fwd_publish_sources "$recs" "$p" "$port" "$f")
                if [[ $_enf -eq 2 ]]; then echo "  $port/$p ($what): ${srcs:+stored allow for $srcs; }UNKNOWN whether the NFTBan forward policy is active (the forward chain could not be read)"
                elif [[ -n "$srcs" && $_enf -eq 1 ]]; then echo "  $port/$p ($what): allowed for $srcs (stored; applied at the last rebuild)"
                elif [[ -n "$srcs" ]]; then echo "  $port/$p ($what): allowed for $srcs at activation (stored; NFTBan forwarding policy not active now); every other source WOULD BE CUT"
                elif [[ $_enf -eq 1 ]]; then echo "  $port/$p ($what): not allowed: blocked by the NFTBan forward policy"
                else echo "  $port/$p ($what): WOULD BE CUT at activation (no publish allow). To allow: nftban firewall forward allow publish $port/$p --from <addr|prefix|any> --family $([[ $f == ip6 ]] && echo 6 || echo 4)"; fi
            done <<<"$dnat"
        fi
        # v1.241 N-6: a stored allow with no DNAT of its family has no effect.
        _nftban_fwd_publish_without_dnat "$recs" "$dnat" | sed 's/^/  /'
    fi
    return 0
}

# nftban firewall forward migrate [--confirm <plan id>] : the SAME mapper and plan id as the
# package upgrade (cli/lib/nftban/lib/nftban_immutable_owned.sh). Without --confirm it only
# prints the plan. It never deletes a rule; applying is `nftban firewall rebuild --confirm`.
nftban_forward_migrate() {
    local want="" rules plan prc=0 id
    case "${1:-}" in
        "") ;;
        --confirm) want="${2:-}"; [[ -n "$want" ]] || { echo "nftban: forward migrate --confirm <plan id>" >&2; return 1; } ;;
        *) echo "nftban: forward migrate: unknown argument '$1'" >&2; return 1 ;;
    esac
    # shellcheck source=/dev/null
    declare -F nftban_forward_migration_plan >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_immutable_owned.sh" || return 1
    rules=$(nftban_forward_unmanaged_rules) || { echo "nftban: forward chain UNKNOWN: nothing done" >&2; return 1; }
    if [[ -z "$rules" ]]; then echo "No unmanaged rule in the nftban forward chain: nothing to migrate."; return 0; fi
    plan=$(nftban_forward_migration_plan "$rules") || prc=$?
    id=$(nftban_forward_plan_id "$plan")
    echo "Migration plan $id (old rule -> stored record; every DIFF changes behaviour):"
    printf '%s\n' "$plan" | sed 's/^/    /'
    if [[ $prc -ne 0 ]]; then echo "At least one rule is UNMAPPED: it cannot be migrated; nothing written."; return 1; fi
    if [[ -z "$want" ]]; then
        echo "To record EXACTLY this plan: nftban firewall forward migrate --confirm $id"
        return 0
    fi
    [[ $(id -u) -eq 0 ]] || { echo "nftban: forward migrate --confirm: root required" >&2; return 1; }
    [[ "$want" == "$id" ]] || { echo "nftban: plan id mismatch (approved $want, current $id): review the plan; nothing written" >&2; return 1; }
    nftban_forward_apply_plan "$plan" || return 1
    echo "Recorded in $(nftban_forward_store_path). Apply with: nftban firewall rebuild --confirm"
}

nftban_forward_cli() {
    local sub="${1:-status}"; [[ $# -gt 0 ]] && shift
    case "$sub" in
        status) nftban_forward_status ;;
        list) nftban_forward_list ;;
        allow|remove) nftban_forward_allow_remove "$sub" "$@" ;;
        migrate) nftban_forward_migrate "$@" ;;
        help|-h|--help) nftban_forward_usage ;;
        *) echo "nftban: unknown forward command '$sub'" >&2; nftban_forward_usage >&2; return 1 ;;
    esac
}
