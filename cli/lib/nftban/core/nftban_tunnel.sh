#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.30.0 - Tunnel Suspicion Scoring Engine
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Compute DNS tunnel suspicion scores from parsed DNS logs
#
# meta:name="nftban_tunnel"
# meta:type="lib"
# meta:header="Tunnel Suspicion Scoring Engine"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# meta:description="DNS tunnel suspicion scoring engine — advisory only, never bans"
# meta:depends="nftban_tunnel_parsers.sh"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/nftban/conf.d/tunnel/main.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
#
# meta:created_date="2026-03-21"
# =============================================================================
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp nftban_uint_vars >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh" || true

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${_NFTBAN_TUNNEL_LOADED:-}" ]] && return 0
readonly _NFTBAN_TUNNEL_LOADED=1

# =============================================================================
# LOAD DEPENDENCIES
# =============================================================================

[[ -z "${NFTBAN_LIB_DIR:-}" ]] && readonly NFTBAN_LIB_DIR="/usr/lib/nftban"

# Load parsers
# shellcheck source=/dev/null
if [[ -f "${NFTBAN_LIB_DIR}/core/nftban_tunnel_parsers.sh" ]]; then
    source "${NFTBAN_LIB_DIR}/core/nftban_tunnel_parsers.sh" || return 1
fi

# =============================================================================
# LOAD CONFIGURATION
# =============================================================================

nftban_tunnel_load_config() {
    # Load tunnel configuration from conf files
    # shellcheck source=/dev/null
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf" ]]; then
        source "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf" || true
    fi
    # .local override
    # shellcheck source=/dev/null
    if [[ -f "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf.local" ]]; then
        # IMPL-1: ensure _source_local is defined wherever this file is loaded (env.sh idempotent)
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" 2>/dev/null || true
        _source_local "${NFTBAN_CONFIG_DIR:-/etc/nftban}/conf.d/tunnel/main.conf.local"
    fi

    # v1.230.0 PR-5c-B1: END OF CONFIG LOAD TRANSACTION. This function's whole body is the
    # transaction — base then module-local, with no value consumed inside it — so the single
    # central operator override is applied LAST, giving it the contracted precedence:
    #     shipped base < module-local < central operator override
    # ⛔ NO NEW env.sh SOURCE SITE. env.sh is not a side-effect-free function library — it
    #    participates in configuration initialisation, so sourcing it here merely to reach the
    #    helper could itself change load order and create the very defect class B1 removes.
    #    This consumer already loads env.sh for _source_local; guard on definedness and call.
    declare -F nftban_config_apply_final_operator_overlay >/dev/null 2>&1 \
        && nftban_config_apply_final_operator_overlay
}

# =============================================================================
# ENTROPY CALCULATOR (pure bash — no external deps)
# =============================================================================

