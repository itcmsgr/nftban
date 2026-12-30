// =============================================================================
// NFTBan v1.243 - LoginMon: event_count counts one failure once
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_event_count_v1243_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="event_count of the module status: one detected failure is one event, with the subscriptions of the real Init and the delivery of the real bus. Scores and bans are checked too: they do not depend on the count."
//
// meta:inventory.files="event_count_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"net/netip"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

func TestEventCount_OneFailureIsOneEvent(t *testing.T) {
	m := newTestModule()
	defer m.bus.Close()
	if err := m.Init(m.bus); err != nil { // the real subscriptions
		t.Fatal(err)
	}
	m.config.Enabled, m.config.ActionMode = true, ActionModeBoth
	failed, bans := make(chan eventbus.Event, 64), make(chan eventbus.Event, 64)
	m.bus.Subscribe(eventbus.EventLoginFailed, func(e eventbus.Event) { failed <- e })
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) { bans <- e })

	m.processLine(detector.SourceJournal, sshInvalidLine())
	select {
	case <-failed:
	case <-time.After(3 * time.Second):
		t.Fatal("the failure was not published")
	}
	time.Sleep(300 * time.Millisecond) // every other subscriber has run too
	if got := m.Status().EventCount; got != 1 {
		t.Errorf("event_count=%d after one failure, want 1", got)
	}
	if st, ok := m.scorer.GetIPState(netip.MustParseAddr(rcTestIP)); !ok || st.Score == 0 {
		t.Error("the failure has no score")
	}

	lines := int64(1)
	for ; lines < 30 && len(bans) == 0; lines++ {
		m.processLine(detector.SourceJournal, sshInvalidLine())
		time.Sleep(20 * time.Millisecond)
	}
	time.Sleep(300 * time.Millisecond)
	if len(bans) != 1 {
		t.Errorf("bans=%d, want 1", len(bans))
	}
	if got := m.Status().EventCount; got != lines {
		t.Errorf("event_count=%d after %d failures", got, lines)
	}
}
