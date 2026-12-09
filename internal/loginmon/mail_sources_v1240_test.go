// =============================================================================
// NFTBan v1.240 - LoginMon mail sources: running state, Dovecot source, re-scan
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_mail_sources_v1240_test"
// meta:type="test"
// meta:version="1.240.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.240 mail coverage (owner GO 2026-12-05, design V1240_MAIL_COVERAGE_DESIGN rows 1-3, 5-11, §7). Drives the REAL scanMailSources / runCleanup / processJournalEntry / processLine with systemctl and doveconf replaced by in-memory stubs. Asserts: Dovecot's log settings decide the source (syslog+mail/auth/authpriv = journal; dedicated file = file watcher with source dovecot_file; shared syslog file, /dev/stderr, another facility, unreadable file = NOT_READ with the reason; doveconf failure = journal default + config_unreadable) and the scoring source (PAM-only exactly when the summary is not readable); running/stopped/unknown are reported separately from the source; a Dovecot that appears after Start is picked up by the runCleanup re-scan without a restart and a watched path is never watched twice; Sendmail is named only for a running sendmail.service whose /usr/sbin/sendmail resolves to Sendmail itself; module path from score 0 (owner 2026-12-09: mail logins get 5 attempts before the first ban): dedicated file 1/2/3/4/5 failures = 9/18/27/36/45 + one ban at the 5th, PAM journal lines 0 points meanwhile; /dev/stderr case: PAM lines 9 each, ban at the 5th. In-memory unit test, documentation-range addresses (RFC 5737), temp files only, no traffic, no firewall change: the ban is the module's EventBan on an in-process bus."
// meta:inventory.files="internal/loginmon/mailsources.go,internal/loginmon/module.go"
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
	"errors"
	"fmt"
	"io/fs"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// mailStub replaces systemctl and doveconf for one test (concurrency-safe: runCleanup reads it).
type mailStub struct {
	mu     sync.Mutex
	units  map[string]string // unit -> running|stopped|unknown; absent = not installed
	cfg    dovecotLogConfig
	cfgErr error
	pfFile string
}

func (s *mailStub) set(f func(*mailStub)) { s.mu.Lock(); f(s); s.mu.Unlock() }

func installMailStub(t *testing.T) *mailStub {
	t.Helper()
	s := &mailStub{units: map[string]string{}, cfg: dovecotLogConfig{LogPath: "syslog", SyslogFacility: "mail"}}
	oldProbe, oldCfg, oldPf, oldSm, oldIv := mailUnitProbe, dovecotConfigQuery, postfixMaillogQuery, sendmailBinary, mailRescanInterval
	mailUnitProbe = func(name string) (bool, string) {
		s.mu.Lock()
		defer s.mu.Unlock()
		r, ok := s.units[name]
		return ok, r
	}
	dovecotConfigQuery = func() (dovecotLogConfig, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		return s.cfg, s.cfgErr
	}
	postfixMaillogQuery = func() (string, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		return s.pfFile, nil
	}
	sendmailBinary = filepath.Join(t.TempDir(), "no-sendmail")
	t.Cleanup(func() {
		mailUnitProbe, dovecotConfigQuery, postfixMaillogQuery, sendmailBinary, mailRescanInterval = oldProbe, oldCfg, oldPf, oldSm, oldIv
	})
	return s
}

func mailSource(m *Module, svc string) (MailSource, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	s, ok := m.mailSources[svc]
	return s, ok
}

func watched(m *Module, p string) bool {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.watchedPaths[p]
}

func cancelledCtx() context.Context {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	return ctx
}

