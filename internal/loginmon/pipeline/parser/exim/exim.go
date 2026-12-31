// =============================================================================
// NFTBan v1.80 - Exim parser (Phase C)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: exim
// Purpose: Parse Exim mainlog authenticator-failed lines into NormalizedEvents.
//
// meta:name="loginmon_pipeline_parser_exim"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="exim"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-09"
// meta:description="Phase C: Exim mainlog parser for the v1.80 Go pipeline"
//
// meta:inventory.files="exim.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

// Package exim implements a Parser for Exim mainlog auth-failure lines.
//
// Exim mainlog format (a sanitized sample line):
//
//	2026-04-09 04:28:42 login authenticator failed for H=([203.0.113.211]) [203.0.113.211]: 535 Incorrect authentication data (set_id=admin@example.test)
//
// The parser matches the failure line only (FailurePeer) and extracts:
//
//   - IP: the peer address Exim itself wrote, see FailurePeer. The HELO in "H=(helo) [peer]"
//     is chosen by the client and never becomes the source IP (v1.239, v1.241).
//   - Username: value inside "(set_id=...)" if present
//   - Timestamp: first 19 chars as YYYY-MM-DD HH:MM:SS
//
// # PARITY
//
// internal/loginmon/detector/mail.go calls FailurePeer too (v1.241): one implementation, so
// the two parsers cannot disagree on the peer. This parser additionally extracts set_id.
package exim

import (
	"bytes"
	"net/netip"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/pipeline/event"
)

// Exim timestamp layout (first 19 chars of mainlog line).
const eximTimestampLayout = "2006-01-02 15:04:05"

// sigFailure is what Exim writes after the authenticator name, lower case.
var sigFailure = []byte("authenticator failed for ")

// maxFailureLine: a longer line may have been cut by Exim, so its peer is not used.
const maxFailureLine = 2048

// Parser implements runtime.Parser for Exim mainlog.
type Parser struct{}

// New constructs an Exim parser.
func New() *Parser { return &Parser{} }

// Name returns the source identifier.
func (p *Parser) Name() string { return "exim" }

// Parse attempts to extract a NormalizedEvent from an Exim mainlog line.
func (p *Parser) Parse(line event.RawLine) event.ParseResult {
	addr, failure, ok := FailurePeer(line.Line)
	if !failure {
		return event.ParseResult{Outcome: event.ParseSkipped}
	}
	if !ok {
		return event.ParseResult{
			Outcome: event.ParseMalformed,
			Reason:  "authenticator failed but no unambiguous peer address",
		}
	}

	ts := parseEximTimestamp(line.Line)
	user := extractSetID(line.Line)

	return event.ParseResult{
		Outcome: event.ParseMatched,
		Event: event.NormalizedEvent{
			Source:    "exim",
			Service:   "exim_smtp",
			Reason:    event.ReasonEximAuthFail,
			SrcIP:     addr,
			Username:  user,
			Protocol:  "smtp",
			Timestamp: ts,
			Path:      line.Path,
			RawLine:   append([]byte(nil), line.Line...),
		},
	}
}

// FailurePeer reads "[<date> <time> [<zone>] [[pid]]] <name> authenticator failed for <host>..."
// (any case). failure: the line is Exim's own failed-login line, not another line that carries
// the phrase in text of the client. ok: addr is the address Exim wrote for the connection.
//
// <host> is "[ip]", "name [ip]", "(helo) [ip]" or "name (helo) [ip]", with or without "H=".
// The HELO is client text and may hold anything when helo_accept_junk_hosts is set. When it can
// be read in two ways that name different addresses, no address is returned.
func FailurePeer(line []byte) (addr netip.Addr, failure, ok bool) {
	i := bytes.Index(lowerASCII(line), sigFailure)
	if i < 0 || !isFailureHead(line[:i]) {
		return netip.Addr{}, false, false
	}
	if len(line) > maxFailureLine {
		return netip.Addr{}, true, false
	}
	rest := bytes.TrimPrefix(line[i+len(sigFailure):], []byte("H="))
	if len(rest) > 0 && rest[0] != '[' && rest[0] != '(' {
		sp := bytes.IndexByte(rest, ' ')
		if sp < 0 || !isHostName(rest[:sp]) {
			return netip.Addr{}, true, false
		}
		rest = rest[sp+1:]
	}
	if len(rest) == 0 {
		return netip.Addr{}, true, false
	}
	if rest[0] == '[' {
		addr, ok = bracketAddr(rest)
		return addr, true, ok
	}
	if rest[0] != '(' {
		return netip.Addr{}, true, false
	}
	// The peer follows the ")" that ends the HELO.
	for {
		k := bytes.Index(rest, []byte(") ["))
		if k < 0 {
			return addr, true, ok
		}
		rest = rest[k+2:]
		a, valid := bracketAddr(rest)
		if !valid {
			continue
		}
		if ok && a != addr {
			return netip.Addr{}, true, false
		}
		addr, ok = a, true
	}
}

