// =============================================================================
// NFTBan v1.240 - PersistBan cannot hold the escalation mutex forever
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="persistban_bounded_lock_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="RISK-PERSISTBAN-FLOCK-UNBOUNDED-UNDER-BANMUTEX: the daemon escalation holds banMutex while PersistBan takes the reason file's sibling flock, which used to be a blocking LOCK_EX. The test holds that lockfile from a second open file description (a holder that never releases), runs PersistBan under a stand-in banMutex (the escalation's order), and requires a second escalation to get the mutex within a watchdog; PersistBan must fail with ErrReasonLockTimeout and leave the reason file without the IP. Controls: a holder that releases before the deadline still lets PersistBan write (the wait is kept); after release PersistBan succeeds. Tempdir only; RFC 5737 documentation prefixes (CIDR form: PersistBan refuses bare documentation IPs by design); no traffic, no firewall."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath,sync,syscall,time,errors"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package persistence

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// holdReasonLock takes the sibling lock of the persistent reason file on its own open file
// description and returns the release function.
func holdReasonLock(t *testing.T, configDir string) func() {
	t.Helper()
	dir := filepath.Join(configDir, "blacklist.d")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(dir, fileMapping["persistent"].filename+".lock")
	f, err := os.OpenFile(filepath.Clean(p), os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil { // #nosec G115
		t.Fatalf("holder could not take the lock: %v", err)
	}
	var once sync.Once
	rel := func() {
		once.Do(func() {
			_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN) // #nosec G115
			_ = f.Close()
		})
	}
	t.Cleanup(rel)
	return rel
}

func persistentFileHas(t *testing.T, configDir, ip string) bool {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(configDir, "blacklist.d", fileMapping["persistent"].filename))
	if err != nil {
		if os.IsNotExist(err) {
			return false
		}
		t.Fatal(err)
	}
	for _, l := range strings.Split(string(b), "\n") {
		if f := strings.Fields(l); len(f) > 0 && f[0] == ip {
			return true
		}
	}
	return false
}

func TestPersistBan_HungLockHolder_ReleasesBanMutex_v1240(t *testing.T) {
	old := reasonLockTimeout
	reasonLockTimeout = 300 * time.Millisecond
	t.Cleanup(func() { reasonLockTimeout = old })

	d := t.TempDir()
	release := holdReasonLock(t, d)

	var banMutex sync.Mutex // stand-in for the daemon's banMutex
	held := make(chan struct{})
	type res struct {
		err error
		dur time.Duration
	}
	first := make(chan res, 1)
	go func() {
		banMutex.Lock()
		close(held)
		start := time.Now()
		_, _, err := PersistBan(d, "192.0.2.0/28", "test escalation", "persistent")
		dur := time.Since(start)
		banMutex.Unlock()
		first <- res{err, dur}
	}()
	<-held
	if banMutex.TryLock() {
		t.Fatal("non-vacuity: the escalation goroutine must hold banMutex before the second one waits")
	}

	second := make(chan struct{})
	go func() {
		banMutex.Lock()
		close(second) // signalled while holding the mutex
		banMutex.Unlock()
	}()
	select {
	case <-second:
	case <-time.After(20 * time.Second):
		t.Fatal("a second escalation still waits for banMutex after 20s: PersistBan's flock is unbounded")
	}

	r := <-first
	if !errors.Is(r.err, ErrReasonLockTimeout) {
		t.Fatalf("hung holder: want ErrReasonLockTimeout, got %v", r.err)
	}
	if r.dur < reasonLockTimeout {
		t.Fatalf("non-vacuity: PersistBan returned in %v, before the %v deadline", r.dur, reasonLockTimeout)
	}
	if persistentFileHas(t, d, "192.0.2.0/28") {
		t.Fatal("a timed-out PersistBan must not write the reason file")
	}

	// After the holder releases, the same write succeeds.
	release()
	if _, _, err := PersistBan(d, "192.0.2.0/28", "test escalation", "persistent"); err != nil {
		t.Fatalf("after release: %v", err)
	}
	if !persistentFileHas(t, d, "192.0.2.0/28") {
		t.Fatal("after release: IP not written")
	}
}

// A holder that releases before the deadline: PersistBan still waits and writes (behaviour kept).
func TestPersistBan_ShortHolder_StillWaitsAndWrites_v1240(t *testing.T) {
	d := t.TempDir()
	release := holdReasonLock(t, d)
	go func() {
		time.Sleep(200 * time.Millisecond)
		release()
	}()
	start := time.Now()
	if _, _, err := PersistBan(d, "198.51.100.0/28", "test", "persistent"); err != nil {
		t.Fatalf("short holder: %v", err)
	}
	if time.Since(start) < 150*time.Millisecond {
		t.Fatal("non-vacuity: PersistBan did not wait for the holder")
	}
	if !persistentFileHas(t, d, "198.51.100.0/28") {
		t.Fatal("short holder: IP not written")
	}
}

// lockSibling (cleanup / unpersist / LockAllReasons) has the same bound.
func TestLockSibling_HungHolder_Bounded_v1240(t *testing.T) {
	old := reasonLockTimeout
	reasonLockTimeout = 200 * time.Millisecond
	t.Cleanup(func() { reasonLockTimeout = old })
	d := t.TempDir()
	holdReasonLock(t, d)
	done := make(chan error, 1)
	go func() {
		u, err := lockSibling(filepath.Join(d, "blacklist.d", fileMapping["persistent"].filename))
		if err == nil {
			u()
		}
		done <- err
	}()
	select {
	case err := <-done:
		if !errors.Is(err, ErrReasonLockTimeout) {
			t.Fatalf("want ErrReasonLockTimeout, got %v", err)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("lockSibling still waiting after 20s")
	}
}