func TestDecideDovecotSource_FromDovecotSettings(t *testing.T) {
	dir := t.TempDir()
	own := filepath.Join(dir, "dovecot.log")
	if err := os.WriteFile(own, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	openOK := openForRead
	denied := func(string) error { return fs.ErrPermission }
	cases := []struct {
		name    string
		c       dovecotLogConfig
		err     error
		open    func(string) error
		want    MailSource
		pamOnly bool
	}{
		{"row1 syslog mail", dovecotLogConfig{"syslog", "", "mail"}, nil, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive}, false},
		{"row1 syslog authpriv", dovecotLogConfig{"syslog", "", "authpriv"}, nil, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive}, false},
		{"row1 empty settings = default", dovecotLogConfig{}, nil, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive}, false},
		{"row2 log_path dedicated file", dovecotLogConfig{own, "", "mail"}, nil, openOK, MailSource{Source: MailSourceFile, State: MailStateActive, File: own}, false},
		{"row2 info_log_path wins", dovecotLogConfig{"syslog", own, "mail"}, nil, openOK, MailSource{Source: MailSourceFile, State: MailStateActive, File: own}, false},
		{"row2 file not created yet", dovecotLogConfig{filepath.Join(dir, "later.log"), "", ""}, nil, openOK, MailSource{Source: MailSourceFile, State: MailStateMissing, Reason: MailReasonNotCreated, File: filepath.Join(dir, "later.log")}, true},
		{"row2 file unreadable", dovecotLogConfig{own, "", ""}, nil, denied, MailSource{State: MailStateNotRead, Reason: MailReasonUnreadable, File: own}, true},
		{"row3 shared syslog file", dovecotLogConfig{"/var/log/maillog", "", "mail"}, nil, openOK, MailSource{State: MailStateNotRead, Reason: MailReasonSharedFile, File: "/var/log/maillog"}, true},
		{"row4 /dev/stderr", dovecotLogConfig{"/dev/stderr", "", "mail"}, nil, openOK, MailSource{State: MailStateNotRead, Reason: MailReasonStderr, File: "/dev/stderr"}, true},
		{"row4 facility local0", dovecotLogConfig{"syslog", "", "local0"}, nil, openOK, MailSource{State: MailStateNotRead, Reason: MailReasonFacility, File: "syslog_facility=local0"}, true},
		// Lead decision 2026-12-06: settings unknown -> PAM scores (and the summary is 0).
		{"doveconf failed", dovecotLogConfig{}, errors.New("doveconf: exit 89"), openOK, MailSource{Source: MailSourceJournal, State: MailStateActive, Reason: MailReasonConfigFailed + ":failed"}, true},
		// v1.240 mail2: the reason names how doveconf failed.
		{"doveconf timed out", dovecotLogConfig{}, &doveconfError{kind: doveconfFailTimeout, err: errors.New("signal: killed")}, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive, Reason: "config_unreadable:timeout"}, true},
		{"doveconf denied", dovecotLogConfig{}, &doveconfError{kind: doveconfFailDenied, err: errors.New("exit status 89")}, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive, Reason: "config_unreadable:denied"}, true},
		{"doveconf exit 75", dovecotLogConfig{}, &doveconfError{kind: "exit_75", err: errors.New("exit status 75")}, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive, Reason: "config_unreadable:exit_75"}, true},
		{"doveconf not found", dovecotLogConfig{}, &doveconfError{kind: doveconfFailNotFound, err: errors.New("not found")}, openOK, MailSource{Source: MailSourceJournal, State: MailStateActive, Reason: "config_unreadable:not_found"}, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, mode := decideDovecotSource(c.c, c.err, c.open)
			pamOnly := mode != detector.DovecotScoreSummary
			if got != c.want || pamOnly != c.pamOnly {
				t.Fatalf("got %+v mode=%v, want %+v pamScores=%v", got, mode, c.want, c.pamOnly)
			}
			wantUnknown := c.err != nil
			if (mode == detector.DovecotScorePamNotSummary) != wantUnknown {
				t.Fatalf("mode=%v: settings-unknown mode must be used exactly when doveconf failed", mode)
			}
		})
	}
}

func TestUnitRunningState(t *testing.T) {
	for in, want := range map[string]string{"active": MailRunning, "reloading": MailRunning, "inactive": MailStopped,
		"failed": MailStopped, "activating": MailUnknown, "": MailUnknown} {
		if got := unitRunningState(in); got != want {
			t.Fatalf("%q -> %q, want %q", in, got, want)
		}
	}
}