// lowerASCII returns a copy of b in lower case with the same length, so that an offset in it is
// valid in b. bytes.ToLower can make a line longer (v1.243).
func lowerASCII(b []byte) []byte {
	out := make([]byte, len(b))
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		out[i] = c
	}
	return out
}

// isFailureHead: an optional Exim timestamp and at most one authenticator name. "ETRN" is the
// SMTP command Exim logs in the same place, followed by the client's argument.
func isFailureHead(head []byte) bool {
	f := bytes.Fields(head)
	if len(f) >= 2 && isDigits(f[0], "-") && isDigits(f[1], ":.") {
		f = f[2:]
		if len(f) > 0 && (f[0][0] == '+' || f[0][0] == '-') && isDigits(f[0][1:], "") {
			f = f[1:]
		}
		if len(f) > 0 && len(f[0]) > 2 && f[0][0] == '[' && f[0][len(f[0])-1] == ']' && isDigits(f[0][1:len(f[0])-1], "") {
			f = f[1:]
		}
	}
	if len(f) == 0 {
		return true
	}
	if len(f) > 1 || bytes.EqualFold(f[0], []byte("etrn")) {
		return false
	}
	for _, c := range f[0] { // Exim driver names: letters, digits, underscore
		if !isAlnum(c) && c != '_' {
			return false
		}
	}
	return true
}

// bracketAddr parses "[ip]" at the start of b; what follows must be the end, ":" or a space.
func bracketAddr(b []byte) (netip.Addr, bool) {
	end := bytes.IndexByte(b, ']')
	if end < 0 || (end+1 < len(b) && bytes.IndexByte([]byte(": \r\n"), b[end+1]) < 0) {
		return netip.Addr{}, false
	}
	a, err := netip.ParseAddr(string(b[1:end]))
	if err != nil {
		return netip.Addr{}, false
	}
	return a.Unmap(), true
}

func isHostName(b []byte) bool {
	for _, c := range b {
		if !isAlnum(c) && bytes.IndexByte([]byte("._-/"), c) < 0 {
			return false
		}
	}
	return len(b) > 0
}

func isDigits(b []byte, also string) bool {
	for _, c := range b {
		if (c < '0' || c > '9') && bytes.IndexByte([]byte(also), c) < 0 {
			return false
		}
	}
	return len(b) > 0
}

func isAlnum(c byte) bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// parseEximTimestamp extracts the timestamp from the first 19 chars.
func parseEximTimestamp(line []byte) time.Time {
	if len(line) < 19 {
		return time.Time{}
	}
	t, err := time.Parse(eximTimestampLayout, string(line[:19]))
	if err != nil {
		return time.Time{}
	}
	return t
}

// extractSetID extracts the username from "(set_id=user@domain)" if present.
// Returns "" if not found. This is an improvement over the legacy parser
// which does not extract set_id.
func extractSetID(line []byte) string {
	marker := []byte("(set_id=")
	idx := bytes.Index(line, marker)
	if idx < 0 {
		return ""
	}
	start := idx + len(marker)
	if start >= len(line) {
		return ""
	}
	end := bytes.IndexByte(line[start:], ')')
	if end <= 0 {
		return ""
	}
	return string(line[start : start+end])
}
