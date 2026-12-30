// =============================================================================
// NFTBan v1.243 - loginmon: Status() while the module works
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_status_race_v1243_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Status() is asked while log lines, events of other modules and stopped watchers change the counters. Needs go test -race to find a missing lock; without it the counts are checked."
//
// meta:inventory.files="status_race_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package loginmon

import (
	"context"
	"os/exec"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

func TestStatus_WhileCountersChange(t *testing.T) {
	const n = 200
	m, ctx := scanModule(t)
	m.config.Enabled = true
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd { return exec.CommandContext(ctx, "false") }
	m.watcherBackoffMin, m.watcherBackoffMax = time.Millisecond, 2*time.Millisecond
	before := m.Status()

	ctx, cancel := context.WithCancel(ctx)
	watcher := make(chan struct{})
	go func() {
		defer close(watcher)
		m.runFileWatcher(ctx, "roundcube", detector.SourceRoundcubeErrors, filepath.Join(t.TempDir(), "errors.log"))
	}()
	var wg sync.WaitGroup
	for _, work := range []func(){
		func() { m.processLine(detector.SourceRoundcubeErrors, rcErrorsLine(1, "", "u@d", "192.0.2.122")) },
		func() { m.processLine(detector.SourceJournal, sshInvalidLine()) },
		func() { m.handleExternalLoginEvent(eventbus.Event{}) },
		func() { _ = m.Status() },
	} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < n; i++ {
				work()
			}
		}()
	}
	wg.Wait()
	for i := 0; i < 200 && m.Status().ErrorCount == before.ErrorCount; i++ {
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-watcher
	after := m.Status()
	if got := after.EventCount - before.EventCount; got != 3*n {
		t.Errorf("events=%d, want %d", got, 3*n)
	}
	if after.ErrorCount == before.ErrorCount || after.LastError == "" {
		t.Errorf("the stopped watcher is not recorded: %+v", after)
	}
}
