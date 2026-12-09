// =============================================================================
// NFTBan v1.240 - Dovecot settings unreadable: the first received summary decides
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_dovecot_summary_transition_v1240_test"
// meta:type="test"
// meta:version="1.240.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.240 lane mail3 (owner option (b), design V1240_MAIL_COVERAGE_DESIGN §7). doveconf fails (config_unreadable): PAM dovecot:auth scores 9 per failure (owner 2026-12-09: mail logins get 5 attempts before the first ban; was 15) until a REAL Dovecot failure summary with journald-confirmed provenance and a valid peer is received; from that line on the summary scores and PAM = 0. Drives the REAL scanMailSources / processJournalEntry / Status with doveconf replaced by an in-memory stub. Acceptance cases from score 0, default thresholds: (1) PAM user (PAM line + summary per failure): 5 connections x 1 = 9 / 18 / 27 / 36 no ban / 45 ban, 1 connection x 5 = ban at 45, the FIRST summary adds 0 because PAM already counted the same attempt; (2) passwd-file user (summary only, no PAM line): 5 connections x 1 = 9 / 18 / 27 / 36 no ban / 45 ban, 1 connection x 5 = 45 ban (x 3 = 27, no ban), the FIRST summary counts. Also: an attempt PAM counted is subtracted once (another IP's open connection at the transition, N larger than the PAM count); a summary whose trusted fields do not confirm Dovecot never switches; the re-scan with doveconf still failing keeps the summary, readable settings decide again; Status reports summary_received. In-memory unit test, documentation-range addresses (RFC 5737), no traffic, no firewall change: the ban is the module's EventBan on an in-process bus."
// meta:inventory.files="internal/loginmon/module.go,internal/loginmon/mailsources.go,internal/loginmon/detector/mail.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"errors"
	"net/netip"
	"strconv"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// unreadableModule: Dovecot runs, doveconf fails (as on the RC VMs: killed by the timeout).
func unreadableModule(t *testing.T) (*Module, *banLog, *mailStub) {
	t.Helper()
	st := installMailStub(t)
	st.set(func(s *mailStub) {
		s.units["dovecot"] = MailRunning
		s.cfgErr = &doveconfError{kind: doveconfFailTimeout, err: errors.New("doveconf -h log_path: signal: killed")}
	})
	m, bl := attrModule(t)
	m.scanMailSources(cancelledCtx())
	if got := m.registry.DovecotScoringMode(); got != detector.DovecotScorePamNotSummary {
		t.Fatalf("doveconf failing: scoring %d, want DovecotScorePamNotSummary", got)
	}
	return m, bl, st
}

// EL9 journal shapes (evidence_mail2): PAM from the auth worker, summary from Dovecot's log
// process; trusted fields as journald adds them.
var trustDovecotAuth = map[string]string{"_UID": "0", "_EXE": "/usr/libexec/dovecot/auth", "_SYSTEMD_UNIT": "dovecot.service"}

func pamEntry(t *testing.T, ip string) string {
	return jentry(t, "auth", "pam_unix(dovecot:auth): authentication failure; logname= uid=0 euid=0 tty=dovecot ruser=u1 rhost="+ip+"  user=u1", trustDovecotAuth)
}

func summaryEntry(t *testing.T, ip string, n int, trusted map[string]string) string {
	return jentry(t, "dovecot", "imap-login: Disconnected: Aborted login by logging out (auth failed, "+strconv.Itoa(n)+" attempts in 3 secs): user=<u1>, rip="+ip+", lip=192.0.2.1, session=<x>", trusted)
}

func scoreOf(m *Module, ip string) int32 {
	s, _ := m.scorer.GetIPState(netip.MustParseAddr(ip))
	return s.Score
}

func noBanYet(t *testing.T, bl *banLog, ip, when string) {
	t.Helper()
	time.Sleep(20 * time.Millisecond)
	if bl.count(ip) != 0 {
		t.Fatalf("%s: %s banned", when, ip)
	}
}

func statusSummaryReceived(t *testing.T, m *Module) bool {
	t.Helper()
	ms, ok := m.Status().Extra["mail_sources"].(map[string]MailSource)
	if !ok {
		t.Fatalf("status has no mail_sources")
	}
	return ms["dovecot"].SummaryReceived
}

