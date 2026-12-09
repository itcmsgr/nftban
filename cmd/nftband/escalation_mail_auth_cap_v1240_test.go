// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="escalation_mail_auth_cap_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. v1.240 mail-auth cap (owner GO 2026-12-08, LAB_mail_401) on the daemon path checkAndEscalate: after the 19th distinct mail-auth (Dovecot) temp ban no longer ban; at the 20th ONE 24 h ban (timeout 86400, source loginmon, one bans.log row class escalated whose reason says mail-auth 24h ban all ports) and never a permanent ban (no timeout-0 ban, no 30-persistent-offenders.conf, no persistent-offenders.log), also with 30 mail-auth bans; no second 24 h ban while it is in force; 19 mail-auth + 1 SSH ban → the SSH ban is 1 for the permanent counter (no promotion); SSH-only promotion still fires at 10 (default persistent.conf threshold). The kernel ban goes through the backendBan seam (recorded, no netlink); bans.log and the escalation files live in a temp dir."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/escalation"
	"github.com/itcmsgr/nftban/internal/nftbackend"
)

type mailCapFixture struct {
	d      *Daemon
	dir    string
	banLog string
	bans   []nftbackend.BanRequest // kernel bans requested by the escalation
	rows   []promoRecord           // bans.log rows written by the escalation
	reason []string
}

// newMailCapFixture: temp config dir with the default thresholds (10 / 24h) and every
// escalation file inside it. banLogWriter appends a real BLC-1 row to the temp bans.log,
// so the next count sees what the escalation wrote.
func newMailCapFixture(t *testing.T) *mailCapFixture {
	t.Helper()
	f := &mailCapFixture{dir: t.TempDir()}
	for _, sub := range []string{"conf.d", "blacklist.d", "log"} {
		if err := os.MkdirAll(filepath.Join(f.dir, sub), 0o750); err != nil {
			t.Fatal(err)
		}
	}
	f.banLog = filepath.Join(f.dir, "log", "bans.log")
	conf := fmt.Sprintf("[global]\nenabled = true\ndefault_threshold = 10\ndefault_period = 24h\nban_log = %s\noffenders_log = %s\noffenders_conf = %s\n",
		f.banLog, filepath.Join(f.dir, "log", "persistent-offenders.log"),
		filepath.Join(f.dir, "blacklist.d", "30-persistent-offenders.conf"))
	if err := os.WriteFile(filepath.Join(f.dir, "conf.d", "persistent.conf"), []byte(conf), 0o600); err != nil {
		t.Fatal(err)
	}
	origW, origB := banLogWriter, backendBan
	banLogWriter = func(ip, source, country, reason, banID string, timeoutSec int, class string) error {
		f.rows = append(f.rows, promoRecord{ip: ip, source: source, class: class, timeout: timeoutSec})
		f.reason = append(f.reason, reason)
		f.append(t, time.Now(), source, ip, reason, banID, timeoutSec, class)
		return nil
	}
	backendBan = func(_ *Daemon, req nftbackend.BanRequest) (*nftbackend.BanResult, error) {
		f.bans = append(f.bans, req)
		return &nftbackend.BanResult{Success: true, IP: req.IP}, nil
	}
	t.Cleanup(func() { banLogWriter, backendBan = origW, origB })
	f.d = newTestDaemon()
	t.Cleanup(f.d.bus.Close)
	f.d.configDir = f.dir
	return f
}

