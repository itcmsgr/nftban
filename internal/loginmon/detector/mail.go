// =============================================================================
// NFTBan v1.0.30 - High-Performance Mail Detector (Dovecot/Postfix/Exim)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: detector
// Purpose: Signal-based mail authentication failure detection
//
// meta:name="mail_detector"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="detector"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-01-12"
// meta:description="Signal-based mail authentication failure detection"
//
// Detection Patterns (v1.239: peer = the server-written field, anchored by position):
// - Dovecot native (tag dovecot): "... (auth failed, N attempts ...): user=<u>, ..., rip=<ip>, lip=..." -> LAST ", rip="
//   v1.240: 9 x min(N, 5) (owner 2026-12-09; was 15 x min(N, 3)); also read from Dovecot's own log file (SourceDovecotFile)
// - Dovecot PAM:    "pam_unix(dovecot:auth): authentication failure; ... rhost=<ip> ..." -> the ONLY rhost=
//   v1.240: 0 points unless it is the only readable Dovecot source (SetDovecotPamOnly)
// - Postfix (tag postfix.../smtpd): "warning: <host>[<ip>]: SASL <mech> authentication failed" -> first token
// - Exim (mainlog, or tag exim/exim4): "authenticator failed for ... [<ip>]" (PR #1596 rule)
//
// meta:inventory.files="mail.go"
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
	"sync"
	"sync/atomic"
	"time"
)

// Dovecot scoring (v1.240 owner decision 2026-12-05, BUG-LOGINMON-DOVECOT-ONE-WRONG-PASSWORD-
// SCORES-TWICE-PAM-PLUS-DISCONNECTED): one scoring source at a time.
//   - Dovecot's own summary "(auth failed, N attempts ...)" scores scoreDovecotFailure x
//     min(N, dovecotAttemptsCap): at most 45 points from one line, so one connection can
//     never jump past the temp-ban threshold to the permanent one.
//   - The PAM line pam_unix(dovecot:auth) scores 0 while the summary is readable (it is the
//     same failure); it scores scoreDovecotFailure only when the module has decided, from
//     Dovecot's configuration, that the PAM line is the ONLY Dovecot source nftband reads
//     (SetDovecotPamOnly). Traffic never changes a choice made from the configuration.
//   - Lead decision 2026-12-06 (owner §7 binding): PAM may get 0 points ONLY when nftband is
//     known to read Dovecot's own summary. When Dovecot's settings cannot be read (state
//     unknown, e.g. doveconf denied under SELinux), the PAM line scores scoreDovecotFailure (9) per failure and the
//     summary line is a 0-point detection (DovecotScorePamNotSummary).
//   - v1.240 mail3 (owner option (b)): in that unknown state, the first summary that the
//     module has confirmed (journald trusted fields, valid peer) proves nftband receives it:
//     from that line on the summary scores and PAM = 0 (DovecotCountOnce). The first summary
//     subtracts the failures PAM already counted for the same IP, so each failure counts once.
const (
	// v1.240 (owner 2026-12-09): mail logins get at least 5 attempts before the first ban
	// (was 3): 9 points per failure, so the 5th failure reaches the temp-ban threshold (45).
	// The ban duration is unchanged (TEMP_BAN_DURATION, 15 min by default).
	scoreDovecotFailure = 9
	dovecotAttemptsCap  = 5
)

// DovecotScoring is the Dovecot scoring source selected by the module.
type DovecotScoring uint32

const (
	// DovecotScoreSummary: Dovecot's summary is read; it scores, PAM = 0 (default).
	DovecotScoreSummary DovecotScoring = iota
	// DovecotScorePamOnly: the configuration says the summary is not readable; PAM scores.
	DovecotScorePamOnly
	// DovecotScorePamNotSummary: the configuration is unknown; PAM scores, summary = 0.
	DovecotScorePamNotSummary
)

