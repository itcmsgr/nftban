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
// meta:description="Real temp files and a stub watcher child. A new site is found by the next scan; at most webAuthMaxFiles logs are watched and the others are counted; a log that is missing in two scans loses its watcher and its place; a watcher that is down stays down in the state; lines, events, rejected lines and times are counted per source. The state of a source: quiet, broken, moved and changed format, each with the cases that look like it and are not, and what stays unverified."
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
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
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

// lifeLog creates a log with one line that is watched since an hour. Returns its path.
func lifeLog(t *testing.T, m *Module, input string, src detector.Source, path string, now time.Time) string {
	t.Helper()
	touch(t, path, 0)
	if m.readers == nil {
		m.readers = map[string]*fileReader{}
	}
	r := newFileReader(input, src)
	r.started.Store(now.Add(-time.Hour).Unix())
	m.readers[path] = r
	return path
}

func grow(t *testing.T, path string) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteString("one more line\n"); err != nil {
		t.Fatal(err)
	}
}

func rename(t *testing.T, from, to string) {
	t.Helper()
	if err := os.Rename(from, to); err != nil {
		t.Fatal(err)
	}
}

func empty(t *testing.T, path string) {
	t.Helper()
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
}

func lifeOf(t *testing.T, m *Module, path string, now time.Time) SourceLife {
	t.Helper()
	m.mu.RLock()
	defer m.mu.RUnlock()
	for _, l := range m.sourceLifeLocked(now) {
		if l.Path == path {
			return l
		}
	}
	return SourceLife{}
}

// lifeTest is one watched log and a clock that goes on by one scan.
type lifeTest struct {
	*testing.T
	m   *Module
	p   string
	r   *fileReader
	now time.Time
}

func newLifeTest(t *testing.T, src detector.Source) *lifeTest {
	t.Helper()
	m, _ := scanModule(t)
	m.inputSources = map[string]string{}
	l := &lifeTest{T: t, m: m, now: time.Now()}
	l.p = lifeLog(t, m, "ftpauth", src, filepath.Join(t.TempDir(), "vsftpd.log"), l.now)
	l.r = m.readers[l.p]
	l.scan()
	return l
}

func (l *lifeTest) scan() { l.now = l.now.Add(5 * time.Minute); l.m.scanLife(l.now) }

func (l *lifeTest) want(what, state, reason string) SourceLife {
	l.Helper()
	got := lifeOf(l.T, l.m, l.p, l.now)
	if got.State != state || got.Reason != reason {
		l.Errorf("%s: %s/%s, want %s/%s", what, got.State, got.Reason, state, reason)
	}
	return got
}

// age sets when the log was last written.
func (l *lifeTest) age(d time.Duration) {
	l.Helper()
	if err := os.Chtimes(l.p, l.now.Add(-d), l.now.Add(-d)); err != nil {
		l.Fatal(err)
	}
}

func TestLife_Quiet(t *testing.T) {
	l := newLifeTest(t, detector.SourceVsftpdFile)
	for i := 0; i < 5; i++ {
		l.scan()
		l.want("nothing written", LifeQuiet, "")
	}
	l.age(6 * 24 * time.Hour)
	l.scan()
	l.want("six days", LifeQuiet, "")
	l.age(8 * 24 * time.Hour)
	l.scan()
	l.want("eight days, nobody can confirm the place", LifeUnverified, lifeNoGrowth)
	grow(t, l.p)
	l.r.bytes.Add(14)
	l.scan()
	l.want("a line arrived", LifeActive, "")
	l.r.started.Store(l.now.Unix())
	l.want("the reader has just started", LifeUnverified, lifeNotChecked)
	l.m.units = map[string]unitState{"vsftpd": {covYes, covNo}}
	l.want("stopped", LifeQuiet, lifeServiceStopped)
	l.age(10 * time.Minute)
	l.scan()
	l.r.started.Store(l.now.Add(-time.Hour).Unix())
	l.r.src = detector.SourceRoundcubeErrors // found by its log only: there is no service that could be stopped
	l.m.units["roundcube"] = unitState{covNo, covNo}
	if got := lifeOf(t, l.m, l.p, l.now); got.Reason == lifeServiceStopped || got.State == LifeBroken {
		t.Errorf("Roundcube without a service: %+v", got)
	}
	l.r.src = detector.SourceVsftpdFile
	l.m.units["vsftpd"] = unitState{covNo, covNo}
	if got := lifeOf(t, l.m, l.p, l.now); got.State != "" {
		t.Errorf("a removed service is listed: %+v", got)
	}
}

