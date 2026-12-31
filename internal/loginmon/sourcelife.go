// =============================================================================
// NFTBan v1.243 - Is each log source alive?
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: Quiet, broken, moved and changed format are four different answers.
//
// meta:name="loginmon_sourcelife"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-31"
// meta:description="Each scan (every 5 minutes) looks once at each watched log: does the file grow, and did its reader deliver anything. BROKEN: the reader ended, the log cannot be opened, or it grows and no line arrives. MOVED: the program still writes to the old file after a rotation, or its own settings name another place. FORMAT_CHANGED: login lines in an unknown form, each the first line of its write. QUIET: it is read and nothing was written. What the facts do not decide is UNVERIFIED. No log is read a second time or changed; per line one time and one counter."
//
// meta:inventory.files="sourcelife.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"errors"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync/atomic"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// States of one log source.
const (
	LifeActive        = "ACTIVE"         // lines arrive
	LifeQuiet         = "QUIET"          // it is read and nothing was written; not a fault
	LifeBroken        = "BROKEN"         // it cannot be read, or its reader does not deliver
	LifeMoved         = "MOVED"          // the program writes to another place
	LifeFormatChanged = "FORMAT_CHANGED" // login lines arrive in a form that is not known
	LifeUnverified    = "UNVERIFIED"     // the facts do not decide
)

// Reasons of a state.
const (
	lifeReaderEnded    = "reader_ended"
	lifeUnreadable     = "unreadable"
	lifeNoLines        = "no_lines_delivered"     // the file grows and its reader gives nothing
	lifeOldFile        = "old_file_still_written" // replaced by a rotation, the program kept the old one
	lifeSettings       = "settings_name_other"    // the settings of the program name another place
	lifeUnknownForm    = "unknown_form"
	lifeFileGone       = "file_gone"
	lifeNoGrowth       = "no_growth"         // longer than lifeQuietMax, and nobody can say why
	lifeNoAddress      = "address_not_found" // login lines, none with a usable address
	lifeNoLineYet      = "no_line_yet"       // journal: nothing arrived since the start
	lifeNotChecked     = "not_checked_yet"
	lifeServiceStopped = "service_stopped"
	lifeRotated        = "rotated" // Roundcube creates the log again when it needs it
	lifeJournal        = "journal" // SourceLife.Other: the system journal
)

const (
	lifeActiveAge = time.Hour
	// lifeQuietMax: a log that did not grow for longer is only called quiet when the settings of
	// its program confirm the place.
	lifeQuietMax = 7 * 24 * time.Hour
	// lifeSettle: a reader is trusted when its child ran this long.
	lifeSettle = 30 * time.Second
	// lifeUnknownMin lines of an unknown form, and no login understood since, are a changed format.
	lifeUnknownMin = 3
	// lifeNoAddressMin login lines without a usable address, and no login understood since. A
	// client can cause this with its user name, so it is never more than UNVERIFIED.
	lifeNoAddressMin = 10
)

// SourceLife is the answer for one log source.
type SourceLife struct {
	Source   string `json:"source"`  // name of the source (detector.Source)
	Service  string `json:"service"` // row of the coverage table; "" for the journal, which has several
	Path     string `json:"path,omitempty"`
	State    string `json:"state"`
	Reason   string `json:"reason,omitempty"`
	LastLine int64  `json:"last_line,omitempty"` // Unix seconds; a file: when it was last written
	Since    int64  `json:"since,omitempty"`     // Unix seconds: when the reason was first seen
	Other    string `json:"other,omitempty"`     // MOVED: where the program writes; "journal" or a path
	// OtherRead: NFTBan reads that place too, so nothing is lost.
	OtherRead bool  `json:"other_read,omitempty"`
	Unknown   int64 `json:"unknown,omitempty"` // login lines that were not understood since the last one that was
}

// fileReader is the reader of one log file: what its tail child delivered.
type fileReader struct {
	input   string // key of downWatchers and inputSources
	src     detector.Source
	started atomic.Int64 // Unix seconds, start of the present child; 0 = none runs
	bytes   atomic.Int64
}

func newFileReader(service string, src detector.Source) *fileReader {
	if service == "ftp" { // as in recordFileWatcherState
		service = "ftpauth"
	}
	return &fileReader{input: service, src: src}
}

// readerOf returns the reader that startWatcherOnce made for path, or one that is not reported.
func (m *Module) readerOf(service string, src detector.Source, path string) *fileReader {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if r := m.readers[path]; r != nil {
		return r
	}
	return newFileReader(service, src)
}

