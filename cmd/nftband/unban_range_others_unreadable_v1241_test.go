// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="unban_range_others_unreadable_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: when the other bans inside a CIDR cannot be read, the unban is an error and the kernel is not touched. In-memory unit test, reserved documentation addresses."
// meta:inventory.privileges="none"
package main

import (
	"errors"
	"strings"
	"testing"
)

func TestUnbanCIDR_OtherBansUnreadable_RemovesNothing(t *testing.T) {
	old := storedBanRanges
	storedBanRanges = func(bool) ([]string, error) { return nil, errors.New("feed f: permission denied") }
	t.Cleanup(func() { storedBanRanges = old })
	d := newTestDaemon()
	defer d.bus.Close()
	d.backend = nil // reaching it would panic
	for _, cidr := range []string{"192.0.2.0/24", "2001:db8::/120"} {
		resp := d.handleUnbanRequest(map[string]any{"ip": cidr})
		if resp.Success || !strings.Contains(resp.Error, "nothing was removed from the kernel") || !strings.Contains(resp.Error, "permission denied") {
			t.Errorf("%s: %+v", cidr, resp)
		}
		if err := (daemonCleanupKernel{d: d}).Unban(cidr); err == nil {
			t.Errorf("%s: eviction: want an error", cidr)
		}
	}
}
