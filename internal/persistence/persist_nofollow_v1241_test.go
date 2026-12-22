// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package persistence

// v1.241 FS-NOFOLLOW-001: blacklist.d writers refuse (never repair) a planted link or an
// unsafe directory. Fixture directories under t.TempDir() only; reserved documentation
// addresses (192.0.2.0/24); in-memory unit test, no traffic or firewall change.

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/safety"
)

func fixtureConfigDir(t *testing.T) (configDir, bl string) {
	t.Helper()
	configDir = t.TempDir()
	bl = filepath.Join(configDir, "blacklist.d")
	if err := os.Mkdir(bl, 0o750); err != nil {
		t.Fatal(err)
	}
	return configDir, bl
}

func isRefusal(err error) bool {
	return errors.Is(err, safety.ErrUnsafeTarget) || errors.Is(err, safety.ErrInsecureDirectory)
}

// A dangling symlink planted at a reason lockfile must not be followed: the old code opened
// it O_CREATE and created the file at the link's destination.
func TestPersistNoFollow_PlantedLockLinkRefused(t *testing.T) {
	configDir, bl := fixtureConfigDir(t)
	victim := filepath.Join(t.TempDir(), "created-through-link")
	if err := os.Symlink(victim, filepath.Join(bl, "99-manual.conf.lock")); err != nil {
		t.Fatal(err)
	}
	unlock, err := LockAllReasons(configDir)
	if err == nil {
		unlock()
		t.Fatal("LockAllReasons followed a planted lockfile symlink")
	}
	if !isRefusal(err) || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if _, serr := os.Lstat(victim); !os.IsNotExist(serr) {
		t.Fatalf("the link destination was created: %v", serr)
	}
}

// A symlink planted at a reason file: UnpersistBan must refuse; the destination keeps its
// content and the link is not replaced.
func TestPersistNoFollow_PlantedReasonFileLinkRefused(t *testing.T) {
	configDir, bl := fixtureConfigDir(t)
	victim := filepath.Join(t.TempDir(), "victim.conf")
	if err := os.WriteFile(victim, []byte("192.0.2.10\n192.0.2.11\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(bl, "99-manual.conf")
	if err := os.Symlink(victim, link); err != nil {
		t.Fatal(err)
	}
	if _, err := UnpersistBan(configDir, "192.0.2.10"); err == nil || !isRefusal(err) {
		t.Fatalf("want a refusal, got %v", err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "192.0.2.10\n192.0.2.11\n" {
		t.Fatalf("victim changed: %q", b)
	}
	if fi, err := os.Lstat(link); err != nil || fi.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("planted link was replaced: %v", err)
	}
}

// An unsafe blacklist.d is refused with a reason that names the path.
func TestPersistNoFollow_UnsafeDirRefusedWithReason(t *testing.T) {
	configDir, bl := fixtureConfigDir(t)
	if err := os.Chmod(bl, 0o770); err != nil {
		t.Fatal(err)
	}
	_, err := LockAllReasons(configDir)
	if err == nil || !isRefusal(err) {
		t.Fatalf("want a refusal of a group-writable blacklist.d, got %v", err)
	}
	if !strings.Contains(err.Error(), bl) || !strings.Contains(err.Error(), "group-writable") {
		t.Fatalf("refusal must name %s and the reason: %v", bl, err)
	}
	if os.Geteuid() == 0 {
		if err := os.Chmod(bl, 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.Chown(bl, 65534, 65534); err != nil {
			t.Fatal(err)
		}
		defer func() { _ = os.Chown(bl, 0, 0) }()
		_, err = LockAllReasons(configDir)
		if err == nil || !strings.Contains(err.Error(), bl) || !strings.Contains(err.Error(), "not owned by root") {
			t.Fatalf("want 'not owned by root' naming %s, got %v", bl, err)
		}
	}
}

// The regular path still works and is idempotent (unban of an absent address is not an error).
func TestPersistNoFollow_RegularUnbanWorks(t *testing.T) {
	configDir, bl := fixtureConfigDir(t)
	conf := filepath.Join(bl, "99-manual.conf")
	if err := os.WriteFile(conf, []byte("# header\n192.0.2.10  # test\n192.0.2.11\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	n, err := UnpersistBan(configDir, "192.0.2.10")
	if err != nil || n != 1 {
		t.Fatalf("UnpersistBan = %d, %v", n, err)
	}
	if b, _ := os.ReadFile(conf); string(b) != "# header\n192.0.2.11\n" {
		t.Fatalf("content %q", b)
	}
	if n, err = UnpersistBan(configDir, "192.0.2.10"); err != nil || n != 0 {
		t.Fatalf("second UnpersistBan = %d, %v", n, err)
	}
	// BUG-UNBAN-REWRITES-99-MANUAL-CONF-0600: the rewrite keeps the spec mode 0640 (was 0600).
	fi, err := os.Stat(conf)
	if err != nil || fi.Mode().Perm() != 0o640 {
		t.Fatalf("mode %v (%v), want 640", fi.Mode().Perm(), err)
	}
}

// The per-reason lock carries no data (flock only): an existing lock owned by another
// account (as root: uid 65534) must not stop an unban. Same class as the logretention lock.
func TestPersistNoFollow_ForeignOwnedLockStillWorks(t *testing.T) {
	configDir, bl := fixtureConfigDir(t)
	conf := filepath.Join(bl, "99-manual.conf")
	if err := os.WriteFile(conf, []byte("# header\n192.0.2.10\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	lock := conf + ".lock"
	if err := os.WriteFile(lock, nil, 0o640); err != nil {
		t.Fatal(err)
	}
	if os.Geteuid() == 0 {
		if err := os.Chown(lock, 65534, 65534); err != nil {
			t.Fatal(err)
		}
	}
	if n, err := UnpersistBan(configDir, "192.0.2.10"); err != nil || n != 1 {
		t.Fatalf("UnpersistBan with a foreign-owned lock = %d, %v", n, err)
	}
}
