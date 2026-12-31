# Another firewall or fail2ban on the server

As of v1.242.0 NFTBan needs exclusive firewall management. It does not stop,
disable, mask, remove or change ufw, firewalld, CSF, the iptables services or
fail2ban, and it does not move their rules or bans.

When one of them is active, or set to start at boot:

- a new installation is completed, but NFTBan is **not active** and does not
  protect the server yet;
- `nftban enable` names all of them and stops with exit code 20 before it
  changes anything;
- an update of a working NFTBan goes on and names them. `nftban status` then
  says DEGRADED (D-FIREWALL-CONFLICT), because NFTBan is not alone.

Software that is installed, but stopped and disabled, is no conflict.

NFTBan saves a copy of the other firewall's configuration and prints the
folder. The copy is for you. NFTBan does not use it.

`nftban firewall takeover`, `NFTBAN_TAKEOVER=1`, `NFTBAN_PANEL_AUTO_TAKEOVER=1`,
`--takeover` and `--panel-auto-takeover` have no effect any more.

## Before you start

1. Make sure that you have another way in, for example the console of your
   provider. While no firewall is active, every port of the server is open.
2. Write down the ports and addresses that your firewall allows. You enter them
   in NFTBan yourself.
3. See what is active: `nftban health conflicts` (when NFTBan is installed) or
   `systemctl status ufw firewalld csf lfd iptables fail2ban`.

## Switch the other firewall off

Use the commands of that firewall, as root:

| Firewall | Commands |
|----------|----------|
| ufw | `ufw disable` |
| firewalld | `systemctl disable --now firewalld` |
| iptables services | `systemctl disable --now iptables ip6tables` (Enterprise Linux), `systemctl disable --now netfilter-persistent` (Debian, Ubuntu) |
| CSF | `csf -x`, then `systemctl disable --now csf lfd` |
| fail2ban | `systemctl disable --now fail2ban` |

Stopping an iptables service or CSF can also remove the rules of Docker. Run
`systemctl restart docker` afterwards.

**DirectAdmin:** CustomBuild can start CSF again. `da build set csf no` stops
that and keeps the files. `da build remove_csf` deletes `/etc/csf` too, with
`csf.allow` and `csf.deny`; copy these first when you need them.

## openSUSE and SLES (from v1.243)

firewalld is enabled by default on SLES 16.1. <!-- TODO-SLES: confirm the default on the SLES 16.1 test system -->
While firewalld runs, a new installation of NFTBan is completed, but NFTBan is
**not active**. NFTBan never changes firewalld. `nftban health conflicts` prints
the steps. Follow this page: switch firewalld off yourself, then run
`nftban enable`.

On SUSE the systemd unit `nftables.service` conflicts with `firewalld.service`:
when one starts, systemd stops the other. For this reason:

- NFTBan does not enable `nftables.service` on SUSE. `systemctl is-enabled nftables`
  says `disabled`; this is correct.
- `nftban-boot-content.service` starts `nftables.service` at boot while NFTBan is
  on. When firewalld is enabled, it leaves that unit alone and loads the NFTBan
  rules itself; `nftban status` then says `DEGRADED` and names the conflict.
- `nftban nftables start` is refused while firewalld runs. `nftban nftables enable`
  is always refused on SUSE; it is not needed.
- The start of `nftables.service` clears all loaded rules. NFTBan does not start it
  while rules are loaded, for example those of Docker; it then starts at the next boot.

Do not run `systemctl start nftables` or `systemctl enable nftables` yourself while
you use firewalld.

Tested in the lab on openSUSE Leap 16.1. SLES 16.1 is planned for v1.243 and is not
tested yet. <!-- TODO-SLES: change this paragraph after the SLES 16.1 test -->

## Then

Run `nftban enable` as root. This one command is enough, also for an
installation that an older version refused (FAILED_AUTHORITY_ABORT). It checks
for other firewalls again. The rules are loaded as a pending change: test a new
SSH connection, then confirm with the command that is shown. Without a confirm
NFTBan goes back by itself.

Check the result with `nftban status`.

| Exit code of `nftban enable` | Meaning |
|---|---|
| 0 | activated, pending until you confirm |
| 20 | another firewall or fail2ban is active or starts at boot; nothing was changed |
| 1 | another reason; the text names it |

After a restore or an uninstall (`RESTORE_*` or `UNINSTALL_*` in
`/var/lib/nftban/state/install_state`) `nftban enable` stops and says so. It does
not reset that record.

## Backups of older versions

Up to v1.241.1 a takeover wrote
`/var/lib/nftban/backup/conflicts_fix_<UTC>_takeover/`. The file `RESTORE` in it
holds the commands to go back by hand. These backups stay.
