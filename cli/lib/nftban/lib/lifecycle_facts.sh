#!/usr/bin/env bash
# =============================================================================
# NFTBan - lifecycle facts for status / health (v1.235, row 486 contract D8)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="lifecycle_facts"
# meta:type="lib"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-06"
# meta:description="Collects and renders the four separate lifecycle facts that status and health must show (CLI_AUDIT_V1235/ROW486_BEHAVIOUR_CONTRACT_V1235.md, 'Status / health must show four separate facts'): STORED choice, APPLIED now, ON REBOOT, RECOVERY; plus the per-boot emergency bypass and the disable unit record. A mismatch is a named EXPECTED or DIVERGENCE line; an unread fact is UNKNOWN, never OK/DISABLED/0. Reads only; never changes state."
# meta:inventory.files="/var/lib/nftban/state/applied/meta,/run/nftban-writers/boot-bypass.state,/var/lib/nftban/state/commit-confirm.state,/etc/nftban/conf.d/services.conf,/etc/nftban/generated/nftban-boot.nft,/var/lib/nftban/state/disable-units.state,/etc/sysconfig/nftables.conf,/etc/nftables.conf"
# meta:inventory.binaries="nft,systemctl,grep"
# meta:inventory.env_vars="NFTBAN_STATE_DIR,NFTBAN_RUN_DIR,NFTBAN_LIB_DIR,NFTBAN_WRITERS_DIR,NFTBAN_BOOT_STATE_TRUST_UID"
# meta:inventory.config_files="/etc/nftban/conf.d/services.conf"
# meta:inventory.systemd_units="nftables.service,nftband.service,nftban-*.timer"
# meta:inventory.network=""
# meta:inventory.privileges="root for a complete read; partial reads render UNKNOWN"
# =============================================================================
# Authorities this file READS (it re-implements none of them):
#   nftban_master_switch_on        lib/service_control.sh   rc 0 on, 1 off
#   nftban_emergency_bypass_active lib/service_control.sh   rc 0 active, 1 inactive
#   nftban_boot_projection_state   lib/boot_projection.sh   prints active|inert|missing|unknown
# Each is loaded on demand from ${NFTBAN_LIB_DIR}/lib when not already defined; when an
# authority cannot be loaded, its fact is UNKNOWN (never guessed).
# =============================================================================

[[ -n "${_NFTBAN_LIFECYCLE_FACTS_LOADED:-}" ]] && return 0
_NFTBAN_LIFECYCLE_FACTS_LOADED=1

# The installer's include directive (internal/installer/render/sysconf.go IncludeDirective),
# DETECTED, never emitted: a regex, anchored and whitespace-tolerant, so a commented-out line
# does not count and this file carries no literal include line (P7 gate,
# scripts/ci/check-system-include-writer-authority.sh: only the fenced writer emits one).
_NFTBAN_LF_INCLUDE_RE='^[[:space:]]*include[[:space:]]+"/etc/nftban/generated/nftban-boot\.nft"'

# _nftban_lf_rc <cmd...> -> echoes the command's rc (never aborts the caller)
_nftban_lf_rc() { local rc=0; "$@" >/dev/null 2>&1 || rc=$?; printf '%s' "$rc"; }

# _nftban_lf_load_authorities: status and health do not source lib/service_control.sh
# or lib/boot_projection.sh themselves (status loads lib/nftban_service_control.sh, a
# different file). Load each authority on demand, as cmd_firewall.sh does: a lab3
# runtime pass (v1.235) read all three facts as UNKNOWN because nothing loaded them.
# A library that is absent or fails to load leaves its fact UNKNOWN.
_nftban_lf_load_authorities() {
    local lib="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib"
    if ! declare -F nftban_master_switch_on >/dev/null 2>&1 && [[ -r "$lib/service_control.sh" ]]; then
        # shellcheck source=/dev/null
        source "$lib/service_control.sh" 2>/dev/null || true
    fi
    if ! declare -F nftban_boot_projection_state >/dev/null 2>&1 && [[ -r "$lib/boot_projection.sh" ]]; then
        # shellcheck source=/dev/null
        source "$lib/boot_projection.sh" 2>/dev/null || true
    fi
    return 0
}

