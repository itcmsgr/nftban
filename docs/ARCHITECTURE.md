# NFTBan Architecture

This document describes the high-level architecture of NFTBan, an open-source
Linux Intrusion Prevention System (IPS) and firewall manager built on nftables.

---

## 1. System Overview

```
+==============================================================================+
|                            NFTBan System                                      |
+==============================================================================+
|                                                                              |
|  +-----------------+     Unix Socket IPC      +-------------------------+    |
|  |   nftban CLI    | -----------------------> |      nftband Daemon     |    |
|  |  (Bash scripts) |     /run/nftban/         |        (Go binary)      |    |
|  +-----------------+     nftband.sock         +-------------------------+    |
|         |                                               |                    |
|         | Reads                                         | Writes             |
|         v                                               v                    |
|  +-------------+                              +------------------+           |
|  |   Configs   |                              |    nftables      |           |
|  | /etc/nftban |                              |   (kernel)       |           |
|  +-------------+                              +------------------+           |
|                                                                              |
+==============================================================================+

Key Principle: Single Writer Architecture
  - In normal operation the nftband daemon is the nftables writer
  - The CLI sends bans and set changes to it over the Unix socket
  - Exceptions run as root: firewall rebuild/restore, boot, repair
    (docs/ARCHITECTURE-NFT-POLICY.md lists them)
```

---

## 2. Component Diagram

```
+==============================================================================+
|                              NFTBan Components                                |
+==============================================================================+
|                                                                              |
|  BINARIES (Go)                                                               |
|  +-------------------------------------------------------------------------+ |
|  |                                                                         | |
|  |  +----------------+  +----------------+                                 | |
|  |  |    nftband     |  |  nftban-core   |                                 | |
|  |  |    (daemon)    |  | (fast CLI ops) |                                 | |
|  |  +----------------+  +----------------+                                 | |
|  |         |                   |                                           | |
|  |         | Runs as root      | CAP_NET_ADMIN                             | |
|  |         | (nftables ops)    | (geoip, feeds)                            | |
|  |                                                                         | |
|  +-------------------------------------------------------------------------+ |
|                                                                              |
|  CLI (Bash)                                                                  |
|  +-------------------------------------------------------------------------+ |
|  |                                                                         | |
|  |  /usr/sbin/nftban  --->  /usr/lib/nftban/cli/cmd_*.sh                   | |
|  |                                                                         | |
|  |  Commands: ban, unban, status, stats, health, feeds, geoban, portscan,  | |
|  |            ddos, login, firewall, config, update, report, suricata, ... | |
|  |                                                                         | |
|  +-------------------------------------------------------------------------+ |
|                                                                              |
|  SHARED LIBRARIES (Bash)                                                     |
|  +-------------------------------------------------------------------------+ |
|  |  /usr/lib/nftban/lib/         - Core libraries (IPC, schema, metrics)   | |
|  |  /usr/lib/nftban/core/        - Detection modules (login, ddos, scan)   | |
|  |  /usr/lib/nftban/helpers/     - Utility scripts (audit, trace, queue)   | |
|  |  /usr/lib/nftban/exporters/   - Metrics exporters (unified, prometheus) | |
|  |  /usr/lib/nftban/setup/       - Setup of external monitoring tools      | |
|  +-------------------------------------------------------------------------+ |
|                                                                              |
|  GO CODE                                                                      |
|  +-------------------------------------------------------------------------+ |
|  |  pkg/       PUBLIC boundary - the ONLY importable surface:              | |
|  |             ipc/      - IPC client (external Go integrators)            | |
|  |             version/  - version information                             | |
|  |                                                                          | |
|  |  internal/  ~60 packages, deliberately NOT importable. Includes:        | |
|  |             nftbackend/ - the ONLY authorized nftables WRITE location    | |
|  |             validator/  - zero-side-effect kernel truth validator        | |
|  |             installer/  - install/update/restore lifecycle               | |
|  |             loginmon/ botguard/ botscanmatch/ ddos/ portscan/ geoban/    | |
|  |             feeds/ suricata/ watchdog/ - detection + enforcement engines | |
|  |             setsync/ opqueue/ eventbus/ - serialized application path    | |
|  |             nftbanconf/ configloader/  - configuration loading           | |
|  +-------------------------------------------------------------------------+ |
|                                                                              |
+==============================================================================+
```