// dovecotSummaryScore[n] = scoreDovecotFailure x n for n = 1..dovecotAttemptsCap (index 0
// unused: dovecotAttempts never returns less than 1).
var dovecotSummaryScore = [dovecotAttemptsCap + 1]int16{0, scoreDovecotFailure, 2 * scoreDovecotFailure, 3 * scoreDovecotFailure, 4 * scoreDovecotFailure, 5 * scoreDovecotFailure}

// MailDetector detects mail authentication failures (Dovecot, Postfix, Exim)
type MailDetector struct {
	sigAuthenticator []byte
	sigFailed        []byte
	// dovecotScoring: the selected DovecotScoring (atomic: the module sets it from the
	// re-scan goroutine while watchers parse).
	dovecotScoring atomic.Uint32

	// v1.240 mail3 (owner option (b)): count once across a change of the Dovecot scoring
	// source. dovecotMu guards the three fields below and every change of dovecotScoring.
	dovecotMu sync.Mutex
	// summaryReceived: while Dovecot's settings cannot be read, a summary line with confirmed
	// provenance has been received, so the summary is the scoring source. Cleared when the
	// settings are readable again (they decide).
	summaryReceived bool
	// pamCounted: per IP, the PAM-scored Dovecot failures that no summary has covered yet
	// (bounded by dovecotPamCountedMax entries and dovecotPamCountedTTL).
	pamCounted map[netip.Addr]pamCounted
}

// pamCounted is the number of PAM-scored Dovecot failures of one IP not yet covered by a
// summary, and when the last of them was counted.
type pamCounted struct {
	n    uint16
	last time.Time
}

// Bounds of MailDetector.pamCounted. The PAM line of a failure comes before the summary of
// its connection (the summary is written when the connection closes); an entry older than
// the TTL (counted from the IP's LAST PAM-scored failure) no longer covers any summary. The
// TTL is bookkeeping only: it never decides the scoring source.
const (
	dovecotPamCountedMax = 4096
	dovecotPamCountedTTL = 10 * time.Minute
)

// SetDovecotScoring records the Dovecot scoring source decided by the module from Dovecot's
// log settings, or DovecotScorePamNotSummary when they cannot be read. v1.240 mail3: while the
// settings cannot be read, a summary with confirmed provenance already received keeps the
// summary as the source (the re-scan does not undo it); readable settings always decide.
func (d *MailDetector) SetDovecotScoring(s DovecotScoring) {
	d.dovecotMu.Lock()
	defer d.dovecotMu.Unlock()
	if s == DovecotScorePamNotSummary {
		if d.summaryReceived {
			s = DovecotScoreSummary
		}
	} else {
		d.summaryReceived = false
	}
	d.dovecotScoring.Store(uint32(s))
}

// DovecotSummaryReceived reports whether the summary is the scoring source because a summary
// with confirmed provenance was received while Dovecot's settings could not be read.
func (d *MailDetector) DovecotSummaryReceived() bool {
	d.dovecotMu.Lock()
	defer d.dovecotMu.Unlock()
	return d.summaryReceived
}

