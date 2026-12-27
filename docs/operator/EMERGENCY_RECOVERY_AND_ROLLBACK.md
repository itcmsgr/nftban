# Emergency recovery and rollback

**Last verified: v1.218.5**, except sections 0 and 2 (evidence collection, rebuild
duration, safe fallback), which were verified against v1.229.12. The
remaining sections have not been re-verified since v1.218.5 and carry that stamp
deliberately rather than a bumped one.

This page is the operator reference for recovering an NFTBan host after a failed update, a broken
firewall reload, an unresponsive daemon, or an accidental self-lockout. Every command and path below
is taken from the shipped code; where a `--help` string or a referenced path is stale, this page says
so and gives the real value.

## Prerequisites

- Root (or a shell that can run `nft`, `systemctl`, and the `nftban` CLI).
- NFTBan installed from an official package. The recovery paths below assume the FHS layout
  (`/usr/lib/nftban/`, `/etc/nftban/`, `/var/lib/nftban/`, `/var/log/nftban/`).
- Keep a second way into the box (console, or a second SSH session on a known-good port) before you
  start recovery work.

## 0. Before you mutate anything: collect evidence

A host in a failed state **is evidence**. Repair, rollback, and rebuild all overwrite the
state that explains what happened. For a serious rebuild, update, or installer incident,
work in this order where it is operationally safe to do so:

1. **Establish whether protection is currently active.** This decides how much time you
   have, and it is a different question from "did the run succeed".
   ```bash
   nft list tables                    # expect: table ip nftban, table ip6 nftban
   systemctl is-active nftables nftband
   nftban health
   ```
2. **Collect the support bundle.**
   ```bash
   nftban support
   ```
   This is read-only and does not mutate the host. It writes
   `/tmp/nftban-support-<timestamp>.tar.gz`.

   To write it to another directory: `nftban support --output /root`.
3. **Preserve the bundle off-host.** Move it out of `/tmp` and copy it away
   (`cp /tmp/nftban-support-*.tar.gz /root/` then `scp`).
   A later repair may destroy the evidence it was collected from, and `/tmp` may be
   cleared on reboot.
4. **Read the installer/rebuild state** — `incident/timeline_installer_run.txt` and
   `incident/phase_timeline.txt` in the bundle, plus
   `/var/lib/nftban/state/install_state`.
5. **Read the validation and rollback result** —
   `incident/timeline_ruleset_lifecycle.txt`.
6. **Identify which stage actually failed**: render, apply, module re-apply, validation, or
   rollback. These have different remedies, and a terminal verdict alone does not name the
   stage.
7. **Only then** consider repair or any other mutation.

> **Do not run `nftban-installer --repair` as a first response.** Repair resumes from the
> phase recorded in the install state and re-runs it in full — which for a `FAILED_REBUILD`
> state means the entire Switch phase, including emergency SSH injection, ghost-table
> cleanup, and another complete firewall rebuild. If the original run's work actually
> succeeded, repair does substantial work to recover from nothing, and overwrites the
> evidence that would have shown that.

### A terminal verdict is not the same as a broken firewall

An installer run can report a terminal failure while the firewall is healthy and enforcing.
The two timelines in the support bundle are kept separate precisely so this is visible:
compare the **ruleset lifecycle** (render → apply → validation → rollback → live state)
against the **installer run** (phase → duration → exit → verdict). A clean ruleset lifecycle
next to a terminal installer verdict reads as a verdict problem, not a protection problem.

Note also that the installer checks its deadline when **entering** a phase. A timeout error
naming phase X can mean the deadline had already expired before X started — X may never have
run at all. Cross-check against the rebuild start/end pairs before attributing a failure to a
phase.

See [Support bundle and incident evidence](SUPPORT_BUNDLE_AND_INCIDENT_EVIDENCE.md) for how
to read each file and how to interpret `UNKNOWN` / `UNAVAILABLE` / `DANGLING`.

## 1. Roll back a failed update

`nftban update` takes a backup as its first phase, before it installs anything. If the backup step
fails, the update aborts unless you pass `--force`.

