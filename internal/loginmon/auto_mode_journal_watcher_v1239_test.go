// =============================================================================
// NFTBan v1.239 - LoginMon auto mode keeps the journal watcher with Suricata
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_auto_mode_journal_watcher_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Closes BUG-LOGINMON-AUTO-MODE-WITH-SURICATA-HAS-NO-JOURNAL-WATCHER. LOGIN_MODE=auto with Suricata available resolved to ModeSuricata, so Start() ran only the EVE watcher and no journal watcher: sshd failures were never banned (lab2 v1.234.0: 721 failures in 30 min, 0 bans). Owner rule (same as DDoS v1.238.1 and PortScan v1.238.2): auto must never leave a module with no working detector. Asserts: auto + Suricata available resolves to hybrid; auto + Suricata available started through Start() spawns the journal watcher and bans a documentation IP (192.0.2.10) after repeated sshd failures, exactly once; auto without Suricata is unchanged (classic); explicit suricata is operator intent and unchanged (suricata when available, classic fallback when not). Hermetic: in-memory unit test, reserved documentation IPs, injected sh child in place of journalctl, file watchers stubbed, no root, no traffic or firewall change."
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

// Mode resolution table. Only the auto + Suricata-available row changes.
func TestDetectMode_AutoWithSuricataKeepsJournal(t *testing.T) {
	cases := []struct {
		name       string
		configured Mode
		suricata   bool
		want       Mode
	}{
		// The fix: auto never hands SSH-auth detection to Suricata alone.
		{"auto+suricata", ModeAuto, true, ModeHybrid},
		{"empty+suricata", Mode(""), true, ModeHybrid},
		// Unchanged arms.
		{"auto-no-suricata", ModeAuto, false, ModeClassic},
		{"classic+suricata", ModeClassic, true, ModeClassic},
		{"hybrid+suricata", ModeHybrid, true, ModeHybrid},
		// Explicit suricata = operator intent; Start() runs the journal watcher (no EVE watcher since v1.239).
		{"suricata+available", ModeSuricata, true, ModeSuricata},
		{"suricata+unavailable", ModeSuricata, false, ModeClassic},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			m := New()
			m.mode = c.configured
			m.suricataAvail = c.suricata
			if got := m.detectMode(); got != c.want {
				t.Fatalf("detectMode(configured=%q, suricataAvail=%v) = %q, want %q",
					c.configured, c.suricata, got, c.want)
			}
		})
	}
}

// End to end through Start(): with LOGIN_MODE=auto and Suricata available, the
// journal watcher must run and repeated sshd failures must produce one ban.
func TestAutoWithSuricata_JournalWatcherBansSSHFailures(t *testing.T) {
	m := newTestModule()
	m.config.Enabled = true
	m.mode = ModeAuto
	m.suricataAvail = true
	m.mode = m.detectMode()

	var journalSpawns int64
	m.newJournalCmd = func(ctx context.Context) *exec.Cmd {
		atomic.AddInt64(&journalSpawns, 1)
		// journalctl -o json entries (v1.239 reader) with the trusted fields of a real
		// sshd entry; 192.0.2.10 = RFC 5737 documentation address.
		script := `i=0; while [ $i -lt 30 ]; do ` +
			`printf '%s\n' '{"MESSAGE":"Failed password for root from 192.0.2.10 port 50000 ssh2","SYSLOG_IDENTIFIER":"sshd","_PID":"4242","_UID":"0","_EXE":"/usr/sbin/sshd","_SYSTEMD_UNIT":"ssh.service"}'; ` +
			`i=$((i+1)); done; exec sleep 30`
		return exec.CommandContext(ctx, "sh", "-c", script)
	}
	// No real tail -F children: any discovered log path gets an idle child that
	// reads nothing. It stays alive (sleep) so the file-watcher supervisor does not
	// cycle through Status.RecordError, which is not synchronised (pre-existing).
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd {
		return exec.CommandContext(ctx, "sleep", "30")
	}

	var bans int64
	m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) {
		if e.IP == "192.0.2.10" {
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
		t.Fatalf("mode=%q: no journal watcher started — auto + Suricata has no SSH-auth detector", m.mode)
	}
	if got := atomic.LoadInt64(&bans); got == 0 {
		t.Fatalf("mode=%q: 30 sshd failures from 192.0.2.10 produced no ban", m.mode)
	}
	// Further failures from a banned IP must not repeat the ban. v1.242: at most one ban of each
	// strength (temporary, escalated, permanent); a stronger ban is not held back by the window.
	time.Sleep(200 * time.Millisecond)
	if got := atomic.LoadInt64(&bans); got < 1 || got > 3 {
		t.Fatalf("ban events for 192.0.2.10 = %d, want 1 to 3 (one of each strength)", got)
	}
}
