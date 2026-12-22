// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nofollow_v1241_test.go"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 FS-NOFOLLOW-001: logretention Generate opens its lock, staging dir and state dir through internal/safety. Fixture dirs under t.TempDir only: a planted lock-file link and a planted staging-dir link are refused and their destinations untouched; a group-writable state dir is refused naming the path and the reason; an existing lock owned by another account still works (the lock is opened read-only, flock only)."
// meta:inventory.files="internal/logretention/nofollow_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""

package logretention

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLRNoFollow_PlantedLockLinkRefused(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "state"), 0o700); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(t.TempDir(), "victim.lock")
	if err := os.Symlink(victim, filepath.Join(dir, "state", ".nftban-logrotate.gen.lock")); err != nil {
		t.Fatal(err)
	}
	_, err := Generate(baseOpts(dir))
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if _, serr := os.Lstat(victim); !os.IsNotExist(serr) {
		t.Fatalf("the link destination was created (stat err %v)", serr)
	}
}

func TestLRNoFollow_PlantedStagingLinkRefused(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "logrotate.d"), 0o700); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(t.TempDir(), "victimdir")
	if err := os.Mkdir(victim, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, filepath.Join(dir, "logrotate.d", ".nftban-logrotate-staging")); err != nil {
		t.Fatal(err)
	}
	_, err := Generate(baseOpts(dir))
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if ents, _ := os.ReadDir(victim); len(ents) != 0 {
		t.Fatalf("files written into the link destination: %d", len(ents))
	}
}

func TestLRNoFollow_GroupWritableStateDirRefused(t *testing.T) {
	dir := t.TempDir()
	sd := filepath.Join(dir, "state")
	if err := os.MkdirAll(sd, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(sd, 0o770); err != nil {
		t.Fatal(err)
	}
	_, err := Generate(baseOpts(dir))
	if err == nil || !strings.Contains(err.Error(), sd) || !strings.Contains(err.Error(), "group-writable") {
		t.Fatalf("want a refusal naming %s and group-writable, got %v", sd, err)
	}
}

// The lock carries no data: an existing lock owned by another account (as root: uid 65534)
// must not stop generation (it did not before v1.241).
func TestLRNoFollow_ForeignOwnedLockStillWorks(t *testing.T) {
	dir := t.TempDir()
	sd := filepath.Join(dir, "state")
	if err := os.MkdirAll(sd, 0o700); err != nil {
		t.Fatal(err)
	}
	lock := filepath.Join(sd, ".nftban-logrotate.gen.lock")
	if err := os.WriteFile(lock, nil, 0o640); err != nil {
		t.Fatal(err)
	}
	if os.Geteuid() == 0 {
		if err := os.Chown(lock, 65534, 65534); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := Generate(baseOpts(dir)); err != nil {
		t.Fatalf("Generate with an existing foreign-owned lock: %v", err)
	}
}