# --- the hold after a failed rollback (state/commit-confirm.rollback-failed) ------------------
# One classification for every reader: commit_confirm.sh, `nftban enable`, status and health.
# nftban_cc_hold_kind STATE_DIR: prints one word.
#   none        no hold                      failed     the record says rollback-failed
#   pending     the apply is still pending   stale      the record says confirmed, rolled-back or abandoned
#   unreadable  the record cannot be read    unknown    the record has no status that is known
#   traces      no record, but parts of an apply are there (see nftban_cc_hold_traces)
#   no-record   no record and no trace
nftban_cc_hold_kind() {
    local d="$1" rec st=""
    [[ -e "$d/commit-confirm.rollback-failed" || -L "$d/commit-confirm.rollback-failed" ]] || { printf 'none'; return 0; }
    rec="$d/commit-confirm.state"
    if [[ -e "$rec" || -L "$rec" ]]; then
        [[ -f "$rec" && ! -L "$rec" && -r "$rec" ]] || { printf 'unreadable'; return 0; }
        st="$(sed -n 's/^status=//p' "$rec" 2>/dev/null)" || { printf 'unreadable'; return 0; }
        case "$st" in
            rollback-failed) printf 'failed' ;;
            pending)         printf 'pending' ;;
            confirmed|rolled-back|abandoned) printf 'stale' ;;
            *)               printf 'unknown' ;;
        esac
    elif [[ -n "$(nftban_cc_hold_traces "$d")" ]]; then printf 'traces'
    else printf 'no-record'; fi
}

# nftban_cc_hold_traces STATE_DIR: one line for each part of an apply that is there without a record.
# Timers that cannot be listed count as a trace: "none" is said only when it was read.
nftban_cc_hold_traces() {
    local d="$1" t="" u _rest
    [[ ! -e "$d/commit-confirm" && ! -L "$d/commit-confirm" ]] || printf 'folder %s\n' "$d/commit-confirm"
    if t="$(systemctl list-units --all --plain --no-legend 'nftban-commit-rollback-*' 2>/dev/null)"; then
        while IFS=$' \t' read -r u _rest; do [[ -z "$u" ]] || printf 'unit %s\n' "$u"; done <<<"$t"
    else
        printf 'the rollback timers could not be listed\n'
    fi
    return 0
}

# nftban_cc_hold_text KIND [APPLY_ID]: what the hold is. nftban_cc_hold_next: the step that ends it.
nftban_cc_hold_text() {
    case "$1" in
        failed)     printf 'the rollback of apply %s FAILED' "${2:-UNKNOWN}" ;;
        pending)    printf 'the rollback of apply %s was interrupted and the apply is still pending' "${2:-UNKNOWN}" ;;
        stale)      printf 'a rollback hold is left over: apply %s is finished' "${2:-UNKNOWN}" ;;
        unreadable) printf 'a rollback hold is set and the record of the apply cannot be read' ;;
        traces)     printf 'a rollback hold without a record is set, cause unknown, and parts of an apply are there' ;;
        no-record)  printf 'a rollback hold without a record is set, cause unknown' ;;
        *)          printf 'a rollback hold is set and the state of the apply is not known' ;;
    esac
}
nftban_cc_hold_next() {
    case "$1" in
        failed)     printf 'nftban firewall rollback %s (retry), or after recovery: nftban firewall rollback --abandon' "${2:-}" ;;
        pending)    printf 'nftban firewall rollback %s' "${2:-}" ;;
        stale|no-record) printf 'nftban firewall rollback --abandon' ;;
        *)          printf 'nftban disable all, then nftban enable and its confirm, with no restart of the server in between' ;;
    esac
}

