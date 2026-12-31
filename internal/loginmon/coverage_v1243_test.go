// =============================================================================
// NFTBan v1.243 - Tests: the table of watched login services
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Each result of the table comes from facts, and what was not checked is never shown as watched.
//
// meta:name="loginmon_coverage_v1243_test"
// meta:type="test"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="A fake systemd answer and a fake stat give installed, running, stopped and missing services, a service installed later, no answer of systemd and a path that cannot be looked at. Web logs over the limit give PARTIAL with the numbers; a dead watcher, a dead journal and a failed self-test never give MONITORED; a log that grows without a line is not watched. The baseline: written only on change, a loss is named after two scans with day, reason and version and survives a restart; no file, a damaged file, a stopped or removed service, a restart and a hostile line are no loss; an installed service without a detector is NOT_SUPPORTED and counts against COMPLETE."
//
// meta:inventory.files="coverage_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
	"github.com/itcmsgr/nftban/pkg/version"
)

func covModule(t *testing.T, units map[string]unitState, ok bool, paths ...string) *Module {
	t.Helper()
	oldQ, oldS := coverageUnitQuery, coverageStat
	t.Cleanup(func() { coverageUnitQuery, coverageStat = oldQ, oldS })
	coverageUnitQuery = func([]string) (map[string]unitState, bool) { return units, ok }
	coverageStat = func(p string) (os.FileInfo, error) {
		for _, x := range paths {
			if x == p {
				return nil, nil
			}
		}
		return nil, fs.ErrNotExist
	}
	m := newTestModule()
	t.Cleanup(func() { m.bus.Close() })
	m.config.ActionMode = ActionModeBan
	m.detectedServices = map[string]bool{}
	m.inputSources = map[string]string{"journal": inputStateOK}
	return m
}

func covOf(t *testing.T, m *Module, id string) ServiceCoverage {
	t.Helper()
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, s := range m.coverageReportLocked().Services {
		if s.ID == id {
			return s
		}
	}
	t.Fatalf("no row %s", id)
	return ServiceCoverage{}
}

func overall(m *Module) *CoverageReport {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.coverageReportLocked()
}

func TestCoverage_NothingBeforeTheFirstScan(t *testing.T) {
	m := covModule(t, nil, true)
	if overall(m) != nil {
		t.Fatal("a report without a scan")
	}
}

func TestCoverage_JournalServices(t *testing.T) {
	m := covModule(t, map[string]unitState{"sshd": {covYes, covYes}, "vsftpd": {covYes, covNo}}, true)
	m.scanUnits()
	c := covOf(t, m, "ssh")
	if c.Result != CoverageMonitored || c.ParserVerified != covYes || c.Operational != covUnverified || c.Enforcement != covYes {
		t.Errorf("ssh: %+v", c)
	}
	if r := covOf(t, m, "vsftpd").Result; r != CoverageStopped {
		t.Errorf("a stopped service: %s", r)
	}
	if r := covOf(t, m, "exim").Result; r != CoverageNotInstalled {
		t.Errorf("a missing service: %s", r)
	}
	if o := overall(m); o.Relevant < 1 || o.Monitored != 1 {
		t.Errorf("overall: %+v", o)
	}
	m.inputSources["journal"] = inputStateWatcherDown
	if c = covOf(t, m, "ssh"); c.Result != CoverageNotMonitored || c.Reason == "" {
		t.Errorf("a dead journal watcher shows %s", c.Result)
	}
	delete(m.inputSources, "journal")
	if c = covOf(t, m, "ssh"); c.Result != CoverageUnverified {
		t.Errorf("no journal state shows %s", c.Result)
	}
}

func TestCoverage_AlertMode(t *testing.T) {
	m := covModule(t, map[string]unitState{"ssh": {covYes, covYes}}, true)
	m.config.ActionMode = ActionModeAlert
	m.scanUnits()
	if c := covOf(t, m, "ssh"); c.AlertOnly != covYes || c.Enforcement != covNo {
		t.Errorf("alert mode: %+v", c)
	}
}

func TestCoverage_SystemdDoesNotAnswer(t *testing.T) {
	m := covModule(t, nil, false)
	m.scanUnits()
	c := covOf(t, m, "ssh")
	if c.Installed != covUnverified || c.Running != covUnverified {
		t.Errorf("no answer must be unverified: %+v", c)
	}
	if o := overall(m); o.Overall == "COMPLETE" {
		t.Errorf("overall COMPLETE without an answer of systemd: %+v", o)
	}
}

