// =============================================================================
// NFTBan v1.239 - LoginMon input sources and per-source detector routing
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: A log line is parsed only by the detectors that own the source it came from.
//
// meta:name="detector_source"
// meta:type="package"
// meta:version="1.239.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-02"
// meta:description="v1.239 BUG-LOGINMON-DETECTORS-RUN-ON-EVERY-SOURCE-CROSS-SOURCE-BAN-INJECTION: every watcher passes its source; Registry.DetectFrom runs only the detectors that accept that source, and on the tagged journal source only the detector that owns the program tag. A recognised failure line without one unambiguous server-written peer is rejected (RejectAmbiguousPeer) before it can score; an auth-failure phrase under a missing or foreign tag is rejected (RejectUntagged)."
//
// meta:inventory.files="source.go"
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

// Source identifies where a log line came from. The caller (the watcher) knows it;
// the line text never decides it.
type Source uint8

const (
	// SourceNone is the zero value: no detector accepts it.
	SourceNone Source = iota
	// SourceJournal is the systemd journal, one entry rendered as "<program>[<pid>]: <message>".
	// SYSLOG_IDENTIFIER (the program) selects the parser; the module confirms provenance
	// from journald's trusted fields before a verdict may score.
	SourceJournal
	// SourceEximMainlog is exim's own mainlog file (dedicated: provenance by file).
	SourceEximMainlog
	// SourcePostfixFile is postfix's own maillog_file written by postlogd (dedicated).
	SourcePostfixFile
	// SourceDirectAdmin is DirectAdmin login.log / security.log (dedicated).
	SourceDirectAdmin
	// SourcePleskPanel is /var/log/plesk/panel.log (dedicated).
	SourcePleskPanel
	// SourceCPanelAccess is /usr/local/cpanel/logs/access_log (dedicated).
	SourceCPanelAccess
	// SourceWebAccess is a web server access log (dedicated).
	SourceWebAccess
	// SourceRoundcube is the Roundcube userlogins log (dedicated).
	SourceRoundcube
	// SourceVsftpdFile is vsftpd's own log file (dedicated).
	SourceVsftpdFile
	// SourceProftpdFile is proftpd's own log file (dedicated).
	SourceProftpdFile
	// SourceEVE is Suricata EVE JSON. Owner 2026-12-02: excluded from the LoginMon
	// detectors (no detector accepts it).
	SourceEVE
	// SourceDovecotFile is Dovecot's own log file (log_path / info_log_path set to a
	// dedicated file, v1.240): provenance by file, Dovecot lines only.
	SourceDovecotFile
	// SourceRoundcubeErrors is the Roundcube errors.log (dedicated, v1.243, alert-only).
	SourceRoundcubeErrors

	// SourceCount is the number of sources; it stays last.
	SourceCount
)

var sourceNames = map[Source]string{
	SourceNone: "none", SourceJournal: "journal", SourceEximMainlog: "exim_mainlog",
	SourcePostfixFile: "postfix_file", SourceDirectAdmin: "directadmin_log",
	SourcePleskPanel: "plesk_panel", SourceCPanelAccess: "cpanel_access",
	SourceWebAccess: "web_access", SourceRoundcube: "roundcube_log",
	SourceVsftpdFile: "vsftpd_file", SourceProftpdFile: "proftpd_file", SourceEVE: "eve",
	SourceDovecotFile: "dovecot_file", SourceRoundcubeErrors: "roundcube_errors",
}

// String returns the stable source name used in logs and tests.
func (s Source) String() string {
	if n, ok := sourceNames[s]; ok {
		return n
	}
	return "unknown"
}

// ParseSource maps a stable source name (Source.String) back to the Source.
func ParseSource(name string) (Source, bool) {
	for s, n := range sourceNames {
		if n == name && s != SourceNone {
			return s, true
		}
	}
	return SourceNone, false
}

// Reject says why a recognised authentication line produced no verdict.
type Reject uint8

