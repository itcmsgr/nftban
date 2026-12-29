// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="geoban_damaged_country_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: an empty, unreadable as text or incomplete country file is an error that names it; what is left of an incomplete file and the other countries are loaded. A damaged exception file is an error too. Temp dirs only."
// meta:inventory.privileges="none"
package geoban

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDamagedCountryFile(t *testing.T) {
	const head = "# NFTBan GeoBan - Country: XX\n# IP Ranges: 3\n#\n"
	for _, c := range []struct {
		name, body string
		v4         int // ranges of XX that are loaded
		ok         bool
	}{
		{"complete", head + "11.0.0.0/24\n11.0.2.0/24\n11.0.4.0/24\n", 3, true},
		{"written by hand, one range", "11.0.0.0/24\n", 1, true},
		{"empty", "", 0, false},
		{"header only", head, 0, false},
		{"cut", head + "11.0.0.0/24\n11.0.2.0/24\n", 2, false},
		{"web page", "<html>\n11.0.0.0/24\n", 0, false},
		{"binary", "11.0.0.0/24\n\x00\x00\n", 0, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			for name, body := range map[string]string{"50-ban-XX.conf": c.body, "50-ban-YY.conf": "12.0.0.0/24\n"} {
				if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			_, err := BuildComplete(dir)
			if (err == nil) != c.ok || err != nil && !strings.Contains(err.Error(), "50-ban-XX.conf") {
				t.Errorf("BuildComplete: %v, want ok=%v and the file name", err, c.ok)
			}
			data, err := Build(dir, nil)
			if err != nil || len(data.IPv4) != c.v4+1 {
				t.Errorf("Build: %v, %v; want %d ranges of XX and 1 of YY", data.IPv4, err, c.v4)
			}
			if err := os.Rename(filepath.Join(dir, "50-ban-XX.conf"), filepath.Join(dir, "40-whitelist-XX.conf")); err != nil {
				t.Fatal(err)
			}
			if _, err := Build(dir, nil); (err == nil) != c.ok {
				t.Errorf("as an exception: %v, want ok=%v", err, c.ok)
			}
		})
	}
}
