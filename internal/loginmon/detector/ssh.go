// =============================================================================
// NFTBan v1.0.30 - High-Performance SSH Detector
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Signal-based SSH authentication failure detection
//
// meta:name="ssh_detector"
// meta:type="package"
// meta:version="1.239.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-01-12"
// meta:description="Signal-based SSH authentication failure detection"
//
// Detection Patterns (message after an sshd / sshd-session / sshd-auth tag):
// - "Failed password for [invalid user ]<user> from <ip> port <n> ssh2"
// - "Invalid user <user> from <ip> port <n>"
// - "Disconnected from [authenticating user <user> |invalid user <user> ]<ip> port <n> [preauth]"
// - "Too many authentication failures for <user> from <ip> port <n> ssh2"
// - "Connection closed by authenticating user <user> <ip> port <n> [preauth]"
// - "Disconnecting authenticating|invalid user <user> <ip> port <n>: Too many authentication failures [preauth]"
// - "error: maximum authentication attempts exceeded for <user> from <ip> port <n> ssh2 [preauth]"
//
// v1.239 attribution rule (BUG-LOGINMON-SSH-INVALID-USER-IP-FROM-FIRST-FROM-USERNAME-SPOOF,
// BUG-LOGINMON-SSH-PREAUTH-INVALID-USER-LINE-MISSED-ROCKY-SSHD-SESSION):
//   - the line must carry an sshd program tag (sshd, sshd-session, sshd-auth);
//   - the failure phrase must START the message (the client-chosen username comes later);
//   - the peer is the token right before the LAST " port <digits>", and only a server
//     suffix may follow the digits (end, " ssh2", " [preauth]", " ssh2 [preauth]",
//     ": Too many authentication failures [preauth]"). For the "from" forms the token
//     must also follow " from ". The username is printed before the peer, so it can no
//     longer choose the address. A recognised failure without such a peer is rejected
//     as ambiguous (no verdict, never scored).
//
// Safety rule: the detector matches the FAILURE SIGNAL, never the authentication
// METHOD NAME. Matching "publickey" would also match
// "Accepted publickey for root from <ip> ..." and turn a successful key login
// into a ban. The "authenticating user" phrase is emitted by sshd only while
// authentication is still in progress, so it cannot appear on a success line.
//
// meta:inventory.files="ssh.go"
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

// SSHDetector detects SSH authentication failures
type SSHDetector struct{}

// NewSSHDetector creates a new SSH detector
func NewSSHDetector() *SSHDetector {
	return &SSHDetector{}
}

// Name returns the detector identifier
func (d *SSHDetector) Name() string {
	return "ssh"
}

// sshForm describes one sshd failure message shape.
type sshForm struct {
	format   FormatID // its rule in Formats
	phrase   []byte   // must start the message
	fromForm bool     // peer is written as "from <ip>"
	preauth  bool     // message must end with "[preauth]" (else it is not a failure)
	reason   uint16
	score    int16
}

var sshForms = []sshForm{
	{format: FormatSSHFailedPassword, phrase: []byte("Failed password for "), fromForm: true, reason: ReasonSSHFailedPassword, score: 10},
	{format: FormatSSHInvalidUser, phrase: []byte("Invalid user "), fromForm: true, reason: ReasonSSHInvalidUser, score: 15},
	{format: FormatSSHDisconnected, phrase: []byte("Disconnected from "), preauth: true, reason: ReasonSSHPreauth, score: 20},
	{format: FormatSSHMaxAttempts, phrase: []byte("error: maximum authentication attempts exceeded for "), fromForm: true, reason: ReasonSSHTooManyFailures, score: 30},
	{format: FormatSSHTooMany, phrase: []byte("Too many authentication failures for "), fromForm: true, reason: ReasonSSHTooManyFailures, score: 30},
	{format: FormatSSHDisconnectingAuth, phrase: []byte("Disconnecting authenticating user "), reason: ReasonSSHTooManyFailures, score: 30},
	{format: FormatSSHDisconnectingInvalid, phrase: []byte("Disconnecting invalid user "), reason: ReasonSSHTooManyFailures, score: 30},
	{format: FormatSSHConnectionClosed, phrase: []byte("Connection closed by authenticating user "), preauth: true, reason: ReasonSSHPreauth, score: 20},
	{format: FormatSSHConnectionReset, phrase: []byte("Connection reset by authenticating user "), preauth: true, reason: ReasonSSHPreauth, score: 20},
}

