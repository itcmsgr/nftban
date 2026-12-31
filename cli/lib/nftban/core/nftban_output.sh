#!/usr/bin/env bash
# =============================================================================
# NFTBan - Output & Banner Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Standardized output, banners, and formatting for all modules
#
# meta:name="nftban_output"
# meta:type="core"
# meta:header="Output & Banner Module"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# **Description & Purpose**
# meta:description="Core output module providing banners, formatting, and module load messages"
# meta:input="Configuration from conf.d/banner.conf, module meta fields"
# meta:output="Formatted banners, module load messages, error messages"
#
# **Inventory & Requirements**
# meta:depends="bash"
# meta:inventory.files=""
# meta:inventory.binaries="tput,uname,jq,stat"
# meta:inventory.env_vars="NFTBAN_BANNER_MODE,NFTBAN_BANNER_DONE,NFTBAN_COLOR,NFTBAN_CACHE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="nftban"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2026-01-13"

set -Eeuo pipefail


# =============================================================================
# PREVENT DOUBLE-LOADING
# =============================================================================
[[ -n "${NFTBAN_OUTPUT_LOADED:-}" ]] && return 0
NFTBAN_OUTPUT_LOADED="true"

# =============================================================================
# LOAD CENTRAL ENVIRONMENT (ensures vars are set for strict mode)
# =============================================================================
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" || return 1

# =============================================================================
# GLOBAL VARIABLES
# =============================================================================

# Terminal detection
# v1.242: not inside $( ), where stdout is always a pipe: up to v1.241 this was "false" on every
# terminal, so the full banner and the colours of banner.conf "auto" never appeared.
if [[ -z "${NFTBAN_TTY:-}" ]]; then
    if [[ -t 1 ]]; then NFTBAN_TTY="true"; else NFTBAN_TTY="false"; fi
fi

# Terminal width
if [[ "${NFTBAN_WIDTH:-auto}" == "auto" ]]; then
    NFTBAN_WIDTH="$(tput cols 2>/dev/null || echo 80)"
    [[ $NFTBAN_WIDTH -lt 60 ]] && NFTBAN_WIDTH=60
    [[ $NFTBAN_WIDTH -gt 120 ]] && NFTBAN_WIDTH=120
fi

# Color support (respects NO_COLOR standard)
if [[ "${NFTBAN_COLOR:-auto}" == "auto" ]]; then
    NFTBAN_COLOR="$NFTBAN_TTY"
fi
[[ -n "${NO_COLOR:-}" ]] && NFTBAN_COLOR="false"

# Emoji/Unicode support
if [[ "${NFTBAN_BANNER_EMOJI:-auto}" == "auto" ]]; then
    case "${LC_ALL:-}${LC_CTYPE:-}${LANG:-}" in
        *UTF-8*|*utf8*) NFTBAN_BANNER_EMOJI="yes" ;;
        *) NFTBAN_BANNER_EMOJI="no" ;;
    esac
fi

# Auto-escalate settings in DEBUG mode
if [[ "${NFTBAN_DEBUG_MODE:-false}" == "true" ]]; then
    # When debugging, show everything
    [[ "${NFTBAN_BANNER_MODE:-auto}" == "auto" ]] && NFTBAN_BANNER_MODE="full"
    [[ "${NFTBAN_MODULE_LOAD_LEVEL:-auto}" == "auto" ]] && NFTBAN_MODULE_LOAD_LEVEL="debug"
    [[ "${NFTBAN_SHOW_CONFIG_SOURCE:-auto}" == "auto" ]] && NFTBAN_SHOW_CONFIG_SOURCE="true"
    [[ "${NFTBAN_SHOW_LOAD_TIMING:-auto}" == "auto" ]] && NFTBAN_SHOW_LOAD_TIMING="true"
    [[ "${NFTBAN_SHOW_DEPENDENCIES:-auto}" == "auto" ]] && NFTBAN_SHOW_DEPENDENCIES="true"
    [[ "${NFTBAN_SHOW_ENVIRONMENT:-auto}" == "auto" ]] && NFTBAN_SHOW_ENVIRONMENT="true"
    [[ "${NFTBAN_SHOW_LOG_PATHS:-auto}" == "auto" ]] && NFTBAN_SHOW_LOG_PATHS="true"
else
    # Normal mode: disable auto settings
    [[ "${NFTBAN_SHOW_CONFIG_SOURCE:-auto}" == "auto" ]] && NFTBAN_SHOW_CONFIG_SOURCE="false"
    [[ "${NFTBAN_SHOW_LOAD_TIMING:-auto}" == "auto" ]] && NFTBAN_SHOW_LOAD_TIMING="false"
    [[ "${NFTBAN_SHOW_DEPENDENCIES:-auto}" == "auto" ]] && NFTBAN_SHOW_DEPENDENCIES="false"
    [[ "${NFTBAN_SHOW_ENVIRONMENT:-auto}" == "auto" ]] && NFTBAN_SHOW_ENVIRONMENT="false"
    [[ "${NFTBAN_SHOW_LOG_PATHS:-auto}" == "auto" ]] && NFTBAN_SHOW_LOG_PATHS="false"
    [[ "${NFTBAN_MODULE_LOAD_LEVEL:-auto}" == "auto" ]] && NFTBAN_MODULE_LOAD_LEVEL="info"
fi

# Color codes (if enabled)
if [[ "$NFTBAN_COLOR" == "true" ]]; then
    NFTBAN_COLOR_RESET='\033[0m'
    NFTBAN_COLOR_BOLD='\033[1m'
    NFTBAN_COLOR_DIM='\033[2m'
    NFTBAN_COLOR_RED='\033[31m'
    NFTBAN_COLOR_GREEN='\033[32m'  # Reserved for future use
    NFTBAN_COLOR_YELLOW='\033[33m'
    NFTBAN_COLOR_BLUE='\033[34m'   # Reserved for future use
    NFTBAN_COLOR_CYAN='\033[36m'
    NFTBAN_COLOR_WHITE='\033[37m'  # Reserved for future use
    NFTBAN_COLOR_GRAY='\033[90m'
    NFTBAN_COLOR_BRIGHT_WHITE='\033[37;1m'
else
    NFTBAN_COLOR_RESET=''
    NFTBAN_COLOR_BOLD=''
    NFTBAN_COLOR_DIM=''
    NFTBAN_COLOR_RED=''
    NFTBAN_COLOR_GREEN=''  # Reserved for future use
    NFTBAN_COLOR_YELLOW=''
    NFTBAN_COLOR_BLUE=''   # Reserved for future use
    NFTBAN_COLOR_CYAN=''
    NFTBAN_COLOR_WHITE=''  # Reserved for future use
    NFTBAN_COLOR_GRAY=''
    NFTBAN_COLOR_BRIGHT_WHITE=''
fi

# Export color codes for use by other modules
export NFTBAN_COLOR_RESET NFTBAN_COLOR_BOLD NFTBAN_COLOR_DIM
export NFTBAN_COLOR_RED NFTBAN_COLOR_GREEN NFTBAN_COLOR_YELLOW
export NFTBAN_COLOR_BLUE NFTBAN_COLOR_CYAN NFTBAN_COLOR_WHITE
export NFTBAN_COLOR_GRAY NFTBAN_COLOR_BRIGHT_WHITE

# Module load tracking (for timing and order)
# shellcheck disable=SC2034  # Used by verbose output in nftban_module_loaded_verbose()
declare -g -A NFTBAN_MODULE_LOAD_TIMES=()
declare -g -a NFTBAN_MODULE_LOAD_ORDER=()
declare -g NFTBAN_MODULE_LOAD_START="${EPOCHREALTIME:-$(date +%s.%N)}"

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================

# Strip ANSI color codes from text
nftban_strip_ansi() {
    sed -r 's/\x1B\[[0-9;]*[A-Za-z]//g'
}

# Center text in terminal
nftban_center_text() {
    local text="$1"
    local width="${2:-$NFTBAN_WIDTH}"

    # Strip ANSI codes for length calculation
    local raw_text
    raw_text="$(echo -e "$text" | nftban_strip_ansi)"

    local len=${#raw_text}

    if [[ $len -ge $width ]]; then
        echo -e "$text"
        return
    fi

    local pad
    pad=$(( (width - len) / 2 ))
    printf "%*s%b%*s\n" "$pad" "" "$text" $(( width - len - pad )) ""
}

# Repeat character
nftban_repeat_char() {
    local count="$1"
    local char="${2:- }"
    printf "%*s" "$count" "" | tr ' ' "$char"
}

# Get nftban version
nftban_get_version() {
    if [[ -n "${NFTBAN_VERSION:-}" ]]; then
        echo "$NFTBAN_VERSION"
    elif [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/version.sh" ]]; then
        # Load version.sh (single source of truth)
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/version.sh" 2>/dev/null || true
        echo "${NFTBAN_VERSION:-unknown}"
    elif command -v nftban >/dev/null 2>&1; then
        nftban --version 2>/dev/null | sed -n 's/.*\([0-9]\+\.[0-9]\+\.[0-9]\+\).*/\1/p' || echo "unknown"
    else
        echo "unknown"
    fi
}

# Icon pair (emoji or ASCII)
nftban_icon_pair() {
    if [[ "$NFTBAN_BANNER_EMOJI" == "yes" ]]; then
        echo "🐧🛡️"
    else
        echo "[penguin][shield]"
    fi
}

# Get elapsed time since start
# shellcheck disable=SC2120  # Argument is optional, defaults to NFTBAN_MODULE_LOAD_START
nftban_get_elapsed() {
    local start="${1:-$NFTBAN_MODULE_LOAD_START}"
    local now="${EPOCHREALTIME:-$(date +%s.%N)}"
    echo "$now - $start" | bc -l 2>/dev/null | awk '{printf "%.3f", $0}' || echo "0.000"
}

# =============================================================================
# BANNER: ONE RENDERER, ONE POLICY, ONE CALL (v1.242)
# =============================================================================
# The dispatcher (cli/sbin/nftban main) calls nftban_banner_dispatch once, before the command
# starts. Every later call in the same run prints nothing, also in child nftban processes
# (NFTBAN_BANNER_DONE is exported). The nftban_banner calls in the modules are therefore
# harmless; they still print when a core script runs without the dispatcher.
#
# Not printed for:
#   --json -j --csv --format <not text> --quiet -q --silent --plain --no-banner --short
#   --numeric --brief --raw --prometheus, NFTBAN_NO_BANNER, NFTBAN_QUIET, JSON output,
#   commands whose output class is not "human", NFTBAN_BANNER_MODE none or minimal, and
#   output that is not a terminal (unless NFTBAN_BANNER_MODE is full or capture).
#
# Output classes: data/command_output_classes.tsv, generated from output_class in
# commands.registry.yml (scripts/generate-command-output-classes.sh). The installed registry is
# a configuration file that an upgrade may leave in its old version, so it is not read here.
#
# No DNS, network, firewall or systemd call is made for a banner.

# The switches that do not depend on the command line. 0 = no banner.
_v141_banner_suppressed() {
    case "${NFTBAN_NO_BANNER:-0}" in 0|false|no) ;; *) return 0 ;; esac
    case "${NFTBAN_QUIET:-0}" in 0|false|no) ;; *) return 0 ;; esac
    [[ "${NFTBAN_OUTPUT_JSON:-false}" == "true" ]] && return 0
    case "${NFTBAN_BANNER_MODE:-auto}" in
        none|minimal) return 0 ;;
        full|capture) return 1 ;;
    esac
    [[ "$NFTBAN_TTY" == "true" ]] && return 1
    return 0
}

