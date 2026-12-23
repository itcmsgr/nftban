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
