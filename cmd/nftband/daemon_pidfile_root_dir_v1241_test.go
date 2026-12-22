// =============================================================================
// NFTBan v1.241 - nftband PID file in the root-owned run directory (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="daemon_pidfile_root_dir_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001 site cmd/nftband/daemon_init.go:493 (D13 B, owner GO 2026-12-22). Before, nftband (root) wrote /run/nftban/nftband.pid with os.WriteFile, which follows a link, in a directory the nftban service account owns; root then acted on the PID it read back (health fix, memory restart). D1: the PID file is in the same root-owned directory as the nft locks (/run/nftban-writers). D2: the write goes through internal/safety: a link planted at the name is refused (error), the link and its target untouched; otherwise the file is a regular 0640 file holding the PID, replaced on the next write. D3: no shell reader in cli/lib/nftban still reads the old path. Hermetic: temp dir and repo files only."
// meta:input="cli/lib/nftban (repo, read-only)"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath,strconv,strings"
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
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftlock"
)

func TestDaemonPidFileInRootOwnedRunDir(t *testing.T) {
	got := getPidFile()
	if got != "/run/nftban-writers/nftband.pid" {
		t.Fatalf("D1 PID file = %q, want /run/nftban-writers/nftband.pid", got)
	}
	if filepath.Dir(got) != filepath.Dir(nftlock.LockPath) {
		t.Fatalf("D1 PID file dir %q is not the root-owned lock dir %q", filepath.Dir(got), filepath.Dir(nftlock.LockPath))
	}
}

func TestWritePidFileAtRefusesPlantedLink(t *testing.T) {
	base := t.TempDir()
	dir := filepath.Join(base, "run")
	if err := os.Mkdir(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(base, "victim")
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	pf := filepath.Join(dir, "nftband.pid")
	if err := os.Symlink(victim, pf); err != nil {
		t.Fatal(err)
	}
	if err := writePidFileAt(pf, 4242); err == nil {
		t.Fatal("D2 a link at the PID file name was accepted")
	}
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Fatalf("D2 link target written: %q", b)
	}
	if fi, err := os.Lstat(pf); err != nil || fi.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("D2 the planted link was changed: %v %v", fi, err)
	}
	// Normal case: absent name -> regular 0640 file holding the PID; a second write replaces it.
	if err := os.Remove(pf); err != nil {
		t.Fatal(err)
	}
	for _, pid := range []int{4242, 4343} {
		if err := writePidFileAt(pf, pid); err != nil {
			t.Fatalf("D2 writePidFileAt(%d): %v", pid, err)
		}
	}
	fi, err := os.Lstat(pf)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm() != 0o640 {
		t.Fatalf("D2 PID file not a regular 0640 file: %v %v", fi, err)
	}
	if b, _ := os.ReadFile(pf); string(b) != "4343\n" {
		t.Fatalf("D2 PID file content %q", b)
	}
}

func TestNoShellReaderUsesOldPidPath(t *testing.T) {
	root := filepath.Join("..", "..", "cli", "lib", "nftban")
	var bad []string
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() && d.Name() == "tests" {
			return filepath.SkipDir
		}
		if d.IsDir() || !strings.HasSuffix(p, ".sh") {
			return nil
		}
		b, err := os.ReadFile(p) // #nosec G304 -- repo file under cli/lib/nftban
		if err != nil {
			return err
		}
		for i, ln := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(strings.TrimSpace(ln), "#") || !strings.Contains(ln, "nftband.pid") {
				continue
			}
			if strings.Contains(ln, "/run/nftban/nftband.pid") || strings.Contains(ln, "NFTBAN_RUN_DIR") {
				bad = append(bad, p+":"+strconv.Itoa(i+1))
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(bad) > 0 {
		t.Fatalf("D3 shell readers still use the old PID path: %v", bad)
	}
}