_tunnel_shannon_entropy() {
    # Calculate Shannon entropy of a string (bits per character)
    # Uses awk for floating point math
    # Args: $1 = string
    # Returns: entropy value via stdout (e.g., "3.72")
    local str="$1"
    local len=${#str}

    if [[ $len -eq 0 ]]; then
        echo "0"
        return
    fi

    echo "$str" | awk -v len="$len" '
    BEGIN {
        # Count character frequencies
        split("", freq)
    }
    {
        n = split($0, chars, "")
        for (i = 1; i <= n; i++) {
            freq[chars[i]]++
        }
    }
    END {
        entropy = 0.0
        for (c in freq) {
            p = freq[c] / len
            if (p > 0) {
                entropy -= p * (log(p) / log(2))
            }
        }
        printf "%.2f", entropy
    }'
}

_tunnel_label_entropy() {
    # Calculate entropy of the labels (subdomains) of a FQDN
    # Strips the TLD+SLD (last 2 labels) and computes entropy of the rest
    # Args: $1 = FQDN (e.g., "aGVsbG8.data.tunnel.example.com")
    # Returns: entropy value via stdout
    local fqdn="$1"

    # Remove trailing dot if present
    fqdn="${fqdn%.}"

    # Split into labels
    local IFS='.'
    local -a labels
    read -ra labels <<< "$fqdn"
    local count=${#labels[@]}

    # Need at least 3 labels (subdomain.domain.tld)
    if [[ $count -lt 3 ]]; then
        echo "0"
        return
    fi

    # Concatenate all labels except the last 2 (domain.tld)
    local payload=""
    for ((i = 0; i < count - 2; i++)); do
        payload+="${labels[$i]}"
    done

    if [[ -z "$payload" ]]; then
        echo "0"
        return
    fi

    _tunnel_shannon_entropy "$payload"
}

# =============================================================================
# SIGNAL COMPUTATION
# =============================================================================
# Each signal function takes aggregated data and returns a raw value.
# The scoring engine normalizes these to 0-100 and applies weights.

nftban_tunnel_compute_signals() {
    # Compute all 5 signals for a single source IP from parsed DNS records.
    # Input: file of parsed records (SOURCE_IP|QNAME|QTYPE|RCODE) for ONE source IP
    # Output: signal values as pipe-delimited string:
    #   AVG_ENTROPY|TXT_RATIO|MAX_DEPTH|QUERY_COUNT|NXDOMAIN_RATIO
    local records_file="$1"

    if [[ ! -f "$records_file" || ! -s "$records_file" ]]; then
        echo "0:0:0:0:0"
        return
    fi

    awk -F'|' '
    BEGIN {
        total = 0
        txt_count = 0
        nxdomain_count = 0
        max_depth = 0
        total_entropy = 0.0
        entropy_count = 0
    }
    {
        total++
        qname = $2
        qtype = $3
        rcode = $4

        # Signal 2: TXT frequency
        if (toupper(qtype) == "TXT") txt_count++

        # Signal 5: NXDOMAIN ratio
        if (toupper(rcode) == "NXDOMAIN") nxdomain_count++

        # Signal 3: Subdomain depth
        # Count dots = number of labels - 1
        n = split(qname, parts, ".")
        # Remove trailing empty element from FQDN with trailing dot
        if (parts[n] == "") n--

        # v1.239 BUG-TUNNEL-PARSERS-NEVER-REPORT-NXDOMAIN (FP guard): a name that STARTS
        # with a reversed IP address is a DNSBL lookup (RFC 5782: 4 decimal labels for
        # IPv4, 32 single-nibble labels for IPv6, then the list zone) or a reverse-DNS
        # lookup (in-addr.arpa / ip6.arpa, same layout). Those labels carry one looked-up
        # address, not subdomain payload, so they add neither depth nor entropy. The
        # query itself still counts (volume, TXT, NXDOMAIN). Without this, an IPv6 RBL
        # client (32 labels deep, mostly NXDOMAIN, TXT reason lookups) scores High once
        # NXDOMAIN is reported. Only a LEADING address followed by a non-address label is
        # left out. IPv6 is tested first: a nibble name may start with 4 digit nibbles.
        skip = 0
        if (n >= 34 && parts[33] !~ /^[0-9A-Fa-f]$/) {
            skip = 32
            for (i = 1; i <= 32; i++) if (parts[i] !~ /^[0-9A-Fa-f]$/) { skip = 0; break }
        }
        if (skip == 0 && n >= 6 && parts[5] !~ /^[0-9]+$/) {
            skip = 4
            for (i = 1; i <= 4; i++) if (parts[i] !~ /^[0-9]+$/ || length(parts[i]) > 3 || parts[i] + 0 > 255) { skip = 0; break }
        }

        # Depth = labels minus domain.tld (2), a leading reversed address counted as none
        depth = n - skip - 2
        if (depth < 0) depth = 0
        if (depth > max_depth) max_depth = depth

        # Signal 1: Label entropy (computed on subdomain labels only)
        # Concatenate labels except last 2 (and except a leading reversed address)
        if (n - skip > 2) {
            payload = ""
            for (i = skip + 1; i <= n - 2; i++) {
                payload = payload parts[i]
            }
            # Shannon entropy of payload
            plen = length(payload)
            if (plen > 0) {
                split("", freq)
                for (i = 1; i <= plen; i++) {
                    c = substr(payload, i, 1)
                    freq[c]++
                }
                ent = 0.0
                for (c in freq) {
                    p = freq[c] / plen
                    if (p > 0) {
                        ent -= p * (log(p) / log(2))
                    }
                }
                total_entropy += ent
                entropy_count++
            }
        }
    }
    END {
        if (total == 0) {
            print "0:0:0:0:0"
            exit
        }

        avg_entropy = (entropy_count > 0) ? total_entropy / entropy_count : 0
        txt_ratio = txt_count / total
        nxdomain_ratio = nxdomain_count / total

        printf "%.2f:%.4f:%d:%d:%.4f\n", avg_entropy, txt_ratio, max_depth, total, nxdomain_ratio
    }
    ' "$records_file"
}

# =============================================================================
# SCORING ENGINE
# =============================================================================

nftban_tunnel_score_ip() {
    # Compute composite suspicion score for a source IP.
    # Args: $1 = signal_string "AVG_ENTROPY:TXT_RATIO:MAX_DEPTH:QUERY_COUNT:NXDOMAIN_RATIO"
    # Returns: composite score (0-100) via stdout
    local signals="$1"

    # Load thresholds from config (with defaults)
    local entropy_thresh="${NFTBAN_TUNNEL_ENTROPY_THRESHOLD:-3.5}"
    local txt_thresh="${NFTBAN_TUNNEL_TXT_RATIO_THRESHOLD:-0.15}"
    local depth_thresh="${NFTBAN_TUNNEL_SUBDOMAIN_DEPTH_THRESHOLD:-4}"
    local volume_thresh="${NFTBAN_TUNNEL_QUERY_VOLUME_THRESHOLD:-100}"
    local nxdomain_thresh="${NFTBAN_TUNNEL_NXDOMAIN_RATIO_THRESHOLD:-0.20}"

    # Load weights from config (with defaults, must sum to 100)
    local w_entropy="${NFTBAN_TUNNEL_WEIGHT_ENTROPY:-25}"
    local w_txt="${NFTBAN_TUNNEL_WEIGHT_TXT_FREQ:-20}"
    local w_depth="${NFTBAN_TUNNEL_WEIGHT_SUBDOMAIN_DEPTH:-20}"
    local w_volume="${NFTBAN_TUNNEL_WEIGHT_QUERY_VOLUME:-20}"
    local w_nxdomain="${NFTBAN_TUNNEL_WEIGHT_NXDOMAIN_RATIO:-15}"

    echo "$signals" | awk -F':' \
        -v entropy_thresh="$entropy_thresh" \
        -v txt_thresh="$txt_thresh" \
        -v depth_thresh="$depth_thresh" \
        -v volume_thresh="$volume_thresh" \
        -v nxdomain_thresh="$nxdomain_thresh" \
        -v w_entropy="$w_entropy" \
        -v w_txt="$w_txt" \
        -v w_depth="$w_depth" \
        -v w_volume="$w_volume" \
        -v w_nxdomain="$w_nxdomain" \
    '{
        avg_entropy = $1 + 0
        txt_ratio = $2 + 0
        max_depth = $3 + 0
        query_count = $4 + 0
        nxdomain_ratio = $5 + 0

        # Normalize each signal to 0-100 using threshold as midpoint
        # Formula: min(100, (value / threshold) * 50)
        # At threshold = 50, at 2x threshold = 100

        if (entropy_thresh > 0)
            s_entropy = (avg_entropy / entropy_thresh) * 50
        else
            s_entropy = 0

        if (txt_thresh > 0)
            s_txt = (txt_ratio / txt_thresh) * 50
        else
            s_txt = 0

        if (depth_thresh > 0)
            s_depth = (max_depth / depth_thresh) * 50
        else
            s_depth = 0

        if (volume_thresh > 0)
            s_volume = (query_count / volume_thresh) * 50
        else
            s_volume = 0

        if (nxdomain_thresh > 0)
            s_nxdomain = (nxdomain_ratio / nxdomain_thresh) * 50
        else
            s_nxdomain = 0

        # Clamp each to [0, 100]
        if (s_entropy > 100) s_entropy = 100
        if (s_txt > 100) s_txt = 100
        if (s_depth > 100) s_depth = 100
        if (s_volume > 100) s_volume = 100
        if (s_nxdomain > 100) s_nxdomain = 100

        # Weighted sum
        total_weight = w_entropy + w_txt + w_depth + w_volume + w_nxdomain
        if (total_weight == 0) total_weight = 100

        score = (s_entropy * w_entropy + s_txt * w_txt + s_depth * w_depth + s_volume * w_volume + s_nxdomain * w_nxdomain) / total_weight

        # Clamp to [0, 100]
        if (score > 100) score = 100
        if (score < 0) score = 0

        printf "%d\n", score
    }'
}

nftban_tunnel_score_level() {
    # Convert numeric score to suspicion level string
    # Args: $1 = score (0-100)
    # Returns: NONE, LOW, MEDIUM, or HIGH
    local score="${1:-0}"
    local thresh_low="${NFTBAN_TUNNEL_THRESHOLD_LOW:-30}"
    local thresh_med="${NFTBAN_TUNNEL_THRESHOLD_MEDIUM:-60}"
    local thresh_high="${NFTBAN_TUNNEL_THRESHOLD_HIGH:-80}"

    # Guard against empty or non-numeric score
    [[ ! "$score" =~ ^[0-9]+$ ]] && score=0

    if [[ "$score" -ge "$thresh_high" ]]; then
        echo "HIGH"
    elif [[ "$score" -ge "$thresh_med" ]]; then
        echo "MEDIUM"
    elif [[ "$score" -ge "$thresh_low" ]]; then
        echo "LOW"
    else
        echo "NONE"
    fi
}

# =============================================================================
# EXCLUSION CHECKS
# =============================================================================

_tunnel_is_excluded_domain() {
    # Check if a domain matches exclusion patterns
    # Args: $1 = domain
    # Returns: 0 if excluded, 1 if not
    local domain="$1"
    local excludes="${NFTBAN_TUNNEL_EXCLUDE_DOMAINS:-}"

    [[ -z "$excludes" ]] && return 1

    local IFS=','
    local -a patterns
    read -ra patterns <<< "$excludes"
    for pattern in "${patterns[@]}"; do
        pattern=$(echo "$pattern" | xargs)  # trim whitespace
        # $pattern intentionally unquoted for glob matching
        # shellcheck disable=SC2254
        case "$domain" in
            $pattern) return 0 ;;
        esac
    done
    return 1
}

