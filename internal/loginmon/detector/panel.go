// =============================================================================
// NFTBan v1.0.30 - High-Performance Panel Detector (DirectAdmin/cPanel/Plesk)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Signal-based control panel authentication failure detection
//
// meta:name="panel_detector"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-01-12"
// meta:description="Signal-based control panel authentication failure detection"
//
// Detection Patterns:
// - DirectAdmin: "FAILED LOGIN ... IP=<ip>"
// - cPanel: "FAILED LOGIN ... ip=<ip>"
// - Plesk: "Authentication failed for ... from <ip>"
//
// meta:inventory.files="panel.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

import (
	"bytes"
	"net/netip"
)

// PanelDetector detects control panel authentication failures
type PanelDetector struct{}

// NewPanelDetector creates a new panel detector
func NewPanelDetector() *PanelDetector {
	return &PanelDetector{}
}

// Name returns the detector identifier
func (d *PanelDetector) Name() string {
	return "panel"
}

// One failed panel login: the fifth reaches the ban threshold of 70 (v1.243, owner 2026-12-31;
// it was 20 with a threshold of 45, the third).
const scorePanelFail = 14

var (
	panelFailedLoginUpper = []byte("FAILED LOGIN")
	panelFailedLoginLow   = []byte("failed login")
	panelPleskAttempt     = []byte("Failed login attempt")
	panelFromIP           = []byte("from IP ")
	panelPostLogin        = []byte("POST /login/")
)

// accepts: each panel log is its own dedicated file.
func (d *PanelDetector) accepts(src Source) bool {
	return src == SourceDirectAdmin || src == SourcePleskPanel || src == SourceCPanelAccess
}

// Detect tries the line as a DirectAdmin, Plesk panel.log and cPanel access_log line
// (diagnostics and tests).
func (d *PanelDetector) Detect(line []byte) (Verdict, bool) {
	for _, src := range []Source{SourceDirectAdmin, SourcePleskPanel, SourceCPanelAccess} {
		if r := d.detectSource(src, line); r.Matched {
			return r.Verdict, true
		}
	}
	return Verdict{}, false
}

func (d *PanelDetector) detectSource(src Source, line []byte) Result {
	switch src {
	case SourceDirectAdmin:
		if r := d.detectDirectAdmin(line); r.Matched || r.Reject != RejectNone {
			return r
		}
		// v1.238: DirectAdmin confirmed success, after every failure check.
		return fromBool(d.detectDASuccess(line))
	case SourcePleskPanel:
		return d.detectPlesk(line)
	case SourceCPanelAccess:
		return d.detectCPanel(line)
	}
	return Result{}
}

// detectDASuccess reports DA's native "<date>: '<ip>' successful login to '<user>'" as a
// Success verdict. The message must START with the quoted IP followed by
// "' successful login to '"; the username comes after it and cannot forge that position.
func (d *PanelDetector) detectDASuccess(line []byte) (Verdict, bool) {
	_, msg, ok := messageAfterTag(line)
	if !ok || len(msg) < 2 || msg[0] != '\'' {
		return Verdict{}, false
	}
	q := bytes.IndexByte(msg[1:], '\'')
	if q <= 0 || !bytes.HasPrefix(msg[1+q:], []byte("' successful login to '")) {
		return Verdict{}, false
	}
	addr, err := netip.ParseAddr(string(msg[1 : 1+q]))
	if err != nil {
		return Verdict{}, false
	}
	return Verdict{IP: addr, Reason: ReasonDirectAdminLogin, Service: "directadmin", Success: true}, true
}

// daMessage returns DA's message: the line itself when it starts with the quoted IP, else
// the text after the "<date>: " header.
func daMessage(line []byte) []byte {
	if len(line) > 0 && line[0] == '\'' {
		return line
	}
	if _, m, ok := messageAfterTag(line); ok {
		return m
	}
	return nil
}

