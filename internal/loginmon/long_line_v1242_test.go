// =============================================================================
// NFTBan v1.242 - loginmon-long-line-v1242-test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon-long-line-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="A log line above the size limit is skipped and counted, and the lines before and after it are read by the same child, for the file watcher and the journal watcher. Every ended child is waited for. A file watcher that does not run is shown in the input state of its source, with the same two states as the journal watcher, and the source is OK again when all its watchers run. Hermetic: injected children, reserved documentation IPs, no root, no firewall change."
// meta:inventory.files="internal/loginmon/module.go"
// meta:inventory.binaries="cat,true,sleep"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package loginmon

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

const (
	webFail     = `192.0.2.10 - bob [27/Dec/2026:10:00:00 +0200] "GET /private HTTP/1.1" 401 10 "-" "Mozilla/5.0"` + "\n"
	journalFail = `{"SYSLOG_IDENTIFIER":"sshd","_SYSTEMD_UNIT":"sshd.service","_EXE":"/usr/sbin/sshd","_UID":"0","_PID":"10","MESSAGE":"Failed password for root from 192.0.2.10 port 4000 ssh2"}` + "\n"
)

// runOnce lets one watcher read text from one child and returns the child and the result.
func runOnce(t *testing.T, m *Module, journal bool, text string) (*exec.Cmd, error) {
	t.Helper()
	f := filepath.Join(t.TempDir(), "in.log")
	if err := os.WriteFile(f, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	var child *exec.Cmd
	build := func(ctx context.Context) *exec.Cmd {
		child = exec.CommandContext(ctx, "cat", f)
		return child
	}
	m.newJournalCmd = build
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd { return build(ctx) }
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	var err error
	if journal {
		err = m.runJournalWatcherOnce(ctx, 0)
	} else {
		err = m.runFileWatcherOnce(ctx, "webauth", detector.SourceWebAccess, f, 0)
	}
	return child, err
}

func TestLongLine_LinesAroundItAreRead(t *testing.T) {
	long := strings.Repeat("x", 3*64*1024) + "\n"
	for name, c := range map[string]struct {
		journal bool
		line    string
	}{"file": {false, webFail}, "journal": {true, journalFail}} {
		m := newTestModule()
		child, err := runOnce(t, m, c.journal, c.line+long+c.line)
		if n := m.scorer.GetStats().TotalDetections; n != 2 {
			t.Errorf("%s: %d failed logins counted, want 2 (one before and one after the long line)", name, n)
		}
		if err == nil || !strings.Contains(err.Error(), "child exited") {
			t.Errorf("%s: the run ended with %v, want the normal end of the child", name, err)
		}
		if child.ProcessState == nil {
			t.Errorf("%s: the ended child was not waited for", name)
		}
	}
}

func TestLastLineWithoutNewlineIsRead(t *testing.T) {
	m := newTestModule()
	_, _ = runOnce(t, m, false, webFail+strings.TrimSuffix(webFail, "\n"))
	if n := m.scorer.GetStats().TotalDetections; n != 2 {
		t.Errorf("%d failed logins counted, want 2", n)
	}
}

func TestFileWatcherState_DownAndBack(t *testing.T) {
	m := newTestModule()
	m.recordInputState("webauth", inputStateOK)
	m.recordInputState("ftpauth", inputStateOK)
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd { return exec.CommandContext(ctx, "true") }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); m.runFileWatcher(ctx, "webauth", detector.SourceWebAccess, "/a.log") }()
	want := func(source, state string) {
		t.Helper()
		var got string
		for i := 0; i < 600; i++ {
			if got = m.inputStateSnapshot()[source]; got == state {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Errorf("%s: input state %q, want %q", source, got, state)
	}
	want("webauth", inputStateWatcherDown)
	want("ftpauth", inputStateOK)
	cancel()
	<-done

	m.recordFileWatcherState("webauth", "/b.log", inputStateWatcherDegraded)
	want("webauth", inputStateWatcherDown) // the worst of the two
	m.recordFileWatcherState("webauth", "/a.log", "")
	want("webauth", inputStateWatcherDegraded)
	m.recordFileWatcherState("webauth", "/b.log", "")
	want("webauth", inputStateOK)
	m.recordFileWatcherState("ftp", "/c.log", inputStateWatcherDown)
	want("ftpauth", inputStateWatcherDown)

	// a watcher that runs again sets the state back by itself
	m2 := newTestModule()
	m2.watcherHealthyReset = 30 * time.Millisecond
	m2.recordFileWatcherState("webauth", "/a.log", inputStateWatcherDown)
	m2.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd { return exec.CommandContext(ctx, "sleep", "20") }
	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	go m2.runFileWatcher(ctx2, "webauth", detector.SourceWebAccess, "/a.log")
	for i := 0; i < 600 && m2.inputStateSnapshot()["webauth"] != inputStateOK; i++ {
		time.Sleep(5 * time.Millisecond)
	}
	if s := m2.inputStateSnapshot()["webauth"]; s != inputStateOK {
		t.Errorf("input state %q after the watcher runs again, want OK", s)
	}
}
