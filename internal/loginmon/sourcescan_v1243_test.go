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
// meta:description="Real temp files and a stub watcher child. A new site is found by the next scan; at most webAuthMaxFiles logs are watched and the others are counted; a log that is missing in two scans loses its watcher and its place; a watcher that is down stays down in the state; Roundcube errors.log and userlogins.log give one event for one failure and no ban; lines, events, rejected lines and times are counted per source."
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

	"github.com/itcmsgr/nftban/internal/eventbus"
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

func TestScanRoundcube_ErrorsLogIsRead(t *testing.T) {
	old := roundcubeErrorLog
	t.Cleanup(func() { roundcubeErrorLog = old })
	roundcubeErrorLog = filepath.Join(t.TempDir(), "errors.log")
	m, ctx := scanModule(t)
	m.detectedServices = map[string]bool{"directadmin": true}
	m.scanRoundcubeSources(ctx)
	if m.watchedPaths[roundcubeErrorLog] || m.roundcubeErrorsRead.Load() {
		t.Fatal("a missing errors.log is not read")
	}
	touch(t, roundcubeErrorLog, 0)
	m.scanRoundcubeSources(ctx)
	if !m.watchedPaths[roundcubeErrorLog] || !m.roundcubeErrorsRead.Load() || m.inputSources["roundcube"] != inputStateOK {
		t.Fatalf("errors.log not read: %v %s", m.watchedPaths, m.inputSources["roundcube"])
	}
	m.detectedServices = map[string]bool{}
	if m.discoverRoundcubeErrorLogs() != nil {
		t.Fatal("no claim without DirectAdmin")
	}
}

// One failure is written to both logs: one alert, no ban, no score.
func TestRoundcube_TwoLogsOneEventNoBan(t *testing.T) {
	m := newTestModule()
	m.config.Enabled = true
	defer m.bus.Close()
	alerts := make(chan eventbus.Event, 20)
	bans := make(chan eventbus.Event, 20)
	m.bus.Subscribe(eventbus.EventLoginAlert, func(e eventbus.Event) { alerts <- e })
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) { bans <- e })
	m.roundcubeErrorsRead.Store(true)
	e := []byte("[30-Dec-2026 10:54:37 +0200]: <s> IMAP Error: Login failed for u@d against localhost from 192.0.2.122. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211 (POST /roundcube/?_task=login)")
	l := []byte("[30-Dec-2026 10:54:37 +0200]: <s> Failed login for u@d from 192.0.2.122 in session abcd (error: 0)")
	for i := 0; i < 6; i++ {
		m.processLine(detector.SourceRoundcubeErrors, e)
		m.processLine(detector.SourceRoundcube, l)
	}
	time.Sleep(400 * time.Millisecond)
	if len(alerts) != 6 || len(bans) != 0 {
		t.Fatalf("alerts=%d (want 6) bans=%d (want 0)", len(alerts), len(bans))
	}
	m.roundcubeErrorsRead.Store(false) // errors.log is not there: userlogins.log counts
	m.processLine(detector.SourceRoundcube, l)
	time.Sleep(200 * time.Millisecond)
	if len(alerts) != 7 {
		t.Fatalf("userlogins.log alone: alerts=%d, want 7", len(alerts))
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
