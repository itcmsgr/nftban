// =============================================================================
// NFTBan v1.243 - Roundcube errors.log: failed webmail logins
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Parse the line that Roundcube writes for a failed IMAP login. Alert-only.
//
// meta:name="detector_roundcube_errors"
// meta:type="package"
// meta:version="1.243.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Two line forms. Since Roundcube 1.4 (captured from 1.6.22 on Plesk and 1.7.7 on DirectAdmin): [date]: [<session> ]IMAP Error: Login failed for USER against HOST from IP[ (X-Forwarded-For: ...)]. REASON in FILE ... Up to 1.3 (from its source): the same without  against HOST. The user name and the X-Forwarded-For text are chosen by the client, so a line with more than one  from ADDRESS  is rejected, never guessed. X-Forwarded-For is never used. Only a wrong password counts; connection limits and other known errors of the mail server are no login failures; an unknown form is reported as unsupported."
//
// meta:inventory.files="roundcube_errors.go"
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
	"time"
)

var (
	rcErrPrefix  = []byte("IMAP Error: ")
	rcErrFailed  = []byte("IMAP Error: Login failed for ")
	rcErrAgainst = []byte(" against ")
	rcErrFrom    = []byte(" from ")
	rcErrForward = []byte("(X-")
	rcErrFile    = []byte(" in /")
	rcErrParen   = []byte("). ")
	rcErrHeadEnd = []byte("]: ")
	rcErrWrong   = []byte("authentication failed")
)

// rcErrLike: how a line of a failed login can begin, in lower case.
var rcErrLike = [][]byte{[]byte("login failed"), []byte("failed login"), []byte("authentication failed")}

// rcErrOperational: answers of the mail server that say nothing about the password.
var rcErrOperational = [][]byte{
	[]byte("maximum number of connections"), []byte("too many"), []byte("limit"),
	[]byte("could not connect"), []byte("connection refused"), []byte("connection closed"), []byte("connection reset"),
	[]byte("timed out"), []byte("timeout"), []byte("greeting"), []byte("starttls"),
	[]byte("temporary"), []byte("unavailable"), []byte("internal error"),
}

// detectErrors parses one line of the errors log.
//
// What a client can influence: the user name (before the address) and the X-Forwarded-For text
// (after it). A user name with a line break could still write a whole false line, so a failure
// from this file never bans (AlertOnly).
func (d *RoundcubeDetector) detectErrors(line []byte) Result {
	_, _, msg, ok := rcHeader(line)
	if !ok {
		if bytes.Contains(line, rcErrFailed) {
			return rejected(RejectUnsupportedForm) // the login text without the known header
		}
		return Result{}
	}
	if !bytes.HasPrefix(msg, rcErrFailed) {
		if rcErrLooksLikeFailure(msg) {
			return rejected(RejectUnsupportedForm)
		}
		return Result{} // another error of Roundcube
	}
	body := msg[len(rcErrFailed):]
	if !bytes.Contains(body, rcErrFrom) {
		return rejected(RejectUnsupportedForm)
	}
	addr, user, rest, ok := rcPeer(body)
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	format := FormatRoundcubeErrors
	switch bytes.Count(body, rcErrAgainst) {
	case 0: // Roundcube up to 1.3
		format = FormatRoundcubeErrors13
	case 1:
		a := bytes.Index(user, rcErrAgainst)
		if a < 0 {
			return rejected(RejectAmbiguousPeer)
		}
		host := user[a+len(rcErrAgainst):]
		if len(host) == 0 || bytes.IndexByte(host, ' ') >= 0 {
			return rejected(RejectAmbiguousPeer) // the host is one word
		}
		user = user[:a]
	default:
		return rejected(RejectAmbiguousPeer)
	}
	reason := rcErrReason(rest)
	for _, w := range rcErrOperational {
		if bytes.Contains(reason, w) {
			return Result{} // no wrong password
		}
	}
	if !bytes.Contains(reason, rcErrWrong) {
		return rejected(RejectUnsupportedForm)
	}
	if !isPublicLoginIP(addr) {
		return Result{} // a proxy in front of the panel
	}
	return matched(Verdict{
		IP:         addr,
		Format:     format,
		Reason:     ReasonRoundcubeAuthFail,
		ScoreDelta: scoreRoundcubeAuthFail,
		User:       string(user),
		Service:    "roundcube",
		AlertOnly:  true,
	})
}

// rcHeader splits "[date]: <session> message". The session part is optional (Plesk has none).
func rcHeader(line []byte) (date, session, msg []byte, ok bool) {
	if len(line) == 0 || line[0] != '[' {
		return nil, nil, nil, false
	}
	h := bytes.Index(line, rcErrHeadEnd)
	if h < 0 {
		return nil, nil, nil, false
	}
	date, msg = line[1:h], line[h+len(rcErrHeadEnd):]
	if len(msg) > 0 && msg[0] == '<' {
		sp := bytes.IndexByte(msg, ' ')
		if sp < 0 {
			return nil, nil, nil, false
		}
		session, msg = msg[:sp], msg[sp+1:]
	}
	return date, session, msg, true
}

// RoundcubeEventKey returns the session token ("" when the line has none) and the time that
// Roundcube wrote (zero when it cannot be read). Both logs have the same values for one login.
func RoundcubeEventKey(line []byte) (session string, at time.Time) {
	date, tok, _, ok := rcHeader(line)
	if !ok {
		return "", time.Time{}
	}
	at, _ = time.Parse("02-Jan-2006 15:04:05 -0700", string(date)) // zero time on error
	return string(tok), at
}

// rcErrLooksLikeFailure: the message begins like a failed login of a form that is not known.
func rcErrLooksLikeFailure(msg []byte) bool {
	msg = bytes.TrimPrefix(msg, rcErrPrefix)
	if len(msg) > 32 {
		msg = msg[:32]
	}
	msg = bytes.ToLower(msg)
	for _, p := range rcErrLike {
		if bytes.HasPrefix(msg, p) {
			return true
		}
	}
	return false
}

// rcErrReason returns, in lower case, what the mail server answered: the text after the address
// and its "(X-Forwarded-For: ...)" part, up to the PHP file.
func rcErrReason(rest []byte) []byte {
	if i := bytes.LastIndex(rest, rcErrFile); i >= 0 {
		rest = rest[:i]
	}
	if i := bytes.LastIndex(rest, rcErrParen); i >= 0 {
		rest = rest[i+len(rcErrParen):]
	}
	return bytes.ToLower(rest)
}
