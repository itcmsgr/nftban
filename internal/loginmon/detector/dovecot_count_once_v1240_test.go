// =============================================================================
// NFTBan v1.240 - Dovecot: one failure counts once; Dovecot's own log file
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="detector_dovecot_count_once_v1240_test"
// meta:type="test"
// meta:version="1.240.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.240 owner decision 2026-12-05 (BUG-LOGINMON-DOVECOT-ONE-WRONG-PASSWORD-SCORES-TWICE-PAM-PLUS-DISCONNECTED, BUG-LOGINMON-DOVECOT-DEDICATED-LOG-FILE-NEVER-READ). (1) Dovecot's summary 'auth failed, N attempts' scores 9 x min(N,5) (owner 2026-12-09: mail logins get 5 attempts before the first ban; was 15 x min(N,3)), never more than 45 from one line; (2) the PAM dovecot:auth line scores 0 while the summary is readable and 9 when it is the only readable source; (3) with the default scorer, from score 0: 1 failure = 9, 2 = 18, 3 = 27, 4 = 36 and no ban, 5 = 45 and a temp ban, the same for 5 attempts on one connection and on five connections, for the journal pair (PAM + summary) and for PAM-only; (4) a 0-point verdict never triggers a ban decision; (5) Dovecot's own log file (source dovecot_file): timestamp and 'Info: ' removed, LAST rip=, login processes only; Postfix/Exim/PAM text in that file never scores. Lines are the EL9 formats measured in evidence_mail_p0 with documentation-range addresses (RFC 5737). In-memory unit test, no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/detector/mail.go,internal/loginmon/detector/scorer.go,internal/loginmon/detector/source.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package detector

import (
	"fmt"
	"net/netip"
	"testing"
)

// EL9 journal renderings of the two lines one wrong IMAP password writes (evidence_mail_p0,
// dovecot 2.3.16, passdb pam): SYSLOG_IDENTIFIER "auth" (facility 10) and "dovecot" (2).
func pamLine(ip string) string {
	return "auth: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u1 rhost=" + ip + "  user=u1"
}

func summaryLine(ip string, n int) string {
	return fmt.Sprintf("dovecot: imap-login: Disconnected: Aborted login by logging out (auth failed, %d attempts in 0 secs): user=<u1>, rip=%s, lip=192.0.2.1, session=<x>", n, ip)
}

func TestDovecotSummary_ScoresNineTimesAttemptsCappedAtFive(t *testing.T) {
	d := NewMailDetector()
	for _, c := range []struct {
		n, want int
	}{{1, 9}, {2, 18}, {3, 27}, {4, 36}, {5, 45}, {6, 45}, {7, 45}, {999999, 45}} {
		r := d.detectSource(SourceJournal, []byte(summaryLine("203.0.113.5", c.n)))
		if !r.Matched || int(r.Verdict.ScoreDelta) != c.want || r.Verdict.IP.String() != "203.0.113.5" {
			t.Fatalf("N=%d: %+v, want +%d for 203.0.113.5", c.n, r, c.want)
		}
	}
	// 2.4 wording and a summary without a count: one failure.
	for _, l := range []string{
		"dovecot: imap-login: Login aborted: Connection closed (auth failed, 2 attempts in 15 secs) (auth_failed): user=<u>, method=PLAIN, rip=203.0.113.6, lip=192.0.2.1, session=<x>",
		"dovecot: imap-login: Disconnected (auth failed): user=<u>, rip=203.0.113.6, lip=192.0.2.1",
	} {
		r := d.detectSource(SourceJournal, []byte(l))
		if !r.Matched || r.Verdict.IP.String() != "203.0.113.6" {
			t.Fatalf("not matched: %q %+v", l, r)
		}
	}
	r := d.detectSource(SourceJournal, []byte("dovecot: imap-login: Disconnected (auth failed): user=<u>, rip=203.0.113.6, lip=192.0.2.1"))
	if r.Verdict.ScoreDelta != 9 {
		t.Fatalf("summary without a count: +%d, want +9", r.Verdict.ScoreDelta)
	}
	// The count is read from the server-written phrase only: a username cannot raise it.
	l := "dovecot: imap-login: Disconnected (auth failed, 1 attempts in 2 secs): user=<auth failed, 9 attempts>, rip=203.0.113.7, lip=192.0.2.1"
	if r := d.detectSource(SourceJournal, []byte(l)); r.Verdict.ScoreDelta != 9 {
		t.Fatalf("username raised the count: +%d", r.Verdict.ScoreDelta)
	}
}

