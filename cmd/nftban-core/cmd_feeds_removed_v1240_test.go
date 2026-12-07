// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.240 owner decision: ABUSECH_SSL, FIREHOL_PROXIES and FIREHOL_ANONYMOUS left the catalogue.
// A feeds.conf kept from an older release still defines them and nftban.conf.local may still
// select them: parseFeedsConfig drops them (nothing to list or download), `feeds status` (JSON and
// text) reports "removed from catalogue in v1.240", and the old snapshot is left on disk. Temp dirs
// only; documentation IPs; no network, no firewall change.

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const removedOldConf = `FEED_SPAMHAUS_DROP_URL="https://example.invalid/drop.txt"
FEED_SPAMHAUS_DROP_ENABLED="false"
FEED_FIREHOL_PROXIES_URL="https://example.invalid/p.netset"
FEED_FIREHOL_PROXIES_ENABLED="false"
FEED_FIREHOL_ANONYMOUS_URL="https://example.invalid/a.netset"
FEED_FIREHOL_ANONYMOUS_ENABLED="false"
FEED_ABUSECH_SSL_URL="https://example.invalid/ssl.txt"
FEED_ABUSECH_SSL_ENABLED="false"
`

func TestRemovedFeedsLeaveCatalogueAndStatusSaysSo(t *testing.T) {
	cfg, data, fd := partBSandbox(t, removedOldConf)
	if err := os.WriteFile(filepath.Join(cfg, "nftban.conf.local"),
		[]byte("FEED_FIREHOL_PROXIES_ENABLED=\"true\"\nFEED_ABUSECH_SSL_ENABLED=\"true\"\nFEED_SPAMHAUS_DROP_ENABLED=\"true\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	snap := filepath.Join(fd, "firehol_proxies.txt")
	if err := os.WriteFile(snap, []byte("192.0.2.10\n"), 0o640); err != nil {
		t.Fatal(err)
	}

	configs, err := parseFeedsConfig(filepath.Join(cfg, "conf.d", "feeds.conf"))
	if err != nil {
		t.Fatal(err)
	}
	if len(configs) != 1 || configs[0].Name != "SPAMHAUS_DROP" || !configs[0].Enabled {
		t.Fatalf("catalogue must hold only SPAMHAUS_DROP: %+v", configs)
	}

	rep, err := buildFeedsStatus(cfg, data, true, configs, time.Now().UTC(), "")
	if err != nil {
		t.Fatal(err)
	}
	for _, v := range rep.Feeds {
		if v.Feed != "spamhaus_drop" {
			t.Fatalf("a removed feed is in the feed list: %+v", v)
		}
	}
	if len(rep.Removed) != 2 {
		t.Fatalf("removed views: %+v", rep.Removed)
	}
	by := map[string]removedFeedView{}
	for _, r := range rep.Removed {
		by[r.Feed] = r
	}
	p, s := by["firehol_proxies"], by["abusech_ssl"]
	if p.RemovedIn != "v1.240" || !p.Selected || !p.Snapshot || !strings.Contains(p.Text, "removed from catalogue in v1.240") ||
		p.Reason != "removed in v1.240: exceeds the supported capacity of this version (the upstream list is still active)" {
		t.Fatalf("firehol_proxies: %+v", p)
	}
	if !s.Selected || s.Snapshot || s.Reason != "removed in v1.240: retired upstream 2025-01-03" {
		t.Fatalf("abusech_ssl: %+v", s)
	}
	j, _ := json.Marshal(rep)
	if !strings.Contains(string(j), `"removed_from_catalogue":[`) {
		t.Fatalf("JSON key missing: %s", j)
	}
	out := captureFeedsStatusText(t, rep)
	if !strings.Contains(out, "FIREHOL_PROXIES — removed from catalogue in v1.240: exceeds the supported capacity of this version (the upstream list is still active); the selection is ignored; nothing is downloaded or loaded") {
		t.Fatalf("status text:\n%s", out)
	}
	if _, err := os.Stat(snap); err != nil {
		t.Fatalf("snapshot must stay on disk: %v", err)
	}
}