// countedStream counts what is read from a tail child, once per block and not per line.
type countedStream struct {
	io.Reader
	n *atomic.Int64
}

func (c countedStream) Read(p []byte) (int, error) {
	n, err := c.Reader.Read(p)
	c.n.Add(int64(n))
	return n, err
}

// fileLife is what the scans saw of one log file. Changed only by the scanning goroutine, under mu.
type fileLife struct {
	at             time.Time
	info           os.FileInfo // the file at the last look, also after it is gone
	bytes, started int64       // of its reader, at that time
	missing        int         // looks in a row without the file
	unread         int64       // Unix seconds: it grew and the reader delivered nothing
	old            os.FileInfo // the file before a rotation, until the new one has content
	oldPath        string
	oldGrew        int // looks in which only the old one grew
	asked          time.Time
	confirmed      bool   // the settings of the program name this file
	other          string // they name another place
	state, reason  string // BROKEN, MOVED or UNVERIFIED; "" = nothing found
	since          int64
}

func (o *fileLife) set(state, reason string, now time.Time) {
	if o.state != state || o.reason != reason {
		o.state, o.reason, o.since = state, reason, now.Unix()
	}
}

// lifeServices: the row of the coverage table that a file source belongs to.
var lifeServices = map[detector.Source]string{
	detector.SourceEximMainlog: "exim", detector.SourcePostfixFile: "postfix", detector.SourceDovecotFile: "dovecot",
	detector.SourceDirectAdmin: "directadmin", detector.SourcePleskPanel: "plesk", detector.SourceCPanelAccess: "cpanel",
	detector.SourceWebAccess: "http-auth", detector.SourceRoundcube: "roundcube", detector.SourceRoundcubeErrors: "roundcube",
	detector.SourceVsftpdFile: "vsftpd", detector.SourceProftpdFile: "proftpd",
}

// logDestination asks a mail program where it writes. A variable so tests can replace it.
var logDestination = queryLogDestination

// queryLogDestination: same = its settings name path; other = they name another place ("journal"
// for syslog). Neither: no answer. Programs without such a question are never asked.
func queryLogDestination(src detector.Source, path string) (same bool, other string) {
	var dest string
	var err error
	switch src {
	case detector.SourceEximMainlog:
		dest, err = queryEximLogPath()
	case detector.SourcePostfixFile:
		if _, lerr := exec.LookPath("postconf"); lerr != nil {
			return false, ""
		}
		if dest, err = postfixMaillogQuery(); dest == "" {
			dest = "syslog"
		}
	case detector.SourceDovecotFile:
		var c dovecotLogConfig
		if c, err = dovecotConfigQuery(); c.InfoLogPath != "" {
			dest = c.InfoLogPath
		} else if dest = c.LogPath; dest == "" {
			dest = "syslog"
		}
	}
	if err != nil {
		return false, ""
	}
	return compareDestination(dest, path)
}

// compareDestination compares the place that the settings name with path. Exim may name several,
// separated by ":", and a name with a date, which is no answer.
func compareDestination(dest, path string) (same bool, other string) {
	places := strings.Split(dest, ":")
	for _, p := range places {
		p = strings.TrimSpace(p)
		if a, err := os.Stat(p); err == nil && filepath.IsAbs(p) {
			if b, err := os.Stat(path); err == nil && os.SameFile(a, b) {
				return true, ""
			}
		}
		if p == path {
			return true, ""
		}
	}
	switch {
	case len(places) != 1:
		return false, ""
	case dest == "syslog":
		return false, lifeJournal
	case filepath.IsAbs(dest) && !strings.Contains(dest, "%"):
		return false, dest
	}
	return false, ""
}

// scanLife looks at each watched log once. It runs at the end of scanFileSources.
func (m *Module) scanLife(now time.Time) {
	m.mu.RLock()
	readers := make(map[string]*fileReader, len(m.readers))
	lives := make(map[string]fileLife, len(m.readers))
	for p, r := range m.readers {
		readers[p], lives[p] = r, m.life[p]
	}
	m.mu.RUnlock()
	for p, r := range readers {
		o := lives[p]
		o.look(p, r, now)
		lives[p] = o
	}
	m.mu.Lock()
	m.life = lives
	m.mu.Unlock()
}