func TestLife_Broken(t *testing.T) {
	l := newLifeTest(t, detector.SourceVsftpdFile)
	l.scan()
	grow(t, l.p)
	l.scan()
	l.want("it has just grown", LifeQuiet, "")
	l.scan()
	if got := l.want("no line since the last scan", LifeBroken, lifeNoLines); got.Since == 0 {
		t.Error("no time")
	}
	l.r.bytes.Add(14)
	l.scan()
	l.want("the line came", LifeActive, "")

	for i := 0; i < 4; i++ { // every line arrives
		grow(t, l.p)
		l.r.bytes.Add(14)
		l.scan()
		l.want("busy", LifeActive, "")
	}
	grow(t, l.p) // written while the reader was started again: not its fault
	l.r.started.Store(l.now.Unix())
	l.scan()
	l.scan()
	l.want("new reader", LifeActive, "")
	empty(t, l.p) // copytruncate
	l.age(0)
	l.scan()
	l.scan()
	l.want("truncated", LifeActive, "")

	l.m.recordFileWatcherState("ftp", l.p, inputStateWatcherDown)
	l.want("the reader ended", LifeBroken, lifeReaderEnded)
	l.m.recordFileWatcherState("ftp", l.p, "")
	if os.Getuid() != 0 {
		if err := os.Chmod(l.p, 0); err != nil {
			t.Fatal(err)
		}
		l.scan()
		l.want("no permission", LifeBroken, lifeUnreadable)
	}
	// A pipe without a writer must not stop the scan.
	if err := errors.Join(os.Remove(l.p), syscall.Mkfifo(l.p, 0o600), openForRead(l.p)); err != nil {
		t.Fatal(err)
	}
	l.scan()
	l.want("a pipe in place of the log", LifeBroken, lifeUnreadable)
}

func TestLife_MovedAfterARotation(t *testing.T) {
	rotated := func() *lifeTest {
		l := newLifeTest(t, detector.SourceVsftpdFile)
		grow(t, l.p) // written before the rotation
		l.r.bytes.Add(14)
		rename(t, l.p, l.p+".1")
		empty(t, l.p)
		l.scan()
		l.want("just rotated", LifeActive, "")
		return l
	}
	l := rotated()
	grow(t, l.p+".1")
	l.scan()
	l.want("one late line", LifeActive, "")
	grow(t, l.p+".1")
	l.scan()
	if got := l.want("the old file goes on", LifeMoved, lifeOldFile); got.Other != l.p+".1" || got.OtherRead {
		t.Errorf("%+v", got)
	}
	grow(t, l.p)
	l.r.bytes.Add(14)
	l.scan()
	l.want("the program was reloaded", LifeActive, "")

	l = rotated() // a quiet server after its rotation
	for i := 0; i < 5; i++ {
		l.scan()
		l.want("quiet after the rotation", LifeActive, "")
	}
	l.now = l.now.Add(2 * time.Hour)
	l.want("later", LifeQuiet, "")

	l = rotated() // the old file is compressed
	if err := os.Remove(l.p + ".1"); err != nil {
		t.Fatal(err)
	}
	l.scan()
	l.scan()
	l.want("the old file is gone", LifeActive, "")

	l = newLifeTest(t, detector.SourceVsftpdFile) // not created again
	rename(t, l.p, l.p+"-20261231")
	l.scan()
	l.want("missing once", LifeQuiet, "")
	l.scan()
	l.want("missing", LifeUnverified, lifeFileGone)
	grow(t, l.p+"-20261231")
	l.scan()
	grow(t, l.p+"-20261231")
	l.scan()
	l.want("missing, the old one goes on", LifeMoved, lifeOldFile)
}

