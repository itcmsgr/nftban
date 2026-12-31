// =============================================================================
// NFTBan v1.0.30 - High-Performance FTP Detector
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Signal-based FTP authentication failure detection
//
// meta:name="ftp_detector"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-01-12"
// meta:description="Signal-based FTP authentication failure detection"
//
// Detection Patterns:
// - Pure-FTPd: "Authentication failed for user ... [<ip>]"
// - vsftpd: "FAIL LOGIN: Client \"<ip>\""
// - ProFTPD: "USER ... no such user found from <ip>"
//
// meta:inventory.files="ftp.go"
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

// FTPDetector detects FTP authentication failures
type FTPDetector struct{}

// NewFTPDetector creates a new FTP detector
func NewFTPDetector() *FTPDetector {
	return &FTPDetector{}
}

// Name returns the detector identifier
func (d *FTPDetector) Name() string {
	return "ftp"
}

var (
	ftpPureAuthFailed = []byte("Authentication failed")
	ftpPureWarning    = []byte(" [WARNING] Authentication failed for user ")
	ftpVsftpdFail     = []byte("FAIL LOGIN: Client \"")
	ftpProNoSuchUser  = []byte("no such user found from ")
)

// accepts: pure-ftpd / proftpd / vsftpd lines from the journal (program tag + provenance),
// and vsftpd's / proftpd's own log files (one source per daemon, so one daemon's
// client-chosen text never reaches the other daemon's parser).
func (d *FTPDetector) accepts(src Source) bool {
	return src == SourceJournal || src == SourceVsftpdFile || src == SourceProftpdFile
}

// Detect tries the line as a journal/syslog line, then as a vsftpd file line, then as a
// proftpd file line (diagnostics and tests).
func (d *FTPDetector) Detect(line []byte) (Verdict, bool) {
	for _, src := range []Source{SourceJournal, SourceVsftpdFile, SourceProftpdFile} {
		if r := d.detectSource(src, line); r.Matched {
			return r.Verdict, true
		}
	}
	return Verdict{}, false
}

func (d *FTPDetector) detectSource(src Source, line []byte) Result {
	switch src {
	case SourceVsftpdFile:
		return d.vsftpd(line)
	case SourceProftpdFile:
		return d.proftpd(line)
	case SourceJournal:
	default:
		return Result{}
	}
	prog, msg, ok := syslogTag(line)
	if ok {
		switch {
		case bytes.HasPrefix(prog, []byte("pure-ftpd")):
			return d.pureftpd(msg)
		case bytes.Equal(prog, []byte("vsftpd")):
			return d.vsftpd(msg)
		case bytes.Equal(prog, []byte("proftpd")):
			return d.proftpd(msg)
		}
	}
	if isPureFTPdFailure(line) {
		return rejected(RejectUntagged)
	}
	if _, m, ok := messageAfterTag(line); ok && isPureFTPdFailure(m) {
		return rejected(RejectUntagged)
	}
	return Result{}
}

func ftpVerdict(addr netip.Addr, service string, format FormatID) Result {
	return matched(Verdict{IP: addr, Format: format, Reason: ReasonFTPAuthFail, ScoreDelta: 15, Service: service})
}

// isPureFTPdFailure: "(<logname>@<ip>) [WARNING] Authentication failed for user [<u>]".
func isPureFTPdFailure(msg []byte) bool {
	if !bytes.HasPrefix(msg, []byte("(")) {
		return false
	}
	cl := bytes.IndexByte(msg, ')')
	return cl > 0 && bytes.HasPrefix(msg[cl+1:], ftpPureWarning)
}

// pureftpd: the peer is in the connection prefix "(<logname>@<ip>)" that STARTS the message
// (logname is "?" on a failed login). The username "[<u>]" comes later and is never read.
// v1.239: the old "last [ip]" fallback is removed (the last bracket is the username).
func (d *FTPDetector) pureftpd(msg []byte) Result {
	if !bytes.Contains(msg, ftpPureAuthFailed) {
		return Result{}
	}
	if !isPureFTPdFailure(msg) {
		return rejected(RejectAmbiguousPeer)
	}
	inner := msg[1:bytes.IndexByte(msg, ')')]
	at := bytes.LastIndexByte(inner, '@')
	if at < 0 {
		return rejected(RejectAmbiguousPeer)
	}
	addr, ok := parsePeer(inner[at+1:])
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	return ftpVerdict(addr, "pure-ftpd", FormatPureFTPd)
}

