// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="stored_ban_ranges_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: the ranges an unban of a CIDR must keep are the stored CIDRs, the enforced feeds and the country lists; an unreadable feed is an error, never an empty list. Temporary files only."
// meta:inventory.privileges="none"
package ruleset

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestStoredBanRanges(t *testing.T) {
	opts := fixture(t)
	write(t, filepath.Join(opts.ConfigDir, "geoban.d", "50-ban-XX.conf"), "91.198.174.0/24\n")
	v4, err := StoredBanRanges(opts, true)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"185.220.100.0/24", "45.155.205.0/24", "91.198.174.0/24"} {
		if !slices.Contains(v4, want) {
			t.Errorf("%s is missing in %v", want, v4)
		}
	}
	v6, err := StoredBanRanges(opts, false)
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range v6 {
		if slices.Contains(v4, r) {
			t.Errorf("%s is in both families", r)
		}
	}

	if os.Geteuid() == 0 {
		return // root reads every file
	}
	if err := os.Chmod(filepath.Join(opts.DataDir, "feeds", "f.txt"), 0); err != nil {
		t.Fatal(err)
	}
	if got, err := StoredBanRanges(opts, true); err == nil {
		t.Errorf("unreadable feed: want an error, got %v", got)
	}
}

// Every source that exists and cannot be read is an error that names it; the boot content keeps
// loading the rest, as before.
func TestStoredBanRanges_UnreadableSourceIsAnError(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every file")
	}
	for _, c := range []struct{ name, path string }{
		{"country directory", "geoban.d"},
		{"one country list", "geoban.d/50-ban-XX.conf"},
		{"geoban switch", "conf.d/geoban/main.conf.local"},
		{"stored bans", "blacklist.d/99-manual.conf"},
		{"stored bans directory", "blacklist.d"},
	} {
		t.Run(c.name, func(t *testing.T) {
			opts := fixture(t)
			write(t, filepath.Join(opts.ConfigDir, "geoban.d", "50-ban-XX.conf"), "91.198.174.0/24\n")
			write(t, filepath.Join(opts.ConfigDir, "geoban.d", "50-ban-YY.conf"), "91.198.175.0/24\n")
			// without the local file the switch reads as off
			write(t, filepath.Join(opts.ConfigDir, "conf.d", "geoban", "main.conf"), "GEOBAN_ENABLED=\"false\"\n")
			write(t, filepath.Join(opts.ConfigDir, "conf.d", "geoban", "main.conf.local"), "GEOBAN_ENABLED=\"true\"\n")
			if got, err := StoredBanRanges(opts, true); err != nil || !slices.Contains(got, "91.198.174.0/24") {
				t.Fatalf("all readable: %v, %v", got, err)
			}
			p := filepath.Join(opts.ConfigDir, c.path)
			if err := os.Chmod(p, 0); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chmod(p, 0o700) }) // #nosec G302 -- so that TempDir can be removed
			if got, err := StoredBanRanges(opts, true); err == nil || !strings.Contains(err.Error(), filepath.Base(c.path)) {
				t.Errorf("want an error that names %s, got %v, %v", c.path, got, err)
			}
			if _, err := Render(opts, reader(nil), fakeExempt{}); err != nil {
				t.Errorf("the boot content must still load: %v", err)
			}
		})
	}
	opts := fixture(t) // no geoban.d and no blacklist.d: no bans there, no error
	if err := os.RemoveAll(filepath.Join(opts.ConfigDir, "blacklist.d")); err != nil {
		t.Fatal(err)
	}
	if got, err := StoredBanRanges(opts, true); err != nil || len(got) != 1 {
		t.Errorf("only the feed is left: %v, %v", got, err)
	}
}
