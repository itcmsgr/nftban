// =============================================================================
// NFTBan v1.0.30 - Mail Detector Tests
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="mail_detector_test"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-03"
// meta:description="Unit tests and benchmarks for Mail detector"
//
// Fixtures sourced from real production logs:
// - host (AlmaLinux 9, DirectAdmin): Exim mainlog + /var/log/secure
// - a sample host (AlmaLinux 9, cPanel): /var/log/maillog + /var/log/secure
// - host (Ubuntu 24.04, Plesk): /var/log/maillog + /var/log/auth.log
//
// meta:inventory.files="mail_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

import (
	"net/netip"
	"testing"

	"github.com/itcmsgr/nftban/internal/loginmon/pipeline/parser/exim"
)

// ---------------------------------------------------------------------------
// Dovecot native: "auth failed, rip=<ip>"
// ---------------------------------------------------------------------------

func TestMailDetector_DovecotNative(t *testing.T) {
	d := NewMailDetector()

	tests := []struct {
		name       string
		line       string
		wantIP     string
		wantReason uint16
		wantMatch  bool
	}{
		{
			name:       "dovecot auth failed IPv4",
			line:       "Apr 03 14:22:01 host dovecot: imap-login: auth failed, rip=203.0.113.10, lip=10.0.0.1, user=<admin>, method=PLAIN",
			wantIP:     "203.0.113.10",
			wantReason: ReasonDovecotAuthFail,
			wantMatch:  true,
		},
		{
			name:       "dovecot auth failed with auth failed signal",
			line:       "Apr 03 14:22:01 host dovecot: auth failed, rip=203.0.113.42, lip=10.0.0.1",
			wantIP:     "203.0.113.42",
			wantReason: ReasonDovecotAuthFail,
			wantMatch:  true,
		},
		{
			name:       "dovecot auth failed IPv6",
			line:       "Apr 03 14:22:01 host dovecot: auth failed, rip=2001:db8::dead:beef, lip=::1",
			wantIP:     "2001:db8::dead:beef",
			wantReason: ReasonDovecotAuthFail,
			wantMatch:  true,
		},
		{
			name:      "dovecot unrelated line",
			line:      "Apr 03 14:22:01 host dovecot: master: Dovecot v2.3.21 starting up",
			wantMatch: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v, ok := d.Detect([]byte(tt.line))
			if ok != tt.wantMatch {
				t.Errorf("Detect() match = %v, want %v", ok, tt.wantMatch)
				return
			}
			if !tt.wantMatch {
				return
			}
			if v.IP.String() != tt.wantIP {
				t.Errorf("Detect() IP = %v, want %v", v.IP.String(), tt.wantIP)
			}
			if v.Reason != tt.wantReason {
				t.Errorf("Detect() Reason = %v, want %v", v.Reason, tt.wantReason)
			}
			if v.Service != "dovecot" {
				t.Errorf("Detect() Service = %v, want dovecot", v.Service)
			}
		})
	}
}

// ---------------------------------------------------------------------------
// Dovecot PAM: "pam_unix(dovecot:auth): authentication failure ... rhost=<ip>"
// Source: /var/log/secure (EL9), /var/log/auth.log (Debian/Ubuntu)
// ---------------------------------------------------------------------------

func TestMailDetector_DovecotPam(t *testing.T) {
	d := NewMailDetector()

	tests := []struct {
		name       string
		line       string
		wantIP     string
		wantReason uint16
		wantUser   string
		wantMatch  bool
	}{
		{
			// Sample format from a host /var/log/secure
			name:       "PAM dovecot auth failure with user",
			line:       "Apr  3 10:15:22 host dovecot: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=admin rhost=203.0.113.10 user=admin",
			wantIP:     "203.0.113.10",
			wantReason: ReasonDovecotPamFail,
			wantUser:   "admin",
			wantMatch:  true,
		},
		{
			// PAM without user field
			name:       "PAM dovecot auth failure without user",
			line:       "Apr  3 10:15:22 host dovecot: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot rhost=203.0.113.33",
			wantIP:     "203.0.113.33",
			wantReason: ReasonDovecotPamFail,
			wantUser:   "",
			wantMatch:  true,
		},
		{
			// IPv6 PAM
			name:       "PAM dovecot auth failure IPv6",
			line:       "Apr  3 10:15:22 host dovecot: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot rhost=2001:db8:c17:abcd::1 user=test",
			wantIP:     "2001:db8:c17:abcd::1",
			wantReason: ReasonDovecotPamFail,
			wantUser:   "test",
			wantMatch:  true,
		},
		{
			// Not dovecot PAM — sshd PAM should NOT match
			name:      "PAM sshd should not match",
			line:      "Apr  3 10:15:22 host sshd[1234]: pam_unix(sshd:auth): authentication failure; logname= uid=0 euid=0 tty=ssh rhost=10.0.0.1 user=root",
			wantMatch: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v, ok := d.Detect([]byte(tt.line))
			if ok != tt.wantMatch {
				t.Errorf("Detect() match = %v, want %v", ok, tt.wantMatch)
				return
			}
			if !tt.wantMatch {
				return
			}
			if v.IP.String() != tt.wantIP {
				t.Errorf("Detect() IP = %v, want %v", v.IP.String(), tt.wantIP)
			}
			if v.Reason != tt.wantReason {
				t.Errorf("Detect() Reason = %v, want %v", v.Reason, tt.wantReason)
			}
			if v.User != tt.wantUser {
				t.Errorf("Detect() User = %v, want %v", v.User, tt.wantUser)
			}
			if v.Service != "dovecot" {
				t.Errorf("Detect() Service = %v, want dovecot", v.Service)
			}
		})
	}
}

