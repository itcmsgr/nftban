// =============================================================================
// NFTBan v1.243 - LoginMon: a tail that cannot follow its log is not OK
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_blind_tail_v1243_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="tail keeps running and reads nothing when it may not watch the file (SELinux). The watcher must end and be reported. A tail that polls because inotify has no free watch goes on. Also: the SELinux module allows the watch on the types of the followed logs."
//
// meta:inventory.files="blind_tail_v1243_test.go"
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
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

func TestFileWatcher_TailThatCannotWatchIsDown(t *testing.T) {
	const log = "/var/log/plesk-roundcube/errors"
	run := func(message string, wait time.Duration) (error, *Module) {
		m, ctx := scanModule(t)
		ctx, cancel := context.WithTimeout(ctx, wait)
		defer cancel()
		m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd {
			return exec.CommandContext(ctx, "sh", "-c", "echo \"$0\" >&2; exec sleep 30", message)
		}
		return m.runFileWatcherOnce(ctx, "roundcube", detector.SourceRoundcubeErrors, log, 0), m
	}
	start := time.Now()
	err, _ := run("tail: cannot watch '"+log+"': Permission denied", 10*time.Second)
	if err == nil || !strings.Contains(err.Error(), "Permission denied") || time.Since(start) > 5*time.Second {
		t.Errorf("a blind tail: err=%v after %s", err, time.Since(start))
	}
	// It polls: only the end of the context ends it.
	if err, _ := run("tail: inotify resources exhausted\ntail: inotify cannot be used, reverting to polling", 500*time.Millisecond); err != nil {
		t.Errorf("a polling tail was ended: %v", err)
	}
	if err, _ := run("tail: cannot watch parent directory of '"+log+"': Permission denied\ntail: inotify cannot be used, reverting to polling", 500*time.Millisecond); err != nil {
		t.Errorf("a tail that polls because of the directory was ended: %v", err)
	}
}

func TestFileWatcher_BlindTailIsShown(t *testing.T) {
	const log = "/var/log/plesk-roundcube/errors"
	m, ctx := scanModule(t)
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	m.watcherBackoffMin, m.watcherBackoffMax = time.Millisecond, 2*time.Millisecond
	m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd {
		return exec.CommandContext(ctx, "sh", "-c", "echo \"tail: cannot watch 'x': Permission denied\" >&2; exec sleep 30")
	}
	done := make(chan struct{})
	go func() { defer close(done); m.runFileWatcher(ctx, "roundcube", detector.SourceRoundcubeErrors, log) }()
	for i := 0; i < 500 && m.inputStateSnapshot()["roundcube"] != inputStateWatcherDown; i++ {
		time.Sleep(10 * time.Millisecond)
	}
	if got := m.inputStateSnapshot()["roundcube"]; got != inputStateWatcherDown {
		t.Errorf("state=%q, want %s", got, inputStateWatcherDown)
	}
	if last := m.Status().LastError; !strings.Contains(last, "cannot be followed") {
		t.Errorf("last error %q does not say why", last)
	}
	cancel()
	<-done
}

func TestSELinux_FollowedLogsMayBeWatched(t *testing.T) {
	te, err := os.ReadFile("../../install/selinux/nftban.te")
	if err != nil {
		t.Fatal(err)
	}
	for _, typ := range []string{"var_log_t", "xferlog_t", "exim_log_t", "httpd_log_t", "dovecot_var_log_t"} {
		ok := false
		for _, l := range strings.Split(string(te), "\n") {
			l = strings.TrimSpace(l)
			ok = ok || (strings.HasPrefix(l, "allow nftband_t "+typ+":file ") && strings.Contains(l, "watch"))
		}
		if !ok {
			t.Errorf("nftband_t may not watch files of type %s: tail -F would read nothing", typ)
		}
	}
}
