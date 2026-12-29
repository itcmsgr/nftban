// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="feeds_broken_download_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: the real feed downloader against a local server. A web page, binary data, a cut transfer, an error page or an empty answer does not replace the stored list and is recorded as a failed refresh; a short or much smaller valid list replaces it."
// meta:inventory.privileges="none; loopback only"
package main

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

func TestBrokenDownloadKeepsStoredList(t *testing.T) {
	ownAsCaller(t)
	list := func(n int) string {
		var b strings.Builder
		for i := 0; i < n; i++ {
			fmt.Fprintf(&b, "11.0.%d.%d\n", i/250, i%250)
		}
		return b.String()
	}
	old := list(5000)
	for _, c := range []struct {
		name, body string
		status     int
		length     int // announced Content-Length, 0 = the real one
		ok         bool
	}{
		{name: "same size", body: list(5000), ok: true},
		{name: "much smaller", body: list(40), ok: true},
		{name: "three entries with a heading", body: "ip\n" + list(3), ok: true},
		{name: "empty", body: ""},
		{name: "comments only", body: "# maintenance\n"},
		{name: "web page", body: "<html><body>\nblocked\n</body>\n"},
		{name: "web page with addresses", body: "<pre>\n" + list(200) + "</pre>\n"},
		{name: "binary with a few addresses", body: strings.Repeat("\x00\x8f\x01 junk\n", 300) + list(8)},
		{name: "text with a few addresses", body: strings.Repeat("temporarily unavailable\n", 60) + list(8)},
		{name: "cut transfer", body: list(2500), length: len(old)},
		{name: "error page", body: list(5000), status: http.StatusServiceUnavailable},
	} {
		t.Run(c.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if c.length > 0 {
					w.Header().Set("Content-Length", fmt.Sprint(c.length))
				}
				if c.status > 0 {
					w.WriteHeader(c.status)
				}
				_, _ = w.Write([]byte(c.body))
			}))
			defer srv.Close()
			dir := t.TempDir()
			f := filepath.Join(dir, "greensnow.txt")
			if err := os.WriteFile(f, []byte(old), 0o640); err != nil {
				t.Fatal(err)
			}
			r := refreshOne(FeedConfig{Name: "GREENSNOW", URL: srv.URL, Enabled: true}, dir, t.TempDir(), time.Now())
			got, err := os.ReadFile(f)
			if err != nil {
				t.Fatal(err)
			}
			rec, _, _ := feeds.ReadRefresh(dir, "GREENSNOW")
			if c.ok {
				if r.outcome != refreshOK || !rec.LastAttemptOK || len(got) == 0 || string(got) != strings.TrimPrefix(c.body, "ip\n") {
					t.Fatalf("valid list not stored: outcome %v, record %+v, %d bytes", r.outcome, rec, len(got))
				}
				return
			}
			if r.outcome != refreshFailed || rec.LastAttemptOK || rec.LastAttemptReason == "" {
				t.Errorf("outcome %v, record %+v; want a failed refresh with a reason", r.outcome, rec)
			}
			if string(got) != old {
				t.Errorf("the stored list was replaced: %d lines are left of 5000", strings.Count(string(got), "\n"))
			}
		})
	}
}

// A damaged list whose usable part is loaded was called "enforced" beside its own damage warning.
func TestFeedsStatusDamagedIsNotEnforced(t *testing.T) {
	cfg, data, fd := partBSandbox(t, partBConf)
	now := time.Now().UTC().Truncate(time.Second)
	if _, err := feeds.WriteSync(fd, feeds.SyncRecord{At: now, OK: true, Effect: "applied", Enforced: []string{"spamhaus_drop"}}); err != nil {
		t.Fatal(err)
	}
	configs, err := parseFeedsConfig(filepath.Join(cfg, "conf.d", "feeds.conf"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := feeds.RecordSuccess(fd, "SPAMHAUS_DROP", 3, "", nil, now); err != nil {
		t.Fatal(err)
	}
	// the second list lost an entry after its download; the rest of it is still loaded
	for body, want := range map[string]string{"11.0.0.0/24\n11.0.1.0/24\n11.0.2.0/24\n": "enforced", "11.0.0.0/24\n11.0.1.0/24\n": "unknown"} {
		if err := os.WriteFile(filepath.Join(fd, "spamhaus_drop.txt"), []byte(body), 0o640); err != nil {
			t.Fatal(err)
		}
		rep, err := buildFeedsStatus(cfg, data, true, configs, now, "")
		if err != nil {
			t.Fatal(err)
		}
		found := false
		for _, f := range rep.Feeds {
			if strings.EqualFold(f.Feed, "spamhaus_drop") {
				found = true
				if f.Enforcement != want || (f.State == feedStateDamaged) != (want == "unknown") {
					t.Errorf("%q: state %q, enforcement %q (%s); want %q", body, f.State, f.Enforcement, f.EnforcementText, want)
				}
			}
		}
		if !found {
			t.Fatal("feed not in the report")
		}
	}
}
