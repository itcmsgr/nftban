// =============================================================================
// NFTBan v1.242 - loginmon-watcher-normal-stop-v1242-test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon-watcher-normal-stop-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="LOGINMON-WATCHER-DOWN-AT-NORMAL-STOP. A systemctl stop ends the watcher child at the same moment as the daemon, before the module context is cancelled. That must not be recorded or published as a dead watcher. A child that dies while the daemon runs must still be reported, for the journal watcher and for the file watcher. Hermetic: injected children, no root, no firewall change."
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
	"context"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// downEvents runs one watcher whose child ends at once, cancels the module after stopAfter (0 =
// not before the end of the test) and returns how many "DOWN" events were published.
func downEvents(t *testing.T, journal bool, stopAfter time.Duration) int64 {
	t.Helper()
	m := newTestModule()
	m.watcherBackoffMin = 150 * time.Millisecond
	m.watcherBackoffMax = 150 * time.Millisecond
	child := func(ctx context.Context) *exec.Cmd { return exec.CommandContext(ctx, "true") }
	m.newJournalCmd = child
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd { return child(ctx) }
	var down int64
	m.bus.Subscribe(eventbus.EventError, func(e eventbus.Event) {
		if strings.Contains(e.Message, "watcher DOWN") {
			atomic.AddInt64(&down, 1)
		}
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() {
		defer close(done)
		if journal {
			m.runJournalWatcher(ctx)
		} else {
			m.runFileWatcher(ctx, "test", detector.SourceWebAccess, "/var/log/does-not-exist.log")
		}
	}()
	if stopAfter > 0 {
		time.Sleep(stopAfter)
		cancel()
		<-done
		time.Sleep(50 * time.Millisecond) // the bus delivers events asynchronously
		return atomic.LoadInt64(&down)
	}
	for deadline := time.Now().Add(3 * time.Second); atomic.LoadInt64(&down) == 0 && time.Now().Before(deadline); {
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	<-done
	return atomic.LoadInt64(&down)
}

func TestWatcher_NormalStopIsNotDown(t *testing.T) {
	for name, journal := range map[string]bool{"journal": true, "file": false} {
		if n := downEvents(t, journal, 60*time.Millisecond); n != 0 {
			t.Errorf("%s watcher: %d DOWN event(s) at a normal stop, want 0", name, n)
		}
	}
}

func TestWatcher_DeadChildIsStillReported(t *testing.T) {
	for name, journal := range map[string]bool{"journal": true, "file": false} {
		if n := downEvents(t, journal, 0); n == 0 {
			t.Errorf("%s watcher: the child died while the daemon runs and nothing was reported", name)
		}
	}
}
