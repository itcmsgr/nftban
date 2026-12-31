# NFTBan Timer Classification Guide

**Version:** 1.242.1
**Last Updated:** 2026-12-30

## Timer Tiers

All systemd timers are classified into tiers that determine packaging, default
state, and upgrade reconciliation behavior.

| Tier | Meaning | Default State | Reconciled on Upgrade |
|------|---------|---------------|----------------------|
| **CORE** | Required for correct operation | enabled | Yes (if `NFTBAN_RECONCILE_CORE_TIMERS="true"`) |
| **CONDITIONAL** | Module-specific | see the table below | BotScan timers only |
| **OPTIONAL** | Opt-in features, not required | disabled | No |
| **PRO** | NFTBan Pro subscription only | installed, disabled | No |
| **ON-DEMAND** | Static units, activated by events | static | No |
| **DEPRECATED** | Scheduled for removal | see notes | No |

## Timer Inventory

### CORE Timers (always enabled)

These timers are essential. The installer (`nftban-installer`) enables and starts them on
install and upgrade (unless `NFTBAN_RECONCILE_CORE_TIMERS="false"` in nftban.conf).

| Timer | Schedule | Purpose | Missed Run Impact |
|-------|----------|---------|-------------------|
| `nftban-maintenance.timer` | Every 15min | Log rotation, housekeeping, drift guard | Medium/High |
| `nftban-queue.timer` | Every 5min | Task queue processing (retry/DLQ) | High |
| `nftban-watchdog.timer` | Every 2min | Daemon health monitoring, self-healing | Medium |
| `nftban-health.timer` | Daily 03:00 | System health diagnostics | Low/Medium |
| `nftban-core-feeds.timer` | Daily 03:20 | Threat intelligence feed updates | Medium |
| `nftban-core-geoip.timer` | Weekly Sun 02:30 | GeoIP database updates | Low/Medium |
| `nftban-geoban-refresh.timer` | Weekly Mon 03:30 | GeoBan country-CIDR refresh | Low/Medium |
| `nftban-unified-exporter.timer` | Every 60s | Prometheus/JSON metrics export | Medium |

### CONDITIONAL Timers (module-specific)

The two BotScan timers are enabled by the installer together with the core timers. The others are
not enabled by the installer; `nftban timers status` shows the state of each one.

| Timer | Schedule | Module | Purpose |
|-------|----------|--------|---------|
| `nftban-botscan.timer` | Every 10min | botscan | Clock 3: HTTP Exploit Scanner (BotScan) access-log pattern matching. Runs on `BOTSCAN_ENABLED`, **independent of BotGuard** — not owned by or conditional on the BotGuard module. |
| `nftban-botscan-collector.timer` | Every 5min | botscan | Reads new web access log lines for the next BotScan run |
| `nftban-rbl-check.timer` | Daily 02:00 and 14:00 | rbl | RBL/DNSBL reputation check of the server addresses (external DNS lookups); `nftban rbl enable` |
| `nftban-tunnel.timer` | Every 5min | tunnel | DNS tunnel suspicion scan; `nftban tunnel enable` |
| `nftban-report-daily.timer` | Daily 06:00 | report | Daily report |
| `nftban-rebuild-recovery.timer` | Once, 60s after boot | firewall | Repeats a firewall rebuild that did not complete |

### OPTIONAL Timers (opt-in)

These are installed but disabled by default. Enable manually if needed.

| Timer | Schedule | Purpose | Notes |
|-------|----------|---------|-------|
| `nftban-snapshot.timer` | Hourly | Configuration and statistics snapshots | Low overhead, useful for supportability |
| `nftban-update-check.timer` | Daily 03:30 | Update availability check (read-only) | Opt-in as of v1.241 (off on a fresh install; an upgrade keeps its state); writes cache only |
| `nftban-update-apply.timer` | Weekly Sun 04:00 | Auto-update apply (gated) | Admin opt-in via `nftban update auto enable`. Known limitation as of v1.242: the automatic installation does not complete; the installed version stays as it is |
| `nftban-community-stats.timer` | Daily | Anonymous community statistics | Opt-in |
| `nftban-soak.timer` | Every 2h at HH:17 | Soak validation of a test host | Includes a bounded firewall rebuild |

### PRO Timers (subscription only)

The unit files are in every package, but the timers are off. They work only on a server that is
enrolled in NFTBan Pro.

| Timer | Schedule | Purpose |
|-------|----------|---------|
| `nftban-pro-inventory.timer` | Daily 04:00 | Server inventory collection |
| `nftban-pro-health.timer` | Every 5 min | Health report, as of v1.242; started by `nftban pro enroll`, stopped by `nftban pro disable` |
| `nftban-pro-license.timer` | Every 6h | License validation |

### ON-DEMAND Units (static)

Activated by events, not by schedule.