// ---------------------------------------------------------------------------
// Postfix: "SASL LOGIN authentication failed.*[<ip>]"
// Source: /var/log/maillog (EL9/Ubuntu), /var/log/mail.log (Debian)
// ---------------------------------------------------------------------------

func TestMailDetector_Postfix(t *testing.T) {
	d := NewMailDetector()

	tests := []struct {
		name       string
		line       string
		wantIP     string
		wantReason uint16
		wantMatch  bool
	}{
		{
			name:       "postfix SASL LOGIN failure",
			line:       "Apr  3 12:00:01 host postfix/smtpd[54321]: warning: unknown[203.0.113.10]: SASL LOGIN authentication failed: authentication failure",
			wantIP:     "203.0.113.10",
			wantReason: ReasonPostfixSASL,
			wantMatch:  true,
		},
		{
			name:       "postfix SASL PLAIN failure",
			line:       "Apr  3 12:00:01 host postfix/smtpd[54321]: warning: unknown[203.0.113.34]: SASL PLAIN authentication failed: UGFzc3dvcmQ=",
			wantIP:     "203.0.113.34",
			wantReason: ReasonPostfixSASL,
			wantMatch:  true,
		},
		{
			name:       "postfix SASL with IPv6",
			line:       "Apr  3 12:00:01 host postfix/smtpd[54321]: warning: unknown[2001:db8::1]: SASL LOGIN authentication failed: generic failure",
			wantIP:     "2001:db8::1",
			wantReason: ReasonPostfixSASL,
			wantMatch:  true,
		},
		{
			name:      "postfix non-auth line",
			line:      "Apr  3 12:00:01 host postfix/smtpd[54321]: connect from unknown[203.0.113.10]",
			wantMatch: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v, ok := d.Detect([]byte(tt.line))
			if ok != tt.wantMatch {
				t.Errorf("Detect() match = %v, want %v", ok, tt.wantMatch)
				return
			}
			if !tt.wantMatch {
				return
			}
			if v.IP.String() != tt.wantIP {
				t.Errorf("Detect() IP = %v, want %v", v.IP.String(), tt.wantIP)
			}
			if v.Reason != tt.wantReason {
				t.Errorf("Detect() Reason = %v, want %v", v.Reason, tt.wantReason)
			}
			if v.Service != "postfix" {
				t.Errorf("Detect() Service = %v, want postfix", v.Service)
			}
		})
	}
}

// ---------------------------------------------------------------------------
// Exim: "authenticator failed for.*[<ip>]"
// Source: /var/log/exim/mainlog (DA), /var/log/exim4/mainlog (Debian)
// The critical test: Exim dual-IP format where extractBracketIP must
// pick the LAST bracket pair (real TCP peer), not the first (claimed).
// ---------------------------------------------------------------------------