---

## 3. Data Flow

### 3.1 Ban Request Flow

```
+==============================================================================+
|                          Ban Request Data Flow                                |
+==============================================================================+

  User/Automation                CLI                     Daemon              nftables
       |                          |                         |                    |
       |  nftban ban 192.0.2.10   |                         |                    |
       |------------------------->|                         |                    |
       |                          |                         |                    |
       |                          |  IPC: {"method":"ban",  |                    |
       |                          |        "params":{       |                    |
       |                          |       "ip":"192.0.2.10" |                    |
       |                          |        }}               |                    |
       |                          |------------------------>|                    |
       |                          |                         |                    |
       |                          |                         |  nft add element   |
       |                          |                         |  ip nftban         |
       |                          |                         |  blacklist_manual  |
       |                          |                         |  _ipv4 {192.0.2.10}|
       |                          |                         |------------------->|
       |                          |                         |                    |
       |                          |                         |<--- OK ------------|
       |                          |                         |                    |
       |                          |  IPC: {"success":true}  |                    |
       |                          |<------------------------|                    |
       |                          |                         |                    |
       |  "192.0.2.10 banned"     |                         |                    |
       |<-------------------------|                         |                    |
       |                          |                         |                    |
```

### 3.2 Detection to Ban Flow

```
+==============================================================================+
|                     Automatic Detection and Ban Flow                          |
+==============================================================================+

  Log Source           Detection Module          Event Bus           nftband
       |                      |                      |                   |
       |  Failed SSH login    |                      |                   |
       |  from 198.51.100.8   |                      |                   |
       |--------------------->|                      |                   |
       |                      |                      |                   |
       |                      |  Score threshold     |                   |
       |                      |  reached (45)        |                   |
       |                      |--------------------->|                   |
       |                      |                      |                   |
       |                      |                      |  BanEvent{        |
       |                      |                      | IP: 198.51.100.8  |
       |                      |                      |    Reason: login  |
       |                      |                      |    Duration: 15m  |
       |                      |                      |  }                |
       |                      |                      |------------------>|
       |                      |                      |                   |
       |                      |                      |                   | nft add
       |                      |                      |                   | element
       |                      |                      |                   |
       |                      |                      |  Logged to        |
       |                      |                      |  /var/log/nftban/ |
       |                      |                      |<------------------|
       |                      |                      |                   |

Detection Modules:
  - Login Monitor    : Tracks SSH/auth failures from journal/logs
  - Port Scan        : Detects port scanning (kernel log, or alerts of an external Suricata)
  - DDoS             : Kernel rate limits and penalty scan
  - Bot Guard        : Classifies HTTP connection behavior (nftables HTTP sets)
  - Bot Scan         : Detects exploit probes and bad bots in web access logs
  - Suricata         : Dormant, no module of its own (see "Suricata Integration")
```

### 3.3 Metrics Collection Flow

```
+==============================================================================+
|                         Metrics Collection Flow                               |
+==============================================================================+

                     +--------------------+
                     |  Unified Exporter  |
                     | (collect-once)     |
                     +--------------------+
                              |
              +---------------+---------------+
              |               |               |
              v               v               v
     +-------------+  +-------------+  +---------------+
     |   Zabbix    |  | Prometheus  |  |  Connectors   |
     |  (default)  |  | (optional)  |  | (ES/Kafka/..) |
     +-------------+  +-------------+  +---------------+

Exporters (cli/lib/nftban/exporters/):
  - nftban_unified_exporter.sh      - Main collector/exporter (Prometheus + textfile);
                                      its parts: _collect.sh, _export.sh, _helpers.sh
  - nftban_exporter_json_compat.sh  - Legacy JSON compatibility layer (dynamic/inventory/combined.json)
  - nftban_export_profile_pro.sh    - Export profile for NFTBan Pro
```

---

## 4. Trust Boundaries