# _nftban_banner_flags_quiet <command> [args]: 0 when the arguments ask for output without banner.
_nftban_banner_flags_quiet() {
    local top="${1:-}" a prev=""
    for a in "$@"; do
        [[ "$a" == "--" ]] && return 1
        if [[ "$prev" == "--format" ]]; then
            case "${a,,}" in text|table|human) ;; *) return 0 ;; esac
        fi
        case "$a" in
            --json|--json=*|-j|--csv|--csv=*|--prometheus|--raw) return 0 ;;
            --quiet|--silent|--plain|--no-banner|--short|--numeric|--brief) return 0 ;;
            --format=*) case "${a#--format=}" in text|table|human) ;; *) return 0 ;; esac ;;
            -q) case "$top" in sync|support|support-bundle) ;; *) return 0 ;; esac ;;  # there: --quick
            -b) case "$top" in status|version|stats|tunnel) return 0 ;; esac ;;        # --brief
            -s|-n) [[ "$top" == "version" ]] && return 0 ;;                            # --short, --numeric
        esac
        prev="$a"
    done
    return 1
}

# _nftban_banner_resolve <command> [args]: sets _NFTBAN_CMD_LABEL and _NFTBAN_CMD_CLASS from the
# longest registered path. The label is always a registered path: an address, a token or any
# other argument never reaches the banner.
_nftban_banner_resolve() {
    local top="${1:-}" p class canon c2 c3 c4 best=0
    local file="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/data/command_output_classes.tsv"
    _NFTBAN_CMD_LABEL="nftban"; _NFTBAN_CMD_CLASS="human"
    top="${top,,}"
    case "$top" in
        ""|hello) return 0 ;;
        help|-h|--help) _NFTBAN_CMD_LABEL="nftban help"; return 0 ;;
        --version|-v) top="version" ;;
        verify|explain) top="emulate" ;;
        support-bundle) top="support" ;;
    esac
    c2="$top ${2:-}"; c3="$c2 ${3:-}"; c4="$c3 ${4:-}"
    [[ -r "$file" ]] || return 0
    while IFS=$'\t' read -r p class canon; do
        case "$p" in
            "$top") (( best < 1 )) || continue; best=1 ;;
            "$c2")  (( best < 2 )) || continue; best=2 ;;
            "$c3")  (( best < 3 )) || continue; best=3 ;;
            "$c4")  best=4 ;;
            *) continue ;;
        esac
        _NFTBAN_CMD_LABEL="nftban ${canon:-$p}"; _NFTBAN_CMD_CLASS="$class"
    done < "$file"
    return 0
}

# _nftban_banner_wanted <command> [args]: the whole decision. 0 = print.
_nftban_banner_wanted() {
    local a
    _nftban_banner_resolve "$@"
    _v141_banner_suppressed && return 1
    _nftban_banner_flags_quiet "$@" && return 1
    # NFTBAN_SUPPRESS_BANNER_FOR: space-separated top-level commands (banner.conf).
    case " ${NFTBAN_SUPPRESS_BANNER_FOR:-} " in *" ${1:-hello} "*) return 1 ;; esac
    [[ "$_NFTBAN_CMD_CLASS" == "human" ]] && return 0
    # The help of a machine, raw, short or stream command is text for a person.
    for a in "${@:2}"; do
        case "$a" in --) break ;; -h|--help|help) return 0 ;; esac
    done
    return 1
}

# nftban_no_new_bans_reason: rc 0 and the reason when NFTBan may not write firewall rules on this host
# (lib/service_control.sh nftban_new_bans_refused). One small file is read; nothing is started.
nftban_no_new_bans_reason() {
    declare -F nftban_new_bans_refused >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 || true
    declare -F nftban_new_bans_refused >/dev/null 2>&1 && nftban_new_bans_refused
}
export -f nftban_no_new_bans_reason 2>/dev/null || true

# nftban_switched_off (v1.242): rc 0 when NFTBan is switched off by the administrator's choice
# (lib/service_control.sh nftban_is_switched_off). NFTBAN_OFF_TEXT are the words for it on every screen.
NFTBAN_OFF_TEXT="NFTBan is switched off (to turn it on, as root: nftban enable)"
nftban_switched_off() {
    declare -F nftban_is_switched_off >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" >/dev/null 2>&1 || true
    declare -F nftban_is_switched_off >/dev/null 2>&1 && nftban_is_switched_off
}
export NFTBAN_OFF_TEXT
export -f nftban_switched_off 2>/dev/null || true

# nftban_daemon_start_hint (v1.242): how nftband gets started on this host. Where NFTBan may not write
# firewall rules the unit refuses to start, so 'systemctl start nftband' would be wrong advice.
nftban_daemon_start_hint() {
    local r
    if r="$(nftban_no_new_bans_reason 2>/dev/null)" && [[ -n "$r" ]]; then
        nftban_authority_way_out "$r"
    else
        printf 'systemctl start nftband'
    fi
}
export -f nftban_daemon_start_hint 2>/dev/null || true

# The state of the protection, only from a result that exists already: the state the command has just
# established (argument), or the last validator result written by nftban-firewall-validate.service
# when it is at most 5 minutes old, shown with its age. No check is started for a banner.
# v1.243: without such a result the first line says that THIS COMMAND did not check, and the second
# one why and where the answer is. An older result is named with its age and has no colour of its own:
# it is never shown as the current state. Output: line 1, then the fields of line 2 (one per line).
_NFTBAN_BANNER_STATE_MAX_AGE_SEC=300
_nftban_banner_protection() {
    local state="${1:-}" when="checked now" f m now age json="" why="No check in the last 5 minutes, not a fault"
    if [[ -z "$state" ]]; then
        f="${NFTBAN_VALIDATE_DIR:-/run/nftban-firewall-validate}/last.json"
        if [[ -e "$f" || ( -d "${f%/*}" && ! -x "${f%/*}" ) ]]; then
            why="The last result could not be read"
            m=$(stat -c %Y "$f" 2>/dev/null) || m=""
            printf -v now '%(%s)T' -1
            if [[ -r "$f" && "$m" =~ ^[0-9]+$ ]] && command -v jq >/dev/null 2>&1; then
                json=$(jq -r '.status // empty' "$f" 2>/dev/null) || json=""
                case "$json" in
                    protected|idle) state="PROTECTED" ;;
                    converging)     state="PROTECTED:converging" ;;
                    degraded)       state="DEGRADED" ;;
                    emergency)      state="DEGRADED:D-EMERGENCY" ;;
                    down)           state="DOWN" ;;
                esac
                age=$(( now - m ))
                if [[ -n "$state" ]] && (( age < 0 )); then
                    state=""; why="The last result has a time in the future"
                elif [[ -n "$state" ]] && (( age > _NFTBAN_BANNER_STATE_MAX_AGE_SEC )); then
                    if   (( age >= 172800 )); then when="$(( age / 86400 )) days ago"
                    elif (( age >= 7200 ));   then when="$(( age / 3600 )) hours ago"
                    else                           when="$(( age / 60 )) minutes ago"
                    fi
                    why="Last result: ${state%%:*}, $when"; state=""
                elif [[ -n "$state" ]]; then
                    [[ "$state" != PROTECTED* ]] || ! nftban_no_new_bans_reason >/dev/null || state="DEGRADED"
                    when="checked $age s ago"
                fi
            fi
        fi
    fi
    local icon="" text next=""
    case "$state" in
        PROTECTED:converging) icon="🟢"; text="PROTECTED, converging ($when)" ;;
        PROTECTED*)           icon="🟢"; text="PROTECTED ($when)" ;;
        *D-EMERGENCY*)        icon="🟠"; text="EMERGENCY rules only ($when)" ;;
        DEGRADED*)            icon="🟠"; text="DEGRADED ($when)" ;;
        DOWN|DOWN:*)          icon="🔴"; text="DOWN ($when)"
                              if [[ "$state" == "DOWN:D-UNVERIFIED" ]]; then
                                  icon="⚪"; text="UNKNOWN, the check could not read the firewall"
                                  why="It may be active or not"; next="With administrator rights: nftban health"
                              elif nftban_switched_off; then icon="⚪"; text="NOT ACTIVE, NFTBan is switched off ($when)"; fi ;;
        *)                    icon="⚪"; text="not checked by this command"; next="See: nftban status" ;;
    esac
    [[ "$NFTBAN_BANNER_EMOJI" == "yes" ]] || icon=""
    printf '%s\n' "${icon:+$icon }$text"
    [[ -z "$next" ]] || printf '%s\n' "$why" "$next"
}

# v1.243: these commands print the verdict of their own run in their report. A cached one, or "not
# checked", above it can only contradict it, so their banner has no protection line.
_nftban_banner_own_verdict() {
    case "${_NFTBAN_CMD_LABEL:-} " in
        "nftban health "*|"nftban status "*|"nftban validate "*|"nftban firewall validate "*) return 0 ;;
    esac
    return 1
}

# The words for an administrator in place of the validator's module state (JSON keeps the state).
# nftban_module_words <module> <state>
# _NFTBAN_PORTSCAN_WORDS: its answer for portscan:observing, set by a command that prints it in
# several places of one run (each question loads the PortScan code and resolves its mode again).
declare -g _NFTBAN_PORTSCAN_WORDS=""
nftban_module_words() {
    local ab
    case "$1:$2" in
        portscan:observing)
            if [[ -n "${_NFTBAN_PORTSCAN_WORDS:-}" ]]; then printf '%s' "$_NFTBAN_PORTSCAN_WORDS"; return 0; fi
            # The state says that scan traffic reaches the detector; the ban is a separate step, so
            # the validator cannot see it. Whether it bans: the detector's own answer.
            ab=$(
                set +e
                declare -F _nftban_portscan_autoban >/dev/null 2>&1 \
                    || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_portscan.sh" >/dev/null 2>&1
                declare -F nftban_module_report_modes >/dev/null 2>&1 \
                    || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1
                m=$(nftban_module_report_modes portscan 2>/dev/null)
                [[ "$m" =~ NFTBAN_REPORT_EFFECTIVE_MODE=([a-z]+) ]] || exit 0
                _nftban_portscan_autoban "${BASH_REMATCH[1]}" 2>/dev/null
            ) || ab=""
            case "$ab" in
                yes*) printf 'detecting, bans scanners' ;;
                no*)  printf 'detecting only, bans are switched off' ;;
                *)    printf 'detecting (bans: see nftban portscan status)' ;;
            esac ;;
        portscan:idle)      printf 'ready, no scan traffic seen yet' ;;
        ddos:enforcing)     printf 'blocking' ;;
        ddos:idle)          printf 'ready, nothing to block so far' ;;
        botguard:enforcing) printf 'blocking' ;;
        botguard:observing) printf 'watching suspects, none banned now' ;;
        botguard:idle)      printf 'ready, no suspects now' ;;
        loginmon:idle)      printf 'watching logins (its bans are in the manual list)' ;;
        *)                  printf '%s' "$2" ;;
    esac
}