func TestMailDetector_Exim(t *testing.T) {
	d := NewMailDetector()

	tests := []struct {
		name       string
		line       string
		wantIP     string
		wantReason uint16
		wantMatch  bool
	}{
		{
			// Real host format: dual-IP with H=(claimed) [real_tcp_peer]
			name:       "exim dual-IP auth failure (host real format)",
			line:       `2026-04-03 08:12:33 dovecot_plain authenticator failed for (User) [203.0.113.10]:58023 H=([10.0.0.99]) [203.0.113.10] I=[10.0.0.1]:465: 535 Incorrect authentication data (set_id=admin@example.com)`,
			wantIP:     "203.0.113.10",
			wantReason: ReasonEximAuthFail,
			wantMatch:  true,
		},
		{
			// Single-IP Exim format
			name:       "exim single-IP auth failure",
			line:       `2026-04-03 08:12:33 dovecot_plain authenticator failed for (User) [203.0.113.42]:58023 I=[10.0.0.1]:465: 535 Incorrect authentication data`,
			wantIP:     "203.0.113.42",
			wantReason: ReasonEximAuthFail,
			wantMatch:  true,
		},
		{
			// IPv6 Exim
			name:       "exim IPv6 auth failure",
			line:       `2026-04-03 08:12:33 dovecot_plain authenticator failed for (User) [2001:db8::1]:58023 I=[::1]:465: 535 Incorrect authentication data`,
			wantIP:     "2001:db8::1",
			wantReason: ReasonEximAuthFail,
			wantMatch:  true,
		},
		{
			// Syslog-routed Exim format (contains "exim" prefix)
			name:       "exim syslog format auth failure",
			line:       "Apr  3 08:12:33 host exim[1234]: dovecot_plain authenticator failed for (User) [203.0.113.10]:58023 I=[10.0.0.1]:465",
			wantIP:     "203.0.113.10",
			wantReason: ReasonEximAuthFail,
			wantMatch:  true,
		},
		{
			// Exim connection log — no authenticator keyword
			name:      "exim connection log no match",
			line:      `2026-04-03 08:12:33 SMTP connection from [203.0.113.10]:58023 I=[10.0.0.1]:25`,
			wantMatch: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v, ok := d.Detect([]byte(tt.line))
			if ok != tt.wantMatch {
				t.Errorf("Detect() match = %v, want %v", ok, tt.wantMatch)
				return
			}
			if !tt.wantMatch {
				return
			}
			if v.IP.String() != tt.wantIP {
				t.Errorf("Detect() IP = %v, want %v", v.IP.String(), tt.wantIP)
			}
			if v.Reason != tt.wantReason {
				t.Errorf("Detect() Reason = %v, want %v", v.Reason, tt.wantReason)
			}
			if v.Service != "exim" {
				t.Errorf("Detect() Service = %v, want exim", v.Service)
			}
		})
	}
}

// ---------------------------------------------------------------------------
// extractBracketIP edge cases
// ---------------------------------------------------------------------------

func TestMailDetector_ExtractBracketIP(t *testing.T) {
	d := NewMailDetector()

	tests := []struct {
		name   string
		line   string
		wantIP string
		wantOK bool
	}{
		{
			name:   "single bracket IP",
			line:   "something [10.0.0.1] something",
			wantIP: "10.0.0.1",
			wantOK: true,
		},
		{
			// Backward scan: returns last valid bracket IP
			name:   "dual bracket IP returns last (backward scan)",
			line:   "from [203.0.113.10] to [10.0.0.1] done",
			wantIP: "10.0.0.1",
			wantOK: true,
		},
		{
			name:   "IPv6 in brackets",
			line:   "from [2001:db8::1] port 25",
			wantIP: "2001:db8::1",
			wantOK: true,
		},
		{
			name:   "no brackets",
			line:   "no brackets here",
			wantOK: false,
		},
		{
			name:   "non-IP in brackets",
			line:   "hostname [not-an-ip] blah",
			wantOK: false,
		},
		{
			name:   "empty brackets",
			line:   "empty [] brackets",
			wantOK: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			addr, ok := d.extractBracketIP([]byte(tt.line))
			if ok != tt.wantOK {
				t.Errorf("extractBracketIP() ok = %v, want %v", ok, tt.wantOK)
				return
			}
			if !tt.wantOK {
				return
			}
			if addr.String() != tt.wantIP {
				t.Errorf("extractBracketIP() IP = %v, want %v", addr.String(), tt.wantIP)
			}
		})
	}
}

// ---------------------------------------------------------------------------
// exim.FailurePeer (used by the Exim detector): first [ip] outside (...), HELO skipped.
// v1.239 BUG-EXIM-PARSER-TAKES-HELO-LITERAL-AS-SOURCE-IP: the HELO literal is
// client-controlled; the old forward scan returned it, so an attacker could hide
// behind [127.0.0.1] / a private address, or get any third-party address banned.
// In-memory unit test, documentation-range peer addresses, no traffic.
// ---------------------------------------------------------------------------

