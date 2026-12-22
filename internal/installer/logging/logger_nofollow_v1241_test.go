// =============================================================================
// NFTBan v1.241 - installer.log never follows a link (FS-NOFOLLOW, D13 A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="logger_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, the installer (root) opened installer.log by name in the service account's log directory. I1: a link is refused, its target untouched, the console logger still works. I2: a FIFO never blocks the installer. I3: an ordinary log is written. Hermetic: temp dirs only."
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

package logging

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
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

func untouched(t *testing.T, victim, what string) {
	t.Helper()
	if b, _ := os.ReadFile(victim); string(b) != "precious\n" {
		t.Errorf("%s: the link target was written (%d bytes)", what, len(b))
	}
}

func TestInstallerLogRefusesLink(t *testing.T) {
	dir, victim := linkFixture(t)
	p := filepath.Join(dir, "installer.log")
	link(t, victim, p)
	l := New(p, false)
	l.Info("fixture line")
	l.Close()
	untouched(t, victim, "I1")
}

func TestInstallerLogFifoDoesNotBlock(t *testing.T) {
	dir, _ := linkFixture(t)
	p := filepath.Join(dir, "installer.log")
	if err := syscall.Mkfifo(p, 0o600); err != nil {
		t.Skipf("mkfifo: %v", err)
	}
	done := make(chan struct{})
	go func() { New(p, false).Close(); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Error("I2: opening a FIFO at installer.log blocked for 5s")
	}
}

func TestInstallerLogStillWritten(t *testing.T) {
	dir, _ := linkFixture(t)
	p := filepath.Join(dir, "installer.log")
	l := New(p, false)
	l.Info("fixture line")
	l.Close()
	if b, err := os.ReadFile(p); err != nil || !strings.Contains(string(b), "fixture line") {
		t.Errorf("I3: %q %v", b, err)
	}
}
