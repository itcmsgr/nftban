// =============================================================================
// NFTBan v1.241 - Roundcube is alert-only (untrustworthy webmail log attribution)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="roundcube_alert_only_v1241_test"
// meta:type="test"
// meta:version="1.241.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.241 (owner GO 2026-12-23): Roundcube failures are observed and alerted but never enforce. Twelve failures from one public IP publish a login_alert, no EventBan, and leave no scorer score. Ten Roundcube failures from the same IP as two SSH failures leave the SSH-only score unchanged (Roundcube adds nothing to shared state). In-memory unit test, reserved documentation IP, no traffic, no firewall change."
// meta:inventory.files="internal/loginmon/module.go,internal/loginmon/detector/roundcube.go"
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
)

const rcTestIP = "203.0.113.45"

func rcFailLine() []byte {
	return []byte("[14-Jun-2026 10:54:37 +0000]: <0a1b2c3d> Failed login for user@dom from " + rcTestIP + " in session 0a1b2c3d4e5f6789 (error: 0)")
}

func sshInvalidLine() []byte {
	return []byte("sshd[1]: Invalid user x from " + rcTestIP + " port 22")
}

func TestRoundcubeAlertOnly_NeverEnforces(t *testing.T) {
	m := newTestModule()
	m.config.Enabled = true
	defer m.bus.Close()

	bans := make(chan eventbus.Event, 64)
	alerts := make(chan eventbus.Event, 64)
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) { bans <- e })
	m.bus.Subscribe(eventbus.EventLoginAlert, func(e eventbus.Event) { alerts <- e })

	// 12 x 15 = 180, far past the ban threshold (45) if it ever reached the scorer.
	for i := 0; i < 12; i++ {
		m.processLine(detector.SourceRoundcube, rcFailLine())
	}

	select {
	case <-alerts:
	case <-time.After(3 * time.Second):
		t.Fatal("Roundcube failure was not published as a login_alert (not observable)")
	}
	select {
	case e := <-bans:
		t.Fatalf("Roundcube produced a ban: ip=%s msg=%q", e.IP, e.Message)
	case <-time.After(500 * time.Millisecond):
	}
	if st, ok := m.scorer.GetIPState(netip.MustParseAddr(rcTestIP)); ok && st.Score != 0 {
		t.Fatalf("Roundcube left scorer state: score=%d", st.Score)
	}
}

func TestRoundcubeAlertOnly_DoesNotInflateMixedSource(t *testing.T) {
	m := newTestModule()
	m.config.Enabled = true
	defer m.bus.Close()
	m.bus.Subscribe(eventbus.EventBan, func(eventbus.Event) {})
	m.bus.Subscribe(eventbus.EventLoginAlert, func(eventbus.Event) {})

	m.processLine(detector.SourceJournal, sshInvalidLine())
	m.processLine(detector.SourceJournal, sshInvalidLine())
	st, ok := m.scorer.GetIPState(netip.MustParseAddr(rcTestIP))
	if !ok || st.Score == 0 {
		t.Fatalf("SSH failures did not score (ok=%v)", ok)
	}
	sshOnly := st.Score
	for i := 0; i < 10; i++ {
		m.processLine(detector.SourceRoundcube, rcFailLine())
	}
	st, _ = m.scorer.GetIPState(netip.MustParseAddr(rcTestIP))
	if st.Score != sshOnly {
		t.Fatalf("Roundcube changed the shared score: SSH-only=%d, after Roundcube=%d", sshOnly, st.Score)
	}
}