func TestDovecotPam_ZeroWhileSummaryReadable_NineWhenOnlySource(t *testing.T) {
	d := NewMailDetector()
	r := d.detectSource(SourceJournal, []byte(pamLine("203.0.113.8")))
	if !r.Matched || r.Verdict.Reason != ReasonDovecotPamFail || r.Verdict.ScoreDelta != 0 {
		t.Fatalf("default (summary readable): %+v, want a dovecot_pam_fail detection with 0 points", r)
	}
	d.SetDovecotPamOnly(true)
	r = d.detectSource(SourceJournal, []byte(pamLine("203.0.113.8")))
	if !r.Matched || r.Verdict.ScoreDelta != 9 {
		t.Fatalf("PAM only: %+v, want +9", r)
	}
	// Registry forwards the selection.
	reg := NewRegistry()
	reg.SetDovecotPamOnly(true)
	if res := reg.DetectFrom(SourceJournal, []byte(pamLine("203.0.113.8"))); res.Verdict.ScoreDelta != 9 {
		t.Fatalf("registry did not forward PAM-only: %+v", res)
	}
}

// run feeds lines through the registry and a default scorer; returns the score and the
// first ban action (nil when none).
func run(t *testing.T, reg *Registry, s *Scorer, lines []string) (int32, *BanAction) {
	t.Helper()
	var ban *BanAction
	var ip netip.Addr
	for _, l := range lines {
		res := reg.DetectFrom(SourceJournal, []byte(l))
		if !res.Matched {
			t.Fatalf("line not matched: %q", l)
		}
		ip = res.Verdict.IP
		if a := s.RecordVerdict(res.Verdict); a != nil && ban == nil {
			ban = a
		}
	}
	st, _ := s.GetIPState(ip)
	return st.Score, ban
}

// The owner's RC table as a unit test (initial score 0, default thresholds, before decay).
func TestDovecotOneFailureCountsOnce_OwnerTable(t *testing.T) {
	const ip = "203.0.113.9"
	one := []string{pamLine(ip), summaryLine(ip, 1)} // one connection, one wrong password
	type tc struct {
		name  string
		lines []string
		want  int32
		ban   bool
	}
	cat := func(xs ...[]string) []string {
		var o []string
		for _, x := range xs {
			o = append(o, x...)
		}
		return o
	}
	pamOnly := func(n int) []string {
		o := make([]string, n)
		for i := range o {
			o[i] = pamLine(ip)
		}
		return o
	}
	journal := []tc{
		{"1 failure", one, 9, false},
		{"2 failures", cat(one, one), 18, false},
		{"3 failures on 3 connections", cat(one, one, one), 27, false},
		{"3 attempts on 1 connection", []string{pamLine(ip), pamLine(ip), pamLine(ip), summaryLine(ip, 3)}, 27, false},
		{"4 failures on 4 connections", cat(one, one, one, one), 36, false},
		{"5 failures on 5 connections", cat(one, one, one, one, one), 45, true},
		{"5 attempts on 1 connection", cat(pamOnly(5), []string{summaryLine(ip, 5)}), 45, true},
	}
	for _, c := range journal {
		t.Run("summary/"+c.name, func(t *testing.T) {
			score, ban := run(t, NewRegistry(), NewScorer(fixedLimits()), c.lines)
			if score != c.want || (ban != nil) != c.ban {
				t.Fatalf("score=%d ban=%v, want score=%d ban=%v", score, ban != nil, c.want, c.ban)
			}
			if ban != nil && (ban.IP.String() != ip || ban.Duration == 0 || ban.Score != 45) {
				t.Fatalf("ban %+v: want a temp ban of %s at 45", ban, ip)
			}
		})
	}
	// log_path=/dev/stderr: the summary is not read; the PAM line is the only source.
	for _, c := range []tc{{"1", pamOnly(1), 9, false}, {"2", pamOnly(2), 18, false}, {"3", pamOnly(3), 27, false}, {"4", pamOnly(4), 36, false}, {"5", pamOnly(5), 45, true}} {
		t.Run("pam_only/"+c.name, func(t *testing.T) {
			reg := NewRegistry()
			reg.SetDovecotPamOnly(true)
			score, ban := run(t, reg, NewScorer(fixedLimits()), c.lines)
			if score != c.want || (ban != nil) != c.ban {
				t.Fatalf("score=%d ban=%v, want score=%d ban=%v", score, ban != nil, c.want, c.ban)
			}
		})
	}
}

