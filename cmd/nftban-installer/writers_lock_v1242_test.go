// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-installer-writers-lock-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-25"
// meta:description="GAP-GO-INSTALLER-NFT-WRITES-OUTSIDE-WRITERS-LOCK: the uninstall and the restore of the previous firewall take nft_writers.lock before their first change. Busy lock: exit 75, no command that changes the host, install_state unchanged. Free, or released in time: the operation runs and holds the lock during every nft change."
// meta:inventory.privileges="none"

package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	"github.com/itcmsgr/nftban/internal/installer/uninstall"
	"github.com/itcmsgr/nftban/internal/nftlock"
)

// The other tests of this package run without root, so they cannot open the real lock.
func init() {
	switchop.NftWriteBoundary = func() (func(), error) { return func() {}, nil }
}

// testBoundary points the installer to a real lock file in a temporary directory.
func testBoundary(t *testing.T, wait time.Duration) func(time.Duration) *nftlock.Boundary {
	t.Helper()
	dir := t.TempDir()
	mk := func(w time.Duration) *nftlock.Boundary {
		b := nftlock.NewBoundary(w)
		b.LockPath = filepath.Join(dir, "nft_writers.lock")
		b.IntentPath = filepath.Join(dir, "nft_writers.intent")
		return b
	}
	prev := switchop.NftWriteBoundary
	switchop.NftWriteBoundary = func() (func(), error) { return mk(wait).BeginExclusive() }
	t.Cleanup(func() { switchop.NftWriteBoundary = prev })
	return mk
}

// changes returns the recorded commands that change the host.
func changes(m *executor.MockExecutor) []string {
	var out []string
	for _, c := range m.Commands {
		line := c.Name + " " + strings.Join(c.Args, " ")
		for _, read := range []string{"ss ", "nft list", "nft -a list", "systemctl is-", "systemctl show", "systemctl cat", "iptables-save", "ip6tables-save", "sshd -T"} {
			if strings.HasPrefix(line, read) {
				line = ""
				break
			}
		}
		if line != "" {
			out = append(out, line)
		}
	}
	return out
}

func committedState(t *testing.T) (*state.StateFile, []byte) {
	t.Helper()
	sf := state.NewStateFile(t.TempDir())
	content := []byte("INSTALL_STATE=COMMITTED\nINSTALL_VERSION=1.242.0\nAUTHORITY=UPDATE\n")
	if err := os.WriteFile(sf.Path(), content, 0600); err != nil {
		t.Fatal(err)
	}
	if err := sf.Read(); err != nil {
		t.Fatal(err)
	}
	return sf, content
}

func nftbanHost() *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.Files["/etc/ssh/sshd_config"] = []byte("Port 22\n")
	m.NftTables["ip:nftban"] = true
	m.NftTables["ip6:nftban"] = true
	m.Services["nftband.service"] = true
	m.OnCommand(func() { m.NftTables["inet:nftban_install_emergency"] = true }, "nft", "-f", "-")
	return m
}

type lockCase struct {
	name string
	hold time.Duration // how long another writer holds the lock; 0 = free
	wait time.Duration // the limit of the installer
	runs bool
}

var lockCases = []lockCase{
	{"busy", time.Hour, 200 * time.Millisecond, false},
	{"free", 0, 200 * time.Millisecond, true},
	{"released in time", 300 * time.Millisecond, 10 * time.Second, true},
}

func holdLock(t *testing.T, mk func(time.Duration) *nftlock.Boundary, d time.Duration) {
	t.Helper()
	if d == 0 {
		return
	}
	// SHARED, as a daemon write in flight.
	release, err := mk(time.Second).Begin()
	if err != nil {
		t.Fatal(err)
	}
	timer := time.AfterFunc(d, release)
	t.Cleanup(func() {
		if timer.Stop() {
			release()
		}
	})
}

