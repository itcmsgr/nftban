// =============================================================================
// NFTBan v1.241 - cmd_feeds_load_full_sync_v1241_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_feeds_load_full_sync_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-23"
// meta:description="BUG-FEEDS-LOAD-REMOVES-OTHER-NETWORK-BANS: feeds load sent only the feed CIDRs to a verb that replaces the shared blacklist sets, so stored network bans, GeoBan ranges and timed network bans left the kernel at every firewall reload and rebuild. It must ask for the daemon's full sync, report its failure, and no command may use the partial replace again. In-memory test with reserved documentation addresses."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

func TestFeedsLoad_UsesFullSync(t *testing.T) {
	cfgDir, dataDir := t.TempDir(), t.TempDir()
	put := func(p, s string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(s), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	put(filepath.Join(cfgDir, "conf.d", "feeds.conf"), "FEED_TOR_EXITS_ENABLED=\"true\"\n")
	cfg := &nftbanconf.Config{ConfigDir: cfgDir, DataDir: dataDir, FeedsEnabled: true}
	feedsDir := filepath.Join(dataDir, "feeds")

	calls := 0
	var result error
	old := feedsLoadSyncFn
	feedsLoadSyncFn = func(wait time.Duration) error {
		calls++
		if wait < 5*time.Minute || wait > 10*time.Minute {
			t.Errorf("wait = %v, want 5 to 10 minutes", wait)
		}
		return result
	}
	defer func() { feedsLoadSyncFn = old }()

	// No feed file: nothing to load, the firewall is not touched.
	if err := loadEnforcedFeeds(feedsDir, cfg); err != nil || calls != 0 {
		t.Fatalf("no feed file: err=%v syncs=%d, want nil and 0", err, calls)
	}
	put(filepath.Join(feedsDir, "tor_exits.txt"), "198.51.100.7\n203.0.113.0/28\n2001:db8::/48\n")
	if err := loadEnforcedFeeds(feedsDir, cfg); err != nil || calls != 1 {
		t.Fatalf("load: err=%v syncs=%d, want nil and 1", err, calls)
	}
	// A sync that failed or was partial is a failed load.
	result = errors.New("sync completed PARTIALLY")
	if err := loadEnforcedFeeds(feedsDir, cfg); err == nil || !strings.Contains(err.Error(), "PARTIALLY") {
		t.Fatalf("failed sync: err=%v, want the reason", err)
	}
}

// The class: load_cidrs replaces a whole shared set with the caller's list. No nftban-core command may send it.
func TestNoCommandUsesPartialSetReplace(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil || len(files) == 0 {
		t.Fatalf("no sources: %v", err)
	}
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		src, err := os.ReadFile(f) // #nosec G304 -- package sources
		if err != nil {
			t.Fatal(err)
		}
		for i, line := range strings.Split(string(src), "\n") {
			if code, _, _ := strings.Cut(line, "//"); strings.Contains(code, ".LoadCIDRs(") {
				t.Errorf("%s:%d calls LoadCIDRs: it removes every other source from the set; use runDaemonSync", f, i+1)
			}
		}
	}
}
