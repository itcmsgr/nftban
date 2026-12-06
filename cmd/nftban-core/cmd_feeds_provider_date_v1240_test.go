// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.240 FEED-ABUSECH-FEODO-NEAR-EMPTY-AND-STALE: `feeds status` shows the provider's own list
// date ("# Last updated:" header of a plain list, abuse.ch Feodo Tracker format) separately from
// our last successful refresh, in the existing provider_generated_at field of the refresh
// record. A short list with an old provider date is fresh, not a failure. Local httptest server
// and temp dirs only; entries are documentation ranges; no network, no firewall change.

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/feeds"
)

// Header layout copied from the real Feodo Tracker list (lab download 2026-12-06); the
// addresses are replaced by documentation ranges.
const feodoLikeList = `################################################################
# abuse.ch Feodo Tracker Botnet C2 IP Blocklist (IPs only)     #
# Last updated: 2026-03-04 14:28:39 UTC                        #
#                                                              #
# Terms Of Use: https://feodotracker.abuse.ch/blocklist/       #
################################################################
#
# DstIP
192.0.2.10
198.51.100.20
203.0.113.30
# END 3 entries`

func TestProviderListDateFromHeader(t *testing.T) {
	cases := map[string]string{
		feodoLikeList:                           "2026-03-04 14:28:39 UTC",
		"192.0.2.1\n198.51.100.0/24\n":          "",
		"; Last updated: 2026-12-01\n192.0.2.1": "2026-12-01",
		"#\n# Last updated:   #\n192.0.2.1":     "",
	}
	for in, want := range cases {
		if got := providerListDate(in); got != want {
			t.Errorf("providerListDate(%q) = %q, want %q", in, got, want)
		}
	}
	// only the header block is read, not a line far into the list
	long := strings.Repeat("192.0.2.1\n", 100) + "# Last updated: 2026-01-01\n"
	if got := providerListDate(long); got != "" {
		t.Errorf("a date below the header must not be taken: %q", got)
	}
}

func TestFeodoProviderListDateShownBesideLastRefresh(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(feodoLikeList))
	}))
	defer srv.Close()

	conf := `FEED_ABUSECH_FEODO_URL="` + srv.URL + `/ipblocklist.txt"
FEED_ABUSECH_FEODO_ENABLED="true"
`
	cfg, data, fd := partBSandbox(t, conf)
	fetchPlainFn = fetchPlain // the real downloader, against the local server

	feed := FeedConfig{Name: "ABUSECH_FEODO", URL: srv.URL + "/ipblocklist.txt", Enabled: true}
	if r := refreshOne(feed, fd, "", time.Now()); r.outcome != refreshOK || r.entries != 3 {
		t.Fatalf("refresh: %+v", r)
	}
	rec, ok, err := feeds.ReadRefresh(fd, "abusech_feodo")
	if err != nil || !ok || rec.ProviderGeneratedAt != "2026-03-04 14:28:39 UTC" || rec.LastSuccessAt.IsZero() {
		t.Fatalf("record: %+v ok=%v err=%v", rec, ok, err)
	}

	configs, err := parseFeedsConfig(filepath.Join(cfg, "conf.d", "feeds.conf"))
	if err != nil {
		t.Fatal(err)
	}
	rep, err := buildFeedsStatus(cfg, data, true, configs, time.Now().UTC(), "")
	if err != nil {
		t.Fatal(err)
	}
	var v *feedStatusView
	for i := range rep.Feeds {
		if rep.Feeds[i].Feed == "abusech_feodo" {
			v = &rep.Feeds[i]
		}
	}
	if v == nil || v.ProviderGeneratedAt != "2026-03-04 14:28:39 UTC" {
		t.Fatalf("status view: %+v", v)
	}
	// a short list with an old provider date is the provider's state, not a failure
	if v.State != feedStateFresh {
		t.Fatalf("a 3-entry list refreshed now must be fresh, got %q (%s)", v.State, v.StateText)
	}
	for _, it := range rep.Attention {
		if it.Feed == "abusech_feodo" && it.Key != "feeds_sync_failed" {
			t.Fatalf("no attention item for a small fresh list: %+v", it)
		}
	}

	out := captureFeedsStatusText(t, rep)
	iRefresh := strings.Index(out, "Last successful refresh:")
	iProv := strings.Index(out, "Provider list date:      2026-03-04 14:28:39 UTC (the provider's own date for this list")
	if iRefresh < 0 || iProv < 0 || iProv < iRefresh {
		t.Fatalf("status text must show our refresh time, then the provider list date:\n%s", out)
	}
	if strings.Contains(out, "Provider generated at") {
		t.Fatalf("old label still printed:\n%s", out)
	}
}
