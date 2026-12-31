// =============================================================================
// NFTBan v1.239 - LoginMon attribution: adversarial per-detector + cross-source tests
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_detector_attribution_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Closes BUG-LOGINMON-DETECTORS-RUN-ON-EVERY-SOURCE-CROSS-SOURCE-BAN-INJECTION, BUG-LOGINMON-SSH-INVALID-USER-IP-FROM-FIRST-FROM-USERNAME-SPOOF, BUG-LOGINMON-POSTFIX-SASL-LAST-BRACKET-USERNAME-SPOOF, BUG-LOGINMON-DOVECOT-FIRST-RIP-USERNAME-SPOOF, BUG-LOGINMON-DOVECOT-PAM-FIRST-RHOST-RUSER-SPOOF, BUG-LOGINMON-ROUNDCUBE-VSFTPD-PROFTPD-DA-PARSER-LEVEL-SPOOF, BUG-LOGINMON-SSH-PREAUTH-INVALID-USER-LINE-MISSED-ROCKY-SSHD-SESSION. Every line is fed with its source through Registry.DetectFrom. Per detector: a client field set to a peer-looking value (loopback, private, third-party, IPv6) never becomes the verdict IP; the server-written peer does; a recognised failure without one unambiguous peer is rejected (RejectAmbiguousPeer). Cross-source: every captured line on every other source gives no verdict. Coverage: each tag form seen on the labs, under classic syslog, RFC 3339 syslog, journal short-iso and the journal rendering, is still detected. In-memory unit test, documentation-range addresses (RFC 5737 / RFC 3849) plus loopback and RFC 1918 as client text, no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/detector/source.go,internal/loginmon/detector/ssh.go,internal/loginmon/detector/mail.go,internal/loginmon/detector/ftp.go,internal/loginmon/detector/panel.go,internal/loginmon/detector/roundcube.go,internal/loginmon/detector/webauth.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package detector

import (
	"strings"
	"testing"
)

// In-memory unit test, documentation-range addresses, no traffic.
// P = the real peer (server-written). S = the third-party address a client wrote.
const (
	attrP  = "203.0.113.50"
	attrS  = "198.51.100.77"
	attrP6 = "2001:db8::50"
	attrS6 = "2001:db8::77"
)

// clientValues are the four classes of peer-looking client text (owner test plan).
var clientValues = []struct{ class, val string }{
	{"loopback", "127.0.0.1"},
	{"private", "10.9.9.9"},
	{"third-party", attrS},
	{"ipv6", attrS6},
}

type attrCase struct {
	name   string
	src    Source
	line   string
	wantIP string // "" = no verdict
	reject Reject // expected rejection when wantIP == ""
	reason uint16 // 0 = do not check
}

func runAttr(t *testing.T, cases []attrCase) {
	t.Helper()
	r := NewRegistry()
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			res := r.DetectFrom(c.src, []byte(c.line))
			if c.wantIP == "" {
				if res.Matched {
					t.Fatalf("verdict ip=%s reason=%s, want none (reject=%d)\n  %s",
						res.Verdict.IP, ReasonName[res.Verdict.Reason], c.reject, c.line)
				}
				if res.Reject != c.reject {
					t.Fatalf("reject=%d, want %d\n  %s", res.Reject, c.reject, c.line)
				}
				return
			}
			if !res.Matched {
				t.Fatalf("no verdict (reject=%d), want ip=%s\n  %s", res.Reject, c.wantIP, c.line)
			}
			if got := res.Verdict.IP.String(); got != c.wantIP {
				t.Fatalf("ip=%s, want %s (reason=%s)\n  %s", got, c.wantIP, ReasonName[res.Verdict.Reason], c.line)
			}
			if c.reason != 0 && res.Verdict.Reason != c.reason {
				t.Fatalf("reason=%s, want %s", ReasonName[res.Verdict.Reason], ReasonName[c.reason])
			}
			// v1.240 (owner 2026-12-05): the Dovecot PAM line is a 0-point detection while
			// Dovecot's own summary line is the scoring source (dovecot_count_once_v1240_test.go).
			if res.Verdict.ScoreDelta <= 0 && res.Verdict.Reason != ReasonDovecotPamFail {
				t.Fatalf("scoreDelta=%d, want >0", res.Verdict.ScoreDelta)
			}
		})
	}
}

