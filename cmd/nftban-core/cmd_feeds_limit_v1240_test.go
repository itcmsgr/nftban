// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.240 BUG-FEEDS-OVERSIZE-SYNC-WIPES-IPV6-SET-STATUS-SAYS-APPLIED (G1, G6) and the owner
// conditions of 2026-12-07:
//   - the limit in force is min(total 500,000, resource-profile cap) (feeds.EffectiveFeedLimit);
//   - the plain downloader counts while it streams and stops above the allowed size, before the
//     list is built in full;
//   - a refused list leaves the previous snapshot; the record names the feed, the limit (number
//     and whether total or profile) and that the protection already applied stays active;
//   - the same refreshOne serves the operator's `feeds enable` and the unattended timer;
//   - `feeds status` names a refused or partial last sync instead of "feed sets applied".
// Mock fetchers, a local httptest server and temp dirs only; documentation IPs; no network, no
// firewall change.

import (
	"fmt"
	"net/http"
	"net/http/httptest"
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

func pinProfile(t *testing.T, limit int, tier string) {
	t.Helper()
	old := feeds.ProfileCap
	feeds.ProfileCap = func() (int, string) { return limit, tier }
	t.Cleanup(func() { feeds.ProfileCap = old })
}

func limitSandbox(t *testing.T) (cfg, fd, snap string, feed FeedConfig) {
	t.Helper()
	cfg, _, fd = partBSandbox(t, `FEED_SPAMHAUS_DROP_URL="https://example.invalid/drop.txt"
FEED_TOR_EXITS_URL="https://example.invalid/tor.txt"
`)
	if err := os.WriteFile(filepath.Join(cfg, "nftban.conf.local"), []byte("FEED_SPAMHAUS_DROP_ENABLED=\"true\"\nFEED_TOR_EXITS_ENABLED=\"true\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	snap = filepath.Join(fd, "spamhaus_drop.txt")
	if err := os.WriteFile(snap, []byte("192.0.2.0/24\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	return cfg, fd, snap, FeedConfig{Name: "SPAMHAUS_DROP", URL: "https://example.invalid/drop.txt", Enabled: true}
}

func TestEffectiveLimitIsProfileOrTotal(t *testing.T) {
	pinProfile(t, 75_000, "small")
	if l := feeds.EffectiveFeedLimit(); l.Limit != 75_000 || l.Kind != "profile" || l.String() != "the resource-profile limit 75000 (tier small; total limit 500000)" {
		t.Fatalf("small host: %+v %q", l, l.String())
	}
	pinProfile(t, 2_000_000, "huge")
	if l := feeds.EffectiveFeedLimit(); l.Limit != 500_000 || l.Kind != "total" || l.String() != "the total feed limit 500000" {
		t.Fatalf("total: %+v %q", l, l.String())
	}
}

func TestRefreshOneRefusesAboveTheLimitKeepsSnapshot(t *testing.T) {
	pinProfile(t, 75_000, "small")
	cfg, fd, snap, feed := limitSandbox(t)
	var gotAllowed int
	fetchPlainFn = func(_ string, allowed int) (*fetchResult, error) {
		gotAllowed = allowed
		return &fetchResult{entries: repeatEntries(75_001, "198.51.100.7")}, nil
	}
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshFailed {
		t.Fatalf("oversize list: %+v", r)
	}
	if gotAllowed != 75_000 {
		t.Fatalf("the downloader must be told the allowed size: %d", gotAllowed)
	}
	if b, _ := os.ReadFile(snap); string(b) != "192.0.2.0/24\n" {
		t.Fatalf("the previous snapshot must stay: %q", b)
	}
	rec, _, _ := feeds.ReadRefresh(fd, "spamhaus_drop")
	for _, want := range []string{"Feed update refused. Previous IPv4 and IPv6 feed sets remain active. [feed_over_limit]", "Selected: 75,001 entries · Small-host limit: 75,000", "Largest feed: spamhaus_drop (75,001 entries)"} {
		if rec.LastAttemptOK || !strings.Contains(rec.LastAttemptReason, want) {
			t.Fatalf("record reason must name %q: %+v", want, rec)
		}
	}

	// another selected feed already holds 50,000: 25,001 more is refused, 25,000 is accepted
	if err := os.WriteFile(filepath.Join(fd, "tor_exits.txt"), []byte(strings.Repeat("203.0.113.9\n", 50_000)), 0o640); err != nil {
		t.Fatal(err)
	}
	fetchPlainFn = func(_ string, allowed int) (*fetchResult, error) {
		gotAllowed = allowed
		return &fetchResult{entries: repeatEntries(25_001, "198.51.100.7")}, nil
	}
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshFailed || gotAllowed != 25_000 {
		t.Fatalf("total above the limit: %+v allowed=%d", r, gotAllowed)
	}
	fetchPlainFn = func(string, int) (*fetchResult, error) {
		return &fetchResult{entries: repeatEntries(25_000, "198.51.100.7")}, nil
	}
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshOK || r.entries != 25_000 {
		t.Fatalf("at the limit: %+v", r)
	}
}

// The real plain downloader stops reading above the allowed size (owner condition 1): the
// server sends far more than allowed, the refusal names where reading stopped.
func TestFetchPlainStopsEarlyAboveTheLimit(t *testing.T) {
	pinProfile(t, 75_000, "small")
	var body strings.Builder
	body.WriteString("# Last updated: 2026-12-07\n")
	for i := 0; i < 200_000; i++ {
		fmt.Fprintf(&body, "198.51.%d.%d\n", (i/256)%256, i%256)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte(body.String())) }))
	defer srv.Close()

	if _, err := fetchPlain(srv.URL, 10); err == nil || err.Error() != "the list has more than 10 entries (reading stopped there)" {
		t.Fatalf("early stop: %v", err)
	}
	res, err := fetchPlain(srv.URL, -1)
	if err != nil || len(res.entries) != 200_000 || res.generatedAt != "2026-12-07" {
		t.Fatalf("no limit: %v %d %q", err, len(res.entries), res.generatedAt)
	}

	cfg, fd, snap, feed := limitSandbox(t)
	feed.URL = srv.URL
	fetchPlainFn = fetchPlain
	if r := refreshOne(feed, fd, cfg, time.Now()); r.outcome != refreshFailed {
		t.Fatalf("refresh: %+v", r)
	}
	rec, _, _ := feeds.ReadRefresh(fd, "spamhaus_drop")
	if rec.LastAttemptReason != "Feed update refused. Previous IPv4 and IPv6 feed sets remain active. [feed_over_limit]; "+
		"Selected: more than 75,000 entries · Small-host limit: 75,000; Largest feed: spamhaus_drop (more than 75,000 entries)" {
		t.Fatalf("reason: %q", rec.LastAttemptReason)
	}
	if b, _ := os.ReadFile(snap); string(b) != "192.0.2.0/24\n" {
		t.Fatalf("the previous snapshot must stay: %q", b)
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
	refused := &feeds.RefusedFeeds{Entries: 80_013, Limit: feeds.FeedLimit{Limit: 75_000, Kind: "profile", Tier: "small", Total: 500_000},
		Feeds: map[string]int{"greensnow": 80_000, "tor_exits": 13}}
	for _, c := range []struct {
		rec      feeds.SyncRecord
		texts    []string
		attnKey  string
		mustSkip string
	}{
		{feeds.SyncRecord{At: now.Add(-time.Hour), Effect: "partial", Reason: feeds.ReasonFeedsRefusedOversize, Refused: refused},
			[]string{"Feed update refused. Previous IPv4 and IPv6 feed sets remain active. [feeds_refused_oversize]\nSelected: 80,013 entries · Small-host limit: 75,000\nLargest feed: greensnow (80,000 entries)"},
			"feeds_sync_refused", "feed sets applied"},
		{feeds.SyncRecord{At: now.Add(-time.Hour), Effect: "partial", Reason: "blacklist_ipv4_replace_failed,blacklist_ipv6_replace_skipped_ipv4_failed"},
			[]string{"PARTIAL: feed sets NOT applied (blacklist_ipv4_replace_failed,blacklist_ipv6_replace_skipped_ipv4_failed)"}, "feeds_sync_failed", "feed sets applied"},
	} {
		if _, err := feeds.WriteSync(fd, c.rec); err != nil {
			t.Fatal(err)
		}
		rep, err := buildFeedsStatus(cfg, data, true, configs, now, "")
		if err != nil {
			t.Fatal(err)
		}
		out := captureFeedsStatusText(t, rep)
		for _, want := range c.texts {
			if !strings.Contains(out, want) {
				t.Fatalf("status text must contain %q:\n%s", want, out)
			}
		}
		if strings.Contains(out, c.mustSkip) {
			t.Fatalf("status text must not say %q:\n%s", c.mustSkip, out)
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