# Filter for finding texts (human output only): what happened, what it means, what to do.
nftban_plain_findings() {
    local ack='or, if this is intended, add %s to LOGINMON_SOURCE_ACK in conf.d/login/main.conf.local'
    local tail='The firewall and the other checks are not affected by this.' p=' source present but produced no readable logs( \(reason=[^)]*\))?'
    # shellcheck disable=SC2059  # the format is the constant above
    sed -E -e '/operator-acked/b' \
        -e "s@LoginMon roundcube$p@Roundcube webmail is installed but no login log of it was found, so failed webmail logins are not detected. $tail To do: check log_driver and log_dir in the Roundcube configuration, $(printf "$ack" roundcube)@" \
        -e "s@LoginMon webauth$p@A web server is installed but no readable log of it was found, so failed web logins are not detected. $tail To do: check that its access log exists, $(printf "$ack" webauth)@" \
        -e "s@LoginMon ftpauth$p@An FTP server is installed but no readable log of it was found, so failed FTP logins are not detected. $tail To do: check that it writes its login log, $(printf "$ack" ftpauth)@"
}
export -f nftban_module_words nftban_plain_findings 2>/dev/null || true

# The effective detection mode of DDoS and PortScan, from the reader and with the words of
# 'nftban modes' (lib/module_authority.sh nftban_module_report_modes: reads the published plan,
# decides nothing). One word when both agree, both named when they differ, unknown when not readable.
_nftban_banner_mode() {
    (
        local m out d="unknown" p="unknown" v
        if ! declare -F nftban_module_report_modes >/dev/null 2>&1; then
            source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" >/dev/null 2>&1 || true
        fi
        if declare -F nftban_module_report_modes >/dev/null 2>&1; then
            for m in ddos portscan; do
                out=$(nftban_module_report_modes "$m" 2>/dev/null) || out=""
                v="unknown"
                [[ "$out" =~ NFTBAN_REPORT_EFFECTIVE_MODE=([a-z]+) ]] && v="${BASH_REMATCH[1]}"
                if [[ "$m" == "ddos" ]]; then d="$v"; else p="$v"; fi
            done
        fi
        if [[ "$d" == "$p" ]]; then printf '%s' "$d"; else printf 'ddos %s, portscan %s' "$d" "$p"; fi
    ) 2>/dev/null || printf 'unknown'
}

_nftban_banner_panel() {
    if [[ -z "${NFTBAN_DETECTED_PANEL:-}" ]]; then
        if [[ -d "/usr/local/cpanel" ]]; then NFTBAN_DETECTED_PANEL="cPanel"
        elif [[ -d "/usr/local/directadmin" ]]; then NFTBAN_DETECTED_PANEL="DirectAdmin"
        elif [[ -d "/usr/local/psa" ]]; then NFTBAN_DETECTED_PANEL="Plesk"
        elif [[ -d "/usr/local/cwpsrv" ]]; then NFTBAN_DETECTED_PANEL="CWP"
        elif [[ -d "/usr/local/CyberCP" ]]; then NFTBAN_DETECTED_PANEL="CyberPanel"
        elif [[ -d "/usr/local/hestia" ]]; then NFTBAN_DETECTED_PANEL="HestiaCP"
        elif [[ -d "/usr/local/vesta" ]]; then NFTBAN_DETECTED_PANEL="VestaCP"
        elif [[ -d "/usr/local/interworx" ]]; then NFTBAN_DETECTED_PANEL="InterWorx"
        else NFTBAN_DETECTED_PANEL="none"
        fi
        export NFTBAN_DETECTED_PANEL
    fi
}

_nftban_banner_uptime() {
    local s="" d h m
    [[ -r /proc/uptime ]] && IFS=' ' read -r s _ < /proc/uptime
    s="${s%%.*}"
    [[ "$s" =~ ^[0-9]+$ ]] || { printf 'unknown'; return 0; }
    d=$(( s / 86400 )); h=$(( s % 86400 / 3600 )); m=$(( s % 3600 / 60 ))
    if   (( d > 7 )); then printf '%dd' "$d"
    elif (( d > 0 )); then printf '%dd %dh' "$d" "$h"
    elif (( h > 0 )); then printf '%dh %dm' "$h" "$m"
    else printf '%dm' "$m"
    fi
}