# nftban_lifecycle_collect: sets the LF_* globals and the LF_NOTES array.
nftban_lifecycle_collect() {
    local rc
    LF_NOTES=()
    _nftban_lf_load_authorities

    # --- STORED choice --------------------------------------------------------------
    LF_STORED=UNKNOWN
    if declare -F nftban_master_switch_on >/dev/null 2>&1; then
        rc="$(_nftban_lf_rc nftban_master_switch_on)"
        case "$rc" in
            0) LF_STORED=enabled ;;
            1) LF_STORED=disabled ;;
            # v1.235 K2/K2-c: INVALID / UNKNOWN are reported as such, never as enabled/disabled.
            2) LF_STORED="$(nftban_master_switch_invalid_text 2>/dev/null)" ;;
        esac
    fi

    # --- per-boot emergency bypass (contract §3/§6) ---------------------------------------
    # ACTIVE / DEGRADED (the backstop removed loaded NFTBan rules) / not present /
    # unit not enabled (would not act before the first load). The outcome comes from
    # /run/nftban-writers/boot-bypass.state (v1.241; per boot, tmpfs: written in early boot,
    # before /var may be mounted). Keys: outcome= primary|fallback-rename|created-inert|failed|
    # backstop-removed|backstop-failed|backstop-unknown, at=<UTC>, monotonic_us=, detail=.
    # v1.241 FS-RUN-ROOT: read only from the root-only directory, and only a root-owned regular
    # file (not a symlink). Unreadable (the auditor is not in the nftban group) or untrusted =
    # no outcome = the existing "guarantee UNKNOWN" branch below. The old /run/nftban record is
    # never read.
    LF_BYPASS=UNKNOWN; LF_BYPASS_UNIT=UNKNOWN
    local bs="${NFTBAN_WRITERS_DIR:-/run/nftban-writers}/boot-bypass.state" b_out="" b_at="" b_mono="" b_det=""
    if [[ -f "$bs" && ! -L "$bs" && -r "$bs" ]] \
       && [[ "$(stat -c '%u' -- "$bs" 2>/dev/null)" == "${NFTBAN_BOOT_STATE_TRUST_UID:-0}" ]]; then
        b_out="$(grep -m1 -E '^outcome=' "$bs" 2>/dev/null || true)"; b_out="${b_out#outcome=}"
        b_at="$(grep -m1 -E '^at=' "$bs" 2>/dev/null || true)"; b_at="${b_at#at=}"
        b_mono="$(grep -m1 -E '^monotonic_us=' "$bs" 2>/dev/null || true)"; b_mono="${b_mono#monotonic_us=}"
        b_det="$(grep -m1 -E '^detail=' "$bs" 2>/dev/null || true)"; b_det="${b_det#detail=}"
    fi
    LF_BYPASS_UNIT="$(systemctl is-enabled nftban-boot-bypass.service 2>/dev/null || true)"; LF_BYPASS_UNIT="${LF_BYPASS_UNIT:-UNKNOWN}"
    if declare -F nftban_emergency_bypass_active >/dev/null 2>&1; then
        rc="$(_nftban_lf_rc nftban_emergency_bypass_active)"
        case "$rc" in
            0) # GUARANTEE MET = outcome primary|fallback-rename|created-inert (the
               # authority above already confirmed nftban=disabled on /proc/cmdline).
               local _when="${b_at:-UNKNOWN time}"
               [[ "$b_mono" =~ ^[0-9]+$ ]] && _when="${_when}, T+$(( b_mono / 1000000 ))s"
               case "$b_out" in
                   primary|fallback-rename|created-inert)
                       LF_BYPASS="ACTIVE (guarantee met: outcome=${b_out}${b_at:+ at $b_at})" ;;
                   backstop-removed)
                       LF_BYPASS="DEGRADED (not a successful bypass: NFTBan rules WERE loaded during this bypass boot and removed (at ${_when}))" ;;
                   backstop-failed)
                       LF_BYPASS="DEGRADED (not a successful bypass: NFTBan rules WERE loaded during this bypass boot and the delete FAILED: NFTBan rules may still be active (at ${_when}))" ;;
                   backstop-unknown)
                       LF_BYPASS="DEGRADED (not a successful bypass: NFTBan rules were loaded during this bypass boot; the backstop outcome is UNKNOWN (at ${_when}))" ;;
                   failed)
                       LF_BYPASS="DEGRADED (the primary bypass FAILED${b_det:+: $b_det} (at ${_when}))" ;;
                   "") LF_BYPASS="ACTIVE (outcome record absent: guarantee UNKNOWN)" ;;
                   *)  LF_BYPASS="ACTIVE (unrecognised outcome '${b_out}': guarantee UNKNOWN)" ;;
               esac ;;
            1) if [[ "$LF_BYPASS_UNIT" == enabled ]]; then LF_BYPASS="not present (bypass unit enabled)"
               elif [[ "$LF_BYPASS_UNIT" == UNKNOWN ]]; then LF_BYPASS="not present (bypass unit state UNKNOWN)"
               else LF_BYPASS="not present; bypass unit ${LF_BYPASS_UNIT}"; fi ;;
        esac
    fi

    # --- commit-confirm (contract §4/§6) --------------------------------------------------
    local cs="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/commit-confirm.state" c_id="" c_dl="" c_st="" c_at="" now rem
    LF_CC_STATUS=""; LF_CC_CONFLICTS=""; LF_CC_KERNEL=""; LF_CC_RESTORE_DIFF=""
    # Applied baseline: rebuild --confirm needs a recorded last-known-good.
    local am="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/applied/meta" a_at=""
    if [[ ! -e "$am" ]]; then
        LF_BASELINE="no applied baseline (rebuild --confirm unavailable)"
    elif [[ ! -r "$am" ]]; then
        LF_BASELINE=UNKNOWN
    else
        a_at="$(grep -m1 -E '^at=' "$am" 2>/dev/null || true)"; a_at="${a_at#at=}"
        LF_BASELINE="applied baseline at ${a_at:-UNKNOWN time}"
    fi
    if [[ ! -e "$cs" ]]; then
        LF_CC="no apply awaiting confirmation (no record)"
    elif [[ ! -r "$cs" ]]; then
        LF_CC=UNKNOWN
    else
        c_id="$(grep -m1 -E '^apply_id=' "$cs" 2>/dev/null || true)"; c_id="${c_id#apply_id=}"
        c_dl="$(grep -m1 -E '^deadline_epoch=' "$cs" 2>/dev/null || true)"; c_dl="${c_dl#deadline_epoch=}"
        c_st="$(grep -m1 -E '^status=' "$cs" 2>/dev/null || true)"; c_st="${c_st#status=}"
        c_at="$(grep -m1 -E '^at=' "$cs" 2>/dev/null || true)"; c_at="${c_at#at=}"
        LF_CC_STATUS="$c_st"
        local c_cf=""
        c_cf="$(grep -m1 -E '^conflicts=' "$cs" 2>/dev/null || true)"; c_cf="${c_cf#conflicts=}"
        LF_CC_CONFLICTS="$c_cf"
        # v1.241 row 1313: files restored with metadata other than the baseline (separate from conflicts).
        local c_rd=""
        c_rd="$(grep -m1 -E '^restore_diff=' "$cs" 2>/dev/null || true)"; c_rd="${c_rd#restore_diff=}"
        LF_CC_RESTORE_DIFF="$c_rd"
        local c_k=""
        c_k="$(grep -m1 -E '^kernel=' "$cs" 2>/dev/null || true)"; c_k="${c_k#kernel=}"
        LF_CC_KERNEL="$c_k"
        case "$c_st" in
            pending)
                if [[ "$c_dl" =~ ^[0-9]+$ ]]; then
                    now="$(date +%s)"; rem=$(( c_dl - now ))
                    LF_CC="PENDING apply ${c_id:-UNKNOWN}: deadline $(date -u -d "@$c_dl" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$c_dl") ($( (( rem >= 0 )) && echo "${rem}s remaining" || echo "passed $(( -rem ))s ago; rollback due")); confirm with: nftban firewall confirm ${c_id:-<apply_id>}"
                else
                    LF_CC="PENDING apply ${c_id:-UNKNOWN}: deadline UNKNOWN; confirm with: nftban firewall confirm ${c_id:-<apply_id>}"
                fi ;;
            confirmed|rolled-back|rollback-failed) LF_CC="last outcome: ${c_st}${c_at:+ at $c_at}${c_id:+ (apply $c_id)}"
                # v1.242: what happened to the firewall that this apply had switched off.
                local c_pf="" c_pd=""
                c_pf="$(grep -m1 -E '^previous_firewall_result=' "$cs" 2>/dev/null || true)"; c_pf="${c_pf#previous_firewall_result=}"
                c_pd="$(grep -m1 -E '^previous_firewall_due=.' "$cs" 2>/dev/null || true)"
                if [[ -n "$c_pd" ]]; then LF_CC+="; the earlier firewall was NOT confirmed as active yet${c_pf:+: $c_pf}"
                elif [[ -n "$c_pf" ]]; then LF_CC+="; earlier firewall: $c_pf"; fi ;;
            # commit_confirm.sh `firewall rollback --abandon`: the operator gave up a
            # failed rollback; normal operation may resume. A last outcome, not a fault.
            abandoned) LF_CC="last outcome: abandoned (a failed rollback, abandoned by the operator)${c_at:+ at $c_at}${c_id:+ (apply $c_id)}" ;;
            *) LF_CC="UNKNOWN (unrecognised record status '${c_st}')" ;;
        esac
    fi

    # --- APPLIED now -------------------------------------------------------------------
    LF_TABLES=UNKNOWN
    local tl=""
    if command -v nft >/dev/null 2>&1 && tl="$(nft list tables 2>/dev/null)"; then
        local v4=no v6=no
        [[ $'\n'"$tl"$'\n' == *$'\n'"table ip nftban"$'\n'* ]] && v4=yes
        [[ $'\n'"$tl"$'\n' == *$'\n'"table ip6 nftban"$'\n'* ]] && v6=yes
        if [[ $v4 == yes && $v6 == yes ]]; then LF_TABLES=present
        elif [[ $v4 == no && $v6 == no ]]; then LF_TABLES=absent
        else LF_TABLES="partial (ip=$v4 ip6=$v6)"; fi
    fi
    LF_DAEMON="$(systemctl is-active nftband.service 2>/dev/null || true)"; LF_DAEMON="${LF_DAEMON:-UNKNOWN}"
    LF_TIMERS=UNKNOWN
    local tlist=""
    if tlist="$(systemctl list-units --type=timer --state=active --no-legend --plain 'nftban-*' 2>/dev/null)"; then
        LF_TIMERS="$(grep -c '\.timer' <<<"$tlist" || true)"
    fi

    # --- ON REBOOT ---------------------------------------------------------------------
    LF_NFTSVC="$(systemctl is-enabled nftables.service 2>/dev/null || true)"; LF_NFTSVC="${LF_NFTSVC:-UNKNOWN}"
    # v1.242: a disabled nftables.service is still started at boot by the enabled nftband.service.
    LF_LOADER=unknown
    declare -F nftban_rules_boot_loader >/dev/null 2>&1 && LF_LOADER="$(nftban_rules_boot_loader)"
    LF_INCLUDE=UNKNOWN
    local dc=""
    # NFTBAN_LF_DISTRO_CONFS: test-only override of the distro locations (EL, Debian, openSUSE).
    local -a _dcs=()
    IFS=' ' read -r -a _dcs <<<"${NFTBAN_LF_DISTRO_CONFS:-/etc/sysconfig/nftables.conf /etc/nftables.conf /etc/nftables/rules/main.nft}"
    for dc in "${_dcs[@]}"; do
        [[ -e "$dc" ]] || continue
        if [[ ! -r "$dc" ]]; then LF_INCLUDE=UNKNOWN; break; fi
        if grep -qE -- "$_NFTBAN_LF_INCLUDE_RE" "$dc" 2>/dev/null; then LF_INCLUDE=present; else LF_INCLUDE=absent; fi
        break
    done
    LF_PROJECTION=UNKNOWN
    if declare -F nftban_boot_projection_state >/dev/null 2>&1; then
        LF_PROJECTION="$(nftban_boot_projection_state 2>/dev/null || true)"
        case "$LF_PROJECTION" in active|inert|missing|unknown) ;; *) LF_PROJECTION=unknown ;; esac
        [[ "$LF_PROJECTION" == unknown ]] && LF_PROJECTION=UNKNOWN
    fi

    # --- RECOVERY (proven paths only; no "window" is claimed) -------------------------
    case "$LF_PROJECTION" in
        active) LF_RECOVERY="boot access = the SSH port(s) the projection opens, before the whitelist sync; console. NFTBAN_STARTUP_DELAY does not gate rule loading" ;;
        inert|missing) LF_RECOVERY="NFTBan loads no rules at boot (projection ${LF_PROJECTION}); console" ;;
        *) LF_RECOVERY="UNKNOWN (projection state not read); console" ;;
    esac

    # --- disable unit record -----------------------------------------------------------
    local ur="${NFTBAN_STATE_DIR:-/var/lib/nftban/state}/disable-units.state" ra=""
    if [[ ! -e "$ur" ]]; then
        LF_UNITREC="no record (prior unit state unknown)"
    elif [[ ! -r "$ur" ]]; then
        LF_UNITREC=UNKNOWN
    else
        ra="$(grep -m1 -E '^# recorded_at=' "$ur" 2>/dev/null || true)"
        LF_UNITREC="unit record present (recorded_at ${ra#\# recorded_at=})"
        [[ -n "$ra" ]] || LF_UNITREC="unit record present (recorded_at UNKNOWN)"
    fi

    # --- named mismatches ---------------------------------------------------------------
    # v1.235 audit K6: D10 KEEPS the kernel state (owner); report the recorded kernel fact, never
    # "rules removed". Unrestored conflicts mean the rollback is INCOMPLETE: a divergence.
    local _hold; _hold="$(nftban_cc_hold_kind "${NFTBAN_STATE_DIR:-/var/lib/nftban/state}")" || _hold=unknown
    case "$_hold" in
        none|failed) ;;
        *) LF_NOTES+=("DIVERGENCE: HOLD: $(nftban_cc_hold_text "$_hold" "$c_id"): NFTBan writers are held. Next, as root: $(nftban_cc_hold_next "$_hold" "$c_id")") ;;
    esac
    [[ "$LF_CC_STATUS" == rollback-failed ]] && LF_NOTES+=("DIVERGENCE: ROLLBACK FAILED (D10 hold): NFTBan writers are held until the operator retries the rollback or abandons it; kernel: ${LF_CC_KERNEL:-UNKNOWN (not recorded)}")
    [[ -n "$LF_CC_CONFLICTS" ]] && LF_NOTES+=("DIVERGENCE: rollback INCOMPLETE: file(s) edited again after the apply were NOT restored, left untouched: ${LF_CC_CONFLICTS}")
    [[ -n "$LF_CC_RESTORE_DIFF" ]] && LF_NOTES+=("DIVERGENCE: rollback INCOMPLETE: restored file(s) differ from the baseline (mode/owner/group/ACL/SELinux): ${LF_CC_RESTORE_DIFF}; repair as the rollback printed, then retry it")
    [[ "$LF_CC" == UNKNOWN* ]] && LF_NOTES+=("UNKNOWN: commit-confirm record not read")
    if [[ "$LF_BYPASS" == DEGRADED* ]]; then
        LF_NOTES+=("DIVERGENCE: emergency bypass DEGRADED: ${LF_BYPASS#DEGRADED (}")
        LF_NOTES[-1]="${LF_NOTES[-1]%)}"
        return 0
    fi
    if [[ "$LF_BYPASS" == ACTIVE* ]]; then
        LF_NOTES+=("EXPECTED: EMERGENCY BYPASS ACTIVE for this boot (kernel nftban=disabled); stored choice: ${LF_STORED}. The projection reads INERT because the shipped inert file is bind-mounted over it for this boot only")
        return 0
    fi
    [[ "$LF_BYPASS" == UNKNOWN ]] && LF_NOTES+=("UNKNOWN: emergency bypass state not read")
    [[ "$LF_BYPASS" == "not present; bypass unit "* ]] && LF_NOTES+=("DIVERGENCE: the bypass unit is ${LF_BYPASS_UNIT}: the emergency bypass would not act before the first load")
    case "$LF_STORED" in
        enabled)
            [[ "$LF_TABLES" == absent ]] && LF_NOTES+=("DIVERGENCE: stored enabled, NFTBan tables absent in the kernel")
            [[ "$LF_TABLES" == partial* ]] && LF_NOTES+=("DIVERGENCE: stored enabled, NFTBan tables ${LF_TABLES}")
            [[ "$LF_PROJECTION" == inert ]] && LF_NOTES+=("DIVERGENCE: stored enabled, projection inert (NFTBan rules will not load at reboot)")
            [[ "$LF_PROJECTION" == missing ]] && LF_NOTES+=("DIVERGENCE: stored enabled, projection missing (NFTBan rules will not load at reboot)")
            [[ "$LF_LOADER" == none ]] && LF_NOTES+=("DIVERGENCE: stored enabled, nftables.service is ${LF_NFTSVC} and nothing starts it at boot (the projection is not loaded at boot)")
            [[ "$LF_LOADER" == unknown ]] && LF_NOTES+=("UNKNOWN: whether nftables.service is started at boot was not read")
            [[ "$LF_INCLUDE" == absent ]] && LF_NOTES+=("DIVERGENCE: stored enabled, the NFTBan include is absent from the distro nftables config") ;;
        disabled)
            if [[ "$LF_TABLES" == present || "$LF_TABLES" == partial* ]]; then
                if [[ "$LF_PROJECTION" == inert || "$LF_PROJECTION" == missing ]]; then
                    LF_NOTES+=("EXPECTED: stored disabled, NFTBan rules still active (expected after plain disable; removed at next reboot)")
                else
                    LF_NOTES+=("DIVERGENCE: stored disabled, NFTBan rules active and projection ${LF_PROJECTION} (they would load again at reboot)")
                fi
            fi
            [[ "$LF_PROJECTION" == active && "$LF_TABLES" == absent ]] && LF_NOTES+=("DIVERGENCE: stored disabled, projection active (NFTBan rules would load at reboot)") ;;
        INVALID*)
            # v1.235 K2: nothing switch-dependent changes while the value is invalid; the boot
            # loads whatever projection was last published.
            LF_NOTES+=("DIVERGENCE: NFTBAN_ENABLED is INVALID: rules, units and the boot projection are NOT changed until it is set to true or false; the next boot loads the last published projection (${LF_PROJECTION})") ;;
        *) LF_NOTES+=("UNKNOWN: stored choice not read; lifecycle consistency cannot be evaluated") ;;
    esac
    [[ "$LF_TABLES" == UNKNOWN ]] && LF_NOTES+=("UNKNOWN: kernel tables not read")
    [[ "$LF_PROJECTION" == UNKNOWN ]] && LF_NOTES+=("UNKNOWN: boot projection state not read")
    return 0
}

