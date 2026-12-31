#!/usr/bin/env bash
# =============================================================================
# NFTBan - early boot guard (v1.235 row 486: U1 + R-DEC)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban-boot-early"
# meta:type="helper"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-06"
# meta:description="Runs in early boot, BEFORE the distro nftables.service loads the NFTBan boot projection (and once after it, as a declared backstop). Modes: bypass (kernel parameter nftban=disabled: make the projection inert for THIS boot only: bind mount, else rename-swap, else create), bypass-guard (after nftables.service: if NFTBan tables were loaded despite the bypass, delete ip/ip6 nftban only and record it as a DIVERGENCE), normal (no parameter: undo a previous bypass rename-swap; when the stored master switch is off, make sure the projection is inert, so a disabled NFTBan never loads at boot), content (after nftables.service: v1.241 asks nftban-validate --infrastructure; READY loads the durable set contents; MISSING (projection not loaded, absent/hookless) loads the emergency ruleset nftban-emergency.nft together with the whitelist in one nft transaction, verifies EMERGENCY and writes the BOOT_LOAD_FAILED recovery marker once per boot; E1 or its whitelist not loadable = nothing loaded, UNPROTECTED; UNINSPECTABLE loads nothing). Never touches nftables.service (except: content starts it on SUSE, where NFTBan does not enable it), the distro config, foreign tables or NFTBAN_ENABLED. Per-boot state goes to /run (tmpfs): /var may not be mounted yet, and nothing here may order nftables.service after /var. v1.241 crash consistency: E1 is loaded only when its generation line equals the projection's (a crash between the two publications leaves a stale E1 that may admit an obsolete SSH port: not loaded, UNPROTECTED, marker); projection absent = E1 loads."
# meta:inventory.files="/etc/nftban/generated/nftban-boot.nft,/usr/lib/nftban/data/nftban-boot-inert.nft,/run/nftban-writers/boot-bypass.state,/run/nftban-writers/boot-content.state"
# meta:inventory.binaries="mount,nft,install,mv,restorecon"
# meta:inventory.privileges="root (early boot, systemd)"
# =============================================================================
set -u

PROJ="${NFTBAN_BOOT_PROJECTION:-/etc/nftban/generated/nftban-boot.nft}"
INERT="${NFTBAN_BOOT_INERT:-/usr/lib/nftban/data/nftban-boot-inert.nft}"
SAVED="${PROJ}.bypassed"
# v1.241 FS-RUN-ROOT: per-boot records live in the root-only /run/nftban-writers (2710
# root:nftban, tmpfiles), not in /run/nftban, which the nftban service account owns.
STATE_DIR="${NFTBAN_BOOT_STATE_DIR:-/run/nftban-writers}"
STATE="${STATE_DIR}/boot-bypass.state"
MARKER='# NFTBAN-PROJECTION-STATE: inert'
SERVICES_CONF="${NFTBAN_SERVICES_CONF:-/etc/nftban/conf.d/services.conf}"   # same file + .local as lib/service_control.sh

log() { echo "nftban-boot-early: $*"; }

record() {  # outcome detail
    # Before sysinit the directory may not exist yet (tmpfiles runs later): created root-only
    # (0710); tmpfiles `d`/`z` then sets 2710 root:nftban. 0640 + group nftban: the operator
    # reads the detail; the auditor (not in nftban) gets the UNKNOWN fallback.
    # Defence in depth: a random temp created with O_EXCL (noclobber), renamed over the entry.
    [[ -d "$STATE_DIR" ]] || { mkdir -p -- "${STATE_DIR%/*}" && mkdir -m 0710 -- "$STATE_DIR"; } 2>/dev/null || true
    local tmp="${STATE}.tmp.$$.${RANDOM}${RANDOM}"
    if ( set -C; umask 027
      {
        echo "outcome=$1"
        echo "at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "monotonic_us=$(awk '{printf "%d", $1*1000000}' /proc/uptime 2>/dev/null)"
        echo "detail=$2"
      } > "$tmp" ) 2>/dev/null; then
        chgrp nftban "$tmp" 2>/dev/null
        mv -f -- "$tmp" "$STATE" 2>/dev/null || rm -f -- "$tmp" 2>/dev/null
    fi
    log "$1: $2"
}