_tunnel_is_excluded_ip() {
    # Check if an IP matches exclusion list
    # Args: $1 = IP
    # Returns: 0 if excluded, 1 if not
    local ip="$1"
    local excludes="${NFTBAN_TUNNEL_EXCLUDE_IPS:-}"

    [[ -z "$excludes" ]] && return 1

    local IFS=','
    local -a entries
    read -ra entries <<< "$excludes"
    for entry in "${entries[@]}"; do
        entry=$(echo "$entry" | xargs)  # trim whitespace
        # Exact match (CIDR matching would need ipcalc — keep simple)
        if [[ "$ip" == "$entry" ]]; then
            return 0
        fi
    done
    return 1
}

# =============================================================================
# STATE MANAGEMENT
# =============================================================================

nftban_tunnel_state_dir() {
    echo "${NFTBAN_TUNNEL_STATE_DIR:-/var/lib/nftban/tunnel}"
}

nftban_tunnel_save_score() {
    # Save score for an IP to state directory
    # Args: $1=ip, $2=score, $3=signals, $4=level, $5=timestamp
    local ip="$1" score="$2" signals="$3" level="$4" ts="$5"
    local state_dir
    state_dir=$(nftban_tunnel_state_dir)
    mkdir -p "$state_dir" 2>/dev/null || true

    # Sanitize IP for filename (replace : with _)
    local safe_ip="${ip//:/_}"

    # Write state file: timestamp|score|level|signals
    echo "${ts}|${score}|${level}|${signals}" > "${state_dir}/${safe_ip}.state.tmp" && mv -f "${state_dir}/${safe_ip}.state.tmp" "${state_dir}/${safe_ip}.state"
}

