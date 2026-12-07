// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package feeds

import (
	"bufio"
	"os"
	"path/filepath"
	"strings"
)

// MaxFeedEntries is the one limit on feed entries (all selected feeds together, IPv4 + IPv6).
//
// Measured v1.240 (v1240_release/firehol_profile_eval, 3.5 / 6 / 12 GiB hosts, the same on every
// profile): up to ~525,000 feed entries load completely in <= 17 s; at ~775,000 the set replace
// is already partial, and at 1,000,000 the new set never reaches the kernel (the nft child
// processes hit the unit's MemoryHigh and the 30 s replace times out). 500,000 stays below the
// measured break point on every profile. It is a constant, not a configuration key.
//
// Above it: the downloader refuses the new list and keeps the previous snapshot
// (cmd/nftban-core refreshOne), and the daemon refuses the feed part of a full sync for both
// address families together, keeping the previous IPv4 and IPv6 sets (ReasonFeedsRefusedOversize).
const MaxFeedEntries = 500_000

// ReasonFeedsRefusedOversize is the partial reason of a full sync whose feed part was refused
// because the selected feeds hold more than MaxFeedEntries entries.
const ReasonFeedsRefusedOversize = "feeds_refused_oversize"

// Sync outcomes for the feed sets, derived from the daemon's full-sync record.
const (
	SyncOutcomeApplied = "applied" // the feed sets were replaced as requested
	SyncOutcomePartial = "partial" // some feed set (or feed input) was not committed
	SyncOutcomeRefused = "refused" // the feed part was refused over MaxFeedEntries; the previous sets stay active
)

// FeedSetReason reports whether a partial reason concerns the feed sets (the shared
// blacklist_ipv4/_ipv6 interval sets or the feed inputs). Other reasons (for example the manual
// hash sets) leave the feed sets applied.
func FeedSetReason(r string) bool {
	return strings.HasPrefix(r, "blacklist_ipv4") || strings.HasPrefix(r, "blacklist_ipv6") ||
		strings.HasPrefix(r, "feeds_") || r == "exemption_split_limit"
}

// FeedSetsApplied reports whether a sync with this effect and these partial reasons applied
// the feed sets in full.
func FeedSetsApplied(effect string, reasons []string) bool {
	switch effect {
	case "applied":
		return true
	case "partial":
		for _, r := range reasons {
			if FeedSetReason(r) {
				return false
			}
		}
		return true
	}
	return false
}

// SyncOutcome classifies a recorded full sync for the feed sets: "" when nothing is recorded,
// otherwise applied / refused / partial. One reader for `feeds status` and the validator.
func SyncOutcome(rec SyncRecord, recorded bool) string {
	switch {
	case !recorded:
		return ""
	case rec.OK:
		return SyncOutcomeApplied
	case strings.Contains(rec.Reason, ReasonFeedsRefusedOversize):
		return SyncOutcomeRefused
	default:
		return SyncOutcomePartial
	}
}

// SnapshotEntries counts the entries (non-empty, non-comment lines) of the feed's snapshot;
// a missing snapshot is 0.
func SnapshotEntries(feedsDir, feed string) (int, error) {
	f, err := os.Open(filepath.Join(feedsDir, strings.ToLower(feed)+".txt")) // #nosec G304 -- file under the feeds directory
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	defer f.Close()
	n := 0
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if l := strings.TrimSpace(sc.Text()); l != "" && !strings.HasPrefix(l, "#") {
			n++
		}
	}
	return n, sc.Err()
}