relabel() { command -v restorecon >/dev/null 2>&1 && restorecon -F "$1" 2>/dev/null; return 0; }

inert_body() {
    if [[ -s "$INERT" ]]; then cat "$INERT"; return 0; fi
    printf '%s\n' '#!/usr/sbin/nft -f' "$MARKER" \
        '# NFTBan is disabled (or bypassed for this boot): no NFTBan table is defined.'
}

# Atomic in-place write of the inert body (same directory, then rename).
write_inert_at() {  # path
    local tmp="${1}.inert.$$"
    inert_body > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    chmod 0644 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$1" || { rm -f "$tmp"; return 1; }
    relabel "$1"
}

# >>> NFTBAN_ENABLED reader (v1.235 K2, owner 2026-10-08) >>>
# The ONE meaning of NFTBAN_ENABLED, POSIX sh so the SAME text also runs in the DEB preinst / RPM
# %pre. ONE SOURCE: this block in lib/nftban_immutable_owned.sh (inlined into the package
# scripts); build/generate-immutable-owned-blocks.sh writes it into lib/service_control.sh and
# helpers/nftban-boot-early.sh and its --check (CI) fails on any divergence. The Go twin is
# configloader.ParseSwitch / MasterSwitch. Cases: scripts/ci/data/master-switch-cases.tsv.
_nftban_switch_word() {  # <declared value> -> on | off | invalid
    _nsw_v=$1
    _nsw_v=${_nsw_v#"${_nsw_v%%[![:space:]]*}"}; _nsw_v=${_nsw_v%"${_nsw_v##*[![:space:]]}"}
    case $_nsw_v in
        \"*|\'*)
            _nsw_q=${_nsw_v%"${_nsw_v#?}"}; _nsw_v=${_nsw_v#?}
            case $_nsw_v in *"$_nsw_q"*) _nsw_v=${_nsw_v%%"$_nsw_q"*} ;; *) echo invalid; return 0 ;; esac ;;
        *[[:space:]]*)
            # an unquoted value ends at whitespace followed by "#" (a trailing comment)
            _nsw_t=${_nsw_v%%[[:space:]]*}; _nsw_r=${_nsw_v#"$_nsw_t"}
            _nsw_r=${_nsw_r#"${_nsw_r%%[![:space:]]*}"}
            case $_nsw_r in \#*) _nsw_v=$_nsw_t ;; esac ;;
    esac
    _nsw_v=${_nsw_v#"${_nsw_v%%[![:space:]]*}"}; _nsw_v=${_nsw_v%"${_nsw_v##*[![:space:]]}"}
    case $_nsw_v in
        [Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|1|[Oo][Nn]) echo on ;;
        [Ff][Aa][Ll][Ss][Ee]|[Nn][Oo]|0|[Oo][Ff][Ff]) echo off ;;
        *) echo invalid ;;
    esac
}
# _nftban_switch_state_files <file>... : the STORED choice from these files (last declaration
# wins; absent key = the documented default, on). Prints "on", "off",
# "invalid<TAB><value><TAB><file>" or "unknown<TAB><TAB><file>" (K2-c: a file that EXISTS but is
# not a regular file, or whose READ fails, is UNKNOWN and wins: the choice was not read). The
# read itself is the authority (owner 2026-10-08): a permission bit or test -r does not prove
# that this process (root included) can read the file; cat's exit status does.
_nftban_switch_state_files() {
    _nss_st=on; _nss_raw=; _nss_file=; _nss_unread=
    for _nss_f in "$@"; do
        [ -e "$_nss_f" ] || [ -L "$_nss_f" ] || continue
        if [ ! -f "$_nss_f" ]; then _nss_unread=$_nss_f; continue; fi
        if ! _nss_c=$(cat -- "$_nss_f" 2>/dev/null); then _nss_unread=$_nss_f; continue; fi
        while IFS= read -r _nss_l || [ -n "$_nss_l" ]; do
            _nss_l=${_nss_l#"${_nss_l%%[![:space:]]*}"}
            case $_nss_l in
                NFTBAN_ENABLED=*) _nss_raw=${_nss_l#NFTBAN_ENABLED=}; _nss_file=$_nss_f
                                  _nss_st=$(_nftban_switch_word "$_nss_raw") ;;
            esac
        done <<_NFTBAN_SWITCH_EOF_
$_nss_c
_NFTBAN_SWITCH_EOF_
    done
    if [ -n "$_nss_unread" ]; then printf 'unknown\t\t%s\n' "$_nss_unread"
    elif [ "$_nss_st" = invalid ]; then printf 'invalid\t%s\t%s\n' "$_nss_raw" "$_nss_file"
    else printf '%s\n' "$_nss_st"; fi
}
# <<< NFTBAN_ENABLED reader <<<

stored_switch_state() {  # on | off | invalid | unknown — services.conf(.local), last wins; absent = on
    local s
    s="$(_nftban_switch_state_files "$SERVICES_CONF" "${SERVICES_CONF}.local")"
    printf '%s\n' "${s%%$'\t'*}"
}

mode_bypass() {
    # 1. Primary: bind the shipped inert file over the projection (this boot only).
    if [[ -s "$INERT" && -e "$PROJ" ]] && mount --bind "$INERT" "$PROJ" 2>/dev/null; then
        record primary "bind-mounted $INERT over $PROJ"
        return 0
    fi
    # 2. Projection missing: create the inert file so the distro include still loads foreign rules.
    if [[ ! -e "$PROJ" ]]; then
        mkdir -p "$(dirname "$PROJ")" 2>/dev/null || true
        if write_inert_at "$PROJ"; then record created-inert "projection was missing; inert file created"; return 0; fi
        record failed "projection missing and the inert file could not be created"; return 1
    fi
    # 3. Bind failed or shipped file missing: rename-swap (reversed at the next normal boot).
    #    Already inert (e.g. NFTBan disabled): nothing to swap, the guarantee holds.
    if grep -qxF -- "$MARKER" "$PROJ" 2>/dev/null; then
        record fallback-rename "projection already inert; nothing to swap"
        return 0
    fi
    #    The CURRENT real projection is always the one saved (a stale .bypassed is replaced).
    if mv -f "$PROJ" "$SAVED" 2>/dev/null; then
        if write_inert_at "$PROJ"; then
            record fallback-rename "real projection moved to $SAVED; inert in place until the next normal boot"
            return 0
        fi
        mv -f "$SAVED" "$PROJ" 2>/dev/null || true
    fi
    record failed "could not make the projection inert (bind, create and rename all failed)"
    return 1
}

mode_bypass_guard() {
    command -v nft >/dev/null 2>&1 || { record backstop-unknown "nft not available; NFTBan tables NOT checked"; return 0; }
    local tables found=""
    if ! tables=$(nft list tables 2>&1); then
        record backstop-unknown "nft list tables failed: $tables"; return 0
    fi
    grep -qx 'table ip nftban' < <(printf '%s\n' "$tables" 2>/dev/null) && found="ip"
    grep -qx 'table ip6 nftban' < <(printf '%s\n' "$tables" 2>/dev/null) && found="${found:+$found }ip6"
    [[ -n "$found" ]] || return 0      # guarantee held; primary record stands
    local fam failed=""
    # Runs in early boot, before nftband and before any firewall lane, so no write can overlap
    # it; and the bypass removal must never depend on a lock (a lock failure would silently
    # defeat the operator's bypass).  nftban:outside-boundary
    for fam in $found; do nft delete table "$fam" nftban 2>/dev/null || failed="${failed:+$failed }$fam"; done
    if [[ -z "$failed" ]]; then
        record backstop-removed "NFTBan tables ($found) WERE loaded during this bypass boot and were removed"
    else
        record backstop-failed "NFTBan tables ($found) loaded during this bypass boot; delete FAILED for: $failed"
    fi
    return 0
}

mode_normal() {
    # Undo a previous bypass rename-swap.
    if [[ -e "$SAVED" ]]; then
        if mv -f "$SAVED" "$PROJ"; then relabel "$PROJ"; log "restored the projection saved by a previous bypass boot"
        else log "WARNING: could not restore $SAVED"; fi
    fi
    # U1: a disabled NFTBan never loads at boot, even if the inert publish failed at disable time.
    # K2: an INVALID value changes nothing here (no inert rewrite): the last published projection loads.
    local _sw
    _sw="$(stored_switch_state)"
    if [[ "$_sw" == invalid ]]; then
        log "WARNING: NFTBAN_ENABLED is INVALID: boot projection left as last published (not made inert, not changed)"
    elif [[ "$_sw" == unknown ]]; then
        log "WARNING: NFTBAN_ENABLED could not be read (services.conf present but unreadable): boot projection left as last published (not made inert, not changed)"
    fi
    if [[ "$_sw" == off ]] && [[ -e "$PROJ" ]] && ! grep -qxF -- "$MARKER" "$PROJ" 2>/dev/null; then
        if write_inert_at "$PROJ"; then log "NFTBan is disabled (stored choice): projection made inert before nftables.service"
        else log "WARNING: NFTBan is disabled but the projection could not be made inert"; fi
    fi
    return 0
}

# v1.236 RC-7 (nftban-boot-content.service: after nftables.service, before network-pre.target).
# The boot projection declares every whitelist and ban set EMPTY; until the daemon's first sync
# (60 s after it starts) a reboot left blacklist.d bans unenforced while the services were already
# reachable (lab2: ~62 s). This loads the durable contents into the sets the projection just
# created, with the SAME renderer as reload/rebuild (nftban-core ruleset content: whitelist.d,
# blacklist.d, feeds, never-ban check). Durable state is read now, so an unban or flush made before
# the reboot is already reflected; timed bans are not durable and are not restored.
#
# v1.241 BOOT-RULESET-LOAD-FAILURE (doc 21 §2, owner U-1/U-5, 2026-12-14). Switch on, no bypass
# (unit condition), projection not inert: the state of the NFTBan base infrastructure is decided
# by the ONE validator (nftban-validate --infrastructure), both families:
#   READY        -> contents loaded as before (T1)
#   MISSING      -> the projection did not load (absent, hookless, one family): load the
#                   emergency ruleset E1 together with its whitelist contents (ONE nft
#                   transaction, NFTBan tables only), verify it with the validator (status
#                   EMERGENCY), and write the recovery marker BOOT_LOAD_FAILED (max_retries=1)
#                   (T2-T4). If E1 or its whitelist cannot be loaded: nothing, UNPROTECTED (T8).
#   EMERGENCY    -> E1 already loaded: nothing replaced
#   UNINSPECTABLE-> nothing loaded, E1 NOT loaded: unknown is not absent (T5)
# Nothing here exits non-zero: network-pre must not wait on it, and every outcome is recorded.
RECOVERY_MARKER="${NFTBAN_RECOVERY_MARKER:-/var/lib/nftban/state/rebuild_recovery.json}"

# write_boot_marker <last_health_state>: BOOT_LOAD_FAILED, one recovery attempt. Bounded to one
# per boot: a marker already written in THIS boot (mtime >= kernel boot time) is kept as is.
write_boot_marker() {
    local health="$1" now btime mtime tmp
    btime="$(awk '/^btime/ {print $2}' /proc/stat 2>/dev/null)"
    if [[ -e "$RECOVERY_MARKER" && -n "$btime" ]]; then
        mtime="$(stat -c %Y -- "$RECOVERY_MARKER" 2>/dev/null || echo 0)"
        if [[ "$mtime" -ge "$btime" ]]; then log "recovery marker already written in this boot: kept"; return 0; fi
    fi
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    mkdir -p "$(dirname "$RECOVERY_MARKER")" 2>/dev/null || true
    tmp="${RECOVERY_MARKER}.tmp.$$"
    if ( umask 027; printf '{"failure_class":"BOOT_LOAD_FAILED","operation_result":"FAILED_DEGRADED","retry_count":0,"max_retries":1,"deferred_retry_pending":true,"first_failure_at":"%s","last_failure_at":"%s","rollback_attempted":false,"rollback_result":"not_attempted","backup_path":"","last_health_state":"%s","exhausted":false,"daemon_related":false}\n' "$now" "$now" "$health" > "$tmp" ) 2>/dev/null \
        && mv -f -- "$tmp" "$RECOVERY_MARKER" 2>/dev/null; then
        log "recovery marker written: BOOT_LOAD_FAILED (max_retries=1)"
    else
        rm -f -- "$tmp" 2>/dev/null
        log "WARNING: recovery marker could NOT be written ($RECOVERY_MARKER)"
    fi
}

# render_content <workdir>: nftban-core ruleset content -> <workdir>/content.nft; rc of the renderer.
render_content() {
    local core="${NFTBAN_CORE:-/usr/lib/nftban/bin/nftban-core}" rc=0
    "$core" ruleset content > "$1/content.nft" 2> "$1/content.err" || rc=$?
    return "$rc"
}

# nft_load <file>: stream to `nft -f -` under the writer lock. SELinux (EL): started by systemd,
# nft runs as iptables_t, which may not open files under /var/lib/nftban (el9-clean Enforcing:
# "Could not open file ... Permission denied", no AVC logged), so this shell reads the file and
# nft's messages come back here. Prints nft's last message on failure.
nft_load() {
    local lerr
    if lerr="$(cat -- "$1" | flock -o -w 60 "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}"/nft_writers.lock nft -f - 2>&1)"; then return 0; fi
    printf '%s' "${lerr##*$'\n'}"
    return 1
}