// DovecotCountOnce is called by the module for a Dovecot failure verdict whose provenance is
// confirmed (journald trusted fields, or Dovecot's own log file), before it is scored. It
// returns the verdict with its final ScoreDelta, and switched = true when this summary moved
// the scoring source from PAM to the summary (v1.240 mail3, owner option (b)).
//
//   - A PAM line that scored (+scoreDovecotFailure) is remembered for its IP (pamCounted).
//   - A summary while the settings cannot be read (DovecotScorePamNotSummary) proves that
//     nftband receives Dovecot's own line: the summary becomes the scoring source from THIS
//     line on. It is the line actually received that decides, never a quiet period.
//   - A summary that scores adds scoreDovecotFailure x (min(N, dovecotAttemptsCap) - c), where c = the PAM
//     failures of the same IP already counted and not yet covered (at most N; they are
//     consumed). So a failure PAM counted is never counted again by its summary, and a
//     failure PAM did not log (a passwd-file or SQL user) is counted by the first summary.
func (d *MailDetector) DovecotCountOnce(v Verdict, now time.Time) (Verdict, bool) {
	if v.Service != "dovecot" || v.Success || !v.IP.IsValid() {
		return v, false
	}
	d.dovecotMu.Lock()
	defer d.dovecotMu.Unlock()
	switch v.Reason {
	case ReasonDovecotPamFail:
		if v.ScoreDelta > 0 {
			d.rememberPamCounted(v.IP, now)
		}
		return v, false
	case ReasonDovecotAuthFail:
	default:
		return v, false
	}
	switched := false
	if DovecotScoring(d.dovecotScoring.Load()) == DovecotScorePamNotSummary {
		d.summaryReceived = true
		d.dovecotScoring.Store(uint32(DovecotScoreSummary))
		switched = true
	}
	n := v.Attempts
	if n < 1 {
		n = 1
	}
	var c uint16
	if p, ok := d.pamCounted[v.IP]; ok {
		if now.Sub(p.last) <= dovecotPamCountedTTL {
			c = min(p.n, n)
			p.n -= c
		} else {
			p.n = 0
		}
		if p.n == 0 {
			delete(d.pamCounted, v.IP)
		} else {
			d.pamCounted[v.IP] = p
		}
	}
	if n > dovecotAttemptsCap {
		n = dovecotAttemptsCap
	}
	if c >= n {
		v.ScoreDelta = 0
	} else {
		v.ScoreDelta = dovecotSummaryScore[n-c]
	}
	return v, switched
}

// rememberPamCounted adds one PAM-scored failure for ip (dovecotMu held). When the map is
// full, expired entries are dropped first; if it is still full the failure is not
// remembered (bounded memory; its summary could then add points again).
func (d *MailDetector) rememberPamCounted(ip netip.Addr, now time.Time) {
	if d.pamCounted == nil {
		d.pamCounted = make(map[netip.Addr]pamCounted)
	}
	p, ok := d.pamCounted[ip]
	if !ok && len(d.pamCounted) >= dovecotPamCountedMax {
		for k, e := range d.pamCounted {
			if now.Sub(e.last) > dovecotPamCountedTTL {
				delete(d.pamCounted, k)
			}
		}
		if len(d.pamCounted) >= dovecotPamCountedMax {
			return
		}
	}
	if ok && now.Sub(p.last) > dovecotPamCountedTTL {
		p.n = 0
	}
	if p.n < ^uint16(0) {
		p.n++
	}
	p.last = now
	d.pamCounted[ip] = p
}

// DovecotCountOnce forwards to the registered MailDetector (verdict unchanged without one).
func (r *Registry) DovecotCountOnce(v Verdict, now time.Time) (Verdict, bool) {
	for _, det := range r.detectors {
		if md, ok := det.(*MailDetector); ok {
			return md.DovecotCountOnce(v, now)
		}
	}
	return v, false
}

// DovecotScoringMode reports the registered MailDetector's selection (default without one).
func (r *Registry) DovecotScoringMode() DovecotScoring {
	for _, det := range r.detectors {
		if md, ok := det.(*MailDetector); ok {
			return md.DovecotScoringMode()
		}
	}
	return DovecotScoreSummary
}

// DovecotSummaryReceived forwards to the registered MailDetector.
func (r *Registry) DovecotSummaryReceived() bool {
	for _, det := range r.detectors {
		if md, ok := det.(*MailDetector); ok {
			return md.DovecotSummaryReceived()
		}
	}
	return false
}

// DovecotScoringMode reports the current selection.
func (d *MailDetector) DovecotScoringMode() DovecotScoring {
	return DovecotScoring(d.dovecotScoring.Load())
}

// SetDovecotPamOnly is SetDovecotScoring(DovecotScorePamOnly) or (DovecotScoreSummary).
func (d *MailDetector) SetDovecotPamOnly(b bool) {
	if b {
		d.SetDovecotScoring(DovecotScorePamOnly)
		return
	}
	d.SetDovecotScoring(DovecotScoreSummary)
}

// SetDovecotScoring forwards the Dovecot scoring source to the registered MailDetector.
func (r *Registry) SetDovecotScoring(s DovecotScoring) {
	for _, det := range r.detectors {
		if md, ok := det.(*MailDetector); ok {
			md.SetDovecotScoring(s)
		}
	}
}

