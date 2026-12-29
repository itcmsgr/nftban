// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="sync_damaged_lists_netns_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: a full sync with a damaged stored feed list, country list or own ban file keeps the ranges of both families in the kernel, loads the rest and answers partial with the name of the file; a smaller list and a disabled feed take their ranges out. The real sync handler and real nftables in a private network namespace; no traffic."
// meta:inventory.privileges="CAP_NET_ADMIN inside a private network and mount namespace"
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

func TestFullSyncKeepsRangesOfDamagedList(t *testing.T) {
	feed, late := [2]string{"193.32.163.0/24", "2a0b:f4c5::/48"}, unreadLateRange
	for _, c := range []struct {
		name, rel, body string // rel below the configuration directory; "feed" is the stored feed list
		damaged         bool
	}{
		{"feed empty", "feed", "", true},
		{"feed web page", "feed", "<html>\n12.0.0.0/24\n", true},
		{"feed binary", "feed", "\x00\x01\n12.0.0.0/24\n", true},
		{"feed smaller", "feed", "12.0.0.0/24\n", false},
		{"feed disabled", "conf.d/feeds.conf", "FEED_F_ENABLED=\"false\"\n", false},
		{"country empty", "geoban.d/50-ban-XX.conf", "", true},
		{"country cut", "geoban.d/50-ban-XX.conf", "# IP Ranges: 9\n12.0.0.0/24\n", true},
		{"country smaller", "geoban.d/50-ban-XX.conf", "# IP Ranges: 1\n12.0.0.0/24\n", false},
		{"own file binary", "blacklist.d/10-a.conf", "\x00\x01\x02\n", true},
	} {
		t.Run(strings.ReplaceAll(c.name, " ", "_"), func(t *testing.T) {
			h := newUnreadHost(t)
			conf := filepath.Join(h.cfg, "nftban.conf")
			body, err := os.ReadFile(conf)
			if err != nil {
				t.Fatal(err)
			}
			h.write("nftban.conf", strings.Replace(string(body), "NFTBAN_FEEDS_ENABLED=\"false\"", "NFTBAN_FEEDS_ENABLED=\"true\"", 1))
			if err := nftbanconf.Reload(); err != nil {
				t.Fatal(err)
			}
			h.write("conf.d/feeds.conf", "FEED_F_ENABLED=\"true\"\n")
			h.write("../data/feeds/f.txt", feed[0]+"\n"+feed[1]+"\n")
			if effect, why := h.sync(); effect != string(ipc.EffectApplied) {
				t.Fatalf("before: effect %s (%s)", effect, why)
			}
			h.want("before", feed, true)

			rel, r := c.rel, unreadRanges[c.rel]
			if rel == "feed" {
				rel, r = "../data/feeds/f.txt", feed
			} else if rel == "conf.d/feeds.conf" {
				r = feed
			}
			h.write(rel, c.body)
			h.write(unreadLate, late[0]+"\n"+late[1]+"\n")
			for round := 1; round <= 2; round++ {
				what := fmt.Sprintf("sync %d", round)
				effect, why := h.sync()
				if c.damaged && (effect != string(ipc.EffectPartial) || !strings.Contains(why, filepath.Join(h.cfg, rel))) {
					t.Errorf("%s: effect %q, reasons %q; want partial with the file name", what, effect, why)
				}
				if !c.damaged && effect != string(ipc.EffectApplied) {
					t.Errorf("%s: effect %q (%s); want applied", what, effect, why)
				}
				h.want(what, r, c.damaged)
				h.want(what+", another source", late, true)
				h.want(what+", another source", unreadRanges["blacklist.d/20-b.conf"], true)
			}
		})
	}
}
