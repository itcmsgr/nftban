// =============================================================================
// NFTBan v1.239 - BotScan bans reach bans.log with BotGuard disabled
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: botguard
// Purpose: BUG-BANSLOG-BOTSCAN-BANS-NOT-RECORDED-WHEN-BOTGUARD-DISABLED. A BotScan ban the
//          standalone consumer enqueues (BotGuard disabled) writes exactly one bans.log
//          `botscan` BANNED record; skipped signals write none; with BotGuard enabled the
//          module writes none itself and publishes exactly one EventBan (the daemon
//          subscriber writes that one record).
//
// meta:name="botguard_botscan_banslog_v1239_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:package="botguard"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. TestMain points nftbanconf at a temp nftban.conf (NFTBAN_LOG_DIR/NFTBAN_DATA_DIR = temp dir) so bans.log is a temp file; the OpQueue backend is a recording fake."
// meta:inventory.files="botscan_banslog_v1239_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package botguard

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/opqueue"
)

// bansLogTestPath is the temp bans.log every banlog write in this package goes to.
var bansLogTestPath string

// TestMain routes nftbanconf (and so banlog's bans.log and geoip's database dir) to a temp
// directory before the first Load() (sync.Once), the same seam internal/escalation uses. Without
// it a test that enqueues a BotScan ban would resolve /etc/nftban/nftban.conf and append to the
// host's /var/log/nftban/bans.log.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "nftban-botguard-banslog-*")
	if err != nil {
		panic("botguard TestMain: temp dir: " + err.Error())
	}
	conf := filepath.Join(dir, "nftban.conf")
	body := "NFTBAN_LOG_DIR=" + dir + "\nNFTBAN_DATA_DIR=" + dir + "\n"
	if err := os.WriteFile(conf, []byte(body), 0o600); err != nil {
		panic("botguard TestMain: temp nftban.conf: " + err.Error())
	}
	nftbanconf.DefaultConfigFile = conf
	bansLogTestPath = filepath.Join(dir, "bans.log")
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

func resetBansLog(t *testing.T) {
	t.Helper()
	if err := os.Remove(bansLogTestPath); err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
}

func bansLogLines(t *testing.T) []string {
	t.Helper()
	data, err := os.ReadFile(bansLogTestPath)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, l := range strings.Split(string(data), "\n") {
		if l != "" {
			out = append(out, l)
		}
	}
	return out
}

