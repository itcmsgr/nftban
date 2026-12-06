#!/usr/bin/env bash
# =============================================================================
# NFTBan - /etc/tmpfiles.d/nftban.conf override check (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="tmpfiles_override"
# meta:type="lib"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-ETC-TMPFILES-NFTBAN-CONF-MASKS-PACKAGED-FHS-SPEC (owner design 2026-11-30). An /etc/tmpfiles.d/nftban.conf replaces the packaged /usr/lib/tmpfiles.d/nftban.conf entirely (same name: systemd gives the administrator's file precedence). One check, shared by `nftban health check` (report) and helpers/autoheal.sh (heal): a VERIFIED obsolete NFTBan copy (sha256 listed in data/tmpfiles_nftban_conf_shipped.list) is named with the affected paths; heal backs it up into a root-only directory, removes it, applies the packaged rules once and records the result. Any other override is preserved; it is reported only with a concrete conflict (a packaged path whose current mode/owner differs, or a packaged rule missing from or different in the effective file). A matching layout prints nothing."
# meta:inventory.files="/etc/tmpfiles.d/nftban.conf,/usr/lib/tmpfiles.d/nftban.conf,/usr/lib/nftban/data/tmpfiles_nftban_conf_shipped.list,/var/lib/nftban/state/tmpfiles-override"
# meta:inventory.binaries="sha256sum,awk,stat,cp,rm,mkdir,chmod,chown,date,systemd-tmpfiles"
# meta:inventory.env_vars="NFTBAN_TMPFILES_ETC_DIR,NFTBAN_TMPFILES_USR_DIR,NFTBAN_TMPFILES_SHIPPED_LIST,NFTBAN_TMPFILES_FS_ROOT,NFTBAN_TMPFILES_BACKUP_DIR,NFTBAN_TMPFILES_BIN,NFTBAN_LIB_DIR,NFTBAN_STATE_DIR"
# meta:inventory.config_files="/etc/tmpfiles.d/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="report: any user; heal: root"
# =============================================================================
# Every location is a variable so tests run against a temp tree:
#   NFTBAN_TMPFILES_ETC_DIR       /etc/tmpfiles.d
#   NFTBAN_TMPFILES_USR_DIR       /usr/lib/tmpfiles.d
#   NFTBAN_TMPFILES_SHIPPED_LIST  ${NFTBAN_LIB_DIR}/data/tmpfiles_nftban_conf_shipped.list
#   NFTBAN_TMPFILES_FS_ROOT       ""   (prefix for the stat of the rule paths)
#   NFTBAN_TMPFILES_BACKUP_DIR    ${NFTBAN_STATE_DIR}/tmpfiles-override (fhs-spec, root:root 0700)
#   NFTBAN_TMPFILES_BIN           systemd-tmpfiles
# =============================================================================

[[ -n "${_NFTBAN_TMPFILES_OVERRIDE_LOADED:-}" ]] && return 0
_NFTBAN_TMPFILES_OVERRIDE_LOADED=1

# Details listed per finding before "... and N more".
_NFTBAN_TMPF_MAX_DETAILS=12

# _nftban_tmpf_sha <file> -> sha256 (empty and rc 1 when unreadable)
_nftban_tmpf_sha() {
    local _s
    _s=$(sha256sum -- "$1" 2>/dev/null) || return 1
    printf '%s' "${_s%% *}"
}

