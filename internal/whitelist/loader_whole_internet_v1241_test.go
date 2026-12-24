// =============================================================================
// NFTBan - v1.241: a whole-internet whitelist line is never loaded
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="whitelist_loader_whole_internet_v1241"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="A /0 line in a whitelist file (IPv4, IPv6, zero-padded, permanent or timed) is not loaded; the other lines of the file are. In-memory unit test with reserved documentation addresses; no traffic and no firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package whitelist

import (
	"os"
	"path/filepath"
	"testing"
)

func TestWholeInternetLineIsNotLoaded_v1241(t *testing.T) {
	cfg := t.TempDir()
	wd := filepath.Join(cfg, "whitelist.d")
	if err := os.MkdirAll(wd, 0o750); err != nil {
		t.Fatal(err)
	}
	writeWL(t, wd, "99-manual.conf", "0.0.0.0/0 # x\n0.0.0.0/00\n::/0\n198.51.100.0/24\n2001:db8::/32\n203.0.113.9\n")
	writeWL(t, wd, "00-session.conf", "0.0.0.0/0  # EXPIRES_AT=2999-01-01T00:00:00Z  REASON=t\n192.0.2.7  # EXPIRES_AT=2999-01-01T00:00:00Z  REASON=t\n")
	v4, v6, err := LoadAllWhitelistsTyped(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if len(v4) != 3 || len(v6) != 1 {
		t.Fatalf("loaded v4=%v v6=%v, want the three IPv4 entries and the one IPv6 entry that are not /0", v4, v6)
	}
	for _, k := range []string{"198.51.100.0/24", "203.0.113.9", "192.0.2.7"} {
		if _, ok := v4[k]; !ok {
			t.Errorf("%s is missing", k)
		}
	}
}
