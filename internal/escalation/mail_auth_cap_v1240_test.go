// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="escalation_mail_auth_cap_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. v1.240 mail-auth cap (owner GO 2026-12-08, LAB_mail_401): which bans.log rows are mail-auth (LoginMon source login + dovecot_auth_fail/dovecot_pam_fail/postfix_sasl_fail/exim_auth_fail, or the 24 h row); MailAuthBanHistory counts DISTINCT enforcements (a re-ban of an IP still banned is not new; the 24 h row is not counted; an UNBANNED row ends the ban in force); 19 distinct → no 24 h ban, 20 → 24 h ban, not again while it is in force; CountRecentBans skips every mail-auth row (19 mail-auth + 1 SSH = 1; SSH-only still reaches the default 10). bans.log fixtures live in a temp dir."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package escalation

import (
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// banRow is one BLC-1 bans.log line (DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS).
func banRow(ts time.Time, source, ip, status, reason, id string, timeout int, class string) string {
	return fmt.Sprintf("%s|%s|%s|%s|UNK|%s|%s|%s|%d|%s\n",
		ts.Format("2006-01-02"), ts.Format("15:04:05"), source, ip, status, reason, id, timeout, class)
}

func writeBanLog(t *testing.T, rows ...string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "bans.log")
	if err := os.WriteFile(path, []byte(strings.Join(rows, "")), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// mailBans returns n distinct 900 s Dovecot bans of ip, 16 min apart (each starts after the
// previous expired, as in LAB_mail_401), the newest one minute before now.
func mailBans(now time.Time, ip string, n int) []string {
	var rows []string
	for i := n; i >= 1; i-- {
		ts := now.Add(-time.Minute - time.Duration(i-1)*16*time.Minute)
		rows = append(rows, banRow(ts, "login", ip, "BANNED", "dovecot_auth_fail", fmt.Sprintf("m%d", i), 900, "temp"))
	}
	return rows
}

func TestIsMailAuthBan_Reasons_V1240(t *testing.T) {
	want := []string{"dovecot_auth_fail", "dovecot_pam_fail", "exim_auth_fail", "postfix_sasl_fail"}
	if got := MailAuthReasons(); !reflect.DeepEqual(got, want) {
		t.Fatalf("MailAuthReasons = %v, want %v", got, want)
	}
	for _, r := range want {
		if !IsMailAuthBan("login", r) {
			t.Errorf("IsMailAuthBan(login, %s) = false, want true", r)
		}
	}
	if !IsMailAuthBan("login", MailAuthEscalationReason(20)) {
		t.Errorf("the 24 h ban row must be a mail-auth row")
	}
	for _, c := range [][2]string{
		{"login", "ssh_failed_password"}, {"login", "ssh_invalid_user"}, {"login", "roundcube_auth_fail"},
		{"login", "ftp_auth_fail"}, {"login", "exim_auth_fail_subnet"},
		{"manual", "dovecot_auth_fail"}, {"persistent", "dovecot_auth_fail"}, {"portscan", "exim_auth_fail"},
	} {
		if IsMailAuthBan(c[0], c[1]) {
			t.Errorf("IsMailAuthBan(%s, %s) = true, want false", c[0], c[1])
		}
	}
	r := MailAuthEscalationReason(20)
	if !strings.Contains(r, "24h ban") || !strings.Contains(r, "all ports") || strings.Contains(r, "|") {
		t.Errorf("reason %q must say 24h ban and all ports, and hold no '|'", r)
	}
}

// Each real enforcement counts once: a row written while the IP is still banned (a re-ban,
// e.g. the v1.239.3 PAM line + Dovecot summary 180 s later) is not a new enforcement.
func TestMailAuthBanHistory_CountsDistinctEnforcementsOnce_V1240(t *testing.T) {
	const ip = "192.0.2.10"
	now := time.Now()
	t0 := now.Add(-2 * time.Hour)
	path := writeBanLog(t,
		banRow(t0, "login", ip, "BANNED", "dovecot_pam_fail", "a1", 900, "temp"),
		banRow(t0.Add(180*time.Second), "login", ip, "BANNED", "dovecot_auth_fail", "a2", 900, "temp"), // re-ban
		banRow(t0.Add(16*time.Minute+180*time.Second), "login", ip, "BANNED", "dovecot_pam_fail", "a3", 900, "temp"),
		banRow(t0.Add(16*time.Minute+360*time.Second), "login", ip, "BANNED", "dovecot_auth_fail", "a4", 900, "escalated"), // re-ban
		banRow(t0.Add(40*time.Minute), "login", ip, "BANNED", "exim_auth_fail", "a5", 900, "temp"),
		banRow(t0.Add(41*time.Minute), "login", "192.0.2.100", "BANNED", "dovecot_auth_fail", "x1", 900, "temp"), // other IP
		banRow(t0.Add(42*time.Minute), "login", ip, "BANNED", "ssh_failed_password", "s1", 900, "temp"),          // not mail
	)
	h, err := MailAuthBanHistory(path, ip, MailAuthEscalationPeriod, now)
	if err != nil {
		t.Fatal(err)
	}
	if h.Distinct != 3 {
		t.Fatalf("Distinct = %d, want 3 (5 mail-auth rows, 2 of them re-bans of an IP still banned)", h.Distinct)
	}

	// An identical bans.log line in the live log and a rotated copy is one event (mergeMax).
	if err := os.WriteFile(path+".1", []byte(banRow(t0, "login", ip, "BANNED", "dovecot_pam_fail", "a1", 900, "temp")), 0o600); err != nil {
		t.Fatal(err)
	}
	if h, _ := MailAuthBanHistory(path, ip, MailAuthEscalationPeriod, now); h.Distinct != 3 {
		t.Fatalf("Distinct with a rotated duplicate = %d, want 3", h.Distinct)
	}
}

func TestMailAuth_19NoEscalation_20Escalates_V1240(t *testing.T) {
	const ip = "198.51.100.20"
	now := time.Now()

	h, err := MailAuthBanHistory(writeBanLog(t, mailBans(now, ip, 19)...), ip, MailAuthEscalationPeriod, now)
	if err != nil {
		t.Fatal(err)
	}
	if h.Distinct != 19 || MailAuthShouldEscalate(h, now) {
		t.Fatalf("19 mail-auth bans: Distinct=%d escalate=%v, want 19/false", h.Distinct, MailAuthShouldEscalate(h, now))
	}

	rows := mailBans(now, ip, 20)
	h, err = MailAuthBanHistory(writeBanLog(t, rows...), ip, MailAuthEscalationPeriod, now)
	if err != nil {
		t.Fatal(err)
	}
	if h.Distinct != 20 || !MailAuthShouldEscalate(h, now) {
		t.Fatalf("20 mail-auth bans: Distinct=%d escalate=%v, want 20/true", h.Distinct, MailAuthShouldEscalate(h, now))
	}

	// The 24 h ban written right after the 20th: not counted, and no second 24 h ban while it is in force.
	escAt := now.Add(-time.Minute)
	rows = append(rows, banRow(escAt, "login", ip, "BANNED", MailAuthEscalationReason(20), "e1", 86400, "escalated"))
	h, err = MailAuthBanHistory(writeBanLog(t, rows...), ip, MailAuthEscalationPeriod, now)
	if err != nil {
		t.Fatal(err)
	}
	if h.Distinct != 20 {
		t.Fatalf("Distinct with the 24 h row = %d, want 20 (the 24 h row is not a mail-auth temp ban)", h.Distinct)
	}
	if want := escAt.Add(MailAuthEscalationBan).Truncate(time.Second); !h.EscalatedUntil.Equal(want) {
		t.Fatalf("EscalatedUntil = %v, want %v", h.EscalatedUntil, want)
	}
	if MailAuthShouldEscalate(h, now) {
		t.Fatalf("a second 24 h ban while the first is in force")
	}

	// After the 24 h ban expired the window starts empty again: the old bans are older than 24 h.
	later := escAt.Add(MailAuthEscalationBan + time.Minute)
	h, err = MailAuthBanHistory(writeBanLog(t, rows...), ip, MailAuthEscalationPeriod, later)
	if err != nil {
		t.Fatal(err)
	}
	if h.Distinct != 0 || MailAuthShouldEscalate(h, later) {
		t.Fatalf("after expiry: Distinct=%d escalate=%v, want 0/false", h.Distinct, MailAuthShouldEscalate(h, later))
	}
}

// An operator unban ends the ban in force: the next mail-auth ban is a new enforcement.
func TestMailAuthBanHistory_UnbanEndsActiveBan_V1240(t *testing.T) {
	const ip = "203.0.113.30"
	now := time.Now()
	t0 := now.Add(-time.Hour)
	path := writeBanLog(t,
		banRow(t0, "login", ip, "BANNED", "postfix_sasl_fail", "p1", 900, "temp"),
		banRow(t0.Add(time.Minute), "manual", ip, "UNBANNED", "operator", "p1", 0, ""),
		banRow(t0.Add(2*time.Minute), "login", ip, "BANNED", "postfix_sasl_fail", "p2", 900, "temp"),
	)
	h, err := MailAuthBanHistory(path, ip, MailAuthEscalationPeriod, now)
	if err != nil {
		t.Fatal(err)
	}
	if h.Distinct != 2 {
		t.Fatalf("Distinct = %d, want 2 (the unban ended the first ban)", h.Distinct)
	}
}

// Mail-auth bans never feed the general permanent counter: 19 mail-auth + 1 SSH = 1.
func TestCountRecentBans_MailAuthNotCounted_V1240(t *testing.T) {
	const ip = "198.51.100.40"
	now := time.Now()
	rows := mailBans(now, ip, 19)
	rows = append(rows, banRow(now.Add(-30*time.Second), "login", ip, "BANNED", "ssh_failed_password", "s1", 900, "temp"))
	n, err := CountRecentBans(writeBanLog(t, rows...), ip, 24*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	if n != 1 {
		t.Fatalf("19 mail-auth + 1 SSH: CountRecentBans = %d, want 1", n)
	}

	// 30 mail-auth bans and the 24 h row: 0 for the permanent counter.
	rows = append(mailBans(now, ip, 30), banRow(now.Add(-30*time.Second), "login", ip, "BANNED", MailAuthEscalationReason(20), "e1", 86400, "escalated"))
	if n, err = CountRecentBans(writeBanLog(t, rows...), ip, 24*time.Hour); err != nil || n != 0 {
		t.Fatalf("30 mail-auth + 24 h row: CountRecentBans = %d (err %v), want 0", n, err)
	}
}

// SSH-only escalation is unchanged: 10 SSH bans in 24 h reach the default threshold of 10.
func TestCountRecentBans_SSHOnlyUnchanged_V1240(t *testing.T) {
	const ip = "192.0.2.50"
	now := time.Now()
	var rows []string
	for i := 0; i < 10; i++ {
		rows = append(rows, banRow(now.Add(-time.Duration(i+1)*20*time.Minute), "login", ip, "BANNED", "ssh_failed_password", fmt.Sprintf("s%d", i), 900, "temp"))
	}
	path := writeBanLog(t, rows...)
	n, err := CountRecentBans(path, ip, 24*time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	if n != 10 {
		t.Fatalf("10 SSH bans: CountRecentBans = %d, want 10", n)
	}
	cfg := &Config{GlobalThreshold: 10, GlobalPeriod: 24 * time.Hour, Filters: map[string]*FilterConfig{}}
	if err := cfg.parseConfigFile(filepath.Join("..", "..", "etc", "nftban", "conf.d", "persistent.conf")); err != nil {
		t.Fatal(err)
	}
	if fc := cfg.GetFilterConfig("loginmon"); fc.Threshold != 10 || fc.Period != 24*time.Hour {
		t.Fatalf("shipped persistent.conf loginmon threshold/period = %d/%s, want 10/24h", fc.Threshold, fc.Period)
	}
	if n9, _ := CountRecentBans(writeBanLog(t, rows[:9]...), ip, 24*time.Hour); n9 != 9 {
		t.Fatalf("9 SSH bans: CountRecentBans = %d, want 9 (below 10)", n9)
	}
}
