// =============================================================================
// NFTBan v1.186.0 - Roundcube webmail auth-failure detector (DirectAdmin-only claim)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
//
// meta:name="roundcube_detector"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-14"
// meta:description="Signal-based Roundcube webmail interactive auth-failure detection from the Roundcube userlogins.log (log_logins=true). OWNS ONLY the webmail auth_failure event class on that log (source=roundcube, reason 5003) — disjoint from dovecot IMAP/POP3 brute (which logs webmail-proxied logins as rip=localhost = wrong IP), from WebAuth (HTTP 401/wp-login), and from BotScan web_abuse. Matches ONLY 'Failed login for ... from <IP> ...'; 'Successful login ...' never produces a verdict. Contains a MANDATORY public-IP-only guard: never bans loopback/RFC1918/link-local/ULA/multicast/unspecified/malformed IPs, so the fleet-wide binary is safe on proxied panels (cPanel/Plesk) that may log 127.0.0.1, and the dovecot rip=localhost webmail mirror is auto-neutralized. v1.186 claims DirectAdmin/OpenLiteSpeed coverage only (Gate-0 captured); cPanel (per-user log discovery) and Plesk are deferred."
//
// Captured DA sample format (2026-06-14):
//   [14-Jun-2026 10:54:37 +0000]: <0a1b2c3d> Failed login for user@dom from 192.0.2.122 in session 0a1b2c3d4e5f6789 (error: 0)
//   Successful variant (NEVER matched): Successful login for user (ID: 1) from <IP> in session <sid>
//
// meta:inventory.files="roundcube.go"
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

// scoreRoundcubeAuthFail — a failed webmail login is a real credential attempt
// (same risk class as an SSH failed-password, scoreDelta 15). With the scorer
// TempBan threshold at 45, ~3 sustained failures in-window ban; isolated typos do
// not. (Future: make config-tunable via the module, like the webauth scores.)
const scoreRoundcubeAuthFail = 15

// RoundcubeDetector detects webmail interactive auth failures in the Roundcube
// userlogins.log. It owns ONLY the auth_failure event class on that log.
type RoundcubeDetector struct {
	sigFailed     []byte // "Failed login for " — the only line shape we match
	sigSuccess    []byte // "Successful login" — prefilter only
	sigSuccessFor []byte // "Successful login for " — v1.238 success phrase (position-checked)
	sigFrom       []byte // " from " — precedes the client IP
	sigInSession  []byte // " in session " — the IP is the token immediately before the LAST one
}

// NewRoundcubeDetector creates a new Roundcube webmail-auth detector.
func NewRoundcubeDetector() *RoundcubeDetector {
	return &RoundcubeDetector{
		sigFailed:     []byte("Failed login for "),
		sigSuccess:    []byte("Successful login"),
		sigSuccessFor: []byte("Successful login for "),
		sigFrom:       []byte(" from "),
		sigInSession:  []byte(" in session "),
	}
}

// Name returns the detector identifier.
func (d *RoundcubeDetector) Name() string {
	return "roundcube"
}

// isPublicLoginIP reports whether addr is a public, bannable client address.
// MANDATORY guard (v1.186): a webmail source must NEVER ban a non-routable IP —
// loopback (127.0.0.0/8, ::1), RFC1918 + RFC4193 ULA (IsPrivate), link-local
// (169.254/16, fe80::/10), multicast, or unspecified. IsGlobalUnicast() already
// excludes loopback/link-local/multicast/unspecified; !IsPrivate() excludes
// RFC1918 and ULA. Invalid addrs are rejected by the !IsValid check.
func isPublicLoginIP(addr netip.Addr) bool {
	return addr.IsValid() && addr.IsGlobalUnicast() && !addr.IsPrivate()
}

// roundcubeExtractIP returns the client IP from a Roundcube userlogins line
// "... Failed login for <user> from <IP> in session <sid> (error: N)".
// v1.239 (BUG-LOGINMON-ROUNDCUBE-VSFTPD-PROFTPD-DA-PARSER-LEVEL-SPOOF): the IP is the token
// right before the LAST " in session " and it must follow " from "; the username comes
// before both, so it can no longer choose the address (it used to be the FIRST " in
// session", and a first-" from " fallback). On a proxied panel that logs
// "from 127.0.0.1 (X-Forwarded-For: <ip>)" the token is the parenthetical close: no IP.
func (d *RoundcubeDetector) roundcubeExtractIP(line []byte) (netip.Addr, bool) {
	si := bytes.LastIndex(line, d.sigInSession)
	if si <= 0 {
		return netip.Addr{}, false
	}
	seg := line[:si]
	sp := bytes.LastIndexByte(seg, ' ')
	if sp < 0 || sp+1 >= len(seg) || !bytes.HasSuffix(seg[:sp], []byte(" from")) {
		return netip.Addr{}, false
	}
	return parsePeer(seg[sp+1:])
}

// roundcubePhrase returns the message from where the login phrase may start: after a
// "[date]: " header (only a bracketed header counts, so a ": " inside a username is never
// taken as one) and, when the message does not open with a phrase, after one leading token
// (the session id, e.g. "<s>"). nil when neither position holds a phrase.
func (d *RoundcubeDetector) roundcubePhrase(line []byte) []byte {
	msg := line
	if tag, m, ok := messageAfterTag(line); ok && len(tag) > 1 && tag[0] == '[' && tag[len(tag)-1] == ']' {
		msg = m
	}
	if bytes.HasPrefix(msg, d.sigFailed) || bytes.HasPrefix(msg, d.sigSuccessFor) {
		return msg
	}
	if sp := bytes.IndexByte(msg, ' '); sp > 0 {
		return msg[sp+1:]
	}
	return nil
}

