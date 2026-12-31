# NFTBan

**Linux Intrusion Prevention System & nftables Firewall Manager**

[![Version](https://img.shields.io/github/v/tag/itcmsgr/nftban?label=version&sort=semver&color=blue)](https://github.com/itcmsgr/nftban/releases)
[![License: MPL 2.0](https://img.shields.io/badge/License-MPL%202.0-brightgreen.svg)](https://opensource.org/licenses/MPL-2.0)
[![Build: Go 1.26](https://img.shields.io/badge/Build-Go%201.26-00ADD8.svg)](https://go.dev/)
[![FHS Compliant](https://img.shields.io/badge/FHS-Compliant-success)]()
[![IPv4 + IPv6](https://img.shields.io/badge/IPv4%20%2B%20IPv6-supported-brightgreen)]()
[![Packages](https://img.shields.io/badge/packages-DEB%20%7C%20RPM-blue)]()

### CI/CD Status

[![Shell Quality](https://github.com/itcmsgr/nftban/actions/workflows/ci-bash.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/ci-bash.yml)
[![Go Quality](https://github.com/itcmsgr/nftban/actions/workflows/ci-go.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/ci-go.yml)
[![Architecture](https://github.com/itcmsgr/nftban/actions/workflows/ci-architecture.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/ci-architecture.yml)
[![Build Packages](https://github.com/itcmsgr/nftban/actions/workflows/build-packages.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/build-packages.yml)
[![Release](https://github.com/itcmsgr/nftban/actions/workflows/release.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/release.yml)

### Security & Supply Chain

[![SLSA 3](https://slsa.dev/images/gh-badge-level3.svg)](https://slsa.dev)
[![OpenSSF Scorecard](https://img.shields.io/ossf-scorecard/github.com/itcmsgr/nftban?label=OpenSSF%20Scorecard)](https://securityscorecards.dev/viewer/?uri=github.com/itcmsgr/nftban)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/11959/badge)](https://www.bestpractices.dev/projects/11959)
[![CodeQL](https://github.com/itcmsgr/nftban/actions/workflows/codeql.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/codeql.yml)
[![OSV-Scanner](https://github.com/itcmsgr/nftban/actions/workflows/osv-scanner.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/osv-scanner.yml)
[![gitleaks](https://github.com/itcmsgr/nftban/actions/workflows/gitleaks.yml/badge.svg)](https://github.com/itcmsgr/nftban/actions/workflows/gitleaks.yml)

---

NFTBan is an open-source Linux Intrusion Prevention System (IPS) and firewall
manager built on nftables, designed to integrate cleanly with modern Linux
security stacks.

All firewall packet decisions — accept, drop, and policy bypass — are enforced
by nftables in the kernel. NFTBan's controlled daemon and synchronization paths
update the kernel sets they own, while kernel-native rules and meters enforce
traffic policy directly. Observe-only and advisory modules produce findings
without modifying packet enforcement. Health and enforcement-status surfaces
derive their authoritative verdict from kernel and validator evidence.

**Start here** · [Install](#quick-install) · [First checks](#quick-start) · [Known limitations](#known-limitations) · [Report a security issue](SECURITY.md#reporting-security-vulnerabilities)

**Reviewing the project?** See the [architecture and evidence guide](docs/architecture/NFTBAN_ARCHITECTURE_AND_AI_CONTEXT.md)
and [how the maintainer uses AI tools](AI_ASSISTED_DEVELOPMENT.md).

### What NFTBan Provides

- nftables-native enforcement with kernel-managed timeouts
- Threat feed ingestion with CIDR aggregation
- Country blocking via GeoIP (DB-IP Lite default), IPv4 only
- Login brute-force detection for SSH, mail, FTP and supported panel logins (DirectAdmin, cPanel and Plesk)
- Port scan detection from the kernel log
- Network and transport-layer rate limiting and connection limits
- Set-driven SSH concurrent-connection cap (`tcp dport @ssh_ports ct count`) — follows every detected sshd listener port across IPv4/IPv6; after a change of the port run `nftban firewall rebuild`. The limit is 15 connections per source address; more are dropped without logging or banning
- HTTP bot classification (BotGuard) using dedicated nftables HTTP signal sets
- Malicious-HTTP / exploit-probe scanning (BotScan) with durable ban-evidence handoff to the daemon
- Server public IPv4/IPv6 reputation monitoring via DNSBL/RBL checks, with explicit degraded-coverage reporting — observe-only and non-enforcing
- Suricata: the integration is dormant and not needed. Port scan detection can read the alert file of an external Suricata (EVE JSON; see [Known limitations](#known-limitations))
- 4-axis health model with kernel-derived truth validator
- Atomic nftables ruleset transaction (validate before load)
- Structured transactional installer with emergency SSH protection and per-run forensic logging

---

## Truth Authority

| Priority | Component | Role |
|---|---|---|
| 1 | **Kernel** (`nft list ruleset`) | What is actually enforcing |
| 2 | **Validator** (`nftban validate`) | Derives health from kernel evidence |
| 3 | **CLI** (`nftban`) | Health/enforcement-status surfaces present validator-derived truth; other commands manage operator intent and invoke controlled operations |
| 4 | **Config** (`/etc/nftban/`) | Operator intent (not runtime truth) |

When sources disagree on enforcement truth, kernel wins.

---

## Evidence Model

NFTBan derives protection state from kernel-observable evidence. What each
evidence type actually proves:

| Evidence | What it proves |
|---|---|
| Referenced set membership | Enforcement state exists for a rule-linked set |
| Dedicated rule counter increment | Traffic reached that specific enforcement path |
| Shared counter increment | Enforcement occurred, but producer attribution may be unavailable |
| Structure only | Capability is installed, not necessarily active |
| Journal / daemon evidence | Module activity per that module's bounded evidence contract |

Interpretation rules:

- A counter > 0 proves rule traversal; a **shared** counter cannot prove which module caused it.
- Counter = 0 = neutral (not a failure).
- Set membership proves state exists, not that the set is rule-linked, correctly ordered, reachable, or attributable to a specific module.
- Absence of evidence is not evidence of absence.

---

## Protection and Security-Monitoring Modules

| Module | Protects or Monitors | Signal Source | Operation |
|---|---|---|---|
| **DDoS Protection** | Network and transport-layer floods | nftables meters and counters | Kernel-enforced; daemon provides runtime management/telemetry where applicable |
| **BotGuard** (HTTP Guard) | HTTP abuse and connection attacks | nftables HTTP signals | Go daemon with centralized enforcement |
| **BotScan** (HTTP Exploit Scanner) | Malicious HTTP requests and exploit probes | Web access logs | Scheduled scanner + daemon consumer (centralized enforcement) |
| **Portscan Detection** | Reconnaissance and connection scanning | Connection-pattern analysis | Go daemon module + centralized enforcement |
| **Login Monitoring** | Brute-force and authentication abuse | Journald, service logs, panel logs, web-auth logs | Go daemon detection + centralized enforcement (the deprecated `nftban login run` monitor is alert only) |
| **Blacklist & Threat Feeds** | Known hostile addresses | Manual entries and external intelligence feeds | Centrally synchronized enforcement |
| **Suricata Integration** | — | Alert file of an external Suricata (EVE JSON) | Dormant, not an active protection module. Only Portscan Detection has a reader |
| **RBL Monitoring** | Server-IP reputation and mail-delivery blocklisting risk | Public IPv4/IPv6 DNSBL checks | Scheduled and on-demand; observe-only; alerts and reports (no bans, no nftables writes) |
| **DNS Tunnel Detection** | Suspicious DNS behavior | DNS-query analysis | Advisory and non-blocking |

### What is monitored on a hosting server?

Managing panel ports and monitoring sign-ins are separate capabilities.
LoginMon has panel login detectors for DirectAdmin, cPanel and Plesk. Each needs a
readable log in a supported format. Panel detection alone cannot confirm coverage.

- **Roundcube** is monitored for alerts only, never for automatic bans. NFTBan reads its
  `errors` and `userlogins` logs on DirectAdmin, Plesk and standalone installations.
  On cPanel only the installation is recognised. `nftban login status` names the log and
  says what to do when none is found.
- **Website logins** use up to 64 access logs per host. On a server with more sites,
  check which logs are actually included. A healthy firewall can coexist with gaps in login monitoring.

The v1.242 release tests did not measure DDoS protection under a real attack or
validate the full integration with cPanel, Plesk or DirectAdmin.

Suricata integration: dormant. `nftban suricata status` says so and ends with exit code 2. Only port scan
detection can read alerts of an external Suricata, with a known limitation
(see [Known limitations](#known-limitations)).

From v1.243 `nftban status` gives four separate answers: firewall protection, monitoring coverage,
configuration integrity and verification freshness. `nftban login status` then also says for each log source
whether it is quiet, broken, moved or has changed its format. See the
[Health Model](https://github.com/itcmsgr/nftban/wiki/Health-Model).

See the [Architecture Overview](https://github.com/itcmsgr/nftban/wiki/Architecture-Overview)
for the full protection-domain / evidence / runtime taxonomy.

---

## Quick Install

> Packages for all listed targets are built and released through CI. Not every listed
> system is tested with every version. Tiers reflect **recommendation/age**, not support level: **Tier 0** =
> primary/recommended · **Tier 1** = newer releases · **Tier 2** = older supported LTS.

Before you install:

- **Check the package.** In the directory of the downloaded package:
  `wget -O SHA256SUMS https://github.com/itcmsgr/nftban/releases/latest/download/SHA256SUMS && sha256sum -c --ignore-missing SHA256SUMS`.
  Install only when the line of your package says `OK`.
- **64-bit Intel/AMD only.** The packages are for x86_64 (amd64). There is no ARM package.
- **Mail server question.** On Ubuntu the installation can ask about a mail server (Postfix). NFTBan does not need one: choose "No configuration".
- **Another firewall:** NFTBan needs exclusive firewall management and never changes another firewall or fail2ban. When ufw, firewalld, CSF, an iptables service or fail2ban is active or starts at boot, NFTBan is installed but not active: it does not protect the server yet. Switch the other program off yourself, then run `nftban enable` as root: [how to](docs/operator/CSF_REMOVAL_AND_TAKEOVER.md).
- **You use NFTBan together with Fail2ban today:** after the update to v1.242 NFTBan goes on protecting the server, and Fail2ban is not changed. `nftban status` says DEGRADED instead of PROTECTED and names fail2ban. To solve it: `nftban health conflicts`, then as root `systemctl disable --now fail2ban`. NFTBan does not take over the jails or the bans of Fail2ban.
- **Container hosts:** when Docker or Podman already has its firewall rules, NFTBan is installed but not
  active. When it has none yet (service stopped, no container running), NFTBan can be active at once and
  then drops forwarded traffic. Look with `nftban status`, as root, before you start containers.

### Tier 0 — Primary Platforms

> **Debian/Ubuntu:** always run `sudo apt update` first (joined with `&&`, so the install does not run if the refresh fails). On a fresh or long-idle server the local APT index can be stale, and `apt install ./nftban-*.deb` then fails with `Depends: jq but it is not installable` (likewise `socat`), even though the dependencies exist in the archive.

#### Ubuntu 24.04 LTS (Noble)
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-ubuntu24.04-amd64.deb
sudo apt update &&
sudo apt install -y ./nftban-ubuntu24.04-amd64.deb
```

#### Debian 12 (Bookworm)
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-debian12-amd64.deb
sudo apt update &&
sudo apt install -y ./nftban-debian12-amd64.deb
```

#### Rocky / AlmaLinux / RHEL 9
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-el9-x86_64.rpm
sudo dnf install -y ./nftban-el9-x86_64.rpm
```

### Tier 1 — Newer Platforms

#### Ubuntu 26.04 LTS (Resolute Raccoon)
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-ubuntu26.04-amd64.deb
sudo apt update &&
sudo apt install -y ./nftban-ubuntu26.04-amd64.deb
```

#### Debian 13 (Trixie)
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-debian13-amd64.deb
sudo apt update &&
sudo apt install -y ./nftban-debian13-amd64.deb
```

#### Rocky / AlmaLinux / RHEL 10
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-el10-x86_64.rpm
sudo dnf install -y ./nftban-el10-x86_64.rpm
```

#### openSUSE Leap 16 and SUSE Linux Enterprise Server (SLES) 16 — from v1.243

Releases before v1.243 have no package for SUSE. Tested in the lab on openSUSE Leap 16.1 with SELinux Enforcing.
SLES 16.1 is planned for v1.243 and is not tested yet.
<!-- TODO-SLES: change the status after the SLES 16.1 test -->

```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-suse16-x86_64.rpm
wget -O SHA256SUMS https://github.com/itcmsgr/nftban/releases/latest/download/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
# only when the line of the package says OK:
sudo zypper install --allow-unsigned-rpm ./nftban-suse16-x86_64.rpm
```

The RPM has no signature yet, so `zypper` needs `--allow-unsigned-rpm`; the checksum is the check of the file.
While firewalld runs, NFTBan is installed but not active: see
[openSUSE and SLES](docs/operator/CSF_REMOVAL_AND_TAKEOVER.md#opensuse-and-sles-from-v1243).

### Tier 2 — Older Supported LTS Platforms

#### Ubuntu 22.04 LTS (Jammy)
```bash
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-ubuntu22.04-amd64.deb
sudo apt update &&
sudo apt install -y ./nftban-ubuntu22.04-amd64.deb
```


### Known limitations

- **Suricata alert input.** The Suricata integration is dormant. One part works with an external
  Suricata: port scan detection in Suricata mode reads `/var/log/nftban/suricata/eve-alerts.json`.
  If that file is lost or stalls, bans already in the firewall stay, but new port scan bans can stop.
  From v1.243 `PORTSCAN_MODE="auto"` (shipped) always uses the detector of NFTBan; before, it changed to
  Suricata mode when Suricata ran and wrote the file. `nftban portscan mode set suricata` selects that mode.
  The package does not create or rotate that file, and the reader does not keep its read position across a `copytruncate` rotation. Rotating the file by
  hand with `copytruncate` is **not** a verified workaround.
- **openSUSE and SLES (from v1.243).** There is no control panel (cPanel, DirectAdmin, Plesk) on SUSE.
  Suricata is not in the main repository of openSUSE Leap 16.1, only in `server:monitoring`. NFTBan does not
  need it: its Suricata integration is dormant on every distribution. <!-- TODO-SLES: check the Suricata repository on SLES 16.1 -->

Release-specific known issues are listed in [CHANGELOG.md](CHANGELOG.md) under each release.
Standing limitations: [Known Limitations](https://github.com/itcmsgr/nftban/wiki/Known-Limitations-and-Validation-Scope).

---

## Available Packages

### RPM Packages (EL Family)

| Tier | Distribution | Version | Package |
|------|--------------|---------|---------|
| 0 | Rocky / Alma / RHEL / CentOS Stream | 9 | [nftban-el9-x86_64.rpm](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-el9-x86_64.rpm) |
| 1 | Rocky / Alma / RHEL / CentOS Stream | 10 | [nftban-el10-x86_64.rpm](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-el10-x86_64.rpm) |

v1.241.1 was tested on Red Hat Enterprise Linux 9.9 and 10.3 with SELinux Enforcing: new installation,
ban and unban over IPv4 and IPv6, firewall rebuild, maintenance and reboot. All package dependencies
come from BaseOS and AppStream; EPEL is not required. The upgrade from v1.240.0 was tested on Rocky
Linux 9 and 10, not on RHEL. This is a test by the NFTBan project, not a certification by Red Hat.
It was not repeated for v1.242.

Red Hat and Red Hat Enterprise Linux are trademarks of Red Hat, Inc.

### RPM Package (SUSE Family, from v1.243)

| Tier | Distribution | Version | Package | Test |
|------|--------------|---------|---------|------|
| 1 | openSUSE Leap | 16 | `nftban-suse16-x86_64.rpm` | Leap 16.1, lab, SELinux Enforcing |
| 1 | SUSE Linux Enterprise Server (SLES) | 16 | `nftban-suse16-x86_64.rpm` (the same file) | planned for v1.243; SLES 16.1 not tested yet <!-- TODO-SLES: enter the test result --> |

x86_64 only. This is a test by the NFTBan project, not a certification by SUSE.

### DEB Packages (Ubuntu + Debian)

| Tier | Distribution | Version | Package |
|------|--------------|---------|---------|
| 0 | Ubuntu | 24.04 (Noble) | [nftban-ubuntu24.04-amd64.deb](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-ubuntu24.04-amd64.deb) |
| 0 | Debian | 12 (Bookworm) | [nftban-debian12-amd64.deb](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-debian12-amd64.deb) |
| 1 | Ubuntu | 26.04 (Resolute Raccoon) | [nftban-ubuntu26.04-amd64.deb](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-ubuntu26.04-amd64.deb) |
| 1 | Debian | 13 (Trixie) | [nftban-debian13-amd64.deb](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-debian13-amd64.deb) |
| 2 | Ubuntu | 22.04 (Jammy) | [nftban-ubuntu22.04-amd64.deb](https://github.com/itcmsgr/nftban/releases/latest/download/nftban-ubuntu22.04-amd64.deb) |

> Packages are distro-specific and FHS compliant. Use the package matching your exact distribution version. See [Supported Platforms](https://github.com/itcmsgr/nftban/wiki/Supported-Platforms) for the full platform contract.

---

## Quick Start

```bash
# 1. Review readiness and current configuration first
nftban health                                  # 4-axis kernel-derived truth
nftban validate                                # validator verdict

# 2. SAFETY FIRST — whitelist your management/SSH IP before enabling enforcement,
#    so that a detection rule does not ban your address:
#    (from a root shell; --static keeps it after a rebuild or reboot)
nftban whitelist add --static YOUR.MANAGEMENT.IP   # your admin/SSH source IP, IPv4 and IPv6 separately
nftban check YOUR.MANAGEMENT.IP                # confirm it is whitelisted, not banned

# 3. Enable only the modules appropriate for this host
nftban ddos enable
nftban portscan enable
nftban login enable

# 4. Optional, policy-dependent modules (review before enabling)
nftban botguard enable                         # HTTP abuse protection
nftban geoban ban <CC>                         # block a country (operator policy decision)

# Observe-only server-IP reputation check; does NOT modify nftables and issues no bans
nftban rbl server check

# Common operations
nftban ban 192.0.2.10                          # permanent ban
nftban ban 192.0.2.10 --timeout 3600          # 1-hour ban (positive integer seconds)
nftban unban 192.0.2.10
nftban status

# Diagnostics — they change no firewall rules; support writes one archive
nftban health                                  # current protection verdict and findings
nftban login status                            # log sources and login monitoring
nftban port status                             # local sockets and firewall rules
nftban support                                 # collect a diagnostic bundle
```

### Reading the port report

`nftban port status` compares local sockets with firewall rules. It does not test
whether a remote client can connect. A rule can permit a port with no listener
at the time of the check. For example, the DirectAdmin profile reserves TCP
35000–35999 for passive FTP transfers. The report shows such a range in one line;
no listener between transfers is normal.

A terminal of 120 columns also shows where a permission comes from. `UNKNOWN` means that
no NFTBan file lists the port. `nftban port status --full` shows every port and address,
and `--json` gives the same data to programs. If the report says that the FTP server uses
a range that is `NOT ALLOWED`, passive transfers can fail; NFTBan does not open it by itself.

### How long a whitelist entry lasts

| Command | Stored in | Survives sync, rebuild, reload and reboot | Who can run it |
|---|---|---|---|
| `nftban whitelist add <IP>` | kernel set only | no | root or the `nftban` group |
| `nftban whitelist add --ttl 30m <IP>` (`--session` = 1 hour) | `00-session.conf` | yes, until its end time | root |
| `nftban whitelist add --static <IP>` | `99-manual.conf` | yes | root |
| `nftban whitelist management add <IP>` | `99-management.conf` | yes, never pruned | root |
| install, upgrade or `nftban enable` over SSH, also through `sudo` | `00-session.conf` | yes, for 30 minutes | written by the command itself |
| `nftban whitelist sync` | `00-system.conf` | the server's own addresses, recorded so that they are never banned; not in the kernel set | root |

The address that is kept for 30 minutes is not made permanent. When the SSH connection cannot
be identified (console, tmux, automation), nothing is written. Add your own address with `--static`.

`nftban support` writes `/tmp/nftban-support-<timestamp>.tar.gz`; `nftban support --output DIR`
writes it to `DIR` (v1.229.12 and later). Move or copy the bundle somewhere durable before
running any repair — a repair can destroy the state the bundle explains.

`--timeout` requires a positive integer (seconds) — non-integer / negative /
zero / fractional / signed / hex / leading-zero values are rejected at parse
time with a clear ERROR (since v1.141.0). Omit `--timeout` for a permanent ban.
Whitelist both IPv4 and IPv6 management addresses where applicable.

---

## Health States

| State | Meaning | Exit |
|---|---|---|
| **PROTECTED** | All axes pass, system capable of enforcement | 0 |
| **IDLE** | All axes pass, no relevant traffic | 0 |
| **CONVERGING** | A module mode change is still being applied; the state settles by itself | 0 |
| **DEGRADED** | One or more axes fail | 1 |
| **EMERGENCY** | The boot emergency ruleset is loaded instead of the full ruleset | 1 |
| **DOWN** | Critical failure | 2 |
| **UNKNOWN** | The kernel state could not be inspected | 2 |

The exit codes are those of `/usr/lib/nftban/bin/nftban-validate`.

```bash
nftban health           # 4-axis truth table
nftban validate --json  # full validator output
```

---

## Validator Scope

The validator is kernel-first and derives truth from observable evidence.
Kernel-resident evidence (counters, sets, chains) is authoritative for
enforcement state. Some module-specific runtime evidence may come from
bounded daemon or journal observations where defined by the module contract.

Current scope boundaries:

- **Portscan:** the validator reads the kernel counters of the detection rules (`portscan_syn_eligible`, `portscan_syn_logged`). They show that traffic is observed, not that a source was banned.
- **Login Monitoring:** combines kernel, daemon, source-visibility, and bounded journal evidence. Quiet traffic and unavailable input sources are distinguished according to the current health contract.
- **Blacklist:** manual and detector bans have one drop counter (`input_blacklist_manual_drop`), feeds and GeoBan another (`input_blacklist_drop`). Which module or feed caused a drop is not visible from the kernel alone.

The validator reports observable truth, not complete system behavior.

---

## Architecture

```
Kernel (nftables)     ← packet decisions enforced here
  ↑ reads
Go validator          ← derives health state
  ↑ reads
CLI (nftban)          ← health surfaces present validator truth; also drives operations
  ↑ reads
Config (/etc/nftban/) ← operator intent
```

| Component | Type | Purpose |
|---|---|---|
| `nftban` | Shell CLI | Operator interface, configuration management, diagnostics, scheduled workflows, and controlled lifecycle operations |
| `nftband` | Go daemon | Centralized ban execution, detector event processing, evidence consumption (incl. BotScan signals), set synchronization/reconciliation, and runtime module services |
| `nftban validate` | Go binary (impl: `/usr/lib/nftban/bin/nftban-validate`) | Read-only kernel truth validator (~1ms) |

---

## Core Invariants

The following rules define NFTBan behavior:

1. Kernel is the only enforcement authority
2. Validator derives truth from kernel state
3. Health and enforcement-status surfaces derive their authoritative verdict from kernel and validator evidence; other CLI commands manage operator intent and invoke controlled operations
4. Configuration expresses intent, not runtime state
5. Shared evidence cannot be used for attribution

These invariants are enforced by validation logic and CI gates.

---

## Metrics and Observability

The daemon serves runtime metrics at `http://127.0.0.1:9580/metrics` (Prometheus text
exposition format 0.0.4; the `/metrics` endpoint answers loopback clients only). This is the
canonical runtime metrics surface. The listener binds `127.0.0.1:9580` by default. The same
listener serves `/health` and `/api/v1/*` without authentication. A non-loopback
`NFTBAN_API_ADDR` is refused (the daemon falls back to loopback) unless the daemon's environment
sets `NFTBAN_API_ALLOW_INSECURE_BIND=YES`; if you do that, restrict `:9580` to trusted sources.
Validator-backed health surfaces use the validator as their canonical
kernel-evidence source, reducing duplicate nftables inspection.

The watchdog subsystem provides adaptive resource control. It monitors
process, Go runtime, and kernel metrics, and adjusts operating mode
(NORMAL → DEGRADED → SURVIVAL) based on memory and CPU pressure.
Server profile detection (Small/Medium/Large) automatically tunes memory
budgets and CIDR limits based on available RAM.

---

## Go Module Notice

NFTBan is a **system-level firewall product**, not a general-purpose Go library.

### Supported Public Packages

| Package | Purpose |
|---|---|
| [`pkg/ipc`](https://pkg.go.dev/github.com/itcmsgr/nftban/pkg/ipc) | IPC client for daemon communication |
| [`pkg/version`](https://pkg.go.dev/github.com/itcmsgr/nftban/pkg/version) | Version information |

All packages under `internal/` are implementation details.

---

## Requirements

- **Linux**: Rocky / Alma / RHEL 9–10, Ubuntu 22.04 / 24.04 / 26.04 LTS (Resolute Raccoon), Debian 12 / 13;
  from v1.243 openSUSE Leap 16, and SLES 16 as planned (not tested yet) <!-- TODO-SLES: remove the words "as planned (not tested yet)" after the test -->
- **nftables**: 1.0+
- **Bash** and **systemd**: the versions shipped by the platforms listed above (the packages
  declare `bash >= 4.0`; a single cross-platform minimum for systemd is not verified)
- **jq**: JSON processor
- **Public address**: NFTBan can ask public services (api.ipify.org, icanhazip.com, ident.me, ifconfig.me) for the public address of the server.
- **Go 1.26.12+**: For building from source (optional; the `go` directive in `go.mod`)

Ubuntu 26.04 LTS (Resolute Raccoon) is a **Tier 1** target — released, packaged,
and installable — see the [Quick Install — Tier 1](#tier-1--newer-platforms)
section and the [DEB Packages](#deb-packages-ubuntu--debian) table for the
install snippet and `.deb` URL. Tier 0 remains the primary/recommended baseline
(Ubuntu 24.04, Debian 12, EL9).

---

## Security

**SLSA Level 3 provenance for the standalone `nftban-core` release binary** (other
release assets — `nftband` and the complete DEB/RPM packages — are checksum-verified
via `SHA256SUMS`, not covered by that provenance).

Automated checks, with the workflow (and job) that runs each one:

| When | Check | Workflow — job |
|---|---|---|
| Every pull request; **required to merge** | CodeQL | `codeql.yml` — CodeQL Analysis (Go) |
| | ShellCheck | `shellcheck.yml` — ShellCheck - Find bash errors |
| | Semgrep | `semgrep.yml` — Semgrep Scan |
| | gitleaks (secrets) | `gitleaks.yml` — Scan for secrets |
| | gosec, Trivy, govulncheck | `secure-go.yml` — Build, Test, Scan (Go) |
| Every pull request (reported, not required to merge) | OSV-Scanner | `osv-scanner.yml` — OSV Vulnerability Scan |
| | Dependency Review | `dependency-review.yml` — Dependency Review |
| Push to `main` and on a schedule | Go fuzzing | `fuzz.yml` — Fuzz Tests |
| Every release | SBOM (Syft) and `SHA256SUMS` | `release.yml` — Create GitHub Release |
| | SLSA L3 provenance for `nftban-core` | `release.yml` — Build nftban-core (SLSA3) |

GitHub Actions are pinned by commit SHA, with one exception: the SLSA builder
(`release.yml`) must be referenced by its version tag, because a commit-SHA reference
breaks that builder (accepted OpenSSF Scorecard exception).

**Reporting is split by process (shared `security@nftban.com` mailbox):** security
**vulnerabilities** → the private process in [SECURITY.md](SECURITY.md) (GitHub private
Security Advisory preferred; email fallback `security@nftban.com` with a `[SECURITY]`
subject prefix — **never a public issue**). Community/**conduct** reports →
`security@nftban.com` per the [Code of Conduct](.github/CODE_OF_CONDUCT.md).

See [SECURITY.md](SECURITY.md) for vulnerability reporting and full pipeline details.

---

## Documentation

| Section | Link |
|---|---|
| **Wiki Home** | [Complete documentation](https://github.com/itcmsgr/nftban/wiki) |
| **Architecture** | [System design + truth model](https://github.com/itcmsgr/nftban/wiki/Architecture-Overview) |
| **Health Model** | [4-axis derivation](https://github.com/itcmsgr/nftban/wiki/Health-Model) |
| **CLI Reference** | [All commands + trust levels](https://github.com/itcmsgr/nftban/wiki/CLI-Commands-Reference) |
| **Glossary** | [Canonical terminology](https://github.com/itcmsgr/nftban/wiki/Glossary-and-Vocabulary) |
| **Known Limitations** | [Validator scope per module](https://github.com/itcmsgr/nftban/wiki/Known-Limitations-and-Validation-Scope) |
| **Installation** | [Install guide](https://github.com/itcmsgr/nftban/wiki/Installation-Guide) |
| **Architecture / AI context** | [How NFTBan is built, and how to verify it](docs/architecture/NFTBAN_ARCHITECTURE_AND_AI_CONTEXT.md) |
| **Troubleshooting** | [Incident diagnostics + support bundle](https://github.com/itcmsgr/nftban/wiki/Support-Bundle-and-Incident-Diagnostics) |
| **Recovery** | [Emergency recovery and rollback](docs/operator/EMERGENCY_RECOVERY_AND_ROLLBACK.md) |
| **Support bundle contract** | [What `nftban support` collects](docs/operator/SUPPORT_BUNDLE_AND_INCIDENT_EVIDENCE.md) |

---

## Thanks

Thank you to the administrators who test upgrades, the researchers who report issues
privately, and the developers and data providers whose work makes NFTBan possible.
See [Credits and third-party licences](CREDITS.md) and our
[researcher credit policy](SECURITY.md#credit-to-security-researchers).

---

## License

NFTBan Core is licensed under the **Mozilla Public License 2.0 (MPL-2.0)**.

Copyright (c) 2024-2026 Antonios Voulvoulis

MPL-2.0 is file-level copyleft: you may use, modify, and distribute freely.
Modified MPL files must remain open. Your own separate code is unaffected.

| Layer | License |
|---|---|
| Core engine | MPL-2.0 |
| Documentation | MPL-2.0 |
| Pro portal | Commercial |
| Brand assets | All rights reserved |

See [LICENSE](LICENSE) for full text. "NFTBan" is a trademark — forks must use
a different name. See [TRADEMARK.md](TRADEMARK.md).

---

<p align="center">
  <b>NFTBan — Linux IPS & nftables Firewall Manager</b><br>
  <a href="https://nftban.com">nftban.com</a> |
  <a href="https://github.com/itcmsgr/nftban/issues">Report Issue</a> |
  <a href="https://github.com/itcmsgr/nftban/discussions">Discussions</a>
</p>
