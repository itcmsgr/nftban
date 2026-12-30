#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.82 - IP/Port Check + Firewall Stats
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_ip_and_stats"
# meta:type="core"
# meta:version="1.82.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="IP/port membership check and firewall statistics — extracted from nftban_validator.sh (B80-1 structural cleanup)"
# meta:inventory.files=""
# meta:inventory.binaries="nft,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================
# These functions were previously in nftban_validator.sh alongside the
# validate_structure() shim. They have no relationship to validation —
# they are query/reporting functions. Extracted as part of v1.82 structural
# cleanup to enable full deletion of nftban_validator.sh.
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${NFTBAN_IP_AND_STATS_LOADED:-}" ]] && return 0
readonly NFTBAN_IP_AND_STATS_LOADED=1

# =============================================================================
# KERNEL QUERY HELPER (used by check_ip_or_port + get_firewall_stats)
# =============================================================================

# nftban_count_argjson — render a possibly-UNKNOWN count as VALID JSON for
# `jq --argjson`. An unknown is JSON null, never the bare word UNKNOWN:
# `jq --argjson x UNKNOWN` is a hard parse error that kills the WHOLE emission,
# so one unreadable set would take the entire stats document with it.
nftban_count_argjson() {
    if nftban_count_is_known "${1-}"; then printf '%s' "$1"; else printf 'null'; fi
}

get_live_ruleset() {
    # Get live nftables ruleset as JSON
    # Returns: Full ruleset in JSON format
    local output
    output=$(nft -j list ruleset 2>&1)
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        # A15: reframe raw kernel permission errors to the polkit-aware contract
        # (mirror internal/validator/validator.go) — a direct `nft` read needs
        # CAP_NET_ADMIN; nftban-group operators are authorized via the
        # nftban-firewall-validate.service. Never leak "(you must be root)".
        output="${output//" (you must be root)"/}"
        if printf '%s' "$output" | grep -iE >/dev/null 'operation not permitted|permission denied'; then
            echo "{\"error\": \"Failed to get nftables ruleset (direct nft read requires CAP_NET_ADMIN; nftban-group operators are polkit-authorized via nftban-firewall-validate.service): ${output}\"}" >&2
        else
            echo "{\"error\": \"Failed to get nftables ruleset: ${output}\"}" >&2
        fi
        return 1
    fi
    echo "$output"
}

# =============================================================================
# STRUCTURE VALIDATION
# =============================================================================

