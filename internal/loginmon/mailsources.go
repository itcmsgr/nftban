// =============================================================================
// NFTBan v1.240 - LoginMon mail sources: running state, Dovecot log settings, re-scan
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Decide, per mail service, whether it runs and where nftband reads its login
// failures; choose the ONE Dovecot scoring source from Dovecot's own configuration.
//
// meta:name="loginmon_mailsources"
// meta:type="package"
// meta:version="1.240.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="v1.240 mail coverage (owner GO 2026-12-05, design V1240_MAIL_COVERAGE_DESIGN §3 rows 1-3, 5-11 and §7): status answers separately 'does the service run?' (running/stopped/unknown from systemctl list-units, list-unit-files) and 'does nftband read its failures?'; Dovecot's log_path/info_log_path/syslog_facility (doveconf -h) decide journal, its own dedicated file (new file watcher, source dovecot_file), or not read (shared syslog file, /dev/stderr, facility outside mail/auth/authpriv, unreadable file); the Dovecot PAM line scores only when it is the only readable Dovecot source; a real Sendmail MTA is named as not monitored; the scan re-runs inside the existing cleanup goroutine so a mail service started after nftband is picked up without a restart."
//
// meta:inventory.files="mailsources.go"
// meta:inventory.binaries="systemctl,doveconf,postconf,exim"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units="dovecot.service,postfix.service,exim.service,exim4.service,sendmail.service"
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
	"github.com/itcmsgr/nftban/internal/procenv"
)

// Running state of a mail service (MailSource.Running).
const (
	MailRunning = "running" // systemctl: ActiveState active/reloading
	MailStopped = "stopped" // installed, systemctl: ActiveState inactive/failed
	MailUnknown = "unknown" // systemctl did not answer, or no systemd unit
)

// Reasons for MailStateNotRead / MailStateMissing / a config fallback (MailSource.Reason).
const (
	MailReasonSharedFile   = "shared_file"     // writes straight into a shared syslog file
	MailReasonStderr       = "stderr"          // log_path=/dev/stderr: journal facility 3, not read
	MailReasonFacility     = "syslog_facility" // syslog facility outside mail/auth/authpriv
	MailReasonUnreadable   = "unreadable"      // dedicated file the daemon cannot open
	MailReasonNotCreated   = "not_created"     // dedicated file does not exist yet
	MailReasonUnsupported  = "unsupported_path"
	MailReasonConfigFailed = "config_unreadable" // doveconf failed: PAM lines count, summary = 0 (lead 2026-12-06); Reason is "config_unreadable:<kind>" (doveconfFail*)
)

// mailCommandTimeout bounds every systemctl / doveconf call of the scan.
const mailCommandTimeout = 5 * time.Second

// mailRescanInterval is how often the mail scan re-runs (inside runCleanup, no new
// goroutine). The cleanup ticker itself is one hour; a service started after nftband must
// show up within a minute (design row 9). A variable only so tests can shorten it.
var mailRescanInterval = 1 * time.Minute

// mailUnitProbe returns whether a unit is installed and its running state. A variable so
// tests can replace systemctl.
var mailUnitProbe = probeUnit

// dovecotConfigQuery reads Dovecot's log settings. A variable so tests can replace doveconf.
var dovecotConfigQuery = queryDovecotLogConfig

// postfixMaillogQuery reads `postconf -h maillog_file`. A variable for tests.
var postfixMaillogQuery = queryPostfixMaillogPath

// sendmailBinary is the path every MTA installs; Sendmail is confirmed only when it
// resolves to Sendmail's own binary. A variable for tests.
var sendmailBinary = "/usr/sbin/sendmail"

