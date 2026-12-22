// =============================================================================
// NFTBan v1.241 - flight recorder and automatic profiles never follow a link (FS-NOFOLLOW, D13 B)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="recorder_profiles_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 FS-NOFOLLOW-001. Before, nftband (root) created recorder and profile files by name below directories the service account owned. R1: a link at the events file is refused. R2/R3: a linked snapshots or profile directory is refused, nothing is created in its target. R4: ordinary writes still work, files 0640. R5: the default profile directory is the declared stats/profiles. Hermetic: temp dirs only."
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

package watchdog

import (
	"os"
	"path/filepath"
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

func emptyDir(t *testing.T, dir, what string) {
	t.Helper()
	if ents, _ := os.ReadDir(dir); len(ents) != 0 {
		t.Errorf("%s: %d file(s) created through the link", what, len(ents))
	}
}

func TestRecorderEventsRefuseLink(t *testing.T) {
	dir, victim := linkFixture(t)
	if err := os.Mkdir(filepath.Join(dir, "events"), 0o750); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	for _, d := range []time.Time{now, now.AddDate(0, 0, 1)} { // the run may cross midnight
		link(t, victim, filepath.Join(dir, "events", "events_"+d.Format("2006-01-02")+".jsonl"))
	}
	r := NewRecorder(&Config{RecorderEnabled: true, RecorderDir: dir, RecorderMaxEvents: 4})
	r.events[0] = Event{Timestamp: now}
	if err := r.flushEventsLocked(); err == nil {
		t.Error("R1: a link at the events file was accepted")
	}
	untouched(t, victim, "R1")
}

func TestRecorderSnapshotRefusesLinkedDirectory(t *testing.T) {
	dir, _ := linkFixture(t)
	out := t.TempDir()
	link(t, out, filepath.Join(dir, "snapshots"))
	r := NewRecorder(&Config{RecorderEnabled: true, RecorderDir: dir, RecorderMaxEvents: 4})
	if err := r.writeSnapshotLocked(&Snapshot{}); err == nil {
		t.Error("R2: a linked snapshots directory was accepted")
	}
	emptyDir(t, out, "R2")
}

func TestAutomaticProfileRefusesLinkedDirectory(t *testing.T) {
	dir, _ := linkFixture(t)
	out := t.TempDir()
	link(t, out, filepath.Join(dir, "profiles"))
	cfg := &Config{ProfileAutoEnabled: true, ProfileDir: filepath.Join(dir, "profiles")}
	e := NewActionExecutor(cfg, NewRuntimeControls())
	if _, err := e.CaptureHeapProfile("t", &Snapshot{}); err == nil {
		t.Error("R3: a linked profile directory was accepted (heap)")
	}
	if _, err := e.CaptureGoroutineProfile("t", &Snapshot{}); err == nil {
		t.Error("R3: a linked profile directory was accepted (goroutine)")
	}
	emptyDir(t, out, "R3")
}

func TestRecorderAndProfilesStillWrite(t *testing.T) {
	dir, _ := linkFixture(t)
	cfg := &Config{RecorderEnabled: true, RecorderDir: dir, RecorderMaxEvents: 4, ProfileAutoEnabled: true, ProfileDir: filepath.Join(dir, "profiles")}
	r := NewRecorder(cfg)
	r.events[0] = Event{Timestamp: time.Now()}
	if err := r.flushEventsLocked(); err != nil {
		t.Fatalf("R4 events: %v", err)
	}
	if err := r.writeSnapshotLocked(&Snapshot{}); err != nil {
		t.Fatalf("R4 snapshot: %v", err)
	}
	p, err := NewActionExecutor(cfg, NewRuntimeControls()).CaptureHeapProfile("t", &Snapshot{})
	if err != nil {
		t.Fatalf("R4 profile: %v", err)
	}
	for _, g := range []string{"events/*.jsonl", "snapshots/*.json", "profiles/*.pprof", "profiles/*.pprof.json"} {
		m, _ := filepath.Glob(filepath.Join(dir, g))
		if len(m) != 1 {
			t.Fatalf("R4 %s: %d files, want 1 (profile %s)", g, len(m), p)
		}
		if fi, err := os.Lstat(m[0]); err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm() != 0o640 || fi.Size() == 0 {
			t.Errorf("R4 %s: not a non-empty regular 0640 file: %v %v", g, fi, err)
		}
	}
}

func TestDefaultProfileDirIsDeclared(t *testing.T) {
	if got := DefaultConfig().ProfileDir; got != "/var/lib/nftban/stats/profiles" {
		t.Errorf("R5: default ProfileDir %q is not the declared directory", got)
	}
}
