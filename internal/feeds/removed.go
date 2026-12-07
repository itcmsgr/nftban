// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package feeds

import (
	"sort"
	"strings"
)

// removedFromCatalogue lists the feeds taken out of the catalogue, with the release that removed
// them (owner decision 2026-12-06, v1.240):
//   - ABUSECH_SSL: retired by its provider on 2025-01-03 (empty list);
//   - FIREHOL_PROXIES, FIREHOL_ANONYMOUS: ~3.0 M entries each; on every host profile measured
//     the set never reached the kernel (v1240_release/firehol_profile_eval).
//
// A host can still carry their keys (a feeds.conf kept from an older release) or a selection in
// nftban.conf.local. Such a selection is ignored: nothing is downloaded, a snapshot still on disk
// is not loaded (and not deleted here), and `feeds status` says so. The shell list is
// nftban_feeds_removed_in (cli/lib/nftban/core/nftban_feeds.sh); keep both in step.
var removedFromCatalogue = map[string]string{
	"ABUSECH_SSL":       "v1.240",
	"FIREHOL_PROXIES":   "v1.240",
	"FIREHOL_ANONYMOUS": "v1.240",
}

// RemovedIn returns the release that removed the feed from the catalogue (any case), or "".
func RemovedIn(name string) string {
	return removedFromCatalogue[strings.ToUpper(name)]
}

// RemovedNames returns the removed feed names (upper case, sorted).
func RemovedNames() []string {
	out := make([]string, 0, len(removedFromCatalogue))
	for n := range removedFromCatalogue {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}