- **What is captured:** a single `tar -czf` archive of whichever of `usr/lib/nftban`,
  `usr/sbin/nftban`, and `etc/nftban` exist.
- **Where it is written:** `/var/lib/nftban/update-backups/`, as
  `nftban-<version>-<YYYYMMDD-HHMMSS>.tar.gz`.
- **Retention:** the newest `NFTBAN_UPDATE_BACKUP_COUNT` archives are kept (default 3); older ones are
  pruned. As of v1.242 "newest" means the creation time (the modification time of the file); up to
  v1.241.1 the version in the name came first, so after a downgrade the newest backup could be deleted.
  If you copy a backup, keep its time (`cp -p`).
- **If the backup fails:** as of v1.242 the incomplete file is removed. Up to v1.241.1 it stayed and
  could be chosen by a rollback.

Inspect backups without changing anything:

```bash
nftban rollback list      # list available backups (as of v1.241; up to v1.240 use: nftban update list)
nftban update history     # update history
```

Roll back to the most recent backup:

```bash
nftban update rollback    # alias: nftban rollback
```

As of v1.241 any other argument is refused and nothing changes. Up to v1.240.0 every argument except
help was ignored: `nftban rollback --list` restored the latest backup.

As of v1.242 the archive is checked before the first change: it must be readable to its end, contain
`/usr/lib/nftban/VERSION`, `/usr/sbin/nftban` and `/etc/nftban`, and contain the version that its name
says. The rollback prints the chosen backup and the reason. If the check fails, it changes nothing,
exits 1 and names the newest usable backup. It does not switch to that one by itself: set the unusable
file aside with the `mv` command it prints, then run `nftban rollback` again.

A rollback restores files, not the package database. As of v1.242 its output says so when the two then
name different versions, and it names the command that finishes the step: install the package of the
restored version (`dpkg -i` or `rpm -Uvh --replacepkgs --oldpackage`). The exit code is then 3. Until then `nftban update` makes
no new backup and deletes none. Up to v1.241.1 a backup taken after a rollback got
its name from the package database, so its name and its content can differ; v1.242 refuses such a
backup. As of v1.242 the name comes from the installed files.

**After a rollback and a restart (systems with SELinux)**

As of v1.242 `nftban rollback` sets the SELinux types again, and NFTBan starts after a restart (tested on Rocky Linux 9 and AlmaLinux 10). Run the printed package command all the same.

The rest of this section is for a rollback that v1.241.1 did itself, before v1.242.0 was installed or automatically inside the first update. It does not set the types again and prints no package command. If you have not restarted the server yet, run only the third command below. After a restart NFTBan may not start, and the third command alone can fail. Then run these three commands directly one after the other, with no other `nftban` command between them (tested on AlmaLinux 10):

    systemctl stop nftban-unified-exporter.timer nftban-unified-exporter.service nftband.socket
    systemctl reset-failed nftband.service nftband.socket
    rpm -Uvh --replacepkgs --oldpackage <the nftban 1.241.1 .rpm file>

The first command can take 30 seconds. Then look at `nftban status`: rpm can report success although NFTBan was not activated. Look also at `systemctl is-active nftband.socket nftban-unified-exporter.timer`: it must say `active` twice.

Rollback selects the newest `nftban-*.tar.gz`, repairs broken package state if needed, clears any
immutable flags, and extracts the archive over `/`. On a `.deb` system it re-runs
`dpkg --configure -a` afterwards. **This is destructive and has no undo** — it overwrites the current
install with the backup.

Related recovery verbs (printed by the update-failure message):

```bash
nftban update repair      # finish an interrupted install; as of v1.242 it restores no backup. Enterprise Linux: wait until dnf has finished
nftban update force       # re-run the update ignoring the abort guard
nftban update recommit    # re-validate the current install without a restart (nftban-installer --revalidate)
```

As of v1.242 the exit code of `nftban update repair` is 0 only when the package, the firewall check and
the installation record are in order. It is 1 in every other case, and the text says which one it is:
finished in part (the firewall works, but the update was not confirmed or ended with warnings), not
finished, or not known (no usable record, or a record of another version). The text also names the next command.