func TestMailDetector_ExtractPeerBracketIP(t *testing.T) {
	tests := []struct {
		name   string
		line   string
		wantIP string
		wantOK bool
	}{
		{name: "single bracket IP", line: "login authenticator failed for [10.0.0.1] something", wantIP: "10.0.0.1", wantOK: true},
		{name: "peer first, then H=(helo) and I=", line: `login authenticator failed for [203.0.113.10]:58023 H=([10.0.0.99]) [203.0.113.10] I=[10.0.0.1]:465`, wantIP: "203.0.113.10", wantOK: true},
		{name: "a non-IP where Exim writes the peer: no IP", line: `login authenticator failed for [not-an-ip] then [203.0.113.1]:25`, wantOK: false},
		{name: "no brackets", line: "login authenticator failed for no brackets here", wantOK: false},
		{name: "HELO loopback literal is not the peer", line: `plain authenticator failed for H=([127.0.0.1]) [198.51.100.104]: 535 Incorrect authentication data`, wantIP: "198.51.100.104", wantOK: true},
		{name: "HELO private literal is not the peer", line: `login authenticator failed for H=([192.168.1.6]) [203.0.113.253]: 535 Incorrect authentication data`, wantIP: "203.0.113.253", wantOK: true},
		{name: "HELO third-party IPv4, peer IPv6", line: `plain authenticator failed for H=([192.0.2.7]) [2001:db8:1300:12e::a]: 535 Incorrect authentication data`, wantIP: "2001:db8:1300:12e::a", wantOK: true},
		{name: "H=name (helo [lit]) [peer]", line: `login authenticator failed for H=mail.example.test (helo [192.0.2.4]) [198.51.100.8]: 535 Incorrect authentication data`, wantIP: "198.51.100.8", wantOK: true},
		{name: "HELO word, unchanged behaviour", line: `plain authenticator failed for H=(x21z503cwshqhvt6mhdf3) [203.0.113.137]: 535 Incorrect authentication data`, wantIP: "203.0.113.137", wantOK: true},
		{name: "only the HELO has a bracket IP: no IP", line: `login authenticator failed for H=([192.0.2.9]): 535 Incorrect authentication data`, wantOK: false},
		{name: "Exim pid bracket is skipped", line: `2026-04-03 08:12:33 [1234] dovecot_plain authenticator failed for (User) [203.0.113.10]:58023 I=[10.0.0.1]:465`, wantIP: "203.0.113.10", wantOK: true},
		{name: "IPv4-mapped peer is unmapped", line: `login authenticator failed for H=([192.0.2.1]) [::ffff:198.51.100.20]: 535`, wantIP: "198.51.100.20", wantOK: true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			addr, ok := func() (netip.Addr, bool) { a, _, k := exim.FailurePeer([]byte(tt.line)); return a, k }()
			if ok != tt.wantOK {
				t.Errorf("FailurePeer() ok = %v, want %v", ok, tt.wantOK)
				return
			}
			if !tt.wantOK {
				return
			}
			if addr.String() != tt.wantIP {
				t.Errorf("FailurePeer() IP = %v, want %v", addr.String(), tt.wantIP)
			}
		})
	}
}

// ---------------------------------------------------------------------------
// No-match lines should not trigger any mail detector
// ---------------------------------------------------------------------------

func TestMailDetector_NoMatch(t *testing.T) {
	d := NewMailDetector()

	noMatchLines := []string{
		"Apr  3 10:15:22 host sshd[1234]: Failed password for root from 10.0.0.1 port 22 ssh2",
		"Apr  3 10:15:22 host systemd[1]: Started Daily apt upgrade and clean activities.",
		"Apr  3 10:15:22 host kernel: [UFW BLOCK] IN=eth0",
		"",
		"random garbage",
	}

	for _, line := range noMatchLines {
		_, ok := d.Detect([]byte(line))
		if ok {
			t.Errorf("Detect() should not match: %s", line)
		}
	}
}

// ---------------------------------------------------------------------------
// Benchmarks
// ---------------------------------------------------------------------------

func BenchmarkMailDetector_DovecotNative(b *testing.B) {
	d := NewMailDetector()
	line := []byte("Apr 03 14:22:01 host dovecot: auth failed, rip=203.0.113.10, lip=10.0.0.1")

	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		d.Detect(line)
	}
}

func BenchmarkMailDetector_DovecotPam(b *testing.B) {
	d := NewMailDetector()
	line := []byte("Apr  3 10:15:22 host dovecot: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=admin rhost=203.0.113.10 user=admin")

	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		d.Detect(line)
	}
}

func BenchmarkMailDetector_EximDualIP(b *testing.B) {
	d := NewMailDetector()
	line := []byte(`2026-04-03 08:12:33 dovecot_plain authenticator failed for (User) [203.0.113.10]:58023 H=([10.0.0.99]) [203.0.113.10] I=[10.0.0.1]:465: 535 Incorrect authentication data (set_id=admin@example.com)`)

	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		d.Detect(line)
	}
}

func BenchmarkMailDetector_NoMatch(b *testing.B) {
	d := NewMailDetector()
	line := []byte("Apr  3 10:15:22 host sshd[1234]: Accepted publickey for admin from 10.0.0.1 port 22 ssh2")

	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		d.Detect(line)
	}
}