// Acceptance case 1, PAM user, 5 connections x 1 wrong password. Connection 1 is the
// transition: PAM +9, then the FIRST summary of the same attempt adds 0.
func TestDovecotTransition_PamUser_FiveConnections(t *testing.T) {
	m, bl, _ := unreadableModule(t)
	const ip = "203.0.113.61"
	if statusSummaryReceived(t, m) {
		t.Fatal("summary_received before any summary")
	}
	feedJournal(m, pamEntry(t, ip))
	if scoreOf(m, ip) != 9 {
		t.Fatalf("PAM before the transition: score %d, want 9", scoreOf(m, ip))
	}
	feedJournal(m, summaryEntry(t, ip, 1, trustDovecot))
	if scoreOf(m, ip) != 9 {
		t.Fatalf("first summary of an attempt PAM already counted: score %d, want 9 (counted twice)", scoreOf(m, ip))
	}
	if m.registry.DovecotScoringMode() != detector.DovecotScoreSummary || !statusSummaryReceived(t, m) {
		t.Fatalf("first verified summary did not switch scoring to the summary")
	}
	noBanYet(t, bl, ip, "1 failure")
	for i, want := range []int32{18, 27, 36} {
		feedJournal(m, pamEntry(t, ip))
		feedJournal(m, summaryEntry(t, ip, 1, trustDovecot))
		if scoreOf(m, ip) != want {
			t.Fatalf("%d failures: score %d, want %d", i+2, scoreOf(m, ip), want)
		}
		noBanYet(t, bl, ip, strconv.Itoa(i+2)+" failures")
	}
	feedJournal(m, pamEntry(t, ip))
	feedJournal(m, summaryEntry(t, ip, 1, trustDovecot))
	if scoreOf(m, ip) != 45 || waitBan(bl, ip, 2*time.Second) != 1 {
		t.Fatalf("5 failures: score %d bans %d, want 45 and one ban", scoreOf(m, ip), bl.count(ip))
	}
}

// Acceptance case 1, PAM user, 1 connection x 5: PAM counts all five (ban at the 5th PAM
// line); the first summary (N=5) of those same attempts adds 0.
func TestDovecotTransition_PamUser_OneConnectionFiveAttempts(t *testing.T) {
	m, bl, _ := unreadableModule(t)
	const ip = "203.0.113.62"
	for i, want := range []int32{9, 18, 27, 36, 45} {
		feedJournal(m, pamEntry(t, ip))
		if scoreOf(m, ip) != want {
			t.Fatalf("PAM failure %d: score %d, want %d", i+1, scoreOf(m, ip), want)
		}
		if i < 4 {
			noBanYet(t, bl, ip, "PAM failure "+strconv.Itoa(i+1))
		}
	}
	if waitBan(bl, ip, 2*time.Second) != 1 {
		t.Fatalf("5 PAM failures did not ban exactly once")
	}
	feedJournal(m, summaryEntry(t, ip, 5, trustDovecot))
	if scoreOf(m, ip) != 45 {
		t.Fatalf("first summary (N=5) after 5 PAM-counted failures: score %d, want 45", scoreOf(m, ip))
	}
	time.Sleep(20 * time.Millisecond)
	if bl.count(ip) != 1 || !statusSummaryReceived(t, m) {
		t.Fatalf("bans %d (want 1), summary_received %v", bl.count(ip), statusSummaryReceived(t, m))
	}
}

// Acceptance case 2, passwd-file user (no PAM line), 5 connections x 1: the FIRST summary
// is the transition and counts.
func TestDovecotTransition_PasswdFileUser_FiveConnections(t *testing.T) {
	m, bl, _ := unreadableModule(t)
	const ip = "203.0.113.63"
	for i, want := range []int32{9, 18, 27, 36, 45} {
		feedJournal(m, summaryEntry(t, ip, 1, trustDovecot))
		if scoreOf(m, ip) != want {
			t.Fatalf("connection %d: score %d, want %d", i+1, scoreOf(m, ip), want)
		}
		if i < 4 {
			noBanYet(t, bl, ip, "connection "+strconv.Itoa(i+1))
		}
	}
	if waitBan(bl, ip, 2*time.Second) != 1 {
		t.Fatalf("5 failures did not ban exactly once")
	}
}

// Acceptance case 2, passwd-file user, 1 connection x 5: the first summary (N=5) = 45, ban.
// 1 connection x 3 (another IP, after the transition) = 27, no ban.
func TestDovecotTransition_PasswdFileUser_OneConnectionFiveAttempts(t *testing.T) {
	m, bl, _ := unreadableModule(t)
	const ip, ip3 = "203.0.113.64", "203.0.113.70"
	feedJournal(m, summaryEntry(t, ip, 5, trustDovecot))
	if scoreOf(m, ip) != 45 || waitBan(bl, ip, 2*time.Second) != 1 {
		t.Fatalf("score %d bans %d, want 45 and one ban", scoreOf(m, ip), bl.count(ip))
	}
	feedJournal(m, summaryEntry(t, ip3, 3, trustDovecot))
	if scoreOf(m, ip3) != 27 {
		t.Fatalf("1 connection x 3: score %d, want 27", scoreOf(m, ip3))
	}
	noBanYet(t, bl, ip3, "1 connection x 3")
}

