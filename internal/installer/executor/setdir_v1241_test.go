// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-executor-setdir-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Owner and mode are set through a descriptor; a link at the last component or at a parent is refused and its destination keeps its mode"
// meta:inventory.files="internal/installer/executor/setdir_v1241.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package executor

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// setDirAt runs the SetDir walk below a temporary base, as the test user.
func setDirAt(base, rel string, mode uint32, create bool) error {
	fd, err := openDirBelow(base, uint32(os.Getuid()), rel, mode, create)
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(fd) }()
	return setOwnerMode(fd, filepath.Join(base, rel), os.Getuid(), os.Getgid(), mode)
}

func modeOf(t *testing.T, path string) uint32 {
	t.Helper()
	var st unix.Stat_t
	if err := unix.Lstat(path, &st); err != nil {
		t.Fatal(err)
	}
	return st.Mode & 0o7777
}

func mustMkdir(t *testing.T, path string, mode os.FileMode) {
	t.Helper()
	if err := os.MkdirAll(path, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

func TestSetDirNormalPath(t *testing.T) {
	base := t.TempDir()
	if err := setDirAt(base, "a/b", 0o2750, true); err != nil {
		t.Fatalf("create: %v", err)
	}
	if got := modeOf(t, filepath.Join(base, "a/b")); got != 0o2750 {
		t.Errorf("created mode %04o, want 2750 (setgid included)", got)
	}
	mustMkdir(t, filepath.Join(base, "old"), 0o700)
	if err := setDirAt(base, "old", 0o770, false); err != nil {
		t.Fatalf("existing: %v", err)
	}
	if got := modeOf(t, filepath.Join(base, "old")); got != 0o770 {
		t.Errorf("existing mode %04o, want 0770", got)
	}
	if err := setDirAt(base, "absent", 0o750, false); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("missing directory without create: %v, want ErrNotExist", err)
	}
	if _, err := os.Lstat(filepath.Join(base, "absent")); err == nil {
		t.Error("directory was created although create is false")
	}
}

func TestSetDirRefusesLinks(t *testing.T) {
	for _, tc := range []struct{ name, link, rel string }{
		{"last component", "dir", "dir"},
		{"parent", "dir", "dir/sub"},
	} {
		for _, create := range []bool{true, false} {
			base, other := t.TempDir(), t.TempDir()
			mustMkdir(t, filepath.Join(other, "sub"), 0o700)
			mustMkdir(t, other, 0o700)
			if err := os.Symlink(other, filepath.Join(base, tc.link)); err != nil {
				t.Fatal(err)
			}
			if err := setDirAt(base, tc.rel, 0o770, create); !errors.Is(err, ErrNotPlainDirectory) {
				t.Errorf("%s create=%v: err=%v, want ErrNotPlainDirectory", tc.name, create, err)
			}
			for _, p := range []string{other, filepath.Join(other, "sub")} {
				if got := modeOf(t, p); got != 0o700 {
					t.Errorf("%s create=%v: %s changed to %04o", tc.name, create, p, got)
				}
			}
		}
	}

	// a link with no destination must not create one
	base, other := t.TempDir(), t.TempDir()
	if err := os.Symlink(filepath.Join(other, "new"), filepath.Join(base, "dir")); err != nil {
		t.Fatal(err)
	}
	if err := setDirAt(base, "dir/sub", 0o750, true); err == nil {
		t.Error("dangling link accepted")
	}
	if _, err := os.Lstat(filepath.Join(other, "new")); err == nil {
		t.Error("destination of a dangling link was created")
	}

	// a file in place of a directory
	if err := os.WriteFile(filepath.Join(base, "f"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := setDirAt(base, "f", 0o750, true); !errors.Is(err, ErrNotPlainDirectory) {
		t.Errorf("file: %v, want ErrNotPlainDirectory", err)
	}
}

func TestSetDirBaseOwner(t *testing.T) {
	base := t.TempDir()
	if fd, err := openDirBelow(base, uint32(os.Getuid())+1, "x", 0o750, true); err == nil {
		_ = unix.Close(fd)
		t.Fatal("base with another owner accepted")
	}
	if _, err := os.Lstat(filepath.Join(base, "x")); err == nil {
		t.Error("directory created below a refused base")
	}
	if err := (&RealExecutor{}).SetDir("/tmp/nftban-setdir-test", "root:root", 0o750, true); err == nil {
		t.Error("path outside the system directories accepted")
	}
}

func TestSetDirFilesOnlyRegularSingleName(t *testing.T) {
	dir, other := t.TempDir(), t.TempDir()
	for _, p := range []string{filepath.Join(dir, "report.json"), filepath.Join(other, "linked"), filepath.Join(other, "named-twice")} {
		if err := os.WriteFile(p, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(other, "linked"), filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(other, "named-twice"), filepath.Join(dir, "hard")); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mkfifo(filepath.Join(dir, "fifo"), 0o600); err != nil {
		t.Fatal(err)
	}
	mustMkdir(t, filepath.Join(dir, "sub"), 0o700)

	fd, err := openDirBelow(filepath.Dir(dir), uint32(os.Getuid()), filepath.Base(dir), 0, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := setFilesOwnerMode(fd, dir, os.Getuid(), os.Getgid(), 0o660); err != nil {
		t.Fatal(err)
	}
	for p, want := range map[string]uint32{
		filepath.Join(dir, "report.json"):   0o660,
		filepath.Join(other, "linked"):      0o600,
		filepath.Join(other, "named-twice"): 0o600,
		filepath.Join(dir, "fifo"):          0o600,
		filepath.Join(dir, "sub"):           0o700,
	} {
		if got := modeOf(t, p); got != want {
			t.Errorf("%s: mode %04o, want %04o", filepath.Base(p), got, want)
		}
	}
}

func TestSetFileRefusesLink(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "bin"), nil, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("bin", filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	fd, err := openDirBelow(dir, uint32(os.Getuid()), "", 0, false)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = unix.Close(fd) }()
	if err := setFileOwnerMode(fd, "link", "link", os.Getuid(), os.Getgid(), 0o750); err == nil {
		t.Error("link accepted")
	}
	if got := modeOf(t, filepath.Join(dir, "bin")); got != 0o700 {
		t.Errorf("destination changed to %04o", got)
	}
	if err := setFileOwnerMode(fd, "bin", "bin", os.Getuid(), os.Getgid(), 0o750); err != nil {
		t.Fatal(err)
	}
	if got := modeOf(t, filepath.Join(dir, "bin")); got != 0o750 {
		t.Errorf("mode %04o, want 0750", got)
	}
}