### What the update checks before it declares success

Any of these failing tells you to roll back:

- the `nftban` nftables table is present in the kernel,
- every detected SSH port is present both in the live kernel set and in durable config (lockout
  guard),
- `nftband` is active, the installed VERSION matches, and the Go validator passes.

## 2. Rebuild the firewall schema

The command is **`nftban firewall rebuild`**. (The bare `nftban rebuild` is an inert stub in this
build — it only prints that rebuild is handled by the distro package. Use the `firewall` form.)

Rebuild applies the base ruleset atomically: it renders to a temporary file, dry-run validates
it with `nft -c -f`, and only on success loads it in a single `nft -f` transaction. If that
validation fails, the existing firewall is left untouched.

That guarantee covers the base ruleset transaction only. After it completes, enabled protection
modules are re-applied by separate invocations, outside that transaction. An individual module
re-apply failure can be reported as a warning without immediately aborting the rebuild. NFTBan then
performs post-rebuild validation and, when a previously PROTECTED host is detected as degraded,
attempts rollback from the pre-rebuild snapshot.

Therefore the base ruleset is validated before application, while the resulting post-rebuild
protection state is evaluated after module re-apply. Rollback is a containment control for a
detected regression; it is not equivalent to making the complete rebuild lifecycle atomic.

The rendered ruleset does its create/delete/define inside one transaction, so packets never see an
empty ruleset. Before the rebuild, NFTBan snapshots the full ruleset to
`/var/lib/nftban/backup/rebuild_<timestamp>/` and backs up the whitelist and blacklist sets (v4 and
v6), so existing bans and whitelist entries are preserved across the rebuild. If the load fails, the
CLI advises `nftban firewall reset --force`.

Verify after a rebuild:

```bash
nft list tables            # must include: table ip nftban  and  table ip6 nftban
nftban health
```

### How long a rebuild may take

A firewall rebuild on a host with large feed sets can run for **several minutes**. The
installer's own phase deadline does not terminate it: `switchop.Rebuild` runs the
subprocess on `context.Background()`, so it is exempt by policy from the 300-second global
wall-clock budget (`cmd/nftban-installer/main.go:51`). A long rebuild is therefore not, by
itself, evidence of a fault.

**That exemption does not cover every caller.** Whether a long rebuild survives depends on
the path that invoked it and on the release:

- **Before v1.229.12** a successful long rebuild **can still** be
  recorded as `FAILED_REBUILD`, `nftban update` imposes a separate 30-second timeout on the
  rebuild subprocess, and the budget is not written to the log — so a support bundle from such
  a host reports it as `UNKNOWN`.
- **As of v1.229.12**, a successful long rebuild is no longer converted
  into a `FAILED_REBUILD` verdict, the separate 30-second `update` door is closed, and the
  global budget is written to `installer.log` as
  `installer global budget=300s deadline=...`, so a bundle can show what the budget was.

**A rebuild that never returns is not bounded.** The rebuild subprocess runs on
`context.Background()` (`internal/installer/switchop/rebuild.go`), so the installer's
deadline cannot terminate it, and nothing wraps the installer itself. NFTBan currently has
**no progress-aware supervision** and therefore **cannot distinguish a long rebuild from a
hung one**. If a rebuild appears stuck, diagnose it from outside the installer — check
whether `nft` is running and whether the process is consuming CPU — rather than assuming a
timeout will resolve it.

### What an automatic rollback changes (as of v1.241)

`nftban firewall rebuild --confirm` and an activation that waits for a confirm are undone when nobody
confirms them. The rollback undoes that one change. It does not go back in time.

