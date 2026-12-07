// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ruleset-kernel-timeout-v1240-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="v1.240 BUG-FEEDS-SYNC-HANGS-READING-LARGE-LIVE-SET-NO-TIMEOUT: a live-set read that does not finish within SetReadTimeout fails with a clear 'timed out' error instead of blocking the sync. An nft stand-in script that sleeps; no kernel, no network."
// meta:inventory.privileges="none"

package ruleset

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNftSetReadIsBounded(t *testing.T) {
	stub := filepath.Join(t.TempDir(), "nft")
	if err := os.WriteFile(stub, []byte("#!/bin/sh\nexec sleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", filepath.Dir(stub)+string(os.PathListSeparator)+os.Getenv("PATH")) // the stand-in is found first
	oldT := SetReadTimeout
	SetReadTimeout = 300 * time.Millisecond
	t.Cleanup(func() { SetReadTimeout = oldT })

	start := time.Now()
	_, _, err := NftSetReaderPresent("ip", "blacklist_ipv4")
	if err == nil || !strings.Contains(err.Error(), "timed out after 300ms") {
		t.Fatalf("want a timeout error, got %v", err)
	}
	if d := time.Since(start); d > 10*time.Second {
		t.Fatalf("the read must return near the deadline, took %s", d)
	}
	_, err = NftChainDropsFromSet("ip", "input", "blacklist_ipv4")
	if err == nil || !strings.Contains(err.Error(), "timed out") {
		t.Fatalf("chain read: want a timeout error, got %v", err)
	}
}
