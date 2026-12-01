// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package nftlock

// v1.239 SEC-LEGACY-RUN-NFTBAN-LOCKS-STILL-TAKEN-SERVICE-ACCOUNT-CAN-HOLD: the outer nft lock is
// taken ONLY in the root-only writers directory. A file held in the old /run/nftban location (a
// v1.237 process, or the nftban service account replacing and holding it) must not block or
// refuse a holder. Temp directories only; no /run, no root, no nft.

import (
	"os"
	"path/filepath"
	"reflect"
	"syscall"
	"testing"
	"time"
)

func writersOnlySandbox(t *testing.T) (canon, old string) {
	t.Helper()
	d := t.TempDir()
	if err := os.MkdirAll(filepath.Join(d, "run-nftban"), 0o755); err != nil {
		t.Fatal(err)
	}
	ol := lockPath
	lockPath = filepath.Join(d, "writers", "nft_operations.lock")
	t.Cleanup(func() { lockPath = ol })
	return lockPath, filepath.Join(d, "run-nftban", "nft_operations.lock")
}

func TestNftLockWritersPathOnly(t *testing.T) {
	if LockPath != "/run/nftban-writers/nft_operations.lock" {
		t.Fatalf("canonical path: %s", LockPath)
	}
	// The Lock carries one descriptor: no second (compatibility) lock is held.
	if _, ok := reflect.TypeOf(Lock{}).FieldByName("legacy"); ok {
		t.Fatal("Lock still carries a legacy (/run/nftban) descriptor; retired in v1.239")
	}
}

func TestNftLockOldLocationHolderDoesNotBlock(t *testing.T) {
	canon, old := writersOnlySandbox(t)
	f, err := os.OpenFile(old, os.O_CREATE|os.O_RDWR, 0o640)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	l, err := TryAcquireExclusive()
	if err != nil {
		t.Fatalf("try with only the old location held: %v", err)
	}
	l.Release()
	l, err = AcquireExclusive(200 * time.Millisecond)
	if err != nil {
		t.Fatalf("acquire with only the old location held: %v", err)
	}
	fi, err := os.Stat(filepath.Dir(canon))
	if err != nil || fi.Mode().Perm() != 0o700 {
		t.Fatalf("canonical dir must be created 0700 (fhs-spec): %v %v", fi, err)
	}
	l.Release()
}
