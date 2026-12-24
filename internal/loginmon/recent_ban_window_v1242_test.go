// =============================================================================
// NFTBan v1.242 - loginmon-recent-ban-window-v1242-test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon-recent-ban-window-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="CAND-LOGINMON-RECENT-BAN-WINDOW-NOT-PASSED. In-memory unit test, reserved documentation addresses, no traffic and no firewall change. The scorer built from the module configuration does not repeat a ban of the same strength inside the window, and a stronger ban (longer or permanent) is never held back."
// meta:inventory.files="internal/loginmon/module.go,internal/loginmon/detector/scorer.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package loginmon

import (
	"net/netip"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// bansOf feeds n equal failures in one moment and returns the bans the scorer asks for.
func bansOf(t *testing.T, addr string, reason uint16, service string, points int16, n int) []detector.BanAction {
	t.Helper()
	s := detector.NewScorer(New().buildScorerConfig())
	var out []detector.BanAction
	for i := 0; i < n; i++ {
		if a := s.RecordVerdict(detector.Verdict{IP: netip.MustParseAddr(addr), Reason: reason, ScoreDelta: points, Service: service}); a != nil {
			out = append(out, *a)
		}
	}
	return out
}

func TestRecentBanWindow_NoDuplicateBan(t *testing.T) {
	for _, addr := range []string{"192.0.2.10", "2001:db8::10"} {
		// 5 points each: 45..60 temporary (4 events), 65..95 escalated (7), 100..120 permanent (5).
		got := bansOf(t, addr, detector.ReasonSSHFailedPassword, "ssh", 5, 24)
		if len(got) != 3 {
			t.Fatalf("%s: %d bans for one burst, want 3 (temporary, escalated, permanent): %+v", addr, len(got), got)
		}
		if got[0].Duration <= 0 || got[1].Duration <= got[0].Duration || got[2].Duration != 0 {
			t.Errorf("%s: durations %s, %s, %s: each ban must be stronger than the one before (0 = permanent)",
				addr, got[0].Duration, got[1].Duration, got[2].Duration)
		}
	}
}

func TestRecentBanWindow_StrongerBanIsNotHeldBack(t *testing.T) {
	got := bansOf(t, "192.0.2.11", detector.ReasonSSHFailedPassword, "ssh", 50, 2)
	if len(got) != 2 || got[0].Duration == 0 || got[1].Duration != 0 {
		t.Fatalf("score 50 then 100 in one moment: want a temporary and then a permanent ban, got %+v", got)
	}
}

func TestRecentBanWindow_MailCapStays(t *testing.T) {
	got := bansOf(t, "192.0.2.12", detector.ReasonDovecotAuthFail, "dovecot", 50, 6)
	if len(got) != 2 || got[1].Duration != detector.MailAuthMaxBan {
		t.Fatalf("mail login failures only: want a temporary ban and one ban of %s, got %+v", detector.MailAuthMaxBan, got)
	}
	for _, a := range got {
		if a.Duration == 0 || a.Duration > 24*time.Hour {
			t.Errorf("mail login failures must not give a permanent ban: %+v", a)
		}
	}
}