# _nftban_banner_line <inner width> <text> [columns the text takes]: one line of the box.
# Terminals disagree on the width of an emoji. For a line with one, the terminal is told the
# column of the right border instead of counting; without a terminal the line is padded.
_nftban_banner_line() {
    local inner="$1" text="$2" cols="${3:-}" pad
    if [[ -n "$cols" && "$NFTBAN_TTY" == "true" && -n "${TERM:-}" && "${TERM:-}" != "dumb" ]]; then
        printf '%b|%b %s\033[%dG%b|%b\n' "$NFTBAN_COLOR_DIM" "$NFTBAN_COLOR_RESET" "$text" \
            "$(( inner + 4 ))" "$NFTBAN_COLOR_DIM" "$NFTBAN_COLOR_RESET"
        return 0
    fi
    pad=$(( inner - ${cols:-${#text}} ))
    (( pad > 0 )) || pad=0
    printf '%b|%b %s%*s %b|%b\n' "$NFTBAN_COLOR_DIM" "$NFTBAN_COLOR_RESET" "$text" "$pad" "" \
        "$NFTBAN_COLOR_DIM" "$NFTBAN_COLOR_RESET"
}

# _nftban_banner_fields <inner width> <field>...: "a | b | c", continued on the next line when
# it does not fit. A field that is longer than a line is broken, never cut off.
_nftban_banner_fields() {
    local inner="$1" cur="" f; shift
    for f in "$@"; do
        [[ -n "$f" ]] || continue
        if [[ -n "$cur" ]] && (( ${#cur} + 3 + ${#f} <= inner )); then
            cur+=" | $f"; continue
        fi
        [[ -n "$cur" ]] && _nftban_banner_line "$inner" "$cur"
        while (( ${#f} > inner )); do
            _nftban_banner_line "$inner" "${f:0:inner}"; f="${f:inner}"
        done
        cur="$f"
    done
    [[ -n "$cur" ]] && _nftban_banner_line "$inner" "$cur"
    return 0
}

# THE renderer. _nftban_banner_render [protection state established by the command]
# Without that state, a command with a verdict of its own gets no protection line.
_nftban_banner_render() {
    local width=$(( NFTBAN_WIDTH - 2 )) inner sys host kernel icons title cols border
    local -a prot=()
    (( width < 58 )) && width=58
    (( width > 70 )) && width=70
    inner=$(( width - 2 ))
    printf -v border '%*s' "$width" ""; border="+${border// /-}+"

    sys=$(uname -nr 2>/dev/null) || sys="unknown unknown"   # node name: no DNS question
    host="${sys%% *}"; kernel="${sys#* }"
    _nftban_banner_panel
    icons=$(nftban_icon_pair)
    title="$icons  NFTBan v$(nftban_get_version)"
    if [[ -n "${1:-}" ]] || ! _nftban_banner_own_verdict; then
        mapfile -t prot < <(_nftban_banner_protection "${1:-}")
        prot[0]="Protection: ${prot[0]:-not checked by this command}"
    fi

    printf '%b%s%b\n' "$NFTBAN_COLOR_DIM" "$border" "$NFTBAN_COLOR_RESET"
    if [[ "$NFTBAN_BANNER_EMOJI" == "yes" ]]; then
        cols=$(( 4 + ${#title} - ${#icons} ))
        _nftban_banner_line "$inner" "$title" "$cols"
    else
        _nftban_banner_line "$inner" "$title"
    fi
    _nftban_banner_line "$inner" "Open-source Linux Firewall & IPS for nftables"
    _nftban_banner_fields "$inner" "Host: $host" "Kernel: $kernel"
    _nftban_banner_fields "$inner" "Uptime: $(_nftban_banner_uptime)" "Mode: $(_nftban_banner_mode)" \
        "$([[ "$NFTBAN_DETECTED_PANEL" == "none" ]] || printf 'Panel: %s' "$NFTBAN_DETECTED_PANEL")"
    _nftban_banner_fields "$inner" "Command: ${_NFTBAN_CMD_LABEL:-nftban}"
    if (( ${#prot[@]} > 0 )); then
        if [[ "$NFTBAN_BANNER_EMOJI" == "yes" ]]; then
            _nftban_banner_line "$inner" "${prot[0]}" "$(( ${#prot[0]} + 1 ))"
        else
            _nftban_banner_line "$inner" "${prot[0]}"
        fi
        _nftban_banner_fields "$inner" "${prot[@]:1}"
    fi
    printf '%b%s%b\n\n' "$NFTBAN_COLOR_DIM" "$border" "$NFTBAN_COLOR_RESET"
}

# Called once by the dispatcher with the full command line. 'nftban status' and 'nftban' alone wait
# for the state they are about to establish and print at their own call (cmd_status.sh
# output_terminal, hello in cli/sbin/nftban).
nftban_banner_dispatch() {
    [[ "${NFTBAN_BANNER_DONE:-}" == "1" ]] && return 0
    export NFTBAN_BANNER_DONE=1
    _nftban_banner_wanted "$@" || return 0
    if [[ "${1:-}" == @(status|hello) && $# -eq 1 ]]; then
        _NFTBAN_BANNER_PENDING=1
        return 0
    fi
    _nftban_banner_render
}

# The call for modules and core scripts: [protection state established by the caller]
nftban_banner() {
    if [[ "${NFTBAN_BANNER_DONE:-}" == "1" ]]; then
        [[ "${_NFTBAN_BANNER_PENDING:-}" == "1" ]] || return 0
        _NFTBAN_BANNER_PENDING=""
    else
        export NFTBAN_BANNER_DONE=1   # started without the dispatcher
        _nftban_banner_wanted "${NFTBAN_SUBCOMMAND:-}" || return 0
    fi
    case "${1:-}" in
        PROTECTED*|DEGRADED*|DOWN*) _nftban_banner_render "$1" ;;
        *) _nftban_banner_render ;;
    esac
}

# _nftban_banner_command_masked [args]: the command line for a capture. Registered words and option
# names stay, every value is replaced: a capture may leave the host.
_nftban_banner_command_masked() {
    local out="${_NFTBAN_CMD_LABEL:-nftban}" a n skip
    local -a words=()
    IFS=' ' read -r -a words <<< "$out"
    skip=$(( ${#words[@]} - 1 ))
    for a in "$@"; do
        (( skip > 0 )) && { skip=$(( skip - 1 )); continue; }
        n="${a%%=*}"
        if [[ "$n" =~ ^--[a-z][a-z-]*$ || "$a" =~ ^-[A-Za-z]$ ]]; then
            out+=" $n"; [[ "$a" == *=* ]] && out+="=<value>"
        else
            out+=" <value>"
        fi
    done
    printf '%s' "$out"
}

# The host's OS name, without a program.
_nftban_os_name() {
    local k v os="unknown"
    if [[ -r /etc/os-release ]]; then
        while IFS='=' read -r k v; do
            [[ "$k" == "PRETTY_NAME" ]] && { v="${v#[\"\']}"; os="${v%[\"\']}"; }
        done < /etc/os-release
    fi
    printf '%s' "$os"
}

# One line for a report file: which system and which run made it.
nftban_run_identity() {
    local t; TZ=UTC printf -v t '%(%Y%m%dT%H%M%SZ)T' -1
    printf 'Kernel: %s | OS: %s | Report ID: %s-%04x%04x' "$(uname -r)" "$(_nftban_os_name)" "$t" "$RANDOM" "$RANDOM"
}

# NFTBAN_BANNER_MODE=capture (support bundle, collectors, evidence files): the banner also without a
# terminal, one line that identifies the run, and nftban_banner_capture_end with the exit code.
# 1 = this output has no banner (JSON, raw, ...); nothing was printed.
nftban_banner_capture_begin() {
    _nftban_banner_wanted "${@:-hello}" || return 1
    _nftban_banner_render
    printf 'Captured: %s | OS: %s\nCommand line: %s\n\n' \
        "$(TZ=UTC printf '%(%Y-%m-%dT%H:%M:%SZ)T' -1)" "$(_nftban_os_name)" "$(_nftban_banner_command_masked "$@")"
}
nftban_banner_capture_end() { printf '\nExit code: %s\n' "$1"; }

# Older names, same single banner.
nftban_banner_unified() { nftban_banner "$@"; }
nftban_render_banner() { nftban_banner; }

# =============================================================================
# HEALTH CACHE WRITER (called by nftban-health.timer)
# =============================================================================
# Writes health status to cache file for banner display
# Usage: nftban_health_cache_write <status_code>
#   0 = OK (🟢), 1 = WARNING (🟠), 2 = ERROR (🔴), 3 = CRITICAL, 4 = NOT_INSTALLED
#
nftban_health_cache_write() {
    local status_code="${1:-0}"
    local cache_dir="${NFTBAN_CACHE_DIR}/health"
    local cache_file="${cache_dir}/health_status.cache"

    # Create cache directory if needed
    mkdir -p "$cache_dir" 2>/dev/null || true

    # Write status (4=NOT_INSTALLED is OK for banner - optional feature)
    case "$status_code" in
        0|4) echo "OK" > "$cache_file" ;;        # OK or NOT_INSTALLED = green
        1) echo "WARNING" > "$cache_file" ;;
        2) echo "ERROR" > "$cache_file" ;;
        3) echo "CRITICAL" > "$cache_file" ;;
        *) echo "UNKNOWN" > "$cache_file" ;;
    esac

    # Set permissions
    chmod 644 "$cache_file" 2>/dev/null || true
    chown nftban:nftban "$cache_file" 2>/dev/null || true

    return 0
}

# =============================================================================
# HEALTH CACHE READER
# =============================================================================
# Returns cached health status (for scripts that need just the status)
# Usage: status=$(nftban_health_cache_read)
#
nftban_health_cache_read() {
    local cache_file="${NFTBAN_CACHE_DIR}/health/health_status.cache"

    if [[ -f "$cache_file" ]]; then
        cat "$cache_file" 2>/dev/null || echo "UNKNOWN"
    else
        echo "UNKNOWN"
    fi
}

# =============================================================================
# MODULE LOAD MESSAGES
# =============================================================================

# Show module load message
# Usage: nftban_module_loaded "name" "version" "header" "type" ["depends"]
nftban_module_loaded() {
    local name="${1:-unknown}"
    local version="${2:-0.0.0}"
    local header="${3:-$name}"
    local type="${4:-module}"
    local depends="${5:-}"

    local level="${NFTBAN_MODULE_LOAD_LEVEL:-info}"
    local load_time=""

    # Track load order
    NFTBAN_MODULE_LOAD_ORDER+=("$name")

    # Calculate load time if timing enabled
    if [[ "${NFTBAN_SHOW_LOAD_TIMING:-false}" == "true" ]]; then
        load_time="$(nftban_get_elapsed)"
        # shellcheck disable=SC2034  # Used in test-banner.sh and verbose output
        NFTBAN_MODULE_LOAD_TIMES["$name"]="$load_time"
    fi

    case "$level" in
        none)
            return
            ;;
        error)
            # Only show if there's an error (not implemented here)
            return
            ;;
        info)
            nftban_module_loaded_info "$name" "$version" "$header" "$type"
            ;;
        debug)
            nftban_module_loaded_debug "$name" "$version" "$header" "$type" "$depends" "$load_time"
            ;;
        verbose)
            nftban_module_loaded_verbose "$name" "$version" "$header" "$type" "$depends" "$load_time"
            ;;
    esac
}

# Info level module load message
nftban_module_loaded_info() {
    local name="$1" version="$2" header="$3" type="$4"
    local format="${NFTBAN_MODULE_LOAD_FORMAT:-[INFO] {header} loaded (v{version})}"

    # Replace placeholders
    format="${format//\{name\}/$name}"
    format="${format//\{version\}/$version}"
    format="${format//\{header\}/$header}"
    format="${format//\{type\}/$type}"

    echo -e "${NFTBAN_COLOR_CYAN}${format}${NFTBAN_COLOR_RESET}"
}

# Debug level module load message
nftban_module_loaded_debug() {
    local name="$1" version="$2" header="$3" type="$4" depends="$5" load_time="$6"

    echo -e "${NFTBAN_COLOR_GRAY}[DEBUG] Module loaded${load_time:+ in ${load_time}s}:${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Name:    ${name}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Version: ${version}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Header:  ${header}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Type:    ${type}${NFTBAN_COLOR_RESET}"
    [[ -n "$depends" ]] && echo -e "  ${NFTBAN_COLOR_GRAY}Depends: ${depends}${NFTBAN_COLOR_RESET}"
}

# Verbose level module load message
nftban_module_loaded_verbose() {
    local name="$1" version="$2" header="$3" type="$4" depends="$5" load_time="$6"
    local load_num="${#NFTBAN_MODULE_LOAD_ORDER[@]}"
    local total_time
    total_time="$(nftban_get_elapsed)"

    echo -e "${NFTBAN_COLOR_GRAY}[VERBOSE] Module load sequence #${load_num} (${total_time}s elapsed):${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Name:        ${name}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Version:     ${version}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Header:      ${header}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Type:        ${type}${NFTBAN_COLOR_RESET}"
    echo -e "  ${NFTBAN_COLOR_GRAY}Load time:   ${load_time}s${NFTBAN_COLOR_RESET}"
    [[ -n "$depends" ]] && echo -e "  ${NFTBAN_COLOR_GRAY}Dependencies: ${depends}${NFTBAN_COLOR_RESET}"
}

# =============================================================================
# ERROR/WARNING BANNERS
# =============================================================================

# Show error banner (always shown, even in minimal mode)
# Also logs to journald for centralized error tracking (BUG-003 fix)
nftban_error_banner() {
    local message="$1"
    local style="${NFTBAN_ERROR_BANNER_STYLE:-box}"

    # Log to journald
    logger -t nftban -p user.err "[ERROR] ${message}" 2>/dev/null || true

    case "$style" in
        box)
            nftban_error_banner_box "$message"
            ;;
        line)
            nftban_error_banner_line "$message"
            ;;
        minimal)
            nftban_error_banner_minimal "$message"
            ;;
    esac
}

# Error banner: box style
nftban_error_banner_box() {
    local message="$1"
    local width=$NFTBAN_WIDTH
    local line

    line="$(nftban_repeat_char $((width - 4)) '═')"

    echo -e "${NFTBAN_COLOR_RED}"
    echo "╔${line}╗"
    nftban_center_text "  ${NFTBAN_COLOR_BOLD}ERROR${NFTBAN_COLOR_RESET}${NFTBAN_COLOR_RED}" "$width"
    nftban_center_text "  $message  " "$width"
    echo "╚${line}╝"
    echo -e "${NFTBAN_COLOR_RESET}"
}

# Error banner: line style
nftban_error_banner_line() {
    local message="$1"
    echo -e "${NFTBAN_COLOR_RED}${NFTBAN_COLOR_BOLD}[ERROR]${NFTBAN_COLOR_RESET}${NFTBAN_COLOR_RED} $message${NFTBAN_COLOR_RESET}"
}

# Error banner: minimal style
nftban_error_banner_minimal() {
    local message="$1"
    echo "ERROR: $message"
}

# Warning banner
# Also logs to journald for centralized warning tracking (BUG-003 fix)
nftban_warning_banner() {
    local message="$1"
    local style="${NFTBAN_WARNING_BANNER_STYLE:-line}"

    # Log to journald
    logger -t nftban -p user.warning "[WARN] ${message}" 2>/dev/null || true

    case "$style" in
        line)
            echo -e "${NFTBAN_COLOR_YELLOW}${NFTBAN_COLOR_BOLD}[WARNING]${NFTBAN_COLOR_RESET}${NFTBAN_COLOR_YELLOW} $message${NFTBAN_COLOR_RESET}"
            ;;
        minimal)
            echo "WARNING: $message"
            ;;
    esac
}

# =============================================================================
# PROGRESS INDICATORS
# =============================================================================

# v1.243 (owner rule: a user must never think that a slow command hangs): one waiting line for any
# step that can be silent for more than 2 seconds. It goes to the user's terminal itself, so it is
# seen when the output is captured or piped, never gets into that output, and does not exist for a
# timer, a service or a script without a terminal. The seconds count up, the end clears the line.
declare -g _NFTBAN_PROGRESS_PID="" _NFTBAN_PROGRESS_T0=0

# Usage: nftban_progress_start "health checks"; ...; nftban_progress_end
# A start inside another one is ignored: the outer line stays until its own end.
nftban_progress_start() {
    local tty="${NFTBAN_PROGRESS_TTY:-/dev/tty}" what="${1:-this step}" owner="$BASHPID"
    [[ -z "$_NFTBAN_PROGRESS_PID" ]] || return 1
    { : >> "$tty"; } 2>/dev/null || return 1
    _NFTBAN_PROGRESS_T0=$SECONDS
    # All its files are closed or its own: a caller that captures the output does not wait for it.
    (
        trap - ERR EXIT; set +e
        n=0
        while sleep 1; do
            kill -0 "$owner" 2>/dev/null || exit 0
            n=$(( n + 1 ))
            (( n < 2 )) || printf '\r\033[K  Working: %s, %d s. Please wait (Ctrl+C stops it).' "$what" "$n" >> "$tty"
        done
    ) </dev/null >/dev/null 2>&1 &
    _NFTBAN_PROGRESS_PID=$!
    return 0
}

nftban_progress_end() {
    [[ -n "$_NFTBAN_PROGRESS_PID" ]] || return 0
    kill "$_NFTBAN_PROGRESS_PID" 2>/dev/null || true
    wait "$_NFTBAN_PROGRESS_PID" 2>/dev/null || true
    _NFTBAN_PROGRESS_PID=""
    (( SECONDS - _NFTBAN_PROGRESS_T0 < 2 )) || printf '\r\033[K' 2>/dev/null >> "${NFTBAN_PROGRESS_TTY:-/dev/tty}" || true
}

# Simple progress bar for operations with known count
# Usage: nftban_progress_bar 50 100 "Processing feeds"
nftban_progress_bar() {
    local current="${1:-0}"
    local total="${2:-100}"
    local message="${3:-Progress}"
    local width=40

    [[ ! -t 1 ]] && return 0
    [[ $total -eq 0 ]] && total=1

    local percent
    percent=$((current * 100 / total))
    local filled
    filled=$((current * width / total))
    local empty
    empty=$((width - filled))

    printf "\r${NFTBAN_COLOR_CYAN}%s${NFTBAN_COLOR_RESET} [" "$message"
    printf "%${filled}s" | tr ' ' '█'
    printf "%${empty}s" | tr ' ' '░'
    printf "] %3d%%" "$percent"

    # Newline when complete
    [[ $current -ge $total ]] && echo ""
}

export -f nftban_progress_start
export -f nftban_progress_end
export -f nftban_progress_bar

# Compare two semantic versions (X.Y.Z)
# Returns: 0 if equal, 1 if v1 < v2, 2 if v1 > v2
nftban_version_compare() {
    local v1="$1" v2="$2"

    # Remove 'v' prefix if present
    v1="${v1#v}"
    v2="${v2#v}"

    # Split versions into components
    IFS='.' read -r v1_major v1_minor v1_patch <<< "$v1"
    IFS='.' read -r v2_major v2_minor v2_patch <<< "$v2"

    # Default to 0 if empty
    v1_major="${v1_major:-0}"
    v1_minor="${v1_minor:-0}"
    v1_patch="${v1_patch:-0}"
    v2_major="${v2_major:-0}"
    v2_minor="${v2_minor:-0}"
    v2_patch="${v2_patch:-0}"

    # Compare major
    if [[ $v1_major -lt $v2_major ]]; then
        return 1
    elif [[ $v1_major -gt $v2_major ]]; then
        return 2
    fi

    # Compare minor
    if [[ $v1_minor -lt $v2_minor ]]; then
        return 1
    elif [[ $v1_minor -gt $v2_minor ]]; then
        return 2
    fi

    # Compare patch
    if [[ $v1_patch -lt $v2_patch ]]; then
        return 1
    elif [[ $v1_patch -gt $v2_patch ]]; then
        return 2
    fi

    # Equal
    return 0
}

# =============================================================================
# MAIN OUTPUT FUNCTION - nftban_output
# =============================================================================
# This is the core output function used throughout the codebase
# Usage: nftban_output <type> <message>
# Types: info, success, error, warning, header, debug
#
# Errors and warnings are also logged to journald via logger -t nftban
#
# BUG-008 fix: Uses NFTBAN_COLOR_* variables instead of hardcoded ANSI codes.
# When NFTBAN_COLOR is false (e.g., output redirected to file), these variables
# are empty strings, preventing ANSI escape codes from appearing in log files.
#
nftban_output() {
    local type="${1:-info}"
    local message="${2:-}"
    local prefix=""
    local color_code=""

    # Log errors and warnings to journald (BUG-003 fix)
    case "$type" in
        error)
            logger -t nftban -p user.err "[ERROR] ${message}" 2>/dev/null || true
            ;;
        warning)
            logger -t nftban -p user.warning "[WARN] ${message}" 2>/dev/null || true
            ;;
    esac

    # Determine prefix based on type
    # BUG-008: Use NFTBAN_COLOR_* variables (empty when colors disabled)
    case "$type" in
        error)   prefix="[ERROR]"; color_code="${NFTBAN_COLOR_RED}" ;;
        warning) prefix="[WARN]";  color_code="${NFTBAN_COLOR_YELLOW}" ;;
        success) prefix="[OK]";    color_code="${NFTBAN_COLOR_GREEN}" ;;
        info)    prefix="[INFO]";  color_code="${NFTBAN_COLOR_BLUE:-${NFTBAN_COLOR_CYAN}}" ;;
        header)  prefix="==>";     color_code="${NFTBAN_COLOR_BOLD}${NFTBAN_COLOR_CYAN}" ;;
        debug)   prefix="[DEBUG]"; color_code="${NFTBAN_COLOR_GRAY}" ;;
        *)       prefix="[$type]"; color_code="" ;;
    esac

    # Output with or without colors (NFTBAN_COLOR_* are empty strings when disabled)
    echo -e "${color_code}${prefix}${NFTBAN_COLOR_RESET} ${message}"
}

