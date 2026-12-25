// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="country_bans_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: CountryBans names the list it cannot read and returns what is usable without it; PermanentPrefixes covers a merged kernel range exactly. Temporary files only."
// meta:inventory.privileges="none"
package ruleset

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestCountryBansNamesTheUnreadableList(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "geoban.d")
	if data, err := CountryBans(dir); data != nil || err != nil {
		t.Fatalf("no directory: %v, %v", data, err)
	}
	write(t, filepath.Join(dir, "50-ban-YY.conf"), "23.129.64.0/24\n2a0b:f4c3::/48\n")
	if data, err := CountryBans(dir); err != nil || len(data.IPv4) != 1 || len(data.IPv6) != 1 {
		t.Fatalf("readable: %+v, %v", data, err)
	}
	country, exception := filepath.Join(dir, "50-ban-XX.conf"), filepath.Join(dir, "40-whitelist-ZZ.conf")
	if err := os.Symlink("/nonexistent/target", country); err != nil {
		t.Fatal(err)
	}
	if data, err := CountryBans(dir); err == nil || !strings.Contains(err.Error(), country) || data == nil || len(data.IPv4) != 1 || len(data.IPv6) != 1 {
		t.Errorf("unreadable country: %+v, %v; want the other country and an error with the file name", data, err)
	}
	if err := os.Remove(country); err != nil {
		t.Fatal(err)
	}
	write(t, exception, strings.Repeat("#", 70*1024)+"\n") // longer than the reader takes
	if data, err := CountryBans(dir); err == nil || !strings.Contains(err.Error(), exception) || data != nil {
		t.Errorf("unreadable exception: %+v, %v; want no country and an error with the file name", data, err)
	}
}

func TestPermanentPrefixes(t *testing.T) {
	got := PermanentPrefixes([]Element{
		{Key: "192.0.2.7"}, {Key: "198.51.100.0/24"}, {Key: "192.0.2.254-192.0.3.1"}, {Key: "255.255.255.254-255.255.255.255"},
		{Key: "0.0.0.0-255.255.255.255"}, {Key: "2001:db8::-2001:db8:1:ffff:ffff:ffff:ffff:ffff"}, {Key: "203.0.113.0/24", HasTimeout: true},
	})
	want := []string{"192.0.2.7/32", "198.51.100.0/24", "192.0.2.254/31", "192.0.3.0/31", "255.255.255.254/31", "0.0.0.0/0", "2001:db8::/47"}
	if !slices.Equal(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}
