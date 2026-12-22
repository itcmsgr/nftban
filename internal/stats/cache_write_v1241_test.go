// =============================================================================
// NFTBan v1.241 - FS-RUN-ROOT (e): set_counts.json writer never follows a planted name
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="stats_cache_write_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="writeCacheNoFollow in an isolated fixture directory: a symlinked parent is refused (target dir untouched), a symlink or hardlink planted at the cache name is replaced by a regular file (link target untouched), mode is set on the descriptor, no temp is left; a directory the shared root-only writers refuse is written."
// =============================================================================

package stats

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/safety"
)

func TestWriteCacheNoFollow_SymlinkedParentRefused(t *testing.T) {
	base := t.TempDir()
	victimDir := filepath.Join(base, "victim")
	if err := os.Mkdir(victimDir, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "run")
	if err := os.Symlink(victimDir, link); err != nil {
		t.Fatal(err)
	}
	err := writeCacheNoFollow(filepath.Join(link, "set_counts.json"), []byte("{}"), 0o640)
	if err == nil || !strings.Contains(err.Error(), "not a directory") {
		t.Fatalf("symlinked parent must be refused, got %v", err)
	}
	if ents, _ := os.ReadDir(victimDir); len(ents) != 0 {
		t.Fatalf("link target directory written: %v", ents)
	}
}

// /run/nftban belongs to the service account, so for root the trusted-directory rule of
// internal/safety refuses it. Without root the same rule refuses a group-writable directory:
// the cache writer must not depend on it.
func TestWriteCacheNoFollow_DirectoryRefusedBySafetyIsWritten(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o770); err != nil {
		t.Fatal(err)
	}
	if err := safety.SafeWriteFile(filepath.Join(dir, "control"), []byte("x"), 0o640); !errors.Is(err, safety.ErrInsecureDirectory) {
		t.Fatalf("control: the shared writer must refuse this directory, got %v", err)
	}
	dst := filepath.Join(dir, "set_counts.json")
	for _, want := range []string{`{"n":1}`, `{"n":2}`} {
		if err := writeCacheNoFollow(dst, []byte(want), 0o640); err != nil {
			t.Fatal(err)
		}
		if b, _ := os.ReadFile(dst); string(b) != want {
			t.Fatalf("content %q, want %q", b, want)
		}
	}
}

func TestWriteCacheNoFollow_PlantedLinksReplacedTargetUntouched(t *testing.T) {
	dir := t.TempDir()
	victim := filepath.Join(dir, "victim")
	if err := os.WriteFile(victim, []byte("precious\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	dst := filepath.Join(dir, "set_counts.json")
	for name, plant := range map[string]func() error{
		"symlink":  func() error { return os.Symlink(victim, dst) },
		"hardlink": func() error { return os.Link(victim, dst) },
	} {
		_ = os.Remove(dst)
		if err := plant(); err != nil {
			t.Fatal(err)
		}
		if err := writeCacheNoFollow(dst, []byte(`{"n":1}`), 0o640); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		fi, err := os.Lstat(dst)
		if err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm() != 0o640 {
			t.Fatalf("%s: destination not a 0640 regular file: %v %v", name, fi, err)
		}
		if b, _ := os.ReadFile(dst); string(b) != `{"n":1}` {
			t.Fatalf("%s: content %q", name, b)
		}
		if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
			t.Fatalf("%s: link target modified: %q", name, b)
		}
		if vi, _ := os.Stat(victim); vi.Mode().Perm() != 0o600 {
			t.Fatalf("%s: link target mode changed: %v", name, vi.Mode())
		}
	}
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		if strings.HasPrefix(e.Name(), ".set_counts.json.") {
			t.Fatalf("temp left behind: %s", e.Name())
		}
	}
}