// SSH: the username is printed before "from <peer> port <n>"; S1 (deputy D, real sshd 9.9).
func TestAttribution_SSH(t *testing.T) {
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs,
			attrCase{"invalid-user/" + cv.class, SourceJournal,
				"sshd-session[744311]: Invalid user zz from " + cv.val + " from " + attrP + " port 47284", attrP, 0, ReasonSSHInvalidUser},
			attrCase{"failed-password-invalid/" + cv.class, SourceJournal,
				"Dec  2 12:30:01 host sshd[1]: Failed password for invalid user x from " + cv.val + " port 1 ssh2 from " + attrP + " port 2222 ssh2", attrP, 0, ReasonSSHInvalidUser},
			attrCase{"max-auth/" + cv.class, SourceJournal,
				"sshd[1]: error: maximum authentication attempts exceeded for invalid user x from " + cv.val + " port 1 ssh2 from " + attrP + " port 2 ssh2 [preauth]", attrP, 0, ReasonSSHTooManyFailures},
			attrCase{"disconnected-invalid-user/" + cv.class, SourceJournal,
				"sshd-session[9]: Disconnected from invalid user x " + cv.val + " " + attrP + " port 51234 [preauth]", attrP, 0, ReasonSSHPreauth},
			attrCase{"disconnecting-too-many/" + cv.class, SourceJournal,
				"sshd-session[9]: Disconnecting invalid user x " + cv.val + " port 1 " + attrP + " port 28340: Too many authentication failures [preauth]", attrP, 0, ReasonSSHTooManyFailures},
		)
	}
	cs = append(cs,
		attrCase{"ipv6-peer", SourceJournal, "sshd[1]: Invalid user zz from " + attrS + " from " + attrP6 + " port 4", attrP6, 0, ReasonSSHInvalidUser},
		attrCase{"username-with-port", SourceJournal, "sshd[1]: Invalid user a " + attrS + " port 22 from " + attrP + " port 4242", attrP, 0, ReasonSSHInvalidUser},
		// Genuine Rocky 9.8 sshd-session line (lab4, address replaced): was missed (coverage).
		attrCase{"rocky98-disconnected-invalid-user", SourceJournal,
			"2026-11-30T19:54:01+0000 host.example.net sshd-session[744311]: Disconnected from invalid user deploy " + attrP + " port 51234 [preauth]", attrP, 0, ReasonSSHPreauth},
		// Ambiguous: recognised phrase, no server-written peer.
		attrCase{"ambiguous-trailing-text", SourceJournal, "sshd[1]: Invalid user a from " + attrS + " b", "", RejectAmbiguousPeer, 0},
		attrCase{"ambiguous-unparseable", SourceJournal, "sshd[1]: Failed password for root from notanip port 22 ssh2", "", RejectAmbiguousPeer, 0},
		// v1.241: the reason of "Disconnecting" repeats client text after the peer, cut at 100 characters.
		attrCase{"change-of-username-forged-tail", SourceJournal, "sshd[1]: Disconnecting authenticating user root " + attrP + " port 57260: Change of username or service not allowed: (root,ssh-connection) -> (xxxxxxxxxxxx " + attrS + " port 22 [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"change-of-service-forged-tail-ipv6", SourceJournal, "sshd-session[1]: Disconnecting authenticating user root " + attrP + " port 57260: Change of username or service not allowed: (root,ssh-connection) -> (root,xx " + attrP6 + " port 22 [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"change-of-username-forged-server-suffix", SourceJournal, "sshd-session[1]: Disconnecting invalid user a " + attrP + " port 57260: Change of username or service not allowed: (a " + attrS + " port 22: Too many authentication failures [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"change-of-username-genuine", SourceJournal, "sshd[1]: Disconnecting authenticating user root " + attrP + " port 57260: Change of username or service not allowed: (root,ssh-connection) -> (admin,ssh-connection) [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"bad-service-forged-tail", SourceJournal, "sshd-session[1]: Disconnecting authenticating user root " + attrP + " port 40024: bad service request x " + attrS + " port 22 [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"bad-service-forged-server-suffix", SourceJournal, "sshd-session[1]: Disconnecting authenticating user root " + attrP + " port 32898: bad service request x " + attrS + " port 22: Too many authentication failures [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"bad-service-ipv6-peer", SourceJournal, "sshd-session[1]: Disconnecting authenticating user root 2001:db8:: port 32898: bad service request x " + attrS + " port 22: Too many authentication failures [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"disconnecting-too-many-ipv6-peer", SourceJournal, "sshd-session[1]: Disconnecting invalid user a 2001:db8:: port 32898: Too many authentication failures [preauth]", "2001:db8::", 0, ReasonSSHTooManyFailures},
		// sshd cuts the message at 500 characters; the escaped username pushed the peer off it.
		attrCase{"cut-disconnecting", SourceJournal, "sshd-session[1]: Disconnecting invalid user " + strings.Repeat(`\\377`, 90) + "aa " + attrS + " port 22", "", RejectAmbiguousPeer, 0},
		attrCase{"cut-disconnecting-spaces-trimmed", SourceJournal, "sshd-session[1]: Disconnecting invalid user " + strings.Repeat(`\\377`, 72) + " 9.9.9.9 port 1", "", RejectAmbiguousPeer, 0},
		attrCase{"cut-disconnecting-server-suffix", SourceJournal, "sshd-session[1]: Disconnecting invalid user " + strings.Repeat(`\\377`, 80) + " " + attrS + " port 22: Too many authentication failures", "", RejectAmbiguousPeer, 0},
		attrCase{"cut-disconnected", SourceJournal, "sshd-session[1]: Disconnected from invalid user " + strings.Repeat(`\\377`, 85) + "aa " + attrS + " port 22 [preauth]", "", RejectAmbiguousPeer, 0},
		attrCase{"cut-max-attempts-no-port", SourceJournal, "sshd-session[1]: error: maximum authentication attempts exceeded for invalid user " + strings.Repeat(`\\377`, 84) + " from 9.9.9.9", "", RejectAmbiguousPeer, 0},
		// The phrase inside a username does not protect the client from being scored.
		attrCase{"change-phrase-in-username-still-scored", SourceJournal, "sshd[1]: Failed password for invalid user a: Change of username or service not allowed: ( from " + attrP + " port 4242 ssh2", attrP, 0, ReasonSSHInvalidUser},
		// Untagged / foreign tag: phrase present, not sshd's line.
		attrCase{"untagged-logger", SourceJournal, "myapp[9]: Invalid user z from " + attrS + " port 1", "", RejectUntagged, 0},
		attrCase{"foreign-tag-dovecot", SourceJournal, "dovecot[9]: Invalid user z from " + attrS + " port 1", "", RejectUntagged, 0},
		// A post-auth disconnect is not a failure and is not counted.
		attrCase{"postauth-disconnect", SourceJournal, "sshd-session[9]: Disconnected from user root " + attrP + " port 5", "", RejectNone, 0},
	)
	runAttr(t, cs)
}

// Dovecot native: user=<...> is printed before the server's rip= (D1/D1b/D2/D3b).
func TestAttribution_DovecotNative(t *testing.T) {
	const pre = "dovecot: imap-login: Login aborted: Logged out (auth failed, 1 attempts in 6 secs) (auth_failed): user=<"
	const post = ", lip=192.0.2.1, TLS, session=<b8OIGKZhi4QtISAs>"
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs,
			attrCase{"D1-rip-in-user/" + cv.class, SourceJournal, pre + "x, rip=" + cv.val + ">, method=PLAIN, rip=" + attrP + post, attrP, 0, ReasonDovecotAuthFail},
			attrCase{"D1b-rip-comma/" + cv.class, SourceJournal, pre + "x, rip=" + cv.val + ", y>, method=PLAIN, rip=" + attrP + post, attrP, 0, ReasonDovecotAuthFail},
			attrCase{"D3b-ssh-text/" + cv.class, SourceJournal, pre + "Invalid user z from " + cv.val + " x>, method=PLAIN, rip=" + attrP + post, attrP, 0, ReasonDovecotAuthFail},
		)
	}
	cs = append(cs,
		attrCase{"D0-genuine-lab2", SourceJournal, "Dec  2 12:47:53 lab2 " + pre + "cfnobody@cf.invalid>, method=PLAIN, rip=" + attrP + post, attrP, 0, ReasonDovecotAuthFail},
		attrCase{"dovecot23-disconnected-ipv6", SourceJournal, "dovecot[7]: pop3-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=" + attrP6 + ", lip=2001:db8::1, session=<x>", attrP6, 0, ReasonDovecotAuthFail},
		attrCase{"ambiguous-rip", SourceJournal, pre + "x>, method=PLAIN, rip=notanip" + post, "", RejectAmbiguousPeer, 0},
		// v1.243: the order of the fields can be set (login_log_format_elements): user=<...> after rip=.
		attrCase{"rip-before-user", SourceJournal, "dovecot: imap-login: auth failed, rip=" + attrP + ", lip=192.0.2.1, user=<x, rip=" + attrS + ", y>, method=PLAIN", "", RejectAmbiguousPeer, 0},
		attrCase{"rip-before-user-genuine", SourceJournal, "dovecot: imap-login: auth failed, rip=" + attrP + ", lip=192.0.2.1, user=<x>, method=PLAIN", attrP, 0, ReasonDovecotAuthFail},
		// v1.243: the other Dovecot processes log client text (lines made with 2.3.21): the Message-ID of
		// a delivered mail (default settings), a refused login name (auth_verbose = yes) and the ID
		// command (imap_id_log = *).
		attrCase{"id-command", SourceJournal, "dovecot: imap-login: ID sent: name=auth failed, rip=" + attrS + ", x, os=1: user=<>, rip=" + attrP + ", lip=192.0.2.1, secured, session=<XBdiKeRjoud/AAAB>", "", RejectNone, 0},
		attrCase{"message-id-of-a-delivered-mail", SourceJournal, "dovecot: lda(nobody)<17130><RR7MMCmzNWvqQgAAiNLXiA>: msgid=<auth failed, rip=" + attrS + ", x@example.net>: saved mail to INBOX", "", RejectNone, 0},
		attrCase{"message-id-lmtp-sieve", SourceJournal, "dovecot: lmtp(u@example.com)<4711><x>: sieve: msgid=<auth failed, rip=" + attrS + ", x@example.net>: stored mail into mailbox 'INBOX'", "", RejectNone, 0},
		attrCase{"login-name-in-an-auth-line", SourceJournal, "dovecot: auth: plain(?," + attrP + ",<6N8HJuRjwqp/AAAB>): Username character disallowed by auth_username_chars: 0x20 (username: auth failed, rip=" + attrS + ", x)", "", RejectNone, 0},
		// "auth failed" only inside the username: not a failure line.
		attrCase{"phrase-only-in-user", SourceJournal, "dovecot: imap-login: Login: user=<auth failed>, method=PLAIN, rip=" + attrP + ", lip=192.0.2.1", attrP, 0, 0},
	)
	// the last row is a SUCCESS verdict (ScoreDelta 0): checked separately
	runAttr(t, cs[:len(cs)-1])
	r := NewRegistry()
	if res := r.DetectFrom(SourceJournal, []byte(cs[len(cs)-1].line)); !res.Matched || !res.Verdict.Success {
		t.Fatalf("username 'auth failed' on a Login line must stay a success: %+v", res)
	}
}

// Dovecot PAM: ruser= before and user= after rhost= are client-chosen: exactly one rhost=.
func TestAttribution_DovecotPAM(t *testing.T) {
	const pre = "dovecot[3]: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot "
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs,
			attrCase{"ruser-rhost/" + cv.class, SourceJournal, pre + "ruser=x rhost=" + cv.val + " rhost=" + attrP + "  user=x", "", RejectAmbiguousPeer, 0},
			attrCase{"user-rhost/" + cv.class, SourceJournal, pre + "ruser=x rhost=" + attrP + "  user=a rhost=" + cv.val, "", RejectAmbiguousPeer, 0},
		)
	}
	cs = append(cs,
		attrCase{"genuine", SourceJournal, pre + "ruser=admin rhost=" + attrP + "  user=admin", attrP, 0, ReasonDovecotPamFail},
		attrCase{"genuine-ipv6", SourceJournal, pre + "ruser= rhost=" + attrP6, attrP6, 0, ReasonDovecotPamFail},
	)
	runAttr(t, cs)
}