func (f *mailCapFixture) append(t *testing.T, ts time.Time, source, ip, reason, id string, timeout int, class string) {
	t.Helper()
	line := fmt.Sprintf("%s|%s|%s|%s|UNK|BANNED|%s|%s|%d|%s\n",
		ts.Format("2006-01-02"), ts.Format("15:04:05"), source, ip, reason, id, timeout, class)
	fh, err := os.OpenFile(f.banLog, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer fh.Close()
	if _, err := fh.WriteString(line); err != nil {
		t.Fatal(err)
	}
}

// mailBan writes the i-th (1-based) distinct 900 s Dovecot ban row of ip, 16 min apart and
// ending one minute before now when i == total, then runs the daemon escalation for it,
// as the EventBan handler does after it wrote the row.
func (f *mailCapFixture) mailBan(t *testing.T, ip string, i, total int, now time.Time) {
	t.Helper()
	ts := now.Add(-time.Minute - time.Duration(total-i)*16*time.Minute)
	f.append(t, ts, "login", ip, "dovecot_auth_fail", fmt.Sprintf("m%d", i), 900, "temp")
	f.d.checkAndEscalate(ip, "loginmon", "dovecot_auth_fail", "UNK")
}

func (f *mailCapFixture) assertNeverPermanent(t *testing.T) {
	t.Helper()
	for _, b := range f.bans {
		if b.Timeout == 0 {
			t.Fatalf("a mail-auth escalation requested a PERMANENT ban: %+v", b)
		}
	}
	for _, p := range []string{filepath.Join(f.dir, "blacklist.d", "30-persistent-offenders.conf"), filepath.Join(f.dir, "log", "persistent-offenders.log")} {
		if _, err := os.Stat(p); err == nil {
			b, _ := os.ReadFile(p)
			t.Fatalf("mail-auth bans wrote %s: %q", p, b)
		}
	}
}

func TestMailAuthCap_19No24h_20th24hWithExpiry_V1240(t *testing.T) {
	const ip = "198.51.100.60"
	f := newMailCapFixture(t)
	now := time.Now()
	for i := 1; i <= 19; i++ {
		f.mailBan(t, ip, i, 20, now)
	}
	if len(f.bans) != 0 || len(f.rows) != 0 {
		t.Fatalf("after 19 mail-auth bans: %d escalation bans %+v, %d rows; want none", len(f.bans), f.bans, len(f.rows))
	}

	f.mailBan(t, ip, 20, 20, now)
	if len(f.bans) != 1 {
		t.Fatalf("after the 20th mail-auth ban: %d escalation bans %+v, want 1", len(f.bans), f.bans)
	}
	b := f.bans[0]
	if b.IP != ip || b.Timeout != 86400 || b.Source != "loginmon" {
		t.Fatalf("24 h ban = %+v, want ip=%s timeout=86400 source=loginmon", b, ip)
	}
	if len(f.rows) != 1 || f.rows[0].timeout != 86400 || f.rows[0].class != banlog.ClassEscalated || f.rows[0].source != banlog.SourceLogin {
		t.Fatalf("bans.log rows = %+v, want one login/86400/escalated row", f.rows)
	}
	if r := f.reason[0]; !strings.HasPrefix(r, escalation.MailAuthEscalationReasonPrefix) || !strings.Contains(r, "24h ban, all ports") {
		t.Fatalf("reason %q must name the mail-auth 24h ban and all ports", r)
	}

	// Re-check while the 24 h ban is in force (e.g. a late re-ban event): no second 24 h ban.
	f.d.checkAndEscalate(ip, "loginmon", "dovecot_auth_fail", "UNK")
	if len(f.bans) != 1 {
		t.Fatalf("second 24 h ban while the first is in force: %+v", f.bans)
	}
	f.assertNeverPermanent(t)
}

func TestMailAuthCap_NeverPermanent_30Bans_V1240(t *testing.T) {
	const ip = "203.0.113.61"
	f := newMailCapFixture(t)
	now := time.Now()
	for i := 1; i <= 30; i++ {
		f.mailBan(t, ip, i, 30, now)
	}
	f.assertNeverPermanent(t)
	if len(f.bans) != 1 || f.bans[0].Timeout != 86400 {
		t.Fatalf("30 mail-auth bans: escalation bans %+v, want exactly one 24 h ban", f.bans)
	}
	for _, r := range []string{"dovecot_pam_fail", "postfix_sasl_fail", "exim_auth_fail"} {
		f.d.checkAndEscalate(ip, "loginmon", r, "UNK")
	}
	f.assertNeverPermanent(t)
}

// 19 mail-auth bans + 1 SSH ban in 24 h: the SSH ban is 1 for the permanent counter, not 20.
func TestMailAuthCap_19MailPlus1SSH_IsOneForPermanent_V1240(t *testing.T) {
	const ip = "192.0.2.62"
	f := newMailCapFixture(t)
	now := time.Now()
	for i := 1; i <= 19; i++ {
		f.mailBan(t, ip, i, 20, now)
	}
	f.append(t, now.Add(-30*time.Second), "login", ip, "ssh_failed_password", "s1", 900, "temp")
	f.d.checkAndEscalate(ip, "loginmon", "ssh_failed_password", "UNK")
	if len(f.bans) != 0 {
		t.Fatalf("19 mail-auth + 1 SSH escalated: %+v (the SSH counter must see 1 ban)", f.bans)
	}
	n, err := escalation.CountRecentBans(f.banLog, ip, 24*time.Hour)
	if err != nil || n != 1 {
		t.Fatalf("permanent counter = %d (err %v), want 1", n, err)
	}
	f.assertNeverPermanent(t)
}

// SSH-only: unchanged, the 10th SSH ban in 24 h is promoted to permanent (kernel ban timeout 0).
func TestMailAuthCap_SSHOnlyStillPermanentAt10_V1240(t *testing.T) {
	const ip = "192.0.2.63"
	f := newMailCapFixture(t)
	now := time.Now()
	for i := 1; i <= 9; i++ {
		f.append(t, now.Add(-time.Duration(10-i)*20*time.Minute), "login", ip, "ssh_failed_password", fmt.Sprintf("s%d", i), 900, "temp")
		f.d.checkAndEscalate(ip, "loginmon", "ssh_failed_password", "UNK")
	}
	if len(f.bans) != 0 {
		t.Fatalf("9 SSH bans escalated: %+v", f.bans)
	}
	f.append(t, now, "login", ip, "ssh_failed_password", "s10", 900, "temp")
	f.d.checkAndEscalate(ip, "loginmon", "ssh_failed_password", "UNK")
	if len(f.bans) != 1 || f.bans[0].Timeout != 0 || f.bans[0].Source != "persistent" {
		t.Fatalf("10th SSH ban: escalation bans %+v, want one permanent (timeout 0, source persistent)", f.bans)
	}
}