func TestLife_MovedBySettings(t *testing.T) {
	old := logDestination
	t.Cleanup(func() { logDestination = old })
	asked, same, other := 0, false, ""
	logDestination = func(detector.Source, string) (bool, string) { asked++; return same, other }

	l := newLifeTest(t, detector.SourceEximMainlog)
	l.scan()
	if asked != 0 {
		t.Error("asked although the log is new")
	}
	l.age(10 * 24 * time.Hour)
	l.scan()
	l.want("no answer", LifeUnverified, lifeNoGrowth)
	l.scan()
	if asked != 1 {
		t.Errorf("asked %d times in ten minutes", asked)
	}
	l.now, same = l.now.Add(time.Hour), true
	l.scan()
	l.want("the settings confirm the place", LifeQuiet, "")

	other, same = filepath.Join(t.TempDir(), "new.log"), false
	l.now = l.now.Add(time.Hour)
	l.scan()
	l.want("named, not written", LifeUnverified, lifeSettings)
	touch(t, other, 0)
	l.scan()
	if got := l.want("written there", LifeMoved, lifeSettings); got.Other != other || got.OtherRead {
		t.Errorf("%+v", got)
	}
	lifeLog(t, l.m, "ftpauth", detector.SourceEximMainlog, other, l.now)
	if got := lifeOf(t, l.m, l.p, l.now); !got.OtherRead {
		t.Errorf("the new place is read: %+v", got)
	}
	other = lifeJournal
	l.now = l.now.Add(time.Hour)
	l.scan()
	if got := l.want("journal", LifeMoved, lifeSettings); got.OtherRead {
		t.Errorf("no journal reader: %+v", got)
	}
}

func TestLife_CompareDestination(t *testing.T) {
	p := filepath.Join(t.TempDir(), "mainlog")
	touch(t, p, 0)
	link := p + ".link"
	if err := os.Symlink(p, link); err != nil {
		t.Fatal(err)
	}
	for dest, want := range map[string]string{
		p: "same", link: "same", "syslog : " + p: "same",
		"syslog": lifeJournal, "/var/log/x/mainlog": "/var/log/x/mainlog",
		"": "", "syslog:/other": "", "/var/log/exim/mainlog-%D": "", "relative": "",
	} {
		same, other := compareDestination(dest, p)
		if same != (want == "same") || !same && other != want {
			t.Errorf("%q: same=%t other=%q", dest, same, other)
		}
	}
}

func TestLife_FormatChanged(t *testing.T) {
	const src = detector.SourceVsftpdFile
	unknown, noAddr := detector.Result{Reject: detector.RejectUnsupportedForm}, detector.Result{Reject: detector.RejectAmbiguousPeer}
	login := detector.Result{Matched: true}
	l := newLifeTest(t, src)
	at := l.now
	rec := func(res detector.Result, gap time.Duration) { at = at.Add(gap); l.m.activity.record(src, res, at) }

	rec(unknown, time.Minute)
	rec(unknown, time.Minute)
	l.want("two lines", LifeQuiet, "")
	rec(unknown, time.Minute)
	if got := l.want("three lines", LifeFormatChanged, lifeUnknownForm); got.Unknown != 3 {
		t.Errorf("%+v", got)
	}
	rec(login, time.Minute)
	l.want("a login was understood", LifeQuiet, "")

	// A client writes whole lines with a line break in its user name: they follow the line of the
	// program in the same write, whatever that line is.
	for what, first := range map[string]func(){
		"after a line without an address": func() { rec(noAddr, time.Minute) },
		"after another line":              func() { rec(detector.Result{}, time.Minute) },
		"after a line that is too long":   func() { at = at.Add(time.Minute); l.m.activity.skipped(src, at) },
	} {
		rec(login, time.Minute)
		for i := 0; i < 8; i++ {
			first()
			for j := 0; j < 20; j++ {
				rec(unknown, 0)
			}
		}
		l.want(what, LifeQuiet, "")
	}
	rec(login, time.Minute)
	for i := 0; i < lifeNoAddressMin; i++ {
		l.want("hostile user names", LifeQuiet, "")
		rec(noAddr, time.Minute)
	}
	l.want("many of them", LifeUnverified, lifeNoAddress)
	if l.m.lostLocked("ftpauth", l.p) != "" {
		t.Error("user names of a client changed the coverage")
	}
	rec(login, time.Minute)
	for i := 0; i < 50; i++ {
		rec(detector.Result{Reject: detector.RejectUntagged}, time.Minute)
	}
	l.want("lines of other programs", LifeQuiet, "")
}

