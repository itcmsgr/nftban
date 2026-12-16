// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="checkip_read_error_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1292: CheckIP (the daemon's `check` reader) skipped a ban set it could not read and answered 'not banned'. matchBanSets now returns the read error unless a readable set holds the IP. In-memory unit test with reserved documentation addresses; no nft, no firewall change."
package nftbackend

import (
	"errors"
	"testing"
)

func TestMatchBanSets(t *testing.T) {
	sets := map[string][]string{
		"blacklist_manual_ipv4": {"192.0.2.10"},
		"blacklist_ipv4":        {"198.51.100.0/24"},
	}
	broken := errors.New("netlink: operation not permitted")
	reader := func(failing string) func(string) ([]string, error) {
		return func(name string) ([]string, error) {
			if name == failing {
				return nil, broken
			}
			return sets[name], nil
		}
	}
	names := []string{"blacklist_manual_ipv4", "blacklist_ipv4"}

	cases := []struct {
		name, ip, failing, wantSet string
		banned, wantErr            bool
	}{
		{"found, all readable", "192.0.2.10", "", "blacklist_manual_ipv4", true, false},
		{"absent, all readable", "192.0.2.99", "", "", false, false},
		{"absent, one set unreadable -> unknown", "192.0.2.99", "blacklist_ipv4", "", false, true},
		{"absent, first set unreadable -> unknown", "192.0.2.99", "blacklist_manual_ipv4", "", false, true},
		{"found in a readable set despite another unreadable", "192.0.2.10", "blacklist_ipv4", "blacklist_manual_ipv4", true, false},
	}
	for _, c := range cases {
		banned, set, err := matchBanSets(c.ip, names, reader(c.failing))
		if banned != c.banned || set != c.wantSet || (err != nil) != c.wantErr {
			t.Errorf("%s: got banned=%v set=%q err=%v", c.name, banned, set, err)
		}
		if c.wantErr && !errors.Is(err, broken) {
			t.Errorf("%s: read error not wrapped: %v", c.name, err)
		}
	}
}
