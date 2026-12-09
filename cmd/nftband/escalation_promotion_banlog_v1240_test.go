// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="escalation_promotion_banlog_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, no traffic/firewall change. Fixture IPs are the persistence-test placeholders 1.2.3.4 / 5.6.7.8 (internal/persistence tests): the persistence writer refuses documentation ranges by design (reserved-doc-or-cgnat), so a reserved fixture could not reach the promotion. v1.240 srv4 review F7: when checkAndEscalate promotes a repeat offender to a permanent ban it writes the blacklist.d/30-persistent-offenders.conf entry (survives reboot via the file) and exactly ONE bans.log BANNED record (source persistent, timeout 0, class permanent) through banLogWriter; a re-escalation of the same offender writes none; a refused promotion (backend error or never-ban exempt) writes neither the file entry nor a record. Portal symmetry: a successful promotion increments nftban_bans_total{source=persistent,family} exactly once on the daemon path (checkAndEscalate) and on the CLI path (IPC ban source persistent); refused/exempt increments nothing. The kernel ban goes through the backendBan seam (recorded, no netlink). Config, bans.log fixture, offenders files and permanent_bans.json live in a temp dir (never the host's)."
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

	"github.com/prometheus/client_golang/prometheus"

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
	origW, origB := banLogWriter, backendBan
	banLogWriter = func(ip, source, country, reason, banID string, timeoutSec int, class string) error {
		recs = append(recs, promoRecord{ip: ip, source: source, class: class, timeout: timeoutSec})
		return nil
	}
	backendBan = func(_ *Daemon, req nftbackend.BanRequest) (*nftbackend.BanResult, error) {
		if req.Timeout != 0 {
			t.Errorf("promotion must be permanent, got timeout %d", req.Timeout)
		}
		if banErr != nil {
			return nil, banErr
		}
		return &nftbackend.BanResult{Success: true, IP: req.IP, Exempt: exempt}, nil
	}
	t.Cleanup(func() { banLogWriter, backendBan = origW, origB })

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

	d.checkAndEscalate(ip, "login", "ssh", "UNK")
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
	d.checkAndEscalate(ip, "login", "ssh", "UNK")
	if len(*recs) != 1 {
		t.Fatalf("re-escalation wrote a second record: %+v", *recs)
	}
}

func TestEscalationPromotion_RefusedWritesNoRecord_V1240(t *testing.T) {
	t.Run("backend error", func(t *testing.T) {
		d, recs := promotionFixture(t, "1.2.3.4", errors.New("write boundary busy"), false)
		d.checkAndEscalate("1.2.3.4", "login", "ssh", "UNK")
		if len(*recs) != 0 {
			t.Fatalf("refused promotion wrote %d records: %+v", len(*recs), *recs)
		}
		if inOffendersFile(t, d, "1.2.3.4") {
			t.Fatal("refused promotion left a permanent file entry")
		}
	})
	t.Run("never-ban exempt", func(t *testing.T) {
		d, recs := promotionFixture(t, "1.2.3.4", nil, true)
		d.checkAndEscalate("1.2.3.4", "login", "ssh", "UNK")
		if len(*recs) != 0 {
			t.Fatalf("exempt (refused) promotion wrote %d records: %+v", len(*recs), *recs)
		}
		if inOffendersFile(t, d, "1.2.3.4") {
			t.Fatal("exempt (refused) promotion left a permanent file entry")
		}
	})
	t.Run("below threshold", func(t *testing.T) {
		d, recs := promotionFixture(t, "1.2.3.4", nil, false)
		d.checkAndEscalate("5.6.7.8", "login", "ssh", "UNK") // an IP with no rows
		if len(*recs) != 0 {
			t.Fatalf("no promotion, yet %d records: %+v", len(*recs), *recs)
		}
	})
}

// persistentBans reads nftban_bans_total{source="persistent",family="ipv4"} from the default registry.
func persistentBans(t *testing.T) float64 {
	t.Helper()
	mfs, err := prometheus.DefaultGatherer.Gather()
	if err != nil {
		t.Fatalf("gather: %v", err)
	}
	for _, mf := range mfs {
		if mf.GetName() != "nftban_bans_total" {
			continue
		}
		for _, m := range mf.GetMetric() {
			src, fam := "", ""
			for _, lp := range m.GetLabel() {
				switch lp.GetName() {
				case "source":
					src = lp.GetValue()
				case "family":
					fam = lp.GetValue()
				}
			}
			if src == "persistent" && fam == "ipv4" {
				return m.GetCounter().GetValue()
			}
		}
	}
	return 0
}

func TestPromotionCountsOnce_DaemonPath_V1240(t *testing.T) {
	d, _ := promotionFixture(t, "1.2.3.4", nil, false)
	before := persistentBans(t)
	d.checkAndEscalate("1.2.3.4", "login", "ssh", "UNK")
	if got := persistentBans(t) - before; got != 1 {
		t.Fatalf("daemon-path promotion: persistent counter moved by %v, want exactly 1", got)
	}
	d.checkAndEscalate("1.2.3.4", "login", "ssh", "UNK") // re-escalation of a known offender
	if got := persistentBans(t) - before; got != 1 {
		t.Fatalf("re-escalation counted again: total delta %v, want 1", got)
	}
}

func TestPromotionCountsNothing_WhenRefused_V1240(t *testing.T) {
	for name, tc := range map[string]struct {
		err    error
		exempt bool
	}{"backend error": {errors.New("write boundary busy"), false}, "never-ban exempt": {nil, true}} {
		d, _ := promotionFixture(t, "1.2.3.4", tc.err, tc.exempt)
		before := persistentBans(t)
		d.checkAndEscalate("1.2.3.4", "login", "ssh", "UNK")
		if got := persistentBans(t) - before; got != 0 {
			t.Fatalf("%s: refused promotion moved the persistent counter by %v, want 0", name, got)
		}
	}
}

// CLI path: nftban-core sends the promotion as an IPC ban (source persistent, timeout 0).
func TestPromotionCountsOnce_CLIPath_V1240(t *testing.T) {
	d, recs := promotionFixture(t, "1.2.3.4", nil, false)
	before := persistentBans(t)
	resp := d.handleBanRequest(map[string]any{"ip": "1.2.3.4", "timeout": float64(0), "source": "persistent", "reason": "persistent offender (login)"})
	if !resp.Success {
		t.Fatalf("IPC promotion failed: %+v", resp)
	}
	if got := persistentBans(t) - before; got != 1 {
		t.Fatalf("CLI-path promotion: persistent counter moved by %v, want exactly 1", got)
	}
	if len(*recs) != 1 || (*recs)[0].source != "persistent" || (*recs)[0].timeout != 0 || (*recs)[0].class != banlog.ClassPermanent {
		t.Fatalf("CLI-path promotion row = %+v, want one persistent/0/permanent", *recs)
	}

	dx, recsx := promotionFixture(t, "1.2.3.4", nil, true)
	before = persistentBans(t)
	_ = dx.handleBanRequest(map[string]any{"ip": "1.2.3.4", "timeout": float64(0), "source": "persistent"})
	if got := persistentBans(t) - before; got != 0 || len(*recsx) != 0 {
		t.Fatalf("CLI-path exempt promotion: counter delta %v, rows %d, want 0/0", got, len(*recsx))
	}
}
