// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package feeds

// v1.241 OPEN-FSETID: WriteFeedDirFile creates the temp file at its final mode and calls chmod
// only when the mode differs. Temp dirs only; no network, no firewall change. Not parallel: the
// umask is process-wide.

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// countChmod replaces chmodFile with a counting wrapper for the test's lifetime.
func countChmod(t *testing.T) *int {
	t.Helper()
	n := 0
	orig := chmodFile
	chmodFile = func(f *os.File, mode os.FileMode) error { n++; return orig(f, mode) }
	t.Cleanup(func() { chmodFile = orig })
	return &n
}

func withUmask(t *testing.T, mask int) {
	t.Helper()
	old := syscall.Umask(mask)
	t.Cleanup(func() { syscall.Umask(old) })
}

func writeAndMode(t *testing.T) os.FileMode {
	t.Helper()
	dir := t.TempDir()
	if err := WriteFeedDirFile(dir, "example.txt", []byte("192.0.2.0/24\n"), nil); err != nil {
		t.Fatalf("WriteFeedDirFile: %v", err)
	}
	fi, err := os.Stat(filepath.Join(dir, "example.txt"))
	if err != nil {
		t.Fatal(err)
	}
	return fi.Mode()
}

// The common case (umask 022, as under systemd): the file is created at 0640, so no chmod is made
// and no CAP_FSETID check can be triggered in a setgid directory.
func TestWriteFeedDirFileNoChmodWhenModeMatches(t *testing.T) {
	withUmask(t, 0o022)
	calls := countChmod(t)
	if got := writeAndMode(t); got != 0o640 {
		t.Fatalf("mode = %v, want 0640", got)
	}
	if *calls != 0 {
		t.Fatalf("chmod called %d times, want 0 when the created mode already matches", *calls)
	}
}

// A restrictive umask strips group read at creation: exactly one chmod restores 0640.
func TestWriteFeedDirFileChmodsWhenUmaskNarrowsMode(t *testing.T) {
	withUmask(t, 0o077)
	calls := countChmod(t)
	if got := writeAndMode(t); got != 0o640 {
		t.Fatalf("mode = %v, want 0640", got)
	}
	if *calls != 1 {
		t.Fatalf("chmod called %d times, want 1 when the created mode differs", *calls)
	}
}
