#!/usr/bin/env bash
# =============================================================================
# NFTBan - displaced package-manager config recovery (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="displaced_config"
# meta:type="lib"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="P12-E01 + OPEN-STALE-CONFFILE-ARTIFACT-SEMANTIC-REENTRY (owner decisions 2026-12-06). Package-manager leftovers under /etc/nftban (*.rpmsave, *.rpmorig, *.dpkg-old) are never loaded: every loader globs *.conf. One check, shared by `nftban health diagnostics` (report) and the repair paths (heal: package scriptlets, helpers/autoheal.sh, `nftban health fix displaced`). Heal: blacklist entries missing from the active blacklist.d are re-banned through the normal `nftban ban` path with their original comment (refusals are logged, never forced); displaced whitelist entries are NOT restored (owner review pending) and are reported as needs-review; module *.local copies and generated files (nftables.conf.*) are archived. Every handled file is MOVED to /var/lib/nftban/backups/displaced/<UTC>/<relative path> (root-only). Idempotent."
# meta:inventory.files="/etc/nftban,/var/lib/nftban/backups/displaced,/var/log/nftban/installer.log"
# meta:inventory.binaries="find,awk,mv,mkdir,chmod,chown,date,stat"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DISPLACED_BACKUP_DIR,NFTBAN_DISPLACED_LOG,NFTBAN_DISPLACED_NFTBAN_BIN"
# meta:inventory.config_files="/etc/nftban/blacklist.d,/etc/nftban/whitelist.d"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="report: any user; heal: root"
# =============================================================================
# Every location is a variable so tests run against a temp tree:
#   NFTBAN_CONFIG_DIR             /etc/nftban
#   NFTBAN_DISPLACED_BACKUP_DIR   /var/lib/nftban/backups/displaced (fhs-spec, root:root 0700)
#   NFTBAN_DISPLACED_LOG          /var/log/nftban/installer.log (heal actions are appended)
#   NFTBAN_DISPLACED_NFTBAN_BIN   /usr/sbin/nftban (the normal ban path)
# No direct nft writes: a restored blacklist entry goes through `nftban ban`, which persists it
# into blacklist.d/99-manual.conf and applies it through the daemon.
# =============================================================================

[[ -n "${_NFTBAN_DISPLACED_CONFIG_LOADED:-}" ]] && return 0
_NFTBAN_DISPLACED_CONFIG_LOADED=1
# shellcheck source=/usr/lib/nftban/lib/log_append.sh
declare -F nftban_log_line nftban_log_append nftban_log_tee nftban_make_dir >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/log_append.sh" || true

_nftban_dsp_cfg() { printf '%s' "${NFTBAN_CONFIG_DIR:-/etc/nftban}"; }

# nftban_displaced_whitelist_policy -> "review" | "restore"
# The ONE switch for displaced WHITELIST entries. Owner 2026-12-06: a whitelist entry grants
# full access, so it is never re-added automatically while the review is pending; each missing
# entry is reported as needs-review and the displaced file stays in place.
nftban_displaced_whitelist_policy() { printf 'review'; }

# _nftban_dsp_find -> NUL-separated displaced files. patterns.d/ is BotScan's
# (nftban_botscan_pattern_sidecars / nftban_botscan_migrate_legacy_patterns).
_nftban_dsp_find() {
    local c
    c=$(_nftban_dsp_cfg)
    [[ -d "$c" ]] || return 0
    find "$c" -path "$c/patterns.d" -prune -o -type f \
         \( -name '*.rpmsave' -o -name '*.rpmorig' -o -name '*.dpkg-old' \) -print0 2>/dev/null
}

