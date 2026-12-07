// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="validator_feeds_sync_outcome_v1240_test"
// meta:type="package"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="v1.240 portal symmetry: .modules.blacklist.feeds.state gains refused (last full sync refused the feed part over the feed limit) and partial (the feed sets were not applied in full), read from the daemon's full-sync record (<DataDir>/feeds/full-sync.status). Precedence disabled > refused > partial > stale > loaded. Drives the real evaluateBlacklist on temp config/data dirs; the manual-set kernel reader is stubbed. No kernel, no network."
// meta:inventory.privileges=""

package validator

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func writeSyncRecord(t *testing.T, dataDir, body string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dataDir, "feeds", "full-sync.status"), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestBlacklistFeedsStateFromSyncOutcome(t *testing.T) {
	cases := []struct {
		name     string
		selected bool
		age      time.Duration
		record   string // "" = no record
		want     string
	}{
		{"loaded: fresh snapshot, last sync applied", true, time.Hour, `{"ok":true,"effect":"applied"}`, "loaded"},
		{"loaded: fresh snapshot, no record", true, time.Hour, "", "loaded"},
		{"stale: old snapshot, last sync applied", true, 10 * 24 * time.Hour, `{"ok":true,"effect":"applied"}`, "stale"},
		{"partial beats loaded", true, time.Hour, `{"ok":false,"effect":"partial","reason":"blacklist_ipv4_replace_failed,blacklist_ipv6_replace_skipped_ipv4_failed"}`, "partial"},
		{"partial beats stale", true, 10 * 24 * time.Hour, `{"ok":false,"effect":"partial","reason":"blacklist_ipv4_timed_unreadable"}`, "partial"},
		{"refused beats loaded", true, time.Hour, `{"ok":false,"effect":"partial","reason":"feeds_refused_oversize"}`, "refused"},
		{"refused beats stale", true, 10 * 24 * time.Hour, `{"ok":false,"effect":"partial","reason":"blacklist_manual_x,feeds_refused_oversize"}`, "refused"},
		{"authority refusal is partial, not the oversize refusal", true, time.Hour, `{"ok":false,"effect":"refused","reason":"firewall authority refused"}`, "partial"},
		{"disabled beats refused", false, time.Hour, `{"ok":false,"effect":"partial","reason":"feeds_refused_oversize"}`, "disabled"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			local := "# none\n"
			if c.selected {
				local = "FEED_TOR_EXITS_ENABLED=\"true\"\n"
			}
			cleanup := setupTestConfig(t, map[string]string{
				"conf.d/feeds.conf":       feedsConfWithTorExits,
				"nftban.conf.local":       local,
				"conf.d/geoban/main.conf": `GEOBAN_ENABLED="false"`,
			})
			defer cleanup()
			stubManualSetReads(t)
			tmp := t.TempDir()
			defer withDataDir(t, tmp)()
			writeFeedFile(t, tmp, "tor_exits.txt", c.age)
			if c.record != "" {
				writeSyncRecord(t, tmp, c.record)
			}
			moduleFindings = nil
			if got := evaluateBlacklist(buildDoc(nil, nil)).Feeds.State; got != c.want {
				t.Fatalf("feeds state=%q want %q", got, c.want)
			}
		})
	}
}
