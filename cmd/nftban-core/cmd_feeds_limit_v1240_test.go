// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.240 BUG-FEEDS-OVERSIZE-SYNC-WIPES-IPV6-SET-STATUS-SAYS-APPLIED (G1, G6): a downloaded list
// that would take the selected feeds above feeds.MaxFeedEntries is refused and the previous
// snapshot stays (operator enable and the unattended timer use the same refreshOne); `feeds
// status` names a refused or partial last sync instead of "feed sets applied". Mock fetchers and
// temp dirs only; documentation IPs; no network, no firewall change.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/feeds"
)

func repeatEntries(n int, ip string) []string {
	out := make([]string, n)
	for i := range out {
		out[i] = ip
	}
	return out
}

func TestRefreshOneRefusesAboveTheFeedLimitKeepsSnapshot(t *testing.T) {
	cfg, _, fd := partBSandbox(t, `FEED_SPAMHAUS_DROP_URL="https://example.invalid/drop.txt"
FEED_TOR_EXITS_URL="https://example.invalid/tor.txt"
`)
	if err := os.WriteFile(filepath.Join(cfg, "nftban.conf.local"), []byte("FEED_SPAMHAUS_DROP_ENABLED=\"true\"\nFEED_TOR_EXITS_ENABLED=\"true\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	snap := filepath.Join(fd, "spamhaus_drop.txt")
	if err := os.WriteFile(snap, []byte("192.0.2.0/24\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	feed := FeedConfig{Name: "SPAMHAUS_DROP", URL: "https://example.invalid/drop.txt", Enabled: true}

	// alone above the limit (an upstream list that grew: the timer path)
	fetchPlainFn = func(string) (*fetchResult, error) {
		return &fetchResult{entries: repeatEntries(feeds.MaxFeedEntries+1, "198.51.100.7")}, nil
	}
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshFailed {
		t.Fatalf("oversize list: %+v", r)
	}
	if b, _ := os.ReadFile(snap); string(b) != "192.0.2.0/24\n" {
		t.Fatalf("the previous snapshot must stay: %q", b)
	}
	rec, _, _ := feeds.ReadRefresh(fd, "spamhaus_drop")
	if rec.LastAttemptOK || !strings.Contains(rec.LastAttemptReason, "above the feed limit 500000") {
		t.Fatalf("record: %+v", rec)
	}

	// together with another selected feed's snapshot above the limit
	other := filepath.Join(fd, "tor_exits.txt")
	if err := os.WriteFile(other, []byte(strings.Repeat("203.0.113.9\n", 400_000)), 0o640); err != nil {
		t.Fatal(err)
	}
	fetchPlainFn = func(string) (*fetchResult, error) {
		return &fetchResult{entries: repeatEntries(100_001, "198.51.100.7")}, nil
	}
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshFailed {
		t.Fatalf("total above the limit: %+v", r)
	}
	// at the limit: accepted
	fetchPlainFn = func(string) (*fetchResult, error) {
		return &fetchResult{entries: repeatEntries(100_000, "198.51.100.7")}, nil
	}
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshOK || r.entries != 100_000 {
		t.Fatalf("at the limit: %+v", r)
	}
}

func TestFeedsStatusNamesRefusedAndPartialSync(t *testing.T) {
	cfg, data, fd := partBSandbox(t, partBConf)
	now := time.Now().UTC().Truncate(time.Second)
	if _, err := feeds.WriteSync(fd, feeds.SyncRecord{At: now.Add(-2 * time.Hour), OK: true, Effect: "applied", Enforced: []string{"spamhaus_drop"}}); err != nil {
		t.Fatal(err)
	}
	configs, err := parseFeedsConfig(filepath.Join(cfg, "conf.d", "feeds.conf"))
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		rec      feeds.SyncRecord
		text     string
		attnKey  string
		mustSkip string
	}{
		{feeds.SyncRecord{At: now.Add(-time.Hour), Effect: "partial", Reason: feeds.ReasonFeedsRefusedOversize},
			"feed part REFUSED (feeds_refused_oversize): the selected feeds hold more than 500000 entries; the previous IPv4 and IPv6 feed sets stay active", "feeds_sync_refused", "feed sets applied"},
		{feeds.SyncRecord{At: now.Add(-time.Hour), Effect: "partial", Reason: "blacklist_ipv4_replace_failed,blacklist_ipv6_replace_skipped_ipv4_failed"},
			"PARTIAL: feed sets NOT applied (blacklist_ipv4_replace_failed,blacklist_ipv6_replace_skipped_ipv4_failed)", "feeds_sync_failed", "feed sets applied"},
	} {
		if _, err := feeds.WriteSync(fd, c.rec); err != nil {
			t.Fatal(err)
		}
		rep, err := buildFeedsStatus(cfg, data, true, configs, now, "")
		if err != nil {
			t.Fatal(err)
		}
		out := captureFeedsStatusText(t, rep)
		if !strings.Contains(out, c.text) || strings.Contains(out, c.mustSkip) {
			t.Fatalf("status text for %s:\n%s", c.rec.Reason, out)
		}
		found := false
		for _, a := range rep.Attention {
			if a.Key == c.attnKey {
				found = true
			}
		}
		if !found {
			t.Fatalf("attention %s missing: %+v", c.attnKey, rep.Attention)
		}
		if rep.LastFullSync.Outcome == feeds.SyncOutcomeApplied {
			t.Fatalf("outcome: %+v", rep.LastFullSync)
		}
	}
}