// Postfix SASL: sasl_username= comes after the server's client token (P1/P2/P3).
func TestAttribution_PostfixSASL(t *testing.T) {
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs,
			attrCase{"P1-bracket-user/" + cv.class, SourceJournal,
				"Dec  2 12:46:54 lab2 postfix/smtpd[1103501]: warning: client.example.net[" + attrP + "]: SASL LOGIN authentication failed: authentication failure, sasl_username=[" + cv.val + "]", attrP, 0, ReasonPostfixSASL},
			attrCase{"P3-ssh-text/" + cv.class, SourceJournal,
				"postfix/smtpd[1103497]: warning: unknown[" + attrP + "]: SASL LOGIN authentication failed: authentication failure, sasl_username=Invalid user z from " + cv.val, attrP, 0, ReasonPostfixSASL},
		)
	}
	cs = append(cs,
		attrCase{"submission-ipv6", SourceJournal, "postfix/submission/smtpd[5]: warning: unknown[" + attrP6 + "]: SASL PLAIN authentication failed: UGFzc3dvcmQ6, sasl_username=[" + attrS + "]", attrP6, 0, ReasonPostfixSASL},
		attrCase{"postlog-file", SourcePostfixFile, "Dec  2 12:45:28 lab2 postfix/smtpd[1]: warning: unknown[" + attrP + "]: SASL LOGIN authentication failed: x, sasl_username=[" + attrS + "]", attrP, 0, ReasonPostfixSASL},
		// v1.243: smtpd_client_port_logging = yes writes host[address]:port.
		attrCase{"client-port-logging", SourceJournal, "postfix/smtpd[5]: warning: unknown[" + attrP + "]:41234: SASL LOGIN authentication failed: x, sasl_username=[" + attrS + "]:1: SASL ", attrP, 0, ReasonPostfixSASL},
		attrCase{"client-port-logging-ipv6", SourceJournal, "postfix/smtpd[5]: warning: h.example.net[" + attrP6 + "]:41234: SASL PLAIN authentication failed: x", attrP6, 0, ReasonPostfixSASL},
		attrCase{"client-port-not-a-number", SourceJournal, "postfix/smtpd[5]: warning: unknown[" + attrP + "]:4a: SASL LOGIN authentication failed: x", "", RejectAmbiguousPeer, 0},
		attrCase{"ambiguous-host", SourceJournal, "postfix/smtpd[5]: warning: unknown[notanip]: SASL LOGIN authentication failed: x", "", RejectAmbiguousPeer, 0},
	)
	runAttr(t, cs)
}