func lockIsFree(mk func(time.Duration) *nftlock.Boundary) bool {
	release, err := mk(time.Millisecond).BeginExclusive()
	if err != nil {
		return false
	}
	release()
	return true
}

func TestUninstall_TakesWritersLockBeforeAnyChange(t *testing.T) {
	for _, tc := range lockCases {
		t.Run(tc.name, func(t *testing.T) {
			mk := testBoundary(t, tc.wait)
			holdLock(t, mk, tc.hold)
			m := nftbanHost()
			sf, before := committedState(t)
			var free []string
			m.OnCommand(func() {
				if lockIsFree(mk) {
					free = append(free, "nft flush table ip nftban")
				}
			}, "nft", "flush", "table", "ip", "nftban")

			exit := runUninstallApply(context.Background(), m, sf, &config{}, newTestLogger(t))
			after, err := os.ReadFile(sf.Path())
			if err != nil {
				t.Fatal(err)
			}
			if !tc.runs {
				if exit != 75 {
					t.Errorf("exit = %d, want 75", exit)
				}
				if c := changes(m); len(c) > 0 || len(m.NftDeleteTableCalls) > 0 || len(m.NftLoaded) > 0 || len(m.WrittenFiles) > 0 {
					t.Errorf("the host was changed: commands %q, tables deleted %q, files %d", c, m.NftDeleteTableCalls, len(m.WrittenFiles))
				}
				if !m.NftTables["ip:nftban"] || !m.NftTables["ip6:nftban"] || !m.Services["nftband.service"] {
					t.Error("the firewall tables or nftband are gone")
				}
				if !bytes.Equal(before, after) {
					t.Errorf("install_state changed:\n%s", after)
				}
				return
			}
			if sf.State != state.StateUninstallReleased {
				t.Errorf("state = %s (%s), want %s", sf.State, sf.FailureReason, state.StateUninstallReleased)
			}
			if m.NftTables["ip:nftban"] || m.NftTables["ip6:nftban"] {
				t.Error("the nftban tables are still there")
			}
			if len(free) > 0 {
				t.Errorf("the lock was not held during: %q", free)
			}
			if !lockIsFree(mk) {
				t.Error("the lock is still held after the uninstall")
			}
		})
	}
}

func TestRestore_TakesWritersLockBeforeAnyChange(t *testing.T) {
	for _, tc := range lockCases {
		t.Run(tc.name, func(t *testing.T) {
			mk := testBoundary(t, tc.wait)
			holdLock(t, mk, tc.hold)
			fake := &fakeDispatcherDeps{preflightOK: true, activeRet: true, authorityRet: uninstall.AuthorityExternal, safeRet: true}
			withFakeDeps(t, fake)
			m := executor.NewMockExecutor()
			sf, before := committedState(t)
			dr, in, rec, panel := procPanelNativeDirectAdminFixture() // csf

			exit := runRestoreExecutionFromProceed(context.Background(), m, sf, newTestLogger(t), dr, in, rec, panel)
			after, err := os.ReadFile(sf.Path())
			if err != nil {
				t.Fatal(err)
			}
			if !tc.runs {
				if exit != 75 {
					t.Errorf("exit = %d, want 75", exit)
				}
				if fake.insertCalls != 0 || fake.mutateCalls != 0 || len(changes(m)) > 0 || len(m.WrittenFiles) > 0 {
					t.Errorf("the host was changed: insert=%d mutate=%d commands=%q", fake.insertCalls, fake.mutateCalls, changes(m))
				}
				if !bytes.Equal(before, after) {
					t.Errorf("install_state changed:\n%s", after)
				}
				return
			}
			if exit != state.ExitRestoreExecuted || fake.mutateCalls != 1 {
				t.Errorf("exit = %d, mutate calls = %d, want %d and 1", exit, fake.mutateCalls, state.ExitRestoreExecuted)
			}
			if !lockIsFree(mk) {
				t.Error("the lock is still held after the restore")
			}
		})
	}
}
