// =============================================================================
// NFTBan v1.243 - LoginMon looks for its log files again
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Web access logs, Roundcube and FTP files are found at the start and again every few minutes.
//
// meta:name="loginmon_sourcescan"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Before v1.243 these logs were looked for once: a new site was not watched until nftband restarted, and the limit of webAuthMaxFiles was not visible. scanFileSources runs at the start and every sourceRescanInterval in the cleanup goroutine. The number of web logs over the limit is reported. A watcher whose file is gone for two scans is ended, so its place is free. Roundcube errors.log is read (alert-only)."
//
// meta:inventory.files="sourcescan.go"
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
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// sourceRescanInterval: how often web, Roundcube and FTP logs are looked for again.
// Overridable in tests.
var sourceRescanInterval = 5 * time.Minute

// scanFileSources finds the log files of the panels, the web servers, Roundcube and the FTP
// daemons, starts a watcher for each new one and records the state of each source.
func (m *Module) scanFileSources(ctx context.Context) {
	m.scanUnits()
	m.scanPanelSources(ctx)
	m.scanWebSources(ctx)
	m.scanRoundcubeSources(ctx)
	m.scanFTPSources(ctx)
}

// recordScan stores what a scan found and writes the journal line only when it changed.
// A watcher that does not run keeps its state: a file that exists does not make it OK.
func (m *Module) recordScan(source, state, reason, line string) {
	m.mu.Lock()
	if state != inputStateOK || len(m.downWatchers[source]) == 0 {
		m.setInputStateLocked(source, state, reason)
	}
	m.mu.Unlock()
	if m.scanLogged[source] == line {
		return
	}
	if m.scanLogged == nil {
		m.scanLogged = make(map[string]string)
	}
	m.scanLogged[source] = line
	log.Print("[LOGINMON] " + line)
}

// scanPanelSources: login logs of DirectAdmin (login.log and security.log, through distroconf),
// cPanel (401 on POST /login/) and Plesk (panel.log).
func (m *Module) scanPanelSources(ctx context.Context) {
	found := make(map[string][]string)
	if m.detectedServices["directadmin"] {
		if p, na := m.resolveDirectAdminLoginLogPath(); !na && p != "" {
			found["directadmin"] = append(found["directadmin"], p)
		}
		if p, na := m.resolveDirectAdminSecurityLogPath(); !na && p != "" {
			found["directadmin"] = append(found["directadmin"], p)
		}
	}
	for _, svc := range []string{"cpanel", "plesk"} {
		if !m.detectedServices[svc] {
			continue
		}
		for _, p := range panelLogPaths[svc] {
			if _, err := os.Stat(p); err == nil {
				found[svc] = append(found[svc], p)
			}
		}
	}
	src := map[string]detector.Source{"directadmin": detector.SourceDirectAdmin, "cpanel": detector.SourceCPanelAccess, "plesk": detector.SourcePleskPanel}
	for svc, paths := range found {
		for _, p := range paths {
			m.startWatcherOnce(ctx, svc, src[svc], p)
		}
	}
	m.mu.Lock()
	m.panelLogs = found
	m.mu.Unlock()
}

// scanWebSources: web access logs (auth_failure: HTTP basic-auth 401 with a user and WordPress
// wp-login). LoginMon owns only auth_failure on these logs; web abuse stays with BotScan. A
// location nftband cannot open is named (v1.240), and so is the number over the limit (v1.243).
func (m *Module) scanWebSources(ctx context.Context) {
	globs := m.webAccessLogGlobs()
	if m.webGlobs != nil {
		globs = m.webGlobs
	}
	readable, notRead := splitWebLogsByAccess(globs, discoverAllFromGlobs(globs))
	m.endMissingWebWatchers(readable)

	if m.webWatchers == nil {
		m.webWatchers = make(map[string]context.CancelFunc)
	}
	read := make([]string, 0, len(readable))
	overLimit := 0
	for _, p := range readable { // newest first
		if _, on := m.webWatchers[p]; !on {
			if len(m.webWatchers) >= webAuthMaxFiles {
				overLimit++
				continue
			}
			wctx, cancel := context.WithCancel(ctx) // #nosec G118 -- kept in webWatchers and called by endMissingWebWatchers; ctx ends it at stop
			m.webWatchers[p] = cancel
			m.startWatcherOnce(wctx, "webauth", detector.SourceWebAccess, p)
		}
		read = append(read, p)
	}
	m.recordWebSources(WebSources{Read: read, NotRead: notRead, OverLimit: overLimit, Limit: webAuthMaxFiles})

	if m.scanLogged["webauth_not_read"] != joinNotRead(notRead) {
		for _, nr := range notRead {
			log.Printf("[LOGINMON] webauth: NOT_MONITORED path=%s reason=%s (nftband cannot open it; HTTP login failures in it are not counted)", nr.Path, nr.Reason)
		}
		if m.scanLogged == nil {
			m.scanLogged = make(map[string]string)
		}
		m.scanLogged["webauth_not_read"] = joinNotRead(notRead)
	}
	switch {
	case len(read) > 0:
		m.recordScan("webauth", inputStateOK, "", fmt.Sprintf("webauth: state=OK resolved_by=discovery files=%d not_monitored=%d over_limit=%d", len(read), len(notRead), overLimit))
	case len(notRead) > 0:
		m.recordScan("webauth", inputStateWarnNoLogs, "web_logs_unreadable", fmt.Sprintf("webauth: state=WARN_NO_LOGS resolved_by=discovery files=0 not_monitored=%d reason=web_logs_unreadable", len(notRead)))
	case m.webStackDetected():
		m.recordScan("webauth", inputStateWarnNoLogs, "web_stack_present_no_access_logs", "webauth: state=WARN_NO_LOGS resolved_by=discovery files=0 reason=web_stack_present_no_access_logs")
	default:
		m.recordScan("webauth", inputStateNoLogs, "no_web_stack", "webauth: state=NO_LOGS resolved_by=discovery files=0 reason=no_web_stack")
	}
}

