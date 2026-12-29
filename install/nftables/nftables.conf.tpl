#!/usr/sbin/nft -f
# =============================================================================
# NFTBan v2.1 - Directional Stateful Architecture
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# meta:name="nftables_config"
# meta:type="config"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-10-26"
# meta:description="Production nftables schema with CIDR aggregation"
# meta:input="None"
# meta:output="nftables ruleset with IPv4/IPv6 tables"
# meta:depends=""
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
#
# NFTBan v2.1 SCHEMA OVERVIEW
# ===========================
#
# ARCHITECTURE:
#   - Separate ip/ip6 tables (NOT inet dual-stack)
#   - Minimal sets: whitelist + blacklist only (CIDR aggregated)
#   - Directional ports: tcp_ports_in/out, udp_ports_in/out
#   - All bans go to blacklist (feeds, geoban, auto, manual)
#   - Temp bans use timeout flag (auto-expire)
#   - Source tracking in daemon database
#
# SETS (per table):
#   whitelist_ipv4/ipv6        - Trusted IPs/networks (bypass all checks)
#   blacklist_manual_ipv4/ipv6 - Manual/auto-detect bans (hash O(1), v1.33.0)
#   blacklist_ipv4/ipv6        - Feed/geoban bans (interval, CIDR aggregated)
#   tcp_ports_in/out           - Directional TCP service ports
#   udp_ports_in/out           - Directional UDP service ports
#   http_bot_*                 - Bot Guard sets (6 per family, always present, empty when disabled)
#
# RULE ORDER (security-critical):
#   1. loopback accept     <- iif lo BEFORE invalid-drop (v1.217.0 LOOPBACK_BEFORE_INVALID)
#   2. ct state invalid drop
#   3. whitelist accept    <- trusted IPs skip everything
#   4. blacklist drop      <- BEFORE established (CVE protection)
#   5. ct state established,related accept
#   6. ICMP/ICMPv6 essentials
#   7. CT limits (shared concurrent-connection caps, DROP)
#   8. Service ports
#   9. Default deny (policy drop)
#
# MODULE SYSTEM:
#   Modules are DISABLED by default. Enable via:
#     nftban ddos enable      # DDoS protection
#     nftban portscan enable  # Portscan detection
#     nftban feeds enable     # Threat intelligence feeds
#     nftban geoban enable    # Country blocking
#     nftban login enable     # Login brute-force protection
#
#   When disabled, modules are NOT loaded (no overhead).
#   When enabled, modules read config from:
#     /etc/nftban/conf.d/<module>/<module>.conf        (defaults)
#     /etc/nftban/conf.d/<module>/<module>.conf.local  (user overrides)
#
# CT LIMITS (base schema placeholders, substituted at rebuild):
#   __CT_LIMIT_SSH__   default: 15 (or DDoS SSH limit when DDoS active)
#   __CT_LIMIT_HTTP__  default: 200 (or DDoS HTTP limit when DDoS active)
#   __CT_LIMIT_MAIL__  default: 30  (or DDoS SMTP limit when DDoS active)
#
#   SCOPE: v1.233.0 — each of these rules is KEYED with `ip saddr` / `ip6 saddr`
#   into a named dynamic set, so the count is PER SOURCE IP, not host-wide.
#   One busy source can no longer consume another source's allowance.
#   ESTABLISHED connections count toward that source's OWN cap. Over the cap
#   the packet is dropped silently — no log, no event, no detector input, so a
#   CT limit still never produces a ban.
#   Scope is the NETWORK SOURCE ADDRESS: nftables cannot see the HTTP Host
#   header, so this is not per-website/per-account; a NAT or CDN egress counts
#   as ONE source. Capacity is declared (size 65535) per service per family and
#   each set exhausts INDEPENDENTLY, fail-open for new identities at capacity.

# Clean slate - delete existing NFTBan tables
table ip nftban { }
table ip6 nftban { }
delete table ip nftban
delete table ip6 nftban

# =============================================================================
# IPv4 TABLE: ip nftban
# =============================================================================

