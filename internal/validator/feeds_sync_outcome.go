// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package validator

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// Feeds sub-states added in v1.240 (portal pro_profile blacklist_feeds_state). Precedence:
// disabled > refused > partial > stale > loaded.
const (
	feedsStateRefused = "refused" // the last full sync refused the feed part (over the feed limit); previous IPv4+IPv6 sets active
	feedsStatePartial = "partial" // the last full sync did not apply the feed sets in full
)

// feedsSyncOutcome reads the daemon's full-sync record (<feeds>/full-sync.status, the record
// `nftban feeds status` shows) and returns "refused", "partial" or "" (applied, not recorded, or
// unreadable: the file-age state stands). The classification is internal/feeds.SyncOutcome;
// internal/feeds cannot be imported here (internal/metrics imports this package and feeds imports
// metrics), so the rule is repeated: keep both in step.
func feedsSyncOutcome(feedDataDir string) string {
	data, err := os.ReadFile(filepath.Clean(filepath.Join(feedDataDir, "full-sync.status"))) // #nosec G304 -- fixed name under the data dir
	if err != nil {
		return ""
	}
	var rec struct {
		OK     bool   `json:"ok"`
		Effect string `json:"effect"`
		Reason string `json:"reason"`
	}
	if json.Unmarshal(data, &rec) != nil || rec.OK {
		return ""
	}
	if strings.Contains(rec.Reason, "feeds_refused_oversize") {
		return feedsStateRefused
	}
	return feedsStatePartial
}
