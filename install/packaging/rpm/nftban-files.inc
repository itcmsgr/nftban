# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2024-2026 Antonios Voulvoulis
# =============================================================================
# NFTBan RPM %files include
# =============================================================================
# Generated from build/fhs-spec.yaml - DO NOT EDIT
#
# Include in nftban.spec: %include nftban-files.inc
#
# Note: This file contains %dir entries with proper %attr() for directories
#       that are created by the package. Directories marked created_by=tmpfiles
#       are NOT listed here (they are created by systemd-tmpfiles at runtime).
# =============================================================================

# ---------------------------------------------------------------------------
# SYSTEM DIRECTORIES (root:root)
# ---------------------------------------------------------------------------
%dir %attr(0755,root,root) /usr/lib/nftban
%dir %attr(0755,root,root) /usr/lib/nftban/core
%dir %attr(0755,root,root) /usr/lib/nftban/cli
%dir %attr(0755,root,root) /usr/lib/nftban/lib
%dir %attr(0755,root,root) /usr/lib/nftban/bin
%dir %attr(0755,root,root) /usr/lib/nftban/exporters
%dir %attr(0755,root,root) /usr/lib/nftban/setup
%dir %attr(0755,root,root) /usr/lib/nftban/tests
%dir %attr(0755,root,root) /usr/lib/nftban/helpers
%dir %attr(0755,root,root) /usr/lib/nftban/cron
%dir %attr(0755,root,root) /usr/lib/nftban/modules
%dir %attr(0755,root,root) /usr/lib/nftban/sbin
%dir %attr(0755,root,root) /usr/lib/nftban/health
%dir %attr(0755,root,root) /usr/lib/nftban/data
%dir %attr(0755,root,root) /usr/lib/nftban/templates
%dir %attr(0755,root,root) /usr/lib/nftban/tools
%dir %attr(0755,root,root) /usr/lib/nftban/scripts

# ---------------------------------------------------------------------------
# CONFIGURATION DIRECTORIES (root:nftban)
# ---------------------------------------------------------------------------
%dir %attr(0750,root,nftban) /etc/nftban
%dir %attr(0750,root,nftban) /etc/nftban/conf.d
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/ddos
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/portscan
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/login
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/cpanel
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/cwp
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/cyberpanel
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/directadmin
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/generic
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/interworx
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/plesk
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/panels/vesta
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/botscan
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/botguard
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/botguard/profiles
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/suricata
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/tunnel
%dir %attr(0750,root,nftban) /etc/nftban/templates
%dir %attr(0750,root,nftban) /etc/nftban/patterns.d
%dir %attr(0750,root,nftban) /etc/nftban/patterns.d/botscan
%dir %attr(0750,root,nftban) /etc/nftban/whitelist.d
%dir %attr(0750,root,nftban) /etc/nftban/blacklist.d
%dir %attr(0750,root,nftban) /etc/nftban/geoban.d
%dir %attr(0750,root,nftban) /etc/nftban/ports.d
%dir %attr(0750,root,nftban) /etc/nftban/rules.d
%dir %attr(0750,root,nftban) /etc/nftban/access.d
%dir %attr(0750,root,nftban) /etc/nftban/forward.d
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/rbl
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/geoban
%dir %attr(0750,root,nftban) /etc/nftban/conf.d/geoip
%dir %attr(0750,root,nftban) /etc/nftban/nftables.d
%dir %attr(0750,root,nftban) /etc/nftban/ssl
%dir %attr(0750,root,nftban) /etc/nftban/suricata
%dir %attr(0750,root,nftban) /etc/nftban/suricata/profiles
%dir %attr(0750,root,nftban) /etc/nftban/suricata/config
%dir %attr(0750,root,nftban) /etc/nftban/suricata/rules
%dir %attr(0750,root,nftban) /etc/nftban/suricata/cache
%dir %attr(0750,root,nftban) /etc/nftban/suricata/state
%dir %attr(0750,root,nftban) /etc/nftban/suricata/state/last-good
%dir %attr(0750,root,nftban) /etc/nftban/connectors
%dir %attr(0750,root,nftban) /etc/nftban/distros

# ---------------------------------------------------------------------------
# DATA DIRECTORIES (package-territory only; tmpfiles-managed runtime dirs excluded)
# ---------------------------------------------------------------------------
%dir %attr(0770,root,nftban-auditor) /var/lib/nftban/reports/auditors
%dir %attr(0750,nftban,nftban) /var/lib/nftban/community
%dir %attr(0750,root,nftban) /var/lib/nftban

# ---------------------------------------------------------------------------
# SHARED DATA DIRECTORIES (root:root)
# ---------------------------------------------------------------------------
%dir %attr(0755,root,root) /usr/share/nftban
%dir %attr(0755,root,root) /usr/share/nftban/templates
%dir %attr(0755,root,root) /usr/share/nftban/templates/mail
%dir %attr(0755,root,root) /usr/share/nftban/templates/reports
%dir %attr(0755,root,root) /usr/share/nftban/templates/email
%dir %attr(0755,root,root) /usr/share/nftban/templates/partials
%dir %attr(0755,root,root) /usr/share/nftban/templates/zabbix
%dir %attr(0755,root,root) /usr/share/nftban/dashboards
%dir %attr(0755,root,root) /usr/share/nftban/dashboards/grafana
%dir %attr(0755,root,root) /usr/share/nftban/specs