table ip nftban {

    # =========================================================================
    # SETS - Minimal architecture (CIDR aggregated, no duplicates)
    # =========================================================================

    # Whitelist - trusted IPs/networks (CIDR interval for aggregation)
    # v1.39.0: BEHAVIOR CHANGE — Removed RFC1918 private ranges (10.0.0.0/8,
    # 172.16.0.0/12, 192.168.0.0/16) from default whitelist. Private networks
    # should never reach a public-facing firewall; whitelisting them by default
    # could mask spoofed-source attacks. Add back explicitly if needed:
    #   nftban whitelist add 10.0.0.0/8
    set whitelist_ipv4 {
        type ipv4_addr
        flags interval, timeout
        auto-merge
        comment "Trusted IPs and networks"
        elements = {
            127.0.0.1
        }
    }

    # Blacklist - Feed/geoban IPs (CIDR aggregated, interval set for range support)
    # Temp bans use timeout parameter (auto-expire)
    set blacklist_ipv4 {
        type ipv4_addr
        flags interval, timeout
        auto-merge
        comment "Feed and geoban bans (CIDR aggregated, interval O(n))"
    }

    # Blacklist Manual - Manual/auto-detect bans (hash set for O(1) performance)
    # Sources: manual CLI, loginmon, portscan, ddos, botguard, suricata
    set blacklist_manual_ipv4 {
        type ipv4_addr
        flags timeout
        comment "Manual and auto-detect bans (hash O(1))"
    }

    # HTTP campaign prefixes - BotScan cross-IP campaign escalation (timed /24, HTTP/HTTPS only).
    # Interval for /24 keys; every element carries its own timeout (3600 s, at most 5400 s).
    # No auto-merge: adjacent prefixes with different expiries must never fuse into one range.
    # Written only by the daemon's campaign consumer; never by feed sync (not in the union).
    set campaign_prefix_ipv4 {
        type ipv4_addr
        flags interval, timeout
        comment "BotScan HTTP campaign prefixes (timed, HTTP/HTTPS only)"
    }

    # Directional TCP ports (v2.1 model)
    set tcp_ports_in {
        type inet_service
        comment "Allowed inbound TCP ports"
        elements = { __SSH_PORT__, 80, 443 }
    }

    # v1.145 PR-A: set-driven SSH concurrent-connection cap (closes Gap 2).
    # The ct-count SSH rule below now reads dport from @ssh_ports instead of
    # a hardcoded __SSH_PORT__ literal, so a single atomic set update covers
    # both the allow-set (tcp_ports_in) and the cap dport without a
    # full ruleset reload.
    set ssh_ports {
        type inet_service
        comment "SSH ports for the set-driven concurrent-connection cap"
        elements = { __SSH_PORT__ }
    }

    set tcp_ports_out {
        type inet_service
        comment "Allowed outbound TCP ports"
        # Baseline required egress: DNS, HTTP, HTTPS
        elements = { 53, 80, 443 }
    }

    # Directional UDP ports (v2.1 model)
    set udp_ports_in {
        type inet_service
        comment "Allowed inbound UDP ports"
    }

    set udp_ports_out {
        type inet_service
        comment "Allowed outbound UDP ports"
        # Baseline required egress: DNS, NTP
        elements = { 53, 123 }
    }

    # =========================================================================
    # HTTP BOT GUARD SETS (v1.21.4)
    # Always present in schema — cost nothing when empty.
    # Populated by nftband when botguard is enabled.
    # =========================================================================

    # Kernel-populated: nft meter marks IPs exceeding request rate
    set http_bot_suspect {
        type ipv4_addr
        flags timeout
        comment "Kernel-populated HTTP bot suspects"
    }

    # Go-populated: awaiting classification (light throttle)
    set http_bot_pending {
        type ipv4_addr
        flags timeout
        comment "Awaiting bot classification"
    }

    # Go-populated: verified allowed crawlers (bypass throttle)
    set http_bot_allow {
        type ipv4_addr
        flags timeout
        comment "Verified allowed crawlers"
    }

    # Go-populated: suspicious bots (heavy throttle)
    set http_bot_grey {
        type ipv4_addr
        flags timeout
        comment "Suspicious bots, throttled"
    }

    # Go-populated: denied/malicious bots (full drop)
    set http_bot_ban {
        type ipv4_addr
        flags timeout
        comment "Denied/malicious bots"
    }

    # Go-populated: emergency pressure blocks (immediate drop)
    set http_bot_emergency {
        type ipv4_addr
        flags timeout
        comment "Emergency pressure blocks"
    }

    # =========================================================================
    # PER-IP PORT ACCESS SETS (v1.41.0 — concat IP+port for granular access)
    # =========================================================================

    set port_allow_tcp_ipv4 {
        type ipv4_addr . inet_service
        flags timeout
        comment "Per-IP TCP port access"
    }

    set port_allow_udp_ipv4 {
        type ipv4_addr . inet_service
        flags timeout
        comment "Per-IP UDP port access"
    }

    # =========================================================================
    # FORWARDING ALLOWS (v1.235, owner D2=E/D3/D4) — projected at every render from
    # /etc/nftban/forward.d/forward.conf; an empty store = nothing is forwarded.
    # =========================================================================

    set fwd_egress_ifaces {
        type ifname
        comment "D3: admin-approved bridge egress (forward.conf egress records)"
__FWD_EGRESS_ELEMENTS__
    }

    set fwd_uplink_ifaces {
        type ifname
        comment "D3: admin-approved uplinks for that egress (forward.conf uplink records)"
__FWD_UPLINK_ELEMENTS__
    }

    set fwd_publish_tcp_ipv4 {
        type inet_service . ipv4_addr
        flags interval
        comment "D4: admin-approved published TCP host port . source"
__FWD_PUBLISH_TCP4_ELEMENTS__
    }

    set fwd_publish_udp_ipv4 {
        type inet_service . ipv4_addr
        flags interval
        comment "D4: admin-approved published UDP host port . source"
__FWD_PUBLISH_UDP4_ELEMENTS__
    }

    set fwd_antispoof_ifaces {
        type ifname
        comment "v1.241 S2: anti-spoof interfaces (egress records + non-uplink route in-interfaces)"
__FWD_ANTISPOOF4_ELEMENTS__
    }

    set fwd_hostzone_ifaces {
        type ifname
        comment "v1.241 S4: host zones (hostzone records): traffic to this host from these interfaces = host rows only"
__FWD_HOSTZONE4_ELEMENTS__
    }

    set fwd_hostrow_ifaces {
        type ifname
        comment "v1.241 S4: interfaces whose traffic to this host enters fwd_hostzone (a zone or a host drop row)"
__FWD_HOSTROW4_ELEMENTS__
    }

    # =========================================================================
    # BOUNDED RATE-LIMIT STATE (v1.228.6)
    # =========================================================================
    # The `meter NAME { … }` shorthand created an IMPLICIT dynamic set: capped at
    # 65535 with NO timeout, so state only grew. At capacity the insertion of a
    # NEW source fails, the rule does not match, and the packet falls through to
    # the unconditional drop — measured DNS outages on 4 resolvers (2026-08-04)
    # and a 95% TCP-lockout trajectory on srv3. On nft <= 1.0.9 the implicit set
    # is an INLINE METER: not listable as a set, not flushable, recoverable only
    # by ruleset recreation.
    #
    # Explicit named dynamic sets fix all three measured defects at once:
    #   BOUNDED    timeout expires idle sources; state tracks the ACTIVE
    #              population instead of every source ever seen
    #   ADDRESSABLE one runtime representation on every supported nft
    #              (proven 1.0.2 / 1.0.9 / 1.1.1); `nft flush set` works
    #   EXPLICIT   size + timeout declared, auditable, health-checkable
    #
    # timeout 15s (5m up to v1.241.1, B1-075): every limiter bucket here refills
    # within ~2s of idle, so any source idle longer than seconds carries
    # semantically dead state, and the rate limit itself does not change. The set
    # stays full only while more than ~4369 new sources/s arrive (65535 / 15 s;
    # with 5 minutes ~218), and it is free again 15 s after that.
    # AT CAPACITY: a source without an entry still takes the fallthrough drop —
    # FAIL_CLOSED, deliberate, self-healing via expiry. A known client that was
    # quiet for more than 15 s has no entry either. The fill ratio is shown by
    # `nftban health diagnostics`.
    set syn_meter_v4 {
        type ipv4_addr
        size 65535
        flags dynamic,timeout
        timeout 15s
        comment "v1.228.6 bounded per-IP SYN rate state"
    }

    # =========================================================================
    # NAMED COUNTERS (v1.41.0 — replace anonymous for Prometheus export)
    # =========================================================================

    counter input_invalid_drop {
        comment "Invalid state packets dropped"
    }

    counter input_whitelist_accept {
        comment "Whitelisted IPs accepted"
    }

    counter input_blacklist_manual_drop {
        comment "Manual blacklist drops"
    }

    counter input_blacklist_drop {
        comment "Feed/geoban blacklist drops"
    }

    counter input_campaign_prefix_drop {
        comment "BotScan HTTP campaign prefix drops (HTTP/HTTPS)"
    }

    counter input_port_allow_tcp_accept {
        comment "Per-IP TCP access accepted"
    }

    counter input_port_allow_udp_accept {
        comment "Per-IP UDP access accepted"
    }

    # >>> NFTBAN-GENERATED connlimit base-sets (family 4) — regenerate with scripts/ci/gen-connlimit-projection.sh
    set connlimit_ssh_v4 {
        type ipv4_addr
        size 65535
        flags dynamic
    }
    set connlimit_http_v4 {
        type ipv4_addr
        size 65535
        flags dynamic
    }
    set connlimit_mail_v4 {
        type ipv4_addr
        size 65535
        flags dynamic
    }
    # <<< NFTBAN-GENERATED connlimit base-sets (family 4)

    counter input_ct_ssh_drop {
        comment "SSH conn limit drops"
    }

    counter input_ct_http_drop {
        comment "HTTP conn limit drops"
    }

    counter input_ct_mail_drop {
        comment "Mail conn limit drops"
    }

    # v1.46.0: New input counters (FIX-B, FIX-D, partial FIX-E)
    counter input_loopback_accept {
        comment "Loopback input accepted"
    }

    counter input_established_accept {
        comment "Established/related connection accepted"
    }

    counter input_icmp_accept {
        comment "ICMP/ICMPv6 essential accepted"
    }

    counter input_syn_rate_exceeded {
        comment "SYN not admitted — rate exceeded or non-service port"
    }

    counter input_service_tcp_accept {
        comment "Inbound TCP service port accepted (post-meter fallback)"
    }

    counter input_service_udp_accept {
        comment "Inbound UDP service port accepted"
    }

    counter output_loopback_accept {
        comment "Loopback output accepted"
    }

    counter output_established_accept {
        comment "Established output accepted"
    }

    counter output_icmp_accept {
        comment "ICMPv4 output accepted"
    }

    counter output_tcp_accept {
        comment "Outbound TCP accepted"
    }

    counter output_udp_accept {
        comment "Outbound UDP accepted"
    }

    counter output_egress_audit {
        comment "Unknown egress audit events"
    }

    # v1.42.0: Global aggregate counters (SOC-grade observability)
    counter total_input_accept {
        comment "Total packets accepted on input chain"
    }

    counter total_input_drop {
        comment "Total packets dropped on input chain (policy + explicit)"
    }

    # v1.62.0: Anchor counters — phase boundary markers for structure validation
    counter anchor_hygiene {
        comment "NFTBAN_ANCHOR:ANCHOR_HYGIENE phase boundary"
    }

    counter anchor_trusted {
        comment "NFTBAN_ANCHOR:ANCHOR_TRUSTED phase boundary"
    }

    counter anchor_ban {
        comment "NFTBAN_ANCHOR:ANCHOR_BAN phase boundary"
    }

    counter anchor_established {
        comment "NFTBAN_ANCHOR:ANCHOR_ESTABLISHED phase boundary"
    }

    counter anchor_detect {
        comment "NFTBAN_ANCHOR:ANCHOR_DETECT phase boundary"
    }

    counter anchor_service {
        comment "NFTBAN_ANCHOR:ANCHOR_SERVICE phase boundary"
    }

    counter anchor_final {
        comment "NFTBAN_ANCHOR:ANCHOR_FINAL phase boundary"
    }

    # =========================================================================
    # INPUT CHAIN - Security-critical rule order with full protections
    # =========================================================================

    chain input {
        type filter hook input priority 0; policy drop;

        # ── Phase 0: HYGIENE ──────────────────────────────────────
        counter name anchor_hygiene comment "NFTBAN_ANCHOR:ANCHOR_HYGIENE"

        # 1. Loopback - always allowed (MUST precede invalid-state drop so local
        #    traffic the kernel marks INVALID is never dropped — v1.217.0 LOOPBACK_BEFORE_INVALID)
        iif "lo" counter name input_loopback_accept counter name total_input_accept accept

        # 2. Drop invalid packets (after the loopback carve-out; external INVALID still dropped)
        ct state invalid counter name input_invalid_drop counter name total_input_drop drop comment "invalid state"

        # ── Phase 1: TRUSTED ──────────────────────────────────────
        counter name anchor_trusted comment "NFTBAN_ANCHOR:ANCHOR_TRUSTED"

        # 3. Trust / Block (CRITICAL: blacklist BEFORE established)
        ip saddr @whitelist_ipv4 counter name input_whitelist_accept counter name total_input_accept accept

        # ── Phase 2: BAN ──────────────────────────────────────────
        counter name anchor_ban comment "NFTBAN_ANCHOR:ANCHOR_BAN"

        iifname != @fwd_antispoof_ifaces ip saddr @blacklist_manual_ipv4 counter name input_blacklist_manual_drop counter name total_input_drop drop
        iifname != @fwd_antispoof_ifaces ip saddr @blacklist_ipv4 counter name input_blacklist_drop counter name total_input_drop drop
        # 3a. HTTP campaign prefixes: HTTP/HTTPS only, before established (an open connection
        #     from a campaign prefix cannot outlive the ban) and before per-IP port access.
        iifname != @fwd_antispoof_ifaces tcp dport { 80, 443 } ip saddr @campaign_prefix_ipv4 counter name input_campaign_prefix_drop counter name total_input_drop drop comment "BotScan: HTTP campaign prefix"
        # v1.241 S4 (32_ C-1): traffic to this host from a host-zone / host-row interface is decided
        # in fwd_hostzone AFTER the bans (bans win) and BEFORE per-IP port access (which must not
        # reopen what a zone closes). Established flows return from there unchanged.
        iifname @fwd_hostrow_ifaces counter jump fwd_hostzone comment "nftban:fwd:hostzone-jump"

        # 3b. Per-IP port access (AFTER blacklist — bans always win)
        ip saddr . tcp dport @port_allow_tcp_ipv4 counter name input_port_allow_tcp_accept counter name total_input_accept accept comment "per-IP TCP access"
        ip saddr . udp dport @port_allow_udp_ipv4 counter name input_port_allow_udp_accept counter name total_input_accept accept comment "per-IP UDP access"

        # ── Phase 3: ESTABLISHED ──────────────────────────────────
        counter name anchor_established comment "NFTBAN_ANCHOR:ANCHOR_ESTABLISHED"

        # 4. Stateful (after blacklist - CVE-2025-NFTBAN-001 protection)
        # v1.240 (BUG-DDOS-ICMP-ECHO-ACCEPT-BEFORE-DDOS-JUMP-LIMITER-UNREACHABLE): an ICMP
        # echo-request is never accepted here. A continuous ping keeps one ICMP id, so after
        # the first reply conntrack marks every later request ESTABLISHED; accepting it here
        # would bypass the DDoS ICMP limiter. Echo-requests go on to the DDoS jump and are
        # accepted at ANCHOR_SERVICE (8b). Everything else ESTABLISHED/RELATED is accepted
        # here as before (two rules, same counters).
        ct state established,related ip protocol != icmp counter name input_established_accept counter name total_input_accept accept
        ct state established,related icmp type != echo-request counter name input_established_accept counter name total_input_accept accept

        # 5. ICMPv4 Essentials (errors + echo-reply; echo-request is accepted at 8b)
        ip protocol icmp icmp type {
            echo-reply,
            destination-unreachable,
            time-exceeded,
            parameter-problem
        } counter name input_icmp_accept counter name total_input_accept accept

        # ── Phase 4: DETECT ───────────────────────────────────────
        counter name anchor_detect comment "NFTBAN_ANCHOR:ANCHOR_DETECT"

        # 6. CT LIMITS - shared concurrent-connection caps (DROP)
        # v1.233.0: KEYED per source. Each rule inserts the source address into
        # its named dynamic set and counts that source's own connections, so a
        # busy source cannot consume another's allowance. Capacity is declared
        # (size 65535) and exhausts per service, failing OPEN for new sources.
        # >>> NFTBAN-GENERATED connlimit base-rules (family 4) — regenerate with scripts/ci/gen-connlimit-projection.sh
        ct state new tcp dport @ssh_ports add @connlimit_ssh_v4 { ip saddr ct count over __CT_LIMIT_SSH__ } counter name input_ct_ssh_drop counter name total_input_drop drop comment "SSH: max __CT_LIMIT_SSH__ concurrent PER SOURCE"
        ct state new tcp dport { 80, 443 } add @connlimit_http_v4 { ip saddr ct count over __CT_LIMIT_HTTP__ } counter name input_ct_http_drop counter name total_input_drop drop comment "HTTP: max __CT_LIMIT_HTTP__ concurrent PER SOURCE"
        ct state new tcp dport { 25, 465, 587 } add @connlimit_mail_v4 { ip saddr ct count over __CT_LIMIT_MAIL__ } counter name input_ct_mail_drop counter name total_input_drop drop comment "MAIL: max __CT_LIMIT_MAIL__ concurrent PER SOURCE"
        # <<< NFTBAN-GENERATED connlimit base-rules (family 4)

        # 7. SYN RATE LIMIT - Portscan detection (per source IP)
        # v1.46.0 FIX-B: Two-rule pattern — accept within limit, log+drop exceeded
        # v1.66.1 FIX: Added tcp dport @tcp_ports_in — SYN accept restricted to service ports.
        tcp flags syn ct state new tcp dport @tcp_ports_in update @syn_meter_v4 { ip saddr limit rate 25/second burst 50 packets } counter name total_input_accept accept comment "SYN rate OK — service ports only"
        # v1.67.0: Log rate-limited to prevent disk saturation during scan storms.
        # Counters remain unlimited for accurate telemetry.
        tcp flags syn ct state new limit rate 10/second burst 20 packets log prefix "NFTBAN_PORTSCAN: " comment "SYN exceeded log (rate-limited)"
        tcp flags syn ct state new counter name input_syn_rate_exceeded counter name total_input_drop drop comment "SYN rate exceeded"

        # ── Phase 5: SERVICE ──────────────────────────────────────
        counter name anchor_service comment "NFTBAN_ANCHOR:ANCHOR_SERVICE"

        # 8. Directional Services (Inbound only)
        tcp dport @tcp_ports_in ct state new counter name input_service_tcp_accept counter name total_input_accept accept
        udp dport @udp_ports_in ct state new counter name input_service_udp_accept counter name total_input_accept accept

        # 8b. ICMP echo-request (v1.240): accepted AFTER the DDoS jump, which is inserted
        # just before ANCHOR_SERVICE, so the DDoS ICMP limiter sees every echo-request
        # (new or ESTABLISHED). With DDoS off nothing on the way drops it: ping as before.
        icmp type echo-request counter name input_icmp_accept counter name total_input_accept accept comment "ICMP echo-request after the DDoS jump"

        # ── Phase 6: FINAL ────────────────────────────────────────
        counter name anchor_final comment "NFTBAN_ANCHOR:ANCHOR_FINAL"

        # 9. Log drops (rate limited) — unmatched traffic hits policy drop
        counter name total_input_drop limit rate 10/minute log prefix "nftban: drop: "
    }

    # =========================================================================
    # HOST ZONE (v1.241 S4, 32_): container -> this host, from fwd_hostrow_ifaces only
    # =========================================================================
    # Established/related return to the input chain (bans, DDoS and the echo-request order stay
    # as they are). ICMP errors (and IPv6 neighbour/router discovery) before the anti-spoof check:
    # the bridge is the containers' gateway, and DAD uses the unspecified source. Then drop rows,
    # accept rows, and the final drop for host-zone interfaces. A host-drop-row interface without
    # a zone returns to the input chain after its drop rows.
    chain fwd_hostzone {
        ct state established,related counter return comment "nftban:fwd:hostzone-ct"
        icmp type { destination-unreachable, time-exceeded, parameter-problem } counter accept comment "nftban:fwd:hostzone-icmp"
        iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment "nftban:fwd:hostzone-antispoof"
__FWD_HOST4_DROP_RULES__
__FWD_HOST4_ACCEPT_RULES__
        iifname @fwd_hostzone_ifaces counter drop comment "nftban:fwd:hostzone-drop"
    }

    # =========================================================================
    # FORWARD CHAIN
    # =========================================================================

    chain forward {
        type filter hook forward priority 0; policy drop;
        # v1.235 (owner D2=E 2026-10-06; bans Q1/Q2 2026-10-08, FINAL). The ORDER is part of
        # the decision: bans (a whitelisted source is EXEMPT from the ban, never accepted here)
        # -> return path -> managed allows -> policy drop. A ban matches the SOURCE in either
        # direction: it cuts existing and new flows from a banned client (Q1) and the replies of
        # a banned server to a container-initiated flow (Q2). Every rule is tagged
        # "nftban:fwd:<id>"; a rule in this chain WITHOUT that tag is unmanaged (C20 STOP).
        iifname != @fwd_antispoof_ifaces ip saddr != @whitelist_ipv4 ip saddr @blacklist_manual_ipv4 counter drop comment "nftban:fwd:ban-manual"
        # v1.241 row 1294 (owner option (i), 2026-12-16): feed / GeoBan / CIDR bans (this set) apply
        # to forwarded traffic entering from WAN/untrusted interfaces; traffic entering from an
        # internal interface (fwd_antispoof_ifaces = egress bridges + route in-interfaces) is
        # governed by the forward policy (route rows, explicit drop). Owner FINAL 2026-12-16:
        # internal networks get port/route ALLOW/DROP only, no IP/CIDR bans of any kind, so the
        # manual-ban match above and the INPUT ban matches carry the same scope.
        iifname != @fwd_antispoof_ifaces ip saddr != @whitelist_ipv4 ip saddr @blacklist_ipv4 counter drop comment "nftban:fwd:ban"
        ct state established,related counter accept comment "nftban:fwd:ct"
        ct state invalid counter drop comment "nftban:fwd:invalid"
        # v1.241 (BUG-FORWARD-CONTAINER-EGRESS-SOURCE-SPOOFING): a packet entering from an allowed
        # bridge is dropped unless the route back to its SOURCE leaves by that same bridge (the
        # kernel FIB decides; no subnet list to keep in sync). Spoofed, other-bridge and host
        # addresses are dropped; a legitimate container source has its route via its bridge.
        # No `mark` in the lookup: a fwmark policy table would turn the reverse lookup away
        # from the bridge and drop legitimate traffic. Independent of rp_filter and covers IPv6.
        # v1.241 S2: the check covers the egress interfaces and the in-interfaces of route rows
        # (not the uplinks). Then the route rows: every DROP row before every ACCEPT row, and both
        # before the legacy egress/publish accepts, so an explicit drop narrows a legacy allow for
        # its tuple (owner N1). Established/related flows were accepted above: a new drop row
        # affects new flows only.
        iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment "nftban:fwd:antispoof"
__FWD_ROUTE4_DROP_RULES__
__FWD_ROUTE4_ACCEPT_RULES__
        iifname @fwd_egress_ifaces oifname @fwd_uplink_ifaces counter accept comment "nftban:fwd:egress"
        ct status dnat meta l4proto tcp ct original proto-dst . ip saddr @fwd_publish_tcp_ipv4 counter accept comment "nftban:fwd:publish-tcp"
        ct status dnat meta l4proto udp ct original proto-dst . ip saddr @fwd_publish_udp_ipv4 counter accept comment "nftban:fwd:publish-udp"
    }

    # =========================================================================
    # OUTPUT CHAIN
    # =========================================================================

    chain output {
        type filter hook output priority 0; policy accept;

        # 1. Loopback - always allowed
        oif "lo" counter name output_loopback_accept accept

        # 2. Stateful - allow responses to established connections
        ct state established,related counter name output_established_accept accept

        # 3. ICMPv4 Essentials (for path MTU discovery, ping, etc.)
        ip protocol icmp counter name output_icmp_accept accept

        # 4. Outbound Services (from sets - enforcement ready)
        # NOTE: policy is 'accept' so these are informational until Phase 3
        meta l4proto tcp tcp dport @tcp_ports_out ct state new counter name output_tcp_accept accept comment "allowed outbound TCP"
        meta l4proto udp udp dport @udp_ports_out ct state new counter name output_udp_accept accept comment "allowed outbound UDP"

        # 5. Audit: Log unknown outbound ports (not in sets above)
        # Rate-limited to prevent log flooding on busy servers
        meta l4proto { tcp, udp } ct state new limit rate 5/second counter name output_egress_audit log prefix "NFTBAN_EGRESS_AUDIT: " comment "audit unknown egress"
    }
}