// accepts: the two Roundcube logs, each with its own parser.
func (d *RoundcubeDetector) accepts(src Source) bool {
	return src == SourceRoundcube || src == SourceRoundcubeErrors
}

func (d *RoundcubeDetector) detectSource(src Source, line []byte) Result {
	switch src {
	case SourceRoundcube:
		return d.detect(line)
	case SourceRoundcubeErrors:
		return d.detectErrors(line)
	}
	return Result{}
}

// Detect parses a Roundcube userlogins line (diagnostics and tests).
func (d *RoundcubeDetector) Detect(line []byte) (Verdict, bool) {
	r := d.detect(line)
	return r.Verdict, r.Matched
}

// detect matches Roundcube failed-login events (and, v1.238, confirmed successful logins)
// with a PUBLIC client IP.
func (d *RoundcubeDetector) detect(line []byte) Result {
	// Prefilter: only lines that can be a login result.
	if !bytes.Contains(line, d.sigFailed) && !bytes.Contains(line, d.sigSuccess) {
		return Result{}
	}
	// v1.238: classify by POSITION, not by substring. The phrase must open the message
	// (after the "[date]: " header and an optional session token). The username is
	// client-chosen and comes after the phrase, so "Failed login for Successful login..."
	// is a failure (the old substring hard stop let such a username evade detection) and a
	// username can never turn a failure into a success.
	phrase := d.roundcubePhrase(line)
	if bytes.HasPrefix(phrase, d.sigSuccessFor) {
		addr, ok := d.roundcubeExtractIP(line)
		if !ok || !isPublicLoginIP(addr) {
			return Result{}
		}
		return matched(Verdict{IP: addr, Reason: ReasonRoundcubeAuthFail, Service: "roundcube", Success: true})
	}
	if !bytes.HasPrefix(phrase, d.sigFailed) {
		return Result{}
	}

	// The session is written after everything the client can choose.
	body := phrase[len(d.sigFailed):]
	si := bytes.LastIndex(body, d.sigInSession)
	if si < 0 {
		return rejected(RejectAmbiguousPeer)
	}
	addr, user, _, ok := rcPeer(body[:si])
	if !ok {
		return rejected(RejectAmbiguousPeer) // recognised failure, no single server-written peer
	}
	if !rcWrongPassword(body[si:]) {
		return Result{} // the mail server was not reached
	}

	// MANDATORY public-IP-only guard (a proxied panel logs 127.0.0.1: safe no-op).
	if !isPublicLoginIP(addr) {
		return Result{}
	}

	// v1.241 (owner GO 2026-12-23): webmail userlogins.log attribution is not trustworthy — an
	// unauthenticated client can place a chosen address in the logged line — so a Roundcube
	// failure is reported but never enforces. AlertOnly keeps it out of the scorer entirely.
	return matched(Verdict{
		IP:         addr,
		Format:     FormatRoundcubeLogins,
		Reason:     ReasonRoundcubeAuthFail,
		ScoreDelta: scoreRoundcubeAuthFail,
		User:       string(user),
		Service:    "roundcube",
		AlertOnly:  true,
	})
}

// rcPeer finds the address that Roundcube wrote after " from ". The user name before it and the
// X-Forwarded-For text after it come from the client, so a second place " from ADDRESS" makes
// the line ambiguous (v1.243). user is the text before the address, rest the text after it.
func rcPeer(body []byte) (addr netip.Addr, user, rest []byte, ok bool) {
	at := -1
	for off := 0; ; {
		i := bytes.Index(body[off:], rcErrFrom)
		if i < 0 {
			break
		}
		p := off + i
		if rcMaybeAddress(body[p+len(rcErrFrom):]) {
			if at >= 0 {
				return netip.Addr{}, nil, nil, false
			}
			at = p
		}
		off = p + 1 // the space after one address can begin the next place
	}
	if at < 0 || bytes.Contains(body[:at], rcErrForward) {
		return netip.Addr{}, nil, nil, false // none, or only in the text of the client
	}
	tok := body[at+len(rcErrFrom):]
	if sp := bytes.IndexByte(tok, ' '); sp >= 0 {
		tok, rest = tok[:sp], tok[sp:]
	}
	addr, ok = parsePeer(bytes.TrimSuffix(tok, []byte(".")))
	return addr, body[:at], rest, ok
}

// rcMaybeAddress: the next word is an address, also with marks around it. A place counted too
// much refuses the line; a place that is missed could give a wrong address.
func rcMaybeAddress(tok []byte) bool {
	if sp := bytes.IndexAny(tok, " \t"); sp >= 0 {
		tok = tok[:sp]
	}
	_, ok := parsePeer(bytes.TrimRight(bytes.TrimLeft(tok, "([<\"'"), ".,;)]>\"'"))
	return ok
}

// rcWrongPassword reads the "(error: N)" at the end of a userlogins line. Measured with 1.6.22
// and 1.7.7: -1 is a refused login, -2 a mail server that was not reached. 0 is kept from the
// first captured form, and a line without the part counts as before.
func rcWrongPassword(end []byte) bool {
	i := bytes.LastIndex(end, []byte("(error: "))
	if i < 0 {
		return true
	}
	code := bytes.TrimSpace(end[i+len("(error: "):])
	return bytes.Equal(code, []byte("-1)")) || bytes.Equal(code, []byte("0)"))
}
