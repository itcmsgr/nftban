# Credits

NFTBan stands on work that other people give away for free. This page names them.
Each table is in alphabetical order. The order is not a ranking, and a name here is not an
endorsement of NFTBan by that project or provider, or the other way round.

As of v1.241.1. The names, sources and licences come from this repository (`go.mod`, the feed
catalogue, the RBL provider registry, the package metadata and the CI workflows). Where the
repository does not state a licence, this page says so instead of guessing; the terms of the
project or provider apply. Legal notices are in [NOTICE.md](NOTICE.md).

| Usage | Meaning |
|---|---|
| IN THE PRODUCT | part of NFTBan, or needed on the host when it runs |
| FORMAT SUPPORT | NFTBan reads or writes a format that this project defines |
| BUILD AND TEST | used to build, check or release NFTBan, not needed on a host |
| EXTERNAL DATA SOURCE | data that a host downloads or queries; not shipped by NFTBan |

## Maintainer

Antonios Voulvoulis (see [MAINTAINERS](MAINTAINERS)). To contribute, read
[CONTRIBUTING.md](CONTRIBUTING.md).

## Threat feeds

Usage: EXTERNAL DATA SOURCE. All feeds are off by default; the operator chooses them.
Source: `install/config/feeds.conf`.

| Provider | Feeds in the catalogue | Address | Licence |
|---|---|---|---|
| abuse.ch (Feodo Tracker) | `ABUSECH_FEODO` | https://feodotracker.abuse.ch | not stated in this repository |
| AbuseIPDB | `ABUSEIPDB` (your own API key) | https://api.abuseipdb.com | not stated in this repository |
| blocklist.de | `BLOCKLISTDE_APACHE`, `BLOCKLISTDE_BRUTEFORCE`, `BLOCKLISTDE_MAIL`, `BLOCKLISTDE_SSH` | https://lists.blocklist.de | not stated in this repository |
| FireHOL (blocklist-ipsets) | `FIREHOL_LEVEL1`, `FIREHOL_LEVEL2`, `TOR_EXITS` | https://github.com/firehol/blocklist-ipsets | not stated in this repository |
| GreenSnow | `GREENSNOW` | https://blocklist.greensnow.co | not stated in this repository |
| Spamhaus | `SPAMHAUS_DROP` | https://www.spamhaus.org/drop/ | not stated in this repository |
| StopForumSpam | `STOPFORUMSPAM` | https://www.stopforumspam.com | not stated in this repository |

## Geographic data

Usage: EXTERNAL DATA SOURCE.

| Provider | Used for | Address | Licence |
|---|---|---|---|
| DB-IP (DB-IP Lite) | country of an address (default database) | https://db-ip.com | CC BY 4.0. IP Geolocation by DB-IP |
| IPdeny | address ranges per country (GeoBan) | https://www.ipdeny.com | not stated in this repository |
| MaxMind (GeoLite2) | country or city of an address (optional, your own licence key) | https://www.maxmind.com | not stated in this repository |

## Mail reputation lists (RBL)

Usage: EXTERNAL DATA SOURCE. NFTBan asks these lists about the server's own addresses. The last
column repeats the `license` field of `etc/nftban/conf.d/rbl/registry.conf`. A list can be in the
registry and not be queried by default.

| Provider | Zones | Address | Terms recorded in the registry |
|---|---|---|---|
| abuse.ch | `drone.abuse.ch` | https://www.abuse.ch/ | UNVERIFIED |
| anti-spam.org.cn | `cblless.anti-spam.org.cn`, `cdl.anti-spam.org.cn` | http://www.anti-spam.org.cn/ | UNVERIFIED |
| Barracuda | `b.barracudacentral.org` | http://www.barracudacentral.org/rbl | UNVERIFIED |
| dan.me.uk | `tor.dan.me.uk` | https://www.dan.me.uk/dnsbl | AS_IS_PUBLIC |
| DroneBL | `dnsbl-1.dronebl.org` | https://dronebl.org/ | UNVERIFIED |
| inps.de | `dnsbl.inps.de` | http://dnsbl.inps.de/ | UNVERIFIED |
| PSBL | `psbl.surriel.com` | http://psbl.org/ | UNVERIFIED |
| SpamCop | `bl.spamcop.net` | https://www.spamcop.net/bl.shtml | AS_IS_PUBLIC |
| Spamhaus | `zen.spamhaus.org`, `sbl.spamhaus.org`, `xbl.spamhaus.org`, `pbl.spamhaus.org`, `cbl.abuseat.org` | https://www.spamhaus.org | NO_REDISTRIBUTION_FREE_TIER |
| SpamRATS | `spam.spamrats.com` | http://www.spamrats.com/ | UNVERIFIED |
| UCEPROTECT | `dnsbl-1.uceprotect.net`, `dnsbl-2.uceprotect.net`, `dnsbl-3.uceprotect.net` | http://www.uceprotect.net/ | UNVERIFIED |
| URIBL | `multi.uribl.com`, `black.uribl.com` | https://uribl.com/ | NONCOMMERCIAL_UNDER_100K_ELSE_PAID |