func TestCoverage_PathCannotBeLookedAt(t *testing.T) {
	m := covModule(t, nil, true)
	coverageStat = func(string) (os.FileInfo, error) { return nil, fs.ErrPermission }
	m.scanUnits()
	if c := covOf(t, m, "phpmyadmin"); c.Installed != covUnverified {
		t.Errorf("permission denied is not 'not installed': %+v", c)
	}
}

func TestCoverage_NotSupportedIsNamed(t *testing.T) {
	m := covModule(t, map[string]unitState{"ssh": {covYes, covYes}, "mariadb": {covYes, covYes}}, true, "/var/www/html/phpMyAdmin")
	m.scanUnits()
	for _, id := range []string{"mysql", "phpmyadmin"} {
		if c := covOf(t, m, id); c.Result != CoverageNotSupported || c.Supported != covNo || c.Enforcement != covNo {
			t.Errorf("%s: %+v", id, c)
		}
	}
	if o := overall(m); o.Overall != "PARTIAL" || o.NotSupported != 2 {
		t.Errorf("overall: %+v", o)
	}
	if c := covOf(t, m, "joomla"); c.Result != CoverageNotSupported || c.Installed != covUnverified {
		t.Errorf("joomla: %+v", c)
	}
}

func TestCoverage_WebLimitAndWatchers(t *testing.T) {
	m := covModule(t, map[string]unitState{"nginx": {covYes, covYes}}, true)
	m.scanUnits()
	if !m.detectedServices["nginx"] {
		t.Error("a service installed later is not made known")
	}
	m.webSources = &WebSources{Read: []string{"/a", "/b"}, OverLimit: 26, Limit: 64}
	if c := covOf(t, m, "http-auth"); c.Result != CoveragePartial || c.Reason != "2 of 28 logs read" {
		t.Errorf("over the limit: %+v", c)
	}
	m.webSources = &WebSources{Read: []string{"/a", "/b"}, Limit: 64}
	if c := covOf(t, m, "http-auth"); c.Result != CoverageMonitored {
		t.Errorf("all read: %+v", c)
	}
	m.recordFileWatcherState("webauth", "/a", inputStateWatcherDown)
	if c := covOf(t, m, "http-auth"); c.Result != CoveragePartial || c.Reason != "1 of 2 logs read" {
		t.Errorf("one watcher down: %+v", c)
	}
	m.webSources = &WebSources{}
	if c := covOf(t, m, "wordpress"); c.Result == CoverageMonitored {
		t.Errorf("no web log: %+v", c)
	}
}

// A panel that keeps its site logs elsewhere is never fully watched because one general log is read.
func TestCoverage_SiteLogsOfOtherPanels(t *testing.T) {
	for _, p := range siteLogPanels {
		m := covModule(t, map[string]unitState{"nginx": {covYes, covYes}}, true, p.dir)
		m.scanUnits()
		m.webSources = &WebSources{Read: []string{"/var/log/nginx/access.log"}, Limit: 64}
		for _, id := range []string{"http-auth", "wordpress"} {
			if c := covOf(t, m, id); c.Result != CoveragePartial || c.Reason != "the site logs of "+p.name+" are not read" {
				t.Errorf("%s %s: %+v", p.name, id, c)
			}
		}
	}
	m := covModule(t, map[string]unitState{"nginx": {covYes, covYes}}, true, "/usr/local/directadmin")
	m.scanUnits()
	m.webSources = &WebSources{Read: []string{"/a"}, Limit: 64}
	if c := covOf(t, m, "http-auth"); c.Result != CoverageMonitored {
		t.Errorf("DirectAdmin site logs are read: %+v", c)
	}
}

func TestCoverage_MailAndPanels(t *testing.T) {
	m := covModule(t, map[string]unitState{"exim": {covYes, covYes}, "dovecot": {covYes, covYes}, "directadmin": {covYes, covYes}}, true)
	m.scanUnits()
	m.mailSources = map[string]MailSource{
		"exim":     {State: MailStateActive, Source: MailSourceFile, File: "/var/log/exim/mainlog"},
		"dovecot":  {State: MailStateNotRead, Reason: "shared_file"},
		"sendmail": {State: MailStateNotMonitored, Running: MailRunning},
	}
	if c := covOf(t, m, "exim"); c.Result != CoverageMonitored {
		t.Errorf("exim: %+v", c)
	}
	if c := covOf(t, m, "dovecot"); c.Result != CoverageNotMonitored || c.Reason != "not_read:shared_file" {
		t.Errorf("dovecot: %+v", c)
	}
	if c := covOf(t, m, "sendmail"); c.Result != CoverageNotSupported || c.Installed != covYes {
		t.Errorf("sendmail: %+v", c)
	}
	if c := covOf(t, m, "directadmin"); c.Result != CoverageNotMonitored || c.Reason != "no_log_found" {
		t.Errorf("directadmin without a log: %+v", c)
	}
	m.panelLogs = map[string][]string{"directadmin": {"/l", "/s"}}
	if c := covOf(t, m, "directadmin"); c.Result != CoverageMonitored {
		t.Errorf("directadmin: %+v", c)
	}
}