| Item | After the rollback |
|---|---|
| Settings (`conf.d` and other configuration files) | as in the last applied configuration |
| Entry in `whitelist.d`, `blacklist.d` or `ports.d` that only this change put in force | removed again, and named in the output |
| Entry that this change dropped while it was still in force | put back, and named in the output |
| Ban, unban, whitelist entry or port from before the change that was already in force | kept |
| Ban, unban, whitelist entry or port made during the confirmation window | kept, in the file and in the kernel |
| Plain `nftban whitelist add` (kernel only, not stored) | may be lost, as at any rebuild; use `--static` or `--ttl` |
| Tables of other software | not touched |

The command prints the files that would return before you confirm. A settings file that somebody edits
during the window is not overwritten: the rollback stops, names the file, and holds NFTBan's writers.

A rollback at boot restores the files; the kernel then loads the last confirmed rules. Bans that exist
only in the kernel do not survive a reboot.

Up to v1.240.0 the rollback restored the whole list files. A ban removed earlier could come back, and
a new ban or whitelist entry could be lost.

Check after a rollback:

```bash
nftban list banned
nftban whitelist verify
```

### Safe fallback ruleset (removed)

As of v1.241, the repository no longer carries `install/nftables/nftables-safe.conf`. It was never
packaged (neither the RPM nor the DEB installed it) and no NFTBan code loaded it, so no host could
use it as a fallback. To restore the NFTBan ruleset, run `nftban firewall rebuild` (atomic,
validated).

## 3. Recover an unresponsive daemon

The runtime daemon is **`nftband.service`** (with `nftband.socket`). It owns IPC and ban/unban
execution.

```bash
systemctl start nftband        # or: systemctl restart nftband
nftban services                # report unit status (alias: nftban service)
nftban services fix            # auto-start stopped NFTBan services
```

Confirm recovery:

```bash
systemctl is-active nftband
nft list tables                # nftban tables present
nftban health
```

### Emergency mode (daemon down)

As of v1.238. When the daemon cannot be started, a root-created marker lets a small set of commands
write to nftables directly. This is a break-glass path; every use logs a warning.

The marker is read by `nftban_ipc_check_or_emergency` (`cli/lib/nftban/lib/nft_ipc.sh`). Only these
commands call it:

- `nftban whitelist add <ip>` and `nftban whitelist remove <ip>` (`cli/lib/nftban/cli/cmd_whitelist.sh`)
- `nftban flush …` (`cli/lib/nftban/cli/cmd_flush.sh`, `_flush_check_daemon`)

`nftban ban` and `nftban unban` are **not** in this list: they go through the daemon IPC
(`nftban-core` → `ipcClient.Ban`) and report an error when the daemon is down. There is no direct
fallback for them.

Enable, as root:

```bash
touch /run/nftban-writers/.emergency_unlock
```

The marker is honoured only when `/run/nftban-writers` is a `root:nftban 2710` directory (as
tmpfiles creates it) or a `root:root 0700` directory, and the marker is a regular file owned by root, not a symlink. Anything else is
ignored with a warning. The pre-v1.238 path `/run/nftban/.emergency_unlock` no longer enables
anything. Setting `NFTBAN_EMERGENCY_MODE=1` in your shell does not enable the commands above either.

Disable after recovery, as root (do this as soon as the daemon is running again):

```bash
rm -f /run/nftban-writers/.emergency_unlock
```

While the daemon is running the marker has no effect, because the daemon IPC path is always tried
first. The marker also disappears at reboot, because `/run` is a tmpfs.

## 4. Emergency flush

```bash
nftban flush all               # EMERGENCY: flush everything
nftban flush blacklist         # or: whitelist | feeds | geoban | ddos
```

`flush all` supports `--dry-run` and `--yes`. The system whitelist is automatically restored even
after `flush all`, so a flush does not strip your trusted-IP protection. Do not interrupt a flush
mid-run.

## 5. Recover from a self-lockout

The kernel ruleset evaluates the whitelist **before** the blacklist: `@whitelist_ipv4 … accept`
precedes the `@blacklist_manual_ipv4 … drop` and `@blacklist_ipv4 … drop` rules (and the same for
IPv6). A whitelisted address bypasses every ban check.

To recover trusted access durably:

```bash
nftban whitelist add --static <your-ip>    # writes whitelist.d/99-manual.conf; survives rebuild
```

