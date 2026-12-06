// =============================================================================
// NFTBan v1.240 - a stalled nft cannot hold ruleCounterMu forever
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="rule_counters_bounded_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="RISK-RULECOUNTER-NFTLISTTABLE-EXEC-NO-CONTEXT: CollectRuleCounters holds ruleCounterMu while its fallback nftListTable runs nft without a deadline. A fake nft on PATH that never returns stands in for a stalled nft. While CollectRuleCounters runs (lock order: ruleCounterMu, then nft), a second collector (CollectNamedCounters) must get ruleCounterMu within a watchdog. Fake binary in a temp dir; the real nft is never run; no host state."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath,context,time"
// meta:inventory.files=""
// meta:inventory.binaries="sh,sleep"
// meta:inventory.env_vars="PATH"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package metrics

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCollectRuleCounters_StalledNft_ReleasesMutex_v1240(t *testing.T) {
	sleepBin := "/bin/sleep"
	if _, err := os.Stat(sleepBin); err != nil {
		sleepBin = "/usr/bin/sleep"
	}
	bin := t.TempDir()
	fake := "#!/bin/sh\nexec " + sleepBin + " 300\n"
	if err := os.WriteFile(filepath.Join(bin, "nft"), []byte(fake), 0o755); err != nil { // #nosec G306 -- test fake binary
		t.Fatal(err)
	}
	t.Setenv("PATH", bin)

	old := nftListTableTimeout
	nftListTableTimeout = 300 * time.Millisecond
	t.Cleanup(func() { nftListTableTimeout = old })

	firstDone := make(chan struct{})
	go func() {
		CollectRuleCounters()
		close(firstDone)
	}()

	// Wait until the first collector holds ruleCounterMu (non-vacuity: the second must really wait).
	deadline := time.Now().Add(5 * time.Second)
	for {
		if !ruleCounterMu.TryLock() {
			break
		}
		ruleCounterMu.Unlock()
		select {
		case <-firstDone:
			t.Fatal("non-vacuity: CollectRuleCounters returned before it was observed holding ruleCounterMu")
		default:
		}
		if time.Now().After(deadline) {
			t.Fatal("CollectRuleCounters never took ruleCounterMu")
		}
		time.Sleep(5 * time.Millisecond)
	}

	secondDone := make(chan struct{})
	go func() {
		_, _ = CollectNamedCounters(context.Background())
		close(secondDone)
	}()

	select {
	case <-secondDone:
	case <-time.After(20 * time.Second):
		t.Fatal("CollectNamedCounters still waiting for ruleCounterMu after 20s: nftListTable has no deadline")
	}
	select {
	case <-firstDone:
	case <-time.After(5 * time.Second):
		t.Fatal("CollectRuleCounters did not return")
	}
}
