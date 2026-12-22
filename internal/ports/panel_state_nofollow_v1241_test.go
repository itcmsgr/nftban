// =============================================================================
// NFTBan v1.241 - the panel state file refuses a linked directory (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="panel_state_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, SetPanelEnabled (root) created and wrote below panels/ by name. N1: a linked panels directory is refused, nothing is created in its target. N2: an ordinary change is written 0640. Hermetic: temp dirs only."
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

package ports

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

func TestPanelStateRefusesLinkedDirectory(t *testing.T) {
	dir, _ := linkFixture(t)
	out := t.TempDir()
	link(t, out, filepath.Join(dir, "panels"))
	orig := PanelStateFile
	t.Cleanup(func() { PanelStateFile = orig })
	PanelStateFile = filepath.Join(dir, "panels", "enabled.conf")
	if err := SetPanelEnabled("cpanel", true); err == nil {
		t.Error("N1: a linked panels directory was accepted")
	}
	if ents, _ := os.ReadDir(out); len(ents) != 0 {
		t.Errorf("N1: %d file(s) created through the link", len(ents))
	}
	PanelStateFile = filepath.Join(dir, "real", "enabled.conf")
	if err := SetPanelEnabled("cpanel", true); err != nil {
		t.Fatalf("N2: %v", err)
	}
	if fi, err := os.Lstat(PanelStateFile); err != nil || fi.Mode().Perm() != 0o640 {
		t.Errorf("N2: want 0640, got %v %v", fi, err)
	}
}
