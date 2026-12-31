// =============================================================================
// NFTBan v1.243 - Roundcube: discovery, states, one event per failure, alert-only
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_roundcubediscovery_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-14"
// meta:description="Real temp folders. Roundcube is found without a panel; every state of the status object (not_installed, source_missing, source_unreadable, source_empty, active, unsupported_format) with its input state and action; rotation, also with a real tail; the pairs of the two logs for 1.4 to 1.6, 1.7 with an old errors log, and Plesk without a session; counts without names; no ban and no score. The coverage row says the same as the object."
// meta:inventory.files="roundcubediscovery_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package loginmon

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// rcHost gives a module that looks for Roundcube only in temp folders: the install folder and
// the log folder are created when asked for.
func rcHost(t *testing.T, installed, logDir bool) (m *Module, ctx context.Context, inst, logs string) {
	t.Helper()
	oldI, oldL := roundcubeInstallPaths, roundcubeLogDirs
	t.Cleanup(func() { roundcubeInstallPaths, roundcubeLogDirs = oldI, oldL })
	d := t.TempDir()
	inst, logs = filepath.Join(d, "roundcube"), filepath.Join(d, "log")
	roundcubeInstallPaths, roundcubeLogDirs = []string{inst}, []string{logs}
	if installed {
		rcMkdir(t, inst)
	}
	if logDir {
		rcMkdir(t, logs)
	}
	m, ctx = scanModule(t)
	m.config.Enabled = true
	m.detectedServices = map[string]bool{} // no panel
	return m, ctx, inst, logs
}

func rcMkdir(t *testing.T, p string) {
	t.Helper()
	if err := os.Mkdir(p, 0o750); err != nil {
		t.Fatal(err)
	}
}

func rcStatus(t *testing.T, m *Module) *RoundcubeStatus {
	t.Helper()
	st, ok := m.Status().Extra["roundcube"].(*RoundcubeStatus)
	if !ok {
		t.Fatal("no roundcube object in the status")
	}
	if st.Enforcement != "alert_only" || st.LastChecked == 0 || st.Since == 0 || st.Sources == nil {
		t.Fatalf("incomplete object: %+v", st)
	}
	return st
}

// rcWant checks the object, the old input state and the coverage row together.
func rcWant(t *testing.T, m *Module, state, input, reason, coverage string, action bool) *RoundcubeStatus {
	t.Helper()
	st := rcStatus(t, m)
	if st.State != state || (st.Action != "") != action {
		t.Errorf("state=%s action=%q, want %s (action %v)", st.State, st.Action, state, action)
	}
	if m.inputSources["roundcube"] != input || m.inputReasons["roundcube"] != reason {
		t.Errorf("%s: input state %s %q, want %s %q", state, m.inputSources["roundcube"], m.inputReasons["roundcube"], input, reason)
	}
	if m.units == nil {
		m.units = map[string]unitState{}
	}
	if c := covOf(t, m, "roundcube"); c.Result != coverage {
		t.Errorf("%s: coverage %s %q, want %s", state, c.Result, c.Reason, coverage)
	}
	return st
}

func TestRoundcube_States(t *testing.T) {
	m, ctx, inst, logs := rcHost(t, false, false)
	if m.Status().Extra["roundcube"] != nil {
		t.Error("an answer before the first scan")
	}
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeNotInstalled, inputStateNoLogs, "no_roundcube", CoverageNotInstalled, false); st.Installed || st.Panel != "none" {
		t.Errorf("%+v", st)
	}

	// It appears later, without a restart and without a panel.
	rcMkdir(t, inst)
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeSourceMissing, inputStateWarnNoLogs, "roundcube_present_no_log", CoverageNotMonitored, true); !st.Installed || st.InstallPath != inst {
		t.Errorf("%+v", st)
	}

	rcMkdir(t, logs)
	p := filepath.Join(logs, "errors") // the Plesk name
	if err := os.WriteFile(p, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeSourceEmpty, inputStateOK, "", CoverageMonitored, false); len(st.Sources) != 1 || st.Sources[0] != (RoundcubeSource{p, "errors", true, true}) {
		t.Errorf("%+v", st)
	}
	if !m.watchedPaths[p] {
		t.Error("the empty log is not watched")
	}

	touch(t, p, 0)
	m.scanRoundcubeSources(ctx)
	rcWant(t, m, RoundcubeActive, inputStateOK, "", CoverageMonitored, false)

	// The last login line has a form that is not known; the next known one ends it.
	m.processLine(detector.SourceRoundcubeErrors, []byte("[d]: <s> IMAP Error: Login failed: new words"))
	rcWant(t, m, RoundcubeUnsupportedFormat, inputStateOK, "", CoverageNotMonitored, true)
	m.processLine(detector.SourceRoundcubeErrors, []byte("[d]: <s> IMAP Error: some other error"))
	rcWant(t, m, RoundcubeUnsupportedFormat, inputStateOK, "", CoverageNotMonitored, true)
	m.processLine(detector.SourceRoundcubeErrors, rcErrorsLine(1, "<s> ", "u@d", "192.0.2.122"))
	rcWant(t, m, RoundcubeActive, inputStateOK, "", CoverageMonitored, false)

	m.recordFileWatcherState("roundcube", p, inputStateWatcherDown)
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeSourceUnreadable, inputStateWatcherDown, "watcher_respawn", CoverageNotMonitored, true); !strings.Contains(st.Action, p) {
		t.Errorf("the action does not name the log: %q", st.Action)
	}
}

