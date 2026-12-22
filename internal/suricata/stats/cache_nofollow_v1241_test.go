// =============================================================================
// NFTBan v1.241 - the SID-statistics snapshot refuses a linked directory (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cache_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, Save created and wrote below suricata/cache by name. C1: a linked cache directory is refused, nothing is created in its target. C2: an ordinary snapshot is 0640. C3: the legacy migration refuses a linked target directory and keeps the old file. Hermetic: temp dirs only."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package stats

import (
	"os"
	"path/filepath"
	"testing"
)

// linkFixture returns a private directory and a victim file outside it.
func linkFixture(t *testing.T) (dir, victim string) {
	t.Helper()
	base := t.TempDir()
	dir, victim = filepath.Join(base, "d"), filepath.Join(base, "victim")
	if err := os.Mkdir(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir, victim
}

func link(t *testing.T, target, name string) {
	t.Helper()
	if err := os.Symlink(target, name); err != nil {
		t.Fatal(err)
	}
}

func TestCacheRefusesLinkedDirectory(t *testing.T) {
	dir, victim := linkFixture(t)
	out := t.TempDir()
	link(t, out, filepath.Join(dir, "cache"))
	c := newTestCache(10, 10)
	c.snapshotPath = filepath.Join(dir, "cache", "sid-stats.json")
	migrateLegacySnapshot(victim, c.snapshotPath)
	if _, err := os.Stat(victim); err != nil {
		t.Errorf("C3: the legacy snapshot was moved through the link: %v", err)
	}
	if err := c.Save(); err == nil {
		t.Error("C1: a linked cache directory was accepted")
	}
	if ents, _ := os.ReadDir(out); len(ents) != 0 {
		t.Errorf("C1/C3: %d file(s) created through the link", len(ents))
	}
	c.snapshotPath = filepath.Join(dir, "real", "sid-stats.json")
	if err := c.Save(); err != nil {
		t.Fatalf("C2: %v", err)
	}
	if fi, err := os.Lstat(c.snapshotPath); err != nil || fi.Mode().Perm() != 0o640 {
		t.Errorf("C2: want 0640, got %v %v", fi, err)
	}
}