# _nftban_dsp_missing <displaced> <list dir> -> "entry<TAB>comment" for every entry of the
# displaced list that no active <dir>/*.conf carries (first token of each non-comment line).
_nftban_dsp_missing() {
    local f="$1" d="$2" a
    local -a act=()
    for a in "$d"/*.conf; do [[ -f "$a" ]] && act+=("$a"); done
    # The active set is ONE stream (cat), so an empty or absent active list still counts.
    awk -v OFS='\t' '
        function parse(   l, c, p) {
            l = $0; sub(/^[ \t]+/, "", l)
            if (l == "" || substr(l, 1, 1) == "#") return 0
            c = ""; p = index(l, "#")
            if (p > 0) { c = substr(l, p + 1); l = substr(l, 1, p - 1) }
            sub(/^[ \t]+/, "", c); sub(/[ \t]+$/, "", c)
            split(l, w, /[ \t]+/); E = w[1]; C = c
            return E != ""
        }
        FILENAME == ARGV[1] { if (parse()) act[E] = 1; next }
        parse() && !(E in act) && !(E in seen) { seen[E] = 1; print E, C }
    ' <(cat "${act[@]}" </dev/null 2>/dev/null) "$f" 2>/dev/null
}

# _nftban_dsp_keys_differ <displaced .local> <reference> -> space-separated KEYs whose value in
# the displaced copy is missing from, or different in, the reference.
_nftban_dsp_keys_differ() {
    awk '
        function kv(   l) {
            l = $0; sub(/^[ \t]+/, "", l); sub(/^export[ \t]+/, "", l)
            if (l !~ /^[A-Za-z_][A-Za-z0-9_]*=/) return 0
            K = l; sub(/=.*/, "", K)
            V = l; sub(/^[^=]*=/, "", V); sub(/[ \t]+#.*$/, "", V); sub(/[ \t]+$/, "", V)
            gsub(/^["\047]|["\047]$/, "", V)
            return 1
        }
        FILENAME == ARGV[1] { if (kv()) r[K] = V; next }
        kv() && (!(K in r) || r[K] != V) && !(K in s) { s[K] = 1; printf "%s%s", (n++ ? " " : ""), K }
    ' "$2" "$1" 2>/dev/null
}

# _nftban_dsp_local_ref <displaced .local> -> the file it is compared with: the active .local,
# else the module default it overrides (main.conf.local -> main.conf), else /dev/null.
_nftban_dsp_local_ref() {
    local active="${1%.*}"
    if [[ -f "$active" ]]; then printf '%s' "$active"
    elif [[ -f "${active%.local}" ]]; then printf '%s' "${active%.local}"
    else printf '/dev/null'; fi
}

