// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="feeds-guard-v1240-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="v1.240 feed guard: one limit (500,000, measured); a partial sync counts as applied for the feed sets only when no reason concerns them; the recorded outcome is applied / refused / partial; snapshot entries are counted without comments and blank lines. Temp files with documentation IPs only."
// meta:inventory.files="internal/feeds/guard_v1240_test.go"
// meta:inventory.privileges="none"
package feeds

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFeedLimitIsTheMeasuredConstant(t *testing.T) {
	if MaxFeedEntries != 500_000 {
		t.Fatalf("MaxFeedEntries = %d; the measured limit is 500,000 (v1240 firehol_profile_eval)", MaxFeedEntries)
	}
}

func TestFeedSetsApplied(t *testing.T) {
	cases := []struct {
		effect  string
		reasons []string
		want    bool
	}{
		{"applied", nil, true},
		{"partial", []string{"blacklist_manual_ip_not_verified_converged"}, true},
		{"partial", []string{"blacklist_ipv4_replace_failed"}, false},
		{"partial", []string{"blacklist_ipv6_replace_skipped_ipv4_failed"}, false},
		{"partial", []string{"blacklist_ipv4_timed_unreadable"}, false},
		{"partial", []string{ReasonFeedsRefusedOversize}, false},
		{"partial", []string{"feeds_skipped_memory"}, false},
		{"partial", []string{"exemption_split_limit"}, false},
		{"refused", nil, false},
		{"failed", nil, false},
	}
	for _, c := range cases {
		if got := FeedSetsApplied(c.effect, c.reasons); got != c.want {
			t.Errorf("FeedSetsApplied(%q, %v) = %v, want %v", c.effect, c.reasons, got, c.want)
		}
	}
}

func TestSyncOutcome(t *testing.T) {
	if SyncOutcome(SyncRecord{}, false) != "" {
		t.Error("not recorded must be empty")
	}
	if SyncOutcome(SyncRecord{OK: true, Effect: "partial"}, true) != SyncOutcomeApplied {
		t.Error("ok")
	}
	if SyncOutcome(SyncRecord{Effect: "partial", Reason: "blacklist_manual_x," + ReasonFeedsRefusedOversize}, true) != SyncOutcomeRefused {
		t.Error("oversize must be refused")
	}
	if SyncOutcome(SyncRecord{Effect: "refused", Reason: "daemon busy"}, true) != SyncOutcomePartial {
		t.Error("a refused sync for another reason is not the oversize refusal")
	}
	if SyncOutcome(SyncRecord{Effect: "partial", Reason: "blacklist_ipv4_replace_failed"}, true) != SyncOutcomePartial {
		t.Error("partial")
	}
}

func TestSnapshotEntries(t *testing.T) {
	dir := t.TempDir()
	if n, err := SnapshotEntries(dir, "MISSING"); n != 0 || err != nil {
		t.Fatalf("missing: %d %v", n, err)
	}
	if err := os.WriteFile(filepath.Join(dir, "tor_exits.txt"), []byte("# header\n192.0.2.1\n\n198.51.100.0/24\n2001:db8::/32\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if n, err := SnapshotEntries(dir, "TOR_EXITS"); n != 3 || err != nil {
		t.Fatalf("entries: %d %v", n, err)
	}
}

func TestCheckEnforcedSizeBeforeLoading(t *testing.T) {
	dir := t.TempDir()
	write := func(name string, n int) {
		var b []byte
		for i := 0; i < n; i++ {
			b = append(b, "192.0.2.1\n"...)
		}
		if err := os.WriteFile(filepath.Join(dir, name+".txt"), b, 0o640); err != nil {
			t.Fatal(err)
		}
	}
	write("greensnow", 80)
	write("tor_exits", 13)
	lim := FeedLimit{Limit: 90, Kind: "profile", Tier: "small", Total: MaxFeedEntries}
	r, err := CheckEnforcedSize(dir, []string{"greensnow", "tor_exits"}, lim)
	if err != nil || r == nil || r.Entries != 93 {
		t.Fatalf("over the limit: %+v %v", r, err)
	}
	if d := r.Detail(); d != "Feed update refused. Previous IPv4 and IPv6 feed sets remain active. [feeds_refused_oversize]; Selected: 93 entries · Small-host limit: 90; Largest feed: greensnow (80 entries)" {
		t.Fatalf("detail: %q", d)
	}
	if r, err := CheckEnforcedSize(dir, []string{"tor_exits"}, lim); r != nil || err != nil {
		t.Fatalf("under the limit: %+v %v", r, err)
	}
	old := ProfileCap
	t.Cleanup(func() { ProfileCap = old })
	ProfileCap = func() (int, string) { return 75_000, "small" }
	if l := EffectiveFeedLimit(); l.Limit != 75_000 || l.Kind != "profile" {
		t.Fatalf("profile: %+v", l)
	}
	ProfileCap = func() (int, string) { return 600_000, "large" }
	if l := EffectiveFeedLimit(); l.Limit != MaxFeedEntries || l.Kind != "total" {
		t.Fatalf("total: %+v", l)
	}
}

// v1.240 owner text (2026-12-07): result first; selected / limit kind / limit with thousands
// separators; largest feed; the machine reason token in brackets.
func TestRefusalLinesOwnerText(t *testing.T) {
	r := RefusedFeeds{Entries: 612_345, Limit: FeedLimit{Limit: 75_000, Kind: "profile", Tier: "small", Total: MaxFeedEntries},
		Feeds: map[string]int{"firehol_level2": 412_000, "greensnow": 200_345}}
	want := []string{
		"Feed update refused. Previous IPv4 and IPv6 feed sets remain active. [feeds_refused_oversize]",
		"Selected: 612,345 entries · Small-host limit: 75,000",
		"Largest feed: firehol_level2 (412,000 entries)",
	}
	got := r.Lines(ReasonFeedsRefusedOversize)
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("lines:\n%q\nwant\n%q", got, want)
	}
	for _, c := range []struct {
		l    FeedLimit
		want string
	}{
		{FeedLimit{Limit: 100_000, Kind: "profile", Tier: "medium"}, "Profile"},
		{FeedLimit{Limit: 150_000, Kind: "profile", Tier: "large"}, "Profile"},
		{FeedLimit{Limit: 500_000, Kind: "total", Tier: "large"}, "Total"},
	} {
		if c.l.Label() != c.want {
			t.Fatalf("label %+v = %q, want %q", c.l, c.l.Label(), c.want)
		}
	}
	for n, w := range map[int]string{0: "0", 999: "999", 1000: "1,000", 75000: "75,000", 1234567: "1,234,567"} {
		if Thousands(n) != w {
			t.Fatalf("Thousands(%d) = %q", n, Thousands(n))
		}
	}
	if l := RefusalLines("", "more than 75,000", FeedLimit{Limit: 75_000, Kind: "profile", Tier: "small"}, "", ""); len(l) != 2 || l[0] != RefusalHeadline {
		t.Fatalf("no reason, no largest: %q", l)
	}
}