# _nftban_tmpf_compare <effective> <packaged> -> one line per packaged d/z path (first rule wins):
#   path<TAB>mode<TAB>user<TAB>group<TAB>missing|same|differs<TAB>effective mode user group
# Modes are compared numerically (0750 = 750); "-" (unset) never conflicts.
_nftban_tmpf_compare() {
    awk -v OFS='\t' '
        function norm(m) { if (m ~ /^[0-7]+$/) { sub(/^0+/, "", m); if (m == "") m = "0" } return m }
        function rule(   t) {
            if ($0 ~ /^[[:space:]]*(#|$)/ || NF < 2) return 0
            t = $1; gsub(/[-!+=~^]/, "", t)
            if (t !~ /^[dDzZvqQ]$/) return 0
            T = t; M = (NF >= 3 ? norm($3) : "-"); U = (NF >= 4 ? $4 : "-"); G = (NF >= 5 ? $5 : "-")
            return 1
        }
        function eq(a, b) { return a == "-" || b == "-" || a == b }
        FNR == NR { if (rule() && !($2 in eff)) eff[$2] = M " " U " " G; next }
        rule() && T ~ /^[dz]$/ && !($2 in seen) { seen[$2] = 1; n++; P[n] = $2; V[n] = M OFS U OFS G; pm[n] = M; pu[n] = U; pg[n] = G }
        END {
            for (i = 1; i <= n; i++) {
                p = P[i]
                if (!(p in eff)) { print p, V[i], "missing", ""; continue }
                split(eff[p], e, " ")
                st = (eq(e[1], pm[i]) && eq(e[2], pu[i]) && eq(e[3], pg[i])) ? "same" : "differs"
                print p, V[i], st, eff[p]
            }
        }' "$1" "$2"
}

# _nftban_tmpf_conflicts <effective> <packaged> -> one "path: effect" line per concrete conflict
_nftban_tmpf_conflicts() {
    local IFS=$'\t' _p _m _u _g _st _eff _cur _cm _cu _cg _root="${NFTBAN_TMPFILES_FS_ROOT:-}"
    while read -r _p _m _u _g _st _eff; do
        [[ -n "$_p" ]] || continue
        case "$_st" in
            missing) printf '%s: packaged rule (%s %s:%s) missing from the effective file\n' "$_p" "$_m" "$_u" "$_g" ;;
            differs) printf '%s: effective rule sets %s, packaged %s %s:%s\n' "$_p" "$_eff" "$_m" "$_u" "$_g" ;;
        esac
        if [[ -d "${_root}${_p}" && ! -L "${_root}${_p}" ]]; then
            _cur=$(stat -c '%a %U %G' -- "${_root}${_p}" 2>/dev/null) || continue
            IFS=' ' read -r _cm _cu _cg <<<"$_cur"
            if { [[ "$_m" != "-" && "$_cm" != "$_m" ]]; } || { [[ "$_u" != "-" && "$_cu" != "$_u" ]]; } \
                    || { [[ "$_g" != "-" && "$_cg" != "$_g" ]]; }; then
                printf '%s: current %s %s:%s, packaged %s %s:%s\n' "$_p" "$_cm" "$_cu" "$_cg" "$_m" "$_u" "$_g"
            fi
        fi
    done < <(_nftban_tmpf_compare "$1" "$2")
}

# _nftban_tmpf_print_details <lines> -> indented, bounded
_nftban_tmpf_print_details() {
    local _n=0 _l
    while IFS= read -r _l; do
        [[ -n "$_l" ]] || continue
        _n=$((_n + 1))
        (( _n <= _NFTBAN_TMPF_MAX_DETAILS )) && printf '      %s\n' "$_l"
    done <<<"$1"
    (( _n > _NFTBAN_TMPF_MAX_DETAILS )) && printf '      ... and %d more\n' "$((_n - _NFTBAN_TMPF_MAX_DETAILS))"
    return 0
}

