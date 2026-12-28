# Another firewall on the server: ufw, firewalld, CSF, iptables services

As of v1.242.0 NFTBan needs exclusive firewall management. It does not stop,
disable, remove or change another firewall, and it does not move its rules.

When another firewall is active, or set to start at boot:

- a new installation stops before it changes anything;
- `nftban enable` stops before it changes anything;
- an update of a working NFTBan goes on and names the other firewall.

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
   `systemctl status ufw firewalld csf lfd iptables`.

## Switch the other firewall off

Use the commands of that firewall, as root:

| Firewall | Commands |
|----------|----------|
| ufw | `ufw disable` |
| firewalld | `systemctl disable --now firewalld` |
| iptables services | `systemctl disable --now iptables ip6tables` (Enterprise Linux), `systemctl disable --now netfilter-persistent` (Debian, Ubuntu) |
| CSF | `csf -x`, then `systemctl disable --now csf lfd` |

Stopping an iptables service or CSF can also remove the rules of Docker. Run
`systemctl restart docker` afterwards.

**DirectAdmin:** CustomBuild can start CSF again. `da build set csf no` stops
that and keeps the files. `da build remove_csf` deletes `/etc/csf` too, with
`csf.allow` and `csf.deny`; copy these first when you need them.

## Then

- New installation: install the package again.
- Installation that was stopped: `/usr/lib/nftban/bin/nftban-installer --repair`
- NFTBan is installed and switched off: `nftban enable`

Check the result with `nftban status`.

## Backups of older versions

Up to v1.241.1 a takeover wrote
`/var/lib/nftban/backup/conflicts_fix_<UTC>_takeover/`. The file `RESTORE` in it
holds the commands to go back by hand. These backups stay.
