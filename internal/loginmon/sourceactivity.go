// =============================================================================
// NFTBan v1.243 - When each LoginMon source gave its last line
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: loginmon
// Purpose: A quiet source and a source that is not understood look different.
//
// meta:name="loginmon_sourceactivity"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="loginmon"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Per input source: lines read, login events, rejected lines, and the time of the last line and the last event since the start of nftband. Two atomic writes per line, memory only, no file. Login lines that were not understood since the last one that was. Also the time of the last event per service."
//
// meta:inventory.files="sourceactivity.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"sync"
	"sync/atomic"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// SourceActivity is the proof of life of one source since the start of nftband.
type SourceActivity struct {
	Lines     int64 `json:"lines"`                // lines read
	Events    int64 `json:"events"`               // login failures and successes recognised
	Rejected  int64 `json:"rejected"`             // login lines without a trustworthy address or tag
	LastLine  int64 `json:"last_line,omitempty"`  // Unix seconds
	LastEvent int64 `json:"last_event,omitempty"` // Unix seconds
}

type sourceCounters struct {
	lines, events, rejected, lastLine, lastEvent atomic.Int64
	// Since the last login that was understood: lines of an unknown form, and lines without a
	// usable address.
	unknownForm, noAddress atomic.Int64
}

// ownWriteGap: a line that follows another one within this many seconds can be a part of the same
// write.
const ownWriteGap = 2

// formState fills l when login lines arrive and none is understood; false: nothing says so.
func (c *sourceCounters) formState(l *SourceLife) bool {
	if n := c.unknownForm.Load(); n >= lifeUnknownMin {
		l.State, l.Reason, l.Unknown = LifeFormatChanged, lifeUnknownForm, n
		return true
	}
	if n := c.noAddress.Load(); n >= lifeNoAddressMin {
		l.State, l.Reason, l.Unknown = LifeUnverified, lifeNoAddress, n
		return true
	}
	return false
}

// sourceActivityTable is ready to use as its zero value.
type sourceActivityTable struct {
	bySource [detector.SourceCount]sourceCounters
	mu       sync.Mutex
	service  map[string]int64 // last event per service, Unix seconds
}

// record notes one line of src and what the detectors made of it.
func (t *sourceActivityTable) record(src detector.Source, res detector.Result, now time.Time) {
	if int(src) >= len(t.bySource) {
		return
	}
	c := &t.bySource[src]
	c.lines.Add(1)
	before := c.lastLine.Swap(now.Unix())
	switch {
	case res.Matched:
		c.events.Add(1)
		c.lastEvent.Store(now.Unix())
		c.unknownForm.Store(0)
		c.noAddress.Store(0)
		t.mu.Lock()
		if t.service == nil {
			t.service = make(map[string]int64)
		}
		t.service[res.Verdict.Service] = now.Unix()
		t.mu.Unlock()
	case res.Reject != detector.RejectNone:
		c.rejected.Add(1)
		switch res.Reject {
		case detector.RejectUnsupportedForm:
			// A client that puts a line break into its user name can write whole false lines. They
			// come in one write after the line of the program itself, so only a line with nothing
			// before it counts as a changed format.
			if now.Unix()-before >= ownWriteGap {
				c.unknownForm.Add(1)
			}
		case detector.RejectAmbiguousPeer:
			c.noAddress.Add(1)
		}
	}
}

// skipped notes a line that was too long to be parsed: what follows it can belong to it.
func (t *sourceActivityTable) skipped(src detector.Source, now time.Time) {
	t.bySource[src].lastLine.Store(now.Unix())
}

// snapshot returns the sources that gave at least one line; nil when none did.
func (t *sourceActivityTable) snapshot() map[string]SourceActivity {
	var out map[string]SourceActivity
	for i := range t.bySource {
		c := &t.bySource[i]
		if c.lines.Load() == 0 {
			continue
		}
		if out == nil {
			out = make(map[string]SourceActivity)
		}
		out[detector.Source(i).String()] = SourceActivity{ // #nosec G115 -- i < SourceCount
			Lines: c.lines.Load(), Events: c.events.Load(), Rejected: c.rejected.Load(),
			LastLine: c.lastLine.Load(), LastEvent: c.lastEvent.Load(),
		}
	}
	return out
}

// services returns the time of the last event per service; nil when there was none.
func (t *sourceActivityTable) services() map[string]int64 {
	t.mu.Lock()
	defer t.mu.Unlock()
	if len(t.service) == 0 {
		return nil
	}
	out := make(map[string]int64, len(t.service))
	for k, v := range t.service {
		out[k] = v
	}
	return out
}
