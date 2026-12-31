// =============================================================================
// NFTBan v1.243 - Was this login service watched before?
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: A source that was confirmed and is not any more is named, with its last day.
//
// meta:name="loginmon_coveragebaseline"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-31"
// meta:description="state/coverage_baseline.json holds, per login service, what was confirmed: result, where it is read, first and last day, NFTBan version. A service that is here and not watched as before in two scans in a row is a regression with time and reason, until it is confirmed again. No file, a damaged file, a stopped or a removed service is no regression; what cannot be checked at the moment is none either. Written by the present scan, only when the content changed: normally once a day. Nothing in it depends on the number of log lines."
//
// meta:inventory.files="coveragebaseline.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/var/lib/nftban/state/coverage_baseline.json"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/itcmsgr/nftban/internal/safety"
	"github.com/itcmsgr/nftban/pkg/version"
)

const (
	coverageBaselineName   = "coverage_baseline.json"
	coverageBaselineSchema = 1
	coverageBaselineMax    = 64 * 1024 // no file of this kind is larger
	baselineDay            = "2006-01-02"
	// baselineScans: a loss, or a removed service, counts when this many scans in a row saw it.
	baselineScans = 2
	// baselinePlaces is how many places are named; Logs holds the full number.
	baselinePlaces = 5
)

// States of the file (CoverageReport.Baseline).
const (
	baselineOK         = "ok"
	baselineNew        = "new"        // there was no file: nothing to compare with before today
	baselineDamaged    = "damaged"    // it could not be understood and starts again
	baselineUnreadable = "unreadable" // it cannot be opened, or a newer NFTBan wrote it: left alone
)

// baselineEntry is what was confirmed for one service.
type baselineEntry struct {
	Result        string   `json:"result"` // MONITORED or PARTIAL
	Places        []string `json:"places"` // "journal" or files
	Logs          int      `json:"logs"`
	Confirmed     string   `json:"confirmed"`      // day of the first proof of this result
	LastConfirmed string   `json:"last_confirmed"` // day of the last proof
	Version       string   `json:"version"`        // NFTBan at the last proof
	Lost          *Lost    `json:"lost,omitempty"`
}

// Lost: the service is here and not watched as before.
type Lost struct {
	Since         int64  `json:"since"` // Unix seconds, first scan that saw it
	Reason        string `json:"reason"`
	LastConfirmed string `json:"last_confirmed,omitempty"` // only in the status
	VersionBefore string `json:"version_before,omitempty"` // only in the status
	Version       string `json:"version"`                  // NFTBan when it was seen
}

type baselineFile struct {
	Schema   int                       `json:"schema"`
	Services map[string]*baselineEntry `json:"services"`
}

// coverageBaseline is used only by the scanning goroutine; Status reads it under mu.
type coverageBaseline struct {
	path     string // "" = no baseline is kept (tests)
	state    string // "" = not loaded yet
	file     baselineFile
	lostFor  map[string]int
	lostAt   map[string]int64
	goneFor  map[string]int
	dirty    bool
	reported string // last write error, logged once
}

// loadBaseline reads the file. Only a file of this form is used.
func loadBaseline(path string) (baselineFile, string) {
	empty := baselineFile{Schema: coverageBaselineSchema, Services: map[string]*baselineEntry{}}
	f, err := os.Open(filepath.Clean(path)) // #nosec G304 -- fixed name in the root-owned state directory
	if errors.Is(err, fs.ErrNotExist) {
		return empty, baselineNew
	}
	if err != nil {
		return empty, baselineUnreadable
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, coverageBaselineMax+1))
	if err != nil {
		return empty, baselineUnreadable
	}
	var b baselineFile
	if len(data) > coverageBaselineMax || json.Unmarshal(data, &b) != nil || b.Schema < 1 || b.Services == nil {
		return empty, baselineDamaged
	}
	if b.Schema > coverageBaselineSchema {
		return empty, baselineUnreadable
	}
	for _, e := range b.Services {
		if e == nil || (e.Result != CoverageMonitored && e.Result != CoveragePartial) {
			return empty, baselineDamaged
		}
		if _, err := time.Parse(baselineDay, e.LastConfirmed); err != nil {
			return empty, baselineDamaged
		}
	}
	return b, baselineOK
}

// updateBaseline compares this scan with the file and writes it when its content changed.
func (m *Module) updateBaseline(now time.Time) {
	b := &m.baseline
	if b.path == "" {
		return
	}
	if b.state == "" {
		f, state := loadBaseline(b.path)
		m.mu.Lock()
		b.file, b.state = f, state
		m.mu.Unlock()
		b.lostFor, b.goneFor, b.lostAt = map[string]int{}, map[string]int{}, map[string]int64{}
		if state == baselineDamaged || state == baselineUnreadable {
			log.Printf("[LOGINMON] coverage baseline %s is %s: earlier coverage is not known, this is no regression", b.path, state)
		}
	}
	if b.state == baselineUnreadable {
		return
	}
	m.mu.Lock()
	life := m.sourceLifeLocked(now)
	for _, s := range loginServices {
		if !s.Undetectable {
			m.compareWithBaselineLocked(m.serviceCoverageLocked(s, 0), life, now)
		}
	}
	var data []byte
	if b.dirty {
		data, _ = json.MarshalIndent(b.file, "", "  ") // strings and numbers only: no error
	}
	m.mu.Unlock()
	if data == nil {
		return
	}
	err := safety.SafeMkdirAll(filepath.Dir(b.path), 0o750)
	if err == nil {
		err = safety.SafeWriteFile(b.path, append(data, '\n'), 0o640) // group nftban comes from the setgid folder
	}
	if err != nil { // tried again at the next scan
		if b.reported != err.Error() {
			b.reported = err.Error()
			log.Printf("[LOGINMON] coverage baseline cannot be written: %v", err)
		}
		return
	}
	b.dirty, b.reported = false, ""
}

