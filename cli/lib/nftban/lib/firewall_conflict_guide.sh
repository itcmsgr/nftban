#!/usr/bin/env bash
# =============================================================================
# NFTBan - other firewalls and Fail2ban: what is there, the backup, the guidance
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="firewall_conflict_guide"
# meta:type="lib"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-29"
# meta:description="v1.242 (owner 2026-12-29): the one place with the facts and texts about another firewall manager or Fail2ban on this server. Used by the Go installer (new installation: installed, inactive), nftban enable (refused activation), nftban health conflicts, nftban status and nftban health. It reads only; nftban_fw_conflict_backup writes a copy into a folder that only root can read. Nothing here stops, disables or changes another program."
# meta:inventory.files="/var/lib/nftban/backup"
# meta:inventory.binaries="systemctl,nft,iptables-save,ip6tables-save,ufw,cp,diff,find,sha256sum,tee"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_DATA_DIR,NFTBAN_XF_ROOT,NFTBAN_INSTALLER_BIN"
# meta:inventory.config_files="/etc/ufw,/etc/default/ufw,/etc/firewalld,/etc/csf,/etc/sysconfig/iptables,/etc/sysconfig/ip6tables,/etc/iptables,/etc/fail2ban"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="show: any user; backup: root"
# =============================================================================
# Sourced library: defines functions only, changes no shell option. Safe under
# 'set -Eeuo pipefail' and IFS=$'\n\t'.

[[ -n "${_NFTBAN_FIREWALL_CONFLICT_GUIDE_LOADED:-}" ]] && return 0
_NFTBAN_FIREWALL_CONFLICT_GUIDE_LOADED=1
_NFTBAN_FWG_DIR="${BASH_SOURCE[0]%/*}"

# _fwg_load <function> <library>: loads a library next to this one when the function is missing.
_fwg_load() {
    declare -F "$1" >/dev/null 2>&1 && return 0
    # shellcheck source=/dev/null
    source "$_NFTBAN_FWG_DIR/$2" 2>/dev/null || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/$2" 2>/dev/null || return 1
    declare -F "$1" >/dev/null 2>&1
}

# nftban_fw_conflicts: one line per program, "<name>|<running|boot|running+boot>|<unit>[,<unit>]".
# The check itself is the one of the package scripts. rc 0: checked, and no line = no conflict.
# rc 1 and a message on stderr: not checked. That is never "no conflict".
nftban_fw_conflicts() {
    if ! _fwg_load nftban_exclusive_firewall_conflicts nftban_immutable_owned.sh; then
        echo "[NFTBan] The check for other firewalls could not run: nftban_immutable_owned.sh could not be loaded." >&2
        return 1
    fi
    nftban_exclusive_firewall_conflicts && return 0
    echo "[NFTBan] The check for other firewalls could not run: systemctl does not say which services run (for example in a chroot)." >&2
    return 1
}

nftban_fw_conflict_names() {
    local n s u out="" list
    list="$(nftban_fw_conflicts)" || return 1
    while IFS='|' read -r n s u; do
        [[ -n "$n" ]] && out+="${out:+,}$n"
    done <<< "$list"
    printf '%s\n' "$out"
}

# nftban_fw_foreign_rules: firewall rules of a program that no known service explains, as the
# installer's classifier sees them (read-only): "iptables", "firewalld", "unknown" or nothing.
nftban_fw_foreign_rules() {
    local ins="${NFTBAN_INSTALLER_BIN:-/usr/lib/nftban/bin/nftban-installer}" j v
    [[ -x "$ins" ]] || return 0
    j="$("$ins" --detect-external --json 2>/dev/null)" || return 0
    v="$(awk -F'"' '$2 == "verdict" && !f { print $4; f = 1 }' <<< "$j")" || v=""
    case "$v" in
        conflict) echo iptables ;;
        unknown)  echo unknown ;;
        *) if awk '/"active":/ { a = 1 } a && /"firewalld"/ { f = 1 } a && /\]/ { a = 0 } END { exit !f }' <<< "$j"; then echo firewalld; fi ;;
    esac
    return 0
}

_fwg_state_text() {
    case "$1" in
        running+boot) echo "running, starts at boot" ;;
        running)      echo "running, does not start at boot" ;;
        *)            echo "not running now, starts at boot" ;;
    esac
}