func TestCoverage_FailedSelfTestIsNeverMonitored(t *testing.T) {
	m := covModule(t, map[string]unitState{"ssh": {covYes, covYes}}, true)
	m.scanUnits()
	m.selfTest = map[string][]string{"ssh": {"ssh_invalid_user"}}
	if c := covOf(t, m, "ssh"); c.Result != CoverageUnverified || c.ParserVerified != covNo {
		t.Errorf("%+v", c)
	}
}

// Every service with a detector has a format, and every format has a row in the table.
func TestCoverage_TableAndFormatsAgree(t *testing.T) {
	rows, forms := map[string]loginService{}, map[string]bool{}
	for _, s := range loginServices {
		rows[s.ID] = s
	}
	for _, f := range detector.Formats {
		forms[f.Service] = true
		if s, ok := rows[f.Service]; !ok || s.Unsupported || s.AlertOnly != f.AlertOnly {
			t.Errorf("format %s: its service %q is not in the table, unsupported or differs in alert-only", f.ID, f.Service)
		}
	}
	for id, s := range rows {
		if !s.Unsupported && !forms[id] {
			t.Errorf("service %s is supported and has no format", id)
		}
	}
}

// Postfix that logs through syslog has a shared file that is not used; the journal has its lines.
func TestCoverage_PostfixFromTheJournal(t *testing.T) {
	m := covModule(t, map[string]unitState{"postfix": {covYes, covYes}, "exim": {covYes, covYes}}, true)
	m.scanUnits()
	shared := MailSource{Source: MailSourceJournal, File: "/var/log/mail.log", State: MailStateNotUsed}
	m.mailSources = map[string]MailSource{"postfix": shared, "exim": shared}
	if c := covOf(t, m, "postfix"); c.Result != CoverageMonitored {
		t.Errorf("postfix: %+v", c)
	}
	if c := covOf(t, m, "exim"); c.Result != CoverageNotMonitored { // no Exim format is known for the journal
		t.Errorf("exim: %+v", c)
	}
}

// A reader that runs is no proof: a log that grows without a line, or that moved, is not watched.
func TestCoverage_LogWithoutLinesIsNotWatched(t *testing.T) {
	m := covModule(t, map[string]unitState{"nginx": {covYes, covYes}, "vsftpd": {covYes, covYes}}, true)
	m.scanUnits()
	m.webSources = &WebSources{Read: []string{"/a", "/b"}, Limit: 64}
	m.ftpLogs = map[string][]string{"vsftpd": {"/v"}}
	m.life = map[string]fileLife{"/a": {state: LifeBroken, reason: lifeNoLines}, "/v": {state: LifeMoved, reason: lifeOldFile}}
	if c := covOf(t, m, "http-auth"); c.Result != CoveragePartial || c.Reason != "1 of 2 logs read" {
		t.Errorf("web: %+v", c)
	}
	if c := covOf(t, m, "vsftpd"); c.Result != CoverageNotMonitored || c.Reason != lifeOldFile {
		t.Errorf("vsftpd: %+v", c)
	}
	m.life["/v"] = fileLife{state: LifeUnverified, reason: lifeFileGone} // not decided: no fault
	if c := covOf(t, m, "vsftpd"); c.Result != CoverageMonitored {
		t.Errorf("vsftpd not decided: %+v", c)
	}
}

// baseModule watches SSH in the journal and keeps its baseline in path.
func baseModule(t *testing.T, path string, units map[string]unitState) *Module {
	t.Helper()
	m := covModule(t, units, true)
	m.baseline.path = path
	m.scanUnits()
	return m
}

func journalLine(m *Module, now time.Time) {
	m.activity.record(detector.SourceJournal, detector.Result{}, now)
}

func lostOf(t *testing.T, m *Module, id string) *Lost { t.Helper(); return covOf(t, m, id).Lost }