// SetDovecotPamOnly forwards SetDovecotPamOnly to the registered MailDetector.
func (r *Registry) SetDovecotPamOnly(b bool) {
	for _, det := range r.detectors {
		if md, ok := det.(*MailDetector); ok {
			md.SetDovecotPamOnly(b)
		}
	}
}

// NewMailDetector creates a new mail detector
func NewMailDetector() *MailDetector {
	return &MailDetector{
		sigAuthenticator: []byte("authenticator"),
		sigFailed:        []byte(" failed for "),
	}
}

// Name returns the detector identifier
func (d *MailDetector) Name() string {
	return "mail"
}

var (
	mailDovecotAuthFailed = []byte("auth failed")
	mailDovecotUser       = []byte("user=<")
	mailDovecotRip        = []byte(", rip=")
	mailPamDovecot        = []byte("pam_unix(dovecot:auth): authentication failure;")
	mailPostfixWarning    = []byte("warning: ")
	mailPostfixSASL       = []byte("SASL ")
)

// accepts: dovecot/postfix/exim lines from the journal (program tag + provenance), exim's own
// mainlog, postfix's own postlog file and (v1.240) Dovecot's own log file. A shared
// maillog/mail.log/secure file is not a source: its watcher name does not identify the
// writing service (v1.239 owner decision).
func (d *MailDetector) accepts(src Source) bool {
	return src == SourceJournal || src == SourceEximMainlog || src == SourcePostfixFile ||
		src == SourceDovecotFile
}

// Detect parses a line as a journal/syslog line, then as a bare exim mainlog line
// (diagnostics and tests).
func (d *MailDetector) Detect(line []byte) (Verdict, bool) {
	if r := d.detectSource(SourceJournal, line); r.Matched {
		return r.Verdict, true
	}
	r := d.detectSource(SourceEximMainlog, line)
	return r.Verdict, r.Matched
}

// eximHeaderTokensMax: date, time, zone, "[pid]" and the authenticator name, plus one for a
// syslog header.
const eximHeaderTokensMax = 6

// isEximCandidate recognises "<header> <name> authenticator failed for ..." (any case). v1.241: the
// phrase must follow the log header and the authenticator name directly. The two words used to
// count anywhere in the line, so a delivery line with a recipient or subject chosen by a remote
// party was read as a failed login of the server it was delivered to.
func (d *MailDetector) isEximCandidate(b []byte) bool {
	low := bytes.ToLower(b)
	i := bytes.Index(low, d.sigAuthenticator)
	if i < 0 || !bytes.HasPrefix(low[i+len(d.sigAuthenticator):], d.sigFailed) {
		return false
	}
	head := bytes.Fields(low[:i])
	if len(head) > eximHeaderTokensMax {
		return false
	}
	for _, tok := range head {
		for _, c := range tok {
			if !isAlpha(c) && !(c >= '0' && c <= '9') && bytes.IndexByte([]byte("_-.:+[]/"), c) < 0 {
				return false
			}
		}
	}
	return true
}

// exim runs the exim parser on a recognised failure line: no peer = ambiguous. v1.239: it is
// reached only from exim's own mainlog or an exim-tagged journal entry.
func (d *MailDetector) exim(b []byte) Result {
	if !d.isEximCandidate(b) {
		return Result{}
	}
	if v, ok := d.detectExim(b); ok {
		return matched(v)
	}
	return rejected(RejectAmbiguousPeer)
}