```
+==============================================================================+
|                            Security Trust Boundaries                          |
+==============================================================================+

 +---------------------------------------------------------------------------+
 |                         KERNEL SPACE (Trusted)                             |
 |                                                                            |
 |   +------------------+                                                     |
 |   |    nftables      |  <-- Firewall rules persist here                    |
 |   |    ruleset       |      Survives daemon restart                        |
 |   +------------------+                                                     |
 |           ^                                                                |
 +-----------|-----------------------------------------------------------------+
             | CAP_NET_ADMIN (nftband writes; see 4.1 for
             | the other holders)
 +-----------|-----------------------------------------------------------------+
 |           |              USER SPACE - ROOT BOUNDARY                        |
 |           |                                                                |
 |   +-------+--------+                                                       |
 |   |    nftband     |  User: root                                           |
 |   |    daemon      |  Caps: CAP_NET_ADMIN, CAP_DAC_OVERRIDE                |
 |   +----------------+  Socket: /run/nftban/nftband.sock (0660 root:nftban)  |
 |           ^                                                                |
 +-----------|-----------------------------------------------------------------+
             | Unix Socket IPC (SO_PEERCRED validation)
             | Only root or nftban group members
             |
 +-----------|-----------------------------------------------------------------+
 |           |           USER SPACE - NFTBAN GROUP BOUNDARY                   |
 |           |                                                                |
 |   +-------+--------+    +----------------+    +------------------+         |
 |   |   nftban CLI   |    |  nftban-core   |    |  nftban-health   |         |
 |   | (bash scripts) |    |  (Go binary)   |    |                  |         |
 |   +----------------+    +----------------+    +------------------+         |
 |                                                                            |
 |   nftban CLI: rights of the user who runs it (root or nftban group)        |
 |   nftban-core: file capability CAP_NET_ADMIN, group nftban only            |
 |   nftban-health: system user nftban, ambient CAP_NET_ADMIN                 |
 |   Group membership required for socket access                              |
 |                                                                            |
 +---------------------------------------------------------------------------+

 +---------------------------------------------------------------------------+
 |                    USER SPACE - UNPRIVILEGED BOUNDARY                      |
 |                                                                            |
 |   +----------------+    +----------------+                                 |
 |   | nftban-auditor |    |  Regular Users |                                 |
 |   |    (group)     |    |                |                                 |
 |   +----------------+    +----------------+                                 |
 |                                                                            |
 |   nftban-auditor: systemctl status/show of the NFTBan units (polkit) and   |
 |   /var/lib/nftban/reports/auditors; it cannot run the nftban CLI           |
 |   Regular users: no access to the CLI, the socket or the configuration     |
 |                                                                            |
 +---------------------------------------------------------------------------+

Socket Access Control:
  - Path:        /run/nftban/nftband.sock
  - Permissions: 0660 (owner + group read/write)
  - Ownership:   root:nftban
  - Validation:  SO_PEERCRED checks client UID/GID; each role may call only
                 its own list of methods (cmd/nftband/daemon_ipc_authz.go)
```

### 4.1 Privilege Model

| Component | User | Capabilities | Purpose |
|-----------|------|--------------|---------|
| `nftband` | root | CAP_NET_ADMIN, CAP_DAC_OVERRIDE | nftables rule management |
| `nftban-health` | nftban | CAP_NET_ADMIN | Health monitoring |
| `nftban-unified-exporter` | nftban | CAP_NET_ADMIN | Metrics collection |
| `nftban-firewall-validate` | root | CAP_NET_ADMIN | Validation on demand for the `nftban` group |
| `nftban CLI` | varies | via IPC | User commands |

---

## 5. Directory Structure