## Published address ranges of cloud and CDN providers

Usage: EXTERNAL DATA SOURCE for `nftban trust`. Licence: not stated in this repository.

| Provider | Address |
|---|---|
| Amazon Web Services | https://ip-ranges.amazonaws.com/ip-ranges.json |
| Cloudflare | https://www.cloudflare.com/ips-v4 |
| DigitalOcean | https://www.digitalocean.com/geo/google.csv |
| Fastly | https://api.fastly.com/public-ip-list |
| Google | https://www.gstatic.com/ipranges/cloud.json |
| Microsoft Azure | the weekly ServiceTags file (in the provider list, not available at present) |
| QUIC.cloud | https://quic.cloud/ips |

## Go modules

Usage: IN THE PRODUCT. Source: `go.mod`. Each module carries its licence in its own source;
this repository does not repeat it.

| Module | Required |
|---|---|
| `github.com/beorn7/perks` | indirectly |
| `github.com/cespare/xxhash/v2` | indirectly |
| `github.com/coreos/go-systemd/v22` | directly |
| `github.com/fsnotify/fsnotify` | directly |
| `github.com/google/go-cmp` | indirectly |
| `github.com/google/nftables` | directly |
| `github.com/mdlayher/netlink` | directly |
| `github.com/mdlayher/socket` | indirectly |
| `github.com/munnerz/goautoneg` | indirectly |
| `github.com/oschwald/geoip2-golang` | directly |
| `github.com/oschwald/maxminddb-golang` | directly |
| `github.com/prometheus/client_golang` | directly |
| `github.com/prometheus/client_model` | directly |
| `github.com/prometheus/common` | directly |
| `github.com/prometheus/procfs` | directly |
| `golang.org/x/net` | indirectly |
| `golang.org/x/sync` | indirectly |
| `golang.org/x/sys` | directly |
| `google.golang.org/protobuf` | indirectly |
| `gopkg.in/yaml.v3` | directly |

The programs are written in [Go](https://go.dev/).

## Programs that NFTBan needs on the host

Usage: IN THE PRODUCT. They come from your distribution; NFTBan does not ship them.

acl, bash, bash-completion, bc, curl, gawk, gzip, jq, logrotate, nftables, perl, polkit, procps,
socat, systemd, tar, and the Linux kernel with netfilter.

## Artwork and texts

| Work | Author | Usage | Licence |
|---|---|---|---|
| Contributor Covenant 2.1 (basis of the code of conduct) | Coraline Ada Ehmke and the Contributor Covenant contributors | text in this repository, not on a host | CC BY 4.0 |
| Tux penguin (part of the logo) | Larry Ewing, made with The GIMP | logo | attribution terms of the author, see [NOTICE.md](NOTICE.md) |

## Formats and tools that NFTBan works with

Usage: FORMAT SUPPORT. All are optional. Licence: not stated in this repository.

| Project | What for |
|---|---|
| Chart.js | charts in the HTML statistics report (loaded from jsDelivr by the browser) |
| Grafana | dashboards for the NFTBan metrics |
| Prometheus and node_exporter | metrics text format |
| Suricata | alerts from an external Suricata (EVE JSON) |
| VictoriaMetrics and vmagent | storage and forwarding of metrics |
| Zabbix | metrics through the Zabbix sender |

## Build and test

Usage: BUILD AND TEST. Source: `.github/workflows/`. Licence: not stated in this repository.

- Build systems: AlmaLinux, Debian, Rocky Linux and Ubuntu container images; from v1.243 also openSUSE Leap
- Checks: actionlint, CodeQL, Dependency Review, gitleaks, gosec, govulncheck, lychee,
  OpenSSF Scorecard, OSV-Scanner, REUSE (FSFE), Semgrep, ShellCheck, shfmt, Socket, staticcheck,
  Trivy, yamllint
- Release: SLSA GitHub generator, Syft (Anchore)
- GitHub Actions by other authors: `dorny/paths-filter`, `peter-evans/create-pull-request`,
  `softprops/action-gh-release`

## Something missing or wrong?

Open an [issue](https://github.com/itcmsgr/nftban/issues) or write to contact@nftban.com.
