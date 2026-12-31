#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_schema" meta:type="lib" meta:version="1.47.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Canonical nftables schema to prevent table structure drift"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"

set -Eeuo pipefail

# Prevent double-loading
[[ -n "${NFTBAN_NFT_SCHEMA_LOADED:-}" ]] && return 0
readonly NFTBAN_NFT_SCHEMA_LOADED=1

# =============================================================================
# CANONICAL NFTABLES ARCHITECTURE
# =============================================================================
#
# NFTBan uses SEPARATE IPv4/IPv6 TABLES (ip/ip6 families)
#
# WHY SEPARATE TABLES (ip/ip6) instead of COMBINED (inet)?
# --------------------------------------------------------
# ✅ Cleaner:      No _v4/_v6 suffixes on set names
# ✅ Simpler:      No ip/ip6 prefixes in rules (kernel knows family)
# ✅ Performance:  Kernel routes by family first anyway
# ✅ Port mgmt:    Each family has own directional port sets (tcp_ports_in/out, udp_ports_in/out)
# ✅ Maintenance:  Clear separation, easier to debug
# ✅ Efficiency:   No mixed-family lookups, direct routing
#
# WRONG APPROACH (inet dual-stack):
#   set blacklist_v4 { ... }   # Need suffix
#   set blacklist_v6 { ... }   # Need suffix
#   ip saddr @blacklist_v4     # Need ip prefix
#   ip6 saddr @blacklist_v6    # Need ip6 prefix
#
# CORRECT APPROACH (separate ip/ip6):
#   table ip nftban {
#     set blacklist { ... }    # Clean name
#     ip saddr @blacklist      # No prefix needed (implicit)
#   }
#   table ip6 nftban {
#     set blacklist { ... }    # Clean name
#     ip6 saddr @blacklist     # No prefix needed (implicit)
#   }
#
# =============================================================================
# CRITICAL: RULE ORDER IN INPUT CHAIN
# =============================================================================
#
# The order of rules in the input chain is SECURITY-CRITICAL!
# INCORRECT ORDER can allow banned IPs to bypass blocking.
#
# ✅ CORRECT ORDER (enforce bans BEFORE established connections):
#
# Priority  | Rule                          | Reason
# ----------|-------------------------------|----------------------------------
# 1.        | iif lo → accept               | Loopback always allowed (BEFORE invalid-drop, v1.217.0)
# 2.        | ct state invalid → drop       | Malformed packets (after loopback carve-out)
# 3.        | whitelist → accept            | Trusted IPs bypass all checks
# 4.        | blacklist → drop              | ⚠️ BEFORE established! (permanent + temporary with timeout)
# 5.        | ct state established → accept | ✅ NOW SAFE (after all bans)
# 6.        | ICMP → accept                 | Ping, etc.
# 7.        | CT limits → drop              | DDoS protection (rate/connection limits)
# 8.        | Services (SSH/HTTP) → accept  | Public services
# 9.        | default deny                  | Drop everything else
#
# ❌ SECURITY BUG: Placing "ct state established,related accept" BEFORE
#    blacklist checks allows attackers to keep connections after being banned!
#
# =============================================================================

# v1.229.13 Lane 2B-3: bounded non-whitespace predicate.
# Loaded soft, matching this file's existing tolerance for an absent lib file.
# The fallback body is BYTE-IDENTICAL to the canonical definition in
# lib/shell_predicates.sh. Without it an absent helper returns 127, the predicate
# evaluates FALSE, and a readable set dump is silently reported UNKNOWN.
# scripts/ci/check-predicate-loader-authority.sh enforces this pairing.
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/shell_predicates.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/shell_predicates.sh" 2>/dev/null || true
fi
declare -F nftban_has_non_whitespace >/dev/null 2>&1 || \
    nftban_has_non_whitespace() { [[ ${1-} =~ [^[:space:]] ]]; }


# =============================================================================
# TABLE: ip nftban (IPv4 PRIMARY TABLE)
# =============================================================================

readonly NFTBAN_TABLE_IPV4_FAMILY="ip"
readonly NFTBAN_TABLE_IPV4_NAME="nftban"
readonly NFTBAN_TABLE_IPV4="${NFTBAN_TABLE_IPV4_FAMILY} ${NFTBAN_TABLE_IPV4_NAME}"

# Sets in ip nftban (IPv4)
# =============================================================================
# v2.2 DUAL SET SCHEMA - Hash + Interval (v1.33.0)
# =============================================================================
# 3 IP sets + 4 directional port sets per table
# - Feeds, geoban → blacklist_ipv4 (interval set, CIDR aggregation)
# - Manual, auto-detect → blacklist_manual_ipv4 (hash set, O(1))
# - Temp bans use timeout parameter (auto-expire)
# - Source tracking done in daemon database
# =============================================================================
declare -g -A NFTBAN_IPV4_SETS=(
    # Whitelist - trusted IPs/networks (CIDR aggregated)
    ["whitelist_ipv4"]="ipv4_addr|interval|Trusted IPs/networks (auto-merge)"

    # Blacklist - Feed/geoban bans (CIDR aggregated, interval set)
    # Temp bans use timeout parameter (auto-expire)
    ["blacklist_ipv4"]="ipv4_addr|interval,timeout|Feed and geoban bans (CIDR aggregated, auto-merge)"

    # Blacklist Manual - Manual/auto-detect bans (hash set, O(1) performance)
    ["blacklist_manual_ipv4"]="ipv4_addr|timeout|Manual and auto-detect bans (hash O(1))"

    # HTTP campaign prefixes - BotScan cross-IP campaign /24 escalation (timed, HTTP/HTTPS only).
    # IPv4 only: IPv6 campaign enforcement is per-IP (blacklist_manual_ipv6), no subnet bans.
    ["campaign_prefix_ipv4"]="ipv4_addr|interval,timeout|BotScan HTTP campaign prefixes (timed, HTTP/HTTPS only)"

    # Directional port sets (v2.1 model)
    ["tcp_ports_in"]="inet_service||Allowed TCP ports (inbound)"
    ["tcp_ports_out"]="inet_service||Allowed TCP ports (outbound)"
    ["udp_ports_in"]="inet_service||Allowed UDP ports (inbound)"
    ["udp_ports_out"]="inet_service||Allowed UDP ports (outbound)"

    # SSH concurrent-connection-cap ports (v1.145 PR-A — set-driven ct-count dport)
    # The input chain's cap rule reads `tcp dport @ssh_ports ct count`,
    # so this set must exist alongside tcp_ports_in for the base ruleset to load.
    ["ssh_ports"]="inet_service||SSH ports for the set-driven concurrent-connection cap"

    # HTTP Bot Guard sets (v1.21.4 — always in base schema, empty when disabled)
    ["http_bot_suspect"]="ipv4_addr|timeout|Kernel-populated HTTP bot suspects"
    ["http_bot_pending"]="ipv4_addr|timeout|Awaiting bot classification"
    ["http_bot_allow"]="ipv4_addr|timeout|Verified allowed crawlers"
    ["http_bot_grey"]="ipv4_addr|timeout|Suspicious bots, throttled"
    ["http_bot_ban"]="ipv4_addr|timeout|Denied/malicious bots"
    ["http_bot_emergency"]="ipv4_addr|timeout|Emergency pressure blocks"

    # v1.41.0: Per-IP port access concat sets
    ["port_allow_tcp_ipv4"]="ipv4_addr . inet_service|timeout|Per-IP TCP port access (concat)"
    ["port_allow_udp_ipv4"]="ipv4_addr . inet_service|timeout|Per-IP UDP port access (concat)"
)

# Chains in ip nftban (IPv4)
# BASE CHAINS (mandatory - always present)
# PRIORITY 0: Standard filter priority (v1.18.0 schema consolidation)
declare -g -A NFTBAN_IPV4_CHAINS=(
    ["input"]="filter|input|0|drop|Main IPv4 input chain (priority 0: standard filter)"
    ["forward"]="filter|forward|0|drop|IPv4 forward chain (priority 0: standard filter)"
    ["output"]="filter|output|0|accept|IPv4 output chain"
)

# HELPER CHAINS (optional - modular protection features)
# These chains MAY exist when protection features are enabled
# If present, they MUST be called via "jump" from input chain AFTER ct state established
# Helper chains - reserved for nftables schema validation
# associative array consumed by schema validation modules
# shellcheck disable=SC2034
declare -g -A NFTBAN_IPV4_HELPER_CHAINS=(
    ["portscan_detection"]="optional|Port scan detection logging"
    ["ddos_protection"]="optional|DDoS protection (SYN flood, conn limits, rate limits)"
    ["http_bot_guard"]="optional|HTTP Bot Guard classification (v1.20.0)"
    # v1.39.0: Removed deprecated chains: synflood_protection, connlimit_protection,
    # portflood_protection, icmp_protection — all consolidated into ddos_protection
)

# =============================================================================
# TABLE: ip6 nftban (IPv6 PRIMARY TABLE)
# =============================================================================

readonly NFTBAN_TABLE_IPV6_FAMILY="ip6"
readonly NFTBAN_TABLE_IPV6_NAME="nftban"
readonly NFTBAN_TABLE_IPV6="${NFTBAN_TABLE_IPV6_FAMILY} ${NFTBAN_TABLE_IPV6_NAME}"

# Sets in ip6 nftban (IPv6)
# =============================================================================
# v2.2 DUAL SET SCHEMA - Same as IPv4 (hash + interval)
# =============================================================================
declare -g -A NFTBAN_IPV6_SETS=(
    # Whitelist - trusted IPv6/networks (CIDR aggregated)
    ["whitelist_ipv6"]="ipv6_addr|interval|Trusted IPv6/networks (auto-merge)"

    # Blacklist - Feed/geoban bans (CIDR aggregated, interval set)
    # Temp bans use timeout parameter (auto-expire)
    ["blacklist_ipv6"]="ipv6_addr|interval,timeout|Feed and geoban bans (CIDR aggregated, auto-merge)"

    # Blacklist Manual - Manual/auto-detect bans (hash set, O(1) performance)
    ["blacklist_manual_ipv6"]="ipv6_addr|timeout|Manual and auto-detect bans (hash O(1))"

    # Directional port sets (v2.1 model)
    ["tcp_ports_in"]="inet_service||Allowed TCP ports (inbound)"
    ["tcp_ports_out"]="inet_service||Allowed TCP ports (outbound)"
    ["udp_ports_in"]="inet_service||Allowed UDP ports (inbound)"
    ["udp_ports_out"]="inet_service||Allowed UDP ports (outbound)"

    # SSH concurrent-connection-cap ports (v1.145 PR-A — set-driven ct-count dport)
    # The input chain's cap rule reads `tcp dport @ssh_ports ct count`,
    # so this set must exist alongside tcp_ports_in for the base ruleset to load.
    ["ssh_ports"]="inet_service||SSH ports for the set-driven concurrent-connection cap"

    # HTTP Bot Guard sets (v1.21.4 — always in base schema, empty when disabled)
    ["http_bot_suspect6"]="ipv6_addr|timeout|Kernel-populated HTTP bot suspects"
    ["http_bot_pending6"]="ipv6_addr|timeout|Awaiting bot classification"
    ["http_bot_allow6"]="ipv6_addr|timeout|Verified allowed crawlers"
    ["http_bot_grey6"]="ipv6_addr|timeout|Suspicious bots, throttled"
    ["http_bot_ban6"]="ipv6_addr|timeout|Denied/malicious bots"
    ["http_bot_emergency6"]="ipv6_addr|timeout|Emergency pressure blocks"

    # v1.41.0: Per-IP port access concat sets
    ["port_allow_tcp_ipv6"]="ipv6_addr . inet_service|timeout|Per-IP TCP port access (concat)"
    ["port_allow_udp_ipv6"]="ipv6_addr . inet_service|timeout|Per-IP UDP port access (concat)"
)

