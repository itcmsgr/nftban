# LoginMon Subnet Aggregation (since v1.113)

> Closes **`D-LOGINMON-EXIM-SUBNET-ROTATION-GAP`** from a production incident on 2026-05-13: a distributed `203.0.113.0/24` SMTP brute force where each individual IP made only 1-2 attempts and never crossed the per-IP ban threshold.

## What it does

The LoginMon `Scorer` tracks aggregate event counts per `/24` (IPv4) or `/64` (IPv6) subnet in addition to per-IP scores. When a configurable number of distinct IPs from the same subnet generate enough `EXIM_AUTH_FAIL` events within a rolling window, the feature either only counts the event (observe) or bans the entire CIDR.

The per-IP scoring path is unchanged. Subnet aggregation runs in parallel and triggers only when the per-IP path would miss the attack (because each IP's score stays below threshold).

## Opt-in, observe-first

The feature is **disabled by default**. To enable, set in `/etc/nftban/conf.d/login/scorer.conf.local` (or in `/etc/nftban/nftban.conf.local`):

```sh
LOGINMON_EXIM_SUBNET_AGG_ENABLED=true
LOGINMON_EXIM_SUBNET_AGG_MODE=observe       # observe | enforce
```

Operators are encouraged to begin in `observe` mode for at least one full attack cycle. Pressure-event counts are visible in `nftban login stats` and in `nftban login stats --json`. Once the operator is confident the false-positive rate is acceptable, switch to `enforce`. `enforce` bans only when `LOGIN_ACTION_MODE` is `ban` or `both` (default `both`); with `alert` nothing is banned.

## Configuration reference

| Env key | Type | Default | Description |
|---|---|---|---|
| `LOGINMON_EXIM_SUBNET_AGG_ENABLED` | bool | `false` | Master toggle. Must be explicitly set to `true`. |
| `LOGINMON_EXIM_SUBNET_AGG_MODE` | string | `observe` | `observe` (count only) or `enforce` (ban CIDR). |
| `LOGINMON_EXIM_SUBNET_WINDOW` | duration | `5m` | Rolling-window duration. When it has expired, the counts reset and the trigger is armed again. |
| `LOGINMON_EXIM_SUBNET_UNIQUE_IPS` | int | `5` | Minimum number of distinct IPs in window required to trigger. |
| `LOGINMON_EXIM_SUBNET_MIN_TOTAL_EVENTS` | int | `10` | Minimum total events in window required to trigger. Both this AND unique-IPs threshold must be met. |
| `LOGINMON_EXIM_SUBNET_IPV4_PREFIX` | int | `24` | Aggregation prefix bits for IPv4. `/24` covers a typical hosting-provider rotation block. |
| `LOGINMON_EXIM_SUBNET_IPV6_PREFIX` | int | `64` | Aggregation prefix bits for IPv6. `/64` is a single end-user allocation. |
| `LOGINMON_EXIM_SUBNET_ACTION` | string | `ban_cidr` | Action on trigger. Only `ban_cidr` is implemented. The labels `pressure_score` and `dynamic_threshold` are accepted, but they do the same as `ban_cidr`. |
| `LOGINMON_EXIM_SUBNET_CIDR_BAN_DURATION` | duration | `24h` | Duration for subnet bans. `0` = permanent. |

## False-positive guards

These guards apply before a trigger fires:

1. **Reason filter** — only `EXIM_AUTH_FAIL` events count toward subnet aggregation. Other LoginMon reasons (SSH, FTP, panel logins) are not aggregated by subnet.
2. **Dual threshold** — both the unique-IP count AND the total-event count must cross their respective thresholds.
3. **Window** — the window starts with the first event of a subnet. When it has expired, the next event resets the counts and re-arms the trigger.
4. **Trusted networks** — the scorer has a list of trusted networks, but no configuration key fills it, so it is empty. To protect a mail-relay network, add it to the NFTBan whitelist: the whitelist rules come before the blacklist rules.
5. **Private/internal ranges blocked** — RFC 1918, RFC 4193, link-local, and loopback ranges are never aggregated.
6. **Logging** — a ban in `enforce` mode names the subnet, the triggering IP, the number of distinct IPs and the reason in the journal. In `observe` mode only the counter `subnet_pressure_count` increases; no journal entry is written.

## What gets banned

When `MODE=enforce` and all guards pass, LoginMon publishes a `EventBan` event with `WithIP(<prefix>)` set to the CIDR (e.g., `203.0.113.0/24`). The downstream ban executor accepts CIDR strings via the same path as the canonical `nftban ban <CIDR>` CLI. A range goes to the interval set `blacklist_ipv4` / `blacklist_ipv6`, not to `blacklist_manual_*`. The ban is recorded in `/var/log/nftban/bans.log` with reason `exim_auth_fail_subnet`. Only a permanent ban (duration `0`) is also stored in `/etc/nftban/blacklist.d/`; a timed ban ends at a reboot.

The triggering IP (the IP whose event tripped the threshold) is preserved in the event data field `trigger_ip` for audit attribution.

## Observability

Three fields appear in the JSON output of `nftban login stats --json` under `module`:

```json
{
  "module": {
    ...
    "subnet_pressure_count": 7,
    "subnet_bans_total": 1,
    "subnet_watch_active": 3
  }
}
```

When the feature is disabled or no subnet events have been observed, these fields are omitted (zero values are not emitted).

## What it does NOT do (yet)

- **No own Prometheus metric** for the three subnet counters.
- **No `pressure_score` action.** This reserved label would boost the per-IP score for all IPs in the offending subnet instead of banning the CIDR. Not implemented.
- **No `dynamic_threshold` action.** This reserved label would temporarily lower the per-IP ban threshold for the offending subnet. Not implemented.
- **No cross-module integration with BotGuard or DDoS modules.** Subnet aggregation is currently LoginMon-only.
- **No persistent state.** The subnet map is in-memory only; restarts reset state. The 5-minute window granularity makes persistence unnecessary.

## Performance characteristics

- Subnet map sits alongside the per-IP map under the same `Scorer.mu` write-lock. Hot-path overhead per `RecordVerdict` call is a few map ops (one for `getOrCreateSubnetState`, one to record the event into `UniqueIPs`, one for the cap check).
- `MaxTracked` caps the subnet map at 10,000 prefixes by default. New prefixes are declined when the cap is reached (no LRU eviction).
- Memory bound per tracked subnet: one `SubnetState` (~80 bytes fixed) plus `UniqueIPs` map (~16 bytes per IP). At the default `MIN_TOTAL_EVENTS=10` threshold, a fully-loaded subnet entry holds at most a few dozen IPs typically; worst case ~1 KB per subnet × 10,000 cap = ~10 MB.

## Verification / acceptance

After enabling on a host with active attack traffic, expect:

1. `nftban login stats --json | jq '.module.subnet_pressure_count'` increases on each trigger in observe mode; `.module.subnet_bans_total` increases on each ban in enforce mode.
2. `journalctl -u nftband.service | grep -i subnet` shows the bans (enforce mode).
3. In enforce mode, `nft list set ip nftban blacklist_ipv4` shows the CIDR entry.
4. `/var/log/nftban/bans.log` lists the CIDR with reason `exim_auth_fail_subnet`.
5. Existing per-IP bans coexist; subnet bans add to (don't replace) per-IP ban state.

## Related artifacts

- Source: `internal/loginmon/detector/scorer.go` (subnet-aggregation section) and `internal/loginmon/module.go` (config + status integration)
- Tests: `internal/loginmon/detector/scorer_test.go` (`TestSubnetAgg_*` cluster)