# =============================================================================
# IPv6 TABLE: ip6 nftban
# =============================================================================

table ip6 nftban {

    # =========================================================================
    # SETS - Same minimal architecture as IPv4
    # =========================================================================

    set whitelist_ipv6 {
        type ipv6_addr
        flags interval, timeout
        auto-merge
        comment "Trusted IPv6 addresses and networks"
        elements = { ::1 }
    }

    set blacklist_ipv6 {
        type ipv6_addr
        flags interval, timeout
        auto-merge
        comment "Feed and geoban bans (CIDR aggregated, interval O(n))"
    }

    # Blacklist Manual - Manual/auto-detect bans (hash set for O(1) performance)
    set blacklist_manual_ipv6 {
        type ipv6_addr
        flags timeout
        comment "Manual and auto-detect bans (hash O(1))"
    }

    set tcp_ports_in {
        type inet_service
        comment "Allowed inbound TCP ports"
        elements = { __SSH_PORT__, 80, 443 }
    }

    # v1.145 PR-A: set-driven SSH concurrent-connection cap (v6 — closes Gap 2).
    set ssh_ports {
        type inet_service
        comment "SSH ports for the set-driven concurrent-connection cap (v6)"
        elements = { __SSH_PORT__ }
    }

    set tcp_ports_out {
        type inet_service
        comment "Allowed outbound TCP ports"
        # Baseline required egress: DNS, HTTP, HTTPS
        elements = { 53, 80, 443 }
    }

    set udp_ports_in {
        type inet_service
        comment "Allowed inbound UDP ports"
    }

    set udp_ports_out {
        type inet_service
        comment "Allowed outbound UDP ports"
        # Baseline required egress: DNS, NTP
        elements = { 53, 123 }
    }

    # =========================================================================
    # HTTP BOT GUARD SETS - IPv6 (v1.21.4)
    # =========================================================================

    set http_bot_suspect6 {
        type ipv6_addr
        flags timeout
        comment "Kernel-populated HTTP bot suspects"
    }

    set http_bot_pending6 {
        type ipv6_addr
        flags timeout
        comment "Awaiting bot classification"
    }

    set http_bot_allow6 {
        type ipv6_addr
        flags timeout
        comment "Verified allowed crawlers"
    }

    set http_bot_grey6 {
        type ipv6_addr
        flags timeout
        comment "Suspicious bots, throttled"
    }

    set http_bot_ban6 {
        type ipv6_addr
        flags timeout
        comment "Denied/malicious bots"
    }

    set http_bot_emergency6 {
        type ipv6_addr
        flags timeout
        comment "Emergency pressure blocks"
    }

    # =========================================================================
    # PER-IP PORT ACCESS SETS (v1.41.0 — concat IP+port for granular access)
    # =========================================================================

    set port_allow_tcp_ipv6 {
        type ipv6_addr . inet_service
        flags timeout
        comment "Per-IP TCP port access"
    }

    set port_allow_udp_ipv6 {
        type ipv6_addr . inet_service
        flags timeout
        comment "Per-IP UDP port access"
    }

    # =========================================================================
    # FORWARDING ALLOWS (v1.235, owner D2=E/D3/D4) — projected at every render from
    # /etc/nftban/forward.d/forward.conf; an empty store = nothing is forwarded.
    # =========================================================================

    set fwd_egress_ifaces {
        type ifname
        comment "D3: admin-approved bridge egress (forward.conf egress records)"
__FWD_EGRESS_ELEMENTS__
    }

    set fwd_uplink_ifaces {
        type ifname
        comment "D3: admin-approved uplinks for that egress (forward.conf uplink records)"
__FWD_UPLINK_ELEMENTS__
    }

    set fwd_publish_tcp_ipv6 {
        type inet_service . ipv6_addr
        flags interval
        comment "D4: admin-approved published TCP host port . source"
__FWD_PUBLISH_TCP6_ELEMENTS__
    }

    set fwd_publish_udp_ipv6 {
        type inet_service . ipv6_addr
        flags interval
        comment "D4: admin-approved published UDP host port . source"
__FWD_PUBLISH_UDP6_ELEMENTS__
    }

    set fwd_antispoof_ifaces {
        type ifname
        comment "v1.241 S2: anti-spoof interfaces (egress records + non-uplink route in-interfaces)"
__FWD_ANTISPOOF6_ELEMENTS__
    }

    set fwd_hostzone_ifaces {
        type ifname
        comment "v1.241 S4: host zones (hostzone records): traffic to this host from these interfaces = host rows only"
__FWD_HOSTZONE6_ELEMENTS__
    }

    set fwd_hostrow_ifaces {
        type ifname
        comment "v1.241 S4: interfaces whose traffic to this host enters fwd_hostzone (a zone or a host drop row)"
__FWD_HOSTROW6_ELEMENTS__
    }

    # =========================================================================
    # BOUNDED RATE-LIMIT STATE (v1.228.6) — see the ip-table block for the full
    # rationale. v4/v6 parity is mandatory: ddos_dns_udp6 measured at 70-71% on
    # two resolvers, so a v4-only fix leaves the same outage latent on v6.
    # =========================================================================
    set syn_meter_v6 {
        type ipv6_addr
        size 65535
        flags dynamic,timeout
        timeout 15s
        comment "v1.228.6 bounded per-IP SYN rate state"
    }

    # /64-aggregate SYN pressure. Prefix keys aggregate many hosts, so the key
    # population is smaller and each key summarises longer-lived behaviour:
    # 10m keeps aggregate visibility without meaningful state cost.
    # This is a `rate over … drop` limiter: at capacity a NEW prefix cannot
    # insert, the rule does not match, and traffic continues to later rules —
    # FAIL_OPEN (bounded protection loss, no outage), surfaced by health.
    set syn_prefix_meter_v6 {
        type ipv6_addr
        size 65535
        flags dynamic,timeout
        timeout 10m
        comment "v1.228.6 bounded /64 SYN-pressure state"
    }

    # =========================================================================
    # NAMED COUNTERS (v1.41.0 — replace anonymous for Prometheus export)
    # =========================================================================

    counter input_invalid_drop {
        comment "Invalid state packets dropped"
    }

    counter input_whitelist_accept {
        comment "Whitelisted IPs accepted"
    }

    counter input_blacklist_manual_drop {
        comment "Manual blacklist drops"
    }

    counter input_blacklist_drop {
        comment "Feed/geoban blacklist drops"
    }

    counter input_port_allow_tcp_accept {
        comment "Per-IP TCP access accepted"
    }

    counter input_port_allow_udp_accept {
        comment "Per-IP UDP access accepted"
    }

    # >>> NFTBAN-GENERATED connlimit base-sets (family 6) — regenerate with scripts/ci/gen-connlimit-projection.sh
    set connlimit_ssh_v6 {
        type ipv6_addr
        size 65535
        flags dynamic
    }
    set connlimit_http_v6 {
        type ipv6_addr
        size 65535
        flags dynamic
    }
    set connlimit_mail_v6 {
        type ipv6_addr
        size 65535
        flags dynamic
    }
    # <<< NFTBAN-GENERATED connlimit base-sets (family 6)

    counter input_ct_ssh_drop {
        comment "SSH conn limit drops"
    }

    counter input_ct_http_drop {
        comment "HTTP conn limit drops"
    }

    counter input_ct_mail_drop {
        comment "Mail conn limit drops"
    }

    # v1.46.0: New input counters (FIX-B, FIX-D, partial FIX-E)
    counter input_loopback_accept {
        comment "Loopback input accepted"
    }

    counter input_established_accept {
        comment "Established/related connection accepted"
    }

    counter input_icmp_accept {
        comment "ICMP/ICMPv6 essential accepted"
    }

    counter input_syn_rate_exceeded {
        comment "SYN not admitted — rate exceeded or non-service port"
    }

    # v1.67.0: IPv6 /64 prefix SYN anti-rotation counter
    counter input_syn_prefix_drop {
        comment "IPv6 /64 prefix SYN rate exceeded (anti-rotation)"
    }

    counter input_service_tcp_accept {
        comment "Inbound TCP service port accepted (post-meter fallback)"
    }

    counter input_service_udp_accept {
        comment "Inbound UDP service port accepted"
    }

    counter output_loopback_accept {
        comment "Loopback output accepted"
    }

    counter output_established_accept {
        comment "Established output accepted"
    }

    counter output_icmpv6_accept {
        comment "ICMPv6 output accepted"
    }

    counter output_tcp_accept {
        comment "Outbound TCP accepted"
    }

    counter output_udp_accept {
        comment "Outbound UDP accepted"
    }

    counter output_egress_audit {
        comment "Unknown egress audit events"
    }

    # v1.42.0: Global aggregate counters (SOC-grade observability)
    counter total_input_accept {
        comment "Total packets accepted on input chain"
    }

    counter total_input_drop {
        comment "Total packets dropped on input chain (policy + explicit)"
    }

    # v1.62.0: Anchor counters — phase boundary markers for structure validation
    counter anchor_hygiene {
        comment "NFTBAN_ANCHOR:ANCHOR_HYGIENE phase boundary"
    }

    counter anchor_trusted {
        comment "NFTBAN_ANCHOR:ANCHOR_TRUSTED phase boundary"
    }

    counter anchor_ban {
        comment "NFTBAN_ANCHOR:ANCHOR_BAN phase boundary"
    }

    counter anchor_established {
        comment "NFTBAN_ANCHOR:ANCHOR_ESTABLISHED phase boundary"
    }

    counter anchor_detect {
        comment "NFTBAN_ANCHOR:ANCHOR_DETECT phase boundary"
    }

    counter anchor_service {
        comment "NFTBAN_ANCHOR:ANCHOR_SERVICE phase boundary"
    }

    counter anchor_final {
        comment "NFTBAN_ANCHOR:ANCHOR_FINAL phase boundary"
    }

    # =========================================================================
    # INPUT CHAIN - Full protections (same as IPv4)
    # =========================================================================

    chain input {
        type filter hook input priority 0; policy drop;

        # ── Phase 0: HYGIENE ──────────────────────────────────────
        counter name anchor_hygiene comment "NFTBAN_ANCHOR:ANCHOR_HYGIENE"

        # 1. Loopback - always allowed (MUST precede invalid-state drop so local
        #    traffic the kernel marks INVALID is never dropped — v1.217.0 LOOPBACK_BEFORE_INVALID)
        iif "lo" counter name input_loopback_accept counter name total_input_accept accept

        # 2. Drop invalid packets (after the loopback carve-out; external INVALID still dropped)
        ct state invalid counter name input_invalid_drop counter name total_input_drop drop comment "invalid state"

        # ── Phase 1: TRUSTED ──────────────────────────────────────
        counter name anchor_trusted comment "NFTBAN_ANCHOR:ANCHOR_TRUSTED"

        # 3. Trust / Block
        ip6 saddr @whitelist_ipv6 counter name input_whitelist_accept counter name total_input_accept accept

        # ── Phase 2: BAN ──────────────────────────────────────────
        counter name anchor_ban comment "NFTBAN_ANCHOR:ANCHOR_BAN"

        iifname != @fwd_antispoof_ifaces ip6 saddr @blacklist_manual_ipv6 counter name input_blacklist_manual_drop counter name total_input_drop drop
        iifname != @fwd_antispoof_ifaces ip6 saddr @blacklist_ipv6 counter name input_blacklist_drop counter name total_input_drop drop
        # v1.241 S4 (32_ C-1): traffic to this host from a host-zone / host-row interface is decided
        # in fwd_hostzone AFTER the bans (bans win) and BEFORE per-IP port access (which must not
        # reopen what a zone closes). Established flows return from there unchanged.
        iifname @fwd_hostrow_ifaces counter jump fwd_hostzone comment "nftban:fwd:hostzone-jump"

        # 3b. Per-IP port access (AFTER blacklist — bans always win)
        ip6 saddr . tcp dport @port_allow_tcp_ipv6 counter name input_port_allow_tcp_accept counter name total_input_accept accept comment "per-IP TCP access"
        ip6 saddr . udp dport @port_allow_udp_ipv6 counter name input_port_allow_udp_accept counter name total_input_accept accept comment "per-IP UDP access"

        # ── Phase 3: ESTABLISHED ──────────────────────────────────
        counter name anchor_established comment "NFTBAN_ANCHOR:ANCHOR_ESTABLISHED"

        # 4. Stateful
        # v1.240: an ICMPv6 echo-request is never accepted here (same reason as the IPv4
        # table): it goes on to the DDoS jump and is accepted at ANCHOR_SERVICE (8b).
        ct state established,related meta l4proto != ipv6-icmp counter name input_established_accept counter name total_input_accept accept
        ct state established,related icmpv6 type != echo-request counter name input_established_accept counter name total_input_accept accept

        # 5a. ICMPv6 errors + echo-reply — accept from any source (echo-request: 8b)
        meta l4proto ipv6-icmp icmpv6 type {
            destination-unreachable,
            packet-too-big,
            time-exceeded,
            parameter-problem,
            echo-reply
        } counter name input_icmp_accept counter name total_input_accept accept comment "ICMPv6 error+echo"

        # 5b. NDP — RFC 4861 conformant (NDP-SOURCE-SCOPE)
        # Hop Limit 255 is the anti-off-link control the RFC actually mandates:
        # §6.1.1/§6.1.2/§7.1.1/§7.1.2 — a receiver MUST discard ND with Hop Limit != 255,
        # i.e. the packet could not possibly have been forwarded by a router.
        # Source SCOPE is not a valid filter for NS/NA/RS:
        #   §4.3 NS — source is any address assigned to the sending interface, or :: during DAD
        #   §4.4 NA — source is any address assigned to the sending interface
        #   §4.1 RS — source is an assigned address, or :: when none is configured yet
        #   §4.2 RA — source MUST be link-local, so that restriction is KEPT, below
        # The previous "fe80::/10 for all four types" rule dropped legitimate global-sourced
        # NS/NA from same-subnet neighbours and all DAD solicitations, so an on-link IPv6
        # peer could not resolve this host and TCP never established. Measured, not theorised.
        # nd-redirect intentionally excluded — unnecessary for servers, attack surface.
        ip6 hoplimit 255 meta l4proto ipv6-icmp icmpv6 type {
            nd-neighbor-solicit,
            nd-neighbor-advert,
            nd-router-solicit
        } counter name input_icmp_accept counter name total_input_accept accept comment "NDP NS/NA/RS — any source, hop-limit 255 (RFC 4861)"
        ip6 hoplimit 255 ip6 saddr fe80::/10 meta l4proto ipv6-icmp icmpv6 type {
            nd-router-advert
        } counter name input_icmp_accept counter name total_input_accept accept comment "NDP RA — link-local source only (RFC 4861 4.2)"

        # ── Phase 4: DETECT ───────────────────────────────────────
        counter name anchor_detect comment "NFTBAN_ANCHOR:ANCHOR_DETECT"

        # 6. CT LIMITS - shared concurrent-connection caps (DROP)
        # v1.233.0: KEYED per source. Each rule inserts the source address into
        # its named dynamic set and counts that source's own connections, so a
        # busy source cannot consume another's allowance. Capacity is declared
        # (size 65535) and exhausts per service, failing OPEN for new sources.
        # >>> NFTBAN-GENERATED connlimit base-rules (family 6) — regenerate with scripts/ci/gen-connlimit-projection.sh
        ct state new tcp dport @ssh_ports add @connlimit_ssh_v6 { ip6 saddr ct count over __CT_LIMIT_SSH__ } counter name input_ct_ssh_drop counter name total_input_drop drop comment "SSH: max __CT_LIMIT_SSH__ concurrent PER SOURCE"
        ct state new tcp dport { 80, 443 } add @connlimit_http_v6 { ip6 saddr ct count over __CT_LIMIT_HTTP__ } counter name input_ct_http_drop counter name total_input_drop drop comment "HTTP: max __CT_LIMIT_HTTP__ concurrent PER SOURCE"
        ct state new tcp dport { 25, 465, 587 } add @connlimit_mail_v6 { ip6 saddr ct count over __CT_LIMIT_MAIL__ } counter name input_ct_mail_drop counter name total_input_drop drop comment "MAIL: max __CT_LIMIT_MAIL__ concurrent PER SOURCE"
        # <<< NFTBAN-GENERATED connlimit base-rules (family 6)

        # 7a. IPv6 /64 PREFIX SYN GATE — anti-address-rotation (v1.67.0)
        # A hostile source rotating addresses within one /64 is caught here
        # before the per-IP meter sees each address independently.
        # Uses limit rate over (inverse match) — drops only when /64 exceeds threshold.
        tcp flags syn ct state new tcp dport @tcp_ports_in update @syn_prefix_meter_v6 { ip6 saddr & ffff:ffff:ffff:ffff:: limit rate over 100/second burst 200 packets } counter name input_syn_prefix_drop counter name total_input_drop drop comment "/64 prefix SYN rate exceeded"

        # 7b. Per-IP SYN RATE — canonical fast-path admission
        # v1.46.0 FIX-B: Two-rule pattern.
        # v1.66.1 FIX: SYN accept restricted to service ports via @tcp_ports_in.
        tcp flags syn ct state new tcp dport @tcp_ports_in update @syn_meter_v6 { ip6 saddr limit rate 25/second burst 50 packets } counter name total_input_accept accept comment "SYN rate OK — service ports only"
        # v1.67.0: Log rate-limited to prevent disk saturation during scan storms.
        # Counters remain unlimited for accurate telemetry.
        tcp flags syn ct state new limit rate 10/second burst 20 packets log prefix "NFTBAN_PORTSCAN: " comment "SYN exceeded log (rate-limited)"
        tcp flags syn ct state new counter name input_syn_rate_exceeded counter name total_input_drop drop comment "SYN rate exceeded"

        # ── Phase 5: SERVICE ──────────────────────────────────────
        counter name anchor_service comment "NFTBAN_ANCHOR:ANCHOR_SERVICE"

        # 8. Directional Services
        tcp dport @tcp_ports_in ct state new counter name input_service_tcp_accept counter name total_input_accept accept
        udp dport @udp_ports_in ct state new counter name input_service_udp_accept counter name total_input_accept accept

        # 8b. ICMPv6 echo-request (v1.240): accepted AFTER the DDoS jump (see the IPv4 table).
        icmpv6 type echo-request counter name input_icmp_accept counter name total_input_accept accept comment "ICMPv6 echo-request after the DDoS jump"

        # ── Phase 6: FINAL ────────────────────────────────────────
        counter name anchor_final comment "NFTBAN_ANCHOR:ANCHOR_FINAL"

        # 9. Log drops (rate limited) — unmatched traffic hits policy drop
        counter name total_input_drop limit rate 10/minute log prefix "nftban: drop: "
    }

    # =========================================================================
    # HOST ZONE (v1.241 S4, 32_): container -> this host, from fwd_hostrow_ifaces only
    # =========================================================================
    # Established/related return to the input chain (bans, DDoS and the echo-request order stay
    # as they are). ICMP errors (and IPv6 neighbour/router discovery) before the anti-spoof check:
    # the bridge is the containers' gateway, and DAD uses the unspecified source. Then drop rows,
    # accept rows, and the final drop for host-zone interfaces. A host-drop-row interface without
    # a zone returns to the input chain after its drop rows.
    chain fwd_hostzone {
        ct state established,related counter return comment "nftban:fwd:hostzone-ct"
        icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit } counter accept comment "nftban:fwd:hostzone-icmp"
        iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment "nftban:fwd:hostzone-antispoof"
__FWD_HOST6_DROP_RULES__
__FWD_HOST6_ACCEPT_RULES__
        iifname @fwd_hostzone_ifaces counter drop comment "nftban:fwd:hostzone-drop"
    }

    # =========================================================================
    # FORWARD CHAIN
    # =========================================================================

    chain forward {
        type filter hook forward priority 0; policy drop;
        # v1.235 (owner D2=E 2026-10-06; bans Q1/Q2 2026-10-08, FINAL). The ORDER is part of
        # the decision: bans (a whitelisted source is EXEMPT from the ban, never accepted here)
        # -> return path -> managed allows -> policy drop. A ban matches the SOURCE in either
        # direction: it cuts existing and new flows from a banned client (Q1) and the replies of
        # a banned server to a container-initiated flow (Q2). Every rule is tagged
        # "nftban:fwd:<id>"; a rule in this chain WITHOUT that tag is unmanaged (C20 STOP).
        iifname != @fwd_antispoof_ifaces ip6 saddr != @whitelist_ipv6 ip6 saddr @blacklist_manual_ipv6 counter drop comment "nftban:fwd:ban-manual"
        # v1.241 row 1294 (owner option (i), 2026-12-16): feed / GeoBan / CIDR bans (this set) apply
        # to forwarded traffic entering from WAN/untrusted interfaces; traffic entering from an
        # internal interface (fwd_antispoof_ifaces = egress bridges + route in-interfaces) is
        # governed by the forward policy (route rows, explicit drop). Owner FINAL 2026-12-16:
        # internal networks get port/route ALLOW/DROP only, no IP/CIDR bans of any kind, so the
        # manual-ban match above and the INPUT ban matches carry the same scope.
        iifname != @fwd_antispoof_ifaces ip6 saddr != @whitelist_ipv6 ip6 saddr @blacklist_ipv6 counter drop comment "nftban:fwd:ban"
        ct state established,related counter accept comment "nftban:fwd:ct"
        ct state invalid counter drop comment "nftban:fwd:invalid"
        # v1.241 (BUG-FORWARD-CONTAINER-EGRESS-SOURCE-SPOOFING): a packet entering from an allowed
        # bridge is dropped unless the route back to its SOURCE leaves by that same bridge (the
        # kernel FIB decides; no subnet list to keep in sync). Spoofed, other-bridge and host
        # addresses are dropped; a legitimate container source has its route via its bridge.
        # No `mark` in the lookup: a fwmark policy table would turn the reverse lookup away
        # from the bridge and drop legitimate traffic. Independent of rp_filter and covers IPv6.
        # v1.241 S2: the check covers the egress interfaces and the in-interfaces of route rows
        # (not the uplinks). Then the route rows: every DROP row before every ACCEPT row, and both
        # before the legacy egress/publish accepts, so an explicit drop narrows a legacy allow for
        # its tuple (owner N1). Established/related flows were accepted above: a new drop row
        # affects new flows only.
        iifname @fwd_antispoof_ifaces fib saddr . iif oif missing counter drop comment "nftban:fwd:antispoof"
__FWD_ROUTE6_DROP_RULES__
__FWD_ROUTE6_ACCEPT_RULES__
        iifname @fwd_egress_ifaces oifname @fwd_uplink_ifaces counter accept comment "nftban:fwd:egress"
        ct status dnat meta l4proto tcp ct original proto-dst . ip6 saddr @fwd_publish_tcp_ipv6 counter accept comment "nftban:fwd:publish-tcp"
        ct status dnat meta l4proto udp ct original proto-dst . ip6 saddr @fwd_publish_udp_ipv6 counter accept comment "nftban:fwd:publish-udp"
    }

    # =========================================================================
    # OUTPUT CHAIN
    # =========================================================================

    chain output {
        type filter hook output priority 0; policy accept;

        # 1. Loopback - always allowed
        oif "lo" counter name output_loopback_accept accept

        # 2. Stateful - allow responses to established connections
        ct state established,related counter name output_established_accept accept

        # 3. ICMPv6 Essentials (REQUIRED for IPv6 operation - neighbor/router discovery)
        meta l4proto ipv6-icmp counter name output_icmpv6_accept accept

        # 4. Outbound Services (from sets - enforcement ready)
        # NOTE: policy is 'accept' so these are informational until Phase 3
        meta l4proto tcp tcp dport @tcp_ports_out ct state new counter name output_tcp_accept accept comment "allowed outbound TCP"
        meta l4proto udp udp dport @udp_ports_out ct state new counter name output_udp_accept accept comment "allowed outbound UDP"

        # 5. Audit: Log unknown outbound ports (not in sets above)
        # Rate-limited to prevent log flooding on busy servers
        meta l4proto { tcp, udp } ct state new limit rate 5/second counter name output_egress_audit log prefix "NFTBAN_EGRESS_AUDIT6: " comment "audit unknown egress"
    }
}