// look compares the file and its reader with the last look.
func (o *fileLife) look(path string, r *fileReader, now time.Time) {
	fi, err := os.Stat(path)
	if err == nil && !fi.Mode().IsRegular() {
		err = errors.New("not a regular file")
	}
	if err == nil {
		err = openForRead(path)
	}
	bytes, started := r.bytes.Load(), r.started.Load()
	prev := *o
	o.at, o.bytes, o.started = now, bytes, started

	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		o.unread = 0
		o.set(LifeBroken, lifeUnreadable, now)
		return
	}
	found := err == nil
	if prev.info != nil && prev.missing == 0 && (!found || !os.SameFile(prev.info, fi)) {
		o.old, o.oldPath, o.oldGrew = prev.info, "", 0
		o.followOld(path) // only finds it: it may have grown before the rotation
		o.oldGrew = 0
	} else if o.old != nil {
		o.followOld(path)
	}
	if found && fi.Size() > 0 {
		o.old = nil // the program writes to the new file
	}
	if !found {
		o.missing++
		o.unread = 0
		switch {
		case o.old != nil && o.oldGrew >= 2:
			o.set(LifeMoved, lifeOldFile, now)
		case o.missing >= 2: // once: a rotation in this moment
			o.set(LifeUnverified, lifeFileGone, now)
		}
		return
	}
	o.info, o.missing = fi, 0

	same := prev.info != nil && prev.missing == 0 && os.SameFile(prev.info, fi) && fi.Size() >= prev.info.Size()
	switch {
	case !same || started == 0 || started != prev.started || prev.at.Unix()-started < int64(lifeSettle/time.Second):
		o.unread = 0 // another file or another reader: compare from here
	case bytes != prev.bytes:
		o.unread = 0
	case o.unread == 0 && fi.Size() > prev.info.Size():
		o.unread = now.Unix() // the next look decides
	case o.unread != 0:
		o.set(LifeBroken, lifeNoLines, now)
		o.since = o.unread
		return
	}
	if o.old != nil && o.oldGrew >= 2 {
		o.set(LifeMoved, lifeOldFile, now)
		return
	}
	o.askSettings(path, r.src, fi, now)
}

// followOld finds the file from before a rotation under its new name and notes whether it grew.
func (o *fileLife) followOld(path string) {
	fi, err := os.Stat(o.oldPath)
	if o.oldPath == "" || err != nil || !os.SameFile(fi, o.old) {
		fi = nil
		dir, base := filepath.Split(path)
		names, _ := os.ReadDir(dir)
		for _, n := range names {
			if n.Name() == base || !strings.HasPrefix(n.Name(), base) {
				continue
			}
			if f, err := n.Info(); err == nil && os.SameFile(f, o.old) {
				fi, o.oldPath = f, filepath.Join(dir, n.Name())
				break
			}
		}
	}
	if fi == nil { // compressed or deleted: nothing to compare
		o.old = nil
		return
	}
	if fi.Size() > o.old.Size() {
		o.oldGrew++
	}
	o.old = fi
}

// askSettings: a log that did not grow for an hour. A mail program can say where it writes; it is
// asked at most once an hour.
func (o *fileLife) askSettings(path string, src detector.Source, fi os.FileInfo, now time.Time) {
	if now.Sub(fi.ModTime()) < lifeActiveAge {
		o.asked, o.confirmed, o.other = time.Time{}, false, ""
	} else if now.Sub(o.asked) >= time.Hour {
		o.asked = now
		o.confirmed, o.other = logDestination(src, path)
	}
	switch {
	case o.other == "":
		o.set("", "", now)
	case o.other == lifeJournal || newerThan(o.other, fi):
		o.set(LifeMoved, lifeSettings, now)
	default: // named, but nothing was written there: perhaps the program was not reloaded
		o.set(LifeUnverified, lifeSettings, now)
	}
}

func newerThan(path string, than os.FileInfo) bool {
	fi, err := os.Stat(path)
	return err == nil && fi.ModTime().After(than.ModTime())
}

// lostLocked says why a watched log is not really read; "" = nothing says so. The caller holds mu.
func (m *Module) lostLocked(input, path string) string {
	if m.downWatchers[input][path] != "" {
		return "watcher_down"
	}
	if o := m.life[path]; o.state == LifeBroken || o.state == LifeMoved {
		return o.reason
	}
	return ""
}

