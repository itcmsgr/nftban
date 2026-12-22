// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_unban_daemon_down_v1240_test.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.240 (lab phase E2, srv4 CLI review): with nftband stopped, `nftban unban <banned ip>` returned rc 0 'not currently banned. Nothing to do' while the element stayed in the kernel: a failed IPC Check was read as 'not banned'. Fake IPC client (connect error / error answer / banned) and fake kernel reader (held / absent / unreadable): a daemon that does not answer is never a verdict; held -> error naming the set, Unban never called; unreadable -> error 'cannot verify'; absent after a successful kernel read -> nil; an answering daemon still unbans. Reserved documentation IPs, no daemon, no nft."
package main

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

type fakeUnbanIPC struct {
	checkResp  *ipc.Response
	checkErr   error
	checkCalls int
	unbanErr   error // v1.241 row 1299: the daemon is also down for the unban itself
	unbanResp  *ipc.Response
	unbanCalls int
}

func (f *fakeUnbanIPC) CheckCoverage(string) (*ipc.Response, error) {
	f.checkCalls++
	return f.checkResp, f.checkErr
}
func (f *fakeUnbanIPC) UnpersistBan(string) (*ipc.Response, error) {
	return &ipc.Response{Success: true, Data: map[string]any{"files_modified": float64(1)}}, nil
}
func (f *fakeUnbanIPC) Unban(string) (*ipc.Response, error) {
	f.unbanCalls++
	if f.unbanErr != nil {
		return nil, f.unbanErr
	}
	if f.unbanResp != nil {
		return f.unbanResp, nil
	}
	return &ipc.Response{Success: true, Data: map[string]any{"status": "unbanned"}}, nil
}

func withUnbanFakes(t *testing.T, client *fakeUnbanIPC, kernel func(string, bool) (string, bool, error)) *nftbanconf.Config {
	t.Helper()
	oldIPC, oldPriv, oldKernel := newUnbanIPC, unbanPrivilegeCheck, unbanKernelHolds
	newUnbanIPC = func() unbanIPC { return client }
	unbanPrivilegeCheck = func() error { return nil }
	unbanKernelHolds = kernel
	t.Cleanup(func() { newUnbanIPC, unbanPrivilegeCheck, unbanKernelHolds = oldIPC, oldPriv, oldKernel })
	return &nftbanconf.Config{ConfigDir: t.TempDir()}
}

var errDaemonDown = errors.New("failed to connect to daemon: dial unix /run/nftban/nftband.sock: connect: connection refused")

func TestUnbanDaemonDown_KernelHolds_FailsNonZero(t *testing.T) {
	for _, ip := range []string{"192.0.2.10", "2001:db8::11"} {
		f := &fakeUnbanIPC{checkErr: errDaemonDown}
		cfg := withUnbanFakes(t, f, func(string, bool) (string, bool, error) { return "blacklist_manual_x", true, nil })
		err := cmdUnban(ip, cfg)
		if err == nil {
			t.Fatalf("%s: daemon down + element in the kernel returned nil (the E2 bug: rc 0 'Nothing to do')", ip)
		}
		if !strings.Contains(err.Error(), "still banned") || !strings.Contains(err.Error(), "blacklist_manual_x") {
			t.Errorf("%s: error does not say the address is still banned in its set: %v", ip, err)
		}
		if f.unbanCalls != 0 {
			t.Errorf("%s: Unban called %d times with the daemon down", ip, f.unbanCalls)
		}
	}
}

func TestUnbanDaemonErrorAnswer_IsNotAVerdict(t *testing.T) {
	f := &fakeUnbanIPC{checkResp: &ipc.Response{Success: false, Error: "internal error"}}
	cfg := withUnbanFakes(t, f, func(string, bool) (string, bool, error) { return "blacklist_manual_ipv4", f.unbanCalls == 0, nil })
	// v1.241 row 1299: an error ANSWER means nftband is running; it is not a verdict and not
	// "daemon unavailable": the unban itself decides.
	err := cmdUnban("192.0.2.12", cfg)
	if f.unbanCalls != 1 {
		t.Fatalf("a daemon error answer was read as a verdict: Unban calls = %d, want 1 (err %v)", f.unbanCalls, err)
	}
	if err != nil {
		t.Fatalf("error answer + successful unban: %v", err)
	}
}

