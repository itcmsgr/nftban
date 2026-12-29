#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.177 - Panel-aware HTTP access-log discovery (shared)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_http_logs"
# meta:type="lib"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-06-12"
# meta:description="Shared panel-aware HTTP access-log discovery for the SHELL surfaces — BotScan (timer→shell, real runtime) and shell LoginMon-WordPress (classic-mode/CLI). Detects the control panel (DirectAdmin/cPanel/Plesk) and web stack, expands panel-appropriate + generic access-log globs, filters to existing+readable files, excludes error logs, dedups, and bounds the result (most-recently-modified, capped count). Replaces the legacy single-file first-match logic on those SHELL surfaces; it does NOT cover the Go daemon (internal/loginmon) runtime login path, whose WordPress/web watcher is deferred to v1.178 (see V1_178_LOGINMON_WEB_RUNTIME_AUTHORITY_SCOPE_STUB.md) — do not read this as fleet-wide replacement. Also provides a bounded incremental (offset/inode) reader so a timer cycle does not re-scan whole domain logs from BOF, with rotation/truncation handling. Honors a multi-glob config override; never silently blind when auto-detect can still find logs. Read-only/no-mutation except its own offset state-dir under DATA_DIR."
# meta:input="env: NFTBAN_HTTP_LOG_PATHS (override globs), NFTBAN_HTTP_LOG_MAX_FILES, NFTBAN_HTTP_LOG_MAX_BYTES, NFTBAN_HTTP_LOG_OFFSET_DIR, NFTBAN_DATA_DIR"
# meta:output="newline-separated access-log paths; bounded line streams"
# meta:depends="bash,stat,find"
# meta:inventory.files="cli/lib/nftban/core/nftban_botscan.sh,cli/lib/nftban/core/nftban_login_classic.sh"
# meta:inventory.binaries="stat,find,tail,wc"
# meta:inventory.env_vars="NFTBAN_HTTP_LOG_PATHS,NFTBAN_HTTP_LOG_MAX_FILES,NFTBAN_HTTP_LOG_MAX_BYTES,NFTBAN_HTTP_LOG_OFFSET_DIR,NFTBAN_DATA_DIR"
# meta:inventory.config_files="/etc/nftban/conf.d/botscan/main.conf,/etc/nftban/conf.d/login/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_put_line nftban_make_dir nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/nft_writers.sh" || true
# Idempotent source guard
[[ -n "${_NFTBAN_HTTP_LOGS_SOURCED:-}" ]] && return 0
_NFTBAN_HTTP_LOGS_SOURCED=1

# Bounds (overridable via env/config). Defaults are conservative for busy hosts.
: "${NFTBAN_HTTP_LOG_MAX_FILES:=500}"           # cap discovered logs per cycle
: "${NFTBAN_HTTP_LOG_MAX_BYTES:=10485760}"      # 10 MiB read per file per cycle
: "${NFTBAN_HTTP_LOG_OFFSET_DIR:=${NFTBAN_DATA_DIR:-/var/lib/nftban}/http-log-offsets}"

# Last-discovery diagnostics (populated by nftban_http_discover_access_logs).
_NFTBAN_HTTP_LAST_PANEL=""
_NFTBAN_HTTP_LAST_SELECTED=()
_NFTBAN_HTTP_LAST_SKIPPED=()   # "path: reason"

# Last-classification diagnostics (populated by nftban_http_classify_candidates).
# These describe SERVICE-ACCOUNT readability, used by the diagnostic/health surfaces
# only — NOT the hot scan path.
_NFTBAN_HTTP_LAST_CANDIDATES=()      # existing, class-valid candidate access logs (pre-readability)
_NFTBAN_HTTP_LAST_UNREADABLE=()      # candidates the service account cannot read
_NFTBAN_HTTP_LAST_INVALID=()         # readable candidates whose CONTENT is not an HTTP access log
_NFTBAN_HTTP_READ_VERDICT=""         # OK | NEVER_OBSERVED | INVALID_SOURCE | DEGRADED | UNKNOWN | WARN_NO_LOGS | NO_LOGS
_NFTBAN_HTTP_READ_PERSPECTIVE=""     # how readability was evaluated (honest reporting)
_NFTBAN_HTTP_READ_STACK=""           # detected web stack at classification time
_NFTBAN_HTTP_READ_COUNT_TOTAL=0
_NFTBAN_HTTP_READ_COUNT_READABLE=0
_NFTBAN_HTTP_READ_COUNT_UNREADABLE=0
_NFTBAN_HTTP_READ_COUNT_UNKNOWN=0
_NFTBAN_HTTP_COUNT_VALID=0           # readable + content is a valid HTTP access log (active/quiet)
_NFTBAN_HTTP_COUNT_NEVER=0           # readable + class-valid + empty (NEVER_OBSERVED)
_NFTBAN_HTTP_COUNT_INVALID=0         # readable + non-empty + not an HTTP access log (SOURCE_INVALID)

# --- panel / stack detection -------------------------------------------------
nftban_http_detect_panel() {
    if [[ -x /usr/local/directadmin/directadmin || -d /usr/local/directadmin ]]; then echo "directadmin"; return 0; fi
    if command -v whmapi1 >/dev/null 2>&1 || [[ -d /usr/local/cpanel ]]; then echo "cpanel"; return 0; fi
    if command -v plesk >/dev/null 2>&1 || [[ -d /usr/local/psa || -d /var/www/vhosts/system ]]; then echo "plesk"; return 0; fi
    echo ""
}

nftban_http_detect_stack() {
    local s=""
    [[ -x /usr/sbin/httpd || -x /usr/sbin/apache2 || -d /etc/httpd || -d /etc/apache2 ]] && s+="apache "
    [[ -x /usr/sbin/nginx || -d /etc/nginx ]] && s+="nginx "
    [[ -x /usr/local/lsws/bin/lshttpd || -d /usr/local/lsws ]] && s+="litespeed "
    echo "${s% }"
}

# v1.234.0 — DirectAdmin reverse-proxy mode (nginx in front of Apache). Reads
# `nginx_proxy=1` from directadmin.conf (path overridable for tests). Absent or
# unreadable file, or any other value => not proxy mode (both families, as before).
nftban_http_da_nginx_proxy() {
    local conf="${NFTBAN_DA_CONF:-/usr/local/directadmin/conf/directadmin.conf}" l
    [[ -r "$conf" ]] || return 1
    while IFS= read -r l || [[ -n "$l" ]]; do
        l="${l%$'\r'}"
        [[ "$l" == "nginx_proxy=1" ]] && return 0
    done < "$conf"
    return 1
}

# Panel-appropriate + generic candidate globs (one per line). NOT yet existence-checked.
nftban_http_candidate_globs() {
    local panel="${1:-}"
    case "$panel" in
        directadmin)
            # v1.234.0 (BUG-BOTSCAN-NGINX-PROXY-DUAL-LOG-FAMILY-DOUBLE-COUNT): with
            # DirectAdmin nginx_proxy=1, nginx is the front end and logs EVERY request
            # (static files and requests it blocks included); Apache behind it logs the
            # proxied subset AGAIN. Reading both families counted each proxied request
            # twice, which halved every hit threshold. Read the front-end family only.
            if nftban_http_da_nginx_proxy; then
                printf '%s\n' '/var/log/nginx/domains/*.log'
            else
                printf '%s\n' '/var/log/httpd/domains/*.log' '/var/log/nginx/domains/*.log'
            fi ;;
        cpanel)
            printf '%s\n' '/usr/local/apache/domlogs/*' '/usr/local/apache/domlogs/*/*' '/var/log/apache2/domlogs/*' ;;
        plesk)
            printf '%s\n' '/var/www/vhosts/system/*/logs/access_log' '/var/www/vhosts/system/*/logs/access_ssl_log' ;;
    esac
    # Generic stacks — always candidates (harmless if absent).
    printf '%s\n' \
        '/var/log/httpd/access_log' \
        '/var/log/apache2/access.log' \
        '/var/log/nginx/access.log' \
        '/var/log/nginx/*access*' \
        '/usr/local/lsws/logs/*access*'
}