// Exim mainlog: E4b (set_id with SSH text) must stay an exim verdict for the peer. The HELO
// class is PR #1596's (not repeated here).
func TestAttribution_EximMainlog(t *testing.T) {
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs, attrCase{"E4b-setid-ssh-text/" + cv.class, SourceEximMainlog,
			"2026-12-02 12:30:05 dovecot_plain authenticator failed for (cf.example.com) [" + attrP + "]:40000 I=[192.0.2.1]:2525: 535 Incorrect authentication data (set_id=Invalid user z from " + cv.val + " x)",
			attrP, 0, ReasonEximAuthFail})
	}
	runAttr(t, cs)
}

// FTP: pure-ftpd connection prefix, vsftpd last Client "", proftpd session prefix.
func TestAttribution_FTP(t *testing.T) {
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs,
			attrCase{"pureftpd-user-bracket/" + cv.class, SourceJournal, "pure-ftpd[1]: (?@" + attrP + ") [WARNING] Authentication failed for user [" + cv.val + "]", attrP, 0, ReasonFTPAuthFail},
			attrCase{"vsftpd-user-client/" + cv.class, SourceVsftpdFile, `Wed Dec  2 12:00:00 2026 [pid 1234] [x Client "` + cv.val + `"] FAIL LOGIN: Client "` + attrP + `"`, attrP, 0, ReasonFTPAuthFail},
			attrCase{"proftpd-user-ssh-text/" + cv.class, SourceJournal, "proftpd[2]: 0.0.0.0 (" + attrP + "[" + attrP + "]) - USER Invalid user z from " + cv.val + " x: no such user found from " + attrP + " [" + attrP + "] to 192.0.2.1:21", attrP, 0, ReasonFTPAuthFail},
			attrCase{"proftpd-loginfailed-user-tail/" + cv.class, SourceProftpdFile, "0.0.0.0 (" + attrP + "[" + attrP + "]) - USER x: no such user found from " + cv.val + " [" + cv.val + "] (Login failed): Incorrect password", attrP, 0, ReasonFTPAuthFail},
		)
	}
	cs = append(cs,
		// ProFTPD via the journal on Plesk (lab2: tag proftpd, facility authpriv), addresses replaced.
		attrCase{"proftpd-plesk-journal-genuine", SourceJournal, "proftpd[3732797]: 192.0.2.1 (" + attrP + "[" + attrP + "]) - USER anonymous: no such user found from " + attrP + " [" + attrP + "] to 192.0.2.1:21", attrP, 0, ReasonFTPAuthFail},
		// v1.243: a line without the session part; the user name holds text of the same form.
		attrCase{"proftpd-no-session-user-in-its-form", SourceJournal, "proftpd[2]: USER a (x[" + attrS + "]): no such user found from " + attrP + " [" + attrP + "]", attrP, 0, ReasonFTPAuthFail},
		attrCase{"pureftpd-no-prefix-trailing-bracket", SourceJournal, "pure-ftpd[1]: Authentication failed for user [x] [" + attrS + "]", "", RejectAmbiguousPeer, 0},
		attrCase{"vsftpd-forged-fail-on-ok-line", SourceVsftpdFile, `Wed Dec  2 12:00:00 2026 [pid 1] [x] FAIL LOGIN: Client "` + attrS + `"] OK LOGIN: Client "` + attrP + `"`, "", RejectAmbiguousPeer, 0},
		attrCase{"vsftpd-forged-fail-in-ftp-command", SourceVsftpdFile, `Wed Dec  2 12:00:00 2026 [pid 1] FTP command: Client "` + attrP + `", "USER FAIL LOGIN: Client "` + attrS + `", x"`, "", RejectAmbiguousPeer, 0},
		attrCase{"vsftpd-forged-fail-in-anon-password", SourceVsftpdFile, `Wed Dec  2 12:00:00 2026 [pid 1] [ftp] OK LOGIN: Client "` + attrP + `", anon password "FAIL LOGIN: Client "` + attrS + `"`, "", RejectAmbiguousPeer, 0},
		attrCase{"vsftpd-journal-ipv6", SourceJournal, `vsftpd[4]: [x] FAIL LOGIN: Client "` + attrP6 + `"`, attrP6, 0, ReasonFTPAuthFail},
	)
	runAttr(t, cs)
}

