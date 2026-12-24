// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="unban_range_keep_netns_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: an unban of a range leaves the parts that another stored ban, a feed or a country list needs, and names them. Real nftables in a private network namespace, reserved documentation addresses, no traffic."
// meta:inventory.privileges="unprivileged user inside unshare -Urn"
package nftbackend

import (
	"context"
	"testing"
)

func TestUnbanRangeKeepsWhatOtherBansNeed(t *testing.T) {
	for _, f := range unbanRangeFamilies {
		t.Run(f.fam, func(t *testing.T) {
			b, add, has := unbanRangeBackend(t, f)
			add(f.interval, f.wider)
			res, err := b.Unban(context.Background(), UnbanRequest{IP: f.net, Keep: []string{f.next, f.half, f.other}})
			if err != nil || !res.Removed || len(res.StillCovered) != 2 {
				t.Fatalf("want removed, two parts still covered: res=%+v err=%v", res, err)
			}
			for el, want := range map[string]bool{f.first: false, f.addr: false, f.other: true, f.half: true, f.next: true} {
				if has(f.interval, el) != want {
					t.Errorf("%s blocked = %v, want %v", el, !want, want)
				}
			}
			// a wider ban needs all of it: nothing is deleted, and the answer says so
			add(f.interval, f.net)
			res, err = b.Unban(context.Background(), UnbanRequest{IP: f.net, Keep: []string{f.wider}})
			if err != nil || res.Removed || len(res.StillCovered) != 1 || !has(f.interval, f.wider) {
				t.Fatalf("wider ban: res=%+v err=%v, complete: %v", res, err, has(f.interval, f.wider))
			}
		})
	}
}