func (d *MailDetector) detectSource(src Source, line []byte) Result {
	switch src {
	case SourceEximMainlog:
		return d.exim(line)
	case SourceDovecotFile:
		return d.dovecotFile(line)
	case SourceJournal, SourcePostfixFile:
	default:
		return Result{}
	}
	prog, msg, ok := syslogTag(line)
	if ok && isPostfixSmtpd(prog) {
		return d.postfix(msg)
	}
	if src == SourceJournal && ok {
		switch {
		case bytes.HasPrefix(prog, []byte("dovecot")):
			if pam := pamDovecotPhrase(msg); pam != nil {
				return d.dovecotPam(pam)
			}
			if isDovecotFailure(msg) {
				return d.dovecot(msg)
			}
			return fromBool(d.detectDovecotLogin(msg))
		case bytes.Equal(prog, []byte("auth")) && pamDovecotPhrase(msg) != nil:
			// dovecot's auth worker (v1.239 live replay, srv2): no SYSLOG_IDENTIFIER, so the
			// module names it by its trusted _EXE (/usr/libexec/dovecot/auth -> "auth"), and
			// its own labels stay in the message: "auth worker: PASSV: pam_unix(dovecot:auth): ...".
			// Provenance is still required from the dovecot unit/binary.
			return d.dovecotPam(pamDovecotPhrase(msg))
		case bytes.Equal(prog, []byte("exim")) || bytes.Equal(prog, []byte("exim4")):
			return d.exim(msg)
		}
	}
	if src == SourceJournal && isMailFailureText(line) {
		return rejected(RejectUntagged)
	}
	return Result{}
}

// pamDovecotLabelsMax is the most server-written labels accepted before the PAM phrase.
const pamDovecotLabelsMax = 3

// pamDovecotPhrase returns msg from the dovecot PAM failure phrase on, when the phrase starts
// msg or follows up to pamDovecotLabelsMax leading labels, each ending ": ". srv2 (live, all
// 26 of 26 entries): "auth worker: PASSV: pam_unix(dovecot:auth): authentication failure;
// ...". The labels are written by the logging process; each must be 1-40 bytes and carry no
// '=', '(' or ':' (so a client field such as ruser= can never pose as one). nil otherwise.
func pamDovecotPhrase(msg []byte) []byte {
	rest := msg
	for n := 0; ; n++ {
		if bytes.HasPrefix(rest, mailPamDovecot) {
			return rest
		}
		if n == pamDovecotLabelsMax {
			return nil
		}
		i := bytes.Index(rest, []byte(": "))
		if i <= 0 || i > 40 || bytes.ContainsAny(rest[:i], "=(:") {
			return nil
		}
		rest = rest[i+2:]
	}
}

// isPostfixSmtpd: "postfix/smtpd", "postfix/submission/smtpd", "postfix-out/smtpd".
func isPostfixSmtpd(p []byte) bool {
	return bytes.HasPrefix(p, []byte("postfix")) && bytes.HasSuffix(p, []byte("/smtpd"))
}

// isDovecotFailure: "auth failed" appears before the client-chosen user=<...> field.
func isDovecotFailure(msg []byte) bool {
	af := bytes.Index(msg, mailDovecotAuthFailed)
	if af < 0 {
		return false
	}
	u := bytes.Index(msg, mailDovecotUser)
	return u < 0 || af < u
}

// isPostfixFailure: "warning: <client>: SASL <mech> authentication failed: ...".
func isPostfixFailure(msg []byte) bool {
	return bytes.HasPrefix(msg, mailPostfixWarning) && bytes.Contains(msg, mailPostfixSASL) &&
		bytes.Contains(bytes.ToLower(msg), []byte("authentication failed"))
}

// isMailFailureText reports a mail failure phrase at the start of an untagged or
// foreign-tagged line's message.
func isMailFailureText(line []byte) bool {
	check := func(m []byte) bool {
		if pamDovecotPhrase(m) != nil || isPostfixFailure(m) {
			return true
		}
		if k := bytes.Index(m, []byte("-login: ")); k > 0 && bytes.IndexByte(m[:k], ' ') < 0 && isDovecotFailure(m) {
			return true
		}
		return false
	}
	if check(line) {
		return true
	}
	_, m, ok := messageAfterTag(line)
	return ok && check(m)
}