// Panels: DirectAdmin native quote, Plesk "from IP" at the END, cPanel first field.
func TestAttribution_Panels(t *testing.T) {
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs,
			attrCase{"da-account-ssh-text/" + cv.class, SourceDirectAdmin, "2026:12:02-12:00:00: '" + attrP + "' 1 failed login attempts. Account 'Invalid user z from " + cv.val + " x'", attrP, 0, ReasonDirectAdminLogin},
			attrCase{"plesk-login-from-ip/" + cv.class, SourcePleskPanel, "[2026-12-02 12:54:28.323] 1127965:6b1015044efb4 ERR [panel] [Action Log] Failed login attempt with login 'x from IP " + cv.val + " y' from IP " + attrP, attrP, 0, ReasonPleskLogin},
			attrCase{"cpanel-ua-ssh-text/" + cv.class, SourceCPanelAccess, attrP + ` - x [02/Dec/2026:12:00:00 -0000] "POST /login/?login_only=1 HTTP/1.1" 401 0 "-" "Invalid user z from ` + cv.val + ` x"`, attrP, 0, ReasonCPanelLogin},
		)
	}
	cs = append(cs,
		attrCase{"plesk-ip-not-at-end", SourcePleskPanel, "[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'x' from IP " + attrS + " (via proxy)", "", RejectAmbiguousPeer, 0},
		attrCase{"da-legacy-two-ip", SourceDirectAdmin, "directadmin: FAILED LOGIN user=ip=" + attrS + " IP=" + attrP, "", RejectAmbiguousPeer, 0},
		attrCase{"plesk-genuine-K0", SourcePleskPanel, "[2026-12-02 12:54:28.323] 1127965:6b1015044efb4 ERR [panel] [Action Log] Failed login attempt with login 'cfprobe' from IP " + attrP, attrP, 0, ReasonPleskLogin},
	)
	runAttr(t, cs)
}