# whitelist_exact <file> <epoch before the render>: v1.241. The nft program joins neighbouring
# addresses into one range with ONE lifetime, so after nft_load a stored whitelist entry can expire
# with a timed neighbour before the daemon's first sync. nftban-core writes the whitelist part of
# the SAME content once more with the sync's exact writer. The content goes in on stdin and the
# writer lock is held, as in nft_load. On failure the loaded content stays and WL_EXACT_ERR holds the reason.
whitelist_exact() {
    local core="${NFTBAN_CORE:-/usr/lib/nftban/bin/nftban-core}" out
    WL_EXACT_ERR=""
    if out="$(cat -- "$1" | flock -o -w 60 "${NFTBAN_WRITERS_DIR:-/run/nftban-writers}"/nft_writers.lock "$core" ruleset whitelist-exact --rendered-at "$2" 2>&1)"; then
        log "${out##*$'\n'}"; return 0
    fi
    WL_EXACT_ERR="${out##*$'\n'}"
    log "WARNING: whitelist not written exactly (${WL_EXACT_ERR:-no message}); the loaded entries stay, the daemon's sync corrects them"
    return 1
}

content_emergency() {  # <why the projection is not in force> <validator>
    local cause="$1" validate="$2"
    local e1="${NFTBAN_BOOT_EMERGENCY:-$(dirname "$PROJ")/nftban-emergency.nft}" lerr work vstatus t0
    if [[ ! -s "$e1" ]]; then
        write_boot_marker down
        record emergency-failed "boot projection did not load ($cause); emergency ruleset missing ($e1): NFTBan rules NOT loaded, host has NO NFTBan filtering"
        return 0
    fi
    # v1.241 crash consistency: E1 and the projection are published one after the other with the
    # SAME generation line. A projection newer than E1 (crash or failure between the two
    # publications) means E1 may admit an obsolete SSH port: it is NOT loaded (UNPROTECTED, the
    # recovery rebuild republishes both). Projection absent = nothing to compare: E1 is the last
    # published pair's E1 and loads.
    local pgen="" egen=""
    if [[ -e "$PROJ" ]]; then
        pgen="$(grep -m1 -oE '^# NFTBAN-GENERATION: [0-9a-f]+' -- "$PROJ" 2>/dev/null)" || pgen=""
        egen="$(grep -m1 -oE '^# NFTBAN-GENERATION: [0-9a-f]+' -- "$e1" 2>/dev/null)" || egen=""
        pgen="${pgen##* }"; egen="${egen##* }"
        if [[ "$pgen" != "$egen" ]]; then
            write_boot_marker down
            record emergency-failed "boot projection did not load ($cause); emergency ruleset NOT loaded: it is from another publication (emergency ${egen:-none}, projection ${pgen:-none}) and may admit an obsolete SSH port: NFTBan rules NOT loaded, host has NO NFTBan filtering"
            return 0
        fi
    fi
    # Access contract (U-7): E1 is loaded only WITH the permanent + session whitelist, in ONE
    # nft transaction (E1 + the renderer's whitelist statements; E1 has no ban sets). If the
    # whitelist cannot be rendered or the kernel refuses any part, NOTHING is loaded: the
    # access contract is never narrowed or broadened silently; the outcome is UNPROTECTED.
    if ! work="$(mktemp -d "${NFTBAN_DATA_DIR:-/var/lib/nftban}/.boot-content.XXXXXX" 2>/dev/null)"; then
        write_boot_marker down
        record emergency-failed "boot projection did not load ($cause); emergency ruleset NOT loaded (no work directory for its whitelist): NFTBan rules NOT loaded, host has NO NFTBan filtering"
        return 0
    fi
    t0="$(date +%s)"
    if ! render_content "$work"; then
        write_boot_marker down
        record emergency-failed "boot projection did not load ($cause); emergency ruleset NOT loaded: its whitelist could not be rendered ($(tail -n 1 "$work/content.err" 2>/dev/null)): NFTBan rules NOT loaded, host has NO NFTBan filtering"
        rm -rf -- "$work"; return 0
    fi
    { cat -- "$e1"; grep -E '^add element (ip nftban whitelist_ipv4|ip6 nftban whitelist_ipv6) ' "$work/content.nft"; } > "$work/emergency.nft" 2>/dev/null
    if ! lerr="$(nft_load "$work/emergency.nft")"; then
        write_boot_marker down
        record emergency-failed "boot projection did not load ($cause); emergency ruleset refused by nft (with its whitelist, one transaction): ${lerr}: NFTBan rules NOT loaded, host has NO NFTBan filtering"
        rm -rf -- "$work"; return 0
    fi
    whitelist_exact "$work/content.nft" "$t0" || true
    rm -rf -- "$work"
    # U-5: EMERGENCY only when the validator verifies E1 in both families.
    # No pipe into an early-exiting reader (pipefail/EPIPE): capture, then parse the first match.
    vstatus="$("$validate" --json 2>/dev/null)"
    vstatus="$(grep -oE '"status"[[:space:]]*:[[:space:]]*"[a-z]+"' <<<"$vstatus")"
    vstatus="${vstatus%%$'\n'*}"; vstatus="${vstatus%\"}"; vstatus="${vstatus##*\"}"
    if [[ "$vstatus" == emergency ]]; then
        write_boot_marker emergency
        record emergency-loaded "boot projection did not load ($cause); emergency ruleset loaded with its whitelist and verified (SSH + whitelist admitted, forward dropped, no public services); recovery: one nftban firewall rebuild via nftban-rebuild-recovery"
    else
        write_boot_marker down
        record emergency-failed "boot projection did not load ($cause); emergency ruleset loaded but NOT verified by the validator (status ${vstatus:-unreadable}); host is NOT protected"
    fi
    return 0
}

