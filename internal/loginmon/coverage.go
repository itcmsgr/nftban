// =============================================================================
// NFTBan v1.243 - Is each login service of this server watched?
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: One table of login services with the answer for this server.
//
// meta:name="loginmon_coverage"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="The table names every login service NFTBan knows, also those it has no detector for (phpMyAdmin, MySQL, Joomla, Drupal, ModSecurity, other panels, Sendmail). For each: installed, running, supported, source available and readable, parser verified by the self-test, events seen, alert-only, enforcement. The result is one of MONITORED, PARTIAL, NOT_MONITORED, NOT_SUPPORTED, STOPPED, NOT_INSTALLED, UNVERIFIED with a reason. What was not checked is unverified, never yes. It is information: it changes no health state and no ban. One systemctl call for all units per scan."
//
// meta:inventory.files="coverage.go"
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
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
	"github.com/itcmsgr/nftban/internal/procenv"
)

// Answers of one state.
const (
	covYes        = "yes"
	covNo         = "no"
	covUnverified = "unverified" // not checked, or it cannot be checked from here
)

// Results of one service.
const (
	CoverageMonitored    = "MONITORED"     // every known source of it is read
	CoveragePartial      = "PARTIAL"       // some of its logs are read
	CoverageNotMonitored = "NOT_MONITORED" // NFTBan has a detector, but reads nothing
	CoverageNotSupported = "NOT_SUPPORTED" // NFTBan has no detector for it
	CoverageStopped      = "STOPPED"       // installed, not running
	CoverageNotInstalled = "NOT_INSTALLED"
	CoverageUnverified   = "UNVERIFIED"
)

// loginService is one row of the table.
type loginService struct {
	ID, Name string
	Units    []string // systemd units; the first that is installed decides
	Paths    []string // or: installed when one of them exists
	// Unsupported: NFTBan has no detector. Undetectable: it is an application inside a web
	// site, so NFTBan does not know whether it is installed.
	Unsupported, Undetectable bool
	AlertOnly                 bool
}

// loginServices is the one list of login services. Status, JSON and the documents use it.
var loginServices = []loginService{
	{ID: "ssh", Name: "SSH", Units: []string{"ssh", "sshd"}},
	{ID: "exim", Name: "Exim", Units: []string{"exim4", "exim"}},
	{ID: "postfix", Name: "Postfix", Units: []string{"postfix"}},
	{ID: "dovecot", Name: "Dovecot", Units: []string{"dovecot"}},
	{ID: "sendmail", Name: "Sendmail", Unsupported: true}, // filled from the mail scan
	{ID: "pure-ftpd", Name: "Pure-FTPd", Units: []string{"pure-ftpd"}},
	{ID: "vsftpd", Name: "vsftpd", Units: []string{"vsftpd"}},
	{ID: "proftpd", Name: "ProFTPD", Units: []string{"proftpd"}},
	{ID: "directadmin", Name: "DirectAdmin", Units: []string{"directadmin"}, Paths: []string{"/usr/local/directadmin"}},
	{ID: "cpanel", Name: "cPanel", Units: []string{"cpanel"}, Paths: []string{"/usr/local/cpanel"}},
	{ID: "plesk", Name: "Plesk", Units: []string{"psa"}, Paths: []string{"/usr/local/psa"}},
	{ID: "http-auth", Name: "Web logins (HTTP 401)", Units: []string{"apache2", "httpd", "nginx", "lsws", "lshttpd"}, Paths: []string{"/usr/local/lsws"}},
	{ID: "wordpress", Name: "WordPress", Undetectable: true},
	{ID: "roundcube", Name: "Roundcube", Paths: roundcubeInstallPaths, AlertOnly: true}, // the state comes from scanRoundcubeSources
	{ID: "phpmyadmin", Name: "phpMyAdmin", Paths: []string{"/var/www/html/phpMyAdmin", "/usr/share/phpmyadmin", "/usr/share/phpMyAdmin"}, Unsupported: true},
	{ID: "mysql", Name: "MySQL/MariaDB", Units: []string{"mariadb", "mysqld", "mysql"}, Unsupported: true},
	{ID: "cyberpanel", Name: "CyberPanel", Paths: []string{"/usr/local/CyberCP"}, Unsupported: true},
	{ID: "cwp", Name: "CWP", Paths: []string{"/usr/local/cwpsrv"}, Unsupported: true},
	{ID: "interworx", Name: "InterWorx", Paths: []string{"/usr/local/interworx"}, Unsupported: true},
	{ID: "vesta", Name: "Vesta/Hestia", Paths: []string{"/usr/local/vesta", "/usr/local/hestia"}, Unsupported: true},
	{ID: "modsecurity", Name: "ModSecurity log", Paths: []string{"/etc/modsecurity", "/etc/modsecurity.d", "/etc/httpd/modsecurity.d"}, Unsupported: true},
	{ID: "joomla", Name: "Joomla", Undetectable: true, Unsupported: true},
	{ID: "drupal", Name: "Drupal", Undetectable: true, Unsupported: true},
}