# nftban_fw_conflict_summary: one line for status and health; nothing without a conflict.
nftban_fw_conflict_summary() {
    local n s u out="" list
    list="$(nftban_fw_conflicts 2>/dev/null)" || { echo "Other firewalls could not be checked."; return 1; }
    while IFS='|' read -r n s u; do
        [[ -n "$n" ]] && out+="${out:+, }$n ($(_fwg_state_text "$s"))"
    done <<< "$list"
    [[ -n "$out" ]] || return 0
    echo "Also on this server: $out. Details: nftban health conflicts"
}

# _fwg_paths <name>: the configuration of one program, one path per line.
_fwg_paths() {
    case "$1" in
        ufw)       printf '%s\n' /etc/ufw /etc/default/ufw ;;
        firewalld) echo /etc/firewalld ;;
        csf)       echo /etc/csf ;;
        iptables)  echo /etc/sysconfig/iptables ;;
        ip6tables) echo /etc/sysconfig/ip6tables ;;
        netfilter-persistent) echo /etc/iptables ;;
        fail2ban)  echo /etc/fail2ban ;;
    esac
}

# nftban_fw_conflict_backup: copies the configuration of the programs found and the loaded rules
# into a new folder that only root can read. Prints "dir|", "copied|", "verified|", "unavailable|"
# and "failed|" lines and keeps them in <dir>/RESULT. rc 0 complete, 1 partial, 2 failed.
# Changes no firewall and no older backup. The folder has the layout of the other
# conflicts_fix_* backups (MANIFEST, RESTORE, SHA256SUMS, files/).
nftban_fw_conflict_backup() {
    local root="${NFTBAN_XF_ROOT:-}" base="${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup" d r n s u p label sum
    local ok=0 bad=0 have rules=0 list
    local -a res=() man=() back=()
    [[ -d "$base" ]] || base="$root/root"
    if ! d="$(umask 077; mktemp -d "$base/conflicts_fix_$(date -u +%Y%m%d_%H%M%S)_XXXXXX" 2>/dev/null)" \
       || ! mkdir -m 0700 -- "$d/files" 2>/dev/null; then
        echo "failed|no folder could be made in $base"
        return 2
    fi
    res+=("dir|$d")
    if ! list="$(nftban_fw_conflicts 2>/dev/null)"; then
        list=""; res+=("failed|configuration of other firewalls (could not be checked)"); bad=1
    fi
    while IFS='|' read -r n s u; do
        [[ -n "$n" ]] || continue
        man+=("$n: $s ($u)")
        have=0
        while IFS= read -r p; do
            [[ -e "$root$p" ]] || continue
            have=1
            if ! ( cd "$root/" && cp -a --parents -- "${p#/}" "$d/files/" ) 2>/dev/null; then
                res+=("failed|$p (could not be copied)"); bad=1; continue
            fi
            res+=("copied|$p")
            man+=("file ($n): $p")
            back+=("cp -a $d/files$p ${p%/*}/")
            if diff -r --no-dereference -- "$root$p" "$d/files$p" >/dev/null 2>&1; then
                res+=("verified|$p"); ok=1
            else
                res+=("failed|$p (the copy differs from the original)"); bad=1
            fi
        done < <(_fwg_paths "$n")
        if [[ $have -eq 0 ]]; then
            r="$(_fwg_paths "$n" | sed -n 1p)" || r="$n"
            res+=("unavailable|$r (does not exist)"); bad=1
        fi
    done <<< "$list"
    for p in nft iptables-save ip6tables-save; do
        case "$p" in nft) label="nftables rules"; r=nft-ruleset.txt ;; *) label="$p"; r="$p.rules" ;; esac
        if ! command -v "$p" >/dev/null 2>&1; then res+=("unavailable|$label (not installed)"); continue; fi
        # The sum of what the program printed must be the sum of what is on the disk.
        if sum="$(set -o pipefail; umask 077; if [[ "$p" == nft ]]; then nft list ruleset; else "$p"; fi 2>/dev/null | tee "$d/$r" 2>/dev/null | sha256sum)"; then
            res+=("copied|$label"); man+=("$label: $d/$r")
            if [[ "$(sha256sum < "$d/$r")" == "$sum" ]]; then res+=("verified|$label"); ok=1; rules=1
            else res+=("failed|$label (the copy is not complete)"); bad=1; fi
        else
            rm -f -- "$d/$r"
            res+=("failed|$label (could not be read or written)"); bad=1
        fi
    done
    [[ $rules -eq 1 ]] || bad=1
    if ! ( umask 077
           printf '%s\n' "${man[@]:-nothing found}" > "$d/MANIFEST" &&
           { echo "# NFTBan changed nothing on the programs in this backup. To put a file back by hand:"
             printf '%s\n' "${back[@]:-# no configuration file was copied}"
             echo "# Rules in *.txt and *.rules are for reading."; } > "$d/RESTORE" &&
           find "$d" -type f ! -name SHA256SUMS -exec sha256sum {} + > "$d/SHA256SUMS" &&
           sha256sum --quiet -c "$d/SHA256SUMS" ) >/dev/null 2>&1; then
        res+=("failed|list of checksums"); bad=1
    fi
    ( umask 077; printf '%s\n' "${res[@]}" > "$d/RESULT" ) 2>/dev/null || bad=1
    printf '%s\n' "${res[@]}"
    [[ $ok -eq 1 ]] || return 2
    return "$bad"
}