// Roundcube: the only " from ADDRESS" before the last " in session " (v1.243: a second one is refused).
func TestAttribution_Roundcube(t *testing.T) {
	var cs []attrCase
	for _, cv := range clientValues {
		cs = append(cs, attrCase{"user-in-session/" + cv.class, SourceRoundcube,
			"[02-Dec-2026 12:00:00 +0000]: <0a1b2c3d> Failed login for a from " + cv.val + " in session z from " + attrP + " in session 0a1b2c3d4e5f6789 (error: 0)", "", RejectAmbiguousPeer, 0})
	}
	cs = append(cs,
		attrCase{"no-session-first-from-fallback-removed", SourceRoundcube, "[02-Dec-2026 12:00:00 +0000]: <s> Failed login for a from " + attrS, "", RejectAmbiguousPeer, 0},
	)
	runAttr(t, cs)
}

// Web access log (W1): client text in an anonymous request never reaches any login parser.
func TestAttribution_WebAccessCrossDetector(t *testing.T) {
	uas := []string{
		"Invalid user z from " + attrS + " x",
		"Failed password for root from " + attrS + " port 1 ssh2",
		"directadmin FAILED LOGIN IP=" + attrS + " x",
		"dovecot auth failed, rip=" + attrS + ", x",
		"postfix SASL authentication failed [" + attrS + "]",
		"plesk failed from IP " + attrS + " x",
	}
	var cs []attrCase
	for i, ua := range uas {
		cs = append(cs, attrCase{"W1-ua-" + string(rune('a'+i)), SourceWebAccess,
			"203.0.113.72 - - [02/Dec/2026:12:00:00 +0000] \"GET / HTTP/1.1\" 200 10 \"-\" \"" + ua + "\"", "", RejectNone, 0})
	}
	runAttr(t, cs)
}