# start_nftables_unit: SUSE only (nftables.service names firewalld.service in Conflicts=; the
# Enterprise Linux and Debian units name no service, so nothing happens there). An enabled
# nftables.service would keep firewalld from starting at boot, also after NFTBan is removed, so NFTBan
# does not enable it on SUSE and starts it here, while NFTBan is on. Never beside another firewall that
# runs or starts at this boot: systemd would stop it. rc 1 = the unit was left alone for such a reason;
# mode_content then loads the boot projection itself, as nftables.service does on the other systems.
start_nftables_unit() {
    local u list st
    list="$(systemctl show -p Conflicts --value nftables.service 2>/dev/null)" || return 0
    [[ "$list" == *.service* ]] || return 0
    ! systemctl is-active --quiet nftables.service 2>/dev/null || return 0
    [[ "$(systemctl is-enabled nftables.service 2>/dev/null)" != masked* ]] || return 0
    for u in $list; do
        [[ "$u" == *.service ]] || continue
        st="$(systemctl is-enabled "$u" 2>/dev/null)"
        if [[ "$st" == enabled* ]] || systemctl is-active --quiet "$u" 2>/dev/null; then
            log "nftables.service not started: systemd would stop $u, which NFTBan never changes"; return 1
        fi
    done
    # Its start runs "flush ruleset": nothing may be loaded yet.
    if ! list="$(nft list tables 2>/dev/null)" || [[ -n "$list" ]]; then
        log "nftables.service not started: rules are loaded already and its start would clear them"; return 1
    fi
    systemctl start nftables.service || log "WARNING: nftables.service did not start (see: systemctl status nftables.service)"
}