# _fwg_last_backup: the RESULT of the newest backup of this library; rc 1 without one.
_fwg_last_backup() {
    local b f="" x
    for b in "${NFTBAN_XF_ROOT:-}/root" "${NFTBAN_DATA_DIR:-/var/lib/nftban}/backup"; do
        for x in "$b"/conflicts_fix_*/RESULT; do
            [[ -r "$x" ]] || continue
            [[ -n "$f" && ! "$x" -nt "$f" ]] || f="$x"
        done
    done
    [[ -n "$f" ]] || return 1
    printf '%s\n' "$f"
}

# _fwg_active: 0 when the NFTBan table is loaded (not readable, or without root: when nftband runs).
_fwg_active() {
    if [[ $EUID -eq 0 ]] && _fwg_load nftban_nft_probe_table nft_probe.sh \
       && nftban_nft_probe_table ip nftban firewall-conflict-guide >/dev/null 2>&1; then
        [[ "$NFTBAN_NFT_PROBE_VERDICT" == "$NFTBAN_NFT_PROBE_PRESENT" ]]
    else systemctl is-active --quiet nftband.service >/dev/null 2>&1; fi
}

# _fwg_list <label> <item>...: "  label  a, b, c", at most 80 columns.
_fwg_list() {
    local line item sep="" first=1
    printf -v line '  %-22s' "$1"; shift
    [[ $# -gt 0 ]] || set -- nothing
    for item in "$@"; do
        if [[ $first -eq 0 && $((${#line} + ${#sep} + ${#item})) -gt 78 ]]; then
            printf '%s,\n' "$line"; printf -v line '%24s' ""; sep=""
        fi
        line+="$sep$item"; sep=", "; first=0
    done
    printf '%s\n' "$line"
}

_fwg_step() { _fwg_n=$((_fwg_n + 1)); printf '  %s. %s\n' "$_fwg_n" "$1"; }
_fwg_cmd()  { printf '       %s\n' "$@"; }

_fwg_panel_name() {
    case "$1" in
        directadmin) echo DirectAdmin ;; cpanel) echo cPanel ;; plesk) echo Plesk ;; cyberpanel) echo CyberPanel ;;
        hestia) echo HestiaCP ;; vesta) echo VestaCP ;; cwp) echo CWP ;; interworx) echo InterWorx ;; *) echo "$1" ;;
    esac
}

# _fwg_show_cmds <name> <state>: how to see what this program allows now.
_fwg_show_cmds() {
    case "$1:$2" in
        firewalld:running*) _fwg_cmd "firewall-cmd --list-all-zones" ;;
        firewalld:*)        _fwg_cmd "firewall-offline-cmd --list-all-zones" ;;
        ufw:running*)       _fwg_cmd "ufw status verbose" ;;
        ufw:*)              _fwg_cmd "ufw show added" ;;
        iptables:running*)  _fwg_cmd "iptables-save" ;;
        iptables:*)         _fwg_cmd "cat /etc/sysconfig/iptables" ;;
        ip6tables:running*) _fwg_cmd "ip6tables-save" ;;
        ip6tables:*)        _fwg_cmd "cat /etc/sysconfig/ip6tables" ;;
        netfilter-persistent:running*) _fwg_cmd "iptables-save" "ip6tables-save" ;;
        netfilter-persistent:*) _fwg_cmd "cat /etc/iptables/rules.v4 /etc/iptables/rules.v6" ;;
        csf:*)              echo "     CSF: its files csf.conf and csf.allow in /etc/csf." ;;
        fail2ban:running*)  _fwg_cmd "fail2ban-client status" ;;
    esac
}