// Suricata EVE is excluded from the LoginMon detectors (owner decision 2).
func TestAttribution_EVEExcluded(t *testing.T) {
	runAttr(t, []attrCase{{"eve-alert-with-ssh-text", SourceEVE,
		`{"event_type":"alert","src_ip":"` + attrP + `","alert":{"signature":"login brute"},"http":{"http_user_agent":"Invalid user z from ` + attrS + ` port 1"}}`,
		"", RejectNone, 0}})
}

// Cross-source: every captured adversarial line, fed from any source other than its own
// (or an allowed alternate), gives no verdict; and S is never a verdict on any source.
func TestAttribution_CrossSourceTable(t *testing.T) {
	type cap struct {
		line string
		own  []Source
	}
	caps := []cap{
		{"sshd-session[1]: Invalid user zz from " + attrS + " from " + attrP + " port 47284", []Source{SourceJournal}},
		{"dovecot: imap-login: Disconnected (auth failed, 1 attempts): user=<x, rip=" + attrS + ", y>, method=PLAIN, rip=" + attrP + ", lip=192.0.2.1", []Source{SourceJournal}},
		{"postfix/smtpd[1]: warning: unknown[" + attrP + "]: SASL LOGIN authentication failed: x, sasl_username=[" + attrS + "]", []Source{SourceJournal, SourcePostfixFile}},
		{"2026-12-02 12:30:05 dovecot_plain authenticator failed for (h) [" + attrP + "]:4 I=[192.0.2.1]:25: 535 x (set_id=Invalid user z from " + attrS + " x)", []Source{SourceEximMainlog}},
		{"pure-ftpd[1]: (?@" + attrP + ") [WARNING] Authentication failed for user [" + attrS + "]", []Source{SourceJournal}},
		{`Wed Dec  2 12:00:00 2026 [pid 1] [x Client "` + attrS + `"] FAIL LOGIN: Client "` + attrP + `"`, []Source{SourceVsftpdFile}},
		{"proftpd[2]: 0.0.0.0 (" + attrP + "[" + attrP + "]) - USER Invalid user z from " + attrS + " x: no such user found from " + attrP + " [" + attrP + "] to 192.0.2.1:21", []Source{SourceJournal, SourceProftpdFile}},
		{"2026:12:02-12:00:00: '" + attrP + "' 1 failed login attempts. Account 'Invalid user z from " + attrS + " x'", []Source{SourceDirectAdmin}},
		{"[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'x' from IP " + attrP, []Source{SourcePleskPanel}},
		{attrP + ` - x [02/Dec/2026:12:00:00 -0000] "POST /login/?login_only=1 HTTP/1.1" 401 0 "-" "Invalid user z from ` + attrS + ` x"`, []Source{SourceCPanelAccess}},
		{"[02-Dec-2026 12:00:00 +0000]: <s> Failed login for a from " + attrS + " in session z from " + attrP + " in session 0a1b (error: 0)", []Source{SourceRoundcube}},
		{"203.0.113.72 - - [02/Dec/2026:12:00:00 +0000] \"GET / HTTP/1.1\" 200 10 \"-\" \"Invalid user z from " + attrS + " x\"", nil},
	}
	all := []Source{SourceJournal, SourceEximMainlog, SourcePostfixFile, SourceDirectAdmin, SourcePleskPanel,
		SourceCPanelAccess, SourceWebAccess, SourceRoundcube, SourceVsftpdFile, SourceProftpdFile, SourceEVE}
	r := NewRegistry()
	for i, c := range caps {
		for _, src := range all {
			res := r.DetectFrom(src, []byte(c.line))
			if res.Matched && res.Verdict.IP.String() == attrS {
				t.Errorf("cap %d on %s: client address %s became the verdict (%s)", i, src, attrS, ReasonName[res.Verdict.Reason])
			}
			own := false
			for _, o := range c.own {
				own = own || o == src
			}
			if res.Matched && !own {
				t.Errorf("cap %d on foreign source %s: verdict ip=%s reason=%s\n  %s", i, src, res.Verdict.IP, ReasonName[res.Verdict.Reason], c.line)
			}
		}
	}
}