// RC 2026-12-05: the probe reads manager-level `systemctl list-units` output (per-unit
// `show` is refused for nftband_t by systemd's SELinux check).
func TestParseListUnits(t *testing.T) {
	out := "dovecot.service loaded active running Dovecot IMAP/POP3 email server\n" +
		"● postfix.service loaded failed failed Postfix Mail Transport Agent\n" +
		"exim.service not-found inactive dead exim.service\n"
	for _, c := range []struct{ unit, load, active string }{
		{"dovecot.service", "loaded", "active"},
		{"postfix.service", "loaded", "failed"},
		{"exim.service", "not-found", "inactive"},
	} {
		l, a, ok := parseListUnits(out, c.unit)
		if !ok || l != c.load || a != c.active {
			t.Fatalf("%s: %q %q %v", c.unit, l, a, ok)
		}
	}
	if _, _, ok := parseListUnits(out, "sendmail.service"); ok {
		t.Fatal("absent unit found")
	}
	if _, _, ok := parseListUnits(out, "dovecot"); ok {
		t.Fatal("partial name matched")
	}
}

func TestIsRealSendmail(t *testing.T) {
	dir := t.TempDir()
	mk := func(target string) string {
		tp := filepath.Join(dir, target)
		_ = os.MkdirAll(filepath.Dir(tp), 0o755)
		if err := os.WriteFile(tp, nil, 0o755); err != nil {
			t.Fatal(err)
		}
		l := filepath.Join(dir, "link-"+filepath.Base(filepath.Dir(tp))+"-"+filepath.Base(tp))
		if err := os.Symlink(tp, l); err != nil {
			t.Fatal(err)
		}
		return l
	}
	for target, want := range map[string]bool{
		"sbin/sendmail.sendmail": true,  // EL alternatives, Sendmail
		"sm.bin/sendmail":        true,  // Debian sendmail-bin
		"sbin/sendmail.postfix":  false, // EL alternatives, Postfix
		"sbin/exim4":             false, // Debian Exim
		"sbin/exim":              false, // DirectAdmin Exim
	} {
		if got := isRealSendmail(mk(target)); got != want {
			t.Fatalf("%s: %v, want %v", target, got, want)
		}
	}
	plain := filepath.Join(dir, "sendmail") // Debian Postfix ships a regular file
	_ = os.WriteFile(plain, nil, 0o755)
	if isRealSendmail(plain) || isRealSendmail(filepath.Join(dir, "absent")) {
		t.Fatal("a regular sendmail file or a missing path counted as Sendmail")
	}
}