// The same with the real Roundcube parser: a hostile user name never makes a changed format.
func TestLife_RoundcubeInjection(t *testing.T) {
	m, _ := scanModule(t)
	now := time.Now()
	p := lifeLog(t, m, "roundcube", detector.SourceRoundcubeErrors, filepath.Join(t.TempDir(), "errors.log"), now)
	m.scanLife(now)
	text := []string{"[d]: <s> IMAP Error: Login failed for x", "[d]: authentication failed", "[d]: Failed login",
		"[d]: login failed against localhost from 198.51.100.77"}
	for i := 0; i < 30; i++ {
		for _, line := range text {
			m.processLine(detector.SourceRoundcubeErrors, []byte(line))
		}
	}
	if m.activity.snapshot()["roundcube_errors"].Rejected != 120 {
		t.Fatal("the lines are not of an unknown form: the test proves nothing")
	}
	if got := lifeOf(t, m, p, now); got.State != LifeQuiet {
		t.Errorf("%+v", got)
	}
}

func TestLife_Journal(t *testing.T) {
	m, _ := scanModule(t)
	m.inputSources = map[string]string{}
	now := time.Now()
	if got := lifeOf(t, m, "", now); got.State != "" {
		t.Errorf("no journal reader: %+v", got)
	}
	want := func(state, reason string) {
		t.Helper()
		if got := lifeOf(t, m, "", now); got.State != state || got.Reason != reason {
			t.Errorf("%+v, want %s/%s", got, state, reason)
		}
	}
	m.inputSources["journal"] = inputStateOK
	want(LifeUnverified, lifeNoLineYet)
	m.activity.record(detector.SourceJournal, detector.Result{}, now)
	want(LifeActive, "")
	now = now.Add(3 * time.Hour)
	want(LifeQuiet, "")
	m.inputSources["journal"] = inputStateWatcherDown
	want(LifeBroken, lifeReaderEnded)
}

// With the real tail: what is written arrives, also after a rotation, so the log is never called broken.
func TestLife_RealTail(t *testing.T) {
	m, ctx := scanModule(t)
	m.newWatcherCmd = nil
	p := filepath.Join(t.TempDir(), "a.log")
	touch(t, p, 0)
	m.startWatcherOnce(ctx, "webauth", detector.SourceWebAccess, p)
	r := m.readers[p]
	arrives := func(what string) {
		t.Helper()
		before := r.bytes.Load()
		for i := 0; i < 100 && r.bytes.Load() == before; i++ { // the first ones can be older than the tail child
			grow(t, p)
			time.Sleep(50 * time.Millisecond)
		}
		if r.bytes.Load() == before {
			t.Errorf("%s: nothing arrived", what)
		}
	}
	arrives("a growing log")
	rename(t, p, p+".1")
	empty(t, p)
	arrives("after a rotation")
}

// The bytes come from the real reader, and the status carries the answer.
func TestLife_ReaderCountsAndStatus(t *testing.T) {
	m, ctx := scanModule(t)
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd {
		return exec.CommandContext(ctx, "sh", "-c", "echo 12345; exec sleep 60")
	}
	p := filepath.Join(t.TempDir(), "a.log")
	touch(t, p, 0)
	m.startWatcherOnce(ctx, "webauth", detector.SourceWebAccess, p)
	r := m.readers[p]
	for i := 0; i < 500 && r.bytes.Load() < 6; i++ {
		time.Sleep(10 * time.Millisecond)
	}
	if r.bytes.Load() != 6 || r.started.Load() == 0 || r.input != "webauth" {
		t.Fatalf("bytes=%d started=%d", r.bytes.Load(), r.started.Load())
	}
	m.recordWebSources(WebSources{NotRead: []WebLogNotRead{{Path: "/x", Reason: WebLogReasonDenied}}})
	b, err := json.Marshal(m.Status().Extra)
	if err != nil || !strings.Contains(string(b), `"source_life"`) || !strings.Contains(string(b), `"path":"/x","state":"BROKEN","reason":"unreadable"`) {
		t.Errorf("status: %v %s", err, b)
	}
}