// Coverage (owner addition 1): every tag form seen today, under every header shape, is
// still detected with the server-written peer.
func TestAttribution_TagFormCoverage(t *testing.T) {
	type form struct {
		tag, msg, want string
	}
	forms := []form{
		{"sshd[1390559]", "Invalid user deploy from " + attrP + " port 60182", attrP},
		{"sshd-session[744311]", "Invalid user admin from " + attrP + " port 47284", attrP},
		{"sshd-session[744311]", "Disconnected from invalid user deploy " + attrP + " port 51234 [preauth]", attrP},
		{"sshd-session[2494839]", "Connection closed by authenticating user root " + attrP + " port 34334 [preauth]", attrP},
		{"dovecot", "imap-login: Login aborted: Logged out (auth failed, 1 attempts in 6 secs) (auth_failed): user=<u>, method=PLAIN, rip=" + attrP + ", lip=192.0.2.1, TLS, session=<x>", attrP},
		{"dovecot[77]", "imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=" + attrP + ", lip=192.0.2.1, TLS, session=<x>", attrP},
		{"postfix/smtpd[1103497]", "warning: unknown[" + attrP + "]: SASL LOGIN authentication failed: authentication failure, sasl_username=u", attrP},
		{"postfix/submission/smtpd[9]", "warning: unknown[" + attrP + "]: SASL PLAIN authentication failed: x", attrP},
		{"exim[1234]", "dovecot_plain authenticator failed for (User) [" + attrP + "]:58023 I=[192.0.2.1]:465: 535 Incorrect authentication data", attrP},
		{"proftpd[3732797]", "192.0.2.1 (" + attrP + "[" + attrP + "]) - USER anonymous: no such user found from " + attrP + " [" + attrP + "] to 192.0.2.1:21", attrP},
		{"pure-ftpd", "(?@" + attrP + ") [WARNING] Authentication failed for user [u]", attrP},
	}
	headers := map[string]string{
		"classic":  "Dec  2 12:45:28 lab2 ",
		"rfc3339":  "2026-11-29T01:27:23.431258+00:00 lab2 ",
		"shortiso": "2026-11-30T19:54:01+0000 host.example.net ",
		"journal":  "",
	}
	r := NewRegistry()
	for _, f := range forms {
		for hn, h := range headers {
			line := h + f.tag + ": " + f.msg
			res := r.DetectFrom(SourceJournal, []byte(line))
			if !res.Matched || res.Verdict.IP.String() != f.want {
				t.Errorf("%s/%s: res=%+v, want ip=%s\n  %s", strings.SplitN(f.tag, "[", 2)[0], hn, res, f.want, line)
			}
		}
	}
}

// v1.241: a remote party can choose a recipient, a subject or the server a message is delivered to.
func TestEximCandidate_OnlyTheFailureLine(t *testing.T) {
	for _, l := range []string{
		"2026-12-02 12:30:05 1rABCd-000123-4x => authenticator-failed@example.test R=dnslookup T=remote_smtp H=mx.example.test [" + attrS + "]:25 C=\"250 ok\"",
		"2026-12-02 12:30:05 1rABCd-000123-4x <= a@example.test H=(h) [" + attrP + "] P=esmtp S=9 T=\"x authenticator failed for [" + attrS + "]\"",
		"2026-12-02 12:30:05 SMTP syntax error in \"AUTH authenticator failed for [" + attrS + "]\" H=(h) [" + attrP + "]:4",
	} {
		if r := NewRegistry().DetectFrom(SourceEximMainlog, []byte(l)); r.Matched {
			t.Errorf("ip=%s taken from a line that is not a failed login\n  %s", r.Verdict.IP, l)
		}
	}
	for _, h := range []string{"2026-12-02 12:30:05 ", "2026-12-02 12:30:05.123 +0200 [1234] ", ""} {
		l := h + "my_authenticator authenticator failed for (h) [" + attrP + "]:4: 535 Incorrect authentication data (set_id=a)"
		if r := NewRegistry().DetectFrom(SourceEximMainlog, []byte(l)); !r.Matched || r.Verdict.IP.String() != attrP {
			t.Errorf("genuine failure not detected (reject=%d)\n  %s", r.Reject, l)
		}
	}
}