func TestBaseline_WrittenOnlyOnChange(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", coverageBaselineName)
	m := baseModule(t, path, map[string]unitState{"ssh": {covYes, covYes}})
	now := time.Now()
	m.updateBaseline(now)
	if _, err := os.Stat(path); err == nil {
		t.Fatal("no line has arrived: nothing is confirmed")
	}
	if o := overall(m); o.Baseline != baselineNew || o.Lost != 0 {
		t.Errorf("no file is no loss: %+v", o)
	}
	journalLine(m, now)
	m.updateBaseline(now)
	first, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if first.Mode().Perm() != 0o640 {
		t.Errorf("mode %o", first.Mode().Perm())
	}
	data, _ := os.ReadFile(path)
	for _, want := range []string{`"schema": 1`, `"ssh"`, `"MONITORED"`, `"journal"`, now.Format(baselineDay)} {
		if !strings.Contains(string(data), want) {
			t.Errorf("%s is missing in %s", want, data)
		}
	}
	for i := 0; i < 5000; i++ { // an attack writes many lines
		journalLine(m, now)
	}
	for i := 0; i < 20; i++ {
		m.updateBaseline(now)
	}
	if same, _ := os.Stat(path); !os.SameFile(first, same) {
		t.Error("written again without a change")
	}
	next := now.AddDate(0, 0, 1)
	journalLine(m, next)
	m.updateBaseline(next)
	if day, _ := os.Stat(path); os.SameFile(first, day) {
		t.Error("the last day was not kept")
	}
	if e := m.baseline.file.Services["ssh"]; e.Confirmed != now.Format(baselineDay) || e.LastConfirmed != next.Format(baselineDay) {
		t.Errorf("days: %+v", e)
	}
}

func TestBaseline_LossIsNamedAndSurvivesARestart(t *testing.T) {
	old := version.Version
	t.Cleanup(func() { version.Version = old })
	version.Version = "1.242.1"
	path := filepath.Join(t.TempDir(), coverageBaselineName)
	ssh := map[string]unitState{"ssh": {covYes, covYes}}
	now := time.Now()
	m := baseModule(t, path, ssh)
	journalLine(m, now)
	m.updateBaseline(now)

	version.Version = "1.243.0"
	m = baseModule(t, path, ssh) // the update
	m.updateBaseline(now)
	if o := overall(m); o.Baseline != baselineOK || o.Lost != 0 {
		t.Fatalf("a restart without a line is no loss: %+v", o)
	}
	m.inputSources["journal"] = inputStateWatcherDown
	m.updateBaseline(now)
	if l := lostOf(t, m, "ssh"); l != nil {
		t.Fatalf("one scan is not enough: %+v", l)
	}
	m.updateBaseline(now.Add(5 * time.Minute))
	l := lostOf(t, m, "ssh")
	if l == nil || l.Since != now.Unix() || l.Reason != "journal:"+inputStateWatcherDown || l.LastConfirmed != now.Format(baselineDay) ||
		l.VersionBefore != "1.242.1" || l.Version != "1.243.0" {
		t.Fatalf("loss: %+v", l)
	}

	m = baseModule(t, path, ssh) // another restart, not proven yet
	m.updateBaseline(now)
	if lostOf(t, m, "ssh") == nil || overall(m).Lost != 1 {
		t.Fatal("the loss is forgotten after a restart")
	}
	journalLine(m, now)
	m.updateBaseline(now)
	if lostOf(t, m, "ssh") != nil {
		t.Error("confirmed again, and still called lost")
	}
}

func TestBaseline_StoppedAndRemovedAreNoLoss(t *testing.T) {
	path := filepath.Join(t.TempDir(), coverageBaselineName)
	m := baseModule(t, path, map[string]unitState{"ssh": {covYes, covYes}})
	now := time.Now()
	journalLine(m, now)
	m.updateBaseline(now)
	for _, st := range []unitState{{covYes, covNo}, {covUnverified, covUnverified}, {covNo, covNo}} {
		m.units["ssh"] = st
		m.updateBaseline(now)
		if l := lostOf(t, m, "ssh"); l != nil {
			t.Errorf("%+v is called a loss: %+v", st, l)
		}
	}
	if m.baseline.file.Services["ssh"] == nil {
		t.Error("removed after one scan: a package is missing for a moment during an update")
	}
	m.updateBaseline(now)
	if f, state := loadBaseline(path); state != baselineOK || f.Services["ssh"] != nil {
		t.Errorf("a removed service stays: %s %+v", state, f.Services["ssh"])
	}
}

