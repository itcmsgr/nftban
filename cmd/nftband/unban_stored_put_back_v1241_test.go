// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="unban_stored_put_back_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241: an unban that nftband refuses at the kernel step leaves the stored entry as it was; before, the entry was gone and the kernel ban stayed. Temporary files, reserved documentation addresses, no kernel access."
// meta:inventory.privileges="none"
package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

func TestUnpersistWithUnban_RefusedUnbanKeepsTheStoredEntry(t *testing.T) {
	cfg := nftbanconf.MustLoad()
	oldDir, oldRanges := cfg.ConfigDir, storedBanRanges
	cfg.ConfigDir = t.TempDir()
	storedBanRanges = func(bool) ([]string, error) { return nil, errors.New("country lists: permission denied") }
	t.Cleanup(func() { cfg.ConfigDir, storedBanRanges = oldDir, oldRanges })
	if _, dir, _, _ := getDaemonPaths(); dir != cfg.ConfigDir {
		t.Fatalf("the handler would use %s", dir)
	}
	const body = "# Manual\n192.0.2.0/24  # scan; expires=2027-01-01T00:00:00Z\n2001:db8::/120  # v6\n198.51.100.1\n"
	file := filepath.Join(cfg.ConfigDir, "blacklist.d", "99-manual.conf")
	if err := os.MkdirAll(filepath.Dir(file), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	d := newTestDaemon()
	defer d.bus.Close()
	d.backend = nil // reaching it would panic
	for _, cidr := range []string{"192.0.2.0/24", "2001:db8::/120"} {
		resp := d.handleUnpersistBanRequest(map[string]any{"ip": cidr, "unban": true})
		if resp.Success || !strings.Contains(resp.Error, "permission denied") || !strings.Contains(resp.Error, "put back") {
			t.Errorf("%s: %+v", cidr, resp)
		}
		if got, err := os.ReadFile(file); err != nil || string(got) != body { // #nosec G304 -- test directory
			t.Fatalf("%s: the stored entry changed: %v\n%s", cidr, err, got)
		}
	}
	// not stored: no file change and no kernel step
	resp := d.handleUnpersistBanRequest(map[string]any{"ip": "203.0.113.0/24", "unban": true})
	if data, _ := resp.Data.(map[string]any); !resp.Success || data["unban"] != nil {
		t.Errorf("not stored: %+v", resp)
	}
}
