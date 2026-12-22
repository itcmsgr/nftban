// =============================================================================
// NFTBan v1.241 - on-demand profiles and profiles.log never follow a link (FS-NOFOLLOW)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="stats_profiles_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, nftband (root) opened these files by name. P1: a link at the heap or goroutine profile name is refused. P2: a link at profiles.log is refused. P3: a linked watchdog directory cannot lead the write outside the log directory. P4: an ordinary line is written. Hermetic: temp dirs only."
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

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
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

func TestCaptureProfileRefusesLink(t *testing.T) {
	dir, victim := linkFixture(t)
	d := &Daemon{}
	for name, capture := range map[string]func(string) error{"heap": d.captureHeapProfile, "goroutine": d.captureGoroutineProfile} {
		p := filepath.Join(dir, name+".pprof")
		link(t, victim, p)
		if err := capture(p); err == nil {
			t.Errorf("P1 %s: a link was accepted", name)
		}
		untouched(t, victim, "P1 "+name)
	}
}

func TestProfileLogStaysInLogDirectory(t *testing.T) {
	dir, victim := linkFixture(t)
	d := &Daemon{}
	wd := filepath.Join(dir, "watchdog")
	d.logProfileCapture(filepath.Join(wd, "profiles.log"), "heap", "a.pprof")
	if b, err := os.ReadFile(filepath.Join(wd, "profiles.log")); err != nil || !strings.Contains(string(b), "a.pprof") {
		t.Fatalf("P4: line not written: %q %v", b, err)
	}
	link(t, victim, filepath.Join(wd, "linked.log"))
	d.logProfileCapture(filepath.Join(wd, "linked.log"), "heap", "b.pprof")
	untouched(t, victim, "P2")

	out := t.TempDir()
	link(t, out, filepath.Join(dir, "wd2"))
	d.logProfileCapture(filepath.Join(dir, "wd2", "profiles.log"), "heap", "c.pprof")
	if ents, _ := os.ReadDir(out); len(ents) != 0 {
		t.Error("P3: the log was created through a linked directory")
	}
}