// compareWithBaselineLocked decides for one service: confirmed, lost, removed, or nothing.
func (m *Module) compareWithBaselineLocked(c ServiceCoverage, life []SourceLife, now time.Time) {
	b := &m.baseline
	e := b.file.Services[c.ID]
	if c.Result == CoverageNotInstalled {
		if b.goneFor[c.ID]++; e != nil && b.goneFor[c.ID] >= baselineScans { // not in the moment of an update
			delete(b.file.Services, c.ID)
			b.dirty = true
		}
		delete(b.lostFor, c.ID)
		return
	}
	delete(b.goneFor, c.ID)

	if reason := lostReason(c, e, life); reason != "" {
		if e == nil || e.Lost != nil {
			return // never confirmed, or already named: the first reason stays
		}
		if b.lostFor[c.ID]++; b.lostFor[c.ID] == 1 {
			b.lostAt[c.ID] = now.Unix()
		}
		if b.lostFor[c.ID] >= baselineScans {
			e.Lost = &Lost{Since: b.lostAt[c.ID], Reason: reason, Version: version.Version}
			b.dirty = true
			log.Printf("[LOGINMON] coverage lost: service=%s last_confirmed=%s reason=%q", c.ID, e.LastConfirmed, reason)
		}
		return
	}
	delete(b.lostFor, c.ID)

	places := provenPlaces(c, m.mailSources[c.ID], life)
	if len(places) == 0 {
		return // stopped, or not proven yet: no statement
	}
	today := now.Format(baselineDay)
	if e != nil && e.Lost == nil && e.Result == c.Result && e.LastConfirmed == today && e.Version == version.Version {
		return
	}
	n := &baselineEntry{Result: c.Result, Places: places, Logs: len(places), Confirmed: today, LastConfirmed: today, Version: version.Version}
	if len(places) > baselinePlaces {
		n.Places = places[:baselinePlaces]
	}
	if e != nil && e.Lost == nil && e.Result == c.Result {
		n.Confirmed = e.Confirmed
	}
	b.file.Services[c.ID] = n
	b.dirty = true
}

// lostReason says why a service that is here is not watched as it was; "" = it is, or it cannot be
// said now (stopped, just started, systemd does not answer).
func lostReason(c ServiceCoverage, e *baselineEntry, life []SourceLife) string {
	changed := slices.ContainsFunc(life, func(l SourceLife) bool { return l.Service == c.ID && l.State == LifeFormatChanged })
	switch c.Result {
	case CoverageNotMonitored:
		if c.Reason == RoundcubeUnsupportedFormat && !changed {
			return "" // one line is enough for that state, and a client can write it
		}
		return c.Reason
	case CoverageNotSupported:
		return "no_detector"
	case CoveragePartial:
		if e != nil && e.Result == CoverageMonitored {
			return c.Reason
		}
	case CoverageUnverified:
		if c.ParserVerified == covNo {
			return c.Reason // the self-test failed
		}
	case CoverageMonitored:
		if changed {
			return lifeUnknownForm
		}
	}
	return ""
}

// provenPlaces returns where the service is read with proof: a running reader and a line, or a file
// that is unchanged. It is empty without proof.
func provenPlaces(c ServiceCoverage, mail MailSource, life []SourceLife) []string {
	if c.Result != CoverageMonitored && c.Result != CoveragePartial {
		return nil
	}
	journal := c.ID == "ssh" || c.ID == "pure-ftpd" || mail.Source == MailSourceJournal
	var out []string
	for _, l := range life {
		if l.State != LifeActive && l.State != LifeQuiet {
			continue
		}
		switch {
		case journal && l.Path == "":
			out = append(out, lifeJournal)
		case !journal && l.Service == c.ID && (mail.File == "" || mail.File == l.Path):
			out = append(out, l.Path)
		}
	}
	return out
}

// regressionLocked returns the regression of a service for the status. The caller holds mu.
func (m *Module) regressionLocked(c ServiceCoverage) (last string, lost *Lost) {
	e := m.baseline.file.Services[c.ID]
	if e == nil {
		return "", nil
	}
	if e.Lost == nil || c.Result == CoverageStopped || c.Result == CoverageNotInstalled {
		return e.LastConfirmed, nil
	}
	l := *e.Lost
	l.LastConfirmed, l.VersionBefore = e.LastConfirmed, e.Version
	return e.LastConfirmed, &l
}
