// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package feeds

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/itcmsgr/nftban/internal/safety"
)

// MaxFeedEntries is the total limit on feed entries (all selected feeds together, IPv4 + IPv6).
// The limit in force is EffectiveFeedLimit: the smaller of this and the resource-profile cap.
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

// ReasonFeedOverLimit is the machine token of a feed refresh refused over the feed limit
// (the downloaded list plus the other selected feeds); the previous snapshot stays.
const ReasonFeedOverLimit = "feed_over_limit"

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
	f, err := os.Open(filepath.Clean(filepath.Join(feedsDir, strings.ToLower(feed)+".txt"))) // #nosec G304 -- file under the feeds directory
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

// FeedLimit is the limit in force on this host: the smaller of MaxFeedEntries (total) and the
// existing resource-profile CIDR cap (safety.GetMaxCIDRsHardWithTier: 75,000 / 100,000 /
// 150,000 by RAM tier). No configuration key (owner 2026-12-07).
type FeedLimit struct {
	Limit int    `json:"limit"`
	Kind  string `json:"kind"` // "profile" or "total"
	Tier  string `json:"tier"` // resource tier of the profile cap
	Total int    `json:"total_limit"`
}

// ProfileCap is the resource-profile reader (a variable so tests can pin a tier).
var ProfileCap = safety.GetMaxCIDRsHardWithTier

// EffectiveFeedLimit returns the feed limit in force on this host.
func EffectiveFeedLimit() FeedLimit {
	p, tier := ProfileCap()
	if p > 0 && p < MaxFeedEntries {
		return FeedLimit{Limit: p, Kind: "profile", Tier: tier, Total: MaxFeedEntries}
	}
	return FeedLimit{Limit: MaxFeedEntries, Kind: "total", Tier: tier, Total: MaxFeedEntries}
}

// String names the limit for operators: which limit, its number, and the other one.
func (l FeedLimit) String() string {
	if l.Kind == "profile" {
		return fmt.Sprintf("the resource-profile limit %d (tier %s; total limit %d)", l.Limit, l.Tier, l.Total)
	}
	return fmt.Sprintf("the total feed limit %d", l.Limit)
}

// RefusedFeeds describes a feed part refused over the limit (recorded with the full sync).
type RefusedFeeds struct {
	Entries int            `json:"entries"` // entries counted before loading (snapshot lines)
	Limit   FeedLimit      `json:"limit"`
	Feeds   map[string]int `json:"feeds"` // entries per selected feed
}

// Largest returns the feed with the most entries (the one that broke the limit, usually).
func (r RefusedFeeds) Largest() (string, int) {
	names := make([]string, 0, len(r.Feeds))
	for n := range r.Feeds {
		names = append(names, n)
	}
	sort.Slice(names, func(i, j int) bool {
		if r.Feeds[names[i]] != r.Feeds[names[j]] {
			return r.Feeds[names[i]] > r.Feeds[names[j]]
		}
		return names[i] < names[j]
	})
	if len(names) == 0 {
		return "", 0
	}
	return names[0], r.Feeds[names[0]]
}

// RefusalHeadline is the first line of every feed refusal (owner text 2026-12-07: result first).
const RefusalHeadline = "Feed update refused. Previous IPv4 and IPv6 feed sets remain active."

// Label names the limit for the operator line: "Small-host" (the resource-profile cap on a small
// host), "Profile" (the resource-profile cap, medium/large host) or "Total" (MaxFeedEntries).
func (l FeedLimit) Label() string {
	switch {
	case l.Kind == "profile" && l.Tier == "small":
		return "Small-host"
	case l.Kind == "profile":
		return "Profile"
	default:
		return "Total"
	}
}

// Thousands formats n with "," thousands separators (75000 -> "75,000").
func Thousands(n int) string {
	neg := n < 0
	if neg {
		n = -n
	}
	s := strconv.Itoa(n)
	var b strings.Builder
	for i, c := range s {
		if i > 0 && (len(s)-i)%3 == 0 {
			b.WriteByte(',')
		}
		b.WriteRune(c)
	}
	if neg {
		return "-" + b.String()
	}
	return b.String()
}

// RefusalLines is the operator text of a feed refusal (owner text 2026-12-07):
//
//	Feed update refused. Previous IPv4 and IPv6 feed sets remain active. [<reason token>]
//	Selected: <selected> entries · <Small-host|Profile|Total> limit: <limit>
//	Largest feed: <name> (<largest> entries)
//
// selected / largest are preformatted counts ("612,345" or "more than 75,000"); an empty
// largestName omits the third line; an empty reason omits the bracket.
func RefusalLines(reason, selected string, lim FeedLimit, largestName, largest string) []string {
	head := RefusalHeadline
	if reason != "" {
		head += " [" + reason + "]"
	}
	out := []string{head, fmt.Sprintf("Selected: %s entries · %s limit: %s", selected, lim.Label(), Thousands(lim.Limit))}
	if largestName != "" {
		out = append(out, fmt.Sprintf("Largest feed: %s (%s entries)", largestName, largest))
	}
	return out
}

// Lines is the operator text of a recorded refusal (see RefusalLines).
func (r RefusedFeeds) Lines(reason string) []string {
	n, c := r.Largest()
	return RefusalLines(reason, Thousands(r.Entries), r.Limit, n, Thousands(c))
}

// Detail is the refusal in one line (logs, IPC answers, status JSON): the operator lines joined by "; ".
func (r RefusedFeeds) Detail() string { return strings.Join(r.Lines(ReasonFeedsRefusedOversize), "; ") }

// Text is the operator line for logs and the IPC answer.
func (r RefusedFeeds) Text() string { return r.Detail() }

// CheckEnforcedSize counts the enforced feeds' snapshot entries BEFORE any of them is loaded
// (line counts, no per-entry allocation) and returns a refusal when they exceed the limit.
// An unreadable snapshot is an error (the caller refuses the sync, as for a load failure).
func CheckEnforcedSize(feedsDir string, enforced []string, lim FeedLimit) (*RefusedFeeds, error) {
	r := RefusedFeeds{Limit: lim, Feeds: map[string]int{}}
	for _, f := range enforced {
		n, err := SnapshotEntries(feedsDir, f)
		if err != nil {
			return nil, fmt.Errorf("feed %s: %w", f, err)
		}
		r.Feeds[f] = n
		r.Entries += n
	}
	if r.Entries > lim.Limit {
		return &r, nil
	}
	return nil, nil
}