// ServiceCoverage is the answer for one service.
type ServiceCoverage struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	Result          string `json:"result"`
	Reason          string `json:"reason,omitempty"`
	Installed       string `json:"installed"`
	Running         string `json:"running"`
	Supported       string `json:"supported"`
	SourceAvailable string `json:"source_available"`
	SourceReadable  string `json:"source_readable"`
	ParserVerified  string `json:"parser_verified"`
	// Operational: a login event of this service was understood since nftband started. No
	// event is unverified: the service can be quiet.
	Operational string `json:"monitoring_operational"`
	AlertOnly   string `json:"alert_only"`
	Enforcement string `json:"enforcement_enabled"`
	LastEvent   int64  `json:"last_event,omitempty"`
	// v1.243 (coveragebaseline.go): the last day with a proof, and the loss since then.
	LastConfirmed string `json:"last_confirmed,omitempty"`
	Lost          *Lost  `json:"lost,omitempty"`
}

// CoverageReport is the coverage of login services. Relevant are the services that run here (or
// whose running state is not known); a stopped or missing one is not counted.
type CoverageReport struct {
	Overall      string            `json:"overall"` // COMPLETE, PARTIAL, NONE, UNVERIFIED
	Relevant     int               `json:"relevant"`
	Monitored    int               `json:"monitored"`
	NotSupported int               `json:"not_supported"`
	Checked      int64             `json:"checked"` // Unix seconds of the scan
	Services     []ServiceCoverage `json:"services"`
	// Baseline is the state of the file that Lost is compared with: ok, new, damaged, unreadable.
	Baseline string `json:"baseline,omitempty"`
	Lost     int    `json:"lost"` // services that were watched and are not any more
}

// unitState is what the last scan found.
type unitState struct{ installed, running string }

// coverageUnitQuery asks systemd once for all units. A variable so tests can replace it.
var coverageUnitQuery = queryUnits

// coverageStat is os.Stat; a variable for tests.
var coverageStat = os.Stat

// queryUnits returns load/active per unit, and ok=false when systemd did not answer. It uses the
// list calls only (see probeUnit: "show" is refused by SELinux on EL9).
func queryUnits(units []string) (map[string]unitState, bool) {
	args := make([]string, 0, len(units)+5)
	full := make([]string, 0, len(units))
	for _, u := range units {
		full = append(full, u+".service")
	}
	run := func(a ...string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), mailCommandTimeout)
		defer cancel()
		out, err := procenv.CommandContext(ctx, "systemctl", append(append(args, a...), full...)...).Output()
		return string(out), err
	}
	loaded, err := run("list-units", "--all", "--plain", "--no-legend", "--full")
	if err != nil {
		return nil, false
	}
	// list-unit-files ends with 1 on some versions when nothing matches: no unit file.
	files, err := run("list-unit-files", "--no-legend")
	var ee *exec.ExitError
	if err != nil && !errors.As(err, &ee) {
		return nil, false
	}
	out := make(map[string]unitState)
	for i, u := range units {
		if load, active, ok := parseListUnits(loaded, full[i]); ok && load != "not-found" {
			out[u] = unitState{covYes, runningWord(unitRunningState(active))}
			continue
		}
		for _, l := range strings.Split(files, "\n") {
			if f := strings.Fields(l); len(f) > 0 && f[0] == full[i] {
				out[u] = unitState{covYes, covNo}
			}
		}
	}
	return out, true
}