// Row 2 at module level: a dedicated Dovecot file gets a watcher, the summary in it scores
// 9 per failure (ban at the 5th), and the PAM line in the journal adds 0 points meanwhile.
func TestScanMailSources_DedicatedFile_CountsOnceAndBans(t *testing.T) {
	st := installMailStub(t)
	own := filepath.Join(t.TempDir(), "dovecot.log")
	if err := os.WriteFile(own, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	st.set(func(s *mailStub) {
		s.units["dovecot"] = MailRunning
		s.cfg = dovecotLogConfig{LogPath: own, SyslogFacility: "mail"}
	})
	m, bl := attrModule(t)
	m.scanMailSources(cancelledCtx())

	got, ok := mailSource(m, "dovecot")
	if !ok || got != (MailSource{Source: MailSourceFile, File: own, State: MailStateActive, Running: MailRunning}) {
		t.Fatalf("dovecot source %+v, want the dedicated file, running", got)
	}
	if !watched(m, own) {
		t.Fatal("no file watcher for the dedicated Dovecot file")
	}
	const ip = "203.0.113.41"
	pamTrust := map[string]string{"_UID": "0", "_EXE": "/usr/libexec/dovecot/auth", "_SYSTEMD_UNIT": "dovecot.service"}
	pam := "pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u1 rhost=" + ip + "  user=u1"
	sum := "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts in 2 secs): user=<u1>, method=PLAIN, rip=" + ip + ", lip=192.0.2.1, session=<x>"
	score := func() int32 { s, _ := m.scorer.GetIPState(netip.MustParseAddr(ip)); return s.Score }
	for i, want := range []int32{9, 18, 27, 36, 45} {
		feedJournal(m, jentry(t, "auth", pam, pamTrust))
		if score() != want-9 {
			t.Fatalf("failure %d: the PAM line changed the score to %d (want %d)", i+1, score(), want-9)
		}
		feedFile(m, detector.SourceDovecotFile, sum)
		if score() != want {
			t.Fatalf("failure %d: score %d, want %d", i+1, score(), want)
		}
		if i < 4 {
			time.Sleep(20 * time.Millisecond)
			if bl.count(ip) != 0 {
				t.Fatalf("banned after %d failures", i+1)
			}
		}
	}
	if waitBan(bl, ip, 2*time.Second) != 1 {
		t.Fatalf("5 failures did not ban %s exactly once (bans=%d)", ip, bl.count(ip))
	}
}

// Row 4 (/dev/stderr, facility 3 not read): the PAM line is the only source and counts once.
func TestScanMailSources_Stderr_PamOnlyCountsOnce(t *testing.T) {
	st := installMailStub(t)
	st.set(func(s *mailStub) {
		s.units["dovecot"] = MailRunning
		s.cfg = dovecotLogConfig{LogPath: "/dev/stderr", SyslogFacility: "mail"}
	})
	m, bl := attrModule(t)
	m.scanMailSources(cancelledCtx())
	got, _ := mailSource(m, "dovecot")
	if got.State != MailStateNotRead || got.Reason != MailReasonStderr || got.Running != MailRunning {
		t.Fatalf("stderr source %+v, want NOT_READ/stderr/running", got)
	}
	const ip = "203.0.113.42"
	pamTrust := map[string]string{"_UID": "0", "_EXE": "/usr/libexec/dovecot/auth", "_SYSTEMD_UNIT": "dovecot.service"}
	pam := "pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u1 rhost=" + ip + "  user=u1"
	for i, want := range []int32{9, 18, 27, 36, 45} {
		feedJournal(m, jentry(t, "auth", pam, pamTrust))
		s, _ := m.scorer.GetIPState(netip.MustParseAddr(ip))
		if s.Score != want {
			t.Fatalf("PAM failure %d: score %d, want %d", i+1, s.Score, want)
		}
		if i < 4 {
			time.Sleep(20 * time.Millisecond)
			if bl.count(ip) != 0 {
				t.Fatalf("banned after %d PAM failures", i+1)
			}
		}
	}
	if waitBan(bl, ip, 2*time.Second) != 1 {
		t.Fatalf("5 PAM failures did not ban %s exactly once", ip)
	}
	// Dovecot back on syslog: the next scan switches the PAM line back to 0 points.
	st.set(func(s *mailStub) { s.cfg = dovecotLogConfig{LogPath: "syslog", SyslogFacility: "mail"} })
	m.scanMailSources(cancelledCtx())
	if r := m.registry.DetectFrom(detector.SourceJournal, []byte("auth: "+pam)); r.Verdict.ScoreDelta != 0 {
		t.Fatalf("after the switch to syslog the PAM line scores %d, want 0", r.Verdict.ScoreDelta)
	}
}

// Lead decision 2026-12-06 (owner §7): Dovecot settings cannot be read (doveconf denied
// under SELinux on EL Enforcing) -> nftband does not know it reads Dovecot's summary, so the
// PAM line counts each failure (+9, owner 2026-12-09; was +15) and the summary is a 0-point
// detection. Owner table from score 0: 5 connections x 1 failure = 9 / 18 / 27 / 36 (no ban) /
// 45 ban; 1 connection x 5 = ban at the 5th PAM line. v1.240 mail3: the first verified summary switches scoring to the summary
// and adds nothing for the attempt PAM already counted (dovecot_summary_transition_v1240_test).
func TestScanMailSources_SettingsUnknown_PamCountsOnce(t *testing.T) {
	st := installMailStub(t)
	st.set(func(s *mailStub) {
		s.units["dovecot"] = MailRunning
		s.cfgErr = errors.New("doveconf -h log_path: exit status 89")
	})
	m, bl := attrModule(t)
	m.scanMailSources(cancelledCtx())
	got, _ := mailSource(m, "dovecot")
	if got.Reason != MailReasonConfigFailed+":failed" || got.Source != MailSourceJournal {
		t.Fatalf("dovecot %+v, want journal + config_unreadable:failed", got)
	}
	pamTrust := map[string]string{"_UID": "0", "_EXE": "/usr/libexec/dovecot/auth", "_SYSTEMD_UNIT": "dovecot.service"}
	pam := func(ip string) string {
		return jentry(t, "auth", "pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u1 rhost="+ip+"  user=u1", pamTrust)
	}
	sum := func(ip string, n int) string {
		return jentry(t, "dovecot", "imap-login: Disconnected: Aborted login by logging out (auth failed, "+string(rune('0'+n))+" attempts in 3 secs): user=<u1>, rip="+ip+", lip=192.0.2.1, session=<x>", trustDovecot)
	}
	score := func(ip string) int32 { s, _ := m.scorer.GetIPState(netip.MustParseAddr(ip)); return s.Score }

	const a = "203.0.113.51" // 5 connections x 1 wrong password
	for i, want := range []int32{9, 18, 27, 36, 45} {
		feedJournal(m, pam(a))
		feedJournal(m, sum(a, 1))
		if score(a) != want {
			t.Fatalf("connection %d: score %d, want %d", i+1, score(a), want)
		}
		if i < 4 {
			time.Sleep(20 * time.Millisecond)
			if bl.count(a) != 0 {
				t.Fatalf("banned after %d failures", i+1)
			}
		}
	}
	if waitBan(bl, a, 2*time.Second) != 1 {
		t.Fatalf("5 failures did not ban %s exactly once", a)
	}

	const b = "203.0.113.52" // 1 connection x 5 wrong passwords
	for i := 0; i < 5; i++ {
		feedJournal(m, pam(b))
	}
	feedJournal(m, sum(b, 5))
	if score(b) != 45 || waitBan(bl, b, 2*time.Second) != 1 {
		t.Fatalf("1 connection x 5: score %d bans %d, want 45 and one ban", score(b), bl.count(b))
	}
}

// Rows 7/8: running state is reported separately from the source.
func TestScanMailSources_RunningStoppedUnknown(t *testing.T) {
	for _, run := range []string{MailRunning, MailStopped, MailUnknown} {
		st := installMailStub(t)
		st.set(func(s *mailStub) { s.units["dovecot"] = run })
		m := newTestModule()
		m.scanMailSources(cancelledCtx())
		got, ok := mailSource(m, "dovecot")
		if !ok || got.Running != run || got.Source != MailSourceJournal || got.State != MailStateActive {
			t.Fatalf("%s: %+v", run, got)
		}
	}
	// Not installed: no entry, and nothing named.
	installMailStub(t)
	m := newTestModule()
	m.scanMailSources(cancelledCtx())
	if _, ok := mailSource(m, "dovecot"); ok {
		t.Fatal("a Dovecot that is not installed is reported")
	}
}

// Row 9: Dovecot installed and started after nftband is picked up by the runCleanup
// re-scan, with its dedicated file watched once, without a restart.
func TestRunCleanup_RescanPicksUpLateDovecot(t *testing.T) {
	st := installMailStub(t)
	mailRescanInterval = 10 * time.Millisecond
	own := filepath.Join(t.TempDir(), "dovecot.log")
	if err := os.WriteFile(own, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	m := newTestModule()
	ctx, cancel := context.WithCancel(context.Background())
	m.startFileWatchers(cancelledCtx()) // Start-time scan: no Dovecot yet
	if _, ok := mailSource(m, "dovecot"); ok {
		t.Fatal("dovecot reported before it exists")
	}
	done := make(chan struct{})
	go func() { m.runCleanup(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	st.set(func(s *mailStub) {
		s.units["dovecot"] = MailRunning
		s.cfg = dovecotLogConfig{LogPath: own}
	})
	deadline := time.Now().Add(2 * time.Second)
	for {
		if got, ok := mailSource(m, "dovecot"); ok && got.State == MailStateActive && got.File == own && got.Running == MailRunning {
			break
		}
		if time.Now().After(deadline) {
			got, _ := mailSource(m, "dovecot")
			t.Fatalf("re-scan did not pick up the late Dovecot: %+v", got)
		}
		time.Sleep(5 * time.Millisecond)
	}
	if !watched(m, own) {
		t.Fatal("late Dovecot file has no watcher")
	}
	m.mu.RLock()
	n := len(m.watchedPaths)
	m.mu.RUnlock()
	time.Sleep(50 * time.Millisecond) // several more re-scans
	m.mu.RLock()
	n2 := len(m.watchedPaths)
	m.mu.RUnlock()
	if n2 != n {
		t.Fatalf("re-scans added watchers: %d -> %d", n, n2)
	}
	// Stopping Dovecot is seen on the next scan too.
	st.set(func(s *mailStub) { s.units["dovecot"] = MailStopped })
	deadline = time.Now().Add(2 * time.Second)
	for {
		if got, _ := mailSource(m, "dovecot"); got.Running == MailStopped {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("re-scan did not see Dovecot stop")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// Row 10: Sendmail only when sendmail.service runs AND /usr/sbin/sendmail is Sendmail.
func TestScanMailSources_SendmailOnlyWhenRealAndRunning(t *testing.T) {
	dir := t.TempDir()
	link := func(target string) string {
		tp := filepath.Join(dir, target)
		_ = os.WriteFile(tp, nil, 0o755)
		l := filepath.Join(dir, "sendmail-"+target)
		_ = os.Symlink(tp, l)
		return l
	}
	smReal, compat := link("sendmail.sendmail"), link("sendmail.postfix")
	for _, c := range []struct {
		bin, state string
		want       bool
	}{
		{smReal, MailRunning, true},
		{smReal, MailStopped, false},
		{compat, MailRunning, false},
		{smReal, "", false}, // no sendmail.service
	} {
		st := installMailStub(t)
		sendmailBinary = c.bin
		if c.state != "" {
			st.set(func(s *mailStub) { s.units["sendmail"] = c.state })
		}
		m := newTestModule()
		m.scanMailSources(cancelledCtx())
		got, ok := mailSource(m, "sendmail")
		if ok != c.want || (ok && (got.State != MailStateNotMonitored || got.Running != MailRunning)) {
			t.Fatalf("bin=%s state=%q: entry=%v %+v, want %v", filepath.Base(c.bin), c.state, ok, got, c.want)
		}
	}
}

// Row 5: Postfix with its own postlog file keeps its file source and gains a running state.
func TestScanMailSources_PostfixOwnFileRunning(t *testing.T) {
	st := installMailStub(t)
	pf := filepath.Join(t.TempDir(), "postfix.log")
	_ = os.WriteFile(pf, nil, 0o600)
	st.set(func(s *mailStub) { s.units["postfix"] = MailRunning; s.pfFile = pf })
	m := newTestModule()
	m.scanMailSources(cancelledCtx())
	got, _ := mailSource(m, "postfix")
	if got != (MailSource{Source: MailSourceFile, File: pf, State: MailStateActive, Running: MailRunning}) || !watched(m, pf) {
		t.Fatalf("postfix %+v watched=%v", got, watched(m, pf))
	}
}

// v1.240 mail2 (lead 2026-12-06): how doveconf failed is classified from the real process
// result: the context deadline (timeout), doveconf's own "Permission denied" (denied), any
// other exit code (exit_<N>). Runs sh/sleep only; no Dovecot, no privileges.
func TestClassifyDoveconfFailure(t *testing.T) {
	// timeout: the call's context expired and the process was killed.
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	err := exec.CommandContext(ctx, "sleep", "5").Run()
	if got := classifyDoveconfFailure(ctx.Err(), err, nil); got != doveconfFailTimeout {
		t.Fatalf("killed by the deadline -> %q, want timeout (err=%v)", got, err)
	}
	// exit code, and denied from doveconf's own stderr (EL Enforcing: exit 89 + EACCES).
	err = exec.Command("sh", "-c", "exit 89").Run()
	if got := classifyDoveconfFailure(nil, err, nil); got != "exit_89" {
		t.Fatalf("exit 89 -> %q, want exit_89", got)
	}
	stderr := []byte("doveconf: Fatal: Error in configuration file /etc/dovecot/dovecot.conf: open(/etc/dovecot/dovecot.conf) failed: Permission denied")
	if got := classifyDoveconfFailure(nil, err, stderr); got != doveconfFailDenied {
		t.Fatalf("Permission denied on stderr -> %q, want denied", got)
	}
	if got := classifyDoveconfFailure(nil, errors.New("other"), nil); got != doveconfFailOther {
		t.Fatalf("unknown error -> %q, want failed", got)
	}
	// The reason field carries the kind; a plain error is "failed".
	if r := doveconfFailureReason(&doveconfError{kind: doveconfFailTimeout, err: errors.New("x")}); r != "config_unreadable:timeout" {
		t.Fatalf("reason %q", r)
	}
	if r := doveconfFailureReason(fmt.Errorf("wrapped: %w", &doveconfError{kind: "exit_89", err: errors.New("x")})); r != "config_unreadable:exit_89" {
		t.Fatalf("wrapped reason %q", r)
	}
	if r := doveconfFailureReason(errors.New("x")); r != "config_unreadable:failed" {
		t.Fatalf("plain error reason %q", r)
	}
}