# Chains in ip6 nftban (IPv6)
# BASE CHAINS (mandatory - always present)
# PRIORITY 0: Standard filter priority (v1.18.0 schema consolidation)
declare -g -A NFTBAN_IPV6_CHAINS=(
    ["input"]="filter|input|0|drop|Main IPv6 input chain (priority 0: standard filter)"
    ["forward"]="filter|forward|0|drop|IPv6 forward chain (priority 0: standard filter)"
    ["output"]="filter|output|0|accept|IPv6 output chain"
)

# HELPER CHAINS (optional - modular protection features)
# These chains MAY exist when protection features are enabled
# If present, they MUST be called via "jump" from input chain AFTER ct state established
# shellcheck disable=SC2034  # Schema data structure for validation
declare -g -A NFTBAN_IPV6_HELPER_CHAINS=(
    ["portscan_detection"]="optional|Port scan detection logging"
    ["ddos_protection"]="optional|DDoS protection (SYN flood, conn limits, rate limits)"
    ["http_bot_guard"]="optional|HTTP Bot Guard classification (v1.20.0)"
    # v1.39.0: Removed deprecated chains: synflood_protection, connlimit_protection,
    # portflood_protection, icmp_protection — all consolidated into ddos_protection
)

# =============================================================================
# OPTIONAL MODULE SETS (created by Go daemon when modules are enabled)
# =============================================================================
# These sets exist only when the corresponding protection module is enabled.
# Schema validation treats these as OPTIONAL (warning, not error).
#
# NOTE (v1.21.4): HTTP Bot Guard sets moved to required sets (NFTBAN_IPV4_SETS
# / NFTBAN_IPV6_SETS) — they are now part of the base nftables.conf schema.
# Empty sets cost nothing and prevent "No such file or directory" errors
# when botguard enable applies rules before sets exist.
# =============================================================================

# associative array reserved for future module-specific sets
# shellcheck disable=SC2034
declare -g -A NFTBAN_IPV4_MODULE_SETS=(
    # Currently empty — botguard sets moved to required sets in v1.21.4
    ["_placeholder"]="none|none|Placeholder for future module sets"
)

# associative array reserved for future module-specific sets
# shellcheck disable=SC2034
declare -g -A NFTBAN_IPV6_MODULE_SETS=(
    # Currently empty — botguard sets moved to required sets in v1.21.4
    ["_placeholder"]="none|none|Placeholder for future module sets"
)

# =============================================================================
# DEPRECATED TABLES (SHOULD NOT EXIST - LEGACY FROM UPGRADES)
# =============================================================================

declare -g -A NFTBAN_DEPRECATED_TABLES=(
    ["inet nftban"]="OLD: v0.6.0-beta single inet table (deprecated)"
    ["inet nftban_main"]="OLD: v0.6.x dual-table approach (deprecated)"
    ["inet nftban_runtime"]="OLD: v0.6.x runtime table (deprecated)"
)

# IPTABLES-NFT FOREIGN TABLES (created by iptables-nft translation layer)
# These shadow tables can conflict with native nftables when using DROP policies
declare -g -A NFTBAN_IPTABLES_NFT_TABLES=(
    ["ip filter"]="iptables-nft: created by iptables commands (cPanel, fail2ban, Docker)"
    ["ip nat"]="iptables-nft: NAT rules from iptables (Docker, port forwards)"
    ["ip raw"]="iptables-nft: raw table from iptables (conntrack bypass)"
    ["ip mangle"]="iptables-nft: mangle table from iptables (packet mangling)"
    ["ip6 filter"]="ip6tables-nft: created by ip6tables commands"
    ["ip6 nat"]="ip6tables-nft: IPv6 NAT rules from ip6tables"
    ["ip6 raw"]="ip6tables-nft: IPv6 raw table from ip6tables"
)

# =============================================================================
# CONNECTION TRACKING (CT) AND RATE LIMITS
# =============================================================================
#
# Connection tracking and rate limiting are ESSENTIAL for DDoS protection.
# These limits should be applied in the input chain BEFORE service rules.
#
# CT LIMITS — PER SOURCE IP as of v1.233.0:
# -----------------------------------------
# Purpose: cap the number of concurrent connections to a service, per source.
# ESTABLISHED connections count toward the cap. Exceeding it DROPs the packet —
# no log, no event, no detector input, so a CT limit never produces a ban.
#
# Scope is the NETWORK SOURCE ADDRESS: one address, both families. It is not
# per-prefix, per-account or per-vhost; nftables cannot see an HTTP Host header.
#
# ⛔ v1.233.0 CORRECTION. This block previously read "host-wide, NOT per source
# IP" and ended "Only a keyed `meter { ip saddr ct count ... }` would be
# per-source; NFTBan ships none." Both statements described the defect, not a
# design: NFTBan now ships SIX keyed sets (ssh/http/mail × v4/v6) plus DNS in
# the fragment path. A maintainer reading this block to learn the connlimit
# design was being taught the retired model by the schema reference itself.
#
# The shipped form keys the count into a named dynamic set, so each source gets
# its own allowance and one busy source cannot consume another's:
#
#   ct state new tcp dport @ssh_ports \
#     add @connlimit_ssh_v4 { ip saddr ct count over 15 } drop comment "SSH: max 15 concurrent PER SOURCE"
#
#   ct state new tcp dport { 80, 443 } \
#     add @connlimit_http_v4 { ip saddr ct count over 200 } drop comment "HTTP: max 200 concurrent PER SOURCE"
#
# The set carries an explicit `size` and fails OPEN for NEW sources once full;
# sources already tracked stay governed. `ct count` and `timeout` cannot be
# combined — the kernel rejects that on the RULE, not on the set declaration.
# The rules are PROJECTED from cli/lib/nftban/data/connlimit-services.tsv by
# scripts/ci/gen-connlimit-projection.sh — edit the declaration, not this text.
#
# A bare `ct count over N`, with no `ip saddr` key, shares one count across every
# source matching the rule. That is the pre-v1.233.0 form and must not return.
#
#   ct state new tcp dport @tcp_ports_in \
#     meter syn_flood { ip saddr limit rate 100/second burst 200 } accept
#
# RATE LIMITS (connection rate per IP):
# --------------------------------------
# Purpose: Limit NEW connection rate per IP to prevent flood attacks
#
# Example rules:
#   tcp flags syn ct state new \
#     limit rate 100/second burst 200 packets \
#     log prefix "nftban: portscan: "
#
#   tcp flags syn ct state new \
#     meter syn_rate { ip saddr limit rate 10/second burst 20 } accept
#
# CONNECTION STATE TRACKING:
# --------------------------
# CRITICAL: "ct state established,related accept" MUST come AFTER all ban checks!
# See RULE ORDER section above for correct placement.
#
# Global connection limits (optional):
#   ct state new limit rate 1000/second burst 2000 accept
#
# =============================================================================
# HELPER CHAINS (OPTIONAL MODULAR PROTECTION)
# =============================================================================
#
# NFTBan v1.0.0+ supports OPTIONAL helper chains for modular protection features.
#
# ARCHITECTURE:
# -------------
# Base chains (input, forward, output) = MANDATORY (always present)
# Helper chains (portscan_detection, ddos_protection) = OPTIONAL (created by enable commands)
#
# HELPER CHAIN LIFECYCLE:
# -----------------------
# 1. nftban portscan enable:
#    - Creates chain "portscan_detection" with logging rules
#    - Adds "jump portscan_detection" to input chain (after ct state established)
#
# 2. nftban portscan disable:
#    - Removes jump rule from input chain
#    - Deletes "portscan_detection" chain
#
# STATUS CHECKING:
# ----------------
# Enabled  = chain exists AND jump rule present in input
# Disabled = chain absent OR jump rule absent
#
# JUMP RULE PLACEMENT:
# --------------------
# Helper chains MUST be called from input chain in this order:
# 1. After: ct state established,related accept
# 2. Before: ICMP rules
# 3. Before: Service rules (tcp dport @tcp_ports_in)
#
# Example input chain with helper chains:
#
#   chain input {
#       type filter hook input priority 0; policy drop;
#       iif "lo" accept
#       ct state invalid drop
#       ip saddr @whitelist_ipv4 accept
#       ip saddr @blacklist_ipv4 drop
#       ct state established,related accept
#
#       # Helper chain jumps (if enabled)
#       jump ddos_protection comment "DDoS protection module"
#       jump portscan_detection comment "Portscan detection module"
#
#       # Service rules
#       ip protocol icmp icmp type { ... } accept
#       tcp dport @tcp_ports_in ct state new accept
#       udp dport @udp_ports_in ct state new accept
#       drop
#   }
#
# HELPER CHAIN: portscan_detection
# ---------------------------------
# Purpose: Log connection attempts for portscan analysis
# Rules:
#   tcp flags syn ct state new limit rate 10/minute burst 20 \
#       log prefix "nftban: portscan: "
#   return
#
# HELPER CHAIN: ddos_protection
# ------------------------------
# Purpose: Rate limiting and connection limits
# Rules:
#   # SYN flood protection
#   tcp flags syn tcp dport @tcp_ports_in \
#       meter syn_flood { ip saddr limit rate 10/second burst 20 } return
#   tcp flags syn tcp dport @tcp_ports_in drop
#
#   # Connection limits per service
#   tcp dport 22 ct state new ct count over 5 drop
#   tcp dport { 80, 443 } ct state new ct count over 50 drop
#
#   # ICMP rate limit
#   ip protocol icmp limit rate 10/second burst 20 return
#   ip protocol icmp drop
#
#   return
#
# =============================================================================
# PORT MANAGEMENT
# =============================================================================
#
# Port sets define which services are exposed to the internet.
# Each family (ip/ip6) has its own directional port sets.
#
# SET DEFINITIONS (v2.1 directional model):
# -----------------------------------------
# tcp_ports_in:  Inbound TCP services (SSH, HTTP, HTTPS, custom)
# tcp_ports_out: Outbound TCP services (DNS, API calls, custom)
# udp_ports_in:  Inbound UDP services (DNS, NTP, custom)
# udp_ports_out: Outbound UDP services (DNS, NTP, VPN, custom)
#
# ADVANTAGES OF PORT SETS:
# -------------------------
# ✅ Dynamic updates: Add/remove ports without firewall reload
# ✅ Atomic changes: Port list updates are atomic operations
# ✅ Cleaner rules: Single rule "tcp dport @tcp_ports_in accept"
# ✅ Less error-prone: No need to duplicate port lists across rules
#
# EXAMPLE USAGE IN INPUT CHAIN:
# ------------------------------
# tcp dport @tcp_ports_in ct state new ct count over 50 drop comment "CT limit"
# tcp dport @tcp_ports_in accept comment "TCP services"
# udp dport @udp_ports_in accept comment "UDP services"
#
# RUNTIME MANAGEMENT:
# -------------------
# Add port:    nft add element ip nftban tcp_ports_in { 8080 }
# Remove port: nft delete element ip nftban tcp_ports_in { 8080 }
# List ports:  nft list set ip nftban tcp_ports_in
#
# DEFAULT PORTS:
# --------------
# TCP: 22 (SSH), 80 (HTTP), 443 (HTTPS)
# UDP: (empty by default, add as needed)
#
# =============================================================================
# v1.18.0 AUTO BAN ARCHITECTURE
# =============================================================================
# v2.1 UNIFIED BLACKLIST ARCHITECTURE
# =============================================================================
#
# All ban sources (feeds, geoban, auto-detect, manual) go to:
#   - blacklist_ipv4 in "ip nftban" table
#   - blacklist_ipv6 in "ip6 nftban" table
#
# Temp bans use timeout flag (auto-expire).
# Source tracking done in daemon database, NOT separate nft sets.
#
# Benefits:
#   - CIDR aggregation (lower memory)
#   - No IP duplicates across sets
#   - Faster lookup (single set)
#   - Simpler validation
# =============================================================================