var (
	sshSuffixPreauth  = []byte("[preauth]")
	sshTooManySuffix  = []byte(": Too many authentication failures")
	sshInvalidUserPfx = []byte("invalid user ")
	sshAuthUserPfx    = []byte("authenticating user ")
	sshDisconnecting  = []byte("Disconnecting ")
)

// sshMaxMessage: a longer sshd message names no trustworthy peer. sshd hands syslog at most 500
// characters. A pre-auth message is escaped twice, so one username byte can take 5 characters and
// push the real peer off the end; journald then removes trailing spaces, so the cut line can be
// about 100 characters shorter than 500. A genuine failure line is far below this limit.
const sshMaxMessage = 384

// sshDisconnectReason reports whether a "Disconnecting <who> <ip> port <n>: <reason>" message has
// the one reason that is scored, written by sshd. Other reasons repeat client text AFTER the peer
// (username change, unknown service name), and that text can copy the scored reason too. sshd cuts
// a username at its first ':', so a second " port <digits>:" means the reason is client text.
func sshDisconnectReason(msg []byte) bool {
	head, ok := bytes.CutSuffix(bytes.TrimSuffix(msg, []byte(" [preauth]")), sshTooManySuffix)
	if !ok {
		return false
	}
	for {
		i := bytes.Index(head, []byte(" port "))
		if i < 0 {
			return true
		}
		head = head[i+len(" port "):]
		k := 0
		for k < len(head) && head[k] >= '0' && head[k] <= '9' {
			k++
		}
		if k > 0 && k < len(head) && head[k] == ':' {
			return false
		}
	}
}

// isSSHProgram reports whether a syslog program name is sshd's (OpenSSH < 9.8 "sshd",
// 9.8+ "sshd-session", 10.x "sshd-auth").
func isSSHProgram(p []byte) bool {
	return bytes.Equal(p, []byte("sshd")) || bytes.HasPrefix(p, []byte("sshd-"))
}

// classifySSH returns the failure form whose phrase starts msg, or nil.
func classifySSH(msg []byte) *sshForm {
	for i := range sshForms {
		f := &sshForms[i]
		if !bytes.HasPrefix(msg, f.phrase) {
			continue
		}
		if f.preauth && !bytes.HasSuffix(msg, sshSuffixPreauth) {
			return nil // e.g. post-auth "Disconnected from user root <ip> port <n>"
		}
		return f
	}
	return nil
}

// sshServerSuffix reports whether s (what follows " port <digits>") is a suffix sshd writes.
func sshServerSuffix(s []byte) bool {
	s = bytes.TrimSuffix(s, []byte(" [preauth]"))
	s = bytes.TrimSuffix(s, []byte(" ssh2"))
	return len(s) == 0 || bytes.Equal(s, sshTooManySuffix)
}

// sshPeer returns the server-written peer of an sshd failure message and the offset where
// its token starts. The token is the one right before the LAST " port <digits>" that is
// followed only by a server suffix; for fromForm it must follow " from ". Legacy sshd without
// a port field ("Invalid user u from <ip>") is accepted only when the address after the last
// " from " ends the message.
func sshPeer(msg []byte, fromForm bool) (netip.Addr, int, bool) {
	if pi := bytes.LastIndex(msg, []byte(" port ")); pi >= 0 {
		j := pi + len(" port ")
		k := j
		for k < len(msg) && msg[k] >= '0' && msg[k] <= '9' {
			k++
		}
		if k > j && sshServerSuffix(msg[k:]) {
			head := msg[:pi]
			sp := bytes.LastIndexByte(head, ' ')
			if sp < 0 {
				return netip.Addr{}, 0, false
			}
			if fromForm && !bytes.HasSuffix(head[:sp], []byte(" from")) {
				return netip.Addr{}, 0, false
			}
			a, ok := parsePeer(head[sp+1:])
			return a, sp + 1, ok
		}
	}
	if fromForm {
		if fi := bytes.LastIndex(msg, []byte(" from ")); fi >= 0 {
			tok := msg[fi+len(" from "):]
			if bytes.IndexByte(tok, ' ') < 0 {
				a, ok := parsePeer(tok)
				return a, fi + len(" from "), ok
			}
		}
	}
	return netip.Addr{}, 0, false
}