func writeSignalLines(t *testing.T, lines ...string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "batch_signals.jsonl.consuming")
	if err := os.WriteFile(p, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func banSignalLine(ip string) string {
	return fmt.Sprintf(`{"ip":%q,"score":80,"reasons":["Matched patterns: EXP_WPREST (hits: 6)"],"action":"ban","ts":%d,"request_class":"scanner","requested_ttl_sec":7200}`,
		ip, time.Now().Unix())
}

// BotGuard disabled: one successful ban per family → exactly one BLC-1 `botscan` BANNED record each.
func TestBotscanBansLog_DisabledBanWritesOneRecord(t *testing.T) {
	resetBansLog(t)
	m, b := newEnforcingModule(t)
	m.config.Enabled = false
	m.config.BatchSignalFile = filepath.Join(t.TempDir(), "batch_signals.jsonl")

	ips := []string{"192.0.2.10", "2001:db8::10"}
	if err := m.consumeSignalFile(writeSignalLines(t, banSignalLine(ips[0]), banSignalLine(ips[1]))); err != nil {
		t.Fatalf("consume: %v", err)
	}
	if !waitBanned(b, "blacklist_manual_ipv4", ips[0]) || !waitBanned(b, "blacklist_manual_ipv6", ips[1]) {
		t.Fatalf("bans not applied: %v", b.adds)
	}
	lines := bansLogLines(t)
	if len(lines) != 2 {
		t.Fatalf("bans.log: %d lines, want 2 (one per enqueued BotScan ban): %q", len(lines), lines)
	}
	for i, ip := range ips {
		f := strings.Split(lines[i], "|")
		if len(f) != 10 {
			t.Fatalf("not a 10-field BLC-1 line: %q", lines[i])
		}
		if f[2] != "botscan" || f[3] != ip || f[5] != "BANNED" {
			t.Errorf("line %d: source=%q ip=%q status=%q, want botscan/%s/BANNED", i, f[2], f[3], f[5], ip)
		}
		if f[4] != "UNK" || !strings.HasPrefix(f[6], "botscan:") || len(f[7]) != 16 {
			t.Errorf("line %d: country=%q reason=%q ban_id=%q", i, f[4], f[6], f[7])
		}
		if f[8] != "86400" || f[9] != "temp" {
			t.Errorf("line %d: timeout=%q class=%q, want 86400/temp (enforced TTL; v1.240: a long TTL is not an escalation)", i, f[8], f[9])
		}
	}
}

// Skipped signals keep their existing log lines and write NO bans.log record.
func TestBotscanBansLog_SkippedWritesNothing(t *testing.T) {
	resetBansLog(t)
	m, b := newEnforcingModule(t)
	m.config.Enabled = false
	edges := filepath.Join(t.TempDir(), "edges.tsv")
	if err := os.WriteFile(edges, []byte("fixture\tips-v4\t198.51.100.0/24\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m.config.SharedEdgeFiles = []string{edges}
	m.opQueue.SetExemptResolver(func(_, ip string) (bool, string) {
		return ip == "203.0.113.20", "fixture_whitelist"
	})

	cases := map[string]*BatchSignal{
		"never-ban exempt": freshSig("203.0.113.20", "scanner", "ban"),
		"shared CDN edge":  freshSig("198.51.100.30", "scanner", "ban"),
		"browser-like":     freshSig("203.0.113.40", "static", "ban"),
		"non-ban action":   freshSig("203.0.113.50", "scanner", "allow_extend"),
	}
	for name, s := range cases {
		if m.applyBotscanBanSignal(s) {
			t.Fatalf("%s: must not be enqueued", name)
		}
	}
	// Enqueue error: a stopped (never started) queue refuses the ban.
	stopped := New()
	stopped.bus = eventbus.New()
	stopped.InitEnforcer(opqueue.NewOpQueue(b, opqueue.DefaultQueueConfig()))
	stopped.config.Enabled = false
	if stopped.applyBotscanBanSignal(freshSig("203.0.113.60", "scanner", "ban")) {
		t.Fatal("enqueue error: must report not enqueued")
	}
	if lines := bansLogLines(t); len(lines) != 0 {
		t.Fatalf("skipped signals wrote bans.log records: %q", lines)
	}
}

// BotGuard enabled: the module writes no bans.log record itself and publishes exactly one EventBan
// (source data clock3_batch → the daemon subscriber writes the single `botscan` record).
func TestBotscanBansLog_EnabledStillSingle(t *testing.T) {
	resetBansLog(t)
	m, _ := newEnforcingModule(t)
	m.config.Enabled = true
	var mu sync.Mutex
	var events []eventbus.Event
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		mu.Lock()
		events = append(events, e)
		mu.Unlock()
	})
	const ip = "192.0.2.70"
	if err := m.consumeSignalFile(writeSignalLines(t, banSignalLine(ip))); err != nil {
		t.Fatalf("consume: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(events)
		mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(100 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	if len(events) != 1 || events[0].IP != ip || events[0].Data["source"] != "clock3_batch" {
		t.Fatalf("EventBan: got %d events %+v, want exactly one for %s with source=clock3_batch", len(events), events, ip)
	}
	if lines := bansLogLines(t); len(lines) != 0 {
		t.Fatalf("BotGuard enabled: the module wrote bans.log itself (the subscriber writes the one record): %q", lines)
	}
}
