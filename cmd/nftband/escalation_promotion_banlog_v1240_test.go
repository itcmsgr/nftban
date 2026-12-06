// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="escalation_promotion_banlog_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, no traffic/firewall change. Fixture IPs are the persistence-test placeholders 1.2.3.4 / 5.6.7.8 (internal/persistence tests): the persistence writer refuses documentation ranges by design (reserved-doc-or-cgnat), so a reserved fixture could not reach the promotion. v1.240 srv4 review F7: when checkAndEscalate promotes a repeat offender to a permanent ban it writes the blacklist.d/30-persistent-offenders.conf entry (survives reboot via the file) and exactly ONE bans.log BANNED record (source persistent, timeout 0, class permanent) through escalationBanLogWriter; a re-escalation of the same offender writes none; a refused promotion (backend error or never-ban exempt) writes neither the file entry nor a record. The kernel ban goes through the escalationPermanentBan seam (recorded, no netlink). Config, bans.log fixture, offenders files and permanent_bans.json live in a temp dir (never the host's)."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/banlog"
	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/safety"
)

type promoRecord struct {
	ip, source, class string
	timeout           int
}

// promotionFixture: a temp config dir whose persistent.conf escalates at 3 bans and points
// every escalation file into the temp dir; bans.log already holds 3 temp BANNED rows for ip.
// Fixture IPs: 1.2.3.4 / 5.6.7.8, as in internal/persistence tests. The persistent-offenders
// writer refuses documentation ranges (netutil.EnforcementClassReject), so a reserved fixture
// would stop before the promotion. No packet is sent and no firewall is touched.
func promotionFixture(t *testing.T, ip string, banErr error, exempt bool) (*Daemon, *[]promoRecord) {
	t.Helper()
	dir := t.TempDir()
	t.Cleanup(safety.SetPermanentBansPathForTest(filepath.Join(dir, "state", "permanent_bans.json")))
	if _, err := safety.EstablishTrackingTrust(); err != nil {
		t.Fatal(err)
	}
	for _, sub := range []string{"conf.d", "blacklist.d", "log"} {
		if err := os.MkdirAll(filepath.Join(dir, sub), 0o750); err != nil {
			t.Fatal(err)
		}
	}
	banLog := filepath.Join(dir, "log", "bans.log")
	conf := fmt.Sprintf("[global]\nenabled = true\ndefault_threshold = 3\ndefault_period = 1d\nban_log = %s\noffenders_log = %s\noffenders_conf = %s\n",
		banLog, filepath.Join(dir, "log", "persistent-offenders.log"),
		filepath.Join(dir, "blacklist.d", "30-persistent-offenders.conf"))
	if err := os.WriteFile(filepath.Join(dir, "conf.d", "persistent.conf"), []byte(conf), 0o600); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	var rows strings.Builder
	for i := 0; i < 3; i++ {
		ts := now.Add(-time.Duration(i+1) * time.Minute)
		fmt.Fprintf(&rows, "%s|%s|login|%s|UNK|BANNED|ssh|id%d|900|temp\n", ts.Format("2006-01-02"), ts.Format("15:04:05"), ip, i)
	}
	if err := os.WriteFile(banLog, []byte(rows.String()), 0o600); err != nil {
		t.Fatal(err)
	}

	var recs []promoRecord
	origW, origB := escalationBanLogWriter, escalationPermanentBan
	escalationBanLogWriter = func(ip, source, country, reason, banID string, timeoutSec int, class string) error {
		recs = append(recs, promoRecord{ip: ip, source: source, class: class, timeout: timeoutSec})
		return nil
	}
	escalationPermanentBan = func(_ *Daemon, req nftbackend.BanRequest) (*nftbackend.BanResult, error) {
		if req.Timeout != 0 {
			t.Errorf("promotion must be permanent, got timeout %d", req.Timeout)
		}
		if banErr != nil {
			return nil, banErr
		}
		return &nftbackend.BanResult{Success: true, IP: req.IP, Exempt: exempt}, nil
	}
	t.Cleanup(func() { escalationBanLogWriter, escalationPermanentBan = origW, origB })

	d := newTestDaemon()
	t.Cleanup(d.bus.Close)
	d.configDir = dir
	return d, &recs
}

// inOffendersFile reports whether ip has an entry in the temp blacklist.d/30-persistent-offenders.conf.
func inOffendersFile(t *testing.T, d *Daemon, ip string) bool {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(d.configDir, "blacklist.d", "30-persistent-offenders.conf"))
	if err != nil {
		if os.IsNotExist(err) {
			return false
		}
		t.Fatal(err)
	}
	for _, line := range strings.Split(string(b), "\n") {
		if f := strings.Fields(line); len(f) > 0 && f[0] == ip {
			return true
		}
	}
	return false
}

func TestEscalationPromotion_WritesOnePermanentRecord_V1240(t *testing.T) {
	const ip = "1.2.3.4"
	d, recs := promotionFixture(t, ip, nil, false)

	d.checkAndEscalate(ip, "login", "UNK")
	if len(*recs) != 1 {
		t.Fatalf("promotion: %d bans.log records, want exactly 1: %+v", len(*recs), *recs)
	}
	got := (*recs)[0]
	if got.ip != ip || got.source != "persistent" || got.timeout != 0 || got.class != banlog.ClassPermanent {
		t.Fatalf("record = %+v, want ip=%s source=persistent timeout=0 class=%s", got, ip, banlog.ClassPermanent)
	}
	if !inOffendersFile(t, d, ip) {
		t.Fatalf("promotion is not in blacklist.d/30-persistent-offenders.conf: a permanent ban must survive reboot via the file")
	}

	// Re-escalation of the same (already persistent) offender: no second BANNED row.
	d.checkAndEscalate(ip, "login", "UNK")
	if len(*recs) != 1 {
		t.Fatalf("re-escalation wrote a second record: %+v", *recs)
	}
}

func TestEscalationPromotion_RefusedWritesNoRecord_V1240(t *testing.T) {
	t.Run("backend error", func(t *testing.T) {
		d, recs := promotionFixture(t, "1.2.3.4", errors.New("write boundary busy"), false)
		d.checkAndEscalate("1.2.3.4", "login", "UNK")
		if len(*recs) != 0 {
			t.Fatalf("refused promotion wrote %d records: %+v", len(*recs), *recs)
		}
		if inOffendersFile(t, d, "1.2.3.4") {
			t.Fatal("refused promotion left a permanent file entry")
		}
	})
	t.Run("never-ban exempt", func(t *testing.T) {
		d, recs := promotionFixture(t, "1.2.3.4", nil, true)
		d.checkAndEscalate("1.2.3.4", "login", "UNK")
		if len(*recs) != 0 {
			t.Fatalf("exempt (refused) promotion wrote %d records: %+v", len(*recs), *recs)
		}
		if inOffendersFile(t, d, "1.2.3.4") {
			t.Fatal("exempt (refused) promotion left a permanent file entry")
		}
	})
	t.Run("below threshold", func(t *testing.T) {
		d, recs := promotionFixture(t, "1.2.3.4", nil, false)
		d.checkAndEscalate("5.6.7.8", "login", "UNK") // an IP with no rows
		if len(*recs) != 0 {
			t.Fatalf("no promotion, yet %d records: %+v", len(*recs), *recs)
		}
	})
}
