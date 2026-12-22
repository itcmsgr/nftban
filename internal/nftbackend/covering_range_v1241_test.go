// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="covering_range_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: which banned kernel range contains an address (first and last address included, single addresses never match, families do not mix). In-memory unit test with reserved documentation addresses; no nft, no firewall change."
package nftbackend

import (
	"net"
	"testing"
)

func TestCoveringRange(t *testing.T) {
	tokens := []string{"192.0.2.99", "192.0.2.0-192.0.2.7", "2001:db8::-2001:db8::ff"}
	for ip, want := range map[string]string{
		"192.0.2.0": tokens[1], "192.0.2.5": tokens[1], "192.0.2.7": tokens[1],
		"192.0.2.8": "", "192.0.2.99": "",
		"2001:db8::": tokens[2], "2001:db8::ff": tokens[2], "2001:db8::100": "",
	} {
		if got := coveringRange(net.ParseIP(ip), tokens); got != want {
			t.Errorf("%s: got %q, want %q", ip, got, want)
		}
	}
}