```
+==============================================================================+
|                           Directory Layout                                    |
+==============================================================================+

CONFIGURATION (/etc/nftban/)
+-----------------------------------------------------------------------------+
|  /etc/nftban/                                                                |
|  +-- nftban.conf              # Main configuration file                      |
|  +-- nftban.conf.local        # Local overrides (user customization)         |
|  +-- conf.d/                  # Module configurations                        |
|  |   +-- banner.conf          # CLI banner settings                          |
|  |   +-- connectors.conf      # External connector settings                  |
|  |   +-- feeds.conf           # Threat feed definitions and settings         |
|  |   +-- mail.conf            # Email notification settings                  |
|  |   +-- stats.conf           # Statistics settings                          |
|  |   +-- trust.conf           # Trust/whitelist settings                     |
|  |   +-- update.conf          # Auto-update settings                         |
|  |   +-- watchdog.conf        # Resource watchdog settings                   |
|  |   +-- zabbix.conf          # Zabbix monitoring settings                   |
|  |   +-- botguard/            # HTTP bot guard configs                       |
|  |   +-- botscan/             # Bot scan module configs                      |
|  |   +-- ddos/                # DDoS detection configs                       |
|  |   +-- geoban/              # Country blocking configs                     |
|  |   +-- geoip/               # GeoIP database settings                      |
|  |   +-- login/               # Login monitoring configs                     |
|  |   +-- panels/              # Control panel integration (cPanel, etc)      |
|  |   +-- portscan/            # Port scan detection configs                  |
|  |   +-- rbl/                 # RBL (blocklist) settings                     |
|  |   +-- suricata/            # Suricata IDS settings                        |
|  |   +-- tunnel/              # DNS tunnel detection settings                |
|  +-- blacklist.d/             # Blacklisted IPs (daemon-writable)            |
|  +-- whitelist.d/             # Whitelisted IPs (admin-managed)              |
|  +-- geoban.d/                # Banned countries                             |
|  +-- ports.d/                 # Port allow rules                             |
|  +-- access.d/                # Per-IP port access rules                     |
|  +-- forward.d/               # Forwarding allows                            |
|  +-- rules.d/                 # Custom nftables rules                        |
|  +-- patterns.d/              # Operator pattern files (BotScan: override.   |
|  |                            #  local + own *.patterns; shipped rules are   |
|  |                            #  /usr/lib/nftban/data/botscan_* as of 1.234) |
|  +-- connectors/              # External connector configs                   |
|  +-- distros/                 # Distribution-specific configs                |
|  +-- suricata/                # Suricata profiles and rule files             |
+-----------------------------------------------------------------------------+

RUNTIME DATA (/var/lib/nftban/)
+-----------------------------------------------------------------------------+
|  /var/lib/nftban/                                                            |
|  +-- state/                   # Persistent state (bans, counters)            |
|      +-- install_state        # Result of the last installation or repair    |
|  +-- backup/                  # Firewall backups (used by firewall restore)  |
|  +-- snapshots/               # Configuration and statistics snapshots       |
|  +-- feeds/                   # Downloaded threat feed data                  |
|  +-- geoip/                   # GeoIP database files                         |
|  +-- stats/                   # Daemon statistics and history                |
|  +-- queue/                   # Task queue                                   |
|  +-- reports/                 # Generated reports                            |
|  +-- generated/               # Generated policy files                       |
+-----------------------------------------------------------------------------+

RUNTIME (/run/nftban/)
+-----------------------------------------------------------------------------+
|  /run/nftban/                                                                |
|  +-- nftband.sock             # IPC Unix socket (0660 root:nftban)           |
|  +-- set_counts.json          # Cached set sizes                             |
|  /run/nftban-writers/         # root:nftban 2710                             |
|  +-- nftband.pid              # Daemon PID file                              |
|  +-- nft_writers.lock         # Lock shared by the nftables writers          |
+-----------------------------------------------------------------------------+

LOGS (/var/log/nftban/)
+-----------------------------------------------------------------------------+
|  /var/log/nftban/                                                            |
|  +-- nftban.log               # Main application log                         |
|  +-- bans.log                 # Ban/unban history                            |
|  +-- feeds.log, botscan.log   # and other module logs                        |
|  +-- suricata/                # EVE JSON written by an external Suricata     |
+-----------------------------------------------------------------------------+

LIBRARIES (/usr/lib/nftban/)
+-----------------------------------------------------------------------------+
|  /usr/lib/nftban/                                                            |
|  +-- bin/                     # Go binaries (nftband, nftban-core, ...)      |
|  +-- sbin/                    # Helper programs run by the systemd units     |
|  +-- cli/                     # CLI command modules (cmd_*.sh)               |
|  +-- lib/                     # Shared Bash libraries                        |
|  +-- core/                    # Core detection modules                       |
|  +-- exporters/               # Metrics exporters                            |
|  +-- helpers/                 # Utility scripts                              |
|  +-- setup/                   # Setup of external monitoring tools           |
|  +-- cron/                    # maintenance.sh (run by a systemd timer)      |
|  +-- data/                    # Static data files                            |
|  +-- health/                  # Health check scripts                         |
|  +-- tests/                   # Test suites                                  |
+-----------------------------------------------------------------------------+

SYSTEMD UNITS (/usr/lib/systemd/system/; full list: docs/systemd/UNITS.md)
+-----------------------------------------------------------------------------+
|  Core Services:                                                              |
|  +-- nftband.service          # Main daemon                                  |
|  +-- nftband.socket           # Socket activation unit                       |
|  +-- nftban-firewall-init     # Firewall initialization                      |
|                                                                              |
|  Detection (the other detectors run inside nftband):                         |
|  +-- nftban-botscan-collector # Reads new web access log lines               |
|  +-- nftban-botscan           # Analyses them                                |
|                                                                              |
|  Maintenance Timers:                                                         |
|  +-- nftban-health.timer      # Periodic health checks                       |
|  +-- nftban-maintenance.timer # Cleanup and maintenance                      |
|  +-- nftban-core-feeds.timer  # Threat feed updates                          |
|  +-- nftban-core-geoip.timer  # GeoIP database updates                       |
|  +-- nftban-snapshot.timer    # Config and stats snapshots (off by default)  |
|  +-- nftban-unified-exporter  # Metrics export                               |
|  +-- nftban-watchdog.timer    # Self-monitoring                              |
+-----------------------------------------------------------------------------+
```

