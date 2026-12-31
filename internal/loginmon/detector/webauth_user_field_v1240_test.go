// =============================================================================
// NFTBan v1.240 - WebAuth: a 401 scores only when the access log names the user tried
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="webauth_user_field_v1240_test"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-09"
// meta:description="BUG-LOGINMON-HTTP401-CHALLENGE-SCORED (owner spec 2026-12-08). Before v1.240 every HTTP 401 scored 8, so six normal Basic-auth logins (challenge 401, then 200) banned a legitimate client. The lines below are the lines Apache httpd 2.4 (Rocky 9/10, Ubuntu 24.04) and nginx wrote in the lab on 2026-12-08/09, nginx 1.20/1.24 (client IPs replaced by documentation addresses, nothing else changed): the challenge 401 has user '-', a wrong password logs the user tried. Asserts: challenge '-' = no verdict (0 points); wrong password with the user logged = +8 once; unknown format / ambiguous user field = 0; six challenge->success cycles = score 0, no ban; a cPanel /login/ 401 and a Roundcube form 401 are counted once (their own detector), never also by WebAuth. In-memory unit test, reserved documentation IPs, no traffic and no firewall change."
//
// meta:inventory.files="webauth_user_field_v1240_test.go"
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
)

// Real lines from the lab (IP replaced). Apache httpd 2.4.62 (Rocky 9, combined format),
// curl without credentials, then with the right password, then with a wrong one.
const (
	apacheChallenge = `203.0.113.10 - - [08/Dec/2026:19:24:40 +0000] "GET /protected/ HTTP/1.1" 401 381 "-" "curl/7.76.1"`
	apacheSuccess   = `203.0.113.10 - c8dvweb [08/Dec/2026:19:24:41 +0000] "GET /protected/ HTTP/1.1" 200 28 "-" "curl/7.76.1"`
	apacheWrongPass = `203.0.113.11 - c8dvweb [08/Dec/2026:19:26:38 +0000] "GET /protected/ HTTP/1.1" 401 381 "-" "curl/7.76.1"`
	// nginx 1.20 (Rocky 9) "main" format (combined + "$http_x_forwarded_for"), auth_basic.
	nginxChallenge = `198.51.100.20 - - [09/Dec/2026:06:25:39 +0000] "GET /protected/ HTTP/1.1" 401 179 "-" "curl/7.76.1" "-"`
	nginxSuccess   = `198.51.100.20 - c8h4web [09/Dec/2026:06:25:39 +0000] "GET /protected/ HTTP/1.1" 200 28 "-" "curl/7.76.1" "-"`
	nginxWrongPass = `198.51.100.21 - c8h4web [09/Dec/2026:06:25:39 +0000] "GET /protected/ HTTP/1.1" 401 179 "-" "curl/7.76.1" "-"`
	// nginx 1.24 (Ubuntu 24.04) combined; unknown user (not in the htpasswd file) is logged too.
	nginxU24Challenge = `198.51.100.22 - - [09/Dec/2026:06:25:41 +0000] "GET /protected/ HTTP/1.1" 401 188 "-" "curl/7.76.1"`
	nginxU24Unknown   = `198.51.100.23 - nosuchuser [09/Dec/2026:06:25:41 +0000] "GET /protected/ HTTP/1.1" 401 188 "-" "curl/7.76.1"`
	// Apache 2.4.58 (Ubuntu 24.04) combined.
	apacheU24Challenge = `192.0.2.30 - - [09/Dec/2026:06:25:41 +0000] "GET /protected/ HTTP/1.1" 401 661 "-" "curl/7.76.1"`
	apacheU24WrongPass = `192.0.2.31 - c8h4web [09/Dec/2026:06:25:41 +0000] "GET /protected/ HTTP/1.1" 401 661 "-" "curl/7.76.1"`
)

func TestWebAuth401_UserField(t *testing.T) {
	d := NewWebAuthDetector()
	cases := []struct {
		name  string
		line  string
		want  bool
		score int16
		ip    string
	}{
		{"apache challenge '-' = 0", apacheChallenge, false, 0, ""},
		{"apache right password 200 = no failure", apacheSuccess, false, 0, ""},
		{"apache wrong password, user logged = +8", apacheWrongPass, true, scoreHTTP401, "203.0.113.11"},
		{"nginx challenge '-' = 0", nginxChallenge, false, 0, ""},
		{"nginx right password 200 = no failure", nginxSuccess, false, 0, ""},
		{"nginx wrong password, user logged = +8", nginxWrongPass, true, scoreHTTP401, "198.51.100.21"},
		{"nginx (ubuntu) challenge '-' = 0", nginxU24Challenge, false, 0, ""},
		{"nginx (ubuntu) unknown user logged = +8", nginxU24Unknown, true, scoreHTTP401, "198.51.100.23"},
		{"apache (ubuntu) challenge '-' = 0", apacheU24Challenge, false, 0, ""},
		{"apache (ubuntu) wrong password = +8", apacheU24WrongPass, true, scoreHTTP401, "192.0.2.31"},
		{"IPv6 wrong password, user logged = +8", `2001:db8::5 - alice [09/Dec/2026:08:10:05 +0000] "GET /p/ HTTP/1.1" 401 10 "-" "x"`, true, scoreHTTP401, "2001:db8::5"},
		{"REST 401 without a user = 0", `203.0.113.3 - - [13/Jun/2026:07:48:37 +0000] "GET /wp-json/wp/v2/users/me HTTP/2" 401 262 "-" "Chrome/133.0.0.0"`, false, 0, ""},
		// unknown / ambiguous formats: never +8
		{"vhost_combined (host:port first) = 0", `www.example.com:80 203.0.113.12 - bob [09/Dec/2026:08:00:00 +0000] "GET /p/ HTTP/1.1" 401 10 "-" "x"`, false, 0, ""},
		{"extra field before the date = 0", `203.0.113.12 - bob extra [09/Dec/2026:08:00:00 +0000] "GET /p/ HTTP/1.1" 401 10 "-" "x"`, false, 0, ""},
		{"user with a space (field count off) = 0", `203.0.113.12 - bob smith [09/Dec/2026:08:00:00 +0000] "GET /p/ HTTP/1.1" 401 10 "-" "x"`, false, 0, ""},
		{"user with an escaped quote = 0", `203.0.113.12 - b\"ob [09/Dec/2026:08:00:00 +0000] "GET /p/ HTTP/1.1" 401 10 "-" "x"`, false, 0, ""},
		{"no date field = 0", `203.0.113.12 - bob "GET /p/ HTTP/1.1" 401 10 "-" "x"`, false, 0, ""},
		{"empty user field (double space) = 0", `203.0.113.12 -  [09/Dec/2026:08:00:00 +0000] "GET /p/ HTTP/1.1" 401 10 "-" "x"`, false, 0, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			v, ok := d.Detect([]byte(c.line))
			if ok != c.want {
				t.Fatalf("match=%v want %v (%q)", ok, c.want, c.line)
			}
			if !c.want {
				return
			}
			if v.ScoreDelta != c.score || v.Reason != ReasonGenericAuthFail || v.Service != "http-auth" {
				t.Errorf("verdict=%+v want +%d generic_auth_fail http-auth", v, c.score)
			}
			if v.IP != netip.MustParseAddr(c.ip) {
				t.Errorf("ip=%v want %s", v.IP, c.ip)
			}
		})
	}
}