func TestRoundcube_Panel(t *testing.T) {
	for _, p := range []string{"directadmin", "plesk", "cpanel"} {
		m, ctx, _, _ := rcHost(t, true, false)
		m.detectedServices[p] = true
		m.scanRoundcubeSources(ctx)
		if st := rcStatus(t, m); st.Panel != p {
			t.Errorf("%s: panel=%s", p, st.Panel)
		}
	}
}

// A log without a known install folder proves a Roundcube in another place.
func TestRoundcube_LogProvesTheInstallation(t *testing.T) {
	m, ctx, _, logs := rcHost(t, false, true)
	m.scanRoundcubeSources(ctx)
	if st := rcStatus(t, m); st.Installed || st.State != RoundcubeNotInstalled {
		t.Errorf("an empty folder proves nothing: %+v", st)
	}
	touch(t, filepath.Join(logs, "errors.log"), 0)
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeActive, inputStateOK, "", CoverageMonitored, false); !st.Installed || st.InstallPath != filepath.Join(logs, "errors.log") {
		t.Errorf("%+v", st)
	}
}

func TestRoundcube_Unreadable(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads everything")
	}
	m, ctx, inst, logs := rcHost(t, true, true)
	p := filepath.Join(logs, "errors.log")
	touch(t, p, 0)
	if err := os.Chmod(p, 0); err != nil {
		t.Fatal(err)
	}
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeSourceUnreadable, inputStateWarnNoLogs, "roundcube_log_unreadable", CoverageNotMonitored, true); !strings.Contains(st.Action, p) || m.watchedPaths[p] {
		t.Errorf("%+v", st)
	}
	if err := os.Chmod(logs, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(logs, 0o700) }) // #nosec G302 -- temp folder of the test
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeSourceUnreadable, inputStateWarnNoLogs, "roundcube_log_unreadable", CoverageNotMonitored, true); !strings.Contains(st.Action, logs) {
		t.Errorf("%+v", st)
	}

	// Nothing may be claimed when the install folder cannot be looked at.
	roundcubeLogDirs = []string{filepath.Join(inst, "none")}
	roundcubeInstallPaths = []string{filepath.Join(logs, "roundcube")}
	m.scanRoundcubeSources(ctx)
	if st := rcWant(t, m, RoundcubeSourceUnreadable, inputStateNoLogs, "roundcube_not_checked", CoverageUnverified, true); st.Installed {
		t.Errorf("%+v", st)
	}
}

// Between a rotation and the next failure there is no log: no fault, and it stays watched.
func TestRoundcube_RotatedLogIsNotMissing(t *testing.T) {
	for _, c := range []struct{ log, copy string }{{"errors.log", "errors.log-20261229"}, {"errors", "errors.1"}, {"errors", "errors.2.gz"}} {
		m, ctx, _, logs := rcHost(t, true, true)
		rot := filepath.Join(logs, c.copy)
		touch(t, rot, 24*time.Hour)
		m.scanRoundcubeSources(ctx)
		if st := rcStatus(t, m); st.State != RoundcubeSourceEmpty || len(st.Sources) != 1 || st.Sources[0].Path != filepath.Join(logs, c.log) || !m.watchedPaths[filepath.Join(logs, c.log)] {
			t.Errorf("%s: %+v", c.copy, st)
		}
		touch(t, rot, 60*24*time.Hour)
		m.scanRoundcubeSources(ctx)
		if st := rcStatus(t, m); st.State != RoundcubeSourceMissing {
			t.Errorf("%s, 60 days old: %s", c.copy, st.State)
		}
	}
	// errors.log is another log, not a rotated copy of errors.
	m, ctx, _, logs := rcHost(t, true, true)
	touch(t, filepath.Join(logs, "errors.log"), 0)
	m.scanRoundcubeSources(ctx)
	if st := rcStatus(t, m); len(st.Sources) != 1 {
		t.Errorf("%+v", st.Sources)
	}
}