func TestBaseline_DamagedFile(t *testing.T) {
	for name, tc := range map[string]struct{ content, state string }{
		"empty":        {"", baselineDamaged},
		"cut":          {`{"schema":1,"services":{"ssh":{"result":"MONI`, baselineDamaged},
		"null entry":   {`{"schema":1,"services":{"ssh":null}}`, baselineDamaged},
		"wrong result": {`{"schema":1,"services":{"ssh":{"result":"X","last_confirmed":"2026-12-30"}}}`, baselineDamaged},
		"wrong day":    {`{"schema":1,"services":{"ssh":{"result":"MONITORED","last_confirmed":"y"}}}`, baselineDamaged},
		"too large":    {strings.Repeat(" ", coverageBaselineMax+1), baselineDamaged},
		"newer":        {`{"schema":2,"services":{}}`, baselineUnreadable},
	} {
		path := filepath.Join(t.TempDir(), coverageBaselineName)
		if err := os.WriteFile(path, []byte(tc.content), 0o600); err != nil {
			t.Fatal(err)
		}
		m := baseModule(t, path, map[string]unitState{"ssh": {covYes, covYes}})
		m.inputSources["journal"] = inputStateWatcherDown
		now := time.Now()
		m.updateBaseline(now)
		m.updateBaseline(now)
		if o := overall(m); o.Baseline != tc.state || o.Lost != 0 {
			t.Errorf("%s: %+v", name, o)
		}
		m.inputSources["journal"] = inputStateOK
		journalLine(m, now)
		m.updateBaseline(now)
		data, _ := os.ReadFile(path)
		if _, state := loadBaseline(path); (tc.state == baselineDamaged) != (state == baselineOK) || tc.state == baselineUnreadable && string(data) != tc.content {
			t.Errorf("%s: afterwards %s: %s", name, state, data)
		}
	}
}

func TestBaseline_FewerLogsAndAHostileLine(t *testing.T) {
	d := t.TempDir()
	m := baseModule(t, filepath.Join(d, coverageBaselineName), map[string]unitState{"nginx": {covYes, covYes}})
	now := time.Now()
	var logs []string
	for i := 0; i < 7; i++ {
		logs = append(logs, lifeLog(t, m, "webauth", detector.SourceWebAccess, filepath.Join(d, fmt.Sprintf("s%d.log", i)), now))
	}
	rc := lifeLog(t, m, "roundcube", detector.SourceRoundcubeErrors, filepath.Join(d, "errors.log"), now)
	m.webSources = &WebSources{Read: logs, Limit: 64}
	m.roundcube = &roundcubeScan{installPath: d, sources: []RoundcubeSource{{Path: rc, Kind: roundcubeKindErrors, Readable: true}}}
	m.scanLife(now)
	m.updateBaseline(now)
	if e := m.baseline.file.Services["http-auth"]; e == nil || e.Logs != 7 || len(e.Places) != baselinePlaces {
		t.Fatalf("web: %+v", e)
	}
	if e := m.baseline.file.Services["roundcube"]; e == nil || e.Places[0] != rc {
		t.Fatalf("roundcube: %+v", e)
	}
	m.processLine(detector.SourceRoundcubeErrors, []byte("[d]: <s> IMAP Error: Login failed: new words"))
	m.webSources.OverLimit = 3
	m.updateBaseline(now)
	m.updateBaseline(now)
	if l := lostOf(t, m, "roundcube"); l != nil {
		t.Errorf("one line that a client can write is called a loss: %+v", l)
	}
	if l := lostOf(t, m, "http-auth"); l == nil || l.Reason != "7 of 10 logs read" {
		t.Errorf("web: %+v", l)
	}
}

func TestBaseline_CannotBeWritten(t *testing.T) {
	path := filepath.Join(t.TempDir(), coverageBaselineName)
	m := baseModule(t, path, map[string]unitState{"ssh": {covYes, covYes}})
	now := time.Now()
	m.updateBaseline(now) // loads: no file
	if err := os.Symlink("/nowhere", path); err != nil {
		t.Fatal(err)
	}
	journalLine(m, now)
	m.updateBaseline(now)
	if !m.baseline.dirty || m.baseline.reported == "" {
		t.Error("the failure is not kept for the next scan")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	m.updateBaseline(now)
	if _, state := loadBaseline(path); state != baselineOK || m.baseline.dirty {
		t.Errorf("not written at the next scan: %s", state)
	}
}