// detectDirectAdmin handles DirectAdmin login failures (own log files only):
//   - native: "<date>: '<ip>' N failed login attempts. Account '<user>'" — the peer is the
//     quoted IP that STARTS the message; the account name comes later;
//   - legacy: "... FAILED LOGIN ... IP=<ip>" (format UNVERIFIED on a live host) — used only
//     when the line carries exactly ONE "ip=" (any case); otherwise ambiguous.
func (d *PanelDetector) detectDirectAdmin(line []byte) Result {
	low := bytes.ToLower(line)
	if !bytes.Contains(low, panelFailedLoginLow) {
		return Result{}
	}
	if msg := daMessage(line); len(msg) > 1 && msg[0] == '\'' {
		q := bytes.IndexByte(msg[1:], '\'')
		if q > 0 {
			if addr, ok := parsePeer(msg[1 : 1+q]); ok {
				user := ""
				if idx := bytes.Index(msg, []byte("Account '")); idx != -1 {
					u := msg[idx+len("Account '"):]
					if e := bytes.IndexByte(u, '\''); e > 0 {
						user = string(u[:e])
					}
				}
				return matched(Verdict{IP: addr, Format: FormatDirectAdmin, Reason: ReasonDirectAdminLogin, ScoreDelta: scorePanelFail, User: user, Service: "directadmin"})
			}
		}
		return rejected(RejectAmbiguousPeer)
	}
	if !bytes.Contains(line, panelFailedLoginUpper) {
		return rejected(RejectAmbiguousPeer)
	}
	if bytes.Count(low, []byte("ip=")) != 1 {
		return rejected(RejectAmbiguousPeer)
	}
	ipIdx := indexFoldASCII(line, []byte("ip=")) // INDEX_SOURCE == SLICE_SOURCE (see marker.go)
	ipb := line[ipIdx+len("ip="):]
	if end := bytes.IndexAny(ipb, " \n\r\t,;"); end >= 0 {
		ipb = ipb[:end]
	}
	addr, ok := parsePeer(ipb)
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	return matched(Verdict{IP: addr, Format: FormatDirectAdminLegacy, Reason: ReasonDirectAdminLogin, ScoreDelta: scorePanelFail, Service: "directadmin"})
}

// detectCPanel handles the cPanel access_log failure "IP - user [date] "POST /login/..." 401".
// The peer is the first field (written by cpsrvd). v1.239: the legacy "ip=" and "from "
// branches are removed; on this file they read client text.
func (d *PanelDetector) detectCPanel(line []byte) Result {
	if !bytes.Contains(line, panelPostLogin) || !bytes.Contains(line, []byte(" 401 ")) {
		return Result{}
	}
	if sp := bytes.IndexByte(line, ' '); sp > 0 {
		if addr, ok := parsePeer(line[:sp]); ok {
			return matched(Verdict{IP: addr, Format: FormatCPanelLogin, Reason: ReasonCPanelLogin, ScoreDelta: scorePanelFail, Service: "cpanel"})
		}
	}
	return rejected(RejectAmbiguousPeer)
}

// detectPlesk handles Plesk panel.log failures:
// "[date] pid:id ERR [panel] [Action Log] Failed login attempt with login '<u>' from IP <ip>".
// The peer is the "from IP <ip>" that ENDS the line (the login comes before it). v1.239: the
// generic " from " and last-"[ip]" fallbacks are removed. A "Failed login attempt" line
// without that ending is ambiguous.
func (d *PanelDetector) detectPlesk(line []byte) Result {
	low := bytes.ToLower(line)
	hasFailure := bytes.Contains(low, []byte("failed")) ||
		// v1.238: not bare "authentication" (an "Authentication succeeded" line would have
		// scored as a failure); only an explicit authentication failure phrase.
		bytes.Contains(low, []byte("authentication failed")) ||
		bytes.Contains(low, []byte("authentication failure")) ||
		bytes.Contains(low, []byte("invalid")) ||
		bytes.Contains(low, []byte("incorrect"))
	if !hasFailure {
		return Result{}
	}
	if !bytes.Contains(low, []byte("login")) && !bytes.Contains(low, []byte("log in")) && !bytes.Contains(low, []byte("authentic")) && !bytes.Contains(low, []byte("password")) {
		return Result{} // v1.243: another error of the panel says nothing about the form of its login lines
	}
	t := bytes.TrimRight(line, " \r\n")
	fi := bytes.LastIndex(t, panelFromIP)
	if fi >= 0 {
		if addr, ok := parsePeer(t[fi+len(panelFromIP):]); ok {
			user := ""
			if idx := bytes.Index(t, []byte("login '")); idx != -1 {
				u := t[idx+len("login '"):]
				if e := bytes.IndexByte(u, '\''); e > 0 {
					user = string(u[:e])
				}
			}
			// v1.243: another panel error that ends with "from IP x" has no rule in Formats: the
			// registry refuses it as an unsupported form (it scored before).
			format := FormatNone
			if bytes.Contains(t, panelPleskAttempt) {
				format = FormatPlesk
			}
			return matched(Verdict{IP: addr, Format: format, Reason: ReasonPleskLogin, ScoreDelta: scorePanelFail, User: user, Service: "plesk"})
		}
	}
	if bytes.Contains(line, panelPleskAttempt) {
		return rejected(RejectAmbiguousPeer)
	}
	return Result{}
}