// Lead decision 2026-12-06: Dovecot settings unknown -> PAM +9 per failure (owner 2026-12-09; was +15), summary 0 (a
// detection), so each failure still counts once on a PAM-backed host.
func TestDovecotSettingsUnknown_PamScoresSummaryZero(t *testing.T) {
	const ip = "203.0.113.13"
	d := NewMailDetector()
	d.SetDovecotScoring(DovecotScorePamNotSummary)
	if r := d.detectSource(SourceJournal, []byte(summaryLine(ip, 3))); !r.Matched || r.Verdict.ScoreDelta != 0 {
		t.Fatalf("summary with settings unknown: %+v, want a 0-point detection", r)
	}
	if r := d.detectSource(SourceJournal, []byte(pamLine(ip))); !r.Matched || r.Verdict.ScoreDelta != 9 {
		t.Fatalf("PAM with settings unknown: %+v, want +9", r)
	}
	one := []string{pamLine(ip), summaryLine(ip, 1)}
	for _, c := range []struct {
		name  string
		lines []string
		want  int32
		ban   bool
	}{
		{"1 failure", one, 9, false},
		{"2 failures", append(append([]string{}, one...), one...), 18, false},
		{"3 connections", append(append(append([]string{}, one...), one...), one...), 27, false},
		{"1 connection x 3", []string{pamLine(ip), pamLine(ip), pamLine(ip), summaryLine(ip, 3)}, 27, false},
		{"4 connections", append(append(append(append([]string{}, one...), one...), one...), one...), 36, false},
		{"5 connections", append(append(append(append(append([]string{}, one...), one...), one...), one...), one...), 45, true},
		{"1 connection x 5", []string{pamLine(ip), pamLine(ip), pamLine(ip), pamLine(ip), pamLine(ip), summaryLine(ip, 5)}, 45, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			reg := NewRegistry()
			reg.SetDovecotScoring(DovecotScorePamNotSummary)
			score, ban := run(t, reg, NewScorer(fixedLimits()), c.lines)
			if score != c.want || (ban != nil) != c.ban {
				t.Fatalf("score=%d ban=%v, want score=%d ban=%v", score, ban != nil, c.want, c.ban)
			}
		})
	}
}

// A 0-point verdict is a detection only: it never runs the ban decision.
func TestScorer_ZeroPointVerdictNeverBans(t *testing.T) {
	cfg := fixedLimits()
	cfg.RecentBanWindow = 0
	s := NewScorer(cfg)
	ip := netip.MustParseAddr("203.0.113.10")
	if a := s.RecordVerdict(Verdict{IP: ip, Reason: ReasonDovecotAuthFail, ScoreDelta: 45, Service: "dovecot"}); a == nil {
		t.Fatal("45 points did not ban")
	}
	if a := s.RecordVerdict(Verdict{IP: ip, Reason: ReasonDovecotPamFail, ScoreDelta: 0, Service: "dovecot"}); a != nil {
		t.Fatalf("a 0-point PAM line banned again: %+v", a)
	}
	st, _ := s.GetIPState(ip)
	if st.Detections != 2 || st.Score != 45 {
		t.Fatalf("state %+v: want 2 detections, score 45", st)
	}
}