// probeUnit asks systemd for <name>.service with MANAGER-level calls only. RC 2026-12-05
// (f2-r9-rc239, EL9 Enforcing): `systemctl show <unit>` from nftband_t is refused by systemd
// ("SELinux policy denies access", the per-unit status check on the unit file label), while
// the manager-level list calls are allowed (v1.239 serviceExists already used
// list-unit-files). So: `list-units --all` gives LOAD/ACTIVE of a unit systemd has loaded; a
// unit not loaded but present in `list-unit-files` is installed and not running. Without an
// answer, installation falls back to the v1.239 checks (SysV script, binary on PATH) and the
// running state is unknown.
func probeUnit(name string) (installed bool, running string) {
	unit := name + ".service"
	run := func(args ...string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), mailCommandTimeout)
		defer cancel()
		out, err := procenv.CommandContext(ctx, "systemctl", args...).Output()
		return string(out), err
	}
	out, err := run("list-units", "--all", "--plain", "--no-legend", "--full", unit)
	if err != nil {
		return legacyInstalled(name), MailUnknown
	}
	if load, active, ok := parseListUnits(out, unit); ok && load != "not-found" {
		return true, unitRunningState(active)
	}
	files, err := run("list-unit-files", "--no-legend", unit)
	if err != nil {
		return legacyInstalled(name), MailUnknown
	}
	for _, l := range strings.Split(files, "\n") {
		if f := strings.Fields(l); len(f) > 0 && f[0] == unit {
			return true, MailStopped // a unit file systemd has not loaded is not running
		}
	}
	// Not a systemd unit: SysV / binary, state unknown.
	if legacyInstalled(name) {
		return true, MailUnknown
	}
	return false, MailUnknown
}

// parseListUnits finds unit in `systemctl list-units --plain --no-legend --full` output
// ("UNIT LOAD ACTIVE SUB DESCRIPTION..."; a failed unit may start with a "●" marker).
func parseListUnits(out, unit string) (load, active string, ok bool) {
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) > 0 && (f[0] == "●" || f[0] == "*") {
			f = f[1:]
		}
		if len(f) >= 3 && f[0] == unit {
			return f[1], f[2], true
		}
	}
	return "", "", false
}

// unitRunningState maps a systemd ActiveState to running/stopped/unknown.
func unitRunningState(active string) string {
	switch active {
	case "active", "reloading":
		return MailRunning
	case "inactive", "failed":
		return MailStopped
	default:
		return MailUnknown
	}
}

// legacyInstalled is the pre-v1.240 non-systemd detection: SysV script or binary on PATH.
func legacyInstalled(name string) bool {
	if _, err := os.Stat("/etc/init.d/" + name); err == nil {
		return true
	}
	_, err := exec.LookPath(name)
	return err == nil
}

// dovecotLogConfig holds Dovecot's log settings (doveconf -h <name>).
type dovecotLogConfig struct {
	LogPath        string
	InfoLogPath    string
	SyslogFacility string
}

// Kinds of doveconf failure, appended to MailReasonConfigFailed as "config_unreadable:<kind>"
// so status can say how doveconf failed (v1.240 mail2). exit_<N> for any other exit code;
// "failed" when nothing more is known.
const (
	doveconfFailTimeout  = "timeout"   // killed by mailCommandTimeout
	doveconfFailDenied   = "denied"    // doveconf could not read its configuration (EACCES)
	doveconfFailNotFound = "not_found" // no doveconf on PATH
	doveconfFailOther    = "failed"
)

// doveconfError is a doveconf failure with its kind.
type doveconfError struct {
	kind string
	err  error
}

func (e *doveconfError) Error() string { return e.err.Error() }
func (e *doveconfError) Unwrap() error { return e.err }

// classifyDoveconfFailure returns the kind of a failed doveconf run: ctxErr is the call's
// context error after the run, stderr is doveconf's own error output.
func classifyDoveconfFailure(ctxErr, err error, stderr []byte) string {
	if errors.Is(ctxErr, context.DeadlineExceeded) {
		return doveconfFailTimeout
	}
	if bytes.Contains(stderr, []byte("Permission denied")) {
		return doveconfFailDenied
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) && ee.ExitCode() >= 0 {
		return "exit_" + strconv.Itoa(ee.ExitCode())
	}
	return doveconfFailOther
}

// doveconfFailureReason is the MailSource.Reason for a doveconf failure.
func doveconfFailureReason(err error) string {
	kind := doveconfFailOther
	var de *doveconfError
	if errors.As(err, &de) && de.kind != "" {
		kind = de.kind
	}
	return MailReasonConfigFailed + ":" + kind
}