// sourceLifeLocked returns the answer for the journal and each log file. The caller holds mu.
func (m *Module) sourceLifeLocked(now time.Time) []SourceLife {
	var out []SourceLife
	if st, ok := m.inputSources["journal"]; ok {
		out = append(out, m.journalLifeLocked(st, now))
	}
	paths := make([]string, 0, len(m.readers))
	for p := range m.readers {
		paths = append(paths, p)
	}
	sort.Strings(paths)
	for _, p := range paths {
		r := m.readers[p]
		svc := lifeServices[r.src]
		if m.units[svc].installed == covNo && svc != "http-auth" && svc != "roundcube" {
			continue // removed: its old log is no source any more
		}
		out = append(out, m.fileLifeLocked(p, r, now))
	}
	// Found, but nftband cannot open it: there is no reader.
	unread := func(src detector.Source, path string) {
		if m.readers[path] == nil {
			out = append(out, SourceLife{Source: src.String(), Service: lifeServices[src], Path: path, State: LifeBroken, Reason: lifeUnreadable})
		}
	}
	if m.webSources != nil {
		for _, n := range m.webSources.NotRead {
			unread(detector.SourceWebAccess, n.Path)
		}
	}
	if s, ok := m.mailSources["dovecot"]; ok && s.State == MailStateNotRead && s.Reason == MailReasonUnreadable {
		unread(detector.SourceDovecotFile, s.File)
	}
	if m.roundcube != nil {
		for _, s := range m.roundcube.sources {
			if !s.Readable {
				unread(detector.SourceRoundcubeErrors, s.Path)
			}
		}
	}
	return out
}

// journalLifeLocked: the journal has no file to compare with, so only a line that arrived proves it.
func (m *Module) journalLifeLocked(input string, now time.Time) SourceLife {
	c := &m.activity.bySource[detector.SourceJournal]
	l := SourceLife{Source: detector.SourceJournal.String(), LastLine: c.lastLine.Load()}
	switch {
	case input != inputStateOK:
		l.State, l.Reason = LifeBroken, lifeReaderEnded
	case c.lines.Load() == 0:
		l.State, l.Reason = LifeUnverified, lifeNoLineYet
	case c.formState(&l):
	case now.Unix()-l.LastLine < int64(lifeActiveAge/time.Second):
		l.State = LifeActive
	default:
		l.State = LifeQuiet
	}
	return l
}

func (m *Module) fileLifeLocked(path string, r *fileReader, now time.Time) SourceLife {
	o := m.life[path]
	l := SourceLife{Source: r.src.String(), Service: lifeServices[r.src], Path: path}
	if o.info != nil {
		l.LastLine = o.info.ModTime().Unix()
	}
	found := func(state string) bool {
		if o.state != state {
			return false
		}
		l.State, l.Reason, l.Since = o.state, o.reason, o.since
		return true
	}
	started := r.started.Load()
	age := now.Sub(time.Unix(l.LastLine, 0))
	switch {
	case m.downWatchers[r.input][path] != "":
		l.State, l.Reason = LifeBroken, lifeReaderEnded
	case found(LifeBroken):
	case m.units[l.Service].running == covNo && m.units[l.Service].installed == covYes: // Roundcube is no service
		l.State, l.Reason = LifeQuiet, lifeServiceStopped
	case found(LifeMoved):
		if l.Other = o.other; o.reason == lifeOldFile {
			l.Other = o.oldPath
		}
		l.OtherRead = m.readers[l.Other] != nil && m.lostLocked(r.input, l.Other) == "" ||
			l.Other == lifeJournal && m.inputSources["journal"] == inputStateOK
	case m.activity.bySource[r.src].formState(&l):
	case o.reason == lifeFileGone && m.roundcubeRotatedLocked(path):
		l.State, l.Reason = LifeQuiet, lifeRotated
	case found(LifeUnverified):
		l.Other = o.other
	case o.info == nil || started == 0 || now.Unix()-started < int64(lifeSettle/time.Second):
		l.State, l.Reason = LifeUnverified, lifeNotChecked
	case age < lifeActiveAge && r.bytes.Load() > 0:
		l.State = LifeActive
	case age <= lifeQuietMax || o.confirmed:
		l.State = LifeQuiet
	default:
		l.State, l.Reason = LifeUnverified, lifeNoGrowth
	}
	return l
}

// roundcubeRotatedLocked: the Roundcube scan found the rotated copy that explains the missing log.
func (m *Module) roundcubeRotatedLocked(path string) bool {
	if m.roundcube == nil {
		return false
	}
	for _, s := range m.roundcube.sources {
		if s.Path == path && s.Readable && s.Empty {
			return true
		}
	}
	return false
}