// detectDovecotLogin reports "<proto>-login: Login: user=<u>, ..., rip=<ip>" (the message
// after a dovecot tag) as a Success verdict. The message must START with "<proto>-login:
// Login: user=<" and rip= is read only after the user=<...> field closes, so neither the
// username nor anything after it can forge the success or its IP. A webmail-proxied login
// carries rip=127.0.0.1, which the scorer never tracked, so it changes nothing.
func (d *MailDetector) detectDovecotLogin(msg []byte) (Verdict, bool) {
	k := bytes.Index(msg, []byte("-login: Login: user=<"))
	if k <= 0 || bytes.IndexByte(msg[:k], ' ') >= 0 {
		return Verdict{}, false // "<proto>" must be the single first token
	}
	rest := msg[k+len("-login: Login: user=<"):]
	gt := bytes.Index(rest, []byte(">, "))
	if gt < 0 {
		return Verdict{}, false
	}
	rest = rest[gt:]
	ri := bytes.Index(rest, []byte("rip="))
	if ri < 0 {
		return Verdict{}, false
	}
	ipb := rest[ri+len("rip="):]
	if end := bytes.IndexAny(ipb, ", \n\r\t"); end >= 0 {
		ipb = ipb[:end]
	}
	addr, err := netip.ParseAddr(string(ipb))
	if err != nil {
		return Verdict{}, false
	}
	return Verdict{IP: addr, Reason: ReasonDovecotAuthFail, Service: "dovecot", Success: true}, true
}

// dovecot handles "<proto>-login: Disconnected (auth failed, N attempts ...): user=<u>,
// method=M, rip=<ip>, lip=<ip>, ..." (message after a dovecot tag). The peer is the value
// after the LAST ", rip=": dovecot writes user=<...> first and only server fields after rip
// (v1.239 BUG-LOGINMON-DOVECOT-FIRST-RIP-USERNAME-SPOOF; user=<x, rip=S, y> used to win).
func (d *MailDetector) dovecot(msg []byte) Result {
	ri := bytes.LastIndex(msg, mailDovecotRip)
	if ri < 0 {
		return rejected(RejectAmbiguousPeer)
	}
	ipb := msg[ri+len(mailDovecotRip):]
	if end := bytes.IndexAny(ipb, ", \n\r\t"); end >= 0 {
		ipb = ipb[:end]
	}
	addr, ok := parsePeer(ipb)
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	attempts := dovecotAttempts(msg)
	n := attempts
	if n > dovecotAttemptsCap {
		n = dovecotAttemptsCap
	}
	delta := dovecotSummaryScore[n]
	if d.DovecotScoringMode() == DovecotScorePamNotSummary {
		// Settings unknown: the PAM line counts the failure (lead decision 2026-12-06) until
		// the module confirms this summary's provenance (DovecotCountOnce, v1.240 mail3).
		delta = 0
	}
	return matched(Verdict{IP: addr, Reason: ReasonDovecotAuthFail, ScoreDelta: delta, Service: "dovecot",
		Attempts: attempts})
}

// dovecotAttempts returns N from the server-written "auth failed, N attempts" (the FIRST
// "auth failed", which isDovecotFailure placed before the client-chosen user=<...>). A
// summary without a count, or with 0, is one failure (as before v1.240).
func dovecotAttempts(msg []byte) uint16 {
	i := bytes.Index(msg, mailDovecotAuthFailed)
	if i < 0 {
		return 1
	}
	rest := msg[i+len(mailDovecotAuthFailed):]
	if !bytes.HasPrefix(rest, []byte(", ")) {
		return 1
	}
	rest = rest[2:]
	var n uint16 // at most 9999: the caller caps the score at 3; this only bounds the arithmetic
	k := 0
	for k < len(rest) && rest[k] >= '0' && rest[k] <= '9' {
		if n < 1000 {
			n = n*10 + uint16(rest[k]-'0')
		}
		k++
	}
	if k == 0 || n < 1 || !bytes.HasPrefix(rest[k:], []byte(" attempt")) {
		return 1
	}
	return n
}