// At the transition another IP has an open connection whose failure PAM already counted:
// its later summary must not count it again. A summary with N larger than the PAM count
// adds only the failures PAM did not log (passdb pam + passwd-file host).
func TestDovecotTransition_OtherOpenConnectionCountedOnce(t *testing.T) {
	m, _, _ := unreadableModule(t)
	const a, b, c = "203.0.113.65", "203.0.113.66", "203.0.113.67"
	feedJournal(m, pamEntry(t, a))
	feedJournal(m, pamEntry(t, b))
	feedJournal(m, pamEntry(t, c))
	feedJournal(m, summaryEntry(t, a, 1, trustDovecot)) // transition
	feedJournal(m, summaryEntry(t, b, 1, trustDovecot))
	feedJournal(m, summaryEntry(t, c, 2, trustDovecot)) // 1 attempt PAM logged + 1 it did not
	if scoreOf(m, a) != 9 || scoreOf(m, b) != 9 || scoreOf(m, c) != 18 {
		t.Fatalf("scores a=%d b=%d c=%d, want 9/9/18", scoreOf(m, a), scoreOf(m, b), scoreOf(m, c))
	}
	// The PAM failure is consumed once: the next connection of b counts normally.
	feedJournal(m, pamEntry(t, b)) // 0 points now
	feedJournal(m, summaryEntry(t, b, 1, trustDovecot))
	if scoreOf(m, b) != 18 {
		t.Fatalf("b after the transition: score %d, want 18", scoreOf(m, b))
	}
}

// A summary whose trusted fields do not attribute it to Dovecot (a local user's process
// writing SYSLOG_IDENTIFIER=dovecot) never scores and never switches the source.
func TestDovecotTransition_UnconfirmedProvenanceDoesNotSwitch(t *testing.T) {
	m, _, _ := unreadableModule(t)
	const ip = "203.0.113.68"
	forged := map[string]string{"_UID": "1000", "_EXE": "/home/u/bin/dovecot", "_SYSTEMD_UNIT": "user@1000.service"}
	feedJournal(m, summaryEntry(t, ip, 3, forged))
	if scoreOf(m, ip) != 0 || m.registry.DovecotScoringMode() != detector.DovecotScorePamNotSummary || statusSummaryReceived(t, m) {
		t.Fatalf("forged summary: score %d, mode %d, summary_received %v; want 0, PamNotSummary, false",
			scoreOf(m, ip), m.registry.DovecotScoringMode(), statusSummaryReceived(t, m))
	}
	feedJournal(m, pamEntry(t, ip))
	if scoreOf(m, ip) != 9 {
		t.Fatalf("PAM after a forged summary: score %d, want 9", scoreOf(m, ip))
	}
}

// The minute re-scan with doveconf still failing keeps the received summary as the source;
// readable settings decide again (and a later failure starts from PAM again).
func TestDovecotTransition_RescanKeepsSummaryUntilSettingsReadable(t *testing.T) {
	m, _, st := unreadableModule(t)
	feedJournal(m, summaryEntry(t, "203.0.113.69", 1, trustDovecot))
	m.scanMailSources(cancelledCtx())
	if m.registry.DovecotScoringMode() != detector.DovecotScoreSummary || !statusSummaryReceived(t, m) {
		t.Fatal("re-scan with doveconf still failing undid the received summary")
	}
	st.set(func(s *mailStub) {
		s.cfgErr = nil
		s.cfg = dovecotLogConfig{LogPath: "/dev/stderr", SyslogFacility: "mail"}
	})
	m.scanMailSources(cancelledCtx())
	if m.registry.DovecotScoringMode() != detector.DovecotScorePamOnly || m.registry.DovecotSummaryReceived() {
		t.Fatal("readable settings did not decide")
	}
	st.set(func(s *mailStub) { s.cfgErr = errors.New("doveconf -h log_path: exit status 89") })
	m.scanMailSources(cancelledCtx())
	if m.registry.DovecotScoringMode() != detector.DovecotScorePamNotSummary {
		t.Fatal("settings unreadable again: PAM must count until a summary is received again")
	}
}