# _nftban_dsp_class <relative path> -> blacklist | whitelist | local | archive
_nftban_dsp_class() {
    case "$1" in
        blacklist.d/*) printf 'blacklist' ;;
        whitelist.d/*) printf 'whitelist' ;;
        *.local.*)     printf 'local' ;;
        *)             printf 'archive' ;;
    esac
}

# _nftban_dsp_log <line>: print, and append a timestamped copy to the installer log.
_nftban_dsp_log() {
    local log="${NFTBAN_DISPLACED_LOG-/var/log/nftban/installer.log}"
    printf '%s\n' "$1"
    if [[ -n "$log" && -d "$(dirname -- "$log")" ]]; then
        nftban_log_line "$log" "$(date -u +%Y-%m-%dT%H:%M:%SZ) [displaced-config] $1" || true
    fi
}

# _nftban_dsp_archive <file> <relative path> <stamp> -> prints the destination. Moves (never
# deletes) into the root-only backup tree; refuses a symlinked or foreign-owned backup root.
_nftban_dsp_archive() {
    local f="$1" rel="$2" stamp="$3" root dst d
    root="${NFTBAN_DISPLACED_BACKUP_DIR:-/var/lib/nftban/backups/displaced}"
    for d in "$(dirname -- "$root")" "$root"; do
        if [[ -L "$d" ]]; then echo "backup directory $d is a symlink" >&2; return 1; fi
        if [[ ! -d "$d" ]]; then ( umask 077; mkdir -p -- "$d" ) || return 1; fi
        if [[ $EUID -eq 0 && "$(stat -c '%u' -- "$d" 2>/dev/null)" != 0 ]]; then
            echo "backup directory $d is not root-owned" >&2; return 1
        fi
    done
    dst="$root/$stamp/$rel"
    ( umask 077; mkdir -p -- "$(dirname -- "$dst")" ) || return 1
    mv -- "$f" "$dst" || return 1
    chmod 0600 -- "$dst" 2>/dev/null || true
    if [[ $EUID -eq 0 ]]; then chown root:root -- "$dst" 2>/dev/null || true; fi
    printf '%s' "$dst"
}

# _nftban_dsp_ban <entry> <comment> <relative path> -> prints the outcome text;
# rc 0 restored, 1 refused (final), 2 failed (retried by the next run).
_nftban_dsp_ban() {
    local ip="$1" cm="$2" rel="$3" bin out rc=0 why
    # Same format gate as the CLI, and never an option: an entry starting with '-' is refused.
    if [[ ! "$ip" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; then
        printf 'invalid IP/CIDR'; return 1
    fi
    cm="${cm//[$'\001'-$'\037']/ }"
    [[ -n "$cm" ]] || cm="restored from displaced ${rel}"
    bin="${NFTBAN_DISPLACED_NFTBAN_BIN:-/usr/sbin/nftban}"
    out=$("$bin" ban "$ip" --reason "$cm" </dev/null 2>&1) || rc=$?
    if (( rc == 0 )) && [[ -n "$(_nftban_dsp_missing <(printf '%s\n' "$ip") "$(_nftban_dsp_cfg)/blacklist.d")" ]]; then
        rc=1   # "success" without a persisted entry = the ban path declined it (exempt / class)
    fi
    (( rc == 0 )) && { printf 'restored'; return 0; }
    why=$(printf '%s\n' "$out" | awk 'tolower($0) ~ /whitelist|non-bannable|non-public|invalid ip|exempt|well-known|refusing|not banned/ { l = $0 } END { print l }')
    why="${why#"${why%%[![:space:]]*}"}"
    if [[ -n "$why" ]]; then printf '%s' "${why:0:200}"; return 1; fi
    why=$(printf '%s\n' "$out" | awk 'NF { l = $0 } END { print l }')
    printf 'ban path failed (rc=%s): %s' "$rc" "${why:0:200}"
    return 2
}

# nftban_displaced_whitelist_handle report|heal <file> <relative path> <stamp>
# The ONE place displaced WHITELIST files are handled, switched by
# nftban_displaced_whitelist_policy. "review" (the only policy today): each entry missing from
# the active whitelist is printed as needs-review and the file stays in place (nothing archived
# until it is reviewed); a file whose entries are all already active is archived by heal.
# rc 0 = nothing to report (heal: archived), 1 = review items or a failure remain.
nftban_displaced_whitelist_handle() {
    local mode="$1" f="$2" rel="$3" stamp="$4" ip cm dst c
    local -i n=0
    c=$(_nftban_dsp_cfg)
    case "$(nftban_displaced_whitelist_policy)" in
        review) ;;
        *) echo "${rel}: unknown whitelist policy; nothing changed"; return 1 ;;
    esac
    while IFS=$'\t' read -r ip cm; do
        [[ -n "$ip" ]] || continue
        n+=1
        echo "${rel}: ${ip}${cm:+ (# ${cm})} needs review: not in the active whitelist, not restored automatically. After review: nftban whitelist add --static ${ip}, or delete ${f}"
    done < <(_nftban_dsp_missing "$f" "$c/whitelist.d")
    (( n == 0 )) || return 1
    if [[ "$mode" == "report" ]]; then
        echo "${rel}: every entry is already in the active whitelist (archived by the next repair)"
        return 1
    fi
    if dst=$(_nftban_dsp_archive "$f" "$rel" "$stamp"); then
        _nftban_dsp_log "ARCHIVED ${rel} -> ${dst} (every entry already active)"
        return 0
    fi
    _nftban_dsp_log "FAILED to archive ${rel} (left in place)"
    return 1
}

# nftban_displaced_config_check report|heal
#   report: one line per finding, nothing changed. rc 0 = nothing displaced, 1 = findings.
#   heal (root in production; a non-root run fails per file and leaves it in place): restore/archive as described in the header. rc 0 = nothing left, 1 = something
#         failed or a whitelist review item remains (left in place for the next run / review).
nftban_displaced_config_check() {
    local mode="${1:-report}" c f rel cls stamp ip cm res rc=0 dst keys ref
    local -i failed=0 n=0
    c=$(_nftban_dsp_cfg)
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    while IFS= read -r -d '' f; do
        rel="${f#"$c"/}"
        cls=$(_nftban_dsp_class "$rel")
        if [[ "$mode" == "report" && ! -r "$f" ]]; then
            echo "${rel}: present but not readable by this user (run nftban health diagnostics as root for details)"
            rc=1; continue
        fi
        case "$cls" in
            blacklist)
                n=$(_nftban_dsp_missing "$f" "$c/blacklist.d" | awk 'END { print NR }')
                if [[ "$mode" == "report" ]]; then
                    echo "${rel}: ${n} entries missing from the active blacklist (restored by the next repair: nftban health fix displaced)"
                    rc=1; continue
                fi
                failed=0
                while IFS=$'\t' read -r ip cm; do
                    [[ -n "$ip" ]] || continue
                    res=$(_nftban_dsp_ban "$ip" "$cm" "$rel") && n=0 || n=$?
                    case "$n" in
                        0) _nftban_dsp_log "RESTORED blacklist entry ${ip} from ${rel}${cm:+ (# ${cm})}" ;;
                        1) _nftban_dsp_log "REFUSED blacklist entry ${ip} from ${rel}: ${res}" ;;
                        *) _nftban_dsp_log "FAILED blacklist entry ${ip} from ${rel}: ${res} (kept for the next run)"; failed+=1 ;;
                    esac
                done < <(_nftban_dsp_missing "$f" "$c/blacklist.d")
                if (( failed > 0 )); then
                    _nftban_dsp_log "KEPT ${rel}: ${failed} entries could not be applied now; the next repair retries"
                    rc=1; continue
                fi
                if dst=$(_nftban_dsp_archive "$f" "$rel" "$stamp"); then
                    _nftban_dsp_log "ARCHIVED ${rel} -> ${dst}"
                else
                    _nftban_dsp_log "FAILED to archive ${rel} (left in place)"; rc=1
                fi
                ;;
            whitelist)
                nftban_displaced_whitelist_handle "$mode" "$f" "$rel" "$stamp" || rc=1
                ;;
            local)
                ref=$(_nftban_dsp_local_ref "$f")
                keys=$(_nftban_dsp_keys_differ "$f" "$ref")
                if [[ "$mode" == "report" ]]; then
                    echo "${rel}: displaced override, not applied${keys:+ (keys differing from ${ref##*/}: ${keys})}; archived by the next repair"
                    rc=1; continue
                fi
                if ! dst=$(_nftban_dsp_archive "$f" "$rel" "$stamp"); then
                    _nftban_dsp_log "FAILED to archive ${rel} (left in place)"; rc=1; continue
                fi
                if [[ -n "$keys" ]]; then
                    _nftban_dsp_log "WARNING: ARCHIVED ${rel} -> ${dst}; it set values that are NOT applied (keys differing from ${ref##*/}: ${keys}). Review the copy; set what you still need in the active override."
                else
                    _nftban_dsp_log "ARCHIVED ${rel} -> ${dst} (same values as ${ref##*/})"
                fi
                ;;
            *)
                if [[ "$mode" == "report" ]]; then
                    case "$rel" in
                        nftables.conf.*) echo "${rel}: older release ruleset; never restore it by hand, the live file is rendered from the shipped template (archived by the next repair)" ;;
                        *) echo "${rel}: not loaded (archived by the next repair)" ;;
                    esac
                    rc=1; continue
                fi
                if dst=$(_nftban_dsp_archive "$f" "$rel" "$stamp"); then
                    _nftban_dsp_log "ARCHIVED ${rel} -> ${dst} (not loaded; never restored)"
                else
                    _nftban_dsp_log "FAILED to archive ${rel} (left in place)"; rc=1
                fi
                ;;
        esac
    done < <(_nftban_dsp_find)
    return "$rc"
}
