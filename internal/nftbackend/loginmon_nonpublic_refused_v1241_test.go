// =============================================================================
// NFTBan v1.241 - a LoginMon ban of a loopback / private / link-local / CGNAT source is refused
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftbackend_loginmon_nonpublic_refused_v1241_test"
// meta:type="test"
// meta:version="1.241.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Evidence for LOGIN_WHITELIST_LOCALHOST / LOGIN_WHITELIST_PRIVATE equivalence (owner 2026-12-20). nftband never reads either key (internal/loginmon parseShellConfig has no case; see loginmon whitelist_keys_not_read_v1241_test). Every LoginMon ban reaches Backend.Ban through the daemon's EventBan subscriber; this test drives the real Ban with Source loginmon, the exemption snapshot loaded and empty, for 127.0.0.0/8, ::1, the RFC1918 ranges, fc00::/7, fe80::/10 and 100.64.0.0/10, as single addresses and as the LoginMon subnet-aggregation targets (IPv4 /24, IPv6 /64). Each must be refused (Exempt, 'not banned') before any netlink work, independent of any key. A public address is the control: it is not refused by the class gate. In-memory unit test, no root, no netlink, no traffic or firewall change."
// meta:inventory.files="internal/nftbackend/backend.go,internal/netutil/ip.go,internal/exemption/exemption.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package nftbackend

import (
	"context"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/exemption"
	"github.com/itcmsgr/nftban/internal/netutil"
)

func TestLoginmonBan_NonPublicSourcesRefused_v1241(t *testing.T) {
	b := &Backend{}
	b.exempt = exemption.NewSnapshot(nil, nil) // loaded, nothing exempt: only the class gate decides

	cases := []struct{ class, ip, subnet string }{
		{"127.0.0.0/8", "127.0.0.1", "127.0.0.0/24"},
		{"127.0.0.0/8", "127.10.20.30", "127.10.20.0/24"},
		{"::1", "::1", ""},
		{"10.0.0.0/8", "10.1.2.3", "10.1.2.0/24"},
		{"172.16.0.0/12", "172.16.5.4", "172.16.5.0/24"},
		{"172.16.0.0/12", "172.31.255.254", "172.31.255.0/24"},
		{"192.168.0.0/16", "192.168.1.10", "192.168.1.0/24"},
		{"fc00::/7", "fc00::1", "fc00::/64"},
		{"fc00::/7", "fd12:3456::7", "fd12:3456::/64"},
		{"fe80::/10", "fe80::1", "fe80::/64"},
		{"100.64.0.0/10", "100.64.0.1", "100.64.0.0/24"},
		{"100.64.0.0/10", "100.127.255.254", "100.127.255.0/24"},
	}
	for _, c := range cases {
		for _, target := range []string{c.ip, c.subnet} {
			if target == "" {
				continue
			}
			res, err := b.Ban(context.Background(), BanRequest{IP: target, Timeout: 900, Reason: "ssh_invalid_user", Source: "loginmon"})
			if err != nil || res == nil || !res.Exempt || !strings.HasPrefix(res.Message, "not banned:") {
				t.Errorf("%s target %s: want refused (not banned), got res=%+v err=%v", c.class, target, res, err)
				continue
			}
			t.Logf("%-15s %-20s -> %s", c.class, target, res.Message)
		}
	}

	// Control: a public address is not refused by the class gate (Ban would go on to netlink).
	if reject, _ := netutil.EnforcementClassReject("45.33.32.61"); reject {
		t.Fatal("control: a public address is refused by the class gate; the arms above prove nothing")
	}
	if ok, why := b.exempt.AdmitPrefix("45.33.32.0/24"); !ok {
		t.Fatalf("control: a public /24 is refused by the prefix gate (%s)", why)
	}
}