// dovecotFile parses one line of Dovecot's own log file (log_path / info_log_path set to a
// dedicated file). Dovecot writes "<log_timestamp><process>: <Level>: <text>", by default
// "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts ...): ...".
// The timestamp and "Info: " are removed and the rest is the journal message format
// ("imap-login: Disconnected ..."), parsed by the same rules (LAST ", rip="). Only the
// login processes' Info lines are read; anything else in the file is not a source.
func (d *MailDetector) dovecotFile(line []byte) Result {
	msg := stripDovecotTimestamp(line)
	i := bytes.Index(msg, []byte(": "))
	if i <= 0 || bytes.IndexByte(msg[:i], ' ') >= 0 || !bytes.HasSuffix(msg[:i], []byte("-login")) {
		return Result{}
	}
	rest := msg[i+2:]
	if !bytes.HasPrefix(rest, []byte("Info: ")) {
		return Result{}
	}
	m := make([]byte, 0, len(msg))
	m = append(m, msg[:i+2]...)
	m = append(m, rest[len("Info: "):]...)
	if isDovecotFailure(m) {
		return d.dovecot(m)
	}
	return fromBool(d.detectDovecotLogin(m))
}

// stripDovecotTimestamp removes Dovecot's default log_timestamp "%b %d %H:%M:%S "
// ("Dec 05 20:51:43 "). A line without it (log_timestamp = "") is returned unchanged.
func stripDovecotTimestamp(line []byte) []byte {
	const n = len("Dec 05 20:51:43 ")
	if len(line) < n {
		return line
	}
	t := line[:n]
	isD := func(c byte) bool { return c >= '0' && c <= '9' }
	if isAlpha(t[0]) && isAlpha(t[1]) && isAlpha(t[2]) && t[3] == ' ' &&
		(isD(t[4]) || t[4] == ' ') && isD(t[5]) && t[6] == ' ' &&
		isD(t[7]) && isD(t[8]) && t[9] == ':' && isD(t[10]) && isD(t[11]) && t[12] == ':' &&
		isD(t[13]) && isD(t[14]) && t[15] == ' ' {
		return line[n:]
	}
	return line
}

// dovecotPam handles "pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0
// tty=dovecot ruser=<u> rhost=<ip>  user=<u>". ruser= (before) and user= (after) are client
// chosen, so the line is used only when it carries exactly ONE "rhost=" (v1.239
// BUG-LOGINMON-DOVECOT-PAM-FIRST-RHOST-RUSER-SPOOF); otherwise it is ambiguous.
func (d *MailDetector) dovecotPam(msg []byte) Result {
	if bytes.Count(msg, []byte("rhost=")) != 1 {
		return rejected(RejectAmbiguousPeer)
	}
	ri := bytes.Index(msg, []byte(" rhost="))
	if ri < 0 {
		return rejected(RejectAmbiguousPeer)
	}
	ipb := msg[ri+len(" rhost="):]
	if end := bytes.IndexAny(ipb, " \t\n\r"); end >= 0 {
		ipb = ipb[:end]
	}
	addr, ok := parsePeer(ipb)
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	var user string
	if idx := bytes.Index(msg, []byte(" user=")); idx != -1 {
		u := msg[idx+len(" user="):]
		if end := bytes.IndexAny(u, " \t\n\r"); end >= 0 {
			u = u[:end]
		}
		user = string(u)
	}
	// v1.240: 0 points while Dovecot's own summary line is the scoring source (it is the same
	// failure); the line still reaches the scorer as a detection (diagnostics, counters).
	var delta int16
	if d.DovecotScoringMode() != DovecotScoreSummary {
		delta = scoreDovecotFailure
	}
	return matched(Verdict{IP: addr, Reason: ReasonDovecotPamFail, ScoreDelta: delta, Service: "dovecot", User: user})
}