# Export function for subshells
export -f nftban_output 2>/dev/null || true

# =============================================================================
# SHARED LABEL / COLUMN CONVENTION (v1.153 CMD-CONSIST)
# =============================================================================
# One key/value line convention for the report-style commands (status,
# health, stats, firewall, timers). Pre-v1.153 each section hand-rolled its
# own `printf "  %-20s %s\n"` with hand-typed dot runs of varying width,
# which drifted across commands. nftban_kv centralizes that single format so
# the label column lines up everywhere.
#
# Behavior is purely cosmetic — it formats a label + value. No data is
# computed or changed. The label is right-padded to NFTBAN_KV_WIDTH (default
# 20) using '.' leaders, matching the historical dot-leader look, then the
# value follows after one space.
#
# Usage: nftban_kv "Label" "value"
#        nftban_kv "Label" "value" 24      # custom label width
# Output (stdout): "  Label............... value"
NFTBAN_KV_WIDTH="${NFTBAN_KV_WIDTH:-20}"
nftban_kv() {
    local label="${1:-}"
    local value="${2:-}"
    local width="${3:-$NFTBAN_KV_WIDTH}"
    # Build a dot-leader label padded to width, matching the historical
    # "Label.............." look used across the status sections. Only the
    # TRAILING padding is converted to dots — internal spaces in multi-word
    # labels ("Firewall authority") are preserved.
    local pad_len=$(( width - ${#label} ))
    (( pad_len < 1 )) && pad_len=1
    local dots
    dots=$(printf '%*s' "$pad_len" '')
    dots="${dots// /.}"
    printf "  %s%s %s\n" "$label" "$dots" "$value"
}
export -f nftban_kv 2>/dev/null || true

# =============================================================================
# SHARED VALIDATOR FINDINGS RENDERER (v1.198 R1b-1)
# =============================================================================
# Renders the human findings block for report-style surfaces from the Go
# validator's --json output. Extracted verbatim from the V127 UX-1 item 1.2
# block in cmd_health.sh::nftban_health_cmd_truth so the classification lives
# in one place (and the R1b-2 operator-readiness summary can reuse it). Pure
# presentation — consumes only already-emitted fields (.findings[].severity /
# .code / .message); no new validator field, no schema change, daemon
# byte-identical.
#
# Behavior (unchanged from the inline original):
#   - Default (verbose=false): show only non-INFO findings; if INFO findings
#     exist, append a footer with the hidden count + "use --verbose to show".
#   - verbose=true: show ALL findings regardless of severity (no footer).
#   - Zero visible: "Findings: none" (+ hidden-INFO footer if any INFO exist).
#   - v1.242 (UPDATE-15): a source the operator acknowledged (LOGINMON_SOURCE_ACK) has no logs
#     and is not resolved, so its INFO finding is never hidden: without --verbose it is listed
#     under "Acknowledged" and is not part of the hidden count.
# Emits a leading blank line, matching the original block's placement.
#
# Usage: nftban_render_findings "<validator_json>" [verbose]   # verbose: true|false (default false)
# JSON-mode callers MUST NOT use this (the --json path passes the validator
# output through unfiltered upstream; this renderer is text-mode only).
nftban_render_findings() {
    local _json="${1:-}"
    local _verbose="${2:-false}"
    local total_count info_count visible_count acked=""
    total_count=$(echo "$_json" | jq '.findings | length' 2>/dev/null || echo "0")
    info_count=$(echo "$_json" | jq '[.findings[] | select(.severity == "info" or .severity == "INFO")] | length' 2>/dev/null || echo "0")
    if [[ "$_verbose" == "true" ]]; then
        visible_count="$total_count"
    else
        visible_count=$((total_count - info_count))
        acked=$(echo "$_json" | jq -r '.findings[] | select((.severity | ascii_downcase) == "info" and (.message | contains("operator-acked"))) | "    [ACK] \(.code): \(.message | gsub("\n"; " "))"' 2>/dev/null) || acked=""
        # One line per finding; the message has no newline of its own.
        if [[ -n "$acked" ]]; then local -a _ack_lines=(); mapfile -t _ack_lines <<<"$acked"; info_count=$((info_count - ${#_ack_lines[@]})); fi
    fi

    echo ""
    if [[ "$visible_count" -gt 0 ]]; then
        echo "  Findings ($visible_count):"
        if [[ "$_verbose" == "true" ]]; then
            echo "$_json" | jq -r '.findings[] | "    [\(.severity | ascii_upcase)] \(.code): \(.message)"' 2>/dev/null | nftban_plain_findings
        else
            echo "$_json" | jq -r '.findings[] | select(.severity != "info" and .severity != "INFO") | "    [\(.severity | ascii_upcase)] \(.code): \(.message)"' 2>/dev/null | nftban_plain_findings
        fi
        if [[ "$_verbose" != "true" && "$info_count" -gt 0 ]]; then
            echo "    (${info_count} INFO finding(s) hidden — use --verbose to show)"
        fi
    else
        if [[ "$info_count" -gt 0 ]]; then
            echo "  Findings: none (${info_count} INFO finding(s) hidden — use --verbose to show)"
        else
            echo "  Findings: none"
        fi
    fi
    [[ -z "$acked" ]] || printf '  Acknowledged by the operator, not resolved:\n%s\n' "$acked"
}
export -f nftban_render_findings 2>/dev/null || true

# =============================================================================
# INSTALL-TRANSACTION TRUTH (v1.230.0 P0 operator-surface truth)
# =============================================================================
# ⛔ POSITIVE ASSERTION — NOT A FAILURE LIST.
#
#     WRONG    state is not the one failure I know      -> therefore healthy
#     CORRECT  state == COMMITTED and the writer's own
#              COMMITTED invariants hold                -> therefore committed
#
# An install/upgrade transaction may be reported as successful IF AND ONLY IF
# the machine-written state file says INSTALL_STATE=COMMITTED. EVERY other value
# is NOT COMMITTED: today's DEGRADED / FAILED_* / RESTORE_* / UNINSTALL_*
# literals; the intermediate FILES_INSTALLED / DETECT_COMPLETE /
# PREPARE_COMPLETE / SWITCH_COMPLETE / SERVICES_COMPLETE literals a killed
# installer leaves behind; the post-install verdict literals (INSTALL_FAILED,
# INSTALL_DEGRADED, …); and ANY literal a future Go release introduces.
#
# WHY THIS SHAPE. Both pre-v1.230.0 operator surfaces tested for ONE known
# failure and treated the entire remaining state space as healthy:
#
#   core/nftban_output.sh   [[ "$_install_state" == "DEGRADED" ]]   (one literal)
#   cli/cmd_update.sh       case … FAILED_*|FAILED)                 (one prefix)
#
# A production host carrying INSTALL_STATE=FAILED_REBUILD printed
# "Upgrade readiness: PASS / Action needed: NONE / Findings: none" from the
# first, and a literal not prefixed FAILED_ reached the second's `*)` arm, which
# logged "falling back to legacy green verdict", wrote update history as
# "success" and DELETED state/update_failed. A LONGER FAILURE LIST REPRODUCES
# BOTH ONE RELEASE LATER. Only the positive assertion survives a new literal.
#
# Prior art copied from in-tree: cli/cmd_update_detection.sh:160-167
# _probe_install_state_committed_update_authority() — positively asserts
# state == COMMITTED && authority == UPDATE and returns 1 on an unreadable file
# rather than assuming fine.
#
# Field authority:
#   internal/installer/state/machine.go:24-178   the InstallState literals
#   internal/installer/state/file.go:243-300     the writer (field set + order)
#   internal/installer/state/file.go:176-240     Transition() + applyTerminalHygiene:
#       on COMMITTED the writer CLEARS FailureReason. A file that says COMMITTED
#       *and* carries a non-empty FAILURE_REASON therefore cannot have come from
#       the writer — it is contradictory, and contradictory is never success.
#
# ⛔ SCHEMA_VERSION is deliberately NOT read or written here. It is empty on
#    production hosts and belongs to the contract owner.
# =============================================================================

# The exact operator recovery command for an incomplete transaction.
NFTBAN_INSTALL_REPAIR_CMD="/usr/lib/nftban/bin/nftban-installer --repair"

# ⛔ WORDING ONLY — THIS LIST IS NEVER THE VERDICT.
# It exists so the operator text can distinguish "a failure state this build
# recognises" from "a state literal this build has never heard of". A literal
# missing from this list changes the SENTENCE, never the decision: an unknown
# literal is already not COMMITTED and is therefore already not a success.
# Superset of internal/installer/state/machine.go's enum (asserted repo-static
# by the regression suite) plus the post-install verdict literals from
# internal/installer/postinstall/verify.go:70-95 that appear as terminal tokens.
NFTBAN_INSTALL_STATE_KNOWN_LITERALS="\
COMMITTED DEGRADED DETECT_COMPLETE FAILED_AUTHORITY_ABORT FAILED_CONFIG_INVALID FAILED_NO_FIREWALL \
FAILED_PREFLIGHT_DISK_SPACE FAILED_REBUILD FAILED_RENDER FAILED_SSH_UNKNOWN \
FAILED_TAKEOVER FILES_INSTALLED PREPARE_COMPLETE RESTORE_DECIDED \
REBUILD_REFUSED_BUSY REBUILD_NOT_EXECUTED APPLIED_UNVERIFIED \
RESTORE_DEGRADED RESTORE_EXECUTED RESTORE_FAILED_EXECUTION \
RESTORE_FAILED_VERIFICATION RESTORE_INTENT_REQUIRED RESTORE_REFUSED \
SERVICES_COMPLETE SWITCH_COMPLETE UNINSTALL_FAILED_RELEASE UNINSTALL_PLANNING \
UNINSTALL_RELEASED CURRENT_COMMITTED STALE_STATE VERSION_MISMATCH \
INSTALL_FAILED INSTALL_DEGRADED MISSING_STATE INVALID_STATE \
DRY_RUN_NOT_APPLIED STATE_READ_ERROR INVALID_INVOCATION"

# -----------------------------------------------------------------------------
# nftban_install_state_is_committed <state-literal>
#
# THE verdict predicate. rc=0 iff the supplied literal is exactly COMMITTED —
# the one InstallState that means "this transaction committed"
# (internal/installer/state/machine.go:30 StateCommitted).
#
# The literal is written inline and NOT read from a variable on purpose: the
# verdict must not be reconfigurable by anything a caller can set.
# Safe under `set -u` with no argument (an absent argument is not COMMITTED).
# -----------------------------------------------------------------------------
nftban_install_state_is_committed() {
    [[ "${1-}" == "COMMITTED" ]]
}
export -f nftban_install_state_is_committed 2>/dev/null || true

# -----------------------------------------------------------------------------
# nftban_install_state_is_known_literal <state-literal>
# ⛔ WORDING ONLY. See NFTBAN_INSTALL_STATE_KNOWN_LITERALS above. Never call
#    this to decide PASS/FAIL.
# -----------------------------------------------------------------------------
nftban_install_state_is_known_literal() {
    local _s="${1-}"
    [[ -n "$_s" ]] || return 1
    [[ " ${NFTBAN_INSTALL_STATE_KNOWN_LITERALS} " == *" ${_s} "* ]]
}
export -f nftban_install_state_is_known_literal 2>/dev/null || true

# -----------------------------------------------------------------------------
# nftban_install_state_field <state-file> <KEY>
#
# Echoes the value of KEY= from the machine-written state file. rc=1 (and no
# output) when the file is absent or unreadable — an unreadable file is NEVER
# reported as an empty/benign value. rc=0 with empty output means the file was
# readable and the key was absent or empty; the caller decides what that means.
# No `grep -q` and no pipe into a short-reading consumer: under
# `set -o pipefail` that is a SIGPIPE race.
# -----------------------------------------------------------------------------
nftban_install_state_field() {
    local _f="${1-}" _k="${2-}" _line=""
    [[ -n "$_f" && -n "$_k" && -r "$_f" ]] || return 1
    _line=$(grep -m1 -- "^${_k}=" "$_f" 2>/dev/null) || _line=""
    printf '%s' "${_line#*=}"
    return 0
}
export -f nftban_install_state_field 2>/dev/null || true

# -----------------------------------------------------------------------------
# nftban_install_state_classify <state-file>
#
# Echoes exactly one class token. This is the single adjudication point every
# operator surface consumes.
#
#   COMMITTED       INSTALL_STATE=COMMITTED and the writer's COMMITTED
#                   invariants hold.                        -> may report success
#   NOT_COMMITTED   a readable state file whose INSTALL_STATE is any other
#                   literal — recognised or not.            -> never success
#   CONTRADICTORY   INSTALL_STATE=COMMITTED beside a field the writer clears on
#                   COMMITTED (non-empty FAILURE_REASON).   -> never success
#   INDETERMINATE   no readable state file, or no INSTALL_STATE key in it. The
#                   outcome of the last transaction cannot be established. This
#                   is NOT "failed" and NOT "fine".         -> never success
#
# A single token is returned rather than a packed record precisely so no
# delimiter can ever be injected by FAILURE_REASON; callers read the individual
# fields with nftban_install_state_field.
# -----------------------------------------------------------------------------
nftban_install_state_classify() {
    local _f="${1-}" _state="" _reason=""
    if [[ -z "$_f" || ! -r "$_f" ]]; then
        printf 'INDETERMINATE'
        return 0
    fi
    _state=$(nftban_install_state_field "$_f" "INSTALL_STATE") || _state=""
    if [[ -z "$_state" ]]; then
        printf 'INDETERMINATE'
        return 0
    fi
    if nftban_install_state_is_committed "$_state"; then
        _reason=$(nftban_install_state_field "$_f" "FAILURE_REASON") || _reason=""
        if [[ -n "$_reason" ]]; then
            printf 'CONTRADICTORY'
            return 0
        fi
        printf 'COMMITTED'
        return 0
    fi
    printf 'NOT_COMMITTED'
    return 0
}
export -f nftban_install_state_classify 2>/dev/null || true

# -----------------------------------------------------------------------------
# nftban_install_recovery_class <state-file>
#
# Echoes the RECOVERY_CLASS the INSTALLER persisted for the recorded state
# (internal/installer/state/recovery.go PersistedRecoveryClass, written by
# state/file.go WriteAtomic): REPAIR | RETRY_FULL_TRANSACTION | NONE, or
# UNRECORDED when the file predates v1.234.0 or is unreadable.
#
# ⛔ v1.234.0 BUG-INSTALL-GUIDANCE-CONTRADICTS-DO-NOT-USE-REPAIR. This file used to
#    print a hardcoded `nftban-installer --repair` for EVERY non-committed state,
#    while the installer printed "Do NOT use --repair" for FAILED_REBUILD. The class
#    is never re-derived here from INSTALL_STATE — that would be a second table.
# -----------------------------------------------------------------------------
nftban_install_recovery_class() {
    local _f="${1-}" _c=""
    _c=$(nftban_install_state_field "$_f" "RECOVERY_CLASS") || _c=""
    case "$_c" in
        REPAIR|RETRY_FULL_TRANSACTION|NONE) printf '%s' "$_c" ;;
        *) printf 'UNRECORDED' ;;
    esac
    return 0
}
export -f nftban_install_recovery_class 2>/dev/null || true

# nftban_install_recovery_instruction <state-file>
# One operator line for the recorded RECOVERY_CLASS. UNRECORDED never falls back
# to --repair: a surface that cannot name the installer's answer points at it.
nftban_install_recovery_instruction() {
    # v1.242 (owner 2026-12-29): refused beside another firewall. 'nftban enable' looks again and records it.
    if [[ "$(nftban_install_state_field "${1-}" "INSTALL_STATE")" == FAILED_AUTHORITY_ABORT ]]; then
        nftban_authority_way_out refused; return 0
    fi
    case "$(nftban_install_recovery_class "${1-}")" in
        REPAIR)
            printf '%s' "$NFTBAN_INSTALL_REPAIR_CMD" ;;
        RETRY_FULL_TRANSACTION)
            printf '%s' "re-run the full NFTBan package transaction (RECOVERY_CLASS=RETRY_FULL_TRANSACTION): reinstall or upgrade the nftban package with your package manager, e.g. 'dnf reinstall <pkg>' or 'apt-get install --reinstall <pkg>'. Do NOT use --repair for this state." ;;
        NONE)
            printf '%s' "none needed (the recorded transaction is COMMITTED)" ;;
        *)
            printf '%s' "not recorded in this state file (written before v1.234.0); follow the RECOVERY_CLASS line in /var/log/nftban/installer.log" ;;
    esac
    return 0
}
export -f nftban_install_recovery_instruction 2>/dev/null || true

