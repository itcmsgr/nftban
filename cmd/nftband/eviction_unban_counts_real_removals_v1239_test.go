// =============================================================================
// NFTBan v1.239 - eviction unban counts only a real removal
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="eviction_unban_counts_real_removals_v1239_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="An eviction of an IP that is not in the set (Removed=false) must not move unbans_total{eviction} or the stats unban counter"
// meta:input="Backend in a private user+net namespace (empty nftban sets), reserved documentation IP"
// meta:output="t.Error on counter movement"
// meta:depends="testing,prometheus"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars="NFTBAN_TEST_PRIVATE_NETNS"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"context"
	"os"
	"testing"

	"github.com/prometheus/client_golang/prometheus"

	"github.com/itcmsgr/nftban/internal/nftbackend"
)

// evictionUnbansIPv4 reads nftban_unbans_total{source="eviction",family="ipv4"} from the default registry.
func evictionUnbansIPv4(t *testing.T) float64 {
	t.Helper()
	mfs, err := prometheus.DefaultGatherer.Gather()
	if err != nil {
		t.Fatalf("gather: %v", err)
	}
	for _, mf := range mfs {
		if mf.GetName() != "nftban_unbans_total" {
			continue
		}
		for _, m := range mf.GetMetric() {
			src, fam := "", ""
			for _, lp := range m.GetLabel() {
				switch lp.GetName() {
				case "source":
					src = lp.GetValue()
				case "family":
					fam = lp.GetValue()
				}
			}
			if src == "eviction" && fam == "ipv4" {
				return m.GetCounter().GetValue()
			}
		}
	}
	return 0
}

// Reserved documentation IP (192.0.2.0/24), no traffic. Same opt-in private-netns rule as
// TestManualUnban_NotBanned_DoesNotCount_v1239: runs only under
// `NFTBAN_TEST_PRIVATE_NETNS=1 unshare -Urn go test ...` as an unprivileged user. The nftban
// sets there are empty, so the eviction's kernel delete reports Removed=false.
func TestEvictionUnban_NotInSet_DoesNotCount_v1239(t *testing.T) {
	if os.Getenv("NFTBAN_TEST_PRIVATE_NETNS") != "1" {
		t.Skip("needs a private network namespace (NFTBAN_TEST_PRIVATE_NETNS=1 under unshare -Urn); never the host firewall")
	}
	d := newTestDaemon()
	defer d.bus.Close()
	d.ctx = context.Background()
	installTestTables(t)
	d.backend = nftbackend.New()

	// Precondition: the backend reply for this IP is the Removed=false success.
	res, err := d.backend.Unban(d.ctx, nftbackend.UnbanRequest{IP: "192.0.2.78"})
	if err != nil || !res.Success || res.Removed {
		t.Fatalf("precondition: want Success and Removed=false, got res=%+v err=%v", res, err)
	}

	beforeMetric := evictionUnbansIPv4(t)
	beforeStats := d.stats.Collect().Throughput.UnbansTotal

	if err := (daemonCleanupKernel{d: d}).Unban("192.0.2.78"); err != nil {
		t.Fatalf("eviction Unban: %v", err)
	}

	if got := evictionUnbansIPv4(t) - beforeMetric; got != 0 {
		t.Errorf("unbans_total{eviction,ipv4} moved by %v for an IP that was not in the set; want 0", got)
	}
	if got := d.stats.Collect().Throughput.UnbansTotal - beforeStats; got != 0 {
		t.Errorf("stats UnbansTotal moved by %d for an IP that was not in the set; want 0", got)
	}
}