// queryDovecotLogConfig runs `doveconf -h log_path` (required), then info_log_path and
// syslog_facility (empty when a setting is unknown to this Dovecot version). A failure is a
// *doveconfError carrying its kind.
func queryDovecotLogConfig() (dovecotLogConfig, error) {
	bin, err := exec.LookPath("doveconf")
	if err != nil {
		return dovecotLogConfig{}, &doveconfError{kind: doveconfFailNotFound, err: fmt.Errorf("doveconf not found: %w", err)}
	}
	get := func(name string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), mailCommandTimeout)
		defer cancel()
		// #nosec G204 -- doveconf from PATH lookup; the setting names are constants.
		out, err := procenv.CommandContext(ctx, bin, "-h", name).Output()
		if err != nil {
			var stderr []byte
			var ee *exec.ExitError
			if errors.As(err, &ee) {
				stderr = ee.Stderr
			}
			return "", &doveconfError{kind: classifyDoveconfFailure(ctx.Err(), err, stderr), err: fmt.Errorf("doveconf -h %s: %w", name, err)}
		}
		return strings.TrimSpace(string(out)), nil
	}
	var c dovecotLogConfig
	if c.LogPath, err = get("log_path"); err != nil {
		return dovecotLogConfig{}, err
	}
	c.InfoLogPath, _ = get("info_log_path")
	c.SyslogFacility, _ = get("syslog_facility")
	return c, nil
}

// dovecotJournalFacilities are the Dovecot syslog_facility names whose entries the journal
// watcher reads (journalAuthFacilities 2, 4, 10).
var dovecotJournalFacilities = map[string]bool{"mail": true, "auth": true, "authpriv": true}

// decideDovecotSource returns what nftband reads for Dovecot and the Dovecot scoring source.
// Dovecot writes its failure summary at Info level: to info_log_path, or log_path when
// info_log_path is empty. open is the daemon's own open of a dedicated file (os.Open in
// production).
func decideDovecotSource(c dovecotLogConfig, cfgErr error, open func(string) error) (MailSource, detector.DovecotScoring) {
	if cfgErr != nil {
		// Lead decision 2026-12-06 (owner §7): nftband does not know that it reads Dovecot's
		// summary, so the PAM line counts each failure (+9, owner 2026-12-09) and the summary
		// is a 0-point detection. The journal is still read (PAM lines, and the summary if it is there).
		return MailSource{Source: MailSourceJournal, State: MailStateActive, Reason: doveconfFailureReason(cfgErr)}, detector.DovecotScorePamNotSummary
	}
	s, pamOnly := decideDovecotSourceFromConfig(c, open)
	if pamOnly {
		return s, detector.DovecotScorePamOnly
	}
	return s, detector.DovecotScoreSummary
}

// decideDovecotSourceFromConfig is decideDovecotSource for readable settings: the source,
// and whether the PAM dovecot:auth line is the only readable Dovecot source.
func decideDovecotSourceFromConfig(c dovecotLogConfig, open func(string) error) (MailSource, bool) {
	p := c.InfoLogPath
	if p == "" {
		p = c.LogPath
	}
	switch {
	case p == "" || p == "syslog":
		fac := c.SyslogFacility
		if fac == "" {
			fac = "mail"
		}
		if dovecotJournalFacilities[fac] {
			return MailSource{Source: MailSourceJournal, State: MailStateActive}, false
		}
		return MailSource{State: MailStateNotRead, Reason: MailReasonFacility, File: "syslog_facility=" + fac}, true
	case p == "/dev/stderr" || p == "/dev/stdout":
		return MailSource{State: MailStateNotRead, Reason: MailReasonStderr, File: p}, true
	case !filepath.IsAbs(p) || strings.HasPrefix(filepath.Clean(p), "/dev/"):
		return MailSource{State: MailStateNotRead, Reason: MailReasonUnsupported, File: p}, true
	case isSharedSyslogPath(p):
		return MailSource{State: MailStateNotRead, Reason: MailReasonSharedFile, File: p}, true
	}
	if err := open(p); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return MailSource{Source: MailSourceFile, State: MailStateMissing, Reason: MailReasonNotCreated, File: p}, true
		}
		return MailSource{State: MailStateNotRead, Reason: MailReasonUnreadable, File: p}, true
	}
	return MailSource{Source: MailSourceFile, State: MailStateActive, File: p}, false
}