func runningWord(s string) string {
	switch s {
	case MailRunning:
		return covYes
	case MailStopped:
		return covNo
	}
	return covUnverified
}

// scanUnits finds what is installed and running, once per scan, and makes a service that was
// installed after the start of nftband known to the other scans.
func (m *Module) scanUnits() {
	var units []string
	for _, s := range loginServices {
		units = append(units, s.Units...)
	}
	byUnit, ok := coverageUnitQuery(units)
	res := make(map[string]unitState, len(loginServices))
	for _, s := range loginServices {
		st := unitState{covNo, covNo}
		if s.Undetectable {
			st = unitState{covUnverified, covUnverified}
		}
		if len(s.Units) > 0 && !ok {
			st = unitState{covUnverified, covUnverified}
		}
		for _, u := range s.Units {
			if us, found := byUnit[u]; found && (st.installed != covYes || us.running == covYes) {
				st = us
			}
		}
		if st.installed != covYes {
			for _, p := range s.Paths {
				if _, err := coverageStat(p); err == nil {
					st = unitState{covYes, covUnverified}
					break
				} else if !errors.Is(err, fs.ErrNotExist) && st.installed == covNo {
					st = unitState{covUnverified, covUnverified} // the path cannot be looked at
				}
			}
		}
		res[s.ID] = st
	}
	for _, id := range []string{"ssh", "pure-ftpd", "vsftpd", "proftpd", "directadmin", "cpanel", "plesk"} {
		if res[id].installed == covYes {
			m.setDetected(id, true)
		}
	}
	for unit, id := range map[string]string{"apache2": "apache", "httpd": "apache", "nginx": "nginx"} {
		if byUnit[unit].installed == covYes {
			m.setDetected(id, true)
		}
	}
	m.mu.Lock()
	m.units = res
	m.unitsAt = time.Now().Unix()
	if !m.selfTested {
		m.selfTested, m.selfTest = true, detector.SelfTest()
	}
	m.mu.Unlock()
}

// coverageReportLocked builds the answer from what the scans found. The caller holds mu.
func (m *Module) coverageReportLocked() *CoverageReport {
	if m.units == nil {
		return nil
	}
	last := m.activity.services()
	rep := &CoverageReport{Checked: m.unitsAt, Baseline: m.baseline.state}
	unverified := 0
	for _, s := range loginServices {
		c := m.serviceCoverageLocked(s, last[s.ID])
		if c.LastConfirmed, c.Lost = m.regressionLocked(c); c.Lost != nil {
			rep.Lost++
		}
		rep.Services = append(rep.Services, c)
		switch c.Result {
		case CoverageMonitored:
			rep.Relevant++
			rep.Monitored++
		case CoveragePartial, CoverageNotMonitored:
			rep.Relevant++
		case CoverageNotSupported:
			if c.Installed == covYes {
				rep.Relevant++
				rep.NotSupported++
			}
		case CoverageUnverified:
			if c.Installed == covYes {
				rep.Relevant++
				unverified++
			}
		}
	}
	switch {
	case rep.Relevant == 0 || unverified == rep.Relevant:
		rep.Overall = "UNVERIFIED"
	case rep.Monitored == rep.Relevant:
		rep.Overall = "COMPLETE"
	case rep.Monitored == 0 && !hasPartial(rep.Services):
		rep.Overall = "NONE"
	default:
		rep.Overall = "PARTIAL"
	}
	return rep
}