validate_structure() {
    # =========================================================================
    # NOTE (v1.80, B80-1 — truth consolidation):
    # This function is now a THIN SHIM over the Go validator (nftban-validate).
    # It exists ONLY for backward compatibility with existing CLI callers:
    #   - cli/lib/nftban/cli/cmd_validate.sh:104  (nftban validate) — the SOLE
    #     runtime caller. cmd_firewall.sh no longer calls this shim (its
    #     validate path is self-contained — see cmd_firewall.sh:1061), so the
    #     PR-C C8 exit-code remap below has no cross-command impact.
    #
    # It MUST NOT contain independent validation logic (no jq on nftables JSON,
    # no nft list ruleset, no spec loading). The single source of truth is the
    # Go validator binary at ${NFTBAN_LIB_DIR}/bin/nftban-validate — see
    # internal/validator/validator.go and the v1.78.0 kernel truth alignment.
    #
    # Output contract (MUST match legacy shell format byte-for-byte for callers):
    #   JSON: {status:"OK"|"WARNING"|"ERROR", errors:[], warnings:[], info:[]}
    #   Text: "NFTBan Structure Validation" header + status + error/warning lists
    #   Exit (documented `nftban validate` contract — see cmd_validate.sh):
    #     0 OK/WARNING (PROTECTED/IDLE/CONVERGING) · 1 ERROR or Go status degraded (DEGRADED)
    #     2 Go status down (DOWN) · 3 validator binary missing/empty/crashed
    #
    # Full removal of this shell file (including the still-independent
    # check_ip_or_port and get_firewall_stats below) is v1.81 scope (B80-1).
    # =========================================================================
    #
    # Args: $1 = output_json (true/false)
    # Returns: 0 OK/WARNING · 1 ERROR/degraded · 2 down · 3 validator missing/crashed

    local output_json="${1:-false}"
    local validator_bin="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-validate"

    # Guardrail: the Go validator binary MUST exist. If it doesn't, we fail
    # closed with exit code 3 ("validator binary crashed or was unreachable"
    # per the documented `nftban validate` contract) — distinct from 2 (DOWN,
    # a real protection state) so a missing tool never masquerades as DOWN.
    # No independent fallback validation logic — that would re-create the exact
    # drift risk B80-1 is closing. (PR-C C8: was rc=2, collided with DOWN.)
    #
    # NOTE: this fail-closed path must work WITHOUT jq. We use printf with
    # hand-escaped JSON because jq itself may be missing (the jq-missing
    # fallback below handles the happy path; here we must report the error
    # even on a broken-environment host).
    if [[ ! -x "$validator_bin" ]]; then
        local missing_msg="CRITICAL: Go validator binary not found at $validator_bin — reinstall nftban package"
        if [[ "$output_json" == "true" ]]; then
            # Hand-build JSON without jq: escape backslashes then double-quotes.
            local _escaped
            _escaped=$(printf '%s' "$missing_msg" | sed 's/\\/\\\\/g; s/"/\\"/g')
            printf '{"status":"ERROR","errors":["%s"],"warnings":[],"info":[]}\n' "$_escaped"
        else
            echo "NFTBan Structure Validation"
            echo "============================"
            echo ""
            echo "Status: ERROR"
            echo ""
            echo "❌ ERRORS (1):"
            echo "  $missing_msg"
        fi
        return 3
    fi

    # Call the Go validator. Capture its exit code — we derive shell exit
    # from (a) Go status, (b) error-severity finding count, and (c) the
    # validator binary's own exit code. Any of those indicating failure
    # must propagate as non-zero.
    #
    # R-1 (issue #469): prior behaviour derived exit ONLY from jq-mapped
    # error count, so a Go `status: down` with no critical/error findings
    # (or an unexpected jq result) produced exit 0 — the "misleading
    # success" class this release is fixing.
    #
    # BASH GOTCHA: `if ! var=$(cmd); then rc=$?; fi` sets $?=0 inside the
    # then-block (assignment exit 0, not cmd exit). The `|| rc=$?` idiom
    # correctly captures cmd's exit code without firing the ERR trap.
    local go_output=""
    local go_rc=0
    go_output="$("$validator_bin" --json 2>/dev/null)" || go_rc=$?

    if [[ -z "$go_output" ]]; then
        local empty_msg="CRITICAL: Go validator returned empty output"
        if [[ "$output_json" == "true" ]]; then
            local _escaped
            _escaped=$(printf '%s' "$empty_msg" | sed 's/\\/\\\\/g; s/"/\\"/g')
            printf '{"status":"ERROR","errors":["%s"],"warnings":[],"info":[]}\n' "$_escaped"
        else
            echo "NFTBan Structure Validation"
            echo "============================"
            echo ""
            echo "Status: ERROR"
            echo ""
            echo "❌ ERRORS (1):"
            echo "  $empty_msg"
        fi
        # C8: validator ran but produced no output → unreachable/crashed (3),
        # not DEGRADED (1) — a tool failure, not a protection state.
        return 3
    fi

    # --- jq-missing fallback ---
    # When jq is not installed on this host (a broken-environment case —
    # jq is a declared nftban dependency) we cannot do schema translation
    # or preserve the full legacy output format, but we MUST preserve the
    # exit-code contract so callers see the right behaviour.
    #
    # Conservative grep on the Go output: protected → 0, anything else → 1.
    # Emit a minimal text banner so the caller is never silent.
    if ! command -v jq >/dev/null 2>&1; then
        if printf '%s' "$go_output" | grep -i >/dev/null '"status"[[:space:]]*:[[:space:]]*"protected"'; then
            if [[ "$output_json" == "true" ]]; then
                printf '{"status":"OK","errors":[],"warnings":[],"info":[]}\n'
            else
                echo "NFTBan Structure Validation"
                echo "============================"
                echo ""
                echo "Status: OK (jq unavailable — reduced reporting)"
                echo ""
                echo "✅ All validation checks passed!"
            fi
            return 0
        else
            if [[ "$output_json" == "true" ]]; then
                printf '{"status":"ERROR","errors":["CRITICAL: validation failed (jq unavailable — reduced reporting; run %s for details)"],"warnings":[],"info":[]}\n' \
                    "$validator_bin"
            else
                echo "NFTBan Structure Validation"
                echo "============================"
                echo ""
                echo "Status: ERROR (jq unavailable — reduced reporting)"
                echo ""
                echo "❌ ERRORS (1):"
                echo "  Validation failed. Run: $validator_bin for details."
            fi
            return 1
        fi
    fi

    # Translate Go validator schema → legacy shell schema.
    #
    # Go schema (internal/validator/types.go):
    #   {status:"protected"|"degraded"|"down", findings:[{severity,message,...}], ...}
    #
    # Shell schema (legacy contract this shim MUST preserve):
    #   {status:"OK"|"WARNING"|"ERROR", errors:[], warnings:[], info:[]}
    #
    # Rules:
    #   Go severity "critical" or "error" → shell errors[] with "CRITICAL: " prefix
    #   Go severity "warn"                → shell warnings[] with "WARNING: " prefix
    #   shell status derived from counts:
    #     errors>0   → "ERROR"
    #     warnings>0 → "WARNING"
    #     else       → "OK"
    local shell_json
    shell_json=$(printf '%s' "$go_output" | jq '
        . as $go |
        (($go.findings // [])
            | map(select(.severity == "critical" or .severity == "error"))
            | map("CRITICAL: " + (.message // "unknown error"))) as $errors |
        (($go.findings // [])
            | map(select(.severity == "warn"))
            | map("WARNING: " + (.message // "unknown warning"))) as $warn |
        # v1.242: a switched-off NFTBan protects nothing: never "OK" for a program that reads this.
        ($warn + (($go.findings // []) | map(select(.code == "VAL-INACTIVE-001")) | map("NOT ACTIVE: " + .message))) as $warnings |
        (if ($errors | length) > 0 then "ERROR"
         elif ($warnings | length) > 0 then "WARNING"
         else "OK" end) as $shell_status |
        {
            status: $shell_status,
            errors: $errors,
            warnings: $warnings,
            info: []
        }
    ')

    if [[ -z "$shell_json" ]]; then
        # jq failed to parse Go output — fail closed
        local parse_msg="CRITICAL: Go validator output could not be parsed (jq failed)"
        if [[ "$output_json" == "true" ]]; then
            jq -n --arg m "$parse_msg" \
                '{status:"ERROR",errors:[$m],warnings:[],info:[]}'
        else
            echo "NFTBan Structure Validation"
            echo "============================"
            echo ""
            echo "Status: ERROR"
            echo ""
            echo "❌ ERRORS (1):"
            echo "  $parse_msg"
        fi
        return 1
    fi

    # Extract status + counts in a single jq call (shim discipline: one jq
    # per distinct rendering purpose, not one jq per field).
    local status errors_count warnings_count
    {
        read -r status
        read -r errors_count
        read -r warnings_count
    } < <(printf '%s' "$shell_json" | jq -r '.status, (.errors | length), (.warnings | length)')

    if [[ "$output_json" == "true" ]]; then
        printf '%s\n' "$shell_json"
    else
        # v1.242: switched off by choice is neither OK nor an error.
        [[ "$go_output" != *'"VAL-INACTIVE-001"'* || "$errors_count" -ne 0 ]] || status="NOT ACTIVE"
        echo "NFTBan Structure Validation"
        echo "============================"
        echo ""
        echo "Status: $status"
        echo ""

        if [[ "$errors_count" -gt 0 ]]; then
            echo "❌ ERRORS (${errors_count}):"
            printf '%s' "$shell_json" | jq -r '.errors[] | "  " + .'
            echo ""
        fi

        if [[ "$warnings_count" -gt 0 ]]; then
            echo "⚠️  WARNINGS (${warnings_count}):"
            printf '%s' "$shell_json" | jq -r '.warnings[] | "  " + .'
            echo ""
        fi

        if [[ "$errors_count" -eq 0 && "$warnings_count" -eq 0 ]]; then
            echo "✅ All validation checks passed!"
        fi
    fi

    # R-1 (issue #469): exit code is the MAX of three failure signals:
    #   - shell errors_count > 0      (jq-mapped critical/error findings)
    #   - Go validator rc > 0         (validator binary itself reported failure)
    #   - Go status ∈ {down,degraded} (authoritative Go state, in case no
    #                                  finding carries critical/error severity)
    # Any of these → non-zero exit. All clear → 0.
    local go_status
    go_status=$(printf '%s' "$go_output" | jq -r '.status // empty' 2>/dev/null)

    if [[ "$errors_count" -gt 0 ]]; then
        return 1
    fi
    if (( go_rc != 0 )); then
        # C8: only documented validator exits pass through — 1 (DEGRADED),
        # 2 (DOWN). Any other nonzero exit is an unexpected tool failure →
        # normalize to 3 (crashed/unreachable); never leak an undocumented
        # code or collide with the 0/1/2 status contract.
        case "$go_rc" in
            1|2) return "$go_rc" ;;
            *)   return 3 ;;
        esac
    fi
    case "$go_status" in
        down)     return 2 ;;
        degraded) return 1 ;;
    esac
    return 0
}

# IP/PORT CHECKING
# =============================================================================

check_ip_or_port() {
    # Check if IP or port is blocked/allowed in nftables
    # Args: $1 = value (IP or port), $2 = output_json (true/false)
    # Returns: Status, matched rule, processing path, available actions

    local value="$1"
    local output_json="${2:-false}"

    if [[ -z "$value" ]]; then
        echo "ERROR: No value provided" >&2
        return 1
    fi

    # Detect type: IP (contains . or :) or port (numeric)
    local value_type="unknown"
    if [[ "$value" =~ ^[0-9]+$ ]]; then
        value_type="port"
    elif [[ "$value" =~ \. || "$value" =~ : ]]; then
        value_type="ip"
    else
        echo "ERROR: Invalid value format: $value" >&2
        return 1
    fi

    # Get live ruleset
    local ruleset
    ruleset=$(get_live_ruleset) || return 1

    # Initialize result
    local status="unknown"
    local matched_table=""
    local matched_chain=""
    local matched_set=""
    local matched_rule=""
    local verdict=""
    local priority=0
    local processing_path=()

    # Check processing path for new architecture (v0.7.3)
    # New architecture uses ip/ip6 nftban tables (not inet)
    # Single blacklist set with timeout support (no separate temp_ban)

    if [[ "$value_type" == "ip" ]]; then
        # Detect if IPv4 or IPv6
        local table_family="ip"
        local set_suffix="ipv4"
        if [[ "$value" =~ : ]]; then
            table_family="ip6"
            set_suffix="ipv6"
        fi

        processing_path+=("→ Checking ${table_family} nftban input (priority 0)")

        # v1.240 (srv4 CLI review F1): every ban-bearing set is checked. Before, only
        # whitelist_* and blacklist_* were looked up ("all bans are in the unified blacklist",
        # no longer true since v1.33 put manual/auto-detect bans in blacklist_manual_*), so a
        # permanent loginmon ban printed "No match in sets / default policy", exactly like an
        # address that is nowhere, and no unban was offered. A lookup that fails for any
        # reason other than "absent" makes the result unavailable, never "not banned".
        local -a _ck_ban_sets=("blacklist_manual_${set_suffix}" "blacklist_${set_suffix}")
        [[ "$set_suffix" == "ipv4" ]] && _ck_ban_sets+=("campaign_prefix_ipv4")
        local -a _ck_hits=()
        local _ck_set _ck_rc _ck_err="" _ck_detail="" _ck_out _ck_unavail=0
        _ck_member() {   # <set> -> 0 present (sets _ck_out), 1 absent, 2 unavailable (sets _ck_err)
            local _e
            if _ck_out=$(timeout 10 nft get element "${table_family}" nftban "$1" "{ $value }" 2>"${_ck_tmp}"); then
                return 0
            fi
            _e=$(cat "${_ck_tmp}" 2>/dev/null)
            # Absent element, a set this host does not have (e.g. campaign_prefix when BotScan
            # campaigns are off), or a prefix against a hash set: the address is not in it.
            [[ "$_e" == *"No such file or directory"* || "$_e" == *"flags interval"* ]] && return 1
            _ck_err="${_e%%$'\n'*}"; _ck_err="${_ck_err:-nft get element failed}"
            return 2
        }
        local _ck_tmp
        _ck_tmp=$(nftban_mktemp) || { echo "ERROR: cannot create a temp file" >&2; return 1; }
        _ck_rc=0; _ck_member "whitelist_${set_suffix}" || _ck_rc=$?
        if (( _ck_rc == 0 )); then
            status="allowed"
            matched_table="${table_family} nftban"
            matched_chain="input"
            matched_set="whitelist_${set_suffix}"
            verdict="accept"
            priority=0
            processing_path+=("  ✅ MATCHED: whitelist_${set_suffix} → ACCEPT (full access)")
        elif (( _ck_rc == 2 )); then
            _ck_unavail=1
        else
            for _ck_set in "${_ck_ban_sets[@]}"; do
                _ck_rc=0; _ck_member "$_ck_set" || _ck_rc=$?
                if (( _ck_rc == 0 )); then
                    _ck_hits+=("$_ck_set")
                    if [[ -z "$_ck_detail" ]]; then
                        if [[ "$_ck_out" == *" expires "* ]]; then
                            _ck_detail="timed, expires in $(sed -n 's/.* expires \([0-9a-z]*\).*/\1/p' < <(printf '%s\n' "$_ck_out" 2>/dev/null) | sed -n '1p')"
                        else
                            _ck_detail="permanent"
                        fi
                    fi
                elif (( _ck_rc == 2 )); then
                    _ck_unavail=1; break
                fi
            done
        fi
        rm -f "$_ck_tmp"
        unset -f _ck_member

        if [[ "$status" == "allowed" ]]; then
            :
        elif (( _ck_unavail )); then
            status="unknown"
            matched_table="${table_family} nftban"
            matched_chain="input"
            verdict="unavailable"
            matched_rule="ban status unavailable — ${_ck_err}"
            processing_path+=("  ? Ban status unavailable — ${_ck_err}")
        elif (( ${#_ck_hits[@]} > 0 )); then
            status="blocked"
            matched_table="${table_family} nftban"
            matched_chain="input"
            matched_set="${_ck_hits[0]}"
            verdict="drop"
            priority=0
            for _ck_set in "${_ck_hits[@]}"; do
                case "$_ck_set" in
                    blacklist_manual_*) processing_path+=("  ❌ MATCHED: ${_ck_set} → DROP (manual/auto-detect ban, ${_ck_detail})") ;;
                    campaign_prefix_*)  processing_path+=("  ❌ MATCHED: ${_ck_set} → DROP on HTTP/HTTPS ports only (BotScan campaign prefix)") ;;
                    *)                  processing_path+=("  ❌ MATCHED: ${_ck_set} → DROP (feed/GeoBan set)") ;;
                esac
            done
        else
            status="not_banned"
            matched_table="${table_family} nftban"
            matched_chain="input"
            verdict="default policy"
            matched_rule="not in any ban set"
            local _ck_list
            _ck_list=$(printf '%s,' "${_ck_ban_sets[@]}"); _ck_list="${_ck_list%,}"
            processing_path+=("  ⊘ Not in any ban set (read: whitelist_${set_suffix},${_ck_list})")
            processing_path+=("  → New connections to service ports (tcp_ports_in/udp_ports_in) are accepted; other ports fall to the default drop policy")
        fi

    elif [[ "$value_type" == "port" ]]; then
        # For ports, check allowed port sets in ip nftban table
        # Uses directional sets (tcp_ports_in/out, udp_ports_in/out) - v2.1 schema
        processing_path+=("→ Checking ip nftban input (priority 0)")

        local matched_sets=()

        # Check directional TCP port sets (new 4-set architecture)
        if nft get element ${NFTBAN_TABLE_IPV4} tcp_ports_in "{ $value }" >/dev/null 2>&1; then
            matched_sets+=("tcp_ports_in")
        fi
        if nft get element ${NFTBAN_TABLE_IPV4} tcp_ports_out "{ $value }" >/dev/null 2>&1; then
            matched_sets+=("tcp_ports_out")
        fi
        # Check directional UDP port sets
        if nft get element ${NFTBAN_TABLE_IPV4} udp_ports_in "{ $value }" >/dev/null 2>&1; then
            matched_sets+=("udp_ports_in")
        fi
        if nft get element ${NFTBAN_TABLE_IPV4} udp_ports_out "{ $value }" >/dev/null 2>&1; then
            matched_sets+=("udp_ports_out")
        fi
        # NOTE: Legacy tcp_ports/udp_ports sets removed in v2.1 schema
        # Only directional sets (tcp_ports_in, tcp_ports_out, udp_ports_in, udp_ports_out) are supported

        if [[ ${#matched_sets[@]} -gt 0 ]]; then
            status="allowed"
            matched_table="${NFTBAN_TABLE_IPV4}"
            matched_chain="input"
            # Report first matched set, but show all in processing path
            matched_set="${matched_sets[0]}"
            verdict="accept"
            priority=0
            local all_matches
            all_matches=$(IFS=', '; echo "${matched_sets[*]}")
            processing_path+=("  ✅ MATCHED: ${all_matches} → ACCEPT")
        else
            processing_path+=("  ⊘ Not in any port sets (tcp/udp _ports_in/_ports_out or legacy)")
            processing_path+=("  → Default policy: DROP")
            status="blocked"
            matched_table="ip/ip6 nftban"
            matched_chain="input"
            verdict="drop"
            matched_rule="default policy"
        fi
    fi

    # Determine available actions (v1.18.0: use _ipv4/_ipv6 naming)
    local actions=()
    if [[ "$value_type" == "ip" ]]; then
        if [[ "$status" == "allowed" ]]; then
            if [[ "$matched_set" == "whitelist_ipv4" || "$matched_set" == "whitelist_ipv6" ]]; then
                actions+=("remove_from_whitelist" "add_to_blacklist")
            fi
        elif [[ "$status" == "blocked" ]]; then
            # v1.240: manual/auto-detect bans live in blacklist_manual_* (v1.33 dual sets).
            case "$matched_set" in
                blacklist_ipv4|blacklist_ipv6|blacklist_manual_ipv4|blacklist_manual_ipv6)
                    actions+=("remove_from_blacklist" "add_to_whitelist") ;;
                *)
                    # campaign_prefix (expires on its own) or an unknown set: whitelist only
                    actions+=("add_to_whitelist") ;;
            esac
        elif [[ "$status" == "not_banned" ]]; then
            actions+=("add_to_whitelist" "add_to_blacklist")
        fi
    elif [[ "$value_type" == "port" ]]; then
        if [[ "$status" == "allowed" ]]; then
            # Suggest removal from directional sets (v2.1 schema)
            actions+=("remove_from_tcp_ports_in" "remove_from_tcp_ports_out")
            actions+=("remove_from_udp_ports_in" "remove_from_udp_ports_out")
        else
            # Suggest adding to directional sets (v2.1 schema)
            actions+=("add_to_tcp_ports_in" "add_to_tcp_ports_out")
            actions+=("add_to_udp_ports_in" "add_to_udp_ports_out")
        fi
    fi

    # Output results
    if [[ "$output_json" == "true" ]]; then
        local matched_rule_json
        if [[ -n "$matched_set" ]]; then
            matched_rule_json=$(jq -n \
                --arg table "$matched_table" \
                --arg chain "$matched_chain" \
                --arg set "$matched_set" \
                --arg verdict "$verdict" \
                --argjson priority "$priority" \
                '{table: $table, chain: $chain, set: $set, verdict: $verdict, priority: $priority}')
        else
            matched_rule_json=$(jq -n \
                --arg table "$matched_table" \
                --arg chain "$matched_chain" \
                --arg rule "$matched_rule" \
                --arg verdict "$verdict" \
                '{table: $table, chain: $chain, rule: $rule, verdict: $verdict}')
        fi

        jq -n \
            --arg value "$value" \
            --arg type "$value_type" \
            --arg status "$status" \
            --argjson matched_rule "$matched_rule_json" \
            --argjson path "$(printf '%s\n' "${processing_path[@]}" | jq -R . | jq -s .)" \
            --argjson actions "$(jq -cn '$ARGS.positional' --args "${actions[@]}")" \
            '{value: $value, type: $type, status: $status, matched_rule: $matched_rule, path: $path, actions: $actions}'
    else
        # Human-readable output
        echo "IP/Port Check: $value"
        echo "============================"
        echo ""
        echo "Type:   $value_type"

        if [[ "$status" == "allowed" ]]; then
            echo "Status: ✅ ALLOWED"
        elif [[ "$status" == "blocked" ]]; then
            echo "Status: ❌ BLOCKED"
        elif [[ "$status" == "not_banned" ]]; then
            echo "Status: NOT IN ANY BAN SET"
        elif [[ "$value_type" == "ip" ]]; then
            echo "Status: ❓ ${matched_rule:-ban status unavailable}"
        else
            echo "Status: ❓ UNKNOWN"
        fi

        echo ""
        echo "Matched Rule:"
        echo "  Table:    $matched_table"
        echo "  Chain:    $matched_chain"
        if [[ -n "$matched_set" ]]; then
            echo "  Set:      $matched_set"
        fi
        if [[ -n "$matched_rule" ]]; then
            echo "  Rule:     $matched_rule"
        fi
        echo "  Verdict:  $verdict"
        if [[ $priority -ne 0 ]]; then
            echo "  Priority: $priority"
        fi

        echo ""
        echo "Processing Path:"
        printf '  %s\n' "${processing_path[@]}"

        if [[ ${#actions[@]} -gt 0 ]]; then
            echo ""
            echo "Available Actions:"
            printf '  - %s\n' "${actions[@]}"
        fi
        local _ck_a
        for _ck_a in "${actions[@]}"; do
            [[ "$_ck_a" == "remove_from_blacklist" ]] || continue
            echo ""
            echo "To lift the ban:  nftban unban $value"
            echo "Ban details:      nftban search $value"
            break
        done
    fi
    # v1.240: no kernel read, no verdict -> exit 3 (unavailable), as nftban search.
    [[ "$status" == "unknown" && "$value_type" == "ip" ]] && return 3
    return 0
}

# =============================================================================
# FIREWALL STATISTICS
# =============================================================================

get_firewall_stats() {
    # Get firewall statistics (table/chain/set/rule counts, IP counts per set)
    # Args: $1 = output_json (true/false)
    # Returns: Statistics summary

    local output_json="${1:-false}"

    local ruleset
    ruleset=$(get_live_ruleset) || return 1

    # Count tables
    local table_count
    table_count=$(echo "$ruleset" | jq '[.nftables[] | select(.table?)] | length')

    # Count chains
    local chain_count
    chain_count=$(echo "$ruleset" | jq '[.nftables[] | select(.chain?)] | length')

    # Count sets
    local set_count
    set_count=$(echo "$ruleset" | jq '[.nftables[] | select(.set?)] | length')

    # Count rules
    local rule_count
    rule_count=$(echo "$ruleset" | jq '[.nftables[] | select(.rule?)] | length')

    # Count IPs per set (v0.7.3 architecture: ip/ip6 nftban tables)
    local whitelist_ipv4_count=0
    local whitelist_ipv6_count=0
    local blacklist_ipv4_count=0
    local blacklist_ipv6_count=0
    # Directional port sets (new 4-set architecture)
    local tcp_ports_in_count=0
    local tcp_ports_out_count=0
    local udp_ports_in_count=0
    local udp_ports_out_count=0

    # v1.47.0: Use normalized wrapper for cross-distro nft JSON compatibility
    whitelist_ipv4_count=$(nftban_nft_count_set_elements ip nftban whitelist_ipv4)
    whitelist_ipv6_count=$(nftban_nft_count_set_elements ip6 nftban whitelist_ipv6)
    blacklist_ipv4_count=$(nftban_nft_count_set_elements ip nftban blacklist_ipv4)
    blacklist_ipv6_count=$(nftban_nft_count_set_elements ip6 nftban blacklist_ipv6)
    # Directional port sets (v2.1 schema)
    tcp_ports_in_count=$(nftban_nft_count_set_elements ip nftban tcp_ports_in)
    tcp_ports_out_count=$(nftban_nft_count_set_elements ip nftban tcp_ports_out)
    udp_ports_in_count=$(nftban_nft_count_set_elements ip nftban udp_ports_in)
    udp_ports_out_count=$(nftban_nft_count_set_elements ip nftban udp_ports_out)

    # Output results
    if [[ "$output_json" == "true" ]]; then
        jq -n \
            --argjson tables "$table_count" \
            --argjson chains "$chain_count" \
            --argjson sets "$set_count" \
            --argjson rules "$rule_count" \
            --argjson whitelist_ipv4 "$(nftban_count_argjson "$whitelist_ipv4_count")" \
            --argjson whitelist_ipv6 "$(nftban_count_argjson "$whitelist_ipv6_count")" \
            --argjson blacklist_ipv4 "$(nftban_count_argjson "$blacklist_ipv4_count")" \
            --argjson blacklist_ipv6 "$(nftban_count_argjson "$blacklist_ipv6_count")" \
            --argjson tcp_ports_in "$(nftban_count_argjson "$tcp_ports_in_count")" \
            --argjson tcp_ports_out "$(nftban_count_argjson "$tcp_ports_out_count")" \
            --argjson udp_ports_in "$(nftban_count_argjson "$udp_ports_in_count")" \
            --argjson udp_ports_out "$(nftban_count_argjson "$udp_ports_out_count")" \
            '{
                summary: {
                    tables: $tables,
                    chains: $chains,
                    sets: $sets,
                    rules: $rules
                },
                sets: {
                    "ip nftban whitelist_ipv4": $whitelist_ipv4,
                    "ip6 nftban whitelist_ipv6": $whitelist_ipv6,
                    "ip nftban blacklist_ipv4": $blacklist_ipv4,
                    "ip6 nftban blacklist_ipv6": $blacklist_ipv6,
                    "ip nftban tcp_ports_in": $tcp_ports_in,
                    "ip nftban tcp_ports_out": $tcp_ports_out,
                    "ip nftban udp_ports_in": $udp_ports_in,
                    "ip nftban udp_ports_out": $udp_ports_out
                }
            }'
    else
        # Human-readable output
        echo "NFTBan Firewall Statistics"
        echo "============================"
        echo ""
        echo "Summary:"
        echo "  Tables:  $table_count"
        echo "  Chains:  $chain_count"
        echo "  Sets:    $set_count"
        echo "  Rules:   $rule_count"
        echo ""
        echo "ip nftban (IPv4):"
        echo "  ├─ whitelist_ipv4:   $whitelist_ipv4_count IPs"
        echo "  ├─ blacklist_ipv4:   $blacklist_ipv4_count IPs (permanent + temporary)"
        echo "  │"
        echo "  └─ Port Sets (v2.1 directional):"
        echo "      ├─ tcp_ports_in:   $tcp_ports_in_count ports (inbound TCP)"
        echo "      ├─ tcp_ports_out:  $tcp_ports_out_count ports (outbound TCP)"
        echo "      ├─ udp_ports_in:   $udp_ports_in_count ports (inbound UDP)"
        echo "      └─ udp_ports_out:  $udp_ports_out_count ports (outbound UDP)"
        echo ""
        echo "ip6 nftban (IPv6):"
        echo "  ├─ whitelist_ipv6:   $whitelist_ipv6_count IPs"
        echo "  └─ blacklist_ipv6:   $blacklist_ipv6_count IPs (permanent + temporary)"
    fi
}