# nftban_lifecycle_render: human block (call after nftban_lifecycle_collect)
nftban_lifecycle_render() {
    local n by=""
    echo ""
    echo "  Protection lifecycle"
    printf "  %-20s %s\n" "Stored choice......." "$LF_STORED"
    printf "  %-20s %s\n" "Applied now........." "tables ${LF_TABLES} · daemon ${LF_DAEMON} · timers active ${LF_TIMERS}"
    case "$LF_LOADER" in nftband.service) by=" (started by $LF_LOADER)" ;; nftban-boot-content.service) by=" (rules loaded by $LF_LOADER)" ;; esac
    printf "  %-20s %s\n" "On reboot..........." "nftables.service ${LF_NFTSVC}${by} · include ${LF_INCLUDE} · projection ${LF_PROJECTION}"
    printf "  %-20s %s\n" "Recovery............" "$LF_RECOVERY"
    printf "  %-20s %s\n" "Emergency bypass...." "$LF_BYPASS"
    printf "  %-20s %s\n" "Commit-confirm......" "$LF_CC"
    printf "  %-20s %s\n" "Applied baseline...." "$LF_BASELINE"
    printf "  %-20s %s\n" "Disable record......" "$LF_UNITREC"
    for n in "${LF_NOTES[@]+"${LF_NOTES[@]}"}"; do printf '    %s\n' "$n"; done
}