const (
	// RejectNone: no rejection (either a verdict, or the line is not an auth line).
	RejectNone Reject = iota
	// RejectAmbiguousPeer: the line is a recognised failure of its service, but the
	// server-written peer field is missing, does not parse, or is not unique.
	RejectAmbiguousPeer
	// RejectUntagged: the message starts with a known failure phrase, but the line
	// carries no program tag or the tag of another program.
	RejectUntagged
	// RejectUnsupportedForm: the line begins like a failed login, but its form is not known
	// (v1.243, Roundcube errors log), or it has no rule in Formats.
	RejectUnsupportedForm
)

// Result is the outcome of routing one line.
type Result struct {
	Verdict Verdict // valid only when Matched
	Matched bool
	Reject  Reject // set only when !Matched and the line was an auth candidate
}

// sourceDetector is implemented by every registered detector.
type sourceDetector interface {
	Detector
	// accepts reports whether this detector parses lines of src (fixed table).
	accepts(src Source) bool
	// detectSource parses one line of src.
	detectSource(src Source, line []byte) Result
}

func matched(v Verdict) Result { return Result{Verdict: v, Matched: true} }
func rejected(r Reject) Result { return Result{Reject: r} }
func fromBool(v Verdict, ok bool) Result {
	if ok {
		return matched(v)
	}
	return Result{}
}

// DetectFrom runs only the detectors that accept src, in registration order. The first
// verdict, ambiguous-peer or unsupported-form rejection wins. An untagged rejection is returned only when no
// detector claimed the line, so a genuine line of one service is never counted as
// "untagged" by another. v1.243: a failure verdict whose format has no rule in Formats for src
// is refused here as an unsupported form, before anything can score it.
func (r *Registry) DetectFrom(src Source, line []byte) Result {
	var untagged bool
	for _, d := range r.detectors {
		sd, ok := d.(sourceDetector)
		if !ok || !sd.accepts(src) {
			continue
		}
		res := sd.detectSource(src, line)
		if res.Matched && !res.Verdict.Success && !listed(res.Verdict.Format, src) {
			return rejected(RejectUnsupportedForm)
		}
		if res.Matched || res.Reject == RejectAmbiguousPeer || res.Reject == RejectUnsupportedForm {
			return res
		}
		if res.Reject == RejectUntagged {
			untagged = true
		}
	}
	if untagged {
		return rejected(RejectUntagged)
	}
	return Result{}
}

// syslogTag splits "<header> <program>[<pid>]: <message>" (classic syslog, RFC 3339 syslog,
// journal short-iso, or the module's journal rendering "<program>[<pid>]: <message>") into
// the program name and the message. The header ends at the FIRST ": " (no timestamp format
// in use contains ": "); the program is the last space-separated token of the header with
// an optional "[pid]" removed. ok is false when the line has no ": " or the token is not a
// program name (letters, digits, "._/-@", starting with a letter).
func syslogTag(line []byte) (program, msg []byte, ok bool) {
	hdr, m, found := messageAfterTag(line)
	if !found {
		return nil, nil, false
	}
	tok := hdr
	if sp := bytes.LastIndexByte(hdr, ' '); sp >= 0 {
		tok = hdr[sp+1:]
	}
	if lb := bytes.IndexByte(tok, '['); lb >= 0 {
		if !bytes.HasSuffix(tok, []byte("]")) {
			return nil, nil, false
		}
		tok = tok[:lb]
	}
	if len(tok) == 0 || !isAlpha(tok[0]) {
		return nil, nil, false
	}
	for _, c := range tok {
		if !isAlpha(c) && !(c >= '0' && c <= '9') && c != '.' && c != '_' && c != '/' && c != '-' && c != '@' {
			return nil, nil, false
		}
	}
	return tok, m, true
}

func isAlpha(c byte) bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }

// parsePeer parses a server-written peer token. Surrounding brackets are not accepted
// here; callers slice them off.
func parsePeer(tok []byte) (netip.Addr, bool) {
	if len(tok) == 0 {
		return netip.Addr{}, false
	}
	a, err := netip.ParseAddr(string(tok))
	if err != nil {
		return netip.Addr{}, false
	}
	return a, true
}
