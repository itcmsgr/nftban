// =============================================================================
// NFTBan v1.239 - BotScan campaign prefix bans reach bans.log
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Package: botguard
// Purpose: BUG-BANSLOG-BOTSCAN-CAMPAIGN-PREFIX-BANS-NOT-RECORDED. A campaign /24 the consumer
//          enqueues writes exactly one bans.log BANNED record (source botscan-campaign, the
//          prefix, a ban_id, the timeout); an enqueue that fails writes none.
//
// meta:name="botguard_campaign_banslog_v1239_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:package="botguard"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. nftbanconf is pointed at a temp nftban.conf (NFTBAN_LOG_DIR/NFTBAN_DATA_DIR = temp dir) so bans.log is a temp file; the OpQueue backend is a recording fake."
// meta:inventory.files="campaign_banslog_v1239_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package botguard

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

// init routes nftbanconf to a temp directory before any Load (sync.Once), so every test in this
// package that enqueues a campaign ban writes its bans.log record to a temp file, never to the
// host's /var/log/nftban/bans.log (and never log.Fatal on a host without /etc/nftban). An init,
// not a TestMain, so it composes with any TestMain the package gains.
func init() {
	dir, err := os.MkdirTemp("", "nftban-botguard-campaign-banslog-*")
	if err != nil {
		panic("botguard test init: temp dir: " + err.Error())
	}
	conf := filepath.Join(dir, "nftban.conf")
	body := "NFTBAN_LOG_DIR=" + dir + "\nNFTBAN_DATA_DIR=" + dir + "\n"
	if err := os.WriteFile(conf, []byte(body), 0o600); err != nil {
		panic("botguard test init: temp nftban.conf: " + err.Error())
	}
	nftbanconf.DefaultConfigFile = conf
}

// campaignBansLog points nftbanconf at a fresh temp dir for this test and returns its bans.log.
func campaignBansLog(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	conf := filepath.Join(dir, "nftban.conf")
	body := "NFTBAN_LOG_DIR=" + dir + "\nNFTBAN_DATA_DIR=" + dir + "\n"
	if err := os.WriteFile(conf, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	prev := nftbanconf.DefaultConfigFile
	nftbanconf.DefaultConfigFile = conf
	if err := nftbanconf.Reload(); err != nil {
		t.Fatalf("reload temp config: %v", err)
	}
	t.Cleanup(func() {
		nftbanconf.DefaultConfigFile = prev
		_ = nftbanconf.Reload()
	})
	return filepath.Join(dir, "bans.log")
}

func readCampaignBansLog(t *testing.T, path string) []string {
	t.Helper()
	data, err := os.ReadFile(path)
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

func TestCampaignPrefixBanWritesOneBansLogRecord(t *testing.T) {
	sig := func(prefix string) BatchSignal {
		return BatchSignal{IP: "198.51.100.7", Action: "ban", Score: 90, TS: time.Now().Unix(),
			Kind: SignalKindCampaignPrefix, Prefix: prefix, CampaignID: "site.log:query_complexity:1"}
	}

	t.Run("successful enqueue", func(t *testing.T) {
		logPath := campaignBansLog(t)
		h := newCampaignHarness(t)
		const prefix = "198.51.100.0/24"
		if n := h.m.applyCampaignSignals([]BatchSignal{sig(prefix)}); n != 1 {
			t.Fatalf("applied %d, want 1", n)
		}
		if ttl, ok := h.waitTTL(constants.CampaignPrefixSetIPv4, prefix); !ok || ttl != 3600 {
			t.Fatalf("kernel write ttl=%d ok=%v, want 3600", ttl, ok)
		}
		lines := readCampaignBansLog(t, logPath)
		if len(lines) != 1 {
			t.Fatalf("bans.log has %d lines, want exactly 1: %q", len(lines), lines)
		}
		// DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS
		f := strings.Split(lines[0], "|")
		if len(f) != 10 {
			t.Fatalf("want 10 fields, got %d: %q", len(f), lines[0])
		}
		if f[2] != "botscan-campaign" || f[3] != prefix || f[5] != "BANNED" {
			t.Fatalf("source/target/status = %q/%q/%q, want botscan-campaign/%s/BANNED", f[2], f[3], f[5], prefix)
		}
		if len(f[7]) != 16 {
			t.Fatalf("ban_id %q, want 16 hex chars", f[7])
		}
		if f[8] != "3600" || f[9] != "escalated" {
			t.Fatalf("timeout/class = %q/%q, want 3600/escalated", f[8], f[9])
		}
	})

	t.Run("failed enqueue", func(t *testing.T) {
		logPath := campaignBansLog(t)
		h := newCampaignHarness(t)
		h.m.opQueue.Stop() // EnqueueBan now returns ErrQueueStopped
		if n := h.m.applyCampaignSignals([]BatchSignal{sig("203.0.113.0/24")}); n != 0 {
			t.Fatalf("applied %d with a stopped queue, want 0", n)
		}
		if lines := readCampaignBansLog(t, logPath); len(lines) != 0 {
			t.Fatalf("failed enqueue wrote bans.log: %q", lines)
		}
	})
}