# nftban_lifecycle_json: one JSON object (call after nftban_lifecycle_collect)
nftban_lifecycle_json() {
    local n notes=""
    esc() { local s="${1//\\/\\\\}"; s="${s//\"/\\\"}"; printf '%s' "$s"; }
    for n in "${LF_NOTES[@]+"${LF_NOTES[@]}"}"; do notes+="${notes:+,}\"$(esc "$n")\""; done
    printf '{"stored":"%s","applied":{"tables":"%s","daemon":"%s","timers_active":"%s"},"on_reboot":{"nftables_service":"%s","nftables_started_by":"%s","include":"%s","projection":"%s"},"recovery":"%s","emergency_bypass":"%s","commit_confirm":"%s","applied_baseline":"%s","disable_record":"%s","notes":[%s]}' \
        "$(esc "$LF_STORED")" "$(esc "$LF_TABLES")" "$(esc "$LF_DAEMON")" "$(esc "$LF_TIMERS")" \
        "$(esc "$LF_NFTSVC")" "$(esc "$LF_LOADER")" "$(esc "$LF_INCLUDE")" "$(esc "$LF_PROJECTION")" "$(esc "$LF_RECOVERY")" \
        "$(esc "$LF_BYPASS")" "$(esc "$LF_CC")" "$(esc "$LF_BASELINE")" "$(esc "$LF_UNITREC")" "$notes"
}
