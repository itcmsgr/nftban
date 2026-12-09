// =============================================================================
// NFTBan v1.240 - Dovecot count once across the PAM -> summary transition
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="detector_dovecot_count_once_transition_v1240_test"
// meta:type="test"
// meta:version="1.240.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.240 lane mail3 (owner option (b)). MailDetector.DovecotCountOnce: while Dovecot's settings cannot be read (DovecotScorePamNotSummary) the first confirmed summary switches scoring to the summary and reports it once; a summary adds 9 x (min(N,5) - c) (owner 2026-12-09; was 15 x (min(N,3) - c)) where c = the PAM-scored failures of the same IP not yet covered (at most N, consumed once); PAM lines that scored 0 are not remembered; an entry older than the TTL covers nothing; the map is bounded; SetDovecotScoring(PamNotSummary) keeps the summary once received, any readable decision clears it. In-memory unit test, documentation-range addresses (RFC 5737), no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/detector/mail.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package detector

import (
	"net/netip"
	"testing"
	"time"
)

func countOnce(t *testing.T, d *MailDetector, line string, now time.Time) (Verdict, bool) {
	t.Helper()
	r := d.detectSource(SourceJournal, []byte(line))
	if !r.Matched {
		t.Fatalf("not matched: %q", line)
	}
	return d.DovecotCountOnce(r.Verdict, now)
}

func TestDovecotCountOnce_TransitionSubtractsPamCounted(t *testing.T) {
	d := NewMailDetector()
	d.SetDovecotScoring(DovecotScorePamNotSummary)
	now := time.Unix(1796000000, 0)
	const ip = "198.51.100.10"
	if v, sw := countOnce(t, d, pamLine(ip), now); v.ScoreDelta != 9 || sw {
		t.Fatalf("PAM while unknown: %+v switched=%v, want +9 and no switch", v, sw)
	}
	v, sw := countOnce(t, d, summaryLine(ip, 5), now)
	if !sw || v.ScoreDelta != 36 || v.Attempts != 5 {
		t.Fatalf("first summary N=5 after 1 PAM: %+v switched=%v, want +36 (45-9) and switched", v, sw)
	}
	if d.DovecotScoringMode() != DovecotScoreSummary || !d.DovecotSummaryReceived() {
		t.Fatal("not switched to the summary")
	}
	// Reported once: the next summary is not a switch.
	if _, sw := countOnce(t, d, summaryLine("198.51.100.11", 1), now); sw {
		t.Fatal("second summary reported a switch again")
	}
	// After the switch a PAM line scores 0 and is not remembered.
	if v, _ := countOnce(t, d, pamLine(ip), now); v.ScoreDelta != 0 {
		t.Fatalf("PAM after the switch: +%d, want 0", v.ScoreDelta)
	}
	if v, _ := countOnce(t, d, summaryLine(ip, 1), now); v.ScoreDelta != 9 {
		t.Fatalf("summary after the switch: +%d, want 9", v.ScoreDelta)
	}
}

func TestDovecotCountOnce_ConsumedOnceAndCappedAtN(t *testing.T) {
	d := NewMailDetector()
	d.SetDovecotScoring(DovecotScorePamNotSummary)
	now := time.Unix(1796000000, 0)
	const ip = "198.51.100.12"
	for i := 0; i < 4; i++ { // 4 PAM failures on two open connections (3 + 1)
		countOnce(t, d, pamLine(ip), now)
	}
	if v, _ := countOnce(t, d, summaryLine(ip, 3), now); v.ScoreDelta != 0 {
		t.Fatalf("summary N=3 after 4 PAM: +%d, want 0", v.ScoreDelta)
	}
	if v, _ := countOnce(t, d, summaryLine(ip, 1), now); v.ScoreDelta != 0 {
		t.Fatalf("second connection's summary N=1, 1 PAM left: +%d, want 0", v.ScoreDelta)
	}
	if v, _ := countOnce(t, d, summaryLine(ip, 1), now); v.ScoreDelta != 9 {
		t.Fatalf("third summary, nothing left: +%d, want 9", v.ScoreDelta)
	}
}

func TestDovecotCountOnce_TTLAndBound(t *testing.T) {
	d := NewMailDetector()
	d.SetDovecotPamOnly(true) // PAM scores; a summary that still arrives subtracts it
	now := time.Unix(1796000000, 0)
	countOnce(t, d, pamLine("198.51.100.13"), now)
	if v, _ := countOnce(t, d, summaryLine("198.51.100.13", 1), now.Add(dovecotPamCountedTTL+time.Second)); v.ScoreDelta != 9 {
		t.Fatalf("expired PAM entry covered a summary: +%d, want 9", v.ScoreDelta)
	}
	for i := 0; i < dovecotPamCountedMax+10; i++ {
		a := netip.AddrFrom16([16]byte{0x20, 0x01, 0x0d, 0xb8, 13: byte(i >> 16), 14: byte(i >> 8), 15: byte(i)}) // 2001:db8::/32
		d.DovecotCountOnce(Verdict{IP: a, Reason: ReasonDovecotPamFail, ScoreDelta: scoreDovecotFailure, Service: "dovecot"}, now)
	}
	if n := len(d.pamCounted); n > dovecotPamCountedMax {
		t.Fatalf("pamCounted has %d entries, bound %d", n, dovecotPamCountedMax)
	}
	// Expired entries are dropped to make room.
	d.DovecotCountOnce(Verdict{IP: netip.MustParseAddr("198.51.100.14"), Reason: ReasonDovecotPamFail, ScoreDelta: scoreDovecotFailure, Service: "dovecot"}, now.Add(dovecotPamCountedTTL+time.Minute))
	if _, ok := d.pamCounted[netip.MustParseAddr("198.51.100.14")]; !ok || len(d.pamCounted) != 1 {
		t.Fatalf("expired entries not dropped when full: %d entries", len(d.pamCounted))
	}
}

func TestDovecotCountOnce_SetScoringKeepsReceivedSummary(t *testing.T) {
	d := NewMailDetector()
	d.SetDovecotScoring(DovecotScorePamNotSummary)
	countOnce(t, d, summaryLine("198.51.100.15", 1), time.Unix(1796000000, 0))
	d.SetDovecotScoring(DovecotScorePamNotSummary) // re-scan, doveconf still failing
	if d.DovecotScoringMode() != DovecotScoreSummary {
		t.Fatal("re-scan undid the received summary")
	}
	d.SetDovecotScoring(DovecotScoreSummary) // settings readable
	if d.DovecotSummaryReceived() {
		t.Fatal("readable settings did not clear summaryReceived")
	}
	d.SetDovecotScoring(DovecotScorePamNotSummary)
	if d.DovecotScoringMode() != DovecotScorePamNotSummary {
		t.Fatal("unreadable again: PAM must count until a new summary is received")
	}
}
