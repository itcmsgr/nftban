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