# nftban_fw_guide_load: the facts and texts about other firewalls and fail2ban
# (lib/firewall_conflict_guide.sh). rc 1 = not available: then nothing is claimed about a conflict.
nftban_fw_guide_load() {
    declare -F nftban_fw_conflicts >/dev/null 2>&1 \
        || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/firewall_conflict_guide.sh" 2>/dev/null || true
    declare -F nftban_fw_conflicts >/dev/null 2>&1
}
export -f nftban_fw_guide_load 2>/dev/null || true

# nftban_authority_way_out [REASON]: the one way out when NFTBan may not write, so that no screen names two
# (v1.242, QA3-080). REASON is the one of nftban_firewall_authority: a choice of the administrator has its own
# way back. For an install or upgrade that did not finish it is the way that the installer recorded, and
# without a record the repair.
nftban_authority_way_out() {
    case "${1:-}" in
        disabled)         printf 'nftban enable'; return 0 ;;
        refused|no-authority-grant) printf 'solve the conflict (see: nftban health conflicts), then as root: nftban enable'; return 0 ;;
        released)         printf 'this host was given back by a restore or an uninstall; what to do is printed by: nftban enable. See also /var/log/nftban/installer.log'; return 0 ;;
        emergency-bypass) printf 'reboot without the kernel parameter nftban=disabled'; return 0 ;;
        switch-unusable)  printf 'correct NFTBAN_ENABLED in conf.d/services.conf(.local)'; return 0 ;;
    esac
    local f="${NFTBAN_STATE_DIR:-${NFTBAN_DATA_DIR:-/var/lib/nftban}/state}/install_state" c=REPAIR
    [[ ! -e "$f" ]] || c=$(nftban_install_recovery_class "$f")
    case "$c" in
        REPAIR|NONE) printf 'as root: %s' "$NFTBAN_INSTALL_REPAIR_CMD" ;;
        *)           nftban_install_recovery_instruction "$f" ;;
    esac
}
export -f nftban_authority_way_out 2>/dev/null || true

