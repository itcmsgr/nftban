---
name: Rocky/AlmaLinux Installation Help
about: Having trouble installing NFTBan on Rocky Linux or AlmaLinux?
title: '[Rocky/Alma] Installation issue: '
labels: rocky-linux, almalinux, installation, help-wanted
assignees: ''
---

## System Information

**Operating System:** (Rocky Linux 9/10 / AlmaLinux 9/10)
**NFTBan Version:** (e.g., 1.242.1)

## Installation Command You Tried

```bash
# Paste the exact command you ran here
```

## Error Message

```
# Paste the FULL error message here
```

## Pre-Installation Checks

Before opening this issue, please run these commands and paste the output:

```bash
# 1. Check OS version
cat /etc/os-release | grep -E "^NAME|^VERSION"

# 2. Check nftables
rpm -q nftables

# 3. Check systemd
systemctl --version | head -1
```

**Paste output here:**
```
[paste here]
```

## Installation Steps

NFTBan packages contain **pre-compiled binaries** - no EPEL, CRB or PowerTools needed.

```bash
# Download (version 10: nftban-el10-x86_64.rpm)
wget https://github.com/itcmsgr/nftban/releases/latest/download/nftban-el9-x86_64.rpm

# Install (all deps are in base repos)
sudo dnf install -y ./nftban-el9-x86_64.rpm

# Check. NFTBan is active after the installation, except when another firewall or fail2ban is active
nftban status
```

## Common Issues

### "Unable to find a match: nftban"
Use local file install: `dnf install -y ./nftban-*.rpm` (note the `./`)

### "nftables not available"
Install nftables: `dnf install -y nftables`

### "NFTBan is installed but not active"
Another firewall (CSF, firewalld, ufw, an iptables service) or fail2ban is active. NFTBan does not change it. Switch it off yourself, then run `nftban enable` as root: [how to](https://github.com/itcmsgr/nftban/blob/main/docs/operator/CSF_REMOVAL_AND_TAKEOVER.md).

### Panel server (cPanel/Plesk/DirectAdmin) Run `nftban panel cpanel enable` to open panel ports.

---

## Additional Context

Add any other context about the problem here.
