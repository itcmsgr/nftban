// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package validator

// v1.241 BUG-HEALTH-FEEDS-STALE-WHILE-FEEDS-SWITCHED-OFF: with the master switch
// (NFTBAN_FEEDS_ENABLED) off and feeds still selected, the feeds sub-health said "stale"
// because the enablement reader sees FEED_<NAME>_ENABLED only. The master value now comes from
// the feed authority (`nftban-core feeds effective`); an undecidable authority keeps the old
// path. In-memory unit tests: the authority is a seam, no host nft, no nftban-core.

import (
	"testing"
)

const feedsConfThreeSelected = `NFTBAN_FEEDS_ENABLED="false"
FEED_TOR_EXITS_ENABLED="true"
FEED_SPAMHAUS_DROP_ENABLED="true"
FEED_BLOCKLISTDE_ENABLED="true"
`

// feedsMasterRun: three feeds selected, no snapshot on disk (the lab2 shape that read "stale").
func feedsMasterRun(t *testing.T, auth feedsAuthority) string {
	t.Helper()
	cleanup := setupTestConfig(t, map[string]string{
		"conf.d/feeds.conf":       feedsConfThreeSelected,
		"conf.d/geoban/main.conf": `GEOBAN_ENABLED="false"`,
	})
	t.Cleanup(cleanup)
	t.Cleanup(withDataDir(t, t.TempDir()))
	old := feedsAuthorityFunc
	t.Cleanup(func() { feedsAuthorityFunc = old })
	feedsAuthorityFunc = func() feedsAuthority { return auth }
	moduleFindings = nil
	return evaluateBlacklist(buildDoc(nil, nil)).Feeds.State
}

func TestFeedsMasterOff_ThreeSelected_Disabled(t *testing.T) {
	if st := feedsMasterRun(t, feedsAuthority{OK: true, MasterKnown: true, Master: false}); st != "disabled" {
		t.Fatalf("master off, 3 feeds selected: state = %q, want disabled", st)
	}
}

func TestFeedsMasterOn_Unchanged(t *testing.T) {
	if st := feedsMasterRun(t, feedsAuthority{OK: true, MasterKnown: true, Master: true}); st != "stale" {
		t.Fatalf("master on, 3 feeds selected, no snapshot: state = %q, want stale (unchanged)", st)
	}
}

func TestFeedsAuthorityUndecidable_Unchanged(t *testing.T) {
	cases := map[string]feedsAuthority{
		"exec or parse failure": {},
		"no master field":       {OK: true},
	}
	for name, a := range cases {
		t.Run(name, func(t *testing.T) {
			if st := feedsMasterRun(t, a); st != "stale" {
				t.Fatalf("state = %q, want stale: off must never be guessed", st)
			}
		})
	}
}

func TestParseFeedsAuthority(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want feedsAuthority
	}{
		{"master off", `{"master":false,"state":"disabled","enforced":[]}`, feedsAuthority{OK: true, MasterKnown: true}},
		{"master on", `{"master":true,"enforced":["tor_exits","spamhaus_drop"]}`, feedsAuthority{OK: true, MasterKnown: true, Master: true, Enforced: 2}},
		{"no master field", `{"enforced":["tor_exits"]}`, feedsAuthority{OK: true, Enforced: 1}},
		{"not JSON", `feed authority undecidable`, feedsAuthority{}},
		{"empty", ``, feedsAuthority{}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := parseFeedsAuthority([]byte(c.in)); got != c.want {
				t.Fatalf("got %+v, want %+v", got, c.want)
			}
		})
	}
}