// openForRead checks that the daemon itself can open path for reading. O_NONBLOCK: a pipe
// without a writer in place of the log must not stop the caller.
func openForRead(path string) error {
	f, err := os.OpenFile(filepath.Clean(path), os.O_RDONLY|syscall.O_NONBLOCK, 0) // #nosec G304 -- read-only open of the path Dovecot's own configuration names
	if err != nil {
		return err
	}
	return f.Close()
}

// isRealSendmail reports whether path resolves to Sendmail's own binary and not the
// sendmail-compatible binary of another MTA: EL alternatives sendmail.sendmail, Debian
// /usr/lib/sm.bin/sendmail. Postfix (sendmail.postfix, or a regular file on Debian) and
// Exim (a link to exim/exim4) are never Sendmail.
func isRealSendmail(path string) bool {
	r, err := filepath.EvalSymlinks(path)
	if err != nil {
		return false
	}
	return filepath.Base(r) == "sendmail.sendmail" || strings.Contains(r, "/sm.bin/")
}

// startWatcherOnce starts a file watcher for path unless a watcher already follows it (a
// path is watched once, as its first source). Safe for concurrent use.
func (m *Module) startWatcherOnce(ctx context.Context, service string, src detector.Source, path string) {
	if path == "" {
		return
	}
	m.mu.Lock()
	if m.watchedPaths == nil {
		m.watchedPaths = make(map[string]bool)
	}
	if m.watchedPaths[path] {
		m.mu.Unlock()
		return
	}
	m.watchedPaths[path] = true
	if m.readers == nil {
		m.readers = make(map[string]*fileReader)
	}
	m.readers[path] = newFileReader(service, src)
	m.mu.Unlock()
	go m.runFileWatcher(ctx, service, src, path)
}

// setDetected records a mail service as installed or not (guarded: Status reads the map).
func (m *Module) setDetected(svc string, installed bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if installed {
		m.detectedServices[svc] = true
	} else {
		delete(m.detectedServices, svc)
	}
}

// forgetMailSource removes a service from the status (not installed / not a real Sendmail).
func (m *Module) forgetMailSource(svc string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.mailSources, svc)
}

