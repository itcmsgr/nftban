// =============================================================================
// NFTBan v1.243 - LoginMon: is Roundcube here, and are its failed logins seen?
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Find Roundcube and its logs on any panel, state what is monitored, count one failure once.
//
// meta:name="loginmon_roundcubediscovery"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-14"
// meta:description="Roundcube is looked for in fixed folders, not by the panel. Logs: errors and userlogins, with and without .log, in /var/log/roundcube (DirectAdmin), /var/log/plesk-roundcube (Plesk) and /var/log/roundcubemail (standalone). The status object roundcube says installed, state, sources, last check, counts since the start of nftband and what the administrator has to do. Alert-only: no score, no ban. One failed login written to both logs is one event: compared per event by session token, address and time. Not known and not claimed: where cPanel writes this log, and a log folder that the administrator changed."
//
// meta:inventory.files="roundcubediscovery.go"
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
	"hash/maphash"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// Where Roundcube is installed and where it writes its logs. Variables so tests can replace them.
// Not read: a log folder inside the application (INSTALL/logs) and one that the administrator
// set in log_dir; then the state is source_missing and the action names log_dir. For cPanel only
// the installation is known, not where the log is.
var (
	roundcubeInstallPaths = []string{
		"/var/www/html/roundcube",                   // DirectAdmin
		"/usr/share/psa-roundcube",                  // Plesk
		"/usr/share/roundcubemail",                  // EPEL
		"/usr/share/roundcube",                      // Debian, Ubuntu
		"/usr/local/cpanel/base/3rdparty/roundcube", // cPanel
	}
	roundcubeLogDirs = []string{"/var/log/roundcube", "/var/log/plesk-roundcube", "/var/log/roundcubemail"}
)

// roundcubeLogNames: Roundcube adds .log unless its configuration says otherwise (Plesk does).
var roundcubeLogNames = []struct{ name, kind string }{
	{"errors.log", roundcubeKindErrors},
	{"errors", roundcubeKindErrors},
	{"userlogins.log", roundcubeKindLogins},
	{"userlogins", roundcubeKindLogins},
}

const (
	roundcubeKindErrors = "errors"
	roundcubeKindLogins = "userlogins"

	// States of the roundcube object.
	RoundcubeNotInstalled      = "not_installed"
	RoundcubeSourceMissing     = "source_missing"
	RoundcubeSourceUnreadable  = "source_unreadable"
	RoundcubeSourceEmpty       = "source_empty"
	RoundcubeActive            = "active"
	RoundcubeUnsupportedFormat = "unsupported_format"

	// roundcubeRotatedAge: a rotated copy younger than this explains a log that is missing now
	// (it is written again at the next failure). Longer than a monthly rotation.
	roundcubeRotatedAge = 45 * 24 * time.Hour

	roundcubeMaxAccounts = 10000            // limit of the count of accounts
	roundcubeMaxPending  = 1024             // events that wait for their copy in the other log
	roundcubePairWindow  = 5 * time.Second  // the two lines of one login are this close
	roundcubePendingKeep = 60 * time.Second // how long an event waits
)

// RoundcubeSource is one log of Roundcube.
type RoundcubeSource struct {
	Path     string `json:"path"`
	Kind     string `json:"kind"` // errors | userlogins
	Readable bool   `json:"readable"`
	Empty    bool   `json:"empty"`
}

// RoundcubeStatus answers for the administrator: is it here, is it watched, what is to do.
type RoundcubeStatus struct {
	Installed   bool              `json:"installed"`
	InstallPath string            `json:"install_path"` // what proves it
	Panel       string            `json:"panel"`        // directadmin | plesk | cpanel | none
	State       string            `json:"state"`
	Sources     []RoundcubeSource `json:"sources"`
	LastChecked int64             `json:"last_checked"` // Unix seconds of the last scan
	Failures    int64             `json:"failures"`     // since Since, in memory
	Accounts    int               `json:"accounts"`     // distinct users, at most roundcubeMaxAccounts
	Since       int64             `json:"since"`        // Unix seconds, start of nftband
	LastFailure int64             `json:"last_failure"` // Unix seconds, 0 = none
	Enforcement string            `json:"enforcement"`  // always alert_only
	Action      string            `json:"action"`       // empty, or one sentence
}

// roundcubeScan is what the last scan found. Guarded by Module.mu.
type roundcubeScan struct {
	at          int64
	installPath string // "" = not found
	deniedPath  string // an install folder that nftband may not look at
	panel       string
	sources     []RoundcubeSource
}

// roundcubeEvents counts failures and joins the two copies of one failure.
type roundcubeEvents struct {
	mu          sync.Mutex
	since       int64
	failures    int64
	last        int64
	seed        maphash.Seed
	accounts    map[uint64]struct{} // hashes only, no name is kept
	unsupported bool                // the last login line had a form that is not known
	pending     []roundcubePending
}