# --- source-validity contract (R22A) ----------------------------------------
# CLASS: reject non-HTTP-access filenames (panel-independent, name-based) so a
# bare panel glob (e.g. cPanel /usr/local/apache/domlogs/*) cannot select FTP
# transfer logs, bandwidth offset/byte-count state files, mail logs, or
# error/rotated/compressed logs. Returns 0 if the name MUST be excluded.
_nftban_http_is_nonaccess_name() {
    # v1.242: rotated with a date (access.log-20261224, the logrotate default of Enterprise Linux),
    # same grammar as nftban_banlog_rotated_files. It was read again as a log of its own.
    [[ "$1" =~ -[0-9][0-9-]{7,}$ ]] && return 0
    case "$1" in
        *error_log|*error.log|*-error*|*_error*)                       return 0 ;;  # error logs
        *.gz|*.bz2|*.xz|*.zip|*.[0-9]|*.[0-9][0-9]|*.rotated|*.processed) return 0 ;;  # compressed/rotated
        *ftpxferlog*|*-ftp_log|*_ftp_log|*-ftpxfer*|*ftp.log)          return 0 ;;  # cPanel/panel FTP logs
        *-imap_log|*_imap_log|*-pop3_log|*_pop3_log|*-smtp_log|*_smtp_log) return 0 ;;  # mail logs
        *.offset|*.bytes|*.stats|*.db|*.lock|*.pid|*.tmp|*.bak|*.bkup) return 0 ;;  # state/byte-count/aux (NOT .json — an access log may be JSON-formatted)
    esac
    return 1
}

# CONTENT: a non-empty file is a valid HTTP access log only if a sampled line
# carries an HTTP request signature. Prevents a non-empty non-HTTP file (e.g. a
# binary state file that slipped the name filter) from being accepted/scanned.
# Tolerant of the escaped-slash form (nginx JSON access logs: "GET \/ HTTP\/1.1").
_nftban_http_looks_like_access_log() {
    tail -n 50 "$1" 2>/dev/null | grep -Eq '"(GET|POST|HEAD|PUT|DELETE|OPTIONS|PATCH|PROPFIND|CONNECT|TRACE|BREW|LINK|UNLINK|MKCOL|COPY|MOVE|LOCK|PROPPATCH|REPORT|SEARCH) [^"]* HTTP\\?/[0-9]'
}

# STATE: classify one existing, CLASS-valid file by content + activity.
# Echoes: SOURCE_ACTIVE | SOURCE_VALID_QUIET | NEVER_OBSERVED | SOURCE_INVALID
#   empty (0 bytes)        -> NEVER_OBSERVED  (valid path/class, no data yet)
#   non-empty, HTTP lines  -> SOURCE_ACTIVE (recent mtime) | SOURCE_VALID_QUIET
#   non-empty, no HTTP     -> SOURCE_INVALID (never healthy, never scanned)
_nftban_http_source_content_state() {
    local f="$1"
    [[ -s "$f" ]] || { echo "NEVER_OBSERVED"; return 0; }
    _nftban_http_looks_like_access_log "$f" || { echo "SOURCE_INVALID"; return 0; }
    local now mt win
    now="$(date +%s 2>/dev/null || echo 0)"; mt="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
    win="${NFTBAN_HTTP_ACTIVITY_WINDOW_SEC:-86400}"
    if [[ "$now" -gt 0 && $((now - mt)) -le "$win" ]]; then echo "SOURCE_ACTIVE"; else echo "SOURCE_VALID_QUIET"; fi
}

# Internal: expand a single glob and append existing readable non-error access
# files to the global _NFTBAN_HTTP_FOUND; unreadable matches go to
# _NFTBAN_HTTP_LAST_SKIPPED. Runs in the CURRENT shell (no subshell) so the
# global mutations persist. compgen -G yields one match per line (no nullglob /
# word-split pitfalls; empty on no match).
_nftban_http_collect_glob() {
    local g="$1" f
    local -a matches=()
    mapfile -t matches < <(compgen -G "$g" 2>/dev/null || true)
    for f in "${matches[@]}"; do
        [[ -f "$f" ]] || continue
        if _nftban_http_is_nonaccess_name "$f"; then
            _NFTBAN_HTTP_LAST_SKIPPED+=("$f: non-access file (excluded)"); continue
        fi
        if [[ -r "$f" ]]; then
            _NFTBAN_HTTP_FOUND+=("$f")   # CONTENT validity deferred to post-cap (see discover) — keep the hot glob cheap
        else
            _NFTBAN_HTTP_LAST_SKIPPED+=("$f: unreadable")
        fi
    done
}