---

## 6. IPC Protocol

The daemon communicates via a JSON-based protocol over Unix socket. `timeout` is in seconds;
0 or no value means a permanent element:

### Request Format
```json
{
  "method": "ban",
  "params": {
    "ip": "192.0.2.10",
    "timeout": 3600,
    "reason": "port scan"
  }
}
```

### Response Format
```json
{
  "success": true,
  "data": {
    "ip": "192.0.2.10",
    "set": "blacklist_manual_ipv4",
    "status": "banned",
    "permanent": false,
    "protected": false
  }
}
```

### Available Methods
| Method | Description |
|--------|-------------|
| `ping` | Health check |
| `ban` | Ban an IP address |
| `unban` | Remove a ban |
| `status` | Get current status |
| `stats` | Get statistics |
| `check`, `explain_ip` | Tell where an address is listed |
| `add_element`, `delete_element`, `flush_set`, `replace_set` | Change a set |
| `add_port_element`, `delete_port_element` | Change the open ports |
| `access_allow`, `access_revoke` | Per-IP port access |
| `apply_ruleset` | Load an `.nft` file (root) |
| `sync`, `reconcile` | Bring the kernel sets in line with the files |
| `reload` | Reload the configuration |

The full list is in `cmd/nftband/daemon_dispatch.go`.

---

## 7. Fail-Safe Design

```
+==============================================================================+
|                          Fail-Safe Architecture                               |
+==============================================================================+

  Scenario                       Behavior
  --------                       --------

  Daemon Crash                   nftables rules persist in kernel
      |                          Firewall remains ACTIVE
      +------>  systemd          Restart=on-failure restarts daemon
                                 No gap in protection

  Config Error                   Daemon refuses to start
      |                          Existing rules remain in place
      +------>  CLI              Warns user of config issue

  Socket Failure                 CLI operations fail gracefully
      |                          Firewall rules unaffected
      +------>  Fallback         Recovery as root: docs/operator/
                                 EMERGENCY_RECOVERY_AND_ROLLBACK.md

  Rule Update Fail               nftables transaction rolls back
      |                          Previous ruleset remains active
      +------>  Atomic           All-or-nothing guarantee

Key Guarantees:
  1. Rules persist in kernel - survive daemon restart
  2. Atomic transactions - no partial rule updates
  3. Automatic recovery - systemd restarts failed services
  4. No privilege escalation - NoNewPrivileges=true enforced
```

---

## 8. Module Architecture

### Detection Modules

Each detection module follows a consistent pattern:

