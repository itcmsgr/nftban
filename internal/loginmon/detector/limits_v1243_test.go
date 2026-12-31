// =============================================================================
// NFTBan v1.243 - LoginMon: how many wrong passwords lead to a ban
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_limits_v1243_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-31"
// meta:description="Owner decision 2026-12-31: customers who mistyped were banned. With the shipped limits this counts, per service, the wrong passwords up to the first ban, and that the settings file and the program have the same limits."
//
// meta:inventory.files="limits_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="etc/nftban/conf.d/login/scorer.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package detector

import (
	"fmt"
	"os"
	"strings"
	"testing"
)

// fixedLimits: the tests of the counting itself use 45/65/100, whatever the shipped limits are.
func fixedLimits() ScorerConfig {
	c := DefaultScorerConfig()
	c.ThresholdTempBan, c.ThresholdEscalate, c.ThresholdPermanent = 45, 65, 100
	return c
}

func TestLimits_WrongPasswordsUntilABan(t *testing.T) {
	const ip = "203.0.113.77"
	for _, c := range []struct {
		name string
		src  Source
		line string
		want int
	}{
		{"WordPress", SourceWebAccess, wpLine(ip, "/wp-login.php", 200), 6},
		{"HTTP basic auth", SourceWebAccess, apacheWrongPassFor(ip), 9},
		{"Plesk", SourcePleskPanel, "[2026-12-02 12:54:28.323] 1:2 ERR [panel] [Action Log] Failed login attempt with login 'x' from IP " + ip, 5},
		{"cPanel", SourceCPanelAccess, ip + " - - [09/Dec/2026:08:00:00 -0000] \"POST /login/?login_only=1 HTTP/1.1\" 401 0 \"-\" \"x\"", 5},
		{"Exim", SourceEximMainlog, "2026-12-31 10:00:00 dovecot_login authenticator failed for (x) [" + ip + "]: 535 Incorrect authentication data (set_id=x)", 8},
		{"SSH password lines", SourceJournal, "sshd[1]: Failed password for alice from " + ip + " port 22 ssh2", 7},
	} {
		s, n := NewScorerDefault(), 0
		for n < 30 {
			n++
			res := NewRegistry().DetectFrom(c.src, []byte(c.line))
			if !res.Matched {
				t.Fatalf("%s: the line is not a failed login: %+v", c.name, res)
			}
			if b := s.RecordVerdict(res.Verdict); b != nil {
				if b.Duration != s.config.TempBanDuration {
					t.Errorf("%s: the first ban lasts %s", c.name, b.Duration)
				}
				break
			}
		}
		if n != c.want {
			t.Errorf("%s: ban after %d wrong passwords, want %d", c.name, n, c.want)
		}
	}
}

func apacheWrongPassFor(ip string) string {
	return ip + ` - alice [09/Dec/2026:08:00:00 +0000] "GET /private/ HTTP/1.1" 401 381 "-" "x"`
}

func TestLimits_SettingsFileHasTheSame(t *testing.T) {
	b, err := os.ReadFile("../../../etc/nftban/conf.d/login/scorer.conf")
	if err != nil {
		t.Fatal(err)
	}
	c := DefaultScorerConfig()
	for k, v := range map[string]int{
		"THRESHOLD_TEMP_BAN": int(c.ThresholdTempBan), "THRESHOLD_ESCALATE": int(c.ThresholdEscalate), "THRESHOLD_PERMANENT": int(c.ThresholdPermanent),
		"WORDPRESS_WPLOGIN_SCORE": scoreWPLoginFail, "PLESK_LOGIN_SCORE": scorePanelFail, "CPANEL_LOGIN_SCORE": scorePanelFail, "DIRECTADMIN_LOGIN_SCORE": scorePanelFail,
	} {
		if l := fmt.Sprintf("\n%s=\"%d\"\n", k, v); !strings.Contains(string(b), l) {
			t.Errorf("scorer.conf does not contain %s", strings.TrimSpace(l))
		}
	}
}
