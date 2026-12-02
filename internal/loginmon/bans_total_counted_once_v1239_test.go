// =============================================================================
// NFTBan v1.239 - nftban_bans_total counts one LoginMon ban once
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_bans_total_counted_once_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="BUG-METRICS-LOGINMON-BANS-TOTAL-COUNTED-TWICE. One LoginMon ban through the real triggerBan path, consumed by an EventBan handler making the daemon's applied-ban call (cmd/nftband/daemon_init.go RecordBanWithIP), moves nftban_bans_total{source=loginmon} by exactly +1; before the fix triggerBan also incremented it (+2). A manual ban, counted by the same RecordBanWithIP call as daemon_handlers_ban.go, still moves source=manual by +1. In-memory unit test, reserved documentation IPs, no traffic/firewall change."
// meta:inventory.files="internal/loginmon/module.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"net/netip"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/prometheus/client_golang/prometheus"
)

// bansTotal reads nftban_bans_total{source,family} from the default registry (0 if absent).
func bansTotal(t *testing.T, source, family string) float64 {
	t.Helper()
	mfs, err := prometheus.DefaultGatherer.Gather()
	if err != nil {
		t.Fatal(err)
	}
	for _, mf := range mfs {
		if mf.GetName() != "nftban_bans_total" {
			continue
		}
		for _, m := range mf.GetMetric() {
			var s, f string
			for _, l := range m.GetLabel() {
				switch l.GetName() {
				case "source":
					s = l.GetValue()
				case "family":
					f = l.GetValue()
				}
			}
			if s == source && f == family {
				return m.GetCounter().GetValue()
			}
		}
	}
	return 0
}

func TestBansTotalCountsOneLoginmonBanOnce(t *testing.T) {
	m := newTestModule()
	m.config.Enabled = true
	defer m.bus.Close()

	// The daemon's single applied-ban accounting for module bans: the call
	// daemon_init.go makes on a successful EventBan (no nft here).
	done := make(chan struct{}, 4)
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		metrics.RecordBanWithIP(e.Source, "ipv4", e.IP)
		done <- struct{}{}
	})

	loginBefore := bansTotal(t, ModuleName, "ipv4")
	manualBefore := bansTotal(t, "manual", "ipv4")

	m.triggerBan(&detector.BanAction{
		IP:       netip.MustParseAddr("192.0.2.10"),
		Duration: time.Hour,
		Reason:   "ssh_invalid_user",
		Score:    50,
		Service:  "sshd",
		IsNew:    true,
	})
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("triggerBan published no EventBan")
	}

	if d := bansTotal(t, ModuleName, "ipv4") - loginBefore; d != 1 {
		t.Fatalf("one LoginMon ban moved nftban_bans_total{source=loginmon} by %v, want exactly +1", d)
	}

	// Manual arm: the IPC handler's call (daemon_handlers_ban.go) still counts +1.
	metrics.RecordBanWithIP("manual", "ipv4", "198.51.100.10")
	if d := bansTotal(t, "manual", "ipv4") - manualBefore; d != 1 {
		t.Fatalf("one manual ban moved nftban_bans_total{source=manual} by %v, want exactly +1", d)
	}
}
