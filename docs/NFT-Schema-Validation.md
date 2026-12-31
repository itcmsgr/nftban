# NFT Schema Validation (v2.1)

NFTBan uses a canonical nftables schema with strict validation to ensure firewall integrity and security.

> **Document ownership.** This repository document is authoritative for the exact nftables
> ruleset/schema contract — set architecture, security-critical rule ordering, connection
> limits, ICMPv6/ND handling and chain priorities — and is versioned with the code it
> describes. For the conceptual validator model and the operator-facing explanation of how
> NFTBan validates the live ruleset, see the Wiki page
> [NFT Schema & Validator Model](https://github.com/itcmsgr/nftban/wiki/NFT-Schema-Validation).
> The two are not interchangeable: where they overlap, this document is authoritative for
> exact rules and ordering.

## 1. Architectural Strategy

### Strict IP Family Separation

NFTBan uses **separate tables**, not inet dual-stack.

| Table | Family | Purpose |
|-------|--------|---------|
| `ip nftban` | IPv4 | Primary IPv4 enforcement |
| `ip6 nftban` | IPv6 | Primary IPv6 enforcement |

**We explicitly DO NOT use:** `table inet nftban`

**Why?**
- No `_v4/_v6` suffix pollution
- No mixed-family evaluation
- Deterministic rule resolution
- Cleaner validation logic
- Lower cognitive complexity

## 2. v2.1 Minimal Set Architecture

### Design Principles

- **Two blacklists per family**: single addresses go to `blacklist_manual_*`, feeds and GeoBan ranges go to `blacklist_*`
- **CIDR aggregation**: Lower memory, no IP duplicates
- **Timeout support**: Temp bans auto-expire via nftables timeout flag
- **Source tracking**: Done in daemon database, not separate nft sets

The template `install/nftables/nftables.conf.tpl` is the exact list of sets. The main ones:

### IPv4 Sets (`ip nftban`)

| Set | Type | Flags | Purpose |
|-----|------|-------|---------|
| `whitelist_ipv4` | `ipv4_addr` | `interval,timeout` | Trusted IPs (admin, internal) |
| `blacklist_manual_ipv4` | `ipv4_addr` | `timeout` | Bans of single addresses: manual and detectors |
| `blacklist_ipv4` | `ipv4_addr` | `interval,timeout` | Ranges: feeds, GeoBan, CIDR bans |
| `campaign_prefix_ipv4` | `ipv4_addr` | `interval,timeout` | Timed BotScan /24 bans, HTTP/HTTPS only (IPv4 only) |
| `ssh_ports` | `inet_service` | - | Detected sshd ports (SSH connection limit) |
| `tcp_ports_in` | `inet_service` | - | Inbound TCP ports |
| `tcp_ports_out` | `inet_service` | - | Outbound TCP ports |
| `udp_ports_in` | `inet_service` | - | Inbound UDP ports |
| `udp_ports_out` | `inet_service` | - | Outbound UDP ports |
| `port_allow_tcp_ipv4`, `port_allow_udp_ipv4` | address and port | - | Per-IP port access |
| `http_bot_*` | `ipv4_addr` | `timeout` | BotGuard signals and bans |

Other sets hold the state of the rate and connection limits (`syn_meter_v4`, `connlimit_*_v4`) and
the forwarding rules (`fwd_*`).

### IPv6 Sets (`ip6 nftban`)

Same structure with `ipv6_addr` types:
- `whitelist_ipv6`, `blacklist_manual_ipv6`, `blacklist_ipv6` (no campaign prefix set)
- `ssh_ports`, `tcp_ports_in`, `tcp_ports_out`, `udp_ports_in`, `udp_ports_out`

### Ban Pipeline

```
┌──────────────┐
│   Manual     │──┐
├──────────────┤  ├──► blacklist_manual_ipv4/ipv6
│ Auto-detect  │──┘    (temp bans use timeout flag)
├──────────────┤
│   Feeds      │──┐
├──────────────┤  ├──► blacklist_ipv4/ipv6
│   GeoBan     │──┘    (GeoBan is IPv4 only)
└──────────────┘
```

A ban of a whole range (CIDR) goes to `blacklist_ipv4/ipv6`, because only that set holds ranges.

## 3. Module System

### Default State

A disabled module adds no rules of its own. Its base sets exist, but stay empty.

| Module | On a new installation | Enable Command | Config File |
|--------|-----------------------|----------------|-------------|
| DDoS Protection | off | `nftban ddos enable` | `/etc/nftban/conf.d/ddos/classic.conf` |
| Portscan Detection | off | `nftban portscan enable` | `/etc/nftban/conf.d/portscan/main.conf` |
| Threat Feeds | off | `nftban feeds enable` | `/etc/nftban/conf.d/feeds.conf` |
| GeoIP Blocking | on, but no country is selected | `nftban geoban enable` | `/etc/nftban/conf.d/geoban/main.conf` |
| Login Monitor | on | `nftban login enable` | `/etc/nftban/conf.d/login/main.conf` |
| BotScan | on | `nftban botscan enable` | `/etc/nftban/conf.d/botscan/main.conf` |
| BotGuard | off | `nftban botguard enable` | `/etc/nftban/conf.d/botguard/main.conf` |

### Config Hierarchy

1. **Defaults**: `/etc/nftban/conf.d/<module>/<name>.conf` (`main.conf`, `classic.conf`, ...)
2. **User Override**: the same file name with `.local` added, for example `classic.conf.local` (survives upgrades)

### Example Override

```bash
# /etc/nftban/conf.d/ddos/classic.conf.local
DDOS_CLASSIC_SMTP_CONN_LIMIT="50"   # mail limit of the base chain: run `nftban firewall rebuild`
DDOS_CLASSIC_ICMP_RATE="5/second"   # limit of the DDoS module
```

## 4. Directional Service Model

You no longer "open a port." You define:
- **Protocol**: TCP / UDP
- **Direction**: IN / OUT / INOUT
- **State**: NEW only
- **IP Family**: IPv4 / IPv6 (both applied automatically)

### Directional Semantics

| Direction | Chains Affected |
|-----------|-----------------|
| `in` | INPUT chain only |
| `out` | OUTPUT chain only |
| `inout` | Both INPUT and OUTPUT |

Example:
```bash
nftban port add 8080 tcp in      # Inbound only
nftban port add 53 udp inout     # Both directions
```

## 5. Security-Critical Rule Order

The order of rules in the input chain is **non-negotiable**.

### Correct Order (CVE-2025-NFTBAN-001 Prevention)

```
Priority | Rule                            | Purpose
---------|----------------------------------|---------------------------
1        | iif lo accept                   | Loopback first — local traffic never hit by invalid-drop (v1.217.0)
2        | ct state invalid drop           | Malformed packets (external INVALID still dropped, after loopback)
3        | whitelist accept                | Trusted IPs bypass checks
4        | blacklist drop                  | ⚠️ BEFORE established! Manual set, then feeds/GeoBan, then (IPv4) campaign prefixes
4b       | per-IP port access accept       | After the bans, so a ban always wins
5        | ct state established accept     | ✅ NOW safe (after bans); not for ICMP echo-request
6        | ICMPv4/ICMPv6 accept            | Control plane (errors, echo-reply, Neighbor Discovery — see §7)
7a       | CT limits (SSH/HTTP/MAIL)       | Concurrent-connection caps per source (drop only)
7b       | /64 prefix SYN gate (IPv6)      | Anti-rotation: drops /64 >100 SYN/sec
7c       | Per-IP SYN rate limit           | 25/sec terminal accept; above it log and drop
7d       | DDoS module chain               | Only when the module is on
8        | Services (ports) accept         | Public services
8b       | ICMP echo-request accept        | After the DDoS module, so its ICMP limit applies (v1.240)
9        | default deny                    | Drop everything else
```

### Why This Matters

If blacklist appears AFTER `ct state established`, a banned attacker can keep active sessions alive. This is a **security vulnerability**.

## 6. Connection Limits (CT Limits)

### Base Schema Limits (always active)

As of v1.67.0, the base input chain enforces these limits in the DETECT phase:

| Rule | Limit | Scope | Notes |
|------|-------|-------|-------|
| SYN rate | 25/second burst 50 | per source IP | `syn_meter_v4`/`syn_meter_v6`, terminal accept |
| SYN /64 prefix (IPv6) | 100/second burst 200 | per /64 prefix | `syn_prefix_meter_v6`, anti-rotation gate |
| SSH ct count | configurable (default 15) | per source IP | Per `__CT_LIMIT_SSH__` in template |
| HTTP/HTTPS ct count | configurable (default 200) | per source IP | Per `__CT_LIMIT_HTTP__` in template |
| MAIL ct count (ports 25, 465, 587) | configurable (default 30) | per source IP | Per `__CT_LIMIT_MAIL__` in template |

The values come from `DDOS_CLASSIC_SSH_CONN_LIMIT`, `DDOS_CLASSIC_HTTP_CONN_LIMIT` and
`DDOS_CLASSIC_SMTP_CONN_LIMIT` in `/etc/nftban/conf.d/ddos/classic.conf`. They apply also when the
DDoS module is off, after `nftban firewall rebuild`.

#### `ct count` scope: per source IP

As of v1.233.0 each `ct count` rule is keyed by the source address
(`add @connlimit_ssh_v4 { ip saddr ct count over N }`), so:

- every source has its **own** allowance; one busy source cannot use up that of another;
- **ESTABLISHED connections count** toward the cap; it is not a new-connection
  rate limit;
- exceeding the cap **DROPs** the packet. There is no log, no event and no
  detector input, so a `ct count` limit never produces a ban;
- each set holds 65535 sources. When it is full, the limit does not apply to further
  sources.

### DDoS Module Limits (when `nftban ddos enable`)

As of v1.67.1, the DDoS classic module only adds limits that are **not covered** by the base schema:

| Service | Limit | Scope | Config Variable |
|---------|-------|-------|-----------------|
| DNS/TCP | 50 concurrent | per source IP | `DDOS_CLASSIC_DNS_CONN_LIMIT` |
| DNS/UDP | 50/second burst 50 | per source IP | `DDOS_CLASSIC_DNS_CONN_LIMIT` |
| ICMP | 10/second burst 20 | per source IP | `DDOS_CLASSIC_ICMP_RATE` |
| ICMPv6 | 10/second burst 20 | per source IP | `DDOS_CLASSIC_ICMPV6_RATE` |
| UDP | 100/second burst 200 | per source IP | `DDOS_CLASSIC_UDP_RATE` |

Port 25 has no rule of its own in the module: the base MAIL limit covers it.

### Whitelisted IPs Bypass All Limits

IPs in `whitelist_ipv4/ipv6` are accepted BEFORE any limits are evaluated.

## 7. ICMPv6 Requirements

Blocking all ICMPv6 breaks IPv6 completely. ICMPv6 was split into separate
error/echo and Neighbor Discovery rules as of v1.67.0. The ND half is itself
split into NS/NA/RS and RA, which have different source rules:

**Rule 1 — Errors + echo-reply (any source).** Echo-request is accepted later, after the DDoS module
(row 8b in §5):

```nft
icmpv6 type {
    destination-unreachable,
    packet-too-big,
    time-exceeded,
    parameter-problem,
    echo-reply
} accept
```

**Rule 2 — Neighbor Discovery, RFC 4861 conformant** (not in v1.229.11 and older, which accepted
all four ND types only from `fe80::/10`):

ND is admitted by **Hop Limit 255**, not by source scope. RFC 4861 sets the
permitted source per message type, and only RA is restricted to a link-local
source:

| Type | Permitted source (RFC 4861) | Filter applied |
|---|---|---|
| NS (`nd-neighbor-solicit`) | any address assigned to the sending interface, or `::` during DAD (§4.3) | `ip6 hoplimit 255` |
| NA (`nd-neighbor-advert`) | any address assigned to the sending interface (§4.4) | `ip6 hoplimit 255` |
| RS (`nd-router-solicit`) | an assigned address, or `::` when none is configured yet (§4.1) | `ip6 hoplimit 255` |
| RA (`nd-router-advert`) | **MUST** be link-local (§4.2) | `ip6 hoplimit 255` **and** `ip6 saddr fe80::/10` |

```nft
ip6 hoplimit 255 meta l4proto ipv6-icmp icmpv6 type {
    nd-neighbor-solicit,
    nd-neighbor-advert,
    nd-router-solicit
} accept

ip6 hoplimit 255 ip6 saddr fe80::/10 meta l4proto ipv6-icmp icmpv6 type {
    nd-router-advert
} accept
```

Hop Limit 255 is the anti-off-link control the RFC mandates (§6.1.1, §6.1.2,
§7.1.1, §7.1.2: a receiver MUST discard ND with Hop Limit != 255). A packet
that reached this host with hop limit 255 cannot have been forwarded by a
router, so it is on-link by construction.

The source-scope correction is coupled with Hop Limit 255 enforcement so that
widening the accepted ND source forms does not remove the protocol's on-link
validation boundary. The two are a single design change and are not applied
independently.

`nd-redirect` is intentionally excluded (unnecessary for servers, attack surface).

**Without these:**
- PMTU blackholes (missing error types)
- Neighbor Discovery failure (missing NDP)
- Silent IPv6 routing collapse

## 8. Chain Priorities

### v2.1: Priority 0 (Standard Filter)

```nft
chain input {
    type filter hook input priority 0; policy drop;
}
chain forward {
    type filter hook forward priority 0; policy drop;
}
chain output {
    type filter hook output priority 0; policy accept;
}
```

## 9. Writes Through the Daemon

In normal operation nftables writes go through the Go daemon via IPC:

| Operation | IPC Function |
|-----------|--------------|
| Ban IP | `nft_ipc_ban()` |
| Unban IP | `nft_ipc_unban()` |
| Add element | `nft_ipc_add_element()` |
| Delete element | `nft_ipc_delete_element()` |
| Flush set | `nft_ipc_flush_set()` |
| Apply ruleset | `nft_ipc_apply_ruleset()` |

Reads (`nft list`, `nft get`) are not limited. The firewall rebuild and restore, the boot path and some
repair commands write directly, as root. The full list of these exceptions is in
[ARCHITECTURE-NFT-POLICY.md](ARCHITECTURE-NFT-POLICY.md).

## 10. Validation Functions

`nftban firewall validate` and `nftban validate` use the Go validator
(`/usr/lib/nftban/bin/nftban-validate`). The shell library `lib/nft_schema.sh` has these functions:

| Function | Purpose |
|----------|---------|
| `nftban_nft_validate_tables()` | Check required tables exist |
| `nftban_nft_validate_sets()` | Check required sets exist |
| `nftban_nft_validate_set_flags()` | Verify set types and flags |
| `nftban_nft_validate_chains()` | Verify chains with correct policies |
| `nftban_nft_validate_rule_order()` | Security-critical rule order |
| `nftban_nft_validate_full()` | Run all validations |

### Running Validation

```bash
# Full validation
nftban firewall validate --json

# Check status
nftban status
```

## 11. CVE-2025-NFTBAN-001 Protection

If a legacy table exists with permissive policy:

```nft
table inet filter {
    chain input {
        type filter hook input priority 0; policy accept;
    }
}
```

The NFTBan health check (`nftban health`) reports this table when its input policy is `accept` at
priority 0. In nftables an `accept` ends only its own chain, and a `drop` in the `ip nftban` or
`ip6 nftban` chains stays final. The table is therefore a sign of a second firewall configuration that
needs a review; it does not cancel the bans of NFTBan by itself.

## 12. Deprecated Tables

These tables should NOT exist in v2.1:

| Table | Reason |
|-------|--------|
| `inet nftban` | v0.6.0-beta single inet table |
| `inet nftban_main` | v0.6.x dual-table approach |
| `inet nftban_runtime` | v0.6.x runtime table |

The shell schema check reports them as legacy tables that can be removed.

## 13. Quick Reference

### v2.1 Schema Summary

```
Tables:     ip nftban, ip6 nftban
IP Sets:    whitelist_ipv4/ipv6, blacklist_manual_ipv4/ipv6, blacklist_ipv4/ipv6
Port Sets:  tcp_ports_in/out, udp_ports_in/out, ssh_ports
Policy:     input/forward=drop, output=accept
Priority:   0 (standard filter)
```

### Commands

```bash
# Validation
nftban firewall validate

# Module management
nftban ddos status
nftban ddos enable
nftban ddos disable

# Ban/unban (goes to blacklist_manual_ipv4/ipv6)
nftban ban 192.0.2.10 --reason "spam"
nftban ban 192.0.2.10 --timeout 3600   # temp ban (1 hour)
nftban unban 192.0.2.10

# Ports
nftban port add 8080 tcp in
nftban port status
```

## 14. Final Maturity Assessment

NFTBan v2.1 is:
- ✅ Stateful
- ✅ Directional
- ✅ Protocol-explicit
- ✅ Dual-stack deterministic
- ✅ Schema-validated
- ✅ CVE-protected
- ✅ Single writer in normal operation (exceptions in §9)
- ✅ CIDR aggregated (low memory)
- ✅ Module-based (a disabled module adds no rules)

It is a **structured nftables governance framework**.