# =============================================================================
# VALIDATION FUNCTIONS
# =============================================================================

nftban_nft_validate_tables() {
    # Check if required tables exist
    # Returns: 0 if valid, 1 if invalid

    local status=0
    local existing_tables
    existing_tables=$(nft list tables 2>/dev/null)
    existing_tables=$'\n'"$existing_tables"$'\n'

    # Check required tables
    if [[ "$existing_tables" != *$'\n'"table ${NFTBAN_TABLE_IPV4}"$'\n'* ]]; then
        echo "ERROR: Missing required table: ${NFTBAN_TABLE_IPV4}" >&2
        status=1
    fi

    if [[ "$existing_tables" != *$'\n'"table ${NFTBAN_TABLE_IPV6}"$'\n'* ]]; then
        echo "WARNING: Missing IPv6 table: ${NFTBAN_TABLE_IPV6}" >&2
        echo "  (IPv6 support disabled)" >&2
    fi

    # Check for deprecated tables
    for deprecated_table in "${!NFTBAN_DEPRECATED_TABLES[@]}"; do
        if [[ "$existing_tables" == *$'\n'"table ${deprecated_table}"$'\n'* ]]; then
            echo "INFO: Legacy table exists: ${deprecated_table}" >&2
            echo "  Reason: ${NFTBAN_DEPRECATED_TABLES[$deprecated_table]}" >&2
            echo "  Action: Can be removed after migration to ip/ip6 tables" >&2
        fi
    done

    # v1.40.0: Check for iptables-nft foreign tables
    for foreign_table in "${!NFTBAN_IPTABLES_NFT_TABLES[@]}"; do
        if [[ "$existing_tables" == *$'\n'"table ${foreign_table}"$'\n'* ]]; then
            echo "WARNING: iptables-nft table detected: ${foreign_table}" >&2
            echo "  Source: ${NFTBAN_IPTABLES_NFT_TABLES[$foreign_table]}" >&2
            echo "  Action: iptables -F && iptables -X (if not needed)" >&2
        fi
    done

    return $status
}

# _nftban_nft_table_facts (v1.243): what the checks below need, from ONE read per table in place of up
# to three `nft list` calls per set (each prints all entries of the set). One line per object:
#   <ip|ip6>|set|<name>|<type>|<flags>      <ip|ip6>|chain|<name>|<policy>|
# A table that is absent or cannot be read gives no line: all its sets and chains are then missing.
_nftban_nft_table_facts() {
    local fam
    for fam in ip ip6; do
        { nft list table "$fam" nftban 2>/dev/null || true; } | awk -v fam="$fam" '
            function flush() { if (kind != "") print fam "|" kind "|" name "|" a "|" b; kind = "" }
            /^\t(set|chain) / { flush(); kind = $1; name = $2; a = b = ""; n = 0; next }
            /^\t}/ || /^}/ { flush(); next }
            kind == "" { next }
            { n++ }
            kind == "set" && a == "" && match($0, /type [a-z0-9_ .]+/) { a = substr($0, RSTART + 5, RLENGTH - 5); sub(/ *$/, "", a) }
            kind == "set" && b == "" && match($0, /flags [a-z,]+/) { b = substr($0, RSTART + 6, RLENGTH - 6) }
            kind == "chain" && n == 1 && match($0, /policy [a-z]+/) { a = substr($0, RSTART + 7, RLENGTH - 7) }
            END { flush() }'
    done
    return 0
}

# Fills the caller's associative array _nft_have ("<family> <set|chain> <name>" -> "<field>|<field>"),
# from $_NFTBAN_NFT_FACTS when a caller of several checks has read the tables already.
_nftban_nft_facts_load() {
    local fam kind name rest
    while IFS='|' read -r fam kind name rest; do
        [[ -n "$name" ]] && _nft_have["$fam $kind $name"]="$rest"
    done <<< "${_NFTBAN_NFT_FACTS-$(_nftban_nft_table_facts)}"
    return 0
}

nftban_nft_validate_sets() {
    # Check if required sets exist in correct tables
    # Returns: 0 if valid, 1 if invalid

    local status=0
    local -A _nft_have=()
    _nftban_nft_facts_load

    # Validate IPv4 table sets
    for set_name in "${!NFTBAN_IPV4_SETS[@]}"; do
        if [[ -z "${_nft_have[ip set $set_name]+x}" ]]; then
            echo "ERROR: Missing set in ${NFTBAN_TABLE_IPV4}: $set_name" >&2
            status=1
        fi
    done

    # Validate IPv6 table sets (warn only)
    for set_name in "${!NFTBAN_IPV6_SETS[@]}"; do
        if [[ -z "${_nft_have[ip6 set $set_name]+x}" ]]; then
            echo "WARNING: Missing set in ${NFTBAN_TABLE_IPV6}: $set_name" >&2
        fi
    done

    # Validate optional module sets (warning only — these sets exist only when module is enabled)
    for set_name in "${!NFTBAN_IPV4_MODULE_SETS[@]}"; do
        if [[ -z "${_nft_have[ip set $set_name]+x}" ]]; then
            echo "INFO: Optional module set not present in ${NFTBAN_TABLE_IPV4}: $set_name" >&2
        fi
    done
    for set_name in "${!NFTBAN_IPV6_MODULE_SETS[@]}"; do
        if [[ -z "${_nft_have[ip6 set $set_name]+x}" ]]; then
            echo "INFO: Optional module set not present in ${NFTBAN_TABLE_IPV6}: $set_name" >&2
        fi
    done

    return $status
}

nftban_nft_get_table_for_ip() {
    # Determine which table to use for a given IP
    # Args: $1 = IP address
    # Returns: table name (e.g., "ip nftban" or "ip6 nftban")

    local ip="$1"

    if [[ "$ip" == *:* ]]; then
        echo "${NFTBAN_TABLE_IPV6}"
    else
        echo "${NFTBAN_TABLE_IPV4}"
    fi
}

nftban_nft_get_set_name() {
    # Get the correct set name for an IP and operation
    # Args: $1 = IP address, $2 = operation/source
    # Returns: set name
    #
    # v2.1 Architecture: All bans go to unified blacklist
    # Source tracking done in daemon database

    local ip="$1"
    local operation="$2"
    local suffix

    # Determine suffix based on IP version
    if [[ "$ip" == *:* ]]; then
        suffix="ipv6"
    else
        suffix="ipv4"
    fi

    case "$operation" in
        # Whitelist operations
        whitelist|trust)
            echo "whitelist_${suffix}"
            ;;
        # v1.33.0: Bulk sources stay in interval set (CIDR aggregation)
        feeds|geoban|country)
            echo "blacklist_${suffix}"
            ;;
        # v1.33.0: Manual/auto-detect sources go to hash set (O(1))
        login|portscan|ddos|suricata|auto|manual|cli|ban|unban|blacklist|tempban|*)
            echo "blacklist_manual_${suffix}"
            ;;
    esac
}

# =============================================================================
# FAST SET COUNTING FUNCTIONS
# =============================================================================
# These functions use nft JSON output for O(1) element counting
# instead of slow grep -oP regex parsing which is O(n)
#
# PERFORMANCE COMPARISON (with 4474 IPs):
#   SLOW: nft list set ... | grep -oP '\d+\.\d+\.\d+\.\d+' | wc -l  → 28 seconds
#   FAST: nft -j list set ... | jq '.nftables[1].set.elem | length' → 0.05 seconds
# =============================================================================

# -----------------------------------------------------------------------------
# THREE-VALUED COUNT ARITHMETIC (v1.231.0 — P1S-C shell half)
# -----------------------------------------------------------------------------
# Every nftban_nft_count_* function below emits EITHER a decimal integer OR the
# literal string UNKNOWN. UNKNOWN means "the kernel could not be read", which is
# NOT the same claim as "the set is empty".
#
# ⛔ NEVER feed such a value to `$(( ))` directly. Bash arithmetic resolves a
#    bare identifier as a VARIABLE NAME, so the string UNKNOWN is looked up as
#    $UNKNOWN. MEASURED on bash 5.3.9(1)-release:
#
#      set -Eo pipefail : $((UNKNOWN + UNKNOWN))  -> 0      (silent false zero)
#      set -Eo pipefail : $((1510 + UNKNOWN))     -> 1510   (silent UNDERCOUNT)
#      set -Eeuo pipefail: $((UNKNOWN + UNKNOWN)) -> aborts the caller with
#                          "UNKNOWN: unbound variable", exit 1
#
#    All three launder "could not read" into something else, and which one you
#    get depends on the CALLER's shell options rather than on the kernel. The
#    sourced libraries here set `set -Eeuo pipefail` process-wide, so a caller
#    cannot rely on either arm.
#
# ⛔ NEVER interpolate such a value into JSON. `"ipv4": UNKNOWN` is not valid
#    JSON; the document fails to parse and every downstream `// 0` default then
#    manufactures the same zero by a longer route.
#
# Use nftban_count_is_known() to branch, and nftban_count_sum() to add.
# -----------------------------------------------------------------------------

# nftban_count_is_known — true iff the value is an established decimal count.
# Usage: if nftban_count_is_known "$c"; then ... else ...UNKNOWN path... fi
nftban_count_is_known() {
    [[ ${1-} =~ ^[0-9]+$ ]]
}

# nftban_count_sum — add counts that may be UNKNOWN.
# Emits the integer sum, or UNKNOWN if ANY operand is not an established count.
# UNKNOWN is ABSORBING: a total that silently omits an unreadable component is
# a fabricated total, not a partial one. With zero arguments the sum is 0.
nftban_count_sum() {
    local _t=0 _v
    for _v in "$@"; do
        nftban_count_is_known "$_v" || { echo "UNKNOWN"; return 0; }
        _t=$(( _t + _v ))
    done
    echo "$_t"
}

# nftban_count_json — render a count as a JSON value.
# An established count renders as a JSON number; UNKNOWN renders as JSON `null`,
# which is the only in-band way to say "no value was established" while keeping
# the document parseable. Consumers MUST test for null rather than applying a
# `// 0` default, which would re-manufacture the false zero.
# nftban_count_delta — subtract counts that may be UNKNOWN.
# Emits the integer difference, or UNKNOWN if EITHER operand is not an
# established count. Like nftban_count_sum, UNKNOWN is ABSORBING: a delta
# computed against an unreadable baseline is a fabricated delta, not a
# partial one. Callers MUST NOT substitute 0 for an unknown operand —
# `${x:-0}` does not help, because "UNKNOWN" is non-empty and passes straight
# through it into the arithmetic that aborts.
nftban_count_delta() {
    nftban_count_is_known "${1-}" && nftban_count_is_known "${2-}" || { printf 'UNKNOWN'; return 0; }
    printf '%s' "$(( $1 - $2 ))"
}

