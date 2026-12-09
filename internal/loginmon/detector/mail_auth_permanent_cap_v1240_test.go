// =============================================================================
// NFTBan v1.240 - LoginMon: a score made only of mail login failures is capped at 24 h
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="detector_mail_auth_permanent_cap_v1240_test"
// meta:type="test"
// meta:version="1.240.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.240 owner GO 2026-12-09 (mail failures alone give a time-limited penalty). LoginMon's own permanent threshold (THRESHOLD_PERMANENT, default 100) made a permanent ban directly, outside the bans.log escalation that #1685 capped; a fast burst of mail login failures (about 7 at 15 points before the first ban takes effect) therefore still ended permanent. Pins: (1) a score of only mail-auth points (dovecot_auth_fail, postfix_sasl_fail, exim_auth_fail; dovecot_pam_fail when it scores) reaching the permanent threshold gives a MailAuthMaxBan (24 h) ban, not Duration 0; (2) one SSH point in the current score keeps the permanent ban (Duration 0); (3) SSH alone is unchanged (permanent); (4) the non-mail marker is cleared when a confirmed success clears the score and when decay brings the score to 0, so a later mail-only score is capped again; (5) the reason list is the one in IsMailAuthReason (Roundcube is not mail-auth). In-memory unit test with documentation-range addresses (RFC 5737), no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/detector/scorer.go"
// meta:inventory.binaries=""
// =============================================================================

package detector

import (
	"net/netip"
	"testing"
)

func capScorer() *Scorer {
	cfg := DefaultScorerConfig()
	cfg.RecentBanWindow = 0 // every threshold decision is evaluated (no ban-storm suppression)
	return NewScorer(cfg)
}

func TestMailAuthOnlyScoreAtPermanentThresholdIsCapped24h(t *testing.T) {
	for _, r := range []uint16{ReasonDovecotAuthFail, ReasonPostfixSASL, ReasonEximAuthFail, ReasonDovecotPamFail} {
		s := capScorer()
		ip := netip.MustParseAddr("192.0.2.10")
		a := s.RecordVerdict(Verdict{IP: ip, Reason: r, ScoreDelta: 105, Service: "mail"})
		if a == nil {
			t.Fatalf("%s: no ban at 105 points", ReasonName[r])
		}
		if a.Duration != MailAuthMaxBan {
			t.Fatalf("%s: mail-only score at the permanent threshold: duration %v, want %v (never permanent)", ReasonName[r], a.Duration, MailAuthMaxBan)
		}
		if got := s.stats.TotalPermanent.Load(); got != 0 {
			t.Fatalf("%s: TotalPermanent = %d, want 0", ReasonName[r], got)
		}
	}
}

func TestMixedScoreWithSSHPointsStaysPermanent(t *testing.T) {
	s := capScorer()
	ip := netip.MustParseAddr("192.0.2.11")
	if a := s.RecordVerdict(Verdict{IP: ip, Reason: ReasonSSHInvalidUser, ScoreDelta: 15, Service: "ssh"}); a != nil {
		t.Fatalf("unexpected ban at 15 points: %+v", a)
	}
	a := s.RecordVerdict(Verdict{IP: ip, Reason: ReasonDovecotAuthFail, ScoreDelta: 90, Service: "dovecot"})
	if a == nil || a.Duration != 0 {
		t.Fatalf("score with SSH points at 105: want permanent (Duration 0), got %+v", a)
	}
}

func TestSSHOnlyPermanentUnchanged(t *testing.T) {
	s := capScorer()
	ip := netip.MustParseAddr("192.0.2.12")
	a := s.RecordVerdict(Verdict{IP: ip, Reason: ReasonSSHInvalidUser, ScoreDelta: 105, Service: "ssh"})
	if a == nil || a.Duration != 0 {
		t.Fatalf("SSH-only score at 105: want permanent (Duration 0), got %+v", a)
	}
}

func TestNonMailMarkerClearedWhenScoreReturnsToZero(t *testing.T) {
	// cleared by a confirmed success
	s := capScorer()
	ip := netip.MustParseAddr("192.0.2.13")
	s.RecordVerdict(Verdict{IP: ip, Reason: ReasonSSHInvalidUser, ScoreDelta: 15, Service: "ssh"})
	if !s.RecordSuccess(Verdict{IP: ip}) {
		t.Fatal("success did not clear the score")
	}
	a := s.RecordVerdict(Verdict{IP: ip, Reason: ReasonDovecotAuthFail, ScoreDelta: 105, Service: "dovecot"})
	if a == nil || a.Duration != MailAuthMaxBan {
		t.Fatalf("after a success reset, a mail-only score must be capped: got %+v", a)
	}

	// cleared by decay to 0
	s2 := capScorer()
	ip2 := netip.MustParseAddr("192.0.2.14")
	s2.RecordVerdict(Verdict{IP: ip2, Reason: ReasonSSHInvalidUser, ScoreDelta: 15, Service: "ssh"})
	for i := 0; i < 10; i++ {
		s2.DecayScores()
	}
	if st, _ := s2.GetIPState(ip2); st.Score != 0 || st.NonMailAuthPoints {
		t.Fatalf("decay to 0 must clear the non-mail marker: %+v", st)
	}
	a = s2.RecordVerdict(Verdict{IP: ip2, Reason: ReasonDovecotAuthFail, ScoreDelta: 105, Service: "dovecot"})
	if a == nil || a.Duration != MailAuthMaxBan {
		t.Fatalf("after decay to 0, a mail-only score must be capped: got %+v", a)
	}
}

func TestMailAuthReasonListIsTheMailDetectors(t *testing.T) {
	for _, r := range []uint16{ReasonDovecotAuthFail, ReasonDovecotPamFail, ReasonPostfixSASL, ReasonEximAuthFail} {
		if !IsMailAuthReason(r) {
			t.Fatalf("%s must be mail-auth", ReasonName[r])
		}
	}
	for _, r := range []uint16{ReasonSSHInvalidUser, ReasonRoundcubeAuthFail} {
		if IsMailAuthReason(r) {
			t.Fatalf("%s must NOT be mail-auth", ReasonName[r])
		}
	}
	if len(MailAuthReasonCodes()) != 4 {
		t.Fatalf("mail-auth reason codes = %d, want 4", len(MailAuthReasonCodes()))
	}
}