// The real reader: lines before and after a rotation, each one time.
func TestRoundcube_RealTailAcrossRotation(t *testing.T) {
	if _, err := exec.LookPath("tail"); err != nil {
		t.Skip("no tail")
	}
	m, ctx, _, logs := rcHost(t, true, true)
	m.newWatcherCmd = nil
	p := filepath.Join(logs, "errors.log")
	touch(t, p, 0)
	add := func(i int) {
		t.Helper()
		f, err := os.OpenFile(p, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		if _, err := fmt.Fprintf(f, "%s\n", rcErrorsLine(i, "<s> ", "u@d", "192.0.2.122")); err != nil {
			t.Fatal(err)
		}
	}
	failures := func() int64 {
		m.mu.RLock()
		defer m.mu.RUnlock()
		return m.roundcubeStatusLocked().Failures
	}
	wait := func(want int64) {
		t.Helper()
		for i := 0; i < 100 && failures() < want; i++ {
			time.Sleep(100 * time.Millisecond)
		}
		if got := failures(); got != want {
			t.Fatalf("failures=%d, want %d", got, want)
		}
	}
	m.scanRoundcubeSources(ctx)
	time.Sleep(time.Second) // tail starts at the end of the file
	add(1)
	wait(1)
	if err := os.Rename(p, p+"-20261230"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(1500 * time.Millisecond)
	m.scanRoundcubeSources(ctx)
	add(2)
	add(3)
	wait(3)
	time.Sleep(500 * time.Millisecond)
	wait(3)
}

func rcErrorsLine(sec int, session, user, ip string) []byte {
	return []byte(fmt.Sprintf("[30-Dec-2026 10:54:%02d +0200]: %sIMAP Error: Login failed for %s against localhost from %s. AUTHENTICATE PLAIN: Authentication failed. in /x/rcube_imap.php on line 211 (POST /roundcube/?_task=login)", sec, session, user, ip))
}

func rcLoginsLine(sec int, session, user, ip, code string) []byte {
	return []byte(fmt.Sprintf("[30-Dec-2026 10:54:%02d +0200]: %sFailed login for %s from %s in session abcdabcd (error: %s)", sec, session, user, ip, code))
}

// One failure is one event, whatever the version writes. Nothing is dropped because a file exists.
func TestRoundcube_OneEventPerFailure(t *testing.T) {
	const ip = "192.0.2.122"
	E, L := detector.SourceRoundcubeErrors, detector.SourceRoundcube
	type ev struct {
		src  detector.Source
		line []byte
	}
	for name, c := range map[string]struct {
		events []ev
		want   int64
	}{
		"1.6, both logs": {[]ev{
			{E, rcErrorsLine(1, "<a> ", "u@d", ip)}, {L, rcLoginsLine(1, "<a> ", "u@d", ip, "-1")},
			{L, rcLoginsLine(9, "<b> ", "u@d", ip, "-1")}, {E, rcErrorsLine(9, "<b> ", "u@d", ip)},
		}, 2},
		"1.6, one second apart": {[]ev{
			{L, rcLoginsLine(1, "<a> ", "u@d", ip, "-1")}, {E, rcErrorsLine(2, "<a> ", "u@d", ip)},
		}, 1},
		"1.7 with log_logins, an old errors log is there": {[]ev{
			{L, rcLoginsLine(1, "<a> ", "u@d", ip, "-1")}, {L, rcLoginsLine(2, "<b> ", "u@d", ip, "-1")}, {L, rcLoginsLine(3, "<c> ", "u@d", ip, "-1")},
		}, 3},
		"1.7 without log_logins": {[]ev{
			{E, rcErrorsLine(1, "<a> ", "u@d", ip)}, {E, rcErrorsLine(1, "<a> ", "u@d", ip)},
		}, 2},
		"Plesk, no session, both logs": {[]ev{
			{E, rcErrorsLine(1, "", "u@d", ip)}, {E, rcErrorsLine(2, "", "u@d", ip)}, {L, rcLoginsLine(1, "", "u@d", ip, "-1")}, {L, rcLoginsLine(2, "", "u@d", ip, "-1")},
		}, 2},
		"other session":  {[]ev{{E, rcErrorsLine(1, "<a> ", "u@d", ip)}, {L, rcLoginsLine(1, "<b> ", "u@d", ip, "-1")}}, 2},
		"other address":  {[]ev{{E, rcErrorsLine(1, "", "u@d", ip)}, {L, rcLoginsLine(1, "", "u@d", "192.0.2.9", "-1")}}, 2},
		"other user":     {[]ev{{E, rcErrorsLine(1, "", "u@d", ip)}, {L, rcLoginsLine(1, "", "v@d", ip, "-1")}}, 2},
		"later":          {[]ev{{E, rcErrorsLine(1, "", "u@d", ip)}, {L, rcLoginsLine(20, "", "u@d", ip, "-1")}}, 2},
		"no mail server": {[]ev{{L, rcLoginsLine(1, "<a> ", "u@d", ip, "-2")}}, 0},
		"ipv6, both logs": {[]ev{
			{E, rcErrorsLine(1, "<a> ", "u@d", "2001:db8::7")}, {L, rcLoginsLine(1, "<a> ", "u@d", "2001:db8::7", "-1")},
		}, 1},
	} {
		m, ctx, _, logs := rcHost(t, true, true)
		touch(t, filepath.Join(logs, "errors.log"), 0)
		touch(t, filepath.Join(logs, "userlogins.log"), 0)
		m.scanRoundcubeSources(ctx)
		for _, e := range c.events {
			m.processLine(e.src, e.line)
		}
		if st := rcStatus(t, m); st.Failures != c.want || len(st.Sources) != 2 {
			t.Errorf("%s: failures=%d, want %d (%+v)", name, st.Failures, c.want, st.Sources)
		}
	}
}

func TestRoundcube_PendingIsBounded(t *testing.T) {
	m, _, _, _ := rcHost(t, true, true)
	for i := 0; i < roundcubeMaxPending+50; i++ {
		m.processLine(detector.SourceRoundcubeErrors, rcErrorsLine(1, "", fmt.Sprintf("u%d", i), "192.0.2.122"))
	}
	if n := len(m.roundcubeEvents.pending); n != roundcubeMaxPending {
		t.Errorf("pending=%d, limit %d", n, roundcubeMaxPending)
	}
	v := detector.Verdict{IP: netip.MustParseAddr("192.0.2.1"), User: "x"}
	m.roundcubeEvents.isCopy(detector.SourceRoundcube, nil, v, time.Now().Add(2*roundcubePendingKeep))
	if n := len(m.roundcubeEvents.pending); n != 1 {
		t.Errorf("old events are kept: %d", n)
	}
}

// Counts for the administrator; no user name in the answer; alerts, no ban, no score.
func TestRoundcube_CountsAndAlertOnly(t *testing.T) {
	m, ctx, _, _ := rcHost(t, true, true)
	alerts, bans := make(chan eventbus.Event, 64), make(chan eventbus.Event, 64)
	m.bus.Subscribe(eventbus.EventLoginAlert, func(e eventbus.Event) { alerts <- e })
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) { bans <- e })
	m.scanRoundcubeSources(ctx)
	for i := 0; i < 12; i++ {
		m.processLine(detector.SourceRoundcubeErrors, rcErrorsLine(i, "", []string{"secretname@d", "SecretName@d", "other@d"}[i%3], "192.0.2.122"))
	}
	time.Sleep(400 * time.Millisecond)
	if len(alerts) != 12 || len(bans) != 0 {
		t.Errorf("alerts=%d (want 12) bans=%d (want 0)", len(alerts), len(bans))
	}
	if st, ok := m.scorer.GetIPState(netip.MustParseAddr("192.0.2.122")); ok && st.Score != 0 {
		t.Errorf("score=%d", st.Score)
	}
	st := rcStatus(t, m)
	if st.Failures != 12 || st.Accounts != 2 || st.LastFailure == 0 {
		t.Errorf("%+v", st)
	}
	b, err := json.Marshal(st)
	if err != nil || strings.Contains(strings.ToLower(string(b)), "secretname") {
		t.Errorf("a user name is shown: %s %v", b, err)
	}
	for _, k := range []string{"installed", "install_path", "panel", "state", "sources", "last_checked", "failures", "accounts", "since", "last_failure", "enforcement", "action"} {
		if !strings.Contains(string(b), `"`+k+`":`) {
			t.Errorf("field %s is missing: %s", k, b)
		}
	}
}