nftban_count_json() {
    if nftban_count_is_known "${1-}"; then printf '%s' "$1"; else printf 'null'; fi
}

nftban_nft_count_set() {
    # Fast count of elements in an nftables set using JSON API
    # Usage: nftban_nft_count_set <family> <table> <set>
    # Returns: Number of elements (integer)
    #
    # Example: nftban_nft_count_set ip nftban blacklist_ipv4

    local family="${1:-ip}"
    local table="${2:-nftban}"
    local set="${3:-blacklist_ipv4}"

    # Use JSON output for fast O(1) counting.
    #
    # Two defects fixed in v1.228.9:
    #  - the query indexed `.nftables[1]` POSITIONALLY. That assumes exactly one
    #    object (metainfo) precedes the set, which is not guaranteed across nft
    #    versions; on a document with a different prologue it selects the wrong
    #    object and yields 0. The defensive form selects BY SHAPE.
    #  - a failed or unparseable read fell back to 0, so an unreadable set was
    #    indistinguishable from an empty one. This is the headline "Banned IPs"
    #    figure, so that zero reads as "nothing is banned".
    #
    # Emits an integer, or UNKNOWN when the count could not be established.
    # Callers MUST branch on UNKNOWN and never coerce it back to 0.
    if command -v jq &>/dev/null; then
        local _json _count
        _json=$(nft -j list set "$family" "$table" "$set" 2>/dev/null) || { echo "UNKNOWN"; return 0; }
        nftban_has_non_whitespace "$_json" || { echo "UNKNOWN"; return 0; }
        _count=$(printf '%s' "$_json" | jq -r '[.nftables[]? | select(.set?) | .set.elem[]?] | length' 2>/dev/null)
        [[ "$_count" =~ ^[0-9]+$ ]] || { echo "UNKNOWN"; return 0; }
        echo "$_count"
    else
        # Fallback: count commas (still faster than regex)
        local output
        output=$(nft list set "$family" "$table" "$set" 2>/dev/null) || { echo "UNKNOWN"; return 0; }
        if ! nftban_has_non_whitespace "$output"; then
            # rc=0 with no output is not an empty set: `nft list set` prints the
            # set scaffolding for a set it can actually see.
            echo "UNKNOWN"
        else
            # Count elements by counting commas + 1 (if has elements)
            local comma_count
            comma_count=$(echo "$output" | grep -o "," | wc -l)
            if [[ "$comma_count" -eq 0 ]]; then
                # Check if there's at least one element
                if echo "$output" | grep >/dev/null "elements"; then
                    echo "1"
                else
                    echo "0"
                fi
            else
                echo "$((comma_count + 1))"
            fi
        fi
    fi
}

# nftban_nft_ban_entries — ban SET ENTRIES of one family, one producer per meaning.
# v1.241 R4/R7 (COUNT-MECH-INDEPENDENT-PARSERS-DISAGREE, OPEN_NFT_TRUTH_AND_COUNT_SINGLE_AUTHORITY):
# blacklist count, sync status, snapshot, zabbix and the report email each had their
# own text parser, read only the feed set, and `grep -c elements` gave 1 for any
# non-empty set. The set list is the one `nftban status` sums for "Ban entries":
#   feeds    = blacklist_ipv4 / blacklist_ipv6
#   manual   = blacklist_manual_ipv4 / blacklist_manual_ipv6 (admin AND module bans)
#   campaign = campaign_prefix_ipv4 (IPv4 only; counted when the set can be read,
#              "-" when it is absent, as status does)
# Usage:  IFS=' ' read -r feeds manual campaign total <<< "$(nftban_nft_ban_entries ipv4)"
#         (IFS=' ' matters: lib/strict.sh sets IFS=$'\n\t' for the CLI.)
# Prints four fields; each count is an integer or UNKNOWN (UNKNOWN is absorbing in
# total). These are set entries: a prefix or range counts once.
nftban_nft_ban_entries() {
    local fam=ip sfx=ipv4 feeds manual campaign="-" total
    if [[ "${1:-ipv4}" == "ipv6" ]]; then fam=ip6; sfx=ipv6; fi
    feeds=$(nftban_nft_count_set "$fam" nftban "blacklist_${sfx}")
    manual=$(nftban_nft_count_set "$fam" nftban "blacklist_manual_${sfx}")
    if [[ "$sfx" == "ipv4" ]]; then
        campaign=$(nftban_nft_count_set ip nftban campaign_prefix_ipv4)
        nftban_count_is_known "$campaign" || campaign="-"
    fi
    if [[ "$campaign" == "-" ]]; then
        total=$(nftban_count_sum "$feeds" "$manual")
    else
        total=$(nftban_count_sum "$feeds" "$manual" "$campaign")
    fi
    printf '%s %s %s %s\n' "$feeds" "$manual" "$campaign" "$total"
}

# =============================================================================
# NFT JSON NORMALIZATION WRAPPER (v1.47.0 — cross-distro compatibility)
# =============================================================================
# nft JSON output format varies between versions:
#   nft 1.0.2 (Ubuntu 22.04): .elem may be array, object, or absent
#   nft 1.0.9 (AL9, Ubuntu 24.04): Normalized but slightly different nesting
#   nft 1.1.x (Debian 13/14): Most stable
#
# This wrapper normalizes all variants to a reliable integer count.
# All callers MUST use this instead of inline nft -j | jq parsing.
# =============================================================================