# _nftban_tmpf_safe_dir <dir> -> rc 0 when a real directory, owned by root (or the running user),
# closed to group/other writes
_nftban_tmpf_safe_dir() {
    local _st _uid _mode
    [[ -d "$1" && ! -L "$1" ]] || return 1
    _st=$(stat -c '%u %a' -- "$1" 2>/dev/null) || return 1
    _uid="${_st%% *}"; _mode="${_st##* }"
    [[ "$_uid" == "0" || "$_uid" == "$EUID" ]] || return 1
    (( (8#$_mode & 8#022) == 0 ))
}

# _nftban_tmpf_heal <etc> <usr> <sha> -> back up, remove, apply the packaged rules once, record
_nftban_tmpf_heal() {
    local _etc="$1" _usr="$2" _sha="$3" _bdir _ts _bk _rc=0 _bin="${NFTBAN_TMPFILES_BIN:-systemd-tmpfiles}"
    _bdir="${NFTBAN_TMPFILES_BACKUP_DIR:-${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/tmpfiles-override}"
    # v1.239.1 B2 (v1.239.0 RC R1/R2): nftban-maintenance.service runs with ProtectSystem=strict,
    # so /etc/tmpfiles.d is read-only there and rm failed after a backup on every 15-min cycle.
    # Check first: no backup, no removal attempt, a failure the caller reports (never "OK").
    if [[ ! -w "${_etc%/*}" ]]; then
        printf '      NOT removed: %s is read-only for this process (a service sandbox such as ProtectSystem=strict); the next boot still applies this obsolete copy\n' "${_etc%/*}"
        printf '      Next step: the NFTBan package install/upgrade removes it (as root, after a backup); or as root: rm -- %s && systemd-tmpfiles --create %s\n' "$_etc" "$_usr"
        return 1
    fi
    if ! _nftban_tmpf_safe_dir "${_bdir%/*}"; then
        printf '      NOT removed: backup location %s is not a root-owned directory closed to group/other writes\n' "${_bdir%/*}"
        return 1
    fi
    if [[ ! -e "$_bdir" && ! -L "$_bdir" ]]; then
        mkdir -m 0700 -- "$_bdir" 2>/dev/null || { printf '      NOT removed: cannot create %s\n' "$_bdir"; return 1; }
        if [[ "$EUID" -eq 0 ]]; then
            chown root:root -- "$_bdir" 2>/dev/null || { printf '      NOT removed: cannot set root:root on %s\n' "$_bdir"; return 1; }
        fi
        chmod 00700 -- "$_bdir" 2>/dev/null || { printf '      NOT removed: cannot set 0700 on %s\n' "$_bdir"; return 1; }
    fi
    if ! _nftban_tmpf_safe_dir "$_bdir" || [[ "$(stat -c '%a' -- "$_bdir" 2>/dev/null)" != "700" ]]; then
        printf '      NOT removed: backup directory %s is not a 0700 directory owned by root\n' "$_bdir"
        return 1
    fi
    _ts=$(date -u +%Y%m%dT%H%M%SZ)
    _bk="$_bdir/nftban.conf.$_ts.${_sha:0:12}"
    if ! (umask 077 && cp -- "$_etc" "$_bk") 2>/dev/null || [[ "$(_nftban_tmpf_sha "$_bk")" != "$_sha" ]]; then
        rm -f -- "$_bk" 2>/dev/null || true
        printf '      NOT removed: backup to %s failed\n' "$_bk"
        return 1
    fi
    # Remove only the exact verified file (still a regular file with the same content).
    if [[ -L "$_etc" || ! -f "$_etc" || "$(_nftban_tmpf_sha "$_etc")" != "$_sha" ]]; then
        printf '      NOT removed: %s changed during the check (backup kept: %s)\n' "$_etc" "$_bk"
        return 1
    fi
    rm -f -- "$_etc" || { printf '      NOT removed: rm %s failed (backup kept: %s)\n' "$_etc" "$_bk"; return 1; }
    "$_bin" --create "$_usr" >/dev/null 2>&1 || _rc=$?
    printf '%s removed %s sha256=%s backup=%s; %s --create %s rc=%s\n' \
        "$_ts" "$_etc" "$_sha" "$_bk" "$_bin" "$_usr" "$_rc" >>"$_bdir/heal.log" 2>/dev/null || true
    printf '      HEALED: backed up to %s, removed %s, applied the packaged rules (%s --create %s: rc %s); recorded in %s\n' \
        "$_bk" "$_etc" "$_bin" "$_usr" "$_rc" "$_bdir/heal.log"
    [[ "$_rc" -eq 0 ]]
}

# nftban_tmpfiles_override_check [report|heal]
#   Sets NFTBAN_TMPFILES_OVERRIDE_CLASS: none | identical | obsolete | custom | custom_conflict |
#   no_packaged. Prints only for obsolete and custom_conflict.
#   rc: 0 nothing to report (or healed); 1 reported and not healed.
# shellcheck disable=SC2034  # NFTBAN_TMPFILES_OVERRIDE_CLASS is read by callers and tests
nftban_tmpfiles_override_check() {
    local IFS=$' \t\n' _mode="${1:-report}"
    local _etc="${NFTBAN_TMPFILES_ETC_DIR:-/etc/tmpfiles.d}/nftban.conf"
    local _usr="${NFTBAN_TMPFILES_USR_DIR:-/usr/lib/tmpfiles.d}/nftban.conf"
    local _list="${NFTBAN_TMPFILES_SHIPPED_LIST:-${NFTBAN_LIB_DIR:-/usr/lib/nftban}/data/tmpfiles_nftban_conf_shipped.list}"
    local _sha _usha _conf _n=0
    NFTBAN_TMPFILES_OVERRIDE_CLASS=none
    [[ -e "$_etc" || -L "$_etc" ]] || return 0
    if [[ ! -r "$_usr" ]]; then
        NFTBAN_TMPFILES_OVERRIDE_CLASS=no_packaged
        return 0
    fi
    _sha=$(_nftban_tmpf_sha "$_etc") || _sha=""
    _usha=$(_nftban_tmpf_sha "$_usr") || _usha=""
    if [[ -n "$_sha" && "$_sha" == "$_usha" ]]; then
        NFTBAN_TMPFILES_OVERRIDE_CLASS=identical
        return 0
    fi
    _conf=$(_nftban_tmpf_conflicts "$_etc" "$_usr" 2>/dev/null) || true
    [[ -n "$_conf" ]] && _n=$(grep -c . <<<"$_conf")
    if [[ -n "$_sha" && -f "$_etc" && ! -L "$_etc" && -r "$_list" ]] \
            && grep -Eq "^${_sha}([[:space:]]|$)" "$_list" 2>/dev/null; then
        NFTBAN_TMPFILES_OVERRIDE_CLASS=obsolete
        printf '  [WARN] TMPFILES-OVERRIDE: %s is an obsolete NFTBan copy (sha256 %s, shipped by an earlier version) and overrides the packaged %s: %d difference(s)\n' \
            "$_etc" "${_sha:0:12}" "$_usr" "$_n"
        _nftban_tmpf_print_details "$_conf"
        if [[ "$_mode" == "heal" ]]; then
            _nftban_tmpf_heal "$_etc" "$_usr" "$_sha"
            return $?
        fi
        printf '      The NFTBan package install/upgrade backs it up, removes it and applies the packaged rules once; or as root: rm -- %s && systemd-tmpfiles --create %s\n' "$_etc" "$_usr"
        return 1
    fi
    NFTBAN_TMPFILES_OVERRIDE_CLASS=custom
    (( _n > 0 )) || return 0
    NFTBAN_TMPFILES_OVERRIDE_CLASS=custom_conflict
    printf '  [WARN] TMPFILES-OVERRIDE: %s (not an NFTBan release copy; preserved) overrides the packaged %s: %d conflict(s)\n' \
        "$_etc" "$_usr" "$_n"
    _nftban_tmpf_print_details "$_conf"
    printf '      Effect: systemd-tmpfiles applies this file instead of the packaged rules (at boot and on upgrade).\n'
    printf '      Review it; to use the packaged rules: remove it, then systemd-tmpfiles --create %s\n' "$_usr"
    return 1
}
