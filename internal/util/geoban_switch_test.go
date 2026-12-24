// =============================================================================
// NFTBan v1.241 - geoban_switch_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="geoban_switch_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-23"
// meta:description="Only an explicit off value switches GeoBan off; the last file wins"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/conf.d/geoban/main.conf,/etc/nftban/conf.d/geoban/main.conf.local,/etc/nftban/nftban.conf.local"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package util

import (
	"os"
	"path/filepath"
	"testing"
)

func TestGeobanSwitchedOff(t *testing.T) {
	const base, local, central = "conf.d/geoban/main.conf", "conf.d/geoban/main.conf.local", "nftban.conf.local"
	for name, c := range map[string]struct {
		files map[string]string
		want  bool
	}{
		"no files":              {nil, false},
		"on":                    {map[string]string{base: "GEOBAN_ENABLED=\"true\"\n"}, false},
		"local off":             {map[string]string{base: "GEOBAN_ENABLED=\"true\"\n", local: "GEOBAN_ENABLED=\"false\"\n"}, true},
		"off with comment":      {map[string]string{local: "  GEOBAN_ENABLED=no # closed\n"}, true},
		"central on wins":       {map[string]string{local: "GEOBAN_ENABLED=false\n", central: "GEOBAN_ENABLED=true\n"}, false},
		"central off wins":      {map[string]string{local: "GEOBAN_ENABLED=true\n", central: "GEOBAN_ENABLED=off\n"}, true},
		"last definition wins":  {map[string]string{local: "GEOBAN_ENABLED=false\nGEOBAN_ENABLED=true\n"}, false},
		"invalid keeps blocks":  {map[string]string{local: "GEOBAN_ENABLED=flase\n"}, false},
		"empty keeps blocks":    {map[string]string{local: "GEOBAN_ENABLED=\"\"\n"}, false},
		"commented out ignored": {map[string]string{local: "#GEOBAN_ENABLED=false\n"}, false},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			for f, body := range c.files {
				p := filepath.Join(dir, f)
				if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if got := GeobanSwitchedOff(dir); got != c.want {
				t.Fatalf("GeobanSwitchedOff = %v, want %v", got, c.want)
			}
		})
	}
}
