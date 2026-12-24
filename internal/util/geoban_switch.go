// =============================================================================
// NFTBan v1.241 - geoban_switch
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="geoban_switch"
// meta:type="lib"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-23"
// meta:description="The GeoBan module switch (GEOBAN_ENABLED) for every Go reader: daemon sync, ruleset render, validator"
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
	"strings"
)

// GeobanSwitchedOff reports whether the administrator switched GeoBan off (GEOBAN_ENABLED).
// Order: conf.d/geoban/main.conf < main.conf.local < nftban.conf.local; the last definition wins,
// as in lib/module_authority.sh. Only an explicit off value removes country blocks. A missing or
// unrecognised value, or a file that cannot be read, is NOT off: a typing error never drops
// protection. Up to v1.240 no Go code read this key, so 'nftban geoban disable' changed the
// configuration and the country blocks stayed in the kernel.
func GeobanSwitchedOff(configDir string) bool {
	off, _ := GeobanSwitch(configDir)
	return off
}

// GeobanSwitch is GeobanSwitchedOff with the first read error of a file that exists: without that
// file the answer may be wrong. For a caller that would open country blocks on "off" (v1.241).
func GeobanSwitch(configDir string) (off bool, readErr error) {
	val := ""
	for _, rel := range []string{"conf.d/geoban/main.conf", "conf.d/geoban/main.conf.local", "nftban.conf.local"} {
		data, err := os.ReadFile(filepath.Join(filepath.Clean(configDir), rel)) // #nosec G304 -- fixed names below the configuration directory
		if err != nil {
			if readErr == nil && !os.IsNotExist(err) {
				readErr = err
			}
			continue
		}
		for _, line := range strings.Split(string(data), "\n") {
			v, ok := strings.CutPrefix(strings.TrimSpace(line), "GEOBAN_ENABLED=")
			if !ok {
				continue
			}
			if i := strings.Index(v, "#"); i >= 0 {
				v = v[:i]
			}
			if v = strings.Trim(strings.TrimSpace(v), "\"'"); v != "" {
				val = v
			}
		}
	}
	if val == "" {
		return false, readErr
	}
	on, valid := ModuleSwitchValue(val)
	return valid && !on, readErr
}
