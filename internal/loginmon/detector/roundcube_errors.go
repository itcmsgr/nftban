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
// meta:description="One line form, captured from Roundcube 1.7 on DirectAdmin: [date]: <session> IMAP Error: Login failed for USER against HOST from IP[ (X-Forwarded-For: ...)]. AUTHENTICATE PLAIN: Authentication failed. in FILE ... The user name and the X-Forwarded-For text are chosen by the client. The address is the token after the only  against HOST from ; a line with a second  against  is rejected. X-Forwarded-For is never used. Only the reason Authentication failed counts."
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

import "bytes"

var (
	rcErrFailed  = []byte("IMAP Error: Login failed for ")
	rcErrAgainst = []byte(" against ")
	rcErrFrom    = []byte(" from ")
	rcErrReason  = []byte("Authentication failed.")
	rcErrHeadEnd = []byte("]: ")
)

// detectErrors parses one line of errors.log.
//
// What Roundcube writes: the header, the phrase, " against HOST from IP" and the reason of the
// IMAP server. What a client can influence: the user name (before " against ") and the
// X-Forwarded-For text (after the address). A user name with a line break could still write a
// whole false line, so a failure from this file never bans (AlertOnly).
func (d *RoundcubeDetector) detectErrors(line []byte) Result {
	if len(line) == 0 || line[0] != '[' {
		return Result{}
	}
	h := bytes.Index(line, rcErrHeadEnd)
	if h < 0 {
		return Result{}
	}
	msg := line[h+len(rcErrHeadEnd):]
	if len(msg) > 0 && msg[0] == '<' { // session token
		sp := bytes.IndexByte(msg, ' ')
		if sp < 0 {
			return Result{}
		}
		msg = msg[sp+1:]
	}
	if !bytes.HasPrefix(msg, rcErrFailed) {
		return Result{} // another error of Roundcube
	}
	body := msg[len(rcErrFailed):]
	if bytes.Count(body, rcErrAgainst) != 1 {
		return rejected(RejectAmbiguousPeer)
	}
	a := bytes.Index(body, rcErrAgainst)
	user, after := body[:a], body[a+len(rcErrAgainst):]
	f := bytes.Index(after, rcErrFrom)
	if f <= 0 || bytes.IndexByte(after[:f], ' ') >= 0 {
		return rejected(RejectAmbiguousPeer) // the host is one word
	}
	peer := after[f+len(rcErrFrom):]
	sp := bytes.IndexByte(peer, ' ')
	if sp < 0 {
		return rejected(RejectAmbiguousPeer)
	}
	tok, reason := peer[:sp], peer[sp:]
	if !bytes.Contains(reason, rcErrReason) {
		return Result{} // connection limit, server not reachable: no wrong password
	}
	addr, ok := parsePeer(bytes.TrimSuffix(tok, []byte(".")))
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	if !isPublicLoginIP(addr) {
		return Result{} // a proxy in front of the panel
	}
	return matched(Verdict{
		IP:         addr,
		Reason:     ReasonRoundcubeAuthFail,
		ScoreDelta: scoreRoundcubeAuthFail,
		User:       string(user),
		Service:    "roundcube",
		AlertOnly:  true,
	})
}