# Discover access logs. Args: $1 = optional override glob list (space/newline).
# Order: explicit override (if it resolves to >=1 readable file) → else auto
# (panel-aware + generic). Bounded to MAX_FILES by most-recent mtime. Dedup'd.
# Populates _NFTBAN_HTTP_LAST_{PANEL,SELECTED,SKIPPED}. Echoes selected paths.
nftban_http_discover_access_logs() {
    local override="${1:-}"
    local panel; panel="$(nftban_http_detect_panel)"
    _NFTBAN_HTTP_LAST_PANEL="$panel"
    _NFTBAN_HTTP_LAST_SELECTED=()
    _NFTBAN_HTTP_LAST_SKIPPED=()

    _NFTBAN_HTTP_FOUND=()
    local g
    if [[ -n "$override" ]]; then
        # Override may be space-, tab-, or newline-separated globs. Split it
        # IFS-INDEPENDENTLY (callers like login_classic set IFS=$'\n\t' with no
        # space, which would otherwise merge a space-separated list into one token).
        local og; local -a _ovr=()
        IFS=$' \t\n' read -ra _ovr <<< "$override"   # IFS scoped to this read only (no global tamper)
        for og in "${_ovr[@]}"; do
            [[ -n "$og" ]] && _nftban_http_collect_glob "$og"
        done
        if [[ ${#_NFTBAN_HTTP_FOUND[@]} -eq 0 ]]; then
            # Bad/empty override must NOT silently disable detection: fall through to auto.
            _NFTBAN_HTTP_LAST_SKIPPED+=("override '$override': no readable files — falling back to auto-detect")
        fi
    fi
    if [[ ${#_NFTBAN_HTTP_FOUND[@]} -eq 0 ]]; then
        while IFS= read -r g; do
            [[ -n "$g" ]] && _nftban_http_collect_glob "$g"
        done < <(nftban_http_candidate_globs "$panel")
    fi

    local -a found=("${_NFTBAN_HTTP_FOUND[@]}")
    [[ ${#found[@]} -eq 0 ]] && return 1

    # Dedup (preserve), then sort by mtime desc and cap at MAX_FILES.
    local -A seen=()
    local -a uniq=()
    local f
    for f in "${found[@]}"; do
        [[ -n "${seen[$f]:-}" ]] && continue
        seen[$f]=1; uniq+=("$f")
    done
    if [[ ${#uniq[@]} -gt ${NFTBAN_HTTP_LOG_MAX_FILES} ]]; then
        # Keep the MAX_FILES most-recently-modified; record the rest as skipped.
        local kept; kept="$(printf '%s\n' "${uniq[@]}" | while IFS= read -r f; do printf '%s\t%s\n' "$(stat -c %Y "$f" 2>/dev/null || echo 0)" "$f"; done | sort -rn | cut -f2-)"
        local -a ordered=(); while IFS= read -r f; do [[ -n "$f" ]] && ordered+=("$f"); done <<< "$kept"
        local i=0
        for f in "${ordered[@]}"; do
            if [[ $i -lt ${NFTBAN_HTTP_LOG_MAX_FILES} ]]; then _NFTBAN_HTTP_LAST_SELECTED+=("$f"); else _NFTBAN_HTTP_LAST_SKIPPED+=("$f: over MAX_FILES=${NFTBAN_HTTP_LOG_MAX_FILES}"); fi
            i=$((i+1))
        done
    else
        _NFTBAN_HTTP_LAST_SELECTED=("${uniq[@]}")
    fi

    # CONTENT validity — bounded to the capped SELECTED set (≤MAX_FILES), NOT the
    # full pre-cap glob, so discovery stays cheap on multi-vhost hosts. Drop a
    # non-empty file that is not an HTTP access log (state/foreign file that slipped
    # the name filter); KEEP an empty valid access log (NEVER_OBSERVED — no data yet).
    if [[ ${#_NFTBAN_HTTP_LAST_SELECTED[@]} -gt 0 ]]; then
        local -a _valid=(); local s
        for s in "${_NFTBAN_HTTP_LAST_SELECTED[@]}"; do
            if [[ -s "$s" ]] && ! _nftban_http_looks_like_access_log "$s"; then
                _NFTBAN_HTTP_LAST_SKIPPED+=("$s: not an HTTP access log (invalid content)")
            else
                _valid+=("$s")
            fi
        done
        _NFTBAN_HTTP_LAST_SELECTED=("${_valid[@]}")
    fi
    [[ ${#_NFTBAN_HTTP_LAST_SELECTED[@]} -eq 0 ]] && return 1

    printf '%s\n' "${_NFTBAN_HTTP_LAST_SELECTED[@]}"
    return 0
}

# --- service-account readability + health classification (DIAGNOSTIC ONLY) ----
# These run on the status/health/--detect path, which is typically invoked by an
# admin as root. They MUST evaluate readability AS THE SERVICE ACCOUNT (default
# nftban) — NOT the invoking user — or root produces a false OK on panels whose
# log dirs (e.g. DirectAdmin /var/log/httpd/domains drwx--x--- apache:root) the
# unprivileged timer cannot traverse. The hot scan path is untouched: at timer
# time the process already runs as nftban, so its own [[ -r ]] filter is truthful.

# Readability of one path AS THE SERVICE ACCOUNT.
# Returns: 0 readable, 1 unreadable, 2 indeterminate (cannot assume service identity).
nftban_http_service_can_read() {
    local path="$1"
    local service_user="${NFTBAN_BOTSCAN_SERVICE_USER:-nftban}"

    # CI/hermetic hook: lets tests simulate readable/unreadable/indeterminate
    # without a real user or root. Invoked as: HOOK <service_user> <path>.
    if [[ -n "${NFTBAN_BOTSCAN_READ_TEST_HOOK:-}" ]]; then
        local rc=0; "${NFTBAN_BOTSCAN_READ_TEST_HOOK}" "$service_user" "$path" || rc=$?
        return "$rc"
    fi

    # Already the service account → a direct check is truthful.
    if [[ "$(id -un 2>/dev/null || true)" == "$service_user" ]]; then
        if [[ -r "$path" ]]; then return 0; else return 1; fi
    fi

    # Root → drop to the service account to test REAL traversal+read in the sandbox.
    if [[ "$(id -u 2>/dev/null || echo -1)" -eq 0 ]]; then
        if command -v runuser >/dev/null 2>&1 && id "$service_user" >/dev/null 2>&1; then
            local rc=0; runuser -u "$service_user" -- test -r "$path" 2>/dev/null || rc=$?
            return "$rc"
        fi
        return 2   # root but cannot drop (no runuser / no such user) → never false OK
    fi

    # Non-root, non-service caller cannot authoritatively test the service account.
    return 2
}

# Internal: collect candidate access logs for one glob (existing + non-excluded),
# WITHOUT a readability filter. Mutates global _NFTBAN_HTTP_CAND in the current shell.
_nftban_http_collect_candidate_glob() {
    local g="$1" f
    local -a matches=()
    mapfile -t matches < <(compgen -G "$g" 2>/dev/null || true)
    for f in "${matches[@]}"; do
        [[ -f "$f" ]] || continue
        _nftban_http_is_nonaccess_name "$f" && continue   # access-log names only (content judged at classify)
        _NFTBAN_HTTP_CAND+=("$f")
    done
}

# Classify discovered access-log CANDIDATES by service-account readability and set
# a five-state health verdict. Arg $1 = optional override glob list. Populates
# _NFTBAN_HTTP_LAST_{CANDIDATES,UNREADABLE}, the counts, _NFTBAN_HTTP_READ_{VERDICT,
# PERSPECTIVE,STACK}. Echoes the verdict. Decides by access-log presence +
# readability — NEVER by panel name, NEVER by caller/root readability.
#   OK           candidates>=1 AND readable_as_service>=1
#   DEGRADED     candidates>=1 AND readable_as_service==0 (all definitively unreadable)
#   UNKNOWN      candidates>=1 AND readable==0 AND indeterminate>=1 (cannot test as service)
#   WARN_NO_LOGS candidates==0 AND a web stack is present (logs expected but missing)
#   NO_LOGS      candidates==0 AND no web stack detected (inactive — neutral)
nftban_http_classify_candidates() {
    local override="${1:-}"
    local panel stack
    panel="$(nftban_http_detect_panel)"; stack="$(nftban_http_detect_stack)"
    _NFTBAN_HTTP_READ_STACK="$stack"
    _NFTBAN_HTTP_LAST_CANDIDATES=(); _NFTBAN_HTTP_LAST_UNREADABLE=(); _NFTBAN_HTTP_LAST_INVALID=()
    _NFTBAN_HTTP_READ_COUNT_TOTAL=0; _NFTBAN_HTTP_READ_COUNT_READABLE=0
    _NFTBAN_HTTP_READ_COUNT_UNREADABLE=0; _NFTBAN_HTTP_READ_COUNT_UNKNOWN=0
    _NFTBAN_HTTP_COUNT_VALID=0; _NFTBAN_HTTP_COUNT_NEVER=0; _NFTBAN_HTTP_COUNT_INVALID=0

    _NFTBAN_HTTP_CAND=()
    local g
    if [[ -n "$override" ]]; then
        local og; local -a _ovr=()
        IFS=$' \t\n' read -ra _ovr <<< "$override"   # IFS scoped to this read only (no global tamper)
        for og in "${_ovr[@]}"; do [[ -n "$og" ]] && _nftban_http_collect_candidate_glob "$og"; done
    fi
    if [[ ${#_NFTBAN_HTTP_CAND[@]} -eq 0 ]]; then
        while IFS= read -r g; do [[ -n "$g" ]] && _nftban_http_collect_candidate_glob "$g"; done \
            < <(nftban_http_candidate_globs "$panel")
    fi

    # Dedup candidates (preserve order).
    local -A seen=(); local -a uniq=(); local f
    for f in "${_NFTBAN_HTTP_CAND[@]}"; do [[ -n "${seen[$f]:-}" ]] && continue; seen[$f]=1; uniq+=("$f"); done
    _NFTBAN_HTTP_LAST_CANDIDATES=("${uniq[@]}")
    _NFTBAN_HTTP_READ_COUNT_TOTAL=${#uniq[@]}

    # Readability perspective (for honest reporting).
    local me svc; me="$(id -un 2>/dev/null || echo '?')"; svc="${NFTBAN_BOTSCAN_SERVICE_USER:-nftban}"
    if [[ -n "${NFTBAN_BOTSCAN_READ_TEST_HOOK:-}" ]]; then
        _NFTBAN_HTTP_READ_PERSPECTIVE="test-hook"
    elif [[ "$me" == "$svc" ]]; then
        _NFTBAN_HTTP_READ_PERSPECTIVE="direct (running as $svc)"
    elif [[ "$(id -u 2>/dev/null || echo -1)" -eq 0 ]]; then
        _NFTBAN_HTTP_READ_PERSPECTIVE="dropped to $svc via runuser"
    else
        _NFTBAN_HTTP_READ_PERSPECTIVE="indeterminate (caller=$me, not root/$svc)"
    fi

    local rc state
    for f in "${uniq[@]}"; do
        rc=0; nftban_http_service_can_read "$f" || rc=$?
        case "$rc" in
            0)
                _NFTBAN_HTTP_READ_COUNT_READABLE=$((_NFTBAN_HTTP_READ_COUNT_READABLE+1))
                # Readable → judge CONTENT as the service account can (we already
                # confirmed it is readable-as-service). Validity, not mere readability.
                state="$(_nftban_http_source_content_state "$f")"
                case "$state" in
                    SOURCE_ACTIVE|SOURCE_VALID_QUIET) _NFTBAN_HTTP_COUNT_VALID=$((_NFTBAN_HTTP_COUNT_VALID+1)) ;;
                    NEVER_OBSERVED)                   _NFTBAN_HTTP_COUNT_NEVER=$((_NFTBAN_HTTP_COUNT_NEVER+1)) ;;
                    SOURCE_INVALID)                   _NFTBAN_HTTP_COUNT_INVALID=$((_NFTBAN_HTTP_COUNT_INVALID+1)); _NFTBAN_HTTP_LAST_INVALID+=("$f") ;;
                esac
                ;;
            1) _NFTBAN_HTTP_READ_COUNT_UNREADABLE=$((_NFTBAN_HTTP_READ_COUNT_UNREADABLE+1)); _NFTBAN_HTTP_LAST_UNREADABLE+=("$f") ;;
            *) _NFTBAN_HTTP_READ_COUNT_UNKNOWN=$((_NFTBAN_HTTP_READ_COUNT_UNKNOWN+1)) ;;
        esac
    done

    # Validity-aware verdict (R22A). A readable source is "healthy" (OK) ONLY when
    # its content is a valid HTTP access log (SOURCE_ACTIVE or SOURCE_VALID_QUIET —
    # a temporarily quiet valid log is NOT DEGRADED). A valid-but-empty source is
    # NEVER_OBSERVED (bound, no data yet — not a false OK, not DEGRADED). Readable
    # candidates that are ALL invalid content (state files / non-HTTP) →
    # INVALID_SOURCE (never healthy — this is the false-healthy fix). Class-valid
    # names that are all unreadable-as-service → DEGRADED (real permission failure).
    if [[ ${_NFTBAN_HTTP_READ_COUNT_TOTAL} -eq 0 ]]; then
        if [[ -n "$stack" ]]; then _NFTBAN_HTTP_READ_VERDICT="WARN_NO_LOGS"; else _NFTBAN_HTTP_READ_VERDICT="NO_LOGS"; fi
    elif [[ ${_NFTBAN_HTTP_COUNT_VALID} -ge 1 ]]; then
        _NFTBAN_HTTP_READ_VERDICT="OK"
    elif [[ ${_NFTBAN_HTTP_COUNT_NEVER} -ge 1 ]]; then
        _NFTBAN_HTTP_READ_VERDICT="NEVER_OBSERVED"
    elif [[ ${_NFTBAN_HTTP_COUNT_INVALID} -ge 1 ]]; then
        _NFTBAN_HTTP_READ_VERDICT="INVALID_SOURCE"
    elif [[ ${_NFTBAN_HTTP_READ_COUNT_UNKNOWN} -ge 1 ]]; then
        _NFTBAN_HTTP_READ_VERDICT="UNKNOWN"
    else
        _NFTBAN_HTTP_READ_VERDICT="DEGRADED"
    fi
    printf '%s\n' "$_NFTBAN_HTTP_READ_VERDICT"
    return 0
}

# Bounded incremental reader for ONE file. Emits only NEW bytes since the last
# call (per-file offset keyed by path), capped at MAX_BYTES. Handles rotation
# (inode change) and truncation (size < stored offset) by reading from BOF.
# Falls back to a bounded tail if the offset dir is not writable (never blind).
# =============================================================================
# Cursor identity — ONE logical subject, ONE canonical cursor (v1.229.10)
# =============================================================================
# The cursor state file used to be named from the ABSOLUTE FILE PATH:
#     key="$(printf '%s' "$file" | tr '/' '_')"
# Both the reader here and the BotScan reaper derived it independently that way.
#
# v1.209.3 relocated the BotScan spool /run/nftban/botscan/ ->
# /var/lib/nftban/botscan/spool/. Because identity was the path, EVERY cursor key
# changed at once. The old state stayed under the old key, the new lookup found
# nothing, a missing cursor was read as offset 0, and the reaper's completion
# predicate (off >= size) could then never become true — so completed spool
# objects were never reclaimed and the spool grew monotonically to its cap.
# Measured fleet-wide 2026-08-25: 8/8 hosts carry old-key cursors, 6/8 carry
# ZERO current-key cursors; srv3 and srv4 are latched at cap with backpressure.
#
#   CURSOR IDENTITY MUST FOLLOW THE LOGICAL SPOOL SUBJECT,
#   NOT THE ABSOLUTE DIRECTORY THAT CURRENTLY STORES IT.
#
#   A MISSING CURSOR IS NOT OFFSET ZERO.
#   0 IS A VALID CURSOR VALUE; ABSENT AUTHORITY IS A DIFFERENT STATE.
#
# Callers that own a relocatable subject set NFTBAN_HTTP_CURSOR_NS to a stable
# logical namespace; identity then becomes NS + basename and survives relocation.
# Callers that do not set it keep the historical path-derived identity exactly,
# so nothing else on this shared reader changes behaviour.

# Canonical cursor key for a subject. Path-independent when a namespace is set.
nftban_http_cursor_key() {
    local file="$1" key
    if [[ -n "${NFTBAN_HTTP_CURSOR_NS:-}" ]]; then
        key="${NFTBAN_HTTP_CURSOR_NS}$(basename -- "$file")"
    else
        key="$(printf '%s' "$file" | tr '/' '_')"
    fi
    # v1.235 (BUG-HTTP-READ-INCREMENTAL-…-KEY-COLLISION, part c1): the key is a FILE NAME
    # (plus .tmp/.rd/.skip suffixes). A key longer than NAME_MAX (255) can never be written,
    # so its cursor never persisted and the object was re-read every cycle. Keys over 200
    # bytes become a deterministic truncated prefix + a hash of the full path. Only keys that
    # could never persist change: no existing cursor is orphaned, no migration.
    if (( ${#key} > 200 )); then
        key="${key:0:150}~$(printf '%s' "$file" | sha256sum | cut -c1-40)"
    fi
    printf '%s' "$key"
}

# Legacy cursor keys that may hold this subject's pre-migration state.
# Each historical directory that once stored the subject yields exactly one
# candidate: <that dir path with / -> _> + <basename>. The mapping is exact and
# unambiguous — we never pattern-match or guess a neighbour.
nftban_http_cursor_legacy_keys() {
    local file="$1" base d
    base="$(basename -- "$file")"
    [[ -n "${NFTBAN_HTTP_CURSOR_LEGACY_DIRS:-}" ]] || return 0
    # This module runs under a pinned IFS that does NOT include a space, so a
    # space-separated list would arrive as ONE word and every legacy candidate
    # would be silently wrong.
    #   INHERITED IFS SILENTLY CHANGES WHAT "A LIST" MEANS.
    # The first fix assigned IFS locally. Semgrep flags that
    # (bash.lang.security.ifs-tampering) and the rule is reasonable — IFS
    # assignment is a real footgun class even when function-scoped. So NORMALISE
    # THE DATA INSTEAD OF THE PARSER: translate the separator to newline, which
    # the module's own pinned IFS already splits on. No IFS is touched.
    #   PREFER CHANGING THE INPUT OVER CHANGING THE SPLITTER.
    for d in $(printf '%s' "${NFTBAN_HTTP_CURSOR_LEGACY_DIRS}" | tr ' ' '\n'); do
        [[ -n "$d" ]] || continue
        printf '%s%s\n' "$(printf '%s' "${d%/}/" | tr '/' '_')" "$base"
    done
}

# Resolve the cursor for a subject, migrating legacy state ONCE when the mapping
# is exact and unambiguous. Prints "<statefile>|<verdict>" where verdict is:
#   CURRENT   canonical state exists and is authoritative
#   MIGRATED  canonical absent, exactly one legacy state found and promoted
#   ABSENT    no authority anywhere -> caller MUST treat completion as UNKNOWN
#   CONFLICT  canonical and legacy disagree -> UNKNOWN, keep, never pick a value
nftban_http_cursor_resolve() {
    local file="$1" dir="${NFTBAN_HTTP_LOG_OFFSET_DIR}"
    local key cur lk lf _nleg=0 legacy_file="" cur_val="" leg_val=""

    key="$(nftban_http_cursor_key "$file")"
    cur="${dir}/${key}"

    # `set -e` safety: a missing canonical cursor is a NORMAL outcome, not an
    # error. A bare guard returning 1 here would abort the resolver and the caller
    # would read an empty verdict as "no authority" forever.
    [[ -r "$cur" ]] && cur_val="$(cat -- "$cur" 2>/dev/null)" || true

    while IFS= read -r lk; do
        [[ -n "$lk" ]] || continue
        lf="${dir}/${lk}"
        # A legacy key that resolves to the canonical file is not a legacy source.
        [[ "$lf" == "$cur" ]] && { continue; } || true
        if [[ -r "$lf" ]]; then
            _nleg=$((_nleg+1)); legacy_file="$lf"; leg_val="$(cat -- "$lf" 2>/dev/null)"
        fi
    done < <(nftban_http_cursor_legacy_keys "$file")

    # Canonical present: it wins, but a DISAGREEING legacy is a conflict we report
    # rather than silently resolve. Never choose the more convenient value.
    if [[ -n "$cur_val" ]]; then
        if [[ "$_nleg" -gt 0 && -n "$leg_val" && "$leg_val" != "$cur_val" ]]; then
            printf '%s|CONFLICT\n' "$cur"; return 0
        fi
        printf '%s|CURRENT\n' "$cur"; return 0
    fi

    # Canonical absent. Promote only from EXACTLY ONE legacy source: two candidates
    # cannot be disambiguated, so that is a conflict, not a coin toss.
    if [[ "$_nleg" -eq 1 && -n "$leg_val" ]]; then
        if nftban_make_dir "$dir" 2>/dev/null && nftban_put_line "$cur" "$leg_val"; then
            rm -f -- "$legacy_file" 2>/dev/null || true
            printf '%s|MIGRATED\n' "$cur"; return 0
        fi
        printf '%s|ABSENT\n' "$cur"; return 0
    fi
    if [[ "$_nleg" -gt 1 ]]; then printf '%s|CONFLICT\n' "$cur"; return 0; fi

    printf '%s|ABSENT\n' "$cur"
}

# =============================================================================
# Bounded read with EXPECTED-SIGPIPE normalization (v1.231.0 P0-A)
# =============================================================================
# ⛔ `producer | head -c N` is a BOUNDED read. When the producer still holds data,
#    `head` exits DELIBERATELY once satisfied and the producer receives SIGPIPE
#    (141). Under `pipefail` the pipeline then reports FAILURE for a read that
#    SUCCEEDED, and under `errexit` the caller aborts before its next statement.
#
#    MEASURED (lab2, window 16 KiB): sizes 131 KB .. 20 MB all yield
#        tail_rc=141  head_rc=0  actual_bytes == requested_bytes
#    and the statement after the pipeline DOES NOT EXECUTE. In this reader that
#    statement is the cursor checkpoint, so already-delivered bytes were replayed
#    every cycle: offsets never reached EOF, completion authority never existed,
#    the (correct, conservative) BotScan reaper never retired anything, and the
#    spool stayed latched at its cap with backpressure asserted. Two production
#    hosts sat in that state for 22 and 75 days.
#
#    SUCCESS BELONGS TO THE BOUNDED CONSUMER, NOT TO THE PRODUCER WE DELIBERATELY
#    CUT OFF. The acceptance predicate is the data contract and nothing else:
#        head_rc == 0  AND  actual_bytes == requested_bytes
#
#    ⛔ PRODUCER EXIT STATUS IS DIAGNOSTIC ONLY — IT MUST NOT GATE ACCEPTANCE.
#    The SAME logical read reports a DIFFERENT producer status depending purely on
#    the SIGPIPE disposition it inherits, which is a property of who launched the
#    process, not of the data:
#        SSH / interactive   SIGPIPE default   tail dies on signal   -> 141
#        systemd service     SIGPIPE IGNORED   tail gets EPIPE       ->   1
#    `IgnoreSIGPIPE=` defaults to YES in systemd and an ignored signal is inherited
#    across exec, so nftban-botscan.service (Type=oneshot, shell ExecStart) runs in
#    the SECOND shape. MEASURED 2026-09-16: a systemd-launched bash has
#    SigIgn=0000000000001000 (bit 12 = SIGPIPE). An earlier revision of this helper
#    accepted only {141,0} and was therefore INERT on exactly the hosts it was
#    written for — the defect survived under a different disposition. Requiring a
#    particular producer status ties correctness to signal disposition instead of
#    to the bytes actually obtained.
#
#    THIS IS NOT `|| true`. Every one of these REMAINS A FAILURE:
#        head_rc != 0                      the consumer itself failed
#        actual_bytes <  requested         short read — the window was NOT obtained
#        actual_bytes >  requested         invariant violation
#        scratch unusable / setup failure  no validated buffer to emit from
#    A rejected read emits NOTHING, so replay (safe, visible) is never silently
#    converted into SKIPPED INPUT (blindness) — the strictly worse trade.
#
#    Bytes are spilled to a bounded scratch file (<= NFTBAN_HTTP_LOG_MAX_BYTES) and
#    emitted ONLY after the read is validated, so a rejected read emits nothing.
#
# ⛔ NO COUNTERS HERE — P0-A4 IS DELIBERATELY LEFT OPEN.
#    This reader is routinely invoked inside a process substitution. A shell
#    variable incremented here dies with that subshell — the EXACT defect that
#    made signals_emitted_total structurally 0 since v1.219.0 (P0-B). Shipping
#    `bounded_read_expected_sigpipe_total` as a shell variable would recreate
#    that operator-truth defect inside the change that fixes it. Accounting needs
#    a DURABLE SINK that survives the execution boundary; until it exists, this
#    function reports nothing rather than reporting zero.
#
# The scratch path is derived from the caller's statefile, so there is at most ONE
# per cursor subject and it is overwritten in place — bounded by construction, no
# accumulation even if a process is killed between read and cleanup.
# Args: file start want scratch  ->  stdout = bytes; rc 0 = window obtained, 1 = failure
# =============================================================================
# v1.232 RECORD-BOUNDARY-SAFE BOUNDED READ (forward cursor only)
# =============================================================================
# ⛔ THE DEFECT THIS CLOSES, characterised on lab2 2026-09-19. The forward branch
# emitted a RAW BYTE WINDOW [start, start+MAX_BYTES), which CUTS A LOG LINE IN
# HALF at every chunk boundary. Measured over 62 boundaries on 600 fixed-length
# lines: 37 boundaries LOST the line entirely, 15 produced a FALSE ENTRY, ~10 lost
# nothing — which outcome occurs depends purely on WHERE in the line the cut lands.
#
# ⛔ THE FALSE ENTRIES ARE THE SERIOUS HALF, AND THEY ARE NOT A COVERAGE GAP.
# The parser splits on whitespace, so after a mid-line cut the FIELDS SHIFT and
# whatever token lands first becomes the "IP". Measured false source identities:
# 00, 0:00, :00:00, 10:00:00, 6:10:00:00, 026:10:00:00, .0.0.1, .1, 18, e — all
# TIMESTAMP FRAGMENTS — carrying a WELL-FORMED URL and a correct 404 status. Those
# entries feed pattern matching and 404-flood counting UNDER THE WRONG IDENTITY,
# so the module does not merely miss data, it MANUFACTURES ATTRIBUTION.
# None of the observed fragments was a valid dotted quad, so none was bannable in
# that fixture — but a real log can carry an IP LATER in the line (X-Forwarded-For,
# referrer, user-agent) and a cut before it would leave a VALID, BANNABLE address
# in field 1. Not observed; NOT EXCLUDED.
#
# THE CONTRACT: read from the durable offset, take the bounded window, locate the
# LAST COMPLETE NEWLINE, emit ONLY complete records, and report exactly how many
# bytes were emitted so the caller advances the cursor to a RECORD-SAFE offset.
# The trailing fragment is DEFERRED to the next read, never discarded.
#
# ⛔ DELIBERATELY A SEPARATE FUNCTION. nftban_http_bounded_read is left byte-for-byte
# unchanged because the tail-biased branch and the PRIVILEGED COLLECTOR use it; this
# change is scoped to the forward cursor that BotScan's scanner owns.
#
# Publishes NFTBAN_HTTP_LAST_EMITTED_BYTES (bytes actually emitted, always a record
# boundary) and NFTBAN_HTTP_LAST_DEFERRED_BYTES (the trailing fragment held back).
# ⛔ OVERSIZED-RECORD SKIP — must land AFTER the whole logical record.
# A record longer than MAX_BYTES cannot be emitted, but "skip one window and
# resume" is WRONG and re-opens the very corruption this lane closes: for a record
# of 3x the cap, window 1 skips mid-record, window 2 skips still mid-record, and
# window 3 finds the terminating newline and EMITS FROM MID-RECORD — a fragment
# parsed as a record, with the field-shift that manufactures a false source IP.
# So the discard walks forward until the record's OWN terminating newline is found
# and the cursor lands immediately AFTER it. Bounded by file size; at EOF with no
# newline the whole tail is one oversized record and the cursor goes to EOF.
# Echoes the safe resume offset.
# _nftban_http_scratch: the scratch file for one read; works on _tmp and _sfd of the calling function. The
# service account uses the name in its own folder. Root never writes there by name: it gets a new file in the
# root-only scratch folder (nftban_mktemp), opened and at once without a name, so nothing is left when the
# pass is stopped. _nftban_http_scratch_done closes or removes it.
_nftban_http_is_root() { [[ $EUID -eq 0 ]]; }
_nftban_http_scratch() {
    local f
    _sfd=""
    _nftban_http_is_root || return 0
    f="$(nftban_mktemp http-read 2>/dev/null)" || return 1
    { exec {_sfd}<>"$f"; } 2>/dev/null || { rm -f -- "$f"; return 1; }
    rm -f -- "$f"; _tmp="/proc/self/fd/$_sfd"
}
_nftban_http_scratch_done() {
    if [[ -n "$_sfd" ]]; then exec {_sfd}>&-; else rm -f -- "$_tmp" 2>/dev/null; fi
    return 0
}

_nftban_http_skip_oversized() {
    local _f="$1" _from="$2" _size="$3" _cap="$4" _tmp="$5" _sfd
    local _pos="$_from" _w _act _first _lastc
    _nftban_http_scratch || { printf '%s' "$_size"; return 0; }
    while [[ "$_pos" -lt "$_size" ]]; do
        _w=$(( _size - _pos )); [[ "$_w" -gt "$_cap" ]] && _w="$_cap"
        : > "$_tmp" 2>/dev/null || { _nftban_http_scratch_done; printf '%s' "$_size"; return 0; }
        tail -c +$(( _pos + 1 )) "$_f" 2>/dev/null | head -c "$_w" > "$_tmp" 2>/dev/null
        _act="$(stat -L -c %s "$_tmp" 2>/dev/null || echo 0)"
        [[ "$_act" -gt 0 ]] || break
        # length of the first line INCLUDING its newline, when one is present
        _first="$(LC_ALL=C head -n 1 "$_tmp" 2>/dev/null | wc -c)"
        _lastc="$(LC_ALL=C tail -c 1 "$_tmp" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')"
        if [[ "$_first" -lt "$_act" ]] || [[ "$_lastc" == "0a" ]]; then
            _nftban_http_scratch_done
            printf '%s' "$(( _pos + _first ))"      # immediately AFTER that newline
            return 0
        fi
        _pos=$(( _pos + _act ))
    done
    _nftban_http_scratch_done
    printf '%s' "$_size"
}

nftban_http_bounded_read_records() {
    local _f="$1" _start="$2" _want="$3" _tmp="$4" _at_eof="${5:-0}" _sfd
    local _act _had_e=0 _emit=0 _frag=0 _lastc
    local -a _ps=()
    export NFTBAN_HTTP_LAST_EMITTED_BYTES=0 NFTBAN_HTTP_LAST_DEFERRED_BYTES=0
    [[ "$_want" -gt 0 ]] || return 0
    [[ -n "$_tmp" ]] || return 1
    _nftban_http_scratch || return 1
    : > "$_tmp" 2>/dev/null || { _nftban_http_scratch_done; return 1; }
    case $- in *e*) _had_e=1 ;; esac
    set +e
    tail -c +$(( _start + 1 )) "$_f" 2>/dev/null | head -c "$_want" > "$_tmp"
    _ps=("${PIPESTATUS[@]}")
    [[ "$_had_e" == "1" ]] && set -e
    _act="$(stat -L -c %s "$_tmp" 2>/dev/null || echo -1)"
    # P0-A: acceptance is the CONSUMER contract (bytes obtained), never the
    # producer's exit status — SIGPIPE disposition is execution-plane state.
    export NFTBAN_HTTP_LAST_PRODUCER_RC="${_ps[0]:-unknown}"
    export NFTBAN_HTTP_LAST_CONSUMER_RC="${_ps[1]:-unknown}"
    if [[ "${_ps[1]:-x}" != "0" ]] || [[ "$_act" != "$_want" ]]; then
        _nftban_http_scratch_done
        return 1
    fi

    if [[ "$_at_eof" == "1" ]]; then
        # The window reaches EOF, so the final bytes ARE a complete record even if
        # the file has no trailing newline. Emitting them here is what stops the
        # last line of every file being deferred forever.
        _emit="$_act"
    else
        _lastc="$(LC_ALL=C tail -c 1 "$_tmp" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')"
        if [[ "$_lastc" == "0a" ]]; then
            _emit="$_act"                       # window ends exactly on a record boundary
        else
            _frag="$(LC_ALL=C tail -n 1 "$_tmp" 2>/dev/null | wc -c)"
            [[ "$_frag" =~ ^[0-9]+$ ]] || _frag=0
            _emit=$(( _act - _frag ))
            [[ "$_emit" -lt 0 ]] && _emit=0
        fi
    fi

    if [[ "$_emit" -gt 0 ]]; then
        head -c "$_emit" "$_tmp" 2>/dev/null
    fi
    export NFTBAN_HTTP_LAST_EMITTED_BYTES="$_emit"
    export NFTBAN_HTTP_LAST_DEFERRED_BYTES=$(( _act - _emit ))
    _nftban_http_scratch_done
    return 0
}

nftban_http_bounded_read() {
    local _f="$1" _start="$2" _want="$3" _tmp="$4" _sfd
    local _act _had_e=0
    local -a _ps=()
    [[ "$_want" -gt 0 ]] || return 0
    [[ -n "$_tmp" ]] || return 1
    _nftban_http_scratch || return 1
    : > "$_tmp" 2>/dev/null || { _nftban_http_scratch_done; return 1; }
    case $- in *e*) _had_e=1 ;; esac
    set +e
    tail -c +$(( _start + 1 )) "$_f" 2>/dev/null | head -c "$_want" > "$_tmp"
    # ⛔ CAPTURE THE WHOLE ARRAY IN ONE COMMAND. Any other command in between —
    #    including `x="${PIPESTATUS[0]}"` — RESETS PIPESTATUS to its own status,
    #    after which [1] is unbound and `set -u` aborts the caller.
    _ps=("${PIPESTATUS[@]}")
    [[ "$_had_e" == "1" ]] && set -e
    _act="$(stat -L -c %s "$_tmp" 2>/dev/null || echo -1)"
    # DIAGNOSTIC ONLY — never consulted below. Readable by the caller in this same
    # shell; it is NOT telemetry and does not survive a process boundary (see the
    # P0-A4 note above), so nothing may treat its absence as a measurement.
    # `export`: shellcheck's own prescribed remedy for SC2034 and the accurate one —
    # these are read EXTERNALLY (the regression test asserts on them), never by this
    # library. They are the module's diagnostic surface, not internal state.
    export NFTBAN_HTTP_LAST_PRODUCER_RC="${_ps[0]:-unknown}"
    export NFTBAN_HTTP_LAST_CONSUMER_RC="${_ps[1]:-unknown}"
    # ACCEPTANCE = THE CONSUMER CONTRACT. `head` exited cleanly AND delivered exactly
    # the requested window => those N bytes were obtained, whatever the producer did
    # after we deliberately stopped accepting more.
    if [[ "${_ps[1]:-x}" == "0" ]] && [[ "$_act" == "$_want" ]]; then
        cat "$_tmp" 2>/dev/null
        _nftban_http_scratch_done
        return 0
    fi
    _nftban_http_scratch_done
    return 1
}

nftban_http_read_incremental() {
    local file="$1"
    [[ -f "$file" && -r "$file" ]] || return 0
    local size inode key statefile prev_off prev_ino start
    # v1.235 (BUG-HTTP-READ-INCREMENTAL-STAT-FAILURE-PERSISTS-0-0…, part b): a stat failure
    # used to become size=0 inode=0, persisted as "0:0", so the next cycle saw an inode change
    # and re-read the object from the beginning (forward: replay) or jumped to its tail
    # (collector). Now nothing is read and the cursor is NOT touched; the return code stays 0
    # (the existing "unreadable -> success, zero output" contract every consumer relies on).
    if ! size="$(stat -c %s "$file" 2>/dev/null)" || ! inode="$(stat -c %i "$file" 2>/dev/null)" \
       || [[ ! "$size" =~ ^[0-9]+$ || ! "$inode" =~ ^[0-9]+$ ]]; then
        echo "[http-logs] stat failed for ${file}; cursor left unchanged, nothing read this cycle" >&2
        return 0
    fi
    # v1.229.10: identity comes from the SHARED resolver so the reader and the
    # BotScan reaper can never drift into two separate cursor authorities again.
    key="$(nftban_http_cursor_key "$file")"
    statefile="${NFTBAN_HTTP_LOG_OFFSET_DIR}/${key}"
    if [[ -n "${NFTBAN_HTTP_CURSOR_LEGACY_DIRS:-}" ]]; then
        local _res
        _res="$(nftban_http_cursor_resolve "$file" 2>/dev/null)"
        [[ -n "${_res%%|*}" ]] && statefile="${_res%%|*}"
    fi

    if ! nftban_make_dir "${NFTBAN_HTTP_LOG_OFFSET_DIR}" 2>/dev/null; then
        # No state dir → bounded tail (last MAX_BYTES) so we still detect, just not incrementally.
        tail -c "${NFTBAN_HTTP_LOG_MAX_BYTES}" "$file" 2>/dev/null
        return 0
    fi

    prev_off=0; prev_ino=0
    if [[ -r "$statefile" ]]; then
        IFS=':' read -r prev_ino prev_off < "$statefile" 2>/dev/null || { prev_ino=0; prev_off=0; }
    fi
    [[ "$prev_ino" =~ ^[0-9]+$ ]] || prev_ino=0
    [[ "$prev_off" =~ ^[0-9]+$ ]] || prev_off=0

    if [[ "$inode" != "$prev_ino" || "$prev_off" -gt "$size" ]]; then
        start=0   # rotated or truncated → read from BOF (bounded below)
    else
        start="$prev_off"
    fi

    local new_off="$size"
    if [[ "${NFTBAN_HTTP_LOG_READ_FORWARD:-false}" == "true" ]]; then
        # v1.187 Lane A — FORWARD cursor: emit the OLDEST unread window
        # [start, start+MAX_BYTES) and advance the offset by exactly what is emitted,
        # so the next cycle resumes where this one stopped and NO bytes are ever
        # permanently skipped (a backlog larger than MAX_BYTES is drained across
        # successive cycles instead of tail-biased). Used by the BotScan processor with
        # its OWN dedicated offset dir; the default tail-biased branch below is unchanged
        # so the privileged collector is byte-identical.
        local end="$size" _at_eof=0
        if [[ $((size - start)) -gt ${NFTBAN_HTTP_LOG_MAX_BYTES} ]]; then
            end=$((start + NFTBAN_HTTP_LOG_MAX_BYTES))
        else
            _at_eof=1
        fi
        if [[ "$end" -gt "$start" ]]; then
            # P0-A: an expected bounded-read SIGPIPE must not skip the checkpoint.
            nftban_http_bounded_read_records "$file" "$start" "$((end - start))" \
                "${statefile}.rd" "$_at_eof" || return 1
            # ⛔ THE CURSOR ADVANCES BY WHAT WAS EMITTED, NOT BY THE WINDOW. That is
            # the whole fix: the offset now lands on a RECORD boundary, so the
            # deferred trailing fragment is re-read WHOLE next time instead of being
            # split into a lost line or a false, misattributed entry.
            new_off=$(( start + ${NFTBAN_HTTP_LAST_EMITTED_BYTES:-0} ))
            if [[ "${NFTBAN_HTTP_LAST_EMITTED_BYTES:-0}" -le 0 ]]; then
                # No complete record in a FULL window => this single record exceeds
                # MAX_BYTES and can never be emitted. Deferring again would stall
                # this file forever.
                # ⛔ DO NOT simply advance by the window. That leaves the cursor
                # INSIDE the oversized record, and a later window containing its
                # terminating newline would then emit FROM MID-RECORD — exactly the
                # fragment-parsed-as-a-record corruption this lane exists to remove.
                # Walk forward to the record's own terminating newline instead, so
                # the cursor resumes at a REAL boundary.
                new_off="$(_nftban_http_skip_oversized "$file" "$start" "$size" \
                            "${NFTBAN_HTTP_LOG_MAX_BYTES}" "${statefile}.skip")"
                [[ "$new_off" =~ ^[0-9]+$ ]] || new_off="$size"
                # ⛔ COUNTED ONCE PER RECORD, not once per window, and never silent:
                # an intentional discard must not vanish into lines_seen/lines_scanned.
                export NFTBAN_HTTP_OVERSIZED_RECORDS_SKIPPED=$(( ${NFTBAN_HTTP_OVERSIZED_RECORDS_SKIPPED:-0} + 1 ))
                echo "[http-logs] oversized record exceeds ${NFTBAN_HTTP_LOG_MAX_BYTES} B in ${file}; discarded whole, resumed at record boundary ${new_off} (oversized_records_skipped=${NFTBAN_HTTP_OVERSIZED_RECORDS_SKIPPED})" >&2
            fi
        else
            new_off="$end"
        fi
    else
        # Default (tail-biased): read the newest MAX_BYTES if the gap is huge; offset → size.
        if [[ $((size - start)) -gt ${NFTBAN_HTTP_LOG_MAX_BYTES} ]]; then
            # v1.235 (BUG-HTTP-READ-INCREMENTAL-…, part a): `size - MAX` lands MID-RECORD, so the
            # first emitted "line" was a fragment parsed as a record (a false observation, the
            # 2628d8aa class), and the jumped range vanished silently. Start at the next RECORD
            # start instead, with the existing record-boundary helper (2628d8aa): scanning from
            # tail-1 returns tail itself when byte[tail-1] is a newline (already a record start,
            # nothing more dropped), else the position after the next newline. The skipped
            # range is counted and reported. This prevents false observations from cut lines
            # and makes the loss VISIBLE; it does NOT recover the skipped records and is NOT a
            # backlog fix.
            local _tail _aligned _skipped
            _tail=$(( size - NFTBAN_HTTP_LOG_MAX_BYTES ))
            _aligned="$(_nftban_http_skip_oversized "$file" "$(( _tail - 1 ))" "$size" \
                        "${NFTBAN_HTTP_LOG_MAX_BYTES}" "${statefile}.skip")"
            [[ "$_aligned" =~ ^[0-9]+$ && "$_aligned" -ge "$_tail" ]] || _aligned="$size"
            _skipped=$(( _aligned - start ))
            export NFTBAN_HTTP_TAIL_SKIPPED_BYTES=$(( ${NFTBAN_HTTP_TAIL_SKIPPED_BYTES:-0} + _skipped ))
            echo "[http-logs] tail read skipped ${_skipped} B of backlog in ${file} (cursor ${start} -> record start ${_aligned}); records in that range are NOT read" >&2
            start="$_aligned"
        fi
        new_off="$size"
        if [[ "$size" -gt "$start" ]]; then
            # P0-A: identical pipeline SHAPE as the forward branch, so identical
            # exposure. Fixed by shape identity; the collector path that uses this
            # branch needs its own verification before it is called proven.
            _rd_want=$(( size - start ))
            [[ "$_rd_want" -gt "${NFTBAN_HTTP_LOG_MAX_BYTES}" ]] && _rd_want="${NFTBAN_HTTP_LOG_MAX_BYTES}"
            if [[ "${NFTBAN_HTTP_COMPLETE_RECORDS_ONLY:-false}" == "true" ]]; then
                # v1.239 (P12-W01, PortScan input): a live log's last line may still be
                # half-written. Emit complete records only and stop the offset at the
                # last newline; the fragment is re-read WHOLE next cycle instead of being
                # handed over as two broken lines (a truncated DPT= is a false port).
                # Opt-in: unset (BotScan collector, LoginMon-WP) is unchanged.
                nftban_http_bounded_read_records "$file" "$start" "$_rd_want" "${statefile}.rd" 0 || return 1
                new_off=$(( start + ${NFTBAN_HTTP_LAST_EMITTED_BYTES:-0} ))
                if [[ "${NFTBAN_HTTP_LAST_EMITTED_BYTES:-0}" -le 0 && "$_rd_want" -ge "${NFTBAN_HTTP_LOG_MAX_BYTES}" ]]; then
                    # One record longer than the whole window: discard it whole (never
                    # emit from mid-record), exactly as the forward branch does.
                    new_off="$(_nftban_http_skip_oversized "$file" "$start" "$size" \
                                "${NFTBAN_HTTP_LOG_MAX_BYTES}" "${statefile}.skip")"
                    [[ "$new_off" =~ ^[0-9]+$ ]] || new_off="$size"
                    echo "[http-logs] oversized record exceeds ${NFTBAN_HTTP_LOG_MAX_BYTES} B in ${file}; discarded whole, resumed at record boundary ${new_off}" >&2
                fi
            else
                nftban_http_bounded_read "$file" "$start" "$_rd_want" "${statefile}.rd" || return 1
            fi
        fi
    fi
    # v1.239 (BUG-PORTSCAN-CLASSIC-OFFSET-COMMITTED-BEFORE-PROCESSING): a caller that may only
    # advance AFTER it has processed the bytes (PortScan) names a staging file in
    # NFTBAN_HTTP_CURSOR_PENDING. The new offset is staged there as "<statefile><TAB><inode>:<offset>"
    # and the caller moves it into place once the batch is processed; an aborted batch is then
    # re-read, never lost. Unset (every other caller): unchanged, persisted here.
    if [[ -n "${NFTBAN_HTTP_CURSOR_PENDING:-}" ]]; then
        nftban_put_line "${NFTBAN_HTTP_CURSOR_PENDING}" "$(printf '%s\t%s:%s' "$statefile" "$inode" "$new_off")" 027 \
            || echo "[http-logs] read position not staged (${NFTBAN_HTTP_CURSOR_PENDING}); the next cycle reads these lines again" >&2
        return 0
    fi
    # Persist new offset (atomic).
    nftban_put_line "$statefile" "${inode}:${new_off}" \
        || echo "[http-logs] read position not written ($statefile); the next cycle reads these lines again" >&2
    return 0
}