// Six normal logins (challenge 401 then 200) within a minute: score stays 0, no ban.
// One wrong password: +8 once, to the right IP. Through the daemon's path (DetectFrom + Scorer).
func TestWebAuth401_NormalLoginsNeverBan(t *testing.T) {
	r := NewRegistry()
	s := NewScorerDefault()
	feed := func(line string) *BanAction {
		res := r.DetectFrom(SourceWebAccess, []byte(line))
		if !res.Matched {
			return nil
		}
		if res.Verdict.Success {
			s.RecordSuccess(res.Verdict)
			return nil
		}
		return s.RecordVerdict(res.Verdict)
	}
	for i := 0; i < 6; i++ {
		for _, l := range []string{apacheChallenge, apacheSuccess, nginxChallenge, nginxSuccess} {
			if b := feed(l); b != nil {
				t.Fatalf("cycle %d: ban %+v from a normal login", i, b)
			}
		}
	}
	for _, ip := range []string{"203.0.113.10", "198.51.100.20"} {
		if st, ok := s.GetIPState(netip.MustParseAddr(ip)); ok && st.Score != 0 {
			t.Errorf("%s score=%d after 6 normal logins, want 0", ip, st.Score)
		}
	}
	if got := s.GetStats().TotalDetections; got != 0 {
		t.Errorf("TotalDetections=%d after normal logins, want 0", got)
	}

	if b := feed(apacheWrongPass); b != nil {
		t.Fatalf("one wrong password banned: %+v", b)
	}
	st, ok := s.GetIPState(netip.MustParseAddr("203.0.113.11"))
	if !ok || st.Score != scoreHTTP401 || st.Detections != 1 {
		t.Fatalf("wrong password: state=%+v ok=%v, want score %d, 1 detection", st, ok, scoreHTTP401)
	}
	// Continue to the threshold: 9 × 8 = 72 ≥ 70 → ban on the 9th wrong password, same IP.
	var ban *BanAction
	n := 1
	for ban == nil && n < 20 {
		ban = feed(apacheWrongPass)
		n++
	}
	if ban == nil || ban.IP != netip.MustParseAddr("203.0.113.11") || n != 9 {
		t.Fatalf("ban=%+v after %d wrong passwords, want a ban of 203.0.113.11 at the 9th", ban, n)
	}
}

// Each attempt counts once: a cPanel /login/ 401 (even with a user in the field) is the panel
// detector's and never also WebAuth's; a Roundcube form login answered 401 has no
// Basic-auth user ('-') so the web access log adds nothing next to the Roundcube detector.
func TestWebAuth401_CountedOnceWithPanel(t *testing.T) {
	r := NewRegistry()
	for _, l := range []string{
		`203.0.113.20 - - [09/Dec/2026:08:00:00 -0000] "POST /login/?login_only=1 HTTP/1.1" 401 0 "-" "x"`,
		`203.0.113.20 - someuser [09/Dec/2026:08:00:00 -0000] "POST /login/?login_only=1 HTTP/1.1" 401 0 "-" "x"`,
	} {
		res := r.DetectFrom(SourceCPanelAccess, []byte(l))
		if !res.Matched || res.Verdict.Reason != ReasonCPanelLogin || res.Verdict.ScoreDelta != scorePanelFail {
			t.Errorf("cPanel /login/ 401: %+v, want one cpanel verdict (+%d)", res, scorePanelFail)
		}
		if v, ok := NewWebAuthDetector().Detect([]byte(l)); ok {
			t.Errorf("WebAuth also matched the cPanel login line: %+v", v)
		}
	}
	rc := `203.0.113.21 - - [09/Dec/2026:08:00:00 +0000] "POST /roundcube/?_task=login HTTP/1.1" 401 5000 "-" "Mozilla/5.0"`
	if res := r.DetectFrom(SourceWebAccess, []byte(rc)); res.Matched {
		t.Errorf("Roundcube form 401 scored on the web access log too: %+v", res)
	}
}
