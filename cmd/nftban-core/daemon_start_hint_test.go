// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// =============================================================================
// meta:name="daemon_start_hint_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="A switched-off NFTBan is started with 'nftban enable', not with systemctl (v1.242)"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDaemonStartHint(t *testing.T) {
	for choice, want := range map[string]string{"false": "nftban enable", "true": "systemctl start nftband", "": "systemctl start nftband"} {
		dir := t.TempDir()
		if choice != "" {
			if err := os.MkdirAll(filepath.Join(dir, "conf.d"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(dir, "conf.d", "services.conf"), []byte("NFTBAN_ENABLED=\""+choice+"\"\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		got := daemonStartHint(dir)
		if !strings.Contains(got, want) || (choice == "false" && strings.Contains(got, "systemctl")) {
			t.Errorf("choice %q: %q, want %q", choice, got, want)
		}
	}
}