```
+==============================================================================+
|                        Detection Module Structure                             |
+==============================================================================+

  +------------------+     +------------------+     +------------------+
  |   Log Source     | --> |  Detection Logic | --> |   Ban Decision   |
  +------------------+     +------------------+     +------------------+
         |                        |                        |
         v                        v                        v
  - systemd journal        - Threshold checks        - Duration rules
  - /var/log/*             - Pattern matching        - Severity levels
  - Suricata EVE (*)       - Rate limiting           - Escalation
  - Application logs       - Anomaly detection       - IPC to daemon

Modules:
  +----------------+----------------------------------------+------------------+
  | Module         | Source                                 | Detection Type   |
  +----------------+----------------------------------------+------------------+
  | login          | journal/auth.log                       | Failed logins    |
  | portscan       | kernel log (journal) / Suricata (*)    | Port scanning    |
  | ddos           | nftables meters                        | Flood attacks    |
  | botguard       | nftables HTTP sets                     | HTTP abuse       |
  | botscan        | web access logs                        | Exploit probes   |
  | suricata       | none: dormant                          | none             |
  +----------------+----------------------------------------+------------------+

  (*) only port scan detection in Suricata mode, with an external Suricata
```

### Suricata Integration

The integration is dormant: `nftban suricata status` says `DORMANT / NOT IMPLEMENTED`. NFTBan ships no Suricata
service and does not need Suricata. LoginMon reads no Suricata alerts. `DDOS_MODE=suricata` detects nothing, because
no part of NFTBan reads DDoS alerts. One path exists, for port scan detection only:

```
  +----------------+     +------------------+     +------------------+
  |   Suricata     | --> |  EVE JSON Logs   | --> |   NFTBan Parse   |
  |  IDS (external)|     | /var/log/nftban/ |     | (portscan, Bash) |
  |                |     | suricata/        |     |                  |
  +----------------+     +------------------+     +------------------+
                                                          |
                                                          v
                                                  +------------------+
                                                  |   Ban via IPC    |
                                                  +------------------+

What PORTSCAN_MODE=auto checks before it selects this path:
  1. Binary check    : command -v suricata
  2. Service check   : systemctl is-active suricata
  3. EVE freshness   : Log file < 60s old (configurable)
```

---

## 9. Build and Installation

### Repository Structure

```
nftban/
+-- cmd/                    # Go binaries (7)
|   +-- nftband/                  # Daemon - nftables writer in normal operation
|   +-- nftban-core/              # Fast CLI operations
|   +-- nftban-installer/         # Install/update/restore lifecycle
|   +-- nftban-validate/          # Kernel truth validator (zero-side-effect)
|   +-- nftban-botscan-matcher/   # Bounded-memory BotScan prefilter
|   +-- nftban-detect-ssh-ports/  # Shared SSH port detector (read-only)
|   +-- validate-test/            # Validator test harness
+-- pkg/                    # PUBLIC Go boundary: ipc/ and version/ ONLY
+-- internal/               # ~60 packages, not externally importable
+-- cli/                    # Bash CLI components
|   +-- sbin/               # Main nftban script
|   +-- lib/nftban/         # Install-mirror layout (see README.md)
+-- etc/nftban/             # Default configs
+-- install/                # Installation resources
|   +-- systemd/            # Unit files
|   +-- nftables/           # Firewall template
|   +-- config/             # nftban.conf, feeds.conf, logrotate files
|   +-- apparmor/, selinux/ # Security profiles
|   +-- bash-completion/    # Shell completion
+-- packaging/              # DEB/RPM packaging, polkit rules
+-- build/                  # Path specification and build generators
+-- docs/                   # Documentation
```

### Installation Mapping

| Source | Installed To |
|--------|--------------|
| `cmd/nftband/` | `/usr/lib/nftban/bin/nftband` |
| `cmd/nftban-core/` | `/usr/lib/nftban/bin/nftban-core` |
| `cli/sbin/nftban` | `/usr/sbin/nftban` |
| `cli/lib/nftban/` | `/usr/lib/nftban/` |
| `etc/nftban/` | `/etc/nftban/` |
| `install/systemd/` | `/usr/lib/systemd/system/` |
| `install/nftables/` | `/usr/lib/nftban/templates/` |

---

## 10. Version Information

- **Current Version**: See `/VERSION` file
- **Config Schema**: Module configs in `/etc/nftban/conf.d/`
- **API Version**: v1 (HTTP API)

---

## Document History

| Date | Version | Author | Changes |
|------|---------|--------|---------|
| 2025-02-16 | 1.0.0 | Generated | Initial architecture document |
| 2026-12-30 | 1.242.1 | Antonios Voulvoulis | Paths, units, IPC methods and privilege model checked against the source |