// postfix handles "warning: <host>[<ip>]: SASL <mech> authentication failed: ...[,
// sasl_username=<u>]" (message after a postfix .../smtpd tag). The peer is the bracket of
// the FIRST token after "warning: " (postfix writes the client as name[addr]; a hostname
// never contains '[' or a space), and that token must be followed by "SASL ". The
// client-chosen sasl_username comes later and is never read (v1.239
// BUG-LOGINMON-POSTFIX-SASL-LAST-BRACKET-USERNAME-SPOOF).
func (d *MailDetector) postfix(msg []byte) Result {
	if !isPostfixFailure(msg) {
		return Result{}
	}
	rest := msg[len(mailPostfixWarning):]
	sp := bytes.IndexByte(rest, ' ')
	if sp < 0 || !bytes.HasPrefix(rest[sp+1:], mailPostfixSASL) {
		return rejected(RejectAmbiguousPeer)
	}
	tok := rest[:sp]
	if !bytes.HasSuffix(tok, []byte("]:")) {
		return rejected(RejectAmbiguousPeer)
	}
	lb := bytes.IndexByte(tok, '[')
	if lb < 0 || bytes.Count(tok, []byte("[")) != 1 {
		return rejected(RejectAmbiguousPeer)
	}
	addr, ok := parsePeer(tok[lb+1 : len(tok)-2])
	if !ok {
		return rejected(RejectAmbiguousPeer)
	}
	return matched(Verdict{IP: addr, Reason: ReasonPostfixSASL, ScoreDelta: scoreDovecotFailure, Service: "postfix"})
}

// detectExim handles "exim ... authenticator failed for ... [<ip>]:port"
// Exim log formats have several bracket IPs:
//
//	[peer]:port H=(helo) [peer] I=[local]:port
//	H=([helo]) [peer]: 535 ...            (DirectAdmin)
//
// The HELO inside (...) is chosen by the client and is skipped; we take the
// first valid bracket IP outside parentheses, which is the remote peer
// (v1.239 BUG-EXIM-PARSER-TAKES-HELO-LITERAL-AS-SOURCE-IP).
func (d *MailDetector) detectExim(line []byte) (Verdict, bool) {
	// "authenticator" + "failed" already verified by Detect() prefilter

	// Peer IP = first valid [ip] outside (...); the HELO literal is never used.
	addr, ok := d.extractPeerBracketIP(line)
	if !ok {
		return Verdict{}, false
	}

	return Verdict{
		IP:         addr,
		Reason:     ReasonEximAuthFail,
		ScoreDelta: scoreDovecotFailure,
		Service:    "exim",
	}, true
}

// extractPeerBracketIP returns the first valid IP inside [...] that is NOT inside
// parentheses (Exim's client-controlled HELO in "H=(helo)" / "H=name (helo)").
// A line whose only bracket IP is inside (...) yields no IP.
// Same algorithm as extractPeerBracketIP in pipeline/parser/exim (parity).
func (d *MailDetector) extractPeerBracketIP(line []byte) (netip.Addr, bool) {
	depth := 0
	for i := 0; i < len(line); i++ {
		switch line[i] {
		case '(':
			depth++
		case ')':
			if depth > 0 {
				depth--
			}
		case '[':
			if depth > 0 {
				continue
			}
			end := bytes.IndexByte(line[i+1:], ']')
			if end < 0 {
				return netip.Addr{}, false
			}
			if addr, err := netip.ParseAddr(string(line[i+1 : i+1+end])); err == nil {
				return addr.Unmap(), true
			}
			i += end + 1
		}
	}
	return netip.Addr{}, false
}

// extractBracketIP extracts an IP address from [x.x.x.x] format (the LAST one).
// v1.239: no detector uses it any more (postfix reads the client token after "warning: ");
// kept only for its unit test until the #1596 merge settles this file.
func (d *MailDetector) extractBracketIP(line []byte) (netip.Addr, bool) {
	// Search from end of line (IP usually at end)
	for i := len(line) - 1; i >= 0; i-- {
		if line[i] == ']' {
			// Find matching [
			for j := i - 1; j >= 0; j-- {
				if line[j] == '[' {
					ipBytes := line[j+1 : i]
					// Try to parse as IP
					if addr, err := netip.ParseAddr(string(ipBytes)); err == nil {
						return addr, true
					}
					// Not an IP, continue searching
					break
				}
			}
		}
	}
	return netip.Addr{}, false
}
