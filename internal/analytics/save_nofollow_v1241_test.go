// =============================================================================
// NFTBan v1.241 - analytics Save never follows a link (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="save_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001 group S4 (internal/analytics/state.go:528,541; D13 B, owner GO 2026-12-22). Before, writeJSONAtomic (nftban-core, root) opened the fixed temp name <path>.tmp by name and renamed it, so a link planted at analytics/country-bans.json.tmp made root write through it. A1: Save with links at both old temp names writes both files and leaves the link targets untouched. A2: the files are regular 0640. Hermetic: temp dirs only (Init with temp lib and reports paths)."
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

package analytics

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSaveIgnoresLinksAtOldTempNames(t *testing.T) {
	base := t.TempDir()
	lib := filepath.Join(base, "lib")
	if err := os.Mkdir(lib, 0o750); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(base, "victim")
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := Init(lib, filepath.Join(base, "reports")); err != nil {
		t.Fatalf("Init: %v", err)
	}
	dir := filepath.Join(lib, "analytics")
	for _, n := range []string{"country-bans.json.tmp", "ip-origins.json.tmp"} {
		if err := os.Symlink(victim, filepath.Join(dir, n)); err != nil {
			t.Fatal(err)
		}
	}
	st := StateOrNil()
	if st == nil {
		t.Fatal("no state after Init")
	}
	if err := st.Save(); err != nil {
		t.Fatalf("A1 Save: %v", err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Fatalf("A1 the link target was written: %q", b)
	}
	for _, n := range []string{"country-bans.json", "ip-origins.json"} {
		fi, err := os.Lstat(filepath.Join(dir, n))
		if err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm() != 0o640 {
			t.Fatalf("A2 %s not a regular 0640 file: %v %v", n, fi, err)
		}
	}
}