func TestUnbanDaemonDown_KernelUnreadable_FailsNonZero(t *testing.T) {
	f := &fakeUnbanIPC{checkErr: errDaemonDown}
	cfg := withUnbanFakes(t, f, func(string, bool) (string, bool, error) {
		return "", false, errors.New("could not read kernel set ip nftban blacklist_manual_ipv4: Operation not permitted")
	})
	err := cmdUnban("192.0.2.13", cfg)
	if err == nil || !strings.Contains(err.Error(), "cannot verify") {
		t.Fatalf("daemon down + unreadable kernel: want 'cannot verify' error, got %v", err)
	}
}

func TestUnbanDaemonDown_KernelAbsent_IsNotBanned(t *testing.T) {
	f := &fakeUnbanIPC{checkErr: errDaemonDown}
	cfg := withUnbanFakes(t, f, func(string, bool) (string, bool, error) { return "", false, nil })
	if err := cmdUnban("192.0.2.14", cfg); err != nil {
		t.Fatalf("daemon down, kernel read OK and absent: want nil (not banned), got %v", err)
	}
	if f.unbanCalls != 0 {
		t.Errorf("Unban called with the daemon down")
	}
}

func TestUnbanDaemonDown_CIDR_FailsNonZero(t *testing.T) {
	// v1.241 row 1299: a CIDR no longer goes through check; the unban itself meets the down daemon.
	down := fmt.Errorf("ipc: %w", ipc.ErrNotDelivered)
	f := &fakeUnbanIPC{checkErr: down, unbanErr: down}
	cfg := withUnbanFakes(t, f, func(string, bool) (string, bool, error) { return "", false, nil })
	if err := cmdUnban("198.51.100.0/24", cfg); err == nil || !strings.Contains(err.Error(), "daemon unavailable") {
		t.Fatalf("daemon down + CIDR: want 'daemon unavailable' error, got %v", err)
	}
}

func TestUnbanDaemonUp_StillUnbans(t *testing.T) {
	f := &seqUnbanIPC{before: map[string]any{"banned": true}, after: map[string]any{"banned": false}}
	cfg := withUnbanFakes(t, &f.fakeUnbanIPC, func(string, bool) (string, bool, error) {
		t.Error("kernel reader used while the daemon answered")
		return "", false, nil
	})
	newUnbanIPC = func() unbanIPC { return f }
	if err := cmdUnban("203.0.113.15", cfg); err != nil {
		t.Fatalf("answering daemon, banned: %v", err)
	}
	if f.unbanCalls != 1 {
		t.Errorf("Unban calls = %d, want 1", f.unbanCalls)
	}
}

// fakeNftRunner answers `nft get element` per set name.
type fakeNftRunner map[string]executor.Result

func (f fakeNftRunner) RunTimeout(_ time.Duration, _ string, args ...string) executor.Result {
	if len(args) >= 5 {
		if r, ok := f[args[4]]; ok {
			return r
		}
	}
	return executor.Result{ExitCode: 1, Stderr: "Error: Could not process rule: No such file or directory"}
}

// The kernel reader's verdicts, with the nftables 1.0.9 error shapes read in a netns.
func TestKernelBanSetHolds_Classification(t *testing.T) {
	old := unbanExec
	t.Cleanup(func() { unbanExec = old })

	unbanExec = fakeNftRunner{"blacklist_manual_ipv6": {ExitCode: 0, Stdout: "elements = { 2001:db8::11 }"}}
	if set, held, err := kernelBanSetHolds("2001:db8::11", false); err != nil || !held || set != "blacklist_manual_ipv6" {
		t.Errorf("present in manual v6: got (%q, %v, %v)", set, held, err)
	}
	unbanExec = fakeNftRunner{}
	if _, held, err := kernelBanSetHolds("192.0.2.20", true); err != nil || held {
		t.Errorf("absent (ENOENT everywhere): got held=%v err=%v", held, err)
	}
	unbanExec = fakeNftRunner{"blacklist_manual_ipv4": {ExitCode: 1, Stderr: "Operation not permitted (you must be root)\nnetlink: Error: cache initialization failed: Operation not permitted"}}
	if _, held, err := kernelBanSetHolds("192.0.2.21", true); err == nil || held || !strings.Contains(err.Error(), "Operation not permitted") {
		t.Errorf("EPERM must be 'could not read', never absent: got held=%v err=%v", held, err)
	}
	unbanExec = fakeNftRunner{"blacklist_ipv4": {ExitCode: -1, TimedOut: true}}
	if _, _, err := kernelBanSetHolds("192.0.2.22", true); err == nil || !strings.Contains(err.Error(), "timed out") {
		t.Errorf("timeout must be 'could not read': got %v", err)
	}
}
