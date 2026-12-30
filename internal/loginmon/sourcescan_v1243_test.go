// =============================================================================
// NFTBan v1.243 - Tests: log files are looked for again
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: A new log is watched without a restart, the limit is reported, a removed log frees its place, activity is counted.
//
// meta:name="loginmon_sourcescan_v1243_test"
// meta:type="test"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Real temp files and a stub watcher child. A new site is found by the next scan; at most webAuthMaxFiles logs are watched and the others are counted; a log that is missing in two scans loses its watcher and its place; a watcher that is down stays down in the state; lines, events, rejected lines and times are counted per source."
//
// meta:inventory.files="sourcescan_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

func scanModule(t *testing.T, globs ...string) (*Module, context.Context) {
	t.Helper()
	m := newTestModule()
	t.Cleanup(func() { m.bus.Close() })
	m.webGlobs = globs
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd { return exec.CommandContext(ctx, "sleep", "60") }
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	return m, ctx
}

func touch(t *testing.T, p string, age time.Duration) {
	t.Helper()
	if err := os.WriteFile(p, []byte("x\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	at := time.Now().Add(-age)
	if err := os.Chtimes(p, at, at); err != nil {
		t.Fatal(err)
	}
}

func TestScanWeb_NewLogIsFoundWithoutRestart(t *testing.T) {
	d := t.TempDir()
	m, ctx := scanModule(t, filepath.Join(d, "*.log"))
	m.scanWebSources(ctx)
	if m.webSources == nil || len(m.webSources.Read) != 0 {
		t.Fatalf("no log yet: %+v", m.webSources)
	}
	touch(t, filepath.Join(d, "a.log"), 0)
	m.scanWebSources(ctx)
	if len(m.webSources.Read) != 1 || len(m.webWatchers) != 1 || m.inputSources["webauth"] != inputStateOK {
		t.Fatalf("new log not watched: %+v state=%s", m.webSources, m.inputSources["webauth"])
	}
}

func TestScanWeb_LimitIsReportedAndPlacesAreFreed(t *testing.T) {
	d := t.TempDir()
	m, ctx := scanModule(t, filepath.Join(d, "*.log"))
	for i := 0; i < webAuthMaxFiles+26; i++ {
		touch(t, filepath.Join(d, fmt.Sprintf("s%03d.log", i)), time.Duration(i)*time.Minute)
	}
	m.scanWebSources(ctx)
	if len(m.webWatchers) != webAuthMaxFiles || m.webSources.OverLimit != 26 || m.webSources.Limit != webAuthMaxFiles {
		t.Fatalf("watchers=%d over=%d limit=%d", len(m.webWatchers), m.webSources.OverLimit, m.webSources.Limit)
	}
	// a quiet log becomes the newest: the number of watchers does not grow
	touch(t, filepath.Join(d, "s089.log"), 0)
	m.scanWebSources(ctx)
	if len(m.webWatchers) != webAuthMaxFiles || m.webSources.OverLimit != 26 {
		t.Fatalf("after a change of order: watchers=%d over=%d", len(m.webWatchers), m.webSources.OverLimit)
	}
	gone := filepath.Join(d, "s000.log")
	if err := os.Remove(gone); err != nil {
		t.Fatal(err)
	}
	m.scanWebSources(ctx)
	if m.webWatchers[gone] == nil {
		t.Fatal("a log that is absent once (rotation) lost its watcher")
	}
	m.scanWebSources(ctx)
	if m.webWatchers[gone] != nil || m.watchedPaths[gone] || len(m.webWatchers) != webAuthMaxFiles || m.webSources.OverLimit != 25 {
		t.Fatalf("place not freed: watchers=%d over=%d", len(m.webWatchers), m.webSources.OverLimit)
	}
}

func TestScan_DownWatcherStaysDown(t *testing.T) {
	d := t.TempDir()
	m, ctx := scanModule(t, filepath.Join(d, "*.log"))
	p := filepath.Join(d, "a.log")
	touch(t, p, 0)
	m.scanWebSources(ctx)
	m.recordFileWatcherState("webauth", p, inputStateWatcherDown)
	m.scanWebSources(ctx)
	if m.inputSources["webauth"] != inputStateWatcherDown {
		t.Fatalf("the scan hid a dead watcher: %s", m.inputSources["webauth"])
	}
}

func TestSourceActivity(t *testing.T) {
	m := newTestModule()
	defer m.bus.Close()
	if m.activity.snapshot() != nil || m.activity.services() != nil {
		t.Fatal("no line yet: nothing to report")
	}
	m.processLine(detector.SourceWebAccess, []byte("some line that is no login"))
	m.processLine(detector.SourceRoundcubeErrors, []byte("[d]: <s> IMAP Error: Login failed for u against localhost from bad. x: Authentication failed. in y"))
	m.processLine(detector.SourceRoundcubeErrors, []byte("[d]: <s> IMAP Error: Login failed for u against localhost from 192.0.2.9. x: Authentication failed. in y"))
	s := m.activity.snapshot()
	if w := s["web_access"]; w.Lines != 1 || w.Events != 0 || w.LastLine == 0 || w.LastEvent != 0 {
		t.Errorf("web_access: %+v", w)
	}
	if r := s["roundcube_errors"]; r.Lines != 2 || r.Events != 1 || r.Rejected != 1 || r.LastEvent == 0 {
		t.Errorf("roundcube_errors: %+v", r)
	}
	if m.activity.services()["roundcube"] == 0 {
		t.Error("no last event of the service")
	}
	b, err := json.Marshal(m.Status().Extra)
	if err != nil {
		t.Fatal(err)
	}
	var out map[string]any
	if err := json.Unmarshal(b, &out); err != nil || out["source_activity"] == nil || out["service_last_event"] == nil {
		t.Errorf("status without the activity: %s", b)
	}
}