nftban_tunnel_load_scores() {
    # Load all scored IPs from state directory
    # Output: IP|SCORE|LEVEL|SIGNALS|TIMESTAMP (one per line, sorted by score desc)
    local state_dir
    state_dir=$(nftban_tunnel_state_dir)

    [[ ! -d "$state_dir" ]] && return 0

    local now
    now=$(date +%s)
    local ttl_sec=$(( ${NFTBAN_TUNNEL_STATE_TTL:-24} * 3600 ))

    for state_file in "${state_dir}"/*.state; do
        [[ ! -f "$state_file" ]] && continue
        local basename
        basename=$(basename "$state_file" .state)
        # Restore IP (replace _ back to :)
        local ip="${basename//_/:}"

        local line
        line=$(head -1 "$state_file" 2>/dev/null)
        [[ -z "$line" ]] && continue

        local ts score level signals
        IFS='|' read -r ts score level signals <<< "$line"
        nftban_uint_vars ts score

        # TTL check — expire old entries
        if [[ $(( now - ts )) -gt $ttl_sec ]]; then
            rm -f "$state_file"
            continue
        fi

        echo "${ip}|${score}|${level}|${signals}|${ts}"
    done | sort -t'|' -k2 -rn
}

nftban_tunnel_cleanup_state() {
    # Remove expired state files
    local state_dir
    state_dir=$(nftban_tunnel_state_dir)
    [[ ! -d "$state_dir" ]] && return 0

    local now
    now=$(date +%s)
    local ttl_sec=$(( ${NFTBAN_TUNNEL_STATE_TTL:-24} * 3600 ))
    local max_ips="${NFTBAN_TUNNEL_MAX_TRACKED_IPS:-1000}"
    local count=0

    for state_file in "${state_dir}"/*.state; do
        [[ ! -f "$state_file" ]] && continue
        count=$((count + 1))

        local line ts
        line=$(head -1 "$state_file" 2>/dev/null)
        ts=$(echo "$line" | cut -d'|' -f1)
        nftban_uint_vars ts

        if [[ $(( now - ts )) -gt $ttl_sec ]]; then
            rm -f "$state_file"
            count=$((count - 1))
        fi
    done

    # If still over max, remove oldest
    if [[ $count -gt $max_ips ]]; then
        ls -t "${state_dir}"/*.state 2>/dev/null | tail -n +$((max_ips + 1)) | xargs -r rm -f
    fi
}

# =============================================================================
# MAIN SCAN FUNCTION
# =============================================================================

nftban_tunnel_scan() {
    # Run a complete tunnel suspicion scan.
    # 1. Detect DNS source
    # 2. Parse recent logs
    # 3. Compute signals per source IP
    # 4. Score each IP
    # 5. Save state
    # 6. Log results
    # Args: --quiet (optional, for timer mode)
    local quiet=false
    [[ "${1:-}" == "--quiet" ]] && quiet=true

    local log_file="${NFTBAN_TUNNEL_LOG:-/var/log/nftban/tunnel.log}"
    local ts
    ts=$(date +%s)
    local ts_human
    ts_human=$(date '+%Y-%m-%d %H:%M:%S')

    # Ensure log directory exists
    mkdir -p "$(dirname "$log_file")" 2>/dev/null || true

    # Check if enabled
    if [[ "${NFTBAN_TUNNEL_ENABLED:-NO}" != "YES" ]]; then
        [[ "$quiet" == "false" ]] && echo "Tunnel suspicion module is DISABLED"
        return 0
    fi

    # Detect DNS source (v1.38.0: BUG-005 — improved messaging)
    if ! nftban_tunnel_detect_dns_source; then
        local msg="$ts_human|WARN|No local DNS resolver detected — cannot scan (no query logs available)"
        echo "$msg" >> "$log_file" 2>/dev/null || true
        if [[ "$quiet" == "false" ]]; then
            echo "WARNING: No local DNS resolver detected (bind, unbound, dnsmasq, systemd-resolved)"
            echo ""
            echo "  Tunnel suspicion scoring requires DNS query logs from a local resolver."
            echo "  Your server uses external resolvers directly — no query logs available."
            # Show resolvers from resolv.conf for context
            local resolvers
            resolvers=$(grep -E '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ', ' | sed 's/,$//')
            [[ -n "$resolvers" ]] && echo "  Current resolvers: ${resolvers}"
            echo ""
            echo "  To use tunnel scanning, install a local resolver:"
            echo "    apt install unbound   # or: yum install unbound"
            echo "  Then: nftban tunnel enable"
        fi
        return 1
    fi

    [[ "$quiet" == "false" ]] && echo "Scanning DNS logs from: ${TUNNEL_DNS_TYPE} (${TUNNEL_DNS_LOG_PATH})"

    # Calculate since timestamp (last scan interval)
    local interval="${NFTBAN_TUNNEL_SCAN_INTERVAL:-5}"
    local since_ts=$((ts - interval * 60))

    # Parse DNS logs into temp file
    local tmp_dir
    tmp_dir=$(nftban_mktemp_dir nftban-tunnel)
    # Clean up temp dir on exit — use RETURN trap to avoid clobbering caller's EXIT trap.
    # v1.240: the trap clears itself. A RETURN trap set here stays set after this function
    # and fired again at the caller's return, where tmp_dir is unbound (set -u -> rc 1).
    trap 'rm -rf "${tmp_dir:-}"; trap - RETURN' RETURN

    local all_records="${tmp_dir}/all_records.txt"
    # v1.239 BUG-TUNNEL-MISSING-LOG-REPORTED-AS-ZERO-QUERIES: a log that cannot be read is
    # an ERROR of the scan (output — also with --quiet —, tunnel log, rc 1), never
    # "0 queries". A readable log with no queries in the window stays a true 0.
    local parse_rc=0
    nftban_tunnel_parse_dns_logs "$TUNNEL_DNS_TYPE" "$TUNNEL_DNS_LOG_PATH" "$since_ts" > "$all_records" 2>"${tmp_dir}/parse.err" || parse_rc=$?
    if [[ "$parse_rc" -ne 0 ]]; then
        local _reason
        if [[ "$TUNNEL_DNS_LOG_PATH" == "journalctl" ]]; then _reason="journal read failed, rc=$parse_rc"
        elif [[ ! -e "$TUNNEL_DNS_LOG_PATH" ]]; then _reason="not found"
        elif [[ ! -f "$TUNNEL_DNS_LOG_PATH" ]]; then _reason="not a regular file"
        elif [[ ! -r "$TUNNEL_DNS_LOG_PATH" ]]; then _reason="not readable"
        else _reason="parser failed, rc=$parse_rc"
        fi
        local _umsg="DNS log unavailable: ${TUNNEL_DNS_LOG_PATH} (${_reason})"
        echo "ERROR: ${_umsg}" >&2
        echo "$ts_human|ERROR|${_umsg}" >> "$log_file" 2>/dev/null || true
        return 1
    fi
    # v1.235: lines whose timestamp could not be read are left out of the window and
    # reported here, never silently counted or silently dropped.
    local _unparsed
    _unparsed=$(grep -m1 '^UNPARSED ' "${tmp_dir}/parse.err" 2>/dev/null || true)
    if [[ -n "$_unparsed" ]]; then
        [[ "$quiet" == "false" ]] && echo "WARNING: ${_unparsed#UNPARSED }" >&2
        echo "$ts_human|WARN|${_unparsed#UNPARSED }" >> "$log_file" 2>/dev/null || true
    fi
    # v1.239 BUG-TUNNEL-PARSERS-NEVER-REPORT-NXDOMAIN: where the log has no response
    # code, every query is scored as NOERROR — say so instead of implying "no NXDOMAIN".
    local _rcna
    _rcna=$(grep -m1 '^RCODE_UNAVAILABLE ' "${tmp_dir}/parse.err" 2>/dev/null || true)
    if [[ -n "$_rcna" ]]; then
        local _nmsg="NXDOMAIN signal unavailable for ${TUNNEL_DNS_TYPE} logs: ${_rcna#RCODE_UNAVAILABLE } (queries scored as NOERROR)"
        [[ "$quiet" == "false" ]] && echo "NOTE: ${_nmsg}"
        echo "$ts_human|WARN|${_nmsg}" >> "$log_file" 2>/dev/null || true
    fi

    local total_records
    total_records=$(wc -l < "$all_records" 2>/dev/null || echo "0")

    if [[ "$total_records" -eq 0 ]]; then
        [[ "$quiet" == "false" ]] && echo "No DNS queries found in scan interval"
        echo "$ts_human|INFO|Scan complete — 0 queries found" >> "$log_file" 2>/dev/null || true
        return 0
    fi

    [[ "$quiet" == "false" ]] && echo "Parsed $total_records DNS queries"

    # Filter excluded domains before splitting by IP
    if [[ -n "${NFTBAN_TUNNEL_EXCLUDE_DOMAINS:-}" ]]; then
        local filtered="${tmp_dir}/filtered.txt"
        while IFS='|' read -r src_ip qname qtype rcode; do
            if ! _tunnel_is_excluded_domain "$qname"; then
                echo "${src_ip}|${qname}|${qtype}|${rcode}"
            fi
        done < "$all_records" > "$filtered"
        mv "$filtered" "$all_records"
        total_records=$(wc -l < "$all_records" 2>/dev/null || echo "0")
    fi

    # Split records by source IP
    awk -F'|' '{print > ("'"$tmp_dir"'/" $1 ".records")}' "$all_records"

    # Score each source IP
    local scored=0 high_count=0 medium_count=0 low_count=0
    local state_dir
    state_dir=$(nftban_tunnel_state_dir)
    mkdir -p "$state_dir" 2>/dev/null || true

    for ip_file in "${tmp_dir}"/*.records; do
        [[ ! -f "$ip_file" ]] && continue
        local ip
        ip=$(basename "$ip_file" .records)

        # Skip excluded IPs
        if _tunnel_is_excluded_ip "$ip"; then
            continue
        fi

        # Compute signals
        local signals
        signals=$(nftban_tunnel_compute_signals "$ip_file")

        # Score
        local score
        score=$(nftban_tunnel_score_ip "$signals")

        # Level
        local level
        level=$(nftban_tunnel_score_level "$score")

        # Save state (even for NONE — allows tracking)
        nftban_tunnel_save_score "$ip" "$score" "$signals" "$level" "$ts"

        scored=$((scored + 1))

        case "$level" in
            HIGH)
                high_count=$((high_count + 1))
                echo "$ts_human|HIGH|ip=$ip score=$score signals=$signals" >> "$log_file" 2>/dev/null || true
                [[ "$quiet" == "false" ]] && printf "  HIGH  %-40s score=%d\n" "$ip" "$score"
                ;;
            MEDIUM)
                medium_count=$((medium_count + 1))
                echo "$ts_human|MEDIUM|ip=$ip score=$score signals=$signals" >> "$log_file" 2>/dev/null || true
                [[ "$quiet" == "false" ]] && printf "  MED   %-40s score=%d\n" "$ip" "$score"
                ;;
            LOW)
                low_count=$((low_count + 1))
                ;;
        esac
    done

    # Cleanup old state
    nftban_tunnel_cleanup_state

    # Summary log
    echo "$ts_human|INFO|Scan complete — $total_records queries, $scored IPs scored, HIGH=$high_count MED=$medium_count LOW=$low_count" >> "$log_file" 2>/dev/null || true

    if [[ "$quiet" == "false" ]]; then
        echo ""
        echo "Scan complete: $scored IPs scored"
        echo "  HIGH=$high_count  MEDIUM=$medium_count  LOW=$low_count"
    fi

    # Alert on HIGH if configured
    if [[ "$high_count" -gt 0 && "${NFTBAN_TUNNEL_ALERT_ON_HIGH:-YES}" == "YES" ]]; then
        _tunnel_maybe_alert "$high_count" "$ts"
    fi

    return 0
}

_tunnel_maybe_alert() {
    # Send alert if cooldown has elapsed
    local high_count="$1"
    local ts="$2"
    local state_dir
    state_dir=$(nftban_tunnel_state_dir)
    local cooldown_file="${state_dir}/.last_alert"
    local cooldown="${NFTBAN_TUNNEL_ALERT_COOLDOWN:-3600}"

    if [[ -f "$cooldown_file" ]]; then
        local last_alert
        last_alert=$(cat "$cooldown_file" 2>/dev/null || echo "0")
        nftban_uint_vars last_alert
        if [[ $((ts - last_alert)) -lt $cooldown ]]; then
            return 0  # Still in cooldown
        fi
    fi

    # Record alert time
    echo "$ts" > "${cooldown_file}.tmp" 2>/dev/null && mv -f "${cooldown_file}.tmp" "$cooldown_file" 2>/dev/null || true

    # A1 central-comms: submit the alert to the central authority (never a direct sendmail).
    # Module override NFTBAN_TUNNEL_ALERT_EMAIL → global NFTBAN_MAIL_RECIPIENT. On missing
    # recipient / unavailable authority the central path no-ops or spools; no side channel.
    local tun_override="${NFTBAN_TUNNEL_ALERT_EMAIL:-${NFTBAN_ALERT_EMAIL:-}}"
    if ! declare -F nftban_mail_alert >/dev/null 2>&1 && [[ -f "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" ]]; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR}/core/nftban_mail.sh" 2>/dev/null || true
    fi
    if declare -F nftban_mail_alert >/dev/null 2>&1; then
        local hostname
        hostname=$(hostname -f 2>/dev/null || hostname)
        local subject="[NFTBan] DNS Tunnel Suspicion — $high_count HIGH on $hostname"
        local body
        body=$(printf '%s\n' \
            "NFTBan Tunnel Suspicion Module detected $high_count HIGH-suspicion source(s)." \
            "This is advisory-only — no IPs have been blocked." \
            "" \
            "Run 'nftban tunnel top' on $hostname for details." \
            "" \
            "Time: $(date '+%Y-%m-%d %H:%M:%S')")
        nftban_mail_alert "$subject" "$body" "$tun_override" || true
    fi
}

# Export functions
export -f nftban_tunnel_load_config
export -f nftban_tunnel_compute_signals
export -f nftban_tunnel_score_ip
export -f nftban_tunnel_score_level
export -f nftban_tunnel_scan
export -f nftban_tunnel_save_score
export -f nftban_tunnel_load_scores
export -f nftban_tunnel_cleanup_state
export -f nftban_tunnel_state_dir
