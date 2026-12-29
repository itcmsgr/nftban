// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="unread_sources_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: a reload or rebuild keeps the permanent network bans of both families that the kernel holds while a ban source cannot be read, loads the readable rest and takes a removed file out as before. Temporary files and a stand-in kernel reader only."
// meta:inventory.privileges="none"
package ruleset

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRenderKeepsKernelRangesOfUnreadableSource(t *testing.T) {
	kernel := map[string][]Element{
		"ip/blacklist_ipv4": {{Key: "91.198.174.0-91.198.175.127"}, {Key: "193.32.162.0/24"}, {Key: "8.8.4.0/24"},
			{Key: "45.33.32.0/24", HasTimeout: true, Remaining: time.Hour}},
		"ip6/blacklist_ipv6": {{Key: "2a0b:f4c2::/48"}},
	}
	for _, rel := range []string{
		"", // everything readable: the kernel ranges have no source and go
		"blacklist.d/10-a.conf", "geoban.d/50-ban-XX.conf", "geoban.d/40-whitelist-ZZ.conf", "conf.d/geoban/main.conf.local", "geoban.d", "blacklist.d",
		"broken link:geoban.d", "broken link:blacklist.d",
	} {
		t.Run("unreadable:"+rel, func(t *testing.T) {
			rel, link := strings.CutPrefix(rel, "broken link:")
			opts := fixture(t)
			write(t, filepath.Join(opts.ConfigDir, "geoban.d", "50-ban-YY.conf"), "23.129.64.0/24\n")
			write(t, filepath.Join(opts.ConfigDir, "conf.d", "geoban", "main.conf"), "GEOBAN_ENABLED=\"false\"\n")
			if rel != "conf.d/geoban/main.conf.local" {
				write(t, filepath.Join(opts.ConfigDir, "conf.d", "geoban", "main.conf.local"), "GEOBAN_ENABLED=\"true\"\n")
			}
			if rel != "" { // unreadable for every user, root too
				p := filepath.Join(opts.ConfigDir, rel)
				if err := os.RemoveAll(p); err != nil {
					t.Fatal(err)
				}
				switch ext := filepath.Ext(rel); {
				case link: // a link to a directory that is gone
					if err := os.Symlink("/nonexistent/target", p); err != nil {
						t.Fatal(err)
					}
				case ext == ".d": // a plain file in place of the directory
					write(t, p, "")
				case ext == ".local": // a directory in place of the file
					if err := os.Mkdir(p, 0o750); err != nil {
						t.Fatal(err)
					}
				default:
					if err := os.Symlink("/nonexistent/target", p); err != nil {
						t.Fatal(err)
					}
				}
			}
			res, err := Render(opts, reader(kernel), fakeExempt{"8.8.4.0/24": true})
			if err != nil {
				t.Fatal(err)
			}
			v4, v6 := line(res.Script, "blacklist_ipv4"), line(res.Script, "blacklist_ipv6")
			for _, want := range []string{"91.198.174.0/24", "91.198.175.0/25", "193.32.162.0/24"} {
				if got := strings.Contains(v4, want); got != (rel != "") {
					t.Errorf("%s rendered = %v: %s", want, got, v4)
				}
			}
			if got := strings.Contains(v6, "2a0b:f4c2::/48"); got != (rel != "") {
				t.Errorf("IPv6 range rendered = %v: %s", got, v6)
			}
			if strings.Contains(v4, "8.8.4.0/24") {
				t.Errorf("a never-ban range was kept: %s", v4)
			}
			if !strings.Contains(v4, "45.155.205.0/24") || !strings.Contains(v4, "45.33.32.0/24 timeout") {
				t.Errorf("the feed or the timed ban is missing: %s", v4)
			}
		})
	}
}
