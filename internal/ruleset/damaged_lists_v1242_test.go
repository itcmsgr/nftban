// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="ruleset_damaged_lists_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: the content of a reload or rebuild keeps the ranges that are in the firewall when a stored feed or country list or an own ban file is damaged, and names the file; at boot (nothing in the firewall) the rest is loaded and the file is named. A disabled feed and a removed country go away. Temp dirs only."
// meta:inventory.privileges="none"
package ruleset

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRenderKeepsKernelRangesOfDamagedList(t *testing.T) {
	const web, bin = "<html>\n8.8.4.0/24\n", "\x00\x01\n"
	kernel := map[string][]Element{
		"ip/blacklist_ipv4":  {{Key: "45.155.205.0/24"}, {Key: "91.198.174.0/24"}, {Key: "185.220.100.0/24"}},
		"ip6/blacklist_ipv6": {{Key: "2a0b:f4c2::/48"}},
	}
	for _, c := range []struct {
		name, rel, body string // rel below the data (feeds/) or the configuration directory
		damaged         bool
		gone            string // the range that has to go when nothing is damaged
	}{
		{"feed empty", "feeds/f.txt", "", true, ""},
		{"feed web page", "feeds/f.txt", web, true, ""},
		{"country empty", "geoban.d/50-ban-XX.conf", "", true, ""},
		{"country binary", "geoban.d/50-ban-XX.conf", bin, true, ""},
		{"country cut", "geoban.d/50-ban-XX.conf", "# IP Ranges: 2\n12.0.0.0/24\n", true, ""},
		{"own file binary", "blacklist.d/99-manual.conf", bin, true, ""},
		{"own file emptied", "blacklist.d/99-manual.conf", "# none\n", false, "185.220.100.0/24"},
		{"feed smaller", "feeds/f.txt", "12.0.0.0/24\n", false, "45.155.205.0/24"},
		{"country removed", "geoban.d/50-ban-XX.conf", "remove", false, "91.198.174.0/24"},
		{"feed disabled", "conf.d/feeds.conf", "FEED_F_ENABLED=\"false\"\n", false, "45.155.205.0/24"},
		{"feed disabled and damaged", "conf.d/feeds.conf", "FEED_F_ENABLED=\"false\"\n", false, "45.155.205.0/24"},
	} {
		t.Run(c.name, func(t *testing.T) {
			opts := fixture(t)
			write(t, filepath.Join(opts.ConfigDir, "geoban.d", "50-ban-XX.conf"), "91.198.174.0/24\n2a0b:f4c2::/48\n")
			dir := opts.ConfigDir
			if strings.HasPrefix(c.rel, "feeds/") {
				dir = opts.DataDir
			}
			if strings.HasSuffix(c.name, "and damaged") {
				write(t, filepath.Join(opts.DataDir, "feeds", "f.txt"), web)
			}
			path := filepath.Join(dir, c.rel)
			write(t, path, c.body)
			if c.body == "remove" {
				if err := os.Remove(path); err != nil {
					t.Fatal(err)
				}
			}
			for _, boot := range []bool{false, true} {
				live := kernel
				if boot {
					live = nil
				}
				res, err := Render(opts, reader(live), fakeExempt{})
				if err != nil {
					t.Fatal(err)
				}
				if got := res.Unread != nil && strings.Contains(res.Unread.Error(), path); got != c.damaged || !c.damaged && res.Unread != nil {
					t.Errorf("boot=%v: reported %v, want damaged=%v with %s", boot, res.Unread, c.damaged, path)
				}
				v4 := line(res.Script, "blacklist_ipv4")
				for _, r := range []string{"45.155.205.0/24", "91.198.174.0/24", "185.220.100.0/24"} {
					want := r != c.gone
					if boot && c.damaged { // only what the readable files hold
						want = !strings.Contains(map[string]string{"feeds/f.txt": "45.155.205.0/24", "geoban.d/50-ban-XX.conf": "91.198.174.0/24",
							"blacklist.d/99-manual.conf": "185.220.100.0/24"}[c.rel], r)
					}
					if got := strings.Contains(v4, r); got != want {
						t.Errorf("boot=%v: %s rendered = %v, want %v", boot, r, got, want)
					}
				}
				if strings.Contains(v4, "8.8.4.0/24") {
					t.Errorf("boot=%v: an entry of a web page was loaded", boot)
				}
			}
		})
	}
}
