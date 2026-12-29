// =============================================================================
// NFTBan v1.239 - LoginMon explicit suricata mode keeps the SSH journal watcher
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_suricata_mode_journal_watcher_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Owner decision 2026-12-02: explicit LOGIN_MODE=suricata must keep the SSH journal watcher (same as auto, #1566); Suricata EVE feeds no LoginMon detector since v1.239, so without it this mode detected nothing. Asserts: mode suricata with Suricata available still resolves to suricata, Start() spawns the journal watcher, and a genuine sshd failure sequence (journal JSON with sshd's trusted fields) bans the documentation IP 192.0.2.11 exactly once. Hermetic: in-memory unit test, documentation-range address, injected sh child in place of journalctl, file watchers stubbed, no root, no traffic or firewall change."
// meta:inventory.files="internal/loginmon/module.go"
// meta:inventory.binaries="sh,sleep"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"context"
	"os/exec"
	"sync/atomic"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
)

func TestSuricataMode_KeepsJournalWatcherAndBansSSHFailures(t *testing.T) {
	m := newTestModule()
	m.config.Enabled = true
	m.mode = ModeSuricata
	m.suricataAvail = true
	m.mode = m.detectMode()
	if m.mode != ModeSuricata {
		t.Fatalf("explicit suricata with Suricata available resolved to %q, want suricata", m.mode)
	}

	var journalSpawns int64
	m.newJournalCmd = func(ctx context.Context) *exec.Cmd {
		atomic.AddInt64(&journalSpawns, 1)
		// journalctl -o json entries with sshd's trusted fields; 192.0.2.11 = RFC 5737.
		script := `i=0; while [ $i -lt 30 ]; do ` +
			`printf '%s\n' '{"MESSAGE":"Failed password for root from 192.0.2.11 port 50000 ssh2","SYSLOG_IDENTIFIER":"sshd","_PID":"4242","_UID":"0","_EXE":"/usr/sbin/sshd","_SYSTEMD_UNIT":"ssh.service"}'; ` +
			`i=$((i+1)); done; exec sleep 30`
		return exec.CommandContext(ctx, "sh", "-c", script)
	}
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd {
		return exec.CommandContext(ctx, "sleep", "30")
	}

	var bans int64
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		if e.IP == "192.0.2.11" {
			atomic.AddInt64(&bans, 1)
		}
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := m.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for atomic.LoadInt64(&bans) == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if atomic.LoadInt64(&journalSpawns) == 0 {
		t.Fatalf("mode=suricata: no journal watcher started — SSH failures would never be detected")
	}
	if got := atomic.LoadInt64(&bans); got == 0 {
		t.Fatalf("mode=suricata: 30 sshd failures from 192.0.2.11 produced no ban")
	}
	time.Sleep(200 * time.Millisecond)
	// v1.242: at most one ban of each strength (temporary, escalated, permanent).
	if got := atomic.LoadInt64(&bans); got < 1 || got > 3 {
		t.Fatalf("ban events for 192.0.2.11 = %d, want 1 to 3 (one of each strength)", got)
	}
}