// accepts: sshd lines come only from the journal (facility auth/authpriv).
func (d *SSHDetector) accepts(src Source) bool { return src == SourceJournal }

// Detect parses a syslog-tagged sshd line (diagnostics and tests).
func (d *SSHDetector) Detect(line []byte) (Verdict, bool) {
	r := d.detectSource(SourceJournal, line)
	return r.Verdict, r.Matched
}

// detectSource parses one journal/syslog line.
func (d *SSHDetector) detectSource(src Source, line []byte) Result {
	if !d.accepts(src) {
		return Result{}
	}
	prog, msg, ok := syslogTag(line)
	if !ok || !isSSHProgram(prog) {
		if classifySSHLine(line) {
			return rejected(RejectUntagged)
		}
		return Result{}
	}
	f := classifySSH(msg)
	if f == nil {
		// v1.238: confirmed success, checked only after every failure form.
		return fromBool(d.detectAccepted(msg))
	}
	if len(msg) >= sshMaxMessage ||
		bytes.HasPrefix(f.phrase, sshDisconnecting) && !sshDisconnectReason(msg) {
		return rejected(RejectAmbiguousPeer)
	}
	addr, tokStart, ok := sshPeer(msg, f.fromForm)
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	user := sshUser(msg, f, tokStart)
	v := Verdict{IP: addr, Format: f.format, Reason: f.reason, ScoreDelta: f.score, User: user, Service: "ssh"}
	if f.reason == ReasonSSHFailedPassword {
		userSeg := msg[len(f.phrase):tokStart]
		if bytes.HasPrefix(userSeg, sshInvalidUserPfx) {
			v.Reason, v.ScoreDelta = ReasonSSHInvalidUser, 15
		}
		if bytes.Contains(userSeg, []byte("root")) {
			v.Reason, v.ScoreDelta = ReasonSSHRootAttempt, v.ScoreDelta+10
		}
	}
	return matched(v)
}

// classifySSHLine reports whether an untagged/foreign-tagged line carries an sshd failure
// phrase at the start of its message or of the bare line.
func classifySSHLine(line []byte) bool {
	if classifySSH(line) != nil {
		return true
	}
	if _, m, ok := messageAfterTag(line); ok && classifySSH(m) != nil {
		return true
	}
	return false
}

// sshUser extracts the username printed between the phrase and the peer (best effort; the
// username never affects attribution).
func sshUser(msg []byte, f *sshForm, tokStart int) string {
	// "Disconnected from ..." never reported a user (unchanged).
	if tokStart < len(f.phrase) || f.reason == ReasonSSHPreauth && f.phrase[0] == 'D' {
		return ""
	}
	seg := msg[len(f.phrase):tokStart]
	if f.fromForm {
		seg = bytes.TrimSuffix(bytes.TrimRight(seg, " "), []byte(" from"))
		if bytes.Equal(seg, []byte("from")) {
			seg = nil
		}
	}
	seg = bytes.TrimPrefix(seg, sshInvalidUserPfx)
	seg = bytes.TrimPrefix(seg, sshAuthUserPfx)
	return string(bytes.TrimSpace(seg))
}

// detectAccepted reports "Accepted <method> for <user> from <ip> port <n> ..." (the message
// after an sshd tag) as a Success verdict. The message must START with "Accepted "; a
// username containing "Accepted ..." can only appear later in a line and never at that
// position.
func (d *SSHDetector) detectAccepted(msg []byte) (Verdict, bool) {
	if !bytes.HasPrefix(msg, []byte("Accepted ")) {
		return Verdict{}, false
	}
	fi := bytes.LastIndex(msg, []byte(" from "))
	if fi < 0 || !bytes.Contains(msg[:fi], []byte(" for ")) {
		return Verdict{}, false
	}
	rest := msg[fi+len(" from "):]
	if end := bytes.IndexByte(rest, ' '); end >= 0 {
		rest = rest[:end]
	}
	addr, err := netip.ParseAddr(string(rest))
	if err != nil {
		return Verdict{}, false
	}
	return Verdict{IP: addr, Reason: ReasonSSHFailedPassword, Service: "ssh", Success: true}, true
}