// scanMailSources decides, for every mail service, whether it is installed and running and
// what nftband reads; it starts the file watcher of a newly resolved dedicated file and
// sets the Dovecot scoring source. It runs at Start and again every mailRescanInterval
// from runCleanup. Nothing in it depends on traffic.
func (m *Module) scanMailSources(ctx context.Context) {
	// === exim (its own mainlog = dedicated; a shared syslog file is not) ===
	eximInst, eximRun := mailUnitProbe("exim")
	if !eximInst || eximRun == MailUnknown {
		if i4, r4 := mailUnitProbe("exim4"); i4 {
			eximInst, eximRun = true, r4
		}
	}
	m.setDetected("exim", eximInst)
	if eximInst {
		var s MailSource
		p, na := m.resolveEximLogPath()
		switch {
		case na:
			s = MailSource{State: MailStateDisabled}
		case p == "":
			s = MailSource{State: MailStateMissing}
		case isSharedSyslogPath(p):
			s = MailSource{Source: MailSourceJournal, File: p, State: MailStateNotUsed}
		default:
			m.startWatcherOnce(ctx, "exim", detector.SourceEximMainlog, p)
			s = MailSource{Source: MailSourceFile, File: p, State: MailStateActive}
		}
		s.Running = eximRun
		m.logMailDecision("exim", s, "")
		m.recordMailSource("exim", s)
	} else {
		m.forgetMailSource("exim")
	}

	// === postfix: its own postlog file (maillog_file) when dedicated, else the journal ===
	pfInst, pfRun := mailUnitProbe("postfix")
	m.setDetected("postfix", pfInst)
	if pfInst {
		var s MailSource
		if p, err := postfixMaillogQuery(); err == nil && p != "" && !isSharedSyslogPath(p) && isRegularFile(p) {
			m.startWatcherOnce(ctx, "postfix", detector.SourcePostfixFile, p)
			s = MailSource{Source: MailSourceFile, File: p, State: MailStateActive}
		} else if p, na := m.resolvePostfixLogPath(); !na && p != "" {
			s = MailSource{Source: MailSourceJournal, File: p, State: MailStateNotUsed}
		} else {
			s = MailSource{Source: MailSourceJournal, State: MailStateActive}
		}
		s.Running = pfRun
		m.logMailDecision("postfix", s, "")
		m.recordMailSource("postfix", s)
	} else {
		m.forgetMailSource("postfix")
	}

	// === dovecot: Dovecot's own log settings decide (v1.240) ===
	dvInst, dvRun := mailUnitProbe("dovecot")
	m.setDetected("dovecot", dvInst)
	if dvInst {
		cfg, err := dovecotConfigQuery()
		s, scoring := decideDovecotSource(cfg, err, openForRead)
		if s.Source == MailSourceFile && s.State == MailStateActive {
			m.startWatcherOnce(ctx, "dovecot", detector.SourceDovecotFile, s.File)
		}
		m.registry.SetDovecotScoring(scoring)
		if scoring == detector.DovecotScorePamNotSummary && m.registry.DovecotSummaryReceived() {
			scoring = detector.DovecotScoreSummary // v1.240 mail3: a received summary decided
		}
		s.Running = dvRun
		m.logMailDecision("dovecot", s, dovecotScoringDetail(scoring, err))
		m.recordMailSource("dovecot", s)
	} else {
		// No Dovecot found: Dovecot's default (summary in the journal) is assumed, so a
		// Dovecot this scan cannot see is still counted once.
		m.registry.SetDovecotPamOnly(false)
		m.forgetMailSource("dovecot")
	}

	// === sendmail: named only when a real Sendmail MTA runs (v1.240 status line) ===
	if smInst, smRun := mailUnitProbe("sendmail"); smInst && smRun == MailRunning && isRealSendmail(sendmailBinary) {
		s := MailSource{State: MailStateNotMonitored, Running: MailRunning}
		m.logMailDecision("sendmail", s, " (no Sendmail detector before v1.241)")
		m.recordMailSource("sendmail", s)
	} else {
		m.forgetMailSource("sendmail")
	}
}

// logMailDecision writes one journal line when a service's decision changes (not every
// re-scan).
func (m *Module) logMailDecision(svc string, s MailSource, detail string) {
	m.mu.RLock()
	prev, had := m.mailSources[svc]
	m.mu.RUnlock()
	if had && prev == s {
		return
	}
	log.Printf("[LOGINMON] %s: running=%s source=%s file=%s state=%s reason=%s%s",
		svc, s.Running, s.Source, s.File, s.State, s.Reason, detail)
}

// dovecotSummaryReceived logs the moment Dovecot scoring moves from the PAM line to Dovecot's
// own summary while Dovecot's settings cannot be read (v1.240 mail3, owner option (b)): the
// summary v, with confirmed provenance and a valid peer, was received. It runs once per
// change (DovecotCountOnce reports switched only on the change).
func (m *Module) dovecotSummaryReceived(v detector.Verdict) {
	log.Printf("[LOGINMON] dovecot: scoring=summary from now on: Dovecot's own failure summary was received with confirmed provenance (rip=%s, %d attempts, +%d points after the failures PAM already counted for that IP); PAM dovecot:auth = 0 points (Dovecot settings still unreadable)",
		v.IP, v.Attempts, v.ScoreDelta)
}

// dovecotScoringDetail is the Dovecot part of the decision line.
func dovecotScoringDetail(scoring detector.DovecotScoring, cfgErr error) string {
	d := " scoring=summary (Dovecot's own line; PAM dovecot:auth = 0 points)"
	switch scoring {
	case detector.DovecotScorePamOnly:
		d = " scoring=pam_only (PAM dovecot:auth is the only Dovecot line nftband reads)"
	case detector.DovecotScorePamNotSummary:
		d = " scoring=pam (Dovecot settings could not be read; PAM dovecot:auth +9 per failure, summary = 0 points)"
	}
	if cfgErr != nil {
		d += " config_error=" + strconv.Quote(cfgErr.Error())
	}
	return d
}
