// =============================================================================
// NFTBan v1.242 — UFW plan: a limited rule on a port that NFTBan opens for every address
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer_ufwplan_limits_v1242_test"
// meta:type="test"
// meta:description="UFW plan: a limited rule on a port that NFTBan opens for every address"
// =============================================================================
package extfw

import (
	"strings"
	"testing"
)

func TestUFWPlanSaysWhenALimitedPortOpensForEveryAddress(t *testing.T) {
	const want = "TCP/22 — access change on IPv4 and IPv6. UFW accepts it only for the addresses or the interface of its rule today; with the NFTBan policy the port OPENS FOR EVERY ADDRESS."
	for name, r := range map[string][2]string{
		"address":             {"allow tcp 22 0.0.0.0/0 any 192.0.2.10 in", "allow tcp 22 ::/0 any 2001:db8::10 in"},
		"address and comment": {"allow tcp 22 0.0.0.0/0 any 192.0.2.10 in comment=61", "allow tcp 22 ::/0 any 2001:db8::10 in comment=61"},
		"all ports":           {"allow any any 0.0.0.0/0 any 192.0.2.10 in", "allow any any ::/0 any 2001:db8::10 in"},
		"range and list":      {"allow tcp 20:23,8080 0.0.0.0/0 any 192.0.2.10 in", "allow tcp 21,22 ::/0 any 2001:db8::10 in"},
		"application profile": {"allow tcp 22 0.0.0.0/0 any 192.0.2.10 OpenSSH - in", "allow tcp 22 ::/0 any 2001:db8::10 OpenSSH - in"},
		"interface":           {"allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in_eth1", "allow tcp 22 ::/0 any ::/0 in_eth1"},
	} {
		p := BuildUFWPlan(ufwPlanMock("### tuple ### "+r[0]+"\n", "### tuple ### "+r[1]+"\n"), NftbanInbound{TCP: []int{22}})
		all := strings.Join(p.Lines(), "\n")
		if !strings.Contains(all, want) || strings.Contains(all, "UFW drops (default policy) today") || !strings.Contains(all, "Requires review: IPv4: "+r[0]) {
			t.Fatalf("%s:\n%s", name, all)
		}
	}
	// open for everybody in UFW too: no change, whatever a limited rule says beside it
	open := "### tuple ### allow tcp 22 0.0.0.0/0 any 192.0.2.10 in\n### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n"
	p := BuildUFWPlan(ufwPlanMock(open, "### tuple ### allow tcp 22 ::/0 any ::/0 in\n"), NftbanInbound{TCP: []int{22}})
	if all := strings.Join(p.Lines(), "\n"); strings.Contains(all, "TCP/22 —") {
		t.Fatalf("no access change expected:\n%s", all)
	}
}