nftban_nft_count_set_elements() {
    # Count elements in an nft set using JSON API with cross-version normalization
    # Usage: nftban_nft_count_set_elements <family> <table> <set>
    # Returns: Integer count, or UNKNOWN when the count could not be established.
    #          (Pre-v1.231.0 this said "0 on error/empty" and the code agreed —
    #           that conflation IS the defect this function now avoids.)
    #
    # This is the CANONICAL way to count set elements across all nft versions.
    # Unlike nftban_nft_count_set() which uses .nftables[1].set.elem (position-based),
    # this uses a defensive jq query that handles all known JSON variants.

    local family="${1:-ip}"
    local table="${2:-nftban}"
    local set_name="${3:-blacklist_ipv4}"

    if ! command -v jq &>/dev/null; then
        # Fallback to existing count function (text-based)
        nftban_nft_count_set "$family" "$table" "$set_name"
        return
    fi

    local json_output
    # A failed read is not an empty set. This count feeds set-size health
    # thresholds, so a fabricated 0 reports a 500k set as healthily small.
    json_output=$(nft -j list set "$family" "$table" "$set_name" 2>/dev/null) || { echo "UNKNOWN"; return; }
    nftban_has_non_whitespace "$json_output" || { echo "UNKNOWN"; return; }

    # Defensive jq: iterate all objects, find .set, count .elem
    # Works across nft 1.0.2 through 1.1.x:
    #   - .elem may be array (normal), absent (empty set), or nested differently
    #   - .nftables[] may have metainfo objects before the set object
    #   - Use select(.set?) to skip non-set objects (metainfo, etc.)
    # A jq failure means the document could not be understood, which is not a
    # statement about how many elements the set holds. Falling back to 0 here
    # made a malformed/unexpected nft JSON dialect indistinguishable from an
    # empty set — the same false zero the read-failure path above guards.
    local count
    count=$(echo "$json_output" | jq -r '
        [.nftables[] | select(.set?) | .set.elem[]? // empty] | length
    ' 2>/dev/null) || { echo "UNKNOWN"; return; }

    # ⛔ INLINE regex, deliberately NOT nftban_count_is_known. This is a PER-SET
    #    primitive and must stay self-contained: perset_predicate_v1229_13_test
    #    drives it by extracting this single function body, and callers may
    #    source it without the rest of the library. A helper call here made a
    #    READABLE set report UNKNOWN whenever the helper was not in scope —
    #    trading one false answer for another. Helper use belongs to the
    #    aggregate/JSON layers below, which always run with the file sourced.
    [[ "$count" =~ ^[0-9]+$ ]] || { echo "UNKNOWN"; return; }
    echo "$count"
}

# =============================================================================
# CACHED SET COUNTING (v1.32.0 — reads daemon cache, 0 kernel calls)
# =============================================================================
# The daemon maintains exact in-memory counters updated on every add/delete/flush.
# Cache file: /run/nftban/set_counts.json (atomic writes, max once per 10s)
#
# Use nftban_nft_count_set_cached() for routine monitoring/display.
# Use nftban_nft_count_set() only for --verify (direct kernel truth).
# =============================================================================

readonly _NFTBAN_SET_COUNTS_CACHE="/run/nftban/set_counts.json"

# nftban_nft_count_set_cached — read count from daemon cache (0 kernel calls)
# Usage: nftban_nft_count_set_cached <set_name>
# Falls back to kernel count if cache is missing/stale (daemon not running)
nftban_nft_count_set_cached() {
    local set_name="${1:?set_name required}"

    # Try cache first
    if [[ -f "$_NFTBAN_SET_COUNTS_CACHE" ]]; then
        # Validate cache freshness (max 120s stale)
        local cache_age
        cache_age=$(( $(date +%s) - $(stat -c %Y "$_NFTBAN_SET_COUNTS_CACHE" 2>/dev/null || echo 0) ))
        if [[ "$cache_age" -lt 120 ]]; then
            # v1.231.0: the cache is a file the daemon writes; a truncated or
            # half-written document can yield a non-numeric field. Emitting it
            # verbatim put a non-count into callers that then did arithmetic on
            # it. Only an established integer is accepted; anything else falls
            # through to the kernel read below rather than being published.
            local count
            count=$(jq -r --arg s "$set_name" '.sets[$s].count // empty' "$_NFTBAN_SET_COUNTS_CACHE" 2>/dev/null)
            # Inline regex, not the helper — per-set primitive, see the note in
            # nftban_nft_count_set_elements.
            if [[ "$count" =~ ^[0-9]+$ ]]; then
                echo "$count"
                return 0
            fi
        fi
    fi

    # Fallback: direct kernel count (daemon not running or set not tracked)
    # Determine family from set name suffix
    local family="ip"
    if [[ "$set_name" == *"_ipv6" || "$set_name" == *"6" ]]; then
        family="ip6"
    fi
    nftban_nft_count_set "$family" nftban "$set_name"
}

# nftban_nft_count_all_sets_cached — read all counts from daemon cache (0 kernel calls)
# Returns: Daemon snapshot JSON (different format from nftban_nft_count_all_sets)
#   { "timestamp": "...", "daemon_pid": N, "scale_mode": "...",
#     "sets": { "set_name": { "count": N, "scale": "...", "display": "..." } } }
# Falls back to kernel counting (old format) if cache unavailable
nftban_nft_count_all_sets_cached() {
    # Try cache first — single file read, no kernel calls
    if [[ -f "$_NFTBAN_SET_COUNTS_CACHE" ]]; then
        local cache_age
        cache_age=$(( $(date +%s) - $(stat -c %Y "$_NFTBAN_SET_COUNTS_CACHE" 2>/dev/null || echo 0) ))
        if [[ "$cache_age" -lt 120 ]]; then
            # Validate daemon PID is still alive
            local dpid
            dpid=$(jq -r '.daemon_pid // 0' "$_NFTBAN_SET_COUNTS_CACHE" 2>/dev/null)
            if [[ "$dpid" =~ ^[0123456789]{1,18}$ && "$dpid" -gt 0 ]] && kill -0 "$dpid" 2>/dev/null; then
                cat "$_NFTBAN_SET_COUNTS_CACHE"
                return 0
            fi
        fi
    fi

    # Fallback: kernel counting (expensive but necessary if daemon is down)
    nftban_nft_count_all_sets
}

nftban_nft_count_set_with_timeout() {
    # Count elements with timeout attribute (temporary bans)
    # Usage: nftban_nft_count_set_with_timeout <family> <table> <set>

    local family="${1:-ip}"
    local table="${2:-nftban}"
    local set="${3:-blacklist_ipv4}"

    # ⛔ Not a membership count: it counts timed elements only, for the perm/temp split.
    #
    # v1.237 (BUG-STATS-TIMED-MANUAL-BANS-COUNTED-AS-PERMANENT): this used to count LINES containing
    # "timeout". nft prints several elements per line ("a timeout 1h expires …, b timeout 1d …"), and
    # the "flags …timeout" declaration line matched too. It now counts each element's "timeout <n>"
    # from the `elements =` line on, so a declaration cannot match. Text, not `nft -j`: this streams,
    # and the exporter (MemoryMax=128M) reads the large feed interval sets with it every cycle.
    #
    # v1.231.0: separate "nft could not be read" from "no timeout elements".
    # The old form ran the read inside a pipeline whose exit status belonged to
    # grep, so a failed or absent read landed on `|| true` and emitted 0 — an
    # unreadable set reported as holding zero temporary bans, which the exporter
    # then subtracted to present every ban as permanent.
    local _raw _twc
    _raw=$(nft list set "$family" "$table" "$set" 2>/dev/null) || { echo "UNKNOWN"; return 0; }
    nftban_has_non_whitespace "$_raw" || { echo "UNKNOWN"; return 0; }
    _twc=$(printf '%s\n' "$_raw" | awk '/elements = /{e=1} e{n+=gsub(/timeout [0-9]/, "&")} END{print n+0}')
    # Inline regex, not the helper — per-set primitive, see the note in
    # nftban_nft_count_set_elements.
    [[ "$_twc" =~ ^[0-9]+$ ]] || { echo "UNKNOWN"; return 0; }
    echo "$_twc"
}

nftban_nft_count_blacklist() {
    # Fast count of blacklist elements (IPv4 + IPv6)
    # v1.33.0: Counts both hash (manual) and interval (feeds) sets
    # Returns: "ipv4_count ipv6_count total_count"

    # Any field may be UNKNOWN. UNKNOWN is absorbing (see nftban_count_sum):
    # "Banned IPs" is the headline enforcement figure, so a total that quietly
    # drops an unreadable set reads as "fewer IPs are banned than really are".
    local v4_interval v4_manual v6_interval v6_manual v4_count v6_count
    v4_interval=$(nftban_nft_count_set ip nftban blacklist_ipv4)
    v4_manual=$(nftban_nft_count_set ip nftban blacklist_manual_ipv4)
    v6_interval=$(nftban_nft_count_set ip6 nftban blacklist_ipv6)
    v6_manual=$(nftban_nft_count_set ip6 nftban blacklist_manual_ipv6)
    v4_count=$(nftban_count_sum "$v4_interval" "$v4_manual")
    v6_count=$(nftban_count_sum "$v6_interval" "$v6_manual")

    echo "$v4_count $v6_count $(nftban_count_sum "$v4_count" "$v6_count")"
}

nftban_nft_count_whitelist() {
    # Fast count of whitelist elements (IPv4 + IPv6)
    # Returns: "ipv4_count ipv6_count total_count"

    local v4_count v6_count
    v4_count=$(nftban_nft_count_set ip nftban whitelist_ipv4)
    v6_count=$(nftban_nft_count_set ip6 nftban whitelist_ipv6)

    echo "$v4_count $v6_count $(nftban_count_sum "$v4_count" "$v6_count")"
}

nftban_nft_count_all_sets() {
    # Get counts for all v2.1 sets in one call
    # Returns JSON with all counts for efficient batch operations and unified metrics
    # v2.1: Only whitelist + blacklist (all bans unified)

    # Core IP sets (v1.33.0: interval + hash sets)
    local bl_v4 bl_v6 wl_v4 wl_v6 bl_manual_v4 bl_manual_v6
    bl_v4=$(nftban_nft_count_set ip nftban blacklist_ipv4 2>/dev/null || echo 0)
    bl_v6=$(nftban_nft_count_set ip6 nftban blacklist_ipv6 2>/dev/null || echo 0)
    bl_manual_v4=$(nftban_nft_count_set ip nftban blacklist_manual_ipv4 2>/dev/null || echo 0)
    bl_manual_v6=$(nftban_nft_count_set ip6 nftban blacklist_manual_ipv6 2>/dev/null || echo 0)
    wl_v4=$(nftban_nft_count_set ip nftban whitelist_ipv4 2>/dev/null || echo 0)
    wl_v6=$(nftban_nft_count_set ip6 nftban whitelist_ipv6 2>/dev/null || echo 0)

    # Directional port sets (v2.1)
    local tcp_in tcp_out udp_in udp_out
    tcp_in=$(nftban_nft_count_set ip nftban tcp_ports_in 2>/dev/null || echo 0)
    tcp_out=$(nftban_nft_count_set ip nftban tcp_ports_out 2>/dev/null || echo 0)
    udp_in=$(nftban_nft_count_set ip nftban udp_ports_in 2>/dev/null || echo 0)
    udp_out=$(nftban_nft_count_set ip nftban udp_ports_out 2>/dev/null || echo 0)

    # HTTP Bot Guard module sets — IPv4 (optional — zero if module not enabled)
    local bg_suspect bg_allow bg_ban bg_grey bg_emergency bg_pending
    bg_suspect=$(nftban_nft_count_set ip nftban http_bot_suspect 2>/dev/null || echo 0)
    bg_allow=$(nftban_nft_count_set ip nftban http_bot_allow 2>/dev/null || echo 0)
    bg_ban=$(nftban_nft_count_set ip nftban http_bot_ban 2>/dev/null || echo 0)
    bg_grey=$(nftban_nft_count_set ip nftban http_bot_grey 2>/dev/null || echo 0)
    bg_emergency=$(nftban_nft_count_set ip nftban http_bot_emergency 2>/dev/null || echo 0)
    bg_pending=$(nftban_nft_count_set ip nftban http_bot_pending 2>/dev/null || echo 0)

    # HTTP Bot Guard module sets — IPv6
    local bg6_suspect bg6_allow bg6_ban bg6_grey bg6_emergency bg6_pending
    bg6_suspect=$(nftban_nft_count_set ip6 nftban http_bot_suspect6 2>/dev/null || echo 0)
    bg6_allow=$(nftban_nft_count_set ip6 nftban http_bot_allow6 2>/dev/null || echo 0)
    bg6_ban=$(nftban_nft_count_set ip6 nftban http_bot_ban6 2>/dev/null || echo 0)
    bg6_grey=$(nftban_nft_count_set ip6 nftban http_bot_grey6 2>/dev/null || echo 0)
    bg6_emergency=$(nftban_nft_count_set ip6 nftban http_bot_emergency6 2>/dev/null || echo 0)
    bg6_pending=$(nftban_nft_count_set ip6 nftban http_bot_pending6 2>/dev/null || echo 0)

    # v1.231.0: any field above may be UNKNOWN. Two things were wrong here:
    #   1. UNKNOWN was interpolated straight into the document, so `"ipv4": UNKNOWN`
    #      made the WHOLE payload unparseable — and every consumer's `// 0`
    #      default then produced the same false zero by a longer route.
    #   2. Every total used `$(( ))`, which resolves UNKNOWN as a variable name
    #      and yields 0 (or aborts under `set -u`). See the arithmetic banner.
    # Counts now render via nftban_count_json (integer, or JSON `null`) and
    # totals via nftban_count_sum (UNKNOWN absorbing -> `null`).
    cat <<EOF
{
  "schema_version": "2.3",
  "whitelist": {"ipv4": $(nftban_count_json "$wl_v4"), "ipv6": $(nftban_count_json "$wl_v6"), "total": $(nftban_count_json "$(nftban_count_sum "$wl_v4" "$wl_v6")")},
  "blacklist": {"ipv4": $(nftban_count_json "$bl_v4"), "ipv6": $(nftban_count_json "$bl_v6"), "total": $(nftban_count_json "$(nftban_count_sum "$bl_v4" "$bl_v6")"), "note": "feed and geoban bans (interval set)"},
  "blacklist_manual": {"ipv4": $(nftban_count_json "$bl_manual_v4"), "ipv6": $(nftban_count_json "$bl_manual_v6"), "total": $(nftban_count_json "$(nftban_count_sum "$bl_manual_v4" "$bl_manual_v6")"), "note": "manual and auto-detect bans (hash set)"},
  "ports": {
    "tcp_in": $(nftban_count_json "$tcp_in"), "tcp_out": $(nftban_count_json "$tcp_out"),
    "udp_in": $(nftban_count_json "$udp_in"), "udp_out": $(nftban_count_json "$udp_out"),
    "total_open": $(nftban_count_json "$(nftban_count_sum "$tcp_in" "$udp_in")")
  },
  "botguard": {
    "suspect": {"ipv4": $(nftban_count_json "$bg_suspect"), "ipv6": $(nftban_count_json "$bg6_suspect")}, "pending": {"ipv4": $(nftban_count_json "$bg_pending"), "ipv6": $(nftban_count_json "$bg6_pending")},
    "allow": {"ipv4": $(nftban_count_json "$bg_allow"), "ipv6": $(nftban_count_json "$bg6_allow")}, "grey": {"ipv4": $(nftban_count_json "$bg_grey"), "ipv6": $(nftban_count_json "$bg6_grey")},
    "ban": {"ipv4": $(nftban_count_json "$bg_ban"), "ipv6": $(nftban_count_json "$bg6_ban")}, "emergency": {"ipv4": $(nftban_count_json "$bg_emergency"), "ipv6": $(nftban_count_json "$bg6_emergency")},
    "total_tracked": $(nftban_count_json "$(nftban_count_sum "$bg_suspect" "$bg_pending" "$bg_allow" "$bg_grey" "$bg_ban" "$bg_emergency" "$bg6_suspect" "$bg6_pending" "$bg6_allow" "$bg6_grey" "$bg6_ban" "$bg6_emergency")")
  },
  "totals": {
    "blocked_ipv4": $(nftban_count_json "$(nftban_count_sum "$bl_v4" "$bl_manual_v4")"),
    "blocked_ipv6": $(nftban_count_json "$(nftban_count_sum "$bl_v6" "$bl_manual_v6")"),
    "blocked_total": $(nftban_count_json "$(nftban_count_sum "$bl_v4" "$bl_v6" "$bl_manual_v4" "$bl_manual_v6")"),
    "whitelisted": $(nftban_count_json "$(nftban_count_sum "$wl_v4" "$wl_v6")")
  }
}
EOF
}

# =============================================================================
# IP WHITELIST CHECK (SINGLE SOURCE OF TRUTH)
# =============================================================================
# Check if IP is in central whitelist (nftables set)
# All modules should use this function instead of per-module whitelist files
nftban_is_whitelisted() {
    local ip="$1"
    [[ -z "$ip" ]] && return 1

    # Determine IP family
    local family="ip"
    local set_name="whitelist_ipv4"
    if [[ "$ip" == *:* ]]; then
        family="ip6"
        set_name="whitelist_ipv6"
    fi

    # Check nftables whitelist set (SINGLE SOURCE OF TRUTH)
    if nft get element -- "$family" nftban "$set_name" "{ $ip }" &>/dev/null; then
        return 0
    fi

    # Also check whitelist.d files for IPs not yet loaded into nftables
    local whitelist_dir="${NFTBAN_CONFIG_DIR:-/etc/nftban}/whitelist.d"
    if [[ -d "$whitelist_dir" ]]; then
        if grep -qhE "^${ip}(/[0-9]+)?(\s|$)" "$whitelist_dir"/*.conf 2>/dev/null; then
            return 0
        fi
    fi

    return 1
}

# Check if IP is in central blacklist (nftables set)
# v1.33.0: Checks both hash set (manual) and interval set (feeds)
nftban_is_blacklisted() {
    local ip="$1"
    [[ -z "$ip" ]] && return 1

    # Determine IP family
    local family="ip"
    local manual_set="blacklist_manual_ipv4"
    local interval_set="blacklist_ipv4"
    if [[ "$ip" == *:* ]]; then
        family="ip6"
        manual_set="blacklist_manual_ipv6"
        interval_set="blacklist_ipv6"
    fi

    # Check hash set first (O(1), fast)
    if nft get element -- "$family" nftban "$manual_set" "{ $ip }" &>/dev/null; then
        return 0
    fi

    # Check interval set (O(n) on large sets, but needed for feed bans)
    if nft get element -- "$family" nftban "$interval_set" "{ $ip }" &>/dev/null; then
        return 0
    fi

    return 1
}

# Export functions
# The three-valued count contract travels with the counters it governs: a
# subshell that inherits nftban_nft_count_* but not these would be handed
# UNKNOWN with no way to test for it.
export -f nftban_count_is_known
export -f nftban_count_sum
export -f nftban_count_json
export -f nftban_nft_count_set
export -f nftban_nft_count_set_cached
export -f nftban_nft_count_set_with_timeout
export -f nftban_nft_count_blacklist
export -f nftban_nft_count_whitelist
export -f nftban_nft_count_all_sets
export -f nftban_nft_count_all_sets_cached
export -f nftban_is_whitelisted
export -f nftban_is_blacklisted

nftban_nft_validate_chains() {
    # Validate chains exist with correct type/hook/priority/policy
    # Returns: 0 if valid, 1 if invalid

    local status=0
    local chain_name chain_spec chain_type chain_hook chain_priority chain_policy
    # shellcheck disable=SC2034  # Structured read - actual_hook/actual_type validated elsewhere
    local actual_type actual_hook actual_policy
    local -A _nft_have=()
    _nftban_nft_facts_load

    # Validate IPv4 chains
        # shellcheck disable=SC2034  # Structured read - only some fields validated
    for chain_name in "${!NFTBAN_IPV4_CHAINS[@]}"; do
        chain_spec="${NFTBAN_IPV4_CHAINS[$chain_name]}"
        IFS='|' read -r chain_type chain_hook chain_priority chain_policy _ <<< "$chain_spec"

        # Check if chain exists
        if [[ -z "${_nft_have[ip chain $chain_name]+x}" ]]; then
            echo "ERROR: Missing chain in ip nftban: $chain_name" >&2
            status=1
            continue
        fi

        # Check policy
        actual_policy="${_nft_have[ip chain $chain_name]%%|*}"
        if [[ -n "$actual_policy" && "$actual_policy" != "$chain_policy" ]]; then
            echo "ERROR: Wrong policy on ip nftban $chain_name: expected '$chain_policy', got '$actual_policy'" >&2
            status=1
        fi
    done

    # Validate IPv6 chains (warning only)
    for chain_name in "${!NFTBAN_IPV6_CHAINS[@]}"; do
        if [[ -z "${_nft_have[ip6 chain $chain_name]+x}" ]]; then
            echo "WARNING: Missing chain in ip6 nftban: $chain_name" >&2
        fi
    done

    return $status
}

nftban_nft_validate_set_flags() {
    # Validate sets have correct type and flags
    # Returns: 0 if valid, 1 if invalid

    local status=0
    local set_name set_spec expected_type expected_flags
    local actual_type actual_flags
    local -A _nft_have=()
    _nftban_nft_facts_load

    # Validate IPv4 sets
    for set_name in "${!NFTBAN_IPV4_SETS[@]}"; do
        set_spec="${NFTBAN_IPV4_SETS[$set_name]}"
        IFS='|' read -r expected_type expected_flags _ <<< "$set_spec"

        # Check if set exists
        if [[ -z "${_nft_have[ip set $set_name]+x}" ]]; then
            echo "ERROR: Missing set in ip nftban: $set_name" >&2
            status=1
            continue
        fi

        # Check type (v1.41.0: supports concat types like "ipv4_addr . inet_service")
        actual_type="${_nft_have[ip set $set_name]%%|*}"
        if [[ "$actual_type" != "$expected_type" ]]; then
            echo "ERROR: Wrong type on ip nftban $set_name: expected '$expected_type', got '$actual_type'" >&2
            status=1
        fi

        # Check flags (if expected)
        if [[ -n "$expected_flags" ]]; then
            actual_flags="${_nft_have[ip set $set_name]#*|}"
            # Sort flags for comparison, when the order can matter
            local sorted_expected="$expected_flags" sorted_actual="$actual_flags"
            if [[ "$expected_flags" != "$actual_flags" ]]; then
                sorted_expected=$(echo "$expected_flags" | tr ',' '\n' | sort | tr '\n' ',' | sed 's/,$//')
                sorted_actual=$(echo "$actual_flags" | tr ',' '\n' | sort | tr '\n' ',' | sed 's/,$//')
            fi
            if [[ "$sorted_expected" != "$sorted_actual" ]]; then
                echo "WARNING: Different flags on ip nftban $set_name: expected '$expected_flags', got '$actual_flags'" >&2
            fi
        fi
    done

    # Validate IPv6 sets
    for set_name in "${!NFTBAN_IPV6_SETS[@]}"; do
        set_spec="${NFTBAN_IPV6_SETS[$set_name]}"
        IFS='|' read -r expected_type expected_flags _ <<< "$set_spec"

        # Check if set exists
        if [[ -z "${_nft_have[ip6 set $set_name]+x}" ]]; then
            echo "WARNING: Missing set in ip6 nftban: $set_name" >&2
            continue
        fi

        # Check type (v1.41.0: supports concat types like "ipv6_addr . inet_service")
        actual_type="${_nft_have[ip6 set $set_name]%%|*}"
        if [[ "$actual_type" != "$expected_type" ]]; then
            echo "WARNING: Wrong type on ip6 nftban $set_name: expected '$expected_type', got '$actual_type'" >&2
        fi
    done

    return $status
}

# _nftban_nft_handle_of <variable> <rules> <ERE>: sets the variable to the handle of the first rule that
# matches, 0 when there is none.
_nftban_nft_handle_of() {
    local _line
    printf -v "$1" 0
    while IFS= read -r _line; do
        if [[ "$_line" =~ $3 && "$_line" =~ handle\ ([0-9]+) ]]; then
            printf -v "$1" '%s' "${BASH_REMATCH[1]}"
            return 0
        fi
    done <<< "$2"
    return 0
}

nftban_nft_validate_rule_order() {
    # Validate critical rule order in input chain
    # SECURITY-CRITICAL: blacklist must come BEFORE ct state established
    # Returns: 0 if valid, 1 if invalid

    local status=0
    local rules
    local family

    # Check both IPv4 and IPv6
    for family in ip ip6; do
        local whitelist_set="whitelist_ipv4"
        local blacklist_set="blacklist_ipv4"
        [[ "$family" == "ip6" ]] && whitelist_set="whitelist_ipv6" && blacklist_set="blacklist_ipv6"

        # Get input chain rules with handles
        rules=$(nft -a list chain "$family" nftban input 2>/dev/null)

        if [[ -z "$rules" ]]; then
            if [[ "$family" == "ip" ]]; then
                echo "ERROR: Cannot read ip nftban input chain" >&2
                return 1
            else
                # IPv6 chain missing is just a warning
                continue
            fi
        fi

        # Extract rule order (by handle number which indicates order)
        local whitelist_handle=0
        local blacklist_handle=0
        local established_handle=0

        # Find handles for key rules
        _nftban_nft_handle_of whitelist_handle "$rules" "@${whitelist_set}.*accept"
        _nftban_nft_handle_of blacklist_handle "$rules" "@${blacklist_set}.*drop"
        _nftban_nft_handle_of established_handle "$rules" 'ct state.*established'

        # v1.41.0: Find port_allow handle
        local port_allow_handle=0
        _nftban_nft_handle_of port_allow_handle "$rules" 'port_allow_tcp.*accept'

        # Validate order: whitelist < blacklist < port_allow < established
        if [[ $whitelist_handle -gt 0 && $blacklist_handle -gt 0 ]]; then
            if [[ $whitelist_handle -gt $blacklist_handle ]]; then
                echo "WARNING: ${family} nftban: Whitelist rule should come BEFORE blacklist rule" >&2
            fi
        fi

        if [[ $blacklist_handle -gt 0 && $established_handle -gt 0 ]]; then
            if [[ $blacklist_handle -gt $established_handle ]]; then
                echo "CRITICAL: ${family} nftban: Blacklist MUST come BEFORE 'ct state established' rule!" >&2
                echo "  Current order allows banned IPs to maintain established connections!" >&2
                status=1
            fi
        fi

        # v1.41.0: port_allow must be AFTER blacklist (bans win) and BEFORE established
        if [[ $port_allow_handle -gt 0 ]]; then
            if [[ $blacklist_handle -gt 0 && $port_allow_handle -lt $blacklist_handle ]]; then
                echo "CRITICAL: ${family} nftban: port_allow MUST come AFTER blacklist rules!" >&2
                echo "  Current order allows port-allowed IPs to bypass bans!" >&2
                status=1
            fi
            if [[ $established_handle -gt 0 && $port_allow_handle -gt $established_handle ]]; then
                echo "WARNING: ${family} nftban: port_allow should come BEFORE 'ct state established'" >&2
            fi
        fi

        # v1.217.0 LOOPBACK_BEFORE_INVALID: the loopback accept (iif lo) MUST precede the
        # invalid-state drop, so local loopback traffic the kernel marks INVALID is never
        # dropped. External INVALID traffic is still dropped (the rule just moves after the
        # loopback carve-out). Handle order: iif "lo" accept < ct state invalid drop.
        local loopback_handle=0 invalid_handle=0
        _nftban_nft_handle_of loopback_handle "$rules" 'iif "?lo"?.*accept'
        _nftban_nft_handle_of invalid_handle "$rules" 'ct state invalid.*drop'
        if [[ $loopback_handle -gt 0 && $invalid_handle -gt 0 ]]; then
            if [[ $loopback_handle -gt $invalid_handle ]]; then
                echo "CRITICAL: ${family} nftban: Loopback (iif lo) MUST come BEFORE 'ct state invalid' drop!" >&2
                echo "  Current order can drop local loopback traffic marked INVALID (v1.217.0 LOOPBACK_BEFORE_INVALID)." >&2
                status=1
            fi
        fi
    done

    return $status
}

nftban_nft_validate_named_counters() {
    # v1.41.0: Validate named counters exist in nftables
    # WARNING only (not error) for backward compat with pre-v1.41.0 schemas
    # Returns: 0 always (warnings only)

    local warnings=0

    # Expected named counters per family (v1.48.0 — 22 common + 1 family-specific)
    local -a expected_counters=(
        "input_invalid_drop"
        "input_loopback_accept"
        "input_whitelist_accept"
        "input_blacklist_manual_drop"
        "input_blacklist_drop"
        "input_port_allow_tcp_accept"
        "input_port_allow_udp_accept"
        "input_established_accept"
        "input_icmp_accept"
        "input_ct_ssh_drop"
        "input_ct_http_drop"
        "input_ct_mail_drop"
        "input_syn_rate_exceeded"
        "input_service_tcp_accept"
        "input_service_udp_accept"
        "output_loopback_accept"
        "output_established_accept"
        "output_tcp_accept"
        "output_udp_accept"
        "output_egress_audit"
        "total_input_accept"
        "total_input_drop"
    )

    for family in ip ip6; do
        local found=0
        local missing=0
        for counter_name in "${expected_counters[@]}"; do
            if nft list counter "$family" nftban "$counter_name" &>/dev/null; then
                ((found++)) || true
            else
                ((missing++)) || true
            fi
        done

        if [[ $found -eq 0 ]]; then
            echo "WARNING: ${family} nftban: No named counters found (using anonymous counters — consider 'nftban firewall rebuild')" >&2
            ((warnings++)) || true
        elif [[ $missing -gt 0 ]]; then
            echo "WARNING: ${family} nftban: $missing of ${#expected_counters[@]} named counters missing" >&2
            ((warnings++)) || true
        fi
    done

    # IPv4-only counters (no IPv6 twin by design: campaign enforcement is a /24 IPv4 set).
    local counter_name=input_campaign_prefix_drop
    if ! nft list counter ip nftban "$counter_name" &>/dev/null; then
        echo "WARNING: ip nftban: named counter ${counter_name} missing (consider 'nftban firewall rebuild')" >&2
        ((warnings++)) || true
    fi

    return 0
}

nftban_nft_validate_full() {
    # Run full NFT schema validation
    # Returns: 0 if all pass, 1 if any errors

    local errors=0 warnings=0
    local output=""

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "NFTBan NFT Schema Validation"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "Schema Version: 1.0.0"
    echo "Architecture: Separate ip/ip6 tables"
    echo ""

    # 1. Validate tables
    echo "1. Tables (IPv4 + IPv6):"
    if output=$(nftban_nft_validate_tables 2>&1); then
        echo "   ✅ Required tables exist"
    else
        echo "   ❌ Table validation failed"
        echo "$output" | sed 's/^/      /'
        # v1.19.20 FIX
        ((errors++)) || true
    fi

    # 2. Validate sets (IPv4)
    echo ""
    echo "2. Sets (IPv4):"
    if output=$(nftban_nft_validate_sets 2>&1); then
        echo "   ✅ Required sets exist"
    else
        echo "   ❌ Set validation failed"
        echo "$output" | sed 's/^/      /'
        # v1.19.20 FIX
        ((errors++)) || true
    fi

    # 3. Validate set flags/types (IPv4 + IPv6)
    echo ""
    echo "3. Set Types & Flags (IPv4 + IPv6):"
    if output=$(nftban_nft_validate_set_flags 2>&1); then
        echo "   ✅ Set types and flags correct"
    else
        echo "   ⚠️  Set validation issues"
        echo "$output" | sed 's/^/      /'
        # v1.19.20 FIX
        ((warnings++)) || true
    fi

    # 4. Validate chains (IPv4 + IPv6)
    echo ""
    echo "4. Chains (IPv4 + IPv6):"
    if output=$(nftban_nft_validate_chains 2>&1); then
        echo "   ✅ Required chains exist with correct policies"
    else
        echo "   ❌ Chain validation failed"
        echo "$output" | sed 's/^/      /'
        # v1.19.20 FIX
        ((errors++)) || true
    fi

    # 5. Validate rule order (security-critical) - IPv4 + IPv6
    echo ""
    echo "5. Rule Order Security (IPv4 + IPv6):"
    if output=$(nftban_nft_validate_rule_order 2>&1); then
        echo "   ✅ Rule order is correct (loopback before invalid, blacklist before established)"
    else
        echo "   ❌ SECURITY ISSUE: Rule order incorrect!"
        echo "$output" | sed 's/^/      /'
        # v1.19.20 FIX
        ((errors++)) || true
    fi

    # 6. Check for deprecated tables
    echo ""
    echo "6. Legacy Tables:"
    local deprecated_found=0
    local existing_tables
    existing_tables=$(nft list tables 2>/dev/null)
    for deprecated_table in "${!NFTBAN_DEPRECATED_TABLES[@]}"; do
        if echo "$existing_tables" | grep >/dev/null "^table ${deprecated_table}$"; then
            echo "   ⚠️  Legacy table: ${deprecated_table}"
            # v1.19.20 FIX
            ((deprecated_found++)) || true
        fi
    done
    if [[ $deprecated_found -eq 0 ]]; then
        echo "   ✅ No deprecated tables found"
    fi

    # v1.40.0: Check for iptables-nft foreign tables
    echo ""
    echo "   iptables-nft tables:"
    local foreign_found=0
    for foreign_table in "${!NFTBAN_IPTABLES_NFT_TABLES[@]}"; do
        if echo "$existing_tables" | grep >/dev/null "^table ${foreign_table}$"; then
            echo "   ⚠️  ${foreign_table}: ${NFTBAN_IPTABLES_NFT_TABLES[$foreign_table]}"
            ((foreign_found++)) || true
        fi
    done
    if [[ $foreign_found -eq 0 ]]; then
        echo "   ✅ No iptables-nft tables found"
    else
        echo "   ℹ️  $foreign_found iptables-nft table(s) detected"
        echo "   └─ Run: iptables -F && iptables -X && ip6tables -F && ip6tables -X"
        ((warnings++)) || true
    fi

    # 7b. Validate named counters (v1.41.0 — WARNING only)
    echo ""
    echo "7b. Named Counters (v1.41.0):"
    if output=$(nftban_nft_validate_named_counters 2>&1); then
        if [[ -z "$output" ]]; then
            echo "   ✅ Named counters present"
        else
            echo "   ⚠️  Named counter issues"
            echo "$output" | sed 's/^/      /'
            ((warnings++)) || true
        fi
    fi

    # Show element counts
    echo ""
    echo "8. Current Set Sizes:"
    # v1.241 R4/R7: every size from the canonical reader (set entries; UNKNOWN when the
    # set cannot be read). `grep -c "elements = {"` gave 1 for any non-empty set.
    local _fam _sfx _wl _bl _tcp _udp _bans
    for _fam in ip ip6; do
        _sfx=ipv4
        if [[ "$_fam" == "ip6" ]]; then _sfx=ipv6; fi
        _wl=$(nftban_nft_count_set "$_fam" nftban "whitelist_${_sfx}")
        _bans=$(nftban_nft_ban_entries "$_sfx"); _bl=${_bans##* }
        _tcp=$(nftban_nft_count_set "$_fam" nftban tcp_ports_in)
        _udp=$(nftban_nft_count_set "$_fam" nftban udp_ports_in)
        echo "   ${_sfx/ipv/IPv}: whitelist=${_wl}, ban entries=${_bl}, tcp_ports_in=${_tcp}, udp_ports_in=${_udp}"
    done

    # Summary
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    if [[ $errors -eq 0 ]]; then
        echo "Result: ✅ PASSED (${warnings} warnings)"
    else
        echo "Result: ❌ FAILED (${errors} errors, ${warnings} warnings)"
    fi
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    return $errors
}

nftban_nft_report_status() {
    # Generate a report of current nftables status vs canonical schema
    # (Legacy function - use nftban_nft_validate_full for comprehensive check)

    nftban_nft_validate_full
}

# =============================================================================
# EXPORT FUNCTIONS
# =============================================================================

export -f nftban_nft_validate_tables
export -f _nftban_nft_table_facts _nftban_nft_facts_load _nftban_nft_handle_of
export -f nftban_nft_validate_sets
export -f nftban_nft_validate_chains
export -f nftban_nft_validate_set_flags
export -f nftban_nft_validate_rule_order
export -f nftban_nft_validate_named_counters
export -f nftban_nft_validate_full
export -f nftban_nft_get_table_for_ip
export -f nftban_nft_get_set_name
export -f nftban_nft_report_status

# =============================================================================
# COMPLETE INPUT CHAIN EXAMPLE (IPv4)
# =============================================================================
#
# This is the CANONICAL input chain structure for ip nftban table.
# ALL RULES MUST FOLLOW THIS ORDER!
#
# table ip nftban {
#   # === SETS ===
#   set whitelist_ipv4 {
#     type ipv4_addr
#     flags interval
#     comment "Permanent whitelist (admin IPs, internal networks)"
#   }
#
#   set blacklist_ipv4 {
#     type ipv4_addr
#     flags interval,auto-merge
#     comment "Consolidated blacklist (manual + feeds + geoban + country)"
#   }
#
#   set temp_ban_ipv4 {
#     type ipv4_addr
#     timeout 1h
#     comment "Temporary bans"
#   }
#
#   set tcp_ports_in {
#     type inet_service
#     comment "Allowed TCP ports (inbound)"
#     elements = { 22, 80, 443 }
#   }
#
#   set tcp_ports_out {
#     type inet_service
#     comment "Allowed TCP ports (outbound)"
#   }
#
#   set udp_ports_in {
#     type inet_service
#     comment "Allowed UDP ports (inbound)"
#   }
#
#   set udp_ports_out {
#     type inet_service
#     comment "Allowed UDP ports (outbound)"
#   }
#
#   # === INPUT CHAIN ===
#   chain input {
#     type filter hook input priority filter; policy drop;
#
#     # 1. Drop invalid packets
#     ct state invalid drop comment "invalid state"
#
#     # 2. Always allow loopback
#     iif lo accept comment "loopback"
#
#     # 3. Whitelist (bypass all checks)
#     ip saddr @whitelist_ipv4 accept comment "whitelist - full access"
#
#     # 4. PERMANENT BLACKLIST (manual bans)
#     ip saddr @blacklist_ipv4 drop comment "blacklist"
#
#     # 5. TEMPORARY BANS
#     ip saddr @temp_ban_ipv4 drop comment "temporary ban"
#
#     # 6. NOW allow established connections (safe after all bans checked)
#     ct state established,related accept comment "established connections"
#
#     # 7. ICMP (ping, traceroute, etc.)
#     ip protocol icmp icmp type { echo-reply, destination-unreachable, \
#       echo-request, time-exceeded } accept comment "ICMPv4"
#
#     # 8. CT LIMITS + RATE LIMITS (DDoS protection)
#     tcp flags syn ct state new \
#       meter syn_flood { ip saddr limit rate 100/second burst 200 } \
#       log prefix "nftban: portscan: "
#
#     ct state new tcp dport 22 \
#       add @connlimit_ssh_v4 { ip saddr ct count over 15 } drop \
#       comment "SSH: max 15 concurrent PER SOURCE"
#
#     ct state new tcp dport { 80, 443 } \
#       add @connlimit_http_v4 { ip saddr ct count over 200 } drop \
#       comment "HTTP: max 200 concurrent PER SOURCE"
#
#     # 9. TCP SERVICES (with ct limits applied above)
#     tcp dport @tcp_ports_in accept comment "TCP services"
#
#     # 10. UDP SERVICES
#     udp dport @udp_ports_in accept comment "UDP services"
#
#     # 11. DEFAULT DENY (log dropped packets)
#     limit rate 10/minute log prefix "nftban: drop: "
#     drop comment "default deny"
#   }
#
#   chain forward {
#     type filter hook forward priority filter; policy drop;
#   }
#
#   chain output {
#     type filter hook output priority filter; policy accept;
#   }
# }
#
# =============================================================================
# MANAGEMENT HIERARCHY - SIMPLE & CONSOLIDATED
# =============================================================================
#
# NFTBan uses SIMPLE nftables structure with ALL blocking consolidated:
#
# 1. WHITELIST (permanent trusted IPs) - HIGHEST PRIORITY
#    - Management:
#      * CLI: nftban whitelist add <ip>
#      * GUI/Panel: Web interface adds to config files
#      * Manual: Edit any file in /etc/nftban/whitelist.d/*.conf
#    - Sources (ALL files consolidated):
#      * /etc/nftban/whitelist.d/00-local.conf (manual edits)
#      * /etc/nftban/whitelist.d/50-panel.conf (GUI/panel additions)
#      * /etc/nftban/whitelist.d/*.conf (any user-created files)
#    - Examples: Admin IPs, internal networks (10.0.0.0/8, 192.168.0.0/16)
#    - Processing: nftban-core sync reads ALL files, deduplicates, loads to nftables
#    - **WHITELIST PRECEDENCE RULE (ALWAYS ENFORCED)**:
#      ✅ Whitelist ALWAYS wins (highest priority in firewall rule order)
#      ✅ Adding IP to whitelist → AUTO-REMOVES from blacklist + temp_ban
#      ✅ If IP exists in blacklist/temp_ban → removed automatically during sync
#      ✅ Whitelisted IPs bypass ALL checks (blacklist, temp_ban, feeds, geoban)
#      ⚠️ User informed if IP was in blacklist: "Removed from blacklist"
#      ⚠️ User informed if IP was in temp_ban: "Removed from temp_ban"
#
# 2. BLACKLIST (ALL blocked IPs consolidated into ONE set)
#    - Management:
#      * CLI: nftban ban <ip> [--reason "text"]
#      * CLI: nftban unban <ip>
#      * GUI/Panel: Web interface adds to config files
#      * Manual: Edit any file in /etc/nftban/blacklist.d/*.conf
#      * Feeds: nftban-core feeds [list|load|stats]
#      * GeoIP: nftban geoban add/remove <country-code>
#    - **BLACKLIST PROTECTION (before adding)**:
#      ⚠️ Trying to ban whitelisted IP → REJECTED with error message:
#         "ERROR: Cannot ban 1.2.3.4 - IP is whitelisted!"
#         "To ban this IP, first remove from whitelist: nftban whitelist remove 1.2.3.4"
#      ⚠️ User must explicitly remove from whitelist first (safety check)
#    - Sources (ALL consolidated by nftban-core):
#      * /etc/nftban/blacklist.d/00-local.conf (manual edits)
#      * /etc/nftban/blacklist.d/50-panel.conf (GUI/panel additions)
#      * /etc/nftban/blacklist.d/99-manual.conf (CLI ban command)
#      * /etc/nftban/blacklist.d/*.conf (any user-created files)
#      * /var/lib/nftban/feeds/*.txt (threat feeds: Spamhaus, EmergingThreats, etc.)
#      * MaxMind GeoIP database (country → CIDR ranges, e.g., CN, RU, KP)
#    - Processing pipeline (ALL handled by nftban-core Go binary):
#      a) Read ALL config files from blacklist.d/ (supports unlimited files!)
#      b) Read ALL feed files from feeds/
#      c) Query GeoIP database for blocked countries
#      d) Consolidate ALL sources into one dataset
#      e) Deduplicate (remove duplicates across ALL sources - NO DUPLICATES!)
#      f) Merge overlapping CIDRs (10.0.0.0/24 + 10.0.1.0/24 → 10.0.0.0/23)
#      g) Consolidate individual IPs into CIDRs where possible
#      h) Sync to nftables via NETLINK (fast, direct kernel communication)
#      i) Load into ONE final blacklist_ipv4 / blacklist_ipv6 set
#    - Performance: 20-80% reduction after consolidation, netlink = microsecond sync
#
# 3. TEMP_BAN (temporary automatic bans) - HYBRID APPROACH
#    - Management:
#      * (fail2ban integration was removed in v1.0; NFTBan only detects a co-installed fail2ban as a conflict)
#      * nftban tempban <ip> [duration] (manual temporary ban)
#      * nftban tempban stats (view stats from file)
#
#    - Storage: **HYBRID (file + nftables with timer)**
#
#      A) **File tracking** (/var/lib/nftban/temp_bans.db):
#         * Format: timestamp|ip|reason|duration|expires_at|status
#         * Purpose: Historical records, stats, search, metadata
#         * Advantages:
#           ✅ Easy to search/grep (file is fast, nft list is slow)
#           ✅ Stats available (when banned, by whom, reason, history)
#           ✅ Comments/metadata preserved (nftables doesn't support this)
#           ✅ No CPU crash when large (10,000+ temp bans)
#           ✅ Historical tracking (bans that expired still in log)
#
#      B) **NFT set with timeout** (temp_ban_ipv4/ipv6):
#         * Active temp bans loaded to nftables with timeout flag
#         * Kernel handles auto-expiry (no manual cleanup!)
#         * Fast firewall enforcement
#         * Advantages:
#           ✅ Auto-expiry built-in (kernel removes expired IPs)
#           ✅ Fast enforcement (kernel-level)
#           ✅ No sync daemon needed (timeout is automatic)
#
#    - Workflow:
#      1. a temporary ban is written to /var/lib/nftban/temp_bans.db (pre-v1.0 this came from fail2ban)
#      2. nftban-core sync reads file, loads to temp_ban_ipv4/ipv6 with timeout
#      3. Kernel automatically expires after timeout (1h default)
#      4. File keeps historical record for stats
#      5. Admin can review: "keep banned" → move to blacklist permanently
#      6. Admin can review: "trust" → move to whitelist
#
#    - Migration after expiry:
#      * Option 1: IP expires, removed from NFT, stays in file as "expired"
#      * Option 2: Admin promotes to permanent blacklist (nftban ban <ip>)
#      * Option 3: Admin promotes to whitelist (nftban whitelist add <ip>)
#
#    - Examples: Brute force attempts, repeated login failures, port scans
#    - Timeout: Configurable (default 1h), auto-expires via kernel timer
#    - Stats command: nftban tempban stats (fast grep on file, no NFT query)
#
# =============================================================================
# CONFLICT RESOLUTION & PRECEDENCE
# =============================================================================
#
# When the same IP exists in multiple lists, nftban-core enforces this order:
#
# PRECEDENCE ORDER (highest to lowest):
# -------------------------------------
# 1. WHITELIST (always wins)
# 2. BLACKLIST (permanent bans)
# 3. TEMP_BAN (temporary bans)
#
# CONFLICT RESOLUTION RULES:
# ---------------------------
# A) **Adding to whitelist**:
#    - nftban whitelist add 1.2.3.4
#    - Go checks if IP exists in blacklist → removes from blacklist
#    - Go checks if IP exists in temp_ban → removes from temp_ban
#    - Go checks if IP exists in feeds → excluded from feeds during sync
#    - User informed: "✅ Added to whitelist, ⚠️ Removed from blacklist"
#
# B) **Adding to blacklist**:
#    - nftban ban 1.2.3.4
#    - Go checks if IP exists in whitelist → REJECTS with error:
#      "❌ ERROR: Cannot ban 1.2.3.4 - IP is whitelisted!"
#      "To ban this IP: nftban whitelist remove 1.2.3.4"
#    - User must explicitly remove from whitelist first (safety check)
#
# C) **Sync operation** (nftban-core sync):
#    - Loads whitelist first
#    - Loads blacklist, excludes any IPs in whitelist
#    - Loads temp_ban, excludes any IPs in whitelist
#    - Loads feeds, excludes any IPs in whitelist
#    - Result: Whitelist IPs NEVER appear in blacklist sets (guaranteed)
#
# D) **Feed updates**:
#    - nftban-core feeds load
#    - If feed contains whitelisted IP → automatically excluded
#    - User informed: "⚠️ Excluded N whitelisted IPs from feeds"
#
# WHY THIS PREVENTS MISTAKES:
# ============================
# ✅ Cannot accidentally ban admin IPs (whitelist protection)
# ✅ Cannot have IP in both whitelist and blacklist (auto-cleanup)
# ✅ Clear error messages guide user to fix conflicts
# ✅ Feeds automatically respect whitelist (no manual exclusion)
# ✅ Whitelist always checked FIRST in firewall rules (security)
#
# WHY THIS IS EASIER:
# ===================
# ✅ ONE blacklist set (not multiple feeds/geoban/manual sets)
# ✅ Go handles ALL complexity internally (parsing, dedup, CIDR merging)
# ✅ Supports UNLIMITED config files (*.conf in whitelist.d/ and blacklist.d/)
# ✅ NO DUPLICATES guaranteed (Go deduplicates across ALL sources)
# ✅ NETLINK sync (microsecond performance, direct kernel communication)
# ✅ GUI/Panel can add files without touching existing ones
# ✅ Temp bans: HYBRID approach (file for stats + NFT timer for auto-expiry)
# ✅ Easy stats (grep file, no slow NFT queries on large sets)
# ✅ Auto-expiry (kernel timer, no daemon needed)
# ✅ Historical tracking (temp_bans.db keeps all records)
# ✅ Flexible migration (temp → permanent blacklist/whitelist)
# ✅ Less room for mistakes (no manual set management)
# ✅ Efficient lookups (ONE set lookup, not multiple)
# ✅ CIDR optimization happens automatically
# ✅ Clear separation: whitelist / blacklist / temp_ban
# ✅ Easy to understand rule order
# ✅ Simpler debugging (check ONE blacklist, not many sets)
# ✅ Expandable (users can add custom .conf files anytime)
#
# =============================================================================
# USAGE NOTES
# =============================================================================
#
# This schema file serves as the CANONICAL REFERENCE for NFTBan's nftables
# structure. When modifying nftables configuration:
#
# 1. Update this schema file FIRST
# 2. Update implementation code to match
# 3. Run validation to verify alignment
#
# To validate current system:
#   source /usr/lib/nftban/lib/nft_schema.sh
#   nftban_nft_report_status
#
# To get correct table for an IP:
#   table=$(nftban_nft_get_table_for_ip "1.2.3.4")      # Returns: ip nftban
#   table=$(nftban_nft_get_table_for_ip "2001:db8::1")  # Returns: ip6 nftban
#
# To get correct set name:
#   set=$(nftban_nft_get_set_name "1.2.3.4" "ban")     # Returns: blacklist_ipv4
#   set=$(nftban_nft_get_set_name "2001:db8::1" "ban") # Returns: blacklist_ipv6
#
# To add a ban:
#   nftban ban 1.2.3.4
#   # Adds to /etc/nftban/blacklist.d/99-manual.conf
#   # Then run: nftban-core sync
#
# To sync ALL sources to nftables:
#   nftban-core sync
#   # Reads ALL config files (whitelist.d/*.conf + blacklist.d/*.conf)
#   # Reads ALL feeds (/var/lib/nftban/feeds/*.txt)
#   # Reads GeoIP database for country blocks
#   # Consolidates, deduplicates, merges CIDRs
#   # Syncs to nftables via netlink (differential sync - only changes applied)
#
# =============================================================================