// vsftpd: "[pid N] [<u>] FAIL LOGIN: Client "<ip>"" (own file, or after a vsftpd tag). The
// peer is the LAST `FAIL LOGIN: Client "` value and its closing quote must end the line or be
// followed by ", " (the username comes BEFORE it). v1.239: was the first occurrence.
func (d *FTPDetector) vsftpd(t []byte) Result {
	ci := bytes.LastIndex(t, ftpVsftpdFail)
	if ci < 0 {
		return Result{}
	}
	// v1.241: a second `: Client "` means client text (an FTP command, a file name, an anonymous
	// password or the username) was logged in the same line: no trustworthy peer.
	if bytes.Count(t, []byte(": Client \"")) != 1 {
		return rejected(RejectAmbiguousPeer)
	}
	rest := t[ci+len(ftpVsftpdFail):]
	q := bytes.IndexByte(rest, '"')
	if q <= 0 {
		return rejected(RejectAmbiguousPeer)
	}
	after := bytes.TrimRight(rest[q+1:], "\r\n")
	if len(after) != 0 && !bytes.HasPrefix(after, []byte(", ")) {
		return rejected(RejectAmbiguousPeer)
	}
	addr, ok := parsePeer(rest[:q])
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	return ftpVerdict(addr, "vsftpd", FormatVsftpd)
}

// proftpd: "<srv> (<host>[<ip>]) - USER <u>: no such user found from <host> [<ip>] to <l>"
// or "<srv> (<host>[<ip>]) - USER <u> (Login failed): ...". The peer is read from the
// session prefix "(<host>[<ip>])" (the first "(" in the text: the server writes it before
// the client-chosen USER). Without that prefix only the strict tail "no such user found
// from <tok> [<ip>][ to <addr>]" that ENDS the text is used. v1.239: the "last from" and
// "last [ip]" fallbacks are removed (both can land in the USER text).
func (d *FTPDetector) proftpd(t []byte) Result {
	low := bytes.ToLower(t)
	var format FormatID
	switch {
	case bytes.Contains(low, []byte("no such user")):
		format = FormatProftpdNoUser
	case bytes.Contains(low, []byte("login failed")):
		format = FormatProftpdLoginFailed
	case bytes.Contains(low, []byte("authentication failed")):
		format = FormatProftpdAuthFailed
	default:
		return Result{}
	}
	head := t
	if u := bytes.Index(t, []byte("USER ")); u >= 0 {
		head = t[:u] // v1.243: a "(" in the user name does not open the session prefix
	}
	if op := bytes.IndexByte(head, '('); op >= 0 {
		if cl := bytes.IndexByte(t[op:], ')'); cl > 0 {
			inner := t[op+1 : op+cl]
			if lb := bytes.LastIndexByte(inner, '['); lb >= 0 && bytes.HasSuffix(inner, []byte("]")) {
				if addr, ok := parsePeer(inner[lb+1 : len(inner)-1]); ok {
					return ftpVerdict(addr, "proftpd", format)
				}
			}
		}
	}
	if addr, ok := proftpdTail(t); ok {
		return ftpVerdict(addr, "proftpd", format)
	}
	return rejected(RejectAmbiguousPeer)
}

// proftpdTail parses "no such user found from <tok>[ [<ip>]][ to <addr>]" at the END of t.
func proftpdTail(t []byte) (netip.Addr, bool) {
	li := bytes.LastIndex(t, ftpProNoSuchUser)
	if li < 0 {
		return netip.Addr{}, false
	}
	f := bytes.Fields(t[li+len(ftpProNoSuchUser):])
	if len(f) == 0 {
		return netip.Addr{}, false
	}
	peer := f[0]
	f = f[1:]
	if len(f) > 0 && bytes.HasPrefix(f[0], []byte("[")) && bytes.HasSuffix(f[0], []byte("]")) {
		peer = f[0][1 : len(f[0])-1]
		f = f[1:]
	}
	if len(f) == 2 && bytes.Equal(f[0], []byte("to")) {
		f = f[2:]
	}
	if len(f) != 0 {
		return netip.Addr{}, false
	}
	return parsePeer(peer)
}