func hasPartial(l []ServiceCoverage) bool {
	for _, c := range l {
		if c.Result == CoveragePartial {
			return true
		}
	}
	return false
}

func (m *Module) serviceCoverageLocked(s loginService, last int64) ServiceCoverage {
	u := m.units[s.ID]
	if s.ID == "sendmail" { // the mail scan knows a real Sendmail from another program's wrapper
		u = unitState{covNo, covNo}
		if ms, ok := m.mailSources["sendmail"]; ok {
			u = unitState{covYes, runningWord(ms.Running)}
		}
	}
	if s.ID == "roundcube" && m.roundcube != nil { // one answer in both places
		switch st := m.roundcubeStatusLocked(); {
		case st.Installed:
			u = unitState{covYes, covUnverified}
		case st.State == RoundcubeNotInstalled:
			u = unitState{covNo, covNo}
		default:
			u = unitState{covUnverified, covUnverified}
		}
	}
	c := ServiceCoverage{ID: s.ID, Name: s.Name, Installed: u.installed, Running: u.running, LastEvent: last,
		Supported: covYes, SourceAvailable: covUnverified, SourceReadable: covUnverified, ParserVerified: covYes,
		Operational: covUnverified, AlertOnly: covNo, Enforcement: covYes}
	if s.AlertOnly || (m.config.ActionMode != ActionModeBan && m.config.ActionMode != ActionModeBoth) {
		c.AlertOnly, c.Enforcement = covYes, covNo
	}
	if last > 0 {
		c.Operational = covYes
	}
	if s.Unsupported {
		c.Supported, c.ParserVerified, c.Operational, c.AlertOnly, c.Enforcement = covNo, covNo, covNo, covNo, covNo
		c.Result = CoverageNotSupported
		if u.installed == covNo {
			c.Result = CoverageNotInstalled
		}
		return c
	}
	if bad := m.selfTest[s.ID]; len(bad) > 0 {
		c.ParserVerified = covNo
		c.Result, c.Reason = CoverageUnverified, "self_test_failed:"+strings.Join(bad, ",")
		return c
	}
	if u.installed == covNo {
		c.Result = CoverageNotInstalled
		return c
	}
	if u.running == covNo {
		c.Result = CoverageStopped
		return c
	}
	m.sourceCoverageLocked(s.ID, &c)
	return c
}