# -----------------------------------------------------------------------------
# nftban_render_install_transaction_truth <state-file> [enforcement-line]
#
# The operator block for an install/upgrade transaction. Renders NOTHING and
# returns 0 when the transaction is COMMITTED (a committed transaction needs no
# operator text); renders the full block otherwise.
#
# ⛔ TRANSACTION TRUTH AND ENFORCEMENT TRUTH ARE PRINTED AS SEPARATE LINES.
#    They genuinely differ — a host can be enforcing correctly while its last
#    upgrade never completed — and conflating them IS the original defect. The
#    caller supplies its own enforcement sentence; when it supplies none this
#    block says where enforcement is reported instead of guessing.
#
# Returns 0 when COMMITTED, 1 otherwise, so a caller can gate on it.
# -----------------------------------------------------------------------------
nftban_render_install_transaction_truth() {
    local _f="${1-}" _enf="${2-}"
    local _class _state _ts _reason _phase _ver
    _class=$(nftban_install_state_classify "$_f")
    [[ "$_class" == "COMMITTED" ]] && return 0

    _state=$(nftban_install_state_field "$_f" "INSTALL_STATE") || _state=""
    _ts=$(nftban_install_state_field "$_f" "INSTALL_TIMESTAMP") || _ts=""
    _reason=$(nftban_install_state_field "$_f" "FAILURE_REASON") || _reason=""
    _phase=$(nftban_install_state_field "$_f" "PHASE_REACHED") || _phase=""
    _ver=$(nftban_install_state_field "$_f" "INSTALL_VERSION") || _ver=""

    local _state_display="$_state"
    [[ -z "$_state_display" ]] && _state_display="UNKNOWN"
    if [[ -n "$_state" ]] && ! nftban_install_state_is_known_literal "$_state"; then
        _state_display="${_state} (UNKNOWN STATE — not a literal this build recognises)"
    fi

    local _when="recorded time unknown"
    [[ -n "$_ts" ]] && _when="recorded ${_ts}"
    [[ -n "$_phase" ]] && _when="${_when}, last phase ${_phase}"
    [[ -n "$_ver" ]] && _when="${_when}, version ${_ver}"

    local _status_line _cause_line
    case "$_class" in
        CONTRADICTORY)
            _status_line="NOT COMMITTED — the state file says COMMITTED but also records a failure reason; the installer never writes that combination"
            _cause_line="contradictory state file: ${_reason}"
            ;;
        INDETERMINATE)
            _status_line="INDETERMINATE — the outcome of the last install/upgrade cannot be established (this is not a pass)"
            _cause_line="no readable INSTALL_STATE at ${_f:-<no path supplied>}"
            ;;
        *)
            # v1.232.2: APPLIED_UNVERIFIED classifies as NOT_COMMITTED — correctly —
            # but "did not complete" is FALSE about it. The mutation applied and the
            # validator passed; what is missing is the convergence verdict. Stating
            # the generic sentence here would send an operator to look for a failure
            # that did not occur.
            if [[ "$_state" == "APPLIED_UNVERIFIED" ]]; then
                local _conv
                _conv=$(nftban_install_state_field "$_f" "CONVERGENCE_VERIFIED") || _conv=""
                [[ -n "$_conv" ]] || _conv="(absent)"
                _status_line="APPLIED, NOT CERTIFIED — the mutation applied and the validator passed; this transaction never evaluated convergence"
                _cause_line="CONVERGENCE_VERIFIED=${_conv}; no current-run boot projection was rendered on this path"
            else
                _status_line="NOT COMMITTED — this install/upgrade transaction did not complete"
                if [[ -n "$_reason" ]]; then
                    _cause_line="$_reason"
                elif [[ -n "$_phase" ]]; then
                    _cause_line="no FAILURE_REASON recorded; the transaction stopped at phase ${_phase}"
                else
                    _cause_line="no FAILURE_REASON recorded in the state file"
                fi
            fi
            ;;
    esac

    local _enf_line="$_enf"
    if [[ -z "$_enf_line" ]]; then
        _enf_line="reported separately by 'nftban health' — kernel enforcement is NOT evidence that this transaction completed"
    fi

    echo ""
    echo "  Install transaction"
    echo "  ─────────────────────────────────────────"
    printf "  %-20s %s\n" "Transaction state:" "$_state_display"
    printf "  %-20s %s\n" "Recorded:" "$_when"
    printf "  %-20s %s\n" "Transaction status:" "$_status_line"
    printf "  %-20s %s\n" "Enforcement:" "$_enf_line"
    printf "  %-20s %s\n" "Cause:" "$_cause_line"
    printf "  %-20s %s\n" "Recovery:" "$(nftban_install_recovery_instruction "$_f")"
    printf "  %-20s %s\n" "Reboot:" "NOT NEUTRAL while the transaction is incomplete — services, firewall render and enabled units are only guaranteed by a committed transaction. Recover before rebooting."
    return 1
}
export -f nftban_render_install_transaction_truth 2>/dev/null || true