| Unit | Trigger | Purpose |
|------|---------|---------|
| `nftban-alert@.service` | `OnFailure=` in other units | Service failure alerting |

#### Commit-confirm rollback (as of v1.235)

`nftban-rollback.timer` and `nftban-rollback.service` are retired in v1.235 and removed on upgrade.
`nftban firewall rebuild --confirm` (and the `nftban-apply` wrapper) now arms one transient rollback
unit per apply, named `nftban-commit-rollback-<apply id>`, with the grace period from
`conf.d/recovery.conf` (`NFTBAN_REBOOT_GRACE_PERIOD`). `nftban firewall confirm <apply id>` stops it;
otherwise it restores the applied baseline at the deadline. A pending apply that is still open at
boot is decided by `nftban-commit-confirm-boot.service`. These transient units are not listed above
because they exist only during an apply.

## Services

### CORE Services

| Service | Type | Purpose |
|---------|------|---------|
| `nftband.service` | daemon | Main IPC daemon (nftables writer in normal operation) |
| `nftband.socket` | socket | Socket activation for daemon |

### DEPRECATED Services

| Service | Replaced By | Status |
|---------|-------------|--------|
| ~~`nftban-login-monitor.service`~~ | `nftband` loginmon module (`internal/loginmon`) | Removed in v1.23.0 |

The shell-based login monitor is superseded by the Go daemon's built-in
loginmon module.

### Other Services

| Service | Tier | Purpose |
|---------|------|---------|
| ~~`nftban-api.service`~~ | ~~PRO~~ | ~~REST API server~~ (deprecated; never shipped passively; cleaned at upgrade by packaging — see `docs/systemd/UNITS.md`) |
| `nftban-firewall-init.service` | - | Runs `nftban init` at boot, after `NFTBAN_STARTUP_DELAY` seconds |

The full list of services is in `docs/systemd/UNITS.md`.

## Configuration

### Timer Reconciliation

The `NFTBAN_RECONCILE_CORE_TIMERS` option in `/etc/nftban/nftban.conf` controls
whether package upgrades re-enable core timers.

```bash
# Default: true — core timers are always ensured enabled on upgrade
NFTBAN_RECONCILE_CORE_TIMERS="true"

# Set to false if you intentionally disable core timers
NFTBAN_RECONCILE_CORE_TIMERS="false"
```

Override with `/etc/nftban/nftban.conf.local` for local customization.

### Legacy Timer References

The following timer names are **invalid** and never existed:

- ~~`nftban.timer`~~ — never existed
- ~~`nftban-login.timer`~~ — never existed (service only, no timer)
- ~~`nftban-ddos.timer`~~ — never existed
- ~~`nftban-portscan.timer`~~ — never existed
- ~~`nftban-feeds.timer`~~ — renamed to `nftban-core-feeds.timer`
- ~~`nftban-geoip-update.timer`~~ — renamed to `nftban-core-geoip.timer`
- ~~`nftban-metrics-exporter.timer`~~ — replaced by `nftban-unified-exporter.timer`
- ~~`nftban-connector-exporter.timer`~~ — replaced by `nftban-unified-exporter.timer`
- ~~`nftban-update.timer`~~ — split into `nftban-update-check.timer` + `nftban-update-apply.timer` (v1.71.0)
- ~~`nftban-update.service`~~ — split into `nftban-update-check.service` + `nftban-update-apply.service` (v1.71.0)

The unified exporter timer has `Conflicts=` directives against the legacy
exporter timers to prevent accidental co-existence.

## Expected Timer State (Typical Server)

```
$ systemctl list-timers 'nftban*'

nftban-maintenance.timer        ← CORE (15min)
nftban-queue.timer              ← CORE (5min)
nftban-watchdog.timer           ← CORE (2min)
nftban-health.timer             ← CORE (daily)
nftban-core-feeds.timer         ← CORE (daily)
nftban-core-geoip.timer         ← CORE (weekly)
nftban-geoban-refresh.timer     ← CORE (weekly)
nftban-unified-exporter.timer   ← CORE (60s)
```

With `BOTSCAN_ENABLED=true` (the default; **independent of BotGuard**), also:
```
nftban-botscan.timer            ← HTTP Exploit Scanner (BotScan), 10min
nftban-botscan-collector.timer  ← BotScan log collector, 5min
```
Note: `nftban-botscan.timer` is gated by `BOTSCAN_ENABLED`, NOT by BotGuard. BotGuard being disabled does not disable BotScan.

Suricata adds no timer. Suricata was retired from the active product surface in
v1.228.2 (owner ruling D1-D4); `nftban-suricata.service`,
`nftban-suricata-update.service` and `nftban-suricata-update.timer` are no
longer shipped and are removed from hosts on upgrade. See
`docs/systemd/UNITS.md` for the retirement note.