# nftban_fw_conflict_guide <install|enable|show> [file with the backup lines]: the full guidance.
nftban_fw_conflict_guide() {
    local ctx="${1:-show}" bf="${2:-}" active=0 n s u k v w foreign="" it=it panel=none
    local fw_running=0 any_running=0 only_f2b=1 dir="" partial=0 _fwg_n=0 list
    local -a names=() states=() units=() copied=() verified=() missing=() failed=() own=() good=()
    if ! list="$(nftban_fw_conflicts 2>/dev/null)"; then
        printf '\n%s\n%s\n%s\n\n' "NFTBan could not check whether another firewall or Fail2ban is on this server." \
            "A file of NFTBan is missing or damaged. Install the NFTBan package again, then:" "  nftban health conflicts"
        return 1
    fi
    while IFS='|' read -r n s u; do
        [[ -n "$n" ]] || continue
        names+=("$n"); states+=("$s")
        [[ "$s" != running* ]] || any_running=1
        if [[ "$n" != fail2ban ]]; then only_f2b=0; [[ "$s" != running* ]] || fw_running=1; fi
    done <<< "$list"
    if [[ ${#names[@]} -eq 0 ]]; then
        foreign="$(nftban_fw_foreign_rules)" || foreign=""
        [[ -z "$foreign" ]] || { only_f2b=0; fw_running=1; any_running=1; }
    fi
    [[ "$ctx" == install ]] || ! _fwg_active || active=1   # install: only for an inactive one

    # 1. State
    echo ""
    if [[ ${#names[@]} -eq 0 && -z "$foreign" ]]; then
        if [[ $active -eq 1 ]]; then echo "NFTBan is active"; else echo "NFTBan is installed, but NOT ACTIVE"; fi
        echo ""
        echo "No other firewall and no Fail2ban is running or starts at boot."
        [[ $active -eq 1 ]] || echo "To activate NFTBan, as root: nftban enable"
        echo ""
        return 0
    fi
    if [[ $active -eq 1 ]]; then echo "NFTBan is active, but it is not alone"
    else echo "NFTBan is installed, but NOT ACTIVE"; fi
    [[ "$ctx" != enable ]] || echo "The activation was stopped before it changed anything."

    # 5. (read first: an incomplete backup stands directly below the state)
    [[ -n "$bf" ]] || bf="$(_fwg_last_backup)" || bf=""
    if [[ -n "$bf" && -r "$bf" ]]; then
        while IFS='|' read -r k v; do
            case "$k" in
                dir) dir="$v" ;; copied) copied+=("$v") ;; verified) verified+=("$v") ;;
                unavailable) missing+=("$v"); [[ "$v" == *"(not installed)" ]] || partial=1 ;;
                failed) failed+=("$v"); partial=1 ;;
            esac
        done < "$bf"
        [[ ${#verified[@]} -gt 0 ]] || partial=1
        if [[ ${#verified[@]} -eq 0 ]]; then echo "WARNING: the backup FAILED. Make your own copy first (step 1)."
        elif [[ $partial -eq 1 ]]; then echo "WARNING: the backup is NOT COMPLETE. Make your own copy first (step 1)."; fi
    fi
    echo ""

    # 2. What was found
    echo "Found on this server:"
    for k in "${!names[@]}"; do
        w="${names[$k]}"; [[ "$w" != csf ]] || w="csf, lfd"
        printf '  %-22s%s\n' "$w" "$(_fwg_state_text "${states[$k]}")"
    done
    case "$foreign" in
        "") ;;
        unknown) echo "  firewall rules        loaded, but NFTBan could not read them" ;;
        *) printf '  %-22s%s\n' "$foreign rules" "loaded, no service that NFTBan knows" ;;
    esac
    echo ""

    # 3. and 4.
    [[ ${#names[@]} -le 1 && -z "$foreign" ]] || it=them
    if [[ $active -eq 1 ]]; then
        echo "NFTBan did not change $it. The rules of NFTBan stay loaded."
        echo "Reason to act: only one program may manage the firewall and the IP bans."
        echo "Beside another one, NFTBan is not the only one who decides what is blocked."
    else
        echo "NFTBan did not change $it. NFTBan does not protect this server yet."
        echo "Reason: only one program may manage the firewall and the IP bans."
    fi
    echo ""

    # 5. Backup
    if [[ -n "$bf" && -r "$bf" ]]; then
        echo "Backup: ${dir:-none}"
        for v in ${verified[@]+"${verified[@]}"}; do good+=("$v"); done
        _fwg_list "Copied and verified:" ${good[@]+"${good[@]}"}
        _fwg_list "Not available:" ${missing[@]+"${missing[@]}"}
        _fwg_list "Failed:" ${failed[@]+"${failed[@]}"}
        echo ""
    elif [[ $EUID -eq 0 ]]; then
        echo "Backup: none yet"
        echo ""
        partial=1
    else
        echo "Backup: only root can see it"
        echo ""
    fi

    # 6. Steps
    echo "What to do, as root:"
    if [[ $partial -eq 1 ]]; then
        _fwg_step "Make your own copy:"
        _fwg_cmd "mkdir -m 700 /root/firewall-copy"
        for n in ${names[@]+"${names[@]}"}; do
            while IFS= read -r v; do [[ ! -e "${NFTBAN_XF_ROOT:-}$v" ]] || own+=("$v"); done < <(_fwg_paths "$n")
        done
        for v in ${own[@]+"${own[@]}"}; do _fwg_cmd "cp -a --parents $v /root/firewall-copy/"; done
        _fwg_cmd "nft list ruleset > /root/firewall-copy/nft-rules.txt"
    fi
    _fwg_step "Keep a second way in (the console of your provider)."
    if [[ ${#names[@]} -gt 0 || "$foreign" == iptables || "$foreign" == firewalld ]]; then
        _fwg_step "See what is allowed or banned now:"
        for k in "${!names[@]}"; do _fwg_show_cmds "${names[$k]}" "${states[$k]}"; done
        [[ -z "$foreign" ]] || _fwg_cmd "nft list ruleset"
    fi
    _fwg_step "Prepare NFTBan. Add each port that must stay open (SSH is added by itself):"
    _fwg_cmd "nftban port add 8443 tcp in"
    [[ $active -eq 1 ]] || {
        echo "     This only saves the port. It changes no firewall. See what is saved:"
        _fwg_cmd "cat /etc/nftban/ports.d/90-custom.conf"
    }
    _fwg_step "Switch off the other program:"
    if [[ -n "$foreign" ]]; then
        echo "     NFTBan does not know the program that loaded these rules."
        echo "     Use the guide of that program."
    fi
    units=()
    for n in ${names[@]+"${names[@]}"}; do
        case "$n" in
            ufw) _fwg_cmd "ufw disable" ;;
            csf)
                _fwg_load nftban_panel_detect nftban_panel_common.sh && panel="$(nftban_panel_detect 2>/dev/null)" || panel=none
                case "$panel" in
                    none|"") echo "     CSF: use the guide of CSF to switch it off." ;;
                    *) echo "     CSF: use the guide of $(_fwg_panel_name "$panel") to switch it off. The panel can start it again." ;;
                esac ;;
            *) units+=("$n") ;;
        esac
    done
    if [[ ${#units[@]} -gt 0 ]]; then
        v=""; for u in "${units[@]}"; do v+=" $u"; done
        _fwg_cmd "systemctl disable --now$v"
        # Its stop leaves the rules loaded.
        [[ "$v " != *" netfilter-persistent "* ]] || _fwg_cmd "netfilter-persistent flush"
        if [[ "$v " == *" iptables "* || "$v " == *" ip6tables "* ]]; then
            echo "     If 'nftban enable' still names iptables rules after this: reboot."
        fi
    fi
    if [[ $active -eq 0 ]]; then
        v=$((_fwg_n + 1))
        if [[ $fw_running -eq 1 ]]; then echo "     From here until step $v ends, the server has no firewall."
        elif [[ $only_f2b -eq 1 && $any_running -eq 1 ]]; then echo "     From here until step $v ends, no attacker is banned."; fi
        _fwg_step "Activate NFTBan:"
        _fwg_cmd "nftban enable"
        echo "     It prints a command 'nftban firewall confirm <ID>'. Test a new login, then"
        echo "     run that command within 5 minutes. Without it, or after a reboot before it,"
        echo "     NFTBan goes back to the state before."
    fi
    _fwg_step "Check:"
    _fwg_cmd "nftban status"
    echo ""

    # 7. and 8.
    if [[ $active -eq 0 && $any_running -eq 1 ]]; then
        if [[ $only_f2b -eq 1 ]]; then echo "Not ready? Do nothing. Fail2ban keeps working."
        else echo "Not ready? Do nothing. Your current firewall keeps working."; fi
    fi
    echo "See this again: nftban health conflicts"
    echo ""
}