# =============================================================================
# OPERATOR-READINESS SUMMARY (v1.198 R1b-2)
# =============================================================================
# A concise top-level operator verdict computed ENTIRELY shell-side from the
# Go validator's already-emitted fields (.status, .findings[].severity) plus
# optional shell-side inputs (install_state, validator/health rc). It answers
# the three questions an operator actually has — "is it working / is the
# upgrade OK / must I act now" — that the raw four-axis/IDLE/DEGRADED output
# leaves ambiguous (HEALTH-UX-OPERATOR-READINESS-SUMMARY).
#
# It adds NO validator JSON field, NO schema change, NO Go change (daemon
# byte-identical) and is text-mode only (the --json path renders nothing here).
# Actionable detail reuses the R1b-1 nftban_render_findings helper.
#
# Decision table (driven by existing fields):
#   Operational      : YES if status in {protected,idle,degraded}; else NO. LIMITED when the
#                      finding FW-NO-AUTHORITY is there (new bans are refused, v1.242).
#   Upgrade readiness : FAIL if  not-operational  OR status==degraded
#                              OR max-severity in {error,critical}
#                              OR the install transaction is NOT COMMITTED
#                              OR rc>=2;
#                       INDETERMINATE if the install transaction cannot be
#                              established (and nothing above forced FAIL);
#                       PASS_WITH_WARN if max-severity==warn;  else PASS.
#   Action needed    : FAIL / VERIFY / WARN / NONE mirroring readiness.
#   IDLE is explained inline; the ban claim comes from the kernel ban sets
#   (v1.241, see the op_line block below), never from the status word alone.
#
# v1.230.0 P0-D1 (RELEASE BLOCKER). Argument 2 used to be tested with a SINGLE
# exact literal — [[ "$_install_state" == "DEGRADED" ]] — against an open-ended
# state space. Production host dns1 carried INSTALL_STATE=FAILED_REBUILD and
# this function printed "Upgrade readiness: PASS / Action needed: NONE /
# Findings: none": every FAILED_* literal, every intermediate literal a killed
# installer leaves behind, and every literal a future release adds fell through
# to PASS. FAIL-OPEN — the error always read reassuring. It is now a POSITIVE
# ASSERTION against COMMITTED (nftban_install_state_is_committed); see the
# INSTALL-TRANSACTION TRUTH block above for why a longer failure list is not a
# fix.
#
# Argument 2 accepts EITHER a class token from nftban_install_state_classify
# (COMMITTED / NOT_COMMITTED / CONTRADICTORY / INDETERMINATE) OR a raw
# INSTALL_STATE literal; only COMMITTED permits PASS in either spelling. Empty
# means the CALLER SUPPLIED NO INSTALL-STATE INPUT AT ALL (this function then
# says nothing about the transaction) — it is not "the file said fine". Callers
# that have a state file MUST pass the classify token so an unreadable file
# reaches INDETERMINATE rather than silence.
#
# Usage: nftban_render_operator_readiness "<validator_json>" [install_state_or_class] [rc]
#            [fth_sev] [comms_sev] [module_sev] [module_name] [module_detail_cmd]
nftban_render_operator_readiness() {
    local _json="${1:-}"
    local _install_state="${2:-}"
    local _rc="${3:-0}"

    local status max_sev
    status=$(echo "$_json" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")
    [[ -z "$status" || "$status" == "null" ]] && status="unknown"
    # Highest finding severity present (critical>error>warn>info>none).
    max_sev=$(echo "$_json" | jq -r '
        [.findings[]?.severity // empty | ascii_downcase] as $s
        | if   ($s|index("critical")) then "critical"
          elif ($s|index("error"))    then "error"
          elif ($s|index("warn"))     then "warn"
          elif ($s|index("info"))     then "info"
          else "none" end' 2>/dev/null || echo "none")
    [[ -z "$max_sev" || "$max_sev" == "null" ]] && max_sev="none"

    local operational readiness action
    case "$status" in
        protected|idle|converging|degraded) operational="YES" ;;  # v1.241 D3: converging = exit 0
        *)                       operational="NO" ;;
    esac

    local _rc_fail=0
    [[ "$_rc" =~ ^[0-9]+$ ]] && (( _rc >= 2 )) && _rc_fail=1

    # v1.242 HEALTH-NO-ROOT-READINESS: "unknown" without root means that this account could not read
    # the firewall. Nothing was found broken, so it is UNKNOWN (rc and the critical finding are the
    # same fact). As root "unknown" stays a FAIL: root can read a working firewall.
    local _no_read=0
    if [[ "$status" == "unknown" && $EUID -ne 0 ]]; then
        _no_read=1; operational="UNKNOWN"; _rc_fail=0
    fi

    # v1.230.0 P0-D1: POSITIVE ASSERTION on the install transaction.
    #   ""            -> NOT_SUPPLIED, this function adjudicates nothing here
    #   COMMITTED     -> committed (identical as a class token and as a literal)
    #   INDETERMINATE -> outcome unknown; never PASS, never asserted FAIL
    #   anything else -> NOT COMMITTED; never PASS
    # The final branch is what makes a state literal that does not exist yet
    # (or a NOT_COMMITTED / CONTRADICTORY class token) safe by construction.
    local _istate_verdict="NOT_SUPPLIED"
    if [[ -n "$_install_state" ]]; then
        if nftban_install_state_is_committed "$_install_state"; then
            _istate_verdict="COMMITTED"
        elif [[ "$_install_state" == "INDETERMINATE" ]]; then
            _istate_verdict="INDETERMINATE"
        else
            _istate_verdict="NOT_COMMITTED"
        fi
    fi

    if [[ "$operational" == "NO" || "$status" == "degraded" \
          || "$max_sev" == "error" || "$max_sev" == "critical" \
          || "$_istate_verdict" == "NOT_COMMITTED" || "$_rc_fail" -eq 1 ]]; then
        readiness="FAIL"
    elif [[ "$_istate_verdict" == "INDETERMINATE" ]]; then
        readiness="INDETERMINATE"
    elif [[ "$max_sev" == "warn" ]]; then
        readiness="PASS_WITH_WARN"
    else
        readiness="PASS"
    fi
    [[ "$_no_read" -eq 1 && "$readiness" != "FAIL" ]] && readiness="UNKNOWN"

    # v1.198.2 PR-B (BUG-HEALTH-VERDICT-IGNORES-FW-TRANSITION-CRITICAL): an
    # unresolved CRITICAL/ERROR firewall-transition alarm MUST flag operator
    # readiness even when the runtime validator status is protected/idle — the
    # headline must never read clean (PASS/NONE) while a CRITICAL transition
    # finding is printed. $4 is the fth_eval_health severity code (3=CRITICAL,
    # 2=ERROR, 1=WARN, 0=OK, ""=unknown/absent), passed by cmd_health. Only ever
    # RAISE the verdict (PASS -> PASS_WITH_WARN); never mask an existing FAIL.
    local _fth_sev="${4:-}" _fth_alarm=0
    if [[ "$_fth_sev" == "3" || "$_fth_sev" == "2" ]]; then
        _fth_alarm=1
        [[ "$readiness" == "PASS" ]] && readiness="PASS_WITH_WARN"
    fi

    # v1.218.1: 5th arg = communication component severity (0=CLEAN,1=WARN,2=ERROR). A degraded
    # comms state RAISES the verdict (PASS -> PASS_WITH_WARN) — never masks an existing FAIL, and
    # never forces FAIL (comms is advisory; A2b: offline/unconfigured mail is not a false critical).
    local _comms_sev="${5:-}" _comms_alarm=0
    if [[ "$_comms_sev" =~ ^[0-9]+$ ]] && (( _comms_sev >= 1 )); then
        _comms_alarm=1
        [[ "$readiness" == "PASS" ]] && readiness="PASS_WITH_WARN"
    fi

    # v1.241 UX-12: 6th arg = severity of a protection module the validator JSON does not
    # carry (0=OK, >=1 needs attention; today BotScan, from nftban_health_check_botscan),
    # 7th = its name, 8th = the command that shows the detail. RAISE-ONLY, like comms:
    # PASS -> PASS_WITH_WARN, so "Action needed" is never NONE beside a degraded module.
    # It never masks FAIL or INDETERMINATE and never forces FAIL.
    local _mod_sev="${6:-}" _mod_name="${7:-a protection module}" _mod_cmd="${8:-nftban health}" _mod_alarm=0
    if [[ "$_mod_sev" =~ ^[0-9]+$ ]] && (( _mod_sev >= 1 )); then
        _mod_alarm=1
        [[ "$readiness" == "PASS" ]] && readiness="PASS_WITH_WARN"
    fi

    # =========================================================================
    # OWNER RULING (v1.230.0) — KEEP INDETERMINATE. DO NOT COLLAPSE IT INTO FAIL.
    # =========================================================================
    # The evidence model here is THREE-VALUED, deliberately:
    #
    #   PASS           the evidence establishes that the requirement is met
    #   FAIL           the evidence positively establishes that the requirement
    #                  is VIOLATED
    #   INDETERMINATE  the system could NOT OBTAIN sufficient trustworthy
    #                  evidence to decide either way
    #
    # ⛔ INDETERMINATE IS NOT A SOFTER FAIL AND NOT A QUIETER PASS. Operationally
    #    both FAIL and INDETERMINATE stop — neither is success, and the action
    #    verdict below is non-NONE for both. For FORENSICS they are materially
    #    different: FAIL says "we looked and it is broken"; INDETERMINATE says
    #    "we could not look". Its action is VERIFY precisely because the operator's
    #    next move differs — obtain the evidence, rather than repair a known break.
    #
    # ⛔ WHY COLLAPSING IT IS THE SAME MISTAKE AS THE ONE THIS RELEASE JUST FIXED.
    #    v1.230.0 found REBUILD_EXIT_CODE and REBUILD_DURATION_MS being round-
    #    tripped through the install_state format while NEVER being populated by
    #    production code, so struct zero-values masqueraded as real measurements
    #    and produced fake one-second history records. That INVENTED evidence
    #    provenance. Collapsing INDETERMINATE into FAIL is the SAME semantic error
    #    in the opposite direction — it DESTROYS evidence-provenance information,
    #    asserting a finding the system never actually made.
    #
    #       A FIELD THAT IS NEVER WRITTEN IS NOT A DEFAULT.
    #       AN OUTCOME THAT WAS NEVER OBSERVED IS NOT A FAILURE.
    #
    # The producer of the INDETERMINATE class is nftban_install_state_classify
    # above (no readable state file, or no INSTALL_STATE key in it). The parallel
    # rc-level contract lives in _update_finalize_verdict (cli/cmd_update.sh),
    # where INDETERMINATE is rc=3 and stays distinct from the failure codes.
    # Pinned by cli/lib/nftban/tests/nftban_operator_readiness_r1b2_test.sh.
    case "$readiness" in
        FAIL)           action="FAIL" ;;
        INDETERMINATE|UNKNOWN) action="VERIFY" ;;
        PASS_WITH_WARN) action="WARN" ;;
        *)              action="NONE" ;;
    esac

    # v1.242: switched off by the administrator (finding VAL-INACTIVE-001 of the validator). Nothing is
    # broken; only a problem of the last installation is still something to do.
    local _switched_off=0
    if [[ "$_json" == *'"VAL-INACTIVE-001"'* ]]; then
        _switched_off=1
        if [[ "$_istate_verdict" == COMMITTED || "$_istate_verdict" == NOT_SUPPLIED ]] \
            && [[ "$max_sev" == info || "$max_sev" == none ]] \
            && (( _rc <= 2 && _fth_alarm == 0 && _mod_alarm == 0 )); then
            readiness="PASS"; action="NONE"
            (( _comms_alarm == 0 )) || { readiness="PASS_WITH_WARN"; action="WARN"; }
        fi
    fi

    local op_line="$operational"
    [[ "$_switched_off" -eq 0 ]] || op_line="NO: ${NFTBAN_OFF_TEXT}"
    # v1.241 UX-2 (BUG-HEALTH-IDLE-SAYS-NO-ACTIVE-BANS-WHILE-BAN-ENTRIES-EXIST): the
    # validator's IDLE means "all axes pass, no relevant traffic observed"; it says
    # nothing about bans. The text claimed "no active bans" on hosts holding ban
    # entries. The ban count now comes from the canonical reader (same set list as
    # `nftban status`); without a readable count no ban claim is made.
    if [[ "$status" == "idle" ]]; then
        local _idle_bans="UNKNOWN" _ib4 _ib6
        if declare -f nftban_nft_ban_entries >/dev/null 2>&1; then
            _ib4=$(nftban_nft_ban_entries ipv4); _ib6=$(nftban_nft_ban_entries ipv6)
            _idle_bans=$(nftban_count_sum "${_ib4##* }" "${_ib6##* }")
        fi
        case "$_idle_bans" in
            0)            op_line="YES (running, idle: no recent attack traffic; no active bans)" ;;
            ''|*[!0-9]*)  op_line="YES (running, idle: no recent attack traffic)" ;;
            *)            op_line="YES (running, idle: no recent attack traffic; ${_idle_bans} ban entries active)" ;;
        esac
    fi
    # v1.242 (QA3-083): the finding of cmd_health.sh; the loaded rules work, but no attacker is added.
    [[ "$_json" == *'"FW-NO-AUTHORITY"'* ]] && op_line="LIMITED (the loaded rules are kept and work; NEW BANS ARE NOT APPLIED)"
    # PR-B: qualify Operational so a transition alarm is visible on the verdict line.
    [[ "$_fth_alarm" -eq 1 ]] && op_line="${op_line} — unresolved firewall-transition alarm"

    echo ""
    echo "  Operator readiness"
    echo "  ─────────────────────────────────────────"
    printf "  %-20s %s\n" "Operational:" "$op_line"
    printf "  %-20s %s\n" "Upgrade readiness:" "$readiness"
    printf "  %-20s %s\n" "Action needed:" "$action"
    [[ "$_no_read" -eq 1 ]] && printf "  %-20s %s\n" "" "→ not checked: this account cannot read the firewall. The full check needs the operator group (nftban) or root."
    # v1.198.2 PR-C (D-V198-HEALTH-FINDINGS-DOUBLE-RENDER): the readiness block is
    # the VERDICT surface only — it no longer re-renders the per-finding detail
    # (that duplicated the canonical "Findings:" section in cmd_health). It now
    # emits a one-line pointer so the operator knows where the detail is.
    # v1.230.0 P0-D4: the verdict line must never stand alone when the install
    # transaction did not commit. Name the state, and point at the block that
    # carries the cause, the recovery command and the reboot warning.
    if [[ "$_istate_verdict" == "NOT_COMMITTED" ]]; then
        # Argument 2 may be a raw INSTALL_STATE literal or a class token. Name the
        # literal when we were given one; never echo a class token back as if it
        # were the recorded state (the block below always prints the literal).
        local _istate_named=""
        case "$_install_state" in
            NOT_COMMITTED|CONTRADICTORY) _istate_named="" ;;
            *)                           _istate_named="${_install_state} — " ;;
        esac
        printf "  %-20s %s\n" "" "→ install transaction: ${_istate_named}NOT COMMITTED; see 'Install transaction' below, line Recovery"
    elif [[ "$_istate_verdict" == "INDETERMINATE" ]]; then
        printf "  %-20s %s\n" "" "→ install transaction: INDETERMINATE — the last install/upgrade outcome cannot be established; see 'Install transaction' below, line Recovery"
    fi
    if [[ "$_fth_alarm" -eq 1 ]]; then
        # v1.241 UX-13d: the rebuild recreates the nftban tables (rules added to them outside
        # NFTBan are removed); name that consequence where the command is offered.
        printf "  %-20s %s\n" "" "→ firewall-transition alarm: see 'Firewall Transition' below (clear: nftban firewall rebuild — recreates the nftban tables; rules added to them outside NFTBan are removed)"
    fi
    if [[ "$_comms_alarm" -eq 1 ]]; then
        printf "  %-20s %s\n" "" "→ communication needs setup: see the Communication component below (fix: nftban mail setup <email>)"
    fi
    if [[ "$_mod_alarm" -eq 1 ]]; then
        printf "  %-20s %s\n" "" "→ ${_mod_name} needs attention: see its block below (details: ${_mod_cmd})"
    fi
    if [[ "$action" != "NONE" && ( "$max_sev" == "warn" || "$max_sev" == "error" || "$max_sev" == "critical" ) ]]; then
        printf "  %-20s %s\n" "" "→ see the Findings section below for the actionable item(s)"
    fi
}
export -f nftban_render_operator_readiness 2>/dev/null || true

# =============================================================================
# FOOTER - Debug & Module Info
# =============================================================================

# Auto-report module load (only if DEBUG_MODE is true)
# IMPORTANT: These values MUST match the meta: fields in the header above
#   - meta:name         → "nftban_output"
#   - meta:version      → "1.0.0"
#   - meta:header       → "Output & Banner Module"
#   - meta:type         → "core"
#   - meta:depends      → "tput,uname,hostname"
#
# This pattern should be followed by ALL modules:
#   nftban_module_loaded "<meta:name>" "<meta:version>" "<meta:header>" "<meta:type>" "<meta:depends>"
#
if [[ "${NFTBAN_DEBUG_MODE:-false}" == "true" ]]; then
    nftban_module_loaded "nftban_output" "1.0.0" "Output & Banner Module" "core" "tput,uname,hostname"
fi

# Guard: do not exit on source
# shellcheck disable=SC2317  # This is reachable when script is sourced
return 0 2>/dev/null || :