// endMissingWebWatchers ends the watcher of a log that two scans in a row did not find (the
// site was removed). One scan is not enough: a log is absent for a moment at its rotation.
func (m *Module) endMissingWebWatchers(readable []string) {
	present := make(map[string]bool, len(readable))
	for _, p := range readable {
		present[p] = true
	}
	missing := make(map[string]bool)
	for p, cancel := range m.webWatchers {
		if present[p] {
			continue
		}
		if !m.webMissing[p] {
			missing[p] = true
			continue
		}
		cancel()
		delete(m.webWatchers, p)
		m.mu.Lock()
		delete(m.watchedPaths, p)
		m.mu.Unlock()
		m.recordFileWatcherState("webauth", p, "")
	}
	m.webMissing = missing
}

// scanRoundcubeSources: failed webmail logins (v1.186, alert-only since v1.241). DirectAdmin
// only. v1.243: errors.log is read too. Roundcube writes it by default; userlogins.log exists
// only when the administrator sets log_logins. NFTBan changes nothing in Roundcube.
func (m *Module) scanRoundcubeSources(ctx context.Context) {
	logins := m.discoverRoundcubeLogs()
	errLogs := m.discoverRoundcubeErrorLogs()
	for _, p := range logins {
		m.startWatcherOnce(ctx, "roundcube", detector.SourceRoundcube, p)
	}
	errorsRead := false
	for _, p := range errLogs {
		m.startWatcherOnce(ctx, "roundcube", detector.SourceRoundcubeErrors, p)
		m.mu.RLock()
		errorsRead = errorsRead || m.downWatchers["roundcube"][p] == ""
		m.mu.RUnlock()
	}
	m.roundcubeErrorsRead.Store(errorsRead)
	switch {
	case len(logins)+len(errLogs) > 0:
		m.recordScan("roundcube", inputStateOK, "", fmt.Sprintf("roundcube: state=OK resolved_by=discovery userlogins=%d errors=%d enforcement=alert_only", len(logins), len(errLogs)))
	case m.roundcubeDetected():
		m.recordScan("roundcube", inputStateWarnNoLogs, "roundcube_present_no_log", "roundcube: state=WARN_NO_LOGS resolved_by=discovery files=0 reason=roundcube_present_no_log")
	default:
		m.recordScan("roundcube", inputStateNoLogs, "no_roundcube", "roundcube: state=NO_LOGS resolved_by=discovery files=0 reason=no_roundcube")
	}
}

// scanFTPSources: FTP daemon logs (v1.180). pure-ftpd writes to the journal (facility ftp);
// vsftpd and proftpd have their own files. v1.239: one source per daemon, so the client text of
// one never reaches the parser of the other.
func (m *Module) scanFTPSources(ctx context.Context) {
	vs := discoverFromGlobs(m.ftpDaemonLogGlobs("vsftpd"))
	pro := discoverFromGlobs(m.ftpDaemonLogGlobs("proftpd"))
	m.mu.Lock()
	m.ftpLogs = map[string][]string{"vsftpd": vs, "proftpd": pro}
	m.mu.Unlock()
	files := len(vs) + len(pro)
	journalCovered := m.ftpJournalDaemonDetected()
	switch {
	case files > 0 || journalCovered:
		m.recordScan("ftpauth", inputStateOK, "", fmt.Sprintf("ftpauth: state=OK resolved_by=journal+files files=%d journal_ftp=%t", files, journalCovered))
		for _, p := range vs {
			m.startWatcherOnce(ctx, "ftp", detector.SourceVsftpdFile, p)
		}
		for _, p := range pro {
			m.startWatcherOnce(ctx, "ftp", detector.SourceProftpdFile, p)
		}
	case m.ftpFileDaemonDetected():
		m.recordScan("ftpauth", inputStateWarnNoLogs, "ftp_file_daemon_present_no_logs", "ftpauth: state=WARN_NO_LOGS resolved_by=discovery files=0 reason=ftp_file_daemon_present_no_logs")
	default:
		m.recordScan("ftpauth", inputStateNoLogs, "no_ftp_daemon", "ftpauth: state=NO_LOGS resolved_by=discovery files=0 reason=no_ftp_daemon")
	}
}

// joinNotRead is the text that tells whether the unreadable locations changed.
func joinNotRead(nr []WebLogNotRead) string {
	var b strings.Builder
	for _, n := range nr {
		b.WriteString(n.Path + "|" + n.Reason + "\n")
	}
	return b.String()
}

// roundcubeErrorLog is the log Roundcube writes failed logins to by default (DirectAdmin path,
// the same folder as userlogins.log).
var roundcubeErrorLog = "/var/log/roundcube/errors.log"

// discoverRoundcubeErrorLogs returns the Roundcube errors.log, or nil. DirectAdmin only.
func (m *Module) discoverRoundcubeErrorLogs() []string {
	if !m.detectedServices["directadmin"] {
		return nil
	}
	if fi, err := os.Stat(roundcubeErrorLog); err != nil || !fi.Mode().IsRegular() {
		return nil
	}
	return []string{roundcubeErrorLog}
}