A plain `nftban whitelist add <ip>` is runtime-only and is lost on the next rebuild — use `--static`
for recovery.

For an SSH-port lockout: NFTBan's update verification treats an SSH port that is missing from the live
kernel `tcp_ports_in` set as an error ("lockout risk"). The durable SSH port lives in
`/etc/nftban/nftban.conf.local` (`SSH_PORT=` / `TCP_PORTS_IN=`). See
[Changing the SSH port safely](../SSH-PORT-LIFECYCLE.md) for the full lifecycle.

## 6. Uninstall and reinstall

`./uninstall.sh` performs a complete removal: it stops and disables the units and (on `.deb`)
`dpkg --purge nftban-core`.

- **Without `--purge`:** `/etc/nftban` and `/var/lib/nftban` are preserved (configuration and data
  survive), so a reinstall picks up your existing config.
- **With `--purge`:** those directories are removed.

**Removing the package with dnf or apt**

Enterprise Linux, in this order:

    dnf remove --noautoremove nftban-core
    dnf mark install nftables

Read the list of packages before you answer `y`. If `nftables` is in it, answer `N`. Run the second command directly after the first; otherwise the next `dnf autoremove` takes nftables away, and with it all nftables rules.

Before you answer `y` to a later `dnf autoremove`, read its list too. It can name many packages that you still use. To keep one: `dnf mark install <package>`.

Debian and Ubuntu: `apt remove nftban-core` leaves nftables installed. A later `apt autoremove` can remove it. To keep it: `apt-mark manual nftables`.

After the removal NFTBan no longer protects the server. Look at the rules that are left: `nft list ruleset`.

**nftables is already gone (Enterprise Linux)**

If you had changed `/etc/sysconfig/nftables.conf`, your file is kept as `/etc/sysconfig/nftables.conf.rpmsave`. It is not loaded. Rules that were never saved in a file are lost.

Reinstall from the official package for your distro, then confirm with `nftban health` and
`nft list tables`.

## Failure modes and caveats

- **Rollback is destructive.** It overwrites the current install with the newest backup and cannot be
  undone. Read `nftban update list` first.
- **Collect before you repair.** `--repair` re-runs a whole phase and overwrites the state
  that explains the incident. See [section 0](#0-before-you-mutate-anything-collect-evidence).
- **A failed collection is not a zero.** In a support bundle, `UNKNOWN` and `UNAVAILABLE`
  mean the tool could not answer — never that the firewall is empty.
- **CLI output is a report, not proof.** After any recovery, confirm kernel state with `nft list set`
  / `nft list tables`, not the CLI summary alone.
- **Emergency mode is break-glass.** It bypasses the daemon and logs a warning on every operation;
  return to the normal daemon path as soon as `nftband` is healthy.
- **`unbans.log` does not exist.** Unban events are recorded in `bans.log` with `STATUS=UNBANNED` (see
  [Ban forensics](BAN_FORENSICS.md)).

## References

- Update / rollback / repair: `cli/lib/nftban/cli/cmd_update.sh`, `cmd_update_backup.sh`
- Firewall rebuild / atomic apply: `cli/lib/nftban/cli/cmd_firewall.sh`
- Emergency IPC path: `cli/lib/nftban/lib/nft_ipc.sh`
- Flush: `cli/lib/nftban/cli/cmd_flush.sh`
- Whitelist (durable `--static`): `cli/lib/nftban/cli/cmd_whitelist.sh`
- Services: `cli/lib/nftban/cli/cmd_services.sh`
- Ruleset template (whitelist-before-blacklist ordering): `install/nftables/nftables.conf.tpl`
- Installer budget / phase attribution: `cmd/nftban-installer/main.go`
- Rebuild context policy (no hang supervision): `internal/installer/switchop/rebuild.go`
- Related: [Support bundle and incident evidence](SUPPORT_BUNDLE_AND_INCIDENT_EVIDENCE.md),
  [Ban forensics](BAN_FORENSICS.md), [Production baseline](PRODUCTION_BASELINE.md)
