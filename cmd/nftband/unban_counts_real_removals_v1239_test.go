// =============================================================================
// NFTBan v1.239 - manual unban counts only a real removal
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="unban_counts_real_removals_v1239_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="An unban of an IP that is not in the blocklist (Removed=false) must not move unbans_total{manual} or the stats unban counter"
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

// manualUnbansIPv4 reads nftban_unbans_total{source="manual",family="ipv4"} from the default registry.
func manualUnbansIPv4(t *testing.T) float64 {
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
			if src == "manual" && fam == "ipv4" {
				return m.GetCounter().GetValue()
			}
		}
	}
	return 0
}

// Reserved documentation IP (192.0.2.0/24), no traffic. The backend talks to the kernel
// (nftbackend.New() has no test seam and panics when netlink is refused), so this test
// runs ONLY when the runner states it is inside a private network namespace, e.g.
// `NFTBAN_TEST_PRIVATE_NETNS=1 unshare -Urn go test ...` as an unprivileged user.
// The nftban sets created there are empty, so the unban reports Removed=false.
func TestManualUnban_NotBanned_DoesNotCount_v1239(t *testing.T) {
	if os.Getenv("NFTBAN_TEST_PRIVATE_NETNS") != "1" {
		t.Skip("needs a private network namespace (NFTBAN_TEST_PRIVATE_NETNS=1 under unshare -Urn); never the host firewall")
	}
	d := newTestDaemon()
	defer d.bus.Close()
	d.ctx = context.Background()
	d.backend = nftbackend.New()

	beforeMetric := manualUnbansIPv4(t)
	beforeStats := d.stats.Collect().Throughput.UnbansTotal

	resp := d.handleUnbanRequest(map[string]any{"ip": "192.0.2.77"})

	// Precondition: the reply must be the Removed=false success, otherwise the test proves nothing.
	data, _ := resp.Data.(map[string]any)
	if !resp.Success || data["status"] != "not_banned" {
		t.Fatalf("precondition: want Success + status not_banned, got success=%v data=%v err=%q", resp.Success, resp.Data, resp.Error)
	}

	if got := manualUnbansIPv4(t) - beforeMetric; got != 0 {
		t.Errorf("unbans_total{manual,ipv4} moved by %v for an IP that was not banned; want 0", got)
	}
	if got := d.stats.Collect().Throughput.UnbansTotal - beforeStats; got != 0 {
		t.Errorf("stats UnbansTotal moved by %d for an IP that was not banned; want 0", got)
	}
}