mode_content() {
    local STATE="${STATE_DIR}/boot-content.state"
    local validate="${NFTBAN_VALIDATE:-/usr/lib/nftban/bin/nftban-validate}" work rc=0 sum infra irc lerr w t0 unread unit_held=0
    # Kernel bypass: the unit is already held by ConditionKernelCommandLine=!nftban=disabled;
    # checked here too, so no other start path can load the emergency ruleset under the bypass.
    for w in $(cat "${NFTBAN_PROC_CMDLINE:-/proc/cmdline}" 2>/dev/null); do
        if [[ "$w" == nftban=disabled ]]; then
            record content-skipped "kernel parameter nftban=disabled (emergency bypass): nothing loaded, emergency ruleset NOT loaded"; return 0
        fi
    done
    if [[ "$(stored_switch_state)" != on ]]; then
        record content-skipped "NFTBan is not enabled (stored choice); nothing loaded"; return 0
    fi
    command -v nft >/dev/null 2>&1 || { record content-skipped "nft not available"; return 0; }
    if [[ -e "$PROJ" ]] && grep -qxF -- "$MARKER" "$PROJ" 2>/dev/null; then
        record content-skipped "boot projection is inert; nothing loaded"; return 0
    fi
    start_nftables_unit || unit_held=1
    [[ -x "$validate" ]] || { record content-failed "validator ($validate) not available: NFTBan ruleset state unknown; nothing loaded, emergency ruleset NOT loaded"; return 0; }
    infra="$("$validate" --infrastructure 2>&1)"; irc=$?
    if [[ $unit_held -eq 1 && $irc -eq 10 && -s "$PROJ" ]]; then
        if lerr="$(nft_load "$PROJ")"; then
            log "boot projection loaded without nftables.service"
            infra="$("$validate" --infrastructure 2>&1)"; irc=$?
        else
            infra="nft refused the boot projection: ${lerr}"
        fi
    fi
    infra="${infra//$'\t'/: }"
    case "$irc" in
        0)  ;;
        10) content_emergency "${infra}" "$validate"; return 0 ;;
        11) record emergency-active "emergency ruleset already loaded; nothing replaced"; return 0 ;;
        *)  record content-failed "NFTBan ruleset could not be inspected (rc=$irc: ${infra:-no output}); nothing loaded, emergency ruleset NOT loaded (unknown is not absent)"; return 0 ;;
    esac
    work="$(mktemp -d "${NFTBAN_DATA_DIR:-/var/lib/nftban}/.boot-content.XXXXXX" 2>/dev/null)" \
        || { record content-failed "private work directory not created; sets stay empty until the daemon's sync"; return 0; }
    t0="$(date +%s)"
    render_content "$work" || rc=$?
    if [[ $rc -ne 0 ]]; then
        record content-refused "renderer rc=$rc: $(tail -n 1 "$work/content.err" 2>/dev/null); sets stay empty until the daemon's sync"
        rm -rf -- "$work"; return 0
    fi
    sum="$(grep -m1 '^RULESET_CONTENT' "$work/content.err" 2>/dev/null)"
    # v1.242: a damaged or unreadable list is left out; at boot there is no earlier content to keep.
    unread="$(sed -n 's/^RULESET_UNREAD //p' "$work/content.err" 2>/dev/null)"
    [[ -z "$unread" ]] || sum="${sum:-RULESET_CONTENT (no summary)}; a ban source could not be read and is NOT loaded ($unread)"
    # The write boundary is taken (inline lock: this helper does not load the library);
    # /run/nftban-writers comes from tmpfiles (the unit orders after systemd-tmpfiles-setup.service).
    if lerr="$(nft_load "$work/content.nft")"; then
        whitelist_exact "$work/content.nft" "$t0" \
            || sum="${sum:-RULESET_CONTENT (no summary)}; whitelist not written exactly (${WL_EXACT_ERR:-no message}), corrected by the daemon's sync"
        record content-loaded "${sum:-RULESET_CONTENT (no summary)}"
    else
        record content-failed "nft -f refused the contents: ${lerr}; sets stay empty until the daemon's sync"
    fi
    rm -rf -- "$work"
    return 0
}

case "${1:-}" in
    bypass)        mode_bypass ;;
    bypass-guard)  mode_bypass_guard ;;
    normal)        mode_normal ;;
    content)       mode_content ;;
    *) echo "usage: nftban-boot-early {bypass|bypass-guard|normal|content}" >&2; exit 2 ;;
esac