type roundcubePending struct {
	src           detector.Source
	ip, session   string
	user          uint64
	written, seen time.Time
}

// hashLocked returns the hash of a user name. The caller holds mu.
func (e *roundcubeEvents) hashLocked(user string) uint64 {
	if e.accounts == nil {
		e.seed, e.accounts = maphash.MakeSeed(), make(map[uint64]struct{})
	}
	return maphash.String(e.seed, strings.ToLower(user))
}

// isCopy reports whether the failure in line was already seen in the other Roundcube log.
// Roundcube 1.4 to 1.6 with log_logins on writes one failure to both logs; 1.7 writes it to one
// of them. So each event of one log is matched with at most one event of the other, and nothing
// is dropped because a file exists.
func (e *roundcubeEvents) isCopy(src detector.Source, line []byte, v detector.Verdict, now time.Time) bool {
	session, written := detector.RoundcubeEventKey(line)
	if written.IsZero() {
		written = now
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	n := roundcubePending{src: src, ip: v.IP.String(), session: session, user: e.hashLocked(v.User), written: written, seen: now}
	e.pending = slices.DeleteFunc(e.pending, func(p roundcubePending) bool { return now.Sub(p.seen) > roundcubePendingKeep })
	for i, p := range e.pending {
		if p.src != n.src && p.ip == n.ip && p.user == n.user && p.written.Sub(n.written).Abs() <= roundcubePairWindow &&
			(p.session == n.session || p.session == "" || n.session == "") {
			e.pending = slices.Delete(e.pending, i, i+1)
			return true
		}
	}
	if len(e.pending) >= roundcubeMaxPending {
		e.pending = slices.Delete(e.pending, 0, 1)
	}
	e.pending = append(e.pending, n)
	return false
}

// count adds one failure.
func (e *roundcubeEvents) count(user string, now time.Time) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.failures++
	e.last = now.Unix()
	h := e.hashLocked(user)
	if user != "" && len(e.accounts) < roundcubeMaxAccounts {
		e.accounts[h] = struct{}{}
	}
}

// noteForm remembers whether the last login line of the errors log was understood.
func (e *roundcubeEvents) noteForm(res detector.Result) {
	if !res.Matched && res.Reject != detector.RejectUnsupportedForm {
		return
	}
	e.mu.Lock()
	e.unsupported = !res.Matched
	e.mu.Unlock()
}

// findRoundcube returns the folder that proves the installation, or a folder that nftband may
// not look at.
func findRoundcube() (path, denied string) {
	for _, p := range roundcubeInstallPaths {
		fi, err := os.Stat(p)
		switch {
		case err == nil && fi.IsDir():
			return p, ""
		case deniedErr(err) && denied == "":
			denied = p
		}
	}
	return "", denied
}

// findRoundcubeLogs returns the logs that exist, in the fixed folders.
func findRoundcubeLogs(now time.Time) []RoundcubeSource {
	out := []RoundcubeSource{}
	var infos []os.FileInfo
	for _, dir := range roundcubeLogDirs {
		for _, n := range roundcubeLogNames {
			p := filepath.Join(dir, n.name)
			fi, err := os.Stat(p)
			if deniedErr(err) { // the folder is there and cannot be entered
				out = append(out, RoundcubeSource{Path: dir, Kind: roundcubeKindErrors})
				infos = append(infos, nil)
				break
			}
			if errors.Is(err, fs.ErrNotExist) && roundcubeRotated(dir, n.name, now) {
				out = append(out, RoundcubeSource{Path: p, Kind: n.kind, Readable: true, Empty: true})
				infos = append(infos, nil)
				continue
			}
			if err != nil || !fi.Mode().IsRegular() {
				continue
			}
			if slices.ContainsFunc(infos, func(o os.FileInfo) bool { return o != nil && os.SameFile(o, fi) }) {
				continue // a second name of the same file
			}
			f, err := os.Open(filepath.Clean(p)) // #nosec G304 -- fixed folder and name
			if err == nil {
				_ = f.Close()
			}
			out = append(out, RoundcubeSource{Path: p, Kind: n.kind, Readable: err == nil, Empty: fi.Size() == 0})
			infos = append(infos, fi)
		}
	}
	return out
}

// roundcubeRotated: the log is missing because it was rotated and nothing was written since.
func roundcubeRotated(dir, name string, now time.Time) bool {
	for _, pat := range []string{name + "-*", name + ".*"} {
		found, _ := filepath.Glob(filepath.Join(dir, pat))
		for _, p := range found {
			if strings.HasPrefix(filepath.Base(p), name+".log") {
				continue // errors.log and its copies do not belong to errors
			}
			if fi, err := os.Stat(p); err == nil && fi.Mode().IsRegular() && now.Sub(fi.ModTime()) < roundcubeRotatedAge {
				return true
			}
		}
	}
	return false
}