// sourceCoverageLocked says whether the source of a supported service is read.
func (m *Module) sourceCoverageLocked(id string, c *ServiceCoverage) {
	set := func(result, available, readable, reason string) {
		c.Result, c.SourceAvailable, c.SourceReadable, c.Reason = result, available, readable, reason
	}
	journal := func() {
		switch st := m.inputSources["journal"]; st {
		case inputStateOK:
			set(CoverageMonitored, covYes, covYes, "")
		case "":
			set(CoverageUnverified, covUnverified, covUnverified, "journal_state_not_reported")
		default:
			set(CoverageNotMonitored, covYes, covNo, "journal:"+st)
		}
	}
	files := func(service string, paths []string) {
		if len(paths) == 0 {
			set(CoverageNotMonitored, covNo, covNo, "no_log_found")
			return
		}
		down, why := 0, ""
		for _, p := range paths {
			if r := m.lostLocked(service, p); r != "" {
				down++
				why = r
			}
		}
		switch {
		case down == len(paths):
			set(CoverageNotMonitored, covYes, covNo, why)
		case down > 0:
			set(CoveragePartial, covYes, covYes, fmt.Sprintf("%d of %d logs read", len(paths)-down, len(paths)))
		default:
			set(CoverageMonitored, covYes, covYes, "")
		}
	}
	switch id {
	case "ssh", "pure-ftpd":
		journal()
	case "exim", "postfix", "dovecot":
		ms, ok := m.mailSources[id]
		switch {
		case !ok:
			set(CoverageUnverified, covUnverified, covUnverified, "mail_source_not_reported")
		case ms.State == MailStateNotUsed && ms.Source == MailSourceJournal && id == "postfix":
			journal() // its shared log file is not used, the same lines are read from the journal
		case ms.State != MailStateActive:
			set(CoverageNotMonitored, covUnverified, covNo, strings.ToLower(ms.State)+reasonTail(ms.Reason))
		case ms.Source == MailSourceFile && ms.File != "":
			files(id, []string{ms.File})
		default:
			journal()
		}
	case "vsftpd", "proftpd":
		files("ftpauth", m.ftpLogs[id])
	case "directadmin", "cpanel", "plesk":
		files(id, m.panelLogs[id])
	case "http-auth", "wordpress":
		m.webCoverageLocked(set)
		if id == "wordpress" && c.Result == CoverageNotMonitored {
			c.Result = CoverageUnverified // no web log, and it is not known whether WordPress is here
		}
	case "roundcube":
		st := m.roundcubeStatusLocked()
		if st == nil {
			set(CoverageUnverified, covUnverified, covUnverified, "not_scanned")
			return
		}
		switch st.State {
		case RoundcubeActive, RoundcubeSourceEmpty:
			var logs []string
			for _, s := range st.Sources {
				if s.Readable {
					logs = append(logs, s.Path)
				}
			}
			files(id, logs) // v1.243: a log that grows and gives no line is not watched
		case RoundcubeUnsupportedFormat:
			set(CoverageNotMonitored, covYes, covYes, st.State)
		case RoundcubeSourceMissing:
			set(CoverageNotMonitored, covNo, covNo, "no_log_found")
		default:
			if !st.Installed {
				set(CoverageUnverified, covUnverified, covNo, "roundcube_not_checked")
				return
			}
			set(CoverageNotMonitored, covYes, covNo, "log_unreadable")
		}
	}
}

func (m *Module) webCoverageLocked(set func(result, available, readable, reason string)) {
	ws := m.webSources
	if ws == nil {
		set(CoverageUnverified, covUnverified, covUnverified, "not_scanned")
		return
	}
	read := 0
	for _, p := range ws.Read {
		if m.lostLocked("webauth", p) == "" {
			read++
		}
	}
	missed := ws.OverLimit + len(ws.NotRead) + len(ws.Read) - read
	switch {
	case read <= 0 && missed == 0:
		set(CoverageNotMonitored, covNo, covNo, "no_log_found")
	case read <= 0:
		set(CoverageNotMonitored, covYes, covNo, "no_log_readable")
	case missed > 0:
		set(CoveragePartial, covYes, covYes, fmt.Sprintf("%d of %d logs read", read, read+missed))
	default:
		if p := unreadSiteLogPanel(); p != "" {
			set(CoveragePartial, covYes, covYes, "the site logs of "+p+" are not read")
			return
		}
		set(CoverageMonitored, covYes, covYes, "")
	}
}

// siteLogPanels keep the access logs of the web sites in folders that webAccessLogGlobs does not
// list. A general log that is read does not make these sites watched.
var siteLogPanels = []struct{ dir, name string }{
	{"/usr/local/CyberCP", "CyberPanel"},
	{"/usr/local/hestia", "HestiaCP"},
	{"/usr/local/vesta", "VestaCP"},
	{"/usr/local/cwpsrv", "CWP"},
	{"/usr/local/interworx", "InterWorx"},
	{"/usr/local/ispconfig", "ISPConfig"},
	{"/etc/webmin/virtual-server", "Virtualmin"},
	{"/www/server/panel", "aaPanel"},
}

// unreadSiteLogPanel names the first such panel that is here, or returns "".
func unreadSiteLogPanel() string {
	for _, p := range siteLogPanels {
		if _, err := coverageStat(p.dir); err == nil {
			return p.name
		}
	}
	return ""
}

func reasonTail(r string) string {
	if r == "" {
		return ""
	}
	return ":" + r
}