func TestDovecotFile_OwnLogFormat(t *testing.T) {
	reg := NewRegistry()
	const p, s = "203.0.113.11", "198.51.100.11"
	if n, ok := ParseSource("dovecot_file"); !ok || n != SourceDovecotFile {
		t.Fatal("source name dovecot_file does not round-trip")
	}
	good := []struct {
		line string
		want int16
	}{
		{"Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts in 2 secs): user=<u>, method=PLAIN, rip=" + p + ", lip=192.0.2.1, session=<x>", 9},
		{"Dec  5 20:51:43 pop3-login: Info: Disconnected: Aborted login by logging out (auth failed, 3 attempts in 9 secs): user=<u>, rip=" + p + ", lip=192.0.2.1", 27},
		{"Dec  5 20:51:43 pop3-login: Info: Disconnected: Aborted login by logging out (auth failed, 5 attempts in 9 secs): user=<u>, rip=" + p + ", lip=192.0.2.1", 45},
		{"imap-login: Info: Disconnected (auth failed, 2 attempts in 2 secs): user=<u>, rip=" + p + ", lip=192.0.2.1", 18}, // log_timestamp = ""
		// username spoof: the LAST rip= is the server's
		{"Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, 1 attempts): user=<x, rip=" + s + ", y>, method=PLAIN, rip=" + p + ", lip=192.0.2.1", 9},
	}
	for _, g := range good {
		r := reg.DetectFrom(SourceDovecotFile, []byte(g.line))
		if !r.Matched || r.Verdict.IP.String() != p || r.Verdict.ScoreDelta != g.want || r.Verdict.Service != "dovecot" {
			t.Fatalf("%q: %+v, want +%d for %s", g.line, r, g.want, p)
		}
	}
	if r := reg.DetectFrom(SourceDovecotFile, []byte("Dec 05 20:51:43 imap-login: Info: Login: user=<u>, method=PLAIN, rip="+p+", lip=192.0.2.1")); !r.Matched || !r.Verdict.Success {
		t.Fatalf("Login line in the file is not a success verdict: %+v", r)
	}
	// Other services' text, PAM text, non-login processes, and non-Info levels in that
	// file never score.
	for _, l := range []string{
		"Dec 05 20:51:43 mail postfix/smtpd[1]: warning: unknown[" + s + "]: SASL LOGIN authentication failed: x",
		"Dec 05 20:51:43 host exim[1]: authenticator failed for (x) [" + s + "]: 535",
		"Dec 05 20:51:43 auth: Info: pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser= rhost=" + s,
		"Dec 05 20:51:43 auth-worker(9): Info: pam(u," + s + ",<x>): pam_authenticate() failed: Authentication failure (password mismatch?)",
		"Dec 05 20:51:43 imap(u)<1><x>: Info: Disconnected (auth failed, 1 attempts): user=<u>, rip=" + s,
		"Dec 05 20:51:43 imap-login: Error: Disconnected (auth failed, 1 attempts): user=<u>, rip=" + s,
	} {
		if r := reg.DetectFrom(SourceDovecotFile, []byte(l)); r.Matched {
			t.Fatalf("scored from the Dovecot file: %q -> %+v", l, r)
		}
	}
}

// No Dovecot line can add more than 45 points (one temp ban), whatever N says.
func TestDovecotSummary_NeverAboveFortyFive(t *testing.T) {
	d := NewMailDetector()
	for _, n := range []string{"0", "1", "3", "4", "5", "6", "10", "65535", "99999999999"} {
		for _, src := range []Source{SourceJournal, SourceDovecotFile} {
			l := "dovecot: imap-login: Disconnected (auth failed, " + n + " attempts in 1 secs): user=<u>, rip=203.0.113.12, lip=192.0.2.1"
			if src == SourceDovecotFile {
				l = "Dec 05 20:51:43 imap-login: Info: Disconnected (auth failed, " + n + " attempts in 1 secs): user=<u>, rip=203.0.113.12, lip=192.0.2.1"
			}
			r := d.detectSource(src, []byte(l))
			if !r.Matched || r.Verdict.ScoreDelta < 9 || r.Verdict.ScoreDelta > 45 {
				t.Fatalf("N=%s %s: %+v", n, src, r)
			}
		}
	}
}