// scanRoundcubeSources: failed webmail logins (v1.186, alert-only since v1.241; on every panel
// since v1.243). NFTBan changes nothing in Roundcube.
// Limit: a log that is created between two scans is read from its end, so its first lines can be
// missed until the next scan (at most 5 minutes). A rotated log is watched all the time.
func (m *Module) scanRoundcubeSources(ctx context.Context) {
	now := time.Now()
	s := &roundcubeScan{at: now.Unix(), panel: "none", sources: findRoundcubeLogs(now)}
	s.installPath, s.deniedPath = findRoundcube()
	kinds := make(map[string]int)
	for _, src := range s.sources {
		if !src.Readable {
			continue
		}
		kinds[src.Kind]++
		id := detector.SourceRoundcubeErrors
		if src.Kind == roundcubeKindLogins {
			id = detector.SourceRoundcube
		}
		m.startWatcherOnce(ctx, "roundcube", id, src.Path)
	}
	m.mu.Lock()
	for _, p := range []string{"directadmin", "plesk", "cpanel"} {
		if m.detectedServices[p] {
			s.panel = p
			break
		}
	}
	m.roundcube = s
	st := m.roundcubeStatusLocked()
	m.mu.Unlock()

	state, reason := inputStateOK, ""
	switch st.State {
	case RoundcubeNotInstalled:
		state, reason = inputStateNoLogs, "no_roundcube"
	case RoundcubeSourceMissing:
		state, reason = inputStateWarnNoLogs, "roundcube_present_no_log"
	case RoundcubeSourceUnreadable:
		state, reason = inputStateWarnNoLogs, "roundcube_log_unreadable"
		switch {
		case !st.Installed:
			state, reason = inputStateNoLogs, "roundcube_not_checked"
		case kinds[roundcubeKindErrors]+kinds[roundcubeKindLogins] > 0:
			state, reason = inputStateOK, "" // the watcher is down: its own state is shown
		}
	}
	line := fmt.Sprintf("roundcube: state=%s resolved_by=discovery userlogins=%d errors=%d enforcement=alert_only", state, kinds[roundcubeKindLogins], kinds[roundcubeKindErrors])
	if reason != "" {
		line = fmt.Sprintf("roundcube: state=%s resolved_by=discovery files=0 reason=%s", state, reason)
	}
	m.recordScan("roundcube", state, reason, line)
}

// roundcubeStatusLocked builds the status object; nil before the first scan. The caller holds mu.
func (m *Module) roundcubeStatusLocked() *RoundcubeStatus {
	s := m.roundcube
	if s == nil {
		return nil
	}
	st := &RoundcubeStatus{Installed: s.installPath != "", InstallPath: s.installPath, Panel: s.panel,
		Sources: slices.Clone(s.sources), LastChecked: s.at, Enforcement: "alert_only"}
	e := &m.roundcubeEvents
	e.mu.Lock()
	st.Failures, st.Accounts, st.Since, st.LastFailure = e.failures, len(e.accounts), e.since, e.last
	unsupported := e.unsupported
	e.mu.Unlock()

	var read, filled int
	var unread, stopped string
	for i := range st.Sources {
		src := &st.Sources[i]
		if src.Readable && m.downWatchers["roundcube"][src.Path] != "" {
			src.Readable, stopped = false, src.Path
		} else if !src.Readable {
			unread = src.Path
		}
		if src.Readable {
			read++
			if !src.Empty {
				filled++
			}
		}
	}
	if !st.Installed && len(st.Sources) > 0 { // installed in another folder: its log proves it
		st.Installed, st.InstallPath = true, st.Sources[0].Path
	}
	switch {
	case read > 0 && unsupported:
		st.State = RoundcubeUnsupportedFormat
	case filled > 0:
		st.State = RoundcubeActive
	case read > 0:
		st.State = RoundcubeSourceEmpty
	case len(st.Sources) > 0:
		st.State = RoundcubeSourceUnreadable
	case st.Installed:
		st.State = RoundcubeSourceMissing
	case s.deniedPath != "":
		st.State = RoundcubeSourceUnreadable
	default:
		st.State = RoundcubeNotInstalled
	}
	switch {
	case st.State == RoundcubeUnsupportedFormat:
		st.Action = "Roundcube writes failed logins in a form that NFTBan does not know: they are not counted. Please report the Roundcube version to NFTBan."
	case stopped != "":
		st.Action = "The reader of " + stopped + " has stopped. Run: journalctl -u nftband -n 50"
	case unread != "":
		st.Action = "NFTBan cannot read " + unread + ": check its permissions and SELinux or AppArmor."
	case st.State == RoundcubeSourceUnreadable:
		st.Action = "NFTBan cannot look into " + s.deniedPath + ", so it does not know whether Roundcube is installed."
	case st.State == RoundcubeSourceMissing:
		st.Action = "Roundcube is installed, but NFTBan finds no log of it in " + strings.Join(roundcubeLogDirs, ", ") + ". Check log_driver and log_dir in the Roundcube configuration."
	}
	return st
}
