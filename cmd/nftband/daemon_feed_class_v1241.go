// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="daemon_feed_class_v1241"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1297 (owner GO 2026-12-16, feeds): the full-sync feed and geoban sources of the unified blacklist replace admit only public address classes. Each entry is checked with netutil.EnforcementClassRejectPrefix (the class check AdmitPrefix makes, plus containment of a non-public range); refused entries are counted and logged per feed with their reason. SubtractExempt runs afterwards, unchanged. blacklist.d (admin) entries are not filtered here."
// meta:inventory.privileges="root"
package main

import (
	"fmt"
	"log"
	"sort"
	"strings"

	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/internal/netutil"
)

// classRefusals counts refused entries per reason for one source.
type classRefusals map[string]int

func (r classRefusals) total() (n int) {
	for _, c := range r {
		n += c
	}
	return n
}

func (r classRefusals) String() string {
	keys := make([]string, 0, len(r))
	for k := range r {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, fmt.Sprintf("%s=%d", k, r[k]))
	}
	return strings.Join(parts, ", ")
}

// dropNonPublicKeys removes the keys of m that are not public address classes and records why.
func dropNonPublicKeys(m map[string]bool, refused classRefusals) {
	for k := range m {
		if reject, why := netutil.EnforcementClassRejectPrefix(k); reject {
			delete(m, k)
			refused[why]++
		}
	}
}

// admitPublic returns the public entries of list and records the refused ones.
func admitPublic(list []string, refused classRefusals) []string {
	kept := list[:0]
	for _, e := range list {
		if reject, why := netutil.EnforcementClassRejectPrefix(e); reject {
			refused[why]++
			continue
		}
		kept = append(kept, e)
	}
	return kept
}

// loadEnforcedFeedsPublic is feeds.LoadEnforcedFeeds, one feed at a time so a refused entry is
// counted and logged against the feed it came from; the four merged sets it returns are the
// same shape. A listed feed that cannot be read is an error (as before).
func loadEnforcedFeedsPublic(feedsDir string, names []string) (map[string]bool, map[string]bool, map[string]bool, map[string]bool, error) {
	v4, v6, c4, c6 := map[string]bool{}, map[string]bool{}, map[string]bool{}, map[string]bool{}
	for _, n := range names {
		a, b, c, d, err := feeds.LoadEnforcedFeeds(feedsDir, []string{n})
		if err != nil {
			return nil, nil, nil, nil, err
		}
		refused := classRefusals{}
		for _, m := range []map[string]bool{a, b, c, d} {
			dropNonPublicKeys(m, refused)
		}
		if t := refused.total(); t > 0 {
			log.Printf("[SYNC] Feed %s: %d entries refused, not a public address class (%s)", n, t, refused)
		}
		for i, src := range []map[string]bool{a, b, c, d} {
			dst := []map[string]bool{v4, v6, c4, c6}[i]
			for k := range src {
				dst[k] = true
			}
		}
	}
	return v4, v6, c4, c6, nil
}
